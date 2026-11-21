//! Menus of `Controls` (U4e): a menu bar whose items open drop-down menus, and context menus opened at a point. The
//! menu popups are the popup layer of `widgets.zig` (hidden direct children of the screen root, modal), the rows are a
//! fixed pool: every popup node holds N row nodes (its children) and a menu shows its items in the first rows and hides
//! the rest, so opening, hovering and navigating never allocate. `controls.zig` calls into this file; the public API is
//! the matching `Controls` methods (see its header).
//!
//! Row nodes (children of a popup, any component): `Label` (text), optional `Shortcut` (text), `Check`, `Dot`, `Arrow`
//! (shown for checked check items, checked radio items and submenus), and the category `menu_row` with the states
//! `normal`, `highlighted`, `disabled` and `separator`. A popup is a column that fits its rows.

const std = @import("std");
const ui = @import("gk_ui");
const controls = @import("controls.zig");
const widgets = @import("widgets.zig");
const Controls = controls.Controls;
const Id = controls.Id;
const Error = controls.Error;
const Key = controls.Key;
const Mods = controls.Mods;

/// Menu levels: a menu and two nested submenus.
/// ponytail: three levels and a popup's row count (the pool is the popup's children, no scrolling menu); raise `max_depth`
/// (and `widgets.max_popups`) and give the skin more popups and rows when a menu needs them.
pub const max_depth = 3;
const shortcut_bytes = 48;

pub const ItemKind = enum { item, check, radio, separator, submenu };

/// One row of a menu. The caller owns the array (a `var`: `Controls` toggles `checked` of check items and moves the
/// mark of a radio run when they are activated) and keeps it alive while the menu can open.
pub const Item = struct {
    kind: ItemKind = .item,
    /// What `menu_activated` reports (`Event.index`).
    id: u32 = 0,
    label: []const u8 = "",
    /// Right-aligned text; empty takes the text of the `Shortcuts` table entry with the same `id`, if any.
    shortcut: []const u8 = "",
    checked: bool = false,
    disabled: bool = false,
    /// `.submenu`: the items of the nested menu.
    sub: []Item = &.{},
};

/// A menu of the bar: its label and its items.
pub const Menu = struct { label: []const u8, items: []Item };

/// A key press for the shortcut table: a `Key`, or a lower-case ASCII letter or digit.
pub const Press = struct { key: ?Key = null, char: u8 = 0 };

pub const Shortcut = struct { press: Press, mods: Mods = .{}, id: u32 };

pub fn matchShortcut(table: []const Shortcut, pressed: Press, mods: Mods) ?u32 {
    for (table) |s| {
        if (s.press.key != pressed.key or s.press.char != pressed.char) continue;
        if (s.mods.shift == mods.shift and s.mods.ctrl == mods.ctrl and s.mods.alt == mods.alt) return s.id;
    }
    return null;
}

fn keyName(k: Key) []const u8 {
    return switch (k) {
        .enter => "Enter",
        .escape => "Esc",
        .delete => "Del",
        .backspace => "Backspace",
        .space => "Space",
        .home => "Home",
        .end => "End",
        .page_up => "PgUp",
        .page_down => "PgDn",
        .f10 => "F10",
        else => @tagName(k),
    };
}

/// "Ctrl+Shift+S" for the table entry of `id`, written into `buf`; null when there is none.
pub fn formatShortcut(table: []const Shortcut, id: u32, buf: []u8) ?[]const u8 {
    for (table) |s| {
        if (s.id != id) continue;
        var n: usize = 0;
        const parts = [_]struct { bool, []const u8 }{ .{ s.mods.ctrl, "Ctrl+" }, .{ s.mods.alt, "Alt+" }, .{ s.mods.shift, "Shift+" } };
        for (parts) |p| if (p[0]) {
            if (n + p[1].len > buf.len) return null;
            @memcpy(buf[n..][0..p[1].len], p[1]);
            n += p[1].len;
        };
        if (s.press.key) |k| {
            const name = keyName(k);
            if (n + name.len > buf.len) return null;
            @memcpy(buf[n..][0..name.len], name);
            n += name.len;
        } else {
            if (n >= buf.len) return null;
            buf[n] = std.ascii.toUpper(s.press.char);
            n += 1;
        }
        return buf[0..n];
    }
    return null;
}

