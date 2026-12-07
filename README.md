# ZhuYu

任何 AI 未经用户明确许可，不得修改 README 文档。

ZhuYu 是一个用 Zig 编写、基于 [Sokol] 的 2D 游戏开发库，支持 Windows、Linux、
macOS、iOS、Android 和 Web。

[English](README.en.md)

## 功能概览

- 窗口管理、逻辑分辨率和视口缩放，以及键盘、鼠标和最多 8 点触摸输入。
  支持动作绑定、触摸手势和可配置的虚拟手柄。
- 2D 批量绘制、相机、图集、动画、粒子和渲染目标。
- 图片和音频资源加载、嵌入式资源包，以及音效、背景音乐和 MIDI 播放。
- 位图字体、MSDF 字体和系统字体绘制。
- 界面控件、Tiled 地图、网格碰撞和本地数据存储。
- 图集、字体、音频、地图和图标处理工具，以及跨平台构建与打包接口。

## 快速开始

使用 Zig 0.17.1。在 Linux 上，本机构建需要 X11 和 PulseAudio 开发库。
例如，在 Debian 或 Ubuntu 上安装 `xorg-dev` 和 `libpulse-dev`。

[清屏示例](examples/clear)通过本地路径依赖 ZhuYu。以下命令会构建并运行示例。

```sh
cd examples/clear
zig build run
```

## 平台要求

| 平台 | 最低要求 | 依据 |
| --- | --- | --- |
| Windows | Direct3D 11，Feature Level 11_0 或以上 | Sokol 的 D3D11 后端要求。 |
| Linux | OpenGL 4.3 Core，或 OpenGL ES 3.1 + EGL | Sokol 的默认及可选图形后端。 |
| macOS | 14.0 | Sokol 的 Metal 窗口使用 `CADisplayLink`。 |
| iOS | 15.0 | Sokol 使用 `preferredFrameRateRange`。 |
| Android | 8.0（API 26），OpenGL ES 3.1 | Sokol 使用 AAudio，默认请求 OpenGL ES 3.1。 |
| Web | 支持 WebGL 2 的浏览器 | Web 构建通过 Emscripten 启用 WebGL 2。 |

Windows 和 macOS 的依据见 [Sokol 窗口实现]，Android 的依据见 [AAudio 系统要求]。

Linux 使用 X11 和 PulseAudio。Wayland 桌面需要 XWayland。

## 交叉编译

ZhuYu 按构建目标下载并缓存所需的 SDK。当前依赖为 [ZhuYu SDK v0.3.1]。
Linux、macOS 和 Windows 的本机构建使用本机开发环境。

以下是交叉编译目标。有最低系统版本要求的平台需显式指定版本。

| 构建目标 | `-Dtarget` |
| --- | --- |
| Windows 7 x86 GNU | `x86-windows.win7-gnu` |
| Windows 7 x86_64 GNU | `x86_64-windows.win7-gnu` |
| Windows 7 x86 MSVC | `x86-windows.win7-msvc` |
| Windows 7 x86_64 MSVC | `x86_64-windows.win7-msvc` |
| Windows 8 x86 GNU | `x86-windows.win8-gnu` |
| Windows 8 x86_64 GNU | `x86_64-windows.win8-gnu` |
| Windows 8 ARM64 GNU | `aarch64-windows.win8-gnu` |
| Windows 8 x86 MSVC | `x86-windows.win8-msvc` |
| Windows 8 x86_64 MSVC | `x86_64-windows.win8-msvc` |
| Windows 8 ARM64 MSVC | `aarch64-windows.win8-msvc` |
| Linux x86 GNU | `x86-linux.2.6.4-gnu.2.16` |
| Linux x86_64 GNU | `x86_64-linux.2.6.4-gnu.2.16` |
| Linux x86 musl | `x86-linux.2.6.4-musl` |
| Linux x86_64 musl | `x86_64-linux.2.6.4-musl` |
| Linux ARM32 GNU | `arm-linux.2.6.4-gnueabihf.2.16` |
| Linux ARM64 GNU | `aarch64-linux.3.7-gnu.2.17` |
| Linux ARM32 musl | `arm-linux.2.6.4-musleabihf` |
| Linux ARM64 musl | `aarch64-linux.3.7-musl` |
| macOS Apple Silicon | `aarch64-macos.14.0` |
| macOS Intel | `x86_64-macos.14.0` |
| iOS 真机 | `aarch64-ios.15.0` |
| iOS Apple Silicon 模拟器 | `aarch64-ios.15.0-simulator` |
| iOS Intel 模拟器 | `x86_64-ios.15.0-simulator` |
| Android ARMv7 | `arm-linux-androideabi.26` |
| Android x86 | `x86-linux-android.26` |
| Android ARM64 | `aarch64-linux-android.26` |
| Android x86_64 | `x86_64-linux-android.26` |
| Web Wasm32 | `wasm32-emscripten` |

