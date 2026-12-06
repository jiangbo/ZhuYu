//! 文件加载、资源解码与 zlib 解压：路径去重、资源包和借用切片。
//! 原生后台读取和解码，主线程交付结果；Web 在主线程解码。
//! 基准随 Sokol 依赖更新；升级时检查上游差异并同步适用修复。
//! 上游基准（floooh/sokol）：
//! https://github.com/floooh/sokol/commit/efeb77603e24daea7d1dd6445b9358bb5d82533b
//! 对应 sokol-zig 提交：3990b6629704f988041ac7e76ed010348eabd098。
const std = @import("std");
const builtin = @import("builtin");
const options = @import("options");

const platform = @import("platform.zig");
const web = @import("web.zig");
const image = @import("image.zig");
const vorbis = @import("vorbis.zig");
const oom = @import("core.zig").oom;

const packFooterSize = 12;
const packTailSize = packFooterSize + @sizeOf(u32);

pub const Id = u32;
pub fn id(path: []const u8) Id {
    return std.hash.Fnv1a_32.hash(path);
}

pub const Pack = struct {
    path: []const u8,
    size: u32,
    zpkSize: ?u32 = null, // 压缩文件大小，包含 ZPK0 包头。
    crc: u32,
    files: []const File,

    pub const File = struct { id: Id, offset: u32, size: u32 };
};

pub const Content = union(enum) {
    bytes: []const u8,
    image: image.Image,
    sound: vorbis.Sound,
};
pub const Kind = enum { bytes, zlib, zpk, image, sound };
pub const Option = struct {
    kind: Kind = .bytes,
    // 成功回调结束后释放自己拥有的结果；false 时由接收方负责释放。
    // 包内 bytes 仍是借用数据，由资源包管理。
    free: bool = true,
};
const Handler = *const fn (u64, [:0]const u8, anyerror!Content) void;
const LoadHandler = fn (u64, [:0]const u8, Content) void;
const Record = union(enum) { bytes: []const u8, used };

const Request = struct {
    path: [:0]const u8,
    data: ?[]const u8 = null,
    packFile: ?Pack.File = null,
    index: u64,
    handler: Handler,
    option: Option,
};

const Slot = struct {
    state: std.atomic.Value(enum(u8) { idle, load, done }) = .init(.idle),
    request: Request = undefined,
    result: anyerror!Content = undefined,
    needsFree: bool = false, // 当前数据是否由槽位负责释放。

    fn freeResult(self: *Slot) void {
        if (!self.needsFree) return;
        defer self.needsFree = false;
        switch (self.result catch return) {
            .bytes => |data| gpa.free(data),
            .image => |decoded| gpa.free(decoded.data),
            .sound => |source| source.deinit(gpa),
        }
    }
};

var gpa: std.mem.Allocator = undefined;
var io: std.Io = undefined;
// 仅主线程访问。
var records: std.AutoHashMapUnmanaged(Id, Record) = .empty;
var ownedPacks: std.ArrayList([]const u8) = .empty;
var mapping: ?std.Io.File.MemoryMap = null;

// 仅主线程访问的等待队列。
var queue: std.ArrayList(Request) = .empty;
// 原生端 2 个槽位控内存；Web 端 4 路下载，交付时再解码。
var slots: [if (platform.isWeb) 4 else 2]Slot = @splat(.{});
var pack: ?Pack = null;
var packBytes: ?[]const u8 = null; // 等待文件包就绪的请求借用此切片。
var zlibBuffer: []u8 = &.{};
var started: bool = false; // 仅主线程读写加载器生命周期。

pub fn setup(fileIo: std.Io, gpa_: std.mem.Allocator) void {
    io = fileIo;
    gpa = gpa_;
}

// 加载文件包或可执行文件末尾的资源包。
pub fn init(pack_: ?Pack) void {
    std.debug.assert(!started);
    if (options.append) {
        std.debug.assert(pack_ == null);
        return initExecutable() catch |err| {
            std.debug.panic("asset pack init failed: {}", .{err});
        };
    }
    const cfg = pack_ orelse return;
    if (records.contains(id(cfg.path))) @panic("duplicate pack path");
    tryLoad(cfg.path, 0, packLoaded, .{
        .kind = if (cfg.zpkSize != null) .zpk else .bytes,
        .free = false,
    });
    pack = cfg;
}

fn packLoaded(_: u64, path: [:0]const u8, result: anyerror!Content) void {
    const content = result catch |err| loadFailed(path, err);
    const bytes = content.bytes;
    addOwnedPack(bytes, pack.?) catch |err| loadFailed(path, err);
    packBytes = bytes;
}

