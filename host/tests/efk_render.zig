//! Effects drawing on the host's GPU device (lavapipe in CI): placement, blend modes, layer order, models, textures,
//! warm-up and allocation. Skipped when no Vulkan or Metal device exists. Effects are Effekseer's own MIT samples.
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const efk = host.efk;
const sdl = host.sdl;
const ui = host.ui;
const c = @import("efk_c");

const square_r = @embedFile("data/efk/square_r.efkefc");
const laser = @embedFile("data/efk/Laser01.efkefc");
const block = @embedFile("data/efk/block_simple.efk");
const block_lit = @embedFile("data/efk/block.efk");
const gpu_sprites = @embedFile("data/efk/GpuParticles_sprite_simple.efkefc");
const gpu_trails = @embedFile("data/efk/GpuParticles_trails_simple.efkefc");
const gpu_mesh = @embedFile("data/efk/GpuParticles_mesh_simple.efkefc");

const Files = struct {
    const entries = [_]struct { []const u8, []const u8 }{
        .{ "Texture/LaserMain01.png", @embedFile("data/efk/Texture/LaserMain01.png") },
        .{ "Texture/Particle01.png", @embedFile("data/efk/Texture/Particle01.png") },
        .{ "Texture/Particle02.png", @embedFile("data/efk/Texture/Particle02.png") },
        .{ "Texture/stonewallnormal_mini.png", @embedFile("data/efk/Texture/stonewallnormal_mini.png") },
        .{ "Model/block.efkmodel", @embedFile("data/efk/Model/block.efkmodel") },
        .{ "Model/Cube.efkmodel", @embedFile("data/efk/Model/Cube.efkmodel") },
        .{ "Texture/Cloud01.png", @embedFile("data/efk/Texture/Cloud01.png") },
    };

    fn read(_: ?*anyopaque, path: [:0]const u8) ?[]const u8 {
        for (entries) |entry| if (std.mem.eql(u8, entry[0], path)) return entry[1];
        return null;
    }

    const loader: efk.FileLoader = .{ .read = read };
};

const size = 128;
const background: ui.draw.Color = .{ .r = 100, .g = 100, .b = 100, .a = 255 };
/// Lit models shade to about the grey of `background`, so they are measured against black.
const dark: ui.draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };

const Rig = struct {
    counter: std.testing.FailingAllocator = undefined,
    device: gpu.Device = undefined,
    drawer: gpu.Drawer = undefined,
    target: gpu.Offscreen = undefined,
    manager: efk.Manager = undefined,
    pixels: [size * size * 4]u8 = undefined,

    /// In place: the manager keeps a pointer to the drawer.
    fn start(rig: *Rig) !void {
        try rig.startWith(true);
    }

    fn startWith(rig: *Rig, gpu_particles: bool) !void {
        sdl.SDL_SetMainReady();
        try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
        try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
        errdefer sdl.SDL_Quit();
        rig.device = gpu.Device.init() catch {
            std.debug.print("GPU test skipped: {s}\n", .{sdl.SDL_GetError()});
            return error.SkipZigTest;
        };
        errdefer rig.device.deinit();
        rig.counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        rig.drawer = try gpu.Drawer.init(rig.counter.allocator(), rig.device, .{ .max_quads = 64 });
        errdefer rig.drawer.deinit();
        rig.target = try gpu.Offscreen.init(rig.device, size, size);
        errdefer rig.target.deinit();
        rig.manager = try efk.Manager.init(.{ .max_instances = 500, .allocator = std.testing.allocator, .drawer = &rig.drawer, .gpu_particles = gpu_particles, .gpu_particle_capacity = 16 * 1024 });
        rig.manager.setPixelCamera(size, size, 0, 0);
    }

    /// Effects first: they are released before the manager and the drawer.
    fn stop(rig: *Rig) void {
        rig.manager.deinit();
        rig.target.deinit();
        rig.drawer.deinit();
        rig.device.deinit();
        sdl.SDL_Quit();
    }

    fn load(rig: *Rig, bytes: []const u8, magnification: f32) !efk.Effect {
        return rig.manager.loadEffect(bytes, .{ .magnification = magnification, .loader = Files.loader });
    }

    fn render(rig: *Rig, layers: []const gpu.Layer, clear: ui.draw.Color) !void {
        _ = try rig.drawer.render(rig.target, .{ .layers = layers, .clear = clear });
        try rig.drawer.wait();
        try rig.target.readRgba(&rig.pixels);
    }

    /// `render` with the compose window open around the drawer's render only: the readback creates a command buffer of its own,
    /// which the guard rightly refuses while composing.
    fn renderComposing(rig: *Rig, layers: []const gpu.Layer, clear: ui.draw.Color) !void {
        {
            gpu.Guard.compose_open = true;
            defer gpu.Guard.compose_open = false;
            _ = try rig.drawer.render(rig.target, .{ .layers = layers, .clear = clear });
        }
        try rig.drawer.wait();
        try rig.target.readRgba(&rig.pixels);
    }

    fn at(rig: *const Rig, x: usize, y: usize) [3]u8 {
        const i = (y * size + x) * 4;
        return rig.pixels[i..][0..3].*;
    }

    /// Bounding box of pixels that differ from `clear` by more than 8 in any channel: x0, y0, x1, y1 and the count.
    const Box = struct { x0: usize, y0: usize, x1: usize, y1: usize, count: usize };

    fn changed(rig: *const Rig, clear: ui.draw.Color) Box {
        var box: Box = .{ .x0 = size, .y0 = size, .x1 = 0, .y1 = 0, .count = 0 };
        for (0..size) |y| for (0..size) |x| {
            const p = rig.at(x, y);
            if (@abs(@as(i32, p[0]) - clear.r) > 8 or @abs(@as(i32, p[1]) - clear.g) > 8 or @abs(@as(i32, p[2]) - clear.b) > 8) {
                box.x0 = @min(box.x0, x);
                box.y0 = @min(box.y0, y);
                box.x1 = @max(box.x1, x);
                box.y1 = @max(box.y1, y);
                box.count += 1;
            }
        };
        return box;
    }

    fn drawn(rig: *const Rig) []const c.gk_efk_draw {
        const frame = rig.manager.state.?.frame;
        return frame.draws[0..frame.draw_count];
    }
};

fn solid(x: f32, w: f32, color: ui.draw.Color) gpu.World {
    return .{ .solid = .{ .dst = .{ .x = x, .y = 0, .w = w, .h = size }, .tint = color } };
}

test "an effect draws where it was played and nowhere else" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    const effect = try rig.load(square_r, 4);
    defer effect.release();
    const handle = rig.manager.play(effect, 64, 40, 0);
    for (0..3) |_| rig.manager.update(1.0 / 60.0);
    try std.testing.expect(rig.manager.exists(handle));
    try rig.render(&.{.{ .external = try rig.manager.externalLayer(0) }}, background);

    // A 60 pixel square centred on (64, 40): y is down, like the sprite layers.
    const box = rig.changed(background);
    try std.testing.expect(box.count > 3000);
    try std.testing.expect(box.x0 >= 30 and box.x1 <= 98);
    try std.testing.expect(box.y0 >= 6 and box.y1 <= 74);
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, rig.at(64, 40));
    try std.testing.expectEqual([3]u8{ 100, 100, 100 }, rig.at(64, 100));
    try std.testing.expect(rig.manager.stats().draws > 0);

    // Moving the effect moves the square.
    rig.manager.setLocation(handle, 64, 90, 0);
    rig.manager.update(1.0 / 60.0);
    try rig.render(&.{.{ .external = try rig.manager.externalLayer(0) }}, background);
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, rig.at(64, 90));
    try std.testing.expectEqual([3]u8{ 100, 100, 100 }, rig.at(64, 20));
}

test "an effects layer sits between its neighbours in paint order" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    const effect = try rig.load(square_r, 4);
    defer effect.release();
    _ = rig.manager.play(effect, 64, 64, 0);
    for (0..3) |_| rig.manager.update(1.0 / 60.0);
    const ground = [_]gpu.World{solid(0, size, .{ .r = 100, .g = 100, .b = 100, .a = 255 })};
    const pillar = [_]gpu.World{solid(64, 64, .{ .r = 0, .g = 0, .b = 255, .a = 255 })};
    const fx: gpu.Layer = .{ .external = try rig.manager.externalLayer(0) };

    try rig.render(&.{ .{ .world = &ground }, fx, .{ .world = &pillar } }, background);
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, rig.at(50, 64)); // left of the pillar: the effect
    try std.testing.expectEqual([3]u8{ 0, 0, 255 }, rig.at(80, 64)); // the pillar covers the effect
    try rig.render(&.{ .{ .world = &ground }, .{ .world = &pillar }, fx }, background);
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, rig.at(50, 64));
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, rig.at(80, 64)); // the effect covers the pillar
    try std.testing.expectEqual([3]u8{ 0, 0, 255 }, rig.at(110, 64));

    // Effekseer layers select effects: layer 1 draws nothing for an effect on layer 0, and the drawer's own state
    // (pipeline, scissor, buffers) survives the replay for the layers after it.
    try rig.render(&.{ .{ .world = &ground }, .{ .external = try rig.manager.externalLayer(1) }, .{ .world = &pillar } }, background);
    try std.testing.expectEqual([3]u8{ 100, 100, 100 }, rig.at(50, 64));
    try std.testing.expectEqual([3]u8{ 0, 0, 255 }, rig.at(80, 64));
}

