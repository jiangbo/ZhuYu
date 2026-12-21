const std = @import("std");
const root = @import("root");
const sk = @import("sokol");

const platform = @import("platform.zig");

const Init = std.process.Init;

pub const gamepad = struct {
    const State = platform.gamepad.State;
    const Button = platform.gamepad.Button;

    const Device = struct {
        id: c_int,
        state: State = .{},
        hat: State = .{},

        fn sample(self: Device) State {
            var result = self.state;
            result.buttons |= self.hat.buttons;
            if (result.triggers[0] == 0 and result.held(.lt)) result.triggers[0] = 1;
            if (result.triggers[1] == 0 and result.held(.rt)) result.triggers[1] = 1;
            return result;
        }
    };
    const gamepadSources = 0x01000400; // SOURCE_JOYSTICK | SOURCE_GAMEPAD
    var devices: [4]?Device = @splat(null);
    var checkDelay: f32 = 0;

    pub fn reset() void {
        devices = @splat(null);
        checkDelay = 0;
    }

    pub fn poll(delta: f32) State {
        checkDelay -= delta;
        const check = checkDelay <= 0;
        if (check) checkDelay = 1;
        var state: State = .{};
        for (&devices) |*slot| {
            const device = slot.* orelse continue;
            if (check and !connected(device.id, false)) {
                slot.* = null;
            } else {
                state.merge(device.sample());
            }
        }
        return state;
    }

    // Sokol 先调用原生回调，再尝试把 MotionEvent 解析为触屏输入。
    pub fn handleEvent(raw: ?*const anyopaque) callconv(.c) bool {
        const event = raw orelse return false;
        const id = AInputEvent_getDeviceId(event);
        const source = AInputEvent_getSource(event);
        const known = findDevice(id);
        const fromPad = source & gamepadSources != 0;
        const fromDpad = source & 0x200 != 0 and (known != null or connected(id, true));
        if (!fromPad and !fromDpad) return false;
        const kind = AInputEvent_getType(event);
        if (kind != 1 and kind != 2) return false;
        const device = known orelse addDevice(id) orelse return true;

        switch (kind) {
            1 => updateKey(&device.state, event), // AINPUT_EVENT_TYPE_KEY
            2 => updateMotion(device, event), // AINPUT_EVENT_TYPE_MOTION
            else => unreachable,
        }
        return true;
    }

    fn findDevice(id: c_int) ?*Device {
        for (&devices) |*slot| {
            if (slot.*) |*device| if (device.id == id) return device;
        }
        return null;
    }

    fn addDevice(id: c_int) ?*Device {
        for (&devices) |*slot| {
            if (slot.* != null) continue;
            slot.* = .{ .id = id };
            return &slot.*.?;
        }
        return null;
    }

    fn updateKey(state: *State, event: *const anyopaque) void {
        const button: Button = switch (AKeyEvent_getKeyCode(event)) {
            19 => .up,
            20 => .down,
            21 => .left,
            22 => .right,
            96 => .south,
            97 => .east,
            99 => .west,
            100 => .north,
            102 => .lb,
            103 => .rb,
            104 => .lt,
            105 => .rt,
            106 => .l3,
            107 => .r3,
            108 => .start,
            109 => .back,
            110 => .home,
            else => return,
        };
        state.set(button, AKeyEvent_getAction(event) == 0);
    }

    fn updateMotion(device: *Device, event: *const anyopaque) void {
        const state = &device.state;
        const hat = &device.hat;
        switch (AMotionEvent_getAction(event) & 0xff) {
            2 => { // AMOTION_EVENT_ACTION_MOVE
                state.leftStick = .xy(axis(event, 0), axis(event, 1));
                state.rightStick = .xy(axis(event, 11), axis(event, 14)); // AXIS_Z / RZ
                state.triggers = .{
                    @max(axis(event, 17), axis(event, 23)), // AXIS_LTRIGGER / BRAKE
                    @max(axis(event, 18), axis(event, 22)), // AXIS_RTRIGGER / GAS
                };
                const x = axis(event, 15); // AXIS_HAT_X
                const y = axis(event, 16); // AXIS_HAT_Y
                hat.set(.up, y < -0.5);
                hat.set(.down, y > 0.5);
                hat.set(.left, x < -0.5);
                hat.set(.right, x > 0.5);
            },
            3 => { // AMOTION_EVENT_ACTION_CANCEL
                state.leftStick = .zero;
                state.rightStick = .zero;
                state.triggers = @splat(0);
                hat.* = .{};
            },
            else => {},
        }
    }

    fn axis(event: *const anyopaque, index: c_int) f32 {
        return AMotionEvent_getAxisValue(event, index, 0);
    }

    fn connected(id: c_int, requireGamepad: bool) bool {
        var attached: ?*Vm = null;
        const e = threadEnv(&attached) orelse return false;
        defer if (attached) |vm| {
            _ = vm.*.DetachCurrentThread(vm);
        };
        const jni = e.*;
        defer if (jni.ExceptionCheck(e) != 0) jni.ExceptionClear(e);
        const class = jni.FindClass(e, "android/view/InputDevice") orelse return false;
        defer jni.DeleteLocalRef(e, class);
        const get = jni.GetStaticMethodID(
            e,
            class,
            "getDevice",
            "(I)Landroid/view/InputDevice;",
        ) orelse return false;
        const args: [1]Value = .{.{ .int = id }};
        const input = jni.CallStaticObjectMethodA(e, class, get, &args) orelse
            return false;
        defer jni.DeleteLocalRef(e, input);
        if (!requireGamepad) return true;
        const sources = jni.GetMethodID(e, class, "getSources", "()I");
        const flags = jni.CallIntMethodA(e, input, sources orelse return false, null);
        return flags & gamepadSources != 0;
    }

    extern "android" fn AInputEvent_getDeviceId(*const anyopaque) c_int;
    extern "android" fn AInputEvent_getSource(*const anyopaque) c_int;
    extern "android" fn AInputEvent_getType(*const anyopaque) c_int;
    extern "android" fn AKeyEvent_getAction(*const anyopaque) c_int;
    extern "android" fn AKeyEvent_getKeyCode(*const anyopaque) c_int;
    extern "android" fn AMotionEvent_getAction(*const anyopaque) c_int;
    extern "android" fn AMotionEvent_getAxisValue(*const anyopaque, c_int, usize) f32;
};

