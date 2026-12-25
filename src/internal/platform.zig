//! 平台适配与引擎共用的运行环境。
const std = @import("std");
const builtin = @import("builtin");
const sk = @import("sokol");

const core = @import("core.zig");
const bin = @import("bin.zig");
const web = @import("web.zig");
const android = @import("android.zig");

const Init = std.process.Init;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const print = core.format;

var io: Io = undefined;
var gpa: Allocator = undefined;
var counter: ?core.Counter = null;
var frame: u64 = 0;

pub const isMobile = builtin.os.tag == .ios or builtin.abi.isAndroid();
pub const isWeb = builtin.os.tag == .emscripten;

pub const backend = switch (builtin.os.tag) {
    .windows => @import("windows.zig"),
    .macos, .ios => @import("apple.zig"),
    .linux => if (builtin.abi.isAndroid())
        @import("android.zig")
    else
        @import("linux.zig"),
    .emscripten => @import("web.zig"),
    else => struct {},
};

pub const textInput = struct {
    var state: enum { disabled, idle, active } = .disabled;

    pub fn init() void {
        // Windows 默认关联输入法，拿到窗口句柄后先解除关联。
        if (builtin.os.tag == .windows) backend.textInput.stop();
    }

    pub fn update() void {
        if (builtin.abi.isAndroid() and isActive()) backend.textInput.poll();
    }

    pub fn isActive() bool {
        return state == .active;
    }

    pub fn start() void {
        assert(state != .disabled);
        if (state == .active) return;
        state = .active;
        backend.textInput.start();
    }

    pub fn stop() void {
        assert(state != .disabled);
        if (state == .idle) return;
        state = .idle;
        backend.textInput.stop();
    }

    // 原生编辑器在游戏线程提交字符。没有物理键事件时补齐编辑键的边沿。
    pub fn send(cp: u32) void {
        const event = sk.app.queryDesc().event_cb.?;
        const code: sk.app.Keycode = switch (cp) {
            8 => .BACKSPACE,
            9 => .TAB,
            13 => .ENTER,
            27 => .ESCAPE,
            else => return event(&.{ .type = .CHAR, .char_code = cp }),
        };
        event(&.{ .type = .KEY_DOWN, .key_code = code });
        event(&.{ .type = .KEY_UP, .key_code = code });
    }

    pub fn commit(bytes: []const u8) void {
        const utf8 = std.unicode.Utf8View.init(bytes) catch return;
        var iter = utf8.iterator();
        while (iter.nextCodepoint()) |cp| {
            if (cp >= 32) send(cp);
        }
    }
};