const Row = struct {
    node: Id,
    label: Id,
    shortcut: ?Id,
    check: ?Id,
    dot: ?Id,
    arrow: ?Id,
};

const Level = struct {
    popup: Id = 0,
    rows: []Row = &.{},
    /// The items it shows, the highlighted row and the row whose submenu is open: valid while the popup is open.
    items: []Item = &.{},
    hot: ?u32 = null,
    sub_row: ?u32 = null,
};

const Pending = struct { level: usize, row: u32, t: f32 = 0 };

/// A menu (and its submenus) must fit the rows of the popup of its level, and the levels the popups there are.
fn check(lens: []const usize, items: []const Item, level: usize) Error!void {
    if (lens.len == 0) return;
    if (level >= lens.len or items.len > lens[level]) return error.InvalidValue;
    for (items) |it| if (it.kind == .submenu and it.sub.len != 0) try check(lens, it.sub, level + 1);
}

fn checkAll(lens: []const usize, menus: []const Menu) Error!void {
    for (menus) |m| try check(lens, m.items, 0);
}

pub const State = struct {
    bar: ?Id = null,
    menus: []const Menu = &.{},
    shortcuts: []const Shortcut = &.{},
    levels: [max_depth]Level = @splat(.{}),
    level_len: usize = 0,
    label_bytes: usize = 0,
    /// The top-level menu that was opened from the bar (not a context menu), and the bar item the keyboard has.
    open_top: ?u32 = null,
    bar_focus: ?u32 = null,
    /// A pointer went down inside a menu: its release activates the row under it.
    down: bool = false,
    pending: ?Pending = null,
    /// A submenu that closes after `Config.submenu_delay` (the pointer left its row), unless the pointer reaches it.
    closing: ?Pending = null,
    lens_buf: [max_depth]usize = undefined,

    /// The row count of each configured popup.
    fn lens(st: *State) []const usize {
        for (st.levels[0..st.level_len], 0..) |l, i| st.lens_buf[i] = l.rows.len;
        return st.lens_buf[0..st.level_len];
    }
};

pub fn deinit(c: *Controls) void {
    reset(c);
}


/// Frees the row tables and forgets the bar and the popups (`rebind`, `forget`, `deinit`).
pub fn reset(c: *Controls) void {
    const st = &c.menus;
    for (&st.levels) |*l| if (l.rows.len != 0) c.gpa.free(l.rows);
    st.* = .{ .shortcuts = st.shortcuts };
}

/// A menu is open (the first level's popup).
pub fn isOpen(c: *const Controls) bool {
    const st = &c.menus;
    return st.level_len > 0 and widgets.isOpen(c, st.levels[0].popup);
}

fn depth(c: *const Controls) usize {
    const st = &c.menus;
    var n: usize = 0;
    while (n < st.level_len and widgets.isOpen(c, st.levels[n].popup)) n += 1;
    return n;
}

/// Forgets a session whose popups were closed from outside (an outside press, `closePopup`).
fn sync(c: *Controls) void {
    const st = &c.menus;
    if (!isOpen(c)) {
        st.open_top = null;
        st.down = false;
        st.pending = null;
        st.closing = null;
    }
}

// ── setup ────────────────────────────────────────────────────────────────────────────────────

const row_states = [_][]const u8{ "normal", "highlighted", "disabled", "separator" };

