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
    if (scope.clip) |clip| if (!contains(clip, x, y)) return null;
    const painted = scope.enter(t, n) orelse return null;
    const public = t.publicId(index);
    // Under a host policy Gum's rule applies: only the screen root searches children outside its own rect.
    const gum_rule = policy != null and index != 0;
    const over_children = if (n.p.clip or gum_rule)
        contains(painted.bounds, x, y)
    else
        n.subtree_ink.mightContain(painted.map, t, x, y);
    if (over_children and
        (policy == null or policy.?.expose_children(policy.?.ptr, public)))
    {
        const children = painted.childScope(scope.clip, n.p.clip);
        var child = n.last;
        while (child) |i| : (child = t.nodes[i].prev) {
            if (visit(t, i, children, x, y, policy)) |hit| return hit;
        }
    }
    const over = contains(painted.bounds, x, y) or
        (n.text_block != null and n.own_ink.contains(painted.map, t, x, y));
    if (over and (policy == null or policy.?.accepts(policy.?.ptr, public))) return public;
    return null;
}

fn contains(r: @import("draw.zig").Rect, x: f32, y: f32) bool {
    return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
}
