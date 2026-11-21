//! The recycled list view of `Controls`: a scroll view whose rows are a small pool of runtime items of one row
//! component, rebound to the items in the window as the list scrolls. See the `controls.zig` header for the contract.
//!
//! Row heights: a row component with a fixed height gives a fixed-height list (offsets are `index * height`); a row
//! component sized `.fit` on the height axis gives a dynamic list. Each item has a known height (measured from its row
//! once the row is filled, or given with `setRowHeight`) or the estimate; the heights live in a Fenwick tree, so
//! item to offset and offset to item are O(log n) and a height change is O(log n). Measuring and scrolling never
//! allocate; `setCount` and `setRows` do.

const std = @import("std");
const builtin = @import("builtin");
const ui = @import("gk_ui");
const controls = @import("controls.zig");
const widgets = @import("widgets.zig");
const treeview = @import("tree.zig");
const propgrid = @import("props.zig");
const Controls = controls.Controls;
const Id = controls.Id;
const Error = controls.Error;
const Key = controls.Key;
const Mods = controls.Mods;
const Index = ui.tree.Index;
const log = std.log.scoped(.gk_list);

pub const none: u32 = std.math.maxInt(u32);

/// The most rows a pool holds; a smaller `RowsOptions.min_row_height` is cut to it (see `poolShort`).
pub const max_pool = 256;

pub const Row = struct {
    id: Id,
    label: ?Id = null,
    /// The item this row shows, `none` when it is hidden.
    index: u32 = none,
    /// The row shows a new item whose text the caller has not filled yet (`pollRow`).
    dirty: bool = false,
    /// Filled: its height is to be read (dynamic lists).
    measure: bool = false,
    /// 0 unknown, 1 normal, 2 selected, 3 highlighted: the `list_row` state applied.
    look: u8 = 0,
    /// The row node is visible.
    shown: bool = false,
};

/// Per-item heights of a dynamic list.
pub const Heights = struct {
    /// Measured or given height of each item, 0 while unknown.
    known: []f32 = &.{},
    /// Fenwick tree over the effective heights (known, else the estimate), 1-based: `tree.len == count + 1`.
    tree: []f64 = &.{},
};

/// Where an item's top edge sits in the viewport, kept fixed while heights change.
pub const Anchor = struct { index: u32, pos: f32 };

pub const List = struct {
    rows: []Row = &.{},
    count: u32 = 0,
    /// The row height of a fixed list, the estimate of a dynamic one.
    row_h: f32 = 0,
    dynamic: bool = false,
    heights: Heights = .{},
    /// The inner panel's height as written.
    applied_h: f32 = 0,
    /// Set by `scrollToIndex`: the target stays where it landed while heights around it are measured, until the next
    /// user scroll.
    pin: ?Anchor = null,
    /// Items visible beyond the pool (rows shorter than `RowsOptions.min_row_height`).
    short: u32 = 0,
    /// The short pool was reported in the Debug log.
    warned: bool = false,
    /// The inner panel's width the heights were measured at: a different width wraps the text differently, so every
    /// height is measured again.
    measured_w: f32 = 0,
    /// A hash of the row component's name: another component has other heights.
    component: u64 = 0,
    /// Rows bound to a new item, for benchmarks.
    rebinds: u64 = 0,
    /// Rows kept above and below the viewport.
    margin: u32 = 2,
    /// Bytes reserved for each row's `Label`.
    label_bytes: usize = widgets.default_label_bytes,
    /// The selected row, or the active one of a multi selection.
    cursor: ?u32 = null,
    anchor: u32 = 0,
    multi: bool = false,
    bits: []u64 = &.{},
    hot: ?u32 = null,
    items: ?[]const []const u8 = null,
    /// The dropdown this list is the popup content of.
    owner: ?Id = null,
};

pub const Range = struct { first: u32, count: u32 };
pub const How = enum { replace, toggle, range };

/// The control of a recycled list: a list view, or the tree view and property grid built on the same recycler.
pub fn listControl(c: *const Controls, id: Id) ?u32 {
    const ci = c.controlOf(id) orelse return null;
    return if (Controls.isList(c.list.items[ci].kind)) ci else null;
}

/// Like `listControl` for the plain list view only: `setCount`, `setItems`, `insertItems` and the selection calls
/// do not apply to a tree view or a property grid, whose item count and selection follow their data.
fn plainList(c: *const Controls, id: Id) ?u32 {
    const ci = c.controlOf(id) orelse return null;
    return if (c.list.items[ci].kind == .list_view) ci else null;
}

// ── heights ──────────────────────────────────────────────────────────────────────────────────

fn low(k: usize) usize {
    return k & (0 -% k);
}

fn prefixSum(tree: []const f64, n: usize) f64 {
    var s: f64 = 0;
    var k = n;
    while (k > 0) : (k -= low(k)) s += tree[k];
    return s;
}

fn treeAdd(tree: []f64, i: usize, delta: f64) void {
    var k = i + 1;
    while (k < tree.len) : (k += low(k)) tree[k] += delta;
}

/// The number of items that end at or before `y`.
fn treeFind(tree: []const f64, y: f64) usize {
    const n = tree.len - 1;
    if (n == 0) return 0;
    var pos: usize = 0;
    var rem = y;
    var pw = std.math.floorPowerOfTwo(usize, n);
    while (pw > 0) : (pw >>= 1) {
        if (pos + pw <= n and tree[pos + pw] <= rem) {
            pos += pw;
            rem -= tree[pos];
        }
    }
    return pos;
}

