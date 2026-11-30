const std = @import("std");

const window = @import("window.zig");
const camera = @import("camera.zig");
const math = @import("internal/math.zig");
const batch = @import("batch.zig");
const text = @import("text.zig");
const Color = @import("graphics.zig").Color;

const touch = @This();

pub const pinch = window.touch.pinch;

// 按钮角色，实际绑定按键和显示文字可由游戏修改。
pub const Button = enum { enter, menu, extra, spare, up, left, right, down };

// 单个按钮配置，未指定按键、文字和形状时沿用默认值。
pub const Option = struct {
    button: Button,
    key: ?window.key.Code = null,
    label: ?[]const u8 = null, // 空切片表示不显示文字。
    shape: ?math.Shape = null, // 未指定时沿用默认布局。
    // 通过 pad.defaults 设置默认形状的偏移，单位与 shape 相同。
    offset: math.Vector2 = .zero,
    hidden: bool = false, // 同时控制输入和绘制，不修改形状。

    // 将菜单按钮改为返回键。
    pub const back: Option = .init(.menu, .ESCAPE, "返回");

    // 创建按钮、按键和文字配置，其余字段采用默认值。
    pub fn init(b: Button, key: window.key.Code, label: []const u8) Option {
        return .{ .button = b, .key = key, .label = label };
    }
};

// 选择方向按钮或摇杆，两种模式都产生统一按键。
pub const Mode = enum { pad, stick };

// 默认方向键和摇杆启动区相对窗口左下角的偏移，向右、向下为正。
pub var leftOffset: math.Vector2 = .xy(6, -10);
// 默认功能键相对窗口右下角的偏移，向右、向下为正。
pub var rightOffset: math.Vector2 = .xy(-56, -40);

var mode: Mode = undefined; // 当前使用的控件，由 init 设置。
var enabled: bool = false; // 统一控制当前模式的输入和绘制。
var updatedFrame: ?u64 = null;
var previousView: ?camera.State = null;

// 初始化指定模式，根据输入环境决定是否启用控件。
pub fn init(value: Mode) void {
    enabled = window.key.mayNotHave;
    mode = value;
    initControls(value);
}

// 运行时切换模式，释放旧按键并保留控件的启用状态。
pub fn use(value: Mode) void {
    if (mode == value) return;
    reset();
    mode = value;
    setModeButtons(value);
}

// 关闭控件时释放按键，重复设置不产生额外操作。
pub fn setEnabled(value: bool) void {
    if (enabled and !value) reset();
    enabled = value;
}

// 更新当前控件，暂存按键变化供下一帧读取。
pub fn update() void {
    if (!enabled) return;
    switch (mode) {
        .pad => pad.update(),
        .stick => stick.update(),
    }
}

fn visible() bool {
    return enabled and updatedFrame == window.frameCount;
}

// 没有自定义源相机时开始手柄绘制，切换到全窗口视口和 DPI 相机。
pub fn begin() void {
    if (!visible()) return;
    beginControls();
}

// 结束手柄绘制，恢复进入前的视口和相机。
pub fn end() void {
    if (!visible()) return;
    endControls();
}

// 绘制当前模式的方向控件和共用功能按钮。
pub fn draw() void {
    begin();
    drawImage();
    drawText();
    end();
}

// 在手柄绘制范围内绘制当前模式的图形。
pub fn drawImage() void {
    if (!visible()) return;
    switch (mode) {
        .pad => pad.drawImage(),
        .stick => stick.drawImage(),
    }
}

// 在手柄绘制范围内绘制文字，流水线由调用方设置。
pub fn drawText() void {
    if (!visible()) return;
    drawButtonText();
}

// 场景切换或停止更新前，释放虚拟手柄产生的按键。
pub fn reset() void {
    switch (mode) {
        .pad => pad.reset(),
        .stick => stick.reset(),
    }
}

