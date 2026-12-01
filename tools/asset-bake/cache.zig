//! The incremental cache: content keys, baked-asset objects and the run state.
//!
//! An asset's key is a 128-bit hash of everything its bake depends on: the baker version, the kind, its effective
//! import settings, its project path and the path and bytes of every input file. A baked asset is stored as one object
//! file named by the key (`objects/<key>.gkobj`); an object that exists and is intact is never baked again.
//! `state.txt` records the aggregate key of the last complete run and the packs and files it wrote, so a run that
//! changes nothing is recognised without opening a single object.

const std = @import("std");
const assets = @import("gk_assets");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const XxHash3 = std.hash.XxHash3;

/// Bump when any bake's output for the same inputs changes, or the object or state layout does.
pub const baker_version: u32 = 1;

pub const Key = [2]u64;

pub fn keyHex(k: Key) [32]u8 {
    var out: [32]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "{x:0>16}{x:0>16}", .{ k[0], k[1] }) catch unreachable;
    return out;
}

/// Two independently seeded xxHash3-64 streams.
pub const Hasher = struct {
    a: XxHash3 = .init(0),
    b: XxHash3 = .init(0x9E3779B97F4A7C15),

    pub fn bytes(h: *Hasher, data: []const u8) void {
        h.a.update(data);
        h.b.update(data);
    }

    /// Length-prefixed, so adjacent fields cannot run together.
    pub fn framed(h: *Hasher, data: []const u8) void {
        h.int(u64, data.len);
        h.bytes(data);
    }

    pub fn int(h: *Hasher, comptime T: type, v: T) void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, v, .little);
        h.bytes(&buf);
    }

    pub fn key(h: *Hasher, k: Key) void {
        h.int(u64, k[0]);
        h.int(u64, k[1]);
    }

    pub fn final(h: *Hasher) Key {
        return .{ h.a.final(), h.b.final() };
    }
};

/// Hashes a whole file's bytes (framed with its length).
pub fn hashFile(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8, h: *Hasher) !void {
    const data = try dir.readFileAlloc(io, path, gpa, .limited(1 << 31));
    defer gpa.free(data);
    h.framed(data);
}

pub const ObjEntry = struct { id: assets.Id, kind: assets.Kind, flags: u8, payload: []const u8 };
pub const ObjGen = struct { name: []const u8, bytes: []const u8 };

/// The product of baking one asset: pack entries, generated Zig sources and the diagnostics text to replay.
pub const Object = struct {
    entries: []const ObjEntry = &.{},
    gens: []const ObjGen = &.{},
    notes: []const u8 = "",
    /// Absolute paths of files the bake read besides the asset's own inputs (a UI bundle's palette, textures...).
    /// Not part of the stored object: the runner records them in `deps/` and folds their contents into the key.
    deps: []const []const u8 = &.{},
    /// The subset of `deps` the tool probed and found absent (it fell back to something else): a file still absent
    /// after the bake was not edited during it. Not stored either.
    missing: []const []const u8 = &.{},
};

const object_magic = "GKOB".*;
const object_version: u32 = 1;

pub fn encodeObject(a: Allocator, o: Object) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, &object_magic);
    try appendInt(a, &out, u32, object_version);
    try appendInt(a, &out, u32, @intCast(o.entries.len));
    try appendInt(a, &out, u32, @intCast(o.gens.len));
    try appendInt(a, &out, u32, @intCast(o.notes.len));
    for (o.entries) |e| {
        try appendInt(a, &out, u64, e.id);
        try appendInt(a, &out, u64, e.payload.len);
        try out.append(a, @intFromEnum(e.kind));
        try out.append(a, e.flags);
    }
    for (o.gens) |g| {
        try appendInt(a, &out, u32, @intCast(g.name.len));
        try appendInt(a, &out, u64, g.bytes.len);
    }
    try out.appendSlice(a, o.notes);
    for (o.entries) |e| try out.appendSlice(a, e.payload);
    for (o.gens) |g| {
        try out.appendSlice(a, g.name);
        try out.appendSlice(a, g.bytes);
    }
    try appendInt(a, &out, u64, XxHash3.hash(0, out.items));
    return out.items;
}

fn appendInt(a: Allocator, out: *std.ArrayList(u8), comptime T: type, v: T) Allocator.Error!void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, v, .little);
    try out.appendSlice(a, &buf);
}

const Cursor = struct {
    data: []const u8,
    pos: usize = 0,

    fn take(c: *Cursor, n: u64) ?[]const u8 {
        if (n > c.data.len - c.pos) return null;
        const s = c.data[c.pos..][0..@intCast(n)];
        c.pos += @intCast(n);
        return s;
    }

    fn int(c: *Cursor, comptime T: type) ?T {
        const s = c.take(@sizeOf(T)) orelse return null;
        return std.mem.readInt(T, s[0..@sizeOf(T)], .little);
    }
};