test "an effects layer inside a post bracket draws into the world target, at any world scale" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    try rig.drawer.enablePost(.{ .quality = .low });
    const effect = try rig.load(square_r, 4);
    defer effect.release();
    _ = rig.manager.play(effect, 64, 64, 0);
    for (0..3) |_| rig.manager.update(1.0 / 60.0);
    const ground = [_]gpu.World{solid(0, size, .{ .r = 100, .g = 100, .b = 100, .a = 255 })};
    const fx: gpu.Layer = .{ .external = try rig.manager.externalLayer(0) };
    // The effect's pipelines are made for the world target's format (RGBA8, whatever the swapchain is): warming with
    // the default format covers it.
    try rig.manager.warm(&.{effect}, .{});
    const hud = [_]ui.draw.Command{.{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = 16, .h = 16 }, .tint = .{ .r = 0, .g = 0, .b = 255, .a = 255 } } }};
    const layers = [_]gpu.Layer{ .post_world, .{ .world = &ground }, fx, .{ .post = .{} }, .{ .ui = .{ .commands = &hud } } };

    // Full scale: the effect is where it was played, the neutral chain changes nothing, the UI drawn after is untouched.
    try rig.render(&layers, background);
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, rig.at(64, 64));
    try std.testing.expectEqual([3]u8{ 100, 100, 100 }, rig.at(64, 120));
    try std.testing.expectEqual([3]u8{ 0, 0, 255 }, rig.at(4, 4));
    const full = rig.changed(.{ .r = 100, .g = 100, .b = 100, .a = 255 });
    try std.testing.expect(full.count > 3000);

    // Half scale: the same picture within a texel, so the layer's clip and coordinates follow the world target.
    try rig.drawer.setPostConfig(.{ .quality = .low, .scale = 0.5 });
    try rig.render(&layers, background);
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, rig.at(64, 64));
    try std.testing.expectEqual([3]u8{ 100, 100, 100 }, rig.at(64, 120));
    try std.testing.expectEqual([3]u8{ 0, 0, 255 }, rig.at(4, 4));
    const half = rig.changed(.{ .r = 100, .g = 100, .b = 100, .a = 255 });
    try std.testing.expect(@abs(@as(i64, @intCast(half.count)) - @as(i64, @intCast(full.count))) < 600);
}

test "an effects layer in an HDR world draws with RGBA16F pipelines warmed up front and creates none mid-frame" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    try rig.drawer.enablePost(.{ .quality = .medium, .hdr = true });
    // The warm format follows what the GPU granted; lavapipe grants RGBA16F, a GPU without it warms RGBA8 and the test
    // then checks the same thing for that format.
    const world_format = rig.drawer.postWorldFormat();
    const effect = try rig.load(square_r, 4);
    defer effect.release();
    _ = rig.manager.play(effect, 64, 64, 0);
    try rig.manager.warm(&.{effect}, .{ .format = world_format });
    const warmed = rig.manager.stats().pipelines;
    try std.testing.expect(warmed >= 1);
    const ground = [_]gpu.World{solid(0, size, .{ .r = 100, .g = 100, .b = 100, .a = 255 })};
    const fx: gpu.Layer = .{ .external = try rig.manager.externalLayer(0) };
    const layers = [_]gpu.Layer{ .post_world, .{ .world = &ground }, fx, .{ .post = .{ .tonemap = .none } } };
    const counters = gpu.gpu_counters;
    const before = counters.*;
    // Inside the compose window, where a pipeline created on first use would be counted.
    for (0..4) |_| {
        rig.manager.update(1.0 / 60.0);
        try rig.renderComposing(&layers, background);
    }
    try std.testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
    try std.testing.expectEqual(warmed, rig.manager.stats().pipelines);
    try std.testing.expect(rig.drawer.hdrActive() == (world_format == sdl.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_FLOAT));
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, rig.at(64, 64));
    try std.testing.expectEqual([3]u8{ 100, 100, 100 }, rig.at(64, 120));
}

test "an effects layer in an HDR world that was not warmed creates its pipeline mid-frame, and the guard counts it" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    try rig.drawer.enablePost(.{ .quality = .medium, .hdr = true });
    const effect = try rig.load(square_r, 4);
    defer effect.release();
    _ = rig.manager.play(effect, 64, 64, 0);
    const ground = [_]gpu.World{solid(0, size, .{ .r = 100, .g = 100, .b = 100, .a = 255 })};
    const fx: gpu.Layer = .{ .external = try rig.manager.externalLayer(0) };
    const layers = [_]gpu.Layer{ .post_world, .{ .world = &ground }, fx, .{ .post = .{ .tonemap = .none } } };
    // A frame without the effect first, so the post targets exist and only the effect's own pipeline is left to create.
    try rig.render(&.{ .post_world, .{ .world = &ground }, .{ .post = .{ .tonemap = .none } } }, background);
    try std.testing.expectEqual(@as(u32, 0), rig.manager.stats().pipelines);
    const counters = gpu.gpu_counters;
    const before = counters.*;
    rig.manager.update(1.0 / 60.0);
    try rig.renderComposing(&layers, background);
    try std.testing.expect(rig.manager.stats().pipelines >= 1);
    try std.testing.expectEqual(@as(u64, rig.manager.stats().pipelines), counters.violations - before.violations);
}

test "an unwarmed effect is counted while the command buffer records, with the compose window already closed (the present flow)" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    try rig.drawer.enablePost(.{ .quality = .medium, .hdr = true });
    const effect = try rig.load(square_r, 4);
    defer effect.release();
    _ = rig.manager.play(effect, 64, 64, 0);
    const ground = [_]gpu.World{solid(0, size, .{ .r = 100, .g = 100, .b = 100, .a = 255 })};
    const fx: gpu.Layer = .{ .external = try rig.manager.externalLayer(0) };
    const layers = [_]gpu.Layer{ .post_world, .{ .world = &ground }, fx, .{ .post = .{ .tonemap = .none } } };
    // `Drawer.present` closes the compose window before the frame's command buffer is recorded and the external layer draws;
    // `render` here does the same with the window closed, so only `frame_recording` can see the creation.
    try rig.render(&.{ .post_world, .{ .world = &ground }, .{ .post = .{ .tonemap = .none } } }, background);
    const counters = gpu.gpu_counters;
    const before = counters.*;
    rig.manager.update(1.0 / 60.0);
    try rig.render(&layers, background);
    try std.testing.expect(rig.manager.stats().pipelines >= 1);
    try std.testing.expectEqual(@as(u64, rig.manager.stats().pipelines), counters.violations - before.violations);
}

/// The scenario of the format listener: a manager warmed for RGBA8 (the first warm of a game), then post turns HDR on, then a frame draws the effect in the
/// HDR world. Returns the pipelines created mid-frame (what the guard counted) and the manager's pipelines before and after that frame.
fn hdrAfterWarm(rig: *Rig, listen: bool, set_while_composing: bool) !struct { violations: u64, before: u32, after: u32, hdr: bool } {
    try rig.drawer.enablePost(.{ .quality = .medium });
    const effect = try rig.load(square_r, 4);
    defer effect.release();
    _ = rig.manager.play(effect, 64, 64, 0);
    try rig.manager.warm(&.{effect}, .{});
    if (listen) try rig.manager.listenFormats();
    // The manual warm for the HDR format is what the listener replaces: it is not called here.
    {
        // A config set from a game's frame callback is deferred to the next boundary, which is where the listener hears it.
        gpu.Guard.compose_open = set_while_composing;
        defer gpu.Guard.compose_open = false;
        try rig.drawer.setPostConfig(.{ .quality = .medium, .hdr = true });
    }
    const before = rig.manager.stats().pipelines;
    const ground = [_]gpu.World{solid(0, size, .{ .r = 100, .g = 100, .b = 100, .a = 255 })};
    const fx: gpu.Layer = .{ .external = try rig.manager.externalLayer(0) };
    const layers = [_]gpu.Layer{ .post_world, .{ .world = &ground }, fx, .{ .post = .{ .tonemap = .none } } };
    const counters = gpu.gpu_counters;
    const marker = counters.violations;
    for (0..4) |_| {
        rig.manager.update(1.0 / 60.0);
        try rig.renderComposing(&layers, background);
    }
    return .{ .violations = counters.violations - marker, .before = before, .after = rig.manager.stats().pipelines, .hdr = rig.drawer.hdrActive() };
}

