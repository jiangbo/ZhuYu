//! 将 MP3/WAV 转为 Ogg Vorbis，按需转换 OGG，其他文件原样拷贝。
const std = @import("std");
const core = @import("core.zig");

const Build = std.Build;
const Dependency = Build.Dependency;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    input: []const u8 = "raw-assets/audio", // 相对于游戏项目。
    /// 相对于 input；null 扫描目录，非 null 时优先处理列出的文件。
    files: ?[]const []const u8 = null,
    include: []const []const u8 = &.{}, // 有清单时仅额外扫描这些路径。
    exclude: []const []const u8 = &.{}, // 只筛选扫描结果，不排除清单中的文件。
    output: []const u8 = "audio", // 相对于 assets 的专用输出目录，生成前清空。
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
    const config = b.addOptions();
    const channels = if (options.channels) |ch| @backingInt(ch) else null;
    config.addOption([]const u8, "input", input);
    config.addOption(?[]const []const u8, "files", options.files);
    config.addOption([]const []const u8, "include", options.include);
    config.addOption([]const []const u8, "exclude", options.exclude);
    config.addOption([]const u8, "output", options.output);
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
    try convert(io, gpa, .{
        .input = options.input,
        .files = options.files,
        .include = options.include,
        .exclude = options.exclude,
        .output = options.output,
        .rate = options.rate,
        .channels = if (options.channels) |n| @fromBackingInt(n) else null,
        .quality = options.quality,
        .exe = options.exe,
        .probe = options.probe,
    });
}

fn needsEncoding(ext: []const u8) bool {
    return std.ascii.eqlIgnoreCase(ext, ".mp3") or std.ascii.eqlIgnoreCase(ext, ".wav");
}

pub fn outputName(gpa: Allocator, path: []const u8) ![]const u8 {
    const ext = std.fs.path.extension(path);
    if (!needsEncoding(ext)) return path;
    return std.fmt.allocPrint(gpa, "{s}.ogg", .{path[0 .. path.len - ext.len]});
}

pub fn convert(io: std.Io, gpa: Allocator, options: Options) !void {
    const rate = try std.fmt.allocPrint(gpa, "{d}", .{options.rate});
    const probeRate = try std.fmt.allocPrint(gpa, "sample_rate={s}", .{rate});
    const chArg: ?[]const u8 = if (options.channels) |ch|
        try std.fmt.allocPrint(gpa, "{d}", .{@backingInt(ch)})
    else
        null;
    const probeChannels = if (chArg) |ch|
        try std.fmt.allocPrint(gpa, "channels={s}", .{ch})
    else
        null;
    const cwd = Dir.cwd();
    var input = try cwd.openDir(io, options.input, .{ .iterate = true });
    defer input.close(io);

    var files: std.StringHashMapUnmanaged(void) = .empty;
    defer files.deinit(gpa);
    if (options.files) |listed| {
        for (listed) |path| {
            if (!core.validPath(path)) return error.InvalidAudioPath;
            const entry = try files.getOrPut(gpa, path);
            if (entry.found_existing) {
                std.log.err("duplicate audio path: {s}", .{path});
                return error.DuplicateAudioPath;
            }
        }
    }
    if (options.files == null or options.include.len != 0) {
        const rules = core.PathRules.init(options.include, options.exclude);
        var walker = try rules.walk(input, gpa);
        defer walker.deinit(io);
        while (try walker.next(io)) |entry| {
            const path = try core.resourcePath(gpa, entry.path);
            try files.put(gpa, path, {});
        }
    }

    const output = try core.resetOutput(io, gpa, options.output);
    var converted: usize = 0;
    var copied: usize = 0;
    var paths = files.keyIterator();
    while (paths.next()) |key| {
        const path = key.*;
        const extension = std.fs.path.extension(path);
        const ogg = std.ascii.eqlIgnoreCase(extension, ".ogg");
        const source = try std.fs.path.join(gpa, &.{ options.input, path });
        const relative = try outputName(gpa, path);
        const destination = try std.fs.path.join(gpa, &.{ output, relative });
        try cwd.createDirPath(io, std.fs.path.dirname(destination).?);

        // 已有 OGG 符合目标采样率和声道数时直接拷贝。
        var encode = needsEncoding(extension);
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
            encode = !matchesRate or !matchesChannels;
        }

        if (encode) {
            // 固定输出 Vorbis；拒绝覆盖同名资源，不等待终端输入。
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(gpa, &.{
                options.exe, "-nostdin", "-v",   "error",     "-n",  "-i", source,
                "-map",      "0:a:0",    "-c:a", "libvorbis", "-ar", rate,
            });
            if (chArg) |ch| try argv.appendSlice(gpa, &.{ "-ac", ch });
            if (options.quality) |q| {
                const quality = try std.fmt.allocPrint(gpa, "{d}", .{q});
                try argv.appendSlice(gpa, &.{ "-q:a", quality });
            }
            // 固定 Ogg 流序号，重复转码相同输入时保持文件内容和哈希稳定。
            try argv.appendSlice(gpa, &.{ "-fflags", "+bitexact", destination });
            _ = try run(gpa, io, argv.items);
            converted += 1;
            std.log.info("converted {s} -> {s}", .{ path, relative });
        } else {
            // MIDI 和其他格式原样保留；与转码结果同名时直接报错。
            try cwd.copyFile(source, cwd, destination, io, .{ .replace = false });
            copied += 1;
            std.log.info("copied {s}", .{path});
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
