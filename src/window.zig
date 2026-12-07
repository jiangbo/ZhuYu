const std = @import("std");
const builtin = @import("builtin");
const sk = @import("sokol");

const platform = @import("internal/platform.zig");
const core = @import("internal/core.zig");
const math = @import("internal/math.zig");
const assets = @import("assets.zig");
const audio = @import("audio.zig");
const camera = @import("camera.zig");
const touch = @import("touch.zig");

const Vector = math.Vector;
const Direction = math.Direction;

pub const Event = sk.app.Event;

pub const InputDevice = enum { keyboard, mouse, touch, gamepad };

/// 最近收到输入的设备。实体手柄在窗口事件之后采样。
pub var lastDevice: InputDevice = .keyboard;

/// 缩放模式枚举
pub const ScaleEnum = enum {
    none, // 无缩放，使用原始尺寸
    stretch, // 拉伸缩放，忽略宽高比填满屏幕
    fit, // 适配缩放，保持宽高比可能有黑边
    fill, // 填充缩放，保持宽高比可能超出屏幕
    integer, // 整数缩放，整数倍数（无滤镜失真）
};

pub const Option = struct {
    pack: ?assets.Pack = null,
    logicSize: ?Vector = null, // 默认游戏逻辑尺寸，省略时使用请求的窗口尺寸。
    scaleEnum: ScaleEnum = .stretch, // 缩放模式
    disableIME: bool = true, // 禁用输入法
    enableClipboard: bool = false, // 启用系统剪贴板
    alignment: Vector = .center, // 对齐方式
    gamepad: bool = false, // 启用实体手柄输入。
    callbacks: Callbacks,
};

pub const Callbacks = struct {
    init: ?fn (std.mem.Allocator) void = null,
    event: fn (*const Event) void = handleEvent,
    frame: fn (f32) void,
    deinit: ?fn () void = null,
};

pub var size: Vector = .zero; // 实际窗口渲染像素尺寸，包含黑边，随窗口变化。
// 默认游戏画面在窗口中的像素区域，由缩放模式计算，不随绘制切换而改变。
pub var viewRect: math.Rect = .zero;
pub var scale: Vector = .one; // 默认游戏画面从逻辑坐标到窗口像素的比例。
var scaleEnum: ScaleEnum = undefined;
var alignment: Vector = undefined;
var focused: bool = true;

// 请求的窗口尺寸在高 DPI 下不等于实际渲染像素。
pub fn run(title: [:0]const u8, size_: Vector, comptime option: Option) void {
    sk.time.setup();
    scaleEnum = option.scaleEnum;
    alignment = option.alignment;
    camera.init(option.logicSize orelse size_);
    viewRect = .init(.zero, camera.size);

    const cb = Handler(option);
    const desc: sk.app.Desc = .{
        .window_title = title,
        .width = @intFromFloat(size_.x),
        .height = @intFromFloat(size_.y),
        .depth_format = .NONE,
        .init_cb = cb.init,
        .event_cb = cb.event,
        .frame_cb = cb.frame,
        .cleanup_cb = cb.deinit,
        .android = if (builtin.abi.isAndroid() and option.gamepad)
            .{ .native_event_cb = platform.backend.gamepad.handleEvent }
        else
            .{},
        .allocator = assets.sokolAllocator(sk.app.Allocator),
        .high_dpi = true,
        .enable_clipboard = option.enableClipboard and !platform.isMobile,
        .logger = .{ .func = sk.log.func },
    };
    platform.run(desc, option.disableIME);
}

fn Handler(comptime option: Option) type {
    const callbacks = option.callbacks;
    return struct {
        fn init() callconv(.c) void {
            const gpa = windowInit(option.pack);
            if (option.gamepad) gamepad.init();
            if (callbacks.init) |func| func(gpa);
        }

        fn event(raw: ?*const Event) callconv(.c) void {
            const ev = raw orelse return;
            switch (ev.type) {
                .FOCUSED => focused = true,
                .UNFOCUSED => {
                    focused = false;
                    if (option.gamepad) gamepad.reset();
                },
                .SUSPENDED => if (platform.isMobile) {
                    audio.setSuspended(true);
                    resetInput();
                },
                .RESUMED => if (platform.isMobile) audio.setSuspended(false),
                else => {},
            }
            callbacks.event(ev);
        }

        fn frame() callconv(.c) void {
            const start = sk.time.now();
            const delta = beginFrame();
            if (option.gamepad) gamepad.update(delta);
            callbacks.frame(delta);
            endFrame(start);
        }

        fn deinit() callconv(.c) void {
            if (callbacks.deinit) |func| func();
            if (option.gamepad) gamepad.deinit();
            windowDeinit();
        }
    };
}

