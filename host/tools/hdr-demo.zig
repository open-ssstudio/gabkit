//! HDR post demo (G3-0): a dark stone hall lit by a few brightening point lights, glowing emissives that bloom, posterize and
//! an 8 x 8 Bayer dither at 360 pixels tall, upscaled sharp-bilinear to the drawable with the camera's sub-pixel offset.
//!
//!   zig build hdr-demo -- --shot FILE.png [--variant NAME]            one frame (t = 3 s) of the variant, plus FILE-<name>.png for every variant
//!   zig build hdr-demo -- --video FILE.mp4 --seconds S [--variant N]  the camera pans slowly, 60 fps, piped to ffmpeg
//!   zig build hdr-demo -- --check                                     asserts (brightening, tonemaps, smooth pan, zero allocation)
//!   zig build hdr-demo -- --shockwave [--shot ... | --check]          adds the post hook's example effects (a shockwave before the bloom, a
//!                                                                     scanline tint after the composite); --check then asserts them instead
//!   zig build hdr-demo -- --frame-wipe [--shot ... | --video ... | --check]  the frame stage's edge wipe (X7): the hero frame at t = 0.5 is the
//!                                                                     snapshot, the live frame at t = 3 is wiped in (--shot: mid-wipe with a band, a
//!                                                                     shadow and a wavy edge; --video: one eased wipe over the clip; --check: pixels
//!                                                                     at progress 0, 0.5 and 1)
//!   zig build hdr-demo -- --composite [--shot ... | --check]          replaces the fused composite with the example extended-Reinhard override
//!                                                                     (the hook's composite override); --check then asserts it instead
//!
//! The step runs from the GabKit repo root, so a relative FILE or `--shot` path resolves there (use an absolute path to put it elsewhere).
//!
//! Variants compare the R3/R4 path (RGBA8 world, lights multiply and clamp) with HDR and each tonemap; the composite order is
//! exposure, bloom, tonemap, grade, vignette, flash, grain, posterize + dither (docs/host.md "HDR post").
const std = @import("std");
const host = @import("gk_host");
const Env = @import("demo-common.zig").Env;
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;

const Color = ui.draw.Color;

const canvas_w = 1280;
const canvas_h = 720;
const pixel_height = 360;
const fps = 60;
const usage = "usage: zig build hdr-demo -- [--shot FILE.png] [--video FILE.mp4 --seconds S] [--variant NAME] [--check] [--shockwave] [--composite] [--frame-wipe]\n";
const examples = gpu.post_examples;
const examples_wipe = gpu.edgewipe_effect;

/// The post hook's example effects at time `t` (the ring grows and fades every two seconds); a frame lists them in `effects`.
const Fx = struct {
    shock: examples.Shockwave = .{},
    scan: examples.Scanline = .{},
    shock_settings: examples.Shockwave.Settings = .{},
    scan_settings: examples.Scanline.Settings = .{},
    list: [2]gpu.PostEffect = undefined,

    fn at(fx: *Fx, t: f32) []const gpu.PostEffect {
        const phase = @mod(t, 2.0) / 2.0;
        fx.shock_settings = .{ .center = .{ 0.4, 0.5 }, .radius = 0.05 + 0.4 * phase, .width = 0.04, .strength = 0.05 * (1 - phase) };
        fx.list = .{ fx.shock.effect(&fx.shock_settings, 0), fx.scan.effect(&fx.scan_settings, 0) };
        return &fx.list;
    }

    fn prepare(fx: *Fx, drawer: *gpu.Drawer, drawable: [2]u32) !void {
        const list = fx.at(0);
        for (list) |e| try drawer.preparePostEffect(e, .{ .drawable = drawable });
    }

    fn deinit(fx: *Fx, device: gpu.Device) void {
        fx.shock.deinit(device);
        fx.scan.deinit(device);
    }
};

fn rgb(r: u8, g: u8, b: u8) Color {
    return .{ .r = r, .g = g, .b = b, .a = 255 };
}

const Variant = struct {
    name: []const u8,
    config: gpu.PostConfig,
    tonemap: gpu.PostTonemap,
    posterize: bool = true,
};

const variants = [_]Variant{
    .{ .name = "ldr", .config = .{ .quality = .medium, .pixel_height = pixel_height }, .tonemap = .none },
    .{ .name = "hdr-none", .config = .{ .quality = .medium, .hdr = true, .pixel_height = pixel_height }, .tonemap = .none },
    .{ .name = "hdr-neutral2d", .config = .{ .quality = .medium, .hdr = true, .pixel_height = pixel_height }, .tonemap = .auto },
    .{ .name = "hdr-neutral", .config = .{ .quality = .medium, .hdr = true, .pixel_height = pixel_height }, .tonemap = .pbr_neutral },
    .{ .name = "hdr-agx", .config = .{ .quality = .medium, .hdr = true, .pixel_height = pixel_height }, .tonemap = .agx },
    .{ .name = "hdr-agx-punchy", .config = .{ .quality = .medium, .hdr = true, .pixel_height = pixel_height }, .tonemap = .agx_punchy },
    .{ .name = "hdr-neutral2d-clean", .config = .{ .quality = .medium, .hdr = true, .pixel_height = pixel_height }, .tonemap = .auto, .posterize = false },
};
const hero = 2;

fn variantByName(name: []const u8) ?usize {
    for (variants, 0..) |v, i| if (std.mem.eql(u8, v.name, name)) return i;
    return null;
}

fn hash2(x: i32, y: i32) u32 {
    var h: u32 = @bitCast(x *% 374761393 +% y *% 668265263);
    h = (h ^ (h >> 13)) *% 1274126177;
    return h ^ (h >> 16);
}

