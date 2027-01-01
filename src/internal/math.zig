//! 数学函数、向量与几何形状。
const std = @import("std");

/// 返回两个整数的浮点比值，分母不能为零。
pub fn ratio(a: anytype, b: anytype) f32 {
    std.debug.assert(b != 0);
    const numerator: f32 = @floatFromInt(a);
    const denominator: f32 = @floatFromInt(b);
    return numerator / denominator;
}

/// 以不超过 step 的步长接近目标，到达后停在目标值。
pub fn approach(value: f32, target: f32, step: f32) f32 {
    std.debug.assert(step >= 0);
    if (value < target) return @min(value + step, target);
    return @max(value - step, target);
}

/// 返回 value 在递增区间 [start, end] 内的进度，区间外限制在 0～1。
pub fn progress(start: f32, end: f32, value: f32) f32 {
    std.debug.assert(start < end);
    std.debug.assert(std.math.isFinite(start) and std.math.isFinite(end));
    std.debug.assert(std.math.isFinite(value));
    if (value <= start) return 0;
    if (value >= end) return 1;
    // 两端异号时，区间长度可能超出 f32 的范围。
    const length = @as(f64, end) - start;
    return @floatCast((@as(f64, value) - start) / length);
}

pub const epsilon = 1e-4;

/// 二维平面的轴向。
pub const Axis = enum { horizontal, vertical };

/// 轴对齐区域的四侧。
pub const Side = enum { left, right, top, bottom };

pub const Direction = enum {
    left,
    right,
    up,
    down,

    /// 零向量返回 null，斜向等分时优先横轴。
    pub fn fromVector(value: Vector2) ?Direction {
        if (value.equal(.zero)) return null;
        const horizontal = @abs(value.x) >= @abs(value.y);
        if (horizontal) return if (value.x < 0) .left else .right;
        return if (value.y < 0) .up else .down;
    }

    pub fn toVector(self: Direction) Vector2 {
        return switch (self) {
            .left => .xy(-1, 0),
            .right => .xy(1, 0),
            .up => .xy(0, -1),
            .down => .xy(0, 1),
        };
    }

    pub fn opposite(self: Direction) Direction {
        return switch (self) {
            .left => .right,
            .right => .left,
            .up => .down,
            .down => .up,
        };
    }
};