fn windowInit(pack: ?assets.Pack) std.mem.Allocator {
    computeViewRect();
    sk.gfx.setup(.{
        .environment = sk.glue.environment(),
        .logger = .{ .func = sk.log.func },
        .allocator = assets.sokolAllocator(sk.gfx.Allocator),
    });
    return assets.init(pack);
}

fn beginFrame() f32 {
    frameCount +%= 1;
    assets.update();
    if (resized) computeViewRect();
    updateInput();
    return @floatCast(sk.app.frameDuration());
}

fn endFrame(start: u64) void {
    finishInput();
    frameCost = sk.time.since(start);
}

fn windowDeinit() void {
    if (sk.audio.isvalid()) audio.deinit();
    assets.deinit();
    sk.gfx.shutdown();
    if (builtin.abi.isAndroid()) platform.backend.threaded.deinit();
}

// 本帧窗口尺寸是否变化，供游戏读取，帧末清除。
pub var resized: bool = false;

// 默认窗口和输入处理；应用覆盖 event 后可按需转发。
pub fn handleEvent(ev: *const Event) void {
    touch.handleWindowEvent(ev);
    switch (ev.type) {
        .RESIZED => {
            resized, mouse.moved = .{ true, true };
        },
        .KEY_DOWN, .KEY_UP => {
            lastDevice = .keyboard;
            // 键盘编号保持 Sokol 原值。
            const code: key.Code = @fromBackingInt(@backingInt(ev.key_code));
            key.set(code, ev.type == .KEY_DOWN);
        },
        .MOUSE_MOVE => {
            lastDevice = .mouse;
            mouse.moved = true;
            mouse.raw = .xy(ev.mouse_x, ev.mouse_y);
        },
        .MOUSE_DOWN, .MOUSE_UP => {
            lastDevice = .mouse;
            // 鼠标编号加一，对应 MOUSE_LEFT、MOUSE_RIGHT、MOUSE_MIDDLE。
            const code = @backingInt(ev.mouse_button) + 1;
            key.set(@fromBackingInt(code), ev.type == .MOUSE_DOWN);
            mouse.raw = .xy(ev.mouse_x, ev.mouse_y);
            mouse.moved = true;
        },
        .MOUSE_SCROLL => {
            lastDevice = .mouse;
            mouse.scrollY += ev.scroll_y;
        },
        .ICONIFIED, .UNFOCUSED => resetInput(),
        else => {},
    }
}

// 按实际窗口像素和默认逻辑尺寸计算画面区域及输入、字体共用的缩放比例。
fn computeViewRect() void {
    size = .xy(sk.app.widthf(), sk.app.heightf());
    const logicSize = camera.size;
    const ratio = size.div(logicSize);
    viewRect = switch (scaleEnum) {
        .none => .init(size.sub(logicSize).mul(alignment), logicSize),
        .stretch => .init(.zero, size),
        .fit => blk: {
            const minSize = logicSize.scale(@min(ratio.x, ratio.y));
            const position = size.sub(minSize).mul(alignment);
            break :blk .init(position, minSize);
        },
        .fill => blk: {
            const maxSize = logicSize.scale(@max(ratio.x, ratio.y));
            const position = size.sub(maxSize).mul(alignment);
            break :blk .init(position, maxSize);
        },
        .integer => blk: {
            const min = @min(ratio.x, ratio.y);
            const usedScale = if (min < 1) min else @trunc(min);
            const intSize = logicSize.scale(usedScale);
            const position = size.sub(intSize).mul(alignment);
            break :blk .init(position, intSize);
        },
    };
    // 先对齐尺寸，再按最终尺寸计算整数像素位置。
    viewRect.size = viewRect.size.round().max(.one);
    viewRect.min = size.sub(viewRect.size).mul(alignment).round();
    scale = viewRect.size.div(logicSize);
}

pub var frameCount: u64 = 0; // 当前帧号，从 1 开始。
pub var frameCost: u64 = 0; // 上一帧回调耗时，单位为计时器 tick。

// 返回界面单位到渲染像素的倍率。
pub const dpi = sk.app.dpiScale;

pub const showCursor = sk.app.showMouse;
pub const toggleFullScreen = sk.app.toggleFullscreen;
pub const isFullscreen = sk.app.isFullscreen;
pub const setTitle = sk.app.setWindowTitle;

