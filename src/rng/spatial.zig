//! Poisson-disc sampling and a small spatial grid.
//!
//! Candidate points use `gk_dmath` sine and cosine, so the points are bit-identical across targets and libm versions.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Rng = @import("Rng.zig");
const dmath = @import("gk_dmath");

pub const Point = struct { x: f32, y: f32 };

const tau: f32 = 2 * std.math.pi;

/// Grid of items bucketed by cell, for "is there anything within r of here" queries. Items are points; an
/// item is found by any query whose circle (centre and radius) contains it.
pub fn SpatialGrid(comptime T: type) type {
    return struct {
        gpa: Allocator,
        width: f32,
        height: f32,
        cell_length: f32,
        cells_x: u32,
        cells_y: u32,
        cells: []std.ArrayList(u32),
        items: std.ArrayList(Item) = .empty,
        free: std.ArrayList(u32) = .empty,

        const Self = @This();

        const Item = struct { value: T, x: f32, y: f32 };

        /// Cell edge is the mean of both radii over sqrt(2), so a cell holds at most one sample whose radius
        /// lies in [min_radius, max_radius].
        pub fn init(gpa: Allocator, width: f32, height: f32, min_radius: f32, max_radius: f32) Allocator.Error!Self {
            const cell = (min_radius + max_radius) * 0.5 / @sqrt(2.0);
            std.debug.assert(cell > 0 and width > 0 and height > 0);
            const cx: u32 = @max(1, @as(u32, @intFromFloat(@ceil(width / cell))));
            const cy: u32 = @max(1, @as(u32, @intFromFloat(@ceil(height / cell))));
            const cells = try gpa.alloc(std.ArrayList(u32), @as(usize, cx) * cy);
            for (cells) |*c| c.* = .empty;
            return .{ .gpa = gpa, .width = width, .height = height, .cell_length = cell, .cells_x = cx, .cells_y = cy, .cells = cells };
        }

        pub fn deinit(self: *Self) void {
            for (self.cells) |*c| c.deinit(self.gpa);
            self.gpa.free(self.cells);
            self.items.deinit(self.gpa);
            self.free.deinit(self.gpa);
            self.* = undefined;
        }

        pub fn clear(self: *Self) void {
            for (self.cells) |*c| c.clearRetainingCapacity();
            self.items.clearRetainingCapacity();
            self.free.clearRetainingCapacity();
        }

        pub fn count(self: Self) usize {
            return self.items.items.len - self.free.items.len;
        }

        fn cellCoord(self: Self, v: f32, cells: u32) u32 {
            const c: u32 = @intFromFloat(v / self.cell_length);
            return @min(c, cells - 1);
        }

        fn inBounds(self: Self, x: f32, y: f32) bool {
            return x >= 0 and x <= self.width and y >= 0 and y <= self.height;
        }

        /// Add without a clearance check. False when (x, y) is outside the grid.
        pub fn add(self: *Self, value: T, x: f32, y: f32) Allocator.Error!bool {
            if (!self.inBounds(x, y)) return false;
            const cell = self.cellCoord(y, self.cells_y) * @as(usize, self.cells_x) + self.cellCoord(x, self.cells_x);
            const item: Item = .{ .value = value, .x = x, .y = y };
            const id: u32 = if (self.free.pop()) |slot| blk: {
                self.items.items[slot] = item;
                break :blk slot;
            } else blk: {
                try self.items.append(self.gpa, item);
                break :blk @intCast(self.items.items.len - 1);
            };
            errdefer self.free.append(self.gpa, id) catch {};
            try self.cells[cell].append(self.gpa, id);
            return true;
        }

        /// Add only when no item lies within `radius` of (x, y) and the point is inside the grid.
        pub fn addIfOpen(self: *Self, value: T, x: f32, y: f32, radius: f32) Allocator.Error!bool {
            if (!self.isOpen(x, y, radius)) return false;
            return self.add(value, x, y);
        }

        /// True when (x, y) is inside the grid and no item lies strictly closer than `radius`.
        pub fn isOpen(self: Self, x: f32, y: f32, radius: f32) bool {
            if (!self.inBounds(x, y)) return false;
            var it = self.near(x, y, radius);
            return it.next() == null;
        }

        /// Append every item within `radius` of (x, y) to `out`, in cell order.
        pub fn getAt(self: Self, x: f32, y: f32, radius: f32, out: *std.ArrayList(T)) Allocator.Error!void {
            if (!self.inBounds(x, y)) return;
            var it = self.near(x, y, radius);
            while (it.next()) |item| try out.append(self.gpa, item.value);
        }

        /// Remove the first item equal to `value`. False when absent.
        pub fn remove(self: *Self, value: T) Allocator.Error!bool {
            for (self.cells) |*cell| {
                for (cell.items, 0..) |id, i| {
                    if (!std.meta.eql(self.items.items[id].value, value)) continue;
                    _ = cell.swapRemove(i);
                    try self.free.append(self.gpa, id);
                    return true;
                }
            }
            return false;
        }

        const Near = struct {
            grid: *const Self,
            x: f32,
            y: f32,
            r2: f32,
            x0: u32,
            x1: u32,
            y1: u32,
            cx: u32,
            cy: u32,
            k: usize = 0,

            fn next(it: *Near) ?*const Item {
                while (true) {
                    const cell = &it.grid.cells[it.cy * @as(usize, it.grid.cells_x) + it.cx];
                    while (it.k < cell.items.len) {
                        const item = &it.grid.items.items[cell.items[it.k]];
                        it.k += 1;
                        const dx = item.x - it.x;
                        const dy = item.y - it.y;
                        if (dx * dx + dy * dy < it.r2) return item;
                    }
                    it.k = 0;
                    if (it.cx < it.x1) {
                        it.cx += 1;
                    } else if (it.cy < it.y1) {
                        it.cy += 1;
                        it.cx = it.x0;
                    } else return null;
                }
            }
        };

        fn near(self: *const Self, x: f32, y: f32, radius: f32) Near {
            const reach: u32 = @intFromFloat(@ceil(@max(radius, 0) / self.cell_length));
            const cx = self.cellCoord(x, self.cells_x);
            const cy = self.cellCoord(y, self.cells_y);
            const x0 = cx -| reach;
            const y0 = cy -| reach;
            return .{
                .grid = self,
                .x = x,
                .y = y,
                .r2 = radius * radius,
                .x0 = x0,
                .x1 = @min(cx +| reach, self.cells_x - 1),
                .y1 = @min(cy +| reach, self.cells_y - 1),
                .cx = x0,
                .cy = y0,
            };
        }
    };
}

