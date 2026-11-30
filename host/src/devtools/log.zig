//! The dev tools' structured log: a fixed ring of entries (time, severity, category, text) and a small cross-thread
//! inbox. Nothing here allocates. The console drawer and the agent's `log` command read the same ring.
const std = @import("std");

pub const text_bytes = 192;
pub const capacity = 256;
pub const inbox_capacity = 64;

pub const Severity = enum(u8) {
    info,
    warn,
    @"error",

    pub fn label(s: Severity) []const u8 {
        return switch (s) {
            .info => "info",
            .warn => "warn",
            .@"error" => "error",
        };
    }
};

pub const Category = enum(u8) {
    tune,
    cmd,
    agent,
    game,
    engine,
    build,

    pub const count = std.enums.values(Category).len;
};

pub const Entry = struct {
    /// Milliseconds on the ring's clock when the entry was last written (a collapsed repeat updates it).
    time_ms: u64 = 0,
    /// Numbers the entry from 1, in creation order. A collapsed repeat keeps the number.
    sequence: u64 = 0,
    count: u32 = 1,
    severity: Severity = .info,
    category: Category = .game,
    len: u8 = 0,
    bytes: [text_bytes]u8 = undefined,

    pub fn text(e: *const Entry) []const u8 {
        return e.bytes[0..e.len];
    }
};

pub const severity_all: u3 = 0b111;

/// `mm:ss.mmm` on the ring's clock; minutes wrap at 100.
pub fn formatTime(buffer: []u8, ms: u64) []const u8 {
    return std.fmt.bufPrint(buffer, "{d:0>2}:{d:0>2}.{d:0>3}", .{ (ms / 60_000) % 100, (ms / 1000) % 60, ms % 1000 }) catch "";
}

pub const Filter = struct {
    /// One bit per `Severity`.
    severities: u3 = severity_all,
    category: ?Category = null,
    /// A case-insensitive substring of the text or the category name; empty matches all.
    search: []const u8 = "",

    pub fn shows(f: Filter, severity: Severity) bool {
        return f.severities & (@as(u3, 1) << @intCast(@intFromEnum(severity))) != 0;
    }

    pub fn matches(f: Filter, e: *const Entry) bool {
        if (!f.shows(e.severity)) return false;
        if (f.category) |c| if (c != e.category) return false;
        if (f.search.len == 0) return true;
        return std.ascii.findIgnoreCase(e.text(), f.search) != null or
            std.ascii.findIgnoreCase(@tagName(e.category), f.search) != null;
    }
};

