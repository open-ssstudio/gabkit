//! 2D shapes drawn by the GPU (docs/host.md, "2D shapes"): discs, rings, arcs, lines, capsules, ellipses and rounded
//! rectangles, each one quad and one fragment shader (`shaders/shape.frag`) that computes the shape from a distance
//! field. Presentation only: a `Shape` is plain data that a game fills each frame and puts in `gpu.World`.
//!
//! This file holds the data and the maths that turn a `Shape` into the quad the batch writes: the corners, the local
//! coordinates and the shader's inputs. The shader's contract is documented in `shaders/shape.frag`.
const std = @import("std");
const host = @import("../../root.zig");
const draw = host.ui.draw;

/// The colour type of a shape: straight alpha, like a sprite tint.
pub const Color = draw.Color;
/// The rectangle type of a shape.
pub const Rect = draw.Rect;

/// How a shape's colour changes across it. The shape's `color` is where the gradient starts (the top, the left, the centre)
/// and the colour inside the tag is where it ends. Linear gradients follow the shape's own axes, so a rotated rectangle's
/// "vertical" turns with it, and they do not apply to arcs. The colours mix before coverage, in straight alpha.
pub const Gradient = union(enum) {
    none,
    /// From `color` at the top edge to this colour at the bottom edge.
    vertical: Color,
    /// From `color` at the left edge to this colour at the right edge.
    horizontal: Color,
    /// From `color` at the centre to this colour at the edge, measured across the half sizes (an ellipse stays elliptical).
    radial: Color,
};

/// Dashes along a line or around a ring, in pixels. `on` is the length of a dash and `off` the wanted gap. The gap is
/// adjusted so whole dashes fit: a line starts and ends on a dash, a ring closes without a short dash. `shift` slides the
/// dashes forward along a line or clockwise around a ring, and a game can animate it. With `round_caps` each dash grows by
/// half the line width at both ends, so a line with `on = 0` and `round_caps` draws dots. Without round caps a dash needs
/// `on > 0`, and a ring's dashes always have flat ends and need it too. Anything that cannot make dashes (`on + off` not
/// above zero, a zero `on` with flat ends, a dash longer than the line, a NaN) draws solid.
pub const Dash = struct {
    /// The length of a dash.
    on: f32,
    /// The wanted gap between dashes.
    off: f32,
    /// How far the dashes are slid forward, to animate them.
    shift: f32 = 0,
};

/// What a `Shape` is. The constructors set it: `ring` is a `disc` with a stroke and `capsule` a `line` with round caps.
pub const Kind = enum { disc, arc, line, ellipse, rect };

