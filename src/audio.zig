const std = @import("std");
const sk = @import("sokol");

const assets = @import("assets.zig");
const core = @import("internal/core.zig");
const platform = @import("internal/platform.zig");
const vorbis = @import("internal/vorbis.zig");

const Allocator = std.mem.Allocator;
const HashMap = std.AutoHashMapUnmanaged;
const FetchResult = assets.fetch.Result;

/// 配置中的音频引用。清单没有命名音频时只接受路径。
pub const Ref = if (core.enums.len(assets.AudioName) != 0) union(enum) {
    name: assets.AudioName,
    path: []const u8,

    pub fn resolve(self: Ref) []const u8 {
        return switch (self) {
            .name => |name| assets.audioPath(name),
            .path => |path| path,
        };
    }
} else union(enum) {
    path: []const u8,

    pub fn resolve(self: Ref) []const u8 {
        return self.path;
    }
};

// 缓存仅由主线程访问。null 表示首次加载中，失败后保留 LoadFailed 直到重试成功。
const SoundEntry = error{LoadFailed}!?SoundSource;
const MusicEntry = error{LoadFailed}!?MusicSource;
var soundCache: HashMap(assets.Id, SoundEntry) = .empty;
var musicCache: HashMap(assets.Id, MusicEntry) = .empty;

var io: std.Io = undefined;
var gpa: Allocator = undefined;
var paused: std.atomic.Value(bool) = .init(false);
var suspended: std.atomic.Value(bool) = .init(false);

pub const InitOption = struct {
    sampleRate: i32 = 0, // 0 请求默认的 44100 Hz，实际采样率以音频后端返回值为准。
    channels: i32 = 2,
    bufferFrames: i32 = 0, // 0 使用后端默认缓冲大小。
    // 自定义回调接管音频输出。
    streamCallback: ?*const fn ([*c]f32, i32, i32) callconv(.c) void = null,
    // 音频运行期间保持列表和后缀有效且不可修改。
    decoders: []const MusicDecoder = &.{},
};

// 引擎提供共享分配器和 IO，游戏调用 init 时才启动音频设备。
pub fn setup(io_: std.Io, gpa_: Allocator) void {
    io, gpa = .{ io_, gpa_ };
}

pub fn init(soundBuffer: []Sound, comptime option: InitOption) void {
    std.debug.assert(!sk.audio.isvalid());
    std.debug.assert(option.channels == 1 or option.channels == 2);
    std.debug.assert(soundBuffer.len -| 1 <= std.math.maxInt(u32));
    sounds = soundBuffer;
    for (sounds) |*sound| sound.* = .{};

    sk.audio.setup(.{
        .sample_rate = option.sampleRate,
        .num_channels = option.channels,
        .buffer_frames = option.bufferFrames,
        .stream_cb = option.streamCallback orelse audioCallback,
        .logger = .{ .func = sk.log.func },
        .allocator = platform.sokolAllocator(sk.audio.Allocator),
    });
    if (!sk.audio.isvalid()) return sk.audio.shutdown();
    musicDecoders = option.decoders;

    const requested = if (option.sampleRate == 0) 44100 else option.sampleRate;
    const actual = sk.audio.sampleRate();
    if (requested != actual) {
        std.log.warn("audio sample rate differs: requested {} Hz, got {} Hz", .{
            requested, actual,
        });
    }
}

pub fn deinit() void {
    sk.audio.shutdown();

    var soundSources = soundCache.valueIterator();
    while (soundSources.next()) |entry| {
        if (entry.* catch continue) |source| source.deinit(gpa);
    }
    soundCache.deinit(gpa);

    var musicSources = musicCache.valueIterator();
    while (musicSources.next()) |entry| {
        if (entry.* catch continue) |source| source.deinit();
    }
    musicCache.deinit(gpa);
}

pub fn soundCount() usize {
    return if (sk.audio.isvalid()) soundCache.count() else 0;
}

pub fn musicCount() usize {
    return if (sk.audio.isvalid()) musicCache.count() else 0;
}

fn warnSampleRate(path: []const u8, rate: u32, outputRate: u32) void {
    if (rate != outputRate) {
        std.log.warn("audio sample rate differs: {s} is {} Hz, output is {} Hz", .{
            path, rate, outputRate,
        });
    }
}

/// 暂停或恢复内置混音，保留音乐和音效的播放位置。
pub fn setPaused(value: bool) void {
    paused.store(value, .release);
}

