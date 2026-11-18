//! Field-wise merge of two plain structs, with the strategy per field declared on the type:
//!
//!     pub const merge_strategy = .{ .hp = .max, .gold = .sum, .stats = .merge };
//!
//! Strategies: `.last` (take `b`; the default for unlisted fields), `.sum` (integers saturate with `+|`, floats
//! add), `.max`, `.min` (ints, floats; bool as or/and), `.merge` (struct field: recurse with its own
//! `merge_strategy`). A strategy that does not fit the field type, or names a missing field, is a compile error.

const std = @import("std");

pub const Strategy = enum { last, sum, max, min, merge };

pub fn merge(comptime T: type, a: T, b: T) T {
    const info = switch (@typeInfo(T)) {
        .@"struct" => |s| s,
        else => @compileError("merge: " ++ @typeName(T) ++ " is not a struct"),
    };
    comptime checkStrategyNames(T);
    var out: T = undefined;
    inline for (info.field_names, info.field_types) |name, F| {
        @field(out, name) = mergeField(F, comptime strategyOf(T, name), @field(a, name), @field(b, name));
    }
    return out;
}

/// The zero value of `T`.
pub fn clear(comptime T: type) T {
    return std.mem.zeroes(T);
}

fn strategyOf(comptime T: type, comptime name: []const u8) Strategy {
    if (!@hasDecl(T, "merge_strategy")) return .last;
    const decl = T.merge_strategy;
    if (!@hasField(@TypeOf(decl), name)) return .last;
    return @field(decl, name);
}

fn checkStrategyNames(comptime T: type) void {
    if (!@hasDecl(T, "merge_strategy")) return;
    inline for (@typeInfo(@TypeOf(T.merge_strategy)).@"struct".field_names) |name| {
        if (!@hasField(T, name)) @compileError(@typeName(T) ++ ".merge_strategy names unknown field '" ++ name ++ "'");
    }
}

fn mergeField(comptime F: type, comptime s: Strategy, a: F, b: F) F {
    switch (s) {
        .last => return b,
        .merge => switch (@typeInfo(F)) {
            .@"struct" => return merge(F, a, b),
            else => @compileError("merge strategy .merge needs a struct field, got " ++ @typeName(F)),
        },
        .sum => switch (@typeInfo(F)) {
            .int => return a +| b,
            .float => return a + b,
            else => @compileError("merge strategy .sum needs an int or float field, got " ++ @typeName(F)),
        },
        .max => switch (@typeInfo(F)) {
            .int, .float => return @max(a, b),
            .bool => return a or b,
            else => @compileError("merge strategy .max needs an int, float or bool field, got " ++ @typeName(F)),
        },
        .min => switch (@typeInfo(F)) {
            .int, .float => return @min(a, b),
            .bool => return a and b,
            else => @compileError("merge strategy .min needs an int, float or bool field, got " ++ @typeName(F)),
        },
    }
}

const Inner = struct {
    kills: u16 = 0,
    best: f32 = 0,
    pub const merge_strategy = .{ .kills = .sum, .best = .max };
};

const Progress = struct {
    hp: i32 = 0,
    gold: u32 = 0,
    ping: f32 = 0,
    low: i8 = 0,
    seen: bool = false,
    all: bool = true,
    name: u8 = 0,
    inner: Inner = .{},
    other: Inner = .{},

    pub const merge_strategy = .{
        .hp = .max,
        .gold = .sum,
        .ping = .sum,
        .low = .min,
        .seen = .max,
        .all = .min,
        .inner = .merge,
    };
};

test merge {
    const a: Progress = .{ .hp = 10, .gold = 4_000_000_000, .ping = 1.5, .low = 3, .seen = false, .all = true, .name = 1, .inner = .{ .kills = 7, .best = 2 }, .other = .{ .kills = 1 } };
    const b: Progress = .{ .hp = 5, .gold = 500_000_000, .ping = 2.0, .low = -2, .seen = true, .all = false, .name = 2, .inner = .{ .kills = 3, .best = 9 }, .other = .{ .kills = 2 } };
    const m = merge(Progress, a, b);
    try std.testing.expectEqual(@as(i32, 10), m.hp);
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), m.gold); // saturates
    try std.testing.expectEqual(@as(f32, 3.5), m.ping);
    try std.testing.expectEqual(@as(i8, -2), m.low);
    try std.testing.expect(m.seen);
    try std.testing.expect(!m.all);
    try std.testing.expectEqual(@as(u8, 2), m.name); // default .last
    try std.testing.expectEqual(@as(u16, 10), m.inner.kills);
    try std.testing.expectEqual(@as(f32, 9), m.inner.best);
    try std.testing.expectEqual(@as(u16, 2), m.other.kills); // Inner has strategies, but the field has none: .last
}

test "sum saturates at the negative end and merge is not commutative for .last" {
    const S = struct {
        x: i8 = 0,
        y: u8 = 0,
        pub const merge_strategy = .{ .x = .sum };
    };
    try std.testing.expectEqual(@as(i8, -128), merge(S, .{ .x = -100 }, .{ .x = -100 }).x);
    try std.testing.expectEqual(@as(u8, 2), merge(S, .{ .y = 1 }, .{ .y = 2 }).y);
    try std.testing.expectEqual(@as(u8, 1), merge(S, .{ .y = 2 }, .{ .y = 1 }).y);
}

test clear {
    const c = clear(Progress);
    try std.testing.expectEqual(@as(u32, 0), c.gold);
    try std.testing.expect(!c.all);
    try std.testing.expectEqual(@as(u16, 0), c.inner.kills);
}
