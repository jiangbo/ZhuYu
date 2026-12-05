const std = @import("std");
const App = @import("app.zig");
const Build = std.Build;

// 头文件来自 SDK 材料，精简链接描述独立维护，运行时加载系统框架。
pub fn add(
    b: *std.Build,
    zhu: *std.Build.Module,
    sokol: *std.Build.Step.Compile,
) !std.Build.LazyPath {
    const sdk = try b.dependencyLazy("sdk_macos", .{});
    for ([_]*std.Build.Module{ zhu, sokol.root_module }) |module| {
        module.addSystemIncludePath(sdk.path("usr/include"));
        module.addSystemFrameworkPath(b.path(
            "sdk/defs/macos/System/Library/Frameworks",
        ));
        module.addLibraryPath(b.path("sdk/defs/macos/usr/lib"));
        module.addLibraryPath(sdk.path("usr/lib"));
    }
    // 精简 TBD 不包含重导出链，直接链接 Sokol 实际引用的框架和运行库。
    zhu.linkFramework("Foundation", .{});
    zhu.linkFramework("CoreFoundation", .{});
    const file = try libcFile(b, sdk);
    sokol.setLibCFile(file);
    return file;
}

// libc 和 SDK 版本属于最终编译步骤，不能仅通过模块的搜索路径传递。
fn libcFile(b: *std.Build, dependency: *std.Build.Dependency) !std.Build.LazyPath {
    const sdk = try dependency.builder.root.joinString(b.allocator, "");
    const include = b.pathJoin(&.{ sdk, "usr", "include" });
    const lib = b.pathJoin(&.{ sdk, "usr", "lib" });
    const text = b.fmt(
        "include_dir={0s}\nsys_include_dir={0s}\ncrt_dir={1s}\n" ++
            "msvc_lib_dir=\nkernel32_lib_dir=\ncc_dir=\n" ++
            "darwin_sdk_dir={2s}\n",
        .{ include, lib, sdk },
    );
    const files = b.addWriteFiles();
    return files.add("macos-libc.txt", text);
}

pub const PackageOptions = struct {
    exe: *Build.Step.Compile,
    assets: ?Build.LazyPath = null,
    app: App.Info,
};

// 组装可从 Finder 启动的 .app。发布签名单独处理。
pub fn addPackage(b: *Build, options: PackageOptions) !*Build.Step {
    const exe = options.exe;
    const target = exe.rootModuleTarget();
    std.debug.assert(target.os.tag == .macos);
    const minimum = target.os.version_range.semver.min;
    const app = options.app;
    const label = try App.xmlText(b, app.label);
    const iconEntry = if (app.icon != null)
        "<key>CFBundleIconFile</key><string>Icon.icns</string>"
    else
        "";

    const files = b.addWriteFiles();
    const executable = b.fmt("Contents/MacOS/{s}", .{exe.name});
    _ = files.addCopyFile(exe.getEmittedBin(), executable);
    if (options.assets) |dir| {
        _ = files.addCopyDirectory(dir, "Contents/Resources/assets", .{});
    }
    if (app.icon) |icon| _ = files.addCopyFile(icon, "Contents/Resources/Icon.icns");
    _ = files.add("Contents/Info.plist", b.fmt(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<plist version="1.0">
        \\<dict>
        \\    <key>CFBundleIdentifier</key><string>{s}</string>
        \\    <key>CFBundleDisplayName</key><string>{s}</string>
        \\    <key>CFBundleName</key><string>{s}</string>
        \\    <key>CFBundleExecutable</key><string>{s}</string>
        \\    <key>CFBundleVersion</key><string>{d}</string>
        \\    <key>CFBundleShortVersionString</key><string>{s}</string>
        \\    <key>CFBundlePackageType</key><string>APPL</string>
        \\    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
        \\    <key>LSMinimumSystemVersion</key><string>{d}.{d}.{d}</string>
        \\    <key>NSHighResolutionCapable</key><true/>
        \\    {s}
        \\</dict>
        \\</plist>
        \\
    , .{
        try App.xmlText(b, app.id),
        label,
        label,
        try App.xmlText(b, exe.name),
        app.versionCode,
        try App.xmlText(b, app.versionName),
        minimum.major,
        minimum.minor,
        minimum.patch,
        iconEntry,
    }));
    const install = b.addInstallDirectory(.{
        .source_dir = files.getDirectory(),
        .install_dir = .prefix,
        .install_subdir = b.fmt("app/macos/{s}.app", .{exe.name}),
    });
    return &install.step;
}