pub const Ring = struct {
    entries: [capacity]Entry = undefined,
    /// Entries created so far; the newest is `entries[(total - 1) % capacity]`.
    total: u64 = 0,
    /// Lines written per severity, repeats included, since the last `clear`.
    seen: [3]u64 = @splat(0),
    /// Changes whenever anything is written or cleared, so a view can tell it is stale.
    revision: u64 = 0,
    clock: ?*const fn () u64 = null,

    pub fn now(r: *const Ring) u64 {
        return if (r.clock) |read| read() else 0;
    }

    pub fn len(r: *const Ring) usize {
        return @intCast(@min(r.total, capacity));
    }

    /// Entry `i` counted from the newest.
    pub fn newest(r: *const Ring, i: usize) ?*const Entry {
        if (i >= r.len()) return null;
        return &r.entries[@intCast((r.total - 1 - i) % capacity)];
    }

    /// Writes text, one entry per line. An identical line (same severity, category and text) right after the newest
    /// entry raises its count instead of adding one.
    pub fn push(r: *Ring, severity: Severity, category: Category, text: []const u8) void {
        r.pushAt(r.now(), severity, category, text);
    }

    pub fn pushAt(r: *Ring, time_ms: u64, severity: Severity, category: Category, text: []const u8) void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |part| r.pushLine(time_ms, severity, category, std.mem.trimEnd(u8, part, "\r"));
    }

    fn pushLine(r: *Ring, time_ms: u64, severity: Severity, category: Category, line: []const u8) void {
        var n = @min(line.len, text_bytes);
        if (n < line.len) while (n != 0 and line[n] & 0xc0 == 0x80) {
            n -= 1;
        };
        const kept = line[0..n];
        r.seen[@intFromEnum(severity)] += 1;
        r.revision +%= 1;
        if (r.total != 0) {
            const last = &r.entries[@intCast((r.total - 1) % capacity)];
            if (last.severity == severity and last.category == category and std.mem.eql(u8, last.text(), kept)) {
                last.count +|= 1;
                last.time_ms = time_ms;
                return;
            }
        }
        const e = &r.entries[@intCast(r.total % capacity)];
        e.time_ms = time_ms;
        e.sequence = r.total + 1;
        e.count = 1;
        e.severity = severity;
        e.category = category;
        e.len = @intCast(kept.len);
        @memcpy(e.bytes[0..kept.len], kept);
        r.total += 1;
    }

    pub fn clear(r: *Ring) void {
        r.total = 0;
        r.seen = @splat(0);
        r.revision +%= 1;
    }

    /// Entries that pass the filter.
    pub fn countMatching(r: *const Ring, f: Filter) usize {
        var n: usize = 0;
        for (0..r.len()) |i| if (f.matches(r.newest(i).?)) {
            n += 1;
        };
        return n;
    }

    /// Fills `out` with the filtered entries from the newest, skipping the first `skip`. Returns how many it wrote.
    pub fn collect(r: *const Ring, f: Filter, skip: usize, out: []*const Entry) usize {
        var skipped: usize = 0;
        var n: usize = 0;
        for (0..r.len()) |i| {
            const e = r.newest(i).?;
            if (!f.matches(e)) continue;
            if (skipped < skip) {
                skipped += 1;
                continue;
            }
            if (n == out.len) break;
            out[n] = e;
            n += 1;
        }
        return n;
    }

    /// `{"total":N,"entries":[...]}` with the newest `limit` matching entries, oldest first, whose sequence is above
    /// `after`. Stops early when the writer has no room, and says so with `"truncated":true`.
    pub fn writeJson(r: *const Ring, f: Filter, after: u64, limit: usize, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var picked: usize = 0;
        var first: usize = r.len();
        // Walk from the newest; the entries the limit keeps are the last `limit` matches.
        for (0..r.len()) |i| {
            const e = r.newest(i).?;
            if (e.sequence <= after) break;
            if (!f.matches(e)) continue;
            if (picked == limit) break;
            picked += 1;
            first = i;
        }
        try w.print("{{\"total\":{d},\"seen\":{{\"info\":{d},\"warn\":{d},\"error\":{d}}},\"entries\":[", .{ r.total, r.seen[0], r.seen[1], r.seen[2] });
        var written: usize = 0;
        var i: usize = first + 1;
        while (i > 0) {
            i -= 1;
            const e = r.newest(i) orelse continue;
            if (e.sequence <= after or !f.matches(e)) continue;
            if (w.buffer.len - w.end < 2 * text_bytes + 160) break;
            if (written != 0) try w.writeAll(",");
            try w.print("{{\"seq\":{d},\"t\":{d},\"severity\":\"{s}\",\"category\":\"{s}\",\"count\":{d},\"text\":{f}}}", .{
                e.sequence, e.time_ms, e.severity.label(), @tagName(e.category), e.count, std.json.fmt(e.text(), .{}),
            });
            written += 1;
        }
        try w.print("],\"truncated\":{s}}}", .{if (written < picked) "true" else "false"});
    }
};

