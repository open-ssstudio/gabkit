//! The dev tools' structured log: a fixed ring of entries (time, severity, category, text) and a small cross-thread
//! inbox. Nothing here allocates. The console drawer and the agent's `log` command read the same ring.
const std = @import("std");
const wire = @import("../agent/wire.zig");
const protocol = @import("../agent/protocol.zig");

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
    /// Numbers the entry from 1, in creation order, and a `clear` never restarts the numbering. A collapsed repeat keeps its
    /// number (its `count` and `time_ms` change), so an `after` cursor does not see a repeat of a line it already read.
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
    /// Entries created so far, never reset: it is the sequence of the newest entry, which is `entries[(total - 1) % capacity]`.
    total: u64 = 0,
    /// The value of `total` at the last `clear`; only entries numbered above it are shown.
    first: u64 = 0,
    /// Lines written per severity, repeats included, since the last `clear`.
    seen: [3]u64 = @splat(0),
    /// Changes whenever anything is written or cleared, so a view can tell it is stale.
    revision: u64 = 0,
    clock: ?*const fn () u64 = null,

    pub fn now(r: *const Ring) u64 {
        return if (r.clock) |read| read() else 0;
    }

    pub fn len(r: *const Ring) usize {
        return @intCast(@min(r.total - r.first, capacity));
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
        const kept = wire.trimUtf8(line[0..@min(line.len, text_bytes)]);
        r.seen[@intFromEnum(severity)] += 1;
        r.revision +%= 1;
        if (r.total != r.first) {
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

    /// Empties the view. The sequence goes on from where it was, so a client polling with `after` still sees new lines.
    pub fn clear(r: *Ring) void {
        r.first = r.total;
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

    /// `{"total":N,"seen":{...},"entries":[...]}` with the newest `limit` matching entries, oldest first, whose sequence is
    /// above `after`; `total` is the sequence of the newest entry ever, so it survives a `clear`. Stops early when the writer
    /// has no room for another entry's worst case, and says so with `"truncated":true`.
    pub fn writeJson(r: *const Ring, f: Filter, after: u64, limit: usize, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var picked: usize = 0;
        var first: usize = 0;
        // Walk from the newest; the entries the limit keeps are the last `limit` matches.
        if (limit != 0) for (0..r.len()) |i| {
            const e = r.newest(i).?;
            if (e.sequence <= after) break;
            if (!f.matches(e)) continue;
            picked += 1;
            first = i;
            if (picked == limit) break;
        };
        try w.print("{{\"total\":{d},\"seen\":{{\"info\":{d},\"warn\":{d},\"error\":{d}}},\"entries\":[", .{ r.total, r.seen[0], r.seen[1], r.seen[2] });
        var written: usize = 0;
        var i: usize = if (picked == 0) 0 else first + 1;
        while (i > 0) {
            i -= 1;
            const e = r.newest(i) orelse continue;
            if (e.sequence <= after or !f.matches(e)) continue;
            if (w.buffer.len - w.end < entry_reserve) break;
            if (written != 0) try w.writeAll(",");
            try w.print("{{\"seq\":{d},\"t\":{d},\"severity\":\"{s}\",\"category\":\"{s}\",\"count\":{d},\"text\":{f}}}", .{
                e.sequence, e.time_ms, e.severity.label(), @tagName(e.category), e.count, protocol.Json{ .s = e.text() },
            });
            written += 1;
        }
        try w.print("],\"truncated\":{s}}}", .{if (written < picked) "true" else "false"});
    }
};

/// The most one entry can take in a reply: every text byte escaped as `\u00XX`, plus the fixed fields.
const entry_reserve = 6 * text_bytes + 160;

/// Lines from any thread (`std.log`, a worker) wait here until the host thread moves them into the ring.
///
/// The lock is a spin lock on purpose: every critical section is bounded and tiny (one slot copied in or out, no
/// allocation, no syscall, no callback), so a contender waits for well under a microsecond and a blocking mutex would
/// cost more than it saves. `drain` takes the lock once per slot rather than for the whole batch, so a logging thread
/// never waits for the host thread to fill the ring.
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
        const kept = wire.trimUtf8(text[0..@min(text.len, text_bytes)]);
        const slot = &b.slots[(b.head + b.count) % inbox_capacity];
        slot.* = .{ .time_ms = time_ms, .severity = severity, .category = category, .len = @intCast(kept.len) };
        @memcpy(slot.bytes[0..kept.len], kept);
        b.count += 1;
    }

    /// Moves what was waiting on entry into `ring`; lines pushed meanwhile wait for the next call, so a producer that
    /// never stops cannot keep the host thread here. Host thread only.
    pub fn drain(b: *Inbox, ring: *Ring) void {
        var local: Slot = undefined;
        var left = b.pending();
        while (left != 0 and b.pop(&local)) : (left -= 1) ring.pushAt(local.time_ms, local.severity, local.category, local.bytes[0..local.len]);
        const dropped = b.takeDropped();
        if (dropped != 0) {
            var buffer: [48]u8 = undefined;
            ring.push(.warn, .engine, std.fmt.bufPrint(&buffer, "{d} log lines dropped", .{dropped}) catch "log lines dropped");
        }
    }

    fn pending(b: *Inbox) usize {
        while (!b.lock.tryLock()) std.atomic.spinLoopHint();
        defer b.lock.unlock();
        return b.count;
    }

    fn pop(b: *Inbox, out: *Slot) bool {
        while (!b.lock.tryLock()) std.atomic.spinLoopHint();
        defer b.lock.unlock();
        if (b.count == 0) return false;
        out.* = b.slots[b.head];
        b.head = (b.head + 1) % inbox_capacity;
        b.count -= 1;
        return true;
    }

    fn takeDropped(b: *Inbox) usize {
        while (!b.lock.tryLock()) std.atomic.spinLoopHint();
        defer b.lock.unlock();
        defer b.dropped = 0;
        return b.dropped;
    }
};

