//! Resource cache policy: TTL eviction with reserve counts (ResourceTimeManager), keyed refcounts and label sets
//! (ResourceReferencePolicy / ResourceLoader), and the allocator-key stack (ResourcesContext). The host performs the
//! actual loading and releasing; these types only decide and report what to release.

const std = @import("std");

pub const TimeType = enum(u8) {
    immediate = 0,
    short = 1,
    medium = 2,
    long = 3,
    _,

    /// Ticks (one `TtlTable.update` per tick) an unreferenced resource stays alive. Unknown types use `short`.
    pub fn ttl(self: TimeType) f32 {
        return switch (self) {
            .immediate => 10,
            .short => 60,
            .medium => 180,
            .long => 300,
            _ => 60,
        };
    }
};

/// Reserve-counted TTL table. Each `update` is one tick: entries that are not reserved and not the key currently
/// shown lose 1 from their time and are evicted at <= 0.
pub fn TtlTable(comptime Key: type) type {
    return struct {
        const Self = @This();

        pub const TimeTypeFn = *const fn (ctx: ?*anyopaque, key: Key) TimeType;

        pub const Entry = struct {
            key: Key,
            time: f32,
            /// Byte-wide like the original: 256 reserves wrap to 0.
            ref_count: u8,
        };

        entries: std.ArrayList(Entry) = .empty,
        time_type_fn: TimeTypeFn,
        ctx: ?*anyopaque = null,

        pub fn init(time_type_fn: TimeTypeFn, ctx: ?*anyopaque) Self {
            return .{ .time_type_fn = time_type_fn, .ctx = ctx };
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            self.entries.deinit(gpa);
        }

        pub fn count(self: Self) usize {
            return self.entries.items.len;
        }

        fn indexOf(self: Self, key: Key) ?usize {
            for (self.entries.items, 0..) |e, i| if (std.meta.eql(e.key, key)) return i;
            return null;
        }

        pub fn get(self: Self, key: Key) ?Entry {
            return if (self.indexOf(key)) |i| self.entries.items[i] else null;
        }

        /// Starts tracking `key`, or refreshes its time. A count of 0 or 1 resets to 0; higher counts are kept.
        pub fn add(self: *Self, gpa: std.mem.Allocator, key: Key, time_type: TimeType) std.mem.Allocator.Error!void {
            if (self.indexOf(key)) |i| {
                const e = &self.entries.items[i];
                if (e.ref_count <= 1) e.ref_count = 0;
                e.time = time_type.ttl();
                return;
            }
            try self.entries.append(gpa, .{ .key = key, .time = time_type.ttl(), .ref_count = 0 });
        }

        pub fn reserve(self: *Self, key: Key) void {
            if (self.indexOf(key)) |i| self.entries.items[i].ref_count +%= 1;
        }

        /// Drops all reserves and restarts the clock with the type the host reports for `key`.
        pub fn stopReserve(self: *Self, key: Key) void {
            const i = self.indexOf(key) orelse return;
            const e = &self.entries.items[i];
            e.ref_count = 0;
            e.time = self.time_type_fn(self.ctx, key).ttl();
        }

        pub fn free(self: *Self, key: Key) void {
            const i = self.indexOf(key) orelse return;
            const e = &self.entries.items[i];
            if (e.ref_count > 0) e.ref_count -= 1;
        }

        pub fn freeAll(self: *Self) void {
            for (self.entries.items) |*e| {
                if (e.ref_count > 0) e.ref_count -= 1;
                e.time = self.time_type_fn(self.ctx, e.key).ttl();
            }
        }

        pub fn clear(self: *Self) void {
            self.entries.clearRetainingCapacity();
        }

        /// One tick. Evicted keys are appended to `released` in eviction order (swap-remove order, as the original);
        /// the host releases them afterwards. `current_shower` is never aged.
        pub fn update(self: *Self, gpa: std.mem.Allocator, current_shower: ?Key, released: *std.ArrayList(Key)) std.mem.Allocator.Error!void {
            const ReleaseList = struct {
                allocator: std.mem.Allocator,
                keys: *std.ArrayList(Key),

                fn append(out: @This(), key: Key) std.mem.Allocator.Error!void {
                    try out.keys.append(out.allocator, key);
                }
            };
            const pinned: []const Key = if (current_shower) |key| &.{key} else &.{};
            try self.updatePinned(pinned, ReleaseList{ .allocator = gpa, .keys = released }, ReleaseList.append);
        }

        /// One tick, emitting each release before removing it. Pinned keys are never aged.
        pub fn updatePinned(self: *Self, pinned: []const Key, out: anytype, comptime release: fn (@TypeOf(out), Key) std.mem.Allocator.Error!void) std.mem.Allocator.Error!void {
            var i: usize = 0;
            entries: while (i < self.entries.items.len) {
                const e = &self.entries.items[i];
                if (e.ref_count == 0) {
                    for (pinned) |key| if (std.meta.eql(e.key, key)) {
                        i += 1;
                        continue :entries;
                    };
                    if (e.time <= 1) {
                        try release(out, e.key);
                        _ = self.entries.swapRemove(i);
                        continue;
                    }
                    e.time -= 1;
                }
                i += 1;
            }
        }
    };
}

