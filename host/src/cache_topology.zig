//! CPU cache sizes (read once from sysfs on Linux and Android) and the named memory regions a game reports, so the
//! profiler can say which cache level a table fits in. Pure parsing is separate from the file reads, for tests.
const std = @import("std");
const builtin = @import("builtin");

pub const max_levels = 8;
pub const max_regions = 32;

pub const Kind = enum { data, instruction, unified };

pub const Level = struct {
    level: u8 = 0,
    kind: Kind = .unified,
    /// Bytes of one instance: private per core for L1, shared by a cluster or the die for the outer levels.
    size: u64 = 0,
    line: u32 = 0,
};

pub const Topology = struct {
    levels: [max_levels]Level = @splat(.{}),
    len: u8 = 0,

    pub fn add(t: *Topology, level: Level) void {
        if (t.len == max_levels) return;
        t.levels[t.len] = level;
        t.len += 1;
    }

    pub fn known(t: *const Topology) bool {
        return t.len != 0;
    }

    /// Data and unified levels, innermost first.
    pub fn dataLevels(t: *const Topology, out: *[max_levels]Level) []const Level {
        var n: usize = 0;
        for (t.levels[0..t.len]) |l| {
            if (l.kind == .instruction) continue;
            out[n] = l;
            n += 1;
        }
        std.mem.sort(Level, out[0..n], {}, byLevel);
        return out[0..n];
    }

    /// The smallest data or unified level that holds `bytes`, or null when none does or the sizes are unknown.
    pub fn fit(t: *const Topology, bytes: u64) ?Level {
        var storage: [max_levels]Level = undefined;
        for (t.dataLevels(&storage)) |l| if (l.size >= bytes and l.size != 0) return l;
        return null;
    }

    /// The largest data or unified level that `bytes` does not fit in, if any.
    pub fn exceeds(t: *const Topology, bytes: u64) ?Level {
        var storage: [max_levels]Level = undefined;
        var result: ?Level = null;
        for (t.dataLevels(&storage)) |l| if (l.size < bytes) {
            result = l;
        };
        return result;
    }

    pub fn lineSize(t: *const Topology) u32 {
        for (t.levels[0..t.len]) |l| if (l.line != 0) return l.line;
        return 0;
    }

    fn byLevel(_: void, a: Level, b: Level) bool {
        return a.level < b.level;
    }
};

/// "48K", "2048K", "24M", "1G" or plain bytes, with an optional trailing newline.
pub fn parseSize(text: []const u8) ?u64 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len == 0) return null;
    const unit: u64 = switch (t[t.len - 1]) {
        'K', 'k' => 1 << 10,
        'M', 'm' => 1 << 20,
        'G', 'g' => 1 << 30,
        else => 1,
    };
    const digits = if (unit == 1) t else t[0 .. t.len - 1];
    const n = std.fmt.parseUnsigned(u64, digits, 10) catch return null;
    return std.math.mul(u64, n, unit) catch null;
}

pub fn parseKind(text: []const u8) ?Kind {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(t, "Data")) return .data;
    if (std.ascii.eqlIgnoreCase(t, "Instruction")) return .instruction;
    if (std.ascii.eqlIgnoreCase(t, "Unified")) return .unified;
    return null;
}

pub fn parseNumber(comptime T: type, text: []const u8) ?T {
    return std.fmt.parseUnsigned(T, std.mem.trim(u8, text, " \t\r\n"), 10) catch null;
}

/// One sysfs `index*` directory's four files; null when the level or size is missing.
pub fn parseLevel(level: []const u8, kind: []const u8, size: []const u8, line: []const u8) ?Level {
    return .{
        .level = parseNumber(u8, level) orelse return null,
        .kind = parseKind(kind) orelse return null,
        .size = parseSize(size) orelse return null,
        .line = parseNumber(u32, line) orelse 0,
    };
}

pub fn readFile(path: []const u8, buf: []u8) ?[]const u8 {
    if (comptime builtin.os.tag != .linux) return null;
    var z: [160:0]u8 = undefined;
    if (path.len >= z.len) return null;
    @memcpy(z[0..path.len], path);
    z[path.len] = 0;
    const linux = std.os.linux;
    const rc = linux.open(&z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    const got = linux.read(fd, buf.ptr, buf.len);
    if (linux.errno(got) != .SUCCESS) return null;
    return buf[0..got];
}

/// Reads cpu0's caches. Hybrid CPUs share the L3 but not the L2, so this describes cpu0's core type.
pub fn load() Topology {
    var t: Topology = .{};
    if (comptime builtin.os.tag != .linux) return t;
    for (0..max_levels) |i| {
        var path: [96]u8 = undefined;
        var bufs: [4][64]u8 = undefined;
        var texts: [4][]const u8 = undefined;
        inline for (.{ "level", "type", "size", "coherency_line_size" }, 0..) |file, k| {
            const p = std.fmt.bufPrint(&path, "/sys/devices/system/cpu/cpu0/cache/index{d}/" ++ file, .{i}) catch return t;
            texts[k] = readFile(p, &bufs[k]) orelse if (k == 3) "" else return t;
        }
        if (parseLevel(texts[0], texts[1], texts[2], texts[3])) |l| t.add(l);
    }
    return t;
}

var load_state: u8 = 0; // 0 not read, 1 reading, 2 read
var cached: Topology = .{};

/// Read on first use, from any thread: a racing second caller waits for the first one's reading.
pub fn get() *const Topology {
    if (@atomicLoad(u8, &load_state, .acquire) != 2) {
        if (@cmpxchgStrong(u8, &load_state, 0, 1, .acquire, .monotonic) == null) {
            cached = load();
            @atomicStore(u8, &load_state, 2, .release);
        } else while (@atomicLoad(u8, &load_state, .acquire) != 2) std.atomic.spinLoopHint();
    }
    return &cached;
}

pub fn levelLabel(l: Level, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "L{d}", .{l.level}) catch "?";
}

