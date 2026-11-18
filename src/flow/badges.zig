//! Badge (red-dot) counters in a trie keyed by `|`-separated paths, e.g. `mail|inbox`.
//!
//! Only leaves hold a count of their own; a node with children always shows the sum of its children, where a
//! `.multiple` child contributes its count and a `.single` child contributes 1 when its count is above 0. A
//! leaf update recomputes its ancestors, and every node whose count or value changed is appended to a
//! caller-provided change list, leaf first, root last. Ancestors that come out unchanged are not reported, and
//! a freshly created node (count 0) reports nothing until it changes. Counts never go below 0 (GabCore clamped
//! single updates but not bulk ones; here both clamp). Children keep insertion order.
//!
//! The `Change.path` slice is owned by the tree and stays valid until `deinit`/`clear`. If appending a change
//! fails with OutOfMemory the tree is still consistent but the list misses events.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum { multiple, single };

const none = std.math.maxInt(u32);

pub fn Badges(comptime Value: type) type {
    return struct {
        gpa: Allocator,
        nodes: std.ArrayList(Node) = .empty,
        roots: std.ArrayList(u32) = .empty,
        index: std.StringArrayHashMapUnmanaged(u32) = .empty,

        const Self = @This();

        pub const Id = u32;

        pub const Node = struct {
            path: []const u8,
            parent: u32,
            kind: Kind,
            count: i32 = 0,
            value: Value,
            children: std.ArrayList(u32) = .empty,
        };

        pub const Change = struct { path: []const u8, count: i32, value: Value };
        pub const Changes = std.ArrayList(Change);

        pub const Error = Allocator.Error || error{ InvalidArgument, NotFound };

        pub fn init(gpa: Allocator) Self {
            return .{ .gpa = gpa };
        }

        pub fn deinit(self: *Self) void {
            self.clear();
            self.nodes.deinit(self.gpa);
            self.roots.deinit(self.gpa);
            self.index.deinit(self.gpa);
            self.* = undefined;
        }

        pub fn clear(self: *Self) void {
            for (self.nodes.items) |*n| {
                n.children.deinit(self.gpa);
                self.gpa.free(n.path);
            }
            self.nodes.clearRetainingCapacity();
            self.roots.clearRetainingCapacity();
            self.index.clearRetainingCapacity();
        }

        pub fn find(self: Self, key: []const u8) ?Id {
            return self.index.get(key);
        }

        /// Count of `key`, 0 when absent.
        pub fn count(self: Self, key: []const u8) i32 {
            const id = self.find(key) orelse return 0;
            return self.nodes.items[id].count;
        }

        pub fn value(self: Self, key: []const u8) ?Value {
            const id = self.find(key) orelse return null;
            return self.nodes.items[id].value;
        }

        pub fn len(self: Self) usize {
            return self.nodes.items.len;
        }

        /// Create `key` (and any missing ancestors, all of `kind`) with a count. False, and no change, when `key`
        /// already exists. A new child under a former leaf turns that leaf into a sum of its children.
        pub fn add(self: *Self, key: []const u8, initial: i32, kind: Kind, out: *Changes) Error!bool {
            if (self.find(key) != null) return false;
            const id = try self.ensure(key, kind);
            try self.setLeaf(id, @max(initial, 0), out);
            return true;
        }

        /// Set a leaf's count. `error.InvalidArgument` for a node that has children.
        pub fn setCount(self: *Self, key: []const u8, new_count: i32, out: *Changes) Error!void {
            const id = self.find(key) orelse return error.NotFound;
            try self.setLeaf(id, @max(new_count, 0), out);
        }

        /// Add `delta` to a leaf, clamped at 0.
        pub fn addCount(self: *Self, key: []const u8, delta: i32, out: *Changes) Error!void {
            const id = self.find(key) orelse return error.NotFound;
            try self.setLeaf(id, @max(self.nodes.items[id].count +| delta, 0), out);
        }

        /// Set a node's custom value; its count is untouched.
        pub fn setValue(self: *Self, key: []const u8, v: Value, out: *Changes) Error!void {
            const id = self.find(key) orelse return error.NotFound;
            const n = &self.nodes.items[id];
            if (std.meta.eql(n.value, v)) return;
            n.value = v;
            try self.report(id, out);
        }

        /// Add `delta` to every leaf at or under `prefix` (clamped at 0), then refresh the ancestors.
        pub fn addCountUnder(self: *Self, prefix: []const u8, delta: i32, out: *Changes) Error!void {
            const id = self.find(prefix) orelse return error.NotFound;
            try self.applyDelta(id, delta, out);
            try self.propagate(self.nodes.items[id].parent, out);
        }

        fn applyDelta(self: *Self, id: Id, delta: i32, out: *Changes) Allocator.Error!void {
            if (self.nodes.items[id].children.items.len == 0) {
                const n = &self.nodes.items[id];
                return self.writeCount(id, @max(n.count +| delta, 0), out);
            }
            var i: usize = 0;
            while (i < self.nodes.items[id].children.items.len) : (i += 1) {
                try self.applyDelta(self.nodes.items[id].children.items[i], delta, out);
            }
            try self.writeCount(id, self.sumChildren(id), out);
        }

        fn setLeaf(self: *Self, id: Id, new_count: i32, out: *Changes) Error!void {
            if (self.nodes.items[id].children.items.len != 0) return error.InvalidArgument;
            try self.writeCount(id, new_count, out);
            try self.propagate(self.nodes.items[id].parent, out);
        }

        fn writeCount(self: *Self, id: Id, new_count: i32, out: *Changes) Allocator.Error!void {
            const n = &self.nodes.items[id];
            if (n.count == new_count) return;
            n.count = new_count;
            try self.report(id, out);
        }

        fn report(self: *Self, id: Id, out: *Changes) Allocator.Error!void {
            const n = self.nodes.items[id];
            try out.append(self.gpa, .{ .path = n.path, .count = n.count, .value = n.value });
        }

        fn sumChildren(self: *const Self, id: Id) i32 {
            var sum: i32 = 0;
            for (self.nodes.items[id].children.items) |c| {
                const child = self.nodes.items[c];
                sum +|= switch (child.kind) {
                    .multiple => child.count,
                    .single => @intFromBool(child.count > 0),
                };
            }
            return sum;
        }

        // Recompute `from` and its ancestors; stops once a node comes out unchanged.
        fn propagate(self: *Self, from: u32, out: *Changes) Allocator.Error!void {
            var id = from;
            while (id != none) {
                const before = self.nodes.items[id].count;
                try self.writeCount(id, self.sumChildren(id), out);
                if (self.nodes.items[id].count == before) return;
                id = self.nodes.items[id].parent;
            }
        }

        fn ensure(self: *Self, key: []const u8, kind: Kind) Error!Id {
            if (key.len == 0) return error.InvalidArgument;
            var parent: u32 = none;
            var end: usize = 0;
            while (true) {
                const next = std.mem.indexOfScalarPos(u8, key, end, '|');
                const stop = next orelse key.len;
                if (stop == end) return error.InvalidArgument; // empty segment
                const path = key[0..stop];
                parent = self.index.get(path) orelse try self.create(path, parent, kind);
                if (next == null) return parent;
                end = stop + 1;
            }
        }

        fn create(self: *Self, path: []const u8, parent: u32, kind: Kind) Allocator.Error!Id {
            const owned = try self.gpa.dupe(u8, path);
            errdefer self.gpa.free(owned);
            const id: Id = @intCast(self.nodes.items.len);
            try self.nodes.ensureUnusedCapacity(self.gpa, 1);
            try self.index.ensureUnusedCapacity(self.gpa, 1);
            const siblings = if (parent == none) &self.roots else &self.nodes.items[parent].children;
            try siblings.append(self.gpa, id);
            self.nodes.appendAssumeCapacity(.{
                .path = owned,
                .parent = parent,
                .kind = kind,
                .value = std.mem.zeroes(Value),
            });
            self.index.putAssumeCapacity(owned, id);
            return id;
        }
    };
}

