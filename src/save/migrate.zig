//! Per-module migration chains: v -> v+1 steps made of declarative ops plus an optional custom function, applied to
//! a `std.json.Value` tree. Paths are dotted object keys ("stats.hp"); arrays are not addressable (use a custom step).

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const Value = json.Value;
const ObjectMap = json.ObjectMap;
const Doc = @import("doc.zig");

pub const Error = error{ CorruptData, VersionMismatch, OutOfMemory };

/// What to do when a rename/move/set_default destination already holds a value.
pub const Conflict = enum {
    /// Keep the destination. A rename/move still drops the source.
    keep_existing,
    replace,
    /// The migration fails with `error.CorruptData`.
    fail,
};

/// A missing source is always a no-op.
pub const Op = union(enum) {
    /// Renames the last component of `path` within its parent object. `to` is a bare key.
    rename: struct { path: []const u8, to: []const u8, on_conflict: Conflict = .keep_existing },
    /// Moves a value to another path, creating intermediate objects.
    move: struct { from: []const u8, to: []const u8, on_conflict: Conflict = .keep_existing },
    remove: []const u8,
    /// Sets `path` to the JSON text in `json` when it is absent (`.replace` sets it always).
    set_default: struct { path: []const u8, json: []const u8, on_conflict: Conflict = .keep_existing },
};

/// Reads a number of any kind a document can hold as `T` (an integer type): `.integer`, `.float` (a whole value) or
/// `.number_string` (what `Doc.parse` produces for every number). Null for any other value and for a number that does
/// not fit `T` or is not whole. Use this in custom steps, never `value == .integer`: a parsed document has no
/// `.integer`, so that test never matches, compiles fine and quarantines the save.
pub fn intOf(comptime T: type, value: Value) ?T {
    comptime std.debug.assert(@typeInfo(T) == .int);
    return switch (value) {
        .integer => |i| std.math.cast(T, i),
        .float => |f| wholeToInt(T, f),
        .number_string => |s| std.fmt.parseInt(T, s, 10) catch if (std.fmt.parseFloat(f64, s)) |f| wholeToInt(T, f) else |_| null,
        else => null,
    };
}

fn wholeToInt(comptime T: type, f: f64) ?T {
    const info = @typeInfo(T).int;
    if (!std.math.isFinite(f) or @floor(f) != f) return null;
    const bits: f64 = @floatFromInt(if (info.signedness == .signed) info.bits - 1 else info.bits);
    const top = std.math.pow(f64, 2, bits); // exclusive bound
    const low: f64 = if (info.signedness == .signed) -top else 0;
    if (f < low or f >= top) return null;
    return @intFromFloat(f);
}

/// Reads a number as `T` (a float type): `.integer`, `.float` or `.number_string`. Null for any other value and for a
/// number that is not finite in `T` (a text such as `1e999`).
pub fn floatOf(comptime T: type, value: Value) ?T {
    comptime std.debug.assert(@typeInfo(T) == .float);
    const out: T = switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| @floatCast(f),
        .number_string => |s| std.fmt.parseFloat(T, s) catch return null,
        else => return null,
    };
    return if (std.math.isFinite(out)) out else null;
}

/// Writes the number `x` (any integer or float type) into `slot` as `.number_string`, the form `Doc.parse` reads
/// numbers in, so a step's output and a loaded document look alike. Every integer digit and the shortest text that
/// reads back the same float are kept. A float that is not finite is `error.NotFinite` (JSON has no such number).
pub fn setNumber(a: Allocator, slot: *Value, x: anytype) error{ NotFinite, OutOfMemory }!void {
    const T = @TypeOf(x);
    if (comptime @typeInfo(T) == .float) {
        if (!std.math.isFinite(x)) return error.NotFinite;
    } else comptime std.debug.assert(@typeInfo(T) == .int or @typeInfo(T) == .comptime_int);
    slot.* = .{ .number_string = try std.fmt.allocPrint(a, "{d}", .{x}) };
}

pub const CustomFn = *const fn (arena: Allocator, data: *Value) anyerror!void;

/// Upgrades data from version `from` to `from + 1`. Ops run first, then `custom`.
pub const Step = struct {
    from: u32,
    ops: []const Op = &.{},
    custom: ?CustomFn = null,
};

/// The nesting limit of a save document (`Doc.max_depth`).
pub const max_depth = 64;

/// A deep copy of `v` into `a`. Recursion is bounded: a value nested deeper than `max_depth` is `CorruptData`.
pub fn cloneValue(a: Allocator, v: Value) error{ CorruptData, OutOfMemory }!Value {
    return cloneAt(a, v, 1);
}

