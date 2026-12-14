//! assets 是引擎的资源所有者，统一管理所有资源的加载、缓存和释放。
const std = @import("std");
const builtin = @import("builtin");
const options = @import("options");
const sk = @import("sokol");

const graphics = @import("graphics.zig");
const decoder = @import("internal/image.zig");
const fetch = @import("internal/fetch.zig");
const core = @import("internal/core.zig");

const Allocator = std.mem.Allocator;
const oom = core.oom;
const panicFmt = std.debug.panic;
const Image = graphics.Image;
const Color = graphics.Color;
const Vector2 = @import("internal/math.zig").Vector2;
const Filter = graphics.Filter;
const Path = []const u8;
const HashMap = std.AutoHashMapUnmanaged;
pub const Pack = fetch.Pack;

var gpa: Allocator = undefined;
pub var io: std.Io = undefined;
pub var frameTextCount: usize = 0;
pub var fontStats: FontStats = .{}; // 当前字体和字库统计。
var imageCache: HashMap(Id, graphics.Image) = .empty;

// 配置 IO 和统计分配器，不创建图形资源。
pub fn setup(io_: std.Io, gpa_: Allocator, option: fetch.SetupOption) Allocator {
    std.debug.assert(counter == null);
    io = io_;
    counter = core.Counter.init(gpa_);
    gpa = counter.?.allocator();
    if (options.font != .static) font.buffer = .{ .allocator = gpa };
    fetch.setup(io, gpa, option);
    return gpa;
}

// 初始化资源加载和默认采样器，返回应用初始化所用的分配器。
pub fn init(pack: ?Pack) Allocator {
    std.debug.assert(counter != null);
    std.debug.assert(sampler.nearest.id == 0);
    fetch.init(pack);
    sampler.init();
    atlas.createStatic();
    return gpa;
}

pub const PackFormat = enum { raw, zpk };

/// setup 后可在主线程注册多个包。静态图集依赖的包应在应用 init 返回前注册。
/// raw 借用输入，直到资源模块销毁。
/// zpk 从 ZPK0 包头读取解压后的大小，返回后可释放输入。
/// 同 ID 视为同一资源，保留已有条目。
pub fn addPack(bytes: []const u8, format: PackFormat) !void {
    std.debug.assert(counter != null);
    return switch (format) {
        .raw => fetch.addPack(bytes),
        .zpk => fetch.addZpk(bytes),
    };
}

// 开始本帧绘制，重置统计并清空顶点，保留暂存区容量。
pub fn beginDraw() void {
    frameTextCount = 0;
    vertex.list.clearRetainingCapacity();
}

// 推进异步加载，并在主线程执行资源回调。
pub fn update() void {
    fetch.update();
}

pub fn deinit() void {
    imageCache.deinit(gpa);
    atlas.cache.deinit(gpa);
    sound.deinit();
    music.deinit();
    fetch.deinit();
    font.deinit();
    vertex.list.deinit(gpa);
    gpu.deinit();
    sk.gfx.destroySampler(sampler.nearest);
    sk.gfx.destroySampler(sampler.linear);
}

pub const ImageOption = struct { filter: Filter = .nearest };

pub fn loadImage(path: Path, size: Vector2, option: ImageOption) Image {
    const entry = imageCache.getOrPut(gpa, id(path)) catch oom();
    if (entry.found_existing) {
        std.debug.assert(entry.value_ptr.filter == option.filter);
        return entry.value_ptr.*;
    }

    const imageView = sk.gfx.allocView();
    entry.value_ptr.* = .{
        .view = imageView,
        .size = size,
        .filter = option.filter,
    };
    gpu.addView(imageView, .{});
    fetch.load(path, imageView.id, loadImageHandler, .{ .kind = .image });
    return entry.value_ptr.*;
}