// 方向按钮模式，可单独初始化、更新和绘制，与摇杆共享功能按钮。
pub const pad = struct {
    pub const Button = touch.Button;
    pub const Option = touch.Option;
    pub const patch = touch.patch;
    pub const reset = resetButtons;
    pub const begin = beginControls;
    pub const end = endControls;
    pub const drawImage = drawButtons;
    pub const drawText = drawButtonText;
    pub const drawShape = touch.drawShape;

    pub fn init() void {
        initControls(.pad);
    }

    pub fn update() void {
        window.key.submitVirtual(updateButtons());
    }

    pub fn draw() void {
        drawControls(@This());
    }

    // 按角色保存默认配置，避免外部依赖按钮排列顺序。
    pub var defaults: std.EnumArray(touch.Button, touch.Option) = .init(.{
        .enter = .{ .button = .enter, .key = .F, .label = "确定" },
        .menu = .{ .button = .menu, .key = .E, .label = "菜单" },
        .extra = .{ .button = .extra, .key = .G, .label = "功能" },
        .spare = .{ .button = .spare, .hidden = true },
        .up = .{ .button = .up, .key = .UP, .label = "上" },
        .left = .{ .button = .left, .key = .LEFT, .label = "左" },
        .right = .{ .button = .right, .key = .RIGHT, .label = "右" },
        .down = .{ .button = .down, .key = .DOWN, .label = "下" },
    });
};

var defaultShapes: std.EnumArray(Button, math.Shape) = undefined;
var layoutSize: math.Vector2 = .zero;
// 最近一次更新使用的配置，绘制时保持不变。
var current: std.EnumArray(Button, Option) = undefined;
var hasPatch: bool = false; // 本轮更新前是否已经合入补丁。
// 按槽位记录按钮组认领的触点，手指换到组内另一按钮时继续跟踪。
var buttonTouches: [window.touch.points.len]?window.touch.Capture = @splat(null);
// 每个按钮本帧的按住状态，供绘制高亮。
var heldButtons: std.EnumArray(Button, bool) = .initFill(false);
var buttonCamera: camera.Camera = .window; // 输入和绘制共用 DPI 变换。

fn initControls(value: Mode) void {
    layoutDefault();
    setModeButtons(value);
}

fn setModeButtons(value: Mode) void {
    for ([_]Button{ .up, .left, .right, .down }) |button| {
        pad.defaults.getPtr(button).hidden = value == .stick;
    }
    current = pad.defaults;
    hasPatch = false;
}

// 按当前窗口重算两侧基础形状和摇杆启动区。
pub fn layoutDefault() void {
    layoutSize = window.size;
    buttonCamera = .windowDpi();
    const size = buttonCamera.toWorld(layoutSize);
    const left: math.Vector2 = .xy(0, size.y);
    const right = size;
    const circles: std.EnumArray(Button, math.Circle) = .init(.{
        // 菜单贴齐确定键的底边，功能键贴齐确定键的右边。
        .enter = .init(right.addXY(-44, -44), 44),
        .menu = .init(right.addXY(-129.2, -32), 32),
        .extra = .init(right.addXY(-32, -129.2), 32),
        .spare = .init(right.addXY(-112, -116), 32),
        // 相邻方向按钮边缘间距约 20。
        .up = .init(left.addXY(91.4, -150.8), 32),
        .left = .init(left.addXY(32, -91.4), 32),
        .right = .init(left.addXY(150.8, -91.4), 32),
        .down = .init(left.addXY(91.4, -32), 32),
    });
    for (&defaultShapes.values, circles.values) |*shape, circle| {
        shape.* = .{ .circle = circle };
    }
    const areaSize = size.mul(.xy(0.25, 2.0 / 3.0));
    stick.defaultArea = .init(left.addY(-areaSize.y), areaSize);
}

// 更新前逐个合入补丁，本轮首次调用时自动恢复默认配置。
pub fn patch(option: Option) void {
    if (!hasPatch) current = pad.defaults;
    hasPatch = true;

    const value = current.getPtr(option.button);
    value.hidden = option.hidden;
    if (option.key) |key| value.key = key;
    if (option.label) |label| {
        value.label = if (label.len == 0) null else label;
    }
    if (option.shape) |shape| value.shape = shape;
}

fn buttonShape(option: Option) math.Shape {
    if (option.shape) |shape| return shape;
    const groupOffset = switch (option.button) {
        .up, .left, .right, .down => leftOffset,
        .enter, .menu, .extra, .spare => rightOffset,
    };
    return defaultShapes.get(option.button).offset(groupOffset.add(option.offset));
}

