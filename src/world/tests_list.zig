//! List gaps (GKIT-40): order-preserving removal, the `items()`/`mut()` slice view, and union and packed rows.

const std = @import("std");
const testing = std.testing;
const gk_world = @import("root.zig");

const snapshot = gk_world.snapshot;
const List = gk_world.List;
const ListOf = gk_world.ListOf;
const Report = gk_world.RestoreReport;

const Shot = struct { id: u32 = 0, life: u16 = 30 };

fn expectIds(l: anytype, want: []const u32) !void {
    try testing.expectEqual(@as(u32, @intCast(want.len)), l.len());
    for (want, 0..) |id, i| try testing.expectEqual(id, l.read(@intCast(i)).?.id);
}

fn fill(l: anytype, n: u32) !void {
    l.clear();
    for (0..n) |i| _ = try l.push(.{ .id = @intCast(i), .life = @intCast(i * 2) });
}

fn orderedRemoveCases(comptime L: type) !void {
    var l: L = .{};
    try fill(&l, 6);
    l.orderedRemove(0);
    try expectIds(&l, &.{ 1, 2, 3, 4, 5 });
    l.orderedRemove(2);
    try expectIds(&l, &.{ 1, 2, 4, 5 });
    l.orderedRemove(3);
    try expectIds(&l, &.{ 1, 2, 4 });
    // Fields travel with their row.
    try testing.expectEqual(@as(u16, 8), l.read(2).?.life);
    l.orderedRemove(0);
    l.orderedRemove(0);
    l.orderedRemove(0);
    try expectIds(&l, &.{});
    // A full list is still pushable after a removal.
    try fill(&l, 8);
    l.orderedRemove(4);
    _ = try l.push(.{ .id = 99 });
    try expectIds(&l, &.{ 0, 1, 2, 3, 5, 6, 7, 99 });
}

test "list: orderedRemove keeps push order at the start, middle and end, in both layouts" {
    try orderedRemoveCases(ListOf(Shot, 8, .{ .layout = .rows, .warn = false }));
    try orderedRemoveCases(ListOf(Shot, 8, .{ .layout = .columns, .warn = false }));
}

// `retain` hands `*Shot` in the rows layout and a row of field pointers in the columns layout.
fn idOf(r: anytype) u32 {
    return if (@TypeOf(r) == *Shot) r.id else r.id.*;
}

const Pred = struct {
    fn odd(_: void, r: anytype) bool {
        return idOf(r) % 2 == 1;
    }
    fn above(min: u32, r: anytype) bool {
        return idOf(r) > min;
    }
    fn tick(_: void, r: anytype) bool {
        if (@TypeOf(r) == *Shot) {
            r.life -|= 1;
            return r.life > 0;
        }
        r.life.* -|= 1;
        return r.life.* > 0;
    }
};

fn retainCases(comptime L: type) !void {
    var l: L = .{};
    try fill(&l, 10);
    try testing.expectEqual(@as(u32, 5), l.retain({}, Pred.odd));
    try expectIds(&l, &.{ 1, 3, 5, 7, 9 });
    try testing.expectEqual(@as(u32, 0), l.retain(@as(u32, 0), Pred.above));
    try testing.expectEqual(@as(u32, 2), l.retain(@as(u32, 4), Pred.above));
    try expectIds(&l, &.{ 5, 7, 9 });
    try testing.expectEqual(@as(u32, 3), l.retain(@as(u32, 100), Pred.above));
    try expectIds(&l, &.{});
    try testing.expectEqual(@as(u32, 0), l.retain({}, Pred.odd)); // empty list

    // The predicate may update a row it keeps; the update survives the move.
    try fill(&l, 6); // life 0, 2, 4, 6, 8, 10
    try testing.expectEqual(@as(u32, 1), l.retain({}, Pred.tick));
    try testing.expectEqual(@as(u32, 5), l.len());
    try testing.expectEqual(@as(u16, 1), l.read(0).?.life); // id 1: 2 - 1
    try testing.expectEqual(@as(u16, 9), l.read(4).?.life); // id 5: 10 - 1

    // Against a reference built by filtering an array, over many sizes and a pseudo-random pattern.
    var prng = std.Random.DefaultPrng.init(7);
    var n: u32 = 0;
    while (n <= 8) : (n += 1) {
        for (0..20) |_| {
            try fill(&l, n);
            var ref: [8]u32 = undefined;
            var ref_n: usize = 0;
            const mask: u32 = prng.random().int(u32);
            for (0..n) |i| if (mask >> @intCast(i) & 1 == 1) {
                ref[ref_n] = @intCast(i);
                ref_n += 1;
            };
            const Mask = struct {
                fn keep(m: u32, r: anytype) bool {
                    return m >> @intCast(idOf(r)) & 1 == 1;
                }
            };
            try testing.expectEqual(n - @as(u32, @intCast(ref_n)), l.retain(mask, Mask.keep));
            try expectIds(&l, ref[0..ref_n]);
        }
    }
}

