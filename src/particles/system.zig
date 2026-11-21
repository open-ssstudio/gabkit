//! The particle runtime: preallocated emitter and particle pools, a fixed-step CPU simulation, and draw instances.
//!
//! Zero allocation once `init` returned: `play`, `stop`, `step` and `emit` never touch the allocator (it is kept for
//! `deinit` only; the tests prove it with a counting allocator). When a pool is full a new emitter or particle is
//! dropped and counted in `stats`.
//!
//! One step: (1) every emitter that existed before the step advances its clock and spawns particles, (2) every
//! particle is integrated by the full `dt`, so a particle spawned in a step has already moved once, (3) dead
//! particles leave (spawning their `on_death` effects), (4) finished emitters are released. Sub-emitter effects are
//! played during (1) or (3) and start at the next step.
//!
//! Determinism: every random draw comes from GabKit's `Rng` (one per emitter, seeded from the play seed), so the
//! same seed, play sequence and `dt` sequence give identical instances.

const std = @import("std");
const anim = @import("gk_anim");
const collections = @import("gk_collections");
const Rng = @import("gk_rng").Rng;
const fx = @import("effect.zig");
const value = @import("value.zig");

const Effect = fx.Effect;
const Allocator = std.mem.Allocator;
const deg_to_rad: f32 = std.math.pi / 180.0;

pub const Handle = collections.Handle;

pub const Instance = struct {
    /// Centre of the particle, in the effect's space (screen pixels, y down).
    x: f32,
    y: f32,
    /// Pixels: the longer edge of the sprite, or the side of the solid square.
    size: f32,
    /// Radians, positive clockwise on screen.
    rotation: f32,
    /// Straight RGBA with the start colour, tint and over-lifetime multipliers applied.
    color: value.Color,
    /// Region id of the sprite set, or `no_region` for a solid square.
    region: u16,
    blend: fx.Blend,
    layer: i8,

    pub const no_region: u16 = 0xffff;
};

pub const Options = struct {
    max_particles: u32,
    max_emitters: u32,
    /// Seeds the stream that picks a seed for each `play` without an explicit one.
    seed: u64 = 0,
    /// Needed to resolve `texture.clip` names and clip frames.
    sprites: ?anim.SpriteSet = null,
};

pub const PlayOptions = struct {
    /// Default: drawn from the system's own stream.
    seed: ?u64 = null,
    /// Uniform scale of sizes, speeds, shape dimensions, gravity and over-lifetime velocities.
    scale: f32 = 1,
    /// Multiplies every particle's colour.
    tint: value.Color = .{ 1, 1, 1, 1 },
    /// An opaque tag, inherited by sub-emitters; `ownerAlive` asks whether any emitter still carries it.
    owner: u32 = 0,
};

pub const StopOptions = struct {
    /// Remove the particles at once; otherwise they live out their life.
    clear: bool = false,
};

pub const Stats = struct {
    spawned: u64 = 0,
    died: u64 = 0,
    /// Particles not spawned because a pool or the effect's `max_particles` was full.
    dropped: u64 = 0,
    /// Plays refused because the emitter pool was full.
    emitters_dropped: u64 = 0,
    peak_alive: u32 = 0,
    /// Instances `emit` could not write because the caller's buffer was short.
    truncated: u64 = 0,
};

const Emitter = struct {
    effect: *const Effect,
    rng: Rng,
    x: f32,
    y: f32,
    scale: f32,
    tint: value.Color,
    /// Seconds since `play`.
    time: f64 = 0,
    /// Fractional particles carried between steps of rate emission.
    acc: f64 = 0,
    emitting: bool = true,
    live: u32 = 0,
    seq: u32,
    born_step: u32,
    owner: u32,
    depth: u8,
    clip: ?u16,
};

const Particle = struct {
    emitter: u32,
    seq: u32,
    x: f32,
    y: f32,
    vx: f32,
    vy: f32,
    /// The spawn centre radial velocity moves away from.
    ox: f32,
    oy: f32,
    age: f32,
    life: f32,
    size: f32,
    /// Degrees.
    rot: f32,
    color: value.Color,
    rnd: u32,
    start_frame: u16,
};

const salt = struct {
    const vel_x = 1;
    const vel_y = 2;
    const radial = 3;
    const size = 4;
    const alpha = 5;
    const spin = 6;
    const color = 7;
};

