//! The post-processing hook (docs/host.md "Post-processing hooks"): the empty list changes nothing, effects run by stage then order then
//! position, the passes land where the docs say, an unprepared effect is skipped and counted, a warm frame allocates nothing, and the example
//! effects sanitize what they are given.
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const ui = host.ui;
const sdl = host.sdl;
const hp = gpu.hookpost;
const gk_rng = @import("gk_rng");
const modkit = @import("modkit.zig");
const examples = gpu.post_examples;

const Color = ui.draw.Color;
const clear: Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };

fn solid(x: f32, y: f32, w: f32, h: f32, c: Color) gpu.World {
    return .{ .solid = .{ .dst = .{ .x = x, .y = y, .w = w, .h = h }, .tint = c } };
}

fn bracket(scene: []const gpu.World, params: gpu.PostParams, storage: *[3]gpu.Layer) []const gpu.Layer {
    storage[0] = .post_world;
    storage[1] = .{ .world = scene };
    storage[2] = .{ .post = params };
    return storage;
}

const block = [_]gpu.World{solid(0, 0, 32, 32, .{ .r = 200, .g = 90, .b = 40, .a = 255 })};

test "an empty effect list is the same frame as none, with the same digest and passes" {
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 16 });
    defer headless.deinit();
    try headless.enablePost(.{ .quality = .medium });
    var storage: [3]gpu.Layer = undefined;
    const absent = try headless.prepare(64, 64, .{ .clear = clear, .layers = bracket(&block, .{ .vignette = .{ .intensity = 0.3 } }, &storage) });
    const digest_absent = headless.digest();
    const empty = try headless.prepare(64, 64, .{ .clear = clear, .layers = bracket(&block, .{ .vignette = .{ .intensity = 0.3 }, .effects = &[_]gpu.PostEffect{} }, &storage) });
    try std.testing.expectEqual(absent.passes, empty.passes);
    try std.testing.expectEqual(digest_absent, headless.digest());
    // An effect that declines costs nothing either.
    var probe: modkit.Probe = .{};
    const declines: modkit.Probe.Settings = .{ .shows = false };
    const list = [_]gpu.PostEffect{probe.effect(&declines, .hdr_scene, 0)};
    const declined = try headless.prepare(64, 64, .{ .clear = clear, .layers = bracket(&block, .{ .vignette = .{ .intensity = 0.3 }, .effects = &list }, &storage) });
    try std.testing.expectEqual(absent.passes, declined.passes);
    try std.testing.expectEqual(digest_absent, headless.digest());
    try std.testing.expectEqual(@as(usize, 1), probe.ids().len);
}

test "effects are offered by stage, then order, then list position" {
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 16 });
    defer headless.deinit();
    try headless.enablePost(.{ .quality = .medium });
    var probe: modkit.Probe = .{};
    const S = modkit.Probe.Settings;
    const s = [_]S{ .{ .id = 0 }, .{ .id = 1 }, .{ .id = 2 }, .{ .id = 3 }, .{ .id = 4 }, .{ .id = 5 } };
    const list = [_]gpu.PostEffect{
        probe.effect(&s[0], .final, 0),
        probe.effect(&s[1], .ldr, 5),
        probe.effect(&s[2], .hdr_pre_composite, 0),
        probe.effect(&s[3], .hdr_scene, 2),
        probe.effect(&s[4], .ldr, -3),
        probe.effect(&s[5], .hdr_scene, 2),
    };
    var storage: [3]gpu.Layer = undefined;
    _ = try headless.prepare(64, 64, .{ .clear = clear, .layers = bracket(&block, .{ .effects = &list }, &storage) });
    try std.testing.expectEqualSlices(u32, &.{ 3, 5, 2, 4, 1, 0 }, probe.ids());
}

test "passes land by stage: one per effect, and the composite goes through the look target for the stages after it" {
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 16 });
    defer headless.deinit();
    try headless.enablePost(.{ .quality = .medium });
    var probe: modkit.Probe = .{};
    const s: modkit.Probe.Settings = .{};
    var storage: [3]gpu.Layer = undefined;
    const base = (try headless.prepare(64, 64, .{ .clear = clear, .layers = bracket(&block, .{}, &storage) })).passes;
    const rows = [_]struct { stages: []const hp.Stage, extra: usize }{
        .{ .stages = &.{.hdr_scene}, .extra = 1 },
        .{ .stages = &.{.hdr_pre_composite}, .extra = 1 },
        .{ .stages = &.{.ldr}, .extra = 2 },
        .{ .stages = &.{.final}, .extra = 2 },
        .{ .stages = &.{ .ldr, .final }, .extra = 3 },
        .{ .stages = &.{ .hdr_scene, .hdr_scene, .ldr }, .extra = 4 },
    };
    for (rows) |row| {
        var list: [4]gpu.PostEffect = undefined;
        for (row.stages, 0..) |stage, i| list[i] = probe.effect(&s, stage, 0);
        const stats = try headless.prepare(64, 64, .{ .clear = clear, .layers = bracket(&block, .{ .effects = list[0..row.stages.len] }, &storage) });
        try std.testing.expectEqual(base + row.extra, stats.passes);
    }
}

test "a headless frame with effects has a digest that follows the effects" {
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 16 });
    defer headless.deinit();
    try headless.enablePost(.{ .quality = .medium });
    var probe: modkit.Probe = .{};
    var s: modkit.Probe.Settings = .{ .id = 1 };
    var storage: [3]gpu.Layer = undefined;
    const list = [_]gpu.PostEffect{probe.effect(&s, .ldr, 0)};
    _ = try headless.prepare(64, 64, .{ .clear = clear, .layers = bracket(&block, .{ .effects = &list }, &storage) });
    const first = headless.digest();
    _ = try headless.prepare(64, 64, .{ .clear = clear, .layers = bracket(&block, .{ .effects = &list }, &storage) });
    try std.testing.expectEqual(first, headless.digest());
    s.id = 2;
    _ = try headless.prepare(64, 64, .{ .clear = clear, .layers = bracket(&block, .{ .effects = &list }, &storage) });
    try std.testing.expect(headless.digest() != first);
}

test "an unprepared effect is skipped and counted; once prepared it draws; warm frames allocate nothing" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const size = 64;
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 16 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium });
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var shock: examples.Shockwave = .{};
    defer shock.deinit(device);
    var scan: examples.Scanline = .{};
    defer scan.deinit(device);
    const shock_settings: examples.Shockwave.Settings = .{ .radius = 0.25, .width = 0.1, .strength = 0.1 };
    const scan_settings: examples.Scanline.Settings = .{};
    const list = [_]gpu.PostEffect{ shock.effect(&shock_settings, 0), scan.effect(&scan_settings, 0) };
    var storage: [3]gpu.Layer = undefined;
    const layers = bracket(&block, .{ .effects = &list }, &storage);

    const cold = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = layers });
    try std.testing.expectEqual(@as(usize, 0), cold.post_effects);
    try std.testing.expectEqual(@as(usize, 2), cold.post_effects_skipped);

    for (list) |e| try drawer.preparePostEffect(e, .{ .drawable = .{ size, size } });
    try drawer.warm(.{ .target = target, .frame = .{ .clear = clear, .layers = layers } });
    const warm = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = layers });
    try std.testing.expectEqual(@as(usize, 2), warm.post_effects);
    try std.testing.expectEqual(@as(usize, 0), warm.post_effects_skipped);

    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    const created = drawer.post.created;
    for (0..64) |_| _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = layers });
    try drawer.wait();
    try std.testing.expectEqual(allocations, counter.allocations);
    try std.testing.expectEqual(resizes, counter.resize_index);
    try std.testing.expectEqual(created, drawer.post.created);
}

test "preparing is refused while composing" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium });
    var scan: examples.Scanline = .{};
    defer scan.deinit(device);
    const settings: examples.Scanline.Settings = .{};
    gpu.Guard.compose_open = true;
    defer gpu.Guard.compose_open = false;
    try std.testing.expectError(error.PostPreparedWhileComposing, drawer.preparePostEffect(scan.effect(&settings, 0), .{}));
}

test "the example effects sanitize non-finite settings before they reach a shader" {
    var list: std.ArrayListAligned(u8, .@"16") = .empty;
    defer list.deinit(std.testing.allocator);
    const writer: hp.PayloadWriter = .{ .list = &list, .a = std.testing.allocator };
    const accept: hp.AcceptParams = .{ .stage = .hdr_scene, .size = .{ 64, 32 }, .format = hp.rgba, .format_slot = hp.slot_rgba8, .hdr = false, .pixel_art = false, .drawable = .{ 64, 32 }, .index = 0 };
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    var shock: examples.Shockwave = .{};
    // A non-finite strength draws nothing; other non-finite fields fall back and the record is finite.
    try std.testing.expect(!try shock.accept(&.{ .strength = nan }, &accept, writer));
    try std.testing.expect(!try shock.accept(&.{ .strength = inf }, &accept, writer));
    try std.testing.expectEqual(@as(usize, 0), list.items.len);
    try std.testing.expect(try shock.accept(&.{ .center = .{ nan, inf }, .radius = -inf, .width = nan, .strength = 0.1 }, &accept, writer));
    for (hp.payloadAs([8]f32, list.items).*) |v| try std.testing.expect(std.math.isFinite(v));
    const record = hp.payloadAs([8]f32, list.items).*;
    try std.testing.expect(record[3] > 0 and record[5] > 0); // the width and the aspect divide in the shader
    list.clearRetainingCapacity();
    var scan: examples.Scanline = .{};
    try std.testing.expect(try scan.accept(&.{ .tint = .{ nan, inf, -inf }, .amount = 0.5, .dim = nan, .period = nan }, &accept, writer));
    for (hp.payloadAs([8]f32, list.items).*) |v| try std.testing.expect(std.math.isFinite(v));
    try std.testing.expect(hp.payloadAs([8]f32, list.items)[5] >= 1);
}

