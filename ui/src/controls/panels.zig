//! Splitter panels of `Controls` (U4e). A splitter is a `row` (side by side) or `column` (stacked) container with three
//! children: the panes `First` and `Second` and, between them, the `Divider` the user drags. The divider is bound as
//! its own control (kind `divider`, states `enabled`, `highlighted`, `pushed`, `disabled`, `focused` of the category
//! `divider`); a press on it follows the pointer at once (no slop), like a slider's thumb.
//!
//! Resizing writes the panes' sizes (`fill_weight` shares, or one fixed pixel size) and their minimum sizes into the
//! tree, so the layout reflows by itself, also when the window resizes: nothing is measured per frame and nothing
//! allocates. A splitter is nested by putting another splitter into a pane. `controls.zig` owns the input routing and
//! calls in here; the public API is the matching `Controls` methods.
//!
//! ponytail: no docking (panes cannot be dragged out, tabbed or floated). A mirrored (RTL) row puts the first pane on the
//! right; its drag and keys are mirrored too.

const std = @import("std");
const ui = @import("gk_ui");
const controls = @import("controls.zig");
const Controls = controls.Controls;
const Id = controls.Id;
const Error = controls.Error;
const Key = controls.Key;
const Mods = controls.Mods;

/// Canvas pixels an arrow key moves the divider (four times that with Shift).
pub const key_step: f32 = 16;
/// Seconds between the two clicks of a collapsing double click.
pub const double_click: f32 = 0.35;

pub const Mode = enum {
    /// The first pane takes `value` of the space the panes share (0 to 1): both panes follow the window.
    ratio,
    /// The first pane is `value` canvas pixels, the second takes the rest.
    fixed_first,
    /// The second pane is `value` canvas pixels, the first takes the rest.
    fixed_second,
};

pub const Options = struct {
    mode: Mode = .ratio,
    value: f32 = 0.5,
    /// Smallest size of each pane along the split, canvas pixels; a drag stops there.
    min_first: f32 = 0,
    min_second: f32 = 0,
};

pub const Collapsed = enum { none, first, second };

pub const Split = struct {
    first: Id = 0,
    second: Id = 0,
    divider: Id = 0,
    /// Panes side by side (the divider is a vertical bar and the cursor `resize_ew`), else stacked.
    horizontal: bool = true,
    configured: bool = false,
    mode: Mode = .ratio,
    value: f32 = 0.5,
    min_first: f32 = 0,
    min_second: f32 = 0,
    /// Minimum sizes that do not fit the space are scaled down by this factor (`fit`).
    scale: f32 = 1,
    collapsed: Collapsed = .none,
    /// The space the two panes share along the split, canvas pixels, when last measured with both shown.
    avail: f32 = 0,
    /// Where the divider was grabbed (canvas pixels from its start edge) and whether the press moved it.
    grab: f32 = 0,
    moved: bool = false,
    last_click: f32 = -10,
};

pub fn childNamed(c: *const Controls, index: ui.tree.Index, name: []const u8) ?Id {
    const rt = &c.screen.runtime;
    var child = rt.nodes[index].first;
    while (child) |ch| : (child = rt.nodes[ch].next) {
        if (std.mem.eql(u8, rt.nodes[ch].p.name, name)) return rt.publicId(ch);
    }
    return null;
}

/// The parts of the splitter node at `index`, for `bindWith`.
pub fn parts(c: *const Controls, index: ui.tree.Index) Error!Split {
    const rt = &c.screen.runtime;
    const horizontal = switch (rt.nodes[index].p.layout) {
        .row => true,
        .column => false,
        .free => return error.MissingParts,
    };
    return .{
        .first = childNamed(c, index, "First") orelse return error.MissingParts,
        .second = childNamed(c, index, "Second") orelse return error.MissingParts,
        .divider = childNamed(c, index, "Divider") orelse return error.MissingParts,
        .horizontal = horizontal,
    };
}

fn splitControl(c: *const Controls, id: Id) ?u32 {
    const ci = c.controlOf(id) orelse return null;
    return if (c.list.items[ci].kind == .splitter) ci else null;
}

/// The splitter control that owns divider control `di`.
fn ownerOf(c: *const Controls, di: u32) ?u32 {
    return splitControl(c, c.list.items[di].owner);
}

fn along(c: *const Controls, x: f32, y: f32, horizontal: bool) f32 {
    const p = ui.layout.deviceToCanvas(&c.screen.runtime, .{ x, y });
    return if (horizontal) p[0] else p[1];
}

fn mirrored(c: *const Controls, s: *const Split) bool {
    return s.horizontal and c.screen.view.rtl;
}

fn extent(r: ui.draw.Rect, horizontal: bool) f32 {
    return if (horizontal) r.w else r.h;
}

