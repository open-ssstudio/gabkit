//! The on-device run (GKIT-11): one app, `dev.gabkit.devrun`, that runs a fixed, deterministic sequence of scenes with no input and
//! exits, so a phone can measure what the desktop cannot (docs/host.md "Device runs"). Every result goes to logcat under the tag
//! `GabKitDevRun` and to a Markdown table at the end; every scene saves a PNG into the app's external files directory.
//!
//! The default scenes, each logged with the frame's GPU time (per-pass GPU timing, docs/host.md "GPU pass timing"):
//!   presets  one night crowd scene (lights, shadows, AO, depth of field, volumetric fog) at GraphicsSetting low, medium, high and auto
//!   impostor 1,000 enemies as vertex-animated models, then as gk_impostor cards, with a phone-sized camera (an enemy is about 25 to 30 px tall)
//!   sharp    500 pixel-art sprites at 2.5x with the point, linear and sharp filters
//!   new      the three above in order (the default mode)
//!
//! Older scenes (each contained: a failure is a row, never the end of the run):
//!   crowd    3D crowd of VAT instances, 2 sun cascades, shadowed point and spot lights, small lights, AO and bloom at 500, 1k, 2k,
//!            5k and 10k units; stops climbing at the first frame over 100 ms
//!   post     the crowd with bloom off and strong, depth of field, and a game post effect (the hook's shockwave and scanline)
//!   x8       2D lights with occluder shadows (tools/lighting-demo.zig's scene): bare against shadowed frame time
//!   x7       a frame transition (edge wipe over a captured snapshot)
//!   x6       audio bus inserts (low-pass and duck): the offline check, then a short real-time play
//!   x5       particle layer with built-in materials on a sprite sheet
//!   text     skipped: the dedicated text stress APK (`dev.gabkit.textstress`) covers it
//!   fx2d     the 2D effects worst case (devrun/fx2d.zig: 63 blocks with sprite materials, 30 trails, 30 crits, beams, bolts, floating text,
//!            a reward flight) whole, then with each part off (never in `new` or `all`)
//!
//! The mode is the system property `debug.gabkit.devrun.mode` (`adb shell setprop`): `new` (default), `presets`, `impostor`, `sharp`, `all`
//! (new, then the older scenes), `crowd`, `crowd:N`, `post`, `x8`, `x7`, `x6`, `x5`, `fx2d`. An unknown mode ends the run with `failures=1` and no jobs.
//! Desktop (`zig build devrun-smoke`): `--mode M`, `--out DIR`, `--assets DIR`; an unknown mode is `error.InvalidArguments`.
//!
//! Three live modes, matched exactly, run no timed jobs. The app stays open, draws a 3D crowd scene and is changed through agent control
//! (`gk-ctl --adb dev.gabkit.devrun get live`, `call live.set KEY=VALUE ...`, all pairs or none; docs/host.md "Device runs"). They turn with the phone.
//!   live        the impostor test's phone scene: lights and bloom, cards (impostors) or models, blend, emission, distance fog, surface scale
//!   live-night  the classic night scene with shadows and AO (no cards): units, `lights`, `light_range`, fog, surface scale
//!   fx2d-live   the fx2d scene presented to the window: `call fx2d.set blocks=N trails=N crits=N debris=N materials=0|1 beams=0|1 text=0|1 labels=N reward=0|1 scale=S`
//! The desktop smoke runs `live` and `live-night` through the host loop (`--gk-headless --gk-script FILE`, docs/host.md "Device runs"); `fx2d-live` is the phone's.
//!
//! Time is the frame number (`t = n / 60`) and every hash is fixed, so each run poses the same frames; only the clock differs. The
//! GPU time is the wait for the fence after submit with nothing else queued: SDL's GPU API has no timestamp queries.
const std = @import("std");
const builtin = @import("builtin");
const host = @import("gk_host");
const assets = @import("gk_assets");
const gk_mesh = @import("gk_mesh");
const impostor = @import("gk_impostor");
const env3d = @import("gk_env3d");
const imp_set = @import("devrun_imp");
const options = @import("devrun_options");
const lighting = @import("lighting-demo.zig");
const fx2d = @import("devrun/fx2d.zig");
const gpu = host.gpu;
const sdl = host.sdl;
const g3 = host.scene3d;
const gpu_timing = gpu.gpu_timing;
const audio = host.audio;
const Vec3 = g3.Vec3;
const Mat4 = g3.Mat4;
const Shadow2d = gpu.shadow2d.Shadow2d;

pub const panic = host.crash.panic;

const android = builtin.abi.isAndroid();

comptime {
    if (android) host.app.Callbacks(Game).exportMobile();
}

extern "log" fn __android_log_write(priority: c_int, tag: [*:0]const u8, message: [*:0]const u8) c_int;
extern "c" fn __system_property_get(name: [*:0]const u8, value: [*]u8) c_int;

/// The mode of a desktop live run (`devrun-smoke --mode live`), which the phone reads from `debug.gabkit.devrun.mode`.
var desktop_mode: []const u8 = "";

/// A system property of the phone; on the desktop only the mode exists, and it is what `--mode` gave.
fn systemProperty(name: [:0]const u8, buf: []u8) usize {
    if (android) return @intCast(@max(0, __system_property_get(name.ptr, buf.ptr)));
    if (!std.mem.eql(u8, name, "debug.gabkit.devrun.mode")) return 0;
    const n = @min(desktop_mode.len, buf.len);
    @memcpy(buf[0..n], desktop_mode[0..n]);
    return n;
}

const tag = "GabKitDevRun";

/// The live modes are exact names; every other mode is a timed run.
fn isLiveMode(mode: []const u8) bool {
    return std.mem.eql(u8, mode, "live") or std.mem.eql(u8, mode, "live-night") or std.mem.eql(u8, mode, "fx2d-live");
}
const end_marker = "DEVRUN END";
const view_w = 720;
const view_h = 1600;
const pixel_height = 620;
const counts = [_]u32{ 500, 1000, 2000, 5000, 10000 };
const warm_frames = 30;
/// At least the 120 frames the GPU timing window holds.
const measure_frames = 130;
const preset_units = 1000;
const impostor_units = 1000;
const sharp_sprites = 500;
const slow_frame_ns = 100 * std.time.ns_per_ms;
const shot_time: f32 = 2.0;
const max_rows = 64;
const row_len = 640;
const small_lights = 24;
const light_total = small_lights + 2;
/// The live scenes' most lights (`lights3d.max_lights` is 1024).
const live_max_lights = 700;

// ---------------------------------------------------------------------------------------------------------------- platform