// 各平台字体后端共用的配置、像素度量和缓冲。
pub const font = struct {
    const Rect = @import("math.zig").Rect;

    pub const Weight = enum { normal, bold };
    pub const Option = struct { family: [:0]const u8, weight: Weight, size: f32 };

    pub const Metrics = extern struct { ascent: f32, descent: f32, height: f32 };
    // 矩形相对基线，使用像素单位，不含透明边框。
    pub const Char = extern struct { rect: Rect, advance: f32 };

    pub const Buffer = struct {
        allocator: Allocator,
        data: []u8 = &.{},

        width: usize = 0,
        height: usize = 0,

        // 平台后端可直接申请包含额外暂存空间的字节区。
        pub fn reserve(self: *Buffer, len: usize) []u8 {
            if (self.data.len >= len) return self.data[0..len];
            self.data = self.allocator.realloc(self.data, len) catch core.oom();
            return self.data;
        }

        /// 指定字形像素尺寸。data 包含四周一像素透明边框，行宽为 (width + 2) * 4。
        pub fn resize(self: *Buffer, width: usize, height: usize) void {
            self.width = width;
            self.height = height;
            const pixels = self.reserve((width + 2) * (height + 2) * 4);
            @memset(pixels, 0);
        }

        fn row(self: *Buffer, y: usize) []u8 {
            const start = ((y + 1) * (self.width + 2) + 1) * 4;
            return self.data[start..][0 .. self.width * 4];
        }

        /// 写入紧密排列的单通道覆盖率，生成预乘白色。
        pub fn alpha(self: *Buffer, pixels: []const u8) void {
            assert(pixels.len == self.width * self.height);
            for (0..self.height) |y| {
                const dst = self.row(y);
                const src = pixels[y * self.width ..][0..self.width];
                for (src, 0..) |a, x| @memset(dst[x * 4 ..][0..4], a);
            }
        }

        /// 写入紧密排列的 RGBA8，按 Alpha 预乘颜色。
        pub fn rgba(self: *Buffer, pixels: []const u8) void {
            assert(pixels.len == self.width * self.height * 4);
            for (0..self.height) |y| {
                const dst = self.row(y);
                const src = pixels[y * dst.len ..][0..dst.len];
                for (0..self.width) |x| {
                    const i = x * 4;
                    const a: u16 = src[i + 3];
                    for (i..i + 3) |j| dst[j] = @intCast((src[j] * a + 127) / 255);
                    dst[i + 3] = @intCast(a);
                }
            }
        }

        /// 写入紧密排列的预乘 RGBA8，保留原始颜色。
        pub fn premultiplied(self: *Buffer, pixels: []const u8) void {
            assert(pixels.len == self.width * self.height * 4);
            for (0..self.height) |y| {
                const dst = self.row(y);
                @memcpy(dst, pixels[y * dst.len ..][0..dst.len]);
            }
        }
    };
};

// 各平台手柄后端共用的按钮和输入状态。
pub const gamepad = struct {
    pub const Vector2 = @import("math.zig").Vector2;

    pub const Button = enum(u5) {
        up,
        down,
        left,
        right,
        south,
        east,
        west,
        north,
        start,
        back,
        l3,
        r3,
        lb,
        rb,
        lt,
        rt,
        home,
    };
    pub const Side = enum { left, right };

    pub const State = extern struct {
        leftStick: Vector2 = .zero,
        rightStick: Vector2 = .zero,
        triggers: [2]f32 = @splat(0),
        buttons: u32 = 0,

        pub fn held(self: State, button: Button) bool {
            return self.buttons & mask(button) != 0;
        }

        pub fn set(self: *State, button: Button, down: bool) void {
            const bit = mask(button);
            self.buttons = (self.buttons & ~bit) | if (down) bit else 0;
        }

        pub fn merge(self: *State, other: State) void {
            const left = other.leftStick;
            if (left.dot(left) > self.leftStick.dot(self.leftStick))
                self.leftStick = left;
            const right = other.rightStick;
            if (right.dot(right) > self.rightStick.dot(self.rightStick))
                self.rightStick = right;
            for (&self.triggers, other.triggers) |*value, next| {
                value.* = @max(value.*, next);
            }
            self.buttons |= other.buttons;
        }

        pub fn mask(button: Button) u32 {
            return @as(u32, 1) << @backingInt(button);
        }
    };
};

/// 读取原生资源文件；Android 使用 APK 资源，其他平台使用传入目录。
/// 返回的缓冲区由调用者释放，Web 不支持同步文件读取。
pub fn readFile(allocator: Allocator, dir: ?Io.Dir, path: [:0]const u8) ![]u8 {
    if (isWeb) @panic("web has no file system");
    if (builtin.abi.isAndroid()) return android.readAsset(path, allocator);
    const file = try dir.?.openFile(io, path, .{});
    defer file.close(io);
    const size: usize = @intCast(try file.length(io));
    const data = try allocator.alloc(u8, size);
    errdefer allocator.free(data);
    if (try file.readPositionalAll(io, data, 0) != size) {
        return error.UnexpectedEof;
    }
    return data;
}

