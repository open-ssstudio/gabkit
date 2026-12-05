//! 2D shapes (docs/host.md, "2D shapes"): pixel tests of every shape kind against a CPU reference, the batching rules
//! (one quad each, runs that merge, the opt-in) and the allocation rule, on a `HeadlessDrawer` where no GPU is needed.
//!
//! The reference is written from the shapes' geometry (exact distances to circles, segments and boxes, polar angles for arcs),
//! not from the shader: it gives each pixel centre the coverage `clamp(0.5 - distance)` the docs promise, or all or nothing at
//! the middle of its art pixel with `pixel`. The ellipse has no cheap exact distance, so it is compared with 16 x 16 samples.
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const sdl = host.sdl;
const draw = host.ui.draw;
const drawer_tests = @import("drawer.zig");

const Shape = gpu.Shape;
const Color = draw.Color;

const size = 128;
const Image = [size * size * 4]u8;
const black: Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };

fn rgba(r: u8, g: u8, b: u8, a: u8) Color {
    return .{ .r = r, .g = g, .b = b, .a = a };
}

// The reference.

fn hypot(x: f64, y: f64) f64 {
    return @sqrt(x * x + y * y);
}

fn clamp01(v: f64) f64 {
    return std.math.clamp(v, 0, 1);
}

/// The signed distance to a box of half size (hx, hy) with rounded corners, negative inside.
fn boxDistance(x: f64, y: f64, hx: f64, hy: f64, corner: f64) f64 {
    const qx = @abs(x) - hx + corner;
    const qy = @abs(y) - hy + corner;
    return hypot(@max(qx, 0), @max(qy, 0)) + @min(@max(qx, qy), 0) - corner;
}

/// How far `t` is from a dash that covers 0 to `on` in every `period`: negative inside the dash.
fn dashDistance(t: f64, on: f64, period: f64) f64 {
    const wrapped = t - period * @floor(t / period);
    const centre = wrapped - on * 0.5;
    const off = if (centre > period * 0.5) centre - period else centre;
    return @abs(off) - on * 0.5;
}

fn linePeriod(length: f64, on: f64, off: f64, round_caps: bool) ?f64 {
    if (!(length > on) or !(on + off > 0) or (on == 0 and !round_caps)) return null;
    const dashes = @max(2, @round((length - on) / (on + off)) + 1);
    const period = (length - on) / (dashes - 1);
    return if (period > on) period else null;
}

fn ringPeriod(mid: f64, on: f64, off: f64) ?f64 {
    const circle = std.math.tau * mid;
    const dashes = @max(1, @round(circle / (on + off)));
    const period = circle / dashes;
    return if (period > on) period else null;
}

fn wrapAngle(a: f64) f64 {
    var v = a;
    while (v > std.math.pi) v -= std.math.tau;
    while (v <= -std.math.pi) v += std.math.tau;
    return v;
}

/// The signed distance from (x, y) to the shape, smooth edges, in pixels. Not for ellipses.
fn distance(s: Shape, x: f64, y: f64) f64 {
    switch (s.kind) {
        .disc => {
            const rx = x - s.at[0];
            const ry = y - s.at[1];
            const r = s.half[0];
            var d = hypot(rx, ry) - r;
            if (s.stroke > 0 and s.stroke < r) {
                const stroke = s.stroke;
                d = @max(d, -d - stroke);
                if (s.dash) |dash| {
                    const mid = r - stroke * 0.5;
                    if (ringPeriod(mid, dash.on, dash.off)) |period|
                        d = @max(d, dashDistance(std.math.atan2(ry, rx) * mid - dash.shift, dash.on, period));
                }
            }
            return d;
        },
        .arc => {
            if (@abs(s.sweep) >= std.math.tau - 1e-4) {
                var ring = s;
                ring.kind = .disc;
                return distance(ring, x, y);
            }
            const rx = x - s.at[0];
            const ry = y - s.at[1];
            const r = s.half[0];
            const stroke = @min(s.stroke, r);
            const radius = hypot(rx, ry);
            const middle = s.start + s.sweep * 0.5;
            const half = @abs(s.sweep) * 0.5;
            const away = @abs(wrapAngle(std.math.atan2(ry, rx) - middle));
            var d = radius - r;
            d = @max(d, -d - stroke);
            // The distance to the wedge's side, a ray from the centre, however wide the wedge: folded so the middle points
            // along +y, the side leaves at (sin half, cos half) and the outside is on the side of (cos half, -sin half).
            const qx = radius * @sin(away);
            const qy = radius * @cos(away);
            const side_x = @sin(half);
            const side_y = @cos(half);
            const along = @max(qx * side_x + qy * side_y, 0);
            d = @max(d, hypot(qx - side_x * along, qy - side_y * along) * std.math.sign(qx * side_y - qy * side_x));
            if (s.round_caps) for ([_]f64{ -half, half }) |end| {
                const mid = r - stroke * 0.5;
                const ex = s.at[0] + mid * @cos(middle + end);
                const ey = s.at[1] + mid * @sin(middle + end);
                d = @min(d, hypot(x - ex, y - ey) - stroke * 0.5);
            };
            return d;
        },
        .line => {
            const dx: f64 = s.to[0] - s.at[0];
            const dy: f64 = s.to[1] - s.at[1];
            const length = hypot(dx, dy);
            if (length < 1e-6) return hypot(x - s.at[0], y - s.at[1]) - s.half[1];
            const ux = dx / length;
            const uy = dy / length;
            const u = (x - s.at[0]) * ux + (y - s.at[1]) * uy;
            const v = -(x - s.at[0]) * uy + (y - s.at[1]) * ux;
            const w = s.half[1];
            var d = if (s.round_caps)
                hypot(u - std.math.clamp(u, 0, length), v) - w
            else
                boxDistance(u - length * 0.5, v, length * 0.5, w, 0);
            if (s.stroke > 0 and s.stroke < w) d = @max(d, -d - s.stroke);
            if (s.dash) |dash| if (linePeriod(length, dash.on, dash.off, s.round_caps)) |period| {
                // The dashes are the boxes (or capsules) between k * period + shift and that plus `on`.
                const corner: f64 = if (s.round_caps) w else 0;
                var nearest: f64 = std.math.inf(f64);
                var k: f64 = -3;
                while (k < length / period + 3) : (k += 1) {
                    const centre = k * period + dash.shift + dash.on * 0.5;
                    nearest = @min(nearest, boxDistance(u - centre, v, dash.on * 0.5 + corner, w, corner));
                }
                d = @max(d, nearest);
            };
            return d;
        },
        .rect => {
            const c: f64 = @cos(s.rotation);
            const sn: f64 = @sin(s.rotation);
            const rx = x - s.at[0];
            const ry = y - s.at[1];
            const hx: f64 = s.half[0];
            const hy: f64 = s.half[1];
            var d = boxDistance(c * rx + sn * ry, -sn * rx + c * ry, hx, hy, std.math.clamp(s.corner, 0, @min(hx, hy)));
            if (s.stroke > 0 and s.stroke < @min(hx, hy)) d = @max(d, -d - s.stroke);
            return d;
        },
        .ellipse => unreachable,
    }
}

