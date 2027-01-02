//! 引擎共用的内存、计时、枚举与噪声工具。
const std = @import("std");

pub const Hash = u32;
pub const hash = std.hash.Fnv1a_32.hash;

pub fn oom() noreturn {
    @panic("out of memory");
}

/// 格式化到缓冲区，空间不足时终止。
pub fn format(buf: []u8, comptime fmt: []const u8, args: anytype) []u8 {
    return std.mem.print(buf, fmt, args) catch @panic("buffer too small");
}

/// 格式化为以零结尾的字符串，缓冲区不足时终止。
pub fn formatZ(buf: []u8, comptime fmt: []const u8, args: anytype) [:0]u8 {
    return std.mem.printSentinel(buf, fmt, args, 0) catch @panic("buffer too small");
}

/// 按模板中的 {字段名} 插入整数或字符串，返回值借用调用方的缓冲区。
/// 整数限 i64/u64 范围，模板中的大括号只能用于非空占位符。
pub fn formatNamed(buf: []u8, template: []const u8, args: anytype) []const u8 {
    return formatNamedStyles(buf, null, template, args).text;
}

pub fn isStyled(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "isStyled");
}

const NamedValue = union(enum) {
    string: []const u8,
    signed: i64,
    unsigned: u64,
};

fn NamedArg(comptime Range: type) type {
    const Style = if (Range == void) void else @FieldType(Range, "style");
    return struct {
        name: []const u8,
        value: NamedValue,
        style: ?Style = null,
    };
}

const NamedResult = struct { text: []const u8, count: usize };

fn namedValue(value: anytype) NamedValue {
    const signed = switch (@typeInfo(@TypeOf(value))) {
        .int => |info| info.signedness == .signed,
        .comptime_int => value < 0,
        .pointer => |info| return .{ .string = switch (info.size) {
            .slice, .one => value,
            .many, .c => std.mem.span(value),
        } },
        else => @compileError("named formatting requires an integer or string"),
    };
    if (signed) return .{ .signed = value };
    return .{ .unsigned = value };
}

/// 按模板插入参数，同时将带 isStyled 标记的参数区间写入 outStyles。
/// 整数类型最多 64 位，整数字面量限 i64/u64 范围。
pub fn formatNamedStyles(
    buf: []u8,
    outStyles: anytype,
    template: []const u8,
    args: anytype,
) NamedResult {
    const capture = @TypeOf(outStyles) != @TypeOf(null);
    const Range = if (capture) std.meta.Elem(@TypeOf(outStyles)) else void;
    const fields = @typeInfo(@TypeOf(args)).@"struct".field_names;
    var list: [fields.len]NamedArg(Range) = undefined;
    inline for (fields, 0..) |field, i| {
        const raw = &@field(args, field);
        const styled = comptime isStyled(@TypeOf(raw.*));
        const value = if (styled) &raw.value else raw;
        const isArray = @typeInfo(@TypeOf(value.*)) == .array;
        list[i] = .{
            .name = field,
            .value = if (isArray) .{ .string = value } else namedValue(value.*),
            .style = if (capture and styled) raw.style else null,
        };
    }
    const ranges: []Range = if (capture) outStyles[0..] else &.{};
    return formatNamedImpl(Range, buf, ranges, template, &list);
}

