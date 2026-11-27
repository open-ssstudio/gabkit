//! The frame stage (docs/host.md "Frame transitions"): `Frame.frame_effects` after the last layer, the frame snapshot, and the built-in edge wipe.
//! The empty list is the frame as it was, the wipe's pixels are where the settings say, effects chain in order, a missing prepare, a released
//! or stale snapshot and a resize are skipped and counted rather than drawn wrong, and a warm frame allocates nothing.
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const sdl = host.sdl;
const hp = gpu.hookpost;
const modkit = @import("modkit.zig");
const EdgeWipe = gpu.edgewipe_effect.EdgeWipe;

const Color = host.ui.draw.Color;
const clear: Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
const size = 64;

fn solid(x: f32, y: f32, w: f32, h: f32, c: Color) gpu.World {
    return .{ .solid = .{ .dst = .{ .x = x, .y = y, .w = w, .h = h }, .tint = c } };
}

const orange: Color = .{ .r = 200, .g = 90, .b = 40, .a = 255 };
const teal: Color = .{ .r = 30, .g = 140, .b = 160, .a = 255 };
const purple: Color = .{ .r = 120, .g = 40, .b = 160, .a = 255 };
const lime: Color = .{ .r = 160, .g = 170, .b = 40, .a = 255 };

/// Two pictures that differ everywhere, halves of different colours so a sideways or flipped read shows.
const old_scene = [_]gpu.World{ solid(0, 0, 32, size, orange), solid(32, 0, 32, size, teal) };
const new_scene = [_]gpu.World{ solid(0, 0, 32, size, purple), solid(32, 0, 32, size, lime) };

const Rig = struct {
    device: gpu.Device,
    drawer: gpu.Drawer,
    target: gpu.Offscreen,
    pixels: []u8,

    fn init(a: std.mem.Allocator, w: u32, h: u32) !*Rig {
        const rig = try a.create(Rig);
        errdefer a.destroy(rig);
        rig.device = try modkit.gpuDevice();
        errdefer {
            rig.device.deinit();
            sdl.SDL_Quit();
        }
        rig.drawer = try gpu.Drawer.init(a, rig.device, .{ .max_quads = 32 });
        errdefer rig.drawer.deinit();
        rig.target = try gpu.Offscreen.init(rig.device, w, h);
        errdefer rig.target.deinit();
        rig.pixels = try a.alloc(u8, w * h * 4);
        return rig;
    }

    fn deinit(rig: *Rig, a: std.mem.Allocator) void {
        a.free(rig.pixels);
        rig.target.deinit();
        rig.drawer.deinit();
        rig.device.deinit();
        sdl.SDL_Quit();
        a.destroy(rig);
    }

    /// Renders `scene` with `effects` into the target and reads it back into `pixels`.
    fn shoot(rig: *Rig, scene: []const gpu.World, effects: []const gpu.FrameEffect) !gpu.Stats {
        const layers = [_]gpu.Layer{.{ .world = scene }};
        const stats = try modkit.composed(&rig.drawer, rig.target, .{ .clear = clear, .layers = &layers, .frame_effects = effects });
        try rig.target.readRgba(rig.pixels);
        return stats;
    }

    fn px(rig: *const Rig, x: usize, y: usize) [4]u8 {
        return rig.pixels[(y * rig.target.width + x) * 4 ..][0..4].*;
    }

    /// Prepares `wipe` and snapshot 0, captures `old_scene` into it and leaves the target showing something else.
    fn capture(rig: *Rig, wipe: *EdgeWipe) !void {
        const hint: gpu.FrameHint = .{ .drawable = .{ rig.target.width, rig.target.height }, .offscreen = true };
        const none: EdgeWipe.Settings = .{};
        try rig.drawer.prepareFrameEffect(wipe.effect(&none), hint);
        try rig.drawer.prepareSnapshot(0, .{ rig.target.width, rig.target.height });
        try rig.drawer.captureFrame(0);
        _ = try rig.shoot(&old_scene, &.{});
    }
};

fn expectColor(want: Color, got: [4]u8) !void {
    try std.testing.expectEqualSlices(u8, &.{ want.r, want.g, want.b, want.a }, &got);
}

