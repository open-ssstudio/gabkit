//! `gk_world.diff` and `memory.copyWhole`.

const std = @import("std");
const testing = std.testing;
const gk_world = @import("root.zig");
const FixedString = @import("gk_collections").FixedString;

const diff = gk_world.diff;
const Difference = gk_world.Difference;
const memory = gk_world.memory;
const snapshot = gk_world.snapshot;
const registry = gk_world.registry;
const Table = gk_world.Table;
const TableOf = gk_world.TableOf;
const ListOf = gk_world.ListOf;

const max = gk_world.max_differences;

const Inner = struct { f: f32 = 0, n: u8 = 0 };
const Flags = packed struct(u8) { burning: bool = false, dead: bool = false, _pad: u6 = 0 };
const Kind = enum(u8) { cat, dog, rat };
const Open = enum(u8) { a, b, _ };
const Shot = struct { x: f32 = 0, y: f32 = 0 };
const Mode = union(enum) { idle, chase: u32, shoot: Shot };
/// Extern: a byte of padding after `a` that the hash never reads.
const Pad = extern struct { a: u8 = 0, b: u32 = 0 };
const Unit = struct { hp: u32 = 0, pos: Shot = .{}, note: ?u8 = null };
const TU = Table(Unit, 16);

const Plain = struct {
    gold: u32 = 0,
    ratio: f32 = 0,
    kind: Kind = .cat,
    open: Open = .a,
    flag: bool = false,
    flags: Flags = .{},
    title: FixedString(12) = .{},
    arr: [3]Inner = @splat(.{}),
    vec: @Vector(2, f32) = @splat(0),
    opt: ?u32 = null,
    optst: ?Inner = null,
    mode: Mode = .idle,
    pad: Pad = .{},
    target: TU.Id = .{},
    grid: [2][2]u16 = @splat(@splat(0)),
};

fn expectOne(got: []const Difference, path: []const u8, a: []const u8, b: []const u8) !void {
    try testing.expectEqual(@as(usize, 1), got.len);
    try expectAt(got, 0, path, a, b);
}

fn expectAt(got: []const Difference, i: usize, path: []const u8, a: []const u8, b: []const u8) !void {
    try testing.expect(i < got.len);
    try testing.expectEqualStrings(path, got[i].path.slice());
    try testing.expectEqualStrings(a, got[i].a.slice());
    try testing.expectEqualStrings(b, got[i].b.slice());
}

test "diff: equal Worlds give nothing; every leaf kind names its path and values" {
    var a: Plain = .{};
    var b: Plain = .{};
    var out: [max]Difference = undefined;
    try testing.expectEqual(@as(usize, 0), diff(&a, &b, &.{}, &out).len);

    b.gold = 5;
    try expectOne(diff(&a, &b, &.{}, &out), "gold", "0", "5");
    b = a;
    b.ratio = 4.25;
    try expectOne(diff(&a, &b, &.{}, &out), "ratio", "0", "4.25");
    b = a;
    b.kind = .rat;
    try expectOne(diff(&a, &b, &.{}, &out), "kind", "cat", "rat");
    b = a;
    b.open = @enumFromInt(7); // a value no variant names
    try expectOne(diff(&a, &b, &.{}, &out), "open", "a", "7");
    b = a;
    b.flag = true;
    try expectOne(diff(&a, &b, &.{}, &out), "flag", "false", "true");
    b = a;
    b.flags.dead = true;
    try expectOne(diff(&a, &b, &.{}, &out), "flags.dead", "false", "true");
    b = a;
    try b.title.set("Rex");
    try expectOne(diff(&a, &b, &.{}, &out), "title", "", "Rex");
    b = a;
    b.arr[2].n = 9;
    try expectOne(diff(&a, &b, &.{}, &out), "arr[2].n", "0", "9");
    b = a;
    b.vec = .{ 0, 1.5 };
    try expectOne(diff(&a, &b, &.{}, &out), "vec[1]", "0", "1.5");
    b = a;
    b.grid[1][0] = 3;
    try expectOne(diff(&a, &b, &.{}, &out), "grid[1][0]", "0", "3");
    b = a;
    b.target = .{ .index = 3, .generation = 1 };
    try expectOne(diff(&a, &b, &.{}, &out), "target", "none", "3@1");
}

