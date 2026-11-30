//! The Profiler's call tree: one frame's timeline zones on one lane, merged by name under the same parent. Each node has
//! its total, self (total minus its children) and call count. Fixed capacity: one node per event at most, plus the
//! root, so a frame never overflows it. Nothing allocates.
const std = @import("std");
const capture = @import("../profile_capture.zig");
const max_events = @import("../profile_timeline.zig").max_events;

pub const none = std.math.maxInt(u16);
/// The root and one node per event at most.
pub const capacity = max_events + 1;
/// Zone depths are a `u8`, so a containment chain is at most this deep (with the root, for a walk of the tree).
pub const max_depth = 257;

pub const Node = struct {
    name: u16,
    parent: u16 = none,
    /// The root's children have depth 0.
    depth: u16 = 0,
    total_ns: u64 = 0,
    self_ns: u64 = 0,
    calls: u32 = 0,
    /// The zone is the present wait: idle time until the swapchain is free, not work.
    wait: bool = false,
    /// Wait time in this node's subtree, itself included.
    waited_ns: u64 = 0,
    /// A hash of the name path from the root: the key that keeps a node's expansion across frames.
    path: u64 = 0,
    /// The node's children in `Tree.kids`, by total, the largest first.
    kids_begin: u16 = 0,
    kids_len: u16 = 0,
    /// The children while building, in the order they were made.
    first: u16 = none,
    next: u16 = none,

    /// Total time without waiting: what the hottest path follows.
    pub fn work(n: Node) u64 {
        return n.total_ns -| n.waited_ns;
    }
};

