const std = @import("std");
const options = @import("options");
const sk = @import("sokol");

const platform = @import("internal/platform.zig");
const fetch = @import("internal/fetch.zig");
const core = @import("internal/core.zig");
const math = @import("internal/math.zig");
const assets = @import("assets.zig");
const graphics = @import("graphics.zig");
const batch = @import("batch.zig");
const camera = @import("camera.zig");

const Image = graphics.Image;
const Vertex = graphics.Vertex;
const Vector2 = math.Vector2;
const Rect = math.Rect;
const Color = graphics.Color;
const I18nName = assets.i18n.Name;
pub const String = []const u8;

/// 清单有翻译键时自动支持 name；直接文本始终由调用方管理生命周期。
pub const Ref = if (core.enums.len(I18nName) != 0) union(enum) {
    name: I18nName,
    text: String,

    pub const empty: Ref = .{ .text = "" };

    /// 使用时解析，name 跟随当前语言。
    pub fn toText(self: Ref) String {
        return switch (self) {
            .name => |name| assets.i18n.get(name),
            .text => |value| value,
        };
    }
} else union(enum) {
    text: String,

    pub const empty: Ref = .{ .text = "" };

    pub fn toText(self: Ref) String {
        return self.text;
    }
};

// 图集取样使用纹理像素，绘制区域使用相对排版起点的逻辑单位。
const Glyph = struct { image: Image, rect: Rect, advance: f32 };

// 编译时选择内部字形查询实现。
const font = switch (options.font) {
    .static => static,
    .system, .custom => DynamicFont,
};

pub const FontStats = struct {
    name: []const u8 = "",
    size: f32 = 0, // 静态字体的默认显示字号，动态字体的实际生成像素字号。
    count: usize = 0,
    capacity: usize = 0, // 静态字库的字形总数，动态字库按图集面积估算。
};

var fontStats: FontStats = .{};
var gpa: std.mem.Allocator = undefined;
var fontScale: f32 = 1;
var defaultSnap: graphics.Snap = .none;

/// 字体名借用当前字体的数据，动态字库的容量为估算值。
pub fn queryStats() FontStats {
    return fontStats;
}

pub fn setup(allocator: std.mem.Allocator) void {
    gpa = allocator;
}

// 窗口应用画面缩放后、交付资源和游戏帧回调前统一更新。
pub fn update(delta: f32) void {
    if (options.font == .static or !DynamicFont.atlasImage.isValid()) return;
    DynamicFont.updateSize(delta);
    if (DynamicFont.full) DynamicFont.clearCache();
}

/// 复用文字顶点前比较版本号，版本变化时重新生成顶点。静态字体始终返回 0。
pub fn cacheVersion() u64 {
    return if (options.font == .static) 0 else DynamicFont.version;
}

// 释放字体描述和动态字形缓存，图集纹理由 assets 管理。
pub fn deinit() void {
    if (options.font == .static) {
        if (static.arena) |*arena| arena.deinit();
    } else {
        if (options.font == .system and DynamicFont.atlasImage.isValid())
            platform.backend.font.close();
        gpa.free(DynamicFont.buffer.data);
        DynamicFont.cache.deinit(gpa);
    }
}

/// 设置字形的默认像素对齐模式。
pub fn setDefaultSnap(mode: graphics.Snap) void {
    defaultSnap = mode;
}

/// 段内局部样式，不改变字形排版度量。
pub const Style = struct {
    color: ?Color = null,
};

/// 段内样式作用的 UTF-8 字节区间 [start, end)。
pub const StyleRange = struct {
    start: usize,
    end: usize,
    style: Style,
};

fn Styled(comptime T: type) type {
    return struct {
        pub const isStyled = true;
        value: if (T == comptime_int) i64 else T,
        style: Style,
    };
}

/// 为 drawNamed 和 drawI18nNamed 的单个参数附加段内样式。
/// 整数字面量默认使用 i64，格式化整数最多 64 位。
pub fn styled(value: anytype, style: Style) Styled(@TypeOf(value)) {
    return .{ .value = value, .style = style };
}

