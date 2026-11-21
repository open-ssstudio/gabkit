//! The tree view of `Controls` (U4e): a recycled list (`list.zig`) whose items are the visible nodes of a tree the caller
//! owns. See the `controls.zig` header for the contract.
//!
//! Data model: a flat PRE-ORDER array of `Node`s (depth, `has_children`, `expanded`, `selected`, label, icon) that the
//! caller owns and the tree borrows and writes `expanded` and `selected` into. Pre-order makes a subtree one contiguous
//! range, so:
//!   * expanding a node with 10,000 descendants is one pass over that range plus one `memmove` of the visible-index
//!     array; collapsing is one pass over the visible rows below it plus one `memmove`. Neither allocates, and nothing is
//!     proportional to the number of rows in the pool.
//!   * visible row to node is an array lookup and node to visible row is a binary search (the visible array stays
//!     sorted), so selection, reveal and scrolling to a node are O(log n).
//!   * a move or reparent is a `rotate` of the caller's array; its flags travel with the nodes, so expansion and
//!     selection survive `setNodes`.
//! A parent/first-child/next-sibling model would make the collapse itself cheaper but every row lookup a walk; the
//! editor's trees are thousands of nodes, where a linear pass costs microseconds.
//!
//! The row component (`setRows(tree, "TreeRow", .{})`, a FIXED height) holds nodes named `Indent` (its width is set to
//! `depth * indent`), `Expander` (states `collapsed`, `expanded` and `leaf` of category `expander`, selected on the
//! node, else on the row), an optional `Icon` (hidden when `Node.icon` is 0, else category `icon` state `i<icon>`) and
//! `Label`. The row takes the `list_row` states. Dragging shows a `DropLine` node (hidden, a child of `Inner` or of the tree,
//! centred on the boundary between two rows, as wide as the tree from the indent of its target) and the state `drop_into`
//! of category `drop_target` (`none` otherwise) on the row it would drop into.

const std = @import("std");
const ui = @import("gk_ui");
const controls = @import("controls.zig");
const lists = @import("list.zig");
const Controls = controls.Controls;
const Id = controls.Id;
const Error = controls.Error;
const Key = controls.Key;
const Mods = controls.Mods;

/// One node of the caller's pre-order array. A node's children are the nodes after it with a larger depth, up to the next
/// node of the same or a smaller depth.
pub const Node = struct {
    depth: u16 = 0,
    has_children: bool = false,
    /// Written by the tree; only means something with `has_children`.
    expanded: bool = false,
    /// Written by the tree.
    selected: bool = false,
    /// A drop `into` this node is refused (a leaf-like node): the drop lands before or after it.
    no_drop_into: bool = false,
    /// 0 shows no icon, else the icon state `i<icon>`.
    icon: u8 = 0,
    label: []const u8 = "",
};

/// Where a drop lands relative to the target node: `before` and `after` are as a sibling (after its whole subtree), `into`
/// as a child (the caller picks first or last). `Event.aux` of `drop` holds it.
pub const DropPos = enum(u32) { before, after, into };

pub const Options = struct {
    /// Canvas pixels of indentation per depth.
    indent: f32 = 16,
    /// A drag of a row reorders and reparents. Off, a drag scrolls (touch). Null (the default) follows `Config.device`: on for a
    /// mouse, off for touch.
    reorder: ?bool = null,
    /// Canvas pixels from the clip's top and bottom edge where a drag scrolls the list.
    edge: f32 = 24,
};

const double_click: f32 = 0.4;
const rename_window: f32 = 1.5;
/// ponytail: one drag scroll speed (canvas px per second at the very edge); a setting when an editor asks for one.
const autoscroll_speed: f32 = 700;

const Drag = struct {
    /// Last pointer position in drawable pixels; valid once `moved`.
    x: f32 = 0,
    y: f32 = 0,
    moved: bool = false,
    /// A valid drop under the pointer.
    target: ?u32 = null,
    pos: DropPos = .into,
    /// The visible row the drop line sits at the end of (`after`) or at the start of (`before`).
    line_row: u32 = 0,
};

pub const State = struct {
    nodes: []Node = &.{},
    /// Visible row to node, sorted; the first `list.count` entries are valid.
    vis: []u32 = &.{},
    opts: Options = .{},
    /// The node last selected or moved to.
    active: ?u32 = null,
    anchor: u32 = 0,
    press_node: ?u32 = null,
    press_selected: bool = false,
    press_sole: bool = false,
    last_node: ?u32 = null,
    last_time: f32 = 0,
    drag: ?Drag = null,
    line: ?Id = null,
    /// The row that shows `drop_into` now.
    into_row: ?Id = null,
};

pub fn release(c: *Controls, ctl: *controls.Control) void {
    const t = ctl.tree orelse return;
    if (t.vis.len != 0) c.gpa.free(t.vis);
    c.gpa.destroy(t);
    ctl.tree = null;
}

fn treeIndex(c: *const Controls, id: Id) ?u32 {
    const ci = c.controlOf(id) orelse return null;
    return if (c.list.items[ci].kind == .tree_view) ci else null;
}

