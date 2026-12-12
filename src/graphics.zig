const std = @import("std");
const options = @import("options");
const sk = @import("sokol");
const shader = @import("shader");

const core = @import("internal/core.zig");
const math = @import("internal/math.zig");
const assets = @import("assets.zig");
const camera = @import("camera.zig");

pub const View = sk.gfx.View;
pub const Pipeline = sk.gfx.Pipeline;
pub const ShaderDesc = sk.gfx.ShaderDesc;
pub const BlendState = sk.gfx.BlendState;

pub const Blend = enum {
    alpha,
    /// 预乘加法混合：将源像素 RGB 直接累加到目标画面，保持目标不透明度不变。
    add,
    /// 预乘乘法混合（目标需不透明）：透明区保留原画面，半透明区按 alpha 乘色。
    multiply,

    pub fn state(self: Blend) BlendState {
        return switch (self) {
            .alpha => .{
                .enabled = true,
                .src_factor_rgb = .ONE,
                .dst_factor_rgb = .ONE_MINUS_SRC_ALPHA,
                .src_factor_alpha = .ONE,
                .dst_factor_alpha = .ONE_MINUS_SRC_ALPHA,
            },
            .add => .{
                .enabled = true,
                .src_factor_rgb = .ONE,
                .dst_factor_rgb = .ONE,
                .src_factor_alpha = .ZERO,
                .dst_factor_alpha = .ONE,
            },
            .multiply => .{
                .enabled = true,
                .src_factor_rgb = .DST_COLOR,
                .dst_factor_rgb = .ONE_MINUS_SRC_ALPHA,
                .src_factor_alpha = .ZERO,
                .dst_factor_alpha = .ONE,
            },
        };
    }
};

pub const queryBackend = sk.gfx.queryBackend;

var quadShader: sk.gfx.Shader = .{};

// 使用默认 quad 着色器和指定混合模式创建流水线。
// 纹理只采样视图的第 0 级 mip。
pub fn createQuadPipeline(blend: Blend) Pipeline {
    if (quadShader.id == 0) {
        quadShader = sk.gfx.makeShader(shader.quadShaderDesc(queryBackend()));
        assets.gpu.addShader(quadShader);
    }
    return createShaderPipeline(quadShader, blend.state());
}

// 使用引擎顶点布局和指定混合状态创建流水线，资源由 assets.gpu 统一释放。
pub fn createPipeline(desc: ShaderDesc, blend: BlendState) Pipeline {
    const shaderHandle = sk.gfx.makeShader(desc);
    assets.gpu.addShader(shaderHandle);
    return createShaderPipeline(shaderHandle, blend);
}

fn createShaderPipeline(shaderHandle: sk.gfx.Shader, blend: BlendState) Pipeline {
    var vertexLayout = sk.gfx.VertexLayoutState{};

    vertexLayout.attrs[0].format = .FLOAT2;
    vertexLayout.attrs[1].format = .UBYTE4;
    vertexLayout.attrs[2].format = .FLOAT;
    vertexLayout.attrs[3].format = .FLOAT2;
    vertexLayout.attrs[4].format = .FLOAT2;
    vertexLayout.attrs[5].format = .FLOAT4;
    vertexLayout.attrs[6].format = .UBYTE4N;
    vertexLayout.attrs[7].format = .UBYTE4N;
    vertexLayout.attrs[8].format = .FLOAT2;
    vertexLayout.buffers[0].step_func = .PER_INSTANCE;

    const pipeline = sk.gfx.makePipeline(.{
        .shader = shaderHandle,
        .layout = vertexLayout,
        .primitive_type = .TRIANGLE_STRIP,
        .colors = init: {
            var c: [8]sk.gfx.ColorTargetState = @splat(.{});
            c[0] = .{ .blend = blend };
            break :init c;
        },
    });
    assets.gpu.addPipeline(pipeline);
    return pipeline;
}

const Vector2 = math.Vector2;
pub const ImageId = assets.Id;