fn inEllipse(s: Shape, x: f64, y: f64) bool {
    const c: f64 = @cos(s.rotation);
    const sn: f64 = @sin(s.rotation);
    const rx = x - s.at[0];
    const ry = y - s.at[1];
    const lx = (c * rx + sn * ry) / s.half[0];
    const ly = (-sn * rx + c * ry) / s.half[1];
    return lx * lx + ly * ly <= 1;
}

fn centreOf(s: Shape) [2]f64 {
    if (s.kind == .line) return .{ (@as(f64, s.at[0]) + s.to[0]) * 0.5, (@as(f64, s.at[1]) + s.to[1]) * 0.5 };
    return .{ s.at[0], s.at[1] };
}

/// Where pixel mode puts the shape's centre: the middle of an art pixel, or on an axis where the shape is an even number of art
/// pixels across (and is not turned, or is a circle) the corner between two.
fn snapCentre(s: Shape, centre: [2]f64) [2]f64 {
    const art: f64 = s.pixel;
    var half: [2]f64 = undefined;
    var phi: f64 = 0;
    var any_turn = false;
    switch (s.kind) {
        .disc, .arc => {
            half = .{ s.half[0], s.half[0] };
            any_turn = true;
        },
        .line => {
            const length = hypot(@as(f64, s.to[0]) - s.at[0], @as(f64, s.to[1]) - s.at[1]);
            const cap: f64 = if (s.round_caps) s.half[1] else 0;
            if (length < 1e-6) {
                half = .{ s.half[1], s.half[1] };
                any_turn = true;
            } else {
                half = .{ length / 2 + cap, s.half[1] };
                phi = std.math.atan2(@as(f64, s.to[1]) - s.at[1], @as(f64, s.to[0]) - s.at[0]);
            }
        },
        .ellipse, .rect => {
            half = .{ s.half[0], s.half[1] };
            phi = s.rotation;
        },
    }
    // Only a quarter turn keeps the screen's axes the shape's axes.
    const quarter = @abs(@sin(2 * phi)) < 1e-4;
    if (quarter and @abs(@cos(phi)) < 0.5) half = .{ half[1], half[0] };
    var out: [2]f64 = undefined;
    for (&out, centre, half) |*o, c, h| {
        const even = @mod(@round(2 * h / art), 2) == 0;
        o.* = if ((any_turn or quarter) and even) @floor(c / art + 0.5) * art else (@floor(c / art) + 0.5) * art;
    }
    return out;
}

/// What a pixel shows of a shape: its coverage and where the shape's colour is read (the pixel centre, or the middle of its art
/// pixel with the shape moved to the middle of its own).
const Sample = struct { cover: f64, shape: Shape, x: f64, y: f64 };