test "diff: optionals and unions" {
    var a: Plain = .{};
    var b: Plain = .{};
    var out: [max]Difference = undefined;
    b.opt = 5;
    try expectOne(diff(&a, &b, &.{}, &out), "opt", "null", "present");
    try expectOne(diff(&b, &a, &.{}, &out), "opt", "present", "null");
    a.opt = 4;
    try expectOne(diff(&a, &b, &.{}, &out), "opt", "4", "5");
    a.opt = null;
    b.opt = null;
    a.optst = .{ .f = 1, .n = 2 };
    b.optst = .{ .f = 1, .n = 3 };
    try expectOne(diff(&a, &b, &.{}, &out), "optst.n", "2", "3");

    b = a;
    b.mode = .{ .chase = 3 };
    try expectOne(diff(&a, &b, &.{}, &out), "mode", "idle", "chase");
    a.mode = .{ .chase = 2 };
    try expectOne(diff(&a, &b, &.{}, &out), "mode.chase", "2", "3");
    a.mode = .{ .shoot = .{ .x = 1, .y = 2 } };
    b.mode = .{ .shoot = .{ .x = 1, .y = 5 } };
    try expectOne(diff(&a, &b, &.{}, &out), "mode.shoot.y", "2", "5");
}

test "diff: output is in field order and bounded by out.len" {
    var a: Plain = .{};
    var b: Plain = .{};
    b.gold = 1;
    b.kind = .dog;
    b.arr[0].n = 1;
    b.arr[1].n = 1;
    b.arr[2].n = 1;
    b.opt = 1;
    var out: [max]Difference = undefined;
    const all = diff(&a, &b, &.{}, &out);
    try testing.expectEqual(@as(usize, 6), all.len);
    try expectAt(all, 0, "gold", "0", "1");
    try expectAt(all, 1, "kind", "cat", "dog");
    try expectAt(all, 2, "arr[0].n", "0", "1");
    try expectAt(all, 5, "opt", "null", "present");
    var small: [4]Difference = undefined;
    const cut = diff(&a, &b, &.{}, &small);
    try testing.expectEqual(@as(usize, 4), cut.len);
    try expectAt(cut, 3, "arr[1].n", "0", "1");
    try testing.expectEqual(@as(usize, 0), diff(&a, &b, &.{}, small[0..0]).len);

    // More differences than `max`: exactly `max`.
    const Many = struct { v: [100]u32 = @splat(0) };
    var ma: Many = .{};
    var mb: Many = .{};
    for (&mb.v) |*x| x.* = 1;
    try testing.expectEqual(@as(usize, max), diff(&ma, &mb, &.{}, &out).len);
    ma.v[0] = 9;
    try testing.expectEqualStrings("v[0]", diff(&ma, &mb, &.{}, &out)[0].path.slice());
}

test "diff: padding is not compared, floats compare by bits like the hash, long values and paths are cut" {
    var a: Plain = .{};
    var b: Plain = .{};
    var out: [max]Difference = undefined;
    std.mem.asBytes(&b.pad)[1] = 0xAB; // the byte after `a`
    std.mem.asBytes(&b.arr[1])[5] = 0xCD; // padding of the auto-layout Inner (f32, u8)
    try testing.expectEqual(snapshot.hash(&a), snapshot.hash(&b));
    try testing.expectEqual(@as(usize, 0), diff(&a, &b, &.{}, &out).len);

    b.ratio = -0.0;
    try testing.expect(snapshot.hash(&a) != snapshot.hash(&b));
    try expectOne(diff(&a, &b, &.{}, &out), "ratio", "0", "-0");

    const Long = struct { t: FixedString(60) = .{}, deep: struct { deeper: struct { deepest: struct { x: u8 = 0 } = .{} } = .{} } = .{} };
    var la: Long = .{};
    var lb: Long = .{};
    const as: [60]u8 = @splat('a');
    const bs: [60]u8 = @splat('b');
    try la.t.set(&as);
    try lb.t.set(&bs);
    const cut = diff(&la, &lb, &.{}, &out);
    try testing.expectEqual(@as(usize, 1), cut.len);
    try testing.expectEqual(@as(usize, 48), cut[0].a.slice().len);
    try testing.expectEqualStrings(bs[0..48], cut[0].b.slice());
}