fn modelOf(c: *const Controls, id: Id) ?struct { ci: u32, t: *State } {
    const ci = treeIndex(c, id) orelse return null;
    return .{ .ci = ci, .t = c.list.items[ci].tree orelse return null };
}

// ── the visible array ────────────────────────────────────────────────────────────────────────

fn subtreeLen(nodes: []const Node, i: usize) usize {
    var j = i + 1;
    while (j < nodes.len and nodes[j].depth > nodes[i].depth) j += 1;
    return j - i;
}

fn collapsedWithChildren(n: Node) bool {
    return n.has_children and !n.expanded;
}

/// Writes the visible nodes into `vis`; returns how many.
fn rebuildVis(t: *State) u32 {
    var n: u32 = 0;
    var i: usize = 0;
    while (i < t.nodes.len) {
        t.vis[n] = @intCast(i);
        n += 1;
        i += if (collapsedWithChildren(t.nodes[i])) subtreeLen(t.nodes, i) else 1;
    }
    return n;
}

/// The visible descendants of node `i` (all of them, whatever `i.expanded` says), written to `out` when given.
fn visibleBelow(nodes: []const Node, i: usize, out: ?[]u32) u32 {
    var n: u32 = 0;
    var j = i + 1;
    while (j < nodes.len and nodes[j].depth > nodes[i].depth) {
        if (out) |o| o[n] = @intCast(j);
        n += 1;
        j += if (collapsedWithChildren(nodes[j])) subtreeLen(nodes, j) else 1;
    }
    return n;
}

fn lowerBound(vis: []const u32, node: u32) u32 {
    var lo: usize = 0;
    var hi = vis.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (vis[mid] < node) lo = mid + 1 else hi = mid;
    }
    return @intCast(lo);
}

fn visIndex(vis: []const u32, node: u32) ?u32 {
    const i = lowerBound(vis, node);
    return if (i < vis.len and vis[i] == node) i else null;
}

fn visRows(c: *const Controls, ci: u32) []const u32 {
    const ctl = &c.list.items[ci];
    return ctl.tree.?.vis[0..ctl.list.count];
}

fn clearSelection(t: *State) void {
    for (t.nodes) |*n| n.selected = false;
}

/// Rewrites the list's selection bits (one per visible row) from the nodes' flags, for `n` visible rows.
fn syncSelection(t: *State, l: *lists.List, n: u32) void {
    @memset(l.bits, 0);
    for (t.vis[0..n], 0..) |node, k| {
        if (t.nodes[node].selected) l.bits[k / 64] |= @as(u64, 1) << @intCast(k % 64);
    }
}

fn cursorOf(t: *const State, l: *const lists.List) ?u32 {
    return visIndex(t.vis[0..l.count], t.active orelse return null);
}

/// The visible array changed to `n` rows: the selection bits follow, the list follows, then the cursor.
fn applyVis(c: *Controls, ci: u32, n: u32, m: lists.Map) Error!void {
    const ctl = &c.list.items[ci];
    const t = ctl.tree.?;
    syncSelection(t, &ctl.list, n);
    try lists.resizeInPlace(c, ci, n, m);
    ctl.list.cursor = cursorOf(t, &ctl.list);
}

// ── data ─────────────────────────────────────────────────────────────────────────────────────

/// See `Controls.setNodes`. Allocates when the node count outgrows the capacity (the visible array, the selection bits
/// and the row labels, which are reserved for the longest label).
pub fn setNodes(c: *Controls, id: Id, nodes: []Node) Error!void {
    const ci = treeIndex(c, id) orelse return error.UnknownNode;
    const ctl = &c.list.items[ci];
    const l = &ctl.list;
    if (l.dynamic or nodes.len > std.math.maxInt(u32)) return error.InvalidValue;
    const t = try ensureState(c, ci);
    // The data under a drag is going away: take the indicator down before forgetting the drag.
    if (t.drag != null) {
        t.drag = null;
        try show(c, ci, null, .into, 0);
    }
    if (t.vis.len < nodes.len) {
        const vis = try c.gpa.alloc(u32, nodes.len);
        if (t.vis.len != 0) c.gpa.free(t.vis);
        t.vis = vis;
    }
    const words = (nodes.len + 63) / 64;
    if (l.bits.len < words) {
        const bits = try c.gpa.alloc(u64, words);
        @memset(bits, 0);
        if (l.bits.len != 0) c.gpa.free(l.bits);
        l.bits = bits;
    }
    l.multi = true;
    t.nodes = nodes;
    t.press_node = null;
    t.last_node = null;
    try prepare(c, ci);
    // The active node is the first selected one; the anchor of a range starts there.
    t.active = null;
    for (nodes, 0..) |n, i| if (n.selected) {
        t.active = @intCast(i);
        t.anchor = @intCast(i);
        break;
    };
    try applyVis(c, ci, rebuildVis(t), .{});
}