fn formatNamedImpl(
    comptime Range: type,
    buf: []u8,
    outStyles: []Range,
    template: []const u8,
    args: []const NamedArg(Range),
) NamedResult {
    var out = std.Io.Writer.fixed(buf);
    var rest = template;
    var styleCount: usize = 0;
    next: while (std.mem.findAny(u8, rest, "{}")) |start| {
        const tail = rest[start + 1 ..];
        const end = std.mem.findAny(u8, tail, "{}") orelse tail.len;
        const closed = end < tail.len and tail[end] == '}';
        std.debug.assert(rest[start] == '{' and end != 0 and closed);
        const prefix = rest[0..start];
        const key = tail[0..end];
        const suffix = tail[end + 1 ..];
        for (args) |arg| {
            if (!std.mem.eql(u8, key, arg.name)) continue;
            out.writeAll(prefix) catch @panic("buffer too small");
            const rangeStart = out.end;
            switch (arg.value) {
                .string => |value| out.writeAll(value) catch @panic("buffer too small"),
                .signed => |value| out.print("{d}", .{value}) catch
                    @panic("buffer too small"),
                .unsigned => |value| out.print("{d}", .{value}) catch
                    @panic("buffer too small"),
            }
            if (Range != void and out.end > rangeStart) {
                if (arg.style) |style| {
                    if (styleCount >= outStyles.len) @panic("style buffer too small");
                    outStyles[styleCount] = .{
                        .start = rangeStart,
                        .end = out.end,
                        .style = style,
                    };
                    styleCount += 1;
                }
            }
            rest = suffix;
            continue :next;
        }
        std.debug.panic("missing argument {s} in {s}", .{ key, template });
    }
    out.writeAll(rest) catch @panic("buffer too small");
    return .{ .text = out.buffered(), .count = styleCount };
}

pub fn toIndex(T: type, value: anytype) T {
    return switch (@typeInfo(@TypeOf(value))) {
        .@"enum" => @intCast(@backingInt(value)),
        .int, .comptime_int => @intCast(value),
        else => @compileError("index must be enum or int"),
    };
}

// 按小端字节序读取整数。
pub fn readInt(comptime T: type, bytes: anytype) T {
    return std.mem.readInt(T, bytes, .little);
}

pub const Counter = struct {
    child: std.mem.Allocator,
    // 各项独立统计，不要求读取时属于同一个瞬间。
    used: std.atomic.Value(usize) = .init(0),
    max: std.atomic.Value(usize) = .init(0),

    pub fn init(child: std.mem.Allocator) Counter {
        return .{ .child = child };
    }

    pub fn allocator(self: *Counter) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = @This().alloc,
                .resize = resize,
                .remap = remap,
                .free = frees,
            },
        };
    }

    const A = std.mem.Alignment;
    fn alloc(ctx: *anyopaque, len: usize, a: A, r: usize) ?[*]u8 {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(len, a, r) orelse return null;
        const used = self.used.fetchAdd(len, .monotonic) + len;
        if (used > self.max.load(.monotonic)) {
            _ = self.max.fetchMax(used, .monotonic);
        }
        return p;
    }

    fn resize(ctx: *anyopaque, b: []u8, a: A, len: usize, r: usize) bool {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        const stable = self.child.rawResize(b, a, len, r);
        if (stable) {
            if (len > b.len) {
                const growth = len - b.len;
                const used = self.used.fetchAdd(growth, .monotonic) + growth;
                if (used > self.max.load(.monotonic)) {
                    _ = self.max.fetchMax(used, .monotonic);
                }
            } else {
                _ = self.used.fetchSub(b.len - len, .monotonic);
            }
        }
        return stable;
    }

    fn remap(ctx: *anyopaque, m: []u8, a: A, len: usize, r: usize) ?[*]u8 {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        const n = self.child.rawRemap(m, a, len, r) orelse return null;
        if (len > m.len) {
            const growth = len - m.len;
            const used = self.used.fetchAdd(growth, .monotonic) + growth;
            if (used > self.max.load(.monotonic)) {
                _ = self.max.fetchMax(used, .monotonic);
            }
        } else {
            _ = self.used.fetchSub(m.len - len, .monotonic);
        }
        return n;
    }

    fn frees(ctx: *anyopaque, buf: []u8, a: A, r: usize) void {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        _ = self.used.fetchSub(buf.len, .monotonic);
        return self.child.rawFree(buf, a, r);
    }
};

pub fn pingPongProgress(t: f32) f32 {
    return 1 - @abs(2 * t - 1);
}

