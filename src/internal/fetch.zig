//! 文件加载、资源解码与 zlib 解压：路径去重、资源包和借用切片。
//! 原生后台读取和解码，主线程交付结果；Web 在主线程解码。
//! 基准随 Sokol 依赖更新；升级时检查上游差异并同步适用修复。
//! 上游基准（floooh/sokol）：
//! https://github.com/floooh/sokol/commit/efeb77603e24daea7d1dd6445b9358bb5d82533b
//! 对应 sokol-zig 提交：3990b6629704f988041ac7e76ed010348eabd098。
const std = @import("std");
const builtin = @import("builtin");
const time = @import("sokol").time;

const platform = @import("platform.zig");
const web = @import("web.zig");
const image = @import("image.zig");
const vorbis = @import("vorbis.zig");
const Allocator = std.mem.Allocator;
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
const LoadHandler = *const fn (u64, [:0]const u8, Content) void;
const TryHandler = *const fn (u64, [:0]const u8, anyerror!Content) void;
const Handler = union(enum) { load: LoadHandler, tryLoad: TryHandler };
const Record = union(enum) { bytes: []const u8, used };

const Request = struct {
    path: [:0]const u8,
    data: ?[]const u8 = null,
    packFile: ?Pack.File = null,
    index: u64,
    handler: Handler,
    option: Option,
    queuedAt: u64,
};

const Slot = struct {
    state: std.atomic.Value(enum(u8) { idle, load, failed, done }) = .init(.idle),
    request: Request = undefined,
    result: anyerror!Content = undefined,
    needsFree: bool = false, // 当前数据是否由槽位负责释放。

    fn freeResult(self: *Slot) void {
        if (!self.needsFree) return;
        defer self.needsFree = false;
        switch (self.result catch return) {
            .bytes => |data| gpa.free(data),
            .image => |decoded| decoded.deinit(gpa),
            .sound => |source| source.deinit(gpa),
        }
    }
};

var gpa: Allocator = undefined;
var io: std.Io = undefined;
// 仅主线程访问。
var records: std.AutoHashMapUnmanaged(Id, Record) = .empty;
var ownedPacks: std.ArrayList([]const u8) = .empty;

// 只统计 load 请求。等待重试的请求仍占用原路径，重试不重复计数。
var panicOnFailure: bool = undefined;
var submitted: usize = 0;
var loaded: usize = 0;
var failed: std.ArrayList(Request) = .empty;
var queue: std.ArrayList(Request) = .empty;
var slotBuffer: [16]Slot = @splat(.{});
var slots: []Slot = undefined;
var pack: ?Pack = null;
var packBytes: ?[]const u8 = null; // 等待文件包就绪的请求借用此切片。
var zlibBuffer: []u8 = &.{};
var started: bool = false; // 仅主线程读写加载器生命周期。

pub const SetupOption = struct {
    /// 资源加载槽位数（1～16）。原生端共用一个读取线程，Web 端并发下载。
    slots: u8 = if (platform.isWeb) 4 else 2,
    /// 关闭后，读取或下载失败的请求等待 assets.retry()。解码和校验失败仍 panic。
    panicOnFailure: bool = true,
};

pub fn setup(fileIo: std.Io, gpa_: Allocator, option: SetupOption) void {
    std.debug.assert(option.slots > 0 and option.slots <= slotBuffer.len);
    slots = slotBuffer[0..option.slots];
    panicOnFailure = option.panicOnFailure;
    io = fileIo;
    gpa = gpa_;
}

// 加载外置资源包。
pub fn init(pack_: ?Pack) void {
    std.debug.assert(!started);
    const cfg = pack_ orelse return;
    if (records.contains(id(cfg.path))) @panic("duplicate pack path");
    load(cfg.path, 0, packLoaded, .{
        .kind = if (cfg.zpkSize != null) .zpk else .bytes,
        .free = false,
    });
    pack = cfg;
}