/// One 2D shape. Build it with a constructor (`disc`, `ring`, `arc`, `line`, `capsule`, `ellipse`, `rect`), then set any
/// of the other fields. Positions and sizes are in the same units as `gpu.Sprite.dst`. A shape costs one quad, whatever it is.
///
/// Edges are smooth by default: coverage is anti-aliased over exactly one pixel of the target. A shape with `pixel` set
/// is drawn as blocks instead (see `pixel`). A shape with a zero or negative size, a NaN, or no alpha draws nothing.
pub const Shape = struct {
    kind: Kind,
    /// The centre of a disc, ring, arc, ellipse or rectangle; the start of a line.
    at: [2]f32,
    /// The end of a line.
    to: [2]f32 = .{ 0, 0 },
    /// The radius of a disc, ring or arc in `[0]`; the radii of an ellipse; half the width and height of a rectangle; half
    /// the width of a line in `[1]`.
    half: [2]f32,
    /// Rectangle corner radius, clamped to the smaller half size.
    corner: f32 = 0,
    /// Draws only a band this wide, inside the shape's edge: a ring, an arc, an outline of a rectangle or ellipse. Zero is
    /// a filled shape (a ring with no stroke is a disc). An arc needs it above zero.
    stroke: f32 = 0,
    /// An arc starts at this angle in radians (zero points right, positive turns clockwise on screen) and covers `sweep`
    /// radians; a negative sweep turns the other way. A sweep of a full turn or more draws a ring.
    start: f32 = 0,
    sweep: f32 = 0,
    /// Turns an ellipse or rectangle about its centre, in radians.
    rotation: f32 = 0,
    color: Color,
    gradient: Gradient = .none,
    /// Dashes on a line, a capsule or a ring (a disc with `stroke`). Other shapes ignore it.
    dash: ?Dash = null,
    /// Round ends on a line or an arc. A line with round ends is a capsule.
    round_caps: bool = false,
    /// Adds the colour to what is below instead of covering it.
    additive: bool = false,
    /// The size of one art pixel in target pixels, or zero for smooth edges. With it, the shape is drawn as blocks: the
    /// shader covers each art pixel fully or not at all, by its middle. The shape's centre moves to the middle of an art
    /// pixel, or to the corner between four when the shape covers an even number of art pixels across (so a disc of radius 16
    /// art pixels is 32 wide, not 31 or 33, and a rectangle's edges sit on the grid). A moving shape steps from block to
    /// block. The grid is the target's own, anchored at its top left corner. A turned shape is drawn on its bounding box,
    /// which shades more pixels.
    pixel: f32 = 0,

    /// A filled circle.
    pub fn disc(at: [2]f32, radius: f32, color: Color) Shape {
        return .{ .kind = .disc, .at = at, .half = .{ radius, radius }, .color = color };
    }

    /// A circle outline. `radius` is the outer radius and the stroke goes inward.
    pub fn ring(at: [2]f32, radius: f32, stroke: f32, color: Color) Shape {
        var s = disc(at, radius, color);
        s.stroke = stroke;
        return s;
    }

    /// Part of a ring: `radius` is the outer radius and the stroke goes inward.
    pub fn arc(at: [2]f32, radius: f32, stroke: f32, start: f32, sweep: f32, color: Color) Shape {
        return .{ .kind = .arc, .at = at, .half = .{ radius, radius }, .stroke = stroke, .start = start, .sweep = sweep, .color = color };
    }

    /// A straight line of the given width with flat ends.
    pub fn line(a: [2]f32, b: [2]f32, width: f32, color: Color) Shape {
        return .{ .kind = .line, .at = a, .to = b, .half = .{ 0, width * 0.5 }, .color = color };
    }

    /// A line with round ends. `radius` is half its width, and the ends reach `radius` beyond `a` and `b`.
    pub fn capsule(a: [2]f32, b: [2]f32, radius: f32, color: Color) Shape {
        var s = line(a, b, radius * 2, color);
        s.round_caps = true;
        return s;
    }

    /// A filled oval with radii `rx` and `ry`. Set `stroke` for an outline and `rotation` to turn it.
    pub fn ellipse(at: [2]f32, rx: f32, ry: f32, color: Color) Shape {
        return .{ .kind = .ellipse, .at = at, .half = .{ rx, ry }, .color = color };
    }

    /// A rectangle with rounded corners.
    pub fn rect(r: Rect, corner: f32, color: Color) Shape {
        return .{ .kind = .rect, .at = .{ r.x + r.w * 0.5, r.y + r.h * 0.5 }, .half = .{ r.w * 0.5, r.h * 0.5 }, .corner = corner, .color = color };
    }

    /// The quad the shader draws, or null when there is nothing to draw.
    pub fn quad(s: Shape) ?Quad {
        return Quad.of(s);
    }
};

/// Bits of `Quad.flags`; `shaders/shape.frag` reads the same ones.
pub const flag = struct {
    /// The shape is an arc.
    pub const arc: u32 = 1;
    /// The edge is dashed.
    pub const dash: u32 = 2;
    /// The shape adds to what is below it.
    pub const additive: u32 = 4;
    /// The shape is an ellipse.
    pub const ellipse: u32 = 8;
    /// An arc's end caps.
    pub const round: u32 = 16;
    /// The dash runs around a ring (by angle) instead of along a line.
    pub const ring_dash: u32 = 32;
    /// Two bits: 0 none, 1 vertical, 2 horizontal, 3 radial.
    pub const gradient_shift: u5 = 6;
    /// Pixel mode: the shape's centre is on the corner of an art pixel (not its middle) on this axis. Set when the shape
    /// covers an even number of art pixels that way, so its edges fall on whole art pixels.
    pub const corner_x: u32 = 256;
    /// Same as `corner_x`, on the vertical axis.
    pub const corner_y: u32 = 512;
};