fn initExecutable() !void {
    const exe = try std.process.openExecutable(io, .{});
    errdefer exe.close(io);
    const stat = try exe.stat(io);
    var mapped = try exe.createMemoryMap(io, .{
        .len = @intCast(stat.size),
        .protection = .{ .read = true },
        .populate = false,
    });
    errdefer mapped.destroy(io);
    try addPack(mapped.memory);
    mapping = mapped;
}

pub fn addZpk(bytes: []const u8) !void {
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    const raw = try inflateZpk(bytes, window, null);
    try addOwnedPack(raw, null);
}

// 接管 fetch 分配的整包缓冲区。校验失败时立即释放。
fn addOwnedPack(bytes: []const u8, config: ?Pack) !void {
    errdefer gpa.free(bytes);
    if (bytes.len < packTailSize) return error.InvalidAssetPack;
    const tail = bytes[bytes.len - packTailSize ..];
    const storedSize = std.mem.readInt(u32, tail[8..12], .little);
    if (storedSize != bytes.len) return error.InvalidAssetPack;
    if (config) |cfg| {
        const crc = std.mem.readInt(u32, tail[0..4], .little);
        if (storedSize != cfg.size or crc != cfg.crc) return error.InvalidAssetPack;
    }
    try ownedPacks.ensureUnusedCapacity(gpa, 1);
    try addPack(bytes);
    ownedPacks.appendAssumeCapacity(bytes);
}

pub fn addPack(bytes: []const u8) error{InvalidAssetPack}!void {
    const entrySize = 12;
    if (bytes.len < packTailSize or !std.mem.endsWith(u8, bytes, "b0b0")) {
        return error.InvalidAssetPack;
    }
    const footer = bytes[bytes.len - packFooterSize ..];
    const fileCount = std.mem.readInt(u32, footer[0..4], .little);
    const size = std.mem.readInt(u32, footer[4..8], .little);
    if (size < packTailSize or size > bytes.len) return error.InvalidAssetPack;
    if (fileCount > (size - packTailSize) / entrySize) return error.InvalidAssetPack;
    const crcStart = bytes.len - packTailSize;
    const indexStart = crcStart - fileCount * entrySize;
    const crc = std.mem.readInt(u32, bytes[crcStart..][0..4], .little);
    var checksum = std.hash.Crc32.init();
    checksum.update(bytes[indexStart..crcStart]);
    checksum.update(footer[0..8]);
    if (checksum.final() != crc) return error.InvalidAssetPack;
    const data = bytes[bytes.len - size .. indexStart];
    const entries = std.mem.bytesAsSlice([entrySize]u8, bytes[indexStart..crcStart]);
    for (entries) |*entry| {
        const offset = std.mem.readInt(u32, entry[4..8], .little);
        const length = std.mem.readInt(u32, entry[8..12], .little);
        if (@as(u64, offset) + length > data.len) return error.InvalidAssetPack;
    }

    var added: usize = 0;
    for (entries) |*entry| {
        const hash = std.mem.readInt(u32, entry[0..4], .little);
        const record = records.getOrPut(gpa, hash) catch oom();
        if (record.found_existing) continue;
        const offset = std.mem.readInt(u32, entry[4..8], .little);
        const length = std.mem.readInt(u32, entry[8..12], .little);
        record.value_ptr.* = .{ .bytes = data[offset..][0..length] };
        added += 1;
    }
    std.log.info("asset pack added {} of {} entries", .{ added, fileCount });
}

pub fn count() usize {
    return records.count();
}

pub fn load(path: []const u8, index: u64, handler: LoadHandler, option: Option) void {
    tryLoad(path, index, struct {
        fn done(handle: u64, file: [:0]const u8, result: anyerror!Content) void {
            handler(handle, file, result catch |err| loadFailed(file, err));
        }
    }.done, option);
}

fn loadFailed(path: []const u8, err: anyerror) noreturn {
    std.debug.panic("assets load failed, path: {s}, error: {}", .{ path, err });
}

// 同一路径只成功加载一次；所有结果由 update 交付。
// 单项资源卸载涉及异步请求和资源引用的生命周期，等有实际需求时再实现。
pub fn tryLoad(path: []const u8, index: u64, handler: Handler, option: Option) void {
    const fileId = id(path);
    const entry = records.getOrPut(gpa, fileId) catch oom();
    var data: ?[]const u8 = null;
    var packFile: ?Pack.File = null;
    if (entry.found_existing) {
        data = switch (entry.value_ptr.*) {
            .bytes => |bytes| bytes,
            .used => std.debug.panic("already requested: {s}", .{path}),
        };
    } else packFile = findPackFile(fileId);
    entry.value_ptr.* = .used;
    std.log.info("loading {s}", .{path});
    // 首次请求时启动加载器；Web 通过 JS 发起请求，不创建线程。
    if (!started) {
        if (!platform.isWeb) Native.start();
        started = true;
    }
    queue.append(gpa, .{
        .path = gpa.dupeSentinel(u8, path, 0) catch oom(),
        .data = data,
        .packFile = packFile,
        .index = index,
        .handler = handler,
        .option = option,
    }) catch oom();
}

