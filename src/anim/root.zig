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
}