fn cloneAt(a: Allocator, v: Value, depth: usize) error{ CorruptData, OutOfMemory }!Value {
    switch (v) {
        .array, .object => if (depth > max_depth) return error.CorruptData,
        else => {},
    }
    return switch (v) {
        .null, .bool, .integer, .float => v,
        .number_string => |s| .{ .number_string = try a.dupe(u8, s) },
        .string => |s| .{ .string = try a.dupe(u8, s) },
        .array => |arr| blk: {
            var out = try json.Array.initCapacity(a, arr.items.len);
            for (arr.items) |item| out.appendAssumeCapacity(try cloneAt(a, item, depth + 1));
            break :blk .{ .array = out };
        },
        .object => |obj| blk: {
            var out: ObjectMap = .empty;
            try out.ensureTotalCapacity(a, obj.count());
            var it = obj.iterator();
            while (it.next()) |e| out.putAssumeCapacity(try a.dupe(u8, e.key_ptr.*), try cloneAt(a, e.value_ptr.*, depth + 1));
            break :blk .{ .object = out };
        },
    };
}

/// Whether `v`, at nesting level `depth`, stays within `max_depth`. Recursion stops at the limit.
fn within(v: Value, depth: usize) bool {
    switch (v) {
        .array => |arr| {
            if (depth > max_depth) return false;
            for (arr.items) |item| if (!within(item, depth + 1)) return false;
        },
        .object => |obj| {
            if (depth > max_depth) return false;
            for (obj.values()) |item| if (!within(item, depth + 1)) return false;
        },
        else => {},
    }
    return true;
}

const Split = struct { parent: []const u8, key: []const u8 };

fn split(path: []const u8) Split {
    if (std.mem.lastIndexOfScalar(u8, path, '.')) |i| return .{ .parent = path[0..i], .key = path[i + 1 ..] };
    return .{ .parent = "", .key = path };
}

/// The object that would hold `parent_path`'s value. Null when absent (or `create` is null and a component is
/// missing). A non-object on the way is `CorruptData` when creating, otherwise reads as absent.
fn parentObject(root: *Value, parent_path: []const u8, create: ?Allocator) Error!?*ObjectMap {
    var cur = root;
    if (parent_path.len > 0) {
        var it = std.mem.splitScalar(u8, parent_path, '.');
        while (it.next()) |comp| {
            if (cur.* != .object) return if (create != null) error.CorruptData else null;
            if (cur.object.getPtr(comp)) |p| {
                cur = p;
            } else if (create) |a| {
                try cur.object.put(a, try a.dupe(u8, comp), .{ .object = .empty });
                cur = cur.object.getPtr(comp).?;
            } else return null;
        }
    }
    if (cur.* != .object) return if (create != null) error.CorruptData else null;
    return &cur.object;
}

fn take(root: *Value, path: []const u8) Error!?Value {
    const s = split(path);
    const obj = (try parentObject(root, s.parent, null)) orelse return null;
    const kv = obj.fetchOrderedRemove(s.key) orelse return null;
    return kv.value;
}

fn putAt(a: Allocator, root: *Value, path: []const u8, value: Value, conflict: Conflict) Error!void {
    const s = split(path);
    const obj = (try parentObject(root, s.parent, a)).?;
    if (obj.getPtr(s.key)) |existing| switch (conflict) {
        .keep_existing => return,
        .replace => {
            existing.* = value;
            return;
        },
        .fail => return error.CorruptData,
    };
    try obj.put(a, try a.dupe(u8, s.key), value);
}

fn applyOp(a: Allocator, root: *Value, op: Op) Error!void {
    switch (op) {
        .remove => |path| _ = try take(root, path),
        .rename => |r| {
            const s = split(r.path);
            const obj = (try parentObject(root, s.parent, null)) orelse return;
            if (!obj.contains(s.key)) return;
            if (std.mem.eql(u8, s.key, r.to)) return;
            if (obj.contains(r.to)) switch (r.on_conflict) {
                .keep_existing => {
                    _ = obj.orderedRemove(s.key);
                    return;
                },
                .replace => _ = obj.orderedRemove(r.to),
                .fail => return error.CorruptData,
            };
            const kv = obj.fetchOrderedRemove(s.key).?;
            try obj.put(a, try a.dupe(u8, r.to), kv.value);
        },
        .move => |m| {
            if (std.mem.eql(u8, m.from, m.to)) return;
            const to = split(m.to);
            if (m.on_conflict == .fail) {
                if (try parentObject(root, to.parent, null)) |po| if (po.contains(to.key)) return error.CorruptData;
            }
            const value = (try take(root, m.from)) orelse return;
            try putAt(a, root, m.to, value, m.on_conflict);
        },
        .set_default => |d| {
            const value = json.parseFromSliceLeaky(Value, a, d.json, .{}) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.CorruptData,
            };
            try putAt(a, root, d.path, value, d.on_conflict);
        },
    }
}

