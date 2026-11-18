//! Generational handle: `{index, generation}`, plain data that crosses the C ABI as one `u64`.
//!
//! Generations start at 1 and skip 0 when they wrap, so a zero-initialised handle (`index 0, generation 0`) is
//! never live, and `none` (index `maxInt(u32)`) is never produced by a pool.

const std = @import("std");

pub const Handle = extern struct {
    index: u32,
    generation: u32,

    pub const none: Handle = .{ .index = std.math.maxInt(u32), .generation = 0 };

    pub fn isNone(h: Handle) bool {
        return h.index == none.index;
    }

    pub fn eql(a: Handle, b: Handle) bool {
        return a.index == b.index and a.generation == b.generation;
    }

    /// Wire form: index in the low 32 bits, generation in the high 32 bits.
    pub fn toU64(h: Handle) u64 {
        return @as(u64, h.index) | (@as(u64, h.generation) << 32);
    }

    pub fn fromU64(v: u64) Handle {
        return .{ .index = @truncate(v), .generation = @truncate(v >> 32) };
    }
};

test Handle {
    const h: Handle = .{ .index = 7, .generation = 3 };
    try std.testing.expectEqual(@as(u64, 0x0000_0003_0000_0007), h.toU64());
    try std.testing.expect(Handle.fromU64(h.toU64()).eql(h));
    try std.testing.expect(Handle.none.isNone());
    try std.testing.expect(!h.isNone());
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Handle));
}