fn ensureState(c: *Controls, ci: u32) Error!*State {
    const ctl = &c.list.items[ci];
    if (ctl.tree) |t| return t;
    const made = try c.gpa.create(State);
    made.* = .{};
    ctl.tree = made;
    return made;
}

/// What a row needs before it is filled: the label storage for the longest label, the warmed states, the `DropLine`.
/// Called by `setNodes` and, for rows made after it, by `attachRows`.
fn prepare(c: *Controls, ci: u32) Error!void {
    const ctl = &c.list.items[ci];
    const t = ctl.tree orelse return;
    var longest: usize = 0;
    var max_icon: u8 = 0;
    for (t.nodes) |n| {
        longest = @max(longest, n.label.len);
        max_icon = @max(max_icon, n.icon);
    }
    try lists.growLabelBytes(c, &ctl.list, longest);
    const rt = &c.screen.runtime;
    t.line = if (rt.slot(ctl.id)) |at| (if (Controls.findNamed(rt, at, "DropLine", "DropLine")) |n| rt.publicId(n) else null) else null;
    try warm(c, ci, max_icon);
}

/// Called by `setRows` of a tree view: the new rows get what `setNodes` gave the old ones.
pub fn attachRows(c: *Controls, ci: u32) Error!void {
    _ = try ensureState(c, ci);
    try prepare(c, ci);
}

pub fn setOptions(c: *Controls, id: Id, o: Options) Error!void {
    const m = modelOf(c, id) orelse return error.UnknownNode;
    m.t.opts = o;
    try refresh(c, id);
}

pub fn reorders(c: *const Controls, ci: u32) bool {
    const t = c.list.items[ci].tree orelse return false;
    return t.opts.reorder orelse (c.cfg.device == .mouse);
}

/// Whether the press that just happened landed on a row (not on an expander or blank space): only that may drag.
pub fn hasPress(c: *const Controls, ci: u32) bool {
    const t = c.list.items[ci].tree orelse return false;
    return t.press_node != null;
}

/// Labels, icons or the indent changed: fill the rows again.
pub fn refresh(c: *Controls, id: Id) Error!void {
    _ = treeIndex(c, id) orelse return error.UnknownNode;
    lists.invalidateRows(c, id);
    try c.finish();
}

/// Grows the state scratch buffers for every state a row selects, so filling a row never allocates.
fn warm(c: *Controls, ci: u32, max_icon: u8) Error!void {
    const rt = &c.screen.runtime;
    var buf: [8]u8 = undefined;
    for (c.list.items[ci].list.rows) |r| {
        const at = rt.slot(r.id) orelse continue;
        const parts = [_]?Index{
            at,
            Controls.findNamed(rt, at, "Expander", "Expander"),
            Controls.findNamed(rt, at, "Icon", "Icon"),
        };
        for (parts) |maybe| {
            const part = maybe orelse continue;
            const node = rt.publicId(part);
            for ([_][]const u8{ "collapsed", "expanded", "leaf" }) |name| try warmState(c, node, "expander", name);
            for ([_][]const u8{ "none", "drop_into" }) |name| try warmState(c, node, "drop_target", name);
            var icon: u8 = 1;
            while (icon <= @min(max_icon, 16)) : (icon += 1) {
                try warmState(c, node, "icon", std.fmt.bufPrint(&buf, "i{d}", .{icon}) catch unreachable);
            }
        }
    }
}

const Index = ui.tree.Index;

fn warmState(c: *Controls, node: Id, category: []const u8, name: []const u8) Error!void {
    c.screen.runtime.checkState(node, category, name) catch |err| switch (err) {
        error.UnknownState, error.UnknownNode => {},
        else => return err,
    };
}

/// Selects a state on `node`, else on `fallback` (a document may put the state on the row that holds the nodes).
fn setStateAny(c: *Controls, node: Id, fallback: Id, category: []const u8, name: []const u8) Error!void {
    if (try c.setState(node, category, name)) return;
    _ = try c.setState(fallback, category, name);
}

/// Called by the list when a row shows a new node (or after `refresh`).
pub fn fillRow(c: *Controls, ci: u32, r: *lists.Row) Error!void {
    const ctl = &c.list.items[ci];
    const t = ctl.tree orelse return;
    const rt = &c.screen.runtime;
    // A caller that grew or replaced its array without `setNodes` would index past it.
    std.debug.assert(r.index < ctl.list.count and t.vis[r.index] < t.nodes.len);
    const n = t.nodes[t.vis[r.index]];
    const at = rt.slot(r.id) orelse return;
    if (r.label) |label| try lists.setLabel(c, label, n.label);
    if (Controls.findNamed(rt, at, "Indent", "Indent")) |i| {
        try c.screen.node(rt.publicId(i)).set(.w, .{ .px = @as(f32, @floatFromInt(n.depth)) * t.opts.indent });
    }
    if (Controls.findNamed(rt, at, "Expander", "Expander")) |e| {
        try setStateAny(c, rt.publicId(e), r.id, "expander", if (!n.has_children) "leaf" else if (n.expanded) "expanded" else "collapsed");
    }
    if (Controls.findNamed(rt, at, "Icon", "Icon")) |i| {
        const node = rt.publicId(i);
        try c.screen.node(node).set(.visible, n.icon != 0);
        if (n.icon != 0) {
            var buf: [8]u8 = undefined;
            try setStateAny(c, node, r.id, "icon", std.fmt.bufPrint(&buf, "i{d}", .{n.icon}) catch unreachable);
        }
    }
    if (t.into_row == r.id) {
        _ = try c.setState(r.id, "drop_target", "none");
        t.into_row = null;
    }
}