fn bindRow(c: *Controls, index: ui.tree.Index, label_bytes: usize) Error!Row {
    const rt = &c.screen.runtime;
    const label = Controls.findNamed(rt, index, "Label", "Label") orelse return error.MissingParts;
    if (rt.nodes[label].p.text == null) return error.MissingParts;
    try c.screen.node(rt.publicId(label)).reserveText(label_bytes, null);
    var row: Row = .{ .node = rt.publicId(index), .label = rt.publicId(label), .shortcut = null, .check = null, .dot = null, .arrow = null };
    if (Controls.findNamed(rt, index, "Shortcut", "Shortcut")) |s| if (rt.nodes[s].p.text != null) {
        try c.screen.node(rt.publicId(s)).reserveText(shortcut_bytes, null);
        row.shortcut = rt.publicId(s);
    };
    if (Controls.findNamed(rt, index, "Check", "Check")) |n| row.check = rt.publicId(n);
    if (Controls.findNamed(rt, index, "Dot", "Dot")) |n| row.dot = rt.publicId(n);
    if (Controls.findNamed(rt, index, "Arrow", "Arrow")) |n| row.arrow = rt.publicId(n);
    for (row_states) |state| rt.checkState(row.node, "menu_row", state) catch |err| switch (err) {
        error.UnknownState, error.UnknownNode => {},
        else => return err,
    };
    return row;
}

/// Gives the menus their popup nodes, one per level (`popups[0]` is the menu, `popups[1]` its submenus, ...): hidden
/// direct children of the screen root whose children are the row pool. Allocates. A menu with more items than rows
/// is refused when it opens. `label_bytes` is reserved for every label.
pub fn setPopups(c: *Controls, popups: []const Id, label_bytes: usize) Error!void {
    if (popups.len == 0 or popups.len > max_depth) return error.InvalidValue;
    const rt = &c.screen.runtime;
    var built: [max_depth]Level = @splat(.{});
    errdefer for (&built) |*l| if (l.rows.len != 0) c.gpa.free(l.rows);
    for (popups, 0..) |popup, i| {
        const index = rt.slot(popup) orelse return error.UnknownNode;
        var n: usize = 0;
        var child = rt.nodes[index].first;
        while (child) |ch| : (child = rt.nodes[ch].next) n += 1;
        if (n == 0) return error.MissingParts;
        built[i] = .{ .popup = popup, .rows = try c.gpa.alloc(Row, n) };
        var k: usize = 0;
        child = rt.nodes[index].first;
        while (child) |ch| : (child = rt.nodes[ch].next) {
            built[i].rows[k] = try bindRow(c, ch, label_bytes);
            k += 1;
        }
    }
    var lens: [max_depth]usize = undefined;
    for (popups, 0..) |_, i| lens[i] = built[i].rows.len;
    try checkAll(lens[0..popups.len], c.menus.menus);
    const bar = c.menus.bar;
    const menus = c.menus.menus;
    reset(c);
    c.menus.levels = built;
    c.menus.level_len = popups.len;
    c.menus.label_bytes = label_bytes;
    c.menus.bar = bar;
    c.menus.menus = menus;
}

/// The bar's items get the menus' labels (nodes `item1`..`itemN` of the `menu_bar` node, each with a `Label`); items
/// beyond the menus hide. The slice and the items it holds are borrowed.
pub fn setBar(c: *Controls, bar: Id, menus: []const Menu) Error!void {
    const ci = c.controlOf(bar) orelse return error.UnknownNode;
    const ctl = c.list.items[ci];
    if (ctl.kind != .menu_bar) return error.UnknownNode;
    if (menus.len > ctl.tabs.len) return error.InvalidValue;
    try checkAll(c.menus.lens(), menus);
    const rt = &c.screen.runtime;
    for (ctl.tabs, 0..) |tab, i| {
        const handle = c.screen.node(tab);
        try handle.set(.visible, i < menus.len);
        if (i >= menus.len) continue;
        const index = rt.slot(tab) orelse return error.UnknownNode;
        const label = Controls.findNamed(rt, index, "Label", "Label") orelse index;
        if (rt.nodes[label].p.text == null) return error.MissingParts;
        const node = c.screen.node(rt.publicId(label));
        try node.reserveText(@max(menus[i].label.len, 32), null);
        try node.set(.text, .{ .literal = menus[i].label });
    }
    c.menus.bar = bar;
    c.menus.menus = menus;
    c.menus.open_top = null;
    c.menus.bar_focus = null;
    try c.finish();
}