fn captureButton(index: usize) ?window.touch.Capture {
    const point = window.touch.points[index] orelse return null;
    if (!point.canCapture()) return null;

    const start = buttonCamera.toWorld(point.start);
    for (current.values) |option| {
        if (option.hidden or option.key == null) continue;
        if (buttonShape(option).contains(start)) return window.touch.capture(index);
    }
    return null;
}

// 未打补丁时恢复默认配置，收集本帧按住的键。
fn updateButtons() window.key.KeyBits {
    updatedFrame = window.frameCount;
    if (window.resized or !window.size.equal(layoutSize)) layoutDefault();
    if (!hasPatch) current = pad.defaults;
    hasPatch = false;

    // 只认领从按钮区域按下的触点，按住期间允许在按钮之间滑动。
    heldButtons = .initFill(false);
    for (&buttonTouches, 0..) |*slot, index| {
        var point = if (slot.*) |*press| press.update() else null;
        if (point == null) {
            slot.* = captureButton(index);
            if (slot.*) |*press| point = press.update();
        }
        const finger = point orelse continue;
        if (finger.state != .held) {
            slot.* = null;
            continue;
        }

        const pos = buttonCamera.toWorld(finger.raw);
        for (current.values, &heldButtons.values) |option, *down| {
            if (option.hidden or option.key == null) continue;
            if (buttonShape(option).contains(pos)) down.* = true;
        }
    }

    var keys: window.key.KeyBits = .empty;
    for (current.values, heldButtons.values) |option, down| {
        if (down) keys.set(@intCast(@backingInt(option.key.?)));
    }
    return keys;
}

// 主动关闭控件时，撤回本帧已提交的虚拟键。
fn resetButtons() void {
    window.key.submitVirtual(.empty);
    updatedFrame = null;
    heldButtons = .initFill(false);
    buttonTouches = @splat(null);
}

// 切换到全窗口视口和按钮使用的 DPI 相机。
fn beginControls() void {
    std.debug.assert(previousView == null);
    previousView = camera.state;
    batch.useViewport(.init(.zero, window.size), window.size);
    batch.useCamera(buttonCamera, false);
}

// 恢复进入前的视口和相机。
fn endControls() void {
    const view = previousView.?;
    batch.useViewport(view.viewRect, view.size);
    batch.useCamera(view.camera, view.snap);
    previousView = null;
}

// 两种控件共用视口、相机和文字绘制。
fn drawControls(comptime Control: type) void {
    beginControls();
    Control.drawImage();
    drawButtonText();
    endControls();
}

// 遍历可见按钮，绘制边框和填充。
fn drawButtons() void {
    for (current.values, heldButtons.values) |option, down| {
        if (option.hidden) continue;
        drawShape(buttonShape(option), down);
    }
}

// 根据按住状态选择颜色，绘制单个按钮的形状。
fn drawShape(shape: math.Shape, down: bool) void {
    // 黑白配色：普通状态为半透明黑底，按住时使用深灰底和明亮白边。
    const normalBorder = Color.gray(255, 102);
    const pressedBorder = Color.gray(255, 242);
    const normalFill = Color.gray(0, 166);
    const pressedFill = Color.gray(64, 242);
    const border = if (down) pressedBorder else normalBorder;
    const fill = if (down) pressedFill else normalFill;
    switch (shape) {
        .circle => |circle| {
            batch.drawCircle(circle.center, .{
                .size = .all(circle.radius * 2),
                .anchor = .center,
                .color = border,
            });
            batch.drawCircle(circle.center, .{
                .size = .all(circle.radius * 2 - 3),
                .anchor = .center,
                .color = fill,
            });
        },
        .rect => |rect| {
            batch.drawRect(rect, .{ .color = border });
            batch.drawRect(rect.pad(.all(1.5)), .{ .color = fill });
        },
    }
}

// 绘制按钮文字，文字流水线由调用方设置。
fn drawButtonText() void {
    for (current.values) |option| {
        if (option.hidden) continue;
        const label = option.label orelse continue;
        text.draw(label, buttonShape(option).center(), .{
            .anchor = .center,
        });
    }
}