test "list: retain compacts in order, against a filtered array, in both layouts" {
    try retainCases(ListOf(Shot, 16, .{ .layout = .rows, .warn = false }));
    try retainCases(ListOf(Shot, 16, .{ .layout = .columns, .warn = false }));
}

test "list: retain hands *T in the rows layout and field pointers in the columns layout" {
    const L = ListOf(Shot, 8, .{ .layout = .rows, .warn = false });
    var l: L = .{};
    try fill(&l, 6); // id 0..5, life 0, 2, .., 10
    const Keep = struct {
        fn f(bonus: u16, r: *Shot) bool {
            if (r.id % 2 == 0 or r.life < 2) return false; // reads two fields
            r.life += bonus; // a kept row is updated in place
            return true;
        }
    };
    try testing.expectEqual(@as(u32, 3), l.retain(@as(u16, 100), Keep.f));
    try expectIds(&l, &.{ 1, 3, 5 });
    try testing.expectEqual(@as(u16, 106), l.read(1).?.life);
    try testing.expectEqual(@as(u16, 110), l.read(2).?.life);

    // Columns layout is unchanged: a row of field pointers.
    var c: ListOf(Shot, 8, .{ .layout = .columns, .warn = false }) = .{};
    try fill(&c, 6);
    try testing.expectEqual(@as(u32, 3), c.retain({}, struct {
        fn f(_: void, r: anytype) bool {
            comptime std.debug.assert(@TypeOf(r.id) == *u32);
            if (r.id.* % 2 == 0 or r.life.* < 2) return false;
            r.life.* += 100;
            return true;
        }
    }.f));
    try expectIds(&c, &.{ 1, 3, 5 });
    try testing.expectEqual(@as(u16, 106), c.read(1).?.life);
}

fn truncateCases(comptime L: type) !void {
    var l: L = .{};
    try fill(&l, 6);
    l.truncate(6); // equal: no change
    try expectIds(&l, &.{ 0, 1, 2, 3, 4, 5 });
    l.truncate(4);
    try expectIds(&l, &.{ 0, 1, 2, 3 });
    _ = try l.push(.{ .id = 9 });
    try expectIds(&l, &.{ 0, 1, 2, 3, 9 });
    l.truncate(0);
    try expectIds(&l, &.{});
    l.truncate(0); // empty list
    try expectIds(&l, &.{});
}

test "list: truncate keeps the first n rows, in both layouts" {
    try truncateCases(ListOf(Shot, 8, .{ .layout = .rows, .warn = false }));
    try truncateCases(ListOf(Shot, 8, .{ .layout = .columns, .warn = false }));

    // The manual compaction loop it ends.
    var l: ListOf(Shot, 8, .{ .layout = .rows, .warn = false }) = .{};
    try fill(&l, 8);
    var w: u32 = 0;
    for (l.mut()) |*e| if (e.id % 3 != 0) {
        l.mut()[w] = e.*;
        w += 1;
    };
    const stale = l.items();
    l.truncate(w);
    try expectIds(&l, &.{ 1, 2, 4, 5, 7 });
    try testing.expectEqual(@as(usize, 8), stale.len); // slices taken before still show the old length
}

test "list: truncate and clear bump the order guard (Debug builds panic a rows() walk across them)" {
    if (comptime @import("builtin").mode != .debug) return error.SkipZigTest;
    inline for (.{ .truncate, .clear }) |op| {
        var l: ListOf(Shot, 8, .{ .layout = .rows, .warn = false }) = .{};
        try fill(&l, 4);
        var it = l.rows();
        _ = it.next();
        try testing.expectEqual(it.edits, l.order_edits);
        if (op == .truncate) l.truncate(2) else l.clear();
        // The next `next()` would trip `assert(it.edits == it.t.order_edits)`.
        try testing.expect(it.edits != l.order_edits);
    }
}

