const std = @import("std");
pub const sokol = @import("sokol");

pub const imgui = sokol.imgui;

pub const time = struct {
    pub const setup = sokol.time.setup;
    pub const now = sokol.time.now;
    pub const diff = sokol.time.diff;
    pub const since = sokol.time.since;
    pub const laptime = sokol.time.laptime;
    pub const roundToCommonRefreshRate = sokol.time.roundToCommonRefreshRate;
    pub const sec = sokol.time.sec;
    pub const ms = sokol.time.ms;
    pub const us = sokol.time.us;
    pub const ns = sokol.time.ns;

    pub const DateTime = platform.DateTime;
    pub const timestamp = platform.timestamp;
    pub const localNow = platform.now;
    pub const local = platform.localTime;
    pub const localSeconds = platform.localTimeSeconds;

    /// 从引擎时钟启动起循环往返。period 为 0 → 1 → 0 的完整周期，单位为秒。
    pub fn pingPong(period: f64) f32 {
        std.debug.assert(period > 0);
        const elapsed = @mod(time.sec(time.now()), period);
        return core.pingPongProgress(@floatCast(elapsed / period));
    }
};

pub const batch = batchMod;
pub const camera = cameraMod;
pub const storage = platform.storage;
pub const save = platform.save;
pub const window = windowMod;

const assetsMod = @import("assets.zig");
const audioMod = @import("audio.zig");
const batchMod = @import("batch.zig");
const binMod = @import("internal/bin.zig");
const cameraMod = @import("camera.zig");
const core = @import("internal/core.zig");
const fetchMod = @import("internal/fetch.zig");
const graphicsMod = @import("graphics.zig");
const mathMod = @import("internal/math.zig");
const platform = @import("internal/platform.zig");
const textMod = @import("text.zig");
const touchMod = @import("touch.zig");
const windowMod = @import("window.zig");

pub const bin = struct {
    pub const encode = binMod.encode;
    pub const read = binMod.read;
    pub const decode = binMod.decode;
    pub const zlibMagic = binMod.zlibMagic;
    pub const encodeZlib = binMod.encodeZlib;
    pub const decodeZlib = binMod.decodeZlib;
    pub const inflateFile = binMod.inflateFile;
    pub const inflateZlib = binMod.inflateZlib;
};

/// 从内存同步解码，结果独立于输入字节，使用 result.deinit(gpa) 释放。
pub const decode = struct {
    const imageMod = @import("internal/image.zig");
    const vorbisMod = @import("internal/vorbis.zig");

    pub const Image = imageMod.Image;
    pub const Sound = vorbisMod.Sound;

    /// 解码 PNG，返回 RGBA8 像素。
    pub const png = imageMod.load;
    /// 解码 PNG 或 ICO，ICO 选取面积最大的图层。
    pub const icon = imageMod.loadIcon;
    /// 完整解码单声道或双声道 Ogg Vorbis，保留原采样率。
    pub const vorbis = Sound.init;
};

pub const FileName = assetsMod.FileName;
pub const path = assetsMod.filePath;
pub const i18n = assetsMod.i18n;

pub const assets = struct {
    pub const Pack = fetchMod.Pack;
    pub const Id = fetchMod.Id;
    pub const id = fetchMod.id;
    pub const addPack = fetchMod.addPack;

    pub const loadFile = fetchMod.loadFile;
    pub const tryLoadFile = fetchMod.tryLoadFile;

    pub const ImageOption = graphicsMod.ImageOption;
    pub const loadImagePath = graphicsMod.loadImage;
    /// 按清单名称加载独立 PNG，使用构建时记录的像素尺寸。
    pub fn loadImage(comptime name: FileName, option: ImageOption) Image {
        const size = comptime assetsMod.imageSize(name);
        return loadImagePath(path(name), size, option);
    }

    pub const loadAtlas = graphicsMod.atlas.load;
    pub const staticAtlas = assetsMod.atlas.getStatic;

    pub const LoadStats = fetchMod.Stats;
    /// 主线程查询。游戏用 loading 和 failed 判断是否就绪，二者均为零即可。
    /// 外置包计入普通加载进度。tryLoadFile 只计入调试用的 totalLoaded。
    pub const queryLoadStats = fetchMod.queryStats;
    /// 主线程按失败顺序取路径，索引小于 queryLoadStats().failed。
    /// 返回值借用到下一次 retry() 或引擎销毁为止。
    pub const failedPath = fetchMod.failedPath;
    /// 主线程重试全部失败请求，无需等待 loading 归零。
    pub const retry = fetchMod.retry;
};

