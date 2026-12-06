const std = @import("std");
const host = @import("../root.zig");
const adapter = host.particles;
const gpu = host.gpu;

// The adapter reads instances structurally; this is the shape of `particles.Instance` (the preview tool, which builds
// against the real module, fails to compile if the two drift apart).
const Blend = enum { alpha, premultiplied, additive };
const Builtin = enum { none, glow, disc, ring, pill, comet };
const Instance = struct {
    x: f32,
    y: f32,
    size: f32,
    rotation: f32,
    color: [4]f32,
    region: u16,
    blend: Blend,
    layer: i8,
    scale_y: f32 = 1,
    builtin: Builtin = .none,
    stroke: f32 = 0,

    pub const no_region: u16 = 0xffff;
};

// The fields of `anim.SpriteSet`, `anim.Page` and `anim.Region` the adapter reads. `alpha` 0 is premultiplied.
const Page = struct { width: u16, height: u16, alpha: u32 };
const Region = struct { page: u16, x: u16, y: u16, w: u16, h: u16, trim_x: u16, trim_y: u16, source_w: u16, source_h: u16, pivot_x: f32, pivot_y: f32 };
const SpriteSet = struct { pages: []const Page, regions: []const Region };
const premultiplied: u32 = 0;
const straight: u32 = 1;

fn fakeSet(alpha: u32) SpriteSet {
    const S = struct {
        var pages = [_]Page{.{ .width = 64, .height = 64, .alpha = 0 }};
        const regions = [_]Region{
            // Trimmed: a 4x6 tile at (2, 1) of an 8x8 frame, pivot at the bottom left third.
            .{ .page = 0, .x = 10, .y = 20, .w = 4, .h = 6, .trim_x = 2, .trim_y = 1, .source_w = 8, .source_h = 8, .pivot_x = 3, .pivot_y = 8 },
            // The top-left 2x2 corner of an 8x8 frame.
            .{ .page = 0, .x = 0, .y = 0, .w = 2, .h = 2, .trim_x = 0, .trim_y = 0, .source_w = 8, .source_h = 8, .pivot_x = 4, .pivot_y = 4 },
        };
    };
    S.pages[0].alpha = alpha;
    return .{ .pages = &S.pages, .regions = &S.regions };
}

const texture: gpu.Texture = .{ .handle = @ptrFromInt(16), .width = 64, .height = 64, .layers = 1 };

fn instance(region: u16, x: f32, y: f32, size: f32, rotation: f32) Instance {
    return .{ .x = x, .y = y, .size = size, .rotation = rotation, .color = .{ 1, 1, 1, 1 }, .region = region, .blend = .alpha, .layer = 0 };
}

fn near(expected: f32, actual: f32) !void {
    try std.testing.expectApproxEqAbs(expected, actual, 1e-4);
}

test "blend follows the page's alpha mode and tint is premultiplied for premultiplied blends" {
    try std.testing.expectEqual(gpu.Blend.premultiplied_alpha, adapter.hostBlend(Blend.alpha, true));
    try std.testing.expectEqual(gpu.Blend.straight_alpha, adapter.hostBlend(Blend.alpha, false));
    try std.testing.expectEqual(gpu.Blend.additive_premultiplied, adapter.hostBlend(Blend.additive, true));
    try std.testing.expectEqual(gpu.Blend.additive, adapter.hostBlend(Blend.additive, false));
    try std.testing.expectEqual(gpu.Blend.premultiplied_alpha, adapter.hostBlend(Blend.premultiplied, false));

    var i = instance(1, 0, 0, 8, 0);
    i.color = .{ 1, 0.5, 0, 0.5 };
    var out: [1]gpu.World = undefined;
    _ = adapter.world(&out, &[_]Instance{i}, fakeSet(premultiplied), texture, .{});
    try std.testing.expectEqual(gpu.Blend.premultiplied_alpha, out[0].sprite.blend);
    try std.testing.expectEqual(@as(u8, 128), out[0].sprite.tint.r);
    try std.testing.expectEqual(@as(u8, 64), out[0].sprite.tint.g);
    try std.testing.expectEqual(@as(u8, 128), out[0].sprite.tint.a);
    _ = adapter.world(&out, &[_]Instance{i}, fakeSet(straight), texture, .{});
    try std.testing.expectEqual(gpu.Blend.straight_alpha, out[0].sprite.blend);
    try std.testing.expectEqual(@as(u8, 255), out[0].sprite.tint.r);
    try std.testing.expectEqual(@as(u8, 128), out[0].sprite.tint.g);
}