pub const Timer = struct {
    duration: f32,
    elapsed: f32 = 0,

    pub fn init(duration: f32) Timer {
        return Timer{ .duration = duration };
    }

    pub fn initFinished(duration: f32) Timer {
        return Timer{ .duration = duration, .elapsed = duration };
    }

    pub fn update(self: *Timer, delta: f32) void {
        std.debug.assert(delta >= 0);
        self.elapsed = @min(self.elapsed + delta, self.duration);
    }

    pub fn updateRunning(self: *Timer, delta: f32) bool {
        self.update(delta);
        return self.isRunning();
    }

    /// 跨过一个或多个周期时返回 true，保留最后一个周期内的余时。
    pub fn updateLooped(self: *Timer, delta: f32) bool {
        std.debug.assert(self.duration > 0 and delta >= 0);
        self.elapsed += delta;
        if (self.elapsed < self.duration) return false;
        self.elapsed = @mod(self.elapsed, self.duration);
        return true;
    }

    pub fn isRunning(self: *const Timer) bool {
        return self.elapsed < self.duration;
    }

    /// 返回已完整经过的步数，计时结束时也计入最后一个完整步长。
    pub fn stepIndex(self: *const Timer, step: f32) usize {
        std.debug.assert(step > 0);
        return @intFromFloat(self.elapsed / step);
    }

    pub fn isEvenStep(self: *const Timer, step: f32) bool {
        return self.stepIndex(step) & 1 == 0;
    }

    pub fn progress(self: *const Timer) f32 {
        if (!self.isRunning()) return 1;
        return self.elapsed / self.duration;
    }

    /// 将当前进度映射为 0 → 1 → 0，不推进计时器。配合 updateLooped 循环往返。
    pub fn pingPong(self: *const Timer) f32 {
        return pingPongProgress(self.progress());
    }

    /// 返回当前缓动进度，不推进计时器。部分曲线的结果可超出 0～1。
    pub fn ease(self: *const Timer, curve: Ease) f32 {
        return applyEase(curve, self.progress());
    }

    pub fn restart(self: *Timer) void {
        self.elapsed = 0;
    }

    pub fn stop(self: *Timer) void {
        self.elapsed = self.duration;
    }
};

/// 累积帧时间，由调用方按固定步长推进模拟。
pub const FixedStep = struct {
    /// 每个模拟步的时长，单位为秒。
    interval: f32 = 1.0 / 60.0,
    maxSteps: u32 = 5,
    elapsed: f64 = 0,

    /// 返回本帧应执行的步数。丢弃超过上限的完整步，保留不足一步的余量。
    pub fn update(self: *FixedStep, delta: f32) usize {
        std.debug.assert(std.math.isFinite(self.interval) and self.interval > 0);
        std.debug.assert(std.math.isFinite(delta) and delta >= 0);
        std.debug.assert(self.maxSteps > 0);

        self.elapsed += delta;
        if (self.elapsed < self.interval) return 0;

        const steps = self.elapsed / self.interval;
        self.elapsed = @mod(self.elapsed, self.interval);
        const limit: f64 = @floatFromInt(self.maxSteps);
        return @intFromFloat(@min(steps, limit));
    }

    /// 返回余量占一步的比例，供绘制时在前后两个模拟状态之间插值。
    pub fn alpha(self: *const FixedStep) f32 {
        return @floatCast(self.elapsed / self.interval);
    }
};