fn setSize(c: *Controls, id: Id, horizontal: bool, v: ui.schema.AxisSize) Error!void {
    if (horizontal) try c.screen.node(id).set(.w, v) else try c.screen.node(id).set(.h, v);
}

fn setMin(c: *Controls, id: Id, horizontal: bool, v: f32) Error!void {
    const limit: ?f32 = if (v > 0) v else null;
    if (horizontal) try c.screen.node(id).set(.min_w, limit) else try c.screen.node(id).set(.min_h, limit);
}

/// Writes the splitter's state into its panes.
pub fn apply(c: *Controls, ci: u32) Error!void {
    const s = c.list.items[ci].split;
    const r = std.math.clamp(s.value, 0.001, 0.999);
    const first: ui.schema.AxisSize = switch (s.mode) {
        .ratio => .{ .fill_weight = r },
        .fixed_first => .{ .px = s.value },
        .fixed_second => .fill,
    };
    const second: ui.schema.AxisSize = switch (s.mode) {
        .ratio => .{ .fill_weight = 1 - r },
        .fixed_first => .fill,
        .fixed_second => .{ .px = s.value },
    };
    try setSize(c, s.first, s.horizontal, first);
    try setSize(c, s.second, s.horizontal, second);
    try setMin(c, s.first, s.horizontal, s.min_first * s.scale);
    try setMin(c, s.second, s.horizontal, s.min_second * s.scale);
    try c.screen.node(s.first).set(.visible, s.collapsed != .first);
    try c.screen.node(s.second).set(.visible, s.collapsed != .second);
}

pub fn configure(c: *Controls, id: Id, o: Options) Error!void {
    const ci = splitControl(c, id) orelse return error.UnknownNode;
    const ok = std.math.isFinite(o.value) and std.math.isFinite(o.min_first) and std.math.isFinite(o.min_second) and
        o.min_first >= 0 and o.min_second >= 0 and o.value >= 0 and (o.mode != .ratio or o.value <= 1);
    if (!ok) return error.InvalidValue;
    const s = &c.list.items[ci].split;
    s.mode = o.mode;
    s.value = o.value;
    s.min_first = o.min_first;
    s.min_second = o.min_second;
    s.collapsed = .none;
    s.configured = true;
    try apply(c, ci);
    try c.finish();
}

/// The first pane's size along the split after layout, canvas pixels.
pub fn firstSize(c: *Controls, id: Id) Error!?f32 {
    const ci = splitControl(c, id) orelse return null;
    const s = c.list.items[ci].split;
    return extent((try c.screen.read(s.first)).rect, s.horizontal);
}

/// The share of the first pane in the space both panes have (after layout).
pub fn ratio(c: *Controls, id: Id) Error!?f32 {
    const ci = splitControl(c, id) orelse return null;
    const s = c.list.items[ci].split;
    const a = extent((try c.screen.read(s.first)).rect, s.horizontal);
    const b = extent((try c.screen.read(s.second)).rect, s.horizontal);
    return if (a + b > 0) a / (a + b) else null;
}

pub fn collapsed(c: *const Controls, id: Id) ?Collapsed {
    return c.list.items[splitControl(c, id) orelse return null].split.collapsed;
}

/// Measures the space the panes share, with both shown.
fn measure(c: *Controls, ci: u32) Error!void {
    const s = &c.list.items[ci].split;
    if (s.collapsed != .none) return;
    _ = try ui.layout.ensure(&c.screen.runtime, c.screen.view);
    const a = extent((try c.screen.read(s.first)).rect, s.horizontal);
    const b = extent((try c.screen.read(s.second)).rect, s.horizontal);
    s.avail = a + b;
}

fn clampLen(s: *const Split, want: f32) f32 {
    const lo = s.min_first * s.scale;
    const hi = @max(lo, s.avail - s.min_second * s.scale);
    return std.math.clamp(want, lo, hi);
}

/// Minimum sizes that together exceed the space the panes share are scaled down in proportion, so the panes never
/// overflow the splitter. Called from `Controls.finish` (a resize included); true when the panes' minimums changed.
pub fn fit(c: *Controls, ci: u32) Error!bool {
    const s = &c.list.items[ci].split;
    if (!s.configured or s.collapsed != .none) return false;
    const rt = &c.screen.runtime;
    const cont = rt.slot(c.list.items[ci].id) orelse return false;
    const div = rt.slot(s.divider) orelse return false;
    const avail = extent(rt.nodes[cont].rect, s.horizontal) - extent(rt.nodes[div].rect, s.horizontal);
    const sum = s.min_first + s.min_second;
    const scale: f32 = if (sum > avail and avail > 0) avail / sum else 1;
    if (scale == s.scale) return false;
    s.scale = scale;
    try apply(c, ci);
    return true;
}

