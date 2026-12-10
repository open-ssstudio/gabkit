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
const lists = @import("list.zig");
const props = @import("props.zig");
const color = @import("color.zig");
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
    // Steps count from the minimum, unless it is so far out (an unbounded float, a 64-bit integer) that `r - min` would
    // overflow or lose every digit: then from zero.
    const base: f32 = if (@abs(v.min) <= 1e6) v.min else 0;
    return std.math.clamp(base + @round((r - base) / v.step) * v.step, v.min, v.max);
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
    // The fields of a colour picker raise `color_changed` through the picker instead.
    if (ctl.kind == .number_field and try color.fieldChanged(c, ctl.id)) return true;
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

/// Gives a number field its range, decimals and value in one go with no event and no layout pass: a property grid
/// fills its recycled rows with it (from inside the list's own sync, where `setRange` and `setValue` must not run).
pub fn setFields(c: *Controls, ci: u32, min: f32, max: f32, step: f32, decimals: u8, x: f32) Error!void {
    const v = &c.list.items[ci].value;
    v.min = min;
    v.max = max;
    v.step = step;
    v.decimals = decimals;
    v.value = std.math.clamp(x, min, max);
    try writeText(c, ci);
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

/// Internal: shared with `controls.zig`, not part of the API.
pub fn isVertical(c: *Controls, ci: u32) bool {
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
        if (ctl.kind == .number_field and color.fieldCommitted(c, ctl.id)) {
            ctl.value.origin = ctl.value.value;
            return;
        }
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

/// Arrow keys, Home, End, PageUp and PageDown. A slider takes all four arrows, a number field Up and Down.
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
        // Page keys take ten steps: PageUp raises the value.
        .page_up => v.value + 10 * u,
        .page_down => v.value - 10 * u,
        else => return false,
    };
    try nudge(c, ci, target);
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

// ── popups ───────────────────────────────────────────────────────────────────────────────────

/// Three menu levels plus a dropdown and a picker popup.
pub const max_popups = 6;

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
    // A shown global-tooltip card is a root child outside every popup, but it belongs to whatever opened it.
    return c.gt.inShownCard(c, h);
}

/// Whether keyboard focus on `id` is allowed while a modal popup is open: no modal, or `id` is inside a popup from the modal
/// up (a non-modal popup above it counts) or is the control a popup focused.
pub fn focusInside(c: *const Controls, id: Id) bool {
    if (insideScope(c, id)) return true;
    for (c.popups[modalIndex(c) orelse return true .. c.popup_len]) |p| if (p.focus_to == id) return true;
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

/// Closes a popup whose opener is going away (`forget`): the focus is dropped, not given back to the dying control.
pub fn closePopupBlurring(c: *Controls, node: Id) Error!void {
    if (popupIndex(c, node)) |i| {
        c.popups[i].prev_focus = null;
        try closeFrom(c, i);
    }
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

/// Popup and tooltip nodes are direct children of the screen root, after every visible sibling that is not itself a
/// popup (later siblings would paint above and hit before them). The root is the one node a host hit policy lets
/// search outside its own rectangle, and no container sits between a popup and the screen to swallow input. A popup
/// must not take part in the root's layout: the root is a free container, or the popup is `ignore_layout` in a
/// row or column that does not use `gum_positions` (there ignored children still advance the stack).
pub fn checkRootChild(c: *const Controls, node: Id) Error!void {
    const rt = &c.screen.runtime;
    const index = rt.slot(node) orelse return error.UnknownNode;
    if (rt.nodes[index].parent != 0) return error.InvalidValue;
    switch (rt.nodes[0].p.layout) {
        .free => {},
        .row, .column => |stack| if (stack.gum_positions or !rt.nodes[index].p.ignore_layout) return error.InvalidValue,
    }
    var sibling = rt.nodes[index].next;
    while (sibling) |s| : (sibling = rt.nodes[s].next) {
        if (!rt.nodes[s].p.visible) continue;
        const id = rt.publicId(s);
        if (isOpen(c, id) or (c.tip.node != null and c.tip.node.? == id) or c.gt.isCard(id)) continue;
        return error.InvalidValue;
    }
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
pub fn visibleCanvas(c: *const Controls) [4]f32 {
    const rt = &c.screen.runtime;
    const v = c.screen.view;
    const lo = ui.layout.deviceToCanvas(rt, .{ v.safe[0], v.safe[1] });
    const hi = ui.layout.deviceToCanvas(rt, .{ v.pixels[0] - v.safe[2], v.pixels[1] - v.safe[3] });
    return .{ lo[0], lo[1], hi[0], hi[1] };
}

/// Puts `node` below the rectangle (x, y, h), above it when it does not fit below, and keeps it on screen. The node
/// is placed by `x` and `y` offsets from its parent, the screen root.
pub fn place(c: *Controls, node: Id, ax: f32, ay: f32, ah: f32) Error!void {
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

pub fn dropdownControl(c: *const Controls, id: Id) ?u32 {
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
    try lists.setItems(c, list_id, items);
    try writeLabel(c, di);
}

fn setLabel(c: *Controls, label: Id, text: []const u8) Error!void {
    try c.screen.node(label).set(.text, .{ .literal = text });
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

pub fn pickDropdown(c: *Controls, dropdown: Id, index: u32) Error!void {
    const di = dropdownControl(c, dropdown) orelse return;
    try setDropdownSelected(c, dropdown, index);
    if (c.list.items[di].dropdown.popup) |popup| try closePopup(c, popup);
}

pub fn openDropdown(c: *Controls, di: u32) Error!void {
    try props.beforeDropdown(c, di);
    const ctl = &c.list.items[di];
    const popup = ctl.dropdown.popup orelse return;
    const list_id = ctl.dropdown.list orelse return;
    const lci = c.controlOf(list_id) orelse return;
    c.list.items[lci].list.cursor = c.list.items[di].dropdown.selected;
    try openPopup(c, popup, .{ .anchor = ctl.id, .match_width = true, .focus = list_id });
    try lists.scrollIndex(c, lci, c.list.items[di].dropdown.selected orelse 0);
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
    // An open global-tooltip card suppresses this tip: it neither shows nor counts its delay meanwhile.
    if (c.gt.isOpen()) {
        if (c.tip.state == .shown) try hideTip(c);
        if (c.tip.state == .waiting) c.tip.t = 0;
        return;
    }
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
        view.list.pin = null;
        view.scroll.scrollTo(x, y);
        try c.finish();
    }
}
