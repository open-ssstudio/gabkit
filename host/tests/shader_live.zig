//! Live shader reload on a real device (lavapipe in CI): a game-owned composite override rebuilt from a replacement shader at the next frame,
//! and the old shader kept when a replacement does not build (docs/host.md "Live shaders").
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const ui = host.ui;
const sdl = host.sdl;
const hp = gpu.hookpost;
const modkit = @import("modkit.zig");
const builtin_shaders = @import("../src/gpu/builtin_shaders.zig");

const Color = ui.draw.Color;
const picture = 64;

const solid_spv = @embedFile("data/live-solid.frag.spv");
const solid_msl = @embedFile("data/live-solid.frag.msl");

fn frame(device: gpu.Device, drawer: *gpu.Drawer, target: *gpu.Offscreen, params: gpu.PostParams, out: []u8) !void {
    _ = device;
    const scene = [_]gpu.World{.{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = picture, .h = picture }, .tint = .{ .r = 160, .g = 90, .b = 30, .a = 255 } } }};
    const layers = [_]gpu.Layer{ .post_world, .{ .world = &scene }, .{ .post = params } };
    _ = try modkit.composed(drawer, target.*, .{ .clear = .{ .r = 0, .g = 0, .b = 0, .a = 255 }, .layers = &layers });
    try target.readRgba(out);
}

fn centre(pixels: []const u8) [3]u8 {
    return pixels[(picture / 2 * picture + picture / 2) * 4 ..][0..3].*;
}

test "a replacement shader changes the next frame of a game-owned composite, and one that does not build keeps the last" {
    if (comptime !builtin_shaders.live) return error.SkipZigTest;
    var device = try modkit.gpuDevice();
    defer {
        device.deinit();
        sdl.SDL_Quit();
    }
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 16 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium, .hdr = true });
    var target = try gpu.Offscreen.init(device, picture, picture);
    defer target.deinit();
    const pixels = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(pixels);

    var owner: gpu.post_examples.ReinhardComposite = .{};
    defer owner.deinit(device);
    defer drawer.releaseComposite(&owner);
    const settings: gpu.post_examples.ReinhardComposite.Settings = .{};
    var params: gpu.PostParams = .{};
    params.composite = owner.composite(&settings);
    try drawer.prepareComposite(params.composite.?, .{ .drawable = .{ picture, picture } });

    try frame(device, &drawer, &target, params, pixels);
    const before = centre(pixels);
    try std.testing.expect(before[1] != 255 or before[0] != 0);

    // The reloader hands the compiled pair to the pipes and counts the reload: the next frame boundary rebuilds the pipeline.
    owner.pipes.setOverride(.{ solid_spv, solid_msl });
    builtin_shaders.reloads +%= 1;
    try frame(device, &drawer, &target, params, pixels);
    try std.testing.expectEqual([3]u8{ 0, 255, 0 }, centre(pixels));
    try std.testing.expect(!owner.pipes.anyStale());

    // A frame with nothing new allocates nothing.
    const allocations = counter.allocations;
    try frame(device, &drawer, &target, params, pixels);
    try std.testing.expectEqual(allocations, counter.allocations);

    // A replacement the device cannot build leaves the pipeline that draws.
    owner.pipes.setOverride(.{ "notspirv", "" });
    builtin_shaders.reloads +%= 1;
    try frame(device, &drawer, &target, params, pixels);
    try std.testing.expectEqual([3]u8{ 0, 255, 0 }, centre(pixels));
    // The attempt is stamped: no retry (and no failed build every frame) until the next reload.
    try std.testing.expect(!owner.pipes.anyStale());

    // The next reload that builds takes over again after the failed one: the effect's own shader is back, and so is the first picture.
    owner.pipes.setOverride(null);
    builtin_shaders.reloads +%= 1;
    try frame(device, &drawer, &target, params, pixels);
    try std.testing.expectEqual(before, centre(pixels));
    try std.testing.expect(!owner.pipes.anyStale());
}

