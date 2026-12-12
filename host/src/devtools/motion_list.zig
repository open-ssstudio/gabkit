//! Live motions in the dev tools: the banks a game shows with `dev.addMotions`, listed in the Motions window and by
//! `gk-ctl get motions` (docs/motion.md "Debugging"), like LitMotion's Motion Tracker. Both read the banks on the host
//! thread, between ticks, and allocate nothing. A motion bound to a UI node (`Tree.bindMotion`) shows the node's path in
//! the screens registered with the agent (`Agent.addScreen`) and the property it drives.
const std = @import("std");
const host = @import("../../root.zig");
const mb = host.ui.motion_bind;
const game_window = @import("game_window.zig");

const motions = mb.motion_module.motions;
const Motions = mb.Motions;
const Handle = mb.Handle;
const Info = Motions.Info;
const Rows = game_window.Rows;
const ScreenEntry = host.agent.Agent.ScreenEntry;
const Writer = std.Io.Writer;

/// The most banks the dev tools list.
pub const max_banks = 4;
/// The dev tools window of the banks.
pub const window_name = "motions";
/// The title of that window.
pub const window_title = "Motions";
/// The query of `gk-ctl get motions`.
pub const query_name = "motions";
/// The longest bank name `Banks.add` takes, in bytes.
pub const max_name_bytes = 32;
/// A node path in the listing is cut at this many bytes.
const path_bytes = 128;
/// The JSON listing stops short of this many free bytes in the reply, before a bank or a motion, and says it was cut. One
/// motion, or one bank's header and the closing brackets, takes less, even with every string escaped.
const json_headroom = 2048;

/// A bank the dev tools list, with the name it is shown under.
pub const Bank = struct { name: []const u8, bank: *const Motions };

/// The banks a game added with `Dev.addMotions`, in the order it added them.
pub const Banks = struct {
    /// The banks, read through `slice`.
    items: [max_banks]Bank = undefined,
    /// How many of `items` are in use.
    len: u8 = 0,

    /// Adds a bank under `name`. Both must stay at their addresses while they are listed. Fails with
    /// `error.MotionBankNameTooLong` past `max_name_bytes`, `error.DuplicateMotionBank` for a bank or a name already added, and
    /// `error.TooManyMotionBanks` past `max_banks`.
    pub fn add(b: *Banks, name: []const u8, bank: *const Motions) error{ TooManyMotionBanks, DuplicateMotionBank, MotionBankNameTooLong }!void {
        if (name.len > max_name_bytes) return error.MotionBankNameTooLong;
        for (b.slice()) |e| if (e.bank == bank or std.mem.eql(u8, e.name, name)) return error.DuplicateMotionBank;
        if (b.len == max_banks) return error.TooManyMotionBanks;
        b.items[b.len] = .{ .name = name, .bank = bank };
        b.len += 1;
    }

    /// The banks added so far.
    pub fn slice(b: *const Banks) []const Bank {
        return b.items[0..b.len];
    }
};

/// Where a motion writes: a node of a registered screen and the property or paint channel.
pub const Bound = struct { path: []const u8, target: []const u8 };

/// The first binding of `h` in `bank` among `screens`, with the node's path written into `buf` (the screen's name, then
/// the node names below the root, joined by `/`, as `gk-ctl tree` prints them). Null when no screen binds it.
pub fn boundNode(screens: []const ScreenEntry, bank: *const Motions, h: Handle, buf: *[path_bytes]u8) ?Bound {
    for (screens) |entry| {
        const t = &entry.screen.runtime;
        for (t.binds[0..t.bind_len]) |b| {
            if (b.bank != bank or !std.meta.eql(b.handle, h)) continue;
            const index = t.slot(b.node) orelse continue;
            return .{ .path = nodePath(t, entry.name orelse "", index, buf), .target = targetName(b.target) };
        }
    }
    return null;
}

