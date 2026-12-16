const std = @import("std");
const sk = @import("sokol");

const math = @import("../internal/math.zig");
const platform = @import("../internal/platform.zig");
const assets = @import("../assets.zig");
const audio = @import("../audio.zig");
const batch = @import("../batch.zig");
const camera = @import("../camera.zig");
const graphics = @import("../graphics.zig");
const text = @import("../text.zig");
const window = @import("../window.zig");

const Color = graphics.Color;
const Vector2 = math.Vector2;

// 是否启用调试面板绘制。
pub var enabled: bool = false;

// 每帧调用，松开指定按键时切换调试面板。
pub fn toggle(key: window.key.Code) void {
    if (window.key.released(key)) enabled = !enabled;
}

/// 用半透明品红色绘制形状，不受调试面板开关影响。
pub fn drawShape(shape: anytype) void {
    const color = Color.magenta.withAlpha(0.4);
    batch.drawShape(shape, .{ .color = color });
}

// 一行额外统计，三个字段均为单行文字。
pub const Row = struct {
    label: []const u8,
    left: []const u8,
    right: []const u8 = "",
};

const Stat = enum {
    backend,
    timing,
    window,
    display,
    texture,
    draw,
    commands,
    memory,
    objects,
    mouse,
    camera,
    resources,
    font,
    glyphs,
    audio,
    volume,
};

// ZON 热重载暂时停用。
// var allocator: std.mem.Allocator = undefined;
// var io: std.Io = undefined;
//
// // 返回可热重载的 ZON 数据指针。首次调用会从文件读取。
// pub fn zon(comptime T: type, comptime path: [:0]const u8) *T {
//     const file = ZonFile(T, path);
//     if (file.parsed == null and !file.reload()) {
//         std.debug.panic("zon load failed: {s}", .{path});
//     }
//     const result = zonMap.getOrPut(allocator, path) //
//         catch core.oom();
//     if (!result.found_existing) {
//         result.value_ptr.* = .{
//             .path = path,
//             .mtime = statFileTime(path),
//             .reload = file.reload,
//             .deinit = file.deinit,
//         };
//     }
//
//     return &file.parsed.?.value;
// }
//
// // 重新加载有变化的 ZON 文件。
// pub fn reloadZon() void {
//     var iterator = zonMap.valueIterator();
//     while (iterator.next()) |entry| {
//         const mtime = statFileTime(entry.path);
//         if (mtime == 0 or mtime == entry.mtime) continue;
//
//         const loaded = entry.reload();
//         entry.mtime = mtime;
//         if (loaded) std.log.info("zon reloaded: {s}", .{entry.path});
//     }
// }
//
// // 释放调试热重载保存的 ZON 数据。
// pub fn deinit() void {
//     var iterator = zonMap.valueIterator();
//     while (iterator.next()) |entry| entry.deinit();
//     zonMap.deinit(allocator);
// }
//
// const ZonEntry = struct {
//     path: [:0]const u8,
//     mtime: i128,
//     reload: *const fn () bool,
//     deinit: *const fn () void,
// };
//
// var zonMap: std.StringHashMapUnmanaged(ZonEntry) = .empty;
//
// // 查询热重载文件的修改时间，路径相对于当前工作目录。
// fn statFileTime(path: [:0]const u8) i128 {
//     const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return 0;
//     defer file.close(io);
//     const stat = file.stat(io) catch return 0;
//     return @intCast(stat.mtime.toNanoseconds());
// }
//
// fn ZonFile(comptime T: type, comptime path: [:0]const u8) type {
//     return struct {
//         // 每次重载使用独立 arena，解析失败时保留上一次的数据。
//         var parsed: ?struct { value: T, arena: std.heap.ArenaAllocator } = null;
//
//         fn reload() bool {
//             const gpa = allocator;
//             const source = std.Io.Dir.cwd().readFileAllocOptions(
//                 io,
//                 path,
//                 gpa,
//                 .unlimited,
//                 .of(u8),
//                 0,
//             ) catch |err| {
//                 std.log.err("zon reload failed: {s}: {}", .{ path, err });
//                 return false;
//             };
//             defer gpa.free(source);
//
//             var arena = std.heap.ArenaAllocator.init(gpa);
//             var diagnostics: std.zon.parse.Diagnostics = undefined;
//             const value = std.zon.parse.fromSlice(T, .{
//                 .gpa = gpa,
//                 .arena = arena.allocator(),
//                 .source = source,
//                 .diagnostics = &diagnostics,
//             }) catch |err| {
//                 arena.deinit();
//                 std.log.err("zon reload failed: {s}: {}", .{ path, err });
//                 return false;
//             };
//
//             if (parsed) |*old| old.arena.deinit();
//             parsed = .{ .value = value, .arena = arena };
//             return true;
//         }
//
//         fn deinit() void {
//             if (parsed) |*old| old.arena.deinit();
//         }
//     };
// }
//
var last: u64 = 0;
var fps: u64 = 0;
var fpsFrame: u64 = 0;
var start: u64 = 0;
var frameTime: f64 = 0;

