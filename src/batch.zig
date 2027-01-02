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
    // 在相机变换前加到 pos 上，不受图片自身的缩放、旋转或斜切影响。
    offset: Vector2 = .zero,
    size: ?Vector2 = null, // 大小
    scale: Vector2 = .one, // 围绕 pivot 缩放。
    anchor: Vector2 = .zero, // 变换前的定位锚点，归一化坐标。
    pivot: Vector2 = .center, // 缩放、斜切和旋转共用的固定中心。
    radian: f32 = 0, // 旋转弧度
    skew: Vector2 = .zero, // 斜切弧度，x 改变 Y 轴，y 改变 X 轴方向。
    flip: graphics.Flip = .{}, // 沿 X/Y 轴翻转纹理。
    color: Color = .white, // 乘色；Alpha 控制图片本身的不透明度。
    // RGB 倍率，范围 0～5.1，步长 0.02，不影响 Alpha 或 colorAdd。
    colorScale: f32 = 1,
    // 额外增加颜色，让画面变亮；Alpha 控制强度，零表示不加色。
    // 加色不受 color.a 控制，也不增加对背景的遮挡。
    // 图片和加色一起淡出时，需要同时降低 color.a 和 colorAdd.a。
    colorAdd: Color = .all(0),
    /// 在默认 .alpha 管线下叠加纹理 RGB，color.a 控制强度，目标 Alpha 不变。
    additive: bool = false,
    snap: ?graphics.Snap = null, // null 使用 batch 的默认设置。

    /// 替换乘色与倍率，RGB 可超过 1，Alpha 限制在 0～1。
    pub fn withFloatColor(self: Option, color: Color.Float) Option {
        const peak = @max(1, color.r, color.g, color.b);
        const scale = @min(255, @ceil(peak * Vertex.scaleUnit)) / Vertex.scaleUnit;
        var result = self;
        result.colorScale = scale;
        result.color = .fromFloat(.{
            .r = color.r / scale,
            .g = color.g / scale,
            .b = color.b / scale,
            .a = color.a,
        });
        return result;
    }
};

