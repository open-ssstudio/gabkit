//! The game widgets of `Controls` (U4d): slider, number field, recycled list view, popups with the dropdown and the
//! tooltip. `controls.zig` owns the input routing and the control table and calls into this file; the public API is
//! the matching `Controls` methods (see the header of `controls.zig`).
//!
//! Everything here follows the controls' allocation rule: `setRows`, `setCount` (multi-select only), `setMultiSelect`,
//! `setItems`, `setDropdown` and `setTooltipNode` allocate or reserve; pointer, key, wheel, `step`, `poll`, scrolling a
//! list and moving a value never do.

const std = @import("std");
const ui = @import("gk_ui");
const controls = @import("controls.zig");
const Controls = controls.Controls;
const Id = controls.Id;
const Error = controls.Error;
const Key = controls.Key;
const Mods = controls.Mods;
const Index = ui.tree.Index;

/// Bytes reserved for each row label and the dropdown label unless a longer item needs more.
pub const default_label_bytes = 64;

// ── slider and number field ──────────────────────────────────────────────────────────────────

pub const Orientation = enum { auto, horizontal, vertical };

/// The value of a slider or a number field.
pub const Value = struct {
    min: f32 = 0,
    max: f32 = 100,
    /// 0 is continuous.
    step: f32 = 0,
    value: f32 = 0,
    decimals: u8 = 0,
    orientation: Orientation = .auto,
    track: Id = 0,
    thumb: Id = 0,
    /// The number field's text node.
    text: Id = 0,
    /// Number field: canvas pixels of scrub travel per step (ten times that with Shift).
    scrub_px: f32 = 8,
    /// The value when the pointer interaction began; `value_committed` fires when it differs on release.
    origin: f32 = 0,
    /// Value units travelled by the scrub so far.
    scrub: f32 = 0,
};

fn quantize(v: *const Value, x: f32) f32 {
    const r = std.math.clamp(x, v.min, v.max);
    if (v.step <= 0) return r;
    return std.math.clamp(v.min + @round((r - v.min) / v.step) * v.step, v.min, v.max);
}

fn unit(v: *const Value) f32 {
    return if (v.step > 0) v.step else (v.max - v.min) / 100;
}

/// Sets the value (quantized and clamped); raises `value_changed` when it moved.
fn put(c: *Controls, ci: u32, x: f32) Error!bool {
    const ctl = &c.list.items[ci];
    const q = quantize(&ctl.value, x);
    if (q == ctl.value.value) return false;
    ctl.value.value = q;
    if (ctl.kind == .number_field) try writeText(c, ci);
    c.emit(.{ .kind = .value_changed, .node = ctl.id, .value = q });
    return true;
}

pub fn writeText(c: *Controls, ci: u32) Error!void {
    const v = c.list.items[ci].value;
    // The widest f32 is 39 digits; with a sign, a point and at most 9 decimals this always fits.
    var buf: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d:.[1]}", .{ v.value, @as(usize, v.decimals) }) catch unreachable;
    try c.screen.node(v.text).set(.text, .{ .literal = s });
}

pub fn setRange(c: *Controls, id: Id, min: f32, max: f32, step: f32) Error!void {
    const ci = valueControl(c, id) orelse return error.UnknownNode;
    if (!(std.math.isFinite(min) and std.math.isFinite(max) and min < max and std.math.isFinite(step) and step >= 0))
        return error.InvalidValue;
    const v = &c.list.items[ci].value;
    v.min = min;
    v.max = max;
    v.step = step;
    if (!try put(c, ci, v.value) and c.list.items[ci].kind == .number_field) try writeText(c, ci);
    try c.finish();
}

pub fn setValue(c: *Controls, id: Id, x: f32) Error!void {
    const ci = valueControl(c, id) orelse return error.UnknownNode;
    if (!std.math.isFinite(x)) return error.InvalidValue;
    _ = try put(c, ci, x);
    try c.finish();
}

pub fn valueOf(c: *const Controls, id: Id) ?f32 {
    const ci = valueControl(c, id) orelse return null;
    return c.list.items[ci].value.value;
}

pub fn setDecimals(c: *Controls, id: Id, decimals: u8) Error!void {
    const ci = valueControl(c, id) orelse return error.UnknownNode;
    if (decimals > 9) return error.InvalidValue;
    c.list.items[ci].value.decimals = decimals;
    if (c.list.items[ci].kind == .number_field) try writeText(c, ci);
}

pub fn setOrientation(c: *Controls, id: Id, o: Orientation) Error!void {
    const ci = valueControl(c, id) orelse return error.UnknownNode;
    c.list.items[ci].value.orientation = o;
    try c.finish();
}

/// Number field: canvas pixels of pointer travel per step.
pub fn setScrub(c: *Controls, id: Id, px: f32) Error!void {
    const ci = valueControl(c, id) orelse return error.UnknownNode;
    if (!(px > 0 and std.math.isFinite(px))) return error.InvalidValue;
    c.list.items[ci].value.scrub_px = px;
}

fn valueControl(c: *const Controls, id: Id) ?u32 {
    const ci = c.controlOf(id) orelse return null;
    return switch (c.list.items[ci].kind) {
        .slider, .number_field => ci,
        else => null,
    };
}