/// 桌面和 Web 根据窗口焦点事件更新，初始值为 true。
pub fn hasFocus() bool {
    return focused;
}

/// 读取 UTF-8 剪贴板文本。返回值借用内部缓冲区，需要保留时请复制。
/// Web 在 `.CLIPBOARD_PASTED` 事件中读取。未启用或不支持时返回空字符串。
pub const getClipboardText = sk.app.getClipboardString;

/// 写入 UTF-8 剪贴板文本。Web 须在用户输入的事件回调中调用。
/// 未启用或不支持时忽略写入。
pub const setClipboardText = sk.app.setClipboardString;

pub fn exit() void {
    sk.app.requestQuit();
}

pub const Cursor = sk.app.MouseCursor;
pub const setCursor = sk.app.setMouseCursor;
pub const CursorDesc = packed struct(u32) {
    offset: packed struct { x: i16 = 0, y: i16 = 0 } = .{},
};

const CursorBinding = packed struct(u64) { slot: Cursor, desc: CursorDesc };
var usedCursorSlots: std.EnumSet(Cursor) = .empty;

/// 异步加载图标，槽位和资源路径都只能请求一次。
pub fn loadCursor(slot: Cursor, path: []const u8, desc: CursorDesc) void {
    queueCursor(path, .{ .slot = slot, .desc = desc }, false);
}

/// 异步加载图标并在完成后启用，之后用 setCursor 切换。
pub fn useCursor(slot: Cursor, path: []const u8, desc: CursorDesc) void {
    queueCursor(path, .{ .slot = slot, .desc = desc }, true);
}

fn queueCursor(path: []const u8, binding: CursorBinding, comptime select: bool) void {
    if (platform.isMobile) return;
    const slot = binding.slot;
    std.debug.assert(slot != .NUM and !usedCursorSlots.contains(slot));
    usedCursorSlots.insert(slot);
    assets.loadIcon(path, @bitCast(binding), struct {
        fn callback(handle: u64, icon: assets.Icon) void {
            const cursor: CursorBinding = @bitCast(handle);
            _ = sk.app.bindMouseCursorImage(cursor.slot, .{
                .pixels = .{ .ptr = icon.data.ptr, .size = icon.data.len },
                .width = icon.width,
                .height = icon.height,
                .cursor_hotspot_x = cursor.desc.offset.x,
                .cursor_hotspot_y = cursor.desc.offset.y,
            });
            if (select) setCursor(cursor.slot);
        }
    }.callback);
}

pub fn useWindowIcon(path: []const u8) void {
    if (platform.isMobile) return;
    assets.loadIcon(path, 0, struct {
        fn callback(_: u64, icon: assets.Icon) void {
            var desc: sk.app.IconDesc = .{};
            desc.images[0] = .{
                .pixels = .{ .ptr = icon.data.ptr, .size = icon.data.len },
                .width = icon.width,
                .height = icon.height,
            };
            sk.app.setIcon(desc);
        }
    }.callback);
}

// 当前帧收到的按压变化。
pub const Press = struct {
    pressed: bool = false,
    released: bool = false,
    cancelled: bool = false, // 触摸被取消，单独记录，不作为正常释放。

    // 本帧是否收到按下、释放或取消。
    pub fn changed(self: Press) bool {
        return self.pressed or self.released or self.cancelled;
    }
};

// 当前帧的键盘、鼠标、手柄和触屏按下、松开，以及触摸取消。
pub var press: Press = .{};

// 本帧是否有鼠标或触点移动。
pub fn anyMoved() bool {
    return mouse.moved or touch.anyMoved();
}

// 本帧是否有按压变化、鼠标移动或触点移动。
pub fn inputChanged() bool {
    return press.changed() or anyMoved();
}

fn updateInput() void {
    if (anyMoved()) mouse.pos = mouse.raw.sub(viewRect.min).div(scale);
    touch.beginInput(resized);
}

// 帧末清除本帧变化，并更新下一帧的虚拟按键。
fn finishInput() void {
    key.pressedState = .empty;
    key.releasedState = .empty;
    key.blockedState = .empty;
    mouse.scrollY = 0;
    press = .{};
    mouse.moved = false;
    touch.endInput();

    // 根据本帧提交的虚拟键，生成下一帧的按下和释放边沿。
    const changes = key.virtualState.xorWith(key.virtualNext);
    const edges = changes.differenceWith(key.physicalState);
    var changed = edges.iterator(.{});
    while (changed.next()) |code| key.recordEdge(code, key.virtualNext.isSet(code));
    key.virtualState = key.virtualNext;
    key.virtualNext = .empty;

    const previous = action.state;
    const next = action.next;
    press.pressed = press.pressed or !next.subsetOf(previous);
    press.released = press.released or !previous.subsetOf(next);
    action.previous = previous;
    action.state = next;
    action.next = .empty;
    action.stickState = action.stickNext;
    action.stickNext = .zero;
    resized = false;
}

