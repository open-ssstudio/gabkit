//! Selection on top of `Rng`: weighted picks, unstable (self-correcting) weight pools, cyclic amounts and
//! sampling without replacement. Replaces GabCore's RandomFromWeight overload matrix.
//!
//! Draw contract (part of the replay format): `pick`/`pickExcept` consume exactly one `float01` when the usable
//! weight total is positive and none otherwise; `cyclicAmount` always consumes two `float01`; `takeOneIndex`
//! one `below`; `takeRandom` one `below` per returned item.

const std = @import("std");
const Rng = @import("Rng.zig");

fn never(_: void, _: usize) bool {
    return false;
}

/// Roulette-wheel pick over `weights`. Weights that are not strictly positive (including NaN) are never picked.
/// Returns null when the positive total is zero. The wheel accumulates in index order in f32.
pub fn pick(weights: []const f32, rng: *Rng) ?usize {
    return pickExcept(weights, rng, {}, never);
}

/// Like `pick`, skipping indices for which `excluded(ctx, i)` is true. The predicate must be pure: it is
/// evaluated twice per index (once for the total, once while walking).
pub fn pickExcept(
    weights: []const f32,
    rng: *Rng,
    ctx: anytype,
    comptime excluded: fn (@TypeOf(ctx), usize) bool,
) ?usize {
    var total: f32 = 0;
    for (weights, 0..) |w, i| {
        if (w > 0 and !excluded(ctx, i)) total += w;
    }
    if (!(total > 0)) return null;

    const target = rng.float01() * total;
    var acc: f32 = 0;
    var last: ?usize = null;
    for (weights, 0..) |w, i| {
        if (!(w > 0) or excluded(ctx, i)) continue;
        acc += w;
        last = i;
        if (target < acc) return i;
    }
    // Rounding can leave target == total; the last usable index owns that edge.
    return last;
}

pub const Rate = struct {
    /// Expected amount per cycle.
    value: f32,
    /// Jitter, as a fraction of the whole (floored) amount.
    delta: f32,
};

fn roundHalfEven(x: f32) f32 {
    const t = @trunc(x);
    if (@abs(x - t) == 0.5) return 2 * @round(x / 2);
    return @round(x);
}

/// `cycles * rate.value`, floored, plus one with the fractional probability, plus symmetric jitter of
/// +-`delta * floored`, rounded half to even.
pub fn cyclicAmount(rng: *Rng, cycles: i32, rate: Rate) i32 {
    const total = @as(f32, @floatFromInt(cycles)) * rate.value;
    const whole = @floor(total);
    const bonus: i32 = if (rng.float01() < total - whole) 1 else 0;
    const spread = rate.delta * whole;
    const jitter = roundHalfEven(-spread + rng.float01() * (2 * spread));
    return @as(i32, @intFromFloat(whole)) + bonus + @as(i32, @intFromFloat(jitter));
}

/// Uniform index in [0, len); null when `len == 0`.
pub fn takeOneIndex(rng: *Rng, len: usize) ?usize {
    if (len == 0) return null;
    return rng.below(@intCast(len));
}

pub fn takeOne(comptime T: type, rng: *Rng, items: []const T) ?T {
    const i = takeOneIndex(rng, items.len) orelse return null;
    return items[i];
}

/// Up to `k` distinct elements of `items`, uniformly, by a partial Fisher-Yates. Reorders `items` in place and
/// returns the first `min(k, items.len)` of it.
pub fn takeRandom(comptime T: type, rng: *Rng, items: []T, k: usize) []T {
    const m = @min(k, items.len);
    for (0..m) |i| {
        const j = i + rng.below(@intCast(items.len - i));
        std.mem.swap(T, &items[i], &items[j]);
    }
    return items[0..m];
}