// JNI 固定槽位，只声明本模块调用的方法，其余位置保留指针大小。
const Jni = extern struct {
    beforeFindClass: [6]?*anyopaque,
    FindClass: *const fn (*Env, [*:0]const u8) callconv(.c) ?*anyopaque,
    beforeExceptionDescribe: [9]?*anyopaque,
    ExceptionDescribe: *const fn (*Env) callconv(.c) void,
    ExceptionClear: *const fn (*Env) callconv(.c) void,
    beforePushLocalFrame: [1]?*anyopaque,
    PushLocalFrame: *const fn (*Env, c_int) callconv(.c) c_int,
    PopLocalFrame: *const fn (*Env, ?*anyopaque) callconv(.c) ?*anyopaque,
    NewGlobalRef: *const fn (*Env, ?*anyopaque) callconv(.c) ?*anyopaque,
    DeleteGlobalRef: *const fn (*Env, ?*anyopaque) callconv(.c) void,
    DeleteLocalRef: *const fn (*Env, ?*anyopaque) callconv(.c) void,
    beforeNewObjectA: [6]?*anyopaque,
    NewObjectA: *const fn (
        *Env,
        ?*anyopaque,
        *anyopaque,
        ?[*]const Value,
    ) callconv(.c) ?*anyopaque,
    GetObjectClass: *const fn (*Env, ?*anyopaque) callconv(.c) ?*anyopaque,
    beforeGetMethodID: [1]?*anyopaque,
    GetMethodID: *const fn (
        *Env,
        ?*anyopaque,
        [*:0]const u8,
        [*:0]const u8,
    ) callconv(.c) ?*anyopaque,
    beforeCallObjectMethodA: [2]?*anyopaque,
    CallObjectMethodA: *const fn (
        *Env,
        ?*anyopaque,
        *anyopaque,
        ?[*]const Value,
    ) callconv(.c) ?*anyopaque,
    beforeCallIntMethodA: [14]?*anyopaque,
    CallIntMethodA: *const fn (
        *Env,
        ?*anyopaque,
        *anyopaque,
        ?[*]const Value,
    ) callconv(.c) c_int,
    beforeCallFloatMethodA: [5]?*anyopaque,
    CallFloatMethodA: *const fn (
        *Env,
        ?*anyopaque,
        *anyopaque,
        ?[*]const Value,
    ) callconv(.c) f32,
    beforeCallVoidMethodA: [5]?*anyopaque,
    CallVoidMethodA: *const fn (
        *Env,
        ?*anyopaque,
        *anyopaque,
        ?[*]const Value,
    ) callconv(.c) void,
    beforeGetFieldID: [30]?*anyopaque,
    GetFieldID: *const fn (
        *Env,
        ?*anyopaque,
        [*:0]const u8,
        [*:0]const u8,
    ) callconv(.c) ?*anyopaque,
    beforeGetIntField: [5]?*anyopaque,
    GetIntField: *const fn (*Env, ?*anyopaque, *anyopaque) callconv(.c) c_int,
    beforeGetFloatField: [1]?*anyopaque,
    GetFloatField: *const fn (*Env, ?*anyopaque, *anyopaque) callconv(.c) f32,
    beforeGetStaticMethodID: [10]?*anyopaque,
    GetStaticMethodID: *const fn (
        *Env,
        ?*anyopaque,
        [*:0]const u8,
        [*:0]const u8,
    ) callconv(.c) ?*anyopaque,
    beforeCallStaticObjectMethodA: [2]?*anyopaque,
    CallStaticObjectMethodA: *const fn (
        *Env,
        ?*anyopaque,
        *anyopaque,
        ?[*]const Value,
    ) callconv(.c) ?*anyopaque,
    beforeGetStaticFieldID: [27]?*anyopaque,
    GetStaticFieldID: *const fn (
        *Env,
        ?*anyopaque,
        [*:0]const u8,
        [*:0]const u8,
    ) callconv(.c) ?*anyopaque,
    GetStaticObjectField: *const fn (
        *Env,
        ?*anyopaque,
        *anyopaque,
    ) callconv(.c) ?*anyopaque,
    beforeNewString: [17]?*anyopaque,
    NewString: *const fn (*Env, [*]const u16, c_int) callconv(.c) ?*anyopaque,
    GetStringLength: *const fn (*Env, ?*anyopaque) callconv(.c) c_int,
    GetStringChars: *const fn (
        *Env,
        ?*anyopaque,
        ?*u8,
    ) callconv(.c) ?[*]const u16,
    ReleaseStringChars: *const fn (
        *Env,
        ?*anyopaque,
        [*]const u16,
    ) callconv(.c) void,
    beforeExceptionCheck: [61]?*anyopaque,
    ExceptionCheck: *const fn (*Env) callconv(.c) u8,
    NewDirectByteBuffer: *const fn (*Env, [*]u8, i64) callconv(.c) ?*anyopaque,
};