/// The sample of the pixel whose centre is (x, y), or null where the answer is a tie the rasteriser may break either way.
fn coverage(s: Shape, x: f64, y: f64) ?Sample {
    if (s.pixel > 0) {
        const art: f64 = s.pixel;
        const centre = centreOf(s);
        const snapped = snapCentre(s, centre);
        const dx = snapped[0] - centre[0];
        const dy = snapped[1] - centre[1];
        var moved = s;
        moved.at = .{ @floatCast(s.at[0] + dx), @floatCast(s.at[1] + dy) };
        moved.to = .{ @floatCast(s.to[0] + dx), @floatCast(s.to[1] + dy) };
        // A pixel centre on the edge of two art pixels belongs to the one on the right or below (the shader's nudge).
        const qx = (@floor(x / art + 0.001) + 0.5) * art;
        const qy = (@floor(y / art + 0.001) + 0.5) * art;
        if (s.kind == .ellipse) return .{ .cover = if (inEllipse(moved, qx, qy)) 1 else 0, .shape = moved, .x = qx, .y = qy };
        const d = distance(moved, qx, qy);
        if (@abs(d) < 1e-3) return null;
        return .{ .cover = if (d < 0) 1 else 0, .shape = moved, .x = qx, .y = qy };
    }
    if (s.kind == .ellipse) {
        var inside: f64 = 0;
        for (0..16) |iy| for (0..16) |ix| {
            if (inEllipse(s, x - 0.5 + (@as(f64, @floatFromInt(ix)) + 0.5) / 16, y - 0.5 + (@as(f64, @floatFromInt(iy)) + 0.5) / 16)) inside += 1;
        };
        return .{ .cover = inside / 256, .shape = s, .x = x, .y = y };
    }
    return .{ .cover = clamp01(0.5 - distance(s, x, y)), .shape = s, .x = x, .y = y };
}

fn mix(a: f64, b: f64, t: f64) f64 {
    return a + (b - a) * t;
}

/// The colour of a pixel of `s` over `bg`, premultiplied-over (additive adds), without rounding.
fn expected(shape: Shape, bg: Color, px: f64, py: f64) ?[3]f64 {
    const sample = coverage(shape, px, py) orelse return null;
    const s = sample.shape;
    const cover = sample.cover;
    const x = sample.x;
    const y = sample.y;
    var rgb = [3]f64{ @floatFromInt(s.color.r), @floatFromInt(s.color.g), @floatFromInt(s.color.b) };
    var alpha: f64 = @floatFromInt(s.color.a);
    // Gradients on shapes that are not turned: t from the shape's box.
    const t: ?f64 = switch (s.gradient) {
        .none => null,
        .vertical, .horizontal => if (s.kind == .arc) null else switch (s.gradient) {
            .vertical => clamp01((y - (s.at[1] - s.half[1])) / (2 * s.half[1])),
            else => clamp01((x - (s.at[0] - s.half[0])) / (2 * s.half[0])),
        },
        .radial => clamp01(hypot((x - s.at[0]) / s.half[0], (y - s.at[1]) / s.half[1])),
    };
    if (t) |amount| {
        const end: Color = switch (s.gradient) {
            inline .vertical, .horizontal, .radial => |c| c,
            .none => unreachable,
        };
        rgb = .{ mix(rgb[0], @floatFromInt(end.r), amount), mix(rgb[1], @floatFromInt(end.g), amount), mix(rgb[2], @floatFromInt(end.b), amount) };
        alpha = mix(alpha, @floatFromInt(end.a), amount);
    }
    const a = alpha / 255 * cover;
    const back = [3]f64{ @floatFromInt(bg.r), @floatFromInt(bg.g), @floatFromInt(bg.b) };
    var out: [3]f64 = undefined;
    for (&out, rgb, back) |*o, c, b| o.* = c * a + (if (s.additive) b else b * (1 - a));
    return out;
}

// The GPU side.

const Fixture = struct {
    device: gpu.Device,
    drawer: gpu.Drawer,
    target: gpu.Offscreen,

    fn init(fixture: *Fixture) !void {
        fixture.device = try drawer_tests.materialDevice();
        errdefer {
            fixture.device.deinit();
            sdl.SDL_Quit();
        }
        fixture.drawer = try gpu.Drawer.init(std.testing.allocator, fixture.device, .{ .max_quads = 32 });
        errdefer fixture.drawer.deinit();
        try fixture.drawer.enableShapes();
        fixture.target = try gpu.Offscreen.init(fixture.device, size, size);
    }

    fn deinit(fixture: *Fixture) void {
        fixture.target.deinit();
        fixture.drawer.deinit();
        fixture.device.deinit();
        sdl.SDL_Quit();
    }

    fn render(fixture: *Fixture, shapes: []const Shape, clear: Color, out: *Image) !void {
        var world: [16]gpu.World = undefined;
        for (shapes, 0..) |s, i| world[i] = .{ .shape = s };
        _ = try fixture.drawer.render(fixture.target, .{ .clear = clear, .layers = &.{.{ .world = world[0..shapes.len] }} });
        try fixture.target.readRgba(out);
    }

    /// Draws `s` over `bg` and compares every pixel with the reference, within `tolerance` levels. Returns how many pixels
    /// the shape covers by a tenth or more, so a test can tell it drew something.
    fn expectMatches(fixture: *Fixture, s: Shape, bg: Color, label: []const u8, tolerance: f64) !usize {
        var got: Image = undefined;
        try fixture.render(&.{s}, bg, &got);
        var worst: f64 = 0;
        var covered: usize = 0;
        for (0..size) |y| for (0..size) |x| {
            const want = expected(s, bg, @as(f64, @floatFromInt(x)) + 0.5, @as(f64, @floatFromInt(y)) + 0.5) orelse continue;
            if (coverage(s, @as(f64, @floatFromInt(x)) + 0.5, @as(f64, @floatFromInt(y)) + 0.5).?.cover > 0.1) covered += 1;
            for (0..3) |c| {
                const off = @abs(@as(f64, @floatFromInt(got[(y * size + x) * 4 + c])) - want[c]);
                if (off > worst) {
                    worst = off;
                    if (off > tolerance) std.debug.print("shape pixel ({d},{d}) channel {d} ({s}): got {d}, reference {d:.1}\n", .{ x, y, c, label, got[(y * size + x) * 4 + c], want[c] });
                }
            }
            try std.testing.expectEqual(@as(u8, 255), got[(y * size + x) * 4 + 3]);
        };
        try std.testing.expect(worst <= tolerance);
        return covered;
    }

    fn expectDraws(fixture: *Fixture, s: Shape, label: []const u8) !void {
        const covered = try fixture.expectMatches(s, black, label, 3);
        // A blank frame would match a reference that covers nothing.
        try std.testing.expect(covered > 2);
    }
};

