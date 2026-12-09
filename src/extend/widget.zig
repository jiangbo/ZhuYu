const std = @import("std");

const core = @import("../internal/core.zig");
const math = @import("../internal/math.zig");
const window = @import("../window.zig");
const touch = @import("../touch.zig");
const camera = @import("../camera.zig");
const batch = @import("../batch.zig");
const graphics = @import("../graphics.zig");
const text = @import("../text.zig");
const audio = @import("../audio.zig");
const assets = @import("../assets.zig");

const Vector2 = math.Vector2;
const Rect = math.Rect;
const Color = graphics.Color;

/// 控件共用的视觉填充，支持纯色、图片、图集子区域和九宫格。
pub const Paint = struct {
    color: ?Color = null,
    image: ?graphics.ImageId = null,
    source: ?Rect = null,
    patch: ?graphics.NineImage.Patch = null,

    /// clip 与 shape 使用同一源坐标系。
    pub fn draw(self: Paint, shape: math.Shape, clip: ?Rect) void {
        const rect = shape.toRect();
        if (rect.size.x <= 0 or rect.size.y <= 0) return;
        if (self.color) |color| {
            batch.drawShape(shape, .{ .color = color, .clip = clip });
        }
        var image = assets.getImageById(self.image orelse return).?;
        if (self.source) |source| image = image.sub(source);
        if (self.patch) |patch| {
            return batch.drawNine(.init(image, patch), rect, .{ .clip = clip });
        }
        batch.drawImageRect(image, rect, .{ .clip = clip });
    }
};

/// 控件共用的默认主题，可用于快速搭建未贴图的面板、按钮和滑块。
pub const Theme = struct {
    overlay: Color = .gray(0, 140),
    panel: Paint = .{ .color = .rgb(32, 36, 44) },
    text: Color = .white,
    button: Button.Styles = .{
        .normal = .{
            .paint = .{ .color = .rgb(56, 62, 74) },
            .text = .{ .color = .white },
        },
        .hover = .{
            .paint = .{ .color = .rgb(72, 80, 96) },
            .text = .{ .color = .white },
        },
        .pressed = .{
            .paint = .{ .color = .rgb(42, 46, 56) },
            .text = .{ .color = .white },
        },
        .disabled = .{
            .paint = .{ .color = .rgb(40, 44, 52) },
            .text = .{ .color = .gray(140, 255) },
        },
    },
    slider: Slider.Style = .{
        .track = .{ .color = .rgb(48, 52, 62) },
        .fill = .{ .color = .rgb(92, 168, 255) },
        .knob = .{ .color = .gray(230, 255) },
        .knobHover = .{ .color = .white },
        .knobPressed = .{ .color = .rgb(190, 220, 255) },
    },

    pub const default: Theme = .{};
};

/// 管理画面淡出和淡入；遮罩绘制使用调用方的相机和渲染目标。
pub const Fade = struct {
    pub const Event = enum { covered, clear };
    const State = enum { clear, out, covered, in };

    timer: core.Timer,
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

    /// 返回遮罩不透明度，可用于绘制遮罩或计算图片的可见程度。
    pub fn alpha(self: Fade) f32 {
        return switch (self.state) {
            .clear => 0,
            .out => self.timer.progress(),
            .covered => 1,
            .in => 1 - self.timer.progress(),
        };
    }

    pub fn draw(self: Fade, rect: Rect, color: graphics.Color) void {
        const opacity = self.alpha();
        if (opacity == 0) return;
        batch.drawShape(rect, .{ .color = color.scaleAlpha(opacity) });
    }
};

/// 独立按钮和菜单共用的按钮数据与绘制。
pub const Button = struct {
    pub const State = enum { normal, hover, pressed, disabled };
    pub const Style = struct {
        paint: Paint = .{},
        text: text.Option = .{},
    };
    pub const Styles = struct {
        normal: Style = .{},
        hover: Style = .{},
        pressed: Style = .{},
        disabled: Style = .{},

        pub fn get(self: Styles, state: State) Style {
            return switch (state) {
                .normal => self.normal,
                .hover => self.hover,
                .pressed => self.pressed,
                .disabled => self.disabled,
            };
        }
    };

    shape: math.Shape, // 命中和绘制共用的区域。
    event: u16,
    // 缺省时沿用菜单设置，独立按钮缺省在松开时触发。
    trigger: ?Click.Trigger = null,
    label: []const u8 = "",
    styles: Styles = .{},

    // 根据状态返回对应样式。
    pub fn style(self: Button, state: State) Style {
        return self.styles.get(state);
    }

    // 根据形状绘制背景，并在区域内绘制图片。
    pub fn drawImage(self: Button, state: State, offset: Vector2) void {
        const visual = self.style(state);
        visual.paint.draw(self.shape.offset(offset), null);
    }

    // 在区域中心绘制按钮文字，不切换文字流水线。
    pub fn drawText(self: Button, state: State, offset: Vector2) void {
        if (self.label.len == 0) return;
        var option = self.style(state).text;
        const position = self.shape.center().add(offset);
        if (option.anchor == null) option.anchor = .center;
        text.draw(self.label, position, option);
    }
};