test "a trimmed sprite is centred on the particle and scaled by its longer source edge" {
    // size 16 over an 8-pixel frame: scale 2. The 4x6 tile becomes 8x12; its centre offset from the frame centre is
    // (2 + 2 - 4, 1 + 3 - 4) = 0, so it sits exactly on the particle.
    var out: [1]gpu.World = undefined;
    const set = fakeSet(0);
    try std.testing.expectEqual(@as(usize, 1), adapter.world(&out, &[_]Instance{instance(0, 100, 50, 16, 0)}, set, texture, .{}));
    const s = out[0].sprite;
    try near(96, s.dst.x);
    try near(44, s.dst.y);
    try near(8, s.dst.w);
    try near(12, s.dst.h);
    try near(10, s.src.x);
    try near(6, s.src.h);
    try std.testing.expectEqual(@as(u16, 0), s.layer);

    // A view moves and scales layer units to pixels.
    _ = adapter.world(&out, &[_]Instance{instance(0, 100, 50, 16, 0)}, set, texture, .{ .origin = .{ 10, 20 }, .scale = 2 });
    try near(10 + 200 - 8, out[0].sprite.dst.x);
    try near(16, out[0].sprite.dst.w);
}

test "rotation turns the off-centre tile about the frame centre" {
    // The corner tile sits at (-3, -3) from the centre of its frame; a quarter turn clockwise on screen puts it at
    // (+3, -3) (the top right).
    var out: [1]gpu.World = undefined;
    _ = adapter.world(&out, &[_]Instance{instance(1, 100, 100, 8, std.math.pi / 2.0)}, fakeSet(0), texture, .{});
    const s = out[0].sprite;
    try near(103 - 1, s.dst.x);
    try near(97 - 1, s.dst.y);
    try near(std.math.pi / 2.0, s.rotation);
}

test "a region the set does not have draws a solid square instead of reading past the table" {
    var out: [1]gpu.World = undefined;
    var diag: adapter.Diag = .{};
    try std.testing.expectEqual(@as(usize, 1), adapter.world(&out, &[_]Instance{instance(7, 10, 10, 8, 0)}, fakeSet(0), texture, .{ .diag = &diag }));
    try std.testing.expect(out[0] == .solid);
    try std.testing.expectEqual(@as(u32, 1), diag.unknown_regions);
    var inst: [1]gpu.SpriteInstance = undefined;
    try std.testing.expectEqual(@as(usize, 0), adapter.spriteInstances(&inst, &[_]Instance{instance(7, 10, 10, 8, 0)}, fakeSet(0), &diag));
    try std.testing.expectEqual(@as(u32, 2), diag.unknown_regions);
    // Valid and region-less instances are not counted, and a null diag is fine.
    _ = adapter.world(&out, &[_]Instance{instance(Instance.no_region, 0, 0, 4, 0)}, fakeSet(0), texture, .{ .diag = &diag });
    _ = adapter.world(&out, &[_]Instance{instance(7, 0, 0, 4, 0)}, fakeSet(0), texture, .{});
    try std.testing.expectEqual(@as(u32, 2), diag.unknown_regions);
}