// 图片实例的顶点布局，由资产模块暂存、合批模块提交绘制。
pub const Vertex = extern struct {
    position: Vector2 = .zero, // 世界坐标中的固定变换中心。
    layer: u8 = 0, // 纹理数组层号，与保留字节共用一个 UBYTE4 属性。
    filter: Filter = .nearest, // 本实例的采样方式。
    snap: bool = false, // 是否对齐顶点到像素边界。
    reservedAfter: u8 = 0, // 保留字节，暂不分配用途。
    radian: f32 = 0, // 旋转弧度
    size: Vector2, // 缩放后的绘制尺寸。
    pivot: Vector2 = .zero, // 固定中心在图片中的归一化位置。
    uvRect: math.Vector4, // 纹理 UV 区域
    color: Color = .white, // 乘色，按通道乘纹理。
    // 加色规则见 batch.Option；自己的 Alpha 控制强度，不受 color.a 控制。
    addColor: Color = .all(0),
    skew: Vector2 = .zero, // 斜切弧度，x 改变 Y 轴，y 改变 X 轴方向。

    /// 根据已翻转的 UV 将逻辑顶点缩到有效区域，保持变换中心不变。
    pub fn applyTrim(self: *Vertex, image: Image) void {
        if (!options.trim) return;
        const part = Vector2.xy(@abs(self.uvRect.z), @abs(self.uvRect.w));
        if (part.x <= 0 or part.y <= 0) {
            self.size = .zero;
            return;
        }
        if (part.equal(image.size)) return;

        var min = image.trim.min;
        if (self.uvRect.z < 0) min.x = image.trim.max.x;
        if (self.uvRect.w < 0) min.y = image.trim.max.y;
        self.pivot = self.pivot.mul(image.size).sub(min).div(part);
        self.size = self.size.mul(part.div(image.size));
    }

    comptime {
        // 编译时检查实例大小，防止字段变更破坏布局约定。
        std.debug.assert(@sizeOf(Vertex) == 64);
    }
};

pub fn queryViewSize(view: View) Vector2 {
    const image = sk.gfx.queryViewImage(view);
    return .{
        .x = @floatFromInt(sk.gfx.queryImageWidth(image)),
        .y = @floatFromInt(sk.gfx.queryImageHeight(image)),
    };
}

/// 配置使用整数或枚举扩展值，转换时该值必须能用 u16 表示。
/// frames 始终借用原切片，调用方负责保持其有效。
fn SourceT(comptime T: type) type {
    return struct {
        imageId: ImageId,
        size: Vector2, // 单帧尺寸
        frames: []const Animation.Frame,
        loop: bool = true, // 是否循环播放
        // 整数默认 0，枚举默认第一个声明的值。
        extend: T = switch (@typeInfo(T)) {
            .int => 0,
            .@"enum" => std.enums.values(T)[0],
            else => @compileError("extend must be an integer or enum"),
        },

        pub fn toSource(self: @This()) Animation.Source {
            return .{
                .imageId = self.imageId,
                .size = self.size,
                .frames = self.frames,
                .loop = self.loop,
                .extend = core.toIndex(u16, self.extend),
            };
        }
    };
}

fn SliceSource(T: type) type {
    return []const SourceT(T);
}

/// 按枚举名称配置动画源，可直接从 ZON 导入，省略的动作默认为 null。
fn EnumSource(T: type) type {
    const Source = ?Animation.Source;
    return std.enums.EnumFieldStruct(T, Source, @as(Source, null));
}

