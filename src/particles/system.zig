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
const builtin = @import("builtin");
const anim = @import("gk_anim");
const collections = @import("gk_collections");
const Rng = @import("gk_rng").Rng;
const fx = @import("effect.zig");
const value = @import("value.zig");
const hooks = @import("hooks.zig");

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
    /// The height over the width: `size` is the width (the longer edge of a sprite), `size * scale_y` the height. 1 for a square
    /// particle. With `Renderer.stretch` the width is the length along the rotation and the height the thickness.
    scale_y: f32 = 1,
    /// Not `none`: draw this built-in shape (`region` is `no_region`) at `size` by `size * scale_y`.
    builtin: fx.Builtin = .none,
    /// `Texture.stroke`, for a ring.
    stroke: f32 = 0,

    pub const no_region: u16 = 0xffff;
};

pub const Options = struct {
    max_particles: u32,
    max_emitters: u32,
    /// Seeds the stream that picks a seed for each `play` without an explicit one.
    seed: u64 = 0,
    /// Needed to resolve `texture.clip` names and clip frames.
    sprites: ?anim.SpriteSet = null,
    /// The starting `System.time_scale`.
    time_scale: f32 = 1,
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
    /// Custom hook names (`Shape.custom`, `OverLifetime.custom`) that `play` could not find registered: the effect plays without that
    /// hook (a custom shape spawns like a point, a missing modifier does nothing). Counted once per name per emitter, sub-emitters included.
    unknown_hooks: u64 = 0,
};

/// One playing effect: its own random stream, position, clock and live particle count.
pub const Emitter = struct {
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
    /// The registry slots (1-based, 0 = none) of the effect's custom shape and modifier, resolved by `play`.
    shape_hook: u8 = 0,
    modifier_hook: u8 = 0,
};

/// One live particle. `System` keeps these in lists, one list per field.
pub const Particle = struct {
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
    /// The start height over the start width (`Effect.size_y`); 1 when the effect has none.
    aspect: f32,
    /// The velocity the particle moved with in its last step, for `Renderer.stretch`.
    evx: f32,
    /// The same for the y axis.
    evy: f32,
};

const salt = struct {
    const vel_x = 1;
    const vel_y = 2;
    const radial = 3;
    const size = 4;
    const alpha = 5;
    const spin = 6;
    const color = 7;
    const size_x = 8;
    const size_y = 9;
};