/// 缓动进度，输入 t 为 0～1；back 和 elastic 系列允许输出超出此范围。
/// In 由慢到快，Out 由快到慢，InOut 两端慢、中间快。
pub const ease = struct {
    pub fn smoothstep(t: f32) f32 {
        return t * t * (3 - 2 * t);
    }

    pub fn quadIn(t: f32) f32 {
        return t * t;
    }

    pub fn quadOut(t: f32) f32 {
        return 1 - quadIn(1 - t);
    }

    pub fn quadInOut(t: f32) f32 {
        return if (t < 0.5) quadIn(2 * t) * 0.5 else 1 - quadIn(2 - 2 * t) * 0.5;
    }

    pub fn cubeIn(t: f32) f32 {
        return t * t * t;
    }

    pub fn cubeOut(t: f32) f32 {
        return 1 - cubeIn(1 - t);
    }

    pub fn cubeInOut(t: f32) f32 {
        return if (t < 0.5) cubeIn(2 * t) * 0.5 else 1 - cubeIn(2 - 2 * t) * 0.5;
    }

    pub fn quartIn(t: f32) f32 {
        const square = t * t;
        return square * square;
    }

    pub fn quartOut(t: f32) f32 {
        return 1 - quartIn(1 - t);
    }

    pub fn quartInOut(t: f32) f32 {
        return if (t < 0.5) quartIn(2 * t) * 0.5 else 1 - quartIn(2 - 2 * t) * 0.5;
    }

    pub fn quintIn(t: f32) f32 {
        const square = t * t;
        return square * square * t;
    }

    pub fn quintOut(t: f32) f32 {
        return 1 - quintIn(1 - t);
    }

    pub fn quintInOut(t: f32) f32 {
        return if (t < 0.5) quintIn(2 * t) * 0.5 else 1 - quintIn(2 - 2 * t) * 0.5;
    }

    pub fn sinIn(t: f32) f32 {
        return 1 - @cos(t * (std.math.pi / 2.0));
    }

    pub fn sinOut(t: f32) f32 {
        return @sin(t * (std.math.pi / 2.0));
    }

    pub fn sinInOut(t: f32) f32 {
        return (1 - @cos(t * std.math.pi)) * 0.5;
    }

    pub fn circleIn(t: f32) f32 {
        return 1 - @sqrt(1 - t * t);
    }

    pub fn circleOut(t: f32) f32 {
        return @sqrt(t * (2 - t));
    }

    pub fn circleInOut(t: f32) f32 {
        return if (t < 0.5) circleIn(2 * t) * 0.5 else 1 - circleIn(2 - 2 * t) * 0.5;
    }

    pub fn backIn(t: f32) f32 {
        return t * t * t - t * @sin(t * std.math.pi);
    }

    pub fn backOut(t: f32) f32 {
        return 1 - backIn(1 - t);
    }

    pub fn backInOut(t: f32) f32 {
        return if (t < 0.5) backIn(2 * t) * 0.5 else 1 - backIn(2 - 2 * t) * 0.5;
    }

    pub fn linear(t: f32) f32 {
        return t;
    }

    pub fn expoIn(t: f32) f32 {
        return if (t == 0) 0 else @exp2(10 * t - 10);
    }

    pub fn expoOut(t: f32) f32 {
        return 1 - expoIn(1 - t);
    }

    pub fn expoInOut(t: f32) f32 {
        return if (t < 0.5) expoIn(2 * t) * 0.5 else 1 - expoIn(2 - 2 * t) * 0.5;
    }

    pub fn elasticIn(t: f32) f32 {
        if (t == 0 or t == 1) return t;
        const angle = (10 * t - 10.75) * (2.0 * std.math.pi / 3.0);
        return -@exp2(10 * t - 10) * @sin(angle);
    }

    pub fn elasticOut(t: f32) f32 {
        return 1 - elasticIn(1 - t);
    }

    pub fn elasticInOut(t: f32) f32 {
        return if (t < 0.5) elasticIn(2 * t) * 0.5 else 1 - elasticIn(2 - 2 * t) * 0.5;
    }

    pub fn bounceOut(t: f32) f32 {
        const n = 7.5625;
        const d: f32 = 2.75;
        if (t < 1 / d) return n * t * t;
        if (t < 2 / d) {
            const a = t - 1.5 / d;
            return n * a * a + 0.75;
        }
        if (t < 2.5 / d) {
            const b = t - 2.25 / d;
            return n * b * b + 0.9375;
        }
        const c = t - 2.625 / d;
        return n * c * c + 0.984375;
    }

    pub fn bounceIn(t: f32) f32 {
        return 1 - bounceOut(1 - t);
    }

    pub fn bounceInOut(t: f32) f32 {
        return if (t < 0.5) bounceIn(2 * t) * 0.5 else 1 - bounceIn(2 - 2 * t) * 0.5;
    }
};

