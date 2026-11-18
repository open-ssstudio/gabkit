//! Columnar stores: a struct-of-arrays table over `std.MultiArrayList(T)`, plus `{start, len}` windows for
//! variable-length sub-lists kept in a second table.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// A run of rows in another table. Stored in a row as two u32s, so a window survives recording as plain data.
pub const Window = struct {
    start: u32 = 0,
    len: u32 = 0,

    pub const empty: Window = .{};

    pub fn end(w: Window) u32 {
        return w.start + w.len;
    }
};

pub fn Columns(comptime T: type) type {
    return struct {
        list: std.MultiArrayList(T) = .empty,

        const Self = @This();
        pub const Field = std.MultiArrayList(T).Field;

        pub fn deinit(s: *Self, gpa: Allocator) void {
            s.list.deinit(gpa);
            s.* = undefined;
        }

        pub fn len(s: Self) u32 {
            return @intCast(s.list.len);
        }

        /// Drops the rows, keeps the buffers for reuse.
        pub fn clear(s: *Self) void {
            s.list.clearRetainingCapacity();
        }

        /// Appends one row and returns its index.
        pub fn append(s: *Self, gpa: Allocator, row: T) Allocator.Error!u32 {
            const i = s.len();
            try s.list.append(gpa, row);
            return i;
        }

        /// Appends the rows and returns the window they occupy.
        pub fn appendSlice(s: *Self, gpa: Allocator, rows: []const T) Allocator.Error!Window {
            const start = s.len();
            try s.list.ensureUnusedCapacity(gpa, rows.len);
            for (rows) |r| s.list.appendAssumeCapacity(r);
            return .{ .start = start, .len = @intCast(rows.len) };
        }

        pub fn get(s: Self, i: u32) T {
            return s.list.get(i);
        }

        pub fn column(s: Self, comptime f: Field) []@FieldType(T, @tagName(f)) {
            return s.list.items(f);
        }

        /// The part of one column covered by `w`. Asserts the window is inside the table.
        pub fn windowOf(s: Self, comptime f: Field, w: Window) []@FieldType(T, @tagName(f)) {
            std.debug.assert(@as(u64, w.start) + w.len <= s.list.len);
            return s.list.items(f)[w.start..][0..w.len];
        }
    };
}

test "columns and windows" {
    const gpa = std.testing.allocator;
    const Ev = struct { tick: u32, amount: i16 };
    var c: Columns(Ev) = .{};
    defer c.deinit(gpa);

    try std.testing.expectEqual(@as(u32, 0), try c.append(gpa, .{ .tick = 1, .amount = -3 }));
    const w = try c.appendSlice(gpa, &.{ .{ .tick = 2, .amount = 5 }, .{ .tick = 3, .amount = 7 } });
    try std.testing.expectEqual(Window{ .start = 1, .len = 2 }, w);
    try std.testing.expectEqual(@as(u32, 3), w.end());
    try std.testing.expectEqualSlices(u32, &.{ 2, 3 }, c.windowOf(.tick, w));
    try std.testing.expectEqual(@as(i16, 7), c.get(2).amount);
    c.clear();
    try std.testing.expectEqual(@as(u32, 0), c.len());
}