pub const input = window.input;
pub const key = window.key;
pub const mouse = window.mouse;
pub const action = window.action;
pub const gamepad = window.gamepad;

pub const touch = struct {
    pub const Point = touchMod.Point;
    pub const Press = touchMod.Press;
    pub const Capture = touchMod.Capture;
    pub const State = touchMod.State;
    pub const points = touchMod.points;
    pub const capture = touchMod.capture;
    pub const captureIn = touchMod.captureIn;
    pub const block = touchMod.block;
    pub const query = touchMod.query;
    pub const anyReleased = touchMod.anyReleased;

    pub const gesture = touchMod.gesture;
    pub const Gamepad = touchMod.Gamepad;
};

pub const text = struct {
    pub const setDefaultSnap = textMod.setDefaultSnap;
    pub const isReady = textMod.isReady;
    pub const cacheVersion = textMod.cacheVersion;
    pub const String = textMod.String;
    pub const Ref = textMod.Ref;
    pub const Style = textMod.Style;
    pub const StyleRange = textMod.StyleRange;
    pub const styled = textMod.styled;
    pub const Option = textMod.Option;
    pub const Line = textMod.Line;
    pub const Lines = textMod.Lines;
    pub const LinesOption = textMod.LinesOption;
    pub const Layout = textMod.Layout;
    pub const drawNumber = textMod.drawNumber;
    pub const drawFmt = textMod.drawFmt;
    pub const drawNamed = textMod.drawNamed;
    pub const drawI18n = textMod.drawI18n;
    pub const drawI18nNamed = textMod.drawI18nNamed;
    pub const draw = textMod.draw;
    pub const drawVertices = textMod.drawVertices;
    pub const drawIn = textMod.drawIn;
    pub const drawLines = textMod.drawLines;
    pub const drawLinesIn = textMod.drawLinesIn;
    pub const measure = textMod.measure;
    pub const measureLines = textMod.measureLines;
    pub const lineHeight = textMod.lineHeight;
    pub const sizeToScale = textMod.sizeToScale;
    pub const count = textMod.count;
    pub const encodeCodepoint = textMod.encodeCodepoint;
    pub const encodeUtf8 = textMod.encodeUtf8;
    pub const nextIndex = textMod.nextIndex;
    pub const static = textMod.static;
    pub const system = textMod.system;
    pub const custom = textMod.custom;
};

pub const audio = struct {
    pub const Name = assetsMod.AudioName;
    pub const Ref = audioMod.Ref;
    pub const InitOption = audioMod.InitOption;
    pub const Sound = audioMod.Sound;
    /// 启用音频设备。引擎在窗口清理回调前关闭音频，届时可释放音效缓冲区。
    pub const init = audioMod.init;
    pub const setPaused = audioMod.setPaused;
    pub const setVolume = audioMod.setVolume;
    pub const changeVolume = audioMod.changeVolume;
};