// ---- the picture: copy-only effects change nothing --------------------------------------------------------------------------------

const picture = 128;

fn cells(a: std.mem.Allocator) ![]gpu.World {
    const n = 8;
    const out = try a.alloc(gpu.World, n * n);
    var rng = gk_rng.Rng.init(11);
    for (0..n) |cy| for (0..n) |cx| {
        const c: Color = .{ .r = @truncate(rng.next() >> 8), .g = @truncate(rng.next() >> 8), .b = @truncate(rng.next() >> 8), .a = 255 };
        out[cy * n + cx] = solid(@floatFromInt(cx * picture / n), @floatFromInt(cy * picture / n), picture / n, picture / n, c);
    };
    return out;
}

/// Everything the composite does that depends on the pixel it runs for, so a composite at the wrong size or filter shows.
const look_params: gpu.PostParams = .{
    .bloom = .{ .threshold = 0.2, .intensity = 0.6 },
    .vignette = .{ .intensity = 0.3 },
    .grain = .{ .strength = 0.03, .seed = 5 },
    .posterize = .{ .levels = 24, .dither = 0.6 },
    .subpixel = .{ 0.25, 0.5 },
};

const Mode = struct { name: []const u8, config: gpu.PostConfig };
const modes = [_]Mode{
    .{ .name = "plain hdr", .config = .{ .quality = .medium, .hdr = true } },
    .{ .name = "plain rgba8", .config = .{ .quality = .medium } },
    .{ .name = "pixel-art", .config = .{ .quality = .medium, .hdr = true, .pixel_height = 32 } },
    .{ .name = "scale 0.5", .config = .{ .quality = .medium, .hdr = true, .scale = 0.5 } },
};
const stages = [_]hp.Stage{ .hdr_scene, .hdr_pre_composite, .ldr, .final };

test "copy-only effects leave the picture byte for byte as it was, in every stage and mode" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    const baseline = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(baseline);
    const pixels = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(pixels);
    for (modes) |mode| {
        var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 128 });
        defer drawer.deinit();
        try drawer.enablePost(mode.config);
        var target = try gpu.Offscreen.init(device, picture, picture);
        defer target.deinit();
        var storage: [3]gpu.Layer = undefined;
        _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, look_params, &storage) });
        try target.readRgba(baseline);
        // An empty list creates nothing and costs nothing: the targets and their bytes are what the frame without a list had.
        const created = drawer.post.created;
        const bytes = drawer.post.bytes();
        var empty = look_params;
        empty.effects = &[_]gpu.PostEffect{};
        _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, empty, &storage) });
        try std.testing.expectEqual(created, drawer.post.created);
        try std.testing.expectEqual(bytes, drawer.post.bytes());
        try target.readRgba(pixels);
        try std.testing.expectEqualSlices(u8, baseline, pixels);

        var copy: modkit.Copy = .{};
        defer copy.deinit(device);
        for (stages) |stage| {
            for ([_]usize{ 1, 2 }) |n| {
                var list: [2]gpu.PostEffect = undefined;
                for (list[0..n], 0..) |*e, i| e.* = copy.effect(stage, @intCast(i));
                for (list[0..n]) |e| try drawer.preparePostEffect(e, .{ .drawable = .{ picture, picture } });
                var params = look_params;
                params.effects = list[0..n];
                const stats = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, params, &storage) });
                try target.readRgba(pixels);
                std.testing.expectEqualSlices(u8, baseline, pixels) catch |err| {
                    std.debug.print("{s}, stage {s}, {d} effect(s): the picture changed\n", .{ mode.name, @tagName(stage), n });
                    return err;
                };
                try std.testing.expectEqual(n, stats.post_effects);
                try std.testing.expectEqual(@as(usize, 0), stats.post_effects_skipped);
            }
        }
    }
}

/// `src` with its colour channels rotated rgb to gbr (what `modkit.Rotate` does), `times` times, into `dst`.
fn rotated(dst: []u8, src: []const u8, times: usize) void {
    @memcpy(dst, src);
    for (0..times) |_| {
        var i: usize = 0;
        while (i < dst.len) : (i += 4) {
            const r, const g, const b = .{ dst[i], dst[i + 1], dst[i + 2] };
            dst[i..][0..3].* = .{ g, b, r };
        }
    }
}

const Chain = struct { name: []const u8, stages: []const hp.Stage, exact: bool };

test "channel rotations change the picture, three of them give it back, and the chain keeps every result" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    const size = picture * picture * 4;
    const buffers = try std.testing.allocator.alloc(u8, 3 * size);
    defer std.testing.allocator.free(buffers);
    const baseline = buffers[0..size];
    const pixels = buffers[size..][0..size];
    const expected = buffers[2 * size ..][0..size];
    // `exact`: every rotation runs after the composite, so n of them are the baseline rotated n times. Before it the composite is not symmetric in
    // the channels (bloom keys on luminance), so those chains only have to differ, and three of them are the baseline in every case.
    const chains = [_]Chain{
        .{ .name = "hdr_scene", .stages = &.{.hdr_scene}, .exact = false },
        .{ .name = "hdr_pre_composite", .stages = &.{.hdr_pre_composite}, .exact = false },
        .{ .name = "ldr", .stages = &.{.ldr}, .exact = true },
        .{ .name = "final", .stages = &.{.final}, .exact = true },
        .{ .name = "ldr + final", .stages = &.{ .ldr, .final }, .exact = true },
    };
    for (modes) |mode| {
        var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 128 });
        defer drawer.deinit();
        try drawer.enablePost(mode.config);
        var target = try gpu.Offscreen.init(device, picture, picture);
        defer target.deinit();
        var storage: [3]gpu.Layer = undefined;
        _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, look_params, &storage) });
        try target.readRgba(baseline);

        var rotate: modkit.Rotate = .{};
        defer rotate.deinit(device);
        for (chains) |chain| {
            for ([_]usize{ 1, 2, 3 }) |n| {
                var list: [3]gpu.PostEffect = undefined;
                // n effects, spread over the chain's stages in order (the last stage takes the rest).
                for (list[0..n], 0..) |*e, i| e.* = rotate.effect(chain.stages[@min(i, chain.stages.len - 1)], @intCast(i));
                for (list[0..n]) |e| try drawer.preparePostEffect(e, .{ .drawable = .{ picture, picture } });
                var params = look_params;
                params.effects = list[0..n];
                const stats = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, params, &storage) });
                try target.readRgba(pixels);
                try std.testing.expectEqual(n, stats.post_effects);
                const same = std.mem.eql(u8, baseline, pixels);
                rotated(expected, baseline, n);
                const ok = if (n == 3) same else !same and (!chain.exact or std.mem.eql(u8, expected, pixels));
                if (!ok) {
                    std.debug.print("{s}, {s}, {d} rotation(s): wrong picture (equals the baseline: {})\n", .{ mode.name, chain.name, n, same });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
}

test "depth of field with a copy at hdr_scene is the frame without it, with and without HDR" {
    const base = @import("scene3d.zig");
    const g3 = host.scene3d;
    const Vec3 = g3.Vec3;
    const Mat4 = g3.Mat4;
    for ([_]bool{ true, false }) |hdr| {
        const rig = try base.Rig.init(std.testing.allocator);
        defer rig.deinit(std.testing.allocator);
        try rig.drawer.enablePost(.{ .quality = .medium, .hdr = hdr });
        const list = [_]gpu.Instance3d{
            .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(-0.9, 0, 0), .scale = Vec3.init(0.3, 6, 0.1) }) },
            .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(2.4, 0, -10), .scale = Vec3.init(0.15, 12, 0.1) }) },
        };
        var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
        cam.lookAt(Vec3.init(0, 0, 6), Vec3.zero, Vec3.unit_y);
        const lens: gpu.DofLens3d = .{ .focus_distance = 6, .focal_length = 0.1, .f_number = 0.7, .sensor_height = 0.024 };
        const scene: gpu.Scene3d = .{
            .camera = cam,
            .clear = .{ .color_depth = clear },
            .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 0.8, 0.8, 0.8 } } },
            .instances = &list,
            .dof = .{ .focus = .{ .lens = lens }, .max_radius = 8 },
        };
        var params = look_params;
        params.tonemap = .none;
        var layers: [3]gpu.Layer = .{ .post_world, .{ .scene3d = scene }, .{ .post = params } };
        try rig.render(.{ .layers = &layers });
        try std.testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().dof_scenes);
        const baseline = rig.pixels;
        var copy: modkit.Copy = .{};
        defer copy.deinit(rig.device);
        const fx = [_]gpu.PostEffect{ copy.effect(.hdr_scene, 0), copy.effect(.hdr_scene, 1) };
        for (fx) |e| try rig.drawer.preparePostEffect(e, .{ .drawable = .{ base.size, base.size } });
        params.effects = &fx;
        layers[2] = .{ .post = params };
        try rig.render(.{ .layers = &layers });
        try std.testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().dof_scenes);
        try std.testing.expectEqualSlices(u8, &baseline, &rig.pixels);
    }
}

