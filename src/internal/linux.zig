//! Linux 平台接口，构建和运行都不依赖 C 头文件。
//! FreeType 对象由库分配；这里只声明读取字段所需的结构体前缀。
const std = @import("std");

const core = @import("core.zig");
const platform = @import("platform.zig");

const Init = std.process.Init;

pub fn readLanguage(info: Init, buf: []u8) ?[]const u8 {
    const tag = preferredTag(info.environ_map, buf.len) orelse return null;
    if (std.mem.eql(u8, tag, "C") or std.mem.eql(u8, tag, "POSIX")) return null;
    for (tag, 0..) |c, i| buf[i] = if (c == '_') '-' else c;
    return buf[0..tag.len];
}

fn preferredTag(env: *const std.process.Environ.Map, limit: usize) ?[]const u8 {
    if (env.get("LANGUAGE")) |value| {
        var parts = std.mem.tokenizeScalar(u8, value, ':');
        while (parts.next()) |locale| {
            if (localeTag(locale, limit)) |tag| return tag;
        }
    }
    for ([_][]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" }) |key| {
        const locale = env.get(key) orelse continue;
        if (localeTag(locale, limit)) |tag| return tag;
    }
    return null;
}

fn localeTag(locale: []const u8, limit: usize) ?[]const u8 {
    const end = std.mem.findAny(u8, locale, ".@") orelse locale.len;
    if (end == 0 or end > limit) return null;
    return locale[0..end];
}

