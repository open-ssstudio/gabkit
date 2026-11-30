//! Perceptual comparison of two screenshots: the pure part of `shot-diff` (the CLI is `shot-diff.zig`).
//!
//! A pixel counts as changed when its CIE76 colour difference (Delta E in CIELAB, D65, from sRGB) exceeds the
//! effective threshold; a shot passes when at most the effective budget of pixels changed. Delta E 1 is roughly the
//! smallest difference a viewer can see side by side.
//!
//! `Options.threshold` and `Options.max_pixels` are stated for the FULL-RESOLUTION shot. When the shots were reduced
//! by `Options.downscale` before comparing, a change keeps only a share of its contrast in the box average (a 1 px
//! line keeps 1/downscale of it), so the threshold shrinks with the factor (floor `min_threshold`) and the pixel
//! budget counts full-resolution pixels: it becomes `max_pixels / downscale^2` reduced pixels, rounded down.
const std = @import("std");

pub const Rgba = [4]u8;

/// The effective threshold never drops below this (or below `Options.threshold` itself when that is lower). It is not
/// a noise guard: one 8-bit step of one channel can already be about Delta E 1.15, and a gate with budget 0 (the
/// default; unchanged renders are byte-identical) has no noise to guard against. The floor only stops a large
/// `downscale` from shrinking the threshold toward zero.
pub const min_threshold: f32 = 0.5;

