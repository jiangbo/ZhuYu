const std = @import("std");
const sk = @import("sokol");
const shader = @import("shader");
const options = @import("options");

const math = @import("internal/math.zig");
const camera = @import("camera.zig");
const graphics = @import("graphics.zig");

const Camera = camera.Camera;
const Image = graphics.Image;
const Color = graphics.Color;
const Rect = math.Rect;
const Vector2 = math.Vector2;
const Vertex = graphics.Vertex;

pub const RenderPass = struct {
    target: ?*const graphics.RenderTarget = null,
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

pub const Option = struct {
    size: ?Vector2 = null, // 大小
    scale: Vector2 = .one, // 围绕 pivot 缩放。
    anchor: Vector2 = .zero, // 变换前的定位锚点，归一化坐标。
    pivot: Vector2 = .center, // 缩放、斜切和旋转共用的固定中心。
    radian: f32 = 0, // 旋转弧度
    skew: Vector2 = .zero, // 斜切弧度，x 改变 Y 轴，y 改变 X 轴方向。
    flip: graphics.Flip = .{}, // 沿 X/Y 轴翻转纹理。
    color: Color = .white, // 乘色；Alpha 控制图片本身的不透明度。
    // 额外增加颜色，让画面变亮；Alpha 控制强度，零表示不加色。
    // 加色不受 color.a 控制，也不增加对背景的遮挡。
    // 普通半透明：addColor 保持零，调整 color.a。
    // 纯加法发光：color.a 设为零，用 addColor 设置颜色和强度。
    // 图片和加色一起淡出时，需要同时降低 color.a 和 addColor.a。
    addColor: Color = .all(0),
    snap: ?bool = null, // null 使用 batch 的默认设置。
};

pub const Command = union(enum) {
    target: TargetCommand, // 渲染目标
    viewport: math.Rect, // 目标像素区域。
    scissor: math.Rect, // 目标像素裁剪，离屏翻转在提交时处理。
    uniform: UniformCommand,
    uniformRef: struct { slot: u3, data: sk.gfx.Range },
    draw: DrawCommand, // 绘制命令
    custom: CustomCommand, // 自定义绘制回调
};

pub const CustomFn = *const fn (?*anyopaque) void;
const CustomCommand = struct { ctx: ?*anyopaque, func: CustomFn };
const TargetCommand = struct { clearColor: ?Color, pass: RenderPass };

const UniformCommand = struct {
    const capacity = 48;
    slot: u3,
    size: u8,
    data: [capacity]u8 align(4) = undefined,
};

const DrawCommand = struct {
    start: u32 = 0, // 起始顶点索引
    end: ?u32 = null, // 结束顶点索引，null 表示未结束。
    view: graphics.View = .{}, // 纹理视图，无纹理时为空。
    pipeline: graphics.Pipeline, // 本批次使用的流水线。
    camera: Camera, // 本批次的实际渲染相机快照。
    filter: graphics.Filter, // 单采样器模式下使用的采样方式。
    uniformMask: u8, // 本批次使用的自定义参数槽位。
    size: Vector2, // 本批次绘制的逻辑尺寸。
};

pub const ViewState = struct {
    camera: Camera,
    size: Vector2, // 当前视口的逻辑尺寸。
    viewRect: math.Rect, // 当前绘制目标中的像素区域。
    scissor: ?math.Rect = null, // 视口逻辑坐标，null 表示整个视口。
};

var whiteImage: Image = .empty;
var circleImage: Image = .empty;
var defaultSnap = false;

// 命令借用调用方提供的固定缓冲区。
var commands: std.ArrayList(Command) = .empty;
// 初始化以来，完整帧的命令数峰值。
var commandPeak: usize = 0;

/// 命令缓冲区满时的逃生口，未设置则 panic。
/// 有意让调用方自行实现扩容，促使开发者先关注命令数量和合批情况。
/// 返回容量更大的列表，保留已有命令及顺序。新旧缓冲区均由调用方管理。
pub var onFull: ?*const fn ([]Command) std.ArrayList(Command) = null;
var currentPipeline: ?graphics.Pipeline = null;
var activeUniformMask: u8 = 0;
var viewState: ViewState = undefined;
var localCamera: ?Camera = null;
var localTransform: ?Transform = null;

var defaultPipeline: sk.gfx.Pipeline = .{}; // 默认图片流水线。
var flushed = false;
/// 最近一次开始窗口 pass 的 CPU 耗时，单位为计时器刻度。
/// 包含查询交换链、开启 pass、清屏、设置视口和裁剪的调用耗时。
pub var beginPassCost: u64 = 0;

pub const Stats = struct { used: usize, capacity: usize, peak: usize };

/// 返回当前命令用量、缓冲区容量和已完成帧的命令数峰值。
pub fn commandStats() Stats {
    return .{
        .used = commands.items.len,
        .capacity = commands.capacity,
        .peak = commandPeak,
    };
}

/// 设置图片绘制时是否默认将顶点对齐到目标像素。
pub fn setDefaultSnap(enabled: bool) void {
    defaultSnap = enabled;
}

/// 返回默认白色图片的副本，不转移资源所有权。
pub fn getWhiteImage() Image {
    return whiteImage;
}

/// 返回默认圆形图片的副本，不转移资源所有权。
pub fn getCircleImage() Image {
    return circleImage;
}

// 命令缓冲区由调用方持有，使用期间必须保持有效。
// image 用于圆形等基础图形；不绘制基础图形时可传 null。
pub fn init(cmds: []Command, image: ?Image) void {
    std.debug.assert(defaultPipeline.id == 0);
    commands = .initBuffer(cmds);
    commandPeak = 0;
    defaultPipeline = graphics.createQuadPipeline(.alpha);

    // 调用方提供圆形图片，其中心区域必须为白色。
    // 建议与其他素材放在同一图集，避免绘制基础图形时切换纹理、打断合批。
    circleImage = image orelse return;
    const rect = math.Rect.init(.zero, circleImage.size);
    whiteImage = circleImage.sub(rect.centerScale(0.25));
}

/// 开始记录本帧绘制。清屏规则见 beginTarget。
pub fn beginDraw(clearColor: ?Color, pass: RenderPass) void {
    // 必须先调用 batch.init 创建默认流水线。
    std.debug.assert(defaultPipeline.id != 0);
    std.debug.assert(!camera.drawing);
    std.debug.assert(localCamera == null);
    camera.drawing = true;
    graphics.beginDraw();
    commands.clearRetainingCapacity();
    flushed = false;
    viewState.camera = camera.main;
    beginTarget(clearColor, pass);
}

/// 记录新的渲染通道。null 保留离屏目标的已有内容。
/// 窗口和首次使用的离屏目标需传清屏颜色。
pub fn beginTarget(clearColor: ?Color, pass: RenderPass) void {
    std.debug.assert(clearColor != null or pass.target != null);
    endDrawCommand();
    currentPipeline = null;
    activeUniformMask = 0;
    appendCommand(.{ .target = .{ .clearColor = clearColor, .pass = pass } });
    setViewport(pass.queryViewport(), pass.querySize());
}

/// null 恢复纹理或默认流水线。切换流水线会清除所有自定义参数，切回时需重新设置。
pub fn usePipeline(pipeline: ?graphics.Pipeline) ?graphics.Pipeline {
    const previous = currentPipeline;
    if (std.meta.eql(previous, pipeline)) return previous;
    endDrawCommand();
    activeUniformMask = 0;
    currentPipeline = pipeline;
    return previous;
}

/// 复制显式流水线的参数块（最多 48 字节），槽位 0～7。
/// 设置槽位 0 会覆盖默认投影参数。
/// 绘制前必须设置着色器需要的所有参数块。
pub fn useUniform(slot: u3, params: anytype) void {
    std.debug.assert(currentPipeline != null);
    const size = @sizeOf(@TypeOf(params));
    const isPointer = @typeInfo(@TypeOf(params)) == .pointer;
    if (isPointer) @compileError("pass pointers and slices to useUniformRef");
    if (size > UniformCommand.capacity) @compileError("useUniformRef");
    var value = UniformCommand{ .slot = slot, .size = size };
    @memcpy(value.data[0..size], std.mem.asBytes(&params));
    endDrawCommand();
    appendCommand(.{ .uniform = value });
    activeUniformMask |= @as(u8, 1) << slot;
}

/// 槽位规则同 useUniform。借用的参数块指针或切片须保持有效且内容不变直到 flush 完成。
pub fn useUniformRef(slot: u3, params: anytype) void {
    std.debug.assert(currentPipeline != null);
    const data = sk.gfx.asRange(params);
    std.debug.assert(data.size != 0);
    endDrawCommand();
    appendCommand(.{ .uniformRef = .{ .slot = slot, .data = data } });
    activeUniformMask |= @as(u8, 1) << slot;
}

// use* 接口会切换 GPU 批次状态并打断合批；不切批的局部变换请用 batch.swapLocal。
// 切换后续批次的基准相机，同值时继续合批。调用前需清除局部相机。
pub fn useCamera(next: Camera) Camera {
    std.debug.assert(!flushed and localCamera == null);
    const previous = viewState.camera;
    if (std.meta.eql(previous, next)) return previous;
    endDrawCommand();
    viewState.camera = next;
    return previous;
}

/// 返回当前批次的相机、视口和裁剪，需在 beginDraw 后调用。
pub fn queryViewState() ViewState {
    return viewState;
}

/// 切换基准相机、视口和裁剪，并返回旧状态。
/// 调用前需清除局部相机。
pub fn useViewState(state: ViewState) ViewState {
    std.debug.assert(localCamera == null);
    const previous = useViewport(state.viewRect, state.size);
    viewState.camera = state.camera;
    if (state.scissor != null) _ = useScissor(state.scissor);
    return previous;
}

fn isBaseCamera(cam: ?Camera) bool {
    const value = cam orelse return true;
    return value.isWindow();
}

/// 替换局部绘制相机，不切批；null 表示关闭，返回旧值供恢复。
/// 前后至少一个为 null 或窗口相机，禁止两个非基准相机直接切换。
pub fn swapLocal(next: ?Camera) ?Camera {
    const previous = localCamera;
    std.debug.assert(isBaseCamera(previous) or isBaseCamera(next));
    localCamera = next;
    localTransform = if (next) |source| computeTransform(source) else null;
    return previous;
}

fn computeTransform(source: Camera) Transform {
    const target = alignCamera(viewState.camera);
    const active = alignCamera(source);
    return .{
        .scale = active.scale.div(target.scale),
        .source = active.position,
        .target = target.position,
    };
}

fn alignCamera(active: Camera) Camera {
    if (!active.snap) return active;
    const area = viewState.viewRect.size;
    const pixels = Vector2.xy(@trunc(area.x), @trunc(area.y));
    if (pixels.x <= 0 or pixels.y <= 0) return active;
    const scale = active.scale.mul(pixels.div(viewState.size));
    var aligned = active;
    aligned.position = active.position.mul(scale).round().div(scale);
    return aligned;
}

// 当前绘制坐标系中每个单位对应的目标像素数。
pub fn queryPixelScale() Vector2 {
    return pixelScale(localCamera orelse viewState.camera);
}

/// 指定相机在当前视口内的逻辑单位到目标像素的比例。
pub fn pixelScale(active: Camera) Vector2 {
    const scale = viewState.viewRect.size.div(viewState.size);
    return scale.mul(active.scale);
}

/// 抵消当前视口缩放，返回按平台界面单位绘制的相机。
pub fn viewDpi() Camera {
    const dpiScale = Vector2.all(sk.app.dpiScale());
    return .{ .scale = dpiScale.div(pixelScale(.window)) };
}

/// 设置视口并重置裁剪。返回的旧状态可用 useViewState 恢复。
pub fn useViewport(rect: math.Rect, size: Vector2) ViewState {
    endDrawCommand();
    const previous = viewState;
    setViewport(rect, size);
    appendCommand(.{ .viewport = rect });
    return previous;
}

fn setViewport(rect: Rect, size: Vector2) void {
    viewState.viewRect = rect;
    viewState.size = size;
    viewState.scissor = null;
    if (localCamera) |source| localTransform = computeTransform(source);
}

// 裁剪使用当前视口的逻辑坐标，不受相机影响；null 恢复完整视口。
// 同值时继续合批。
pub fn useScissor(rect: ?math.Rect) ?math.Rect {
    std.debug.assert(!flushed);
    const previous = viewState.scissor;
    if (std.meta.eql(previous, rect)) return previous;
    endDrawCommand();
    viewState.scissor = rect;
    var clip = viewState.viewRect;
    if (rect) |area| {
        const scale = clip.size.div(viewState.size);
        clip.min = clip.min.add(area.min.mul(scale));
        clip.size = area.size.mul(scale);
    }
    appendCommand(.{ .scissor = clip });
    return previous;
}

// 在命令队列当前位置插入自定义 GPU 操作，ctx 必须保持有效直到 endDraw() 完成。
pub fn addCustomCommand(ctx: ?*anyopaque, func: CustomFn) void {
    endDrawCommand();
    appendCommand(.{ .custom = .{ .ctx = ctx, .func = func } });
}

// 存在未结束的绘制命令时结束它，下一次绘制会创建新命令。
fn endDrawCommand() void {
    if (currentDraw()) |draw| draw.end = vertexCount();
}

fn currentDraw() ?*DrawCommand {
    std.debug.assert(!flushed);
    if (commands.items.len == 0) return null;
    switch (commands.items[commands.items.len - 1]) {
        .draw => |*draw| return if (draw.end == null) draw else null,
        else => return null,
    }
}

fn appendCommand(cmd: Command) void {
    commands.appendBounded(cmd) catch {
        const len = commands.items.len;
        const grow = onFull orelse
            std.debug.panic("commands full (capacity {d})", .{len});
        commands = grow(commands.items);
        if (commands.items.len != len or commands.capacity <= len) {
            const msg = "onFull must keep {d} commands and increase capacity";
            std.debug.panic(msg, .{len});
        }
        commands.appendAssumeCapacity(cmd);
    };
}

fn ensureDraw(image: Image) *DrawCommand {
    std.debug.assert(image.view.id != 0 or currentPipeline != null);
    if (currentDraw()) |draw| {
        if (same(draw.view, draw.filter, image)) return draw;
        draw.end = vertexCount();
    }
    const pip = currentPipeline orelse
        graphics.getViewPipeline(image.view) orelse defaultPipeline;
    appendCommand(.{ .draw = .{
        .start = vertexCount(),
        .view = image.view,
        .pipeline = pip,
        .uniformMask = activeUniformMask,
        .camera = alignCamera(viewState.camera),
        .filter = image.filter,
        .size = viewState.size,
    } });
    return currentDraw().?;
}

fn same(view: graphics.View, filter: graphics.Filter, image: Image) bool {
    return view.id == image.view.id and
        (options.samplers or filter == image.filter);
}

const Transform = struct {
    scale: Vector2,
    source: Vector2,
    target: Vector2,
};

/// 将当前绘制命令中从 start 到末尾的顶点复制到末尾，返回副本起点。
pub fn duplicateVertices(start: u32) u32 {
    std.debug.assert(!flushed);
    const end = vertexCount();
    std.debug.assert(start <= end);
    if (start == end) return end;
    std.debug.assert(start >= currentDraw().?.start);
    graphics.vertex.duplicateFrom(start);
    return end;
}

pub const ModifyOption = graphics.vertex.ModifyOption;

/// 修改 [start, end) 内的顶点，end 为 null 时使用当前末尾。
/// 偏移使用当前绘制坐标，需在切换目标、视口、相机或局部相机前平移。
pub fn modifyVertices(start: u32, end: ?u32, option: ModifyOption) void {
    std.debug.assert(!flushed);
    const count = vertexCount();
    const limit = end orelse count;
    std.debug.assert(start <= limit and limit <= count);
    var opt = option;
    if (localTransform) |*t| opt.offset = opt.offset.mul(t.scale);
    graphics.vertex.modify(start, limit, opt);
}

pub fn vertexCount() u32 {
    return @intCast(graphics.vertex.count());
}

/// 复制当前命令中从 start 起的顶点，返回重放所需的视图和采样方式。
/// start 取自本帧的 vertexCount，out 长度为 vertexCount() - start。
pub fn captureVertices(start: u32, out: []Vertex) Image {
    const end = vertexCount();
    std.debug.assert(end > start and out.len == end - start);

    const draw = currentDraw().?;
    std.debug.assert(start >= draw.start);
    graphics.vertex.copy(start, out);
    return .{ .view = draw.view, .filter = draw.filter };
}

/// 在批次坐标中以原点为中心等比缩放，再平移并提交顶点。
/// 通过 usePipeline 选择无纹理流水线后，可传入 Image.empty。
/// 使用 batch 的顶点布局，默认投影参数可通过 useUniform 或 useUniformRef 覆盖。
pub fn drawVertices(image: Image, items: []const Vertex, opt: ModifyOption) void {
    _ = ensureDraw(image);
    const start = graphics.vertex.count();
    graphics.vertex.appendSlice(items);
    graphics.vertex.modify(start, start + items.len, opt);
}

pub const LineOption = struct { color: Color = .white, width: f32 = 1 };

/// 绘制水平线或垂直线，两个端点的 x 或 y 坐标必须相同。
/// 线宽为奇数时，水平线向下多占一个单位，垂直线向右多占一个单位。
pub fn drawAxisLine(start: Vector2, end: Vector2, option: LineOption) void {
    const color = ShapeOption{ .color = option.color };
    const halfWidth = -@floor(option.width / 2);
    if (start.x == end.x) {
        const min = Vector2.xy(start.x + halfWidth, @min(start.y, end.y));
        const size = Vector2.xy(option.width, @abs(end.y - start.y));
        drawShape(Rect.init(min, size), color);
    } else {
        std.debug.assert(start.y == end.y);
        const min = Vector2.xy(@min(start.x, end.x), start.y + halfWidth);
        const size = Vector2.xy(@abs(end.x - start.x), option.width);
        drawShape(Rect.init(min, size), color);
    }
}

/// 绘制任意线
pub fn drawLine(start: Vector2, end: Vector2, option: LineOption) void {
    const vector = end.sub(start);
    const y = start.y - option.width / 2;
    drawImage(whiteImage, .xy(start.x, y), .{
        .size = .xy(vector.length(), option.width),
        .color = option.color,
        .radian = vector.atan2(),
        .pivot = .xy(0, 0.5),
    });
}

pub fn drawRectBorder(rect: math.Rect, option: LineOption) void {
    const width = @min(option.width, @min(rect.size.x, rect.size.y) / 2);
    const color = ShapeOption{ .color = option.color };
    drawShape(Rect.init(rect.min, .xy(rect.size.x, width)), color); // 上
    var start = rect.min.addY(rect.size.y - width);
    drawShape(Rect.init(start, .xy(rect.size.x, width)), color); // 下
    const size: Vector2 = .xy(width, rect.size.y - 2 * width);
    drawShape(Rect.init(rect.min.addY(width), size), color); // 左
    start = rect.min.addXY(rect.size.x - width, width);
    drawShape(Rect.init(start, size), color); // 右
}

/// clip 与目标形状使用同一源坐标系，不参与形状布局计算。
pub const ShapeOption = struct {
    color: Color = .white,
    clip: ?Rect = null,
};

fn drawPiece(image: Image, dest: Rect, option: ShapeOption) void {
    if (dest.size.x <= 0 or dest.size.y <= 0) return;
    var part = graphics.Clipped{ .image = image, .rect = dest };
    if (option.clip) |clip| part = image.clipTo(dest, clip) orelse return;

    drawImage(part.image, part.rect.min, .{
        .size = part.rect.size,
        .color = option.color,
    });
}

/// 绘制 Rect、Circle、RoundRect 或 Shape，目标均为轴对齐形状。
pub fn drawShape(shape: anytype, option: ShapeOption) void {
    switch (@TypeOf(shape)) {
        Rect => drawImageRect(whiteImage, shape, option),
        math.Circle => drawImageRect(circleImage, shape.toRect(), option),
        math.RoundRect => drawRoundRect(shape, option),
        math.Shape => switch (shape) {
            inline else => |s| drawShape(s, option),
        },
        else => @compileError("unsupported batch.drawShape type"),
    }
}

fn drawRoundRect(shape: math.RoundRect, option: ShapeOption) void {
    const rect = shape.rect;
    const diameter = @min(rect.size.x, rect.size.y);
    if (diameter <= 0) return;
    const radius = shape.radius;
    std.debug.assert(radius >= 0 and radius <= diameter * 0.5);
    if (radius == 0) return drawPiece(whiteImage, rect, option);
    if (radius * 2 == diameter) {
        if (rect.size.x == rect.size.y) {
            return drawPiece(circleImage, rect, option);
        }
        const axis: Vector2 = if (rect.size.x > rect.size.y) .xy(1, 0) else .xy(0, 1);
        const halfAxis = axis.scale(0.5);
        const sourceSize = circleImage.size.mul(Vector2.one.sub(halfAxis));
        const capOffset = halfAxis.scale(diameter);
        const capSize = Vector2.all(diameter).sub(capOffset);
        const middleSize = rect.size.sub(axis.scale(diameter));
        const end = rect.min.add(axis.mul(rect.size).sub(capOffset));
        const first = circleImage.sub(.init(.zero, sourceSize));
        const last = circleImage.sub(.init(sourceSize.mul(axis), sourceSize));
        const middle = Rect.init(rect.min.add(capOffset), middleSize);
        drawPiece(first, .init(rect.min, capSize), option);
        drawPiece(whiteImage, middle, option);
        drawPiece(last, .init(end, capSize), option);
        return;
    }

    const half = circleImage.size.scale(0.5);
    const corner = Vector2.all(radius);
    const min = rect.min;
    const end = rect.max().sub(.all(radius));

    const corners = [_]struct { src: Vector2, pos: Vector2 }{
        .{ .src = .zero, .pos = min },
        .{ .src = .xy(half.x, 0), .pos = .xy(end.x, min.y) },
        .{ .src = .xy(0, half.y), .pos = .xy(min.x, end.y) },
        .{ .src = half, .pos = end },
    };
    for (corners) |part| {
        const image = circleImage.sub(.init(part.src, half));
        drawPiece(image, .init(part.pos, corner), option);
    }

    const midW = rect.size.x - radius * 2;
    const midH = rect.size.y - radius * 2;
    const fills = [_]Rect{
        .init(min.addX(radius), .xy(midW, radius)),
        .init(min.addY(radius), .xy(rect.size.x, midH)),
        .init(.xy(min.x + radius, end.y), .xy(midW, radius)),
    };
    for (fills) |dest| drawPiece(whiteImage, dest, option);
}

pub fn drawNine(nine: graphics.NineImage, rect: Rect, option: ShapeOption) void {
    if (rect.size.x <= 0 or rect.size.y <= 0) return;

    const border = nine.patch.min.add(nine.patch.max);
    const fit = rect.size.div(rect.size.max(border));
    const scale = @min(fit.x, fit.y);
    const innerMin = nine.patch.min.scale(scale).min(rect.size);
    var innerMax = rect.size.sub(nine.patch.max.scale(scale)).max(innerMin);
    if (fit.x == scale and rect.size.x <= border.x) innerMax.x = innerMin.x;
    if (fit.y == scale and rect.size.y <= border.y) innerMax.y = innerMin.y;
    const sourceEnd = nine.image.size.sub(nine.patch.max);
    const src = [4]Vector2{ .zero, nine.patch.min, sourceEnd, nine.image.size };
    const dst = [4]Vector2{ .zero, innerMin, innerMax, rect.size };

    for (0..3) |row| {
        for (0..3) |col| {
            const dstMin = Vector2.xy(dst[col].x, dst[row].y);
            const dstMax = Vector2.xy(dst[col + 1].x, dst[row + 1].y);
            const size = dstMax.sub(dstMin);
            const srcMin = Vector2.xy(src[col].x, src[row].y);
            const srcMax = Vector2.xy(src[col + 1].x, src[row + 1].y);
            const image = nine.image.sub(.fromMax(srcMin, srcMax));
            const dest = Rect.init(rect.min.add(dstMin), size);
            drawPiece(image, dest, option);
        }
    }
}

/// 按轴对齐目标矩形绘制图片，clip 与 rect 使用同一源坐标系。
pub fn drawImageRect(image: Image, rect: Rect, option: ShapeOption) void {
    drawPiece(image, rect, option);
}

// 使用当前局部相机绘制图片，未设置时直接使用批次坐标。
pub fn drawImage(image: Image, pos: Vector2, option: Option) void {
    std.debug.assert(!flushed);
    const size = option.size orelse image.size;
    // 中心使用缩放前的尺寸，改变 scale 时保持位置不变。
    var center = pos.add(size.mul(option.pivot.sub(option.anchor)));
    var drawSize = size.mul(option.scale);
    if (localTransform) |*t| {
        drawSize = drawSize.mul(t.scale);
        center = center.sub(t.source).mul(t.scale).add(t.target);
    }

    var vertex = Vertex{
        .position = center,
        .layer = image.layer,
        .filter = image.filter,
        .radian = option.radian,
        .size = drawSize,
        .pivot = option.pivot,
        .uvRect = image.uvFlip(option.flip),
        .color = option.color,
        .addColor = option.addColor,
        .skew = option.skew,
        .snap = option.snap orelse defaultSnap,
    };
    if (options.trim and image.isValid()) {
        // 只跳过裁剪后没有像素的空帧，缩放为零时仍保留顶点。
        if (vertex.uvRect.z == 0 or vertex.uvRect.w == 0) return;
        vertex.applyTrim(image);
    }
    _ = ensureDraw(image);
    graphics.vertex.append(vertex);
}

// 使用指定的源相机绘制图片，null 直接使用批次坐标。
pub fn drawCamera(image: Image, pos: Vector2, cam: ?Camera, opt: Option) void {
    const previous = localTransform;
    defer localTransform = previous;
    localTransform = if (cam) |source| computeTransform(source) else null;
    drawImage(image, pos, opt);
}

pub fn flush() void {
    endDrawCommand();

    // 在渲染通道开始前提交图片和顶点。
    graphics.upload.flush();
    const buffer = graphics.vertex.upload();

    var pipeline: sk.gfx.Pipeline = .{}; // 当前渲染通道已绑定的流水线。
    var activePass, var flipY = .{ false, false };
    var viewport: math.Rect = undefined;
    var scissor: math.Rect = undefined;
    var uniforms: [sk.gfx.max_uniformblock_bindslots]sk.gfx.Range = undefined;
    for (commands.items) |*cmd| {
        switch (cmd.*) {
            .target => |target| {
                if (activePass) sk.gfx.endPass();
                flipY = target.pass.target != null and
                    !sk.gfx.queryFeatures().origin_top_left;
                viewport = beginPass(target.clearColor, target.pass);
                scissor = viewport;
                pipeline = .{};
                activePass = true;
            },
            .viewport => |rect| {
                viewport, scissor = .{ rect, rect };
                applyViewport(rect);
                // 切换视口时恢复完整裁剪，避免沿用旧视口的局部裁剪。
                applyScissor(rect);
            },
            .scissor => |clip| {
                var pos = clip.min;
                // 离屏翻转后，原来的底部间距成为顶部间距。
                if (flipY) {
                    const gap = viewport.max().y - clip.max().y;
                    pos.y = viewport.min.y + gap;
                }
                scissor = .init(pos, clip.size);
                applyScissor(scissor);
            },
            .uniform => |*value| {
                uniforms[value.slot] = sk.gfx.asRange(value.data[0..value.size]);
            },
            .uniformRef => |ref| uniforms[ref.slot] = ref.data,
            .draw => |draw| {
                doDraw(draw, buffer, viewport.size, flipY, &pipeline, &uniforms);
            },
            .custom => |custom| {
                custom.func(custom.ctx);
                pipeline = .{};
                applyViewport(viewport);
                applyScissor(scissor);
            },
        }
    }
    flushed = true;
}

pub fn endDraw() void {
    std.debug.assert(camera.drawing);
    std.debug.assert(localCamera == null);
    std.debug.assert(commands.items.len != 0);

    if (!flushed) flush();
    sk.gfx.endPass();
    sk.gfx.commit();
    commandPeak = @max(commandPeak, commands.items.len);
    camera.drawing = false;
}

fn beginPass(clearColor: ?Color, renderPass: RenderPass) math.Rect {
    const start = sk.time.now();
    defer if (renderPass.target == null) {
        beginPassCost = sk.time.since(start);
    };
    var action = sk.gfx.PassAction{};
    action.colors[0] = if (clearColor) |color| .{
        .load_action = .CLEAR,
        .clear_value = color.toFloat(),
    } else .{ .load_action = .LOAD };

    if (renderPass.target) |target| {
        var pass = target.pass;
        pass.action = action;
        sk.gfx.beginPass(pass);
    } else {
        const chain = sk.glue.swapchain();
        sk.gfx.beginPass(.{ .action = action, .swapchain = chain });
    }

    const viewport = renderPass.queryViewport();
    applyViewport(viewport);
    applyScissor(viewport);
    return viewport;
}

// 视口和裁剪区域都使用目标左上角为原点的像素坐标。
fn applyViewport(rect: math.Rect) void {
    const pos, const size = .{ rect.min, rect.size };
    sk.gfx.applyViewportf(pos.x, pos.y, size.x, size.y, true);
}

fn applyScissor(rect: math.Rect) void {
    const pos, const size = .{ rect.min, rect.size };
    sk.gfx.applyScissorRectf(pos.x, pos.y, size.x, size.y, true);
}

// 提交一个绘制批次，并更新当前流水线。
fn doDraw(
    cmd: DrawCommand,
    vertexBuffer: sk.gfx.Buffer,
    viewport: Vector2,
    flipY: bool,
    pipeline: *sk.gfx.Pipeline,
    custom: []const sk.gfx.Range,
) void {
    // 只缓存流水线。
    // bindings 包含实例起点 offset，每个命令可能不同。
    // uniforms 依赖相机、目标翻转和纹理大小，保持逐次提交。
    if (pipeline.id != cmd.pipeline.id) {
        sk.gfx.applyPipeline(cmd.pipeline);
        pipeline.* = cmd.pipeline;
    }

    // Sokol 将浮点视口截断为整数，对齐必须使用同样的实际像素尺寸。
    const pixels = Vector2.xy(@trunc(viewport.x), @trunc(viewport.y));
    if (pixels.x <= 0 or pixels.y <= 0) return;
    var bindings = sk.gfx.Bindings{};
    bindings.vertex_buffers[0] = vertexBuffer;
    bindings.vertex_buffer_offsets[0] = @intCast(cmd.start * @sizeOf(Vertex));
    if (cmd.view.id != 0) {
        bindings.views[0] = cmd.view;
        if (options.samplers) {
            bindings.samplers[0] = graphics.sampler.nearest;
            bindings.samplers[1] = graphics.sampler.linear;
        } else {
            bindings.samplers[0] = graphics.sampler.get(cmd.filter);
        }
    }

    const projectionBit = @as(u8, 1) << shader.UB_vs_params;
    if (cmd.uniformMask & projectionBit == 0) {
        var scale = cmd.camera.scale.mul(.xy(2, -2)).div(cmd.size);
        var offset = cmd.camera.position.mul(scale).neg().addXY(-1, 1);
        if (flipY) scale.y, offset.y = .{ -scale.y, -offset.y };

        var invTexSize: Vector2 = .zero;
        if (cmd.view.id != 0) {
            invTexSize = Vector2.one.div(graphics.queryViewSize(cmd.view));
        }
        const uniforms = sk.gfx.asRange(&shader.VsParams{
            .transform = .{ scale.x, scale.y, offset.x, offset.y },
            // xy 为纹理尺寸倒数，zw 为半视口像素尺寸。
            .textureVec = .{ invTexSize.x, invTexSize.y, pixels.x / 2, pixels.y / 2 },
        });
        sk.gfx.applyUniforms(shader.UB_vs_params, uniforms);
    }
    var mask = cmd.uniformMask;
    while (mask != 0) : (mask &= mask - 1) {
        const slot = @ctz(mask);
        sk.gfx.applyUniforms(slot, custom[slot]);
    }
    sk.gfx.applyBindings(bindings);

    // 绘制
    sk.gfx.draw(0, 4, cmd.end.? - cmd.start);
}