/// The scene at time `t`: world positions are in low-res pixels (texels), the camera pans right and sways; everything is
/// drawn relative to the snapped camera in drawable pixels, and the fraction goes to the upscale as `Params.subpixel`.
const Scene = struct {
    lit: [3072]gpu.World = undefined,
    lit_n: usize = 0,
    emissive: [96]gpu.World = undefined,
    emissive_n: usize = 0,
    lights: [16]gpu.PointLight = undefined,
    light_n: usize = 0,
    subpixel: [2]f32 = .{ 0, 0 },

    const tile = 16;
    const period = 210;
    const cam_speed = 9.0;

    fn camera(t: f32) [2]f32 {
        return .{ 40 + cam_speed * t, 30 + 4 * @sin(t * 0.45) };
    }

    fn solidAt(list: []gpu.World, n: *usize, scale: f32, snapped: [2]f32, x: f32, y: f32, w: f32, h: f32, c: Color) void {
        list[n.*] = .{ .solid = .{ .dst = .{ .x = (x - snapped[0]) * scale, .y = (y - snapped[1]) * scale, .w = w * scale, .h = h * scale }, .tint = c } };
        n.* += 1;
    }

    fn build(s: *Scene, t: f32, scale: f32) void {
        const cam = camera(t);
        const snapped: [2]f32 = .{ @floor(cam[0]), @floor(cam[1]) };
        s.subpixel = .{ cam[0] - snapped[0], cam[1] - snapped[1] };
        s.lit_n = 0;
        s.emissive_n = 0;
        // Floor: grey stone tiles with a dark mortar line, 16 texels wide.
        const x0: i32 = @intFromFloat(@floor(snapped[0] / tile));
        const y0: i32 = @intFromFloat(@floor(snapped[1] / tile));
        var ty = y0;
        while (ty <= y0 + 23) : (ty += 1) {
            var tx = x0;
            while (tx <= x0 + 41) : (tx += 1) {
                const h = hash2(tx, ty);
                const shade: u8 = @intCast(120 + (h & 31));
                const warm: u8 = @intCast(h >> 8 & 7);
                const fx: f32 = @floatFromInt(tx * tile);
                const fy: f32 = @floatFromInt(ty * tile);
                solidAt(&s.lit, &s.lit_n, scale, snapped, fx, fy, tile, tile, rgb(60, 62, 70));
                solidAt(&s.lit, &s.lit_n, scale, snapped, fx + 1, fy + 1, tile - 1, tile - 1, rgb(shade + warm, shade, shade - warm));
            }
        }
        // Features repeat every `period` texels along the pan: a pillar, a torch, a crystal and now and then an orbiting orb.
        s.light_n = 0;
        var k: i32 = @intFromFloat(@floor((snapped[0] - 60) / period));
        const last: i32 = @intFromFloat(@floor((snapped[0] + 660) / period));
        while (k <= last) : (k += 1) {
            const h = hash2(k, 7);
            const base: f32 = @floatFromInt(k * period);
            const row: f32 = @floatFromInt(h % 90);
            // Pillar.
            const px = base + 70;
            const py = 150 + row;
            solidAt(&s.lit, &s.lit_n, scale, snapped, px, py, 14, 30, rgb(96, 92, 96));
            solidAt(&s.lit, &s.lit_n, scale, snapped, px - 1, py - 2, 16, 5, rgb(170, 164, 160));
            // Torch: a flickering warm light and a flame.
            const flick = 1.0 + 0.15 * @sin(t * 11 + @as(f32, @floatFromInt(k))) + 0.1 * @sin(t * 17 + 1);
            const tx = base + 28;
            const torch_y = 70 + @as(f32, @floatFromInt(h >> 8 & 63));
            const flame: u8 = @intFromFloat(190 + 65 * (0.5 + 0.5 * @sin(t * 5 + @as(f32, @floatFromInt(k)))));
            solidAt(&s.emissive, &s.emissive_n, scale, snapped, tx, torch_y, 5, 6, rgb(255, flame, 80));
            solidAt(&s.emissive, &s.emissive_n, scale, snapped, tx + 1, torch_y - 2, 3, 3, rgb(255, 255, 200));
            s.addLight(.{ .pos = lightPos(tx + 2, torch_y + 3, snapped, scale), .radius = 95 * scale, .color = rgb(255, 160, 70), .intensity = 2.8 * flick, .falloff = 2 });
            // Crystal on the pillar's side: a cold coloured light, hot core.
            const crystals = [_]Color{ rgb(90, 220, 255), rgb(255, 90, 230), rgb(120, 255, 130) };
            const cc = crystals[@intCast(@mod(k, 3))];
            const cx = base + 128;
            const cy = 40 + @as(f32, @floatFromInt(h >> 16 & 127));
            solidAt(&s.emissive, &s.emissive_n, scale, snapped, cx, cy, 5, 9, cc);
            solidAt(&s.emissive, &s.emissive_n, scale, snapped, cx + 1, cy + 1, 3, 4, rgb(255, 255, 255));
            s.addLight(.{ .pos = lightPos(cx + 2, cy + 4, snapped, scale), .radius = 80 * scale, .color = cc, .intensity = 2.2, .falloff = 1.6 });
            // An orb circling a point, on every other period.
            if (@mod(k, 2) == 0) {
                const orbit = t * 1.3 + @as(f32, @floatFromInt(k));
                const ox = base + 175 + 28 * @cos(orbit);
                const oy = 230 + 14 * @sin(orbit);
                solidAt(&s.emissive, &s.emissive_n, scale, snapped, ox - 2, oy - 2, 4, 4, rgb(255, 255, 255));
                s.addLight(.{ .pos = lightPos(ox, oy, snapped, scale), .radius = 60 * scale, .color = rgb(255, 230, 160), .intensity = 2.4, .falloff = 2 });
            }
        }
    }

    fn addLight(s: *Scene, l: gpu.PointLight) void {
        if (s.light_n == s.lights.len) return;
        s.lights[s.light_n] = l;
        s.light_n += 1;
    }

    fn lightPos(x: f32, y: f32, snapped: [2]f32, scale: f32) [2]f32 {
        return .{ (x - snapped[0]) * scale, (y - snapped[1]) * scale };
    }

    /// The layers of one frame into `storage`.
    fn layers(s: *const Scene, v: Variant, t: f32, frame_index: u32, storage: *[5]gpu.Layer, effects: []const gpu.PostEffect) []const gpu.Layer {
        const params: gpu.PostParams = .{
            .bloom = .{ .threshold = 0.6, .knee = 0.3, .intensity = 1.2, .scatter = 0.8 },
            .vignette = .{ .intensity = 0.4 },
            .tonemap = v.tonemap,
            .posterize = if (v.posterize) .{ .levels = 12, .dither = 0.9 } else .{},
            .grain = .{ .strength = if (v.posterize) 0.012 else 0, .seed = frame_index },
            .subpixel = s.subpixel,
            .effects = effects,
        };
        _ = t;
        storage[0] = .post_world;
        storage[1] = .{ .world = s.lit[0..s.lit_n] };
        storage[2] = .{ .lights = .{ .ambient = rgb(46, 52, 82), .point = s.lights[0..s.light_n] } };
        storage[3] = .{ .world = s.emissive[0..s.emissive_n] };
        storage[4] = .{ .post = params };
        return storage[0..5];
    }
};