/// 独立的可点击按钮。
pub const ClickButton = struct {
    button: Button,
    click: Click = .{},

    pub fn update(self: *ClickButton) bool {
        const trigger = self.button.trigger orelse .release;
        return self.click.update(self.button.shape, trigger);
    }

    pub fn draw(self: ClickButton) void {
        const hover = window.mouse.hover(self.button.shape);
        const idle = if (hover) Button.State.hover else .normal;
        const state = if (self.click.pressed()) .pressed else idle;
        self.button.drawImage(state, .zero);
        self.button.drawText(state, .zero);
    }
};

// 用按下时的位置命中，避免从区域外滑进来的触点触发按钮。
fn capturePress(area: anytype) ?touch.Capture {
    for (touch.points(), 0..) |slot, index| {
        const point = slot orelse continue;
        if (!point.canCapture()) continue;
        const contains = area.contains(point.startPosition());
        if (contains) return touch.capture(index);
    }
    return null;
}

const PressState = enum { held, released };

fn pressState(press: *touch.Capture, area: anytype) ?PressState {
    const point = press.update() orelse return null;
    // 滑出就取消点击，触点仍保持捕获直到松手。
    if (!area.contains(point.pos)) return null;
    return switch (point.state) {
        .held => .held,
        .ended => .released,
        .cancelled => null,
    };
}

/// 跟踪一个区域内的鼠标或触摸点击。
pub const Click = struct {
    pub const Trigger = enum { press, release };

    press: ?touch.Capture = null,

    /// 按触发时机返回一次点击。移出区域后取消跟踪。
    pub fn update(self: *Click, area: anytype, trigger: Trigger) bool {
        if (self.press) |*press| {
            const state = pressState(press, area);
            if (state == .held) return false;
            self.press = null;
            if (state == .released) return trigger == .release;
        }

        var press = capturePress(area) orelse return false;
        const state = pressState(&press, area);
        if (state == .held) self.press = press;
        return trigger == .press or state == .released;
    }

    /// 触点仍按着，且该次点击尚未失效。
    pub fn pressed(self: Click) bool {
        return if (self.press) |press| press.held() else false;
    }
};