const testing = std.testing;

fn expectChanges(changes: anytype, expected: []const []const u8) !void {
    var buf: [256]u8 = undefined;
    try testing.expectEqual(expected.len, changes.items.len);
    for (changes.items, expected) |c, want| {
        const got = try std.fmt.bufPrint(&buf, "{s}:{d}", .{ c.path, c.count });
        try testing.expectEqualStrings(want, got);
    }
}

test "add builds the path, sums ancestors and reports leaf to root" {
    var b = Badges(i32).init(testing.allocator);
    defer b.deinit();
    var ch: Badges(i32).Changes = .empty;
    defer ch.deinit(testing.allocator);

    try testing.expect(try b.add("mail|inbox", 3, .multiple, &ch));
    try expectChanges(&ch, &.{ "mail|inbox:3", "mail:3" });
    ch.clearRetainingCapacity();

    try testing.expect(try b.add("mail|quest", 1, .single, &ch));
    try expectChanges(&ch, &.{ "mail|quest:1", "mail:4" });
    try testing.expect(!try b.add("mail|inbox", 90, .multiple, &ch)); // exists
    try testing.expectEqual(@as(i32, 4), b.count("mail"));
    try testing.expectEqual(@as(i32, 3), b.count("mail|inbox"));
    try testing.expectEqual(@as(i32, 0), b.count("absent"));
    try testing.expectEqual(@as(usize, 3), b.len());
}

