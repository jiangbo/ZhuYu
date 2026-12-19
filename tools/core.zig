//! 资源工具共用的路径筛选、图像处理和字符收集。
const std = @import("std");

const Allocator = std.mem.Allocator;
const Build = std.Build;
const Dir = std.Io.Dir;
const Dependency = Build.Dependency;
const Utf8View = std.unicode.Utf8View;
const CharSet = std.AutoHashMapUnmanaged(u21, void);

pub const fontOutput = "assets/font.zon";
// ZON 默认只用于编译或转换。传空列表可保留所有扩展名。
pub const excludedExtensions: []const []const u8 = &.{".zon"};

pub const ImageRect = struct { x: u32, y: u32, w: u32, h: u32 };
pub const ImageGrid = struct { w: u32, h: u32 };
pub const ImageRegion = struct {
    name: []const u8,
    rect: ImageRect,
    grid: ?ImageGrid = null,
};

// 指定 regions 时只打包列出的区域，由各区域独立指定 name 和 grid。
pub const ImageEntry = struct {
    path: []const u8,
    name: ?[]const u8 = null,
    grid: ?ImageGrid = null,
    regions: ?[]const ImageRegion = null,
};

pub const Manifest = std.StringHashMapUnmanaged(ImageEntry);

pub fn readManifest(io: std.Io, gpa: Allocator, file: []const u8) !Manifest {
    const entries = try readZon([]const ImageEntry, io, gpa, file, false);
    return imageManifest(gpa, entries, file);
}

pub fn imageManifest(
    gpa: Allocator,
    entries: []const ImageEntry,
    file: []const u8,
) !Manifest {
    var listed: Manifest = .empty;
    for (entries) |entry| {
        const path = entry.path;
        if (!validPath(path)) {
            std.log.err("{s}: invalid input path: {s}", .{ file, path });
            return error.InvalidImagePath;
        }
        if (entry.regions) |regions| {
            if (entry.name != null or entry.grid != null or regions.len == 0) {
                const msg = "{s}: {s} requires nonempty regions without name or grid";
                std.log.err(msg, .{ file, path });
                return error.InvalidManifestEntry;
            }
        }
        const slot = try listed.getOrPut(gpa, path);
        if (slot.found_existing) {
            std.log.err("{s}: duplicate path: {s}", .{ file, path });
            return error.DuplicateImagePath;
        }
        slot.value_ptr.* = entry;
    }
    return listed;
}

