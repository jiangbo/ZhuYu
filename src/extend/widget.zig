//! 控件设计原则
//!
//! - 使用值类型。控件自身不持有需要释放的资源，无需 deinit。
//! - 支持按值拷贝。避免自引用指针，允许从 ZON 模板直接复制出运行时实例。
//!   拷贝后切片仍引用原数据，调用方须保证数据在使用期间有效。
//! - 可嵌入控件使用局部坐标。宿主向 update 和 draw 传入同一个 origin: Vector2，
//!   让命中检测与绘制共用同一坐标系。顶层 Menu 使用自身的 position 作为原点。
//! - 控件使用宿主当前的相机绘制，不自行切换相机。宿主负责设置相机，
//!   确保输入坐标与绘制坐标一致。
//! - 控件默认沿用当前批次状态，优先局部裁剪，避免隐式打断合批。
//!   宿主决定自绘内容的裁剪策略。控件自身确需切换状态时，在绘制结束前恢复。
//! - 控件应允许随时中断 update。跳过一帧或多帧后恢复更新时，控件应自动
//!   取消中断前的按压和拖拽，避免将后续松手识别为点击或放置。
//! - 本帧未调用 update 也可调用 draw。控件应保留选中项等持久状态，
//!   只显示本帧有效的悬停、按压和拖拽反馈。
//! - 切换界面无需调用 reset。仅在需要重置持久状态或主动取消交互时使用。
//!
//! 不要复制正在捕获触点的控件来创建独立实例。TextInput 通过地址识别焦点，
//! 聚焦期间须保持地址稳定，移动或销毁前先调用 blur。
//!
//! 坐标命名与转换
//!
//! - position 表示控件在所属坐标系中的位置。
//! - origin 表示局部坐标系的原点在窗口逻辑坐标系中的位置。
//! - offset 表示相对于基准位置的位移，如拖动距离或按钮按下时的视觉偏移。
//!
//! 绘制时用 origin.add(position) 得到窗口位置，
//! 命中检测时用 mouse.pos.sub(origin) 得到鼠标的局部位置。

const std = @import("std");
const zhu = @import("../zhu.zig");

const Binding = zhu.input.Binding;
const touch = zhu.touch;
const camera = zhu.camera;
const batch = zhu.batch;
const text = zhu.text;
const Vector2 = zhu.Vector2;
const Rect = zhu.Rect;
const Color = zhu.Color;

/// 控件默认配色，供宿主绘制窗口和自定义内容时共用。
pub const palette = struct {
    pub const background = Color.rgb(15, 23, 42);
    pub const panel = Color.rgb(30, 41, 59);
    pub const control = Color.rgb(51, 65, 85);
    pub const hover = Color.rgb(71, 85, 105);
    pub const border = Color.rgb(100, 116, 139);
    pub const disabled = Color.rgb(41, 53, 72);

    pub const foreground = Color.rgb(241, 245, 249);
    pub const muted = Color.rgb(148, 163, 184);

    pub const accent = Color.rgb(45, 212, 191);
    pub const accentHover = Color.rgb(94, 234, 212);
    pub const accentPressed = Color.rgb(20, 184, 166);
};

/// 界面向宿主发出的关闭请求。返回 ?Close 时，null 表示本帧没有请求。
pub const Close = enum { close };

/// 指针点击和导航输入的触发时机。
pub const Trigger = enum { press, release };

/// 控件共用的背景、图片和内边框。图片可取图集子区域或九宫格。
pub const Paint = struct {
    background: ?Color = null, // 绘制在图片下方的纯色填充。
    image: ?zhu.Image.Ref = null,
    color: Color = .white, // 图片乘色，不影响背景。
    source: ?Rect = null,
    patch: ?zhu.NineImage.Patch = null,
    border: ?batch.LineOption = null,

    /// clip 与 shape 使用同一源坐标系。
    pub fn draw(self: Paint, shape: zhu.Shape, clip: ?Rect) void {
        const rect = shape.toRect();
        if (rect.size.x <= 0 or rect.size.y <= 0) return;
        var fill = self.background;
        if (zhu.Image.fromRef(self.image)) |image| {
            if (self.background) |color| {
                batch.drawShape(shape, .{ .color = color, .clip = clip });
            }
            const part = if (self.source) |source| image.sub(source) else image;
            const option = batch.RectOption{ .color = self.color, .clip = clip };
            if (self.patch) |patch| {
                batch.drawNine(.init(part, patch), rect, option);
            } else {
                batch.drawImageRect(part, rect, option);
            }
            fill = null;
        }
        // 纯色填充与描边一起绘制；有图片时仅在最上层绘制边框。
        if (fill == null and self.border == null) return;
        batch.drawShape(shape, .{
            .color = fill orelse .all(0),
            .border = self.border,
            .clip = clip,
        });
    }
};

/// 面板左上角相对调用方提供的原点定位，独立绘制时传入 .zero。
pub const Panel = struct {
    position: Vector2 = .zero,
    size: Vector2 = .zero,
    paint: Paint = .{},
    radius: f32 = 0,

    /// 使用默认背景和圆角，空配置仍为透明面板。
    pub fn init(size: Vector2) Panel {
        return .{
            .size = size,
            .paint = .{ .background = palette.panel },
            .radius = 16,
        };
    }

    pub fn rect(self: Panel, origin: Vector2) Rect {
        return .init(origin.add(self.position), self.size);
    }

    pub fn draw(self: Panel, origin: Vector2) void {
        self.paint.draw(rectShape(self.rect(origin), self.radius), null);
    }
};

/// 文字位置相对调用方提供的原点，独立绘制时传入 .zero。
pub const Label = struct {
    text: text.Ref = .empty,
    position: Vector2 = .zero,
    option: text.Option = .{ .anchor = .center },

    pub fn draw(self: Label, origin: Vector2) void {
        self.drawText(self.text.toText(), origin);
    }

    /// 仅本次绘制使用传入的文字。
    pub fn drawText(self: Label, value: []const u8, origin: Vector2) void {
        text.draw(value, origin.add(self.position), self.option);
    }

    pub fn drawFmt(
        self: Label,
        comptime fmt: []const u8,
        args: anytype,
        origin: Vector2,
    ) void {
        text.drawFmt(fmt, args, origin.add(self.position), self.option);
    }

    pub fn drawNamed(
        self: Label,
        template: []const u8,
        args: anytype,
        origin: Vector2,
    ) void {
        text.drawNamed(template, args, origin.add(self.position), self.option);
    }

    pub fn drawI18n(self: Label, name: zhu.i18n.Name, origin: Vector2) void {
        text.drawI18n(name, origin.add(self.position), self.option);
    }

    pub fn drawI18nNamed(
        self: Label,
        name: zhu.i18n.Name,
        args: anytype,
        origin: Vector2,
    ) void {
        text.drawI18nNamed(name, args, origin.add(self.position), self.option);
    }
};

// 仅在扣回内边距会缩小内容区时向上补一个浮点间隔。
fn padded(content: Vector2, padding: Vector2) Vector2 {
    const inset = padding.scale(2);
    var outer = content.add(inset);
    const inner = outer.sub(inset);
    const infinity = std.math.inf(f32);
    if (inner.x < content.x) outer.x = std.math.nextAfter(f32, outer.x, infinity);
    if (inner.y < content.y) outer.y = std.math.nextAfter(f32, outer.y, infinity);
    return outer;
}

/// 只读文本面板。position 相对调用方提供的原点，size 包含内边距。
pub const TextPanel = struct {
    position: Vector2 = .zero,
    size: Vector2,
    paint: Paint = .{},
    padding: Vector2 = .zero,
    spacing: f32 = 0, // 段间距，自动换行时仍使用字体行高。
    option: text.Option = .{}, // 单段文字样式。

    /// 按面板内宽换行，返回包含内边距的内容尺寸，不受面板高度限制。
    pub fn measure(self: TextPanel, value: []const u8) Vector2 {
        return self.measureLines(&.{.{ .text = value, .option = self.option }});
    }

    pub fn measureLines(self: TextPanel, lines: text.Lines) Vector2 {
        const width = self.size.x - self.padding.x * 2;
        std.debug.assert(width >= 0);
        const size = text.measureLines(lines, .{
            .spacing = self.spacing,
            .max = width,
        });
        return padded(size, self.padding);
    }

    /// 单段文字按 option.anchor 在内容区内对齐。
    pub fn draw(self: TextPanel, value: []const u8, origin: Vector2) void {
        const area = self.drawPanel(origin) orelse return;
        if (area.size.y < text.lineHeight(self.option)) return;
        _ = text.drawIn(value, area, self.option);
    }

    /// 各段使用自己的样式和水平对齐，从上往下绘制到最后一个完整行。
    pub fn drawLines(self: TextPanel, lines: text.Lines, origin: Vector2) void {
        const area = self.drawPanel(origin) orelse return;
        text.drawLinesIn(lines, area, .{ .spacing = self.spacing });
    }

    fn drawPanel(self: TextPanel, origin: Vector2) ?Rect {
        const rect = Rect.init(origin.add(self.position), self.size);
        const area = rect.pad(self.padding);
        std.debug.assert(area.size.x >= 0 and area.size.y >= 0);
        self.paint.draw(.{ .rect = rect }, null);
        if (area.size.x == 0 or area.size.y == 0) return null;
        return area;
    }
};

