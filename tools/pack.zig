const std = @import("std");
const zhu = @import("zhu");
const core = @import("core.zig");
const Build = std.Build;

pub const Options = struct {
    assets: []const u8 = "assets", // 相对于游戏项目的资源目录。
    include: []const []const u8 = &.{}, // 相对于 assets，为空时包含全部。
    exclude: []const []const u8 = &.{}, // 相对于 assets；文件精确匹配，目录以 / 结尾。
    output: ?[]const u8 = null, // 相对 assets，默认 assets.pack 或 assets.zpk。
    metadata: ?[]const u8 = null, // 相对于项目根目录的 ZON 索引路径。
    zpk: bool = false,
};

// 注册 pack 命令，并返回可供其他构建步骤使用的资源包。
pub fn addStep(b: *Build, dep: *Build.Dependency, options: Options) Build.LazyPath {
    const rawName = "assets.pack";
    const zpkName = "assets.zpk";
    const outputName = options.output orelse if (options.zpk) zpkName else rawName;
    std.debug.assert(!std.fs.path.isAbsolute(outputName));
    const dest = b.pathResolve(&.{ options.assets, outputName });
    const name = std.fs.path.basename(dest);
    const outputPath = relativeAssetPath(b, options.assets, dest);
    const defaultOutput = std.mem.eql(u8, outputPath, rawName) or
        std.mem.eql(u8, outputPath, zpkName);
    var exclude: std.ArrayList([]const u8) = .empty;
    exclude.appendSlice(b.allocator, options.exclude) catch @panic("OOM");
    if (defaultOutput) {
        // 切换打包格式时排除两种默认产物。
        exclude.appendSlice(b.allocator, &.{ rawName, zpkName }) catch @panic("OOM");
    } else exclude.append(b.allocator, outputPath) catch @panic("OOM");
    if (options.metadata) |metadata| {
        const indexPath = relativeAssetPath(b, options.assets, metadata);
        exclude.append(b.allocator, indexPath) catch @panic("OOM");
    }
    const config = b.addOptions();
    config.addOption([]const []const u8, "include", options.include);
    config.addOption([]const []const u8, "exclude", exclude.items);
    const tool = b.addExecutable(.{
        .name = "zhuyu-pack",
        .root_module = b.createModule(.{
            .root_source_file = dep.path("tools/pack.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    tool.root_module.addOptions("options", config);
    tool.root_module.addImport("zhu", dep.module("zhu_tool"));
    const pack = b.addRunArtifact(tool);
    // 打包命令每次读取当前资源，不登记资源变化依赖。
    pack.has_side_effects = true;
    pack.addDirectoryArg(b.path(options.assets));
    const output = pack.addOutputFileArg2(name, .{});
    const update = b.addUpdateSourceFiles();
    update.addCopyFileToSource(output, dest);
    if (options.metadata) |metadata| {
        const index = pack.addOutputFileArg2("metadata/pack.zon", .{});
        update.addCopyFileToSource(index, metadata);
    } else pack.addArg("");
    pack.addArg(outputPath);
    pack.addArg(if (options.zpk) "true" else "false");

    b.step("pack", "Pack assets").dependOn(&update.step);
    return output;
}

fn relativeAssetPath(b: *std.Build, assets: []const u8, path: []const u8) []const u8 {
    const gpa = b.allocator;
    const root = b.root.joinString(gpa, ".") catch @panic("OOM");
    const relative = std.fs.path.relativeAlloc(gpa, root, null, assets, path) catch
        @panic("OOM");
    return core.resourcePath(gpa, relative) catch @panic("OOM");
}

const Metadata = struct {
    path: []const u8,
    size: u32,
    zpkSize: ?u32,
    crc: u32,
    files: []const File,

    const File = struct { id: zhu.assets.Id, offset: u32, size: u32 };
};

// 路径仅供打包时读取和计算哈希，偏移指向资源包内的文件内容。
const Entry = struct {
    path: []const u8,
    hash: zhu.assets.Id, // 收集文件时计算并检查，写索引时直接使用。
    offset: u32 = 0,
    size: u32 = 0,

    // 固定文件顺序，让相同输入生成相同的资源包，并支持运行时按 id 二分查找。
    fn lessThan(_: void, a: Entry, b: Entry) bool {
        return a.hash < b.hash;
    }
};

// 筛选规则由构建配置传入，路径和压缩设置由命令行传入。
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);

    if (args.len != 3 and args.len != 6) return error.InvalidArguments;
    const configured = args.len == 6;
    const metadata = configured and args[3].len != 0;
    const compressed = configured and std.mem.eql(u8, args[5], "true");
    const options = @import("options");
    const rules = core.PathRules.init(options.include, options.exclude);
    const cwd = std.Io.Dir.cwd();
    var assets = try cwd.openDir(io, args[1], .{ .iterate = true });
    defer assets.close(io);
    var walker = try rules.walk(assets, allocator);
    defer walker.deinit(io);

    var entries: std.ArrayList(Entry) = .empty;
    // 写入产物前检查路径哈希，发生冲突时指出两个文件。
    var pathsByHash: std.AutoHashMapUnmanaged(zhu.assets.Id, []const u8) = .empty;
    while (try walker.next(io)) |file| {
        const path = try core.resourcePath(allocator, file.path);
        const hash = zhu.assets.id(path);
        const entry = try pathsByHash.getOrPut(allocator, hash);
        if (entry.found_existing) {
            const other = entry.value_ptr.*;
            std.log.err("hash {x} collision: {s}, {s}", .{ hash, other, path });
            return error.AssetHashConflict;
        }
        entry.value_ptr.* = path;
        try entries.append(allocator, .{ .path = path, .hash = hash });
    }
    std.mem.sort(Entry, entries.items, {}, Entry.lessThan);

    const output = try cwd.createFile(io, args[2], .{});
    defer output.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = output.writer(io, &buffer);
    if (compressed) {
        try writer.interface.writeAll("ZPK0");
        try writer.interface.writeInt(u32, 0, .little);
    }
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var encoder: ?std.compress.flate.Compress = if (compressed)
        try .init(&writer.interface, &window, .zlib, .best)
    else
        null;
    const bytes = if (encoder) |*v| &v.writer else &writer.interface;

    var archiveSize: u32 = 0; // 解压后的资源包大小。
    for (entries.items) |*entry| {
        entry.offset = archiveSize;

        const file = try assets.openFile(io, entry.path, .{});
        defer file.close(io);
        var reader = file.reader(io, &.{});
        entry.size = @intCast(try bytes.sendFileAll(&reader, .unlimited));
        archiveSize += entry.size;
    }

    // 每条索引 12 字节，整数采用小端序。
    var crc = std.hash.Crc32.init();
    for (entries.items) |entry| {
        var index: [12]u8 = undefined;
        std.mem.writeInt(u32, index[0..4], entry.hash, .little);
        std.mem.writeInt(u32, index[4..8], entry.offset, .little);
        std.mem.writeInt(u32, index[8..12], entry.size, .little);
        try bytes.writeAll(&index);
        crc.update(&index);
        archiveSize += index.len;
    }
    // CRC32 放在原包尾前，覆盖索引、文件数量和包大小。
    archiveSize += 16;
    var sizes: [8]u8 = undefined;
    std.mem.writeInt(u32, sizes[0..4], @intCast(entries.items.len), .little);
    std.mem.writeInt(u32, sizes[4..8], archiveSize, .little);
    crc.update(&sizes);
    const checksum = crc.final();
    try bytes.writeInt(u32, checksum, .little);
    try bytes.writeAll(&sizes);
    try bytes.writeAll("b0b0");
    if (encoder) |*value| try value.finish();
    try writer.flush();
    if (compressed) try output.writePositionalAll(io, sizes[4..8], 4);
    std.log.info("packed {} files into {s}", .{ entries.items.len, args[2] });

    if (metadata) {
        const files = try allocator.alloc(Metadata.File, entries.items.len);
        for (entries.items, files) |entry, *file| {
            file.* = .{
                .id = entry.hash,
                .offset = entry.offset,
                .size = entry.size,
            };
        }
        if (std.fs.path.dirname(args[3])) |dir| try cwd.createDirPath(io, dir);
        const file = try cwd.createFile(io, args[3], .{});
        defer file.close(io);
        var buf: [4096]u8 = undefined;
        var out = file.writer(io, &buf);
        const config: Metadata = .{
            .path = args[4],
            .size = archiveSize,
            .zpkSize = if (compressed) @intCast(try output.length(io)) else null,
            .crc = checksum,
            .files = files,
        };
        try std.zon.stringify.serialize(config, .{}, &out.interface);
        try out.flush();
    }
}
