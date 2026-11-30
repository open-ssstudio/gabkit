//! Perceptual comparison of two screenshots: the pure part of `shot-diff` (the CLI is `shot-diff.zig`).
//!
//! A pixel counts as changed when its CIE76 colour difference (Delta E in CIELAB, D65, from sRGB) exceeds
//! `Options.threshold`; a shot passes when at most `Options.max_pixels` pixels changed. Delta E 1 is roughly the
//! smallest difference a viewer can see side by side, so rounding noise of a few 8-bit levels stays below the default.
const std = @import("std");

pub const Rgba = [4]u8;

pub const Options = struct {
    /// Per-pixel Delta E above which a pixel counts as changed.
    threshold: f32 = 2.5,
    /// Changed pixels a shot may have and still pass (a noise budget, not a tolerance for real change).
    max_pixels: u64 = 16,
};

pub const Result = struct {
    pixels: u64,
    /// Pixels whose Delta E exceeds the threshold.
    changed: u64,
    /// Pixels that differ at all, however little.
    different: u64,
    max_delta: f32,
    mean_delta: f32,

    pub fn passes(result: Result, options: Options) bool {
        return result.changed <= options.max_pixels;
    }
};

const srgb_to_linear: [256]f32 = blk: {
    @setEvalBranchQuota(100_000);
    var table: [256]f32 = undefined;
    for (&table, 0..) |*entry, i| {
        const c: f64 = @as(f64, @floatFromInt(i)) / 255.0;
        entry.* = @floatCast(if (c <= 0.04045) c / 12.92 else std.math.pow(f64, (c + 0.055) / 1.055, 2.4));
    }
    break :blk table;
};

const Lab = [3]f32;

fn labF(t: f32) f32 {
    return if (t > 0.008856) std.math.cbrt(t) else 7.787 * t + 16.0 / 116.0;
}

/// Alpha is composited over black, so a transparent pixel equals an opaque black one.
fn toLab(px: Rgba) Lab {
    const a: f32 = @as(f32, @floatFromInt(px[3])) / 255.0;
    const r = srgb_to_linear[px[0]] * a;
    const g = srgb_to_linear[px[1]] * a;
    const b = srgb_to_linear[px[2]] * a;
    const x = (0.4124564 * r + 0.3575761 * g + 0.1804375 * b) / 0.95047;
    const y = 0.2126729 * r + 0.7151522 * g + 0.0721750 * b;
    const z = (0.0193339 * r + 0.1191920 * g + 0.9503041 * b) / 1.08883;
    const fx = labF(x);
    const fy = labF(y);
    const fz = labF(z);
    return .{ 116.0 * fy - 16.0, 500.0 * (fx - fy), 200.0 * (fy - fz) };
}

/// CIE76 Delta E between two pixels.
pub fn delta(a: Rgba, b: Rgba) f32 {
    if (std.mem.eql(u8, &a, &b)) return 0;
    const la = toLab(a);
    const lb = toLab(b);
    const dl = la[0] - lb[0];
    const da = la[1] - lb[1];
    const db = la[2] - lb[2];
    return @sqrt(dl * dl + da * da + db * db);
}

pub const highlight: Rgba = .{ 255, 40, 90, 255 };

/// Compares two same-size images. With `diff` (same length) it receives `current` dimmed to a quarter with every
/// changed pixel painted `highlight`.
pub fn compare(approved: []const Rgba, current: []const Rgba, options: Options, diff: ?[]Rgba) Result {
    std.debug.assert(approved.len == current.len);
    if (diff) |d| std.debug.assert(d.len == current.len);
    var changed: u64 = 0;
    var different: u64 = 0;
    var max_delta: f32 = 0;
    var sum: f64 = 0;
    for (approved, current, 0..) |a, c, i| {
        const d = delta(a, c);
        if (d > 0) {
            different += 1;
            sum += d;
            max_delta = @max(max_delta, d);
        }
        const over = d > options.threshold;
        if (over) changed += 1;
        if (diff) |out| out[i] = if (over) highlight else .{ c[0] / 4, c[1] / 4, c[2] / 4, 255 };
    }
    return .{
        .pixels = approved.len,
        .changed = changed,
        .different = different,
        .max_delta = max_delta,
        .mean_delta = if (approved.len == 0) 0 else @floatCast(sum / @as(f64, @floatFromInt(approved.len))),
    };
}

pub const Image = struct {
    width: u32,
    height: u32,
    pixels: []Rgba,
};

/// Box filter by `factor` per axis (partial boxes at the right and bottom edges average what they cover).
/// Averaging happens on the stored sRGB bytes: a reduced shot only has to be stable, not photometrically exact.
pub fn reduce(a: std.mem.Allocator, width: u32, height: u32, pixels: []const Rgba, factor: u32) !Image {
    std.debug.assert(factor >= 1 and pixels.len == @as(usize, width) * height);
    const out_w = (width + factor - 1) / factor;
    const out_h = (height + factor - 1) / factor;
    const out = try a.alloc(Rgba, @as(usize, out_w) * out_h);
    errdefer a.free(out);
    for (0..out_h) |oy| {
        for (0..out_w) |ox| {
            var sum: [4]u32 = .{ 0, 0, 0, 0 };
            var count: u32 = 0;
            const y0: u32 = @intCast(oy * factor);
            const x0: u32 = @intCast(ox * factor);
            var y = y0;
            while (y < @min(y0 + factor, height)) : (y += 1) {
                var x = x0;
                while (x < @min(x0 + factor, width)) : (x += 1) {
                    const px = pixels[@as(usize, y) * width + x];
                    for (0..4) |k| sum[k] += px[k];
                    count += 1;
                }
            }
            var px: Rgba = undefined;
            for (0..4) |k| px[k] = @intCast((sum[k] + count / 2) / count);
            out[oy * out_w + ox] = px;
        }
    }
    return .{ .width = out_w, .height = out_h, .pixels = out };
}