/// 管理画面淡出和淡入；遮罩绘制使用调用方的相机和渲染目标。
pub const Fade = struct {
    pub const Event = enum { covered, clear };
    const State = enum { clear, out, covered, in };

    timer: zhu.Timer,
    state: State = .clear,

    pub fn init(duration: f32) Fade {
        std.debug.assert(duration > 0);
        return .{ .timer = .init(duration) };
    }

    /// 从透明开始，完成后保持完全遮挡。
    pub fn fadeOut(self: *Fade) void {
        self.state = .out;
        self.timer.restart();
    }

    /// 从完全遮挡开始，完成后保持透明。
    pub fn fadeIn(self: *Fade) void {
        self.state = .in;
        self.timer.restart();
    }

    /// 每次完成只返回一次事件，不自动进入下一阶段。
    pub fn update(self: *Fade, delta: f32) ?Event {
        switch (self.state) {
            .clear, .covered => return null,
            .out, .in => {},
        }
        if (self.timer.updateRunning(delta)) return null;
        const event: Event = if (self.state == .out) .covered else .clear;
        self.state = if (event == .covered) .covered else .clear;
        return event;
    }

    /// 完全透明时为 false，淡出、完全遮挡和淡入期间均为 true。
    pub fn active(self: Fade) bool {
        return self.state != .clear;
    }

    /// 淡出完成后保持为 true，开始淡入时立即变为 false。
    pub fn covered(self: Fade) bool {
        return self.state == .covered;
    }

    /// 返回遮罩不透明度，可用于绘制遮罩或计算图片的可见程度。
    pub fn alpha(self: Fade) f32 {
        return switch (self.state) {
            .clear => 0,
            .out => self.timer.progress(),
            .covered => 1,
            .in => 1 - self.timer.progress(),
        };
    }

    pub fn draw(self: Fade, rect: Rect, color: Color) void {
        const opacity = self.alpha();
        if (opacity == 0) return;
        batch.drawShape(rect, .{ .color = color.scaleAlpha(opacity) });
    }
};

/// 独立的可点击按钮。
pub const Button = struct {
    pub const State = enum {
        normal,
        hover,
        selected,
        selectedHover,
        pressed,
        disabled,
    };
    pub const StateStyle = struct {
        paint: Paint = .{},
        text: text.Option = .{},
        offset: Vector2 = .zero, // 背景和文字一起移动，命中区域不变。
        padding: f32 = 0, // 仅调整背景和图片，正数内缩，负数外扩。

        /// shape 已包含控件原点，绘制时再应用状态偏移。
        pub fn draw(self: StateStyle, shape: zhu.Shape, label: text.Ref) void {
            self.drawImage(shape);
            self.drawText(shape, label.toText());
        }

        pub fn drawImage(self: StateStyle, shape: zhu.Shape) void {
            self.paint.draw(shape.pad(self.padding).offset(self.offset), null);
        }

        /// 文字按 anchor 在按钮包围矩形内对齐，默认居中。
        pub fn drawText(self: StateStyle, shape: zhu.Shape, value: []const u8) void {
            if (value.len == 0) return;
            var option = self.text;
            const rect = shape.toRect();
            const anchor = option.anchor orelse Vector2.center;
            option.anchor = anchor;
            const position = rect.min.add(rect.size.mul(anchor)).add(self.offset);
            if (option.overflow == .ellipsis) {
                option.max = @min(option.max, rect.size.x);
            }
            text.draw(value, position, option);
        }
    };

    /// 普通状态直接使用基础样式。其他状态缺省时整套回退：
    /// selectedHover → selected → hover → normal
    /// pressed → hover → normal
    /// disabled → normal
    pub const Style = struct {
        paint: Paint = .{},
        text: text.Option = .{},
        padding: f32 = 0, // 所有状态共用的背景和图片内缩量。
        hover: ?Variant = null,
        selected: ?Variant = null,
        selectedHover: ?Variant = null,
        pressed: ?Variant = null,
        disabled: ?Variant = null,

        /// 选定状态后只覆盖基础样式，不继承其他状态的字段。
        pub const Variant = struct {
            /// null 使用 Style.paint，空 Paint 不绘制。
            paint: ?Paint = null,
            textColor: ?Color = null,
            offset: Vector2 = .zero,
        };

        pub const default: Style = .{
            .paint = .{ .background = palette.control },
            .text = .{ .color = palette.foreground },
            .hover = .{ .paint = .{ .background = palette.hover } },
            .selected = .{
                .paint = .{ .background = palette.accent },
                .textColor = palette.background,
            },
            .selectedHover = .{
                .paint = .{ .background = palette.accentHover },
                .textColor = palette.background,
            },
            .pressed = .{
                .paint = .{ .background = palette.accentPressed },
                .textColor = palette.background,
            },
            .disabled = .{
                .paint = .{ .background = palette.disabled },
                .textColor = palette.muted,
            },
        };

        pub fn get(self: *const Style, state: State) StateStyle {
            const hover: Variant = self.hover orelse .{};
            const selected = self.selected orelse hover;
            const variant: Variant = switch (state) {
                .normal => .{},
                .hover => hover,
                .selected => selected,
                .selectedHover => self.selectedHover orelse selected,
                .pressed => self.pressed orelse hover,
                .disabled => self.disabled orelse .{},
            };
            var option = self.text;
            if (variant.textColor) |color| option.color = color;
            return .{
                .paint = variant.paint orelse self.paint,
                .text = option,
                .offset = variant.offset,
                .padding = self.padding,
            };
        }
    };

    shape: zhu.Shape,
    shortcut: ?Binding = null,
    cursor: zhu.mouse.Style = .pointer,
    trigger: Trigger = .release,
    /// 悬停（含禁用项）或按住时屏蔽后续鼠标输入，包括其他按键和滚轮。
    blockMouse: bool = true,
    label: text.Ref = .empty,
    /// 供调用方在悬停时读取，按钮不会自动绘制。
    hint: text.Ref = .empty,
    style: Button.Style = .default,
    /// 鼠标移入时播放，点击触发时优先播放点击音效。
    hoverSound: ?zhu.audio.Ref = null,
    clickSound: ?zhu.audio.Ref = null,
    /// 由调用方控制选中样式，点击不会改变选中状态。
    selected: bool = false,
    /// 禁用时拦截指针输入，取消按压并使用禁用样式。
    disabled: bool = false,
    click: Click = .{},
    hoverFrame: ?u64 = null,

    pub const Option = struct {
        /// null 自行捕获，传入 Scroll.Content.press 时由滚动区管理触点。
        press: ?touch.Press = null,
        /// 窗口逻辑坐标中的指针裁剪区，不影响快捷键。
        clip: ?Rect = null,
    };

    /// 处理指针和快捷键，返回本帧是否触发按钮。
    pub fn update(self: *Button, origin: Vector2, option: Option) bool {
        const area = clipped(self.shape, origin, option.clip);
        if (self.disabled) {
            self.click = .{};
            self.hoverFrame = null;
            const over = takeHover(area);
            if (option.press == null) {
                while (touch.captureIn(area) != null) {}
            }
            if (over) {
                zhu.mouse.style(.disabled);
                if (self.blockMouse) zhu.mouse.block();
            }
            return false;
        }

        const clicked = self.click.update(area, .{
            .trigger = self.trigger,
            .press = option.press,
        });
        const previous = self.hoverFrame;
        self.hoverFrame = takeHoverFrame(area, self.cursor);
        const shortcut = if (self.shortcut) |binding| binding.takePressed() else false;
        if (self.blockMouse and (self.hovered() or self.pressed())) zhu.mouse.block();
        if (shortcut or clicked) {
            if (self.clickSound) |sound| zhu.sound.playPath(sound.toPath());
            return true;
        }

        const sound = self.hoverSound orelse return false;
        const frame = self.hoverFrame orelse return false;
        if (previous == frame -% 1 or self.pressed()) return false;
        if (zhu.mouse.moved) zhu.sound.playPath(sound.toPath());
        return false;
    }

    /// 返回按钮本帧是否取得鼠标悬停。
    pub fn hovered(self: Button) bool {
        return self.hoverFrame == zhu.frameCount();
    }

    /// 本帧更新后按钮仍处于有效按压状态。
    pub fn pressed(self: Button) bool {
        return self.click.pressed();
    }

    fn resolveState(input: struct {
        disabled: bool,
        pressed: bool,
        selected: bool,
        hover: bool,
    }) State {
        if (input.disabled) return .disabled;
        if (input.pressed) return .pressed;
        if (input.selected) return if (input.hover) .selectedHover else .selected;
        return if (input.hover) .hover else .normal;
    }

    fn buttonState(self: Button) Button.State {
        return Button.resolveState(.{
            .disabled = self.disabled,
            .pressed = self.pressed(),
            .selected = self.selected,
            .hover = self.hovered(),
        });
    }

    pub fn draw(self: Button, origin: Vector2) void {
        const style = self.style.get(self.buttonState());
        style.draw(self.shape.offset(origin), self.label);
    }
};

fn HitArea(Area: type) type {
    return struct {
        area: Area,
        origin: Vector2,
        clip: ?Rect,

        pub fn contains(self: @This(), point: Vector2) bool {
            if (!insideClip(point, self.clip)) return false;
            return self.area.contains(point.sub(self.origin));
        }
    };
}

fn insideClip(point: Vector2, clip: ?Rect) bool {
    const rect = clip orelse return true;
    const size = rect.size;
    return size.x > 0 and size.y > 0 and rect.contains(point);
}

// 裁剪使用窗口坐标，命中检测使用控件的局部坐标。
fn clipped(area: anytype, origin: Vector2, clip: ?Rect) HitArea(@TypeOf(area)) {
    return .{ .area = area, .origin = origin, .clip = clip };
}

// 先认领悬停，避免切换输入设备后下层控件取得悬停。
fn takeHover(area: anytype) bool {
    return zhu.mouse.takeHover(area) and zhu.input.lastDevice == .mouse;
}