pub const Vector2 = extern struct {
    x: f32 = 0,
    y: f32 = 0,

    pub const zero = Vector2{ .x = 0, .y = 0 };
    pub const center = Vector2{ .x = 0.5, .y = 0.5 };
    pub const one = Vector2{ .x = 1, .y = 1 };
    pub const inf = Vector2.all(std.math.inf(f32));

    pub fn xy(x: f32, y: f32) Vector2 {
        return .{ .x = x, .y = y };
    }

    pub fn all(value: f32) Vector2 {
        return .{ .x = value, .y = value };
    }

    /// 按角度构造单位方向向量。
    pub fn fromDegrees(degrees: f32) Vector2 {
        return fromRadians(std.math.degreesToRadians(degrees));
    }

    /// 按弧度构造单位方向向量。
    pub fn fromRadians(radians: f32) Vector2 {
        return .xy(@cos(radians), @sin(radians));
    }

    pub fn add(self: Vector2, other: Vector2) Vector2 {
        return .{ .x = self.x + other.x, .y = self.y + other.y };
    }

    pub fn addX(self: Vector2, x: f32) Vector2 {
        return .{ .x = self.x + x, .y = self.y };
    }

    pub fn addY(self: Vector2, y: f32) Vector2 {
        return .{ .x = self.x, .y = self.y + y };
    }

    pub fn addXY(self: Vector2, x: f32, y: f32) Vector2 {
        return .{ .x = self.x + x, .y = self.y + y };
    }

    pub fn move(self: *Vector2, delta: Vector2) void {
        self.* = self.add(delta);
    }

    pub fn sub(self: Vector2, other: Vector2) Vector2 {
        return .{ .x = self.x - other.x, .y = self.y - other.y };
    }

    pub fn mul(self: Vector2, other: Vector2) Vector2 {
        return .{ .x = self.x * other.x, .y = self.y * other.y };
    }

    pub fn div(self: Vector2, other: Vector2) Vector2 {
        return .{ .x = self.x / other.x, .y = self.y / other.y };
    }

    pub fn scale(self: Vector2, scalar: f32) Vector2 {
        return .{ .x = self.x * scalar, .y = self.y * scalar };
    }

    pub fn neg(self: Vector2) Vector2 {
        return .{ .x = -self.x, .y = -self.y };
    }

    /// 返回长度，如果不是真正需要长度，考虑使用 length2，避免开方
    pub fn length(self: Vector2) f32 {
        return @sqrt(self.length2());
    }

    /// 返回长度的平方，比 length 性能更好，避免开方
    pub fn length2(self: Vector2) f32 {
        return self.dot(self);
    }

    pub fn dot(self: Vector2, other: Vector2) f32 {
        return self.x * other.x + self.y * other.y;
    }

    /// 二维叉积，正负表示从 self 到 other 的转向。
    pub fn cross(self: Vector2, other: Vector2) f32 {
        return self.x * other.y - self.y * other.x;
    }

    pub fn abs(self: Vector2) Vector2 {
        return .{ .x = @abs(self.x), .y = @abs(self.y) };
    }

    /// 返回单位方向，长度为零时返回零向量。
    pub fn normalize(self: Vector2) Vector2 {
        const len = self.length();
        if (len == 0) return .zero;
        return self.scale(1 / len);
    }

    pub fn sign(self: Vector2) Vector2 {
        return .{ .x = std.math.sign(self.x), .y = std.math.sign(self.y) };
    }

    pub fn ceil(self: Vector2) Vector2 {
        return .{ .x = @ceil(self.x), .y = @ceil(self.y) };
    }

    pub fn round(self: Vector2) Vector2 {
        return .{ .x = @round(self.x), .y = @round(self.y) };
    }

    pub fn floor(self: Vector2) Vector2 {
        return .{ .x = @floor(self.x), .y = @floor(self.y) };
    }

    pub fn clamp(self: Vector2, minV: Vector2, maxV: Vector2) Vector2 {
        return .{
            .x = std.math.clamp(self.x, minV.x, maxV.x),
            .y = std.math.clamp(self.y, minV.y, maxV.y),
        };
    }

    pub fn max(self: Vector2, other: Vector2) Vector2 {
        return .{
            .x = @max(self.x, other.x),
            .y = @max(self.y, other.y),
        };
    }

    pub fn axis(self: Vector2, value: Axis) f32 {
        return switch (value) {
            .horizontal => self.x,
            .vertical => self.y,
        };
    }

    pub fn maxAxis(self: Vector2) f32 {
        return @max(self.x, self.y);
    }

    pub fn min(self: Vector2, other: Vector2) Vector2 {
        return .{
            .x = @min(self.x, other.x),
            .y = @min(self.y, other.y),
        };
    }

    pub fn equal(self: Vector2, other: Vector2) bool {
        return self.x == other.x and self.y == other.y;
    }

    pub fn approxEqual(self: Vector2, other: Vector2) bool {
        return self.approxAbs(other, epsilon);
    }

    pub fn approxAbs(self: Vector2, other: Vector2, tolerance: f32) bool {
        return std.math.approxEqAbs(f32, self.x, other.x, tolerance) and
            std.math.approxEqAbs(f32, self.y, other.y, tolerance);
    }

    pub fn atan2(self: Vector2) f32 {
        return std.math.atan2(self.y, self.x);
    }

    pub fn mix(self: Vector2, other: Vector2, t: f32) Vector2 {
        return .{
            .x = std.math.lerp(self.x, other.x, t),
            .y = std.math.lerp(self.y, other.y, t),
        };
    }

    /// 二次贝塞尔：a 为起点，b 为控制点，c 为终点；t 为 0～1。
    pub fn bezier2(a: Vector2, b: Vector2, c: Vector2, t: f32) Vector2 {
        return a.mix(b, t).mix(b.mix(c, t), t);
    }

    /// 三次贝塞尔：a 为起点，b/c 为控制点，d 为终点；t 为 0～1。
    pub fn bezier3(a: Vector2, b: Vector2, c: Vector2, d: Vector2, t: f32) Vector2 {
        return a.mix(b, t).bezier2(b.mix(c, t), c.mix(d, t), t);
    }
};

pub const Vector4 = extern struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,
    w: f32 = 0,
    pub const zero = Vector4{ .x = 0, .y = 0, .z = 0, .w = 0 };
    pub const one = Vector4{ .x = 1, .y = 1, .z = 1, .w = 1 };

    pub fn init(x: f32, y: f32, z: f32, w: f32) Vector4 {
        return .{ .x = x, .y = y, .z = z, .w = w };
    }

    pub fn initSize(pos: Vector2, size: Vector2) Vector4 {
        return .{ .x = pos.x, .y = pos.y, .z = size.x, .w = size.y };
    }
};

