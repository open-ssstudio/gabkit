//! Resource store: one `f32` per (entity, resource), generational entity handles, clamped `apply` with signed
//! overflow. Port of GabCore `Resources` (including the `resources.*` golden traces), minus its dispose state.
//!
//! `Resource` is an enum with contiguous tag values `0..n-1`. Entity slots are reused LIFO; a destroyed entity's
//! handle is stale (`error.StaleHandle`). Float semantics are strict IEEE: NaN passes through `apply` unclamped.

const std = @import("std");
const Allocator = std.mem.Allocator;
const gk_collections = @import("gk_collections");
const Handle = gk_collections.Handle;
const HandlePool = gk_collections.HandlePool;

pub fn ResourceStore(comptime Resource: type) type {
    const resource_count = comptime enumCount(Resource);

    return struct {
        const Self = @This();
        pub const count = resource_count;

        pub const Op = union(enum) {
            /// Add to the current value.
            delta: f32,
            /// Replace the current value.
            set: f32,
        };

        pub const ApplyResult = extern struct {
            old_value: f32,
            new_value: f32,
            /// `new_value - old_value`.
            delta: f32,
            /// Requested value minus clamped value: positive above the cap, negative below the floor.
            overflow: f32,
        };

        gpa: Allocator,
        entities: HandlePool(void) = .empty,
        values: std.ArrayList(f32) = .empty,

        pub fn init(gpa: Allocator) Self {
            return .{ .gpa = gpa };
        }

        pub fn deinit(self: *Self) void {
            self.entities.deinit(self.gpa);
            self.values.deinit(self.gpa);
        }

        pub fn createEntity(self: *Self) !Handle {
            const h = try self.entities.acquire(self.gpa, {});
            errdefer self.entities.release(h) catch unreachable;
            const rows = self.entities.slotCount();
            const old = self.values.items.len;
            try self.values.resize(self.gpa, @as(usize, rows) * resource_count);
            if (self.values.items.len > old) @memset(self.values.items[old..], 0);
            @memset(self.rowOf(h.index), 0);
            return h;
        }

        pub fn destroyEntity(self: *Self, h: Handle) error{StaleHandle}!void {
            try self.entities.release(h);
            @memset(self.rowOf(h.index), 0);
        }

        pub fn isValid(self: *const Self, h: Handle) bool {
            return self.entities.isValid(h);
        }

        pub fn aliveCount(self: *const Self) u32 {
            return self.entities.count();
        }

        pub fn get(self: *const Self, h: Handle, r: Resource) error{StaleHandle}!f32 {
            if (!self.entities.isValid(h)) return error.StaleHandle;
            return self.values.items[idx(h.index, r)];
        }

        /// Stores `value` without clamping.
        pub fn setRaw(self: *Self, h: Handle, r: Resource, value: f32) error{StaleHandle}!void {
            if (!self.entities.isValid(h)) return error.StaleHandle;
            self.values.items[idx(h.index, r)] = value;
        }

        /// Applies `op`, then clamps to `[floor, cap]`. A cap below the floor is raised to the floor.
        pub fn apply(self: *Self, h: Handle, r: Resource, op: Op, floor: f32, cap: f32) error{StaleHandle}!ApplyResult {
            if (!self.entities.isValid(h)) return error.StaleHandle;
            const slot = &self.values.items[idx(h.index, r)];
            const old = slot.*;
            const raw = switch (op) {
                .delta => |d| old + d,
                .set => |v| v,
            };
            const clamped = clampRange(raw, floor, cap);
            slot.* = clamped;
            return .{ .old_value = old, .new_value = clamped, .delta = clamped - old, .overflow = raw - clamped };
        }

        /// Independent copy with identical handles and values.
        pub fn clone(self: *const Self) Allocator.Error!Self {
            var entities = try self.entities.clone(self.gpa);
            errdefer entities.deinit(self.gpa);
            var values = try self.values.clone(self.gpa);
            errdefer values.deinit(self.gpa);
            return .{ .gpa = self.gpa, .entities = entities, .values = values };
        }

        /// Copies the listed resources from `src_entity` in `src` into `dst_entity`.
        pub fn mergeFrom(self: *Self, src: *const Self, resources: []const Resource, dst_entity: Handle, src_entity: Handle) error{StaleHandle}!void {
            if (!self.entities.isValid(dst_entity) or !src.entities.isValid(src_entity)) return error.StaleHandle;
            for (resources) |r| {
                self.values.items[idx(dst_entity.index, r)] = src.values.items[idx(src_entity.index, r)];
            }
        }

        fn idx(entity_index: u32, r: Resource) usize {
            return @as(usize, entity_index) * resource_count + @as(usize, @intCast(@intFromEnum(r)));
        }

        fn rowOf(self: *Self, entity_index: u32) []f32 {
            const start = @as(usize, entity_index) * resource_count;
            return self.values.items[start..][0..resource_count];
        }
    };
}