fn takeHoverFrame(area: anytype, style: zhu.mouse.Style) ?u64 {
    if (!takeHover(area)) return null;
    zhu.mouse.style(style);
    return zhu.frameCount();
}

fn clickTriggered(input: touch.Press, trigger: Trigger, inside: bool) bool {
    return switch (trigger) {
        .press => input.began(),
        .release => inside and input.released(),
    };
}

// 捕获可以延续到下一帧，按压反馈只使用本帧的采样。
fn pressedThisFrame(capture: ?touch.Capture) bool {
    const press = capture orelse return false;
    return press.frame == zhu.frameCount() and press.held();
}

/// 跟踪一个区域内的鼠标或触摸点击。
pub const Click = struct {
    pub const Option = struct {
        trigger: Trigger = .release,
        /// null 自行捕获。外部接管时每帧传入同一来源的按压，.none 取消跟踪。
        press: ?touch.Press = null,
    };

    press: union(enum) { none, capture: touch.Capture, frame: u64 } = .none,

    /// 按下位置必须命中区域。滑出或中断更新后取消跟踪。
    pub fn update(self: *Click, area: anytype, option: Option) bool {
        if (option.press) |input| {
            const previous = self.press;
            self.press = .none;
            const frame = zhu.frameCount();
            switch (input.phase) {
                .none => return false,
                .began, .tap => if (!area.contains(input.start)) return false,
                .held, .released => {
                    if (previous != .frame) return false;
                    if (previous.frame +% 1 != frame) return false;
                },
            }
            self.press = .{ .frame = frame };
            return self.apply(input, option.trigger, area.contains(input.pos));
        }

        if (self.press == .capture) {
            if (self.press.capture.update()) |point| {
                if (point.state != .cancelled and area.contains(point.pos)) {
                    // 同帧再次读取已捕获的触点时，不能重复触发按下。
                    if (point.began) return false;
                    return self.apply(point.press(), option.trigger, true);
                }
            }
        }

        // 旧触点失效或滑出后，仍可认领本帧新按下的触点。
        self.press = .none;
        var capture = touch.captureIn(area) orelse return false;
        const input = capture.update().?.press();
        self.press = .{ .capture = capture };
        return self.apply(input, option.trigger, area.contains(input.pos));
    }

    fn apply(self: *Click, input: touch.Press, trigger: Trigger, inside: bool) bool {
        if (!inside or !input.down()) self.press = .none;
        return clickTriggered(input, trigger, inside);
    }

    /// 本帧更新后触点仍按着，且该次点击尚未失效。
    pub fn pressed(self: Click) bool {
        return switch (self.press) {
            .none => false,
            .capture => |capture| pressedThisFrame(capture),
            .frame => |frame| frame == zhu.frameCount(),
        };
    }
};

/// 默认容量为 256 字节的单行输入框。
pub const TextInput = TextInputN(256);

// 不同容量的控件共享窗口的唯一输入法会话，只比较地址。
var activeInput: ?*const anyopaque = null;

const TextInputStyle = struct {
    paint: Paint = .{},
    focusBorder: ?Color = null,
    radius: f32 = 0,
    padding: f32 = 0, // 水平内边距，文字和光标各自垂直居中。
    rightPadding: ?f32 = null,
    option: text.Option = .{},
    cursorHeight: ?f32 = null, // 默认使用文字行高。

    pub const default: TextInputStyle = .{
        .paint = .{
            .background = palette.background,
            .border = .{ .color = palette.border },
        },
        .focusBorder = palette.accent,
        .radius = 8,
        .padding = 12,
        .option = .{ .color = palette.foreground },
    };
};

/// capacity 限制 UTF-8 字节数，maxLength 可另行限制码点数。
/// 需设置 AppOption.ime = true，获得焦点后保持地址稳定，移除前调用 blur。
pub fn TextInputN(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        pub const Style = TextInputStyle;

        rect: Rect,
        style: Style = .default,
        maxLength: ?usize = null, // 码点上限，字节容量由缓冲区决定。
        /// 鼠标左键或触屏在框外按下时失焦，不消费该次按压。
        blurOnOutside: bool = true,

        storage: [capacity]u8 = undefined,
        len: usize = 0,
        click: Click = .{},

        pub fn focused(self: *const Self) bool {
            return activeInput == @as(?*const anyopaque, self);
        }

        pub fn focus(self: *Self) void {
            if (self.focused()) return;
            if (activeInput != null) zhu.window.stopTextInput();
            activeInput = self;
            zhu.window.startTextInput();
        }

        pub fn blur(self: *Self) void {
            if (!self.focused()) return;
            activeInput = null;
            zhu.window.stopTextInput();
        }

        pub fn value(self: *const Self) []const u8 {
            return self.storage[0..self.len];
        }

        /// 设置完整的单行文字，允许传入当前内容的子切片。
        pub fn setValue(self: *Self, str: []const u8) void {
            std.debug.assert(str.len <= capacity);
            std.debug.assert(std.mem.findAny(u8, str, "\x00\r\n") == null);
            const count = std.unicode.utf8CountCodepoints(str) catch unreachable;
            std.debug.assert(count <= (self.maxLength orelse capacity));
            @memmove(self.storage[0..str.len], str);
            self.len = str.len;
        }

        pub fn clear(self: *Self) void {
            self.len = 0;
        }

        /// 本次成功插入或删除过字符时返回 true。结束编辑的按键由调用方处理。
        pub fn update(self: *Self, origin: Vector2) bool {
            // 先处理文字，避免刚获得焦点的输入框接收本帧已有的文字事件。
            const changed = self.updateText();
            const box = self.rect.offset(origin);
            if (self.click.update(box, .{})) self.focus();
            if (self.blurOnOutside and self.focused()) {
                // 也观察其他控件已捕获的按压，避免失焦依赖更新顺序。
                for (touch.points()) |slot| {
                    const point = slot orelse continue;
                    if (!point.began or point.state == .cancelled) continue;
                    if (box.contains(point.startPosition())) continue;
                    self.blur();
                    break;
                }
            }
            return changed;
        }

        fn updateText(self: *Self) bool {
            if (!self.focused()) return false;
            const events = zhu.window.textEvents.items;
            if (events.len == 0) return false;

            var changed = false;
            var count = std.unicode.utf8CountCodepoints(self.value()) catch unreachable;
            for (events) |event| switch (event) {
                .backspace => {
                    if (self.len == 0) continue;
                    self.len -= 1;
                    while (self.len > 0 and self.storage[self.len] & 0xc0 == 0x80) {
                        self.len -= 1;
                    }
                    count -= 1;
                    changed = true;
                },
                .char => |cp| {
                    if (self.maxLength) |max| if (count >= max) continue;
                    const rest = self.storage[self.len..];
                    self.len += text.encodeCodepoint(rest, cp) orelse continue;
                    count += 1;
                    changed = true;
                },
            };
            return changed;
        }

        pub fn draw(self: *const Self, origin: Vector2) void {
            const box = self.rect.offset(origin);
            const style = &self.style;
            const hasFocus = self.focused();
            var paint = style.paint;
            if (hasFocus) {
                if (style.focusBorder) |color| {
                    var border = paint.border orelse batch.LineOption{};
                    border.color = color;
                    paint.border = border;
                }
            }
            paint.draw(rectShape(box, style.radius), null);

            const str = self.value();
            if (str.len == 0 and !hasFocus) return;

            const clip = batch.clipRect(box) orelse return;
            const previous = batch.useScissor(clip);
            defer _ = batch.useScissor(previous);

            var option = style.option;
            option.anchor = null;
            option.max = std.math.floatMax(f32);
            option.count = std.math.maxInt(usize);
            const width = text.measure(str, option).x;
            const right = style.rightPadding orelse @max(1, style.padding);
            const available = box.size.x - style.padding - right;
            const scroll = @max(0, width + option.offset.x - available);
            const lineHeight = text.lineHeight(option);
            const top = (box.size.y - lineHeight) * 0.5;
            const pos = box.min.add(.xy(style.padding - scroll, top));
            text.draw(str, pos, option);
            if (hasFocus) {
                const height = style.cursorHeight orelse lineHeight;
                const cursorTop = (lineHeight - height) * 0.5;
                const end = pos.add(option.offset).add(.xy(width, cursorTop));
                zhu.window.setTextInputRect(.init(end, .xy(1, height)));
                batch.drawLine(end, end.addY(height), .{ .color = option.color });
            }
        }
    };
}

/// 跟踪一次鼠标左键或触摸拖拽，移出起始区域后仍可继续。
pub const Drag = struct {
    pub const Event = enum { held, move, release, drop, cancelled };

    press: ?touch.Capture = null,
    started: bool = false,
    // 最近一次有效采样的逻辑坐标和相对按下点的累计位移，结束后保留。
    position: Vector2 = .zero,
    offset: Vector2 = .zero,

    /// 每帧处理一次拖动，无可用触点时返回 null。
    /// 区域使用逻辑坐标，距离阈值用窗口像素。阈值为 0 时按下即拖动。
    pub fn update(self: *Drag, area: anytype, threshold: f32) ?Event {
        std.debug.assert(threshold >= 0);
        var current = if (self.press) |*press| press.update() else null;
        if (current == null) {
            self.reset();
            self.press = touch.captureIn(area) orelse return null;
            current = self.press.?.update();
        }

        const point = current.?;
        if (point.state == .cancelled) {
            self.reset();
            return .cancelled;
        }

        self.position = point.pos;
        self.offset = self.position.sub(point.startPosition());
        // 使用最远位移，避免漏掉两帧之间移出又返回的动作。
        if (point.maxDistance2 >= threshold * threshold) self.started = true;
        if (point.state == .held) return if (self.started) .move else .held;
        defer self.reset();
        return if (self.started) .drop else .release;
    }

    /// 包含尚未达到阈值的按压阶段。
    pub fn active(self: Drag) bool {
        return if (self.press) |press| press.alive() else false;
    }

    /// 停止跟踪并保留最后一次采样，触点保持捕获直到松开。
    pub fn reset(self: *Drag) void {
        self.* = .{ .position = self.position, .offset = self.offset };
    }
};

