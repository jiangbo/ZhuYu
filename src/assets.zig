//! 解析资产清单，管理图片索引、资源包、文件加载和解码。
const std = @import("std");
const builtin = @import("builtin");
const options = @import("options");
const sk = @import("sokol");
const math = @import("internal/math.zig");
const fetch = @import("internal/fetch.zig");
const core = @import("internal/core.zig");

const Vector2 = math.Vector2;
const View = sk.gfx.View;
const oom = core.oom;
const Allocator = std.mem.Allocator;

// 动作保留清单中的字面量，由 window 选择配置并转换为按键。
const raw = @import("assets");
pub const actions = if (@hasField(@TypeOf(raw), "actions")) raw.actions else .{};
const File = struct {
    name: []const u8,
    path: []const u8,
    size: ?Vector2 = null,
};
const I18n = struct {
    names: []const []const u8 = &.{},
    languages: []const struct {
        name: []const u8,
        texts: []const []const u8,
    } = &.{},
};
const catalog: struct {
    actions: @TypeOf(actions) = actions,
    atlas: ?Atlas = null,
    files: []const File = &.{},
    audio: []const File = &.{},
    i18n: I18n = .{},
} = @import("assets");

// 名称只生成枚举，运行时按枚举值索引路径。
fn paths(comptime items: []const File) [items.len][]const u8 {
    @setEvalBranchQuota(items.len + 1000);
    var result: [items.len][]const u8 = undefined;
    for (items, &result) |item, *out| out.* = item.path;
    return result;
}

const filePaths = paths(catalog.files);
pub const FileName = core.enums.fromField(catalog.files, "name");

pub fn filePath(name: FileName) []const u8 {
    return filePaths[@backingInt(name)];
}

pub fn imageSize(comptime name: FileName) Vector2 {
    const file = catalog.files[@backingInt(name)];
    return file.size orelse @compileError(@tagName(name) ++ " is not a PNG image");
}

const audioPaths = paths(catalog.audio);
pub const AudioName = core.enums.fromField(catalog.audio, "name");

pub fn audioPath(name: AudioName) []const u8 {
    return audioPaths[@backingInt(name)];
}

/// 启动时优先匹配系统语言的完整标识，再匹配主语言，最后回退到第一项。
pub const i18n = struct {
    // 独立翻译表整体覆盖清单中的翻译表。
    const table: I18n = if (options.hasI18n) @import("i18n") else catalog.i18n;
    pub const Name = core.enums.fromNames(table.names);
    pub const Language = core.enums.fromField(table.languages, "name");

    pub var language: Language = undefined;

    fn initialLanguage(system: ?[]const u8) Language {
        const languages = std.enums.values(Language);
        var fallback = languages[0];
        const tag = system orelse return fallback;
        const primary = std.mem.sliceTo(tag, '-');
        for (languages) |item| {
            const name = @tagName(item);
            if (std.ascii.eqlIgnoreCase(name, tag)) return item;
            if (std.ascii.eqlIgnoreCase(name, primary)) fallback = item;
        }
        return fallback;
    }

    /// 按当前语言查询；返回的字符串借用静态清单，不因语言切换失效。
    pub fn get(name: Name) []const u8 {
        if (core.enums.len(Name) == 0) unreachable;
        const texts = table.languages[@backingInt(language)].texts;
        return texts[@backingInt(name)];
    }

    /// 按译文中的 {字段名} 插入整数或字符串，返回值借用调用方的缓冲区。
    pub fn format(buffer: []u8, name: Name, args: anytype) []const u8 {
        return core.formatNamed(buffer, get(name), args);
    }
};

var gpa: Allocator = undefined;

// 配置资产模块使用的分配器，不创建图形资源。
pub fn setup(gpa_: Allocator, systemLanguage: ?[]const u8) void {
    gpa = gpa_;
    if (comptime core.enums.len(i18n.Language) != 0) {
        i18n.language = i18n.initialLanguage(systemLanguage);
    }
}

pub fn deinit() void {
    imageCache.deinit(gpa);
}

// 图片索引与文件加载统计。
pub const Stats = struct {
    image: usize,
    /// 累计成功加载次数，与 LoadStats.totalLoaded 一致，包含 tryLoadFile。
    file: usize,
};

// 返回统计值副本，各项独立读取，不保证来自同一时刻。
pub fn queryStats() Stats {
    return .{
        .image = imageCache.count(),
        .file = fetch.queryStats().totalLoaded,
    };
}

