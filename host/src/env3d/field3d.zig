//! The interaction field (G3-5 phase a, docs/3d.md "Interaction field (G3-5a)"): a square window of the ground that follows a
//! point, a fragment sim of up to four passes a frame (one is the usual case), and the stamps a game pushes into it (a capsule for a walker, a
//! disc for a lantern, a burst ring for a landing or an explosion). Its fog channel is R = carved (0 rest, 1 cleared, < 0
//! piled) and GB = velocity in uv per second; `Fog3d.modulation` reads it as the density multiplier and a ground fog
//! renderer reads the same texture.
//!
//! The sim is the shallow-water one of "Cheap Interactive Ground Fog" by OrdinaryCicada (CC0; shaders/field-sim.frag).
//! It runs as a fragment ping-pong, not as compute: a stencil over the last state needs no storage texture, works on a
//! device that reports no compute limit (`max_compute_threads = 0`), and is one render pass.
//!
//! `Core` is everything that needs no GPU (window snap and scroll, stamp packing, bursts, parameter sanitising) and is what
//! the tests run; `Field` adds the textures, the pipelines and the `ExternalLayer` that steps it inside a frame.
const std = @import("std");
const host = @import("gk_host");
const shaders = @import("shaders.zig");
const sdl = host.sdl;
const hooks = host.gpu.hooks3d;
/// The GPU helpers the host's drawer shares with environment modules (`gpu.hooks3d`).
const dev = struct {
    const Device = hooks.Device;
    const Guard = hooks.Guard;
    const Boundary = hooks.Boundary;
    const rgba = hooks.rgba;
    const textureBytes = hooks.textureBytes;
};
const pipeline = struct {
    const shader = hooks.shader;
};
const hdr_format = hooks.hdr_format;

pub const Texture = hooks.Texture;

/// Stamps one step takes; the ones past it are counted in `Stats.dropped` and skipped.
pub const max_stamps = 64;
/// Tiles across the window along each axis: the stamp binning's grid (field-sim.frag's `tile_count`).
pub const tile_count = 16;
/// Burst rings alive at once; a new burst past it replaces the oldest.
pub const max_bursts = 16;
/// The state's format: signed floats for the carved amount and the velocity, and a spare alpha for later channels.
pub const state_format = hdr_format;
/// Crowd batches (`Field.crowd`) one step takes, each its own radius and strength and one instanced draw; points of a batch past it are dropped.
pub const max_crowd_batches = 4;
/// The largest `Config.crowd_capacity`: 16 bytes a point on the CPU, in the vertex buffer and in the upload buffer.
pub const max_crowd_capacity = 65536;
/// The fastest a crowd point stirs the flow, uv per second: below the sim's own 0.5 uv/s clamp, so the clamp never limits it.
const crowd_max_speed: f32 = 0.45;
/// The smallest radius of a stamp, metres: a zero one has no area to carve.
const min_radius: f32 = 0.02;
const min_resolution = 32;
const max_resolution = 1024;

/// What the sim does, in world units (metres and seconds). Non-finite values fall back to the defaults and the ranges below
/// apply (`sanitize`).
pub const Params = struct {
    /// Exponential relaxation to rest per second (0 to 100), used for piles and for holes when rim refill is off.
    refill: f32 = 0.6,
    /// Speed of refill from adjacent fog (m/s, 0 to 50). At 0, `refill` relaxes holes and piles in place.
    /// Above 0, `refill` settles piles and `carve_rate` applies to the clearing part of bursts as well.
    rim_refill: f32 = 0,
    /// How fast the flow dies out, per second (0 to 100).
    damping: f32 = 0.8,
    /// How fast a disturbance travels at rest height, metres per second (0 to 50).
    wave_speed: f32 = 1.5,
    /// A blur of the advected state, 0.05 to 1. The blur, the damping and the clamps on carved and velocity are what bound the
    /// explicit sim, so it keeps a floor.
    diffusion: f32 = 0.2,
    /// Vorticity confinement, metres: it gives energy back to the eddies the damping and the blur keep killing (0 to 50).
    vorticity: f32 = 1.0,
    /// How fast a stamp carves, per second (0 to 200).
    carve_rate: f32 = 14,
    /// Scales the crowd's carve strength independently of the velocity splat.
    crowd_carve_scale: f32 = 1,
    /// How fast a moving capsule drags the flow to its velocity, per second (0 to 200).
    inject_rate: f32 = 6,
    /// How much of a capsule's velocity the flow takes, 0 to 1.
    drag: f32 = 0.6,
    /// The shove outward from a moving capsule, capped at this speed, metres per second (0 to 50).
    push_speed: f32 = 0.4,
    /// How far past its radius a capsule still moves the flow, metres (0 to 50).
    push_reach: f32 = 0.8,

    /// Field settings for a dense ground bank, with quick stamps and a slower return from the rim.
    pub fn denseBank() Params {
        return .{
            .refill = 1.55,
            .rim_refill = 2.8,
            .damping = 1.25,
            .wave_speed = 0.32,
            .diffusion = 0.12,
            .vorticity = 0.32,
            .carve_rate = 65,
            .inject_rate = 13,
            .push_speed = 1.4,
        };
    }

    pub fn sanitize(p: Params) Params {
        const def: Params = .{};
        return .{
            .refill = clampOr(p.refill, def.refill, 0, 100),
            .rim_refill = clampOr(p.rim_refill, def.rim_refill, 0, 50),
            .damping = clampOr(p.damping, def.damping, 0, 100),
            .wave_speed = clampOr(p.wave_speed, def.wave_speed, 0, 50),
            .diffusion = clampOr(p.diffusion, def.diffusion, 0.05, 1),
            .vorticity = clampOr(p.vorticity, def.vorticity, 0, 50),
            .carve_rate = clampOr(p.carve_rate, def.carve_rate, 0, 200),
            .crowd_carve_scale = clampOr(p.crowd_carve_scale, def.crowd_carve_scale, 0, 1),
            .inject_rate = clampOr(p.inject_rate, def.inject_rate, 0, 200),
            .drag = clampOr(p.drag, def.drag, 0, 1),
            .push_speed = clampOr(p.push_speed, def.push_speed, 0, 50),
            .push_reach = clampOr(p.push_reach, def.push_reach, 0, 50),
        };
    }
};

pub const Config = struct {
    /// The window's side in metres (1 to 512).
    size: f32 = 24,
    /// Texels per side (32 to 1024). The texel is `size / resolution`: 9 cm at the defaults.
    resolution: u32 = 256,
    params: Params = .{},
    /// Also keep an RGBA8 texture of the state as data (`Field.debugTexture`): R carved, G piled (times 4), B speed.
    debug_view: bool = false,
    /// Points the crowd splat takes in a step (`Field.crowd`, 0 to `max_crowd_capacity`). 0 creates nothing and the field is
    /// exactly what it was without a crowd. A typical value is 2048.
    crowd_capacity: u32 = 0,

    pub fn sanitize(c: Config) Config {
        return .{
            .size = clampOr(c.size, 24, 1, 512),
            .resolution = std.math.clamp(c.resolution, min_resolution, max_resolution),
            .params = c.params.sanitize(),
            .debug_view = c.debug_view,
            .crowd_capacity = @min(c.crowd_capacity, max_crowd_capacity),
        };
    }
};

/// A walker, a projectile, a footstep: carves a capsule from `from` to `to` (world x, z in metres) and stirs the flow along
/// its motion.
pub const Capsule = struct {
    from: [2]f32,
    to: [2]f32,
    radius: f32 = 0.5,
    /// How much it carves and stirs, 0 to 1.
    strength: f32 = 1,
    /// Metres per second. Null: the motion `to - from` over the step's dt.
    velocity: ?[2]f32 = null,
};

/// A sustained clear, such as a lantern: push it every frame it burns. Full inside `radius * (1 - softness)`, fading to the rim.
pub const Disc = struct {
    center: [2]f32,
    radius: f32 = 2,
    strength: f32 = 1,
    softness: f32 = 0.5,
};

/// A landing poof or an explosion: a ring that grows from `radius` by `reach` metres over `life` seconds, pushes the flow
/// outward at `speed` and clears inside, so the fog piles at its rim. The field keeps it alive and steps it; push it once.
pub const Burst = struct {
    center: [2]f32,
    radius: f32 = 0.5,
    reach: f32 = 3,
    life: f32 = 0.6,
    strength: f32 = 1,
    speed: f32 = 3,
    /// The ring's width in metres.
    width: f32 = 0.5,
    /// A landing poof's puff of piled fog at the rim, 0 to 1 (0 = none; the rim heaps up toward this much above rest, scaled by the
    /// ring's fading strength). Non-finite is 0.
    pile: f32 = 0,
    /// Tangential push as a signed fraction of the outward speed (-1 to 1).
    spin: f32 = 0,
};

/// One stamp as the shader reads it: three vec4. Positions are in the window's uv, speeds in uv per second.
pub const Stamp = extern struct {
    from: [2]f32,
    to: [2]f32,
    radius: f32,
    strength: f32,
    /// Capsule velocity, or the burst's spin in x.
    velocity: [2]f32,
    /// 0 capsule, 1 disc, 2 ring.
    kind: f32,
    /// A disc's softness, a ring's width (uv).
    aux: f32,
    /// A ring's pile 0..1 (0 = none).
    pile: f32 = 0,
    /// A ring's push speed (uv/s).
    push: f32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(Stamp) == 48);
}

pub const Kind = enum(u32) { capsule = 0, disc = 1, ring = 2 };

pub const Stats = struct {
    /// Steps that ran, resets (a teleport, `reset()`) and bursts replaced before they ended.
    steps: u64 = 0,
    resets: u64 = 0,
    bursts_replaced: u64 = 0,
    /// The stamps of the last `begin`, the ones it dropped for lack of room, and the total dropped; the stamps whose reach
    /// misses the window are culled before they take a slot (`culled`, `culled_total`).
    stamps: u32 = 0,
    dropped: u32 = 0,
    dropped_total: u64 = 0,
    culled: u32 = 0,
    culled_total: u64 = 0,
    /// The crowd's points of the last `begin`: taken (drawn), culled (outside the window plus their radius), dropped (over
    /// `crowd_capacity`, past `max_crowd_batches`, or with the crowd off) and invalid (a non-finite position); and their totals.
    crowd_points: u32 = 0,
    crowd_culled: u32 = 0,
    crowd_dropped: u32 = 0,
    crowd_invalid: u32 = 0,
    crowd_points_total: u64 = 0,
    crowd_culled_total: u64 = 0,
    crowd_dropped_total: u64 = 0,
    crowd_invalid_total: u64 = 0,
    /// Batches of the last `begin`, and whether the requested crowd resources were initialized.
    crowd_batches: u32 = 0,
    crowd_enabled: bool = false,
    /// Crowd initialization or frame upload failures. The field itself keeps running.
    crowd_failed: u64 = 0,
    /// Sim passes of the last step (1 to `max_substeps`).
    substeps: u32 = 1,
    /// The window's last scroll in texels, and the live bursts.
    scroll: [2]i32 = .{ 0, 0 },
    bursts_live: u32 = 0,
    /// GPU bytes of the textures and the per-slot crowd buffers.
    bytes: u64 = 0,
};

fn finiteOr(v: f32, fallback: f32) f32 {
    return if (std.math.isFinite(v)) v else fallback;
}

fn clampOr(v: f32, fallback: f32, lo: f32, hi: f32) f32 {
    return std.math.clamp(finiteOr(v, fallback), lo, hi);
}

/// Sim passes a frame may take. The pressure limit caps simulated time at `max_substeps * maxStep`.
/// Rim refill can add passes up to this limit without reducing simulated time.
pub const max_substeps = 4;

