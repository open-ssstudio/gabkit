//! The plain-data rule for parts (and any World type): no pointers, slices, functions or allocators anywhere in
//! the type, so it can be hashed, snapshotted and migrated. Every struct field also needs a default.

const std = @import("std");

/// Plain except defaults: true when `T` holds only scalars, enums, arrays, optionals and structs or unions of those.
pub fn isPlain(comptime T: type) bool {
    return comptime check(T);
}

/// Compile error naming the offending field path when `T` is not plain data or a field lacks a default.
pub fn assertPlain(comptime T: type) void {
    comptime {
        @setEvalBranchQuota(100_000);
        walk(T, @typeName(T));
    }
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

fn walk(comptime T: type, comptime path: []const u8) void {
    switch (@typeInfo(T)) {
        .bool, .int, .float, .@"enum", .void => {},
        .array => |a| walk(a.child, path ++ "[]"),
        .optional => |o| walk(o.child, path),
        .@"struct" => |s| inline for (s.field_names, s.field_types, s.field_attrs) |name, F, attrs| {
            if (attrs.default_value_ptr == null) @compileError("field without a default: " ++ path ++ "." ++ name);
            walk(F, path ++ "." ++ name);
        },
        .@"union" => |u| inline for (u.field_names, u.field_types) |name, F| walk(F, path ++ "." ++ name),
        else => @compileError("not plain data: " ++ path ++ ": " ++ @typeName(T)),
    }
}

test "plain data check" {
    const Good = struct { a: f32 = 0, b: [3]u8 = @splat(0), c: ?u16 = null };
    const Bad = struct { a: []const u8 = "" };
    const BadNested = struct { g: Good = .{}, p: ?*const u8 = null };
    try std.testing.expect(isPlain(Good));
    try std.testing.expect(!isPlain(Bad));
    try std.testing.expect(!isPlain(BadNested));
}
