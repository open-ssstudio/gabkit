//! Fixed-capacity presentation springs. Each live spring is stepped once per call.
const std = @import("std");
const collections = @import("gk_collections");
pub const Handle = collections.Handle;
const rest_offset: f32 = 5e-4;
const rest_velocity: f32 = 5e-3;

fn snapToRest(value: *f64, velocity: *f64, target: f64) void {
    if (@abs(value.* - target) <= rest_offset and @abs(velocity.*) <= rest_velocity) {
        value.* = target;
        velocity.* = 0;
    }
}

pub const Params = struct {
    /// Stiffness (angular frequency squared) and damping for a unit mass.
    stiffness: f32 = 100,
    damping: f32 = 10,

    fn valid(self: Params) bool {
        return std.math.isFinite(self.stiffness) and self.stiffness > 0 and
            std.math.isFinite(self.damping) and self.damping >= 0;
    }
};

const Row = struct {
    handle: Handle,
    value: f64,
    velocity: f64 = 0,
    target: f64,
    params: Params,
};

pub const Bank = struct {
    rows: std.MultiArrayList(Row) = .{},
    handles: collections.HandlePool(usize) = .empty,
    capacity: u32,

    pub fn init(allocator: std.mem.Allocator, capacity: u32) !Bank {
        var self: Bank = .{ .capacity = capacity };
        errdefer self.deinit(allocator);
        try self.handles.ensureCapacity(allocator, capacity);
        try self.rows.ensureTotalCapacity(allocator, capacity);
        return self;
    }

    pub fn deinit(self: *Bank, allocator: std.mem.Allocator) void {
        self.rows.deinit(allocator);
        self.handles.deinit(allocator);
        self.* = .{ .capacity = 0 };
    }

    pub fn create(self: *Bank, rest: f32, params: Params) !Handle {
        if (!std.math.isFinite(rest) or !params.valid()) return error.InvalidSpring;
        if (self.rows.len == self.capacity) return error.CapacityExceeded;
        const handle = self.handles.acquire(.failing, self.rows.len) catch unreachable;
        self.rows.appendAssumeCapacity(.{ .handle = handle, .value = rest, .target = rest, .params = params });
        return handle;
    }

    pub fn release(self: *Bank, handle: Handle) error{StaleHandle}!void {
        const index = try self.handles.get(handle);
        try self.handles.release(handle);
        self.rows.swapRemove(index);
        if (index < self.rows.len) {
            const moved = self.rows.items(.handle)[index];
            (self.handles.getPtr(moved) catch unreachable).* = index;
        }
    }

    pub fn value(self: *const Bank, handle: Handle) error{StaleHandle}!f32 {
        return @floatCast(self.rows.items(.value)[try self.handles.get(handle)]);
    }

    /// True while at least one spring has a nonzero offset or velocity.
    pub fn moving(self: *const Bank) bool {
        const rows = self.rows.slice();
        for (rows.items(.value), rows.items(.velocity), rows.items(.target)) |x, v, target| {
            if (x != target or v != 0) return true;
        }
        return false;
    }

    pub fn settled(self: *const Bank, handle: Handle) error{StaleHandle}!bool {
        const index = try self.handles.get(handle);
        return self.rows.items(.value)[index] == self.rows.items(.target)[index] and
            self.rows.items(.velocity)[index] == 0;
    }

    pub fn setTarget(self: *Bank, handle: Handle, target: f32) !void {
        const index = try self.handles.get(handle);
        if (!std.math.isFinite(target)) return error.InvalidSpring;
        self.rows.items(.target)[index] = target;
    }

    /// Displaces the current value and applies the supplied tuning.
    pub fn pull(self: *Bank, handle: Handle, displacement: f32, params: Params) !void {
        const index = try self.handles.get(handle);
        if (!std.math.isFinite(displacement) or !params.valid()) return error.InvalidSpring;
        self.rows.items(.value)[index] += displacement;
        self.rows.items(.params)[index] = params;
    }

    /// Adds to velocity without displacing the current value.
    pub fn impulse(self: *Bank, handle: Handle, velocity: f32) !void {
        const index = try self.handles.get(handle);
        if (!std.math.isFinite(velocity)) return error.InvalidSpring;
        self.rows.items(.velocity)[index] += velocity;
    }

    pub fn step(self: *Bank, dt: f32) void {
        const rows = self.rows.slice();
        for (rows.items(.value), rows.items(.velocity), rows.items(.target), rows.items(.params)) |*x, *v, target, p| {
            advance(x, v, target, p, dt);
        }
    }
};