// Mirrored in field-sim.frag, in metres and as a multiplier of the refill rate.
const rim_span: f32 = 0.24;
const rim_max_variation: f32 = 1.95;

/// The largest dt one sim pass takes: the explicit pressure wave crosses at most half a texel (`wave_speed * dt <= texel / 2`), and
/// never more than 1/30 s. A longer frame is split into equal passes (`Step.substeps`), so the field keeps real time.
pub fn maxStep(texel: f32, wave_speed: f32) f32 {
    const cfl = if (wave_speed > 1e-3) 0.5 * texel / wave_speed else 1;
    return @min(@as(f32, 1.0 / 30.0), cfl);
}

/// A step's window: where it sits and how far it moved since the last committed step.
pub const Step = struct {
    /// The window's minimum corner in whole texels (world = origin * texel).
    origin: [2]i64,
    /// Texels the window moved; the sim reads the last state shifted by it.
    shift: [2]i32 = .{ 0, 0 },
    /// Last state is not read: the first step, a reset, or a move of a whole window or more.
    reset: bool = false,
    /// The frame's seconds (finite, 0 to 1): what stamp velocities are measured over.
    frame_dt: f32 = 0,
    /// One sim pass's seconds and the number of passes: `dt * substeps` is the frame's time up to the hitch cap.
    dt: f32 = 0,
    substeps: u32 = 1,
};

const Live = struct { burst: Burst, age: f32 };

/// The part of the field that needs no GPU.
pub const Core = struct {
    config: Config,
    texel: f32,
    /// The window of the last committed step (`commit`); null before the first.
    committed: ?[2]i64 = null,
    step: Step = .{ .origin = .{ 0, 0 }, .reset = true },
    force_reset: bool = true,
    stamps: [max_stamps]Stamp = undefined,
    count: u32 = 0,
    dropped: u32 = 0,
    culled: u32 = 0,
    bursts: [max_bursts]Live = undefined,
    burst_count: u32 = 0,
    stats: Stats = .{},
    /// The crowd of the step: `crowd_buf[0..crowd_count]` in batches (`allocCrowd` sizes it; empty means no crowd).
    crowd_buf: []CrowdPoint = &.{},
    crowd_count: u32 = 0,
    crowd_batch: [max_crowd_batches]CrowdBatch = undefined,
    crowd_batch_count: u32 = 0,
    crowd_on: bool = false,

    pub fn init(config: Config) Core {
        const c = config.sanitize();
        return .{ .config = c, .texel = c.size / @as(f32, @floatFromInt(c.resolution)) };
    }

    /// The window's minimum corner in whole texels for a centre: the window is snapped to the texel grid so that what it
    /// shows never swims, and the centre is its middle.
    pub fn originFor(c: *const Core, center: [2]f32) [2]i64 {
        var out: [2]i64 = undefined;
        for (center, &out) |v, *o| {
            const t = @floor(@as(f64, clampOr(v, 0, -1e9, 1e9)) / @as(f64, c.texel));
            o.* = @as(i64, @intFromFloat(t)) - @divTrunc(@as(i64, c.config.resolution), 2);
        }
        return out;
    }

    /// The window `[min x, min z, max x, max z]` of a whole-texel origin, in world metres.
    pub fn rectOf(c: *const Core, origin: [2]i64) [4]f32 {
        const x0 = @as(f64, @floatFromInt(origin[0])) * c.texel;
        const z0 = @as(f64, @floatFromInt(origin[1])) * c.texel;
        return .{ @floatCast(x0), @floatCast(z0), @floatCast(x0 + c.config.size), @floatCast(z0 + c.config.size) };
    }

    pub fn rect(c: *const Core) [4]f32 {
        return c.rectOf(c.step.origin);
    }

    /// Starts a step: snaps the window to `center`, works out the scroll since the last committed step, clears the stamps and
    /// stamps the live bursts where they are (they age when the step is committed, so a step that did not run repeats). `dt` is
    /// the frame's seconds (a non-finite one is 0): it is split into up to `max_substeps` equal passes of at most `maxStep`.
    pub fn begin(c: *Core, center: [2]f32, dt: f32) void {
        const origin = c.originFor(center);
        const frame_dt = clampOr(dt, 0, 0, 1);
        const p = c.config.params;
        const stable = maxStep(c.texel, p.wave_speed);
        const total = @min(frame_dt, stable * max_substeps);
        const pressure_passes = @ceil(total / stable);
        // Keep the fastest tongue within one donor spacing per pass.
        const rim_passes = @ceil(p.rim_refill * rim_max_variation * frame_dt / @max(c.texel, rim_span));
        const passes: u32 = @intFromFloat(@min(max_substeps, @max(1, pressure_passes, rim_passes)));
        var step: Step = .{ .origin = origin, .frame_dt = frame_dt, .dt = total / @as(f32, @floatFromInt(passes)), .substeps = passes };
        if (c.committed == null or c.force_reset) {
            step.reset = true;
        } else {
            const old = c.committed.?;
            const dx = origin[0] - old[0];
            const dz = origin[1] - old[1];
            const n: i64 = c.config.resolution;
            if (@abs(dx) >= n or @abs(dz) >= n) {
                step.reset = true;
            } else {
                step.shift = .{ @intCast(dx), @intCast(dz) };
            }
        }
        c.step = step;
        c.count = 0;
        c.dropped = 0;
        c.culled = 0;
        c.stats.scroll = step.shift;
        c.stats.substeps = passes;
        c.crowd_count = 0;
        c.crowd_batch_count = 0;
        c.stats.crowd_points = 0;
        c.stats.crowd_culled = 0;
        c.stats.crowd_dropped = 0;
        c.stats.crowd_invalid = 0;
        c.stats.crowd_batches = 0;
        for (c.bursts[0..c.burst_count]) |*live| c.pushRing(live.burst, live.age);
        c.stats.bursts_live = c.burst_count;
        c.refreshStats();
    }

    fn refreshStats(c: *Core) void {
        c.stats.stamps = c.count;
        c.stats.dropped = c.dropped;
        c.stats.culled = c.culled;
    }

    /// The step ran on the GPU: its window is now the one the next step scrolls from, and the bursts have lived through it.
    pub fn commit(c: *Core) void {
        c.committed = c.step.origin;
        if (c.step.reset) c.stats.resets += 1;
        c.force_reset = false;
        c.stats.steps += 1;
        const lived = c.step.dt * @as(f32, @floatFromInt(c.step.substeps));
        var i: u32 = 0;
        while (i < c.burst_count) {
            const live = &c.bursts[i];
            live.age += lived;
            if (live.age >= live.burst.life) {
                c.burst_count -= 1;
                c.bursts[i] = c.bursts[c.burst_count];
                continue;
            }
            i += 1;
        }
        c.stats.bursts_live = c.burst_count;
    }

    /// The next step ignores the last state: the field starts from rest (a teleport, a level change).
    pub fn reset(c: *Core) void {
        c.force_reset = true;
        c.burst_count = 0;
    }

    fn uv(c: *const Core, p: [2]f32) [2]f32 {
        const r = c.rect();
        const inv = 1 / c.config.size;
        return .{ (finiteOr(p[0], r[0]) - r[0]) * inv, (finiteOr(p[1], r[1]) - r[1]) * inv };
    }

    /// The box `[min u, min v, max u, max v]` (uv) a stamp can change: the capsule's shove, the disc's rim and the ring's outer tail,
    /// exactly the bounds field-sim.frag rejects a texel with.
    fn reachBox(c: *const Core, s: Stamp) [4]f32 {
        const inv = 1 / c.config.size;
        const px = 1 / @as(f32, @floatFromInt(c.config.resolution));
        var lo = [2]f32{ s.from[0], s.from[1] };
        var hi = lo;
        var pad: f32 = undefined;
        switch (@as(u32, @intFromFloat(s.kind))) {
            0 => {
                lo = .{ @min(s.from[0], s.to[0]), @min(s.from[1], s.to[1]) };
                hi = .{ @max(s.from[0], s.to[0]), @max(s.from[1], s.to[1]) };
                pad = 2 * s.radius + c.config.params.push_reach * inv + px;
            },
            1 => pad = s.radius,
            else => pad = s.radius + (if (c.config.params.rim_refill > 0) @as(f32, 4) else 3) * s.aux,
        }
        return .{ lo[0] - pad, lo[1] - pad, hi[0] + pad, hi[1] + pad };
    }

    /// Whether a stamp's reach touches the window [0, 1]^2 (uv).
    fn reaches(c: *const Core, s: Stamp) bool {
        const box = c.reachBox(s);
        return box[2] >= 0 and box[0] <= 1 and box[3] >= 0 and box[1] <= 1;
    }

    /// The stamps whose reach touches each column and each row of the `tile_count` tiles across the window, bit `i` for stamp `i`, with the
    /// reach box widened by a texel so rounding on either side cannot lose a stamp. A texel visits the stamps of `cols[x] & rows[y]`, in
    /// order, instead of all of them. Built from the parameters the pass uses, so a change between `begin` and the render cannot split them.
    fn tileMasks(c: *const Core, cols: *[tile_count]u64, rows: *[tile_count]u64) void {
        const px = 1 / @as(f32, @floatFromInt(c.config.resolution));
        cols.* = @splat(0);
        rows.* = @splat(0);
        for (c.stamps[0..c.count], 0..) |s, i| {
            const box = c.reachBox(s);
            const bit = @as(u64, 1) << @intCast(i);
            markTiles(cols, box[0] - px, box[2] + px, bit);
            markTiles(rows, box[1] - px, box[3] + px, bit);
        }
    }

    /// Sets `bit` in the tiles of one axis that the uv span `lo` to `hi` touches (clamped to the window).
    fn markTiles(masks: *[tile_count]u64, lo: f32, hi: f32, bit: u64) void {
        const first: usize = @intFromFloat(std.math.clamp(@floor(lo * tile_count), 0, tile_count - 1));
        const last: usize = @intFromFloat(std.math.clamp(@floor(hi * tile_count), 0, tile_count - 1));
        for (first..last + 1) |t| masks[t] |= bit;
    }

    fn push(c: *Core, s: Stamp) void {
        if (!c.reaches(s)) {
            c.culled += 1;
            c.stats.culled_total += 1;
            c.refreshStats();
            return;
        }
        if (c.count >= max_stamps) {
            c.dropped += 1;
            c.stats.dropped_total += 1;
            c.refreshStats();
            return;
        }
        c.stamps[c.count] = s;
        c.count += 1;
        c.refreshStats();
    }

    pub fn capsule(c: *Core, k: Capsule) void {
        const inv = 1 / c.config.size;
        // The velocity is measured over the frame's own seconds, not the (possibly split) sim step.
        const dt = c.step.frame_dt;
        const vel: [2]f32 = if (k.velocity) |v| .{ finiteOr(v[0], 0), finiteOr(v[1], 0) } else if (dt > 1e-6) .{
            finiteOr((k.to[0] - k.from[0]) / dt, 0),
            finiteOr((k.to[1] - k.from[1]) / dt, 0),
        } else .{ 0, 0 };
        c.push(.{
            .from = c.uv(k.from),
            .to = c.uv(k.to),
            .radius = clampOr(k.radius, 0.5, min_radius, c.config.size) * inv,
            .strength = clampOr(k.strength, 1, 0, 1),
            .velocity = .{ vel[0] * inv, vel[1] * inv },
            .kind = @floatFromInt(@backingInt(Kind.capsule)),
            .aux = 0,
        });
    }

    pub fn disc(c: *Core, k: Disc) void {
        const p = c.uv(k.center);
        c.push(.{
            .from = p,
            .to = p,
            .radius = clampOr(k.radius, 2, min_radius, c.config.size) / c.config.size,
            .strength = clampOr(k.strength, 1, 0, 1),
            .velocity = .{ 0, 0 },
            .kind = @floatFromInt(@backingInt(Kind.disc)),
            .aux = clampOr(k.softness, 0.5, 0, 1),
        });
    }

    /// Starts a burst: its first ring is stamped now and the field stamps it on every later step until `life` is over.
    pub fn burst(c: *Core, k: Burst) void {
        var b = k;
        b.center = .{ finiteOr(k.center[0], 0), finiteOr(k.center[1], 0) };
        b.radius = clampOr(k.radius, 0.5, min_radius, c.config.size);
        b.reach = clampOr(k.reach, 3, 0, c.config.size);
        b.life = clampOr(k.life, 0.6, 0.05, 30);
        b.strength = clampOr(k.strength, 1, 0, 1);
        b.speed = clampOr(k.speed, 3, 0, 50);
        b.width = clampOr(k.width, 0.5, 0.05, c.config.size);
        b.pile = clampOr(k.pile, 0, 0, 1);
        b.spin = clampOr(k.spin, 0, -1, 1);
        if (c.burst_count == max_bursts) {
            // The oldest is the one with the most age.
            var oldest: u32 = 0;
            for (c.bursts[0..c.burst_count], 0..) |*live, i| {
                if (live.age > c.bursts[oldest].age) oldest = @intCast(i);
            }
            c.bursts[oldest] = c.bursts[c.burst_count - 1];
            c.burst_count -= 1;
            c.stats.bursts_replaced += 1;
        }
        c.bursts[c.burst_count] = .{ .burst = b, .age = 0 };
        c.burst_count += 1;
        c.stats.bursts_live = c.burst_count;
        c.pushRing(b, 0);
    }

    /// The ring of burst `b` at `age` seconds: it grows fast and slows down, and its strength fades out.
    fn pushRing(c: *Core, b: Burst, age: f32) void {
        const t = std.math.clamp(age / b.life, 0, 1);
        const grow = 1 - (1 - t) * (1 - t);
        const p = c.uv(b.center);
        const inv = 1 / c.config.size;
        c.push(.{
            .from = p,
            .to = p,
            .radius = (b.radius + b.reach * grow) * inv,
            .strength = b.strength * (1 - t),
            .velocity = .{ b.spin, 0 },
            .kind = @floatFromInt(@backingInt(Kind.ring)),
            .aux = b.width * inv,
            .pile = b.pile,
            .push = b.speed * inv,
        });
    }

    /// The burst of a landing poof, as the Godot reference does it: the ring grows from the body's `radius` by `0.35 * impact` metres
    /// (impact is the landing speed, capped at 12) over 0.6 s at 3 m/s, its strength is `clamp(impact / 8, 0.3, 1)`, and its rim also
    /// piles up a puff of fog (`pile`, 0.25 to 0.6 with the impact).
    pub fn poofBurst(center: [2]f32, radius: f32, impact: f32) Burst {
        const i = clampOr(impact, 0, 0, 12);
        return .{
            .center = center,
            .radius = radius,
            .reach = i * 0.35,
            .life = 0.6,
            .strength = std.math.clamp(i / 8, 0.3, 1),
            .speed = 3,
            .width = 0.4,
            .pile = std.math.clamp(0.25 + i * 0.05, 0.25, 0.6),
        };
    }

    pub fn poof(c: *Core, center: [2]f32, radius: f32, impact: f32) void {
        c.burst(poofBurst(center, radius, impact));
    }

    /// Sizes the crowd's CPU array (`Config.crowd_capacity` points) and turns the crowd on; call it once, and `freeCrowd` with the same
    /// allocator. Nothing allocates after it.
    pub fn allocCrowd(c: *Core, allocator: std.mem.Allocator) !void {
        if (c.crowd_buf.len != 0 or c.config.crowd_capacity == 0) return;
        c.crowd_buf = try allocator.alloc(CrowdPoint, c.config.crowd_capacity);
        c.crowd_on = true;
        c.stats.crowd_enabled = true;
    }

    pub fn freeCrowd(c: *Core, allocator: std.mem.Allocator) void {
        if (c.crowd_buf.len != 0) allocator.free(c.crowd_buf);
        c.crowd_buf = &.{};
        c.crowd_on = false;
        c.stats.crowd_enabled = false;
        c.crowd_count = 0;
        c.crowd_batch_count = 0;
    }

    /// A crowd batch of standing points (world x, z in metres): each carves a disc of `radius` metres at `strength` 0..1, at the field's
    /// carve rate. Points outside the window plus their radius are culled, the ones past the capacity (or the batches) dropped and a non-finite
    /// one invalid, all counted in the stats. Call it after `begin`.
    pub fn crowd(c: *Core, positions: []const [2]f32, radius: f32, strength: f32) void {
        c.crowdAdd(positions, null, radius, strength);
    }

    /// As `crowd`, with where each point was a frame ago (`previous[i]` for `positions[i]`; a missing or non-finite one is no motion): the
    /// points also drag the flow to their velocity (distance over the sanitized frame dt) and shove it outward, like a capsule, and a point
    /// that stands still leaves the flow alone.
    pub fn crowdMoving(c: *Core, positions: []const [2]f32, previous: []const [2]f32, radius: f32, strength: f32) void {
        c.crowdAdd(positions, previous, radius, strength);
    }

    fn crowdAdd(c: *Core, positions: []const [2]f32, previous: ?[]const [2]f32, radius: f32, strength: f32) void {
        const inv = 1 / c.config.size;
        const px = 1 / @as(f32, @floatFromInt(c.config.resolution));
        const r = clampOr(radius, 0.5, min_radius, c.config.size) * inv;
        const moving = previous != null;
        const reach = if (moving) 2 * r + c.config.params.push_reach * inv + px else 1.1 * r + px;
        const frame_dt = c.step.frame_dt;
        const rc = c.rect();
        const st = &c.stats;
        const room = c.crowd_on and c.crowd_batch_count < max_crowd_batches;
        const first = c.crowd_count;
        for (positions, 0..) |p, i| {
            if (!std.math.isFinite(p[0]) or !std.math.isFinite(p[1])) {
                st.crowd_invalid += 1;
                st.crowd_invalid_total += 1;
                continue;
            }
            const u: [2]f32 = .{ (p[0] - rc[0]) * inv, (p[1] - rc[1]) * inv };
            if (!(u[0] >= -reach and u[0] <= 1 + reach and u[1] >= -reach and u[1] <= 1 + reach)) {
                st.crowd_culled += 1;
                st.crowd_culled_total += 1;
                continue;
            }
            if (!room or c.crowd_count >= c.crowd_buf.len) {
                st.crowd_dropped += 1;
                st.crowd_dropped_total += 1;
                continue;
            }
            var v: [2]f32 = .{ 0, 0 };
            if (previous) |prev| {
                if (i < prev.len and frame_dt > 1e-6) {
                    const dx = @as(f64, p[0]) - finiteOr(prev[i][0], p[0]);
                    const dz = @as(f64, p[1]) - finiteOr(prev[i][1], p[1]);
                    const len = std.math.hypot(dx, dz);
                    const speed_scale = @as(f64, inv) / frame_dt;
                    const scale = if (len * speed_scale > crowd_max_speed) crowd_max_speed / len else speed_scale;
                    v = .{ @floatCast(dx * scale), @floatCast(dz * scale) };
                }
            }
            c.crowd_buf[c.crowd_count] = .{ .uv = u, .vel = v };
            c.crowd_count += 1;
        }
        const taken = c.crowd_count - first;
        if (taken == 0) return;
        c.crowd_batch[c.crowd_batch_count] = .{ .first = first, .count = taken, .radius = r, .strength = clampOr(strength, 0, 0, 1), .moving = moving };
        c.crowd_batch_count += 1;
        st.crowd_points += taken;
        st.crowd_points_total += taken;
        st.crowd_batches = c.crowd_batch_count;
    }
};

