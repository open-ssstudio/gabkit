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
/// Burst rings alive at once; a new burst past it replaces the oldest.
pub const max_bursts = 16;
/// The state's format: signed floats for the carved amount and the velocity, and a spare alpha for later channels.
pub const state_format = hdr_format;
/// The smallest radius of a stamp, metres: a zero one has no area to carve.
const min_radius: f32 = 0.02;
const min_resolution = 32;
const max_resolution = 1024;

/// What the sim does, in world units (metres and seconds). Non-finite values fall back to the defaults and the ranges below
/// apply (`sanitize`).
pub const Params = struct {
    /// How fast what is carved or piled relaxes to rest, per second (0 to 100; 0 keeps a hole for ever).
    refill: f32 = 0.6,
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
    /// How fast a moving capsule drags the flow to its velocity, per second (0 to 200).
    inject_rate: f32 = 6,
    /// How much of a capsule's velocity the flow takes, 0 to 1.
    drag: f32 = 0.6,
    /// The shove outward from a moving capsule, capped at this speed, metres per second (0 to 50).
    push_speed: f32 = 0.4,
    /// How far past its radius a capsule still moves the flow, metres (0 to 50).
    push_reach: f32 = 0.8,

    pub fn sanitize(p: Params) Params {
        const def: Params = .{};
        return .{
            .refill = clampOr(p.refill, def.refill, 0, 100),
            .damping = clampOr(p.damping, def.damping, 0, 100),
            .wave_speed = clampOr(p.wave_speed, def.wave_speed, 0, 50),
            .diffusion = clampOr(p.diffusion, def.diffusion, 0.05, 1),
            .vorticity = clampOr(p.vorticity, def.vorticity, 0, 50),
            .carve_rate = clampOr(p.carve_rate, def.carve_rate, 0, 200),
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

    pub fn sanitize(c: Config) Config {
        return .{
            .size = clampOr(c.size, 24, 1, 512),
            .resolution = std.math.clamp(c.resolution, min_resolution, max_resolution),
            .params = c.params.sanitize(),
            .debug_view = c.debug_view,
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
};

/// One stamp as the shader reads it: three vec4. Positions are in the window's uv, speeds in uv per second.
pub const Stamp = extern struct {
    from: [2]f32,
    to: [2]f32,
    radius: f32,
    strength: f32,
    velocity: [2]f32,
    /// 0 capsule, 1 disc, 2 ring.
    kind: f32,
    /// A disc's softness, a ring's width (uv).
    aux: f32,
    unused: f32 = 0,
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
    /// Sim passes of the last step (1 to `max_substeps`).
    substeps: u32 = 1,
    /// The window's last scroll in texels, and the live bursts.
    scroll: [2]i32 = .{ 0, 0 },
    bursts_live: u32 = 0,
    /// GPU bytes of the textures.
    bytes: u64 = 0,
};

fn finiteOr(v: f32, fallback: f32) f32 {
    return if (std.math.isFinite(v)) v else fallback;
}

fn clampOr(v: f32, fallback: f32, lo: f32, hi: f32) f32 {
    return std.math.clamp(finiteOr(v, fallback), lo, hi);
}

/// Sim passes a frame may take. A frame longer than `max_substeps * maxStep` (a hitch) is the only one that runs slower than real time.
pub const max_substeps = 4;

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
        const stable = maxStep(c.texel, c.config.params.wave_speed);
        const total = @min(frame_dt, stable * max_substeps);
        const passes: u32 = if (total <= 0) 1 else @min(max_substeps, @as(u32, @intFromFloat(@ceil(total / stable))));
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

    /// Whether a stamp's reach touches the window [0, 1]^2 (uv): the capsule's shove and the disc's and ring's rims included.
    fn reaches(c: *const Core, s: Stamp) bool {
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
            else => pad = s.radius + 3 * s.aux,
        }
        return hi[0] + pad >= 0 and lo[0] - pad <= 1 and hi[1] + pad >= 0 and lo[1] - pad <= 1;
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
            .kind = @floatFromInt(@intFromEnum(Kind.capsule)),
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
            .kind = @floatFromInt(@intFromEnum(Kind.disc)),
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
            .velocity = .{ 0, 0 },
            .kind = @floatFromInt(@intFromEnum(Kind.ring)),
            .aux = b.width * inv,
            .push = b.speed * inv,
        });
    }
};

/// The sim's fragment uniform (field-sim.frag).
const SimUniform = extern struct {
    a: [4]f32,
    b: [4]f32,
    c: [4]f32,
    d: [4]f32,
    stamps: [max_stamps]Stamp,
};

comptime {
    std.debug.assert(@sizeOf(SimUniform) == 64 + 48 * max_stamps);
    // SDL GPU's uniform block section is 4096 bytes.
    std.debug.assert(@sizeOf(SimUniform) <= 4096);
    // The shader's array is three vec4 per stamp: it must be the stamp capacity times three.
    @setEvalBranchQuota(1_000_000);
    const decl = std.fmt.comptimePrint("vec4 stamps[{d}];", .{max_stamps * 3});
    if (std.mem.indexOf(u8, @embedFile("../../shaders/env3d/field-sim.frag"), decl) == null) @compileError("shaders/field-sim.frag must declare `" ++ decl ++ "` for max_stamps");
}