const Rig = struct {
    device: gpu.Device,
    drawer: gpu.Drawer,
    target: gpu.Offscreen,
    scene: Scene = .{},
    frame: u32 = 0,
    current: usize = 255,
    /// Draw on the snapped camera with no sub-pixel offset (the check counts posterize levels, which the seams would blend).
    snap: bool = false,
    /// The hook's example effects (`--shockwave`), owners kept here for the drawer's life.
    fx: Fx = .{},
    fx_on: bool = false,
    /// The composite override (`--composite`): the example's owner and settings, listed on every frame's post layer while `comp_on`.
    rein: examples.ReinhardComposite = .{},
    rein_settings: examples.ReinhardComposite.Settings = .{ .white_point = 2.5 },
    comp_on: bool = false,
    /// The frame stage's edge wipe (`--frame-wipe`): owner, settings and the list a frame carries while `wipe_on`.
    wipe: examples_wipe.EdgeWipe = .{},
    wipe_settings: examples_wipe.EdgeWipe.Settings = .{},
    wipe_list: [1]gpu.FrameEffect = undefined,
    wipe_on: bool = false,

    fn init(a: std.mem.Allocator, w: u32, h: u32, fx_on: bool) !*Rig {
        const rig = try a.create(Rig);
        errdefer a.destroy(rig);
        rig.* = .{ .device = try gpu.Device.init(), .drawer = undefined, .target = undefined };
        errdefer rig.device.deinit();
        rig.drawer = try gpu.Drawer.init(a, rig.device, .{ .max_quads = 4096 });
        errdefer rig.drawer.deinit();
        try rig.drawer.enableLighting(.{ .quality = .medium, .scale = 1 });
        try rig.drawer.enablePost(variants[hero].config);
        rig.current = hero;
        rig.target = try gpu.Offscreen.init(rig.device, w, h);
        rig.fx_on = fx_on;
        if (fx_on) try rig.fx.prepare(&rig.drawer, .{ w, h });
        return rig;
    }

    /// Turns the composite override on: prepared at the boundary, listed from the next frame.
    fn enableComposite(rig: *Rig) !void {
        try rig.drawer.prepareComposite(rig.rein.composite(&rig.rein_settings), .{ .drawable = .{ rig.target.width, rig.target.height } });
        rig.comp_on = true;
    }

    /// Prepares the edge wipe and one snapshot at the drawable's size, at a frame boundary (nothing is created while recording).
    fn prepareWipe(rig: *Rig) !void {
        rig.wipe_list[0] = rig.wipe.effect(&rig.wipe_settings);
        try rig.drawer.prepareFrameEffect(rig.wipe_list[0], .{ .drawable = .{ rig.target.width, rig.target.height }, .offscreen = true });
        try rig.drawer.prepareSnapshot(0, .{ rig.target.width, rig.target.height });
    }

    /// Captures the frame at `t` into snapshot 0 (the wipe's other picture): this frame draws the OLD screen and its end is captured. The wipe is
    /// listed from the next frame on, which draws the new screen.
    fn captureOld(rig: *Rig, t: f32) !void {
        try rig.drawer.captureFrame(0);
        _ = try rig.render(t);
        rig.wipe_on = true;
    }

    fn deinit(rig: *Rig, a: std.mem.Allocator) void {
        rig.target.deinit();
        rig.drawer.releaseFrameEffect(&rig.wipe);
        rig.wipe.deinit(rig.device);
        rig.drawer.releaseComposite(&rig.rein);
        rig.rein.deinit(rig.device);
        rig.fx.deinit(rig.device);
        rig.drawer.deinit();
        rig.device.deinit();
        a.destroy(rig);
    }

    /// Selects a variant at a frame boundary (builds the RGBA16F pipelines the first time one asks for HDR).
    fn select(rig: *Rig, index: usize) !void {
        if (rig.current == index) return;
        try rig.drawer.setPostConfig(variants[index].config);
        rig.current = index;
    }

    fn render(rig: *Rig, t: f32) !gpu.Stats {
        const v = variants[rig.current];
        const scale = rig.drawer.postPixelScale(rig.target.width, rig.target.height) orelse .{ 1, 1 };
        rig.scene.build(t, scale[0]);
        if (rig.snap) rig.scene.subpixel = .{ 0, 0 };
        var storage: [5]gpu.Layer = undefined;
        const layers = rig.scene.layers(v, t, rig.frame, &storage, if (rig.fx_on) rig.fx.at(t) else &.{});
        if (rig.comp_on) storage[4].post.composite = rig.rein.composite(&rig.rein_settings);
        rig.frame += 1;
        gpu.Guard.compose_open = true;
        defer gpu.Guard.compose_open = false;
        const stats = try rig.drawer.render(rig.target, .{ .clear = rgb(0, 0, 0), .layers = layers, .frame_effects = if (rig.wipe_on) &rig.wipe_list else &.{} });
        try rig.drawer.wait();
        return stats;
    }
};

fn initOffscreen() !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
}

fn ensureParent(io: std.Io, path: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len != 0) try std.Io.Dir.cwd().createDirPath(io, dir);
    }
}

fn writePng(init: Env, rig: *Rig, path: []const u8) !void {
    try ensureParent(init.io, path);
    const path_z = try init.arena.allocator().allocSentinel(u8, path.len, 0);
    @memcpy(path_z, path);
    try rig.target.writePng(init.gpa, path_z);
}

/// The mid-wipe frame of `--frame-wipe --shot`: a wavy, angled edge with a green band and a shadow, halfway.
fn runWipeShot(init: Env, path: []const u8) !void {
    try initOffscreen();
    defer sdl.SDL_QuitSubSystem(sdl.SDL_INIT_VIDEO);
    const rig = try Rig.init(init.gpa, canvas_w, canvas_h, false);
    defer rig.deinit(init.gpa);
    try rig.prepareWipe();
    try rig.drawer.warm(.{ .target = rig.target });
    rig.snap = true;
    rig.frame = 7;
    try rig.captureOld(0.5);
    rig.wipe_settings = .{ .progress = 0.5, .angle_deg = 12, .amplitude_px = 28, .wavelength_px = 220, .phase = 1.0, .band_px = 14, .band_color = .{ 0.35, 0.9, 0.5, 1 }, .shadow_px = 110, .shadow_alpha = 1 };
    rig.frame = 7;
    const stats = try rig.render(3.0);
    try writePng(init, rig, path);
    std.debug.print("hdr-demo: wrote {s} (mid-wipe), {d} frame effect drawn, {d} skipped, {d} frame passes on {s}\n", .{ path, stats.frame_effects, stats.frame_effects_skipped, stats.frame_passes, rig.device.name() });
}

fn runShot(init: Env, path: []const u8, variant: usize, fx_on: bool, comp_on: bool) !void {
    try initOffscreen();
    defer sdl.SDL_QuitSubSystem(sdl.SDL_INIT_VIDEO);
    const rig = try Rig.init(init.gpa, canvas_w, canvas_h, fx_on);
    defer rig.deinit(init.gpa);
    if (comp_on) try rig.enableComposite();
    try rig.drawer.warm(.{ .target = rig.target });
    const stem = if (std.mem.endsWith(u8, path, ".png")) path[0 .. path.len - 4] else path;
    for (variants, 0..) |v, i| {
        try rig.select(i);
        const stats = try rig.render(3.0);
        const out = try std.fmt.allocPrint(init.arena.allocator(), "{s}-{s}.png", .{ stem, v.name });
        try writePng(init, rig, out);
        std.debug.print("hdr-demo: {s}: {d} passes, {d} draws, hdr {}, world {d} x {d}, {d} KiB of targets on {s}\n", .{
            v.name, stats.passes, stats.draws, rig.drawer.hdrActive(), rig.drawer.post.width, rig.drawer.post.height, (rig.drawer.post.bytes() + rig.drawer.builtin.bloom.bytes()) / 1024, rig.device.name(),
        });
    }
    try rig.select(variant);
    _ = try rig.render(3.0);
    try writePng(init, rig, path);
    std.debug.print("hdr-demo: wrote {s} ({s})\n", .{ path, variants[variant].name });
}

fn runVideo(init: Env, path: []const u8, seconds: f32, variant: usize, fx_on: bool, comp_on: bool, wipe_on: bool) !void {
    try initOffscreen();
    defer sdl.SDL_QuitSubSystem(sdl.SDL_INIT_VIDEO);
    const rig = try Rig.init(init.gpa, canvas_w, canvas_h, fx_on);
    defer rig.deinit(init.gpa);
    if (comp_on) try rig.enableComposite();
    try rig.select(variant);
    if (wipe_on) try rig.prepareWipe();
    try rig.drawer.warm(.{ .target = rig.target });
    // The old picture is the frame at t = 0; the wipe runs over the clip, eased in_out_quad by the game (the renderer draws the value it is given).
    if (wipe_on) {
        rig.snap = true;
        try rig.captureOld(0);
        rig.wipe_settings = .{ .band_px = 12, .band_color = .{ 1, 0.9, 0.5, 1 }, .shadow_px = 40, .shadow_alpha = 0.55, .amplitude_px = 20, .wavelength_px = 260 };
    }
    const arena = init.arena.allocator();
    try ensureParent(init.io, path);
    const argv = [_][]const u8{
        "ffmpeg",     "-hide_banner", "-loglevel",                                        "warning", "-nostdin",    "-y",
        "-f",         "rawvideo",     "-pixel_format",                                    "rgba",    "-video_size", std.fmt.comptimePrint("{d}x{d}", .{ canvas_w, canvas_h }),
        "-framerate", "60",           "-i",                                               "pipe:0",  "-c:v",        "libx264",
        "-preset",    "veryfast",     "-crf",                                             "14",      "-pix_fmt",    "yuv420p",
        "-movflags",  "+faststart",   try std.fmt.allocPrint(arena, "file:{s}", .{path}),
    };
    var encoder = try std.process.spawn(init.io, .{ .argv = &argv, .stdin = .pipe, .stdout = .ignore, .stderr = .inherit });
    defer encoder.kill(init.io);
    const rgba = try init.gpa.alloc(u8, @as(usize, rig.target.width) * rig.target.height * 4);
    defer init.gpa.free(rgba);
    const frames: usize = @intFromFloat(seconds * fps);
    for (0..frames) |i| {
        if (wipe_on) {
            const u = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(@max(frames, 2) - 1));
            rig.wipe_settings.progress = if (u < 0.5) 2 * u * u else 1 - (-2 * u + 2) * (-2 * u + 2) / 2;
            rig.wipe_settings.phase = 6 * u;
        }
        _ = try rig.render(@as(f32, @floatFromInt(i)) / fps + @as(f32, if (wipe_on) 1.0 else 0.0));
        try rig.target.readRgba(rgba);
        try encoder.stdin.?.writeStreamingAll(init.io, rgba);
    }
    encoder.stdin.?.close(init.io);
    encoder.stdin = null;
    const term = try encoder.wait(init.io);
    if (term != .exited or term.exited != 0) return error.EncoderFailed;
    const size = (try std.Io.Dir.cwd().statFile(init.io, path, .{})).size;
    std.debug.print("hdr-demo: wrote {s} ({d} bytes), {d} frames, variant {s}\n", .{ path, size, frames, variants[variant].name });
}

