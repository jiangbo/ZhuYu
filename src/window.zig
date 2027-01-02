const std = @import("std");
const builtin = @import("builtin");
const sk = @import("sokol");

const platform = @import("internal/platform.zig");
const core = @import("internal/core.zig");
const math = @import("internal/math.zig");
const graphics = @import("graphics.zig");
const assets = @import("assets.zig");
const fetch = @import("internal/fetch.zig");
const audio = @import("audio.zig");
const text = @import("text.zig");
const camera = @import("camera.zig");
const Camera = camera.Camera;
const touch = @import("touch.zig");

const Vector2 = math.Vector2;
const Direction = math.Direction;

pub const Event = sk.app.Event;

pub const ScaleMode = camera.ScaleMode;

pub const Option = struct {
    /// 借用 path 和 files，须保持有效直到资源包加载完成或窗口清理。
    pack: ?fetch.Pack = null,
    logicSize: ?Vector2 = null, // 默认游戏逻辑尺寸，省略时使用请求的窗口尺寸。
    enableClipboard: bool = false, // 启用系统剪贴板
};

pub const AppOption = struct {
    gamepad: bool = false, // 启用实体手柄输入。
    ime: bool = false, // 启用输入法支持。
    /// Windows 上请求优先使用独立显卡，关闭时由系统和驱动决定。
    preferDiscreteGpu: bool = true,
    /// 输入法合成的事件直接调用此回调，不可对其调用 Sokol 的 consumeEvent。
    event: fn (*const Event) void = handleEvent,
};

var pixelSize: Vector2 = .zero;
var pendingScaleMode: ?ScaleMode = null;
var pendingAlignment: ?Vector2 = null;
var focused: bool = true;
var quitRequested = false;

/// 返回整个窗口的渲染像素尺寸，包含留边。
pub fn size() Vector2 {
    return pixelSize;
}

/// 在窗口初始化或下一帧开始时应用默认画面的缩放模式。
pub fn setScaleMode(mode: ScaleMode) void {
    pendingScaleMode = mode;
}

/// 设置默认画面在窗口内的对齐方式，在窗口初始化或下一帧开始时应用。
pub fn setAlignment(alignment: Vector2) void {
    pendingAlignment = alignment;
}

/// 编译期绑定应用回调和输入功能，窗口参数在 run 时传入。
/// 调用 onDeinit 时音频已关闭，仍可停止音乐和音效，资产和图形设备仍然有效。
pub fn App(
    comptime onInit: ?fn (std.mem.Allocator) void,
    comptime onFrame: fn (f32) void,
    comptime onDeinit: ?fn () void,
    comptime option: AppOption,
) type {
    if (builtin.os.tag == .windows and option.preferDiscreteGpu) {
        _ = platform.backend.GpuPreference;
    }
    return struct {
        // Android 在 run 返回后才调用 init。
        var pack: ?fetch.Pack = null;

        /// 请求的窗口尺寸在高 DPI 下不等于实际渲染像素。
        pub fn run(title: [:0]const u8, size_: Vector2, windowOption: Option) void {
            pack = windowOption.pack;
            sk.time.setup();
            camera.init(windowOption.logicSize orelse size_);

            const desc: sk.app.Desc = .{
                .window_title = title,
                .width = @intFromFloat(size_.x),
                .height = @intFromFloat(size_.y),
                .depth_format = .NONE,
                .init_cb = init,
                .event_cb = event,
                .frame_cb = frame,
                .cleanup_cb = deinit,
                .allocator = platform.sokolAllocator(sk.app.Allocator),
                .high_dpi = true,
                .enable_clipboard = windowOption.enableClipboard,
                .logger = .{ .func = sk.log.func },
            };
            platform.run(desc, option.ime, option.gamepad);
        }

        fn init() callconv(.c) void {
            if (option.ime) platform.textInput.init();
            const gpa = windowInit(pack);
            if (option.gamepad) gamepad.init();
            if (onInit) |func| func(gpa);
            graphics.atlas.loadStatic();
        }

        fn event(raw: ?*const Event) callconv(.c) void {
            const ev = raw orelse return;
            switch (ev.type) {
                .RESIZED => resized = true,
                .FOCUSED => focused = true,
                .UNFOCUSED => {
                    focused = false;
                    if (option.gamepad) gamepad.reset();
                },
                .SUSPENDED => if (platform.isMobile) {
                    audio.setSuspended(true);
                    input.reset();
                },
                .RESUMED => if (platform.isMobile) audio.setSuspended(false),
                .QUIT_REQUESTED => {
                    sk.app.cancelQuit();
                    quitRequested = true;
                },
                else => {},
            }
            option.event(ev);
        }

        fn frame() callconv(.c) void {
            const start = sk.time.now();
            const delta = beginFrame(option.ime);
            if (option.gamepad) gamepad.update(delta);
            onFrame(delta);
            endFrame(start);
        }

        fn deinit() callconv(.c) void {
            // 关闭原生编辑器时可能触发事件，须在游戏释放资源前完成。
            if (option.ime and platform.textInput.isActive()) stopTextInput();
            // 先停止混音，游戏才能安全释放音效缓冲区和自定义回调依赖的数据。
            if (sk.audio.isvalid()) audio.deinit();
            if (onDeinit) |func| func();
            if (option.gamepad) gamepad.deinit();
            windowDeinit();
        }
    };
}

