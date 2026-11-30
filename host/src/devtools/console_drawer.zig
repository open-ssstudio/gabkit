//! The console window's rows and filters. The shell owns the nodes' placement; this module owns what the rows show:
//! a fixed pool of `LogRow` items bottom-aligned in the log area, filled from the shared `log.Ring` only when the
//! ring, the filter or the scroll position changed.
const std = @import("std");
const host = @import("../../root.zig");
const kit = @import("gk_ui_controls");
const log = @import("log.zig");
const ui = host.ui;
const Id = ui.host.Id;

pub const max_rows = 64;
pub const row_height = 16;
pub const header_height = 26;
pub const bar_height = 28;
/// The log area starts below the header and a 2 px gap.
pub const log_top = header_height + 2;
pub const search_bytes = 64;
pub const category_items = [_][]const u8{ "All", "tune", "cmd", "agent", "game", "engine", "build" };

const Row = struct {
    root: Id,
    time: Id,
    category: Id,
    message: Id,
    count: Id,
    shown: ?log.Severity = null,
};

const Key = struct {
    revision: u64 = std.math.maxInt(u64),
    severities: u3 = 0,
    category: ?log.Category = null,
    search_len: usize = 0,
    search: [search_bytes]u8 = undefined,
    offset: usize = 0,
    rows: usize = 0,
};

/// What the match count was taken for: counting walks the whole ring, so it reruns only when one of these changed.
const Counted = struct {
    revision: u64 = std.math.maxInt(u64),
    severities: u3 = 0,
    category: ?log.Category = null,
    search_len: usize = 0,
    search: [search_bytes]u8 = undefined,

    fn same(c: *const Counted, other: *const Counted) bool {
        return c.revision == other.revision and c.severities == other.severities and c.category == other.category and
            c.search_len == other.search_len and std.mem.eql(u8, c.search[0..c.search_len], other.search[0..other.search_len]);
    }
};

