//! Soft masks (docs/host.md "Soft masks"): the per-frame table the mask fragment shaders read, and its CPU twin.
//!
//! The UI emits `draw.MaskEntry` values in the mask node's destination space. Each frame the drawer resolves one into a
//! `Level`: the inverse of (the node's paint pose after its emit affine), so the fragment shader can take a device pixel
//! straight to mask space, plus the piecewise map from there to texels. `uv` below is that shader's math in Zig.
const std = @import("std");
const host = @import("../../root.zig");
const draw = host.ui.draw;
const sdl = host.sdl;
const batch = @import("batch.zig");

/// One mask of a run, std140 (six vec4s). `shaders/mask.glsl` `MaskLevel` is its twin.
pub const Level = extern struct {
    /// u = x[0] * px + x[1] * py + x[2] in mask space; w is the mask node's alpha.
    row0: [4]f32,
    /// v likewise; w is the flags.
    row1: [4]f32,
    /// Mask-space knots, then the texture coordinate at each knot.
    kx: [4]f32,
    ky: [4]f32,
    ux: [4]f32,
    uy: [4]f32,

    pub const invert: f32 = 1;
    pub const textured: f32 = 2;
    pub const array: f32 = 4;

    pub fn flags(l: Level) u32 {
        return @intFromFloat(l.row1[3] + 0.5);
    }
};

/// The fragment uniform of a masked run (set 3, binding 0).
pub const Uniform = extern struct {
    /// x, y: target pixels per fragment pixel (a virtual target below scale 1 differs); z: levels in use.
    head: [4]f32,
    level: [draw.max_mask_depth]Level,
};

/// A resolved mask: its level, and the texture it samples (null for a rectangle mask).
pub const Resolved = struct {
    level: Level,
    texture: ?*sdl.SDL_GPUTexture = null,
};

const inside_nothing = 1e30;

/// `pose` is the mask node's paint entry (null for none). `texture` is the entry's sprite (null for a rectangle).
pub fn resolve(entry: draw.MaskEntry, texture: ?batch.Texture, pose: ?draw.PaintEntry) Resolved {
    const a: draw.Affine = entry.affine orelse .{ .xx = 1, .xy = 0, .yx = 0, .yy = 1, .dx = 0, .dy = 0 };
    var m = [6]f32{ a.xx, a.xy, a.dx, a.yx, a.yy, a.dy };
    if (pose) |s| {
        // pixel = S(A(dest)).
        m = .{
            s.x[0] * a.xx + s.x[1] * a.yx, s.x[0] * a.xy + s.x[1] * a.yy, s.x[0] * a.dx + s.x[1] * a.dy + s.x[2],
            s.y[0] * a.xx + s.y[1] * a.yx, s.y[0] * a.xy + s.y[1] * a.yy, s.y[0] * a.dx + s.y[1] * a.dy + s.y[2],
        };
    }
    var flag: f32 = if (entry.invert) Level.invert else 0;
    var level: Level = .{
        .row0 = .{ 0, 0, inside_nothing, entry.alpha },
        .row1 = .{ 0, 0, 0, 0 },
        .kx = entry.edges[0],
        .ky = entry.edges[1],
        .ux = @splat(0),
        .uy = @splat(0),
    };
    const det = m[0] * m[4] - m[1] * m[3];
    // A degenerate pose collapses the mask to nothing: everything is outside it.
    if (@abs(det) > 1e-12) {
        level.row0 = .{ m[4] / det, -m[1] / det, (m[1] * m[5] - m[2] * m[4]) / det, entry.alpha };
        level.row1 = .{ -m[3] / det, m[0] / det, (m[2] * m[3] - m[0] * m[5]) / det, 0 };
    }
    var handle: ?*sdl.SDL_GPUTexture = null;
    if (texture) |t| {
        const iw = 1 / @as(f32, @floatFromInt(t.width));
        const ih = 1 / @as(f32, @floatFromInt(t.height));
        for (0..4) |k| {
            level.ux[k] = entry.texels[0][k] * iw;
            level.uy[k] = entry.texels[1][k] * ih;
        }
        flag += Level.textured + (if (t.layers != 0) Level.array else 0);
        handle = t.handle;
    }
    level.row1[3] = flag;
    return .{ .level = level, .texture = handle };
}

fn knot(k: [4]f32, u: [4]f32, p: f32) f32 {
    const seg: usize = if (p < k[1]) 0 else if (p < k[2]) 1 else 2;
    const t = std.math.clamp((p - k[seg]) / @max(k[seg + 1] - k[seg], 1e-6), 0, 1);
    return u[seg] + (u[seg + 1] - u[seg]) * t;
}

/// The position of a device pixel in mask space.
pub fn local(l: Level, px: f32, py: f32) [2]f32 {
    return .{
        l.row0[0] * px + l.row0[1] * py + l.row0[2],
        l.row1[0] * px + l.row1[1] * py + l.row1[2],
    };
}

/// The texture coordinate of a device pixel, or null outside the mask's rectangle.
pub fn uv(l: Level, px: f32, py: f32) ?[2]f32 {
    const p = local(l, px, py);
    if (p[0] < l.kx[0] or p[0] > l.kx[3] or p[1] < l.ky[0] or p[1] > l.ky[3]) return null;
    return .{ knot(l.kx, l.ux, p[0]), knot(l.ky, l.uy, p[1]) };
}