test "list: orderedRemove and retain with runtime capacity" {
    const gpa = testing.allocator;
    var l: ListOf(Shot, .runtime, .{ .layout = .rows, .warn = false }) = .{};
    try l.start(gpa, 8);
    defer l.release(gpa);
    try fill(&l, 5);
    l.orderedRemove(1);
    _ = l.retain({}, Pred.odd);
    try expectIds(&l, &.{3});
}

test "list: items and mut view the live rows of the rows layout" {
    var l: ListOf(Shot, 8, .{ .layout = .rows, .warn = false }) = .{};
    try testing.expectEqual(@as(usize, 0), l.items().len);
    try fill(&l, 5);
    try testing.expectEqual(@as(usize, 5), l.items().len);
    for (l.mut()) |*e| e.life += 1;
    var sum: u32 = 0;
    for (l.items()) |e| sum += e.life;
    try testing.expectEqual(@as(u32, 0 + 2 + 4 + 6 + 8 + 5), sum);
    const cl: *const @TypeOf(l) = &l;
    try testing.expectEqual(@as(u32, 4), cl.items()[4].id);
    try testing.expect(l.items().ptr == l.mut().ptr);
    l.orderedRemove(0);
    try testing.expectEqual(@as(usize, 4), l.items().len);
    try testing.expectEqual(@as(u32, 1), l.items()[0].id);

    const gpa = testing.allocator;
    var r: ListOf(Shot, .runtime, .{ .layout = .rows, .warn = false }) = .{};
    try r.start(gpa, 4);
    defer r.release(gpa);
    _ = try r.push(.{ .id = 7 });
    try testing.expectEqual(@as(u32, 7), r.items()[0].id);
}

// --- union and packed rows ---------------------------------------------------------------------------------

const Burn = struct { ticks: u8 = 0, per: u16 = 0 };
const Fx = union(enum) { none, dmg: i32, burn: Burn };

const Cell = packed struct { a: u4 = 0, b: u12 = 0, flag: bool = false };

fn fx(i: u32) Fx {
    return switch (i % 3) {
        0 => .none,
        1 => .{ .dmg = -@as(i32, @intCast(i)) },
        else => .{ .burn = .{ .ticks = @intCast(i), .per = @intCast(i * 100) } },
    };
}

fn cell(i: u32) Cell {
    return .{ .a = @intCast(i % 16), .b = @intCast(i * 37 % 4096), .flag = i % 2 == 0 };
}

test "list: union rows push, read, iterate and remove" {
    var l: List(Fx, 8) = .{};
    comptime std.debug.assert(@TypeOf(l).layout == .rows); // the default columns option falls back to rows
    for (0..6) |i| _ = try l.push(fx(@intCast(i)));
    try testing.expectEqual(@as(u32, 6), l.len());
    try testing.expect(l.read(0).? == .none);
    try testing.expectEqual(@as(i32, -1), l.read(1).?.dmg);
    try testing.expectEqual(@as(u16, 500), l.get(5).?.burn.per);
    try testing.expect(l.get(6) == null);
    // get hands out a pointer to the whole row.
    l.get(1).?.* = .{ .dmg = 50 };
    try testing.expectEqual(@as(i32, 50), l.items()[1].dmg);
    var it = l.rows();
    var dmg: i32 = 0;
    while (it.next()) |e| switch (e.*) {
        .dmg => |d| dmg += d,
        else => {},
    };
    try testing.expectEqual(@as(i32, 50 - 4), dmg);
    // Edits through the iterator and through mut().
    var it2 = l.rows();
    while (it2.next()) |e| if (e.* == .none) {
        e.* = .{ .dmg = 1 };
    };
    for (l.mut()) |*e| switch (e.*) {
        .burn => |*b| b.ticks += 1,
        else => {},
    };
    try testing.expectEqual(@as(i32, 1), l.items()[0].dmg);
    try testing.expectEqual(@as(u8, 3), l.items()[2].burn.ticks);

    var rs: List(Fx, 8) = .{};
    for (0..6) |i| _ = try rs.push(fx(@intCast(i)));
    rs.swapRemove(1);
    try testing.expectEqual(@as(u32, 5), rs.len());
    try testing.expectEqual(@as(u8, 5), rs.read(1).?.burn.ticks);
    var ro: List(Fx, 8) = .{};
    for (0..6) |i| _ = try ro.push(fx(@intCast(i)));
    ro.orderedRemove(1);
    try testing.expectEqual(@as(u8, 2), ro.read(1).?.burn.ticks);
    try testing.expectEqual(@as(u8, 5), ro.read(4).?.burn.ticks);
    try testing.expectEqual(@as(u32, 2), ro.retain({}, struct {
        fn f(_: void, e: *Fx) bool {
            return e.* != .none;
        }
    }.f));
    try testing.expectEqual(@as(u32, 3), ro.len());

    // The removeCurrent iterator works on whole rows.
    var rc: List(Fx, 8) = .{};
    for (0..6) |i| _ = try rc.push(fx(@intCast(i)));
    var ic = rc.rows();
    while (ic.next()) |e| if (e.* == .none) ic.removeCurrent();
    try testing.expectEqual(@as(u32, 4), rc.len());
}

