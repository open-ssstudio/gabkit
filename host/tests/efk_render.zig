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
        try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, "offscreen", sdl.SDL_HINT_OVERRIDE));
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
    const lit = try rig.load(block_lit, 6);
    defer lit.release();
    const fx: gpu.Layer = .{ .external = try rig.manager.externalLayer(0) };
    rig.manager.setLight(.{ 0.3, -0.5, 1 }, 0xffffffff, 0x606060ff);

    const unlit_handle = rig.manager.play(unlit, 40, 64, 0);
    const lit_handle = rig.manager.play(lit, 90, 64, 0);
    for (0..3) |_| rig.manager.update(1.0 / 60.0);
    try std.testing.expect(rig.manager.exists(unlit_handle) and rig.manager.exists(lit_handle));
    try rig.render(&.{fx}, background);
    var models: usize = 0;
    var lit_models: usize = 0;
    for (rig.drawn()) |d| {
        if (d.model == 0) continue;
        models += 1;
        try std.testing.expect(d.instance_count >= 1 and d.index_count % 3 == 0 and d.index_count > 0);
        if (d.shader == c.GK_EFK_SHADER_MODEL_LIT or d.shader == c.GK_EFK_SHADER_AD_MODEL_LIT) lit_models += 1;
    }
    try std.testing.expect(models >= 2);
    // Neither sample has an unlit model node; both are lit (one with a normal map).
    try std.testing.expectEqual(models, lit_models);
    try std.testing.expect(rig.manager.stats().model_buffers >= 2);
    const box = rig.changed(background);
    try std.testing.expect(box.count > 800);
    // Both models sit around y = 64 and the frame edges stay clear.
    try std.testing.expect(box.y0 >= 10 and box.y1 <= 118 and box.x0 >= 2 and box.x1 <= 126);
    try std.testing.expect(!std.mem.eql(u8, &rig.at(40, 64), &.{ 100, 100, 100 }));
    try std.testing.expect(!std.mem.eql(u8, &rig.at(90, 64), &.{ 100, 100, 100 }));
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

    try rig.manager.reloadEffect(effect, @embedFile("data/efk/square_b.efkefc"), Files.loader);
    rig.manager.update(1.0 / 60.0);
    try std.testing.expect(rig.manager.exists(handle));
    try rig.render(&.{fx}, background);
    try std.testing.expectEqual([3]u8{ 0, 0, 255 }, rig.at(64, 64));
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