/// What the batch writes for a shape: four vertices in its Z order (top left, top right, bottom left, bottom right of the
/// shape's own frame) and the values every vertex of the quad carries. `uv` is in pixels from the shape's centre, in the
/// frame the shader reads (rotated with the quad when smooth, on screen when pixel).
pub const Quad = struct {
    xy: [4][2]f32,
    uv: [4][2]f32,
    /// `flag` bits (the low 16 bits of a vertex's `layer_and_slot`).
    flags: u32,
    /// The shader's `mode.yzw`: cosine and sine of the turn from screen to the shape's own frame (zero turn when the quad is
    /// already turned), then the art pixel size.
    mode: [3]f32,
    /// The gradient's end colour, 0 to 1.
    outline: [4]f32,
    /// Half width and half height of the shape, its corner radius and its stroke.
    shadow: [4]f32,
    /// Dash length, dash period and phase; or an arc's half sweep as cosine and sine.
    extra: [3]f32,

    /// The pixels the anti-aliased edge may spill past the shape. The ramp is one target pixel wide, so it reaches half a
    /// pixel past the edge when a unit is a pixel. One pixel of room holds while a target pixel covers at most two units
    /// (a view zoomed out to half size); a shape drawn smaller than that has its outer edge cut by the quad.
    const grow: f32 = 1;

    fn of(s: Shape) ?Quad {
        for ([_]f32{ s.at[0], s.at[1], s.to[0], s.to[1], s.half[0], s.half[1], s.corner, s.stroke, s.start, s.sweep, s.rotation, s.pixel, if (s.dash) |d| d.shift else 0 }) |v|
            if (!std.math.isFinite(v)) return null;
        if (s.color.a == 0 and s.gradient == .none) return null;
        const g = Geometry.of(s) orelse return null;
        const art: f32 = @max(s.pixel, 0);

        var out: Quad = .{
            .xy = undefined,
            .uv = undefined,
            .flags = g.flags | (if (s.additive) flag.additive else 0),
            .mode = .{ 1, 0, art },
            .outline = @splat(0),
            .shadow = .{ g.half[0], g.half[1], g.corner, g.stroke },
            .extra = g.extra,
        };
        switch (s.gradient) {
            .none => {},
            inline else => |end, tag| if (s.kind != .arc or tag == .radial) {
                out.flags |= @as(u32, switch (tag) {
                    .vertical => 1,
                    .horizontal => 2,
                    .radial => 3,
                    .none => unreachable,
                }) << flag.gradient_shift;
                out.outline = .{ channel(end.r), channel(end.g), channel(end.b), channel(end.a) };
            },
        }

        const c = @cos(g.phi);
        const sn = @sin(g.phi);
        if (art > 0) {
            // On screen: the bounding box of the turned box, around the centre moved onto the grid.
            const centre = g.snappedCentre(art, &out.flags);
            var lo: [2]f32 = @splat(std.math.inf(f32));
            var hi: [2]f32 = @splat(-std.math.inf(f32));
            for ([_][2]f32{ .{ g.box[0], g.box[1] }, .{ g.box[2], g.box[1] }, .{ g.box[0], g.box[3] }, .{ g.box[2], g.box[3] } }) |corner| {
                const x = c * corner[0] - sn * corner[1];
                const y = sn * corner[0] + c * corner[1];
                lo = .{ @min(lo[0], x), @min(lo[1], y) };
                hi = .{ @max(hi[0], x), @max(hi[1], y) };
            }
            // A pixel is drawn when the middle of its art pixel is inside, so the quad reaches half an art pixel past the box.
            const room = 0.5 * art + grow;
            const x: [2]f32 = .{ lo[0] - room, hi[0] + room };
            const y: [2]f32 = .{ lo[1] - room, hi[1] + room };
            for (0..2) |iy| for (0..2) |ix| {
                out.uv[iy * 2 + ix] = .{ x[ix], y[iy] };
                out.xy[iy * 2 + ix] = .{ centre[0] + x[ix], centre[1] + y[iy] };
            };
            out.mode[0] = c;
            out.mode[1] = sn;
        } else {
            const x: [2]f32 = .{ g.box[0] - grow, g.box[2] + grow };
            const y: [2]f32 = .{ g.box[1] - grow, g.box[3] + grow };
            for (0..2) |iy| for (0..2) |ix| {
                out.uv[iy * 2 + ix] = .{ x[ix], y[iy] };
                out.xy[iy * 2 + ix] = .{
                    g.centre[0] + c * x[ix] - sn * y[iy],
                    g.centre[1] + sn * x[ix] + c * y[iy],
                };
            };
        }
        return out;
    }
};

fn channel(v: u8) f32 {
    return @as(f32, @floatFromInt(v)) / 255;
}

/// Whether a span of `half` on each side is a whole even number of art pixels across.
fn evenAcross(half: f32, art: f32) bool {
    return @mod(@round(2 * half / art), 2) == 0;
}

