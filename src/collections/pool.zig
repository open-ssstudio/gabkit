//! Generational slot pool. A `Handle` names a slot and the generation it was issued in; releasing a slot bumps
//! its generation, so every older handle to it fails with `error.StaleHandle` instead of aliasing the new
//! occupant.
//!
//! - The free list is LIFO: the most recently released slot is reused first.
//! - Iteration visits live slots in ascending index order.
//! - Storage grows but never shrinks; slot values are left in place on release.
//! - Pointers from `getPtr`/`ptrAt`/iteration are invalidated by the next `acquire`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Handle = @import("handle.zig").Handle;

pub fn HandlePool(comptime T: type) type {
    return struct {
        const Self = @This();

        const Slot = struct {
            value: T,
            generation: u32,
            alive: bool,
        };

        slots: std.ArrayList(Slot) = .empty,
        free: std.ArrayList(u32) = .empty,
        live: u32 = 0,

        pub const empty: Self = .{};

        pub const AcquireError = error{ OutOfMemory, CapacityExceeded };

        pub const Recycled = struct {
            handle: Handle,
            /// True when the slot's previous value was kept (the slot came off the free list).
            reused: bool,
        };

        pub const Entry = struct {
            handle: Handle,
            ptr: *T,
        };

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.slots.deinit(gpa);
            self.free.deinit(gpa);
            self.* = .empty;
        }

        pub fn clone(self: Self, gpa: Allocator) Allocator.Error!Self {
            var slots = try self.slots.clone(gpa);
            errdefer slots.deinit(gpa);
            var free = try self.free.clone(gpa);
            errdefer free.deinit(gpa);
            try free.ensureTotalCapacity(gpa, slots.items.len);
            return .{ .slots = slots, .free = free, .live = self.live };
        }

        pub fn ensureCapacity(self: *Self, gpa: Allocator, n: usize) Allocator.Error!void {
            try self.slots.ensureTotalCapacity(gpa, n);
            try self.free.ensureTotalCapacity(gpa, n);
        }

        /// Stores `value` in a free or new slot.
        pub fn acquire(self: *Self, gpa: Allocator, value: T) AcquireError!Handle {
            const r = try self.acquireRecycled(gpa, value);
            if (r.reused) self.slots.items[r.handle.index].value = value;
            return r.handle;
        }

        /// Like `acquire`, but a slot taken off the free list keeps its previous value (`fresh` is stored only in a
        /// brand-new slot). For pools whose values are reset by the caller.
        pub fn acquireRecycled(self: *Self, gpa: Allocator, fresh: T) AcquireError!Recycled {
            if (self.free.pop()) |index| {
                const slot = &self.slots.items[index];
                slot.alive = true;
                self.live += 1;
                return .{ .handle = .{ .index = index, .generation = slot.generation }, .reused = true };
            }
            if (self.slots.items.len >= Handle.none.index) return error.CapacityExceeded;
            const index: u32 = @intCast(self.slots.items.len);
            // Every slot may end up on the free list, so size it first: `release` then never allocates.
            try self.free.ensureTotalCapacity(gpa, self.slots.items.len + 1);
            try self.slots.append(gpa, .{ .value = fresh, .generation = 1, .alive = true });
            self.live += 1;
            return .{ .handle = .{ .index = index, .generation = 1 }, .reused = false };
        }

        /// Frees the slot. Never allocates: the free list is sized with the slot list.
        pub fn release(self: *Self, h: Handle) error{StaleHandle}!void {
            const slot = try self.slotFor(h);
            self.freeSlot(h.index, slot);
        }

        fn freeSlot(self: *Self, index: u32, slot: *Slot) void {
            slot.alive = false;
            slot.generation +%= 1;
            if (slot.generation == 0) slot.generation = 1;
            self.live -= 1;
            self.free.appendAssumeCapacity(index);
        }

        pub fn isValid(self: *const Self, h: Handle) bool {
            if (h.index >= self.slots.items.len) return false;
            const slot = &self.slots.items[h.index];
            return slot.alive and slot.generation == h.generation;
        }

        pub fn get(self: *const Self, h: Handle) error{StaleHandle}!T {
            if (!self.isValid(h)) return error.StaleHandle;
            return self.slots.items[h.index].value;
        }

        pub fn getPtr(self: *Self, h: Handle) error{StaleHandle}!*T {
            return &(try self.slotFor(h)).value;
        }

        /// Live slot by raw index (for intrusive structures that store indices).
        pub fn ptrAt(self: *Self, index: u32) ?*T {
            if (index >= self.slots.items.len) return null;
            const slot = &self.slots.items[index];
            return if (slot.alive) &slot.value else null;
        }

        pub fn handleAt(self: *const Self, index: u32) ?Handle {
            if (index >= self.slots.items.len) return null;
            const slot = self.slots.items[index];
            return if (slot.alive) .{ .index = index, .generation = slot.generation } else null;
        }

        /// Number of live entries.
        pub fn count(self: *const Self) u32 {
            return self.live;
        }

        /// Number of slots ever created (live or free): the exclusive upper bound of any index.
        pub fn slotCount(self: *const Self) u32 {
            return @intCast(self.slots.items.len);
        }

        /// Releases every live entry; of the entries released here, the lowest index is reused first.
        pub fn clear(self: *Self) void {
            var i = self.slots.items.len;
            while (i > 0) {
                i -= 1;
                const slot = &self.slots.items[i];
                if (slot.alive) self.freeSlot(@intCast(i), slot);
            }
        }

        pub const Iterator = struct {
            pool: *Self,
            next_index: u32 = 0,

            pub fn next(it: *Iterator) ?Entry {
                const items = it.pool.slots.items;
                while (it.next_index < items.len) {
                    const i = it.next_index;
                    it.next_index += 1;
                    const slot = &items[i];
                    if (slot.alive) return .{
                        .handle = .{ .index = i, .generation = slot.generation },
                        .ptr = &slot.value,
                    };
                }
                return null;
            }
        };

        /// Live entries in ascending index order. Releasing the entry just returned is safe.
        pub fn iterator(self: *Self) Iterator {
            return .{ .pool = self };
        }

        fn slotFor(self: *Self, h: Handle) error{StaleHandle}!*Slot {
            if (h.index >= self.slots.items.len) return error.StaleHandle;
            const slot = &self.slots.items[h.index];
            if (!slot.alive or slot.generation != h.generation) return error.StaleHandle;
            return slot;
        }
    };
}