/// One crowd point as the instance-rate vertex buffer holds it (16 bytes): the point in the window's uv and its velocity in uv per second.
pub const CrowdPoint = extern struct { uv: [2]f32, vel: [2]f32 };

/// A run of points with its own radius (uv) and strength; `moving` ones also draw the velocity.
pub const CrowdBatch = struct { first: u32, count: u32, radius: f32, strength: f32, moving: bool };

comptime {
    std.debug.assert(@sizeOf(CrowdPoint) == 16);
}

/// The uniforms of one crowd draw (field-crowd.vert's `Quad`, field-crowd.frag's `Splat`).
pub const CrowdDraw = struct { quad: [4]f32, splat: [8]f32 };

/// The uniforms of batch `b` for the sim pass in progress: `velocity` selects the GB draw (else the R carve). The rates are per second
/// and the pass lasts `step.dt`, as the stamps' do. Pure, so a test can read it.
pub fn crowdDraw(core: *const Core, b: CrowdBatch, velocity: bool) CrowdDraw {
    const p = core.config.params;
    const inv = 1 / core.config.size;
    const px = 1 / @as(f32, @floatFromInt(core.config.resolution));
    const reach = p.push_reach * inv;
    const rate = if (velocity) p.inject_rate else p.carve_rate;
    const k = 1 - @exp(-rate * core.step.dt);
    return .{
        .quad = .{ if (velocity) 2 * b.radius + reach + px else 1.1 * b.radius + px, 0, 0, 0 },
        .splat = .{ if (velocity) 1 else 0, b.radius, b.strength * k * (if (velocity) @as(f32, 1) else p.crowd_carve_scale), px, p.drag, p.push_speed * inv, p.wave_speed * inv, reach },
    };
}

const CrowdSlot = struct {
    vertices: *sdl.SDL_GPUBuffer,
    upload: *sdl.SDL_GPUTransferBuffer,

    fn release(slot: CrowdSlot, device: *sdl.SDL_GPUDevice) void {
        sdl.SDL_ReleaseGPUTransferBuffer(device, slot.upload);
        sdl.SDL_ReleaseGPUBuffer(device, slot.vertices);
    }
};

const CrowdGpu = struct {
    slots: [host.gpu.Drawer.frame_slot_count]CrowdSlot,
    /// R only (carve), then GB only (velocity).
    pipes: [2]*sdl.SDL_GPUGraphicsPipeline,
};

/// The sim's fragment uniform (field-sim.frag).
const SimUniform = extern struct {
    a: [4]f32,
    b: [4]f32,
    c: [4]f32,
    d: [4]f32,
    rim: [4]f32,
    stamps: [max_stamps]Stamp,
    /// `tile_cols` and `tile_rows` as (low word, high word) in the x and y of a uvec4 each.
    tile_cols: [tile_count][4]u32,
    tile_rows: [tile_count][4]u32,
};

comptime {
    std.debug.assert(@sizeOf(SimUniform) == 80 + 48 * max_stamps + 2 * 16 * tile_count);
    // SDL GPU's uniform block section is 4096 bytes.
    std.debug.assert(@sizeOf(SimUniform) <= 4096);
    // The shader's array is three vec4 per stamp: it must be the stamp capacity times three.
    @setEvalBranchQuota(1_000_000);
    // The stamp masks are 64 bits (two words in the uniform).
    std.debug.assert(max_stamps <= 64);
    const source = @embedFile("../../shaders/env3d/field-sim.frag");
    for ([_][]const u8{
        std.fmt.comptimePrint("vec4 stamps[{d}];", .{max_stamps * 3}),
        std.fmt.comptimePrint("uvec4 tile_cols[{d}];", .{tile_count}),
        std.fmt.comptimePrint("uvec4 tile_rows[{d}];", .{tile_count}),
        std.fmt.comptimePrint("const int tile_count = {d};", .{tile_count}),
    }) |decl| {
        if (std.mem.indexOf(u8, source, decl) == null) @compileError("shaders/field-sim.frag must declare `" ++ decl ++ "`");
    }
}

const DebugUniform = extern struct { a: [4]f32 };

