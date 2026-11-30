const std = @import("std");
const testing = std.testing;
const gk_world = @import("root.zig");
const gk_hash = @import("gk_hash");
const FixedString = @import("gk_collections").FixedString;

const Table = gk_world.Table;
const TableOf = gk_world.TableOf;
const List = gk_world.List;
const App = gk_world.App;

const Flags = packed struct(u8) {
    burning: bool = false,
    dead: bool = false,
    frozen: bool = false,
    _pad: u5 = 0,
};

const Team = enum(u8) { cats, dogs };

const Hero = struct {
    hp: f32 = 100,
    level: u16 = 1,
};
const Heroes = Table(Hero, 8);

const Unit = struct {
    flags: Flags = .{},
    pos: @Vector(2, f32) = @splat(0),
    vel: @Vector(2, f32) = @splat(0),
    hp: f32 = 100,
    team: Team = .dogs,
    target: Heroes.Id = .{},
    stats: [4]u16 = @splat(0),
    note: ?u32 = null,
    name: FixedString(12) = .{},
};

const Bullet = struct { pos: @Vector(2, f32) = @splat(0), life: u16 = 30 };

const SimWorld = struct {
    heroes: Heroes = .{},
    units: Table(Unit, 128) = .{},
    bullets: List(Bullet, 256) = .{},
    gold: u64 = 0,
    wave: u32 = 0,
    title: FixedString(16) = .{},
};

const Sim = struct {
    pub const World = SimWorld;
    pub const Streams = enum { combat, loot };
    pub const config = .{ .hz = 30 };

    pub fn start(world: *World, ctx: *gk_world.Ctx(Sim)) !void {
        _ = ctx;
        _ = try world.heroes.add(.{ .hp = 50 });
        _ = try world.heroes.add(.{ .hp = 60, .level = 3 });
        try world.title.set("sim");
        for (0..20) |i| {
            _ = try world.units.add(.{ .pos = .{ @floatFromInt(i), 0 }, .vel = .{ 1, 0.5 }, .stats = .{ @intCast(i), 0, 0, 1 } });
        }
    }

    pub fn tick(world: *World, ctx: *gk_world.Ctx(Sim)) !void {
        const dt = ctx.dt;
        var it = world.units.rowsOf(.{ .pos, .vel });
        while (it.next()) |u| u.pos.* += u.vel.* * @as(@Vector(2, f32), @splat(dt));
        var burn = world.units.rowsOf(.{ .flags, .hp }).with(.{ .burning = true });
        while (burn.next()) |u| u.hp.* -= 1;

        const r = ctx.rng(.combat);
        if (r.below(4) == 0) {
            _ = world.units.add(.{ .pos = .{ r.float01(), r.float01() }, .team = .cats }) catch {};
        }
        if (r.below(3) == 0) {
            const idx = r.below(world.units.len);
            if (world.units.idAt(idx)) |id| {
                if (r.below(2) == 0) _ = world.units.remove(id) else world.units.get(id).?.flags.burning = true;
            }
        }
        _ = world.bullets.push(.{ .pos = .{ @floatFromInt(ctx.tick), 0 } }) catch {};
        var i: u32 = 0;
        while (i < world.bullets.len()) {
            const b = world.bullets.get(i).?;
            b.life.* -|= 1;
            if (b.life.* == 0) world.bullets.swapRemove(i) else i += 1;
        }
        world.gold += ctx.rng(.loot).below(10);
        world.wave = @intCast(ctx.tick / 100);
    }
};

test "determinism: same seed and ticks give the same hash" {
    var a = try App.headless(testing.allocator, .{ .seed = 42 }, Sim);
    defer a.deinit();
    var b = try App.headless(testing.allocator, .{ .seed = 42 }, Sim);
    defer b.deinit();
    var c = try App.headless(testing.allocator, .{ .seed = 43 }, Sim);
    defer c.deinit();
    try testing.expectEqual(a.hash(), b.hash());
    try a.tick(300);
    try b.tick(300);
    try c.tick(300);
    try testing.expectEqual(a.hash(), b.hash());
    try testing.expect(a.hash() != c.hash());
    try testing.expectEqual(@as(u64, 300), a.tick_count);
    try testing.expect(a.world.units.count() > 0);
}