/// A shape in its own frame: where its centre is, how far the frame is turned, the box that holds it and what the shader
/// needs besides.
const Geometry = struct {
    centre: [2]f32,
    /// How far the shape's frame is turned clockwise from the screen's, in radians.
    phi: f32,
    /// The box (left, top, right, bottom) in the shape's frame that holds the shape.
    box: [4]f32,
    half: [2]f32,
    corner: f32,
    stroke: f32,
    flags: u32 = 0,
    extra: [3]f32 = .{ 0, 0, 0 },
    /// The half extents along the screen's axes that decide whether the shape covers an even number of art pixels, and
    /// whether that holds in any turn (a circle) or only when the shape is turned a quarter turn at a time.
    span: [2]f32 = .{ 0, 0 },
    any_turn: bool = false,

    /// The centre on the art grid: the middle of an art pixel, or on an axis where the shape covers an even number of art
    /// pixels, the corner between two. Sets the flags that tell the shader which. A shape turned by anything but a quarter
    /// turn is centred on a pixel.
    fn snappedCentre(g: Geometry, art: f32, flags: *u32) [2]f32 {
        const quarter = @abs(@sin(2 * g.phi)) < 1e-4;
        const swapped = quarter and @abs(@cos(g.phi)) < 0.5;
        const spans = if (swapped) [2]f32{ g.span[1], g.span[0] } else g.span;
        var out: [2]f32 = undefined;
        for (0..2) |axis| {
            const corner = (g.any_turn or quarter) and evenAcross(spans[axis], art);
            out[axis] = if (corner) @floor(g.centre[axis] / art + 0.5) * art else (@floor(g.centre[axis] / art) + 0.5) * art;
            if (corner) flags.* |= if (axis == 0) flag.corner_x else flag.corner_y;
        }
        return out;
    }

    fn of(s: Shape) ?Geometry {
        return switch (s.kind) {
            .disc => round(s),
            .arc => arc(s),
            .line => line(s),
            .ellipse => ellipse(s),
            .rect => rectangle(s),
        };
    }

    fn round(s: Shape) ?Geometry {
        const r = s.half[0];
        if (!(r > 0) or s.stroke < 0) return null;
        const stroke = filled(s.stroke, r);
        var g: Geometry = .{ .centre = s.at, .phi = 0, .box = .{ -r, -r, r, r }, .half = .{ r, r }, .corner = r, .stroke = stroke, .span = .{ r, r }, .any_turn = true };
        if (stroke > 0) if (s.dash) |d| {
            const mid = r - stroke * 0.5;
            if (ringPeriod(mid, d)) |period| {
                g.flags |= flag.dash | flag.ring_dash;
                g.extra = .{ d.on, period, @mod(-d.shift, period) };
            }
        };
        return g;
    }

    fn arc(s: Shape) ?Geometry {
        const r = s.half[0];
        if (!(r > 0) or !(s.stroke > 0)) return null;
        const sweep = @abs(s.sweep);
        if (sweep >= std.math.tau - 1e-4) {
            var ring = s;
            ring.kind = .disc;
            return round(ring);
        }
        if (sweep < 1e-4) return null;
        const stroke = @min(s.stroke, r);
        const a = sweep * 0.5;
        const middle = s.start + s.sweep * 0.5;
        // The shape's frame has the arc's middle pointing up, so the box is the wedge's: its width is the outer radius
        // times the sine of the half sweep (the full radius past a quarter turn), its top the outer radius, its bottom the
        // lowest point of the edge.
        const inner = r - stroke;
        const lowest = if (@cos(a) >= 0) inner * @cos(a) else r * @cos(a);
        const wide = if (a >= std.math.pi * 0.5) r else r * @sin(a);
        const cap: f32 = if (s.round_caps) stroke * 0.5 else 0;
        return .{
            .centre = s.at,
            .phi = middle + std.math.pi * 0.5,
            .box = .{ -wide - cap, -r - cap, wide + cap, -lowest + cap },
            .half = .{ r, r },
            .corner = r,
            .stroke = stroke,
            .flags = flag.arc | (if (s.round_caps) flag.round else 0),
            .extra = .{ @cos(a), @sin(a), 0 },
            .span = .{ r, r },
            .any_turn = true,
        };
    }

    fn line(s: Shape) ?Geometry {
        const w = s.half[1];
        if (!(w > 0) or s.stroke < 0) return null;
        const dx = s.to[0] - s.at[0];
        const dy = s.to[1] - s.at[1];
        const length = @sqrt(dx * dx + dy * dy);
        const round_ends: f32 = if (s.round_caps) w else 0;
        if (length < 1e-4) {
            // Both ends at one point: a round line is a disc, a flat one has no direction.
            if (!s.round_caps) return null;
            return .{ .centre = s.at, .phi = 0, .box = .{ -w, -w, w, w }, .half = .{ w, w }, .corner = w, .stroke = filled(s.stroke, w), .span = .{ w, w }, .any_turn = true };
        }
        const hx = length * 0.5 + round_ends;
        var g: Geometry = .{
            .centre = .{ (s.at[0] + s.to[0]) * 0.5, (s.at[1] + s.to[1]) * 0.5 },
            .phi = std.math.atan2(dy, dx),
            .box = .{ -hx, -w, hx, w },
            .half = .{ hx, w },
            .corner = round_ends,
            .stroke = filled(s.stroke, w),
            .span = .{ hx, w },
        };
        if (s.dash) |d| if (linePeriod(length, d, s.round_caps)) |period| {
            g.flags |= flag.dash;
            g.extra = .{ d.on, period, @mod(length * 0.5 - d.shift, period) };
        };
        return g;
    }

    fn ellipse(s: Shape) ?Geometry {
        const rx = s.half[0];
        const ry = s.half[1];
        if (!(rx > 0) or !(ry > 0) or s.stroke < 0) return null;
        return .{ .centre = s.at, .phi = s.rotation, .box = .{ -rx, -ry, rx, ry }, .half = .{ rx, ry }, .corner = 0, .stroke = filled(s.stroke, @min(rx, ry)), .flags = flag.ellipse, .span = .{ rx, ry } };
    }

    fn rectangle(s: Shape) ?Geometry {
        const hx = s.half[0];
        const hy = s.half[1];
        if (!(hx > 0) or !(hy > 0) or s.stroke < 0) return null;
        return .{ .centre = s.at, .phi = s.rotation, .box = .{ -hx, -hy, hx, hy }, .half = .{ hx, hy }, .corner = std.math.clamp(s.corner, 0, @min(hx, hy)), .stroke = filled(s.stroke, @min(hx, hy)), .span = .{ hx, hy } };
    }
};

