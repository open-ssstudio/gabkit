//! Hit testing uses the same transformed, snapped geometry as the display list.
const std = @import("std");
const tree = @import("tree.zig");
const PaintScope = @import("emit.zig").PaintScope;

pub const Policy = struct {
    ptr: *anyopaque,
    accepts: *const fn (*anyopaque, tree.Id) bool,
    expose_children: *const fn (*anyopaque, tree.Id) bool,
};

pub fn hitTest(t: *const tree.Tree, x: f32, y: f32, policy: ?Policy) ?tree.Id {
    std.debug.assert(t.laid_out and t.layout_revision == t.revision);
    return visit(t, 0, .{}, x, y, policy);
}

fn visit(t: *const tree.Tree, index: tree.Index, scope: PaintScope, x: f32, y: f32, policy: ?Policy) ?tree.Id {
    const n = &t.nodes[index];
    const painted = scope.enter(t, n) orelse return null;
    const public = t.publicId(index);
    const r = painted.bounds;
    const over = x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
    const outside_ok = !n.p.clip and (policy == null or (index == 0 and t.document.kind == .screen));
    if ((over or outside_ok) and (policy == null or policy.?.expose_children(policy.?.ptr, public))) {
        const children = painted.childScope(scope.clip, n.p.clip);
        var child = n.last;
        while (child) |i| : (child = t.nodes[i].prev) {
            if (visit(t, i, children, x, y, policy)) |hit| return hit;
        }
    }
    if (over and (policy == null or policy.?.accepts(policy.?.ptr, public))) return public;
    return null;
}
