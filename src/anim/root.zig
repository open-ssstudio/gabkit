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

/// Rows from which `resortByYKeyed` packs keys and radix sorts. Measured in user-space instructions on the horde demo
/// (a 60 Hz crowd that moves a few pixels a frame): below about 4000 rows the indirect insertion of `resortByY` costs less
/// (n = 1000: 41k against 55k, n = 3000: 198k against 246k), above it the merge fallback or the long insertion loses
/// to 3 radix passes (n = 5000: 1.49M against 0.4M, n = 10000: 3.1M against 0.7M).
pub const keyed_min = 4096;

/// A re-sort for a table that mostly keeps its order between calls, cheaper than `resortByY` on large tables. The
/// result is the same as `resortByY` and `sortByY`: a stable order by ascending y, NaNs last. Below `keyed_min` rows it
/// is `resortByY`. From there the sort keys are packed beside the indices, so shifting an index never reads `y` through
/// another index, and when the order has moved more than n / 4 positions in total it finishes with 3 radix passes in
/// place of the merge sort. `keys` is caller scratch of at least `2 * indices.len` entries (8 bytes each).
pub fn resortByYKeyed(indices: []u32, y: []const f32, keys: []u64) void {
    const n = indices.len;
    // O(1), and a short `keys` would be a heap overrun in a release build.
    if (keys.len < 2 * n) @panic("resortByYKeyed: keys must hold 2 * indices.len entries");
    if (n < keyed_min) return resortByY(indices, y, std.mem.bytesAsSlice(u32, std.mem.sliceAsBytes(keys)));
    const packed_keys = keys[0..n];
    for (packed_keys, indices) |*k, index| k.* = @as(u64, yKey(y[index])) << 32 | index;
    const budget = n / 4;
    var moves: usize = 0;
    var sorted = true;
    for (1..n) |i| {
        const entry = packed_keys[i];
        const key = entry >> 32;
        var j = i;
        while (j > 0 and key < packed_keys[j - 1] >> 32) : (j -= 1) packed_keys[j] = packed_keys[j - 1];
        packed_keys[j] = entry;
        moves += i - j;
        // A sorted prefix followed by untouched input still sorts to the stable order of the input.
        if (moves > budget) {
            sorted = false;
            break;
        }
    }
    const result = if (sorted) packed_keys else radixByKey(packed_keys, keys[n .. 2 * n]);
    for (indices, result) |*index, k| index.* = @truncate(k);
}

/// Stable LSD radix sort of `entries` by their high 32 bits in three passes of 11, 11 and 10 bits. Returns the slice
/// holding the result, `entries` or `tmp`.
fn radixByKey(entries: []u64, tmp: []u64) []u64 {
    var counts: [3][2048]u32 = @splat(@splat(0));
    for (entries) |e| {
        counts[0][(e >> 32) & 2047] += 1;
        counts[1][(e >> 43) & 2047] += 1;
        counts[2][e >> 54] += 1;
    }
    var from = entries;
    var to = tmp[0..entries.len];
    inline for (0..3) |pass| {
        var sum: u32 = 0;
        for (&counts[pass]) |*c| {
            const count = c.*;
            c.* = sum;
            sum += count;
        }
        for (from) |e| {
            const digit = (e >> (32 + 11 * pass)) & 2047;
            to[counts[pass][digit]] = e;
            counts[pass][digit] += 1;
        }
        std.mem.swap([]u64, &from, &to);
    }
    return from;
}