// ---- prepare: ensure, format slots, idempotence, targets by mode ------------------------------------------------------------------

test "prepare runs ensure, is idempotent, and follows the HDR format slot as HDR is toggled" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium });
    var probe: modkit.Probe = .{};
    const s: modkit.Probe.Settings = .{};
    const probe_fx = probe.effect(&s, .hdr_scene, 0);
    try drawer.preparePostEffect(probe_fx, .{});
    try std.testing.expectEqual(@as(u32, 1), probe.ensured);
    try std.testing.expect(probe.formats[hp.slot_hdr] == sdl.SDL_GPU_TEXTUREFORMAT_INVALID);
    try std.testing.expect(probe.formats[hp.slot_rgba8] != sdl.SDL_GPU_TEXTUREFORMAT_INVALID);

    var shock: examples.Shockwave = .{};
    defer shock.deinit(device);
    const shock_settings: examples.Shockwave.Settings = .{};
    const shock_fx = shock.effect(&shock_settings, 0);
    try drawer.preparePostEffect(shock_fx, .{});
    try std.testing.expect(shock.pipes.pipeline(hp.slot_rgba8) != null);
    try std.testing.expect(shock.pipes.pipeline(hp.slot_hdr) == null);

    // HDR on: the HDR slot now has a format, and preparing again builds that slot only.
    try drawer.setPostConfig(.{ .quality = .medium, .hdr = true });
    const rgba8_pipe = shock.pipes.pipeline(hp.slot_rgba8);
    try drawer.preparePostEffect(probe_fx, .{});
    try drawer.preparePostEffect(shock_fx, .{});
    try std.testing.expectEqual(@as(u32, 2), probe.ensured);
    try std.testing.expect(probe.formats[hp.slot_hdr] == hp.hdr_format);
    try std.testing.expect(shock.pipes.pipeline(hp.slot_hdr) != null);
    try std.testing.expect(shock.pipes.pipeline(hp.slot_rgba8) == rgba8_pipe);

    // Preparing again, warm, builds nothing and makes no target.
    var target = try gpu.Offscreen.init(device, 64, 64);
    defer target.deinit();
    try drawer.preparePostEffect(shock_fx, .{ .drawable = .{ 64, 64 } });
    const created = drawer.post.created;
    const bytes = drawer.post.bytes();
    const hdr_pipe = shock.pipes.pipeline(hp.slot_hdr);
    try drawer.preparePostEffect(shock_fx, .{ .drawable = .{ 64, 64 } });
    try std.testing.expectEqual(created, drawer.post.created);
    try std.testing.expectEqual(bytes, drawer.post.bytes());
    try std.testing.expect(shock.pipes.pipeline(hp.slot_hdr) == hdr_pipe);
}

test "a pipeline slot whose format changed is rebuilt, and an unchanged one is kept" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var scan: examples.Scanline = .{};
    defer scan.deinit(device);
    const invalid = sdl.SDL_GPU_TEXTUREFORMAT_INVALID;
    const rgba8 = hp.rgba;
    const bgra8 = sdl.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM;
    var p: hp.EnsureParams = .{ .device = device, .formats = .{ rgba8, rgba8, invalid } };
    try scan.pipes.ensure(&p, host.shaders.post_scanline, 1, 1, &.{ hp.slot_rgba8, hp.slot_swapchain });
    const first = scan.pipes.pipeline(hp.slot_swapchain).?;
    try scan.pipes.ensure(&p, host.shaders.post_scanline, 1, 1, &.{ hp.slot_rgba8, hp.slot_swapchain });
    try std.testing.expect(scan.pipes.pipeline(hp.slot_swapchain).? == first);
    p.formats[hp.slot_swapchain] = bgra8;
    try scan.pipes.ensure(&p, host.shaders.post_scanline, 1, 1, &.{ hp.slot_rgba8, hp.slot_swapchain });
    try std.testing.expect(scan.pipes.built[hp.slot_swapchain] == bgra8);
    try std.testing.expect(scan.pipes.pipeline(hp.slot_swapchain).? != first);
    try std.testing.expect(scan.pipes.pipeline(hp.slot_hdr) == null);
}

test "targets follow the mode: final needs a pair only in pixel-art mode, and a mode change releases what is no longer used" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, picture, picture);
    defer target.deinit();
    var copy: modkit.Copy = .{};
    defer copy.deinit(device);
    const fx = copy.effect(.final, 0);
    // Plain: the look pair at the drawable's size and no drawable-sized pair.
    try drawer.enablePost(.{ .quality = .medium });
    try drawer.preparePostEffect(fx, .{ .drawable = .{ picture, picture } });
    try std.testing.expect(drawer.post.look != null and drawer.post.fx.ldr != null);
    try std.testing.expect(drawer.post.fx.final[0] == null);
    try std.testing.expectEqual(@as(u32, picture), drawer.post.look_w);
    // Pixel-art mode: the look pair at the low-res size and the drawable-sized pair.
    try drawer.setPostConfig(.{ .quality = .medium, .pixel_height = 32 });
    try drawer.preparePostEffect(fx, .{ .drawable = .{ picture, picture } });
    try std.testing.expect(drawer.post.fx.final[0] != null and drawer.post.fx.ldr == null);
    try std.testing.expect(drawer.post.look_h < picture);
    // Back to plain: the pair that is no longer used is released.
    try drawer.setPostConfig(.{ .quality = .medium });
    try drawer.preparePostEffect(fx, .{ .drawable = .{ picture, picture } });
    try std.testing.expect(drawer.post.fx.final[0] == null and drawer.post.fx.ldr != null);
    // A stage that needs no extra target makes none.
    var other = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 16 });
    defer other.deinit();
    try other.enablePost(.{ .quality = .medium });
    try other.preparePostEffect(copy.effect(.hdr_scene, 0), .{ .drawable = .{ picture, picture } });
    try std.testing.expect(other.post.fx.hdr != null and other.post.look == null and other.post.fx.ldr == null and other.post.fx.final[0] == null);
}

test "the effect shaders' Metal source binds uniforms at buffer(0) and no storage buffer" {
    inline for (.{
        .{ host.shaders.post_shockwave, 1 },
        .{ host.shaders.post_scanline, 1 },
        .{ host.shaders.post_copy, 0 },
        .{ host.shaders.post_edgewipe, 1 },
    }) |row| {
        const msl: []const u8 = row[0][1];
        var count: usize = 0;
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, msl, at, "[[buffer(")) |i| : (at = i + 1) {
            // The first (the only) one is the uniform block: constant address space, index 0 (a storage buffer would be `device`).
            try std.testing.expect(std.mem.startsWith(u8, msl[i..], "[[buffer(0)]]"));
            const line_start = std.mem.lastIndexOfScalar(u8, msl[0..i], '(') orelse 0;
            try std.testing.expect(std.mem.indexOf(u8, msl[line_start..i], "device ") == null);
            count += 1;
        }
        try std.testing.expectEqual(@as(usize, row[1]), count);
    }
}

// ---- the built-in bloom and depth of field are effects on this hook ------------------------------------------------------------------

const BloomEffect = gpu.bloom_effect.Bloom;

/// The sugar's bloom as a game-owned effect: the same module, the settings `PostParams.bloom` has, the levels the tier resolved.
fn ownedBloomSettings(params: gpu.PostParams, levels: u8) BloomEffect.Settings {
    return .{ .threshold = params.bloom.threshold, .knee = params.bloom.knee, .intensity = params.bloom.intensity, .scatter = params.bloom.scatter, .levels = levels };
}

test "the bloom as a game-owned effect is the PostParams.bloom sugar, byte for byte and pass for pass, in every mode" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    const baseline = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(baseline);
    const pixels = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(pixels);
    for (modes) |mode| {
        var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 128 });
        defer drawer.deinit();
        try drawer.enablePost(mode.config);
        var target = try gpu.Offscreen.init(device, picture, picture);
        defer target.deinit();
        var storage: [3]gpu.Layer = undefined;
        const sugar = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, look_params, &storage) });
        try target.readRgba(baseline);
        const levels = drawer.builtin.bloom.mip_count;
        try std.testing.expect(levels > 0);
        // Without the sugar's intensity the renderer adds no bloom of its own: the picture is a different one.
        var off = look_params;
        off.bloom.intensity = 0;
        _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, off, &storage) });
        try target.readRgba(pixels);
        try std.testing.expect(!std.mem.eql(u8, baseline, pixels));

        var owner: BloomEffect = .{};
        defer owner.deinit(device);
        const settings = ownedBloomSettings(look_params, levels);
        const list = [_]gpu.PostEffect{owner.effect(&settings)};
        try drawer.preparePostEffect(list[0], .{ .drawable = .{ picture, picture } });
        var params = off;
        params.effects = &list;
        const stats = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, params, &storage) });
        try target.readRgba(pixels);
        std.testing.expectEqualSlices(u8, baseline, pixels) catch |err| {
            std.debug.print("{s}: the game-owned bloom differs from the sugar\n", .{mode.name});
            return err;
        };
        try std.testing.expectEqual(sugar.passes, stats.passes);
        try std.testing.expectEqual(sugar.post_passes, stats.post_passes);
        try std.testing.expectEqual(@as(usize, 1), stats.post_effects);
        try std.testing.expectEqual(@as(usize, 0), stats.post_effects_skipped);
    }
}