// 内置混音的挂起状态独立于游戏手动暂停。
pub fn setSuspended(value: bool) void {
    suspended.store(value, .release);
}

pub fn setVolume(volume: f32) void {
    setMusicVolume(volume);
    setSoundVolume(volume);
}

pub fn changeVolume(amount: f32) void {
    changeMusicVolume(amount);
    changeSoundVolume(amount);
}

pub fn getMusicVolume() f32 {
    return musicVolume.load(.acquire);
}

pub fn setMusicVolume(volume: f32) void {
    musicVolume.store(std.math.clamp(volume, 0, 1), .release);
}

pub fn changeMusicVolume(amount: f32) void {
    setMusicVolume(getMusicVolume() + amount);
}

pub fn getSoundVolume() f32 {
    return soundVolume.load(.acquire);
}

pub fn setSoundVolume(volume: f32) void {
    soundVolume.store(std.math.clamp(volume, 0, 1), .release);
}

pub fn changeSoundVolume(amount: f32) void {
    setSoundVolume(getSoundVolume() + amount);
}

var musicMutex: std.Io.Mutex = .init;
var musicVolume: std.atomic.Value(f32) = .init(1);
var music: struct {
    pending: ?MusicRequest = null, // 等待音源或切换时机的最新请求。
    current: ?Music = null, // 当前曲目，停止后仍保留。
    fading: ?Music = null, // 交叉淡化期间仍在播放的旧曲。
    stopping: ?Fade = null, // 停止时，对新旧曲混合后的输出一起淡出。
    // current 只冻结旧曲，all 同时暂停待播的新曲。
    pause: enum { none, current, all } = .none,
} = .{};

/// idle 表示没有当前曲目和待播请求，stopped 保留已停止的曲目。
pub const MusicState = enum(u8) { idle, pending, playing, paused, stopped };
// 持有 musicMutex 时写入，保证快照按音乐状态的更新顺序发布。
var musicStateSnapshot: std.atomic.Value(MusicState) = .init(.idle);

pub const MusicDecoder = struct {
    extensions: []const []const u8,
    // 文件字节仅在 open 调用期间借用。
    open: *const fn (Allocator, []const u8, u32) anyerror!MusicSource.Custom,
};

var musicDecoders: []const MusicDecoder = &.{};

pub const MusicSource = union(enum) {
    vorbis: *vorbis.Player,
    custom: Custom,

    pub const Custom = struct {
        ptr: *anyopaque,
        vtable: *const VTable,

        pub const VTable = struct {
            // 生成交错 PCM，返回帧数。缓冲区未写满表示曲目结束。
            fillSamples: *const fn (*anyopaque, []f32, i32) i32,
            // 复位后，非空缓冲区必须能读到至少一帧。
            reset: *const fn (*anyopaque) void,
            deinit: *const fn (*anyopaque, Allocator) void,
        };
    };

    /// Vorbis 资源采样率需与实际输出一致。
    fn init(path: []const u8, data: []const u8, rate: u32) !MusicSource {
        const ext = std.fs.path.extension(path);
        if (std.ascii.eqlIgnoreCase(ext, ".ogg")) {
            const player = try gpa.create(vorbis.Player);
            errdefer gpa.destroy(player);
            try player.init(gpa, data);
            // 音乐必须包含可播放的帧。
            std.debug.assert(player.sampleCount > 0);
            return .{ .vorbis = player };
        }

        for (musicDecoders) |decoder| {
            for (decoder.extensions) |extension| {
                if (!std.ascii.eqlIgnoreCase(ext, extension)) continue;
                return .{ .custom = try decoder.open(gpa, data, rate) };
            }
        }
        return error.UnsupportedMusicFormat;
    }

    /// 释放播放器及其持有的数据。
    fn deinit(self: MusicSource) void {
        switch (self) {
            .vorbis => |player| {
                player.deinit();
                gpa.destroy(player);
            },
            .custom => |source| source.vtable.deinit(source.ptr, gpa),
        }
    }

    /// 将当前格式的解码器复位到音乐开头。
    pub fn reset(self: MusicSource) void {
        switch (self) {
            .vorbis => |player| player.reset(),
            .custom => |source| source.vtable.reset(source.ptr),
        }
    }

    /// 生成交错 PCM，返回实际填充的帧数。
    pub fn fillSamples(self: MusicSource, buffer: []f32, channels: i32) i32 {
        return switch (self) {
            .vorbis => |player| {
                const frames = player.fillSamples(buffer, channels) catch |err|
                    std.debug.panic("vorbis decode failed: {}", .{err});
                return @intCast(frames);
            },
            .custom => |src| src.vtable.fillSamples(src.ptr, buffer, channels),
        };
    }
};

