//! Hit testing uses the same transformed, snapped geometry as the display list.
const std = @import("std");
const tree = @import("tree.zig");
const paint = @import("paint.zig");

pub const Policy = struct {
    ptr: *anyopaque,
    accepts: *const fn (*anyopaque, tree.Id) bool,
    expose_children: *const fn (*anyopaque, tree.Id) bool,
};

pub fn hitTest(t: *const tree.Tree, x: f32, y: f32, policy: ?Policy) ?tree.Id {
    std.debug.assert(t.laid_out and t.layout_revision == t.revision);
    return if (visit(t, 0, .{}, x, y, policy)) |target| t.publicId(target.index) else null;
}

pub const LinkHit = struct { node: tree.Id, link: u16 };

pub fn linkAt(t: *const tree.Tree, x: f32, y: f32) ?LinkHit {
    return linkAtWithPolicy(t, x, y, null);
}

pub fn linkAtWithPolicy(t: *const tree.Tree, x: f32, y: f32, policy: ?Policy) ?LinkHit {
    std.debug.assert(t.laid_out and t.layout_revision == t.revision);
    const target = visit(t, 0, .{}, x, y, policy) orelse return null;
    const n = &t.nodes[target.index];
    const block = n.text_block orelse return null;
    if (n.p.alpha == 0) return null;
    const local = target.map.inverse(t, x, y);
    const local_x: f32 = @floatCast(local[0] - block.x);
    const local_y: f32 = @floatCast(local[1] - block.y);
    const engine = t.engine.?;
    const offset = for (block.lines(engine)) |line| {
        if (local_y < line.bottom) break block.line_alignment.offset(line);
    } else 0;
    const link = engine.linkAt(block.id, local_x - offset, local_y);
    return if (link != 0) .{ .node = t.publicId(target.index), .link = link } else null;
}

const Target = struct { index: tree.Index, map: paint.Paint };

fn visit(t: *const tree.Tree, index: tree.Index, scope: paint.Scope, x: f32, y: f32, policy: ?Policy) ?Target {
    const n = &t.nodes[index];
    if (scope.clip) |clip| if (!contains(clip, x, y)) return null;
    const painted = scope.enter(t, n) orelse return null;
    const public = t.publicId(index);
    // Under a host policy Gum's rule applies: only the screen root searches children outside its own rect.
    const gum_rule = policy != null and index != 0;
    const over_node = if (painted.map.rotated)
        paint.Ink.fromRect(n.rect).contains(painted.map, t, x, y)
    else
        contains(painted.bounds, x, y);
    const over_children = if (gum_rule)
        over_node
    else if (n.p.clip and !(index == 0 and t.has_safe_area_bleed))
        contains(painted.bounds, x, y)
    else
        n.subtree_ink.mightContain(painted.map, t, x, y);
    if (over_children and
        (policy == null or policy.?.expose_children(policy.?.ptr, public)))
    {
        const children = painted.childScope(scope.clip, n.p.clip);
        var child = n.last;
        while (child) |i| : (child = t.nodes[i].prev) {
            if (visit(t, i, children.forNode(t, &t.nodes[i]), x, y, policy)) |hit| return hit;
        }
    }
    const over = over_node or
        (n.text_block != null and n.own_ink.contains(painted.map, t, x, y));
    if (over and (policy == null or policy.?.accepts(policy.?.ptr, public)))
        return .{ .index = index, .map = painted.map };
    return null;
}

fn contains(r: @import("draw.zig").Rect, x: f32, y: f32) bool {
    return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
}