/// Coverage for a device pixel given the mask texture's alpha there (the shader's `maskCoverage`).
pub fn coverage(l: Level, px: f32, py: f32, shape_alpha: f32) f32 {
    const inverted = l.flags() & 1 != 0;
    const a: f32 = if (uv(l, px, py) != null) l.row0[3] * (if (l.flags() & 2 != 0) shape_alpha else 1) else 0;
    return if (inverted) 1 - a else a;
}

fn testTexture(w: u32, h: u32) batch.Texture {
    return .{ .handle = @ptrFromInt(1), .width = w, .height = h };
}

fn expectUv(expected: [2]f32, actual: ?[2]f32) !void {
    try std.testing.expectApproxEqAbs(expected[0], actual.?[0], 1e-5);
    try std.testing.expectApproxEqAbs(expected[1], actual.?[1], 1e-5);
}

test "a sprite mask maps its rectangle linearly onto its texels" {
    const entry: draw.MaskEntry = .{
        .texture = 0,
        .edges = .{ .{ 10, 10, 50, 50 }, .{ 20, 20, 40, 40 } },
        .texels = .{ .{ 8, 8, 24, 24 }, .{ 0, 0, 16, 16 } },
    };
    const r = resolve(entry, testTexture(32, 16), null);
    try expectUv(.{ 0.25, 0 }, uv(r.level, 10, 20));
    try expectUv(.{ 0.5, 0.5 }, uv(r.level, 30, 30));
    try expectUv(.{ 0.75, 1 }, uv(r.level, 50, 40));
    try std.testing.expect(uv(r.level, 9, 30) == null);
    try std.testing.expect(uv(r.level, 30, 41) == null);
    try std.testing.expectEqual(Level.textured, @as(f32, @floatFromInt(r.level.flags())));
}

test "a nine-slice mask keeps its borders at their device width and stretches the middle" {
    // A 40 x 40 destination over a 16 x 16 texture with 4 texel borders drawn 8 px wide.
    const entry: draw.MaskEntry = .{
        .texture = 0,
        .edges = .{ .{ 0, 8, 32, 40 }, .{ 0, 8, 32, 40 } },
        .texels = .{ .{ 0, 4, 12, 16 }, .{ 0, 4, 12, 16 } },
    };
    const r = resolve(entry, testTexture(16, 16), null);
    try expectUv(.{ 2.0 / 16.0, 2.0 / 16.0 }, uv(r.level, 4, 4));
    try expectUv(.{ 0.5, 0.5 }, uv(r.level, 20, 20));
    try expectUv(.{ 14.0 / 16.0, 14.0 / 16.0 }, uv(r.level, 36, 36));
    // The middle spans 8 to 32: its centre is the texture's centre, its quarter point a quarter of the way in.
    try expectUv(.{ (4.0 + 2.0) / 16.0, 0.5 }, uv(r.level, 14, 20));
}

test "a rotated and scaled mask takes device pixels back into its own space" {
    // Rotate 90 degrees (x -> y), scale 2, translate (100, 50): dest (x, y) -> (100 - 2y, 50 + 2x).
    const affine: draw.Affine = .{ .xx = 0, .xy = -2, .yx = 2, .yy = 0, .dx = 100, .dy = 50 };
    const entry: draw.MaskEntry = .{
        .texture = 0,
        .edges = .{ .{ 0, 0, 10, 10 }, .{ 0, 0, 10, 10 } },
        .texels = .{ .{ 0, 0, 8, 8 }, .{ 0, 0, 8, 8 } },
        .affine = affine,
    };
    const r = resolve(entry, testTexture(8, 8), null);
    // Dest (5, 2) -> device (96, 60).
    try expectUv(.{ 0.5, 0.2 }, uv(r.level, 96, 60));
    try std.testing.expect(uv(r.level, 120, 60) == null);
}

test "a paint pose moves the mask without a new entry" {
    const entry: draw.MaskEntry = .{ .edges = .{ .{ 0, 0, 10, 10 }, .{ 0, 0, 10, 10 } }, .slot = 1 };
    const rest = resolve(entry, null, null);
    try std.testing.expect(uv(rest.level, 5, 5) != null);
    try std.testing.expect(uv(rest.level, 25, 5) == null);
    // The slot moves it 20 px right and scales it by 2: dest (5, 5) -> device (30, 10).
    const pose: draw.PaintEntry = .{ .x = .{ 2, 0, 20, 1 }, .y = .{ 0, 2, 0, 0 } };
    const moved = resolve(entry, null, pose);
    try std.testing.expect(uv(moved.level, 5, 5) == null);
    try std.testing.expect(uv(moved.level, 30, 10) != null);
    try std.testing.expect(uv(moved.level, 41, 10) == null);
}

test "invert flips coverage and a degenerate pose hides everything" {
    const entry: draw.MaskEntry = .{ .edges = .{ .{ 0, 0, 10, 10 }, .{ 0, 0, 10, 10 } }, .invert = true };
    const r = resolve(entry, null, null);
    try std.testing.expectEqual(@as(f32, 0), coverage(r.level, 5, 5, 1));
    try std.testing.expectEqual(@as(f32, 1), coverage(r.level, 50, 5, 1));
    const flat: draw.PaintEntry = .{ .x = .{ 0, 0, 0, 1 }, .y = .{ 0, 0, 0, 0 } };
    const gone = resolve(entry, null, flat);
    try std.testing.expectEqual(@as(f32, 1), coverage(gone.level, 5, 5, 1));
}