const Music = struct {
    source: MusicSource,
    assetId: assets.Id,
    playing: bool = true,
    loop: bool = true,
    fade: ?Fade = null,
};

// 请求只保存时长（帧数），开始淡化时才创建可递减的进度。
const MusicRequest = struct {
    source: ?MusicSource,
    assetId: assets.Id,
    loop: bool,
    fadeIn: u64,
    fadeOut: u64,
    immediate: bool,
};

// 总帧数用于计算增益，剩余帧数随混音推进。
const Fade = struct { frames: u64, remaining: u64 };
pub const MusicOption = struct {
    loop: bool = true,
    fadeIn: f32 = 0, // 新曲淡入时长，单位为秒。
    fadeOut: f32 = 0, // 切歌时旧曲的淡出时长，单位为秒。
    immediate: bool = false, // 新曲就绪即接管，跳过旧曲淡出。
};

fn loadMusic(path: []const u8, assetId: assets.Id) MusicEntry {
    const entry = musicCache.getOrPut(gpa, assetId) catch core.oom();
    if (entry.found_existing) return entry.value_ptr.*;
    entry.value_ptr.* = null;
    assets.fetch.load(path, assetId, musicLoaded, .{});
    return null;
}

/// 音频启用后，提前加载音乐并初始化解码器，不开始播放。
pub fn fetchMusic(path: []const u8) void {
    if (!sk.audio.isvalid()) return;
    _ = loadMusic(path, assets.id(path)) catch return;
}

/// 新请求取代旧的待播请求，加载失败时保留原曲的播放或暂停状态。
/// 新曲就绪后切换，重播正在播放的同曲时直接从头播放。
pub fn playMusic(path: []const u8, option: MusicOption) void {
    if (!sk.audio.isvalid()) return;
    const fadeIn = fadeFrames(option.fadeIn);
    const fadeOut = if (option.immediate) 0 else fadeFrames(option.fadeOut);

    const assetId = assets.id(path);
    const result = loadMusic(path, assetId);

    musicMutex.lockUncancelable(io);
    defer musicMutex.unlock(io);

    const source = result catch return cancelPendingMusic();
    if (music.pause == .all) music.pause = .current;
    music.pending = .{
        .source = source,
        .assetId = assetId,
        .loop = option.loop,
        .fadeIn = fadeIn,
        .fadeOut = fadeOut,
        .immediate = option.immediate,
    };
    updatePendingMusic();
}

fn musicLoaded(index: u64, path: [:0]const u8, result: FetchResult) void {
    const assetId: assets.Id = @intCast(index);
    const source: ?MusicSource = if (result) |content| blk: {
        const rate: u32 = @intCast(sk.audio.sampleRate());
        const value = MusicSource.init(path, content.bytes, rate) catch |err|
            std.debug.panic("music init failed: {s}: {}", .{ path, err });
        if (value == .vorbis) warnSampleRate(path, value.vorbis.sampleRate, rate);
        break :blk value;
    } else |_| null;
    musicCache.getPtr(assetId).?.* = source orelse error.LoadFailed;

    musicMutex.lockUncancelable(io);
    defer musicMutex.unlock(io);
    const request = if (music.pending) |*pending| pending else return;
    if (request.assetId != assetId or request.source != null) return;
    request.source = source orelse return cancelPendingMusic();
    updatePendingMusic();
}

// 主线程处理立即切换和暂停中的换曲，其余请求由混音线程在合适时机启动。
fn updatePendingMusic() void {
    if (music.pending) |request| {
        const replace = request.immediate or music.pause == .current;
        if (replace and music.pause != .all and request.source != null) {
            finishMusic();
            startPendingMusic();
        }
    }
    musicStateSnapshot.store(musicState(), .monotonic);
}

// 持有 musicMutex 时调用，只取消待播请求。
fn cancelPendingMusic() void {
    music.pending = null;
    if (music.pause == .current) music.pause = .all;
    if (!musicActive()) music.pause = .none;
    musicStateSnapshot.store(musicState(), .monotonic);
}