fn windowInit(pack: ?fetch.Pack) std.mem.Allocator {
    pixelSize = .xy(sk.app.widthf(), sk.app.heightf());
    applyViewSettings();
    sk.gfx.setup(.{
        .environment = sk.glue.environment(),
        .logger = .{ .func = sk.log.func },
        .allocator = platform.sokolAllocator(sk.gfx.Allocator),
    });
    const gpa = fetch.init(pack);
    graphics.init(gpa);
    return gpa;
}

fn applyViewSettings() void {
    camera.pixel.resize(pixelSize, pendingScaleMode, pendingAlignment);
    pendingScaleMode, pendingAlignment = .{ null, null };
}

fn beginFrame(comptime ime: bool) f32 {
    if (resized) pixelSize = .xy(sk.app.widthf(), sk.app.heightf());
    var viewChanged = resized;
    if (resized or pendingScaleMode != null or pendingAlignment != null) {
        const previous = camera.pixel.viewRect();
        applyViewSettings();
        const current = camera.pixel.viewRect();
        viewChanged = resized or !std.meta.eql(previous, current);
        if (resized) textRect = null;
    }
    platform.advanceFrame();
    const delta: f32 = @floatCast(sk.app.frameDuration());
    text.update(delta);
    fetch.update();
    if (ime) platform.textInput.update();
    updateInput(viewChanged);
    return delta;
}

fn endFrame(start: u64) void {
    std.debug.assert(!camera.drawing);
    mouse.applyCursor();
    finishInput();
    if (quitRequested) sk.app.quit();
    frameCost = sk.time.since(start);
}

fn windowDeinit() void {
    text.deinit();
    fetch.deinit();
    assets.deinit();
    graphics.deinit();
    sk.gfx.shutdown();
    platform.deinit();
}

// 本帧窗口尺寸是否变化，供游戏读取，帧末清除。
pub var resized: bool = false;

var textRect: ?math.Rect = null;

/// 需设置 AppOption.ime = true。开始接收输入法提交的文字，重复调用不打断当前组词。
pub const startTextInput = platform.textInput.start;

/// 用默认画面的逻辑坐标指定插入光标矩形。可在绘制光标时每帧调用。
pub fn setTextInputRect(rect: math.Rect) void {
    std.debug.assert(platform.textInput.isActive());
    const scale = camera.pixel.scale();
    const pos = camera.pixel.viewRect().min.add(rect.min.mul(scale));
    const pixels = math.Rect.init(pos, rect.size.mul(scale));
    if (textRect) |last| {
        if (std.meta.eql(last, pixels)) return;
    }
    textRect = pixels;
    platform.backend.textInput.setRect(pixels);
}

/// 结束输入，丢弃未提交的组合文字。
pub fn stopTextInput() void {
    textRect = null;
    platform.textInput.stop();
}

pub const TextEvent = union(enum) { char: u21, backspace };
var textBuffer: [32]TextEvent = undefined;
var textOverflowed: bool = false;

/// items 按到达顺序保存本帧的字符和退格，帧末或输入重置时清空。
/// 默认使用 32 项缓冲，满后忽略后续事件。
/// 启动前可用 .initBuffer(&buffer) 替换，缓冲由调用方持有。
pub var textEvents: std.ArrayList(TextEvent) = .initBuffer(&textBuffer);