fn Sources(T: type) type {
    return struct {
        sources: SliceSource(T),

        pub fn init(sources: SliceSource(T)) @This() {
            return .{ .sources = sources };
        }

        pub fn initChecked(sources: SliceSource(T)) @This() {
            for (sources, 0..) |src, index| {
                std.debug.assert(@backingInt(src.extend) == index);
            }
            return .init(sources);
        }

        /// 编译期整理缺项或乱序配置；枚举必须从零开始连续编号。
        /// 缺省动作的 frames 为空，不能用于播放。
        pub fn generate(comptime configs: SliceSource(T)) @This() {
            const sources = comptime blk: {
                const values = std.enums.values(T);
                var result = std.mem.zeroes([values.len]SourceT(T));
                for (values, 0..) |tag, index| {
                    std.debug.assert(@backingInt(tag) == index);
                    result[index].extend = tag;
                }
                for (configs) |src| {
                    result[@backingInt(src.extend)] = src;
                }
                break :blk result;
            };
            return .{ .sources = &sources };
        }

        /// 编译期按字段名生成源，缺省动作保留空帧占位。
        pub fn fromStruct(comptime configs: EnumSource(T)) @This() {
            const sources = comptime blk: {
                const values = std.enums.values(T);
                var result: [values.len]SourceT(T) = undefined;
                for (values, 0..) |tag, index| {
                    std.debug.assert(@backingInt(tag) == index);
                    const src = @field(configs, @tagName(tag)) orelse
                        std.mem.zeroes(Animation.Source);
                    result[index] = .{
                        .imageId = src.imageId,
                        .size = src.size,
                        .frames = src.frames,
                        .loop = src.loop,
                        .extend = tag,
                    };
                }
                break :blk result;
            };
            return .{ .sources = &sources };
        }

        pub fn get(self: @This(), action: T) Animation.Source {
            return self.sources[core.toIndex(usize, action)].toSource();
        }
    };
}

const graphics = @This();
pub const Animation = struct {
    pub const Frame = struct {
        offset: Vector2, // 图集中的偏移位置
        duration: f32 = 0.1, // 持续时间，单位秒
        extend: u32 = 0, // 自由扩展
    };

    pub const Frames = []const Frame;
    pub const Step = enum { start, next, loop, end };
    pub const Source = graphics.SourceT(u16);
    pub const SourceT = graphics.SourceT;
    pub const SliceSource = graphics.SliceSource;
    pub const EnumSource = graphics.EnumSource;
    pub const Sources = graphics.Sources;

    pub const framesX = graphics.frame.x;
    pub const reverseFrames = graphics.frame.reverse;
    pub const pingPong = graphics.frame.pingPong;
    pub const pingPongX = graphics.frame.pingPongX;

    // 负号表示首帧事件尚未取出；其绝对值仍是累计时间。
    elapsed: f32 = -0.0,
    index: u16 = 0,
    row: u16 = 0,
    source: Source,
    image: Image,

    pub fn init(image: Image, size: Vector2, frames: Frames) Animation {
        const id = std.math.maxInt(u32);
        return create(.{ .imageId = id, .frames = frames, .size = size }, image);
    }

    pub fn initSource(source: Source) Animation {
        return create(source, null);
    }

    fn create(source: Source, image: ?Image) Animation {
        comptime std.debug.assert(@sizeOf(Animation) <= 40 + @sizeOf(Image));
        std.debug.assert(source.frames.len != 0);
        for (source.frames) |f| std.debug.assert(f.duration > 0);
        const img = image orelse assets.getImageById(source.imageId).?;
        return .{ .source = source, .image = img };
    }

    pub fn initFinished(source: Source) Animation {
        var self = Animation.initSource(source);
        self.stop();
        return self;
    }

    pub fn subImage(self: *const Animation) Image {
        return self.subImageAt(@intCast(self.index));
    }

    pub fn frame(self: *const Animation) Frame {
        const frames = self.source.frames;
        return frames[@min(frames.len - 1, self.index)];
    }

    pub fn subImageAt(self: *const Animation, index: usize) Image {
        const frames = self.source.frames;
        var offset = frames[@min(frames.len - 1, index)].offset;
        offset.y += @as(f32, @floatFromInt(self.row)) * self.source.size.y;
        return self.image.sub(.init(offset, self.source.size));
    }

    pub fn play(self: *Animation, source: Source, row: anytype) void {
        self.* = .initSource(source);
        self.row = core.toIndex(u16, row);
    }

    pub fn playSource(self: *Animation, source: Source) void {
        self.play(source, self.row);
    }

    pub fn playRow(self: *Animation, row: anytype) void {
        self.row = core.toIndex(u16, row);
        self.reset();
    }

    /// 推进到当前时间对应的帧，丢弃途中事件；有事件推进时返回 true。
    pub fn update(self: *Animation, delta: f32) bool {
        if (!self.advance(delta)) return false;
        while (self.nextStep() != null) {}
        return true;
    }

    /// 累加时间；返回本帧是否有事件待 nextStep 取出。
    pub fn advance(self: *Animation, delta: f32) bool {
        std.debug.assert(delta >= 0);
        if (self.isFinished()) return false;
        if (std.math.signbit(self.elapsed)) {
            self.elapsed -= delta;
            return true;
        }
        self.elapsed += delta;
        return self.elapsed >= self.source.frames[self.index].duration;
    }

    /// 取出下一个事件；play/reset 会清除剩余时间并重新产生首帧事件。
    pub fn nextStep(self: *Animation) ?Step {
        if (self.isFinished()) return null;
        if (std.math.signbit(self.elapsed)) {
            self.elapsed = -self.elapsed;
            return .start;
        }
        const current = self.source.frames[self.index];
        if (self.elapsed < current.duration) return null; // 还未到下一帧

        self.elapsed -= current.duration;
        self.index += 1;
        if (self.index < self.source.frames.len) return .next; // 下一帧
        if (!self.source.loop) return .end; // 动画结束
        self.index = 0; // 循环播放
        return .loop;
    }

    pub fn getEnumFrame(self: *const Animation, T: type) T {
        return @fromBackingInt(@intCast(self.frame().extend));
    }

    pub fn getEnumExtend(self: *const Animation, T: type) T {
        return @fromBackingInt(@intCast(self.source.extend));
    }

    pub fn stop(self: *Animation) void {
        self.index = @intCast(self.source.frames.len);
    }

    pub fn isRunning(self: *const Animation) bool {
        return self.index < self.source.frames.len;
    }

    pub fn isFinished(self: *const Animation) bool {
        return self.index == self.source.frames.len;
    }

    pub fn reset(self: *Animation) void {
        self.index, self.elapsed = .{ 0, -0.0 };
    }
};