pub const gamepad = struct {
    const State = platform.gamepad.State;
    const GamepadButton = platform.gamepad.Button;

    const linux = std.os.linux;

    const wordBits = @bitSizeOf(usize);
    const Keys = [0x300 / wordBits]usize;
    const Button = enum(u16) {
        south = 0x130,
        east = 0x131,
        north = 0x133,
        west = 0x134,
        lb = 0x136,
        rb = 0x137,
        lt = 0x138,
        rt = 0x139,
        back = 0x13a,
        start = 0x13b,
        home = 0x13c,
        l3 = 0x13d,
        r3 = 0x13e,
        up = 0x220,
        down = 0x221,
        left = 0x222,
        right = 0x223,
    };
    const Axis = enum(u8) {
        x = 0,
        y = 1,
        z = 2,
        rx = 3,
        ry = 4,
        rz = 5,
        hatX = 0x10,
        hatY = 0x11,
        hat1X = 0x12,
        hat1Y = 0x13,
        hat2X = 0x14,
        hat2Y = 0x15,
    };
    const AxisInfo = extern struct {
        value: i32,
        min: i32,
        max: i32,
        fuzz: i32,
        flat: i32,
        resolution: i32,

        fn unit(self: AxisInfo) f32 {
            const range: f32 = @floatFromInt(@as(i64, self.max) - self.min);
            const value: f32 = @floatFromInt(@as(i64, self.value) - self.min);
            return std.math.clamp(value / range, 0, 1);
        }
    };

    const Device = struct { id: u32, fd: linux.fd_t };
    var devices: [4]?Device = @splat(null);
    var scanDelay: f32 = 0;

    pub fn deinit() void {
        for (devices) |slot| {
            if (slot) |device| _ = linux.close(device.fd);
        }
    }

    pub fn poll(delta: f32) State {
        scanDelay -= delta;
        if (scanDelay <= 0) {
            scanDelay = 1;
            scanDevices();
        }

        var state: State = .{};
        for (&devices) |*slot| {
            const device = slot.* orelse continue;
            if (readState(device.fd)) |sample| {
                state.merge(sample);
                continue;
            }
            _ = linux.close(device.fd);
            slot.* = null;
            scanDelay = 0;
        }
        return state;
    }

    fn scanDevices() void {
        var free = freeSlot() orelse return;
        const flags: linux.O = .{ .DIRECTORY = true, .CLOEXEC = true };
        const opened = linux.openat(linux.AT.FDCWD, "/dev/input", flags, 0);
        if (linux.errno(opened) != .SUCCESS) return;
        const dir: linux.fd_t = @intCast(opened);
        defer _ = linux.close(dir);

        var buffer: [1024]u8 align(@alignOf(linux.dirent64)) = undefined;
        while (true) {
            const len = linux.getdents64(dir, &buffer, buffer.len);
            if (linux.errno(len) != .SUCCESS or len == 0) return;
            var offset: usize = 0;
            entries: while (offset < len) {
                const ptr = &buffer[offset];
                const entry: *const linux.dirent64 = @ptrCast(@alignCast(ptr));
                offset += entry.reclen;
                const name: [*:0]const u8 = @ptrCast(&entry.name);
                const suffix = std.mem.cutPrefix(u8, std.mem.span(name), "event") orelse
                    continue;
                const id = std.fmt.parseInt(u32, suffix, 10) catch continue;
                for (devices) |slot| {
                    if (slot) |device| if (device.id == id) continue :entries;
                }
                const fd = openGamepad(dir, name) orelse continue;
                free.* = .{ .id = id, .fd = fd };
                free = freeSlot() orelse return;
            }
        }
    }

    fn freeSlot() ?*?Device {
        for (&devices) |*slot| if (slot.* == null) return slot;
        return null;
    }

    fn openGamepad(dir: linux.fd_t, name: [*:0]const u8) ?linux.fd_t {
        const flags: linux.O = .{ .NONBLOCK = true, .CLOEXEC = true };
        const opened = linux.openat(dir, name, flags, 0);
        if (linux.errno(opened) != .SUCCESS) return null;
        const fd: linux.fd_t = @intCast(opened);
        var supported: Keys = @splat(0);
        // EVIOCGBIT(EV_KEY): BTN_GAMEPAD 是 BTN_SOUTH 的别名。
        if (read(fd, 0x21, &supported) and hasButton(&supported, .south) and
            axis(fd, .x) != null and axis(fd, .y) != null) return fd;
        _ = linux.close(fd);
        return null;
    }

    fn readState(fd: linux.fd_t) ?State {
        var keys: Keys = @splat(0);
        if (!read(fd, 0x18, &keys)) return null; // EVIOCGKEY
        const x = axis(fd, .x) orelse return null;
        const y = axis(fd, .y) orelse return null;
        var state: State = .{
            .leftStick = .xy(2 * x.unit() - 1, 2 * y.unit() - 1),
            .rightStick = .xy(stickAxis(fd, .rx), stickAxis(fd, .ry)),
            .triggers = .{
                trigger(fd, .z, .hat2Y, hasButton(&keys, .lt)),
                trigger(fd, .rz, .hat2X, hasButton(&keys, .rt)),
            },
        };
        inline for (std.enums.values(GamepadButton)) |button| {
            state.set(button, hasButton(&keys, @field(Button, @tagName(button))));
        }
        // 驱动可能把方向键表示为按键，也可能表示为 HAT0 轴。
        if (axis(fd, .hatX)) |hat| {
            if (hat.value < 0) state.set(.left, true);
            if (hat.value > 0) state.set(.right, true);
        }
        if (axis(fd, .hatY)) |hat| {
            if (hat.value < 0) state.set(.up, true);
            if (hat.value > 0) state.set(.down, true);
        }
        if (axis(fd, .hat1Y)) |hat| {
            if (hat.unit() >= 0.5) state.set(.lb, true);
        }
        if (axis(fd, .hat1X)) |hat| {
            if (hat.unit() >= 0.5) state.set(.rb, true);
        }
        return state;
    }

    fn stickAxis(fd: linux.fd_t, index: Axis) f32 {
        const value = axis(fd, index) orelse return 0;
        return 2 * value.unit() - 1;
    }

    fn trigger(fd: linux.fd_t, primary: Axis, fallback: Axis, down: bool) f32 {
        // Xbox 驱动常用 Z/RZ，其他设备也可能使用 HAT2 或数字按键。
        if (axis(fd, fallback) orelse axis(fd, primary)) |value| return value.unit();
        return if (down) 1 else 0;
    }

    fn hasButton(keys: *const Keys, button: Button) bool {
        const code: usize = @backingInt(button);
        const bit = @as(usize, 1) << @intCast(code % wordBits);
        return keys[code / wordBits] & bit != 0;
    }

    fn axis(fd: linux.fd_t, index: Axis) ?AxisInfo {
        var value: AxisInfo = undefined;
        if (!read(fd, 0x40 + @backingInt(index), &value)) return null;
        // IOCTL 对设备上不存在的轴也可能返回全零。
        return if (value.max > value.min) value else null;
    }

    fn read(fd: linux.fd_t, code: u8, out: anytype) bool {
        const request = linux.IOCTL.IOR('E', code, @TypeOf(out.*));
        return linux.errno(linux.ioctl(fd, request, @intFromPtr(out))) == .SUCCESS;
    }
};

