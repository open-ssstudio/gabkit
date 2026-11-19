//! TypeRegistry (TypeBinder replacement): maps a config key to a behaviour at comptime.
//!
//! ```zig
//! const Perks = TypeRegistry(PerkVTable, .{ Fireball, Heal });   // or named: .{ .fireball = Fireball, ... }
//! const vt = Perks.vtable(row.kind_id) orelse return error.UnknownPerk;
//! vt.apply(&state, level);
//! ```
//! Each behaviour declares `pub const key = ...;` (an int, an enum value, or a string; all behaviours use the
//! same kind) and, for every field of `Interface` (a struct of function pointers, the vtable shape), a `pub fn`
//! of that name whose signature coerces to the field type. Duplicate keys are a `@compileError`.
//!
//! Int and enum keys go through a comptime block table (runs of consecutive keys); when the keys are too
//! scattered for blocks to pay off it falls back to a sorted array with binary search. String keys use
//! `std.StaticStringMap`. Optional lookup keys return null when absent. For scalar lists, dispatch each
//! element individually. Convert pooled string keys with `Table.str` before lookup.
//! `Tagged` is a tagged union over the behaviour types for stateful dispatch by `switch`.

const std = @import("std");

pub const KeyKind = enum { int, @"enum", string };

pub const Strategy = enum { blocks, sorted, string_map };

