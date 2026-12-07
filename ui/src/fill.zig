//! Geometry of a filled sprite or nine-slice (`schema.Fill`). Both renderers share it: it clips one textured cell to the
//! part the fill keeps and returns a fixed number of quads, padded with zero-area ones, so a host can keep its vertex
//! count while the amount changes.
const std = @import("std");
const schema = @import("schema.zig");
const draw = @import("draw.zig");

/// One quad. The corners are in Z order (top-left, top-right, bottom-left, bottom-right) and draw as the triangles
/// 0-2-1 and 2-3-1, like the normal quad of a sprite. After a radial clip the corners are not a rectangle, so a piece
/// holds a position and a source texel for each one.
pub const Piece = struct {
    pos: [4][2]f32,
    src: [4][2]f32,
};

/// Pieces one cell produces: four for a radial fill (two wedges, two quads each), one for a bar.
pub fn piecesPerCell(fill: schema.Fill) usize {
    return if (fill.kind == .radial) 4 else 1;
}

/// Pieces a sprite (one cell) or a nine-slice (nine cells) produces. It does not change with the amount.
pub fn pieceCount(fill: schema.Fill, nine: bool) usize {
    return piecesPerCell(fill) * @as(usize, if (nine) 9 else 1);
}

/// The largest `piecesPerCell`.
pub const max_pieces = 4;

/// Clips the cell `dst` (with texels `src`) to the part of `node` that `fill` keeps and writes `piecesPerCell(fill)`
/// pieces to `out`. `node` is the rectangle of the whole sprite or nine-slice in the same space as `dst`; the fill sweeps
/// around its centre or grows from one of its edges. `fill.kind` is physical here: `from_start` is the left edge and
/// `from_end` the right one, so the caller mirrors them in RTL.
///
/// At an amount of 1 the first piece is the cell itself, exactly, and the others have no area. At 0 none has any.
pub fn cell(fill: schema.Fill, node: draw.Rect, dst: draw.Rect, src: draw.Rect, out: []Piece) void {
    std.debug.assert(out.len == piecesPerCell(fill));
    const amount = std.math.clamp(fill.amount, 0, 1);
    for (out) |*piece| piece.* = empty(dst, src);
    if (!(amount > 0) or !(dst.w > 0) or !(dst.h > 0)) return;
    if (amount >= 1) {
        out[0] = rectPiece(dst.x, dst.y, dst.x + dst.w, dst.y + dst.h, dst, src);
        return;
    }
    switch (fill.kind) {
        .radial => radial(fill, amount, node, dst, src, out),
        .from_start, .from_top, .from_end, .from_bottom => {
            var x0 = dst.x;
            var x1 = dst.x + dst.w;
            var y0 = dst.y;
            var y1 = dst.y + dst.h;
            switch (fill.kind) {
                .from_start => x1 = @min(x1, node.x + amount * node.w),
                .from_end => x0 = @max(x0, node.x + (1 - amount) * node.w),
                .from_top => y1 = @min(y1, node.y + amount * node.h),
                .from_bottom => y0 = @max(y0, node.y + (1 - amount) * node.h),
                .radial => unreachable,
            }
            if (x1 > x0 and y1 > y0) out[0] = rectPiece(x0, y0, x1, y1, dst, src);
        },
    }
}

fn empty(dst: draw.Rect, src: draw.Rect) Piece {
    return .{ .pos = @splat(.{ dst.x, dst.y }), .src = @splat(.{ src.x, src.y }) };
}

fn rectPiece(x0: f32, y0: f32, x1: f32, y1: f32, dst: draw.Rect, src: draw.Rect) Piece {
    return .{
        .pos = .{ .{ x0, y0 }, .{ x1, y0 }, .{ x0, y1 }, .{ x1, y1 } },
        .src = .{
            .{ texel(x0, dst.x, dst.w, src.x, src.w), texel(y0, dst.y, dst.h, src.y, src.h) },
            .{ texel(x1, dst.x, dst.w, src.x, src.w), texel(y0, dst.y, dst.h, src.y, src.h) },
            .{ texel(x0, dst.x, dst.w, src.x, src.w), texel(y1, dst.y, dst.h, src.y, src.h) },
            .{ texel(x1, dst.x, dst.w, src.x, src.w), texel(y1, dst.y, dst.h, src.y, src.h) },
        },
    };
}

/// The source coordinate at destination coordinate `v`. The cell's own edges give back the source edges exactly.
fn texel(v: f32, d0: f32, dw: f32, s0: f32, sw: f32) f32 {
    if (v <= d0) return s0;
    if (v >= d0 + dw) return s0 + sw;
    return s0 + (v - d0) / dw * sw;
}

const Point = [2]f32;

fn cross(a: Point, b: Point) f32 {
    return a[0] * b[1] - a[1] * b[0];
}

