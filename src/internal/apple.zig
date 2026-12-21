//! macOS 与 iOS 共用系统字体，公共层负责缓存和图集。
const std = @import("std");

const core = @import("core.zig");
const platform = @import("platform.zig");

const Init = std.process.Init;

extern fn CFLocaleCopyPreferredLanguages() ?*const anyopaque;
extern fn CFArrayGetCount(*const anyopaque) isize;
extern fn CFArrayGetValueAtIndex(*const anyopaque, isize) *const anyopaque;

pub fn readLanguage(_: Init, buf: []u8) ?[]const u8 {
    const list = CFLocaleCopyPreferredLanguages() orelse return null;
    defer CFRelease(list);
    if (CFArrayGetCount(list) == 0) return null;
    const tag = CFArrayGetValueAtIndex(list, 0);
    const size: isize = @intCast(buf.len);
    if (!CFStringGetCString(tag, buf.ptr, size, 0x08000100)) return null;
    const name = std.mem.sliceTo(buf, 0);
    return if (name.len == 0) null else name;
}

const Object = *anyopaque;
const Selector = *const anyopaque;

fn property(comptime T: type, object: Object, name: [:0]const u8) T {
    const get: *const fn (Object, Selector) callconv(.c) T =
        @ptrCast(&objc_msgSend);
    return get(object, sel_registerName(name));
}

extern fn objc_getClass([*:0]const u8) ?Object;
extern fn sel_registerName([*:0]const u8) Selector;
extern "objc" fn objc_msgSend() void;

pub const gamepad = struct {
    const State = platform.gamepad.State;
    const Button = platform.gamepad.Button;
    const Vector2 = platform.gamepad.Vector2;

    var library: ?std.DynLib = null;
    var controllerClass: ?Object = null;

    pub fn init() void {
        library = std.DynLib.open(
            "/System/Library/Frameworks/GameController.framework/GameController",
        ) catch return;
        controllerClass = objc_getClass("GCController");
    }

    pub fn deinit() void {
        if (library) |*lib| lib.close();
    }

    pub fn poll(_: f32) State {
        const class = controllerClass orelse return .{};
        const controllers = property(?Object, class, "controllers") orelse return .{};
        const count = property(usize, controllers, "count");
        const item: *const fn (Object, Selector, usize) callconv(.c) Object =
            @ptrCast(&objc_msgSend);
        const objectAt = sel_registerName("objectAtIndex:");
        var result: State = .{};
        for (0..count) |index| {
            const entry = item(controllers, objectAt, index);
            const profile = property(?Object, entry, "extendedGamepad") orelse continue;
            const dpad = property(Object, profile, "dpad");
            var state: State = .{
                .leftStick = stick(property(Object, profile, "leftThumbstick")),
                .rightStick = stick(property(Object, profile, "rightThumbstick")),
                .triggers = .{
                    property(f32, property(Object, profile, "leftTrigger"), "value"),
                    property(f32, property(Object, profile, "rightTrigger"), "value"),
                },
            };
            inline for (.{ "up", "down", "left", "right" }) |button| {
                state.set(@field(Button, button), pressed(dpad, button));
            }
            state.set(.south, pressed(profile, "buttonA"));
            state.set(.east, pressed(profile, "buttonB"));
            state.set(.west, pressed(profile, "buttonX"));
            state.set(.north, pressed(profile, "buttonY"));
            state.set(.start, pressed(profile, "buttonMenu"));
            state.set(.back, pressed(profile, "buttonOptions"));
            state.set(.home, pressed(profile, "buttonHome"));
            state.set(.l3, pressed(profile, "leftThumbstickButton"));
            state.set(.r3, pressed(profile, "rightThumbstickButton"));
            state.set(.lb, pressed(profile, "leftShoulder"));
            state.set(.rb, pressed(profile, "rightShoulder"));
            result.merge(state);
        }
        return result;
    }

    fn stick(object: Object) Vector2 {
        const x = property(f32, property(Object, object, "xAxis"), "value");
        const y = property(f32, property(Object, object, "yAxis"), "value");
        return .xy(x, -y);
    }

    fn pressed(object: Object, name: [:0]const u8) bool {
        const button = property(?Object, object, name) orelse return false;
        return property(u8, button, "isPressed") != 0;
    }
};