const textOption = text.Option{ .color = .rgba(219, 227, 230, 245) };
var cache: struct {
    fontSize: f32 = 0,
    width: f32 = undefined,
    lineHeight: f32 = undefined,
    leftX: f32 = undefined,
    rightX: f32 = undefined,
    valueOffset: f32 = undefined,
    image: graphics.Image = undefined,
    vertices: [512]graphics.Vertex = undefined,
    count: usize = 0,
    textCount: ?struct { content: usize, panel: usize } = null,
    panelDraws: usize = 0,
    panelCost: u64 = 0,
} = .{};

pub const Option = struct {
    position: Vector2 = .xy(10, 10), // 游戏画面左上角起算的逻辑坐标。
    extra: []const Row = &.{},
};

// 在当前游戏视口内横向铺满并留边，高度按文字内容计算。
pub fn draw(option: Option) void {
    if (!enabled) return;
    const time = sk.time.now();
    defer cache.panelCost = sk.time.since(time);
    const frame = window.frameCount;

    var statsChanged = frame != last + 1;
    if (statsChanged) {
        start, fpsFrame = .{ time, frame };
        cache.textCount = null;
        cache.panelDraws = 0;
        cache.panelCost = 0;
    } else if (sk.time.diff(time, start) >= std.time.ns_per_s) {
        statsChanged = true;
        fps = frame - fpsFrame;
        start, fpsFrame = .{ time, frame };
        frameTime = sk.app.frameDuration() * 1000;
    }
    last = frame;

    const source = batch.swapLocal(null);
    defer _ = batch.swapLocal(source);
    const previous = batch.useCamera(.window);
    defer _ = batch.useCamera(previous);

    const padding = Vector2.xy(10, 9);
    const origin = option.position.add(padding);
    const fontChanged = cache.fontSize != text.fontStats.size;
    const cacheInvalid = cache.count == 0 or fontChanged;
    const refresh = statsChanged or cacheInvalid;
    if (refresh) {
        cache.fontSize = text.fontStats.size;
        const labelWidth = text.measure("窗口", textOption).x;
        const gap = 12;
        cache.width = batch.queryViewState().size.x - option.position.x * 2;
        const columnWidth = (cache.width - padding.x * 2 - labelWidth - gap * 2) / 2;
        cache.leftX = labelWidth + gap;
        cache.rightX = cache.leftX + columnWidth + gap;
        cache.valueOffset = labelWidth + gap / 2;
        cache.lineHeight = text.lineHeight(textOption);
    }

    const statsRows = @typeInfo(Stat).@"enum".field_names.len;
    const rows: f32 = @floatFromInt(statsRows + option.extra.len);
    const size = Vector2.xy(cache.width, rows * cache.lineHeight + padding.y * 2);
    const stats = graphics.frameStats();
    const commandStats = batch.commandStats();
    const rect = math.Rect.init(option.position, size);
    batch.drawShape(rect, .{ .color = .rgba(18, 23, 28, 140) });

    if (refresh) {
        const first = batch.vertexCount();
        drawStats(stats, commandStats);
        const count = batch.vertexCount() - first;
        cache.count = 0;
        if (count != 0 and count <= cache.vertices.len) {
            cache.image = batch.captureVertices(first, cache.vertices[0..count]);
            cache.count = count;
        }
        graphics.vertex.transformFrom(first, 1, origin);
    } else {
        const vertices = cache.vertices[0..cache.count];
        text.drawVertices(cache.image, vertices, .{ .offset = origin });
    }

    const mouse = origin.addY(statY(.mouse));
    const left = mouse.addX(cache.leftX + cache.valueOffset);
    const right = mouse.addX(cache.rightX + cache.valueOffset);
    const raw = window.mouse.raw;
    const pos = window.mouse.pos;
    text.drawFmt("{d:.1}, {d:.1}", .{ raw.x, raw.y }, left, textOption);
    text.drawFmt("{d:.1}, {d:.1}", .{ pos.x, pos.y }, right, textOption);

    for (option.extra, statsRows..) |row, index| {
        const y = @as(f32, @floatFromInt(index)) * cache.lineHeight;
        const rowOrigin = origin.addY(y);
        std.debug.assert(std.mem.indexOfScalar(u8, row.label, '\n') == null);
        std.debug.assert(std.mem.indexOfScalar(u8, row.left, '\n') == null);
        std.debug.assert(std.mem.indexOfScalar(u8, row.right, '\n') == null);
        text.draw(row.label, rowOrigin, textOption);
        text.draw(row.left, rowOrigin.addX(cache.leftX), textOption);
        text.draw(row.right, rowOrigin.addX(cache.rightX), textOption);
    }
    // 绘制结束后，两项字形数来自同一帧，供下次刷新使用。
    const panel = graphics.frameTextCount - stats.text;
    cache.textCount = .{ .content = stats.text, .panel = panel };
    // 面板只提交背景和文字，新增命令都是绘制批次。
    cache.panelDraws = batch.commandStats().used - commandStats.used;
}

