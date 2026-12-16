//! 解析资产清单，管理图片索引、资源包、文件加载和解码。
const std = @import("std");
const builtin = @import("builtin");
const options = @import("options");
const sk = @import("sokol");
const math = @import("internal/math.zig");
const decoder = @import("internal/image.zig");
pub const fetch = @import("internal/fetch.zig");
const core = @import("internal/core.zig");

const Vector2 = math.Vector2;
const View = sk.gfx.View;
const oom = core.oom;
const Allocator = std.mem.Allocator;
pub const Pack = fetch.Pack;

// 动作保留清单中的字面量，由 window 选择配置并转换为按键。
const raw = @import("assets");
pub const actions = if (@hasField(@TypeOf(raw), "actions")) raw.actions else .{};
const File = struct { name: []const u8, path: []const u8 };

const catalog: struct {
    actions: @TypeOf(actions) = actions,
    atlas: ?Atlas = null,
    files: []const File = &.{},
    audio: []const File = &.{},
} = @import("assets");

// 名称仅用于生成枚举，运行时按相同顺序索引路径表。
fn paths(comptime items: []const File) [items.len][]const u8 {
    @setEvalBranchQuota(items.len + 1000);
    var result: [items.len][]const u8 = undefined;
    for (items, 0..) |item, i| result[i] = item.path;
    return result;
}

const filePaths = paths(catalog.files);
pub const FileName = core.enums.fromField(catalog.files, "name");

/// 返回清单中的资源路径，可直接传给文件加载接口。
pub fn filePath(name: FileName) []const u8 {
    return filePaths[@backingInt(name)];
}

const audioPaths = paths(catalog.audio);
pub const AudioName = core.enums.fromField(catalog.audio, "name");

pub fn audioPath(name: AudioName) []const u8 {
    return audioPaths[@backingInt(name)];
}

var gpa: Allocator = undefined;
pub var io: std.Io = undefined;