const ImageCache = std.AutoHashMapUnmanaged(fetch.Id, Image);
var imageCache: ImageCache = .empty;

pub fn getOrPutImage(imageId: fetch.Id) ImageCache.GetOrPutResult {
    return imageCache.getOrPut(gpa, imageId) catch oom();
}

pub fn getImage(comptime path: []const u8) ?Image {
    return getImageById(comptime fetch.id(path));
}

pub fn getImageById(imageId: fetch.Id) ?Image {
    if (imageCache.get(imageId)) |image| return image;
    return if (builtin.is_test) .empty else null;
}

pub const Filter = enum(u1) { nearest, linear };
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

    /// 按从零开始的索引引用帧组中的单张图片。
    pub const FrameRef = struct { frames: Frames.Ref, index: u32 };

    /// 配置中的图片引用。只有静态图集包含图片时才提供 name 分支。
    pub const Ref = if (hasNames) union(enum) {
        name: Name,
        path: []const u8,
        id: fetch.Id,
        frame: FrameRef,
    } else union(enum) { path: []const u8, id: fetch.Id, frame: FrameRef };

    /// name 直接按索引取图，path 和 id 只查询已注册的资源。
    pub fn fromRef(value: ?Ref) ?Image {
        const ref = value orelse return null;
        if (hasNames and ref == .name) return atlas.get(ref.name);
        if (ref == .frame) return Frames.fromRef(ref.frame.frames).get(ref.frame.index);

        const imageId = if (ref == .path) fetch.id(ref.path) else ref.id;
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
        const part = content.overlap(subRect) orelse {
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
        const area = dest.overlap(clip) orelse return null;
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
            imageCache.putAssumeCapacity(fetch.id(path), .{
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
    reserved: bool = false, // 图片页内是否有预留的可写区域。
    pages: u8 = 0, // 在图片页之后预留的可写层数。
};

/// 独立装箱的网格帧，按原图行优先排列。借用 items，空帧也保留编号。
pub const Frames = struct {
    pub const Name = atlas.StaticFrames;
    const hasNames = core.enums.len(Name) != 0;

    /// 有静态帧组时可按名称引用。直接传入的帧组仍借用原有的 items。
    pub const Ref = if (hasNames) union(enum) {
        name: Name,
        frames: Frames,
    } else union(enum) { frames: Frames };

    pub fn fromRef(ref: Ref) Frames {
        if (hasNames and ref == .name) return atlas.getFrames(ref.name);
        return ref.frames;
    }

    view: View = .{},
    filter: Filter = .nearest,
    size: Vector2,
    columns: u16,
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

/// 动画借用播放序列，来源决定如何将帧编号解析成图片。
pub const Animation = struct {
    pub const Clip = []const Frame;

    pub const Frame = struct {
        index: u32, // 帧编号，允许在播放序列中重复出现。
        duration: f32 = 0.1, // 持续时间，单位秒。
        event: u32 = 0, // 进入该帧时携带的事件值。
    };

    pub const Source = union(enum) {
        none,
        name: Frames.Name,
        frames: Frames,
        sheet: SheetSource,

        fn toFrames(self: Source) Frames {
            return switch (self) {
                .name => |name| atlas.getFrames(name),
                .frames => |frames| frames,
                else => unreachable,
            };
        }
    };

    pub const SheetSource = struct {
        image: Image.Ref,
        size: Vector2,
        columns: u32 = 0, // 0 表示按图片宽度推导。
        margin: u16 = 0,
        spacing: u16 = 0,

        /// 按路径或 ID 引用的图片须已注册。
        pub fn toSheet(self: SheetSource) Sheet {
            const img = Image.fromRef(self.image).?;
            const limit = countColumns(img.size, self.size, self.margin, self.spacing);
            const cols = if (self.columns == 0) limit else self.columns;
            std.debug.assert(cols <= limit);
            return .{ .image = img, .grid = .{
                .size = self.size,
                .columns = cols,
                .margin = self.margin,
                .spacing = self.spacing,
            } };
        }
    };

    source: Source = .none,
    clip: Clip,
    loop: bool = true,

    /// 只创建播放进度，允许多个图层共享同一序列。
    pub fn animator(self: Animation) Animator {
        return Animator.init(self.clip).withLoop(self.loop);
    }

    /// 来源必须为 .sheet，创建时解析图片和网格。
    pub fn sheetAnimator(self: Animation) SheetAnimator {
        const sheet = self.source.sheet.toSheet();
        return SheetAnimator.init(sheet, self.clip).withLoop(self.loop);
    }

    /// 来源必须为 .name 或 .frames，创建时解析帧组引用。
    pub fn frameAnimator(self: Animation) FrameAnimator {
        const frames = self.source.toFrames();
        return FrameAnimator.init(frames, self.clip).withLoop(self.loop);
    }

    /// 从帧编号所在行向下偏移 row 行。无图片来源时由调用方绘制。
    pub fn image(self: *const Animation, row: u32, frame: u32) ?Image {
        switch (self.source) {
            .none => return null,
            .name, .frames => {
                const frames = self.source.toFrames();
                return frames.get(row * frames.columnCount() + frame);
            },
            .sheet => |source| {
                const sheet = source.toSheet();
                return sheet.get(row * sheet.columnCount() + frame);
            },
        }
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
            const clip = result;
            break :blk &clip;
        };
    }

    /// 倒序排列完整帧，保留每帧的时长和事件数据。
    pub fn reverse(comptime clip: Clip) Clip {
        return comptime blk: {
            std.debug.assert(clip.len > 0);
            @setEvalBranchQuota(1000 + clip.len);
            var result: [clip.len]Frame = undefined;
            const last = clip.len - 1;
            for (clip, 0..) |frame, i| result[last - i] = frame;
            const reversed = result;
            break :blk &reversed;
        };
    }

    /// 生成不重复首尾帧的往返序列。
    pub fn pingPong(comptime clip: Clip) Clip {
        comptime std.debug.assert(clip.len > 0);
        if (clip.len <= 2) return clip;
        const middle = clip[1 .. clip.len - 1];
        return comptime clip ++ reverse(middle);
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
        const Clip = Animation.Clip;
        pub const Event = AnimationEvent;

        source: Source,
        clip: Clip,
        loop: bool = true,
        remaining: f32 = 0, // 当前帧剩余秒数，负值表示需要补进后续帧的时间。
        index: u16 = 0, // 播放序号，等于帧数时已结束。
        state: PlaybackState = .{},

        pub const init = if (Source == void) initClip else initSource;
        pub const play = if (Source == void) playClip else playSource;

        fn initClip(clip: Clip) Self {
            return initSource({}, clip);
        }

        fn initSource(source: Source, clip: Clip) Self {
            std.debug.assert(clip.len > 0);
            std.debug.assert(clip.len <= std.math.maxInt(u16));
            for (clip) |f| std.debug.assert(f.duration > 0);
            return .{ .source = source, .clip = clip };
        }

        /// 保留当前来源，按新的序列和循环设置从第一帧开始播放。
        pub fn playClip(self: *Self, clip: Clip, loop: bool) void {
            self.playSource(self.source, clip, loop);
        }

        /// 更换来源和播放序列，从第一帧开始播放。
        fn playSource(self: *Self, source: Source, clip: Clip, loop: bool) void {
            self.* = initSource(source, clip).withLoop(loop);
        }

        pub fn withLoop(self: Self, loop: bool) Self {
            var result = self;
            result.loop = loop;
            return result;
        }

        pub fn withPaused(self: Self, paused: bool) Self {
            var result = self;
            result.setPaused(paused);
            return result;
        }

        pub fn withFinished(self: Self) Self {
            var result = self;
            result.stop();
            return result;
        }

        /// 返回当前帧的编号，播放结束后仍返回最后一帧的编号。
        pub fn frameIndex(self: *const Self) u32 {
            const clip = self.clip;
            return clip[@min(clip.len - 1, self.index)].index;
        }

        /// 暂停时保留尚未取出的帧事件，已结束的动画不受影响。
        pub fn setPaused(self: *Self, paused: bool) void {
            self.state.paused = paused and !self.isFinished();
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
            const clip = self.clip;
            if (!self.state.started) {
                self.state.started = true;
                self.remaining += clip[0].duration;
                return .{ .start = clip[0].event };
            }

            self.index += 1;
            if (self.index < clip.len) {
                const current = clip[self.index];
                self.remaining += current.duration;
                return .{ .next = current.event };
            }

            if (!self.loop) return .end;
            self.index = 0;
            self.remaining += clip[0].duration;
            return .{ .loop = clip[0].event };
        }

        pub fn stop(self: *Self) void {
            self.state.paused = false;
            self.index = @intCast(self.clip.len);
        }

        pub fn isFinished(self: *const Self) bool {
            return self.index == self.clip.len;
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
            return self.source.get(self.clip[index].index);
        }
    };
}
