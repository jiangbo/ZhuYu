# ZhuYu

AI tools must have explicit permission from the user to edit this README.

ZhuYu is a 2D game development library written in Zig and built on [Sokol].
It supports Windows, Linux, macOS, iOS, Android, and the web.

[简体中文](README.md)

## Features

- Window management, logical resolution, and viewport scaling. Keyboard and mouse
  input, up to eight touch points, action bindings, gestures, and a configurable
  virtual gamepad.
- Batched 2D rendering, cameras, texture atlases, animation, particles, and render
  targets.
- Image and audio loading, embedded asset packs, sound effects, music, and MIDI
  playback.
- Bitmap, MSDF, and system fonts.
- UI widgets, Tiled maps, grid collision, and local storage.
- Tools for atlases, fonts, audio, maps, and icons, plus cross-platform build and
  packaging helpers.

## Quick start

Use Zig 0.17.1. Native Linux builds need the X11 and PulseAudio development
libraries. On Debian or Ubuntu, install `xorg-dev` and `libpulse-dev`.

The [clear-screen example](examples/clear) uses ZhuYu as a local path dependency.
Build and run it with the following commands.

```sh
cd examples/clear
zig build run
```

## Platform requirements

| Platform | Minimum requirements | Reason |
| --- | --- | --- |
| Windows | Direct3D 11, feature level 11_0 or later | Sokol's D3D11 backend. |
| Linux | OpenGL 4.3 Core or OpenGL ES 3.1 with EGL | Sokol's default and optional graphics backends. |
| macOS | 14.0 | Sokol's Metal window uses `CADisplayLink`. |
| iOS | 15.0 | Sokol uses `preferredFrameRateRange`. |
| Android | 8.0 (API 26), OpenGL ES 3.1 | Sokol uses AAudio and requests OpenGL ES 3.1 by default. |
| Web | A browser with WebGL 2 support | Web builds enable WebGL 2 through Emscripten. |

See the [Sokol window implementation] and [AAudio requirements] for details.

Linux uses X11 and PulseAudio. Wayland desktops need XWayland.

## Cross-compilation

ZhuYu downloads and caches the SDK files required by the build target. The
current dependency is [ZhuYu SDK v0.3.1]. Native builds on Linux, macOS, and
Windows use the host development environment.

Specify the minimum system version explicitly where required.

| Build target | `-Dtarget` |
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
| iOS device | `aarch64-ios.15.0` |
| iOS simulator on Apple Silicon | `aarch64-ios.15.0-simulator` |
| iOS simulator on Intel | `x86_64-ios.15.0-simulator` |
| Android ARMv7 | `arm-linux-androideabi.26` |
| Android x86 | `x86-linux-android.26` |
| Android ARM64 | `aarch64-linux-android.26` |
| Android x86_64 | `x86_64-linux-android.26` |
| Web Wasm32 | `wasm32-emscripten` |

Changing the minimum system version requires explicit approval. Zig, SDK, and
CI runner updates leave the minimum version as specified in the target.

From `examples/clear`, you can build a desktop executable, an Android shared
library, or the web example.

```sh
zig build -Dtarget=aarch64-linux.3.7-gnu.2.17 -Doptimize=fast
zig build -Dtarget=aarch64-linux-android.26 -Doptimize=fast
zig build install-emsdk -Dtarget=wasm32-emscripten
zig build -Dtarget=wasm32-emscripten -Doptimize=fast
```

For Linux, the target ABI selects either the glibc or musl SDK files. Serve the
web example from a local HTTP server and open `zig-out/web/index.html`.

### Cross-compiling for Linux on Windows

Generating Linux stub libraries requires symbolic links. Enable
`SeCreateSymbolicLinkPrivilege` in the process that starts Zig. An elevated
process may still have this privilege disabled.

## Application packaging

Call `zhuBuild.package.addStep` in your application's `build.zig` with the app
module, name, app ID, and display name. Set `versionName` for Android, macOS,
and iOS packages. You can also set an asset directory, an icon, and a web page
template. [Example application build script](https://github.com/jiangbo/TinyFarm/blob/main/build.zig)

Run `zig build pkg` from an application that uses the packaging helper. Android
packaging produces an APK. Windows, Linux, macOS, iOS, and web packaging produce
ZIP files by default. The macOS and iOS ZIP files contain an `.app` bundle. A
regular Android build produces the app's shared library.

```sh
zig build pkg -Dtarget=aarch64-linux-android.26 -Doptimize=fast
zig build pkg -Dtarget=aarch64-macos.14.0 -Doptimize=fast
zig build pkg -Dtarget=aarch64-ios.15.0-simulator -Doptimize=fast
```

APK packaging requires JDK 11 or later. The build target sets `minSdkVersion`.
The default `targetSdkVersion` is 36, the highest level supported by the
bundled ARSCLib framework. APKs use a debug key by default. For release
signing, set `ANDROID_KEYSTORE` and `ANDROID_STORE_PASSWORD`. Set
`ANDROID_KEY_PASSWORD` if the key password differs from the keystore password.

## Running tests

Run these commands from the ZhuYu repository root.

```sh
zig build test
zig build test -Doptimize=safe
```

## Name

ZhuYu is named after the zhuyu herb. It resembles a leek, has blue-green
flowers, and is said to ward off hunger when eaten.
[Classic of Mountains and Seas, Southern Mountains](https://zh.wikisource.org/zh-hans/山海經/南山經)

## Development status

**ZhuYu is under active development and makes no compatibility guarantees.**
APIs, asset formats, and runtime behavior may change.

## License

[MIT](LICENSE)

[Sokol]: https://github.com/floooh/sokol
[Sokol window implementation]: https://github.com/floooh/sokol-zig/blob/e4ee0484746cafa923f9d1b92a6f543c085e9b9f/src/sokol/c/sokol_app.h
[AAudio requirements]: https://developer.android.com/ndk/guides/stable_apis#audio
[ZhuYu SDK v0.3.1]: https://github.com/jiangbo/ZhuYu-sdk/releases/tag/v0.3.1