/// 包含两个端点的线段，端点重合时视为一个点。
pub const Segment = struct {
    start: Vector2,
    end: Vector2,

    pub fn init(start: Vector2, end: Vector2) Segment {
        return .{ .start = start, .end = end };
    }

    pub fn length(self: Segment) f32 {
        return self.end.sub(self.start).length();
    }

    pub fn length2(self: Segment) f32 {
        return self.end.sub(self.start).length2();
    }

    pub fn toRect(self: Segment) Rect {
        return .fromMax(self.start.min(self.end), self.start.max(self.end));
    }

    pub fn closestPoint(self: Segment, point: Vector2) Vector2 {
        const dx = @as(f64, self.end.x) - self.start.x;
        const dy = @as(f64, self.end.y) - self.start.y;
        const x = @as(f64, point.x) - self.start.x;
        const y = @as(f64, point.y) - self.start.y;
        const dot = x * dx + y * dy;
        if (dot <= 0) return self.start;
        const size2 = dx * dx + dy * dy;
        if (dot >= size2) return self.end;
        const t = dot / size2;
        const px = self.start.x + t * dx;
        const py = self.start.y + t * dy;
        return .xy(@floatCast(px), @floatCast(py));
    }

    /// 端点接触和共线重叠都算相交。
    pub fn intersect(self: Segment, other: Segment) bool {
        const dx = @as(f64, other.end.x) - other.start.x;
        const dy = @as(f64, other.end.y) - other.start.y;
        return self.cast(other.start, dx, dy) != null;
    }

    /// 查询从 start 到 start + delta 的首次接触，法线与位移的点积非正。
    /// 起点已在线段上、共线或目标为点时，法线为零向量。
    pub fn rayCast(self: Segment, start: Vector2, delta: Vector2) ?Shape.Hit {
        return self.cast(start, delta.x, delta.y);
    }

    fn cast(self: Segment, origin: Vector2, dx: f64, dy: f64) ?Shape.Hit {
        const ax = @as(f64, self.start.x) - origin.x;
        const ay = @as(f64, self.start.y) - origin.y;
        const bx = @as(f64, self.end.x) - origin.x;
        const by = @as(f64, self.end.y) - origin.y;
        const ex = @as(f64, self.end.x) - self.start.x;
        const ey = @as(f64, self.end.y) - self.start.y;
        const det = dx * ey - dy * ex;
        const offset = ax * ey - ay * ex;
        const side = ax * dy - ay * dx;

        if (det == 0) {
            if (offset != 0 or side != 0) return null;
            // 共线时把两个端点投影到请求位移上，取重叠区间的起点。
            const size2 = dx * dx + dy * dy;
            if (size2 == 0) {
                if (ax * bx + ay * by > 0) return null;
                return .{ .fraction = 0, .normal = .zero };
            }
            const a = ax * dx + ay * dy;
            const b = bx * dx + by * dy;
            const first = @max(0, @min(a, b));
            if (first > @min(size2, @max(a, b))) return null;
            return .{ .fraction = @floatCast(first / size2), .normal = .zero };
        }

        const t = offset / det;
        const u = side / det;
        if (t < 0 or t > 1 or u < 0 or u > 1) return null;
        if (t == 0) return .{ .fraction = 0, .normal = .zero };
        const len = @sqrt(ex * ex + ey * ey);
        const scale = if (det > 0) -1 / len else 1 / len;
        return .{
            .fraction = @floatCast(t),
            .normal = .xy(@floatCast(ey * scale), @floatCast(-ex * scale)),
        };
    }
};