test "zero allocation per tick over 600 warm ticks" {
    var fa = testing.FailingAllocator.init(testing.allocator, .{});
    var app = try App.headless(fa.allocator(), .{ .seed = 7 }, Sim);
    defer app.deinit();
    try app.tick(100);
    const allocs = fa.alloc_index;
    const resizes = fa.resize_index;
    const bytes = fa.allocated_bytes;
    try app.tick(600);
    try testing.expectEqual(allocs, fa.alloc_index);
    try testing.expectEqual(resizes, fa.resize_index);
    try testing.expectEqual(bytes, fa.allocated_bytes);
    // Writing a snapshot into a fixed buffer allocates nothing either.
    const buf = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(buf);
    const before = fa.alloc_index;
    _ = try app.writeSnapshot(buf);
    try testing.expectEqual(before, fa.alloc_index);
}

const Tiny = struct { v: u32 = 0, flags: Flags = .{} };

test "ids: stale, generations, LIFO reuse, capacity" {
    var t: Table(Tiny, 4) = .{};
    const zero: @TypeOf(t).Id = .{ .index = 0, .generation = 0 };
    try testing.expect(!t.isLive(zero));
    const a = try t.add(.{ .v = 1 });
    const b = try t.add(.{ .v = 2 });
    const c = try t.add(.{ .v = 3 });
    try testing.expect(t.remove(b));
    try testing.expect(!t.remove(b));
    try testing.expect(t.get(b) == null);
    try testing.expect(t.read(b) == null);
    try testing.expect(t.remove(a));
    // LIFO: the most recently freed slot (a, index 0) comes back first.
    const d = try t.add(.{ .v = 4 });
    try testing.expectEqual(a.index, d.index);
    try testing.expect(d.generation != a.generation);
    try testing.expect(t.get(a) == null);
    try testing.expectEqual(@as(u32, 4), t.get(d).?.v.*);
    const e = try t.add(.{ .v = 5 });
    try testing.expectEqual(b.index, e.index);
    _ = c;
    _ = try t.add(.{});
    try testing.expectError(error.CapacityExceeded, t.add(.{}));
    // A freed slot holds defaults.
    try testing.expect(t.remove(e));
    try testing.expectEqual(@as(u32, 0), t.col(.v)[e.index]);
    try testing.expectEqual(@as(u32, 3), t.count());
}

test "iteration: spawn and remove mid-loop" {
    var t: Table(Tiny, 16) = .{};
    var ids: [6]@TypeOf(t).Id = undefined;
    for (&ids, 0..) |*id, i| id.* = try t.add(.{ .v = @intCast(i) });
    _ = t.remove(ids[1]);
    var seen: [16]u32 = undefined;
    var n: usize = 0;
    var it = t.rows();
    while (it.next()) |row| {
        seen[n] = row.v.*;
        n += 1;
        if (row.v.* == 0) {
            // Spawns land in the freed slot 1 and past the end: skipped by this iterator.
            _ = try t.add(.{ .v = 100 });
            _ = try t.add(.{ .v = 101 });
            // Remove a row not yet visited: skipped.
            try testing.expect(t.remove(ids[3]));
        }
    }
    try testing.expectEqualSlices(u32, &.{ 0, 2, 4, 5 }, seen[0..n]);
    // A new iterator sees the added rows.
    var all: u32 = 0;
    var it2 = t.rows();
    while (it2.next()) |_| all += 1;
    try testing.expectEqual(@as(u32, 6), all);
    // Removing the current row is fine.
    var it3 = t.rows();
    while (it3.next()) |row| if (row.v.* == 2) {
        try testing.expect(t.remove(ids[2]));
    };
    try testing.expectEqual(@as(u32, 5), t.count());
}

