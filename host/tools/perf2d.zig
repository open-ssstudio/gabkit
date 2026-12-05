//! The phone measurement for 2D post, 2D lights and shadow2d (GKIT-115.33): one portrait scene of a resss-sized load (a tile ground,
//! 250 moving sprites, glow sprites that feed the bloom, up to 48 moving point lights, 40 shadow-casting boxes) drawn at the phone's native
//! size under a fixed list of variants. Each variant gets a drawer of its own, 30 warm-up frames and 130 measured ones, and a row with the
//! frame's GPU time and every pass's median from the per-pass GPU timing (docs/host.md "GPU pass timing"). Every variant saves a PNG, so a
//! change that moves a pixel shows up as a different file.
//!
//! Desktop (`zig build perf2d-smoke -- [--mode all|N] [--out DIR]`): the same sequence on this machine's GPU without a window. The phone's
//! APK is built by `tests/perf2d` (application id `dev.gabkit.devrun`, an id the phone already has) and run by `tests/perf2d/run.sh`; the
//! mode is the system property `debug.gabkit.perf2d.mode`: `all` or a variant number.
const std = @import("std");
const builtin = @import("builtin");
const host = @import("gk_host");
const gpu = host.gpu;
const sdl = host.sdl;
const gpu_timing = gpu.gpu_timing;
const Shadow2d = gpu.shadow2d.Shadow2d;

pub const panic = host.crash.panic;

const android = builtin.abi.isAndroid();

comptime {
    if (android) host.app.Callbacks(Game).exportMobile();
}

extern "log" fn __android_log_write(priority: c_int, tag: [*:0]const u8, message: [*:0]const u8) c_int;
extern "c" fn __system_property_get(name: [*:0]const u8, value: [*]u8) c_int;

const tag = "GabKitPerf2d";
const end_marker = "PERF2D END";
const view_w = 720;
const view_h = 1600;
const warm_frames = 30;
const measure_frames = 130;
const tile = 40;
const cols = view_w / tile;
const rows = view_h / tile;
const sprite_count = 250;
const glow_count = 40;
const max_lights = 48;
const box_count = 40;

pub const Variant = struct {
    name: []const u8,
    /// Null: no `enablePost` at all.
    post: ?gpu.PostConfig = null,
    /// Null: no `enableLighting` at all.
    lights: ?gpu.LightConfig = null,
    light_count: u16 = 0,
    shadows: bool = false,
    bloom: bool = true,
    grade: bool = true,
    vignette: bool = true,
    tonemap: gpu.PostTonemap = .auto,
    moving: bool = true,
};