/// Runs steps `from .. to-1` on a copy of `data`, replacing `data` only when every step succeeded. A missing step
/// is `VersionMismatch`; a result nested past the document's limit is `CorruptData`. Numbers in a parsed document
/// are `.number_string` (`Doc.parse` keeps them as text), never `.integer` or `.float`: a custom step reads them
/// with `intOf` / `floatOf` and writes them with `setNumber`. A `value == .integer` test does not fail to compile, it
/// never matches, and the save is quarantined. Audit old steps with
/// `grep -rnE '== \.integer|\.integer\b|\.float\b' --include=*.zig src`.
/// Allocates from `a` (a document arena); nothing is freed on failure.
pub fn run(a: Allocator, data: *Value, from: u32, to: u32, steps: []const Step) Error!void {
    var work = try cloneValue(a, data.*);
    var v = from;
    while (v < to) : (v += 1) {
        const step = for (steps) |*s| {
            if (s.from == v) break s;
        } else return error.VersionMismatch;
        for (step.ops) |op| try applyOp(a, &work, op);
        if (step.custom) |f| f(a, &work) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.VersionMismatch => error.VersionMismatch,
            else => error.CorruptData,
        };
    }
    // A custom step may have built anything: hold the result to the document's nesting limit (module data sits
    // four levels into the envelope).
    if (!within(work, 4)) return error.CorruptData; // data sits inside the envelope, `modules` and the module
    data.* = work;
}

fn parseT(a: Allocator, text: []const u8) !Value {
    return json.parseFromSliceLeaky(Value, a, text, .{});
}

fn expectJson(a: Allocator, v: Value, expected: []const u8) !void {
    const got = try json.Stringify.valueAlloc(a, v, .{});
    try std.testing.expectEqualStrings(expected, got);
}

test "ops: rename, move, remove, set_default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var v = try parseT(a, "{\"hp\":5,\"gold\":7,\"old\":{\"x\":1},\"junk\":0}");
    const steps = [_]Step{.{
        .from = 1,
        .ops = &.{
            .{ .rename = .{ .path = "hp", .to = "health" } },
            .{ .move = .{ .from = "old.x", .to = "new.deep.x" } },
            .{ .remove = "junk" },
            .{ .set_default = .{ .path = "mode", .json = "\"easy\"" } },
            .{ .set_default = .{ .path = "gold", .json = "99" } }, // present: kept
        },
    }};
    try run(a, &v, 1, 2, &steps);
    try expectJson(a, v, "{\"gold\":7,\"old\":{},\"health\":5,\"new\":{\"deep\":{\"x\":1}},\"mode\":\"easy\"}");
}

test "conflicts and missing sources" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var v = try parseT(a, "{\"a\":1,\"b\":2}");
    try run(a, &v, 1, 2, &.{.{
        .from = 1,
        .ops = &.{
            .{ .rename = .{ .path = "a", .to = "b" } }, // keep_existing: b stays 2, a dropped
            .{ .rename = .{ .path = "zzz", .to = "q" } }, // missing: no-op
        },
    }});
    try expectJson(a, v, "{\"b\":2}");

    var w = try parseT(a, "{\"a\":1,\"b\":2}");
    try run(a, &w, 1, 2, &.{.{ .from = 1, .ops = &.{.{ .rename = .{ .path = "a", .to = "b", .on_conflict = .replace } }} }});
    try expectJson(a, w, "{\"b\":1}");

    var f = try parseT(a, "{\"a\":1,\"b\":2}");
    try std.testing.expectError(error.CorruptData, run(a, &f, 1, 2, &.{.{ .from = 1, .ops = &.{.{ .rename = .{ .path = "a", .to = "b", .on_conflict = .fail } }} }}));
    // failure leaves the original untouched
    try expectJson(a, f, "{\"a\":1,\"b\":2}");
}

test "chain with custom step and missing step" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const double = struct {
        fn f(al: Allocator, d: *Value) anyerror!void {
            const p = d.object.getPtr("n").?;
            try setNumber(al, p, (intOf(i64, p.*) orelse return error.CorruptData) * 2);
        }
    }.f;
    const steps = [_]Step{
        .{ .from = 1, .ops = &.{.{ .rename = .{ .path = "x", .to = "n" } }} },
        .{ .from = 2, .custom = double },
    };
    var v = try Doc.parseValue(a, "{\"x\":21}"); // numbers as text, like a loaded save
    try std.testing.expect(v.object.get("x").? == .number_string);
    try run(a, &v, 1, 3, &steps);
    try expectJson(a, v, "{\"n\":42}");
    var w = try parseT(a, "{\"x\":21}");
    try std.testing.expectError(error.VersionMismatch, run(a, &w, 1, 4, &steps));
}