// ---- --check ----

fn luma(pixels: []const u8, i: usize) f32 {
    return 0.2126 * @as(f32, @floatFromInt(pixels[i * 4])) + 0.7152 * @as(f32, @floatFromInt(pixels[i * 4 + 1])) + 0.0722 * @as(f32, @floatFromInt(pixels[i * 4 + 2]));
}

fn meanLuma(pixels: []const u8) f32 {
    var sum: f64 = 0;
    for (0..pixels.len / 4) |i| sum += luma(pixels, i);
    return @floatCast(sum / @as(f64, @floatFromInt(pixels.len / 4)));
}

/// Pixels brighter than 150 of 255.
fn brightCount(pixels: []const u8) usize {
    var n: usize = 0;
    for (0..pixels.len / 4) |i| n += @intFromBool(luma(pixels, i) > 150);
    return n;
}

fn expect(ok: bool, comptime msg: []const u8, args: anytype) !void {
    if (!ok) {
        std.debug.print("hdr-demo check failed: " ++ msg ++ "\n", args);
        return error.CheckFailed;
    }
}

/// `--shockwave --check`: the hook's example effects against the same frame without them. Headless: one more pass per effect, a different
/// digest, the same one for the same frame, and the empty list's digest equal to no list; on the GPU: both effects drawn, none skipped, pixels
/// changed in the ring and by the tint, the rest of the picture unchanged under the shockwave only, no allocation and no new target when warm,
/// and an effect that was not prepared skipped and counted.
fn runFxCheck(init: Env) !void {
    var checks: usize = 0;
    {
        var headless = try gpu.HeadlessDrawer.init(init.gpa, .{ .max_quads = 4096 });
        defer headless.deinit();
        try headless.enableLighting(.{ .quality = .medium, .scale = 1 });
        try headless.enablePost(variants[hero].config);
        var scene: Scene = .{};
        var storage: [5]gpu.Layer = undefined;
        var fx: Fx = .{};
        scene.build(3.0, 2);
        const none = try headless.prepare(canvas_w, canvas_h, .{ .clear = rgb(0, 0, 0), .layers = scene.layers(variants[hero], 3.0, 0, &storage, &.{}) });
        const digest_none = headless.digest();
        const empty = try headless.prepare(canvas_w, canvas_h, .{ .clear = rgb(0, 0, 0), .layers = scene.layers(variants[hero], 3.0, 0, &storage, &[_]gpu.PostEffect{}) });
        try expect(empty.passes == none.passes and headless.digest() == digest_none, "an empty list changed the frame", .{});
        const with = try headless.prepare(canvas_w, canvas_h, .{ .clear = rgb(0, 0, 0), .layers = scene.layers(variants[hero], 3.0, 0, &storage, fx.at(3.0)) });
        const digest_with = headless.digest();
        try expect(with.passes == none.passes + 2, "{d} passes with effects, {d} without", .{ with.passes, none.passes });
        try expect(digest_with != digest_none, "the digest ignores the effects", .{});
        _ = try headless.prepare(canvas_w, canvas_h, .{ .clear = rgb(0, 0, 0), .layers = scene.layers(variants[hero], 3.0, 0, &storage, fx.at(3.0)) });
        try expect(headless.digest() == digest_with, "an unstable digest with effects", .{});
        checks += 4;
    }
    try initOffscreen();
    defer sdl.SDL_QuitSubSystem(sdl.SDL_INIT_VIDEO);
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const rig = Rig.init(counter.allocator(), canvas_w, canvas_h, true) catch |err| {
        std.debug.print("hdr-demo shockwave check: no GPU device ({s}); headless checks passed ({d})\n", .{ @errorName(err), checks });
        return;
    };
    defer rig.deinit(counter.allocator());
    try rig.drawer.warm(.{ .target = rig.target });
    const pixels = try init.gpa.alloc(u8, @as(usize, canvas_w) * canvas_h * 4);
    defer init.gpa.free(pixels);
    const reference = try init.gpa.alloc(u8, pixels.len);
    defer init.gpa.free(reference);
    // The scanline tint off: only the shockwave changes the picture, and only in a ring around its centre.
    rig.fx.scan_settings = .{ .amount = 0, .dim = 0 };
    rig.fx_on = false;
    rig.snap = true;
    // The grain follows the frame index: render the compared frames with the same one.
    rig.frame = 7;
    _ = try rig.render(3.0);
    try rig.target.readRgba(reference);
    rig.fx_on = true;
    rig.frame = 7;
    const stats = try rig.render(3.0);
    try rig.target.readRgba(pixels);
    try expect(stats.post_effects == 1 and stats.post_effects_skipped == 0, "shockwave only: {d} drawn, {d} skipped", .{ stats.post_effects, stats.post_effects_skipped });
    var changed: usize = 0;
    var far: usize = 0;
    for (0..pixels.len / 4) |p| {
        if (!std.mem.eql(u8, pixels[p * 4 ..][0..4], reference[p * 4 ..][0..4])) {
            changed += 1;
            const x: f32 = @floatFromInt(p % canvas_w);
            const y: f32 = @floatFromInt(p / canvas_w);
            const dx = (x / canvas_w - 0.4) * (@as(f32, canvas_w) / canvas_h);
            const dy = y / canvas_h - 0.5;
            if (@abs(@sqrt(dx * dx + dy * dy) - rig.fx.shock_settings.radius) > 0.04 * 4) far += 1;
        }
    }
    try expect(changed > 2000 and far * 10 < changed, "the shockwave changed {d} pixels, {d} of them far from its ring", .{ changed, far });
    // Both effects: the tint and scanlines run after the composite and change the whole picture.
    rig.fx.scan_settings = .{};
    rig.frame = 7;
    const both = try rig.render(3.0);
    try rig.target.readRgba(pixels);
    try expect(both.post_effects == 2 and both.post_effects_skipped == 0, "both: {d} drawn, {d} skipped", .{ both.post_effects, both.post_effects_skipped });
    var tinted: usize = 0;
    for (0..pixels.len / 4) |p| tinted += @intFromBool(!std.mem.eql(u8, pixels[p * 4 ..][0..4], reference[p * 4 ..][0..4]));
    try expect(tinted > pixels.len / 4 / 2, "the scanline tint changed only {d} pixels", .{tinted});
    // Warm: no allocation and no new GPU target.
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    const created = rig.drawer.post.created;
    for (0..30) |i| _ = try rig.render(@as(f32, @floatFromInt(i)) / fps);
    try expect(counter.allocations == allocations and counter.resize_index == resizes, "allocation while rendering with effects", .{});
    try expect(rig.drawer.post.created == created, "targets recreated with effects", .{});
    // An unprepared module is skipped and counted, never created in the frame.
    var stray: examples.Scanline = .{};
    const stray_settings: examples.Scanline.Settings = .{};
    const list = [_]gpu.PostEffect{stray.effect(&stray_settings, 0)};
    var storage: [5]gpu.Layer = undefined;
    rig.scene.build(3.0, 2);
    {
        gpu.Guard.compose_open = true;
        defer gpu.Guard.compose_open = false;
        const skipped = try rig.drawer.render(rig.target, .{ .clear = rgb(0, 0, 0), .layers = rig.scene.layers(variants[rig.current], 3.0, 0, &storage, &list) });
        try expect(skipped.post_effects == 0 and skipped.post_effects_skipped == 1, "unprepared: {d} drawn, {d} skipped", .{ skipped.post_effects, skipped.post_effects_skipped });
    }
    rig.snap = false;
    checks += 6;
    std.debug.print("hdr-demo shockwave check: {d} checks passed on {s}; the ring changed {d} pixels, the tint {d}\n", .{ checks, rig.device.name(), changed, tinted });
}

