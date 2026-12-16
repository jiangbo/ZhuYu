//! 可选的标准资源管线。只注册 res，普通构建直接读取生成的 assets.zon。
//! 每个启用的工具只清空自己的专用目录，不清空 assets 根目录。
//! 全部资源生成成功后原子替换清单。资源文件直接写入，失败时不回滚。
//! 失败后可能留下部分产物，修正输入并重新执行 zig build res 后再使用。
const std = @import("std");
const core = @import("core.zig");
const atlas = @import("atlas.zig");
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
const Item = struct { path: String, name: ?String = null };
const File = struct {
    name: String,
    path: String,
    size: ?struct { x: u32, y: u32 } = null,

    fn init(name: String, path: String, data: String) !File {
        var file = File{ .name = name, .path = path };
        if (!std.ascii.endsWithIgnoreCase(path, ".png")) return file;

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
    output: String = "assets/assets.zon",
};

// 只声明要运行的工具。输入目录相对于项目，条目路径相对于工具的输入目录。
const Config = struct {
    actions: ?std.zig.Zoir.Node.Index = null,
    // 两种字体共用默认图片目录 assets/font，独立工具才允许指定 images。
    font: ?struct {
        font: String,
        input: ?String = null,
        all: bool = false,
        size: u16,
        maxSize: u32 = 1024,
        fixed: bool = false,
        antialias: bool = false,
        output: String = core.fontOutput,
    } = null,
    msdf: ?struct {
        font: String,
        input: ?String = null,
        exe: String = "msdf-atlas-gen",
        size: u16,
        maxSize: u32 = 1024,
        spacing: u8 = 1,
        output: String = core.fontOutput,
    } = null,
    icon: ?String = null,
    atlas: ?struct {
        input: String = "raw-assets",
        items: ?[]const core.ImageEntry = null,
        include: []const String = &.{},
        exclude: []const String = &.{},
        maxSize: u32 = 1024,
        fixed: bool = false,
        pages: u8 = 0,
        filter: atlas.Filter = .nearest,
        font: ?String = null,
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
    run.addArgs(&.{ opt.input, opt.output });
    b.step("res", "Generate game assets and assets.zon").dependOn(&run.step);

    if (config.font != null and config.msdf != null) return error.ConflictingFonts;
    var fontStep: ?*Build.Step = null;
    if (config.font) |f| {
        fontStep = try font.addStep(b, dep, .{
            .font = f.font,
            .input = f.input,
            .all = f.all,
            .size = f.size,
            .maxSize = f.maxSize,
            .fixed = f.fixed,
            .antialias = f.antialias,
            .output = f.output,
            .exclude = &.{opt.output},
            .name = null,
        });
    }
    if (config.msdf) |f| {
        fontStep = msdf.addStep(b, dep, .{
            .font = f.font,
            .input = f.input,
            .exe = f.exe,
            .size = f.size,
            .maxSize = f.maxSize,
            .spacing = f.spacing,
            .output = f.output,
            .exclude = &.{opt.output},
            .name = null,
        });
    }
    if (fontStep) |step| run.step.dependOn(step);
    if (config.icon) |path| {
        run.step.dependOn(icon.addStep(b, dep, .{
            .input = b.path(path),
            .output = "assets/icon.ico",
            .name = null,
        }));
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

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    const cwd = Dir.cwd();
    const cfg = args[1];
    const assetsPath = args[2];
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

    if (std.fs.path.dirname(assetsPath)) |dir| try cwd.createDirPath(io, dir);
    var file = try cwd.createFileAtomic(io, assetsPath, .{ .replace = true });
    defer file.deinit(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.file.writer(io, &buffer);
    var serializer = std.zon.Serializer{ .writer = &writer.interface };
    var index = try serializer.beginStruct(.{});
    if (config.actions) |node| {
        // 动作名由游戏定义，保留原始字段和按键字面量，编译时由引擎校验。
        try index.fieldPrefix("actions");
        try writer.interface.writeAll(ast.getNodeSource(node.getAstNode(&tree)));
    }

    var output = Output{ .io = io, .gpa = gpa };
    var listed: ?core.Manifest = null;
    if (config.atlas) |a| {
        if (a.items) |items| listed = try core.imageManifest(gpa, items, cfg);
        try index.fieldPrefix("atlas");
        output.ids = try atlas.convert(io, gpa, .{
            .input = a.input,
            .output = assetsPath,
            .include = a.include,
            .exclude = a.exclude,
            .maxSize = a.maxSize,
            .fixed = a.fixed,
            .pages = a.pages,
            .filter = a.filter,
            .font = a.font,
            .pngquant = a.pngquant,
        }, listed, &serializer);
    }

    const hasFont = config.font != null or config.msdf != null;
    if (hasFont) try output.checkFiles("assets/font");
    if (config.icon != null) _ = try output.ids.add(gpa, "icon.ico", .shared);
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
        try output.writeIndex(&index, "audio");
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
        for (z.items, args[3..]) |item, src| {
            const path = try changeExtension(gpa, item.path, @tagName(z.format));
            try names.add(gpa, path, item.name);
            try copyFile(io, src, try std.fs.path.join(gpa, &.{ dir, path }));
        }
        try output.nameFiles(dir, &names);
    }
    try output.writeIndex(&index, "files");
    try index.end();
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
    try file.replace(io);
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
    io: std.Io,
    gpa: Allocator,
    files: std.ArrayList(File) = .empty,
    ids: core.AssetIds = .{},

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
            const path = try std.mem.join(gpa, "/", &.{ folder, entry.path });
            std.mem.replaceScalar(u8, path, std.fs.path.sep, '/');
            _ = try self.ids.add(gpa, path, .shared);
        }
    }

    // 未命名文件保留转换后的相对路径。只对命名文件计算内容哈希并就地改名。
    fn nameFiles(self: *Output, root: String, names: *Names) !void {
        const io = self.io;
        const gpa = self.gpa;
        const folder = std.fs.path.basename(root);
        var dir = try Dir.cwd().openDir(io, root, .{});
        defer dir.close(io);
        const scratch = std.heap.page_allocator;
        var it = names.paths.iterator();
        while (it.next()) |entry| {
            const path = entry.key_ptr.*;
            const key = entry.value_ptr.* orelse {
                try dir.access(io, path, .{});
                continue;
            };
            const data = try dir.readFileAlloc(io, path, scratch, .unlimited);
            defer scratch.free(data);
            const name = try core.contentName(gpa, data, std.fs.path.extension(path));
            const final = try std.mem.join(gpa, "/", &.{ folder, name });
            try self.files.append(gpa, try File.init(key, final, data));
            if (std.mem.eql(u8, path, name)) continue;
            dir.renamePreserve(path, dir, name, io) catch |err| switch (err) {
                error.PathAlreadyExists => {
                    // 相同内容共享文件，哈希碰撞不能覆盖已有资源。
                    const old = try dir.readFileAlloc(io, name, scratch, .unlimited);
                    defer scratch.free(old);
                    if (!std.mem.eql(u8, old, data)) return error.AssetHashConflict;
                    try dir.deleteFile(io, path);
                },
                else => return err,
            };
            var parent = std.fs.path.dirname(path);
            while (parent) |p| {
                dir.deleteDir(io, p) catch |err| switch (err) {
                    error.DirNotEmpty => break,
                    else => return err,
                };
                parent = std.fs.path.dirname(p);
            }
        }
        try self.checkFiles(root);
    }

    fn writeIndex(self: *Output, index: *Index, key: String) !void {
        const files = self.files.items;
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
        self.files.clearRetainingCapacity();
    }
};