fn startPendingMusic() void {
    const request = music.pending orelse return;
    const source = request.source orelse return;
    if (music.stopping != null) return;

    const current = music.current;
    const id = request.assetId;
    // 播放中的同曲共用一个解码器，直接复位重播。
    const same = if (current) |track| track.playing and track.assetId == id else false;
    const fade = !same and (request.fadeIn != 0 or request.fadeOut != 0);
    const entering = if (current) |track| track.fade != null else false;
    // 上一次淡入或淡出仍在进行时，新的渐变请求继续等待。
    if (fade and (entering or music.fading != null)) return;

    music.fading = null;
    if (current) |track| {
        if (fade and request.fadeOut != 0 and track.playing) {
            music.fading = track;
            music.fading.?.fade = newFade(request.fadeOut);
        }
    }
    source.reset();
    music.current = .{
        .source = source,
        .assetId = id,
        .loop = request.loop,
        .fade = if (fade and request.fadeIn != 0) newFade(request.fadeIn) else null,
    };
    music.pending = null;
}

pub fn pauseMusic() void {
    setMusicPaused(true);
}

pub fn unpauseMusic() void {
    setMusicPaused(false);
}

fn setMusicPaused(value: bool) void {
    if (!sk.audio.isvalid()) return;
    musicMutex.lockUncancelable(io);
    defer musicMutex.unlock(io);
    const state = musicState();
    const canPause = state != .idle and state != .stopped;
    music.pause = if (value and canPause) .all else .none;
    updatePendingMusic();
}

/// 取消待播请求，淡化时长以秒为单位。
pub fn stopMusic(fade: f32) void {
    if (!sk.audio.isvalid()) return;
    const frames = if (fade == 0) 0 else fadeFrames(fade);
    musicMutex.lockUncancelable(io);
    defer musicMutex.unlock(io);
    music.pending = null;
    if (frames != 0 and musicState() == .playing) {
        if (music.stopping == null) music.stopping = newFade(frames);
    } else finishMusic();
    musicStateSnapshot.store(musicState(), .monotonic);
}

/// 返回音乐播放状态快照。设备未启用或已关闭时返回 idle。
pub fn getMusicState() MusicState {
    if (!sk.audio.isvalid()) return .idle;
    return musicStateSnapshot.load(.monotonic);
}

fn musicActive() bool {
    const track = music.current orelse return false;
    return track.playing or music.fading != null or music.stopping != null;
}

fn musicState() MusicState {
    if (music.pause != .none) return .paused;
    if (musicActive()) return .playing;
    if (music.pending != null) return .pending;
    return if (music.current != null) .stopped else .idle;
}

fn finishMusic() void {
    if (music.current) |*track| {
        track.playing = false;
        track.fade = null;
    }
    music.fading = null;
    music.stopping = null;
    music.pause = .none;
}

fn fadeFrames(seconds: f32) u64 {
    std.debug.assert(seconds >= 0 and std.math.isFinite(seconds));
    const rate: f64 = sk.audio.sampleRate();
    return @intFromFloat(@round(rate * seconds));
}

fn newFade(frames: u64) Fade {
    return .{ .frames = frames, .remaining = frames };
}

pub const Sound = struct {
    pub const Option = struct {
        loop: bool = false,
        left: f32 = 1,
        right: f32 = 1,
        pitch: f32 = 1, // 播放速度倍率，必须是有限正数。
    };
    source: ?SoundSource = null,
    option: Option = .{},
    assetId: ?assets.Id = null,

    frame: f64 = 0,
    version: u32 = 0,
};

const SoundSource = vorbis.Sound;
pub const SoundHandle = struct { index: u32, version: u32 };

var soundMutex: std.Io.Mutex = .init;
var soundVolume: std.atomic.Value(f32) = .init(1);
var sounds: []Sound = &.{};
var soundVersion: u32 = 0;

fn loadSound(path: []const u8, assetId: assets.Id) SoundEntry {
    const entry = soundCache.getOrPut(gpa, assetId) catch core.oom();
    if (entry.found_existing) return entry.value_ptr.*;
    entry.value_ptr.* = null;
    // assets.fetch 在后台解码，交付后由音效缓存释放 PCM。
    assets.fetch.load(path, assetId, soundLoaded, .{ .kind = .sound, .free = false });
    return null;
}