/// 由 ease 中的公开曲线生成，枚举成员与函数同名。
pub const Ease = std.meta.DeclEnum(ease);

/// 输入限制在 0～1，曲线输出可以超出此范围。
pub fn applyEase(curve: Ease, progress: f32) f32 {
    const t = std.math.clamp(progress, 0, 1);
    return switch (curve) {
        inline else => |kind| @field(ease, @tagName(kind))(t),
    };
}

/// 可链式计算的进度值。init 保留原值，scale 和 mix 保留缓动的超调。
pub const Progress = struct {
    t: f32,

    pub fn init(t: f32) Progress {
        return .{ .t = t };
    }

    /// 将递增区间内的时间转为进度，区间外限制在 0～1。
    pub fn range(start: f32, end: f32, elapsed: f32) Progress {
        return init(@import("math.zig").progress(start, end, elapsed));
    }

    pub fn ease(self: Progress, curve: Ease) Progress {
        return init(applyEase(curve, self.t));
    }

    /// 在 0～1 内按正弦曲线从 0 升至 1 再回到 0。
    pub fn pulse(self: Progress) Progress {
        if (self.t == 0 or self.t == 1) return init(0);
        return init(@sin(self.t * std.math.pi));
    }

    pub fn scale(self: Progress, factor: f32) f32 {
        return self.t * factor;
    }

    pub fn mix(self: Progress, from: f32, target: f32) f32 {
        return std.math.lerp(from, target, self.t);
    }
};

/// 按顺序查找给定时间所在的阶段。每次采样用当前经过时间创建游标。
pub const Sequence = struct {
    elapsed: f32,

    pub fn init(elapsed: f32) Sequence {
        std.debug.assert(elapsed >= 0);
        return .{ .elapsed = elapsed };
    }

    /// 交界点归前一段。命中后，后续调用均返回 null。
    pub fn step(self: *Sequence, duration: f32) ?Progress {
        std.debug.assert(duration > 0);
        if (self.elapsed < 0) return null;
        if (self.elapsed > duration) {
            self.elapsed -= duration;
            return null;
        }

        const progress = self.elapsed / duration;
        self.elapsed = -1;
        return .init(progress);
    }
};

/// 计算半衰期平滑的插值比例。halfLife 为 0 时立即到达目标。
pub fn dampFactor(halfLife: f32, delta: f32) f32 {
    std.debug.assert(halfLife >= 0 and std.math.isFinite(halfLife));
    std.debug.assert(delta >= 0 and std.math.isFinite(delta));
    if (halfLife == 0) return 1;
    return 1 - @exp2(-delta / halfLife);
}

/// 在等距关键值间线性插值，有限的 t 限制在 0～1。
/// 支持浮点数和结构体。结构体优先调用自身的 mix，否则递归插值各字段。
pub fn sample(comptime T: type, items: []const T, t: f32) T {
    std.debug.assert(items.len > 0);
    std.debug.assert(std.math.isFinite(t));
    const last = items.len - 1;
    const progress = std.math.clamp(t, 0, 1);
    const at = @as(f64, progress) * @as(f64, @floatFromInt(last));
    const index: usize = @intFromFloat(at);
    if (index >= last) return items[last];
    const part: f32 = @floatCast(at - @floor(at));
    if (part == 0) return items[index];
    return mix(T, items[index], items[index + 1], part);
}

pub fn Keyframe(comptime T: type) type {
    return struct {
        at: f32,
        value: T,
        /// 从上一帧到这一帧的缓动曲线，首帧忽略此项。
        ease: Ease = .linear,
    };
}