/// `--frame-wipe --check`: the edge wipe over the hero frame. Headless: the digest follows the progress and an empty list changes nothing. On the GPU:
/// a capture alone changes no pixel, progress 0 is the snapshot byte for byte and 1 the live frame, 0.5 with a straight edge is the live frame left of
/// the middle and the snapshot right of it, the band and the shadow are where the settings say, a skipped wipe shows the live frame, and a warm frame
/// allocates nothing and creates nothing.
fn runWipeCheck(init: Env) !void {
    var checks: usize = 0;
    {
        var headless = try gpu.HeadlessDrawer.init(init.gpa, .{ .max_quads = 4096 });
        defer headless.deinit();
        try headless.enableLighting(.{ .quality = .medium, .scale = 1 });
        try headless.enablePost(variants[hero].config);
        var scene: Scene = .{};
        var storage: [5]gpu.Layer = undefined;
        scene.build(3.0, 2);
        const layers = scene.layers(variants[hero], 3.0, 0, &storage, &.{});
        var wipe: examples_wipe.EdgeWipe = .{};
        var s: examples_wipe.EdgeWipe.Settings = .{ .progress = 0.25 };
        const list = [1]gpu.FrameEffect{wipe.effect(&s)};
        const none = try headless.prepare(canvas_w, canvas_h, .{ .clear = rgb(0, 0, 0), .layers = layers });
        const digest_none = headless.digest();
        const empty = try headless.prepare(canvas_w, canvas_h, .{ .clear = rgb(0, 0, 0), .layers = layers, .frame_effects = &.{} });
        try expect(headless.digest() == digest_none and empty.passes == none.passes, "an empty frame effect list changed the frame", .{});
        _ = try headless.prepare(canvas_w, canvas_h, .{ .clear = rgb(0, 0, 0), .layers = layers, .frame_effects = &list });
        const digest_a = headless.digest();
        s.progress = 0.75;
        _ = try headless.prepare(canvas_w, canvas_h, .{ .clear = rgb(0, 0, 0), .layers = layers, .frame_effects = &list });
        try expect(digest_a != digest_none and headless.digest() != digest_a, "the digest ignores the wipe or its progress", .{});
        checks += 2;
    }
    try initOffscreen();
    defer sdl.SDL_QuitSubSystem(sdl.SDL_INIT_VIDEO);
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const rig = Rig.init(counter.allocator(), canvas_w, canvas_h, false) catch |err| {
        std.debug.print("hdr-demo frame-wipe check: no GPU device ({s}); headless checks passed ({d})\n", .{ @errorName(err), checks });
        return;
    };
    defer rig.deinit(counter.allocator());
    try rig.prepareWipe();
    try rig.drawer.warm(.{ .target = rig.target });
    const px_len = @as(usize, canvas_w) * canvas_h * 4;
    const old = try init.gpa.alloc(u8, px_len);
    defer init.gpa.free(old);
    const live = try init.gpa.alloc(u8, px_len);
    defer init.gpa.free(live);
    const pixels = try init.gpa.alloc(u8, px_len);
    defer init.gpa.free(pixels);
    rig.snap = true;
    // The two pictures, without the wipe.
    rig.frame = 7;
    _ = try rig.render(0.5);
    try rig.target.readRgba(old);
    rig.frame = 7;
    const plain = try rig.render(3.0);
    try rig.target.readRgba(live);
    try expect(!std.mem.eql(u8, old, live), "the two pictures are the same", .{});
    try expect(plain.frame_passes == 0 and plain.frame_effects == 0, "no frame effect and no capture, yet {d} frame passes", .{plain.frame_passes});
    // A capture alone leaves the picture it captures exactly as it was.
    try rig.drawer.captureFrame(0);
    rig.frame = 7;
    const cap = try rig.render(0.5);
    try rig.target.readRgba(pixels);
    try expect(std.mem.eql(u8, pixels, old) and cap.frame_captures == 1, "the capture frame changed ({d} captures)", .{cap.frame_captures});
    rig.wipe_on = true;
    checks += 3;
    // Progress 0 is the snapshot, 1 the live frame.
    rig.frame = 7;
    rig.wipe_settings = .{ .progress = 0 };
    var stats = try rig.render(3.0);
    try rig.target.readRgba(pixels);
    try expect(stats.frame_effects == 1 and stats.frame_effects_skipped == 0, "progress 0: {d} drawn, {d} skipped", .{ stats.frame_effects, stats.frame_effects_skipped });
    try expect(std.mem.eql(u8, pixels, old), "progress 0 is not the snapshot", .{});
    rig.frame = 7;
    rig.wipe_settings.progress = 1;
    stats = try rig.render(3.0);
    try rig.target.readRgba(pixels);
    try expect(std.mem.eql(u8, pixels, live), "progress 1 is not the live frame", .{});
    checks += 3;
    // Halfway, straight: the live frame left of the middle, the snapshot right of it.
    rig.frame = 7;
    rig.wipe_settings.progress = 0.5;
    stats = try rig.render(3.0);
    try rig.target.readRgba(pixels);
    for (0..canvas_h) |y| {
        const row = y * canvas_w * 4;
        const half = canvas_w / 2 * 4;
        try expect(std.mem.eql(u8, pixels[row..][0..half], live[row..][0..half]), "row {d}: the left half is not the live frame", .{y});
        try expect(std.mem.eql(u8, pixels[row + half ..][0 .. canvas_w * 4 - half], old[row + half ..][0 .. canvas_w * 4 - half]), "row {d}: the right half is not the snapshot", .{y});
    }
    checks += 1;
    // A band (solid green) and a shadow: the band's columns are the colour, the shadow darkens the snapshot and is gone past its reach.
    rig.frame = 7;
    rig.wipe_settings = .{ .progress = 0.5, .band_px = 16, .band_color = .{ 0, 1, 0, 1 }, .shadow_px = 24, .shadow_alpha = 1 };
    stats = try rig.render(3.0);
    try rig.target.readRgba(pixels);
    var darker: usize = 0;
    for ([_]usize{ 5, 200, 360, 700 }) |y| {
        const row = y * canvas_w * 4;
        for (canvas_w / 2 - 16..canvas_w / 2) |x| try expect(std.mem.eql(u8, pixels[row + x * 4 ..][0..4], &.{ 0, 255, 0, 255 }), "row {d}, column {d}: not the band colour", .{ y, x });
        for (canvas_w / 2..canvas_w / 2 + 24) |x| {
            const o = old[row + x * 4 ..][0..3];
            const g = pixels[row + x * 4 ..][0..3];
            for (0..3) |c| try expect(g[c] <= o[c], "row {d}, column {d}: the shadow brightened a channel", .{ y, x });
            darker += @intFromBool(!std.mem.eql(u8, o, g));
        }
        const past = canvas_w / 2 + 24;
        try expect(std.mem.eql(u8, pixels[row + past * 4 ..][0 .. (canvas_w - past) * 4], old[row + past * 4 ..][0 .. (canvas_w - past) * 4]), "row {d}: the shadow reaches past its px", .{y});
        try expect(std.mem.eql(u8, pixels[row..][0 .. (canvas_w / 2 - 16) * 4], live[row..][0 .. (canvas_w / 2 - 16) * 4]), "row {d}: the live frame left of the band changed", .{y});
    }
    try expect(darker > 20, "the shadow darkened only {d} pixels", .{darker});
    checks += 1;
    // A wavy, angled edge is neither of the pictures at 0.5 and still exactly the snapshot at 0 and the live frame at 1.
    rig.wipe_settings = .{ .progress = 0.5, .angle_deg = 30, .amplitude_px = 40, .wavelength_px = 200, .band_px = 10, .shadow_px = 20 };
    rig.frame = 7;
    _ = try rig.render(3.0);
    try rig.target.readRgba(pixels);
    try expect(!std.mem.eql(u8, pixels, old) and !std.mem.eql(u8, pixels, live), "the wavy wipe at 0.5 is one of the pictures", .{});
    for ([_]f32{ 0, 1 }) |p| {
        rig.wipe_settings.progress = p;
        rig.frame = 7;
        _ = try rig.render(3.0);
        try rig.target.readRgba(pixels);
        try expect(std.mem.eql(u8, pixels, if (p == 0) old else live), "the wavy wipe at {d} is not exact", .{p});
    }
    checks += 2;
    // A released snapshot: the wipe is skipped and counted, the live frame shows.
    rig.wipe_settings = .{ .progress = 0.5 };
    rig.drawer.releaseSnapshot(0);
    rig.frame = 7;
    stats = try rig.render(3.0);
    try rig.target.readRgba(pixels);
    try expect(stats.frame_effects == 0 and stats.frame_effects_skipped == 1 and std.mem.eql(u8, pixels, live), "released snapshot: {d} drawn, {d} skipped", .{ stats.frame_effects, stats.frame_effects_skipped });
    checks += 1;
    // Prepared and captured again, warm: no allocation and no new target for 30 frames.
    try rig.drawer.prepareSnapshot(0, .{ canvas_w, canvas_h });
    try rig.captureOld(0.5);
    _ = try rig.render(3.0);
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    const created = rig.drawer.ffx.created;
    const post_created = rig.drawer.post.created;
    for (0..30) |i| {
        rig.wipe_settings.progress = @as(f32, @floatFromInt(i)) / 29;
        const warm = try rig.render(3.0 + @as(f32, @floatFromInt(i)) / fps);
        try expect(warm.frame_effects == 1, "warm frame {d}: the wipe was not drawn", .{i});
    }
    try expect(counter.allocations == allocations and counter.resize_index == resizes, "allocation while rendering with the wipe", .{});
    try expect(rig.drawer.ffx.created == created and rig.drawer.post.created == post_created, "targets recreated", .{});
    checks += 2;
    std.debug.print("hdr-demo frame-wipe check: {d} checks passed on {s}; {d} shadow pixels darkened, {d} KiB of frame targets\n", .{ checks, rig.device.name(), darker, rig.drawer.ffx.bytes() / 1024 });
}