/// 调用方可能缓存文字顶点范围。即使透明度、缩放或绘制尺寸为零，
/// 也不得因不可见而跳过排版应生成的任何正文或阴影顶点。
pub const Option = struct {
    /// 配置阴影后，前半段顶点为阴影，后半段为正文，两段按字形一一对应。
    pub const Shadow = struct {
        offset: Vector2 = .xy(1, 1), // 绘制坐标中的偏移，不随字号缩放。
        color: Color = .black, // 透明度跟随正文。
    };

    pub const Overflow = enum {
        word, // 优先保留 ASCII 单词和中文标点的断行规则，超宽时按字符换行。
        char, // 直接按字符换行。
        ellipsis, // 单行显示，超宽或遇到换行时以三个点结尾，不分页。
    };

    offset: Vector2 = .zero, // 文字位置偏移
    /// 排版后整段绕偏移后的锚点旋转，单位为弧度。不影响测量、分页和阴影方向。
    radian: f32 = 0,
    scale: Vector2 = .one, // 基于默认字号的缩放
    color: Color = .white, // 文字的颜色
    shadow: ?Shadow = null, // 不参与测量、对齐和分页。
    /// 逐字形对齐，.position 保持字形尺寸，但可能改变字距。null 继承文字默认值。
    snap: ?graphics.Snap = null,
    max: f32 = std.math.floatMax(f32), // 最大宽度
    overflow: Overflow = .word,
    spacing: f32 = 0, // 字符间距。
    lineSpacing: f32 = 0, // 段内相邻两行之间的额外间距，不随字号缩放。
    anchor: ?Vector2 = null, // 水平逐行对齐，垂直按整段对齐。
    count: usize = std.math.maxInt(usize), // 显示字符数，换行不计
    /// 段内局部样式，须按 start 升序且互不重叠。
    /// 局部颜色的透明度与阴影透明度均跟随 Option.color。
    styles: []const StyleRange = &.{},

    pub fn with(
        self: Option,
        comptime field: std.meta.FieldEnum(Option),
        value: @FieldType(Option, @tagName(field)),
    ) Option {
        var result = self;
        @field(result, @tagName(field)) = value;
        return result;
    }
};

pub const Line = struct { text: String, option: Option = .{} };
pub const Lines = []const Line;

pub const LinesOption = struct {
    spacing: f32 = 0, // 段间距，不影响段内换行。
    max: f32 = std.math.floatMax(f32), // 与每段自身的最大宽度取较小值。

    fn forLine(self: LinesOption, line: Line) Option {
        var style = line.option.with(.max, @min(self.max, line.option.max));
        if (style.anchor) |*anchor| anchor.y = 0;
        return style;
    }
};

// 数值绘制复用格式化文字的缓冲区。
pub fn drawNumber(number: anytype, pos: Vector2, option: Option) void {
    drawFmt("{d}", .{number}, pos, option);
}

pub fn drawFmt(comptime fmt: String, args: anytype, pos: Vector2, o: Option) void {
    var buffer: [1024]u8 = undefined;
    draw(core.format(&buffer, fmt, args), pos, o);
}

/// 按模板中的 {字段名} 替换参数后绘制，单次最多支持 32 个段内样式区间。
pub fn drawNamed(template: String, args: anytype, pos: Vector2, o: Option) void {
    var buffer: [1024]u8 = undefined;
    if (!comptime hasStyledArgs(@TypeOf(args))) {
        return draw(core.formatNamed(&buffer, template, args), pos, o);
    }
    std.debug.assert(o.styles.len == 0);
    var styles: [32]StyleRange = undefined;
    const res = core.formatNamedStyles(&buffer, &styles, template, args);
    draw(res.text, pos, o.with(.styles, styles[0..res.count]));
}

fn hasStyledArgs(comptime T: type) bool {
    for (@typeInfo(T).@"struct".field_names) |name| {
        if (core.isStyled(@FieldType(T, name))) return true;
    }
    return false;
}

/// 直接绘制当前语言的译文，不替换占位符。
pub fn drawI18n(name: I18nName, pos: Vector2, option: Option) void {
    draw(assets.i18n.get(name), pos, option);
}

/// 用命名参数替换当前语言译文中的 {字段名} 占位符后绘制。
pub fn drawI18nNamed(name: I18nName, args: anytype, pos: Vector2, o: Option) void {
    drawNamed(assets.i18n.get(name), args, pos, o);
}

const Utf8View = std.unicode.Utf8View;

// 文字布局不受 option.count 影响，next 是下一页的 UTF-8 字节位置。
pub const Layout = struct {
    size: Vector2 = .zero, // 本次排版尺寸
    count: usize = 0, // 本页排版字符数，包含省略点，不计换行。
    next: ?usize = null, // 下一页起点，最后一页为 null。
};

/// 以 position 为锚点绘制文字，不限制高度，超出 option.max 时按 overflow 处理。
pub fn draw(text: String, position: Vector2, option: Option) void {
    if (text.len == 0 or !isReady()) return;
    const layout = Layouter.init(text, position, option);
    _ = layout.run(true);
}

// 提交已排版的文字顶点，每个实例计为一个字形。
pub fn drawVertices(image: Image, items: []const Vertex, opt: batch.ModifyOption) void {
    batch.drawVertices(image, items, opt);
    graphics.frameTextCount += items.len;
}

// 矩形内只排完整行。两种换行模式返回下一页起点，ellipsis 的 next 始终为 null。
// option.count 仅控制显示进度，不改变排版尺寸和分页。
pub fn drawIn(text: String, rect: Rect, option: Option) Layout {
    if (text.len == 0 or !isReady()) return .{};
    const layout = Layouter.initIn(text, rect, 0, option);
    std.debug.assert(layout.fits(1));
    return layout.run(true);
}

fn hasMetrics() bool {
    return switch (options.font) {
        .static => static.pages.len > 0,
        .system, .custom => DynamicFont.atlasImage.isValid(),
    };
}

/// 是否可以测量和排版文字。静态字体只需描述就绪，动态字体还需图集可写。
/// 未就绪时测量返回零，绘制跳过排版。
pub fn isReady() bool {
    if (!hasMetrics()) return false;
    return options.font == .static or DynamicFont.atlasImage.isReady();
}