/// 用户数据存储，目录按应用区分，由 zhu.setup 的 storage 选项初始化。
pub const storage = struct {
    const Reader = std.Io.Reader;
    const Writer = std.Io.Writer;
    const ArenaAllocator = std.heap.ArenaAllocator;

    // 初始化时复制路径，避免保存启动环境变量中的借用切片。
    var pathBuffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var dataPath: []const u8 = "";

    fn openOrCreateDir(create: bool) !std.Io.Dir {
        if (dataPath.len == 0) @panic("set a storage name in zhu.setup");
        if (create) return std.Io.Dir.cwd().createDirPathOpen(io, dataPath, .{});
        return std.Io.Dir.openDirAbsolute(io, dataPath, .{});
    }

    /// 检查用户数据文件是否存在，路径相对于存储目录。
    pub fn exists(path: []const u8) bool {
        if (isWeb) return web.storage.exists(path);
        const dir = openOrCreateDir(false) catch return false;
        defer dir.close(io);
        dir.access(io, path, .{}) catch return false;
        return true;
    }

    /// 读取完整用户数据，缓冲不足时返回 BufferTooSmall。
    pub fn readBuffer(path: []const u8, buffer: []u8) ![]u8 {
        if (isWeb) return web.storage.readBuffer(path, buffer);
        const dir = try openOrCreateDir(false);
        defer dir.close(io);
        const file = try dir.openFile(io, path, .{});
        defer file.close(io);
        if (try file.length(io) > buffer.len) return error.BufferTooSmall;
        const len = try file.readPositionalAll(io, buffer, 0);
        return buffer[0..len];
    }

    /// 读取完整用户数据，由调用者释放返回的内存。
    pub fn readAll(gpa_: Allocator, path: []const u8) ![]u8 {
        if (isWeb) return web.storage.readAll(gpa_, path);
        const dir = try openOrCreateDir(false);
        defer dir.close(io);
        return dir.readFileAlloc(io, path, gpa_, .unlimited);
    }

    /// 原子替换用户数据，首次写入时创建存储目录和文件所在的子目录。
    pub fn writeAll(path: []const u8, content: []const u8) !void {
        if (isWeb) return web.storage.writeAll(path, content);
        const dir = try openOrCreateDir(true);
        defer dir.close(io);
        var atomicFile = try dir.createFileAtomic(io, path, .{
            .make_path = true,
            .replace = true,
        });
        defer atomicFile.deinit(io);
        try atomicFile.file.writeStreamingAll(io, content);
        try atomicFile.file.sync(io);
        try atomicFile.replace(io);
    }

    fn checkedContent(content: []const u8) ![]const u8 {
        const size = @sizeOf(u32);
        if (content.len < size) return error.InvalidData;
        const end = content.len - size;
        const data = content[0..end];
        const crc = std.mem.readInt(u32, content[end..][0..size], .little);
        if (std.hash.Crc32.hash(data) != crc) return error.InvalidData;
        return data;
    }

    fn writeChecked(path: []const u8, output: *Writer.Allocating) !void {
        const crc = std.hash.Crc32.hash(output.writer.buffered());
        try output.writer.writeInt(u32, crc, .little);
        try writeAll(path, output.writer.buffered());
    }

    /// 读取不含动态数据的值，无需释放；含切片或 ArrayList 时使用 readArena。
    pub fn readValue(comptime T: type, path: []const u8) !T {
        comptime checkValue(T);
        const data = try readAll(gpa, path);
        defer gpa.free(data);
        const content = try checkedContent(data);

        var buffer = std.heap.FixedBufferAllocator.init(&.{});
        return bin.decode(content, T, buffer.allocator());
    }

    fn checkValue(comptime T: type) void {
        switch (@typeInfo(T)) {
            .pointer => @compileError("readValue cannot read pointers"),
            inline .optional, .array, .vector => |info| checkValue(info.child),
            inline .@"struct", .@"union" => |info| {
                for (info.field_types) |Field| checkValue(Field);
            },
            else => {},
        }
    }

    /// 读取结果拥有所有切片数据，使用结束后调用 deinit，切片随之失效。
    /// 读取的 ArrayList 由 arena 管理，扩容时应使用 arena 的分配器。
    pub fn Loaded(comptime T: type) type {
        return struct {
            value: T,
            arena: *ArenaAllocator,

            pub fn deinit(self: @This()) void {
                const gpa_ = self.arena.child_allocator;
                self.arena.deinit();
                gpa_.destroy(self.arena);
            }
        };
    }

    /// 使用 arena 读取二进制存档，使用结束后调用 deinit。
    /// 读取前校验字段类型的顺序和递归结构，字段名不参与校验。
    pub fn readArena(comptime T: type, path: []const u8) !Loaded(T) {
        const data = try readAll(gpa, path);
        defer gpa.free(data);
        const content = try checkedContent(data);

        const arena = try gpa.create(ArenaAllocator);
        errdefer gpa.destroy(arena);
        arena.* = ArenaAllocator.init(gpa);
        errdefer arena.deinit();

        const value = try bin.decode(content, T, arena.allocator());
        return .{ .value = value, .arena = arena };
    }

    /// 写入 ZBN0 标识、结构 hash 和二进制数据，文件末尾附加 CRC32。
    /// 数值使用小端序。
    /// 切片先写入 u64 长度。
    /// 支持 void、数值、布尔、枚举、可选值、数组、向量、结构体、带标签联合和切片。
    /// ArrayList 只保存元素，读取后容量等于元素数量。
    pub fn writeValue(path: []const u8, value: anytype) !void {
        if (dataPath.len == 0) @panic("set a storage name in zhu.setup");
        var output = Writer.Allocating.init(gpa);
        defer output.deinit();
        try bin.encode(&output.writer, value);
        try writeChecked(path, &output);
    }

    const saveMagic = "ZSV0";

    pub const SaveOption = struct {
        /// 由游戏解释，默认不区分版本。
        version: u32 = 0,
        /// 仅在 zlib 压缩后更小时采用。小栈平台暂勿开启，见 Zig #38121。
        compress: bool = false,
    };

    /// 带版本的存档，持有文件内容和读取时分配的数据。
    pub const Save = struct {
        version: u32,
        content: []const u8,
        arena: *ArenaAllocator,

        /// 跳过未知字段，缺失字段使用声明的默认值，缺少必填字段时报错。
        /// 每次从数据区开头读取，返回值中的切片在 deinit 后失效。
        /// 读取的 ArrayList 由 arena 管理，扩容时应使用 arena 的分配器。
        pub fn read(self: *Save, comptime T: type) !T {
            return bin.decodeSave(self.content, T, self.arena.allocator());
        }

        pub fn deinit(self: Save) void {
            const gpa_ = self.arena.child_allocator;
            self.arena.deinit();
            gpa_.destroy(self.arena);
        }
    };

    fn readSaveContent(path: []const u8, allocator: Allocator) ![]const u8 {
        const data = try readAll(gpa, path);
        defer gpa.free(data);
        const content = try checkedContent(data);
        if (!std.mem.startsWith(u8, content, bin.zlibMagic)) {
            return allocator.dupe(u8, content);
        }
        const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
        defer gpa.free(window);
        return bin.inflateFile(content, window, allocator);
    }

    /// 校验并按需解压存档，解析文件头，由游戏按版本选择读取类型。
    pub fn openSave(path: []const u8) !Save {
        if (dataPath.len == 0) @panic("set a storage name in zhu.setup");
        const arena = try gpa.create(ArenaAllocator);
        errdefer gpa.destroy(arena);
        arena.* = ArenaAllocator.init(gpa);
        errdefer arena.deinit();

        const content = try readSaveContent(path, arena.allocator());
        var reader = Reader.fixed(content);
        const magic = try reader.take(saveMagic.len);
        if (!std.mem.eql(u8, magic, saveMagic)) return error.InvalidData;
        const version = try reader.takeInt(u32, .little);
        return .{
            .version = version,
            .content = content[reader.seek..],
            .arena = arena,
        };
    }

    /// 直接按 T 读取，忽略游戏版本。需要按版本迁移时使用 openSave。
    /// 结果拥有解码数据，使用结束后调用 deinit。
    pub fn readSave(comptime T: type, path: []const u8) !Loaded(T) {
        var save = try openSave(path);
        errdefer save.deinit();
        const value = try save.read(T);
        return .{ .value = value, .arena = save.arena };
    }

    /// 写入 ZSV0 标识、游戏版本和存档数据，文件末尾附加 CRC32。
    /// 字段和枚举成员按名称哈希匹配，改名或改变类型时由游戏迁移。
    pub fn writeSave(path: []const u8, value: anytype, option: SaveOption) !void {
        if (dataPath.len == 0) @panic("set a storage name in zhu.setup");
        var output = Writer.Allocating.init(gpa);
        defer output.deinit();
        try output.writer.writeAll(saveMagic);
        try output.writer.writeInt(u32, option.version, .little);
        try bin.encodeSave(&output, value);
        if (!option.compress) return writeChecked(path, &output);

        const raw = output.writer.buffered();
        var compressed = Writer.Allocating.init(gpa);
        defer compressed.deinit();
        try bin.deflateFile(&compressed.writer, raw, gpa);
        const useCompressed = compressed.writer.end < raw.len;
        try writeChecked(path, if (useCompressed) &compressed else &output);
    }
};