pub const music = struct {
    pub const State = audioMod.MusicState;
    pub const Option = audioMod.MusicOption;
    pub const Decoder = audioMod.MusicDecoder;
    pub const CustomSource = audioMod.MusicSource.Custom;
    pub const fetchPath = audioMod.fetchMusic;
    pub const playPath = audioMod.playMusic;
    pub const setPaused = audioMod.setMusicPaused;
    pub const stop = audioMod.stopMusic;
    pub const getState = audioMod.getMusicState;
    pub const getVolume = audioMod.getMusicVolume;
    pub const setVolume = audioMod.setMusicVolume;
    pub const changeVolume = audioMod.changeMusicVolume;

    pub fn fetch(name: audio.Name) void {
        fetchPath(assetsMod.audioPath(name));
    }

    pub fn play(name: audio.Name, option: Option) void {
        playPath(assetsMod.audioPath(name), option);
    }
};

/// 播放时按需加载，只有循环音效会等待加载完成后播放。
/// 一次性音效若需首次触发就能播放，须提前预加载并等到资源就绪。
pub const sound = struct {
    pub const Handle = audioMod.SoundHandle;
    pub const Option = audioMod.Sound.Option;
    pub const fetchPath = audioMod.fetchSound;
    pub const playPath = audioMod.playSound;
    pub const playPathOption = audioMod.playSoundOption;
    pub const stop = audioMod.stopSound;
    pub const stopAll = audioMod.stopSounds;
    pub const getVolume = audioMod.getSoundVolume;
    pub const setVolume = audioMod.setSoundVolume;
    pub const changeVolume = audioMod.changeSoundVolume;

    pub fn fetch(name: audio.Name) void {
        fetchPath(assetsMod.audioPath(name));
    }

    pub fn play(name: audio.Name) void {
        playPath(assetsMod.audioPath(name));
    }

    pub fn playOption(name: audio.Name, option: Option) ?Handle {
        return playPathOption(assetsMod.audioPath(name), option);
    }
};

/// 主线程按需查询，各项统计独立采样。内存和纹理大小均以字节为单位。
pub const stats = struct {
    /// 引擎统计分配器跟踪的当前用量和峰值，不含其他分配器的内存。
    pub const memory = platform.memoryStats;
    pub const Frame = graphicsMod.FrameStats;
    /// 从本次 beginDraw 开始到查询时已记录的文字和顶点数量。
    pub const frame = graphicsMod.frameStats;
    /// 上一次图形提交完成时统计的绘制调用次数。
    pub const drawCalls = graphicsMod.drawCalls;
    pub const commands = batchMod.commandStats;
    pub const texture = graphicsMod.textureStats;
    pub const assets = assetsMod.queryStats;
    pub const font = textMod.queryStats;
    pub const audio = audioMod.queryStats;

    pub const Timing = struct {
        intervalMs: f64, // 窗口提供的帧间隔。
        frameMs: f64, // 上一帧回调耗时。
        beginPassMs: f64, // 最近一次开启窗口渲染通道的 CPU 耗时。
    };

    pub fn timing() Timing {
        return .{
            .intervalMs = sokol.app.frameDuration() * 1000,
            .frameMs = time.ms(window.frameCost),
            .beginPassMs = time.ms(batch.beginPassCost),
        };
    }
};

/// zhu.zig 与扩展模块有意相互导入。扩展和游戏一样只通过 zhu 的公开 API
/// 使用引擎，不直接导入各实现文件，以检验这些接口是否够用、易用。
pub const extend = struct {
    pub const debug = @import("extend/debug.zig");
    pub const midi = @import("extend/midi.zig");
    pub const slot = @import("extend/slot.zig");
    pub const effect = @import("extend/effect.zig");
    pub const spatial = @import("extend/spatial.zig");
    pub const tiled = @import("extend/tiled.zig");
    pub const widget = @import("extend/widget.zig");
};

pub const Image = graphicsMod.Image;
pub const Vertex = graphicsMod.Vertex;
pub const Quad = graphicsMod.Quad;
pub const NineImage = graphicsMod.NineImage;
pub const Atlas = graphicsMod.Atlas;
pub const Color = graphicsMod.Color;
pub const Frames = graphicsMod.Frames;
pub const Sheet = graphicsMod.Sheet;
pub const Animation = graphicsMod.Animation;
pub const Animator = graphicsMod.Animator;
pub const SheetAnimator = graphicsMod.SheetAnimator;
pub const FrameAnimator = graphicsMod.FrameAnimator;
pub const Camera = cameraMod.Camera;