pub const System = struct {
    gpa: Allocator,
    emitters: collections.HandlePool(Emitter) = .empty,
    particles: std.MultiArrayList(Particle) = .empty,
    /// Scratch for `emit`: one packed key per particle, and three tables of `max_emitters` entries (live emitters
    /// in draw order, each slot's rank in it, and the next write position of each rank's group).
    keys: []u64 = &.{},
    keys_aux: []u64 = &.{},
    scratch: []u32 = &.{},
    rng: Rng,
    sprites: ?anim.SpriteSet,
    max_emitters: u32,
    /// Multiplies the `dt` of every `step`: 0.5 is slow motion, 0 pauses the system (nothing is emitted, nothing moves). Negative,
    /// NaN and infinite values pause it too. Set it any time; it changes how fast the particles live, not how they look.
    time_scale: f32 = 1,
    step_id: u32 = 0,
    next_emitter_seq: u32 = 0,
    next_particle_seq: u32 = 0,
    stats: Stats = .{},
    shapes: hooks.Registry(hooks.ShapeHook, hooks.max_shapes) = .{},
    modifiers: hooks.Registry(hooks.ModifierHook, hooks.max_modifiers) = .{},
    /// Some emitter played with a modifier since the last step that found none alive: a step without hooks skips the pass entirely.
    modifiers_active: bool = false,
    /// True while a hook runs. Hooks must not call into the system: `play`, `stop`, `clear`, `step` and `emit` panic in a debug
    /// build and do nothing in a release build (`play` returns `Handle.none`, `emit` returns 0).
    in_hook: bool = false,

    /// Re-entrancy guard of the public calls that mutate or read the pools.
    fn reentered(s: *const System, comptime what: []const u8) bool {
        if (!s.in_hook) return false;
        const release_path = comptime builtin.mode != .debug;
        const forced = if (comptime builtin.is_test) test_release_reentry else false;
        if (!release_path and !forced)
            @panic("particles: a hook called System." ++ what ++ "; hooks must not call into the System");
        return true;
    }

    /// Tests only: a debug build takes the release path of the re-entrancy guard (the call is ignored), so the debug suite
    /// covers what a release build does.
    pub var test_release_reentry: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

    pub fn init(gpa: Allocator, o: Options) Allocator.Error!System {
        var s: System = .{ .gpa = gpa, .rng = Rng.init(o.seed), .sprites = o.sprites, .max_emitters = o.max_emitters, .time_scale = o.time_scale };
        errdefer s.deinit();
        try s.emitters.ensureCapacity(gpa, o.max_emitters);
        try s.particles.setCapacity(gpa, o.max_particles);
        s.keys = try gpa.alloc(u64, o.max_particles);
        s.keys_aux = try gpa.alloc(u64, o.max_particles);
        s.scratch = try gpa.alloc(u32, 3 * @as(usize, o.max_emitters));
        return s;
    }

    pub fn deinit(s: *System) void {
        s.emitters.deinit(s.gpa);
        s.particles.deinit(s.gpa);
        s.gpa.free(s.keys);
        s.gpa.free(s.keys_aux);
        s.gpa.free(s.scratch);
        s.* = undefined;
    }

    /// Registers a custom spawn shape under `name` (at most `effect.max_hook_name` bytes; the system keeps a copy), for effects with
    /// `shape = .{ .kind = .custom, .custom = name }`. Register before playing such effects: `play` resolves the name once.
    pub fn registerShape(s: *System, name: []const u8, hook: hooks.ShapeHook) hooks.RegisterError!void {
        return s.shapes.add(name, hook);
    }

    /// Registers a custom over-lifetime modifier under `name`, for effects with `over_lifetime = .{ .custom = name }`.
    pub fn registerModifier(s: *System, name: []const u8, hook: hooks.ModifierHook) hooks.RegisterError!void {
        return s.modifiers.add(name, hook);
    }

    /// Starts `effect` at `at`. The effect must outlive its emitters (and its sub-emitters' emitters). Returns
    /// `Handle.none` when the emitter pool is full.
    pub fn play(s: *System, effect: *const Effect, at: [2]f32, o: PlayOptions) Handle {
        if (s.reentered("play")) return Handle.none;
        return s.playAt(effect, at, o, 0);
    }

    fn playAt(s: *System, effect: *const Effect, at: [2]f32, o: PlayOptions, depth: u8) Handle {
        if (s.emitters.count() >= s.max_emitters) {
            s.stats.emitters_dropped += 1;
            return Handle.none;
        }
        const seed = o.seed orelse s.rng.next();
        var shape_hook: u8 = 0;
        if (effect.shape.kind == .custom) {
            shape_hook = s.shapes.find(effect.shape.custom);
            if (shape_hook == 0) s.stats.unknown_hooks += 1;
        }
        var modifier_hook: u8 = 0;
        if (effect.over_lifetime.custom != null) {
            modifier_hook = s.modifiers.find(effect.over_lifetime.custom);
            if (modifier_hook == 0) s.stats.unknown_hooks += 1 else s.modifiers_active = true;
        }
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
            .clip = resolveClip(s.sprites, effect),
            .shape_hook = shape_hook,
            .modifier_hook = modifier_hook,
        }) catch {
            s.stats.emitters_dropped += 1;
            return Handle.none;
        };
        s.next_emitter_seq +%= 1;
        return handle;
    }

    /// Stops emitting. The effect's particles finish, or vanish with `.clear`. A stale handle is ignored.
    pub fn stop(s: *System, h: Handle, o: StopOptions) void {
        if (s.reentered("stop")) return;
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

    /// Playing emitters, sub-emitters included.
    pub fn emitterCount(s: *const System) u32 {
        return s.emitters.count();
    }

    /// Removes every emitter and particle.
    pub fn clear(s: *System) void {
        if (s.reentered("clear")) return;
        s.particles.len = 0;
        s.emitters.clear();
    }

    /// Moves the system on by `frame_dt` seconds, scaled by `time_scale`. A step of zero, a negative or a non-finite time does nothing.
    pub fn step(s: *System, frame_dt: f32) void {
        if (s.reentered("step")) return;
        const dt = frame_dt * s.time_scale;
        if (!(dt > 0 and std.math.isFinite(dt))) return;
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
            const n: u64 = @intFromFloat(@min(@floor(em.acc + 1e-9), 1e9));
            em.acc -= @floatFromInt(n);
            s.spawnMany(ei, n, tn);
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
                var n: u64 = b.count;
                if (b.count_max > b.count) {
                    const span: u64 = @as(u64, b.count_max) - b.count + 1;
                    n += em.rng.below(@intCast(@min(span, std.math.maxInt(u32))));
                }
                if (s.room(em) == 0) {
                    // Nothing can spawn: count this fire and every remaining one at its minimum, and stop.
                    s.stats.dropped += n + @as(u64, @intFromFloat(last - j)) * b.count;
                    break;
                }
                s.spawnMany(ei, n, tn);
            }
        }
    }

    /// How many particles this emitter can still add: its effect's cap and the pool's free room.
    fn room(s: *const System, em: *const Emitter) u32 {
        const effect_room = em.effect.max_particles -| em.live;
        const pool_room: usize = s.particles.capacity - s.particles.len;
        return @intCast(@min(effect_room, pool_room));
    }

    /// Spawns up to `n` particles, bounded by the room; the rest are counted as dropped at once.
    fn spawnMany(s: *System, ei: u32, n: u64, tn: f32) void {
        const k: u32 = @intCast(@min(n, s.room(s.emitterAt(ei))));
        for (0..k) |_| s.spawn(ei, tn);
        s.stats.dropped += n - k;
    }

    fn spawn(s: *System, ei: u32, tn: f32) void {
        const em = s.emitterAt(ei);
        const f = em.effect;
        if (em.live >= f.max_particles or s.particles.len >= s.particles.capacity) {
            s.stats.dropped += 1;
            return;
        }
        var p = initParticle(s, em, ei, tn);
        p.seq = s.next_particle_seq;
        s.particles.appendAssumeCapacity(p);
        s.next_particle_seq +%= 1;
        em.live += 1;
        s.stats.spawned += 1;
        const world = f.space == .world;
        for (f.sub_emitters.on_birth) |*sub| s.spawnChild(ei, sub, (if (world) 0 else em.x) + p.x, (if (world) 0 else em.y) + p.y, p.color);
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
        for (0..sl.len) |i| {
            const em = s.emitterAt(emitter[i]);
            integrate(em.effect, em.scale, dt, .{
                .x = &sl.items(.x)[i],
                .y = &sl.items(.y)[i],
                .vx = &sl.items(.vx)[i],
                .vy = &sl.items(.vy)[i],
                .age = &sl.items(.age)[i],
                .rot = &sl.items(.rot)[i],
                .evx = &sl.items(.evx)[i],
                .evy = &sl.items(.evy)[i],
            }, sl.items(.ox)[i], sl.items(.oy)[i], sl.items(.life)[i], sl.items(.rnd)[i]);
        }

        if (s.modifiers_active) s.runModifiers(dt);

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

    /// Runs each live emitter's custom modifier once over its particles. The particles of an emitter are gathered by a counting pass into
    /// index lists that live in the (idle during a step) `emit` scratch, so the pass allocates nothing; emitters without a modifier cost
    /// only a scan of the emitter slots.
    fn runModifiers(s: *System, dt: f32) void {
        const slots = s.emitters.slots.items;
        const me: usize = s.max_emitters;
        const counts = s.scratch[0..me];
        const starts = s.scratch[me .. 2 * me];
        const fill = s.scratch[2 * me .. 3 * me];
        var any = false;
        for (slots, counts[0..slots.len]) |slot, *c| {
            c.* = 0;
            if (slot.alive and slot.value.modifier_hook != 0) any = true;
        }
        if (!any) {
            s.modifiers_active = false;
            return;
        }
        const emitter = s.particles.items(.emitter);
        for (emitter) |ei| {
            if (slots[ei].value.modifier_hook != 0) counts[ei] += 1;
        }
        var run: u32 = 0;
        for (counts[0..slots.len], starts[0..slots.len], fill[0..slots.len]) |c, *st, *f| {
            st.* = run;
            f.* = run;
            run += c;
        }
        // `keys` holds 2 * capacity words of 32 bits; `emit` rewrites it before it reads it.
        const index = @as([*]u32, @ptrCast(s.keys.ptr))[0 .. 2 * s.keys.len];
        for (emitter, 0..) |ei, i| {
            if (slots[ei].value.modifier_hook == 0) continue;
            index[fill[ei]] = @intCast(i);
            fill[ei] += 1;
        }
        const sl = s.particles.slice();
        for (slots, 0..) |*slot, i| {
            if (!slot.alive or slot.value.modifier_hook == 0 or counts[i] == 0) continue;
            const em = &slot.value;
            const hook = s.modifiers.hooks[em.modifier_hook - 1];
            var batch: hooks.Batch = .{
                .index = index[starts[i]..][0..counts[i]],
                .x = sl.items(.x),
                .y = sl.items(.y),
                .vx = sl.items(.vx),
                .vy = sl.items(.vy),
                .size = sl.items(.size),
                .rot = sl.items(.rot),
                .color = sl.items(.color),
                .age = sl.items(.age),
                .lifetime = sl.items(.life),
                .seed = sl.items(.rnd),
                .dt = dt,
                .scale = em.scale,
                .local = em.effect.space == .local,
                .origin = .{ em.x, em.y },
                .time = @floatCast(em.time),
                .params = em.effect.over_lifetime.custom_params,
                .rng = &em.rng,
            };
            s.in_hook = true;
            hook.vtable.apply(hook.owner, &batch);
            s.in_hook = false;
            sanitize(&batch);
        }
    }

    /// Cleans what a modifier wrote, for this emitter's particles only: non-finite position, velocity, rotation and colour become 0
    /// and the size is at least 0 (NaN counts as 0), like the shape hook's output. A particle whose x or y was not finite also gets size 0,
    /// so it is hidden instead of drawn at the origin.
    fn sanitize(b: *const hooks.Batch) void {
        for (b.index) |i| {
            // A particle whose position went bad is hidden (size 0), not drawn at the origin.
            const bad_position = !std.math.isFinite(b.x[i]) or !std.math.isFinite(b.y[i]);
            if (!std.math.isFinite(b.x[i])) b.x[i] = 0;
            if (!std.math.isFinite(b.y[i])) b.y[i] = 0;
            if (!std.math.isFinite(b.vx[i])) b.vx[i] = 0;
            if (!std.math.isFinite(b.vy[i])) b.vy[i] = 0;
            if (!std.math.isFinite(b.rot[i])) b.rot[i] = 0;
            b.size[i] = if (!bad_position and b.size[i] > 0 and std.math.isFinite(b.size[i])) b.size[i] else 0;
            const c = &b.color[i];
            inline for (0..4) |k| {
                if (!std.math.isFinite(c[k])) c[k] = 0;
            }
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
    ///
    /// Cost: the live emitters are sorted (few), the particles are grouped by emitter with a counting pass, and only
    /// a group whose effect sorts is ordered, as plain integers (age rank in the high half, particle index low).
    pub fn emit(s: *System, out: []Instance) usize {
        if (s.reentered("emit")) return 0;
        const n = s.particles.len;
        if (n == 0) return 0;
        if (out.len == 0) {
            s.stats.truncated += n;
            return 0;
        }
        const slots = s.emitters.slots.items;
        const me: usize = s.max_emitters;
        const eorder = s.scratch[0..me];
        const rank = s.scratch[me .. 2 * me];
        const offs = s.scratch[2 * me .. 3 * me];
        var ne: usize = 0;
        for (slots, 0..) |slot, i| {
            if (!slot.alive) continue;
            eorder[ne] = @intCast(i);
            ne += 1;
        }
        std.sort.pdq(u32, eorder[0..ne], EmitterOrder{ .slots = slots, .next = s.next_emitter_seq }, EmitterOrder.less);
        for (eorder[0..ne], 0..) |ei, r| rank[ei] = @intCast(r);

        const emitter = s.particles.items(.emitter);
        const seq = s.particles.items(.seq);
        @memset(offs[0..ne], 0);
        for (emitter) |ei| offs[rank[ei]] += 1;
        var run: u32 = 0;
        for (offs[0..ne]) |*o| {
            const c = o.*;
            o.* = run;
            run += c;
        }
        for (emitter, seq, 0..) |ei, q, i| {
            const r = rank[ei];
            // Age rank: the newest particle is 0xffffffff, older ones count down (wrap-safe).
            const age_rank = q -% s.next_particle_seq;
            const k32 = if (slots[ei].value.effect.renderer.sort == .youngest_first) ~age_rank else age_rank;
            s.keys[offs[r]] = (@as(u64, k32) << 32) | i;
            offs[r] += 1;
        }
        // Each offs[r] is now the end of group r.
        var start: usize = 0;
        for (eorder[0..ne], offs[0..ne]) |ei, end| {
            if (slots[ei].value.effect.renderer.sort != .none and end - start > 1) {
                sortByAge(s.keys[start..end], s.keys_aux[start..end]);
            }
            start = end;
        }
        const m = @min(n, out.len);
        s.stats.truncated += n - m;
        for (s.keys[0..m], out[0..m]) |key, *o| o.* = s.instance(@as(u32, @truncate(key)));
        return m;
    }

    /// Orders keys by their high 32 bits (the age rank). Large groups use a byte-wise radix sort, skipping the
    /// passes where every key shares a digit (age ranks of live particles differ only in their low bytes).
    fn sortByAge(keys: []u64, aux: []u64) void {
        if (keys.len < 64) return std.sort.insertion(u64, keys, {}, std.sort.asc(u64));
        var from = keys;
        var to = aux;
        inline for (.{ 32, 40, 48, 56 }) |shift| {
            var hist: [256]u32 = @splat(0);
            for (from) |k| hist[@as(u8, @truncate(k >> shift))] += 1;
            if (hist[@as(u8, @truncate(from[0] >> shift))] != from.len) {
                var run: u32 = 0;
                for (&hist) |*h| {
                    const c = h.*;
                    h.* = run;
                    run += c;
                }
                for (from) |k| {
                    const d = @as(u8, @truncate(k >> shift));
                    to[hist[d]] = k;
                    hist[d] += 1;
                }
                std.mem.swap([]u64, &from, &to);
            }
        }
        if (from.ptr != keys.ptr) @memcpy(keys, from);
    }

    const EmitterOrder = struct {
        slots: @FieldType(collections.HandlePool(Emitter), "slots").Slice,
        next: u32,

        fn less(c: EmitterOrder, a: u32, b: u32) bool {
            const ea = &c.slots[a].value;
            const eb = &c.slots[b].value;
            const la = ea.effect.renderer.layer;
            const lb = eb.effect.renderer.layer;
            if (la != lb) return la < lb;
            return (ea.seq -% c.next) < (eb.seq -% c.next);
        }
    };

    fn instance(s: *const System, i: usize) Instance {
        const p = s.particles.get(i);
        const em = &s.emitters.slots.items[p.emitter].value;
        return buildInstance(em.effect, if (em.effect.space == .local) .{ em.x, em.y } else .{ 0, 0 }, p, regionOf(s.sprites, em.clip, em.effect, p));
    }

};

/// The draw instance of particle `p` of effect `f`, with `origin` (the emitter's position in local space, else zero) added.
pub fn buildInstance(f: *const Effect, origin: [2]f32, p: Particle, region: u16) Instance {
    const t = @min(p.age / p.life, 1);
    const ol = f.over_lifetime;
    var sx = p.size;
    var sy = p.size * p.aspect;
    if (ol.size) |v| {
        const m = v.sample(t, value.hash01(p.rnd, salt.size));
        sx *= m;
        sy *= m;
    }
    if (ol.size_x) |v| sx *= v.sample(t, value.hash01(p.rnd, salt.size_x));
    if (ol.size_y) |v| sy *= v.sample(t, value.hash01(p.rnd, salt.size_y));
    var rotation = p.rot * deg_to_rad;
    if (f.renderer.stretch) |st| {
        const speed = @sqrt(p.evx * p.evx + p.evy * p.evy);
        if (speed > 1e-4) rotation += std.math.atan2(p.evy, p.evx);
        sx = sx * st.length + speed * st.speed;
    }
    const tx = f.texture;
    return .{
        .x = origin[0] + p.x,
        .y = origin[1] + p.y,
        .size = sx,
        .rotation = rotation,
        .color = particleColor(f, p.color, t, p.rnd),
        .region = region,
        .blend = f.renderer.blend,
        .layer = f.renderer.layer,
        .scale_y = if (sx > 0) sy / sx else 1,
        .builtin = tx.builtin,
        .stroke = tx.stroke,
    };
}

/// The sprite region of `p`'s current frame: from `Texture.frames` or its clip. `no_region` for built-in shapes and when
/// there are no frames.
pub fn regionOf(sprites: ?anim.SpriteSet, clip_id: ?u16, f: *const Effect, p: Particle) u16 {
    const tx = f.texture;
    if (tx.builtin != .none) return Instance.no_region;
    const set = sprites;
    var clip: anim.Clip = undefined;
    const n: usize = if (tx.clip != null) blk: {
        const cid = clip_id orelse return Instance.no_region;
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

/// The index of the clip an effect names in `texture.clip`, or null when it names none or the sprite set lacks it.
pub fn resolveClip(sprites: ?anim.SpriteSet, effect: *const Effect) ?u16 {
    const name = effect.texture.clip orelse return null;
    const set = sprites orelse return null;
    for (set.clip_names, 0..) |n, i| {
        if (std.mem.eql(u8, set.nameText(n), name)) return @intCast(i);
    }
    return null;
}

/// A new particle of `em`'s effect, drawn from `em.rng` at normalized cycle time `tn`. Without a system (`null`, the stateless
/// path) a custom spawn shape spawns like a point.
pub fn initParticle(s: ?*System, em: *Emitter, ei: u32, tn: f32) Particle {
    const f = em.effect;
    const r = &em.rng;
    const sc = em.scale;
    const life = @max(f.lifetime.sample(tn, r.float01()), 0.001);
    const speed = f.speed.sample(tn, r.float01()) * sc;
    const size = @max(f.size.sample(tn, r.float01()), 0) * sc;
    // A height draws once from the stream when the effect sets one, whatever the sampled size, so effects without it keep their random sequence.
    const aspect: f32 = if (f.size_y) |sy| blk: {
        const height = @max(sy.sample(tn, r.float01()), 0) * sc;
        break :blk if (size > 0) height / size else 1;
    } else 1;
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
        .rectangle => if (sh.edge) {
            // The outline, walked clockwise from the top-left corner by `ua`; `ub` is drawn and unused so the
            // stream of random draws does not depend on `edge`.
            const w = sh.size[0];
            const h = sh.size[1];
            const d = ua * 2 * (w + h);
            if (d < w) {
                px = d - w / 2;
                py = -h / 2;
            } else if (d < w + h) {
                px = w / 2;
                py = d - w - h / 2;
            } else if (d < 2 * w + h) {
                px = w / 2 - (d - w - h);
                py = h / 2;
            } else {
                px = -w / 2;
                py = h / 2 - (d - 2 * w - h);
            }
        } else {
            px = (ua - 0.5) * sh.size[0];
            py = (ub - 0.5) * sh.size[1];
        },
        .line => px = (ua - 0.5) * sh.length,
        .custom => if (em.shape_hook != 0) if (s) |sys| {
            const hook = sys.shapes.hooks[em.shape_hook - 1];
            sys.in_hook = true;
            const out = hook.vtable.sample(hook.owner, &.{ .rng = r, .scale = sc, .shape = &sh, .time = tn, .u = .{ ua, ub }, .jitter = jitter });
            sys.in_hook = false;
            px = if (std.math.isFinite(out.x)) out.x else 0;
            py = if (std.math.isFinite(out.y)) out.y else 0;
            if (out.dir) |d| dir = if (std.math.isFinite(d)) d else dir;
        },
    }
    if (sh.random_direction) dir = r.float01() * 360;
    const dx = @cos(dir * deg_to_rad);
    const dy = @sin(dir * deg_to_rad);

    const world = f.space == .world;
    const x = (if (world) em.x else 0) + px * sc;
    const y = (if (world) em.y else 0) + py * sc;
    const start_frame: u16 = if (f.texture.random_start) @truncate(r.next() >> 48) else 0;
    return .{
        .emitter = ei,
        .seq = 0,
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
        .aspect = aspect,
        .evx = dx * speed,
        .evy = dy * speed,
    };
}

/// The fields of one particle that a step changes.
pub const Cursor = struct {
    /// Pointers to the fields of the particle being moved.
    x: *f32,
    y: *f32,
    vx: *f32,
    vy: *f32,
    age: *f32,
    rot: *f32,
    evx: *f32,
    evy: *f32,
};

/// Moves one particle by `dt`: gravity, drag, the over-lifetime velocity terms and spin. `ox` and `oy` are the spawn centre
/// radial velocity moves away from.
pub inline fn integrate(f: *const Effect, sc: f32, dt: f32, c: Cursor, ox: f32, oy: f32, life: f32, rnd: u32) void {
    c.age.* += dt;
    const t = @min(c.age.* / life, 1);

    c.vx.* += f.gravity[0] * sc * dt;
    c.vy.* += f.gravity[1] * sc * dt;
    if (f.drag > 0) {
        const k = @exp(-f.drag * dt);
        c.vx.* *= k;
        c.vy.* *= k;
    }
    var mx = c.vx.*;
    var my = c.vy.*;
    const ol = f.over_lifetime;
    if (ol.velocity_x) |v| mx += v.sample(t, value.hash01(rnd, salt.vel_x)) * sc;
    if (ol.velocity_y) |v| my += v.sample(t, value.hash01(rnd, salt.vel_y)) * sc;
    if (ol.radial) |v| {
        const speed = v.sample(t, value.hash01(rnd, salt.radial)) * sc;
        var rx = c.x.* - ox;
        var ry = c.y.* - oy;
        var len = @sqrt(rx * rx + ry * ry);
        if (len < 1e-4) {
            // Still on the centre: leave the way the particle was launched.
            rx = c.vx.*;
            ry = c.vy.*;
            len = @sqrt(rx * rx + ry * ry);
        }
        if (len > 1e-4) {
            mx += rx / len * speed;
            my += ry / len * speed;
        }
    }
    c.x.* += mx * dt;
    c.y.* += my * dt;
    c.evx.* = mx;
    c.evy.* = my;
    if (ol.angular_velocity) |v| c.rot.* += v.sample(t, value.hash01(rnd, salt.spin)) * dt;
}

fn particleColor(f: *const Effect, start: value.Color, t: f32, rnd: u32) value.Color {
    var c = start;
    if (f.over_lifetime.color) |v| {
        const m = v.sample(t, value.hash01(rnd, salt.color));
        for (&c, m) |*ch, k| ch.* *= k;
    }
    if (f.over_lifetime.alpha) |v| c[3] *= v.sample(t, value.hash01(rnd, salt.alpha));
    return c;
}