fn baseline(rig: *Rig, scene: []const gpu.World, out: []u8) !void {
    _ = try rig.shoot(scene, &.{});
    @memcpy(out, rig.pixels);
}

test "an empty frame effect list is the frame as it was: no target, no pass, the same pixels and digest" {
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 32 });
    defer headless.deinit();
    const layers = [_]gpu.Layer{.{ .world = &new_scene }};
    const absent = try headless.prepare(size, size, .{ .clear = clear, .layers = &layers });
    const digest_absent = headless.digest();
    const empty = try headless.prepare(size, size, .{ .clear = clear, .layers = &layers, .frame_effects = &[_]gpu.FrameEffect{} });
    try std.testing.expectEqual(absent.passes, empty.passes);
    try std.testing.expectEqual(absent.draws, empty.draws);
    try std.testing.expectEqual(digest_absent, headless.digest());
    try std.testing.expectEqual(@as(usize, 0), empty.frame_effects);
    // An effect that shows is counted and is in the digest.
    var wipe: EdgeWipe = .{};
    const settings: EdgeWipe.Settings = .{ .progress = 0.5 };
    const list = [_]gpu.FrameEffect{wipe.effect(&settings)};
    const shown = try headless.prepare(size, size, .{ .clear = clear, .layers = &layers, .frame_effects = &list });
    try std.testing.expectEqual(@as(usize, 1), shown.frame_effects);
    try std.testing.expectEqual(absent.passes, shown.passes);
    try std.testing.expect(headless.digest() != digest_absent);
}

test "on the GPU an empty list makes no frame target, and a frame with captures only is the same picture" {
    const a = std.testing.allocator;
    const rig = try Rig.init(a, size, size);
    defer rig.deinit(a);
    const base = try a.alloc(u8, size * size * 4);
    defer a.free(base);
    try baseline(rig, &new_scene, base);
    var empty = try rig.shoot(&new_scene, &[_]gpu.FrameEffect{});
    try std.testing.expectEqualSlices(u8, base, rig.pixels);
    try std.testing.expect(rig.drawer.ffx.a == null);
    try std.testing.expectEqual(@as(u32, 0), rig.drawer.ffx.created);
    try std.testing.expectEqual(@as(usize, 0), empty.frame_passes);
    try std.testing.expectEqual(@as(usize, 0), empty.frame_effects + empty.frame_effects_skipped + empty.frame_captures + empty.frame_captures_skipped);
    const resident = empty.texture_bytes_resident;

    // A capture routes the frame through the frame target and copies it out: the picture does not change by a byte.
    try rig.drawer.prepareSnapshot(0, .{ size, size });
    try rig.drawer.captureFrame(0);
    const capture = try rig.shoot(&new_scene, &.{});
    try std.testing.expectEqualSlices(u8, base, rig.pixels);
    try std.testing.expectEqual(@as(usize, 1), capture.frame_captures);
    try std.testing.expectEqual(@as(usize, 2), capture.frame_passes); // the capture and the copy to the target
    try std.testing.expect(rig.drawer.ffx.a != null);
    try std.testing.expect(capture.texture_bytes_resident > resident);
    // The next frame has nothing to do with the stage: its target goes, once, and the frame is the plain one.
    empty = try rig.shoot(&new_scene, &.{});
    try std.testing.expect(rig.drawer.ffx.a == null);
    try std.testing.expectEqualSlices(u8, base, rig.pixels);
    try std.testing.expectEqual(resident, empty.texture_bytes_resident);
}