/// 跟踪一次鼠标左键或触摸拖拽，移出起始区域后仍可继续。
pub const Drag = struct {
    pub const Event = enum { held, move, release, drop, cancelled };

    press: ?touch.Capture = null,
    started: bool = false,
    // 最近一次有效采样的逻辑坐标和相对按下点的累计位移，结束后保留。
    position: Vector2 = .zero,
    offset: Vector2 = .zero,

    /// 每帧处理一次拖动，无可用触点时返回 null。
    /// 空闲时按区域认领触点。区域和阈值使用逻辑坐标，阈值为 0 时按下即拖动。
    pub fn update(self: *Drag, area: anytype, threshold: f32) ?Event {
        std.debug.assert(threshold >= 0);
        var current = if (self.press) |*press| press.update() else null;
        if (current == null) {
            self.reset();
            self.press = capturePress(area) orelse return null;
            current = self.press.?.update();
        }

        const point = current.?;
        if (point.state == .cancelled) {
            self.reset();
            return .cancelled;
        }

        self.position = point.pos;
        self.offset = self.position.sub(point.startPosition());
        // 超过阈值后不再退回点击，即使指针回到起点。
        if (self.offset.length2() >= threshold * threshold) self.started = true;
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
    };

    const HitArea = struct {
        track: Rect,
        knob: Rect,

        pub fn contains(self: HitArea, point: Vector2) bool {
            return self.track.contains(point) or self.knob.contains(point);
        }
    };

    // 轨道使用逻辑坐标，滑动方向上的长度必须大于手柄。
    rect: Rect,
    value: f32 = 0, // 当前比例，位于 [0, 1] 之间。
    step: f32 = 0, // 比例步长，0 表示连续滑动，两个端点始终可选。
    axis: math.Axis = .horizontal,
    knobSize: ?Vector2 = null, // 缺省按轨道短边生成正方形手柄。
    style: Style = Theme.default.slider,
    drag: Drag = .{},
    dragOrigin: f32 = 0, // 按下时对应的手柄中心坐标。

    pub fn contains(self: Slider, point: Vector2) bool {
        return self.rect.contains(point) or self.knobRect().contains(point);
    }

    /// 更新拖拽并返回本帧数值是否变化。
    pub fn update(self: *Slider) bool {
        std.debug.assert(std.math.isFinite(self.step) and self.step >= 0);
        const active = self.drag.active();
        const knob = self.knobRect();
        const area: HitArea = .{ .track = self.rect, .knob = knob };
        const event = self.drag.update(area, 0) orelse return false;
        if (event == .cancelled) return false;
        if (!active) {
            const start = self.drag.position.sub(self.drag.offset);
            const origin = if (knob.contains(start)) knob.center() else start;
            self.dragOrigin = self.axisValue(origin);
        }
        const position = self.dragOrigin + self.axisValue(self.drag.offset);
        if (position == self.axisValue(knob.center())) return false;
        const next = self.valueAt(position);
        if (next == self.value) return false;
        self.value = next;
        return true;
    }

    /// 返回滑块手柄的绘制与命中矩形。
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
    pub fn draw(self: Slider) void {
        const knob = self.knobRect();
        const shape = rectShape(self.rect, self.style.trackRadius);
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
            self.style.fill.draw(shape, fill);
        }

        const area: HitArea = .{ .track = self.rect, .knob = knob };
        const hover = window.mouse.hover(area);
        const style = self.style;
        const hoverPaint = style.knobHover orelse style.knob;
        const paint = if (self.drag.active()) style.knobPressed orelse hoverPaint //
        else if (hover) hoverPaint else style.knob;
        paint.draw(rectShape(knob, style.knobRadius), null);
    }

    fn rectShape(rect: Rect, radius: f32) math.Shape {
        if (radius == 0) return .{ .rect = rect };
        const clamped = @min(radius, @min(rect.size.x, rect.size.y) * 0.5);
        return .{ .roundRect = .init(rect, clamped) };
    }

    fn resolveKnobSize(self: Slider) Vector2 {
        const short = @min(self.rect.size.x, self.rect.size.y);
        const size = self.knobSize orelse Vector2.all(short);
        std.debug.assert(size.x > 0 and size.y > 0);
        std.debug.assert(self.axisValue(self.rect.size) > self.axisValue(size));
        return size;
    }

    fn axisValue(self: Slider, vector: Vector2) f32 {
        return switch (self.axis) {
            .horizontal => vector.x,
            .vertical => vector.y,
        };
    }

    fn valueAt(self: Slider, position: f32) f32 {
        const size = self.resolveKnobSize();
        const span = self.axisValue(self.rect.size.sub(size));
        const start = self.axisValue(self.rect.min) + self.axisValue(size) * 0.5;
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

pub const Popup = struct {
    anchor: Vector2,
    size: Vector2, // 实际尺寸：贴边定位 + clamp
    maxSize: ?Vector2 = null, // 翻转判断用的最大预期尺寸，缺省用 size
    offset: Vector2 = .zero,
    bounds: ?Vector2 = null,
};

pub fn popupPosition(popup: Popup) Vector2 {
    const bounds = popup.bounds orelse camera.size();
    const max = popup.maxSize orelse popup.size;
    var pos = popup.anchor.add(popup.offset);

    // 方向判断用 max（缺省为 size），贴边位置用 size（实际）
    if (pos.x + max.x > bounds.x) {
        pos.x = popup.anchor.x - popup.offset.x - popup.size.x;
    }
    if (pos.y + max.y > bounds.y) {
        pos.y = popup.anchor.y - popup.offset.y - popup.size.y;
    }

    return pos.clamp(.zero, bounds.sub(popup.size).max(.zero));
}

// 选中项和导航使用按钮下标，菜单返回配置的事件编号。
// 不做按钮样式回退，每个按钮的配置直接决定绘制结果。
// ZON 中逐项写明样式，重复配置可直接复制，避免隐式继承。
pub const Menu = struct {
    pub const Nav = struct {
        pub const none: Nav = .{};

        up: bool = false,
        down: bool = false,
        confirm: bool = false,
        cancel: bool = false,
    };

    pub const NavKeys = struct {
        // null 使用默认来源，空列表关闭对应的导航项。
        left: ?[]const window.key.Code = null,
        right: ?[]const window.key.Code = null,
        up: ?[]const window.key.Code = null,
        down: ?[]const window.key.Code = null,
        confirm: ?[]const window.key.Code = null,
        cancel: ?[]const window.key.Code = null,
    };

    pub const Option = struct {
        nav: ?Nav = null,
        wrap: bool = true,
    };

    position: Vector2 = .zero,
    overlay: ?graphics.Color = null,
    panel: struct {
        size: Vector2 = .zero,
        paint: Paint = .{},
        radius: f32 = 0,
    } = .{},
    title: struct {
        text: []const u8 = "",
        position: Vector2 = .zero,
        option: text.Option = .{ .anchor = .center },
    } = .{},
    buttons: []const Button = &.{},
    // 键盘导航、鼠标和触摸点击共用的触发时机。
    trigger: Click.Trigger = .release,
    navKeys: NavKeys = .{},
    cancelEvent: ?u16 = null,
    hoverSound: ?[]const u8 = null,
    clickSound: ?[]const u8 = null,
    disabled: []const usize = &.{},
    selected: ?usize = 0,
    pressed: ?usize = null, // 菜单内按下的按钮编号。
    touchPress: ?touch.Capture = null,

    pub fn init(position: Vector2, menu: Menu) Menu {
        var result = menu;
        result.position = position;
        result.reset();
        return result;
    }

    // 选择第一个可用项，并清除点击交互状态。
    pub fn reset(self: *Menu) void {
        self.selected = null;
        self.down();
        self.pressed, self.touchPress = .{ null, null };
    }

    // 在默认游戏逻辑画面内居中，不受窗口像素尺寸变化影响。
    pub fn centerInWindow(self: *Menu) void {
        self.position = camera.place(self.panel.size, .center);
    }

    pub fn update(self: *Menu, option: Option) ?u16 {
        const previous = self.selected;
        const clicked = self.updateTouch();

        const nav = option.nav orelse self.defaultNav();
        self.selectByNav(nav, option.wrap);

        if (nav.cancel) if (self.cancelEvent) |event| return event;

        if (nav.confirm) if (self.selected) |index| {
            if (!self.isDisabled(index)) {
                if (self.clickSound) |sound| audio.playSound(sound);
                return self.buttons[index].event;
            }
        };

        if (self.selected) |index| {
            if (index != previous) if (self.hoverSound) |sound| {
                audio.playSound(sound);
            };
        }

        const index = clicked orelse return null;
        if (self.clickSound) |sound| audio.playSound(sound);
        return self.buttons[index].event;
    }

    // 更新鼠标和触摸操作，返回本帧点击的按钮编号。
    fn updateTouch(self: *Menu) ?usize {
        const mouseMoved = window.mouse.moved;
        if (self.pressed) |index| active: {
            if (index >= self.buttons.len or self.isDisabled(index)) break :active;
            const press = &(self.touchPress orelse break :active);
            const shape = self.buttons[index].shape.offset(self.position);
            const state = pressState(press, shape) orelse break :active;
            if (window.anyMoved()) self.selected = index;
            if (state == .held) return null;

            self.pressed, self.touchPress = .{ null, null };
            const trigger = self.buttons[index].trigger orelse self.trigger;
            return if (trigger == .release) index else null;
        }
        self.pressed, self.touchPress = .{ null, null };

        var hover: ?usize = null;
        for (self.buttons, 0..) |button, index| {
            if (self.isDisabled(index)) continue;
            const shape = button.shape.offset(self.position);
            if (hover == null and mouseMoved and window.mouse.hover(shape)) {
                hover = index;
            }

            var press = capturePress(shape) orelse continue;
            self.selected = index;
            const state = pressState(&press, shape);
            if (state == .held) {
                self.pressed, self.touchPress = .{ index, press };
            }
            const trigger = button.trigger orelse self.trigger;
            const clicked = trigger == .press or state == .released;
            return if (clicked) index else null;
        }
        if (hover) |index| self.selected = index;
        return null;
    }

    /// 更新菜单，并将事件编号转为指定枚举。
    pub fn updateEnum(self: *Menu, E: type, option: Option) ?E {
        const event = self.update(option) orelse return null;
        const Tag = @typeInfo(E).@"enum".tag_type;
        return @fromBackingInt(core.toIndex(Tag, event));
    }

    fn defaultNav(self: Menu) Nav {
        return .{
            .up = self.navTriggered(.up) or self.navTriggered(.left),
            .down = self.navTriggered(.down) or self.navTriggered(.right),
            .confirm = self.navTriggered(.confirm),
            .cancel = self.navTriggered(.cancel),
        };
    }

    fn navTriggered(self: Menu, comptime nav: window.action.Nav) bool {
        if (@field(self.navKeys, @tagName(nav))) |codes| {
            return self.keysTriggered(codes);
        }
        if (window.action.getNav(nav)) |id| {
            return switch (self.trigger) {
                .press => window.action.pressed(id),
                .release => window.action.released(id),
            };
        }
        return self.keysTriggered(switch (nav) {
            .left => &.{ .LEFT, .A, .PAD_LEFT },
            .right => &.{ .RIGHT, .D, .PAD_RIGHT },
            .up => &.{ .UP, .W, .PAD_UP },
            .down => &.{ .DOWN, .S, .PAD_DOWN },
            .confirm => &.{ .ENTER, .SPACE, .F, .PAD_SOUTH },
            .cancel => &.{ .ESCAPE, .PAD_EAST },
        });
    }

    fn keysTriggered(self: Menu, codes: []const window.key.Code) bool {
        return switch (self.trigger) {
            .press => window.key.anyPressed(codes),
            .release => window.key.anyReleased(codes),
        };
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
        self.drawPanel();

        for (self.buttons, 0..) |button, index| {
            const state = self.buttonState(index);
            button.drawImage(state, self.position);
        }
    }

    // 绘制标题和按钮文字，文字流水线由调用方设置。
    pub fn drawText(self: Menu) void {
        const title = self.title;
        if (title.text.len != 0) {
            const position = self.position.add(title.position);
            text.draw(title.text, position, title.option);
        }

        for (self.buttons, 0..) |button, index| {
            const state = self.buttonState(index);
            button.drawText(state, self.position);
        }
    }

    pub fn drawLabel(self: Menu, index: usize, value: []const u8) void {
        var button = self.buttons[index];
        button.label = value;
        button.drawText(self.buttonState(index), self.position);
    }

    fn drawPanel(self: Menu) void {
        const rect = Rect.init(self.position, self.panel.size);
        const shape: math.Shape = if (self.panel.radius == 0) .{ .rect = rect } //
            else .{ .roundRect = .init(rect, self.panel.radius) };
        self.panel.paint.draw(shape, null);
    }

    pub fn buttonState(self: Menu, index: usize) Button.State {
        if (self.isDisabled(index)) return .disabled;
        if (self.selected != index) return .normal;

        if (self.touchPress) |press| {
            if (self.pressed == index and press.held()) return .pressed;
        }
        return .hover;
    }

    fn isDisabled(self: Menu, index: usize) bool {
        for (self.disabled) |d| if (d == index) return true;
        return false;
    }

    fn selectByNav(self: *Menu, nav: Nav, wrap: bool) void {
        if (self.buttons.len == 0 or nav.up == nav.down) return;
        if (wrap) {
            if (nav.down) self.downWrap() else self.upWrap();
            return;
        }
        if (nav.down) self.down() else self.up();
    }

    fn up(self: *Menu) void {
        var index = self.selected orelse self.buttons.len;
        while (index > 0) {
            index -= 1;
            if (self.isDisabled(index)) continue;
            self.selected = index;
            return;
        }
    }

    fn down(self: *Menu) void {
        const start = if (self.selected) |v| v + 1 else 0;
        for (start..self.buttons.len) |index| {
            if (self.isDisabled(index)) continue;
            self.selected = index;
            return;
        }
    }

    fn upWrap(self: *Menu) void {
        var index = self.selected orelse 0;
        for (0..self.buttons.len) |_| {
            if (index == 0) index = self.buttons.len;
            index -= 1;
            if (self.isDisabled(index)) continue;
            self.selected = index;
            return;
        }
    }

    fn downWrap(self: *Menu) void {
        var index = self.selected orelse self.buttons.len - 1;
        for (0..self.buttons.len) |_| {
            index += 1;
            if (index == self.buttons.len) index = 0;
            if (self.isDisabled(index)) continue;
            self.selected = index;
            return;
        }
    }
};