pub const ClipOption = struct {
    /// 窗口逻辑坐标中的父裁剪区，已捕获的拖拽可继续。
    clip: ?Rect = null,
};

/// 水平或垂直滑块，支持鼠标左键与触摸拖拽。
pub const Slider = struct {
    pub const Style = struct {
        track: Paint = .{},
        fill: Paint = .{},
        knob: Paint = .{},
        // null 时回退，空 Paint 不绘制。
        // knobPressed 依次回退到 knobHover、knob。
        knobHover: ?Paint = null,
        knobPressed: ?Paint = null,
        trackRadius: f32 = 0,
        knobRadius: f32 = 0,

        pub const default: Style = .{
            .track = .{ .background = palette.control },
            .fill = .{ .background = palette.accent },
            .knob = .{ .background = palette.foreground },
            .knobHover = .{ .background = palette.accentHover },
            .knobPressed = .{ .background = palette.accentPressed },
            .trackRadius = 5,
            .knobRadius = std.math.floatMax(f32), // 按手柄短边取最大圆角。
        };
    };

    // 轨道使用局部坐标，滑动方向上的长度必须大于手柄。
    rect: Rect,
    value: f32 = 0, // 当前比例，位于 [0, 1] 之间。
    step: f32 = 0, // 比例步长，0 表示连续滑动，两个端点始终可选。
    axis: zhu.Axis = .horizontal,
    knobSize: ?Vector2 = null, // 缺省按轨道短边生成正方形手柄。
    style: Style = .default,
    drag: Drag = .{},
    dragOrigin: f32 = 0, // 按下时对应的手柄中心坐标。
    hoverFrame: ?u64 = null,

    /// point 使用与轨道相同的局部坐标。
    pub fn contains(self: Slider, point: Vector2) bool {
        return self.rect.contains(point) or self.knobRect().contains(point);
    }

    /// 更新拖拽与悬停，返回本帧数值是否变化。
    pub fn update(self: *Slider, origin: Vector2, option: ClipOption) bool {
        std.debug.assert(std.math.isFinite(self.step) and self.step >= 0);
        const area = clipped(self, origin, option.clip);
        defer self.hoverFrame = takeHoverFrame(area, .grab);
        const active = self.drag.active();
        const knob = self.knobRect();
        const event = self.drag.update(area, 0) orelse return false;
        if (event == .cancelled) return false;
        if (event == .move) zhu.mouse.style(.grabbing);
        if (!active) {
            const start = self.drag.position.sub(self.drag.offset).sub(origin);
            const center = if (knob.contains(start)) knob.center() else start;
            self.dragOrigin = center.axis(self.axis);
        }
        const position = self.dragOrigin + self.drag.offset.axis(self.axis);
        if (position == knob.center().axis(self.axis)) return false;
        const next = self.valueAt(position);
        if (next == self.value) return false;
        self.value = next;
        return true;
    }

    /// 返回滑块本帧是否取得鼠标悬停。
    pub fn hovered(self: Slider) bool {
        return self.hoverFrame == zhu.frameCount();
    }

    /// 返回滑块手柄的局部矩形。
    pub fn knobRect(self: Slider) Rect {
        std.debug.assert(self.value >= 0 and self.value <= 1);
        const size = self.resolveKnobSize();
        const t = self.value;
        const travel = self.rect.size.sub(size);
        const pos = switch (self.axis) {
            .horizontal => Vector2.xy(
                self.rect.min.x + travel.x * t,
                self.rect.min.y + (self.rect.size.y - size.y) * 0.5,
            ),
            .vertical => Vector2.xy(
                self.rect.min.x + (self.rect.size.x - size.x) * 0.5,
                self.rect.min.y + travel.y * (1 - t),
            ),
        };
        return .init(pos, size);
    }

    /// 绘制轨道、填充进度和滑块手柄。
    pub fn draw(self: Slider, origin: Vector2) void {
        const knob = self.knobRect();
        const shape = rectShape(self.rect.offset(origin), self.style.trackRadius);
        self.style.track.draw(shape, null);

        if (self.value > 0) {
            const fill = switch (self.axis) {
                .horizontal => Rect.init(
                    self.rect.min,
                    .xy(knob.center().x - self.rect.min.x, self.rect.size.y),
                ),
                .vertical => blk: {
                    const top = knob.center().y;
                    const height = self.rect.max().y - top;
                    break :blk Rect.init(
                        .xy(self.rect.min.x, top),
                        .xy(self.rect.size.x, height),
                    );
                },
            };
            // 按完整轨道绘制前景，裁剪到手柄中心。
            self.style.fill.draw(shape, fill.offset(origin));
        }

        const style = self.style;
        const hoverPaint = style.knobHover orelse style.knob;
        const pressed = pressedThisFrame(self.drag.press);
        const paint = if (pressed) style.knobPressed orelse hoverPaint //
        else if (self.hovered()) hoverPaint else style.knob;
        paint.draw(rectShape(knob.offset(origin), style.knobRadius), null);
    }

    fn resolveKnobSize(self: Slider) Vector2 {
        const short = @min(self.rect.size.x, self.rect.size.y);
        const size = self.knobSize orelse Vector2.all(short);
        std.debug.assert(size.x > 0 and size.y > 0);
        std.debug.assert(self.rect.size.axis(self.axis) > size.axis(self.axis));
        return size;
    }

    fn valueAt(self: Slider, position: f32) f32 {
        const size = self.resolveKnobSize();
        const span = self.rect.size.sub(size).axis(self.axis);
        const start = self.rect.min.axis(self.axis) + size.axis(self.axis) * 0.5;
        const distance = (position - start) / span;
        const t = switch (self.axis) {
            .horizontal => distance,
            .vertical => 1 - distance,
        };
        if (t <= 0) return 0;
        if (t >= 1) return 1;
        if (self.step == 0) return t;
        const step: f64 = self.step;
        const snapped: f32 = @floatCast(@round(@as(f64, t) / step) * step);
        return if (1 - t <= @abs(snapped - t)) 1 else snapped;
    }
};

fn rectShape(rect: Rect, radius: f32) zhu.Shape {
    if (radius == 0) return .{ .rect = rect };
    const clamped = @min(radius, @min(rect.size.x, rect.size.y) * 0.5);
    return .{ .roundRect = .init(rect, clamped) };
}