test "the format listener warms the HDR world's pipelines when HDR turns on, so the first HDR frame creates none mid-frame" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    const r = try hdrAfterWarm(&rig, true, false);
    if (!r.hdr) return error.SkipZigTest; // a GPU without RGBA16F targets: nothing to warm
    try std.testing.expectEqual(@as(u64, 0), r.violations);
    try std.testing.expectEqual(r.before, r.after);
    try std.testing.expect(r.before >= 2); // the RGBA8 pipelines and the HDR ones
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, rig.at(64, 64));
}

test "the format listener also warms a config set while composing: told at the next boundary, so the first HDR frame creates none mid-frame" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    const r = try hdrAfterWarm(&rig, true, true);
    if (!r.hdr) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u64, 0), r.violations);
    try std.testing.expect(r.after >= 2);
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, rig.at(64, 64));
}

test "without the format listener the same scenario creates its HDR pipeline mid-frame, and the guard counts it" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    const r = try hdrAfterWarm(&rig, false, false);
    if (!r.hdr) return error.SkipZigTest;
    try std.testing.expect(r.after > r.before);
    try std.testing.expectEqual(@as(u64, r.after - r.before), r.violations);
}

test "the format listener is optional: unlisten stops it, effects released are forgotten, a late listener warms what was remembered, deinit removes it" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    try rig.drawer.enablePost(.{ .quality = .medium });
    const effect = try rig.load(square_r, 4);
    try rig.manager.warm(&.{effect}, .{});
    const base = rig.manager.stats().pipelines;
    try rig.manager.listenFormats();
    try std.testing.expectEqual(@as(usize, 1), rig.drawer.format_listener_count);
    // Registering announces the RGBA8 slot, which `warm` already did: nothing is warmed again.
    try std.testing.expectEqual(base, rig.manager.stats().pipelines);
    try std.testing.expectEqual(@as(u32, 1), rig.manager.state.?.warm_runs);
    rig.manager.unlistenFormats();
    rig.manager.unlistenFormats();
    try std.testing.expectEqual(@as(usize, 0), rig.drawer.format_listener_count);
    try rig.drawer.setPostConfig(.{ .quality = .medium, .hdr = true });
    if (!rig.drawer.post.wantsHdr()) {
        effect.release();
        return error.SkipZigTest;
    }
    try std.testing.expectEqual(base, rig.manager.stats().pipelines);
    // A late listener warms the HDR slot it missed.
    try rig.manager.listenFormats();
    try std.testing.expect(rig.manager.stats().pipelines > base);
    // A released effect is forgotten: a format change then warms nothing and cannot touch it.
    effect.release();
    try std.testing.expectEqual(@as(usize, 0), rig.manager.state.?.warmed_len);
    const pipelines = rig.manager.stats().pipelines;
    const violations = gpu.gpu_counters.violations;
    const runs = rig.manager.state.?.warm_runs;
    try rig.drawer.setPostConfig(.{ .quality = .medium, .hdr = false });
    try rig.drawer.setPostConfig(.{ .quality = .medium, .hdr = true });
    // The toggle announced the HDR slot going away and coming back: its format was warmed already, so nothing is warmed or created again.
    try std.testing.expectEqual(pipelines, rig.manager.stats().pipelines);
    try std.testing.expectEqual(violations, gpu.gpu_counters.violations);
    try std.testing.expectEqual(runs, rig.manager.state.?.warm_runs);
    // `Manager.deinit` (in `stop`) removes the listener from the drawer.
    try std.testing.expectEqual(@as(usize, 1), rig.drawer.format_listener_count);
}

test "a failed listener warm does not stop the other slots, is not marked warmed, and the next change retries it" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    try rig.drawer.enablePost(.{ .quality = .medium });
    const effect = try rig.load(square_r, 4);
    defer effect.release();
    const state = rig.manager.state.?;
    const rgba8: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM;
    const hdr: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_FLOAT;
    // The remembered warm fails for RGBA8 (the call returns the error, and the effects stay remembered).
    state.fail_warm_format = rgba8;
    try std.testing.expectError(error.InjectedWarmFailure, rig.manager.warm(&.{effect}, .{}));
    try std.testing.expect(!state.isWarmed(rgba8));
    try rig.manager.listenFormats(); // the drawer logs the failed announcement and goes on
    try std.testing.expect(!state.isWarmed(rgba8));
    const before = rig.manager.stats().pipelines;
    try rig.drawer.setPostConfig(.{ .quality = .medium, .hdr = true });
    if (!rig.drawer.post.wantsHdr()) return error.SkipZigTest;
    // The failed RGBA8 slot was reported again with the HDR one, HDR was warmed anyway, RGBA8 failed again.
    try std.testing.expect(state.isWarmed(hdr));
    try std.testing.expect(!state.isWarmed(rgba8));
    try std.testing.expect(rig.manager.stats().pipelines > before);
    // The failure goes away; the next change reports RGBA8 once more and it is warmed.
    state.fail_warm_format = sdl.SDL_GPU_TEXTUREFORMAT_INVALID;
    try rig.drawer.setPostConfig(.{ .quality = .medium, .hdr = false });
    try std.testing.expect(state.isWarmed(rgba8));
    try std.testing.expect(state.isWarmed(hdr));
}

test "every built format is warmed exactly once, whichever of warm and listenFormats comes first" {
    const rgba8: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM;
    const bgra8: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM;
    const hdr: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_FLOAT;
    for ([_]bool{ true, false }) |warm_first| {
        var rig: Rig = .{};
        try rig.start();
        defer rig.stop();
        const effect = try rig.load(square_r, 4);
        defer effect.release();
        const state = rig.manager.state.?;
        // Order 1: warm, then listen. Order 2: listen, then the formats arrive (swapchain, HDR), then warm.
        if (warm_first) {
            try rig.drawer.enablePost(.{ .quality = .medium, .hdr = true });
            if (!rig.drawer.post.wantsHdr()) return error.SkipZigTest;
            try rig.drawer.warm(.{ .target = rig.target, .swapchain_format = bgra8 });
            try rig.manager.warm(&.{effect}, .{});
            try std.testing.expectEqual(@as(u32, 1), state.warm_runs); // the warm itself: no listener yet
            try rig.manager.listenFormats();
        } else {
            try rig.manager.listenFormats();
            try rig.drawer.warm(.{ .target = rig.target, .swapchain_format = bgra8 });
            try rig.drawer.enablePost(.{ .quality = .medium, .hdr = true });
            if (!rig.drawer.post.wantsHdr()) return error.SkipZigTest;
            try std.testing.expectEqual(@as(u32, 0), state.warm_runs); // nothing remembered: nothing to warm
            try rig.manager.warm(&.{effect}, .{});
        }
        try std.testing.expect(state.isWarmed(rgba8) and state.isWarmed(bgra8) and state.isWarmed(hdr));
        try std.testing.expectEqual(@as(usize, 3), state.warmed_format_len);
        try std.testing.expectEqual(@as(u32, 3), state.warm_runs);
        // Nothing more happens on a frame, and a toggle of HDR warms nothing again.
        try rig.drawer.setPostConfig(.{ .quality = .medium, .hdr = false });
        try rig.drawer.setPostConfig(.{ .quality = .medium, .hdr = true });
        try std.testing.expectEqual(@as(u32, 3), state.warm_runs);
        // A new `warm` starts the set over: the manual call plus the other built formats.
        try rig.manager.warm(&.{effect}, .{});
        try std.testing.expectEqual(@as(u32, 6), state.warm_runs);
    }
}

fn digest(manager: efk.Manager) u64 {
    var frame: c.gk_efk_frame = undefined;
    std.debug.assert(c.gk_efk_record(manager.ptr, 1, c.GK_EFK_INVALID_HANDLE, &frame) == c.GK_EFK_OK);
    var h = std.hash.Wyhash.init(0);
    h.update(frame.vertices[0..frame.vertex_bytes]);
    h.update(std.mem.asBytes(&frame.draw_count));
    return h.final();
}