const white: Color = .white;
const gold = rgba(255, 200, 40, 255);

test "discs and rings match the reference at fractional positions, thin and thick" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    for ([_]struct { at: [2]f32, r: f32 }{
        .{ .at = .{ 64, 64 }, .r = 20 },
        .{ .at = .{ 50.3, 70.7 }, .r = 12.4 },
        .{ .at = .{ 30.5, 30.5 }, .r = 3.2 },
        .{ .at = .{ 90.25, 40.75 }, .r = 0.9 },
    }) |c| {
        try f.expectDraws(.disc(c.at, c.r, gold), "disc");
        for ([_]f32{ 0.7, 1, 2.5, 7 }) |stroke| try f.expectDraws(.ring(c.at, c.r, stroke, gold), "ring");
    }
    // A stroke wider than the radius is a disc.
    try f.expectDraws(.ring(.{ 64, 64 }, 10, 30, gold), "ring wider than its radius");
    // Translucent colour: coverage multiplies the alpha.
    try f.expectDraws(.disc(.{ 64.4, 63.6 }, 25, rgba(40, 200, 255, 100)), "translucent disc");
}

test "a stroke that reaches the middle fills the shape, with no seam" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var got: Image = undefined;
    // Pixel (64, 64) has its middle at 64.5, 64.5, where the two edges of the band would meet.
    var disc = Shape.ring(.{ 64.5, 64.5 }, 10, 10, white);
    var line = Shape.line(.{ 20.5, 64.5 }, .{ 100.5, 64.5 }, 6, white);
    line.stroke = 3;
    var oval = Shape.ellipse(.{ 64.5, 64.5 }, 30, 8, white);
    oval.stroke = 8;
    var box = Shape.rect(.{ .x = 44.5, .y = 54.5, .w = 40, .h = 20 }, 4, white);
    box.stroke = 10;
    for ([_]Shape{ disc, line, oval, box }) |s| {
        try f.render(&.{s}, black, &got);
        try std.testing.expect(got[(64 * size + 64) * 4] > 250);
        if (s.kind != .ellipse) try f.expectDraws(s, "filled by its stroke");
    }
    disc.stroke = 25;
    try f.render(&.{disc}, black, &got);
    try std.testing.expect(got[(64 * size + 64) * 4] > 250);
}

test "arcs match the reference: sweeps, directions, round ends" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const pi = std.math.pi;
    for ([_]struct { start: f32, sweep: f32 }{
        .{ .start = -pi / 2.0, .sweep = pi / 2.0 },
        .{ .start = 0.3, .sweep = 4.2 },
        .{ .start = 2, .sweep = -2.6 },
        .{ .start = -2.5, .sweep = 0.6 },
        .{ .start = 1, .sweep = 5.9 },
        .{ .start = pi, .sweep = pi },
    }) |c| {
        for ([_]f32{ 1.5, 6 }) |stroke| {
            var a = Shape.arc(.{ 63.5, 64.25 }, 40, stroke, c.start, c.sweep, gold);
            try f.expectDraws(a, "arc");
            a.round_caps = true;
            try f.expectDraws(a, "arc with round ends");
        }
    }
    // Almost a full turn is a ring with a hair of a gap, not a faded one.
    try f.expectDraws(.arc(.{ 64, 64 }, 30, 4, 0.7, std.math.tau - 0.005, gold), "nearly a full turn");
    var almost: Image = undefined;
    try f.render(&.{.arc(.{ 64, 64 }, 30, 4, 0.7, std.math.tau - 0.005, white)}, black, &almost);
    try std.testing.expect(almost[(46 * size + 42) * 4] > 250); // opposite the gap, in the middle of the band
    // A full turn is a ring.
    try f.expectDraws(.arc(.{ 64, 64 }, 30, 4, 0.7, std.math.tau, gold), "full turn");
    try f.expectDraws(.arc(.{ 64, 64 }, 30, 4, 0.7, -7, gold), "more than a full turn");
    // A thick arc is a sector.
    try f.expectDraws(.arc(.{ 64, 64 }, 30, 40, -2, 1.5, gold), "sector");
}

