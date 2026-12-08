const std = @import("std");
const App = @import("app.zig");
const Build = std.Build;
const Dependency = Build.Dependency;
const WriteFile = Build.Step.WriteFile;

// 按需下载 Android 材料，引擎、Sokol 和最终产物共用 libc 配置。
pub fn add(
    b: *std.Build,
    zhu: *std.Build.Module,
    sokol: *std.Build.Step.Compile,
) !std.Build.LazyPath {
    const target = zhu.resolved_target.?.result;
    const arch = switch (target.cpu.arch) {
        .aarch64 => "aarch64-linux-android",
        .arm, .thumb => "arm-linux-androideabi",
        .x86 => "i686-linux-android",
        .x86_64 => "x86_64-linux-android",
        else => return error.UnsupportedAndroidTarget,
    };
    const sdk = try b.dependencyLazy("sdk_android", .{});
    // libc 配置需要实际目录，使用依赖解压后的根路径。
    const root = try sdk.builder.root.joinString(b.allocator, "");
    const include = b.pathJoin(&.{ root, "usr", "include" });
    const archInclude = b.pathJoin(&.{ include, arch });
    const libraries = b.pathJoin(&.{
        root,
        "usr",
        "lib",
        arch,
        b.fmt("{d}", .{target.os.version_range.linux.android}),
    });
    for ([_]*std.Build.Module{ zhu, sokol.root_module }) |module| {
        module.addSystemIncludePath(.{ .cwd_relative = include });
        module.addSystemIncludePath(.{ .cwd_relative = archInclude });
        module.addLibraryPath(.{ .cwd_relative = libraries });
    }
    const config = b.fmt(
        "include_dir={s}\nsys_include_dir={s}\ncrt_dir={s}\ncc_dir={s}\n" ++
            "msvc_lib_dir=\nkernel32_lib_dir=\ndarwin_sdk_dir=\n",
        .{ include, archInclude, libraries, libraries },
    );
    const file = b.addWriteFiles().add("android-libc.conf", config);
    sokol.setLibCFile(file);

    return file;
}

// 游戏提供动态库名称和模块，安卓平台配置由引擎统一处理。
pub const AndroidOptions = struct {
    name: []const u8,
    root_module: *std.Build.Module,
};

// 在游戏构建缓存中补充安卓入口配置，生成 NativeActivity 加载的动态库。
pub fn buildAndroid(
    b: *std.Build,
    dep: *std.Build.Dependency,
    options: AndroidOptions,
) !*std.Build.Step.Compile {
    const mod = options.root_module;
    const zhu = dep.module("zhu");
    // 按模块对象查找游戏设置的导入名，不要求用户使用固定别名。
    var imports = mod.import_table.iterator();
    const importName = while (imports.next()) |entry| {
        if (entry.value_ptr.* == zhu) break entry.key_ptr.*;
    } else "zhu";
    // 追踪游戏入口内容，从模块本身取得源码路径和所属项目。
    const rootFile = mod.root_source_file.?;
    const src = rootFile.src_path;
    b.dependOnFileContents(rootFile);
    const path = try src.owner.root.joinString(b.allocator, src.sub_path);
    const source = try std.Io.Dir.cwd().readFileAlloc(b.graph.io, //
        path, b.allocator, .unlimited);
    // 完整复制源码目录，保留所有文件和原有的相对导入关系。
    const files = b.addWriteFiles();
    _ = files.addCopyDirectory(rootFile.dirname(), "", .{});
    mod.root_source_file = files.add("zhuyu_android_main.zig", //
        b.fmt("{0s}\n\n// 保留 Android 按名称加载的 NativeActivity 入口。\n" ++
            "comptime {{\n    _ = @import(\"{1f}\").android.main;\n}}\n\n" ++
            "// 安卓日志和 panic 由引擎直接输出到 Logcat。\n" ++
            "pub const std_options: @import(\"std\").Options = .{{\n" ++
            "    // 沿用安卓系统的备用信号栈，缩减动态库体积。\n" ++
            "    .signal_stack_size = null,\n" ++
            "    .logFn = @import(\"{1f}\").android.log,\n}};\n" ++
            "pub const panic = @import(\"{1f}\").android.panic;\n", .{
            source,
            std.zig.fmtString(importName),
        }));

    // 最终动态库与引擎使用同一开发环境。
    mod.pic = true;
    mod.link_libc = true;
    const lib = b.addLibrary(.{
        .name = options.name,
        .linkage = .dynamic,
        .root_module = mod,
    });
    setLibC(dep, lib);
    lib.link_z_defs = true;
    lib.link_z_max_page_size = 16384;
    lib.link_z_common_page_size = 16384;
    return lib;
}