/// The height of item `i`: known, else the estimate.
pub fn itemHeightOf(l: *const List, i: u32) f32 {
    if (!l.dynamic) return l.row_h;
    const k = l.heights.known[i];
    return if (k > 0) k else l.row_h;
}

/// The top edge of item `i` in the content (`i == count` is the content height).
pub fn offsetOf(l: *const List, i: u32) f32 {
    if (!l.dynamic) return @as(f32, @floatFromInt(i)) * l.row_h;
    return @floatCast(prefixSum(l.heights.tree, i));
}

pub fn totalHeight(l: *const List) f32 {
    return offsetOf(l, l.count);
}

/// The item that contains content offset `y` (the first for negative, the last past the end).
pub fn indexAt(l: *const List, y: f32) u32 {
    if (l.count == 0) return 0;
    const at = @max(0, y);
    const i: u32 = if (l.dynamic)
        @intCast(treeFind(l.heights.tree, at))
    else
        @intFromFloat(@min(@floor(at / l.row_h), @as(f32, @floatFromInt(l.count))));
    return @min(i, l.count - 1);
}

fn rebuild(l: *List, n: u32) void {
    const t = l.heights.tree;
    t[0] = 0;
    for (0..n) |i| t[i + 1] = if (l.heights.known[i] > 0) l.heights.known[i] else l.row_h;
    for (1..n + 1) |i| {
        const j = i + low(i);
        if (j <= n) t[j] += t[i];
    }
}

/// How items move when some are inserted or removed: the items from `at` on shift by `ins` up and `rem` down; the
/// removed ones have no place. The identity map is `.{}`.
pub const Map = struct {
    at: u32 = 0,
    ins: u32 = 0,
    rem: u32 = 0,

    fn of(m: Map, i: u32) ?u32 {
        if (i < m.at) return i;
        if (i < m.at + m.rem) return null;
        return i - m.rem + m.ins;
    }
};

/// Allocates the height store for `n` items, carrying the known heights over through `m`. Does not touch `l`.
fn allocHeights(c: *Controls, l: *const List, n: u32, m: Map) Error!Heights {
    const known = try c.gpa.alloc(f32, n);
    errdefer c.gpa.free(known);
    const tree = try c.gpa.alloc(f64, @as(usize, n) + 1);
    @memset(known, 0);
    for (l.heights.known, 0..) |h, i| if (m.of(@intCast(i))) |j| if (j < n) {
        known[j] = h;
    };
    return .{ .known = known, .tree = tree };
}

/// Takes over `h` (from `allocHeights`) and builds the tree for `n` items at the current estimate.
fn commitHeights(c: *Controls, l: *List, h: Heights, n: u32) void {
    freeHeights(c, l);
    l.heights = h;
    rebuild(l, n);
}

fn freeHeights(c: *Controls, l: *List) void {
    if (l.heights.known.len != 0) c.gpa.free(l.heights.known);
    if (l.heights.tree.len != 0) c.gpa.free(l.heights.tree);
    l.heights = .{};
}

/// Records the height of item `i`; returns whether the effective height changed.
fn setKnown(l: *List, i: u32, h: f32) bool {
    const old = itemHeightOf(l, i);
    l.heights.known[i] = h;
    if (h == old) return false;
    treeAdd(l.heights.tree, i, @as(f64, h) - old);
    return true;
}

fn captureAnchor(ctl: *const controls.Control) Anchor {
    const l = &ctl.list;
    if (l.pin) |p| return p;
    const a = indexAt(l, ctl.scroll.y);
    return .{ .index = a, .pos = offsetOf(l, a) - ctl.scroll.y };
}

fn restoreAnchor(c: *Controls, ci: u32, a: Anchor) void {
    const ctl = &c.list.items[ci];
    std.debug.assert(a.index < ctl.list.count or ctl.list.count == 0);
    ctl.scroll.y = offsetOf(&ctl.list, @min(a.index, ctl.list.count -| 1)) - a.pos;
    updateMax(c, ci);
}

/// The scroll range of the list: its content height less the viewport.
pub fn maxY(c: *Controls, ci: u32) f32 {
    return @max(0, totalHeight(&c.list.items[ci].list) - clipHeight(c, ci));
}

fn updateMax(c: *Controls, ci: u32) void {
    const ctl = &c.list.items[ci];
    ctl.scroll.setMax(ctl.scroll.max_x, maxY(c, ci));
}

// ── setup ────────────────────────────────────────────────────────────────────────────────────

/// The laid-out height of a node, or its authored fixed height inside a hidden subtree (a popup's list is not laid
/// out until the popup is shown).
fn heightOf(rt: *const ui.tree.Tree, index: Index) f32 {
    const h = rt.nodes[index].rect.h;
    if (h > 0) return h;
    return switch (rt.nodes[index].p.size.h) {
        .px => |v| v,
        else => 0,
    };
}

fn clipHeight(c: *const Controls, ci: u32) f32 {
    const rt = &c.screen.runtime;
    return heightOf(rt, rt.slot(c.list.items[ci].clip) orelse return 0);
}

/// Removes the rows. A property grid's rows hold controls: they are forgotten once all the rows are gone, which compacts
/// `c.list`, so the caller must look its control up again by id afterwards.
fn clearRows(c: *Controls, ci: u32) void {
    const l = &c.list.items[ci].list;
    // Emptied first: `forget` finishes the controls, which must not touch rows that are going away.
    const old = l.rows;
    l.rows = &.{};
    const grid = c.list.items[ci].kind == .property_grid;
    if (grid) propgrid.detachRows(c, ci);
    for (old) |r| c.screen.removeItem(r.id) catch {};
    if (grid and old.len != 0) c.forget(old[0].id) catch {};
    if (old.len != 0) c.gpa.free(old);
}

