//! `Group`: the motions an owner started, kept as a fixed list of handles so the owner can end them together (LitMotion's
//! `CompositeMotionHandle`). An entity keeps one and calls `cancelAll` when it dies; a screen calls `completeAll` when
//! the player skips. Motions carry nothing for it: the cost is the owner's list.

const std = @import("std");
const motions = @import("motions.zig");

const Motions = motions.Motions;
const Handle = motions.Handle;

/// A list of up to `capacity` handles. A handle of an item of a sequence stands for its whole timeline (`cancelRoot`,
/// `completeRoot`). Handles go stale when their motion ends; `add` drops those to make room.
pub fn Group(comptime capacity: usize) type {
    return struct {
        handles: [capacity]Handle = undefined,
        len: usize = 0,

        const Self = @This();

        /// Keeps `h`. When the list is full it first forgets the motions that have ended; `error.GroupFull` when all are
        /// still running.
        pub fn add(g: *Self, bank: *const Motions, h: Handle) error{GroupFull}!void {
            if (g.len == capacity) g.prune(bank);
            if (g.len == capacity) return error.GroupFull;
            g.handles[g.len] = h;
            g.len += 1;
        }

        /// Forgets the handles whose motion has ended.
        pub fn prune(g: *Self, bank: *const Motions) void {
            var n: usize = 0;
            for (g.handles[0..g.len]) |h| if (bank.isActive(h)) {
                g.handles[n] = h;
                n += 1;
            };
            g.len = n;
        }

        /// Cancels every motion still running (`cancelled` events) and empties the list. Returns how many were cancelled.
        pub fn cancelAll(g: *Self, bank: *Motions) u32 {
            var n: u32 = 0;
            for (g.handles[0..g.len]) |h| n += @intFromBool(bank.cancelRoot(h));
            g.len = 0;
            return n;
        }

        /// Jumps every motion still running to its end (`completed` events). Endless ones cannot complete and stay in the
        /// list; the others leave it. Returns how many were completed.
        pub fn completeAll(g: *Self, bank: *Motions) u32 {
            var n: u32 = 0;
            for (g.handles[0..g.len]) |h| n += @intFromBool(bank.completeRoot(h));
            // A completed motion is no longer active, though readable until the next step.
            g.prune(bank);
            return n;
        }

        /// Whether any motion of the list is still running: an owner waits for the group with it.
        pub fn isActive(g: *const Self, bank: *const Motions) bool {
            for (g.handles[0..g.len]) |h| if (bank.isActive(h)) return true;
            return false;
        }

        /// Forgets every handle, leaving the motions running.
        pub fn clear(g: *Self) void {
            g.len = 0;
        }
    };
}

const testing = std.testing;
const Spec = motions.Spec;

test "a group cancels and completes what its owner started, and makes room from ended motions" {
    var bank = try Motions.init(testing.allocator, .{ .capacity = 16, .general_capacity = 16 });
    defer bank.deinit(testing.allocator);
    var group: Group(3) = .{};
    const a = try bank.start(Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    const seq = try bank.sequence(.{});
    const item = try bank.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 1 }));
    const forever = try bank.start(Spec.tween(f32, 0, 1, .{ .duration = 1, .loops = .infinite }));
    try group.add(&bank, a);
    try group.add(&bank, item);
    try group.add(&bank, forever);
    try testing.expectError(error.GroupFull, group.add(&bank, a));
    try testing.expect(group.isActive(&bank));

    // The endless one stays; the item completes its whole sequence.
    try testing.expectEqual(@as(u32, 2), group.completeAll(&bank));
    try testing.expectEqual(@as(usize, 1), group.len);
    try testing.expect(!bank.isActive(seq));
    try testing.expectEqual(@as(?f32, 1), bank.get(f32, a));

    try testing.expectEqual(@as(u32, 1), group.cancelAll(&bank));
    try testing.expect(!group.isActive(&bank));
    try testing.expectEqual(@as(usize, 0), group.len);

    // A full list of ended motions makes room.
    var small: Group(1) = .{};
    const short = try bank.start(Spec.tween(f32, 0, 1, .{ .duration = 0.1 }));
    try small.add(&bank, short);
    _ = bank.step(0.2, 0.2);
    try small.add(&bank, try bank.start(Spec.tween(f32, 0, 1, .{ .duration = 1 })));
    try testing.expectEqual(@as(usize, 1), small.len);
    small.clear();
    try testing.expectEqual(@as(usize, 0), small.len);
}