/// What differs between the phone and the desktop smoke run.
const Env = struct {
    io: std.Io,
    /// Where the PNGs go, no trailing slash.
    out_dir: []const u8,
    /// The host asset root and the pack inside it.
    asset_root: []const u8,
    mode: []const u8,
    model: []const u8,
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

/// Counts the Zig allocator's calls: a steady frame must make none. SDL's own allocations are not seen.
const Counter = struct {
    inner: std.testing.FailingAllocator,

    fn init(base: std.mem.Allocator) Counter {
        return .{ .inner = std.testing.FailingAllocator.init(base, .{}) };
    }

    fn allocator(c: *Counter) std.mem.Allocator {
        return c.inner.allocator();
    }

    fn calls(c: *const Counter) usize {
        return c.inner.alloc_index + c.inner.resize_index;
    }
};

// ---------------------------------------------------------------------------------------------------------------- report

const Report = struct {
    rows: [max_rows][row_len]u8 = undefined,
    lens: [max_rows]usize = @splat(0),
    /// 0: the older table, 1: the table with GPU time (`gpuRow`).
    kinds: [max_rows]u8 = @splat(0),
    count: usize = 0,
    failures: usize = 0,

    fn put(r: *Report, kind: u8, comptime fmt: []const u8, args: anytype) void {
        if (r.count == max_rows) return;
        const text = std.fmt.bufPrint(&r.rows[r.count], fmt, args) catch r.rows[r.count][0..0];
        r.lens[r.count] = text.len;
        r.kinds[r.count] = kind;
        r.count += 1;
        log("ROW {s}", .{text});
    }

    fn row(r: *Report, comptime fmt: []const u8, args: anytype) void {
        r.put(0, fmt, args);
    }

    fn gpuRow(r: *Report, comptime fmt: []const u8, args: anytype) void {
        r.put(1, fmt, args);
    }

    fn fail(r: *Report, scene: []const u8, err: anyerror) void {
        r.failures += 1;
        r.row("| {s} | FAILED | {s} |", .{ scene, @errorName(err) });
        log("FAIL {s}: {s}", .{ scene, @errorName(err) });
    }

    fn print(r: *const Report, env: Env) void {
        log("SUMMARY device={s} mode={s} view={d}x{d} pixel_height={d}", .{ env.model, env.mode, view_w, view_h, pixel_height });
        for ([_]u8{ 1, 0 }) |kind| {
            var any = false;
            for (0..r.count) |i| if (r.kinds[i] == kind) {
                if (!any) {
                    any = true;
                    if (kind == 1) {
                        log("| scene | variant | units | frames | wall p50 ms | wall p95 ms | gpu frame p50 ms | gpu frame p90 ms | gpu passes p50 ms | slowest passes (median ms) | prepare p50 ms | encode p50 ms | draws | allocs/frame | notes |", .{});
                        log("|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|", .{});
                    } else {
                        log("| scene | units | frames | p50 ms | p95 ms | prepare ms | encode ms | gpu wait ms | draws | shadow draws | allocs/frame | notes |", .{});
                        log("|---|---|---|---|---|---|---|---|---|---|---|---|", .{});
                    }
                }
                log("{s}", .{r.rows[i][0..r.lens[i]]});
            };
        }
    }
};

/// The frame's GPU time from the per-pass timing over the frames since `gpu_timing.resetStats`: median and p90 of the span from the first to
/// the last timestamp, the median of the summed passes, and the slowest passes by median.
const GpuSummary = struct {
    state: gpu_timing.Status,
    frames: usize,
    span: gpu_timing.Summary,
    passes_p50_ns: u32,
    top: [4]gpu_timing.Row = undefined,
    top_n: usize = 0,

    fn read() GpuSummary {
        const store = gpu_timing.stats();
        var out: GpuSummary = .{ .state = gpu_timing.status(), .frames = store.frames(), .span = store.frameSummary(), .passes_p50_ns = store.passesSummary().median_ns };
        var rows: [gpu_timing.label_count]gpu_timing.Row = undefined;
        const n = store.ranked(&rows);
        out.top_n = @min(n, out.top.len);
        @memcpy(out.top[0..out.top_n], rows[0..out.top_n]);
        return out;
    }

    fn on(g: GpuSummary) bool {
        return g.state == .on and g.frames != 0;
    }

    fn spanP50(g: GpuSummary) f64 {
        return ms(g.span.median_ns);
    }

    fn spanP90(g: GpuSummary) f64 {
        return ms(g.span.p90_ns);
    }

    /// "scene3d 3.10, shadow 2.01, ..." or the reason there is none.
    fn topText(g: GpuSummary, buf: []u8) []const u8 {
        if (!g.on()) return @tagName(g.state);
        var w: std.Io.Writer = .fixed(buf);
        for (g.top[0..g.top_n], 0..) |row, i| {
            w.print("{s}{s} {d:.2}", .{ if (i == 0) "" else ", ", @tagName(row.label), ms(row.median_ns) }) catch break;
        }
        return w.buffered();
    }
};

// ---------------------------------------------------------------------------------------------------------------- crowd scene

fn hash(n: u32) u32 {
    var x = n *% 0x9E3779B1 +% 0x7F4A7C15;
    x ^= x >> 15;
    x *%= 0x85EBCA6B;
    x ^= x >> 13;
    x *%= 0xC2B2AE35;
    x ^= x >> 16;
    return x;
}

fn unit01(n: u32) f32 {
    return @as(f32, @floatFromInt(hash(n) & 0xFFFFFF)) / 16777216.0;
}

fn wrap(x: f32, extent: f32) f32 {
    return @mod(x + extent / 2, extent) - extent / 2;
}

/// The ground the portrait camera sees, in screen-aligned coordinates: `u` across (right), `v` away from the eye.
const yaw: f32 = std.math.pi / 4.0;

/// Screen-aligned ground coordinates to the world's x and z (the camera looks along (-sin yaw, -cos yaw) on the ground).
fn ground(u: f32, v: f32) [2]f32 {
    const s = @sin(yaw);
    const c = @cos(yaw);
    return .{ u * c - v * s, -u * s - v * c };
}

/// Which night scene a frame draws. `classic` is the older crowd scene (2 cascades, AO medium); `rich` asks for the most the game
/// would want (3 cascades of 2048, AO and depth of field at `high`, volumetric fog at `high`) and passes it through the graphics
/// preset; `phone` is the impostor test's: lights and bloom only, so the enemies are what changes between frames.
const Scene = enum { classic, rich, phone };

/// What of the rain a live frame draws: the wet surfaces (`Scene3d.wet`), the streaks and splashes (`RainEffect`), both, or neither.
const RainMode = enum { off, wet, streaks, both };

const Look = struct {
    bloom: @FieldType(gpu.PostParams, "bloom") = .{ .threshold = 0.9, .intensity = 0.55 },
    dof: bool = false,
    fx: bool = false,
    scene: Scene = .classic,
    /// Draw the crowd as impostor cards instead of VAT meshes.
    impostors: bool = false,
    /// The impostor options of the live scenes: blended facings, and the effect whose set has the emission map.
    blend: bool = false,
    glow: bool = false,
    /// Lights in the frame (the first two are the lantern and the spot, the rest ride the crowd) and their range scale.
    lights: u32 = light_total,
    light_range: f32 = 1,
    fog: ?gpu.DistanceFog3d = null,
    /// The rain of the live phone scene (`Live` `rain=`): what of it is drawn.
    rain: RainMode = .off,
    /// The graphics level the rain's wet surfaces go through (`Preset.wet`).
    rain_level: gpu.GraphicsLevel = .high,
    /// The glossy-surface scene of the live phone scene (`live.set gloss=`): 0 off, 1 a dielectric, 2 a metal, 3 a dielectric through a narrow lens, each a large plane and a large sphere at the roughness floor.
    gloss: u8 = 0,
    /// Measurement switches of the live phone scene (`live.set ground= wet_cover= wet_light=`): the ground plane (the gloss scene's plane too), the wet ground's
    /// puddle and coverage work, and the wet glints and puddle reflections. Each default draws the scene as before.
    ground: bool = true,
    wet_cover: bool = true,
    wet_light: bool = true,
    /// 2D world commands drawn over the post (the live scenes' finger marks and edge frame).
    overlay: []const gpu.World = &.{},
};

const Pack = struct {
    bytes: []align(assets.alignment) u8,
    mesh: []const u8,
    vat: []const u8,
    walk: u32,
    attack: u32,

    fn load(a: std.mem.Allocator) !Pack {
        const size = try host.assets.size("main.gkpack");
        const bytes = try a.alignedAlloc(u8, .fromByteUnits(assets.alignment), size);
        errdefer a.free(bytes);
        _ = try host.assets.readInto("main.gkpack", bytes);
        const pack = try assets.Pack.parse(bytes);
        try pack.verify();
        const id = assets.idOfPath("models/soldier.gltf");
        const mesh_asset = pack.findKind(id, .mesh) orelse return error.NoMesh;
        const vat_asset = pack.findKind(assets.vatId(id), .vat) orelse return error.NoVat;
        const vat = try gk_mesh.Vat.parse(vat_asset.payload);
        return .{
            .bytes = bytes,
            .mesh = mesh_asset.payload,
            .vat = vat_asset.payload,
            .walk = vat.findClip("walk") orelse return error.NoClip,
            .attack = vat.findClip("attack") orelse return error.NoClip,
        };
    }
};

/// What one `Crowd3d` is built for.
const Setup = struct {
    /// The graphics setting of the `presets` scene: the post chain and the prepare calls go through its preset. Null: the older scenes' fixed setup.
    setting: ?gpu.GraphicsSetting = null,
    /// The impostor test: a phone-sized camera over a bigger ground, full-resolution world, and the baked impostor atlas loaded.
    phone: bool = false,
    /// A scene that presents to the window (`Live`): the phone setup keeps the impostor atlas both with and without its emission map.
    live: bool = false,
    /// Presenting night scene: the classic scene's lights with shadows, as `crowd-demo --night`.
    night: bool = false,
};

/// The drawer, the target and everything the 3D scenes share; made once and kept across the crowd and post jobs.
const Crowd3d = struct {
    a: std.mem.Allocator,
    device: gpu.Device,
    drawer: gpu.Drawer,
    target: gpu.Offscreen,
    pack: Pack,
    mesh: gpu.MeshId,
    vat: gpu.VatId,
    ground_mesh: gpu.MeshId,
    /// The glossy scene's plane and sphere (live scenes only).
    gloss_plane: gpu.MeshId = undefined,
    gloss_sphere: gpu.MeshId = undefined,
    units: []gpu.VatInstance3d,
    list: [3]gpu.Instance3d = undefined,
    lights: [live_max_lights]gpu.Light3d = undefined,
    layers: [4]gpu.Layer = undefined,
    aspect: f32 = @as(f32, view_w) / view_h,
    effects: [2]gpu.PostEffect = undefined,
    shock: gpu.post_examples.Shockwave = .{},
    scan: gpu.post_examples.Scanline = .{},
    shock_settings: gpu.post_examples.Shockwave.Settings = .{},
    scan_settings: gpu.post_examples.Scanline.Settings = .{},
    count: usize = 0,
    /// The graphics preset of the `presets` scene (null: none) and the camera and ground of the setup.
    preset: ?gpu.GraphicsPreset = null,
    cam_height: f32 = 50,
    field_u: f32 = 20,
    field_v: f32 = 84,
    /// The impostor effect (phone setup only), its enemies and what the scene lists.
    imp: ?impostor.ImpostorEffect = null,
    /// The same atlas without its emission texture (live scenes only): the glow-off case of the emission cost.
    imp_plain: ?impostor.ImpostorEffect = null,
    imp_sprites: []impostor.Impostor = &.{},
    imp_settings: impostor.Impostors3d = .{ .instances = &.{} },
    imp_effects: [1]gpu.SceneEffect3d = undefined,
    imp_glow: bool = true,
    /// The rain of the live phone scene (resss04's phone tier: no occlusion map): the effect object, the frame's settings and the scene's effects.
    rain_fx: env3d.RainEffect = env3d.RainEffect.init(),
    rain_settings: env3d.Rain3d = .{},
    rain_effects: [2]gpu.SceneEffect3d = undefined,
    rain_ready: bool = false,

    const max_units = counts[counts.len - 1];

    fn create(a: std.mem.Allocator, device: gpu.Device, setup: Setup) !*Crowd3d {
        const c = try a.create(Crowd3d);
        errdefer a.destroy(c);
        c.* = .{ .a = a, .device = device, .drawer = undefined, .target = undefined, .pack = undefined, .mesh = undefined, .vat = undefined, .ground_mesh = undefined, .units = undefined };
        c.pack = try Pack.load(a);
        errdefer a.free(c.pack.bytes);
        // Per-pass GPU timing follows the frames of this drawer (the only one rendering while it exists).
        c.drawer = try gpu.Drawer.init(a, device, .{ .linear = true, .gpu_timing = true });
        errdefer c.drawer.deinit();
        if (setup.setting) |setting| {
            const preset = c.drawer.graphicsPreset(setting);
            c.preset = preset;
            try c.drawer.enablePost(preset.postConfig(.{ .quality = .high, .hdr = true, .pixel_height = pixel_height }));
        } else if (setup.phone) {
            c.cam_height = 70;
            c.field_u = 26;
            c.field_v = 100;
            try c.drawer.enablePost(.{ .quality = .medium, .hdr = true });
        } else {
            try c.drawer.enablePost(.{ .quality = .medium, .hdr = true, .pixel_height = pixel_height });
        }
        c.target = try gpu.Offscreen.init(device, view_w, view_h);
        errdefer c.target.deinit();
        c.mesh = try c.drawer.loadMesh(c.pack.mesh, null);
        c.vat = try c.drawer.loadVat(c.mesh, c.pack.vat);
        const plane = try host.shapes.plane(a, 240, 240, .{ .base_color = .{ 0.08, 0.09, 0.085, 1 }, .metallic = 0, .roughness = 0.95 }, &.{});
        defer a.free(plane);
        c.ground_mesh = try c.drawer.loadMesh(plane, null);
        if (setup.live) {
            const gloss_plane = try host.shapes.plane(a, 200, 1, .{ .base_color = .{ 0.35, 0.37, 0.42, 1 }, .metallic = 0, .roughness = 0.045 }, &.{});
            defer a.free(gloss_plane);
            c.gloss_plane = try c.drawer.loadMesh(gloss_plane, null);
            // 32 by 16 segments: big flat triangles, so what the vertex stage hands the fragment stage shows.
            const gloss_sphere = try host.shapes.sphere(a, 6, 32, 16, .{ .base_color = .{ 0.62, 0.16, 0.1, 1 }, .metallic = 0, .roughness = 0.045 }, &.{});
            defer a.free(gloss_sphere);
            c.gloss_sphere = try c.drawer.loadMesh(gloss_sphere, null);
        }
        c.units = try a.alloc(gpu.VatInstance3d, max_units);
        errdefer a.free(c.units);
        // The post hook's example effects are built at the boundary, before any frame lists them.
        for (c.effectList()) |e| try c.drawer.preparePostEffect(e, .{ .drawable = .{ view_w, view_h } });
        if (c.preset) |preset| try c.prepareRich(preset);
        if (setup.phone) {
            // No shadow maps: the slim lit shader (docs/3d.md "Slim lit variants").
            try c.drawer.prepareLights(.{ .shadows = null, .vat = true, .wet = setup.live });
            if (setup.live) {
                try c.rain_fx.prepare(&c.drawer, .{ .resolution = 0 });
                try c.rain_fx.listenFormats();
                c.rain_ready = true;
            }
            c.imp_sprites = try a.alloc(impostor.Impostor, max_units);
            errdefer a.free(c.imp_sprites);
            const plain_images = [_]impostor.Image{
                .{ .kind = .color, .data = @embedFile("devrun-imp-color.png") },
                .{ .kind = .normal, .data = @embedFile("devrun-imp-normal.png") },
            };
            const glow_images = plain_images ++ [_]impostor.Image{.{ .kind = .emission, .data = @embedFile("devrun-imp-emission.png") }};
            c.imp = try impostor.ImpostorEffect.init(&c.drawer, .{ .layout = imp_set.layout, .images = if (setup.live) &glow_images else &plain_images });
            errdefer c.imp.?.deinit();
            try c.imp.?.prepare();
            if (setup.live) {
                c.imp_plain = try impostor.ImpostorEffect.init(&c.drawer, .{ .layout = imp_set.layout, .images = &plain_images });
                errdefer c.imp_plain.?.deinit();
                try c.imp_plain.?.prepare();
            }
        }
        return c;
    }

    /// The prepare calls of docs/host.md "Graphics presets": what the level keeps, built at the boundary, so no measured frame creates anything.
    /// `prepareLights` with the preset's shadows is also what gives `low` the slim lit shader.
    fn prepareRich(c: *Crowd3d, preset: gpu.GraphicsPreset) !void {
        try c.drawer.prepareLights(.{ .shadows = preset.shadows(richShadows()), .vat = true });
        const world = c.drawer.worldPixels(view_w, view_h);
        const dof = preset.dof(richDof());
        if (preset.ao(richAo()) != null) try c.drawer.prepareAo(.{ .viewport = world, .lit = true, .vat = true, .fog = true, .dof = dof != null });
        if (dof) |d| try c.drawer.prepareDof(.{ .viewport = world, .quality = d.quality });
        if (preset.fog(richFog(0))) |f| try c.drawer.prepareFog(.{ .quality = f.quality, .viewport = world, .lit = true, .vat = true });
    }

    fn destroy(c: *Crowd3d) void {
        c.drawer.wait() catch {};
        if (c.rain_ready) c.rain_fx.deinit();
        if (c.imp) |*imp| imp.deinit();
        if (c.imp_plain) |*imp| imp.deinit();
        c.a.free(c.imp_sprites);
        c.shock.deinit(c.device);
        c.scan.deinit(c.device);
        c.a.free(c.units);
        c.target.deinit();
        c.drawer.deinit();
        c.a.free(c.pack.bytes);
        c.a.destroy(c);
    }

    fn effectList(c: *Crowd3d) []const gpu.PostEffect {
        c.effects = .{ c.shock.effect(&c.shock_settings, 0), c.scan.effect(&c.scan_settings, 0) };
        return &c.effects;
    }

    fn trs(p: Vec3, heading: f32, s: f32) Mat4 {
        return Mat4.fromTrs(.{ .translation = p, .rotation = g3.Quat.fromAxisAngle(Vec3.unit_y, heading), .scale = Vec3.splat(s) });
    }

    /// Poses `count` units for `t` seconds: they march toward the eye at about 1.2 m/s, a quarter of them stand and attack.
    fn pose(c: *Crowd3d, count: usize, t: f32) void {
        c.count = count;
        const heading = std.math.atan2(@sin(yaw), @cos(yaw));
        for (c.units[0..count], 0..) |*u, i| {
            const n: u32 = @intCast(i);
            const phase = unit01(n * 4 + 2) * 4;
            const attacker = hash(n * 4 + 3) % 4 == 0;
            const speed: f32 = 0.9 + 0.5 * unit01(n * 4 + 3);
            const uu = (unit01(n * 4 + 0) - 0.5) * c.field_u;
            const v0 = (unit01(n * 4 + 1) - 0.5) * c.field_v;
            const vv = if (attacker) v0 else wrap(v0 - speed * t, c.field_v);
            const xz = ground(uu, vv);
            u.* = .{
                .vat = c.vat,
                .world = trs(Vec3.init(xz[0], 0, xz[1]), heading, 0.8),
                .tint = .{ 0.55 + 0.35 * unit01(n * 4 + 1), 0.4 + 0.3 * unit01(n * 4 + 2), 0.28, 1 },
                .clip = if (attacker) c.pack.attack else c.pack.walk,
                .time = if (attacker) @mod(t + phase, 1.6) else t * (speed / 1.2) + phase,
            };
        }
    }

    /// The posed units as impostors: where each stands, which way it faces, which clip it plays and for how long.
    fn fillImpostors(c: *Crowd3d) void {
        const walk: u8 = @intCast(imp_set.layout.clipIndex("walk") orelse 0);
        const attack: u8 = @intCast(imp_set.layout.clipIndex("attack") orelse walk);
        for (c.units[0..c.count], c.imp_sprites[0..c.count]) |*u, *sp| {
            const m = u.world.m;
            sp.* = .{
                .position = .{ m[12], m[13], m[14] },
                .heading = std.math.atan2(m[8], m[10]),
                .time = u.time,
                .clip = if (u.clip == c.pack.attack) attack else walk,
                .tint = .{ u.tint[0], u.tint[1], u.tint[2] },
            };
        }
        c.imp_settings.instances = c.imp_sprites[0..c.count];
        c.imp_effects[0] = if (!c.imp_glow and c.imp_plain != null) c.imp_plain.?.effect(&c.imp_settings) else c.imp.?.effect(&c.imp_settings);
    }

    /// The glossy scene's view: a perspective camera 22 m from a 6 m sphere and low over a plane that runs to the horizon.
    /// `zoom` (gloss 3) looks through a 6 degree lens from 166 m, so a highlight of the roughness floor spans some 20 pixels and each step of the normal shows.
    fn glossCamera(c: *const Crowd3d, zoom: bool) g3.Camera {
        if (zoom) {
            var cam = g3.Camera.perspective(6.0 * std.math.pi / 180.0, c.aspect, 100, 300, .metal);
            cam.lookAt(Vec3.init(0, 6, 166), Vec3.init(0, 6, 0), Vec3.unit_y);
            return cam;
        }
        var cam = g3.Camera.perspective(50.0 * std.math.pi / 180.0, c.aspect, 0.5, 250, .metal);
        cam.lookAt(Vec3.init(0, 4, 22), Vec3.init(0, 4, 0), Vec3.unit_y);
        return cam;
    }

    fn camera(c: *const Crowd3d) g3.Camera {
        // 35 degrees down, 45 around: the horde game's isometric view, sized to a portrait slice of ground.
        var cam = g3.Camera.ortho(c.cam_height, c.aspect, 60, 180, .metal);
        const pitch: f32 = 35.0 * std.math.pi / 180.0;
        const eye = Vec3.init(@cos(pitch) * @sin(yaw), @sin(pitch), @cos(pitch) * @cos(yaw)).scale(120);
        cam.lookAt(eye, Vec3.init(0, 0, 0), Vec3.unit_y);
        return cam;
    }

    /// What the `rich` scene asks for before the preset limits it.
    fn richShadows() ?gpu.Shadows3d {
        return .{ .cascades = 3, .sun_resolution = 2048, .light_resolution = 1024, .spots = 1, .points = 1 };
    }

    fn richAo() ?gpu.Ao3d {
        return .{ .radius = 1.2, .intensity = 1.6, .quality = .high };
    }

    fn richDof() ?gpu.Dof3d {
        return .{ .focus = .{ .band = .{ .center = 0.55, .half_width = 0.1, .falloff = 0.3 } }, .max_radius = 9, .quality = .high };
    }

    fn richFog(t: f32) ?gpu.Fog3d {
        return .{ .density = 0.04, .height = 0, .height_falloff = 0.28, .albedo = .{ 0.62, 0.72, 1.0 }, .anisotropy = 0.55, .noise = .{ .scale = 0.11, .speed = 0.35, .strength = 0.55 }, .ambient = 0.9, .sun_scale = 12.0, .lights_scale = 0.4, .quality = .high, .time = t };
    }

    /// The night scene: a dim moon with 2 cascades, a shadowed lantern (point) and a shadowed spot, small torches riding the crowd, AO and bloom.
    fn frame(c: *Crowd3d, t: f32, look: Look) gpu.Frame {
        const lamp = ground(2 * @sin(t * 0.37), -6 + 3 * @sin(t * 0.45));
        c.lights[0] = .{ .position = .{ lamp[0], 2.2, lamp[1] }, .range = 13, .color = .{ 1, 0.68, 0.32 }, .intensity = 40 + 4 * @sin(t * 9), .shadow = true };
        const tower = ground(0, -40);
        c.lights[1] = .{
            .kind = .spot,
            .position = .{ tower[0], 14, tower[1] },
            .direction = .{ -tower[0] * 0.03 + 0.2 * @sin(t * 0.5), -1, -tower[1] * 0.03 },
            .range = 60,
            .color = .{ 0.7, 0.85, 1 },
            .intensity = 900,
            .inner_angle = 0.16,
            .outer_angle = 0.3,
            .shadow = true,
        };
        const light_count = std.math.clamp(look.lights, 3, live_max_lights);
        const stride = @max(c.count / (light_count - 2), 1);
        for (c.lights[2..if (c.count == 0) 2 else light_count], 0..) |*l, k| {
            const n = @min(k * stride, c.count - 1);
            const w = c.units[n].world.m;
            const spark = k % 7 == 0;
            const flicker = 0.8 + 0.2 * @sin(t * 11 + @as(f32, @floatFromInt(k)) * 1.7);
            l.* = .{
                .position = .{ w[12], if (spark) 2.4 + 0.5 * @sin(t * 2 + @as(f32, @floatFromInt(k))) else 1.5, w[14] },
                .range = (if (spark) @as(f32, 4.5) else 3.2) * look.light_range,
                .color = if (spark) .{ 0.45, 0.5, 1 } else .{ 1, 0.55, 0.2 },
                .intensity = (if (spark) @as(f32, 6) else 3.5) * flicker,
            };
        }
        c.list[0] = .{ .mesh = c.ground_mesh };
        var instances: []const gpu.Instance3d = c.list[0..1];
        const gloss = look.gloss != 0 and c.count == 0;
        if (gloss) {
            // A low sun behind the camera, whose highlight on the sphere is near its centre, and three point lights.
            const metal: f32 = if (look.gloss == 2) 1 else 0;
            c.list[0] = .{ .mesh = c.gloss_plane, .metallic = metal, .roughness = 0.045 };
            c.list[1] = .{ .mesh = c.gloss_sphere, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 6, 0), .rotation = g3.Quat.identity, .scale = Vec3.splat(1) }), .metallic = metal, .roughness = 0.045 };
            instances = c.list[0..2];
            c.lights[0] = .{ .position = .{ -9, 12, 12 }, .range = 60, .color = .{ 1, 0.95, 0.85 }, .intensity = 400 };
            c.lights[1] = .{ .position = .{ 10, 9, 14 }, .range = 60, .color = .{ 0.8, 0.9, 1 }, .intensity = 300 };
            c.lights[2] = .{ .position = .{ 0, 2, 6 }, .range = 30, .color = .{ 1, 1, 1 }, .intensity = 60 };
        }
        if (!look.ground) instances = instances[1..];
        var post: gpu.PostParams = .{ .bloom = if (gloss) .{ .threshold = 0.9, .intensity = 0 } else look.bloom };
        if (look.fx) {
            const phase = @mod(t, 2.0) / 2.0;
            c.shock_settings = .{ .center = .{ 0.5, 0.45 }, .radius = 0.05 + 0.4 * phase, .width = 0.05, .strength = 0.05 * (1 - phase) };
            post.effects = c.effectList();
        }
        const imp_on = look.impostors and c.imp != null;
        c.imp_settings.blend_directions = look.blend;
        c.imp_glow = look.glow;
        if (imp_on) c.fillImpostors();
        var shadows: ?gpu.Shadows3d = .{ .cascades = 2, .sun_resolution = 1024, .light_resolution = 512, .spots = 1, .points = 1 };
        var ao: ?gpu.Ao3d = .{ .radius = 1.2, .intensity = 1.6, .quality = .medium };
        var dof: ?gpu.Dof3d = if (look.dof) .{ .focus = .{ .band = .{ .center = 0.55, .half_width = 0.1, .falloff = 0.3 } }, .max_radius = 9, .quality = .medium } else null;
        var fog: ?gpu.Fog3d = null;
        switch (look.scene) {
            .classic => {},
            .rich => {
                // What the game wants, limited by the preset: the call sites of docs/host.md "Graphics presets".
                const preset = c.preset.?;
                shadows = preset.shadows(richShadows());
                ao = preset.ao(richAo());
                dof = preset.dof(richDof());
                fog = preset.fog(richFog(t));
            },
            .phone => {
                shadows = null;
                ao = null;
            },
        }
        // The rain at resss04's phone-tier settings (its `Rain` defaults and 25 m by 13 m volume, no occlusion map), over the crowd's ground.
        const raining = look.rain != .off and c.rain_ready;
        var effects: []const gpu.SceneEffect3d = if (imp_on) &c.imp_effects else &.{};
        var wet: ?gpu.Wet3d = null;
        if (raining) {
            c.rain_settings = .{
                .intensity = 0.68,
                .time = t,
                .volume = .{ .half_extent = .{ 25, 25 }, .height = 13, .center = .{ 0, 0 } },
                .occlusion = null,
                .drops = .{ .density = 0.1, .opacity = 0.38, .glow = 0.055, .drop_length = 1.13, .color = .{ 0.67, 0.51, 0.43 } },
            };
            if (look.rain != .wet) {
                var n: usize = 0;
                if (imp_on) {
                    c.rain_effects[0] = c.imp_effects[0];
                    n = 1;
                }
                c.rain_effects[n] = c.rain_fx.effect(&c.rain_settings);
                effects = c.rain_effects[0 .. n + 1];
            }
            if (look.rain != .streaks) {
                var settings = c.rain_settings.wetFor(.{});
                // Measurement switches, both through settings the shader already reads: no glint widening and no puddle sky reflection, and the cheap
                // wetness (no puddle noise, ripples or map lookup), which is also what the `low` and `medium` levels give.
                if (!look.wet_light) {
                    settings.light_size = 0;
                    settings.puddles.reflect = 0;
                }
                if (!look.wet_cover) settings.quality = .cheap;
                wet = gpu.GraphicsPreset.of(look.rain_level).wet(settings);
            }
        }
        c.layers = .{
            .post_world,
            .{ .scene3d = .{
                .camera = if (gloss) c.glossCamera(look.gloss == 3) else c.camera(),
                .clear = .{ .color_depth = night_sky },
                .lighting = .{
                    .sun = if (gloss)
                        .{ .direction = .{ 0.02, -0.16, -0.987 }, .color = .{ 1, 0.96, 0.9 }, .intensity = 2.5 }
                    else
                        .{ .direction = .{ -0.5, -0.7, -0.35 }, .color = .{ 0.55, 0.65, 1 }, .intensity = 0.22 },
                    .ambient = .{ .hemisphere = .{ .sky = .{ 0.16, 0.22, 0.45 }, .ground = .{ 0.06, 0.07, 0.1 } } },
                },
                .instances = instances,
                .vat_instances = if (imp_on) &.{} else c.units[0..c.count],
                .effects = effects,
                .wet = wet,
                .ao = ao,
                .dof = dof,
                .fog = fog,
                .lights = c.lights[0..light_count],
                .shadows = shadows,
                .distance_fog = look.fog,
            } },
            .{ .post = post },
            .{ .world = look.overlay },
        };
        return .{ .layers = c.layers[0 .. if (look.overlay.len == 0) 3 else 4], .clear = night_sky };
    }
};