pub const RowsOptions = struct {
    /// The viewport height in canvas pixels. Null reads the list's laid-out `Clip`, which must be shown or have a fixed
    /// height (a hidden percent-sized list has no viewport yet: `setRows` then fails with `NotLaidOut`).
    viewport: ?f32 = null,
    /// Rows kept above and below the viewport.
    margin: u32 = 2,
    /// Bytes reserved for each row's `Label` (`setItems` grows it to its longest item).
    label_bytes: usize = widgets.default_label_bytes,
    /// Dynamic rows (row component sized `.fit` in height): the height of items not measured yet. Null uses the
    /// height of the empty row.
    estimate: ?f32 = null,
    /// Dynamic rows: the pool holds enough rows for a viewport of rows this short (default the height of the empty
    /// row, which a hidden list does not have: it falls back to the estimate, so pass this for hidden lists). At most
    /// `max_pool` rows are made. More short rows than that stay blank (`poolShort` counts them, and Debug builds log it once): the pool
    /// never grows while scrolling.
    min_row_height: ?f32 = null,
};

/// Creates the pool of row items of `component` under the list's `Inner`: enough for the viewport plus a margin. A
/// row component with a fixed height makes a fixed-height list, one sized `.fit` on the height axis a dynamic one (see
/// the header). Allocates; call it again after the viewport grew. Rows are positioned with `setPositionOffset`, so
/// the `Inner` of a list is a free container (not a column). A hidden `.fit` row without `RowsOptions.estimate` has no
/// height yet: `NotLaidOut`. On any error the list is left without rows.
pub fn setRows(c: *Controls, id: Id, component: []const u8, o: RowsOptions) Error!void {
    var ci = listControl(c, id) orelse return error.UnknownNode;
    const rt = &c.screen.runtime;
    _ = try ui.layout.ensure(rt, c.screen.view);
    const view = o.viewport orelse clipHeight(c, ci);
    if (!(view > 0 and std.math.isFinite(view))) return error.NotLaidOut;
    clearRows(c, ci);
    // Forgetting the controls of a grid's rows compacted the table.
    ci = listControl(c, id).?;
    const b = try buildRows(c, ci, component, o, view);
    // Everything is allocated: commit. Nothing before this line has touched the list's state.
    const l = &c.list.items[ci].list;
    l.row_h = b.row_h;
    if (b.heights) |h| commitHeights(c, l, h, l.count) else freeHeights(c, l);
    l.dynamic = b.dynamic;
    l.rows = b.rows;
    l.margin = o.margin;
    l.label_bytes = b.label_len;
    l.pin = null;
    // `measured_w` stays: a `setRows` after a resize must find the heights stale. Another row component, other heights.
    const hash = std.hash.Wyhash.hash(0, component);
    if (l.dynamic and l.component != hash) {
        @memset(l.heights.known, 0);
        rebuild(l, l.count);
    }
    l.component = hash;
    l.warned = false;
    try applyHeight(c, ci);
    switch (c.list.items[ci].kind) {
        .property_grid => try propgrid.attachRows(c, ci),
        .tree_view => try treeview.attachRows(c, ci),
        else => {},
    }
    try c.finish();
}

const Built = struct { rows: []Row, dynamic: bool, row_h: f32, label_len: usize, heights: ?Heights };

fn buildRows(c: *Controls, ci: u32, component: []const u8, o: RowsOptions, view: f32) Error!Built {
    const rt = &c.screen.runtime;
    const inner = c.list.items[ci].inner;
    const probe = try c.screen.addItem(inner, component);
    errdefer c.screen.removeItem(probe) catch {};
    _ = try ui.layout.ensure(rt, c.screen.view);
    const at = rt.slot(probe).?;
    const dynamic = switch (rt.nodes[at].p.size.h) {
        .fit => true,
        else => false,
    };
    // A tree view and a property grid map their rows to data without a height store: fixed heights only.
    if (dynamic and c.list.items[ci].kind != .list_view) return error.InvalidValue;
    const probe_h = heightOf(rt, at);
    const row_h = if (dynamic) (o.estimate orelse probe_h) else probe_h;
    if (!(row_h > 0 and std.math.isFinite(row_h))) return if (dynamic and o.estimate == null) error.NotLaidOut else error.InvalidValue;
    // The shortest dynamic row is the empty one, unless the caller knows better.
    const min_h = if (!dynamic) row_h else o.min_row_height orelse (if (probe_h > 0) @min(probe_h, row_h) else row_h);
    if (!(min_h > 0 and std.math.isFinite(min_h))) return error.InvalidValue;
    const wanted: usize = @as(usize, @intFromFloat(@min(@ceil(view / min_h), 1e6))) + 1 + 2 * @as(usize, o.margin);
    const n = @min(wanted, max_pool);
    if (wanted > n and builtin.mode == .debug) log.warn("list wants {d} rows for a {d} px viewport of {d} px rows: the pool is cut to {d} (raise RowsOptions.min_row_height)", .{ wanted, view, min_h, n });
    const l = &c.list.items[ci].list;
    var label_len = o.label_bytes;
    if (l.items) |items| for (items) |item| {
        label_len = @max(label_len, item.len);
    };
    try rt.reserve(component, n);
    const rows = try c.gpa.alloc(Row, n);
    errdefer c.gpa.free(rows);
    var made: usize = 1;
    errdefer for (rows[1..made]) |r| c.screen.removeItem(r.id) catch {};
    rows[0] = .{ .id = probe };
    while (made < n) : (made += 1) rows[made] = .{ .id = try c.screen.addItem(inner, component) };
    for (rows) |*r| {
        try c.screen.node(r.id).set(.visible, false);
        const label = Controls.findNamed(rt, rt.slot(r.id).?, "Label", "Label");
        r.label = if (label) |lab| rt.publicId(lab) else null;
        if (label) |lab| if (rt.nodes[lab].p.text != null) try c.screen.node(rt.publicId(lab)).reserveText(label_len, null);
    }
    // Grow the state scratch buffers now: selecting a row state later must not allocate.
    for ([_][]const u8{ "normal", "selected", "highlighted" }) |name| rt.checkState(probe, "list_row", name) catch |err| switch (err) {
        error.UnknownState, error.UnknownNode => {},
        else => return err,
    };
    const heights: ?Heights = if (dynamic) try allocHeights(c, l, l.count, .{}) else null;
    return .{ .rows = rows, .dynamic = dynamic, .row_h = row_h, .label_len = label_len, .heights = heights };
}