test "a game's own effect can claim the bloom slot: the built-in bloom is dropped, the composite adds the game's, and an unprepared one is skipped" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    const none = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(none);
    const builtin = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(builtin);
    const own = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(own);
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 128 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium, .hdr = true });
    var target = try gpu.Offscreen.init(device, picture, picture);
    defer target.deinit();
    var storage: [3]gpu.Layer = undefined;
    var off = look_params;
    off.bloom.intensity = 0;
    _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, off, &storage) });
    try target.readRgba(none);
    _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, look_params, &storage) });
    try target.readRgba(builtin);

    var quick: examples.QuickBloom = .{};
    defer quick.deinit(device);
    const settings: examples.QuickBloom.Settings = .{ .threshold = 0.2, .intensity = 0.6 };
    const list = [_]gpu.PostEffect{quick.effect(&settings, 0)};
    var params = off;
    params.effects = &list;
    // Not prepared: nothing draws, the frame is the one without a bloom, and the skip is counted.
    const cold = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, params, &storage) });
    try std.testing.expectEqual(@as(usize, 1), cold.post_effects_skipped);
    try target.readRgba(own);
    try std.testing.expectEqualSlices(u8, none, own);

    try drawer.preparePostEffect(list[0], .{ .drawable = .{ picture, picture } });
    const warm = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, params, &storage) });
    try std.testing.expectEqual(@as(usize, 1), warm.post_effects);
    try std.testing.expectEqual(@as(usize, 0), warm.post_effects_skipped);
    // One pass of its own where the built-in bloom had its levels, and the composite added it: a glow, and not the built-in one.
    try target.readRgba(own);
    try std.testing.expect(!std.mem.eql(u8, none, own));
    try std.testing.expect(!std.mem.eql(u8, builtin, own));
    var glow: u64 = 0;
    var plain: u64 = 0;
    for (own, none) |a, b| {
        glow += a;
        plain += b;
    }
    try std.testing.expect(glow > plain);
    // The game's effect is retuned by its settings alone: a stronger intensity adds more.
    const strong: examples.QuickBloom.Settings = .{ .threshold = 0.2, .intensity = 1.5 };
    const list_strong = [_]gpu.PostEffect{quick.effect(&strong, 0)};
    params.effects = &list_strong;
    _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, params, &storage) });
    try target.readRgba(builtin);
    var more: u64 = 0;
    for (builtin) |a| more += a;
    try std.testing.expect(more > glow);
}

test "an unprepared game-owned default bloom is skipped and counted, and draws nothing" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    const none = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(none);
    const pixels = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(pixels);
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 128 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium });
    var target = try gpu.Offscreen.init(device, picture, picture);
    defer target.deinit();
    var storage: [3]gpu.Layer = undefined;
    var off = look_params;
    off.bloom.intensity = 0;
    _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, off, &storage) });
    try target.readRgba(none);
    var owner: BloomEffect = .{};
    defer owner.deinit(device);
    const settings = ownedBloomSettings(look_params, 3);
    const list = [_]gpu.PostEffect{owner.effect(&settings)};
    var params = off;
    params.effects = &list;
    const stats = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, params, &storage) });
    try std.testing.expectEqual(@as(usize, 0), stats.post_effects);
    try std.testing.expectEqual(@as(usize, 1), stats.post_effects_skipped);
    try target.readRgba(pixels);
    try std.testing.expectEqualSlices(u8, none, pixels);
}

test "the built-in bloom follows the drawable size, Config.scale and HDR at the frame boundary, and warm frames allocate nothing" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const counters = gpu.gpu_counters;
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 128 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium, .hdr = true });
    var small = try gpu.Offscreen.init(device, 96, 96);
    defer small.deinit();
    var wide = try gpu.Offscreen.init(device, picture, 80);
    defer wide.deinit();
    var storage: [3]gpu.Layer = undefined;
    const layers = bracket(scene, look_params, &storage);
    const bloom = &drawer.builtin.bloom;
    // Every change is followed by a frame, and the bloom's levels are the world target's size and format (and no violation is counted).
    const Step = struct { config: gpu.PostConfig, target: *gpu.Offscreen };
    const steps = [_]Step{
        .{ .config = .{ .quality = .medium, .hdr = true }, .target = &small },
        .{ .config = .{ .quality = .medium, .hdr = true }, .target = &wide },
        .{ .config = .{ .quality = .medium, .hdr = true, .scale = 0.5 }, .target = &wide },
        .{ .config = .{ .quality = .medium, .hdr = false, .scale = 0.5 }, .target = &wide },
        .{ .config = .{ .quality = .medium, .hdr = true }, .target = &small },
        .{ .config = .{ .quality = .high, .bloom_mips = 5 }, .target = &small },
    };
    for (steps, 0..) |step, n| {
        try drawer.setPostConfig(step.config);
        const before = counters.*;
        _ = try modkit.composed(&drawer, step.target.*, .{ .clear = clear, .layers = layers });
        try std.testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
        std.testing.expectEqual(@as(u32, drawer.post.width), bloom.size[0]) catch |err| {
            std.debug.print("step {d}: bloom size {d} x {d}, world {d} x {d}\n", .{ n, bloom.size[0], bloom.size[1], drawer.post.width, drawer.post.height });
            return err;
        };
        try std.testing.expectEqual(@as(u32, drawer.post.height), bloom.size[1]);
        try std.testing.expectEqual(drawer.post.worldTargetFormat(), bloom.format);
        try std.testing.expectEqual(drawer.post.effective().resolve().mips, bloom.mip_count);
        try std.testing.expectEqual(drawer.post.bytes() > 0, true);
        // The second frame of a step creates nothing.
        const warm = counters.*;
        _ = try modkit.composed(&drawer, step.target.*, .{ .clear = clear, .layers = layers });
        try std.testing.expectEqual(warm.textures_created, counters.textures_created);
    }
    // The off tier gives the levels back.
    try drawer.setPostConfig(.{ .quality = .off });
    _ = try modkit.composed(&drawer, small, .{ .clear = clear, .layers = layers });
    try std.testing.expectEqual(@as(u8, 0), bloom.mip_count);
    // 64 warm frames of the built-in bloom with a game effect beside it: no allocation, no target made.
    try drawer.setPostConfig(.{ .quality = .medium, .hdr = true });
    var shock: examples.Shockwave = .{};
    defer shock.deinit(device);
    const shock_settings: examples.Shockwave.Settings = .{ .radius = 0.25, .width = 0.1, .strength = 0.05 };
    const list = [_]gpu.PostEffect{shock.effect(&shock_settings, 0)};
    var params = look_params;
    params.effects = &list;
    const with_effect = bracket(scene, params, &storage);
    try drawer.preparePostEffect(list[0], .{ .drawable = .{ 96, 96 } });
    try drawer.warm(.{ .target = small, .frame = .{ .clear = clear, .layers = with_effect } });
    _ = try modkit.composed(&drawer, small, .{ .clear = clear, .layers = with_effect });
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    const made = counters.textures_created;
    for (0..64) |_| _ = try modkit.composed(&drawer, small, .{ .clear = clear, .layers = with_effect });
    try drawer.wait();
    try std.testing.expectEqual(allocations, counter.allocations);
    try std.testing.expectEqual(resizes, counter.resize_index);
    try std.testing.expectEqual(made, counters.textures_created);
}

test "the built-in effects import only the public hook files" {
    const allowed = [_][]const u8{ "std", "../../../root.zig", "../hookpost.zig", "../hook.zig" };
    inline for (.{ "bloom.zig", "dof.zig", "edgewipe.zig" }) |name| {
        const source = @embedFile("../src/gpu/defaults/" ++ name);
        var rest: []const u8 = source;
        while (std.mem.indexOf(u8, rest, "@import(\"")) |at| {
            const from = at + "@import(\"".len;
            const end = std.mem.indexOfScalarPos(u8, rest, from, '"').?;
            const path = rest[from..end];
            var ok = false;
            for (allowed) |a| ok = ok or std.mem.eql(u8, a, path);
            std.testing.expect(ok) catch |err| {
                std.debug.print("{s} imports \"{s}\": only the hook files (hookpost.zig, hook.zig), the host root and std are allowed\n", .{ name, path });
                return err;
            };
            rest = rest[end..];
        }
    }
}