pub const Rect = extern struct {
    min: Vector2 = .zero,
    size: Vector2 = .one,

    pub const zero = Rect{ .min = .zero, .size = .zero };

    pub fn init(position: Vector2, sizeV: Vector2) Rect {
        return Rect{ .min = position, .size = sizeV };
    }

    pub fn fromMax(minV: Vector2, maxV: Vector2) Rect {
        return Rect{ .min = minV, .size = maxV.sub(minV) };
    }

    pub fn round(self: Rect) Rect {
        return .init(self.min.round(), self.size.round());
    }

    pub fn max(self: Rect) Vector2 {
        return self.min.add(self.size);
    }

    pub fn move(self: *Rect, delta: Vector2) void {
        self.* = self.offset(delta);
    }

    pub fn offset(self: Rect, delta: Vector2) Rect {
        return .{ .min = self.min.add(delta), .size = self.size };
    }

    pub fn center(self: Rect) Vector2 {
        return self.min.add(self.size.scale(0.5));
    }

    /// 按对齐比例放置指定尺寸的矩形，.zero 为左上，.center 为居中，.one 为右下。
    pub fn place(self: Rect, size: Vector2, alignment: Vector2) Rect {
        const delta = self.size.sub(size).mul(alignment);
        return .init(self.min.add(delta), size);
    }

    /// 将正宽高的 size 等比缩放到能放入当前矩形的最大尺寸，按 place 的规则对齐。
    pub fn fit(self: Rect, size: Vector2, alignment: Vector2) Rect {
        std.debug.assert(size.x > 0 and size.y > 0);
        const scale = self.size.div(size);
        return self.place(size.scale(@min(scale.x, scale.y)), alignment);
    }

    /// 保持尺寸，以最小位移移入 bounds。放不下的轴对齐 bounds 的起点。
    pub fn clamp(self: Rect, bounds: Rect) Rect {
        const limit = bounds.max().sub(self.size).max(bounds.min);
        return .init(self.min.clamp(bounds.min, limit), self.size);
    }

    pub fn centerScale(self: Rect, scale: f32) Rect {
        return self.place(self.size.scale(scale), .center);
    }

    // 将矩形四周向内收缩 padding 像素
    pub fn pad(self: Rect, padding: Vector2) Rect {
        return .{
            .min = self.min.add(padding),
            .size = self.size.sub(padding.scale(2)),
        };
    }

    /// 从指定侧取一部分，不修改原矩形，也不取整。
    /// percent 限制到 [0, 1]。
    /// 0 返回该侧的零面积矩形，1 返回完整矩形。
    pub fn part(self: Rect, from: Side, percent: f32) Rect {
        std.debug.assert(!std.math.isNan(percent));
        const p = std.math.clamp(percent, 0, 1);
        const w = self.size.x * p;
        const h = self.size.y * p;
        const pos = self.min.add(self.size.sub(.xy(w, h)));
        return switch (from) {
            .left => .init(self.min, .xy(w, self.size.y)),
            .right => .init(.xy(pos.x, self.min.y), .xy(w, self.size.y)),
            .top => .init(self.min, .xy(self.size.x, h)),
            .bottom => .init(.xy(self.min.x, pos.y), .xy(self.size.x, h)),
        };
    }

    /// 从指定侧切出子矩形，原矩形收缩为剩余区域。
    /// 左右按宽度切分，上下按高度切分，尺寸不能为负，超出时取全部。
    pub fn cut(self: *Rect, side: Side, size: f32) Rect {
        std.debug.assert(size >= 0);
        var result = self.*;
        switch (side) {
            .left, .right => {
                result.size.x = @min(size, self.size.x);
                self.size.x -= result.size.x;
            },
            .top, .bottom => {
                result.size.y = @min(size, self.size.y);
                self.size.y -= result.size.y;
            },
        }
        switch (side) {
            .left => self.min.x += result.size.x,
            .right => result.min.x += self.size.x,
            .top => self.min.y += result.size.y,
            .bottom => result.min.y += self.size.y,
        }
        return result;
    }

    pub fn contains(self: Rect, point: Vector2) bool {
        const end = self.max();
        return point.x >= self.min.x and point.x <= end.x and
            point.y >= self.min.y and point.y <= end.y;
    }

    pub fn containsRect(self: Rect, other: Rect) bool {
        const end = self.max();
        const otherEnd = other.max();
        return otherEnd.x <= end.x and otherEnd.y <= end.y and
            other.min.x >= self.min.x and other.min.y >= self.min.y;
    }

    pub const Difference = struct {
        outer: Rect,
        excluded: Rect,

        pub fn contains(self: Difference, point: Vector2) bool {
            return self.outer.contains(point) and !self.excluded.contains(point);
        }
    };

    /// 返回当前矩形扣除另一个矩形后的区域，被扣除矩形的边界也排除在外。
    pub fn exclude(self: Rect, rect: Rect) Difference {
        return .{ .outer = self, .excluded = rect };
    }

    pub fn closestPoint(self: Rect, point: Vector2) Vector2 {
        return point.clamp(self.min, self.max());
    }

    /// 返回重叠矩形，不相交或仅边缘接触时返回 null。
    pub fn overlap(self: Rect, other: Rect) ?Rect {
        const overlapMin = self.min.max(other.min);
        const overlapMax = self.max().min(other.max());
        if (overlapMin.x >= overlapMax.x or overlapMin.y >= overlapMax.y) return null;
        return Rect.fromMax(overlapMin, overlapMax);
    }

    /// 边界接触也算相交。
    pub fn intersect(self: Rect, other: anytype) bool {
        const T = @TypeOf(other);
        if (T == Rect) return self.intersectRect(other);
        if (T == Circle) return other.contains(self.closestPoint(other.center));
        if (T == RoundRect) return other.intersect(self);
        if (T == Shape) return switch (other) {
            inline else => |shape| self.intersect(shape),
        };
        @compileError("unsupported Rect.intersect type");
    }

    fn intersectRect(self: Rect, other: Rect) bool {
        const maxS, const maxO = .{ self.max(), other.max() };
        return self.min.x <= maxO.x and maxS.x >= other.min.x and
            self.min.y <= maxO.y and maxS.y >= other.min.y;
    }

    /// 返回把 self 推出 other 的最短位移；不重叠或相切时返回 null。
    pub fn separate(self: Rect, other: anytype) ?Vector2 {
        const T = @TypeOf(other);
        if (T == Rect) return self.separateRect(other);
        if (T == RoundRect and other.radius == 0) return self.separateRect(other.rect);
        if (T == Circle or T == RoundRect) {
            return if (other.separate(self)) |push| push.neg() else null;
        }
        if (T == Shape) return switch (other) {
            inline else => |shape| self.separate(shape),
        };
        @compileError("unsupported Rect.separate type");
    }

    fn separateRect(self: Rect, other: Rect) ?Vector2 {
        const left = self.max().x - other.min.x;
        const right = other.max().x - self.min.x;
        const up = self.max().y - other.min.y;
        const down = other.max().y - self.min.y;
        if (left <= 0 or right <= 0 or up <= 0 or down <= 0) return null;

        const minX = @min(left, right);
        const minY = @min(up, down);
        if (minX <= minY) return .xy(if (left <= right) -left else right, 0);
        return .xy(0, if (up <= down) -up else down);
    }

    /// 查询从 start 到 start + delta 的首次接触。
    /// 起点在形状内或边界上时，fraction 为 0，法线为零向量。
    pub fn rayCast(self: Rect, start: Vector2, delta: Vector2) ?Shape.Hit {
        return castRect(start, delta, self.min, self.max(), true);
    }

    /// self 沿 delta 平移，other 固定。
    /// 允许沿边滑动和相切。重叠时允许朝最近的边界退开。
    pub fn sweep(self: Rect, other: anytype, delta: Vector2) ?Shape.Hit {
        const T = @TypeOf(other);
        if (T == Rect) {
            // 目标向左上扩张后，只需扫移动矩形的左上角。
            const min = other.min.sub(self.size);
            const end = other.max();
            var hit = castRect(self.min, delta, min, end, false) orelse return null;
            hit.rectPair = true;
            return hit;
        }
        if (T == Circle or T == RoundRect) return reverseSweep(self, other, delta);
        if (T == Shape) return switch (other) {
            inline else => |shape| self.sweep(shape, delta),
        };
        @compileError("unsupported Rect.sweep type");
    }

    /// 沿指定方向搜索，先比较侧向间距，间距相等时再比较圆锥距离。
    pub fn search(self: Rect, direction: Direction) Search {
        std.debug.assert(self.size.x > 0 and self.size.y > 0);
        return .{ .origin = self, .direction = direction };
    }

    pub const Search = struct {
        origin: Rect,
        direction: Direction,
        bestLateral: f32 = std.math.inf(f32),
        bestScore: f32 = std.math.inf(f32),

        /// 候选只在优于此前所有候选时返回 true，同分保留先提交者。
        /// 按候选形状的包围矩形计算间距和距离，按中心点判定方向。
        pub fn consider(self: *Search, other: anytype) bool {
            const rect = Shape.from(other).toRect();
            std.debug.assert(rect.size.x > 0 and rect.size.y > 0);
            const delta = rect.center().sub(self.origin.center());
            const forward = switch (self.direction) {
                .left => -delta.x,
                .right => delta.x,
                .up => -delta.y,
                .down => delta.y,
            };
            if (forward <= 0) return false;

            // 侧向投影重叠或相接时，间距为 0。
            const positive = rect.min.sub(self.origin.max());
            const negative = self.origin.min.sub(rect.max());
            const lateral = switch (self.direction) {
                .left, .right => @max(0, positive.y, negative.y),
                .up, .down => @max(0, positive.x, negative.x),
            };
            if (lateral > self.bestLateral) return false;

            const score = delta.length2() / forward;
            if (lateral == self.bestLateral and score >= self.bestScore) return false;

            self.bestLateral = lateral;
            self.bestScore = score;
            return true;
        }
    };
};