pub const Command = union(enum) {
    target: TargetCommand, // 渲染目标
    copyImage: sk.gfx.CopyImageToImageDesc,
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
var defaultSnap: graphics.Snap = .none;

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

var defaultPipeline: sk.gfx.Pipeline = .{}; // 默认图片流水线。
var flushed = false;
var activePass = false;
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

/// 借用当前绘制命令，缓冲区扩容或下次 beginDraw 后切片失效。
pub fn queryCommands() []const Command {
    return commands.items;
}

/// 设置图片的默认像素对齐模式。
/// 四边形、九宫格和矩形边框在默认模式为 .position 时使用 .vertex 保持共边。
pub fn setDefaultSnap(mode: graphics.Snap) void {
    defaultSnap = mode;
}

fn sharedEdgeSnap() graphics.Snap {
    return if (defaultSnap == .position) .vertex else defaultSnap;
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

/// 开始记录本帧绘制。清屏规则见 useTarget。
pub fn beginDraw(clearColor: ?Color, pass: RenderPass) void {
    // 必须先调用 batch.init 创建默认流水线。
    std.debug.assert(defaultPipeline.id != 0);
    std.debug.assert(!camera.drawing);
    camera.drawing = true;
    graphics.beginDraw();
    commands.clearRetainingCapacity();
    flushed = false;
    viewState.camera = camera.main;
    useTarget(clearColor, pass);
}

/// 切换渲染目标并保留当前相机。即使目标相同也会开启新通道。
/// 传入颜色时清屏，null 保留离屏目标的已有内容。
/// 窗口和首次使用的离屏目标需传清屏颜色，调用方无需预乘 Alpha。
pub fn useTarget(clearColor: ?Color, pass: RenderPass) void {
    std.debug.assert(clearColor != null or pass.target != null);
    endDrawCommand();
    currentPipeline = null;
    activeUniformMask = 0;
    appendCommand(.{ .target = .{ .clearColor = clearColor, .pass = pass } });
    viewState = .{
        .camera = viewState.camera,
        .viewRect = pass.queryViewport(),
        .size = pass.querySize(),
    };
}

/// 结束当前通道，按记录顺序在不同纹理间复制等大的完整像素区域。
/// 两端格式必须一致，分别支持 copy_src 和 copy_dst，且不能含透明裁边。
/// 可以连续复制或直接 endDraw，继续绘制前须调用 useTarget。
pub fn copyImage(src: Image, dst: Image) void {
    std.debug.assert(camera.drawing);
    std.debug.assert(src.size.equal(dst.size));
    std.debug.assert(src.size.x > 0 and src.size.y > 0);
    std.debug.assert(src.size.equal(src.size.floor()));
    endDrawCommand();
    appendCommand(.{ .copyImage = .{
        .src = copyLocation(src),
        .dst = copyLocation(dst),
        .size = .{
            .width = @intFromFloat(src.size.x),
            .height = @intFromFloat(src.size.y),
            .num_slices = 1,
        },
    } });
}

fn copyLocation(image: Image) sk.gfx.ImageLocation {
    std.debug.assert(image.isReady());
    std.debug.assert(image.pixelSize().equal(image.size));
    std.debug.assert(image.offset.equal(image.offset.floor()));
    return .{
        .image = sk.gfx.queryViewImage(image.view),
        .slice = image.layer,
        .x = @intFromFloat(image.offset.x),
        .y = @intFromFloat(image.offset.y),
    };
}

/// null 恢复纹理或默认流水线。切换流水线会清除所有自定义参数，切回时需重新设置。
/// 有纹理时，采样器槽位 0 固定为最近邻，槽位 1 固定为线性。
/// 若启用期间调用 drawShape 提交 SDF 形状，
/// 自定义着色器需按 Vertex.mode 区分实例。
/// graphics.createQuadPipeline 创建的流水线已支持 SDF。
pub fn usePipeline(pipeline: ?graphics.Pipeline) ?graphics.Pipeline {
    const previous = currentPipeline;
    if (std.meta.eql(previous, pipeline)) return previous;
    endDrawCommand();
    activeUniformMask = 0;
    currentPipeline = pipeline;
    return previous;
}

/// 复制显式流水线的参数块（最多 48 字节），槽位 0～7。
/// 参数不能为空，结构体须使用 extern 布局。调用方须保证布局与着色器一致。
/// 设置槽位 0 会覆盖默认投影参数。
/// 绘制前必须设置着色器需要的所有参数块。
pub fn useUniform(slot: u3, params: anytype) void {
    std.debug.assert(currentPipeline != null);
    const T = @TypeOf(params);
    if (@typeInfo(T) == .pointer) {
        @compileError("pass pointers and slices to useUniformRef");
    }
    comptime checkUniform(T);
    const size = @sizeOf(T);
    if (size > UniformCommand.capacity) @compileError("useUniformRef");
    var value = UniformCommand{ .slot = slot, .size = size };
    @memcpy(value.data[0..size], std.mem.asBytes(&params));
    endDrawCommand();
    appendCommand(.{ .uniform = value });
    activeUniformMask |= @as(u8, 1) << slot;
}

fn checkUniform(comptime T: type) void {
    if (@sizeOf(T) == 0) @compileError("uniform params cannot be empty");
    switch (@typeInfo(T)) {
        .@"struct" => |s| if (s.layout != .@"extern")
            @compileError("uniform struct must be extern"),
        .array => |a| checkUniform(a.child),
        else => {},
    }
}

/// 槽位和布局要求同 useUniform，不受 48 字节限制。
/// 借用的参数块指针或切片须保持有效且内容不变直到 flush 完成。
pub fn useUniformRef(slot: u3, params: anytype) void {
    std.debug.assert(currentPipeline != null);
    comptime checkUniform(std.meta.Child(@TypeOf(params)));
    const data = sk.gfx.asRange(params);
    std.debug.assert(data.size != 0);
    endDrawCommand();
    appendCommand(.{ .uniformRef = .{ .slot = slot, .data = data } });
    activeUniformMask |= @as(u8, 1) << slot;
}

/// 切换后续批次的相机并返回原相机。相机相同时继续合批。
pub fn useCamera(next: Camera) Camera {
    std.debug.assert(!flushed);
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

/// 切换相机、视口和裁剪，返回旧状态。状态相同时继续合批。
pub fn useViewState(state: ViewState) ViewState {
    std.debug.assert(!flushed);
    const previous = viewState;
    if (std.meta.eql(previous, state)) return previous;

    endDrawCommand();
    viewState = state;
    if (!std.meta.eql(previous.viewRect, state.viewRect)) {
        // 视口命令已恢复完整裁剪，只需重新应用局部裁剪。
        appendCommand(.{ .viewport = state.viewRect });
        if (state.scissor != null) appendScissor();
    } else if (!std.meta.eql(previous.scissor, state.scissor) or
        (state.scissor != null and !previous.size.equal(state.size)))
    {
        appendScissor();
    }
    return previous;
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
    return pixelScale(viewState.camera);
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

// 有意将求交与切换裁剪区分开。调用方可以只用交集剔除不可见内容，
// 需要像素级裁剪时才调用 useScissor，避免不必要的切批。
// 求交只能缩小范围，无法恢复父级裁剪区。嵌套时沿用 useCamera 的约定，
// 由调用方保存旧值并用同一接口恢复，不另设 pushClip 或 begin/end 接口。

/// 按视口逻辑坐标查询矩形与当前视口、裁剪区的交集，不改变绘制状态。
/// 完全不可见时返回 null。
pub fn clipRect(rect: Rect) ?Rect {
    const viewport = Rect.init(.zero, viewState.size);
    const area = rect.overlap(viewport) orelse return null;
    if (viewState.scissor) |parent| return area.overlap(parent);
    return area;
}

/// 使用视口逻辑坐标替换裁剪区，返回旧裁剪矩形，供同一视口内恢复。
/// 宽高必须大于零。传入完整视口矩形可解除裁剪，嵌套裁剪时先用 clipRect 求交集。
pub fn useScissor(rect: Rect) Rect {
    std.debug.assert(!flushed);
    std.debug.assert(rect.size.x > 0 and rect.size.y > 0);
    const viewport = Rect.init(.zero, viewState.size);
    const previous = viewState.scissor orelse viewport;
    const next: ?Rect = if (std.meta.eql(rect, viewport)) null else rect;
    if (std.meta.eql(viewState.scissor, next)) return previous;
    endDrawCommand();
    viewState.scissor = next;
    appendScissor();
    return previous;
}

fn appendScissor() void {
    var clip = viewState.viewRect;
    if (viewState.scissor) |area| {
        const scale = clip.size.div(viewState.size);
        clip.min = clip.min.add(area.min.mul(scale));
        clip.size = area.size.mul(scale);
    }
    appendCommand(.{ .scissor = clip });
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

fn ensureDraw(view: graphics.View) void {
    std.debug.assert(view.id != 0 or currentPipeline != null);
    if (currentDraw()) |draw| {
        if (draw.view.id == view.id) return;
        draw.end = vertexCount();
    }
    const pip = currentPipeline orelse
        graphics.getViewPipeline(view) orelse defaultPipeline;
    appendCommand(.{ .draw = .{
        .start = vertexCount(),
        .view = view,
        .pipeline = pip,
        .uniformMask = activeUniformMask,
        .camera = alignCamera(viewState.camera),
        .size = viewState.size,
    } });
}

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
/// 偏移使用当前绘制坐标，需在切换目标、视口或相机前平移。
pub fn modifyVertices(start: u32, end: ?u32, option: ModifyOption) void {
    std.debug.assert(!flushed);
    const count = vertexCount();
    const limit = end orelse count;
    std.debug.assert(start <= limit and limit <= count);
    graphics.vertex.modify(start, limit, option);
}

pub fn vertexCount() u32 {
    return @intCast(graphics.vertex.count());
}

/// 复制当前命令中从 start 起的顶点，返回重放所需的纹理视图。
/// start 取自本帧的 vertexCount，out 长度为 vertexCount() - start。
pub fn captureVertices(start: u32, out: []Vertex) Image {
    const end = vertexCount();
    std.debug.assert(end > start and out.len == end - start);

    const draw = currentDraw().?;
    std.debug.assert(start >= draw.start);
    graphics.vertex.copy(start, out);
    return .{ .view = draw.view };
}

/// 在批次坐标中以原点为中心等比缩放，再平移并提交顶点。
/// 空切片不生成绘制命令，也不打断合批。
/// 仅使用 image.view，采样方式由每个顶点的 filter 决定。
/// 通过 usePipeline 选择无纹理流水线后，可传入 Image.empty。
/// 使用 batch 的顶点布局，默认投影参数可通过 useUniform 或 useUniformRef 覆盖。
pub fn drawVertices(image: Image, items: []const Vertex, opt: ModifyOption) void {
    if (items.len == 0) return;
    ensureDraw(image.view);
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
    drawRectEdges(rect, option, null);
}

fn drawRectEdges(rect: Rect, line: LineOption, clip: ?Rect) void {
    std.debug.assert(line.width >= 0);
    const width = @min(line.width, @min(rect.size.x, rect.size.y) / 2);
    if (width <= 0 or line.color.a == 0) return;
    const paint = RectOption{
        .color = line.color,
        .clip = clip,
        .snap = sharedEdgeSnap(),
    };
    const horizontal = Vector2.xy(rect.size.x, width);
    const bottom = rect.min.addY(rect.size.y - width);
    drawImageRect(whiteImage, .init(rect.min, horizontal), paint);
    drawImageRect(whiteImage, .init(bottom, horizontal), paint);
    const vertical = Vector2.xy(width, rect.size.y - 2 * width);
    const left = rect.min.addY(width);
    const right = left.addX(rect.size.x - width);
    drawImageRect(whiteImage, .init(left, vertical), paint);
    drawImageRect(whiteImage, .init(right, vertical), paint);
}

/// clip 与目标形状使用同一源坐标系，不参与形状布局计算。
pub const ShapeOption = struct {
    color: Color = .white,
    clip: ?Rect = null,
    /// 向内描边，独占边缘区域。全透明边框等同于无边框。
    border: ?LineOption = null,
};

pub const RectOption = struct {
    color: Color = .white,
    colorScale: f32 = 1,
    colorAdd: Color = .all(0), // 加色规则同 Option.colorAdd。
    additive: bool = false,
    snap: ?graphics.Snap = null, // null 使用 batch 的默认设置。
    clip: ?Rect = null,
};

/// 绘制 Rect、Circle、RoundRect、Shape、RightTriangle、Sector 或 Arc。
/// 直角矩形仅填充或仅描边时使用白色纹理，其余使用 SDF 实例。
pub fn drawShape(shape: anytype, option: ShapeOption) void {
    const T = @TypeOf(shape);
    if (T == math.Shape) return switch (shape) {
        inline else => |s| drawShape(s, option),
    };

    std.debug.assert(!flushed);
    var border = option.border orelse LineOption{ .width = 0 };
    std.debug.assert(border.width >= 0);
    if (border.color.a == 0) border.width = 0;
    if (border.width == 0 and option.color.a == 0) return;

    if (T == math.Sector or T == math.Arc) {
        std.debug.assert(shape.radius >= 0);
        if (T == math.Sector) {
            std.debug.assert(shape.innerRadius >= 0);
            std.debug.assert(shape.innerRadius <= shape.radius);
            if (shape.innerRadius == shape.radius) return;
        } else {
            std.debug.assert(shape.width >= 0);
            if (shape.width == 0) return;
            std.debug.assert(shape.width < shape.radius * 2);
        }
        if (shape.sweep == 0) return;
        const halfSweep = @min(@abs(shape.sweep) * 0.5, std.math.pi);
        const halfWidth = if (T == math.Arc) shape.width * 0.5 else 0;
        const outer = shape.radius + halfWidth;
        const profile = if (T == math.Arc) halfWidth else shape.innerRadius;
        return drawSdf(.{
            .mode = if (T == math.Arc) .arc else .sector,
            .position = shape.center,
            .size = .all(2 * outer),
            .radian = shape.start + shape.sweep * 0.5,
            .uvRect = .init(outer, halfSweep, profile, border.width),
            .color = option.color,
            .colorAdd = border.color,
        }, option.clip);
    }

    const rect = switch (T) {
        Rect => shape,
        math.Circle => shape.toRect(),
        math.RoundRect, math.RightTriangle => shape.rect,
        else => @compileError("unsupported batch.drawShape type"),
    };
    if (rect.size.x <= 0 or rect.size.y <= 0) return;
    const half = rect.size.scale(0.5);
    const isTriangle = T == math.RightTriangle;
    const profile: f32 = switch (T) {
        math.RightTriangle => @floatFromInt(@backingInt(shape.corner)),
        Rect => 0,
        else => shape.radius,
    };
    if (T == math.RoundRect) {
        std.debug.assert(shape.radius >= 0 and shape.radius <= @min(half.x, half.y));
    }
    if (!isTriangle and profile == 0) {
        if (border.width == 0) {
            const paint = RectOption{ .color = option.color, .clip = option.clip };
            return drawImageRect(whiteImage, rect, paint);
        }
        // 空心矩形只提交四条边，避免整个内部区域执行片元着色器。
        if (option.color.a == 0) return drawRectEdges(rect, border, option.clip);
    }

    drawSdf(.{
        .mode = if (isTriangle) .rightTriangle else .box,
        .position = rect.center(),
        .size = rect.size,
        .uvRect = .init(half.x, half.y, profile, border.width),
        .color = option.color,
        .colorAdd = border.color,
    }, option.clip);
}

// 保留局部裁剪边界，重放时由顶点着色器按最终像素比例外扩。
fn drawSdf(instance: Vertex, bounds: ?Rect) void {
    var vertex = instance;
    if (bounds) |clip| {
        if (clip.size.x <= 0 or clip.size.y <= 0) return;
        const center = vertex.position;
        vertex.layer = 1;
        vertex.pivot = clip.min.sub(center);
        vertex.skew = clip.max().sub(center);
    }
    ensureDraw(whiteImage.view);
    graphics.vertex.append(vertex);
}

/// 默认保持切片共边。显式指定 .position 时各切片独立对齐，可能产生缝隙。
pub fn drawNine(nine: graphics.NineImage, rect: Rect, option: RectOption) void {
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
    var paint = option;
    paint.snap = option.snap orelse sharedEdgeSnap();

    for (0..3) |row| {
        for (0..3) |col| {
            const dstMin = Vector2.xy(dst[col].x, dst[row].y);
            const dstMax = Vector2.xy(dst[col + 1].x, dst[row + 1].y);
            const size = dstMax.sub(dstMin);
            const srcMin = Vector2.xy(src[col].x, src[row].y);
            const srcMax = Vector2.xy(src[col + 1].x, src[row + 1].y);
            const image = nine.image.sub(.fromMax(srcMin, srcMax));
            const dest = Rect.init(rect.min.add(dstMin), size);
            drawImageRect(image, dest, paint);
        }
    }
}

/// 按轴对齐目标矩形绘制图片，clip 与 rect 使用同一源坐标系。
pub fn drawImageRect(image: Image, rect: Rect, option: RectOption) void {
    if (rect.size.x <= 0 or rect.size.y <= 0) return;
    var part = graphics.Clipped{ .image = image, .rect = rect };
    if (option.clip) |clip| part = image.clipTo(rect, clip) orelse return;

    drawImage(part.image, part.rect.min, .{
        .size = part.rect.size,
        .color = option.color,
        .colorScale = option.colorScale,
        .colorAdd = option.colorAdd,
        .additive = option.additive,
        .snap = option.snap,
    });
}

pub const QuadOption = struct {
    colors: graphics.Quad.Colors = .{},
    colorScale: f32 = 1,
    /// 默认 .alpha 流水线下保留纹理 RGB，按顶点 Alpha 控制加法强度。
    /// 目标 Alpha 保持不变，可与普通四边形合批。
    additive: bool = false,
    snap: ?graphics.Snap = null,
};

/// 将裁边后的有效像素映射到凸四边形，沿右上到左下的对角线分成两个三角形。
/// 源像素区域的起止坐标须在 [0, 65536) 内，按 1/256 像素四舍五入。
/// .position 按 .vertex 处理以保持共边。无纹理渐变可传入 getWhiteImage()。
pub fn drawQuad(image: Image, quad: graphics.Quad, option: QuadOption) void {
    std.debug.assert(!flushed);
    var vertex = Vertex.fromQuad(image, quad, option.colors) orelse return;
    const snap = option.snap orelse defaultSnap;
    vertex.colorScale = encodeColorScale(option.colorScale);
    vertex.flags.additive = option.additive;
    vertex.flags.snap = if (snap == .position) .vertex else snap;
    ensureDraw(image.view);
    graphics.vertex.append(vertex);
}

fn encodeColorScale(scale: f32) u8 {
    const value = scale * Vertex.scaleUnit + 0.5;
    return @intFromFloat(std.math.clamp(value, 0, 255));
}

/// 使用当前批次的相机绘制图片。
pub fn drawImage(image: Image, pos: Vector2, option: Option) void {
    drawCamera(image, pos, null, option);
}

/// 使用指定相机绘制单张图片，不切换批次相机。null 表示使用当前批次坐标。
pub fn drawCamera(image: Image, pos: Vector2, cam: ?Camera, option: Option) void {
    std.debug.assert(!flushed);
    const size = option.size orelse image.size;
    const position = pos.add(option.offset);
    // 中心使用缩放前的尺寸，改变 scale 时保持位置不变。
    const center = position.add(size.mul(option.pivot.sub(option.anchor)));
    var vertex = Vertex{
        .position = center,
        .layer = image.layer,
        .flags = .{
            .filter = image.filter,
            .snap = option.snap orelse defaultSnap,
            .additive = option.additive,
        },
        .colorScale = encodeColorScale(option.colorScale),
        .radian = option.radian,
        .size = size.mul(option.scale),
        .pivot = option.pivot,
        .uvRect = image.uvFlip(option.flip),
        .color = option.color,
        .colorAdd = option.colorAdd,
        .skew = option.skew,
    };
    if (cam) |source| {
        const active = alignCamera(source);
        const target = alignCamera(viewState.camera);
        const scale = active.scale.div(target.scale);
        vertex.position = center.sub(active.position).mul(scale).add(target.position);

        if (scale.x == scale.y or (option.radian == 0 and option.skew.equal(.zero))) {
            vertex.size = vertex.size.mul(scale);
        } else {
            // 非等比补偿要作用于旋转和斜切后的两条局部轴。
            const angleX = option.radian + option.skew.y;
            const angleY = option.radian - option.skew.x;
            const axisX = Vector2.fromRadians(angleX).mul(scale);
            const axisY = Vector2.xy(-@sin(angleY), @cos(angleY)).mul(scale);
            vertex.size = vertex.size.mul(.xy(axisX.length(), axisY.length()));
            // 旋转已并入轴方向，skew.x 从正 Y 轴向正 X 轴计量。
            vertex.radian = 0;
            vertex.skew = .xy(std.math.atan2(axisY.x, axisY.y), axisX.atan2());
        }
    }
    if (options.trim and image.isValid()) {
        // 只跳过裁剪后没有像素的空帧，缩放为零时仍保留顶点。
        if (vertex.uvRect.z == 0 or vertex.uvRect.w == 0) return;
        vertex.applyTrim(image);
    }
    ensureDraw(image.view);
    graphics.vertex.append(vertex);
}

/// 执行已记录的命令。末尾的绘制通道保持开放，供外部绘制。复制后无活动通道。
pub fn flush() void {
    endDrawCommand();

    // 在渲染通道开始前提交图片和顶点。
    graphics.upload.flush();
    const buffer = graphics.vertex.upload();

    var pipeline: sk.gfx.Pipeline = .{}; // 当前渲染通道已绑定的流水线。
    var flipY = false;
    var viewport: math.Rect = undefined;
    var scissor: math.Rect = undefined;
    var uniforms: [sk.gfx.max_uniformblock_bindslots]sk.gfx.Range = undefined;
    for (commands.items) |*cmd| {
        std.debug.assert(activePass or cmd.* == .target or cmd.* == .copyImage);
        switch (cmd.*) {
            .target => |target| {
                endPass();
                flipY = target.pass.target != null and
                    !sk.gfx.queryFeatures().origin_top_left;
                viewport = beginPass(target.clearColor, target.pass);
                scissor = viewport;
                pipeline = .{};
                activePass = true;
            },
            .copyImage => |copy| {
                endPass();
                sk.gfx.copyImageToImage(copy);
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
    std.debug.assert(commands.items.len != 0);

    if (!flushed) flush();
    endPass();
    sk.gfx.commit();
    commandPeak = @max(commandPeak, commands.items.len);
    camera.drawing = false;
}

fn endPass() void {
    if (activePass) {
        sk.gfx.endPass();
        activePass = false;
    }
}

fn beginPass(clearColor: ?Color, renderPass: RenderPass) math.Rect {
    const start = sk.time.now();
    defer if (renderPass.target == null) {
        beginPassCost = sk.time.since(start);
    };
    var action = sk.gfx.PassAction{};
    if (clearColor) |color| {
        const c = color.toPremultipliedFloat();
        action.colors[0] = .{
            .load_action = .CLEAR,
            .clear_value = .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a },
        };
    } else {
        action.colors[0] = .{ .load_action = .LOAD };
    }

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
        bindings.samplers[0] = graphics.sampler.nearest;
        bindings.samplers[1] = graphics.sampler.linear;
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