pub fn readZon(
    T: type,
    io: std.Io,
    gpa: Allocator,
    path: []const u8,
    ignoreUnknown: bool,
) !T {
    const cwd = std.Io.Dir.cwd();
    const source = try cwd.readFileAllocOptions(io, path, gpa, .unlimited, .of(u8), 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(T, .{
        .gpa = gpa,
        .arena = gpa,
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = ignoreUnknown,
    }) catch |err| {
        if (err == error.ParseZon) diagnostics.log(path);
        return err;
    };
}

// 只重建 assets 下的专用子目录，返回相对于项目的输出路径。
pub fn resetOutput(io: std.Io, gpa: Allocator, path: []const u8) ![]const u8 {
    if (!validPath(path)) return error.InvalidOutputDirectory;
    const output = try std.mem.concat(gpa, u8, &.{ "assets/", path });

    // 每次只打开一级，避免中间的符号链接将清理操作引向其他目录。
    var parent = try openOutputDir(io, Dir.cwd(), "assets");
    defer parent.close(io);
    var parts = std.mem.splitScalar(u8, path, '/');
    var leaf = parts.first();
    while (parts.next()) |next| {
        const child = try openOutputDir(io, parent, leaf);
        parent.close(io);
        parent = child;
        leaf = next;
    }

    // deleteTree 也能删除普通文件，先确认目标确实是目录。
    if (parent.statFile(io, leaf, .{ .follow_symlinks = false })) |stat| {
        if (stat.kind != .directory) return error.InvalidOutputDirectory;
        try parent.deleteTree(io, leaf);
    } else |err| if (err != error.FileNotFound) return err;
    try parent.createDir(io, leaf, .default_dir);
    return output;
}

fn openOutputDir(io: std.Io, parent: Dir, name: []const u8) !Dir {
    const dir = try parent.createDirPathOpen(io, name, .{
        .open_options = .{ .follow_symlinks = false },
    });
    errdefer dir.close(io);
    if ((try dir.stat(io)).kind != .directory) return error.InvalidOutputDirectory;
    return dir;
}

pub fn validPath(path: []const u8) bool {
    if (std.mem.findAny(u8, path, "\\:\x00") != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
            return false;
    }
    return true;
}

// 同一张表内不同名称不能共用哈希。名称借用到本次构建结束。
pub const HashNames = struct {
    const zhu = @import("zhu");
    const Hash = zhu.Hash;
    const Mode = enum { unique, shared };

    names: std.AutoHashMapUnmanaged(Hash, []const u8) = .empty,

    pub fn add(self: *HashNames, gpa: Allocator, name: []const u8, mode: Mode) !Hash {
        const hash = zhu.hash(name);
        const entry = try self.names.getOrPut(gpa, hash);
        if (!entry.found_existing) {
            entry.value_ptr.* = name;
            return hash;
        }

        const previous = entry.value_ptr.*;
        if (std.mem.eql(u8, previous, name)) {
            if (mode == .shared) return hash;
            std.log.err("duplicate name: {s}", .{name});
            return error.DuplicateName;
        }
        std.log.err("hash collision ({x}): '{s}', '{s}'", .{ hash, previous, name });
        return error.NameHashConflict;
    }
};

pub const PathRules = struct {
    include: []const []const u8,
    exclude: []const []const u8,

    pub fn init(include: []const []const u8, exclude: []const []const u8) PathRules {
        return .{ .include = include, .exclude = exclude };
    }

    pub fn walk(rules: PathRules, dir: Dir, gpa: Allocator) !FileWalker {
        return .{ .walker = try dir.walkSelectively(gpa), .rules = rules };
    }

    // 规则相对于输入根目录。文件精确匹配，尾随 / 表示整棵子树。
    fn accepts(rules: PathRules, path: []const u8, directory: bool) bool {
        for (rules.exclude) |rule| {
            if (matchesPath(rule, path, directory)) return false;
        }
        if (rules.include.len == 0) return true;
        for (rules.include) |rule| {
            if (matchesPath(rule, path, directory)) return true;
            if (directory and isBelow(rule, path, '/')) return true;
        }
        return false;
    }
};

pub const FileWalker = struct {
    walker: Dir.SelectiveWalker,
    rules: PathRules,

    // 路径和目录句柄有效至下次 next 或 deinit。
    pub fn next(self: *FileWalker, io: std.Io) !?Dir.Walker.Entry {
        while (try self.walker.next(io)) |entry| {
            switch (entry.kind) {
                .directory => {
                    if (self.rules.accepts(entry.path, true))
                        try self.walker.enter(io, entry);
                },
                .file => if (self.rules.accepts(entry.path, false)) return entry,
                else => {},
            }
        }
        return null;
    }

    pub fn deinit(self: *FileWalker, io: std.Io) void {
        while (self.walker.stack.items.len > 1) self.walker.leave(io);
        self.walker.deinit();
    }
};

fn matchesPath(rule: []const u8, path: []const u8, directory: bool) bool {
    if (!std.mem.endsWith(u8, rule, "/")) return !directory and samePath(rule, path);
    const name = rule[0 .. rule.len - 1];
    return (directory and samePath(name, path)) or isBelow(path, name, std.fs.path.sep);
}

fn isBelow(path: []const u8, parent: []const u8, separator: u8) bool {
    return path.len > parent.len and path[parent.len] == separator and
        samePath(path[0..parent.len], parent);
}

fn samePath(a: []const u8, b: []const u8) bool {
    if (std.fs.path.sep == '/') return std.mem.eql(u8, a, b);
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (resourceSeparator(x) != resourceSeparator(y)) return false;
    }
    return true;
}

fn resourceSeparator(byte: u8) u8 {
    return if (byte == std.fs.path.sep) '/' else byte;
}