/// Null for a missing-structure or corrupt object (the caller rebakes). Slices point into `data`.
pub fn decodeObject(a: Allocator, data: []const u8) Allocator.Error!?Object {
    if (data.len < 8 + 16 + 8) return null;
    const body = data[0 .. data.len - 8];
    if (std.mem.readInt(u64, data[data.len - 8 ..][0..8], .little) != XxHash3.hash(0, body)) return null;
    var c: Cursor = .{ .data = body };
    if (!std.mem.eql(u8, c.take(4) orelse return null, &object_magic)) return null;
    if ((c.int(u32) orelse return null) != object_version) return null;
    const n_entries = c.int(u32) orelse return null;
    const n_gens = c.int(u32) orelse return null;
    const notes_len = c.int(u32) orelse return null;
    if (n_entries > body.len or n_gens > body.len) return null;
    const entries = try a.alloc(ObjEntry, n_entries);
    const sizes = try a.alloc(u64, n_entries);
    for (entries, sizes) |*e, *size| {
        e.id = c.int(u64) orelse return null;
        size.* = c.int(u64) orelse return null;
        const kind = std.enums.fromInt(assets.Kind, c.int(u8) orelse return null) orelse return null;
        e.kind = kind;
        e.flags = c.int(u8) orelse return null;
    }
    const gens = try a.alloc(ObjGen, n_gens);
    const gen_sizes = try a.alloc([2]u64, n_gens);
    for (gen_sizes) |*gs| {
        gs[0] = c.int(u32) orelse return null;
        gs[1] = c.int(u64) orelse return null;
    }
    const notes = c.take(notes_len) orelse return null;
    for (entries, sizes) |*e, size| e.payload = c.take(size) orelse return null;
    for (gens, gen_sizes) |*g, gs| {
        g.name = c.take(gs[0]) orelse return null;
        g.bytes = c.take(gs[1]) orelse return null;
    }
    if (c.pos != body.len) return null;
    return .{ .entries = entries, .gens = gens, .notes = notes };
}

pub fn objectPath(a: Allocator, k: Key) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "objects/{s}.gkobj", .{keyHex(k)});
}

pub fn depsPath(a: Allocator, base: Key) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "deps/{s}.txt", .{keyHex(base)});
}

/// The dependency record of an asset: its extra input files, sorted and without duplicates, one path per line.
pub fn encodeDeps(a: Allocator, files: []const []const u8) Allocator.Error![]const u8 {
    const list = try normalizeDeps(a, files);
    var out: std.ArrayList(u8) = .empty;
    for (list) |f| {
        try out.appendSlice(a, f);
        try out.append(a, '\n');
    }
    return out.items;
}

pub fn decodeDeps(a: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, "\r");
        if (t.len != 0) try lines.append(a, t);
    }
    return normalizeDeps(a, lines.items);
}

/// A tool's `--depfile`: one path per line; a line `?PATH` names a file the tool probed and found absent (a font it
/// replaced with a bundled copy), still a dependency, since its later creation changes the result.
pub const Depfile = struct { files: []const []const u8, missing: []const []const u8 };

pub fn parseDepfile(a: Allocator, text: []const u8) Allocator.Error!Depfile {
    var files: std.ArrayList([]const u8) = .empty;
    var missing: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, "\r");
        if (t.len == 0) continue;
        if (t[0] == '?') {
            if (t.len == 1) continue;
            try missing.append(a, t[1..]);
            try files.append(a, t[1..]);
        } else try files.append(a, t);
    }
    return .{ .files = try normalizeDeps(a, files.items), .missing = try normalizeDeps(a, missing.items) };
}