pub const variants = [_]Variant{
    .{ .name = "bare" },
    .{ .name = "post low", .post = .{ .quality = .low } },
    .{ .name = "post medium", .post = .{ .quality = .medium } },
    .{ .name = "post high", .post = .{ .quality = .high } },
    .{ .name = "post medium hdr", .post = .{ .quality = .medium, .hdr = true } },
    .{ .name = "post medium px360", .post = .{ .quality = .medium, .pixel_height = 360 } },
    .{ .name = "lights 24", .lights = .{ .quality = .medium }, .light_count = 24 },
    .{ .name = "lights 24 shadows", .lights = .{ .quality = .medium }, .light_count = 24, .shadows = true },
    .{ .name = "lights 48 shadows", .lights = .{ .quality = .medium }, .light_count = 48, .shadows = true },
    .{ .name = "post medium + lights 24 shadows", .post = .{ .quality = .medium }, .lights = .{ .quality = .medium }, .light_count = 24, .shadows = true },
    .{ .name = "post medium hdr + lights 24 shadows", .post = .{ .quality = .medium, .hdr = true }, .lights = .{ .quality = .medium }, .light_count = 24, .shadows = true },
    .{ .name = "post high + lights high 24 shadows", .post = .{ .quality = .high }, .lights = .{ .quality = .high }, .light_count = 24, .shadows = true },
    // Ablations: what each part of a pass costs.
    .{ .name = "post low plain", .post = .{ .quality = .low }, .grade = false, .vignette = false },
    .{ .name = "post low grade only", .post = .{ .quality = .low }, .vignette = false },
    .{ .name = "post low vignette only", .post = .{ .quality = .low }, .grade = false },
    .{ .name = "post medium mips 1", .post = .{ .quality = .medium, .bloom_mips = 1 } },
    .{ .name = "post medium mips 2", .post = .{ .quality = .medium, .bloom_mips = 2 } },
    .{ .name = "lights 0", .lights = .{ .quality = .medium }, .light_count = 0 },
    .{ .name = "lights 8", .lights = .{ .quality = .medium }, .light_count = 8 },
    .{ .name = "lights 8 shadows", .lights = .{ .quality = .medium }, .light_count = 8, .shadows = true },
    .{ .name = "lights 24 scale 0.25", .lights = .{ .quality = .medium, .scale = 0.25 }, .light_count = 24 },
    .{ .name = "post medium scale 0.5", .post = .{ .quality = .medium, .scale = 0.5 } },
    .{ .name = "post medium hdr tonemap none", .post = .{ .quality = .medium, .hdr = true }, .tonemap = .none },
    .{ .name = "post low hdr (falls back to ldr)", .post = .{ .quality = .low, .hdr = true } },
    .{ .name = "lights 8 shadows static", .lights = .{ .quality = .medium }, .light_count = 8, .shadows = true, .moving = false },
    .{ .name = "lights 24 shadows static", .lights = .{ .quality = .medium }, .light_count = 24, .shadows = true, .moving = false },
    .{ .name = "lights 24 static", .lights = .{ .quality = .medium }, .light_count = 24, .moving = false },
};

fn log(comptime fmt: []const u8, args: anytype) void {
    var buf: [1100]u8 = undefined;
    const text = std.mem.printSentinel(&buf, fmt, args, 0) catch blk: {
        buf[buf.len - 1] = 0;
        break :blk buf[0 .. buf.len - 1 :0];
    };
    if (android) {
        _ = __android_log_write(4, tag, text.ptr);
    } else {
        std.debug.print("{s}: {s}\n", .{ tag, text });
    }
}

fn wallNs() u64 {
    return sdl.SDL_GetTicksNS();
}

fn cpuNs() u64 {
    if (builtin.os.tag != .linux) return sdl.SDL_GetTicksNS();
    var time: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &time) != 0) return sdl.SDL_GetTicksNS();
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

fn percentile(samples: []u64, p: usize) u64 {
    if (samples.len == 0) return 0;
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    return samples[@min(samples.len - 1, samples.len * p / 100)];
}

fn hash(n: u32) u32 {
    var x = n *% 0x9E3779B1;
    x ^= x >> 15;
    x *%= 0x85EBCA6B;
    x ^= x >> 13;
    x *%= 0xC2B2AE35;
    x ^= x >> 16;
    return x;
}

fn unit01(n: u32) f32 {
    return @as(f32, @floatFromInt(hash(n) >> 8)) / 16777216.0;
}

fn rgba(r: u8, g: u8, b: u8, a: u8) host.ui.draw.Color {
    return .{ .r = r, .g = g, .b = b, .a = a };
}

// ---------------------------------------------------------------------------------------------------------------- the scene

const atlas_w = 128;
const atlas_h = 64;

