const std = @import("std");
const sk = @import("sokol");
const shader = @import("shader");
const options = @import("options");

const math = @import("internal/math.zig");
const graphics = @import("graphics.zig");
const assets = @import("assets.zig");

const Camera = @import("camera.zig").Camera;
const Image = graphics.Image;
const ImageId = graphics.ImageId;
const Color = graphics.Color;
const Rect = math.Rect;
const RenderPass = graphics.RenderPass;
const Vector2 = math.Vector2;
const Vertex = graphics.Vertex;

pub const Option = struct {
    size: ?Vector2 = null, // 大小
    scale: Vector2 = .one, // 围绕 pivot 缩放。
    anchor: Vector2 = .zero, // 变换前的定位锚点，归一化坐标。
    pivot: Vector2 = .center, // 缩放、斜切和旋转共用的固定中心。
    radian: f32 = 0, // 旋转弧度
    skew: Vector2 = .zero, // 斜切弧度，x 改变 Y 轴，y 改变 X 轴方向。
    uvRect: ?math.Vector4 = null, // 纹理 UV 区域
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
    draw: DrawCommand, // 绘制命令
    custom: CustomCommand, // 自定义绘制回调
};

pub const CustomFn = *const fn (?*anyopaque) void;
const CustomCommand = struct { ctx: ?*anyopaque, func: CustomFn };
const TargetCommand = struct { clearColor: ?Color, pass: RenderPass };
const DrawCommand = struct {
    start: u32 = 0, // 起始顶点索引
    end: ?u32 = null, // 结束顶点索引，null 表示未结束。
    view: graphics.View = .{}, // 纹理视图，无纹理时为空。
    pipeline: graphics.Pipeline, // 本批次使用的流水线。
    camera: Camera, // 本批次的实际渲染相机快照。
    filter: graphics.Filter, // 单采样器模式下使用的采样方式。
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
// 图片绘制是否默认对齐顶点到目标像素。
pub var snap: bool = false;

// 命令借用调用方提供的固定缓冲区。
var commands: std.ArrayList(Command) = .empty;
// 初始化以来，完整帧的命令数峰值。
var commandPeak: usize = 0;

// 满时提供更大的列表，保留原有命令及顺序。缓冲区仍由调用方管理。
pub var onFull: ?*const fn ([]Command) std.ArrayList(Command) = null;
var currentPipeline: ?graphics.Pipeline = null;
var viewState: ViewState = undefined;
var sourceCamera: ?Camera = null;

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
    std.debug.assert(sourceCamera == null);
    assets.beginDraw();
    commands.clearRetainingCapacity();
    flushed = false;
    viewState.camera = @import("camera.zig").main;
    beginTarget(clearColor, pass);
}

/// 记录新的渲染通道。null 保留离屏目标的已有内容。
/// 窗口和首次使用的离屏目标需传清屏颜色。
pub fn beginTarget(clearColor: ?Color, pass: RenderPass) void {
    std.debug.assert(clearColor != null or pass.target != null);
    endDrawCommand();
    currentPipeline = null;
    appendCommand(.{ .target = .{ .clearColor = clearColor, .pass = pass } });
    viewState.viewRect = pass.queryViewport();
    viewState.size = pass.querySize();
    viewState.scissor = null;
}

// 切换后续批次使用的流水线；null 恢复纹理或默认流水线。
pub fn usePipeline(pipeline: ?graphics.Pipeline) ?graphics.Pipeline {
    const previous = currentPipeline;
    if (std.meta.eql(previous, pipeline)) return previous;
    endDrawCommand();
    currentPipeline = pipeline;
    return previous;
}

// 切换后续批次的基准相机，同值时继续合批。调用前需清除临时源相机。
pub fn useCamera(camera: Camera) Camera {
    std.debug.assert(!flushed and sourceCamera == null);
    const previous = viewState.camera;
    if (std.meta.eql(previous, camera)) return previous;
    endDrawCommand();
    viewState.camera = camera;
    return previous;
}