// 当前平台的用户数据目录，路径写入调用方缓冲区。
pub fn dataPath(info: Init, name: []const u8, buf: []u8) []const u8 {
    const home = info.environ_map.get("HOME") orelse @panic("HOME not set");
    if (@import("builtin").os.tag == .ios)
        return core.format(buf, "{s}/Library/Application Support", .{home});
    return core.format(buf, "{s}/Library/Application Support/{s}", .{ home, name });
}

pub const font = struct {
    const Char = platform.font.Char;
    const Buffer = platform.font.Buffer;
    const Metrics = platform.font.Metrics;
    const Option = platform.font.Option;

    var base: *anyopaque = undefined; // 保存所选字体，字号变化时复制。
    var current: ?*anyopaque = null; // 当前像素字号的字体。
    var colorSpace: ?*anyopaque = null; // 复用设备 RGB 色彩空间。

    // 通用名称映射到系统字体，自定义名称交给 CoreText 解析。
    // 返回完整名称的字节数，缓冲不足时返回零。
    pub fn open(option: Option, nameBuffer: []u8) usize {
        if (std.mem.eql(u8, option.family, "sans-serif")) {
            const language = string("zh-Hans");
            defer CFRelease(language);
            // 2 是系统界面字体，避免依赖系统字体的私有名称。
            base = CTFontCreateUIFontForLanguage(2, option.size, language) orelse
                @panic("system font unavailable");
        } else {
            const name = string(if (std.mem.eql(u8, option.family, "serif"))
                "Times New Roman"
            else if (std.mem.eql(u8, option.family, "monospace"))
                "Menlo"
            else
                option.family);
            defer CFRelease(name);
            base = CTFontCreateWithName(name, option.size, null) orelse
                @panic("font unavailable");
        }
        if (option.weight == .bold) {
            // CoreText 的加粗符号特征占第 1 位。
            const bold = CTFontCreateCopyWithSymbolicTraits(base, //
                0, null, 2, 2) orelse @panic("bold font unavailable");
            CFRelease(base);
            base = bold;
        }
        colorSpace = CGColorSpaceCreateDeviceRGB() orelse
            @panic("coregraphics: failed to create rgb color space");
        // 从选中的 CoreText 字体读取名称，不使用请求名称。
        const name = CTFontCopyFamilyName(base);
        defer CFRelease(name);
        if (!CFStringGetCString(
            name,
            nameBuffer.ptr,
            @intCast(nameBuffer.len),
            0x08000100,
        )) return 0;
        return std.mem.sliceTo(nameBuffer, 0).len;
    }

    // 字号变化只替换当前字体，原始字体保留到关闭。
    pub fn resize(size: f32) Metrics {
        if (current) |value| CFRelease(value);
        const value = CTFontCreateCopyWithAttributes(base, //
            size, null, null) orelse @panic("font size unavailable");
        current = value;
        const ascent = CTFontGetAscent(value);
        const descent = CTFontGetDescent(value);
        return .{
            .ascent = @floatCast(ascent),
            .descent = @floatCast(descent),
            .height = @floatCast(@max(size, //
                ascent + descent + CTFontGetLeading(value))),
        };
    }

    // 释放 CoreFoundation 字体对象及色彩空间。
    pub fn close() void {
        CFRelease(current.?);
        CGColorSpaceRelease(colorSpace.?);
        CFRelease(base);
    }

    // 单码位使用 CTLine，交给系统处理代理对和字体回退。
    pub fn pixels(code: u32, buffer: *Buffer) Char {
        var utf8: [4]u8 = undefined;
        const count = std.unicode.utf8Encode(@intCast(code), &utf8) //
            catch @panic("invalid font code point");
        const text = string(utf8[0..count]);
        defer CFRelease(text);
        // 字典只在创建富文本期间借用键和值，不需要持有回调。
        const keys = [_]*const anyopaque{
            kCTFontAttributeName,
            kCTForegroundColorFromContextAttributeName,
        };
        const values = [_]*const anyopaque{ current.?, kCFBooleanTrue };
        const attrs = CFDictionaryCreate(null, &keys, //
            &values, keys.len, null, null) orelse
            @panic("corefoundation: failed to create font attributes");
        defer CFRelease(attrs);
        const styled = CFAttributedStringCreate(null, text, attrs) orelse
            @panic("corefoundation: failed to create styled font text");
        defer CFRelease(styled);
        const line = CTLineCreateWithAttributedString(styled) orelse
            @panic("coretext: failed to create font line");
        defer CFRelease(line);
        // 使用系统的字形图像边界，也覆盖没有轮廓路径的字形。
        var bounds = CTLineGetImageBounds(line, null);
        // 空格等无可见像素的字形可能返回 CGRectNull，仍保留前进距离。
        if (!std.math.isFinite(bounds.origin.x) or
            !std.math.isFinite(bounds.origin.y))
            bounds = .{
                .origin = .{ .x = 0, .y = 0 },
                .size = .{ .width = 0, .height = 0 },
            };
        const left = @floor(bounds.origin.x);
        const bottom = @floor(bounds.origin.y);
        const top = @ceil(bounds.origin.y + bounds.size.height);
        const width: usize = @intFromFloat(
            @ceil(bounds.origin.x + bounds.size.width) - left,
        );
        const height: usize = @intFromFloat(top - bottom);
        const char = Char{
            .rect = .{
                .min = .xy(@floatCast(left), @floatCast(-top)),
                .size = .xy(@floatFromInt(width), @floatFromInt(height)),
            },
            .advance = @floatCast(CTLineGetTypographicBounds(line, //
                null, null, null)),
        };
        if (width == 0 or height == 0) return char;
        const stride = width + 2;
        buffer.resize(width, height);
        // 1 是 kCGImageAlphaPremultipliedLast，直接生成预乘 RGBA 数据。
        const context = CGBitmapContextCreate(buffer.data.ptr, //
            stride, height + 2, 8, stride * 4, colorSpace, 1) orelse
            @panic("font bitmap unavailable");
        defer CGContextRelease(context);
        CGContextSetShouldAntialias(context, true);
        CGContextSetShouldSmoothFonts(context, false);
        CGContextSetRGBFillColor(context, 1, 1, 1, 1);
        CGContextSetTextPosition(context, 1 - left, 1 - bottom);
        CTLineDraw(line, context);
        return char;
    }
};