/// Interning keyed refcounts plus label -> key sets. Key and label strings are copied into an internal arena and
/// stay valid (also inside `Released` slices) until `deinit`.
pub const AssetCache = struct {
    arena: std.heap.ArenaAllocator,
    counts: std.StringArrayHashMapUnmanaged(u32) = .empty,
    labels: std.StringArrayHashMapUnmanaged(std.StringArrayHashMapUnmanaged(void)) = .empty,

    pub const Error = error{ OutOfMemory, NotFound };

    /// What the host should release after `releaseLabel`: assets whose count reached 0, and the label itself when
    /// every asset in it was released.
    pub const Released = struct {
        assets: std.ArrayList([]const u8) = .empty,
        label_removed: bool = false,

        pub fn deinit(self: *Released, gpa: std.mem.Allocator) void {
            self.assets.deinit(gpa);
        }
    };

    pub fn init(gpa: std.mem.Allocator) AssetCache {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *AssetCache, gpa: std.mem.Allocator) void {
        for (self.labels.values()) |*set| set.deinit(gpa);
        self.labels.deinit(gpa);
        self.counts.deinit(gpa);
        self.arena.deinit();
    }

    fn intern(self: *AssetCache, s: []const u8) Error![]const u8 {
        return self.arena.allocator().dupe(u8, s);
    }

    pub fn increaseRef(self: *AssetCache, gpa: std.mem.Allocator, key: []const u8) Error!void {
        const gop = try self.counts.getOrPut(gpa, key);
        if (gop.found_existing) {
            gop.value_ptr.* += 1;
        } else {
            gop.key_ptr.* = try self.intern(key);
            gop.value_ptr.* = 1;
        }
    }

    /// Returns the remaining count (0 removes the key). `error.NotFound` ("Key not found") for an unknown key.
    pub fn decreaseRef(self: *AssetCache, key: []const u8) Error!u32 {
        const idx = self.counts.getIndex(key) orelse return error.NotFound;
        const v = self.counts.values()[idx];
        if (v <= 1) {
            self.counts.orderedRemoveAt(idx);
            return 0;
        }
        self.counts.values()[idx] = v - 1;
        return v - 1;
    }

    pub fn refCount(self: AssetCache, key: []const u8) u32 {
        return self.counts.get(key) orelse 0;
    }

    pub fn addLabel(self: *AssetCache, gpa: std.mem.Allocator, label: []const u8, key: []const u8) Error!void {
        const gop = try self.labels.getOrPut(gpa, label);
        if (!gop.found_existing) {
            gop.key_ptr.* = try self.intern(label);
            gop.value_ptr.* = .empty;
        }
        const kg = try gop.value_ptr.getOrPut(gpa, key);
        if (!kg.found_existing) kg.key_ptr.* = try self.intern(key);
    }

    pub fn hasLabel(self: AssetCache, label: []const u8) bool {
        return self.labels.contains(label);
    }

    pub fn labelContains(self: AssetCache, label: []const u8, key: []const u8) bool {
        return if (self.labels.get(label)) |set| set.contains(key) else false;
    }

    /// ReleaseAssetByLabel: drops one reference for every key in the label. Keys that hit 0 are reported and removed
    /// from the label; if all of them did, the label goes too. A failed decrement keeps the label.
    pub fn releaseLabel(self: *AssetCache, gpa: std.mem.Allocator, label: []const u8, out: *Released) Error!void {
        const idx = self.labels.getIndex(label) orelse return error.NotFound;
        const set = &self.labels.values()[idx];
        var remove_label = true;
        var i: usize = 0;
        while (i < set.count()) {
            const key = set.keys()[i];
            const left = self.decreaseRef(key) catch {
                remove_label = false;
                i += 1;
                continue;
            };
            if (left > 0) {
                remove_label = false;
                i += 1;
                continue;
            }
            try out.assets.append(gpa, key);
            set.orderedRemoveAt(i);
        }
        if (remove_label) {
            set.deinit(gpa);
            self.labels.orderedRemoveAt(idx);
            out.label_removed = true;
        }
    }
};