pub const testing = if (builtin.is_test) struct {
    pub const init = sk.time.setup;
    pub const setKey = key.set;

    /// 立即设置当帧的动作状态。
    pub const setAction = action.setHeld;

    pub fn beginInput() void {
        frameCount +%= 1;
        updateInput();
    }

    pub const endInput = finishInput;
} else struct {};

pub fn resetInput() void {
    touch.resetInput();
    gamepad.reset();
    key.physicalState = .empty;
    key.pressedState = .empty;
    key.releasedState = .empty;
    key.blockedState = .empty;
    key.virtualState = .empty;
    key.virtualNext = .empty;
    action.previous = .empty;
    action.state = .empty;
    action.next = .empty;
    action.stickState = .zero;
    action.stickNext = .zero;
    mouse.scrollY = 0;
    press = .{};
    mouse.moved = false;
}

pub const key = struct {
    const gamepadStart = 4;

    // 键盘保留原值，鼠标用 1–3，手柄从 4 开始。
    pub const Code = code: {
        const keys = std.enums.values(sk.app.Keycode);
        const mouseButtons = std.enums.values(sk.app.Mousebutton);
        const padButtons = std.enums.values(platform.gamepad.Button);
        const padIndex = keys.len + mouseButtons.len - 1;
        var names: [padIndex + padButtons.len][]const u8 = undefined;
        var values: [names.len]i32 = undefined;

        for (keys, 0..) |value, i| {
            names[i] = @tagName(value);
            values[i] = @backingInt(value);
        }

        // 鼠标项加前缀，跳过 INVALID，避免与键盘项重名。
        for (mouseButtons, keys.len..) |value, index| {
            if (value == .INVALID) break;
            names[index] = "MOUSE_" ++ @tagName(value);
            values[index] = @backingInt(value) + 1;
        }

        for (padButtons, padIndex..) |button, i| {
            const name = @tagName(button);
            var upper: [name.len]u8 = undefined;
            names[i] = "PAD_" ++ std.ascii.upperString(&upper, name);
            values[i] = gamepadStart + @as(i32, @backingInt(button));
        }

        break :code @Enum(i32, .exhaustive, &names, &values);
    };

    // 引擎初始化时根据平台和主要指针类型推测可能没有实体键盘。
    pub var mayNotHave: bool = false;

    const KeyBits = std.StaticBitSet(512);

    // 实体键和虚拟键分别记录，最后一个来源松开时才释放。
    var physicalState: KeyBits = .empty;
    // 按下和释放保留到帧末。
    var pressedState: KeyBits = .empty;
    var releasedState: KeyBits = .empty;
    var blockedState: KeyBits = .empty;

    // 分别保存已生效和本帧提交的虚拟键，帧末比较两者的变化。
    var virtualState: KeyBits = .empty;
    var virtualNext: KeyBits = .empty;

    // 写入实体按键状态，并记录本帧输入变化。
    fn set(keyCode: Code, down: bool) void {
        const code: usize = @intCast(@backingInt(keyCode));
        // 忽略重复按下和没有对应按住状态的释放。
        if (physicalState.isSet(code) == down) return;
        physicalState.setValue(code, down);
        if (!virtualState.isSet(code)) recordEdge(code, down);
    }

    fn recordEdge(code: usize, down: bool) void {
        press.pressed = press.pressed or down;
        press.released = press.released or !down;
        if (down) pressedState.set(code) else releasedState.set(code);
    }

    /// 提交下一帧保持按下的虚拟键。可多次提交，由帧末统一生效。
    pub fn submit(code: Code) void {
        virtualNext.set(@intCast(@backingInt(code)));
    }

    /// 屏蔽本帧后续对这些键的查询。
    pub fn block(keys: []const Code) void {
        for (keys) |code| blockedState.set(@intCast(@backingInt(code)));
    }

    pub fn held(keyCode: Code) bool {
        const code: usize = @intCast(@backingInt(keyCode));
        const down = physicalState.isSet(code) or virtualState.isSet(code);
        return down and !blockedState.isSet(code);
    }

    pub fn pressed(keyCode: Code) bool {
        const code: usize = @intCast(@backingInt(keyCode));
        return pressedState.isSet(code) and !blockedState.isSet(code);
    }

    pub fn released(keyCode: Code) bool {
        const code: usize = @intCast(@backingInt(keyCode));
        return releasedState.isSet(code) and !blockedState.isSet(code);
    }

    pub fn takePressed(keyCode: Code) bool {
        if (!pressed(keyCode)) return false;
        pressedState.unset(@intCast(@backingInt(keyCode)));
        return true;
    }

    pub fn takeReleased(keyCode: Code) bool {
        if (!released(keyCode)) return false;
        releasedState.unset(@intCast(@backingInt(keyCode)));
        return true;
    }

    pub fn anyHeld(keys: []const Code) bool {
        for (keys) |k| if (held(k)) return true;
        return false;
    }

    pub fn anyPressed(keys: []const Code) bool {
        for (keys) |k| if (pressed(k)) return true;
        return false;
    }

    pub fn anyReleased(keys: []const Code) bool {
        for (keys) |k| if (released(k)) return true;
        return false;
    }
};

