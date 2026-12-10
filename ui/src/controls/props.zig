//! The property grid of `Controls` (U4e): a recycled list (`list.zig`) of rows generated from a caller-owned array of
//! `Prop`s, a section header or a property with a name and a value kind. See the `controls.zig` header.
//!
//! The caller owns the data and the undo. The grid shows `Prop.value`; an edit raises `prop_changed` (live) and
//! `prop_committed` (the end of the edit; a scrub that comes back to where it began still commits) with the property's
//! index, the new value as a `Value` (a float is rounded to the digits the field shows) and, for a vector, rotation or rect,
//! that was edited in `Event.aux`: on a MIXED property the other components in the value are stale, so the caller applies
//! only that component to each selected object. The caller
//! applies it and calls `setPropValue(index, value)`, which writes it into the array and shows it.
//!
//! The row component (`setRows(grid, "PropRow", .{})`, a FIXED height: a vec2 or a rect fits in one row, a section header
//! is a row of its own) is bound with `bindTree`, so its controls work like any others. It holds nodes named `Name` (the
//! name text, its width is the shared name column), `Expander` (section rows; states `collapsed` and `expanded` of
//! category `expander`, selected on the node, else on the row), `Check` (a `check_box`), `Num1` to `Num4` (`number_field`s,
//! one for an int or a float, two for a vec2, four for a rect), `Drop` (a `dropdown` with a `Label`; the dropdown's
//! popup is the one `setProps` is given, shared by every enum row), `Swatch` (a `button` with a `Color` node whose tint
//! shows the color), `Text` (string, asset and read-only values, plain text), `Pick` (a `button`) and `Reset` (a
//! `button`). Each row shows only the nodes its kind needs. The grid node may hold a `Divider` (a `draggable`) that
//! drags the name column. The row takes the `list_row` states and the `row_kind` states `section` and `prop`.
//!
//! ponytail: rows have one fixed height (vectors, rotation and rect fit in one row of number fields), so a section collapse
//! reshapes the list in place without allocating; per-kind row heights would need the dynamic list and its allocating
//! reshape. Int values travel as `f32` through the number field, exact up to 2^24. A string is edited by the caller
//! (`edit_request`), not by an inline `TextInput` pool: it is one `TextInput` the caller already owns. A read-only row
//! shows its value as plain text.

const std = @import("std");
const ui = @import("gk_ui");
const controls = @import("controls.zig");
const lists = @import("list.zig");
const widgets = @import("widgets.zig");
const Controls = controls.Controls;
const Event = controls.Event;
const Id = controls.Id;
const Error = controls.Error;
const Index = ui.tree.Index;

pub const Kind = enum { section, bool, int, float, choice, string, color, vec2, vec3, rotation, rect, asset };

pub const Value = union(enum) {
    none,
    bool: bool,
    int: i64,
    float: f64,
    /// An index into `Prop.items`.
    choice: u32,
    /// Borrowed from the caller; shown by string and asset properties.
    string: []const u8,
    /// RGBA.
    color: [4]u8,
    vec2: [2]f32,
    vec3: [3]f32,
    /// Quaternion in xyzw order. The grid displays Euler XYZ degrees.
    rotation: [4]f32,
    rect: [4]f32,
};

/// Converts Euler XYZ angles in degrees to a normalized xyzw quaternion. The rotations are applied X, then Y, then Z.
pub fn rotationFromDegrees(degrees: [3]f32) [4]f32 {
    const to_radians = @as(f32, std.math.pi) / 180.0;
    const x = (if (std.math.isFinite(degrees[0])) degrees[0] else 0) * to_radians * 0.5;
    const y = (if (std.math.isFinite(degrees[1])) degrees[1] else 0) * to_radians * 0.5;
    const z = (if (std.math.isFinite(degrees[2])) degrees[2] else 0) * to_radians * 0.5;
    const sx = @sin(x);
    const cx = @cos(x);
    const sy = @sin(y);
    const cy = @cos(y);
    const sz = @sin(z);
    const cz = @cos(z);
    return normalizeRotation(.{
        sx * cy * cz - cx * sy * sz,
        cx * sy * cz + sx * cy * sz,
        cx * cy * sz - sx * sy * cz,
        cx * cy * cz + sx * sy * sz,
    });
}

/// Converts an xyzw quaternion to its canonical Euler XYZ representation in degrees.
pub fn rotationToDegrees(rotation: [4]f32) [3]f32 {
    const q = normalizeRotation(rotation);
    const sin_x_cos_y = 2 * (q[3] * q[0] + q[1] * q[2]);
    const cos_x_cos_y = 1 - 2 * (q[0] * q[0] + q[1] * q[1]);
    const sin_y = std.math.clamp(2 * (q[3] * q[1] - q[2] * q[0]), -1, 1);
    const sin_z_cos_y = 2 * (q[3] * q[2] + q[0] * q[1]);
    const cos_z_cos_y = 1 - 2 * (q[1] * q[1] + q[2] * q[2]);
    const to_degrees = 180.0 / @as(f32, std.math.pi);
    if (@abs(sin_y) >= 0.9999999) {
        const sin_z = 2 * (q[3] * q[2] - q[0] * q[1]);
        const cos_z = 1 - 2 * (q[0] * q[0] + q[2] * q[2]);
        return .{ 0, if (sin_y > 0) 90 else -90, std.math.atan2(sin_z, cos_z) * to_degrees };
    }
    return .{ std.math.atan2(sin_x_cos_y, cos_x_cos_y) * to_degrees, std.math.asin(sin_y) * to_degrees, std.math.atan2(sin_z_cos_y, cos_z_cos_y) * to_degrees };
}

