//! 可选的标准资源管线。只注册 res，普通构建直接读取生成的 assets.zon。
//! full 接管 assets，生成前检查整个目录。默认只清理已启用工具的子目录。
//! 生成失败后修正输入，重新执行 zig build res。
const std = @import("std");
const core = @import("core.zig");
const atlas = @import("atlas.zig");
const i18n = @import("i18n.zig");
const audio = @import("audio.zig");
const copy = @import("copy.zig");
const tiled = @import("tiled.zig");
const font = @import("font.zig");
const msdf = @import("msdf.zig");
const zon = @import("zon.zig");
const icon = @import("icon.zig");

const Build = std.Build;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Index = std.zon.Serializer.Struct;
const String = []const u8;
const assetsPath = "assets/assets.zon";
const Item = struct { path: String, name: ?String = null };
const File = struct {
    name: String,
    path: String,
    size: ?struct { x: u32, y: u32 } = null,

    fn init(name: String, path: String, ext: String, data: String) !File {
        var file = File{ .name = name, .path = path };
        if (!std.ascii.eqlIgnoreCase(ext, ".png")) return file;

        const header = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR";
        if (data.len < 33 or !std.mem.startsWith(u8, data, header))
            return error.InvalidPngHeader;
        const width = std.mem.readInt(u32, data[16..20], .big);
        const height = std.mem.readInt(u32, data[20..24], .big);
        if (width == 0 or height == 0) return error.InvalidPngHeader;
        file.size = .{ .x = width, .y = height };
        return file;
    }
};

pub const Options = struct {
    input: String = "manifest.zon",
};

// 只声明要运行的工具。输入目录相对于项目，条目路径相对于工具的输入目录。
const Config = struct {
    full: bool = false,
    ext: bool = true, // 哈希文件名保留输出格式的后缀。
    actions: ?std.zig.Zoir.Node.Index = null,
    i18n: ?i18n.Config = null,
    font: ?struct {
        font: String,
        inputs: []const String = &.{},
        extra: String = "",
        all: bool = false,
        format: font.Format = .zon, // 二进制描述以 font 注册到资源清单。
        size: u16,
        // 合入图集时固定使用 atlas.maxSize，忽略下面的 maxSize 和 fixed。
        inAtlas: bool = true,
        maxSize: u32 = 1024,
        fixed: bool = false,
        antialias: bool = false,
    } = null,
    // MSDF 流水线作用于整个纹理视图，字体页始终独立加载。
    msdf: ?struct {
        font: String,
        inputs: []const String = &.{},
        extra: String = "",
        exe: String = "msdf-atlas-gen",
        size: u16,
        maxSize: u32 = 1024,
        spacing: u8 = 1,
    } = null,
    icon: ?String = null,
    atlas: ?struct {
        input: String = "raw-assets",
        items: ?[]const core.ImageEntry = null,
        include: []const String = &.{},
        exclude: []const String = &.{},
        maxSize: u32 = 1024,
        circle: u16 = 0,
        reserved: ?core.ImageGrid = null,
        fixed: bool = false,
        pages: u8 = 0,
        filter: atlas.Filter = .nearest,
        pngquant: ?core.Pngquant = null,
    } = null,
    audio: ?struct {
        input: String = "raw-assets/audio",
        items: ?[]const Item = null,
        include: []const String = &.{},
        exclude: []const String = &.{},
        rate: u32 = 44100,
        channels: @FieldType(audio.Options, "channels") = null,
        quality: ?i8 = null,
        exe: String = "ffmpeg",
        probe: String = "ffprobe",
    } = null,
    tiled: ?struct {
        input: String = "raw-assets",
        items: []const Item = &.{},
        format: @FieldType(tiled.Options, "format") = .zlib,
        terrain: bool = false,
        includeHiddenLayers: bool = false,
        stripNames: bool = false,
        mergeTileSets: bool = true,
        tileSetDir: String = "",
    } = null,
    copy: ?struct {
        input: String = "raw-assets",
        items: []const struct {
            path: String,
            name: ?String = null,
            premul: bool = false,
            pngquant: ?core.Pngquant = null,
        } = &.{},
        include: []const String = &.{},
        exclude: []const String = &.{},
    } = null,
    zon: ?struct {
        input: String = "src/zon",
        format: zon.Format = .bin,
        items: []const struct {
            path: String,
            name: ?String = null,
            typeName: String,
            schema: ?String = null,
        } = &.{},
    } = null,
};

