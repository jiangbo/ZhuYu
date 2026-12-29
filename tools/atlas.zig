//! 图集合并。
const std = @import("std");
const core = @import("core.zig");
const zhu = @import("zhu");
const zhuOptions = @import("zhu_options");
const packing = @import("packing.zig");

const Build = std.Build;
const Dependency = Build.Dependency;
const reservedName = "ZhuYuReserved";

// 清单优先，include 和 exclude 只筛选清单之外的文件。
pub const Options = struct {
    input: []const u8 = "raw-assets",
    /// 相对于项目的 ZON 清单。每项以 path 指定 input 下的文件，用 / 分隔。
    /// 整图名称默认为 path，可用 name 重命名。regions 按名称和像素矩形打包子图。
    /// 整图或单个区域可指定 grid，以 w、h 为帧尺寸逐行切分。
    manifest: ?[]const u8 = null,
    /// 额外扫描的路径，格式同 exclude。为空时，有清单只打包清单，无清单扫描整个 input。
    include: []const []const u8 = &.{},
    exclude: []const []const u8 = &.{}, // 相对于 input；文件精确匹配，目录以 / 结尾。
    ext: bool = true,
    images: ?[]const u8 = "atlas", // 专用目录，null 表示清单已接管 assets。
    output: []const u8 = "assets/atlas.zon",
    maxSize: u32 = 1024,
    /// 生成名为 ZhuYuCircle 的白色圆图。0 表示关闭，启用时直径至少为 4 像素。
    circle: u16 = 0,
    /// 在图集内保留一块名为 ZhuYuReserved 的透明可写区域。
    reserved: ?core.ImageGrid = null,
    filter: Filter = .nearest,
    pages: u8 = 0, // 图集末尾预留的可写层数。
    fixed: bool = false, // 固定输出 maxSize × maxSize，关闭时自动确定页尺寸。
    font: ?[]const u8 = null, // 指定字体描述路径时将字体图片合入图集。
    pngquant: ?Pngquant = null, // 开启有损索引色压缩，系统需安装 pngquant。
    name: ?[]const u8 = "atlas", // null 时不注册独立命令。
};

pub const Filter = enum { nearest, linear };
pub const Pngquant = core.Pngquant;

// 图集工具复用引擎 PNG 读写，不引入第三方图片库。
pub fn addStep(b: *Build, dep: *Dependency, options: Options) *Build.Step {
    if (options.pngquant) |q| q.validate() catch |err| {
        std.debug.panic("atlas {s}: pngquant: {s}", .{
            options.output, @errorName(err),
        });
    };
    const config = b.addOptions();
    const input = b.root.joinString(b.allocator, options.input) catch
        @panic("out of memory");
    config.addOption([]const u8, "input", input);
    config.addOption(?[]const u8, "manifest", options.manifest);
    config.addOption([]const []const u8, "include", options.include);
    config.addOption([]const []const u8, "exclude", options.exclude);
    config.addOption(?[]const u8, "images", options.images);
    config.addOption(bool, "ext", options.ext);
    config.addOption([]const u8, "output", options.output);
    config.addOption(u32, "max_size", options.maxSize);
    config.addOption(u16, "circle", options.circle);
    config.addOption(?[2]u32, "reserved", if (options.reserved) |size| .{
        size.w, size.h,
    } else null);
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
    tool.root_module.addImport("zhu", dep.module("zhu_tool"));

    const run = b.addRunArtifact(tool);
    run.setCwd(b.path("."));

    // 每次显式生成时重新扫描目录，包含新增和删除的 PNG。
    run.has_side_effects = true;
    if (options.name) |name| {
        b.step(name, "Generate image atlas").dependOn(&run.step);
    }
    return &run.step;
}

const Vec2 = struct { x: u32, y: u32 };
const Trim = struct {
    min: Vec2 = .{ .x = 0, .y = 0 },
    max: Vec2 = .{ .x = 0, .y = 0 },
};
const View = struct { id: zhu.assets.Id };
const Image = struct {
    view: View,
    layer: u32,
    offset: Vec2,
    size: Vec2,
    trim: Trim = .{},
};
const FrameItem = zhu.Frames.Item;
const Frames = struct { size: Vec2, columns: u16, items: []const FrameItem };

// 只读取字体图片及尺寸，字形数据仍由字体描述管理。
const Font = struct {
    imageSize: struct { x: f32, y: f32 },
    images: []const []const u8,
};