const night_sky: host.ui.draw.Color = .{ .r = 6, .g = 8, .b = 16, .a = 255 };

// ---------------------------------------------------------------------------------------------------------------- live scenes

/// The settings `live.set` changes while the scene presents to the window.
const LiveOpts = struct {
    units: u32 = impostor_units,
    lights: u32 = light_total,
    light_range: f32 = 1,
    cards: bool = false,
    blend: bool = false,
    glow: bool = false,
    fog: enum { off, point, depth, radial } = .off,
    fog_start: f32 = 10,
    fog_end: f32 = 36,
    /// Turn the crowd about the vertical axis, so facings change (the blend and the glow show).
    spin: bool = false,
    /// The rain (resss04's phone tier): off, the wet surfaces alone, the streaks alone, or both.
    rain: RainMode = .off,
    /// The graphics level of the rain's wet surfaces: high (the full wetness), medium or low (the cheap one).
    preset: gpu.GraphicsLevel = .high,
    /// The world's height in pixels (`PostConfig.pixel_height`; 0: the surface's) and whether it is HDR: resss04's phone tier is 360 and no HDR.
    px: u32 = 0,
    hdr: bool = true,
    /// The glossy plane and sphere (`gloss=`): 0 off, 1 a dielectric, 2 a metal, 3 a dielectric through a narrow lens.
    gloss: u8 = 0,
    ground: bool = true,
    wet_cover: bool = true,
    wet_light: bool = true,
    /// The bloom levels of the post (`PostConfig.bloom_mips`; 0 turns bloom off); null keeps the medium tier's.
    bloom_mips: ?u8 = null,
};