最低系统版本不随 Zig、SDK 或流水线的系统版本自动提高，更改前需明确确认。

在 `examples/clear` 目录中，可以编译桌面程序、Android 动态库或 Web 示例。

```sh
zig build -Dtarget=aarch64-linux.3.7-gnu.2.17 -Doptimize=fast
zig build -Dtarget=aarch64-linux-android.26 -Doptimize=fast
zig build install-emsdk -Dtarget=wasm32-emscripten
zig build -Dtarget=wasm32-emscripten -Doptimize=fast
```

Linux 通过目标三元组中的 ABI 选择 glibc 或 musl 的 SDK 材料。
Web 示例的入口是 `zig-out/web/index.html`，可通过本地 HTTP 服务打开。

### Windows 上交叉编译 Linux

生成 Linux 占位库需要创建符号链接。在 Windows 上，管理员进程也可能没有启用
`SeCreateSymbolicLinkPrivilege`，需在启动 Zig 的进程中启用该权限。

## 应用打包

在应用的 `build.zig` 中调用 `zhuBuild.package.addStep`，传入应用模块、
名称、应用 ID 和显示名称。Android、macOS 和 iOS 打包还需要设置
`versionName`。资源目录、图标和 Web 页面模板可按需配置。
[应用接入示例](https://github.com/jiangbo/TinyFarm/blob/main/build.zig)

从已接入打包接口的应用目录执行 `zig build pkg`。Android 生成 APK。
Windows、Linux、macOS、iOS 和 Web 默认生成 ZIP，其中 macOS 和 iOS 的
ZIP 包含 `.app`。普通 Android 构建生成应用动态库。

```sh
zig build pkg -Dtarget=aarch64-linux-android.26 -Doptimize=fast
zig build pkg -Dtarget=aarch64-macos.14.0 -Doptimize=fast
zig build pkg -Dtarget=aarch64-ios.15.0-simulator -Doptimize=fast
```

APK 打包需要 JDK 11 或更高版本。APK 的 `minSdkVersion` 取自编译目标，
`targetSdkVersion` 默认是 36，也是当前 ARSCLib 内置框架支持的最高版本。
默认使用调试密钥签名。发布签名需提供 `ANDROID_KEYSTORE` 和
`ANDROID_STORE_PASSWORD`。如果密钥密码与密钥库密码不同，再设置
`ANDROID_KEY_PASSWORD`。

## 运行测试

在 ZhuYu 根目录执行以下命令。

```sh
zig build test
zig build test -Doptimize=safe
```

## 名字来源

名字取自祝余草。它形似韭菜，开青色花，传说食之不饥。
[《山海经·南山经》](https://zh.wikisource.org/zh-hans/山海經/南山經)

## 开发状态

**本项目仍在开发中，不保证兼容性。**
接口、资源格式和运行行为可能变化。

## 许可证

[MIT](LICENSE)

[Sokol]: https://github.com/floooh/sokol
[Sokol 窗口实现]: https://github.com/floooh/sokol-zig/blob/e4ee0484746cafa923f9d1b92a6f543c085e9b9f/src/sokol/c/sokol_app.h
[AAudio 系统要求]: https://developer.android.com/ndk/guides/stable_apis#audio
[ZhuYu SDK v0.3.1]: https://github.com/jiangbo/ZhuYu-sdk/releases/tag/v0.3.1