test "the built-in bloom's up passes add into the levels they load: more levels give a brighter glow on a flat field" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const field = [_]gpu.World{solid(0, 0, picture, picture, .{ .r = 90, .g = 90, .b = 90, .a = 255 })};
    const pixels = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(pixels);
    var means: [3]u32 = undefined;
    for (&means, 1..) |*mean, levels| {
        var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 16 });
        defer drawer.deinit();
        try drawer.enablePost(.{ .quality = .medium, .bloom_mips = @intCast(levels) });
        var target = try gpu.Offscreen.init(device, picture, picture);
        defer target.deinit();
        var storage: [3]gpu.Layer = undefined;
        const params: gpu.PostParams = .{ .bloom = .{ .threshold = 0.05, .knee = 0.1, .intensity = 0.6 }, .tonemap = .none };
        const stats = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(&field, params, &storage) });
        // The world pass, the downs, the ups and the composite.
        try std.testing.expectEqual(2 + (2 * levels - 1), stats.passes);
        try target.readRgba(pixels);
        mean.* = pixels[(picture / 2 * picture + picture / 2) * 4 ..][0];
    }
    try std.testing.expect(means[0] > 90);
    try std.testing.expect(means[1] > means[0]);
    try std.testing.expect(means[2] > means[1]);
}

// ---- review round: release, tier sizing, publishers, depth per bracket, failing resize, passthrough ---------------------------------

/// A passthrough effect that draws nothing and records what the hook gave it: the depth, how often it drew, and (optionally) a `resize` that
/// fails or that sees a size of 0.
const Spy = struct {
    depth: ?bool = null,
    draws: u32 = 0,
    fail_resize: bool = false,
    released: u32 = 0,

    pub const Settings = struct {};
    pub const passthrough = true;

    pub fn accept(self: *Spy, s: *const Settings, p: *const hp.AcceptParams, out: hp.PayloadWriter) hp.AcceptError!bool {
        _ = self;
        _ = s;
        _ = p;
        try out.put(@as(u32, 0));
        return true;
    }

    pub fn ensure(self: *Spy, p: *const hp.EnsureParams) hp.Error!void {
        _ = self;
        _ = p;
    }

    pub fn resize(self: *Spy, p: *const hp.ResizeParams) hp.Error!void {
        if (p.size[0] == 0) self.released += 1;
        if (self.fail_resize) return error.EffectFailed;
    }

    pub fn draw(self: *Spy, payload: []align(16) const u8, p: *const hp.PassParams) bool {
        _ = payload;
        self.depth = p.depth != null;
        self.draws += 1;
        return true;
    }

    pub fn effect(self: *Spy, stage: hp.Stage, order: i16) hp.PostEffect {
        const settings: *const Settings = &.{};
        return hp.effect(Spy, self, settings, stage, order);
    }
};

test "the built-in bloom's levels follow the tier: made before a bloom is asked for, freed when the tier or the effects drop it" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const counters = gpu.gpu_counters;
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 128 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium, .hdr = true });
    var target = try gpu.Offscreen.init(device, picture, picture);
    defer target.deinit();
    var storage: [3]gpu.Layer = undefined;
    const bloom = &drawer.builtin.bloom;
    var off = look_params;
    off.bloom.intensity = 0;
    // A frame with no bloom asked for still makes the tier's levels, so a bloom that fades in later creates nothing (and `warm` covers it).
    _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, off, &storage) });
    try std.testing.expectEqual(@as(u8, 3), bloom.mip_count);
    const made = counters.textures_created;
    _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, look_params, &storage) });
    try std.testing.expectEqual(made, counters.textures_created);
    try std.testing.expectEqual(@as(u8, 3), bloom.mip_count);
    // The tier's bloom effect off: the levels are given back, and the resident bytes drop.
    const resident = drawer.residentBytes();
    var effects = (gpu.PostConfig{ .quality = .medium }).resolve().effects;
    effects.bloom = false;
    try drawer.setPostConfig(.{ .quality = .medium, .hdr = true, .effects = effects });
    _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, look_params, &storage) });
    try std.testing.expectEqual(@as(u8, 0), bloom.mip_count);
    try std.testing.expect(drawer.residentBytes() < resident);
    // And a tier with no bloom levels at all.
    try drawer.setPostConfig(.{ .quality = .medium, .hdr = true });
    _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, look_params, &storage) });
    try std.testing.expectEqual(@as(u8, 3), bloom.mip_count);
    try drawer.setPostConfig(.{ .quality = .medium, .hdr = true, .bloom_mips = 0 });
    _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, look_params, &storage) });
    try std.testing.expectEqual(@as(u8, 0), bloom.mip_count);
}

test "a game effect that publishes the bloom wins over the sugar: its slot composites, and the stats stay as without the sugar" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    const without = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(without);
    const with = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(with);
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 128 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium, .hdr = true });
    var target = try gpu.Offscreen.init(device, picture, picture);
    defer target.deinit();
    var quick: examples.QuickBloom = .{};
    defer quick.deinit(device);
    const settings: examples.QuickBloom.Settings = .{ .threshold = 0.2, .intensity = 0.8 };
    const list = [_]gpu.PostEffect{quick.effect(&settings, 0)};
    try drawer.preparePostEffect(list[0], .{ .drawable = .{ picture, picture } });
    var storage: [3]gpu.Layer = undefined;
    var params = look_params;
    params.bloom.intensity = 0;
    params.effects = &list;
    const base = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, params, &storage) });
    try target.readRgba(without);
    // The sugar on as well: the game's effect runs first and fills the slot, the built-in bloom stands down.
    params.bloom.intensity = look_params.bloom.intensity;
    const sugar = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, params, &storage) });
    try target.readRgba(with);
    try std.testing.expectEqualSlices(u8, without, with);
    try std.testing.expectEqual(base.passes, sugar.passes);
    try std.testing.expectEqual(base.post_passes, sugar.post_passes);
    try std.testing.expectEqual(base.draws, sugar.draws);
    try std.testing.expectEqual(@as(usize, 1), sugar.post_effects);
}

test "PassParams.depth is offered to the bracket whose scene kept it, not to an earlier bracket of the frame" {
    const base = @import("scene3d.zig");
    const g3 = host.scene3d;
    const Vec3 = g3.Vec3;
    const Mat4 = g3.Mat4;
    const rig = try base.Rig.init(std.testing.allocator);
    defer rig.deinit(std.testing.allocator);
    try rig.drawer.enablePost(.{ .quality = .medium, .hdr = true });
    const list = [_]gpu.Instance3d{
        .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(-0.9, 0, 0), .scale = Vec3.init(0.3, 6, 0.1) }) },
    };
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 0, 6), Vec3.zero, Vec3.unit_y);
    const lens: gpu.DofLens3d = .{ .focus_distance = 6, .focal_length = 0.1, .f_number = 0.7, .sensor_height = 0.024 };
    const plain: gpu.Scene3d = .{
        .camera = cam,
        .clear = .{ .color_depth = clear },
        .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 0.8, 0.8, 0.8 } } },
        .instances = &list,
    };
    var with_dof = plain;
    with_dof.dof = .{ .focus = .{ .lens = lens }, .max_radius = 8 };
    var first: Spy = .{};
    var second: Spy = .{};
    const first_list = [_]gpu.PostEffect{first.effect(.hdr_scene, 0)};
    const second_list = [_]gpu.PostEffect{second.effect(.hdr_scene, 0)};
    for (first_list ++ second_list) |e| try rig.drawer.preparePostEffect(e, .{ .drawable = .{ base.size, base.size } });
    var one = look_params;
    one.effects = &first_list;
    var two = look_params;
    two.effects = &second_list;
    var layers: [6]gpu.Layer = .{ .post_world, .{ .scene3d = plain }, .{ .post = one }, .post_world, .{ .scene3d = with_dof }, .{ .post = two } };
    try rig.render(.{ .layers = &layers });
    try std.testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().dof_scenes);
    try std.testing.expectEqual(@as(u32, 1), first.draws);
    try std.testing.expectEqual(@as(u32, 1), second.draws);
    try std.testing.expectEqual(@as(?bool, false), first.depth);
    try std.testing.expectEqual(@as(?bool, true), second.depth);
}

test "a game effect whose resize fails is skipped and counted, never a failed frame" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 128 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium });
    var target = try gpu.Offscreen.init(device, picture, picture);
    defer target.deinit();
    var bad: Spy = .{ .fail_resize = true };
    var good: Spy = .{};
    const list = [_]gpu.PostEffect{ bad.effect(.hdr_scene, 0), good.effect(.hdr_scene, 1) };
    var params = look_params;
    params.effects = &list;
    var storage: [3]gpu.Layer = undefined;
    const stats = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, params, &storage) });
    try std.testing.expectEqual(@as(u32, 0), bad.draws);
    try std.testing.expectEqual(@as(u32, 1), good.draws);
    try std.testing.expectEqual(@as(usize, 1), stats.post_effects);
    try std.testing.expectEqual(@as(usize, 1), stats.post_effects_skipped);
}

test "a passthrough effect is for the world stages: refused when prepared after the composite, dropped from a frame, which is the frame without it" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    const plain = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(plain);
    const pixels = try std.testing.allocator.alloc(u8, picture * picture * 4);
    defer std.testing.allocator.free(pixels);
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 128 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium });
    var target = try gpu.Offscreen.init(device, picture, picture);
    defer target.deinit();
    var storage: [3]gpu.Layer = undefined;
    _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, look_params, &storage) });
    try target.readRgba(plain);
    var spy: Spy = .{};
    for ([_]hp.Stage{ .ldr, .final }) |stage| {
        const late = spy.effect(stage, 0);
        try std.testing.expectError(error.PassthroughOffWorld, drawer.preparePostEffect(late, .{ .drawable = .{ picture, picture } }));
        const list = [_]gpu.PostEffect{late};
        var params = look_params;
        params.effects = &list;
        const stats = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, params, &storage) });
        try std.testing.expectEqual(@as(u32, 0), spy.draws);
        try std.testing.expectEqual(@as(usize, 0), stats.post_effects);
        try std.testing.expectEqual(@as(usize, 1), stats.post_effects_skipped);
        try target.readRgba(pixels);
        try std.testing.expectEqualSlices(u8, plain, pixels);
    }
}