test "diff: skip paths match on segment boundaries, in the report's and the index-stripped spelling" {
    var a: Plain = .{};
    var b: Plain = .{};
    b.gold = 1;
    b.arr[1].n = 4;
    b.mode = .{ .chase = 1 };
    b.opt = 2;
    var out: [max]Difference = undefined;
    const W = comptime registry.shortName(@typeName(Plain));
    try testing.expectEqual(@as(usize, 4), diff(&a, &b, &.{}, &out).len);
    try testing.expectEqual(@as(usize, 3), diff(&a, &b, &.{"gold"}, &out).len);
    try testing.expectEqual(@as(usize, 4), diff(&a, &b, &.{"gol"}, &out).len); // not a segment
    try testing.expectEqual(@as(usize, 4), diff(&a, &b, &.{"golds"}, &out).len);
    try testing.expectEqual(@as(usize, 3), diff(&a, &b, &.{W ++ ".gold"}, &out).len); // the report's spelling
    try testing.expectEqual(@as(usize, 3), diff(&a, &b, &.{"arr"}, &out).len);
    try testing.expectEqual(@as(usize, 3), diff(&a, &b, &.{"arr.n"}, &out).len); // that field of every element
    try testing.expectEqual(@as(usize, 3), diff(&a, &b, &.{W ++ ".arr[].n"}, &out).len);
    try testing.expectEqual(@as(usize, 3), diff(&a, &b, &.{"arr[1].n"}, &out).len);
    try testing.expectEqual(@as(usize, 4), diff(&a, &b, &.{"arr[0]"}, &out).len);
    try testing.expectEqual(@as(usize, 4), diff(&a, &b, &.{"arr.f"}, &out).len);
    try testing.expectEqual(@as(usize, 3), diff(&a, &b, &.{"mode"}, &out).len); // the tag difference
    try testing.expectEqual(@as(usize, 3), diff(&a, &b, &.{"opt"}, &out).len);
    try testing.expectEqual(@as(usize, 1), diff(&a, &b, &.{ "gold", "arr", "mode" }, &out).len);
    try testing.expectEqual(@as(usize, 0), diff(&a, &b, &.{W}, &out).len); // the whole World
    try testing.expectEqual(@as(usize, 4), diff(&a, &b, &.{""}, &out).len);

    // An optional's payload, in the report's spelling.
    a.optst = .{};
    b.optst = .{ .n = 1 };
    try testing.expectEqual(@as(usize, 5), diff(&a, &b, &.{}, &out).len);
    try testing.expectEqual(@as(usize, 4), diff(&a, &b, &.{W ++ ".optst.?.n"}, &out).len);
    try testing.expectEqual(@as(usize, 4), diff(&a, &b, &.{"optst.n"}, &out).len);
}

const unit_a: Unit = .{ .hp = 10, .pos = .{ .x = 1, .y = 2 } };

fn fillTable(w: anytype, gpa: std.mem.Allocator, cap: u32, ids: anytype) !void {
    if (@TypeOf(w.t).runtime_capacity) try w.t.start(gpa, cap);
    for (ids, 0..) |*id, i| {
        var u = unit_a;
        u.hp = @intCast(i * 10);
        u.pos.x = @floatFromInt(i);
        id.* = try w.t.add(u);
    }
}

