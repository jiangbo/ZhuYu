//! 创建图形资源，管理 GPU 生命周期、顶点暂存和纹理上传。
const std = @import("std");
const options = @import("options");
const sk = @import("sokol");
const shader = @import("shader");

const math = @import("internal/math.zig");
const core = @import("internal/core.zig");
const assets = @import("assets.zig");
const fetch = @import("internal/fetch.zig");

const oom = core.oom;
const HashMap = std.AutoHashMapUnmanaged;

const ViewInfo = struct {
    pipeline: ?Pipeline = null,
    firstWritable: ?u8 = null,
};

// 统一持有缓冲句柄，提前销毁时移除，退出时释放剩余缓冲。
var buffers: HashMap(sk.gfx.Buffer, void) = .empty;
var views: HashMap(View, ViewInfo) = .empty;
var textureBytes: usize = 0; // 纹理存储估算。
var pipelines: std.ArrayListUnmanaged(sk.gfx.Pipeline) = .empty;
var shaders: std.ArrayListUnmanaged(sk.gfx.Shader) = .empty;

var gpa: std.mem.Allocator = undefined;
pub var frameTextCount: usize = 0;

pub fn init(allocator: std.mem.Allocator) void {
    std.debug.assert(sampler.nearest.id == 0);
    gpa = allocator;
    sampler.init();
    atlas.createStatic();
}

pub fn deinit() void {
    atlas.remainingPages.deinit(gpa);
    vertex.list.deinit(gpa);
    upload.copies.deinit(gpa);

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

    sk.gfx.destroySampler(sampler.nearest);
    sk.gfx.destroySampler(sampler.linear);
}

// 开始本帧绘制，重置统计并清空顶点，保留暂存区容量。
pub fn beginDraw() void {
    frameTextCount = 0;
    vertex.list.clearRetainingCapacity();
}

// 本帧提交的字形数和顶点数。
pub const FrameStats = struct {
    text: usize = 0, // 本帧提交的字形数。
    vertex: usize = 0, // 本帧已记录的顶点数量。
};

pub fn frameStats() FrameStats {
    return .{ .text = frameTextCount, .vertex = vertex.count() };
}

pub const Image = assets.Image;
pub const Atlas = assets.Atlas;
pub const Frames = assets.Frames;
pub const Sheet = assets.Sheet;
pub const Animation = assets.Animation;
pub const Animator = assets.Animator;
pub const SheetAnimator = assets.SheetAnimator;
pub const FrameAnimator = assets.FrameAnimator;
pub const Filter = assets.Filter;
pub const Flip = assets.Flip;
pub const Clipped = assets.Clipped;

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

var quadShader: sk.gfx.Shader = .{};

// 使用默认 quad 着色器和指定混合模式创建流水线。
// 纹理只采样视图的第 0 级 mip。
pub fn createQuadPipeline(blend: Blend) Pipeline {
    if (quadShader.id == 0) {
        const desc = shader.quadShaderDesc(sk.gfx.queryBackend());
        quadShader = sk.gfx.makeShader(desc);
        addShader(quadShader);
    }
    return createShaderPipeline(quadShader, blend.state());
}

// 使用引擎顶点布局和指定混合状态创建流水线，资源由图形模块统一释放。
pub fn createPipeline(desc: ShaderDesc, blend: BlendState) Pipeline {
    const shaderHandle = sk.gfx.makeShader(desc);
    addShader(shaderHandle);
    return createShaderPipeline(shaderHandle, blend);
}

fn createShaderPipeline(shaderHandle: sk.gfx.Shader, blend: BlendState) Pipeline {
    var vertexLayout = sk.gfx.VertexLayoutState{};

    vertexLayout.attrs[0].format = .FLOAT2;
    vertexLayout.attrs[1].format = .UBYTE4;
    vertexLayout.attrs[2].format = .UINT;
    vertexLayout.attrs[3].format = .FLOAT2;
    vertexLayout.attrs[4].format = .FLOAT2;
    vertexLayout.attrs[5].format = .UINT4;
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
    addPipeline(pipeline);
    return pipeline;
}