/// 返回本帧事件。如果缓冲满后丢过事件，.items 仍可读取已保留的部分。
pub fn checkedTextEvents() error{TextInputOverflow}![]const TextEvent {
    if (textOverflowed) return error.TextInputOverflow;
    return textEvents.items;
}

fn appendTextEvent(event: TextEvent) void {
    textEvents.appendBounded(event) catch {
        textOverflowed = true;
    };
}

fn isTextCharKey(code: key.Code, modifiers: u32) bool {
    const shortcuts =
        sk.app.modifier_ctrl | sk.app.modifier_alt | sk.app.modifier_super;
    if (modifiers & shortcuts != 0) return false;
    return switch (@backingInt(code)) {
        @backingInt(key.Code.SPACE)...@backingInt(key.Code.GRAVE_ACCENT),
        @backingInt(key.Code.WORLD_1),
        @backingInt(key.Code.WORLD_2),
        @backingInt(key.Code.KP_0)...@backingInt(key.Code.KP_ADD),
        @backingInt(key.Code.KP_EQUAL),
        => true,
        else => false,
    };
}

// 默认输入处理；应用覆盖 event 后可按需转发。
pub fn handleEvent(ev: *const Event) void {
    touch.handleWindowEvent(ev);
    switch (ev.type) {
        .KEY_DOWN, .KEY_UP => {
            // 键盘编号保持 Sokol 原值。
            const code: key.Code = @fromBackingInt(@backingInt(ev.key_code));
            const down = ev.type == .KEY_DOWN;
            // 只过滤按下，确保进入编辑前按住的键仍能释放。
            if (down and platform.textInput.isActive() and
                isTextCharKey(code, ev.modifiers)) return;
            if (down and code == .BACKSPACE) appendTextEvent(.backspace);
            // 退出编辑后，自动重复不能算作一次新的按下。
            if (down and ev.key_repeat) return;
            if (key.set(code, down)) input.lastDevice = .keyboard;
        },
        .CHAR => {
            const value = ev.char_code;
            if (value < 0x20 or (value >= 0x7F and value <= 0x9F)) return;
            const code = std.math.cast(u21, value) orelse return;
            if (!std.unicode.utf8ValidCodepoint(code)) return;
            input.lastDevice = .keyboard;
            appendTextEvent(.{ .char = code });
        },
        .MOUSE_MOVE => {
            mouse.moved = true;
            mouse.raw = .xy(ev.mouse_x, ev.mouse_y);
            const distance = mouse.wakeDistance;
            std.debug.assert(distance >= 0);
            if (input.lastDevice == .mouse or distance == 0 or
                mouse.raw.sub(mouse.wakeOrigin).length2() > distance * distance)
            {
                mouse.activate();
            }
        },
        .MOUSE_DOWN, .MOUSE_UP => {
            // 鼠标编号加一，对应 MOUSE_LEFT、MOUSE_RIGHT、MOUSE_MIDDLE。
            const code = @backingInt(ev.mouse_button) + 1;
            _ = key.set(@fromBackingInt(code), ev.type == .MOUSE_DOWN);
            mouse.raw = .xy(ev.mouse_x, ev.mouse_y);
            mouse.moved = true;
            mouse.activate();
        },
        .MOUSE_SCROLL => {
            mouse.activate();
            mouse.rawScrollY += ev.scroll_y;
            mouse.scrollY += ev.scroll_y;
        },
        .ICONIFIED, .UNFOCUSED => input.reset(),
        else => {},
    }
}

pub var frameCost: u64 = 0; // 上一帧回调耗时，单位为计时器 tick。

// 返回界面单位到渲染像素的倍率。
pub const dpi = sk.app.dpiScale;

/// 返回以界面单位表示的窗口尺寸，即渲染像素尺寸除以 DPI 倍率。
pub fn dpiSize() Vector2 {
    return size().div(.all(dpi()));
}

/// 将窗口界面坐标映射到渲染像素的相机。
pub fn dpiCamera() Camera {
    return .{ .scale = .all(dpi()) };
}

pub const showCursor = sk.app.showMouse;
pub const isCursorShown = sk.app.mouseShown;
pub const toggleFullscreen = sk.app.toggleFullscreen;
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