pub const Circle = struct {
    center: Vector2 = .zero,
    radius: f32 = 0,

    pub fn init(center: Vector2, radius: f32) Circle {
        return .{ .center = center, .radius = radius };
    }

    pub fn move(self: *Circle, delta: Vector2) void {
        self.* = self.offset(delta);
    }

    pub fn offset(self: Circle, delta: Vector2) Circle {
        return .init(self.center.add(delta), self.radius);
    }

    pub fn toRect(self: Circle) Rect {
        const size = Vector2.all(self.radius * 2);
        return .init(self.center.sub(.all(self.radius)), size);
    }

    pub fn contains(self: Circle, point: Vector2) bool {
        return point.sub(self.center).length2() <= self.radius * self.radius;
    }

    /// 边界接触也算相交。
    pub fn intersect(self: Circle, other: anytype) bool {
        const T = @TypeOf(other);
        if (T == Rect or T == RoundRect) return other.intersect(self);
        if (T == Circle) {
            const radius = self.radius + other.radius;
            return self.center.sub(other.center).length2() <= radius * radius;
        }
        if (T == Shape) return switch (other) {
            inline else => |shape| self.intersect(shape),
        };
        @compileError("unsupported Circle.intersect type");
    }

    /// 返回把 self 推出 other 的最短位移；不重叠或相切时返回 null。
    pub fn separate(self: Circle, other: anytype) ?Vector2 {
        const T = @TypeOf(other);
        if (T == Rect) return self.separateRect(other);
        if (T == Circle) return self.separateCircle(other);
        if (T == RoundRect) {
            return if (other.separate(self)) |push| push.neg() else null;
        }
        if (T == Shape) return switch (other) {
            inline else => |shape| self.separate(shape),
        };
        @compileError("unsupported Circle.separate type");
    }

    fn separateCircle(self: Circle, other: Circle) ?Vector2 {
        const gap = self.center.sub(other.center);
        const sum = self.radius + other.radius;
        const dist2 = gap.length2();
        if (dist2 >= sum * sum) return null;
        if (dist2 == 0) return .xy(sum, 0);

        const dist = @sqrt(dist2);
        return gap.scale((sum - dist) / dist);
    }

    fn separateRect(self: Circle, other: Rect) ?Vector2 {
        const radius = self.radius;
        const closest = other.closestPoint(self.center);
        const gap = self.center.sub(closest);
        const dist2 = gap.length2();
        if (dist2 > 0) {
            if (dist2 >= radius * radius) return null;
            const dist = @sqrt(dist2);
            return gap.scale((radius - dist) / dist);
        }

        // 圆心落在矩形内部或边上，沿最近的边加上半径推出。
        const left = self.center.x - other.min.x;
        const right = other.max().x - self.center.x;
        const up = self.center.y - other.min.y;
        const down = other.max().y - self.center.y;
        const minX = @min(left, right);
        const minY = @min(up, down);
        if (minX <= minY) {
            return .xy(if (left <= right) -(left + radius) else right + radius, 0);
        }
        return .xy(0, if (up <= down) -(up + radius) else down + radius);
    }

    /// 查询从 start 到 start + delta 的首次接触。
    /// 起点在形状内或边界上时，fraction 为 0，法线为零向量。
    pub fn rayCast(self: Circle, start: Vector2, delta: Vector2) ?Shape.Hit {
        return castCircle(start, delta, self, true);
    }

    /// self 沿 delta 平移，other 固定。
    /// 允许沿边滑动和相切。重叠时允许朝最近的边界退开。
    pub fn sweep(self: Circle, other: anytype, delta: Vector2) ?Shape.Hit {
        const T = @TypeOf(other);
        if (T == Rect) return castRoundRect(self, delta, other, false);
        if (T == Circle) {
            const target = Circle.init(other.center, self.radius + other.radius);
            return castCircle(self.center, delta, target, false);
        }
        if (T == RoundRect) return reverseSweep(self, other, delta);
        if (T == Shape) return switch (other) {
            inline else => |shape| self.sweep(shape, delta),
        };
        @compileError("unsupported Circle.sweep type");
    }
};