pub fn setShortcuts(c: *Controls, table: []const Shortcut) void {
    c.menus.shortcuts = table;
}

// ── rendering ────────────────────────────────────────────────────────────────────────────────

fn selectable(it: Item) bool {
    return switch (it.kind) {
        .separator => false,
        .submenu => !it.disabled and it.sub.len != 0,
        else => !it.disabled,
    };
}

/// `text` cut to `cap` bytes on a character boundary.
fn clip(text: []const u8, cap: usize) []const u8 {
    if (text.len <= cap) return text;
    var n = cap;
    while (n > 0 and text[n] & 0xC0 == 0x80) n -= 1;
    return text[0..n];
}

fn rowState(lv: *const Level, i: usize) []const u8 {
    const it = lv.items[i];
    if (it.kind == .separator) return "separator";
    if (!selectable(it)) return "disabled";
    return if (lv.hot != null and lv.hot.? == i) "highlighted" else "normal";
}

/// Selects the row states: only the highlight and the enabled state change while the pointer or the keys move.
fn paint(c: *Controls, level: usize) Error!void {
    const lv = &c.menus.levels[level];
    for (lv.rows, 0..) |row, i| {
        if (i >= lv.items.len) break;
        _ = try c.setState(row.node, "menu_row", rowState(lv, i));
    }
}

/// Writes the items into the rows of a level: texts, marks, states; the rows beyond the items hide.
fn render(c: *Controls, level: usize) Error!void {
    const st = &c.menus;
    const lv = &st.levels[level];
    for (lv.rows, 0..) |row, i| {
        const handle = c.screen.node(row.node);
        if (i >= lv.items.len) {
            try handle.set(.visible, false);
            continue;
        }
        const it = lv.items[i];
        try handle.set(.visible, true);
        _ = try c.setState(row.node, "menu_row", rowState(lv, i));
        const sep = it.kind == .separator;
        try c.screen.node(row.label).set(.text, .{ .literal = if (sep) "" else clip(it.label, st.label_bytes) });
        if (row.shortcut) |s| {
            var buf: [shortcut_bytes]u8 = undefined;
            const text = if (sep) "" else if (it.shortcut.len != 0) it.shortcut else formatShortcut(st.shortcuts, it.id, &buf) orelse "";
            try c.screen.node(s).set(.text, .{ .literal = clip(text, shortcut_bytes) });
        }
        if (row.check) |n| try c.screen.node(n).set(.visible, it.kind == .check and it.checked);
        if (row.dot) |n| try c.screen.node(n).set(.visible, it.kind == .radio and it.checked);
        if (row.arrow) |n| try c.screen.node(n).set(.visible, it.kind == .submenu);
    }
}

fn openLevel(c: *Controls, level: usize, items: []Item, o: widgets.PopupOptions) Error!void {
    const st = &c.menus;
    if (level >= st.level_len) return error.MissingParts;
    const lv = &st.levels[level];
    if (items.len > lv.rows.len) return error.InvalidValue;
    lv.items = items;
    lv.hot = null;
    lv.sub_row = null;
    try render(c, level);
    try widgets.openPopup(c, lv.popup, o);
}

// ── opening and closing ──────────────────────────────────────────────────────────────────────

/// Closes the menu and its submenus (`popup_closed` for each).
pub fn close(c: *Controls) Error!void {
    const st = &c.menus;
    if (isOpen(c)) try widgets.closePopup(c, st.levels[0].popup);
    st.pending = null;
    st.open_top = null;
}

/// Opens a context menu at (`x`, `y`), drawable pixels like a pointer event. `items` is borrowed.
pub fn openContext(c: *Controls, items: []Item, x: f32, y: f32) Error!void {
    const st = &c.menus;
    if (st.level_len == 0) return error.MissingParts;
    try check(st.lens(), items, 0);
    try close(c);
    st.bar_focus = null;
    const p = ui.layout.deviceToCanvas(&c.screen.runtime, .{ x, y });
    try openLevel(c, 0, items, .{ .at = p, .dismiss_outside = true });
    try c.finish();
}