fn tableCase(comptime Tbl: type) !void {
    const gpa = testing.allocator;
    const W = struct { t: Tbl = .{} };
    const WN = comptime registry.shortName(@typeName(W));
    const RN = comptime registry.shortName(@typeName(Unit));
    var out: [max]Difference = undefined;
    var ids: [6]Tbl.Id = undefined;
    var a: W = .{};
    defer memory.releaseRuntime(gpa, &a);
    var b: W = .{};
    defer memory.releaseRuntime(gpa, &b);
    var ids_b: [6]Tbl.Id = undefined;
    // The capacities differ on purpose: neither the hash nor the diff reads them.
    try fillTable(&a, gpa, 16, &ids);
    try fillTable(&b, gpa, 32, &ids_b);
    try testing.expectEqual(snapshot.hash(&a), snapshot.hash(&b));
    try testing.expectEqual(@as(usize, 0), diff(&a, &b, &.{}, &out).len);

    // A field of one row.
    b.t.get(ids_b[2]).?.pos.x = 7.5;
    try expectOne(diff(&a, &b, &.{}, &out), "t#2.pos.x", "2", "7.5");
    try expectOne(diff(&b, &a, &.{}, &out), "t#2.pos.x", "7.5", "2");
    // The skip spellings.
    for ([_][]const u8{ "t", "t.pos", "t.pos.x", "t#2", "t#2.pos", "t#2.pos.x", WN ++ ".t", WN ++ ".t." ++ RN ++ ".pos", WN ++ ".t." ++ RN ++ ".pos.x" }) |s| {
        try testing.expectEqual(@as(usize, 0), diff(&a, &b, &.{s}, &out).len);
    }
    for ([_][]const u8{ "t.pos.y", "t.po", "t#3", "tt", "t.hp", "t#2.pos.y", WN ++ ".t." ++ RN ++ ".hp", WN ++ ".t.pos.x" }) |s| {
        try testing.expectEqual(@as(usize, 1), diff(&a, &b, &.{s}, &out).len);
    }
    // Bounded: every row differs.
    for (ids_b, 0..) |id, i| b.t.get(id).?.hp.* = @intCast(i + 1000);
    try testing.expectEqual(@as(usize, 6), diff(&a, &b, &.{"t.pos"}, &out).len);
    var small: [4]Difference = undefined;
    const cut = diff(&a, &b, &.{"t.pos"}, &small);
    try testing.expectEqual(@as(usize, 4), cut.len);
    try expectAt(cut, 3, "t#3.hp", "30", "1003");
    for (ids_b, 0..) |id, i| b.t.get(id).?.hp.* = @intCast(i * 10);
    b.t.get(ids_b[2]).?.pos.x = 2;
    try testing.expectEqual(@as(usize, 0), diff(&a, &b, &.{}, &out).len);

    // A row live in one World and free in the other, and the free lists that part with it.
    try testing.expect(b.t.remove(ids_b[4]));
    const gone = diff(&a, &b, &.{}, &out);
    try testing.expectEqual(@as(usize, 2), gone.len);
    try expectAt(gone, 0, "t#4", "live", "free");
    try expectAt(gone, 1, "t.free", "end", "#4");
    try testing.expectEqual(@as(usize, 1), diff(&a, &b, &.{"t.free"}, &out).len);
    try testing.expectEqual(@as(usize, 1), diff(&a, &b, &.{"t#4"}, &out).len); // the free list still parts
    // Removed and added back in `b`: the same row in slot 4 at the next generation.
    var u = unit_a;
    u.hp = 40;
    u.pos.x = 4;
    _ = try b.t.add(u);
    try expectOne(diff(&a, &b, &.{}, &out), "t#4.gen", "1", "2");
    try testing.expectEqual(@as(usize, 0), diff(&a, &b, &.{"t#4.gen"}, &out).len);
    try testing.expectEqual(@as(usize, 0), diff(&a, &b, &.{"t"}, &out).len);

    // Two slots whose free order differs.
    var c: W = .{};
    defer memory.releaseRuntime(gpa, &c);
    var d: W = .{};
    defer memory.releaseRuntime(gpa, &d);
    var ids_c: [6]Tbl.Id = undefined;
    var ids_d: [6]Tbl.Id = undefined;
    try fillTable(&c, gpa, 8, &ids_c);
    try fillTable(&d, gpa, 8, &ids_d);
    _ = c.t.remove(ids_c[1]);
    _ = c.t.remove(ids_c[2]);
    _ = d.t.remove(ids_d[2]);
    _ = d.t.remove(ids_d[1]);
    try testing.expect(snapshot.hash(&c) != snapshot.hash(&d));
    try expectOne(diff(&c, &d, &.{}, &out), "t.free", "#2", "#1");

    // One more used slot: the length, then the slot.
    var e: W = .{};
    defer memory.releaseRuntime(gpa, &e);
    var ids_e: [6]Tbl.Id = undefined;
    try fillTable(&e, gpa, 16, &ids_e);
    _ = try e.t.add(u);
    const longer = diff(&e, &a, &.{}, &out);
    try testing.expectEqual(@as(usize, 2), longer.len);
    try expectAt(longer, 0, "t.len", "7", "6");
    try expectAt(longer, 1, "t#6", "live", "free");
    try testing.expectEqual(@as(usize, 1), diff(&e, &a, &.{"t#6"}, &out).len);
    try testing.expectEqual(@as(usize, 1), diff(&e, &a, &.{"t.len"}, &out).len);
}

