const std = @import("std");
const App = @import("app.zig");
const Build = std.Build;

// 真机与模拟器各自使用完整的头文件和链接描述集合。
pub fn add(
    b: *std.Build,
    zhu: *std.Build.Module,
    sokol: *std.Build.Step.Compile,
) !std.Build.LazyPath {
    const sdk = try b.dependencyLazy("sdk_ios", .{});
    const target = zhu.resolved_target.?.result;
    const name = if (target.abi == .simulator) "simulator" else "device";
    // 头文件和完整 libSystem 留在 SDK，精简链接描述随代码维护。
    const links = b.fmt("sdk/defs/ios/{s}", .{name});
    for ([_]*std.Build.Module{ zhu, sokol.root_module }) |module| {
        module.addSystemIncludePath(sdk.path(b.fmt("{s}/usr/include", .{name})));
        module.addSystemFrameworkPath(b.path(b.pathJoin(&.{
            links, "System/Library/Frameworks",
        })));
        module.addLibraryPath(b.path(b.pathJoin(&.{ links, "usr/lib" })));
        module.addLibraryPath(sdk.path(b.fmt("{s}/usr/lib", .{name})));
    }
    // 精简 TBD 直接链接原来由其他框架重导出的接口。
    zhu.linkFramework("CoreFoundation", .{});
    zhu.linkFramework("AVFAudio", .{});
    const file = try libcFile(b, sdk, name);
    sokol.setLibCFile(file);
    return file;
}

// 最终产物和 Sokol 使用同一平台的 libc，避免混用真机与模拟器符号。
fn libcFile(
    b: *std.Build,
    dependency: *std.Build.Dependency,
    name: []const u8,
) !std.Build.LazyPath {
    const sdk = try dependency.builder.root.joinString(b.allocator, name);
    const include = b.pathJoin(&.{ sdk, "usr", "include" });
    const lib = b.pathJoin(&.{ sdk, "usr", "lib" });
    const text = b.fmt(
        "include_dir={0s}\nsys_include_dir={0s}\ncrt_dir={1s}\n" ++
            "msvc_lib_dir=\nkernel32_lib_dir=\ncc_dir=\n" ++
            "darwin_sdk_dir={2s}\n",
        .{ include, lib, sdk },
    );
    const files = b.addWriteFiles();
    return files.add(b.fmt("ios-{s}-libc.txt", .{name}), text);
}

pub const PackageOptions = struct {
    exe: *Build.Step.Compile,
    assets: ?Build.LazyPath = null,
    app: App.Info,
    orientation: enum { landscape, portrait, unspecified } = .landscape,
};

// 直接用 Zig 生成 .app 目录，不依赖 Xcode 工程。
pub fn addPackage(b: *Build, options: PackageOptions) !*Build.Step {
    const exe = options.exe;
    const target = exe.rootModuleTarget();
    std.debug.assert(target.os.tag == .ios);
    const minimum = target.os.version_range.semver.min;
    const app = options.app;
    const label = try App.xmlText(b, app.label);
    const files = b.addWriteFiles();
    _ = files.addCopyFile(exe.getEmittedBin(), exe.name);
    if (options.assets) |dir| _ = files.addCopyDirectory(dir, "assets", .{});
    if (app.icon) |icon| _ = files.addCopyFile(icon, "Icon.png");

    // 最低版本取自编译目标，SDK 版本和流水线环境不改变此值。
    _ = files.add("Info.plist", b.fmt(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<plist version="1.0">
        \\<dict>
        \\    <key>CFBundleIdentifier</key><string>{s}</string>
        \\    <key>CFBundleDisplayName</key><string>{s}</string>
        \\    <key>CFBundleExecutable</key><string>{s}</string>
        \\    <key>CFBundleVersion</key><string>{d}</string>
        \\    <key>CFBundleShortVersionString</key><string>{s}</string>
        \\    <key>MinimumOSVersion</key><string>{d}.{d}.{d}</string>
        \\    <key>CFBundleSupportedPlatforms</key>
        \\    <array><string>{s}</string></array>
        \\    <key>CFBundleName</key><string>{s}</string>
        \\    <key>CFBundlePackageType</key><string>APPL</string>
        \\    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
        \\    <key>LSRequiresIPhoneOS</key><true/>
        \\    <key>UIDeviceFamily</key>
        \\    <array><integer>1</integer><integer>2</integer></array>
        \\    <key>UIRequiredDeviceCapabilities</key>
        \\    <array><string>metal</string></array>
        \\    <key>UISupportedInterfaceOrientations</key>
        \\    <array>{s}</array>
        \\    <key>UIRequiresFullScreen</key><true/>
        \\    <key>UIStatusBarHidden</key><true/>
        \\    <key>UIViewControllerBasedStatusBarAppearance</key><false/>
        \\    <key>UILaunchScreen</key><dict/>
        \\    <key>CADisableMinimumFrameDurationOnPhone</key><true/>
        \\    <key>UIApplicationSceneManifest</key>
        \\    <dict><key>UIApplicationSupportsMultipleScenes</key><false/></dict>
        \\    {s}
        \\</dict>
        \\</plist>
        \\
    , .{
        try App.xmlText(b, app.id),
        label,
        try App.xmlText(b, exe.name),
        app.versionCode,
        try App.xmlText(b, app.versionName),
        minimum.major,
        minimum.minor,
        minimum.patch,
        if (target.abi == .simulator) "iPhoneSimulator" else "iPhoneOS",
        label,
        switch (options.orientation) {
            .landscape =>
            \\<string>UIInterfaceOrientationLandscapeLeft</string>
            \\<string>UIInterfaceOrientationLandscapeRight</string>
            ,
            .portrait => "<string>UIInterfaceOrientationPortrait</string>",
            .unspecified =>
            \\<string>UIInterfaceOrientationPortrait</string>
            \\<string>UIInterfaceOrientationPortraitUpsideDown</string>
            \\<string>UIInterfaceOrientationLandscapeLeft</string>
            \\<string>UIInterfaceOrientationLandscapeRight</string>
            ,
        },
        if (app.icon != null)
            "<key>CFBundleIconFiles</key><array><string>Icon.png</string></array>"
        else
            "",
    }));
    const install = b.addInstallDirectory(.{
        .source_dir = files.getDirectory(),
        .install_dir = .prefix,
        .install_subdir = b.fmt("app/{s}.app", .{exe.name}),
    });
    return &install.step;
}
