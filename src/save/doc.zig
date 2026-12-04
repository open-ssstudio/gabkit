//! The save envelope held in memory: build and timestamp metadata plus every module's version and JSON data.
//! Modules this build does not know are preserved verbatim on rewrite.

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const migrate = @import("migrate.zig");

/// The envelope version `write` emits.
pub const schema_version: u32 = 1;

/// The newest envelope version `parse` reads: v2 adds a `mac` member (see `sign.zig`). `parse` does not check it; the
/// `Store` does, over the exact bytes it read.
pub const signed_schema_version: u32 = 2;

pub const Error = error{ CorruptData, VersionMismatch, OutOfMemory };

/// The deepest nesting of objects and arrays an envelope may hold, its own levels included (the envelope, `modules`,
/// the module, `data`: module data has 61 levels). Deeper input is `CorruptData`, checked before it is parsed, so
/// nothing that walks a document recursively (`migrate.cloneValue`, `write`) can run out of stack.
pub const max_depth = migrate.max_depth;

/// The envelope levels around a module's `data` (the envelope, `modules`, the module): data nests at most
/// `max_depth - data_outer` levels.
pub const data_outer = 3;

/// What putting a module can fail with: the text nests deeper than a module's data may (`CorruptData`), or memory.
pub const PutError = error{ CorruptData, OutOfMemory };

pub const Doc = @This();

arena: std.heap.ArenaAllocator,
build: []const u8 = "",
/// The `schemaVersion` the document was parsed from (1 for one built in memory).
source_version: u32 = 1,
/// Host-provided unix milliseconds of the last write.
written_at: i64 = 0,
entries: std.ArrayList(Entry) = .empty,

pub const Entry = struct {
    id: []const u8,
    version: u32,
    data: json.Value,
};

pub fn init(gpa: Allocator) Doc {
    return .{ .arena = .init(gpa) };
}

pub fn deinit(d: *Doc) void {
    d.arena.deinit();
    d.* = undefined;
}

fn mapJson(e: anyerror) Error {
    return if (e == error.OutOfMemory) error.OutOfMemory else error.CorruptData;
}

/// Whether the JSON text `bytes`, placed inside `outer` open levels, nests objects and arrays at most `max_depth` deep
/// in all. Brackets inside strings do not count; malformed text is left to the parser.
pub fn depthOk(bytes: []const u8, outer: usize) bool {
    var depth: usize = outer;
    var in_string = false;
    var escaped = false;
    for (bytes) |c| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') in_string = false;
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '{', '[' => {
                depth += 1;
                if (depth > max_depth) return false;
            },
            '}', ']' => depth -|= 1,
            else => {},
        }
    }
    return true;
}

/// Parse JSON text into `a` with the depth limit. Numbers stay text (`.number_string`): exact for every integer
/// width and float, and the typed `get` parses them at the field's type.
pub fn parseValue(a: Allocator, bytes: []const u8) Error!json.Value {
    return parseAt(a, bytes, 0);
}

fn parseAt(a: Allocator, bytes: []const u8, outer: usize) Error!json.Value {
    if (!depthOk(bytes, outer)) return error.CorruptData;
    return json.parseFromSliceLeaky(json.Value, a, bytes, .{ .parse_numbers = false }) catch |e| mapJson(e);
}