pub const action = struct {
    pub const Action = std.meta.FieldEnum(@TypeOf(@import("action")));
    pub const Nav = enum { left, right, up, down, confirm, cancel };

    const Bindings = std.EnumArray(Action, []const key.Code);
    const defaults: Bindings = .init(@import("action"));
    var bindings = defaults;

    // 导航默认使用 action.zon 中的同名动作，缺省项为空。
    var navActions = blk: {
        var map: std.EnumArray(Nav, ?Action) = .initFill(null);
        for (std.enums.values(Nav)) |nav| {
            if (!@hasField(Action, @tagName(nav))) continue;
            map.set(nav, @field(Action, @tagName(nav)));
        }
        break :blk map;
    };

    // 保存由 submit 提交的动作状态。
    var previous: std.EnumSet(Action) = .empty;
    var state: std.EnumSet(Action) = .empty;
    var next: std.EnumSet(Action) = .empty;

    var stickState: Vector = .zero;
    var stickNext: Vector = .zero;

    pub fn get(id: Action) []const key.Code {
        return bindings.get(id);
    }

    /// 调用方负责保持切片有效，直到该绑定被替换。传空切片表示解绑。
    pub fn set(id: Action, keys: []const key.Code) void {
        bindings.set(id, keys);
    }

    /// 替换绑定并返回旧切片，便于配合 defer 临时恢复。
    pub fn swap(id: Action, keys: []const key.Code) []const key.Code {
        const old = bindings.get(id);
        bindings.set(id, keys);
        return old;
    }

    pub fn reset(id: Action) void {
        bindings.set(id, defaults.get(id));
    }

    pub fn resetAll() void {
        bindings = defaults;
    }

    pub fn getNav(nav: Nav) ?Action {
        return navActions.get(nav);
    }

    /// 设置导航项对应的动作。传 null 清除该项的动作映射。
    pub fn setNav(nav: Nav, id: ?Action) void {
        navActions.set(nav, id);
    }

    /// 提交下一帧保持按下的动作。可由多个控件提交。
    pub fn submit(id: Action) void {
        next.insert(id);
    }

    /// 提交下一帧的虚拟摇杆输入。同帧保留力度最大的向量。
    pub fn submitStick(value: Vector) void {
        const clamped = if (value.length2() > 1) value.normalize() else value;
        if (clamped.length2() > stickNext.length2()) stickNext = clamped;
    }

    /// 合并四向动作、实体左摇杆和虚拟摇杆，返回方向与力度。
    /// 相反按键抵消，有效按键优先于摇杆。
    pub fn vector() Vector {
        var digital: Vector = .zero;
        inline for (std.enums.values(Direction)) |dir| {
            const nav = comptime core.enums.fromTag(Nav, dir);
            if (getNav(nav)) |id| {
                if (held(id)) digital = digital.add(dir.toVector());
            }
        }
        if (digital.length2() > 0) return digital.normalize();

        const pad = gamepad.stick();
        const useVirtual = stickState.length2() > pad.length2();
        return if (useVirtual) stickState else pad;
    }

    /// 无输入时返回 null，斜向等分时优先横轴。
    pub fn direction() ?Direction {
        return Direction.fromVector(vector());
    }

    fn setHeld(id: Action, down: bool) void {
        if (state.contains(id) == down) return;
        state.setPresent(id, down);
        previous.setPresent(id, !down);
        press.pressed = press.pressed or down;
        press.released = press.released or !down;
    }

    pub fn held(id: Action) bool {
        return state.contains(id) or key.anyHeld(get(id));
    }

    pub fn pressed(id: Action) bool {
        const fromState = state.contains(id) and !previous.contains(id);
        return fromState or key.anyPressed(get(id));
    }

    pub fn released(id: Action) bool {
        const fromState = previous.contains(id) and !state.contains(id);
        return fromState or key.anyReleased(get(id));
    }

    /// 消费本帧此动作的虚拟按下及所有绑定键的实际按下。
    pub fn takePressed(id: Action) bool {
        var taken = false;
        if (state.contains(id) and !previous.contains(id)) {
            previous.insert(id);
            taken = true;
        }
        for (get(id)) |code| {
            if (key.takePressed(code)) taken = true;
        }
        return taken;
    }

    /// 消费本帧此动作的虚拟松开及所有绑定键的实际松开。
    pub fn takeReleased(id: Action) bool {
        var taken = false;
        if (previous.contains(id) and !state.contains(id)) {
            previous.remove(id);
            taken = true;
        }
        for (get(id)) |code| {
            if (key.takeReleased(code)) taken = true;
        }
        return taken;
    }
};