test "a post effect not listed in the frame after a reload still rebuilds the next time it is listed" {
    if (comptime !builtin_shaders.live) return error.SkipZigTest;
    var device = try modkit.gpuDevice();
    defer {
        device.deinit();
        sdl.SDL_Quit();
    }
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium, .hdr = true });
    var target = try gpu.Offscreen.init(device, picture, picture);
    defer target.deinit();
    const pixels = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(pixels);

    var listed: modkit.Copy = .{};
    defer listed.deinit(device);
    defer drawer.forgetEffect(&listed);
    var other: modkit.Copy = .{};
    defer other.deinit(device);
    defer drawer.forgetEffect(&other);
    var mine = [_]gpu.PostEffect{listed.effect(.ldr, 0)};
    var theirs = [_]gpu.PostEffect{other.effect(.ldr, 0)};
    try drawer.preparePostEffect(mine[0], .{ .drawable = .{ picture, picture } });
    try drawer.preparePostEffect(theirs[0], .{ .drawable = .{ picture, picture } });
    var with_mine: gpu.PostParams = .{};
    with_mine.effects = &mine;
    var with_theirs: gpu.PostParams = .{};
    with_theirs.effects = &theirs;

    try frame(device, &drawer, &target, with_mine, pixels);
    const before = centre(pixels);
    try std.testing.expect(before[1] != 255 or before[0] != 0);

    // A reload lands, and the next frames list another effect (and none): the effect that is not listed misses them.
    listed.pipes.setOverride(.{ solid_spv, solid_msl });
    builtin_shaders.reloads +%= 1;
    try frame(device, &drawer, &target, with_theirs, pixels);
    try frame(device, &drawer, &target, .{}, pixels);
    try std.testing.expectEqual(before, centre(pixels));
    // Listed again, it draws the new pixel.
    try frame(device, &drawer, &target, with_mine, pixels);
    try std.testing.expectEqual([3]u8{ 0, 255, 0 }, centre(pixels));
}

test "more than 32 listed post effects all rebuild after a reload, and a forgotten one is dropped from the reload marks" {
    if (comptime !builtin_shaders.live) return error.SkipZigTest;
    var device = try modkit.gpuDevice();
    defer {
        device.deinit();
        sdl.SDL_Quit();
    }
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium, .hdr = true });
    var target = try gpu.Offscreen.init(device, picture, picture);
    defer target.deinit();
    const pixels = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(pixels);

    const count = 40;
    var copies: [count]modkit.Copy = @splat(.{});
    var list: [count]gpu.PostEffect = undefined;
    for (&copies, &list, 0..) |*copy, *effect, i| {
        effect.* = copy.effect(.ldr, @intCast(i));
        try drawer.preparePostEffect(effect.*, .{ .drawable = .{ picture, picture } });
    }
    defer for (&copies) |*copy| {
        drawer.forgetEffect(copy);
        copy.deinit(device);
    };
    var params: gpu.PostParams = .{};
    params.effects = &list;
    try frame(device, &drawer, &target, params, pixels);
    const before = centre(pixels);
    try std.testing.expect(before[1] != 255 or before[0] != 0);

    // Only the last effect gets the solid shader: it comes last in the chain, so the picture is its colour once it rebuilt.
    copies[count - 1].pipes.setOverride(.{ solid_spv, solid_msl });
    builtin_shaders.reloads +%= 1;
    try frame(device, &drawer, &target, params, pixels);
    try std.testing.expectEqual([3]u8{ 0, 255, 0 }, centre(pixels));
    try std.testing.expectEqual(@as(usize, count), drawer.live_listed.items.len);

    drawer.forgetEffect(&copies[0]);
    try std.testing.expectEqual(@as(usize, count - 1), drawer.live_listed.items.len);
    for (drawer.live_listed.items) |one| try std.testing.expect(one.owner != @as(*anyopaque, &copies[0]));
}

const base = @import("scene3d.zig");
const g3 = host.scene3d;