/// Updates one displayed Euler component without decomposing the quaternion or changing the other components.
pub fn editRotationDegrees(current: [3]f32, field: u32, value: f32) [3]f32 {
    var result = current;
    if (field < result.len) result[field] = value;
    return result;
}

fn normalizeRotation(rotation: [4]f32) [4]f32 {
    var length_sq: f32 = 0;
    for (rotation) |component| {
        if (!std.math.isFinite(component)) return .{ 0, 0, 0, 1 };
        length_sq += component * component;
    }
    if (!(length_sq > 1e-20) or !std.math.isFinite(length_sq)) return .{ 0, 0, 0, 1 };
    const inverse_length = 1 / @sqrt(length_sq);
    return .{ rotation[0] * inverse_length, rotation[1] * inverse_length, rotation[2] * inverse_length, rotation[3] * inverse_length };
}

pub fn eql(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .none => true,
        .bool => |x| x == b.bool,
        .int => |x| x == b.int,
        .float => |x| x == b.float,
        .choice => |x| x == b.choice,
        .string => |x| std.mem.eql(u8, x, b.string),
        .color => |x| std.mem.eql(u8, &x, &b.color),
        .vec2 => |x| std.mem.eql(f32, &x, &b.vec2),
        .vec3 => |x| std.mem.eql(f32, &x, &b.vec3),
        .rotation => |x| {
            const qa = normalizeRotation(x);
            const qb = normalizeRotation(b.rotation);
            var dot: f32 = 0;
            for (qa, qb) |u, w| dot += u * w;
            if (dot < 0) {
                for (0..4) |i| if (@abs(qa[i] + qb[i]) > 1e-6) return false;
            } else {
                for (0..4) |i| if (@abs(qa[i] - qb[i]) > 1e-6) return false;
            }
            return true;
        },
        .rect => |x| std.mem.eql(f32, &x, &b.rect),
    };
}

/// The digits after the point a number field of `p` shows and a float is rounded to: what the field displays.
fn precision(p: *const Prop) u32 {
    return if (p.kind == .int) 0 else @min(p.decimals, 9);
}

fn roundTo(x: f64, digits: u32) f64 {
    const m = std.math.pow(f64, 10, @floatFromInt(digits));
    return @round(x * m) / m;
}

/// Equality for the reset affordance: numbers that print the same are the same (a scrubbed `0.6` is not `0.6000000238`).
fn same(p: *const Prop, a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    const tol = 0.5 * std.math.pow(f64, 10, -@as(f64, @floatFromInt(precision(p)))) + 1e-9;
    switch (a) {
        .float => |x| return @abs(x - b.float) <= tol,
        .vec2 => |x| return @abs(@as(f64, x[0]) - b.vec2[0]) <= tol and @abs(@as(f64, x[1]) - b.vec2[1]) <= tol,
        .vec3 => |x| {
            for (x, b.vec3) |u, w| if (@abs(@as(f64, u) - w) > tol) return false;
            return true;
        },
        .rotation => |x| {
            const qa = normalizeRotation(x);
            const qb = normalizeRotation(b.rotation);
            var sign: f32 = 1;
            var dot: f32 = 0;
            for (qa, qb) |u, w| dot += u * w;
            if (dot < 0) sign = -1;
            var distance_sq: f64 = 0;
            for (qa, qb) |u, w| {
                const delta: f64 = @as(f64, u) - @as(f64, w * sign);
                distance_sq += delta * delta;
            }
            const angle_tolerance = tol * std.math.pi / 180;
            return distance_sq <= angle_tolerance * angle_tolerance * 0.25;
        },
        .rect => |x| {
            for (x, b.rect) |u, w| if (@abs(@as(f64, u) - w) > tol) return false;
            return true;
        },
        else => return eql(a, b),
    }
}