// JavaVM 可以跨线程使用，JNIEnv 只在所属线程内使用。
const Vm = *const extern struct {
    beforeAttach: [4]?*anyopaque,
    AttachCurrentThread: *const fn (*Vm, *?*Env, ?*anyopaque) callconv(.c) c_int,
    DetachCurrentThread: *const fn (*Vm) callconv(.c) c_int,
    GetEnv: *const fn (*Vm, *?*Env, c_int) callconv(.c) c_int,
};

// JNIEnv 是函数表指针，NDK 向应用提供它的地址。
const Env = *const Jni;

// JNI 参数共用 jvalue 布局，jlong 保持大小和对齐。
const Value = extern union {
    int: c_int,
    long: i64,
    float: f32,
    object: ?*anyopaque,
};

// 对应 NDK android/native_activity.h，保持完整字段顺序和 C 内存布局。
const Activity = extern struct {
    callbacks: *anyopaque,
    vm: ?*anyopaque,
    env: *Env,
    clazz: ?*anyopaque,
    internalDataPath: [*:0]const u8,
    externalDataPath: ?[*:0]const u8,
    sdkVersion: i32,
    instance: ?*anyopaque,
    assetManager: ?*anyopaque,
    obbPath: ?[*:0]const u8,
};

// 游戏回调继续使用 IO，窗口配置由 window.run 写入后返回给 Sokol。
var threaded: std.Io.Threaded = undefined;
pub var desc: ?sk.app.Desc = null;

extern fn AAssetManager_open(?*anyopaque, [*:0]const u8, c_int) ?*anyopaque;
extern fn AAsset_getLength64(*anyopaque) i64;
extern fn AAsset_read(*anyopaque, [*]u8, usize) c_int;
extern fn AAsset_close(*anyopaque) void;

// 后台打开 APK 资源，按实际长度分配并读取。
pub fn readAsset(path: [:0]const u8, allocator: std.mem.Allocator) ![]u8 {
    const activity: *const Activity =
        @ptrCast(@alignCast(sk.app.androidGetNativeActivity().?));
    const asset = AAssetManager_open(activity.assetManager, path, 2) orelse
        return error.FileNotFound;
    defer AAsset_close(asset);
    const size: usize = @intCast(AAsset_getLength64(asset));
    const data = try allocator.alloc(u8, size);
    errdefer allocator.free(data);
    var offset: usize = 0;
    while (offset < data.len) {
        const remaining = data[offset..];
        const count = AAsset_read(asset, remaining.ptr, remaining.len);
        if (count < 0) return error.ReadFailed;
        if (count == 0) return error.UnexpectedEof;
        offset += @intCast(count);
    }
    return data;
}