test "a listener-driven re-warm leaves the manager's random stream alone: the effects played afterwards match a manager that never re-warmed" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    // Two managers of their own with a roomy instance pool: the stopped warm instances count against `max_instances` until the next update,
    // which is a side effect documented on `listenFormats` and not what this test measures.
    const options: efk.Options = .{ .max_instances = 8000, .allocator = std.testing.allocator, .drawer = &rig.drawer, .gpu_particles = false };
    var warmed = try efk.Manager.init(options);
    defer warmed.deinit();
    var plain = try efk.Manager.init(options);
    defer plain.deinit();
    warmed.setPixelCamera(size, size, 0, 0);
    plain.setPixelCamera(size, size, 0, 0);
    try rig.drawer.enablePost(.{ .quality = .medium });
    const a = try warmed.loadEffect(laser, .{ .magnification = 10, .loader = Files.loader });
    defer a.release();
    const b = try plain.loadEffect(laser, .{ .magnification = 10, .loader = Files.loader });
    defer b.release();
    try warmed.warm(&.{a}, .{});
    try plain.warm(&.{b}, .{});
    try warmed.listenFormats();
    // The HDR toggle makes the listener play the warm instances on the first manager only.
    const runs = warmed.state.?.warm_runs;
    try rig.drawer.setPostConfig(.{ .quality = .medium, .hdr = true });
    if (!rig.drawer.post.wantsHdr()) return error.SkipZigTest;
    try std.testing.expect(warmed.state.?.warm_runs > runs);
    try std.testing.expectEqual(c.gk_efk_rand_state(plain.ptr), c.gk_efk_rand_state(warmed.ptr));
    // The same live sequence on both: the draws and the vertex bytes are the same.
    for ([_]efk.Manager{ warmed, plain }, [_]efk.Effect{ a, b }) |m, e| {
        _ = m.play(e, 30, 40, 0);
        for (0..5) |_| m.update(1.0 / 60.0);
        _ = m.play(e, 90, 80, 0);
        for (0..7) |_| m.update(1.0 / 60.0);
    }
    try std.testing.expectEqual(digest(plain), digest(warmed));
}

test "a listener warm of a GPU particle effect while others are live: the stopped warm emitter leaves no stale compute entry" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    if (!rig.manager.gpuParticlesSupported()) return error.SkipZigTest;
    try rig.drawer.enablePost(.{ .quality = .medium });
    const effect = try rig.load(gpu_sprites, 1);
    defer effect.release();
    const ground = [_]gpu.World{solid(0, size, .{ .r = 100, .g = 100, .b = 100, .a = 255 })};
    const fx: gpu.Layer = .{ .external = try rig.manager.externalLayer(0) };
    const layers = [_]gpu.Layer{ .post_world, .{ .world = &ground }, fx, .{ .post = .{ .tonemap = .none } } };
    try rig.manager.warm(&.{effect}, .{});
    try rig.manager.listenFormats();
    _ = rig.manager.play(effect, 64, 64, 0);
    for (0..3) |_| {
        rig.manager.update(1.0 / 60.0);
        try rig.renderComposing(&layers, background);
    }
    // The toggle plays the effect aside and stops it; the next compute step must not touch the freed emitter (it used to dereference it).
    try rig.drawer.setPostConfig(.{ .quality = .medium, .hdr = true });
    for (0..3) |_| {
        rig.manager.update(1.0 / 60.0);
        try rig.renderComposing(&layers, background);
    }
    try std.testing.expect(rig.manager.gpuParticles().emitters >= 1);
}

test "an effects layer in a lit bracket is lit before the lights layer and emissive after it" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    try rig.drawer.enableLighting(.{ .quality = .medium, .scale = 1 });
    const effect = try rig.load(square_r, 4);
    defer effect.release();
    _ = rig.manager.play(effect, 64, 64, 0);
    for (0..3) |_| rig.manager.update(1.0 / 60.0);
    const ground = [_]gpu.World{solid(0, size, .{ .r = 100, .g = 100, .b = 100, .a = 255 })};
    const fx: gpu.Layer = .{ .external = try rig.manager.externalLayer(0) };
    try rig.manager.warm(&.{effect}, .{});
    const night: gpu.LightLayer = .{ .ambient = .{ .r = 51, .g = 51, .b = 51, .a = 255 } };

    // After the lights: the effect is emissive, keeps its colour, and the ground is dimmed to a fifth.
    const emissive = [_]gpu.Layer{ .post_world, .{ .world = &ground }, .{ .lights = night }, fx, .{ .post = .{} } };
    try rig.render(&emissive, background);
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, rig.at(64, 64));
    try std.testing.expectEqual([3]u8{ 20, 20, 20 }, rig.at(64, 120));

    // Before the lights: the effect is part of the lit world, so the ambient dims it too.
    const lit = [_]gpu.Layer{ .post_world, .{ .world = &ground }, fx, .{ .lights = night }, .{ .post = .{} } };
    try rig.render(&lit, background);
    const p = rig.at(64, 64);
    try std.testing.expect(p[0] >= 49 and p[0] <= 53 and p[1] == 0 and p[2] == 0);
    try std.testing.expectEqual([3]u8{ 20, 20, 20 }, rig.at(64, 120));
}

test "additive effects add to the background and opaque ones replace it" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    const additive = try rig.load(laser, 10);
    defer additive.release();
    const handle = rig.manager.play(additive, 64, 64, 0);
    for (0..40) |_| rig.manager.update(1.0 / 60.0);
    try std.testing.expect(rig.manager.exists(handle));
    const fx: gpu.Layer = .{ .external = try rig.manager.externalLayer(0) };

    var on_gray: [size * size * 4]u8 = undefined;
    try rig.render(&.{fx}, background);
    @memcpy(&on_gray, &rig.pixels);
    try std.testing.expect(rig.drawn().len > 0);
    var saw_additive = false;
    for (rig.drawn()) |d| {
        try std.testing.expectEqual(@as(u8, c.GK_EFK_TEXTURE_IMAGE), d.texture_kind[0]);
        if (d.blend == 2) saw_additive = true;
    }
    try std.testing.expect(saw_additive);
    try rig.render(&.{fx}, .{ .r = 0, .g = 0, .b = 0, .a = 255 });
    // Additive: source = result on black, and the gray background is added on top (until it clips at 255).
    var matching: usize = 0;
    var lit: usize = 0;
    for (0..size * size) |i| {
        const black = rig.pixels[i * 4 ..][0..3];
        const gray = on_gray[i * 4 ..][0..3];
        if (black[0] < 40 and black[1] < 40 and black[2] < 40) continue;
        lit += 1;
        var all = true;
        for (0..3) |channel| {
            if (@as(i32, black[channel]) + 100 < 250 and @abs(@as(i32, gray[channel]) - black[channel] - 100) > 3) all = false;
        }
        if (all) matching += 1;
    }
    try std.testing.expect(lit > 100);
    try std.testing.expect(matching * 10 > lit * 8);

    // An opaque effect ignores what is behind it.
    const opaque_effect = try rig.load(square_r, 4);
    defer opaque_effect.release();
    rig.manager.stopAll();
    _ = rig.manager.play(opaque_effect, 64, 64, 0);
    for (0..3) |_| rig.manager.update(1.0 / 60.0);
    try rig.render(&.{fx}, background);
    const over_gray = rig.at(64, 64);
    try rig.render(&.{fx}, .{ .r = 0, .g = 0, .b = 0, .a = 255 });
    try std.testing.expectEqual(over_gray, rig.at(64, 64));
}

test "models draw instanced with their own buffers, lit or unlit" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    const unlit = try rig.load(block, 6);
    defer unlit.release();
    // block.efk is an old format (version 7), where Effekseer applies the load magnification to few parameters: scale when played.
    const lit = try rig.load(block_lit, 1);
    defer lit.release();
    const fx: gpu.Layer = .{ .external = try rig.manager.externalLayer(0) };
    rig.manager.setLight(.{ 0.3, -0.5, 1 }, 0xffffffff, 0x606060ff);

    const unlit_handle = rig.manager.play(unlit, 40, 64, 0);
    const lit_handle = rig.manager.play(lit, 90, 64, 0);
    rig.manager.setScale(lit_handle, 12, 12, 12);
    for (0..3) |_| rig.manager.update(1.0 / 60.0);
    try std.testing.expect(rig.manager.exists(unlit_handle) and rig.manager.exists(lit_handle));
    try rig.render(&.{fx}, dark);
    var models: usize = 0;
    var lit_models: usize = 0;
    for (rig.drawn()) |d| {
        if (d.model == 0) continue;
        models += 1;
        try std.testing.expect(d.instance_count >= 1 and d.index_count % 3 == 0 and d.index_count > 0);
        // SDL's Vulkan backend binds a uniform block with a 4096 byte range.
        try std.testing.expect(d.vs_size <= 4096 and d.ps_size <= 4096);
        if (d.shader == c.GK_EFK_SHADER_MODEL_LIT or d.shader == c.GK_EFK_SHADER_AD_MODEL_LIT) lit_models += 1;
    }
    try std.testing.expect(models >= 2);
    // Neither sample has an unlit model node; both are lit (one with a normal map).
    try std.testing.expectEqual(models, lit_models);
    try std.testing.expect(rig.manager.stats().model_buffers >= 2);
    const box = rig.changed(dark);
    try std.testing.expect(box.count > 800);
    // Both models sit around y = 64 and the frame edges stay clear.
    try std.testing.expect(box.y0 >= 10 and box.y1 <= 118 and box.x1 <= 126);
    try std.testing.expect(!std.mem.eql(u8, &rig.at(40, 64), &.{ 0, 0, 0 }));
}