/// Stack of allocator keys (ResourcesContext). The bottom entry is the default and is never removed.
pub const AllocatorStack = struct {
    keys: std.ArrayList(u32) = .empty,

    pub fn init(gpa: std.mem.Allocator, default_key: u32) std.mem.Allocator.Error!AllocatorStack {
        var s: AllocatorStack = .{};
        try s.keys.append(gpa, default_key);
        return s;
    }

    pub fn deinit(self: *AllocatorStack, gpa: std.mem.Allocator) void {
        self.keys.deinit(gpa);
    }

    pub fn current(self: AllocatorStack) u32 {
        return self.keys.items[self.keys.items.len - 1];
    }

    pub fn assign(self: *AllocatorStack, gpa: std.mem.Allocator, key: u32) std.mem.Allocator.Error!void {
        if (self.current() == key) return;
        try self.keys.append(gpa, key);
    }

    /// Removes the first matching key (not the default at the bottom when it is the only entry).
    pub fn remove(self: *AllocatorStack, key: u32) void {
        if (self.keys.items.len == 1) return;
        for (self.keys.items, 0..) |k, i| if (k == key) {
            _ = self.keys.orderedRemove(i);
            return;
        };
    }
};

// ---- tests (goldens: Resources.Tests/Goldens/resource-policy.json) ----------------------------------------------

const TKey = enum { none, alpha, beta, gamma, delta, viewer, reserved, preserve_ref, reset_ref, stopped, wrap, grow_a, grow_b, grow_c, grow_d, grow_e, grow_f };

fn traceTimeType(_: ?*anyopaque, key: TKey) TimeType {
    return switch (key) {
        .reserved => .medium,
        .preserve_ref, .reset_ref => .short,
        .stopped => .long,
        else => .immediate,
    };
}

const Table = TtlTable(TKey);

fn expectEntry(t: Table, key: TKey, time: f32, refs: u8) !void {
    const e = t.get(key).?;
    try std.testing.expectEqual(time, e.time);
    try std.testing.expectEqual(refs, e.ref_count);
}

test "time live" {
    try std.testing.expectEqual(@as(f32, 10), TimeType.immediate.ttl());
    try std.testing.expectEqual(@as(f32, 60), TimeType.short.ttl());
    try std.testing.expectEqual(@as(f32, 180), TimeType.medium.ttl());
    try std.testing.expectEqual(@as(f32, 300), TimeType.long.ttl());
    try std.testing.expectEqual(@as(f32, 60), (@as(TimeType, @fromBackingInt(@intCast(250)))).ttl());
}

test "release order and expiry" {
    const gpa = std.testing.allocator;
    var t = Table.init(traceTimeType, null);
    defer t.deinit(gpa);
    var released: std.ArrayList(TKey) = .empty;
    defer released.deinit(gpa);
    for ([_]TKey{ .alpha, .beta, .gamma, .delta }) |k| try t.add(gpa, k, .immediate);
    for (0..9) |_| try t.update(gpa, .none, &released);
    try std.testing.expectEqual(@as(usize, 4), t.count());
    try expectEntry(t, .alpha, 1, 0);
    try t.update(gpa, .none, &released);
    try std.testing.expectEqual(@as(usize, 0), t.count());
    try std.testing.expectEqualSlices(TKey, &.{ .alpha, .delta, .gamma, .beta }, released.items);
}

test "current shower is not aged" {
    const gpa = std.testing.allocator;
    var t = Table.init(traceTimeType, null);
    defer t.deinit(gpa);
    var released: std.ArrayList(TKey) = .empty;
    defer released.deinit(gpa);
    try t.add(gpa, .viewer, .immediate);
    try t.update(gpa, .viewer, &released);
    try expectEntry(t, .viewer, 10, 0);
    try t.update(gpa, .none, &released);
    try expectEntry(t, .viewer, 9, 0);
}

test "reserve, free, freeAll, add existing, stop reserve" {
    const gpa = std.testing.allocator;
    var released: std.ArrayList(TKey) = .empty;
    defer released.deinit(gpa);

    var r = Table.init(traceTimeType, null);
    defer r.deinit(gpa);
    try r.add(gpa, .reserved, .short);
    r.reserve(.reserved);
    r.reserve(.reserved);
    for (0..8) |_| try r.update(gpa, .none, &released);
    try expectEntry(r, .reserved, 60, 2);
    r.free(.reserved);
    try r.update(gpa, .none, &released);
    try expectEntry(r, .reserved, 60, 1);
    r.freeAll();
    try expectEntry(r, .reserved, 180, 0);

    var e = Table.init(traceTimeType, null);
    defer e.deinit(gpa);
    try e.add(gpa, .preserve_ref, .short);
    e.reserve(.preserve_ref);
    e.reserve(.preserve_ref);
    try e.add(gpa, .preserve_ref, .immediate);
    try e.add(gpa, .reset_ref, .short);
    e.reserve(.reset_ref);
    try e.add(gpa, .reset_ref, .immediate);
    try expectEntry(e, .preserve_ref, 10, 2);
    try expectEntry(e, .reset_ref, 10, 0);

    var s = Table.init(traceTimeType, null);
    defer s.deinit(gpa);
    try s.add(gpa, .stopped, .immediate);
    s.reserve(.stopped);
    s.stopReserve(.stopped);
    try expectEntry(s, .stopped, 300, 0);
}