const testing = std.testing;

fn flat(a: std.mem.Allocator, n: usize, px: Rgba) ![]Rgba {
    const out = try a.alloc(Rgba, n);
    @memset(out, px);
    return out;
}

test "identical images pass with nothing different" {
    const a = try flat(testing.allocator, 64 * 64, .{ 90, 120, 200, 255 });
    defer testing.allocator.free(a);
    const r = compare(a, a, .{ .max_pixels = 0 }, null);
    try testing.expectEqual(@as(u64, 0), r.changed);
    try testing.expectEqual(@as(u64, 0), r.different);
    try testing.expectEqual(@as(f32, 0), r.max_delta);
    try testing.expect(r.passes(.{ .max_pixels = 0 }));
}

test "rounding noise stays under the threshold and passes with no budget" {
    const a = try flat(testing.allocator, 64 * 64, .{ 128, 128, 128, 255 });
    defer testing.allocator.free(a);
    const b = try testing.allocator.dupe(Rgba, a);
    defer testing.allocator.free(b);
    // Every pixel off by up to 1 level per channel, in a fixed pseudo-random pattern.
    var state: u32 = 12345;
    for (b) |*px| {
        for (px[0..3]) |*c| {
            state = state *% 1664525 +% 1013904223;
            const step: i32 = @as(i32, @intCast((state >> 24) % 3)) - 1;
            c.* = @intCast(std.math.clamp(@as(i32, c.*) + step, 0, 255));
        }
    }
    const r = compare(a, b, .{ .max_pixels = 0 }, null);
    try testing.expect(r.different > 1000);
    try testing.expect(r.max_delta < 2.5);
    try testing.expectEqual(@as(u64, 0), r.changed);
    try testing.expect(r.passes(.{ .max_pixels = 0 }));
}

test "a real change fails and the diff image marks exactly the changed pixels" {
    const w = 64;
    const a = try flat(testing.allocator, w * w, .{ 40, 40, 60, 255 });
    defer testing.allocator.free(a);
    const b = try testing.allocator.dupe(Rgba, a);
    defer testing.allocator.free(b);
    for (10..20) |y| for (10..20) |x| {
        b[y * w + x] = .{ 200, 60, 60, 255 };
    };
    const diff = try testing.allocator.alloc(Rgba, w * w);
    defer testing.allocator.free(diff);
    const r = compare(a, b, .{}, diff);
    try testing.expectEqual(@as(u64, 100), r.changed);
    try testing.expect(r.max_delta > 20);
    try testing.expect(!r.passes(.{}));
    try testing.expectEqual(highlight, diff[15 * w + 15]);
    try testing.expectEqual(Rgba{ 10, 10, 15, 255 }, diff[0]);
}

test "a small difference inside the pixel budget passes, past it fails" {
    const a = try flat(testing.allocator, 32 * 32, .{ 0, 0, 0, 255 });
    defer testing.allocator.free(a);
    const b = try testing.allocator.dupe(Rgba, a);
    defer testing.allocator.free(b);
    for (b[0..5]) |*px| px.* = .{ 255, 255, 255, 255 };
    try testing.expect(compare(a, b, .{ .max_pixels = 5 }, null).passes(.{ .max_pixels = 5 }));
    try testing.expect(!compare(a, b, .{ .max_pixels = 4 }, null).passes(.{ .max_pixels = 4 }));
}

test "transparent pixels compare as black" {
    try testing.expectEqual(@as(f32, 0), delta(.{ 200, 10, 10, 0 }, .{ 0, 0, 0, 255 }));
    try testing.expect(delta(.{ 200, 10, 10, 255 }, .{ 0, 0, 0, 255 }) > 30);
}

test "reduce averages boxes and keeps partial edge boxes" {
    var px = [_]Rgba{
        .{ 0, 0, 0, 255 },   .{ 100, 0, 0, 255 }, .{ 255, 255, 255, 255 },
        .{ 100, 0, 0, 255 }, .{ 200, 0, 0, 255 }, .{ 255, 255, 255, 255 },
    };
    const out = try reduce(testing.allocator, 3, 2, &px, 2);
    defer testing.allocator.free(out.pixels);
    try testing.expectEqual(@as(u32, 2), out.width);
    try testing.expectEqual(@as(u32, 1), out.height);
    try testing.expectEqual(Rgba{ 100, 0, 0, 255 }, out.pixels[0]);
    try testing.expectEqual(Rgba{ 255, 255, 255, 255 }, out.pixels[1]);
}