test "rebuilding the built-in pipelines draws the same 3D frames, and a replaced built-in shader draws in the next 2D frame" {
    if (comptime !builtin_shaders.live) return error.SkipZigTest;
    const a = std.testing.allocator;
    const rig = try base.Rig.init(a);
    defer rig.deinit(a);
    const saved = builtin_shaders.overrides.snapshot();
    defer builtin_shaders.overrides.restore(saved);

    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(g3.Vec3.init(2.2, 2.4, 3.2), g3.Vec3.zero, g3.Vec3.unit_y);
    var cube = [_]gpu.Instance3d{.{ .mesh = rig.cube, .world = g3.Mat4.fromTrs(.{ .translation = g3.Vec3.zero, .rotation = g3.Quat.fromAxisAngle(g3.Vec3.unit_y, 0.5), .scale = g3.Vec3.splat(1.5) }) }};
    var lamp = [_]gpu.Light3d{.{ .position = .{ 1.5, 1.2, 2 }, .range = 8, .intensity = 5, .color = .{ 1, 0.8, 0.6 } }};
    const black: Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
    const variants = [_]struct { lights: []const gpu.Light3d, ao: bool }{
        .{ .lights = &.{}, .ao = false },
        .{ .lights = &lamp, .ao = false },
        .{ .lights = &lamp, .ao = true },
    };
    var before: [variants.len][base.size * base.size * 4]u8 = undefined;
    for (variants, &before) |v, *shot| {
        var s: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = .{ .sun = .{ .direction = .{ 0.4, -1, -0.5 }, .intensity = 2 }, .ambient = .{ .flat = .{ 0.15, 0.15, 0.2 } } }, .instances = &cube, .lights = v.lights };
        if (v.ao) s.ao = .{ .radius = 0.6 };
        const layers = [_]gpu.Layer{.{ .scene3d = s }};
        try rig.render(.{ .layers = &layers });
        shot.* = rig.pixels;
    }
    // The same shaders again: every set the frames above built is rebuilt, and the pictures do not change.
    try rig.drawer.reloadBuiltins();
    for (variants, before) |v, want| {
        var s: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = black }, .lighting = .{ .sun = .{ .direction = .{ 0.4, -1, -0.5 }, .intensity = 2 }, .ambient = .{ .flat = .{ 0.15, 0.15, 0.2 } } }, .instances = &cube, .lights = v.lights };
        if (v.ao) s.ao = .{ .radius = 0.6 };
        const layers = [_]gpu.Layer{.{ .scene3d = s }};
        try rig.render(.{ .layers = &layers });
        try std.testing.expectEqualSlices(u8, &want, &rig.pixels);
    }

    // A replaced shader of the post chain: the composite paints one colour.
    try rig.drawer.enablePost(.{ .quality = .medium });
    const flat = [_]gpu.World{.{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = base.size, .h = base.size }, .tint = .{ .r = 160, .g = 90, .b = 30, .a = 255 } } }};
    const post = [_]gpu.Layer{ .post_world, .{ .world = &flat }, .{ .post = .{} } };
    try rig.render(.{ .clear = black, .layers = &post });
    try std.testing.expect(!std.mem.eql(u8, &.{ 0, 255, 0 }, rig.pixels[(base.size / 2 * base.size + base.size / 2) * 4 ..][0..3]));
    try builtin_shaders.overrides.put("post_composite", .{ solid_spv, solid_msl });
    try rig.drawer.reloadBuiltins();
    try rig.render(.{ .clear = black, .layers = &post });
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0 }, rig.pixels[(base.size / 2 * base.size + base.size / 2) * 4 ..][0..3]);
}