/// Writes the inner panel's height: the content height.
fn applyHeight(c: *Controls, ci: u32) Error!void {
    const l = &c.list.items[ci].list;
    if (l.row_h <= 0) return;
    l.applied_h = totalHeight(l);
    try c.screen.node(c.list.items[ci].inner).set(.h, .{ .px = l.applied_h });
}

const Staged = struct { bits: ?[]u64, heights: ?Heights };

/// Allocates what a new item count needs (the multi-selection bits and the height store, carried over through `m`)
/// without touching the list: on an error nothing has changed.
fn stage(c: *Controls, ci: u32, n: u32, m: Map) Error!Staged {
    const l = &c.list.items[ci].list;
    const bits: ?[]u64 = if (l.multi) try allocBits(c, l, n, m) else null;
    errdefer if (bits) |b| c.gpa.free(b);
    const heights: ?Heights = if (l.dynamic) try allocHeights(c, l, n, m) else null;
    return .{ .bits = bits, .heights = heights };
}

/// Installs the staged arrays and moves everything that is an item index (the scroll anchor, the pin, the cursor and
/// the selection anchor) through `m`. Cannot fail. With `reset_rows` every row is rebound from scratch (items moved).
fn commit(c: *Controls, ci: u32, n: u32, m: Map, st: Staged, reset_rows: bool) void {
    const ctl = &c.list.items[ci];
    const l = &ctl.list;
    var a = captureAnchor(ctl);
    a.index = m.of(a.index) orelse @min(m.at, n -| 1);
    a.index = @min(a.index, n -| 1);
    if (l.pin) |p| l.pin = if (m.of(p.index)) |j| (if (j < n) Anchor{ .index = j, .pos = p.pos } else null) else null;
    if (st.bits) |b| {
        if (l.bits.len != 0) c.gpa.free(l.bits);
        l.bits = b;
    }
    if (st.heights) |h| {
        // The estimate may have been the only thing in the tree: rebuild at the new count.
        commitHeights(c, l, h, n);
    }
    l.count = n;
    if (l.cursor) |cur| l.cursor = if (m.of(cur)) |j| (if (j < n) j else null) else null;
    l.anchor = @min(m.of(l.anchor) orelse m.at, n -| 1);
    l.hot = null;
    for (l.rows) |*r| {
        r.look = 0;
        if (reset_rows) {
            r.index = none;
            r.dirty = false;
            r.measure = false;
        } else r.dirty = true;
    }
    restoreAnchor(c, ci, a);
}

/// Sets the number of items: items are added or dropped at the END (a chat that grows, a list that is cut short). The
/// heights already measured stay with their items; for changes anywhere else use `insertItems` and `removeItems`.
/// A dynamic list reallocates its height store and a multi selection its bit set here; on an error nothing changed.
pub fn setCount(c: *Controls, id: Id, n: u32) Error!void {
    const ci = plainList(c, id) orelse return error.UnknownNode;
    const st = try stage(c, ci, n, .{});
    commit(c, ci, n, .{}, st, false);
    try applyHeight(c, ci);
    try c.finish();
}

/// Changes the item count to `n` for a fixed-height list without allocating, for lists whose items are a view of other
/// data (the tree view and the property grid): the items from `m.at` on shift by `m.ins` up and `m.rem` down (the identity
/// map for a rebuilt view), the scroll anchor moves with them and every row is bound again. The selection bits (a tree's) are the caller's to rewrite.
pub fn resizeInPlace(c: *Controls, ci: u32, n: u32, m: Map) Error!void {
    const l = &c.list.items[ci].list;
    std.debug.assert(!l.dynamic and m.at <= l.count and m.rem <= l.count - m.at);
    commit(c, ci, n, m, .{ .bits = null, .heights = null }, true);
    try applyHeight(c, ci);
    try c.finish();
}

/// `n` items were added before item `at` (`at == count` appends; `at == 0` prepends older entries). The measured
/// heights, the selection, the cursor and the scroll anchor move with their items, so what is on screen stays put
/// while the new rows are measured. A list that owns its strings (`setItems`) passes the new slice (`count + n` long).
/// Allocates; on an error nothing changed.
pub fn insertItems(c: *Controls, id: Id, at: u32, n: u32, items: ?[]const []const u8) Error!void {
    try reshape(c, id, .{ .at = at, .ins = n }, items);
}