const testing = std.testing;

test "stale handles, generations and LIFO reuse" {
    const gpa = testing.allocator;
    var p: HandlePool(i32) = .empty;
    defer p.deinit(gpa);

    const a = try p.acquire(gpa, 10);
    const b = try p.acquire(gpa, 20);
    try testing.expectEqual(@as(u32, 0), a.index);
    try testing.expectEqual(@as(u32, 1), b.index);
    try testing.expectEqual(@as(u32, 2), p.count());
    try testing.expectEqual(@as(i32, 20), try p.get(b));

    try p.release(a);
    try testing.expectError(error.StaleHandle, p.get(a));
    try testing.expectError(error.StaleHandle, p.release(a));
    try testing.expect(!p.isValid(a));

    const c = try p.acquire(gpa, 30);
    try testing.expectEqual(@as(u32, 0), c.index);
    try testing.expectEqual(@as(u32, 2), c.generation);
    try testing.expectError(error.StaleHandle, p.getPtr(a));
    (try p.getPtr(c)).* += 1;
    try testing.expectEqual(@as(i32, 31), try p.get(c));

    // LIFO: last released is first reused.
    try p.release(b);
    try p.release(c);
    const d = try p.acquire(gpa, 1);
    try testing.expectEqual(c.index, d.index);
    const e = try p.acquire(gpa, 2);
    try testing.expectEqual(b.index, e.index);

    // Zero-initialised and none handles are never live.
    try testing.expect(!p.isValid(.{ .index = 0, .generation = 0 }));
    try testing.expect(!p.isValid(.none));
}

test "iteration order, release during iteration, clear" {
    const gpa = testing.allocator;
    var p: HandlePool(u8) = .empty;
    defer p.deinit(gpa);
    var hs: [5]Handle = undefined;
    for (&hs, 0..) |*h, i| h.* = try p.acquire(gpa, @intCast(i));
    try p.release(hs[1]);
    try p.release(hs[3]);

    var seen: [5]u8 = undefined;
    var n: usize = 0;
    var it = p.iterator();
    while (it.next()) |e| {
        seen[n] = e.ptr.*;
        n += 1;
        try p.release(e.handle);
    }
    try testing.expectEqualSlices(u8, &.{ 0, 2, 4 }, seen[0..n]);
    try testing.expectEqual(@as(u32, 0), p.count());

    _ = try p.acquire(gpa, 9);
    _ = try p.acquire(gpa, 9);
    p.clear();
    try testing.expectEqual(@as(u32, 0), p.count());
    const h = try p.acquire(gpa, 1);
    try testing.expectEqual(@as(u32, 2), h.index); // cleared slots were 2 and 4
}

test "recycled keeps the previous value, clone copies" {
    const gpa = testing.allocator;
    var p: HandlePool(i32) = .empty;
    defer p.deinit(gpa);
    const a = try p.acquireRecycled(gpa, 5);
    try testing.expect(!a.reused);
    (try p.getPtr(a.handle)).* = 99;
    try p.release(a.handle);
    const b = try p.acquireRecycled(gpa, 5);
    try testing.expect(b.reused);
    try testing.expectEqual(@as(i32, 99), try p.get(b.handle));

    var q = try p.clone(gpa);
    defer q.deinit(gpa);
    try testing.expectEqual(@as(i32, 99), try q.get(b.handle));
    try q.release(b.handle);
    try testing.expect(p.isValid(b.handle));
}

test "generation wrap skips zero" {
    const gpa = testing.allocator;
    var p: HandlePool(u8) = .empty;
    defer p.deinit(gpa);
    var h = try p.acquire(gpa, 0);
    p.slots.items[0].generation = std.math.maxInt(u32);
    h.generation = std.math.maxInt(u32);
    try p.release(h);
    const h2 = try p.acquire(gpa, 0);
    try testing.expectEqual(@as(u32, 1), h2.generation);
}