pub fn TypeRegistry(comptime Interface: type, comptime behaviours: anytype) type {
    const BT = @TypeOf(behaviours);
    const binfo = @typeInfo(BT).@"struct";
    const n = binfo.field_names.len;
    if (n == 0) return Empty(Interface);

    const types: [n]type = comptime blk: {
        var t: [n]type = undefined;
        for (binfo.field_names, 0..) |name, i| t[i] = @field(behaviours, name);
        break :blk t;
    };
    const names: [n][]const u8 = comptime blk: {
        var out: [n][]const u8 = undefined;
        for (binfo.field_names, 0..) |name, i| {
            out[i] = if (binfo.is_tuple) std.fmt.comptimePrint("b{d}", .{i}) else name;
        }
        break :blk out;
    };

    const kind: KeyKind = comptime blk: {
        const T0 = @TypeOf(types[0].key);
        break :blk switch (@typeInfo(T0)) {
            .comptime_int, .int => .int,
            .@"enum" => .@"enum",
            .pointer, .array => .string,
            else => @compileError(@typeName(types[0]) ++ ".key must be an int, an enum value or a string"),
        };
    };

    return struct {
        pub const count = n;
        pub const key_kind = kind;
        pub const Behaviours = types;
        pub const behaviour_names = names;

        /// Key type accepted by `indexOf`/`vtable`: `i64` (any int type is fine), the enum, or a string.
        pub const Key = switch (kind) {
            .int => i64,
            .@"enum" => @TypeOf(types[0].key),
            .string => []const u8,
        };

        fn keyOf(comptime i: usize) Key {
            const k = types[i].key;
            return switch (kind) {
                .int => @as(i64, k),
                .@"enum" => k,
                .string => @as([]const u8, k),
            };
        }

        /// Keys in behaviour order.
        pub const keys: [n]Key = blk: {
            var out: [n]Key = undefined;
            for (0..n) |i| {
                if (kind == .@"enum" and @TypeOf(types[i].key) != @TypeOf(types[0].key))
                    @compileError(@typeName(types[i]) ++ ".key has a different type than the other behaviours");
                out[i] = keyOf(i);
            }
            for (0..n) |i| {
                for (i + 1..n) |j| {
                    const same = switch (kind) {
                        .string => std.mem.eql(u8, out[i], out[j]),
                        else => out[i] == out[j],
                    };
                    if (same) @compileError("TypeRegistry: duplicate key in " ++ @typeName(types[i]) ++ " and " ++ @typeName(types[j]));
                }
            }
            break :blk out;
        };

        /// One vtable per behaviour, in behaviour order, built from the behaviours' `pub fn`s.
        pub const vtables: [n]Interface = blk: {
            var out: [n]Interface = undefined;
            for (types, 0..) |B, i| {
                for (@typeInfo(Interface).@"struct".field_names, @typeInfo(Interface).@"struct".field_types) |fname, FT| {
                    if (!@hasDecl(B, fname)) @compileError(@typeName(B) ++ " lacks '" ++ fname ++ "' required by " ++ @typeName(Interface));
                    @field(out[i], fname) = &@field(B, fname);
                    _ = FT;
                }
            }
            break :blk out;
        };

        pub const Tag = blk: {
            var vals: [n]u16 = undefined;
            for (&vals, 0..) |*v, i| v.* = i;
            break :blk @Enum(u16, .exhaustive, &names, &vals);
        };

        /// Tagged union over the behaviour types, for behaviours that carry state.
        pub const Tagged = blk: {
            var attrs: [n]std.lang.Type.Union.FieldAttributes = undefined;
            for (&attrs) |*a| a.* = .{};
            break :blk @Union(.auto, Tag, &names, &types, &attrs);
        };

        // --- lookup tables (int and enum keys) ---
        const TagInt = if (kind == .@"enum") @typeInfo(Key).@"enum".tag_type else i64;
        const NumericKey = if (@typeInfo(TagInt).int.signedness == .unsigned and @bitSizeOf(TagInt) == 64) i128 else i64;
        const Block = struct { first_key: NumericKey, start: u32, len: u32 };

        fn intKey(comptime k: Key) NumericKey {
            return switch (kind) {
                .int => k,
                .@"enum" => @backingInt(k),
                .string => unreachable,
            };
        }

        /// Behaviour indexes ordered by key (int/enum kinds).
        const order: [if (kind == .string) 0 else n]u16 = blk: {
            if (kind == .string) break :blk .{};
            var o: [n]u16 = undefined;
            for (&o, 0..) |*x, i| x.* = i;
            // insertion sort by key
            for (1..n) |i| {
                var j = i;
                while (j > 0 and intKey(keys[o[j - 1]]) > intKey(keys[o[j]])) : (j -= 1) {
                    const t = o[j];
                    o[j] = o[j - 1];
                    o[j - 1] = t;
                }
            }
            break :blk o;
        };

        const block_count = blk: {
            if (kind == .string) break :blk 0;
            var c: usize = 1;
            for (1..n) |i| {
                if (intKey(keys[order[i]]) != intKey(keys[order[i - 1]]) + 1) c += 1;
            }
            break :blk c;
        };

        const blocks: [block_count]Block = blk: {
            var out: [block_count]Block = undefined;
            if (kind == .string) break :blk out;
            var b: usize = 0;
            out[0] = .{ .first_key = intKey(keys[order[0]]), .start = 0, .len = 1 };
            for (1..n) |i| {
                if (intKey(keys[order[i]]) != intKey(keys[order[i - 1]]) + 1) {
                    b += 1;
                    out[b] = .{ .first_key = intKey(keys[order[i]]), .start = i, .len = 1 };
                } else out[b].len += 1;
            }
            break :blk out;
        };

        pub const strategy: Strategy = switch (kind) {
            .string => .string_map,
            else => if (block_count * 2 <= n) .blocks else .sorted,
        };

        const string_map = if (kind == .string) blk: {
            var kvs: [n]struct { []const u8, usize } = undefined;
            for (&kvs, 0..) |*kv, i| kv.* = .{ keys[i], i };
            break :blk std.StaticStringMap(usize).initComptime(kvs);
        } else {};

        /// Behaviour index for a scalar key, or null if the key is absent or unknown.
        pub fn indexOf(key: anytype) ?usize {
            const info = @typeInfo(@TypeOf(key));
            if (comptime info == .optional) return indexOf(key orelse return null);
            if (comptime info == .pointer and info.pointer.size == .slice and
                (kind != .string or info.pointer.child != u8))
                @compileError("TypeRegistry takes a scalar key; look up list elements individually");
            if (comptime kind == .string) return string_map.get(key);
            const k: NumericKey = switch (comptime kind) {
                .int => if (@TypeOf(key) == comptime_int) key else std.math.cast(i64, key) orelse return null,
                .@"enum" => @backingInt(@as(Key, key)),
                .string => unreachable,
            };
            switch (comptime strategy) {
                .blocks => {
                    var lo: usize = 0;
                    var hi: usize = block_count;
                    while (lo < hi) {
                        const mid = lo + (hi - lo) / 2;
                        if (blocks[mid].first_key <= k) lo = mid + 1 else hi = mid;
                    }
                    if (lo == 0) return null;
                    const b = blocks[lo - 1];
                    const delta = @as(i128, k) - b.first_key;
                    return if (delta < b.len) order[b.start + @as(usize, @intCast(delta))] else null;
                },
                .sorted => {
                    var lo: usize = 0;
                    var hi: usize = n;
                    while (lo < hi) {
                        const mid = lo + (hi - lo) / 2;
                        const mk = comptime_keys[mid];
                        if (mk == k) return order[mid];
                        if (mk < k) lo = mid + 1 else hi = mid;
                    }
                    return null;
                },
                .string_map => unreachable,
            }
        }

        const comptime_keys: [if (kind == .string) 0 else n]NumericKey = blk: {
            if (kind == .string) break :blk .{};
            var out: [n]NumericKey = undefined;
            for (&out, 0..) |*x, i| x.* = intKey(keys[order[i]]);
            break :blk out;
        };

        pub fn vtable(key: anytype) ?*const Interface {
            const i = indexOf(key) orelse return null;
            return &vtables[i];
        }

        pub fn tagOf(key: anytype) ?Tag {
            const i = indexOf(key) orelse return null;
            return @fromBackingInt(@intCast(i));
        }
    };
}

