const std = @import("std");
const zhu = @import("zhu");
const widget = zhu.extend.widget;
const gfx = zhu.sokol.gfx;
const Color = zhu.Color;
const Rect = zhu.Rect;
const Vector2 = zhu.Vector2;

const palette = widget.palette;
const label = widget.Label{
    .option = .{ .color = palette.foreground, .scale = .all(0.9) },
};
const hint = widget.Label{
    .option = .{ .color = palette.muted, .scale = .all(0.8), .anchor = .xy(1, 0) },
};

const colors = [_]Color{
    .rgb(94, 234, 212),  .rgb(125, 211, 252), .rgb(165, 180, 252), .rgb(196, 181, 253),
    .rgb(240, 171, 252), .rgb(253, 164, 175), .rgb(253, 186, 116), .rgb(253, 224, 71),
    .rgb(190, 242, 100), .rgb(134, 239, 172), .rgb(203, 213, 225), .white,
};
const controls = Vector2.xy(32, 88);
const preview = Rect.init(.xy(396, 144), .xy(548, 276));
var menu = widget.Menu{
    .position = controls,
    .panel = .init(.xy(316, 500)),
    .title = .{
        .position = .xy(24, 24),
        .text = .{ .text = "Shape" },
        .option = label.option,
    },
    .buttons = .{
        .items = &.{
            shapeButton(0, "Disc"),
            shapeButton(1, "Box"),
            shapeButton(2, "Pill"),
        },
        .columns = 3,
        .selectOnHover = false,
        .navigation = .cycle,
    },
};

fn shapeButton(index: u16, name: []const u8) widget.ButtonGroup.Item {
    const x: f32 = @floatFromInt(24 + 92 * index);
    const rect = Rect.init(.xy(x, 56), .xy(84, 42));
    return .{
        .shape = .{ .roundRect = .init(rect, 8) },
        .label = .{ .text = name },
        .event = index,
    };
}

var caption = widget.TextInput{
    .rect = .init(.xy(24, 158), .xy(268, 42)),
    .maxLength = 24,
};
var size = widget.Slider{
    .rect = .init(.xy(24, 269), .xy(268, 6)),
    .knobSize = .all(20),
    .value = 0.6,
};
var reset = widget.Button{
    .shape = .{ .roundRect = .init(.init(.xy(24, 428), .xy(268, 48)), 8) },
    .label = .{ .text = "Reset badge" },
    .hint = .{ .text = "Fade out and restore defaults" },
};
var fade = widget.Fade.init(0.24);
var drag = widget.Drag{};
var center = preview.center();
var dragStart = preview.center();

// 滚动区负责区分点击和拖动，按钮组只接收剩下的按压事件。
const swatches = blk: {
    var items: [colors.len]widget.ButtonGroup.Item = undefined;
    for (&items, 0..) |*item, i| {
        const x: f32 = @floatFromInt(34 + 68 * i);
        item.* = .{
            .shape = .{ .circle = .init(.xy(x, 27), 22) },
            .event = @intCast(i),
        };
    }
    break :blk items;
};
var colorButtons = widget.ButtonGroup{
    .items = &swatches,
    .selectOnHover = false,
};
var scroll = widget.Scroll{
    .rect = .init(.xy(398, 482), .xy(544, 54)),
    .axis = .horizontal,
    .content = colors.len * 68,
    .wheelStep = 68,
    .bar = .{ .track = .init(.xy(398, 550), .xy(544, 6)) },
};

var commands: [96]zhu.batch.Command = undefined;
var atlas: gfx.Image = undefined;
var view: gfx.View = undefined;

fn init(_: std.mem.Allocator) void {
    zhu.batch.init(&commands, zhu.graphics.createCircle(16));
    // 独立的可写字形页，无需加载素材图集。
    atlas = gfx.makeImage(.{
        .type = .ARRAY,
        .width = 1024,
        .height = 1024,
        .usage = .{ .copy_dst = true },
    });
    view = gfx.makeView(.{ .texture = .{ .image = atlas } });
    zhu.text.system.init(.{ .view = view, .size = .all(1024), .filter = .linear }, .{});
    caption.setValue("ZhuYu");
}

fn deinit() void {
    caption.blur();
    gfx.destroyView(view);
    gfx.destroyImage(atlas);
}

fn badge() zhu.Shape {
    const radius = 52 + 50 * size.value;
    const kind = menu.buttons.selected.?;
    const half = Vector2.xy(radius, if (kind == 2) radius * 0.5 else radius);
    const rect = Rect.init(center.sub(half), half.scale(2));
    if (kind == 0) return .{ .circle = .init(center, radius) };
    return .{ .roundRect = .init(rect, if (kind == 1) 16 else half.y) };
}