/// A scene that presents to the real window, so `Config.android.surface_scale` and a phone's touch are in play. Drawn through `gk-ctl`:
/// `get live` reports it, `call live.set key=value ...` changes it, `get gpu` reads the GPU time, `shot` captures the frame. The mode is `live`
/// (the impostor test's phone scene: lights and bloom, cards or models) or `live-night` (the classic night scene with shadows and AO).
const Live = struct {
    c: *Crowd3d,
    night: bool,
    opts: LiveOpts = .{},
    t: f32 = 0,
    frames: u64 = 0,
    /// Frames since the last `live.set` whose 3D scene drew nothing: a frame the drawer's plan of the swapchain size got wrong.
    scene_missed: u64 = 0,
    marks: [8 + 4]gpu.World = undefined,
    last_window: [2]f32 = .{ 0, 0 },
    /// The gamepad check (GKIT-78): the pad the game opened, what it last pressed and how it rumbled.
    pad: ?*sdl.SDL_Gamepad = null,
    pad_id: sdl.SDL_JoystickID = 0,
    pad_name: [64]u8 = @splat(0),
    pad_button: [24]u8 = @splat(0),
    pad_presses: u32 = 0,
    pad_added: u32 = 0,
    pad_removed: u32 = 0,
    pad_trigger: i16 = 0,
    pad_stick: [2]i16 = .{ 0, 0 },
    pad_rumbles: u32 = 0,
    touch_downs: u32 = 0,
    trigger_high: bool = false,
    /// The UI navigation check (C6): the pad and keys through `host.pad`, and what `Controls.nav` would be asked.
    pads: host.pad.Pads = .init(.{ .open = false }),
    nav: host.pad.Navigator = .{},
    nav_steps: u32 = 0,
    nav_repeats: u32 = 0,
    nav_last: [24]u8 = @splat(0),
    back_taken: u32 = 0,
    back_dropped: u32 = 0,
    notify: Notify = .{},
    /// Seconds the next frame stops the game thread for (`live.set freeze=`): the ANR check of docs/analytics.md "Vendor kills and ANRs".
    freeze_s: f32 = 0,

    fn create(gpa: std.mem.Allocator, ctx: *host.app.Context, night: bool) !*Live {
        const l = try gpa.create(Live);
        errdefer gpa.destroy(l);
        l.* = .{ .c = undefined, .night = night };
        l.c = try Crowd3d.create(gpa, ctx.device, if (night) .{ .night = true, .live = true } else .{ .phone = true, .live = true });
        errdefer l.c.destroy();
        liveCtx = ctx;
        try ctx.agent.registerQuery("live", l, query);
        try ctx.agent.registerAction("live.set", l, set_spec, setAction);
        try ctx.agent.registerAction("live.report", l, report_spec, reportAction);
        try l.notify.register(ctx);
        return l;
    }

    fn destroy(l: *Live, gpa: std.mem.Allocator) void {
        l.c.destroy();
        gpa.destroy(l);
    }

    fn tick(l: *Live, dt: f32) void {
        l.t += dt;
        if (l.nav.update(dt)) |step| l.noteNav(step, true);
    }

    /// One action `Controls.nav` would get: logged, counted and kept as `nav.last` in `get live`.
    fn noteNav(l: *Live, step: host.pad.Step, repeat: bool) void {
        if (repeat) l.nav_repeats += 1 else l.nav_steps += 1;
        const text = std.fmt.bufPrint(&l.nav_last, "{s}{s}{s}", .{ @tagName(step.nav), if (step.down) "" else " up", if (step.from_key) " key" else "" }) catch l.nav_last[0..0];
        l.nav_last[text.len] = 0;
        log("NAV {s}{s}", .{ text, if (repeat) " (repeat)" else "" });
    }

    fn square(x: f32, y: f32, w: f32, h: f32, c: host.ui.draw.Color) gpu.World {
        return .{ .solid = .{ .dst = .{ .x = x, .y = y, .w = w, .h = h }, .tint = c } };
    }

    fn frame(l: *Live, ctx: *host.app.Context) !void {
        l.notify.poll();
        if (l.freeze_s > 0) {
            const stop_ms: u32 = @intFromFloat(l.freeze_s * 1000);
            l.freeze_s = 0;
            log("FREEZE {d} ms start", .{stop_ms});
            sdl.SDL_Delay(stop_ms);
            log("FREEZE end", .{});
        }
        const c = l.c;
        const px = ctx.metrics.pixels;
        l.last_window = px;
        c.aspect = px[0] / @max(px[1], 1);
        // A frame at the window's edge and one mark for each held contact, in window pixels: where a touch lands is where the mark is.
        const edge = 3;
        var n: usize = 0;
        const red: host.ui.draw.Color = .{ .r = 255, .g = 60, .b = 60, .a = 255 };
        const white: host.ui.draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
        l.marks[n] = square(0, 0, px[0], edge, red);
        l.marks[n + 1] = square(0, px[1] - edge, px[0], edge, red);
        l.marks[n + 2] = square(0, 0, edge, px[1], red);
        l.marks[n + 3] = square(px[0] - edge, 0, edge, px[1], red);
        n += 4;
        const held = ctx.fingers.active();
        for (held.items[0..held.len]) |f| {
            if (n == l.marks.len) break;
            l.marks[n] = square(f.pos.x - 24, f.pos.y - 24, 48, 48, white);
            n += 1;
        }
        const o = l.opts;
        c.pose(if (o.gloss != 0 and !l.night) 0 else o.units, l.t);
        if (o.spin) for (c.units[0..c.count], 0..) |*u, i| {
            const turn = l.t * 1.2 + @as(f32, @floatFromInt(i)) * 0.7;
            u.world = trsTurn(u.world, turn);
        };
        const lamp = ground(2 * @sin(l.t * 0.37), -6 + 3 * @sin(l.t * 0.45));
        const look: Look = .{
            .scene = if (l.night) .classic else .phone,
            .impostors = o.cards and !l.night,
            .blend = o.blend,
            .glow = o.glow,
            .lights = if (o.gloss != 0 and !l.night) 3 else o.lights,
            .light_range = o.light_range,
            .rain = if (o.gloss != 0 and !l.night) .off else o.rain,
            .gloss = if (l.night) 0 else o.gloss,
            .ground = o.ground,
            .wet_cover = o.wet_cover,
            .wet_light = o.wet_light,
            .rain_level = o.preset,
            .fog = switch (o.fog) {
                .off => null,
                .point => .{ .color = .{ 0.03, 0.04, 0.10 }, .start = o.fog_start, .end = o.fog_end, .distance = .around_point, .point = .{ lamp[0], 0, lamp[1] } },
                .depth => .{ .color = .{ 0.03, 0.04, 0.10 }, .start = 100 + o.fog_start, .end = 100 + o.fog_end, .distance = .depth },
                .radial => .{ .color = .{ 0.03, 0.04, 0.10 }, .start = 100 + o.fog_start, .end = 100 + o.fog_end, .distance = .radial },
            },
            .overlay = l.marks[0..n],
        };
        const fr = c.frame(l.t, look);
        _ = c.drawer.present(ctx.window, fr) catch |err| {
            if (err == error.SwapchainUnavailable) return;
            return err;
        };
        l.frames += 1;
        if (c.drawer.scene3dStats().draws == 0) l.scene_missed += 1;
        host.agent.captureFrame(ctx, &c.drawer, fr);
    }

    /// Pad events and touches. A pad button plays the next of the four standard haptic effects, the right trigger past half a one-shot buzz, and
    /// a touch the heavy click, so `host.haptics` shows which device (the pad or the phone) it goes to.
    fn event(l: *Live, e: host.app.Event) void {
        const ev = switch (e) {
            .sdl => |ev| ev,
            .finger => |f| {
                if (f.phase == .down) {
                    l.touch_downs += 1;
                    host.haptics.play(3);
                    const hs = host.haptics.stats();
                    log("TOUCH down {d} at {d:.0},{d:.0} device={s} haptics requested={d} performed={d} failed={d} (the haptic goes to the device used last)", .{ f.id, f.pos.x, f.pos.y, @tagName(f.device), hs.requested, hs.performed, hs.failed });
                }
                return;
            },
            // The Android Back key, which some pads send for B as well as the button: go back once.
            .back => {
                if (l.nav.systemBack()) {
                    l.back_taken += 1;
                    log("BACK taken", .{});
                } else {
                    l.back_dropped += 1;
                    log("BACK dropped: the pad's cancel button did it", .{});
                }
                return;
            },
            else => return,
        };
        if (l.pads.feed(ev)) |pad_event| {
            if (l.nav.pad(pad_event)) |step| l.noteNav(step, false);
            switch (pad_event) {
                .button => |b| if (b.button == .east and b.down) log("PAD cancel (east) pressed; back taken {d} dropped {d}", .{ l.back_taken, l.back_dropped }),
                else => {},
            }
        }
        if (l.nav.key(ev)) |step| l.noteNav(step, false);
        switch (ev.type) {
            sdl.SDL_EVENT_GAMEPAD_ADDED => {
                l.pad_added += 1;
                if (l.pad == null) {
                    l.pad = sdl.SDL_OpenGamepad(ev.gdevice.which);
                    if (l.pad) |pad| {
                        l.pad_id = ev.gdevice.which;
                        const name = cstr(sdl.SDL_GetGamepadName(pad));
                        const n = @min(name.len, l.pad_name.len - 1);
                        @memcpy(l.pad_name[0..n], name[0..n]);
                        l.pad_name[n] = 0;
                        log("PAD added {s} (id {d}, type {d})", .{ name, ev.gdevice.which, sdl.SDL_GetGamepadType(pad) });
                    } else log("PAD open failed: {s}", .{sdl.SDL_GetError()});
                }
            },
            sdl.SDL_EVENT_GAMEPAD_REMOVED => {
                l.pad_removed += 1;
                if (l.pad != null and l.pad_id == ev.gdevice.which) {
                    sdl.SDL_CloseGamepad(l.pad);
                    l.pad = null;
                    log("PAD removed", .{});
                }
            },
            sdl.SDL_EVENT_GAMEPAD_BUTTON_DOWN => {
                const name = cstr(sdl.SDL_GetGamepadStringForButton(@intCast(ev.gbutton.button)));
                const n = @min(name.len, l.pad_button.len - 1);
                @memcpy(l.pad_button[0..n], name[0..n]);
                l.pad_button[n] = 0;
                l.pad_presses += 1;
                const effect = 1 + (l.pad_presses - 1) % 4;
                host.haptics.play(effect);
                const hs = host.haptics.stats();
                log("PAD button {s} (press {d}) -> haptic effect {d}; haptics requested={d} performed={d} failed={d}", .{ name, l.pad_presses, effect, hs.requested, hs.performed, hs.failed });
            },
            sdl.SDL_EVENT_GAMEPAD_AXIS_MOTION => {
                const axis = ev.gaxis.axis;
                if (axis == sdl.SDL_GAMEPAD_AXIS_RIGHT_TRIGGER) {
                    l.pad_trigger = ev.gaxis.value;
                    const high = ev.gaxis.value > 16000;
                    if (high and !l.trigger_high) {
                        host.haptics.oneShot(120, null);
                        l.pad_rumbles += 1;
                        const hs = host.haptics.stats();
                        log("PAD right trigger {d} -> one-shot 120 ms; haptics requested={d} performed={d} failed={d}", .{ ev.gaxis.value, hs.requested, hs.performed, hs.failed });
                    } else if (high != l.trigger_high) log("PAD right trigger released ({d})", .{ev.gaxis.value});
                    l.trigger_high = high;
                } else if (axis == sdl.SDL_GAMEPAD_AXIS_LEFTX or axis == sdl.SDL_GAMEPAD_AXIS_LEFTY) {
                    const i: usize = if (axis == sdl.SDL_GAMEPAD_AXIS_LEFTX) 0 else 1;
                    const before = @max(@abs(l.pad_stick[0]), @abs(l.pad_stick[1])) > 12000;
                    l.pad_stick[i] = ev.gaxis.value;
                    const after = @max(@abs(l.pad_stick[0]), @abs(l.pad_stick[1])) > 12000;
                    if (before != after) log("PAD left stick {s} (x={d} y={d})", .{ if (after) "past 12000" else "back to centre", l.pad_stick[0], l.pad_stick[1] });
                }
            },
            else => {},
        }
    }

    fn trsTurn(m: Mat4, turn: f32) Mat4 {
        return Mat4.fromTrs(.{ .translation = Vec3.init(m.m[12], m.m[13], m.m[14]), .rotation = g3.Quat.fromAxisAngle(Vec3.unit_y, turn), .scale = Vec3.splat(0.8) });
    }

    fn query(userdata: ?*anyopaque, w: *std.Io.Writer) anyerror!void {
        const l: *Live = @ptrCast(@alignCast(userdata.?));
        const o = l.opts;
        const sw = l.c.drawer.swapchain;
        try w.print("{{\"scene\":\"{s}\",\"frames\":{d},\"scene_missed\":{d},\"window\":[{d},{d}],\"swapchain\":[{d},{d}],\"surface_scale\":{d:.3},\"surface_active\":{},", .{
            if (l.night) "night" else "phone",
            l.frames,
            l.scene_missed,
            @as(u32, @intFromFloat(l.last_window[0])),
            @as(u32, @intFromFloat(l.last_window[1])),
            sw.width,
            sw.height,
            host.surface.scale(),
            host.surface.active(),
        });
        const stats = l.c.drawer.scene3dStats();
        try w.print("\"opts\":{{\"units\":{d},\"lights\":{d},\"light_range\":{d:.2},\"cards\":{},\"blend\":{},\"glow\":{},\"fog\":\"{s}\",\"fog_start\":{d:.1},\"fog_end\":{d:.1},\"spin\":{},\"rain\":\"{s}\",\"preset\":\"{s}\",\"px\":{d},\"hdr\":{},\"gloss\":{d},\"ground\":{},\"wet_cover\":{},\"wet_light\":{},", .{
            o.units, o.lights, o.light_range, o.cards, o.blend, o.glow, @tagName(o.fog), o.fog_start, o.fog_end, o.spin, @tagName(o.rain), @tagName(o.preset), o.px, o.hdr, o.gloss, o.ground, o.wet_cover, o.wet_light,
        });
        if (o.bloom_mips) |mips| try w.print("\"bloom_mips\":{d}}},", .{mips}) else try w.writeAll("\"bloom_mips\":null},");
        try w.print("\"draws\":{d},\"vat\":{d},\"lights_visible\":{d},\"lights_submitted\":{d},\"cluster_overflows\":{d},\"lights_dropped\":{d},\"fingers\":{d},", .{ stats.draws, stats.vat, stats.lights_visible, stats.lights_submitted, stats.cluster_overflows, stats.lights_dropped, if (liveCtx) |ctx| ctx.fingers.active().len else 0 });
        const hs = host.haptics.stats();
        try w.print("\"pad\":{{\"open\":{},\"name\":\"{s}\",\"added\":{d},\"removed\":{d},\"last_button\":\"{s}\",\"presses\":{d},\"trigger\":{d},\"stick\":[{d},{d}],\"trigger_rumbles\":{d}}},", .{
            l.pad != null, std.mem.sliceTo(&l.pad_name, 0), l.pad_added, l.pad_removed, std.mem.sliceTo(&l.pad_button, 0), l.pad_presses, l.pad_trigger, l.pad_stick[0], l.pad_stick[1], l.pad_rumbles,
        });
        try w.print("\"nav\":{{\"steps\":{d},\"repeats\":{d},\"last\":\"{s}\",\"slots\":{d},\"back_taken\":{d},\"back_dropped\":{d}}},", .{ l.nav_steps, l.nav_repeats, std.mem.sliceTo(&l.nav_last, 0), l.pads.count(), l.back_taken, l.back_dropped });
        try w.print("\"touch_downs\":{d},\"haptics\":{{\"requested\":{d},\"performed\":{d},\"failed\":{d},\"device\":\"{s}\"}}}}", .{ l.touch_downs, hs.requested, hs.performed, hs.failed, @tagName(hs.device) });
    }

    const set_spec: Agent.Spec = .{
        .description = "Change the live scene: KEY=VALUE pairs, all or none. scale (0.5 to 1, host.app.setSurfaceScale), units, lights (3 to 700), light_range, cards, blend, glow, spin (0 or 1), fog (off, point, depth, radial), fog_start, fog_end, rain (off, wet, streaks, both), preset (low, medium, high: the rain's wet surfaces), px (world height, 0 = the surface's), hdr (0 or 1), gloss (0 off, 1 a glossy dielectric plane and sphere, 2 metal, 3 dielectric through a 6 degree lens; the camera and lights are the scene's own), ground (0 or 1: 0 skips the large ground plane), wet_cover (0 or 1: 0 shades the rain's wetness cheaply, with no puddle noise, ripples or map lookup), wet_light (0 or 1: 0 drops the lights' glint widening and the puddles' sky reflection), bloom_mips (0 to 6: the bloom levels, 0 turns bloom off), freeze (seconds the next frame stops the game thread, 0 to 120).",
        .args = &.{.{ .name = "pairs", .type = "string", .required = true, .doc = "For example: scale=0.8 fog=point." }},
        .example = "gk-ctl call live.set scale=0.8 cards=1",
    };

    const report_spec: Agent.Spec = .{
        .description = "Log the scene's counters and the frame's GPU time over the last 120 frames, tagged with the argument (a script has no `get`: `call live.report TAG` after `wait_frames`).",
        .args = &.{.{ .name = "tag", .type = "string", .required = false, .doc = "A label for the line." }},
        .example = "gk-ctl call live.report ground0",
    };

    fn reportAction(userdata: ?*anyopaque, args: []const u8, w: *std.Io.Writer) anyerror!void {
        const l: *Live = @ptrCast(@alignCast(userdata.?));
        const stats = l.c.drawer.scene3dStats();
        const g = GpuSummary.read();
        var top: [160]u8 = undefined;
        const o = l.opts;
        log("LIVE REPORT tag={s} rain={s} ground={} wet_cover={} wet_light={} bloom_mips={?d} frames={d} missed={d} draws={d} vat={d} lights_visible={d} gpu_ms={d:.3} passes_ms={d:.3} top=[{s}]", .{
            args,         @tagName(o.rain), o.ground,       o.wet_cover,    o.wet_light, o.bloom_mips, l.frames, l.scene_missed, stats.draws, stats.vat, stats.lights_visible,
            if (g.on()) g.spanP50() else -1.0, if (g.on()) ms(g.passes_p50_ns) else -1.0, g.topText(&top),
        });
        try w.writeAll("{\"ok\":true}");
    }

    /// Parses every pair into a copy of the options first, so a bad pair changes nothing; only then are the options and the scale applied.
    fn setAction(userdata: ?*anyopaque, args: []const u8, w: *std.Io.Writer) anyerror!void {
        const l: *Live = @ptrCast(@alignCast(userdata.?));
        var next = l.opts;
        var scale: ?f32 = null;
        var freeze: f32 = 0;
        var it = std.mem.tokenizeAny(u8, args, " ,\t\r\n");
        while (it.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse return fail(w, "bad_args", "Use KEY=VALUE pairs: live.set scale=0.8.");
            const key = pair[0..eq];
            const value = pair[eq + 1 ..];
            if (eql(key, "fog")) {
                next.fog = std.meta.stringToEnum(@TypeOf(next.fog), value) orelse return fail(w, "bad_args", "fog is off, point, depth or radial.");
                continue;
            }
            if (eql(key, "rain")) {
                next.rain = std.meta.stringToEnum(RainMode, value) orelse return fail(w, "bad_args", "rain is off, wet, streaks or both.");
                continue;
            }
            if (eql(key, "preset")) {
                next.preset = std.meta.stringToEnum(gpu.GraphicsLevel, value) orelse return fail(w, "bad_args", "preset is low, medium or high.");
                continue;
            }
            const num = std.fmt.parseFloat(f32, value) catch return fail(w, "bad_args", "The value must be a number.");
            if (!std.math.isFinite(num)) return fail(w, "bad_args", "The value must be a finite number.");
            if (eql(key, "scale")) {
                if (!(num >= 0.5 and num <= 1)) return fail(w, "bad_args", "scale is 0.5 to 1.");
                scale = num;
            } else if (eql(key, "units")) {
                next.units = @intFromFloat(std.math.clamp(num, 1, @as(f32, Crowd3d.max_units)));
            } else if (eql(key, "lights")) {
                next.lights = @intFromFloat(std.math.clamp(num, 3, @as(f32, live_max_lights)));
            } else if (eql(key, "light_range")) {
                next.light_range = std.math.clamp(num, 0.1, 10);
            } else if (eql(key, "cards")) {
                next.cards = num != 0;
            } else if (eql(key, "blend")) {
                next.blend = num != 0;
            } else if (eql(key, "glow")) {
                next.glow = num != 0;
            } else if (eql(key, "spin")) {
                next.spin = num != 0;
            } else if (eql(key, "px")) {
                next.px = @intFromFloat(std.math.clamp(num, 0, 4096));
            } else if (eql(key, "hdr")) {
                next.hdr = num != 0;
            } else if (eql(key, "gloss")) {
                next.gloss = @intFromFloat(std.math.clamp(num, 0, 3));
            } else if (eql(key, "ground")) {
                next.ground = num != 0;
            } else if (eql(key, "wet_cover")) {
                next.wet_cover = num != 0;
            } else if (eql(key, "wet_light")) {
                next.wet_light = num != 0;
            } else if (eql(key, "bloom_mips")) {
                next.bloom_mips = @intFromFloat(std.math.clamp(num, 0, @as(f32, gpu.post_max_mips)));
            } else if (eql(key, "freeze")) {
                freeze = std.math.clamp(num, 0, 120);
            } else if (eql(key, "fog_start")) {
                next.fog_start = num;
            } else if (eql(key, "fog_end")) {
                next.fog_end = num;
            } else return fail(w, "bad_args", "Unknown key.");
        }
        if (next.px != l.opts.px or next.hdr != l.opts.hdr or next.bloom_mips != l.opts.bloom_mips) {
            l.c.drawer.setPostConfig(.{ .quality = .medium, .hdr = next.hdr, .pixel_height = next.px, .bloom_mips = next.bloom_mips }) catch return fail(w, "failed", "the post config was not applied");
        }
        l.opts = next;
        if (scale) |value| host.app.setSurfaceScale(value);
        l.freeze_s = freeze;
        l.scene_missed = 0;
        try w.writeAll("{\"ok\":true}");
    }

    fn eql(a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }

    fn cstr(text: [*c]const u8) []const u8 {
        return if (text == null) "?" else std.mem.span(text);
    }

    fn fail(w: *std.Io.Writer, code: []const u8, hint: []const u8) !void {
        try Agent.writeFailure(w, code, "bad live.set", hint);
    }
};

/// The 2D effects scene on the real window (`fx2d-live`): `get fx2d` reports what the last frame held and cost, `call fx2d.set KEY=VALUE ...`
/// changes what is drawn, `get gpu` reads the GPU time and `profile` the CPU scopes (`fx2d.build`, `drawer.prepare`, `drawer.encode`).
const Fx2dLive = struct {
    scene: *fx2d.Fx2d,
    opts: fx2d.Options = .{},
    frames: u64 = 0,
    stats: gpu.Stats = .{ .quads = 0, .draws = 0 },
    last_window: [2]f32 = .{ 0, 0 },

    fn create(gpa: std.mem.Allocator, ctx: *host.app.Context) !*Fx2dLive {
        const l = try gpa.create(Fx2dLive);
        errdefer gpa.destroy(l);
        l.* = .{ .scene = undefined };
        l.scene = try fx2d.Fx2d.create(gpa, std.Io.Threaded.global_single_threaded.io(), ctx.device);
        errdefer l.scene.destroy();
        try ctx.agent.registerQuery("fx2d", l, query);
        try ctx.agent.registerAction("fx2d.set", l, set_spec, setAction);
        return l;
    }

    fn destroy(l: *Fx2dLive, gpa: std.mem.Allocator) void {
        l.scene.destroy();
        gpa.destroy(l);
    }

    fn frame(l: *Fx2dLive, ctx: *host.app.Context) !void {
        const px = ctx.metrics.pixels;
        l.last_window = px;
        const t = @as(f32, @floatFromInt(l.frames)) / 60.0;
        const fr = try l.scene.frame(t, px, l.opts);
        l.stats = l.scene.drawer.present(ctx.window, fr) catch |err| {
            if (err == error.SwapchainUnavailable) return;
            return err;
        };
        l.frames += 1;
        host.agent.captureFrame(ctx, &l.scene.drawer, fr);
    }

    fn query(userdata: ?*anyopaque, w: *std.Io.Writer) anyerror!void {
        const l: *Fx2dLive = @ptrCast(@alignCast(userdata.?));
        const o = l.opts;
        const c = l.scene.counts;
        const s = l.stats;
        const sw = l.scene.drawer.swapchain;
        try w.print("{{\"scene\":\"fx2d\",\"frames\":{d},\"window\":[{d},{d}],\"swapchain\":[{d},{d}],\"surface_scale\":{d:.3},", .{ l.frames, @as(u32, @intFromFloat(l.last_window[0])), @as(u32, @intFromFloat(l.last_window[1])), sw.width, sw.height, host.surface.scale() });
        try w.print("\"opts\":{{\"blocks\":{d},\"materials\":{},\"kinds\":{d},\"trails\":{d},\"crits\":{d},\"beams\":{},\"text\":{},\"reward\":{},\"debris\":{d}}},", .{ o.blocks, o.materials, o.kinds, o.trails, o.crits, o.beams, o.text, o.reward, o.debris });
        try w.print("\"counts\":{{\"blocks\":{d},\"materials\":{d},\"particles\":{d},\"shapes\":{d},\"debris\":{d},\"labels\":{d}}},", .{ c.blocks, c.materials, c.particles, c.shapes, c.debris, c.labels });
        try w.print("\"stats\":{{\"quads\":{d},\"draws\":{d},\"vertices\":{d},\"vertex_upload_bytes\":{d},\"paint_upload_bytes\":{d},\"instance_upload_bytes\":{d},\"particle_upload_bytes\":{d},\"upload_bytes\":{d},\"uploads\":{d},\"instances\":{d},\"material_switches\":{d}}}}}", .{ s.quads, s.draws, s.vertices, s.vertex_upload_bytes, s.paint_upload_bytes, s.instance_upload_bytes, s.particle_upload_bytes, s.upload_bytes, s.uploads, s.instances, s.material_switches });
    }

    const set_spec: Agent.Spec = .{
        .description = "Change the 2D effects scene: KEY=VALUE pairs, all or none. blocks (0 to 63), trails (0 to 30), crits (0 to 30), debris (0 to 256), materials, beams, text, reward (0 or 1), kinds (1 heat, 2 cracks, 4 outline, 8 ward, added), scale (0.5 to 1, host.app.setSurfaceScale).",
        .args = &.{.{ .name = "pairs", .type = "string", .required = true, .doc = "For example: blocks=63 trails=0 materials=0." }},
        .example = "gk-ctl call fx2d.set trails=0 crits=0",
    };

    fn setAction(userdata: ?*anyopaque, args: []const u8, w: *std.Io.Writer) anyerror!void {
        const l: *Fx2dLive = @ptrCast(@alignCast(userdata.?));
        var next = l.opts;
        var scale: ?f32 = null;
        var it = std.mem.tokenizeAny(u8, args, " ,\t\r\n");
        while (it.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse return Live.fail(w, "bad_args", "Use KEY=VALUE pairs: fx2d.set trails=0.");
            const key = pair[0..eq];
            const num = std.fmt.parseFloat(f32, pair[eq + 1 ..]) catch return Live.fail(w, "bad_args", "The value must be a number.");
            if (!std.math.isFinite(num)) return Live.fail(w, "bad_args", "The value must be a finite number.");
            const count: u32 = @intFromFloat(std.math.clamp(num, 0, 4096));
            if (Live.eql(key, "scale")) {
                if (!(num >= 0.5 and num <= 1)) return Live.fail(w, "bad_args", "scale is 0.5 to 1.");
                scale = num;
            } else if (Live.eql(key, "blocks")) next.blocks = @min(count, fx2d.max_blocks) else if (Live.eql(key, "trails")) next.trails = @min(count, 30) else if (Live.eql(key, "crits")) next.crits = @min(count, 30) else if (Live.eql(key, "debris")) next.debris = @min(count, fx2d.max_debris) else if (Live.eql(key, "kinds")) next.kinds = @intCast(@min(count, 15)) else if (Live.eql(key, "materials")) next.materials = num != 0 else if (Live.eql(key, "beams")) next.beams = num != 0 else if (Live.eql(key, "text")) next.text = num != 0 else if (Live.eql(key, "labels")) next.labels = @min(count, fx2d.max_blocks) else if (Live.eql(key, "reward")) next.reward = num != 0 else return Live.fail(w, "bad_args", "Unknown key.");
        }
        l.opts = next;
        if (scale) |value| host.app.setSurfaceScale(value);
        try w.writeAll("{\"ok\":true}");
    }
};

