const std = @import("std");
const options = @import("options");
const sk = @import("sokol");

const assets = @import("assets.zig");
const core = @import("internal/core.zig");
const math = @import("internal/math.zig");
const graphics = @import("graphics.zig");
const batch = @import("batch.zig");
const camera = @import("camera.zig");

const Image = graphics.Image;
const Vertex = graphics.Vertex;
const Vector2 = math.Vector2;
const Rect = math.Rect;
const Color = graphics.Color;
pub const String = []const u8;

// 编译时选择内部字形查询实现。
const font = switch (options.font) {
    .static => static,
    .system, .custom => assets.font,
};

var fontScale: f32 = 1;

// 文字绘制是否默认对齐字形顶点到目标像素。
pub var snap: bool = false;

pub const Option = struct {
    offset: Vector2 = .zero, // 文字位置偏移
    scale: Vector2 = .one, // 基于默认字号的缩放
    color: Color = .white, // 文字的颜色
    snap: ?bool = null, // null 使用 text 的默认设置。
    max: f32 = std.math.floatMax(f32), // 最大宽度，超过换行
    spacing: f32 = 0, // 文字间的间距
    anchor: ?Vector2 = null, // 锚点
    count: usize = std.math.maxInt(usize), // 显示字符数，换行不计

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

// 数值绘制复用格式化文字的缓冲区。
pub fn drawNumber(number: anytype, pos: Vector2, option: Option) void {
    drawFmt("{d}", .{number}, pos, option);
}

pub fn drawFmt(comptime fmt: String, args: anytype, pos: Vector2, o: Option) void {
    var buffer: [1024]u8 = undefined;
    draw(core.format(&buffer, fmt, args), pos, o);
}

const Utf8View = std.unicode.Utf8View;

// 文字布局不受 option.count 影响，next 是下一页的 UTF-8 字节位置。
pub const Layout = struct {
    size: Vector2 = .zero, // 本次排版尺寸
    count: usize = 0, // 本页字符总数，换行不计。
    next: ?usize = null, // 下一页起点，最后一页为 null。
};

// 绘制文字，宽度超出 option.max 换行，高度不限。
pub fn draw(text: String, position: Vector2, option: Option) void {
    _ = drawAt(text, position, option);
}

// 提交已排版的文字顶点，每个实例计为一个字形。
pub fn drawVertices(image: Image, items: []const Vertex, opt: batch.VertexOption) void {
    if (items.len == 0) return;
    batch.drawVertices(image, items, opt);
    assets.frameTextCount += items.len;
}

// 把文字画进矩形：宽度超出换行，高度超出停止，
// count 控制本页显示进度，返回的 next 始终指向下一页。
pub fn drawIn(text: String, rect: Rect, option: Option) Layout {
    return layout(text, rect.min, rect.size, option, true);
}

// 无高度限制的点对齐绘制：文字的 anchor 点压在 position 上。
fn drawAt(text: String, position: Vector2, option: Option) Vector2 {
    return layout(text, position, null, option, true).size;
}

fn missingMetrics() bool {
    return options.font == .static and static.pages.len == 0;
}

// bounds 是矩形排版的尺寸，点绘制和测量传 null。
fn layout(
    text: String,
    position: Vector2,
    bounds: ?Vector2,
    option: Option,
    comptime render: bool,
) Layout {
    if (text.len == 0 or missingMetrics()) return .{};
    const scale = option.scale.scale(fontScale);
    const height = font.lineHeight * scale.y;
    const widthLimit = if (bounds) |size| @min(size.x, option.max) else option.max;
    const maxHeight = if (bounds) |size| size.y else std.math.floatMax(f32);
    std.debug.assert(height <= maxHeight);

    // offset 只移动最终位置，不参与宽高、分页和 anchor 计算。
    const start = position.add(option.offset);
    const snapGlyphs = option.snap orelse snap;

    var next: ?usize = null;
    var pageCount: usize = 0;
    const vertexStart = if (render) batch.vertexCount() else 0;
    var width: f32, var line: f32 = .{ 0, 1 };
    var maxWidth: f32 = 0;
    var iterator = Utf8View.initUnchecked(text).iterator();
    while (iterator.i < text.len) {
        const offset = iterator.i;
        const code = iterator.nextCodepoint().?;

        if (code == '\n') {
            // 换行导致分页时，页边界已经完成换行，直接消费它。
            if ((line + 1) * height > maxHeight) {
                if (iterator.i < text.len) next = iterator.i;
                break;
            }
            width, line = .{ 0, line + 1 };
            continue;
        }

        // 测量和绘制共用字形度量，字形查询按字体模式分派。
        const glyph = font.findGlyph(code);
        const advance = glyph.advance * scale.x;
        if (width > 0 and width + option.spacing + advance > widthLimit) {
            // 换行后新行的行底超出高度，当前字符留给下一段
            if ((line + 1) * height > maxHeight) {
                next = offset;
                break;
            }
            width, line = .{ 0, line + 1 };
        } else if (width > 0) width += option.spacing;

        const x = width;
        width += advance;
        maxWidth = @max(maxWidth, width);

        pageCount += 1;
        if (!render or pageCount > option.count) continue;

        if (glyph.rect.size.x > 0 and glyph.rect.size.y > 0) {
            const drawPos = start.add(.xy(x, (line - 1) * height));
            const charPos = drawPos.add(glyph.rect.min.mul(scale));
            batch.drawImage(glyph.image, charPos, .{
                .size = glyph.rect.size.mul(scale),
                .color = option.color,
                .snap = snapGlyphs,
            });
            assets.frameTextCount += 1;
        }
    }

    const size = Vector2.xy(maxWidth, line * height);
    if (render) {
        if (option.anchor) |anchor| {
            const area = bounds orelse Vector2.zero;
            batch.offsetVertices(vertexStart, area.sub(size).mul(anchor));
        }
    }
    return .{ .size = size, .count = pageCount, .next = next };
}

pub fn drawLines(lines: Lines, position: Vector2, spacing: f32) void {
    var y: f32 = 0;
    for (lines) |line| {
        const size = drawAt(line.text, position.addY(y), line.option);
        y += size.y + spacing;
    }
}

pub fn measure(text: String, option: Option) Vector2 {
    return layout(text, .zero, null, option, false).size;
}

pub fn measureLines(lines: Lines, spacing: f32) Vector2 {
    if (missingMetrics()) return .zero;
    var size: Vector2 = .zero;
    for (lines, 0..) |line, i| {
        const lineSize = measure(line.text, line.option);
        size.x = @max(size.x, lineSize.x);
        size.y += lineSize.y;
        if (i + 1 < lines.len) size.y += spacing;
    }
    return size;
}

pub fn lineHeight(option: Option) f32 {
    return font.lineHeight * fontScale * option.scale.y;
}

pub fn sizeToScale(size: f32) Vector2 {
    if (missingMetrics()) return .zero;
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
    var ascii: [128]graphics.Glyph = undefined;

    pub const loadBitmap = assets.font.loadBitmap;
    pub const loadMsdf = assets.font.loadMsdf;

    /// 静态字体描述是否已完成加载与初始化。
    pub fn isReady() bool {
        return pages.len > 0;
    }

    // 加载图集，并在初始化时缓存默认显示字号的缩放比例。
    // 预加载时，同一字体的所有页必须共用一个纹理视图。
    pub fn initBitmap(zon: static.Font, option: InitOption) void {
        std.debug.assert(pages.len == 0);
        std.debug.assert(zon.images.len > 0);
        std.debug.assert(zon.images.len == zon.pages.len);
        std.debug.assert(zon.images.len <= images.len);
        static.size, static.lineHeight = .{ zon.size, zon.lineHeight };
        pages = zon.pages;

        if (assets.getImageById(assets.id(zon.images[0])) == null) {
            _ = assets.atlas.load(.{
                .imagePaths = zon.images,
                .size = zon.imageSize,
                .images = &.{},
                .filter = option.filter,
            });
        }

        for (zon.images, 0..) |path, i| {
            const image = assets.getImageById(assets.id(path)).?;
            images[i] = image.withFilter(option.filter);
            std.debug.assert(images[i].view.id == images[0].view.id);
        }
        invalidGlyph = searchGlyph('?').?;
        for (&ascii, 0..) |*glyph, i| glyph.* = buildGlyph(@intCast(i));
        fontScale = (option.size orelse zon.size) / zon.size;
        var glyphCount: usize = 0; // 静态字库的字形数量和容量相同。
        for (zon.pages) |page| glyphCount += page.chars.len;
        assets.fontStats = .{
            .name = zon.name,
            .size = zon.size * fontScale,
            .count = glyphCount,
            .capacity = glyphCount,
        };
    }

    // 加载 MSDF 字体，指定默认显示字号并使用线性采样。
    pub fn initMsdf(zon: static.Font, option: MsdfOption) void {
        const shader = @import("shader");

        static.initBitmap(zon, .{ .filter = .linear, .size = option.size });
        const desc = shader.msdfShaderDesc(sk.gfx.queryBackend());
        const alphaState = graphics.Blend.alpha.state();
        const pipeline = graphics.createPipeline(desc, alphaState);
        assets.gpu.setViewPipeline(images[0].view, pipeline);
    }

    // ASCII 直接查表，其余码位按页二分查找，缺字使用预生成的问号。
    fn findGlyph(code: u32) graphics.Glyph {
        if (code < ascii.len) return ascii[code];
        return buildGlyph(code);
    }

    fn buildGlyph(code: u32) graphics.Glyph {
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

// 系统字体的缩放和字形缓存仅在系统字体模式下更新。
pub const system = if (options.font == .system) struct {
    const platform = @import("internal/platform.zig");

    const backend = platform.backend.font;
    const Buffer = platform.font.Buffer;
    const Metrics = platform.font.Metrics;

    pub const Option = struct {
        family: [:0]const u8 = "sans-serif",
        weight: platform.font.Weight = .normal,
        size: f32 = 18, // 逻辑字号。
        pixelScale: ?f32 = null, // 字形生成比例，为 null 时跟随默认游戏画面。
        resizeDelay: f32 = 0.4, // 目标像素字号稳定后等待多少秒再刷新字形。
    };

    var nameBuffer: [1024]u8 = undefined; // 持有平台查询到的 UTF-8 名称。
    var opened: bool = false; // 系统字体是否已经初始化。
    var option: system.Option = undefined; // 保存初始化配置。
    var pending: ?struct { size: f32, wait: f32 } = null;
    var pixelSize: f32 = 0; // 当前字形生成字号。
    var metrics: Metrics = undefined; // 基线和行高度量。

    // 初始化所选平台的系统字体和度量，不提前生成字形像素。
    // 公共像素缓冲和字形缓存由 assets.font 管理，平台内部内存由平台管理。
    // atlas.layer 为首个字形层，后续层均可写。共享图集时传入 image.writable()。
    pub fn init(atlas: Image, config: system.Option) void {
        std.debug.assert(pixelSize == 0);
        std.debug.assert(config.resizeDelay >= 0);
        if (config.pixelScale) |scale| std.debug.assert(scale > 0);
        // 名称由平台填入；没有取得名称时显示请求的字体族。
        const len = backend.open(.{
            .family = config.family,
            .weight = config.weight,
            .size = config.size,
        }, &nameBuffer);
        opened = true;
        option = config;
        assets.font.init(atlas, config.size, createGlyph);
        assets.fontStats.name = if (len > 0) nameBuffer[0..len] else config.family;
        resize(targetSize());
    }

    /// 每帧在首次测量或绘制文字前调用，delta 为本帧经过的秒数。
    /// 可跳过更新，恢复时读取配置比例或默认游戏画面的当前缩放。
    pub fn update(delta: f32) void {
        std.debug.assert(opened and delta >= 0);
        const size = targetSize();
        if (size != pixelSize) {
            if (pending == null or pending.?.size != size) {
                pending = .{ .size = size, .wait = option.resizeDelay };
            } else pending.?.wait -= delta;

            if (pending.?.wait <= 0) resize(size) else return;
        }
        pending = null;
    }

    fn targetSize() f32 {
        // 生成字号不低于逻辑字号，缩放倍率不超过 1 时复用字形缓存。
        const scale = option.pixelScale orelse camera.pixel.maxScale();
        return @max(option.size, option.size * scale);
    }

    // 像素字号变化后清除旧字形并更新字体度量。
    fn resize(size: f32) void {
        std.debug.assert(size >= 1 and size <= 256);

        // 按字号预留常用容量，实际字形超出时再按需扩容。
        const side = @ceil(size) + 2; // 只有像素缓冲区尺寸需要整数。
        pixelSize = size;
        std.log.info("font size: {d} px", .{pixelSize});
        metrics = backend.resize(pixelSize);
        const height = metrics.height * option.size / pixelSize;
        assets.font.lineHeight = height;
        assets.font.resize(@intFromFloat(side));
        assets.fontStats.size = pixelSize;
    }

    // 释放系统字体，图集和字形缓存由 assets 统一释放。
    pub fn deinit() void {
        std.debug.assert(opened);
        backend.close();
        opened = false;
    }

    // 图集保留实际像素，绘制区域和前进距离归一到逻辑基准字号。
    fn createGlyph(code: u32, buffer: *Buffer) graphics.Glyph {
        std.debug.assert(opened);
        const char = backend.pixels(code, buffer);
        const factor = option.size / pixelSize;
        return .{
            .image = .{ .size = char.rect.size },
            .rect = .{
                .min = char.rect.min.addY(metrics.ascent).scale(factor),
                .size = char.rect.size.scale(factor),
            },
            .advance = char.advance * factor,
        };
    }
} else struct {};
