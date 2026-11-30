//! The plain-data rule for parts (and any World type): no pointers, slices, functions or allocators anywhere in
//! the type, so it can be hashed, snapshotted and migrated. Every struct field also needs a default.

const std = @import("std");
const foundation = @import("gk_foundation");

/// Plain except defaults: true when `T` holds only scalars, enums, arrays, optionals and structs or unions of those.
pub fn isPlain(comptime T: type) bool {
    return comptime check(T);
}

/// Compile error naming the offending field path when `T` is not plain data or a field lacks a default.
pub fn assertPlain(comptime T: type) void {
    comptime foundation.plain.walk(T, @typeName(T), struct {});
}

fn check(comptime T: type) bool {
    @setEvalBranchQuota(100_000);
    return switch (@typeInfo(T)) {
        .bool, .int, .float, .@"enum", .void => true,
        .array => |a| check(a.child),
        .optional => |o| check(o.child),
        .@"struct" => |s| inline for (s.field_types) |F| {
            if (!check(F)) break false;
        } else true,
        .@"union" => |u| inline for (u.field_types) |F| {
            if (!check(F)) break false;
        } else true,
        else => false,
    };
}

test "plain data check" {
    const Good = struct { a: f32 = 0, b: [3]u8 = @splat(0), c: ?u16 = null };
    const Bad = struct { a: []const u8 = "" };
    const BadNested = struct { g: Good = .{}, p: ?*const u8 = null };
    comptime assertPlain(Good);
    try std.testing.expect(isPlain(Good));
    try std.testing.expect(!isPlain(Bad));
    try std.testing.expect(!isPlain(BadNested));
}