pub const Tree = struct {
    /// `nodes[0]` is the root (no name); a parent always precedes its children.
    nodes: [capacity]Node = undefined,
    len: u16 = 0,
    kids: [capacity]u16 = undefined,
    /// The tree node of each event of the last `build` (`none` for events of other lanes or kinds).
    event_node: [max_events]u16 = undefined,
    /// Event positions, sorted by start; scratch for `build`.
    order: [max_events]u16 = undefined,

    pub fn root(t: *const Tree) *const Node {
        return &t.nodes[0];
    }

    pub fn children(t: *const Tree, n: *const Node) []const u16 {
        return t.kids[n.kids_begin..][0..n.kids_len];
    }

    /// Builds the tree of the zones of `events` on lane `thread`. A zone's parent is the closest enclosing zone of a
    /// smaller depth; `wait_name` (the present wait's name id) marks wait nodes.
    pub fn build(t: *Tree, events: []const capture.Event, thread: u8, wait_name: ?u16) void {
        std.debug.assert(events.len <= max_events);
        t.nodes[0] = .{ .name = none, .depth = 0 };
        t.len = 1;
        var count: usize = 0;
        for (events, 0..) |e, i| {
            t.event_node[i] = none;
            if (e.kind != .zone or e.thread != thread) continue;
            t.order[count] = @intCast(i);
            count += 1;
        }
        std.mem.sort(u16, t.order[0..count], events, startsFirst);
        // The open zones, outermost first: their event and tree node.
        var open: [max_depth]struct { event: u16, node: u16 } = undefined;
        var depth: usize = 0;
        for (t.order[0..count]) |i| {
            const e = events[i];
            while (depth > 0 and !encloses(events[open[depth - 1].event], e)) depth -= 1;
            const parent: u16 = if (depth > 0) open[depth - 1].node else 0;
            const node = t.child(parent, e.name, wait_name);
            const n = &t.nodes[node];
            n.total_ns +|= e.end_ns -| e.start_ns;
            n.calls += 1;
            t.event_node[i] = node;
            open[depth] = .{ .event = i, .node = node };
            depth += 1;
        }
        // Children follow their parents: one backwards pass sums them up.
        var i = t.len;
        while (i > 1) {
            i -= 1;
            const n = &t.nodes[i];
            // A wait zone is all wait, whatever it holds.
            if (n.wait) n.waited_ns = n.total_ns;
            n.self_ns = n.total_ns -| n.self_ns;
            const p = &t.nodes[n.parent];
            // `self_ns` holds the children's total until the parent's turn.
            p.self_ns +|= n.total_ns;
            p.waited_ns +|= n.waited_ns;
        }
        t.nodes[0].total_ns = t.nodes[0].self_ns;
        t.nodes[0].self_ns = 0;
        t.sortKids();
    }

    /// The child of `parent` named `name`, made when it is new.
    fn child(t: *Tree, parent: u16, name: u16, wait_name: ?u16) u16 {
        var i = t.nodes[parent].first;
        while (i != none) : (i = t.nodes[i].next) {
            if (t.nodes[i].name == name) return i;
        }
        std.debug.assert(t.len < capacity);
        const p = &t.nodes[parent];
        const made = t.len;
        t.nodes[made] = .{
            .name = name,
            .parent = parent,
            .depth = if (parent == 0) 0 else p.depth + 1,
            .wait = wait_name != null and name == wait_name.?,
            .path = std.hash.Wyhash.hash(p.path, std.mem.asBytes(&name)),
            .next = p.first,
        };
        p.first = made;
        t.len += 1;
        return made;
    }

    /// Groups the children by parent in `kids`, then orders each group by total, the largest first.
    fn sortKids(t: *Tree) void {
        for (t.nodes[0..t.len]) |*n| n.kids_len = 0;
        for (t.nodes[1..t.len]) |n| t.nodes[n.parent].kids_len += 1;
        var at: u16 = 0;
        for (t.nodes[0..t.len]) |*n| {
            n.kids_begin = at;
            at += n.kids_len;
            n.kids_len = 0;
        }
        for (t.nodes[1..t.len], 1..) |n, i| {
            const p = &t.nodes[n.parent];
            t.kids[p.kids_begin + p.kids_len] = @intCast(i);
            p.kids_len += 1;
        }
        for (t.nodes[0..t.len]) |n| std.mem.sort(u16, t.kids[n.kids_begin..][0..n.kids_len], t, byTotal);
    }

    fn byTotal(t: *const Tree, a: u16, b: u16) bool {
        const x = t.nodes[a];
        const y = t.nodes[b];
        if (x.total_ns != y.total_ns) return x.total_ns > y.total_ns;
        return a < b;
    }

    /// The hottest child of `n` by work (wait excluded), or null when no child does work.
    pub fn hottest(t: *const Tree, n: *const Node) ?u16 {
        var best: ?u16 = null;
        for (t.children(n)) |k| {
            if (t.nodes[k].work() == 0) continue;
            if (best == null or t.nodes[k].work() > t.nodes[best.?].work()) best = k;
        }
        return best;
    }
};

fn startsFirst(events: []const capture.Event, a: u16, b: u16) bool {
    const x = events[a];
    const y = events[b];
    if (x.start_ns != y.start_ns) return x.start_ns < y.start_ns;
    if (x.end_ns != y.end_ns) return x.end_ns > y.end_ns;
    if (x.depth != y.depth) return x.depth < y.depth;
    return a < b;
}

fn encloses(outer: capture.Event, inner: capture.Event) bool {
    return outer.depth < inner.depth and outer.start_ns <= inner.start_ns and inner.end_ns <= outer.end_ns;
}

fn zone(name: u16, depth: u8, start: u64, end: u64) capture.Event {
    return .{ .name = name, .depth = depth, .start_ns = start, .end_ns = end };
}

fn find(t: *const Tree, parent: u16, name: u16) ?u16 {
    for (t.children(&t.nodes[parent])) |k| if (t.nodes[k].name == name) return k;
    return null;
}