/// Bridson Poisson-disc sampling with one radius: no two points closer than `radius`, all inside
/// [0, width) x [0, height). Starts at the region centre. `rejection` is the attempts per spawn point (30 is
/// the usual value). Caller owns the returned slice.
pub fn uniformPoints(
    gpa: Allocator,
    rng: *Rng,
    radius: f32,
    width: f32,
    height: f32,
    rejection: u32,
) Allocator.Error![]Point {
    std.debug.assert(radius > 0 and width > 0 and height > 0);
    const cell = radius / @sqrt(2.0);
    const gx: usize = @intFromFloat(@ceil(width / cell));
    const gy: usize = @intFromFloat(@ceil(height / cell));
    const grid = try gpa.alloc(u32, gx * gy);
    defer gpa.free(grid);
    @memset(grid, 0); // point index + 1

    var points: std.ArrayList(Point) = .empty;
    errdefer points.deinit(gpa);
    var spawn: std.ArrayList(Point) = .empty;
    defer spawn.deinit(gpa);
    try spawn.append(gpa, .{ .x = width / 2, .y = height / 2 });

    while (spawn.items.len > 0) {
        const si = rng.below(@intCast(spawn.items.len));
        const centre = spawn.items[si];
        var accepted = false;
        for (0..rejection) |_| {
            const angle = rng.float01() * tau;
            const dist = radius + rng.float01() * radius;
            const cand: Point = .{ .x = centre.x + dmath.sin(angle) * dist, .y = centre.y + dmath.cos(angle) * dist };
            if (!(cand.x >= 0 and cand.x < width and cand.y >= 0 and cand.y < height)) continue;
            const cx: usize = @min(@as(usize, @intFromFloat(cand.x / cell)), gx - 1);
            const cy: usize = @min(@as(usize, @intFromFloat(cand.y / cell)), gy - 1);
            var ok = true;
            scan: for (cy -| 2..@min(cy + 3, gy)) |y| {
                for (cx -| 2..@min(cx + 3, gx)) |x| {
                    const id = grid[y * gx + x];
                    if (id == 0) continue;
                    const p = points.items[id - 1];
                    const dx = cand.x - p.x;
                    const dy = cand.y - p.y;
                    if (dx * dx + dy * dy < radius * radius) {
                        ok = false;
                        break :scan;
                    }
                }
            }
            if (!ok) continue;
            try points.append(gpa, cand);
            try spawn.append(gpa, cand);
            grid[cy * gx + cx] = @intCast(points.items.len);
            accepted = true;
            break;
        }
        if (!accepted) _ = spawn.swapRemove(si);
    }
    return points.toOwnedSlice(gpa);
}

