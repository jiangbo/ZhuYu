const std = @import("std");
const sk = @import("sokol");

const window = @import("window.zig");
const camera = @import("camera.zig");
const Camera = camera.Camera;
const enums = @import("internal/core.zig").enums;
const math = @import("internal/math.zig");
const platform = @import("internal/platform.zig");
const batch = @import("batch.zig");
const text = @import("text.zig");
const graphics = @import("graphics.zig");

const Binding = window.input.Binding;
const Color = graphics.Color;
const Circle = math.Circle;
const RoundRect = math.RoundRect;
const Vector2 = math.Vector2;

const hasTouch = platform.isMobile or platform.isWeb;
// 桌面仅保留鼠标槽位，其他平台的鼠标槽位紧跟真实触点。
const mouseIndex = if (hasTouch) (sk.app.Event{}).touches.len else 0;

pub const Point = struct {
    id: usize, // 真实触点使用系统标识，鼠标固定为 0。
    start: Vector2, // 按下时的原始像素坐标，后续保持不变。
    startTime: u64 = 0, // 按下时的 Sokol 计时刻度。
    endTime: u64 = 0,
    raw: Vector2, // 原始像素坐标。
    maxDistance2: f32 = 0, // 从按下位置出发的最大原始像素距离平方。
    // 帧开始时更新的游戏逻辑坐标，新触点在换算前不命中 UI。
    pos: Vector2 = Vector2.inf.neg(),
    state: enum { held, ended, cancelled } = .held, // 当前触点状态。
    began: bool = true, // 本帧是否按下。
    /// 捕获保留到触点移除，避免松手那一帧被下层控件读到。
    captured: bool = false,

    /// 按下位置，使用与 pos 相同的游戏逻辑坐标。
    pub fn startPosition(self: Point) Vector2 {
        return camera.pixel.toLogic(self.start);
    }

    /// 返回本帧的逻辑坐标按压快照，取消时返回 .none。
    pub fn press(self: Point) Press {
        if (self.state == .cancelled) return .{};
        return .{
            .phase = Press.phaseOf(self.began, self.state == .ended),
            .start = self.startPosition(),
            .pos = self.pos,
        };
    }

    /// 按压持续秒数，松手后以松手时间为准，取消时返回 null。
    pub fn duration(self: Point) ?f32 {
        const end = switch (self.state) {
            .held => sk.time.now(),
            .ended => self.endTime,
            .cancelled => return null,
        };
        return @floatCast(sk.time.sec(sk.time.diff(end, self.startTime)));
    }

    // 只认领本帧按下的触点，同帧松手仍可认领。
    pub fn canCapture(self: Point) bool {
        return self.began and !self.captured and self.state != .cancelled;
    }

    fn move(self: *Point, raw: Vector2) void {
        self.raw = raw;
        const distance2 = raw.sub(self.start).length2();
        self.maxDistance2 = @max(self.maxDistance2, distance2);
    }
};

/// 单个触点的本帧按压。start 和 pos 均为窗口逻辑坐标。
pub const Press = struct {
    pub const Phase = enum { none, began, held, released, tap };

    phase: Phase = .none,
    start: Vector2 = .zero,
    pos: Vector2 = .zero,

    /// 同帧按下并松开为 tap。取消或无输入时由调用方使用 .none。
    pub fn phaseOf(started: bool, ended: bool) Phase {
        if (started) return if (ended) .tap else .began;
        return if (ended) .released else .held;
    }

    pub fn began(self: Press) bool {
        return self.phase == .began or self.phase == .tap;
    }

    pub fn down(self: Press) bool {
        return self.phase == .began or self.phase == .held;
    }

    pub fn released(self: Press) bool {
        return self.phase == .released or self.phase == .tap;
    }
};