// ── queries ──────────────────────────────────────────────────────────────────────────────────

pub fn isExpanded(c: *const Controls, id: Id, node: u32) bool {
    const m = modelOf(c, id) orelse return false;
    return node < m.t.nodes.len and m.t.nodes[node].has_children and m.t.nodes[node].expanded;
}

pub fn active(c: *const Controls, id: Id) ?u32 {
    return (modelOf(c, id) orelse return null).t.active;
}

pub fn nextSelected(c: *const Controls, id: Id, after: ?u32) ?u32 {
    const m = modelOf(c, id) orelse return null;
    var i: usize = if (after) |a| @as(usize, a) + 1 else 0;
    while (i < m.t.nodes.len) : (i += 1) if (m.t.nodes[i].selected) return @intCast(i);
    return null;
}

pub fn selectedCount(c: *const Controls, id: Id) u32 {
    const m = modelOf(c, id) orelse return 0;
    return countSelected(m.t);
}

fn countSelected(t: *const State) u32 {
    var n: u32 = 0;
    for (t.nodes) |node| n += @intFromBool(node.selected);
    return n;
}

pub fn rowNode(c: *const Controls, id: Id, node: u32) ?Id {
    const m = modelOf(c, id) orelse return null;
    const v = visIndex(visRows(c, m.ci), node) orelse return null;
    return lists.rowNode(c, id, v);
}

fn parentOf(nodes: []const Node, node: u32) ?u32 {
    var j: usize = node;
    while (j > 0) {
        j -= 1;
        if (nodes[j].depth < nodes[node].depth) return @intCast(j);
    }
    return null;
}

// ── expand and collapse ──────────────────────────────────────────────────────────────────────

pub fn expand(c: *Controls, id: Id, node: u32, on: bool) Error!void {
    const m = modelOf(c, id) orelse return error.UnknownNode;
    if (node >= m.t.nodes.len) return error.InvalidValue;
    try setExpanded(c, m.ci, node, on);
}

fn setExpanded(c: *Controls, ci: u32, node: u32, on: bool) Error!void {
    const ctl = &c.list.items[ci];
    const t = ctl.tree.?;
    const l = &ctl.list;
    const n = &t.nodes[node];
    if (!n.has_children or n.expanded == on) return;
    n.expanded = on;
    c.emit(.{ .kind = .toggled, .node = ctl.id, .index = node, .checked = on });
    // Under a collapsed ancestor nothing shows or hides yet.
    const v = visIndex(t.vis[0..l.count], node) orelse return;
    const count = l.count;
    var moved_selection = false;
    if (on) {
        const k = visibleBelow(t.nodes, node, null);
        std.mem.copyBackwards(u32, t.vis[v + 1 + k .. count + k], t.vis[v + 1 .. count]);
        _ = visibleBelow(t.nodes, node, t.vis[v + 1 .. v + 1 + k]);
        try applyVis(c, ci, count + k, .{ .at = v + 1, .ins = k });
    } else {
        var k: u32 = 0;
        while (v + 1 + k < count and t.nodes[t.vis[v + 1 + k]].depth > n.depth) k += 1;
        // Selected nodes the collapse hides give way to the node itself; the selection outside the subtree stays.
        const end = node + subtreeLen(t.nodes, node);
        for (t.nodes[node + 1 .. end]) |*hidden| if (hidden.selected) {
            hidden.selected = false;
            moved_selection = true;
        };
        if (moved_selection) {
            n.selected = true;
            if (t.active) |a| if (a > node and a < end) {
                t.active = node;
            };
            if (t.anchor > node and t.anchor < end) t.anchor = node;
        }
        std.mem.copyForwards(u32, t.vis[v + 1 .. count - k], t.vis[v + 1 + k .. count]);
        try applyVis(c, ci, count - k, .{ .at = v + 1, .rem = k });
    }
    if (moved_selection) c.emit(.{ .kind = .selected, .node = ctl.id, .index = node, .checked = true });
}

/// Expands every ancestor of `node` and scrolls to it.
pub fn reveal(c: *Controls, id: Id, node: u32) Error!void {
    const m = modelOf(c, id) orelse return error.UnknownNode;
    const t = m.t;
    if (node >= t.nodes.len) return error.InvalidValue;
    var depth = t.nodes[node].depth;
    var j: usize = node;
    var changed = false;
    while (j > 0 and depth > 0) {
        j -= 1;
        if (t.nodes[j].depth >= depth) continue;
        depth = t.nodes[j].depth;
        if (t.nodes[j].expanded) continue;
        t.nodes[j].expanded = true;
        changed = true;
        c.emit(.{ .kind = .toggled, .node = id, .index = @intCast(j), .checked = true });
    }
    if (changed) try applyVis(c, m.ci, rebuildVis(t), .{});
    try scrollTo(c, id, node);
}