test "instances without a region become solid squares; a short buffer truncates" {
    var out: [2]gpu.World = undefined;
    var i = instance(Instance.no_region, 10, 20, 6, 0);
    i.blend = .additive;
    const list = [_]Instance{ i, i, i };
    try std.testing.expectEqual(@as(usize, 2), adapter.world(&out, &list, fakeSet(0), texture, .{}));
    const solid = out[0].solid;
    try near(7, solid.dst.x);
    try near(17, solid.dst.y);
    try near(6, solid.dst.w);
    try std.testing.expectEqual(gpu.Blend.additive, solid.blend);
}

test "sprite instances anchor the pivot so the frame centre lands on the particle" {
    var out: [3]gpu.SpriteInstance = undefined;
    const list = [_]Instance{ instance(0, 100, 50, 16, 1), instance(Instance.no_region, 0, 0, 5, 0), instance(1, 20, 30, 8, 0) };
    const n = adapter.spriteInstances(&out, &list, fakeSet(0), null);
    try std.testing.expectEqual(@as(usize, 2), n);
    // Region 0: scale 2, pivot (3, 8) against a centre of (4, 4): anchor = centre - (1, -4) * 2.
    try near(98, out[0].x);
    try near(58, out[0].y);
    try near(2, out[0].scale);
    try std.testing.expectEqual(@as(u16, 0), out[0].region);
    // Region 1: scale 1, pivot at the centre.
    try near(20, out[1].x);
    try near(30, out[1].y);
}

test "particle instances pack the anchor, scale, rotation, straight tint and region" {
    var i = instance(0, 100, 50, 16, 1);
    i.color = .{ 1, 0.5, 0, 0.5 };
    var out: [2]gpu.ParticleInstance = undefined;
    try std.testing.expectEqual(@as(usize, 1), adapter.particleInstances(&out, &[_]Instance{i}, fakeSet(premultiplied), null, .premultiplied_alpha));
    const p = out[0];
    // Region 0: scale 2, pivot (3, 8) against the frame centre (4, 4): the pivot sits at (-2, 8) from the particle,
    // turned by the rotation (1 rad clockwise).
    try near(100 - 2 * @cos(@as(f32, 1)) - 8 * @sin(@as(f32, 1)), p.x);
    try near(50 - 2 * @sin(@as(f32, 1)) + 8 * @cos(@as(f32, 1)), p.y);
    try near(2, p.scale);
    try near(1, p.rotation);
    try std.testing.expectEqual(@as(f32, 0), p.scale_y);
    try std.testing.expectEqual(@as(u16, 0), p.region);
    try std.testing.expectEqual(@as(u8, 0), p.flags);
    // Straight, red in the low byte, even for a premultiplied blend.
    try std.testing.expectEqual(@as(u32, 255 | 128 << 8 | 0 << 16 | 128 << 24), p.tint);
    try std.testing.expectEqual(@as(u32, 0), p.reserved);

    // The quad lands where `world` puts it: the tile centre is the anchor plus the tile's offset from the pivot,
    // scaled and turned.
    var world: [1]gpu.World = undefined;
    _ = adapter.world(&world, &[_]Instance{i}, fakeSet(premultiplied), texture, .{});
    const d = world[0].sprite.dst;
    // Region 0: trim (2, 1), 4x6, pivot (3, 8): tile centre (4, 4) - (3, 8) = (1, -4) from the pivot, times scale.
    const lx: f32 = 1 * p.scale;
    const ly: f32 = -4 * p.scale;
    try near(p.x + lx * @cos(p.rotation) - ly * @sin(p.rotation), d.x + d.w / 2);
    try near(p.y + lx * @sin(p.rotation) + ly * @cos(p.rotation), d.y + d.h / 2);

    // Unrotated, it is the sprite instance's anchor.
    i.rotation = 0;
    var sprite: [1]gpu.SpriteInstance = undefined;
    _ = adapter.spriteInstances(&sprite, &[_]Instance{i}, fakeSet(premultiplied), null);
    _ = adapter.particleInstances(&out, &[_]Instance{i}, fakeSet(premultiplied), null, .premultiplied_alpha);
    try near(sprite[0].x, out[0].x);
    try near(sprite[0].y, out[0].y);
}