pub fn resourcePath(gpa: Allocator, path: []const u8) ![]const u8 {
    const result = try gpa.dupe(u8, path);
    std.mem.replaceScalar(u8, result, std.fs.path.sep, '/');
    return result;
}

// 取最终文件 SHA-256 的前八字节，生成 16 位小写十六进制名称。
pub fn contentName(gpa: Allocator, bytes: []const u8, ext: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hash = std.fmt.bytesToHex(digest[0..8].*, .lower);
    return std.fmt.allocPrint(gpa, "{s}{s}", .{ hash, ext });
}

// 文件名取自内容哈希。同名文件只能复用，不允许覆盖。
fn writeContent(io: std.Io, path: []const u8, bytes: []const u8) !void {
    const cwd = Dir.cwd();
    cwd.writeFile(io, .{
        .sub_path = path,
        .data = bytes,
        .flags = .{ .exclusive = true },
    }) catch |err| {
        if (err != error.PathAlreadyExists) return err;
        try checkContent(io, path, bytes);
    };
}

pub fn checkContent(io: std.Io, path: []const u8, bytes: []const u8) !void {
    const scratch = std.heap.page_allocator;
    const old = try Dir.cwd().readFileAlloc(io, path, scratch, .unlimited);
    defer scratch.free(old);
    if (!std.mem.eql(u8, bytes, old)) {
        std.log.err("asset hash conflict: {s}", .{path});
        return error.AssetHashConflict;
    }
}

// 完整清单已清理 assets，图片直接写入根目录。
pub fn imageDir(io: std.Io, gpa: Allocator, folder: ?[]const u8) ![]const u8 {
    return if (folder) |dir| try resetOutput(io, gpa, dir) else "assets";
}

pub fn writeImage(
    io: std.Io,
    gpa: Allocator,
    folder: ?[]const u8,
    ext: bool,
    bytes: []const u8,
) ![:0]const u8 {
    const name = try contentName(gpa, bytes, if (ext) ".png" else "");
    const resource = try std.fs.path.joinZ(gpa, &.{ folder orelse "", name });
    std.mem.replaceScalar(u8, resource, '\\', '/');
    const path = try std.fs.path.join(gpa, &.{ "assets", resource });
    try writeContent(io, path, bytes);
    return resource;
}

pub const PngImage = struct {
    width: u32,
    height: u32,
    pixels: []u8,
};

// 读取 PNG 并转换为统一的 RGBA 像素。
pub fn readPng(io: std.Io, gpa: Allocator, dir: Dir, path: []const u8) !PngImage {
    const bytes = try dir.readFileAlloc(io, path, gpa, .unlimited);
    defer gpa.free(bytes);
    const decoded = try @import("zhu").decode.png(gpa, bytes);
    return .{
        .width = @intCast(decoded.width),
        .height = @intCast(decoded.height),
        .pixels = decoded.data,
    };
}

// 按 Alpha 通道预乘 RGBA 像素，消除透明边缘缩放黑边。
pub fn premultiply(pixels: []u8) void {
    var i: usize = 0;
    while (i < pixels.len) : (i += 4) {
        const alpha: u16 = pixels[i + 3];
        if (alpha == 0) {
            @memset(pixels[i..][0..3], 0);
        } else if (alpha < 255) {
            pixels[i + 0] = @intCast((@as(u16, pixels[i + 0]) * alpha + 127) / 255);
            pixels[i + 1] = @intCast((@as(u16, pixels[i + 1]) * alpha + 127) / 255);
            pixels[i + 2] = @intCast((@as(u16, pixels[i + 2]) * alpha + 127) / 255);
        }
    }
}