/// The local notification check (GKIT-116.12, docs/host.md "Local notifications"): `get notify` reports the permission, the launch id and
/// the events heard; `call notify.request`, `call notify.schedule SECONDS [ID]` and `call notify.cancel_all` drive `host.notifications`.
const Notify = struct {
    var fake: host.notifications.Fake = .{};
    n: host.notifications.Notifications = host.notifications.Notifications.init(.none),
    events: u32 = 0,
    taps: u32 = 0,
    scheduled: u32 = 0,
    last_error: [32]u8 = @splat(0),

    fn register(self: *Notify, ctx: *host.app.Context) !void {
        self.n = host.notifications.Notifications.init(host.notifications.nativeBackend(&fake));
        self.n.start();
        try ctx.agent.registerQuery("notify", self, query);
        try ctx.agent.registerAction("notify.request", self, .{
            .description = "Show the system notification permission dialog (Android 13, iOS).",
            .example = "gk-ctl call notify.request",
        }, requestAction);
        try ctx.agent.registerAction("notify.schedule", self, .{
            .description = "Schedule one notification SECONDS from now with the id ID (default 1), then close the app and wait for it.",
            .args = &.{
                .{ .name = "seconds", .type = "number", .required = true, .doc = "1 to 86400." },
                .{ .name = "id", .type = "number", .doc = "The notification id; `get notify` reports it as launched_from after a tap." },
            },
            .example = "gk-ctl call notify.schedule 30 7",
        }, scheduleAction);
        try ctx.agent.registerAction("notify.cancel_all", self, .{
            .description = "Cancel every pending notification and clear the shade.",
            .example = "gk-ctl call notify.cancel_all",
        }, cancelAction);
    }

    fn poll(self: *Notify) void {
        while (self.n.poll()) |event| {
            self.events += 1;
            switch (event) {
                .permission => |p| log("NOTIFY permission {s}", .{@tagName(p)}),
                .tapped => |id| {
                    self.taps += 1;
                    log("NOTIFY tapped id={d}", .{id});
                },
            }
        }
    }

    fn query(userdata: ?*anyopaque, w: *std.Io.Writer) anyerror!void {
        const self: *Notify = @ptrCast(@alignCast(userdata.?));
        try w.print("{{\"permission\":\"{s}\",\"launched_from\":", .{@tagName(self.n.permission())});
        if (self.n.launchedFrom()) |id| try w.print("{d}", .{id}) else try w.writeAll("null");
        try w.print(",\"events\":{d},\"taps\":{d},\"scheduled\":{d},\"last_error\":\"{s}\"}}", .{ self.events, self.taps, self.scheduled, std.mem.sliceTo(&self.last_error, 0) });
    }

    fn requestAction(userdata: ?*anyopaque, _: []const u8, w: *std.Io.Writer) anyerror!void {
        const self: *Notify = @ptrCast(@alignCast(userdata.?));
        self.n.requestPermission();
        try w.writeAll("{\"ok\":true}");
    }

    fn scheduleAction(userdata: ?*anyopaque, args: []const u8, w: *std.Io.Writer) anyerror!void {
        const self: *Notify = @ptrCast(@alignCast(userdata.?));
        var it = std.mem.tokenizeAny(u8, args, " ,\t\r\n");
        const seconds = std.fmt.parseInt(u32, it.next() orelse "", 10) catch return Agent.writeFailure(w, "bad_args", "bad notify.schedule", "Use: notify.schedule SECONDS [ID].");
        const id = if (it.next()) |text| std.fmt.parseInt(u32, text, 10) catch return Agent.writeFailure(w, "bad_args", "bad notify.schedule", "ID is a number.") else 1;
        if (seconds == 0 or seconds > 86400) return Agent.writeFailure(w, "bad_args", "bad notify.schedule", "SECONDS is 1 to 86400.");
        self.n.defineChannel("devrun", "Device run", .default) catch {};
        self.n.schedule(.{ .id = id, .title = "GabKit device run", .body = "A local notification from host.notifications.", .when = .{ .after_seconds = seconds }, .channel = "devrun" }) catch |err| {
            const name = @errorName(err);
            const len = @min(name.len, self.last_error.len - 1);
            @memcpy(self.last_error[0..len], name[0..len]);
            return Agent.writeFailure(w, "schedule_failed", "the notification was not scheduled", @errorName(err));
        };
        self.scheduled += 1;
        log("NOTIFY scheduled id={d} in {d} s", .{ id, seconds });
        try w.writeAll("{\"ok\":true}");
    }

    fn cancelAction(userdata: ?*anyopaque, _: []const u8, w: *std.Io.Writer) anyerror!void {
        const self: *Notify = @ptrCast(@alignCast(userdata.?));
        self.n.cancelAll();
        try w.writeAll("{\"ok\":true}");
    }
};

var liveCtx: ?*host.app.Context = null;
const Agent = host.agent.Agent;

// ---------------------------------------------------------------------------------------------------------------- sharp scene

const sharp_art = 16;
const sharp_cols = 18;
const sharp_scale: f32 = 2.5;

const mushroom = [sharp_art][]const u8{
    "....kkkkkkkk....",
    "..kkrrrrrrrrkk..",
    ".krrrwwwrrrrrrk.",
    ".krrwwwwrrrwwrk.",
    "krrrwwwwrrwwwwrk",
    "krrrrwwrrrrwwrrk",
    "krrrrrrrrrrrrrrk",
    "krrwwrrrrrwwrrrk",
    ".kkkkkkkkkkkkkk.",
    "...kbbbbbbbbk...",
    "...kbbbbbbbbk...",
    "...kbbkbbkbbk...",
    "...kbbbbbbbbk...",
    "...kssbbbbssk...",
    "....kksssssk....",
    ".....kkkkkkk....",
};

fn paletteColor(c: u8) [4]u8 {
    return switch (c) {
        'k' => .{ 28, 20, 36, 255 },
        'r' => .{ 214, 52, 60, 255 },
        'w' => .{ 250, 244, 232, 255 },
        'b' => .{ 238, 214, 170, 255 },
        's' => .{ 178, 140, 106, 255 },
        else => .{ 0, 0, 0, 0 },
    };
}

/// The 32 x 16 art texture (sharp-demo's): the mushroom on the left and one-pixel stripes on the right.
fn sharpAtlas() [32 * 16 * 4]u8 {
    var out: [32 * 16 * 4]u8 = undefined;
    for (0..16) |y| for (0..32) |x| {
        out[(y * 32 + x) * 4 ..][0..4].* = if (x < 16) paletteColor(mushroom[y][x]) else if ((x - 16) % 2 == 0 or y % 4 == 0) .{ 120, 220, 255, 255 } else .{ 16, 24, 56, 255 };
    };
    return out;
}

/// 500 pixel-art sprites at 2.5x, each drifting by fractions of a pixel (the case where `point` shimmers and `linear` blurs).
const SharpRig = struct {
    a: std.mem.Allocator,
    drawer: gpu.Drawer,
    target: gpu.Offscreen,
    texture: gpu.Texture,
    worlds: [sharp_sprites + 1]gpu.World = undefined,
    layers: [1]gpu.Layer = undefined,

    fn create(a: std.mem.Allocator, device: gpu.Device) !*SharpRig {
        const rig = try a.create(SharpRig);
        errdefer a.destroy(rig);
        rig.a = a;
        rig.drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 1024, .gpu_timing = true });
        errdefer rig.drawer.deinit();
        try rig.drawer.enableSharp();
        const pixels = sharpAtlas();
        rig.texture = try rig.drawer.loadRgba(&pixels, 32, 16, 32 * 4);
        errdefer rig.drawer.releaseTexture(rig.texture);
        rig.target = try gpu.Offscreen.init(device, view_w, view_h);
        return rig;
    }

    fn destroy(rig: *SharpRig) void {
        rig.drawer.wait() catch {};
        rig.drawer.releaseTexture(rig.texture);
        rig.target.deinit();
        rig.drawer.deinit();
        rig.a.destroy(rig);
    }

    fn pose(rig: *SharpRig, filter: gpu.Filter, t: f32) void {
        rig.worlds[0] = .{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = view_w, .h = view_h }, .tint = .{ .r = 34, .g = 38, .b = 52, .a = 255 } } };
        for (rig.worlds[1..], 0..) |*world, i| {
            const col: f32 = @floatFromInt(i % sharp_cols);
            const row: f32 = @floatFromInt(i / sharp_cols);
            const k: f32 = @floatFromInt(i);
            const src: host.ui.draw.Rect = .{ .x = if (i % 6 == 5) 16 else 0, .y = 0, .w = sharp_art, .h = sharp_art };
            world.* = .{ .sprite = .{
                .texture = rig.texture,
                .src = src,
                .dst = .{ .x = 2 + col * 40 + 2.5 * @sin(t * 0.9 + k * 0.37), .y = 8 + row * 56 + 3 * @cos(t * 0.7 + k * 0.53), .w = sharp_art * sharp_scale, .h = sharp_art * sharp_scale },
                .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
                .blend = .premultiplied_alpha,
                .filter = filter,
            } };
        }
    }

    fn frame(rig: *SharpRig) gpu.Frame {
        rig.layers[0] = .{ .world = &rig.worlds };
        return .{ .clear = .{ .r = 0, .g = 0, .b = 0, .a = 255 }, .layers = &rig.layers };
    }
};

/// The 2D effects scene and the offscreen target the timed `fx2d` job draws into.
const Fx2dRig = struct {
    a: std.mem.Allocator,
    scene: *fx2d.Fx2d,
    target: gpu.Offscreen,
    /// CPU time of building each measured frame (`Fx2d.frame`), before the drawer sees it.
    build: [measure_frames]u64 = undefined,

    fn create(a: std.mem.Allocator, io: std.Io, device: gpu.Device) !*Fx2dRig {
        const rig = try a.create(Fx2dRig);
        errdefer a.destroy(rig);
        rig.* = .{ .a = a, .scene = undefined, .target = undefined };
        rig.scene = try fx2d.Fx2d.create(a, io, device);
        errdefer rig.scene.destroy();
        rig.target = try gpu.Offscreen.init(device, view_w, view_h);
        return rig;
    }

    fn destroy(rig: *Fx2dRig) void {
        rig.target.deinit();
        rig.scene.destroy();
        rig.a.destroy(rig);
    }
};

// ---------------------------------------------------------------------------------------------------------------- the runner

const Job = union(enum) { crowd: u32, post, x8, x7, x6, x5, text, presets, impostor, sharp, fx2d };

