//! The Metal check (GKIT-11): the headless demos that cover the drawer's shader paths, run one after another and each saved as
//! PNG files, so the same pictures can be compared between backends.
//!
//! Desktop: `zig build metal-check -- [--out DIR]` runs every step on this machine's GPU without a window (the Vulkan references).
//! iOS: the same steps run inside the app (`zig build ios-metal-sim-run`, `ios-metal-device-run`), one per tick, and write to the
//! app's Documents/metal directory. Every step runs its demo twice: once to write the pictures and once with `--check`, which asserts
//! the pixels the scene needs. Then the app presents a few 2D post and lighting scenes on its real swapchain, ten seconds each, so a
//! screenshot of the app shows the direct path. The log lines `METALCHECK step NAME ok|FAIL ...`, `METALCHECK END N` (offscreen
//! steps) and `METALCHECK swapchain NAME ok|FAIL`, `METALCHECK DONE N` report the result (docs/host.md "Metal check").
const std = @import("std");
const builtin = @import("builtin");
const host = @import("gk_host");
const sdl = host.sdl;

pub const panic = host.crash.panic;

const ios = builtin.os.tag == .ios;

comptime {
    if (ios) host.app.Callbacks(Game).exportMobile();
}

const sprites = @import("sprites-demo.zig");
const sharp = @import("sharp-demo.zig");
const world2d = @import("world2d-demo.zig");
const mask = @import("mask-demo.zig");
const text_fx = @import("text-fx-demo.zig");
const hdr = @import("hdr-demo.zig");
const lighting = @import("lighting-demo.zig");
const scene3d = @import("scene3d-demo.zig");
const perf2d = @import("perf2d.zig");
const common = @import("demo-common.zig");
const gpu = host.gpu;

/// Everything a step needs: the allocator, the Io, and the directory its pictures go to (no trailing slash).
const Env = struct { gpa: std.mem.Allocator, io: std.Io, dir: []const u8 };

const Step = struct {
    name: []const u8,
    run: *const fn (env: Env) anyerror!void,
};

const steps = [_]Step{
    .{ .name = "sprites", .run = spritesStep },
    .{ .name = "sharp", .run = sharpStep },
    .{ .name = "world2d", .run = world2dStep },
    .{ .name = "mask", .run = maskStep },
    .{ .name = "text-fx", .run = textFxStep },
    .{ .name = "particles", .run = particlesStep },
    .{ .name = "hdr", .run = hdrStep },
    .{ .name = "lighting", .run = lightingStep },
    .{ .name = "post-lights", .run = postLightsStep },
    .{ .name = "scene3d", .run = scene3dStep },
};

fn sub(env: Env, name: []const u8) ![:0]u8 {
    return std.fmt.allocPrintSentinel(env.gpa, "{s}/{s}", .{ env.dir, name }, 0);
}

fn spritesStep(env: Env) !void {
    const out = try sub(env, "sprites");
    defer env.gpa.free(out);
    try sprites.run(env.gpa, env.io, &.{ "--out", out });
    try sprites.run(env.gpa, env.io, &.{"--check"});
}

fn sharpStep(env: Env) !void {
    const out = try sub(env, "sharp");
    defer env.gpa.free(out);
    try sharp.run(env.gpa, env.io, &.{ "--out", out });
    try sharp.run(env.gpa, env.io, &.{"--check"});
}

fn world2dStep(env: Env) !void {
    const out = try sub(env, "world2d");
    defer env.gpa.free(out);
    try world2d.run(env.gpa, env.io, &.{ "--out", out });
    try world2d.run(env.gpa, env.io, &.{"--check"});
}

fn maskStep(env: Env) !void {
    try std.Io.Dir.cwd().createDirPath(env.io, env.dir);
    const shot = try sub(env, "mask.png");
    defer env.gpa.free(shot);
    const materials = try sub(env, "mask-materials.png");
    defer env.gpa.free(materials);
    try mask.run(env.gpa, env.io, &.{ "--shot", shot });
    try mask.run(env.gpa, env.io, &.{ "--materials", materials });
    try mask.run(env.gpa, env.io, &.{"--check"});
}

fn textFxStep(env: Env) !void {
    const out = try sub(env, "text-fx.png");
    defer env.gpa.free(out);
    try std.Io.Dir.cwd().createDirPath(env.io, env.dir);
    try text_fx.run(env.gpa, env.io, &.{ "--shot", out });
    try text_fx.run(env.gpa, env.io, &.{"--check"});
}