pub const System = struct {
    gpa: Allocator,
    emitters: collections.HandlePool(Emitter) = .empty,
    particles: std.MultiArrayList(Particle) = .empty,
    /// Scratch for `emit`'s sort.
    order: []u32 = &.{},
    rng: Rng,
    sprites: ?anim.SpriteSet,
    max_emitters: u32,
    step_id: u32 = 0,
    next_emitter_seq: u32 = 0,
    next_particle_seq: u32 = 0,
    stats: Stats = .{},

    pub fn init(gpa: Allocator, o: Options) Allocator.Error!System {
        var s: System = .{ .gpa = gpa, .rng = Rng.init(o.seed), .sprites = o.sprites, .max_emitters = o.max_emitters };
        errdefer s.deinit();
        try s.emitters.ensureCapacity(gpa, o.max_emitters);
        try s.particles.setCapacity(gpa, o.max_particles);
        s.order = try gpa.alloc(u32, o.max_particles);
        return s;
    }

    pub fn deinit(s: *System) void {
        s.emitters.deinit(s.gpa);
        s.particles.deinit(s.gpa);
        s.gpa.free(s.order);
        s.* = undefined;
    }

    /// Starts `effect` at `at`. The effect must outlive its emitters (and its sub-emitters' emitters). Returns
    /// `Handle.none` when the emitter pool is full.
    pub fn play(s: *System, effect: *const Effect, at: [2]f32, o: PlayOptions) Handle {
        return s.playAt(effect, at, o, 0);
    }

    fn playAt(s: *System, effect: *const Effect, at: [2]f32, o: PlayOptions, depth: u8) Handle {
        if (s.emitters.count() >= s.max_emitters) {
            s.stats.emitters_dropped += 1;
            return Handle.none;
        }
        const seed = o.seed orelse s.rng.next();
        const handle = s.emitters.acquire(s.gpa, .{
            .effect = effect,
            .rng = Rng.init(seed),
            .x = at[0],
            .y = at[1],
            .scale = o.scale,
            .tint = o.tint,
            .seq = s.next_emitter_seq,
            .born_step = s.step_id,
            .owner = o.owner,
            .depth = depth,
            .clip = s.resolveClip(effect),
        }) catch {
            s.stats.emitters_dropped += 1;
            return Handle.none;
        };
        s.next_emitter_seq +%= 1;
        return handle;
    }

    fn resolveClip(s: *const System, effect: *const Effect) ?u16 {
        const name = effect.texture.clip orelse return null;
        const set = s.sprites orelse return null;
        for (set.clip_names, 0..) |n, i| {
            if (std.mem.eql(u8, set.nameText(n), name)) return @intCast(i);
        }
        return null;
    }

    /// Stops emitting. The effect's particles finish, or vanish with `.clear`. A stale handle is ignored.
    pub fn stop(s: *System, h: Handle, o: StopOptions) void {
        const em = s.emitters.getPtr(h) catch return;
        em.emitting = false;
        if (!o.clear) return;
        var i = s.particles.len;
        while (i > 0) {
            i -= 1;
            if (s.particles.items(.emitter)[i] == h.index) s.particles.swapRemove(i);
        }
        s.emitters.release(h) catch unreachable;
    }

    /// Moves the emitter: new particles spawn there; in local space the live ones move with it.
    pub fn setPosition(s: *System, h: Handle, at: [2]f32) void {
        const em = s.emitters.getPtr(h) catch return;
        em.x = at[0];
        em.y = at[1];
    }

    pub fn alive(s: *const System, h: Handle) bool {
        return s.emitters.isValid(h);
    }

    /// Whether any live emitter carries `owner` (see `PlayOptions.owner`).
    pub fn ownerAlive(s: *const System, owner: u32) bool {
        for (s.emitters.slots.items) |slot| {
            if (slot.alive and slot.value.owner == owner) return true;
        }
        return false;
    }

    /// Live particles.
    pub fn count(s: *const System) usize {
        return s.particles.len;
    }

    pub fn emitterCount(s: *const System) u32 {
        return s.emitters.count();
    }

    /// Removes every emitter and particle.
    pub fn clear(s: *System) void {
        s.particles.len = 0;
        s.emitters.clear();
    }

    pub fn step(s: *System, dt: f32) void {
        if (!(dt > 0)) return;
        s.step_id +%= 1;
        var i: u32 = 0;
        // Emitters played during this loop (sub-emitters) carry `born_step == step_id` and wait for the next step.
        while (i < s.emitters.slotCount()) : (i += 1) {
            const slot = &s.emitters.slots.items[i];
            if (slot.alive and slot.value.born_step != s.step_id) s.advance(i, dt);
        }
        s.simulate(dt);
        s.reap();
        s.stats.peak_alive = @max(s.stats.peak_alive, @as(u32, @intCast(s.particles.len)));
    }

    // Emission -------------------------------------------------------------------------------------------------

    // `s.emitters.slots` never reallocates here: `init` reserved room for `max_emitters` and `playAt` refuses more.
    fn emitterAt(s: *System, i: u32) *Emitter {
        return &s.emitters.slots.items[i].value;
    }

    fn advance(s: *System, ei: u32, dt: f32) void {
        const em = s.emitterAt(ei);
        const f = em.effect;
        const a0 = em.time - f.start_delay;
        em.time += dt;
        if (!em.emitting) return;
        const a1 = em.time - f.start_delay;
        if (a1 <= 0) return;
        const d: f64 = f.duration;
        var lo = @max(a0, 0);
        if (!f.looping) {
            const hi = @min(a1, d);
            if (lo < hi) s.emitWindow(ei, lo, hi, d);
            if (a1 >= d) em.emitting = false;
            return;
        }
        // A step may span several cycles when dt exceeds the duration; walk at most the last 256.
        lo = @max(lo, a1 - 256 * d);
        var cycle = @floor(lo / d);
        while (true) {
            const base = cycle * d;
            const w0 = @max(lo, base) - base;
            const w1 = @min(a1, base + d) - base;
            if (w1 > w0) s.emitWindow(ei, w0, w1, d);
            if (a1 <= base + d) break;
            cycle += 1;
        }
    }

    /// Emits for the stretch [w0, w1) of one cycle of length `d`.
    fn emitWindow(s: *System, ei: u32, w0: f64, w1: f64, d: f64) void {
        const em = s.emitterAt(ei);
        const f = em.effect;
        const tn: f32 = @floatCast((w0 + w1) * 0.5 / d);
        if (f.emission.rate > 0) {
            em.acc += @as(f64, f.emission.rate) * (w1 - w0);
            const n: u32 = @intFromFloat(@min(@floor(em.acc + 1e-9), 65536));
            em.acc -= @floatFromInt(n);
            for (0..n) |_| s.spawn(ei, tn);
        }
        for (f.emission.bursts) |b| {
            const t0: f64 = b.time;
            var first: f64 = 0;
            var last: f64 = 0;
            if (b.cycles == 1) {
                if (!(t0 >= w0 and t0 < w1)) continue;
            } else {
                // Fires j = 0, 1, ... at t0 + j * interval; take those with w0 <= t < w1.
                const interval: f64 = b.interval;
                first = @max(@ceil((w0 - t0) / interval), 0);
                last = @ceil((w1 - t0) / interval) - 1;
                if (b.cycles != 0) last = @min(last, @as(f64, @floatFromInt(b.cycles)) - 1);
                last = @min(last, first + 1023);
                if (last < first) continue;
            }
            var j = first;
            while (j <= last) : (j += 1) {
                var n = b.count;
                if (b.count_max > b.count) n += em.rng.below(b.count_max - b.count + 1);
                for (0..n) |_| s.spawn(ei, tn);
            }
        }
    }

    fn spawn(s: *System, ei: u32, tn: f32) void {
        const em = s.emitterAt(ei);
        const f = em.effect;
        if (em.live >= f.max_particles or s.particles.len >= s.particles.capacity) {
            s.stats.dropped += 1;
            return;
        }
        const r = &em.rng;
        const sc = em.scale;
        const life = @max(f.lifetime.sample(tn, r.float01()), 0.001);
        const speed = f.speed.sample(tn, r.float01()) * sc;
        const size = @max(f.size.sample(tn, r.float01()), 0) * sc;
        const rot = f.rotation.sample(tn, r.float01());
        const cu = r.float01();
        var color = f.color.sample(cu, cu);
        for (&color, em.tint) |*c, t| c.* *= t;

        const sh = f.shape;
        const ua = r.float01();
        const ub = r.float01();
        const jitter = (r.float01() - 0.5) * sh.spread;
        var px: f32 = 0;
        var py: f32 = 0;
        var dir = sh.angle + jitter;
        switch (sh.kind) {
            .point => {},
            .circle => {
                const a = sh.angle + (ua - 0.5) * sh.arc;
                const rad = if (sh.edge) sh.radius else sh.radius * @sqrt(ub);
                px = rad * @cos(a * deg_to_rad);
                py = rad * @sin(a * deg_to_rad);
                dir = a + jitter;
            },
            .rectangle => {
                px = (ua - 0.5) * sh.size[0];
                py = (ub - 0.5) * sh.size[1];
            },
            .line => px = (ua - 0.5) * sh.length,
        }
        if (sh.random_direction) dir = r.float01() * 360;
        const dx = @cos(dir * deg_to_rad);
        const dy = @sin(dir * deg_to_rad);

        const world = f.space == .world;
        const x = (if (world) em.x else 0) + px * sc;
        const y = (if (world) em.y else 0) + py * sc;
        const start_frame: u16 = if (f.texture.random_start) @truncate(r.next() >> 48) else 0;
        s.particles.appendAssumeCapacity(.{
            .emitter = ei,
            .seq = s.next_particle_seq,
            .x = x,
            .y = y,
            .vx = dx * speed,
            .vy = dy * speed,
            .ox = if (world) em.x else 0,
            .oy = if (world) em.y else 0,
            .age = 0,
            .life = life,
            .size = size,
            .rot = rot,
            .color = color,
            .rnd = @truncate(r.next() >> 32),
            .start_frame = start_frame,
        });
        s.next_particle_seq +%= 1;
        em.live += 1;
        s.stats.spawned += 1;
        for (f.sub_emitters.on_birth) |*sub| s.spawnChild(ei, sub, (if (world) 0 else em.x) + x, (if (world) 0 else em.y) + y, color);
    }

    fn spawnChild(s: *System, parent: u32, sub: *const fx.SubEmitter, x: f32, y: f32, color: value.Color) void {
        const em = s.emitterAt(parent);
        if (em.depth >= fx.max_sub_depth) return;
        _ = s.playAt(&sub.effect, .{ x, y }, .{
            .seed = em.rng.next(),
            .scale = em.scale,
            .tint = if (sub.inherit_color) color else em.tint,
            .owner = em.owner,
        }, em.depth + 1);
    }

    // Simulation -----------------------------------------------------------------------------------------------

    fn simulate(s: *System, dt: f32) void {
        const sl = s.particles.slice();
        const emitter = sl.items(.emitter);
        const xs = sl.items(.x);
        const ys = sl.items(.y);
        const vxs = sl.items(.vx);
        const vys = sl.items(.vy);
        const ages = sl.items(.age);
        const rots = sl.items(.rot);
        for (0..sl.len) |i| {
            const em = s.emitterAt(emitter[i]);
            const f = em.effect;
            const sc = em.scale;
            const life = sl.items(.life)[i];
            const rnd = sl.items(.rnd)[i];
            ages[i] += dt;
            const t = @min(ages[i] / life, 1);

            vxs[i] += f.gravity[0] * sc * dt;
            vys[i] += f.gravity[1] * sc * dt;
            if (f.drag > 0) {
                const k = @exp(-f.drag * dt);
                vxs[i] *= k;
                vys[i] *= k;
            }
            var mx = vxs[i];
            var my = vys[i];
            const ol = f.over_lifetime;
            if (ol.velocity_x) |v| mx += v.sample(t, value.hash01(rnd, salt.vel_x)) * sc;
            if (ol.velocity_y) |v| my += v.sample(t, value.hash01(rnd, salt.vel_y)) * sc;
            if (ol.radial) |v| {
                const speed = v.sample(t, value.hash01(rnd, salt.radial)) * sc;
                var rx = xs[i] - sl.items(.ox)[i];
                var ry = ys[i] - sl.items(.oy)[i];
                var len = @sqrt(rx * rx + ry * ry);
                if (len < 1e-4) {
                    // Still on the centre: leave the way the particle was launched.
                    rx = vxs[i];
                    ry = vys[i];
                    len = @sqrt(rx * rx + ry * ry);
                }
                if (len > 1e-4) {
                    mx += rx / len * speed;
                    my += ry / len * speed;
                }
            }
            xs[i] += mx * dt;
            ys[i] += my * dt;
            if (ol.angular_velocity) |v| rots[i] += v.sample(t, value.hash01(rnd, salt.spin)) * dt;
        }

        // Newest index first: a swap-removed slot takes the last particle, which has already been checked.
        var i = s.particles.len;
        while (i > 0) {
            i -= 1;
            const age = s.particles.items(.age)[i];
            const life = s.particles.items(.life)[i];
            if (age < life) continue;
            const ei = s.particles.items(.emitter)[i];
            const em = s.emitterAt(ei);
            const f = em.effect;
            if (f.sub_emitters.on_death.len != 0) {
                const p = s.particles.get(i);
                const world = f.space == .world;
                const color = particleColor(f, p.color, 1, p.rnd);
                for (f.sub_emitters.on_death) |*sub| {
                    s.spawnChild(ei, sub, (if (world) 0 else em.x) + p.x, (if (world) 0 else em.y) + p.y, color);
                }
            }
            em.live -= 1;
            s.stats.died += 1;
            s.particles.swapRemove(i);
        }
    }

    fn reap(s: *System) void {
        for (s.emitters.slots.items, 0..) |slot, i| {
            if (slot.alive and slot.value.born_step != s.step_id and !slot.value.emitting and slot.value.live == 0) {
                s.emitters.release(.{ .index = @intCast(i), .generation = slot.generation }) catch unreachable;
            }
        }
    }

    // Drawing --------------------------------------------------------------------------------------------------

    /// Writes one instance per live particle, sorted by renderer layer, then emitter (oldest play first), then the
    /// effect's `sort`. Returns the number written; instances that do not fit are counted in `stats.truncated`.
    pub fn emit(s: *System, out: []Instance) usize {
        const n = s.particles.len;
        if (n == 0 or out.len == 0) return 0;
        const order = s.order[0..n];
        for (order, 0..) |*o, i| o.* = @intCast(i);
        std.sort.pdq(u32, order, SortContext{
            .slots = s.emitters.slots.items,
            .emitter = s.particles.items(.emitter),
            .seq = s.particles.items(.seq),
        }, SortContext.less);
        const m = @min(n, out.len);
        s.stats.truncated += n - m;
        for (order[0..m], out[0..m]) |pi, *o| o.* = s.instance(pi);
        return m;
    }

    const SortContext = struct {
        slots: @FieldType(collections.HandlePool(Emitter), "slots").Slice,
        emitter: []const u32,
        seq: []const u32,

        fn before(a: u32, b: u32) bool {
            return @as(i32, @bitCast(a -% b)) < 0;
        }

        fn less(c: SortContext, a: u32, b: u32) bool {
            const ea = &c.slots[c.emitter[a]].value;
            const eb = &c.slots[c.emitter[b]].value;
            const la = ea.effect.renderer.layer;
            const lb = eb.effect.renderer.layer;
            if (la != lb) return la < lb;
            if (ea.seq != eb.seq) return before(ea.seq, eb.seq);
            return switch (ea.effect.renderer.sort) {
                .none => false,
                .oldest_first => before(c.seq[a], c.seq[b]),
                .youngest_first => before(c.seq[b], c.seq[a]),
            };
        }
    };

    fn instance(s: *const System, i: usize) Instance {
        const p = s.particles.get(i);
        const em = &s.emitters.slots.items[p.emitter].value;
        const f = em.effect;
        const t = @min(p.age / p.life, 1);
        var size = p.size;
        if (f.over_lifetime.size) |v| size *= v.sample(t, value.hash01(p.rnd, salt.size));
        const local = f.space == .local;
        return .{
            .x = (if (local) em.x else 0) + p.x,
            .y = (if (local) em.y else 0) + p.y,
            .size = size,
            .rotation = p.rot * deg_to_rad,
            .color = particleColor(f, p.color, t, p.rnd),
            .region = s.frameRegion(em, p),
            .blend = f.renderer.blend,
            .layer = f.renderer.layer,
        };
    }

    fn frameRegion(s: *const System, em: *const Emitter, p: Particle) u16 {
        const tx = em.effect.texture;
        const set = s.sprites;
        var clip: anim.Clip = undefined;
        const n: usize = if (tx.clip != null) blk: {
            const cid = em.clip orelse return Instance.no_region;
            clip = set.?.clips[cid];
            break :blk clip.frame_count;
        } else tx.frames.len;
        if (n == 0) return Instance.no_region;
        const t = @min(p.age / p.life, 1);
        const start: usize = p.start_frame;
        const index: usize = switch (tx.play) {
            .still => start % n,
            .over_lifetime => (@min(@as(usize, @intFromFloat(t * @as(f32, @floatFromInt(n)))), n - 1) + start) % n,
            .fps => blk: {
                const k = @as(usize, @intFromFloat(std.math.clamp(p.age * tx.fps, 0, 1e9))) + start;
                break :blk if (tx.loop) k % n else @min(k, n - 1);
            },
        };
        if (tx.clip != null) return set.?.frames[clip.first_frame + index].region;
        return tx.frames[index];
    }
};

fn particleColor(f: *const Effect, start: value.Color, t: f32, rnd: u32) value.Color {
    var c = start;
    if (f.over_lifetime.color) |v| {
        const m = v.sample(t, value.hash01(rnd, salt.color));
        for (&c, m) |*ch, k| ch.* *= k;
    }
    if (f.over_lifetime.alpha) |v| c[3] *= v.sample(t, value.hash01(rnd, salt.alpha));
    return c;
}