test "particle instances keep only the requested host blend, skip solids and count unknown regions" {
    var add = instance(1, 5, 5, 8, 0);
    add.blend = .additive;
    const list = [_]Instance{ instance(0, 1, 1, 8, 0), add, instance(Instance.no_region, 2, 2, 8, 0), instance(9, 3, 3, 8, 0), instance(1, 4, 4, 0, 0), instance(1, 6, 6, 8, 0) };
    var out: [8]gpu.ParticleInstance = undefined;
    var diag: adapter.Diag = .{};
    try std.testing.expectEqual(@as(usize, 2), adapter.particleInstances(&out, &list, fakeSet(premultiplied), &diag, .premultiplied_alpha));
    // Region 0's pivot is (-1, 4) from the frame centre at scale 1.
    try near(0, out[0].x);
    try near(5, out[0].y);
    try std.testing.expectEqual(@as(u16, 1), out[1].region);
    try std.testing.expectEqual(@as(u32, 1), diag.unknown_regions);
    try std.testing.expectEqual(@as(usize, 1), adapter.particleInstances(&out, &list, fakeSet(premultiplied), null, .additive_premultiplied));
    try std.testing.expectEqual(@as(f32, 5), out[0].x);
    // On a straight page the same effect blends map to the straight host blends.
    try std.testing.expectEqual(@as(usize, 2), adapter.particleInstances(&out, &list, fakeSet(straight), null, .straight_alpha));
    try std.testing.expectEqual(@as(usize, 1), adapter.particleInstances(&out, &list, fakeSet(straight), null, .additive));
    // A short buffer truncates.
    var one: [1]gpu.ParticleInstance = undefined;
    try std.testing.expectEqual(@as(usize, 1), adapter.particleInstances(&one, &list, fakeSet(premultiplied), null, .premultiplied_alpha));
}

test "region-less instances are skipped and counted by particleInstances and drawn by solids" {
    var none = instance(Instance.no_region, 40, 30, 10, 0);
    none.color = .{ 1, 0.5, 0, 0.5 };
    none.blend = .additive;
    const list = [_]Instance{ instance(1, 5, 5, 8, 0), none, instance(0, 1, 1, 8, 0), none };
    var out: [4]gpu.ParticleInstance = undefined;
    var diag: adapter.Diag = .{};
    try std.testing.expectEqual(@as(usize, 2), adapter.particleInstances(&out, &list, fakeSet(premultiplied), &diag, .premultiplied_alpha));
    try std.testing.expectEqual(@as(u32, 2), diag.solids);
    try std.testing.expectEqual(@as(u32, 0), diag.unknown_regions);

    var squares: [4]gpu.World = undefined;
    var world: [list.len]gpu.World = undefined;
    _ = adapter.world(&world, &list, fakeSet(premultiplied), texture, .{ .origin = .{ 3, 4 }, .scale = 2 });
    try std.testing.expectEqual(@as(usize, 2), adapter.solids(&squares, &list, .{ .origin = .{ 3, 4 }, .scale = 2 }));
    // The same squares `world` draws for those instances.
    for ([_]usize{ 1, 3 }, 0..) |at, k| {
        try near(world[at].solid.dst.x, squares[k].solid.dst.x);
        try near(world[at].solid.dst.w, squares[k].solid.dst.w);
        try std.testing.expectEqual(world[at].solid.tint.a, squares[k].solid.tint.a);
        try std.testing.expectEqual(gpu.Blend.additive, squares[k].solid.blend);
    }
    try near(3 + 80 - 10, squares[0].solid.dst.x);
    // A short buffer truncates, and an unknown region is not a solid here.
    try std.testing.expectEqual(@as(usize, 1), adapter.solids(squares[0..1], &list, .{}));
    try std.testing.expectEqual(@as(usize, 0), adapter.solids(&squares, &[_]Instance{instance(9, 0, 0, 4, 0)}, .{}));
}