fn openTop(c: *Controls, j: u32, kbd: bool) Error!void {
    const st = &c.menus;
    const bar = c.controlOf(st.bar orelse return) orelse return;
    const tabs = c.list.items[bar].tabs;
    if (j >= st.menus.len or j >= tabs.len) return;
    try close(c);
    // Input never fails for want of a popup slot: the menu just stays shut.
    if (c.popup_len >= widgets.max_popups) return;
    try openLevel(c, 0, st.menus[j].items, .{ .anchor = tabs[j], .dismiss_outside = true });
    st.open_top = j;
    if (kbd) {
        st.bar_focus = j;
        try setHot(c, 0, firstSelectable(st.levels[0].items), false);
    } else st.bar_focus = null;
    try c.finish();
}

fn firstSelectable(items: []const Item) ?u32 {
    for (items, 0..) |it, i| if (selectable(it)) return @intCast(i);
    return null;
}

fn openSub(c: *Controls, level: usize, row: u32, kbd: bool) Error!void {
    const st = &c.menus;
    if (level + 1 >= st.level_len) return;
    const lv = &st.levels[level];
    const it = lv.items[row];
    if (it.kind != .submenu or !selectable(it)) return;
    const next = &st.levels[level + 1];
    if (widgets.isOpen(c, next.popup)) try widgets.closePopup(c, next.popup);
    if (c.popup_len >= widgets.max_popups) return;
    const prect = (try c.screen.read(lv.popup)).rect;
    const rrect = (try c.screen.read(lv.rows[row].node)).rect;
    const x = prect.x + prect.w - 2;
    // Only the first level is modal: one press outside closes the whole chain.
    try openLevel(c, level + 1, it.sub, .{ .at = .{ x, rrect.y }, .dismiss_outside = false });
    lv.sub_row = row;
    // No room on the right: the submenu opens to the left of its parent.
    const size = (try c.screen.read(next.popup)).rect;
    if (size.x + 0.5 < x) try widgets.place(c, next.popup, prect.x - size.w + 2, rrect.y, 0);
    if (kbd) try setHot(c, level + 1, firstSelectable(next.items), false);
    try c.finish();
}

/// Highlights `row` of `level`. The pointer (`hover`) schedules a submenu to open after `Config.submenu_delay`; a move to
/// another row closes the open submenu after the same delay.
fn setHot(c: *Controls, level: usize, row: ?u32, by_pointer: bool) Error!void {
    const st = &c.menus;
    const lv = &st.levels[level];
    lv.hot = row;
    try paint(c, level);
    const sub_open = depth(c) > level + 1;
    st.pending = null;
    st.closing = null;
    if (sub_open and lv.sub_row != row) {
        // The pointer gets `submenu_delay` to reach the open submenu on a diagonal; the keyboard closes it at once.
        if (by_pointer) st.closing = .{ .level = level, .row = 0 } else try widgets.closePopup(c, st.levels[level + 1].popup);
    }
    if (!by_pointer) return;
    if (row) |r| {
        const it = lv.items[r];
        if (it.kind == .submenu and selectable(it) and !(sub_open and lv.sub_row == r)) st.pending = .{ .level = level, .row = r };
    }
}

fn move(c: *Controls, level: usize, dir: i32) Error!void {
    const lv = &c.menus.levels[level];
    const len: i32 = @intCast(lv.items.len);
    if (len == 0) return;
    var i: i32 = if (lv.hot) |h| @intCast(h) else (if (dir > 0) -1 else len);
    var tries: i32 = 0;
    while (tries < len) : (tries += 1) {
        i = @mod(i + dir, len);
        if (selectable(lv.items[@intCast(i)])) {
            try setHot(c, level, @intCast(i), false);
            return;
        }
    }
}

