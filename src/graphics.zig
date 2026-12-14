const std = @import("std");
const options = @import("options");
const sk = @import("sokol");
const shader = @import("shader");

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

    /// 没有规则网格，不能调用 get 或 at。
    pub const empty: Sheet = .{
        .image = .empty,
        .grid = .{ .size = .zero, .columns = 0 },
    };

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
    pub fn withAtlas(self: Frames, atlas: Image) Frames {
        var result = self;
        result.view = atlas.view;
        result.filter = atlas.filter;
        return result;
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
        const factor = std.math.clamp(scale, 0, 1);
        color.a = @intFromFloat(@round(self.a * factor));
        return color;
    }

    // 将 RGBA 通道归一化为 0～1，复用 Sokol 的浮点颜色类型。
    pub fn toFloat(self: Color) sk.gfx.Color {
        return .{
            .r = @as(f32, self.r) / 255,
            .g = @as(f32, self.g) / 255,
            .b = @as(f32, self.b) / 255,
            .a = @as(f32, self.a) / 255,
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
            const start: f32 = @field(self, field);
            const end: f32 = @field(other, field);
            @field(result, field) = @intFromFloat(
                @round(std.math.clamp(std.math.lerp(start, end, t), 0, 255)),
            );
        }
        return result;
    }

    // 归一化后转换，再舍入到最近的字节值。
    fn linearToSrgb(value: u8) u8 {
        const v = @as(f32, value) / 255;
        const result = if (v <= 0.0031308) v * 12.92 else //
            1.055 * std.math.pow(f32, v, 1.0 / 2.4) - 0.055;
        return @intFromFloat(@round(std.math.clamp(result * 255, 0, 255)));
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

/// 播放器借用帧切片。使用 .empty 时由调用方根据 frameIndex 取图。
pub const Animator = struct {
    const State = packed struct(u8) {
        started: bool = false,
        paused: bool = false,
        _: u6 = 0,
    };

    /// 进入帧时携带该帧的 event，播放结束时不再进入新帧。
    pub const Event = union(enum) {
        start: u32,
        next: u32,
        loop: u32,
        end,
    };

    sheet: Sheet,
    frames: Animation.Clip,
    loop: bool = true,
    remaining: f32 = 0, // 当前帧剩余秒数，负值表示需要补进后续帧的时间。
    index: u16 = 0, // 播放序号，等于帧数时已结束。
    state: State = .{},

    pub fn init(sheet: Sheet, frames: Animation.Clip) Animator {
        std.debug.assert(frames.len > 0 and frames.len <= std.math.maxInt(u16));
        for (frames) |f| std.debug.assert(f.duration > 0);
        return .{ .sheet = sheet, .frames = frames };
    }

    /// 图片引用必须有效，按路径或 ID 引用的图片须已注册。
    pub fn from(animation: Animation) Animator {
        const img = Image.fromRef(animation.image).?;
        const margin: f32 = animation.margin;
        const spacing: f32 = animation.spacing;
        const limit = countColumns(img.size, animation.size, margin, spacing);
        const columns = if (animation.columns == 0) limit else animation.columns;
        std.debug.assert(columns <= limit);
        const grid = Sheet.Grid{
            .size = animation.size,
            .columns = columns,
            .margin = animation.margin,
            .spacing = animation.spacing,
        };
        const sheet = Sheet{ .image = img, .grid = grid };
        return init(sheet, animation.frames).withLoop(animation.loop);
    }

    pub fn withLoop(self: Animator, loop: bool) Animator {
        var result = self;
        result.loop = loop;
        return result;
    }

    pub fn withPaused(self: Animator, paused: bool) Animator {
        var result = self;
        if (paused) result.pause() else result.unpause();
        return result;
    }

    pub fn withFinished(self: Animator) Animator {
        var result = self;
        result.stop();
        return result;
    }

    /// 获取当前帧图片，播放结束后仍显示最后一帧。
    pub fn image(self: *const Animator) Image {
        return self.sheet.get(self.frameIndex());
    }

    /// 将当前帧向下偏移 row 行后取图。
    pub fn imageRow(self: *const Animator, row: u32) Image {
        const first = row * self.sheet.grid.columns;
        return self.sheet.get(first + self.frameIndex());
    }

    /// 按从零开始的播放序号取图，不改变播放进度。
    pub fn imageAt(self: *const Animator, index: usize) Image {
        return self.sheet.get(self.frames[index].index);
    }

    /// 返回当前帧的编号，播放结束后仍返回最后一帧的编号。
    pub fn frameIndex(self: *const Animator) u32 {
        const frames = self.frames;
        return frames[@min(frames.len - 1, self.index)].index;
    }

    pub fn play(self: *Animator, animation: Animation) void {
        self.* = from(animation);
    }

    /// 暂停时间推进和事件消费，保留尚未取出的帧事件。
    pub fn pause(self: *Animator) void {
        if (!self.isFinished()) self.state.paused = true;
    }

    pub fn unpause(self: *Animator) void {
        self.state.paused = false;
    }

    pub fn isPaused(self: *const Animator) bool {
        return self.state.paused;
    }

    pub fn isRunning(self: *const Animator) bool {
        return !self.isPaused() and !self.isFinished();
    }

    /// 推进到当前时间对应的帧，丢弃途中事件；有事件推进时返回 true。
    pub fn update(self: *Animator, delta: f32) bool {
        if (!self.advance(delta)) return false;
        while (self.nextEvent() != null) {}
        return true;
    }

    /// 扣除经过的时间，返回是否有事件待 nextEvent 取出。
    pub fn advance(self: *Animator, delta: f32) bool {
        std.debug.assert(delta >= 0);
        if (!self.isRunning()) return false;
        self.remaining -= delta;
        return self.remaining <= 0;
    }

    /// 推进播放状态并返回下一事件，进入帧时累加时长，保留跨帧的时间差。
    pub fn nextEvent(self: *Animator) ?Event {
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

    pub fn stop(self: *Animator) void {
        self.state.paused = false;
        self.index = @intCast(self.frames.len);
    }

    pub fn isFinished(self: *const Animator) bool {
        return self.index == self.frames.len;
    }

    pub fn reset(self: *Animator) void {
        self.index, self.remaining, self.state = .{ 0, 0, .{} };
    }
};