/// 日期时间格式的最大字节数，包含秒级 UTC 偏移，不含零结尾。
pub const dateTimeBufferSize = 32;

/// 公历日期和本地时间。月份为 1～12，日期为 1～31。
/// utcOffset 是该时刻相对 UTC 的偏移秒数，东区为正，已包含夏令时。
pub const DateTime = extern struct {
    year: i32,
    month: i32,
    day: i32,
    hour: i32,
    minute: i32,
    second: i32,
    utcOffset: i32,

    /// YYYY-MM-DD HH:mm:ss，缓冲区不足时终止。
    pub fn format(self: DateTime, buf: []u8) []u8 {
        return self.formatDateTime(buf, ' ');
    }

    /// YYYY-MM-DD，缓冲区不足时终止。
    pub fn formatDate(self: DateTime, buf: []u8) []u8 {
        assert(self.year >= 0 and self.year <= 9999);
        const parts = .{ @abs(self.year), @abs(self.month), @abs(self.day) };
        return print(buf, "{d:0>4}-{d:0>2}-{d:0>2}", parts);
    }

    /// HH:mm:ss，缓冲区不足时终止。
    pub fn formatTime(self: DateTime, buf: []u8) []u8 {
        const parts = .{ @abs(self.hour), @abs(self.minute), @abs(self.second) };
        return print(buf, "{d:0>2}:{d:0>2}:{d:0>2}", parts);
    }

    /// ISO 8601 日期时间，带本地 UTC 偏移；UTC 使用 Z。
    pub fn formatIso(self: DateTime, buf: []u8) []u8 {
        const date = self.formatDateTime(buf, 'T');
        const tail = buf[date.len..];
        if (self.utcOffset == 0) {
            const zone = print(tail, "Z", .{});
            return buf[0 .. date.len + zone.len];
        }
        const offset = @abs(self.utcOffset);
        const sign: u8 = if (self.utcOffset < 0) '-' else '+';
        const parts = .{ sign, offset / 3600, offset % 3600 / 60 };
        const zone = print(tail, "{c}{d:0>2}:{d:0>2}", parts);
        var len = date.len + zone.len;
        if (offset % 60 != 0) {
            const seconds = print(buf[len..], ":{d:0>2}", .{offset % 60});
            len += seconds.len;
        }
        return buf[0..len];
    }

    fn formatDateTime(self: DateTime, buf: []u8, separator: u8) []u8 {
        assert(self.year >= 0 and self.year <= 9999);
        const date = "{d:0>4}-{d:0>2}-{d:0>2}{c}{d:0>2}:{d:0>2}:{d:0>2}";
        const parts = .{
            @abs(self.year), @abs(self.month),  @abs(self.day),    separator,
            @abs(self.hour), @abs(self.minute), @abs(self.second),
        };
        return print(buf, date, parts);
    }
};