/// 创建直径以像素计的白色圆图。至少 4 像素，确保圆心可用作纯白纹理。
pub fn createCircle(diameter: u16) Image {
    const limits = sk.gfx.queryLimits();
    std.debug.assert(diameter >= 4 and diameter <= limits.max_image_size_array);

    const size: usize = diameter;
    const pixels = gpa.alloc(Color, size * size) catch oom();
    defer gpa.free(pixels);

    const radius = @as(f32, diameter) / 2;
    const center = radius - 0.5;
    for (0..size) |y| {
        const dy = @as(f32, @floatFromInt(y)) - center;
        for (pixels[y * size ..][0..size], 0..) |*pixel, x| {
            const dx = @as(f32, @floatFromInt(x)) - center;
            const distance = @sqrt(dx * dx + dy * dy);
            const opacity = std.math.clamp(2 * (radius - distance), 0, 1);
            // 白色预乘 Alpha 后，RGB 与 Alpha 相同。
            pixel.* = .all(@intFromFloat(@round(opacity * 255)));
        }
    }

    const texture = gpu.makeImage(.{
        .width = diameter,
        .height = diameter,
        .type = .ARRAY,
        .pixel_format = .RGBA8,
        .data = sk.gfx.asRange(pixels),
    });
    const view = gpu.makeView(.{ .texture = .{ .image = texture } });
    return .{ .view = view, .size = .all(diameter), .filter = .linear };
}

pub const Id = fetch.Id;
pub const id = fetch.id;

pub fn getImage(comptime path: Path) ?graphics.Image {
    return getImageById(id(path));
}

pub fn getImageById(imageId: Id) ?graphics.Image {
    if (builtin.is_test) return .empty;
    return imageCache.get(imageId);
}

pub const sampler = struct {
    pub var nearest: sk.gfx.Sampler = .{}; // 最近邻采样器
    pub var linear: sk.gfx.Sampler = .{}; // 线性采样器

    fn init() void {
        nearest = sk.gfx.makeSampler(.{
            .min_filter = .NEAREST,
            .mag_filter = .NEAREST,
            .wrap_u = .CLAMP_TO_EDGE,
            .wrap_v = .CLAMP_TO_EDGE,
        });
        linear = sk.gfx.makeSampler(.{
            .min_filter = .LINEAR,
            .mag_filter = .LINEAR,
            .wrap_u = .CLAMP_TO_EDGE,
            .wrap_v = .CLAMP_TO_EDGE,
        });
    }

    // 返回过滤方式对应的采样器。
    pub fn get(filter: Filter) sk.gfx.Sampler {
        return switch (filter) {
            .nearest => nearest,
            .linear => linear,
        };
    }
};

pub const vertex = struct {
    var list: std.ArrayList(graphics.Vertex) = .empty;
    var buffer: sk.gfx.Buffer = .{};

    pub fn count() usize {
        return list.items.len;
    }

    pub fn append(item: graphics.Vertex) void {
        list.append(gpa, item) catch oom();
    }

    pub fn appendSlice(items: []const graphics.Vertex) void {
        list.appendSlice(gpa, items) catch oom();
    }

    // 从 start 起复制 out.len 个顶点。
    pub fn copy(start: usize, out: []graphics.Vertex) void {
        @memcpy(out, list.items[start..][0..out.len]);
    }

    // 从原点等比缩放，再平移从 start 到列表末尾的顶点。
    pub fn transformFrom(start: usize, scale: f32, offset: Vector2) void {
        if (scale == 1) {
            if (offset.equal(.zero)) return;
            for (list.items[start..]) |*item| {
                item.position = item.position.add(offset);
            }
            return;
        }

        for (list.items[start..]) |*item| {
            item.position = item.position.scale(scale).add(offset);
            item.size = item.size.scale(scale);
        }
    }

    // 在渲染通道开始前上传顶点，返回可能扩容后的缓冲句柄。
    pub fn upload() sk.gfx.Buffer {
        if (list.items.len == 0) return buffer;
        const data = sk.gfx.asRange(list.items);
        if (sk.gfx.queryBufferSize(buffer) < data.size) {
            gpu.destroyBuffer(buffer);
            buffer = gpu.makeBuffer(.{
                .size = list.capacity * @sizeOf(graphics.Vertex),
                .usage = .{ .write_transient = true },
                .label = "batch vertices",
            });
        }
        sk.gfx.writeBufferTransient(.{
            .src = .{ .data = data },
            .dst = .{ .buffer = buffer },
        });
        return buffer;
    }
};