/// 仅用于绘制，两条直角边与外接矩形的边重合。
pub const RightTriangle = struct {
    /// 直角所在的角。低两位分别表示位于右侧和下侧。
    pub const Corner = enum(u2) {
        topLeft = 0,
        topRight = 1,
        bottomLeft = 2,
        bottomRight = 3,
    };

    rect: Rect,
    corner: Corner,

    pub fn init(rect: Rect, corner: Corner) RightTriangle {
        return .{ .rect = rect, .corner = corner };
    }
};

/// 仅用于绘制。角度用弧度，从正 X 轴起算，正扫角朝正 Y 轴方向。
/// 扫角为零时不绘制，绝对值达到一圈时绘制完整圆盘或圆环。
pub const Sector = struct {
    center: Vector2,
    radius: f32, // 外半径
    innerRadius: f32 = 0,
    start: f32 = 0,
    sweep: f32,
};

/// 仅用于绘制的圆头圆弧。角度约定与 Sector 相同。
pub const Arc = struct {
    center: Vector2,
    radius: f32, // 中心线半径
    width: f32, // 含内描边的总宽。零宽不绘制，非零时须满足 0 < width < 2 * radius。
    start: f32 = 0,
    sweep: f32,
};

pub const RoundRect = struct {
    rect: Rect = .{}, // 外接矩形，尺寸有限且非负。
    radius: f32 = 0, // 有限且位于 [0, 短边的一半]。

    pub fn init(rect: Rect, radius: f32) RoundRect {
        const limit = @min(rect.size.x, rect.size.y) * 0.5;
        std.debug.assert(radius >= 0 and radius <= limit);
        return .{ .rect = rect, .radius = radius };
    }

    /// 以短边一半为圆角半径，构造轴对齐胶囊。
    pub fn capsule(rect: Rect) RoundRect {
        return .init(rect, @min(rect.size.x, rect.size.y) * 0.5);
    }

    pub fn move(self: *RoundRect, delta: Vector2) void {
        self.* = self.offset(delta);
    }

    pub fn offset(self: RoundRect, delta: Vector2) RoundRect {
        return .{ .rect = self.rect.offset(delta), .radius = self.radius };
    }

    pub fn toRect(self: RoundRect) Rect {
        return self.rect;
    }

    pub fn contains(self: RoundRect, point: Vector2) bool {
        const inner, const radius = self.core();
        if (radius == 0) return self.rect.contains(point);
        return Circle.init(point, radius).intersect(inner);
    }

    /// 边界接触也算相交。
    pub fn intersect(self: RoundRect, other: anytype) bool {
        if (self.radius == 0) return self.rect.intersect(other);
        const circle, const target = self.circleAndRect(other);
        return circle.intersect(target);
    }

    pub fn separate(self: RoundRect, other: anytype) ?Vector2 {
        if (self.radius == 0) return self.rect.separate(other);
        const circle, const target = self.circleAndRect(other);
        return circle.separate(target);
    }

    /// 查询从 start 到 start + delta 的首次接触。
    /// 起点在形状内或边界上时，fraction 为 0，法线为零向量。
    pub fn rayCast(self: RoundRect, start: Vector2, delta: Vector2) ?Shape.Hit {
        const inner, const radius = self.core();
        return castRoundRect(.init(start, radius), delta, inner, true);
    }

    pub fn sweep(self: RoundRect, other: anytype, delta: Vector2) ?Shape.Hit {
        if (self.radius == 0) return self.rect.sweep(other, delta);
        const circle, const target = self.circleAndRect(other);
        return circle.sweep(target, delta);
    }

    // 内核矩形按圆角半径向外扩张后即还原为圆角矩形。
    fn core(self: RoundRect) struct { Rect, f32 } {
        const rect, const radius = .{ self.rect, self.radius };
        const limit = @min(rect.size.x, rect.size.y) * 0.5;
        std.debug.assert(radius >= 0 and radius <= limit);
        return .{ rect.pad(.all(radius)), radius };
    }

    // 将移动方的内核尺寸扩到目标上，圆角半径加到移动的圆上。
    fn circleAndRect(self: RoundRect, other: anytype) struct { Circle, Rect } {
        const inner, const radius = self.core();
        const target, const padding = switch (@TypeOf(other)) {
            Rect => .{ other, @as(f32, 0) },
            Circle => .{ Rect.init(other.center, .zero), other.radius },
            RoundRect => other.core(),
            Shape => return switch (other) {
                inline else => |shape| self.circleAndRect(shape),
            },
            else => @compileError("unsupported RoundRect collision type"),
        };
        const min = target.min.sub(inner.size.scale(0.5));
        const circle = Circle.init(self.rect.center(), radius + padding);
        return .{ circle, .init(min, target.size.add(inner.size)) };
    }
};