test "the edge wipe: progress 0 is the snapshot, 1 is the live frame, 0.5 splits a straight edge down the middle" {
    const a = std.testing.allocator;
    const rig = try Rig.init(a, size, size);
    defer rig.deinit(a);
    const old = try a.alloc(u8, size * size * 4);
    defer a.free(old);
    const new = try a.alloc(u8, size * size * 4);
    defer a.free(new);
    try baseline(rig, &old_scene, old);
    try baseline(rig, &new_scene, new);
    var wipe: EdgeWipe = .{};
    defer wipe.deinit(rig.device);
    try rig.capture(&wipe);

    var s: EdgeWipe.Settings = .{ .progress = 0 };
    const list = [_]gpu.FrameEffect{wipe.effect(&s)};
    var stats = try rig.shoot(&new_scene, &list);
    try std.testing.expectEqualSlices(u8, old, rig.pixels);
    try std.testing.expectEqual(@as(usize, 1), stats.frame_effects);
    try std.testing.expectEqual(@as(usize, 0), stats.frame_effects_skipped);
    s.progress = 1;
    stats = try rig.shoot(&new_scene, &list);
    try std.testing.expectEqualSlices(u8, new, rig.pixels);

    // Halfway, left to right: the live frame's left half, the snapshot's right half, every pixel exact (the edge sits on a pixel boundary).
    s.progress = 0.5;
    _ = try rig.shoot(&new_scene, &list);
    for (0..size) |y| for (0..size) |x| {
        const want = if (x < size / 2) new else old;
        try std.testing.expectEqualSlices(u8, want[(y * size + x) * 4 ..][0..4], &rig.px(x, y));
    };
    // The other way round: the snapshot is revealed over the live frame.
    s.reverse = true;
    _ = try rig.shoot(&new_scene, &list);
    for (0..size) |y| for (0..size) |x| {
        const want = if (x < size / 2) old else new;
        try std.testing.expectEqualSlices(u8, want[(y * size + x) * 4 ..][0..4], &rig.px(x, y));
    };
    s.reverse = false;
    // Top to bottom: the live frame fills the top half first.
    s.angle_deg = 90;
    _ = try rig.shoot(&new_scene, &list);
    for (0..size) |y| for (0..size) |x| {
        const want = if (y < size / 2) new else old;
        try std.testing.expectEqualSlices(u8, want[(y * size + x) * 4 ..][0..4], &rig.px(x, y));
    };
}

test "the edge wipe's band and shadow sit where the settings say, and are off screen at both ends" {
    const a = std.testing.allocator;
    const rig = try Rig.init(a, size, size);
    defer rig.deinit(a);
    const old = try a.alloc(u8, size * size * 4);
    defer a.free(old);
    const new = try a.alloc(u8, size * size * 4);
    defer a.free(new);
    try baseline(rig, &old_scene, old);
    try baseline(rig, &new_scene, new);
    var wipe: EdgeWipe = .{};
    defer wipe.deinit(rig.device);
    try rig.capture(&wipe);

    var s: EdgeWipe.Settings = .{ .progress = 0.5, .band_px = 8, .band_color = .{ 0, 1, 0, 1 }, .shadow_px = 8, .shadow_alpha = 1 };
    const list = [_]gpu.FrameEffect{wipe.effect(&s)};
    _ = try rig.shoot(&new_scene, &list);
    for ([_]usize{ 0, 17, 40, 63 }) |y| {
        // The live frame left of the band, the band's eight columns, the snapshot darkened by the shadow, the snapshot untouched past it.
        for (0..24) |x| try std.testing.expectEqualSlices(u8, new[(y * size + x) * 4 ..][0..4], &rig.px(x, y));
        for (24..32) |x| try expectColor(.{ .r = 0, .g = 255, .b = 0, .a = 255 }, rig.px(x, y));
        var last: u32 = 0;
        for (32..40) |x| {
            const dist: f32 = @as(f32, @floatFromInt(x - 32)) + 0.5;
            const keep = 1 - (1 - dist / 8) * (1 - dist / 8);
            const base = old[(y * size + x) * 4 ..][0..4];
            const got = rig.px(x, y);
            for (0..3) |c| {
                const want: f32 = @as(f32, @floatFromInt(base[c])) * keep;
                try std.testing.expect(@abs(@as(f32, @floatFromInt(got[c])) - want) <= 1.5);
            }
            // Darkest at the edge, fading outward.
            try std.testing.expect(got[0] >= last);
            last = got[0];
            if (x == 32) try std.testing.expect(got[0] < base[0]);
        }
        for (40..size) |x| try std.testing.expectEqualSlices(u8, old[(y * size + x) * 4 ..][0..4], &rig.px(x, y));
    }
    // Neither the band nor the shadow shows at progress 0 or 1, with a wave on the edge too.
    s.amplitude_px = 12;
    s.wavelength_px = 20;
    s.progress = 0;
    _ = try rig.shoot(&new_scene, &list);
    try std.testing.expectEqualSlices(u8, old, rig.pixels);
    s.progress = 1;
    _ = try rig.shoot(&new_scene, &list);
    try std.testing.expectEqualSlices(u8, new, rig.pixels);

    // A wave moves the edge: a column near the middle is the live frame in one row and the snapshot in another, and the picture is not the straight one.
    s = .{ .progress = 0.5, .amplitude_px = 10, .wavelength_px = 32 };
    _ = try rig.shoot(&new_scene, &list);
    var live_seen = false;
    var snap_seen = false;
    for (0..size) |y| {
        const got = rig.px(size / 2, y);
        live_seen = live_seen or std.mem.eql(u8, &got, new[(y * size + size / 2) * 4 ..][0..4]);
        snap_seen = snap_seen or std.mem.eql(u8, &got, old[(y * size + size / 2) * 4 ..][0..4]);
    }
    try std.testing.expect(live_seen and snap_seen);
}