/// 至少提供一个关键帧。时间须为有限值，帧时间严格递增，单位由调用方决定。
/// 区间外保持首尾值，类型和插值规则与 sample 相同。
pub fn sampleKeys(comptime T: type, keys: []const Keyframe(T), time: f32) T {
    std.debug.assert(keys.len > 0);
    std.debug.assert(std.math.isFinite(time));
    if (std.debug.runtime_safety) {
        var last = -std.math.inf(f32);
        for (keys) |key| {
            std.debug.assert(key.at > last and std.math.isFinite(key.at));
            last = key.at;
        }
    }
    if (time <= keys[0].at) return keys[0].value;
    const last = keys.len - 1;
    if (time >= keys[last].at) return keys[last].value;
    for (keys[0..last], keys[1..]) |prev, next| {
        if (time == next.at) return next.value;
        if (time < next.at) {
            const t = @import("math.zig").progress(prev.at, next.at, time);
            return mix(T, prev.value, next.value, applyEase(next.ease, t));
        }
    }
    unreachable;
}

fn mix(comptime T: type, from: T, to: T, t: f32) T {
    return switch (@typeInfo(T)) {
        .float => @floatCast(std.math.lerp(from, to, t)),
        .@"struct" => |info| {
            if (@hasDecl(T, "mix")) return from.mix(to, t);
            var result: T = undefined;
            inline for (info.field_names, info.field_types) |name, Field| {
                @field(result, name) =
                    mix(Field, @field(from, name), @field(to, name), t);
            }
            return result;
        },
        else => @compileError("unsupported interpolation type: " ++ @typeName(T)),
    };
}

/// 由外部进度驱动的属性曲线。不同标签生成独立类型。
pub fn Curve(comptime T: type, comptime tag: @EnumLiteral()) type {
    return union(enum) {
        pub const kind = tag;

        /// 持有单段补间的起止值，时间区间须满足 start < end。
        segment: struct {
            from: T,
            to: T,
            start: f32 = 0,
            end: f32 = 1,
            ease: Ease = .linear,
        },

        /// 借用至少一个关键帧，at 严格递增，采样期间切片必须有效。
        keys: []const Keyframe(T),

        /// progress 与曲线时间使用相同单位，区间外保持首尾值。
        pub fn sample(self: @This(), progress: f32) T {
            switch (self) {
                .segment => |s| {
                    const p = Progress.range(s.start, s.end, progress);
                    if (p.t == 0) return s.from;
                    if (p.t == 1) return s.to;
                    return mix(T, s.from, s.to, p.ease(s.ease).t);
                },
                .keys => |keys| return sampleKeys(T, keys, progress),
            }
        }
    };
}

/// 调用方持有的定时补间。类型和插值规则与 sample 相同，所有字段共享进度。
pub fn Tween(comptime T: type) type {
    return struct {
        const Self = @This();

        from: T,
        to: T,
        timer: Timer,
        curve: Ease,

        pub fn init(from: T, to: T, duration: f32, curve: Ease) Self {
            std.debug.assert(duration > 0 and std.math.isFinite(duration));
            const timer = Timer.init(duration);
            return .{ .from = from, .to = to, .timer = timer, .curve = curve };
        }

        /// 静止在给定值，之后可用 retarget 开始过渡。
        pub fn initAt(at: T, duration: f32, curve: Ease) Self {
            var tween = init(at, at, duration, curve);
            tween.timer.stop();
            return tween;
        }

        pub fn update(self: *Self, delta: f32) T {
            std.debug.assert(delta >= 0 and std.math.isFinite(delta));
            self.timer.update(delta);
            return self.value();
        }

        pub fn value(self: Self) T {
            if (self.finished()) return self.to;
            const progress = self.timer.progress();
            if (progress == 0) return self.from;
            return mix(T, self.from, self.to, applyEase(self.curve, progress));
        }

        pub fn finished(self: Self) bool {
            return !self.timer.isRunning();
        }

        /// 从当前值向新目标重新计时，目标相同则保持原进度。
        pub fn retarget(self: *Self, to: T) void {
            if (std.meta.eql(self.to, to)) return;
            self.from = self.value();
            self.to = to;
            self.timer.restart();
        }

        pub fn jumpTo(self: *Self, to: T) void {
            self.from = to;
            self.to = to;
            self.timer.stop();
        }
    };
}

