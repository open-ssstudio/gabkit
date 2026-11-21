const std = @import("std");
const host = @import("../root.zig");
const adapter = host.particles;
const gpu = host.gpu;

// The adapter reads instances structurally; this is the shape of `particles.Instance` (the preview tool, which builds
// against the real module, fails to compile if the two drift apart).
const Blend = enum { alpha, premultiplied, additive };
const Instance = struct {
    x: f32,
    y: f32,
    size: f32,
    rotation: f32,
    color: [4]f32,
    region: u16,
    blend: Blend,
    layer: i8,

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