/// 音频启用后，提前加载并解码音效，不开始播放。
pub fn fetchSound(path: []const u8) void {
    if (!sk.audio.isvalid()) return;
    _ = loadSound(path, assets.id(path)) catch return;
}

pub fn playSound(path: []const u8) void {
    _ = playSoundOption(path, .{});
}

/// 音频未启用、资源等待重试或没有空闲音效槽位时返回 null。
pub fn playSoundOption(path: []const u8, option: Sound.Option) ?SoundHandle {
    if (!sk.audio.isvalid()) return null;
    std.debug.assert(std.math.isFinite(option.pitch) and option.pitch > 0);

    var opt = option;
    opt.left = std.math.clamp(opt.left, 0.0, 1.0);
    opt.right = std.math.clamp(opt.right, 0.0, 1.0);
    const id = assets.id(path);
    const source = loadSound(path, id) catch return null;

    soundMutex.lockUncancelable(io);
    defer soundMutex.unlock(io);

    const index = allocSoundIndex() orelse return null;
    soundVersion +%= 1;
    sounds[index] = .{
        .assetId = id,
        .source = source,
        .option = opt,
        .version = soundVersion,
    };
    return .{ .index = index, .version = soundVersion };
}

/// 在主线程启动或取消等待同一资源的全部音效。
fn soundLoaded(index: u64, path: [:0]const u8, result: FetchResult) void {
    const assetId: assets.Id = @intCast(index);
    const source = if (result) |content| content.sound else |_| null;
    if (source) |ready| {
        warnSampleRate(path, ready.sampleRate, @intCast(sk.audio.sampleRate()));
    }
    soundCache.getPtr(assetId).?.* = source orelse error.LoadFailed;

    soundMutex.lockUncancelable(io);
    defer soundMutex.unlock(io);
    for (sounds) |*sound| {
        if (sound.source != null or sound.assetId != assetId) continue;
        if (source) |ready| sound.source = ready else sound.* = .{};
    }
}

/// 停止播放或取消等待中的音效实例。过期句柄不影响当前音效。
pub fn stopSound(handle: SoundHandle) void {
    if (!sk.audio.isvalid()) return;
    soundMutex.lockUncancelable(io);
    defer soundMutex.unlock(io);

    if (handle.index >= sounds.len) return;
    const sound = &sounds[handle.index];
    if (sound.assetId != null and sound.version == handle.version) sound.* = .{};
}

pub fn stopSounds() void {
    if (!sk.audio.isvalid()) return;
    soundMutex.lockUncancelable(io);
    defer soundMutex.unlock(io);
    for (sounds) |*sound| sound.* = .{};
}

fn allocSoundIndex() ?u32 {
    for (sounds, 0..) |*sound, index| {
        if (sound.assetId == null) return @intCast(index);
    }
    return null;
}

export fn audioCallback(b: [*c]f32, frames: i32, channels: i32) void {
    const len = @as(usize, @intCast(frames * channels));
    const buffer = b[0..len];
    @memset(buffer, 0);
    if (paused.load(.acquire) or suspended.load(.acquire)) return;

    const outputChannels: usize = @intCast(channels);
    {
        musicMutex.lockUncancelable(io);
        defer musicMutex.unlock(io);
        fillMusic(buffer, outputChannels);
        musicStateSnapshot.store(musicState(), .monotonic);
    }
    soundMutex.lockUncancelable(io);
    defer soundMutex.unlock(io);
    fillSound(buffer, outputChannels);
}

fn fillMusic(buffer: []f32, channels: usize) void {
    if (music.pause != .none) return;
    if (music.stopping) |*fade| {
        const frames: usize = @intCast(@min(fade.remaining, buffer.len / channels));
        const len = frames * channels;
        mixMusic(buffer[0..len], channels);
        for (0..frames) |frame| {
            const gain = fadeGain(fade.*, frame);
            const offset = frame * channels;
            for (buffer[offset..][0..channels]) |*sample| sample.* *= gain;
        }
        fade.remaining -= frames;
        if (fade.remaining == 0) finishMusic();
        // 淡出完成后，可用缓冲区剩余帧播放新曲。
        if (len < buffer.len) mixMusic(buffer[len..], channels);
        return;
    }
    mixMusic(buffer, channels);
}

fn fadeGain(fade: Fade, frame: usize) f32 {
    const total: f32 = @floatFromInt(fade.frames);
    const remaining: f32 = @floatFromInt(fade.remaining - frame);
    return remaining / total;
}