const Layouter = struct {
    text: String,
    option: Option,
    start: Vector2,
    area: Vector2 = .zero,
    scale: Vector2,
    height: f32,
    widthLimit: f32,
    top: f32 = 0,
    maxHeight: f32 = std.math.floatMax(f32),
    snap: graphics.Snap,

    fn init(text: String, position: Vector2, option: Option) Layouter {
        std.debug.assert(text.len > 0 and isReady());
        var previousEnd: usize = 0;
        for (option.styles) |range| {
            std.debug.assert(range.start >= previousEnd and range.start < range.end);
            previousEnd = range.end;
        }
        const height = lineHeight(option);
        const step = height + option.lineSpacing;
        std.debug.assert(step > 0 or (height == 0 and step == 0));
        return .{
            .text = text,
            .option = option,
            .start = position.add(option.offset),
            .scale = option.scale.scale(fontScale),
            .height = height,
            .widthLimit = option.max,
            .snap = option.snap orelse defaultSnap,
        };
    }

    fn initIn(text: String, rect: Rect, top: f32, option: Option) Layouter {
        if (option.anchor) |anchor| {
            std.debug.assert(top == 0 or anchor.y == 0);
        }
        var layout = init(text, rect.min.addY(top), option);
        layout.area = rect.size;
        layout.widthLimit = @min(rect.size.x, option.max);
        layout.top = top;
        layout.maxHeight = rect.size.y;
        return layout;
    }

    fn run(self: *const Layouter, comptime render: bool) Layout {
        const vertexStart = if (render) batch.vertexCount() else 0;
        const result = switch (self.option.overflow) {
            .word, .char => self.wrap(render),
            .ellipsis => self.ellipsis(render),
        };
        if (render) self.finish(vertexStart, result.size);
        return result;
    }

    fn lineTop(self: *const Layouter, line: f32) f32 {
        return (line - 1) * (self.height + self.option.lineSpacing);
    }

    fn linesHeight(self: *const Layouter, lines: f32) f32 {
        return self.lineTop(lines) + self.height;
    }

    // 与测量保持相同的累加顺序，避免相减时舍入导致末行放不下。
    fn fits(self: *const Layouter, lines: f32) bool {
        return self.top + self.linesHeight(lines) <= self.maxHeight;
    }

    fn wrap(self: *const Layouter, comptime render: bool) Layout {
        var lineStart: u32 = if (render) batch.vertexCount() else 0;
        const text = self.text;
        var next: ?usize = null;
        var pageCount: usize = 0;
        var width: f32, var line: f32 = .{ 0, 1 };
        var maxWidth: f32 = 0;
        var styleIndex: usize = 0;
        const wrapWords = self.option.overflow == .word and
            self.widthLimit != std.math.floatMax(f32);
        var previous: u21 = 0;
        var iterator = Utf8View.initUnchecked(text).iterator();
        while (iterator.i < text.len) {
            const offset = iterator.i;
            const code = iterator.nextCodepoint().?;
            defer previous = code;

            if (code == '\n') {
                // 换行导致分页时，页边界已经完成换行，直接消费它。
                if (!self.fits(line + 1)) {
                    if (iterator.i < text.len) next = iterator.i;
                    break;
                }
                if (render) lineStart = self.alignLine(lineStart, width);
                width, line = .{ 0, line + 1 };
                continue;
            }

            // 测量和绘制共用字形度量，字形查询按字体模式分派。
            const glyph = font.findGlyph(code);
            const advance = glyph.advance * self.scale.x;
            const right = width + self.option.spacing + advance;
            // 只在组首预读，整组超过行宽时仍按单字断行。
            const wordStart = wrapWords and !keepTogether(previous, code);
            const newLine = width > 0 and (right > self.widthLimit or
                (wordStart and self.needsWrap(code, iterator.i, right)));
            if (newLine) {
                // 断行空格计入当前页的字符数，不占行宽。
                const space = code == ' ';
                if (space) {
                    pageCount += 1;
                    if (iterator.i == text.len) continue;
                    const following = text[iterator.i];
                    if (following == ' ' or following == '\n') continue;
                }
                if (!self.fits(line + 1)) {
                    next = if (space) iterator.i else offset;
                    break;
                }
                if (render) lineStart = self.alignLine(lineStart, width);
                width, line = .{ 0, line + 1 };
                if (space) continue;
            } else if (width > 0) width += self.option.spacing;

            const x = width;
            width += advance;
            maxWidth = @max(maxWidth, width);

            pageCount += 1;
            if (render and pageCount <= self.option.count) {
                const color = self.styleColor(&styleIndex, offset);
                self.drawGlyph(glyph, .xy(x, self.lineTop(line)), color);
            }
        }

        // 单行留给 finish 一次完成水平和垂直对齐。
        if (render and line > 1) _ = self.alignLine(lineStart, width);
        const size = Vector2.xy(maxWidth, self.linesHeight(line));
        return .{ .size = size, .count = pageCount, .next = next };
    }

    // 同时记录完整行和能放下省略号的最长前缀，避免截短恰好放得下的文字。
    fn ellipsis(self: *const Layouter, comptime render: bool) Layout {
        const dot = font.findGlyph('.');
        const spacing = self.option.spacing;
        const dotWidth = dot.advance * self.scale.x;
        const dotsWidth = 3 * dotWidth + 2 * spacing;
        var width: f32 = 0;
        var length: usize = 0;
        var prefixWidth: f32 = 0;
        var prefixLength: usize = 0;
        var iterator = Utf8View.initUnchecked(self.text).iterator();
        while (iterator.nextCodepoint()) |code| {
            if (code == '\n') break;
            const advance = font.findGlyph(code).advance * self.scale.x;
            const x = if (length == 0) 0 else width + spacing;
            width = x + advance;
            if (width > self.widthLimit) break;
            length += 1;
            if (width + spacing + dotsWidth <= self.widthLimit) {
                prefixWidth = width;
                prefixLength = length;
            }
        } else {
            if (render) self.drawPrefix(length);
            return .{ .size = .xy(width, self.height), .count = length };
        }

        if (dotsWidth > self.widthLimit) return .{};
        const start = if (prefixLength == 0) 0 else prefixWidth + spacing;
        if (render) {
            self.drawPrefix(prefixLength);
            for (0..3) |i| {
                if (prefixLength + i >= self.option.count) break;
                const offset: f32 = @floatFromInt(i);
                const x = start + offset * (dotWidth + spacing);
                self.drawGlyph(dot, .xy(x, 0), self.option.color);
            }
        }
        const size = Vector2.xy(start + dotsWidth, self.height);
        return .{ .size = size, .count = prefixLength + 3 };
    }

    fn drawPrefix(self: *const Layouter, length: usize) void {
        var iterator = Utf8View.initUnchecked(self.text).iterator();
        var styleIndex: usize = 0;
        var x: f32 = 0;
        for (0..@min(length, self.option.count)) |_| {
            const offset = iterator.i;
            const glyph = font.findGlyph(iterator.nextCodepoint().?);
            self.drawGlyph(glyph, .xy(x, 0), self.styleColor(&styleIndex, offset));
            x += glyph.advance * self.scale.x;
            x += self.option.spacing;
        }
    }

    fn styleColor(self: *const Layouter, index: *usize, offset: usize) Color {
        const styles = self.option.styles;
        while (index.* < styles.len and styles[index.*].end <= offset) {
            index.* += 1;
        }
        if (index.* < styles.len) {
            const item = styles[index.*];
            if (offset >= item.start) {
                if (item.style.color) |color| {
                    return color.scaleAlpha(self.option.color.toFloat().a);
                }
            }
        }
        return self.option.color;
    }

    // 左括号、前引号跟随后一个字，句末标点、右括号和后引号跟随前一个字。
    fn keepTogether(left: u21, right: u21) bool {
        if (right == '\n') return false;
        if (left == right and (left == '…' or left == '—')) return true;
        if (right >= '!' and right <= '~' and left >= ' ' and left <= '~') {
            return true;
        }
        switch (left) {
            '（', '《', '〈', '【', '「', '『', '“', '‘' => return true,
            else => {},
        }
        return switch (right) {
            '。', '，', '、', '！', '？', '；', '：' => true,
            '）', '》', '〉', '】', '」', '』', '”', '’' => true,
            else => false,
        };
    }

    // right 已包含当前字符的宽度，offset 指向下一个字符。
    fn needsWrap(self: *const Layouter, code: u21, offset: usize, right: f32) bool {
        var ahead = Utf8View.initUnchecked(self.text[offset..]).iterator();
        var left = code;
        var end = right;
        while (ahead.nextCodepoint()) |next| {
            if (!keepTogether(left, next)) break;
            end += self.option.spacing;
            end += font.findGlyph(next).advance * self.scale.x;
            if (end > self.widthLimit) return true;
            left = next;
        }
        return false;
    }

    fn drawGlyph(self: *const Layouter, glyph: Glyph, pos: Vector2, color: Color) void {
        // 只检查原始字形。按缩放后尺寸或透明度剔除顶点会使缓存的顶点偏移失效。
        if (glyph.rect.size.x <= 0 or glyph.rect.size.y <= 0) return;
        const drawPos = self.start.add(pos);
        const charPos = drawPos.add(glyph.rect.min.mul(self.scale));
        batch.drawImage(glyph.image, charPos, .{
            .size = glyph.rect.size.mul(self.scale),
            .color = color,
            .snap = self.snap,
        });
    }

    fn alignLine(self: *const Layouter, start: u32, width: f32) u32 {
        const anchor = self.option.anchor orelse return start;
        if (anchor.x == 0) return start;
        const end = batch.vertexCount();
        const x = (self.area.x - width) * anchor.x;
        if (start < end and x != 0) {
            batch.modifyVertices(start, end, .{ .offset = .xy(x, 0) });
        }
        return end;
    }

    fn finish(self: *const Layouter, vertexStart: u32, size: Vector2) void {
        if (batch.vertexCount() == vertexStart) return;
        if (self.option.anchor) |anchor| {
            var offset = self.area.sub(size).mul(anchor);
            if (size.y != self.height) offset.x = 0;
            batch.modifyVertices(vertexStart, null, .{ .offset = offset });
        }
        if (self.option.radian != 0) {
            const anchor = self.option.anchor orelse Vector2.zero;
            const origin = self.start.add(self.area.mul(anchor));
            graphics.vertex.rotateGlyphs(vertexStart, origin, self.option.radian);
        }
        if (self.option.shadow) |shadow| {
            const color = shadow.color.scaleAlpha(self.option.color.toFloat().a);
            // 副本保留正文，将前一段改为阴影，避免遮挡正文。
            const end = batch.duplicateVertices(vertexStart);
            batch.modifyVertices(vertexStart, end, .{
                .offset = shadow.offset,
                .color = color,
            });
        }
        graphics.frameTextCount += batch.vertexCount() - vertexStart;
    }
};