fn isVertical(c: *Controls, ci: u32) bool {
    const v = &c.list.items[ci].value;
    return switch (v.orientation) {
        .horizontal => false,
        .vertical => true,
        .auto => blk: {
            const rt = &c.screen.runtime;
            const t = rt.slot(v.track) orelse break :blk false;
            break :blk rt.nodes[t].rect.h > rt.nodes[t].rect.w;
        },
    };
}

const Axis = struct { vertical: bool, start: f32, travel: f32, thumb: f32 };

/// Track start (canvas, along the axis), the thumb's travel and its length. The thumb's layout place is the track's
/// start edge: its position offset moves it from there.
fn axis(c: *Controls, ci: u32) Error!?Axis {
    const rt = &c.screen.runtime;
    const v = c.list.items[ci].value;
    const track = rt.slot(v.track) orelse return null;
    const thumb = rt.slot(v.thumb) orelse return null;
    const vertical = isVertical(c, ci);
    const tr = rt.nodes[track].rect;
    const th = rt.nodes[thumb].rect;
    const abs = (try c.screen.read(v.track)).rect;
    const thumb_len = if (vertical) th.h else th.w;
    return .{
        .vertical = vertical,
        .start = if (vertical) abs.y else abs.x,
        .travel = @max(0, (if (vertical) tr.h else tr.w) - thumb_len),
        .thumb = thumb_len,
    };
}

fn devicePos(c: *Controls, x: f32, y: f32, vertical: bool) f32 {
    const p = ui.layout.deviceToCanvas(&c.screen.runtime, .{ x, y });
    return if (vertical) p[1] else p[0];
}

/// A press on the slider: a press on the thumb grabs it where it was hit, a press on the track jumps the thumb under
/// the pointer. Returns the grab offset (canvas pixels from the thumb's leading edge) for `sliderMove`.
pub fn sliderPress(c: *Controls, ci: u32, handler: Id, x: f32, y: f32) Error!f32 {
    const v = &c.list.items[ci].value;
    v.origin = v.value;
    const a = try axis(c, ci) orelse return 0;
    const p = devicePos(c, x, y, a.vertical);
    if (Controls.isWithin(&c.screen.runtime, handler, v.thumb)) {
        const r = (try c.screen.read(v.thumb)).rect;
        return p - (if (a.vertical) r.y else r.x);
    }
    const grab = a.thumb / 2;
    _ = try sliderTo(c, ci, p, grab, a);
    return grab;
}

pub fn sliderMove(c: *Controls, ci: u32, x: f32, y: f32, grab: f32) Error!void {
    const a = try axis(c, ci) orelse return;
    _ = try sliderTo(c, ci, devicePos(c, x, y, a.vertical), grab, a);
}

fn sliderTo(c: *Controls, ci: u32, p: f32, grab: f32, a: Axis) Error!bool {
    const v = &c.list.items[ci].value;
    if (a.travel <= 0) return put(c, ci, v.min);
    var t = std.math.clamp((p - grab - a.start) / a.travel, 0, 1);
    // Vertical sliders grow upwards; a mirrored horizontal one grows leftwards (its track start is on the right).
    if (a.vertical or c.screen.view.rtl) t = 1 - t;
    return put(c, ci, v.min + t * (v.max - v.min));
}

/// `value_committed` for a pointer interaction that changed the value.
pub fn commit(c: *Controls, ci: u32) void {
    const ctl = &c.list.items[ci];
    if (ctl.value.value != ctl.value.origin) {
        c.emit(.{ .kind = .value_committed, .node = ctl.id, .value = ctl.value.value });
        ctl.value.origin = ctl.value.value;
    }
}

pub fn beginScrub(c: *Controls, ci: u32) void {
    const v = &c.list.items[ci].value;
    v.origin = v.value;
    v.scrub = 0;
}

/// A scrub drag moved by `dx` drawable pixels.
pub fn scrub(c: *Controls, ci: u32, dx: f32) Error!void {
    const v = &c.list.items[ci].value;
    const fine: f32 = if (c.mods.shift) 0.1 else 1;
    v.scrub += dx / c.screen.runtime.scale / v.scrub_px * unit(v) * fine;
    v.scrub = std.math.clamp(v.origin + v.scrub, v.min, v.max) - v.origin;
    _ = try put(c, ci, v.origin + v.scrub);
}

/// Moves the thumb to the value. Called from `finish`, so a resize or a new range follows without relayout.
pub fn placeThumb(c: *Controls, ci: u32) Error!void {
    const rt = &c.screen.runtime;
    const v = c.list.items[ci].value;
    const track = rt.slot(v.track) orelse return;
    const thumb = rt.slot(v.thumb) orelse return;
    const vertical = isVertical(c, ci);
    const tr = rt.nodes[track].rect;
    const th = rt.nodes[thumb].rect;
    const travel = @max(0, if (vertical) tr.h - th.h else tr.w - th.w);
    const t = if (v.max > v.min) (v.value - v.min) / (v.max - v.min) else 0;
    // The layout mirrors the thumb's place, a position offset is not mirrored.
    const run: f32 = if (c.screen.view.rtl) -travel else travel;
    try c.screen.node(v.thumb).setPositionOffset(if (vertical) .{ 0, (1 - t) * travel } else .{ t * run, 0 });
}

