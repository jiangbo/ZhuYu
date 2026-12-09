//! 在宿主上将 ZON 转成指定类型的二进制数据。
const std = @import("std");
const Build = std.Build;

pub const Item = struct {
    input: Build.LazyPath,
    schema: ?Build.LazyPath = null, // 省略时从 ZhuYu 查找类型。
    typeName: []const u8, // 支持用点号指定嵌套声明。
    output: []const u8, // 项目内以 .bin 或 .zlib 结尾的输出路径。
};

pub const Options = struct { items: []const Item };

/// 注册 zon 命令，并按 items 顺序返回产物。
pub fn addStep(b: *Build, dep: *Build.Dependency, opt: Options) []const Build.LazyPath {
    const step = b.step("zon", "Convert ZON assets to binary and zlib");
    const items = opt.items;
    if (items.len == 0) return &.{};

    const module = b.createModule(.{
        .root_source_file = dep.path("tools/zon.zig"),
        .target = b.graph.host,
        .optimize = .safe,
    });
    const zhuOptions = b.addOptions();
    zhuOptions.addOption(enum { static, system, custom }, "font", .static);
    const zhu = b.createModule(.{ .root_source_file = dep.path("src/zhu.zig") });
    zhu.addOptions("options", zhuOptions);
    module.addImport("zhu", zhu);

    const schemas = b.graph.alloc([]const u8, items.len);
    const imports = b.graph.alloc(Build.Module.Import, items.len + 1);
    imports[0] = .{ .name = "zhu", .module = zhu };
    var importCount: usize = 1;
    var types = std.Io.Writer.Allocating.init(b.allocator);
    defer types.deinit();
    const writer = &types.writer;
    writer.writeAll("pub const types = .{\n") catch @panic("OOM");
    for (items, 0..) |item, i| {
        const name = if (item.schema) |source| blk: {
            for (items[0..i], schemas[0..i]) |previous, name| {
                if (previous.schema) |path| {
                    if (samePath(source, path)) break :blk name;
                }
            }
            const name = b.fmt("schema{d}", .{importCount});
            const schema = b.createModule(.{ .root_source_file = source });
            schema.addImport("zhu", zhu);
            imports[importCount] = .{ .name = name, .module = schema };
            importCount += 1;
            break :blk name;
        } else "zhu";
        schemas[i] = name;
        writer.print("    @import(\"{s}\")", .{name}) catch @panic("OOM");
        var parts = std.mem.splitScalar(u8, item.typeName, '.');
        while (parts.next()) |part| {
            writer.print(".{f}", .{std.zig.fmtId(part)}) catch @panic("OOM");
        }
        writer.writeAll(",\n") catch @panic("OOM");
    }
    writer.writeAll("};\n") catch @panic("OOM");
    const typeFile = b.addWriteFiles().add("zon_types.zig", types.written());
    module.addAnonymousImport("types", .{
        .root_source_file = typeFile,
        .imports = imports[0..importCount],
    });
    const tool = b.addExecutable(.{ .name = "zhuyu-zon", .root_module = module });
    const update = b.addUpdateSourceFiles();
    const outputs = b.graph.alloc(Build.LazyPath, items.len);
    var destinations: std.StringHashMapUnmanaged(void) = .empty;
    for (items, outputs, 0..) |item, *output, i| {
        std.debug.assert(!std.fs.path.isAbsolute(item.output));
        const path = b.pathResolve(&.{item.output});
        const entry = destinations.getOrPut(b.allocator, path) catch @panic("OOM");
        std.debug.assert(!entry.found_existing);
        const run = b.addRunArtifact(tool);
        run.addArg(b.fmt("{d}", .{i}));
        run.addFileArg(item.input);
        output.* = run.addOutputFileArg2(std.fs.path.basename(item.output), .{});
        update.addCopyFileToSource(output.*, item.output);
    }
    step.dependOn(&update.step);
    return outputs;
}

// 同一个类型文件只导入一次，即使多个转换使用它。
fn samePath(a: Build.LazyPath, b: Build.LazyPath) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .src_path => |p| p.owner == b.src_path.owner and
            std.mem.eql(u8, p.sub_path, b.src_path.sub_path),
        .generated => |p| p.index == b.generated.index and p.up == b.generated.up and
            std.mem.eql(u8, p.sub_path, b.generated.sub_path),
        .cwd_relative => |p| std.mem.eql(u8, p, b.cwd_relative),
        .dependency => |p| p.dependency == b.dependency.dependency and
            std.mem.eql(u8, p.sub_path, b.dependency.sub_path),
        .relative => |p| p.eql(b.relative),
    };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    std.debug.assert(args.len == 4);
    const item = try std.fmt.parseInt(usize, args[1], 10);
    inline for (@import("types").types, 0..) |T, i| {
        if (item == i) return convert(T, init, args[2], args[3]);
    }
    return error.InvalidItem;
}

fn convert(T: type, init: std.process.Init, input: []const u8, path: []const u8) !void {
    const ext = std.fs.path.extension(path);
    const compressed = std.mem.eql(u8, ext, ".zlib");
    if (!compressed and !std.mem.eql(u8, ext, ".bin")) {
        std.log.err("{s}: expected a .bin or .zlib output", .{path});
        return error.InvalidOutputExtension;
    }

    const io = init.io;
    const arena = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const src = try cwd.readFileAllocOptions(io, input, arena, .unlimited, .of(u8), 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const value = std.zon.parse.fromSlice(T, .{
        .gpa = init.gpa,
        .arena = arena,
        .source = src,
        .diagnostics = &diagnostics,
    }) catch |err| {
        if (err == error.ParseZon) diagnostics.log(input);
        return err;
    };

    const file = try cwd.createFile(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(io, &buffer);
    const out = &writer.interface;
    const codec = @import("zhu").codec;
    if (compressed) {
        const flate = std.compress.flate;
        var window: [flate.max_window_len]u8 = undefined;
        var compressor = try flate.Compress.init(out, &window, .zlib, .best);
        try codec.encode(&compressor.writer, value);
        try compressor.finish();
    } else {
        try codec.encode(out, value);
    }
    try out.flush();
}
