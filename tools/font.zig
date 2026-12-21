//! 在宿主上将项目自带的可信字体文件生成位图图集。
const std = @import("std");
const core = @import("core.zig");
const packing = @import("packing.zig");

const Build = std.Build;

pub const Format = enum {
    zon,
    bin,
    zlib,

    pub fn fromPath(path: []const u8) !Format {
        const ext = std.fs.path.extension(path);
        if (ext.len == 0) return error.InvalidFontFormat;
        return std.meta.stringToEnum(Format, ext[1..]) orelse error.InvalidFontFormat;
    }
};

pub const Options = struct {
    font: []const u8,
    inputs: []const []const u8 = &.{},
    extra: []const u8 = "", // 扫描文件之外额外收录的 UTF-8 文字。
    all: bool = false,
    size: u16, // 每 em 的像素数。
    maxSize: u32 = 1024,
    fixed: bool = false, // 所有页面使用 maxSize × maxSize。
    antialias: bool = false, // 单色模式按 50% 覆盖率取整。
    ext: bool = true,
    images: ?[]const u8 = "font", // 专用目录，null 表示清单已接管 assets。
    output: []const u8 = core.fontOutput, // .zon、.bin 或 .zlib 后缀决定格式。
    exclude: []const []const u8 = &.{}, // 扫描字符时额外跳过的项目相对文件路径。
    name: ?[]const u8 = "font", // null 时不注册独立命令。
};