/// A stroke that reaches the middle of the shape fills it. Clamping it to the half size instead would leave a seam of
/// half-covered pixels there, where the two edges of the band meet.
fn filled(stroke: f32, half: f32) f32 {
    return if (stroke >= half) 0 else stroke;
}

/// The dash period along a line of `length`, or null for a solid line. Whole dashes fit: the first starts at one end and
/// the last ends at the other. Dots (`on = 0`) need round caps.
fn linePeriod(length: f32, d: Dash, round_caps: bool) ?f32 {
    if (!(d.on >= 0) or (d.on == 0 and !round_caps) or !(d.off >= 0) or !(d.on + d.off > 0) or !(length > d.on)) return null;
    const dashes = @max(2, @round((length - d.on) / (d.on + d.off)) + 1);
    const period = (length - d.on) / (dashes - 1);
    return if (period > d.on) period else null;
}

/// The dash period around a ring of the given mid radius, or null for a solid ring: a whole number of periods fills the circle.
fn ringPeriod(mid: f32, d: Dash) ?f32 {
    if (!(d.on > 0) or !(d.off >= 0) or !(mid > 0)) return null;
    const circle = std.math.tau * mid;
    const dashes = @max(1, @round(circle / (d.on + d.off)));
    const period = circle / dashes;
    return if (period > d.on) period else null;
}

test "line dashes fit whole: the first starts at one end and the last ends at the other" {
    const period = linePeriod(100, .{ .on = 10, .off = 6 }, false).?;
    // 100 = 10 + (n - 1) * period with n = round(90 / 16) + 1 = 7.
    try std.testing.expectApproxEqAbs(@as(f32, 15), period, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 100), 6 * period + 10, 1e-4);
    // Too short for two dashes with a gap, a zero gap and bad input draw solid.
    try std.testing.expectEqual(@as(?f32, null), linePeriod(15, .{ .on = 10, .off = 5 }, false));
    try std.testing.expectEqual(@as(?f32, null), linePeriod(100, .{ .on = 10, .off = 0 }, false));
    try std.testing.expectEqual(@as(?f32, null), linePeriod(100, .{ .on = 0, .off = 0 }, true));
    try std.testing.expectEqual(@as(?f32, null), linePeriod(100, .{ .on = std.math.nan(f32), .off = 3 }, false));
    // Dots need round caps; with flat ends a zero dash draws solid.
    try std.testing.expect(linePeriod(100, .{ .on = 0, .off = 10 }, true) != null);
    try std.testing.expectEqual(@as(?f32, null), linePeriod(100, .{ .on = 0, .off = 10 }, false));
}