/// 单轴滚动区域，支持鼠标滚轮、鼠标与触摸拖拽。
/// rect 和 bar.track 共用原点，按压位置和输入裁剪区使用窗口坐标。
/// 宿主用 contentOrigin 定位内容，按需用 batch.clipRect(rect.offset(origin)) 求交。
pub const Scroll = struct {
    pub const Bar = struct {
        pub const Style = struct {
            track: Paint = .{},
            thumb: Paint = .{},
            // null 时回退，空 Paint 不绘制。
            // thumbPressed 依次回退到 thumbHover、thumb。
            thumbHover: ?Paint = null,
            thumbPressed: ?Paint = null,
            radius: f32 = 0,

            pub const default: Style = .{
                .track = .{ .background = palette.background },
                .thumb = .{ .background = palette.border },
                .thumbHover = .{ .background = palette.accentHover },
                .thumbPressed = .{ .background = palette.accentPressed },
                .radius = 5,
            };
        };

        track: Rect,
        minLen: f32 = 24,
        style: Style = .default,
    };

    const DragTrack = struct { track: Rect, thumb: Rect, travel: f32 };

    rect: Rect,
    content: f32 = 0, // 内容总长度，不超过可视长度时不可滚动。
    offset: f32 = 0, // 当前滚动偏移，位于 [0, maxOffset()]。
    axis: zhu.Axis = .vertical,
    bar: ?Bar = null, // 配置后支持拖动滑块与点击轨道跳转。
    wheelStep: f32 = 32, // 滚轮每格滚动的逻辑单位。
    threshold: f32 = 6, // 启动滚动的距离，单位为窗口像素。
    drag: Drag = .{},
    dragOrigin: f32 = 0, // 按下时的初始滚动偏移。
    dragBar: bool = false, // 当前拖拽是否作用于滚动条。
    barHoverFrame: ?u64 = null,

    /// 本帧更新后的内容坐标和输入。仅供本帧子控件更新使用。
    pub const Content = struct {
        origin: Vector2,
        /// 子控件的输入裁剪区，完全不可见时为零面积矩形。
        clip: Rect,
        press: touch.Press,
        scrolled: bool,

        pub fn button(self: Content) Button.Option {
            return .{ .press = self.press, .clip = self.clip };
        }

        pub fn group(self: Content, nav: ?Nav) ButtonGroup.Option {
            return .{ .press = self.press, .clip = self.clip, .nav = nav };
        }
    };

    pub fn maxOffset(self: Scroll) f32 {
        std.debug.assert(self.content >= 0);
        return @max(0, self.content - self.rect.size.axis(self.axis));
    }

    /// 沿滚动轴以最小位移显示相对内容起点的矩形。
    /// 目标大于视口时，尽量让目标覆盖视口。
    pub fn reveal(self: *Scroll, local: Rect) void {
        const start = local.min.axis(self.axis);
        const end = local.max().axis(self.axis);
        const length = self.rect.size.axis(self.axis);
        const limit = end - length;
        const min = @min(start, limit);
        const max = @max(start, limit);
        const offset = std.math.clamp(self.offset, min, max);
        self.offset = std.math.clamp(offset, 0, self.maxOffset());
    }

    /// 处理拖拽、点击和滚轮，scrolled 表示滚动偏移是否变化。
    /// 独立认领触点的子控件先更新，使用返回值的子控件后更新。
    pub fn update(self: *Scroll, origin: Vector2, option: ClipOption) Content {
        const before = self.offset;
        const max = self.maxOffset();
        self.offset = std.math.clamp(before, 0, max);
        const press = self.updateDrag(origin, max, option.clip);

        const mouse = zhu.mouse;
        const local = mouse.pos.sub(origin);
        if (max > 0 and !self.drag.active() and mouse.scrollY != 0) {
            const onBar = if (self.bar) |bar| bar.track.contains(local) else false;
            const onScroll = onBar or self.rect.contains(local);
            if (onScroll and insideClip(mouse.pos, option.clip)) {
                self.offset -= mouse.takeScrollY() * self.wheelStep;
            }
        }
        self.offset = std.math.clamp(self.offset, 0, max);
        self.barHoverFrame = null;
        if (self.barRect()) |thumb| {
            const area = clipped(self.bar.?.track, origin, option.clip);
            if (takeHover(area) and thumb.contains(local)) {
                mouse.style(.grab);
                self.barHoverFrame = zhu.frameCount();
            }
        }
        var area = self.rect.offset(origin);
        if (option.clip) |parent| {
            area = area.overlap(parent) orelse .zero;
        }
        return .{
            .origin = self.contentOrigin(origin),
            .clip = area,
            .press = press,
            .scrolled = self.offset != before,
        };
    }

    fn dragTrack(self: Scroll) ?DragTrack {
        const bar = self.bar orelse return null;
        const thumb = self.barRect() orelse return null;
        const travel = bar.track.size.sub(thumb.size).axis(self.axis);
        if (travel <= 0) return null;
        return .{ .track = bar.track, .thumb = thumb, .travel = travel };
    }

    fn updateDrag(self: *Scroll, origin: Vector2, max: f32, clip: ?Rect) touch.Press {
        const bar = self.dragTrack();
        const starting = !self.drag.active() or (self.dragBar and bar == null);
        if (starting) {
            self.drag.reset();
            // 有可拖动的轨道时，先让它认领按下的触点。
            const barPress = if (bar) |b|
                touch.captureIn(clipped(b.track, origin, clip))
            else
                null;
            self.drag.press = barPress;
            self.dragBar = barPress != null;
            self.dragOrigin = self.offset;
        }

        const onBar = self.dragBar;
        const rect = if (onBar) bar.?.track else self.rect;
        const area = clipped(rect, origin, clip);
        const threshold = if (onBar) 0 else self.threshold;
        const event = self.drag.update(area, threshold) orelse return .{};
        self.dragBar = onBar and self.drag.active();

        if (event == .held or event == .release) {
            const pos = self.drag.position;
            if (!area.contains(pos)) return .{};
            return .{
                .phase = touch.Press.phaseOf(starting, event == .release),
                .start = pos.sub(self.drag.offset),
                .pos = pos,
            };
        }
        if (event == .cancelled) return .{};

        if (event == .move) zhu.mouse.style(.grabbing);
        const delta = self.drag.offset.axis(self.axis);
        if (!onBar) {
            self.offset = self.dragOrigin - delta;
            return .{};
        }
        const geometry = bar.?;
        const start = self.drag.position.sub(self.drag.offset).sub(origin);
        if (starting and !geometry.thumb.contains(start)) {
            const pos = start.sub(geometry.track.min).axis(self.axis);
            const center = geometry.thumb.size.axis(self.axis) * 0.5;
            const ratio = std.math.clamp((pos - center) / geometry.travel, 0, 1);
            self.dragOrigin = ratio * max;
        }
        self.offset = self.dragOrigin + delta * (max / geometry.travel);
        return .{};
    }

    /// 返回滚动后的内容原点，供子控件更新和绘制使用。
    pub fn contentOrigin(self: Scroll, origin: Vector2) Vector2 {
        const pos = origin.add(self.rect.min);
        return switch (self.axis) {
            .horizontal => pos.addX(-self.offset),
            .vertical => pos.addY(-self.offset),
        };
    }

    /// 将相对内容起点的矩形换算为当前视口逻辑坐标。
    pub fn itemRect(self: Scroll, origin: Vector2, local: Rect) Rect {
        return local.offset(self.contentOrigin(origin));
    }

    /// 返回滚动条滑块的局部矩形，未配置或不可滚动时返回 null。
    pub fn barRect(self: Scroll) ?Rect {
        const bar = self.bar orelse return null;
        const max = self.maxOffset();
        if (max == 0) return null;
        const viewLen = self.rect.size.axis(self.axis);
        const trackLen = bar.track.size.axis(self.axis);
        const ratioLen = trackLen * (viewLen / self.content);
        const len = std.math.clamp(ratioLen, @min(bar.minLen, trackLen), trackLen);
        const shift = (trackLen - len) * (self.offset / max);
        return switch (self.axis) {
            .horizontal => .init(bar.track.min.addX(shift), .xy(len, bar.track.size.y)),
            .vertical => .init(bar.track.min.addY(shift), .xy(bar.track.size.x, len)),
        };
    }

    /// 绘制已配置的滚动条轨道与滑块，未配置或不可滚动时不绘制。
    pub fn drawBar(self: Scroll, origin: Vector2) void {
        const bar = self.bar orelse return;
        const thumb = self.barRect() orelse return;
        const style = bar.style;
        style.track.draw(rectShape(bar.track.offset(origin), style.radius), null);
        const hovered = self.barHoverFrame == zhu.frameCount();
        const hoverPaint = style.thumbHover orelse style.thumb;
        const pressed = self.dragBar and pressedThisFrame(self.drag.press);
        const paint = if (pressed) style.thumbPressed orelse hoverPaint //
        else if (hovered) hoverPaint else style.thumb;
        paint.draw(rectShape(thumb.offset(origin), style.radius), null);
    }
};

/// 按内容自动调整尺寸的浮动提示。调用方决定显示时机和锚点。
pub const Tooltip = struct {
    offset: Vector2 = .zero,
    minSize: Vector2 = .zero,
    paint: Paint = .{},
    padding: Vector2 = .zero,
    spacing: f32 = 0, // 段间距，不影响段内换行。
    maxWidth: f32 = std.math.floatMax(f32), // 文字最大宽度，不含内边距。
    option: text.Option = .{},

    pub const default: Tooltip = .{
        .offset = .xy(12, 16),
        .paint = .{ .background = palette.background },
        .padding = .xy(12, 8),
        .option = .{ .color = palette.foreground },
    };

    pub fn draw(self: Tooltip, value: []const u8, anchor: Vector2) void {
        self.drawLines(&.{.{ .text = value, .option = self.option }}, anchor);
    }

    /// 设置 maxWidth 时按最大宽度判断翻转，避免内容变化时提示框左右跳动。
    pub fn drawLines(self: Tooltip, lines: text.Lines, anchor: Vector2) void {
        const opt = text.LinesOption{ .spacing = self.spacing, .max = self.maxWidth };
        const measured = text.measureLines(lines, opt);
        const size = padded(measured, self.padding).max(self.minSize);
        const rect = self.placement(anchor, size);
        self.paint.draw(.{ .rect = rect }, null);
        text.drawLinesIn(lines, rect.pad(self.padding), opt);
    }

    fn placement(self: Tooltip, anchor: Vector2, size: Vector2) Rect {
        const bounds = camera.windowRect();
        var width = size.x;
        if (self.maxWidth < std.math.floatMax(f32)) {
            width = @max(size.x, self.maxWidth + self.padding.x * 2);
        }

        var pos = anchor.add(self.offset);
        if (pos.x + width > bounds.size.x) pos.x = anchor.x - self.offset.x - size.x;
        if (pos.y + size.y > bounds.size.y) pos.y = anchor.y - self.offset.y - size.y;
        return Rect.init(pos, size).clamp(bounds);
    }
};