/// 各段的水平锚点落在 position.x，从 position.y 向下排列，忽略 anchor.y。
pub fn drawLines(lines: Lines, position: Vector2, option: LinesOption) void {
    if (!isReady()) return;
    var y: f32 = 0;
    for (lines, 0..) |line, i| {
        if (i > 0) y += option.spacing;
        if (line.text.len == 0) continue;
        const style = option.forLine(line);
        const layout = Layouter.init(line.text, position.addY(y), style);
        y += layout.run(true).size.y;
    }
}

/// 按段水平对齐，按测量时的顺序累加高度和间距，只绘制完整行。
pub fn drawLinesIn(lines: Lines, rect: Rect, option: LinesOption) void {
    if (rect.size.x <= 0 or rect.size.y <= 0 or !isReady()) return;
    var y: f32 = 0;
    for (lines, 0..) |line, i| {
        if (i > 0) y += option.spacing;
        if (line.text.len == 0) continue;
        const style = option.forLine(line);
        const layout = Layouter.initIn(line.text, rect, y, style);
        if (!layout.fits(1)) break;
        const result = layout.run(true);
        if (result.next != null) break;
        y += result.size.y;
    }
}

pub fn measure(text: String, option: Option) Vector2 {
    if (text.len == 0 or !isReady()) return .zero;
    const layout = Layouter.init(text, .zero, option);
    return layout.run(false).size;
}