// UTF-8 编码编号为 kCFStringEncodingUTF8，CoreFoundation 复制输入字节。
fn string(text: []const u8) *anyopaque {
    return CFStringCreateWithBytes(null, text.ptr, //
        @intCast(text.len), 0x08000100, false) orelse
        @panic("corefoundation: failed to create UTF-8 string");
}

// Apple 64 位平台的 CGFloat 是 double，CFIndex 是有符号指针宽度。
const Point = extern struct { x: f64, y: f64 };
const Size = extern struct { width: f64, height: f64 };
const Rect = extern struct { origin: Point, size: Size };
extern fn CFRelease(*const anyopaque) void;
extern fn CFStringCreateWithBytes(
    ?*anyopaque,
    [*]const u8,
    isize,
    u32,
    bool,
) ?*anyopaque;
extern fn CFDictionaryCreate(
    ?*anyopaque,
    [*]const *const anyopaque,
    [*]const *const anyopaque,
    isize,
    ?*const anyopaque,
    ?*const anyopaque,
) ?*anyopaque;
extern fn CFAttributedStringCreate(
    ?*anyopaque,
    *const anyopaque,
    *const anyopaque,
) ?*anyopaque;
extern var kCFBooleanTrue: *const anyopaque;
extern var kCTFontAttributeName: *const anyopaque;
extern var kCTForegroundColorFromContextAttributeName: *const anyopaque;
extern fn CTFontCreateUIFontForLanguage(u32, f64, *const anyopaque) ?*anyopaque;
extern fn CTFontCreateWithName(*const anyopaque, f64, ?*const anyopaque) ?*anyopaque;
extern fn CTFontCreateCopyWithSymbolicTraits(
    *const anyopaque,
    f64,
    ?*const anyopaque,
    u32,
    u32,
) ?*anyopaque;
extern fn CTFontCreateCopyWithAttributes(
    *const anyopaque,
    f64,
    ?*const anyopaque,
    ?*const anyopaque,
) ?*anyopaque;
extern fn CTFontGetAscent(*const anyopaque) f64;
extern fn CTFontGetDescent(*const anyopaque) f64;
extern fn CTFontGetLeading(*const anyopaque) f64;
extern fn CTLineCreateWithAttributedString(*const anyopaque) ?*anyopaque;
extern fn CTLineGetImageBounds(*const anyopaque, ?*anyopaque) Rect;
extern fn CTLineGetTypographicBounds(
    *const anyopaque,
    ?*f64,
    ?*f64,
    ?*f64,
) f64;
extern fn CTLineDraw(*const anyopaque, *anyopaque) void;
extern fn CGColorSpaceCreateDeviceRGB() ?*anyopaque;
extern fn CGColorSpaceRelease(*anyopaque) void;
extern fn CGBitmapContextCreate(
    [*]u8,
    usize,
    usize,
    usize,
    usize,
    ?*anyopaque,
    u32,
) ?*anyopaque;
extern fn CGContextRelease(*anyopaque) void;
extern fn CGContextSetShouldAntialias(*anyopaque, bool) void;
extern fn CGContextSetShouldSmoothFonts(*anyopaque, bool) void;
extern fn CGContextSetRGBFillColor(*anyopaque, f64, f64, f64, f64) void;
extern fn CGContextSetTextPosition(*anyopaque, f64, f64) void;

