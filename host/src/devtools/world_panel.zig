//! The World window: the World as a tree by path (docs/world.md "Paths"). One node at a time: its children as rows,
//! a branch (struct, array, table, list) opens on a click, a leaf shows its live value and edits through `world.set`.
//! Tables and lists are paged (`prev`, `next`, the wheel), so a table of ten thousand rows costs one page of rows, never
//! ten thousand nodes. The shell owns the window and places the view; this module owns what the rows show. It reads the
//! World through `world_source.Source` every frame the window is open and writes a text node only when its text changed.
const std = @import("std");
const host = @import("../../root.zig");
const source_mod = @import("world_source.zig");
const ui = host.ui;
const Id = ui.host.Id;
const Entry = source_mod.Entry;
const Source = source_mod.Source;

pub const max_rows = 48;
pub const row_height = 18;
/// The list starts below the Up button and the path.
pub const list_top = 26;
/// The page buttons and the range under the list.
pub const footer_height = 26;
pub const path_bytes = 160;

pub const Action = union(enum) { none, up, prev, next, row: usize };

/// What a row shows now, to skip the writes of an unchanged frame.
pub const Shown = struct {
    entry: Entry = .{},
    shape: ?Shape = null,
    visible: bool = false,
    /// The full path of the row's node, for a click.
    path: [path_bytes]u8 = undefined,
    path_len: usize = 0,

    pub fn pathText(s: *const Shown) []const u8 {
        return s.path[0..s.path_len];
    }
};

const Shape = enum { leaf, fixed, branch };

const Row = struct {
    root: Id,
    name: Id,
    value: Id,
    shown: Shown = .{},
};

fn shapeOf(e: *const Entry) Shape {
    return switch (e.kind) {
        .leaf => if (e.editable) .leaf else .fixed,
        else => .branch,
    };
}