/// Weighted pool whose weights drift: after a key is picked, its weight drops by its `weight_factor` and the
/// removed amount is handed to every other element in proportion to its `distribution_weight`, so the total
/// weight is conserved and a just-picked key becomes less likely. (GabCore's ChangeWeight re-read the picked
/// key's data on every iteration and never redistributed; this is the intended behaviour.)
pub fn UnstableWeightPool(comptime Key: type) type {
    return struct {
        gpa: std.mem.Allocator,
        elements: []Element,
        weights: []f32,

        const Self = @This();

        pub const Element = struct {
            key: Key,
            initial_weight: f32,
            weight_factor: f32,
            distribution_weight: f32,
        };

        pub fn init(gpa: std.mem.Allocator, elements: []const Element) std.mem.Allocator.Error!Self {
            const owned = try gpa.dupe(Element, elements);
            errdefer gpa.free(owned);
            const weights = try gpa.alloc(f32, elements.len);
            var self: Self = .{ .gpa = gpa, .elements = owned, .weights = weights };
            self.resetWeights();
            return self;
        }

        pub fn deinit(self: *Self) void {
            self.gpa.free(self.elements);
            self.gpa.free(self.weights);
            self.* = undefined;
        }

        /// Replace the element set and restore initial weights.
        pub fn reset(self: *Self, elements: []const Element) std.mem.Allocator.Error!void {
            const owned = try self.gpa.dupe(Element, elements);
            errdefer self.gpa.free(owned);
            const weights = try self.gpa.alloc(f32, elements.len);
            self.gpa.free(self.elements);
            self.gpa.free(self.weights);
            self.elements = owned;
            self.weights = weights;
            self.resetWeights();
        }

        pub fn resetWeights(self: *Self) void {
            for (self.elements, self.weights) |e, *w| w.* = e.initial_weight;
        }

        /// Restore saved weights (one per element).
        pub fn setWeights(self: *Self, saved: []const f32) error{InvalidArgument}!void {
            if (saved.len != self.weights.len) return error.InvalidArgument;
            @memcpy(self.weights, saved);
        }

        pub fn isEmpty(self: Self) bool {
            return self.elements.len == 0;
        }

        pub fn indexOf(self: Self, key: Key) ?usize {
            for (self.elements, 0..) |e, i| if (std.meta.eql(e.key, key)) return i;
            return null;
        }

        pub fn weightOf(self: Self, key: Key) ?f32 {
            return self.weights[self.indexOf(key) orelse return null];
        }

        pub fn pickIndex(self: *const Self, rng: *Rng) ?usize {
            return pick(self.weights, rng);
        }

        pub fn pickIndexExcept(
            self: *const Self,
            rng: *Rng,
            ctx: anytype,
            comptime excluded: fn (@TypeOf(ctx), usize) bool,
        ) ?usize {
            return pickExcept(self.weights, rng, ctx, excluded);
        }

        pub fn pickKey(self: *const Self, rng: *Rng) ?Key {
            return self.keyAt(self.pickIndex(rng));
        }

        fn keyAt(self: *const Self, index: ?usize) ?Key {
            return self.elements[index orelse return null].key;
        }

        /// Apply the drift for a pick of `index`. Does nothing for an out-of-range index.
        pub fn shiftIndex(self: *Self, index: usize) void {
            if (index >= self.elements.len) return;
            const picked = self.elements[index];
            self.weights[index] -= picked.weight_factor;

            var others: f32 = 0;
            for (self.elements, 0..) |e, i| {
                if (i != index) others += e.distribution_weight;
            }
            if (!(others > 0)) return;
            for (self.elements, self.weights, 0..) |e, *w, i| {
                if (i != index) w.* += picked.weight_factor * e.distribution_weight / others;
            }
        }

        /// Apply the drift for a pick of `key`. Returns false for an unknown key.
        pub fn shift(self: *Self, key: Key) bool {
            const i = self.indexOf(key) orelse return false;
            self.shiftIndex(i);
            return true;
        }

        /// Pick a key, then shift. Null (and no shift) when nothing is pickable.
        pub fn pickAndShift(self: *Self, rng: *Rng) ?Key {
            const i = self.pickIndex(rng) orelse return null;
            self.shiftIndex(i);
            return self.elements[i].key;
        }
    };
}

const testing = std.testing;

test "pick consumes one draw and walks in index order" {
    const w = [_]f32{ 0, 1, 3, 0, 2 };
    var a = Rng.init(7);
    var b = Rng.init(7);
    for (0..32) |_| {
        const got = pick(&w, &a).?;
        const target = b.float01() * 6;
        const want: usize = if (target < 1) 1 else if (target < 4) 2 else 4;
        try testing.expectEqual(want, got);
    }
    try testing.expectEqual(b.next(), a.next());
}

test "pick ignores non-positive weights and returns null without drawing" {
    var r = Rng.init(1);
    const before = r;
    try testing.expectEqual(@as(?usize, null), pick(&.{}, &r));
    try testing.expectEqual(@as(?usize, null), pick(&.{ 0, -1, 0 }, &r));
    try testing.expectEqual(@as(?usize, null), pick(&.{ std.math.nan(f32), 0 }, &r));
    try testing.expectEqual(before.s, r.s);
    for (0..100) |_| try testing.expectEqual(@as(?usize, 2), pick(&.{ -5, 0, 0.5 }, &r));
}

fn isTwo(_: void, i: usize) bool {
    return i == 2;
}

test "pickExcept skips excluded indices" {
    const w = [_]f32{ 0, 1, 3, 0, 2 };
    var r = Rng.init(42);
    var seen: [5]u32 = @splat(0);
    for (0..3000) |_| seen[pickExcept(&w, &r, {}, isTwo).?] += 1;
    try testing.expectEqual(@as(u32, 0), seen[2]);
    try testing.expectEqual(@as(u32, 0), seen[0]);
    // 1:2 ratio between index 1 and 4
    try testing.expect(seen[4] > seen[1] and seen[4] < seen[1] * 3);
    try testing.expectEqual(@as(?usize, null), pickExcept(&.{ 0, 0, 5 }, &r, {}, isTwo));
}