/// An integer member of the envelope, null when it is not one.
fn intOf(v: json.Value) ?i64 {
    return switch (v) {
        .integer => |i| i,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

/// `CorruptData` for malformed JSON or a wrong shape; `VersionMismatch` when the envelope is from a newer format.
/// Reads v1 and v2 alike, and ignores `mac`.
pub fn parse(gpa: Allocator, bytes: []const u8) Error!Doc {
    var d = init(gpa);
    errdefer d.deinit();
    const a = d.arena.allocator();

    const root = try parseValue(a, bytes);
    if (root != .object) return error.CorruptData;

    const sv = intOf(root.object.get("schemaVersion") orelse return error.CorruptData) orelse return error.CorruptData;
    if (sv < 1) return error.CorruptData;
    if (sv > signed_schema_version) return error.VersionMismatch;
    d.source_version = @intCast(sv);

    if (root.object.get("build")) |b| {
        if (b != .string) return error.CorruptData;
        d.build = b.string;
    }
    if (root.object.get("writtenAt")) |w| d.written_at = intOf(w) orelse return error.CorruptData;
    const mods = root.object.get("modules") orelse return error.CorruptData;
    if (mods != .object) return error.CorruptData;

    var it = mods.object.iterator();
    while (it.next()) |kv| {
        const m = kv.value_ptr.*;
        if (m != .object) return error.CorruptData;
        const ver = intOf(m.object.get("version") orelse return error.CorruptData) orelse return error.CorruptData;
        const version = std.math.cast(u32, ver) orelse return error.CorruptData;
        if (version < 1) return error.CorruptData;
        const data = m.object.get("data") orelse return error.CorruptData;
        try d.entries.append(a, .{ .id = kv.key_ptr.*, .version = version, .data = data });
    }
    return d;
}

/// Ok when `bytes` is a well-formed envelope of a supported format version (module data is not inspected).
pub fn validate(gpa: Allocator, bytes: []const u8) Error!void {
    var d = try parse(gpa, bytes);
    d.deinit();
}

pub fn setMeta(d: *Doc, build: []const u8, written_at: i64) Allocator.Error!void {
    d.build = try d.arena.allocator().dupe(u8, build);
    d.written_at = written_at;
}

pub fn find(d: *Doc, id: []const u8) ?*Entry {
    for (d.entries.items) |*e| if (std.mem.eql(u8, e.id, id)) return e;
    return null;
}

pub fn remove(d: *Doc, id: []const u8) bool {
    for (d.entries.items, 0..) |e, i| {
        if (std.mem.eql(u8, e.id, id)) {
            _ = d.entries.orderedRemove(i);
            return true;
        }
    }
    return false;
}

/// Stores `value` as module `M` at `M.version`, replacing any existing entry.
pub fn put(d: *Doc, comptime M: type, value: M.Data) PutError!void {
    const gpa = d.arena.child_allocator;
    const text = try json.Stringify.valueAlloc(gpa, value, .{});
    defer gpa.free(text);
    try d.putText(M.id, M.version, text);
}

/// Stores the JSON text `text` as module `id` at `version`, replacing any existing entry. Text that is not JSON, or
/// that nests deeper than module data may (`max_depth - data_outer` levels), is `CorruptData`: a module that saves
/// must load.
pub fn putText(d: *Doc, id: []const u8, version: u32, text: []const u8) PutError!void {
    const a = d.arena.allocator();
    const data = parseAt(a, text, data_outer) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.CorruptData,
    };
    if (d.find(id)) |e| {
        e.version = version;
        e.data = data;
    } else {
        try d.entries.append(a, .{ .id = try a.dupe(u8, id), .version = version, .data = data });
    }
}

const world_save = @import("world.zig");
pub const putWorld = world_save.putWorld;
pub const applyWorld = world_save.applyWorld;
pub const putApp = world_save.putApp;
pub const applyApp = world_save.applyApp;

/// Migrates module `M` to its current version if needed (in place, all-or-nothing) and parses it into the typed
/// struct. Null when the module is absent. A version above `M.version` or below `M.min_version` is
/// `VersionMismatch`; data that does not fit the struct is `CorruptData`. The result owns its memory.
pub fn get(d: *Doc, comptime M: type, gpa: Allocator) Error!?json.Parsed(M.Data) {
    const data = (try d.migrated(M)) orelse return null;
    var parsed: json.Parsed(M.Data) = .{ .arena = try gpa.create(std.heap.ArenaAllocator), .value = undefined };
    errdefer gpa.destroy(parsed.arena);
    parsed.arena.* = .init(gpa);
    errdefer parsed.arena.deinit();
    const a = parsed.arena.allocator();
    // Typed parsing may keep references into its source, so give it a private copy.
    const copy = try migrate.cloneValue(a, data);
    parsed.value = json.parseFromValueLeaky(M.Data, a, copy, .{ .ignore_unknown_fields = true }) catch |err| return mapJson(err);
    return parsed;
}

/// Module `M`'s data at `M.version`: migrated in place (all or nothing) when it is older. Null when the module is
/// absent; `VersionMismatch` above `M.version` or below `M.min_version`.
pub fn migrated(d: *Doc, comptime M: type) Error!?json.Value {
    const e = d.find(M.id) orelse return null;
    if (e.version > M.version or e.version < M.min_version) return error.VersionMismatch;
    if (e.version < M.version) {
        try migrate.run(d.arena.allocator(), &e.data, e.version, M.version, M.steps);
        e.version = M.version;
    }
    return e.data;
}

fn lessById(_: void, a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.id, b.id);
}

