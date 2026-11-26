//! The post-processing hook (docs/host.md "Post-processing hooks"): the empty list changes nothing, effects run by stage then order then
//! position, the passes land where the docs say, an unprepared effect is skipped and counted, a warm frame allocates nothing, and the example
//! effects sanitize what they are given.
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const ui = host.ui;
const sdl = host.sdl;
const hp = gpu.hookpost;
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