test "flags: with and without" {
    var t: Table(Tiny, 8) = .{};
    _ = try t.add(.{ .v = 0 });
    _ = try t.add(.{ .v = 1, .flags = .{ .burning = true } });
    _ = try t.add(.{ .v = 2, .flags = .{ .burning = true, .dead = true } });
    _ = try t.add(.{ .v = 3, .flags = .{ .dead = true } });
    var sum: u32 = 0;
    var it = t.rows().with(.{ .burning = true }).without(.{ .dead = true });
    while (it.next()) |r| sum += r.v.*;
    try testing.expectEqual(@as(u32, 1), sum);
    sum = 0;
    var it2 = t.rowsOf(.{.v}).with(.{ .dead = true });
    while (it2.next()) |r| sum += r.v.*;
    try testing.expectEqual(@as(u32, 5), sum);
}

test "col, rows and rowsOf agree; const tables iterate" {
    var t: Table(Unit, 64) = .{};
    for (0..40) |i| _ = try t.add(.{ .hp = @floatFromInt(i) });
    var s1: f32 = 0;
    for (t.col(.hp)) |h| s1 += h;
    var s2: f32 = 0;
    var it = t.rows();
    while (it.next()) |u| s2 += u.hp.*;
    var s3: f32 = 0;
    var it3 = t.rowsOf(.{.hp});
    while (it3.next()) |u| s3 += u.hp.*;
    try testing.expectEqual(s1, s2);
    try testing.expectEqual(s1, s3);
    const ct: *const @TypeOf(t) = &t;
    var s4: f32 = 0;
    var it4 = ct.rowsOf(.{.hp});
    while (it4.next()) |u| s4 += u.hp.*;
    try testing.expectEqual(s1, s4);
    try testing.expectEqual(@as(f32, 5), ct.read(t.idAt(5).?).?.hp);
}

test "list: swap remove and iteration" {
    var l: List(Bullet, 4) = .{};
    for (0..4) |i| _ = try l.push(.{ .life = @intCast(i) });
    try testing.expectError(error.CapacityExceeded, l.push(.{}));
    l.swapRemove(1);
    try testing.expectEqual(@as(u32, 3), l.len());
    try testing.expectEqualSlices(u16, &.{ 0, 3, 2 }, l.col(.life));
    var it = l.rows();
    var s: u32 = 0;
    while (it.next()) |b| s += b.life.*;
    try testing.expectEqual(@as(u32, 5), s);
    l.clear();
    try testing.expectEqual(@as(u32, 0), l.len());
}

fn layoutRun(comptime TableT: type) !struct { hash: u64, sum: f32, ids: [3]u32 } {
    const W = struct { t: TableT = .{}, n: u32 = 0 };
    const w = try testing.allocator.create(W);
    defer testing.allocator.destroy(w);
    w.* = .{};
    var ids: [10]TableT.Id = undefined;
    for (&ids, 0..) |*id, i| id.* = try w.t.add(.{ .hp = @floatFromInt(i), .stats = .{ @intCast(i), 1, 2, 3 }, .flags = .{ .burning = i % 2 == 0 } });
    _ = w.t.remove(ids[3]);
    _ = w.t.remove(ids[7]);
    const x = try w.t.add(.{ .hp = 99 });
    var it = w.t.rows().with(.{ .burning = true });
    while (it.next()) |u| u.hp.* *= 2;
    var sum: f32 = 0;
    var it2 = w.t.rows();
    while (it2.next()) |u| sum += u.hp.*;
    const h = gk_world.hash(w);
    // The snapshot round trip works in either layout too.
    const img = try gk_world.snapshot.writeAlloc(testing.allocator, w, .{});
    defer testing.allocator.free(img);
    var report: gk_world.RestoreReport = .{};
    _ = try gk_world.snapshot.restore(testing.allocator, img, w, &report);
    try testing.expect(report.isClean());
    try testing.expectEqual(h, gk_world.hash(w));
    return .{ .hash = h, .sum = sum, .ids = .{ ids[3].index, ids[7].index, x.index } };
}

const UnitRowsTable = TableOf(Unit, 32, .{ .layout = .rows });

test "both layouts give identical results and hashes" {
    const cols = try layoutRun(Table(Unit, 32));
    const rows = try layoutRun(UnitRowsTable);
    try testing.expectEqual(cols.hash, rows.hash);
    try testing.expectEqual(cols.sum, rows.sum);
    try testing.expectEqualSlices(u32, &cols.ids, &rows.ids);
}