/// `n` items starting at `at` were removed: the counterpart of `insertItems`. A selected item that is removed is
/// deselected; an anchor row that is removed is replaced by the item that took its place.
pub fn removeItems(c: *Controls, id: Id, at: u32, n: u32, items: ?[]const []const u8) Error!void {
    try reshape(c, id, .{ .at = at, .rem = n }, items);
}

fn reshape(c: *Controls, id: Id, m: Map, items: ?[]const []const u8) Error!void {
    const ci = plainList(c, id) orelse return error.UnknownNode;
    const l = &c.list.items[ci].list;
    if (m.at > l.count or @as(u64, m.at) + m.rem > l.count or @as(u64, l.count) + m.ins - m.rem > std.math.maxInt(u32)) return error.InvalidValue;
    const n = l.count - m.rem + m.ins;
    // A list that owns its strings needs the new slice; a polled list has none to give.
    if ((l.items != null) != (items != null)) return error.InvalidValue;
    if (items) |it| {
        if (it.len != n) return error.InvalidValue;
        try growLabels(c, l, it);
    }
    const st = try stage(c, ci, n, m);
    if (l.items != null) l.items = items;
    commit(c, ci, n, m, st, true);
    try applyHeight(c, ci);
    try c.finish();
}

/// Forgets every measured height (the rows are measured again as they are bound, the anchor holds): for when the
/// content changed in a way the list cannot see, such as a different font size.
pub fn resetHeights(c: *Controls, id: Id) Error!void {
    const ci = listControl(c, id) orelse return error.UnknownNode;
    if (!c.list.items[ci].list.dynamic) return;
    dropHeights(c, ci);
    try applyHeight(c, ci);
    try c.finish();
}

/// Zeroes the known heights and marks the filled rows to be measured, keeping the anchor (pinned).
fn dropHeights(c: *Controls, ci: u32) void {
    const ctl = &c.list.items[ci];
    const l = &ctl.list;
    const a = captureAnchor(ctl);
    // With every height an estimate again, the item at the top edge is a different one: hold the old anchor until the
    // user scrolls.
    if (l.count > 0) l.pin = a;
    @memset(l.heights.known, 0);
    rebuild(l, l.count);
    for (l.rows) |*r| if (r.index != none and !r.dirty) {
        r.measure = true;
    };
    restoreAnchor(c, ci, a);
}

/// Dynamic lists: the height assumed for items that are not measured yet.
pub fn setEstimatedRowHeight(c: *Controls, id: Id, h: f32) Error!void {
    const ci = listControl(c, id) orelse return error.UnknownNode;
    const l = &c.list.items[ci].list;
    if (!l.dynamic or !(h > 0 and std.math.isFinite(h))) return error.InvalidValue;
    const a = captureAnchor(&c.list.items[ci]);
    l.row_h = h;
    rebuild(l, l.count);
    restoreAnchor(c, ci, a);
    try applyHeight(c, ci);
    try c.finish();
}

/// Dynamic lists: gives item `index` an exact height without measuring it, for items the game already knows the size
/// of (from its own text measure). A row that shows the item is measured anyway and wins.
pub fn setRowHeight(c: *Controls, id: Id, index: u32, h: f32) Error!void {
    const ci = listControl(c, id) orelse return error.UnknownNode;
    const l = &c.list.items[ci].list;
    if (!l.dynamic or index >= l.count or !(h > 0 and std.math.isFinite(h))) return error.InvalidValue;
    const a = captureAnchor(&c.list.items[ci]);
    if (setKnown(l, index, h)) {
        restoreAnchor(c, ci, a);
        try applyHeight(c, ci);
        try c.finish();
    }
}

pub fn contentHeight(c: *const Controls, id: Id) ?f32 {
    return totalHeight(&c.list.items[listControl(c, id) orelse return null].list);
}

/// The top edge of item `index` in the content.
pub fn itemOffset(c: *const Controls, id: Id, index: u32) ?f32 {
    const l = &c.list.items[listControl(c, id) orelse return null].list;
    return if (index <= l.count) offsetOf(l, index) else null;
}

/// The known or estimated height of item `index`.
pub fn itemHeight(c: *const Controls, id: Id, index: u32) ?f32 {
    const l = &c.list.items[listControl(c, id) orelse return null].list;
    return if (index < l.count) itemHeightOf(l, index) else null;
}

/// How many times a row was bound to a new item (a benchmark counter).
pub fn rebindCount(c: *const Controls, id: Id) u64 {
    return c.list.items[listControl(c, id) orelse return 0].list.rebinds;
}

/// Items visible beyond what the pool holds (see `RowsOptions.min_row_height`).
pub fn poolShort(c: *const Controls, id: Id) u32 {
    return c.list.items[listControl(c, id) orelse return 0].list.short;
}

/// A bit set for `n` items with the selection carried over through `m`.
fn allocBits(c: *Controls, l: *const List, n: u32, m: Map) Error![]u64 {
    const bits = try c.gpa.alloc(u64, (@as(usize, n) + 63) / 64);
    @memset(bits, 0);
    // Bits carried over a `rebind` outlive the (still zero) count: walk the whole set.
    var i: u32 = 0;
    while (i < l.bits.len * 64) : (i += 1) {
        if (l.bits[i / 64] >> @intCast(i % 64) & 1 == 0) continue;
        if (m.of(i)) |j| if (j < n) {
            bits[j / 64] |= @as(u64, 1) << @intCast(j % 64);
        };
    }
    return bits;
}