fn fontPath(format: font.Format) String {
    return switch (format) {
        .zon => core.fontOutput,
        .bin => "assets/font/font.bin",
        .zlib => "assets/font/font.zlib",
    };
}

pub fn addStep(b: *Build, dep: *Build.Dependency, opt: Options) !void {
    const input = try b.root.joinString(b.allocator, opt.input);
    b.dependOnFileContents(b.path(opt.input));
    const config = try core.readZon(Config, b.graph.io, b.allocator, input, false);
    const exe = b.addExecutable(.{
        .name = "zhuyu-res",
        .root_module = b.createModule(.{
            .root_source_file = dep.path("tools/assets.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    exe.root_module.addImport("zhu", dep.module("zhu_tool"));
    exe.root_module.addImport("zhu_options", dep.module("zhu_options"));
    const run = b.addRunArtifact(exe);
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    run.addArg(opt.input);
    b.step("res", "Generate game assets and assets.zon").dependOn(&run.step);

    if (config.font != null and config.msdf != null) return error.ConflictingFonts;
    // 清理步骤必须先于所有写入 assets 的工具，普通构建不触发清理。
    const prepare = if (config.full) blk: {
        const clean = b.addRunArtifact(exe);
        clean.setCwd(b.path("."));
        clean.addArgs(&.{ opt.input, "--prepare" });
        clean.has_side_effects = true;
        run.step.dependOn(&clean.step);
        break :blk &clean.step;
    } else null;
    const images: ?String = if (config.full) null else "font";
    var fontStep: ?*Build.Step = null;
    if (config.font) |f| {
        const shared = if (f.inAtlas) config.atlas else null;
        fontStep = try font.addStep(b, dep, .{
            .font = f.font,
            .inputs = f.inputs,
            .extra = f.extra,
            .all = f.all,
            .output = fontPath(f.format),
            .size = f.size,
            .maxSize = if (shared) |a| a.maxSize else f.maxSize,
            .fixed = shared != null or f.fixed,
            .antialias = f.antialias,
            .images = images,
            .ext = config.ext,
            .exclude = &.{assetsPath},
            .name = null,
        });
    }
    if (config.msdf) |f| {
        fontStep = msdf.addStep(b, dep, .{
            .font = f.font,
            .inputs = f.inputs,
            .extra = f.extra,
            .exe = f.exe,
            .size = f.size,
            .maxSize = f.maxSize,
            .spacing = f.spacing,
            .images = images,
            .ext = config.ext,
            .exclude = &.{assetsPath},
            .name = null,
        });
    }
    if (fontStep) |step| {
        if (prepare) |clean| step.dependOn(clean);
        run.step.dependOn(step);
    }
    if (config.icon) |path| {
        const step = icon.addStep(b, dep, .{
            .input = b.path(path),
            .output = "assets/icon.ico",
            .name = null,
        });
        if (prepare) |clean| step.dependOn(clean);
        run.step.dependOn(step);
    }
    if (config.zon) |z| {
        const items = try b.allocator.alloc(zon.Item, z.items.len);
        for (items, z.items) |*out, item| {
            if (!core.validPath(item.path)) return error.InvalidZonPath;
            const ext = @tagName(z.format);
            out.* = .{
                .input = b.path(z.input).path(b, item.path),
                .typeName = item.typeName,
                .schema = if (item.schema) |path| b.path(path) else null,
                .output = try changeExtension(b.allocator, item.path, ext),
            };
        }
        const files = zon.addStep(b, dep, .{
            .items = items,
            .name = null,
            .prerequisite = fontStep,
        });
        for (files) |file| run.addFileArg(file);
    }
}

fn changeExtension(gpa: Allocator, path: String, ext: String) !String {
    const base = path[0 .. path.len - std.fs.path.extension(path).len];
    return std.fmt.allocPrint(gpa, "{s}.{s}", .{ base, ext });
}

// 先检查整棵目录树，再删除任何文件。保留根目录，重建空清单供失败后重试。
fn prepareAssets(io: std.Io, gpa: Allocator) !void {
    const cwd = Dir.cwd();
    var dir = try cwd.createDirPathOpen(io, "assets", .{
        .open_options = .{ .iterate = true, .follow_symlinks = false },
    });
    defer dir.close(io);
    if ((try dir.stat(io)).kind != .directory) return error.InvalidOutputDirectory;
    var entries: std.ArrayList(String) = .empty;
    var hasIndex = false;
    var walker = try dir.walk(gpa);
    defer {
        while (walker.inner.stack.items.len > 1) walker.leave(io);
        walker.deinit();
    }
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file and entry.kind != .directory) {
            std.log.err("unsafe entry in assets: {s}", .{entry.path});
            return error.InvalidOutputDirectory;
        }
        if (entry.depth() != 1) continue;
        if (std.mem.eql(u8, entry.basename, "assets.zon")) {
            if (entry.kind != .file) return error.InvalidOutputDirectory;
            hasIndex = true;
        } else try entries.append(gpa, try gpa.dupe(u8, entry.basename));
    }
    if (!hasIndex and entries.items.len != 0) {
        std.log.err("refusing to clear nonempty assets without assets.zon", .{});
        return error.MissingAssetIndex;
    }
    for (entries.items) |name| try dir.deleteTree(io, name);
    if (hasIndex) try dir.deleteFile(io, "assets.zon");
    try dir.writeFile(io, .{
        .sub_path = "assets.zon",
        .data = "",
        .flags = .{ .exclusive = true },
    });
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    const cwd = Dir.cwd();
    const cfg = args[1];
    const source = try cwd.readFileAllocOptions(io, cfg, gpa, .unlimited, .of(u8), 0);
    const ast = try std.zig.Ast.parse(gpa, source, .{ .mode = .zon });
    const tree = try std.zig.ZonGen.generate(gpa, ast, .{ .parse_str_lits = false });
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const config = std.zon.parse.fromZoir(Config, .{
        .arena = gpa,
        .ast = &ast,
        .zoir = &tree,
        .diagnostics = &diagnostics,
    }) catch |err| {
        if (err == error.ParseZon) diagnostics.log(cfg);
        return err;
    };

    if (args.len == 3 and std.mem.eql(u8, args[2], "--prepare")) {
        if (!config.full) return error.InvalidOutputDirectory;
        return prepareAssets(io, gpa);
    }
    try cwd.createDirPath(io, "assets");
    var writer = std.Io.Writer.Allocating.init(gpa);
    var serializer = std.zon.Serializer{ .writer = &writer.writer };
    var index = try serializer.beginStruct(.{});
    if (config.actions) |node| {
        // 动作名由游戏定义，保留原始字段和按键字面量，编译时由引擎校验。
        try index.fieldPrefix("actions");
        try writer.writer.writeAll(ast.getNodeSource(node.getAstNode(&tree)));
    }
    if (config.i18n) |translations| {
        try index.fieldPrefix("i18n");
        try i18n.convert(io, gpa, translations, &serializer);
    }

    var output = Output{
        .io = io,
        .gpa = gpa,
        .full = config.full,
        .ext = config.ext,
    };
    const fontFormat = if (config.font) |f| f.format else .zon;
    var listed: ?core.Manifest = null;
    if (config.atlas) |a| {
        const includeFont = if (config.font) |f| f.inAtlas else false;
        if (a.items) |items| listed = try core.imageManifest(gpa, items, cfg);
        try index.fieldPrefix("atlas");
        output.ids = try atlas.convert(io, gpa, .{
            .input = a.input,
            .output = assetsPath,
            .include = a.include,
            .exclude = a.exclude,
            .maxSize = a.maxSize,
            .circle = a.circle,
            .reserved = a.reserved,
            .images = if (config.full) null else "atlas",
            .ext = config.ext,
            .fixed = includeFont or a.fixed,
            .pages = a.pages,
            .filter = a.filter,
            .font = if (includeFont) fontPath(fontFormat) else null,
            .pngquant = a.pngquant,
        }, listed, &serializer);
    }

    if (!config.full and config.icon != null) {
        _ = try output.ids.add(gpa, "icon.ico", .shared);
    }
    if (config.audio) |a| {
        const dir = "audio";
        const files = if (a.items) |items| try gpa.alloc(String, items.len) else null;
        const opts = audio.Options{
            .input = a.input,
            .files = files,
            .include = a.include,
            .exclude = a.exclude,
            .output = dir,
            .rate = a.rate,
            .channels = a.channels,
            .quality = a.quality,
            .exe = a.exe,
            .probe = a.probe,
        };

        var names: Names = .{};
        var input = try cwd.openDir(io, a.input, .{});
        defer input.close(io);
        for (a.items orelse &.{}, 0..) |item, i| {
            if (!core.validPath(item.path)) return error.InvalidAudioPath;
            try input.access(io, item.path, .{});
            try names.add(gpa, try audio.outputName(gpa, item.path), item.name);
            files.?[i] = item.path;
        }
        try audio.convert(io, gpa, opts);
        try output.nameFiles("assets/" ++ dir, &names);
        try writeIndex(&index, "audio", output.files.items);
        output.files.clearRetainingCapacity();
    }

    if (fontFormat != .zon) {
        var names: Names = .{};
        try names.add(gpa, std.fs.path.basename(fontPath(fontFormat)), "font");
        try output.nameFiles("assets/font", &names);
    } else if (!config.full and (config.font != null or config.msdf != null)) {
        try output.checkFiles("assets/font");
    }

    if (config.tiled) |t| {
        if (t.tileSetDir.len != 0 and !core.validPath(t.tileSetDir))
            return error.InvalidTileSetDirectory;
        const dir = try core.resetOutput(io, gpa, "maps");
        const opts = tiled.Options{
            .input = t.input,
            .output = dir,
            .format = t.format,
            .terrain = t.terrain,
            .includeHiddenLayers = t.includeHiddenLayers,
            .stripNames = t.stripNames,
            .mergeTileSets = t.mergeTileSets,
            .tileSetDir = t.tileSetDir,
        };
        // 地图输入以图集目录为根，输出已在 maps 下，去掉重复的前缀。
        const prefix = "maps/";
        try tiled.convert(io, gpa, opts, listed, prefix);
        var names: Names = .{};
        for (t.items) |item| {
            if (!core.validPath(item.path)) return error.InvalidMapPath;
            const base = std.mem.cutPrefix(u8, item.path, prefix) orelse item.path;
            const path = try changeExtension(gpa, base, @tagName(t.format));
            try names.add(gpa, path, item.name);
        }
        try output.nameFiles(dir, &names);
    }
    if (config.copy) |c| {
        const dir = try core.resetOutput(io, gpa, "copy");
        var names: Names = .{};
        for (c.items) |item| {
            if (!core.validPath(item.path)) return error.InvalidCopyPath;
            try names.add(gpa, item.path, item.name);
            const src = try std.fs.path.join(gpa, &.{ c.input, item.path });
            const dst = try std.fs.path.join(gpa, &.{ dir, item.path });
            const png = std.ascii.endsWithIgnoreCase(src, ".png");
            if (item.pngquant) |q| try q.validate();
            if (!png and (item.premul or item.pngquant != null))
                return error.ExpectedPng;
            if (png or std.ascii.endsWithIgnoreCase(src, ".ico")) {
                try copy.convert(io, gpa, src, dst, item.premul, item.pngquant);
            } else try copyFile(io, src, dst);
        }
        if (c.items.len == 0 or c.include.len != 0) {
            var input = try cwd.openDir(io, c.input, .{ .iterate = true });
            defer input.close(io);
            const rules = core.PathRules.init(c.include, c.exclude);
            var walker = try rules.walk(input, gpa);
            defer walker.deinit(io);
            while (try walker.next(io)) |entry| {
                const path = try core.resourcePath(gpa, entry.path);
                if (names.paths.contains(path)) continue;
                const src = try std.fs.path.join(gpa, &.{ c.input, path });
                const dst = try std.fs.path.join(gpa, &.{ dir, path });
                const png = std.ascii.endsWithIgnoreCase(path, ".png");
                if (png or std.ascii.endsWithIgnoreCase(path, ".ico")) {
                    try copy.convert(io, gpa, src, dst, false, null);
                } else try copyFile(io, src, dst);
            }
        }
        try output.nameFiles(dir, &names);
    }
    if (config.zon) |z| {
        const dir = try core.resetOutput(io, gpa, "zon");
        var names: Names = .{};
        for (z.items, args[2..]) |item, src| {
            const path = try changeExtension(gpa, item.path, @tagName(z.format));
            try names.add(gpa, path, item.name);
            try copyFile(io, src, try std.fs.path.join(gpa, &.{ dir, path }));
        }
        try output.nameFiles(dir, &names);
    }
    if (config.full) try output.checkFiles("assets");
    try writeIndex(&index, "files", output.files.items);
    try index.end();
    try writer.writer.writeByte('\n');
    if (config.full) {
        try cwd.writeFile(io, .{ .sub_path = assetsPath, .data = writer.written() });
    } else {
        var file = try cwd.createFileAtomic(io, assetsPath, .{ .replace = true });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, writer.written());
        try file.replace(io);
    }
}

fn copyFile(io: std.Io, src: String, dst: String) !void {
    const cwd = Dir.cwd();
    if (std.fs.path.dirname(dst)) |dir| try cwd.createDirPath(io, dir);
    try cwd.copyFile(src, cwd, dst, io, .{ .replace = false });
}

const Names = struct {
    paths: std.StringHashMapUnmanaged(?String) = .empty,

    fn add(self: *Names, gpa: Allocator, path: String, name: ?String) !void {
        if (name) |key| {
            if (key.len == 0 or std.mem.indexOfScalar(u8, key, 0) != null)
                return error.InvalidResourceName;
        }
        const entry = try self.paths.getOrPut(gpa, path);
        if (entry.found_existing) {
            std.log.err("duplicate asset path: {s}", .{path});
            return error.DuplicateAssetPath;
        }
        entry.value_ptr.* = name;
    }
};

const Output = struct {
    full: bool,
    ext: bool,
    io: std.Io,
    gpa: Allocator,
    files: std.ArrayList(File) = .empty,
    ids: core.HashNames = .{},

    // 改名完成后按运行时路径检查，包含未命名文件和多个名称共用的文件。
    fn checkFiles(self: *Output, root: String) !void {
        const io = self.io;
        const gpa = self.gpa;
        var dir = try Dir.cwd().openDir(io, root, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(gpa);
        defer walker.deinit();
        const folder = std.fs.path.basename(root);
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (self.full and std.mem.endsWith(u8, entry.path, ".zon")) continue;
            const path = if (self.full)
                try gpa.dupe(u8, entry.path)
            else
                try std.mem.join(gpa, "/", &.{ folder, entry.path });
            std.mem.replaceScalar(u8, path, std.fs.path.sep, '/');
            _ = try self.ids.add(gpa, path, .shared);
        }
    }

    fn nameFiles(self: *Output, root: String, names: *Names) !void {
        try self.moveFiles(root, names);
        if (self.full) {
            try Dir.cwd().deleteTree(self.io, root);
        } else try self.checkFiles(root);
    }

    fn moveFiles(self: *Output, root: String, names: *Names) !void {
        const io = self.io;
        const gpa = self.gpa;
        const folder = std.fs.path.basename(root);
        var dir = try Dir.cwd().openDir(io, root, .{ .iterate = self.full });
        defer dir.close(io);

        // 完整模式还要收集扫描生成的文件，默认名称取转换后的相对路径。
        if (self.full) {
            var walker = try dir.walk(gpa);
            defer walker.deinit();
            while (try walker.next(io)) |entry| {
                if (entry.kind != .file) continue;
                const path = try core.resourcePath(gpa, entry.path);
                if (!names.paths.contains(path)) try names.add(gpa, path, null);
            }
        }
        const scratch = std.heap.page_allocator;
        var it = names.paths.iterator();
        while (it.next()) |entry| {
            const path = entry.key_ptr.*;
            if (!self.full and entry.value_ptr.* == null) {
                try dir.access(io, path, .{});
                continue;
            }
            const key = entry.value_ptr.* orelse path;
            const data = try dir.readFileAlloc(io, path, scratch, .unlimited);
            defer scratch.free(data);
            const ext = std.fs.path.extension(path);
            const suffix = if (self.ext) ext else "";
            const name = try core.contentName(gpa, data, suffix);
            const final = if (self.full)
                name
            else
                try std.mem.join(gpa, "/", &.{ folder, name });
            const file = try File.init(key, final, ext, data);
            try self.files.append(gpa, file);
            if (!self.full and std.mem.eql(u8, path, name)) continue;
            const dst = try std.fs.path.join(gpa, &.{ "assets", final });
            dir.renamePreserve(path, Dir.cwd(), dst, io) catch |err| {
                if (err != error.PathAlreadyExists) return err;
                try core.checkContent(io, dst, data);
                try dir.deleteFile(io, path);
            };
            if (self.full) continue;
            var parent = std.fs.path.dirname(path);
            while (parent) |p| {
                dir.deleteDir(io, p) catch |err| switch (err) {
                    error.DirNotEmpty => break,
                    else => return err,
                };
                parent = std.fs.path.dirname(p);
            }
        }
    }
};

fn writeIndex(index: *Index, key: String, files: []File) !void {
    if (files.len == 0) return;
    std.mem.sort(File, files, {}, struct {
        fn lessThan(_: void, a: File, b: File) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    for (files[1..], files[0 .. files.len - 1]) |file, prev| {
        if (std.mem.eql(u8, file.name, prev.name)) {
            std.log.err("duplicate {s} name: {s}", .{ key, file.name });
            return error.DuplicateAssetName;
        }
    }
    try index.field(key, files, .{ .emit_default_optional_fields = false });
}
