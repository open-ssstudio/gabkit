//! Geometry shared by subtree ink, display-list emission, and hit testing.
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
    border: f64 = 1,

    pub fn compose(parent: Paint, n: *const Node) Paint {
        const p = n.paint;
        const dx = @as(f64, p.dx) + n.position_offset[0];
        const dy = @as(f64, p.dy) + n.position_offset[1];
        if (p.sx == 1 and p.sy == 1 and dx == 0 and dy == 0) return parent;
        const pivot_x = @as(f64, n.rect.x) + @as(f64, p.px) * n.rect.w;
        const pivot_y = @as(f64, n.rect.y) + @as(f64, p.py) * n.rect.h;
        return .{
            .sx = parent.sx * p.sx,
            .sy = parent.sy * p.sy,
            .dx = parent.dx + parent.sx * (pivot_x * (1 - @as(f64, p.sx)) + dx),
            .dy = parent.dy + parent.sy * (pivot_y * (1 - @as(f64, p.sy)) + dy),
            .border = parent.border * @min(@as(f64, p.sx), p.sy),
        };
    }

    pub fn canvasRect(map: Paint, r: draw.Rect) draw.Rect {
        return .{
            .x = @floatCast(@as(f64, r.x) * map.sx + map.dx),
            .y = @floatCast(@as(f64, r.y) * map.sy + map.dy),
            .w = @floatCast(@as(f64, r.w) * map.sx),
            .h = @floatCast(@as(f64, r.h) * map.sy),
        };
    }

    pub fn rect(map: Paint, t: *const Tree, r: draw.Rect) draw.Rect {
        const offset = layout.origin(t);
        const x = @as(f64, r.x) * map.sx + map.dx;
        const y = @as(f64, r.y) * map.sy + map.dy;
        const left = snap(x * t.scale + offset[0]);
        const top = snap(y * t.scale + offset[1]);
        const right = snap((x + @as(f64, r.w) * map.sx) * t.scale + offset[0]);
        const bottom = snap((y + @as(f64, r.h) * map.sy) * t.scale + offset[1]);
        return .{ .x = left, .y = top, .w = right - left, .h = bottom - top };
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
        return .{
            .left = ink.left * map.sx + map.dx,
            .top = ink.top * map.sy + map.dy,
            .right = ink.right * map.sx + map.dx,
            .bottom = ink.bottom * map.sy + map.dy,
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
        // Snapping an emitted edge can move it by half a device pixel.
        return r.left * t.scale + at[0] <= @as(f64, x) + 0.5 and
            r.right * t.scale + at[0] >= @as(f64, x) - 0.5 and
            r.top * t.scale + at[1] <= @as(f64, y) + 0.5 and
            r.bottom * t.scale + at[1] >= @as(f64, y) - 0.5;
    }

    pub fn contains(ink: Ink, map: Paint, t: *const Tree, x: f32, y: f32) bool {
        const at = layout.origin(t);
        const r = ink.transform(map);
        return x >= snap(r.left * t.scale + at[0]) and x < snap(r.right * t.scale + at[0]) and
            y >= snap(r.top * t.scale + at[1]) and y < snap(r.bottom * t.scale + at[1]);
    }
};

pub const Scope = struct {
    map: Paint = .{},
    clip: ?draw.Rect = null,

    pub fn enter(scope: Scope, t: *const Tree, n: *const Node) ?Painted {
        if (!n.p.visible) return null;
        const map = scope.map.compose(n);
        if (scope.clip) |clip| {
            if (clip.w <= 0 or clip.h <= 0 or !n.subtree_ink.overlaps(map, t, clip)) return null;
        }
        return .{ .map = map, .bounds = map.rect(t, n.rect) };
    }
};

const Painted = struct {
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