test "particle layers split by blend in a fixed order and borrow one buffer" {
    var add = instance(1, 5, 5, 8, 0);
    add.blend = .additive;
    var prem = instance(1, 7, 7, 8, 0);
    prem.blend = .premultiplied;
    const list = [_]Instance{ add, instance(0, 1, 1, 8, 0), add, prem, instance(9, 0, 0, 8, 0) };
    var out: [list.len]gpu.ParticleInstance = undefined;
    var layers: [adapter.layer_blends.len]gpu.Layer = undefined;
    var diag: adapter.Diag = .{};
    const sheet: gpu.SpriteSheet = .{ .texture = texture, .regions = @ptrFromInt(16), .region_count = 2 };
    const used = adapter.particleLayers(&layers, &out, &list, fakeSet(straight), sheet, .{ .origin = .{ 4, 5 }, .scale = 2, .diag = &diag });
    // Straight page: .alpha is straight_alpha, .premultiplied is premultiplied_alpha, .additive is additive.
    try std.testing.expectEqual(@as(usize, 3), used.len);
    try std.testing.expectEqual(gpu.Blend.straight_alpha, used[0].particles.blend);
    try std.testing.expectEqual(@as(usize, 1), used[0].particles.instances.len);
    try std.testing.expectEqual(gpu.Blend.premultiplied_alpha, used[1].particles.blend);
    try std.testing.expectEqual(gpu.Blend.additive, used[2].particles.blend);
    try std.testing.expectEqual(@as(usize, 2), used[2].particles.instances.len);
    try std.testing.expectEqual(@as(f32, 2), used[0].particles.scale);
    try std.testing.expectEqual(@as(f32, 4), used[0].particles.origin[0]);
    // The three layers hold every valid instance, back to back in the one buffer.
    try std.testing.expectEqual(@intFromPtr(&out[1]), @intFromPtr(used[1].particles.instances.ptr));
    try std.testing.expectEqual(@as(u32, 1), diag.unknown_regions);
    // No material by default; a view's material reaches every layer.
    for (used) |layer| try std.testing.expect(layer.particles.material.id == .default);
    const flash: gpu.Material = .flash(.{ .r = 255, .g = 0, .b = 0, .a = 255 }, 0.5);
    const with = adapter.particleLayers(&layers, &out, &list, fakeSet(straight), sheet, .{ .material = flash });
    try std.testing.expectEqual(@as(usize, 3), with.len);
    for (with) |layer| try std.testing.expect(layer.particles.material.eql(&flash));
}

test "particle instance is 32 bytes with the shader's field offsets" {
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(gpu.ParticleInstance));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(gpu.ParticleInstance, "region"));
    try std.testing.expectEqual(@as(usize, 20), @offsetOf(gpu.ParticleInstance, "tint"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(gpu.ParticleInstance, "scale_y"));
    try std.testing.expectEqual(@as(usize, 28), @offsetOf(gpu.ParticleInstance, "reserved"));
    try std.testing.expectEqual(gpu.SpriteInstance.flip_x, gpu.ParticleInstance.flip_x);
}

const FakeBatch = struct { node: u32, instances: []const Instance };