pub fn scrollTo(c: *Controls, id: Id, node: u32) Error!void {
    const m = modelOf(c, id) orelse return error.UnknownNode;
    const v = visIndex(visRows(c, m.ci), node) orelse return;
    try lists.scrollIndex(c, m.ci, v);
}

// ── selection ────────────────────────────────────────────────────────────────────────────────

/// Selects visible row `v` (`replace`, `toggle` or a `range` from the anchor) and raises `selected` with its node.
pub fn selectRow(c: *Controls, ci: u32, v: u32, how: lists.How) void {
    const ctl = &c.list.items[ci];
    const t = ctl.tree orelse return;
    const l = &ctl.list;
    if (v >= l.count) return;
    const node = t.vis[v];
    switch (how) {
        .replace => {
            clearSelection(t);
            t.nodes[node].selected = true;
            t.anchor = node;
        },
        .toggle => {
            t.nodes[node].selected = !t.nodes[node].selected;
            t.anchor = node;
        },
        .range => {
            clearSelection(t);
            const a = @min(lowerBound(t.vis[0..l.count], t.anchor), l.count - 1);
            for (t.vis[@min(a, v) .. @max(a, v) + 1]) |k| t.nodes[k].selected = true;
        },
    }
    t.active = node;
    syncSelection(t, l, l.count);
    l.cursor = v;
    c.emit(.{ .kind = .selected, .node = ctl.id, .index = node, .checked = t.nodes[node].selected });
}

pub fn selectNode(c: *Controls, id: Id, node: ?u32) Error!void {
    const m = modelOf(c, id) orelse return error.UnknownNode;
    const l = &c.list.items[m.ci].list;
    if (node) |n| {
        if (n >= m.t.nodes.len) return error.InvalidValue;
        const v = visIndex(visRows(c, m.ci), n) orelse return error.InvalidValue;
        selectRow(c, m.ci, v, .replace);
    } else {
        clearSelection(m.t);
        m.t.active = null;
        syncSelection(m.t, l, l.count);
        l.cursor = null;
    }
    try c.finish();
}

fn onExpander(c: *Controls, ci: u32, v: u32, handler: Id) bool {
    const ctl = &c.list.items[ci];
    const t = ctl.tree.?;
    if (!t.nodes[t.vis[v]].has_children) return false;
    const rt = &c.screen.runtime;
    const row = lists.rowNode(c, ctl.id, v) orelse return false;
    const e = Controls.findNamed(rt, rt.slot(row) orelse return false, "Expander", "Expander") orelse return false;
    return Controls.isWithin(rt, handler, rt.publicId(e));
}

// ── pointer ──────────────────────────────────────────────────────────────────────────────────

/// A press on the tree: selects the row now (Ctrl toggles, Shift ranges), so a drag moves what is selected. A press on
/// a selected row keeps the selection until the release, for the same reason.
pub fn press(c: *Controls, ci: u32, handler: Id) Error!void {
    const t = c.list.items[ci].tree orelse return;
    t.press_node = null;
    const v = lists.rowAt(c, ci, handler) orelse return;
    if (onExpander(c, ci, v, handler)) return;
    const node = t.vis[v];
    t.press_node = node;
    t.press_selected = t.nodes[node].selected;
    t.press_sole = t.press_selected and countSelected(t) == 1;
    if (c.mods.ctrl) {
        selectRow(c, ci, v, .toggle);
    } else if (c.mods.shift) {
        selectRow(c, ci, v, .range);
    } else if (!t.press_selected) selectRow(c, ci, v, .replace);
}

/// The release of a press that did not drag: the expander toggles, a click in a multi selection narrows it to the
/// row, a second click activates, a slow second click on the only selected row asks for a rename.
pub fn click(c: *Controls, ci: u32, x: f32, y: f32) Error!void {
    const t = c.list.items[ci].tree orelse return;
    const h = try c.hitAt(x, y) orelse return;
    const v = lists.rowAt(c, ci, h) orelse return;
    const node = t.vis[v];
    if (onExpander(c, ci, v, h)) {
        try setExpanded(c, ci, node, !t.nodes[node].expanded);
        return;
    }
    const pressed = t.press_node orelse return;
    t.press_node = null;
    if (pressed != node) return;
    if (c.mods.ctrl or c.mods.shift) {
        t.last_node = null;
        return;
    }
    if (t.press_selected and !t.press_sole) selectRow(c, ci, v, .replace);
    const dt = c.time - t.last_time;
    const again = t.last_node == node;
    t.last_node = node;
    t.last_time = c.time;
    const id = c.list.items[ci].id;
    if (again and dt <= double_click) {
        t.last_node = null;
        c.emit(.{ .kind = .activated, .node = id, .index = node });
    } else if (again and t.press_sole and dt <= rename_window) {
        t.last_node = null;
        c.emit(.{ .kind = .rename_request, .node = id, .index = node });
    }
}