fn packLoaded(_: u64, path: [:0]const u8, content: Content) void {
    const bytes = content.bytes;
    addOwnedPack(bytes, pack.?) catch |err| loadFailed(path, err);
    packBytes = bytes;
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

pub const Stats = struct {
    loading: usize, // 含等待外置资源包的请求。
    loaded: usize, // 累计成功交付的请求。
    failed: usize, // 等待手动重试的请求。
};

/// 主线程查询，包含外置包本身，不统计 tryLoad。
pub fn queryStats() Stats {
    return .{
        .loading = submitted - loaded - failed.items.len,
        .loaded = loaded,
        .failed = failed.items.len,
    };
}

/// 按失败顺序借用路径，索引从零开始。重试或销毁后失效。
pub fn failedPath(index: usize) [:0]const u8 {
    return failed.items[index].path;
}

/// 主线程将所有失败请求移回等待队列，保留原路径和回调。
pub fn retry() void {
    if (failed.items.len == 0) return;
    const now = time.now();
    for (failed.items) |*request| request.queuedAt = now;
    queue.appendSlice(gpa, failed.items) catch oom();
    failed.clearRetainingCapacity();
}

pub fn load(path: []const u8, index: u64, handler: LoadHandler, option: Option) void {
    submitted += 1;
    submit(path, index, .{ .load = handler }, option);
}

pub fn tryLoad(path: []const u8, index: u64, handler: TryHandler, option: Option) void {
    submit(path, index, .{ .tryLoad = handler }, option);
}

fn loadFailed(path: []const u8, err: anyerror) noreturn {
    std.debug.panic("assets load failed, path: {s}, error: {}", .{ path, err });
}

// 同一路径只成功加载一次；所有结果由 update 交付。
// 单项资源卸载涉及异步请求和资源引用的生命周期，等有实际需求时再实现。
fn submit(path: []const u8, index: u64, handler: Handler, option: Option) void {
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
        .queuedAt = time.now(),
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
    for (slots, 0..) |*slot, lane| blk: switch (slot.state.load(.acquire)) {
        .done, .failed => |state| {
            const request = slot.request;
            // Web 下载失败直接交付，不占本帧解码配额。
            if (platform.isWeb and state == .done and request.option.kind != .bytes) {
                if (decoded) continue;
                decoded = true;
                const raw = slot.result catch unreachable;
                slot.result = decode(slot, raw.bytes);
            }
            deliver(request, slot.result, state == .failed);
            if (request.option.free) slot.freeResult();
            slot.state.store(.idle, .release);
            needWake = true;
            continue :blk .idle;
        },
        .idle => {
            const request = popReadyRequest() orelse continue;
            slot.request = request;
            slot.needsFree = false;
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

fn deliver(request: Request, result: anyerror!Content, retryable: bool) void {
    const path = request.path;
    if (result) |content| {
        const ms = time.ms(time.since(request.queuedAt));
        std.log.info("loaded: {s} ({d:.2} ms)", .{ path, ms });
        switch (request.handler) {
            .load => |done| {
                loaded += 1;
                done(request.index, path, content);
            },
            .tryLoad => |done| done(request.index, path, content),
        }
    } else |err| {
        if (request.handler == .load) {
            // 解码和校验失败不能通过重新请求恢复。
            if (!retryable or panicOnFailure) loadFailed(path, err);
            std.log.err("assets load failed, path: {s}, error: {}", .{ path, err });
            failed.append(gpa, request) catch oom();
            return;
        }
        // tryLoad 可在回调中立即重新请求同一路径。
        const fileId = id(path);
        if (request.data) |data| {
            records.getPtr(fileId).?.* = .{ .bytes = data };
        } else _ = records.remove(fileId);
        request.handler.tryLoad(request.index, path, err);
    }
    gpa.free(path);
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
    for (failed.items) |request| gpa.free(request.path);
    failed.deinit(gpa);
    for (slots) |*slot| {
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
}

// 与主线程通过槽位状态交接所有权，保持一个后台读取线程。
fn runBackground() void {
    while (true) {
        Native.wake.waitUncancelable(io);
        Native.wake.reset();
        if (Native.stopping.load(.acquire)) return;
        for (slots) |*slot| {
            if (Native.stopping.load(.acquire)) return;
            if (slot.state.load(.acquire) != .load) continue;
            const data = readRequest(slot.request) catch |err| {
                slot.result = err;
                slot.state.store(.failed, .release);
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
        .zlib, .zpk => |kind| blk: {
            const start = time.now();
            const bytes = try decodeZlib(data, kind);
            const ms = time.ms(time.since(start));
            std.log.info("decompressed: {s} ({d:.2} ms)", .{ slot.request.path, ms });
            break :blk .{ .bytes = bytes };
        },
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
    if (status == 0) {
        slot.state.store(.done, .release);
        return;
    }
    slot.freeResult();
    slot.result = error.HttpFailed;
    slot.state.store(.failed, .release);
}

comptime {
    if (platform.isWeb) {
        @export(&webAlloc, .{ .name = "zhu_fetch_alloc" });
        @export(&webDone, .{ .name = "zhu_fetch_done" });
    }
}
