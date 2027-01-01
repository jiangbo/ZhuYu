//! 2D 特效。Emitter 发射粒子，EmitterGroup 按配置播放多层粒子，Trail 绘制拖尾和刀光。
//! 调用方提供缓冲。EmitterGroup.Config 支持 ZON 导入和编译期容量计算。
const std = @import("std");
const zhu = @import("../zhu.zig");

const Color = zhu.Color;
const Image = zhu.Image;
const Frames = zhu.Frames;
const Vector2 = zhu.Vector2;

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
    rect: zhu.Rect,
    circle: zhu.Circle,
    ring: struct { circle: zhu.Circle, innerRadius: f32 },
};

pub const Visual = union(enum) {
    /// 使用 zhu.batch.getWhiteImage()。
    white,
    /// 使用 zhu.batch.getCircleImage()，绘制前需提供圆形贴图。
    circle,
    image: Image,
    /// 引用已注册的图片或帧组中的单帧。
    ref: Image.Ref,
    /// 在生命周期内按顺序播放一次帧组。
    frames: Frames.Ref,
    /// 借用任意图片序列，跨视图时会切批。
    images: []const Image,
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
        /// 覆盖粒子图片的采样方式，null 沿用各图片自身的设置。
        filter: ?zhu.graphics.Filter = null,
        /// 缺省时使用图片原尺寸，白块和圆图默认 8×8。
        size: ?Vector2 = null,
        /// 借用的等距关键值，至少一个。发射器使用期间保持切片有效。
        scales: []const Vector2 = &.{.one},
        colors: []const Color = &.{.white},
        colorScale: f32 = 1,
        additive: bool = false,
    };

    buffer: []Particle,
    count: usize = 0,
    options: Options,
    prng: std.Random.DefaultPrng,
    position: ?Vector2 = null,
    carry: f64 = 0,

    /// 借用缓冲和配置中的切片。初始化时解析图片和帧组引用，资源须已注册。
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
        var resolved = options;
        switch (options.visual) {
            .ref => |ref| resolved.visual = .{ .image = Image.fromRef(ref).? },
            .frames => |ref| {
                const frames = Frames.fromRef(ref);
                std.debug.assert(frames.items.len > 0);
                resolved.visual = .{ .frames = .{ .frames = frames } };
            },
            .images => |images| std.debug.assert(images.len > 0),
            else => {},
        }
        return .{ .buffer = buffer, .options = resolved, .prng = .init(seed) };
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

        self.updateParticles(delta);
        if (rate == 0) {
            self.carry = 0;
            return;
        }
        self.emitContinuous(start, position, delta, delta, 0);
    }

    fn updateParticles(self: *Emitter, delta: f32) void {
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
    }

    // active 是帧内实际发射时长，tail 是停止发射后到帧末的时间。
    fn emitContinuous(
        self: *Emitter,
        start: Vector2,
        position: Vector2,
        delta: f32,
        active: f64,
        tail: f64,
    ) void {
        const rate = self.options.rate;
        const total = self.carry + active * rate;
        const emitted = @floor(total);
        self.carry = total - emitted;

        // 缓冲不足时保留本帧较晚的发射点，避免拖尾停在旧位置。
        const available: f64 = @floatFromInt(self.buffer.len - self.count);
        var remaining: usize = @intFromFloat(@min(emitted, available));
        while (remaining > 0) {
            remaining -= 1;
            const intervals = self.carry + @as(f64, @floatFromInt(remaining));
            const age: f32 = @floatCast(@min(tail + intervals / rate, delta));
            const point = start.mix(position, 1 - age / delta);
            self.spawn(point, age);
        }
    }

    /// 立即发射，缓冲满时丢弃超出的部分。返回实际发射数。
    pub fn burst(self: *Emitter, position: Vector2, count: usize) usize {
        return self.burstAt(position, count, 0);
    }

    fn burstAt(self: *Emitter, position: Vector2, count: usize, age: f32) usize {
        const emitted = @min(count, self.buffer.len - self.count);
        for (0..emitted) |_| self.spawn(position, age);
        return emitted;
    }

    pub fn draw(self: *const Emitter) void {
        if (self.count == 0) return;
        const options = &self.options;
        for (self.buffer[0..self.count]) |particle| {
            const t = particle.age / particle.life;
            var image = switch (options.visual) {
                .white => zhu.batch.getWhiteImage(),
                .circle => zhu.batch.getCircleImage(),
                .image => |image| image,
                .ref => unreachable, // init 时已解析为 image。
                .images => |images| images[frameIndex(t, images.len)],
                .frames => |ref| blk: {
                    const frames = ref.frames;
                    const index = frameIndex(t, frames.items.len);
                    break :blk frames.get(@intCast(index));
                },
            };
            std.debug.assert(image.isValid());
            if (options.filter) |filter| image.filter = filter;
            const size = options.size orelse switch (options.visual) {
                .white, .circle => Vector2.all(8),
                else => image.size,
            };
            const scale = zhu.motion.sample(Vector2, options.scales, t);
            const color = zhu.motion.sample(Color, options.colors, t);
            var rotation = particle.rotation;
            if (options.relativeRotation and !particle.velocity.equal(.zero)) {
                rotation += particle.velocity.atan2();
            }
            zhu.batch.drawImage(image, particle.position, .{
                .size = size,
                .scale = scale,
                .anchor = .center,
                .color = color,
                .colorScale = options.colorScale,
                .additive = options.additive,
                .radian = rotation,
                .snap = .none,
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
            .velocity = Vector2.fromRadians(angle).scale(options.speed.pick(random)),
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
            const normal = offset.normalize();
            const tangent = Vector2.xy(-normal.y, normal.x);
            acceleration = acceleration.add(normal.scale(options.radial));
            acceleration = acceleration.add(tangent.scale(options.tangent));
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

/// 借用配置、发射器数组和粒子缓冲。初始化后处于停止状态。
pub const EmitterGroup = struct {
    /// 时间单位为秒，offset 相对特效位置。爆发和持续发射共用 delay。
    pub const Layer = struct {
        options: Emitter.Options = .{},
        offset: Vector2 = .zero,
        delay: f32 = 0,
        /// 只限制 rate 的持续时间。null 表示持续发射直到 stop。
        duration: ?f32 = null,
        burst: usize = 0,
        /// 爆发总次数，包含首次。多次爆发时 interval 必须为正。
        repeat: usize = 1,
        interval: f32 = 0,

        fn capacity(self: *const Layer) usize {
            const rate = self.options.rate;
            std.debug.assert(std.math.isFinite(rate) and rate >= 0);
            std.debug.assert(std.math.isFinite(self.delay) and self.delay >= 0);
            if (self.duration) |d| std.debug.assert(std.math.isFinite(d) and d >= 0);
            std.debug.assert(self.repeat > 0);
            if (self.repeat > 1) {
                const interval = self.interval;
                std.debug.assert(std.math.isFinite(interval) and interval > 0);
            }

            // 粒子年龄逐帧按 f32 累加。恰好到期时可能仍占槽，按闭区间估计峰值。
            const life: f64 = self.options.life.max;
            const bursts = self.burstsThrough(life) * self.burst;
            if (rate == 0) return bursts;
            const duration: f64 = self.duration orelse std.math.inf(f32);
            const continuous = @min(@ceil(rate * duration), @floor(rate * life) + 1);
            return bursts + @as(usize, @intFromFloat(continuous));
        }

        // 截至层内时间 t 已触发的爆发次数，包含恰好落在帧末的事件。
        fn burstsThrough(self: *const Layer, t: f64) usize {
            if (self.burst == 0 or t < 0) return 0;
            if (self.repeat == 1) return 1;
            const limit: f64 = @floatFromInt(self.repeat);
            return @intFromFloat(@min(limit, 1 + @floor(t / self.interval)));
        }

        fn emit(
            self: *const Layer,
            emitter: *Emitter,
            position: Vector2,
            time: f64,
            delta: f32,
        ) void {
            const start = emitter.position.?;
            emitter.moveTo(position);
            const from = time - self.delay;
            const to = time + delta - self.delay;
            if (to < 0) return;

            // 只处理本帧跨过的爆发，跳过已超过最长寿命的批次。
            const first = self.burstsThrough(@max(from, to - self.options.life.max));
            for (first..self.burstsThrough(to)) |i| {
                const at = @as(f64, @floatFromInt(i)) * self.interval;
                const age: f32 = @floatCast(@max(0, to - at));
                const point = start.mix(position, 1 - age / delta);
                _ = emitter.burstAt(point, self.burst, age);
            }

            if (self.options.rate == 0) return;
            const end = @min(to, self.duration orelse std.math.inf(f32));
            const active = end - @max(0, from);
            if (active > 0) {
                emitter.emitContinuous(start, position, delta, active, to - end);
            }
        }
    };

    pub const Config = struct {
        layers: []const Layer,

        /// 各层独立占用一段粒子缓冲，可在编译期计算。
        pub fn capacity(self: Config) usize {
            var count: usize = 0;
            for (self.layers) |*layer| count += layer.capacity();
            return count;
        }
    };

    layers: []const Layer,
    emitters: []Emitter,
    time: ?f64 = null,

    pub fn init(
        buffer: []Particle,
        emitters: []Emitter,
        seed: u64,
        config: Config,
    ) EmitterGroup {
        const used = emitters[0..config.layers.len];
        var remaining = buffer;
        for (config.layers, used, 0..) |*layer, *emitter, i| {
            const count = layer.capacity();
            emitter.* = .init(remaining[0..count], seed +% i, layer.options);
            remaining = remaining[count..];
        }
        return .{ .layers = config.layers, .emitters = used };
    }

    /// 重新播放并延续随机序列。零延迟爆发立即可见。
    pub fn play(self: *EmitterGroup, position: Vector2) void {
        self.time = 0;
        for (self.layers, self.emitters) |*layer, *emitter| {
            const origin = position.add(layer.offset);
            emitter.clear();
            emitter.carry = 0;
            emitter.moveTo(origin);
            if (layer.delay == 0) _ = emitter.burst(origin, layer.burst);
        }
    }

    /// 取消所有后续发射，保留存活粒子。
    pub fn stop(self: *EmitterGroup) void {
        self.time = null;
    }

    /// 立即停止并清空所有层。
    pub fn clear(self: *EmitterGroup) void {
        self.stop();
        for (self.emitters) |*emitter| emitter.clear();
    }

    pub fn update(self: *EmitterGroup, position: Vector2, delta: f32) void {
        std.debug.assert(std.math.isFinite(delta) and delta >= 0);
        for (self.layers, self.emitters) |*layer, *emitter| {
            if (delta > 0) emitter.updateParticles(delta);
            if (self.time) |time| {
                layer.emit(emitter, position.add(layer.offset), time, delta);
            }
        }
        if (self.time) |*time| time.* += delta;
    }

    pub fn draw(self: *const EmitterGroup) void {
        for (self.emitters) |*emitter| emitter.draw();
    }

    /// 没有待发射的粒子，且所有已发射的粒子都已消失。
    pub fn isDone(self: *const EmitterGroup) bool {
        for (self.layers, self.emitters) |*layer, *emitter| {
            if (emitter.count != 0) return false;
            const time = self.time orelse continue;
            const t = time - layer.delay;
            if (layer.burst > 0 and layer.burstsThrough(t) < layer.repeat) return false;
            if (layer.options.rate > 0) {
                const duration = layer.duration orelse return false;
                if (duration > 0 and t < duration) return false;
            }
        }
        return true;
    }
};

fn diskOffset(random: std.Random, inner: f32, outer: f32) Vector2 {
    const area = random.float(f32);
    const radius = @sqrt(std.math.lerp(inner * inner, outer * outer, area));
    const angle = random.float(f32) * (2 * std.math.pi);
    return Vector2.fromRadians(angle).scale(radius);
}

fn frameIndex(t: f32, count: usize) usize {
    const span: f64 = @floatFromInt(count);
    return @min(@as(usize, @intFromFloat(t * span)), count - 1);
}

/// 按时间连接相邻截面。每帧先 update，再用 push 或 pushCenter 采样。
/// 停止采样后继续 update 让尾迹消退，瞬移或开始新轨迹前调用 clear。
pub const Trail = struct {
    pub const Point = struct {
        left: Vector2,
        right: Vector2,
        age: f32 = 0,
    };

    pub const Options = struct {
        life: f32 = 0.2,
        /// 横向从左端到右端，纵向从最旧到最新截面拉伸一次，忽略透明裁边。
        image: ?Image = null,
        /// 按年龄从新到旧等距插值，借用期间须保持有效。
        colors: []const Color = &.{ .white, .rgba(255, 255, 255, 0) },
        colorScale: f32 = 1,
        additive: bool = false,
    };

    buffer: []Point,
    options: Options,
    first: usize = 0,
    count: usize = 0,

    /// 借用调用方缓冲，满时覆盖最旧的截面。
    pub fn init(buffer: []Point, options: Options) Trail {
        std.debug.assert(buffer.len >= 2);
        std.debug.assert(std.math.isFinite(options.life) and options.life > 0);
        std.debug.assert(options.colors.len > 0);
        return .{ .buffer = buffer, .options = options };
    }

    pub fn clear(self: *Trail) void {
        self.first = 0;
        self.count = 0;
    }

    pub fn update(self: *Trail, delta: f32) void {
        std.debug.assert(std.math.isFinite(delta) and delta >= 0);
        var index = self.first;
        for (0..self.count) |_| {
            const point = &self.buffer[index];
            point.age += delta;
            index = (index + 1) % self.buffer.len;
            if (point.age >= self.options.life) {
                self.first = index;
                self.count -= 1;
            }
        }
    }

    /// 保持两端顺序一致，例如始终从刀根到刀尖。
    pub fn push(self: *Trail, left: Vector2, right: Vector2) void {
        const index = (self.first + self.count) % self.buffer.len;
        self.buffer[index] = .{ .left = left, .right = right };
        if (self.count == self.buffer.len) {
            self.first = (self.first + 1) % self.buffer.len;
        } else {
            self.count += 1;
        }
    }

    /// direction 是运动方向，无需归一化。静止时跳过采样。
    pub fn pushCenter(
        self: *Trail,
        center: Vector2,
        direction: Vector2,
        width: f32,
    ) void {
        std.debug.assert(std.math.isFinite(width) and width >= 0);
        if (direction.equal(.zero)) return;
        const normal = Vector2.xy(-direction.y, direction.x).normalize();
        const edge = normal.scale(width * 0.5);
        self.push(center.sub(edge), center.add(edge));
    }

    pub fn draw(self: *const Trail) void {
        if (self.count < 2) return;
        const options = self.options;
        var image = options.image orelse zhu.batch.getWhiteImage();
        image.size = image.pixelSize();
        image.trim = .{};
        var prev = self.buffer[self.first];
        var color = zhu.motion.sample(Color, options.colors, prev.age / options.life);
        var y: f32 = 0;
        const segments: f32 = @floatFromInt(self.count - 1);
        for (1..self.count) |i| {
            const point = self.buffer[(self.first + i) % self.buffer.len];
            const progress = point.age / options.life;
            const next = zhu.motion.sample(Color, options.colors, progress);
            const t = @as(f32, @floatFromInt(i)) / segments;
            const end = image.size.y * t;
            if (convex(prev, point)) {
                const part = image.sub(.init(.xy(0, y), .xy(image.size.x, end - y)));
                zhu.batch.drawQuad(part, .{
                    .topLeft = prev.left,
                    .topRight = prev.right,
                    .bottomLeft = point.left,
                    .bottomRight = point.right,
                }, .{
                    .colors = .{
                        .topLeft = color,
                        .topRight = color,
                        .bottomLeft = next,
                        .bottomRight = next,
                    },
                    .colorScale = options.colorScale,
                    .additive = options.additive,
                    .snap = .none,
                });
            }
            prev = point;
            color = next;
            y = end;
        }
    }

    // 急转弯可能使两截面相交，跳过折叠段。允许刀根固定形成的三角形。
    fn convex(a: Point, b: Point) bool {
        const start = a.right.sub(a.left);
        const end = b.right.sub(b.left);
        const left = b.left.sub(a.left);
        const right = b.right.sub(a.right);
        const l0 = start.cross(left);
        const l1 = end.cross(left);
        const r0 = start.cross(right);
        const r1 = end.cross(right);
        const min = @min(l0, l1, r0, r1);
        const max = @max(l0, l1, r0, r1);
        return (min >= 0 and max > 0) or (max <= 0 and min < 0);
    }
};