test "the band can be a game's strip texture" {
    const a = std.testing.allocator;
    const rig = try Rig.init(a, size, size);
    defer rig.deinit(a);
    var strip = try gpu.Offscreen.init(rig.device, 16, 4);
    defer strip.deinit();
    const red = [_]gpu.World{solid(0, 0, 16, 4, .{ .r = 255, .g = 0, .b = 0, .a = 255 })};
    {
        const layers = [_]gpu.Layer{.{ .world = &red }};
        _ = try modkit.composed(&rig.drawer, strip, .{ .clear = clear, .layers = &layers });
    }
    var wipe: EdgeWipe = .{ .strip = strip.texture };
    defer wipe.deinit(rig.device);
    try rig.capture(&wipe);
    const s: EdgeWipe.Settings = .{ .progress = 0.5, .band_px = 6, .band_strip = true };
    const list = [_]gpu.FrameEffect{wipe.effect(&s)};
    _ = try rig.shoot(&new_scene, &list);
    for (26..32) |x| try expectColor(.{ .r = 255, .g = 0, .b = 0, .a = 255 }, rig.px(x, 30));
    try expectColor(purple, rig.px(10, 30));
    try expectColor(teal, rig.px(50, 30));
}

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

test "frame effects chain by order then list position, each reading the one before and the last writing the target" {
    const a = std.testing.allocator;
    const rig = try Rig.init(a, size, size);
    defer rig.deinit(a);
    const old = try a.alloc(u8, size * size * 4);
    defer a.free(old);
    const new = try a.alloc(u8, size * size * 4);
    defer a.free(new);
    const want = try a.alloc(u8, size * size * 4);
    defer a.free(want);
    try baseline(rig, &old_scene, old);
    try baseline(rig, &new_scene, new);
    var rotate: modkit.Rotate = .{};
    defer rotate.deinit(rig.device);
    var wipe: EdgeWipe = .{};
    defer wipe.deinit(rig.device);
    try rig.capture(&wipe);
    const hint: gpu.FrameHint = .{ .drawable = .{ size, size }, .offscreen = true };
    try rig.drawer.prepareFrameEffect(rotate.frameEffect(0), hint);

    // One, two and three rotations: the chain alternates its two textures and the last hop lands on the target, whatever the parity.
    for ([_]usize{ 1, 2, 3, 4 }) |n| {
        var list: [4]gpu.FrameEffect = undefined;
        for (list[0..n], 0..) |*e, i| e.* = rotate.frameEffect(@intCast(i));
        const stats = try rig.shoot(&new_scene, list[0..n]);
        rotated(want, new, n);
        try std.testing.expectEqualSlices(u8, want, rig.pixels);
        try std.testing.expectEqual(n, stats.frame_effects);
        try std.testing.expectEqual(@as(usize, 0), stats.frame_effects_skipped);
        try std.testing.expectEqual(n, stats.frame_passes);
    }

    // The wipe and a rotation do not commute: the list position decides at equal order, and `order` overrides the list position.
    const s: EdgeWipe.Settings = .{ .progress = 0.5 };
    const rotate_after = [_]gpu.FrameEffect{ wipe.effect(&s), rotate.frameEffect(0) };
    _ = try rig.shoot(&new_scene, &rotate_after);
    for (0..size) |x| {
        const half = if (x < size / 2) new else old;
        var one: [4]u8 = undefined;
        rotated(&one, half[(10 * size + x) * 4 ..][0..4], 1);
        try std.testing.expectEqualSlices(u8, &one, &rig.px(x, 10));
    }
    const rotate_first = [_]gpu.FrameEffect{ wipe.effect(&s), rotate.frameEffect(-1) };
    _ = try rig.shoot(&new_scene, &rotate_first);
    for (0..size) |x| {
        // The rotation came first: the wipe reveals the unrotated snapshot under the rotated live frame.
        var live: [4]u8 = undefined;
        rotated(&live, new[(10 * size + x) * 4 ..][0..4], 1);
        const want_px: [4]u8 = if (x < size / 2) live else old[(10 * size + x) * 4 ..][0..4].*;
        try std.testing.expectEqualSlices(u8, &want_px, &rig.px(x, 10));
    }
    const list_first = [_]gpu.FrameEffect{ rotate.frameEffect(0), wipe.effect(&s) };
    _ = try rig.shoot(&new_scene, &list_first);
    for (0..size) |x| {
        var live: [4]u8 = undefined;
        rotated(&live, new[(10 * size + x) * 4 ..][0..4], 1);
        const want_px: [4]u8 = if (x < size / 2) live else old[(10 * size + x) * 4 ..][0..4].*;
        try std.testing.expectEqualSlices(u8, &want_px, &rig.px(x, 10));
    }
}