pub const gpu = struct {
    const ViewInfo = struct {
        pipeline: ?graphics.Pipeline = null,
        firstWritable: ?u8 = null,
    };

    // 统一持有缓冲句柄，提前销毁时移除，退出时释放剩余缓冲。
    var buffers: HashMap(sk.gfx.Buffer, void) = .empty;
    var views: HashMap(graphics.View, ViewInfo) = .empty;
    var textureBytes: usize = 0; // 纹理存储估算。
    var pipelines: std.ArrayListUnmanaged(sk.gfx.Pipeline) = .empty;
    var shaders: std.ArrayListUnmanaged(sk.gfx.Shader) = .empty;
    // 待提交的图像复制记录，源缓冲和目标图像必须保持有效直到提交。
    var updates: std.ArrayList(sk.gfx.CopyBufferToImageDesc) = .empty;

    pub fn makeImage(desc: sk.gfx.ImageDesc) sk.gfx.Image {
        std.debug.assert(desc.num_mipmaps <= 1);
        const texture = sk.gfx.makeImage(desc);
        textureBytes += textureSize(texture);
        return texture;
    }

    pub fn destroyImage(texture: sk.gfx.Image) void {
        textureBytes -= textureSize(texture);
        sk.gfx.destroyImage(texture);
    }

    fn textureSize(texture: sk.gfx.Image) usize {
        const state = sk.gfx.queryImageState(texture);
        if (state != .VALID and state != .UNSEALED) return 0;
        const desc = sk.gfx.queryImageDesc(texture);
        const format = desc.pixel_format;
        const pitch = sk.gfx.querySurfacePitch(format, desc.width, desc.height, 1);
        const size = @as(i64, pitch) * desc.num_slices * desc.sample_count;
        return @intCast(size);
    }

    // 创建由资产模块管理的缓冲。
    pub fn makeBuffer(desc: sk.gfx.BufferDesc) sk.gfx.Buffer {
        const buffer = sk.gfx.makeBuffer(desc);
        buffers.put(gpa, buffer, {}) catch oom();
        return buffer;
    }

    // 提前释放已登记的缓冲，避免退出时重复销毁。
    pub fn destroyBuffer(buffer: sk.gfx.Buffer) void {
        if (buffer.id == 0) return;
        const removed = buffers.remove(buffer);
        std.debug.assert(removed);
        sk.gfx.destroyBuffer(buffer);
    }

    // 执行排队的纹理复制，完成后源缓冲可交给 Sokol 销毁。
    pub fn uploadImageUpdates() void {
        for (updates.items) |value| sk.gfx.copyBufferToImage(value);
        updates.clearRetainingCapacity();
        if (options.font != .static) font.offset = 0;
    }

    // 登记由引擎统一销毁的流水线。
    pub fn addPipeline(value: sk.gfx.Pipeline) void {
        pipelines.append(gpa, value) catch oom();
    }

    // 登记由引擎统一销毁的着色器。
    pub fn addShader(value: sk.gfx.Shader) void {
        shaders.append(gpa, value) catch oom();
    }

    // 创建并登记采样视图，退出时统一销毁。
    pub fn makeView(desc: sk.gfx.ViewDesc) graphics.View {
        const view = sk.gfx.makeView(desc);
        addView(view, .{});
        return view;
    }

    fn addView(view: graphics.View, info: ViewInfo) void {
        views.putNoClobber(gpa, view, info) catch oom();
    }

    pub fn firstWritable(view: graphics.View) ?u8 {
        return views.get(view).?.firstWritable;
    }

    pub fn setViewPipeline(view: graphics.View, pipeline: ?graphics.Pipeline) void {
        views.getPtr(view).?.pipeline = pipeline;
    }

    pub fn getViewPipeline(source: graphics.View) ?graphics.Pipeline {
        const info = views.get(source) orelse return null;
        return info.pipeline;
    }

    // 提前释放采样视图，同时移除记录，退出时不再重复销毁。
    pub fn destroyView(source: graphics.View) void {
        _ = views.remove(source);
        sk.gfx.destroyView(source);
    }

    // 登记图像复制操作，上传缓冲的写入策略由调用方决定。
    pub fn addUpdate(value: sk.gfx.CopyBufferToImageDesc) void {
        updates.append(gpa, value) catch oom();
    }

    fn deinit() void {
        updates.deinit(gpa);
        var bufferIt = buffers.keyIterator();
        while (bufferIt.next()) |buffer| sk.gfx.destroyBuffer(buffer.*);
        buffers.deinit(gpa);

        var viewIt = views.keyIterator();
        while (viewIt.next()) |key| sk.gfx.destroyView(key.*);
        views.deinit(gpa);

        for (pipelines.items) |value| sk.gfx.destroyPipeline(value);
        pipelines.deinit(gpa);

        for (shaders.items) |value| sk.gfx.destroyShader(value);
        shaders.deinit(gpa);
    }
};