test "a live reload gives the outline pipelines that failed a second chance" {
    if (comptime !builtin_shaders.live) return error.SkipZigTest;
    const a = std.testing.allocator;
    const rig = try base.Rig.init(a);
    defer rig.deinit(a);
    gpu.Health.quiet = true;
    defer gpu.Health.quiet = false;
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(g3.Vec3.init(0, 0, 3.5), g3.Vec3.zero, g3.Vec3.unit_y);
    const list = [_]gpu.Instance3d{.{ .mesh = rig.cube, .outline = .{ .color = .{ 1, 0, 0, 1 }, .width = 4 } }};
    const layers = [_]gpu.Layer{.{ .scene3d = .{ .camera = cam, .clear = .{ .color_depth = .{ .r = 60, .g = 60, .b = 60, .a = 255 } }, .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } }, .instances = &list } }};
    const red = struct {
        fn count(pixels: []const u8) usize {
            var n: usize = 0;
            var i: usize = 0;
            while (i < pixels.len) : (i += 4) {
                if (pixels[i] > 200 and pixels[i + 1] < 60 and pixels[i + 2] < 60) n += 1;
            }
            return n;
        }
    }.count;
    rig.drawer.scene.fail_fx_build = true;
    try rig.render(.{ .layers = &layers });
    try std.testing.expectEqual(@as(usize, 0), red(&rig.pixels));
    try std.testing.expect(rig.drawer.scene.fx_failed != 0);
    rig.drawer.scene.fail_fx_build = false;
    try rig.render(.{ .layers = &layers });
    try std.testing.expectEqual(@as(usize, 0), red(&rig.pixels));
    try rig.drawer.reloadBuiltins();
    try std.testing.expectEqual(@as(u32, 0), rig.drawer.scene.fx_failed);
    try rig.render(.{ .layers = &layers });
    try std.testing.expect(red(&rig.pixels) > 50);
}

test "a live reload gives the blob pipelines that failed a second chance, and a failing reload keeps the working ones" {
    if (comptime !builtin_shaders.live) return error.SkipZigTest;
    const a = std.testing.allocator;
    const rig = try base.Rig.init(a);
    defer rig.deinit(a);
    gpu.Health.quiet = true;
    defer gpu.Health.quiet = false;
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(g3.Vec3.init(0, 6, 6), g3.Vec3.zero, g3.Vec3.unit_y);
    const list = [_]gpu.Instance3d{.{ .mesh = rig.cube, .world = g3.Mat4.fromTrs(.{ .translation = g3.Vec3.init(0, -0.5, 0), .scale = g3.Vec3.init(30, 1, 30) }), .tint = .{ 0.8, 0.8, 0.8, 1 } }};
    const blobs = [_]gpu.BlobShadow3d{.{ .position = .{ 0, 0, 0 }, .radius = .{ 1.5, 1.5 }, .opacity = 1, .softness = 0.1 }};
    const layers = [_]gpu.Layer{.{ .scene3d = .{ .camera = cam, .clear = .{ .color_depth = .{ .r = 60, .g = 60, .b = 60, .a = 255 } }, .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } }, .instances = &list, .blob_shadows = &blobs } }};
    rig.drawer.scene.fail_blob_build = true;
    try rig.render(.{ .layers = &layers });
    try std.testing.expect(rig.drawer.scene.blob_failed);
    try std.testing.expect(rig.px(64, 64)[0] > 150);
    rig.drawer.scene.fail_blob_build = false;
    try rig.render(.{ .layers = &layers });
    try std.testing.expect(rig.px(64, 64)[0] > 150);
    try rig.drawer.reloadBuiltins();
    try std.testing.expect(!rig.drawer.scene.blob_failed);
    try rig.render(.{ .layers = &layers });
    try std.testing.expect(rig.px(64, 64)[0] < 8);
    // A reload whose blob build fails changes nothing: the old pipelines still draw, and the failure is not remembered.
    rig.drawer.scene.fail_blob_build = true;
    try std.testing.expectError(error.BlobBuildFailed, rig.drawer.reloadBuiltins());
    rig.drawer.scene.fail_blob_build = false;
    try std.testing.expect(!rig.drawer.scene.blob_failed);
    try rig.render(.{ .layers = &layers });
    try std.testing.expect(rig.px(64, 64)[0] < 8);
}