test "list: packed rows push, read, iterate and remove" {
    var l: ListOf(Cell, 8, .{ .layout = .columns, .warn = false }) = .{}; // columns is not possible: rows are whole
    comptime std.debug.assert(@TypeOf(l).layout == .rows);
    for (0..6) |i| _ = try l.push(cell(@intCast(i)));
    try testing.expectEqual(cell(3), l.read(3).?);
    const p = l.get(4).?; // *Cell
    try testing.expectEqual(@as(u4, 4), p.a);
    p.flag = false;
    try testing.expect(!l.read(4).?.flag);
    for (l.mut()) |*c| c.b +%= 1;
    try testing.expectEqual(@as(u12, 38), l.items()[1].b);
    var it = l.rows();
    var sum: u32 = 0;
    while (it.next()) |c| sum += c.a;
    try testing.expectEqual(@as(u32, 0 + 1 + 2 + 3 + 4 + 5), sum);

    l.orderedRemove(2);
    try testing.expectEqual(@as(u4, 3), l.read(2).?.a);
    l.swapRemove(0);
    try testing.expectEqual(@as(u4, 5), l.read(0).?.a);
    try testing.expectEqual(@as(u32, 4), l.len());
    try testing.expectEqual(@as(u32, 2), l.retain({}, struct {
        fn f(_: void, c: *Cell) bool {
            return c.a >= 4;
        }
    }.f));
    try testing.expectEqual(@as(u32, 2), l.len());
}

fn WorldOf(comptime L: type) type {
    return struct { rows: L = .{}, gold: u32 = 0 };
}

/// Whether some reported path ends in `tail`.
fn mentions(l: *const gk_world.schema.PathList, tail: []const u8) bool {
    var it = l.iterate();
    while (it.next()) |p| if (std.mem.endsWith(u8, p, tail)) return true;
    return false;
}

fn roundTrip(comptime L: type, comptime mk: anytype, n: u32) !void {
    const W = WorldOf(L);
    const gpa = testing.allocator;
    var a: W = .{ .gold = 9 };
    for (0..n) |i| _ = try a.rows.push(mk(@intCast(i)));
    const img = try snapshot.writeAlloc(gpa, &a, .{});
    defer gpa.free(img);
    var b: W = .{};
    var report: Report = .{};
    _ = try snapshot.restore(gpa, img, &b, &report);
    try testing.expect(report.isClean());
    try testing.expectEqual(gk_world.hash(&a), gk_world.hash(&b));
    try testing.expectEqual(n, b.rows.len());
    for (0..n) |i| try testing.expectEqual(mk(@intCast(i)), b.rows.read(@intCast(i)).?);
    try testing.expectEqual(@as(u32, 9), b.gold);
    // The hash tracks the rows.
    if (n > 0) {
        b.rows.orderedRemove(0);
        try testing.expect(gk_world.hash(&a) != gk_world.hash(&b));
    }
}

test "list: union and packed rows round trip through a snapshot" {
    try roundTrip(List(Fx, 16), fx, 10);
    try roundTrip(List(Fx, 16), fx, 0);
    try roundTrip(List(Cell, 16), cell, 10);
    try roundTrip(List(Cell, 16), cell, 0);
    try roundTrip(ListOf(Fx, .runtime, .{ .warn = false }), fx, 0);
}