/// Poisson-disc sampling where the clearance is `radiusAt(ctx, parent_index, x, y)`, evaluated at the active
/// point a candidate grows from. `min_radius`/`max_radius` only size the grid; they bound `radiusAt` but are not
/// enforced. Starts at the region centre. Caller owns the returned slice.
pub fn variablePoints(
    gpa: Allocator,
    rng: *Rng,
    width: f32,
    height: f32,
    min_radius: f32,
    max_radius: f32,
    rejection: u32,
    ctx: anytype,
    comptime radiusAt: fn (@TypeOf(ctx), usize, f32, f32) f32,
) Allocator.Error![]Point {
    var grid = try SpatialGrid(u32).init(gpa, width, height, min_radius, max_radius);
    defer grid.deinit();
    var points: std.ArrayList(Point) = .empty;
    errdefer points.deinit(gpa);
    var active: std.ArrayList(u32) = .empty;
    defer active.deinit(gpa);

    try points.append(gpa, .{ .x = width / 2, .y = height / 2 });
    try active.append(gpa, 0);
    _ = try grid.add(0, width / 2, height / 2);

    while (active.items.len > 0) {
        const ai = rng.below(@intCast(active.items.len));
        const parent = active.items[ai];
        const centre = points.items[parent];
        var found = false;
        for (0..rejection) |_| {
            const radius = radiusAt(ctx, parent, centre.x, centre.y);
            const dist = rng.float01() * radius + radius;
            const angle = rng.float01() * tau;
            const cand: Point = .{ .x = centre.x + dmath.cos(angle) * dist, .y = centre.y + dmath.sin(angle) * dist };
            const id: u32 = @intCast(points.items.len);
            if (!try grid.addIfOpen(id, cand.x, cand.y, radius)) continue;
            try points.append(gpa, cand);
            try active.append(gpa, id);
            found = true;
            break;
        }
        if (!found) _ = active.swapRemove(ai);
    }
    return points.toOwnedSlice(gpa);
}

const testing = std.testing;

test "grid add, query, open, remove" {
    var g = try SpatialGrid(i32).init(testing.allocator, 4, 3, 0.4, 0.8);
    defer g.deinit();
    try testing.expectApproxEqAbs(@as(f32, 0.4243), g.cell_length, 1e-3);
    try testing.expectEqual(@as(u32, 10), g.cells_x);
    try testing.expectEqual(@as(u32, 8), g.cells_y);

    try testing.expect(try g.add(7, 1, 1));
    try testing.expect(!try g.addIfOpen(8, 1.1, 1.1, 0.5));
    try testing.expect(try g.addIfOpen(9, 3, 2, 0.5));
    try testing.expect(!try g.add(1, -1, 0));
    try testing.expect(!g.isOpen(9, 9, 0.1));
    try testing.expect(!g.isOpen(1, 1.2, 0.5));
    try testing.expect(g.isOpen(2, 0.2, 0.5));

    var hits: std.ArrayList(i32) = .empty;
    defer hits.deinit(testing.allocator);
    try g.getAt(1, 1, 0.5, &hits);
    try testing.expectEqualSlices(i32, &.{7}, hits.items);
    hits.clearRetainingCapacity();
    try g.getAt(2, 1.5, 5, &hits);
    try testing.expectEqual(@as(usize, 2), hits.items.len);

    try testing.expect(try g.remove(7));
    try testing.expect(!try g.remove(7));
    try testing.expect(g.isOpen(1, 1, 0.5));
    try testing.expectEqual(@as(usize, 1), g.count());
    try testing.expect(try g.add(5, 1, 1)); // reuses the freed slot
    try testing.expectEqual(@as(usize, 2), g.count());
    g.clear();
    try testing.expectEqual(@as(usize, 0), g.count());
    // x == width lands in the last cell
    try testing.expect(try g.add(1, 4, 3));
}