/// A 128 x 64 atlas: four ground tiles on the top row, then a disc (premultiplied), a soft glow (premultiplied) and a ring.
fn atlas() [atlas_w * atlas_h * 4]u8 {
    @setEvalBranchQuota(200_000);
    var out: [atlas_w * atlas_h * 4]u8 = undefined;
    for (0..atlas_h) |y| for (0..atlas_w) |x| {
        var px: [4]u8 = .{ 0, 0, 0, 0 };
        if (y < 32) {
            const k = x / 32;
            const n: u32 = @intCast(hash(@intCast(x * 31 + y * 57 + k * 1009)) & 15);
            const base: u32 = 118 + 12 * @as(u32, @intCast(k));
            const edge: u32 = if (x % 32 == 0 or y % 32 == 0) 14 else 0;
            px = .{ @intCast(base + n - edge), @intCast(base + 10 + n - edge), @intCast(base + 18 + n - edge), 255 };
        } else {
            const cx: f32 = @as(f32, @floatFromInt(x % 32)) - 15.5;
            const cy: f32 = @as(f32, @floatFromInt(y - 32)) - 15.5;
            const d = @sqrt(cx * cx + cy * cy) / 16.0;
            switch (x / 32) {
                0 => if (d < 1) {
                    const shade = 1.0 - 0.45 * d;
                    px = .{ @intFromFloat(235 * shade), @intFromFloat(170 * shade), @intFromFloat(90 * shade), 255 };
                },
                1 => if (d < 1) {
                    const a = (1 - d) * (1 - d);
                    px = .{ @intFromFloat(255 * a), @intFromFloat(200 * a), @intFromFloat(120 * a), @intFromFloat(255 * a) };
                },
                2 => if (d < 1 and d > 0.6) {
                    px = .{ 200, 230, 255, 255 };
                },
                else => {},
            }
        }
        out[(y * atlas_w + x) * 4 ..][0..4].* = px;
    };
    return out;
}

/// 256 x 16: a mild warm grade (blue slices cooler, reds lifted).
fn lutPixels() [256 * 16 * 4]u8 {
    var out: [256 * 16 * 4]u8 = undefined;
    for (0..16) |g| for (0..256) |x| {
        const b = x / 16;
        const r = x % 16;
        const lift = struct {
            fn f(v: usize, k: f32) u8 {
                const t = @as(f32, @floatFromInt(v)) / 15.0;
                return @intFromFloat(255 * std.math.clamp(t * k + 0.02, 0, 1));
            }
        }.f;
        out[(g * 256 + x) * 4 ..][0..4].* = .{ lift(r, 1.05), lift(g, 1.0), lift(b, 0.92), 255 };
    };
    return out;
}