test "list: runtime capacity union rows round trip with their capacity" {
    const gpa = testing.allocator;
    const W = WorldOf(ListOf(Fx, .runtime, .{ .warn = false }));
    var a: W = .{};
    defer gk_world.memory.releaseRuntime(gpa, &a);
    try a.rows.start(gpa, 12);
    for (0..7) |i| _ = try a.rows.push(fx(@intCast(i)));
    const img = try snapshot.writeAlloc(gpa, &a, .{});
    defer gpa.free(img);
    var b: W = .{};
    defer gk_world.memory.releaseRuntime(gpa, &b);
    var report: Report = .{};
    _ = try snapshot.restore(gpa, img, &b, &report);
    try testing.expectEqual(@as(u32, 12), b.rows.capacity());
    try testing.expectEqual(gk_world.hash(&a), gk_world.hash(&b));
}

const FxV1 = union(enum) { none, dmg: i32, burn: Burn };
const FxV2 = union(enum) { none, dmg: i32, burn: Burn, heal: u16 };
const FxV3 = union(enum) { none, dmg: i32, burn: struct { ticks: u8 = 0, per: u16 = 0, stacks: u8 = 1 } };

test "list: a union row gains a variant; a payload gains a field; a variant the World lacks fails" {
    const gpa = testing.allocator;
    const W1 = WorldOf(List(FxV1, 8));
    const W2 = WorldOf(List(FxV2, 8));
    const W3 = WorldOf(List(FxV3, 8));
    var a: W1 = .{};
    for (0..6) |i| _ = try a.rows.push(@as(FxV1, switch (i % 3) {
        0 => .none,
        1 => .{ .dmg = @intCast(i) },
        else => .{ .burn = .{ .ticks = @intCast(i), .per = 7 } },
    }));
    const img = try snapshot.writeAlloc(gpa, &a, .{});
    defer gpa.free(img);

    var b: W2 = .{};
    var report: Report = .{};
    _ = try snapshot.restore(gpa, img, &b, &report);
    try testing.expect(mentions(&report.converted, ".FxV2"));
    try testing.expectEqual(@as(u32, 6), b.rows.len());
    try testing.expect(b.rows.read(0).? == .none);
    try testing.expectEqual(@as(i32, 4), b.rows.read(4).?.dmg);
    try testing.expectEqual(@as(u8, 5), b.rows.read(5).?.burn.ticks);

    // The new variant is written and read back by the new World.
    _ = try b.rows.push(.{ .heal = 12 });
    const img2 = try snapshot.writeAlloc(gpa, &b, .{});
    defer gpa.free(img2);
    var c: W2 = .{};
    var report2: Report = .{};
    _ = try snapshot.restore(gpa, img2, &c, &report2);
    try testing.expect(report2.isClean());
    try testing.expectEqual(@as(u16, 12), c.rows.read(6).?.heal);

    // Back to a World without `heal`: the row with it cannot be converted.
    var d: W1 = .{};
    var report3: Report = .{};
    try testing.expectError(error.UnknownVariant, snapshot.restore(gpa, img2, &d, &report3));

    // A payload gains a field: defaults fill it.
    var e: W3 = .{};
    var report4: Report = .{};
    _ = try snapshot.restore(gpa, img, &e, &report4);
    try testing.expectEqual(@as(u8, 5), e.rows.read(5).?.burn.ticks);
    try testing.expectEqual(@as(u8, 1), e.rows.read(5).?.burn.stacks);
    try testing.expect(mentions(&report4.added, ".burn.stacks"));
}

const CellV1 = Cell;
const CellV2 = packed struct { a: u4 = 0, b: u12 = 0, flag: bool = false, extra: u8 = 7 };
const CellV3 = packed struct { a: u4 = 0, b: u16 = 0, flag: bool = false }; // b widened

