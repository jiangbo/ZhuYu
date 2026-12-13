//! 图集合并。
const std = @import("std");
const core = @import("core.zig");
const zhuOptions = @import("zhu_options");
const packing = @import("packing.zig");

const Build = std.Build;
const Dependency = Build.Dependency;

// 清单优先，include 和 exclude 只筛选清单之外的文件。
pub const Options = struct {
    input: []const u8 = "raw-assets",
    /// 相对于项目的 ZON 清单。每项以 path 指定 input 下的文件，用 / 分隔。
    /// 整图名称默认为 path，可用 name 重命名。regions 按名称和像素矩形打包子图。
    manifest: ?[]const u8 = null,
    /// 额外扫描的路径，格式同 exclude。为空时，有清单只打包清单，无清单扫描整个 input。
    include: []const []const u8 = &.{},
    exclude: []const []const u8 = &.{}, // 相对于 input；文件精确匹配，目录以 / 结尾。
    images: []const u8 = "atlas", // 相对于 assets 的专用输出目录，生成前清空。
    output: []const u8 = "src/zon/atlas.zon",
    maxSize: u32 = 1024,
    filter: Filter = .nearest,
    pages: u8 = 0, // 图集末尾预留的可写层数。
    fixed: bool = false, // 固定输出 maxSize × maxSize，关闭时自动确定页尺寸。
    font: ?[]const u8 = null, // 指定字体 ZON 路径时将字体图片合入图集。
    pngquant: ?Pngquant = null, // 开启有损索引色压缩，系统需安装 pngquant。
    name: []const u8 = "atlas", // 同一项目可注册多组资源转换。
};

pub const Filter = enum { nearest, linear };
pub const Pngquant = core.Pngquant;