pub fn activate(c: *Controls, ci: u32, v: u32) Error!void {
    const ctl = &c.list.items[ci];
    const t = ctl.tree orelse return;
    if (v < ctl.list.count) c.emit(.{ .kind = .activated, .node = ctl.id, .index = t.vis[v] });
}

// ── keyboard ─────────────────────────────────────────────────────────────────────────────────

fn moveTo(c: *Controls, ci: u32, v: u32) Error!void {
    selectRow(c, ci, v, .replace);
    try lists.scrollIndex(c, ci, v);
}

/// Left and Right collapse, expand or move to the parent or first child; F2 asks for a rename; the rest is the list's
/// (Up, Down, Home, End, PageUp, PageDown with Shift ranges; Enter and Space activate).
pub fn key(c: *Controls, ci: u32, k: Key, mods: Mods) Error!bool {
    const ctl = &c.list.items[ci];
    const t = ctl.tree orelse return false;
    switch (k) {
        .left, .right => {
            const node = t.active orelse return true;
            const n = t.nodes[node];
            const v = visIndex(t.vis[0..ctl.list.count], node) orelse return true;
            if (k == .right) {
                if (n.has_children and !n.expanded) {
                    try setExpanded(c, ci, node, true);
                } else if (n.has_children and v + 1 < ctl.list.count) try moveTo(c, ci, v + 1);
            } else if (n.has_children and n.expanded) {
                try setExpanded(c, ci, node, false);
            } else if (parentOf(t.nodes, node)) |p| {
                if (visIndex(t.vis[0..ctl.list.count], p)) |pv| try moveTo(c, ci, pv);
            }
            return true;
        },
        .f2 => {
            if (t.active) |a| c.emit(.{ .kind = .rename_request, .node = ctl.id, .index = a });
            return true;
        },
        else => return lists.listKey(c, ci, k, mods),
    }
}

// ── drag to reorder and reparent ─────────────────────────────────────────────────────────────

pub fn dragBegin(c: *Controls, ci: u32) void {
    if (c.list.items[ci].tree) |t| t.drag = .{};
}

pub fn dragMove(c: *Controls, ci: u32, x: f32, y: f32) Error!void {
    const t = c.list.items[ci].tree orelse return;
    const d = &(t.drag orelse return);
    d.x = x;
    d.y = y;
    d.moved = true;
    try updateTarget(c, ci);
}

pub fn dragEnd(c: *Controls, ci: u32, x: f32, y: f32) Error!void {
    const ctl = &c.list.items[ci];
    const t = ctl.tree orelse return;
    if (t.drag == null) return;
    try dragMove(c, ci, x, y);
    const d = t.drag.?;
    t.drag = null;
    try show(c, ci, null, .into, 0);
    if (d.target) |node| c.emit(.{ .kind = .drop, .node = ctl.id, .index = node, .aux = @intFromEnum(d.pos), .x = x, .y = y });
}

pub fn dragCancel(c: *Controls, ci: u32) void {
    const t = c.list.items[ci].tree orelse return;
    if (t.drag == null) return;
    t.drag = null;
    show(c, ci, null, .into, 0) catch {};
}

/// Scrolls the list while the drag is near its top or bottom edge, and follows with the target.
pub fn dragStep(c: *Controls, ci: u32, dt: f32) Error!void {
    const ctl = &c.list.items[ci];
    const t = ctl.tree orelse return;
    const d = t.drag orelse return;
    if (!d.moved) return;
    const clip = (try c.screen.read(ctl.clip)).rect;
    const py = ui.layout.deviceToCanvas(&c.screen.runtime, .{ d.x, d.y })[1];
    const edge = t.opts.edge;
    const speed: f32 = if (py < clip.y + edge)
        -@min((clip.y + edge - py) / edge, 2)
    else if (py > clip.y + clip.h - edge)
        @min((py - (clip.y + clip.h - edge)) / edge, 2)
    else
        return;
    ctl.list.pin = null;
    ctl.scroll.scrollTo(ctl.scroll.x, ctl.scroll.y + speed * autoscroll_speed * dt);
    try c.finish();
    try updateTarget(c, ci);
}

/// Whether a selected node is an ancestor of `node` (or `node` itself with `include_self`): a drop there would move a node
/// into its own subtree. A drop before or after a selected node is fine: only its ancestors matter.
fn inSelectedSubtree(nodes: []const Node, node: u32, include_self: bool) bool {
    var depth: i32 = nodes[node].depth;
    var j: usize = node + 1;
    var own = true;
    while (j > 0) {
        j -= 1;
        if (nodes[j].depth > depth) continue;
        if (nodes[j].selected and (include_self or !own)) return true;
        own = false;
        depth = @as(i32, nodes[j].depth) - 1;
        if (depth < 0) break;
    }
    return false;
}

/// The last visible row of `node`'s subtree.
fn lastRow(t: *const State, count: u32, node: u32) u32 {
    return lowerBound(t.vis[0..count], @intCast(node + subtreeLen(t.nodes, node))) - 1;
}