fn update(delta: f32) void {
    if (fade.active()) {
        if (fade.update(delta) == .covered) {
            menu.reset();
            colorButtons.reset();
            scroll.offset = 0;
            center = preview.center();
            size.value = 0.6;
            caption.setValue("ZhuYu");
            fade.fadeIn();
        }
        return;
    }

    const editing = caption.focused();
    _ = caption.update(controls);
    if (editing) {
        if (zhu.key.anyPressed(&.{ .ENTER, .ESCAPE })) caption.blur();
        for (zhu.touch.points()) |point| {
            const p = point orelse continue;
            if (p.began and !caption.rect.offset(controls).contains(p.startPosition()))
                caption.blur();
        }
    }
    const typing = editing or caption.focused();
    _ = menu.update(.{ .nav = if (typing) .none else null });
    _ = size.update(controls, .{});
    const content = scroll.update(.zero, .{});
    _ = colorButtons.update(content.origin, content.group(null));
    if (reset.update(controls, .{})) {
        caption.blur();
        drag.reset();
        fade.fadeOut();
    }

    const shape = badge();
    if (!drag.active()) dragStart = center;
    if (drag.update(shape, 0)) |event| {
        if (event == .move or event == .drop) center = dragStart.add(drag.offset);
    }
    const half = shape.toRect().size.scale(0.5);
    center = center.clamp(preview.min.add(half), preview.max().sub(half));
}

fn drawControls() void {
    menu.draw();
    label.drawText("Caption", controls.add(.xy(24, 126)));
    caption.draw(controls);
    label.drawText("Size", controls.add(.xy(24, 228)));
    const value = widget.Label{
        .option = .{ .anchor = .xy(1, 0), .color = palette.accent },
    };
    value.drawFmt("{d:.0} px", .{badge().toRect().size.x}, controls.add(.xy(292, 228)));
    size.draw(controls);
    const help = widget.TextPanel{
        .position = .xy(24, 326),
        .size = .xy(268, 68),
        .option = .{ .scale = .all(0.8), .lineSpacing = 6, .color = palette.muted },
    };
    help.draw("Left / Right   Change shape\nEnter / Esc    Finish typing", controls);
    reset.draw(controls);
}

fn drawPreview() void {
    const canvas = widget.Panel.init(.xy(596, 500));
    canvas.draw(.xy(372, 88));
    label.drawText("Preview", .xy(396, 112));
    hint.drawText("Drag the badge", .xy(944, 112));
    zhu.batch.drawShape(preview, .{ .color = palette.background });
    for (0..11) |row| {
        for (0..22) |col| {
            const x: f32 = @floatFromInt(418 + 24 * col);
            const y: f32 = @floatFromInt(162 + 24 * row);
            const dot = zhu.Circle.init(.xy(x, y), 1.5);
            zhu.batch.drawShape(dot, .{ .color = palette.panel });
        }
    }
    const shape = badge();
    zhu.batch.drawShape(shape, .{ .color = colors[colorButtons.selected.?] });
    zhu.text.draw(caption.value(), center, .{
        .anchor = .center,
        .color = palette.background,
        .max = shape.toRect().size.x - 24,
        .overflow = .ellipsis,
        .scale = .all(1.2),
    });
    fade.draw(preview, palette.background);

    label.drawText("Color", .xy(396, 444));
    hint.drawText("Scroll or drag", .xy(944, 444));
    if (zhu.batch.clipRect(scroll.rect)) |area| {
        const previous = zhu.batch.useScissor(area);
        defer _ = zhu.batch.useScissor(previous);
        const origin = scroll.contentOrigin(.zero);
        colorButtons.drawImage(origin);
        for (swatches, colors) |item, color| {
            const disc = zhu.Circle.init(origin.add(item.shape.center()), 20);
            zhu.batch.drawShape(disc, .{
                .color = color,
                .border = .{ .color = palette.panel, .width = 3 },
            });
        }
    }
    scroll.drawBar(.zero);
}

fn frame(delta: f32) void {
    update(delta);
    zhu.batch.beginDraw(palette.background, .{});
    zhu.text.draw("Widget studio", .xy(32, 44), .{
        .anchor = .xy(0, 0.5),
        .scale = .all(1.5),
        .color = palette.foreground,
    });
    zhu.text.draw("ZhuYu   /   Badge editor", .xy(968, 44), .{
        .anchor = .xy(1, 0.5),
        .scale = .all(0.9),
        .color = palette.muted,
    });
    drawControls();
    drawPreview();
    if (reset.hovered()) {
        widget.Tooltip.default.draw(reset.hint.toText(), zhu.mouse.pos);
    }
    zhu.batch.endDraw();
}

const App = zhu.window.App(init, frame, deinit, .{ .ime = true });

pub fn main(info: std.process.Init) void {
    zhu.setup(info, .{});
    App.run("ZhuYu Widget Studio", .xy(1000, 620), .{});
}