pub const Capture = struct {
    index: usize,
    frame: u64, // 上次认领或成功读取的帧。

    fn get(self: Capture) ?*const Point {
        const point = &(slots[self.index] orelse return null);
        // 跳过更新可能漏掉新触点的 began，旧跟踪无法确认槽位归属。
        if (!point.captured or platform.frameCount() -% self.frame > 1) return null;
        if (point.began and platform.frameCount() != self.frame) return null;
        return point;
    }

    /// 查询触点是否仍可读取，保留上次读取的帧号。
    pub fn alive(self: Capture) bool {
        return self.get() != null;
    }

    /// 查询有效触点是否仍按着，保留上次读取的帧号。
    pub fn held(self: Capture) bool {
        return if (self.get()) |point| point.state == .held else false;
    }

    /// 本次按压是否来自鼠标左键。
    pub fn isMouse(self: Capture) bool {
        return self.index == mouseIndex;
    }

    /// 查询按压持续秒数，触点取消或捕获失效时返回 null。
    pub fn duration(self: Capture) ?f32 {
        const point = self.get() orelse return null;
        return point.duration();
    }

    /// 每帧读取同一次按压，松开和取消的触点仍可读取到帧末。
    pub fn update(self: *Capture) ?*const Point {
        const point = self.get() orelse return null;
        self.frame = platform.frameCount();
        return point;
    }
};

// 区域内的触摸状态，包含鼠标左键。
pub const State = struct {
    held: bool = false,
    pressed: bool = false,
    released: bool = false,
};

// 真实触点之后是鼠标左键，结束的触点保留到帧末。
var slots: [mouseIndex + 1]?Point = @splat(null);
// 本帧有触点按下、移动，或逻辑位置因视口变化而改变。
var moved: bool = false;

/// 返回只读触点槽位，索引可传给 capture。
pub fn points() []const ?Point {
    return &slots;
}