pub const Rig = struct {
    a: std.mem.Allocator,
    drawer: gpu.Drawer,
    target: gpu.Offscreen,
    texture: gpu.Texture,
    lut: gpu.Texture,
    shadows: *Shadow2d,
    settings: Shadow2d.Settings,
    contributor: [1]gpu.LightContributor = undefined,
    ground: [cols * rows]gpu.World = undefined,
    sprites: [sprite_count + 1]gpu.World = undefined,
    glows: [glow_count]gpu.World = undefined,
    points: [max_lights]gpu.PointLight = undefined,
    layers: [6]gpu.Layer = undefined,
    boxes: [box_count]gpu.Occluder2d = undefined,
    variant: Variant,
    /// The world's extent in pixels: the offscreen target's, or the swapchain's when the scene is presented (`createFor`).
    size: [2]f32,

    pub fn create(a: std.mem.Allocator, device: gpu.Device, v: Variant) !*Rig {
        return createFor(a, device, v, .{ view_w, view_h });
    }

    /// A rig whose ground, sprites, lights and shadow boxes spread over `size` pixels, for a scene presented to a swapchain of
    /// that size. Sprite and light sizes stay in pixels.
    pub fn createFor(a: std.mem.Allocator, device: gpu.Device, v: Variant, size: [2]f32) !*Rig {
        const rig = try a.create(Rig);
        errdefer a.destroy(rig);
        rig.a = a;
        rig.variant = v;
        rig.size = size;
        rig.shadows = try a.create(Shadow2d);
        errdefer a.destroy(rig.shadows);
        rig.shadows.* = .{};
        rig.drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 2048, .gpu_timing = true });
        errdefer rig.drawer.deinit();
        rig.target = try gpu.Offscreen.init(device, view_w, view_h);
        errdefer rig.target.deinit();
        if (v.post) |p| try rig.drawer.enablePost(p);
        if (v.lights) |l| try rig.drawer.enableLighting(l);
        const pixels = atlas();
        rig.texture = try rig.drawer.loadRgba(&pixels, atlas_w, atlas_h, atlas_w * 4);
        const lut = lutPixels();
        rig.lut = try rig.drawer.loadRgba(&lut, 256, 16, 256 * 4);
        for (&rig.boxes, 0..) |*box, i| {
            const n: u32 = @intCast(i);
            const x = 30 + unit01(n * 3) * (size[0] - 120);
            const y = 60 + unit01(n * 3 + 1) * (size[1] - 160);
            const w = 20 + unit01(n * 3 + 2) * 50;
            const h = 20 + unit01(n * 7 + 5) * 50;
            box.* = .{ .shape = .{ .box = .{ .min = .{ x, y }, .max = .{ x + w, y + h } } } };
        }
        rig.settings = .{ .occluders = &rig.boxes };
        if (v.shadows) try rig.drawer.prepareLightContributor(rig.shadows.contributor(&rig.settings), Shadow2d.hint);
        for (&rig.ground, 0..) |*w, i| {
            const col: f32 = @floatFromInt(i % cols);
            const row: f32 = @floatFromInt(i / cols);
            const k: f32 = @floatFromInt(hash(@intCast(i)) % 4);
            w.* = .{ .sprite = .{
                .texture = rig.texture,
                .src = .{ .x = k * 32, .y = 0, .w = 32, .h = 32 },
                .dst = .{ .x = col * size[0] / cols, .y = row * size[1] / rows, .w = size[0] / cols, .h = size[1] / rows },
                .tint = rgba(255, 255, 255, 255),
                .filter = .point,
            } };
        }
        return rig;
    }

    pub fn destroy(rig: *Rig) void {
        rig.drawer.wait() catch {};
        rig.drawer.releaseLightContributor(rig.shadows);
        rig.shadows.deinit(rig.target.device);
        rig.drawer.releaseTexture(rig.texture);
        rig.drawer.releaseTexture(rig.lut);
        rig.target.deinit();
        rig.drawer.deinit();
        rig.a.destroy(rig.shadows);
        rig.a.destroy(rig);
    }

    pub fn frame(rig: *Rig, t: f32) gpu.Frame {
        const v = rig.variant;
        for (rig.sprites[0..sprite_count], 0..) |*w, i| {
            const n: u32 = @intCast(i);
            const fx = unit01(n * 5 + 1);
            const fy = unit01(n * 5 + 2);
            const x = 30 + fx * (rig.size[0] - 60) + 28 * @sin(t * (0.4 + unit01(n * 5 + 3)) + fy * 6.28);
            const y = 30 + fy * (rig.size[1] - 60) + 28 * @cos(t * (0.3 + unit01(n * 5 + 4)) + fx * 6.28);
            w.* = .{ .sprite = .{
                .texture = rig.texture,
                .src = .{ .x = 0, .y = 32, .w = 32, .h = 32 },
                .dst = .{ .x = x - 18, .y = y - 18, .w = 36, .h = 36 },
                .tint = rgba(255, 255, 255, 255),
                .blend = .premultiplied_alpha,
            } };
        }
        rig.sprites[sprite_count] = .{ .sprite = .{
            .texture = rig.texture,
            .src = .{ .x = 64, .y = 32, .w = 32, .h = 32 },
            .dst = .{ .x = rig.size[0] / 2 - 60, .y = rig.size[1] * 0.44, .w = 120, .h = 120 },
            .tint = rgba(255, 255, 255, 255),
            .blend = .premultiplied_alpha,
        } };
        for (&rig.glows, 0..) |*w, i| {
            const s = &rig.sprites[i * 6].sprite;
            w.* = .{ .sprite = .{
                .texture = rig.texture,
                .src = .{ .x = 32, .y = 32, .w = 32, .h = 32 },
                .dst = .{ .x = s.dst.x - 14, .y = s.dst.y - 14, .w = 64, .h = 64 },
                .tint = rgba(255, 255, 255, 255),
                .blend = .additive_premultiplied,
            } };
        }
        const count = v.light_count;
        for (rig.points[0..count], 0..) |*light, i| {
            const n: u32 = @intCast(i);
            const phase = (if (v.moving) t else 0) * (0.35 + unit01(n * 9 + 1) * 0.3) + @as(f32, @floatFromInt(i)) * 2.17;
            const bx = 60 + unit01(n * 9 + 2) * (rig.size[0] - 120);
            const by = 100 + unit01(n * 9 + 3) * (rig.size[1] - 200);
            light.* = .{
                .pos = .{ bx + 40 * @cos(phase), by + 40 * @sin(phase) },
                .radius = 110 + unit01(n * 9 + 4) * 130,
                .color = rgba(@intCast(140 + hash(n * 3) % 116), @intCast(120 + hash(n * 3 + 1) % 110), @intCast(100 + hash(n * 3 + 2) % 100), 255),
                .intensity = 0.9,
                .falloff = 1.6,
            };
        }
        rig.contributor[0] = rig.shadows.contributor(&rig.settings);
        rig.layers = .{
            .post_world,
            .{ .world = &rig.ground },
            .{ .world = &rig.sprites },
            .{ .lights = .{ .ambient = rgba(44, 52, 78, 255), .point = rig.points[0..count], .contributors = if (v.shadows) &rig.contributor else &.{} } },
            .{ .world = &rig.glows },
            .{ .post = .{
                .bloom = if (v.bloom) .{ .threshold = 0.7, .intensity = 0.6 } else .{},
                .grade = if (v.grade) .{ .lut = rig.lut, .strength = 0.8 } else .{},
                .vignette = if (v.vignette) .{ .intensity = 0.5 } else .{},
                .tonemap = v.tonemap,
            } },
        };
        return .{ .clear = rgba(10, 12, 16, 255), .layers = &rig.layers };
    }
};