test "list: a packed row gains a field, widens one, or drops one" {
    const gpa = testing.allocator;
    const W1 = WorldOf(List(CellV1, 8));
    const W2 = WorldOf(List(CellV2, 8));
    const W3 = WorldOf(List(CellV3, 8));
    var a: W1 = .{};
    for (0..5) |i| _ = try a.rows.push(cell(@intCast(i)));
    const img = try snapshot.writeAlloc(gpa, &a, .{});
    defer gpa.free(img);

    var b: W2 = .{};
    var report: Report = .{};
    _ = try snapshot.restore(gpa, img, &b, &report);
    try testing.expect(mentions(&report.added, ".CellV2.extra"));
    try testing.expectEqual(@as(u32, 5), b.rows.len());
    for (0..5) |i| {
        const c = b.rows.read(@intCast(i)).?;
        try testing.expectEqual(cell(@intCast(i)).b, c.b);
        try testing.expectEqual(cell(@intCast(i)).flag, c.flag);
        try testing.expectEqual(@as(u8, 7), c.extra);
    }

    var c3: W3 = .{};
    var report2: Report = .{};
    _ = try snapshot.restore(gpa, img, &c3, &report2);
    try testing.expectEqual(@as(u16, 37 * 3 % 4096), c3.rows.read(3).?.b);

    // Dropping the new field again: the image's `extra` is skipped.
    const img2 = try snapshot.writeAlloc(gpa, &b, .{});
    defer gpa.free(img2);
    var back: W1 = .{};
    var report3: Report = .{};
    _ = try snapshot.restore(gpa, img2, &back, &report3);
    try testing.expect(mentions(&report3.dropped, ".extra"));
    try testing.expectEqual(gk_world.hash(&a), gk_world.hash(&back));
}

test "list: world signature names union and packed rows" {
    const sig = comptime gk_world.registry.signature(WorldOf(List(FxV1, 4)));
    try testing.expect(std.mem.indexOf(u8, sig, "list" ++ comptime gk_world.registry.signature(FxV1)) != null);
    const sigp = comptime gk_world.registry.signature(WorldOf(List(CellV1, 4)));
    try testing.expect(std.mem.indexOf(u8, sigp, "list{a:u4;b:u12;flag:bool}") != null);
}

test "list: paths work over union rows: get, set, check, list, find, spawn, despawn" {
    // Paths over packed rows wait for the packed-struct path fix (GKIT-47).
    const PW = struct { fx: List(Fx, 4) = .{} };
    const path = gk_world.path;
    var w: PW = .{};
    _ = try w.fx.push(.{ .dmg = 3 });
    _ = try w.fx.push(.{ .burn = .{ .ticks = 2 } });
    var buf: [512]u8 = undefined;
    var d: path.Diag = .{};
    var out: std.Io.Writer = .fixed(&buf);
    try path.get(&w, "fx#0", &out, &d);
    try testing.expect(out.buffered().len > 0);
    out = .fixed(&buf);
    try path.get(&w, "fx#0.dmg", &out, &d);
    try testing.expectEqualStrings("3", out.buffered());

    try path.set(&w, "fx#0.dmg", "7", &d);
    try testing.expectEqual(@as(i32, 7), w.fx.read(0).?.dmg);
    try testing.expect(try path.check(&w, "fx#0.dmg", .eq, .{ .int = 7 }, &d));
    try testing.expect(!try path.check(&w, "fx#1.burn.ticks", .eq, .{ .int = 3 }, &d));

    var entries: [8]path.Entry = undefined;
    const listing = try path.list(&w, "fx", 0, &entries, &d);
    try testing.expectEqual(@as(u32, 2), listing.total);
    try testing.expectEqual(@as(u32, 1), (try path.list(&w, "", 0, &entries, &d)).total);

    out = .fixed(&buf);
    try path.find(&w, "fx", "dmg == 7", &out, &d);
    try testing.expect(std.mem.indexOf(u8, out.buffered(), "fx#0") != null);

    // spawn starts from the first variant.
    out = .fixed(&buf);
    try path.spawnValue(&w, "fx", null, &out, &d);
    try testing.expectEqual(@as(u32, 3), w.fx.len());
    try testing.expect(w.fx.read(2).? == .none);

    try path.despawn(&w, "fx#0", &d);
    try testing.expectEqual(@as(u32, 2), w.fx.len());
}

test "list: signatures with a damaged list row are BadImage" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Parser = gk_world.schema.Parser;
    const good = "listunion(enum(u8){a=0,b=1}){a:void;b:u8}";
    _ = try Parser.parse(arena.allocator(), good);
    _ = try Parser.parse(arena.allocator(), "list{a:u8}");
    for ([_][]const u8{
        "listunion{a:u8}", // no tag
        "listunion(enum(u8){a=0}){a:void", // unclosed
        "listunion(u8){a:u8}", // tag is not an enum
        "list?u8", // a row is a struct or union
        "list[2]u8",
        "listu8",
        "list",
        "tableunion(enum(u8){a=0}){a:void}", // a table row is a struct
        "table?u8",
        "listunion(enum(u8){a=0}){b:void}", // a variant with no tag value
    }) |bad| try testing.expectError(error.BadImage, Parser.parse(arena.allocator(), bad));
}