pub const gamepad = struct {
    const State = platform.gamepad.State;
    const Button = platform.gamepad.Button;
    pub const Side = platform.gamepad.Side;

    const backend = platform.backend.gamepad;

    /// 两个摇杆共用的径向死区，范围为 [0, 1)。可在运行时调整。
    pub var deadZone: f32 = 0.2;

    var state: State = .{};

    /// 左摇杆方向和幅度，向右、向下为正，长度不超过 1。
    pub fn stick() Vector {
        return state.leftStick;
    }

    pub fn rightStick() Vector {
        return state.rightStick;
    }

    /// 扳机的模拟量，范围为 [0, 1]。
    /// 数字状态可用 key.held 查询 .PAD_LT 或 .PAD_RT。
    pub fn trigger(side: Side) f32 {
        return state.triggers[@backingInt(side)];
    }

    fn init() void {
        if (@hasDecl(backend, "init")) backend.init();
    }

    fn reset() void {
        setState(.{});
        if (@hasDecl(backend, "reset")) backend.reset();
    }

    fn deinit() void {
        if (@hasDecl(backend, "deinit")) backend.deinit();
    }

    fn update(delta: f32) void {
        const zone = deadZone;
        std.debug.assert(zone >= 0 and zone < 1);
        var next = if (focused) backend.poll(delta) else State{};
        next.leftStick = applyDeadZone(next.leftStick, zone);
        next.rightStick = applyDeadZone(next.rightStick, zone);
        next.set(.lt, next.triggers[0] >= 0.5);
        next.set(.rt, next.triggers[1] >= 0.5);

        if (next.buttons & ~state.buttons != 0 or
            !next.leftStick.equal(.zero) or
            !next.rightStick.equal(.zero)) lastDevice = .gamepad;
        setState(next);
    }

    // 将变化的手柄按钮同步到统一按键状态。
    fn setState(next: State) void {
        const mask = state.buttons ^ next.buttons;
        const changes: std.bit_set.Integer(32) = .{ .mask = mask };
        state = next;
        var changed = changes.iterator(.{});
        while (changed.next()) |index| {
            const button: Button = @fromBackingInt(@intCast(index));
            const code = key.gamepadStart + index;
            key.set(@fromBackingInt(@intCast(code)), next.held(button));
        }
    }

    fn applyDeadZone(analog: Vector, zone: f32) Vector {
        const length = analog.length();
        if (length <= zone) return .zero;
        const strength = (@min(length, 1) - zone) / (1 - zone);
        return analog.scale(strength / length);
    }
};

pub const mouse = struct {
    // 当前帧收到移动事件，或逻辑位置因视口变化而改变。
    pub var moved: bool = false;
    pub var raw: Vector = Vector.inf.neg(); // 原始像素坐标。
    // 帧开始时更新的游戏逻辑坐标；事件回调中仍为上一帧的值。
    pub var pos: Vector = Vector.inf.neg();
    pub var scrollY: f32 = 0;
    /// 鼠标捕获标记，由应用读写，引擎仅提供该字段。
    pub var captured: bool = false;

    // 判断鼠标逻辑坐标是否位于指定区域内。
    pub fn hover(area: anytype) bool {
        return area.contains(pos);
    }
};