// 写出 RGBA PNG；二值白色字体使用两色 1-bit 索引。
pub fn encodePng(gpa: std.mem.Allocator, source: PngImage, bitmap: bool) ![]u8 {
    const width: usize = source.width;
    const height: usize = source.height;
    if (width == 0 or height == 0 or source.pixels.len != width * height * 4)
        return error.InvalidPixels;
    const rowSize = if (bitmap) (width + 7) / 8 else width * 4;
    const rows = try gpa.alloc(u8, (rowSize + 1) * height);
    defer gpa.free(rows);
    @memset(rows, 0);
    for (0..height) |y| {
        const row = rows[y * (rowSize + 1) + 1 ..][0..rowSize];
        const pixels = source.pixels[y * width * 4 ..][0 .. width * 4];
        if (bitmap) {
            for (0..width) |x| {
                const pixel = pixels[x * 4 ..][0..4];
                const alpha = pixel[3];
                if ((alpha != 0 and alpha != 255) or
                    pixel[0] != alpha or pixel[1] != alpha or pixel[2] != alpha)
                    return error.InvalidBitmap;
                const shift: u3 = @intCast(7 - x % 8);
                row[x / 8] |= @as(u8, alpha / 255) << shift;
            }
        } else {
            @memcpy(row, pixels);
        }
    }

    var compressed = try std.Io.Writer.Allocating.initCapacity(gpa, 4096);
    defer compressed.deinit();
    const flate = std.compress.flate;
    const buffer = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(buffer);
    var compressor = try flate.Compress.init(&compressed.writer, buffer, .zlib, .best);
    try compressor.writer.writeAll(rows);
    try compressor.finish();

    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(gpa);
    try result.appendSlice(gpa, &.{ 137, 80, 78, 71, 13, 10, 26, 10 });
    var header: [13]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], @intCast(width), .big);
    std.mem.writeInt(u32, header[4..8], @intCast(height), .big);
    header[8..13].* = .{ if (bitmap) 1 else 8, if (bitmap) 3 else 6, 0, 0, 0 };
    try appendChunk(&result, gpa, "IHDR", &header);
    if (bitmap) {
        try appendChunk(&result, gpa, "PLTE", &.{ 0, 0, 0, 255, 255, 255 });
        try appendChunk(&result, gpa, "tRNS", &.{0});
    }
    try appendChunk(&result, gpa, "IDAT", compressed.written());
    try appendChunk(&result, gpa, "IEND", &.{});
    return result.toOwnedSlice(gpa);
}

fn appendChunk(
    result: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    kind: []const u8,
    data: []const u8,
) !void {
    if (kind.len != 4) return error.InvalidChunk;

    var lenBytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &lenBytes, @intCast(data.len), .big);
    try result.appendSlice(gpa, &lenBytes);
    try result.appendSlice(gpa, kind);
    try result.appendSlice(gpa, data);

    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);

    var crcBytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &crcBytes, crc.final(), .big);
    try result.appendSlice(gpa, &crcBytes);
}

pub const Pngquant = struct {
    colors: u16 = 256,
    quality: ?struct { min: u8 = 0, max: u8 = 100 } = null,
    dither: bool = false,

    pub fn validate(self: Pngquant) !void {
        if (self.colors < 2 or self.colors > 256) return error.InvalidColorCount;
        if (self.quality) |q| {
            if (q.min > q.max or q.max > 100) return error.InvalidQuality;
        }
    }
};

// 只修改 PNG 调色板及其 CRC，保留 pngquant 压缩后的索引数据。
pub fn premultiplyPalette(bytes: []u8) !void {
    var palette: ?[]u8 = null;
    var alpha: []const u8 = &.{};
    var crc: ?[]u8 = null;
    var start: usize = 8;
    while (start + 12 <= bytes.len) {
        const len = std.mem.readInt(u32, bytes[start..][0..4], .big);
        const end = start + 8 + len;
        if (end + 4 > bytes.len) return error.InvalidPng;
        const kind = bytes[start + 4 ..][0..4];
        if (std.mem.eql(u8, kind, "PLTE")) {
            palette = bytes[start + 8 .. end];
            crc = bytes[end..][0..4];
        } else if (std.mem.eql(u8, kind, "tRNS")) {
            alpha = bytes[start + 8 .. end];
        }
        start = end + 4;
    }
    const colors = palette orelse return error.MissingPalette;
    if (colors.len % 3 != 0) return error.InvalidPng;
    for (0..colors.len / 3) |i| {
        const a: u16 = if (i < alpha.len) alpha[i] else 255;
        for (colors[i * 3 ..][0..3]) |*channel| {
            channel.* = @intCast((@as(u16, channel.*) * a + 127) / 255);
        }
    }
    var hash = std.hash.Crc32.init();
    hash.update("PLTE");
    hash.update(colors);
    std.mem.writeInt(u32, crc.?[0..4], hash.final(), .big);
}