fn targetName(t: mb.Target) []const u8 {
    return switch (t) {
        .property => |p| @tagName(p),
        else => @tagName(t),
    };
}

/// The path of node `index`: its ancestors' names below the root, cut at the end of `buf`.
fn nodePath(t: *const host.ui.tree.Tree, screen: []const u8, index: host.ui.tree.Index, buf: *[path_bytes]u8) []const u8 {
    var chain: [32]host.ui.tree.Index = undefined;
    var n: usize = 0;
    var at: ?host.ui.tree.Index = index;
    while (at) |i| : (at = t.nodes[i].parent) {
        if (t.nodes[i].parent == null or n == chain.len) break;
        chain[n] = i;
        n += 1;
    }
    var w: Writer = .fixed(buf);
    w.writeAll(screen) catch {};
    while (n > 0) {
        n -= 1;
        if (w.end != 0) w.writeByte('/') catch {};
        w.writeAll(t.nodes[chain[n]].p.name) catch {};
    }
    return buf[0..w.end];
}

/// The value of a motion in its own number of lanes: an `int` rounded as the game reads it, `f64` and `i64` in full
/// precision.
fn writeValue(w: *Writer, bank: *const Motions, info: *const Info) !void {
    switch (info.kind) {
        // Shortest round trip in scientific form: full precision in at most 24 bytes.
        .f64 => {
            const v = bank.get(f64, info.handle) orelse 0;
            return if (std.math.isFinite(v)) w.print("[{e}]", .{v}) else w.writeAll("[null]");
        },
        .i64 => return w.print("[{d}]", .{bank.get(i64, info.handle) orelse 0}),
        .int => return w.print("[{d}]", .{bank.get(i32, info.handle) orelse 0}),
        else => {},
    }
    try w.writeByte('[');
    for (info.lanes[0..laneCount(info.kind)], 0..) |v, l| {
        if (l != 0) try w.writeByte(',');
        try writeNumber(w, v);
    }
    try w.writeByte(']');
}

/// A number with six decimals, in scientific form from 1e12 up, so that it takes at most 20 bytes; null when it is not
/// finite.
fn writeNumber(w: *Writer, v: f64) !void {
    if (!std.math.isFinite(v)) return w.writeAll("null");
    if (@abs(v) < 1e12) try w.print("{d:.6}", .{v}) else try w.print("{e:.6}", .{v});
}

fn writeHandle(w: *Writer, h: Handle) !void {
    if (h.index == Handle.invalid.index) return w.writeAll("null");
    try w.print("\"{d}:{d}\"", .{ h.index, h.generation });
}