test "diff: tables of every layout and capacity kind" {
    try tableCase(TableOf(Unit, 16, .{ .warn = false, .layout = .columns }));
    try tableCase(TableOf(Unit, 16, .{ .warn = false, .layout = .rows }));
    try tableCase(TableOf(Unit, .runtime, .{ .warn = false, .layout = .columns }));
    try tableCase(TableOf(Unit, .runtime, .{ .warn = false, .layout = .rows }));
}

test "diff: a table with more than 64 slots reads every alive word" {
    const gpa = testing.allocator;
    const T = TableOf(Unit, .runtime, .{ .warn = false });
    const W = struct { t: T = .{} };
    var a: W = .{};
    defer memory.releaseRuntime(gpa, &a);
    var b: W = .{};
    defer memory.releaseRuntime(gpa, &b);
    try a.t.start(gpa, 300);
    try b.t.start(gpa, 300);
    var ids: [200]T.Id = undefined;
    for (&ids, 0..) |*id, i| {
        id.* = try a.t.add(.{ .hp = @intCast(i) });
        _ = try b.t.add(.{ .hp = @intCast(i) });
    }
    var out: [max]Difference = undefined;
    try testing.expectEqual(@as(usize, 0), diff(&a, &b, &.{}, &out).len);
    b.t.get(ids[130]).?.hp.* = 1;
    b.t.get(ids[199]).?.hp.* = 1;
    _ = b.t.remove(ids[64]);
    const got = diff(&a, &b, &.{}, &out);
    try testing.expectEqual(@as(usize, 4), got.len);
    try expectAt(got, 0, "t#64", "live", "free");
    try expectAt(got, 1, "t#130.hp", "130", "1");
    try expectAt(got, 2, "t#199.hp", "199", "1");
    try expectAt(got, 3, "t.free", "end", "#64");
}

fn listCase(comptime L: type) !void {
    const gpa = testing.allocator;
    const W = struct { l: L = .{} };
    const WN = comptime registry.shortName(@typeName(W));
    const RN = comptime registry.shortName(@typeName(Unit));
    var out: [max]Difference = undefined;
    var a: W = .{};
    defer memory.releaseRuntime(gpa, &a);
    var b: W = .{};
    defer memory.releaseRuntime(gpa, &b);
    if (L.runtime_capacity) {
        try a.l.start(gpa, 16);
        try b.l.start(gpa, 32);
    }
    for (0..6) |i| {
        var u = unit_a;
        u.hp = @intCast(i * 10);
        _ = try a.l.push(u);
        _ = try b.l.push(u);
    }
    try testing.expectEqual(snapshot.hash(&a), snapshot.hash(&b));
    try testing.expectEqual(@as(usize, 0), diff(&a, &b, &.{}, &out).len);
    b.l.get(3).?.pos.y = 9;
    try expectOne(diff(&a, &b, &.{}, &out), "l#3.pos.y", "2", "9");
    for ([_][]const u8{ "l", "l.pos", "l#3", "l.pos.y", WN ++ ".l." ++ RN ++ ".pos.y" }) |s| {
        try testing.expectEqual(@as(usize, 0), diff(&a, &b, &.{s}, &out).len);
    }
    try testing.expectEqual(@as(usize, 1), diff(&a, &b, &.{"l.pos.x"}, &out).len);
    b.l.get(3).?.pos.y = 2;
    b.l.get(5).?.note.* = 3;
    try expectOne(diff(&a, &b, &.{}, &out), "l#5.note", "null", "present");
    b.l.get(5).?.note.* = null;
    // A shorter list reports its length; the rows both hold are compared.
    b.l.get(1).?.hp.* = 5;
    b.l.truncate(4);
    const got = diff(&a, &b, &.{}, &out);
    try testing.expectEqual(@as(usize, 2), got.len);
    try expectAt(got, 0, "l.len", "6", "4");
    try expectAt(got, 1, "l#1.hp", "10", "5");
}