/// The unit vector at `degrees` counterclockwise from the top, in y-down space.
fn direction(degrees: f32) Point {
    const r = degrees * (std.math.pi / 180.0);
    return .{ -@sin(r), -@cos(r) };
}

fn radial(fill: schema.Fill, amount: f32, node: draw.Rect, dst: draw.Rect, src: draw.Rect, out: []Piece) void {
    const centre: Point = .{ node.x + node.w / 2, node.y + node.h / 2 };
    const turn: f32 = if (fill.clockwise) 1 else -1;
    const sweep = amount * 360;
    // Two wedges of equal sweep, each at most 180 degrees, so each is the intersection of two half planes.
    inline for (0..2) |wedge| {
        const from = direction(fill.start_angle - turn * sweep * (@as(f32, wedge) / 2));
        const to = direction(fill.start_angle - turn * sweep * (@as(f32, wedge + 1) / 2));
        var a: [8]Point = undefined;
        var b: [8]Point = undefined;
        // Top-right, top-left, bottom-left, bottom-right: the winding of the normal quad.
        a[0] = .{ dst.x + dst.w, dst.y };
        a[1] = .{ dst.x, dst.y };
        a[2] = .{ dst.x, dst.y + dst.h };
        a[3] = .{ dst.x + dst.w, dst.y + dst.h };
        var n = clip(&a, 4, &b, centre, from, turn, false);
        n = clip(&b, n, &a, centre, to, turn, true);
        polygonPieces(a[0..n], dst, src, out[wedge * 2 ..][0..2]);
    }
}

/// Keeps the part of `poly` on the inner side of the ray from `centre` along `u`: `turn * cross(u, p - c) >= 0` for the
/// start ray and `turn * cross(p - c, u) >= 0` for the end ray.
fn clip(poly: *const [8]Point, count: usize, out: *[8]Point, centre: Point, u: Point, turn: f32, end: bool) usize {
    var n: usize = 0;
    for (0..count) |i| {
        const p = poly[i];
        const q = poly[(i + 1) % count];
        const fp = side(p, centre, u, turn, end);
        const fq = side(q, centre, u, turn, end);
        if (fp >= 0) {
            out[n] = p;
            n += 1;
        }
        if ((fp >= 0) != (fq >= 0)) {
            const t = fp / (fp - fq);
            out[n] = .{ p[0] + (q[0] - p[0]) * t, p[1] + (q[1] - p[1]) * t };
            n += 1;
        }
    }
    return n;
}

fn side(p: Point, centre: Point, u: Point, turn: f32, end: bool) f32 {
    const d: Point = .{ p[0] - centre[0], p[1] - centre[1] };
    return turn * if (end) cross(d, u) else cross(u, d);
}

/// Splits a convex polygon into two quads as a triangle fan. A polygon of fewer than three corners leaves empty pieces.
fn polygonPieces(poly: []const Point, dst: draw.Rect, src: draw.Rect, out: []Piece) void {
    out[0] = empty(dst, src);
    out[1] = empty(dst, src);
    if (poly.len < 3) return;
    var p: [6]Point = undefined;
    for (&p, 0..) |*v, i| v.* = poly[@min(i, poly.len - 1)];
    // The fans (p0 p1 p2) (p0 p2 p3) and (p0 p3 p4) (p0 p4 p5) are the quads' triangles 0-2-1 and 2-3-1 with the corners
    // taken in the order p1 p0 p2 p3 and p3 p0 p4 p5.
    const orders = [2][4]usize{ .{ 1, 0, 2, 3 }, .{ 3, 0, 4, 5 } };
    for (orders, 0..) |order, i| {
        for (order, 0..) |k, corner| {
            out[i].pos[corner] = p[k];
            out[i].src[corner] = .{
                texel(p[k][0], dst.x, dst.w, src.x, src.w),
                texel(p[k][1], dst.y, dst.h, src.y, src.h),
            };
        }
    }
}

// ---- tests ----

fn area(pieces: []const Piece) f64 {
    var sum: f64 = 0;
    for (pieces) |q| {
        // Triangles 0-2-1 and 2-3-1.
        for ([_][3]usize{ .{ 0, 2, 1 }, .{ 2, 3, 1 } }) |tri| {
            const a = q.pos[tri[0]];
            const b = q.pos[tri[1]];
            const c = q.pos[tri[2]];
            sum += @abs(@as(f64, (b[0] - a[0])) * (c[1] - a[1]) - @as(f64, (b[1] - a[1])) * (c[0] - a[0])) / 2;
        }
    }
    return sum;
}

fn run(fill: schema.Fill, node: draw.Rect, dst: draw.Rect, out: []Piece) void {
    cell(fill, node, dst, .{ .x = 0, .y = 0, .w = 16, .h = 16 }, out[0..piecesPerCell(fill)]);
}

