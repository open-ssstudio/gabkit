//! An allocator that forwards to another and counts every call, so a frame can be proven allocation free.
const std = @import("std");

pub const Counting = struct {
    child: std.mem.Allocator,
    /// Successful allocs, resizes and remaps. Frees are not counted: a frame that frees must have allocated.
    calls: usize = 0,
    bytes: usize = 0,

    pub fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const result = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.calls += 1;
        self.bytes += len;
        return result;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ra)) return false;
        self.calls += 1;
        self.bytes += new_len -| memory.len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const result = self.child.rawRemap(memory, alignment, new_len, ra) orelse return null;
        self.calls += 1;
        self.bytes += new_len -| memory.len;
        return result;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ra);
    }
};

test "counts allocations, resizes and ignores frees" {
    var counting: Counting = .{ .child = std.testing.allocator };
    const a = counting.allocator();
    const bytes = try a.alloc(u8, 16);
    try std.testing.expectEqual(@as(usize, 1), counting.calls);
    a.free(bytes);
    try std.testing.expectEqual(@as(usize, 1), counting.calls);
    try std.testing.expectEqual(@as(usize, 16), counting.bytes);
}