test "diff: lists of every layout and capacity kind" {
    try listCase(ListOf(Unit, 16, .{ .warn = false, .layout = .columns }));
    try listCase(ListOf(Unit, 16, .{ .warn = false, .layout = .rows }));
    try listCase(ListOf(Unit, .runtime, .{ .warn = false, .layout = .columns }));
    try listCase(ListOf(Unit, .runtime, .{ .warn = false, .layout = .rows }));
}

test "diff: list rows that are a union or a packed struct" {
    const W = struct { modes: ListOf(Mode, 8, .{ .warn = false }) = .{}, flags: ListOf(Flags, 8, .{ .warn = false }) = .{} };
    var a: W = .{};
    var b: W = .{};
    for ([_]Mode{ .idle, .{ .chase = 1 }, .{ .shoot = .{ .x = 1 } } }) |m| {
        _ = try a.modes.push(m);
        _ = try b.modes.push(m);
    }
    for (0..3) |_| {
        _ = try a.flags.push(.{});
        _ = try b.flags.push(.{});
    }
    var out: [max]Difference = undefined;
    try testing.expectEqual(@as(usize, 0), diff(&a, &b, &.{}, &out).len);
    b.modes.get(1).?.* = .{ .chase = 2 };
    try expectOne(diff(&a, &b, &.{}, &out), "modes#1.chase", "1", "2");
    b.modes.get(0).?.* = .{ .chase = 2 };
    const tags = diff(&a, &b, &.{}, &out);
    try testing.expectEqual(@as(usize, 2), tags.len);
    try expectAt(tags, 0, "modes#0", "idle", "chase");
    b.modes.get(0).?.* = .idle;
    b.modes.get(1).?.* = .{ .chase = 1 };
    b.flags.get(2).?.burning = true;
    try expectOne(diff(&a, &b, &.{}, &out), "flags#2.burning", "false", "true");
}

const Row = struct { v: u32 = 0 };
const Tab = TableOf(Row, .runtime, .{ .warn = false });
const Lst = ListOf(Row, .runtime, .{ .warn = false });
const Fight = struct { wave: u32 = 0, bullets: Lst = .{} };
const Phase = union(enum) { idle: void, fight: Fight };
const Nest = struct { battle: ?Fight = null, slots: [2]Fight = .{ .{}, .{} }, phase: Phase = .idle, tab: Tab = .{} };

fn nestStart(w: *Nest, gpa: std.mem.Allocator, cap: u32) !void {
    for (&w.slots) |*s| try s.bullets.start(gpa, cap);
    try w.tab.start(gpa, cap);
}