/// Reserves the row labels for the longest of `items`, so binding a row to any of them never allocates.
fn growLabels(c: *Controls, l: *List, items: []const []const u8) Error!void {
    var longest: usize = 0;
    for (items) |item| longest = @max(longest, item.len);
    try growLabelBytes(c, l, longest);
}

/// Reserves every row's `Label` for `longest` bytes.
pub fn growLabelBytes(c: *Controls, l: *List, longest: usize) Error!void {
    if (longest <= l.label_bytes) return;
    for (l.rows) |r| if (r.label) |label| try c.screen.node(label).reserveText(longest, null);
    l.label_bytes = longest;
}

/// A list of plain strings: sets the count and fills each row's `Label` itself. The slice must outlive the list.
pub fn setItems(c: *Controls, id: Id, items: []const []const u8) Error!void {
    const ci = plainList(c, id) orelse return error.UnknownNode;
    const l = &c.list.items[ci].list;
    try growLabels(c, l, items);
    l.items = items;
    try setCount(c, id, @intCast(items.len));
}

/// Multi selection: Ctrl+click toggles, Shift+click and Shift+arrows select a range. Allocates.
pub fn setMultiSelect(c: *Controls, id: Id, on: bool) Error!void {
    const ci = plainList(c, id) orelse return error.UnknownNode;
    const l = &c.list.items[ci].list;
    if (l.multi == on) return;
    if (on) {
        const bits = try allocBits(c, l, l.count, .{});
        if (l.bits.len != 0) c.gpa.free(l.bits);
        l.bits = bits;
        l.multi = true;
        if (l.cursor) |cur| l.bits[cur / 64] |= @as(u64, 1) << @intCast(cur % 64);
    } else {
        l.multi = false;
        if (l.bits.len != 0) c.gpa.free(l.bits);
        l.bits = &.{};
    }
    try c.finish();
}

// ── selection ────────────────────────────────────────────────────────────────────────────────

pub fn isSelected(l: *const List, index: u32) bool {
    if (index >= l.count) return false;
    if (l.multi) return l.bits[index / 64] >> @intCast(index % 64) & 1 == 1;
    return l.cursor == index;
}

pub fn selectedCount(l: *const List) u32 {
    if (!l.multi) return if (l.cursor != null) 1 else 0;
    var n: u32 = 0;
    for (l.bits) |w| n += @popCount(w);
    return n;
}

pub fn selectRow(c: *Controls, ci: u32, index: u32, how: How) void {
    const ctl = &c.list.items[ci];
    const l = &ctl.list;
    if (index >= l.count) return;
    if (!l.multi) {
        const changed = l.cursor != index;
        l.cursor = index;
        l.anchor = index;
        if (changed and l.owner == null) c.emit(.{ .kind = .selected, .node = ctl.id, .index = index, .checked = true });
        return;
    }
    switch (how) {
        .replace => {
            @memset(l.bits, 0);
            setBit(l, index);
            l.anchor = index;
        },
        .toggle => {
            l.bits[index / 64] ^= @as(u64, 1) << @intCast(index % 64);
            l.anchor = index;
        },
        .range => {
            @memset(l.bits, 0);
            var i = @min(l.anchor, index);
            const hi = @min(@max(l.anchor, index), l.count - 1);
            while (i <= hi) : (i += 1) setBit(l, i);
        },
    }
    l.cursor = index;
    c.emit(.{ .kind = .selected, .node = ctl.id, .index = index, .checked = isSelected(l, index) });
}

fn setBit(l: *List, index: u32) void {
    l.bits[index / 64] |= @as(u64, 1) << @intCast(index % 64);
}

pub fn select(c: *Controls, id: Id, index: ?u32) Error!void {
    const ci = plainList(c, id) orelse return error.UnknownNode;
    const l = &c.list.items[ci].list;
    if (index) |i| {
        selectRow(c, ci, i, .replace);
    } else {
        l.cursor = null;
        if (l.multi) @memset(l.bits, 0);
    }
    try c.finish();
}

// ── rows ─────────────────────────────────────────────────────────────────────────────────────

pub fn visibleRange(c: *Controls, id: Id) ?Range {
    const ci = listControl(c, id) orelse return null;
    const ctl = &c.list.items[ci];
    const l = &ctl.list;
    if (l.rows.len == 0 or l.count == 0) return .{ .first = 0, .count = 0 };
    const first = indexAt(l, ctl.scroll.y);
    const last = indexAt(l, ctl.scroll.y + clipHeight(c, ci) - 0.5);
    return .{ .first = first, .count = last + 1 -| first };
}

pub fn rowNode(c: *const Controls, id: Id, index: u32) ?Id {
    const ci = listControl(c, id) orelse return null;
    for (c.list.items[ci].list.rows) |r| if (r.index == index) return r.id;
    return null;
}

pub const RowRef = struct { index: u32, node: Id };

/// The next row that shows a new item and has not been filled yet; call it until null after scrolling or `setCount`.
/// A dynamic list reads the heights of the rows you filled when nothing is left to fill, so the null also means the
/// list is laid out.
pub fn pollRow(c: *Controls, id: Id) Error!?RowRef {
    const ci = listControl(c, id) orelse return null;
    const l = &c.list.items[ci].list;
    // Each pass either returns a row or measures and (at most) rebinds the pool once more.
    var pass: usize = 0;
    while (pass < l.rows.len + 2) : (pass += 1) {
        for (l.rows) |*r| if (r.dirty and r.index != none) {
            r.dirty = false;
            r.measure = l.dynamic;
            return .{ .index = r.index, .node = r.id };
        };
        var pending = false;
        for (l.rows) |r| pending = pending or r.measure;
        if (!pending or !c.visible(c.list.items[ci].id)) break;
        try c.finish();
    }
    return null;
}