pub fn addStep(b: *Build, dep: *Build.Dependency, options: Options) !*Build.Step {
    _ = try Format.fromPath(options.output);
    if (options.size == 0) return error.InvalidFontSize;
    if (options.maxSize < 3 or options.maxSize > 16384) return error.InvalidFontMaxSize;

    const truetype = try dep.builder.dependencyLazy("truetype", .{
        .target = b.graph.host,
        .optimize = .safe,
    });
    const codes = if (options.all)
        try core.readFontChars(b, options.font)
    else
        try core.collectChars(b, dep, options);
    const config = b.fmt("{f}", .{std.zon.fmt(Config{
        .codes = codes,
        .font = options.font,
        .size = options.size,
        .maxSize = options.maxSize,
        .fixed = options.fixed,
        .antialias = options.antialias,
        .images = options.images,
        .ext = options.ext,
        .output = options.output,
    }, .{ .whitespace = false })});
    const configFile = b.addWriteFiles().add("font.zon", config);

    const tool = b.addExecutable(.{
        .name = "zhuyu-font",
        .root_module = b.createModule(.{
            .root_source_file = dep.path("tools/font.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    tool.root_module.addImport("TrueType", truetype.module("TrueType"));
    tool.root_module.addImport("zhu", dep.module("zhu_tool"));
    const run = b.addRunArtifact(tool);
    run.setCwd(b.path("."));
    run.addFileArg(configFile);
    run.has_side_effects = true;
    if (options.name) |name| {
        b.step(name, "Generate bitmap font").dependOn(&run.step);
    }
    return &run.step;
}

const TrueType = @import("TrueType");
const zhu = @import("zhu");
const text = zhu.text.static;
const Dir = std.Io.Dir;

const Config = struct {
    codes: []const u21,
    font: []const u8,
    size: u16,
    maxSize: u32,
    fixed: bool,
    antialias: bool,
    images: ?[]const u8,
    ext: bool,
    output: []const u8,
};

const Glyph = struct {
    char: text.Char,
    alpha: []const u8,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    const config = try core.readZon(Config, io, gpa, args[1], false);
    const bytes = try Dir.cwd().readFileAlloc(io, config.font, gpa, .unlimited);
    const face = TrueType.load(bytes) catch |err| {
        std.log.err("load font {s}: {s}", .{ config.font, @errorName(err) });
        return err;
    };
    if (face.codepointGlyphIndex('?') == .notdef or
        std.mem.indexOfScalar(u21, config.codes, '?') == null)
    {
        std.log.err("{s}: the font needs a '?' fallback glyph", .{config.font});
        return error.MissingFallbackGlyph;
    }

    // TrueType 的像素高度按升部和降部缩放，生成字号按 em 缩放。
    const head = face.table_offsets[@backingInt(TrueType.TableId.head)];
    if (head == 0 or bytes.len -| head < 20) {
        std.log.err("{s}: invalid TrueType head table", .{config.font});
        return error.InvalidFont;
    }
    const units = std.mem.readInt(u16, bytes[head + 18 ..][0..2], .big);
    if (units == 0) {
        std.log.err("{s}: invalid TrueType unitsPerEm (0)", .{config.font});
        return error.InvalidFont;
    }
    const size: f32 = config.size;
    const scale = size / units;
    const metrics = face.verticalMetrics();
    const ascent: f32 = metrics.ascent;
    const height = @as(i32, metrics.ascent) - metrics.descent + metrics.line_gap;
    const baseline = @ceil(ascent * scale);
    const lineHeight = @max(1, @round(@as(f32, @floatFromInt(height)) * scale));

    var glyphs: std.ArrayList(Glyph) = .empty;
    var items: std.ArrayList(packing.PackItem) = .empty;
    var bitmap: std.ArrayList(u8) = .empty;
    defer bitmap.deinit(init.gpa);
    for (config.codes) |code| {
        const id = face.codepointGlyphIndex(code);
        if (id == .notdef) continue;
        const box = face.glyphBitmapBox(id, scale, scale);
        if (@max(box.x1 - box.x0, box.y1 - box.y0) > config.maxSize - 2) {
            std.log.err("font glyph U+{X} does not fit, increase maxSize", .{code});
            return error.FontGlyphTooLarge;
        }

        bitmap.clearRetainingCapacity();
        const raster = try face.glyphBitmap(init.gpa, &bitmap, id, scale, scale);
        if (!config.antialias) {
            for (bitmap.items) |*alpha| alpha.* = if (alpha.* >= 128) 255 else 0;
        }
        const width, const heightPx = .{ raster.width, raster.height };
        const advance: u16 = @bitCast(face.glyphHMetrics(id).advance_width);
        try glyphs.append(gpa, .{
            .char = .{
                .id = code,
                .advance = advance * scale,
                .rect = .{ .min = .zero, .size = .xy(
                    @floatFromInt(width),
                    @floatFromInt(heightPx),
                ) },
                .offset = .xy(
                    @floatFromInt(raster.off_x),
                    baseline + @as(f32, @floatFromInt(raster.off_y)),
                ),
            },
            .alpha = try gpa.dupe(u8, bitmap.items),
        });
        try items.append(gpa, .{
            .path = try std.fmt.allocPrint(gpa, "{X:0>6}", .{code}),
            .width = @max(1, width),
            .height = @max(1, heightPx),
        });
    }

    const layout = try packing.pack(init.gpa, items.items, .{
        .maxSize = config.maxSize,
        .fixed = config.fixed,
    });
    defer layout.deinit(init.gpa);
    const maxPages = 8;
    if (layout.pageCount > maxPages) {
        std.log.err("font needs {} pages, limit is {}; increase maxSize", .{
            layout.pageCount, maxPages,
        });
        return error.TooManyFontPages;
    }
    try writeFont(io, init.gpa, gpa, config, layout, glyphs.items, lineHeight);
}

fn writeFont(
    io: std.Io,
    scratch: std.mem.Allocator,
    gpa: std.mem.Allocator,
    config: Config,
    layout: packing.Layout,
    glyphs: []Glyph,
    lineHeight: f32,
) !void {
    const cwd = Dir.cwd();
    _ = try core.imageDir(io, gpa, config.images);
    if (std.fs.path.dirname(config.output)) |dir| try cwd.createDirPath(io, dir);

    const images = try gpa.alloc([:0]const u8, layout.pageCount);
    const pages = try gpa.alloc(text.Page, layout.pageCount);
    const width: usize = layout.width;
    const pixels = try scratch.alloc(u8, width * layout.height * 4);
    defer scratch.free(pixels);
    for (images, pages, 0..) |*image, *page, index| {
        @memset(pixels, 0);
        var chars: std.ArrayList(text.Char) = .empty;
        for (glyphs, layout.placements) |glyph, place| {
            if (place.page != index) continue;
            const x, const y = .{ place.x + 1, place.y + 1 };
            var char = glyph.char;
            char.rect.min = .xy(@floatFromInt(x), @floatFromInt(y));
            try chars.append(gpa, char);
            const glyphWidth: usize = @intFromFloat(char.rect.size.x);
            for (glyph.alpha, 0..) |alpha, offset| {
                const row = @as(usize, y) + offset / glyphWidth;
                const col = @as(usize, x) + offset % glyphWidth;
                @memset(pixels[(row * width + col) * 4 ..][0..4], alpha);
            }
        }
        const bytes = try core.encodePng(scratch, .{
            .pixels = pixels,
            .width = layout.width,
            .height = layout.height,
        }, !config.antialias);
        defer scratch.free(bytes);
        image.* = try core.writeImage(io, gpa, config.images, config.ext, bytes);

        const entries = chars.items;
        page.* = .{
            .min = entries[0].id,
            .max = entries[entries.len - 1].id,
            .chars = entries,
        };
        std.log.info("font image {s}: {} bytes, {} chars", .{
            image.*, bytes.len, entries.len,
        });
    }

    const file = try cwd.createFile(io, config.output, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var writer = file.writer(io, &buf);
    const font = text.Font{
        .name = std.fs.path.stem(config.font),
        .size = config.size,
        .lineHeight = lineHeight,
        .imageSize = .xy(@floatFromInt(layout.width), @floatFromInt(layout.height)),
        .images = images,
        .pages = pages,
    };
    const out = &writer.interface;
    switch (try Format.fromPath(config.output)) {
        .zon => {
            try std.zon.stringify.serialize(font, .{}, out);
            try out.writeByte('\n');
        },
        .bin => try zhu.bin.encode(out, font),
        .zlib => try zhu.bin.encodeZlib(out, font),
    }
    try out.flush();
    std.log.info("font {s}: {} chars, {} page(s), {}x{}", .{
        config.output, glyphs.len, layout.pageCount, layout.width, layout.height,
    });
}
