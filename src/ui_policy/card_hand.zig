//! Ordered card hand model (CardHand/Model/Hand.cs): a fixed-capacity list with a slot to view-id indirection, so
//! reordering moves slots while each card's host view keeps its id. Freed ids are parked at the tail and recycled.
//! The hand never inspects the card payload.

const std = @import("std");

/// Per-slot flags (bit values match the GabCore enum).
pub const SlotFlag = enum(u8) {
    /// Cannot be played; informational, does not change layout.
    locked = 1,
    /// Lifted out of the hand for a drag; excluded from the fan.
    disabled = 2,
    /// A host animation owns the card; excluded from the fan.
    suspended = 4,
    /// User-selected; excluded from the fan, routed to the row layout.
    selected = 8,
};

/// Flags that take a slot out of the fan so the others close the gap.
pub const off_fan_mask: u8 = @backingInt(SlotFlag.disabled) | @backingInt(SlotFlag.suspended) | @backingInt(SlotFlag.selected);

pub const Error = error{ HandFull, SlotOutOfRange };

pub fn Hand(comptime TCard: type, comptime capacity: usize) type {
    comptime std.debug.assert(capacity > 0 and capacity <= std.math.maxInt(i32));
    return struct {
        const Self = @This();
        pub const cap = capacity;

        cards: [capacity]TCard = undefined,
        view_ids: [capacity]u32 = blk: {
            var ids: [capacity]u32 = undefined;
            for (&ids, 0..) |*id, i| id.* = @intCast(i);
            break :blk ids;
        },
        states: [capacity]u8 = @splat(0),
        len: usize = 0,

        pub fn count(self: Self) usize {
            return self.len;
        }

        pub fn card(self: Self, slot: usize) TCard {
            std.debug.assert(slot < self.len);
            return self.cards[slot];
        }

        pub fn viewIdOf(self: Self, slot: usize) u32 {
            return self.view_ids[slot];
        }

        pub fn slotOfViewId(self: Self, view_id: u32) ?usize {
            for (self.view_ids[0..self.len], 0..) |v, i| if (v == view_id) return i;
            return null;
        }

        pub fn setState(self: *Self, slot: usize, flag: SlotFlag, on: bool) void {
            std.debug.assert(slot < self.len);
            if (on) self.states[slot] |= @backingInt(flag) else self.states[slot] &= ~@backingInt(flag);
        }

        pub fn hasState(self: Self, slot: usize, flag: SlotFlag) bool {
            return self.states[slot] & @backingInt(flag) != 0;
        }

        pub fn stateOf(self: Self, slot: usize) u8 {
            return self.states[slot];
        }

        pub fn occupiesFan(self: Self, slot: usize) bool {
            return self.states[slot] & off_fan_mask == 0;
        }

        pub fn visibleCount(self: Self) usize {
            var n: usize = 0;
            for (self.states[0..self.len]) |s| {
                if (s & off_fan_mask == 0) n += 1;
            }
            return n;
        }

        /// Writes the fan-occupying slots, in order, into `dst` and returns how many were written.
        pub fn copyVisibleSlots(self: Self, dst: []usize) usize {
            var n: usize = 0;
            for (0..self.len) |i| {
                if (n >= dst.len) break;
                if (self.states[i] & off_fan_mask == 0) {
                    dst[n] = i;
                    n += 1;
                }
            }
            return n;
        }

        /// Appends a card and returns its slot.
        pub fn add(self: *Self, c: TCard) Error!usize {
            if (self.len >= capacity) return error.HandFull;
            const slot = self.len;
            self.cards[slot] = c;
            self.states[slot] = 0;
            self.len += 1;
            return slot;
        }

        /// Inserts at `slot` (0..=count), shifting later cards right; the view id parked at the tail is reused.
        pub fn insert(self: *Self, slot: usize, c: TCard) Error!usize {
            if (self.len >= capacity) return error.HandFull;
            if (slot > self.len) return error.SlotOutOfRange;
            const free_id = self.view_ids[self.len];
            var i = self.len;
            while (i > slot) : (i -= 1) {
                self.view_ids[i] = self.view_ids[i - 1];
                self.cards[i] = self.cards[i - 1];
                self.states[i] = self.states[i - 1];
            }
            self.cards[slot] = c;
            self.view_ids[slot] = free_id;
            self.states[slot] = 0;
            self.len += 1;
            return slot;
        }

        /// Removes and returns the card at `slot`; its view id is parked at the new tail.
        pub fn removeAt(self: *Self, slot: usize) Error!TCard {
            if (slot >= self.len) return error.SlotOutOfRange;
            const removed_id = self.view_ids[slot];
            const removed = self.cards[slot];
            var i = slot;
            while (i + 1 < self.len) : (i += 1) {
                self.view_ids[i] = self.view_ids[i + 1];
                self.cards[i] = self.cards[i + 1];
                self.states[i] = self.states[i + 1];
            }
            self.len -= 1;
            self.view_ids[self.len] = removed_id;
            self.states[self.len] = 0;
            return removed;
        }

        /// Moves the card, with its view id and state, from one slot to another.
        pub fn move(self: *Self, from: usize, to: usize) Error!void {
            if (from >= self.len or to >= self.len) return error.SlotOutOfRange;
            if (from == to) return;
            const id = self.view_ids[from];
            const c = self.cards[from];
            const st = self.states[from];
            if (from < to) {
                for (from..to) |i| {
                    self.view_ids[i] = self.view_ids[i + 1];
                    self.cards[i] = self.cards[i + 1];
                    self.states[i] = self.states[i + 1];
                }
            } else {
                var i = from;
                while (i > to) : (i -= 1) {
                    self.view_ids[i] = self.view_ids[i - 1];
                    self.cards[i] = self.cards[i - 1];
                    self.states[i] = self.states[i - 1];
                }
            }
            self.view_ids[to] = id;
            self.cards[to] = c;
            self.states[to] = st;
        }

        /// Empties the hand; view ids stay as they are for the next fill.
        pub fn clear(self: *Self) void {
            @memset(self.states[0..self.len], 0);
            self.len = 0;
        }
    };
}