/// 按各段的有效宽度换行，测量完整高度。
pub fn measureLines(lines: Lines, option: LinesOption) Vector2 {
    if (!isReady()) return .zero;
    var size: Vector2 = .zero;
    var y: f32 = 0;
    for (lines, 0..) |line, i| {
        if (i > 0) y += option.spacing;
        const lineSize = measure(line.text, option.forLine(line));
        y += lineSize.y;
        size.x = @max(size.x, lineSize.x);
        size.y = @max(size.y, y);
    }
    return size;
}

pub fn lineHeight(option: Option) f32 {
    return font.lineHeight * (option.scale.y * fontScale);
}

pub fn sizeToScale(size: f32) Vector2 {
    if (!hasMetrics()) return .zero;
    return .all(size / (font.size * fontScale));
}

/// 按 Option.count 的规则统计全文码点数，不计换行符 '\n'。
pub fn count(text: String) usize {
    var iterator = Utf8View.initUnchecked(text).iterator();
    var total: usize = 0;
    while (iterator.nextCodepoint()) |code| {
        if (code != '\n') total += 1;
    }
    return total;
}

/// 将单个码点编码为 UTF-8，返回写入的字节数。空间不足或码点非法时返回 null。
pub fn encodeCodepoint(buffer: []u8, cp: u21) ?u3 {
    const size = std.unicode.utf8CodepointSequenceLength(cp) catch return null;
    if (size > buffer.len) return null;
    return std.unicode.utf8Encode(cp, buffer) catch null;
}

/// 将码点序列编码为 UTF-8，返回已写入的切片。
/// buffer 必须容纳完整结果，每个码点最多占 4 字节。
pub fn encodeUtf8(buffer: []u8, unicode: []const u21) []u8 {
    var len: usize = 0;
    for (unicode) |code| {
        len += std.unicode.utf8Encode(code, buffer[len..]) //
            catch std.debug.panic("illegal unicode: {}", .{code});
    }
    return buffer[0..len];
}

pub fn nextIndex(str: []const u8, index: usize) usize {
    const next = std.unicode.utf8ByteSequenceLength(str[index]);
    return index + (next catch unreachable);
}

// 位图和 MSDF 共用的字体描述，所有字体模式均可读写。
const StaticFont = struct {
    pub const Font = struct {
        name: []const u8, // 生成源记录的字体名称。
        size: f32,
        lineHeight: f32,
        imageSize: Vector2,
        images: []const [:0]const u8,
        pages: []const Page,
    };

    pub const Page = struct { min: u32, max: u32, chars: []const Char };
    pub const Char = struct { id: u32, rect: Rect, offset: Vector2, advance: f32 };
};