test "an unprepared effect, a released snapshot and a snapshot of another size are skipped and counted, the frame is the live one" {
    const a = std.testing.allocator;
    const rig = try Rig.init(a, size, size);
    defer rig.deinit(a);
    const new = try a.alloc(u8, size * size * 4);
    defer a.free(new);
    try baseline(rig, &new_scene, new);
    const s: EdgeWipe.Settings = .{ .progress = 0.5 };

    // Not prepared: no pipeline (and no snapshot), so the effect gives up and the live frame shows.
    var wipe: EdgeWipe = .{};
    defer wipe.deinit(rig.device);
    const list = [_]gpu.FrameEffect{wipe.effect(&s)};
    var stats = try rig.shoot(&new_scene, &list);
    try std.testing.expectEqual(@as(usize, 1), stats.frame_effects_skipped);
    try std.testing.expectEqual(@as(usize, 0), stats.frame_effects);
    try std.testing.expectEqualSlices(u8, new, rig.pixels);

    // A snapshot but an owner that was never prepared: skipped too, and nothing is created while recording.
    try rig.drawer.prepareSnapshot(0, .{ size, size });
    try rig.drawer.captureFrame(0);
    stats = try rig.shoot(&old_scene, &list);
    try std.testing.expectEqual(@as(usize, 1), stats.frame_captures);
    try std.testing.expectEqual(@as(usize, 1), stats.frame_effects_skipped);
    // Prepared and captured: it draws.
    try rig.drawer.prepareFrameEffect(list[0], .{ .drawable = .{ size, size }, .offscreen = true });
    stats = try rig.shoot(&new_scene, &list);
    try std.testing.expectEqual(@as(usize, 1), stats.frame_effects);
    try std.testing.expect(!std.mem.eql(u8, new, rig.pixels));

    // Released: the effect has no snapshot, is skipped, and the live frame shows byte for byte.
    rig.drawer.releaseSnapshot(0);
    stats = try rig.shoot(&new_scene, &list);
    try std.testing.expectEqual(@as(usize, 1), stats.frame_effects_skipped);
    try std.testing.expectEqual(@as(usize, 0), stats.frame_effects);
    try std.testing.expectEqualSlices(u8, new, rig.pixels);
    try std.testing.expectError(error.SnapshotNotPrepared, rig.drawer.captureFrame(0));
    try std.testing.expectError(error.BadSnapshotSlot, rig.drawer.captureFrame(gpu.snapshot_slots));
    try std.testing.expectError(error.BadSnapshotSlot, rig.drawer.prepareSnapshot(gpu.snapshot_slots, .{ size, size }));
}

