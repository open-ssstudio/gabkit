//! Geometry shared by subtree ink, display-list emission, and hit testing.
const std = @import("std");
const schema = @import("schema.zig");
const draw = @import("draw.zig");
const layout = @import("layout.zig");
const tree = @import("tree.zig");
const Tree = tree.Tree;
const Node = tree.Node;

pub const Paint = struct {
    sx: f64 = 1,
    sy: f64 = 1,
    dx: f64 = 0,
    dy: f64 = 0,
    xy: f64 = 0,
    yx: f64 = 0,
    border: f64 = 1,
    rotated: bool = false,
    tint: draw.Color = .white,

    pub fn compose(ancestor: Paint, n: *const Node, rtl: bool) Paint {
        var parent = ancestor;
        if (!schema.equal(n.paint.tint, draw.Color.white))
            parent.tint = ancestor.tint.multiply(n.paint.tint);
        const p = n.paint;
        const dx = @as(f64, p.dx) + n.position_offset[0];
        const dy = @as(f64, p.dy) + n.position_offset[1];
        // Rotations around the same pivot add. Reduce each first to retain small animation angles.
        const authored = if (n.p.rotation == 0) 0 else @rem(@as(f64, n.p.rotation), 360);
        const runtime = if (p.rotation == 0) 0 else @rem(@as(f64, p.rotation), 360);
        const combined = authored + runtime;
        const angle = if (@abs(combined) == 360) 0 else combined;
        const pivoted = p.pivot != null and authored != 0;
        if (angle == 0 and p.sx == 1 and p.sy == 1 and dx == 0 and dy == 0 and !pivoted) return parent;
        if (parent.rotated or angle != 0 or pivoted) {
            const sc = sinCos(angle);
            const sin = sc[0];
            const cos = sc[1];
            // The turn times the stretch: on the node's own axes the stretch comes first (R * S), on the parent's axes
            // it comes after the turn (S * R), which shears a turned node.
            const xx = cos * p.sx;
            const xy = sin * (if (p.parent_axes) p.sx else p.sy);
            const yx = -sin * (if (p.parent_axes) p.sy else p.sx);
            const yy = cos * p.sy;
            const pivot_x: f64 = n.p.pivot[0];
            const x = @as(f64, n.rect.x) + (if (rtl) 1 - pivot_x else pivot_x) * n.rect.w;
            const y = @as(f64, n.rect.y) + @as(f64, n.p.pivot[1]) * n.rect.h;
            var tx: f64 = undefined;
            var ty: f64 = undefined;
            if (p.pivot) |pv| {
                // The authored turn moves the paint pivot about the authored one, then the whole map turns about it.
                const qx = @as(f64, n.rect.x) + @as(f64, pv[0]) * n.rect.w;
                const qy = @as(f64, n.rect.y) + @as(f64, pv[1]) * n.rect.h;
                const a = sinCos(authored);
                const rx = a[1] * (qx - x) + a[0] * (qy - y);
                const ry = -a[0] * (qx - x) + a[1] * (qy - y);
                tx = x + rx - (xx * qx + xy * qy) + dx;
                ty = y + ry - (yx * qx + yy * qy) + dy;
            } else if (p.parent_axes) {
                // Turn about the node's authored pivot, then stretch about the centre where the turn put it.
                const cx = @as(f64, n.rect.x) + 0.5 * n.rect.w;
                const cy = @as(f64, n.rect.y) + 0.5 * n.rect.h;
                const rx = cos * (cx - x) + sin * (cy - y);
                const ry = -sin * (cx - x) + cos * (cy - y);
                tx = x + rx - (xx * cx + xy * cy) + dx;
                ty = y + ry - (yx * cx + yy * cy) + dy;
            } else {
                // Scale about the centre, then rotate about the node's authored pivot.
                const scale_dx = (@as(f64, n.rect.x) + 0.5 * n.rect.w) * (1 - @as(f64, p.sx));
                const scale_dy = (@as(f64, n.rect.y) + 0.5 * n.rect.h) * (1 - @as(f64, p.sy));
                tx = x * (1 - cos) - y * sin + cos * scale_dx + sin * scale_dy + dx;
                ty = y * (1 - cos) + x * sin - sin * scale_dx + cos * scale_dy + dy;
            }
            return .{
                .sx = parent.sx * xx + parent.xy * yx,
                .sy = parent.yx * xy + parent.sy * yy,
                .xy = parent.sx * xy + parent.xy * yy,
                .yx = parent.yx * xx + parent.sy * yx,
                .dx = parent.sx * tx + parent.xy * ty + parent.dx,
                .dy = parent.yx * tx + parent.sy * ty + parent.dy,
                .border = parent.border * @min(@as(f64, @abs(p.sx)), @abs(p.sy)),
                .rotated = true,
                .tint = parent.tint,
            };
        }
        const fx: f64 = if (p.pivot) |pv| pv[0] else 0.5;
        const fy: f64 = if (p.pivot) |pv| pv[1] else 0.5;
        const pivot_x = @as(f64, n.rect.x) + fx * n.rect.w;
        const pivot_y = @as(f64, n.rect.y) + fy * n.rect.h;
        return .{
            .sx = parent.sx * p.sx,
            .sy = parent.sy * p.sy,
            .dx = parent.dx + parent.sx * (pivot_x * (1 - @as(f64, p.sx)) + dx),
            .dy = parent.dy + parent.sy * (pivot_y * (1 - @as(f64, p.sy)) + dy),
            .border = parent.border * @min(@as(f64, @abs(p.sx)), @abs(p.sy)),
            .tint = parent.tint,
        };
    }

    /// Sine and cosine of an angle in degrees. Gum's positive angles turn the local X axis toward screen up.
    fn sinCos(angle: f64) [2]f64 {
        const radians = angle * (std.math.pi / 180.0);
        const cardinal = @rem(angle, 90) == 0;
        return if (cardinal) .{ @round(@sin(radians)), @round(@cos(radians)) } else .{ @sin(radians), @cos(radians) };
    }

    pub fn inverse(map: Paint, t: *const Tree, x: f32, y: f32) [2]f64 {
        const at = layout.origin(t);
        const px = (@as(f64, x) - at[0]) / t.scale - map.dx;
        const py = (@as(f64, y) - at[1]) / t.scale - map.dy;
        if (!map.rotated) return .{ px / map.sx, py / map.sy };
        const det = map.determinant();
        return .{ (map.sy * px - map.xy * py) / det, (map.sx * py - map.yx * px) / det };
    }

    fn determinant(map: Paint) f64 {
        return map.sx * map.sy - map.xy * map.yx;
    }

    pub fn minScale(map: Paint) f64 {
        if (!map.rotated) return @min(@abs(map.sx), @abs(map.sy));
        const a = map.sx * map.sx + map.yx * map.yx;
        const b = map.xy * map.xy + map.sy * map.sy;
        const cross = map.sx * map.xy + map.yx * map.sy;
        const difference = a - b;
        const max_scale = @sqrt((a + b + @sqrt(difference * difference + 4 * cross * cross)) / 2);
        // The determinant gives the product of the singular values without subtracting nearly equal squares.
        return @abs(map.determinant()) / max_scale;
    }

    pub fn affine(map: Paint, t: *const Tree, origin: draw.Rect) ?draw.Affine {
        if (!map.rotated) {
            if (map.sx > 0 and map.sy > 0) return null;
            return .{
                .xx = if (map.sx < 0) -1 else 1,
                .yy = if (map.sy < 0) -1 else 1,
                .xy = 0,
                .yx = 0,
                .dx = 0,
                .dy = 0,
                .snapped = true,
            };
        }
        const at = layout.origin(t);
        const x = @as(f64, origin.x) * map.sx + @as(f64, origin.y) * map.xy + map.dx;
        const y = @as(f64, origin.x) * map.yx + @as(f64, origin.y) * map.sy + map.dy;
        return .{
            .xx = @floatCast(map.sx),
            .xy = @floatCast(map.xy),
            .yx = @floatCast(map.yx),
            .yy = @floatCast(map.sy),
            .dx = @floatCast(x * t.scale + at[0]),
            .dy = @floatCast(y * t.scale + at[1]),
        };
    }

    pub fn destination(map: Paint, t: *const Tree, r: draw.Rect) draw.Rect {
        if (!map.rotated) {
            var bounds = map.scissor(t, r);
            // Keep positive extents in paint order. The affine reflects the snapped vertices.
            if (map.sx < 0) bounds.x = -bounds.x - bounds.w;
            if (map.sy < 0) bounds.y = -bounds.y - bounds.h;
            return bounds;
        }
        return .{ .x = r.x * t.scale, .y = r.y * t.scale, .w = r.w * t.scale, .h = r.h * t.scale };
    }

    pub fn canvasRect(map: Paint, r: draw.Rect) draw.Rect {
        if (map.rotated) {
            const ink = Ink.fromRect(r).transform(map);
            return .{ .x = @floatCast(ink.left), .y = @floatCast(ink.top), .w = @floatCast(ink.right - ink.left), .h = @floatCast(ink.bottom - ink.top) };
        }
        return .{
            .x = @floatCast((@as(f64, r.x) + if (map.sx < 0) r.w else 0) * map.sx + map.dx),
            .y = @floatCast((@as(f64, r.y) + if (map.sy < 0) r.h else 0) * map.sy + map.dy),
            .w = @floatCast(@as(f64, r.w) * @abs(map.sx)),
            .h = @floatCast(@as(f64, r.h) * @abs(map.sy)),
        };
    }

    pub fn scissor(map: Paint, t: *const Tree, r: draw.Rect) draw.Rect {
        const offset = layout.origin(t);
        if (map.rotated) {
            if (r.w <= 0 or r.h <= 0) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
            const ink = Ink.fromRect(r).transform(map);
            const left: f32 = @floatCast(@floor(ink.left * t.scale + offset[0]));
            const top: f32 = @floatCast(@floor(ink.top * t.scale + offset[1]));
            const right: f32 = @floatCast(@ceil(ink.right * t.scale + offset[0]));
            const bottom: f32 = @floatCast(@ceil(ink.bottom * t.scale + offset[1]));
            return .{ .x = left, .y = top, .w = right - left, .h = bottom - top };
        }
        const x = @as(f64, r.x) * map.sx + map.dx;
        const y = @as(f64, r.y) * map.sy + map.dy;
        const left = snap(x * t.scale + offset[0]);
        const top = snap(y * t.scale + offset[1]);
        const right = snap((x + @as(f64, r.w) * map.sx) * t.scale + offset[0]);
        const bottom = snap((y + @as(f64, r.h) * map.sy) * t.scale + offset[1]);
        return .{
            .x = if (map.sx < 0) right else left,
            .y = if (map.sy < 0) bottom else top,
            .w = if (map.sx < 0) left - right else right - left,
            .h = if (map.sy < 0) top - bottom else bottom - top,
        };
    }
};

