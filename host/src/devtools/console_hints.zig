//! The console's completion list: ranked candidates stacked above the prompt, best one nearest it, with the command's
//! usage on top and a count of what did not fit. A fixed pool of `HintRow` items; nothing is allocated while typing.
const std = @import("std");
const host = @import("../../root.zig");
const console = @import("console.zig");
const ui = host.ui;
const Id = ui.host.Id;

pub const row_height = 16;
const pool = console.max_hints + 2;
const usage_row = console.max_hints;
const more_row = console.max_hints + 1;
/// Longest candidate the rows hold; a longer path is cut.
const text_bytes = 120;

pub const View = struct {
    root: Id,
    rows: [pool]Id,
    texts: [pool]Id,
    width: f32 = 0,
    /// The y of the prompt bar's top, where the list ends.
    bottom: f32 = 0,
    shown: bool = false,

    /// `body` is the console window's body node, which holds `Hints`.
    pub fn bind(v: *View, screen: *ui.Screen, body: Id) !void {
        const root = screen.runtime.findFrom(body, "Hints").?;
        v.* = .{ .root = root, .rows = undefined, .texts = undefined };
        try screen.reserve("HintRow", pool);
        for (&v.rows, &v.texts) |*row, *text| {
            row.* = try screen.addItem(root, "HintRow");
            text.* = screen.runtime.findFrom(row.*, "Text").?;
            try screen.node(text.*).reserveText(@max(text_bytes, console.usage_bytes) + 8, null);
            try screen.node(row.*).set(.visible, false);
        }
        try screen.node(root).set(.visible, false);
    }

    /// Where the list sits for a console body of this width, ending at `bottom` (the top of the prompt bar).
    pub fn place(v: *View, width: f32, bottom: f32) void {
        v.width = width;
        v.bottom = bottom;
    }

    /// Rewrites the list for these hints, with `selected` marked, or hides it when there is nothing to show.
    pub fn show(v: *View, screen: *ui.Screen, hints: *const console.Hints, selected: usize) !void {
        const usage = hints.usage();
        const more = hints.total - hints.count;
        const lines = hints.count + @intFromBool(usage.len != 0) + @intFromBool(more != 0);
        if (lines == 0) return v.hide(screen);
        const height: f32 = @floatFromInt(lines * row_height);
        const root = screen.node(v.root);
        try root.set(.visible, true);
        try root.set(.w, .{ .px = v.width });
        try root.set(.h, .{ .px = height });
        try root.set(.x, 0);
        try root.set(.y, v.bottom - height);
        v.shown = true;
        var y: f32 = 0;
        if (usage.len != 0) {
            try v.line(screen, usage_row, y, usage, "note");
            y += row_height;
        } else try screen.node(v.rows[usage_row]).set(.visible, false);
        if (more != 0) {
            var text: [24]u8 = undefined;
            try v.line(screen, more_row, y, std.fmt.bufPrint(&text, "{d} more", .{more}) catch "more", "note");
            y += row_height;
        } else try screen.node(v.rows[more_row]).set(.visible, false);
        // Worst first, so the best match sits against the prompt.
        for (0..console.max_hints) |k| {
            const i = console.max_hints - 1 - k;
            if (i >= hints.count) {
                try screen.node(v.rows[i]).set(.visible, false);
                continue;
            }
            const item = hints.items[i];
            try v.line(screen, i, y, item[0..@min(item.len, text_bytes)], if (i == selected) "on" else "off");
            y += row_height;
        }
    }

    pub fn hide(v: *View, screen: *ui.Screen) !void {
        if (!v.shown) return;
        v.shown = false;
        try screen.node(v.root).set(.visible, false);
    }

    fn line(v: *View, screen: *ui.Screen, index: usize, y: f32, text: []const u8, state: []const u8) !void {
        const row = screen.node(v.rows[index]);
        try row.set(.visible, true);
        try row.set(.w, .{ .px = v.width });
        try row.set(.x, 0);
        try row.set(.y, y);
        try row.setState("pick", state);
        try screen.node(v.texts[index]).set(.text, .{ .literal = text });
    }
};