/// Marks every row unfilled and unmeasured (the data changed): fill them again, their heights follow.
pub fn invalidateRows(c: *Controls, id: Id) void {
    const ci = listControl(c, id) orelse return;
    for (c.list.items[ci].list.rows) |*r| {
        r.dirty = true;
        r.measure = false;
    }
}

/// The item under `handler`, when it is inside a row.
pub fn rowAt(c: *Controls, ci: u32, handler: Id) ?u32 {
    const rt = &c.screen.runtime;
    const l = &c.list.items[ci].list;
    var cur: ?Index = rt.slot(handler);
    while (cur) |index| : (cur = rt.nodes[index].parent) {
        const pid = rt.publicId(index);
        for (l.rows) |r| if (r.id == pid and r.index != none) return r.index;
    }
    return null;
}

pub fn setLabel(c: *Controls, label: Id, text: []const u8) Error!void {
    try c.screen.node(label).set(.text, .{ .literal = text });
}

fn windowFirst(ctl: *const controls.Control) u32 {
    const l = &ctl.list;
    const p: u32 = @intCast(l.rows.len);
    if (l.count <= p) return 0;
    return @min(indexAt(l, ctl.scroll.y) -| l.margin, l.count - p);
}

/// Binds rows to the visible window, measures dynamic rows and places them. Called from `finish`: scrolling only
/// rebinds the rows that left the window (`setPositionOffset`, a text write when the list owns its strings).
pub fn syncRows(c: *Controls, ci: u32) Error!void {
    const l = &c.list.items[ci].list;
    if (l.rows.len == 0) return;
    if (l.dynamic) checkWidth(c, ci);
    var pass: u8 = 0;
    while (true) : (pass += 1) {
        try bindWindow(c, ci);
        if (!l.dynamic or pass == 3) break;
        if (!try measureRows(c, ci)) break;
    }
    try placeRows(c, ci);
    // The inner panel must cover the rows (a host hit policy only looks inside a node's own rectangle).
    if (l.dynamic) {
        var end: f32 = 0;
        for (l.rows) |r| if (r.index != none) {
            end = @max(end, offsetOf(l, r.index) + itemHeightOf(l, r.index));
        };
        if (l.applied_h < end) try applyHeight(c, ci);
    }
}

/// Text wraps at the inner panel's width: when it changed (resize, rotation, safe area) every height is stale.
fn checkWidth(c: *Controls, ci: u32) void {
    const ctl = &c.list.items[ci];
    const l = &ctl.list;
    const rt = &c.screen.runtime;
    const w = rt.nodes[rt.slot(ctl.inner) orelse return].rect.w;
    if (!(w > 0) or !c.visible(ctl.id)) return;
    if (l.measured_w == 0) {
        l.measured_w = w;
        return;
    }
    if (@abs(w - l.measured_w) < 0.5) return;
    l.measured_w = w;
    dropHeights(c, ci);
}

fn bindWindow(c: *Controls, ci: u32) Error!void {
    const ctl = &c.list.items[ci];
    const l = &ctl.list;
    const p: u32 = @intCast(l.rows.len);
    const first = windowFirst(ctl);
    for (l.rows, 0..) |*r, s| {
        // Item k lives in row k % p, so a scroll rebinds only the rows that left the window.
        const k = first + @as(u32, @intCast((s + p - first % p) % p));
        const want: u32 = if (k < l.count) k else none;
        if (r.index != want) {
            if (want != none) {
                r.dirty = true;
                l.rebinds += 1;
            }
            r.index = want;
            r.look = 0;
            r.measure = false;
        }
        if (want == none) {
            if (r.shown) {
                try c.screen.node(r.id).set(.visible, false);
                r.shown = false;
            }
            continue;
        }
        if (!r.shown) {
            try c.screen.node(r.id).set(.visible, true);
            r.shown = true;
        }
        if (r.dirty) switch (ctl.kind) {
            .tree_view => {
                try treeview.fillRow(c, ci, r);
                r.dirty = false;
            },
            .property_grid => {
                try propgrid.fillRow(c, ci, s);
                r.dirty = false;
            },
            else => if (l.items) |items| {
                if (r.label) |label| try setLabel(c, label, items[r.index]);
                r.dirty = false;
                r.measure = l.dynamic;
            },
        };
    }
    l.short = 0;
    if (l.count > first + p) {
        const last = indexAt(l, ctl.scroll.y + clipHeight(c, ci));
        l.short = (last + 1) -| (first + p);
        if (l.short > 0 and !l.warned) {
            l.warned = true;
            if (builtin.mode == .debug) log.warn("list shows {d} more rows than its pool holds: lower RowsOptions.min_row_height and call setRows again", .{l.short});
        }
    }
}

/// Reads the heights of the rows filled since the last pass, once all rows are filled, and keeps the anchor (the pinned
/// item, else the first visible one) where it was on screen. Returns whether any height changed.
fn measureRows(c: *Controls, ci: u32) Error!bool {
    const ctl = &c.list.items[ci];
    const l = &ctl.list;
    // A hidden list is not laid out: its rows keep their flags until it is shown.
    if (!c.visible(ctl.id)) return false;
    var pending = false;
    for (l.rows) |r| {
        if (r.dirty and r.index != none) return false; // the caller has not filled everything yet
        pending = pending or r.measure;
    }
    if (!pending) return false;
    const rt = &c.screen.runtime;
    _ = try ui.layout.ensure(rt, c.screen.view);
    const anchor = captureAnchor(ctl);
    var changed = false;
    for (l.rows) |*r| {
        if (!r.measure) continue;
        r.measure = false;
        if (r.index == none) continue;
        const h = rt.nodes[rt.slot(r.id).?].rect.h;
        if (h > 0 and setKnown(l, r.index, h)) changed = true;
    }
    if (changed) restoreAnchor(c, ci, anchor);
    return changed;
}