test "uiParticles splits each batch by blend in layer_blends order, in one scratch buffer, and counts diagnostics once" {
    var add = instance(1, 5, 5, 8, 0);
    add.blend = .additive;
    const solid = instance(Instance.no_region, 0, 0, 8, 0);
    const first = [_]Instance{ add, instance(0, 1, 1, 8, 0), add, solid, instance(9, 0, 0, 8, 0) };
    const second = [_]Instance{instance(1, 2, 2, 8, 0)};
    const batches = [_]FakeBatch{ .{ .node = 3, .instances = &first }, .{ .node = 8, .instances = &second } };
    var out: [8]gpu.UiParticles = undefined;
    var scratch: [8]gpu.ParticleInstance = undefined;
    var diag: adapter.Diag = .{};
    const sheet: gpu.SpriteSheet = .{ .texture = texture, .regions = @ptrFromInt(16), .region_count = 2 };
    const lists = adapter.uiParticles(&out, &scratch, &batches, fakeSet(straight), sheet, &diag);
    try std.testing.expectEqual(@as(usize, 3), lists.len);
    try std.testing.expectEqual(@as(u32, 3), lists[0].node);
    try std.testing.expectEqual(gpu.Blend.straight_alpha, lists[0].blend);
    try std.testing.expectEqual(@as(usize, 1), lists[0].instances.len);
    try std.testing.expectEqual(@as(u32, 3), lists[1].node);
    try std.testing.expectEqual(gpu.Blend.additive, lists[1].blend);
    try std.testing.expectEqual(@as(usize, 2), lists[1].instances.len);
    try std.testing.expectEqual(@as(u32, 8), lists[2].node);
    try std.testing.expectEqual(@as(usize, 1), lists[2].instances.len);
    // One buffer, the windows back to back.
    try std.testing.expectEqual(@intFromPtr(&scratch[0]), @intFromPtr(lists[0].instances.ptr));
    try std.testing.expectEqual(@intFromPtr(&scratch[1]), @intFromPtr(lists[1].instances.ptr));
    try std.testing.expectEqual(@intFromPtr(&scratch[3]), @intFromPtr(lists[2].instances.ptr));
    try std.testing.expectEqual(@as(u32, 1), diag.unknown_regions);
    try std.testing.expectEqual(@as(u32, 1), diag.solids);
    // The same records as the per-blend path.
    var direct: [1]gpu.ParticleInstance = undefined;
    try std.testing.expectEqual(@as(usize, 1), adapter.particleInstances(&direct, &first, fakeSet(straight), null, .straight_alpha));
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&direct[0]), std.mem.asBytes(&lists[0].instances[0]));
    // Too little scratch drops instances, never writes past it; too few entries cut the list.
    var small: [1]gpu.ParticleInstance = undefined;
    const cut = adapter.uiParticles(out[0..1], &small, &batches, fakeSet(straight), sheet, null);
    try std.testing.expectEqual(@as(usize, 1), cut.len);
}

test "what the particle system's modifier cleaning leaves (size 0, zero position and colour) draws nothing on both paths and stays finite" {
    // `particles.System` zeroes non-finite modifier output and clamps sizes to 0 or more; the adapter must take such instances.
    const set = fakeSet(premultiplied);
    const zero_size = instance(0, 0, 0, 0, 0);
    var cleaned = instance(1, 0, 0, 12, 0);
    cleaned.color = .{ 0, 0, 0.5, 0 };
    const list = [_]Instance{ zero_size, cleaned, instance(0, 5, 6, 8, 0.5) };

    var records: [3]gpu.ParticleInstance = undefined;
    const n = adapter.particleInstances(&records, &list, set, null, gpu.Blend.premultiplied_alpha);
    // The zero-size instance is skipped, the others are kept.
    try std.testing.expectEqual(@as(usize, 2), n);
    for (records[0..n]) |r| {
        for ([_]f32{ r.x, r.y, r.scale, r.rotation }) |v| try std.testing.expect(std.math.isFinite(v));
        try std.testing.expect(r.scale > 0);
    }

    var world: [3]gpu.World = undefined;
    const w = adapter.world(&world, &list, set, texture, .{});
    try std.testing.expectEqual(@as(usize, 3), w);
    var drawn: usize = 0;
    for (world[0..w]) |cmd| {
        const dst = cmd.sprite.dst;
        for ([_]f32{ dst.x, dst.y, dst.w, dst.h }) |v| try std.testing.expect(std.math.isFinite(v));
        if (dst.w > 0 and dst.h > 0) drawn += 1;
    }
    // The world path draws the zero-size one as an empty quad: the same two visible particles as the particle layer.
    try std.testing.expectEqual(n, drawn);
}