const frame = struct {
    const Frame = Animation.Frame;

    fn x(comptime count: u8, size: Vector2, d: f32) [count]Frame {
        var result: [count]Frame = undefined;
        for (&result, 0..) |*item, i| {
            const index: f32 = @floatFromInt(i);
            item.* = .{ .offset = .xy(index * size.x, 0), .duration = d };
        }
        return result;
    }

    /// 倒序复制完整帧；输入非空，输出容量至少为输入长度，不能重叠。
    fn reverse(frames: []const Frame, buffer: []Frame) []Frame {
        std.debug.assert(frames.len > 0 and buffer.len >= frames.len);
        const result = buffer[0..frames.len];
        @memcpy(result, frames);
        std.mem.reverse(Frame, result);
        return result;
    }

    /// 生成不重复端点的往返序列；输入非空，输出容量需足够，不能重叠。
    fn pingPong(frames: []const Frame, buffer: []Frame) []Frame {
        const len = pingPongLen(frames.len);
        std.debug.assert(buffer.len >= len);
        const result = buffer[0..len];
        @memcpy(result[0..frames.len], frames);
        if (frames.len > 2) {
            _ = reverse(frames[1 .. frames.len - 1], result[frames.len..]);
        }
        return result;
    }

    fn pingPongLen(len: usize) usize {
        std.debug.assert(len > 0);
        return if (len == 1) 1 else len * 2 - 2;
    }

    fn pingPongX(comptime n: u8, size: Vector2, d: f32) [pingPongLen(n)]Frame {
        const frames = x(n, size, d);
        var result: [pingPongLen(n)]Frame = undefined;
        _ = pingPong(&frames, &result);
        return result;
    }
};

pub const Filter = enum(u8) { nearest, linear };
pub const Flip = struct { x: bool = false, y: bool = false };

// 图集取样使用纹理像素，绘制区域使用相对排版起点的逻辑单位。
pub const Glyph = struct { image: Image, rect: math.Rect, advance: f32 };

/// 裁后的图片及其目标矩形。
pub const Clipped = struct { image: Image, rect: math.Rect };