/// A drop after the last visible row of a subtree can be after any ancestor that ends there: the pointer's x picks the
/// level (the indent it is over, clamped to the levels that end at this row).
fn afterTarget(t: *const State, count: u32, v: u32, x: f32) u32 {
    const node = t.vis[v];
    const depth = t.nodes[node].depth;
    const next: u16 = if (v + 1 < count) t.nodes[t.vis[v + 1]].depth else 0;
    if (next >= depth) return node;
    const want: u16 = @intFromFloat(std.math.clamp(@floor(x / @max(t.opts.indent, 1)), @as(f32, @floatFromInt(next)), @as(f32, @floatFromInt(depth))));
    var cur = node;
    while (t.nodes[cur].depth > want) cur = parentOf(t.nodes, cur) orelse break;
    return cur;
}

fn updateTarget(c: *Controls, ci: u32) Error!void {
    const ctl = &c.list.items[ci];
    const t = ctl.tree.?;
    const l = &ctl.list;
    const d = &t.drag.?;
    d.target = null;
    // The row under the pointer from the geometry, not from a hit test: the drop line may sit over the rows.
    const clip = (try c.screen.read(ctl.clip)).rect;
    const p = ui.layout.deviceToCanvas(&c.screen.runtime, .{ d.x, d.y });
    const content = p[1] - clip.y + ctl.scroll.y;
    if (p[0] >= clip.x and p[0] < clip.x + clip.w and p[1] >= clip.y and p[1] < clip.y + clip.h and l.count > 0) {
        // Below the last row is the bottom of the last row.
        const below = content >= lists.totalHeight(l);
        const v = if (below) l.count - 1 else lists.indexAt(l, content);
        const rel: f32 = if (below) 1 else (content - lists.offsetOf(l, v)) / lists.itemHeightOf(l, v);
        var node = t.vis[v];
        const n = t.nodes[node];
        var pos: DropPos = if (rel < 0.25) .before else if (rel > 0.75) .after else .into;
        // The bottom edge of an expanded node is where its first child begins.
        if (pos == .after and n.has_children and n.expanded and !n.no_drop_into) pos = .into;
        if (pos == .into and n.no_drop_into) pos = if (rel < 0.5) .before else .after;
        if (pos == .after) node = afterTarget(t, l.count, v, p[0] - clip.x);
        if (!inSelectedSubtree(t.nodes, node, pos == .into)) {
            d.target = node;
            d.pos = pos;
            d.line_row = if (pos == .after) lastRow(t, l.count, node) else v;
        }
    }
    try show(c, ci, d.target, d.pos, d.line_row);
}

/// Shows the drop indicator for `target`: the row state for `into`, the `DropLine` between rows otherwise. The line is
/// placed with its `x` and `y` offsets from wherever its parent is now, so it can sit in `Inner` (under the rows) or
/// over the whole tree.
fn show(c: *Controls, ci: u32, target: ?u32, pos: DropPos, line_row: u32) Error!void {
    const ctl = &c.list.items[ci];
    const t = ctl.tree.?;
    const l = &ctl.list;
    var into: ?Id = null;
    var line: ?struct { depth: u16, y: f32 } = null;
    if (target) |node| if (visIndex(t.vis[0..l.count], node)) |v| {
        if (pos == .into) {
            into = lists.rowNode(c, ctl.id, v);
        } else {
            const top = lists.offsetOf(l, line_row);
            line = .{ .depth = t.nodes[node].depth, .y = if (pos == .after) top + lists.itemHeightOf(l, line_row) else top };
        }
    };
    if (into != t.into_row) {
        if (t.into_row) |old| if (c.screen.runtime.slot(old) != null) {
            _ = try c.setState(old, "drop_target", "none");
        };
        if (into) |row| _ = try c.setState(row, "drop_target", "drop_into");
        t.into_row = into;
    }
    const mark = t.line orelse return;
    const handle = c.screen.node(mark);
    const ln = line orelse return handle.set(.visible, false);
    const rt = &c.screen.runtime;
    const at = rt.slot(mark) orelse return;
    const parent = rt.nodes[at].parent orelse return;
    const origin = (try c.screen.read(rt.publicId(parent))).rect;
    const clip = (try c.screen.read(ctl.clip)).rect;
    const thickness = switch (rt.nodes[at].p.size.h) {
        .px => |px| px,
        else => 0,
    };
    const x = clip.x + @as(f32, @floatFromInt(ln.depth)) * t.opts.indent;
    const y = clip.y + ln.y - ctl.scroll.y - thickness / 2;
    try handle.set(.w, .{ .px = @max(0, clip.x + clip.w - x) });
    try handle.set(.x, x - origin.x);
    try handle.set(.y, y - origin.y);
    try handle.set(.visible, y + thickness > clip.y and y < clip.y + clip.h);
}

// ── moving the selection ─────────────────────────────────────────────────────────────────────