/// Applies an item the user chose: toggles or sets its mark, raises `menu_activated` and closes the menu.
fn choose(c: *Controls, items: []Item, row: u32) Error!void {
    const st = &c.menus;
    const it = &items[row];
    switch (it.kind) {
        .check => it.checked = !it.checked,
        .radio => {
            // A radio item is exclusive among the radio items next to it.
            var a: usize = row;
            while (a > 0 and items[a - 1].kind == .radio) a -= 1;
            var b: usize = row;
            while (b + 1 < items.len and items[b + 1].kind == .radio) b += 1;
            for (items[a .. b + 1], a..) |*o, i| o.checked = i == row;
        },
        else => {},
    }
    c.emit(.{
        .kind = .menu_activated,
        .node = if (st.level_len > 0) st.levels[0].popup else 0,
        .index = it.id,
        .checked = if (it.kind == .check or it.kind == .radio) it.checked else null,
    });
    // Choosing an item ends the bar session.
    st.bar_focus = null;
    try close(c);
}

fn activate(c: *Controls, level: usize, row: u32, kbd: bool) Error!void {
    const lv = &c.menus.levels[level];
    const it = lv.items[row];
    if (!selectable(it)) return;
    if (it.kind == .submenu) return openSub(c, level, row, kbd);
    try choose(c, lv.items, row);
}

// ── pointer ──────────────────────────────────────────────────────────────────────────────────

const RowAt = struct { level: usize, row: ?u32 };

/// The open menu popup and row a node belongs to.
fn rowAt(c: *const Controls, handler: Id) ?RowAt {
    const st = &c.menus;
    const rt = &c.screen.runtime;
    var n = depth(c);
    while (n > 0) {
        n -= 1;
        const lv = &st.levels[n];
        if (!Controls.isWithin(rt, handler, lv.popup)) continue;
        for (lv.rows, 0..) |row, i| {
            if (i < lv.items.len and Controls.isWithin(rt, handler, row.node)) return .{ .level = n, .row = @intCast(i) };
        }
        return .{ .level = n, .row = null };
    }
    return null;
}

fn barItemAt(c: *const Controls, handler: Id) ?u32 {
    const st = &c.menus;
    const bar = c.controlOf(st.bar orelse return null) orelse return null;
    for (c.list.items[bar].tabs, 0..) |tab, i| if (Controls.isWithin(&c.screen.runtime, handler, tab)) return @intCast(i);
    return null;
}

/// The mouse (or a pressed pointer) is at (`x`, `y`): highlights the row under it, and while a menu opened from the bar
/// is open, moves to the bar item under it.
pub fn hover(c: *Controls, x: f32, y: f32) Error!void {
    sync(c);
    if (!isOpen(c)) return;
    const h = try c.hitAt(x, y) orelse return;
    if (c.menus.open_top != null) if (barItemAt(c, h)) |j| if (j != c.menus.open_top.?) return openTop(c, j, false);
    if (rowAt(c, h)) |r| {
        if (c.menus.closing) |cl| if (r.level > cl.level) {
            c.menus.closing = null;
        };
        const lv = &c.menus.levels[r.level];
        // Back on the row that is already hot while the submenu of another row is open: that submenu still has to close.
        const stale = depth(c) > r.level + 1 and lv.sub_row != r.row and c.menus.closing == null;
        if (lv.hot != r.row or stale) {
            const row = if (r.row) |i| (if (selectable(lv.items[i])) i else null) else null;
            try setHot(c, r.level, row, true);
        }
    }
}

/// A pointer went down on `handler`: a press inside a menu waits for its release; returns whether it was one.
pub fn press(c: *Controls, handler: ?Id) Error!bool {
    sync(c);
    const h = handler orelse return false;
    if (!isOpen(c)) return false;
    const r = rowAt(c, h) orelse return false;
    c.menus.down = true;
    if (r.row) |i| {
        const lv = &c.menus.levels[r.level];
        if (selectable(lv.items[i]) and lv.hot != i) try setHot(c, r.level, i, true);
    }
    return true;
}