test "warm effects keep drawing without allocating, creating pipelines or growing buffers" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    const effects = [_]efk.Effect{
        try rig.load(square_r, 2),
        try rig.load(laser, 6),
        try rig.load(block, 3),
    };
    defer for (effects) |e| e.release();
    try rig.manager.warm(&effects, .{});
    const after_warm = rig.manager.stats();
    try std.testing.expect(after_warm.pipelines >= 3);
    const fx: gpu.Layer = .{ .external = try rig.manager.externalLayer(0) };
    const ground = [_]gpu.World{solid(0, size, .{ .r = 40, .g = 40, .b = 40, .a = 255 })};
    var handles: [effects.len]efk.Handle = undefined;
    for (&handles, effects, 0..) |*h, e, i| h.* = rig.manager.play(e, 30 + @as(f32, @floatFromInt(i)) * 30, 64, 0);

    // Let every drawer pool and tracking array settle, then measure.
    for (0..60) |_| {
        rig.manager.update(1.0 / 60.0);
        try rig.render(&.{ .{ .world = &ground }, fx }, background);
    }
    const warm_pipelines = rig.manager.stats().pipelines;
    const warm_growths = rig.manager.stats().growths;
    const before = rig.counter.allocated_bytes;
    var drew: u32 = 0;
    for (0..120) |_| {
        rig.manager.update(1.0 / 60.0);
        for (effects, &handles, 0..) |e, *h, i| {
            if (!rig.manager.exists(h.*)) h.* = rig.manager.play(e, 30 + @as(f32, @floatFromInt(i)) * 30, 64, 0);
        }
        try rig.render(&.{ .{ .world = &ground }, fx }, background);
        drew += rig.manager.stats().draws;
    }
    try std.testing.expect(drew > 120);
    try std.testing.expectEqual(before, rig.counter.allocated_bytes);
    try std.testing.expectEqual(warm_pipelines, rig.manager.stats().pipelines);
    try std.testing.expectEqual(warm_growths, rig.manager.stats().growths);
}

test "reloading an effect redraws its playing instances with the new data" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    const effect = try rig.load(square_r, 4);
    defer effect.release();
    const handle = rig.manager.play(effect, 64, 64, 0);
    for (0..3) |_| rig.manager.update(1.0 / 60.0);
    const fx: gpu.Layer = .{ .external = try rig.manager.externalLayer(0) };
    try rig.render(&.{fx}, background);
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, rig.at(64, 64));
    const before = rig.changed(background);

    try rig.manager.reloadEffect(effect, @embedFile("data/efk/square_b.efkefc"), Files.loader);
    rig.manager.update(1.0 / 60.0);
    try std.testing.expect(rig.manager.exists(handle));
    try rig.render(&.{fx}, background);
    try std.testing.expectEqual([3]u8{ 0, 0, 255 }, rig.at(64, 64));
    // The load magnification (4) survives the reload: the same 60 pixel square, not the file's own 15 unit one.
    const after = rig.changed(background);
    try std.testing.expect(before.x1 - before.x0 >= 55);
    try std.testing.expectEqual(before.x0, after.x0);
    try std.testing.expectEqual(before.x1, after.x1);
    try std.testing.expectEqual(before.y0, after.y0);
    try std.testing.expectEqual(before.y1, after.y1);
    // Textured effects reload their images too.
    const textured = try rig.load(laser, 10);
    defer textured.release();
    try rig.manager.reloadEffect(textured, laser, Files.loader);
}

/// Plays a GPU particle effect at the centre and renders it after `frames` updates.
fn playGpu(rig: *Rig, bytes: []const u8, magnification: f32, frames: usize) !efk.Effect {
    const effect = try rig.load(bytes, magnification);
    errdefer effect.release();
    _ = rig.manager.play(effect, 64, 64, 0);
    for (0..frames) |_| {
        rig.manager.update(1.0 / 60.0);
        try rig.render(&.{.{ .external = try rig.manager.externalLayer(0) }}, background);
    }
    return effect;
}

test "GPU particles run in compute passes and draw sprites, trails and meshes from storage buffers" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    if (!rig.manager.gpuParticlesSupported()) {
        std.debug.print("GPU particle test skipped: device allows {d} compute threads\n", .{rig.device.max_compute_threads});
        return error.SkipZigTest;
    }
    const cases = [_]struct { name: []const u8, bytes: []const u8, magnification: f32 }{
        .{ .name = "sprites", .bytes = gpu_sprites, .magnification = 20 },
        .{ .name = "trails", .bytes = gpu_trails, .magnification = 20 },
        .{ .name = "meshes", .bytes = gpu_mesh, .magnification = 8 },
    };
    for (cases) |case| {
        errdefer std.debug.print("GPU particle case {s}\n", .{case.name});
        const effect = try playGpu(&rig, case.bytes, case.magnification, 45);
        defer effect.release();
        try std.testing.expect(!effect.unsupported().gpu_particles);
        const live = rig.manager.gpuParticles();
        try std.testing.expect(live.emitters >= 1 and live.particles > 0);
        try std.testing.expect(rig.manager.stats().dispatches > 0);
        // The draw is one instanced call per emitter, and its pools are resident.
        var draws: usize = 0;
        for (rig.drawn()) |d| {
            if (d.shader != c.GK_EFK_SHADER_GPU_PARTICLES) continue;
            draws += 1;
            try std.testing.expect(d.instance_count >= 256 and d.index_count > 0);
        }
        try std.testing.expect(draws >= 1);
        const box = rig.changed(background);
        try std.testing.expect(box.count > 40);
        // Particles spread around the spawn point and stay in the frame's neighbourhood.
        try std.testing.expect(box.x0 < 100 and box.x1 > 28 and box.y0 < 100 and box.y1 > 28);
        rig.manager.stopAll();
        rig.manager.update(1.0 / 60.0);
        for (0..3) |_| try rig.render(&.{.{ .external = try rig.manager.externalLayer(0) }}, background);
    }
}

test "GPU particle runs are reproducible" {
    var results: [2][size * size * 4]u8 = undefined;
    var counts: [2]u32 = undefined;
    for (&results, &counts) |*pixels, *count| {
        var rig: Rig = .{};
        try rig.start();
        defer rig.stop();
        if (!rig.manager.gpuParticlesSupported()) return error.SkipZigTest;
        const effect = try playGpu(&rig, gpu_sprites, 20, 40);
        defer effect.release();
        count.* = rig.manager.gpuParticles().particles;
        @memcpy(pixels, &rig.pixels);
    }
    // Effekseer seeds each emitter from the manager's generator, which is seeded the same way: same counts, same pixels.
    try std.testing.expectEqual(counts[0], counts[1]);
    try std.testing.expect(counts[0] > 0);
    try std.testing.expectEqualSlices(u8, &results[0], &results[1]);
}

test "a device without GPU particles skips those nodes cleanly" {
    var rig: Rig = .{};
    try rig.startWith(false);
    defer rig.stop();
    try std.testing.expect(!rig.manager.gpuParticlesSupported());
    const effect = try playGpu(&rig, gpu_sprites, 20, 30);
    defer effect.release();
    try std.testing.expect(effect.unsupported().gpu_particles);
    try std.testing.expectEqual(@as(u32, 0), rig.manager.gpuParticles().emitters);
    try std.testing.expectEqual(@as(u32, 0), rig.manager.stats().dispatches);
    try std.testing.expectEqual(@as(usize, 0), rig.changed(background).count);
    // Other effects keep drawing next to it.
    const square = try rig.load(square_r, 4);
    defer square.release();
    _ = rig.manager.play(square, 64, 64, 0);
    for (0..3) |_| rig.manager.update(1.0 / 60.0);
    try rig.render(&.{.{ .external = try rig.manager.externalLayer(0) }}, background);
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, rig.at(64, 64));
}