const Runner = struct {
    gpa: std.mem.Allocator,
    counter: *Counter,
    env: Env,
    device: gpu.Device,
    report: Report = .{},
    jobs: [16]Job = undefined,
    job_count: usize = 0,
    job: usize = 0,
    crowd: ?*Crowd3d = null,
    sharp_rig: ?*SharpRig = null,
    fx_rig: ?*Fx2dRig = null,
    /// The case in progress of a job that has several (a graphics setting, a way to draw the crowd, a filter).
    case: u32 = 0,
    /// The crowd job in progress: the frame it is on and what each measured frame cost.
    frame_i: u32 = 0,
    wall: [measure_frames]u64 = undefined,
    prepare: [measure_frames]u64 = undefined,
    encode: [measure_frames]u64 = undefined,
    gpu_wait: [measure_frames]u64 = undefined,
    allocs: [measure_frames]u32 = undefined,
    measured: u32 = 0,
    aborted: bool = false,
    profile: gpu.Profile = .{ .clock = cpuNs },
    /// The largest crowd that ran inside the frame budget; 0 until one does.
    last_ok: u32 = 0,
    crowd_stopped: bool = false,
    started_ns: u64 = 0,
    done: bool = false,

    fn init(gpa: std.mem.Allocator, counter: *Counter, env: Env, device: gpu.Device) Runner {
        var r: Runner = .{ .gpa = gpa, .counter = counter, .env = env, .device = device };
        r.plan();
        return r;
    }

    fn add(r: *Runner, job: Job) void {
        r.jobs[r.job_count] = job;
        r.job_count += 1;
    }

    fn addNew(r: *Runner) void {
        r.add(.presets);
        r.add(.impostor);
        r.add(.sharp);
    }

    fn addOlder(r: *Runner) void {
        for (counts) |n| r.add(.{ .crowd = n });
        r.add(.post);
        r.add(.x8);
        r.add(.x7);
        r.add(.x6);
        r.add(.x5);
        r.add(.text);
    }

    /// A mode that is not in `modes` or `crowd:N` is a failure, so the run ends with `failures=1` and no jobs.
    fn plan(r: *Runner) void {
        const mode = r.env.mode;
        if (!validMode(mode)) {
            r.report.failures += 1;
            log("unknown mode '{s}'", .{mode});
            return;
        }
        if (mode.len == 0 or std.mem.eql(u8, mode, "new")) {
            r.addNew();
        } else if (std.mem.eql(u8, mode, "all")) {
            r.addNew();
            r.addOlder();
        } else if (std.mem.eql(u8, mode, "presets")) r.add(.presets) else if (std.mem.eql(u8, mode, "impostor")) r.add(.impostor) else if (std.mem.eql(u8, mode, "sharp")) r.add(.sharp) else if (std.mem.eql(u8, mode, "crowd")) {
            for (counts) |n| r.add(.{ .crowd = n });
        } else if (std.mem.startsWith(u8, mode, "crowd:")) {
            r.add(.{ .crowd = @min(std.fmt.parseInt(u32, mode["crowd:".len..], 10) catch unreachable, Crowd3d.max_units) });
        } else if (std.mem.eql(u8, mode, "post")) r.add(.post) else if (std.mem.eql(u8, mode, "x8")) r.add(.x8) else if (std.mem.eql(u8, mode, "x7")) r.add(.x7) else if (std.mem.eql(u8, mode, "x6")) r.add(.x6) else if (std.mem.eql(u8, mode, "x5")) r.add(.x5) else if (std.mem.eql(u8, mode, "text")) r.add(.text) else if (std.mem.eql(u8, mode, "fx2d")) r.add(.fx2d);
    }

    const modes = [_][]const u8{ "new", "all", "presets", "impostor", "sharp", "crowd", "post", "x8", "x7", "x6", "x5", "text", "fx2d" };

    fn validMode(mode: []const u8) bool {
        if (mode.len == 0) return true;
        for (modes) |m| if (std.mem.eql(u8, mode, m)) return true;
        if (std.mem.startsWith(u8, mode, "crowd:")) return if (std.fmt.parseInt(u32, mode["crowd:".len..], 10)) |_| true else |_| false;
        return false;
    }

    fn begin(r: *Runner) void {
        r.started_ns = wallNs();
        log("{s} BEGIN device={s} mode={s} jobs={d} gpu={s} driver={s} gpu_timing={s}", .{ "DEVRUN", r.env.model, r.env.mode, r.job_count, std.mem.span(r.device.name()), std.mem.span(sdl.SDL_GetGPUDeviceDriver(r.device.handle)), @tagName(gpu_timing.status()) });
    }

    fn finish(r: *Runner) void {
        r.releaseCrowd();
        r.report.print(r.env);
        log("{s} failures={d} seconds={d:.1}", .{ end_marker, r.report.failures, ms(wallNs() - r.started_ns) / 1000 });
        r.done = true;
    }

    fn releaseCrowd(r: *Runner) void {
        if (r.crowd) |c| c.destroy();
        r.crowd = null;
        if (r.sharp_rig) |rig| rig.destroy();
        r.sharp_rig = null;
        if (r.fx_rig) |rig| rig.destroy();
        r.fx_rig = null;
    }

    fn ensureCrowd(r: *Runner) !*Crowd3d {
        if (r.crowd) |c| return c;
        r.crowd = try Crowd3d.create(r.gpa, r.device, .{});
        return r.crowd.?;
    }

    /// One unit of work: one rendered frame of a crowd run, or a whole smaller scene. True once the sequence is over.
    fn step(r: *Runner) bool {
        if (r.done) return true;
        if (r.job >= r.job_count) {
            r.finish();
            return true;
        }
        const job = r.jobs[r.job];
        // The shared 3D state lives only across the crowd and post jobs.
        switch (job) {
            .crowd, .post, .presets, .impostor, .sharp, .fx2d => {},
            else => r.releaseCrowd(),
        }
        const finished = r.run(job) catch |err| blk: {
            r.report.fail(jobName(job), err);
            r.releaseCrowd();
            r.frame_i = 0;
            break :blk true;
        };
        if (finished) {
            // The rigs of the new scenes and the older crowd are never shared: each job starts from a rig of its own setup.
            if (job != .crowd and job != .post) r.releaseCrowd();
            r.job += 1;
            r.frame_i = 0;
            r.case = 0;
        }
        return false;
    }

    fn jobName(job: Job) []const u8 {
        return switch (job) {
            .crowd => "crowd",
            .post => "post",
            .x8 => "x8 2D lights",
            .x7 => "x7 frame wipe",
            .x6 => "x6 audio inserts",
            .x5 => "x5 particle materials",
            .text => "text",
            .presets => "presets",
            .impostor => "impostor",
            .sharp => "sharp",
            .fx2d => "fx2d",
        };
    }

    fn run(r: *Runner, job: Job) !bool {
        return switch (job) {
            .crowd => |n| r.runCrowd(n),
            .post => r.runPost(),
            .x8 => r.runLights(),
            .x7 => r.runWipe(),
            .x6 => r.runAudio(),
            .x5 => r.runParticles(),
            .presets => r.runPresets(),
            .impostor => r.runImpostor(),
            .sharp => r.runSharp(),
            .fx2d => r.runFx2d(),
            .text => blk: {
                r.report.row("| text | skipped | the text stress APK (dev.gabkit.textstress) covers prewarm and baked atlases |", .{});
                break :blk true;
            },
        };
    }

    fn shotPath(r: *Runner, buf: []u8, name: []const u8) ![:0]const u8 {
        return std.mem.printSentinel(buf, "{s}/{s}.png", .{ r.env.out_dir, name }, 0);
    }

    fn saveShot(r: *Runner, target: *gpu.Offscreen, name: []const u8) !void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try r.shotPath(&buf, name);
        try std.Io.Dir.cwd().createDirPath(r.env.io, r.env.out_dir);
        try target.writePng(r.gpa, path);
        log("shot {s}", .{path});
    }


    // ----------------------------------------------------------------------------------------------------- timed frames

    /// Renders one frame of the case in progress and times it: wall clock, CPU prepare and encode, Zig allocations, and (through the drawer's
    /// per-pass timing) the GPU. The GPU statistics restart when the warm-up ends, so they cover exactly the measured frames. True once
    /// `measure_frames` measured frames are in.
    fn timedRender(r: *Runner, drawer: *gpu.Drawer, target: gpu.Offscreen, frame_in: gpu.Frame) !bool {
        const n = r.frame_i;
        r.frame_i += 1;
        if (n == warm_frames) {
            gpu_timing.resetStats();
            r.measured = 0;
        }
        var frame = frame_in;
        frame.profile = &r.profile;
        const allocs_before = r.counter.calls();
        const start = wallNs();
        _ = try drawer.render(target, frame);
        const rendered = wallNs();
        try drawer.wait();
        const end = wallNs();
        if (n >= warm_frames) {
            const k = r.measured;
            r.wall[k] = end - start;
            r.prepare[k] = r.profile.times.prepare;
            r.encode[k] = r.profile.times.encode;
            r.gpu_wait[k] = end - rendered;
            r.allocs[k] = @intCast(r.counter.calls() - allocs_before);
            r.measured += 1;
        }
        return r.measured >= measure_frames;
    }

    /// One row of the GPU table for the measured frames: wall time, the frame's GPU span, the slowest passes, CPU time, draws and allocations.
    fn gpuRow(r: *Runner, scene: []const u8, variant: []const u8, units: usize, draws: usize, comptime notes_fmt: []const u8, notes_args: anytype) void {
        const m = r.measured;
        const g = GpuSummary.read();
        var top_buf: [240]u8 = undefined;
        var notes_buf: [260]u8 = undefined;
        const notes = std.fmt.bufPrint(&notes_buf, notes_fmt, notes_args) catch "";
        var alloc_sum: u64 = 0;
        var alloc_max: u32 = 0;
        for (r.allocs[0..m]) |a| {
            alloc_sum += a;
            alloc_max = @max(alloc_max, a);
        }
        r.report.gpuRow("| {s} | {s} | {d} | {d} | {d:.2} | {d:.2} | {d:.2} | {d:.2} | {d:.2} | {s} | {d:.2} | {d:.2} | {d} | {d} (max {d}) | {s}; gpu timing {s}, {d} frames |", .{
            scene,
            variant,
            units,
            m,
            ms(percentile(r.wall[0..m], 50)),
            ms(percentile(r.wall[0..m], 95)),
            g.spanP50(),
            g.spanP90(),
            ms(g.passes_p50_ns),
            g.topText(&top_buf),
            ms(percentile(r.prepare[0..m], 50)),
            ms(percentile(r.encode[0..m], 50)),
            draws,
            alloc_sum / @max(m, 1),
            alloc_max,
            notes,
            @tagName(g.state),
            g.frames,
        });
        if (alloc_max != 0) log("WARN {s} {s}: {d} Zig allocations in one measured frame (the budget is 0)", .{ scene, variant, alloc_max });
    }

    /// A case that failed is a row; the job goes on with the next case.
    fn caseFailed(r: *Runner, scene: []const u8, err: anyerror) void {
        r.report.fail(scene, err);
        r.releaseCrowd();
    }

    fn nextCase(r: *Runner) void {
        r.case += 1;
        r.frame_i = 0;
        r.measured = 0;
    }

    // ----------------------------------------------------------------------------------------------------- presets

    const preset_settings = [_]gpu.GraphicsSetting{ .low, .medium, .high, .auto };

    /// The night crowd scene at each graphics setting, one frame per call. Each setting gets a drawer of its own (made at its first frame), so
    /// its prepare calls build only what its level keeps.
    fn runPresets(r: *Runner) !bool {
        if (r.case >= preset_settings.len) return true;
        const setting = preset_settings[r.case];
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "presets {s}", .{@tagName(setting)}) catch "presets";
        const done = r.presetFrame(setting) catch |err| {
            r.caseFailed(name, err);
            r.nextCase();
            return r.case >= preset_settings.len;
        };
        if (done) r.nextCase();
        return done and r.case >= preset_settings.len;
    }

    /// True when the setting's case is finished.
    fn presetFrame(r: *Runner, setting: gpu.GraphicsSetting) !bool {
        if (r.frame_i == 0) {
            r.releaseCrowd();
            r.crowd = try Crowd3d.create(r.gpa, r.device, .{ .setting = setting });
        }
        const c = r.crowd.?;
        const look: Look = .{ .scene = .rich };
        const t = @as(f32, @floatFromInt(r.frame_i)) / 60.0;
        c.pose(preset_units, t);
        if (!try r.timedRender(&c.drawer, c.target, c.frame(t, look))) return false;
        const preset = c.preset.?;
        const stats = c.drawer.scene3dStats();
        var name_buf: [32]u8 = undefined;
        const shot_name = try std.fmt.bufPrint(&name_buf, "presets-{s}", .{@tagName(setting)});
        c.pose(preset_units, shot_time);
        _ = try c.drawer.render(c.target, c.frame(shot_time, look));
        try c.drawer.wait();
        try r.saveShot(&c.target, shot_name);
        var variant_buf: [48]u8 = undefined;
        const variant = try std.fmt.bufPrint(&variant_buf, "{s} -> level {s}", .{ @tagName(setting), @tagName(preset.level) });
        r.gpuRow("presets", variant, preset_units, stats.draws, "post {s}, world {d} px high, shadows {s}, AO {s}, DOF {s}, fog {s}; {d} shadow draws, {d} AO passes, {d} DOF passes, {d} lights visible", .{
            @tagName(c.drawer.postConfig().quality),
            c.drawer.worldPixels(view_w, view_h)[1],
            if (preset.shadow_limit != null) "on" else "off (slim shader)",
            if (preset.ao(Crowd3d.richAo())) |a| @tagName(a.quality) else "off",
            if (preset.dof(Crowd3d.richDof())) |d| @tagName(d.quality) else "off",
            @tagName(preset.fog(Crowd3d.richFog(0)).?.quality),
            stats.shadow_draws,
            stats.ao_passes,
            stats.dof_passes,
            stats.lights_visible,
        });
        r.releaseCrowd();
        return true;
    }

    // ----------------------------------------------------------------------------------------------------- impostor

    /// 1,000 enemies as VAT meshes (case 0), then as impostor cards (case 1), same poses, same lights, same camera.
    fn runImpostor(r: *Runner) !bool {
        if (r.case >= 2) return true;
        const done = r.impostorFrame(r.case == 1) catch |err| {
            r.caseFailed(if (r.case == 1) "impostor cards" else "impostor models", err);
            // The second case needs the rig the first built: after a failure both are over.
            r.case = 2;
            r.frame_i = 0;
            return true;
        };
        if (done) r.nextCase();
        return done and r.case >= 2;
    }

    fn impostorFrame(r: *Runner, cards: bool) !bool {
        if (r.frame_i == 0 and r.case == 0) {
            r.releaseCrowd();
            r.crowd = try Crowd3d.create(r.gpa, r.device, .{ .phone = true });
        }
        const c = r.crowd orelse return error.NoRig;
        const look: Look = .{ .scene = .phone, .impostors = cards };
        const t = @as(f32, @floatFromInt(r.frame_i)) / 60.0;
        c.pose(impostor_units, t);
        if (!try r.timedRender(&c.drawer, c.target, c.frame(t, look))) return false;
        const stats = c.drawer.scene3dStats();
        c.pose(impostor_units, shot_time);
        _ = try c.drawer.render(c.target, c.frame(shot_time, look));
        try c.drawer.wait();
        try r.saveShot(&c.target, if (cards) "impostor-cards" else "impostor-models");
        if (cards) {
            const imp = c.imp.?.stats(&c.drawer);
            r.gpuRow("impostor", "gk_impostor cards", impostor_units, stats.draws, "{d} submitted, {d} drawn, {d} impostor draws, {d} bytes of records; {d} VAT drawn", .{ imp.submitted, imp.drawn, imp.draws, imp.bytes, stats.vat });
        } else {
            r.gpuRow("impostor", "vertex-animated models", impostor_units, stats.draws, "{d} VAT drawn, {d} culled, {d} lights visible of {d}", .{ stats.vat, stats.culled, stats.lights_visible, stats.lights_submitted });
        }
        return true;
    }

    // ----------------------------------------------------------------------------------------------------- sharp

    const sharp_filters = [_]gpu.Filter{ .point, .linear, .sharp };

    /// 500 pixel-art sprites at 2.5x, drifting by fractions of a pixel, drawn with each filter.
    fn runSharp(r: *Runner) !bool {
        if (r.case >= sharp_filters.len) return true;
        const filter = sharp_filters[r.case];
        const done = r.sharpFrame(filter) catch |err| {
            var name_buf: [32]u8 = undefined;
            r.caseFailed(std.fmt.bufPrint(&name_buf, "sharp {s}", .{@tagName(filter)}) catch "sharp", err);
            r.nextCase();
            return r.case >= sharp_filters.len;
        };
        if (done) r.nextCase();
        if (done and r.case >= sharp_filters.len) {
            r.releaseCrowd();
            return true;
        }
        return false;
    }

    fn sharpFrame(r: *Runner, filter: gpu.Filter) !bool {
        if (r.sharp_rig == null) r.sharp_rig = try SharpRig.create(r.gpa, r.device);
        const rig = r.sharp_rig.?;
        const t = @as(f32, @floatFromInt(r.frame_i)) / 60.0;
        rig.pose(filter, t);
        if (!try r.timedRender(&rig.drawer, rig.target, rig.frame())) return false;
        const stats = try rig.drawer.render(rig.target, rig.frame());
        try rig.drawer.wait();
        var name_buf: [32]u8 = undefined;
        try r.saveShot(&rig.target, try std.fmt.bufPrint(&name_buf, "sharp-{s}", .{@tagName(filter)}));
        r.gpuRow("sharp", @tagName(filter), sharp_sprites, stats.draws, "{d} sprites at 2.5x ({d} px each)", .{ sharp_sprites, @as(usize, @intFromFloat(sharp_art * sharp_scale)) });
        return true;
    }

    // ----------------------------------------------------------------------------------------------------- fx2d

    const Fx2dVariant = struct { name: []const u8, options: fx2d.Options };
    const no_shapes: fx2d.Options = .{ .trails = 0, .crits = 0, .beams = false, .reward = false };
    const fx2d_variants = [_]Fx2dVariant{
        .{ .name = "full", .options = .{} },
        .{ .name = "no materials", .options = .{ .materials = false } },
        .{ .name = "no shapes", .options = no_shapes },
        .{ .name = "no text", .options = .{ .text = false } },
        .{ .name = "no debris", .options = .{ .debris = 0 } },
        .{ .name = "blocks, default material", .options = .{ .materials = false, .trails = 0, .crits = 0, .beams = false, .reward = false, .text = false, .debris = 0 } },
        .{ .name = "blocks, materials", .options = .{ .trails = 0, .crits = 0, .beams = false, .reward = false, .text = false, .debris = 0 } },
        .{ .name = "blocks, heat", .options = .{ .kinds = fx2d.kind.heat, .trails = 0, .crits = 0, .beams = false, .reward = false, .text = false, .debris = 0 } },
        .{ .name = "blocks, cracks", .options = .{ .kinds = fx2d.kind.cracks, .trails = 0, .crits = 0, .beams = false, .reward = false, .text = false, .debris = 0 } },
        .{ .name = "blocks, outline", .options = .{ .kinds = fx2d.kind.outline, .trails = 0, .crits = 0, .beams = false, .reward = false, .text = false, .debris = 0 } },
        .{ .name = "blocks, ward", .options = .{ .kinds = fx2d.kind.ward, .trails = 0, .crits = 0, .beams = false, .reward = false, .text = false, .debris = 0 } },
        .{ .name = "shapes only", .options = .{ .blocks = 0, .text = false, .debris = 0 } },
        .{ .name = "text only", .options = .{ .blocks = 0, .labels = fx2d.max_blocks, .trails = 0, .crits = 0, .beams = false, .reward = false, .debris = 0 } },
    };

    fn runFx2d(r: *Runner) !bool {
        if (r.case >= fx2d_variants.len) return true;
        const variant = fx2d_variants[r.case];
        const done = r.fx2dFrame(variant) catch |err| {
            r.caseFailed("fx2d", err);
            r.nextCase();
            return r.case >= fx2d_variants.len;
        };
        if (done) r.nextCase();
        if (done and r.case >= fx2d_variants.len) {
            r.releaseCrowd();
            return true;
        }
        return false;
    }

    fn fx2dFrame(r: *Runner, variant: Fx2dVariant) !bool {
        if (r.fx_rig == null) r.fx_rig = try Fx2dRig.create(r.gpa, r.env.io, r.device);
        const rig = r.fx_rig.?;
        const n = r.frame_i;
        const t = @as(f32, @floatFromInt(n)) / 60.0;
        const start = wallNs();
        const fr = try rig.scene.frame(t, .{ view_w, view_h }, variant.options);
        const built = wallNs() - start;
        const finished = try r.timedRender(&rig.scene.drawer, rig.target, fr);
        if (n >= warm_frames) rig.build[r.measured - 1] = built;
        if (!finished) return false;
        const stats = try rig.scene.drawer.render(rig.target, fr);
        try rig.scene.drawer.wait();
        var name_buf: [48]u8 = undefined;
        const slug = try std.fmt.bufPrint(&name_buf, "fx2d-{s}", .{variant.name});
        for (slug) |*c| if (c.* == ' ' or c.* == ',') {
            c.* = '-';
        };
        try r.saveShot(&rig.target, slug);
        const c = rig.scene.counts;
        r.gpuRow("fx2d", variant.name, stats.quads, stats.draws, "{d} verts, {d:.0} KB copied, {d} material switches, build p50 {d:.2} ms, {d} blocks ({d} with materials), {d} particles, {d} shapes, {d} debris, {d} labels", .{
            stats.vertices,
            @as(f64, @floatFromInt(stats.upload_bytes)) / 1024.0,
            stats.material_switches,
            ms(percentile(rig.build[0..r.measured], 50)),
            c.blocks,
            c.materials,
            c.particles,
            c.shapes,
            c.debris,
            c.labels,
        });
        return true;
    }

    // ----------------------------------------------------------------------------------------------------- crowd

    fn runCrowd(r: *Runner, units: u32) !bool {
        if (r.crowd_stopped) {
            r.report.row("| crowd | {d} | skipped | the ladder stopped at a frame over 100 ms |", .{units});
            return true;
        }
        const c = try r.ensureCrowd();
        if (r.frame_i == 0) {
            r.measured = 0;
            r.aborted = false;
        }
        const n = r.frame_i;
        r.frame_i += 1;
        if (n == warm_frames) gpu_timing.resetStats();
        const t = @as(f32, @floatFromInt(n)) / 60.0;
        const allocs_before = r.counter.calls();
        const start = wallNs();
        c.pose(units, t);
        var frame = c.frame(t, .{});
        frame.profile = &r.profile;
        _ = try c.drawer.render(c.target, frame);
        const rendered = wallNs();
        try c.drawer.wait();
        const end = wallNs();
        if (n >= warm_frames) {
            const k = r.measured;
            r.wall[k] = end - start;
            r.prepare[k] = r.profile.times.prepare;
            r.encode[k] = r.profile.times.encode;
            r.gpu_wait[k] = end - rendered;
            r.allocs[k] = @intCast(r.counter.calls() - allocs_before);
            r.measured += 1;
            if (end - start > slow_frame_ns) r.aborted = true;
        }
        if (r.measured < measure_frames and !r.aborted) return false;
        try r.finishCrowd(c, units);
        return true;
    }

    fn finishCrowd(r: *Runner, c: *Crowd3d, units: u32) !void {
        const m = r.measured;
        const stats = c.drawer.scene3dStats();
        const gpu_summary = GpuSummary.read();
        var top_buf: [200]u8 = undefined;
        var alloc_max: u32 = 0;
        var alloc_sum: u64 = 0;
        for (r.allocs[0..m]) |a| {
            alloc_max = @max(alloc_max, a);
            alloc_sum += a;
        }
        var name_buf: [32]u8 = undefined;
        const shot_name = try std.fmt.bufPrint(&name_buf, "crowd-{d}", .{units});
        // The shot: a fixed pose, rendered once more.
        c.pose(units, shot_time);
        _ = try c.drawer.render(c.target, c.frame(shot_time, .{}));
        try c.drawer.wait();
        try r.saveShot(&c.target, shot_name);
        r.report.row("| crowd | {d} | {d} | {d:.2} | {d:.2} | {d:.2} | {d:.2} | {d:.2} | {d} | {d} | {d} (max {d}) | {d} drawn, {d} culled, {d} lights visible of {d}; gpu frame p50 {d:.2} p90 {d:.2} ms over {d} frames, slowest passes {s}{s} |", .{
            units,
            m,
            ms(percentile(r.wall[0..m], 50)),
            ms(percentile(r.wall[0..m], 95)),
            ms(percentile(r.prepare[0..m], 50)),
            ms(percentile(r.encode[0..m], 50)),
            ms(percentile(r.gpu_wait[0..m], 50)),
            stats.draws,
            stats.shadow_draws,
            alloc_sum / @max(m, 1),
            alloc_max,
            stats.vat,
            stats.culled,
            stats.lights_visible,
            stats.lights_submitted,
            gpu_summary.spanP50(),
            gpu_summary.spanP90(),
            gpu_summary.frames,
            gpu_summary.topText(&top_buf),
            if (r.aborted) ", STOPPED: a frame took over 100 ms" else "",
        });
        if (alloc_max != 0) log("WARN crowd {d}: {d} Zig allocations in one measured frame (the budget is 0)", .{ units, alloc_max });
        if (r.aborted) r.crowd_stopped = true else r.last_ok = units;
    }

    // ----------------------------------------------------------------------------------------------------- post

    fn runPost(r: *Runner) !bool {
        const c = try r.ensureCrowd();
        const units: u32 = if (r.crowd_stopped and r.last_ok != 0) @min(r.last_ok, 1000) else 1000;
        const looks = [_]struct { name: []const u8, look: Look }{
            .{ .name = "post-bloom-off", .look = .{ .bloom = .{} } },
            .{ .name = "post-bloom", .look = .{ .bloom = .{ .threshold = 0.5, .intensity = 1.4 } } },
            .{ .name = "post-dof", .look = .{ .dof = true } },
            .{ .name = "post-game-effect", .look = .{ .fx = true } },
        };
        var samples: [20]u64 = undefined;
        for (looks) |entry| {
            c.pose(units, shot_time);
            for (0..4) |_| {
                _ = try c.drawer.render(c.target, c.frame(shot_time, entry.look));
                try c.drawer.wait();
            }
            for (&samples, 0..) |*s, i| {
                const t = shot_time + @as(f32, @floatFromInt(i)) / 60.0;
                c.pose(units, t);
                const start = wallNs();
                _ = try c.drawer.render(c.target, c.frame(t, entry.look));
                try c.drawer.wait();
                s.* = wallNs() - start;
            }
            c.pose(units, shot_time);
            _ = try c.drawer.render(c.target, c.frame(shot_time, entry.look));
            try c.drawer.wait();
            try r.saveShot(&c.target, entry.name);
            const stats = c.drawer.scene3dStats();
            r.report.row("| {s} | {d} | {d} | {d:.2} | {d:.2} | | | | {d} | {d} | | dof scenes {d}, dof passes {d} |", .{
                entry.name,
                units,
                samples.len,
                ms(percentile(&samples, 50)),
                ms(percentile(&samples, 95)),
                stats.draws,
                stats.shadow_draws,
                stats.dof_scenes,
                stats.dof_passes,
            });
        }
        return true;
    }

    // ----------------------------------------------------------------------------------------------------- x8

    fn runLights(r: *Runner) !bool {
        var counter = Counter.init(r.gpa);
        var drawer = try gpu.Drawer.init(counter.allocator(), r.device, .{ .max_quads = 512 });
        defer drawer.deinit();
        var shadows: Shadow2d = .{};
        defer shadows.deinit(r.device);
        defer drawer.releaseLightContributor(&shadows);
        try drawer.enableLighting(.{ .quality = .medium });
        var scene = lighting.Scene.init();
        var target = try gpu.Offscreen.init(r.device, lighting.width, lighting.height);
        defer target.deinit();
        try drawer.prepareLightContributor(shadows.contributor(&scene.settings), Shadow2d.hint);
        for ([_]usize{ lighting.colors.len, Shadow2d.max_lights }) |light_count| {
            for ([_]bool{ false, true }) |on| {
                for (0..6) |_| _ = try drawer.render(target, scene.frame(&shadows, on, 2.25, light_count));
                try drawer.wait();
                var samples: [31]u64 = undefined;
                var stats: gpu.Stats = undefined;
                const before = counter.calls();
                for (&samples) |*s| {
                    const start = wallNs();
                    stats = try drawer.render(target, scene.frame(&shadows, on, 2.25, light_count));
                    try drawer.wait();
                    s.* = wallNs() - start;
                }
                const allocated = counter.calls() - before;
                if (on and stats.light_contributors_skipped != 0) return error.ShadowsSkipped;
                r.report.row("| x8 {d} points, {s} | | {d} | {d:.2} | {d:.2} | | | | {d} | | {d} (per run) | {d} render passes, {d} upload bytes |", .{
                    light_count,
                    if (on) "shadows" else "no shadows",
                    samples.len,
                    ms(percentile(&samples, 50)),
                    ms(percentile(&samples, 95)),
                    stats.draws,
                    allocated,
                    stats.passes,
                    stats.upload_bytes,
                });
                if (allocated != 0) log("WARN x8: {d} Zig allocations over 31 frames (the budget is 0)", .{allocated});
            }
        }
        _ = try drawer.render(target, scene.frame(&shadows, true, 2.25, lighting.colors.len));
        try drawer.wait();
        try r.saveShot(&target, "x8-lights-shadows");
        return true;
    }

    // ----------------------------------------------------------------------------------------------------- x7

    fn runWipe(r: *Runner) !bool {
        const w = lighting.width;
        const h = lighting.height;
        var drawer = try gpu.Drawer.init(r.gpa, r.device, .{ .max_quads = 512 });
        defer drawer.deinit();
        try drawer.enableLighting(.{ .quality = .medium, .scale = 1 });
        try drawer.enablePost(.{ .quality = .medium });
        var wipe: gpu.edgewipe_effect.EdgeWipe = .{};
        defer wipe.deinit(r.device);
        defer drawer.releaseFrameEffect(&wipe);
        var settings: gpu.edgewipe_effect.EdgeWipe.Settings = .{};
        var list: [1]gpu.FrameEffect = .{wipe.effect(&settings)};
        var target = try gpu.Offscreen.init(r.device, w, h);
        defer target.deinit();
        var old_screen = lighting.Scene.init();
        var new_screen = lighting.Scene.init();
        var shadows: Shadow2d = .{};
        defer shadows.deinit(r.device);
        try drawer.prepareFrameEffect(list[0], .{ .drawable = .{ w, h }, .offscreen = true });
        try drawer.prepareSnapshot(0, .{ w, h });
        try drawer.warm(.{ .target = target });
        // This frame draws the old screen and its end is captured; the wipe is listed from the next frame on, which draws the new one.
        try drawer.captureFrame(0);
        _ = try drawer.render(target, old_screen.frame(&shadows, false, 1.0, lighting.colors.len));
        try drawer.wait();
        var samples: [31]u64 = undefined;
        var drawn: usize = 0;
        for (&samples, 0..) |*s, i| {
            settings = .{ .progress = @as(f32, @floatFromInt(i)) / (samples.len - 1), .angle_deg = 12, .amplitude_px = 28, .wavelength_px = 220, .band_px = 14, .band_color = .{ 0.35, 0.9, 0.5, 1 }, .shadow_px = 110, .shadow_alpha = 1 };
            var frame = new_screen.frame(&shadows, false, 4.0, lighting.colors.len);
            frame.frame_effects = &list;
            const start = wallNs();
            const stats = try drawer.render(target, frame);
            try drawer.wait();
            s.* = wallNs() - start;
            if (stats.frame_effects_skipped != 0) return error.WipeSkipped;
            drawn += stats.frame_effects;
            if (i == samples.len / 2) try r.saveShot(&target, "x7-wipe-mid");
        }
        if (drawn == 0) return error.WipeNeverDrawn;
        r.report.row("| x7 edge wipe {d}x{d} | | {d} | {d:.2} | {d:.2} | | | | | | | wipe drawn on {d} frames, none skipped |", .{ w, h, samples.len, ms(percentile(&samples, 50)), ms(percentile(&samples, 95)), drawn });
        return true;
    }

    // ----------------------------------------------------------------------------------------------------- x6

    fn runAudio(r: *Runner) !bool {
        const mixer = try audio.Mixer.init(r.gpa, .{ .clips = 2, .voices = 4, .buses = 2, .insert_buses = 2 });
        defer mixer.deinit();
        // Music (100 and 800 cycles per 4800 frames) on bus 0, a voice on bus 1: whole periods in a 0.1 s loop.
        var music: [4800]audio.Frame = undefined;
        var voice: [4800]audio.Frame = undefined;
        for (&music, &voice, 0..) |*m, *v, i| {
            const t: f32 = @floatFromInt(i);
            const low = 0.4 * @sin(2 * std.math.pi * 100 * t / 4800);
            const high = 0.3 * @sin(2 * std.math.pi * 800 * t / 4800);
            m.* = .{ low + high, low + high };
            const speech = 0.5 * @sin(2 * std.math.pi * 50 * t / 4800);
            v.* = .{ speech, speech };
        }
        const source: sdl.SDL_AudioSpec = .{ .format = sdl.SDL_AUDIO_F32, .channels = 2, .freq = audio.sample_rate };
        const music_clip = try mixer.loadPcm(source, std.mem.sliceAsBytes(&music), .{ .bus = 0 });
        const voice_clip = try mixer.loadPcm(source, std.mem.sliceAsBytes(&voice), .{ .bus = 1 });
        var filter = audio.defaults.lowpass.Instance.init(.{ .cutoff_hz = 20_000 });
        var ducker = audio.defaults.duck.Instance.init(.{ .threshold_db = -30, .depth_db = 12, .attack_ms = 20, .release_ms = 200 });
        _ = try mixer.addInsert(0, filter.insert(), .{ .order = 0 });
        _ = try mixer.addInsert(0, ducker.insert(), .{ .order = 1, .key_bus = 1 });
        _ = try mixer.play(music_clip, .{ .loop = true });
        var window: [4800]audio.Frame = undefined;
        var settle: [48_000]audio.Frame = undefined;
        // The mixer renders on this thread while the device is still paused: the same measurements as audio-demo's inserts check.
        const render_start = wallNs();
        mixer.renderOffline(&settle);
        mixer.renderOffline(&window);
        const open_ok = @abs(dbOf(amplitudeAt(&window, 1000) / 0.4)) < 0.3 and @abs(dbOf(amplitudeAt(&window, 8000) / 0.3)) < 0.3;
        for ([_]f32{ 8000, 4000, 2000, 1000 }) |hz| {
            filter.set(.cutoff_hz, hz);
            mixer.renderOffline(&window);
        }
        mixer.renderOffline(&settle);
        mixer.renderOffline(&window);
        const cut = -dbOf(amplitudeAt(&window, 8000) / 0.3);
        const kept = dbOf(amplitudeAt(&window, 1000) / 0.4);
        filter.set(.cutoff_hz, 20_000);
        mixer.renderOffline(&settle);
        const talking = (try mixer.play(voice_clip, .{ .loop = true })).?;
        mixer.renderOffline(settle[0..2400]);
        mixer.renderOffline(&window);
        const ducked = -dbOf(amplitudeAt(&window, 1000) / 0.4);
        _ = mixer.stop(talking);
        mixer.renderOffline(settle[0..14_400]);
        mixer.renderOffline(&window);
        const recovered = -dbOf(amplitudeAt(&window, 1000) / 0.4);
        const offline_ms = ms(wallNs() - render_start);
        if (!open_ok) return error.InsertsNotTransparent;
        if (cut < 30 or kept < -4) return error.LowPassOutOfRange;
        if (@abs(ducked - 12) > 0.5) return error.DuckDepthWrong;
        if (@abs(recovered) > 0.5) return error.DuckDidNotRecover;
        // Then the device for a second and a half: music under a falling cutoff, then ducked by the voice. Underrun counts are not
        // exposed by the mixer, so the failed device writes and dropped commands stand for them.
        try mixer.@"resume"();
        const live_start = wallNs();
        var voice_on: ?audio.VoiceHandle = null;
        while (wallNs() - live_start < 1500 * std.time.ns_per_ms) {
            const t = @as(f32, @floatFromInt(wallNs() - live_start)) / 1e9;
            filter.set(.cutoff_hz, 20_000 * std.math.pow(f32, 300.0 / 20_000.0, @min(t / 0.7, 1)));
            if (t > 0.7 and voice_on == null) voice_on = try mixer.play(voice_clip, .{ .loop = true, .volume = 0.6 });
            sdl.SDL_Delay(10);
        }
        if (voice_on) |v| _ = mixer.stop(v);
        sdl.SDL_Delay(200);
        const faults = mixer.insertFaults();
        const dropped = mixer.droppedCommands();
        const failed = mixer.failedWrites();
        r.report.row("| x6 audio inserts | | | | | | | | | | | low-pass cut 8 kHz by {d:.1} dB (kept 1 kHz within {d:.1} dB), duck {d:.2} dB then {d:.2} dB; offline render {d:.0} ms; live 1.5 s: insert faults {d}, dropped commands {d}, failed device writes {d}, underrun counter unavailable |", .{ cut, -kept, ducked, recovered, offline_ms, faults, dropped, failed });
        if (faults != 0 or dropped != 0) return error.AudioFailed;
        return true;
    }

    // ----------------------------------------------------------------------------------------------------- x5

    fn runParticles(r: *Runner) !bool {
        const Region = extern struct { page: u16, x: u16, y: u16, w: u16, h: u16, trim_x: u16, trim_y: u16, source_w: u16, source_h: u16, reserved: u16 = 0, pivot_x: f32, pivot_y: f32 };
        const Set = struct {
            pages: [1]struct { width: u32, height: u32 } = .{.{ .width = 48, .height = 64 }},
            regions: []const Region,
        };
        const regions = [_]Region{
            .{ .page = 0, .x = 0, .y = 0, .w = 48, .h = 64, .trim_x = 0, .trim_y = 0, .source_w = 48, .source_h = 64, .pivot_x = 24, .pivot_y = 32 },
            .{ .page = 0, .x = 4, .y = 6, .w = 20, .h = 24, .trim_x = 0, .trim_y = 0, .source_w = 20, .source_h = 24, .pivot_x = 10, .pivot_y = 12 },
        };
        const size = 384;
        var drawer = try gpu.Drawer.init(r.gpa, r.device, .{ .max_quads = 64 });
        defer drawer.deinit();
        try drawer.enableMaterials();
        const page = @embedFile("devrun/sheet.png");
        const sheet = try drawer.loadSpriteSheet(Set{ .regions = &regions }, &.{page}, .{});
        defer drawer.releaseSpriteSheet(sheet);
        try drawer.prepareParticleMaterials();
        var target = try gpu.Offscreen.init(r.device, size, size);
        defer target.deinit();
        var instances: [64]gpu.ParticleInstance = undefined;
        for (&instances, 0..) |*p, i| {
            const n: u32 = @intCast(i);
            p.* = .{
                .x = 24 + @as(f32, @floatFromInt(i % 8)) * 44,
                .y = 40 + @as(f32, @floatFromInt(i / 8)) * 44,
                .scale = 0.5 + 0.25 * unit01(n),
                .rotation = unit01(n + 100) * 6.28,
                .region = @intCast(i % 2),
                .tint = gpu.ParticleInstance.packColor(.{ .r = 255, .g = @intCast(120 + i * 2), .b = 90, .a = 255 }),
                .reserved = @intCast((i * 4) % 256),
            };
        }
        const materials = [_]struct { name: []const u8, material: gpu.Material }{
            .{ .name = "default", .material = .default },
            .{ .name = "flash", .material = .flash(.{ .r = 255, .g = 0, .b = 0, .a = 255 }, 0.5) },
            .{ .name = "outline", .material = .outline(.{ .r = 0, .g = 255, .b = 255, .a = 255 }, 2) },
            .{ .name = "dissolve", .material = .dissolve(0.3, .{ .r = 255, .g = 255, .b = 0, .a = 255 }, 0.2, 2) },
        };
        for (materials) |entry| {
            var layers = [_]gpu.Layer{.{ .particles = .{ .sheet = sheet, .instances = &instances, .filter = .point, .material = entry.material } }};
            const frame: gpu.Frame = .{ .clear = .{ .r = 20, .g = 24, .b = 40, .a = 255 }, .layers = &layers };
            for (0..4) |_| _ = try drawer.render(target, frame);
            try drawer.wait();
            var samples: [21]u64 = undefined;
            var stats: gpu.Stats = undefined;
            for (&samples) |*s| {
                const start = wallNs();
                stats = try drawer.render(target, frame);
                try drawer.wait();
                s.* = wallNs() - start;
            }
            if (stats.particle_material_fallbacks != 0) return error.ParticleMaterialFellBack;
            var name_buf: [48]u8 = undefined;
            try r.saveShot(&target, try std.fmt.bufPrint(&name_buf, "x5-particles-{s}", .{entry.name}));
            r.report.row("| x5 particles {s} | {d} | {d} | {d:.2} | {d:.2} | | | | {d} | | | {d} instances, {d} fallbacks |", .{ entry.name, instances.len, samples.len, ms(percentile(&samples, 50)), ms(percentile(&samples, 95)), stats.draws, stats.instances, stats.particle_material_fallbacks });
        }
        return true;
    }
};