/// The release of a press that went down inside a menu activates the row under it; returns whether it handled it.
pub fn release(c: *Controls, x: f32, y: f32) Error!bool {
    const st = &c.menus;
    if (!st.down) return false;
    st.down = false;
    if (!isOpen(c)) return true;
    const h = try c.hitAt(x, y) orelse return true;
    const r = rowAt(c, h) orelse return true;
    if (r.row) |i| try activate(c, r.level, i, false);
    return true;
}

pub fn cancel(c: *Controls) void {
    c.menus.down = false;
}

/// Submenus open after the pointer rests on their row.
pub fn step(c: *Controls, dt: f32) Error!void {
    const st = &c.menus;
    if (st.closing) |*cl| {
        cl.t += dt;
        if (cl.t >= c.cfg.submenu_delay) {
            const at = cl.*;
            st.closing = null;
            if (isOpen(c) and depth(c) > at.level + 1) try widgets.closePopup(c, st.levels[at.level + 1].popup);
        }
    }
    const p = &(st.pending orelse return);
    p.t += dt;
    if (p.t < c.cfg.submenu_delay) return;
    const at = p.*;
    st.pending = null;
    if (!isOpen(c)) return;
    if (depth(c) == at.level + 1 and st.levels[at.level].hot == at.row) try openSub(c, at.level, at.row, false);
}

/// Called when a bar item is clicked or activated by the keyboard.
pub fn barClicked(c: *Controls, id: Id) Error!void {
    const st = &c.menus;
    sync(c);
    const j = barItemAt(c, id) orelse return;
    if (st.open_top == j) return close(c);
    try openTop(c, j, false);
}

/// How the bar item `id` shows: open (its menu is), focused (the keyboard is on it) or plain.
pub const BarVisual = enum { plain, focus, open };

pub fn barVisual(c: *const Controls, id: Id) BarVisual {
    const st = &c.menus;
    if (st.bar == null) return .plain;
    const j = barItemAt(c, id) orelse return .plain;
    if (st.open_top == j and isOpen(c)) return .open;
    if (st.bar_focus == j) return .focus;
    return .plain;
}

// ── keyboard ─────────────────────────────────────────────────────────────────────────────────

/// Handles a key while a menu is open or the bar has the keyboard (Alt or F10 gives it), and Alt or F10 itself.
/// Returns whether it consumed the key.
pub fn key(c: *Controls, k: Key, mods: Mods) Error!bool {
    _ = mods;
    const st = &c.menus;
    sync(c);
    const n = depth(c);
    if (n > 0) return openKey(c, n, k);
    // Another popup (a dropdown, a picker) owns the keyboard: the bar does not take it.
    if (c.popup_len > 0) return false;
    const bar = c.controlOf(st.bar orelse return false) orelse return false;
    const count: u32 = @intCast(@min(st.menus.len, c.list.items[bar].tabs.len));
    if (count == 0) return false;
    if (k == .alt or k == .f10) {
        st.bar_focus = if (st.bar_focus == null) 0 else null;
        return true;
    }
    const f = st.bar_focus orelse return false;
    switch (k) {
        .left => st.bar_focus = (f + count - 1) % count,
        .right => st.bar_focus = (f + 1) % count,
        .down, .up, .enter, .space => try openTop(c, f, true),
        .escape => st.bar_focus = null,
        else => {
            st.bar_focus = null;
            return false;
        },
    }
    return true;
}