pub const View = struct {
    root: Id,
    up_id: Id,
    path_label: Id,
    list: Id,
    note: Id,
    prev: Id,
    next: Id,
    range: Id,
    rows: [max_rows]Row = undefined,
    path: [path_bytes]u8 = undefined,
    path_len: usize = 0,
    /// The first child shown: a multiple of the page size, so a click on a page button moves a whole page.
    offset: u32 = 0,
    visible_rows: usize = 0,
    width: f32 = 0,
    list_height: f32 = 0,
    total: u32 = 0,
    label_shown: [path_bytes + 8]u8 = undefined,
    label_len: usize = std.math.maxInt(usize),
    range_shown: [48]u8 = undefined,
    range_len: usize = std.math.maxInt(usize),
    note_shown: [112]u8 = undefined,
    note_len: usize = std.math.maxInt(usize),
    /// Why the window left a node that went away; it stays until the user navigates.
    lost: [112]u8 = undefined,
    lost_len: usize = 0,

    /// `root` is the `WorldView` instance in the World window's body.
    pub fn bind(v: *View, screen: *ui.Screen, root: Id) !void {
        const at = struct {
            fn find(s: *const ui.Screen, from: Id, name: []const u8) Id {
                return s.runtime.findFrom(from, name).?;
            }
        }.find;
        v.* = .{
            .root = root,
            .up_id = at(screen, root, "Up"),
            .path_label = at(screen, root, "Path"),
            .list = at(screen, root, "List"),
            .note = at(screen, root, "Note"),
            .prev = at(screen, root, "Prev"),
            .next = at(screen, root, "Next"),
            .range = at(screen, root, "Range"),
        };
        try screen.node(v.path_label).reserveText(path_bytes + 8, null);
        try screen.node(v.note).reserveText(v.note_shown.len, null);
        try screen.node(v.range).reserveText(v.range_shown.len, null);
        try screen.reserve("WorldRow", max_rows);
        for (&v.rows) |*row| {
            const item = try screen.addItem(v.list, "WorldRow");
            row.* = .{ .root = item, .name = at(screen, item, "Name"), .value = at(screen, item, "Value") };
            try screen.node(row.name).reserveText(48, null);
            try screen.node(row.value).reserveText(96, null);
            try screen.node(item).set(.visible, false);
        }
        try screen.node(v.note).set(.visible, false);
    }

    pub fn current(v: *const View) []const u8 {
        return v.path[0..v.path_len];
    }

    /// Sizes the view for a body of this size and places the rows and the footer. Call when the body's size changes.
    pub fn place(v: *View, screen: *ui.Screen, width: f32, height: f32) !void {
        const list_h = @max(row_height, height - list_top - footer_height);
        try screen.node(v.root).set(.w, .{ .px = width });
        try screen.node(v.root).set(.h, .{ .px = height });
        try screen.node(v.list).set(.w, .{ .px = width });
        try screen.node(v.list).set(.h, .{ .px = list_h });
        try screen.node(v.note).set(.w, .{ .px = width });
        const footer_y = height - 22;
        inline for (.{ v.prev, v.next, v.range }) |id| try screen.node(id).set(.y, footer_y);
        try screen.node(v.range).set(.w, .{ .px = @max(40, width - 68) });
        for (&v.rows, 0..) |row, i| {
            try screen.node(row.root).set(.w, .{ .px = width });
            try screen.node(row.root).setPositionOffset(.{ 0, row_height * @as(f32, @floatFromInt(i)) });
        }
        v.width = width;
        v.list_height = list_h;
        const rows: usize = @min(max_rows, @as(usize, @intFromFloat(list_h / row_height)));
        if (rows != v.visible_rows) {
            v.visible_rows = rows;
            // The page size changed: start the page at a multiple of it.
            if (rows != 0) v.offset = v.offset / @as(u32, @intCast(rows)) * @as(u32, @intCast(rows));
        }
    }

    pub fn goTo(v: *View, path: []const u8) void {
        v.path_len = @min(path.len, path_bytes);
        // `path` may be a prefix of the current path (`up`).
        std.mem.copyForwards(u8, v.path[0..v.path_len], path[0..v.path_len]);
        v.offset = 0;
        v.lost_len = 0;
    }

    /// What a click on `node` asks for.
    pub fn hit(v: *const View, node: Id) Action {
        if (node == v.up_id) return .up;
        if (node == v.prev) return .prev;
        if (node == v.next) return .next;
        for (v.rows[0..v.visible_rows], 0..) |row, i| if (node == row.root and row.shown.visible) return .{ .row = i };
        return .none;
    }

    pub fn shown(v: *const View, i: usize) *const Shown {
        return &v.rows[i].shown;
    }

    pub fn up(v: *View) void {
        v.goTo(source_mod.parent(v.current()));
    }

    /// The first row of the last page.
    fn lastOffset(v: *const View) u32 {
        const size: u32 = @intCast(@max(1, v.visible_rows));
        return (@max(1, v.total) - 1) / size * size;
    }

    /// `delta` pages, negative for the previous one.
    pub fn page(v: *View, delta: i32) void {
        const size: i64 = @intCast(@max(1, v.visible_rows));
        const next: i64 = @as(i64, v.offset) + delta * size;
        v.offset = @intCast(std.math.clamp(next, 0, v.lastOffset()));
        v.lost_len = 0;
    }

    /// The wheel moves by rows, and never past the end.
    pub fn scroll(v: *View, rows: i32) void {
        const room: i64 = @as(i64, v.total) - @as(i64, @intCast(v.visible_rows));
        const next: i64 = @as(i64, v.offset) + rows;
        v.offset = @intCast(std.math.clamp(next, 0, @max(0, room)));
        v.lost_len = 0;
    }

    /// Rewrites what changed: the path, the rows, the range. `source` is null for a game with no World.
    pub fn refresh(v: *View, screen: *ui.Screen, source: ?Source) !void {
        var buf: [max_rows]Entry = undefined;
        const rows = @min(v.visible_rows, max_rows);
        const src = source orelse {
            try v.setNote(screen, "This game has no World to browse (an engine game's World appears here).");
            try v.hideRows(screen, 0);
            try v.setRange(screen, "");
            return;
        };
        var d: source_mod.Diag = .{};
        const listing = src.list(src.userdata, v.current(), v.offset, buf[0..rows], &d) catch |err| {
            // The node went away (a despawned row, a different World): back to its parent, and say why until the user
            // navigates.
            var text: [112]u8 = undefined;
            const message = std.fmt.bufPrint(&text, "{s}", .{if (d.text().len != 0) d.text() else @errorName(err)}) catch "";
            // (At the root there is no parent to go to, and a new failure replaces an older note.)
            if (v.path_len != 0) v.up();
            v.lost_len = @min(message.len, v.lost.len);
            @memcpy(v.lost[0..v.lost_len], message[0..v.lost_len]);
            try v.setNote(screen, v.lost[0..v.lost_len]);
            try v.hideRows(screen, 0);
            return;
        };
        v.total = listing.total;
        if (rows != 0 and listing.count == 0 and v.offset != 0 and listing.total != 0) {
            // The table shrank under the page: the last page that has rows.
            v.offset = v.lastOffset();
            return v.refresh(screen, source);
        }
        const empty_note: []const u8 = if (listing.count == 0) (if (listing.kind == .leaf) "A value: click it in the parent to edit." else "Empty.") else "";
        try v.setNote(screen, if (v.lost_len != 0) v.lost[0..v.lost_len] else empty_note);
        var label: [path_bytes + 8]u8 = undefined;
        const shown_path = if (v.path_len == 0) "World" else v.current();
        try v.setLabel(screen, std.fmt.bufPrint(&label, "{s}", .{shown_path}) catch shown_path);
        for (v.rows[0..rows], 0..) |*row, i| {
            if (i >= listing.count) {
                try v.hideRow(screen, row);
                continue;
            }
            try v.fillRow(screen, row, &buf[i]);
        }
        try v.hideRows(screen, listing.count);
        var range: [48]u8 = undefined;
        const text = if (listing.total == 0) "" else std.fmt.bufPrint(&range, "{d}-{d} of {d}", .{ v.offset + 1, v.offset + listing.count, listing.total }) catch "";
        try v.setRange(screen, text);
    }

    fn fillRow(v: *View, screen: *ui.Screen, row: *Row, e: *const Entry) !void {
        const s = &row.shown;
        if (!s.visible) {
            try screen.node(row.root).set(.visible, true);
            s.visible = true;
            s.entry.suffix_len = 255; // forces the texts below
            s.shape = null;
        }
        const same_name = s.entry.suffix_len == e.suffix_len and std.mem.eql(u8, s.entry.suffixText(), e.suffixText());
        if (!same_name) {
            try screen.node(row.name).set(.text, .{ .literal = e.suffixText() });
            @memcpy(s.entry.suffix[0..e.suffix_len], e.suffix[0..e.suffix_len]);
            s.entry.suffix_len = e.suffix_len;
        }
        if (s.entry.value_len != e.value_len or !std.mem.eql(u8, s.entry.valueText(), e.valueText()) or !same_name) {
            try screen.node(row.value).set(.text, .{ .literal = e.valueText() });
            @memcpy(s.entry.value[0..e.value_len], e.value[0..e.value_len]);
            s.entry.value_len = e.value_len;
        }
        s.entry.kind = e.kind;
        s.entry.editable = e.editable;
        const shape = shapeOf(e);
        if (s.shape != shape) {
            try screen.node(row.root).setState("shape", @tagName(shape));
            s.shape = shape;
        }
        const full = source_mod.child(&s.path, v.current(), e.suffixText());
        s.path_len = if (full) |f| f.len else 0;
    }

    fn hideRow(v: *View, screen: *ui.Screen, row: *Row) !void {
        _ = v;
        if (!row.shown.visible) return;
        try screen.node(row.root).set(.visible, false);
        row.shown.visible = false;
    }

    fn hideRows(v: *View, screen: *ui.Screen, from: usize) !void {
        for (v.rows[@min(from, max_rows)..]) |*row| try v.hideRow(screen, row);
    }

    fn setLabel(v: *View, screen: *ui.Screen, text: []const u8) !void {
        if (v.label_len == text.len and std.mem.eql(u8, v.label_shown[0..v.label_len], text)) return;
        try screen.node(v.path_label).set(.text, .{ .literal = text });
        v.label_len = @min(text.len, v.label_shown.len);
        @memcpy(v.label_shown[0..v.label_len], text[0..v.label_len]);
    }

    fn setRange(v: *View, screen: *ui.Screen, text: []const u8) !void {
        if (v.range_len == text.len and std.mem.eql(u8, v.range_shown[0..v.range_len], text)) return;
        try screen.node(v.range).set(.text, .{ .literal = text });
        v.range_len = @min(text.len, v.range_shown.len);
        @memcpy(v.range_shown[0..v.range_len], text[0..v.range_len]);
    }

    fn setNote(v: *View, screen: *ui.Screen, text: []const u8) !void {
        if (v.note_len == text.len and std.mem.eql(u8, v.note_shown[0..v.note_len], text)) return;
        try screen.node(v.note).set(.text, .{ .literal = text });
        try screen.node(v.note).set(.visible, text.len != 0);
        v.note_len = @min(text.len, v.note_shown.len);
        @memcpy(v.note_shown[0..v.note_len], text[0..v.note_len]);
    }
};

test "world view page and scroll stay inside the table" {
    var v: View = undefined;
    v.visible_rows = 10;
    v.total = 95;
    v.offset = 0;
    v.page(1);
    try std.testing.expectEqual(@as(u32, 10), v.offset);
    v.page(-5);
    try std.testing.expectEqual(@as(u32, 0), v.offset);
    for (0..20) |_| v.page(1);
    try std.testing.expectEqual(@as(u32, 90), v.offset);
    v.scroll(50);
    try std.testing.expectEqual(@as(u32, 85), v.offset);
    v.scroll(-3);
    try std.testing.expectEqual(@as(u32, 82), v.offset);
    v.total = 4;
    v.scroll(5);
    try std.testing.expectEqual(@as(u32, 0), v.offset);
}