/// 返回当前批次的相机、视口和裁剪，需在 beginDraw 后调用。
pub fn queryViewState() ViewState {
    return viewState;
}

/// 切换基准相机、视口和裁剪，并返回旧状态。
/// 调用前需清除临时源相机。
pub fn useViewState(state: ViewState) ViewState {
    std.debug.assert(sourceCamera == null);
    const previous = useViewport(state.viewRect, state.size);
    viewState.camera = state.camera;
    if (state.scissor != null) _ = useScissor(state.scissor);
    return previous;
}

// 替换绘制的源相机，不切批。null 使用批次坐标。
// 返回旧相机，供调用方恢复。
pub fn swapCamera(camera: ?Camera) ?Camera {
    const previous = sourceCamera;
    sourceCamera = camera;
    return previous;
}

fn currentCamera() Camera {
    return sourceCamera orelse viewState.camera;
}

// 当前绘制相机的位置是否为零、缩放是否为一。
pub fn isWindowCamera() bool {
    const camera = currentCamera();
    return camera.position.equal(.zero) and camera.scale.equal(.one);
}

// 当前绘制坐标系中每个单位对应的目标像素数。
pub fn queryPixelScale() Vector2 {
    return pixelScale(currentCamera());
}

/// 指定相机在当前视口内的逻辑单位到目标像素的比例。
pub fn pixelScale(camera: Camera) Vector2 {
    const scale = viewState.viewRect.size.div(viewState.size);
    return scale.mul(camera.scale);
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
    viewState.viewRect = rect;
    viewState.size = size;
    viewState.scissor = null;
    appendCommand(.{ .viewport = rect });
    return previous;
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
    if (ImageGroup.safety) ImageGroup.currentId +%= 1;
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
    var camera = viewState.camera;
    const area = viewState.viewRect.size;
    const pixels: Vector2 = .xy(@trunc(area.x), @trunc(area.y));
    if (camera.snap and pixels.x > 0 and pixels.y > 0) {
        // 坐标转换与 GPU 投影共用同一份按实际视口像素对齐的相机。
        const scale = camera.scale.mul(pixels.div(viewState.size));
        camera.position = camera.position.mul(scale).round().div(scale);
    }
    const pip = currentPipeline orelse
        assets.gpu.getViewPipeline(image.view) orelse defaultPipeline;
    appendCommand(.{ .draw = .{
        .start = vertexCount(),
        .view = image.view,
        .pipeline = pip,
        .camera = camera,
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

pub const ImageGroup = struct {
    view: graphics.View = undefined,
    filter: graphics.Filter = undefined,
    source: ?Camera,
    id: Id,
    start: ?u32 = null,
    transform: ?Transform = null,

    const safety = @import("builtin").mode.runtimeSafety();
    const Id = if (safety) usize else void;
    var currentId: Id = if (safety) 0 else {};

    pub fn draw(self: *ImageGroup, image: Image, pos: Vector2, option: Option) void {
        std.debug.assert(!flushed and (!safety or self.id == currentId));
        if (self.start == null) {
            const target = ensureDraw(image).camera;
            if (self.source) |source| self.transform = .{
                .scale = source.scale.div(target.scale),
                .source = source.position,
                .target = target.position,
            };

            self.view = image.view;
            self.filter = image.filter;
            self.start = vertexCount();
        } else std.debug.assert(same(self.view, self.filter, image));

        const size = option.size orelse image.size;
        // 中心使用缩放前的尺寸，改变 scale 时保持位置不变。
        var center = pos.add(size.mul(option.pivot.sub(option.anchor)));
        var drawSize = size.mul(option.scale);
        if (self.transform) |t| {
            drawSize = drawSize.mul(t.scale);
            center = center.sub(t.source).mul(t.scale).add(t.target);
        }

        assets.vertex.append(.{
            .position = center,
            .layer = image.layer,
            .filter = image.filter,
            .radian = option.radian,
            .size = drawSize,
            .pivot = option.pivot,
            .uvRect = option.uvRect orelse image.uvRect(),
            .color = option.color,
            .addColor = option.addColor,
            .skew = option.skew,
            .snap = option.snap orelse snap,
        });
    }

    // 偏移以组的源坐标为单位，只平移本组已写入的实例。
    pub fn offset(self: *const ImageGroup, delta: Vector2) void {
        std.debug.assert(!flushed and (!safety or self.id == currentId));
        const start = self.start orelse return;
        if (delta.equal(.zero)) return;
        const shift = if (self.transform) |t| delta.mul(t.scale) else delta;
        assets.vertex.transformFrom(start, 1, shift);
    }
};

// 首张图片决定组的纹理和采样。开新组、组外提交或切批前先用完旧组。
pub fn imageGroup() ImageGroup {
    return imageGroupCamera(sourceCamera);
}

pub fn imageGroupCamera(source: ?Camera) ImageGroup {
    std.debug.assert(!flushed);
    if (ImageGroup.safety) ImageGroup.currentId +%= 1;
    return .{ .source = source, .id = ImageGroup.currentId };
}

pub fn vertexCount() u32 {
    return @intCast(assets.vertex.count());
}

/// 复制当前命令中从 start 起的顶点，返回重放所需的视图和采样方式。
/// start 取自本帧的 vertexCount，out 长度为 vertexCount() - start。
pub fn captureVertices(start: u32, out: []Vertex) Image {
    const end = vertexCount();
    std.debug.assert(end > start and out.len == end - start);

    const draw = currentDraw().?;
    std.debug.assert(start >= draw.start);
    assets.vertex.copy(start, out);
    return .{ .view = draw.view, .filter = draw.filter };
}

pub const VertexOption = struct {
    offset: Vector2 = .zero,
    scale: f32 = 1,
};

/// 在批次坐标中以原点为中心等比缩放，再平移。
/// 通过 usePipeline 选择无纹理流水线后，可传入 Image.empty。
/// 自定义着色器使用 batch 的顶点和投影 uniform 布局。
pub fn drawVertices(image: Image, items: []const Vertex, opt: VertexOption) void {
    if (ImageGroup.safety) ImageGroup.currentId +%= 1;
    _ = ensureDraw(image);
    const start = assets.vertex.count();
    assets.vertex.appendSlice(items);
    assets.vertex.transformFrom(start, opt.scale, opt.offset);
}

pub fn drawDebug(rect: math.Rect) void {
    drawShape(rect, .{ .color = .rgba(255, 0, 255, 102) });
}

pub const LineOption = struct { color: Color = .white, width: f32 = 1 };

/// 绘制轴对齐的线
pub fn drawAxisLine(start: Vector2, end: Vector2, option: LineOption) void {
    const color = ShapeOption{ .color = option.color };
    const halfWidth = -@floor(option.width / 2);
    if (start.x == end.x) {
        const min = Vector2.xy(start.x + halfWidth, @min(start.y, end.y));
        const size = Vector2.xy(option.width, @abs(end.y - start.y));
        drawShape(Rect.init(min, size), color);
    } else if (start.y == end.y) {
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

fn drawPiece(group: *ImageGroup, image: Image, dest: Rect, option: ShapeOption) void {
    if (dest.size.x <= 0 or dest.size.y <= 0) return;
    var part = graphics.Clipped{ .image = image, .rect = dest };
    if (option.clip) |clip| part = image.clipTo(dest, clip) orelse return;

    group.draw(part.image, part.rect.min, .{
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
    var pieces = imageGroup();
    if (radius == 0) return drawPiece(&pieces, whiteImage, rect, option);
    if (radius * 2 == diameter) {
        if (rect.size.x == rect.size.y) {
            return drawPiece(&pieces, circleImage, rect, option);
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
        drawPiece(&pieces, first, .init(rect.min, capSize), option);
        drawPiece(&pieces, whiteImage, middle, option);
        drawPiece(&pieces, last, .init(end, capSize), option);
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
        drawPiece(&pieces, image, .init(part.pos, corner), option);
    }

    const midW = rect.size.x - radius * 2;
    const midH = rect.size.y - radius * 2;
    const fills = [_]Rect{
        .init(min.addX(radius), .xy(midW, radius)),
        .init(min.addY(radius), .xy(rect.size.x, midH)),
        .init(.xy(min.x + radius, end.y), .xy(midW, radius)),
    };
    for (fills) |dest| drawPiece(&pieces, whiteImage, dest, option);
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

    var pieces = imageGroup();
    for (0..3) |row| {
        for (0..3) |col| {
            const dstMin = Vector2.xy(dst[col].x, dst[row].y);
            const dstMax = Vector2.xy(dst[col + 1].x, dst[row + 1].y);
            const size = dstMax.sub(dstMin);
            const srcMin = Vector2.xy(src[col].x, src[row].y);
            const srcMax = Vector2.xy(src[col + 1].x, src[row + 1].y);
            const image = nine.image.sub(.fromMax(srcMin, srcMax));
            const dest = Rect.init(rect.min.add(dstMin), size);
            drawPiece(&pieces, image, dest, option);
        }
    }
}

/// 按轴对齐目标矩形绘制图片，clip 与 rect 使用同一源坐标系。
pub fn drawImageRect(image: Image, rect: Rect, option: ShapeOption) void {
    var single = imageGroup();
    drawPiece(&single, image, rect, option);
}

// 使用当前源相机绘制图片，未设置时直接使用批次坐标。
pub fn drawImage(image: Image, pos: Vector2, option: Option) void {
    drawCamera(image, pos, sourceCamera, option);
}

// 使用指定的源相机绘制图片，null 直接使用批次坐标。
pub fn drawCamera(image: Image, pos: Vector2, cam: ?Camera, opt: Option) void {
    var single = imageGroupCamera(cam);
    single.draw(image, pos, opt);
}

pub fn flush() void {
    endDrawCommand();

    // 在渲染通道开始前提交图片和顶点。
    assets.gpu.uploadImageUpdates();
    const buffer = assets.vertex.upload();

    var pipeline: sk.gfx.Pipeline = .{}; // 当前渲染通道已绑定的流水线。
    var activePass, var flipY = .{ false, false };
    var viewport: math.Rect = undefined;
    var scissor: math.Rect = undefined;
    for (commands.items) |cmd| {
        switch (cmd) {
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
            .draw => |draw| doDraw(draw, buffer, viewport.size, flipY, &pipeline),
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
    std.debug.assert(commands.items.len != 0);

    if (!flushed) flush();
    sk.gfx.endPass();
    sk.gfx.commit();
    commandPeak = @max(commandPeak, commands.items.len);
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
    var scale = cmd.camera.scale.mul(.xy(2, -2)).div(cmd.size);
    var offset = cmd.camera.position.mul(scale).neg().addXY(-1, 1);
    if (flipY) scale.y, offset.y = .{ -scale.y, -offset.y };

    var bindings = sk.gfx.Bindings{};
    bindings.vertex_buffers[0] = vertexBuffer;
    bindings.vertex_buffer_offsets[0] = @intCast(cmd.start * @sizeOf(Vertex));
    var invTexSize: Vector2 = .zero;
    if (cmd.view.id != 0) {
        const size = graphics.queryViewSize(cmd.view);
        invTexSize = Vector2.one.div(size);
        bindings.views[0] = cmd.view;
        if (options.samplers) {
            bindings.samplers[0] = assets.sampler.nearest;
            bindings.samplers[1] = assets.sampler.linear;
        } else {
            bindings.samplers[0] = assets.sampler.get(cmd.filter);
        }
    }

    const uniforms = sk.gfx.asRange(&shader.VsParams{
        .transform = .{ scale.x, scale.y, offset.x, offset.y },
        // xy 为纹理尺寸倒数，zw 为半视口像素尺寸。
        .textureVec = .{ invTexSize.x, invTexSize.y, pixels.x / 2, pixels.y / 2 },
    });
    sk.gfx.applyUniforms(shader.UB_vs_params, uniforms);
    sk.gfx.applyBindings(bindings);

    // 绘制
    sk.gfx.draw(0, 4, cmd.end.? - cmd.start);
}