/// A registry with no behaviours yet: every lookup returns null. The key kind is unknown, so any scalar key is
/// accepted; there is no `Key`, `keys` or `strategy`.
fn Empty(comptime Interface: type) type {
    return struct {
        pub const count = 0;
        pub const Behaviours: [0]type = .{};
        pub const behaviour_names: [0][]const u8 = .{};
        pub const vtables: [0]Interface = .{};
        pub const Tag = @Enum(noreturn, .exhaustive, &.{}, &.{});
        pub const Tagged = @Union(.auto, Tag, &.{}, &.{}, &.{});

        pub fn indexOf(key: anytype) ?usize {
            const info = @typeInfo(@TypeOf(key));
            if (comptime info == .pointer and info.pointer.size == .slice and info.pointer.child != u8)
                @compileError("TypeRegistry takes a scalar key; look up list elements individually");
            return null;
        }

        pub fn vtable(key: anytype) ?*const Interface {
            _ = indexOf(key);
            return null;
        }

        pub fn tagOf(key: anytype) ?Tag {
            _ = indexOf(key);
            return null;
        }
    };
}

test "an empty registry finds nothing" {
    const VT = struct { run: *const fn (i32) i32 };
    const R = TypeRegistry(VT, .{});
    try std.testing.expectEqual(0, R.count);
    try std.testing.expectEqual(@as(?usize, null), R.indexOf(@as(u32, 1)));
    try std.testing.expectEqual(@as(?usize, null), R.indexOf(@as(?i64, null)));
    try std.testing.expect(R.vtable("fire") == null);
    try std.testing.expect(R.tagOf(7) == null);
    try std.testing.expectEqual(0, @typeInfo(R.Tagged).@"union".field_names.len);
}