/// 无状态的界面导航输入与过滤工具，支持默认动作、按键绑定和外部构造。
pub const Nav = struct {
    pub const none: Nav = .{};

    const Query = enum {
        pressed,
        released,
        held,

        fn fromTrigger(trigger: Trigger) Query {
            return switch (trigger) {
                .press => .pressed,
                .release => .released,
            };
        }

        fn matches(self: Query, binding: Binding) bool {
            return switch (self) {
                .pressed => binding.pressed(),
                .released => binding.released(),
                .held => binding.held(),
            };
        }
    };

    /// null 沿用导航动作和默认按键，空列表禁用对应项。
    pub const Bindings = struct {
        left: ?[]const Binding = null,
        right: ?[]const Binding = null,
        up: ?[]const Binding = null,
        down: ?[]const Binding = null,
        confirm: ?[]const Binding = null,
        cancel: ?[]const Binding = null,

        /// 同一帧触发的相反方向按轴抵消。
        pub fn read(self: Bindings, trigger: Trigger) Nav {
            var result: Nav = .none;
            const mode = Query.fromTrigger(trigger);
            inline for (std.enums.values(zhu.action.Nav)) |nav| {
                @field(result, @tagName(nav)) = self.query(nav, mode);
            }
            if (result.left and result.right) {
                result.left, result.right = .{ false, false };
            }
            if (result.up and result.down) {
                result.up, result.down = .{ false, false };
            }
            return result;
        }

        /// 按当前绑定单独查询一项，不抵消相反方向的输入。
        pub fn triggered(self: Bindings, nav: zhu.action.Nav, trigger: Trigger) bool {
            return self.query(nav, Query.fromTrigger(trigger));
        }

        fn query(self: Bindings, nav: zhu.action.Nav, mode: Query) bool {
            const custom = switch (nav) {
                inline else => |item| @field(self, @tagName(item)),
            };
            if (custom) |bindings| {
                for (bindings) |binding| if (mode.matches(binding)) return true;
                return false;
            }
            if (zhu.action.getNav(nav)) |id| return mode.matches(.{ .action = id });

            const defaults: []const zhu.key.Code = switch (nav) {
                .left => &.{ .LEFT, .A, .PAD_LEFT },
                .right => &.{ .RIGHT, .D, .PAD_RIGHT },
                .up => &.{ .UP, .W, .PAD_UP },
                .down => &.{ .DOWN, .S, .PAD_DOWN },
                .confirm => &.{ .ENTER, .SPACE, .PAD_SOUTH },
                .cancel => &.{ .ESCAPE, .PAD_EAST },
            };
            for (defaults) |code| if (mode.matches(.{ .key = code })) return true;
            return false;
        }
    };

    /// 每帧读取一次。只重复最后按下的方向。
    /// 跳过一帧或多帧后，恢复读取时自动取消旧连按。
    /// 确认和取消仅在按下时触发。
    /// 同帧按下多个方向时沿用 Nav.direction() 的优先级。
    pub const Repeat = struct {
        timer: zhu.input.Repeat = .{},
        direction: ?zhu.Direction = null,
        frame: u64 = 0,

        /// 连续读取期间切换焦点或绑定时调用，重新按下才会连发。
        pub fn reset(self: *Repeat) void {
            self.timer.reset();
            self.direction = null;
        }

        pub fn read(self: *Repeat, elapsed: f32) Nav {
            return self.readWith(.{}, elapsed);
        }

        pub fn readWith(self: *Repeat, bindings: Bindings, elapsed: f32) Nav {
            const now = zhu.frameCount();
            if (now -% self.frame > 1) self.reset();
            self.frame = now;

            var nav = bindings.read(.press);
            const pressed = nav.direction();
            const active = pressed orelse self.direction orelse return nav;
            switch (active) {
                inline else => |dir| {
                    const name = @tagName(dir);
                    const held = bindings.query(@field(zhu.action.Nav, name), .held);
                    self.direction = if (held) dir else null;
                    const fired = self.timer.update(pressed != null, held, elapsed);
                    @field(nav, name) = fired;
                },
            }
            return nav;
        }
    };

    left: bool = false,
    right: bool = false,
    up: bool = false,
    down: bool = false,
    confirm: bool = false,
    cancel: bool = false,

    /// 按导航动作读取输入，未映射的项使用默认按键。同帧触发的相反方向按轴抵消。
    pub fn read(trigger: Trigger) Nav {
        return Bindings.read(.{}, trigger);
    }

    /// 只保留四个方向，过滤确认和取消。
    pub fn directions(self: Nav) Nav {
        var nav = self;
        nav.confirm, nav.cancel = .{ false, false };
        return nav;
    }

    /// 过滤上下方向，保留左右、确认和取消。
    pub fn horizontal(self: Nav) Nav {
        var nav = self;
        nav.up, nav.down = .{ false, false };
        return nav;
    }

    /// 过滤左右方向，保留上下、确认和取消。
    pub fn vertical(self: Nav) Nav {
        var nav = self;
        nav.left, nav.right = .{ false, false };
        return nav;
    }

    /// 将四方向合并到指定轴，保留确认和取消。
    /// 左或上表示上一项，右或下表示下一项，前后同时输入时抵消。
    pub fn linear(self: Nav, axis: zhu.Axis) Nav {
        const move = self.linearStep();
        var nav = Nav{ .confirm = self.confirm, .cancel = self.cancel };
        switch (axis) {
            .horizontal => {
                nav.left, nav.right = .{ move < 0, move > 0 };
            },
            .vertical => {
                nav.up, nav.down = .{ move < 0, move > 0 };
            },
        }
        return nav;
    }

    /// 按当前焦点分发导航输入，后续焦点变化不影响本次分发。
    pub fn focus(self: Nav, active: anytype) Focused(@TypeOf(active)) {
        return .{ .nav = self, .active = active };
    }

    pub fn Focused(T: type) type {
        comptime std.debug.assert(@typeInfo(T) == .@"enum");
        return struct {
            nav: Nav,
            active: T,

            /// 只有获得焦点的目标接收导航输入。
            /// target 限定为编译期常量，防止误传运行时焦点变量。
            pub fn get(self: @This(), comptime target: T) Nav {
                return if (self.active == target) self.nav else .none;
            }
        };
    }

    /// 返回指定轴向的导航步进：-1、0 或 1，反向同按时抵消为 0。
    pub fn step(self: Nav, axis: zhu.Axis) i8 {
        const back, const next = switch (axis) {
            .horizontal => .{ self.left, self.right },
            .vertical => .{ self.up, self.down },
        };
        return @as(i8, @intFromBool(next)) - @intFromBool(back);
    }

    /// 左或上返回 -1，右或下返回 1，无输入或前后同时输入时返回 0。
    pub fn linearStep(self: Nav) i8 {
        const back = self.left or self.up;
        const next = self.right or self.down;
        return @as(i8, @intFromBool(next)) - @intFromBool(back);
    }

    /// 返回单个导航方向，同轴反向抵消，横轴优先。
    pub fn direction(self: Nav) ?zhu.Direction {
        if (self.left != self.right) return if (self.left) .left else .right;
        if (self.up != self.down) return if (self.up) .up else .down;
        return null;
    }

    /// 单独读取一项导航输入，触发时机可与其他项不同。
    pub fn triggered(nav: zhu.action.Nav, trigger: Trigger) bool {
        return Bindings.triggered(.{}, nav, trigger);
    }
};

/// 规则网格与纵向列表的局部几何计算，不含交互状态。
pub const Grid = struct {
    pub const Range = struct { start: usize, end: usize };

    cell: Vector2,
    gap: Vector2 = .zero,
    columns: usize = 1,
    count: usize = 0,

    fn step(self: Grid) Vector2 {
        std.debug.assert(self.cell.x > 0 and self.cell.y > 0);
        std.debug.assert(self.gap.x >= 0 and self.gap.y >= 0 and self.columns > 0);
        return self.cell.add(self.gap);
    }

    fn rowCount(self: Grid) usize {
        std.debug.assert(self.columns > 0);
        return if (self.count == 0) 0 else 1 + (self.count - 1) / self.columns;
    }

    /// 返回第 index 格矩形。origin 传 .zero 得局部坐标，传内容原点得窗口坐标。
    pub fn rect(self: Grid, origin: Vector2, index: usize) Rect {
        std.debug.assert(index < self.count);
        const stride = self.step();
        const col: f32 = @floatFromInt(index % self.columns);
        const row: f32 = @floatFromInt(index / self.columns);
        return .init(origin.add(stride.mul(.xy(col, row))), self.cell);
    }

    /// 返回紧凑包围尺寸，空集合返回 .zero，末尾不含额外间距。
    pub fn size(self: Grid) Vector2 {
        if (self.count == 0) return .zero;
        const cols: f32 = @floatFromInt(@min(self.count, self.columns));
        const rows: f32 = @floatFromInt(self.rowCount());
        return self.step().mul(.xy(cols, rows)).sub(self.gap);
    }

    /// 返回 pos 命中的格子索引；落在间隙、越界或超出 count 返回 null。
    pub fn hit(self: Grid, origin: Vector2, pos: Vector2) ?usize {
        if (self.count == 0) return null;
        const local = pos.sub(origin);
        if (local.x < 0 or local.y < 0) return null;
        const s = self.step();
        const colF = @floor(local.x / s.x);
        const rowF = @floor(local.y / s.y);
        if (colF >= @as(f32, @floatFromInt(self.columns))) return null;
        if (local.x - colF * s.x >= self.cell.x) return null;
        if (local.y - rowF * s.y >= self.cell.y) return null;
        const rows = self.rowCount();
        if (rowF >= @as(f32, @floatFromInt(rows))) return null;
        const col: usize = @intFromFloat(colF);
        const row: usize = @intFromFloat(rowF);
        const start = row * self.columns;
        return if (col < self.count - start) start + col else null;
    }

    /// 返回与 area 纵向相交的左闭右开索引区间，横向不交时返回空区间。
    pub fn visibleRange(self: Grid, origin: Vector2, area: Rect) Range {
        const empty: Range = .{ .start = 0, .end = 0 };
        if (self.count == 0 or area.size.x <= 0 or area.size.y <= 0) return empty;
        const totalSize = self.size();
        if (origin.x + totalSize.x <= area.min.x) return empty;
        if (origin.x >= area.max().x) return empty;

        const bottom = area.max().y - origin.y;
        if (bottom <= 0) return empty;

        const stride = self.step().y;
        const rows = self.rowCount();
        const limit: f32 = @floatFromInt(rows);
        // 视口顶边落在行间隙时，从下一行开始。
        const top = @max(0, area.min.y - origin.y);
        const first = @floor((top + self.gap.y) / stride);
        const after = @min(limit, @ceil(bottom / stride));
        if (first >= after) return empty;
        const start = @as(usize, @intFromFloat(first)) * self.columns;
        var end = self.count;
        if (after < limit) end = @as(usize, @intFromFloat(after)) * self.columns;
        return .{ .start = start, .end = end };
    }
};

