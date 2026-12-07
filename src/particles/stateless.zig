//! The seeded stateless mode: the draw instances of an effect at one moment, computed from `(seed, time)` alone.
//!
//! `System` keeps particles between steps, so its picture depends on every `dt` it was given. Here nothing is kept: each particle
//! has an id (its emission index in its cycle), its random draws come from a generator seeded by `(seed, id)`, and its place at
//! `now` is that start state moved forward in fixed steps from its birth time. So a still frame at time t and a replay that reaches
//! t by any route show exactly the same pixels, and rewinding, scrubbing and jumping are free. Nothing allocates.
//!
//! What it leaves out, because it needs state or a system: sub-emitters, custom shapes and modifiers (a custom shape spawns like a
//! point), `max_particles` (the size of `out` is the cap), a moving emitter, and `renderer.sort`.
//!
//! Order and truncation: cycles are walked newest first, and inside a cycle the rate stream and then each burst, each newest first.
//! When `out` is full the walk stops, so the oldest particles are the ones left out. The result is written oldest first (the walk
//! reversed), or newest first with `renderer.sort = .youngest_first`. The rate stream and the bursts of one cycle are runs of their
//! own, not merged by birth time.
//!
//! Cost is bounded per call: at most `max_candidates` particles are started, and the motion of all of them shares `step_budget` steps
//! (see `emit`).

const std = @import("std");
const anim = @import("gk_anim");
const Rng = @import("gk_rng").Rng;
const fx = @import("effect.zig");
const value = @import("value.zig");
const sys = @import("system.zig");

const Effect = fx.Effect;
const Instance = sys.Instance;

/// The fixed step a particle's motion is integrated with, in seconds (60 Hz, like a game's tick).
pub const step_seconds: f32 = 1.0 / 60.0;

/// The most integration steps one call spends on all its particles together. When the live particles are old and many enough to
/// need more, the older ones take coarser steps (`h = age / allowed`), so the cost stays bounded and the result stays a pure
/// function of the inputs. A typical scene (a few hundred particles of a second or two) uses a small part of it.
pub const step_budget: u32 = 1 << 20;
/// The most particles one call starts, alive or not (a dead candidate still costs its random draws). The oldest are left out.
pub const max_candidates: u32 = 1 << 16;
/// A looping effect is walked over at most this many cycles back from `now`: particles older than that many cycles are left out.
pub const max_cycles: u32 = 4096;
/// Times above this many seconds are held at it, so cycle and particle indices stay in range.
const max_time: f64 = 1e12;

/// What `emit` needs besides the effect and the time.
pub const Options = struct {
    /// Seeds every particle. Two effects in one frame use two seeds (an entity id).
    seed: u64 = 0,
    /// Where the effect plays. It does not move: call again with another `at` and the whole effect is shifted.
    at: [2]f32 = .{ 0, 0 },
    /// Uniform scale of sizes, speeds, shape dimensions, gravity and over-lifetime velocities (`PlayOptions.scale`).
    scale: f32 = 1,
    /// Multiplies every particle's colour (`PlayOptions.tint`).
    tint: value.Color = .{ 1, 1, 1, 1 },
    /// Needed to resolve `texture.frames` regions and `texture.clip` names, as in `System.Options`.
    sprites: ?anim.SpriteSet = null,
};

fn mix(h: u64, v: u64) u64 {
    var s = h +% v *% 0x9e3779b97f4a7c15;
    return Rng.splitMix64(&s);
}

/// A non-negative index from a float, held below 2^63 so the conversion cannot overflow.
fn index(x: f64) u64 {
    return @intFromFloat(std.math.clamp(x, 0, 9.0e18));
}

/// The longest a particle of this lifetime value can live, in seconds.
fn maxLife(l: value.Scalar) f32 {
    const v = switch (l) {
        .constant => |c| c,
        .range => |r| @max(r[0], r[1]),
        .curve => |keys| curveMax(keys),
        .eased => |e| curveMax(e.keys),
    };
    return @max(v, 0.001);
}

fn curveMax(keys: []const value.Key) f32 {
    var m: f32 = 0;
    for (keys) |k| m = @max(m, k[1]);
    return m;
}

/// One call's working state.
const Walk = struct {
    f: *const Effect,
    o: Options,
    t: f64,
    out: []Instance,
    n: usize = 0,
    clip: ?u16,
    visited: u32 = 0,
    spent: u32 = 0,
    full: bool = false,

    /// Starts the particle `seed` born at `born` and, when it is alive at `t`, appends its instance. Sets `full` when it has no room
    /// for a live particle or the candidate budget is gone.
    fn put(w: *Walk, seed: u64, born: f64, base: f64) void {
        if (w.visited == max_candidates or w.n == w.out.len) {
            w.full = true;
            return;
        }
        w.visited += 1;
        const f = w.f;
        const o = w.o;
        var em: sys.Emitter = .{
            .effect = f,
            .rng = Rng.init(seed),
            .x = o.at[0],
            .y = o.at[1],
            .scale = o.scale,
            .tint = o.tint,
            .seq = 0,
            .born_step = 0,
            .owner = 0,
            .depth = 0,
            .clip = w.clip,
        };
        const tn: f32 = @floatCast((born - base) / f.duration);
        var p = sys.initParticle(null, &em, 0, tn);
        const age: f32 = @floatCast(w.t - born);
        if (!(age < p.life) or age < 0) return;
        // Steps this particle may take: its own need, within a share of what the call has left. The later (older) ones get less.
        const need: u32 = @intFromFloat(@min(@ceil(age / step_seconds), @as(f32, step_budget)));
        const allowed = @min(need, @max(16, (step_budget -| w.spent) / 32));
        const h = if (need <= allowed) step_seconds else age / @as(f32, @floatFromInt(@max(allowed, 1)));
        w.spent += @min(allowed, need);
        var left = age;
        while (left > 0) {
            const dt = @min(left, h);
            sys.integrate(f, o.scale, dt, .{ .x = &p.x, .y = &p.y, .vx = &p.vx, .vy = &p.vy, .age = &p.age, .rot = &p.rot, .evx = &p.evx, .evy = &p.evy }, p.ox, p.oy, p.life, p.rnd);
            left -= dt;
        }
        p.age = age;
        const local = f.space == .local;
        w.out[w.n] = sys.buildInstance(f, if (local) o.at else .{ 0, 0 }, p, sys.regionOf(o.sprites, w.clip, f, p));
        w.n += 1;
    }
};