fn snap(value: f64) f32 {
    return @floatCast(@floor(value + 0.5));
}

// Canvas-space edges before the node's own paint transform. Keep edges in f64
// so accumulating descendant transforms does not round inward at clip boundaries.
pub const Ink = struct {
    left: f64 = 0,
    top: f64 = 0,
    right: f64 = 0,
    bottom: f64 = 0,

    pub fn fromRect(r: draw.Rect) Ink {
        return .{
            .left = r.x,
            .top = r.y,
            .right = @as(f64, r.x) + r.w,
            .bottom = @as(f64, r.y) + r.h,
        };
    }

    pub fn include(ink: *Ink, other: Ink) void {
        ink.* = .{
            .left = @min(ink.left, other.left),
            .top = @min(ink.top, other.top),
            .right = @max(ink.right, other.right),
            .bottom = @max(ink.bottom, other.bottom),
        };
    }

    pub fn transform(ink: Ink, map: Paint) Ink {
        if (map.rotated) {
            const x0 = ink.left * map.sx;
            const x1 = ink.right * map.sx;
            const x2 = ink.top * map.xy;
            const x3 = ink.bottom * map.xy;
            const y0 = ink.left * map.yx;
            const y1 = ink.right * map.yx;
            const y2 = ink.top * map.sy;
            const y3 = ink.bottom * map.sy;
            return .{
                .left = @min(x0, x1) + @min(x2, x3) + map.dx,
                .top = @min(y0, y1) + @min(y2, y3) + map.dy,
                .right = @max(x0, x1) + @max(x2, x3) + map.dx,
                .bottom = @max(y0, y1) + @max(y2, y3) + map.dy,
            };
        }
        return .{
            .left = (if (map.sx < 0) ink.right else ink.left) * map.sx + map.dx,
            .top = (if (map.sy < 0) ink.bottom else ink.top) * map.sy + map.dy,
            .right = (if (map.sx < 0) ink.left else ink.right) * map.sx + map.dx,
            .bottom = (if (map.sy < 0) ink.top else ink.bottom) * map.sy + map.dy,
        };
    }

    pub fn overlaps(ink: Ink, map: Paint, t: *const Tree, clip: draw.Rect) bool {
        const at = layout.origin(t);
        const r = ink.transform(map);
        // Compare continuous ink with the snapped clip. Snapping a bound built
        // bottom-up can round a half-pixel differently than the emitted quad.
        return r.left * t.scale + at[0] < @as(f64, clip.x) + clip.w and
            r.right * t.scale + at[0] > clip.x and
            r.top * t.scale + at[1] < @as(f64, clip.y) + clip.h and
            r.bottom * t.scale + at[1] > clip.y;
    }

    pub fn mightContain(ink: Ink, map: Paint, t: *const Tree, x: f32, y: f32) bool {
        const at = layout.origin(t);
        const r = ink.transform(map);
        // A descendant's outward-rounded scissor can extend just under one pixel beyond continuous ink.
        return r.left * t.scale + at[0] <= @as(f64, x) + 1 and
            r.right * t.scale + at[0] >= @as(f64, x) - 1 and
            r.top * t.scale + at[1] <= @as(f64, y) + 1 and
            r.bottom * t.scale + at[1] >= @as(f64, y) - 1;
    }

    pub fn contains(ink: Ink, map: Paint, t: *const Tree, x: f32, y: f32) bool {
        if (map.rotated) {
            const local = map.inverse(t, x, y);
            return local[0] >= ink.left and local[0] < ink.right and local[1] >= ink.top and local[1] < ink.bottom;
        }
        const at = layout.origin(t);
        const r = ink.transform(map);
        return x >= snap(r.left * t.scale + at[0]) and x < snap(r.right * t.scale + at[0]) and
            y >= snap(r.top * t.scale + at[1]) and y < snap(r.bottom * t.scale + at[1]);
    }
};