// 预生成字体直接借用有序数组，不建立运行时哈希索引。
pub const static = if (options.font == .static) struct {
    // 普通位图字体的初始化配置。
    pub const InitOption = struct {
        filter: graphics.Filter = .nearest, // 位图字体的采样方式。
        size: ?f32 = null, // 默认显示字号，为 null 时使用生成字号。
    };

    // MSDF 字体的初始化配置，采样固定为线性。
    pub const MsdfOption = struct { size: ?f32 = null };

    pub const Font = StaticFont.Font;
    pub const Page = StaticFont.Page;
    pub const Char = StaticFont.Char;
    const Entry = struct { page: usize, char: *const Char };

    var size: f32 = undefined;
    var lineHeight: f32 = 0;
    var pages: []const Page = &.{};
    var images: [8]Image = undefined;
    var invalidGlyph: Entry = undefined;
    var ascii: [128]Glyph = undefined;

    // 仅异步加载时持有解码后的名称、图片路径和字形数组。
    var arena: ?std.heap.ArenaAllocator = null;
    var loadOption: union(enum) { bitmap: InitOption, msdf: MsdfOption } = undefined;

    /// 异步加载位图字体描述并初始化，描述数据由引擎持有。
    pub fn loadBitmap(path: []const u8, opt: InitOption) void {
        doLoad(path, .{ .bitmap = opt });
    }

    /// 异步加载 MSDF 字体描述并初始化，描述数据由引擎持有。
    pub fn loadMsdf(path: []const u8, opt: MsdfOption) void {
        doLoad(path, .{ .msdf = opt });
    }

    fn doLoad(path: []const u8, opt: @TypeOf(loadOption)) void {
        std.debug.assert(arena == null);
        std.debug.assert(!isReady());
        arena = .init(gpa);
        loadOption = opt;
        fetch.loadFile(path, 0, loaded);
    }

    fn loaded(_: u64, bytes: []const u8) void {
        const bin = @import("internal/bin.zig");
        const allocator = arena.?.allocator();
        const decoded = bin.decode(bytes, Font, allocator) catch |err| {
            std.debug.panic("font decode failed: {}", .{err});
        };
        switch (loadOption) {
            .bitmap => |opt| initBitmap(decoded, opt),
            .msdf => |opt| initMsdf(decoded, opt),
        }
    }

    /// 借用位图字体描述，名称和字形数据在字体使用期间须保持有效。
    /// 预加载时，同一字体的所有页必须共用一个纹理视图。
    pub fn initBitmap(zon: static.Font, option: InitOption) void {
        std.debug.assert(pages.len == 0);
        std.debug.assert(zon.images.len > 0);
        std.debug.assert(zon.images.len == zon.pages.len);
        std.debug.assert(zon.images.len <= images.len);
        static.size, static.lineHeight = .{ zon.size, zon.lineHeight };
        pages = zon.pages;

        if (assets.getImageById(fetch.id(zon.images[0])) == null) {
            _ = graphics.atlas.load(.{
                .imagePaths = zon.images,
                .size = zon.imageSize,
                .images = &.{},
                .filter = option.filter,
            });
        }

        for (zon.images, 0..) |path, i| {
            const image = assets.getImageById(fetch.id(path)).?;
            images[i] = image.withFilter(option.filter);
            std.debug.assert(images[i].view.id == images[0].view.id);
        }
        invalidGlyph = searchGlyph('?').?;
        for (&ascii, 0..) |*glyph, i| glyph.* = buildGlyph(@intCast(i));
        fontScale = (option.size orelse zon.size) / zon.size;
        var glyphCount: usize = 0; // 静态字库的字形数量和容量相同。
        for (zon.pages) |page| glyphCount += page.chars.len;
        fontStats = .{
            .name = zon.name,
            .size = zon.size * fontScale,
            .count = glyphCount,
            .capacity = glyphCount,
        };
    }

    /// 借用 MSDF 字体描述，生命周期与 initBitmap 相同，固定使用线性采样。
    pub fn initMsdf(zon: static.Font, option: MsdfOption) void {
        const shader = @import("shader");

        static.initBitmap(zon, .{ .filter = .linear, .size = option.size });
        const desc = shader.msdfShaderDesc(sk.gfx.queryBackend());
        const alphaState = graphics.Blend.alpha.state();
        const pipeline = graphics.createPipeline(desc, alphaState);
        graphics.setViewPipeline(images[0].view, pipeline);
    }

    // ASCII 直接查表，其余码位按页二分查找，缺字使用预生成的问号。
    fn findGlyph(code: u32) Glyph {
        if (code < ascii.len) return ascii[code];
        return buildGlyph(code);
    }

    fn buildGlyph(code: u32) Glyph {
        const entry = searchGlyph(code) orelse invalidGlyph;
        const char = entry.char;
        return .{
            .image = images[entry.page].sub(char.rect),
            .rect = .init(char.offset, char.rect.size),
            .advance = char.advance,
        };
    }

    // 字符记录一直借用原数组，检索不分配内存。
    fn searchGlyph(code: u32) ?Entry {
        for (pages, 0..) |page, i| {
            if (code < page.min or code > page.max) continue;
            const index = std.sort.binarySearch(Char, page.chars, code, struct {
                fn compare(a: u32, b: Char) std.math.Order {
                    return std.math.order(a, b.id);
                }
            }.compare);
            if (index) |c| return .{ .page = i, .char = &page.chars[c] };
            // 各页码位范围可能重叠，未找到时继续检查后续页。
        }
        return null;
    }
} else StaticFont;