test "uniform poisson points respect radius and bounds and are deterministic" {
    var r1 = Rng.init(42);
    const pts = try uniformPoints(testing.allocator, &r1, 0.7, 4, 3, 8);
    defer testing.allocator.free(pts);
    try testing.expect(pts.len > 8);
    for (pts, 0..) |p, i| {
        try testing.expect(p.x >= 0 and p.x < 4 and p.y >= 0 and p.y < 3);
        for (pts[i + 1 ..]) |q| {
            const dx = p.x - q.x;
            const dy = p.y - q.y;
            try testing.expect(dx * dx + dy * dy >= 0.7 * 0.7);
        }
    }
    var r2 = Rng.init(42);
    const again = try uniformPoints(testing.allocator, &r2, 0.7, 4, 3, 8);
    defer testing.allocator.free(again);
    try testing.expectEqualSlices(Point, pts, again);
}

fn constRadius(_: void, _: usize, _: f32, _: f32) f32 {
    return 0.5;
}

fn rampRadius(w: f32, _: usize, x: f32, _: f32) f32 {
    return 0.4 + (x / w) * 0.2;
}

test "variable poisson points" {
    var r = Rng.init(9);
    const pts = try variablePoints(testing.allocator, &r, 4, 3, 0.5, 0.5, 8, {}, constRadius);
    defer testing.allocator.free(pts);
    try testing.expect(pts.len > 8);
    try testing.expectEqual(Point{ .x = 2, .y = 1.5 }, pts[0]);
    for (pts, 0..) |p, i| {
        try testing.expect(p.x >= 0 and p.x <= 4 and p.y >= 0 and p.y <= 3);
        for (pts[i + 1 ..]) |q| {
            const dx = p.x - q.x;
            const dy = p.y - q.y;
            try testing.expect(dx * dx + dy * dy >= 0.5 * 0.5);
        }
    }

    const ramp = try variablePoints(testing.allocator, &r, 4, 3, 0.4, 0.6, 8, @as(f32, 4), rampRadius);
    defer testing.allocator.free(ramp);
    try testing.expect(ramp.len > 8);
}

test "uniform poisson golden points use deterministic sin and cos" {
    var r = Rng.init(42);
    const pts = try uniformPoints(testing.allocator, &r, 0.7, 4, 3, 8);
    defer testing.allocator.free(pts);
    try testing.expectEqual(@as(usize, 15), pts.len);
    const golden = [_][2]u32{
        .{ 0x4033dfa3, 0x3f25dbe6 }, .{ 0x402fcadc, 0x3ff149b5 }, .{ 0x3fdfe952, 0x4027077c }, .{ 0x3ff63331, 0x3fc1aad0 },
    };
    for (golden, pts[0..golden.len]) |bits, p| {
        try testing.expectEqual(bits, [2]u32{ @bitCast(p.x), @bitCast(p.y) });
    }
}

test "variable poisson golden points use deterministic sin and cos" {
    var r = Rng.init(42);
    const pts = try variablePoints(testing.allocator, &r, 4, 3, 0.5, 0.5, 8, {}, constRadius);
    defer testing.allocator.free(pts);
    try testing.expectEqual(@as(usize, 29), pts.len);
    // The first point is the region centre; the rest grow from it through dmath.sin and dmath.cos.
    const golden = [_][2]u32{
        .{ 0x40000000, 0x3fc00000 }, .{ 0x3fda71da, 0x3f6044dc }, .{ 0x400d8fff, 0x3e38f538 }, .{ 0x403b2bfc, 0x3f26ab89 },
    };
    for (golden, pts[0..golden.len]) |bits, p| {
        try testing.expectEqual(bits, [2]u32{ @bitCast(p.x), @bitCast(p.y) });
    }
}