test "intOf and floatOf read every number kind and refuse the rest" {
    try std.testing.expectEqual(@as(?u8, 7), intOf(u8, .{ .integer = 7 }));
    try std.testing.expectEqual(@as(?u8, 7), intOf(u8, .{ .number_string = "7" }));
    try std.testing.expectEqual(@as(?u8, 7), intOf(u8, .{ .float = 7.0 }));
    try std.testing.expectEqual(@as(?u8, 7), intOf(u8, .{ .number_string = "7.0" }));
    try std.testing.expectEqual(@as(?u8, null), intOf(u8, .{ .number_string = "256" }));
    try std.testing.expectEqual(@as(?u8, null), intOf(u8, .{ .number_string = "-1" }));
    try std.testing.expectEqual(@as(?u8, null), intOf(u8, .{ .integer = 300 }));
    try std.testing.expectEqual(@as(?u8, null), intOf(u8, .{ .float = 1.5 }));
    try std.testing.expectEqual(@as(?u8, null), intOf(u8, .{ .number_string = "abc" }));
    try std.testing.expectEqual(@as(?u8, null), intOf(u8, .{ .string = "7" }));
    try std.testing.expectEqual(@as(?u8, null), intOf(u8, .null));
    try std.testing.expectEqual(@as(?i64, std.math.minInt(i64)), intOf(i64, .{ .number_string = "-9223372036854775808" }));
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), intOf(u64, .{ .number_string = "18446744073709551615" }));
    try std.testing.expectEqual(@as(?u64, null), intOf(u64, .{ .number_string = "18446744073709551616" }));
    try std.testing.expectEqual(@as(?u64, null), intOf(u64, .{ .float = 1.8446744073709552e19 }));
    try std.testing.expectEqual(@as(?i8, -128), intOf(i8, .{ .float = -128.0 }));
    try std.testing.expectEqual(@as(?i8, null), intOf(i8, .{ .float = 128.0 }));

    try std.testing.expectEqual(@as(?f32, 0.5), floatOf(f32, .{ .number_string = "0.5" }));
    try std.testing.expectEqual(@as(?f64, 3.0), floatOf(f64, .{ .integer = 3 }));
    try std.testing.expectEqual(@as(?f32, 2.5), floatOf(f32, .{ .float = 2.5 }));
    try std.testing.expectEqual(@as(?f64, null), floatOf(f64, .{ .number_string = "1e999" }));
    try std.testing.expectEqual(@as(?f32, null), floatOf(f32, .{ .float = 1e300 }));
    try std.testing.expectEqual(@as(?f64, null), floatOf(f64, .{ .string = "1" }));
    try std.testing.expectEqual(@as(?f64, null), floatOf(f64, .{ .bool = true }));
}

test "setNumber writes what Doc reads back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var v: Value = .null;
    try setNumber(a, &v, @as(u64, std.math.maxInt(u64)));
    try std.testing.expect(v == .number_string);
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), intOf(u64, v));
    try setNumber(a, &v, @as(i32, -5));
    try std.testing.expectEqual(@as(?i32, -5), intOf(i32, v));
    try setNumber(a, &v, @as(f64, 0.1));
    try std.testing.expectEqual(@as(?f64, 0.1), floatOf(f64, v));
    try setNumber(a, &v, @as(f32, 1.0e-3));
    try std.testing.expectEqual(@as(?f32, 1.0e-3), floatOf(f32, v));
    try std.testing.expectError(error.NotFinite, setNumber(a, &v, std.math.inf(f64)));
    try std.testing.expectError(error.NotFinite, setNumber(a, &v, std.math.nan(f32)));
    // Through a document: the text survives the round trip.
    var obj: Value = .{ .object = .empty };
    var n: Value = .null;
    try setNumber(a, &n, @as(u64, 12345678901234567890));
    try obj.object.put(a, "n", n);
    const text = try json.Stringify.valueAlloc(a, obj, .{});
    try std.testing.expectEqualStrings("{\"n\":12345678901234567890}", text);
    const back = try Doc.parseValue(a, text);
    try std.testing.expectEqual(@as(?u64, 12345678901234567890), intOf(u64, back.object.get("n").?));
}