/// The amplitude of the component at `hz` in a window of whole periods.
fn amplitudeAt(frames: []const audio.Frame, hz: f64) f64 {
    var re: f64 = 0;
    var im: f64 = 0;
    for (frames, 0..) |f, i| {
        const phase = 2 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / audio.sample_rate;
        re += f[0] * @cos(phase);
        im += f[0] * @sin(phase);
    }
    return 2 * @sqrt(re * re + im * im) / @as(f64, @floatFromInt(frames.len));
}

fn dbOf(ratio: f64) f64 {
    return 20 * std.math.log10(ratio);
}

// ---------------------------------------------------------------------------------------------------------------- Android host

const Game = struct {
    pub const config: host.app.Config = .{
        .title = "GabKit Device Run",
        .app_version = "1.0",
        .width = view_w,
        .height = view_h,
        .fixed_step = 60,
        // The desktop run opens the baked directory itself in `init` (`--assets`), so the host's own open only needs a directory that exists.
        .asset_root = if (android) "devrun" else ".",
        .pre_init = preInit,
        .fingers = .{},
        .init_flags = sdl.SDL_INIT_GAMEPAD,
        .haptics = .{ .gamepad = true },
        .android = .{ .surface_scale = options.surface_scale },
    };

    counter: Counter = undefined,
    runner: Runner = undefined,
    model: [92]u8 = undefined,
    mode: [92]u8 = undefined,
    out: [std.fs.max_path_bytes]u8 = undefined,
    ready: bool = false,
    live: ?*Live = null,
    fx: ?*Fx2dLive = null,

    /// Portrait for the timed runs and the 2D effects scene; the other live scenes also turn with the phone, to check the surface after a rotation.
    fn preInit(_: *const host.app.PreInitContext) !void {
        var mode: [92]u8 = undefined;
        const len = systemProperty("debug.gabkit.devrun.mode", &mode);
        const turns = isLiveMode(mode[0..len]) and !std.mem.eql(u8, mode[0..len], "fx2d-live");
        if (!sdl.SDL_SetHint(sdl.SDL_HINT_ORIENTATIONS, if (turns) "Portrait LandscapeLeft LandscapeRight" else "Portrait")) return error.PortraitUnavailable;
    }

    /// Every startup failure is logged with its step and path, then the end marker, so a run never ends silently.
    pub fn init(g: *Game, ctx: *host.app.Context, args: [][*c]u8) !void {
        g.ready = false;
        var step: []const u8 = "start";
        var path: []const u8 = "";
        if (!android) {
            host.assets.deinit();
            for (args, 0..) |arg, i| {
                if (std.mem.eql(u8, std.mem.span(arg), "--assets") and i + 1 < args.len) try host.assets.init(std.mem.span(args[i + 1]));
            }
        }
        g.setup(ctx, &step, &path) catch |err| {
            log("startup failed at step '{s}' path '{s}': {s}", .{ step, path, @errorName(err) });
            log("{s} failures=1 seconds=0.0", .{end_marker});
            g.ready = false;
        };
    }

    fn setup(g: *Game, ctx: *host.app.Context, step: *[]const u8, path: *[]const u8) !void {
        step.* = "read system properties";
        const model_len = systemProperty("ro.product.model", &g.model);
        const mode_len = systemProperty("debug.gabkit.devrun.mode", &g.mode);

        // The host initializes the asset root from Config.asset_root before this runs; a second init would fail with Io.
        step.* = "open asset pack";
        path.* = "assets/devrun/main.gkpack";
        _ = try host.assets.size("main.gkpack");

        // App-specific external storage exists once Java has asked for it, which SDL_GetAndroidExternalStoragePath does.
        // Fall back to internal storage so the run still saves shots when the external directory is unusable.
        if (std.mem.eql(u8, g.mode[0..mode_len], "fx2d-live")) {
            step.* = "start the 2D effects scene";
            g.fx = try Fx2dLive.create(std.heap.c_allocator, ctx);
            log("DEVRUN LIVE scene=fx2d surface_scale_config={d:.2}", .{options.surface_scale});
            return;
        }
        if (isLiveMode(g.mode[0..mode_len])) {
            step.* = "start the live scene";
            const night = std.mem.eql(u8, g.mode[0..mode_len], "live-night");
            g.live = try Live.create(std.heap.c_allocator, ctx, night);
            log("DEVRUN LIVE scene={s} surface_scale_config={d:.2}", .{ if (night) "night" else "phone", options.surface_scale });
            return;
        }

        // The timed runs are the phone's: the desktop smoke runs them without a window in `main`.
        if (!android) return error.NotLive;
        return g.setupTimed(ctx, step, path, model_len, mode_len);
    }

    fn setupTimed(g: *Game, ctx: *host.app.Context, step: *[]const u8, path: *[]const u8, model_len: usize, mode_len: usize) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        step.* = "create shots directory";
        const roots = [_]?[*:0]const u8{ sdl.SDL_GetAndroidExternalStoragePath(), sdl.SDL_GetAndroidInternalStoragePath() };
        var out: ?[]const u8 = null;
        var last: anyerror = error.NoStorage;
        for (roots, 0..) |root_z, i| {
            const root = std.mem.span(root_z orelse {
                log("storage root {d} unavailable", .{i});
                continue;
            });
            const candidate = std.fmt.bufPrint(&g.out, "{s}/shots", .{root}) catch |err| {
                last = err;
                continue;
            };
            path.* = candidate;
            std.Io.Dir.cwd().createDirPath(io, candidate) catch |err| {
                log("shots directory {s} failed: {s}", .{ candidate, @errorName(err) });
                last = err;
                continue;
            };
            out = candidate;
            break;
        }
        const out_dir = out orelse return last;
        log("shots directory {s}", .{out_dir});

        step.* = "start runner";
        g.counter = Counter.init(std.heap.c_allocator);
        const env: Env = .{
            .io = io,
            .out_dir = out_dir,
            .asset_root = "devrun",
            .mode = if (mode_len == 0) "new" else g.mode[0..mode_len],
            .model = if (model_len == 0) "unknown" else g.model[0..model_len],
        };
        g.runner = Runner.init(g.counter.allocator(), &g.counter, env, ctx.device);
        g.runner.begin();
        g.ready = true;
    }

    pub fn event(g: *Game, ctx: *host.app.Context, e: host.app.Event) !void {
        if (g.live) |l| l.event(e);
        switch (e) {
            .back => ctx.stop = true,
            .background => log("Background", .{}),
            .foreground => log("Foreground", .{}),
            else => {},
        }
    }

    /// The jobs create drawers and pipelines, which the host refuses inside `frame` (the compose window), so they run here.
    pub fn tick(g: *Game, ctx: *host.app.Context, dt: f32) !void {
        if (ctx.stop) return;
        if (g.live) |l| return l.tick(dt);
        if (g.fx != null) return;
        if (!g.ready or g.runner.step()) ctx.stop = true;
    }

    pub fn frame(g: *Game, ctx: *host.app.Context, _: f32) !void {
        if (g.live) |l| try l.frame(ctx);
        if (g.fx) |l| try l.frame(ctx);
    }

    pub fn quit(g: *Game, _: *host.app.Context) void {
        if (g.live) |l| return l.destroy(std.heap.c_allocator);
        if (g.fx) |l| return l.destroy(std.heap.c_allocator);
        if (!g.ready) return;
        g.runner.releaseCrowd();
    }
};