pub const Scope = struct {
    map: Paint = .{},
    clip: ?draw.Rect = null,

    pub fn forNode(scope: Scope, t: *const Tree, n: *const Node) Scope {
        if (!t.ignoresSafeArea(n)) return scope;
        const reference = t.reference;
        var canvas = (Paint{}).scissor(t, .{ .x = 0, .y = 0, .w = reference[0], .h = reference[1] });
        const pixels = t.view.?.pixels;
        canvas.w = @min(canvas.w, pixels[0] - canvas.x);
        canvas.h = @min(canvas.h, pixels[1] - canvas.y);
        return .{ .map = scope.map, .clip = canvas };
    }

    pub fn enter(scope: Scope, t: *const Tree, n: *const Node) ?Painted {
        if (!n.p.visible) return null;
        const map = scope.map.compose(n, t.view.?.rtl);
        if (scope.clip) |clip| {
            if (clip.w <= 0 or clip.h <= 0 or !n.subtree_ink.overlaps(map, t, clip)) return null;
        }
        return .{ .map = map, .bounds = map.scissor(t, n.rect) };
    }
};

pub const Painted = struct {
    map: Paint,
    bounds: draw.Rect,

    pub fn childScope(p: Painted, clip: ?draw.Rect, clips: bool) Scope {
        if (!clips) return .{ .map = p.map, .clip = clip };
        const parent = clip orelse return .{ .map = p.map, .clip = p.bounds };
        const left = @max(parent.x, p.bounds.x);
        const top = @max(parent.y, p.bounds.y);
        const right = @min(parent.x + parent.w, p.bounds.x + p.bounds.w);
        const bottom = @min(parent.y + parent.h, p.bounds.y + p.bounds.h);
        return .{ .map = p.map, .clip = .{ .x = left, .y = top, .w = right - left, .h = bottom - top } };
    }
};

pub const PatchScope = union(enum) { active: Scope, covered, rebuild };

test "sheared paint uses its narrowest scale for SDF" {
    const c = @sqrt(@as(f64, 0.5));
    const map: Paint = .{ .sx = 10 * c, .xy = 10 * c, .yx = -0.1 * c, .sy = 0.1 * c, .rotated = true };
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), map.minScale(), 0.0001);
}
