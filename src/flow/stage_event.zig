//! Stage-event selection for roguelike routes: per stage, roll an event group, then a fortune (only when the
//! group is the fortune group), then an event type filtered by what the group and fortune allow, drawing from
//! three unstable-weight pools (see `rng.select.UnstableWeightPool`). Synchronous replacement for GabCore's
//! async MonoRoute state.
//!
//! What stays with the caller: choosing a scripted event from a factory for special stages (skip `select` for
//! those), building the event data from a `Selection`, loading pool elements for a stage, and persisting
//! weights (read `pool.weights`, restore with `setWeights`) - GabCore's persistence hooks collapse into that.
//!
//! Draw order is part of the contract: group pick, then fortune pick if rolled, then type pick, each one
//! `float01` (see `pickExcept`).

const std = @import("std");
const rng_mod = @import("gk_rng");
const Rng = rng_mod.Rng;
const UnstableWeightPool = rng_mod.UnstableWeightPool;

/// An unstable pool that is valid for a range of stages and refilled when the stage passes it.
pub fn StagePool(comptime Key: type) type {
    return struct {
        pool: Pool,
        /// The pool serves stages below this one.
        next_stage: u32 = 0,

        const Self = @This();
        pub const Pool = UnstableWeightPool(Key);
        pub const Element = Pool.Element;

        pub fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!Self {
            return .{ .pool = try Pool.init(gpa, &.{}) };
        }

        pub fn deinit(self: *Self) void {
            self.pool.deinit();
        }

        /// True when `stage` is past the pool's range or the pool has nothing in it.
        pub fn needsRefresh(self: Self, stage: u32) bool {
            return stage >= self.next_stage or self.pool.isEmpty();
        }

        /// Load the elements for `stage` with their initial weights; valid until `next_stage`.
        pub fn refresh(self: *Self, elements: []const Element, next_stage: u32) std.mem.Allocator.Error!void {
            try self.pool.reset(elements);
            self.next_stage = next_stage;
        }
    };
}

pub fn Router(comptime Group: type, comptime Fortune: type, comptime EventType: type) type {
    return struct {
        group: StagePool(Group),
        fortune: StagePool(Fortune),
        event_type: StagePool(EventType),
        /// The group that triggers a fortune roll.
        fortune_group: Group,

        const Self = @This();

        pub const Selection = struct {
            group: Group,
            /// Null when the group is not the fortune group (no roll happened).
            fortune: ?Fortune,
            event_type: EventType,
        };

        pub fn init(gpa: std.mem.Allocator, fortune_group: Group) std.mem.Allocator.Error!Self {
            var group = try StagePool(Group).init(gpa);
            errdefer group.deinit();
            var fortune = try StagePool(Fortune).init(gpa);
            errdefer fortune.deinit();
            return .{
                .group = group,
                .fortune = fortune,
                .event_type = try StagePool(EventType).init(gpa),
                .fortune_group = fortune_group,
            };
        }

        pub fn deinit(self: *Self) void {
            self.group.deinit();
            self.fortune.deinit();
            self.event_type.deinit();
        }

        /// Roll group -> fortune (fortune group only) -> type. `selector.isIncluded(group, fortune, type)` says
        /// whether a type may appear for that group and fortune (`fortune` is null when none was rolled). Null
        /// when a pool has nothing pickable; draws already made are not undone. Weights are not changed: call
        /// `shift` once the selection is accepted.
        pub fn select(self: *Self, rng: *Rng, selector: anytype) ?Selection {
            const group = self.group.pool.pickKey(rng) orelse return null;
            const fortune: ?Fortune = if (group == self.fortune_group)
                (self.fortune.pool.pickKey(rng) orelse return null)
            else
                null;

            const Filter = struct {
                sel: @TypeOf(selector),
                group: Group,
                fortune: ?Fortune,
                elements: []const StagePool(EventType).Element,

                fn excluded(f: @This(), i: usize) bool {
                    return !f.sel.isIncluded(f.group, f.fortune, f.elements[i].key);
                }
            };
            const filter: Filter = .{
                .sel = selector,
                .group = group,
                .fortune = fortune,
                .elements = self.event_type.pool.elements,
            };
            const i = self.event_type.pool.pickIndexExcept(rng, filter, Filter.excluded) orelse return null;
            return .{ .group = group, .fortune = fortune, .event_type = self.event_type.pool.elements[i].key };
        }

        /// Apply the weight drift for an accepted selection (also use it for a scripted or resumed one).
        pub fn shift(self: *Self, sel: Selection) void {
            _ = self.group.pool.shift(sel.group);
            if (sel.fortune) |f| _ = self.fortune.pool.shift(f);
            _ = self.event_type.pool.shift(sel.event_type);
        }

        pub fn selectAndShift(self: *Self, rng: *Rng, selector: anytype) ?Selection {
            const sel = self.select(rng, selector) orelse return null;
            self.shift(sel);
            return sel;
        }
    };
}

const testing = std.testing;