/// Lines from any thread (`std.log`, a worker) wait here until the host thread moves them into the ring.
pub const Inbox = struct {
    const Slot = struct {
        time_ms: u64 = 0,
        severity: Severity = .info,
        category: Category = .game,
        len: u8 = 0,
        bytes: [text_bytes]u8 = undefined,
    };
    lock: std.atomic.Mutex = .unlocked,
    slots: [inbox_capacity]Slot = undefined,
    head: usize = 0,
    count: usize = 0,
    dropped: usize = 0,

    /// Safe from any thread. A full inbox counts the line as dropped.
    pub fn push(b: *Inbox, time_ms: u64, severity: Severity, category: Category, text: []const u8) void {
        while (!b.lock.tryLock()) std.atomic.spinLoopHint();
        defer b.lock.unlock();
        if (b.count == inbox_capacity) {
            b.dropped += 1;
            return;
        }
        var n = @min(text.len, text_bytes);
        if (n < text.len) while (n != 0 and text[n] & 0xc0 == 0x80) {
            n -= 1;
        };
        const slot = &b.slots[(b.head + b.count) % inbox_capacity];
        slot.* = .{ .time_ms = time_ms, .severity = severity, .category = category, .len = @intCast(n) };
        @memcpy(slot.bytes[0..n], text[0..n]);
        b.count += 1;
    }

    /// Moves everything into `ring`. Host thread only.
    pub fn drain(b: *Inbox, ring: *Ring) void {
        while (!b.lock.tryLock()) std.atomic.spinLoopHint();
        defer b.lock.unlock();
        while (b.count != 0) {
            const slot = &b.slots[b.head];
            ring.pushAt(slot.time_ms, slot.severity, slot.category, slot.bytes[0..slot.len]);
            b.head = (b.head + 1) % inbox_capacity;
            b.count -= 1;
        }
        if (b.dropped != 0) {
            var buffer: [48]u8 = undefined;
            ring.push(.warn, .engine, std.fmt.bufPrint(&buffer, "{d} log lines dropped", .{b.dropped}) catch "log lines dropped");
            b.dropped = 0;
        }
    }
};

test "times format as minutes, seconds and milliseconds" {
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("00:00.000", formatTime(&buffer, 0));
    try std.testing.expectEqualStrings("01:02.345", formatTime(&buffer, 62_345));
    try std.testing.expectEqualStrings("00:01.000", formatTime(&buffer, 6_000_000 + 1000));
}

test "the ring keeps the newest entries and collapses identical repeats" {
    var ring: Ring = .{};
    ring.pushAt(5, .info, .cmd, "> set a 1");
    ring.pushAt(6, .info, .cmd, "> set a 1");
    ring.pushAt(7, .info, .cmd, "> set a 1");
    try std.testing.expectEqual(@as(usize, 1), ring.len());
    try std.testing.expectEqual(@as(u32, 3), ring.newest(0).?.count);
    try std.testing.expectEqual(@as(u64, 7), ring.newest(0).?.time_ms);
    ring.pushAt(8, .warn, .cmd, "> set a 1");
    ring.pushAt(9, .info, .tune, "> set a 1");
    try std.testing.expectEqual(@as(usize, 3), ring.len());
    try std.testing.expectEqual(@as(u64, 4), ring.seen[0]);
    try std.testing.expectEqual(@as(u64, 1), ring.seen[1]);
    try std.testing.expectEqual(@as(u64, 3), ring.newest(0).?.sequence);
}

test "the ring overwrites its oldest entry at capacity and never moves the rest" {
    var ring: Ring = .{};
    var buffer: [24]u8 = undefined;
    for (0..capacity + 10) |i| ring.push(.info, .game, std.fmt.bufPrint(&buffer, "line {d}", .{i}) catch unreachable);
    try std.testing.expectEqual(@as(usize, capacity), ring.len());
    try std.testing.expectEqualStrings("line 265", ring.newest(0).?.text());
    try std.testing.expectEqualStrings("line 10", ring.newest(capacity - 1).?.text());
    try std.testing.expect(ring.newest(capacity) == null);
    try std.testing.expectEqual(@as(u64, capacity + 10), ring.newest(0).?.sequence);
}