test "ring dashes divide the circle exactly" {
    const mid: f32 = 30;
    const period = ringPeriod(mid, .{ .on = 8, .off = 5 }).?;
    const n = std.math.tau * mid / period;
    try std.testing.expectApproxEqAbs(@round(n), n, 1e-4);
    try std.testing.expect(period > 8);
    try std.testing.expectEqual(@as(?f32, null), ringPeriod(mid, .{ .on = 400, .off = 1 }));
}

test "quads hold their shape with one pixel to spare" {
    const white: Color = .white;
    // A disc: a box twice the radius plus a pixel each side.
    const d = Shape.disc(.{ 50, 40 }, 10, white).quad().?;
    try std.testing.expectEqual([2]f32{ 39, 29 }, d.xy[0]);
    try std.testing.expectEqual([2]f32{ 61, 51 }, d.xy[3]);
    try std.testing.expectEqual([2]f32{ -11, -11 }, d.uv[0]);
    // A horizontal line: the quad is as long as the line and as thick as the width.
    const l = Shape.line(.{ 0, 10 }, .{ 40, 10 }, 4, white).quad().?;
    try std.testing.expectApproxEqAbs(@as(f32, -1), l.xy[0][0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 41), l.xy[3][0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 7), l.xy[0][1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 13), l.xy[3][1], 1e-4);
    // A capsule reaches its radius past the ends.
    const c = Shape.capsule(.{ 0, 10 }, .{ 40, 10 }, 2, white).quad().?;
    try std.testing.expectApproxEqAbs(@as(f32, -3), c.xy[0][0], 1e-4);
    // Nothing to draw.
    try std.testing.expectEqual(@as(?Quad, null), Shape.disc(.{ 0, 0 }, 0, white).quad());
    try std.testing.expectEqual(@as(?Quad, null), Shape.disc(.{ 0, 0 }, std.math.nan(f32), white).quad());
    try std.testing.expectEqual(@as(?Quad, null), Shape.disc(.{ 0, 0 }, 5, .{ .r = 1, .g = 1, .b = 1, .a = 0 }).quad());
}

test "a pixel quad moves its centre onto the art grid and measures from there" {
    // Radius 10 over art pixels of 4 is 5 across: odd, so the centre goes to the middle of an art pixel.
    var s = Shape.disc(.{ 51, 40 }, 10, .white);
    s.pixel = 4;
    const q = s.quad().?;
    // 51 / 4 = 12.75, so the art pixel is 48 to 52 and its middle 50.
    try std.testing.expectApproxEqAbs(@as(f32, 50 - 10 - 2 - 1), q.xy[0][0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -13), q.uv[0][0], 1e-4);
    try std.testing.expectEqual(@as(f32, 4), q.mode[2]);
    try std.testing.expectEqual(@as(u32, 0), q.flags & (flag.corner_x | flag.corner_y));
    // Radius 12 is 6 art pixels across: even, so the centre goes to a corner, 52 here.
    var even = Shape.disc(.{ 51, 40 }, 12, .white);
    even.pixel = 4;
    const e = even.quad().?;
    try std.testing.expectEqual(flag.corner_x | flag.corner_y, e.flags & (flag.corner_x | flag.corner_y));
    try std.testing.expectApproxEqAbs(@as(f32, 52 - 12 - 2 - 1), e.xy[0][0], 1e-4);
}

test "an arc's box is the wedge, not the circle" {
    // A quarter circle pointing right: half sweep 45 degrees, so the box is narrower than the circle.
    const q = Shape.arc(.{ 100, 100 }, 40, 6, -std.math.pi / 4.0, std.math.pi / 2.0, .white).quad().?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.7071), q.extra[0], 1e-3);
    // Turned by 90 degrees, so its middle points right: the quad spans x from the lowest edge point to the outer radius.
    var lo: f32 = std.math.inf(f32);
    var hi: f32 = -std.math.inf(f32);
    for (q.xy) |p| {
        lo = @min(lo, p[0]);
        hi = @max(hi, p[0]);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 100 + 34 * @cos(std.math.pi / 4.0) - 1), lo, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 141), hi, 1e-3);
}