pub const gesture = struct {
    pub const Kind = enum { tap, doubleTap, hold, drag, swipe, pinch };

    // 帧末判定的结果在下一帧可读。位置和位移使用游戏逻辑坐标。
    /// 单击在松手时确认，值为松手位置。
    pub var tap: ?Vector2 = null;
    /// 双击返回第二次松手的位置。只启用双击时，第一下只参与配对。
    pub var doubleTap: ?Vector2 = null;
    /// 按住达到长按阈值时触发一次，值为触发位置。
    pub var hold: ?Vector2 = null;
    /// 快速划动松手时的累计位移。
    pub var swipe: ?Vector2 = null;
    /// 拖动期间的累计位移，松手时可与 swipe 同时有效。
    pub var drag: ?Vector2 = null;
    /// 当前帧的双指距离倍率。无可用结果时为 null，距离不变时为 1。
    pub var pinch: ?f32 = null;

    const Track = struct {
        index: usize,
        startTime: u64,
        kind: enum { pending, hold, drag } = .pending,
    };
    var enabled: std.EnumSet(Kind) = .empty;
    var track: ?Track = null;
    var lastTap: ?struct { raw: Vector2, time: u64, mouse: bool } = null;
    var pinchTrack: union(enum) {
        idle: ?u64, // 重置输入的当帧跳过配对。
        active: struct { fingers: [2]Capture, distance: f32 },
    } = .{ .idle = null };

    /// 所有手势默认关闭。只设置列出的手势，关闭时清除对应结果。
    /// 已认领的触点保留到松手。
    pub fn setEnabled(kinds: []const Kind, value: bool) void {
        for (kinds) |kind| {
            if (gesture.enabled.contains(kind) == value) continue;
            gesture.enabled.setPresent(kind, value);
            switch (kind) {
                .pinch => resetPinch(null),
                inline else => |k| if (!value) {
                    @field(gesture, @tagName(k)) = null;
                    if (k == .doubleTap) lastTap = null;
                },
            }
        }
        // 最后一项单指手势关闭后，结束触点跟踪。
        if (!value and gesture.enabled.subsetOf(.initOne(.pinch))) track = null;
    }

    fn resetPinch(frame: ?u64) void {
        pinch = null;
        pinchTrack = .{ .idle = frame };
    }

    fn capturePinch() void {
        switch (pinchTrack) {
            .active => return,
            .idle => |frame| if (frame == platform.frameCount()) return,
        }

        var first: ?usize = null;
        for (slots[0..mouseIndex], 0..) |slot, index| {
            const point = slot orelse continue;
            if (point.captured or point.state != .held) continue;
            if (first) |other| {
                const earlier = slots[other].?;
                // 至少有一根手指在本帧按下才建立新手势。
                if (!point.began and !earlier.began) continue;
                pinchTrack = .{ .active = .{
                    .fingers = .{ claim(other), claim(index) },
                    .distance = earlier.raw.sub(point.raw).length(),
                } };
                return;
            }
            first = index;
        }
    }

    fn updatePinch() ?f32 {
        if (pinchTrack != .active) return null;
        const active = &pinchTrack.active;
        var positions: [2]Vector2 = undefined;
        for (&active.fingers, &positions) |*finger, *position| {
            const point = finger.update();
            if (point == null or point.?.state != .held) {
                pinchTrack = .{ .idle = null };
                return null;
            }
            position.* = point.?.raw;
        }

        const distance = positions[0].sub(positions[1]).length();
        const previous = active.distance;
        active.distance = distance;
        if (window.resized or @min(distance, previous) < 1) return null;
        return distance / previous;
    }

    fn clearSingle() void {
        tap, doubleTap, hold, swipe, drag = .{ null, null, null, null, null };
    }

    // UI 和捏合完成认领后，再处理单指手势和本帧松手的触点。
    fn updateSingle() void {
        if (gesture.enabled.subsetOf(.initOne(.pinch))) return;
        clearSingle();
        const active = if (window.mouse.blocked) slots[0..mouseIndex] else &slots;
        if (track) |*session| tracked: {
            const point = slots[session.index] orelse break :tracked;
            if (point.startTime != session.startTime or point.state == .cancelled) {
                break :tracked;
            }
            const unavailable = point.captured or session.index >= active.len;
            if (session.kind == .pending and unavailable) break :tracked;
            updatePoint(session, point);
            return;
        }
        if (track != null) {
            track = null;
            lastTap = null;
        }

        for (active, 0..) |slot, index| {
            const point = slot orelse continue;
            if (!point.canCapture()) continue;
            track = .{ .index = index, .startTime = point.startTime };
            updatePoint(&track.?, point);
            return;
        }
    }

    fn updatePoint(session: *Track, point: Point) void {
        const dpi = window.dpi();
        const limit = 10 * dpi;
        const dragged = session.kind == .drag or point.maxDistance2 >= limit * limit;
        const travel = point.raw.sub(point.start);
        const delta = travel.div(camera.pixel.scale());
        const elapsed = point.duration().?;

        if (point.state == .ended) {
            const kind = session.kind;
            const mouse = session.index == mouseIndex;
            track = null;
            if (kind == .hold) return;
            if (dragged) {
                if (gesture.enabled.contains(.drag)) drag = delta;
                if (gesture.enabled.contains(.swipe) and elapsed <= 0.4) {
                    const distance = @max(40, elapsed * 400) * dpi;
                    if (travel.length2() >= distance * distance) swipe = delta;
                }
                lastTap = null;
            } else if (elapsed <= 0.3) {
                finishTap(point, mouse, dpi);
            } else lastTap = null;
            return;
        }

        if (session.kind == .pending) {
            if (dragged) {
                // 只开启滑动时，等待松手判定，期间仍允许捏合认领。
                if (!gesture.enabled.contains(.drag)) return;
                session.kind = .drag;
            } else if (gesture.enabled.contains(.hold) and elapsed >= 0.6) {
                session.kind = .hold;
                hold = point.pos;
            } else return;
            _ = claim(session.index);
            lastTap = null;
        }
        if (session.kind == .drag and gesture.enabled.contains(.drag)) drag = delta;
    }

    fn finishTap(point: Point, mouse: bool, dpi: f32) void {
        if (lastTap) |previous| {
            const follows = point.startTime >= previous.time;
            const interval = sk.time.sec(sk.time.diff(point.startTime, previous.time));
            const range = 24 * dpi;
            const close = point.raw.sub(previous.raw).length2() <= range * range;
            if (mouse == previous.mouse and follows and interval <= 0.3 and close) {
                doubleTap = point.pos;
                lastTap = null;
                return;
            }
        }
        if (gesture.enabled.contains(.tap)) tap = point.pos;
        if (gesture.enabled.contains(.doubleTap)) {
            lastTap = .{ .raw = point.raw, .time = point.endTime, .mouse = mouse };
        }
    }
};

/// 认领本帧按下的触点，优先级由调用方的更新顺序决定。
/// 仅允许在绘制期之外调用。
pub fn capture(index: usize) ?Capture {
    std.debug.assert(!camera.drawing);
    if (index >= slots.len) return null;
    if (index == mouseIndex and window.mouse.blocked) return null;
    const point = &(slots[index] orelse return null);
    if (!point.canCapture()) return null;
    return claim(index);
}

/// 认领按下位置在区域内的首个可用新触点，包含鼠标左键和同帧点击。
pub fn captureIn(area: anytype) ?Capture {
    std.debug.assert(!camera.drawing);
    const active = if (window.mouse.blocked) slots[0..mouseIndex] else &slots;
    for (active, 0..) |slot, index| {
        const point = slot orelse continue;
        if (!point.canCapture()) continue;
        if (area.contains(point.startPosition())) return claim(index);
    }
    return null;
}