test "an arc ends cleanly: the middle is covered, the far side is not" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var got: Image = undefined;
    // Three quarters from the top, clockwise: the missing quarter is the upper left.
    try f.render(&.{.arc(.{ 64, 64 }, 40, 6, -std.math.pi / 2.0, 3 * std.math.pi / 2.0, white)}, black, &got);
    const at = struct {
        fn px(image: *const Image, x: usize, y: usize) u8 {
            return image[(y * size + x) * 4];
        }
    }.px;
    try std.testing.expect(at(&got, 64, 64 - 37) > 250); // top, where it starts
    try std.testing.expect(at(&got, 64 + 37, 64) > 250); // right
    try std.testing.expect(at(&got, 64, 64 + 37) > 250); // bottom
    try std.testing.expect(at(&got, 64 - 37, 64) > 250); // left, the end of the sweep
    try std.testing.expect(at(&got, 64 - 26, 64 - 26) < 5); // the missing quarter
    try std.testing.expect(at(&got, 64, 64) < 5); // the hole
}

test "lines and capsules match the reference at every angle and width" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    for ([_]struct { a: [2]f32, b: [2]f32 }{
        .{ .a = .{ 10, 20 }, .b = .{ 110, 20 } },
        .{ .a = .{ 20, 10.5 }, .b = .{ 20, 100.5 } },
        .{ .a = .{ 12.3, 15.8 }, .b = .{ 105.6, 98.2 } },
        .{ .a = .{ 100, 30 }, .b = .{ 25, 110 } },
        .{ .a = .{ 64, 64 }, .b = .{ 70, 66 } },
    }) |c| {
        for ([_]f32{ 0.5, 1, 3, 9.5 }) |width| {
            try f.expectDraws(.line(c.a, c.b, width, gold), "line");
            try f.expectDraws(.capsule(c.a, c.b, width * 0.5, gold), "capsule");
        }
    }
    // Capsule outline and line outline.
    var outline = Shape.capsule(.{ 20, 60 }, .{ 100, 70 }, 12, gold);
    outline.stroke = 3;
    try f.expectDraws(outline, "capsule outline");
    // A capsule with both ends at one point is a disc.
    try f.expectDraws(.capsule(.{ 64, 64 }, .{ 64, 64 }, 10, gold), "capsule of no length");
}

test "dashes: whole dashes on lines and rings, shifted, round and dotted" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var line = Shape.line(.{ 10, 30 }, .{ 118, 30 }, 5, gold);
    line.dash = .{ .on = 9, .off = 5 };
    try f.expectDraws(line, "dashed line");
    line.dash = .{ .on = 9, .off = 5, .shift = 3.3 };
    try f.expectDraws(line, "dashed line shifted");
    var diagonal = Shape.line(.{ 12, 20 }, .{ 110, 110 }, 4, gold);
    diagonal.dash = .{ .on = 7, .off = 4, .shift = 2 };
    try f.expectDraws(diagonal, "dashed diagonal");
    var round = Shape.capsule(.{ 15, 60 }, .{ 110, 60 }, 3, gold);
    round.dash = .{ .on = 6, .off = 6 };
    try f.expectDraws(round, "dashed capsule");
    // Dots need round caps: with flat ends a zero dash is a solid line.
    var flat = Shape.line(.{ 15, 90 }, .{ 110, 90 }, 4, gold);
    flat.dash = .{ .on = 0, .off = 9 };
    try f.expectDraws(flat, "zero dash without round caps");
    round.dash = .{ .on = 0, .off = 9 };
    try f.expectDraws(round, "dots");
    var ring = Shape.ring(.{ 64, 64 }, 50, 5, gold);
    ring.dash = .{ .on = 10, .off = 6 };
    try f.expectDraws(ring, "dashed ring");
    ring.dash = .{ .on = 10, .off = 6, .shift = 7 };
    try f.expectDraws(ring, "dashed ring shifted");
}

test "the dashes of a line start and end on a dash" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var got: Image = undefined;
    var line = Shape.line(.{ 10, 64 }, .{ 110, 64 }, 4, white);
    line.dash = .{ .on = 10, .off = 6 };
    try f.render(&.{line}, black, &got);
    // Along the middle row: runs of white. The first dash starts at x = 10 and the last ends at x = 110.
    var runs: usize = 0;
    var first: usize = size;
    var last: usize = 0;
    var inside = false;
    for (0..size) |x| {
        const lit = got[(64 * size + x) * 4] > 127;
        if (lit and !inside) runs += 1;
        if (lit) {
            first = @min(first, x);
            last = @max(last, x);
        }
        inside = lit;
    }
    try std.testing.expectEqual(@as(usize, 10), first);
    try std.testing.expectEqual(@as(usize, 109), last);
    // 100 = 10 + (n - 1) * period with n = round(90 / 16) + 1 = 7: seven dashes of equal spacing.
    try std.testing.expectEqual(@as(usize, 7), runs);
}