/// A section header or a property. The array is the caller's; the grid reads it and writes `value`, `mixed` and
/// `collapsed` back.
pub const Prop = struct {
    name: []const u8,
    kind: Kind,
    value: Value = .none,
    /// The editor's continuous Euler representation for a rotation value. The quaternion remains the stored value.
    rotation_hint: ?[3]f32 = null,
    /// The reset affordance shows while the value differs from it.
    default: ?Value = null,
    /// The caller overrides the value (an instance's override of its component): the reset affordance shows whatever
    /// the value, and says it removes the override. On a section it offers a group reset.
    overridden: bool = false,
    /// Something other than the row animates the value (a clip in the editor's timeline). The row sets its `row_driven`
    /// state to `on` (else `off`), so a template can mark it; a template without that state ignores it. Unlike
    /// `overridden`, it leaves the reset affordance alone.
    driven: bool = false,
    /// Number fields (int, float, vec2, vec3, rotation and rect).
    min: f32 = -100_000,
    max: f32 = 100_000,
    /// The scrub and key step; 0 is 1 for an int and 0.1 for a float.
    step: f32 = 0,
    /// Digits after the point of a float, vector, rotation or rect.
    decimals: u8 = 2,
    /// Optional display text for numeric components, up to 64 bytes. Edits still use the numeric range.
    number_text: [4]?[]const u8 = @splat(null),
    /// The names of a choice.
    items: []const []const u8 = &.{},
    /// The tooltip.
    desc: []const u8 = "",
    /// Shown as plain text, no editor.
    read_only: bool = false,
    /// A multi selection with different values: shown as `—` until the caller sets a value.
    mixed: bool = false,
    /// Section headers.
    collapsed: bool = false,
    /// Shows the pick button (`pick_request`) on a row of any editable kind, not only an asset: a colour that is picked
    /// from a palette, for one.
    pick: bool = false,
    /// A colour row shows this text beside its swatch (a palette name; empty: the swatch alone). Borrowed.
    label: []const u8 = "",
    /// A line of text across the whole row: no name column, the value (a string) shows from the left edge. Read-only.
    wide: bool = false,
    /// A button row: the name is the caption of one button, and a click raises `pick_request`. The row has no value.
    button: bool = false,
};

pub const Field = enum { check, num0, num1, num2, num3, drop, swatch, pick, reset, divider };

/// What a control inside a grid row is, for the events it raises.
pub const Part = struct {
    grid: Id,
    slot: u16,
    field: Field,
    /// A number field being scrubbed: the property it was pressed on. The row may be rebound while the pointer is down;
    /// the edit still belongs to that property, never to the one the row shows now.
    pin: u32 = lists.none,
    /// The field changed since the press and its end has not been reported yet.
    dirty: bool = false,
    /// The last value raised for it, which the end of the scrub commits even if its row was rebound meanwhile.
    last: Value = .none,
};

/// The nodes of one pool row.
const Parts = struct {
    name: ?Id = null,
    expander: ?Id = null,
    check: ?Id = null,
    num: [4]?Id = @splat(null),
    drop: ?Id = null,
    drop_label: ?Id = null,
    swatch: ?Id = null,
    color: ?Id = null,
    text: ?Id = null,
    pick: ?Id = null,
    pick_label: ?Id = null,
    reset: ?Id = null,
};

pub const State = struct {
    props: []Prop = &.{},
    /// Visible row to property; the first `list.count` entries are valid.
    vis: []u32 = &.{},
    parts: []Parts = &.{},
    /// The shared name column, canvas pixels.
    name_w: f32 = 150,
    popup: ?Id = null,
    divider: ?Id = null,
    /// A row is being filled: the events of its controls are the grid's own writes.
    filling: bool = false,
};

const min_name_w: f32 = 40;
const reset_tip = "Reset to default";
const override_tip = "Remove the override";

pub fn release(c: *Controls, ctl: *controls.Control) void {
    const st = ctl.grid orelse return;
    if (st.vis.len != 0) c.gpa.free(st.vis);
    if (st.parts.len != 0) c.gpa.free(st.parts);
    c.gpa.destroy(st);
    ctl.grid = null;
}

fn gridIndex(c: *const Controls, id: Id) ?u32 {
    const ci = c.controlOf(id) orelse return null;
    return if (c.list.items[ci].kind == .property_grid) ci else null;
}

fn ensureState(c: *Controls, ci: u32) Error!*State {
    const ctl = &c.list.items[ci];
    if (ctl.grid) |st| return st;
    const st = try c.gpa.create(State);
    st.* = .{};
    ctl.grid = st;
    return st;
}

// ── rows ─────────────────────────────────────────────────────────────────────────────────────

fn named(rt: *const ui.tree.Tree, at: Index, name: []const u8) ?Id {
    const i = Controls.findNamed(rt, at, name, name) orelse return null;
    return rt.publicId(i);
}

fn mark(c: *Controls, id: ?Id, grid: Id, slot: usize, field: Field) void {
    const ci = c.controlOf(id orelse return) orelse return;
    c.list.items[ci].cell = .{ .grid = grid, .slot = @intCast(slot), .field = field };
}

fn reserve(c: *Controls, id: ?Id, bytes: usize) Error!void {
    const node = id orelse return;
    if (c.screen.runtime.readNode(node)) |n| if (n.p.text != null) try c.screen.node(node).reserveText(bytes, null);
}