// 只在当前线程尚未关联时附加，调用方负责在使用后解除关联。
fn threadEnv(attached: *?*Vm) ?*Env {
    const raw = sk.app.androidGetNativeActivity() orelse return null;
    const activity: *const Activity = @ptrCast(@alignCast(raw));
    const vm: *Vm = @ptrCast(@alignCast(activity.vm orelse return null));
    var env: ?*Env = null;
    switch (vm.*.GetEnv(vm, &env, 0x00010006)) {
        0 => return env,
        -2 => {
            if (vm.*.AttachCurrentThread(vm, &env, null) != 0) return null;
            attached.* = vm;
            return env;
        },
        else => return null,
    }
}

// 系统字体和输入法共用游戏线程的 JNI 关联，按需建立，退出时解除。
var gameVm: ?*Vm = null;

fn gameEnv() *Env {
    return threadEnv(&gameVm) orelse @panic("game JNI thread unavailable");
}

pub fn deinit() void {
    if (gameVm) |vm| {
        if (vm.*.DetachCurrentThread(vm) != 0) @panic("game JNI detach failed");
    }
    threaded.deinit();
}

pub fn readLanguage(_: Init, buf: []u8) ?[]const u8 {
    var attached: ?*Vm = null;
    const e = threadEnv(&attached) orelse return null;
    defer if (attached) |vm| {
        _ = vm.*.DetachCurrentThread(vm);
    };
    const jni = e.*;
    defer if (jni.ExceptionCheck(e) != 0) jni.ExceptionClear(e);
    if (jni.PushLocalFrame(e, 4) != 0) return null;
    defer _ = jni.PopLocalFrame(e, null);

    const class = jni.FindClass(e, "java/util/Locale") orelse return null;
    const localeSig = "()Ljava/util/Locale;";
    const find = jni.GetStaticMethodID;
    const get = find(e, class, "getDefault", localeSig) orelse return null;
    const locale = jni.CallStaticObjectMethodA(e, class, get, null) orelse return null;
    const textSig = "()Ljava/lang/String;";
    const lookup = jni.GetMethodID;
    const tag = lookup(e, class, "toLanguageTag", textSig) orelse return null;
    const name = jni.CallObjectMethodA(e, locale, tag, null) orelse return null;
    const len: usize = @intCast(jni.GetStringLength(e, name));
    const chars = jni.GetStringChars(e, name, null) orelse return null;
    defer jni.ReleaseStringChars(e, name, chars);
    return platform.languageFromUtf16(chars[0..len], buf);
}

// 返回系统给出的私有目录绝对路径，路径在进程内一直有效。
pub fn dataPath(_: Init, _: []const u8, _: []u8) []const u8 {
    const activity: *const Activity =
        @ptrCast(@alignCast(sk.app.androidGetNativeActivity().?));
    return std.mem.span(activity.internalDataPath);
}

// 初始化安卓运行环境，再调用游戏入口取得窗口配置。
pub export fn sokol_main(_: c_int, _: ?*?[*:0]u8) sk.app.Desc {
    const gpa_ = std.heap.c_allocator;
    threaded = .init(gpa_, .{});

    // 只供 main 初始化阶段使用。
    var arena = std.heap.ArenaAllocator.init(gpa_);
    defer arena.deinit();
    var environ_map = std.process.Environ.Map.init(gpa_);
    defer environ_map.deinit();

    const result = root.main(.{
        .minimal = .{
            .args = .{ .vector = &.{} },
            .environ = .empty,
        },
        .arena = &arena,
        .gpa = gpa_,
        .io = threaded.io(),
        .environ_map = &environ_map,
        .preopens = .empty,
    });
    if (@typeInfo(@TypeOf(result)) == .error_union) {
        _ = result catch |e| std.debug.panic("android main: {}", .{e});
    }
    return desc orelse @panic("android main must call window.run()");
}

extern fn __android_log_write(
    priority: c_int,
    tag: [*:0]const u8,
    text: [*:0]const u8,
) c_int;

extern fn __android_log_assert(
    condition: ?[*:0]const u8, // 传 null，直接使用格式化消息。
    tag: [*:0]const u8,
    format: [*:0]const u8,
    ...,
) noreturn;

// 将标准库日志直接写入 Logcat，只保留等级和消息。
pub fn log(
    comptime level: std.log.Level,
    comptime _: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const prefix = comptime level.asText() ++ ": ";
    // 对应 Android 的 ERROR、WARN、INFO、DEBUG 等级。
    const priority: c_int = switch (level) {
        .err => 6,
        .warn => 5,
        .info => 4,
        .debug => 3,
    };
    var buffer: [4000]u8 = undefined;
    const message = std.mem.printSentinel(&buffer, //
        prefix ++ format, args, 0) catch {
        const suffix = "...[truncated]";
        @memcpy(buffer[buffer.len - suffix.len - 1 ..][0..suffix.len], suffix);
        buffer[buffer.len - 1] = 0;
        _ = __android_log_write(priority, "ZhuYu", @ptrCast(&buffer));
        return;
    };
    _ = __android_log_write(priority, "ZhuYu", message);
}