test "ellipses match 16 x 16 samples, turned and not" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var e = Shape.ellipse(.{ 64, 64 }, 40, 18, gold);
    // The edge ramp of a distance field against box-filter samples differ by a few percent of the level range.
    try std.testing.expect(try f.expectMatches(e, black, "ellipse", 20) > 100);
    e.rotation = 0.6;
    e.at = .{ 63.3, 66.1 };
    try std.testing.expect(try f.expectMatches(e, black, "ellipse turned", 20) > 100);
    try std.testing.expect(try f.expectMatches(.ellipse(.{ 64, 64 }, 5, 40, gold), black, "tall ellipse", 20) > 50);
    // The outline: the centre is empty, the band along the edge is covered.
    var outline = Shape.ellipse(.{ 64, 64 }, 40, 24, white);
    outline.stroke = 4;
    var got: Image = undefined;
    try f.render(&.{outline}, black, &got);
    try std.testing.expect(got[(64 * size + 64) * 4] < 3);
    try std.testing.expect(got[(64 * size + 64 + 38) * 4] > 250);
    try std.testing.expect(got[(64 * size + 64 + 30) * 4] < 3);
    try std.testing.expect(got[((64 + 22) * size + 64) * 4] > 250);
}

test "rounded rectangles match the reference: corners, outlines, turned, pill, sharp" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const r: draw.Rect = .{ .x = 20.4, .y = 30.2, .w = 80.3, .h = 50.6 };
    for ([_]f32{ 0, 1, 8, 20, 100 }) |corner| try f.expectDraws(.rect(r, corner, gold), "rect");
    var outline = Shape.rect(r, 10, gold);
    outline.stroke = 3;
    try f.expectDraws(outline, "rect outline");
    var turned = Shape.rect(.{ .x = 34, .y = 40, .w = 60, .h = 30 }, 6, gold);
    turned.rotation = 0.5;
    try f.expectDraws(turned, "turned rect");
    // A pill is a rectangle whose corner is half its height.
    try f.expectDraws(.rect(.{ .x = 10, .y = 50, .w = 100, .h = 20 }, 10, gold), "pill");
}

test "gradients and additive blending match the reference" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const r: draw.Rect = .{ .x = 20, .y = 20, .w = 90, .h = 70 };
    var card = Shape.rect(r, 8, rgba(255, 60, 60, 255));
    card.gradient = .{ .vertical = rgba(20, 40, 255, 255) };
    try f.expectDraws(card, "vertical");
    card.gradient = .{ .horizontal = rgba(20, 255, 40, 128) };
    try f.expectDraws(card, "horizontal");
    var glow = Shape.disc(.{ 64, 64 }, 40, rgba(255, 255, 255, 255));
    glow.gradient = .{ .radial = rgba(255, 120, 0, 0) };
    try f.expectDraws(glow, "radial fade");
    var oval = Shape.ellipse(.{ 64, 64 }, 50, 20, rgba(0, 0, 0, 255));
    oval.gradient = .{ .radial = rgba(255, 255, 255, 255) };
    try std.testing.expect(try f.expectMatches(oval, black, "radial ellipse", 24) > 100);
    // Additive: the shape adds to a mid grey, and the target stays opaque.
    var add = Shape.disc(.{ 64, 64 }, 30, rgba(100, 50, 20, 200));
    add.additive = true;
    try std.testing.expect(try f.expectMatches(add, rgba(40, 40, 40, 255), "additive", 3) > 100);
    // A gradient on an arc does nothing but a radial one works.
    var arc = Shape.arc(.{ 64, 64 }, 40, 6, 0, 3, rgba(255, 0, 0, 255));
    arc.gradient = .{ .vertical = rgba(0, 0, 255, 255) };
    try f.expectDraws(arc, "arc ignores a vertical gradient");
}

test "pixel mode draws blocks at the art pixel size, centred on whole art pixels" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    for ([_]f32{ 1, 2.5, 4 }) |art| {
        var disc = Shape.disc(.{ 51.3, 47.1 }, 17, gold);
        disc.pixel = art;
        try f.expectDraws(disc, "pixel disc");
        var ring = Shape.ring(.{ 70, 60 }, 30, 6, gold);
        ring.pixel = art;
        try f.expectDraws(ring, "pixel ring");
        var arc = Shape.arc(.{ 60, 66 }, 34, 6, -1, 3.3, gold);
        arc.pixel = art;
        try f.expectDraws(arc, "pixel arc");
        var line = Shape.line(.{ 14.5, 20 }, .{ 100.2, 90.7 }, 5, gold);
        line.pixel = art;
        try f.expectDraws(line, "pixel line");
        var capsule = Shape.capsule(.{ 30.5, 100 }, .{ 100.2, 40.7 }, 4, gold);
        capsule.pixel = art;
        capsule.dash = .{ .on = 6, .off = 8 };
        try f.expectDraws(capsule, "pixel dashed capsule");
        var rect = Shape.rect(.{ .x = 25, .y = 40, .w = 70, .h = 36 }, 9, gold);
        rect.pixel = art;
        rect.rotation = 0.4;
        try f.expectDraws(rect, "pixel turned rect");
        var oval = Shape.ellipse(.{ 64.2, 63.3 }, 44, 20, gold);
        oval.pixel = art;
        oval.rotation = -0.5;
        try f.expectDraws(oval, "pixel ellipse");
        var gradient = Shape.disc(.{ 64, 64 }, 40, rgba(255, 255, 255, 255));
        gradient.gradient = .{ .radial = rgba(255, 0, 0, 255) };
        gradient.pixel = art;
        try f.expectDraws(gradient, "pixel gradient");
    }
}