test "snapshot round trip resumes the run exactly" {
    var a = try App.headless(testing.allocator, .{ .seed = 5, .game_build = 9 }, Sim);
    defer a.deinit();
    try a.tick(250);
    const img = try a.writeSnapshotAlloc(testing.allocator);
    defer testing.allocator.free(img);
    const h = a.hash();
    try a.tick(120);
    const h2 = a.hash();

    var b = try App.headless(testing.allocator, .{ .seed = 1 }, Sim);
    defer b.deinit();
    var report: gk_world.RestoreReport = .{};
    try b.restore(img, &report);
    try testing.expect(report.isClean());
    try testing.expectEqual(h, b.hash());
    try testing.expectEqual(@as(u64, 250), b.tick_count);
    try b.tick(120);
    try testing.expectEqual(h2, b.hash());

    // A too-small buffer is an error, not a truncated image.
    var small: [16]u8 = undefined;
    try testing.expectError(error.BufferTooSmall, a.writeSnapshot(&small));
}

test "restore rejects damaged images and leaves the world alone" {
    var a = try App.headless(testing.allocator, .{ .seed = 5 }, Sim);
    defer a.deinit();
    try a.tick(50);
    const img = try a.writeSnapshotAlloc(testing.allocator);
    defer testing.allocator.free(img);
    const before = a.hash();
    var report: gk_world.RestoreReport = .{};
    try testing.expectError(error.BadImage, a.restore(img[0 .. img.len / 2], &report));
    var bad = try testing.allocator.dupe(u8, img);
    defer testing.allocator.free(bad);
    bad[0] = 'X';
    try testing.expectError(error.BadImage, a.restore(bad, &report));
    bad[0] = 'G';
    bad[8] = 77; // format version
    try testing.expectError(error.UnsupportedVersion, a.restore(bad, &report));
    try testing.expectEqual(before, a.hash());
}

// -- migration ---------------------------------------------------------------------------------------------

const Mood = enum(u8) { calm, angry, asleep };

fn migrate(comptime V1: type, comptime V2: type, v1: *const V1, v2: *V2, report: *gk_world.RestoreReport) !void {
    const img = try gk_world.snapshot.writeAlloc(testing.allocator, v1, .{});
    defer testing.allocator.free(img);
    _ = try gk_world.snapshot.restore(testing.allocator, img, v2, report);
}