// 当前平台的用户数据目录，路径写入调用方缓冲区。
pub fn dataPath(info: Init, name: []const u8, buf: []u8) []const u8 {
    if (info.environ_map.get("XDG_DATA_HOME")) |base| {
        if (std.Io.Dir.path.isAbsolute(base))
            return core.format(buf, "{s}/{s}", .{ base, name });
    }
    const home = info.environ_map.get("HOME") orelse @panic("HOME not set");
    return core.format(buf, "{s}/.local/share/{s}", .{ home, name });
}

// Linux 系统字体的单例状态，字形缓存由 text 管理。
pub const font = struct {
    const Char = platform.font.Char;
    const Buffer = platform.font.Buffer;
    const Metrics = platform.font.Metrics;
    const Option = platform.font.Option;

    var library: FT_Library = null; // 当前后端独占的 FreeType 实例。
    var face: FT_Face = null; // 只打开匹配到的一个字体，不做缺字回退。

    // 按字体名称、字重和中文偏好匹配一个字体，找不到或打不开就终止。
    // 返回写入的名称字节数；查询不到名称时返回零。
    pub fn open(option: Option, nameBuffer: []u8) usize {
        const config = FcInitLoadConfigAndFonts() orelse
            @panic("font config unavailable");
        defer FcConfigDestroy(config);
        if (FT_Init_FreeType(&library) != 0) @panic("font library unavailable");

        const pattern = FcPatternCreate() orelse
            @panic("fontconfig: failed to create font pattern");
        defer FcPatternDestroy(pattern);
        if (FcPatternAddString(pattern, "family", option.family.ptr) == 0)
            @panic("fontconfig: failed to add font family");
        // 默认按简体中文匹配，避免优先选到日文字形。
        if (FcPatternAddString(pattern, "lang", "zh-cn") == 0)
            @panic("fontconfig: failed to add font language");
        // Fontconfig 的普通和加粗字重分别是 80、200。
        const weight: c_int = switch (option.weight) {
            .normal => 80,
            .bold => 200,
        };
        if (FcPatternAddInteger(pattern, "weight", weight) == 0)
            @panic("fontconfig: failed to add font weight");
        // 0 对应 FcMatchPattern，应用查询条件的配置规则。
        if (FcConfigSubstitute(config, pattern, 0) == 0)
            @panic("fontconfig: failed to apply font rules");
        FcDefaultSubstitute(pattern);

        var result: FcResult = undefined;
        const matched = FcFontMatch(config, pattern, &result) orelse
            @panic("font unavailable");
        defer FcPatternDestroy(matched);
        if (result != 0) @panic("font unavailable");

        var path: [*c]u8 = null;
        var index: c_int = 0;
        if (FcPatternGetString(matched, "file", 0, &path) != 0 or
            FcPatternGetInteger(matched, "index", 0, &index) != 0)
            @panic("font file unavailable");
        const err = FT_New_Face(library, @ptrCast(path), index, &face);
        if (err != 0) std.debug.panic(
            "freetype: failed to open font {s}, index {}, error {}",
            .{ std.mem.span(path), index, err },
        );
        // FT_ENCODING_UNICODE 使用四字节标签 'unic'。
        if (FT_Select_Charmap(face, 0x756e6963) != 0)
            @panic("font unicode unavailable");
        // 匹配结果的名称必须在释放 Fontconfig 对象前复制。
        var name: [*c]u8 = null;
        if (FcPatternGetString(matched, "family", 0, &name) != 0) return 0;
        const selected = std.mem.span(name);
        if (selected.len > nameBuffer.len) return 0;
        @memcpy(nameBuffer[0..selected.len], selected);
        return selected.len;
    }

    // 关闭唯一的字体及其 FreeType 实例。
    pub fn close() void {
        _ = FT_Done_Face(face);
        _ = FT_Done_FreeType(library);
    }

    // 以 1/64 点设置字号，并读取基线和行高度量。
    pub fn resize(size: f32) Metrics {
        // FreeType 的 26.6 定点数有 6 位小数，换算时使用 64。
        // 点制规定每英寸 72 点；选择 72 DPI，使点数直接对应目标像素数。
        const charSize: c_long = @intFromFloat(@round(size * 64));
        if (FT_Set_Char_Size(face, 0, charSize, 72, 72) != 0)
            @panic("font size unavailable");
        const faceMetrics = face.*.size.*.metrics;
        const height = @as(f32, @floatFromInt(faceMetrics.height)) / 64;
        return .{
            .ascent = @as(f32, @floatFromInt(faceMetrics.ascender)) / 64,
            .descent = -@as(f32, @floatFromInt(faceMetrics.descender)) / 64,
            .height = @max(size, height),
        };
    }

    // 使用选定字体生成白色 RGBA，缺字暂用该字体的缺字字形。
    pub fn pixels(code: u32, buffer: *Buffer) Char {
        const glyph = FT_Get_Char_Index(face, code);
        // FT_LOAD_RENDER 在加载时直接生成位图。
        if (FT_Load_Glyph(face, glyph, 1 << 2) != 0)
            @panic("font glyph unavailable");

        const slot = face.*.glyph.*;
        const bitmap = slot.bitmap;
        const char = Char{
            .rect = .{
                .min = .{
                    .x = @floatFromInt(slot.bitmap_left),
                    .y = -@as(f32, @floatFromInt(slot.bitmap_top)),
                },
                .size = .xy(@floatFromInt(bitmap.width), @floatFromInt(bitmap.rows)),
            },
            .advance = @as(f32, @floatFromInt(slot.advance.x)) / 64,
        };
        if (bitmap.width == 0 or bitmap.rows == 0) return char;

        const width: usize = bitmap.width;
        const height: usize = bitmap.rows;
        const stride = (width + 2) * 4;
        buffer.resize(width, height);
        const data = buffer.data;
        // 2 是灰度位图，1 是单色位图。
        if (bitmap.pixel_mode != 2 and bitmap.pixel_mode != 1)
            @panic("unsupported font pixel mode");

        if (bitmap.pixel_mode == 2 and bitmap.pitch == width) {
            buffer.alpha(bitmap.buffer[0 .. width * height]);
            return char;
        }
        const pitch: usize = @abs(bitmap.pitch);
        for (0..height) |y| {
            const row = if (bitmap.pitch < 0) height - 1 - y else y;
            const source = bitmap.buffer + row * pitch;
            for (0..width) |x| {
                const alpha: u8 = if (bitmap.pixel_mode == 2)
                    source[x]
                else if (source[x / 8] & (@as(u8, 128) >> @intCast(x % 8)) != 0)
                    255
                else
                    0;
                const offset = (y + 1) * stride + (x + 1) * 4;
                @memset(data[offset..][0..4], alpha);
            }
        }
        return char;
    }
};