// 摇杆模式，支持四方向按键、二维方向或原始位移。
pub const stick = struct {
    // 功能按钮的配置、启用和按键状态统一由 pad 保存。
    pub const Option = touch.Option;
    pub const patch = touch.patch;
    pub const drawText = drawButtonText;
    pub const begin = beginControls;
    pub const end = endControls;

    // 自定义启动区使用绝对界面坐标。默认区域随 leftOffset 移动。
    pub var area: ?math.Rect = null;
    var defaultArea: math.Rect = undefined;
    // 摇杆中心死区，使用界面坐标单位。
    pub var deadZone: f32 = 12;
    // 摇杆底盘半径和摇杆帽最大位移，使用界面坐标单位。
    pub var radius: f32 = 56;
    // 摇杆只跟踪一个触点，中心在本次操作中保持不变。
    var touchPress: ?window.touch.Capture = null;
    var center: math.Vector2 = .zero;
    var offset: ?math.Vector2 = null; // 原始位移，null 表示没有摇杆操作。

    // 初始化时隐藏四个方向按钮，功能按钮交给 pad 处理。
    pub fn init() void {
        initControls(.stick);
    }

    // 返回原始位移。每帧只调用一种摇杆更新方式。
    pub fn updateOffset() ?math.Vector2 {
        window.key.submitVirtual(updateControls());
        return offset;
    }

    // 死区内返回零，其他位置返回二维单位方向。
    pub fn updateDirection() math.Vector2 {
        const shift = updateOffset() orelse return .zero;
        if (shift.length2() <= deadZone * deadZone) return .zero;
        return shift.normalize();
    }

    fn updateControls() window.key.KeyBits {
        const keys = updateButtons();
        offset = updateStick();
        return keys;
    }

    // 更新摇杆和功能按钮，将位移转换为四方向按键，下一帧生效。
    pub fn update() void {
        var keys = updateControls();
        const value = offset orelse math.Vector2.zero;
        // 只取偏移较大的轴，一次仅产生一个方向。
        const horizontal = @abs(value.x) > @abs(value.y);
        const down: [4]bool = .{
            !horizontal and value.y < -deadZone,
            !horizontal and value.y > deadZone,
            horizontal and value.x < -deadZone,
            horizontal and value.x > deadZone,
        };
        const directions = [_]window.key.Code{ .UP, .DOWN, .LEFT, .RIGHT };
        for (directions, down) |key, pressed| {
            if (pressed) keys.set(@intCast(@backingInt(key)));
        }
        window.key.submitVirtual(keys);
    }

    // 空闲时捕获区域内新按下的触点，之后持续跟踪同一槽位。
    fn updateStick() ?math.Vector2 {
        if (touchPress) |*press| {
            if (press.update()) |point| if (point.state == .held) {
                return buttonCamera.toWorld(point.raw).sub(center);
            };
            touchPress = null;
        }

        const startArea = area orelse defaultArea.offset(leftOffset);
        for (window.touch.points, 0..) |slot, index| {
            const point = slot orelse continue;
            if (!point.canCapture()) continue;
            const start = buttonCamera.toWorld(point.start);
            if (!startArea.contains(start)) continue;

            const press = window.touch.capture(index) orelse continue;
            if (point.state != .held) continue;
            touchPress = press;
            center = start;
            return buttonCamera.toWorld(point.raw).sub(center);
        }
        return null;
    }

    // 场景切换前释放功能按键和摇杆产生的方向键，并结束摇杆操作。
    pub fn reset() void {
        pad.reset();
        touchPress = null;
        offset = null;
    }

    // 在窗口坐标下绘制图形和文字。
    pub fn draw() void {
        drawControls(@This());
    }

    // 复用 pad 绘制功能按钮，操作时额外绘制浮动摇杆。
    pub fn drawImage() void {
        pad.drawImage();
        const value = offset orelse return;
        std.debug.assert(radius > 0);
        // 先用长度平方判断越界，仅越界时开根号，输入仍保留原始位移。
        var shift = value;
        const len2 = value.length2();
        if (len2 > radius * radius) shift = value.scale(radius / @sqrt(len2));
        pad.drawShape(.{ .circle = .init(center, radius) }, false);
        pad.drawShape(.{ .circle = .init(center.add(shift), 26) }, true);
    }
};