pub const Drawer = struct {
    log_area: Id,
    thumb: Id,
    chips: [3]Id,
    chip_labels: [3]Id,
    category_id: Id,
    rows: [max_rows]Row = undefined,
    severities: u3 = log.severity_all,
    category: ?log.Category = null,
    search: [search_bytes]u8 = undefined,
    search_len: usize = 0,
    /// Lines scrolled back from the newest; zero follows the log.
    offset: usize = 0,
    visible_rows: usize = 0,
    area_height: f32 = 0,
    area_width: f32 = 0,
    matches: usize = 0,
    key: Key = .{},
    counted: Counted = .{},
    chip_counts: [3]u64 = @splat(std.math.maxInt(u64)),

    /// `body` is the console window's body node, which holds `Header`, `Log`, `Thumb` and `Bar`.
    pub fn bind(d: *Drawer, screen: *ui.Screen, controls: *kit.Controls, body: Id) !void {
        const find = struct {
            fn at(s: *const ui.Screen, root: Id, path: []const u8) Id {
                return s.runtime.findFrom(root, path).?;
            }
        }.at;
        d.* = .{ .log_area = undefined, .thumb = undefined, .chips = undefined, .chip_labels = undefined, .category_id = undefined };
        d.log_area = find(screen, body, "Log");
        d.thumb = find(screen, body, "Thumb");
        d.category_id = find(screen, body, "Header/Category");
        inline for (.{ "ChipInfo", "ChipWarn", "ChipError" }, 0..) |name, i| {
            d.chips[i] = find(screen, body, "Header/" ++ name);
            d.chip_labels[i] = screen.runtime.findFrom(d.chips[i], "Label").?;
            try screen.node(d.chip_labels[i]).reserveText(16, null);
            try controls.setChecked(d.chips[i], true);
        }
        try screen.reserve("LogRow", max_rows);
        for (&d.rows) |*row| {
            const root = try screen.addItem(d.log_area, "LogRow");
            row.* = .{
                .root = root,
                .time = screen.runtime.findFrom(root, "Time").?,
                .category = screen.runtime.findFrom(root, "Cat").?,
                .message = screen.runtime.findFrom(root, "Msg").?,
                .count = screen.runtime.findFrom(root, "Count").?,
            };
            try screen.node(row.time).reserveText(16, null);
            try screen.node(row.category).reserveText(16, null);
            try screen.node(row.message).reserveText(log.text_bytes + 8, null);
            try screen.node(row.count).reserveText(16, null);
            try screen.node(root).set(.visible, false);
        }
    }

    pub fn filter(d: *const Drawer) log.Filter {
        return .{ .severities = d.severities, .category = d.category, .search = d.search[0..d.search_len] };
    }

    pub fn setSearch(d: *Drawer, text: []const u8) void {
        d.search_len = @min(text.len, search_bytes);
        @memcpy(d.search[0..d.search_len], text[0..d.search_len]);
        d.offset = 0;
    }

    pub fn clearFilters(d: *Drawer) void {
        d.severities = log.severity_all;
        d.category = null;
        d.search_len = 0;
        d.offset = 0;
    }

    /// Chip toggles and the category pick. Returns whether the event was the drawer's.
    pub fn handle(d: *Drawer, e: kit.controls.Event) bool {
        switch (e.kind) {
            .toggled => for (d.chips, 0..) |chip, i| if (e.node == chip) {
                const bit = @as(u3, 1) << @intCast(i);
                if (e.checked orelse true) d.severities |= bit else d.severities &= ~bit;
                d.offset = 0;
                return true;
            },
            .selected => if (e.node == d.category_id) {
                d.category = if (e.index == 0) null else @enumFromInt(e.index - 1);
                d.offset = 0;
                return true;
            },
            else => {},
        }
        return false;
    }

    /// Places the rows for a log area of this size. Call whenever the window's body size changes.
    pub fn resize(d: *Drawer, screen: *ui.Screen, width: f32, height: f32) !void {
        const rows: usize = @min(max_rows, @as(usize, @intFromFloat(@max(0, height) / row_height)));
        if (width != d.area_width or height != d.area_height) {
            try screen.node(d.log_area).set(.w, .{ .px = width });
            try screen.node(d.log_area).set(.h, .{ .px = height });
            for (&d.rows, 0..) |row, i| {
                try screen.node(row.root).set(.w, .{ .px = width });
                try screen.node(row.root).setPositionOffset(.{ 0, height - row_height * @as(f32, @floatFromInt(i + 1)) });
            }
        }
        d.area_width = width;
        d.area_height = height;
        d.visible_rows = rows;
    }

    pub fn scroll(d: *Drawer, lines: isize) void {
        const room = d.matches -| d.visible_rows;
        if (lines < 0) {
            d.offset -|= @intCast(-lines);
        } else {
            d.offset = @min(room, d.offset + @as(usize, @intCast(lines)));
        }
    }

    pub fn follow(d: *Drawer) void {
        d.offset = 0;
    }

    /// Rewrites the rows when the ring, the filter, the scroll position or the row count changed.
    pub fn refresh(d: *Drawer, screen: *ui.Screen, ring: *const log.Ring) !void {
        const f = d.filter();
        var counted: Counted = .{ .revision = ring.revision, .severities = d.severities, .category = d.category, .search_len = d.search_len, .search = d.search };
        if (!counted.same(&d.counted)) {
            d.matches = ring.countMatching(f);
            d.counted = counted;
        }
        d.offset = @min(d.offset, d.matches -| d.visible_rows);
        const key: Key = .{
            .revision = ring.revision,
            .severities = d.severities,
            .category = d.category,
            .search_len = d.search_len,
            .search = d.search,
            .offset = d.offset,
            .rows = d.visible_rows,
        };
        const same = key.revision == d.key.revision and key.severities == d.key.severities and key.category == d.key.category and
            key.offset == d.key.offset and key.rows == d.key.rows and key.search_len == d.key.search_len and
            std.mem.eql(u8, key.search[0..key.search_len], d.key.search[0..d.key.search_len]);
        if (same) return;
        d.key = key;
        try d.refreshChips(screen, ring);
        var picked: [max_rows]*const log.Entry = undefined;
        const n = ring.collect(f, d.offset, picked[0..d.visible_rows]);
        var time: [16]u8 = undefined;
        var count: [16]u8 = undefined;
        for (&d.rows, 0..) |*row, i| {
            const node = screen.node(row.root);
            if (i >= n) {
                try node.set(.visible, false);
                continue;
            }
            const e = picked[i];
            try node.set(.visible, true);
            if (row.shown != e.severity) {
                try node.setState("severity", switch (e.severity) {
                    .info => "info",
                    .warn => "warn",
                    .@"error" => "fail",
                });
                row.shown = e.severity;
            }
            try screen.node(row.time).set(.text, .{ .literal = log.formatTime(&time, e.time_ms) });
            try screen.node(row.category).set(.text, .{ .literal = @tagName(e.category) });
            try screen.node(row.message).set(.text, .{ .literal = e.text() });
            const badge = if (e.count > 1) std.fmt.bufPrint(&count, "x{d}", .{e.count}) catch "" else "";
            try screen.node(row.count).set(.text, .{ .literal = badge });
        }
        try d.placeThumb(screen);
    }

    fn refreshChips(d: *Drawer, screen: *ui.Screen, ring: *const log.Ring) !void {
        var text: [16]u8 = undefined;
        for (d.chip_labels, 0..) |label, i| {
            if (d.chip_counts[i] == ring.seen[i]) continue;
            d.chip_counts[i] = ring.seen[i];
            const shown = std.fmt.bufPrint(&text, "{d}", .{@min(ring.seen[i], 99_999)}) catch "";
            try screen.node(label).set(.text, .{ .literal = shown });
        }
    }

    fn placeThumb(d: *Drawer, screen: *ui.Screen) !void {
        const node = screen.node(d.thumb);
        if (d.matches <= d.visible_rows or d.visible_rows == 0) {
            try node.set(.visible, false);
            return;
        }
        const total: f32 = @floatFromInt(d.matches);
        const shown: f32 = @floatFromInt(d.visible_rows);
        const h = @max(14, d.area_height * shown / total);
        const room: f32 = @floatFromInt(d.matches - d.visible_rows);
        const back = @as(f32, @floatFromInt(d.offset)) / room;
        try node.set(.visible, true);
        try node.set(.h, .{ .px = h });
        try node.setPositionOffset(.{ d.area_width - 6, log_top + (d.area_height - h) * (1 - back) });
    }
};