/// 保留速度的阻尼弹簧，支持 f32 和 Vector2。可直接改变 velocity 施加冲量。
pub fn Spring(comptime T: type) type {
    if (T != f32 and T != @import("math.zig").Vector2) {
        @compileError("Spring requires f32 or Vector2");
    }
    return struct {
        value: T,
        velocity: T = if (T == f32) 0 else .zero,
        frequency: f32 = 4, // 无阻尼固有频率，单位 Hz。
        damping: f32 = 1, // 阻尼比，0 为无阻尼，1 为临界阻尼。

        /// 将目标视为在本次更新期间静止，返回经过 delta 秒后的值。
        pub fn update(self: *@This(), target: T, delta: f32) T {
            std.debug.assert(self.frequency > 0 and std.math.isFinite(self.frequency));
            std.debug.assert(self.damping >= 0 and std.math.isFinite(self.damping));
            std.debug.assert(delta >= 0 and std.math.isFinite(delta));
            if (delta == 0) return self.value;

            const step = SpringStep.init(self.frequency, self.damping, delta);
            if (T == f32) {
                step.apply(&self.value, &self.velocity, target);
            } else {
                step.apply(&self.value.x, &self.velocity.x, target.x);
                step.apply(&self.value.y, &self.velocity.y, target.y);
            }
            return self.value;
        }
    };
}

// 位移和速度的闭式解系数，同一步的两个轴共用。
const SpringStep = struct {
    position: f64,
    velocity: f64,
    positionFromVelocity: f64,
    velocityFromPosition: f64,

    fn init(frequency: f64, damping: f64, delta: f64) SpringStep {
        const omega = 2 * std.math.pi * frequency;
        const decay = omega * damping;
        var cosine: f64 = undefined;
        var sineOverRate: f64 = undefined;
        if (damping < 1) {
            const rate = omega * @sqrt(1 - damping * damping);
            const envelope = @exp(-decay * delta);
            cosine = envelope * @cos(rate * delta);
            sineOverRate = envelope * @sin(rate * delta) / rate;
        } else if (damping == 1) {
            cosine = @exp(-omega * delta);
            sineOverRate = cosine * delta;
        } else {
            // 用慢衰减项和两项之差计算，避免接近临界阻尼时相减损失精度。
            const root = @sqrt(damping * damping - 1);
            const gap = 2 * omega * root;
            const slow = @exp(-omega * delta / (damping + root));
            const difference = -slow * std.math.expm1(-gap * delta);
            cosine = slow - difference * 0.5;
            sineOverRate = difference / gap;
        }
        return .{
            .position = cosine + decay * sineOverRate,
            .velocity = cosine - decay * sineOverRate,
            .positionFromVelocity = sineOverRate,
            .velocityFromPosition = -omega * omega * sineOverRate,
        };
    }

    fn apply(self: SpringStep, value: *f32, speed: *f32, target: f64) void {
        const offset = value.* - target;
        const nextOffset = self.position * offset + self.positionFromVelocity * speed.*;
        const nextSpeed = self.velocityFromPosition * offset + self.velocity * speed.*;
        value.* = @floatCast(target + nextOffset);
        speed.* = @floatCast(nextSpeed);
    }
};