fn hdrStep(env: Env) !void {
    var arena = std.heap.ArenaAllocator.init(env.gpa);
    defer arena.deinit();
    const d: common.Env = .{ .gpa = env.gpa, .io = env.io, .arena = &arena };
    const plain = try sub(env, "hdr/hdr.png");
    const fx = try sub(env, "hdr/hdr-fx.png");
    const composite = try sub(env, "hdr/hdr-composite.png");
    const wipe = try sub(env, "hdr/hdr-wipe.png");
    defer for ([_][:0]u8{ plain, fx, composite, wipe }) |path| env.gpa.free(path);
    try hdr.run(d, &.{ "--shot", plain });
    try hdr.run(d, &.{ "--shockwave", "--shot", fx });
    try hdr.run(d, &.{ "--composite", "--shot", composite });
    try hdr.run(d, &.{ "--frame-wipe", "--shot", wipe });
    try hdr.run(d, &.{"--check"});
    try hdr.run(d, &.{ "--shockwave", "--check" });
    try hdr.run(d, &.{ "--composite", "--check" });
    try hdr.run(d, &.{ "--frame-wipe", "--check" });
}

fn lightingStep(env: Env) !void {
    var arena = std.heap.ArenaAllocator.init(env.gpa);
    defer arena.deinit();
    const d: common.Env = .{ .gpa = env.gpa, .io = env.io, .arena = &arena };
    const plain = try sub(env, "lighting/lights.png");
    const shadows = try sub(env, "lighting/lights-shadows.png");
    defer for ([_][:0]u8{ plain, shadows }) |path| env.gpa.free(path);
    try lighting.offscreen(d, false, plain);
    try lighting.offscreen(d, true, shadows);
    try lighting.offscreen(d, false, null);
}

/// Post and 2D lights on the 2D phone scene (tools/perf2d.zig): every post tier and tone mapper, HDR, lights with and without shadows,
/// and both together. Skips the timing-only ablations. Each variant also saves its picture as vNN-NAME.png.
fn postLightsStep(env: Env) !void {
    const out = try sub(env, "perf2d");
    defer env.gpa.free(out);
    var device = try gpu.Device.init();
    defer device.deinit();
    var runner = perf2d.Runner.init(env.gpa, .{ .io = env.io, .out_dir = out, .mode = "0,1,2,3,4,5,6,7,9,10,11,12,13,14,17,18,20,21,22,23", .model = "metal-check" }, device);
    defer runner.release();
    while (!runner.step()) {}
    if (runner.failures != 0) return error.PostLightsFailed;
}

fn scene3dStep(env: Env) !void {
    var arena = std.heap.ArenaAllocator.init(env.gpa);
    defer arena.deinit();
    const d: common.Env = .{ .gpa = env.gpa, .io = env.io, .arena = &arena };
    const names = [_][:0]u8{ try sub(env, "scene3d/scene.png"), try sub(env, "scene3d/ortho.png"), try sub(env, "scene3d/lit.png"), try sub(env, "scene3d/cards.png") };
    defer for (names) |path| env.gpa.free(path);
    try scene3d.run(d, &.{ "--shot", names[0] });
    try scene3d.run(d, &.{ "--ortho", "--shot", names[1] });
    try scene3d.run(d, &.{ "--lit", "--shot", names[2] });
    try scene3d.run(d, &.{ "--cards", "--shot", names[3] });
    try scene3d.run(d, &.{"--check"});
    try scene3d.run(d, &.{ "--cards", "--check" });
}

// Instanced sprite and particle layers (the sprite-instanced and sprite-particle shaders) with a one-page sheet made from the star
// image: straight alpha, additive and a material (glow) on particles, and a flashed sprite grid.
const star_png = @embedFile("mask/star.png");

const SheetRegion = extern struct {
    page: u16 = 0,
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    trim_x: u16 = 0,
    trim_y: u16 = 0,
    source_w: u16,
    source_h: u16,
    reserved: u16 = 0,
    pivot_x: f32,
    pivot_y: f32,
};

const SheetPage = struct { width: u16, height: u16 };

/// The shape `Drawer.loadSpriteSheet` reads (what a baked sprite set has): `pages` and `regions` slices.
const star_set: struct { pages: []const SheetPage, regions: []const SheetRegion } = .{
    .pages = &.{.{ .width = 64, .height = 64 }},
    .regions = &.{
        .{ .x = 0, .y = 0, .w = 64, .h = 64, .source_w = 64, .source_h = 64, .pivot_x = 32, .pivot_y = 32 },
        .{ .x = 0, .y = 0, .w = 32, .h = 64, .source_w = 32, .source_h = 64, .pivot_x = 16, .pivot_y = 32 },
    },
};