test "diff: containers nested in arrays, optionals and unions" {
    const gpa = testing.allocator;
    var a: Nest = .{};
    defer memory.releaseRuntime(gpa, &a);
    var b: Nest = .{};
    defer memory.releaseRuntime(gpa, &b);
    try nestStart(&a, gpa, 4);
    try nestStart(&b, gpa, 8);
    var out: [max]Difference = undefined;
    try testing.expectEqual(@as(usize, 0), diff(&a, &b, &.{}, &out).len);

    _ = try b.slots[1].bullets.push(.{ .v = 1 });
    try expectOne(diff(&a, &b, &.{}, &out), "slots[1].bullets.len", "0", "1");
    _ = try a.slots[1].bullets.push(.{ .v = 2 });
    try expectOne(diff(&a, &b, &.{}, &out), "slots[1].bullets#0.v", "2", "1");
    const N = comptime registry.shortName(@typeName(Nest));
    const R = comptime registry.shortName(@typeName(Row));
    for ([_][]const u8{ "slots", "slots.bullets", "slots.bullets.v", N ++ ".slots[].bullets", N ++ ".slots[].bullets." ++ R ++ ".v", "slots[1]", "slots[1].bullets#0" }) |s| {
        try testing.expectEqual(@as(usize, 0), diff(&a, &b, &.{s}, &out).len);
    }
    try testing.expectEqual(@as(usize, 1), diff(&a, &b, &.{"slots[0]"}, &out).len);
    _ = a.slots[1].bullets.clear();
    _ = b.slots[1].bullets.clear();

    // An optional holding a container: null against present, then the payload.
    b.battle = .{ .wave = 3 };
    try b.battle.?.bullets.start(gpa, 4);
    try expectOne(diff(&a, &b, &.{}, &out), "battle", "null", "present");
    a.battle = .{ .wave = 2 };
    try a.battle.?.bullets.start(gpa, 4);
    try expectOne(diff(&a, &b, &.{}, &out), "battle.wave", "2", "3");
    _ = try a.battle.?.bullets.push(.{ .v = 8 });
    const got = diff(&a, &b, &.{}, &out);
    try testing.expectEqual(@as(usize, 2), got.len);
    try expectAt(got, 1, "battle.bullets.len", "1", "0");
    try testing.expectEqual(@as(usize, 1), diff(&a, &b, &.{N ++ ".battle.?.bullets"}, &out).len);
    try testing.expectEqual(@as(usize, 1), diff(&a, &b, &.{"battle.bullets"}, &out).len);

    // A union: the tag, then the payload.
    b.phase = .{ .fight = .{ .wave = 1 } };
    try b.phase.fight.bullets.start(gpa, 2);
    try expectOne(diff(&a, &b, &.{"battle"}, &out), "phase", "idle", "fight");
    a.phase = .{ .fight = .{ .wave = 5 } };
    try a.phase.fight.bullets.start(gpa, 2);
    try expectOne(diff(&a, &b, &.{"battle"}, &out), "phase.fight.wave", "5", "1");
    _ = try b.tab.add(.{ .v = 1 });
    try testing.expectEqual(@as(usize, 5), diff(&a, &b, &.{}, &out).len);
}

// -- copyWhole ---------------------------------------------------------------------------------------------------

const Held = struct { l: Lst = .{}, n: u32 = 0 };
const Stage = union(enum) { idle: void, fight: Held };
const CW = struct {
    gold: u32 = 0,
    tab: Tab = .{},
    lst: Lst = .{},
    fixed: gk_world.List(Row, 4) = .{},
    maybe: ?Held = null,
    stage: Stage = .idle,
};

fn cwSource(gpa: std.mem.Allocator) !CW {
    var src: CW = .{ .gold = 7 };
    errdefer memory.releaseRuntime(gpa, &src);
    try src.tab.start(gpa, 8);
    try src.lst.start(gpa, 4);
    const id = try src.tab.add(.{ .v = 1 });
    _ = try src.tab.add(.{ .v = 2 });
    _ = src.tab.remove(id);
    _ = try src.lst.push(.{ .v = 3 });
    _ = try src.fixed.push(.{ .v = 4 });
    src.maybe = .{ .n = 5 };
    try src.maybe.?.l.start(gpa, 3);
    _ = try src.maybe.?.l.push(.{ .v = 6 });
    src.stage = .{ .fight = .{ .n = 1 } };
    try src.stage.fight.l.start(gpa, 2);
    return src;
}

fn cwDest(gpa: std.mem.Allocator) !CW {
    var dst: CW = .{ .gold = 1 };
    errdefer memory.releaseRuntime(gpa, &dst);
    try dst.tab.start(gpa, 4);
    try dst.lst.start(gpa, 16);
    _ = try dst.tab.add(.{ .v = 9 });
    _ = try dst.lst.push(.{ .v = 9 });
    _ = try dst.lst.push(.{ .v = 9 });
    return dst;
}

const Caps = struct { tab: u32, lst: u32, maybe: bool, stage: bool };

fn caps(w: *const CW) Caps {
    return .{ .tab = w.tab.capacity(), .lst = w.lst.capacity(), .maybe = w.maybe != null, .stage = w.stage == .fight };
}