fn statY(stat: Stat) f32 {
    return @as(f32, @floatFromInt(@backingInt(stat))) * cache.lineHeight;
}

fn drawStats(stats: graphics.FrameStats, commandStats: batch.Stats) void {
    const gfxStats = sk.gfx.queryStats();
    const frameStats = gfxStats.prev_frame;
    const textureCount = gfxStats.total.images.alive;
    const textureBytes = graphics.totalTextureBytes();
    const assetStats = assets.queryStats();
    var textBuffer: [64]u8 = undefined;
    const textCount = if (cache.textCount) |count|
        std.fmt.bufPrint(&textBuffer, "{} (+{})", .{ count.content, count.panel })
    else
        std.fmt.bufPrint(&textBuffer, "{}", .{stats.text});
    var drawBuffer: [64]u8 = undefined;
    const totalDraws: usize = frameStats.num_draw;
    const panelDraws = cache.panelDraws;
    const contentDraws = totalDraws -| panelDraws;
    const drawCount = if (panelDraws > 0 and panelDraws <= totalDraws)
        std.fmt.bufPrint(&drawBuffer, "{} (+{})", .{ contentDraws, panelDraws })
    else
        std.fmt.bufPrint(&drawBuffer, "{}", .{totalDraws});
    var timeBuffer: [64]u8 = undefined;
    const frameCost = window.frameCost -| batch.beginPassCost;
    const usedTime = sk.time.ms(frameCost -| cache.panelCost);
    const panelTime = sk.time.ms(cache.panelCost);
    const timeLabel = if (cache.panelCost > 0)
        std.fmt.bufPrint(&timeBuffer, "{d:.2} (+{d:.2}) ms", .{ usedTime, panelTime })
    else
        std.fmt.bufPrint(&timeBuffer, "{d:.2} ms", .{usedTime});
    // 左右列的格式串与参数成对排列，便于对应面板内容。
    // zig fmt: off
    drawStat(.backend, "渲染",
        "后端", "{s}", .{@tagName(graphics.queryBackend())},
        "帧率", "{}", .{fps});
    drawStat(.timing, "帧时",
        "间隔", "{d:.2} ms", .{frameTime},
        "用时", "{s}", .{timeLabel catch unreachable});
    const pixelSize = window.size();
    const logicSize = camera.size();
    drawStat(.window, "窗口",
        "像素", "{d:.0}x{d:.0}", .{ pixelSize.x, pixelSize.y },
        "逻辑", "{d:.0}x{d:.0}", .{ logicSize.x, logicSize.y });
    // 显示触摸控件采用的界面倍率，与按钮相机使用同一计算。
    drawStat(.display, "缩放",
        "界面", "{d:.0}%", .{window.dpi() * 100},
        "画面", "{d:.0}%", .{camera.pixel.scale().x * 100});
    // 按有效顶点数统计本帧上传的数据量。
    const vertexBytes = stats.vertex * @sizeOf(graphics.Vertex);
    drawStat(.texture, "纹理",
        "数量", "{}", .{textureCount},
        "显存", "≈{} KB", .{textureBytes / 1024});
    drawStat(.draw, "绘制",
        "批次", "{s}", .{drawCount catch unreachable},
        "顶点", "{} KB", .{vertexBytes / 1024});
    drawStat(.commands, "命令",
        "使用", "{}/{}", .{ commandStats.used, commandStats.capacity },
        "最高", "{}", .{commandStats.peak});
    const memory = platform.memoryStats();
    drawStat(.memory, "内存",
        "使用", "{} KB", .{memory.used / 1024},
        "最高", "{} KB", .{memory.peak / 1024});
    drawStat(.objects, "对象",
        "精灵", "{}", .{stats.vertex - stats.text},
        "文字", "{s}", .{textCount catch unreachable});
    drawStat(.mouse, "鼠标",
        "像素", "", .{},
        "逻辑", "", .{});
    drawStat(.camera, "相机",
        "位置", "{d:.1}, {d:.1}", .{ camera.main.position.x, camera.main.position.y },
        "缩放", "{d:.2}, {d:.2}", .{ camera.main.scale.x, camera.main.scale.y });
    drawStat(.resources, "资源",
        "文件", "{}", .{assetStats.file},
        "图片", "{}", .{assetStats.image});
    // 字号按字体类型显示，字库容量包含已经缓存的字形。
    const fontStats = text.fontStats;
    // 字体名最多显示 18 字节，截断时避开 UTF-8 后续字节。
    var nameLen = @min(fontStats.name.len, 18);
    if (nameLen < fontStats.name.len) {
        while (nameLen > 0 and fontStats.name[nameLen] & 0xc0 == 0x80)
            nameLen -= 1;
    }
    drawStat(.font, "字体",
        "名称", "{s}", .{fontStats.name[0..nameLen]},
        "字号", "{d:.1} px", .{fontStats.size});
    drawStat(.glyphs, "字库",
        "数量", "{}", .{fontStats.count},
        "容量", "≈{}", .{fontStats.capacity});
    // 音频缓存条目包含加载中和失败的请求。
    drawStat(.audio, "音频",
        "音乐", "{}", .{audio.musicCount()},
        "音效", "{}", .{audio.soundCount()});
    drawStat(.volume, "音量",
        "音乐", "{d:.0}%", .{audio.getMusicVolume() * 100},
        "音效", "{d:.0}%", .{audio.getSoundVolume() * 100});
    // zig fmt: on
}

fn drawStat(
    stat: Stat,
    label: []const u8,
    leftLabel: []const u8,
    comptime leftFormat: []const u8,
    leftArgs: anytype,
    rightLabel: []const u8,
    comptime rightFormat: []const u8,
    rightArgs: anytype,
) void {
    const row = Vector2.xy(0, statY(stat));
    const left = row.addX(cache.leftX);
    const right = row.addX(cache.rightX);
    text.draw(label, row, textOption);
    text.draw(leftLabel, left, textOption);
    text.draw(rightLabel, right, textOption);
    text.drawFmt(leftFormat, leftArgs, left.addX(cache.valueOffset), textOption);
    text.drawFmt(rightFormat, rightArgs, right.addX(cache.valueOffset), textOption);
}