// ---------------------------------------------------------------------------------------------------------------- the runner

/// What `Runner` needs: `mode` picks the variants (`all` or a comma list of numbers), `out_dir` is where the pictures go.
pub const Env = struct {
    io: std.Io,
    out_dir: []const u8,
    mode: []const u8,
    model: []const u8,
};

pub const Runner = struct {
    gpa: std.mem.Allocator,
    env: Env,
    device: gpu.Device,
    selected: u64 = ~@as(u64, 0),
    case: usize = 0,
    rig: ?*Rig = null,
    wall: [measure_frames]u64 = undefined,
    prepare: [measure_frames]u64 = undefined,
    encode: [measure_frames]u64 = undefined,
    profile: gpu.Profile = .{ .clock = cpuNs },
    started_ns: u64 = 0,
    failures: u32 = 0,
    done: bool = false,

    pub fn init(gpa: std.mem.Allocator, env: Env, device: gpu.Device) Runner {
        var r: Runner = .{ .gpa = gpa, .env = env, .device = device };
        if (!std.mem.eql(u8, env.mode, "all")) {
            r.selected = 0;
            var it = std.mem.tokenizeScalar(u8, env.mode, ',');
            while (it.next()) |token| {
                const n = std.fmt.parseInt(usize, token, 10) catch continue;
                if (n < variants.len) r.selected |= @as(u64, 1) << @intCast(n);
            }
        }
        r.skip();
        return r;
    }

    /// Moves `case` to the next selected variant.
    fn skip(r: *Runner) void {
        while (r.case < variants.len and r.selected & (@as(u64, 1) << @intCast(r.case)) == 0) r.case += 1;
    }

    pub fn begin(r: *Runner) void {
        r.started_ns = wallNs();
        log("PERF2D BEGIN device={s} mode={s} variants={d} gpu={s} driver={s} gpu_timing={s} view={d}x{d}", .{
            r.env.model,
            r.env.mode,
            @popCount(r.selected & ((@as(u64, 1) << variants.len) - 1)),
            std.mem.span(r.device.name()),
            std.mem.span(sdl.SDL_GetGPUDeviceDriver(r.device.handle)),
            @tagName(gpu_timing.status()),
            view_w,
            view_h,
        });
    }

    /// One unit of work per call (a frame of the case in progress, or the case's set-up). True once everything has run.
    pub fn step(r: *Runner) bool {
        if (r.done) return true;
        if (r.case >= variants.len) {
            log("{s} failures={d} seconds={d:.1}", .{ end_marker, r.failures, ms(wallNs() - r.started_ns) / 1000 });
            r.done = true;
            return true;
        }
        const finished = r.run() catch |err| blk: {
            r.failures += 1;
            log("FAIL {s}: {s}", .{ variants[r.case].name, @errorName(err) });
            r.release();
            break :blk true;
        };
        if (finished) {
            r.release();
            r.case += 1;
            r.skip();
        }
        return false;
    }

    pub fn release(r: *Runner) void {
        if (r.rig) |rig| rig.destroy();
        r.rig = null;
    }

    /// One variant per call: every frame back to back, so the GPU stays busy and its clock follows the load (a frame per 60 Hz tick leaves
    /// it idle half the time and inflates every pass).
    fn run(r: *Runner) !bool {
        const v = variants[r.case];
        const rig = try Rig.create(r.gpa, r.device, v);
        r.rig = rig;
        var stats: gpu.Stats = undefined;
        for (0..warm_frames + measure_frames) |n| {
            if (n == warm_frames) {
                try rig.drawer.wait();
                gpu_timing.resetStats();
            }
            const start = wallNs();
            var frame = rig.frame(@as(f32, @floatFromInt(n)) / 60.0);
            frame.profile = &r.profile;
            stats = try rig.drawer.render(rig.target, frame);
            if (n >= warm_frames) {
                r.wall[n - warm_frames] = wallNs() - start;
                r.prepare[n - warm_frames] = r.profile.times.prepare;
                r.encode[n - warm_frames] = r.profile.times.encode;
            }
        }
        try rig.drawer.wait();
        r.row(v, stats);
        _ = try rig.drawer.render(rig.target, rig.frame(2.0));
        try rig.drawer.wait();
        try r.saveShot(rig, r.case, v.name);
        return true;
    }

    fn row(r: *Runner, v: Variant, stats: gpu.Stats) void {
        const store = gpu_timing.stats();
        const span = store.frameSummary();
        var buf: [600]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        var ranked: [gpu_timing.label_count]gpu_timing.Row = undefined;
        const n = store.ranked(&ranked);
        for (ranked[0..n], 0..) |pass, i| {
            w.print("{s}{s} {d:.3}{s}", .{ if (i == 0) "" else ", ", @tagName(pass.label), ms(pass.median_ns), if (pass.per_frame > 1.01) "x" else "" }) catch break;
            if (pass.per_frame > 1.01) w.print("{d:.0}", .{pass.per_frame}) catch break;
        }
        log("ROW | {d} | {s} | gpu frame p50 {d:.3} p90 {d:.3} | passes p50 {d:.3} | gap p50 {d:.3} | interval {d:.2} busy {d:.2} | wall/frame p50 {d:.2} | cpu prepare p50 {d:.2} encode p50 {d:.2} | {s} | draws {d} passes {d} lights {d} (dropped {d}) uploads {d} B | gpu timing {s}, {d} frames", .{
            r.case,
            v.name,
            ms(span.median_ns),
            ms(span.p90_ns),
            ms(store.passesSummary().median_ns),
            ms(store.gapSummary().median_ns),
            ms(store.intervalMedian()),
            store.busy(),
            ms(percentile(&r.wall, 50)),
            ms(percentile(&r.prepare, 50)),
            ms(percentile(&r.encode, 50)),
            w.buffered(),
            stats.draws,
            stats.passes,
            stats.lights,
            stats.lights_dropped,
            stats.upload_bytes,
            @tagName(gpu_timing.status()),
            store.frames(),
        });
    }

    fn saveShot(r: *Runner, rig: *Rig, index: usize, name: []const u8) !void {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        var clean: [64]u8 = undefined;
        var len: usize = 0;
        for (name) |c| {
            if (len == clean.len) break;
            clean[len] = if (std.ascii.isAlphanumeric(c)) c else '-';
            len += 1;
        }
        const path = try std.mem.printSentinel(&path_buf, "{s}/v{d:0>2}-{s}.png", .{ r.env.out_dir, index, clean[0..len] }, 0);
        try std.Io.Dir.cwd().createDirPath(r.env.io, r.env.out_dir);
        try rig.target.writePng(r.gpa, path);
    }
};