/// Number of tags of a contiguous-from-zero enum; compile error otherwise.
fn enumCount(comptime E: type) usize {
    const values = switch (@typeInfo(E)) {
        .@"enum" => |e| e.field_values,
        else => @compileError(@typeName(E) ++ " must be an enum"),
    };
    if (values.len == 0) @compileError(@typeName(E) ++ " has no values");
    for (values, 0..) |v, i| {
        if (v != i) @compileError(@typeName(E) ++ " tag values must be contiguous from 0");
    }
    return values.len;
}

fn clampRange(value: f32, floor: f32, cap_in: f32) f32 {
    const cap = if (cap_in < floor) floor else cap_in;
    if (value < floor) return floor;
    if (value > cap) return cap;
    return value;
}

const testing = std.testing;
const R = enum(u8) { health, coin, block };
const Store = ResourceStore(R);

fn bits(x: f32) u32 {
    return if (std.math.isNan(x)) 0x7FC00000 else @bitCast(x);
}

// Port of the `resources.apply-*` golden traces: health 90, floor 0, cap 100.
test "apply clamps and reports signed overflow" {
    var s = Store.init(testing.allocator);
    defer s.deinit();
    const e = try s.createEntity();
    const inf = std.math.inf(f32);
    const nan = std.math.nan(f32);
    const cases = [_]struct { delta: f32, new: f32, d: f32, overflow: f32 }{
        .{ .delta = 20, .new = 100, .d = 10, .overflow = 10 },
        .{ .delta = -120, .new = 0, .d = -90, .overflow = -30 },
        .{ .delta = 0, .new = 90, .d = 0, .overflow = 0 },
        .{ .delta = 100, .new = 100, .d = 10, .overflow = 90 },
        .{ .delta = inf, .new = 100, .d = 10, .overflow = inf },
        .{ .delta = -inf, .new = 0, .d = -90, .overflow = -inf },
    };
    for (cases) |c| {
        try s.setRaw(e, .health, 90);
        const r = try s.apply(e, .health, .{ .delta = c.delta }, 0, 100);
        try testing.expectEqual(@as(f32, 90), r.old_value);
        try testing.expectEqual(c.new, r.new_value);
        try testing.expectEqual(c.d, r.delta);
        try testing.expectEqual(c.overflow, r.overflow);
        try testing.expectEqual(c.new, try s.get(e, .health));
    }
    // NaN is not clamped (comparisons are false).
    try s.setRaw(e, .health, 90);
    const r = try s.apply(e, .health, .{ .delta = nan }, 0, 100);
    try testing.expect(std.math.isNan(r.new_value) and std.math.isNan(r.overflow));
    try testing.expectEqual(@as(u32, 0x7FC00000), bits(r.new_value));
}

test "set, exact boundary, inverted range" {
    var s = Store.init(testing.allocator);
    defer s.deinit();
    const e = try s.createEntity();
    var r = try s.apply(e, .coin, .{ .set = 50 }, 0, 50);
    try testing.expectEqual(@as(f32, 50), r.new_value);
    try testing.expectEqual(@as(f32, 0), r.overflow);
    r = try s.apply(e, .coin, .{ .set = 51 }, 0, 50);
    try testing.expectEqual(@as(f32, 1), r.overflow);
    // cap 2 < floor 10: cap becomes the floor.
    try s.setRaw(e, .coin, 0);
    r = try s.apply(e, .coin, .{ .delta = 5 }, 10, 2);
    try testing.expectEqual(@as(f32, 10), r.new_value);
    try testing.expectEqual(@as(f32, -5), r.overflow);
}

test "clone and mergeFrom" {
    var s = Store.init(testing.allocator);
    defer s.deinit();
    const e = try s.createEntity();
    try s.setRaw(e, .health, 80);
    try s.setRaw(e, .coin, 50);
    var c = try s.clone();
    defer c.deinit();
    try c.setRaw(e, .health, 20);
    try c.setRaw(e, .coin, 12);
    try testing.expectEqual(@as(f32, 80), try s.get(e, .health));
    try testing.expectEqual(@as(f32, 20), try c.get(e, .health));
    try s.mergeFrom(&c, &.{.coin}, e, e);
    try testing.expectEqual(@as(f32, 80), try s.get(e, .health));
    try testing.expectEqual(@as(f32, 12), try s.get(e, .coin));
}

test "entity reuse and stale handles" {
    var s = Store.init(testing.allocator);
    defer s.deinit();
    const e = try s.createEntity();
    try s.setRaw(e, .block, 7);
    try s.destroyEntity(e);
    const n = try s.createEntity();
    _ = try s.createEntity();
    try testing.expectEqual(e.index, n.index);
    try testing.expect(n.generation != e.generation);
    try testing.expectEqual(@as(u32, 2), s.aliveCount());
    try testing.expectEqual(@as(f32, 0), try s.get(n, .block)); // row cleared
    try testing.expectError(error.StaleHandle, s.get(e, .health));
    try testing.expectError(error.StaleHandle, s.apply(e, .coin, .{ .delta = 2 }, 0, 10));
    try testing.expectError(error.StaleHandle, s.destroyEntity(e));
    try testing.expectError(error.StaleHandle, s.mergeFrom(&s, &.{.coin}, e, n));
}