pub const system = if (options.font == .system) struct {
    pub const Option = struct {
        family: [:0]const u8 = "sans-serif",
        weight: platform.font.Weight = .normal,
        size: f32 = 18, // 排版使用的逻辑字号。
        pixelScale: ?f32 = null, // 字形生成倍率，默认跟随游戏画面的缩放。
        resizeDelay: f32 = 0.4, // 目标像素字号稳定后等待多少秒再重建缓存。
    };

    // 持有平台返回的 UTF-8 字体名称，未取得名称时使用请求的字体族。
    var nameBuffer: [1024]u8 = undefined;

    /// 打开系统字体并读取度量，首次查询各字形时再生成像素。
    /// atlas.layer 为首个可写层。共享图集时传入 graphics.writableImage(image)。
    pub fn init(atlas: Image, config: system.Option) void {
        std.debug.assert(!DynamicFont.atlasImage.isValid());
        const len = platform.backend.font.open(.{
            .family = config.family,
            .weight = config.weight,
            .size = config.size,
        }, &nameBuffer);
        fontStats.name = if (len > 0) nameBuffer[0..len] else config.family;
        DynamicFont.init(atlas, config);
    }
} else struct {};

pub const custom = if (options.font == .custom) struct {
    pub const Buffer = platform.font.Buffer;
    pub const Metrics = platform.font.Metrics;
    /// 偏移和前进距离均以当前生成字号下的像素为单位。
    pub const Char = struct {
        offset: Vector2 = .zero, // 左上角相对基线的位置，向下为正。
        advance: f32,
    };

    pub const Source = struct {
        ptr: *anyopaque,
        vtable: *const VTable,

        pub const VTable = struct {
            /// 输入字号和返回的度量均使用像素单位。
            resize: *const fn (*anyopaque, f32) Metrics,
            /// 用 buffer.resize 指定尺寸，再写入像素。空字形只需返回前进距离。
            /// 可用 buffer.alpha 或 buffer.rgba 写入像素。
            /// 直接写入 data 时须使用预乘 RGBA8，四周保留一像素透明边框。
            rasterize: *const fn (*anyopaque, u32, *Buffer) Char,
        };
    };

    pub const Option = struct {
        name: []const u8 = "",
        size: f32 = 18, // 排版使用的逻辑字号。
        pixelScale: ?f32 = null, // 字形生成倍率，默认跟随游戏画面的缩放。
        resizeDelay: f32 = 0.4, // 目标像素字号稳定后等待多少秒再重建缓存。
    };

    var source: Source = undefined;

    /// 借用字体实例和名称，窗口在每帧开始时自动更新字号，游戏在清理回调中释放。
    /// 回调只在主线程执行。共享图集时传入 graphics.writableImage(image) 指定首个可写层。
    pub fn init(atlas: Image, src: Source, config: custom.Option) void {
        std.debug.assert(!DynamicFont.atlasImage.isValid());
        source = src;
        fontStats.name = config.name;
        DynamicFont.init(atlas, config);
    }

    fn resize(pixelSize: f32) Metrics {
        return source.vtable.resize(source.ptr, pixelSize);
    }

    fn pixels(code: u32, out: *Buffer) platform.font.Char {
        out.width = 0;
        out.height = 0;
        const char = source.vtable.rasterize(source.ptr, code, out);
        const size = Vector2.xy(@floatFromInt(out.width), @floatFromInt(out.height));
        return .{ .rect = .init(char.offset, size), .advance = char.advance };
    }
} else struct {};