/// 可嵌入面板的按钮组，原点由宿主提供，不读取默认导航按键。
pub const ButtonGroup = struct {
    const StateStyle = Button.StateStyle;

    /// 按钮组中的按钮，可指定状态样式单独绘制。
    pub const Item = struct {
        shape: zhu.Shape, // 命中区域，也是样式调整前的绘制区域。
        event: u16,
        /// 按下时消费绑定，不受按钮组的指针触发时机影响。
        shortcut: ?Binding = null,
        cursor: zhu.mouse.Style = .pointer,
        label: text.Ref = .empty,
        /// 供调用方在悬停或选中时读取，按钮不会自动绘制。
        hint: text.Ref = .empty,
        /// 组内绘制时使用的样式索引。单独绘制时直接使用传入的样式。
        style: u16 = 0,

        pub fn draw(self: Item, origin: Vector2, style: StateStyle) void {
            style.draw(self.shape.offset(origin), self.label);
        }

        pub fn drawImage(self: Item, origin: Vector2, style: StateStyle) void {
            style.drawImage(self.shape.offset(origin));
        }

        pub fn drawText(self: Item, origin: Vector2, style: StateStyle) void {
            style.drawText(self.shape.offset(origin), self.label.toText());
        }
    };

    pub const Navigation = enum {
        /// 左右限于当前行，上下限于当前列。
        clamp,
        /// 允许跨行或跨列，遍历到首尾时停止。
        next,
        /// 允许跨行或跨列，遍历到首尾时循环。
        cycle,
        /// 按按钮包围矩形沿指定方向搜索，到边缘停止。columns 必须为 0。
        spatial,
    };

    pub const ShowSelected = enum {
        always,
        /// 触屏操作或鼠标悬停组内其他按钮时隐藏选中状态。
        auto,
        never,
    };

    pub const Option = struct {
        nav: ?Nav = null, // 由接收方决定默认导航。
        // null 自行认领触点，外部传入 .none 时取消按压。
        press: ?touch.Press = null,
        clip: ?Rect = null, // 窗口逻辑坐标中的鼠标和触摸裁剪区。
    };

    items: []const Item = &.{},
    /// items 为空时使用规则网格，导航列数取 grid.columns。
    grid: Grid = .{ .cell = .zero },
    /// 组内按钮按 style 索引取样式，默认使用第 0 项。
    styles: []const Button.Style = &.{.default},
    /// 顺序导航时，0 表示四向遍历，1 表示仅上下，单行多列仅左右。
    /// 网格中左右按行、上下按列遍历。
    columns: usize = 0,
    navigation: Navigation = .next,
    /// 鼠标移到可用按钮上时同步选中该项。
    selectOnHover: bool = true,
    trigger: Trigger = .release,
    /// 悬停（含禁用项）或按住时屏蔽后续鼠标输入，包括其他按键和滚轮。
    blockMouse: bool = true,
    /// 鼠标移入可用按钮或导航切换选中项时播放。
    hoverSound: ?zhu.audio.Ref = null,
    clickSound: ?zhu.audio.Ref = null,
    /// 仅前 128 项可禁用。禁用项拦截指针输入，跳过选择与触发。
    disabled: std.StaticBitSet(128) = .empty,
    /// 控制 selected 和 selectedHover 的显示，不影响选中项和导航。
    showSelected: ShowSelected = .always,
    selected: ?usize = 0,
    hover: ?Mark = null,
    pressed: ?Mark = null,
    touchPress: ?touch.Capture = null,

    const Mark = struct { index: usize, frame: u64 };

    /// 使用指定按钮列表并重置交互状态，选中首个可用项，无可用项时不选中。
    pub fn init(items: []const Item, group: ButtonGroup) ButtonGroup {
        var result = group;
        result.items = items;
        result.reset();
        return result;
    }

    /// 返回使用指定样式列表的副本，保留当前交互状态。
    pub fn withStyles(self: ButtonGroup, styles: []const Button.Style) ButtonGroup {
        var result = self;
        result.styles = styles;
        return result;
    }

    // 选择第一个可用项，并清除点击交互状态。
    pub fn reset(self: *ButtonGroup) void {
        std.debug.assert(self.items.len == 0 or self.grid.count == 0);
        self.hover = null;
        self.selected = null;
        self.move(1, false);
        self.pressed, self.touchPress = .{ null, null };
    }

    /// 设置网格数量并重置交互，保留已配置的禁用项。
    pub fn resetGrid(self: *ButtonGroup, count: usize) void {
        std.debug.assert(self.isGrid());
        self.grid.count = count;
        self.reset();
    }

    fn isGrid(self: ButtonGroup) bool {
        return self.items.len == 0;
    }

    pub fn itemCount(self: ButtonGroup) usize {
        return if (self.isGrid()) self.grid.count else self.items.len;
    }

    /// 返回指定原点下的项目形状，不包含样式的绘制偏移。
    pub fn itemShape(self: ButtonGroup, origin: Vector2, index: usize) zhu.Shape {
        if (self.isGrid()) return .{ .rect = self.grid.rect(origin, index) };
        return self.items[index].shape.offset(origin);
    }

    fn navColumns(self: ButtonGroup) usize {
        return if (self.isGrid()) self.grid.columns else self.columns;
    }

    /// 只消费首个可用按钮的快捷键，返回按钮索引，不执行点击反馈。
    pub fn takeShortcut(self: *const ButtonGroup) ?usize {
        for (self.items, 0..) |button, index| {
            const binding = button.shortcut orelse continue;
            if (!self.isDisabled(index) and binding.takePressed()) return index;
        }
        return null;
    }

    pub const Result = struct {
        event: ?u16 = null, // 触发按钮的事件编号。
        clicked: ?usize = null, // 触发按钮的组内索引，包含导航确认和快捷键。
        changed: bool = false, // 本次更新前后的选中项是否不同。
        /// 组内导航未能移动的方向，包括空组和不支持的轴。由宿主决定是否转移焦点。
        /// 只比较方向导航前后的选中项，独立于同帧的悬停和按钮触发。
        blocked: ?zhu.Direction = null,

        /// 无事件时返回 null，事件编号必须对应 E 的枚举成员。
        pub fn to(self: Result, E: type) ?E {
            const id = self.event orelse return null;
            return std.enums.fromInt(E, id).?;
        }
    };

    /// 同帧触发时，快捷键优先于导航确认和指针点击。
    pub fn update(self: *ButtonGroup, origin: Vector2, option: Option) Result {
        std.debug.assert(self.items.len == 0 or self.grid.count == 0);
        const nav = option.nav orelse Nav.none;
        if (self.itemCount() == 0) {
            self.hover = null;
            self.pressed, self.touchPress = .{ null, null };
            return .{ .blocked = nav.direction() };
        }
        const previous = self.selected;
        var clicked = self.updateTouch(origin, option);
        const touchBusy = self.pressed != null or clicked != null;
        const hoverIndex = self.takeHoverIndex(origin, option.clip);
        const entered = self.updateHover(hoverIndex, touchBusy);

        const beforeNav = self.selected;
        const direction = self.selectByNav(nav);
        const blocked = if (self.selected == beforeNav) direction else null;

        if (nav.confirm) if (self.selected) |index| {
            if (!self.isDisabled(index)) clicked = index;
        };
        if (self.takeShortcut()) |index| clicked = index;
        if (self.blockMouse and (hoverIndex != null or self.pressed != null)) {
            zhu.mouse.block();
        }

        var event: ?u16 = null;
        if (clicked) |index| {
            self.selected = index;
            if (!self.isGrid()) event = self.items[index].event;
            if (self.clickSound) |sound| zhu.sound.playPath(sound.toPath());
        } else if (entered or self.selected != beforeNav) {
            if (self.hoverSound) |sound| zhu.sound.playPath(sound.toPath());
        }
        return .{
            .event = event,
            .clicked = clicked,
            .changed = self.selected != previous,
            .blocked = blocked,
        };
    }

    fn takeHoverIndex(self: ButtonGroup, origin: Vector2, clip: ?Rect) ?usize {
        const index = self.hit(origin, clip, zhu.mouse.pos) orelse return null;
        if (!takeHover(self.itemShape(origin, index))) return null;
        return index;
    }

    fn updateHover(self: *ButtonGroup, hoverIndex: ?usize, touchBusy: bool) bool {
        const previousHover = self.hover;
        self.hover = null;
        const index = hoverIndex orelse return false;
        if (self.isDisabled(index)) {
            zhu.mouse.style(.disabled);
            return false;
        }
        const cursor = if (self.isGrid()) .pointer else self.items[index].cursor;
        zhu.mouse.style(cursor);
        const frame = zhu.frameCount();
        self.hover = .{ .index = index, .frame = frame };
        if (!zhu.mouse.moved or touchBusy) return false;
        if (self.selectOnHover) self.selected = index;
        return if (previousHover) |last|
            last.index != index or last.frame +% 1 != frame
        else
            true;
    }

    fn hit(self: ButtonGroup, origin: Vector2, clip: ?Rect, pos: Vector2) ?usize {
        if (!insideClip(pos, clip)) return null;
        if (self.isGrid()) return self.grid.hit(origin, pos);
        const local = pos.sub(origin);
        for (self.items, 0..) |button, i| {
            if (button.shape.contains(local)) return i;
        }
        return null;
    }

    fn updateTouch(self: *ButtonGroup, origin: Vector2, option: Option) ?usize {
        const previous = self.pressed;
        self.pressed = null;
        const clip = option.clip;
        if (option.press) |input| {
            self.touchPress = null;
            const index = switch (input.phase) {
                .none => return null,
                .began, .tap => self.hit(origin, clip, input.start) orelse return null,
                .held, .released => blk: {
                    const mark = previous orelse return null;
                    if (mark.frame +% 1 != zhu.frameCount()) return null;
                    break :blk mark.index;
                },
            };
            return self.applyPress(index, origin, clip, input);
        }

        var clicked: ?usize = null;
        if (self.touchPress) |*capture| {
            if (capture.update()) |point| {
                const input = point.press();
                clicked = self.applyPress(previous.?.index, origin, clip, input);
            }
            if (self.pressed == null) self.touchPress = null;
        }

        // 每帧只处理一个可用按钮，禁用项仍拦截其余触点。
        var busy = self.pressed != null or clicked != null;
        for (touch.points(), 0..) |slot, slotIndex| {
            const point = slot orelse continue;
            if (!point.canCapture()) continue;
            const input = point.press();
            const index = self.hit(origin, clip, input.start) orelse continue;
            const disabled = self.isDisabled(index);
            if (busy and !disabled) continue;
            const capture = touch.capture(slotIndex) orelse continue;
            if (disabled) continue;

            busy = true;
            clicked = self.applyPress(index, origin, clip, input);
            if (self.pressed != null) self.touchPress = capture;
        }
        return clicked;
    }

    fn applyPress(
        self: *ButtonGroup,
        index: usize,
        origin: Vector2,
        clip: ?Rect,
        input: touch.Press,
    ) ?usize {
        if (index >= self.itemCount() or self.isDisabled(index)) return null;
        var inside: bool = undefined;
        if (self.isGrid()) {
            inside = self.hit(origin, clip, input.pos) == index;
        } else {
            const area = clipped(self.items[index].shape, origin, clip);
            inside = area.contains(input.pos);
        }
        if (inside and input.down()) {
            self.pressed = .{ .index = index, .frame = zhu.frameCount() };
        }
        return if (clickTriggered(input, self.trigger, inside)) index else null;
    }

    /// 先绘制所有背景，再绘制文字。
    pub fn draw(self: ButtonGroup, origin: Vector2) void {
        self.drawImage(origin);
        self.drawText(origin);
    }

    pub fn drawImage(self: ButtonGroup, origin: Vector2) void {
        for (0..self.itemCount()) |index| {
            self.stateStyle(index).drawImage(self.itemShape(origin, index));
        }
    }

    /// 仅绘制按钮自带的文字，网格的动态文字由宿主调用 drawLabel 绘制。
    pub fn drawText(self: ButtonGroup, origin: Vector2) void {
        for (self.items, 0..) |button, index| {
            button.drawText(origin, self.stateStyle(index));
        }
    }

    pub fn drawLabel(
        self: ButtonGroup,
        origin: Vector2,
        index: usize,
        value: []const u8,
    ) void {
        const shape = self.itemShape(origin, index);
        self.stateStyle(index).drawText(shape, value);
    }

    pub fn stateStyle(self: ButtonGroup, index: usize) StateStyle {
        return self.buttonStyle(index).get(self.buttonState(index));
    }

    /// 返回仍可跟踪的按压索引。更新前允许延续上一帧的按压。
    pub fn activePress(self: ButtonGroup) ?usize {
        const mark = self.pressed orelse return null;
        if (self.touchPress) |capture| {
            return if (capture.alive()) mark.index else null;
        }
        if (zhu.frameCount() -% mark.frame > 1) return null;
        return mark.index;
    }

    /// 返回本帧取得鼠标悬停的按钮索引。
    pub fn hovered(self: ButtonGroup) ?usize {
        return currentIndex(self.hover);
    }

    fn currentIndex(mark: ?Mark) ?usize {
        const value = mark orelse return null;
        if (value.frame != zhu.frameCount()) return null;
        return value.index;
    }

    /// 按按钮索引取得整套样式，供调用方自行选择绘制状态。
    pub fn buttonStyle(self: ButtonGroup, index: usize) *const Button.Style {
        const style = if (self.isGrid()) 0 else self.items[index].style;
        return &self.styles[style];
    }

    /// 返回绘制状态，实际选中项见 selected。
    pub fn buttonState(self: ButtonGroup, index: usize) Button.State {
        const hoveredIndex = self.hovered();
        const visible = switch (self.showSelected) {
            .always => true,
            .auto => zhu.input.lastDevice != .touch and
                (hoveredIndex == null or hoveredIndex == index),
            .never => false,
        };
        return Button.resolveState(.{
            .disabled = self.isDisabled(index),
            .pressed = currentIndex(self.pressed) == index,
            .selected = visible and self.selected == index,
            .hover = hoveredIndex == index,
        });
    }

    /// 修改前 128 项的禁用状态，不改变当前选中项。
    pub fn setDisabled(self: *ButtonGroup, index: usize, value: bool) void {
        self.disabled.setValue(index, value);
    }

    /// 超出位集范围的按钮始终可用。
    pub fn isDisabled(self: ButtonGroup, index: usize) bool {
        return index < self.disabled.capacity() and self.disabled.isSet(index);
    }

    // 返回本次尝试的方向。单列优先上下，顺序遍历时前后输入相互抵消。
    fn selectByNav(self: *ButtonGroup, nav: Nav) ?zhu.Direction {
        const direction = nav.direction() orelse return null;
        const columns = self.navColumns();
        if (self.navigation == .spatial) {
            std.debug.assert(!self.isGrid() and columns == 0);
            if (self.selected) |selected| {
                const origin = self.items[selected].shape.toRect();
                var search = origin.search(direction);
                for (self.items, 0..) |button, index| {
                    if (self.isDisabled(index)) continue;
                    if (search.consider(button.shape)) self.selected = index;
                }
            } else self.move(1, false);
        } else if (columns == 0) {
            const step = nav.linearStep();
            if (step == 0) return null;
            self.move(1, step < 0);
        } else if (columns > 1 and nav.left != nav.right) {
            self.move(1, nav.left);
        } else if (columns == 1 or columns < self.itemCount()) {
            if (nav.up != nav.down) {
                self.move(columns, nav.up);
                return if (nav.up) .up else .down;
            }
        }
        return direction;
    }

    // step 为 1 时按行遍历，为列数时按列遍历。
    fn move(self: *ButtonGroup, step: usize, back: bool) void {
        // 初次选择可搜索全组，已有焦点时才限制行列。
        const bounded = self.navigation == .clamp and self.selected != null;
        const columns = self.navColumns();
        var from = self.selected;
        for (0..self.itemCount()) |_| {
            const index = self.nextIndex(from, step, back) orelse return;
            if (bounded and columns > 1) {
                const start = self.selected.?;
                if (step == 1 and index / columns != start / columns) return;
                if (step > 1 and index % step != start % step) return;
            }
            from = index;
            if (self.isDisabled(index)) continue;
            self.selected = index;
            return;
        }
    }

    fn nextIndex(self: ButtonGroup, from: ?usize, step: usize, back: bool) ?usize {
        const count = self.itemCount();
        // 按列遍历时，最后一项位于最后一个完整行的末尾。
        const last = count - count % step - 1;
        const start = if (back) last else 0;
        const index = from orelse return start;
        std.debug.assert(index < count);

        const edge = if (back) 0 else last;
        if (index == edge) return if (self.navigation == .cycle) start else null;

        if (!back) {
            if (index + step < count) return index + step;
            return index % step + 1;
        }
        if (index >= step) return index - step;

        // 从列顶退到前一列的末项，末行可能不满。
        const col = index - 1;
        const row = (count - 1 - col) / step;
        return row * step + col;
    }
};