// 图集工具复用引擎 PNG 读写，不引入第三方图片库。
pub fn addStep(b: *Build, dep: *Dependency, options: Options) void {
    if (options.pngquant) |q| q.validate() catch |err| {
        std.debug.panic("atlas step {s}: pngquant: {s}", .{
            options.name, @errorName(err),
        });
    };
    const config = b.addOptions();
    const input = b.root.joinString(b.allocator, options.input) catch
        @panic("out of memory");
    config.addOption([]const u8, "input", input);
    config.addOption(?[]const u8, "manifest", options.manifest);
    config.addOption([]const []const u8, "include", options.include);
    config.addOption([]const []const u8, "exclude", options.exclude);
    config.addOption([]const u8, "images", options.images);
    config.addOption([]const u8, "output", options.output);
    config.addOption(u32, "max_size", options.maxSize);
    config.addOption(Filter, "filter", options.filter);
    config.addOption(u8, "pages", options.pages);
    config.addOption(bool, "fixed", options.fixed);
    config.addOption(?[]const u8, "font", options.font);
    config.addOption(bool, "pngquant", options.pngquant != null);
    const quant = options.pngquant orelse Pngquant{};
    config.addOption(u16, "colors", quant.colors);
    config.addOption(bool, "dither", quant.dither);
    config.addOption(?u8, "quality_min", if (quant.quality) |q| q.min else null);
    config.addOption(?u8, "quality_max", if (quant.quality) |q| q.max else null);

    const tool = b.addExecutable(.{
        .name = "zhuyu-atlas",
        .root_module = b.createModule(.{
            .root_source_file = dep.path("tools/atlas.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    tool.root_module.addOptions("options", config);
    tool.root_module.addImport("zhu_options", dep.module("zhu_options"));
    core.addImageImport(dep, tool.root_module);

    const run = b.addRunArtifact(tool);
    run.setCwd(b.path("."));

    // 每次显式生成时重新扫描目录，包含新增和删除的 PNG。
    run.has_side_effects = true;
    b.step(options.name, "Generate image atlas").dependOn(&run.step);
}

const Vec2 = struct { x: u32, y: u32 };
const Trim = struct {
    min: Vec2 = .{ .x = 0, .y = 0 },
    max: Vec2 = .{ .x = 0, .y = 0 },
};
const View = struct { id: u32 };
const Image = struct {
    view: View,
    layer: u32,
    offset: Vec2,
    size: Vec2,
    trim: Trim = .{},
};
const Atlas = struct {
    imagePaths: []const []const u8,
    size: Vec2,
    images: []const Image,
    names: []const []const u8,
    filter: Filter,
    pages: u8,
};

// 只读取字体图片及尺寸，字形数据仍由字体描述管理。
const Font = struct {
    imageSize: struct { x: f32, y: f32 },
    images: []const []const u8,
};

const Rect = core.ImageRect;

const Source = struct {
    name: []const u8,
    id: u32,
    image: core.PngImage,
    rect: Rect,
    trim: Trim = .{},

    // 同一张原图的所有区域共享像素，行跨度仍由原图宽度决定。
    fn row(self: Source, y: usize) []const u8 {
        const start = ((self.rect.y + y) * self.image.width + self.rect.x) * 4;
        return self.image.pixels[start..][0 .. @as(usize, self.rect.w) * 4];
    }

    fn pixelSize(self: Source) Vec2 {
        return .{
            .x = self.rect.w - self.trim.min.x - self.trim.max.x,
            .y = self.rect.h - self.trim.min.y - self.trim.max.y,
        };
    }
};

// 在区域内部保留一像素透明边缘，维持线性采样时的过渡。
fn findTrim(source: Source, maxSize: u32) Trim {
    const rect = source.rect;
    var min = Vec2{ .x = rect.w, .y = rect.h };
    var max = min;
    for (0..rect.h) |y| {
        const row = source.row(y);
        for (0..rect.w) |x| {
            if (row[x * 4 + 3] == 0) continue;
            const px: u32 = @intCast(x);
            const py: u32 = @intCast(y);
            min.x = @min(min.x, px);
            min.y = @min(min.y, py);
            max.x = @min(max.x, rect.w - px - 1);
            max.y = @min(max.y, rect.h - py - 1);
        }
    }
    // 全透明图片保留逻辑尺寸，像素尺寸为零。
    if (min.x == rect.w) return .{ .min = min };
    keepBorder(rect.w, maxSize, &min.x, &max.x);
    keepBorder(rect.h, maxSize, &min.y, &max.y);
    return .{ .min = min, .max = max };
}

fn keepBorder(size: u32, maxSize: u32, start: *u32, end: *u32) void {
    start.* -|= 1;
    end.* -|= 1;
    // 距满页仅差一像素时，两侧扩边放不下，保留原图像素贴满整页。
    const span = size - start.* - end.*;
    if (span + 1 == maxSize and size >= maxSize) {
        if (start.* > 0) start.* -= 1 else end.* -= 1;
    }
}

const Scan = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    maxSize: u32,
    sources: std.ArrayListUnmanaged(Source) = .empty,
    ids: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,

    fn decode(self: *Scan, dir: std.Io.Dir, path: []const u8) !core.PngImage {
        return core.decodePng(self.io, self.gpa, dir, path) catch |err| {
            std.log.err("decode PNG {s}: {s}", .{ path, @errorName(err) });
            return err;
        };
    }

    fn add(self: *Scan, name: []const u8, image: core.PngImage, area: ?Rect) !void {
        if (name.len == 0 or std.mem.findScalar(u8, name, 0) != null) {
            std.log.err("invalid atlas name: {s}", .{name});
            return error.InvalidImageName;
        }
        const id = std.hash.Fnv1a_32.hash(name);
        const result = try self.ids.getOrPut(self.gpa, id);
        if (result.found_existing) {
            const previous = result.value_ptr.*;
            std.log.err("asset hash conflict: {s}, {s} ({x})", .{ previous, name, id });
            return error.AssetHashConflict;
        }
        result.value_ptr.* = name;
        const rect = area orelse Rect{
            .x = 0,
            .y = 0,
            .w = image.width,
            .h = image.height,
        };
        if (rect.w == 0 or rect.h == 0 or rect.w > image.width -| rect.x or
            rect.h > image.height -| rect.y)
        {
            std.log.err("invalid region {s}: {any} in {}x{}", .{
                name, rect, image.width, image.height,
            });
            return error.InvalidRegion;
        }
        var source = Source{ .name = name, .id = id, .image = image, .rect = rect };
        if (zhuOptions.trim) source.trim = findTrim(source, self.maxSize);
        try self.sources.append(self.gpa, source);
    }
};

// 构建配置直接传入目录与输出位置，不经过工具命令行。
pub fn main(init: std.process.Init) !void {
    const config = @import("options");
    try buildAtlas(init.io, init.arena.allocator(), .{
        .input = config.input,
        .manifest = config.manifest,
        .include = config.include,
        .exclude = config.exclude,
        .images = config.images,
        .output = config.output,
        .maxSize = config.max_size,
        .fixed = config.fixed,
        .filter = @field(Filter, @tagName(config.filter)),
        .pages = config.pages,
        .font = config.font,
        .pngquant = if (config.pngquant) .{
            .colors = config.colors,
            .quality = if (config.quality_min) |min| .{
                .min = min,
                .max = config.quality_max.?,
            } else null,
            .dither = config.dither,
        } else null,
    });
}

// 扫描源目录、装箱并生成引擎图集描述。
fn buildAtlas(io: std.Io, gpa: std.mem.Allocator, options: Options) !void {
    const cwd = std.Io.Dir.cwd();
    var input = try cwd.openDir(io, options.input, .{ .iterate = true });
    defer input.close(io);
    const outputPath = try std.fs.path.join(gpa, &.{ "assets", options.images });
    if (std.fs.path.dirname(options.output)) |dir| {
        try cwd.createDirPath(io, dir);
    }

    var scan = Scan{
        .io = io,
        .gpa = gpa,
        .maxSize = options.maxSize,
    };
    try scanFiles(&scan, input, options);
    if (scan.sources.items.len == 0) {
        std.log.err("no PNG files found in {s}", .{options.input});
        return error.NoPngFiles;
    }

    std.mem.sortUnstable(Source, scan.sources.items, {}, struct {
        fn lessThan(_: void, a: Source, b: Source) bool {
            return a.id < b.id;
        }
    }.lessThan);

    const items = try gpa.alloc(packing.PackItem, scan.sources.items.len);
    for (items, scan.sources.items) |*item, source| {
        const size = source.pixelSize();
        item.* = .{ .path = source.name, .width = size.x, .height = size.y };
    }

    const layout = packing.pack(gpa, items, .{
        .maxSize = options.maxSize,
        .fixed = options.fixed,
    }) catch |err| {
        if (err == error.ImageTooLarge) {
            const limit = options.maxSize -| 2;
            for (items) |item| {
                const badW = item.width > limit and item.width != options.maxSize;
                const badH = item.height > limit and item.height != options.maxSize;
                if (badW or badH) {
                    std.log.err("image too large: {s} ({}x{}, max {} or {})", .{
                        item.path, item.width, item.height, limit, options.maxSize,
                    });
                }
            }
        } else if (err == error.InvalidMaxSize) {
            std.log.err("atlas maxSize must be >= 3, got {}", .{options.maxSize});
        }
        return err;
    };
    defer layout.deinit(gpa);
    try writeAtlas(io, gpa, .{
        .directory = outputPath,
        .options = options,
        .sources = scan.sources.items,
        .layout = layout,
    });
}

fn scanFiles(scan: *Scan, dir: std.Io.Dir, options: Options) !void {
    const io = scan.io;
    const gpa = scan.gpa;
    var listed: core.Manifest = .empty;
    if (options.manifest) |file| {
        listed = try core.readManifest(io, gpa, file);
        var it = listed.valueIterator();
        while (it.next()) |entry| {
            const path = entry.path;
            const image = try scan.decode(dir, path);
            if (entry.regions) |regions| {
                for (regions) |region| {
                    try scan.add(region.name, image, region.rect);
                }
            } else {
                try scan.add(entry.name orelse path, image, null);
            }
        }
        if (options.include.len == 0) return;
    }
    const rules = core.PathRules.init(options.include, options.exclude);
    var walker = try rules.walk(dir, gpa);
    defer walker.deinit(io);
    while (try walker.next(io)) |entry| {
        if (!std.ascii.endsWithIgnoreCase(entry.basename, ".png")) continue;
        const path = try core.resourcePath(gpa, entry.path);
        if (listed.contains(path)) continue;
        try scan.add(path, try scan.decode(dir, path), null);
    }
}

// 两种输出共用本次装箱结果。
const AtlasOutput = struct {
    directory: []const u8,
    options: Options,
    sources: []const Source,
    layout: packing.Layout,
};

// 图集图片使用内容哈希命名，全部写入后再写 ZON 描述。
fn writeAtlas(io: std.Io, gpa: std.mem.Allocator, output: AtlasOutput) !void {
    const sources = output.sources;
    const layout = output.layout;
    const cwd = std.Io.Dir.cwd();
    var fontImages: []const []const u8 = &.{};
    if (output.options.font) |path| {
        const font = try core.readZon(Font, io, gpa, path, true);
        // 字体图片直接作为数组层，必须与装箱后的实际页尺寸相同。
        const size = font.imageSize;
        if (size.x != @as(f32, @floatFromInt(layout.width)) or
            size.y != @as(f32, @floatFromInt(layout.height)))
        {
            std.log.err("font {s}: size {d}x{d}, atlas size {}x{}", .{
                path, size.x, size.y, layout.width, layout.height,
            });
            return error.FontSizeMismatch;
        }
        fontImages = font.images;
    }

    // PNG 优化工具在输出目录内使用临时文件。
    const directory = output.directory;
    try cwd.createDirPath(io, directory);
    const pixelCount = std.math.mul(
        usize,
        layout.width,
        layout.height,
    ) catch return error.ImageTooLarge;
    const byteCount = std.math.mul(usize, pixelCount, 4) catch
        return error.ImageTooLarge;

    const pages = try gpa.alloc([]u8, layout.pageCount);
    for (pages) |*page| {
        page.* = try gpa.alloc(u8, byteCount);
        @memset(page.*, 0);
    }

    const images = try gpa.alloc(Image, sources.len);
    const names = try gpa.alloc([]const u8, sources.len);
    for (sources, layout.placements, 0..) |source, placement, i| {
        const page = Page{
            .pixels = pages[placement.page],
            .width = layout.width,
            .height = layout.height,
        };
        names[i] = source.name;
        images[i] = .{
            .view = .{ .id = source.id },
            .layer = placement.page,
            .offset = copyExtruded(page, source, placement),
            .size = .{ .x = source.rect.w, .y = source.rect.h },
            .trim = source.trim,
        };
    }

    const paths = try gpa.alloc([]const u8, pages.len + fontImages.len);
    const layerByPage = try gpa.alloc(u32, pages.len);
    var layerByPath: std.StringHashMapUnmanaged(u32) = .empty;
    defer layerByPath.deinit(gpa);
    var pageCount: u32 = 0;
    var useOxipng = true;
    for (pages, 0..) |pixels, index| {
        if (output.options.pngquant == null) core.premultiply(pixels);
        var bytes = try core.encodePng(gpa, .{
            .pixels = pixels,
            .width = layout.width,
            .height = layout.height,
        }, false);
        if (output.options.pngquant) |q| {
            bytes = try core.quantizePng(io, gpa, directory, bytes, q);
            try core.premultiplyPalette(bytes);
        }
        if (useOxipng) {
            if (try core.optimizePng(io, gpa, directory, bytes, .{})) |optimized| {
                std.log.info("oxipng page {}: {} -> {} bytes, saved {} bytes", .{
                    index, bytes.len, optimized.len, bytes.len -| optimized.len,
                });
                bytes = optimized;
            } else {
                std.log.info("oxipng not found, skipping PNG optimization", .{});
                useOxipng = false;
            }
        }
        // 最终文件内容相同时保持名称不变。
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        const hash = std.fmt.bytesToHex(digest[0..8].*, .lower);
        const name = try std.fmt.allocPrint(gpa, "{s}.png", .{hash});
        const resource = try std.fs.path.join(gpa, &.{ output.options.images, name });
        std.mem.replaceScalar(u8, resource, '\\', '/');
        const entry = try layerByPath.getOrPut(gpa, resource);
        if (entry.found_existing) {
            const layer = entry.value_ptr.*;
            if (!std.mem.eql(u8, pages[layer], bytes)) {
                std.log.err("atlas page hash conflict: {s}", .{resource});
                return error.DuplicateAtlasPage;
            }
            layerByPage[index] = layer;
            continue;
        }
        // 按首次出现的顺序保留页，同内容的装箱页指向同一层。
        entry.value_ptr.* = pageCount;
        layerByPage[index] = pageCount;
        paths[pageCount] = resource;
        pages[pageCount] = bytes;
        pageCount += 1;
    }

    const layerCount = pageCount + fontImages.len;
    const total = layerCount + output.options.pages;
    if (total > 256) {
        std.log.err("atlas needs {} layers, limit 256", .{total});
        return error.AtlasLayerLimitExceeded;
    }
    // 追加原字体图片路径，保持字体页顺序。
    for (fontImages, pageCount..) |path, layer| {
        const entry = try layerByPath.getOrPut(gpa, path);
        if (entry.found_existing) {
            const first = entry.value_ptr.*;
            const conflict = .{ first, layer, path };
            std.log.err("atlas pages {} and {} share path {s}", conflict);
            return error.DuplicateAtlasPage;
        }
        entry.value_ptr.* = @intCast(layer);
        paths[layer] = path;
    }

    // 页路径校验通过后再重建独占目录，移除旧页面。
    try cwd.deleteTree(io, directory);
    try cwd.createDirPath(io, directory);
    for (pages[0..pageCount], paths[0..pageCount]) |bytes, resource| {
        const name = std.fs.path.basename(resource);
        const path = try std.fs.path.join(gpa, &.{ directory, name });
        try cwd.writeFile(io, .{ .sub_path = path, .data = bytes });
        std.log.info("atlas image {s}: {} bytes", .{ resource, bytes.len });
    }
    for (images) |*image| image.layer = layerByPage[image.layer];
    const atlas = Atlas{
        .imagePaths = paths[0..layerCount],
        .size = .{ .x = layout.width, .y = layout.height },
        .images = images,
        .names = names,
        .filter = output.options.filter,
        .pages = output.options.pages,
    };
    const file = try std.Io.Dir.cwd().createFile(io, output.options.output, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(io, &buffer);
    const format: std.zon.stringify.SerializeOptions = .{
        .emit_default_optional_fields = false,
    };
    try std.zon.stringify.serialize(atlas, format, &writer.interface);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
    std.log.info("atlas description: {s}", .{output.options.output});
    std.log.info("packed {} images into {} page(s), size={}x{}", .{
        sources.len, pageCount, layout.width, layout.height,
    });
}

// 将图片边缘复制到页内的一像素留白。
const Page = struct { pixels: []u8, width: u32, height: u32 };

fn copyExtruded(page: Page, source: Source, placement: packing.Placement) Vec2 {
    // 把源图边缘向外复制一像素，避免线性采样混入透明颜色；贴满整页的轴免扩边。
    const size = source.pixelSize();
    if (size.x == 0) return .{ .x = placement.x, .y = placement.y };
    const width: usize = size.x;
    const height: usize = size.y;
    const padX: u32 = @intFromBool(width != page.width);
    const padY: u32 = @intFromBool(height != page.height);
    const dstWidth = width + padX * 2;
    const dstHeight = height + padY * 2;
    for (0..dstHeight) |dy| {
        const sourceY = @min(dy -| padY, height - 1);
        const y = source.trim.min.y + sourceY;
        const start = @as(usize, source.trim.min.x) * 4;
        const pixels = source.row(y)[start..][0 .. width * 4];
        const destinationY = @as(usize, placement.y) + dy;
        const destinationX: usize = placement.x;
        const destinationStart = (destinationY * page.width + destinationX) * 4;
        const row = page.pixels[destinationStart..][0 .. dstWidth * 4];
        const offsetX = padX * 4;
        @memcpy(row[offsetX..][0..pixels.len], pixels);
        if (padX != 0) {
            @memcpy(row[0..4], pixels[0..4]);
            @memcpy(row[row.len - 4 ..], pixels[pixels.len - 4 ..]);
        }
    }
    return .{ .x = placement.x + padX, .y = placement.y + padY };
}