pub const graphics = struct {
    pub const View = graphicsMod.View;
    pub const Pipeline = graphicsMod.Pipeline;
    pub const ShaderDesc = graphicsMod.ShaderDesc;
    pub const BlendState = graphicsMod.BlendState;

    pub const RenderPass = batchMod.RenderPass;
    pub const RenderTarget = graphicsMod.RenderTarget;
    pub const Filter = graphicsMod.Filter;
    pub const Snap = graphicsMod.Snap;
    pub const Flip = graphicsMod.Flip;
    pub const createCircle = graphicsMod.createCircle;
    pub const createRenderTarget = graphicsMod.createRenderTarget;
    pub const writableImage = graphicsMod.writableImage;
    pub const queryViewSize = graphicsMod.queryViewSize;
    /// 绘制前设置已登记视图的流水线，传入 null 恢复默认值。
    pub const setViewPipeline = graphicsMod.setViewPipeline;

    pub const Blend = graphicsMod.Blend;
    pub const createQuadPipeline = graphicsMod.createQuadPipeline;
    pub const createPipeline = graphicsMod.createPipeline;
};

/// 属性动画可共享同一进度。ZhuYu 前缀保留给引擎预设标签。
pub const motion = struct {
    pub const Progress = core.Progress;
    pub const Sequence = core.Sequence;
    pub const Keyframe = core.Keyframe;
    pub const sample = core.sample;
    pub const sampleKeys = core.sampleKeys;

    pub const Curve = core.Curve;
    pub const Tween = core.Tween;
    pub const Spring = core.Spring;

    pub const Move = Curve(Vector2, .ZhuYuMove);
    pub const Fade = Curve(f32, .ZhuYuFade);
    pub const Rotate = Curve(f32, .ZhuYuRotate); // 弧度
    pub const Zoom = Curve(f32, .ZhuYuZoom); // 等比缩放
    pub const Scale = Curve(Vector2, .ZhuYuScale); // 两轴独立缩放
    pub const Tint = Curve(Color, .ZhuYuTint);

    /// 当前帧的视觉属性。默认值保持基础样式。
    pub const Visual = struct {
        offset: Vector2 = .zero,
        alpha: f32 = 1,
        radian: f32 = 0,
        scale: Vector2 = .one,
        color: Color.Float = .white,

        /// 图片和加色一起淡出，乘色自身的透明度不影响加色。
        pub fn applyBatch(self: Visual, base: batch.Option) batch.Option {
            var result = base;
            result.offset = base.offset.add(self.offset);
            result.scale = base.scale.mul(self.scale);
            result.radian += self.radian;
            result.colorAdd = base.colorAdd.scaleAlpha(self.alpha);
            const tint = self.color.scaleAlpha(self.alpha);
            // 只调整透明度时保留原始乘色和倍率，避免重新量化。
            if (tint.r == 1 and tint.g == 1 and tint.b == 1) {
                result.color = base.color.scaleAlpha(tint.a);
                return result;
            }
            var color = base.color.toFloat().mul(tint);
            color.r *= base.colorScale;
            color.g *= base.colorScale;
            color.b *= base.colorScale;
            return result.withFloatColor(color);
        }

        /// 文字绕排版锚点旋转，乘色在合成后限制到 0～1。
        pub fn applyText(self: Visual, base: text.Option) text.Option {
            var result = base;
            result.offset = base.offset.add(self.offset);
            result.scale = base.scale.mul(self.scale);
            result.radian += self.radian;
            const color = base.color.toFloat().mul(self.color);
            result.color = .fromFloat(color.scaleAlpha(self.alpha));
            return result;
        }
    };
};