test "a moving pixel shape steps from block to block and keeps its shape" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const art: f32 = 4;
    var images: [2]Image = undefined;
    // Two positions inside one art pixel (48 to 52): the same picture. The next art pixel: the picture moves by 4.
    for ([_]f32{ 49, 51.5 }, &images) |x, *image| {
        var s = Shape.disc(.{ x, 40 }, 9, white);
        s.pixel = art;
        try f.render(&.{s}, black, image);
    }
    try std.testing.expectEqualSlices(u8, &images[0], &images[1]);
    var next: Image = undefined;
    var s = Shape.disc(.{ 53, 40 }, 9, white);
    s.pixel = art;
    try f.render(&.{s}, black, &next);
    for (0..size) |y| for (4..size) |x| {
        try std.testing.expectEqual(images[0][(y * size + x - 4) * 4], next[(y * size + x) * 4]);
    };
}

test "shapes keep the order of the world list among sprites and solids" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var got: Image = undefined;
    const world = [_]gpu.World{
        .{ .shape = .disc(.{ 40, 64 }, 30, rgba(255, 0, 0, 255)) },
        .{ .solid = .{ .dst = .{ .x = 50, .y = 30, .w = 20, .h = 70 }, .tint = rgba(0, 255, 0, 255) } },
        .{ .shape = .disc(.{ 90, 64 }, 30, rgba(0, 0, 255, 255)) },
    };
    _ = try f.drawer.render(f.target, .{ .clear = black, .layers = &.{.{ .world = &world }} });
    try f.target.readRgba(&got);
    // x = 55: the solid is over the first disc; x = 65: the second disc is over the solid.
    try std.testing.expectEqual([3]u8{ 0, 255, 0 }, got[(64 * size + 55) * 4 ..][0..3].*);
    try std.testing.expectEqual([3]u8{ 0, 0, 255 }, got[(64 * size + 65) * 4 ..][0..3].*);
    try std.testing.expectEqual([3]u8{ 255, 0, 0 }, got[(64 * size + 15) * 4 ..][0..3].*);
}

// The CPU half: one quad each, runs, the opt-in, no allocation.

fn worldOf(shapes: []const Shape, out: []gpu.World) []gpu.World {
    for (shapes, 0..) |s, i| out[i] = .{ .shape = s };
    return out[0..shapes.len];
}

test "a shape is one quad, and shapes in a row are one run" {
    var h = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 8 });
    defer h.deinit();
    try h.enableShapes();
    var list: [8]gpu.World = undefined;
    const shapes = [_]Shape{
        .disc(.{ 10, 10 }, 5, white),
        .ring(.{ 30, 10 }, 8, 2, white),
        .arc(.{ 50, 10 }, 8, 2, 0, 3, white),
        .line(.{ 0, 0 }, .{ 20, 20 }, 2, white),
        .capsule(.{ 0, 0 }, .{ 20, 20 }, 2, white),
        .ellipse(.{ 30, 30 }, 4, 8, white),
        .rect(.{ .x = 0, .y = 0, .w = 10, .h = 10 }, 3, white),
    };
    _ = try h.prepare(128, 128, .{ .layers = &.{.{ .world = worldOf(&shapes, &list) }} });
    try std.testing.expectEqual(@as(usize, shapes.len * 4), h.inner.batch.used);
    try std.testing.expectEqual(@as(usize, 1), h.inner.batch.run_count);
    try std.testing.expect(h.inner.batch.runs[0].shape);
    try std.testing.expectEqual(@as(u32, shapes.len * 6), h.inner.batch.runs[0].count);
    // A sprite or a solid between shapes breaks the run, and shapes after it start another.
    const mixed = [_]gpu.World{
        .{ .shape = .disc(.{ 10, 10 }, 5, white) },
        .{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .tint = white } },
        .{ .shape = .disc(.{ 30, 10 }, 5, white) },
        .{ .shape = .disc(.{ 50, 10 }, 5, white) },
    };
    _ = try h.prepare(128, 128, .{ .layers = &.{.{ .world = &mixed }} });
    try std.testing.expectEqual(@as(usize, 16), h.inner.batch.used);
    try std.testing.expectEqual(@as(usize, 3), h.inner.batch.run_count);
    try std.testing.expect(h.inner.batch.runs[0].shape and !h.inner.batch.runs[1].shape and h.inner.batch.runs[2].shape);
    try std.testing.expectEqual(@as(u32, 12), h.inner.batch.runs[2].count);
}