/// The extended Reinhard override's shader in f64 (docs/host.md "Replace the composite"): the encoded value `c` (0 to 1) through gamma 2.2, the curve
/// with white point `white`, and back.
fn reinhardRef(c: f64, white: f64) u8 {
    const lin = std.math.pow(f64, c, 2.2);
    const mapped = lin * (1 + lin / (white * white)) / (1 + lin);
    return @intFromFloat(@round(std.math.clamp(std.math.pow(f64, mapped, 1.0 / 2.2), 0, 1) * 255));
}

/// `--composite --check`: the composite override against the same frame without it. Headless: a different digest, the same one for the same frame,
/// and the same pass count; on the GPU: drawn once and none skipped, the picture changed, a flat region of a plain frame equal (within one level) to the
/// CPU reference of the Reinhard curve, no allocation and no new target when warm, and an unprepared override skipped and counted.
fn runCompositeCheck(init: Env) !void {
    var checks: usize = 0;
    var reinhard: examples.ReinhardComposite = .{};
    const settings: examples.ReinhardComposite.Settings = .{ .white_point = 2.5 };
    {
        var headless = try gpu.HeadlessDrawer.init(init.gpa, .{ .max_quads = 4096 });
        defer headless.deinit();
        try headless.enableLighting(.{ .quality = .medium, .scale = 1 });
        try headless.enablePost(variants[hero].config);
        var scene: Scene = .{};
        var storage: [5]gpu.Layer = undefined;
        scene.build(3.0, 2);
        const none = try headless.prepare(canvas_w, canvas_h, .{ .clear = rgb(0, 0, 0), .layers = scene.layers(variants[hero], 3.0, 0, &storage, &.{}) });
        const digest_none = headless.digest();
        const layers = scene.layers(variants[hero], 3.0, 0, &storage, &.{});
        storage[4].post.composite = reinhard.composite(&settings);
        try headless.prepareComposite(storage[4].post.composite.?);
        defer headless.releaseComposite(&reinhard);
        const with = try headless.prepare(canvas_w, canvas_h, .{ .clear = rgb(0, 0, 0), .layers = layers });
        const digest_with = headless.digest();
        try expect(with.passes == none.passes and with.draws == none.draws, "{d} passes and {d} draws with the override, {d} and {d} without", .{ with.passes, with.draws, none.passes, none.draws });
        try expect(digest_with != digest_none, "the digest ignores the override", .{});
        _ = try headless.prepare(canvas_w, canvas_h, .{ .clear = rgb(0, 0, 0), .layers = layers });
        try expect(headless.digest() == digest_with, "an unstable digest with the override", .{});
        checks += 3;
    }
    try initOffscreen();
    defer sdl.SDL_QuitSubSystem(sdl.SDL_INIT_VIDEO);
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const rig = Rig.init(counter.allocator(), canvas_w, canvas_h, false) catch |err| {
        std.debug.print("hdr-demo composite check: no GPU device ({s}); headless checks passed ({d})\n", .{ @errorName(err), checks });
        return;
    };
    defer rig.deinit(counter.allocator());
    try rig.drawer.warm(.{ .target = rig.target });
    const pixels = try init.gpa.alloc(u8, @as(usize, canvas_w) * canvas_h * 4);
    defer init.gpa.free(pixels);
    const reference = try init.gpa.alloc(u8, pixels.len);
    defer init.gpa.free(reference);
    // The hero frame without the override, then with it: the picture changes (another tonemap, no grade), drawn once, in place of the built-in draw.
    rig.snap = true;
    rig.frame = 7;
    const plain = try rig.render(3.0);
    try rig.target.readRgba(reference);
    try expect(plain.composite_overrides == 0 and plain.composite_overrides_skipped == 0, "no override listed: {d} drawn, {d} skipped", .{ plain.composite_overrides, plain.composite_overrides_skipped });
    try rig.enableComposite();
    rig.frame = 7;
    const stats = try rig.render(3.0);
    try rig.target.readRgba(pixels);
    try expect(stats.composite_overrides == 1 and stats.composite_overrides_skipped == 0, "override: {d} drawn, {d} skipped", .{ stats.composite_overrides, stats.composite_overrides_skipped });
    try expect(stats.passes == plain.passes and stats.draws == plain.draws, "{d} passes and {d} draws with the override, {d} and {d} without", .{ stats.passes, stats.draws, plain.passes, plain.draws });
    var changed: usize = 0;
    for (0..pixels.len / 4) |p| changed += @intFromBool(!std.mem.eql(u8, pixels[p * 4 ..][0..4], reference[p * 4 ..][0..4]));
    try expect(changed > pixels.len / 4 / 2, "the override changed only {d} pixels", .{changed});
    checks += 3;
    // A flat frame (the pixel-art look path): every pixel is the CPU reference of the curve, for two white points.
    const flat_color = rgb(200, 120, 40);
    const flat = [_]gpu.World{.{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = canvas_w, .h = canvas_h }, .tint = flat_color } }};
    for ([_]f32{ 0.5, 2.5 }) |white| {
        rig.rein_settings.white_point = white;
        var storage: [3]gpu.Layer = .{ .post_world, .{ .world = &flat }, .{ .post = .{ .bloom = .{ .intensity = 0 }, .composite = rig.rein.composite(&rig.rein_settings) } } };
        gpu.Guard.compose_open = true;
        const flat_stats = rig.drawer.render(rig.target, .{ .clear = rgb(0, 0, 0), .layers = &storage });
        gpu.Guard.compose_open = false;
        try expect(!std.meta.isError(flat_stats), "flat frame failed", .{});
        try rig.drawer.wait();
        try expect((try flat_stats).composite_overrides == 1, "flat frame: override not drawn", .{});
        try rig.target.readRgba(pixels);
        const channels = [3]u8{ flat_color.r, flat_color.g, flat_color.b };
        for ([_][2]usize{ .{ 4, 4 }, .{ canvas_w / 2, canvas_h / 2 }, .{ canvas_w - 5, canvas_h - 5 } }) |at| {
            for (0..3) |c| {
                const got = pixels[(at[1] * canvas_w + at[0]) * 4 + c];
                const want = reinhardRef(@as(f64, @floatFromInt(channels[c])) / 255.0, white);
                try expect(@abs(@as(i16, got) - @as(i16, want)) <= 1, "white {d}, pixel {d},{d}, channel {d}: got {d}, want {d}", .{ white, at[0], at[1], c, got, want });
            }
        }
        checks += 1;
    }
    rig.rein_settings.white_point = 2.5;
    // Warm: no allocation and no new GPU target.
    _ = try rig.render(0);
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    const created = rig.drawer.post.created;
    for (0..30) |i| {
        const warm = try rig.render(@as(f32, @floatFromInt(i)) / fps);
        try expect(warm.composite_overrides == 1, "warm frame {d}: override not drawn", .{i});
    }
    try expect(counter.allocations == allocations and counter.resize_index == resizes, "allocation while rendering with the override", .{});
    try expect(rig.drawer.post.created == created, "targets recreated with the override", .{});
    // An unprepared override is skipped and counted, never created in the frame.
    var stray: examples.ReinhardComposite = .{};
    defer stray.deinit(rig.device);
    var storage: [5]gpu.Layer = undefined;
    rig.scene.build(3.0, 2);
    const layers = rig.scene.layers(variants[rig.current], 3.0, 0, &storage, &.{});
    storage[4].post.composite = stray.composite(&rig.rein_settings);
    {
        gpu.Guard.compose_open = true;
        defer gpu.Guard.compose_open = false;
        const skipped = try rig.drawer.render(rig.target, .{ .clear = rgb(0, 0, 0), .layers = layers });
        try expect(skipped.composite_overrides == 0 and skipped.composite_overrides_skipped == 1, "unprepared: {d} drawn, {d} skipped", .{ skipped.composite_overrides, skipped.composite_overrides_skipped });
    }
    rig.snap = false;
    checks += 4;
    std.debug.print("hdr-demo composite check: {d} checks passed on {s}; the override changed {d} pixels\n", .{ checks, rig.device.name(), changed });
}