test "devtools log times format as minutes, seconds and milliseconds" {
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("00:00.000", formatTime(&buffer, 0));
    try std.testing.expectEqualStrings("01:02.345", formatTime(&buffer, 62_345));
    try std.testing.expectEqualStrings("00:01.000", formatTime(&buffer, 6_000_000 + 1000));
}

test "devtools log the ring keeps the newest entries and collapses identical repeats" {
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

test "devtools log the ring overwrites its oldest entry at capacity and never moves the rest" {
    var ring: Ring = .{};
    var buffer: [24]u8 = undefined;
    for (0..capacity + 10) |i| ring.push(.info, .game, std.fmt.bufPrint(&buffer, "line {d}", .{i}) catch unreachable);
    try std.testing.expectEqual(@as(usize, capacity), ring.len());
    try std.testing.expectEqualStrings("line 265", ring.newest(0).?.text());
    try std.testing.expectEqualStrings("line 10", ring.newest(capacity - 1).?.text());
    try std.testing.expect(ring.newest(capacity) == null);
    try std.testing.expectEqual(@as(u64, capacity + 10), ring.newest(0).?.sequence);
}

test "devtools log filters combine severity, category and search" {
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

test "devtools log multi-line text becomes one entry per line and long lines keep valid utf8" {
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

test "devtools log json reply honours filters, the sequence cursor and the limit" {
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

test "devtools log the inbox moves lines from another thread into the ring and counts overflow" {
    var inbox: Inbox = .{};
    var ring: Ring = .{};
    for (0..inbox_capacity + 3) |_| inbox.push(1, .warn, .engine, "from a worker");
    inbox.drain(&ring);
    try std.testing.expectEqual(@as(u64, inbox_capacity), ring.newest(1).?.count);
    try std.testing.expectEqualStrings("3 log lines dropped", ring.newest(0).?.text());
    try std.testing.expectEqual(@as(usize, 0), inbox.count);
}

test "devtools log text is always a JSON string, even when a cut or bad bytes would break it" {
    var ring: Ring = .{};
    var key: [text_bytes + 1]u8 = undefined;
    @memset(key[0..191], 'k');
    @memcpy(key[191..], "é");
    ring.push(.warn, .cmd, &key);
    ring.push(.info, .cmd, "bad \xff\xfe bytes \x01");
    var bytes: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&bytes);
    try ring.writeJson(.{}, 0, 10, &w);
    const parsed = try std.json.parseFromSlice(struct { total: u64, entries: []const struct { text: []const u8 }, truncated: bool }, std.testing.allocator, w.buffered(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.entries.len);
    try std.testing.expectEqual(@as(usize, 191), parsed.value.entries[0].text.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(parsed.value.entries[1].text));
}

test "devtools log inbox never stores half a character" {
    var inbox: Inbox = .{};
    var ring: Ring = .{};
    var key: [text_bytes + 1]u8 = undefined;
    @memset(key[0..191], 'k');
    @memcpy(key[191..], "é");
    inbox.push(1, .info, .game, &key);
    inbox.drain(&ring);
    try std.testing.expectEqual(@as(usize, 191), ring.newest(0).?.text().len);
}

test "devtools log a nearly full reply truncates instead of failing" {
    var ring: Ring = .{};
    var line: [text_bytes]u8 = undefined;
    @memset(&line, 0x01); // Escapes to six bytes each: the worst case.
    for (0..20) |i| {
        line[0] = @intCast('a' + i);
        ring.push(.info, .game, &line);
    }
    var bytes: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&bytes);
    try ring.writeJson(.{}, 0, 100, &w);
    try std.testing.expect(std.mem.endsWith(u8, w.buffered(), "\"truncated\":true}"));
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    const entries = parsed.value.object.get("entries").?.array.items;
    try std.testing.expect(entries.len > 0 and entries.len < 20);
}

test "devtools log clear keeps the sequence so a polling client sees what follows" {
    var ring: Ring = .{};
    ring.push(.info, .game, "one");
    ring.push(.info, .game, "two");
    const seen = ring.newest(0).?.sequence;
    ring.clear();
    try std.testing.expectEqual(@as(usize, 0), ring.len());
    ring.push(.info, .game, "two"); // Not collapsed into the cleared entry.
    try std.testing.expectEqual(@as(usize, 1), ring.len());
    try std.testing.expectEqual(@as(u32, 1), ring.newest(0).?.count);
    try std.testing.expectEqual(seen + 1, ring.newest(0).?.sequence);
    var bytes: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&bytes);
    try ring.writeJson(.{}, seen, 10, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "\"seq\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "\"seq\":2") == null);
}

test "devtools log a limit of zero returns no entries" {
    var ring: Ring = .{};
    ring.push(.info, .game, "one");
    ring.push(.warn, .game, "two");
    var bytes: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&bytes);
    try ring.writeJson(.{}, 0, 0, &w);
    try std.testing.expectEqualStrings(
        "{\"total\":2,\"seen\":{\"info\":1,\"warn\":1,\"error\":0},\"entries\":[],\"truncated\":false}",
        w.buffered(),
    );
}