/// Called by `setRows` of a property grid: binds the controls of every row, finds the row nodes and marks the controls
/// as parts of the grid. Allocates.
pub fn attachRows(c: *Controls, ci: u32) Error!void {
    const st = try ensureState(c, ci);
    c.has_grid = true;
    if (st.parts.len != 0) c.gpa.free(st.parts);
    st.parts = &.{};
    const rows = c.list.items[ci].list.rows;
    const parts = try c.gpa.alloc(Parts, rows.len);
    st.parts = parts;
    const rt = &c.screen.runtime;
    const grid = c.list.items[ci].id;
    for (rows, parts, 0..) |r, *p, s| {
        // Binding grows the control table: nothing may point into it across the call.
        try c.bindTree(r.id);
        const at = rt.slot(r.id).?;
        p.* = .{
            .name = named(rt, at, "Name"),
            .expander = named(rt, at, "Expander"),
            .check = named(rt, at, "Check"),
            .num = .{ named(rt, at, "Num1"), named(rt, at, "Num2"), named(rt, at, "Num3"), named(rt, at, "Num4") },
            .drop = named(rt, at, "Drop"),
            .swatch = named(rt, at, "Swatch"),
            .text = named(rt, at, "Text"),
            .pick = named(rt, at, "Pick"),
            .reset = named(rt, at, "Reset"),
        };
        if (p.drop) |d| p.drop_label = named(rt, rt.slot(d).?, "Label");
        if (p.swatch) |sw| p.color = named(rt, rt.slot(sw).?, "Color") orelse sw;
        if (p.pick) |pk| p.pick_label = named(rt, rt.slot(pk).?, "Label");
        mark(c, p.check, grid, s, .check);
        for (p.num, [_]Field{ .num0, .num1, .num2, .num3 }) |n, f| mark(c, n, grid, s, f);
        mark(c, p.drop, grid, s, .drop);
        mark(c, p.swatch, grid, s, .swatch);
        mark(c, p.pick, grid, s, .pick);
        mark(c, p.reset, grid, s, .reset);
        for ([_]?Id{ p.name, p.text, p.drop_label, p.pick_label }) |label| try reserve(c, label, 128);
        // The first write of a tint and of each state grows a buffer: do it now.
        if (p.color) |node| try c.screen.node(node).set(.tint, "#000000");
        for ([_]?Id{ p.expander, r.id }) |node| if (node) |n| for ([_][]const u8{ "collapsed", "expanded" }) |name| {
            c.screen.runtime.checkState(n, "expander", name) catch |err| switch (err) {
                error.UnknownState, error.UnknownNode => {},
                else => return err,
            };
        };
        for ([_][]const u8{ "section", "prop" }) |name| c.screen.runtime.checkState(r.id, "row_kind", name) catch |err| switch (err) {
            error.UnknownState, error.UnknownNode => {},
            else => return err,
        };
    }
    if (rt.slot(c.list.items[ci].id)) |at| {
        st.divider = named(rt, at, "Divider");
        mark(c, st.divider, grid, 0, .divider);
    }
}

/// The rows are gone (`setRows` again): their parts go with them.
pub fn detachRows(c: *Controls, ci: u32) void {
    const st = c.list.items[ci].grid orelse return;
    if (st.parts.len != 0) c.gpa.free(st.parts);
    st.parts = &.{};
}

fn setVisible(c: *Controls, id: ?Id, on: bool) Error!void {
    if (id) |node| try c.screen.node(node).set(.visible, on);
}

fn setText(c: *Controls, id: ?Id, text: []const u8) Error!void {
    if (id) |node| try c.screen.node(node).set(.text, .{ .literal = text });
}

fn tip(c: *Controls, id: ?Id, text: []const u8) void {
    if (id) |node| c.setTooltip(node, text);
}

fn setStateAny(c: *Controls, node: ?Id, fallback: Id, category: []const u8, name: []const u8) Error!void {
    if (node) |n| if (try c.setState(n, category, name)) return;
    _ = try c.setState(fallback, category, name);
}

fn compatible(kind: Kind, v: Value) bool {
    return switch (kind) {
        .section => v == .none,
        .bool => v == .bool,
        .int => v == .int,
        .float => v == .float,
        .choice => v == .choice,
        .string, .asset => v == .string,
        .color => v == .color,
        .vec2 => v == .vec2,
        .vec3 => v == .vec3,
        .rotation => v == .rotation,
        .rect => v == .rect,
    };
}