var languageBuffer: [256]u8 = undefined;
var language: ?[]const u8 = null;

/// 启动时的首选界面语言，如 zh-Hans 或 en-US。无法确定时返回 null。
pub fn systemLanguage() ?[]const u8 {
    return language;
}

pub fn languageFromUtf16(tag: []const u16, buf: []u8) ?[]const u8 {
    if (tag.len == 0 or tag.len > buf.len) return null;
    for (tag, 0..) |c, i| {
        if (c > 0x7f) return null;
        buf[i] = @intCast(c);
    }
    return buf[0..tag.len];
}

/// 初始化公共运行环境和随机数生成器，按需设置用户数据目录。
pub fn setup(info: Init, dir: ?[]const u8) Allocator {
    assert(counter == null);
    counter = core.Counter.init(info.gpa);
    io, gpa = .{ info.io, counter.?.allocator() };
    language = backend.readLanguage(info, &languageBuffer);
    var seed: u64 = undefined;
    io.random(std.mem.asBytes(&seed));
    random.init(seed);
    if (dir) |name| {
        storage.dataPath = backend.dataPath(info, name, &storage.pathBuffer);
    }
    switch (builtin.os.tag) {
        .linux, .macos, .ios => posixTime.tzset(),
        else => {},
    }
    return gpa;
}