fn mixMusic(buffer: []f32, channels: usize) void {
    const volume = musicVolume.load(.acquire);
    var scratch: [512]f32 = undefined;
    var rest = buffer;
    while (rest.len != 0) {
        startPendingMusic();
        const track = if (music.current) |*value| value else return;
        const previous = if (music.fading) |*old| old else null;
        const incoming = if (track.fade) |fade| fade.remaining else 0;
        const outgoing = if (previous) |old| old.fade.?.remaining else 0;
        const transition = @max(incoming, outgoing);
        if (transition == 0) {
            const len = readMusic(track, rest, channels);
            for (rest[0..len]) |*sample| sample.* *= volume;
            return;
        }

        const limit = @min(rest.len, scratch.len) / channels;
        const frames: usize = @intCast(@min(transition, limit));
        const len = frames * channels;
        const next = rest[0..len];
        _ = readMusic(track, next, channels);
        applyTrackFade(track, next, channels, false);

        if (previous) |old| {
            const oldFrames: usize = @intCast(@min(outgoing, frames));
            const tail = scratch[0 .. oldFrames * channels];
            @memset(tail, 0);
            _ = readMusic(old, tail, channels);
            applyTrackFade(old, tail, channels, true);
            for (next[0..tail.len], tail) |*sample, fading| sample.* += fading;
            if (old.fade == null) music.fading = null;
        }
        for (next) |*sample| sample.* *= volume;
        rest = rest[len..];
    }
}

fn applyTrackFade(track: *Music, buffer: []f32, channels: usize, out: bool) void {
    const fade = if (track.fade) |*value| value else return;
    const frames: usize = @intCast(@min(fade.remaining, buffer.len / channels));
    for (0..frames) |frame| {
        const remaining = fadeGain(fade.*, frame);
        const gain = if (out) remaining else 1 - remaining;
        const offset = frame * channels;
        for (buffer[offset..][0..channels]) |*sample| sample.* *= gain;
    }
    fade.remaining -= frames;
    if (fade.remaining == 0 or !track.playing) track.fade = null;
}

fn readMusic(track: *Music, buffer: []f32, channels: usize) usize {
    const source = track.source;
    const countChannels: i32 = @intCast(channels);
    var len: usize = 0;
    var afterReset = false;
    while (track.playing) {
        const frames = source.fillSamples(buffer[len..], countChannels);
        std.debug.assert(!afterReset or frames != 0);
        len += @as(usize, @intCast(frames)) * channels;
        if (len == buffer.len) break;
        if (track.loop) {
            source.reset();
            afterReset = true;
        } else track.playing = false;
    }
    return len;
}

fn fillSound(buffer: []f32, channels: usize) void {
    const volume = soundVolume.load(.acquire);

    for (sounds) |*sound| {
        if (sound.source == null) continue;
        mixSound(buffer, channels, sound, volume);
    }
}

fn mixSound(buffer: []f32, channels: usize, sound: *Sound, volume: f32) void {
    const source = sound.source.?;
    const frames = source.samples.len / source.channels;
    const end: f64 = @floatFromInt(frames);
    const pitch: f64 = sound.option.pitch;
    const loop = sound.option.loop;
    const step = if (loop and pitch >= end) @mod(pitch, end) else pitch;
    const left = volume * sound.option.left;
    const right = volume * sound.option.right;
    const rightOffset = source.channels - 1;
    var position = sound.frame;

    for (0..buffer.len / channels) |frame| {
        const whole = @floor(position);
        const index: usize = @intFromFloat(whole);
        const fraction: f32 = @floatCast(position - whole);
        const next = if (index + 1 < frames) index + 1 else if (loop) 0 else index;
        const a = source.samples[index * source.channels ..];
        const b = source.samples[next * source.channels ..];
        const l = std.math.lerp(a[0], b[0], fraction) * left;
        const r = std.math.lerp(a[rightOffset], b[rightOffset], fraction) * right;
        if (channels == 1) {
            buffer[frame] += (l + r) * 0.5;
        } else {
            const output = frame * 2;
            buffer[output] += l;
            buffer[output + 1] += r;
        }

        position += step;
        if (position >= end) {
            if (!loop) {
                sound.* = .{};
                return;
            }
            position -= end;
        }
    }
    sound.frame = position;
}
