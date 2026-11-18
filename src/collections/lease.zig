//! Lease pool: the generational lease rules of GabCore's `GParticle` pool, engine-free.
//!
//! - A lease is a `Handle`. Its generation is the lease id: it changes every time the slot is released, so a late
//!   or repeated `release` of an old lease returns `error.StaleHandle` and cannot free the slot's next lease
//!   (GabCore's `Return(obj, expectedLeaseId)` and its "not in the active set" guard).
//! - Every lease may belong to an `Owner` group. `releaseOwner` returns all of an owner's leases at once, in
//!   ascending slot order; `transfer`/`detach` move a lease between owners or to none.
//! - A released slot keeps its value; `acquire` reports `reused` so the caller can reset it instead of
//!   rebuilding it. Slots are reused LIFO.
//! - `releaseOwner` and `collectOwner` scan the slot list: O(slots), meant for pools of hundreds to low
//!   thousands of entries.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Handle = @import("handle.zig").Handle;
const HandlePool = @import("pool.zig").HandlePool;

pub fn LeasePool(comptime T: type) type {
    return struct {
        const Self = @This();

        /// Caller-chosen group id (for example an entity index). `none` is not a group.
        pub const Owner = enum(u32) { none = std.math.maxInt(u32), _ };

        const Entry = struct {
            value: T,
            owner: Owner,
        };

        const Inner = HandlePool(Entry);

        pool: Inner = .empty,

        pub const empty: Self = .{};

        pub const Acquired = struct {
            lease: Handle,
            /// True when the slot kept the value of an earlier lease; `getPtr` it and reset it.
            reused: bool,
        };

        pub const LeaseRef = struct {
            lease: Handle,
            value: *T,
            owner: Owner,
        };

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.pool.deinit(gpa);
        }

        /// `fresh` is stored only when no released slot is available.
        pub fn acquire(self: *Self, gpa: Allocator, owner: Owner, fresh: T) Inner.AcquireError!Acquired {
            const r = try self.pool.acquireRecycled(gpa, .{ .value = fresh, .owner = owner });
            self.pool.ptrAt(r.handle.index).?.owner = owner;
            return .{ .lease = r.handle, .reused = r.reused };
        }

        /// Ends a lease. `error.StaleHandle` for a lease that was already released (double return) or replaced.
        pub fn release(self: *Self, lease: Handle) error{StaleHandle}!void {
            try self.pool.release(lease);
        }

        /// Releases every lease of `owner` and returns how many. `.none` releases nothing.
        pub fn releaseOwner(self: *Self, owner: Owner) u32 {
            if (owner == .none) return 0;
            var n: u32 = 0;
            var it = self.pool.iterator();
            while (it.next()) |e| {
                if (e.ptr.owner != owner) continue;
                self.pool.release(e.handle) catch unreachable;
                n += 1;
            }
            return n;
        }

        /// Appends the live leases of `owner` (ascending slot order) to `out`, for hosts that must stop each one
        /// before `releaseOwner`.
        pub fn collectOwner(self: *Self, gpa: Allocator, owner: Owner, out: *std.ArrayList(Handle)) Allocator.Error!void {
            if (owner == .none) return;
            var it = self.pool.iterator();
            while (it.next()) |e| {
                if (e.ptr.owner == owner) try out.append(gpa, e.handle);
            }
        }

        pub fn transfer(self: *Self, lease: Handle, owner: Owner) error{StaleHandle}!void {
            (try self.pool.getPtr(lease)).owner = owner;
        }

        pub fn detach(self: *Self, lease: Handle) error{StaleHandle}!void {
            return self.transfer(lease, .none);
        }

        pub fn ownerOf(self: *const Self, lease: Handle) error{StaleHandle}!Owner {
            return (try self.pool.get(lease)).owner;
        }

        pub fn isLive(self: *const Self, lease: Handle) bool {
            return self.pool.isValid(lease);
        }

        pub fn get(self: *const Self, lease: Handle) error{StaleHandle}!T {
            return (try self.pool.get(lease)).value;
        }

        pub fn getPtr(self: *Self, lease: Handle) error{StaleHandle}!*T {
            return &(try self.pool.getPtr(lease)).value;
        }

        pub fn liveCount(self: *const Self) u32 {
            return self.pool.count();
        }

        pub fn ownedCount(self: *Self, owner: Owner) u32 {
            if (owner == .none) return 0;
            var n: u32 = 0;
            var it = self.pool.iterator();
            while (it.next()) |e| {
                if (e.ptr.owner == owner) n += 1;
            }
            return n;
        }

        pub const Iterator = struct {
            inner: Inner.Iterator,

            pub fn next(it: *Iterator) ?LeaseRef {
                const e = it.inner.next() orelse return null;
                return .{ .lease = e.handle, .value = &e.ptr.value, .owner = e.ptr.owner };
            }
        };

        /// Live leases in ascending slot order.
        pub fn iterator(self: *Self) Iterator {
            return .{ .inner = self.pool.iterator() };
        }
    };
}

const testing = std.testing;
const Pool = LeasePool(u32);

test "double return and late return are rejected" {
    const gpa = testing.allocator;
    var p: Pool = .empty;
    defer p.deinit(gpa);
    const owner: Pool.Owner = @enumFromInt(1);

    const a = try p.acquire(gpa, owner, 0);
    try testing.expect(!a.reused);
    try p.release(a.lease);
    try testing.expectError(error.StaleHandle, p.release(a.lease));

    // The slot is leased again; the old lease id must not free the new lease.
    const b = try p.acquire(gpa, owner, 0);
    try testing.expect(b.reused);
    try testing.expectEqual(a.lease.index, b.lease.index);
    try testing.expectError(error.StaleHandle, p.release(a.lease));
    try testing.expect(p.isLive(b.lease));
}

test "owner groups" {
    const gpa = testing.allocator;
    var p: Pool = .empty;
    defer p.deinit(gpa);
    const o1: Pool.Owner = @enumFromInt(1);
    const o2: Pool.Owner = @enumFromInt(2);

    const a = try p.acquire(gpa, o1, 1);
    const b = try p.acquire(gpa, o2, 2);
    const c = try p.acquire(gpa, o1, 3);
    const d = try p.acquire(gpa, .none, 4);
    try testing.expectEqual(@as(u32, 2), p.ownedCount(o1));

    var list: std.ArrayList(Handle) = .empty;
    defer list.deinit(gpa);
    try p.collectOwner(gpa, o1, &list);
    try testing.expectEqual(@as(usize, 2), list.items.len);
    try testing.expect(list.items[0].eql(a.lease) and list.items[1].eql(c.lease));

    try p.transfer(c.lease, o2);
    try testing.expectEqual(@as(u32, 1), p.releaseOwner(o1));
    try testing.expect(!p.isLive(a.lease));
    try testing.expect(p.isLive(b.lease) and p.isLive(c.lease));
    try testing.expectEqual(o2, try p.ownerOf(c.lease));

    try p.detach(b.lease);
    try testing.expectEqual(@as(u32, 1), p.releaseOwner(o2));
    try testing.expectEqual(@as(u32, 0), p.releaseOwner(.none));
    try testing.expect(p.isLive(b.lease) and p.isLive(d.lease));
    try testing.expectEqual(@as(u32, 2), p.liveCount());

    // Owner of a reused slot is the new owner, not the old one.
    const e = try p.acquire(gpa, o1, 5);
    try testing.expectEqual(o1, try p.ownerOf(e.lease));
    var it = p.iterator();
    var n: u32 = 0;
    while (it.next()) |_| n += 1;
    try testing.expectEqual(@as(u32, 3), n);
}
