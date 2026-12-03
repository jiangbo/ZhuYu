const std = @import("std");
const Build = std.Build;

// 按引擎的 append 选项生成附有资源包的桌面程序。
pub fn addStep(
    b: *Build,
    dep: *Build.Dependency,
    exe: *Build.Step.Compile,
    pack: Build.LazyPath,
) Build.LazyPath {
    const target = exe.rootModuleTarget();
    if (target.os.tag != .windows and target.os.tag != .macos and
        (target.os.tag != .linux or target.abi.isAndroid()))
        return exe.getEmittedBin();
    const option = dep.builder.user_input_options.get("append") orelse
        return exe.getEmittedBin();
    if (!std.mem.eql(u8, option.scalar, "true")) return exe.getEmittedBin();

    const tool = b.addExecutable(.{
        .name = "zhuyu-append",
        .root_module = b.createModule(.{
            .root_source_file = dep.path("sdk/append.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    const run = b.addRunArtifact(tool);
    run.addArtifactArg(exe);
    run.addFileArg(pack);
    const name = b.fmt("{s}-packed{s}", .{ exe.name, target.exeFileExt() });
    return run.addOutputFileArg(name);
}

// 参数依次为原始程序、资源包、输出程序。
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    std.debug.assert(args.len == 4);
    const cwd = std.Io.Dir.cwd();
    const exe = try cwd.openFile(io, args[1], .{});
    defer exe.close(io);
    const pack = try cwd.openFile(io, args[2], .{});
    defer pack.close(io);
    // 追加模式直接读取包尾索引，输入必须是未压缩的 ZhuYu 资源包。
    var footer: [12]u8 = undefined;
    const size = try pack.length(io);
    if (size < footer.len) return error.InvalidAssetPack;
    const len = try pack.readPositionalAll(io, &footer, size - footer.len);
    if (len != footer.len or !std.mem.eql(u8, footer[8..], "b0b0") or
        std.mem.readInt(u32, footer[4..8], .little) != size)
        return error.InvalidAssetPack;

    const output = try cwd.createFile(io, args[3], .{
        .permissions = .executable_file,
    });
    defer output.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = output.writer(io, &buffer);

    // 依次复制程序和资源包，原始输入文件保持不变。
    for ([_]std.Io.File{ exe, pack }) |file| {
        var reader = file.reader(io, &.{});
        _ = try writer.interface.sendFileAll(&reader, .unlimited);
    }
    try writer.flush();
    std.log.info("appended assets to executable: {s}", .{args[3]});
}