/// 当前帧号，首帧开始前为 0。
pub fn frameCount() u64 {
    return frame;
}

pub fn advanceFrame() void {
    frame +%= 1;
}

pub const random = struct {
    var prng: std.Random.DefaultPrng = undefined;

    pub fn init(seed: u64) void {
        prng = .init(seed);
    }

    fn get() std.Random {
        return prng.random();
    }

    pub fn float(min: f32, max: f32) f32 {
        return get().float(f32) * (max - min) + min;
    }

    pub fn int(T: type, min: T, max: T) T {
        return get().intRangeLessThan(T, min, max);
    }

    /// 只采样一次，返回 [min, max) 内的整数，分布可能有偏。
    pub fn intBiased(T: type, min: T, max: T) T {
        return get().intRangeLessThanBiased(T, min, max);
    }

    pub fn intMost(T: type, min: T, max: T) T {
        return get().intRangeAtMost(T, min, max);
    }

    /// 只采样一次，返回 [min, max] 内的整数，分布可能有偏。
    pub fn intMostBiased(T: type, min: T, max: T) T {
        return get().intRangeAtMostBiased(T, min, max);
    }

    pub fn enumValue(comptime EnumType: type) EnumType {
        return get().enumValue(EnumType);
    }

    pub fn boolean() bool {
        return get().boolean();
    }
};

pub const MemoryStats = struct {
    used: usize, // 当前分配的字节数。
    peak: usize, // 初始化以来分配字节数的峰值。
};

/// 返回内存统计副本，各项独立读取，不保证来自同一时刻。
pub fn memoryStats() MemoryStats {
    const memory = &counter.?;
    return .{
        .used = memory.used.load(.monotonic),
        .peak = memory.max.load(.monotonic),
    };
}

/// 获取当前 Unix 时间戳；需要先调用 zhu.setup。
pub fn timestamp() std.Io.Timestamp {
    return std.Io.Timestamp.now(io, .real);
}

/// 获取当前本地日期和时间；需要先调用 zhu.setup。
pub fn now() DateTime {
    return localTime(timestamp());
}

/// 使用本地时区转换指定时刻；需要先调用 zhu.setup。
/// 不主动刷新运行期间的时区设置。
/// 调用方保证日期在平台支持范围内，系统转换须成功。
pub fn localTime(value: std.Io.Timestamp) DateTime {
    // 向下取整，保证纪元前不足一秒的时间仍落在前一秒。
    const seconds: i64 = @intCast(@divFloor(value.nanoseconds, std.time.ns_per_s));
    return switch (builtin.os.tag) {
        .linux, .macos, .ios => posixTime.localTime(seconds),
        .windows => @import("windows.zig").localTime(seconds),
        .emscripten => @import("web.zig").localTime(seconds),
        else => @compileError("local time is not supported on this platform"),
    };
}