/// The uniform of sim pass `pass` of a step: the parameters in uv units and the stamps. The scroll and the reset belong to the
/// first pass (the later ones read the state it wrote). Pure, so a test can read it.
pub fn simUniform(core: *const Core, pass: u32) SimUniform {
    const p = core.config.params;
    const n: f32 = @floatFromInt(core.config.resolution);
    const inv = 1 / core.config.size;
    const rect = core.rect();
    var u: SimUniform = .{
        .a = .{ core.step.dt, p.refill, p.damping, p.diffusion },
        .b = .{ p.wave_speed * inv, p.vorticity * inv, p.carve_rate, p.inject_rate },
        .c = .{
            if (pass == 0) @as(f32, @floatFromInt(core.step.shift[0])) / n else 0,
            if (pass == 0) @as(f32, @floatFromInt(core.step.shift[1])) / n else 0,
            p.push_speed * inv,
            p.push_reach * inv,
        },
        .d = .{ 1 / n, @floatFromInt(core.count), p.drag, if (core.step.reset and pass == 0) 1 else 0 },
        .rim = if (p.rim_refill > 0) .{
            rect[0], rect[1], core.config.size, p.rim_refill * core.step.dt / core.texel,
        } else @splat(0),
        .stamps = undefined,
        .tile_cols = undefined,
        .tile_rows = undefined,
    };
    @memcpy(u.stamps[0..core.count], core.stamps[0..core.count]);
    var cols: [tile_count]u64 = undefined;
    var rows: [tile_count]u64 = undefined;
    core.tileMasks(&cols, &rows);
    for (&u.tile_cols, cols) |*out, mask| out.* = .{ @truncate(mask), @truncate(mask >> 32), 0, 0 };
    for (&u.tile_rows, rows) |*out, mask| out.* = .{ @truncate(mask), @truncate(mask >> 32), 0, 0 };
    return u;
}