/// The value of `gk-ctl get motions`: every bank and its live motions, sequences and items in slot order. A bank whose
/// listing would not fit the reply stops early with `"truncated":true`, and so does the listing of banks.
pub fn writeJson(banks: []const Bank, screens: []const ScreenEntry, w: *Writer) !void {
    try w.writeAll("{\"banks\":[");
    var cut = false;
    for (banks, 0..) |entry, n| {
        const bank = entry.bank;
        if (w.buffer.len - w.end < json_headroom) {
            cut = true;
            break;
        }
        if (n != 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try std.json.Stringify.value(entry.name, .{}, w);
        try w.print(",\"capacity\":{d},\"used\":{d},\"general_capacity\":{d},\"general_used\":{d},\"events_dropped\":{d},\"names\":{},\"motions\":[", .{
            bank.capacity(), bank.used(), bank.generalCapacity(), bank.generalUsed(), bank.events_dropped, bank.keepsNames(),
        });
        var truncated = false;
        var first = true;
        var it = bank.live();
        while (it.next()) |h| {
            if (w.buffer.len - w.end < json_headroom) {
                truncated = true;
                break;
            }
            const info = bank.inspect(h).?;
            if (!first) try w.writeByte(',');
            first = false;
            try w.writeAll("{\"handle\":");
            try writeHandle(w, h);
            try w.writeAll(",\"name\":");
            try std.json.Stringify.value(info.name, .{}, w);
            try w.print(",\"kind\":\"{s}\",\"shape\":\"{s}\",\"parent\":", .{ @tagName(info.kind), if (info.shape) |s| @tagName(s) else "sequence" });
            try writeHandle(w, info.parent);
            try w.print(",\"phase\":\"{s}\",\"paused\":{},\"speed\":", .{ @tagName(info.phase), info.paused });
            try writeNumber(w, info.speed);
            try w.writeAll(",\"time\":");
            try writeNumber(w, info.time);
            try w.writeAll(",\"duration\":");
            try writeNumber(w, info.duration);
            // An endless total is null.
            try w.writeAll(",\"total\":");
            try writeNumber(w, info.total);
            try w.print(",\"completed_loops\":{d},\"loops\":", .{info.completed_loops});
            if (info.loops == 0) try w.writeAll("null") else try w.print("{d}", .{info.loops});
            try w.print(",\"loop_type\":\"{s}\",\"user\":{d},\"value\":", .{ @tagName(info.loop_type), info.user });
            if (info.shape == null) try w.writeAll("null") else try writeValue(w, bank, &info);
            var path: [path_bytes]u8 = undefined;
            if (boundNode(screens, bank, h, &path)) |b| {
                try w.writeAll(",\"node\":");
                try std.json.Stringify.value(b.path, .{}, w);
                try w.print(",\"target\":\"{s}\"}}", .{b.target});
            } else try w.writeAll(",\"node\":null,\"target\":null}");
        }
        try w.print("],\"truncated\":{}}}", .{truncated});
    }
    try w.print("],\"truncated\":{}}}", .{cut});
}

/// The rows of the Motions window: one line per bank, then one per live motion. Items are indented under the sequence
/// they belong to wherever it sits in the slot order. Once the window is full the rest is only counted (every slot in
/// use is one row), not read.
pub fn fillRows(banks: []const Bank, screens: []const ScreenEntry, rows: *Rows) void {
    if (banks.len == 0) return rows.text("No motion banks: add one with dev.addMotions", .{});
    for (banks) |entry| {
        const bank = entry.bank;
        rows.text("{s}: {d} of {d} slots, {d} of {d} general, {d} events dropped", .{
            entry.name, bank.used(), bank.capacity(), bank.generalUsed(), bank.generalCapacity(), bank.events_dropped,
        });
        var shown: u32 = 0;
        var it = bank.live();
        while (!full(rows)) {
            const h = it.next() orelse break;
            const info = bank.inspect(h).?;
            if (info.parent.index != Handle.invalid.index) continue;
            row(bank, screens, &info, 0, rows, &shown);
        }
        rows.dropped += bank.used() - shown;
    }
}

fn full(rows: *const Rows) bool {
    return rows.len == rows.slots.len;
}

/// One line for `info` and, for a sequence, its items below it, while the window has room; `shown` counts them.
fn row(bank: *const Motions, screens: []const ScreenEntry, info: *const Info, depth: usize, rows: *Rows, shown: *u32) void {
    var line: [game_window.line_bytes]u8 = undefined;
    var w: Writer = .fixed(&line);
    // A line too long for the row is cut where the buffer ends.
    writeLine(&w, bank, screens, info, depth) catch {};
    rows.text("{s}", .{w.buffered()});
    shown.* += 1;
    if (info.shape != null) return;
    var items = bank.items(info.handle);
    while (!full(rows)) {
        const ih = items.next() orelse break;
        row(bank, screens, &bank.inspect(ih).?, depth + 1, rows, shown);
    }
}

fn writeLine(w: *Writer, bank: *const Motions, screens: []const ScreenEntry, info: *const Info, depth: usize) !void {
    try w.splatByteAll(' ', 2 * depth);
    try w.print("{d}:{d} {s} ", .{ info.handle.index, info.handle.generation, if (info.name.len != 0) info.name else "-" });
    if (info.shape) |s| try w.print("{s} {s}", .{ @tagName(s), @tagName(info.kind) }) else try w.writeAll("sequence");
    try w.print(" {s} {d:.2}", .{ if (info.paused) "paused" else @tagName(info.phase), info.time });
    if (std.math.isFinite(info.total)) try w.print("/{d:.2}s", .{info.total}) else try w.writeAll("s");
    if (info.loops == 0) {
        try w.print(" loop {d}/inf", .{info.completed_loops + 1});
    } else if (info.loops != 1) try w.print(" loop {d}/{d}", .{ @min(info.completed_loops + 1, info.loops), info.loops });
    if (info.speed != 1) try w.print(" x{d}", .{info.speed});
    if (info.shape != null) {
        try w.writeAll(" =");
        // An int reads rounded, as the game gets it.
        if (info.kind == .int) try w.print(" {d}", .{bank.get(i32, info.handle) orelse 0}) else for (info.lanes[0..laneCount(info.kind)]) |v| try w.print(" {d:.1}", .{v});
    }
    var path: [path_bytes]u8 = undefined;
    if (boundNode(screens, bank, info.handle, &path)) |b| try w.print(" > {s}.{s}", .{ b.path, b.target });
}

/// The lanes a value of `kind` uses.
fn laneCount(kind: motions.Kind) usize {
    return switch (kind) {
        .f32, .int, .f64, .i64 => 1,
        .vec2 => 2,
        .vec3 => 3,
        .vec4, .color, .quat => 4,
    };
}

test "devtools motions list every live motion as JSON and as window rows, with the node a motion drives" {
    const t = std.testing;
    // The screen holds the bank's motions, so it goes first.
    var bank = try Motions.init(t.allocator, .{ .capacity = 8, .general_capacity = 8, .debug_names = true });
    defer bank.deinit(t.allocator);
    var ts: host.agent.TestUi = undefined;
    try ts.init(.{ 100, 200 });
    defer ts.deinit();
    try ts.screen.runtime.reserveMotionBinds(3);
    const Spec = motions.Spec;
    const slide = try bank.start(Spec.tween(f32, 0, 50, .{ .duration = 1, .debug_name = "slide" }));
    const seq = try bank.sequence(.{ .loops = .infinite, .debug_name = "intro" });
    _ = try bank.append(seq, Spec.punch([2]f32, .{ 0, 0 }, .{ 1, 2 }, .{ .duration = 0.5, .debug_name = "kick" }));
    const wide = try bank.start(Spec.tween(i64, 0, 1 << 40, .{ .duration = 2 }));
    const fade = try bank.start(Spec.tween(i32, 0, 255, .{ .duration = 1, .debug_name = "fade" }));
    try ts.screen.runtime.bindMotion(&bank, slide, ts.screen.runtime.find("Box").?, .{ .property = .x });
    try ts.screen.runtime.bindMotion(&bank, fade, ts.screen.runtime.find("Box").?, .{ .property = .alpha });
    _ = bank.step(0.25, 0.25);
    const screens = [_]ScreenEntry{.{ .name = "Main", .screen = &ts.screen }};
    var banks: Banks = .{};
    try banks.add("ui", &bank);
    try t.expectError(error.DuplicateMotionBank, banks.add("other", &bank));

    var buf: [4096]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try writeJson(banks.slice(), &screens, &w);
    const Listing = struct {
        truncated: bool,
        banks: []const struct {
            name: []const u8,
            used: u32,
            names: bool,
            truncated: bool,
            motions: []const struct {
                handle: []const u8,
                name: []const u8,
                kind: []const u8,
                shape: []const u8,
                parent: ?[]const u8,
                phase: []const u8,
                time: f64,
                loops: ?u32,
                value: ?[]const f64,
                node: ?[]const u8,
                target: ?[]const u8,
            },
        },
    };
    const parsed = try std.json.parseFromSlice(Listing, t.allocator, w.buffered(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try t.expect(!parsed.value.truncated);
    const b = parsed.value.banks[0];
    try t.expectEqualStrings("ui", b.name);
    try t.expect(b.names and !b.truncated);
    try t.expectEqual(@as(usize, 5), b.motions.len);
    const s = b.motions[0];
    try t.expectEqualStrings("slide", s.name);
    try t.expectEqualStrings("tween", s.shape);
    try t.expectEqualStrings("running", s.phase);
    try t.expectEqual(@as(f64, 0.25), s.time);
    try t.expectEqual(@as(f64, 12.5), s.value.?[0]);
    try t.expectEqualStrings("Main/Box", s.node.?);
    try t.expectEqualStrings("x", s.target.?);
    try t.expectEqualStrings("sequence", b.motions[1].shape);
    try t.expectEqual(@as(?u32, null), b.motions[1].loops);
    try t.expectEqual(@as(?[]const f64, null), b.motions[1].value);
    try t.expectEqualStrings("kick", b.motions[2].name);
    try t.expectEqualStrings(b.motions[1].handle, b.motions[2].parent.?);
    try t.expectEqual(@as(usize, 2), b.motions[2].value.?.len);
    try t.expectEqual(@as(?[]const u8, null), b.motions[2].node);
    try t.expectEqualStrings("i64", b.motions[3].kind);
    try t.expectEqual(@as(f64, @floatFromInt(bank.get(i64, wide).?)), b.motions[3].value.?[0]);
    // An int reads rounded, as the game gets it: 255 * 0.25 = 63.75.
    try t.expectEqualStrings("int", b.motions[4].kind);
    try t.expectEqual(@as(f64, 64), b.motions[4].value.?[0]);
    try t.expectEqualStrings("alpha", b.motions[4].target.?);

    // A reply too small for every motion stops early and says so, and one too small for a bank lists none.
    var small_buf: [json_headroom + 200]u8 = undefined;
    var small: Writer = .fixed(&small_buf);
    try writeJson(banks.slice(), &screens, &small);
    try t.expect(std.mem.indexOf(u8, small.buffered(), "\"truncated\":true") != null);
    var tiny_buf: [json_headroom - 1]u8 = undefined;
    var tiny: Writer = .fixed(&tiny_buf);
    try writeJson(banks.slice(), &screens, &tiny);
    try t.expectEqualStrings("{\"banks\":[],\"truncated\":true}", tiny.buffered());

    var slots: [8]game_window.Slot = undefined;
    var rows: Rows = .{ .slots = &slots };
    fillRows(banks.slice(), &screens, &rows);
    try t.expectEqual(@as(usize, 6), rows.len);
    try t.expect(std.mem.startsWith(u8, slots[0].line(), "ui: 5 of 8 slots"));
    try t.expect(std.mem.indexOf(u8, slots[1].line(), "slide tween f32 running 0.25/1.00s = 12.5 > Main/Box.x") != null);
    try t.expect(std.mem.indexOf(u8, slots[2].line(), "intro sequence running") != null);
    // The item sits under its sequence, indented.
    try t.expect(std.mem.startsWith(u8, slots[3].line(), "  "));
    try t.expect(std.mem.indexOf(u8, slots[3].line(), "kick punch vec2") != null);
    try t.expect(std.mem.indexOf(u8, slots[4].line(), "- tween i64") != null);
    try t.expect(std.mem.indexOf(u8, slots[5].line(), "fade tween int running 0.25/1.00s = 64 > Main/Box.alpha") != null);

    // A full window counts the rest without reading it: the header and two motions shown, three slots counted.
    var few: [3]game_window.Slot = undefined;
    var short: Rows = .{ .slots = &few };
    fillRows(banks.slice(), &screens, &short);
    try t.expectEqual(@as(usize, 3), short.len);
    try t.expectEqual(@as(usize, 3), short.dropped);
    try t.expectError(error.MotionBankNameTooLong, banks.add("a name much longer than thirty-two bytes", &bank));
}