test "a resize: the frame target follows the size, a stale snapshot is not offered and its capture is dropped, a re-prepared one works" {
    const a = std.testing.allocator;
    const rig = try Rig.init(a, size, size);
    defer rig.deinit(a);
    var wipe: EdgeWipe = .{};
    defer wipe.deinit(rig.device);
    try rig.capture(&wipe);
    const s: EdgeWipe.Settings = .{ .progress = 0.5 };
    const list = [_]gpu.FrameEffect{wipe.effect(&s)};
    var stats = try rig.shoot(&new_scene, &list);
    try std.testing.expectEqual(@as(usize, 1), stats.frame_effects);
    try std.testing.expectEqual(@as(u32, size), rig.drawer.ffx.width);

    // The drawable grows to 96 x 64: the snapshot is 64 x 64, so it is not offered and the effect is skipped.
    var wide = try gpu.Offscreen.init(rig.device, 96, size);
    defer wide.deinit();
    const wide_scene = [_]gpu.World{ solid(0, 0, 48, size, purple), solid(48, 0, 48, size, lime) };
    const layers = [_]gpu.Layer{.{ .world = &wide_scene }};
    stats = try modkit.composed(&rig.drawer, wide, .{ .clear = clear, .layers = &layers, .frame_effects = &list });
    try std.testing.expectEqual(@as(usize, 1), stats.frame_effects_skipped);
    try std.testing.expectEqual(@as(usize, 0), stats.frame_effects);
    try std.testing.expectEqual(@as(u32, 96), rig.drawer.ffx.width);
    var wide_pixels: [96 * size * 4]u8 = undefined;
    try wide.readRgba(&wide_pixels);
    try std.testing.expectEqualSlices(u8, &.{ purple.r, purple.g, purple.b, 255 }, wide_pixels[(10 * 96 + 10) * 4 ..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ lime.r, lime.g, lime.b, 255 }, wide_pixels[(10 * 96 + 90) * 4 ..][0..4]);

    // A capture asked for a snapshot of the old size is dropped and counted; the picture is unchanged.
    try rig.drawer.captureFrame(0);
    stats = try modkit.composed(&rig.drawer, wide, .{ .clear = clear, .layers = &layers });
    try std.testing.expectEqual(@as(usize, 1), stats.frame_captures_skipped);
    try std.testing.expectEqual(@as(usize, 0), stats.frame_captures);
    // Prepared again at the new size and captured: the wipe draws on the wide frame.
    try rig.drawer.prepareSnapshot(0, .{ 96, size });
    try rig.drawer.prepareFrameEffect(list[0], .{ .drawable = .{ 96, size }, .offscreen = true });
    try rig.drawer.captureFrame(0);
    _ = try modkit.composed(&rig.drawer, wide, .{ .clear = clear, .layers = &layers });
    stats = try modkit.composed(&rig.drawer, wide, .{ .clear = clear, .layers = &layers, .frame_effects = &list });
    try std.testing.expectEqual(@as(usize, 1), stats.frame_effects);
    try wide.readRgba(&wide_pixels);
    // Halfway the live and the snapshot are the same wide picture, so the wipe shows it unchanged.
    try std.testing.expectEqualSlices(u8, &.{ purple.r, purple.g, purple.b, 255 }, wide_pixels[(10 * 96 + 10) * 4 ..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ lime.r, lime.g, lime.b, 255 }, wide_pixels[(10 * 96 + 90) * 4 ..][0..4]);
}