test "int keys with blocks" {
    const VT = struct { run: *const fn (i32) i32 };
    const A = struct {
        pub const key = 1;
        pub fn run(x: i32) i32 {
            return x + 1;
        }
    };
    const B = struct {
        pub const key = 2;
        pub fn run(x: i32) i32 {
            return x * 2;
        }
    };
    const C = struct {
        pub const key = 100;
        pub fn run(x: i32) i32 {
            return -x;
        }
    };
    const R = TypeRegistry(VT, .{ A, B, C });
    try std.testing.expectEqual(Strategy.sorted, R.strategy); // 2 blocks for 3 keys: too scattered for blocks
    try std.testing.expectEqual(@as(?usize, 1), R.indexOf(@as(u32, 2)));
    try std.testing.expectEqual(@as(?usize, null), R.indexOf(@as(u32, 3)));
    try std.testing.expectEqual(@as(i32, 10), R.vtable(2).?.run(5));
    try std.testing.expectEqual(@as(i32, -5), R.vtable(@as(i64, 100)).?.run(5));
    try std.testing.expect(R.vtable(-1) == null);
    const t = R.tagOf(1).?;
    try std.testing.expectEqual(R.Tag.b0, t);
    const u: R.Tagged = .{ .b2 = .{} };
    try std.testing.expect(u == .b2);
}

test "runs of consecutive int keys use the block table" {
    const VT = struct { id: *const fn () i32 };
    const mk = struct {
        fn B(comptime k: i32) type {
            return struct {
                pub const key = k;
                pub fn id() i32 {
                    return k;
                }
            };
        }
    }.B;
    const R = TypeRegistry(VT, .{ mk(-10), mk(-9), mk(-8), mk(-7), mk(50), mk(51), mk(52), mk(53) });
    try std.testing.expectEqual(Strategy.blocks, R.strategy);
    for ([_]i32{ -10, -9, -8, -7, 50, 51, 52, 53 }) |k| try std.testing.expectEqual(k, R.vtable(k).?.id());
    for ([_]u32{ 0, 9, 14, 49, 54, 1000 }) |k| try std.testing.expect(R.vtable(k) == null);
    const Negative = TypeRegistry(VT, .{ mk(-10), mk(-9) });
    try std.testing.expect(Negative.vtable(@as(?i64, std.math.maxInt(i64))) == null);
}

test "enum and string keys" {
    const VT = struct { name: *const fn () []const u8 };
    const Kind = enum(u8) { fire = 3, ice = 4 };
    const Fire = struct {
        pub const key = Kind.fire;
        pub fn name() []const u8 {
            return "fire";
        }
    };
    const Ice = struct {
        pub const key = Kind.ice;
        pub fn name() []const u8 {
            return "ice";
        }
    };
    const R = TypeRegistry(VT, .{ .fire = Fire, .ice = Ice });
    try std.testing.expectEqualStrings("ice", R.vtable(@as(?Kind, .ice)).?.name());
    try std.testing.expect(R.vtable(@as(?Kind, null)) == null);
    try std.testing.expectEqual(R.Tag.fire, R.tagOf(Kind.fire).?);

    const S1 = struct {
        pub const key = "alpha";
        pub fn name() []const u8 {
            return "a";
        }
    };
    const S2 = struct {
        pub const key = "beta";
        pub fn name() []const u8 {
            return "b";
        }
    };
    const RS = TypeRegistry(VT, .{ S1, S2 });
    try std.testing.expectEqualStrings("b", RS.vtable("beta").?.name());
    try std.testing.expect(RS.vtable("gamma") == null);
}

test "optional wide enum keys preserve their unsigned tags" {
    const Key = enum(u64) { first = 0xffff_ffff_ffff_fffe, last, _ };
    const VT = struct {};
    const First = struct {
        pub const key = Key.first;
    };
    const Last = struct {
        pub const key = Key.last;
    };
    const R = TypeRegistry(VT, .{ First, Last });
    try std.testing.expectEqual(Strategy.blocks, R.strategy);
    try std.testing.expectEqual(@as(?usize, 1), R.indexOf(@as(?Key, .last)));
    try std.testing.expectEqual(@as(?usize, null), R.indexOf(@as(?Key, @fromBackingInt(@intCast(0)))));
}