test "filters combine severity, category and search" {
    var ring: Ring = .{};
    ring.push(.info, .tune, "horde.speed = 1");
    ring.push(.warn, .engine, "texture atlas full");
    ring.push(.@"error", .cmd, "UnknownPath");
    ring.push(.@"error", .engine, "Atlas upload failed");
    try std.testing.expectEqual(@as(usize, 4), ring.countMatching(.{}));
    try std.testing.expectEqual(@as(usize, 2), ring.countMatching(.{ .severities = 0b100 }));
    try std.testing.expectEqual(@as(usize, 2), ring.countMatching(.{ .category = .engine }));
    try std.testing.expectEqual(@as(usize, 2), ring.countMatching(.{ .search = "ATLAS" }));
    try std.testing.expectEqual(@as(usize, 1), ring.countMatching(.{ .search = "atlas", .severities = 0b100 }));
    try std.testing.expectEqual(@as(usize, 1), ring.countMatching(.{ .search = "tune" }));
    var out: [2]*const Entry = undefined;
    try std.testing.expectEqual(@as(usize, 2), ring.collect(.{ .category = .engine }, 0, &out));
    try std.testing.expectEqualStrings("Atlas upload failed", out[0].text());
    try std.testing.expectEqual(@as(usize, 1), ring.collect(.{ .category = .engine }, 1, &out));
    try std.testing.expectEqualStrings("texture atlas full", out[0].text());
}

test "multi-line text becomes one entry per line and long lines keep valid utf8" {
    var ring: Ring = .{};
    ring.push(.info, .cmd, "a\nb\r\nc");
    try std.testing.expectEqual(@as(usize, 3), ring.len());
    try std.testing.expectEqualStrings("b", ring.newest(1).?.text());
    var long: [text_bytes + 1]u8 = undefined;
    @memset(long[0 .. text_bytes - 1], 'x');
    @memcpy(long[text_bytes - 1 ..], "é");
    ring.push(.info, .cmd, &long);
    try std.testing.expectEqual(@as(usize, text_bytes - 1), ring.newest(0).?.text().len);
}

test "json reply honours filters, the sequence cursor and the limit" {
    var ring: Ring = .{};
    for (0..5) |i| {
        var buffer: [8]u8 = undefined;
        ring.pushAt(i * 10, if (i % 2 == 0) .info else .warn, .game, std.fmt.bufPrint(&buffer, "m{d}", .{i}) catch unreachable);
    }
    var bytes: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&bytes);
    try ring.writeJson(.{ .severities = 0b010 }, 0, 10, &w);
    try std.testing.expectEqualStrings(
        "{\"total\":5,\"seen\":{\"info\":3,\"warn\":2,\"error\":0},\"entries\":[" ++
            "{\"seq\":2,\"t\":10,\"severity\":\"warn\",\"category\":\"game\",\"count\":1,\"text\":\"m1\"}," ++
            "{\"seq\":4,\"t\":30,\"severity\":\"warn\",\"category\":\"game\",\"count\":1,\"text\":\"m3\"}],\"truncated\":false}",
        w.buffered(),
    );
    w = .fixed(&bytes);
    try ring.writeJson(.{}, 3, 1, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "\"seq\":5") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "\"seq\":4") == null);
}

test "the inbox moves lines from another thread into the ring and counts overflow" {
    var inbox: Inbox = .{};
    var ring: Ring = .{};
    for (0..inbox_capacity + 3) |_| inbox.push(1, .warn, .engine, "from a worker");
    inbox.drain(&ring);
    try std.testing.expectEqual(@as(u64, inbox_capacity), ring.newest(1).?.count);
    try std.testing.expectEqualStrings("3 log lines dropped", ring.newest(0).?.text());
    try std.testing.expectEqual(@as(usize, 0), inbox.count);
}