fn readFont(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !Font {
    const format = try @import("font.zig").Format.fromPath(path);
    if (format == .zon) return core.readZon(Font, io, gpa, path, true);

    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
    const T = zhu.text.static.Font;
    const font = switch (format) {
        .bin => try zhu.bin.decode(data, T, gpa),
        .zlib => try zhu.bin.decodeZlib(data, T, gpa),
        .zon => unreachable,
    };
    return .{
        .imageSize = .{ .x = font.imageSize.x, .y = font.imageSize.y },
        .images = font.images,
    };
}

const Rect = core.ImageRect;

const Entry = struct {
    name: []const u8,
    id: zhu.assets.Id,
    columns: ?u16,
    cells: []Source,
};

const Source = struct {
    name: []const u8,
    block: ?usize = null,
    image: core.PngImage,
    rect: Rect,
    trim: Trim = .{},

    // 同一张原图的所有区域共享像素，行跨度仍由原图宽度决定。
    fn row(self: Source, y: usize) []const u8 {
        const start = ((self.rect.y + y) * self.image.width + self.rect.x) * 4;
        return self.image.pixels[start..][0 .. @as(usize, self.rect.w) * 4];
    }

    fn pixelRow(self: Source, y: usize) []const u8 {
        const start = @as(usize, self.trim.min.x) * 4;
        const width = @as(usize, self.pixelSize().x) * 4;
        return self.row(self.trim.min.y + y)[start..][0..width];
    }

    fn pixelSize(self: Source) Vec2 {
        return .{
            .x = self.rect.w - self.trim.min.x - self.trim.max.x,
            .y = self.rect.h - self.trim.min.y - self.trim.max.y,
        };
    }
};

// 只比较实际装箱的像素，各帧的逻辑尺寸和裁边量独立保留。
const Pixels = struct {
    pub fn hash(_: Pixels, source: Source) u32 {
        const size = source.pixelSize();
        var h = std.hash.Wyhash.init(0);
        std.hash.autoHash(&h, size);
        for (0..size.y) |y| h.update(source.pixelRow(y));
        return @truncate(h.final());
    }

    pub fn eql(_: Pixels, a: Source, b: Source, _: usize) bool {
        const size = a.pixelSize();
        if (!std.meta.eql(size, b.pixelSize())) return false;
        for (0..size.y) |y| {
            if (!std.mem.eql(u8, a.pixelRow(y), b.pixelRow(y))) return false;
        }
        return true;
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
    entries: std.ArrayListUnmanaged(Entry) = .empty,
    ids: core.HashNames = .{},

    fn file(self: *Scan, dir: std.Io.Dir, entry: core.ImageEntry) !void {
        const path = entry.path;
        const image = core.readPng(self.io, self.gpa, dir, path) catch |err| {
            std.log.err("decode PNG {s}: {s}", .{ path, @errorName(err) });
            return err;
        };
        if (entry.regions) |regions| {
            for (regions) |region| try self.add(image, region);
        } else {
            try self.add(image, .{
                .name = entry.name orelse path,
                .rect = .{ .x = 0, .y = 0, .w = image.width, .h = image.height },
                .grid = entry.grid,
            });
        }
    }

    fn addCircle(self: *Scan, diameter: u16) !void {
        if (diameter < 4 or diameter > self.maxSize) {
            std.log.err("invalid circle diameter {} (expected 4..{})", .{
                diameter, self.maxSize,
            });
            return error.InvalidCircleDiameter;
        }
        const size: usize = diameter;
        const pixels = try self.gpa.alloc(zhu.Color, size * size);
        const radius = @as(f32, @floatFromInt(diameter)) * 0.5;
        const center = zhu.Vector2.all(radius - 0.5);
        // 与 graphics.createCircle 使用相同的覆盖率，预乘交给图集统一处理。
        for (0..size) |y| {
            for (pixels[y * size ..][0..size], 0..) |*pixel, x| {
                const point = zhu.Vector2.xy(@floatFromInt(x), @floatFromInt(y));
                const distance = point.sub(center).length();
                pixel.* = zhu.Color.white.withAlpha(2 * (radius - distance));
            }
        }
        try self.add(.{
            .width = diameter,
            .height = diameter,
            .pixels = std.mem.sliceAsBytes(pixels),
        }, .{
            .name = "ZhuYuCircle",
            .rect = .{ .x = 0, .y = 0, .w = diameter, .h = diameter },
        });
    }

    fn add(self: *Scan, image: core.PngImage, region: core.ImageRegion) !void {
        const name = region.name;
        if (name.len == 0 or std.mem.findScalar(u8, name, 0) != null) {
            std.log.err("invalid atlas name: {s}", .{name});
            return error.InvalidImageName;
        }
        // 网格按枚举索引取帧，名称哈希只用于排序。
        const id = if (region.grid == null)
            try self.ids.add(self.gpa, name, .unique)
        else
            zhu.assets.id(name);
        const rect = region.rect;
        if (rect.w == 0 or rect.h == 0 or rect.w > image.width -| rect.x or
            rect.h > image.height -| rect.y)
        {
            std.log.err("invalid region {s}: {any} in {}x{}", .{
                name, rect, image.width, image.height,
            });
            return error.InvalidRegion;
        }
        const cell = region.grid orelse core.ImageGrid{ .w = rect.w, .h = rect.h };
        if (cell.w == 0 or cell.h == 0 or rect.w % cell.w != 0 or
            rect.h % cell.h != 0)
        {
            std.log.err("invalid grid {}x{} for {s} ({}x{})", .{
                cell.w, cell.h, name, rect.w, rect.h,
            });
            return error.InvalidGrid;
        }
        const columns = std.math.cast(u16, rect.w / cell.w) orelse {
            std.log.err("too many columns for {s}: {} (maximum {})", .{
                name, rect.w / cell.w, std.math.maxInt(u16),
            });
            return error.InvalidGrid;
        };
        const rows = rect.h / cell.h;
        const cells = try self.gpa.alloc(Source, @as(usize, columns) * rows);
        for (cells, 0..) |*source, i| {
            const x: u32 = @intCast(i % columns);
            const y: u32 = @intCast(i / columns);
            source.* = .{ .name = name, .image = image, .rect = .{
                .x = rect.x + x * cell.w,
                .y = rect.y + y * cell.h,
                .w = cell.w,
                .h = cell.h,
            } };
            if (zhuOptions.trim) source.trim = findTrim(source.*, self.maxSize);
        }
        try self.entries.append(self.gpa, .{
            .name = name,
            .id = id,
            .columns = if (region.grid != null) columns else null,
            .cells = cells,
        });
    }
};

// 构建配置直接传入目录与输出位置，不经过工具命令行。
pub fn main(init: std.process.Init) !void {
    const config = @import("options");
    const gpa = init.arena.allocator();
    const listed = if (config.manifest) |path|
        try core.readManifest(init.io, gpa, path)
    else
        null;
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(config.output)) |dir| try cwd.createDirPath(init.io, dir);
    var file = try cwd.createFileAtomic(init.io, config.output, .{ .replace = true });
    defer file.deinit(init.io);
    var buffer: [4096]u8 = undefined;
    var writer = file.file.writer(init.io, &buffer);
    var serializer = std.zon.Serializer{ .writer = &writer.interface };
    _ = try convert(init.io, gpa, .{
        .input = config.input,
        .manifest = config.manifest,
        .include = config.include,
        .exclude = config.exclude,
        .images = config.images,
        .ext = config.ext,
        .output = config.output,
        .maxSize = config.max_size,
        .circle = config.circle,
        .reserved = if (config.reserved) |s| .{ .w = s[0], .h = s[1] } else null,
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
    }, listed, &serializer);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
    try file.replace(init.io);
    std.log.info("atlas description: {s}", .{config.output});
}

// 扫描源目录、装箱并生成引擎图集描述。
pub fn convert(
    io: std.Io,
    gpa: std.mem.Allocator,
    options: Options,
    listed: ?core.Manifest,
    serializer: *std.zon.Serializer,
) !core.HashNames {
    if (options.pngquant) |q| try q.validate();
    const cwd = std.Io.Dir.cwd();
    var input = try cwd.openDir(io, options.input, .{ .iterate = true });
    defer input.close(io);

    var scan = Scan{
        .io = io,
        .gpa = gpa,
        .maxSize = options.maxSize,
    };
    try scanFiles(&scan, input, options, listed);
    if (options.circle != 0) try scan.addCircle(options.circle);
    const entries = scan.entries.items;
    if (entries.len == 0 and options.reserved == null) {
        std.log.err("no PNG files found in {s}", .{options.input});
        return error.NoPngFiles;
    }

    std.mem.sortUnstable(Entry, entries, {}, struct {
        fn lessThan(_: void, a: Entry, b: Entry) bool {
            if (a.id != b.id) return a.id < b.id;
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);

    var unique: std.array_hash_map.Custom(Source, void, Pixels, true) = .empty;
    for (entries, 0..) |entry, i| {
        if (i > 0 and std.mem.eql(u8, entries[i - 1].name, entry.name)) {
            std.log.err("duplicate atlas name: {s}", .{entry.name});
            return error.DuplicateAssetPath;
        }
        for (entry.cells) |*cell| {
            if (cell.pixelSize().x == 0) continue;
            cell.block = (try unique.getOrPut(gpa, cell.*)).index;
        }
    }
    // 全透明图集也需要一页，以提供有效的纹理视图。
    const blocks = unique.keys();
    const count = blocks.len + @as(usize, @intFromBool(options.reserved != null));
    const items = try gpa.alloc(packing.PackItem, @max(1, count));
    if (count == 0) items[0] = .{ .path = "", .width = 0, .height = 0 };
    for (items[0..blocks.len], blocks) |*item, source| {
        const size = source.pixelSize();
        item.* = .{ .path = source.name, .width = size.x, .height = size.y };
    }
    // 预留区没有源像素，只参与装箱，保留图集页初始化时的透明底色。
    if (options.reserved) |size| {
        if (size.w == 0 or size.h == 0) return error.InvalidReservedSize;
        items[blocks.len] = .{
            .path = reservedName,
            .width = size.w,
            .height = size.h,
        };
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
        .serializer = serializer,
        .ids = &scan.ids,
        .options = options,
        .entries = entries,
        .blocks = blocks,
        .layout = layout,
    });
    return scan.ids;
}

fn scanFiles(
    scan: *Scan,
    dir: std.Io.Dir,
    options: Options,
    listed: ?core.Manifest,
) !void {
    const io = scan.io;
    const gpa = scan.gpa;
    if (listed) |files| {
        var it = files.valueIterator();
        while (it.next()) |entry| try scan.file(dir, entry.*);
        if (options.include.len == 0) return;
    }
    const rules = core.PathRules.init(options.include, options.exclude);
    var walker = try rules.walk(dir, gpa);
    defer walker.deinit(io);
    while (try walker.next(io)) |entry| {
        if (!std.ascii.endsWithIgnoreCase(entry.basename, ".png")) continue;
        const path = try core.resourcePath(gpa, entry.path);
        if (listed != null and listed.?.contains(path)) continue;
        try scan.file(dir, .{ .path = path });
    }
}

// 两种输出共用本次装箱结果。
const AtlasOutput = struct {
    ids: *core.HashNames,
    serializer: *std.zon.Serializer,
    options: Options,
    entries: []const Entry,
    blocks: []const Source,
    layout: packing.Layout,
};

// 图集图片使用内容哈希命名，全部写入后再写 ZON 描述。
fn writeAtlas(io: std.Io, gpa: std.mem.Allocator, output: AtlasOutput) !void {
    const blocks = output.blocks;
    const layout = output.layout;
    var fontImages: []const []const u8 = &.{};
    if (output.options.font) |path| {
        const font = try readFont(io, gpa, path);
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
    const directory = try core.imageDir(io, gpa, output.options.images);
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

    const offsets = try gpa.alloc(Vec2, blocks.len);
    for (blocks, offsets, 0..) |block, *offset, i| {
        const placement = layout.placements[i];
        offset.* = copyExtruded(.{
            .pixels = pages[placement.page],
            .width = layout.width,
            .height = layout.height,
        }, block, placement);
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
        const opts = output.options;
        const resource = try core.writeImage(io, gpa, opts.images, opts.ext, bytes);
        const entry = try layerByPath.getOrPut(gpa, resource);
        if (entry.found_existing) {
            layerByPage[index] = entry.value_ptr.*;
            continue;
        }
        // 按首次出现的顺序保留页，同内容的装箱页指向同一层。
        entry.value_ptr.* = pageCount;
        layerByPage[index] = pageCount;
        paths[pageCount] = resource;
        std.log.info("atlas image {s}: {} bytes", .{ resource, bytes.len });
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

    // 页面与子图共用 imageCache，合并重复页面后再检查。
    for (paths[0..layerCount]) |path| _ = try output.ids.add(gpa, path, .unique);

    var images: std.ArrayList(Image) = .empty;
    var imageNames: std.ArrayList([]const u8) = .empty;
    var frames: std.ArrayList(Frames) = .empty;
    var frameNames: std.ArrayList([]const u8) = .empty;
    for (output.entries) |entry| {
        const rect = entry.cells[0].rect;
        const size = Vec2{ .x = rect.w, .y = rect.h };
        const items = if (entry.columns) |columns| blk: {
            const list = try gpa.alloc(FrameItem, entry.cells.len);
            const group = Frames{ .size = size, .columns = columns, .items = list };
            try frames.append(gpa, group);
            try frameNames.append(gpa, entry.name);
            break :blk list;
        } else null;

        for (entry.cells, 0..) |cell, index| {
            const block = cell.block;
            const layer = if (block) |i| layerByPage[layout.placements[i].page] else 0;
            const pos = if (block) |i| offsets[i] else Vec2{ .x = 0, .y = 0 };
            if (items) |list| {
                list[index] = try makeFrame(cell, index, pos, layer);
            } else {
                try imageNames.append(gpa, entry.name);
                try images.append(gpa, .{
                    .view = .{ .id = entry.id },
                    .layer = layer,
                    .offset = pos,
                    .size = size,
                    .trim = cell.trim,
                });
            }
        }
    }

    if (output.options.reserved) |size| {
        const placement = layout.placements[blocks.len];
        const id = try output.ids.add(gpa, reservedName, .unique);
        try imageNames.append(gpa, reservedName);
        try images.append(gpa, .{
            .view = .{ .id = id },
            .layer = layerByPage[placement.page],
            .offset = .{
                .x = placement.x + @as(u32, @intFromBool(size.w != layout.width)),
                .y = placement.y + @as(u32, @intFromBool(size.h != layout.height)),
            },
            .size = .{ .x = size.w, .y = size.h },
        });
    }

    const format: std.zon.Serializer.ValueOptions = .{
        .emit_default_optional_fields = false,
    };
    var atlas = try output.serializer.beginStruct(.{});
    const size = Vec2{ .x = layout.width, .y = layout.height };
    try atlas.field("imagePaths", paths[0..layerCount], format);
    try atlas.field("size", size, format);
    try atlas.field("images", images.items, format);
    try atlas.field("imageNames", imageNames.items, format);
    if (frames.items.len != 0) {
        // 外层负责缩进和分隔符，单帧紧凑输出，每帧一行。
        var compact = std.zon.Serializer{
            .writer = output.serializer.writer,
            .options = .{ .whitespace = false },
        };
        var groups = try atlas.beginTupleField("frames", .{});
        for (frames.items) |frameset| {
            var group = try groups.beginStructField(.{});
            try group.field("size", frameset.size, format);
            try group.field("columns", frameset.columns, format);
            var items = try group.beginTupleField("items", .{});
            for (frameset.items) |item| {
                try items.fieldPrefix();
                try compact.value(item, format);
            }
            try items.end();
            try group.end();
        }
        try groups.end();
        try atlas.field("frameNames", frameNames.items, format);
    }
    try atlas.field("filter", output.options.filter, format);
    try atlas.field("reserved", output.options.reserved != null, format);
    try atlas.field("pages", output.options.pages, format);
    try atlas.end();
    std.log.info("{} images, {} grids, {} unique blocks", .{
        images.items.len, frames.items.len, blocks.len,
    });
    std.log.info("packed {} page(s), size={}x{}", .{
        pageCount, layout.width, layout.height,
    });
}

// 层数已在合并字体页时校验。仅帧记录受 graphics.Frames.Item 位宽限制。
fn makeFrame(cell: Source, index: usize, pos: Vec2, layer: u32) !FrameItem {
    if (@max(pos.x, pos.y) > std.math.maxInt(u12)) {
        const msg = "{s} frame {}: offset ({}, {}) exceeds 12-bit range";
        std.log.err(msg, .{ cell.name, index, pos.x, pos.y });
        return error.FrameOutOfRange;
    }
    var frame = FrameItem{
        .x = @intCast(pos.x),
        .y = @intCast(pos.y),
        .layer = @intCast(layer),
    };
    if (zhuOptions.trim) {
        const min = cell.trim.min;
        const max = cell.trim.max;
        if (@max(min.x, min.y, max.x, max.y) > std.math.maxInt(u8)) {
            const msg = "{s} frame {}: trim ({}, {}, {}, {}) exceeds 8-bit range";
            std.log.err(msg, .{ cell.name, index, min.x, min.y, max.x, max.y });
            return error.FrameOutOfRange;
        }
        frame.left = @intCast(min.x);
        frame.top = @intCast(min.y);
        frame.right = @intCast(max.x);
        frame.bottom = @intCast(max.y);
    }
    return frame;
}

// 将图片边缘复制到页内的一像素留白。
const Page = struct { pixels: []u8, width: u32, height: u32 };

fn copyExtruded(page: Page, source: Source, placement: packing.Placement) Vec2 {
    // 把源图边缘向外复制一像素，避免线性采样混入透明颜色；贴满整页的轴免扩边。
    const size = source.pixelSize();
    const width: usize = size.x;
    const height: usize = size.y;
    const padX: u32 = @intFromBool(width != page.width);
    const padY: u32 = @intFromBool(height != page.height);
    const dstWidth = width + padX * 2;
    const dstHeight = height + padY * 2;
    for (0..dstHeight) |dy| {
        const sourceY = @min(dy -| padY, height - 1);
        const pixels = source.pixelRow(sourceY);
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