// 显式 panic 和 Zig 安全检查统一使用安卓的崩溃输出。
pub const panic = std.debug.FullPanic(panicMessage);

fn panicMessage(message: []const u8, _: ?usize) noreturn {
    __android_log_assert(
        null,
        "ZhuYu",
        "panic: %.*s",
        @as(c_int, @intCast(message.len)),
        message.ptr,
    );
}

// Android 系统字体和平台入口共用 JNI 声明。
pub const font = struct {
    const Char = platform.font.Char;
    const Buffer = platform.font.Buffer;
    const Metrics = platform.font.Metrics;
    const Option = platform.font.Option;

    var paint: *anyopaque = undefined; // 持有字体、字号、字重及中文语言设置。
    var bounds: *anyopaque = undefined; // 每个字形复用的整数边界对象。
    var metrics: *anyopaque = undefined; // 字号变化时复用的字体度量对象。
    var bitmapClass: *anyopaque = undefined; // 扩容时调用静态工厂需要的类引用。
    var config: *anyopaque = undefined; // ALPHA_8 配置，只存覆盖率。
    var bitmap: ?*anyopaque = null; // 容量不足时替换的系统位图。
    var canvas: ?*anyopaque = null; // 与当前位图绑定的离屏画布。
    var bitmapWidth: c_int = 0; // 当前位图宽度，包含透明边框。
    var bitmapHeight: c_int = 0; // 当前位图高度，包含透明边框。
    var rowBytes: usize = 0; // 系统位图实际行跨度，可能含对齐字节。

    // 方法及字段 ID 在初始化时查找，生成字形时直接调用。
    var setSize: *anyopaque = undefined;
    var getMetrics: *anyopaque = undefined;
    var getBounds: *anyopaque = undefined;
    var measureText: *anyopaque = undefined;
    var createBitmap: *anyopaque = undefined;
    var canvasClass: *anyopaque = undefined;
    var canvasInit: *anyopaque = undefined;
    var eraseColor: *anyopaque = undefined;
    var drawText: *anyopaque = undefined;
    var copyPixels: *anyopaque = undefined;
    var getRowBytes: *anyopaque = undefined;
    var boundFields: [4]*anyopaque = undefined; // left、top、right、bottom。
    var metricFields: [3]*anyopaque = undefined; // ascent、descent、leading。

    // 打开系统字体，在游戏线程取得 JNI 环境，所有持久对象使用全局引用。
    // 返回写入的名称字节数，旧系统无法查询时返回零。
    pub fn open(option: Option, nameBuffer: []u8) usize {
        const e = gameEnv();
        JniCall.begin(e);
        defer JniCall.end(e);
        const jni = e.*;

        const paintClass = JniCall.class(e, "android/graphics/Paint");
        const rectClass = JniCall.class(e, "android/graphics/Rect");
        const metricsClass = JniCall.class(e, "android/graphics/Paint$FontMetrics");
        const typefaceClass = JniCall.class(e, "android/graphics/Typeface");
        const localeClass = JniCall.class(e, "java/util/Locale");
        bitmapClass = JniCall.hold(e, JniCall.class(e, "android/graphics/Bitmap"));
        canvasClass = JniCall.hold(e, JniCall.class(e, "android/graphics/Canvas"));
        const configClass = JniCall.class(e, "android/graphics/Bitmap$Config");
        config = JniCall.hold(e, JniCall.staticObject(e, configClass, "ALPHA_8", //
            "Landroid/graphics/Bitmap$Config;"));

        // Paint 的第 0 位开启抗锯齿；采样过滤仍由公共字形图集控制。
        const paintInit = JniCall.method(e, paintClass, "<init>", "(I)V");
        paint = JniCall.hold(e, JniCall.object(e, jni.NewObjectA(e, paintClass, //
            paintInit, &.{.{ .int = 1 }})));
        const rectInit = JniCall.method(e, rectClass, "<init>", "()V");
        const rect = jni.NewObjectA(e, rectClass, rectInit, null);
        bounds = JniCall.hold(e, JniCall.object(e, rect));
        const metricsInit = JniCall.method(e, metricsClass, "<init>", "()V");
        metrics = JniCall.hold(e, JniCall.object(e, jni.NewObjectA(e, metricsClass, //
            metricsInit, null)));

        // 字体名称使用标准 UTF-8 转 UTF-16，避免 JNI 修改版 UTF-8 的限制。
        const len = std.unicode.calcUtf16LeLen(option.family) catch
            @panic("font name is not valid UTF-8");
        var name: [1024]u16 = undefined; // JNI 按长度读取，不需要结尾零。
        if (len > name.len) @panic("font name exceeds 1024 UTF-16 units");
        _ = std.unicode.utf8ToUtf16Le(name[0..len], option.family) catch unreachable;
        const family = JniCall.object(e, jni.NewString(e, &name, @intCast(len)));
        const create = JniCall.object(e, jni.GetStaticMethodID(e, typefaceClass, //
            "create", "(Ljava/lang/String;I)Landroid/graphics/Typeface;"));
        const face = JniCall.object(e, jni.CallStaticObjectMethodA(e, typefaceClass, //
            create, &.{
                .{ .object = family },
                .{ .int = if (option.weight == .bold) 1 else 0 },
            }));
        var nameLen: usize = 0; // 未取得名称时由公共层使用 family。
        // API 34 才公开系统字体族查询；旧系统清除方法查找异常。
        const getName = jni.GetMethodID(
            e,
            typefaceClass,
            "getSystemFontFamilyName",
            "()Ljava/lang/String;",
        );
        if (getName) |get| {
            if (jni.CallObjectMethodA(e, face, get, null)) |selected| {
                const count = jni.GetStringLength(e, selected);
                const chars = jni.GetStringChars(e, selected, null) orelse
                    @panic("android font: failed to get font name characters");
                defer jni.ReleaseStringChars(e, selected, chars);
                // 直接从 JNI 借用的 UTF-16 写入名称缓冲，不分配中间字符串。
                const selectedName = chars[0..@intCast(count)];
                if (std.unicode.calcWtf8Len(selectedName) <= nameBuffer.len) {
                    nameLen = std.unicode.utf16LeToUtf8(
                        nameBuffer,
                        selectedName,
                    ) catch @panic("invalid font name");
                }
            }
            JniCall.check(e);
        } else {
            jni.ExceptionClear(e);
        }
        const setTypeface = JniCall.method(e, paintClass, "setTypeface", //
            "(Landroid/graphics/Typeface;)Landroid/graphics/Typeface;");
        _ = jni.CallObjectMethodA(e, paint, setTypeface, &.{.{ .object = face }});
        JniCall.check(e);
        const locale = JniCall.staticObject(e, localeClass, "SIMPLIFIED_CHINESE", //
            "Ljava/util/Locale;");
        JniCall.call(e, paint, JniCall.method(e, paintClass, "setTextLocale", //
            "(Ljava/util/Locale;)V"), &.{.{ .object = locale }});
        const setColor = JniCall.method(e, paintClass, "setColor", "(I)V");
        JniCall.call(e, paint, setColor, &.{.{ .int = -1 }});

        setSize = JniCall.method(e, paintClass, "setTextSize", "(F)V");
        getMetrics = JniCall.method(e, paintClass, "getFontMetrics", //
            "(Landroid/graphics/Paint$FontMetrics;)F");
        getBounds = JniCall.method(e, paintClass, "getTextBounds", //
            "(Ljava/lang/String;IILandroid/graphics/Rect;)V");
        measureText = JniCall.method(e, paintClass, "measureText", //
            "(Ljava/lang/String;)F");
        createBitmap = JniCall.object(e, jni.GetStaticMethodID(e, bitmapClass, //
            "createBitmap", //
            "(IILandroid/graphics/Bitmap$Config;)Landroid/graphics/Bitmap;"));
        canvasInit = JniCall.method(e, canvasClass, "<init>", //
            "(Landroid/graphics/Bitmap;)V");
        eraseColor = JniCall.method(e, bitmapClass, "eraseColor", "(I)V");
        drawText = JniCall.method(e, canvasClass, "drawText", //
            "(Ljava/lang/String;FFLandroid/graphics/Paint;)V");
        copyPixels = JniCall.method(e, bitmapClass, "copyPixelsToBuffer", //
            "(Ljava/nio/Buffer;)V");
        getRowBytes = JniCall.method(e, bitmapClass, "getRowBytes", "()I");
        for ([_][*:0]const u8{ "left", "top", "right", "bottom" }, 0..) |key, i| {
            boundFields[i] = JniCall.object(e, jni.GetFieldID(e, rectClass, key, "I"));
        }
        for ([_][*:0]const u8{ "ascent", "descent", "leading" }, 0..) |key, i| {
            const field = jni.GetFieldID(e, metricsClass, key, "F");
            metricFields[i] = JniCall.object(e, field);
        }
        return nameLen;
    }

    // Android 的 ascent 为负，公共层统一使用正的基线上方距离。
    pub fn resize(size: f32) Metrics {
        const e = gameEnv();
        JniCall.call(e, paint, setSize, &.{.{ .float = size }});
        const height = e.*.CallFloatMethodA(e, paint, //
            getMetrics, &.{.{ .object = metrics }});
        JniCall.check(e);
        const ascent = e.*.GetFloatField(e, metrics, metricFields[0]);
        const descent = e.*.GetFloatField(e, metrics, metricFields[1]);
        const leading = e.*.GetFloatField(e, metrics, metricFields[2]);
        JniCall.check(e);
        return .{
            .ascent = -ascent,
            .descent = descent,
            .height = @max(size, @max(height, descent - ascent + leading)),
        };
    }

    // 单个码位编码成 UTF-16，位图覆盖率转换为白色 RGBA。
    pub fn pixels(code: u32, buffer: *Buffer) Char {
        const e = gameEnv();
        JniCall.begin(e);
        defer JniCall.end(e);
        const jni = e.*;
        var utf16: [2]u16 = undefined;
        var count: c_int = 1;
        if (code <= 0xffff) {
            utf16[0] = @intCast(code);
        } else {
            utf16[0] = @intCast(0xd800 + ((code - 0x10000) >> 10));
            utf16[1] = @intCast(0xdc00 + ((code - 0x10000) & 0x3ff));
            count = 2;
        }
        const text = JniCall.object(e, jni.NewString(e, &utf16, count));
        JniCall.call(e, paint, getBounds, &.{
            .{ .object = text }, .{ .int = 0 },
            .{ .int = count },   .{ .object = bounds },
        });
        const left = jni.GetIntField(e, bounds, boundFields[0]);
        const top = jni.GetIntField(e, bounds, boundFields[1]);
        const width = jni.GetIntField(e, bounds, boundFields[2]) - left;
        const height = jni.GetIntField(e, bounds, boundFields[3]) - top;
        const advance = jni.CallFloatMethodA(e, paint, //
            measureText, &.{.{ .object = text }});
        JniCall.check(e);
        const char = Char{
            .rect = .{
                .min = .xy(@floatFromInt(left), @floatFromInt(top)),
                .size = .xy(@floatFromInt(width), @floatFromInt(height)),
            },
            .advance = advance,
        };
        if (width == 0 or height == 0) return char;
        const stride: usize = @intCast((width + 2) * 4);
        const len = stride * @as(usize, @intCast(height + 2));
        grow(e, width + 2, height + 2);
        const alphaLen = rowBytes * @as(usize, @intCast(bitmapHeight));
        const pixelsBuffer = buffer.reserve(len + alphaLen);
        const data = pixelsBuffer[0..len];
        const alpha = pixelsBuffer[len..];
        JniCall.call(e, bitmap.?, eraseColor, &.{.{ .int = 0 }});
        JniCall.call(e, canvas.?, drawText, &.{
            .{ .object = text },
            .{ .float = @floatFromInt(1 - left) },
            .{ .float = @floatFromInt(1 - top) },
            .{ .object = paint },
        });
        const bytes = jni.NewDirectByteBuffer(e, alpha.ptr, @intCast(alpha.len));
        const bufferRef = JniCall.object(e, bytes);
        JniCall.call(e, bitmap.?, copyPixels, &.{.{ .object = bufferRef }});
        @memset(data, 0);
        for (0..@as(usize, @intCast(height))) |y| {
            for (0..@as(usize, @intCast(width))) |x| {
                const offset = (y + 1) * stride + (x + 1) * 4;
                const coverage = alpha[(y + 1) * rowBytes + x + 1];
                @memset(data[offset..][0..4], coverage);
            }
        }
        return char;
    }

    // 位图和画布只在容量不足时替换，读回时遵循系统返回的行跨度。
    fn grow(e: *Env, width: c_int, height: c_int) void {
        if (width <= bitmapWidth and height <= bitmapHeight) return;
        const jni = e.*;
        if (canvas) |value| jni.DeleteGlobalRef(e, value);
        if (bitmap) |value| jni.DeleteGlobalRef(e, value);
        bitmapWidth = @max(width, bitmapWidth);
        bitmapHeight = @max(height, bitmapHeight);
        const created = jni.CallStaticObjectMethodA(e, bitmapClass, createBitmap, &.{
            .{ .int = bitmapWidth }, .{ .int = bitmapHeight },
            .{ .object = config },
        });
        bitmap = JniCall.hold(e, JniCall.object(e, created));
        canvas = JniCall.hold(e, JniCall.object(e, jni.NewObjectA(e, canvasClass, //
            canvasInit, &.{.{ .object = bitmap }})));
        const stride = jni.CallIntMethodA(e, bitmap, getRowBytes, null);
        JniCall.check(e);
        rowBytes = @intCast(stride);
    }

    // 释放系统字体的全局引用。
    pub fn close() void {
        const e = gameEnv();
        const jni = e.*;
        if (canvas) |value| jni.DeleteGlobalRef(e, value);
        if (bitmap) |value| jni.DeleteGlobalRef(e, value);
        for ([_]*anyopaque{
            paint, bounds, metrics, bitmapClass, canvasClass, config,
        }) |value| jni.DeleteGlobalRef(e, value);
    }
};