/// 独立菜单，负责遮罩、面板、标题、放置及默认导航与取消。
pub const Menu = struct {
    position: Vector2 = .zero,
    overlay: ?Color = null,
    panel: Panel = .{},
    title: Label = .{},
    buttons: ButtonGroup = .{},
    navBindings: Nav.Bindings = .{},
    cancelEvent: ?u16 = null,

    pub fn reset(self: *Menu) void {
        self.buttons.reset();
    }

    // 在默认游戏逻辑画面内居中，不受窗口像素尺寸变化影响。
    pub fn centerInWindow(self: *Menu) void {
        self.position = camera.place(self.panel.size, .center);
    }

    pub fn update(self: *Menu, option: ButtonGroup.Option) ?u16 {
        var opts = option;
        const nav = opts.nav orelse self.navBindings.read(.press);
        if (nav.cancel) if (self.cancelEvent) |event| return event;
        opts.nav = nav;
        return self.buttons.update(self.position, opts).event;
    }

    /// 更新菜单，并将事件编号转为指定枚举。
    pub fn updateEnum(self: *Menu, E: type, option: ButtonGroup.Option) ?E {
        const event = self.update(option) orelse return null;
        return std.enums.fromInt(E, event).?;
    }

    pub fn draw(self: Menu) void {
        self.drawImage();
        self.drawText();
    }

    // 绘制遮罩、面板和按钮等非文字内容。
    pub fn drawImage(self: Menu) void {
        if (self.overlay) |overlay| {
            batch.drawShape(camera.windowRect(), .{ .color = overlay });
        }
        self.panel.draw(self.position);
        self.buttons.drawImage(self.position);
    }

    // 绘制标题和按钮文字，文字流水线由调用方设置。
    pub fn drawText(self: Menu) void {
        self.title.draw(self.position);
        self.buttons.drawText(self.position);
    }

    pub fn drawLabel(self: Menu, index: usize, value: []const u8) void {
        self.buttons.drawLabel(self.position, index, value);
    }
};