fn particlesStep(env: Env) !void {
    const path = try sub(env, "particles/particles.png");
    defer env.gpa.free(path);
    try std.Io.Dir.cwd().createDirPath(env.io, std.fs.path.dirname(path).?);
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    defer sdl.SDL_QuitSubSystem(sdl.SDL_INIT_VIDEO);
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(env.gpa, device, .{});
    defer drawer.deinit();
    try drawer.enableMaterials();
    var target = try gpu.Offscreen.init(device, 480, 640);
    defer target.deinit();
    const sheet = try drawer.loadSpriteSheet(star_set, &.{star_png}, .{});
    defer drawer.releaseSpriteSheet(sheet);

    var grid: [20]gpu.SpriteInstance = undefined;
    for (&grid, 0..) |*sprite, i| {
        const col: f32 = @floatFromInt(i % 5);
        const row: f32 = @floatFromInt(i / 5);
        sprite.* = .{ .x = 50 + col * 90, .y = 50 + row * 80, .scale = 0.6 + 0.1 * col, .region = @intCast(i % 2), .flash = @intCast(i * 12) };
    }
    var straight: [90]gpu.ParticleInstance = undefined;
    var additive: [60]gpu.ParticleInstance = undefined;
    var glowing: [8]gpu.ParticleInstance = undefined;
    for (&straight, 0..) |*p, i| {
        const f: f32 = @floatFromInt(i);
        p.* = .{
            .x = 240 + 190 * @cos(f * 0.43) * (0.3 + f / 130),
            .y = 330 + 190 * @sin(f * 0.43) * (0.3 + f / 130),
            .scale = 0.25 + 0.01 * @mod(f, 17),
            .scale_y = if (i % 3 == 0) 0.2 else 0,
            .rotation = f * 0.37,
            .region = @intCast(i % 2),
            .flags = if (i % 4 == 0) gpu.ParticleInstance.flip_x else 0,
            .tint = gpu.ParticleInstance.packColor(.{ .r = @intCast(@min(255, 80 + i * 2)), .g = @intCast(255 - i * 2), .b = 120, .a = @intCast(255 - i) }),
        };
    }
    for (&additive, 0..) |*p, i| {
        const f: f32 = @floatFromInt(i);
        p.* = .{ .x = 100 + 280 * @mod(f * 0.618, 1), .y = 400 + 200 * @mod(f * 0.37, 1), .scale = 0.5, .rotation = f, .region = 0, .tint = gpu.ParticleInstance.packColor(.{ .r = 255, .g = 140, .b = 60, .a = 180 }) };
    }
    for (&glowing, 0..) |*p, i| {
        const f: f32 = @floatFromInt(i);
        p.* = .{ .x = 60 + f * 55, .y = 590, .scale = 0.5, .rotation = 0.2 * f, .region = 0, .reserved = @intCast(i * 30) };
    }
    const layers = [_]gpu.Layer{
        .{ .sprites = .{ .sheet = sheet, .instances = &grid, .blend = .straight_alpha, .flash = .{ .r = 255, .g = 40, .b = 40, .a = 255 } } },
        .{ .particles = .{ .sheet = sheet, .instances = &straight, .blend = .straight_alpha, .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 } } },
        .{ .particles = .{ .sheet = sheet, .instances = &additive, .blend = .additive } },
        .{ .particles = .{ .sheet = sheet, .instances = &glowing, .blend = .premultiplied_alpha, .material = gpu.Material.glow(.{ .r = 80, .g = 200, .b = 255, .a = 255 }, 2, 8, 1), .filter = .linear } },
    };
    const stats = try drawer.render(target, .{ .layers = &layers, .clear = .{ .r = 18, .g = 22, .b = 40, .a = 255 } });
    if (stats.draws == 0) return error.NothingDrawn;
    try target.writePng(env.gpa, path);
}

fn log(comptime fmt: []const u8, args: anytype) void {
    var buf: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt ++ "\x00", args) catch return;
    sdl.SDL_Log("%s", @as([*:0]const u8, @ptrCast(line.ptr)));
}

/// Runs step `index` and logs its result. Returns whether it passed.
fn runStep(env: Env, index: usize) bool {
    const step = steps[index];
    const start = sdl.SDL_GetTicks();
    step.run(env) catch |failure| {
        log("METALCHECK step {s} FAIL {s} ({s})", .{ step.name, @errorName(failure), std.mem.span(sdl.SDL_GetError()) });
        return false;
    };
    log("METALCHECK step {s} ok {d} ms", .{ step.name, sdl.SDL_GetTicks() - start });
    return true;
}