const JniCall = struct {
    // 原生线程不会自动清理局部引用，每次批量调用建立独立引用帧。
    fn begin(e: *Env) void {
        if (e.*.PushLocalFrame(e, 32) != 0) fail(e);
    }

    // 退出引用帧时释放本次调用创建的全部局部引用。
    fn end(e: *Env) void {
        _ = e.*.PopLocalFrame(e, null);
    }

    // 系统异常输出到 Logcat 后终止，避免带着未处理异常继续调用 JNI。
    fn check(e: *Env) void {
        if (e.*.ExceptionCheck(e) != 0) fail(e);
    }

    // 保留 Java 异常堆栈，再进入引擎的统一 panic 日志。
    fn fail(e: *Env) noreturn {
        e.*.ExceptionDescribe(e);
        e.*.ExceptionClear(e);
        @panic("Android JNI call failed");
    }

    // 必须返回对象或 ID 的 JNI 调用统一检查空值与异常。
    fn object(e: *Env, value: ?*anyopaque) *anyopaque {
        check(e);
        return value orelse @panic("Android JNI object unavailable");
    }

    // 全局引用跨越本次调用，关闭时统一释放。
    fn hold(e: *Env, value: *anyopaque) *anyopaque {
        return object(e, e.*.NewGlobalRef(e, value));
    }

    // 仅查找 Android 自带的系统类，不需要应用的类加载器。
    fn class(e: *Env, name: [*:0]const u8) *anyopaque {
        return object(e, e.*.FindClass(e, name));
    }

    // 查找 Java 实例方法。
    fn method(
        e: *Env,
        owner: *anyopaque,
        name: [*:0]const u8, //
        signature: [*:0]const u8,
    ) *anyopaque {
        return object(e, e.*.GetMethodID(e, owner, name, signature));
    }

    // 读取系统框架公开的单例对象，如中文语言和位图配置。
    fn staticObject(
        e: *Env,
        owner: *anyopaque,
        name: [*:0]const u8, //
        signature: [*:0]const u8,
    ) *anyopaque {
        const field = object(e, e.*.GetStaticFieldID(e, owner, name, signature));
        return object(e, e.*.GetStaticObjectField(e, owner, field));
    }

    // 所有实例 void 方法都在调用后立即检查 Java 异常。
    fn call(e: *Env, value: *anyopaque, id: *anyopaque, args: []const Value) void {
        e.*.CallVoidMethodA(e, value, id, args.ptr);
        check(e);
    }
};