pub const enums = struct {
    fn fieldDefault(V: type) ?V {
        // 外层 null 表示必填，内层 null 是可选字段的默认值。
        return if (@typeInfo(V) == .optional) @as(V, null) else null;
    }

    /// 以枚举名作为字段名，可选类型默认值为 null，其余字段必填。
    pub fn FieldStruct(E: type, V: type) type {
        return std.enums.EnumFieldStruct(E, V, fieldDefault(V));
    }

    /// 按名称顺序生成从零开始的连续枚举，空列表生成空枚举。
    pub fn fromNames(comptime names: []const []const u8) type {
        if (names.len == 0) return enum {};
        const Tag = std.math.IntFittingRange(0, names.len - 1);
        @setEvalBranchQuota(names.len + 1000);
        const values: [names.len]Tag = std.simd.iota(Tag, names.len);
        return @Enum(Tag, .exhaustive, names, &values);
    }

    // 根据配置字段生成连续枚举。
    pub fn fromField(items: anytype, comptime field: []const u8) type {
        @setEvalBranchQuota(items.len + 1000);
        var names: [items.len][]const u8 = undefined;
        for (items, 0..) |item, index| {
            const value = @field(item, field);
            const isLiteral = @typeInfo(@TypeOf(value)) == .enum_literal;
            names[index] = if (isLiteral) @tagName(value) else value;
        }
        return fromNames(&names);
    }

    pub fn len(comptime E: type) usize {
        return @typeInfo(E).@"enum".field_names.len;
    }

    pub fn inRange(e: anytype, min: @TypeOf(e), max: @TypeOf(e)) bool {
        const v = @backingInt(e);
        return v >= @backingInt(min) and v <= @backingInt(max);
    }

    pub fn next(value: anytype) @TypeOf(value) {
        const values = std.enums.values(@TypeOf(value));
        for (values, 0..) |item, i| {
            if (item == value) return values[(i + 1) % values.len];
        }
        unreachable;
    }

    /// 按标签名转换枚举值、带标签联合体或字符串。目标枚举须包含源标签。
    pub fn fromTag(E: type, value: anytype) E {
        return switch (@typeInfo(@TypeOf(value))) {
            .@"enum" => switch (value) {
                inline else => |tag| @field(E, @tagName(tag)),
            },
            .@"union" => fromTag(E, std.meta.activeTag(value)),
            else => std.meta.stringToEnum(E, value).?,
        };
    }

    pub const array = struct {
        const Array = std.EnumArray;

        /// 按枚举字段名构造数组，缺省规则与 FieldStruct 一致。
        pub fn fromFields(
            E: type,
            V: type,
            comptime fields: FieldStruct(E, V),
        ) Array(E, V) {
            return comptime Array(E, V).initDefault(fieldDefault(V), fields);
        }

        /// 按 V 的枚举字段 key 构造数组。每个键必须配置一次。
        pub fn fromList(
            V: type,
            comptime key: []const u8,
            comptime list: []const V,
        ) Array(@FieldType(V, key), V) {
            const E = @FieldType(V, key);
            return comptime blk: {
                const print = std.fmt.comptimePrint;
                var result: Array(E, V) = .initUndefined();
                var missing: std.EnumSet(E) = .full;
                for (list) |value| {
                    const tag = @field(value, key);
                    if (!missing.contains(tag))
                        @compileError(print("duplicate key {any}", .{tag}));
                    missing.remove(tag);
                    result.set(tag, value);
                }
                var keys = missing.iterator();
                if (keys.next()) |tag|
                    @compileError(print("missing key {any}", .{tag}));
                break :blk result;
            };
        }
    };
};

pub const noise = struct {
    /// 一维值噪声。位置必须有限且非负，输出在 [-1, 1]。
    pub fn value1D(position: f64, seed: u32) f32 {
        std.debug.assert(std.math.isFinite(position) and position >= 0);
        const wrapped = @mod(position, 0x1p32);
        const whole = @floor(wrapped);
        const index: u32 = @intFromFloat(whole);
        const t: f32 = @floatCast(wrapped - whole);
        const a = valueAt(index, seed);
        const b = valueAt(index +% 1, seed);
        return std.math.lerp(a, b, ease.smoothstep(t));
    }

    fn valueAt(index: u32, seed: u32) f32 {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, index, .little);
        const bits = std.hash.Wyhash.hash(seed, &bytes);
        const value: f32 = @floatFromInt(bits >> 40);
        return value / 0x1p23 - 1;
    }
};