fn runCheck(init: Env) !void {
    var checks: usize = 0;
    // Headless: pass counts and a stable digest for every variant, no GPU involved.
    {
        var headless = try gpu.HeadlessDrawer.init(init.gpa, .{ .max_quads = 4096 });
        defer headless.deinit();
        try headless.enableLighting(.{ .quality = .medium, .scale = 1 });
        try headless.enablePost(variants[hero].config);
        var scene: Scene = .{};
        var storage: [5]gpu.Layer = undefined;
        var first: ?u64 = null;
        for (variants, 0..) |v, i| {
            try headless.setPostConfig(v.config);
            scene.build(3.0, 2);
            const layers = scene.layers(v, 3.0, 0, &storage, &.{});
            const stats = try headless.prepare(canvas_w, canvas_h, .{ .clear = rgb(0, 0, 0), .layers = layers });
            // Light pass, world pass, 3 bloom downs, 2 ups, the resolve, the primary pass.
            try expect(stats.passes == 1 + 1 + 3 + 2 + 1 + 1, "{s}: {d} passes", .{ v.name, stats.passes });
            const again = try headless.prepare(canvas_w, canvas_h, .{ .clear = rgb(0, 0, 0), .layers = layers });
            try expect(again.draws == stats.draws and headless.digest() == headless.digest(), "{s}: unstable frame", .{v.name});
            if (i == 0) first = headless.digest();
            if (i == 1) try expect(headless.digest() != first.?, "HDR and LDR digests are equal", .{});
            checks += 2;
        }
    }
    try initOffscreen();
    defer sdl.SDL_QuitSubSystem(sdl.SDL_INIT_VIDEO);
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const rig = Rig.init(counter.allocator(), canvas_w, canvas_h, false) catch |err| {
        std.debug.print("hdr-demo check: no GPU device ({s}); headless checks passed ({d})\n", .{ @errorName(err), checks });
        return;
    };
    defer rig.deinit(counter.allocator());
    try rig.drawer.warm(.{ .target = rig.target });
    const pixels = try init.gpa.alloc(u8, @as(usize, canvas_w) * canvas_h * 4);
    defer init.gpa.free(pixels);
    var means: [variants.len]f32 = undefined;
    var bright: [variants.len]usize = undefined;
    for (variants, 0..) |v, i| {
        try rig.select(i);
        rig.snap = true;
        _ = try rig.render(3.0);
        rig.snap = false;
        try expect(rig.drawer.hdrActive() == v.config.hdr, "{s}: hdrActive {}", .{ v.name, rig.drawer.hdrActive() });
        try expect(rig.drawer.post.look != null and rig.drawer.post.height == pixel_height + 1, "{s}: pixel-art target", .{v.name});
        try rig.target.readRgba(pixels);
        means[i] = meanLuma(pixels);
        bright[i] = brightCount(pixels);
        if (v.posterize) {
            // 12 levels per channel at most (the vignette and grain run before the posterize).
            var seen: [256]bool = @splat(false);
            for (0..pixels.len / 4) |p| seen[pixels[p * 4]] = true;
            var distinct: usize = 0;
            for (seen) |s| distinct += @intFromBool(s);
            try expect(distinct <= 12, "{s}: {d} levels in red", .{ v.name, distinct });
            checks += 1;
        }
        checks += 2;
    }
    // Brightening lights: the HDR frame with no tonemap is brighter than the LDR one (the lights add above the albedo).
    try expect(means[1] > means[0] * 1.05 and bright[1] > bright[0] + 2000, "HDR lights do not brighten: mean {d:.1} vs {d:.1}, bright pixels {d} vs {d}", .{ means[1], means[0], bright[1], bright[0] });
    // Neutral 2D and PBR Neutral only compress highlights (and the latter takes its toe offset), so neither is brighter than the
    // clamp, and the offset one is darker than the 2D one; AgX is a different curve (it lifts the mid tones), so it differs.
    try expect(means[2] <= means[1] + 1 and means[3] <= means[2] + 0.1 and @abs(means[4] - means[1]) > 0.5, "tonemaps: neutral2d {d:.1}, neutral {d:.1}, agx {d:.1}, none {d:.1}", .{ means[2], means[3], means[4], means[1] });
    checks += 2;
    // A smooth pan: a white block at a fixed world position on black, camera advancing 0.25 texel per step through several
    // snap boundaries. Its brightness-weighted centre in world pixels (output x + the camera) must not move: the sub-pixel
    // offset hides the jumps of the snapped camera.
    try rig.select(variants.len - 1);
    var centroids: [24]f32 = undefined;
    const cam_step: f32 = 0.25;
    for (&centroids, 0..) |*c, i| {
        const cam_x: f32 = 40.0 + cam_step * @as(f32, @floatFromInt(i));
        const cam_y: f32 = 30.0 + cam_step * @as(f32, @floatFromInt(i));
        const snapped = @floor(cam_x);
        const snapped_y = @floor(cam_y);
        // The block of the centroid test, a tall block that enters from the right edge (world x 682, past the 640 visible texels
        // and into the overscan one) and a wide one that enters from the bottom edge (world y 392, past 360 + 30).
        const block = [3]gpu.World{
            .{ .solid = .{ .dst = .{ .x = (60 - snapped) * 2, .y = 100, .w = 8, .h = 16 }, .tint = rgb(255, 255, 255) } },
            .{ .solid = .{ .dst = .{ .x = (682 - snapped) * 2, .y = 300, .w = 16, .h = 100 }, .tint = rgb(255, 255, 255) } },
            .{ .solid = .{ .dst = .{ .x = 1000, .y = (392 - snapped_y) * 2, .w = 100, .h = 16 }, .tint = rgb(255, 255, 255) } },
        };
        var storage: [3]gpu.Layer = .{ .post_world, .{ .world = &block }, .{ .post = .{ .subpixel = .{ cam_x - snapped, cam_y - snapped_y } } } };
        {
            gpu.Guard.compose_open = true;
            defer gpu.Guard.compose_open = false;
            _ = try rig.drawer.render(rig.target, .{ .clear = rgb(0, 0, 0), .layers = &storage });
        }
        try rig.target.readRgba(pixels);
        var sum: f64 = 0;
        var moment: f64 = 0;
        for (0..canvas_w) |x| {
            const w: f64 = luma(pixels, 108 * canvas_w + x);
            sum += w;
            moment += w * (@as(f64, @floatFromInt(x)) + 0.5);
        }
        try expect(sum > 100, "step {d}: no block in the row", .{i});
        c.* = @floatCast(moment / sum + cam_x * 2);
        // The edge blocks come into view through the overscan texel: once their leading edge is on screen it sits where the
        // camera says, to a pixel (an edge that repeated the last texel would be off by up to a texel, two pixels).
        if (i >= 12) {
            const want_x = (682 - cam_x) * 2;
            var cross_x: usize = 0;
            while (cross_x < canvas_w and luma(pixels, 350 * canvas_w + cross_x) < 127) cross_x += 1;
            try expect(@abs(@as(f32, @floatFromInt(cross_x)) + 0.5 - want_x) <= 1.1, "step {d}: right-edge block at {d}, want {d:.1}", .{ i, cross_x, want_x });
            const want_y = (392 - cam_y) * 2;
            var cross_y: usize = 0;
            while (cross_y < canvas_h and luma(pixels, cross_y * canvas_w + 1050) < 127) cross_y += 1;
            try expect(@abs(@as(f32, @floatFromInt(cross_y)) + 0.5 - want_y) <= 1.1, "step {d}: bottom-edge block at {d}, want {d:.1}", .{ i, cross_y, want_y });
        }
    }
    checks += 2;
    // The world position of the crystal does not change, so the centroid in world pixels stays put to a fraction of a pixel
    // even though the snapped camera jumps every fourth step (the sub-pixel offset hides the jumps).
    var lo: f32 = centroids[0];
    var hi: f32 = centroids[0];
    for (centroids) |c| {
        lo = @min(lo, c);
        hi = @max(hi, c);
    }
    try expect(hi - lo < 0.6, "the crystal swims by {d:.2} px across the pan", .{hi - lo});
    checks += 1;
    // No allocation and no new GPU objects per frame once warm.
    try rig.select(hero);
    _ = try rig.render(0);
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    const created = rig.drawer.post.created;
    for (0..30) |i| _ = try rig.render(@as(f32, @floatFromInt(i)) / fps);
    try expect(counter.allocations == allocations and counter.resize_index == resizes, "allocation while rendering", .{});
    try expect(rig.drawer.post.created == created, "targets recreated", .{});
    checks += 2;
    std.debug.print("hdr-demo check: {d} checks passed on {s}; mean luma ldr {d:.1}, hdr none {d:.1}, neutral2d {d:.1}, neutral {d:.1}, agx {d:.1}; pan drift {d:.2} px\n", .{ checks, rig.device.name(), means[0], means[1], means[2], means[3], means[4], hi - lo });
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    return run(.from(init), args[1..]);
}

