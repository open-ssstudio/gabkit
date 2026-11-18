//! Comptime shape signatures and the committed lock file.
//!
//! A module's signature is `gk_hash.signature` of its struct: field names and types, defaults ignored. The lock records SHA-256 of the signature per
//! module next to its version; `check` fails when the shape changed but the version did not.

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const gk_hash = @import("gk_hash");

/// Signature text for `T`: `gk_hash.signature`, i.e. fields in declaration order with exact types. Reordering
/// fields therefore counts as a shape change (conservative). Fields listed in a `hash_skip` decl are not part of
/// it, so do not use `hash_skip` on save structs.
pub fn signature(comptime T: type) []const u8 {
    return gk_hash.signature(T);
}

pub const hash_len = Sha256.digest_length * 2;
pub const Hash = [hash_len]u8;

pub fn hashOf(sig_text: []const u8) Hash {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(sig_text, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// What the lock records for one module.
pub const LockEntry = struct {
    id: []const u8,
    version: u32,
    shape: Hash,
    signature: []const u8,
};

pub const lock_format_version: u32 = 1;

fn lessById(_: void, a: LockEntry, b: LockEntry) bool {
    return std.mem.lessThan(u8, a.id, b.id);
}

/// The lock file text for `entries` (sorted by id; indented so diffs are readable).
pub fn render(gpa: Allocator, entries: []const LockEntry) error{OutOfMemory}![]u8 {
    const sorted = try gpa.dupe(LockEntry, entries);
    defer gpa.free(sorted);
    std.mem.sort(LockEntry, sorted, {}, lessById);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var jw: json.Stringify = .{ .writer = &aw.writer, .options = .{ .whitespace = .indent_2 } };
    emit(&jw, sorted) catch return error.OutOfMemory;
    aw.writer.writeByte('\n') catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

fn emit(jw: *json.Stringify, sorted: []const LockEntry) !void {
    try jw.beginObject();
    try jw.objectField("lockVersion");
    try jw.write(lock_format_version);
    try jw.objectField("modules");
    try jw.beginObject();
    for (sorted) |e| {
        try jw.objectField(e.id);
        try jw.beginObject();
        try jw.objectField("version");
        try jw.write(e.version);
        try jw.objectField("shape");
        try jw.write(@as([]const u8, &e.shape));
        try jw.objectField("signature");
        try jw.write(e.signature);
        try jw.endObject();
    }
    try jw.endObject();
    try jw.endObject();
}

pub const Problem = enum {
    /// Same version, different shape: the version must be bumped (and a migration step added).
    shape_changed_without_version_bump,
    /// Version went up (or the shape changed with it): regenerate the lock.
    lock_outdated,
    version_decreased,
    /// In code but not in the lock.
    new_module,
    /// In the lock but not in code.
    removed_module,
};

pub const CheckError = error{ CorruptData, OutOfMemory, WriteFailed };

/// Compares `entries` (from the code) with the committed lock text. Writes one line per problem to `out` and
/// returns true when the lock matches exactly. A malformed lock is `CorruptData`. Usable from a build-step tool:
/// run it, and fail the step when it returns false.
pub fn check(gpa: Allocator, lock_text: []const u8, entries: []const LockEntry, out: *std.Io.Writer) CheckError!bool {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const root = json.parseFromSliceLeaky(json.Value, a, lock_text, .{}) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.CorruptData,
    };
    if (root != .object) return error.CorruptData;
    const mods = root.object.get("modules") orelse return error.CorruptData;
    if (mods != .object) return error.CorruptData;

    var ok = true;
    for (entries) |e| {
        const lock = mods.object.get(e.id) orelse {
            try out.print("save module '{s}': not in the lock (new module); regenerate the lock\n", .{e.id});
            ok = false;
            continue;
        };
        const lv, const lh = try readLockModule(lock);
        const p: ?Problem = if (e.version < lv)
            .version_decreased
        else if (e.version == lv)
            (if (std.mem.eql(u8, &e.shape, lh)) null else .shape_changed_without_version_bump)
        else
            .lock_outdated;
        if (p) |problem| {
            ok = false;
            switch (problem) {
                .shape_changed_without_version_bump => try out.print(
                    "save module '{s}': shape changed but version is still {d}; bump the version and add a migration step\n",
                    .{ e.id, e.version },
                ),
                .lock_outdated => try out.print(
                    "save module '{s}': version {d} is newer than the lock's {d}; regenerate the lock\n",
                    .{ e.id, e.version, lv },
                ),
                .version_decreased => try out.print(
                    "save module '{s}': version {d} is older than the lock's {d}\n",
                    .{ e.id, e.version, lv },
                ),
                else => unreachable,
            }
        }
    }
    var it = mods.object.iterator();
    while (it.next()) |kv| {
        const found = for (entries) |e| {
            if (std.mem.eql(u8, e.id, kv.key_ptr.*)) break true;
        } else false;
        if (!found) {
            ok = false;
            try out.print("save module '{s}': in the lock but not in code (removed module); regenerate the lock\n", .{kv.key_ptr.*});
        }
    }
    return ok;
}

fn readLockModule(v: json.Value) CheckError!struct { u32, []const u8 } {
    if (v != .object) return error.CorruptData;
    const ver = v.object.get("version") orelse return error.CorruptData;
    const shape = v.object.get("shape") orelse return error.CorruptData;
    if (ver != .integer or shape != .string or ver.integer < 0 or ver.integer > std.math.maxInt(u32)) return error.CorruptData;
    return .{ @intCast(ver.integer), shape.string };
}

test "signature is sensitive to field names and types" {
    const A = struct { hp: u32, name: []const u8, tags: []const []const u8, opt: ?f32 = null };
    const B = struct { hp: u32, name: []const u8, tags: []const []const u8, opt: ?f32 = 3 };
    const C = struct { hp: u64, name: []const u8, tags: []const []const u8, opt: ?f32 = null };
    const sa = comptime signature(A);
    try std.testing.expectEqualStrings(sa, comptime signature(B)); // defaults are not shape
    try std.testing.expect(!std.mem.eql(u8, sa, comptime signature(C)));
}

fn testEntry(id: []const u8, version: u32, comptime T: type) LockEntry {
    const s = comptime signature(T);
    return .{ .id = id, .version = version, .shape = hashOf(s), .signature = s };
}

test "lock render and check" {
    const gpa = std.testing.allocator;
    const V1 = struct { hp: u32 };
    const V1b = struct { hp: u32, mana: u32 };
    const lock = try render(gpa, &.{ testEntry("zeta", 1, V1), testEntry("alpha", 3, V1) });
    defer gpa.free(lock);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();

    // identical: clean
    try std.testing.expect(try check(gpa, lock, &.{ testEntry("alpha", 3, V1), testEntry("zeta", 1, V1) }, &aw.writer));
    try std.testing.expectEqual(@as(usize, 0), aw.written().len);

    // shape change without bump: fails with that message
    try std.testing.expect(!try check(gpa, lock, &.{ testEntry("alpha", 3, V1b), testEntry("zeta", 1, V1) }, &aw.writer));
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "'alpha': shape changed but version is still 3") != null);

    // shape change with bump: lock must be regenerated
    aw.clearRetainingCapacity();
    try std.testing.expect(!try check(gpa, lock, &.{ testEntry("alpha", 4, V1b), testEntry("zeta", 1, V1) }, &aw.writer));
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "regenerate") != null);

    // new and removed modules
    aw.clearRetainingCapacity();
    try std.testing.expect(!try check(gpa, lock, &.{ testEntry("alpha", 3, V1), testEntry("new", 1, V1) }, &aw.writer));
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "'new': not in the lock") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "'zeta': in the lock but not in code") != null);

    try std.testing.expectError(error.CorruptData, check(gpa, "[]", &.{}, &aw.writer));
}