pub const atlas = struct {
    const config: graphics.Atlas = @import("atlas");
    const sourceAtlas = blk: {
        var source = config;
        source.imageNames = &.{};
        source.frameNames = &.{};
        break :blk source;
    };

    pub const StaticImage = atlasEnum(.image);
    pub const StaticFrames = atlasEnum(.frames);

    fn atlasEnum(comptime kind: enum { image, frames }) type {
        if (!options.hasAtlas) return enum {};
        const names, const count = switch (kind) {
            .image => .{ config.imageNames, config.images.len },
            .frames => .{ config.frameNames, config.frames.len },
        };
        if (names.len != count) {
            @compileError("Missing atlas names. Run zig build atlas");
        }
        return core.enums.fromNames(names);
    }

    // Sokol 首个 View 的代数和槽位均为 1，静态图集必须最先创建。
    const staticView: graphics.View = .{ .id = 0x00010001 };

    fn createStatic() void {
        if (!options.hasAtlas) return;
        const image = create(sourceAtlas);
        std.debug.assert(image.view.id == staticView.id);
    }

    // 应用初始化时可以注册静态图集所需的资源包。
    pub fn loadStatic() void {
        if (options.hasAtlas) loadPages(sourceAtlas);
    }

    /// 返回静态图集的第 0 层。预留可写页时可调用 Image.writable()。
    pub fn getStatic() Image {
        if (!options.hasAtlas) @panic("Static atlas is not configured");
        return .{
            .view = staticView,
            .size = sourceAtlas.size,
            .filter = sourceAtlas.filter,
        };
    }

    pub fn get(name: StaticImage) Image {
        var image = sourceAtlas.images[@backingInt(name)];
        image.view = staticView;
        image.filter = sourceAtlas.filter;
        return image;
    }

    pub fn getFrames(name: StaticFrames) graphics.Frames {
        return sourceAtlas.frames[@backingInt(name)].withAtlas(getStatic());
    }

    // 记录每个图集剩余待加载的图片页数。
    var cache: HashMap(Id, i32) = .empty;

    // 打包为文件加载回调的 64 位标识。
    const PageIndex = packed struct(u64) { atlasId: Id, layer: i32 };

    /// 加载图集并返回第 0 层。预留可写页时可调用 Image.writable()。
    pub fn load(source: graphics.Atlas) Image {
        std.debug.assert(source.imagePaths.len > 0);
        const atlasId = id(source.imagePaths[0]);
        if (cache.contains(atlasId)) {
            const image = imageCache.get(atlasId).?;
            std.debug.assert(image.filter == source.filter);
            const texture = sk.gfx.queryViewImage(image.view);
            const layers = source.imagePaths.len + source.pages;
            std.debug.assert(sk.gfx.queryImageNumSlices(texture) == layers);
            const start = gpu.firstWritable(image.view);
            std.debug.assert((start orelse layers) == source.imagePaths.len);
            return image;
        }

        const image = create(source);
        loadPages(source);
        return image;
    }

    fn create(source: graphics.Atlas) Image {
        const pageCount = source.imagePaths.len;
        const layers = pageCount + source.pages;
        std.debug.assert(pageCount > 0 and layers <= 256);

        const atlasView = sk.gfx.makeView(.{
            .texture = .{ .image = gpu.makeImage(.{
                .usage = .{ .write_unsealed = true, .copy_dst = source.pages > 0 },
                .width = @intFromFloat(source.size.x),
                .height = @intFromFloat(source.size.y),
                .type = .ARRAY,
                .num_slices = @intCast(layers),
            }) },
        });
        gpu.addView(atlasView, .{
            .firstWritable = if (source.pages > 0) @intCast(pageCount) else null,
        });
        const atlasId = id(source.imagePaths[0]);
        cache.putNoClobber(gpa, atlasId, @intCast(pageCount)) catch oom();

        const len: u32 = @intCast(pageCount + source.images.len);
        imageCache.ensureUnusedCapacity(gpa, len) catch oom();
        for (source.imagePaths, 0..) |path, i| {
            imageCache.putAssumeCapacity(id(path), .{
                .view = atlasView,
                .layer = @intCast(i),
                .filter = source.filter,
                .offset = .zero,
                .size = source.size,
            });
        }

        for (source.images) |image| {
            var img = image;
            img.view = atlasView;
            img.filter = source.filter;
            imageCache.putAssumeCapacity(image.view.id, img);
        }
        return .{
            .view = atlasView,
            .size = source.size,
            .filter = source.filter,
        };
    }

    fn loadPages(source: graphics.Atlas) void {
        const atlasId = id(source.imagePaths[0]);
        for (source.imagePaths, 0..) |path, i| {
            const index: u64 = @bitCast(PageIndex{
                .atlasId = atlasId,
                .layer = @intCast(i),
            });
            fetch.load(path, index, handler, .{ .kind = .image });
        }
    }

    fn handler(index: u64, _: [:0]const u8, content: Content) void {
        const decoded = content.image;
        const pageIndex: PageIndex = @bitCast(index);
        const atlasView = imageCache.get(pageIndex.atlasId).?.view;
        const atlasImage = sk.gfx.queryViewImage(atlasView);
        const width = sk.gfx.queryImageWidth(atlasImage);
        const height = sk.gfx.queryImageHeight(atlasImage);
        std.debug.assert(decoded.width == width);
        std.debug.assert(decoded.height == height);

        sk.gfx.writeImageUnsealed(.{
            .src = .{ .data = sk.gfx.asRange(decoded.data) },
            .dst = .{ .image = atlasImage, .slice = pageIndex.layer },
            // 零值表示从当前图层写到最后一层，这里只写本次加载的图层。
            .size = .{ .num_slices = 1 },
        });

        const count = cache.getPtr(pageIndex.atlasId).?;
        count.* -= 1;
        if (count.* == 0) {
            sk.gfx.sealImage(atlasImage);
        }
    }
};

