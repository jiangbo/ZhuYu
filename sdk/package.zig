const std = @import("std");

const App = @import("app.zig");
const android = @import("android.zig");
const ios = @import("ios.zig");
const macos = @import("macos.zig");
const windows = @import("windows.zig");
const web = @import("web.zig");
const icons = @import("../tools/icon.zig");

const Build = std.Build;

pub const Options = struct {
    module: *Build.Module,
    name: []const u8,
    bundleId: []const u8,
    label: []const u8,
    assets: ?Build.LazyPath = null, // 外部资产目录，省略时不安装或打包资产。
    zip: bool = true, // 将原生目录包归档为 ZIP。
    icon: ?Build.LazyPath = null, // 方形 PNG，由构建工具转换成目标格式。
    iconIndexed: bool = false, // 图标量化需要 pngquant，Windows 除外。
    macosIconMax: icons.MacosIconSize = .px1024,
    versionCode: u32 = 1,
    versionName: []const u8 = "0.1.0",
    webShell: ?Build.LazyPath = null, // 模板的文件名就是 Web 入口名。
};

// 普通构建和 pkg 复用同一份编译产物。
pub fn addStep(b: *Build, dep: *Build.Dependency, options: Options) !void {
    const module = options.module;
    const assets = options.assets;
    const target = module.resolved_target.?.result;
    const isAndroid = target.abi.isAndroid();
    if (target.os.tag == .emscripten) {
        web.installEmsdk(b, dep);
        const step = try web.buildWeb(b, dep, .{
            .name = options.name,
            .root_module = module,
            .shell = options.webShell,
            .assets = assets,
        });
        b.getInstallStep().dependOn(step);
        return;
    }

    const iconFormat: ?icons.Format = switch (target.os.tag) {
        .windows => .windows,
        .macos => .macos,
        .ios => .ios,
        .linux => if (isAndroid) .android else null,
        else => null,
    };
    const icon = if (options.icon) |png| icon: {
        const format = iconFormat orelse break :icon null;
        break :icon icons.convert(b, dep, png, .{
            .format = format,
            .indexed = options.iconIndexed,
            .macosMax = options.macosIconMax,
        });
    } else null;

    const app: App.Info = .{
        .id = options.bundleId,
        .label = options.label,
        .versionCode = options.versionCode,
        .versionName = options.versionName,
        .icon = icon,
    };
    if (isAndroid) {
        const lib = try android.buildAndroid(b, dep, .{
            .name = options.name,
            .root_module = module,
        });
        b.installArtifact(lib);
        const step = try android.addPackage(b, dep, .{
            .lib = lib,
            .assets = assets,
            .app = app,
        });
        b.step("pkg", "Package the app").dependOn(step);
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
        .macos => try macos.addBundle(b, .{ .exe = exe, .assets = assets, .app = app }),
        .ios => try ios.addBundle(b, .{ .exe = exe, .assets = assets, .app = app }),
        else => null,
    };
    if (bundle) |contents| {
        const step = if (options.zip)
            App.addArchive(b, dep, contents)
        else
            &b.addInstallDirectory(.{
                .source_dir = contents.directory,
                .install_dir = .prefix,
                .install_subdir = b.pathJoin(&.{
                    contents.outputDir, contents.rootName(b),
                }),
            }).step;
        b.step("pkg", "Package the app").dependOn(step);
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