const EGroup = enum { combat, fortune, encounter };
const EFortune = enum { bad, normal, lucky };
const EKind = enum { fight, boss, shrine, gamble, trap, camp };
const R = Router(EGroup, EFortune, EKind);

// combat -> fight/boss, fortune -> gamble (bad -> trap too), encounter -> shrine/camp
const Rules = struct {
    fn isIncluded(_: Rules, g: EGroup, f: ?EFortune, k: EKind) bool {
        return switch (g) {
            .combat => k == .fight or k == .boss,
            .fortune => k == .gamble or (k == .trap and f.? == .bad),
            .encounter => k == .shrine or k == .camp,
        };
    }
};

fn loaded(gpa: std.mem.Allocator) !R {
    var r = try R.init(gpa, .fortune);
    errdefer r.deinit();
    try r.group.refresh(&.{
        .{ .key = .combat, .initial_weight = 6, .weight_factor = 2, .distribution_weight = 1 },
        .{ .key = .fortune, .initial_weight = 2, .weight_factor = 1, .distribution_weight = 1 },
        .{ .key = .encounter, .initial_weight = 2, .weight_factor = 1, .distribution_weight = 1 },
    }, 10);
    try r.fortune.refresh(&.{
        .{ .key = .bad, .initial_weight = 1, .weight_factor = 0, .distribution_weight = 1 },
        .{ .key = .normal, .initial_weight = 1, .weight_factor = 0, .distribution_weight = 1 },
        .{ .key = .lucky, .initial_weight = 1, .weight_factor = 0, .distribution_weight = 1 },
    }, 10);
    try r.event_type.refresh(&.{
        .{ .key = .fight, .initial_weight = 5, .weight_factor = 1, .distribution_weight = 1 },
        .{ .key = .boss, .initial_weight = 1, .weight_factor = 0, .distribution_weight = 1 },
        .{ .key = .shrine, .initial_weight = 1, .weight_factor = 1, .distribution_weight = 1 },
        .{ .key = .gamble, .initial_weight = 1, .weight_factor = 0, .distribution_weight = 1 },
        .{ .key = .trap, .initial_weight = 1, .weight_factor = 0, .distribution_weight = 1 },
        .{ .key = .camp, .initial_weight = 1, .weight_factor = 0, .distribution_weight = 1 },
    }, 10);
    return r;
}

test "stage pool validity" {
    var p = try StagePool(u8).init(testing.allocator);
    defer p.deinit();
    try testing.expect(p.needsRefresh(0)); // empty
    try p.refresh(&.{.{ .key = 1, .initial_weight = 1, .weight_factor = 0, .distribution_weight = 0 }}, 5);
    try testing.expect(!p.needsRefresh(4));
    try testing.expect(p.needsRefresh(5));
}

test "selection respects group, fortune and the type filter" {
    var r = try loaded(testing.allocator);
    defer r.deinit();
    var rng = Rng.init(2024);
    var fortune_seen: [3]u32 = @splat(0);
    for (0..2000) |_| {
        const s = r.select(&rng, Rules{}).?;
        switch (s.group) {
            .combat => {
                try testing.expect(s.fortune == null);
                try testing.expect(s.event_type == .fight or s.event_type == .boss);
            },
            .fortune => {
                fortune_seen[@backingInt(s.fortune.?)] += 1;
                try testing.expect(s.event_type == .gamble or (s.event_type == .trap and s.fortune.? == .bad));
            },
            .encounter => try testing.expect(s.event_type == .shrine or s.event_type == .camp),
        }
    }
    for (fortune_seen) |c| try testing.expect(c > 50);
}

test "select is deterministic and does not change weights; shift does" {
    var a = try loaded(testing.allocator);
    defer a.deinit();
    var b = try loaded(testing.allocator);
    defer b.deinit();
    var ra = Rng.init(5);
    var rb = Rng.init(5);
    const w0 = a.group.pool.weights[0];
    const sa = a.select(&ra, Rules{}).?;
    try testing.expectEqual(w0, a.group.pool.weights[0]);
    const sb = b.selectAndShift(&rb, Rules{}).?;
    try testing.expectEqual(sa, sb);
    try testing.expectEqual(ra.s, rb.s);
    // picked group lost its factor, total is conserved
    var total: f32 = 0;
    for (b.group.pool.weights) |w| total += w;
    try testing.expectApproxEqAbs(@as(f32, 10), total, 1e-4);
    try testing.expect(b.group.pool.weightOf(sb.group).? != @as(f32, if (sb.group == .combat) 6 else 2));
}

test "nothing pickable returns null" {
    var r = try R.init(testing.allocator, .fortune);
    defer r.deinit();
    var rng = Rng.init(1);
    try testing.expectEqual(@as(?R.Selection, null), r.select(&rng, Rules{}));

    var full = try loaded(testing.allocator);
    defer full.deinit();
    const Never = struct {
        fn isIncluded(_: @This(), _: EGroup, _: ?EFortune, _: EKind) bool {
            return false;
        }
    };
    try testing.expectEqual(@as(?R.Selection, null), full.select(&rng, Never{}));
}