pub const Icon = decoder.Image;
const IconHandler = fn (u64, Icon) void;
pub fn loadIcon(path: Path, handle: u64, handler: IconHandler) void {
    fetch.load(path, handle, struct {
        fn callback(index: u64, _: [:0]const u8, content: Content) void {
            handler(index, content.image);
        }
    }.callback, .{ .kind = .image });
}

const BytesHandler = fn (u64, []const u8) void;

/// 异步加载原始字节，字节仅在回调期间有效。
pub fn loadBytes(path: Path, handle: u64, handler: BytesHandler) void {
    loadFile(path, handle, handler, .bytes);
}

/// 异步加载并解压 zlib；字节仅在回调期间有效，需要保留时自行复制。
pub fn loadZlib(path: Path, handle: u64, handler: BytesHandler) void {
    loadFile(path, handle, handler, .zlib);
}

/// 加载文件，解压以 .zlib 结尾的数据，字节仅在回调期间有效。
pub fn load(path: Path, handle: u64, handler: BytesHandler) void {
    loadFile(path, handle, handler, fileKind(path));
}

/// 在主线程交付字节或错误，解压以 .zlib 结尾的数据。
/// 字节仅在回调期间有效，失败后可以在回调中重试同一路径。
pub fn tryLoad(path: Path, handle: u64, done: fn (u64, anyerror![]const u8) void) void {
    fetch.tryLoad(path, handle, struct {
        fn callback(index: u64, _: [:0]const u8, result: anyerror!Content) void {
            const content = result catch |err| return done(index, err);
            done(index, content.bytes);
        }
    }.callback, .{ .kind = fileKind(path) });
}

fn loadFile(path: Path, handle: u64, handler: BytesHandler, kind: fetch.Kind) void {
    fetch.load(path, handle, struct {
        fn done(index: u64, _: [:0]const u8, content: Content) void {
            handler(index, content.bytes);
        }
    }.done, .{ .kind = kind });
}

fn fileKind(path: Path) fetch.Kind {
    return if (std.mem.endsWith(u8, path, ".zlib")) .zlib else .bytes;
}

fn loadImageHandler(index: u64, path: [:0]const u8, content: Content) void {
    const decoded = content.image;
    const imageView: sk.gfx.View = .{ .id = @intCast(index) };

    sk.gfx.initView(imageView, .{ .texture = .{
        .image = gpu.makeImage(.{
            .width = decoded.width,
            .height = decoded.height,
            .type = .ARRAY,
            .data = sk.gfx.asRange(decoded.data),
        }),
    } });
    const image = imageCache.getPtr(id(path)).?;
    // 文件尺寸必须与调用方提供的尺寸一致。
    const width: f32 = @floatFromInt(decoded.width);
    const height: f32 = @floatFromInt(decoded.height);
    std.debug.assert(image.size.x == width);
    std.debug.assert(image.size.y == height);
}

fn warnSampleRate(path: Path, rate: u32, outputRate: u32) void {
    if (rate != outputRate) {
        std.log.warn("audio sample rate differs: {s} is {} Hz, output is {} Hz", .{
            path, rate, outputRate,
        });
    }
}