pub fn quantizePng(
    io: std.Io,
    gpa: std.mem.Allocator,
    directory: []const u8,
    bytes: []const u8,
    options: Pngquant,
) ![]u8 {
    const cwd = std.Io.Dir.cwd();
    const path = try std.fs.path.join(gpa, &.{ directory, ".pngquant-input.png" });
    try cwd.writeFile(io, .{ .sub_path = path, .data = bytes });
    defer cwd.deleteFile(io, path) catch {};
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(gpa, &.{ "pngquant", "--output", "-" });
    if (!options.dither) try args.append(gpa, "--nofs");
    if (options.quality) |q| {
        const quality = try std.fmt.allocPrint(gpa, "{d}-{d}", .{ q.min, q.max });
        try args.appendSlice(gpa, &.{ "--quality", quality });
    }
    const colors = try std.fmt.allocPrint(gpa, "{d}", .{options.colors});
    try args.appendSlice(gpa, &.{ colors, "--", path });
    const result = try std.process.run(gpa, io, .{ .argv = args.items });
    if (!result.term.success()) {
        std.log.err("pngquant {f}: {s}", .{ result.term, result.stderr });
        return error.PngquantFailed;
    }
    return result.stdout;
}

// 缺少系统工具时跳过；已安装工具执行失败则显示错误。
pub fn optimizePng(
    io: std.Io,
    gpa: std.mem.Allocator,
    directory: []const u8,
    bytes: []const u8,
    options: struct { keepColorType: bool = false },
) !?[]u8 {
    const cwd = std.Io.Dir.cwd();
    const path = try std.fs.path.join(gpa, &.{ directory, ".oxipng-input.png" });
    try cwd.writeFile(io, .{ .sub_path = path, .data = bytes });
    defer cwd.deleteFile(io, path) catch {};
    const args: []const []const u8 = if (options.keepColorType)
        &.{ "oxipng", "-o", "max", "--nc", "--strip", "safe", "--stdout", path }
    else
        &.{ "oxipng", "-o", "max", "--strip", "safe", "--stdout", path };
    const run = std.process.run(gpa, io, .{ .argv = args });
    const result = run catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (!result.term.success()) {
        std.log.err("oxipng {f}: {s}", .{ result.term, result.stderr });
        return error.OxipngFailed;
    }
    return result.stdout;
}

// 读取 TTF/OTF 的 Unicode cmap，不把字体未支持的字符传给生成器。
pub fn readFontChars(b: *Build, path: []const u8) ![]const u21 {
    b.dependOnFileContents(b.path(path));
    const absolute = try b.root.joinString(b.allocator, path);
    const bytes = try Dir.cwd().readFileAlloc(
        b.graph.io,
        absolute,
        b.allocator,
        .unlimited,
    );
    const tableCount = try fontInt(u16, bytes, 4);
    for (0..tableCount) |i| {
        const record = 12 + i * 16;
        if (try fontInt(u32, bytes, record) != 0x636d6170) continue;
        const offset = try fontInt(u32, bytes, record + 8);
        const length = try fontInt(u32, bytes, record + 12);
        if (offset > bytes.len or length > bytes.len - offset)
            return error.InvalidFont;
        return readCmap(b.allocator, bytes[offset..][0..length]);
    }
    return error.MissingFontCmap;
}