// Sokol 的 free 不传长度，在指针前保存分配长度并保持 C 对齐。
const cAlign = std.mem.Alignment.of(std.c.max_align_t);
const headerSize = std.mem.alignForward(usize, @sizeOf(usize), cAlign.toByteUnits());

fn sokolAlloc(len: usize, _: ?*anyopaque) callconv(.c) ?*anyopaque {
    if (len == 0) return null;
    const size = std.math.add(usize, headerSize, len) catch return null;
    const base = gpa.rawAlloc(size, cAlign, @returnAddress()) orelse return null;
    @as(*usize, @ptrCast(@alignCast(base))).* = size;
    return @ptrCast(base + headerSize);
}

fn sokolFree(ptr: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    const base = @as([*]u8, @ptrCast(ptr orelse return)) - headerSize;
    const size: *const usize = @ptrCast(@alignCast(base));
    gpa.rawFree(base[0..size.*], cAlign, @returnAddress());
}

pub fn sokolAllocator(comptime T: type) T {
    return .{ .alloc_fn = sokolAlloc, .free_fn = sokolFree };
}

pub fn run(base: sk.app.Desc, comptime ime: bool, comptime enableGamepad: bool) void {
    var desc = base;
    if (isMobile) desc.enable_clipboard = false;

    if (ime) {
        textInput.state = .idle;
        // Web 要先于 Sokol 注册事件，Android 此时仍在 UI 线程。
        if (isWeb or builtin.abi.isAndroid()) backend.textInput.init();
        if (builtin.os.tag == .linux and !builtin.abi.isAndroid()) {
            desc.x11.native_event_cb = backend.textInput.handleEvent;
        }
    } else if (builtin.os.tag == .windows) {
        _ = backend.ImmDisableIME(-1);
    }
    if (!builtin.abi.isAndroid()) return sk.app.run(desc);
    if (enableGamepad) desc.android.native_event_cb = backend.gamepad.handleEvent;
    android.desc = desc;
}

pub fn deinit() void {
    if (builtin.abi.isAndroid()) backend.deinit();
}

// 浏览器查询主要指针类型，移动平台默认推测没有实体键盘。
pub fn mayNotHaveKeyboard() bool {
    if (isWeb) return web.zhu_coarse_pointer() != 0;
    return isMobile;
}

// Linux、Android 和 Apple 共用 POSIX 的本地时间接口。
const posixTime = struct {
    // Linux、Android 和 Apple 的 struct tm；尾部偏移使用各平台的 C long。
    const Tm = extern struct {
        second: c_int,
        minute: c_int,
        hour: c_int,
        day: c_int,
        month: c_int,
        year: c_int,
        weekDay: c_int,
        yearDay: c_int,
        isDst: c_int,
        offset: c_long,
        zone: ?[*:0]const u8,
    };

    extern "c" fn tzset() void;
    extern "c" fn localtime_r(*const std.c.time_t, *Tm) ?*Tm;
    extern "c" fn __localtime64_r(*const i64, *Tm) ?*Tm;

    fn localTime(seconds: i64) DateTime {
        var result: Tm = undefined;
        // 32 位 musl 的 time.h 将 localtime_r 重定向到 64 位时间接口。
        if (builtin.abi.isMusl() and @sizeOf(std.c.time_t) == 4) {
            assert(__localtime64_r(&seconds, &result) != null);
        } else {
            const value: std.c.time_t = @intCast(seconds);
            assert(localtime_r(&value, &result) != null);
        }
        return .{
            .year = result.year + 1900,
            .month = result.month + 1,
            .day = result.day,
            .hour = result.hour,
            .minute = result.minute,
            .second = result.second,
            .utcOffset = @intCast(result.offset),
        };
    }
};