/// The envelope as JSON text. Modules are written sorted by id so equal documents give equal bytes. Writing recurses
/// once per nesting level: every route into a document (`parse`, `put`, `putText`, `migrate.run`) holds it to
/// `max_depth`.
pub fn write(d: *Doc, gpa: Allocator) Allocator.Error![]u8 {
    std.mem.sort(Entry, d.entries.items, {}, lessById);
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    emit(d, &aw.writer) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn emit(d: *const Doc, w: *std.Io.Writer) !void {
    var jw: json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("schemaVersion");
    try jw.write(schema_version);
    try jw.objectField("build");
    try jw.write(d.build);
    try jw.objectField("writtenAt");
    try jw.write(d.written_at);
    try jw.objectField("modules");
    try jw.beginObject();
    for (d.entries.items) |e| {
        try jw.objectField(e.id);
        try jw.beginObject();
        try jw.objectField("version");
        try jw.write(e.version);
        try jw.objectField("data");
        try jw.write(e.data);
        try jw.endObject();
    }
    try jw.endObject();
    try jw.endObject();
}

const Module = @import("module.zig").Module;

const ProfileV2 = struct { gold: u64 = 0, display_name: []const u8 = "", tags: []const []const u8 = &.{} };
const Profile = Module(ProfileV2, .{
    .id = "profile",
    .version = 2,
    .steps = &.{.{ .from = 1, .ops = &.{.{ .rename = .{ .path = "name", .to = "display_name" } }} }},
});
const Settings = Module(struct { volume: f32 = 1 }, .{ .id = "settings", .version = 1 });

test "write, parse, typed get" {
    const gpa = std.testing.allocator;
    var d = init(gpa);
    defer d.deinit();
    try d.setMeta("build-7", 1_700_000_000_123);
    try d.put(Settings, .{ .volume = 0.5 });
    try d.put(Profile, .{ .gold = 12, .display_name = "Mog", .tags = &.{ "a", "b" } });

    const text = try d.write(gpa);
    defer gpa.free(text);
    try std.testing.expectEqualStrings(
        "{\"schemaVersion\":1,\"build\":\"build-7\",\"writtenAt\":1700000000123,\"modules\":{" ++
            "\"profile\":{\"version\":2,\"data\":{\"gold\":12,\"display_name\":\"Mog\",\"tags\":[\"a\",\"b\"]}}," ++
            "\"settings\":{\"version\":1,\"data\":{\"volume\":0.5}}}}",
        text,
    );

    var back = try parse(gpa, text);
    defer back.deinit();
    try std.testing.expectEqual(@as(i64, 1_700_000_000_123), back.written_at);
    try std.testing.expectEqualStrings("build-7", back.build);
    const p = (try back.get(Profile, gpa)).?;
    defer p.deinit();
    try std.testing.expectEqual(@as(u64, 12), p.value.gold);
    try std.testing.expectEqualStrings("Mog", p.value.display_name);
    try std.testing.expectEqualStrings("b", p.value.tags[1]);
}

test "migration on get, unknown modules survive rewrite" {
    const gpa = std.testing.allocator;
    const old =
        \\{"schemaVersion":1,"build":"b","writtenAt":5,"modules":{
        \\ "profile":{"version":1,"data":{"gold":3,"name":"Old"}},
        \\ "future_mod":{"version":9,"data":{"x":[1,2]}}}}
    ;
    var d = try parse(gpa, old);
    defer d.deinit();
    const p = (try d.get(Profile, gpa)).?;
    defer p.deinit();
    try std.testing.expectEqualStrings("Old", p.value.display_name);
    try std.testing.expectEqual(@as(u32, 2), d.find("profile").?.version);
    try std.testing.expect((try d.get(Settings, gpa)) == null);

    const text = try d.write(gpa);
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"future_mod\":{\"version\":9,\"data\":{\"x\":[1,2]}}") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"display_name\":\"Old\"") != null);
}

test "version mismatch and corrupt data" {
    const gpa = std.testing.allocator;
    var d = try parse(gpa, "{\"schemaVersion\":1,\"modules\":{\"profile\":{\"version\":3,\"data\":{}}," ++
        "\"settings\":{\"version\":1,\"data\":{\"volume\":\"loud\"}}}}");
    defer d.deinit();
    try std.testing.expectError(error.VersionMismatch, d.get(Profile, gpa));
    try std.testing.expectError(error.CorruptData, d.get(Settings, gpa));

    try std.testing.expectError(error.VersionMismatch, parse(gpa, "{\"schemaVersion\":3,\"modules\":{}}"));
    try std.testing.expectError(error.CorruptData, parse(gpa, "{\"schemaVersion\":1}"));
    try std.testing.expectError(error.CorruptData, parse(gpa, "not json"));
    try std.testing.expectError(error.CorruptData, parse(gpa, "{\"schemaVersion\":1,\"modules\":{\"m\":{\"version\":0,\"data\":1}}}"));
    try std.testing.expectError(error.CorruptData, validate(gpa, "{\"schemaVersion\":1,\"modules\":{\"m\":"));
}

test "a v2 envelope reads like v1 and writes back as v1" {
    const gpa = std.testing.allocator;
    var d = try parse(gpa, "{\"schemaVersion\":2,\"mac\":\"zz\",\"build\":\"b\",\"writtenAt\":5,\"modules\":{" ++
        "\"settings\":{\"version\":1,\"data\":{\"volume\":0.25}}}}");
    defer d.deinit();
    const s = (try d.get(Settings, gpa)).?;
    defer s.deinit();
    try std.testing.expectEqual(@as(f32, 0.25), s.value.volume);
    const text = try d.write(gpa);
    defer gpa.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "{\"schemaVersion\":1,\"build\":\"b\""));
}