// zhu.Activity 管理 UI 线程的编辑框，游戏线程按帧取走已提交的文字。
pub const textInput = struct {
    var host: *anyopaque = undefined;
    var open: *anyopaque = undefined;
    var move: *anyopaque = undefined;
    var close: *anyopaque = undefined;
    var read: *anyopaque = undefined;

    pub fn init() void {
        const activity: *const Activity =
            @ptrCast(@alignCast(sk.app.androidGetNativeActivity().?));
        // NativeActivity 持有 Activity 全局引用，启动时仍在 UI 线程。
        host = activity.clazz.?;
        const e = activity.env;
        const cls = JniCall.object(e, e.*.GetObjectClass(e, host));
        defer e.*.DeleteLocalRef(e, cls);
        open = JniCall.method(e, cls, "startTextInput", "()V");
        move = JniCall.method(e, cls, "setTextInputRect", "(FF)V");
        close = JniCall.method(e, cls, "stopTextInput", "()V");
        read = JniCall.method(e, cls, "pollTextInput", "()Ljava/lang/String;");
    }

    pub fn start() void {
        JniCall.call(gameEnv(), host, open, &.{});
    }

    pub fn setRect(rect: @import("math.zig").Rect) void {
        JniCall.call(gameEnv(), host, move, &.{
            .{ .float = rect.min.x }, .{ .float = rect.min.y },
        });
    }

    pub fn stop() void {
        JniCall.call(gameEnv(), host, close, &.{});
    }

    pub fn poll() void {
        const e = gameEnv();
        const value = e.*.CallObjectMethodA(e, host, read, null);
        JniCall.check(e);
        const text = value orelse return;
        defer e.*.DeleteLocalRef(e, text);
        const len: usize = @intCast(e.*.GetStringLength(e, text));
        const ptr = e.*.GetStringChars(e, text, null) orelse JniCall.fail(e);
        defer e.*.ReleaseStringChars(e, text, ptr);
        var iter = std.unicode.Utf16LeIterator.init(ptr[0..len]);
        while (iter.nextCodepoint() catch null) |cp| {
            if (cp == 8 or cp >= 32) platform.textInput.send(cp);
            if (cp == '\n') platform.textInput.send(13);
        }
    }
};