extern fn CTFontCopyFamilyName(*const anyopaque) *anyopaque;
extern fn CFStringGetCString(*const anyopaque, [*]u8, isize, u32) bool;

pub const textInput = struct {
    const app = @import("sokol").app;
    const ios = @import("builtin").os.tag == .ios;
    const Range = extern struct { location: usize, length: usize };
    var editor: ?Object = null;

    extern fn objc_allocateClassPair(Object, [*:0]const u8, usize) ?Object;
    extern fn objc_registerClassPair(Object) void;
    extern fn class_addMethod(Object, Selector, *const anyopaque, [*:0]const u8) u8;

    fn method(
        cls: Object,
        name: [:0]const u8,
        imp: *const anyopaque, //
        types: [:0]const u8,
    ) void {
        if (class_addMethod(cls, sel_registerName(name), imp, types) == 0)
            @panic("cannot register text input method");
    }

    fn editorClass() Object {
        const name = "ZhuYuTextInput";
        if (objc_getClass(name)) |cls| return cls;
        const base = objc_getClass(if (ios) "UITextField" else "NSTextView").?;
        const cls = objc_allocateClassPair(base, name, 0).?;
        if (ios) {
            method(cls, "textChanged", &changed, "v@:");
            method(cls, "textFieldShouldReturn:", &done, "B@:@");
        } else {
            method(cls, "insertText:replacementRange:", &insert, "v@:@{_NSRange=QQ}");
            method(cls, "doCommandBySelector:", &command, "v@::");
        }
        objc_registerClassPair(cls);
        return cls;
    }

    fn set(obj: Object, name: [:0]const u8, value: anytype) void {
        const send: *const fn (Object, Selector, @TypeOf(value)) callconv(.c) void =
            @ptrCast(&objc_msgSend);
        send(obj, sel_registerName(name), value);
    }

    fn bytes(obj: Object) []const u8 {
        return std.mem.span(property([*:0]const u8, obj, "UTF8String"));
    }

    // iOS 保留一个空格，使空输入框上的退格也能触发编辑事件。
    fn resetField(field: Object) void {
        const space = string(" ");
        defer CFRelease(space);
        set(field, "setText:", space);
    }

    fn changed(field: Object, _: Selector) callconv(.c) void {
        if (property(?Object, field, "markedTextRange") != null) return;
        const text = bytes(property(Object, field, "text"));
        if (text.len == 0) {
            platform.textInput.send(8);
        } else {
            platform.textInput.commit(if (text[0] == ' ') text[1..] else text);
        }
        resetField(field);
    }

    fn done(_: Object, _: Selector, _: Object) callconv(.c) bool {
        platform.textInput.send(13);
        return false;
    }

    // macOS 的预编辑由 NSTextView 持有，只转发 insertText 提交的字符串。
    fn insert(view: Object, _: Selector, value: Object, _: Range) callconv(.c) void {
        const responds: *const fn (Object, Selector, Selector) callconv(.c) u8 =
            @ptrCast(&objc_msgSend);
        const rich = responds(value, sel_registerName("respondsToSelector:"), //
            sel_registerName("string")) != 0;
        const text = if (rich) property(Object, value, "string") else value;
        platform.textInput.commit(bytes(text));
        const empty = string("");
        defer CFRelease(empty);
        set(view, "setString:", empty);
    }

    fn command(_: Object, _: Selector, sel: Selector) callconv(.c) void {
        if (sel == sel_registerName("deleteBackward:")) platform.textInput.send(8);
        if (sel == sel_registerName("insertTab:")) platform.textInput.send(9);
        if (sel == sel_registerName("insertNewline:")) platform.textInput.send(13);
        if (sel == sel_registerName("cancelOperation:")) platform.textInput.send(27);
    }

    fn focus(window: Object, view: Object) void {
        const send: *const fn (Object, Selector, Object) callconv(.c) u8 =
            @ptrCast(&objc_msgSend);
        _ = send(window, sel_registerName("makeFirstResponder:"), view);
    }

    pub fn setRect(rect: @import("math.zig").Rect) void {
        const scale = app.dpiScale();
        const height = rect.size.y;
        const y = if (ios) rect.min.y else app.heightf() - rect.min.y - height;
        const frame: Rect = .{
            .origin = .{ .x = rect.min.x / scale, .y = y / scale },
            .size = .{ .width = rect.size.x / scale, .height = height / scale },
        };
        set(editor.?, "setFrame:", frame);
    }

    pub fn start() void {
        const raw = if (ios) app.iosGetWindow() else app.macosGetWindow();
        const window = @constCast(raw.?);
        const frame: Rect = .{
            .origin = .{ .x = 0, .y = 0 },
            .size = .{ .width = 1, .height = 1 },
        };
        const alloc = property(Object, editorClass(), "alloc");
        const init: *const fn (Object, Selector, Rect) callconv(.c) Object =
            @ptrCast(&objc_msgSend);
        const view = init(alloc, sel_registerName("initWithFrame:"), frame);
        editor = view;
        if (ios) {
            set(view, "setAlpha:", @as(f64, 0));
            set(view, "setAutocorrectionType:", @as(isize, 1));
            set(view, "setAutocapitalizationType:", @as(isize, 0));
            set(view, "setDelegate:", view);
            resetField(view);
            const listen: *const fn (
                Object,
                Selector,
                Object,
                Selector,
                usize,
            ) callconv(.c) void = @ptrCast(&objc_msgSend);
            const addTarget = sel_registerName("addTarget:action:forControlEvents:");
            listen(view, addTarget, view, sel_registerName("textChanged"), 1 << 17);
            set(window, "addSubview:", view);
            _ = property(bool, view, "becomeFirstResponder");
        } else {
            set(view, "setAlphaValue:", @as(f64, 0));
            set(view, "setRichText:", false);
            set(property(Object, window, "contentView"), "addSubview:", view);
            focus(window, view);
        }
    }

    pub fn stop() void {
        const view = editor.?;
        if (ios) {
            _ = property(bool, view, "resignFirstResponder");
        } else {
            const window = @constCast(app.macosGetWindow().?);
            focus(window, property(Object, window, "contentView"));
        }
        property(void, view, "removeFromSuperview");
        property(void, view, "release");
        editor = null;
    }
};