fn findPackFile(fileId: Id) ?Pack.File {
    const config = pack orelse return null;
    const files = config.files;
    const index = std.sort.binarySearch(Pack.File, files, fileId, struct {
        fn compare(fid: Id, file: Pack.File) std.math.Order {
            return std.math.order(fid, file.id);
        }
    }.compare);
    return files[index orelse return null];
}

// 主线程接收结果并补充请求，回调可以继续提交资源加载。
pub fn update() void {
    if (!started) return;
    var needWake = false;
    var decoded = false; // web 限制每帧解码一个资源，避免解码多个帧率不稳。
    for (&slots, 0..) |*slot, lane| blk: switch (slot.state.load(.acquire)) {
        .done => {
            const request = slot.request;
            const path = request.path;
            if (platform.isWeb and request.option.kind != .bytes) {
                // 下载失败直接交付，只有调用 decode 才占用本帧配额。
                if (slot.result) |raw| {
                    if (decoded) continue;
                    decoded = true;
                    slot.result = decode(slot, raw.bytes);
                } else |_| {}
            }
            if (slot.result) |_| std.log.info("loaded: {s}", .{path}) //
            else |_| {
                const fileId = id(path);
                if (request.data) |data| {
                    records.getPtr(fileId).?.* = .{ .bytes = data };
                } else _ = records.remove(fileId);
            }
            request.handler(request.index, path, slot.result);
            if (request.option.free) slot.freeResult();
            gpa.free(path);
            slot.state.store(.idle, .release);
            needWake = true;
            continue :blk .idle;
        },
        .idle => {
            const request = popReadyRequest() orelse continue;
            slot.request = request;
            slot.needsFree = false;
            if (options.append and request.data == null) {
                slot.result = error.FileNotFound;
                slot.state.store(.done, .release);
                continue;
            }
            slot.state.store(.load, .release);
            needWake = true;
            if (!platform.isWeb) continue;
            if (request.data) |data| {
                slot.result = .{ .bytes = data };
                slot.state.store(.done, .release);
            } else web.zhu_fetch_start(@intCast(lane), request.path.ptr);
        },
        else => {},
    };
    if (!platform.isWeb and needWake) Native.wake.set(io);
}

fn popReadyRequest() ?Request {
    for (queue.items, 0..) |item, i| {
        if (item.packFile != null and packBytes == null) continue;
        var request = queue.orderedRemove(i);
        if (request.packFile) |file| {
            request.data = packBytes.?[file.offset..][0..file.size];
        }
        return request;
    }
    return null;
}

// 先停止读取，再释放请求和包内数据。
pub fn deinit() void {
    if (started) {
        if (platform.isWeb) web.zhu_fetch_stop() else Native.stop();
    }
    for (queue.items) |request| gpa.free(request.path);
    queue.deinit(gpa);
    for (&slots) |*slot| {
        const state = slot.state.load(.acquire);
        if (state != .idle) {
            gpa.free(slot.request.path);
            slot.freeResult();
        }
    }
    records.deinit(gpa);
    for (ownedPacks.items) |bytes| gpa.free(bytes);
    ownedPacks.deinit(gpa);
    gpa.free(zlibBuffer);
    if (mapping) |*mapped| {
        const exe = mapped.file;
        mapped.destroy(io);
        exe.close(io);
    }
}

// 与主线程通过槽位状态交接所有权，保持一个后台读取线程。
fn runBackground() void {
    while (true) {
        Native.wake.waitUncancelable(io);
        Native.wake.reset();
        if (Native.stopping.load(.acquire)) return;
        for (&slots) |*slot| {
            if (Native.stopping.load(.acquire)) return;
            if (slot.state.load(.acquire) != .load) continue;
            const data = readRequest(slot.request) catch |err| {
                slot.result = err;
                slot.state.store(.done, .release);
                continue;
            };
            slot.needsFree = slot.request.data == null;
            slot.result = decode(slot, data);
            slot.state.store(.done, .release);
        }
    }
}