// ---------------------------------------------------------------------------------------------------------------- Android host

const Game = struct {
    pub const config: host.app.Config = .{
        .title = "GabKit 2D perf",
        .app_version = "1.0",
        .width = view_w,
        .height = view_h,
        .fixed_step = 60,
        .pre_init = preInit,
    };

    runner: Runner = undefined,
    model: [92]u8 = undefined,
    mode: [92]u8 = undefined,
    out: [std.fs.max_path_bytes]u8 = undefined,
    ready: bool = false,

    fn preInit(_: *const host.app.PreInitContext) !void {
        if (!sdl.SDL_SetHint(sdl.SDL_HINT_ORIENTATIONS, "Portrait")) return error.PortraitUnavailable;
    }

    pub fn init(g: *Game, ctx: *host.app.Context, _: [][*c]u8) !void {
        g.ready = false;
        g.setup(ctx) catch |err| {
            log("startup failed: {s}", .{@errorName(err)});
            log("{s} failures=1 seconds=0.0", .{end_marker});
        };
    }

    fn setup(g: *Game, ctx: *host.app.Context) !void {
        const model_len: usize = @intCast(@max(0, __system_property_get("ro.product.model", &g.model)));
        const mode_len: usize = @intCast(@max(0, __system_property_get("debug.gabkit.perf2d.mode", &g.mode)));
        const io = std.Io.Threaded.global_single_threaded.io();
        const roots = [_]?[*:0]const u8{ sdl.SDL_GetAndroidExternalStoragePath(), sdl.SDL_GetAndroidInternalStoragePath() };
        var out: ?[]const u8 = null;
        var last: anyerror = error.NoStorage;
        for (roots) |root_z| {
            const root = std.mem.span(root_z orelse continue);
            const candidate = std.fmt.bufPrint(&g.out, "{s}/shots", .{root}) catch |err| {
                last = err;
                continue;
            };
            std.Io.Dir.cwd().createDirPath(io, candidate) catch |err| {
                last = err;
                continue;
            };
            out = candidate;
            break;
        }
        const out_dir = out orelse return last;
        log("shots directory {s}", .{out_dir});
        const env: Env = .{
            .io = io,
            .out_dir = out_dir,
            .mode = if (mode_len == 0) "all" else g.mode[0..mode_len],
            .model = if (model_len == 0) "unknown" else g.model[0..model_len],
        };
        g.runner = Runner.init(std.heap.c_allocator, env, ctx.device);
        g.runner.begin();
        g.ready = true;
    }

    pub fn event(_: *Game, ctx: *host.app.Context, e: host.app.Event) !void {
        switch (e) {
            .back => ctx.stop = true,
            else => {},
        }
    }

    /// Drawers and pipelines are made outside the compose window, which is `frame`; the runner renders offscreen from here.
    pub fn tick(g: *Game, ctx: *host.app.Context, _: f32) !void {
        if (ctx.stop) return;
        if (!g.ready or g.runner.step()) ctx.stop = true;
    }

    pub fn frame(_: *Game, _: *host.app.Context, _: f32) !void {}

    pub fn quit(g: *Game, _: *host.app.Context) void {
        if (g.ready) g.runner.release();
    }
};

// ---------------------------------------------------------------------------------------------------------------- desktop smoke

pub fn main(init: std.process.Init) !void {
    if (android) return;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    var mode: []const u8 = "all";
    var out: []const u8 = "artifacts/perf2d";
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const has_value = i + 1 < args.len;
        if (std.mem.eql(u8, args[i], "--mode") and has_value) {
            i += 1;
            mode = args[i];
        } else if (std.mem.eql(u8, args[i], "--out") and has_value) {
            i += 1;
            out = args[i];
        } else {
            std.debug.print("usage: perf2d-smoke [--mode all|N] [--out DIR]\n", .{});
            return error.InvalidArguments;
        }
    }
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    defer sdl.SDL_Quit();
    var device = try gpu.Device.initWith(.{ .gpu_timing = true });
    defer device.deinit();
    const env: Env = .{ .io = init.io, .out_dir = out, .mode = mode, .model = "desktop" };
    var runner = Runner.init(init.gpa, env, device);
    runner.begin();
    while (!runner.step()) {}
    if (runner.failures != 0) return error.Perf2dFailed;
}