/// Arrow keys, Home and End. A slider takes all four arrows, a number field Up and Down.
pub fn valueKey(c: *Controls, ci: u32, k: Key) Error!bool {
    const ctl = &c.list.items[ci];
    const slider = ctl.kind == .slider;
    const v = &ctl.value;
    const u = unit(v);
    const target: f32 = switch (k) {
        .left => if (slider) v.value - u else return false,
        .right => if (slider) v.value + u else return false,
        .down => v.value - u,
        .up => v.value + u,
        .home => v.min,
        .end => v.max,
        else => return false,
    };
    try nudge(c, ci, target);
    return true;
}

pub fn valuePage(c: *Controls, ci: u32, down: bool) Error!bool {
    const v = &c.list.items[ci].value;
    try nudge(c, ci, v.value + @as(f32, if (down) -10 else 10) * unit(v));
    return true;
}

/// One notch of the wheel: `dy` is in the `Controls.wheel` convention (negative is up and raises the value).
pub fn wheelValue(c: *Controls, ci: u32, dy: f32) Error!void {
    const v = &c.list.items[ci].value;
    if (dy == 0) return;
    try nudge(c, ci, v.value + (if (dy < 0) unit(v) else -unit(v)));
}

/// A keyboard or wheel change: changed and committed in one go.
fn nudge(c: *Controls, ci: u32, target: f32) Error!void {
    const v = &c.list.items[ci].value;
    v.origin = v.value;
    _ = try put(c, ci, target);
    commit(c, ci);
    try c.finish();
}

// ── list view ────────────────────────────────────────────────────────────────────────────────

pub const none: u32 = std.math.maxInt(u32);

pub const Row = struct {
    id: Id,
    label: ?Id = null,
    /// The item this row shows, `none` when it is hidden.
    index: u32 = none,
    /// The row shows a new item whose text the caller has not filled yet (`pollRow`).
    dirty: bool = false,
    /// 0 unknown, 1 normal, 2 selected, 3 highlighted: the `list_row` state applied.
    look: u8 = 0,
};

