const std = @import("std");
const zhu = @import("zhu");

var commands: [8]zhu.batch.Command = undefined;
var playing = false;
var sweep: f32 = 1.5 * std.math.pi;

fn init(_: std.mem.Allocator) void {
    // 默认流水线需要白色纹理，直接使用引擎生成的圆图中心。
    zhu.batch.init(&commands, zhu.graphics.createCircle(16));
}

fn drawRow(y: f32, paint: zhu.batch.ShapeOption) void {
    const rect = zhu.Rect.init(.xy(48, y - 48), .xy(144, 96));
    zhu.batch.drawShape(rect, paint);
    zhu.batch.drawShape(zhu.RoundRect.init(rect.offset(.xy(180, 0)), 28), paint);
    zhu.batch.drawShape(zhu.Circle.init(.xy(480, y), 68), paint);

    // 从正上方开始，比较相同外半径和扫角下的三种端部效果。
    const start = -std.math.pi / 2.0;
    zhu.batch.drawShape(zhu.Sector{
        .center = .xy(660, y),
        .radius = 68,
        .start = start,
        .sweep = sweep,
    }, paint);
    zhu.batch.drawShape(zhu.Sector{
        .center = .xy(840, y),
        .radius = 68,
        .innerRadius = 32,
        .start = start,
        .sweep = sweep,
    }, paint);
    zhu.batch.drawShape(zhu.Arc{
        .center = .xy(1020, y),
        .radius = 50,
        .width = 36,
        .start = start,
        .sweep = sweep,
    }, paint);
    const slope = zhu.RightTriangle.init(rect.offset(.xy(1080, 0)), .bottomRight);
    zhu.batch.drawShape(slope, paint);
}

fn frame(delta: f32) void {
    if (zhu.key.pressed(.SPACE)) playing = !playing;
    if (playing) sweep = @mod(sweep + delta, 2 * std.math.pi);

    zhu.batch.beginDraw(.rgb(17, 24, 39), .{});
    drawRow(120, .{ .color = .rgb(66, 213, 193) });
    drawRow(310, .{
        .color = .rgba(255, 177, 74, 100),
        .border = .{ .color = .rgb(255, 194, 106), .width = 5 },
    });
    drawRow(500, .{
        .color = .all(0),
        .border = .{ .color = .rgb(146, 173, 255), .width = 8 },
    });
    zhu.batch.endDraw();
}

const App = zhu.window.App(init, frame, null, .{});

pub fn main(info: std.process.Init) void {
    zhu.setup(info, .{});
    App.run("ZhuYu SDF  |  Space: play / pause", .xy(1320, 620), .{});
}
