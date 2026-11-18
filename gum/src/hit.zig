//! Hit-testing over a laid-out tree, after Gum's `InteractiveGue.DoUiActivityRecursively` (GumRuntime/InteractiveGue.cs).
//!
//! * A node is "over" when it is visible and the point is inside its rectangle (`RenderingLibrary.IPositionedSizedObject
//!   .HasCursorOver`: left/top inclusive, right/bottom exclusive). Invisible subtrees never hit.
//! * Children are searched last to first (topmost first) only when the node is over and `ExposeChildrenEvents` is set.
//!   A screen root searches its children even when the point is outside it (`RaiseChildrenEventsOutsideOfBounds`).
//! * The handler is the deepest node with `HasEvents`; a node handles the point itself only if no child did.
//! * Extension over Gum: a `ClipsChildren` node that is not over never lets a descendant hit, even a screen root.
//!
//! Disabled nodes still hit (Gum: they swallow the input but do not push or click); `isEnabled` gives the
//! recursive enabled state the controls check.

const std = @import("std");
const tree = @import("tree.zig");
const Node = tree.Node;

pub const Point = struct { x: f32, y: f32 };

/// The node that handles input at canvas point (`x`, `y`), or null.
pub fn hitTest(root: *Node, x: f32, y: f32) ?*Node {
    return visit(root, 0, 0, x, y);
}

fn visit(n: *Node, ox: f32, oy: f32, x: f32, y: f32) ?*Node {
    if (!n.p.visible) return null;
    const ax = ox + n.x;
    const ay = oy + n.y;
    const over = x >= ax and x < ax + n.w and y >= ay and y < ay + n.h;
    const outside_ok = n.is_screen and !n.p.clips;
    if ((over or outside_ok) and n.p.expose_children) {
        var i = n.children.items.len;
        while (i > 0) {
            i -= 1;
            if (visit(n.children.items[i], ax, ay, x, y)) |h| return h;
        }
    }
    if (over and n.p.has_events) return n;
    return null;
}

/// `InteractiveGue.IsEnabledRecursively`: the node and every ancestor are enabled.
pub fn isEnabled(n: *const Node) bool {
    var cur: ?*const Node = n;
    while (cur) |c| : (cur = c.parent) if (!c.p.enabled) return false;
    return true;
}

/// Absolute rectangle of a node in canvas pixels.
pub fn absRect(n: *const Node) struct { x: f32, y: f32, w: f32, h: f32 } {
    var x: f32 = 0;
    var y: f32 = 0;
    var cur: ?*const Node = n;
    while (cur) |c| : (cur = c.parent) {
        x += c.x;
        y += c.y;
    }
    return .{ .x = x, .y = y, .w = n.w, .h = n.h };
}

/// True when `ancestor` is `n` or one of its ancestors.
pub fn isWithin(n: *const Node, ancestor: *const Node) bool {
    var cur: ?*const Node = n;
    while (cur) |c| : (cur = c.parent) if (c == ancestor) return true;
    return false;
}