test "a frame target made by a prepare call waits for its first frame; the stage's targets go when the frames stop using it" {
    const a = std.testing.allocator;
    const rig = try Rig.init(a, size, size);
    defer rig.deinit(a);
    var wipe: EdgeWipe = .{};
    defer wipe.deinit(rig.device);
    const s: EdgeWipe.Settings = .{};
    const list = [_]gpu.FrameEffect{wipe.effect(&s)};
    try rig.drawer.prepareFrameEffect(list[0], .{ .drawable = .{ size, size }, .offscreen = true });
    try std.testing.expect(rig.drawer.ffx.a != null and rig.drawer.ffx.b != null);
    const created = rig.drawer.ffx.created;
    // Frames that do not use the stage do not release a pre-warmed target (it was never used) ...
    _ = try rig.shoot(&new_scene, &.{});
    try std.testing.expect(rig.drawer.ffx.a != null);
    // ... the first frame that uses it creates nothing ...
    _ = try rig.shoot(&new_scene, &list);
    try std.testing.expectEqual(created, rig.drawer.ffx.created);
    // ... and the first frame after use releases both.
    _ = try rig.shoot(&new_scene, &.{});
    try std.testing.expect(rig.drawer.ffx.a == null and rig.drawer.ffx.b == null);
    // Preparing while composing is refused: nothing is created mid-frame.
    gpu.Guard.compose_open = true;
    defer gpu.Guard.compose_open = false;
    try std.testing.expectError(error.PostPreparedWhileComposing, rig.drawer.prepareFrameEffect(list[0], .{}));
    try std.testing.expectError(error.PostPreparedWhileComposing, rig.drawer.prepareSnapshot(0, .{ size, size }));
}

test "a warm frame stage allocates nothing and creates nothing" {
    var device = try modkit.gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 32 });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var wipe: EdgeWipe = .{};
    defer wipe.deinit(device);
    var rotate: modkit.Rotate = .{};
    defer rotate.deinit(device);
    const s: EdgeWipe.Settings = .{ .progress = 0.3, .band_px = 6, .shadow_px = 6, .amplitude_px = 5 };
    const list = [_]gpu.FrameEffect{ rotate.frameEffect(-1), wipe.effect(&s), rotate.frameEffect(1) };
    const hint: gpu.FrameHint = .{ .drawable = .{ size, size }, .offscreen = true };
    for (list) |e| try drawer.prepareFrameEffect(e, hint);
    try drawer.prepareSnapshot(0, .{ size, size });
    const layers = [_]gpu.Layer{.{ .world = &new_scene }};
    try drawer.captureFrame(0);
    _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = &layers });
    const warm = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = &layers, .frame_effects = &list });
    try std.testing.expectEqual(@as(usize, 3), warm.frame_effects);
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    const created = drawer.ffx.created;
    for (0..64) |_| _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = &layers, .frame_effects = &list });
    // Capturing again is a pass, not an allocation.
    try drawer.captureFrame(0);
    _ = try modkit.composed(&drawer, target, .{ .clear = clear, .layers = &layers, .frame_effects = &list });
    try drawer.wait();
    try std.testing.expectEqual(allocations, counter.allocations);
    try std.testing.expectEqual(resizes, counter.resize_index);
    try std.testing.expectEqual(created, drawer.ffx.created);
}

test "the edge wipe sanitizes what it is given" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const s: EdgeWipe.Settings = .{
        .progress = nan,
        .angle_deg = inf,
        .amplitude_px = -inf,
        .wavelength_px = 0,
        .phase = nan,
        .band_px = 1e9,
        .band_color = .{ nan, 2, -1, inf },
        .shadow_px = nan,
        .shadow_alpha = 7,
    };
    const u = EdgeWipe.uniform(&s, 64, 64, true);
    for ([_][4]f32{ u.geo0, u.geo1, u.band, u.misc, u.opts }) |v| for (v) |x| try std.testing.expect(std.math.isFinite(x));
    try std.testing.expect(u.geo1[2] > 0 and u.geo1[2] <= std.math.pi / 2.0 + 1e-3);
    try std.testing.expectEqual(@as(f32, 4096), u.misc[0]);
    try std.testing.expectEqual(@as(f32, 1), u.misc[2]);
    for (u.band) |x| try std.testing.expect(x >= 0 and x <= 1);
    // A progress of 0 puts the edge before the first pixel with every margin cleared, 1 past the last.
    const lo = EdgeWipe.uniform(&.{ .progress = 0, .band_px = 10, .shadow_px = 10, .amplitude_px = 10 }, 100, 50, false);
    const hi = EdgeWipe.uniform(&.{ .progress = 1, .band_px = 10, .shadow_px = 10, .amplitude_px = 10 }, 100, 50, false);
    try std.testing.expect(lo.geo0[2] <= -30);
    try std.testing.expect(hi.geo0[2] >= 100 + 30);
}