pub const sound = struct {
    pub const Source = @import("audio.zig").SoundSource;
    pub const Handler = fn (Id, Source) void;

    var cache: HashMap(Id, ?Source) = .empty;

    fn deinit() void {
        var iterator = cache.valueIterator();
        while (iterator.next()) |value| {
            if (value.*) |source| source.deinit(gpa);
        }
        cache.deinit(gpa);
    }

    pub fn load(path: Path, handler: Handler) ?Source {
        const assetId = id(path);
        const entry = cache.getOrPut(gpa, assetId) catch oom();
        if (entry.found_existing) return entry.value_ptr.*;

        entry.value_ptr.* = null;
        // 缓存命中直接返回资源，首次加载通过回调交付。
        fetch.load(path, assetId, struct {
            fn callback(index: u64, file: [:0]const u8, content: Content) void {
                const source = content.sound;
                const rate: u32 = @intCast(sk.audio.sampleRate());
                warnSampleRate(file, source.sampleRate, rate);
                const loadedId: Id = @intCast(index);
                cache.getPtr(loadedId).?.* = source;
                handler(loadedId, source);
            }
        }.callback, .{ .kind = .sound, .free = false });
        return cache.get(assetId).?;
    }
};

pub const music = struct {
    pub const Source = @import("audio.zig").MusicSource;
    pub const Handler = fn (Id, Source) void;

    var cache: HashMap(Id, ?Source) = .empty;

    pub fn load(path: Path, handler: Handler) ?Source {
        const assetId = id(path);
        const entry = cache.getOrPut(gpa, assetId) catch oom();
        if (entry.found_existing) return entry.value_ptr.*;

        entry.value_ptr.* = null;
        // 缓存命中直接返回资源，首次加载通过回调交付。
        fetch.load(path, assetId, struct {
            fn callback(index: u64, file: [:0]const u8, content: Content) void {
                const rate: u32 = @intCast(sk.audio.sampleRate());
                const source = Source.init(gpa, file, content.bytes, rate) catch |err|
                    panicFmt("music init failed: {s}: {}", .{ file, err });
                if (source == .vorbis) {
                    warnSampleRate(file, source.vorbis.sampleRate, rate);
                }
                const loadedId: Id = @intCast(index);
                cache.getPtr(loadedId).?.* = source;
                handler(loadedId, source);
            }
        }.callback, .{});
        return cache.get(assetId).?;
    }

    pub fn deinit() void {
        var iterator = cache.valueIterator();
        while (iterator.next()) |value| {
            if (value.*) |source| source.deinit(gpa);
        }
        cache.deinit(gpa);
    }
};

const Content = fetch.Content;

// 本帧提交的字形数和顶点数。
pub const FrameStats = struct {
    text: usize = 0, // 本帧提交的字形数。
    vertex: usize = 0, // 本帧已记录的顶点数量。
};

pub fn frameStats() FrameStats {
    return .{ .text = frameTextCount, .vertex = vertex.count() };
}

// 字体初始化或缓存变化时更新，读取统计不触发字形查询。
pub const FontStats = struct {
    name: []const u8 = "",
    size: f32 = 0,
    count: usize = 0,
    capacity: usize = 0,
};

// 当前资源总量与内存统计；内存峰值从初始化开始累计。
pub const TotalStats = struct {
    image: usize,
    file: usize,
    sound: usize,
    music: usize,
    textureBytes: usize, // 纹理存储的估算字节数。
    vertexCapacity: usize, // 当前 CPU 顶点暂存区可容纳的顶点数量。
    memoryUsed: usize, // 当前分配的字节数。
    memoryPeak: usize, // 初始化以来分配字节数的峰值。
};

// 返回统计值副本，各项独立读取，不保证来自同一时刻。
pub fn queryTotalStats() TotalStats {
    const memory = &counter.?;
    return .{
        .image = imageCache.count(),
        .file = fetch.count(),
        .sound = sound.cache.count(),
        .music = music.cache.count(),
        .textureBytes = gpu.textureBytes,
        .vertexCapacity = vertex.list.capacity,
        .memoryUsed = memory.used.load(.monotonic),
        .memoryPeak = memory.max.load(.monotonic),
    };
}

// 字体资源管理：静态模式持有解码描述，动态模式管理字形缓存与图集上传。
pub const font = switch (options.font) {
    .static => StaticFont,
    .system, .custom => DynamicFont,
};