test "warm GPU particles allocate nothing and create no pipelines" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    if (!rig.manager.gpuParticlesSupported()) return error.SkipZigTest;
    const effects = [_]efk.Effect{ try rig.load(gpu_sprites, 12), try rig.load(gpu_trails, 12) };
    defer for (effects) |e| e.release();
    try rig.manager.warm(&effects, .{});
    for (effects, 0..) |e, i| _ = rig.manager.play(e, 44 + @as(f32, @floatFromInt(i)) * 40, 64, 0);
    const fx: gpu.Layer = .{ .external = try rig.manager.externalLayer(0) };
    for (0..90) |_| {
        rig.manager.update(1.0 / 60.0);
        try rig.render(&.{fx}, background);
    }
    const before = rig.counter.allocated_bytes;
    const pipelines = rig.manager.stats().pipelines;
    const growths = rig.manager.stats().growths;
    var dispatches: u32 = 0;
    for (0..120) |_| {
        rig.manager.update(1.0 / 60.0);
        try rig.render(&.{fx}, background);
        dispatches += rig.manager.stats().dispatches;
    }
    try std.testing.expect(dispatches >= 120);
    try std.testing.expectEqual(before, rig.counter.allocated_bytes);
    try std.testing.expectEqual(pipelines, rig.manager.stats().pipelines);
    try std.testing.expectEqual(growths, rig.manager.stats().growths);
}

/// The centre pixel of the lit cube under a light, with no ambient light: only front faces turned toward the light show.
fn litCube(rig: *Rig, light: [3]f32) ![3]u8 {
    rig.manager.setLight(light, 0xffffffff, 0x000000ff);
    try rig.render(&.{.{ .external = try rig.manager.externalLayer(0) }}, background);
    return rig.at(64, 64);
}

test "culling keeps the front faces whichever way the camera mirrors the picture" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    const effect = try rig.load(block, 6);
    defer effect.release();
    _ = rig.manager.play(effect, 64, 64, 0);
    for (0..3) |_| rig.manager.update(1.0 / 60.0);

    // The pixel camera (negative projection height) and an ordinary one with the same view differ in handedness. A light on
    // the camera side (z toward the camera is negative here) lights the faces we see; a light behind the cube does not.
    // Back faces drawn instead of front faces would swap the two.
    const pixel_cam = try litCube(&rig, .{ 0, 0, -1 });
    try std.testing.expect(pixel_cam[0] > 150);
    try std.testing.expect((try litCube(&rig, .{ 0, 0, 1 }))[0] < 40);
    const view = efk.lookAt(.{ 64, 64, -500 }, .{ 64, 64, 0 }, .{ 0, -1, 0 });
    rig.manager.setCamera(&view, &efk.orthographic(size, size, 1, 1000));
    try std.testing.expect((try litCube(&rig, .{ 0, 0, -1 }))[0] > 150);
    try std.testing.expect((try litCube(&rig, .{ 0, 0, 1 }))[0] < 40);
}

test "pipeline keys mask every field and ignore the winding where nothing is culled" {
    const format = sdl.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM;
    const other = sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM;
    var draw: c.gk_efk_draw = std.mem.zeroes(c.gk_efk_draw);
    draw.shader = c.GK_EFK_SHADER_SPRITE_LIT;
    draw.blend = 1;
    draw.cull = 1;
    const base = efk.pipelineKey(&draw, format);
    // An out-of-range blend is the plain blend and does not spill into the cull, format or winding bits.
    draw.blend = std.math.maxInt(u32);
    try std.testing.expectEqual(base, efk.pipelineKey(&draw, format));
    try std.testing.expect(efk.pipelineKey(&draw, format) != efk.pipelineKey(&draw, other));
    draw.blend = 1;
    draw.cull = 7; // not an Effekseer cull type: drawn double sided
    try std.testing.expect(efk.pipelineKey(&draw, format) != base);
    draw.cull = 2;
    const double_sided = efk.pipelineKey(&draw, format);
    draw.mirrored = 1;
    try std.testing.expectEqual(double_sided, efk.pipelineKey(&draw, format));
    draw.cull = 1;
    try std.testing.expect(efk.pipelineKey(&draw, format) != base); // winding differs
    draw.mirrored = 0;
    draw.shader = c.GK_EFK_SHADER_SPRITE_UNLIT;
    try std.testing.expect(efk.pipelineKey(&draw, format) != base);
    draw.shader = c.GK_EFK_SHADER_SPRITE_LIT;
    for (0..5) |blend| {
        for (0..5) |other_blend| {
            if (other_blend == blend) continue;
            var first = draw;
            first.blend = @intCast(blend);
            var second = draw;
            second.blend = @intCast(other_blend);
            try std.testing.expect(efk.pipelineKey(&first, format) != efk.pipelineKey(&second, format));
        }
    }
}

test "recorded draws never carry a blend or cull outside Effekseer's enums" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    if (!rig.manager.gpuParticlesSupported()) return error.SkipZigTest;
    // The CPU sprites of a GPU particle node record an AlphaBlend of -1.
    const effect = try playGpu(&rig, gpu_trails, 20, 20);
    defer effect.release();
    try std.testing.expect(rig.drawn().len > 0);
    for (rig.drawn()) |d| {
        try std.testing.expect(d.blend <= 4);
        try std.testing.expect(d.cull <= 2);
    }
}

/// Wraps an effects layer and rewrites the blend of every draw it records before the pipelines are made.
const Reblend = struct {
    var inner: gpu.ExternalLayer = undefined;
    var blend: u32 = 0;

    fn prepare(owner: *anyopaque, cmd: *sdl.SDL_GPUCommandBuffer, mask: u32) gpu.hook.Error!void {
        const state: *efk.render.State = @ptrCast(@alignCast(owner));
        // Record, patch, then upload: `Manager.prepare` would create the pipelines of the original blends.
        var frame: c.gk_efk_frame = undefined;
        if (c.gk_efk_record(state.manager.?, mask, c.GK_EFK_INVALID_HANDLE, &frame) != c.GK_EFK_OK) return error.EffectFailed;
        for (@constCast(frame.draws)[0..frame.draw_count]) |*d| d.blend = blend;
        state.upload(state.manager.?, cmd, &frame, true) catch |e| return gpu.hook.narrow(e);
    }

    fn draw(owner: *anyopaque, cmd: *sdl.SDL_GPUCommandBuffer, pass: *sdl.SDL_GPURenderPass, layer: u5, format: sdl.SDL_GPUTextureFormat) gpu.hook.Error!u32 {
        return inner.vtable.draw(owner, cmd, pass, layer, format);
    }

    fn finish(_: *anyopaque, _: bool) void {}

    fn reserve(_: *anyopaque) gpu.hook.Error!void {}

    const vtable: gpu.ExternalLayer.VTable = .{ .reserve = reserve, .prepare = prepare, .finish = finish, .draw = draw };
};

test "every blend mode combines source and background as Effekseer's reference renderer does" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    const effect = try rig.load(square_r, 4);
    defer effect.release();
    _ = rig.manager.play(effect, 64, 64, 0);
    for (0..3) |_| rig.manager.update(1.0 / 60.0);
    Reblend.inner = try rig.manager.externalLayer(0);
    var layer = Reblend.inner;
    layer.vtable = &Reblend.vtable;
    // A pure red, fully opaque source over a 100 grey background.
    const cases = [_]struct { blend: u32, want: [3]u8 }{
        .{ .blend = 0, .want = .{ 255, 0, 0 } }, // opacity replaces
        .{ .blend = 1, .want = .{ 255, 0, 0 } }, // normal at alpha 1
        .{ .blend = 2, .want = .{ 255, 100, 100 } }, // add: 100 + 255 clips
        .{ .blend = 3, .want = .{ 0, 100, 100 } }, // subtract: background - source
        .{ .blend = 4, .want = .{ 100, 0, 0 } }, // multiply: background * source
    };
    for (cases) |case| {
        Reblend.blend = case.blend;
        try rig.render(&.{.{ .external = layer }}, background);
        const got = rig.at(64, 64);
        errdefer std.debug.print("blend {d}: got {any} want {any}\n", .{ case.blend, got, case.want });
        for (got, case.want) |g, w| try std.testing.expect(@abs(@as(i32, g) - w) <= 3);
    }
}