/// Desktop: every step in one go, no window.
pub fn main(init: std.process.Init) !void {
    defer sdl.SDL_Quit();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var dir: []const u8 = "artifacts/metal-check";
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--out") and i + 1 < args.len) {
            i += 1;
            dir = args[i];
        } else {
            std.debug.print("usage: metal-check [--out DIR]\n", .{});
            return error.InvalidArguments;
        }
    }
    const env: Env = .{ .gpa = init.gpa, .io = init.io, .dir = dir };
    var failed: usize = 0;
    for (0..steps.len) |index| {
        if (!runStep(env, index)) failed += 1;
    }
    log("METALCHECK END {d}", .{failed});
    if (failed != 0) return error.StepFailed;
}

/// The 2D post and lighting variants (indexes into `perf2d.variants`) presented on the real swapchain: no post, lights with post off
/// (the direct path), lights with shadows, post with lights, and HDR post.
const swapchain_variants = [_]usize{ 0, 6, 7, 9, 4 };
const swapchain_frames = 600;

/// iOS: one offscreen step per tick, then the swapchain scenes, so the app stays responsive.
const Game = struct {
    pub const config: host.app.Config = .{ .title = "GabKit Metal check", .fixed_step = 60 };
    dir: [:0]u8 = undefined,
    next: usize = 0,
    failed: usize = 0,
    phase: enum { steps, swapchain, done } = .steps,
    case: usize = 0,
    frames: u32 = 0,
    rig: ?*perf2d.Rig = null,
    swap_failed: usize = 0,

    pub fn init(game: *Game, _: *host.app.Context, _: [][*c]u8) !void {
        const documents = sdl.SDL_GetUserFolder(sdl.SDL_FOLDER_DOCUMENTS) orelse return error.NoDocuments;
        game.* = .{ .dir = try std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s}metal", .{std.mem.span(documents)}, 0) };
        log("METALCHECK start {s}", .{game.dir});
    }

    pub fn tick(game: *Game, ctx: *host.app.Context, _: f32) !void {
        switch (game.phase) {
            .steps => {
                if (game.next == steps.len) {
                    log("METALCHECK END {d}", .{game.failed});
                    game.phase = .swapchain;
                    return;
                }
                const env: Env = .{ .gpa = std.heap.c_allocator, .io = std.Io.Threaded.global_single_threaded.io(), .dir = game.dir };
                if (!runStep(env, game.next)) game.failed += 1;
                game.next += 1;
            },
            .swapchain => {
                // Drawers and pipelines are made outside the compose window, which is `frame`.
                if (game.rig != null and game.frames < swapchain_frames) return;
                if (game.rig) |rig| {
                    rig.destroy();
                    game.rig = null;
                    game.case += 1;
                }
                if (game.case == swapchain_variants.len) {
                    log("METALCHECK DONE {d}", .{game.failed + game.swap_failed});
                    game.phase = .done;
                    return;
                }
                const v = perf2d.variants[swapchain_variants[game.case]];
                game.rig = perf2d.Rig.createFor(std.heap.c_allocator, ctx.device, v, ctx.metrics.pixels) catch |failure| {
                    log("METALCHECK swapchain {s} FAIL {s}", .{ v.name, @errorName(failure) });
                    game.swap_failed += 1;
                    game.case += 1;
                    return;
                };
                game.frames = 0;
                log("METALCHECK swapchain-show {s}", .{v.name});
            },
            .done => {},
        }
    }

    pub fn event(_: *Game, _: *host.app.Context, _: host.app.Event) !void {}

    pub fn frame(game: *Game, ctx: *host.app.Context, _: f32) !void {
        const rig = game.rig orelse return;
        if (game.frames >= swapchain_frames) return;
        _ = rig.drawer.present(ctx.window, rig.frame(2.0)) catch |failure| {
            if (failure == error.SwapchainUnavailable) return;
            log("METALCHECK swapchain {s} FAIL {s}", .{ rig.variant.name, @errorName(failure) });
            game.swap_failed += 1;
            game.frames = swapchain_frames;
            return;
        };
        game.frames += 1;
        if (game.frames == swapchain_frames) log("METALCHECK swapchain {s} ok", .{rig.variant.name});
    }

    pub fn quit(game: *Game, _: *host.app.Context) void {
        if (game.rig) |rig| rig.destroy();
        std.heap.c_allocator.free(game.dir);
    }
};
