//! Inline string with a hard capacity: `len` followed by `N` bytes, no allocation, C-ABI layout. Bytes past
//! `len` are always zero, so two equal strings are also bytewise equal. Content is not validated as UTF-8.

const std = @import("std");
const gk_hash = @import("gk_hash");

pub fn FixedString(comptime N: usize) type {
    if (N == 0 or N > std.math.maxInt(u16)) @compileError("FixedString capacity must be in 1..65535");
    const Len = if (N <= std.math.maxInt(u8)) u8 else u16;

    return extern struct {
        len: Len = 0,
        bytes: [N]u8 = @splat(0),

        const Self = @This();
        pub const capacity = N;

        pub const empty: Self = .{};

        pub fn init(s: []const u8) error{CapacityExceeded}!Self {
            var r: Self = .{};
            try r.set(s);
            return r;
        }

        /// Replaces the content. On error the string is unchanged.
        pub fn set(self: *Self, s: []const u8) error{CapacityExceeded}!void {
            if (s.len > N) return error.CapacityExceeded;
            self.bytes = @splat(0);
            @memcpy(self.bytes[0..s.len], s);
            self.len = @intCast(s.len);
        }

        pub fn clear(self: *Self) void {
            self.* = .{};
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }

        pub fn eql(a: *const Self, b: *const Self) bool {
            return std.mem.eql(u8, a.slice(), b.slice());
        }

        pub fn eqlSlice(self: *const Self, s: []const u8) bool {
            return std.mem.eql(u8, self.slice(), s);
        }

        pub fn hash32(self: *const Self) u32 {
            return gk_hash.fnv32(self.slice());
        }
    };
}

test FixedString {
    const S = FixedString(8);
    var s = try S.init("hello");
    try std.testing.expectEqualStrings("hello", s.slice());
    try std.testing.expect(s.eqlSlice("hello"));
    try std.testing.expectError(error.CapacityExceeded, s.set("123456789"));
    try std.testing.expectEqualStrings("hello", s.slice());
    try s.set("12345678");
    try std.testing.expectEqual(@as(usize, 8), s.slice().len);
    try s.set("ab");
    // Tail is zeroed, so equal strings are bytewise equal.
    const t = try S.init("ab");
    try std.testing.expect(s.eql(&t));
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&s), std.mem.asBytes(&t));
    try std.testing.expectEqual(gk_hash.fnv32("ab"), s.hash32());
    s.clear();
    try std.testing.expectEqual(@as(usize, 0), s.slice().len);
}

test "layout" {
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(FixedString(31)));
    try std.testing.expectEqual(@as(usize, 1), @alignOf(FixedString(31)));
    try std.testing.expectEqual(@as(usize, 302), @sizeOf(FixedString(300)));
}