/// The field on the GPU. Create it at a frame boundary (`init`), call `begin` once per frame before pushing stamps, put
/// `layer()` in the frame before the scene that reads it, and hand `modulation()` to `Fog3d`. It must not move after
/// `layer()` was taken (the frame holds its address). Once crowd data is staged, its drawer must stay at the same address.
pub const Field = struct {
    core: Core,
    device: dev.Device,
    state: [2]*sdl.SDL_GPUTexture,
    /// Which of `state` holds the last committed step; the next step writes the other one.
    cur: u1 = 0,
    debug: ?*sdl.SDL_GPUTexture = null,
    sampler: *sdl.SDL_GPUSampler,
    sim_pipe: *sdl.SDL_GPUGraphicsPipeline,
    debug_pipe: ?*sdl.SDL_GPUGraphicsPipeline = null,
    /// `begin` ran and the step has not been committed yet.
    pending: bool = false,
    /// `prepare` recorded every sim pass of the pending step; only such a step is committed.
    recorded: bool = false,
    /// The crowd splat's GPU objects (`Config.crowd_capacity` > 0); all made in `init` if available.
    crowd_gpu: ?CrowdGpu = null,
    /// The drawer whose fences protect the crowd buffers.
    /// Set by the first `reserveFrame` that stages a crowd step and kept until `deinit`: any other drawer fails with
    /// `EffectUnavailable` for good. A Field has no unbind, so moving it to a new drawer means re-creating it.
    crowd_drawer: ?host.gpu.DrawerId = null,
    /// Set by `reserve` after staging the pending step, cleared by `finish`.
    crowd_staged: ?usize = null,
    allocator: std.mem.Allocator,

    /// Creates the textures (cleared to rest) and the pipelines. Frame boundary only (`error.FieldCreatedWhileComposing`); a
    /// headless drawer has no GPU (`error.Headless`: use `Core`). `error.FieldUnsupported` when the device cannot render to
    /// and sample RGBA16F.
    pub fn init(allocator: std.mem.Allocator, drawer: *const host.gpu.Drawer, config: Config) !Field {
        if (dev.Guard.composing()) return error.FieldCreatedWhileComposing;
        if (drawer.headless) return error.Headless;
        const device = drawer.device;
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        const usage = sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER;
        if (!sdl.SDL_GPUTextureSupportsFormat(device.handle, state_format, sdl.SDL_GPU_TEXTURETYPE_2D, usage)) return error.FieldUnsupported;
        var core = Core.init(config);
        const n = core.config.resolution;
        const t0 = try device.image(n, n, 1, state_format, usage, false);
        errdefer sdl.SDL_ReleaseGPUTexture(device.handle, t0);
        const t1 = try device.image(n, n, 1, state_format, usage, false);
        errdefer sdl.SDL_ReleaseGPUTexture(device.handle, t1);
        var debug: ?*sdl.SDL_GPUTexture = null;
        if (core.config.debug_view) debug = try device.image(n, n, 1, dev.rgba, usage, false);
        errdefer if (debug) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
        const sampler = sdl.SDL_CreateGPUSampler(device.handle, &.{
            .min_filter = sdl.SDL_GPU_FILTER_LINEAR,
            .mag_filter = sdl.SDL_GPU_FILTER_LINEAR,
            .mipmap_mode = sdl.SDL_GPU_SAMPLERMIPMAPMODE_NEAREST,
            .address_mode_u = sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
            .address_mode_v = sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
            .address_mode_w = sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
        }) orelse return error.FieldSampler;
        errdefer sdl.SDL_ReleaseGPUSampler(device.handle, sampler);
        dev.Guard.pipelineCreation();
        const vs = try pipeline.shader(device, host.shaders.post_vertex, sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 0, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
        const sim_fs = try pipeline.shader(device, shaders.field_sim, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, sim_fs);
        const sim_pipe = try fullscreen(device, vs, sim_fs, state_format);
        errdefer sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, sim_pipe);
        var debug_pipe: ?*sdl.SDL_GPUGraphicsPipeline = null;
        // A failed crowd buffer or pipeline disables the crowd splat. Regular field stamps still work.
        var splat: ?CrowdGpu = null;
        if (core.config.crowd_capacity > 0) {
            splat = makeCrowd(device, core.config.crowd_capacity) catch null;
            if (splat) |g| core.allocCrowd(allocator) catch {
                releaseCrowd(device.handle, g);
                splat = null;
            };
            if (splat == null) core.stats.crowd_failed += 1;
        }
        errdefer if (splat) |g| releaseCrowd(device.handle, g);
        errdefer core.freeCrowd(allocator);
        if (debug != null) {
            const fs = try pipeline.shader(device, shaders.field_debug, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 1, 0);
            defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
            debug_pipe = try fullscreen(device, vs, fs, dev.rgba);
        }
        errdefer if (debug_pipe) |p| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, p);
        // Both states start at rest (fresh images are undefined).
        const cmd = try device.command();
        for ([_]?*sdl.SDL_GPUTexture{ t0, t1, debug }) |maybe| {
            const t = maybe orelse continue;
            const pass = sdl.SDL_BeginGPURenderPass(cmd, &.{
                .texture = t,
                .load_op = sdl.SDL_GPU_LOADOP_CLEAR,
                .store_op = sdl.SDL_GPU_STOREOP_STORE,
                .clear_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            }, 1, null) orelse {
                _ = sdl.SDL_CancelGPUCommandBuffer(cmd);
                return error.GpuRenderPass;
            };
            sdl.SDL_EndGPURenderPass(pass);
        }
        if (!device.submit(cmd)) return error.GpuSubmit;
        var bytes = 2 * dev.textureBytes(n, n, 1, 1, state_format);
        if (debug != null) bytes += dev.textureBytes(n, n, 1, 1, dev.rgba);
        if (splat) |g| bytes += 2 * g.slots.len * @as(u64, core.config.crowd_capacity) * @sizeOf(CrowdPoint);
        core.stats.bytes = bytes;
        return .{ .core = core, .device = device, .state = .{ t0, t1 }, .debug = debug, .sampler = sampler, .sim_pipe = sim_pipe, .debug_pipe = debug_pipe, .crowd_gpu = splat, .allocator = allocator };
    }

    /// Frees the GPU objects. Wait for the drawer first (`Drawer.wait`): frames in flight may still read the textures.
    pub fn deinit(f: *Field) void {
        const h = f.device.handle;
        if (f.crowd_gpu) |g| releaseCrowd(h, g);
        f.core.freeCrowd(f.allocator);
        if (f.debug_pipe) |p| sdl.SDL_ReleaseGPUGraphicsPipeline(h, p);
        sdl.SDL_ReleaseGPUGraphicsPipeline(h, f.sim_pipe);
        sdl.SDL_ReleaseGPUSampler(h, f.sampler);
        if (f.debug) |t| sdl.SDL_ReleaseGPUTexture(h, t);
        for (f.state) |t| sdl.SDL_ReleaseGPUTexture(h, t);
        f.* = undefined;
    }

    /// The crowd splat's per-slot buffers and two blending pipelines. Frame boundary only.
    fn makeCrowd(device: dev.Device, capacity: u32) !CrowdGpu {
        const bytes = capacity * @sizeOf(CrowdPoint);
        var slots: [host.gpu.Drawer.frame_slot_count]CrowdSlot = undefined;
        var made: usize = 0;
        errdefer for (slots[0..made]) |slot| slot.release(device.handle);
        for (&slots) |*slot| {
            const vertices = try device.buffer(sdl.SDL_GPU_BUFFERUSAGE_VERTEX, bytes);
            errdefer sdl.SDL_ReleaseGPUBuffer(device.handle, vertices);
            slot.* = .{ .vertices = vertices, .upload = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, bytes) };
            made += 1;
        }
        dev.Guard.pipelineCreation();
        const vs = try pipeline.shader(device, shaders.field_crowd_vertex, sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, vs);
        const fs = try pipeline.shader(device, shaders.field_crowd, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, 0, 1, 0);
        defer sdl.SDL_ReleaseGPUShader(device.handle, fs);
        const carve = try crowdPipeline(device, vs, fs, sdl.SDL_GPU_COLORCOMPONENT_R);
        errdefer sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, carve);
        const velocity = try crowdPipeline(device, vs, fs, sdl.SDL_GPU_COLORCOMPONENT_G | sdl.SDL_GPU_COLORCOMPONENT_B);
        return .{ .slots = slots, .pipes = .{ carve, velocity } };
    }

    fn releaseCrowd(h: *sdl.SDL_GPUDevice, g: CrowdGpu) void {
        for (g.pipes) |p| sdl.SDL_ReleaseGPUGraphicsPipeline(h, p);
        for (g.slots) |slot| slot.release(h);
    }

    /// Instanced quads (a triangle strip) into the state format, blended by the shader's alpha (src * a + dst * (1 - a)) into the channels of
    /// `mask` only: the alpha channel is never written (rain reserves it), and the blend alpha is shared by the channels, hence one pipeline each.
    fn crowdPipeline(device: dev.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, mask: u32) !*sdl.SDL_GPUGraphicsPipeline {
        const color = [_]sdl.SDL_GPUColorTargetDescription{.{ .format = state_format, .blend_state = .{
            .enable_blend = true,
            .src_color_blendfactor = sdl.SDL_GPU_BLENDFACTOR_SRC_ALPHA,
            .dst_color_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            .color_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
            .src_alpha_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ONE,
            .dst_alpha_blendfactor = sdl.SDL_GPU_BLENDFACTOR_ZERO,
            .alpha_blend_op = sdl.SDL_GPU_BLENDOP_ADD,
            .enable_color_write_mask = true,
            .color_write_mask = @intCast(mask),
        } }};
        const buffers = [_]sdl.SDL_GPUVertexBufferDescription{.{ .slot = 0, .pitch = @sizeOf(CrowdPoint), .input_rate = sdl.SDL_GPU_VERTEXINPUTRATE_INSTANCE, .instance_step_rate = 0 }};
        const attributes = [_]sdl.SDL_GPUVertexAttribute{.{ .location = 0, .buffer_slot = 0, .format = sdl.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT4, .offset = 0 }};
        return sdl.SDL_CreateGPUGraphicsPipeline(device.handle, &.{
            .vertex_shader = vs,
            .fragment_shader = fs,
            .vertex_input_state = .{
                .vertex_buffer_descriptions = &buffers,
                .num_vertex_buffers = buffers.len,
                .vertex_attributes = &attributes,
                .num_vertex_attributes = attributes.len,
            },
            .primitive_type = sdl.SDL_GPU_PRIMITIVETYPE_TRIANGLESTRIP,
            .rasterizer_state = .{ .cull_mode = sdl.SDL_GPU_CULLMODE_NONE, .enable_depth_clip = true },
            .target_info = .{ .color_target_descriptions = &color, .num_color_targets = color.len },
        }) orelse error.PipelineCreation;
    }

    fn fullscreen(device: dev.Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, format: sdl.SDL_GPUTextureFormat) !*sdl.SDL_GPUGraphicsPipeline {
        const color = [_]sdl.SDL_GPUColorTargetDescription{.{ .format = format }};
        return sdl.SDL_CreateGPUGraphicsPipeline(device.handle, &.{
            .vertex_shader = vs,
            .fragment_shader = fs,
            .primitive_type = sdl.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST,
            .rasterizer_state = .{ .cull_mode = sdl.SDL_GPU_CULLMODE_NONE, .enable_depth_clip = true },
            .target_info = .{ .color_target_descriptions = &color, .num_color_targets = color.len },
        }) orelse error.PipelineCreation;
    }

    /// Starts this frame's step: the window follows `center` (world x, z; snapped to whole texels) and `dt` is the frame's
    /// seconds. Call it once per frame that carries `layer()`, before any stamp.
    pub fn begin(f: *Field, center: [2]f32, dt: f32) void {
        f.core.begin(center, dt);
        f.pending = true;
        f.recorded = false;
    }

    pub fn capsule(f: *Field, k: Capsule) void {
        f.core.capsule(k);
    }

    pub fn disc(f: *Field, k: Disc) void {
        f.core.disc(k);
    }

    pub fn burst(f: *Field, k: Burst) void {
        f.core.burst(k);
    }

    /// A landing poof (`Core.poofBurst`): the Godot reference's ring plus a puff of fog piled at its rim. `radius` is the body's, `impact` the
    /// landing speed in metres per second.
    pub fn poof(f: *Field, center: [2]f32, radius: f32, impact: f32) void {
        f.core.poof(center, radius, impact);
    }

    /// A batch of standing points beyond the 64 stamps (`Core.crowd`): each carves a disc of `radius` metres. Call after `begin`; up to
    /// `max_crowd_batches` a frame, `Config.crowd_capacity` points in all. Counted in `stats()` (`crowd_points`, `crowd_culled`, `crowd_dropped`).
    pub fn crowd(f: *Field, positions: []const [2]f32, radius: f32, strength: f32) void {
        f.core.crowd(positions, radius, strength);
    }

    /// As `crowd`, with each point's position a frame ago: the points also stir the flow (`Core.crowdMoving`).
    pub fn crowdMoving(f: *Field, positions: []const [2]f32, previous: []const [2]f32, radius: f32, strength: f32) void {
        f.core.crowdMoving(positions, previous, radius, strength);
    }

    /// The next step starts from rest.
    pub fn reset(f: *Field) void {
        f.core.reset();
    }

    pub fn stats(f: *const Field) Stats {
        return f.core.stats;
    }

    /// The window this frame's step covers `[min x, min z, max x, max z]`: u runs along x and v along z, the top row is
    /// the smallest z.
    pub fn rect(f: *const Field) [4]f32 {
        return f.core.rect();
    }

    /// The window's side in metres; velocity in the texture is in uv per second, so metres per second are `size` times it.
    pub fn size(f: *const Field) f32 {
        return f.core.config.size;
    }

    /// The state the frame's step writes (and the one a consumer in the same frame reads): RGBA16F, R carved, GB velocity in
    /// uv/s, A reserved (0). The handle may change every frame (ping-pong, once per sim pass: with an even number of passes it stays): take it again each frame, after `begin`.
    pub fn texture(f: *const Field) Texture {
        const n = f.core.config.resolution;
        // Between `begin` and the frame's submit the passes end in the state `substeps` flips away; after it that one is the newest.
        const i: usize = if (f.pending) (f.cur +% @as(u1, @truncate(f.core.step.substeps))) else f.cur;
        return .{ .handle = f.state[i], .width = n, .height = n, .owner = f.device.handle };
    }

    /// The fog hook: `Fog3d.modulation = field.modulation()`. The density is 1 - carved; outside the window the fog is untouched.
    pub fn modulation(f: *const Field) host.gpu.FogModulation3d {
        return .{ .texture = f.texture(), .rect = f.rect(), .outside = 1, .carved = true };
    }

    /// The data view of this frame's state (`Config.debug_view`): RGBA8, R carved, G piled (times 4), B speed (1 at 2 m/s),
    /// drawn after the step. Draw it as a sprite.
    pub fn debugTexture(f: *const Field) ?Texture {
        const t = f.debug orelse return null;
        const n = f.core.config.resolution;
        return .{ .handle = t, .width = n, .height = n, .owner = f.device.handle };
    }

    /// The frame layer that steps the field: put it in `Frame.layers` before the scene that reads the texture. A frame that
    /// is not submitted does not step it (the next `begin` scrolls from the last step that ran).
    pub fn layer(f: *Field) host.gpu.Layer {
        return .{ .external = .{ .owner = f, .layer = 0, .vtable = &vtable } };
    }

    const vtable: host.gpu.ExternalLayer.VTable = .{
        .reserve = reserveFn,
        .reserve_frame = reserveFrame,
        .prepare = prepareFn,
        .finish = finishFn,
        .draw = drawFn,
    };

    fn reserveFn(_: *anyopaque) host.gpu.hook.Error!void {}

    fn reserveFrame(owner: *anyopaque, frame: host.gpu.ExternalLayer.ReserveFrame) host.gpu.hook.Error!void {
        const f: *Field = @ptrCast(@alignCast(owner));
        const frame_slot = frame.slot;
        f.crowd_staged = null;
        if (frame.device != f.device.handle) return error.EffectUnavailable;
        const g = if (f.crowd_gpu) |*g| g else return;
        if (!f.pending or f.core.crowd_count == 0 or f.core.step.dt <= 0) return;
        if (f.crowd_drawer) |bound| {
            if (bound != frame.drawer_id) return error.EffectUnavailable;
        }
        f.crowd_drawer = frame.drawer_id;
        const upload = g.slots[frame_slot].upload;
        const h = f.device.handle;
        // The slot's fence has been waited. Stage once even if warm-up records this step several times.
        const raw = sdl.SDL_MapGPUTransferBuffer(h, upload, false) orelse {
            f.core.stats.crowd_failed += 1;
            return;
        };
        const bytes = std.mem.sliceAsBytes(f.core.crowd_buf[0..f.core.crowd_count]);
        @memcpy(@as([*]u8, @ptrCast(raw))[0..bytes.len], bytes);
        sdl.SDL_UnmapGPUTransferBuffer(h, upload);
        f.crowd_staged = frame_slot;
    }

    fn drawFn(_: *anyopaque, _: *sdl.SDL_GPUCommandBuffer, _: *sdl.SDL_GPURenderPass, _: u5, _: sdl.SDL_GPUTextureFormat) host.gpu.hook.Error!u32 {
        return 0;
    }

    fn prepareFn(owner: *anyopaque, cmd: *sdl.SDL_GPUCommandBuffer, _: u32) host.gpu.hook.Error!void {
        const f: *Field = @ptrCast(@alignCast(owner));
        if (!f.pending) return;
        const crowd_slot = if (f.crowd_staged) |slot| &f.crowd_gpu.?.slots[slot] else null;
        const drawn = if (crowd_slot) |slot| f.uploadCrowd(cmd, slot.*) else false;
        var at = f.cur;
        for (0..f.core.step.substeps) |pass| {
            const uniform = simUniform(&f.core, @intCast(pass));
            const next = at +% 1;
            // The crowd lands on the pass's own output, with that pass's dt, before the next pass reads it: in the same render pass, so
            // a tiler keeps the texture in tile memory between the sim's draw and the discs.
            const with_crowd: ?Crowd = if (drawn) .{ .field = f, .vertices = crowd_slot.?.vertices } else null;
            if (!stepPass(cmd, f.state[next], f.sim_pipe, f.state[at], f.sampler, &uniform, @sizeOf(SimUniform), with_crowd)) {
                // Pass 0 writes the other texture; pass 1 writes `state[cur]`, the committed one. A failure at pass 2 or later has
                // therefore damaged it (a failure at pass 1 means only pass 0 ran), so the field starts from rest next time.
                if (pass >= 2) f.core.force_reset = true;
                return error.GpuCommand;
            }
            at = next;
        }
        f.recorded = true;
        if (f.debug) |t| {
            const du: DebugUniform = .{ .a = .{ f.core.config.size, 0, 0, 0 } };
            _ = stepPass(cmd, t, f.debug_pipe.?, f.state[at], f.sampler, &du, @sizeOf(DebugUniform), null);
        }
    }

    /// Copies the staged points into the same fenced slot's instance buffer before the sim passes.
    fn uploadCrowd(f: *Field, cmd: *sdl.SDL_GPUCommandBuffer, slot: CrowdSlot) bool {
        const timing = host.gpu.gpu_timing.scope(cmd, .field_upload);
        defer timing.end();
        const copy = sdl.SDL_BeginGPUCopyPass(cmd) orelse {
            f.core.stats.crowd_failed += 1;
            return false;
        };
        const byte_count = f.core.crowd_count * @sizeOf(CrowdPoint);
        sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = slot.upload }, &.{ .buffer = slot.vertices, .size = byte_count }, false);
        sdl.SDL_EndGPUCopyPass(copy);
        return true;
    }

    const Crowd = struct { field: *Field, vertices: *sdl.SDL_GPUBuffer };

    /// The crowd's discs over the sim's output in the open pass `rp`: per batch one instanced draw of the carve (R) and, for a moving
    /// batch, one of the velocity (GB).
    fn crowdDraws(f: *Field, cmd: *sdl.SDL_GPUCommandBuffer, rp: *sdl.SDL_GPURenderPass, vertices: *sdl.SDL_GPUBuffer) void {
        const pipes = f.crowd_gpu.?.pipes;
        for (f.core.crowd_batch[0..f.core.crowd_batch_count]) |b| {
            for ([2]bool{ false, true }) |velocity| {
                if (velocity and !b.moving) continue;
                const d = crowdDraw(&f.core, b, velocity);
                sdl.SDL_BindGPUGraphicsPipeline(rp, pipes[@intFromBool(velocity)]);
                sdl.SDL_BindGPUVertexBuffers(rp, 0, &[1]sdl.SDL_GPUBufferBinding{.{ .buffer = vertices, .offset = b.first * @sizeOf(CrowdPoint) }}, 1);
                sdl.SDL_PushGPUVertexUniformData(cmd, 0, &d.quad, @sizeOf(@TypeOf(d.quad)));
                sdl.SDL_PushGPUFragmentUniformData(cmd, 0, &d.splat, @sizeOf(@TypeOf(d.splat)));
                sdl.SDL_DrawGPUPrimitives(rp, 4, b.count, 0, 0);
            }
        }
    }

    fn finishFn(owner: *anyopaque, submitted: bool) void {
        const f: *Field = @ptrCast(@alignCast(owner));
        f.crowd_staged = null;
        if (!f.pending) return;
        f.pending = false;
        const recorded = f.recorded;
        f.recorded = false;
        // A step that was not recorded (an earlier owner's prepare failed, a pass could not begin) or not submitted never ran.
        if (!submitted or !recorded) return;
        f.cur +%= @as(u1, @truncate(f.core.step.substeps));
        f.core.commit();
    }

    /// One fullscreen triangle into `target`, reading `input`, then the crowd's discs over it in the same pass; false when the pass could not begin.
    fn stepPass(cmd: *sdl.SDL_GPUCommandBuffer, target: *sdl.SDL_GPUTexture, p: *sdl.SDL_GPUGraphicsPipeline, input: *sdl.SDL_GPUTexture, sampler: *sdl.SDL_GPUSampler, data: *const anyopaque, bytes: u32, discs: ?Crowd) bool {
        const timing = host.gpu.gpu_timing.scope(cmd, .field_sim);
        defer timing.end();
        const rp = sdl.SDL_BeginGPURenderPass(cmd, &.{
            .texture = target,
            .load_op = sdl.SDL_GPU_LOADOP_DONT_CARE,
            .store_op = sdl.SDL_GPU_STOREOP_STORE,
        }, 1, null) orelse return false;
        defer sdl.SDL_EndGPURenderPass(rp);
        sdl.SDL_BindGPUGraphicsPipeline(rp, p);
        sdl.SDL_BindGPUFragmentSamplers(rp, 0, &[1]sdl.SDL_GPUTextureSamplerBinding{.{ .texture = input, .sampler = sampler }}, 1);
        sdl.SDL_PushGPUFragmentUniformData(cmd, 0, data, bytes);
        sdl.SDL_DrawGPUPrimitives(rp, 3, 1, 0, 0);
        if (discs) |c| c.field.crowdDraws(cmd, rp, c.vertices);
        return true;
    }
};

