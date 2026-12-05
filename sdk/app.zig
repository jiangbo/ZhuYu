const std = @import("std");
const Build = std.Build;

// Android、iOS 和 macOS 组包共用的应用信息。
pub const Info = struct {
    id: []const u8,
    label: []const u8,
    versionCode: u32,
    versionName: []const u8,
    icon: ?std.Build.LazyPath, // 已转换为目标平台的图标格式。
};

pub const Bundle = struct {
    directory: Build.LazyPath,
    ready: ?*Build.Step = null,
    name: []const u8,
    suffix: []const u8 = "",
    executable: ?[]const u8 = null,
    outputDir: []const u8,

    pub fn rootName(bundle: Bundle, b: *Build) []const u8 {
        return b.fmt("{s}{s}", .{ bundle.name, bundle.suffix });
    }
};

// 组装可执行文件及其旁边的外部资产。
pub fn addExecutableBundle(
    b: *Build,
    exe: *Build.Step.Compile,
    assets: ?Build.LazyPath,
    outputDir: []const u8,
) Bundle {
    const files = b.addWriteFiles();
    const extension = exe.rootModuleTarget().exeFileExt();
    const executable = b.fmt("{s}{s}", .{ exe.name, extension });
    _ = files.addCopyFile(exe.getEmittedBin(), executable);
    if (assets) |dir| _ = files.addCopyDirectory(dir, "assets", .{});
    return .{
        .directory = files.getDirectory(),
        .name = exe.name,
        .executable = executable,
        .outputDir = outputDir,
    };
}

// 在构建宿主上归档应用目录。
pub fn addArchive(
    b: *Build,
    dep: *Build.Dependency,
    bundle: Bundle,
    version: ?[]const u8,
) *Build.Step {
    const tool = b.addExecutable(.{
        .name = "zhuyu-zip",
        .root_module = b.createModule(.{
            .root_source_file = dep.path("sdk/zip.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
    const run = b.addRunArtifact(tool);
    if (bundle.ready) |step| {
        run.step.dependOn(step);
        // 安装目录的内容变化不会改变归档步骤的缓存键。
        run.has_side_effects = true;
    }
    run.addDirectoryArg2(bundle.directory, .{});
    run.addArg(bundle.rootName(b));
    run.addArg(bundle.executable orelse "");
    const filename = if (version) |text|
        b.fmt("{s}-{s}.zip", .{ bundle.name, text })
    else
        b.fmt("{s}.zip", .{bundle.name});
    const archive = run.addOutputFileArg(filename);
    const path = b.pathJoin(&.{ bundle.outputDir, filename });
    return &b.addInstallFile(archive, path).step;
}

// 转义写入 Manifest 或 Info.plist 的字符串。
pub fn xmlText(b: *std.Build, value: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    for (value) |char| {
        switch (char) {
            '&' => try result.appendSlice(b.allocator, "&amp;"),
            '<' => try result.appendSlice(b.allocator, "&lt;"),
            '>' => try result.appendSlice(b.allocator, "&gt;"),
            '"' => try result.appendSlice(b.allocator, "&quot;"),
            '\'' => try result.appendSlice(b.allocator, "&apos;"),
            else => try result.append(b.allocator, char),
        }
    }
    return result.toOwnedSlice(b.allocator);
}