/// 认领本帧剩余的新触点（含鼠标左键），保留已有捕获。
pub fn block() void {
    for (0..slots.len) |index| _ = capture(index);
}

fn claim(index: usize) Capture {
    slots[index].?.captured = true;
    if (index == mouseIndex) window.key.block(&.{.MOUSE_LEFT});
    return .{ .index = index, .frame = platform.frameCount() };
}

// 根据系统触点 ID 查找真实触点，不搜索鼠标槽位。
fn find(id: usize) ?*Point {
    for (slots[0..mouseIndex]) |*slot| {
        const point = &(slot.* orelse continue);
        if (point.id == id and point.state == .held) return point;
    }
    return null;
}

// 查询任意触摸或鼠标左键是否释放，包含黑边。
pub fn anyReleased() bool {
    for (slots) |slot| {
        const point = slot orelse continue;
        if (point.state == .ended) return true;
    }
    return false;
}

// 按游戏逻辑坐标查询区域内未捕获的触摸和鼠标左键。
pub fn query(area: anytype) State {
    var result: State = .{};
    const active = if (window.mouse.blocked) slots[0..mouseIndex] else &slots;
    for (active) |slot| {
        const point = slot orelse continue;
        if (point.captured or !area.contains(point.pos)) continue;
        result.held = result.held or point.state == .held;
        result.pressed = result.pressed or point.began;
        result.released = result.released or point.state == .ended;
    }
    return result;
}

pub fn handleWindowEvent(ev: *const window.Event) void {
    switch (ev.type) {
        .MOUSE_MOVE => {
            if (slots[mouseIndex]) |*point| {
                if (point.state != .held) return;
                point.move(.xy(ev.mouse_x, ev.mouse_y));
                moved = true;
            }
        },
        .MOUSE_DOWN, .MOUSE_UP => {
            if (ev.mouse_button != .LEFT) return;

            // 鼠标左键固定使用最后一个槽位，结束后同样保留到帧末。
            const raw: Vector2 = .xy(ev.mouse_x, ev.mouse_y);
            if (ev.type == .MOUSE_DOWN) {
                slots[mouseIndex] = .{
                    .id = 0,
                    .start = raw,
                    .raw = raw,
                    .startTime = sk.time.now(),
                };
            } else {
                const point = &(slots[mouseIndex] orelse return);
                if (point.state != .held) return;
                point.move(raw);
                point.endTime = sk.time.now();
                point.state = .ended;
            }
            moved = true;
        },
        .TOUCHES_BEGAN, .TOUCHES_MOVED, .TOUCHES_ENDED, .TOUCHES_CANCELLED => {
            if (!hasTouch) return;
            window.input.lastDevice = .touch;
            const time = sk.time.now();
            for (ev.touches[0..@intCast(ev.num_touches)]) |point| {
                if (!point.changed) continue;
                const raw: Vector2 = .xy(point.pos_x, point.pos_y);
                if (ev.type == .TOUCHES_BEGAN) {
                    // 真实触点不使用鼠标槽位，ID 不作为数组索引。
                    const index = for (slots[0..mouseIndex], 0..) |slot, i| {
                        if (slot == null) break i;
                    } else continue;
                    window.input.press.pressed = true;
                    moved = true;
                    slots[index] = .{
                        .id = point.identifier,
                        .start = raw,
                        .raw = raw,
                        .startTime = time,
                    };
                    continue;
                }

                const saved = find(point.identifier) orelse continue;
                saved.move(raw);
                moved = true;
                switch (ev.type) {
                    .TOUCHES_MOVED => {},
                    .TOUCHES_ENDED => {
                        window.input.press.released = true;
                        saved.endTime = time;
                        saved.state = .ended;
                    },
                    .TOUCHES_CANCELLED => {
                        window.input.press.cancelled = true;
                        saved.state = .cancelled;
                    },
                    else => unreachable,
                }
            }
        },
        else => {},
    }
}

pub fn anyMoved() bool {
    return moved;
}