pub const Shape = union(enum) {
    rect: Rect,
    circle: Circle,
    roundRect: RoundRect,

    pub const Hit = struct {
        /// 首次接触占请求位移的比例，范围为 [0, 1]。
        fraction: f32,
        /// 接触面的单位法线，rayCast 起点已命中或无法确定法线时为零向量。
        normal: Vector2,
        /// 仅轴对齐矩形之间的 sweep 可按轴约束位移，rayCast 始终为 false。
        rectPair: bool = false,
    };

    /// 将 Rect、Circle、RoundRect 或 Shape 转为统一形状。
    pub fn from(value: anytype) Shape {
        return switch (@TypeOf(value)) {
            Shape => value,
            Rect => .{ .rect = value },
            Circle => .{ .circle = value },
            RoundRect => .{ .roundRect = value },
            else => @compileError("unsupported Shape type"),
        };
    }

    // 返回形状的中心位置。
    pub fn center(self: Shape) Vector2 {
        return switch (self) {
            .rect => |rect| rect.center(),
            .circle => |circle| circle.center,
            .roundRect => |round| round.rect.center(),
        };
    }

    pub fn move(self: *Shape, delta: Vector2) void {
        self.* = self.offset(delta);
    }

    pub fn offset(self: Shape, delta: Vector2) Shape {
        return switch (self) {
            inline else => |s, tag| @unionInit(Shape, //
                @tagName(tag), s.offset(delta)),
        };
    }

    /// 正数内缩，负数外扩。保持中心不变，尺寸和半径最小为零。
    pub fn pad(self: Shape, padding: f32) Shape {
        if (padding == 0) return self;
        switch (self) {
            .circle => |circle| {
                const radius = @max(0, circle.radius - padding);
                return .{ .circle = .init(circle.center, radius) };
            },
            .rect => |rect| return .{ .rect = padRect(rect, padding) },
            .roundRect => |round| {
                const rect = padRect(round.rect, padding);
                const limit = @min(rect.size.x, rect.size.y) * 0.5;
                const radius = std.math.clamp(round.radius - padding, 0, limit);
                const corner = if (round.radius == 0) 0 else radius;
                return .{ .roundRect = .init(rect, corner) };
            },
        }
    }

    fn padRect(rect: Rect, padding: f32) Rect {
        const half = rect.size.scale(0.5);
        return rect.pad(half.min(.all(padding)));
    }

    pub fn toRect(self: Shape) Rect {
        return switch (self) {
            .rect => |rect| rect,
            inline else => |shape| shape.toRect(),
        };
    }

    /// 形状本身是轴对齐矩形时返回该矩形。
    pub fn asRect(self: Shape) ?Rect {
        return switch (self) {
            .rect => |rect| rect,
            .roundRect => |round| if (round.radius == 0) round.rect else null,
            .circle => null,
        };
    }

    pub fn contains(self: Shape, point: Vector2) bool {
        return switch (self) {
            inline else => |shape| shape.contains(point),
        };
    }

    /// 边界接触也算相交。
    pub fn intersect(self: Shape, other: anytype) bool {
        return switch (self) {
            inline else => |shape| shape.intersect(other),
        };
    }

    /// 返回把 self 推出 other 的最短位移；不重叠或相切时返回 null。
    pub fn separate(self: Shape, other: anytype) ?Vector2 {
        return switch (self) {
            inline else => |shape| shape.separate(other),
        };
    }

    /// 查询从 start 到 start + delta 的首次接触。
    /// 起点在形状内或边界上时，fraction 为 0，法线为零向量。
    pub fn rayCast(self: Shape, start: Vector2, delta: Vector2) ?Shape.Hit {
        return switch (self) {
            inline else => |shape| shape.rayCast(start, delta),
        };
    }

    /// self 沿 delta 平移，other 固定。
    /// 允许沿边滑动和相切。重叠时允许朝最近的边界退开。
    pub fn sweep(self: Shape, other: anytype, delta: Vector2) ?Hit {
        return switch (self) {
            inline else => |shape| shape.sweep(other, delta),
        };
    }
};

// 交换移动方和目标后，位移和返回的法线都反向。
fn reverseSweep(body: anytype, target: anytype, delta: Vector2) ?Shape.Hit {
    var hit = target.sweep(body, delta.neg()) orelse return null;
    hit.normal = hit.normal.neg();
    return hit;
}