test "pick distribution follows weights" {
    const w = [_]f32{ 1, 3 };
    var r = Rng.init(99);
    var hi: u32 = 0;
    for (0..10000) |_| hi += @intFromBool(pick(&w, &r).? == 1);
    try testing.expect(hi > 7300 and hi < 7700);
}

test "unstable pool conserves total weight and lowers the picked key" {
    const Pool = UnstableWeightPool(u8);
    var pool = try Pool.init(testing.allocator, &.{
        .{ .key = 1, .initial_weight = 10, .weight_factor = 4, .distribution_weight = 1 },
        .{ .key = 2, .initial_weight = 10, .weight_factor = 2, .distribution_weight = 1 },
        .{ .key = 3, .initial_weight = 10, .weight_factor = 2, .distribution_weight = 2 },
    });
    defer pool.deinit();

    try testing.expect(pool.shift(1));
    try testing.expectApproxEqAbs(@as(f32, 6), pool.weightOf(1).?, 1e-5);
    // 4 shared 1:2 between keys 2 and 3
    try testing.expectApproxEqAbs(@as(f32, 10 + 4.0 / 3.0), pool.weightOf(2).?, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 10 + 8.0 / 3.0), pool.weightOf(3).?, 1e-5);
    var sum: f32 = 0;
    for (pool.weights) |w| sum += w;
    try testing.expectApproxEqAbs(@as(f32, 30), sum, 1e-4);

    try testing.expect(!pool.shift(9));
    pool.resetWeights();
    try testing.expectEqual(@as(f32, 10), pool.weightOf(1).?);
}

test "unstable pool pickAndShift spreads picks" {
    const Pool = UnstableWeightPool(u8);
    var pool = try Pool.init(testing.allocator, &.{
        .{ .key = 0, .initial_weight = 5, .weight_factor = 4, .distribution_weight = 1 },
        .{ .key = 1, .initial_weight = 5, .weight_factor = 4, .distribution_weight = 1 },
    });
    defer pool.deinit();
    var r = Rng.init(3);
    var counts = [_]u32{ 0, 0 };
    for (0..2000) |_| counts[pool.pickAndShift(&r).?] += 1;
    // Strong anti-streak drift keeps the two keys near 50/50.
    try testing.expect(counts[0] > 800 and counts[1] > 800);

    var empty = try Pool.init(testing.allocator, &.{});
    defer empty.deinit();
    try testing.expectEqual(@as(?u8, null), empty.pickAndShift(&r));
    try testing.expectError(error.InvalidArgument, pool.setWeights(&.{1}));
}

test "cyclic amount" {
    var r = Rng.init(5);
    const before = r;
    try testing.expectEqual(@as(i32, 0), cyclicAmount(&r, 0, .{ .value = 0.5, .delta = 0.25 }));
    var skipped = before;
    _ = skipped.next();
    _ = skipped.next();
    try testing.expectEqual(skipped.s, r.s);

    // No jitter: result is floor or floor+1, mean matches cycles * value.
    var total: i64 = 0;
    for (0..4000) |_| {
        const a = cyclicAmount(&r, 7, .{ .value = 0.5, .delta = 0 });
        try testing.expect(a == 3 or a == 4);
        total += a;
    }
    try testing.expectApproxEqAbs(@as(f64, 3.5), @as(f64, @floatFromInt(total)) / 4000.0, 0.05);

    for (0..200) |_| {
        const a = cyclicAmount(&r, 20, .{ .value = 1, .delta = 0.25 });
        try testing.expect(a >= 15 and a <= 25);
    }
    try testing.expectEqual(@as(f32, 2), roundHalfEven(2.5));
    try testing.expectEqual(@as(f32, 4), roundHalfEven(3.5));
    try testing.expectEqual(@as(f32, -2), roundHalfEven(-2.5));
    try testing.expectEqual(@as(f32, 3), roundHalfEven(2.6));
}

test "takeOne and takeRandom" {
    var r = Rng.init(11);
    try testing.expectEqual(@as(?u8, null), takeOne(u8, &r, &.{}));
    const items = [_]u8{ 1, 2, 3 };
    for (0..50) |_| try testing.expect(takeOne(u8, &r, &items).? <= 3);

    var pool = [_]u8{ 1, 2, 3, 4, 5, 6 };
    const got = takeRandom(u8, &r, &pool, 3);
    try testing.expectEqual(@as(usize, 3), got.len);
    for (got, 0..) |a, i| for (got[i + 1 ..]) |b| try testing.expect(a != b);

    var all = [_]u8{ 1, 2, 3 };
    const every = takeRandom(u8, &r, &all, 10);
    try testing.expectEqual(@as(usize, 3), every.len);
    std.mem.sort(u8, every, {}, std.sort.asc(u8));
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, every);
}