pub const Options = struct {
    /// Per-pixel Delta E (full-resolution terms) above which a pixel counts as changed.
    threshold: f32 = 2.5,
    /// Full-resolution pixels a shot may have changed and still pass. Zero by default: unchanged renders on one
    /// renderer are byte-identical, so noise needs no budget.
    max_pixels: u64 = 0,
    /// The factor both shots were reduced by before the comparison (1 when they were not).
    downscale: u32 = 1,

    /// The Delta E a reduced pixel must exceed: the threshold divided by the downscale factor, floored.
    pub fn effectiveThreshold(options: Options) f32 {
        const scaled = options.threshold / @as(f32, @floatFromInt(@max(options.downscale, 1)));
        return @max(scaled, @min(options.threshold, min_threshold));
    }

    /// Changed (reduced) pixels allowed: `max_pixels` in full-resolution pixels over the area of one reduced pixel.
    pub fn effectiveBudget(options: Options) u64 {
        const d: u64 = @max(options.downscale, 1);
        return options.max_pixels / (d * d);
    }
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
        return result.changed <= options.effectiveBudget();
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
    const limit = options.effectiveThreshold();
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
        const over = d > limit;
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

pub const ReduceError = error{ InvalidFactor, OutOfMemory };

/// Box filter by `factor` per axis (partial boxes at the right and bottom edges average what they cover).
/// Averaging happens on the stored sRGB bytes: a reduced shot only has to be stable, not photometrically exact.
/// A factor of zero or above the larger side is `InvalidFactor`.
pub fn reduce(a: std.mem.Allocator, width: u32, height: u32, pixels: []const Rgba, factor: u32) ReduceError!Image {
    if (factor == 0 or factor > @max(width, height)) return error.InvalidFactor;
    std.debug.assert(pixels.len == @as(usize, width) * height);
    const out_w: u32 = @intCast((@as(u64, width) + factor - 1) / factor);
    const out_h: u32 = @intCast((@as(u64, height) + factor - 1) / factor);
    const out = try a.alloc(Rgba, @as(usize, out_w) * out_h);
    errdefer a.free(out);
    for (0..out_h) |oy| {
        for (0..out_w) |ox| {
            var sum: [4]u64 = .{ 0, 0, 0, 0 };
            var count: u64 = 0;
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

/// Whether `shot-diff clean` may delete `path`: a relative or absolute path whose components never include `..` and whose
/// last two components are `shots/current` or `shots/diff` (the gate's own directories under the install prefix).
pub fn cleanPathAllowed(path: []const u8) bool {
    if (path.len == 0) return false;
    var last: [2][]const u8 = .{ "", "" };
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
        last = .{ last[1], part };
    }
    return std.mem.eql(u8, last[0], "shots") and (std.mem.eql(u8, last[1], "current") or std.mem.eql(u8, last[1], "diff"));
}

test "clean deletes only the gate's shots directories and refuses traversal" {
    try testing.expect(cleanPathAllowed("zig-out/shots/current"));
    try testing.expect(cleanPathAllowed("zig-out/shots/diff"));
    try testing.expect(cleanPathAllowed("/home/me/proj/zig-out/shots/current"));
    try testing.expect(!cleanPathAllowed("zig-out/shots/current/../../../keep"));
    try testing.expect(!cleanPathAllowed("zig-out/shots/../.."));
    try testing.expect(!cleanPathAllowed("../shots/current"));
    try testing.expect(!cleanPathAllowed("zig-out/shots/current/post-low"));
    try testing.expect(!cleanPathAllowed("zig-out/shots"));
    try testing.expect(!cleanPathAllowed("zig-out/keep"));
    try testing.expect(!cleanPathAllowed(""));
    try testing.expect(!cleanPathAllowed("/"));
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

test "reduce rejects a factor above the larger side or zero" {
    var px: [6]Rgba = @splat(.{ 1, 2, 3, 255 });
    try testing.expectError(error.InvalidFactor, reduce(testing.allocator, 3, 2, &px, 4));
    try testing.expectError(error.InvalidFactor, reduce(testing.allocator, 3, 2, &px, 0));
    const whole = try reduce(testing.allocator, 3, 2, &px, 3);
    defer testing.allocator.free(whole.pixels);
    try testing.expectEqual(@as(usize, 1), whole.pixels.len);
}

test "the effective threshold and budget follow the downscale factor" {
    const full: Options = .{};
    try testing.expectEqual(@as(f32, 2.5), full.effectiveThreshold());
    try testing.expectEqual(@as(u64, 0), full.effectiveBudget());
    try testing.expectEqual(@as(f32, 2.5 / 3.0), (Options{ .downscale = 3 }).effectiveThreshold());
    try testing.expectEqual(min_threshold, (Options{ .downscale = 6 }).effectiveThreshold());
    // A threshold already under the floor is kept as given.
    try testing.expectEqual(@as(f32, 0.2), (Options{ .threshold = 0.2, .downscale = 6 }).effectiveThreshold());
    // The budget is in full-resolution pixels, rounded down to whole reduced pixels.
    try testing.expectEqual(@as(u64, 2), (Options{ .max_pixels = 80, .downscale = 6 }).effectiveBudget());
    try testing.expectEqual(@as(u64, 0), (Options{ .max_pixels = 35, .downscale = 6 }).effectiveBudget());
    try testing.expectEqual(@as(u64, 9), (Options{ .max_pixels = 81, .downscale = 3 }).effectiveBudget());
}

const bg: Rgba = .{ 20, 20, 30, 255 };
const side = 600;

/// A dark `side` x `side` shot with a few bright elements, like a game screen.
fn scene(a: std.mem.Allocator) ![]Rgba {
    const px = try flat(a, side * side, bg);
    for (100..140) |y| for (300..360) |x| {
        px[y * side + x] = .{ 230, 200, 80, 255 };
    };
    return px;
}

/// Reduces both shots by `factor`, compares them with the defaults and reports whether the pair passes.
fn passesReduced(approved: []const Rgba, current: []const Rgba, factor: u32) !bool {
    const a = try reduce(testing.allocator, side, side, approved, factor);
    defer testing.allocator.free(a.pixels);
    const c = try reduce(testing.allocator, side, side, current, factor);
    defer testing.allocator.free(c.pixels);
    const options: Options = .{ .downscale = factor };
    return compare(a.pixels, c.pixels, options, null).passes(options);
}

fn expectCaught(edit: *const fn ([]Rgba) void) !void {
    const approved = try scene(testing.allocator);
    defer testing.allocator.free(approved);
    const current = try testing.allocator.dupe(Rgba, approved);
    defer testing.allocator.free(current);
    edit(current);
    for ([_]u32{ 1, 3, 6 }) |factor| {
        if (try passesReduced(approved, current, factor)) {
            std.debug.print("edit slipped through at downscale {d}\n", .{factor});
            return error.TestExpectedEqual;
        }
    }
}

fn line90(px: []Rgba) void {
    for (200..290) |x| px[(251) * side + x] = .{ 200, 200, 200, 255 };
}
fn block24(px: []Rgba) void {
    for (401..425) |y| for (211..235) |x| {
        px[y * side + x] = .{ 200, 60, 60, 255 };
    };
}
fn erase20(px: []Rgba) void {
    for (110..130) |y| for (310..330) |x| {
        px[y * side + x] = bg;
    };
}
fn goldShiftLine(px: []Rgba) void {
    for (300..390) |x| px[(401) * side + x] = .{ 230, 200, 80, 255 };
}

test "defaults catch a 1 px line, a 24 px block and an erased 20 px element at downscale 1, 3 and 6" {
    try expectCaught(&line90);
    try expectCaught(&block24);
    try expectCaught(&erase20);
}

test "defaults catch a gold tint shift of delta E 12.5 on a 1 px line" {
    const base: Rgba = .{ 230, 200, 80, 255 };
    // Find the shifted gold: one blue step at a time until the Delta E is just over 12.5.
    var shifted = base;
    while (delta(base, shifted) < 12.5) shifted[2] -= 1;
    try testing.expect(delta(base, shifted) < 13.5);
    const approved = try scene(testing.allocator);
    defer testing.allocator.free(approved);
    for (300..390) |x| approved[401 * side + x] = base;
    const current = try testing.allocator.dupe(Rgba, approved);
    defer testing.allocator.free(current);
    for (300..390) |x| current[401 * side + x] = shifted;
    for ([_]u32{ 1, 3, 6 }) |factor| try testing.expect(!try passesReduced(approved, current, factor));
}

test "an unchanged shot passes at every downscale with the defaults" {
    const approved = try scene(testing.allocator);
    defer testing.allocator.free(approved);
    for ([_]u32{ 1, 3, 6 }) |factor| try testing.expect(try passesReduced(approved, approved, factor));
}

test "a full-resolution budget lets a speck through only when it fits" {
    const approved = try scene(testing.allocator);
    defer testing.allocator.free(approved);
    const current = try testing.allocator.dupe(Rgba, approved);
    defer testing.allocator.free(current);
    block24(current);
    const a = try reduce(testing.allocator, side, side, approved, 6);
    defer testing.allocator.free(a.pixels);
    const c = try reduce(testing.allocator, side, side, current, 6);
    defer testing.allocator.free(c.pixels);
    // A 24 x 24 block touches 16 to 25 reduced pixels at factor 6 (576 full-resolution pixels over 36).
    const changed = compare(a.pixels, c.pixels, .{ .downscale = 6 }, null).changed;
    try testing.expect(changed >= 16 and changed <= 25);
    try testing.expect(compare(a.pixels, c.pixels, .{ .downscale = 6, .max_pixels = 36 * 25 }, null).passes(.{ .downscale = 6, .max_pixels = 36 * 25 }));
    try testing.expect(!compare(a.pixels, c.pixels, .{ .downscale = 6, .max_pixels = 36 * 8 }, null).passes(.{ .downscale = 6, .max_pixels = 36 * 8 }));
}
