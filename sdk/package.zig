const std = @import("std");

const App = @import("app.zig");
const android = @import("android.zig");
const ios = @import("ios.zig");
const macos = @import("macos.zig");
const windows = @import("windows.zig");
const web = @import("web.zig");
const core = @import("../tools/core.zig");
const icons = @import("../tools/icon.zig");

const Build = std.Build;

pub const Options = struct {
    module: *Build.Module,
    name: []const u8,
    bundleId: []const u8,
    label: []const u8,
    assets: ?Build.LazyPath = null, // 外部资产目录，省略时不安装或打包资产。
    excludeExtensions: []const []const u8 = core.excludedExtensions,
    zip: bool = true, // 将目录包归档为 ZIP。
    versionInZipName: bool = true, // 有版本时将它写进 ZIP 文件名。
    icon: ?Build.LazyPath = null, // 方形 PNG，由构建工具转换成目标格式。
    androidIcon: ?Build.LazyPath = null, // 已留白的 Android 前景。
    iconBackground: []const u8 = icons.defaultBackground, // Android 和 iOS 背景。
    iconIndexed: bool = false, // 图标量化需要 pngquant，Windows 除外。
    macosIconMax: icons.MacosIconSize = .px1024,
    versionCode: ?u32 = null, // 空值从 versionName 计算。
    versionName: ?[]const u8 = null, // Apple 和 Android 打包时需要版本名。
    webShell: ?Build.LazyPath = null, // 模板的文件名就是 Web 入口名。
};

// 普通构建和 pkg 复用同一份编译产物。
pub fn addStep(b: *Build, dep: *Build.Dependency, options: Options) !void {
    const module = options.module;
    const assets = if (options.assets) |dir|
        b.addWriteFiles().addCopyDirectory(dir, "assets", .{
            .exclude_extensions = options.excludeExtensions,
        })
    else
        null;
    const target = module.resolved_target.?.result;
    const isAndroid = target.abi.isAndroid();
    const version = if (options.versionInZipName) options.versionName orelse "" else "";
    const zipVersion = if (version.len == 0) null else version;
    if (target.os.tag == .emscripten) {
        web.installEmsdk(b, dep);
        const install = try web.buildWeb(b, dep, .{
            .name = options.name,
            .root_module = module,
            .shell = options.webShell,
            .assets = assets,
        });
        b.getInstallStep().dependOn(install);
        const prefix: Build.LazyPath = .{ .relative = .{ .base = .install_prefix } };
        const step = if (options.zip) App.addArchive(b, dep, .{
            .directory = prefix.path(b, "web"),
            .ready = install,
            .name = options.name,
            .outputDir = "",
        }, zipVersion) else install;
        b.step("pkg", "Package the app").dependOn(step);
        return;
    }

    const iconFormat: ?icons.Format = switch (target.os.tag) {
        .windows => .windows,
        .macos => .macos,
        .ios => .ios,
        .linux => if (isAndroid) .android else null,
        else => null,
    };
    const png = if (isAndroid and options.androidIcon != null)
        options.androidIcon
    else
        options.icon;
    const icon = if (png) |input| icon: {
        const format = iconFormat orelse break :icon null;
        if (isAndroid) _ = try icons.parseBackground(options.iconBackground);
        break :icon icons.convert(b, dep, input, .{
            .format = format,
            .indexed = options.iconIndexed,
            .macosMax = options.macosIconMax,
            .androidInset = isAndroid and options.androidIcon == null,
            .background = options.iconBackground,
        });
    } else null;

    const pkg = switch (target.os.tag) {
        .windows, .linux, .macos, .ios => b.step("pkg", "Package the app"),
        else => null,
    };
    const needsAppInfo = isAndroid or target.os.tag == .macos or target.os.tag == .ios;
    const app = if (needsAppInfo) appInfo(b, pkg.?, options, icon) else null;
    if (isAndroid) {
        const lib = try android.buildAndroid(b, dep, .{
            .name = options.name,
            .root_module = module,
        });
        b.installArtifact(lib);
        if (app) |info| {
            const step = try android.addPackage(b, dep, .{
                .lib = lib,
                .assets = assets,
                .app = info,
                .filename = b.fmt("{s}-{s}.apk", .{ options.name, info.versionName }),
                .iconColor = options.iconBackground,
            });
            pkg.?.dependOn(step);
        }
        return;
    }

    const exe = b.addExecutable(.{ .name = options.name, .root_module = module });
    android.setLibC(dep, exe);
    if (target.os.tag == .windows) {
        if (module.optimize != .debug) exe.subsystem = .windows;
        if (target.abi == .msvc) exe.entry = .{ .symbol_name = "mainCRTStartup" };
        if (icon) |file| windows.addIcon(b, module, file);
    }
    b.installArtifact(exe);

    const bundle: ?App.Bundle = switch (target.os.tag) {
        .windows => App.addExecutableBundle(b, exe, assets, "pkg/windows"),
        .linux => App.addExecutableBundle(b, exe, assets, "pkg/linux"),
        .macos => if (app) |info|
            try macos.addBundle(b, .{ .exe = exe, .assets = assets, .app = info })
        else
            null,
        .ios => if (app) |info|
            try ios.addBundle(b, .{ .exe = exe, .assets = assets, .app = info })
        else
            null,
        else => null,
    };
    if (bundle) |contents| {
        const step = if (options.zip)
            App.addArchive(b, dep, contents, zipVersion)
        else
            &b.addInstallDirectory(.{
                .source_dir = contents.directory,
                .install_dir = .prefix,
                .install_subdir = b.pathJoin(&.{
                    contents.outputDir, contents.rootName(b),
                }),
            }).step;
        pkg.?.dependOn(step);
    }
    if (target.os.tag == .ios) return;

    if (assets) |dir| {
        const installAssets = b.addInstallDirectory(.{
            .source_dir = dir,
            .install_dir = .bin,
            .install_subdir = "assets",
        });
        b.getInstallStep().dependOn(&installAssets.step);
    }
    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.setCwd(.{ .relative = .{ .base = .install_bin } });
    run.addPassthruArgs();
    b.step("run", "Run the app").dependOn(&run.step);
}

fn appInfo(
    b: *Build,
    pkg: *Build.Step,
    options: Options,
    icon: ?Build.LazyPath,
) ?App.Info {
    const name = options.versionName orelse "";
    if (name.len == 0) {
        pkg.dependOn(&b.addFail("set .versionName in the package options").step);
        return null;
    }
    const code = options.versionCode orelse versionCode(name) orelse {
        const message = b.fmt("set .versionCode explicitly for version {s}", .{name});
        pkg.dependOn(&b.addFail(message).step);
        return null;
    };
    return .{
        .id = options.bundleId,
        .label = options.label,
        .versionCode = code,
        .versionName = name,
        .icon = icon,
    };
}

fn versionCode(text: []const u8) ?u32 {
    const version = std.SemanticVersion.parse(text) catch return null;
    const invalidParts = version.minor >= 100 or version.patch >= 100;
    const code = (version.major *| 10_000) +| (version.minor *| 100) +| version.patch;
    if (invalidParts or code == 0 or code > 2_100_000_000) return null;
    return @intCast(code);
}
