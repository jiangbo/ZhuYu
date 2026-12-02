const std = @import("std");

const math = @import("internal/math.zig");
const key = @import("window.zig").key;

const Vector2 = math.Vector2;

pub const Camera = struct {
    position: Vector2 = .zero,
    scale: Vector2 = .one,

    pub const window: Camera = .{};

    // 将平台界面尺寸转换为渲染像素，供触摸控件布局和绘制共用。
    pub fn windowDpi() Camera {
        return .{ .scale = .all(@import("window.zig").dpi()) };
    }

    // 在当前绘制视口内使用界面单位，抵消视口缩放并应用 DPI。
    pub fn viewDpi() Camera {
        const pixels = window.pixelScale();
        return .{ .scale = windowDpi().scale.div(pixels) };
    }

    pub fn windowAt(origin: Vector2) Camera {
        return .{ .position = origin.neg() };
    }

    pub fn windowScale(origin: Vector2, scale: Vector2) Camera {
        return .{ .position = origin.div(scale).neg(), .scale = scale };
    }

    // 此相机每个坐标单位对应的当前目标像素数。
    pub fn pixelScale(self: Camera) Vector2 {
        const scale = state.viewRect.size.div(state.size);
        return scale.mul(self.scale);
    }

    pub fn toWindow(self: Camera, point: Vector2) Vector2 {
        return point.sub(self.position).mul(self.scale);
    }

    pub fn toWorld(self: Camera, point: Vector2) Vector2 {
        return point.div(self.scale).add(self.position);
    }
};

// 当前绘制坐标状态，由 batch 在开始绘制、切换目标和视口时更新。
pub const State = struct {
    camera: Camera, // 当前批次的基准相机，记录时保存快照。
    snap: bool, // 当前批次是否将投影平移对齐到实际像素。
    size: Vector2, // 当前绘制的逻辑尺寸。
    viewRect: math.Rect, // 当前绘制使用的实际像素视口。
};

pub var state: State = undefined;

fn current() Camera {
    return custom orelse state.camera;
}

// 当前绘制相机使用窗口坐标。
pub fn isWindow() bool {
    return std.meta.eql(current(), Camera.window);
}

// 当前绘制相机每个坐标单位对应的目标像素数。
pub fn queryPixelScale() Vector2 {
    return current().pixelScale();
}

pub var custom: ?Camera = null; // null 表示直接使用批次坐标。
pub var main: Camera = .window;
// 主相机的默认投影取整设置，由 beginDraw 保存到当前绘制状态。
pub var snap: bool = false;
pub var size: Vector2 = undefined; // 默认游戏逻辑尺寸，不随窗口像素尺寸变化。
pub var bound: Vector2 = undefined;

pub fn init(cameraSize: Vector2) void {
    main, custom = .{ .window, null };
    size, bound = .{ cameraSize, cameraSize };
}

// 替换绘制的源相机，返回调用前的设置供恢复。
pub fn useCustom(value: ?Camera) ?Camera {
    const previous = custom;
    custom = value;
    return previous;
}

pub fn toWindow(point: Vector2) Vector2 {
    return main.toWindow(point);
}

pub fn toWorld(point: Vector2) Vector2 {
    return main.toWorld(point);
}

/// 返回默认游戏画面在窗口逻辑坐标中的矩形。
pub fn windowRect() math.Rect {
    return .init(.zero, size);
}

// 返回主相机在世界坐标中的可见矩形。
pub fn worldRect() math.Rect {
    return .init(main.position, size.div(main.scale));
}

pub fn control(distance: f32) void {
    if (key.held(.UP)) main.position.y -= distance;
    if (key.held(.DOWN)) main.position.y += distance;
    if (key.held(.LEFT)) main.position.x -= distance;
    if (key.held(.RIGHT)) main.position.x += distance;
}

pub fn clampBound() void {
    const space = bound.sub(size.div(main.scale));
    const min = space.min(.zero).scale(0.5);
    const max = space.max(.zero).add(min);
    main.position = main.position.clamp(min, max);
}

pub fn directFollow(pos: Vector2) void {
    main.position = pos.sub(size.div(main.scale).scale(0.5));
    clampBound();
}

// 目标使用世界坐标，死区大小使用画面逻辑单位，越界后立即跟随。
pub fn deadFollow(pos: Vector2, deadSize: Vector2) void {
    // 死区居中，画面上的宽高不受相机缩放影响。
    const min = size.sub(deadSize).scale(0.5);
    const max = min.add(deadSize);
    const point = main.toWindow(pos);

    // 将超出死区的距离换回世界单位，只移动越界的部分。
    const moved = point.sub(point.clamp(min, max)).div(main.scale);
    main.position = main.position.add(moved);
    clampBound();
}

// speed * delta 为本次跟随比例，delta 使用秒；保留最小移动和临近吸附。
pub fn smoothFollow(pos: Vector2, speed: f32, delta: f32) void {
    const target = pos.sub(size.div(main.scale).scale(0.5));
    const distance = target.sub(main.position);
    const smooth = std.math.clamp(speed * delta, 0, 1);

    if (@abs(distance.x) < 1) main.position.x = target.x else {
        var moved = distance.x * smooth;
        if (@abs(moved) < 1) moved = math.ceilAway(moved);
        main.position.x += moved;
    }

    if (@abs(distance.y) < 1) main.position.y = target.y else {
        var moved = distance.y * smooth;
        if (@abs(moved) < 1) moved = math.ceilAway(moved);
        main.position.y += moved;
    }
    clampBound();
}