fn formatValue(buf: []u8, p: *const Prop) []const u8 {
    if (p.mixed) return "\u{2014}";
    const d: usize = p.decimals;
    const out: ?[]const u8 = switch (p.value) {
        .none => "",
        .bool => |b| if (b) "true" else "false",
        .int => |i| std.fmt.bufPrint(buf, "{d}", .{i}) catch null,
        .float => |f| std.fmt.bufPrint(buf, "{d:.[1]}", .{ f, d }) catch null,
        .choice => |i| if (i < p.items.len) p.items[i] else "",
        .string => |s| s,
        .color => |k| if (p.label.len != 0) p.label else std.fmt.bufPrint(buf, "#{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{ k[0], k[1], k[2], k[3] }) catch null,
        .vec2 => |v| std.fmt.bufPrint(buf, "{d:.[2]}, {d:.[2]}", .{ v[0], v[1], d }) catch null,
        .vec3 => |v| std.fmt.bufPrint(buf, "{d:.[3]}, {d:.[3]}, {d:.[3]}", .{ v[0], v[1], v[2], d }) catch null,
        .rotation => |v| blk: {
            const euler = p.rotation_hint orelse rotationToDegrees(v);
            break :blk std.fmt.bufPrint(buf, "{d:.[3]}, {d:.[3]}, {d:.[3]}", .{ euler[0], euler[1], euler[2], d }) catch null;
        },
        .rect => |v| std.fmt.bufPrint(buf, "{d:.[4]}, {d:.[4]}, {d:.[4]}, {d:.[4]}", .{ v[0], v[1], v[2], v[3], d }) catch null,
    };
    return out orelse "\u{2026}";
}

fn numbers(p: *const Prop) [4]f32 {
    return switch (p.value) {
        .int => |i| .{ @floatFromInt(i), 0, 0, 0 },
        .float => |f| .{ @floatCast(f), 0, 0, 0 },
        .vec2 => |v| .{ v[0], v[1], 0, 0 },
        .vec3 => |v| .{ v[0], v[1], v[2], 0 },
        .rotation => |v| blk: {
            const euler = p.rotation_hint orelse rotationToDegrees(v);
            break :blk .{ euler[0], euler[1], euler[2], 0 };
        },
        .rect => |v| v,
        else => @splat(0),
    };
}

/// Called by the list when a row shows a new property (or after a refresh): shows the nodes its kind needs and its value.
/// Nothing here may finish the list or raise an event: the row is being filled from the list's own sync.
pub fn fillRow(c: *Controls, ci: u32, slot: usize) Error!void {
    const ctl = &c.list.items[ci];
    const st = ctl.grid orelse return;
    if (slot >= st.parts.len) return;
    const row = ctl.list.rows[slot];
    const p = &st.props[st.vis[row.index]];
    const parts = st.parts[slot];
    st.filling = true;
    defer st.filling = false;
    const section = p.kind == .section;
    const editable = !p.read_only and !section;
    const mixed = p.mixed and !section;
    const nums: usize = if (!editable) 0 else switch (p.kind) {
        .int, .float => 1,
        .vec2 => 2,
        .vec3, .rotation => 3,
        .rect => 4,
        else => 0,
    };
    const action = p.button and !section;
    const wide = p.wide and !section;
    const text_shown = !section and !action and (p.kind == .string or p.kind == .asset or p.read_only or (mixed and p.kind == .color) or (p.kind == .color and p.label.len != 0));

    _ = try c.setState(row.id, "row_kind", if (section) "section" else "prop");
    _ = try c.setState(row.id, "row_driven", if (p.driven and !section) "on" else "off");
    try setText(c, parts.name, p.name);
    try setVisible(c, parts.name, !wide and !action);
    if (parts.name) |n| try c.screen.node(n).set(.w, if (section) .fill else .{ .px = st.name_w });
    try setVisible(c, parts.expander, section);
    if (section) try setStateAny(c, parts.expander, row.id, "expander", if (p.collapsed) "collapsed" else "expanded");
    try setVisible(c, parts.check, editable and p.kind == .bool);
    try setVisible(c, parts.drop, editable and p.kind == .choice);
    try setVisible(c, parts.swatch, !section and p.kind == .color and !mixed);
    const pick = action or (editable and (p.kind == .asset or p.pick));
    try setVisible(c, parts.pick, pick);
    if (pick) {
        // A button row's button carries the caption and is as wide as it needs; the others are the small "..." button.
        try setText(c, parts.pick_label, if (action) p.name else "...");
        if (parts.pick) |node| try c.screen.node(node).set(.w, .{ .px = if (action) std.math.clamp(@as(f32, @floatFromInt(p.name.len)) * 7 + 16, 44, 240) else 20 });
    }
    try setVisible(c, parts.text, text_shown);
    const reset = p.overridden and section or
        editable and !mixed and (p.overridden or (if (p.default) |d| !same(p, p.value, d) else false));
    try setVisible(c, parts.reset, reset);
    for (parts.num, 0..) |n, k| try setVisible(c, n, k < nums);

    var buf: [256]u8 = undefined;
    if (text_shown) try setText(c, parts.text, formatValue(&buf, p));
    if (editable and p.kind == .bool) if (parts.check) |chk| if (c.controlOf(chk)) |chi| {
        try c.setCheckedAt(chi, if (mixed) null else p.value == .bool and p.value.bool);
        // The visual follows at the end of the list's sync, once for all the rows.
        c.need_refresh = true;
    };
    if (editable and p.kind == .choice) {
        try setText(c, parts.drop_label, if (mixed) "\u{2014}" else formatValue(&buf, p));
        if (parts.drop) |d| if (c.controlOf(d)) |di| {
            c.list.items[di].dropdown.selected = if (!mixed and p.value == .choice) p.value.choice else null;
        };
    }
    if (p.kind == .color and !mixed) if (parts.color) |node| if (p.value == .color) {
        const k = p.value.color;
        var hex: [7]u8 = undefined;
        _ = std.fmt.bufPrint(&hex, "#{x:0>2}{x:0>2}{x:0>2}", .{ k[0], k[1], k[2] }) catch unreachable;
        try c.screen.node(node).set(.tint, &hex);
        try c.screen.node(node).set(.alpha, k[3]);
    };
    if (nums > 0) {
        const values = numbers(p);
        const whole = p.kind == .int;
        const range_ok = p.min < p.max and std.math.isFinite(p.min) and std.math.isFinite(p.max);
        const step: f32 = if (p.step > 0) p.step else if (whole) 1 else 0.1;
        for (parts.num[0..nums], 0..) |maybe, k| {
            const n = maybe orelse continue;
            const ni = c.controlOf(n) orelse continue;
            try widgets.setFields(c, ni, if (range_ok) p.min else -100_000, if (range_ok) p.max else 100_000, step, if (whole) 0 else p.decimals, values[k]);
            if (mixed) {
                try setText(c, c.list.items[ni].value.text, "\u{2014}");
            } else if (p.number_text[k]) |text| {
                try setText(c, c.list.items[ni].value.text, text);
            }
            tip(c, n, p.desc);
        }
    }
    tip(c, parts.check, p.desc);
    tip(c, parts.drop, p.desc);
    tip(c, parts.swatch, p.desc);
    tip(c, parts.pick, p.desc);
    tip(c, parts.reset, if (p.overridden) override_tip else reset_tip);
}

// ── data ─────────────────────────────────────────────────────────────────────────────────────

fn rebuildVis(st: *State) u32 {
    var n: u32 = 0;
    var hidden = false;
    for (st.props, 0..) |p, i| {
        if (p.kind == .section) {
            hidden = p.collapsed;
        } else if (hidden) continue;
        st.vis[n] = @intCast(i);
        n += 1;
    }
    return n;
}

fn lowerBound(vis: []const u32, prop: u32) u32 {
    var lo: usize = 0;
    var hi = vis.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (vis[mid] < prop) lo = mid + 1 else hi = mid;
    }
    return @intCast(lo);
}