/// "L3" for the smallest holding level, "RAM" past the last one, "?" when the topology is unknown.
pub fn fitLabel(t: *const Topology, bytes: u64, buf: []u8) []const u8 {
    if (!t.known()) return "?";
    return if (t.fit(bytes)) |l| levelLabel(l, buf) else "RAM";
}

pub const Region = struct { name: []const u8 = "", bytes: u64 = 0 };

/// Fixed table of named memory regions. `name` must outlive the process (a literal).
pub const Regions = struct {
    items: [max_regions]Region = @splat(.{}),
    len: usize = 0,

    /// Sets or updates the region by name. Returns false when the table is full and the name is new.
    pub fn set(r: *Regions, name: []const u8, bytes: u64) bool {
        for (r.items[0..r.len]) |*item| {
            if ((item.name.ptr == name.ptr and item.name.len == name.len) or std.mem.eql(u8, item.name, name)) {
                item.bytes = bytes;
                return true;
            }
        }
        if (r.len == max_regions) return false;
        r.items[r.len] = .{ .name = name, .bytes = bytes };
        r.len += 1;
        return true;
    }

    pub fn slice(r: *const Regions) []const Region {
        return r.items[0..r.len];
    }
};

test "sysfs sizes and kinds parse" {
    try std.testing.expectEqual(@as(?u64, 48 * 1024), parseSize("48K\n"));
    try std.testing.expectEqual(@as(?u64, 2048 * 1024), parseSize("2048K"));
    try std.testing.expectEqual(@as(?u64, 24 << 20), parseSize("24M"));
    try std.testing.expectEqual(@as(?u64, 64), parseSize("64"));
    try std.testing.expectEqual(@as(?u64, null), parseSize("K"));
    try std.testing.expectEqual(@as(?u64, null), parseSize(""));
    try std.testing.expectEqual(@as(?Kind, .data), parseKind("Data\n"));
    try std.testing.expectEqual(@as(?Kind, .unified), parseKind("Unified"));
    try std.testing.expectEqual(@as(?Kind, null), parseKind("Trace"));
}

test "an i5-13600KF cache listing from fixture strings" {
    var t: Topology = .{};
    const fixture = [_][4][]const u8{
        .{ "1\n", "Data\n", "48K\n", "64\n" },
        .{ "1\n", "Instruction\n", "32K\n", "64\n" },
        .{ "2\n", "Unified\n", "2048K\n", "64\n" },
        .{ "3\n", "Unified\n", "24576K\n", "64\n" },
    };
    for (fixture) |f| t.add(parseLevel(f[0], f[1], f[2], f[3]).?);
    try std.testing.expectEqual(@as(u8, 4), t.len);
    try std.testing.expectEqual(@as(u32, 64), t.lineSize());
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("L1", fitLabel(&t, 40 * 1024, &buf));
    try std.testing.expectEqualStrings("L2", fitLabel(&t, 2 << 20, &buf));
    // 2.4 MB is past the 2 MB L2 and inside the L3.
    const units: u64 = 2_400_000 + (1 << 20);
    try std.testing.expectEqualStrings("L3", fitLabel(&t, units, &buf));
    try std.testing.expectEqual(@as(u8, 2), t.exceeds(units).?.level);
    try std.testing.expectEqualStrings("RAM", fitLabel(&t, 30 << 20, &buf));
    const empty: Topology = .{};
    try std.testing.expectEqualStrings("?", fitLabel(&empty, 1, &buf));
    try std.testing.expectEqual(@as(?Level, null), parseLevel("1", "Data", "", "64"));
}

test "regions update by name and stay bounded" {
    var r: Regions = .{};
    try std.testing.expect(r.set("units", 10));
    try std.testing.expect(r.set("units", 20));
    try std.testing.expectEqual(@as(usize, 1), r.slice().len);
    try std.testing.expectEqual(@as(u64, 20), r.slice()[0].bytes);
    var names: [max_regions][3]u8 = undefined;
    for (&names, 0..) |*n, i| n.* = .{ 'a', @intCast('a' + i / 26), @intCast('a' + i % 26) };
    for (names[1..]) |*n| try std.testing.expect(r.set(n[0..], 1));
    try std.testing.expect(!r.set("overflow", 1));
    try std.testing.expectEqual(@as(usize, max_regions), r.slice().len);
}

test "this machine's topology loads on Linux" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const t = load();
    if (!t.known()) return error.SkipZigTest;
    try std.testing.expect(t.levels[0].size > 0);
}