test "migration: fields added, removed, renamed, widened" {
    const V1 = struct {
        const Row = struct { hp: u16 = 10, atk: f32 = 1, old: u8 = 7, mood: Mood = .calm, cap: u8 = 3, tags: [2]u8 = .{ 1, 2 }, label: FixedString(4) = .{} };
        rows: Table(Row, 16) = .{},
        gone: List(Row, 4) = .{},
        gold: u32 = 5,
    };
    const V2 = struct {
        const Mood2 = enum(u8) { asleep, calm, angry, bored };
        const Row = struct {
            pub const renamed = .{ .power = "atk" };
            health: u32 = 0,
            hp: u32 = 0,
            power: f64 = 0,
            mood: Mood2 = .bored,
            armor: u16 = 9,
            cap: f32 = 0,
            tags: [4]u16 = @splat(0),
            label: FixedString(8) = .{},
        };
        rows: Table(Row, 64) = .{},
        gold: u64 = 0,
        bonus: u8 = 42,
    };
    var v1 = try testing.allocator.create(V1);
    defer testing.allocator.destroy(v1);
    v1.* = .{};
    for (0..5) |i| {
        var r: V1.Row = .{ .hp = @intCast(100 + i), .atk = 2.5, .mood = if (i == 2) .angry else .asleep, .cap = @intCast(i) };
        try r.label.set("ab");
        _ = try v1.rows.add(r);
    }
    _ = v1.rows.remove(v1.rows.idAt(1).?);
    _ = try v1.gone.push(.{});
    v1.gold = 77;

    var v2 = try testing.allocator.create(V2);
    defer testing.allocator.destroy(v2);
    v2.* = .{};
    var report: gk_world.RestoreReport = .{};
    try migrate(V1, V2, v1, v2, &report);

    try testing.expect(report.added.contains("V2.rows.Row.health"));
    try testing.expect(report.added.contains("V2.rows.Row.armor"));
    try testing.expect(report.added.contains("V2.bonus"));
    try testing.expect(report.dropped.contains("V2.rows.Row.old"));
    try testing.expect(report.dropped.contains("V2.gone"));
    try testing.expect(report.renamed.contains("V2.rows.Row.atk -> power"));
    try testing.expect(report.converted.contains("V2.rows.Row.hp"));
    try testing.expectEqual(@as(u32, 4), v2.rows.count());
    const row = v2.rows.read(v2.rows.idAt(2).?).?;
    try testing.expectEqual(@as(u32, 102), row.hp);
    try testing.expectEqual(@as(f64, 2.5), row.power);
    try testing.expectEqual(V2.Mood2.angry, row.mood);
    try testing.expectEqual(@as(u16, 9), row.armor);
    try testing.expectEqual(@as(u32, 0), row.health);
    try testing.expectEqual(@as(f32, 2), row.cap);
    try testing.expectEqualSlices(u16, &.{ 1, 2, 0, 0 }, &row.tags);
    try testing.expectEqualStrings("ab", row.label.slice());
    try testing.expectEqual(@as(u64, 77), v2.gold);
    try testing.expectEqual(@as(u8, 42), v2.bonus);
    // The freed slot and its generation survive the migration.
    try testing.expect(v2.rows.idAt(1) == null);
    const reused = try v2.rows.add(.{});
    try testing.expectEqual(@as(u32, 1), reused.index);
}

test "migration: conversions that cannot be done fail and name the field" {
    const V1 = struct {
        const Row = struct { hp: u32 = 0, mood: Mood = .calm };
        rows: Table(Row, 8) = .{},
        big: u32 = 70000,
    };
    var v1 = try testing.allocator.create(V1);
    defer testing.allocator.destroy(v1);
    v1.* = .{};
    _ = try v1.rows.add(.{ .hp = 1, .mood = .angry });

    {
        const V2 = struct {
            const Row = struct { hp: u32 = 0, mood: Mood = .calm };
            rows: Table(Row, 8) = .{},
            big: u16 = 5,
        };
        const v2 = try testing.allocator.create(V2);
        defer testing.allocator.destroy(v2);
        v2.* = .{};
        var report: gk_world.RestoreReport = .{};
        try testing.expectError(error.OutOfRange, migrate(V1, V2, v1, v2, &report));
        try testing.expectEqualStrings("V2.big", report.failedPath());
        try testing.expectEqual(@as(u16, 5), v2.big);
    }
    {
        const Small = enum(u8) { calm, asleep };
        const V2 = struct {
            const Row = struct { hp: u32 = 0, mood: Small = .calm };
            rows: Table(Row, 8) = .{},
            big: u32 = 5,
        };
        const v2 = try testing.allocator.create(V2);
        defer testing.allocator.destroy(v2);
        v2.* = .{};
        var report: gk_world.RestoreReport = .{};
        try testing.expectError(error.UnknownVariant, migrate(V1, V2, v1, v2, &report));
        try testing.expect(std.mem.startsWith(u8, report.failedPath(), "V2.rows.Row.mood"));
    }
    {
        const V2 = struct {
            const Row = struct { hp: u32 = 0, mood: bool = false };
            rows: Table(Row, 8) = .{},
            big: u32 = 5,
        };
        const v2 = try testing.allocator.create(V2);
        defer testing.allocator.destroy(v2);
        v2.* = .{};
        var report: gk_world.RestoreReport = .{};
        try testing.expectError(error.TypeChanged, migrate(V1, V2, v1, v2, &report));
    }
}