test "an effect that declines for a frame keeps its textures; post off releases them once" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const counters = gpu.gpu_counters;
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 128 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium });
    var target = try gpu.Offscreen.init(device, picture, picture);
    defer target.deinit();
    var quick: examples.QuickBloom = .{};
    defer quick.deinit(device);
    var spy: Spy = .{};
    const on: examples.QuickBloom.Settings = .{ .threshold = 0.2, .intensity = 0.8 };
    const gone: examples.QuickBloom.Settings = .{ .threshold = 0.2, .intensity = 0 };
    const list_on = [_]gpu.PostEffect{ quick.effect(&on, 0), spy.effect(.hdr_scene, 1) };
    const list_gone = [_]gpu.PostEffect{ quick.effect(&gone, 0), spy.effect(.hdr_scene, 1) };
    for (list_on) |e| try drawer.preparePostEffect(e, .{ .drawable = .{ picture, picture } });
    var params = look_params;
    params.bloom.intensity = 0;
    var storage: [3]gpu.Layer = undefined;
    params.effects = &list_on;
    _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, params, &storage) });
    const glow = quick.glow;
    try std.testing.expect(glow != null);
    // One frame with the intensity at 0: nothing is released or created, and the next frame with it back draws on the same texture.
    params.effects = &list_gone;
    const before = counters.*;
    _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, params, &storage) });
    try std.testing.expectEqual(glow, quick.glow);
    params.effects = &list_on;
    _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, params, &storage) });
    try std.testing.expectEqual(glow, quick.glow);
    try std.testing.expectEqual(before.textures_created, counters.textures_created);
    try std.testing.expectEqual(@as(u32, 0), spy.released);
    // Post off: released once, on the transition.
    try drawer.setPostConfig(.{ .quality = .off });
    for (0..3) |_| _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, params, &storage) });
    try std.testing.expect(quick.glow == null);
    try std.testing.expectEqual(@as(u32, 1), spy.released);
}

test "the same game-owned bloom listed twice in one bracket keeps the most levels of its entries, so the first (4 levels) draws" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 128 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium });
    var target = try gpu.Offscreen.init(device, picture, picture);
    defer target.deinit();
    var owner: BloomEffect = .{};
    defer owner.deinit(device);
    const two = ownedBloomSettings(look_params, 2);
    const four = ownedBloomSettings(look_params, 4);
    const list = [_]gpu.PostEffect{ owner.effect(&four), owner.effect(&two) };
    for (list) |e| try drawer.preparePostEffect(e, .{ .drawable = .{ picture, picture } });
    var params = look_params;
    params.bloom.intensity = 0;
    params.effects = &list;
    var storage: [3]gpu.Layer = undefined;
    const stats = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, params, &storage) });
    // The first entry draws with its 4 levels and publishes the bloom slot; the second then stands down (the first publisher wins).
    try std.testing.expectEqual(@as(u8, 4), owner.mip_count);
    try std.testing.expectEqual(@as(usize, 1), stats.post_effects);
    try std.testing.expectEqual(@as(usize, 1), stats.post_effects_skipped);
}

test "a game-owned bloom releases its levels when post goes off, and a game effect hears a size of 0" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 128 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium });
    var target = try gpu.Offscreen.init(device, picture, picture);
    defer target.deinit();
    var owner: BloomEffect = .{};
    defer owner.deinit(device);
    var spy: Spy = .{};
    const settings = ownedBloomSettings(look_params, 3);
    const list = [_]gpu.PostEffect{ owner.effect(&settings), spy.effect(.hdr_scene, 1) };
    var params = look_params;
    params.bloom.intensity = 0;
    params.effects = &list;
    var storage: [3]gpu.Layer = undefined;
    for (list) |e| try drawer.preparePostEffect(e, .{ .drawable = .{ picture, picture } });
    _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, params, &storage) });
    try std.testing.expectEqual(@as(u8, 3), owner.mip_count);
    try std.testing.expectEqual(@as(u32, 0), spy.released);
    try drawer.setPostConfig(.{ .quality = .off });
    _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = bracket(scene, params, &storage) });
    try std.testing.expectEqual(@as(u8, 0), owner.mip_count);
    try std.testing.expect(spy.released >= 1);
}

// ---- replaceable depth of field: Scene3d.keep_depth and dof_effect.uniformFor -----------------------------------------------------

fn dofScene(cam: host.scene3d.Camera, list: []const gpu.Instance3d) gpu.Scene3d {
    return .{
        .camera = cam,
        .clear = .{ .color_depth = clear },
        .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 0.8, 0.8, 0.8 } } },
        .instances = list,
    };
}

test "a game-owned Dof under keep_depth is the Scene3d.dof sugar, byte for byte, in every mode and focus" {
    const base = @import("scene3d.zig");
    const g3 = host.scene3d;
    const Vec3 = g3.Vec3;
    const Mat4 = g3.Mat4;
    const focuses = [_]gpu.DofFocus3d{
        .{ .lens = .{ .focus_distance = 6, .focal_length = 0.1, .f_number = 0.7, .sensor_height = 0.024 } },
        .{ .band = .{ .center = 0.45, .half_width = 0.05, .falloff = 0.2 } },
        .{ .plane = .{ .point = .{ 0, 0, 0 }, .normal = .{ 0, 0.3, -1 }, .half_width = 0.5, .falloff = 2 } },
    };
    for (modes) |mode| {
        const rig = try base.Rig.init(std.testing.allocator);
        defer rig.deinit(std.testing.allocator);
        try rig.drawer.enablePost(mode.config);
        const list = [_]gpu.Instance3d{
            .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(-0.9, 0, 0), .scale = Vec3.init(0.3, 6, 0.1) }) },
            .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(2.4, 0, -10), .scale = Vec3.init(0.15, 12, 0.1) }) },
        };
        var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
        cam.lookAt(Vec3.init(0, 1, 6), Vec3.zero, Vec3.unit_y);
        var owner: gpu.dof_effect.Dof = .{};
        defer owner.deinit(rig.device);
        for (focuses) |focus| {
            const dof: gpu.Dof3d = .{ .focus = focus, .max_radius = 8 };
            var sugar = dofScene(cam, &list);
            sugar.dof = dof;
            var params = look_params;
            params.tonemap = .none;
            var layers: [3]gpu.Layer = .{ .post_world, .{ .scene3d = sugar }, .{ .post = params } };
            try rig.render(.{ .layers = &layers });
            try std.testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().dof_scenes);
            const baseline = rig.pixels;

            const settings: gpu.dof_effect.Dof.Settings = .{ .uniform = gpu.dof_effect.uniformFor(cam, dof, rig.drawer.worldPixels(base.size, base.size), .{
                .target = rig.drawer.worldLayerPixels(base.size, base.size),
            }) };
            try std.testing.expect(settings.uniform != null);
            const fx = [_]gpu.PostEffect{owner.effect(&settings)};
            try rig.drawer.preparePostEffect(fx[0], .{ .drawable = .{ base.size, base.size } });
            var kept = dofScene(cam, &list);
            kept.keep_depth = true;
            params.effects = &fx;
            layers = .{ .post_world, .{ .scene3d = kept }, .{ .post = params } };
            try rig.render(.{ .layers = &layers });
            const stats = rig.drawer.scene3dStats();
            try std.testing.expectEqual(@as(u32, 0), stats.dof_scenes);
            try std.testing.expectEqual(@as(u32, 1), stats.keep_depth_scenes);
            std.testing.expectEqualSlices(u8, &baseline, &rig.pixels) catch |err| {
                std.debug.print("{s}, {s}: the game-owned depth of field differs from the sugar\n", .{ mode.name, @tagName(focus) });
                return err;
            };
        }
    }
}

