//! 将 MP3/WAV 转为 Ogg Vorbis，按需转换 OGG，其他文件原样拷贝。
const std = @import("std");

const Build = std.Build;
const Dependency = Build.Dependency;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    input: []const u8 = "raw-assets/audio", // 相对于游戏项目，递归扫描。
    output: []const u8 = "assets/audio", // 工具独占的输出目录，每次清空重建。
    rate: u32 = 44100, // MP3/WAV/OGG 的目标采样率，需与游戏输出一致。
    channels: ?enum(u8) { mono = 1, stereo = 2 } = null, // 默认保留源声道数。
    quality: ?i8 = null, // Vorbis 质量（-1 到 10），为空时使用编码器默认。
    exe: []const u8 = "ffmpeg",
    probe: []const u8 = "ffprobe",
    name: ?[]const u8 = "audio", // null 时不注册独立命令。
};

// 执行此步骤时才扫描音频并调用 FFmpeg。
pub fn addStep(b: *Build, dep: *Dependency, options: Options) *Build.Step {
    const input = b.root.joinString(b.allocator, options.input) catch
        @panic("out of memory");
    const output = b.root.joinString(b.allocator, options.output) catch
        @panic("out of memory");
    const config = b.addOptions();
    const channels = if (options.channels) |ch| @backingInt(ch) else null;
    config.addOption([]const u8, "input", input);
    config.addOption([]const u8, "output", output);
    config.addOption(u32, "rate", options.rate);
    config.addOption(?u8, "channels", channels);
    config.addOption(?i8, "quality", options.quality);
    config.addOption([]const u8, "exe", options.exe);
    config.addOption([]const u8, "probe", options.probe);
    const tool = b.addExecutable(.{
        .name = "zhuyu-audio",
        .root_module = b.createModule(.{
            .root_source_file = dep.path("tools/audio.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    tool.root_module.addOptions("options", config);
    const step = b.addRunArtifact(tool);
    step.setCwd(b.path("."));
    // 每次生成都重新扫描，移除源目录已删除的音频。
    step.has_side_effects = true;
    if (options.name) |name| {
        b.step(name, "Convert and copy audio assets").dependOn(&step.step);
    }
    return &step.step;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.arena.allocator();
    const options = @import("options");
    const format = std.fmt.comptimePrint;
    const rate = format("{d}", .{options.rate});
    const probeRate = "sample_rate=" ++ rate;
    const chArg: ?[]const u8 = if (options.channels) |n| format("{d}", .{n}) else null;
    const probeChannels: ?[]const u8 = if (chArg) |ch| "channels=" ++ ch else null;
    const cwd = Dir.cwd();
    var input = try cwd.openDir(io, options.input, .{ .iterate = true });
    defer input.close(io);
    var walker = try input.walk(gpa);
    defer walker.deinit();

    // 输出目录由工具独占，每次清空后直接生成。
    try cwd.deleteTree(io, options.output);
    try cwd.createDirPath(io, options.output);
    var converted: usize = 0;
    var copied: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const extension = std.fs.path.extension(entry.path);
        const encode = std.ascii.eqlIgnoreCase(extension, ".mp3") or
            std.ascii.eqlIgnoreCase(extension, ".wav");
        const ogg = std.ascii.eqlIgnoreCase(extension, ".ogg");
        const source = try std.fs.path.join(gpa, &.{ options.input, entry.path });
        const relative = if (encode)
            try std.fmt.allocPrint(gpa, "{s}.ogg", .{
                entry.path[0 .. entry.path.len - extension.len],
            })
        else
            entry.path;
        const destination = try std.fs.path.join(gpa, &.{ options.output, relative });
        try cwd.createDirPath(io, std.fs.path.dirname(destination).?);

        // 已有 OGG 符合目标采样率和声道数时直接拷贝。
        var convert = encode;
        if (ogg) {
            const info = try run(gpa, io, &.{
                options.probe,
                "-v",
                "error",
                "-select_streams",
                "a:0",
                "-show_entries",
                "stream=sample_rate,channels",
                "-of",
                "default=noprint_wrappers=1",
                source,
            });
            var matchesRate = false;
            var matchesChannels = probeChannels == null;
            var lines = std.mem.tokenizeAny(u8, info, "\r\n");
            while (lines.next()) |line| {
                matchesRate = matchesRate or std.mem.eql(u8, line, probeRate);
                if (probeChannels) |expected| {
                    if (std.mem.eql(u8, line, expected)) matchesChannels = true;
                }
            }
            convert = !matchesRate or !matchesChannels;
        }

        if (convert) {
            // 固定输出 Vorbis；拒绝覆盖同名资源，不等待终端输入。
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(gpa, &.{
                options.exe, "-nostdin", "-v",   "error",     "-n",  "-i", source,
                "-map",      "0:a:0",    "-c:a", "libvorbis", "-ar", rate,
            });
            if (chArg) |ch| try argv.appendSlice(gpa, &.{ "-ac", ch });
            if (options.quality) |q| {
                try argv.appendSlice(gpa, &.{ "-q:a", format("{d}", .{q}) });
            }
            try argv.append(gpa, destination);
            _ = try run(gpa, io, argv.items);
            converted += 1;
            std.log.info("converted {s} -> {s}", .{ entry.path, relative });
        } else {
            // MIDI 和其他格式原样保留；与转码结果同名时直接报错。
            try cwd.copyFile(source, cwd, destination, io, .{ .replace = false });
            copied += 1;
            std.log.info("copied {s}", .{entry.path});
        }
    }
    std.log.info("converted {} files, copied {} files, rate={s}", .{
        converted, copied, rate,
    });
}

// 两种外部命令共用退出检查，失败时显示原始错误并停止生成。
fn run(gpa: Allocator, io: std.Io, argv: []const []const u8) ![]const u8 {
    const result = try std.process.run(gpa, io, .{ .argv = argv });
    if (!result.term.success()) {
        std.log.err("{s} {f}: {s}", .{ argv[0], result.term, result.stderr });
        return error.AudioCommandFailed;
    }
    return result.stdout;
}