test "devtools panel call tree merges siblings by name and computes self time" {
    var t: Tree = .{};
    // frame [0,100] > tick [0,30] > update [5,25]; tick [40,60] > update [45,50]; draw [60,100] > wait [70,95]
    const events = [_]capture.Event{
        zone(1, 0, 0, 100), zone(2, 1, 0, 30),  zone(3, 2, 5, 25),  zone(2, 1, 40, 60),
        zone(3, 2, 45, 50), zone(4, 1, 60, 100), zone(9, 2, 70, 95),
        // Another lane and a mark: ignored.
        .{ .name = 5, .thread = 1, .start_ns = 0, .end_ns = 50 },
        .{ .name = 6, .kind = .mark, .start_ns = 1, .end_ns = 1 },
    };
    t.build(&events, 0, 9);
    try std.testing.expectEqual(@as(u16, 6), t.len);
    const frame_at = find(&t, 0, 1).?;
    const frame = &t.nodes[frame_at];
    try std.testing.expectEqual(@as(u64, 100), frame.total_ns);
    try std.testing.expectEqual(@as(u64, 100 - 50 - 40), frame.self_ns);
    try std.testing.expectEqual(@as(u64, 25), frame.waited_ns);
    try std.testing.expectEqual(@as(u64, 75), frame.work());
    const tick = &t.nodes[find(&t, frame_at, 2).?];
    try std.testing.expectEqual(@as(u32, 2), tick.calls);
    try std.testing.expectEqual(@as(u64, 50), tick.total_ns);
    try std.testing.expectEqual(@as(u64, 25), tick.self_ns);
    const update = &t.nodes[find(&t, find(&t, frame_at, 2).?, 3).?];
    try std.testing.expectEqual(@as(u32, 2), update.calls);
    try std.testing.expectEqual(@as(u64, 25), update.self_ns);
    try std.testing.expectEqual(@as(u16, 2), update.depth);
    // Sorted by total: tick (50) before draw (40); the wait node is marked and draw's work leaves it out.
    const kids = t.children(frame);
    try std.testing.expectEqual(@as(u16, 2), t.nodes[kids[0]].name);
    try std.testing.expectEqual(@as(u16, 4), t.nodes[kids[1]].name);
    const wait = &t.nodes[find(&t, kids[1], 9).?];
    try std.testing.expect(wait.wait);
    try std.testing.expectEqual(@as(u64, 15), t.nodes[kids[1]].work());
    // The hottest path follows work: tick (50) over draw (15).
    try std.testing.expectEqual(kids[0], t.hottest(frame).?);
    // Paths are per name path, not per node position.
    try std.testing.expect(tick.path != update.path);
    try std.testing.expectEqual(frame_at, t.event_node[0]);
    try std.testing.expectEqual(none, t.event_node[7]);
}

test "devtools panel call tree holds a full frame of distinct zones" {
    var t: Tree = .{};
    var events: [max_events]capture.Event = undefined;
    // A chain as deep as the depth allows, then flat siblings: every event its own node.
    for (&events, 0..) |*e, i| {
        const d: u8 = @intCast(@min(i, 255));
        e.* = zone(@intCast(i), d, i, 10_000 - i);
    }
    t.build(&events, 0, null);
    try std.testing.expectEqual(@as(u16, capacity), t.len);
    var deepest: u16 = 0;
    for (t.nodes[1..t.len]) |n| deepest = @max(deepest, n.depth);
    try std.testing.expectEqual(@as(u16, 255), deepest);
    // Rebuilding with nothing leaves only the root.
    t.build(&.{}, 0, null);
    try std.testing.expectEqual(@as(u16, 1), t.len);
    try std.testing.expectEqual(@as(u16, 0), t.root().kids_len);
}