const DebugUniform = extern struct { a: [4]f32 };

/// The uniform of sim pass `pass` of a step: the parameters in uv units and the stamps. The scroll and the reset belong to the
/// first pass (the later ones read the state it wrote). Pure, so a test can read it.
pub fn simUniform(core: *const Core, pass: u32) SimUniform {
    const p = core.config.params;
    const n: f32 = @floatFromInt(core.config.resolution);
    const inv = 1 / core.config.size;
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
        .stamps = undefined,
    };
    @memcpy(u.stamps[0..core.count], core.stamps[0..core.count]);
    return u;
}

/// The field on the GPU. Create it at a frame boundary (`init`), call `begin` once per frame before pushing stamps, put
/// `layer()` in the frame before the scene that reads it, and hand `modulation()` to `Fog3d`. It must not move after
/// `layer()` was taken (the frame holds its address).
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

    /// Creates the textures (cleared to rest) and the pipelines. Frame boundary only (`error.FieldCreatedWhileComposing`); a
    /// headless drawer has no GPU (`error.Headless`: use `Core`). `error.FieldUnsupported` when the device cannot render to
    /// and sample RGBA16F.
    pub fn init(drawer: *host.gpu.Drawer, config: Config) !Field {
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
        core.stats.bytes = bytes;
        return .{ .core = core, .device = device, .state = .{ t0, t1 }, .debug = debug, .sampler = sampler, .sim_pipe = sim_pipe, .debug_pipe = debug_pipe };
    }

    /// Frees the GPU objects. Wait for the drawer first (`Drawer.wait`): frames in flight may still read the textures.
    pub fn deinit(f: *Field) void {
        const h = f.device.handle;
        if (f.debug_pipe) |p| sdl.SDL_ReleaseGPUGraphicsPipeline(h, p);
        sdl.SDL_ReleaseGPUGraphicsPipeline(h, f.sim_pipe);
        sdl.SDL_ReleaseGPUSampler(h, f.sampler);
        if (f.debug) |t| sdl.SDL_ReleaseGPUTexture(h, t);
        for (f.state) |t| sdl.SDL_ReleaseGPUTexture(h, t);
        f.* = undefined;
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
        .prepare = prepareFn,
        .finish = finishFn,
        .draw = drawFn,
    };

    fn reserveFn(_: *anyopaque) anyerror!void {}

    fn drawFn(_: *anyopaque, _: *sdl.SDL_GPUCommandBuffer, _: *sdl.SDL_GPURenderPass, _: u5, _: sdl.SDL_GPUTextureFormat) anyerror!u32 {
        return 0;
    }

    fn prepareFn(owner: *anyopaque, cmd: *sdl.SDL_GPUCommandBuffer, _: u32) anyerror!void {
        const f: *Field = @ptrCast(@alignCast(owner));
        if (!f.pending) return;
        var at = f.cur;
        for (0..f.core.step.substeps) |pass| {
            const uniform = simUniform(&f.core, @intCast(pass));
            const next = at +% 1;
            if (!stepPass(cmd, f.state[next], f.sim_pipe, f.state[at], f.sampler, &uniform, @sizeOf(SimUniform))) {
                // Pass 0 writes the other texture; pass 1 writes `state[cur]`, the committed one. A failure at pass 2 or later has
                // therefore damaged it (a failure at pass 1 means only pass 0 ran), so the field starts from rest next time.
                if (pass >= 2) f.core.force_reset = true;
                return error.FieldPass;
            }
            at = next;
        }
        f.recorded = true;
        if (f.debug) |t| {
            const du: DebugUniform = .{ .a = .{ f.core.config.size, 0, 0, 0 } };
            _ = stepPass(cmd, t, f.debug_pipe.?, f.state[at], f.sampler, &du, @sizeOf(DebugUniform));
        }
    }

    fn finishFn(owner: *anyopaque, submitted: bool) void {
        const f: *Field = @ptrCast(@alignCast(owner));
        if (!f.pending) return;
        f.pending = false;
        const recorded = f.recorded;
        f.recorded = false;
        // A step that was not recorded (an earlier owner's prepare failed, a pass could not begin) or not submitted never ran.
        if (!submitted or !recorded) return;
        f.cur +%= @as(u1, @truncate(f.core.step.substeps));
        f.core.commit();
    }

    /// One fullscreen triangle into `target`, reading `input`; false when the pass could not begin.
    fn stepPass(cmd: *sdl.SDL_GPUCommandBuffer, target: *sdl.SDL_GPUTexture, p: *sdl.SDL_GPUGraphicsPipeline, input: *sdl.SDL_GPUTexture, sampler: *sdl.SDL_GPUSampler, data: *const anyopaque, bytes: u32) bool {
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
