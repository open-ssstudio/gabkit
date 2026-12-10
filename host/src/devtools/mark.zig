//! A play-test mark: one folder holding what a tester wants to say about a moment. `Dev.mark` writes the pieces; this
//! module names the folder and writes the manifest that lists them.
const std = @import("std");

/// The folder every mark goes under, inside the capture directory (`--gk-out`, default `artifacts`).
pub const root = "playtest";
pub const manifest_file = "mark.json";
pub const tunables_file = "tunables.txt";
pub const state_file = "state.gkimg";
pub const shot_file = "shot.png";
/// The longest note a mark keeps.
pub const note_bytes = 512;
const slug_bytes = 32;
/// Room for `20261210-140322-<slug>-NN`.
pub const name_bytes = 15 + 1 + slug_bytes + 4;

pub const Utc = struct { year: i32, month: u8, day: u8, hour: u8, minute: u8, second: u8 };

/// Lowercase words of the note joined by `-`, at most 32 bytes; empty when the note has no letters or digits.
pub fn slug(buf: *[slug_bytes]u8, note: []const u8) []const u8 {
    var len: usize = 0;
    for (note) |c| {
        if (len == buf.len) break;
        if (std.ascii.isAlphanumeric(c)) {
            buf[len] = std.ascii.toLower(c);
            len += 1;
        } else if (len != 0 and buf[len - 1] != '-') {
            buf[len] = '-';
            len += 1;
        }
    }
    while (len != 0 and buf[len - 1] == '-') len -= 1;
    return buf[0..len];
}

/// `20261210-140322` or `20261210-140322-too-fast`: sorts by time, and says what the mark was about. `attempt` above 1 adds
/// `-2`, `-3` for a second mark in the same second.
pub fn folderName(buf: *[name_bytes]u8, now: Utc, note: []const u8, attempt: u8) []const u8 {
    var words: [slug_bytes]u8 = undefined;
    const about = slug(&words, note);
    var w: std.Io.Writer = .fixed(buf);
    w.print("{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{ @as(u32, @intCast(@max(now.year, 0))), now.month, now.day, now.hour, now.minute, now.second }) catch unreachable;
    if (about.len != 0) w.print("-{s}", .{about}) catch unreachable;
    if (attempt > 1) w.print("-{d}", .{attempt}) catch unreachable;
    return w.buffered();
}

pub const Manifest = struct {
    note: []const u8,
    time: Utc,
    /// The agent's frame counter when the mark was taken.
    frame: u64,
    /// A screenshot was requested; false when another one was already waiting for the frame.
    shot: bool,
    /// Null when the state was not saved; `state_error` says why.
    state: bool,
    state_error: ?[]const u8 = null,
    /// The tick the game was at (the history's cursor, which is the head while live), when the state was saved. A repro file
    /// opens at its oldest image: `replay` to this tick reaches the moment.
    tick: ?u64 = null,
    /// The history's log position of the cursor, which says which of the records that share the tick the moment is after
    /// (a bookmark jump reopens exactly there).
    offset: ?u64 = null,
    tunables_changed: usize,
};

pub fn writeManifest(w: *std.Io.Writer, m: Manifest) std.Io.Writer.Error!void {
    try w.writeAll("{\"note\":");
    try std.json.Stringify.value(m.note, .{}, w);
    try w.print(",\"time_utc\":\"{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z\",\"frame\":{d}", .{ @as(u32, @intCast(@max(m.time.year, 0))), m.time.month, m.time.day, m.time.hour, m.time.minute, m.time.second, m.frame });
    try w.writeAll(",\"tick\":");
    if (m.tick) |t| try w.print("{d}", .{t}) else try w.writeAll("null");
    if (m.offset) |o| try w.print(",\"offset\":{d}", .{o});
    try w.print(",\"shot\":{s},\"state\":{s}", .{ if (m.shot) "\"" ++ shot_file ++ "\"" else "null", if (m.state) "\"" ++ state_file ++ "\"" else "null" });
    if (m.state_error) |reason| {
        try w.writeAll(",\"state_error\":");
        try std.json.Stringify.value(reason, .{}, w);
    }
    try w.print(",\"tunables\":\"" ++ tunables_file ++ "\",\"tunables_changed\":{d}}}\n", .{m.tunables_changed});
}

test "devtools mark names the folder by time and note" {
    var buf: [name_bytes]u8 = undefined;
    const t: Utc = .{ .year = 2026, .month = 12, .day = 9, .hour = 7, .minute = 5, .second = 3 };
    try std.testing.expectEqualStrings("20261209-070503", folderName(&buf, t, "", 1));
    try std.testing.expectEqualStrings("20261209-070503-too-fast-here", folderName(&buf, t, "  Too fast, here!! ", 1));
    try std.testing.expectEqualStrings("20261209-070503-wave-3", folderName(&buf, t, "wave 3", 1));
    try std.testing.expectEqualStrings("20261209-070503-2", folderName(&buf, t, "?!", 2));
    const long: [80]u8 = @splat('b');
    try std.testing.expect(folderName(&buf, t, &long, 9).len <= name_bytes);
}

test "devtools mark manifest is one JSON line that escapes the note" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeManifest(&w, .{
        .note = "felt \"slow\"",
        .time = .{ .year = 2026, .month = 12, .day = 9, .hour = 7, .minute = 5, .second = 3 },
        .frame = 42,
        .shot = true,
        .state = false,
        .state_error = "NoHistory",
        .tunables_changed = 2,
    });
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    const o = parsed.value.object;
    try std.testing.expectEqualStrings("felt \"slow\"", o.get("note").?.string);
    try std.testing.expectEqualStrings("2026-12-09T07:05:03Z", o.get("time_utc").?.string);
    try std.testing.expect(o.get("state").? == .null);
    try std.testing.expect(o.get("tick").? == .null);
    try std.testing.expectEqualStrings("shot.png", o.get("shot").?.string);
    try std.testing.expectEqual(@as(i64, 2), o.get("tunables_changed").?.integer);
}