/// An external layer whose prepare fails while `fail` is set, to test the drawer's recovery.
const Failing = struct {
    var token: u8 = 0;
    var fail = true;

    fn prepare(_: *anyopaque, _: *sdl.SDL_GPUCommandBuffer, _: u32) gpu.hook.Error!void {
        if (fail) return error.EffectFailed;
    }
    fn finish(_: *anyopaque, _: bool) void {}
    fn draw(_: *anyopaque, _: *sdl.SDL_GPUCommandBuffer, _: *sdl.SDL_GPURenderPass, _: u5, _: sdl.SDL_GPUTextureFormat) gpu.hook.Error!u32 {
        return 0;
    }
    fn reserve(_: *anyopaque) gpu.hook.Error!void {}
    const vtable: gpu.ExternalLayer.VTable = .{ .reserve = reserve, .prepare = prepare, .finish = finish, .draw = draw };
    fn layer() gpu.ExternalLayer {
        return .{ .owner = &token, .vtable = &vtable };
    }
};

fn litModelFrame(failing_first: bool, pixels: *[size * size * 4]u8) !void {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    const effect = try rig.load(block_lit, 1);
    defer effect.release();
    rig.manager.setScale(rig.manager.play(effect, 64, 64, 0), 12, 12, 12);
    for (0..3) |_| rig.manager.update(1.0 / 60.0);
    rig.manager.setLight(.{ 0, 0, -1 }, 0xffffffff, 0x404040ff);
    const fx: gpu.Layer = .{ .external = try rig.manager.externalLayer(0) };
    if (failing_first) {
        // The frame fails after the effects recorded their model buffer and texture uploads: that command buffer is cancelled.
        Failing.fail = true;
        try std.testing.expectError(error.EffectFailed, rig.render(&.{ fx, .{ .external = Failing.layer() } }, dark));
        Failing.fail = false;
    }
    try rig.render(&.{fx}, dark);
    try std.testing.expect(rig.changed(dark).count > 500);
    pixels.* = rig.pixels;
}

test "a frame that fails after the effects were prepared does not leave empty buffers marked resident" {
    var clean: [size * size * 4]u8 = undefined;
    var recovered: [size * size * 4]u8 = undefined;
    try litModelFrame(false, &clean);
    try litModelFrame(true, &recovered);
    try std.testing.expectEqualSlices(u8, &clean, &recovered);
}

/// Counts SDL's own allocations, like the drawer tests do.
const Memory = struct {
    var calls: std.atomic.Value(usize) = .init(0);
    var original_malloc: sdl.SDL_malloc_func = null;
    var original_calloc: sdl.SDL_calloc_func = null;
    var original_realloc: sdl.SDL_realloc_func = null;
    var original_free: sdl.SDL_free_func = null;

    fn malloc(bytes: usize) callconv(.c) ?*anyopaque {
        _ = calls.fetchAdd(1, .monotonic);
        return original_malloc.?(bytes);
    }

    fn calloc(n: usize, each: usize) callconv(.c) ?*anyopaque {
        _ = calls.fetchAdd(1, .monotonic);
        return original_calloc.?(n, each);
    }

    fn realloc(ptr: ?*anyopaque, bytes: usize) callconv(.c) ?*anyopaque {
        _ = calls.fetchAdd(1, .monotonic);
        return original_realloc.?(ptr, bytes);
    }
};

test "an effects layer adds no SDL allocation to warm frames, which are not waited on one by one" {
    sdl.SDL_GetMemoryFunctions(&Memory.original_malloc, &Memory.original_calloc, &Memory.original_realloc, &Memory.original_free);
    try std.testing.expect(sdl.SDL_SetMemoryFunctions(Memory.malloc, Memory.calloc, Memory.realloc, Memory.original_free));
    defer _ = sdl.SDL_SetMemoryFunctions(Memory.original_malloc, Memory.original_calloc, Memory.original_realloc, Memory.original_free);
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    const effects = [_]efk.Effect{
        try rig.load(square_r, 2),
        try rig.load(laser, 6),
        try rig.load(block, 3),
    };
    defer for (effects) |e| e.release();
    try rig.manager.warm(&effects, .{});
    const ground = [_]gpu.World{solid(0, size, .{ .r = 40, .g = 40, .b = 40, .a = 255 })};
    const layers = [_]gpu.Layer{ .{ .world = &ground }, .{ .external = try rig.manager.externalLayer(0) } };
    const frame: gpu.Frame = .{ .layers = &layers, .clear = background };
    try rig.drawer.warm(.{ .target = rig.target, .frame = frame });
    var handles: [effects.len]efk.Handle = undefined;
    for (&handles, effects, 0..) |*h, e, i| h.* = rig.manager.play(e, 30 + @as(f32, @floatFromInt(i)) * 30, 64, 0);

    // Frames go out back to back: the drawer only waits for the fence of the slot it reuses, so up to its slot count of
    // frames are in flight. (lavapipe finishes work quickly, so this does not prove behaviour under a slow GPU; it proves
    // the effects layer takes one command buffer and one submit per frame and creates nothing once warm.)
    const frames = 64;
    for (0..2) |phase| {
        const before = Memory.calls.load(.monotonic);
        const bytes = rig.counter.allocated_bytes;
        for (0..frames) |_| {
            rig.manager.update(1.0 / 60.0);
            for (effects, &handles, 0..) |e, *h, i| {
                if (!rig.manager.exists(h.*)) h.* = rig.manager.play(e, 30 + @as(f32, @floatFromInt(i)) * 30, 64, 0);
            }
            _ = try rig.drawer.render(rig.target, frame);
        }
        try rig.drawer.wait();
        if (phase == 1) {
            const allocs = Memory.calls.load(.monotonic) - before;
            std.debug.print("effects layer, {d} warm frames: SDL {d} allocation calls\n", .{ frames, allocs });
            try std.testing.expectEqual(@as(usize, 0), allocs);
            try std.testing.expectEqual(bytes, rig.counter.allocated_bytes);
        }
    }
}

test "an effect loaded inside the compose window draws, and its textures are released through the drawer" {
    var rig: Rig = .{};
    try rig.start();
    var stopped = false;
    defer if (!stopped) rig.stop();
    const violations = gpu.gpu_counters.violations;
    {
        // The host composes the frame with the window open: the load defers, Effekseer must still hold a resolvable handle.
        gpu.Guard.compose_open = true;
        defer gpu.Guard.compose_open = false;
        const effect = try rig.load(laser, 10);
        defer effect.release();
        _ = rig.manager.play(effect, 64, 64, 0);
        for (0..40) |_| rig.manager.update(1.0 / 60.0);
        gpu.Guard.compose_open = false;
        // Warmed first: an unwarmed effect now counts its pipeline creation while the frame records (`pipelineCreationLazy`).
        try rig.manager.warm(&.{effect}, .{});
        const fx: gpu.Layer = .{ .external = try rig.manager.externalLayer(0) };
        try rig.render(&.{fx}, .{ .r = 0, .g = 0, .b = 0, .a = 255 });
        try std.testing.expect(rig.drawn().len > 0);
        try std.testing.expect(rig.changed(.{ .r = 0, .g = 0, .b = 0, .a = 255 }).count > 100);
        try std.testing.expect(rig.drawer.residentBytes() > 12);
    }
    try std.testing.expectEqual(violations, gpu.gpu_counters.violations);
    // Everything the manager held goes back through the drawer: its textures (and the effect's) leave the resident count.
    rig.manager.deinit();
    rig.target.deinit();
    stopped = true;
    // Only the drawer's own 1x1 solid texture (4 bytes) is left.
    try std.testing.expectEqual(@as(u64, 4), rig.drawer.residentBytes());
    rig.drawer.deinit();
    rig.device.deinit();
    sdl.SDL_Quit();
}

test "an effect released after its manager does not touch freed renderer state" {
    var rig: Rig = .{};
    try rig.start();
    const effect = try rig.load(laser, 10);
    _ = rig.manager.play(effect, 64, 64, 0);
    rig.manager.update(1.0 / 60.0);
    try rig.render(&.{.{ .external = try rig.manager.externalLayer(0) }}, background);
    // The manager goes first; the effect's textures are released through the state it still needs.
    rig.manager.deinit();
    effect.release();
    rig.target.deinit();
    try std.testing.expectEqual(@as(u64, 4), rig.drawer.residentBytes());
    rig.drawer.deinit();
    rig.device.deinit();
    sdl.SDL_Quit();
}

test "a frame that fails before its command buffer exists drops the compute steps it reserved" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    if (!rig.manager.gpuParticlesSupported()) return error.SkipZigTest;
    gpu.Health.quiet = true;
    defer gpu.Health.quiet = false;
    const effect = try playGpu(&rig, gpu_sprites, 20, 10);
    defer effect.release();
    const fx: gpu.Layer = .{ .external = try rig.manager.externalLayer(0) };
    rig.manager.update(1.0 / 60.0);
    gpu.Health.inject_command_failures = 1;
    try std.testing.expectError(error.GpuCommand, rig.drawer.render(rig.target, .{ .layers = &.{fx}, .clear = background }));
    try std.testing.expect(rig.manager.state.?.reserved == null);
    // The next frame records its own steps and draws.
    rig.manager.update(1.0 / 60.0);
    try rig.render(&.{fx}, background);
    try std.testing.expect(rig.changed(background).count > 40);
}

