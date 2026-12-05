const std = @import("std");
const Build = std.Build;
const Compile = Build.Step.Compile;

// 使用 zon 中的微软 SDK，为 MSVC 构建配置头文件和真实运行库。
pub fn add(
    b: *std.Build,
    zhu: *std.Build.Module,
    sokol: *Compile,
) !std.Build.LazyPath {
    const arch = switch (zhu.resolved_target.?.result.cpu.arch) {
        .x86 => "x86",
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        else => return error.UnsupportedWindowsArch,
    };
    const sdk = try b.dependencyLazy("sdk_windows", .{});
    // 引擎中的 C 导入与 Sokol 使用同一组头文件。
    for ([_]*std.Build.Module{ zhu, sokol.root_module }) |module| {
        inline for (.{
            "crt/include",
            "sdk/include/ucrt",
            "sdk/include/um",
            "sdk/include/shared",
        }) |path| {
            module.addSystemIncludePath(sdk.path(path));
        }
    }

    // 最终程序和 Sokol 共用 libc 配置，库目录随目标架构选择。
    const root = try sdk.builder.root.joinString(b.allocator, "");
    const text = b.fmt(
        "include_dir={0s}/sdk/include/ucrt\n" ++
            "sys_include_dir={0s}/crt/include\n" ++
            "crt_dir={0s}/sdk/lib/ucrt/{1s}\n" ++
            "msvc_lib_dir={0s}/crt/lib/{1s}\n" ++
            "kernel32_lib_dir={0s}/sdk/lib/um/{1s}\n" ++
            "cc_dir=\ndarwin_sdk_dir=\n",
        .{ root, arch },
    );
    const files = b.addWriteFiles();
    const file = files.add("windows-libc.txt", text);
    sokol.setLibCFile(file);
    return file;
}

// 由链接步骤将应用图标写入 exe。
pub fn addIcon(b: *Build, module: *Build.Module, icon: Build.LazyPath) void {
    const files = b.addWriteFiles();
    _ = files.addCopyFile(icon, "icon.ico");
    const rc = files.add("icon.rc", "1 ICON \"icon.ico\"\n");
    const dir = files.getDirectory();
    module.addWin32ResourceFile(.{ .file = rc, .include_paths = &.{dir} });
}

// 组装可以直接运行的程序和资源目录。
pub fn addPackage(b: *Build, exe: *Compile, assets: ?Build.LazyPath) *Build.Step {
    std.debug.assert(exe.rootModuleTarget().os.tag == .windows);
    const files = b.addWriteFiles();
    _ = files.addCopyFile(exe.getEmittedBin(), b.fmt("{s}.exe", .{exe.name}));
    if (assets) |dir| _ = files.addCopyDirectory(dir, "assets", .{});
    const install = b.addInstallDirectory(.{
        .source_dir = files.getDirectory(),
        .install_dir = .prefix,
        .install_subdir = b.fmt("pkg/windows/{s}", .{exe.name}),
    });
    return &install.step;
}