test "the window snaps to whole texels and follows the centre" {
    var c = Core.init(.{ .size = 24, .resolution = 256 });
    const texel = 24.0 / 256.0;
    try std.testing.expectApproxEqAbs(@as(f32, texel), c.texel, 1e-7);
    // The centre is the window's middle, on a texel edge or in a texel.
    const o = c.originFor(.{ 0, 0 });
    try std.testing.expectEqual([2]i64{ -128, -128 }, o);
    const r = c.rectOf(o);
    try std.testing.expectApproxEqAbs(@as(f32, -12), r[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 12), r[2], 1e-5);
    // A move under a texel keeps the window; one texel and a bit moves it by one; negative coordinates floor.
    try std.testing.expectEqual(o, c.originFor(.{ 0.9 * texel, -0.0 }));
    try std.testing.expectEqual([2]i64{ -127, -128 }, c.originFor(.{ 1.01 * texel, 0 }));
    try std.testing.expectEqual([2]i64{ -129, -128 }, c.originFor(.{ -0.01 * texel, 0 }));
    // The rect is always a whole number of texels from the world's origin.
    const far = c.originFor(.{ 1234.567, -987.65 });
    const fr = c.rectOf(far);
    const k = @as(f64, fr[0]) / texel;
    try std.testing.expect(@abs(k - @round(k)) < 0.02);
    c.begin(.{ 0, 0 }, 1.0 / 60.0);
    try std.testing.expect(c.step.reset);
}

test "the scroll is the snapped move since the last committed step" {
    var c = Core.init(.{});
    c.begin(.{ 0, 0 }, 1.0 / 60.0);
    c.commit();
    // Still: no scroll and no reset.
    c.begin(.{ 0.01, 0 }, 1.0 / 60.0);
    try std.testing.expectEqual([2]i32{ 0, 0 }, c.step.shift);
    try std.testing.expect(!c.step.reset);
    // Three texels along x and two back along z.
    c.begin(.{ 3.2 * c.texel, -1.5 * c.texel }, 1.0 / 60.0);
    try std.testing.expectEqual([2]i32{ 3, -2 }, c.step.shift);
    // A step that did not run does not move the window it scrolls from.
    c.begin(.{ 3.2 * c.texel, -1.5 * c.texel }, 1.0 / 60.0);
    try std.testing.expectEqual([2]i32{ 3, -2 }, c.step.shift);
    c.commit();
    c.begin(.{ 3.2 * c.texel, -1.5 * c.texel }, 1.0 / 60.0);
    try std.testing.expectEqual([2]i32{ 0, 0 }, c.step.shift);
    // The uniform carries it in uv: texels over the resolution.
    c.begin(.{ 8.2 * c.texel, -1.5 * c.texel }, 1.0 / 60.0);
    const u = simUniform(&c, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0 / 256.0), u.c[0], 1e-7);
    // A move of a whole window or more is a reset; so is `reset()`.
    c.begin(.{ 100, 0 }, 1.0 / 60.0);
    try std.testing.expect(c.step.reset);
    c.commit();
    c.begin(.{ 100, 0 }, 1.0 / 60.0);
    try std.testing.expect(!c.step.reset);
    c.reset();
    c.begin(.{ 100, 0 }, 1.0 / 60.0);
    try std.testing.expect(c.step.reset);
    try std.testing.expectEqual(@as(f32, 1), simUniform(&c, 0).d[3]);
}

test "stamps pack in the window's uv with a derived velocity" {
    var c = Core.init(.{ .size = 24, .resolution = 256 });
    c.begin(.{ 0, 0 }, 0.5 / 60.0 * 2);
    // The window is -12 to 12; a capsule from (0, 0) to (1.2, 0) over 1/60 s moves at 72 m/s, which is 3 uv/s.
    c.capsule(.{ .from = .{ 0, 0 }, .to = .{ 1.2, 0 }, .radius = 1.2 });
    try std.testing.expectEqual(@as(u32, 1), c.count);
    const s = c.stamps[0];
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), s.from[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.55), s.to[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.05), s.radius, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), s.velocity[0], 1e-3);
    try std.testing.expectEqual(@as(f32, 0), s.kind);
    // An explicit velocity wins.
    c.capsule(.{ .from = .{ 0, 0 }, .to = .{ 1, 0 }, .velocity = .{ 2.4, -2.4 } });
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), c.stamps[1].velocity[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -0.1), c.stamps[1].velocity[1], 1e-6);
    c.disc(.{ .center = .{ 6, -6 }, .radius = 3, .softness = 0.25 });
    try std.testing.expectEqual(@as(f32, 1), c.stamps[2].kind);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), c.stamps[2].from[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), c.stamps[2].from[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), c.stamps[2].aux, 1e-6);
    // The uniform holds them in order, and the count.
    const u = simUniform(&c, 0);
    try std.testing.expectEqual(@as(f32, 3), u.d[1]);
    try std.testing.expectEqual(c.stamps[2].radius, u.stamps[2].radius);
}

test "stamps past the capacity are counted, not failed" {
    var c = Core.init(.{});
    c.begin(.{ 0, 0 }, 1.0 / 60.0);
    for (0..max_stamps + 10) |i| c.disc(.{ .center = .{ @as(f32, @floatFromInt(i % 20)) - 10, 0 } });
    try std.testing.expectEqual(@as(u32, max_stamps), c.count);
    try std.testing.expectEqual(@as(u32, 10), c.stats.dropped);
    try std.testing.expectEqual(@as(u64, 10), c.stats.dropped_total);
    // The next step starts empty again; the total keeps counting.
    c.begin(.{ 0, 0 }, 1.0 / 60.0);
    try std.testing.expectEqual(@as(u32, 0), c.count);
    try std.testing.expectEqual(@as(u32, 0), c.stats.dropped);
    try std.testing.expectEqual(@as(u64, 10), c.stats.dropped_total);
}

test "a texel's tile masks hold every stamp that reaches it" {
    // The shader's own rejection tests, per texel centre, against the masks of the texel's tile.
    for ([_]f32{ 0, 1.85 }) |rim| {
        var c = Core.init(.{ .size = 58, .resolution = 100, .params = .{ .rim_refill = rim } });
        c.begin(.{ 0, 0 }, 1.0 / 30.0);
        var seed: u32 = 12345;
        for (0..max_stamps) |i| {
            seed = seed *% 1664525 +% 1013904223;
            const x = @as(f32, @floatFromInt(seed >> 8 & 0xffff)) / 65536.0 * 70 - 35;
            seed = seed *% 1664525 +% 1013904223;
            const z = @as(f32, @floatFromInt(seed >> 8 & 0xffff)) / 65536.0 * 70 - 35;
            switch (i % 3) {
                0 => c.capsule(.{ .from = .{ x, z }, .to = .{ x + 1.5, z - 0.7 }, .radius = 0.4 + 0.05 * @as(f32, @floatFromInt(i % 5)) }),
                1 => c.disc(.{ .center = .{ x, z }, .radius = 1 + 0.1 * @as(f32, @floatFromInt(i % 7)) }),
                else => c.burst(.{ .center = .{ x, z }, .radius = 0.8, .reach = 2, .width = 0.6 }),
            }
        }
        try std.testing.expect(c.count > 30);
        const uniform = simUniform(&c, 0);
        const col = uniform.tile_cols;
        const row = uniform.tile_rows;
        const n: u32 = c.config.resolution;
        const px = 1 / @as(f32, @floatFromInt(n));
        const push = c.config.params.push_reach / c.config.size;
        var reached: u32 = 0;
        for (0..n) |j| {
            for (0..n) |k| {
                const u = [2]f32{ (@as(f32, @floatFromInt(k)) + 0.5) * px, (@as(f32, @floatFromInt(j)) + 0.5) * px };
                const mask = (@as(u64, col[@intFromFloat(u[0] * tile_count)][1]) << 32 | col[@intFromFloat(u[0] * tile_count)][0]) &
                    (@as(u64, row[@intFromFloat(u[1] * tile_count)][1]) << 32 | row[@intFromFloat(u[1] * tile_count)][0]);
                for (c.stamps[0..c.count], 0..) |st, i| {
                    const d = [2]f32{ u[0] - st.from[0], u[1] - st.from[1] };
                    const hit = switch (@as(u32, @intFromFloat(st.kind))) {
                        0 => blk: {
                            const reach = st.radius * 2 + push + px;
                            const lo = [2]f32{ @min(st.from[0], st.to[0]) - reach, @min(st.from[1], st.to[1]) - reach };
                            const hi = [2]f32{ @max(st.from[0], st.to[0]) + reach, @max(st.from[1], st.to[1]) + reach };
                            break :blk u[0] >= lo[0] and u[0] <= hi[0] and u[1] >= lo[1] and u[1] <= hi[1];
                        },
                        1 => d[0] * d[0] + d[1] * d[1] <= st.radius * st.radius,
                        else => blk: {
                            const outer = st.radius + (if (rim > 0) @as(f32, 4) else 3) * st.aux;
                            break :blk d[0] * d[0] + d[1] * d[1] <= outer * outer;
                        },
                    };
                    if (!hit) continue;
                    reached += 1;
                    try std.testing.expect(mask >> @intCast(i) & 1 == 1);
                }
            }
        }
        try std.testing.expect(reached > 1000);
    }
}