test "keep_depth gives a depth-reading effect the scene depth with no built-in depth of field, once per frame and only in a post bracket" {
    const base = @import("scene3d.zig");
    const g3 = host.scene3d;
    const Vec3 = g3.Vec3;
    const Mat4 = g3.Mat4;
    const rig = try base.Rig.init(std.testing.allocator);
    defer rig.deinit(std.testing.allocator);
    try rig.drawer.enablePost(.{ .quality = .medium, .hdr = true });
    const list = [_]gpu.Instance3d{
        .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(-0.9, 0, 0), .scale = Vec3.init(0.3, 6, 0.1) }) },
    };
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 0, 6), Vec3.zero, Vec3.unit_y);
    var spy: Spy = .{};
    const fx = [_]gpu.PostEffect{spy.effect(.hdr_scene, 0)};
    try rig.drawer.preparePostEffect(fx[0], .{ .drawable = .{ base.size, base.size } });
    var params = look_params;
    params.effects = &fx;
    const plain = dofScene(cam, &list);
    var kept = plain;
    kept.keep_depth = true;

    var layers: [3]gpu.Layer = .{ .post_world, .{ .scene3d = plain }, .{ .post = params } };
    try rig.render(.{ .layers = &layers });
    try std.testing.expectEqual(@as(?bool, false), spy.depth);
    const plain_digest = rig.drawer.frameDigest();

    layers[1] = .{ .scene3d = kept };
    try rig.render(.{ .layers = &layers });
    try std.testing.expectEqual(@as(?bool, true), spy.depth);
    var stats = rig.drawer.scene3dStats();
    try std.testing.expectEqual(@as(u32, 0), stats.dof_scenes);
    try std.testing.expectEqual(@as(u32, 0), stats.dof_passes);
    try std.testing.expectEqual(@as(u32, 1), stats.keep_depth_scenes);
    try std.testing.expect(rig.drawer.frameDigest() != plain_digest);

    // A second scene that asks for it is refused (one kept depth per frame), and so is a depth of field on another scene.
    var with_dof = plain;
    with_dof.dof = .{ .focus = .{ .band = .{} }, .max_radius = 4 };
    var two: [5]gpu.Layer = .{ .post_world, .{ .scene3d = kept }, .{ .scene3d = kept }, .{ .scene3d = with_dof }, .{ .post = params } };
    try rig.render(.{ .layers = &two });
    stats = rig.drawer.scene3dStats();
    try std.testing.expectEqual(@as(u32, 1), stats.keep_depth_scenes);
    try std.testing.expectEqual(@as(u32, 1), stats.keep_depth_refused);
    try std.testing.expectEqual(@as(u32, 1), stats.dof_refused);

    // Outside a post bracket it does nothing.
    const bare = [_]gpu.Layer{.{ .scene3d = kept }};
    try rig.render(.{ .layers = &bare });
    try std.testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().keep_depth_scenes);
}

// ---- the warm hook and the drawer's registry of prepared effects -------------------------------------------------------------------

/// A post and frame effect with a `warm` hook that logs each call (owner and pass) into a shared log.
const WarmSpy = struct {
    log: *WarmLog,
    pipes: hp.FullscreenPipes = .{},

    pub const Settings = struct {};

    pub fn accept(self: *WarmSpy, s: *const Settings, p: *const hp.AcceptParams, out: hp.PayloadWriter) hp.AcceptError!bool {
        _ = self;
        _ = s;
        _ = p;
        try out.put(@as(u32, 0));
        return true;
    }

    pub fn ensure(self: *WarmSpy, p: *const hp.EnsureParams) hp.Error!void {
        try self.pipes.ensure(p, host.shaders.post_copy, 1, 0, &.{ hp.slot_rgba8, hp.slot_swapchain, hp.slot_hdr });
    }

    pub fn draw(self: *WarmSpy, payload: []align(16) const u8, p: *const hp.PassParams) bool {
        _ = payload;
        return hp.drawFullscreen(p, &self.pipes, &.{});
    }

    pub fn warm(self: *WarmSpy, p: hp.WarmParams) hp.Error!void {
        self.pipes.bindAll(p.pass, p.format_slot);
        self.log.add(self, p);
    }

    pub fn effect(self: *WarmSpy, stage: hp.Stage) hp.PostEffect {
        const settings: *const Settings = &.{};
        return hp.effect(WarmSpy, self, settings, stage, 0);
    }

    pub fn frameEffect(self: *WarmSpy) hp.FrameEffect {
        const settings: *const Settings = &.{};
        return hp.frameEffect(WarmSpy, self, settings, 0);
    }
};

const WarmLog = struct {
    calls: [512]struct { owner: *anyopaque, pass: *sdl.SDL_GPURenderPass, slot: usize } = undefined,
    len: usize = 0,

    fn add(log: *WarmLog, owner: *anyopaque, p: hp.WarmParams) void {
        log.calls[log.len] = .{ .owner = owner, .pass = p.pass, .slot = p.format_slot };
        log.len += 1;
    }

    fn count(log: *const WarmLog, owner: *anyopaque) usize {
        var n: usize = 0;
        for (log.calls[0..log.len]) |c| n += @intFromBool(c.owner == owner);
        return n;
    }
};

test "prepare registers effects with a warm hook once per owner and vtable, refuses the 33rd, and forgetEffect drops an owner" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 128 });
    defer drawer.deinit();
    var other = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 16 });
    defer other.deinit();
    try std.testing.expect(drawer.id != other.id);
    try drawer.enablePost(.{ .quality = .medium, .hdr = true });
    var log: WarmLog = .{};
    var spies: [gpu.Drawer.effect_registry_capacity + 1]WarmSpy = @splat(.{ .log = undefined });
    for (&spies) |*s| s.log = &log;
    defer for (&spies) |*s| {
        drawer.forgetEffect(s);
        drawer.releaseFrameEffect(s);
        s.pipes.deinit(device);
    };
    const hint: gpu.PostHint = .{ .drawable = .{ picture, picture } };
    // The same pair again, and the same owner and vtable as a frame effect, is one entry.
    try drawer.preparePostEffect(spies[0].effect(.hdr_scene), hint);
    try drawer.preparePostEffect(spies[0].effect(.ldr), hint);
    try drawer.prepareFrameEffect(spies[0].frameEffect(), .{});
    try std.testing.expectEqual(@as(usize, 1), drawer.warm_effect_count);
    // An effect without a warm hook takes no entry.
    var copy: modkit.Copy = .{};
    defer copy.deinit(device);
    try drawer.preparePostEffect(copy.effect(.hdr_scene, 0), hint);
    try std.testing.expectEqual(@as(usize, 1), drawer.warm_effect_count);
    for (spies[1..gpu.Drawer.effect_registry_capacity]) |*s| try drawer.preparePostEffect(s.effect(.hdr_scene), hint);
    try std.testing.expectEqual(@as(usize, gpu.Drawer.effect_registry_capacity), drawer.warm_effect_count);
    const last = &spies[gpu.Drawer.effect_registry_capacity];
    try std.testing.expectError(error.EffectRegistryFull, drawer.preparePostEffect(last.effect(.hdr_scene), hint));
    // A refused frame effect is not half-registered either.
    const frame_before = drawer.ffx_prepared_count;
    try std.testing.expectError(error.EffectRegistryFull, drawer.prepareFrameEffect(last.frameEffect(), .{}));
    try std.testing.expectEqual(frame_before, drawer.ffx_prepared_count);
    // A known pair still prepares when the registry is full.
    try drawer.preparePostEffect(spies[3].effect(.hdr_pre_composite), hint);
    drawer.forgetEffect(&spies[0]);
    drawer.forgetEffect(&spies[0]); // idempotent
    try std.testing.expectEqual(@as(usize, gpu.Drawer.effect_registry_capacity - 1), drawer.warm_effect_count);
    for (drawer.warm_effects[0..drawer.warm_effect_count]) |e| try std.testing.expect(e.owner != @as(*anyopaque, &spies[0]));
    try drawer.preparePostEffect(last.effect(.hdr_scene), hint);
    try std.testing.expectEqual(@as(usize, gpu.Drawer.effect_registry_capacity), drawer.warm_effect_count);
}

test "warm calls each registered effect's warm hook once per warm pass, skips effects without one and forgotten ones" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 128 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium, .hdr = true });
    var target = try gpu.Offscreen.init(device, picture, picture);
    defer target.deinit();
    var log: WarmLog = .{};
    var post_spy: WarmSpy = .{ .log = &log };
    var frame_spy: WarmSpy = .{ .log = &log };
    var gone: WarmSpy = .{ .log = &log };
    var copy: modkit.Copy = .{};
    defer {
        for ([_]*WarmSpy{ &post_spy, &frame_spy, &gone }) |s| {
            drawer.forgetEffect(s);
            drawer.releaseFrameEffect(s);
            s.pipes.deinit(device);
        }
        copy.deinit(device);
    }
    const hint: gpu.PostHint = .{ .drawable = .{ picture, picture } };
    try drawer.preparePostEffect(post_spy.effect(.hdr_scene), hint);
    try drawer.preparePostEffect(copy.effect(.hdr_scene, 0), hint);
    try drawer.preparePostEffect(gone.effect(.hdr_scene), hint);
    try drawer.prepareFrameEffect(frame_spy.frameEffect(), .{ .drawable = .{ picture, picture }, .offscreen = true });
    drawer.forgetEffect(&gone);
    const list = [_]gpu.PostEffect{ post_spy.effect(.hdr_scene), copy.effect(.hdr_scene, 0) };
    var params = look_params;
    params.effects = &list;
    var storage: [3]gpu.Layer = undefined;
    try drawer.warm(.{ .target = target, .frame = .{ .clear = clear, .layers = bracket(scene, params, &storage) } });

    try std.testing.expect(log.count(&post_spy) > 0);
    try std.testing.expectEqual(log.count(&post_spy), log.count(&frame_spy));
    try std.testing.expectEqual(@as(usize, 0), log.count(&gone));
    // Each warm pass calls every registered effect once, in a row: the log is pairs of one pass and slot, one call of each.
    try std.testing.expectEqual(@as(usize, 0), log.len % 2);
    var hdr_passes: usize = 0;
    var i: usize = 0;
    while (i < log.len) : (i += 2) {
        const a = log.calls[i];
        const b = log.calls[i + 1];
        try std.testing.expect(a.pass == b.pass and a.slot == b.slot);
        try std.testing.expect(a.owner != b.owner);
        hdr_passes += @intFromBool(a.slot == hp.slot_hdr);
    }
    try std.testing.expect(hdr_passes > 0);
}

