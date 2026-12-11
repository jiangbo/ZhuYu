const std = @import("std");

const core = @import("internal/core.zig");
const math = @import("internal/math.zig");

const Vector2 = math.Vector2;

pub const ScaleMode = enum {
    none, // 使用原始尺寸。
    stretch, // 拉伸至目标尺寸。
    fit, // 保持宽高比，完整显示画面。
    fill, // 保持宽高比，填满目标区域。
    integer, // 目标足够大时使用整数倍率，否则等比缩小。
};

/// 初始化默认视口与主相机。
pub fn init(size_: Vector2) void {
    std.debug.assert(size_.x > 0 and size_.y > 0);
    logicSize, bound, main, localCamera = .{ size_, size_, .window, null };
    drawing = false;
    pixel.scaleMode, pixel.alignment = .{ .fit, .center };
    pixel.rect = .init(.zero, size_);
    pixel.ratio = .one;
}

pub const Camera = struct {
    position: Vector2 = .zero,
    scale: Vector2 = .one,
    snap: bool = false, // 投影平移是否对齐到实际像素。

    pub const window: Camera = .{};

    pub fn isWindow(self: Camera) bool {
        return self.position.equal(.zero) and self.scale.equal(.one);
    }

    // 重置位置和缩放，保留 snap 设置。
    pub fn reset(self: *Camera) void {
        self.position, self.scale = .{ .zero, .one };
    }

    pub fn windowAt(origin: Vector2) Camera {
        return .{ .position = origin.neg() };
    }

    pub fn windowScale(origin: Vector2, scale: Vector2) Camera {
        return .{ .position = origin.div(scale).neg(), .scale = scale };
    }

    pub fn toWindow(self: Camera, point: Vector2) Vector2 {
        return point.sub(self.position).mul(self.scale);
    }

    pub fn toWorld(self: Camera, point: Vector2) Vector2 {
        return point.div(self.scale).add(self.position);
    }

    /// 根据视口的逻辑尺寸，返回此相机在世界坐标中的可见矩形。
    pub fn worldRect(self: Camera, viewSize: Vector2) math.Rect {
        const extent = viewSize.div(self.scale);
        return .init(self.position.add(extent.min(.zero)), extent.abs());
    }
};

pub var main: Camera = .window;
pub var drawing: bool = false; // batch.beginDraw 到 endDraw 之间为 true。
pub var bound: Vector2 = undefined; // 主相机跟随时使用的世界尺寸。
var localCamera: ?Camera = null;
var logicSize: Vector2 = undefined;

/// 返回当前局部相机，未设置时返回 null。
pub fn local() ?Camera {
    return localCamera;
}

fn isBaseCamera(cam: ?Camera) bool {
    const value = cam orelse return true;
    return value.isWindow();
}

/// 替换局部绘制相机，不切批；null 表示关闭，返回旧值供恢复。
/// 前后至少一个为 null 或窗口相机，禁止两个非基准相机直接切换。
pub fn swapLocal(next: ?Camera) ?Camera {
    const previous = localCamera;
    std.debug.assert(isBaseCamera(previous) or isBaseCamera(next));
    localCamera = next;
    return previous;
}

/// 转换到当前局部相机坐标系；未设置时原样返回。
pub fn toLocal(point: Vector2) Vector2 {
    return if (localCamera) |cam| cam.toWorld(point) else point;
}

/// 返回默认游戏画面的逻辑尺寸。
pub fn size() Vector2 {
    return logicSize;
}

/// 返回默认游戏画面的逻辑矩形。
pub fn windowRect() math.Rect {
    return .init(.zero, logicSize);
}

/// 按对齐比例返回指定尺寸在默认逻辑画面中的左上角坐标。
pub fn place(rectSize: Vector2, alignment: Vector2) Vector2 {
    return logicSize.sub(rectSize).mul(alignment);
}

/// 返回主相机在世界坐标中的可见矩形。
pub fn worldRect() math.Rect {
    return main.worldRect(logicSize);
}

pub fn clampBound() void {
    const space = bound.sub(logicSize.div(main.scale));
    const min = space.min(.zero).scale(0.5);
    const max = space.max(.zero).add(min);
    main.position = main.position.clamp(min, max);
}

pub fn directFollow(pos: Vector2) void {
    main.position = pos.sub(logicSize.div(main.scale).scale(0.5));
    clampBound();
}