test "a stamp whose reach misses the window takes no slot" {
    var c = Core.init(.{ .size = 24 });
    c.begin(.{ 0, 0 }, 1.0 / 60.0);
    c.disc(.{ .center = .{ 40, 0 }, .radius = 2 });
    c.capsule(.{ .from = .{ -30, 0 }, .to = .{ -29, 0 }, .radius = 0.5 });
    c.burst(.{ .center = .{ 0, 60 }, .radius = 1, .reach = 3, .life = 1 });
    try std.testing.expectEqual(@as(u32, 0), c.count);
    try std.testing.expectEqual(@as(u32, 3), c.stats.culled);
    try std.testing.expectEqual(@as(u32, 0), c.stats.dropped);
    // The burst is still alive (the window may reach it); its ring is stamped once it is in range.
    try std.testing.expectEqual(@as(u32, 1), c.stats.bursts_live);
    // Just outside by less than the reach: kept (the shove reaches in); the middle and the edge of the window: kept.
    var k = Core.init(.{ .size = 24 });
    k.begin(.{ 0, 0 }, 1.0 / 60.0);
    k.disc(.{ .center = .{ 13, 0 }, .radius = 2 });
    k.disc(.{ .center = .{ 0, 0 }, .radius = 2 });
    k.capsule(.{ .from = .{ 12.5, 0 }, .to = .{ 13, 0 }, .radius = 0.5 });
    try std.testing.expectEqual(@as(u32, 3), k.count);
    try std.testing.expectEqual(@as(u32, 0), k.stats.culled);
}

test "a burst leaves a growing, fading ring until its life is over, aging only when committed" {
    var c = Core.init(.{ .size = 24 });
    c.begin(.{ 0, 0 }, 0.02);
    c.burst(.{ .center = .{ 0, 0 }, .radius = 1, .reach = 6, .life = 0.07, .strength = 0.8 });
    try std.testing.expectEqual(@as(u32, 1), c.count);
    try std.testing.expectEqual(@as(f32, 2), c.stamps[0].kind);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 24.0), c.stamps[0].radius, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), c.stamps[0].strength, 1e-6);
    var last_radius = c.stamps[0].radius;
    var last_strength: f32 = 0.8;
    c.commit();
    for (0..3) |_| {
        c.begin(.{ 0, 0 }, 0.02);
        try std.testing.expectEqual(@as(u32, 1), c.count);
        try std.testing.expect(c.stamps[0].radius > last_radius);
        try std.testing.expect(c.stamps[0].strength < last_strength);
        // A step that did not run (no commit) leaves the ring where it was.
        const again_radius = c.stamps[0].radius;
        c.begin(.{ 0, 0 }, 0.02);
        try std.testing.expectEqual(again_radius, c.stamps[0].radius);
        last_radius = c.stamps[0].radius;
        last_strength = c.stamps[0].strength;
        c.commit();
    }
    // 0.08 s have been lived: past its life, gone at the commit.
    try std.testing.expectEqual(@as(u32, 0), c.stats.bursts_live);
    c.begin(.{ 0, 0 }, 0.02);
    try std.testing.expectEqual(@as(u32, 0), c.count);
    // More bursts than the pool replace the oldest and say so.
    for (0..max_bursts + 3) |i| c.burst(.{ .center = .{ @floatFromInt(i), 0 }, .life = 5 });
    try std.testing.expectEqual(@as(u32, max_bursts), c.stats.bursts_live);
    try std.testing.expectEqual(@as(u64, 3), c.stats.bursts_replaced);
}

test "parameters that are not finite fall back to the defaults and the ranges hold" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const def: Params = .{};
    const p = (Params{ .refill = nan, .damping = inf, .wave_speed = -inf, .diffusion = 5, .vorticity = -3, .carve_rate = 1e9, .inject_rate = nan, .drag = 2, .push_speed = nan, .push_reach = inf }).sanitize();
    try std.testing.expectEqual(def.refill, p.refill);
    try std.testing.expectEqual(def.damping, p.damping);
    try std.testing.expectEqual(def.wave_speed, p.wave_speed);
    try std.testing.expectEqual(@as(f32, 1), p.diffusion);
    try std.testing.expectEqual(@as(f32, 0), p.vorticity);
    try std.testing.expectEqual(@as(f32, 200), p.carve_rate);
    try std.testing.expectEqual(def.inject_rate, p.inject_rate);
    try std.testing.expectEqual(@as(f32, 1), p.drag);
    try std.testing.expectEqual(def.push_speed, p.push_speed);
    try std.testing.expectEqual(def.push_reach, p.push_reach);
    try std.testing.expectEqual(@as(f32, 50), (Params{ .push_reach = 1e9 }).sanitize().push_reach);
    const c = (Config{ .size = nan, .resolution = 5 }).sanitize();
    try std.testing.expectEqual(@as(f32, 24), c.size);
    try std.testing.expectEqual(@as(u32, min_resolution), c.resolution);
    try std.testing.expectEqual(@as(u32, max_resolution), (Config{ .resolution = 1 << 20 }).sanitize().resolution);
    // A core never sees a non-finite centre, dt or stamp.
    var core = Core.init(.{ .params = .{ .wave_speed = nan } });
    core.begin(.{ nan, inf }, nan);
    try std.testing.expectEqual(@as(f32, 0), core.step.dt);
    try std.testing.expectEqual([2]i64{ -128, -128 }, core.step.origin);
    core.capsule(.{ .from = .{ nan, 0 }, .to = .{ inf, 0 }, .radius = nan, .strength = nan, .velocity = .{ nan, inf } });
    core.disc(.{ .center = .{ nan, nan }, .radius = inf });
    core.burst(.{ .center = .{ inf, 0 }, .life = nan, .reach = nan });
    for (core.stamps[0..core.count]) |s| {
        const floats: *const [12]f32 = @ptrCast(&s);
        for (floats) |v| try std.testing.expect(std.math.isFinite(v));
    }
    const u = simUniform(&core, 0);
    try std.testing.expect(std.math.isFinite(u.b[0]) and std.math.isFinite(u.c[2]));
}

test "a long frame is split into passes that keep real time" {
    var c = Core.init(.{ .size = 24, .resolution = 256 });
    const stable: f32 = 0.5 * (24.0 / 256.0) / 1.5;
    // A 60 fps frame fits one pass at 256 texels.
    c.begin(.{ 0, 0 }, 1.0 / 60.0);
    try std.testing.expectEqual(@as(u32, 1), c.step.substeps);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 60.0), c.step.dt, 1e-7);
    // 512 texels: the stable pass is 1/64 s, so a 1/30 s frame takes three and still lasts 1/30 s.
    var fine = Core.init(.{ .size = 24, .resolution = 512 });
    fine.begin(.{ 0, 0 }, 1.0 / 30.0);
    try std.testing.expectEqual(@as(u32, 3), fine.step.substeps);
    try std.testing.expect(fine.step.dt <= 0.5 * (24.0 / 512.0) / 1.5 + 1e-7);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 30.0), fine.step.dt * 3, 1e-6);
    // The passes are capped; only a hitch beyond the cap runs slower than real time, and no pass is above the stable step.
    c.begin(.{ 0, 0 }, 1.0);
    try std.testing.expectEqual(@as(u32, max_substeps), c.step.substeps);
    try std.testing.expect(c.step.dt <= stable + 1e-7);
    try std.testing.expectEqual(@as(f32, 1), c.step.frame_dt);
    // A negative or non-finite dt is no time at all, one pass that only scrolls.
    c.begin(.{ 0, 0 }, -1);
    try std.testing.expectEqual(@as(f32, 0), c.step.dt);
    try std.testing.expectEqual(@as(u32, 1), c.step.substeps);
    c.begin(.{ 0, 0 }, std.math.nan(f32));
    try std.testing.expectEqual(@as(f32, 0), c.step.frame_dt);
    // No wave at all: only the 1/30 s cap per pass.
    var still = Core.init(.{ .params = .{ .wave_speed = 0 } });
    still.begin(.{ 0, 0 }, 1.0 / 30.0);
    try std.testing.expectEqual(@as(u32, 1), still.step.substeps);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 30.0), still.step.dt, 1e-7);
    // The later passes carry neither the scroll nor the reset.
    var s2 = Core.init(.{ .size = 24, .resolution = 512 });
    s2.begin(.{ 0, 0 }, 1.0 / 30.0);
    s2.commit();
    s2.begin(.{ 3 * s2.texel, 0 }, 1.0 / 30.0);
    try std.testing.expect(simUniform(&s2, 0).c[0] > 0 and simUniform(&s2, 1).c[0] == 0);
    s2.reset();
    s2.begin(.{ 0, 0 }, 1.0 / 30.0);
    try std.testing.expect(simUniform(&s2, 0).d[3] == 1 and simUniform(&s2, 1).d[3] == 0);
}

test "a capsule's velocity is measured over the frame, not the clamped sim step" {
    var c = Core.init(.{ .size = 24, .resolution = 512 });
    // A 1/30 s frame; the walker covered 1 m: 30 m/s = 1.25 uv/s, whatever the number of passes.
    c.begin(.{ 0, 0 }, 1.0 / 30.0);
    c.capsule(.{ .from = .{ 0, 0 }, .to = .{ 1, 0 }, .radius = 0.5 });
    try std.testing.expectApproxEqAbs(@as(f32, 30.0 / 24.0), c.stamps[0].velocity[0], 1e-4);
    // Past the hitch cap the sim runs slow but the body's speed is still its distance over the frame.
    c.begin(.{ 0, 0 }, 0.5);
    c.capsule(.{ .from = .{ 0, 0 }, .to = .{ 1, 0 }, .radius = 0.5 });
    try std.testing.expectApproxEqAbs(@as(f32, 2.0 / 24.0), c.stamps[0].velocity[0], 1e-5);
}

test "the diffusion has a floor and radii have a minimum" {
    try std.testing.expectEqual(@as(f32, 0.05), (Params{ .diffusion = 0 }).sanitize().diffusion);
    var c = Core.init(.{});
    c.begin(.{ 0, 0 }, 1.0 / 60.0);
    c.disc(.{ .center = .{ 0, 0 }, .radius = 0, .softness = 0 });
    c.capsule(.{ .from = .{ 0, 0 }, .to = .{ 0, 0 }, .radius = 0 });
    try std.testing.expect(c.stamps[0].radius > 0 and c.stamps[1].radius > 0);
}