pub const Timer = core.Timer;
pub const FixedStep = core.FixedStep;
pub const Ease = core.Ease;
pub const ease = core.ease;
pub const applyEase = core.applyEase;
pub const dampFactor = core.dampFactor;
pub const enums = core.enums;
pub const Axis = mathMod.Axis;
pub const Direction = mathMod.Direction;
pub const Side = mathMod.Side;
pub const Vector2 = mathMod.Vector2;
pub const Vector4 = mathMod.Vector4;
pub const Segment = mathMod.Segment;
pub const Rect = mathMod.Rect;
pub const Circle = mathMod.Circle;
pub const RightTriangle = mathMod.RightTriangle;
pub const Sector = mathMod.Sector;
pub const Arc = mathMod.Arc;
pub const RoundRect = mathMod.RoundRect;
pub const Shape = mathMod.Shape;
pub const random = platform.random;

pub const isMobile = platform.isMobile;
pub const isWeb = platform.isWeb;

// buildAndroid 使用的安卓入口、日志和 panic 配置。
pub const android = struct {
    pub const main = @import("internal/android.zig").sokol_main;
    pub const log = @import("internal/android.zig").log;
    pub const panic = @import("internal/android.zig").panic;
};

pub const epsilon = mathMod.epsilon;

pub const ratio = mathMod.ratio;
pub const approach = mathMod.approach;
pub const progress = mathMod.progress;
pub const image = assetsMod.atlas.get;
pub const frames = assetsMod.atlas.getFrames;
pub const getImage = assetsMod.getImage;
pub const systemLanguage = platform.systemLanguage;
pub const frameCount = platform.frameCount;
pub const panic = std.debug.panic;
pub const oom = core.oom;
pub const Hash = core.Hash;
pub const hash = core.hash;
pub const format = core.format;
pub const formatZ = core.formatZ;
pub const formatNamed = core.formatNamed;
pub const toIndex = core.toIndex;
pub const readInt = core.readInt;

pub const SetupOption = struct {
    fetch: fetchMod.SetupOption = .{},
    storage: ?[]const u8 = null, // 应用数据名称；为空时不初始化存档。
};

/// 配置引擎依赖；指定 storage 时同时初始化用户数据存储。
pub fn setup(info: std.process.Init, option: SetupOption) void {
    const gpa = platform.setup(info, option.storage);
    fetchMod.setup(info.io, gpa, option.fetch);
    assetsMod.setup(gpa, systemLanguage());
    audioMod.setup(info.io, gpa);
    textMod.setup(gpa);
    window.key.mayNotHave = platform.mayNotHaveKeyboard();
    if (window.key.mayNotHave) input.lastDevice = .touch;
}

test "compile zhu modules" {
    std.testing.refAllDecls(@This());

    std.testing.refAllDecls(extend.debug);
    std.testing.refAllDecls(extend.midi);
    std.testing.refAllDecls(extend.effect);
    std.testing.refAllDecls(extend.effect.Emitter);
    std.testing.refAllDecls(extend.effect.EmitterGroup.Config);
    std.testing.refAllDecls(extend.effect.EmitterGroup);
    std.testing.refAllDecls(extend.effect.Trail);
    std.testing.refAllDecls(extend.slot);
    std.testing.refAllDecls(extend.spatial);
    std.testing.refAllDecls(extend.tiled);
    std.testing.refAllDecls(extend.widget);
    std.testing.refAllDecls(graphicsMod);
    std.testing.refAllDecls(storage);
    std.testing.refAllDecls(save);
    std.testing.refAllDecls(text);
    std.testing.refAllDecls(touchMod);
    std.testing.refAllDecls(assetsMod);
    std.testing.refAllDecls(audioMod);
    std.testing.refAllDecls(batchMod);
    std.testing.refAllDecls(cameraMod);
    std.testing.refAllDecls(mathMod);
    std.testing.refAllDecls(windowMod);
}