/// The demo with `main`'s arguments (after the program name); the iOS metal check calls it too.
pub fn run(init: Env, args: []const [:0]const u8) !void {
    var shot: ?[]const u8 = null;
    var video: ?[]const u8 = null;
    var seconds: f32 = 8;
    var variant: usize = hero;
    var check = false;
    var shockwave = false;
    var composite = false;
    var frame_wipe = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--check")) {
            check = true;
        } else if (std.mem.eql(u8, arg, "--shockwave")) {
            shockwave = true;
        } else if (std.mem.eql(u8, arg, "--composite")) {
            composite = true;
        } else if (std.mem.eql(u8, arg, "--frame-wipe")) {
            frame_wipe = true;
        } else if (std.mem.eql(u8, arg, "--shot") or std.mem.eql(u8, arg, "--video") or std.mem.eql(u8, arg, "--seconds") or std.mem.eql(u8, arg, "--variant")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("{s}", .{usage});
                return error.InvalidArguments;
            }
            if (std.mem.eql(u8, arg, "--shot")) shot = args[i];
            if (std.mem.eql(u8, arg, "--video")) video = args[i];
            if (std.mem.eql(u8, arg, "--seconds")) seconds = std.fmt.parseFloat(f32, args[i]) catch return error.InvalidArguments;
            if (std.mem.eql(u8, arg, "--variant")) variant = variantByName(args[i]) orelse {
                std.debug.print("variants:", .{});
                for (variants) |v| std.debug.print(" {s}", .{v.name});
                std.debug.print("\n", .{});
                return error.InvalidArguments;
            };
        } else {
            std.debug.print("{s}", .{usage});
            return error.InvalidArguments;
        }
    }
    if (check and frame_wipe) return runWipeCheck(init);
    if (check) return if (composite) runCompositeCheck(init) else if (shockwave) runFxCheck(init) else runCheck(init);
    if (shot) |path| if (frame_wipe) return runWipeShot(init, path);
    if (shot) |path| return runShot(init, path, variant, shockwave, composite);
    if (video) |path| return runVideo(init, path, seconds, variant, shockwave, composite, frame_wipe);
    std.debug.print("{s}", .{usage});
}
