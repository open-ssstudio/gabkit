//! Bit helpers. Builtins (`@popCount`, `@ctz`, `@clz`) cover the rest; these exist for the cases GabCore's
//! BitOps got wrong (masks of n bits, including n == width).

const std = @import("std");

/// A mask with the low `n` bits set. `n` may equal the bit width of `T`.
pub fn lowMask(comptime T: type, n: std.math.Log2IntCeil(T)) T {
    const bits = @typeInfo(T).int.bits;
    if (n >= bits) return std.math.maxInt(T);
    return (@as(T, 1) << @intCast(n)) - 1;
}

pub fn testBit(x: anytype, i: std.math.Log2Int(@TypeOf(x))) bool {
    return (x >> i) & 1 == 1;
}

pub fn setBit(x: anytype, i: std.math.Log2Int(@TypeOf(x)), on: bool) @TypeOf(x) {
    const T = @TypeOf(x);
    const m = @as(T, 1) << i;
    return if (on) x | m else x & ~m;
}

/// Iterates the indices of set bits, lowest first.
pub fn SetBitIterator(comptime T: type) type {
    return struct {
        rest: T,

        pub fn next(self: *@This()) ?std.math.Log2Int(T) {
            if (self.rest == 0) return null;
            const i: std.math.Log2Int(T) = @intCast(@ctz(self.rest));
            self.rest &= self.rest - 1;
            return i;
        }
    };
}

pub fn setBits(x: anytype) SetBitIterator(@TypeOf(x)) {
    return .{ .rest = x };
}

test lowMask {
    try std.testing.expectEqual(@as(u32, 0), lowMask(u32, 0));
    try std.testing.expectEqual(@as(u32, 0b111), lowMask(u32, 3));
    try std.testing.expectEqual(@as(u32, 0xffff_ffff), lowMask(u32, 32));
    try std.testing.expectEqual(@as(u64, 0xffff_ffff_ffff), lowMask(u64, 48));
    try std.testing.expectEqual(~@as(u64, 0), lowMask(u64, 64));
}

test setBits {
    var it = setBits(@as(u64, 0b1010_0001));
    try std.testing.expectEqual(@as(?u6, 0), it.next());
    try std.testing.expectEqual(@as(?u6, 5), it.next());
    try std.testing.expectEqual(@as(?u6, 7), it.next());
    try std.testing.expectEqual(@as(?u6, null), it.next());
    try std.testing.expect(testBit(@as(u8, 4), 2));
    try std.testing.expectEqual(@as(u8, 6), setBit(@as(u8, 4), 1, true));
}