fn visIndex(st: *const State, count: u32, prop: u32) ?u32 {
    const i = lowerBound(st.vis[0..count], prop);
    return if (i < count and st.vis[i] == prop) i else null;
}

/// See `Controls.setProps`.
pub fn setProps(c: *Controls, id: Id, list: []Prop, popup: ?Id) Error!void {
    const ci = gridIndex(c, id) orelse return error.UnknownNode;
    if (c.list.items[ci].list.dynamic or list.len > std.math.maxInt(u32)) return error.InvalidValue;
    const st = try ensureState(c, ci);
    if (st.vis.len < list.len) {
        const vis = try c.gpa.alloc(u32, list.len);
        if (st.vis.len != 0) c.gpa.free(st.vis);
        st.vis = vis;
    }
    for (list) |p| if (p.kind != .section and !p.mixed and !(p.value == .none or compatible(p.kind, p.value))) return error.InvalidValue;
    st.props = list;
    st.popup = popup;
    try lists.resizeInPlace(c, ci, rebuildVis(st), .{});
    try placeDivider(c, ci);
}

pub fn setValue(c: *Controls, id: Id, index: u32, value: Value, mixed: bool) Error!void {
    const ci = gridIndex(c, id) orelse return error.UnknownNode;
    const st = c.list.items[ci].grid orelse return error.UnknownNode;
    if (index >= st.props.len) return error.InvalidValue;
    const p = &st.props[index];
    if (!mixed) {
        if (!compatible(p.kind, value)) return error.InvalidValue;
        p.value = value;
    }
    p.mixed = mixed;
    try showProp(c, ci, index);
}

/// Fills the row that shows property `index`, if any.
fn showProp(c: *Controls, ci: u32, index: u32) Error!void {
    const ctl = &c.list.items[ci];
    const st = ctl.grid.?;
    const v = visIndex(st, ctl.list.count, index) orelse return;
    for (ctl.list.rows, 0..) |r, slot| if (r.index == v) try fillRow(c, ci, slot);
    try c.finish();
}

pub fn rowNode(c: *const Controls, id: Id, index: u32) ?Id {
    const ci = gridIndex(c, id) orelse return null;
    const st = c.list.items[ci].grid orelse return null;
    const v = visIndex(st, c.list.items[ci].list.count, index) orelse return null;
    return lists.rowNode(c, id, v);
}

pub fn refresh(c: *Controls, id: Id) Error!void {
    const ci = gridIndex(c, id) orelse return error.UnknownNode;
    const st = c.list.items[ci].grid orelse return error.UnknownNode;
    // The count may have changed with the data.
    try lists.resizeInPlace(c, ci, rebuildVis(st), .{});
    try placeDivider(c, ci);
}

pub fn setCollapsed(c: *Controls, id: Id, index: u32, collapsed: bool) Error!void {
    const ci = gridIndex(c, id) orelse return error.UnknownNode;
    const st = c.list.items[ci].grid orelse return error.UnknownNode;
    if (index >= st.props.len or st.props[index].kind != .section) return error.InvalidValue;
    try collapse(c, ci, index, collapsed);
}