const StaticFont = struct {
    const text = @import("text.zig").static;
    const bin = @import("internal/bin.zig");
    pub const BitmapOption = text.InitOption;
    pub const MsdfOption = text.MsdfOption;

    var arena: ?std.heap.ArenaAllocator = null;
    var option: union(enum) { bitmap: BitmapOption, msdf: MsdfOption } = undefined;

    pub fn loadBitmap(path: Path, opt: BitmapOption) void {
        doLoad(path, .{ .bitmap = opt });
    }

    pub fn loadMsdf(path: Path, opt: MsdfOption) void {
        doLoad(path, .{ .msdf = opt });
    }

    fn doLoad(path: Path, opt: @TypeOf(option)) void {
        std.debug.assert(arena == null);
        std.debug.assert(!text.isReady());
        arena = .init(gpa);
        option = opt;
        load(path, 0, loaded);
    }

    fn loaded(_: u64, bytes: []const u8) void {
        const allocator = arena.?.allocator();
        const decoded = bin.decode(bytes, text.Font, allocator) catch |err| {
            panicFmt("font decode failed: {}", .{err});
        };
        switch (option) {
            .bitmap => |opt| text.initBitmap(decoded, opt),
            .msdf => |opt| text.initMsdf(decoded, opt),
        }
    }

    fn deinit() void {
        if (arena) |*owned| owned.deinit();
    }
};

const DynamicFont = struct {
    const platform = @import("internal/platform.zig");
    const Buffer = platform.font.Buffer;

    pub var version: u64 = 0;
    pub var size: f32 = 18; // 字形度量对应的逻辑基准字号。
    pub var lineHeight: f32 = 18; // 默认逻辑行高为一个基准字号。
    pub const CreateGlyph = *const fn (u32, *Buffer) graphics.Glyph;
    // 来源填写 image.size 的像素尺寸及逻辑度量，图集区域由缓存补全。
    pub var createGlyph: CreateGlyph = undefined;

    var atlasImage: Image = .empty;
    var cache: HashMap(u32, graphics.Glyph) = .empty;
    var upload: sk.gfx.Buffer = .{};
    var buffer: Buffer = undefined;
    var offset: usize = 0;
    var layer: i32 = 0;
    var x: i32 = 1;
    var y: i32 = 1;
    var rowHeight: i32 = 0;

    // 绑定图集并初始化字形缓存。
    pub fn init(atlas_: Image, fontSize: f32, source: CreateGlyph) void {
        std.debug.assert(!atlasImage.isValid());
        atlasImage = atlas_;
        createGlyph = source;
        size, lineHeight = .{ fontSize, fontSize };
        fontStats = .{ .size = fontSize };
        const cell: usize = @intFromFloat(@ceil(fontSize) + 2);
        resize(cell);
    }

    // 字号变化时重置装箱和缓存，保留图集及已使用的上传区域。
    pub fn resize(cell: usize) void {
        if (cell > 0) _ = buffer.resize(cell * cell * 4);
        layer = atlasImage.layer;
        x, y, rowHeight = .{ 1, 1, 0 };
        cache.clearRetainingCapacity();
        fontStats.count = 0;
        fontStats.capacity = estimateGlyphCount(cell);
        version += 1;
    }

    fn deinit() void {
        gpu.destroyBuffer(upload);
        gpa.free(buffer.data);
        cache.deinit(gpa);
    }

    // 按字号加两像素边框估算方格容量，只在缓存重建时计算。
    fn estimateGlyphCount(cell: usize) usize {
        if (!atlasImage.isValid() or cell == 0) return 0;
        const texture = sk.gfx.queryViewImage(atlasImage.view);
        const width: usize = @intCast(sk.gfx.queryImageWidth(texture));
        const height: usize = @intCast(sk.gfx.queryImageHeight(texture));
        const layers = sk.gfx.queryImageNumSlices(texture);
        const slices: usize = @intCast(layers - atlasImage.layer);
        return (width / cell) * (height / cell) * slices;
    }

    pub fn findGlyph(code: u32) graphics.Glyph {
        if (cache.get(code)) |item| return item;
        // 图集尚未就绪时返回空字形，不生成像素，也不写入缓存。
        if (!atlasImage.isReady()) {
            return .{ .image = .{}, .rect = .zero, .advance = 0 };
        }
        var item = createGlyph(code, &buffer);
        item.image = packImage(buffer.data, item.image.size);
        cache.put(gpa, code, item) catch oom();
        fontStats.count = cache.count();
        return item;
    }

    // 每个字形包含一像素透明边框，当前层装满后使用下一层。
    fn packImage(pixels: []const u8, imageSize: Vector2) Image {
        // 空字形只参与排版，不占用图集和上传缓冲。
        if (imageSize.x == 0 or imageSize.y == 0) return .empty;
        std.debug.assert(atlasImage.isValid());

        const width: i32 = @intFromFloat(imageSize.x);
        const height: i32 = @intFromFloat(imageSize.y);
        const texture = sk.gfx.queryViewImage(atlasImage.view);
        const atlasWidth = sk.gfx.queryImageWidth(texture);
        const atlasHeight = sk.gfx.queryImageHeight(texture);
        if (x + width + 1 > atlasWidth) {
            x = 1;
            y += rowHeight + 2;
            rowHeight = 0;
        }
        if (y + height + 1 > atlasHeight) {
            if (layer + 1 == sk.gfx.queryImageNumSlices(texture))
                @panic("font atlas layer limit exceeded");
            layer += 1;
            x, y = .{ 1, 1 };
            rowHeight = 0;
        }

        const image = Image{
            .view = atlasImage.view,
            .layer = @intCast(layer),
            .filter = atlasImage.filter,
            .offset = .xy(@floatFromInt(x), @floatFromInt(y)),
            .size = imageSize,
        };

        // 每个字形使用独立的上传区域，复制记录由 GPU 模块统一提交。
        const left, const top = .{ x - 1, y - 1 };
        const copyWidth, const copyHeight = .{ width + 2, height + 2 };
        const len: usize = @intCast(copyWidth * copyHeight * 4);
        std.debug.assert(pixels.len >= len);
        const cap = sk.gfx.queryBufferSize(upload);
        if (offset + len > cap) {
            // 先消费旧缓冲的复制记录，不搬迁已上传的字形数据。
            gpu.uploadImageUpdates();
            gpu.destroyBuffer(upload);
            upload = gpu.makeBuffer(.{
                .size = @max(@max(cap * 2, len), 64 * 1024),
                .usage = .{
                    .staging_buffer = true,
                    .write_transient = true,
                    .copy_src = true,
                },
                .label = "glyph upload",
            });
        }
        sk.gfx.writeBufferTransient(.{
            .src = .{ .data = sk.gfx.asRange(pixels[0..len]) },
            .dst = .{ .buffer = upload, .offset = offset },
        });
        gpu.addUpdate(.{
            .src = .{
                .buffer = upload,
                .offset = offset,
                .bytes_per_row = copyWidth * 4,
                .bytes_per_slice = @intCast(len),
            },
            .dst = .{ .image = texture, .x = left, .y = top, .slice = layer },
            .size = .{ .width = copyWidth, .height = copyHeight, .num_slices = 1 },
        });
        offset += len;
        x += copyWidth;
        rowHeight = @max(rowHeight, height);
        return image;
    }
};