/// Unsigned key whose order is `yLess`: -0 equals +0, every NaN is equal and last.
fn yKey(v: f32) u32 {
    if (std.math.isNan(v)) return std.math.maxInt(u32);
    const bits: u32 = @bitCast(if (v == 0) @as(f32, 0) else v);
    return if (bits >> 31 != 0) ~bits else bits | 0x8000_0000;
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
    var keys: [8]u64 = undefined;
    indices = .{ 2, 1, 0, 3 };
    resortByYKeyed(&indices, &.{ 5, 0, 5, std.math.nan(f32) }, &keys);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 0, 3 }, &indices);
    // -0 ties with +0, infinities order, and NaNs tie at the end in input order.
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    var wide = [_]u32{ 0, 1, 2, 3, 4, 5, 6 };
    var wide_keys: [14]u64 = undefined;
    var wide_scratch: [7]u32 = undefined;
    resortByYKeyed(&wide, &.{ nan, 0, -0.0, inf, -inf, nan, -1 }, &wide_keys);
    try std.testing.expectEqualSlices(u32, &.{ 4, 6, 1, 2, 3, 0, 5 }, &wide);
    wide = .{ 0, 1, 2, 3, 4, 5, 6 };
    sortByY(&wide, &.{ nan, 0, -0.0, inf, -inf, nan, -1 }, &wide_scratch);
    try std.testing.expectEqualSlices(u32, &.{ 4, 6, 1, 2, 3, 0, 5 }, &wide);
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
        var keyed = order;
        var keys: [2 * n]u64 = undefined;
        resortByY(&order, &y, &scratch);
        try std.testing.expectEqualSlices(u32, &expected, &order);
        const fell_back = std.mem.indexOfNone(u32, &scratch, &.{sentinel}) != null;
        try std.testing.expectEqual(case != .nearly_sorted, fell_back);
        resortByYKeyed(&keyed, &y, &keys);
        try std.testing.expectEqualSlices(u32, &expected, &keyed);
    }
}

test "resortByYKeyed matches sortByY on both sides of keyed_min" {
    const a = std.testing.allocator;
    // -0, +0, NaN and heavy ties in the keys, in the states a re-sort meets. `adjacent_swaps` stays under the n / 4 move
    // budget (the insertion pass finishes the sort); the others overrun it and fall to the radix passes, `reversed` at
    // n = keyed_min among them. `long_sorted_prefix` falls back after a long sorted run, with ties across its boundary.
    const Case = enum { moved_a_little, adjacent_swaps, long_sorted_prefix, scrambled, reversed };
    for ([_]usize{ 2, keyed_min - 1, keyed_min, keyed_min + 3 }) |n| {
        const y = try a.alloc(f32, n);
        defer a.free(y);
        const order = try a.alloc(u32, n);
        defer a.free(order);
        const expected = try a.alloc(u32, n);
        defer a.free(expected);
        const scratch = try a.alloc(u32, n);
        defer a.free(scratch);
        const keys = try a.alloc(u64, 2 * n);
        defer a.free(keys);
        for (std.enums.values(Case)) |case| {
            for (y, 0..) |*v, i| {
                const h = @as(u32, @truncate(i *% 2654435761)) >> 22;
                v.* = switch (i % 29) {
                    0 => std.math.nan(f32),
                    1 => -0.0,
                    2 => 0.0,
                    // Only 40 distinct values in the long-prefix case: ties everywhere, across the boundary too.
                    else => if (case == .long_sorted_prefix) @floatFromInt(h % 40) else @floatFromInt(h),
                };
            }
            for (order, 0..) |*o, i| o.* = @intCast(i);
            switch (case) {
                .moved_a_little => {
                    sortByY(order, y, scratch);
                    for (y, 0..) |*v, i| {
                        if (!std.math.isNan(v.*) and i % 7 == 0) v.* += 1.5;
                    }
                },
                .adjacent_swaps => {
                    // Every 97th neighbouring pair trades keys: a few positions of movement in all.
                    sortByY(order, y, scratch);
                    var i: usize = 0;
                    while (i + 1 < n) : (i += 97) std.mem.swap(f32, &y[order[i]], &y[order[i + 1]]);
                },
                .long_sorted_prefix => {
                    // The first 90% sorted, the last 10% in index order with keys from the same 40 values.
                    sortByY(order[0 .. n - n / 10], y, scratch);
                },
                .scrambled => {},
                .reversed => std.mem.reverse(u32, order),
            }
            @memcpy(expected, order);
            sortByY(expected, y, scratch);
            resortByYKeyed(order, y, keys);
            try std.testing.expectEqualSlices(u32, expected, order);
            // Run again on its own result: already sorted, no moves.
            resortByYKeyed(order, y, keys);
            try std.testing.expectEqualSlices(u32, expected, order);
        }
    }
}