pub fn normalizeDeps(a: Allocator, files: []const []const u8) Allocator.Error![]const []const u8 {
    const sorted = try a.dupe([]const u8, files);
    std.mem.sort([]const u8, sorted, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    var n: usize = 0;
    for (sorted) |f| {
        if (n > 0 and std.mem.eql(u8, sorted[n - 1], f)) continue;
        sorted[n] = f;
        n += 1;
    }
    return sorted[0..n];
}

/// What the last complete run wrote. Text, one record per line, so it diffs and survives format drift: a state that
/// does not parse is the same as no state.
pub const State = struct {
    aggregate: Key,
    /// name, key, size
    files: []const FileRecord,

    pub const FileRecord = struct { name: []const u8, key: Key, size: u64 };

    pub fn encode(s: State, a: Allocator) Allocator.Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        const w = &out.writer;
        w.print("gk-asset-bake-state {d}\naggregate {s}\n", .{ baker_version, keyHex(s.aggregate) }) catch return error.OutOfMemory;
        for (s.files) |f| w.print("file {s} {d} {s}\n", .{ keyHex(f.key), f.size, f.name }) catch return error.OutOfMemory;
        return out.written();
    }

    pub fn decode(a: Allocator, text: []const u8) Allocator.Error!?State {
        var lines = std.mem.splitScalar(u8, text, '\n');
        var header_buf: [64]u8 = undefined;
        const header = std.fmt.bufPrint(&header_buf, "gk-asset-bake-state {d}", .{baker_version}) catch unreachable;
        if (!std.mem.eql(u8, lines.next() orelse return null, header)) return null;
        const agg_line = lines.next() orelse return null;
        if (!std.mem.startsWith(u8, agg_line, "aggregate ")) return null;
        const aggregate = parseKey(agg_line["aggregate ".len..]) orelse return null;
        var files: std.ArrayList(FileRecord) = .empty;
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            if (!std.mem.startsWith(u8, line, "file ")) return null;
            var parts = std.mem.splitScalar(u8, line["file ".len..], ' ');
            const key = parseKey(parts.next() orelse return null) orelse return null;
            const size = std.fmt.parseInt(u64, parts.next() orelse return null, 10) catch return null;
            const name = parts.rest();
            if (name.len == 0) return null;
            try files.append(a, .{ .name = name, .key = key, .size = size });
        }
        return .{ .aggregate = aggregate, .files = files.items };
    }
};

pub fn parseKey(hex: []const u8) ?Key {
    if (hex.len != 32) return null;
    return .{
        std.fmt.parseInt(u64, hex[0..16], 16) catch return null,
        std.fmt.parseInt(u64, hex[16..32], 16) catch return null,
    };
}

test "object round trip and corruption" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o: Object = .{
        .entries = &.{ .{ .id = 5, .kind = .texture, .flags = 1, .payload = "abc" }, .{ .id = 9, .kind = .raw, .flags = 0, .payload = "" } },
        .gens = &.{.{ .name = "gen/x.zig", .bytes = "pub const x = 1;" }},
        .notes = "warning: hi\n",
    };
    const bytes = try encodeObject(a, o);
    const back = (try decodeObject(a, bytes)).?;
    try std.testing.expectEqual(@as(usize, 2), back.entries.len);
    try std.testing.expectEqualStrings("abc", back.entries[0].payload);
    try std.testing.expectEqual(assets.Kind.raw, back.entries[1].kind);
    try std.testing.expectEqualStrings("gen/x.zig", back.gens[0].name);
    try std.testing.expectEqualStrings("warning: hi\n", back.notes);
    for (0..bytes.len) |i| try std.testing.expect(try decodeObject(a, bytes[0..i]) == null);
    const bad = try a.dupe(u8, bytes);
    bad[20] ^= 1;
    try std.testing.expect(try decodeObject(a, bad) == null);
}

test "a depfile marks probed absent files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const d = try parseDepfile(arena.allocator(), "/b/font.ttf\r\n?/a/gone.ttf\n\n/b/font.ttf\n?\n");
    try std.testing.expectEqual(@as(usize, 2), d.files.len);
    try std.testing.expectEqualStrings("/a/gone.ttf", d.files[0]);
    try std.testing.expectEqualStrings("/b/font.ttf", d.files[1]);
    try std.testing.expectEqual(@as(usize, 1), d.missing.len);
    try std.testing.expectEqualStrings("/a/gone.ttf", d.missing[0]);
}

test "state round trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s: State = .{ .aggregate = .{ 1, 2 }, .files = &.{.{ .name = "boot.gkpack", .key = .{ 3, 4 }, .size = 99 }} };
    const text = try s.encode(a);
    const back = (try State.decode(a, text)).?;
    try std.testing.expectEqual(s.aggregate, back.aggregate);
    try std.testing.expectEqualStrings("boot.gkpack", back.files[0].name);
    try std.testing.expectEqual(@as(u64, 99), back.files[0].size);
    try std.testing.expect(try State.decode(a, "garbage") == null);
}

test "hasher separates framed fields" {
    var h1: Hasher = .{};
    h1.framed("ab");
    h1.framed("c");
    var h2: Hasher = .{};
    h2.framed("a");
    h2.framed("bc");
    try std.testing.expect(!std.meta.eql(h1.final(), h2.final()));
}

test "dependency records are sorted and deduplicated" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try encodeDeps(a, &.{ "/b", "/a", "/b" });
    try std.testing.expectEqualStrings("/a\n/b\n", text);
    const back = try decodeDeps(a, "/b\n\n/a\r\n/a\n");
    try std.testing.expectEqual(@as(usize, 2), back.len);
    try std.testing.expectEqualStrings("/a", back[0]);
}