var counter: ?core.Counter = null;

fn sk_alloc(len: usize, _: ?*anyopaque) callconv(.c) ?*anyopaque {
    return alloc(gpa, len);
}

fn sk_free(ptr: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    free(gpa, ptr);
}

// C 的 free 不传长度，所以在返回指针前面存一份长度。
const cAlign = std.mem.Alignment.of(std.c.max_align_t);
const cHeaderSize = std.mem.alignForward(usize, //
    @sizeOf(usize), @alignOf(std.c.max_align_t));

fn cSlice(ptr: *anyopaque) []align(@alignOf(std.c.max_align_t)) u8 {
    const base = @as([*]u8, @ptrCast(ptr)) - cHeaderSize;
    const header: *usize = @ptrCast(@alignCast(base));
    return @alignCast(base[0 .. cHeaderSize + header.*]);
}

fn alloc(gpa_: Allocator, len: usize) ?*anyopaque {
    if (len == 0) return null;
    const base = gpa_.rawAlloc(cHeaderSize + len, //
        cAlign, @returnAddress()) orelse return null;
    @as(*usize, @ptrCast(@alignCast(base))).* = len;
    return @ptrCast(base + cHeaderSize);
}

fn free(gpa_: Allocator, ptr: ?*anyopaque) void {
    const p = ptr orelse return;
    gpa_.rawFree(cSlice(p), cAlign, @returnAddress());
}

// Sokol 统一使用资源模块的分配器。
pub fn sokolAllocator(comptime T: type) T {
    return .{ .alloc_fn = sk_alloc, .free_fn = sk_free };
}