pub const List = struct {
    rows: []Row = &.{},
    count: u32 = 0,
    row_h: f32 = 0,
    /// Rows kept above and below the viewport.
    margin: u32 = 2,
    /// Bytes reserved for each row's `Label`.
    label_bytes: usize = default_label_bytes,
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

pub fn listControl(c: *const Controls, id: Id) ?u32 {
    const ci = c.controlOf(id) orelse return null;
    return if (c.list.items[ci].kind == .list_view) ci else null;
}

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

fn clipHeight(c: *Controls, ci: u32) f32 {
    const rt = &c.screen.runtime;
    return heightOf(rt, rt.slot(c.list.items[ci].clip) orelse return 0);
}

fn clearRows(c: *Controls, ci: u32) void {
    const l = &c.list.items[ci].list;
    for (l.rows) |r| c.screen.removeItem(r.id) catch {};
    if (l.rows.len != 0) c.gpa.free(l.rows);
    l.rows = &.{};
}

pub const RowsOptions = struct {
    /// The viewport height in canvas pixels. Null reads the list's laid-out `Clip`, which must be shown or have a fixed
    /// height (a hidden percent-sized list has no viewport yet: `setRows` then fails with `NotLaidOut`).
    viewport: ?f32 = null,
    /// Rows kept above and below the viewport.
    margin: u32 = 2,
    /// Bytes reserved for each row's `Label` (`setItems` grows it to its longest item).
    label_bytes: usize = default_label_bytes,
};

/// Creates the pool of row items of `component` under the list's `Inner`: enough for the viewport plus a margin, one
/// fixed height (the row component's own). Allocates; call it again after the viewport grew. Rows are positioned with
/// `setPositionOffset`, so the `Inner` of a list is a free container (not a column).
pub fn setRows(c: *Controls, id: Id, component: []const u8, o: RowsOptions) Error!void {
    const ci = listControl(c, id) orelse return error.UnknownNode;
    const rt = &c.screen.runtime;
    _ = try ui.layout.ensure(rt, c.screen.view);
    const view = o.viewport orelse clipHeight(c, ci);
    if (!(view > 0 and std.math.isFinite(view))) return error.NotLaidOut;
    clearRows(c, ci);
    const inner = c.list.items[ci].inner;
    const probe = try c.screen.addItem(inner, component);
    errdefer c.screen.removeItem(probe) catch {};
    _ = try ui.layout.ensure(rt, c.screen.view);
    const row_h = heightOf(rt, rt.slot(probe).?);
    if (!(row_h > 0)) return error.InvalidValue;
    const n: usize = @as(usize, @intFromFloat(@ceil(view / row_h))) + 1 + 2 * @as(usize, o.margin);
    var label_len = o.label_bytes;
    if (c.list.items[ci].list.items) |items| for (items) |item| {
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
        r.label = if (label) |l| rt.publicId(l) else null;
        if (label) |l| if (rt.nodes[l].p.text != null) try c.screen.node(rt.publicId(l)).reserveText(label_len, null);
    }
    // Grow the state scratch buffers now: selecting a row state later must not allocate.
    for ([_][]const u8{ "normal", "selected", "highlighted" }) |name| rt.checkState(probe, "list_row", name) catch |err| switch (err) {
        error.UnknownState, error.UnknownNode => {},
        else => return err,
    };
    const l = &c.list.items[ci].list;
    l.rows = rows;
    l.row_h = row_h;
    l.margin = o.margin;
    l.label_bytes = label_len;
    try applyHeight(c, ci);
    try c.finish();
}

fn applyHeight(c: *Controls, ci: u32) Error!void {
    const l = c.list.items[ci].list;
    if (l.row_h > 0) try c.screen.node(c.list.items[ci].inner).set(.h, .{ .px = l.row_h * @as(f32, @floatFromInt(l.count)) });
}

/// Sets the number of items. A multi selection allocates its bit set here.
pub fn setCount(c: *Controls, id: Id, n: u32) Error!void {
    const ci = listControl(c, id) orelse return error.UnknownNode;
    const l = &c.list.items[ci].list;
    if (l.multi) try resizeBits(c, l, n);
    l.count = n;
    l.anchor = @min(l.anchor, n -| 1);
    if (l.cursor) |cur| if (cur >= n) {
        l.cursor = null;
    };
    for (l.rows) |*r| {
        r.dirty = true;
        r.look = 0;
    }
    try applyHeight(c, ci);
    try c.finish();
}

fn resizeBits(c: *Controls, l: *List, n: u32) Error!void {
    const words = (@as(usize, n) + 63) / 64;
    const bits = try c.gpa.alloc(u64, words);
    @memset(bits, 0);
    const keep = @min(words, l.bits.len);
    @memcpy(bits[0..keep], l.bits[0..keep]);
    if (n % 64 != 0 and words > 0) bits[words - 1] &= (@as(u64, 1) << @intCast(n % 64)) - 1;
    if (l.bits.len != 0) c.gpa.free(l.bits);
    l.bits = bits;
}

/// A list of plain strings: sets the count and fills each row's `Label` itself. The slice must outlive the list.
pub fn setItems(c: *Controls, id: Id, items: []const []const u8) Error!void {
    const ci = listControl(c, id) orelse return error.UnknownNode;
    var longest: usize = 0;
    for (items) |item| longest = @max(longest, item.len);
    const l = &c.list.items[ci].list;
    if (longest > l.label_bytes) {
        for (l.rows) |r| if (r.label) |label| try c.screen.node(label).reserveText(longest, null);
        l.label_bytes = longest;
    }
    l.items = items;
    try setCount(c, id, @intCast(items.len));
}

/// Multi selection: Ctrl+click toggles, Shift+click and Shift+arrows select a range. Allocates.
pub fn setMultiSelect(c: *Controls, id: Id, on: bool) Error!void {
    const ci = listControl(c, id) orelse return error.UnknownNode;
    const l = &c.list.items[ci].list;
    if (l.multi == on) return;
    if (on) {
        try resizeBits(c, l, l.count);
        l.multi = true;
        if (l.cursor) |cur| l.bits[cur / 64] |= @as(u64, 1) << @intCast(cur % 64);
    } else {
        l.multi = false;
        if (l.bits.len != 0) c.gpa.free(l.bits);
        l.bits = &.{};
    }
    try c.finish();
}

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
    const ci = listControl(c, id) orelse return error.UnknownNode;
    const l = &c.list.items[ci].list;
    if (index) |i| {
        selectRow(c, ci, i, .replace);
    } else {
        l.cursor = null;
        if (l.multi) @memset(l.bits, 0);
    }
    try c.finish();
}

pub fn visibleRange(c: *Controls, id: Id) ?Range {
    const ci = listControl(c, id) orelse return null;
    const ctl = &c.list.items[ci];
    const l = ctl.list;
    if (l.rows.len == 0 or l.count == 0) return .{ .first = 0, .count = 0 };
    const top: u32 = @intFromFloat(@floor(ctl.scroll.y / l.row_h));
    const end: u32 = @min(l.count, @as(u32, @intFromFloat(@ceil((ctl.scroll.y + clipHeight(c, ci)) / l.row_h))));
    return .{ .first = top, .count = end -| top };
}

pub fn rowNode(c: *const Controls, id: Id, index: u32) ?Id {
    const ci = listControl(c, id) orelse return null;
    for (c.list.items[ci].list.rows) |r| if (r.index == index) return r.id;
    return null;
}

pub const RowRef = struct { index: u32, node: Id };

/// The next row that shows a new item and has not been filled yet; call it until null after scrolling or `setCount`.
pub fn pollRow(c: *Controls, id: Id) ?RowRef {
    const ci = listControl(c, id) orelse return null;
    for (c.list.items[ci].list.rows) |*r| if (r.dirty and r.index != none) {
        r.dirty = false;
        return .{ .index = r.index, .node = r.id };
    };
    return null;
}