fn placeRows(c: *Controls, ci: u32) Error!void {
    const l = &c.list.items[ci].list;
    for (l.rows) |*r| {
        if (r.index == none) continue;
        try c.screen.node(r.id).setPositionOffset(.{ 0, offsetOf(l, r.index) });
        const look: u8 = if (isSelected(l, r.index)) 2 else if (l.hot == r.index) 3 else 1;
        if (look != r.look) {
            r.look = look;
            _ = try c.setState(r.id, "list_row", switch (look) {
                2 => "selected",
                3 => "highlighted",
                else => "normal",
            });
        }
    }
}

// ── navigation ───────────────────────────────────────────────────────────────────────────────

/// Scrolls the minimum to show row `index` completely. The row stays where it landed while the heights around it are
/// measured, until the user scrolls.
pub fn scrollToIndex(c: *Controls, id: Id, index: u32) Error!void {
    const ci = listControl(c, id) orelse return error.UnknownNode;
    try scrollIndex(c, ci, index);
}

pub fn scrollIndex(c: *Controls, ci: u32, index: u32) Error!void {
    // The scroll range may be stale when the list was hidden until now.
    try c.finish();
    var pass: u8 = 0;
    while (pass < 4) : (pass += 1) {
        const ctl = &c.list.items[ci];
        const l = &ctl.list;
        if (l.row_h <= 0 or index >= l.count) return;
        const top = offsetOf(l, index);
        const bottom = top + itemHeightOf(l, index);
        const view = clipHeight(c, ci);
        var y = ctl.scroll.y;
        // A row taller than the viewport shows its top, like `reveal`.
        if (top < y or bottom - top > view) y = top else if (bottom > y + view) y = bottom - view;
        if (y == ctl.scroll.y) break;
        // Measuring the rows that come into view can move the target: go again until it holds.
        l.pin = null;
        ctl.scroll.scrollTo(ctl.scroll.x, y);
        try c.finish();
    }
    const ctl = &c.list.items[ci];
    ctl.list.pin = .{ .index = index, .pos = offsetOf(&ctl.list, index) - ctl.scroll.y };
}

fn moveCursor(c: *Controls, ci: u32, to: u32, mods: Mods) Error!void {
    if (c.list.items[ci].kind == .tree_view) {
        treeview.selectRow(c, ci, to, if (mods.shift) .range else .replace);
    } else selectRow(c, ci, to, if (mods.shift) .range else .replace);
    try scrollIndex(c, ci, to);
}

/// Up, Down, Home, End, PageUp, PageDown; Enter and Space activate the selected row.
pub fn listKey(c: *Controls, ci: u32, k: Key, mods: Mods) Error!bool {
    const l = c.list.items[ci].list;
    switch (k) {
        .enter, .space => {
            if (l.cursor) |cur| try pick(c, ci, cur);
            return true;
        },
        .page_up, .page_down => return listPage(c, ci, k == .page_down, mods),
        .up, .down, .home, .end => {},
        else => return false,
    }
    if (l.count == 0) return true;
    const last = l.count - 1;
    try moveCursor(c, ci, switch (k) {
        .up => if (l.cursor) |x| x -| 1 else 0,
        .down => if (l.cursor) |x| @min(x + 1, last) else 0,
        .home => 0,
        else => last,
    }, mods);
    return true;
}

/// PageUp and PageDown move the selection by the viewport's height, not by a number of rows.
pub fn listPage(c: *Controls, ci: u32, down: bool, mods: Mods) Error!bool {
    const l = &c.list.items[ci].list;
    if (l.count == 0 or l.row_h <= 0) return true;
    const view = clipHeight(c, ci);
    const cur = l.cursor orelse 0;
    const base = offsetOf(l, cur);
    const to = if (down)
        @max(indexAt(l, base + view), @min(cur +| 1, l.count - 1))
    else
        @min(indexAt(l, base - view), cur -| 1);
    try moveCursor(c, ci, to, mods);
    return true;
}

/// A click at (`x`, `y`) on the list: select the row under it, then activate it.
pub fn clickRow(c: *Controls, ci: u32, x: f32, y: f32) Error!void {
    const h = try c.hitAt(x, y) orelse return;
    const index = rowAt(c, ci, h) orelse return;
    selectRow(c, ci, index, if (c.mods.ctrl) .toggle else if (c.mods.shift) .range else .replace);
    try pick(c, ci, index);
}

pub fn pick(c: *Controls, ci: u32, index: u32) Error!void {
    const ctl = &c.list.items[ci];
    if (ctl.kind == .tree_view) return treeview.activate(c, ci, index);
    if (ctl.list.owner) |dropdown| if (widgets.dropdownControl(c, dropdown) != null) return widgets.pickDropdown(c, dropdown, index);
    c.emit(.{ .kind = .clicked, .node = ctl.id, .index = index });
}

/// Frees what a list owns.
pub fn release(c: *Controls, l: *List) void {
    if (l.bits.len != 0) c.gpa.free(l.bits);
    if (l.rows.len != 0) c.gpa.free(l.rows);
    freeHeights(c, l);
}