/// Scratch for `planMove`: three arrays of at least `nodes.len` entries, the caller's, so a move allocates nothing.
pub const MoveScratch = struct {
    /// Out: the old index of the node that is at each new position.
    order: []u32,
    aux: []u32,
    /// Out: the depth of the node at each new position.
    depth: []u16,
};

pub const Plan = struct {
    /// The new index of the first moved node.
    first: u32,
    /// The new index of the target node (a moved target, for before or after a selected root, is in the moved block).
    target: u32,
};

/// Plans the move a `drop` asks for with GATHER semantics: the selected nodes that have no selected ancestor (the roots),
/// each with its subtree and in their current order, are taken out and put together before, after (as siblings of) or
/// into (the first children of) `target`. The nodes themselves are not touched: `s.order` says which old node ends up at
/// each new position and `s.depth` its new depth, so the caller can permute any number of parallel arrays with
/// `permute` and then call `finishMove`. Returns null when nothing is selected, when `target` is inside a moved
/// subtree, or for `into` a selected root. `before` or `after` a selected root is allowed: the block lands where that root was.
pub fn planMove(nodes: []const Node, s: MoveScratch, target: u32, pos: DropPos) ?Plan {
    const n = nodes.len;
    std.debug.assert(s.order.len >= n and s.aux.len >= n and s.depth.len >= n and target < n);
    var kept: usize = 0;
    var moved: usize = 0;
    var target_kept: ?usize = null;
    var target_root_at: ?usize = null;
    var i: usize = 0;
    while (i < n) {
        if (nodes[i].selected) {
            const len = subtreeLen(nodes, i);
            if (target >= i and target < i + len) {
                if (target != i or pos == .into) return null;
                target_root_at = kept;
            }
            for (i..i + len) |k| {
                s.aux[moved] = @intCast(k);
                moved += 1;
            }
            i += len;
            continue;
        }
        if (i == target) target_kept = kept;
        s.order[kept] = @intCast(i);
        kept += 1;
        i += 1;
    }
    if (moved == 0) return null;
    const base: u16 = nodes[target].depth + @intFromBool(pos == .into);
    var at: usize = undefined;
    if (target_root_at) |r| {
        at = r;
    } else {
        const tk = target_kept.?;
        at = switch (pos) {
            .before => tk,
            .into => tk + 1,
            .after => blk: {
                var j = tk + 1;
                while (j < kept and nodes[s.order[j]].depth > nodes[target].depth) j += 1;
                break :blk j;
            },
        };
    }
    std.mem.copyBackwards(u32, s.order[at + moved .. kept + moved], s.order[at..kept]);
    @memcpy(s.order[at .. at + moved], s.aux[0..moved]);
    for (s.order[0..n], 0..) |old, k| s.depth[k] = nodes[old].depth;
    // A moved root keeps its place relative to the target; its subtree keeps its shape.
    // Roots are found by index: a later selected root may be deeper than an earlier one without being inside it.
    var root_depth: u16 = 0;
    var root_end: usize = 0;
    var target_in_block: usize = 0;
    for (s.aux[0..moved], 0..) |old, k| {
        const d = nodes[old].depth;
        if (k == 0 or old >= root_end) {
            root_depth = d;
            root_end = old + subtreeLen(nodes, old);
        }
        s.depth[at + k] = d - root_depth + base;
        if (old == target) target_in_block = k;
    }
    const target_new: usize = if (target_root_at != null) at + target_in_block else if (at <= target_kept.?) target_kept.? + moved else target_kept.?;
    return .{ .first = @intCast(at), .target = @intCast(target_new) };
}

/// `items[i] = old items[order[i]]`, with `tmp` (at least `order.len` entries) as scratch.
pub fn permute(comptime T: type, items: []T, tmp: []T, order: []const u32) void {
    for (order, 0..) |old, i| tmp[i] = items[old];
    @memcpy(items[0..order.len], tmp[0..order.len]);
}

/// A node has children when the next node is deeper.
pub fn fixChildren(nodes: []Node) void {
    for (nodes, 0..) |*n, i| n.has_children = i + 1 < nodes.len and nodes[i + 1].depth > n.depth;
}

/// After `permute`ing the nodes by `s.order`: writes the new depths, fixes `has_children` and opens the target of an `into`.
pub fn finishMove(nodes: []Node, s: MoveScratch, plan: Plan, pos: DropPos) void {
    for (nodes, 0..) |*n, i| n.depth = s.depth[i];
    fixChildren(nodes);
    if (pos == .into) nodes[plan.target].expanded = true;
}

/// `planMove`, `permute` and `finishMove` for a plain node array; `tmp` is scratch of `nodes.len` nodes. Returns the new
/// index of the first moved node. The caller then calls `setNodes` and may `revealNode` it.
pub fn applyMove(nodes: []Node, s: MoveScratch, tmp: []Node, target: u32, pos: DropPos) ?u32 {
    const plan = planMove(nodes, s, target, pos) orelse return null;
    permute(Node, nodes, tmp, s.order[0..nodes.len]);
    finishMove(nodes, s, plan, pos);
    return plan.first;
}
