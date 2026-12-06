//! 使用调用方缓冲的 2D 粒子发射器。
const std = @import("std");
const batch = @import("../batch.zig");
const core = @import("../internal/core.zig");
const graphics = @import("../graphics.zig");
const math = @import("../internal/math.zig");

const Color = graphics.Color;
const Image = graphics.Image;
const Vector2 = math.Vector2;

pub const Range = struct {
    min: f32,
    max: f32,

    fn valid(self: Range) bool {
        return std.math.isFinite(self.min) and std.math.isFinite(self.max) and
            self.min <= self.max;
    }

    fn pick(self: Range, random: std.Random) f32 {
        if (self.min == self.max) return self.min;
        return std.math.lerp(self.min, self.max, random.float(f32));
    }
};

/// 发射区域使用相对于发射位置的坐标。
pub const Area = union(enum) {
    point,
    rect: math.Rect,
    circle: math.Circle,
    ring: struct { circle: math.Circle, innerRadius: f32 },
};

pub const Visual = union(enum) {
    /// 使用 batch.init 提供的基础图片。
    white,
    image: Image,
    /// 在生命周期内依次播放一次。帧必须使用同一图集和采样方式。
    frames: []const Image,
};

pub const Options = struct {
    /// 每秒持续发射数，0 时只使用 burst。
    rate: f32 = 0,
    area: Area = .point,
    life: Range = .{ .min = 0.5, .max = 1 },
    speed: Range = .{ .min = 20, .max = 40 },
    direction: f32 = 0,
    spread: f32 = 2 * std.math.pi,
    /// 使用从发射区域中心向外的方向，再叠加 direction 和 spread。
    outward: bool = false,
    acceleration: Vector2 = .zero,
    radial: f32 = 0,
    tangent: f32 = 0,
    damping: f32 = 0,
    rotation: Range = .{ .min = 0, .max = 0 },
    spin: Range = .{ .min = 0, .max = 0 },
    relativeRotation: bool = false,
    visual: Visual = .white,
    /// 缺省时使用图片原尺寸，白块默认 8×8。
    size: ?Vector2 = null,
    /// 借用的等距关键值，至少一个。发射器使用期间保持切片有效。
    scales: []const f32 = &.{1},
    colors: []const Color = &.{.white},
    /// 用纹理 Alpha 遮罩加色，颜色梯度的 Alpha 控制发光强度。
    additive: bool = false,
};

pub const Particle = struct {
    position: Vector2,
    velocity: Vector2,
    origin: Vector2,
    age: f32 = 0,
    life: f32,
    rotation: f32,
    spin: f32,
};