const Vector2 = math.Vector2;

/// 按渲染目标的实际视口像素对齐单个图片或字形。
pub const Snap = enum(u2) {
    none = 0,
    /// 四角分别取整，可能改变尺寸或形状。
    vertex = 1,
    /// 对齐裁边后的局部左上角，四角共用偏移，保持尺寸和形状。
    position = 2,
};

/// 图片、四边形和 SDF 形状共用的实例布局。以下字段说明适用于 SDF。
/// position 和 size 是批次坐标中的形状中心和尺寸，不含抗锯齿外扩。
/// 矩形和直角三角形的 uvRect 存储半宽、半高、圆角半径或直角编号、内描边宽度。
/// 扇形和圆弧的 uvRect 存储外半径、半扫角、内半径或半线宽、内描边宽度。
/// 此时 radian 为扫角的中线方向。
/// layer 为 0 时不裁剪。为 1 时，pivot 和 skew 分别是裁剪矩形的最小和最大坐标，
/// 均以原始形状中心为原点，使用缩放前的局部单位。
/// color 和 colorAdd 分别是填充色和边框色。flags 和 colorScale 不参与绘制。
pub const Vertex = extern struct {
    /// 数值与 quad.glsl 中的实例模式一致。
    pub const Mode = enum(u8) {
        image = 0,
        box = 1, // 矩形、圆角矩形和圆形。
        sector = 2,
        arc = 3,
        rightTriangle = 4,
        quad = 5,
    };

    // bit 0 为采样方式，bit 1–2 为像素对齐，bit 3 为加法绘制。
    pub const Flags = packed struct(u8) {
        filter: Filter = .nearest,
        snap: Snap = .none,
        additive: bool = false,
        reserved: u4 = 0,
    };

    position: Vector2 = .zero, // 世界坐标中的固定变换中心。
    colorScale: u8 = scaleUnit,
    layer: u8 = 0, // 纹理数组层号，与标记共用一个 UBYTE4 属性。
    flags: Flags = .{},
    mode: Mode = .image,
    radian: f32 = 0, // GPU 按 UINT 读取；四边形存储 UV 端点的小数部分，其余模式为弧度。
    size: Vector2, // 缩放后的绘制尺寸。
    pivot: Vector2 = .zero, // 固定中心在图片中的归一化位置。
    uvRect: math.Vector4, // 四边形存储 UV 整数部分和下方两角颜色。其余模式按浮点读取。
    color: Color = .white, // 乘色，按通道乘纹理。
    // 加色规则见 batch.Option；自己的 Alpha 控制强度，不受 color.a 控制。
    colorAdd: Color = .all(0),
    skew: Vector2 = .zero, // 斜切弧度，x 改变 Y 轴，y 改变 X 轴方向。

    // 与 quad.glsl 的 RGB 倍率解码一致，每步 0.02。
    pub const scaleUnit = 50;

    fn quadCoord(pixel: f32) u32 {
        std.debug.assert(pixel >= 0 and pixel < 65536);
        return @intFromFloat(@round(pixel * 256));
    }

    /// 透明裁边后无有效像素时返回 null。
    pub fn fromQuad(image: Image, quad: Quad, colors: Quad.Colors) ?Vertex {
        const size = image.pixelSize();
        if (size.x == 0 or size.y == 0) return null;

        // 量化端点，避免相邻分段独立舍入长度后错开。每轴低 16 位是起点整数。
        const end = image.offset.add(size);
        const x0 = quadCoord(image.offset.x);
        const y0 = quadCoord(image.offset.y);
        const x1 = quadCoord(end.x);
        const y1 = quadCoord(end.y);
        var result = Vertex{
            .layer = image.layer,
            .flags = .{ .filter = image.filter },
            .mode = .quad,
            .position = quad.topLeft,
            .size = quad.topRight,
            .pivot = quad.bottomLeft,
            .skew = quad.bottomRight,
            .uvRect = .{
                .x = @bitCast((x0 >> 8) | ((x1 >> 8) << 16)),
                .y = @bitCast((y0 >> 8) | ((y1 >> 8) << 16)),
            },
            .radian = @bitCast([4]u8{
                @truncate(x0), @truncate(y0), @truncate(x1), @truncate(y1),
            }),
        };
        result.setQuadColors(colors);
        return result;
    }

    fn setQuadColors(self: *Vertex, colors: Quad.Colors) void {
        self.color = colors.topLeft;
        self.colorAdd = colors.topRight;
        self.uvRect.z = @bitCast(std.mem.toBytes(colors.bottomLeft));
        self.uvRect.w = @bitCast(std.mem.toBytes(colors.bottomRight));
    }

    /// 按图片原始尺寸绘制，position 为裁切前的左上角。
    pub fn fromImage(position: Vector2, image: Image) Vertex {
        var result = Vertex{
            .position = position,
            .layer = image.layer,
            .flags = .{ .filter = image.filter },
            .size = image.size,
            .uvRect = image.uvRect(),
        };
        result.applyTrim(image);
        return result;
    }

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

/// 从图集或其子图获取首个完整可写页。图集必须已创建并预留可写页。
pub fn writableImage(image: Image) Image {
    const view = image.view;
    const layer = firstWritable(view).?;
    return .{
        .view = view,
        .layer = layer,
        .size = queryViewSize(view),
        .filter = image.filter,
    };
}

pub const Quad = struct {
    topLeft: Vector2,
    topRight: Vector2,
    bottomLeft: Vector2,
    bottomRight: Vector2,

    pub const Colors = struct {
        topLeft: Color = .white,
        topRight: Color = .white,
        bottomLeft: Color = .white,
        bottomRight: Color = .white,

        pub fn all(color: Color) Colors {
            return .{
                .topLeft = color,
                .topRight = color,
                .bottomLeft = color,
                .bottomRight = color,
            };
        }
    };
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

pub const RenderTarget = struct {
    pass: sk.gfx.Pass = .{},
    image: Image = .empty,

    // 释放两个视图及底层纹理，共享采样器由图形模块管理。
    pub fn deinit(self: RenderTarget) void {
        std.debug.assert(self.image.isValid());
        const texture = sk.gfx.queryViewImage(self.image.view);
        sk.gfx.destroyView(self.pass.attachments.colors[0]);
        destroyView(self.image.view);
        destroyImage(texture);
    }
};

pub fn createRenderTarget(size: Vector2, filter: Filter) RenderTarget {
    const colorImage = makeImage(.{
        .usage = .{ .color_attachment = true, .copy_src = true },
        .width = @intFromFloat(size.x),
        .height = @intFromFloat(size.y),
        .sample_count = 1,
        .type = .ARRAY,
    });

    var pass = sk.gfx.Pass{};
    pass.attachments.colors[0] = sk.gfx.makeView(.{
        .color_attachment = .{ .image = colorImage },
    });

    const view = makeView(colorImage, null);
    return .{
        .pass = pass,
        .image = .{ .view = view, .size = size, .filter = filter },
    };
}

// RGBA 通道使用 0～255，计算时转为浮点，保存时舍入。
pub const Color = extern struct {
    r: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,
    a: u8 = 255,

    /// 浮点运算使用的 RGBA，RGB 乘色可以超过 1，Alpha 范围为 0～1。
    pub const Float = struct {
        r: f32 = 0,
        g: f32 = 0,
        b: f32 = 0,
        a: f32 = 1,

        pub const white = Float.rgb(1, 1, 1);

        pub fn rgb(r: f32, g: f32, b: f32) Float {
            return .{ .r = r, .g = g, .b = b };
        }

        pub fn rgba(r: f32, g: f32, b: f32, a: f32) Float {
            return .{ .r = r, .g = g, .b = b, .a = a };
        }

        pub fn mul(self: Float, other: Float) Float {
            return .{
                .r = self.r * other.r,
                .g = self.g * other.g,
                .b = self.b * other.b,
                .a = self.a * other.a,
            };
        }

        pub fn scaleAlpha(self: Float, scale: f32) Float {
            const factor = std.math.clamp(scale, 0, 1);
            return .rgba(self.r, self.g, self.b, self.a * factor);
        }
    };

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

    // 将 RGBA 通道归一化为 0～1。
    pub fn toFloat(self: Color) Float {
        return .{
            .r = @as(f32, self.r) / 255,
            .g = @as(f32, self.g) / 255,
            .b = @as(f32, self.b) / 255,
            .a = @as(f32, self.a) / 255,
        };
    }

    /// 将 RGBA 归一化为 0～1，再将 RGB 乘以 Alpha，保留归一化后的 Alpha。
    pub fn toPremultipliedFloat(self: Color) Float {
        var color = self.toFloat();
        color.r *= color.a;
        color.g *= color.a;
        color.b *= color.a;
        return color;
    }

    // 将浮点 RGBA 限制到 0～1，再舍入到最近的字节值。
    pub fn fromFloat(color: Float) Color {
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
};

pub const vertex = struct {
    var list: std.ArrayList(Vertex) = .empty;
    var buffer: sk.gfx.Buffer = .{};

    pub fn count() usize {
        return list.items.len;
    }

    pub fn append(item: Vertex) void {
        list.append(gpa, item) catch oom();
    }

    pub fn appendSlice(items: []const Vertex) void {
        list.appendSlice(gpa, items) catch oom();
    }

    // 从 start 起复制 out.len 个顶点。
    pub fn copy(start: usize, out: []Vertex) void {
        @memcpy(out, list.items[start..][0..out.len]);
    }

    pub fn duplicateFrom(start: usize) void {
        const end = list.items.len;
        const target = list.addManyAsSlice(gpa, end - start) catch oom();
        copy(start, target);
    }

    /// 从 start 到末尾仅包含当前段的字形，阴影在旋转后生成。
    pub fn rotateGlyphs(start: usize, origin: Vector2, radian: f32) void {
        const cos = @cos(radian);
        const sin = @sin(radian);
        for (list.items[start..]) |*item| {
            std.debug.assert(item.mode == .image);
            const delta = item.position.sub(origin);
            item.position = origin.add(.xy(
                delta.x * cos - delta.y * sin,
                delta.x * sin + delta.y * cos,
            ));
            item.radian += radian;
        }
    }

    pub const ModifyOption = struct {
        scale: f32 = 1, // 以批次坐标原点为中心等比缩放。
        offset: Vector2 = .zero, // 缩放后平移。
        color: ?Color = null, // 替换乘色，四边形同时替换四角 RGBA。
    };

    pub fn modify(start: usize, end: usize, option: ModifyOption) void {
        const move = !option.offset.equal(.zero);
        const resize = option.scale != 1;
        if (!resize and !move and option.color == null) return;
        for (list.items[start..end]) |*item| {
            if (item.mode == .quad) {
                const points = [_]*Vector2{
                    &item.position, &item.size, &item.pivot, &item.skew,
                };
                for (points) |point| {
                    if (resize) point.* = point.scale(option.scale);
                    if (move) point.* = point.add(option.offset);
                }
                if (option.color) |value| {
                    item.setQuadColors(.all(value));
                    item.colorScale = Vertex.scaleUnit;
                }
                continue;
            }
            if (resize) {
                item.position = item.position.scale(option.scale);
                item.size = item.size.scale(option.scale);
            }
            if (move) item.position = item.position.add(option.offset);
            if (option.color) |value| {
                item.color = value;
                item.colorScale = Vertex.scaleUnit;
            }
        }
    }

    // 在渲染通道开始前上传顶点，返回可能扩容后的缓冲句柄。
    pub fn upload() sk.gfx.Buffer {
        if (list.items.len == 0) return buffer;
        const data = sk.gfx.asRange(list.items);
        if (sk.gfx.queryBufferSize(buffer) < data.size) {
            destroyBuffer(buffer);
            buffer = makeBuffer(.{
                .size = list.capacity * @sizeOf(Vertex),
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

// 解码页和字形都是一次性 RGBA8 数据，上传前按目标纹理格式原地转换。
fn prepareUpload(texture: sk.gfx.Image, pixels: []u8) void {
    if (sk.gfx.queryImagePixelformat(texture) != .BGRA8) return;
    for (std.mem.bytesAsSlice([4]u8, pixels)) |*pixel| {
        std.mem.swap(u8, &pixel[0], &pixel[2]);
    }
}

pub const upload = struct {
    var buffer: sk.gfx.Buffer = .{};
    var offset: usize = 0;
    // 待提交的图像复制记录，源缓冲和目标图像必须保持有效直到提交。
    var copies: std.ArrayList(sk.gfx.CopyBufferToImageDesc) = .empty;

    // 消耗紧密排列的 RGBA8 像素，允许原地交换通道，渲染前统一复制到纹理。
    pub fn image(
        dst: sk.gfx.ImageLocation,
        extent: sk.gfx.ImageExtent,
        pixels: []u8,
    ) void {
        std.debug.assert(extent.num_slices == 1);
        const len: usize = @intCast(extent.width * extent.height * 4);
        std.debug.assert(pixels.len == len);
        const cap = sk.gfx.queryBufferSize(buffer);
        if (offset + len > cap) {
            // 先消费旧缓冲的复制记录，不搬迁已上传的像素。
            flush();
            destroyBuffer(buffer);
            buffer = makeBuffer(.{
                .size = @max(@max(cap * 2, len), 64 * 1024),
                .usage = .{
                    .staging_buffer = true,
                    .write_transient = true,
                    .copy_src = true,
                },
                .label = "image upload",
            });
        }
        prepareUpload(dst.image, pixels);
        sk.gfx.writeBufferTransient(.{
            .src = .{ .data = sk.gfx.asRange(pixels) },
            .dst = .{ .buffer = buffer, .offset = offset },
        });
        copies.append(gpa, .{
            .src = .{
                .buffer = buffer,
                .offset = offset,
                .bytes_per_row = extent.width * 4,
                .bytes_per_slice = @intCast(len),
            },
            .dst = dst,
            .size = extent,
        }) catch oom();
        offset += len;
    }

    // 执行排队的纹理复制，完成后源缓冲可交给 Sokol 销毁。
    pub fn flush() void {
        for (copies.items) |value| sk.gfx.copyBufferToImage(value);
        copies.clearRetainingCapacity();
        offset = 0;
    }
};

pub const TextureStats = struct {
    count: u32, // Sokol 当前存活的图像数量。
    bytes: usize, // 引擎管理的纹理存储估算值。
};

pub fn textureStats() TextureStats {
    const imageAlive = sk.gfx.queryStats().total.images.alive;
    return .{ .count = imageAlive, .bytes = textureBytes };
}

pub fn drawCalls() u32 {
    return sk.gfx.queryStats().prev_frame.num_draw;
}

fn makeImage(desc: sk.gfx.ImageDesc) sk.gfx.Image {
    std.debug.assert(desc.num_mipmaps <= 1);
    const texture = sk.gfx.makeImage(desc);
    textureBytes += textureSize(texture);
    return texture;
}

fn destroyImage(texture: sk.gfx.Image) void {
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

// 创建由图形模块管理的缓冲。
fn makeBuffer(desc: sk.gfx.BufferDesc) sk.gfx.Buffer {
    const buffer = sk.gfx.makeBuffer(desc);
    buffers.put(gpa, buffer, {}) catch oom();
    return buffer;
}

// 提前释放已登记的缓冲，避免退出时重复销毁。
fn destroyBuffer(buffer: sk.gfx.Buffer) void {
    if (buffer.id == 0) return;
    const removed = buffers.remove(buffer);
    std.debug.assert(removed);
    sk.gfx.destroyBuffer(buffer);
}

// 登记由引擎统一销毁的流水线。
fn addPipeline(value: sk.gfx.Pipeline) void {
    pipelines.append(gpa, value) catch oom();
}

// 登记由引擎统一销毁的着色器。
fn addShader(value: sk.gfx.Shader) void {
    shaders.append(gpa, value) catch oom();
}

// 异步加载的图片先登记视图，解码完成后再绑定纹理。
fn allocView() View {
    const view = sk.gfx.allocView();
    views.putNoClobber(gpa, view, .{}) catch oom();
    return view;
}

fn makeView(texture: sk.gfx.Image, writable: ?u8) View {
    const view = sk.gfx.makeView(.{ .texture = .{ .image = texture } });
    views.putNoClobber(gpa, view, .{ .firstWritable = writable }) catch oom();
    return view;
}

fn firstWritable(view: View) ?u8 {
    return views.get(view).?.firstWritable;
}

pub fn setViewPipeline(view: View, pipeline: ?Pipeline) void {
    views.getPtr(view).?.pipeline = pipeline;
}

pub fn getViewPipeline(source: View) ?Pipeline {
    const info = views.get(source) orelse return null;
    return info.pipeline;
}

// 提前释放采样视图，同时移除记录，退出时不再重复销毁。
fn destroyView(source: View) void {
    _ = views.remove(source);
    sk.gfx.destroyView(source);
}

pub const Pixels = @import("internal/image.zig").Image;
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

pub const ImageOption = struct { filter: Filter = .nearest };

// 异步加载期间图集可能覆盖同名缓存，回调直接使用请求时的视图和尺寸。
const ImageRequest = packed struct(u64) { viewId: u32, width: u16, height: u16 };

pub fn loadImage(path: []const u8, size: Vector2, option: ImageOption) Image {
    const entry = assets.getOrPutImage(fetch.id(path));
    if (entry.found_existing) {
        std.debug.assert(entry.value_ptr.filter == option.filter);
        return entry.value_ptr.*;
    }

    const view = allocView();
    const request = ImageRequest{
        .viewId = view.id,
        .width = @intFromFloat(size.x),
        .height = @intFromFloat(size.y),
    };
    std.debug.assert(size.equal(.xy(request.width, request.height)));
    const image = Image{ .view = view, .size = size, .filter = option.filter };
    entry.value_ptr.* = image;
    loadPixels(path, @bitCast(request), loadImageHandler);
    return image;
}

fn loadImageHandler(index: u64, decoded: Pixels) void {
    const request: ImageRequest = @bitCast(index);
    std.debug.assert(decoded.width == request.width);
    std.debug.assert(decoded.height == request.height);

    const texture = makeImage(.{
        .width = decoded.width,
        .height = decoded.height,
        .type = .ARRAY,
        .data = sk.gfx.asRange(decoded.data),
    });
    const view = View{ .id = request.viewId };
    sk.gfx.initView(view, .{ .texture = .{ .image = texture } });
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

    const texture = makeImage(.{
        .width = diameter,
        .height = diameter,
        .type = .ARRAY,
        .pixel_format = .RGBA8,
        .data = sk.gfx.asRange(pixels),
    });
    const view = makeView(texture, null);
    return .{ .view = view, .size = .all(diameter), .filter = .linear };
}

pub const atlas = struct {
    fn createStatic() void {
        if (!assets.atlas.hasAtlas) return;
        const image = create(assets.atlas.sourceAtlas);
        std.debug.assert(image.view.id == assets.atlas.staticView.id);
    }

    // 应用初始化时可以注册静态图集所需的资源包。
    pub fn loadStatic() void {
        if (assets.atlas.hasAtlas) loadPages(assets.atlas.sourceAtlas);
    }

    // 记录每个图集剩余待加载的图片页数。
    var remainingPages: HashMap(fetch.Id, i32) = .empty;

    // 打包为文件加载回调的 64 位标识。
    const PageIndex = packed struct(u64) { atlasId: fetch.Id, layer: i32 };

    /// 加载图集并返回第 0 层。预留可写页时可调用 writableImage(image)。
    pub fn load(source: Atlas) Image {
        std.debug.assert(source.imagePaths.len > 0);
        const atlasId = fetch.id(source.imagePaths[0]);
        if (remainingPages.contains(atlasId)) {
            const image = assets.getImageById(atlasId).?;
            std.debug.assert(image.filter == source.filter);
            const texture = sk.gfx.queryViewImage(image.view);
            const layers = source.imagePaths.len + source.pages;
            std.debug.assert(sk.gfx.queryImageNumSlices(texture) == layers);
            const start = firstWritable(image.view);
            std.debug.assert((start orelse layers) == source.imagePaths.len);
            return image;
        }

        const image = create(source);
        loadPages(source);
        return image;
    }

    fn create(source: Atlas) Image {
        const pageCount = source.imagePaths.len;
        const layers = pageCount + source.pages;
        std.debug.assert(pageCount > 0 and layers <= 256);

        // 与普通 8 位离屏目标保持相同的通道顺序。
        const format = sk.gfx.queryDesc().environment.defaults.color_format;
        std.debug.assert(format == .RGBA8 or format == .BGRA8);
        const texture = makeImage(.{
            .usage = .{
                .write_unsealed = true,
                .copy_dst = source.reserved or source.pages > 0,
            },
            .pixel_format = format,
            .width = @intFromFloat(source.size.x),
            .height = @intFromFloat(source.size.y),
            .type = .ARRAY,
            .num_slices = @intCast(layers),
        });
        const writable: ?u8 = if (source.pages > 0) @intCast(pageCount) else null;
        const atlasView = makeView(texture, writable);
        const atlasId = fetch.id(source.imagePaths[0]);
        remainingPages.putNoClobber(gpa, atlasId, @intCast(pageCount)) catch oom();
        return assets.atlas.register(source, atlasView);
    }

    fn loadPages(source: Atlas) void {
        const atlasId = fetch.id(source.imagePaths[0]);
        for (source.imagePaths, 0..) |path, i| {
            const index: u64 = @bitCast(PageIndex{
                .atlasId = atlasId,
                .layer = @intCast(i),
            });
            loadPixels(path, index, handler);
        }
    }

    fn handler(index: u64, decoded: Pixels) void {
        const pageIndex: PageIndex = @bitCast(index);
        const atlasView = assets.getImageById(pageIndex.atlasId).?.view;
        const atlasImage = sk.gfx.queryViewImage(atlasView);
        const width = sk.gfx.queryImageWidth(atlasImage);
        const height = sk.gfx.queryImageHeight(atlasImage);
        std.debug.assert(decoded.width == width);
        std.debug.assert(decoded.height == height);

        prepareUpload(atlasImage, decoded.data);
        sk.gfx.writeImageUnsealed(.{
            .src = .{ .data = sk.gfx.asRange(decoded.data) },
            .dst = .{ .image = atlasImage, .slice = pageIndex.layer },
            // 零值表示从当前图层写到最后一层，这里只写本次加载的图层。
            .size = .{ .num_slices = 1 },
        });

        const count = remainingPages.getPtr(pageIndex.atlasId).?;
        count.* -= 1;
        if (count.* == 0) {
            sk.gfx.sealImage(atlasImage);
        }
    }
};