// 系统字体和自定义字体共用缩放、字形缓存和图集装箱逻辑。
const DynamicFont = struct {
    const isSystem = options.font == .system;
    const backend = if (isSystem) platform.backend.font else custom;
    const Config = if (isSystem) system.Option else custom.Option;

    var option: Config = undefined;
    var pending: ?struct { size: f32, wait: f32 } = null;
    var metrics: platform.font.Metrics = undefined;
    var size: f32 = undefined;
    var lineHeight: f32 = 0;
    var atlasImage: Image = .empty;
    var cache: std.AutoHashMapUnmanaged(u32, Glyph) = .empty;
    var cacheFrame: u64 = 0;
    var full: bool = false;
    var version: u64 = 0;
    var buffer: platform.font.Buffer = .{ .allocator = undefined };
    var layer: i32 = 0;
    var x: i32 = 1;
    var y: i32 = 1;
    var rowHeight: i32 = 0;

    fn init(atlas: Image, config: Config) void {
        std.debug.assert(atlas.isValid());
        std.debug.assert(config.size >= 1 and config.size <= 256);
        std.debug.assert(config.resizeDelay >= 0);
        if (config.pixelScale) |scale| std.debug.assert(scale > 0);
        buffer.allocator = gpa;
        atlasImage = atlas;
        option = config;
        size = config.size;
        resize(targetSize());
    }

    fn updateSize(delta: f32) void {
        std.debug.assert(delta >= 0);
        const target = targetSize();
        if (target != fontStats.size) {
            if (pending == null or pending.?.size != target) {
                pending = .{ .size = target, .wait = option.resizeDelay };
            } else pending.?.wait -= delta;
            if (pending.?.wait > 0) return;
            resize(target);
        }
        pending = null;
    }

    // 生成字号不低于逻辑字号，倍率不超过 1 时复用同一套字形。
    fn targetSize() f32 {
        const scale = option.pixelScale orelse camera.pixel.maxScale();
        return std.math.clamp(size * scale, size, 256);
    }

    // 重建字形缓存和装箱位置，保留已分配的内存。
    fn resize(pixelSize: f32) void {
        std.debug.assert(pixelSize >= 1 and pixelSize <= 256);
        metrics = backend.resize(pixelSize);
        DynamicFont.lineHeight = metrics.height * size / pixelSize;
        // 按字号和两侧边框预留像素缓冲，遇到更大的字形时再扩容。
        const cell: usize = @intFromFloat(@ceil(pixelSize) + 2);
        _ = buffer.reserve(cell * cell * 4);
        fontStats.size = pixelSize;
        fontStats.capacity = estimateGlyphCount(cell);
        clearCache();
    }

    fn clearCache() void {
        cacheFrame = platform.frameCount();
        full = false;
        version +%= 1;
        layer = atlasImage.layer;
        x, y, rowHeight = .{ 1, 1, 0 };
        cache.clearRetainingCapacity();
        fontStats.count = 0;
    }

    fn findGlyph(code: u32) Glyph {
        if (cache.get(code)) |item| return item;
        const char = backend.pixels(code, &buffer);
        // 图集保留实际像素，排版用的偏移、尺寸和前进距离换算为逻辑单位。
        const factor = size / fontStats.size;
        const advance = char.advance * factor;
        const image = packImage(buffer.data, char.rect.size) orelse
            return .{ .image = .empty, .rect = .zero, .advance = advance };
        const item = Glyph{
            .image = image,
            .rect = .{
                .min = char.rect.min.addY(metrics.ascent).scale(factor),
                .size = char.rect.size.scale(factor),
            },
            .advance = advance,
        };
        cache.put(gpa, code, item) catch core.oom();
        fontStats.count = cache.count();
        return item;
    }

    // 按字号加两像素边框估算方格容量，只在缓存重建时计算。
    fn estimateGlyphCount(cell: usize) usize {
        const texture = sk.gfx.queryViewImage(atlasImage.view);
        const width: usize = @intCast(sk.gfx.queryImageWidth(texture));
        const height: usize = @intCast(sk.gfx.queryImageHeight(texture));
        const layers = sk.gfx.queryImageNumSlices(texture);
        const slices: usize = @intCast(layers - atlasImage.layer);
        return (width / cell) * (height / cell) * slices;
    }

    // 每个字形包含一像素透明边框，当前层装满后使用下一层。
    fn packImage(pixels: []u8, imageSize: Vector2) ?Image {
        // 空字形只参与排版，不占用图集和上传缓冲。
        if (imageSize.x == 0 or imageSize.y == 0) return .empty;
        std.debug.assert(atlasImage.isValid());

        const width: i32 = @intFromFloat(imageSize.x);
        const height: i32 = @intFromFloat(imageSize.y);
        const texture = sk.gfx.queryViewImage(atlasImage.view);
        const atlasWidth = sk.gfx.queryImageWidth(texture);
        const atlasHeight = sk.gfx.queryImageHeight(texture);
        const w = width + 2;
        const h = height + 2;
        if (w > atlasWidth or h > atlasHeight) @panic("glyph exceeds atlas size");
        if (full) return null;
        if (x + width + 1 > atlasWidth) {
            x = 1;
            y += rowHeight + 2;
            rowHeight = 0;
        }
        if (y + height + 1 > atlasHeight) {
            if (layer + 1 == sk.gfx.queryImageNumSlices(texture)) {
                if (cacheFrame == platform.frameCount())
                    @panic("font atlas cannot hold all glyphs in one frame");
                // 本帧已提交的顶点仍引用旧字形，下一帧再复用图集。
                full = true;
                return null;
            }
            layer += 1;
            x, y = .{ 1, 1 };
            rowHeight = 0;
        }

        const image = Image{
            .view = atlasImage.view,
            .layer = @intCast(layer),
            .filter = atlasImage.filter,
            .offset = .xy(@floatFromInt(x), @floatFromInt(y)),
            .size = imageSize,
        };

        const len: usize = @intCast(w * h * 4);
        graphics.upload.image(
            .{ .image = texture, .x = x - 1, .y = y - 1, .slice = layer },
            .{ .width = w, .height = h, .num_slices = 1 },
            pixels[0..len],
        );
        x += w;
        rowHeight = @max(rowHeight, height);
        return image;
    }
};