fn builtinInstance(kind: Builtin, w: f32, scale_y: f32, rotation: f32) Instance {
    var i = instance(Instance.no_region, 100, 50, w, rotation);
    i.builtin = kind;
    i.scale_y = scale_y;
    i.stroke = 0.25;
    return i;
}

test "built-in shapes become gpu shapes of the right kind, size and turn" {
    var out: [8]gpu.Shape = undefined;
    const list = [_]Instance{
        builtinInstance(.disc, 20, 1, 0),
        builtinInstance(.ring, 20, 0.5, 0.5),
        builtinInstance(.pill, 30, 0.4, 1),
        builtinInstance(.glow, 40, 1, 0),
        builtinInstance(.comet, 60, 0.2, 0),
    };
    const n = adapter.shapes(&out, &list, .{ .origin = .{ 10, 0 }, .scale = 2 });
    try std.testing.expectEqual(@as(usize, 1 + 1 + 1 + 2 + 2), n);
    // Disc: an ellipse of radius 20 (size 20 at scale 2, halved) at the scaled position.
    try std.testing.expectEqual(gpu.shape2d.Kind.ellipse, out[0].kind);
    try near(210, out[0].at[0]);
    try near(100, out[0].at[1]);
    try near(20, out[0].half[0]);
    try near(20, out[0].half[1]);
    // Ring: radii 20 by 10, the stroke a quarter of the smaller radius, turned.
    try near(10, out[1].half[1]);
    try near(2.5, out[1].stroke);
    try near(0.5, out[1].rotation);
    // Pill: a rounded rectangle with half-round ends.
    try std.testing.expectEqual(gpu.shape2d.Kind.rect, out[2].kind);
    try near(30, out[2].half[0]);
    try near(12, out[2].half[1]);
    try near(12, out[2].corner);
    // Glow: two radial discs that fade to clear.
    try std.testing.expect(out[3].gradient == .radial and out[4].gradient == .radial);
    try near(40, out[3].half[0]);
    try near(20, out[4].half[0]);
    try std.testing.expectEqual(@as(u8, 0), out[3].gradient.radial.a);
    // Comet: a tail that is clear at the back, and a head the height of the particle.
    try std.testing.expectEqual(@as(u8, 0), out[5].color.a);
    try std.testing.expect(out[5].gradient == .horizontal);
    try near(12, out[6].half[0]);
    try near(210 + 48, out[6].at[0]);
    try near(100, out[6].at[1]);
}

test "built-ins are skipped by the layers and solids, counted, and kept in place by world" {
    const list = [_]Instance{
        instance(0, 0, 0, 8, 0),
        builtinInstance(.glow, 10, 1, 0),
        instance(Instance.no_region, 5, 5, 4, 0),
        builtinInstance(.disc, 10, 1, 0),
    };
    var diag: adapter.Diag = .{};
    var records: [4]gpu.ParticleInstance = undefined;
    const set = fakeSet(premultiplied);
    try std.testing.expectEqual(@as(usize, 1), adapter.particleInstances(&records, &list, set, &diag, .premultiplied_alpha));
    try std.testing.expectEqual(@as(u32, 2), diag.shapes);
    try std.testing.expectEqual(@as(u32, 1), diag.solids);
    var squares: [4]gpu.World = undefined;
    try std.testing.expectEqual(@as(usize, 1), adapter.solids(&squares, &list, .{}));

    var cmds: [8]gpu.World = undefined;
    const n = adapter.world(&cmds, &list, set, texture, .{});
    try std.testing.expectEqual(@as(usize, 1 + 2 + 1 + 1), n);
    try std.testing.expect(cmds[0] == .sprite);
    try std.testing.expect(cmds[1] == .shape and cmds[2] == .shape);
    try std.testing.expect(cmds[3] == .solid);
    try std.testing.expect(cmds[4] == .shape);
    // A glow needs room for both of its shapes, or it is left out whole.
    try std.testing.expectEqual(@as(usize, 1), adapter.world(cmds[0..2], &list, set, texture, .{}));
    var few: [1]gpu.Shape = undefined;
    try std.testing.expectEqual(@as(usize, 0), adapter.shapes(&few, list[1..2], .{}));
}