// Golden: CardHand.Tests/golden.json scenario 5.
test "hand golden" {
    const H = Hand(u8, 4);
    var h: H = .{};
    _ = try h.add('a');
    _ = try h.add('b');
    _ = try h.insert(1, 'c');
    h.setState(1, .selected, true);
    try std.testing.expectEqual(@as(usize, 2), h.visibleCount());
    var ids: [3]u32 = undefined;
    for (&ids, 0..) |*id, i| id.* = h.viewIdOf(i);
    try std.testing.expectEqualSlices(u32, &.{ 0, 2, 1 }, &ids);

    try h.move(0, 2);
    _ = try h.removeAt(1);
    _ = try h.add('d');
    var cards: [3]u8 = undefined;
    for (&cards, 0..) |*c, i| c.* = h.card(i);
    try std.testing.expectEqualSlices(u8, "cad", &cards);
    for (&ids, 0..) |*id, i| id.* = h.viewIdOf(i);
    try std.testing.expectEqualSlices(u32, &.{ 2, 0, 1 }, &ids);
    try std.testing.expectError(error.SlotOutOfRange, h.removeAt(std.math.maxInt(usize)));
}

test "hand bounds, states and visible slots" {
    const H = Hand(u8, 3);
    var h: H = .{};
    for ("xyz") |c| _ = try h.add(c);
    try std.testing.expectError(error.HandFull, h.add('w'));
    try std.testing.expectError(error.HandFull, h.insert(0, 'w'));
    h.setState(0, .disabled, true);
    h.setState(2, .locked, true); // locked does not leave the fan
    h.setState(1, .suspended, true);
    try std.testing.expect(!h.occupiesFan(0) and !h.occupiesFan(1) and h.occupiesFan(2));
    var dst: [3]usize = undefined;
    try std.testing.expectEqual(@as(usize, 1), h.copyVisibleSlots(&dst));
    try std.testing.expectEqual(@as(usize, 2), dst[0]);
    // State travels with its card on move.
    try h.move(0, 2);
    try std.testing.expect(h.hasState(2, .disabled));
    try std.testing.expectEqual(@as(?usize, 2), h.slotOfViewId(0));
    h.clear();
    try std.testing.expectEqual(@as(usize, 0), h.count());
    try std.testing.expectEqual(@as(u8, 0), h.stateOf(0));
    try std.testing.expectError(error.SlotOutOfRange, h.move(0, 0));
}