// 配置 IO 和统计分配器，不创建图形资源。
pub fn setup(io_: std.Io, gpa_: Allocator, option: fetch.SetupOption) Allocator {
    std.debug.assert(counter == null);
    io = io_;
    counter = core.Counter.init(gpa_);
    gpa = counter.?.allocator();
    fetch.setup(io, gpa, option);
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

pub fn deinit() void {
    fetch.deinit();
    imageCache.deinit(gpa);
}

pub const Id = fetch.Id;
pub const id = fetch.id;

pub const Pixels = decoder.Image;
const PixelHandler = fn (u64, Pixels) void;

/// 主线程回调期间可借用解码后的像素。
pub fn loadPixels(path: []const u8, handle: u64, handler: PixelHandler) void {
    fetch.load(path, handle, struct {
        fn callback(index: u64, _: [:0]const u8, result: fetch.Result) void {
            const content = result catch return;
            handler(index, content.image);
        }
    }.callback, .{ .kind = .image });
}

const BytesHandler = fn (u64, []const u8) void;
const TryLoadHandler = fn (u64, anyerror![]const u8) void;

/// 异步加载原始字节，字节仅在回调期间有效。
pub fn loadBytes(path: []const u8, handle: u64, handler: BytesHandler) void {
    loadFile(path, handle, handler, .bytes);
}

/// 异步加载并解压 zlib；字节仅在回调期间有效，需要保留时自行复制。
pub fn loadZlib(path: []const u8, handle: u64, handler: BytesHandler) void {
    loadFile(path, handle, handler, .zlib);
}

/// 加载文件，解压以 .zlib 结尾的数据，字节仅在回调期间有效。
pub fn load(path: []const u8, handle: u64, handler: BytesHandler) void {
    loadFile(path, handle, handler, fileKind(path));
}

/// 在主线程交付字节或错误，解压以 .zlib 结尾的数据。
/// 独立于全局进度和重试队列，同路径有失败请求时也可使用。
/// 字节仅在回调期间有效，失败后可以在回调中重试同一路径。
pub fn tryLoad(path: []const u8, handle: u64, done: TryLoadHandler) void {
    fetch.tryLoad(path, handle, struct {
        fn callback(index: u64, _: [:0]const u8, result: fetch.Result) void {
            const content = result catch |err| return done(index, err);
            done(index, content.bytes);
        }
    }.callback, .{ .kind = fileKind(path) });
}

fn loadFile(path: []const u8, handle: u64, cb: BytesHandler, kind: fetch.Kind) void {
    fetch.load(path, handle, struct {
        fn done(index: u64, _: [:0]const u8, result: fetch.Result) void {
            const content = result catch return;
            cb(index, content.bytes);
        }
    }.done, .{ .kind = kind });
}

fn fileKind(path: []const u8) fetch.Kind {
    return if (std.mem.endsWith(u8, path, ".zlib")) .zlib else .bytes;
}

// 图片索引、文件加载和分配器统计。
pub const Stats = struct {
    image: usize,
    /// 累计成功加载次数，与 LoadStats.totalLoaded 一致，包含 tryLoad。
    file: usize,
    memoryUsed: usize, // 当前分配的字节数。
    memoryPeak: usize, // 初始化以来分配字节数的峰值。
};

// 返回统计值副本，各项独立读取，不保证来自同一时刻。
pub fn queryStats() Stats {
    const memory = &counter.?;
    return .{
        .image = imageCache.count(),
        .file = fetch.queryStats().totalLoaded,
        .memoryUsed = memory.used.load(.monotonic),
        .memoryPeak = memory.max.load(.monotonic),
    };
}

var counter: ?core.Counter = null;

const ImageCache = std.AutoHashMapUnmanaged(Id, Image);
var imageCache: ImageCache = .empty;

pub fn getOrPutImage(imageId: Id) ImageCache.GetOrPutResult {
    return imageCache.getOrPut(gpa, imageId) catch oom();
}

pub fn getImage(comptime path: []const u8) ?Image {
    return getImageById(id(path));
}

pub fn getImageById(imageId: Id) ?Image {
    if (imageCache.get(imageId)) |image| return image;
    return if (builtin.is_test) .empty else null;
}

pub const Filter = enum(u8) { nearest, linear };
pub const Flip = struct { x: bool = false, y: bool = false };

/// 裁后的图片及其目标矩形。
pub const Clipped = struct { image: Image, rect: math.Rect };

pub const Image = struct {
    view: View = .{},
    layer: u8 = 0, // 纹理数组层号，范围 0～255。
    filter: Filter = .nearest, // 图片默认的采样方式。
    offset: Vector2 = .zero, // 有效像素在纹理中的起点。
    size: Vector2 = .zero, // 裁切前的逻辑尺寸。
    trim: if (options.trim) Trim else struct {} = .{},

    pub const Trim = struct {
        min: Vector2 = .zero, // 左、上裁切量。
        max: Vector2 = .zero, // 右、下裁切量。
    };

    pub const empty: Image = .{};

    pub const Name = atlas.StaticImage;
    const hasNames = core.enums.len(Name) != 0;

    /// 配置中的图片引用。只有静态图集包含图片时才提供 name 分支。
    pub const Ref = if (hasNames) union(enum) {
        name: Name,
        path: []const u8,
        id: Id,
    } else union(enum) { path: []const u8, id: Id };

    /// name 直接按索引取图，path 和 id 只查询已注册的资源。
    pub fn fromRef(value: ?Ref) ?Image {
        const ref = value orelse return null;
        if (hasNames and ref == .name) return atlas.get(ref.name);

        const imageId = if (ref == .path) id(ref.path) else ref.id;
        return getImageById(imageId);
    }

    /// 是否持有图片视图。
    pub fn isValid(self: *const Image) bool {
        return self.view.id != 0;
    }

    /// 图形系统初始化后查询是否可绘制；图集需全部页面加载并封存。
    pub fn isReady(self: *const Image) bool {
        if (sk.gfx.queryViewState(self.view) != .VALID) return false;
        const texture = sk.gfx.queryViewImage(self.view);
        return sk.gfx.queryImageState(texture) == .VALID;
    }

    pub fn withFilter(self: Image, filter: Filter) Image {
        var image = self;
        image.filter = filter;
        return image;
    }

    pub fn pixelSize(self: *const Image) Vector2 {
        if (!options.trim) return self.size;
        return self.size.sub(self.trim.min).sub(self.trim.max);
    }

    /// 子区域使用逻辑坐标，落在透明边距内时保留尺寸，像素区域为空。
    pub fn sub(self: *const Image, subRect: math.Rect) Image {
        var image = self.*;
        image.size = subRect.size;
        const pixels = self.pixelSize();
        if (!options.trim or pixels.equal(self.size)) {
            image.offset = self.offset.add(subRect.min);
            return image;
        }

        const content = math.Rect.init(self.trim.min, pixels);
        const part = content.overlapArea(subRect) orelse {
            image.trim = .{ .min = subRect.size };
            return image;
        };
        image.offset = self.offset.add(part.min.sub(content.min));
        image.trim.min = part.min.sub(subRect.min);
        image.trim.max = subRect.max().sub(part.max());
        return image;
    }

    /// 裁剪轴对齐目标，dest 与 clip 使用同一坐标系。
    /// 空目标或无重叠时返回 null；源区域不取整。
    /// 按结果矩形绘制；额外变换需另行处理原图中心。
    pub fn clipTo(self: Image, dest: math.Rect, clip: math.Rect) ?Clipped {
        if (dest.size.x <= 0 or dest.size.y <= 0) return null;
        if (clip.containsRect(dest)) return .{ .image = self, .rect = dest };
        const area = dest.overlapArea(clip) orelse return null;
        const ratio = self.size.div(dest.size);
        const min = area.min.sub(dest.min).mul(ratio);
        const size = area.size.mul(ratio);
        return .{ .image = self.sub(.init(min, size)), .rect = area };
    }

    /// 从指定侧取比例区域，0 返回 null。
    /// 结果矩形以图片左上角为原点，尺寸未缩放。
    pub fn fill(self: Image, from: math.Side, percent: f32) ?Clipped {
        const whole = math.Rect.init(.zero, self.size);
        return self.clipTo(whole, whole.part(from, percent));
    }

    /// 纹理中的有效像素区域。
    pub fn rect(self: *const Image) math.Rect {
        return .init(self.offset, self.pixelSize());
    }

    pub fn uvFlip(self: Image, flip: Flip) math.Vector4 {
        var uv = self.uvRect();
        if (flip.x) uv.x, uv.z = .{ uv.x + uv.z, -uv.z };
        if (flip.y) uv.y, uv.w = .{ uv.y + uv.w, -uv.w };
        return uv;
    }

    pub fn uvRect(self: Image) math.Vector4 {
        return .initSize(self.offset, self.pixelSize());
    }
};

pub const atlas = struct {
    // 独立图集整体覆盖清单中的图集。
    pub const hasAtlas = options.hasAtlas or catalog.atlas != null;
    const config: Atlas = if (options.hasAtlas)
        @import("atlas")
    else
        catalog.atlas.?;
    pub const sourceAtlas = blk: {
        var source = config;
        source.imageNames = &.{};
        source.frameNames = &.{};
        break :blk source;
    };

    pub const StaticImage = atlasEnum(.image);
    pub const StaticFrames = atlasEnum(.frames);

    fn atlasEnum(comptime kind: enum { image, frames }) type {
        if (!hasAtlas) return enum {};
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
    pub const staticView: View = .{ .id = 0x00010001 };

    /// 返回静态图集的第 0 层。预留可写页时可调用 graphics.writableImage(image)。
    pub fn getStatic() Image {
        if (!hasAtlas) @panic("Static atlas is not configured");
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

    pub fn getFrames(name: StaticFrames) Frames {
        return sourceAtlas.frames[@backingInt(name)].withAtlas(getStatic());
    }

    // 同一图集的页面和子图共享视图，按各自的资源 ID 登记。
    pub fn register(source: Atlas, atlasView: View) Image {
        const pageCount = source.imagePaths.len;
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
};

fn countColumns(area: Vector2, size: Vector2, margin: f32, spacing: f32) u32 {
    std.debug.assert(size.x > 0 and size.y > 0);
    const width = area.x - 2 * margin;
    std.debug.assert(width >= size.x and area.y >= size.y + 2 * margin);
    // 最后一列之后没有间隔。
    return @intFromFloat((width + spacing) / (size.x + spacing));
}

/// 规则精灵表，所有坐标基于裁切前的逻辑图片。
pub const Sheet = struct {
    image: Image,
    grid: Grid,

    pub const Grid = struct {
        size: Vector2,
        columns: u32,
        margin: u16 = 0,
        spacing: u16 = 0,

        pub fn offset(self: Grid, index: u32) Vector2 {
            std.debug.assert(self.columns > 0);
            return self.offsetAt(index % self.columns, index / self.columns);
        }

        pub fn offsetAt(self: Grid, x: u32, y: u32) Vector2 {
            std.debug.assert(x < self.columns);
            const cell = Vector2.xy(@floatFromInt(x), @floatFromInt(y));
            const stride = self.size.add(.all(self.spacing));
            return stride.mul(cell).add(.all(self.margin));
        }
    };

    /// 紧密排列的网格从原图宽度推导列数；有边距或间隔时直接指定 grid。
    pub fn init(image: Image, size: Vector2) Sheet {
        const columns = countColumns(image.size, size, 0, 0);
        return .{ .image = image, .grid = .{ .size = size, .columns = columns } };
    }

    pub fn columnCount(self: *const Sheet) u32 {
        return self.grid.columns;
    }

    pub fn get(self: *const Sheet, index: u32) Image {
        return self.imageAtOffset(self.grid.offset(index));
    }

    /// 按从零开始的列号和行号取图。
    pub fn at(self: *const Sheet, x: u32, y: u32) Image {
        return self.imageAtOffset(self.grid.offsetAt(x, y));
    }

    fn imageAtOffset(self: *const Sheet, offset: Vector2) Image {
        const rect = math.Rect.init(offset, self.grid.size);
        const bounds = math.Rect.init(.zero, self.image.size);
        std.debug.assert(bounds.containsRect(rect));
        return self.image.sub(rect);
    }
};

pub const Atlas = struct {
    imagePaths: []const [:0]const u8,
    size: Vector2,
    images: []const Image,
    imageNames: []const []const u8 = &.{},
    frames: []const Frames = &.{},
    frameNames: []const []const u8 = &.{},
    filter: Filter = .nearest,
    pages: u8 = 0, // 在图片页之后预留的可写层数。
};

/// 独立装箱的网格帧，按原图行优先排列。借用 items，空帧也保留编号。
pub const Frames = struct {
    view: View = .{},
    filter: Filter = .nearest,
    size: Vector2,
    columns: u32,
    items: []const Item,

    /// 每帧不裁边时 4 字节，裁边时 8 字节。坐标上限 4095，单边裁边上限 255。
    /// 工具在导出时校验，实际素材超出范围时再考虑扩展。
    pub const Item = if (options.trim) packed struct(u64) {
        x: u12,
        y: u12,
        layer: u8 = 0,
        left: u8 = 0,
        top: u8 = 0,
        right: u8 = 0,
        bottom: u8 = 0,
    } else packed struct(u32) { x: u12, y: u12, layer: u8 = 0 };

    /// 帧记录使用图集绝对坐标和层号，只绑定纹理视图和采样方式。
    pub fn withAtlas(self: Frames, image: Image) Frames {
        var result = self;
        result.view = image.view;
        result.filter = image.filter;
        return result;
    }

    pub fn columnCount(self: Frames) u32 {
        return self.columns;
    }

    pub fn get(self: Frames, index: u32) Image {
        const f = self.items[index];
        var image = Image{
            .view = self.view,
            .layer = f.layer,
            .filter = self.filter,
            .offset = .xy(f.x, f.y),
            .size = self.size,
        };
        if (options.trim) {
            image.trim.min = .xy(f.left, f.top);
            image.trim.max = .xy(f.right, f.bottom);
        }
        return image;
    }

    pub fn at(self: Frames, x: u32, y: u32) Image {
        std.debug.assert(x < self.columns);
        return self.get(y * self.columns + x);
    }
};

/// 精灵动画借用帧切片，帧编号由精灵表解析。
pub const Animation = struct {
    pub const Clip = []const Frame;

    pub const Frame = struct {
        index: u32, // 帧编号，允许在播放序列中重复出现。
        duration: f32 = 0.1, // 持续时间，单位秒。
        event: u32 = 0, // 进入该帧时携带的事件值。
    };

    image: Image.Ref,
    size: Vector2,
    columns: u32 = 0, // 0 表示按图片宽度推导。
    margin: u16 = 0,
    spacing: u16 = 0,
    frames: Clip,
    loop: bool = true,

    /// 图片引用必须有效，按路径或 ID 引用的图片须已注册。
    pub fn animator(self: Animation) SheetAnimator {
        const img = Image.fromRef(self.image).?;
        const limit = countColumns(img.size, self.size, self.margin, self.spacing);
        const cols = if (self.columns == 0) limit else self.columns;
        std.debug.assert(cols <= limit);
        const grid = Sheet.Grid{
            .size = self.size,
            .columns = cols,
            .margin = self.margin,
            .spacing = self.spacing,
        };
        const sheet = Sheet{ .image = img, .grid = grid };
        return SheetAnimator.init(sheet, self.frames).withLoop(self.loop);
    }

    // 仅在编译期生成不可变帧切片。有运行时修改帧的需求时再考虑可变接口。

    /// 从第 0 帧开始生成等时长的连续帧。
    pub fn sequence(comptime count: u8, comptime duration: f32) Clip {
        return comptime blk: {
            std.debug.assert(count > 0 and duration > 0);
            var result: [count]Frame = undefined;
            for (&result, 0..) |*item, i| {
                item.* = .{ .index = @intCast(i), .duration = duration };
            }
            const frames = result;
            break :blk &frames;
        };
    }

    /// 倒序排列完整帧，保留每帧的时长和事件数据。
    pub fn reverse(comptime frames: Clip) Clip {
        return comptime blk: {
            std.debug.assert(frames.len > 0);
            @setEvalBranchQuota(1000 + frames.len);
            var result: [frames.len]Frame = undefined;
            const last = frames.len - 1;
            for (frames, 0..) |frame, i| result[last - i] = frame;
            const reversed = result;
            break :blk &reversed;
        };
    }

    /// 生成不重复首尾帧的往返序列。
    pub fn pingPong(comptime frames: Clip) Clip {
        comptime std.debug.assert(frames.len > 0);
        if (frames.len <= 2) return frames;
        const middle = frames[1 .. frames.len - 1];
        return comptime frames ++ reverse(middle);
    }
};

/// 不绑定图片来源的播放器，可由多个图层共享。
pub const Animator = AnimatorOf(void);
pub const SheetAnimator = AnimatorOf(Sheet);
pub const FrameAnimator = AnimatorOf(Frames);

const PlaybackState = packed struct(u8) {
    started: bool = false,
    paused: bool = false,
    _: u6 = 0,
};

/// 进入帧时携带该帧的 event，播放结束时不再进入新帧。
const AnimationEvent = union(enum) {
    start: u32,
    next: u32,
    loop: u32,
    end,
};

fn AnimatorOf(comptime Source: type) type {
    return struct {
        const Self = @This();
        pub const Event = AnimationEvent;

        source: Source,
        frames: Animation.Clip,
        loop: bool = true,
        remaining: f32 = 0, // 当前帧剩余秒数，负值表示需要补进后续帧的时间。
        index: u16 = 0, // 播放序号，等于帧数时已结束。
        state: PlaybackState = .{},

        pub const init = if (Source == void) initClip else initSource;

        fn initClip(frames: Animation.Clip) Self {
            return initSource({}, frames);
        }

        fn initSource(source: Source, frames: Animation.Clip) Self {
            std.debug.assert(frames.len > 0);
            std.debug.assert(frames.len <= std.math.maxInt(u16));
            for (frames) |f| std.debug.assert(f.duration > 0);
            return .{ .source = source, .frames = frames };
        }

        /// SheetAnimator 按精灵表配置切换动画，从第一帧开始播放。
        pub fn play(self: *Self, animation: Animation) void {
            self.* = animation.animator();
        }

        pub fn withLoop(self: Self, loop: bool) Self {
            var result = self;
            result.loop = loop;
            return result;
        }

        pub fn withPaused(self: Self, paused: bool) Self {
            var result = self;
            if (paused) result.pause() else result.unpause();
            return result;
        }

        pub fn withFinished(self: Self) Self {
            var result = self;
            result.stop();
            return result;
        }

        /// 返回当前帧的编号，播放结束后仍返回最后一帧的编号。
        pub fn frameIndex(self: *const Self) u32 {
            const frames = self.frames;
            return frames[@min(frames.len - 1, self.index)].index;
        }

        /// 暂停时间推进和事件消费，保留尚未取出的帧事件。
        pub fn pause(self: *Self) void {
            if (!self.isFinished()) self.state.paused = true;
        }

        pub fn unpause(self: *Self) void {
            self.state.paused = false;
        }

        pub fn isPaused(self: *const Self) bool {
            return self.state.paused;
        }

        pub fn isRunning(self: *const Self) bool {
            return !self.isPaused() and !self.isFinished();
        }

        /// 推进到当前时间对应的帧，丢弃途中事件；有事件推进时返回 true。
        pub fn update(self: *Self, delta: f32) bool {
            if (!self.advance(delta)) return false;
            while (self.nextEvent() != null) {}
            return true;
        }

        /// 扣除经过的时间，返回是否有事件待 nextEvent 取出。
        pub fn advance(self: *Self, delta: f32) bool {
            std.debug.assert(delta >= 0);
            if (!self.isRunning()) return false;
            self.remaining -= delta;
            return self.remaining <= 0;
        }

        /// 推进播放状态并返回下一事件，进入帧时累加时长，保留跨帧的时间差。
        pub fn nextEvent(self: *Self) ?Event {
            if (self.remaining > 0 or !self.isRunning()) return null;
            const frames = self.frames;
            if (!self.state.started) {
                self.state.started = true;
                self.remaining += frames[0].duration;
                return .{ .start = frames[0].event };
            }

            self.index += 1;
            if (self.index < frames.len) {
                const current = frames[self.index];
                self.remaining += current.duration;
                return .{ .next = current.event };
            }

            if (!self.loop) return .end;
            self.index = 0;
            self.remaining += frames[0].duration;
            return .{ .loop = frames[0].event };
        }

        pub fn stop(self: *Self) void {
            self.state.paused = false;
            self.index = @intCast(self.frames.len);
        }

        pub fn isFinished(self: *const Self) bool {
            return self.index == self.frames.len;
        }

        pub fn reset(self: *Self) void {
            self.index, self.remaining, self.state = .{ 0, 0, .{} };
        }

        /// 播放结束后仍显示最后一帧。
        pub fn image(self: *const Self) Image {
            return self.source.get(self.frameIndex());
        }

        /// 在当前帧所在行的基础上向下偏移 row 行。
        pub fn imageRow(self: *const Self, row: u32) Image {
            const first = row * self.source.columnCount();
            return self.source.get(first + self.frameIndex());
        }

        /// 按从零开始的播放序号取图，不改变播放进度。
        pub fn imageAt(self: *const Self, index: usize) Image {
            return self.source.get(self.frames[index].index);
        }
    };
}