fn openKey(c: *Controls, n: usize, k: Key) Error!bool {
    const st = &c.menus;
    const level = n - 1;
    const lv = &st.levels[level];
    switch (k) {
        .alt, .f10 => {
            try close(c);
            st.bar_focus = null;
        },
        .escape => {
            const top = st.open_top;
            try widgets.closePopup(c, lv.popup);
            // The bar keeps the keyboard after its menu closes.
            if (level == 0) st.bar_focus = top else st.pending = null;
        },
        .down => try move(c, level, 1),
        .up => try move(c, level, -1),
        .home => try setHot(c, level, firstSelectable(lv.items), false),
        .end => {
            var i = lv.items.len;
            while (i > 0) : (i -= 1) if (selectable(lv.items[i - 1])) {
                try setHot(c, level, @intCast(i - 1), false);
                break;
            };
        },
        .enter, .space => if (lv.hot) |h| try activate(c, level, h, true),
        .right => {
            if (lv.hot) |h| if (lv.items[h].kind == .submenu and selectable(lv.items[h])) {
                try openSub(c, level, h, true);
                return true;
            };
            if (st.open_top) |t| try openTop(c, (t + 1) % @as(u32, @intCast(st.menus.len)), true);
        },
        .left => {
            if (level > 0) {
                try widgets.closePopup(c, lv.popup);
                st.levels[level - 1].sub_row = null;
            } else if (st.open_top) |t| {
                const len: u32 = @intCast(st.menus.len);
                try openTop(c, (t + len - 1) % len, true);
            }
        },
        else => {},
    }
    return true;
}

// ponytail: a mnemonic is the first letter of a label (no `&` marker, no underline, no Alt+letter); a marker would need a
// rich label per row.
fn labelStarts(label: []const u8, ch: u8) bool {
    for (label) |b| {
        if (b == ' ' or b == '&') continue;
        return std.ascii.toLower(b) == std.ascii.toLower(ch);
    }
    return false;
}

/// A typed letter: in an open menu it moves to the next enabled item starting with it (and chooses it when it is the
/// only one); with the keyboard on the bar it opens the menu starting with it. Returns whether it was taken.
pub fn char(c: *Controls, ch: u8) Error!bool {
    const st = &c.menus;
    sync(c);
    const n = depth(c);
    if (n == 0) {
        const f = st.bar_focus orelse return false;
        _ = f;
        for (st.menus, 0..) |m, j| if (labelStarts(m.label, ch)) {
            try openTop(c, @intCast(j), true);
            return true;
        };
        return false;
    }
    const level = n - 1;
    const lv = &st.levels[level];
    var first: ?u32 = null;
    var after: ?u32 = null;
    var count: u32 = 0;
    for (lv.items, 0..) |it, i| {
        if (!selectable(it) or !labelStarts(it.label, ch)) continue;
        count += 1;
        if (first == null) first = @intCast(i);
        if (after == null and (lv.hot == null or i > lv.hot.?)) after = @intCast(i);
    }
    const target = after orelse first orelse return true;
    try setHot(c, level, target, false);
    if (count == 1) try activate(c, level, target, true);
    return true;
}

// ── shortcuts ────────────────────────────────────────────────────────────────────────────────

/// `enabled` is false when a submenu above the item is disabled.
const Found = struct { items: []Item, row: u32, enabled: bool };

fn findItem(items: []Item, id: u32, enabled: bool) ?Found {
    for (items, 0..) |it, i| {
        if (it.kind == .separator) continue;
        if (it.kind == .submenu) {
            if (findItem(it.sub, id, enabled and !it.disabled)) |f| return f;
        } else if (it.id == id) return .{ .items = items, .row = @intCast(i), .enabled = enabled };
    }
    return null;
}

/// Runs the menu item a key press is bound to (`setShortcuts`): the same `menu_activated` and the same check or
/// radio change as choosing it in the menu; a disabled item does nothing. Returns whether the press had a binding.
pub fn shortcut(c: *Controls, pressed: Press, mods: Mods) Error!bool {
    const st = &c.menus;
    const id = matchShortcut(st.shortcuts, pressed, mods) orelse return false;
    for (st.menus) |m| if (findItem(m.items, id, true)) |f| {
        if (!f.enabled or !selectable(f.items[f.row])) return true;
        try choose(c, f.items, f.row);
        return true;
    };
    c.emit(.{ .kind = .menu_activated, .node = if (st.level_len > 0) st.levels[0].popup else 0, .index = id });
    return true;
}