test "a built-in's additive blend and straight colour reach the shape" {
    var i = builtinInstance(.disc, 10, 1, 0);
    i.blend = .additive;
    i.color = .{ 1, 0.5, 0, 0.5 };
    var out: [2]gpu.Shape = undefined;
    try std.testing.expectEqual(@as(usize, 1), adapter.shapes(&out, &[_]Instance{i}, .{}));
    try std.testing.expect(out[0].additive);
    try std.testing.expectEqual(@as(u8, 255), out[0].color.r);
    try std.testing.expectEqual(@as(u8, 128), out[0].color.g);
    try std.testing.expectEqual(@as(u8, 128), out[0].color.a);
    // No size, no shape.
    i.size = 0;
    try std.testing.expectEqual(@as(usize, 0), adapter.shapes(&out, &[_]Instance{i}, .{}));
}

test "the height scale reaches the particle record and the world sprite" {
    const set = fakeSet(premultiplied);
    var i = instance(1, 10, 20, 8, 0);
    i.scale_y = 0.5;
    var rec: [1]gpu.ParticleInstance = undefined;
    try std.testing.expectEqual(@as(usize, 1), adapter.particleInstances(&rec, &[_]Instance{i}, set, null, .premultiplied_alpha));
    try near(1, rec[0].scale);
    try near(0.5, rec[0].scale_y);
    var cmd: [1]gpu.World = undefined;
    try std.testing.expectEqual(@as(usize, 1), adapter.world(&cmd, &[_]Instance{i}, set, texture, .{}));
    // Region 1 is a 2x2 tile: scaled by 1 across and 0.5 down.
    try near(2, cmd[0].sprite.dst.w);
    try near(1, cmd[0].sprite.dst.h);
}

test "a flattened particle (height 0, negative or NaN) is skipped, never drawn as a full square" {
    const set = fakeSet(premultiplied);
    var flat = instance(1, 10, 20, 8, 0);
    var square = instance(1, 10, 20, 8, 0);
    square.scale_y = 1;
    var rec: [4]gpu.ParticleInstance = undefined;
    for ([_]f32{ 0, -0.5, std.math.nan(f32), std.math.inf(f32) }) |y| {
        flat.scale_y = y;
        const list = [_]Instance{ flat, square };
        try std.testing.expectEqual(@as(usize, 1), adapter.particleInstances(&rec, &list, set, null, .premultiplied_alpha));
        try std.testing.expectEqual(@as(f32, 0), rec[0].scale_y);
        const batches = [_]FakeBatch{.{ .node = 1, .instances = &list }};
        var out: [4]gpu.UiParticles = undefined;
        var scratch: [4]gpu.ParticleInstance = undefined;
        const sheet: gpu.SpriteSheet = .{ .texture = texture, .regions = @ptrFromInt(16), .region_count = 2 };
        const lists = adapter.uiParticles(&out, &scratch, &batches, set, sheet, null);
        try std.testing.expectEqual(@as(usize, 1), lists.len);
        try std.testing.expectEqual(@as(usize, 1), lists[0].instances.len);
    }
}

test "a solid square keeps its height from scale_y" {
    var i = instance(Instance.no_region, 10, 20, 8, 0);
    i.scale_y = 0.25;
    var out: [1]gpu.World = undefined;
    try std.testing.expectEqual(@as(usize, 1), adapter.solids(&out, &[_]Instance{i}, .{ .scale = 2 }));
    try near(16, out[0].solid.dst.w);
    try near(4, out[0].solid.dst.h);
    try near(40 - 2, out[0].solid.dst.y);
}