// 最终产物复用 Sokol 的 libc 配置；没有包内配置时保留原设置。
pub fn setLibC(
    dep: *std.Build.Dependency,
    artifact: *std.Build.Step.Compile,
) void {
    // 从实际导入模块取产物，避免重新创建选项不同的 Sokol 依赖。
    const sokolModule = dep.module("zhu").import_table.get("sokol").?;
    for (sokolModule.link_objects.items) |object| {
        switch (object) {
            .other_step => |library| {
                if (!std.mem.eql(u8, library.name, "sokol_clib")) continue;
                if (library.libc_file) |file| artifact.setLibCFile(file);
                return;
            },
            else => {},
        }
    }
    // ZhuYu 的 Sokol 模块必须链接自身的 C 实现。
    unreachable;
}

// APK 消费编译产物、资源和应用信息，补充 Android 专用配置。
pub const PackageOptions = struct {
    lib: *Build.Step.Compile,
    targetSdk: u32 = 36, // 适配版本独立于动态库目标指定的最低 API。
    assets: ?Build.LazyPath = null,
    compressLib: bool = true, // 压缩动态库，由系统在安装时解压。
    compressAssets: bool = true, // 压缩游戏资源，由系统在读取时解压。
    app: App.Info,
    filename: []const u8,
    orientation: enum { landscape, portrait, unspecified } = .landscape,
    iconColor: []const u8,
};

// APK 打包工具在宿主运行，需要 JDK 11 或以上。
pub fn addPackage(b: *Build, dep: *Dependency, options: PackageOptions) !*Build.Step {
    const target = options.lib.rootModuleTarget();
    if (!target.abi.isAndroid()) return error.ExpectedAndroidTarget;
    if (options.targetSdk < target.os.version_range.linux.android)
        return error.TargetApiBelowMinimum;
    // ARSCLib 1.4.0 的内置 Android framework 最高为 API 36。
    if (options.targetSdk > 36) return error.UnsupportedTargetApi;
    const sdk = try dep.builder.dependencyLazy("sdk_apk", .{});
    const unsigned = try packApk(b, dep, sdk, options);
    const apk = try signApk(b, .{
        .name = options.lib.name,
        .signer = sdk.path("apksigner.jar"),
        .source = dep.path("sdk/Sign.java"),
        .apk = unsigned,
    });
    const install = b.addInstallFile(apk, options.filename);
    return &install.step;
}

// 生成 Manifest、图标图片及图标颜色配置。
fn createResources(b: *Build, options: PackageOptions) !*WriteFile {
    const app = options.app;
    const orientation = switch (options.orientation) {
        .landscape => "sensorLandscape",
        .portrait => "portrait",
        .unspecified => "unspecified",
    };
    // Manifest 与图标资源仅写入构建缓存，游戏无需维护 XML。
    const xml = b.addWriteFiles();
    _ = xml.add("AndroidManifest.xml", b.fmt(manifestXml, .{
        try App.xmlText(b, app.id),
        app.versionCode,
        try App.xmlText(b, app.versionName),
        // 最低 API 来自原生库目标，目标 API 由打包参数指定。
        options.lib.rootModuleTarget().os.version_range.linux.android,
        options.targetSdk,
        options.compressLib,
        if (app.icon != null) " android:icon=\"@mipmap/ic_launcher\"" else "",
        try App.xmlText(b, app.label),
        options.lib.root_module.optimize == .debug,
        orientation,
        try App.xmlText(b, options.lib.name),
    }));
    if (app.icon) |icon| {
        _ = xml.addCopyFile(icon, "res/mipmap-xxxhdpi/ic_launcher_foreground.png");
        // 自适应图标使用游戏图标作为前景，颜色资源作为背景。
        _ = xml.add("res/mipmap-anydpi-v26/ic_launcher.xml",
            \\<?xml version="1.0" encoding="utf-8"?>
            \\<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
            \\    <background android:drawable="@color/ic_launcher_background" />
            \\    <foreground android:drawable="@mipmap/ic_launcher_foreground" />
            \\</adaptive-icon>
            \\
        );
        _ = xml.add("res/values/colors.xml", b.fmt(
            \\<?xml version="1.0" encoding="utf-8"?>
            \\<resources>
            \\    <color name="ic_launcher_background">{s}</color>
            \\</resources>
            \\
        , .{try App.xmlText(b, options.iconColor)}));
    }

    // 同时追踪资源文件及目录变化，避免缓存遗漏新增或删除的 assets。
    if (options.assets) |dir| _ = xml.addCopyDirectory(dir, "assets", .{});
    return xml;
}

// Java 源文件由 JDK 直接运行，资源编译、组包和对齐共用一次调用。
fn packApk(
    b: *Build,
    dep: *Dependency,
    sdk: *Dependency,
    options: PackageOptions,
) !Build.LazyPath {
    const abi = switch (options.lib.rootModuleTarget().cpu.arch) {
        .aarch64 => "arm64-v8a",
        .arm, .thumb => "armeabi-v7a",
        .x86 => "x86",
        .x86_64 => "x86_64",
        else => return error.UnsupportedAndroidTarget,
    };
    const resources = try createResources(b, options);
    const pack = b.addSystemCommand(&.{
        "java", "-Dfile.encoding=UTF-8", "--class-path",
    });
    pack.addFileArg(sdk.path("ARSCLib.jar"));
    pack.addFileArg(dep.path("sdk/Apk.java"));
    pack.addDirectoryArg(resources.getDirectory());
    pack.addArtifactArg(options.lib);
    pack.addArg(abi);
    pack.addArg(if (options.compressLib) "true" else "false");
    pack.addArg(if (options.compressAssets) "true" else "false");
    return pack.addOutputFileArg("unsigned.apk");
}