pub const Emitter = struct {
    buffer: []Particle,
    count: usize = 0,
    options: Options,
    prng: std.Random.DefaultPrng,
    position: ?Vector2 = null,
    carry: f64 = 0,

    /// 借用固定缓冲，缓冲与配置中的切片需在使用期间保持有效。
    pub fn init(buffer: []Particle, seed: u64, options: Options) Emitter {
        std.debug.assert(options.life.valid() and options.life.min > 0);
        std.debug.assert(options.speed.valid() and options.speed.min >= 0);
        std.debug.assert(options.rotation.valid() and options.spin.valid());
        std.debug.assert(options.scales.len > 0 and options.colors.len > 0);
        std.debug.assert(std.math.isFinite(options.damping) and options.damping >= 0);
        switch (options.area) {
            .point => {},
            .rect => |rect| std.debug.assert(rect.size.x >= 0 and rect.size.y >= 0),
            .circle => |circle| std.debug.assert(circle.radius >= 0),
            .ring => |ring| {
                std.debug.assert(ring.innerRadius >= 0);
                std.debug.assert(ring.innerRadius <= ring.circle.radius);
            },
        }
        if (options.visual == .frames) {
            const frames = options.visual.frames;
            std.debug.assert(frames.len > 0);
            for (frames) |frame| {
                std.debug.assert(frame.view.id == frames[0].view.id);
                std.debug.assert(frame.filter == frames[0].filter);
            }
        }
        return .{ .buffer = buffer, .options = options, .prng = .init(seed) };
    }

    /// 清除所有存活粒子，保留发射位置和进度。
    pub fn clear(self: *Emitter) void {
        self.count = 0;
    }

    /// 设置下一帧的起点，用于传送后跳过旧位置到新位置之间的拖尾。
    pub fn moveTo(self: *Emitter, position: Vector2) void {
        self.position = position;
    }

    /// 推进存活粒子，并沿上一位置到当前的位置连续发射。
    pub fn update(self: *Emitter, position: Vector2, delta: f32) void {
        const rate = self.options.rate;
        std.debug.assert(std.math.isFinite(rate) and rate >= 0);
        std.debug.assert(std.math.isFinite(delta) and delta >= 0);
        const start = self.position orelse position;
        self.position = position;
        if (delta == 0) return;

        var i: usize = 0;
        while (i < self.count) {
            const particle = &self.buffer[i];
            if (particle.age + delta >= particle.life) {
                self.count -= 1;
                particle.* = self.buffer[self.count];
            } else {
                self.advance(particle, delta);
                i += 1;
            }
        }

        if (rate == 0) {
            self.carry = 0;
            return;
        }
        const total = self.carry + @as(f64, delta) * rate;
        const emitted = @floor(total);
        self.carry = total - emitted;

        // 缓冲不足时保留本帧较晚的发射点，避免拖尾停在旧位置。
        const available: f64 = @floatFromInt(self.buffer.len - self.count);
        var remaining: usize = @intFromFloat(@min(emitted, available));
        while (remaining > 0) {
            remaining -= 1;
            const intervals = self.carry + @as(f64, @floatFromInt(remaining));
            const age: f32 = @floatCast(@min(intervals / rate, delta));
            const point = start.mix(position, 1 - age / delta);
            self.spawn(point, age);
        }
    }

    /// 立即发射，缓冲满时丢弃超出的部分。返回实际发射数。
    pub fn burst(self: *Emitter, position: Vector2, count: usize) usize {
        const emitted = @min(count, self.buffer.len - self.count);
        for (0..emitted) |_| self.spawn(position, 0);
        return emitted;
    }

    pub fn draw(self: *const Emitter) void {
        if (self.count == 0) return;
        const options = &self.options;
        var group = batch.imageGroup();
        for (self.buffer[0..self.count]) |particle| {
            const t = particle.age / particle.life;
            const image = switch (options.visual) {
                .white => batch.whiteImage,
                .image => |image| image,
                .frames => |frames| frames[frameIndex(t, frames.len)],
            };
            std.debug.assert(image.isValid());
            const size: Vector2 = if (options.visual == .white) .all(8) else image.size;
            const scale = core.sample(f32, options.scales, t);
            const color = core.sample(Color, options.colors, t);
            var rotation = particle.rotation;
            if (options.relativeRotation and !particle.velocity.equal(.zero)) {
                rotation += particle.velocity.atan2();
            }
            group.draw(image, particle.position, .{
                .size = options.size orelse size,
                .scale = .all(scale),
                .anchor = .center,
                .color = if (options.additive) .all(0) else color,
                .addColor = if (options.additive) color else .all(0),
                .radian = rotation,
                .snap = false,
            });
        }
    }

    fn spawn(self: *Emitter, position: Vector2, age: f32) void {
        const options = &self.options;
        const random = self.prng.random();
        const life = options.life.pick(random);
        if (age >= life) return;
        const center, const offset = switch (options.area) {
            .point => .{ Vector2.zero, Vector2.zero },
            .rect => |rect| .{
                rect.center(),
                rect.size.mul(.xy(random.float(f32) - 0.5, random.float(f32) - 0.5)),
            },
            .circle => |disk| .{ disk.center, diskOffset(random, 0, disk.radius) },
            .ring => |ring| .{
                ring.circle.center,
                diskOffset(random, ring.innerRadius, ring.circle.radius),
            },
        };
        const origin = position.add(center);
        var angle = options.direction + (random.float(f32) - 0.5) * options.spread;
        if (options.outward and !offset.equal(.zero)) angle += offset.atan2();
        const particle = &self.buffer[self.count];
        particle.* = .{
            .position = origin.add(offset),
            .velocity = unit(angle).scale(options.speed.pick(random)),
            .origin = origin,
            .life = life,
            .rotation = options.rotation.pick(random),
            .spin = options.spin.pick(random),
        };
        if (age > 0) self.advance(particle, age);
        self.count += 1;
    }

    fn advance(self: *const Emitter, particle: *Particle, delta: f32) void {
        const options = &self.options;
        var acceleration = options.acceleration;
        if (options.radial != 0 or options.tangent != 0) {
            const offset = particle.position.sub(particle.origin);
            if (offset.length2() > 0) {
                const normal = offset.normalize();
                const tangent = Vector2.xy(-normal.y, normal.x);
                acceleration = acceleration.add(normal.scale(options.radial));
                acceleration = acceleration.add(tangent.scale(options.tangent));
            }
        }
        const damping = options.damping;
        const drag = damping * delta;
        const forceTime = if (drag == 0) delta else -std.math.expm1(-drag) / damping;
        const damped = particle.velocity.scale(@exp(-drag));
        const velocity = damped.add(acceleration.scale(forceTime));
        const travel = particle.velocity.add(velocity).scale(delta * 0.5);
        particle.position = particle.position.add(travel);
        particle.velocity = velocity;
        particle.rotation += particle.spin * delta;
        particle.age += delta;
    }
};

fn unit(angle: f32) Vector2 {
    return .xy(@cos(angle), @sin(angle));
}

fn diskOffset(random: std.Random, inner: f32, outer: f32) Vector2 {
    const area = random.float(f32);
    const radius = @sqrt(std.math.lerp(inner * inner, outer * outer, area));
    return unit(random.float(f32) * (2 * std.math.pi)).scale(radius);
}

fn frameIndex(t: f32, count: usize) usize {
    const span: f64 = @floatFromInt(count);
    return @min(@as(usize, @intFromFloat(t * span)), count - 1);
}