// ---------------------------------------------------------------------------------------------------------------- desktop smoke

/// `zig build devrun-smoke`: the same runner on the offscreen video driver, with the pack the build baked.
pub fn main(init: std.process.Init) !void {
    if (android) return;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    var mode: []const u8 = "new";
    var out: []const u8 = "artifacts/devrun";
    var asset_root: []const u8 = "";
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const has_value = i + 1 < args.len;
        if (std.mem.eql(u8, args[i], "--mode") and has_value) {
            i += 1;
            mode = args[i];
        } else if (std.mem.eql(u8, args[i], "--out") and has_value) {
            i += 1;
            out = args[i];
        } else if (std.mem.eql(u8, args[i], "--assets") and has_value) {
            i += 1;
            asset_root = args[i];
        } else if (std.mem.startsWith(u8, args[i], "--gk-")) {
            // The host's flags, for a live run: all but `--gk-headless` and `--gk-listen[=PORT]` take a value.
            if (!std.mem.eql(u8, args[i], "--gk-headless") and !std.mem.startsWith(u8, args[i], "--gk-listen")) i += 1;
        } else {
            std.debug.print("usage: devrun-smoke --assets DIR [--mode new|presets|impostor|sharp|all|crowd|crowd:N|post|x8|x7|x6|x5|text|fx2d] [--out DIR]\n", .{});
            return error.InvalidArguments;
        }
    }
    if (asset_root.len == 0) return error.MissingAssets;
    if (isLiveMode(mode) and !std.mem.eql(u8, mode, "fx2d-live")) {
        // The live scene on the desktop, for the stage-1 check of `live.set`: the real host loop on the offscreen driver, driven by gk-ctl
        // (`--gk-headless --gk-listen`; the `--gk-*` flags follow `--mode` and are the host's).
        desktop_mode = mode;
        const argv = try a.allocSentinel([*c]u8, args.len, null);
        for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
        if (host.app.Callbacks(Game).run(@intCast(argv.len), argv.ptr) != 0) return error.DevRunFailed;
        return;
    }
    if (!Runner.validMode(mode)) {
        std.debug.print("unknown mode '{s}'\n", .{mode});
        return error.InvalidArguments;
    }
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_AUDIO_DRIVER, "dummy");
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO | sdl.SDL_INIT_AUDIO)) return error.SdlInit;
    defer sdl.SDL_Quit();
    var device = try gpu.Device.initWith(.{ .gpu_timing = true });
    defer device.deinit();
    try host.assets.init(asset_root);
    defer host.assets.deinit();
    var counter = Counter.init(init.gpa);
    const env: Env = .{ .io = init.io, .out_dir = out, .asset_root = asset_root, .mode = mode, .model = "desktop" };
    var runner = Runner.init(counter.allocator(), &counter, env, device);
    runner.begin();
    while (!runner.step()) {}
    if (runner.report.failures != 0) return error.DevRunFailed;
}