// 对已完成组包和对齐的 APK 签名。
fn signApk(b: *Build, options: struct {
    name: []const u8,
    signer: Build.LazyPath,
    source: Build.LazyPath,
    apk: Build.LazyPath,
}) !Build.LazyPath {
    const env = b.graph.environ_map;
    const releaseKey: []const u8 = env.get("ANDROID_KEYSTORE") orelse "";
    const storePass: []const u8 = env.get("ANDROID_STORE_PASSWORD") orelse "";
    const keyPass: []const u8 = env.get("ANDROID_KEY_PASSWORD") orelse "";
    if (releaseKey.len == 0 and (storePass.len != 0 or keyPass.len != 0)) {
        std.log.err("ANDROID_KEYSTORE is required for APK release signing", .{});
        return error.MissingAndroidKeystore;
    }

    const sign = b.addSystemCommand(&.{
        "java", "-Dfile.encoding=UTF-8", "--class-path",
    });
    sign.addFileArg(options.signer);
    sign.addFileArg(options.source);
    sign.addFileArg(options.apk);
    const apk = sign.addOutputFileArg(b.fmt("{s}.apk", .{options.name}));
    if (releaseKey.len != 0) {
        sign.addFileArg(.{ .cwd_relative = releaseKey });
        sign.addArg("release");
        sign.has_side_effects = true;
    } else {
        sign.addFileArg(try debugKey(b, sign));
    }
    return apk;
}

fn debugKey(b: *Build, sign: *Build.Step.Run) !Build.LazyPath {
    // 调试密钥可在构建之外创建或删除，每次重新计算生成步骤。
    b.graph.poisonCache();
    const windows = b.graph.host.result.os.tag == .windows;
    // 复用 Android 默认调试密钥路径；新证书的身份描述标记 ZhuYu。
    const home = b.graph.environ_map.get(if (windows) "USERPROFILE" else "HOME").?;
    const key: Build.LazyPath = .{ .cwd_relative = b.pathJoin(&.{
        home, ".android", "debug.keystore",
    }) };
    std.Io.Dir.cwd().access(b.graph.io, key.cwd_relative, .{}) catch |err| {
        if (err != error.FileNotFound) return err;
        try std.Io.Dir.cwd().createDirPath(b.graph.io, b.pathJoin(&.{
            home, ".android",
        }));
        const keytool = b.addSystemCommand(&.{ "keytool", "-genkeypair" });
        keytool.addArgs(&.{
            "-keystore",  key.cwd_relative,
            "-storetype", "JKS",
            "-storepass", "android",
            "-keypass",   "android",
            "-alias",     "androiddebugkey",
            "-keyalg",    "RSA",
            "-keysize",   "2048",
            "-validity",  "10000",
            "-dname",     "CN=ZhuYu Debug,O=ZhuYu",
        });
        keytool.has_side_effects = true;
        sign.step.dependOn(&keytool.step);
    };
    return key;
}

// Manifest 固定模板，应用属性与版本在生成时填入。
const manifestXml =
    \\<?xml version="1.0" encoding="utf-8"?>
    \\<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    \\    package="{s}" android:versionCode="{d}" android:versionName="{s}">
    \\    <uses-sdk android:minSdkVersion="{d}" android:targetSdkVersion="{d}" />
    \\    <uses-feature android:glEsVersion="0x00030001" android:required="true" />
    \\    <application android:allowBackup="false" android:hasCode="false"
    \\        android:extractNativeLibs="{}"{s}
    \\        android:label="{s}" android:debuggable="{}"
    \\        android:theme="@android:style/Theme.Material.NoActionBar.Fullscreen">
    \\        <activity android:name="android.app.NativeActivity"
    \\            android:exported="true" android:launchMode="singleTask"
    \\            android:screenOrientation="{s}"
    \\            android:configChanges=
    \\                "orientation|screenSize|smallestScreenSize|screenLayout|
    \\                 keyboardHidden|density">
    \\            <meta-data android:name="android.app.lib_name"
    \\                android:value="{s}" />
    \\            <meta-data android:name="android.app.func_name"
    \\                android:value="zhuyu_main" />
    \\            <intent-filter>
    \\                <action android:name="android.intent.action.MAIN" />
    \\                <category android:name="android.intent.category.LAUNCHER" />
    \\            </intent-filter>
    \\        </activity>
    \\    </application>
    \\</manifest>
    \\
;