// 优先完整 Unicode 表（格式 12），否则使用 BMP 表（格式 4）。
fn readCmap(gpa: std.mem.Allocator, bytes: []const u8) ![]const u21 {
    const count = try fontInt(u16, bytes, 2);
    var selected: ?usize = null;
    var format: u16 = 0;
    for (0..count) |i| {
        const record = 4 + i * 8;
        const platform = try fontInt(u16, bytes, record);
        const encoding = try fontInt(u16, bytes, record + 2);
        if (platform != 0 and
            !(platform == 3 and (encoding == 1 or encoding == 10))) continue;
        const offset = try fontInt(u32, bytes, record + 4);
        const candidate = try fontInt(u16, bytes, offset);
        if (candidate != 4 and candidate != 12) continue;
        if (candidate <= format) continue;
        selected = offset;
        format = candidate;
    }
    const offset = selected orelse return error.UnsupportedFontCmap;
    const length = if (format == 12)
        try fontInt(u32, bytes, offset + 4)
    else
        try fontInt(u16, bytes, offset + 2);
    if (length > bytes.len - offset) return error.InvalidFont;
    const table = bytes[offset..][0..length];
    var codes: std.ArrayList(u21) = .empty;
    if (format == 12) {
        const groups = try fontInt(u32, table, 12);
        for (0..groups) |i| {
            const record = 16 + i * 12;
            const first = try fontInt(u32, table, record);
            const last = try fontInt(u32, table, record + 4);
            const glyph = try fontInt(u32, table, record + 8);
            if (first > last or last > 0x10ffff) return error.InvalidFont;
            for (first..@as(usize, last) + 1) |code| {
                if (glyph == 0 and code == first) continue;
                try appendCode(gpa, &codes, code);
            }
        }
    } else {
        const segments = (try fontInt(u16, table, 6)) / 2;
        const starts = 16 + @as(usize, segments) * 2;
        const deltas = starts + segments * 2;
        const ranges = deltas + segments * 2;
        for (0..segments) |i| {
            const first = try fontInt(u16, table, starts + i * 2);
            const last = try fontInt(u16, table, 14 + i * 2);
            const delta = try fontInt(u16, table, deltas + i * 2);
            const range = try fontInt(u16, table, ranges + i * 2);
            if (first > last) return error.InvalidFont;
            for (first..@as(usize, last) + 1) |code| {
                var glyph: u16 = @intCast(code);
                if (range != 0) {
                    const address = ranges + i * 2 + range + (code - first) * 2;
                    glyph = try fontInt(u16, table, address);
                    if (glyph == 0) continue;
                }
                glyph +%= delta;
                if (glyph != 0) try appendCode(gpa, &codes, code);
            }
        }
    }
    return codes.toOwnedSlice(gpa);
}

// 控制字符、代理码点和 BOM 不生成字形，与文本字表的规则一致。
fn appendCode(gpa: Allocator, codes: *std.ArrayList(u21), code: usize) !void {
    if (code < 32 or code == 127 or code == 0xfeff or
        (code >= 0xd800 and code <= 0xdfff)) return;
    try codes.append(gpa, @intCast(code));
}

fn fontInt(comptime T: type, bytes: []const u8, offset: usize) !T {
    if (offset > bytes.len or @sizeOf(T) > bytes.len - offset)
        return error.InvalidFont;
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .big);
}

// 构建配置直接读取文件或递归扫描目录，不另建收集程序或命令。
pub fn collectChars(b: *Build, dep: *Dependency, options: anytype) ![]const u21 {
    const io = b.graph.io;
    const gpa = b.allocator;
    const cwd = Dir.cwd();
    // 字符集合只在本次提取中使用。
    var chars: CharSet = .empty;
    // 数值和英文可能运行时生成，始终包含可打印 ASCII。
    for (32..127) |code| try chars.put(gpa, @intCast(code), {});
    // 默认包含引擎统计界面的文字，不维护重复字表。
    try collectFileChars(dep.builder, &chars, "src/extend/debug.zig");

    try collectTextChars(gpa, &chars, try Utf8View.init(options.extra));
    for (options.inputs) |path| {
        const absolute = try b.root.joinString(gpa, path);
        const stat = try cwd.statFile(io, absolute, .{});
        if (stat.kind == .directory) {
            b.dependOnDirectoryContents(b.path(path));
            var dir = try cwd.openDir(io, absolute, .{ .iterate = true });
            defer dir.close(io);
            var walker = try dir.walk(gpa);
            defer walker.deinit();
            while (try walker.next(io)) |entry| {
                const filePath = try std.fs.path.join(gpa, &.{ path, entry.path });
                if (entry.kind == .directory) {
                    b.dependOnDirectoryContents(b.path(filePath));
                } else if (entry.kind == .file) {
                    // 避免上次生成的清单和字库描述成为本轮的字形来源。
                    if (samePath(filePath, options.output)) continue;
                    for (options.exclude) |excluded| {
                        if (samePath(filePath, excluded)) break;
                    } else try collectFileChars(b, &chars, filePath);
                }
            }
        } else {
            try collectFileChars(b, &chars, path);
        }
    }

    // 字符去重后按 Unicode 编号排序，使输出稳定。
    const codes = try gpa.alloc(u21, chars.count());
    var iterator = chars.keyIterator();
    for (codes) |*code| code.* = iterator.next().?.*;
    std.mem.sort(u21, codes, {}, std.sort.asc(u21));

    return codes;
}