pub const FcConfig = opaque {};
pub const FcPattern = opaque {};
pub const FcResult = c_uint;

pub extern fn FcInitLoadConfigAndFonts() ?*FcConfig;
pub extern fn FcConfigDestroy(*FcConfig) void;
pub extern fn FcPatternCreate() ?*FcPattern;
pub extern fn FcPatternDestroy(*FcPattern) void;
pub extern fn FcPatternAddString(*FcPattern, [*:0]const u8, [*:0]const u8) c_int;
pub extern fn FcPatternAddInteger(*FcPattern, [*:0]const u8, c_int) c_int;
pub extern fn FcConfigSubstitute(*FcConfig, *FcPattern, c_uint) c_int;
pub extern fn FcDefaultSubstitute(*FcPattern) void;
pub extern fn FcFontMatch(*FcConfig, *FcPattern, *FcResult) ?*FcPattern;
pub extern fn FcPatternGetString(
    *const FcPattern,
    [*:0]const u8,
    c_int,
    *[*c]u8,
) FcResult;
pub extern fn FcPatternGetInteger(
    *const FcPattern,
    [*:0]const u8,
    c_int,
    *c_int,
) FcResult;

pub const FT_Library = ?*opaque {};
pub const FT_Face = [*c]Face;

pub extern fn FT_Init_FreeType(*FT_Library) c_int;
pub extern fn FT_Done_FreeType(FT_Library) c_int;
pub extern fn FT_New_Face(FT_Library, [*:0]const u8, c_long, *FT_Face) c_int;
pub extern fn FT_Done_Face(FT_Face) c_int;
pub extern fn FT_Select_Charmap(FT_Face, c_uint) c_int;
pub extern fn FT_Set_Char_Size(FT_Face, c_long, c_long, c_uint, c_uint) c_int;
pub extern fn FT_Get_Char_Index(FT_Face, c_ulong) c_uint;
pub extern fn FT_Load_Glyph(FT_Face, c_uint, i32) c_int;