pub const Image = struct {
    view: sk.gfx.View = .{},
    layer: u8 = 0, // 纹理数组层号，范围 0～255。
    filter: Filter = .nearest, // 图片默认的采样方式。
    offset: Vector2 = .zero, // 有效像素在纹理中的起点。
    size: Vector2 = .zero, // 裁切前的逻辑尺寸。
    trim: if (options.trim) Trim else struct {} = .{},

    pub const Trim = struct {
        min: Vector2 = .zero, // 左、上裁切量。
        max: Vector2 = .zero, // 右、下裁切量。
    };

    pub const Static = assets.atlas.StaticImage;
    const hasStatic = @typeInfo(Static).@"enum".field_names.len != 0;

    /// 配置中的图片引用。只有静态图集包含图片时才提供 static 分支。
    pub const Ref = if (hasStatic) union(enum) {
        none,
        static: Static,
        path: []const u8,
        id: ImageId,
    } else union(enum) { none, path: []const u8, id: ImageId };

    pub const empty: Image = .{};

    /// static 直接按索引取图，path 和 id 只查询已注册的资源。
    pub fn fromRef(ref: Ref) ?Image {
        if (ref == .none) return null;
        if (hasStatic and ref == .static) return assets.atlas.get(ref.static);

        const id = if (ref == .path) assets.id(ref.path) else ref.id;
        return assets.getImageById(id);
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

    /// 从图集或其子图获取首个完整可写页。图集必须已创建并预留可写页。
    pub fn writable(self: Image) Image {
        const view = self.view;
        const layer = assets.gpu.firstWritable(view).?;
        return .{
            .view = view,
            .layer = layer,
            .size = queryViewSize(view),
            .filter = self.filter,
        };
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
        if (clip.contains(dest)) return .{ .image = self, .rect = dest };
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

pub const NineImage = struct {
    pub const Patch = struct { min: Vector2, max: Vector2 };
    pub const Source = struct { rect: math.Rect, patch: Patch };

    image: Image,
    patch: Patch,

    pub fn init(image: Image, patch: Patch) NineImage {
        return .{ .image = image, .patch = patch };
    }

    pub fn rectAt(self: NineImage, pos: Vector2) math.Rect {
        return .init(pos, self.image.size);
    }

    pub fn from(image: Image, source: Source) NineImage {
        return .init(image.sub(source.rect), source.patch);
    }
};

pub const Atlas = struct {
    imagePaths: []const [:0]const u8,
    size: Vector2,
    images: []const Image,
    names: []const []const u8 = &.{}, // 与 images 一一对应，编译期生成路径枚举。
    filter: Filter = .nearest,
    pages: u8 = 0, // 在图片页之后预留的可写层数。
};

pub const RenderTarget = struct {
    pass: sk.gfx.Pass = .{},
    image: Image = .{ .view = .{}, .size = .zero },

    // 释放两个视图及底层纹理，共享采样器仍由 assets 管理。
    pub fn deinit(self: RenderTarget) void {
        const texture = sk.gfx.queryViewImage(self.image.view);
        sk.gfx.destroyView(self.pass.attachments.colors[0]);
        assets.gpu.destroyView(self.image.view);
        assets.gpu.destroyImage(texture);
    }
};

pub fn createRenderTarget(size: Vector2, filter: Filter) RenderTarget {
    const colorImage = assets.gpu.makeImage(.{
        .usage = .{ .color_attachment = true },
        .width = @intFromFloat(size.x),
        .height = @intFromFloat(size.y),
        .sample_count = 1,
        .type = .ARRAY,
    });

    var pass = sk.gfx.Pass{};
    pass.attachments.colors[0] = sk.gfx.makeView(.{
        .color_attachment = .{ .image = colorImage },
    });

    const view = assets.gpu.makeView(.{ .texture = .{ .image = colorImage } });
    return .{
        .pass = pass,
        .image = .{ .view = view, .size = size, .filter = filter },
    };
}

pub const RenderPass = struct {
    target: ?*const RenderTarget = null,
    viewport: ?math.Rect = null,

    // 返回实际像素视口；离屏默认覆盖纹理，窗口默认使用游戏视口。
    pub fn queryViewport(self: RenderPass) math.Rect {
        if (self.viewport) |view| return view;
        if (self.target) |target| return target.image.rect();
        return camera.pixel.viewRect();
    }

    // 返回绘制坐标尺寸；窗口默认使用游戏逻辑尺寸，自定义区域使用像素尺寸。
    pub fn querySize(self: RenderPass) Vector2 {
        if (self.viewport) |view| return view.size;
        if (self.target) |target| return target.image.size;
        return camera.size();
    }
};

// RGBA 通道使用 0～255，计算时转为浮点，保存时舍入。
pub const Color = extern struct {
    r: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,
    a: u8 = 255,

    pub const black = Color.gray(0, 255); // 黑色
    pub const white = Color.all(255); // 白色
    pub const midGray = Color.gray(128, 255); // 中灰色
    pub const red = Color.rgb(255, 0, 0); // 红色
    pub const green = Color.rgb(0, 255, 0); // 绿色
    pub const blue = Color.rgb(0, 0, 255); // 蓝色
    pub const yellow = Color.rgb(255, 255, 0); // 黄色
    pub const cyan = Color.rgb(0, 255, 255); // 青色
    pub const magenta = Color.rgb(255, 0, 255); // 品红色

    // 创建不透明颜色。
    pub fn rgb(r: u8, g: u8, b: u8) Color {
        return .{ .r = r, .g = g, .b = b };
    }

    // 创建带透明度的颜色。
    pub fn rgba(r: u8, g: u8, b: u8, a: u8) Color {
        return .{ .r = r, .g = g, .b = b, .a = a };
    }

    // 将 RGBA 四个通道设为同一个值。
    pub fn all(value: u8) Color {
        return .{ .r = value, .g = value, .b = value, .a = value };
    }

    // 创建带透明度的灰色。
    pub fn gray(v: u8, a: u8) Color {
        return .{ .r = v, .g = v, .b = v, .a = a };
    }

    // 返回指定透明度的颜色，比例限制在 0～1，RGB 保持不变。
    pub fn withAlpha(self: Color, percent: f32) Color {
        const opacity = std.math.clamp(percent, 0, 1);
        var color = self;
        color.a = @intFromFloat(@round(opacity * 255));
        return color;
    }

    // 按比例调整现有透明度，RGB 保持不变。
    pub fn scaleAlpha(self: Color, scale: f32) Color {
        var color = self;
        const alpha: f32 = @floatFromInt(self.a);
        color.a = @intFromFloat(@round(alpha * std.math.clamp(scale, 0, 1)));
        return color;
    }

    // 将 RGBA 通道归一化为 0～1，复用 Sokol 的浮点颜色类型。
    pub fn toFloat(self: Color) sk.gfx.Color {
        return .{
            .r = @as(f32, @floatFromInt(self.r)) / 255,
            .g = @as(f32, @floatFromInt(self.g)) / 255,
            .b = @as(f32, @floatFromInt(self.b)) / 255,
            .a = @as(f32, @floatFromInt(self.a)) / 255,
        };
    }

    // 将浮点 RGBA 限制到 0～1，再舍入到最近的字节值。
    pub fn fromFloat(color: sk.gfx.Color) Color {
        var result: Color = undefined;
        inline for (.{ "r", "g", "b", "a" }) |field| {
            const value = std.math.clamp(@field(color, field), 0, 1);
            @field(result, field) = @intFromFloat(@round(value * 255));
        }
        return result;
    }

    // 将线性 RGB 转为 sRGB，保持透明度。
    pub fn toSrgb(self: Color) Color {
        return .{
            .r = linearToSrgb(self.r),
            .g = linearToSrgb(self.g),
            .b = linearToSrgb(self.b),
            .a = self.a,
        };
    }

    // 在两个颜色之间插值，结果限制在字节范围内。
    pub fn mix(self: Color, other: Color, t: f32) Color {
        var result: Color = undefined;
        inline for (.{ "r", "g", "b", "a" }) |field| {
            const start: f32 = @floatFromInt(@field(self, field));
            const end: f32 = @floatFromInt(@field(other, field));
            @field(result, field) = @intFromFloat(
                @round(std.math.clamp(std.math.lerp(start, end, t), 0, 255)),
            );
        }
        return result;
    }

    // 归一化后转换，再舍入到最近的字节值。
    fn linearToSrgb(value: u8) u8 {
        const v = @as(f32, @floatFromInt(value)) / 255;
        const result = if (v <= 0.0031308) v * 12.92 else //
            1.055 * std.math.pow(f32, v, 1.0 / 2.4) - 0.055;
        return @intFromFloat(@round(std.math.clamp(result * 255, 0, 255)));
    }
};