/// Moves one spring by `dt` seconds: `x` is its value, `v` its velocity. The result is exact for any `dt`. It snaps to
/// `target` once it is nearly still. `Bank.step` calls this for every row; use it
/// directly for a single spring that needs no handle, such as a camera punch. It does nothing if `dt` is not finite or not
/// above zero.
pub fn advance(x: *f64, v: *f64, target: f64, p: Params, dt: f32) void {
    if (!std.math.isFinite(dt) or dt <= 0) return;
    const offset = x.* - target;
    const velocity = v.*;
    if (offset == 0 and velocity == 0) return;
    const decay = @as(f64, p.damping) * 0.5;
    const discriminant = decay * decay - p.stiffness;

    // Solve x'' + damping*x' + stiffness*x = 0 for the offset from target.
    if (discriminant < 0) {
        const omega = @sqrt(-discriminant);
        const envelope = @exp(-decay * dt);
        const sin = @sin(omega * dt) / omega;
        const cos = @cos(omega * dt);
        x.* = target + envelope * (offset * cos + (velocity + decay * offset) * sin);
        v.* = envelope * (velocity * cos - (decay * velocity + p.stiffness * offset) * sin);
    } else if (discriminant == 0) {
        const envelope = @exp(-decay * dt);
        const slope = velocity + decay * offset;
        x.* = target + envelope * (offset + slope * dt);
        v.* = envelope * (velocity - decay * slope * dt);
    } else {
        const fast = -decay - @sqrt(discriminant);
        const slow = @as(f64, p.stiffness) / fast;
        const slow_part = (velocity - fast * offset) / (slow - fast) * @exp(slow * dt);
        const fast_part = (slow * offset - velocity) / (slow - fast) * @exp(fast * dt);
        x.* = target + slow_part + fast_part;
        v.* = slow * slow_part + fast * fast_part;
    }
    snapToRest(x, v, target);
}

test "spring converges to its target after displacement and impulse" {
    const gpa = std.testing.allocator;
    var bank = try Bank.init(gpa, 1);
    defer bank.deinit(gpa);
    const h = try bank.create(1, .{});
    try bank.setTarget(h, 5);
    try bank.pull(h, 2, .{});
    try bank.impulse(h, -10);
    try std.testing.expectEqual(@as(f32, 3), try bank.value(h));
    bank.step(1.0 / 60.0);
    try std.testing.expect((try bank.value(h)) < 3);
    for (0..240) |_| bank.step(1.0 / 60.0);
    try std.testing.expectEqual(@as(f32, 5), try bank.value(h));
    try std.testing.expect(try bank.settled(h));
    try std.testing.expect(!bank.moving());
}

test "critical and overdamped springs approach from one side with variable dt" {
    const gpa = std.testing.allocator;
    var bank = try Bank.init(gpa, 2);
    defer bank.deinit(gpa);
    const critical = try bank.create(0, .{ .damping = 20 });
    const over = try bank.create(0, .{ .damping = 30 });
    for ([_]Handle{ critical, over }) |h| try bank.setTarget(h, 1);
    var previous: [2]f32 = .{ 0, 0 };
    for (0..120) |i| {
        bank.step(if (i % 2 == 0) 0.008 else 0.024);
        for ([_]Handle{ critical, over }, &previous) |h, *last| {
            const x = try bank.value(h);
            try std.testing.expect(x >= last.* and x <= 1);
            last.* = x;
        }
    }
    try std.testing.expectApproxEqAbs(@as(f32, 1), previous[0], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 1), previous[1], 0.002);
}