// FT_FaceRec 只读取 glyph、size；Linux 64/32 位的 glyph 偏移是 152/84。
const Face = extern struct {
    beforeGlyph: [if (@sizeOf(usize) == 8) 152 else 84]u8,
    glyph: [*c]GlyphSlot,
    size: [*c]Size,
};

// FT_SizeRec 只读取基线和行高；度量使用 26.6 定点数。
const Size = extern struct {
    beforeMetrics: [3]?*anyopaque, // 跳过 face 和 generic 的两个指针。
    metrics: extern struct {
        beforeAscent: [3]c_long, // 跳过 ppem、对齐填充和两个缩放值。
        ascender: c_long,
        descender: c_long,
        height: c_long,
    },
};

// FT_GlyphSlotRec 只读取步进、位图和相对基线的位置。
const GlyphSlot = extern struct {
    beforeAdvance: [16]c_long, // 跳过对象指针、通用数据和字形度量。
    advance: extern struct { x: c_long, y: c_long },
    beforeBitmap: c_uint, // 跳过字形格式，位图按指针对齐。
    bitmap: extern struct {
        rows: c_uint,
        width: c_uint,
        pitch: c_int,
        buffer: [*c]u8,
        beforeMode: [2]u8, // 跳过灰阶数量。
        pixel_mode: u8,
        // 跳过调色板模式、对齐填充和指针，保持内嵌位图的完整大小。
        afterMode: [2 * @sizeOf(usize) - 3]u8,
    },
    bitmap_left: c_int,
    bitmap_top: c_int,
};