fn collapse(c: *Controls, ci: u32, index: u32, collapsed: bool) Error!void {
    const ctl = &c.list.items[ci];
    const st = ctl.grid.?;
    const p = &st.props[index];
    if (p.collapsed == collapsed) return;
    // The properties up to the next section leave or return below the header: the scroll anchor moves with its rows.
    var k: u32 = 0;
    while (index + 1 + k < st.props.len and st.props[index + 1 + k].kind != .section) k += 1;
    const v = visIndex(st, ctl.list.count, index);
    p.collapsed = collapsed;
    const map: lists.Map = if (v) |at| (if (collapsed) .{ .at = at + 1, .rem = k } else .{ .at = at + 1, .ins = k }) else .{};
    try lists.resizeInPlace(c, ci, rebuildVis(st), map);
    c.emit(.{ .kind = .toggled, .node = ctl.id, .index = index, .checked = !collapsed });
}

pub fn nameWidth(c: *const Controls, id: Id) ?f32 {
    const ci = gridIndex(c, id) orelse return null;
    return (c.list.items[ci].grid orelse return null).name_w;
}

pub fn setNameWidth(c: *Controls, id: Id, w: f32) Error!void {
    const ci = gridIndex(c, id) orelse return error.UnknownNode;
    const st = c.list.items[ci].grid orelse return error.UnknownNode;
    if (!std.math.isFinite(w)) return error.InvalidValue;
    const rt = &c.screen.runtime;
    const room = if (rt.slot(c.list.items[ci].clip)) |clip| rt.nodes[clip].rect.w else 0;
    st.name_w = std.math.clamp(w, min_name_w, @max(min_name_w, room - min_name_w));
    lists.invalidateRows(c, id);
    try placeDivider(c, ci);
    try c.finish();
}

/// The divider sits on the right edge of the name column (its `x` offset from the grid).
fn placeDivider(c: *Controls, ci: u32) Error!void {
    const st = c.list.items[ci].grid.?;
    const d = st.divider orelse return;
    const rt = &c.screen.runtime;
    const w = if (rt.readNode(d)) |n| switch (n.p.size.w) {
        .px => |px| px,
        else => 0,
    } else 0;
    try c.screen.node(d).set(.x, st.name_w - w / 2);
}

// ── input ────────────────────────────────────────────────────────────────────────────────────

/// The property and row slot a part belongs to.
const Where = struct { ci: u32, st: *State, slot: usize, index: u32 };

fn whereIs(c: *Controls, part: Part) ?Where {
    const gi = c.controlOf(part.grid) orelse return null;
    const st = c.list.items[gi].grid orelse return null;
    const slot: usize = part.slot;
    const rows = c.list.items[gi].list.rows;
    if (slot >= rows.len or rows[slot].index == lists.none) return null;
    return .{ .ci = gi, .st = st, .slot = slot, .index = st.vis[rows[slot].index] };
}

fn emitProp(c: *Controls, grid: Id, index: u32, value: Value, aux: u32, committed: bool) void {
    c.push(.{ .kind = .prop_changed, .node = grid, .index = index, .prop = value, .aux = aux });
    if (committed) c.push(.{ .kind = .prop_committed, .node = grid, .index = index, .prop = value, .aux = aux });
}

fn toInt(x: f32) i64 {
    if (!std.math.isFinite(x)) return 0;
    return @intFromFloat(@round(std.math.clamp(x, -9.0e18, 9.0e18)));
}

/// The value the number fields of a row hold now.
fn composed(c: *Controls, w: Where) Value {
    const p = &w.st.props[w.index];
    const parts = w.st.parts[w.slot];
    var v: [4]f32 = @splat(0);
    for (parts.num, 0..) |n, k| {
        const ni = c.controlOf(n orelse continue) orelse continue;
        v[k] = c.list.items[ni].value.value;
    }
    // The number fields work in f32: round to what they show, so a scrubbed 0.6 is 0.6 and not 0.6000000238.
    const digits = precision(p);
    if (p.kind != .rotation) {
        for (&v) |*x| x.* = @floatCast(roundTo(x.*, digits));
    }
    return switch (p.kind) {
        .int => .{ .int = toInt(v[0]) },
        .float => .{ .float = roundTo(v[0], digits) },
        .vec2 => .{ .vec2 = .{ v[0], v[1] } },
        .vec3 => .{ .vec3 = .{ v[0], v[1], v[2] } },
        .rotation => blk: {
            const euler = [3]f32{ v[0], v[1], v[2] };
            if (p.rotation_hint != null) p.rotation_hint = euler;
            break :blk .{ .rotation = rotationFromDegrees(euler) };
        },
        else => .{ .rect = v },
    };
}

/// The field of a vec2 or rect a number part edits.
fn fieldOf(f: Field) u32 {
    return @backingInt(f) - @backingInt(Field.num0);
}

/// A scrub began on number field `ci`: it belongs to the property its row shows now.
pub fn beginScrub(c: *Controls, ci: u32) void {
    const part = &(c.list.items[ci].cell orelse return);
    part.dirty = false;
    part.pin = if (whereIs(c, part.*)) |w| w.index else lists.none;
}

/// A pointer interaction on number field `ci` ended: a scrub that returned to where it began still changed the value on the
/// way, so the edit is committed even when `value_committed` was not raised.
pub fn endScrub(c: *Controls, ci: u32) Error!void {
    const part = &(c.list.items[ci].cell orelse return);
    defer part.pin = lists.none;
    if (!part.dirty) return;
    part.dirty = false;
    const index = if (part.pin != lists.none) part.pin else (whereIs(c, part.*) orelse return).index;
    c.push(.{ .kind = .prop_committed, .node = part.grid, .index = index, .prop = part.last, .aux = fieldOf(part.field) });
}