test "byte wrap, growth and clear" {
    const gpa = std.testing.allocator;
    var released: std.ArrayList(TKey) = .empty;
    defer released.deinit(gpa);
    var w = Table.init(traceTimeType, null);
    defer w.deinit(gpa);
    try w.add(gpa, .wrap, .immediate);
    for (0..256) |_| w.reserve(.wrap);
    try expectEntry(w, .wrap, 10, 0);
    for (0..10) |_| try w.update(gpa, .none, &released);
    try std.testing.expectEqual(@as(usize, 0), w.count());
    try std.testing.expectEqualSlices(TKey, &.{.wrap}, released.items);

    var g = Table.init(traceTimeType, null);
    defer g.deinit(gpa);
    for ([_]TKey{ .grow_a, .grow_b, .grow_c, .grow_d, .grow_e, .grow_f }) |k| try g.add(gpa, k, .immediate);
    try std.testing.expectEqual(@as(usize, 6), g.count());
    g.clear();
    try std.testing.expectEqual(@as(usize, 0), g.count());
    try g.add(gpa, .viewer, .immediate);
    try expectEntry(g, .viewer, 10, 0);
}

test "asset refcounts and labels golden" {
    const gpa = std.testing.allocator;
    var c = AssetCache.init(gpa);
    defer c.deinit(gpa);
    try c.addLabel(gpa, "ui", "panel-a");
    try c.addLabel(gpa, "ui", "panel-b");
    try c.addLabel(gpa, "ui", "panel-b");
    try c.addLabel(gpa, "world", "panel-a");
    try std.testing.expect(c.labelContains("ui", "panel-a") and c.labelContains("ui", "panel-b"));
    try std.testing.expectEqual(@as(usize, 2), c.labels.get("ui").?.count());
    try std.testing.expectEqual(@as(usize, 1), c.labels.get("world").?.count());

    try c.increaseRef(gpa, "asset-a");
    try c.increaseRef(gpa, "asset-a");
    try c.increaseRef(gpa, "asset-b");
    try std.testing.expectEqual(@as(u32, 1), try c.decreaseRef("asset-a"));
    try std.testing.expectEqual(@as(u32, 0), try c.decreaseRef("asset-a"));
    try std.testing.expectError(error.NotFound, c.decreaseRef("missing"));
    try std.testing.expectEqual(@as(u32, 0), c.refCount("asset-a"));
    try std.testing.expectEqual(@as(u32, 1), c.refCount("asset-b"));
}

test "release label reports assets and keeps shared labels" {
    const gpa = std.testing.allocator;
    var c = AssetCache.init(gpa);
    defer c.deinit(gpa);
    try c.addLabel(gpa, "ui", "a");
    try c.addLabel(gpa, "ui", "b");
    try c.addLabel(gpa, "world", "a");
    try c.increaseRef(gpa, "a"); // ui
    try c.increaseRef(gpa, "b");
    try c.increaseRef(gpa, "a"); // world

    var out: AssetCache.Released = .{};
    defer out.deinit(gpa);
    try c.releaseLabel(gpa, "ui", &out);
    // "b" hit 0; "a" still held by world, so the ui label survives with just "a".
    try std.testing.expectEqual(@as(usize, 1), out.assets.items.len);
    try std.testing.expectEqualStrings("b", out.assets.items[0]);
    try std.testing.expect(!out.label_removed);
    try std.testing.expect(c.labelContains("ui", "a") and !c.labelContains("ui", "b"));

    var out2: AssetCache.Released = .{};
    defer out2.deinit(gpa);
    try c.releaseLabel(gpa, "world", &out2);
    try std.testing.expect(out2.label_removed);
    try std.testing.expectEqualStrings("a", out2.assets.items[0]);
    try std.testing.expectError(error.NotFound, c.releaseLabel(gpa, "nope", &out2));
}

test "allocator stack" {
    const gpa = std.testing.allocator;
    var s = try AllocatorStack.init(gpa, 0);
    defer s.deinit(gpa);
    try s.assign(gpa, 0);
    try s.assign(gpa, 5);
    try s.assign(gpa, 5);
    try std.testing.expectEqual(@as(u32, 5), s.current());
    try std.testing.expectEqual(@as(usize, 2), s.keys.items.len);
    s.remove(9);
    s.remove(5);
    try std.testing.expectEqual(@as(u32, 0), s.current());
    s.remove(0);
    try std.testing.expectEqual(@as(usize, 1), s.keys.items.len);
}