test "a game-owned Dof and Bloom take a warm entry from preparePostEffect, and Drawer.warm warms them and drops them on forgetEffect" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const scene = try cells(std.testing.allocator);
    defer std.testing.allocator.free(scene);
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 128 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium, .hdr = true });
    var target = try gpu.Offscreen.init(device, picture, picture);
    defer target.deinit();
    var dof: gpu.dof_effect.Dof = .{};
    var bloom: BloomEffect = .{};
    defer {
        drawer.forgetEffect(&dof);
        drawer.forgetEffect(&bloom);
        dof.deinit(device);
        bloom.deinit(device);
    }
    const dof_settings: gpu.dof_effect.Dof.Settings = .{ .uniform = null };
    const bloom_settings = ownedBloomSettings(look_params, 3);
    const hint: gpu.PostHint = .{ .drawable = .{ picture, picture } };
    try drawer.preparePostEffect(dof.effect(&dof_settings), hint);
    try drawer.preparePostEffect(bloom.effect(&bloom_settings), hint);
    try std.testing.expectEqual(@as(usize, 2), drawer.warm_effect_count);
    for (drawer.warm_effects[0..drawer.warm_effect_count]) |e| try std.testing.expect(e.vtable.warm != null);
    // Preparing again is still one entry per owner and vtable.
    try drawer.preparePostEffect(dof.effect(&dof_settings), hint);
    try std.testing.expectEqual(@as(usize, 2), drawer.warm_effect_count);
    // Both pipelines exist for the HDR slot that warm's pass uses, and the warm hooks run without error in every slot's pass.
    try std.testing.expect(dof.pipes.pipeline(hp.slot_hdr) != null);
    const list = [_]gpu.PostEffect{ dof.effect(&dof_settings), bloom.effect(&bloom_settings) };
    var params = look_params;
    params.effects = &list;
    var storage: [3]gpu.Layer = undefined;
    try drawer.warm(.{ .target = target, .frame = .{ .clear = clear, .layers = bracket(scene, params, &storage) } });
    drawer.forgetEffect(&dof);
    try std.testing.expectEqual(@as(usize, 1), drawer.warm_effect_count);
    try drawer.warm(.{ .target = target });
}

test "keep_depth follows the one-kept-depth rule and the post-off drop the same way headless and on the GPU: same digest and stats" {
    const base = @import("scene3d.zig");
    const g3 = host.scene3d;
    const Vec3 = g3.Vec3;
    const Mat4 = g3.Mat4;
    const rig = try base.Rig.init(std.testing.allocator);
    defer rig.deinit(std.testing.allocator);
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 64 });
    defer headless.deinit();
    {
        const bytes = try host.shapes.cube(std.testing.allocator, 1, .{ .metallic = 0, .roughness = 1 }, &.{});
        defer std.testing.allocator.free(bytes);
        try std.testing.expectEqual(rig.cube, try headless.loadMesh(bytes, null));
    }
    const list = [_]gpu.Instance3d{
        .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(-0.9, 0, 0), .scale = Vec3.init(0.3, 6, 0.1) }) },
    };
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 0, 6), Vec3.zero, Vec3.unit_y);
    var soft = dofScene(cam, &list);
    soft.soft_particles = true;
    var kept = dofScene(cam, &list);
    kept.keep_depth = true;
    const Pair = struct {
        fn check(r: *base.Rig, h: *gpu.HeadlessDrawer, layers: []const gpu.Layer, scenes: u32, refused: u32) !void {
            try r.render(.{ .clear = clear, .layers = layers });
            _ = try h.prepare(base.size, base.size, .{ .clear = clear, .layers = layers });
            try std.testing.expectEqual(r.drawer.frameDigest(), h.digest());
            const g = r.drawer.scene3dStats();
            const d = h.scene3dStats();
            try std.testing.expectEqual(scenes, g.keep_depth_scenes);
            try std.testing.expectEqual(refused, g.keep_depth_refused);
            try std.testing.expectEqual(g.keep_depth_scenes, d.keep_depth_scenes);
            try std.testing.expectEqual(g.keep_depth_refused, d.keep_depth_refused);
            try std.testing.expectEqual(g.dof_scenes, d.dof_scenes);
            try std.testing.expectEqual(g.dof_refused, d.dof_refused);
        }
    };
    // Post on: a soft-particle scene holds the kept depth, so the keep_depth scene after it is refused on both drawers.
    try rig.drawer.enablePost(.{ .quality = .medium, .hdr = true });
    try headless.enablePost(.{ .quality = .medium, .hdr = true });
    const soft_then_keep = [_]gpu.Layer{ .post_world, .{ .scene3d = soft }, .{ .scene3d = kept }, .{ .post = look_params } };
    try Pair.check(rig, &headless, &soft_then_keep, 0, 1);
    const keep_alone = [_]gpu.Layer{ .post_world, .{ .scene3d = kept }, .{ .post = look_params } };
    try Pair.check(rig, &headless, &keep_alone, 1, 0);
    // Post off (a lit bracket only): keep_depth is dropped, nothing kept, counted or digested.
    try rig.drawer.setPostConfig(.{ .quality = .off });
    try headless.setPostConfig(.{ .quality = .off });
    try rig.drawer.enableLighting(.{});
    try headless.enableLighting(.{});
    const lit_keep = [_]gpu.Layer{ .post_world, .{ .scene3d = kept }, .{ .lights = .{} }, .{ .post = .{} } };
    try Pair.check(rig, &headless, &lit_keep, 0, 0);
    const lit_plain = [_]gpu.Layer{ .post_world, .{ .scene3d = dofScene(cam, &list) }, .{ .lights = .{} }, .{ .post = .{} } };
    _ = try headless.prepare(base.size, base.size, .{ .clear = clear, .layers = &lit_plain });
    const plain_digest = headless.digest();
    _ = try headless.prepare(base.size, base.size, .{ .clear = clear, .layers = &lit_keep });
    try std.testing.expectEqual(plain_digest, headless.digest());
}

/// A WarmSpy whose `ensure` fails on demand.
const FailingWarm = struct {
    spy: WarmSpy,
    fail: bool = true,

    pub const Settings = WarmSpy.Settings;

    pub fn accept(self: *FailingWarm, s: *const Settings, p: *const hp.AcceptParams, out: hp.PayloadWriter) hp.AcceptError!bool {
        return self.spy.accept(s, p, out);
    }

    pub fn ensure(self: *FailingWarm, p: *const hp.EnsureParams) hp.Error!void {
        if (self.fail) return error.EffectFailed;
        return self.spy.ensure(p);
    }

    pub fn draw(self: *FailingWarm, payload: []align(16) const u8, p: *const hp.PassParams) bool {
        return self.spy.draw(payload, p);
    }

    pub fn warm(self: *FailingWarm, p: hp.WarmParams) hp.Error!void {
        return self.spy.warm(p);
    }
};

test "releaseFrameEffect drops the warm entry, and a failed prepare leaves none it added" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 32 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium, .hdr = true });
    var log: WarmLog = .{};
    var spy: WarmSpy = .{ .log = &log };
    defer spy.pipes.deinit(device);
    try drawer.prepareFrameEffect(spy.frameEffect(), .{});
    try std.testing.expectEqual(@as(usize, 1), drawer.warm_effect_count);
    drawer.releaseFrameEffect(&spy);
    try std.testing.expectEqual(@as(usize, 0), drawer.warm_effect_count);

    var failing: FailingWarm = .{ .spy = .{ .log = &log } };
    defer {
        drawer.releaseFrameEffect(&failing);
        failing.spy.pipes.deinit(device);
    }
    const settings: *const FailingWarm.Settings = &.{};
    const hint: gpu.PostHint = .{ .drawable = .{ picture, picture } };
    try std.testing.expectError(error.EffectFailed, drawer.preparePostEffect(hp.effect(FailingWarm, &failing, settings, .hdr_scene, 0), hint));
    try std.testing.expectEqual(@as(usize, 0), drawer.warm_effect_count);
    try std.testing.expectError(error.EffectFailed, drawer.prepareFrameEffect(hp.frameEffect(FailingWarm, &failing, settings, 0), .{}));
    try std.testing.expectEqual(@as(usize, 0), drawer.warm_effect_count);
    // Once it prepares, a later failing re-prepare keeps the entry it did not add.
    failing.fail = false;
    try drawer.preparePostEffect(hp.effect(FailingWarm, &failing, settings, .hdr_scene, 0), hint);
    try std.testing.expectEqual(@as(usize, 1), drawer.warm_effect_count);
    failing.fail = true;
    try std.testing.expectError(error.EffectFailed, drawer.preparePostEffect(hp.effect(FailingWarm, &failing, settings, .hdr_scene, 0), hint));
    try std.testing.expectEqual(@as(usize, 1), drawer.warm_effect_count);
    drawer.forgetEffect(&failing);
    try std.testing.expectEqual(@as(usize, 0), drawer.warm_effect_count);
}