// 目标使用世界坐标，死区大小使用画面逻辑单位，越界后立即跟随。
pub fn deadFollow(pos: Vector2, deadSize: Vector2) void {
    // 死区居中，画面上的宽高不受相机缩放影响。
    const min = place(deadSize, .center);
    const max = min.add(deadSize);
    const point = main.toWindow(pos);

    // 将超出死区的距离换回世界单位，只移动越界的部分。
    const moved = point.sub(point.clamp(min, max)).div(main.scale);
    main.position = main.position.add(moved);
    clampBound();
}

// speed * delta 为本次跟随比例，delta 使用秒；保留最小移动和临近吸附。
pub fn smoothFollow(pos: Vector2, speed: f32, delta: f32) void {
    const target = pos.sub(logicSize.div(main.scale).scale(0.5));
    const distance = target.sub(main.position);
    const smooth = std.math.clamp(speed * delta, 0, 1);

    if (@abs(distance.x) < 1) main.position.x = target.x else {
        var moved = distance.x * smooth;
        if (@abs(moved) < 1) moved = @floatFromInt(std.math.sign(moved));
        main.position.x += moved;
    }

    if (@abs(distance.y) < 1) main.position.y = target.y else {
        var moved = distance.y * smooth;
        if (@abs(moved) < 1) moved = @floatFromInt(std.math.sign(moved));
        main.position.y += moved;
    }
    clampBound();
}

/// 默认游戏画面在窗口中的像素映射。
pub const pixel = struct {
    var rect: math.Rect = undefined;
    var ratio: Vector2 = undefined;
    var scaleMode: ScaleMode = undefined;
    var alignment: Vector2 = undefined;

    /// 根据窗口像素尺寸重算默认视口，省略的设置沿用当前值。
    pub fn resize(target: Vector2, mode: ?ScaleMode, align_: ?Vector2) void {
        if (mode) |value| scaleMode = value;
        if (align_) |value| alignment = value;
        const stretch = target.div(logicSize);
        const fit = @min(stretch.x, stretch.y);
        const extent = switch (scaleMode) {
            .none => logicSize,
            .stretch => target,
            .fit => logicSize.scale(fit),
            .fill => logicSize.scale(stretch.maxAxis()),
            .integer => logicSize.scale(if (fit < 1) fit else @trunc(fit)),
        };
        const pixels = extent.round().max(.one);
        const origin = target.sub(pixels).mul(alignment).round();
        rect = .init(origin, pixels);
        ratio = pixels.div(logicSize);
    }

    /// 返回默认游戏画面在窗口中的像素矩形。
    pub fn viewRect() math.Rect {
        return rect;
    }

    /// 逻辑单位到窗口像素的倍率。
    pub fn scale() Vector2 {
        return ratio;
    }

    /// 两轴像素倍率中的较大值。
    pub fn maxScale() f32 {
        return ratio.maxAxis();
    }

    /// 将窗口像素坐标换算为画面的逻辑坐标。
    pub fn toLogic(point: Vector2) Vector2 {
        return point.sub(rect.min).div(ratio);
    }
};

/// 独立的震屏状态。先触发和更新，再用 apply 取得绘制相机。
pub const Shake = struct {
    maxOffset: Vector2 = .all(6), // 各轴最大偏移，单位为画面逻辑像素。
    decay: f32 = 2, // 每秒减少的强度。
    frequency: f32 = 25, // 每秒经过的噪声采样点数。
    seed: u32 = 0,

    strength: f32 = 0,
    phase: f64 = 0,

    /// 累加强度，上限为 1。
    pub fn add(self: *Shake, amount: f32) void {
        std.debug.assert(std.math.isFinite(amount) and amount >= 0);
        self.strength = @min(self.strength + amount, 1);
    }

    pub fn update(self: *Shake, delta: f32) void {
        std.debug.assert(std.math.isFinite(delta) and delta >= 0);
        std.debug.assert(std.math.isFinite(self.decay) and self.decay > 0);
        std.debug.assert(std.math.isFinite(self.frequency) and self.frequency > 0);
        if (self.strength == 0) return;
        self.strength = @max(self.strength - self.decay * delta, 0);
        if (self.strength > 0) self.phase += @as(f64, self.frequency) * delta;
    }

    /// 返回保留缩放和像素对齐设置的绘制相机。
    pub fn apply(self: Shake, view: Camera) Camera {
        if (self.strength == 0) return view;
        const direction = Vector2.xy(
            core.noise.value1D(self.phase, self.seed),
            core.noise.value1D(self.phase, ~self.seed),
        );
        const power = self.strength * self.strength;
        const offset = direction.mul(self.maxOffset).scale(power);
        var result = view;
        result.position = view.position.sub(offset.div(view.scale));
        return result;
    }
};