test "golden scenario: clamp, single nodes, bulk delta, set" {
    var b = Badges(i32).init(testing.allocator);
    defer b.deinit();
    var ch: Badges(i32).Changes = .empty;
    defer ch.deinit(testing.allocator);

    _ = try b.add("mail|inbox", 3, .multiple, &ch);
    _ = try b.add("mail|quest", 1, .single, &ch);

    try b.addCount("mail|inbox", -99, &ch);
    try testing.expectEqual(@as(i32, 0), b.count("mail|inbox"));
    try testing.expectEqual(@as(i32, 1), b.count("mail")); // quest counts as 1

    try b.addCountUnder("mail", -5, &ch); // clamped, unlike GabCore's bulk path
    try testing.expectEqual(@as(i32, 0), b.count("mail|quest"));
    try testing.expectEqual(@as(i32, 0), b.count("mail"));

    try b.addCountUnder("mail", 7, &ch);
    try testing.expectEqual(@as(i32, 7), b.count("mail|inbox"));
    try testing.expectEqual(@as(i32, 7), b.count("mail|quest"));
    try testing.expectEqual(@as(i32, 8), b.count("mail")); // 7 + single(1)

    try b.setCount("mail|quest", 2, &ch);
    try testing.expectEqual(@as(i32, 8), b.count("mail"));
    try b.setCount("mail|quest", 0, &ch);
    try testing.expectEqual(@as(i32, 7), b.count("mail"));
}

test "unchanged ancestors are not reported" {
    var b = Badges(void).init(testing.allocator);
    defer b.deinit();
    var ch: Badges(void).Changes = .empty;
    defer ch.deinit(testing.allocator);
    _ = try b.add("a|x", 0, .single, &ch);
    _ = try b.add("a|y", 1, .single, &ch);
    ch.clearRetainingCapacity();
    // x: 0 -> 5 flips its single contribution 0 -> 1, so `a` changes 1 -> 2.
    try b.setCount("a|x", 5, &ch);
    try expectChanges(&ch, &.{ "a|x:5", "a:2" });
    ch.clearRetainingCapacity();
    // x: 5 -> 9 changes x but `a` stays 2, and a's parent chain is not touched.
    try b.setCount("a|x", 9, &ch);
    try expectChanges(&ch, &.{"a|x:9"});
    ch.clearRetainingCapacity();
    try b.setCount("a|x", 9, &ch);
    try expectChanges(&ch, &.{});
}

test "values, errors, ordering and deep paths" {
    var b = Badges(u8).init(testing.allocator);
    defer b.deinit();
    var ch: Badges(u8).Changes = .empty;
    defer ch.deinit(testing.allocator);

    _ = try b.add("shop|daily|free", 1, .multiple, &ch);
    _ = try b.add("shop|gems", 2, .multiple, &ch);
    try testing.expectEqual(@as(i32, 3), b.count("shop"));
    try testing.expectEqual(@as(i32, 1), b.count("shop|daily"));
    ch.clearRetainingCapacity();
    try b.addCount("shop|daily|free", 4, &ch);
    try expectChanges(&ch, &.{ "shop|daily|free:5", "shop|daily:5", "shop:7" });

    ch.clearRetainingCapacity();
    try b.setValue("shop|gems", 9, &ch);
    try testing.expectEqual(@as(u8, 9), ch.items[0].value);
    try testing.expectEqual(@as(?u8, 9), b.value("shop|gems"));
    try testing.expectEqual(@as(usize, 1), ch.items.len);
    try b.setValue("shop|gems", 9, &ch);
    try testing.expectEqual(@as(usize, 1), ch.items.len);

    try testing.expectError(error.NotFound, b.addCount("absent", 1, &ch));
    try testing.expectError(error.NotFound, b.addCountUnder("absent", 1, &ch));
    try testing.expectError(error.NotFound, b.setValue("absent", 1, &ch));
    try testing.expectError(error.InvalidArgument, b.setCount("shop", 1, &ch)); // not a leaf
    try testing.expectError(error.InvalidArgument, b.add("", 1, .multiple, &ch));
    try testing.expectError(error.InvalidArgument, b.add("a||b", 1, .multiple, &ch));
    try testing.expectError(error.InvalidArgument, b.add("a|", 1, .multiple, &ch));

    // insertion-ordered children
    const shop = b.find("shop").?;
    const kids = b.nodes.items[shop].children.items;
    try testing.expectEqualStrings("shop|daily", b.nodes.items[kids[0]].path);
    try testing.expectEqualStrings("shop|gems", b.nodes.items[kids[1]].path);

    b.clear();
    try testing.expectEqual(@as(usize, 0), b.len());
    try testing.expectEqual(@as(?u32, null), b.find("shop"));
}