/// Sets the first pane to `len` canvas pixels (clamped to the minimum sizes), raises `split_changed`.
fn setFirst(c: *Controls, ci: u32, len: f32) Error!void {
    const ctl = &c.list.items[ci];
    const s = &ctl.split;
    const l = clampLen(s, len);
    s.value = switch (s.mode) {
        .ratio => if (s.avail > 0) l / s.avail else s.value,
        .fixed_first => l,
        .fixed_second => s.avail - l,
    };
    s.configured = true;
    try apply(c, ci);
    c.emit(.{ .kind = .split_changed, .node = ctl.id, .value = l });
}

fn expand(c: *Controls, ci: u32) Error!void {
    const s = &c.list.items[ci].split;
    if (s.collapsed == .none) return;
    s.collapsed = .none;
    try apply(c, ci);
    try c.finish();
}

pub fn toggleCollapse(c: *Controls, ci: u32) Error!void {
    const ctl = &c.list.items[ci];
    const s = &ctl.split;
    if (s.collapsed != .none) {
        try expand(c, ci);
        try c.finish();
        c.emit(.{ .kind = .split_changed, .node = ctl.id, .value = (try firstSize(c, ctl.id)).? });
        return;
    }
    try measure(c, ci);
    s.collapsed = if (s.mode == .fixed_second) .second else .first;
    try apply(c, ci);
    try c.finish();
    c.emit(.{ .kind = .split_changed, .node = ctl.id, .value = if (s.collapsed == .first) 0 else s.avail });
}

/// The divider of control `di` was pressed: returns where it was grabbed.
pub fn press(c: *Controls, di: u32, x: f32, y: f32) Error!f32 {
    const sp = ownerOf(c, di) orelse return 0;
    const s = &c.list.items[sp].split;
    s.moved = false;
    const r = (try c.screen.read(s.divider)).rect;
    s.grab = along(c, x, y, s.horizontal) - (if (s.horizontal) r.x else r.y);
    return s.grab;
}

/// The pressed divider follows the pointer.
pub fn move(c: *Controls, di: u32, x: f32, y: f32, grab: f32) Error!void {
    const sp = ownerOf(c, di) orelse return;
    const s = &c.list.items[sp].split;
    try expand(c, sp);
    try measure(c, sp);
    const first = (try c.screen.read(s.first)).rect;
    const start = if (s.horizontal) first.x else first.y;
    const p = along(c, x, y, s.horizontal);
    // A mirrored row has its first pane on the right: the divider's left edge is `first end - first size - divider`.
    const want = if (mirrored(c, s)) (first.x + first.w) - (try c.screen.read(s.divider)).rect.w - (p - grab) else p - grab - start;
    const before = extent(first, s.horizontal);
    if (clampLen(s, want) == before and !s.moved) return;
    s.moved = true;
    try setFirst(c, sp, want);
}

/// The press on divider `di` ended: a press that did not move it is a click, and two clicks in a row collapse the
/// first pane (the second for a fixed second pane) or bring it back.
pub fn release(c: *Controls, di: u32) Error!void {
    const sp = ownerOf(c, di) orelse return;
    const s = &c.list.items[sp].split;
    if (s.moved) {
        // A drag between two clicks is not part of a double click.
        s.last_click = -10;
        return;
    }
    if (c.time - s.last_click <= double_click) {
        s.last_click = -10;
        try toggleCollapse(c, sp);
    } else s.last_click = c.time;
}

/// Arrow keys move a focused divider along its axis; Home and End go to the smallest and the largest first pane.
pub fn key(c: *Controls, di: u32, k: Key, mods: Mods) Error!bool {
    const sp = ownerOf(c, di) orelse return false;
    const s = &c.list.items[sp].split;
    const step = key_step * (if (mods.shift) @as(f32, 4) else 1);
    const delta: f32 = switch (k) {
        .left => if (s.horizontal) (if (mirrored(c, s)) step else -step) else return false,
        .right => if (s.horizontal) (if (mirrored(c, s)) -step else step) else return false,
        .up => if (!s.horizontal) -step else return false,
        .down => if (!s.horizontal) step else return false,
        .home, .end => 0,
        else => return false,
    };
    try expand(c, sp);
    try measure(c, sp);
    const cur = extent((try c.screen.read(s.first)).rect, s.horizontal);
    const target = switch (k) {
        .home => 0,
        .end => s.avail,
        else => cur + delta,
    };
    try setFirst(c, sp, target);
    try c.finish();
    return true;
}

/// `true` when the divider is vertical (the cursor is `resize_ew`).
pub fn horizontalSplit(c: *const Controls, di: u32) bool {
    const sp = ownerOf(c, di) orelse return true;
    return c.list.items[sp].split.horizontal;
}
