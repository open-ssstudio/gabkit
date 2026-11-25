//! Hit testing uses the same transformed, snapped geometry as the display list.
const std = @import("std");
const tree = @import("tree.zig");
const paint = @import("paint.zig");

pub const Policy = struct {
    ptr: *anyopaque,
    accepts: *const fn (*anyopaque, tree.Id) bool,
    expose_children: *const fn (*anyopaque, tree.Id) bool,
};

/// Which real hits keep a padded node from taking the tap. Without one every real hit does, except on the ancestors of
/// the padded node. A host that knows which nodes take input (`gk_ui_controls`) lets decorative nodes, such as a
/// backdrop or panel behind a small icon, give way to its padding.
pub const Blocks = struct {
    ptr: *anyopaque,
    blocks: *const fn (*anyopaque, tree.Id) bool,
};

pub fn hitTest(t: *const tree.Tree, x: f32, y: f32, policy: ?Policy) ?tree.Id {
    return hitTestWith(t, x, y, policy, null);
}

pub fn hitTestWith(t: *const tree.Tree, x: f32, y: f32, policy: ?Policy, blocks: ?Blocks) ?tree.Id {
    std.debug.assert(t.laid_out and t.layout_revision == t.revision);
    return if (find(t, x, y, policy, blocks)) |target| t.publicId(target.index) else null;
}

pub const LinkHit = struct { node: tree.Id, link: u16 };

pub fn linkAt(t: *const tree.Tree, x: f32, y: f32) ?LinkHit {
    return linkAtWithPolicy(t, x, y, null);
}

pub fn linkAtWithPolicy(t: *const tree.Tree, x: f32, y: f32, policy: ?Policy) ?LinkHit {
    std.debug.assert(t.laid_out and t.layout_revision == t.revision);
    const target = find(t, x, y, policy, null) orelse return null;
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

/// Two passes: the nodes' real rects first, then hit padding. A padded node's padding can win only against a real hit
/// that is behind it (painted before it, a descendant of the real hit included) and then only when that hit gives way:
/// it is an ancestor of the padded node, or `blocks` says the node takes no input (a backdrop, a panel, the root). A real
/// hit in front of the padded node always wins, so padding never clicks through an overlay, and a padded sibling never
/// takes a tap that lands on another node's real rect. The padding is not part of any ink: the second pass searches
/// only the subtrees that have a padded node (`Node.hit_padded`), inside the same clip and culling.
fn find(t: *const tree.Tree, x: f32, y: f32, policy: ?Policy, blocks: ?Blocks) ?Target {
    var pass1: Search = .{};
    const real = visit(t, 0, .{}, x, y, policy, &pass1);
    const solid = if (real) |r| if (blocks) |b| b.blocks(b.ptr, t.publicId(r.index)) else true else false;
    if (real) |r| if (solid and !t.nodes[r.index].hit_padded) return r;
    if (!t.nodes[0].hit_padded) return real;
    var pass2: Search = .{
        .padded = true,
        // A real hit that blocks only gives way to the padded nodes below it.
        .below = if (real) |r| if (solid) r.index else null else null,
        // Front to back, the padded nodes before the real hit are in front of it; from the real hit on, they are behind.
        .stop_at = if (real) |r| r.index else null,
    };
    return visit(t, 0, .{}, x, y, policy, &pass2) orelse real;
}

const Search = struct {
    /// The second pass: only padded nodes can be found.
    padded: bool = false,
    /// Only padded nodes below this one can be found.
    below: ?tree.Index = null,
    /// The real hit: the walk ends when it reaches it.
    stop_at: ?tree.Index = null,
    stopped: bool = false,
};

fn isBelow(t: *const tree.Tree, index: tree.Index, ancestor: tree.Index) bool {
    var at = t.nodes[index].parent;
    while (at) |i| : (at = t.nodes[i].parent) if (i == ancestor) return true;
    return false;
}

fn visit(t: *const tree.Tree, index: tree.Index, scope: paint.Scope, x: f32, y: f32, policy: ?Policy, search: *Search) ?Target {
    const n = &t.nodes[index];
    const padded = search.padded;
    if (padded and !n.hit_padded) {
        // Nothing padded here, but the real hit may be: the walk must still end when it passes it.
        if (search.stop_at) |h| if (h == index or isBelow(t, h, index)) {
            search.stopped = true;
        };
        return null;
    }
    if (scope.clip) |clip| if (!contains(clip, x, y)) return null;
    const painted = scope.enter(t, n) orelse return null;
    const public = t.publicId(index);
    // Under a host policy Gum's rule applies: only the screen root searches children outside its own rect. A padded
    // node's padding outside its parent's rect is therefore unreachable under that policy.
    const gum_rule = policy != null and index != 0;
    // Hit padding widens only the node's own target (second pass): children keep their painted bounds and clip.
    const pad: [2]f32 = if (padded) n.p.hit_padding else .{ 0, 0 };
    const grown = pad[0] != 0 or pad[1] != 0;
    const hit_rect: @import("draw.zig").Rect = if (grown)
        .{ .x = n.rect.x - pad[0], .y = n.rect.y - pad[1], .w = n.rect.w + 2 * pad[0], .h = n.rect.h + 2 * pad[1] }
    else
        n.rect;
    const over_node = if (painted.map.rotated)
        paint.Ink.fromRect(hit_rect).contains(painted.map, t, x, y)
    else if (grown)
        contains(painted.map.scissor(t, hit_rect), x, y)
    else
        contains(painted.bounds, x, y);
    const over_children = if (gum_rule)
        over_node
    else if (n.p.clip and !(index == 0 and t.has_safe_area_bleed))
        contains(painted.bounds, x, y)
    else if (padded)
        // A padded descendant may reach beyond the subtree's ink: the walk is bounded by the subtree flag instead.
        true
    else
        n.subtree_ink.mightContain(painted.map, t, x, y);
    if (over_children and
        (policy == null or policy.?.expose_children(policy.?.ptr, public)))
    {
        const children = painted.childScope(scope.clip, n.p.clip);
        var child = n.last;
        while (child) |i| : (child = t.nodes[i].prev) {
            if (visit(t, i, children.forNode(t, &t.nodes[i]), x, y, policy, search)) |hit| return hit;
            if (search.stopped) return null;
        }
    }
    if (padded) {
        // The descendants are done: from the real hit on, what is left is behind it.
        if (search.stop_at == index) {
            search.stopped = true;
            return null;
        }
        const over = grown and over_node and (search.below == null or isBelow(t, index, search.below.?));
        if (over and (policy == null or policy.?.accepts(policy.?.ptr, public)))
            return .{ .index = index, .map = painted.map };
        return null;
    }
    const over = over_node or (n.text_block != null and n.own_ink.contains(painted.map, t, x, y));
    if (over and (policy == null or policy.?.accepts(policy.?.ptr, public)))
        return .{ .index = index, .map = painted.map };
    return null;
}

fn contains(r: @import("draw.zig").Rect, x: f32, y: f32) bool {
    return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
}