/// Called by `Controls.emit` for every event: the events of the controls inside grid rows become property events (or,
/// while a row is filled, nothing). Returns whether the event was consumed.
pub fn intercept(c: *Controls, e: Event) bool {
    const ci = c.controlOf(e.node) orelse return false;
    const part = c.list.items[ci].cell orelse return false;
    const gi = c.controlOf(part.grid) orelse return true;
    const st = c.list.items[gi].grid orelse return true;
    if (st.filling) return true;
    if (part.field == .divider) {
        if (e.kind == .drag) {
            const w = st.name_w + e.dx / c.screen.runtime.scale;
            setNameWidth(c, part.grid, w) catch {};
        }
        return true;
    }
    const w = whereIs(c, part) orelse return true;
    // A scrub whose row was rebound to another property raises nothing: the edit must not land there.
    if (part.pin != lists.none and part.pin != w.index) return true;
    const grid = c.list.items[gi].id;
    const p = &st.props[w.index];
    switch (part.field) {
        .check => if (e.kind == .toggled) emitProp(c, grid, w.index, .{ .bool = e.checked == true }, 0, true),
        .num0, .num1, .num2, .num3 => switch (e.kind) {
            .value_changed => {
                const v = composed(c, w);
                if (c.list.items[ci].cell) |*pt| {
                    pt.dirty = true;
                    pt.last = v;
                }
                emitProp(c, grid, w.index, v, fieldOf(part.field), false);
            },
            .value_committed => {
                if (c.list.items[ci].cell) |*pt| pt.dirty = false;
                c.push(.{ .kind = .prop_committed, .node = grid, .index = w.index, .prop = composed(c, w), .aux = fieldOf(part.field) });
            },
            .edit_request => c.push(.{ .kind = .edit_request, .node = grid, .index = w.index, .aux = fieldOf(part.field), .x = e.x, .y = e.y }),
            else => {},
        },
        .drop => if (e.kind == .selected) emitProp(c, grid, w.index, .{ .choice = e.index }, 0, true),
        .swatch => if (e.kind == .clicked and !p.read_only) c.push(.{ .kind = .color_request, .node = grid, .index = w.index }),
        .pick => if (e.kind == .clicked) c.push(.{ .kind = .pick_request, .node = grid, .index = w.index }),
        .reset => if (e.kind == .clicked) c.push(.{ .kind = .reset, .node = grid, .index = w.index }),
        .divider => unreachable,
    }
    return true;
}

/// A dropdown of a grid row is about to open: link it to the shared popup with the property's items.
pub fn beforeDropdown(c: *Controls, di: u32) Error!void {
    const part = c.list.items[di].cell orelse return;
    if (part.field != .drop) return;
    const w = whereIs(c, part) orelse return;
    const popup = w.st.popup orelse return;
    const p = &w.st.props[w.index];
    const id = c.list.items[di].id;
    try widgets.setDropdown(c, id, popup, p.items);
    c.list.items[di].dropdown.selected = if (!p.mixed and p.value == .choice and p.value.choice < p.items.len) p.value.choice else null;
}

/// A click on the grid itself (not on a control of a row): a section header toggles, the text of a string or asset
/// property asks the caller to edit it.
pub fn click(c: *Controls, ci: u32, x: f32, y: f32) Error!void {
    const ctl = &c.list.items[ci];
    const st = ctl.grid orelse return;
    const h = try c.hitAt(x, y) orelse return;
    const v = lists.rowAt(c, ci, h) orelse return;
    const index = st.vis[v];
    const p = &st.props[index];
    if (p.kind == .section) return collapse(c, ci, index, !p.collapsed);
    // A mixed color has no swatch to click: its dash does the same.
    const color = p.kind == .color and p.mixed;
    if (p.read_only or !(p.kind == .string or p.kind == .asset or color)) return;
    for (ctl.list.rows, 0..) |r, slot| if (r.index == v and slot < st.parts.len) {
        const text = st.parts[slot].text orelse return;
        if (Controls.isWithin(&c.screen.runtime, h, text)) c.emit(.{ .kind = if (color) .color_request else .edit_request, .node = ctl.id, .index = index, .x = x, .y = y });
        return;
    };
}

/// The mouse is over control `ci`: a grid shows the description of the row under it as its tooltip, and starts the
/// tooltip over when the row changes.
pub fn hoverSync(c: *Controls, ci: ?u32) Error!void {
    const n = ci orelse return;
    const ctl = &c.list.items[n];
    if (ctl.kind != .property_grid) return;
    const st = ctl.grid orelse return;
    const desc: []const u8 = if (ctl.list.hot) |v| (if (v < ctl.list.count) st.props[st.vis[v]].desc else "") else "";
    if (desc.ptr == ctl.tooltip.ptr and desc.len == ctl.tooltip.len) return;
    ctl.tooltip = desc;
    if (c.tip.ctl == n) {
        try widgets.hideTip(c);
        c.tip.ctl = null;
    }
}