test "a crowd of any size is packed in uv, culled to the window, and what does not fit is counted" {
    const a = std.testing.allocator;
    var c = Core.init(.{ .size = 24, .resolution = 256, .crowd_capacity = 100 });
    defer c.freeCrowd(a);
    try c.allocCrowd(a);
    try std.testing.expect(c.stats.crowd_enabled);
    c.begin(.{ 0, 0 }, 1.0 / 60.0);
    // The window is -12 to 12. Three inside (the middle, near an edge, just outside by less than the radius), two culled, one invalid.
    const pts = [_][2]f32{ .{ 0, 0 }, .{ 11.5, -11.5 }, .{ 12.2, 0 }, .{ 20, 0 }, .{ 0, -30 }, .{ std.math.nan(f32), 0 } };
    c.crowd(&pts, 0.5, 0.8);
    try std.testing.expectEqual(@as(u32, 3), c.crowd_count);
    try std.testing.expectEqual(@as(u32, 3), c.stats.crowd_points);
    try std.testing.expectEqual(@as(u32, 2), c.stats.crowd_culled);
    try std.testing.expectEqual(@as(u32, 1), c.stats.crowd_invalid);
    try std.testing.expectEqual(@as(u32, 0), c.stats.crowd_dropped);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), c.crowd_buf[0].uv[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), c.crowd_buf[0].uv[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 23.5 / 24.0), c.crowd_buf[1].uv[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5 / 24.0), c.crowd_buf[1].uv[1], 1e-5);
    try std.testing.expectEqual([2]f32{ 0, 0 }, c.crowd_buf[0].vel);
    try std.testing.expectEqual(@as(u32, 1), c.crowd_batch_count);
    const b = c.crowd_batch[0];
    try std.testing.expectEqual(@as(u32, 3), b.count);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5 / 24.0), b.radius, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), b.strength, 1e-6);
    try std.testing.expect(!b.moving);
    // Past the capacity: dropped and counted, the rest kept; four batches at most, a fifth is dropped whole.
    c.begin(.{ 0, 0 }, 1.0 / 60.0);
    var many: [60][2]f32 = undefined;
    for (&many, 0..) |*p, i| p.* = .{ @as(f32, @floatFromInt(i % 10)) - 5, @as(f32, @floatFromInt(i / 10)) - 3 };
    c.crowd(&many, 0.3, 1);
    c.crowd(&many, 0.3, 1);
    try std.testing.expectEqual(@as(u32, 100), c.crowd_count);
    try std.testing.expectEqual(@as(u32, 20), c.stats.crowd_dropped);
    try std.testing.expectEqual(@as(u64, 20), c.stats.crowd_dropped_total);
    try std.testing.expectEqual(@as(u32, 2), c.crowd_batch_count);
    try std.testing.expectEqual(@as(u32, 60), c.crowd_batch[1].first);
    try std.testing.expectEqual(@as(u32, 40), c.crowd_batch[1].count);
    // The next step starts empty; the totals keep counting.
    c.begin(.{ 0, 0 }, 1.0 / 60.0);
    try std.testing.expectEqual(@as(u32, 0), c.crowd_count);
    try std.testing.expectEqual(@as(u32, 0), c.stats.crowd_points);
    try std.testing.expectEqual(@as(u64, 103), c.stats.crowd_points_total);
    try std.testing.expectEqual(@as(u64, 20), c.stats.crowd_dropped_total);
    var full = Core.init(.{ .crowd_capacity = 1000 });
    defer full.freeCrowd(a);
    try full.allocCrowd(a);
    full.begin(.{ 0, 0 }, 1.0 / 60.0);
    for (0..max_crowd_batches + 1) |_| full.crowd(many[0..2], 0.3, 1);
    try std.testing.expectEqual(@as(u32, max_crowd_batches), full.crowd_batch_count);
    try std.testing.expectEqual(@as(u32, 2), full.stats.crowd_dropped);
    // No crowd configured: nothing is taken, every point in the window is dropped (and counted).
    var off = Core.init(.{});
    off.begin(.{ 0, 0 }, 1.0 / 60.0);
    off.crowd(many[0..5], 0.3, 1);
    try std.testing.expectEqual(@as(u32, 0), off.crowd_count);
    try std.testing.expectEqual(@as(u32, 5), off.stats.crowd_dropped);
    try std.testing.expect(!off.stats.crowd_enabled);
    // The capacity is bounded.
    try std.testing.expectEqual(@as(u32, max_crowd_capacity), (Config{ .crowd_capacity = 1 << 30 }).sanitize().crowd_capacity);
}

test "a moving crowd measures velocity over the frame, clamps it, and sanitizes non-finite input" {
    const a = std.testing.allocator;
    var c = Core.init(.{ .size = 24, .resolution = 256, .crowd_capacity = 16 });
    defer c.freeCrowd(a);
    try c.allocCrowd(a);
    const nan = std.math.nan(f32);
    c.begin(.{ 0, 0 }, 1.0 / 30.0);
    // 0.1 m in 1/30 s is 3 m/s = 0.125 uv/s; the second point runs 5 m (150 m/s) and is clamped below the sim's 0.5 uv/s; the third and
    // fourth have no usable previous position (no motion); the last is not finite (invalid).
    const pos = [_][2]f32{ .{ 1, 0 }, .{ 5, 0 }, .{ 2, 2 }, .{ 3, 3 }, .{ nan, 0 } };
    const prev = [_][2]f32{ .{ 0.9, 0 }, .{ 0, 0 }, .{ nan, 2 }, .{ 3, 3 }, .{ 0, 0 } };
    c.crowdMoving(&pos, &prev, 0.4, 1);
    try std.testing.expectEqual(@as(u32, 4), c.crowd_count);
    try std.testing.expectEqual(@as(u32, 1), c.stats.crowd_invalid);
    try std.testing.expect(c.crowd_batch[0].moving);
    try std.testing.expectApproxEqAbs(@as(f32, 0.125), c.crowd_buf[0].vel[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.45), c.crowd_buf[1].vel[0], 1e-5);
    try std.testing.expectEqual([2]f32{ 0, 0 }, c.crowd_buf[2].vel);
    try std.testing.expectEqual([2]f32{ 0, 0 }, c.crowd_buf[3].vel);
    c.begin(.{ 0, 0 }, 1.0 / 60.0);
    c.crowdMoving(&.{.{ 0, 0 }}, &.{.{ -3e38, -3e38 }}, 0.4, 1);
    const huge = c.crowd_buf[0].vel;
    try std.testing.expect(huge[0] > 0 and huge[1] > 0);
    try std.testing.expectApproxEqAbs(crowd_max_speed, std.math.hypot(huge[0], huge[1]), 1e-6);
    // A short previous array leaves the rest still; a zero frame dt is no motion at all.
    c.begin(.{ 0, 0 }, 1.0 / 30.0);
    c.crowdMoving(pos[0..2], prev[0..1], 0.4, 1);
    try std.testing.expectEqual([2]f32{ 0, 0 }, c.crowd_buf[1].vel);
    c.begin(.{ 0, 0 }, nan);
    c.crowdMoving(pos[0..2], prev[0..2], 0.4, 1);
    try std.testing.expectEqual([2]f32{ 0, 0 }, c.crowd_buf[0].vel);
    // Non-finite radius and strength fall back; everything handed to the GPU is finite.
    c.begin(.{ 0, 0 }, 1.0 / 60.0);
    c.crowd(pos[0..1], nan, nan);
    c.crowdMoving(pos[0..1], prev[0..1], std.math.inf(f32), -3);
    for (c.crowd_batch[0..c.crowd_batch_count]) |b| {
        try std.testing.expect(std.math.isFinite(b.radius) and b.radius > 0);
        try std.testing.expect(b.strength >= 0 and b.strength <= 1);
        for ([2]bool{ false, true }) |velocity| {
            const d = crowdDraw(&c, b, velocity);
            for (d.quad) |v| try std.testing.expect(std.math.isFinite(v));
            for (d.splat) |v| try std.testing.expect(std.math.isFinite(v));
        }
    }
    for (c.crowd_buf[0..c.crowd_count]) |p| {
        for (p.uv ++ p.vel) |v| try std.testing.expect(std.math.isFinite(v));
    }
}

test "a crowd draw's rates are per second of the pass, and the velocity draw reaches further" {
    var c = Core.init(.{ .size = 24, .resolution = 256, .params = .{ .carve_rate = 10, .inject_rate = 5, .drag = 0.5, .push_speed = 0.48 } });
    c.begin(.{ 0, 0 }, 1.0 / 60.0);
    const b: CrowdBatch = .{ .first = 0, .count = 1, .radius = 0.02, .strength = 0.5, .moving = true };
    const carve = crowdDraw(&c, b, false);
    const vel = crowdDraw(&c, b, true);
    try std.testing.expectEqual(@as(f32, 0), carve.splat[0]);
    try std.testing.expectEqual(@as(f32, 1), vel.splat[0]);
    try std.testing.expectApproxEqAbs(0.5 * (1 - @exp(@as(f32, -10) / 60)), carve.splat[2], 1e-6);
    try std.testing.expectApproxEqAbs(0.5 * (1 - @exp(@as(f32, -5) / 60)), vel.splat[2], 1e-6);
    try std.testing.expect(vel.quad[0] > carve.quad[0]);
    try std.testing.expectEqual(@as(f32, 0.5), vel.splat[4]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.48 / 24.0), vel.splat[5], 1e-7);
    c.config.params.crowd_carve_scale = 0.25;
    var scaled_carve = carve;
    scaled_carve.splat[2] *= 0.25;
    try std.testing.expectEqualDeep(scaled_carve, crowdDraw(&c, b, false));
    try std.testing.expectEqualDeep(vel, crowdDraw(&c, b, true));
    // A pass of no time changes nothing.
    c.begin(.{ 0, 0 }, 0);
    try std.testing.expectEqual(@as(f32, 0), crowdDraw(&c, b, false).splat[2]);
}

test "a burst's pile is packed in the stamp and sanitized to 0..1" {
    var c = Core.init(.{ .size = 24 });
    c.begin(.{ 0, 0 }, 1.0 / 60.0);
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(Stamp));
    // No pile by default: the stamp's slot is 0, as before.
    c.burst(.{ .center = .{ 0, 0 }, .life = 1 });
    try std.testing.expectEqual(@as(f32, 0), c.stamps[0].pile);
    c.begin(.{ 0, 0 }, 1.0 / 60.0);
    c.reset();
    c.begin(.{ 0, 0 }, 1.0 / 60.0);
    c.burst(.{ .center = .{ 0, 0 }, .life = 1, .pile = 0.4 });
    try std.testing.expectEqual(@as(f32, 0.4), c.stamps[0].pile);
    // The floats of the third vec4 are kind-adjacent: aux, pile, push (the shader's s2.y, s2.z, s2.w).
    const floats: *const [12]f32 = @ptrCast(&c.stamps[0]);
    try std.testing.expectEqual(@as(f32, 0.4), floats[10]);
    try std.testing.expectEqual(@as(f32, 0.4), simUniform(&c, 0).stamps[0].pile);
    for ([_]struct { in: f32, out: f32 }{
        .{ .in = 7, .out = 1 },
        .{ .in = -1, .out = 0 },
        .{ .in = std.math.nan(f32), .out = 0 },
        .{ .in = std.math.inf(f32), .out = 0 },
    }) |t| {
        c.reset();
        c.begin(.{ 0, 0 }, 1.0 / 60.0);
        c.burst(.{ .center = .{ 0, 0 }, .life = 1, .pile = t.in });
        try std.testing.expectEqual(t.out, c.stamps[0].pile);
    }
    // The shader reads it where the packing puts it.
    const src = @embedFile("../../shaders/env3d/field-sim.frag");
    try std.testing.expect(std.mem.indexOf(u8, src, "s2.z > 0.0") != null);
}

test "a poof is the Godot landing ring with a puff of pile, and sanitizes its input" {
    const b = Core.poofBurst(.{ 1, 2 }, 0.6, 8);
    try std.testing.expectEqual([2]f32{ 1, 2 }, b.center);
    try std.testing.expectEqual(@as(f32, 0.6), b.radius);
    try std.testing.expectApproxEqAbs(@as(f32, 2.8), b.reach, 1e-6);
    try std.testing.expectEqual(@as(f32, 0.6), b.life);
    try std.testing.expectEqual(@as(f32, 1), b.strength);
    try std.testing.expectEqual(@as(f32, 3), b.speed);
    try std.testing.expect(b.pile > 0 and b.pile <= 1);
    // A soft landing keeps the floor of the strength, a hard one is capped at 12 m/s.
    try std.testing.expectEqual(@as(f32, 0.3), Core.poofBurst(.{ 0, 0 }, 0.5, 1).strength);
    try std.testing.expectApproxEqAbs(@as(f32, 12 * 0.35), Core.poofBurst(.{ 0, 0 }, 0.5, 100).reach, 1e-5);
    const nan = Core.poofBurst(.{ 0, 0 }, 0.5, std.math.nan(f32));
    try std.testing.expectEqual(@as(f32, 0), nan.reach);
    try std.testing.expect(std.math.isFinite(nan.pile));
    // Through the core: one ring, with the pile in its stamp, which grows like the ring does.
    var c = Core.init(.{ .size = 24 });
    c.begin(.{ 0, 0 }, 1.0 / 60.0);
    c.poof(.{ 0, 0 }, 0.6, 8);
    try std.testing.expectEqual(@as(u32, 1), c.count);
    try std.testing.expectEqual(@as(f32, 2), c.stamps[0].kind);
    try std.testing.expect(c.stamps[0].pile > 0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6 / 24.0), c.stamps[0].radius, 1e-6);
    try std.testing.expectEqual(@as(u32, 1), c.stats.bursts_live);
}