// 求线段在矩形两轴区间内的共同时间范围。
fn castRect(
    start: Vector2,
    offset: Vector2,
    min: Vector2,
    max: Vector2,
    comptime touch: bool,
) ?Shape.Hit {
    const within = start.x >= min.x and start.x <= max.x and
        start.y >= min.y and start.y <= max.y;
    if (touch and within) return .{ .fraction = 0, .normal = .zero };

    const inside = start.x > min.x and start.x < max.x and
        start.y > min.y and start.y < max.y;
    if (inside) return overlapHit(exitNormal(start, offset, min, max), offset);

    // 点必须同时落在两轴的范围内，所以取两个区间的交集。
    var enter, var exit = .{ -std.math.inf(f64), std.math.inf(f64) };
    var normal = Vector2.zero;
    inline for (.{ "x", "y" }) |axis| check_axis: {
        const origin: f64 = @field(start, axis);
        const delta: f64 = @field(offset, axis);
        const low: f64 = @field(min, axis);
        const high: f64 = @field(max, axis);
        // 这一轴没有位移，只需确认起点在范围内。
        if (delta == 0) {
            if (origin < low or origin > high) return null;
            if (!touch and (origin == low or origin == high)) return null;
            break :check_axis;
        }

        const a = (low - origin) / delta;
        const b = (high - origin) / delta;
        const near = @min(a, b);
        const sign: f32 = if (delta > 0) -1 else 1;
        // 较晚进入的一轴决定接触面，同时进入角点时合成对角法线。
        if (near > enter) {
            enter = near;
            normal = .zero;
            @field(normal, axis) = sign;
        } else if (near == enter) @field(normal, axis) = sign;

        exit = @min(exit, @max(a, b));
    }
    if (enter < 0 or enter > 1 or enter > exit) return null;
    if (!touch and enter == exit) return null;
    if (normal.x != 0 and normal.y != 0) normal = normal.scale(std.math.sqrt1_2);
    return .{ .fraction = @floatCast(enter), .normal = normal };
}

fn castCircle(start: Vector2, offset: Vector2, circle: Circle, touch: bool) ?Shape.Hit {
    const x = @as(f64, start.x) - circle.center.x;
    const y = @as(f64, start.y) - circle.center.y;
    const dx: f64, const dy: f64 = .{ offset.x, offset.y };
    const radius: f64 = circle.radius;
    const distance2 = x * x + y * y;
    const outside = distance2 - radius * radius;
    if (touch and outside <= 0) return .{ .fraction = 0, .normal = .zero };

    const along = x * dx + y * dy;
    if (outside < 0) {
        if (along >= 0) return null;
        const distance = @sqrt(distance2);
        return .{
            .fraction = 0,
            .normal = .xy(@floatCast(x / distance), @floatCast(y / distance)),
        };
    }
    if (along >= 0) return null;

    const length2 = dx * dx + dy * dy;
    const cross = x * dy - y * dx;
    const disc = radius * radius * length2 - cross * cross;
    if (disc < 0 or (!touch and disc == 0)) return null;

    // 用等价的根式，避免起点贴近圆时两项相减丢失精度。
    const fraction = outside / (-along + @sqrt(disc));
    if (fraction > 1) return null;
    const normal: Vector2 = if (radius == 0) .zero else .xy(
        @floatCast((x + dx * fraction) / radius),
        @floatCast((y + dy * fraction) / radius),
    );
    return .{ .fraction = @floatCast(fraction), .normal = normal };
}

fn castRoundRect(
    circle: Circle,
    offset: Vector2,
    rect: Rect,
    comptime touch: bool,
) ?Shape.Hit {
    const start = circle.center;
    const min, const max = .{ rect.min, rect.max() };
    const radius = circle.radius;
    if (radius == 0) return castRect(start, offset, min, max, touch);

    const gap = start.sub(rect.closestPoint(start));
    const distance2 = gap.length2();
    const radius2 = radius * radius;
    if (touch and distance2 <= radius2) return .{ .fraction = 0, .normal = .zero };
    if (distance2 < radius2) {
        const pad = Vector2.all(radius);
        const normal = if (distance2 > 0)
            gap.scale(1 / @sqrt(distance2))
        else
            exitNormal(start, offset, min.sub(pad), max.add(pad));
        return overlapHit(normal, offset);
    }

    // 扩出的圆角矩形是两条矩形带与四个角圆的并集。
    var first = castRect(start, offset, min.addX(-radius), max.addX(radius), touch);
    if (castRect(start, offset, min.addY(-radius), max.addY(radius), touch)) |hit| {
        if (first == null or hit.fraction < first.?.fraction) first = hit;
    }

    const corners = [_]Vector2{ min, .xy(min.x, max.y), .xy(max.x, min.y), max };
    for (corners) |corner| {
        const cap = Circle.init(corner, radius);
        const hit = castCircle(start, offset, cap, touch) orelse continue;
        if (first == null or hit.fraction < first.?.fraction) first = hit;
    }
    const hit = first orelse return null;
    // 按原矩形计算接触法线，矩形带的角点属于圆弧与直边的连接处。
    const point = start.add(offset.scale(hit.fraction));
    const normal = point.sub(rect.closestPoint(point)).normalize();
    return .{ .fraction = hit.fraction, .normal = normal };
}

fn exitNormal(start: Vector2, offset: Vector2, min: Vector2, max: Vector2) Vector2 {
    const low, const high = .{ start.sub(min), max.sub(start) };
    const nearest = @min(low.x, low.y, high.x, high.y);
    // 等距时取和位移最接近的外法线。
    var normal = Vector2.zero;
    var best = -std.math.inf(f32);
    for ([_]f32{ low.x, low.y, high.x, high.y }, [_]Vector2{
        .xy(-1, 0), .xy(0, -1), .xy(1, 0), .xy(0, 1),
    }) |distance, side| {
        const along = offset.dot(side);
        if (distance == nearest and along > best) {
            best = along;
            normal = side;
        }
    }
    return normal;
}

fn overlapHit(normal: Vector2, offset: Vector2) ?Shape.Hit {
    if (offset.dot(normal) >= 0) return null;
    return .{ .fraction = 0, .normal = normal };
}