test "devtools panel call tree keeps overlapping siblings apart and never wraps a self time" {
    var t: Tree = .{};
    // frame [0,100] > a [0,70] > x [10,20]; b [30,100] overlaps a at the same depth > y [40,50] (inside both by time).
    const events = [_]capture.Event{
        zone(1, 0, 0, 100), zone(2, 1, 0, 70), zone(4, 2, 10, 20), zone(3, 1, 30, 100), zone(5, 2, 40, 50),
    };
    t.build(&events, 0, null);
    const frame_at = find(&t, 0, 1).?;
    const a = find(&t, frame_at, 2).?;
    const b = find(&t, frame_at, 3).?;
    // A zone of the same depth never encloses another: b is a's sibling, and y goes under the zone open when it starts.
    try std.testing.expectEqual(frame_at, t.nodes[b].parent);
    try std.testing.expect(find(&t, b, 5) != null);
    try std.testing.expect(find(&t, a, 5) == null);
    try std.testing.expect(find(&t, a, 4) != null);
    // The children's 140 ns exceed the frame's 100: its self time saturates at zero.
    try std.testing.expectEqual(@as(u64, 100), t.nodes[frame_at].total_ns);
    try std.testing.expectEqual(@as(u64, 0), t.nodes[frame_at].self_ns);
    try std.testing.expectEqual(@as(u64, 60), t.nodes[a].self_ns);
    try std.testing.expectEqual(@as(u64, 60), t.nodes[b].self_ns);
}

test "devtools panel call tree counts a wait inside a wait once" {
    var t: Tree = .{};
    // frame [0,100] > present [10,90] (wait) > present [20,30] (wait, nested)
    const events = [_]capture.Event{ zone(1, 0, 0, 100), zone(9, 1, 10, 90), zone(9, 2, 20, 30) };
    t.build(&events, 0, 9);
    const frame_at = find(&t, 0, 1).?;
    const outer = find(&t, frame_at, 9).?;
    const inner = find(&t, outer, 9).?;
    try std.testing.expect(t.nodes[outer].wait and t.nodes[inner].wait);
    try std.testing.expectEqual(@as(u64, 10), t.nodes[inner].waited_ns);
    // The outer wait is all wait (80), its nested wait already inside it, not added on top.
    try std.testing.expectEqual(@as(u64, 80), t.nodes[outer].waited_ns);
    try std.testing.expectEqual(@as(u64, 80), t.nodes[frame_at].waited_ns);
    try std.testing.expectEqual(@as(u64, 20), t.nodes[frame_at].work());
    try std.testing.expectEqual(@as(u64, 0), t.nodes[outer].work());
    // No child does work, so the hottest path stops at the frame.
    try std.testing.expectEqual(@as(?u16, null), t.hottest(&t.nodes[frame_at]));
}

test "devtools panel call tree nests a zone inside a zone of the same name as its own node" {
    var t: Tree = .{};
    // frame [0,100] > draw [10,90] > draw [20,60] > draw [30,40]; a second outer draw [92,98]
    const events = [_]capture.Event{
        zone(1, 0, 0, 100), zone(4, 1, 10, 90), zone(4, 2, 20, 60), zone(4, 3, 30, 40), zone(4, 1, 92, 98),
    };
    t.build(&events, 0, null);
    try std.testing.expectEqual(@as(u16, 5), t.len);
    const frame_at = find(&t, 0, 1).?;
    const outer = find(&t, frame_at, 4).?;
    const middle = find(&t, outer, 4).?;
    const inner = find(&t, middle, 4).?;
    // Merged by name under the same parent only: the two outer draws are one node, the nested ones their own.
    try std.testing.expectEqual(@as(u32, 2), t.nodes[outer].calls);
    try std.testing.expectEqual(@as(u64, 86), t.nodes[outer].total_ns);
    try std.testing.expectEqual(@as(u64, 86 - 40), t.nodes[outer].self_ns);
    try std.testing.expectEqual(@as(u64, 30), t.nodes[middle].self_ns);
    try std.testing.expectEqual(@as(u64, 10), t.nodes[inner].self_ns);
    try std.testing.expectEqual(@as(u16, 3), t.nodes[inner].depth);
    // Each level has its own name path, so each keeps its own expansion.
    try std.testing.expect(t.nodes[outer].path != t.nodes[middle].path and t.nodes[middle].path != t.nodes[inner].path);
}