// 解码产生独立结果；原始字节只释放自己分配的部分。
fn decode(slot: *Slot, data: []const u8) !Content {
    const needsDecode = slot.request.option.kind != .bytes;
    const freeRaw = slot.needsFree and needsDecode;
    defer if (freeRaw) gpa.free(data);
    if (needsDecode) slot.needsFree = true;
    return switch (slot.request.option.kind) {
        .bytes => .{ .bytes = data },
        .zlib, .zpk => |kind| .{ .bytes = try decodeZlib(data, kind) },
        .image => .{ .image = try image.loadIcon(gpa, data) },
        .sound => .{ .sound = try vorbis.Sound.init(gpa, data) },
    };
}

fn decodeZlib(data: []const u8, kind: Kind) ![]const u8 {
    if (zlibBuffer.len == 0) {
        zlibBuffer = try gpa.alloc(u8, std.compress.flate.max_window_len);
    }
    if (kind == .zlib) return inflateZlib(data, zlibBuffer, null);

    const cfg = pack.?;
    if (data.len != cfg.zpkSize.?) return error.InvalidAssetPack;
    return inflateZpk(data, zlibBuffer, cfg.size);
}

fn inflateZpk(data: []const u8, window: []u8, expectedSize: ?u32) ![]const u8 {
    if (data.len < 8 or !std.mem.eql(u8, data[0..4], "ZPK0")) {
        return error.InvalidAssetPack;
    }
    const size = std.mem.readInt(u32, data[4..8], .little);
    if (size < packTailSize or size != (expectedSize orelse size)) {
        return error.InvalidAssetPack;
    }
    return inflateZlib(data[8..], window, size) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidAssetPack,
    };
}

fn inflateZlib(data: []const u8, window: []u8, size: ?u32) ![]const u8 {
    var input = std.Io.Reader.fixed(data);
    var decoder = std.compress.flate.Decompress.init(&input, .zlib, window);
    const expected = size orelse return decoder.reader.allocRemaining(gpa, .unlimited);

    const out = try gpa.alloc(u8, expected);
    errdefer gpa.free(out);
    try decoder.reader.readSliceAll(out);
    var extra: [1]u8 = undefined;
    const len = try decoder.reader.readSliceShort(&extra);
    if (len != 0 or input.bufferedLen() != 0) return error.InvalidAssetPack;
    if (decoder.container_metadata.zlib.adler != std.hash.Adler32.hash(out)) {
        return error.InvalidAssetPack;
    }
    return out;
}

// macOS 应用包读取 Resources/assets，普通程序读取可执行文件旁的 assets。
fn openAssetDir() !std.Io.Dir {
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try std.process.executableDirPath(io, &path);
    const exePath = path[0..len];
    const macos = builtin.os.tag == .macos;
    const bundled = macos and std.mem.endsWith(u8, exePath, "/Contents/MacOS");
    const assets = if (bundled) "../Resources/assets" else "assets";

    const exeDir = try std.Io.Dir.openDirAbsolute(io, exePath, .{});
    defer exeDir.close(io);
    return exeDir.openDir(io, assets, .{});
}

fn readRequest(request: Request) ![]const u8 {
    if (request.data) |data| return data;
    if (!builtin.abi.isAndroid() and Native.assetDir == null) {
        Native.assetDir = try openAssetDir();
    }
    return platform.readFile(gpa, Native.assetDir, request.path);
}

// 原生平台唤醒后台线程，读取和解码共用槽位状态。
const Native = struct {
    // 首次读取外部文件时打开，后台线程退出后关闭。
    var assetDir: ?std.Io.Dir = null;
    var worker: ?std.Thread = null;
    var wake: std.Io.Event = .unset;
    var stopping: std.atomic.Value(bool) = .init(false);

    fn start() void {
        worker = std.Thread.spawn(.{}, runBackground, .{}) catch |err|
            std.debug.panic("start asset reader: {}", .{err});
    }

    fn stop() void {
        stopping.store(true, .release);
        wake.set(io);
        worker.?.join();
        if (assetDir) |dir| dir.close(io);
    }
};

// 浏览器拿到响应后直接为请求槽位分配缓冲区。
fn webAlloc(lane: c_int, size: usize) callconv(.c) [*]u8 {
    const data = gpa.alloc(u8, size) catch @panic("out of memory");
    const slot = &slots[@intCast(lane)];
    slot.result = .{ .bytes = data };
    slot.needsFree = true;
    return data.ptr;
}

// 浏览器下载完成后标记就绪，由 update 在交付前解码并立即释放。
fn webDone(lane: c_int, status: c_int) callconv(.c) void {
    const slot = &slots[@intCast(lane)];
    defer slot.state.store(.done, .release);
    if (status == 0) return;

    slot.freeResult();
    slot.result = error.HttpFailed; // 不区分错误类型
}

comptime {
    if (platform.isWeb) {
        @export(&webAlloc, .{ .name = "zhu_fetch_alloc" });
        @export(&webDone, .{ .name = "zhu_fetch_done" });
    }
}