pub fn beginInput(viewChanged: bool) void {
    moved = moved or viewChanged;
    if (moved) {
        for (&slots) |*slot| {
            if (slot.*) |*point| point.pos = camera.pixel.toLogic(point.raw);
        }
    }
    if (slots[mouseIndex]) |point| {
        if (point.captured) window.key.block(&.{.MOUSE_LEFT});
    }
    // 已认领的两指使用最新坐标，游戏当帧就能读到倍率。
    if (hasTouch and gesture.enabled.contains(.pinch)) {
        gesture.pinch = gesture.updatePinch();
    }
}

pub fn endInput() void {
    moved = false;
    if (hasTouch and gesture.enabled.contains(.pinch)) {
        // 游戏内的 UI 和手柄先认领，双指手势使用剩余触点。
        gesture.capturePinch();
        gesture.pinch = null;
    }
    gesture.updateSingle();

    // 帧末清理结束的触点，其余触点保留位置并清除本帧变化。
    for (&slots) |*slot| {
        if (slot.*) |*point| {
            point.began = false;
            if (point.state != .held) slot.* = null;
        }
    }
}

pub fn resetInput() void {
    slots = @splat(null);
    moved = false;
    gesture.clearSingle();
    gesture.track, gesture.lastTap = .{ null, null };
    if (hasTouch) gesture.resetPinch(platform.frameCount());
}