// Sokol 的 X11 后端仅提供转换后的键码，XIM 必须先收到原始 XEvent。
pub const textInput = struct {
    const app = @import("sokol").app;
    const Ptr = *anyopaque;
    const Event = extern struct { kind: c_int };
    const Point = extern struct { x: i16, y: i16 };
    var im: ?Ptr = null;
    var ic: ?Ptr = null;

    extern fn XNextEvent(Ptr, *Event) c_int;
    extern fn XFilterEvent(*Event, c_ulong) c_int;
    extern fn XSetLocaleModifiers([*:0]const u8) ?[*:0]const u8;
    extern fn XOpenIM(Ptr, ?Ptr, ?Ptr, ?Ptr) ?Ptr;
    extern fn XCloseIM(Ptr) c_int;
    extern fn XCreateIC(Ptr, ...) ?Ptr;
    extern fn XDestroyIC(Ptr) void;
    extern fn XSetICFocus(Ptr) void;
    extern fn XUnsetICFocus(Ptr) void;
    extern fn XSetICValues(Ptr, ...) ?Ptr;
    extern fn XVaCreateNestedList(c_int, ...) ?Ptr;
    extern fn XFree(Ptr) c_int;
    extern fn Xutf8LookupString(Ptr, *Event, [*]u8, c_int, ?*c_ulong, *c_int) c_int;

    pub fn start() void {
        _ = std.c.setlocale(.CTYPE, "");
        _ = XSetLocaleModifiers("");
        im = XOpenIM(@constCast(app.x11GetDisplay().?), null, null, null);
        const method = im orelse return;
        const spot: Point = .{ .x = 0, .y = 0 };
        const end: ?Ptr = null;
        const attrs = XVaCreateNestedList(0, "spotLocation", &spot, end) orelse return;
        defer _ = XFree(attrs);
        const window = @intFromPtr(app.x11GetWindow().?);
        // 优先指定候选位置，回退到输入法自行管理预编辑区。
        const position: c_ulong = 0x0400 | 0x0004;
        const nothing: c_ulong = 0x0400 | 0x0008;
        ic = XCreateIC(method, "clientWindow", window, "inputStyle", position, //
            "preeditAttributes", attrs, end) orelse
            XCreateIC(method, "clientWindow", window, "inputStyle", nothing, end);
        if (ic) |context| XSetICFocus(context);
    }

    pub fn setRect(rect: @import("math.zig").Rect) void {
        const context = ic orelse return;
        const spot: Point = .{
            .x = @intFromFloat(rect.min.x),
            .y = @intFromFloat(rect.min.y + rect.size.y),
        };
        const end: ?Ptr = null;
        const attrs = XVaCreateNestedList(0, "spotLocation", &spot, end) orelse return;
        defer _ = XFree(attrs);
        _ = XSetICValues(context, "preeditAttributes", attrs, end);
    }

    pub fn stop() void {
        if (ic) |context| XDestroyIC(context);
        if (im) |method| _ = XCloseIM(method);
        ic = null;
        im = null;
    }

    // Sokol 按 XPending 的计数取事件，消费后清空类型，不能多取一次。
    fn next(display: Ptr, event: *Event) callconv(.c) c_int {
        const result = XNextEvent(display, event);
        const context = ic orelse return result;
        switch (event.kind) {
            9 => XSetICFocus(context),
            10 => XUnsetICFocus(context),
            33 => return result, // Sokol 已对 ClientMessage 调用 XFilterEvent。
            else => {},
        }
        if (XFilterEvent(event, 0) != 0) {
            event.kind = 0;
        } else if (event.kind == 2) {
            var buf: [128]u8 = undefined;
            var status: c_int = 0;
            var len = Xutf8LookupString(context, event, &buf, buf.len, null, &status);
            const overflow = status == -1;
            const bytes = if (overflow)
                std.heap.c_allocator.alloc(u8, @intCast(len)) catch return result
            else
                buf[0..];
            defer if (overflow) std.heap.c_allocator.free(bytes);
            if (overflow) {
                len = Xutf8LookupString(context, event, bytes.ptr, len, null, &status);
            }
            if ((status == 2 or status == 4) and len > 0 and bytes[0] >= 32) {
                platform.textInput.commit(bytes[0..@intCast(len)]);
                event.kind = 0;
            }
        }
        return result;
    }

    comptime {
        @export(&next, .{ .name = "zhu_next_event" });
    }
};