test "migration: capacity changes copy live rows or fail" {
    const Row = struct { v: u32 = 0 };
    const Small = struct { rows: Table(Row, 4) = .{} };
    const Large = struct { rows: Table(Row, 32) = .{} };
    var large = try testing.allocator.create(Large);
    defer testing.allocator.destroy(large);
    large.* = .{};
    var ids: [10]Table(Row, 32).Id = undefined;
    for (&ids, 0..) |*id, i| id.* = try large.rows.add(.{ .v = @intCast(i) });
    var small = try testing.allocator.create(Small);
    defer testing.allocator.destroy(small);
    small.* = .{};
    var report: gk_world.RestoreReport = .{};
    try testing.expectError(error.CapacityExceeded, migrate(Large, Small, large, small, &report));
    try testing.expectEqual(@as(u32, 0), small.rows.count());
    // Free the tail: live rows fit, so the high-water mark shrinks to the capacity.
    for (ids[4..]) |id| _ = large.rows.remove(id);
    try migrate(Large, Small, large, small, &report);
    try testing.expectEqual(@as(u32, 4), small.rows.count());
    try testing.expectEqual(@as(u32, 3), small.rows.read(.{ .index = 3, .generation = ids[3].generation }).?.v);
    // And back up.
    var large2 = try testing.allocator.create(Large);
    defer testing.allocator.destroy(large2);
    large2.* = .{};
    try migrate(Small, Large, small, large2, &report);
    try testing.expectEqual(@as(u32, 4), large2.rows.count());
}

test "migration: a dropped container and a changed union" {
    const V1 = struct {
        const Row = struct { a: u8 = 1 };
        pub const Shape = union(enum) { dot: u8, box: [2]u8 };
        dropped: Table(Row, 4) = .{},
        pile: List(Row, 4) = .{},
        shape: Shape = .{ .dot = 1 },
        opt: ?u8 = 4,
        after: u32 = 123,
    };
    const V2 = struct {
        pub const Shape = union(enum) { box: [2]u16, dot: u16 };
        shape: Shape = .{ .dot = 0 },
        opt: ?u32 = null,
        after: u32 = 0,
    };
    var v1 = try testing.allocator.create(V1);
    defer testing.allocator.destroy(v1);
    v1.* = .{};
    _ = try v1.dropped.add(.{});
    _ = try v1.pile.push(.{});
    v1.shape = .{ .box = .{ 3, 4 } };
    const v2 = try testing.allocator.create(V2);
    defer testing.allocator.destroy(v2);
    v2.* = .{};
    var report: gk_world.RestoreReport = .{};
    try migrate(V1, V2, v1, v2, &report);
    try testing.expectEqual(@as(u32, 123), v2.after);
    try testing.expectEqual(@as(u32, 4), v2.opt.?);
    try testing.expectEqual([2]u16{ 3, 4 }, v2.shape.box);
    try testing.expectEqual(@as(u32, 2), report.dropped.count);
}

test "registry: signature, descriptors, layout hash" {
    const Plain = struct { a: u8 = 0, b: [3]f32 = @splat(0), c: ?Team = null, d: @Vector(2, f32) = @splat(0) };
    try testing.expectEqualStrings(gk_hash.signature(Plain), gk_world.registry.signature(Plain));
    const sig = comptime gk_world.registry.signature(SimWorld);
    try testing.expect(std.mem.indexOf(u8, sig, "table{") != null);
    try testing.expect(std.mem.indexOf(u8, sig, "list{") != null);
    try testing.expect(std.mem.indexOf(u8, sig, "text(12)") != null);
    const descs = comptime gk_world.registry.registry(SimWorld);
    try testing.expect(descs.len >= 4);
    try testing.expectEqualStrings("SimWorld", descs[0].name);
    try testing.expectEqual(gk_world.registry.Tag.table, descs[0].fields[1].tag);
    const unit = comptime gk_world.registry.describe(Unit);
    try testing.expectEqual(@as(usize, 9), unit.fields.len);
    try testing.expectEqual(gk_world.registry.Tag.flags, unit.fields[0].tag);
    try testing.expectEqual(gk_world.registry.Tag.id, unit.fields[5].tag);
    try testing.expect(unit.layout_hash != comptime gk_world.registry.layoutHash(Hero));
    // Both layouts, any capacity: the same signature.
    try testing.expectEqualStrings(gk_world.registry.signature(Table(Unit, 4)), gk_world.registry.signature(TableOf(Unit, .runtime, .{ .layout = .rows })));
}