test "spring bank reuses slots without allocating and rejects stale handles" {
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const gpa = counting.allocator();
    var bank = try Bank.init(gpa, 2);
    defer bank.deinit(gpa);
    const allocations = counting.allocations;
    const first = try bank.create(0, .{});
    const second = try bank.create(3, .{});
    try std.testing.expectError(error.CapacityExceeded, bank.create(0, .{}));
    try bank.release(first);
    const recycled = try bank.create(0, .{});
    try std.testing.expectEqual(first.index, recycled.index);
    try std.testing.expectError(error.StaleHandle, bank.impulse(first, 1));
    try bank.pull(second, 1, .{});
    try std.testing.expectEqual(@as(f32, 4), try bank.value(second));
    for (0..100) |_| bank.step(0.016);
    try std.testing.expectEqual(allocations, counting.allocations);
}

test "spring rest requires both a small offset and small velocity" {
    const allocator = std.testing.allocator;
    var bank = try Bank.init(allocator, 2);
    defer bank.deinit(allocator);
    const offset = try bank.create(0, .{});
    const speed = try bank.create(0, .{});
    try std.testing.expect(!bank.moving());

    try bank.setTarget(offset, rest_offset);
    try bank.impulse(speed, rest_velocity);
    try std.testing.expect(!(try bank.settled(offset)));
    try std.testing.expect(!(try bank.settled(speed)));
    bank.step(1.0 / 60.0);
    try std.testing.expect(try bank.settled(offset));
    try std.testing.expectEqual(rest_offset, try bank.value(offset));
    try std.testing.expect(try bank.settled(speed));
    try std.testing.expect(!bank.moving());

    try bank.pull(offset, 0.0006, .{});
    try bank.impulse(speed, 0.006);
    try std.testing.expect(!(try bank.settled(offset)));
    try std.testing.expect(!(try bank.settled(speed)));
    try bank.release(offset);
    try std.testing.expectError(error.StaleHandle, bank.settled(offset));
    try std.testing.expect(bank.moving());
    for (0..30) |_| bank.step(1.0 / 60.0);
    try std.testing.expect(try bank.settled(speed));
    try std.testing.expectEqual(@as(f32, 0), try bank.value(speed));
    try std.testing.expect(!bank.moving());
}

test "a tiny pull displaces a resting spring until it steps" {
    const allocator = std.testing.allocator;
    var bank = try Bank.init(allocator, 1);
    defer bank.deinit(allocator);
    const handle = try bank.create(0, .{});
    const displacement = rest_offset / 2;
    try bank.pull(handle, displacement, .{});
    try std.testing.expectEqual(displacement, try bank.value(handle));
    try std.testing.expect(bank.moving());

    bank.step(1.0 / 60.0);
    try std.testing.expectEqual(@as(f32, 0), try bank.value(handle));
    try std.testing.expect(try bank.settled(handle));
}

test "spring steps keep their bit pattern across the three regimes" {
    const allocator = std.testing.allocator;
    var bank = try Bank.init(allocator, 4);
    defer bank.deinit(allocator);
    const tunings = [_]Params{ .{ .stiffness = 300, .damping = 18 }, .{ .stiffness = 100, .damping = 20 }, .{ .stiffness = 100, .damping = 30 }, .{} };
    var handles: [4]Handle = undefined;
    for (&handles, tunings, 0..) |*h, params, i| {
        h.* = try bank.create(@floatFromInt(i), params);
        try bank.setTarget(h.*, 2);
        try bank.pull(h.*, 0.5 + @as(f32, @floatFromInt(i)), params);
        try bank.impulse(h.*, 3 - @as(f32, @floatFromInt(i)));
    }
    var hasher = std.hash.Wyhash.init(0);
    for (0..400) |i| {
        bank.step(if (i % 3 == 0) 0.004 else 1.0 / 60.0);
        const rows = bank.rows.slice();
        hasher.update(std.mem.sliceAsBytes(rows.items(.value)));
        hasher.update(std.mem.sliceAsBytes(rows.items(.velocity)));
    }
    try std.testing.expectEqual(@as(u64, 0xa2f0bfa154b3a010), hasher.final());
}