test "a radial fill of a square keeps its amount of the area in both directions" {
    const node: draw.Rect = .{ .x = 10, .y = 20, .w = 40, .h = 40 };
    for ([_]bool{ true, false }) |clockwise| for ([_]f32{ 0, 0.25, 0.5, 0.75, 1 }) |amount| for ([_]f32{ 0, 90, -37 }) |start| {
        var out: [max_pieces]Piece = undefined;
        run(.{ .amount = amount, .start_angle = start, .clockwise = clockwise }, node, node, &out);
        try std.testing.expectApproxEqAbs(@as(f64, amount) * 1600, area(&out), 0.05);
    };
}

test "a bar fill keeps its amount of the area from each edge" {
    const node: draw.Rect = .{ .x = 0, .y = 0, .w = 30, .h = 10 };
    for ([_]schema.Fill.Shape{ .from_start, .from_end, .from_top, .from_bottom }) |kind| for ([_]f32{ 0, 0.25, 0.5, 0.75, 1 }) |amount| {
        var out: [1]Piece = undefined;
        run(.{ .amount = amount, .kind = kind }, node, node, &out);
        try std.testing.expectApproxEqAbs(@as(f64, amount) * 300, area(&out), 0.001);
    };
}

test "the amount is clamped, so a spring may overshoot" {
    const node: draw.Rect = .{ .x = 0, .y = 0, .w = 8, .h = 8 };
    var out: [4]Piece = undefined;
    run(.{ .amount = 1.4 }, node, node, &out);
    try std.testing.expectApproxEqAbs(@as(f64, 64), area(&out), 0.001);
    run(.{ .amount = -0.2 }, node, node, &out);
    try std.testing.expectEqual(@as(f64, 0), area(&out));
}

test "at an amount of one the first piece is the cell and its source exactly" {
    const dst: draw.Rect = .{ .x = 3.3, .y = 4.7, .w = 17.1, .h = 9.9 };
    const src: draw.Rect = .{ .x = 5, .y = 6, .w = 12.3, .h = 7.7 };
    for ([_]schema.Fill.Shape{ .radial, .from_start, .from_bottom }) |kind| {
        var out: [4]Piece = undefined;
        cell(.{ .kind = kind }, dst, dst, src, out[0..piecesPerCell(.{ .kind = kind })]);
        try std.testing.expectEqual([4][2]f32{
            .{ dst.x, dst.y },
            .{ dst.x + dst.w, dst.y },
            .{ dst.x, dst.y + dst.h },
            .{ dst.x + dst.w, dst.y + dst.h },
        }, out[0].pos);
        try std.testing.expectEqual([4][2]f32{
            .{ src.x, src.y },
            .{ src.x + src.w, src.y },
            .{ src.x, src.y + src.h },
            .{ src.x + src.w, src.y + src.h },
        }, out[0].src);
    }
}

test "the cells of a nine-slice leave no gap and no overlap" {
    const node: draw.Rect = .{ .x = 0, .y = 0, .w = 60, .h = 60 };
    const edges = [4]f32{ 0, 12, 48, 60 };
    for ([_]bool{ true, false }) |clockwise| for ([_]f32{ 0.1, 0.33, 0.5, 0.8 }) |amount| {
        const fill: schema.Fill = .{ .amount = amount, .start_angle = 20, .clockwise = clockwise };
        var whole: [4]Piece = undefined;
        run(fill, node, node, &whole);
        var sum: f64 = 0;
        for (0..3) |y| for (0..3) |x| {
            var out: [4]Piece = undefined;
            const dst: draw.Rect = .{ .x = edges[x], .y = edges[y], .w = edges[x + 1] - edges[x], .h = edges[y + 1] - edges[y] };
            run(fill, node, dst, &out);
            sum += area(&out);
        };
        try std.testing.expectApproxEqAbs(area(&whole), sum, 0.01);
    };
}

test "pieces keep the winding of the normal quad" {
    const node: draw.Rect = .{ .x = 0, .y = 0, .w = 20, .h = 20 };
    var out: [4]Piece = undefined;
    run(.{ .amount = 0.7, .start_angle = 33 }, node, node, &out);
    for (out) |q| for ([_][3]usize{ .{ 0, 2, 1 }, .{ 2, 3, 1 } }) |tri| {
        const a = q.pos[tri[0]];
        const b = q.pos[tri[1]];
        const c = q.pos[tri[2]];
        // The normal quad's triangle 0-2-1 has a negative signed area in y-down space.
        try std.testing.expect((b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]) <= 0.0001);
    };
}

test "source texels follow the destination" {
    const node: draw.Rect = .{ .x = 0, .y = 0, .w = 16, .h = 16 };
    var out: [1]Piece = undefined;
    run(.{ .amount = 0.5, .kind = .from_start }, node, node, &out);
    try std.testing.expectEqual(@as(f32, 8), out[0].src[1][0]);
    try std.testing.expectEqual(@as(f32, 16), out[0].src[2][1]);
}