/// 发起与关闭窗口相同的退出请求，事件送达后可用 takeQuit 拦截。
pub const requestQuit = sk.app.requestQuit;

/// 消费待处理的退出请求。返回 true 时阻止本帧末自动退出。
pub fn takeQuit() bool {
    std.debug.assert(!camera.drawing);
    const requested = quitRequested;
    quitRequested = false;
    return requested;
}

/// 直接退出，跳过退出请求事件，仍执行正常清理流程。
pub const quit = sk.app.quit;

pub const Cursor = sk.app.MouseCursor;
/// 设置基础光标。临时样式生效期间，新的基础光标在样式结束后显示。
pub fn setCursor(cursor: Cursor) void {
    if (mouse.restoreCursor != null) {
        mouse.restoreCursor = cursor;
        return;
    }
    sk.app.setMouseCursor(cursor);
}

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
    graphics.loadPixels(path, @bitCast(binding), struct {
        fn callback(handle: u64, icon: graphics.Pixels) void {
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
    graphics.loadPixels(path, 0, struct {
        fn callback(_: u64, icon: graphics.Pixels) void {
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

pub const input = struct {
    pub const Device = enum { keyboard, mouse, touch, gamepad };

    /// 最近的输入设备。键盘仅在实体按键状态变化时更新，鼠标移动受 wakeDistance 限制。
    /// 实体手柄在窗口事件之后采样。
    pub var lastDevice: Device = .keyboard;

    /// 可绑定实体按键或逻辑动作。
    pub const Binding = union(enum) {
        key: key.Code,
        action: action.Action,

        pub fn held(self: Binding) bool {
            return switch (self) {
                .key => |code| key.held(code),
                .action => |id| action.held(id),
            };
        }

        pub fn pressed(self: Binding) bool {
            return switch (self) {
                .key => |code| key.pressed(code),
                .action => |id| action.pressed(id),
            };
        }

        pub fn released(self: Binding) bool {
            return switch (self) {
                .key => |code| key.released(code),
                .action => |id| action.released(id),
            };
        }

        pub fn takePressed(self: Binding) bool {
            return switch (self) {
                .key => |code| key.takePressed(code),
                .action => |id| action.takePressed(id),
            };
        }

        pub fn takeReleased(self: Binding) bool {
            return switch (self) {
                .key => |code| key.takeReleased(code),
                .action => |id| action.takeReleased(id),
            };
        }

        pub fn submit(self: Binding) void {
            switch (self) {
                .key => |code| key.submit(code),
                .action => |id| action.submit(id),
            }
        }
    };

    /// 每个需要长按重复的输入独立持有，切换焦点或复用到其他方向时调用 reset。
    pub const Repeat = struct {
        /// 首次重复前的等待时间和后续重复间隔，单位为秒。
        delay: f32 = 0.4,
        interval: f32 = 0.08,
        remaining: ?f32 = null,

        pub fn reset(self: *Repeat) void {
            self.remaining = null;
        }

        /// 每帧调用一次。按下立即触发，松开停止，仅按住不会启动重复。
        pub fn update(self: *Repeat, pressed: bool, held: bool, delta: f32) bool {
            std.debug.assert(self.delay >= 0 and self.interval > 0 and delta >= 0);
            if (!held) {
                self.reset();
                return pressed;
            }
            if (pressed) {
                self.remaining = self.delay;
                return true;
            }

            const remaining = (self.remaining orelse return false) - delta;
            if (remaining > 0) {
                self.remaining = remaining;
                return false;
            }
            // 每帧最多触发一次，跳过错过的间隔并保留余量。
            self.remaining = self.interval - @mod(-remaining, self.interval);
            return true;
        }
    };

    /// 在指定秒数内保留一次按下，切换焦点时可调用 reset 清除。
    pub const Buffer = struct {
        duration: f32 = 0.1,
        remaining: f32 = 0,

        /// 每帧调用一次。再次按下刷新有效期，不累积次数。
        pub fn update(self: *Buffer, pressed: bool, delta: f32) void {
            std.debug.assert(self.duration > 0 and delta >= 0);
            if (pressed) {
                self.remaining = self.duration;
            } else {
                self.remaining = @max(0, self.remaining - delta);
            }
        }

        /// 消费尚未过期的输入，成功时返回 true。
        pub fn take(self: *Buffer) bool {
            const pending = self.remaining > 0;
            self.reset();
            return pending;
        }

        pub fn reset(self: *Buffer) void {
            self.remaining = 0;
        }
    };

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

    // 本帧是否有按压变化、鼠标或触点移动、文本输入或文本溢出。
    pub fn changed() bool {
        const textChanged = textEvents.items.len != 0 or textOverflowed;
        return press.changed() or anyMoved() or textChanged;
    }

    pub fn reset() void {
        touch.resetInput();
        gamepad.reset();
        textEvents.clearRetainingCapacity();
        textOverflowed = false;
        key.physicalState = .empty;
        key.pressedState = .empty;
        key.releasedState = .empty;
        key.blockedState = .empty;
        key.virtualState = .empty;
        key.virtualNext = .empty;
        action.previous = .empty;
        action.state = .empty;
        action.next = .empty;
        action.blocked = .empty;
        action.stickState = .zero;
        action.stickNext = .zero;
        mouse.wakeOrigin = mouse.raw;
        mouse.rawScrollY = 0;
        mouse.scrollY = 0;
        mouse.blocked = false;
        mouse.hoverTaken = false;
        mouse.requestedStyle = .default;
        press = .{};
        mouse.moved = false;
    }
};

fn updateInput(viewChanged: bool) void {
    mouse.moved = mouse.moved or viewChanged;
    if (input.anyMoved()) mouse.pos = camera.pixel.toLogic(mouse.raw);
    touch.beginInput(viewChanged);
}

// 帧末清除本帧变化，并更新下一帧的虚拟按键。
fn finishInput() void {
    key.pressedState = .empty;
    key.releasedState = .empty;
    textEvents.clearRetainingCapacity();
    textOverflowed = false;
    mouse.rawScrollY = 0;
    mouse.scrollY = 0;
    input.press = .{};
    mouse.moved = false;
    touch.endInput();
    key.blockedState = .empty;
    mouse.blocked = false;
    mouse.hoverTaken = false;
    mouse.requestedStyle = .default;

    // 根据本帧提交的虚拟键，生成下一帧的按下和释放边沿。
    const changes = key.virtualState.xorWith(key.virtualNext);
    const edges = changes.differenceWith(key.physicalState);
    var changed = edges.iterator(.{});
    while (changed.next()) |code| key.recordEdge(code, key.virtualNext.isSet(code));
    key.virtualState = key.virtualNext;
    key.virtualNext = .empty;

    const previous = action.state;
    const next = action.next;
    input.press.pressed = input.press.pressed or !next.subsetOf(previous);
    input.press.released = input.press.released or !previous.subsetOf(next);
    action.previous = previous;
    action.state = next;
    action.next = .empty;
    action.blocked = .empty;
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
        platform.advanceFrame();
        updateInput(resized);
    }

    pub const endInput = finishInput;
} else struct {};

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

    /// 键盘左右两侧的 Shift、Ctrl、Alt 和 Super 键。
    pub const modifiers: []const Code = &.{
        .LEFT_SHIFT,   .RIGHT_SHIFT,
        .LEFT_CONTROL, .RIGHT_CONTROL,
        .LEFT_ALT,     .RIGHT_ALT,
        .LEFT_SUPER,   .RIGHT_SUPER,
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

    // 写入实体按键状态，返回实体状态是否发生变化。
    fn set(keyCode: Code, down: bool) bool {
        const code: usize = @intCast(@backingInt(keyCode));
        // 忽略重复按下和没有对应按住状态的释放。
        if (physicalState.isSet(code) == down) return false;
        physicalState.setValue(code, down);
        if (!virtualState.isSet(code)) recordEdge(code, down);
        return true;
    }

    fn recordEdge(code: usize, down: bool) void {
        input.press.pressed = input.press.pressed or down;
        input.press.released = input.press.released or !down;
        if (down) pressedState.set(code) else releasedState.set(code);
    }

    /// 提交下一帧保持按下的虚拟键。可多次提交，由帧末统一生效。
    pub fn submit(code: Code) void {
        virtualNext.set(@intCast(@backingInt(code)));
    }

    /// 屏蔽本帧后续对这些键的查询。
    pub fn block(keys: []const Code) void {
        std.debug.assert(!camera.drawing);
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
        std.debug.assert(!camera.drawing);
        if (!pressed(keyCode)) return false;
        pressedState.unset(@intCast(@backingInt(keyCode)));
        return true;
    }

    pub fn takeReleased(keyCode: Code) bool {
        std.debug.assert(!camera.drawing);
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
    // 独立动作表整体覆盖清单中的动作，显式传入空表也生效。
    const hasAction = @import("options").hasAction;
    const fields = if (hasAction) @import("action") else assets.actions;
    pub const Action = std.meta.FieldEnum(@TypeOf(fields));
    pub const Nav = enum { left, right, up, down, confirm, cancel };

    const Bindings = std.EnumArray(Action, []const key.Code);
    const defaults = blk: {
        var result: Bindings = undefined;
        for (std.enums.values(Action)) |id| {
            const values = @field(fields, @tagName(id));
            const keys: [values.len]key.Code = values;
            result.set(id, &keys);
        }
        break :blk result;
    };
    var bindings = defaults;

    // 导航默认使用配置中的同名动作，缺省项为空。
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
    var blocked: std.EnumSet(Action) = .empty;

    var stickState: Vector2 = .zero;
    var stickNext: Vector2 = .zero;

    /// 仅在屏蔽方向移除了摇杆分量后生效。剩余力度不超过此值时归零。
    pub var filteredStickDeadZone: f32 = 0.2;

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
    pub fn submitStick(value: Vector2) void {
        const clamped = if (value.length2() > 1) value.normalize() else value;
        if (clamped.length2() > stickNext.length2()) stickNext = clamped;
    }

    /// 合并四向动作、实体左摇杆和虚拟摇杆，返回方向与力度。
    /// 相反按键抵消，有效按键优先。两个摇杆分别过滤被屏蔽的方向后取力度较大者。
    pub fn vector() Vector2 {
        var digital: Vector2 = .zero;
        inline for (std.enums.values(Direction)) |dir| {
            const nav = comptime core.enums.fromTag(Nav, dir);
            if (getNav(nav)) |id| {
                if (held(id)) digital = digital.add(dir.toVector());
            }
        }
        if (digital.length2() > 0) return digital.normalize();

        const pad = filterStick(gamepad.stick());
        const virtual = filterStick(stickState);
        return if (virtual.length2() > pad.length2()) virtual else pad;
    }

    fn filterStick(value: Vector2) Vector2 {
        var result = value;
        if (value.x != 0 and navBlocked(if (value.x < 0) .left else .right)) {
            result.x = 0;
        }
        if (value.y != 0 and navBlocked(if (value.y < 0) .up else .down)) {
            result.y = 0;
        }
        if (result.equal(value)) return value;

        const zone = filteredStickDeadZone;
        std.debug.assert(zone >= 0 and zone < 1);
        return if (result.length2() <= zone * zone) .zero else result;
    }

    fn navBlocked(nav: Nav) bool {
        const id = getNav(nav) orelse return false;
        return blocked.contains(id);
    }

    /// 无输入时返回 null，斜向等分时优先横轴。
    pub fn direction() ?Direction {
        return Direction.fromVector(vector());
    }

    fn setHeld(id: Action, down: bool) void {
        if (state.contains(id) == down) return;
        state.setPresent(id, down);
        previous.setPresent(id, !down);
        input.press.pressed = input.press.pressed or down;
        input.press.released = input.press.released or !down;
    }

    /// 屏蔽本帧后续对这些动作及其绑定按键的查询。
    pub fn block(actions: []const Action) void {
        std.debug.assert(!camera.drawing);
        for (actions) |id| {
            blocked.insert(id);
            key.block(get(id));
        }
    }

    pub fn held(id: Action) bool {
        if (blocked.contains(id)) return false;
        return state.contains(id) or key.anyHeld(get(id));
    }

    pub fn pressed(id: Action) bool {
        if (blocked.contains(id)) return false;
        const fromState = state.contains(id) and !previous.contains(id);
        return fromState or key.anyPressed(get(id));
    }

    pub fn released(id: Action) bool {
        if (blocked.contains(id)) return false;
        const fromState = previous.contains(id) and !state.contains(id);
        return fromState or key.anyReleased(get(id));
    }

    /// 消费本帧此动作的虚拟按下及所有绑定键的实际按下。
    pub fn takePressed(id: Action) bool {
        std.debug.assert(!camera.drawing);
        if (blocked.contains(id)) return false;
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
        std.debug.assert(!camera.drawing);
        if (blocked.contains(id)) return false;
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
    pub fn stick() Vector2 {
        return state.leftStick;
    }

    pub fn rightStick() Vector2 {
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
            !next.rightStick.equal(.zero)) input.lastDevice = .gamepad;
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
            _ = key.set(@fromBackingInt(@intCast(code)), next.held(button));
        }
    }

    fn applyDeadZone(analog: Vector2, zone: f32) Vector2 {
        const length = analog.length();
        if (length <= zone) return .zero;
        const strength = (@min(length, 1) - zone) / (1 - zone);
        return analog.scale(strength / length);
    }
};

pub const mouse = struct {
    /// 按请求优先级从低到高排列，按住抓取时优先于悬停。
    pub const Style = enum { default, pointer, disabled, grab, grabbing };

    /// 只覆盖已配置的样式，缺省时回退到 default，再回退到游戏的基础光标。
    pub var styles: std.EnumMap(Style, Cursor) = .empty;
    var requestedStyle: Style = .default;
    var restoreCursor: ?Cursor = null;

    /// 请求本帧的光标样式，帧末统一应用。
    pub fn style(kind: Style) void {
        if (@backingInt(kind) > @backingInt(requestedStyle)) {
            requestedStyle = kind;
        }
    }

    fn applyCursor() void {
        const kind = if (input.lastDevice == .mouse) requestedStyle else .default;
        const cursor = styles.get(kind) orelse styles.get(.default);
        if (cursor) |value| {
            if (restoreCursor == null) restoreCursor = sk.app.getMouseCursor();
            sk.app.setMouseCursor(value);
        } else if (restoreCursor) |previous| {
            sk.app.setMouseCursor(previous);
            restoreCursor = null;
        }
    }

    /// 切回鼠标输入需超过的距离，单位为窗口像素。0 表示不限制距离。
    pub var wakeDistance: f32 = 3;
    // 距离不足时保留基准，让缓慢移动也能切回鼠标。
    var wakeOrigin: Vector2 = Vector2.inf.neg();
    // 当前帧收到移动事件，或逻辑位置因视口变化而改变。
    pub var moved: bool = false;
    pub var raw: Vector2 = Vector2.inf.neg(); // 原始像素坐标。
    // 帧开始时更新的游戏逻辑坐标；事件回调中仍为上一帧的值。
    pub var pos: Vector2 = Vector2.inf.neg();
    pub var rawScrollY: f32 = 0; // 本帧原始纵向滚轮增量。
    pub var scrollY: f32 = 0; // 本帧尚未消费的纵向滚轮增量。
    /// 本帧鼠标是否已被上层拦截，帧末自动重置。
    pub var blocked: bool = false;
    var hoverTaken: bool = false;

    fn activate() void {
        input.lastDevice, wakeOrigin = .{ .mouse, raw };
    }

    /// 拦截本帧后续鼠标交互：标记 blocked、消费滚轮并屏蔽鼠标按键。
    pub fn block() void {
        std.debug.assert(!camera.drawing);
        blocked, scrollY = .{ true, 0 };
        key.block(&.{ .MOUSE_LEFT, .MOUSE_RIGHT, .MOUSE_MIDDLE });
    }

    /// 阻止本帧后续控件通过 takeHover 取得悬停，不影响按键和滚轮。
    pub fn blockHover() void {
        std.debug.assert(!camera.drawing);
        hoverTaken = true;
    }

    /// 消费并返回本帧纵向滚轮增量，已消费时返回 0；不修改 rawScrollY。
    pub fn takeScrollY() f32 {
        std.debug.assert(!camera.drawing);
        const value = scrollY;
        scrollY = 0;
        return value;
    }

    // 判断鼠标逻辑坐标是否位于指定区域内。
    pub fn hover(area: anytype) bool {
        return area.contains(pos);
    }

    /// 鼠标命中、未被拦截且悬停尚未被取得时，取得悬停并返回 true。
    /// 按优先级从高到低调用，不消费按键或滚轮；仅允许在绘制期之外调用。
    pub fn takeHover(area: anytype) bool {
        std.debug.assert(!camera.drawing);
        if (blocked or hoverTaken or !hover(area)) return false;
        hoverTaken = true;
        return true;
    }
};