test "a shape with nothing to draw adds nothing" {
    var h = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 8 });
    defer h.deinit();
    try h.enableShapes();
    const nan = std.math.nan(f32);
    const nothing = [_]Shape{
        .disc(.{ 10, 10 }, 0, white),
        .disc(.{ 10, 10 }, -3, white),
        .disc(.{ nan, 10 }, 3, white),
        .arc(.{ 10, 10 }, 8, 0, 0, 3, white),
        .arc(.{ 10, 10 }, 8, 2, 0, 0, white),
        .line(.{ 5, 5 }, .{ 5, 5 }, 2, white),
        .line(.{ 5, 5 }, .{ 9, 9 }, 0, white),
        .disc(.{ 10, 10 }, 4, rgba(255, 255, 255, 0)),
    };
    var list: [8]gpu.World = undefined;
    _ = try h.prepare(64, 64, .{ .layers = &.{.{ .world = worldOf(&nothing, &list) }} });
    try std.testing.expectEqual(@as(usize, 0), h.inner.batch.used);
}

test "drawing a shape without enableShapes fails the frame" {
    var h = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 8 });
    defer h.deinit();
    const w = [_]gpu.World{.{ .shape = .disc(.{ 10, 10 }, 5, white) }};
    try std.testing.expectError(error.ShapesNotEnabled, h.prepare(64, 64, .{ .layers = &.{.{ .world = &w }} }));
    try h.enableShapes();
    _ = try h.prepare(64, 64, .{ .layers = &.{.{ .world = &w }} });
}

test "enabling shapes changes nothing for a frame without them" {
    var digests: [2]u64 = undefined;
    for ([_]bool{ false, true }, &digests) |enable, *digest| {
        var h = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 8 });
        defer h.deinit();
        if (enable) try h.enableShapes();
        const w = [_]gpu.World{
            .{ .solid = .{ .dst = .{ .x = 1, .y = 2, .w = 30, .h = 20 }, .tint = gold } },
            .{ .solid = .{ .dst = .{ .x = 9, .y = 8, .w = 7, .h = 6 }, .tint = white, .blend = .additive } },
        };
        _ = try h.prepare(64, 64, .{ .layers = &.{.{ .world = &w }} });
        digest.* = h.digest();
    }
    try std.testing.expectEqual(digests[0], digests[1]);
}

test "a frame of shapes digests deterministically, and each field shows in it" {
    var digests: [3]u64 = undefined;
    var different: [2]u64 = undefined;
    for (&digests) |*digest| {
        var h = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 8 });
        defer h.deinit();
        try h.enableShapes();
        var list: [8]gpu.World = undefined;
        _ = try h.prepare(64, 64, .{ .layers = &.{.{ .world = worldOf(&.{.ring(.{ 20, 20 }, 10, 2, gold)}, &list) }} });
        digest.* = h.digest();
    }
    try std.testing.expectEqual(digests[0], digests[1]);
    try std.testing.expectEqual(digests[1], digests[2]);
    for ([_]f32{ 3, 2 }, &different, [_]bool{ false, true }) |stroke, *digest, additive| {
        var h = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 8 });
        defer h.deinit();
        try h.enableShapes();
        var s = Shape.ring(.{ 20, 20 }, 10, stroke, gold);
        s.additive = additive;
        var list: [8]gpu.World = undefined;
        _ = try h.prepare(64, 64, .{ .layers = &.{.{ .world = worldOf(&.{s}, &list) }} });
        digest.* = h.digest();
    }
    try std.testing.expect(different[0] != digests[0]);
    try std.testing.expect(different[1] != digests[0]);
    try std.testing.expect(different[0] != different[1]);
}

test "shapes allocate nothing once warm" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var h = try gpu.HeadlessDrawer.init(counter.allocator(), .{ .max_quads = 16 });
    defer h.deinit();
    try h.enableShapes();
    var dashed = Shape.ring(.{ 30, 30 }, 20, 3, gold);
    dashed.dash = .{ .on = 5, .off = 3 };
    var pixel = Shape.arc(.{ 30, 30 }, 20, 3, 0, 2, gold);
    pixel.pixel = 2.5;
    const shapes = [_]Shape{ .disc(.{ 10, 10 }, 5, white), dashed, pixel, .capsule(.{ 0, 0 }, .{ 20, 20 }, 2, white), .rect(.{ .x = 0, .y = 0, .w = 10, .h = 10 }, 3, white) };
    var list: [8]gpu.World = undefined;
    const layers = [_]gpu.Layer{.{ .world = worldOf(&shapes, &list) }};
    for (0..3) |_| _ = try h.prepare(128, 128, .{ .layers = &layers });
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    for (0..16) |_| _ = try h.prepare(128, 128, .{ .layers = &layers });
    try std.testing.expectEqual(allocations, counter.allocations);
    try std.testing.expectEqual(resizes, counter.resize_index);
}