test "soft particles fade where an effect meets the geometry of the scene under it, and only when asked" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    const g3 = host.scene3d;
    const bytes = try host.shapes.cube(std.testing.allocator, 1, .{ .metallic = 0, .roughness = 1 }, &.{});
    defer std.testing.allocator.free(bytes);
    const mesh = try rig.drawer.loadMesh(bytes, null);
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(g3.Vec3.init(0, 2, 6), g3.Vec3.init(0, 0.4, 0), g3.Vec3.unit_y);
    const ground = [_]gpu.Instance3d{.{ .mesh = mesh, .world = g3.Mat4.fromTrs(.{ .translation = g3.Vec3.init(0, -0.1, 0), .scale = g3.Vec3.init(40, 0.2, 40) }) }};
    var scene: gpu.Scene3d = .{
        .camera = cam,
        .clear = .{ .color_depth = dark },
        .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 0.8, 0.8, 0.8 } } },
        .instances = &ground,
    };
    const effect = try rig.load(square_r, 0.1);
    defer effect.release();
    const handle = rig.manager.play(effect, 0, 0, 0);
    for (0..3) |_| rig.manager.update(1.0 / 60.0);
    try std.testing.expect(rig.manager.exists(handle));
    const px = struct {
        fn of(r: *const Rig, c3: g3.Camera, p: g3.Vec3) [3]u8 {
            const s = c3.project(p, .{ .width = size, .height = size }).?;
            return r.at(@intFromFloat(s.x), @intFromFloat(s.y));
        }
    };
    const below = g3.Vec3.init(0, -0.4, 0);
    const near = g3.Vec3.init(0, 0.1, 0);
    const high = g3.Vec3.init(0, 0.6, 0);
    rig.manager.setSceneCamera(cam, size, size);
    effect.setSoftDistance(2, 0, 0);

    // The scene does not ask for the fade: the effect draws whole, over the ground it is partly under.
    try rig.render(&.{ .{ .scene3d = scene }, .{ .external = try rig.manager.externalLayer(0) } }, dark);
    try std.testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().soft_scenes);
    try std.testing.expect(rig.drawer.softDepth() == null);
    const plain_below = px.of(&rig, cam, below);
    const plain_near = px.of(&rig, cam, near);
    try std.testing.expect(plain_below[0] > 200 and plain_below[1] < 40);
    try std.testing.expect(plain_near[0] > 200 and plain_near[1] < 40);

    // With it: below the ground the effect is gone, near the contact it is partly faded, above it is whole again.
    scene.soft_particles = true;
    try rig.render(&.{ .{ .scene3d = scene }, .{ .external = try rig.manager.externalLayer(0) } }, dark);
    try std.testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().soft_scenes);
    const soft_below = px.of(&rig, cam, below);
    const soft_near = px.of(&rig, cam, near);
    const soft_high = px.of(&rig, cam, high);
    try std.testing.expect(soft_below[1] > 150);
    try std.testing.expect(soft_near[1] > plain_near[1] + 60);
    try std.testing.expect(soft_high[1] < soft_near[1]);
    try std.testing.expect(soft_high[0] > 150 and soft_high[1] < 120);

    // A layer drawn before the soft scene's pass does not see its depth (the kept texture still holds the frame before's): it draws
    // as it does with the fade off, whatever the scene after it asks for.
    // The scene after the layer draws one small cube off to the side (and keeps the effect visible); the kept depth still holds the
    // ground of the frames before, which a stale read would fade the effect against.
    const corner = [_]gpu.Instance3d{.{ .mesh = mesh, .world = g3.Mat4.fromTrs(.{ .translation = g3.Vec3.init(-3, 0.5, 0), .scale = g3.Vec3.init(0.2, 0.2, 0.2) }) }};
    var over = scene;
    over.instances = &corner;
    over.clear = .none;
    over.soft_particles = false;
    const before = [_]gpu.Layer{ .{ .external = try rig.manager.externalLayer(0) }, .{ .scene3d = over } };
    try rig.render(&before, dark);
    const without = rig.pixels;
    over.soft_particles = true;
    const soft_before = [_]gpu.Layer{ .{ .external = try rig.manager.externalLayer(0) }, .{ .scene3d = over } };
    try rig.render(&soft_before, dark);
    try std.testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().soft_scenes);
    try std.testing.expect(rig.drawer.softDepth() != null);
    try std.testing.expectEqualSlices(u8, &without, &rig.pixels);
    try std.testing.expect(rig.changed(dark).count > 40);

    // A camera set the plain way turns the fade off again: the effect draws whole.
    rig.manager.setSceneCamera(cam, size, size);
    rig.manager.setCamera(&efk.lookAt(.{ 0, 2, 6 }, .{ 0, 0.4, 0 }, .{ 0, 1, 0 }), &efk.orthographic(8, 8, 0.1, 100));
    try rig.render(&.{ .{ .scene3d = scene }, .{ .external = try rig.manager.externalLayer(0) } }, dark);
    try std.testing.expectEqual(@as(u32, 0), rig.drawn()[0].soft_offset);
}

test "setSceneCamera takes the aspect from the scene's size: on a wide target the effect lands where the scene's own projection puts it" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    const g3 = host.scene3d;
    // A 2:1 target; the camera is built with aspect 1, which the scene (and so the effect's camera) must not keep.
    rig.target.deinit();
    rig.target = try gpu.Offscreen.init(rig.device, size, size / 2);
    const bytes = try host.shapes.cube(std.testing.allocator, 1, .{ .metallic = 0, .roughness = 1 }, &.{});
    defer std.testing.allocator.free(bytes);
    const mesh = try rig.drawer.loadMesh(bytes, null);
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(g3.Vec3.init(0, 2, 6), g3.Vec3.init(0, 0.4, 0), g3.Vec3.unit_y);
    const ground = [_]gpu.Instance3d{.{ .mesh = mesh, .world = g3.Mat4.fromTrs(.{ .translation = g3.Vec3.init(0, -0.1, 0), .scale = g3.Vec3.init(40, 0.2, 40) }) }};
    const scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = dark }, .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 0.8, 0.8, 0.8 } } }, .instances = &ground };
    const effect = try rig.load(square_r, 0.1);
    defer effect.release();
    _ = rig.manager.play(effect, 2, 0, 0);
    for (0..3) |_| rig.manager.update(1.0 / 60.0);
    rig.manager.setSceneCamera(cam, size, size / 2);
    _ = try rig.drawer.render(rig.target, .{ .layers = &.{ .{ .scene3d = scene }, .{ .external = try rig.manager.externalLayer(0) } }, .clear = dark });
    try rig.drawer.wait();
    var wide: [size * (size / 2) * 4]u8 = undefined;
    try rig.target.readRgba(&wide);
    var view = cam;
    view.setAspect(2.0);
    const at = struct {
        fn of(pixels: []const u8, c3: g3.Camera, p: g3.Vec3) [3]u8 {
            const s = c3.project(p, .{ .width = size, .height = size / 2 }).?;
            return pixels[((@as(usize, @intFromFloat(s.y)) * size) + @as(usize, @intFromFloat(s.x))) * 4 ..][0..3].*;
        }
    };
    const inside = at.of(&wide, view, g3.Vec3.init(1.4, 0.1, 0));
    const outside = at.of(&wide, view, g3.Vec3.init(3.2, 0.1, 0));
    try std.testing.expect(inside[0] > 200 and inside[1] < 40);
    try std.testing.expect(!(outside[0] > 200 and outside[1] < 40));
}

test "a reloaded effect keeps its soft particle distances and the unsupported flag follows them" {
    var rig: Rig = .{};
    try rig.start();
    defer rig.stop();
    const effect = try rig.load(square_r, 4);
    defer effect.release();
    try std.testing.expect(!effect.unsupported().soft_particles);
    effect.setSoftDistance(2, 0, 0);
    try std.testing.expect(effect.unsupported().soft_particles);
    try rig.manager.reloadEffect(effect, @embedFile("data/efk/square_b.efkefc"), Files.loader);
    try std.testing.expect(effect.unsupported().soft_particles);
    effect.setSoftDistance(0, 0, 0);
    try std.testing.expect(!effect.unsupported().soft_particles);
    try rig.manager.reloadEffect(effect, @embedFile("data/efk/square_r.efkefc"), Files.loader);
    try std.testing.expect(!effect.unsupported().soft_particles);
}