test "memory report lists every container" {
    const w = try testing.allocator.create(SimWorld);
    defer testing.allocator.destroy(w);
    w.* = .{};
    _ = try w.units.add(.{});
    _ = try w.bullets.push(.{});
    var out: [gk_world.containerCount(SimWorld)]gk_world.MemoryEntry = undefined;
    const entries = gk_world.memoryReport(w, &out);
    try testing.expectEqual(@as(usize, 3), entries.len);
    try testing.expectEqualStrings("heroes", entries[0].path);
    try testing.expectEqualStrings("units", entries[1].path);
    try testing.expectEqual(@as(u32, 1), entries[1].live);
    try testing.expectEqual(@as(u32, 128), entries[1].capacity);
    try testing.expectEqual(@as(usize, 128 * @sizeOf(Unit)), entries[1].bytes);
    try testing.expectEqualStrings("bullets", entries[2].path);
    try testing.expectEqual(@as(usize, 256 * @sizeOf(Bullet)), entries[2].bytes);
}

test "runtime capacity: start, resize, snapshot" {
    const W = struct {
        units: TableOf(Tiny, .runtime, .{ .warn = false }) = .{},
        bullets: gk_world.ListOf(Bullet, .runtime, .{ .layout = .rows, .warn = false }) = .{},
    };
    const gpa = testing.allocator;
    const w = try gpa.create(W);
    defer gpa.destroy(w);
    w.* = .{};
    defer gk_world.memory.releaseRuntime(gpa, w);
    try w.units.start(gpa, 4);
    try w.bullets.start(gpa, 2);
    for (0..4) |i| _ = try w.units.add(.{ .v = @intCast(i) });
    try testing.expectError(error.CapacityExceeded, w.units.add(.{}));
    try w.units.resize(gpa, 8);
    const id = try w.units.add(.{ .v = 9 });
    try testing.expectEqual(@as(u32, 9), w.units.get(id).?.v.*);
    try testing.expectEqual(@as(u32, 2), w.units.read(w.units.idAt(2).?).?.v);
    try testing.expectError(error.CapacityExceeded, w.units.resize(gpa, 3));
    _ = try w.bullets.push(.{});
    _ = try w.bullets.push(.{ .life = 3 });
    try testing.expectError(error.CapacityExceeded, w.bullets.push(.{}));
    try w.bullets.resize(gpa, 5);
    _ = try w.bullets.push(.{ .life = 4 });

    const img = try gk_world.snapshot.writeAlloc(gpa, w, .{});
    defer gpa.free(img);
    const h = gk_world.hash(w);
    const w2 = try gpa.create(W);
    defer gpa.destroy(w2);
    w2.* = .{};
    defer gk_world.memory.releaseRuntime(gpa, w2);
    var report: gk_world.RestoreReport = .{};
    _ = try gk_world.snapshot.restore(gpa, img, w2, &report);
    try testing.expectEqual(h, gk_world.hash(w2));
    try testing.expectEqual(@as(u32, 8), w2.units.capacity());
    try testing.expectEqual(@as(u32, 5), w2.bullets.capacity());
    // Restoring over a started world frees the old storage (the leak checker verifies it).
    _ = try gk_world.snapshot.restore(gpa, img, w, &report);
    try testing.expectEqual(h, gk_world.hash(w));
}

test "dev builds warn once at 80 percent" {
    var t: TableOf(Tiny, 10, .{ .warn = true }) = .{};
    for (0..7) |_| _ = try t.add(.{});
    try testing.expect(!t.warned);
    _ = try t.add(.{});
    try testing.expect(t.warned);
}

test "clear removes every row and keeps ids stale" {
    var t: Table(Tiny, 8) = .{};
    const a = try t.add(.{ .v = 1 });
    _ = try t.add(.{ .v = 2 });
    t.clear();
    try testing.expectEqual(@as(u32, 0), t.count());
    try testing.expect(t.get(a) == null);
    const b = try t.add(.{});
    try testing.expect(!b.eql(a));
}
