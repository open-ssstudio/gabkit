//! The seeded stateless mode: the draw instances of an effect at one moment, computed from `(seed, time)` alone.
//!
//! `System` keeps particles between steps, so its picture depends on every `dt` it was given. Here nothing is kept: each particle
//! has an id (its emission index in its cycle), its random draws come from a generator seeded by `(seed, id)`, and its place at
//! `now` is that start state moved forward in fixed steps from its birth time. So a still frame at time t and a replay that reaches
//! t by any route show exactly the same pixels, and rewinding, scrubbing and jumping are free. Nothing allocates.
//!
//! What it leaves out, because it needs state or a system: sub-emitters, custom shapes and modifiers (a custom shape spawns like a
//! point), `max_particles` (the size of `out` is the cap), a moving emitter, and `renderer.sort` (the order is emission order, newest
//! first with `youngest_first`). The cost grows with the number of live particles and their age, one fixed step each.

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

/// Most steps one particle is integrated for: a longer life takes larger steps, so the cost stays bounded.
const max_steps = 16384;
/// A looping effect is walked over at most this many cycles back from `now`.
const max_cycles = 256;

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

/// Writes the instances of `effect` at `now` seconds after it started into `out` and returns how many it wrote. Particles that do
/// not fit are left out (the oldest are written first). The same `(effect, options, now)` always gives the same instances,
/// whatever was asked before.
pub fn emit(effect: *const Effect, o: Options, now: f64, out: []Instance) usize {
    const f = effect;
    const t = now - f.start_delay;
    if (!(t >= 0) or out.len == 0) return 0;
    const life_max: f64 = maxLife(f.lifetime);
    const d: f64 = f.duration;

    var first_cycle: f64 = 0;
    var last_cycle: f64 = 0;
    if (f.looping) {
        last_cycle = @floor(t / d);
        first_cycle = @max(@floor((t - life_max) / d), last_cycle - (max_cycles - 1), 0);
    }

    var n: usize = 0;
    var cycle = first_cycle;
    while (cycle <= last_cycle) : (cycle += 1) {
        const base = cycle * d;
        const ci: u64 = @intFromFloat(cycle);
        // The window of emission times within this cycle whose particles can still be alive.
        const lo = @max(t - life_max - base, 0);
        const hi = @min(t - base, d);
        if (f.emission.rate > 0) {
            const rate: f64 = f.emission.rate;
            const count = @ceil(rate * d - 1e-9);
            var k = @max(@ceil(lo * rate - 1e-9), 0);
            const k_end = @min(@floor(hi * rate + 1e-9), count - 1);
            while (k <= k_end) : (k += 1) {
                const seed = mix(mix(mix(o.seed, 0), ci), @intFromFloat(k));
                n = put(f, o, seed, base + k / rate, base, t, out, n) orelse return n;
            }
        }
        for (f.emission.bursts, 0..) |b, bi| {
            var j: f64 = 0;
            var j_end: f64 = 0;
            if (b.cycles != 1) {
                const interval: f64 = b.interval;
                j = @max(@ceil((lo - b.time) / interval), 0);
                j_end = @floor((hi - b.time) / interval + 1e-9);
                if (b.cycles != 0) j_end = @min(j_end, @as(f64, @floatFromInt(b.cycles)) - 1);
                j_end = @min(j_end, j + 1023);
            }
            while (j <= j_end) : (j += 1) {
                const at: f64 = @as(f64, b.time) + j * @as(f64, if (b.cycles == 1) 0 else b.interval);
                // A repeating burst only fires inside the cycle, like the stateful emitter's window.
                if (at < lo or at > hi or at >= d) continue;
                const fire = mix(mix(mix(mix(o.seed, 1 + bi), ci), @intFromFloat(j)), 0);
                var count: u64 = b.count;
                if (b.count_max > b.count) {
                    var r = Rng.init(fire);
                    count += r.below(@intCast(@min(@as(u64, b.count_max) - b.count + 1, std.math.maxInt(u32))));
                }
                for (0..count) |m| {
                    n = put(f, o, mix(fire, 1 + m), base + at, base, t, out, n) orelse return n;
                }
            }
        }
    }
    if (f.renderer.sort == .youngest_first) std.mem.reverse(Instance, out[0..n]);
    return n;
}

/// Starts the particle `seed` at `born` and, when it is alive at `t`, appends its instance. Null when `out` is full.
fn put(f: *const Effect, o: Options, seed: u64, born: f64, base: f64, t: f64, out: []Instance, n: usize) ?usize {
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
        .clip = sys.resolveClip(o.sprites, f),
    };
    const tn: f32 = @floatCast((born - base) / f.duration);
    var p = sys.System.initParticle(null, &em, 0, tn);
    const age: f32 = @floatCast(t - born);
    if (!(age < p.life) or age < 0) return n;
    if (n == out.len) return null;
    const h = @max(step_seconds, age / max_steps);
    var left = age;
    while (left > 0) {
        const dt = @min(left, h);
        sys.integrate(f, o.scale, dt, .{ .x = &p.x, .y = &p.y, .vx = &p.vx, .vy = &p.vy, .age = &p.age, .rot = &p.rot, .evx = &p.evx, .evy = &p.evy }, p.ox, p.oy, p.life, p.rnd);
        left -= dt;
    }
    p.age = age;
    const local = f.space == .local;
    out[n] = sys.buildInstance(f, if (local) o.at else .{ 0, 0 }, p, sys.regionOf(o.sprites, em.clip, f, p));
    return n + 1;
}
