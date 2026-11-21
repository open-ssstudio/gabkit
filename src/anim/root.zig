//! Frame-by-frame sprite presentation. The simulation decides. Animation describes.
const std = @import("std");
const format = @import("set.zig");
const playback = @import("player.zig");

pub const SpriteSet = format.SpriteSet;
pub const Page = format.Page;
pub const Region = format.Region;
pub const Clip = format.Clip;
pub const Frame = format.Frame;
pub const Event = format.Event;
pub const Name = format.Name;
pub const Header = format.Header;
pub const Loop = format.Loop;
pub const Alpha = format.Alpha;
pub const Player = playback.Player;
pub const EventSink = playback.EventSink;

/// Sort indices by ascending y, preserving input order on ties. NaNs sort last.
pub fn sortByY(indices: []u32, y: []const f32, scratch: []u32) void {
    std.debug.assert(scratch.len >= indices.len);
    if (indices.len < 2) return;
    var from = indices;
    var to = scratch[0..indices.len];
    var width: usize = 1;
    while (width < indices.len) : (width *|= 2) {
        var start: usize = 0;
        while (start < indices.len) {
            const mid = @min(start +| width, indices.len);
            const end = @min(mid +| width, indices.len);
            var left = start;
            var right = mid;
            for (to[start..end]) |*out| {
                if (right < end and (left == mid or yLess(y[from[right]], y[from[left]]))) {
                    out.* = from[right];
                    right += 1;
                } else {
                    out.* = from[left];
                    left += 1;
                }
            }
            start = end;
        }
        std.mem.swap([]u32, &from, &to);
    }
    if (from.ptr != indices.ptr) @memcpy(indices, from);
}

/// Re-sort indices that a previous frame left sorted. The result equals `sortByY` on the same
/// input. Insertion sort costs O(n + inversions). After more than 8 moves per index it finishes
/// with `sortByY`, so a scrambled order costs at most O(n log n) more.
pub fn resortByY(indices: []u32, y: []const f32, scratch: []u32) void {
    std.debug.assert(scratch.len >= indices.len);
    if (indices.len < 2) return;
    const budget = indices.len *| 8;
    var moves: usize = 0;
    for (1..indices.len) |i| {
        const index = indices[i];
        var j = i;
        while (j > 0 and yLess(y[index], y[indices[j - 1]])) : (j -= 1) indices[j] = indices[j - 1];
        indices[j] = index;
        moves += i - j;
        // A sorted prefix followed by untouched input still merges to the stable order of the input.
        if (moves > budget) return sortByY(indices, y, scratch);
    }
}

fn yLess(a: f32, b: f32) bool {
    return a < b or (!std.math.isNan(a) and std.math.isNan(b));
}

test {
    _ = format;
    _ = playback;
    _ = @import("tests.zig");
}

test "stable y order" {
    var indices = [_]u32{ 2, 1, 0, 3 };
    var scratch: [4]u32 = undefined;
    sortByY(&indices, &.{ 5, 0, 5, std.math.nan(f32) }, &scratch);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 0, 3 }, &indices);
    resortByY(indices[0..0], &.{}, &scratch);
    indices = .{ 2, 1, 0, 3 };
    resortByY(&indices, &.{ 5, 0, 5, std.math.nan(f32) }, &scratch);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 0, 3 }, &indices);
}

test "resortByY matches sortByY and only falls back on scrambled input" {
    const n = 512;
    const sentinel = 0xdead_beef;
    var y: [n]f32 = undefined;
    var order: [n]u32 = undefined;
    var expected: [n]u32 = undefined;
    var scratch: [n]u32 = undefined;
    // Hashed keys quantized into 64 buckets give ties; every 37th key is NaN.
    for (&y, 0..) |*v, i| {
        const h = @as(u32, @truncate(i *% 2654435761)) >> 26;
        v.* = if (i % 37 == 0) std.math.nan(f32) else @floatFromInt(h);
    }
    const Case = enum { scrambled, nearly_sorted, reversed };
    for (std.enums.values(Case)) |case| {
        for (&order, 0..) |*o, i| o.* = @intCast(i);
        switch (case) {
            .scrambled => {},
            .nearly_sorted => {
                sortByY(&order, &y, &scratch);
                // Nudge keys as if each entity moved a little since the last frame.
                for (&y, 0..) |*v, i| {
                    if (!std.math.isNan(v.*)) v.* += if (i % 3 == 0) 0.6 else if (i % 3 == 1) -0.6 else 0;
                }
            },
            .reversed => std.mem.reverse(u32, &order),
        }
        expected = order;
        sortByY(&expected, &y, &scratch);
        @memset(&scratch, sentinel);
        resortByY(&order, &y, &scratch);
        try std.testing.expectEqualSlices(u32, &expected, &order);
        const fell_back = std.mem.indexOfNone(u32, &scratch, &.{sentinel}) != null;
        try std.testing.expectEqual(case != .nearly_sorted, fell_back);
    }
}