/// 可在方向按钮和摇杆之间切换的触屏手柄。配置和交互状态由实例持有。
pub const Gamepad = struct {
    pub const Mode = enum { pad, stick };
    // 按钮角色固定，绑定和显示文字由调用方配置。
    pub const Button = enum { enter, menu, action, extra, up, left, right, down };

    pub const Option = struct {
        // 无绑定时仍可直接查询按钮状态。
        binding: ?Binding = null,
        label: text.Ref = .empty,
        image: ?graphics.Image = null, // 缺省绘制默认背景。
        pressedImage: ?graphics.Image = null, // 缺省沿用常态图片。
        shape: ?math.Shape = null, // 缺省使用该角色的默认形状。
        // 默认形状的偏移使用界面坐标。
        offset: Vector2 = .zero,
        visible: bool = true,

        pub const hidden: Option = .{ .visible = false };

        pub fn initKey(code: window.key.Code, label: []const u8) Option {
            return .{
                .binding = .{ .key = code },
                .label = .{ .text = label },
            };
        }

        pub fn initAction(id: window.action.Action, label: []const u8) Option {
            return .{
                .binding = .{ .action = id },
                .label = .{ .text = label },
            };
        }
    };

    pub const Colors = struct {
        fill: Color = .gray(0, 128),
        border: Color = .gray(255, 130),
        pressedFill: Color = .gray(64, 242),
        pressedBorder: Color = .gray(255, 242),
        text: Color = .white,
    };

    /// 按钮配置由输入和绘制共用。在 update 前修改影响输入的字段。
    /// 同时修改绑定和文字时，在 update 前一起设置。
    buttons: std.EnumArray(Button, Option) = .init(.{
        .enter = .initKey(.F, "确定"),
        .menu = .initKey(.E, "菜单"),
        .action = .initKey(.G, "功能"),
        .extra = .hidden,
        .up = .initKey(.UP, "上"),
        .left = .initKey(.LEFT, "左"),
        .right = .initKey(.RIGHT, "右"),
        .down = .initKey(.DOWN, "下"),
    }),
    /// 按钮和摇杆共用的配色。
    colors: Colors = .{},
    // 对应两侧默认控件组的界面坐标偏移。
    leftOffset: Vector2 = .xy(10, -10),
    rightOffset: Vector2 = .xy(-56, -40),
    stick: struct {
        // 自定义启动区使用绝对界面坐标。
        area: ?math.Rect = null,
        deadZone: f32 = 12, // 使用界面坐标单位。
        radius: f32 = 56, // 绘制半径，原始位移可超过此距离。
        // 选择摇杆输出。none 时仍可直接查询摇杆状态。
        emit: enum { none, bindings, stick } = .bindings,
        active: ?struct { press: Capture, center: Vector2, offset: Vector2 } = null,
    } = .{},

    mode: Mode,
    enabled: bool,
    buttonState: ButtonState = .{},
    stickState: ButtonState = .{},
    buttonCamera: Camera = .window,
    buttonTouches: [slots.len]?Capture = @splat(null),

    const ButtonSet = std.EnumSet(Button);
    const ButtonState = struct {
        frame: ?u64 = null,
        held: ButtonSet = .empty,
        previous: ButtonSet = .empty,

        fn update(self: *ButtonState, next: ButtonSet) void {
            const frame = platform.frameCount();
            if (self.frame != frame) {
                self.previous = if (self.frame == frame -% 1) self.held else .empty;
            }
            self.frame = frame;
            self.held = next;
        }
    };

    /// 引擎初始化后创建实例。平台可能没有实体键盘时默认启用。
    pub fn init(mode: Mode) Gamepad {
        return .{ .mode = mode, .enabled = window.key.mayNotHave };
    }

    /// 在更新前切换方向输入。清除本实例的交互状态，保留按钮配置。
    /// 旧模式认领的触点仍保留到松手，避免同一次按压触发新模式。
    pub fn setMode(self: *Gamepad, mode: Mode) void {
        if (self.mode == mode) return;
        self.reset();
        self.mode = mode;
    }

    pub fn setEnabled(self: *Gamepad, enabled: bool) void {
        if (self.enabled and !enabled) self.reset();
        self.enabled = enabled;
    }

    /// 判断待设置的绑定是否与当前绑定不同。
    pub fn bindingChanged(self: *const Gamepad, role: Button, binding: ?Binding) bool {
        return !std.meta.eql(self.buttons.get(role).binding, binding);
    }

    /// 查询当帧状态。摇杆方向由 updateStick 更新。
    pub fn held(self: *const Gamepad, role: Button) bool {
        const state = self.stateFor(role);
        return state.frame == platform.frameCount() and
            state.held.contains(role);
    }

    pub fn pressed(self: *const Gamepad, role: Button) bool {
        const state = self.stateFor(role);
        return state.frame == platform.frameCount() and
            state.held.contains(role) and
            !state.previous.contains(role);
    }

    pub fn released(self: *const Gamepad, role: Button) bool {
        const state = self.stateFor(role);
        return state.frame == platform.frameCount() and
            state.previous.contains(role) and
            !state.held.contains(role);
    }

    fn stateFor(self: *const Gamepad, role: Button) *const ButtonState {
        const useStickState = self.mode == .stick and isDirection(role);
        return if (useStickState) &self.stickState else &self.buttonState;
    }

    /// 停止跟踪所有已捕获的按钮触点，松手后重新按下才能触发。
    /// 不影响摇杆、本帧按钮状态和已提交的输入。
    pub fn cancelButtons(self: *Gamepad) void {
        self.buttonTouches = @splat(null);
    }

    /// 清除实例的交互状态。
    pub fn reset(self: *Gamepad) void {
        self.buttonState = .{};
        self.stickState = .{};
        self.cancelButtons();
        self.stick.active = null;
    }

    /// 先更新按钮再更新摇杆，绑定输入下一帧生效。
    pub fn update(self: *Gamepad) void {
        self.updateButtons();
        self.updateStick();
    }

    /// 单独更新摇杆，可以在按钮和其他控件认领触点后调用。
    pub fn updateStick(self: *Gamepad) void {
        if (!self.enabled or self.mode != .stick) return;
        var directions: ButtonSet = .empty;
        defer {
            self.stickState.update(directions);
            if (self.stick.emit == .stick)
                window.action.submitStick(self.stickValue());
        }
        self.buttonCamera = window.dpiCamera();
        self.trackStick();
        const shift = self.stickOffset() orelse return;

        // 先按圆形死区判定，再取偏移较大的轴，一次仅产生一个方向。
        const deadZone = self.stick.deadZone;
        if (shift.length2() <= deadZone * deadZone) return;
        const direction = math.Direction.fromVector(shift) orelse return;
        const button = enums.fromTag(Button, direction);
        directions.insert(button);
        if (self.stick.emit == .bindings) self.submitBinding(button);
    }

    /// 读取最近一次采样的摇杆位移，单位为界面坐标。空闲时返回 null。
    pub fn stickOffset(self: *const Gamepad) ?Vector2 {
        return if (self.stick.active) |active| active.offset else null;
    }

    /// 读取当帧的摇杆方向和力度，死区内返回零。
    pub fn stickValue(self: *const Gamepad) Vector2 {
        if (self.stickState.frame != platform.frameCount()) return .zero;
        const shift = self.stickOffset() orelse return .zero;
        const deadZone = self.stick.deadZone;
        const range = self.stick.radius - deadZone;
        std.debug.assert(deadZone >= 0 and range > 0);
        const length = shift.length();
        if (length <= deadZone) return .zero;
        const strength = @min(length - deadZone, range) / range;
        return shift.scale(strength / length);
    }

    /// 读取最近一次采样的摇杆单位方向，死区内返回零。
    pub fn stickDirection(self: *const Gamepad) Vector2 {
        const shift = self.stickOffset() orelse return .zero;
        const deadZone = self.stick.deadZone;
        if (shift.length2() <= deadZone * deadZone) return .zero;
        return shift.normalize();
    }

    // 方向按钮相对左下角，其余按钮相对右下角。
    const defaultCircles: std.EnumArray(Button, math.Circle) = .init(.{
        // 菜单在确定键上方，功能键在左侧。
        .enter = .init(.xy(-44, -44), 44),
        .menu = .init(.xy(-32, -129.2), 32),
        .action = .init(.xy(-129.2, -32), 32),
        .extra = .init(.xy(-110, -110), 32),
        // 相邻方向按钮边缘间距约 20。
        .up = .init(.xy(91.4, -150.8), 32),
        .left = .init(.xy(32, -91.4), 32),
        .right = .init(.xy(150.8, -91.4), 32),
        .down = .init(.xy(91.4, -32), 32),
    });

    fn isDirection(role: Button) bool {
        return switch (role) {
            .up, .left, .right, .down => true,
            .enter, .menu, .action, .extra => false,
        };
    }

    // 摇杆模式隐藏方向按钮，仍可读取它们的绑定。
    fn visible(self: *const Gamepad, role: Button, option: Option) bool {
        return option.visible and (self.mode == .pad or !isDirection(role));
    }

    fn buttonShape(self: *const Gamepad, role: Button, option: Option) math.Shape {
        if (option.shape) |shape| return shape;
        const size = window.dpiSize();
        const onLeft = isDirection(role);
        const anchor = if (onLeft) Vector2.xy(0, size.y) else size;
        const groupOffset = if (onLeft) self.leftOffset else self.rightOffset;
        const circle = defaultCircles.get(role).offset(anchor);
        return .{ .circle = circle.offset(groupOffset.add(option.offset)) };
    }

    fn captureButton(self: *const Gamepad, index: usize) ?Capture {
        const point = slots[index] orelse return null;
        if (!point.canCapture()) return null;
        const start = self.buttonCamera.toWorld(point.start);
        for (std.enums.values(Button)) |role| {
            const option = self.buttons.get(role);
            if (!self.visible(role, option)) continue;
            if (self.buttonShape(role, option).contains(start)) return capture(index);
        }
        return null;
    }

    /// 单独更新按钮，和摇杆各自向下一帧提交绑定输入。
    pub fn updateButtons(self: *Gamepad) void {
        if (!self.enabled) return;
        self.buttonCamera = window.dpiCamera();

        // 在按钮区域按下后，允许保持按住并滑到其他按钮。
        var buttons: ButtonSet = .empty;
        for (&self.buttonTouches, 0..) |*slot, index| {
            var point = if (slot.*) |*press| press.update() else null;
            if (point == null) {
                slot.* = self.captureButton(index);
                if (slot.*) |*press| point = press.update();
            }
            const finger = point orelse continue;
            if (finger.state != .held) {
                slot.* = null;
                continue;
            }

            const pos = self.buttonCamera.toWorld(finger.raw);
            for (std.enums.values(Button)) |role| {
                const option = self.buttons.get(role);
                if (!self.visible(role, option)) continue;
                if (!self.buttonShape(role, option).contains(pos)) continue;
                buttons.insert(role);
            }
        }
        self.buttonState.update(buttons);
        var heldButtons = buttons.iterator();
        while (heldButtons.next()) |role| self.submitBinding(role);
    }

    fn submitBinding(self: *const Gamepad, role: Button) void {
        const binding = self.buttons.get(role).binding orelse return;
        binding.submit();
    }

    // 摇杆认领在启动区内按下的触点，按住期间沿用同一个中心。
    fn trackStick(self: *Gamepad) void {
        if (self.stick.active) |*active| {
            if (active.press.update()) |point| if (point.state == .held) {
                active.offset = self.buttonCamera.toWorld(point.raw).sub(active.center);
                return;
            };
            self.stick.active = null;
        }

        for (slots, 0..) |slot, index| {
            const point = slot orelse continue;
            if (!point.canCapture() or point.state != .held) continue;
            const area = self.stick.area orelse blk: {
                const size = window.dpiSize();
                const areaSize = size.mul(.xy(0.25, 2.0 / 3.0));
                const origin = Vector2.xy(0, size.y - areaSize.y).add(self.leftOffset);
                break :blk math.Rect.init(origin, areaSize);
            };
            const start = self.buttonCamera.toWorld(point.start);
            if (!area.contains(start)) continue;
            const press = capture(index) orelse continue;
            self.stick.active = .{
                .press = press,
                .center = start,
                .offset = self.buttonCamera.toWorld(point.raw).sub(start),
            };
            return;
        }
    }

    /// 切换到手柄视口，返回的旧状态可用 batch.useViewState 恢复。
    pub fn begin(self: *const Gamepad) ?batch.ViewState {
        const frame = platform.frameCount();
        const buttonsUpdated = self.buttonState.frame == frame;
        if (!buttonsUpdated and self.stickState.frame != frame) return null;
        const size = window.size();
        return batch.useViewState(.{
            .camera = self.buttonCamera,
            .size = size,
            .viewRect = .init(.zero, size),
        });
    }

    pub fn draw(self: *const Gamepad) void {
        const previous = self.begin() orelse return;
        defer _ = batch.useViewState(previous);
        self.drawImage();
        self.drawText();
    }

    pub fn drawImage(self: *const Gamepad) void {
        if (self.buttonState.frame == platform.frameCount()) {
            for (std.enums.values(Button)) |role| {
                const option = self.buttons.get(role);
                if (!self.visible(role, option)) continue;
                const down = self.buttonState.held.contains(role);
                const shape = self.buttonShape(role, option);
                const pressedImage = if (down) option.pressedImage else null;
                if (pressedImage orelse option.image) |sprite| {
                    const rect = shape.toRect();
                    batch.drawImage(sprite, rect.min, .{ .size = rect.size });
                } else self.drawShape(shape, down);
            }
        }
        if (self.stickState.frame != platform.frameCount()) return;
        const active = self.stick.active orelse return;
        var shift = active.offset;
        const radius = self.stick.radius;
        std.debug.assert(radius > 0);
        // 摇杆帽只在底盘内绘制，输入仍使用完整位移。
        const len2 = shift.length2();
        if (len2 > radius * radius) shift = shift.scale(radius / @sqrt(len2));
        const center = active.center;
        self.drawShape(.{ .circle = .init(center, radius) }, false);
        self.drawShape(.{ .circle = .init(center.add(shift), 26) }, true);
    }

    /// 绘制按钮文字，文字流水线由调用方设置。
    pub fn drawText(self: *const Gamepad) void {
        if (self.buttonState.frame != platform.frameCount()) return;
        for (std.enums.values(Button)) |role| {
            const option = self.buttons.get(role);
            if (!self.visible(role, option)) continue;
            const label = option.label.toText();
            if (label.len == 0) continue;
            const center = self.buttonShape(role, option).center();
            text.draw(label, center, .{
                .anchor = .center,
                .color = self.colors.text,
            });
        }
    }

    fn drawShape(self: *const Gamepad, shape: math.Shape, down: bool) void {
        const border = if (down) self.colors.pressedBorder else self.colors.border;
        const fill = if (down) self.colors.pressedFill else self.colors.fill;
        const option = batch.ShapeOption{ .color = fill };
        const ring = 2;
        switch (shape) {
            .circle => |circle| {
                const center = circle.center;
                if (down) {
                    const outer = Circle.init(center, circle.radius + ring);
                    batch.drawShape(outer, option);
                }
                batch.drawShape(circle, .{ .color = border });
                const innerRadius = circle.radius - 1.5;
                if (innerRadius > 0) {
                    const inner = Circle.init(center, innerRadius);
                    batch.drawShape(inner, option);
                }
            },
            .rect => |rect| {
                if (down) batch.drawShape(rect.pad(.all(-ring)), option);
                batch.drawShape(rect, .{ .color = border });
                batch.drawShape(rect.pad(.all(1.5)), option);
            },
            .roundRect => |round| {
                const rect = round.rect;
                const radius = round.radius;
                if (down) {
                    const outer = RoundRect.init(rect.pad(.all(-ring)), radius + ring);
                    batch.drawShape(outer, option);
                }
                batch.drawShape(round, .{ .color = border });
                const inner = rect.pad(.all(1.5));
                if (inner.size.x > 0 and inner.size.y > 0) {
                    const inset = RoundRect.init(inner, @max(0, radius - 1.5));
                    batch.drawShape(inset, option);
                }
            },
        }
    }
};