test "memory.copyWhole: under a failing allocator the target is unchanged; on success it equals the source" {
    const gpa = testing.allocator;
    var src = try cwSource(gpa);
    defer memory.releaseRuntime(gpa, &src);
    var failures: usize = 0;
    var i: usize = 0;
    while (true) : (i += 1) {
        var dst = try cwDest(gpa);
        defer memory.releaseRuntime(gpa, &dst);
        const before = snapshot.hash(&dst);
        const before_caps = caps(&dst);
        const tab_ptr = dst.tab.store.data.v.ptr;
        var fa = testing.FailingAllocator.init(gpa, .{ .fail_index = i });
        memory.copyWhole(fa.allocator(), &dst, &src) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            failures += 1;
            try testing.expectEqual(before, snapshot.hash(&dst));
            try testing.expectEqual(before_caps, caps(&dst));
            try testing.expect(tab_ptr == dst.tab.store.data.v.ptr);
            var out: [max]Difference = undefined;
            try testing.expect(diff(&dst, &src, &.{}, &out).len > 0);
            continue;
        };
        try testing.expectEqual(snapshot.hash(&src), snapshot.hash(&dst));
        try testing.expectEqual(caps(&src), caps(&dst));
        var out: [max]Difference = undefined;
        try testing.expectEqual(@as(usize, 0), diff(&dst, &src, &.{}, &out).len);
        // An independent copy.
        try testing.expect(dst.tab.store.data.v.ptr != src.tab.store.data.v.ptr);
        try testing.expect(dst.maybe.?.l.store.data.v.ptr != src.maybe.?.l.store.data.v.ptr);
        break;
    }
    try testing.expect(failures >= 5); // the scratch World, then each container
}

test "memory.copyWhole: no allocation when no capacity, presence or tag differs" {
    const gpa = testing.allocator;
    var src = try cwSource(gpa);
    defer memory.releaseRuntime(gpa, &src);
    var dst: CW = .{};
    defer memory.releaseRuntime(gpa, &dst);
    try memory.copyWhole(gpa, &dst, &src); // unstarted: allocates
    try testing.expectEqual(snapshot.hash(&src), snapshot.hash(&dst));
    for (0..2) |k| {
        src.gold += 1;
        _ = try src.tab.add(.{ .v = @intCast(k) });
        _ = try src.lst.push(.{ .v = @intCast(k) });
        src.maybe.?.n += 1;
        _ = try src.maybe.?.l.push(.{ .v = 1 });
        src.stage.fight.n += 1;
        var fa = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
        try memory.copyWhole(fa.allocator(), &dst, &src);
        try testing.expectEqual(@as(usize, 0), fa.alloc_index);
        try testing.expectEqual(snapshot.hash(&src), snapshot.hash(&dst));
    }
    // A World without runtime containers never allocates either.
    var pa: Plain = .{ .gold = 3 };
    var pb: Plain = .{};
    var fa = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try memory.copyWhole(fa.allocator(), &pb, &pa);
    try testing.expectEqual(snapshot.hash(&pa), snapshot.hash(&pb));
    pa.mode = .{ .chase = 1 };
    pa.opt = 4;
    try memory.copyWhole(fa.allocator(), &pb, &pa);
    try testing.expectEqual(snapshot.hash(&pa), snapshot.hash(&pb));
}

test "memory.copyWhole: a changed presence or tag takes the scratch path and still equals the source" {
    const gpa = testing.allocator;
    var src = try cwSource(gpa);
    defer memory.releaseRuntime(gpa, &src);
    var dst: CW = .{};
    defer memory.releaseRuntime(gpa, &dst);
    try dst.tab.start(gpa, 8);
    try dst.lst.start(gpa, 4);
    // Same capacities, but `dst` holds no optional and a different tag.
    var fa = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, memory.copyWhole(fa.allocator(), &dst, &src));
    try testing.expect(dst.maybe == null and dst.stage == .idle);
    try memory.copyWhole(gpa, &dst, &src);
    try testing.expectEqual(snapshot.hash(&src), snapshot.hash(&dst));
}