/// Marks every row unfilled (the data changed).
pub fn invalidateRows(c: *Controls, id: Id) void {
    const ci = listControl(c, id) orelse return;
    for (c.list.items[ci].list.rows) |*r| r.dirty = true;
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

fn setLabel(c: *Controls, label: Id, text: []const u8) Error!void {
    try c.screen.node(label).set(.text, .{ .literal = text });
}

/// Binds rows to the visible window and applies their states. Called from `finish`: scrolling only moves rows that
/// left the window to the other end (`setPositionOffset`, a text write when the list owns its strings).
pub fn syncRows(c: *Controls, ci: u32) Error!void {
    const ctl = &c.list.items[ci];
    const l = &ctl.list;
    if (l.rows.len == 0) return;
    const p: u32 = @intCast(l.rows.len);
    const top: u32 = @intFromFloat(@max(0, @floor(ctl.scroll.y / l.row_h)));
    const first: u32 = if (l.count <= p) 0 else @min(top -| l.margin, l.count - p);
    for (l.rows, 0..) |*r, s| {
        // Item k lives in row k % p, so a scroll rebinds only the rows that left the window.
        const k = first + @as(u32, @intCast((s + p - first % p) % p));
        const want: u32 = if (k < l.count) k else none;
        if (r.index != want) {
            const node = c.screen.node(r.id);
            if (want == none) {
                try node.set(.visible, false);
            } else {
                if (r.index == none) try node.set(.visible, true);
                try node.setPositionOffset(.{ 0, @as(f32, @floatFromInt(want)) * l.row_h });
                r.dirty = true;
            }
            r.index = want;
            r.look = 0;
        }
        if (r.index == none) continue;
        if (r.dirty) if (l.items) |items| {
            if (r.label) |label| try setLabel(c, label, items[r.index]);
            r.dirty = false;
        };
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

/// Scrolls the minimum to show row `index` completely.
pub fn scrollToIndex(c: *Controls, id: Id, index: u32) Error!void {
    const ci = listControl(c, id) orelse return error.UnknownNode;
    try scrollIndex(c, ci, index);
}

fn scrollIndex(c: *Controls, ci: u32, index: u32) Error!void {
    // The scroll range may be stale when the list was hidden until now.
    try c.finish();
    const ctl = &c.list.items[ci];
    const l = ctl.list;
    if (l.row_h <= 0) return;
    const top = @as(f32, @floatFromInt(index)) * l.row_h;
    const view = clipHeight(c, ci);
    var y = ctl.scroll.y;
    if (top < y) y = top else if (top + l.row_h > y + view) y = top + l.row_h - view;
    ctl.scroll.scrollTo(ctl.scroll.x, y);
    try c.finish();
}

fn moveCursor(c: *Controls, ci: u32, to: u32, mods: Mods) Error!void {
    selectRow(c, ci, to, if (mods.shift) .range else .replace);
    try scrollIndex(c, ci, to);
}

/// Up, Down, Home, End; Enter and Space activate the selected row.
pub fn listKey(c: *Controls, ci: u32, k: Key, mods: Mods) Error!bool {
    const l = c.list.items[ci].list;
    switch (k) {
        .enter, .space => {
            if (l.cursor) |cur| try pick(c, ci, cur);
            return true;
        },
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

pub fn listPage(c: *Controls, ci: u32, down: bool, mods: Mods) Error!bool {
    const l = c.list.items[ci].list;
    if (l.count == 0 or l.row_h <= 0) return true;
    const page: u32 = @max(1, @as(u32, @intFromFloat(@floor(clipHeight(c, ci) / l.row_h))));
    const cur = l.cursor orelse 0;
    try moveCursor(c, ci, if (down) @min(cur +| page, l.count - 1) else cur -| page, mods);
    return true;
}

/// A click at (`x`, `y`) on the list: select the row under it, then activate it.
pub fn clickRow(c: *Controls, ci: u32, x: f32, y: f32) Error!void {
    const h = try c.hitAt(x, y) orelse return;
    const index = rowAt(c, ci, h) orelse return;
    selectRow(c, ci, index, if (c.mods.ctrl) .toggle else if (c.mods.shift) .range else .replace);
    try pick(c, ci, index);
}

fn pick(c: *Controls, ci: u32, index: u32) Error!void {
    const ctl = &c.list.items[ci];
    if (ctl.list.owner) |dropdown| if (dropdownControl(c, dropdown) != null) return pickDropdown(c, dropdown, index);
    c.emit(.{ .kind = .clicked, .node = ctl.id, .index = index });
}

// ── popups ───────────────────────────────────────────────────────────────────────────────────

pub const max_popups = 4;

pub const Popup = struct {
    node: Id,
    dismiss: bool,
    /// What had the focus when the popup opened.
    prev_focus: ?Id,
    /// What the popup focused on opening, and whether it dropped the focus because it had nothing to focus.
    focus_to: ?Id = null,
    blurred: bool = false,
};

pub const PopupOptions = struct {
    /// The popup opens below this node, above it when there is no room below, and stays on screen.
    anchor: ?Id = null,
    /// Or at this canvas point.
    at: ?[2]f32 = null,
    /// A press outside closes the popup (the press does not reach what is underneath), and the keyboard focus stays
    /// inside it.
    dismiss_outside: bool = true,
    /// Gets the focus; defaults to the first focusable control inside.
    focus: ?Id = null,
    /// Sets the popup's width to the anchor's.
    match_width: bool = false,
};

fn popupIndex(c: *const Controls, node: Id) ?usize {
    for (c.popups[0..c.popup_len], 0..) |p, i| if (p.node == node) return i;
    return null;
}

pub fn isOpen(c: *const Controls, node: Id) bool {
    return popupIndex(c, node) != null;
}

/// The lowest popup that traps input: everything from it up is the scope.
fn modalIndex(c: *const Controls) ?usize {
    var i = c.popup_len;
    while (i > 0) {
        i -= 1;
        if (c.popups[i].dismiss) return i;
    }
    return null;
}

/// The node that scopes the Tab chain while a modal popup is open.
pub fn modalNode(c: *const Controls) ?Id {
    return c.popups[modalIndex(c) orelse return null].node;
}

/// Whether input at `handler` reaches the controls: always without a modal popup, else only inside one.
pub fn insideScope(c: *const Controls, handler: ?Id) bool {
    const m = modalIndex(c) orelse return true;
    const h = handler orelse return false;
    for (c.popups[m..c.popup_len]) |p| if (Controls.isWithin(&c.screen.runtime, h, p.node)) return true;
    return false;
}

/// A press outside the modal scope: closes it.
pub fn dismissModal(c: *Controls) Error!void {
    if (modalIndex(c)) |m| try closeFrom(c, m);
}

pub fn closeTop(c: *Controls) Error!void {
    if (c.popup_len > 0) try closeFrom(c, c.popup_len - 1);
}

pub fn closePopup(c: *Controls, node: Id) Error!void {
    if (popupIndex(c, node)) |i| try closeFrom(c, i);
}

/// Closes popup `i` and the ones above it, raising `popup_closed` for each, and gives the focus back when it was in
/// them (or they had taken it): a control focused meanwhile elsewhere keeps it.
fn closeFrom(c: *Controls, i: usize) Error!void {
    const rt = &c.screen.runtime;
    const restore = c.popups[i].prev_focus;
    const current = c.focused();
    var owns = false;
    for (c.popups[i..c.popup_len]) |p| {
        if (current) |f| {
            if (Controls.isWithin(rt, f, p.node) or p.focus_to == f) owns = true;
        } else if (p.blurred) owns = true;
    }
    while (c.popup_len > i) {
        c.popup_len -= 1;
        const p = c.popups[c.popup_len];
        if (c.screen.runtime.slot(p.node) != null) try c.screen.node(p.node).set(.visible, false);
        c.emit(.{ .kind = .popup_closed, .node = p.node });
    }
    if (!owns) return;
    if (restore) |r| if (try c.focus(r)) return;
    try c.blur();
}

pub fn openPopup(c: *Controls, node: Id, o: PopupOptions) Error!void {
    const rt = &c.screen.runtime;
    const index = rt.slot(node) orelse return error.UnknownNode;
    if (isOpen(c, node)) return;
    try checkRootChild(c, node);
    if (c.popup_len == max_popups) return error.OutOfMemory;
    const handle = c.screen.node(node);
    if (o.match_width) if (o.anchor) |a| try handle.set(.w, .{ .px = (try c.screen.read(a)).rect.w });
    try handle.set(.visible, true);
    if (o.anchor) |a| {
        const r = (try c.screen.read(a)).rect;
        try place(c, node, r.x, r.y, r.h);
    } else if (o.at) |p| try place(c, node, p[0], p[1], 0);
    c.popups[c.popup_len] = .{ .node = node, .dismiss = o.dismiss_outside, .prev_focus = c.focused() };
    c.popup_len += 1;
    const target = o.focus orelse firstFocusable(c, index);
    const took = if (target) |t| try c.focus(t) else false;
    const entry = &c.popups[c.popup_len - 1];
    entry.focus_to = if (took) target else null;
    // A modal popup with nothing to focus still takes the keys: Enter must not click what is underneath.
    if (!took and o.dismiss_outside) {
        try c.blur();
        entry.blurred = true;
    }
}

/// Popup and tooltip nodes are direct children of the screen root, after everything else. The root is the one node a
/// host hit policy lets search outside its own rectangle, and no container sits between a popup and the screen to
/// swallow input.
fn checkRootChild(c: *const Controls, node: Id) Error!void {
    const rt = &c.screen.runtime;
    const index = rt.slot(node) orelse return error.UnknownNode;
    if (rt.nodes[index].parent != 0) return error.InvalidValue;
}

fn firstFocusable(c: *Controls, root: Index) ?Id {
    const rt = &c.screen.runtime;
    var i = Controls.nextInSubtree(rt, root, root);
    while (i) |index| : (i = Controls.nextInSubtree(rt, root, index)) {
        const ci = c.by_id.get(rt.publicId(index)) orelse continue;
        if (c.focusable(ci)) return rt.publicId(index);
    }
    return null;
}

/// The part of the canvas the player sees (the view's pixels less the safe-area insets), in canvas pixels: it follows
/// zoom and letterboxing.
fn visibleCanvas(c: *const Controls) [4]f32 {
    const rt = &c.screen.runtime;
    const v = c.screen.view;
    const lo = ui.layout.deviceToCanvas(rt, .{ v.safe[0], v.safe[1] });
    const hi = ui.layout.deviceToCanvas(rt, .{ v.pixels[0] - v.safe[2], v.pixels[1] - v.safe[3] });
    return .{ lo[0], lo[1], hi[0], hi[1] };
}

/// Puts `node` below the rectangle (x, y, h), above it when it does not fit below, and keeps it on screen. The node
/// is placed by `x` and `y` offsets from its parent, the screen root.
fn place(c: *Controls, node: Id, ax: f32, ay: f32, ah: f32) Error!void {
    const rt = &c.screen.runtime;
    const size = (try c.screen.read(node)).rect;
    const parent = rt.nodes[rt.slot(node).?].parent orelse return;
    const origin = (try c.screen.read(rt.publicId(parent))).rect;
    const area = visibleCanvas(c);
    var y = ay + ah;
    if (y + size.h > area[3] and ay - size.h >= area[1]) y = ay - size.h;
    const handle = c.screen.node(node);
    try handle.set(.x, std.math.clamp(ax, area[0], @max(area[0], area[2] - size.w)) - origin.x);
    try handle.set(.y, std.math.clamp(y, area[1], @max(area[1], area[3] - size.h)) - origin.y);
}

// ── dropdown ─────────────────────────────────────────────────────────────────────────────────

pub const Dropdown = struct {
    popup: ?Id = null,
    list: ?Id = null,
    label: ?Id = null,
    selected: ?u32 = null,
};

fn dropdownControl(c: *const Controls, id: Id) ?u32 {
    const ci = c.controlOf(id) orelse return null;
    return if (c.list.items[ci].kind == .dropdown) ci else null;
}

/// Gives a dropdown its `popup` node (somewhere in the overlay, hidden, holding a `list_view`) and its `items`. The
/// popup's list shows the items; the dropdown's `Label` shows the selected one.
pub fn setDropdown(c: *Controls, id: Id, popup: Id, items: []const []const u8) Error!void {
    const di = dropdownControl(c, id) orelse return error.UnknownNode;
    const rt = &c.screen.runtime;
    const root = rt.slot(popup) orelse return error.UnknownNode;
    try checkRootChild(c, popup);
    var found: ?u32 = null;
    var i = Controls.nextInSubtree(rt, root, root);
    while (i) |index| : (i = Controls.nextInSubtree(rt, root, index)) {
        const ci = c.by_id.get(rt.publicId(index)) orelse continue;
        if (c.list.items[ci].kind == .list_view) {
            found = ci;
            break;
        }
    }
    const lci = found orelse return error.MissingParts;
    const list_id = c.list.items[lci].id;
    const label = Controls.findNamed(rt, rt.slot(id).?, "Label", "Label");
    var longest: usize = default_label_bytes;
    for (items) |item| longest = @max(longest, item.len);
    if (label) |l| if (rt.nodes[l].p.text != null) try c.screen.node(rt.publicId(l)).reserveText(longest, null);
    const d = &c.list.items[di].dropdown;
    // A selection carried over a hot reload stays when it still exists.
    const keep: ?u32 = if (d.selected) |sel| (if (sel < items.len) sel else null) else null;
    d.* = .{ .popup = popup, .list = list_id, .label = if (label) |l| rt.publicId(l) else null, .selected = keep };
    c.list.items[lci].list.owner = id;
    try setItems(c, list_id, items);
    try writeLabel(c, di);
}

fn writeLabel(c: *Controls, di: u32) Error!void {
    const d = c.list.items[di].dropdown;
    const label = d.label orelse return;
    const lci = c.controlOf(d.list orelse return) orelse return;
    const items = c.list.items[lci].list.items orelse return;
    try setLabel(c, label, if (d.selected) |s| items[s] else "");
}

pub fn setDropdownSelected(c: *Controls, id: Id, index: ?u32) Error!void {
    const di = dropdownControl(c, id) orelse return error.UnknownNode;
    const d = &c.list.items[di].dropdown;
    const lci = c.controlOf(d.list orelse return) orelse return;
    if (index) |i| if (i >= c.list.items[lci].list.count) return error.InvalidValue;
    if (d.selected == index) return;
    d.selected = index;
    try writeLabel(c, di);
    if (index) |i| c.emit(.{ .kind = .selected, .node = id, .index = i });
}

pub fn dropdownSelected(c: *const Controls, id: Id) ?u32 {
    return c.list.items[dropdownControl(c, id) orelse return null].dropdown.selected;
}

fn pickDropdown(c: *Controls, dropdown: Id, index: u32) Error!void {
    const di = dropdownControl(c, dropdown) orelse return;
    try setDropdownSelected(c, dropdown, index);
    if (c.list.items[di].dropdown.popup) |popup| try closePopup(c, popup);
}

pub fn openDropdown(c: *Controls, di: u32) Error!void {
    const ctl = &c.list.items[di];
    const popup = ctl.dropdown.popup orelse return;
    const list_id = ctl.dropdown.list orelse return;
    const lci = c.controlOf(list_id) orelse return;
    c.list.items[lci].list.cursor = c.list.items[di].dropdown.selected;
    try openPopup(c, popup, .{ .anchor = ctl.id, .match_width = true, .focus = list_id });
    try scrollIndex(c, lci, c.list.items[di].dropdown.selected orelse 0);
}

// ── tooltip ──────────────────────────────────────────────────────────────────────────────────

pub const TipState = enum { idle, waiting, shown, blocked };

pub const Tip = struct {
    node: ?Id = null,
    label: ?Id = null,
    /// The control the pointer rests on, when it has tooltip text.
    ctl: ?u32 = null,
    state: TipState = .idle,
    /// Bytes reserved for the tooltip text (`Config.tooltip_bytes`); longer text is cut.
    capacity: usize = 0,
    t: f32 = 0,
    /// Pointer, drawable pixels.
    pos: [2]f32 = .{ 0, 0 },
};

/// Names the node that shows tooltips: hidden, in the overlay, with its text on the node or on a descendant `Label`.
pub fn setTooltipNode(c: *Controls, node: Id) Error!void {
    const rt = &c.screen.runtime;
    const index = rt.slot(node) orelse return error.UnknownNode;
    try checkRootChild(c, node);
    const label = Controls.findNamed(rt, index, "Label", "Label") orelse index;
    if (rt.nodes[label].p.text == null) return error.MissingParts;
    try c.screen.node(rt.publicId(label)).reserveText(c.cfg.tooltip_bytes, null);
    try c.screen.node(node).set(.visible, false);
    c.tip = .{ .node = node, .label = rt.publicId(label), .capacity = c.cfg.tooltip_bytes };
}

pub fn hideTip(c: *Controls) Error!void {
    if (c.tip.state == .shown) if (c.tip.node) |n| if (c.screen.runtime.slot(n) != null) try c.screen.node(n).set(.visible, false);
    if (c.tip.state != .idle) c.tip.state = .idle;
}

/// The mouse rests at (`x`, `y`) over control `ci` (or none).
pub fn tipHover(c: *Controls, ci: ?u32, x: f32, y: f32) Error!void {
    c.tip.pos = .{ x, y };
    const want: ?u32 = if (ci) |i| (if (c.list.items[i].tooltip.len != 0) i else null) else null;
    if (want == c.tip.ctl and c.tip.state != .idle) return;
    try hideTip(c);
    c.tip.ctl = want;
    c.tip.t = 0;
    c.tip.state = if (want != null) .waiting else .idle;
}

/// `text` cut to `cap` bytes on a character boundary.
fn clip(text: []const u8, cap: usize) []const u8 {
    if (text.len <= cap) return text;
    var n = cap;
    while (n > 0 and text[n] & 0xC0 == 0x80) n -= 1;
    return text[0..n];
}

/// A press hides the tooltip and keeps it hidden until the pointer moves to another control.
pub fn tipPress(c: *Controls) Error!void {
    const was = c.tip.state;
    try hideTip(c);
    if (was != .idle) c.tip.state = .blocked;
}

pub fn tipStep(c: *Controls, dt: f32) Error!void {
    if (c.tip.state != .waiting or c.cfg.device != .mouse or c.tip.node == null) return;
    c.tip.t += dt;
    if (c.tip.t < c.cfg.tooltip_delay) return;
    const ci = c.tip.ctl orelse return;
    const node = c.tip.node.?;
    try c.screen.node(c.tip.label.?).set(.text, .{ .literal = clip(c.list.items[ci].tooltip, c.tip.capacity) });
    try c.screen.node(node).set(.visible, true);
    const p = ui.layout.deviceToCanvas(&c.screen.runtime, c.tip.pos);
    // Below the cursor; above it when there is no room.
    try place(c, node, p[0], p[1], 20);
    c.tip.state = .shown;
}

// ── focus ────────────────────────────────────────────────────────────────────────────────────

/// Scrolls the scroll views around control `ci` the minimum that puts its rectangle inside their clips.
pub fn reveal(c: *Controls, ci: u32) Error!void {
    const rt = &c.screen.runtime;
    const id = c.list.items[ci].id;
    var cur: ?Index = rt.nodes[rt.slot(id) orelse return].parent;
    while (cur) |index| : (cur = rt.nodes[index].parent) {
        const sc = c.by_id.get(rt.publicId(index)) orelse continue;
        const view = &c.list.items[sc];
        if (!Controls.scrolls(view.kind)) continue;
        const r = (try c.screen.read(id)).rect;
        const v = (try c.screen.read(view.clip)).rect;
        var x = view.scroll.x;
        var y = view.scroll.y;
        // A control taller than the clip shows its top.
        if (r.y < v.y or r.h > v.h) y += r.y - v.y else if (r.y + r.h > v.y + v.h) y += r.y + r.h - (v.y + v.h);
        if (r.x < v.x or r.w > v.w) x += r.x - v.x else if (r.x + r.w > v.x + v.w) x += r.x + r.w - (v.x + v.w);
        if (x == view.scroll.x and y == view.scroll.y) continue;
        view.scroll.scrollTo(x, y);
        try c.finish();
    }
}