/// Writes the instances of `effect` at `now` seconds after it started into `out` and returns how many it wrote. The same
/// `(effect, options, now)` always gives the same instances, whatever was asked before. A `now` that is not finite, or before the
/// effect starts, gives none; one above 10^12 seconds is held at it.
///
/// When `out` is full the oldest particles are left out (see the order rules at the top of the file). Large scenes are bounded by
/// `max_candidates`, `max_cycles` and `step_budget`: past them the oldest particles are dropped or move in coarser steps.
pub fn emit(effect: *const Effect, o: Options, now: f64, out: []Instance) usize {
    const f = effect;
    if (!std.math.isFinite(now) or out.len == 0) return 0;
    const life_max: f64 = maxLife(f.lifetime);
    const d: f64 = f.duration;
    // Hold t/d below 2^52 so a cycle index is an exact float and a u64 (a tiny `duration` with a huge time).
    const t = @min(@min(now, max_time) - f.start_delay, d * 4.0e15);
    if (!(t >= 0)) return 0;

    var w: Walk = .{ .f = f, .o = o, .t = t, .out = out, .clip = sys.resolveClip(o.sprites, f) };

    var last_cycle: u64 = 0;
    var first_cycle: u64 = 0;
    if (f.looping) {
        last_cycle = index(@floor(t / d));
        first_cycle = @max(index(@floor((t - life_max) / d)), last_cycle -| (max_cycles - 1));
    }

    cycle: for (0..last_cycle - first_cycle + 1) |back| {
        const ci = last_cycle - back;
        const base = @as(f64, @floatFromInt(ci)) * d;
        // The window of emission times within this cycle whose particles can still be alive.
        const lo = @max(t - life_max - base, 0);
        const hi = @min(t - base, d);
        // Counters are integers: a float counter stops moving by 1 above 2^53.
        if (f.emission.rate > 0) {
            const rate: f64 = f.emission.rate;
            const count = @ceil(rate * d - 1e-9);
            const k_start = @max(@ceil(lo * rate - 1e-9), 0);
            const k_end = @min(@floor(hi * rate + 1e-9), count - 1);
            if (k_end >= k_start) {
                const first = index(k_start);
                const last = index(k_end);
                for (0..last - first + 1) |i| {
                    const k = last - i;
                    w.put(mix(mix(mix(o.seed, 0), ci), k), base + @as(f64, @floatFromInt(k)) / rate, base);
                    if (w.full) break :cycle;
                }
            }
        }
        for (f.emission.bursts, 0..) |b, bi| {
            var j_start: f64 = 0;
            var j_end: f64 = 0;
            if (b.cycles != 1) {
                const interval: f64 = b.interval;
                j_start = @max(@ceil((lo - b.time) / interval), 0);
                j_end = @floor((hi - b.time) / interval + 1e-9);
                if (b.cycles != 0) j_end = @min(j_end, @as(f64, @floatFromInt(b.cycles)) - 1);
                j_end = @min(j_end, j_start + 1023);
            }
            if (j_end < j_start) continue;
            const first = index(j_start);
            const last = index(j_end);
            for (0..@as(u64, @min(last - first, 1023)) + 1) |i| {
                const j = last - i;
                const at: f64 = @as(f64, b.time) + @as(f64, @floatFromInt(j)) * @as(f64, if (b.cycles == 1) 0 else b.interval);
                // A repeating burst only fires inside the cycle, like the stateful emitter's window.
                if (at < lo or at > hi or at >= d) continue;
                const fire = mix(mix(mix(mix(o.seed, 1 + bi), ci), j), 0);
                var count: u64 = b.count;
                if (b.count_max > b.count) {
                    var r = Rng.init(fire);
                    count += r.below(@intCast(@min(@as(u64, b.count_max) - b.count + 1, std.math.maxInt(u32))));
                }
                var m = count;
                while (m > 0) {
                    m -= 1;
                    w.put(mix(fire, 1 + m), base + at, base);
                    if (w.full) break :cycle;
                }
            }
        }
    }
    // The walk went newest first; write oldest first unless the effect draws the youngest first.
    if (f.renderer.sort != .youngest_first) std.mem.reverse(Instance, out[0..w.n]);
    return w.n;
}
