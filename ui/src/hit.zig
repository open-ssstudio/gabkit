//! Hit testing uses layout geometry. A paint transform is visual only.
const std = @import("std");
const tree = @import("tree.zig");
const layout = @import("layout.zig");

pub const Policy = struct {
    ptr: *anyopaque,
    accepts: *const fn (*anyopaque, tree.Id) bool,
    expose_children: *const fn (*anyopaque, tree.Id) bool,
};

pub fn hitTest(t: *const tree.Tree, x: f32, y: f32, policy: ?Policy) ?tree.Id {
    std.debug.assert(t.laid_out and t.layout_revision == t.revision);
    const origin = layout.origin(t);
    return visit(t, 0, (x - origin[0]) / t.scale, (y - origin[1]) / t.scale, policy);
}

fn visit(t: *const tree.Tree, id: tree.Id, px: f32, py: f32, policy: ?Policy) ?tree.Id {
    const n = &t.nodes[id];
    if (!n.p.visible) return null;
    const x = px - n.position_offset[0];
    const y = py - n.position_offset[1];
    const public = t.publicId(id);
    const r = n.rect;
    const over = x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
    const outside_ok = !n.p.clip and (policy == null or (id == 0 and t.document.kind == .screen));
    if ((over or outside_ok) and (policy == null or policy.?.expose_children(policy.?.ptr, public))) {
        var child = n.last;
        while (child) |i| : (child = t.nodes[i].prev) {
            if (visit(t, i, x, y, policy)) |hit| return hit;
        }
    }
    if (over and (policy == null or policy.?.accepts(policy.?.ptr, public))) return public;
    return null;
}