// 按内容识别 UTF-8 文本，跳过二进制文件，不依赖文件后缀。
fn collectFileChars(b: *Build, chars: *CharSet, path: []const u8) !void {
    const absolute = try b.root.joinString(b.allocator, path);
    b.dependOnFileContents(b.path(path));
    const bytes = try Dir.cwd().readFileAlloc(
        b.graph.io,
        absolute,
        b.allocator,
        .unlimited,
    );
    const view = Utf8View.init(bytes) catch return;
    for (bytes) |byte| {
        if (byte == 127 or (byte < 32 and
            byte != '\t' and byte != '\n' and byte != '\r')) return;
    }
    try collectTextChars(b.allocator, chars, view);
}

fn collectTextChars(gpa: Allocator, chars: *CharSet, view: Utf8View) !void {
    var iterator = view.iterator();
    while (iterator.nextCodepoint()) |code| {
        // 换行、制表符和 BOM 不生成字形，普通空格与全角空格保留。
        if (code < 32 or code == 127 or code == 0xfeff) continue;
        try chars.put(gpa, code, {});
    }
}

pub fn parseJson(
    comptime T: type,
    gpa: Allocator,
    source: []const u8,
    content: []const u8,
) !T {
    var scanner = std.json.Scanner.initCompleteInput(gpa, content);
    defer scanner.deinit();
    var diag: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&diag);
    return std.json.parseFromTokenSourceLeaky(T, gpa, &scanner, .{}) catch |err| {
        logJsonError(source, content, diag, err);
        return err;
    };
}

fn logJsonError(
    source: []const u8,
    content: []const u8,
    diag: std.json.Diagnostics,
    err: anyerror,
) void {
    const offset = @min(@as(usize, @intCast(diag.getByteOffset())), content.len);
    const lineStart = if (std.mem.lastIndexOfScalar(u8, content[0..offset], '\n')) |i|
        i + 1
    else
        0;
    const rawEnd = if (std.mem.indexOfScalarPos(u8, content, offset, '\n')) |i|
        i
    else
        content.len;
    const lineEnd = if (rawEnd > lineStart and content[rawEnd - 1] == '\r')
        rawEnd - 1
    else
        rawEnd;

    const caret = @min(offset, lineEnd);
    const half = 40;
    var winStart = @max(lineStart, caret -| half);
    while (winStart < caret and (content[winStart] & 0xC0) == 0x80) winStart += 1;
    var winEnd = @min(lineEnd, caret + half);
    while (winEnd > caret and winEnd < lineEnd and (content[winEnd] & 0xC0) == 0x80) {
        winEnd -= 1;
    }

    const snippet = content[winStart..winEnd];
    const caretPos = caret - winStart;
    var spaces: [half]u8 = @splat(' ');
    for (snippet[0..caretPos], 0..) |ch, i| {
        if (ch == '\t') spaces[i] = '\t';
    }

    std.log.err("{s}:{}:{}: {s}\n{s}\n{s}^", .{
        source,
        diag.getLine(),
        diag.getColumn(),
        @errorName(err),
        snippet,
        spaces[0..caretPos],
    });
}
