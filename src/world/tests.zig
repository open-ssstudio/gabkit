const std = @import("std");
const testing = std.testing;
const gk_world = @import("root.zig");
const gk_hash = @import("gk_hash");
const FixedString = @import("gk_collections").FixedString;
const Rng = @import("gk_rng").Rng;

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
    // The game's random streams live in the World, so snapshots carry them.
    combat: Rng = .{},
    loot: Rng = .{},
};

const Sim = struct {
    pub const World = SimWorld;
    pub const config = .{ .hz = 30 };

    pub fn start(world: *World, ctx: *gk_world.Ctx) !void {
        world.combat = ctx.rng(.combat);
        world.loot = ctx.rng(.loot);
        _ = try world.heroes.add(.{ .hp = 50 });
        _ = try world.heroes.add(.{ .hp = 60, .level = 3 });
        try world.title.set("sim");
        for (0..20) |i| {
            _ = try world.units.add(.{ .pos = .{ @floatFromInt(i), 0 }, .vel = .{ 1, 0.5 }, .stats = .{ @intCast(i), 0, 0, 1 } });
        }
    }

    pub fn tick(world: *World, ctx: *gk_world.Ctx) !void {
        const dt = ctx.dt;
        var it = world.units.rowsOf(.{ .pos, .vel });
        while (it.next()) |u| u.pos.* += u.vel.* * @as(@Vector(2, f32), @splat(dt));
        var burn = world.units.rowsOf(.{ .flags, .hp }).with(.{ .burning = true });
        while (burn.next()) |u| u.hp.* -= 1;

        const r = &world.combat;
        if (r.below(4) == 0) {
            _ = world.units.add(.{ .pos = .{ r.float01(), r.float01() }, .team = .cats }) catch {};
        }
        if (r.below(3) == 0) {
            const idx = r.below(world.units.len);
            if (world.units.idAt(idx)) |id| {
                if (r.below(2) == 0) _ = world.units.remove(id) else world.units.get(id).?.flags.burning = true;
            }
        }
        _ = world.bullets.push(.{ .pos = .{ @floatFromInt(ctx.ticks), 0 } }) catch {};
        var i: u32 = 0;
        while (i < world.bullets.len()) {
            const b = world.bullets.get(i).?;
            b.life.* -|= 1;
            if (b.life.* == 0) world.bullets.swapRemove(i) else i += 1;
        }
        world.gold += world.loot.below(10);
        world.wave = @intCast(ctx.ticks / 100);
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
    bad[8] = 1; // v1, which could not mark non-exhaustive enums: not read
    try testing.expectError(error.BadImage, a.restore(bad, &report));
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
    // Into an unstarted World each container takes the image's capacity.
    try testing.expectEqual(@as(u32, 8), w2.units.capacity());
    try testing.expectEqual(@as(u32, 5), w2.bullets.capacity());
    // Into a started World with larger containers: still exactly the saved capacity.
    const w3 = try gpa.create(W);
    defer gpa.destroy(w3);
    w3.* = .{};
    defer gk_world.memory.releaseRuntime(gpa, w3);
    try w3.units.start(gpa, 12);
    try w3.bullets.start(gpa, 9);
    _ = try gk_world.snapshot.restore(gpa, img, w3, &report);
    try testing.expectEqual(h, gk_world.hash(w3));
    try testing.expectEqual(@as(u32, 8), w3.units.capacity());
    try testing.expectEqual(@as(u32, 5), w3.bullets.capacity());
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

// -- review fixes (GKIT-13.5) --------------------------------------------------------------------------------
// Damaged images, narrowing, optional migration, crafted counts, runtime capacity, iterators, void variants, hash.

const codec = gk_world.codec;
const snapshot = gk_world.snapshot;

/// Offset of the world section's first byte in an image written without states.
fn worldAt(img: []const u8) usize {
    const sig_len = std.mem.readInt(u32, img[28..32], .little);
    return 32 + sig_len + 4;
}

/// Offset just past the world section when the image carries an empty state section (length u32 + count u32).
fn worldEnd(img: []const u8) usize {
    return img.len - 8;
}

fn put(dst: []u8, at: *usize, bytes: []const u8) void {
    @memcpy(dst[at.*..][0..bytes.len], bytes);
    at.* += bytes.len;
}

fn put32(dst: []u8, at: *usize, x: u32) void {
    std.mem.writeInt(u32, dst[at.*..][0..4], x, .little);
    at.* += 4;
}

/// A hand-built image: header, `sig`, `world` bytes, empty states.
fn craft(buf: []u8, sig: []const u8, world: []const u8) []const u8 {
    var n: usize = 0;
    put(buf, &n, "GKWI");
    put32(buf, &n, 20);
    put32(buf, &n, gk_world.snapshot.format_version);
    put(buf, &n, &@as([16]u8, @splat(0)));
    put32(buf, &n, @intCast(sig.len));
    put(buf, &n, sig);
    put32(buf, &n, @intCast(world.len));
    put(buf, &n, world);
    put32(buf, &n, 4);
    put32(buf, &n, 0);
    return buf[0..n];
}

test "damaged sub-byte integers, enum tags, union tags and padding are BadImage" {
    const gpa = testing.allocator;
    const Tag2 = enum(u3) { a, b, c };
    const U = union(enum) { a: u8, b: u8 };
    const Row = struct { small: u5 = 3, flags: Flags = .{}, t: Tag2 = .b, u: U = .{ .a = 1 } };
    const W = struct { t: Table(Row, 4) = .{} };
    const w = try gpa.create(W);
    defer gpa.destroy(w);
    w.* = .{};
    _ = try w.t.add(.{});
    const img = try snapshot.writeAlloc(gpa, w, .{});
    defer gpa.free(img);
    const before = gk_world.hash(w);
    // Row bytes: small(1), flags: three bool bytes then the u5 pad (4), t(1), u: tag(1) + payload(1).
    const row_at = worldEnd(img) - 8;
    const bad = try gpa.dupe(u8, img);
    defer gpa.free(bad);
    var report: gk_world.RestoreReport = .{};
    for (0..8) |k| {
        @memcpy(bad, img);
        bad[row_at + k] = 0xff;
        if (snapshot.restore(gpa, bad, w, &report)) |_| {
            // Only a payload byte (the last one) may take any value.
            try testing.expectEqual(@as(usize, 7), k);
            _ = try snapshot.restore(gpa, img, w, &report);
        } else |err| {
            try testing.expectEqual(error.BadImage, err);
            try testing.expectEqual(before, gk_world.hash(w));
        }
    }
}

test "narrowing u8 to u5 is OutOfRange and names the field" {
    const V1 = struct { x: u8 = 200 };
    const V2 = struct { x: u5 = 0 };
    try testing.expect(!std.mem.eql(u8, gk_world.registry.signature(V1), gk_world.registry.signature(V2)));
    try testing.expectEqualStrings("{x:u5}", gk_world.registry.signature(V2));
    var v1: V1 = .{};
    var v2: V2 = .{};
    var report: gk_world.RestoreReport = .{};
    try testing.expectError(error.OutOfRange, migrate(V1, V2, &v1, &v2, &report));
    try testing.expectEqualStrings("V2.x", report.failedPath());
    v1.x = 20;
    try migrate(V1, V2, &v1, &v2, &report);
    try testing.expectEqual(@as(u5, 20), v2.x);
}

test "migration: a struct made optional keeps its fields; shrinking is TypeChanged; f64 to f32 overflow" {
    const S = struct { a: u32 = 0, b: u16 = 0 };
    {
        const V1 = struct { s: S = .{} };
        const V2 = struct { s: ?S = null };
        var v1: V1 = .{ .s = .{ .a = 7, .b = 9 } };
        var v2: V2 = .{};
        var report: gk_world.RestoreReport = .{};
        try migrate(V1, V2, &v1, &v2, &report);
        try testing.expectEqual(@as(u32, 7), v2.s.?.a);
        try testing.expectEqual(@as(u16, 9), v2.s.?.b);
        try testing.expect(report.converted.contains("V2.s"));
    }
    {
        const V1 = struct { s: u8 = 4 };
        const V2 = struct { s: ?u16 = null };
        var v1: V1 = .{};
        var v2: V2 = .{};
        var report: gk_world.RestoreReport = .{};
        try migrate(V1, V2, &v1, &v2, &report);
        try testing.expectEqual(@as(?u16, 4), v2.s);
    }
    {
        const V1 = struct { a: [4]u8 = @splat(1) };
        const V2 = struct { a: [2]u8 = @splat(0) };
        var v1: V1 = .{};
        var v2: V2 = .{};
        var report: gk_world.RestoreReport = .{};
        try testing.expectError(error.TypeChanged, migrate(V1, V2, &v1, &v2, &report));
    }
    {
        const V1 = struct { t: FixedString(8) = .{} };
        const V2 = struct { t: FixedString(4) = .{} };
        var v1: V1 = .{};
        var v2: V2 = .{};
        var report: gk_world.RestoreReport = .{};
        try testing.expectError(error.TypeChanged, migrate(V1, V2, &v1, &v2, &report));
    }
    {
        const V1 = struct { f: f64 = 1e300 };
        const V2 = struct { f: f32 = 0 };
        var v1: V1 = .{};
        var v2: V2 = .{};
        var report: gk_world.RestoreReport = .{};
        try testing.expectError(error.OutOfRange, migrate(V1, V2, &v1, &v2, &report));
        try testing.expectEqualStrings("V2.f", report.failedPath());
        v1.f = 1.5;
        try migrate(V1, V2, &v1, &v2, &report);
        try testing.expectEqual(@as(f32, 1.5), v2.f);
    }
}

test "crafted counts that cannot fit fail fast instead of looping" {
    const V = struct { a: u8 = 0 };
    var buf: [256]u8 = undefined;
    var report: gk_world.RestoreReport = .{};
    var v: V = .{};
    // A dropped field of 2^32-1 by 2^32-1 empty structs costs nothing; of bytes it cannot fit.
    const empty = craft(&buf, "{a:u8;z:[4294967295][4294967295]{}}", &.{5});
    _ = try snapshot.restore(testing.allocator, empty, &v, &report);
    try testing.expectEqual(@as(u8, 5), v.a);
    const bytes = craft(&buf, "{a:u8;z:[4294967295]u8}", &.{5});
    try testing.expectError(error.BadImage, snapshot.restore(testing.allocator, bytes, &v, &report));
    const nested = craft(&buf, "{a:u8;z:[4294967295][4294967295]bool}", &.{5});
    try testing.expectError(error.BadImage, snapshot.restore(testing.allocator, nested, &v, &report));
    // A dropped list and table with absurd lengths.
    var wb: [32]u8 = undefined;
    var n: usize = 0;
    put(&wb, &n, &.{5});
    put32(&wb, &n, 1);
    put32(&wb, &n, std.math.maxInt(u32));
    const list = craft(&buf, "{a:u8;z:list{x:u32}}", wb[0..n]);
    try testing.expectError(error.BadImage, snapshot.restore(testing.allocator, list, &v, &report));
    n = 0;
    put(&wb, &n, &.{5});
    put32(&wb, &n, std.math.maxInt(u32));
    put32(&wb, &n, std.math.maxInt(u32));
    put32(&wb, &n, 0);
    const tab = craft(&buf, "{a:u8;z:table{x:u32}}", wb[0..n]);
    try testing.expectError(error.BadImage, snapshot.restore(testing.allocator, tab, &v, &report));
    try testing.expectEqual(@as(u8, 5), v.a);
}

test "restore: a generation of 0 is BadImage" {
    const gpa = testing.allocator;
    const R = struct { v: u32 = 0 };
    const W = struct { t: Table(R, 4) = .{} };
    var w: W = .{};
    _ = try w.t.add(.{ .v = 1 });
    const img = try snapshot.writeAlloc(gpa, &w, .{});
    defer gpa.free(img);
    const bad = try gpa.dupe(u8, img);
    defer gpa.free(bad);
    // cap, slots used, free count, then the one generation.
    std.mem.writeInt(u32, bad[worldAt(img) + 12 ..][0..4], 0, .little);
    var report: gk_world.RestoreReport = .{};
    try testing.expectError(error.BadImage, snapshot.restore(gpa, bad, &w, &report));
    try testing.expectEqual(@as(u32, 1), w.t.count());
}

const PetRow = struct { v: u32 = 0 };
const Pets = TableOf(PetRow, .runtime, .{ .warn = false });
const PetList = gk_world.ListOf(PetRow, .runtime, .{ .warn = false });

test "runtime capacity: kept for a container the image lacks, taken from the image within the budget" {
    const gpa = testing.allocator;
    const V1 = struct { gold: u32 = 1 };
    const V2 = struct { gold: u32 = 0, pets: Pets = .{}, bag: PetList = .{} };
    var v1: V1 = .{};
    const img = try snapshot.writeAlloc(gpa, &v1, .{});
    defer gpa.free(img);
    const v2 = try gpa.create(V2);
    defer gpa.destroy(v2);
    v2.* = .{};
    defer gk_world.memory.releaseRuntime(gpa, v2);
    try v2.pets.start(gpa, 16);
    try v2.bag.start(gpa, 8);
    var report: gk_world.RestoreReport = .{};
    _ = try snapshot.restore(gpa, img, v2, &report);
    try testing.expectEqual(@as(u32, 16), v2.pets.capacity());
    try testing.expectEqual(@as(u32, 8), v2.bag.capacity());
    _ = try v2.pets.add(.{});
    _ = try v2.bag.push(.{});

    // An image that claims a huge capacity fails on the restore budget before allocating it, and changes nothing.
    const V = struct { pets: Pets = .{} };
    const v = try gpa.create(V);
    defer gpa.destroy(v);
    v.* = .{};
    defer gk_world.memory.releaseRuntime(gpa, v);
    try v.pets.start(gpa, 4);
    const img2 = try snapshot.writeAlloc(gpa, v, .{});
    defer gpa.free(img2);
    std.mem.writeInt(u32, img2[worldAt(img2)..][0..4], 1 << 30, .little);
    try testing.expectError(error.RestoreBudgetExceeded, snapshot.restore(gpa, img2, v, &report));
    try testing.expectEqualStrings("V.pets", report.failedPath());
    try testing.expectEqual(@as(u32, 4), v.pets.capacity());

    // A live container smaller than the image's capacity grows to it.
    const big = try gpa.create(V);
    defer gpa.destroy(big);
    big.* = .{};
    defer gk_world.memory.releaseRuntime(gpa, big);
    try big.pets.start(gpa, 32);
    for (0..20) |i| _ = try big.pets.add(.{ .v = @intCast(i) });
    const img3 = try snapshot.writeAlloc(gpa, big, .{});
    defer gpa.free(img3);
    const small = try gpa.create(V);
    defer gpa.destroy(small);
    small.* = .{};
    defer gk_world.memory.releaseRuntime(gpa, small);
    try small.pets.start(gpa, 4);
    _ = try snapshot.restore(gpa, img3, small, &report);
    try testing.expectEqual(@as(u32, 20), small.pets.count());
    try testing.expectEqual(@as(u32, 32), small.pets.capacity());
    try testing.expectEqual(gk_world.hash(big), gk_world.hash(small));
}

test "restore failure frees runtime containers inside optionals and unions" {
    // testing.allocator reports a leak if the temporaries are not released.
    const gpa = testing.allocator;
    const R1 = struct { v: u16 = 1000 };
    const R2 = struct { v: u8 = 0 };
    const V1 = struct {
        o: ?TableOf(R1, .runtime, .{ .warn = false }) = null,
        u: union(enum) { none, t: TableOf(R1, .runtime, .{ .warn = false }) } = .none,
    };
    const V2 = struct {
        o: ?TableOf(R2, .runtime, .{ .warn = false }) = null,
        u: union(enum) { none, t: TableOf(R2, .runtime, .{ .warn = false }) } = .none,
    };
    const v1 = try gpa.create(V1);
    defer gpa.destroy(v1);
    v1.* = .{ .o = .{} };
    defer gk_world.memory.releaseRuntime(gpa, v1);
    try v1.o.?.start(gpa, 4);
    _ = try v1.o.?.add(.{});
    const v2 = try gpa.create(V2);
    defer gpa.destroy(v2);
    v2.* = .{};
    const img = try snapshot.writeAlloc(gpa, v1, .{});
    defer gpa.free(img);
    var report: gk_world.RestoreReport = .{};
    try testing.expectError(error.OutOfRange, snapshot.restore(gpa, img, v2, &report));

    v1.u = .{ .t = .{} };
    try v1.u.t.start(gpa, 4);
    v1.o.?.release(gpa);
    v1.o = null;
    _ = try v1.u.t.add(.{});
    const img2 = try snapshot.writeAlloc(gpa, v1, .{});
    defer gpa.free(img2);
    try testing.expectError(error.OutOfRange, snapshot.restore(gpa, img2, v2, &report));
}

test "iterator: spawn counter survives 2^31 spawns" {
    const R = struct { v: u32 = 0 };
    var t: Table(R, 128) = .{};
    for (0..70) |i| _ = try t.add(.{ .v = @intCast(i) });
    t.counter += (1 << 31) + 10;
    var n: u32 = 0;
    var spawned = false;
    var it = t.rows();
    while (it.next()) |_| {
        n += 1;
        if (!spawned) {
            spawned = true;
            _ = try t.add(.{});
        }
    }
    try testing.expectEqual(@as(u32, 70), n);
    t.counter += 1 << 32;
    n = 0;
    spawned = false;
    var it2 = t.rows();
    while (it2.next()) |_| {
        n += 1;
        if (!spawned) {
            spawned = true;
            _ = try t.add(.{});
        }
    }
    try testing.expectEqual(@as(u32, 71), n);
}

test "void union variants round trip in a table" {
    const gpa = testing.allocator;
    const Mode = union(enum) { idle, chase: u32, sleep };
    const R = struct { mode: Mode = .idle, n: u8 = 0 };
    const W = struct { t: Table(R, 8) = .{} };
    try testing.expectEqualStrings("{t:table{mode:union(enum(u2){idle=0,chase=1,sleep=2}){idle:void;chase:u32;sleep:void};n:u8}}", gk_world.registry.signature(W));
    var w: W = .{};
    _ = try w.t.add(.{ .mode = .{ .chase = 9 }, .n = 1 });
    _ = try w.t.add(.{ .mode = .sleep, .n = 2 });
    _ = try w.t.add(.{ .n = 3 });
    const img = try snapshot.writeAlloc(gpa, &w, .{});
    defer gpa.free(img);
    var w2: W = .{};
    var report: gk_world.RestoreReport = .{};
    _ = try snapshot.restore(gpa, img, &w2, &report);
    try testing.expect(report.isClean());
    try testing.expectEqual(gk_world.hash(&w), gk_world.hash(&w2));
    try testing.expectEqual(@as(u32, 9), w2.t.read(w.t.idAt(0).?).?.mode.chase);
    try testing.expect(w2.t.read(w.t.idAt(1).?).?.mode == .sleep);
    try testing.expect(w2.t.read(w.t.idAt(2).?).?.mode == .idle);
    // A void variant migrates to a void variant only.
    const V1 = struct { m: Mode = .sleep };
    const V2 = struct { m: union(enum) { idle, chase: u16, sleep, wake: f32 } = .idle };
    var v1: V1 = .{};
    var v2: V2 = .{};
    try migrate(V1, V2, &v1, &v2, &report);
    try testing.expect(v2.m == .sleep);
    v1.m = .{ .chase = 70000 };
    try testing.expectError(error.OutOfRange, migrate(V1, V2, &v1, &v2, &report));
}

test "App: restore is all or none, and ctx.rng is a by-value stream" {
    const gpa = testing.allocator;
    var a = try App.headless(gpa, .{ .seed = 5 }, Sim);
    defer a.deinit();
    try a.tick(40);
    const img = try a.writeSnapshotAlloc(gpa);
    defer gpa.free(img);
    // The same image without a gk.app state is refused whole.
    const world_only = try snapshot.writeAlloc(gpa, a.world, .{});
    defer gpa.free(world_only);
    var b = try App.headless(gpa, .{ .seed = 9 }, Sim);
    defer b.deinit();
    try b.tick(3);
    const before = b.hash();
    var report: gk_world.RestoreReport = .{};
    try testing.expectError(error.BadImage, b.restore(world_only, &report));
    try testing.expectEqual(before, b.hash());
    try testing.expectEqual(@as(u64, 3), b.tick_count);
    try testing.expectEqual(@as(u64, 9), b.seed);
    try b.restore(img, &report);
    try testing.expectEqual(@as(u64, 40), b.tick_count);
    try testing.expectEqual(@as(u64, 5), b.seed);
    try testing.expectEqual(a.hash(), b.hash());
    // Streams: same seed and name, same sequence; names differ; the context fields follow the tick.
    const ctx: gk_world.Ctx = .{ .seed = 5, .ticks = 60, .hz = 30, .dt = 1.0 / 30.0, .time = 2.0 };
    var r1 = ctx.rng(.loot);
    var r2 = ctx.rng(.loot);
    var r3 = ctx.rng(.combat);
    try testing.expectEqual(r1.next(), r2.next());
    try testing.expect(r1.next() != r3.next());
}

const ExtThing = struct { n: u32 = 0 };
const ExtPlugin = struct {
    pub const State = struct { hits: u32 = 0 };
};

test "Ctx: get reaches what the host's extension registers, by type; a plain run reaches nothing" {
    var thing: ExtThing = .{ .n = 7 };
    var plugin: ExtPlugin.State = .{ .hits = 2 };
    const Host = struct {
        thing: *ExtThing,
        plugin: *ExtPlugin.State,
        fn get(ptr: *anyopaque, id: gk_world.TypeId) ?*anyopaque {
            const h: *@This() = @ptrCast(@alignCast(ptr));
            if (id == gk_world.typeId(ExtThing)) return h.thing;
            if (id == gk_world.typeId(ExtPlugin)) return h.plugin;
            return null;
        }
    };
    var host: Host = .{ .thing = &thing, .plugin = &plugin };
    const ext: gk_world.Ext = .{ .ptr = &host, .get = Host.get };
    const ctx: gk_world.Ctx = .{ .seed = 1, .ext = &ext, .alpha = 0.25, .frame_dt = 0.016 };
    try testing.expect(ctx.get(ExtThing).? == &thing);
    try testing.expect(ctx.get(ExtPlugin).? == &plugin);
    try testing.expect(ctx.get(u32) == null);
    try testing.expectEqual(@as(f32, 0.25), ctx.alpha);
    try testing.expectEqual(@as(f32, 0.016), ctx.frame_dt);
    const plain: gk_world.Ctx = .{ .seed = 1 };
    try testing.expect(plain.get(ExtThing) == null);
    // A headless run given an extension hands it to every hook's Ctx.
    var app = try App.headless(testing.allocator, .{ .seed = 1, .hz = 60, .ext = &ext }, Sim);
    defer app.deinit();
    try testing.expect(app.context().get(ExtThing).? == &thing);
    try testing.expectEqual(@as(u32, 60), app.context().hz);
    try testing.expect(app.context().alpha == 0);
    try testing.expect(app.context().frame_dt == 0);
}

test "world hash: the buffered hasher equals the unbuffered one" {
    var a = try App.headless(testing.allocator, .{ .seed = 11 }, Sim);
    defer a.deinit();
    try a.tick(200);
    var direct = codec.Sink.hashingDirect();
    codec.write(&direct, SimWorld, a.world);
    try testing.expectEqual(direct.finishHash(), a.hash());
    const Big = struct { t: Table(Hero, 3000) = .{}, gold: u64 = 0 };
    const big = try testing.allocator.create(Big);
    defer testing.allocator.destroy(big);
    big.* = .{ .gold = 77 };
    for (0..3000) |i| _ = try big.t.add(.{ .hp = @floatFromInt(i), .level = @intCast(i % 7) });
    var d3 = codec.Sink.hashingDirect();
    codec.write(&d3, Big, big);
    try testing.expect(d3.pos > 4096 * 3); // crosses the 4 KB block several times
    try testing.expectEqual(d3.finishHash(), gk_world.hash(big));
    const empty: SimWorld = .{};
    var d2 = codec.Sink.hashingDirect();
    codec.write(&d2, SimWorld, &empty);
    try testing.expectEqual(d2.finishHash(), gk_world.hash(&empty));
}

test "list: removeCurrent drops a bullet and still visits the row moved in" {
    var l: List(Bullet, 64) = .{};
    for (0..20) |i| _ = try l.push(.{ .life = @intCast(1 + i % 3) });
    var visits: u32 = 0;
    var it = l.rows();
    while (it.next()) |b| {
        visits += 1;
        b.life.* -= 1;
        if (b.life.* == 0) it.removeCurrent();
    }
    // Every bullet is visited once; those that had life 1 are gone (7 of 20: i % 3 == 0 gives 7 rows).
    try testing.expectEqual(@as(u32, 20), visits);
    try testing.expectEqual(@as(u32, 13), l.len());
    for (0..l.len()) |i| try testing.expect(l.get(@intCast(i)).?.life.* > 0);
    // A bullet pushed while iterating is skipped, including when it is moved into a removed slot.
    var again = l.rows();
    var seen: u32 = 0;
    while (again.next()) |b| {
        seen += 1;
        if (seen == 1) _ = try l.push(.{ .life = 1 });
        b.life.* = 0;
        again.removeCurrent();
    }
    try testing.expectEqual(@as(u32, 13), seen);
    try testing.expectEqual(@as(u32, 1), l.len());
    try testing.expectEqual(@as(u16, 1), l.get(0).?.life.*);
}

test "list: the iterator's index follows swap removes" {
    var l: List(Tiny, 16) = .{};
    for (0..6) |i| _ = try l.push(.{ .v = @intCast(i) });
    var it = l.rowsOf(.{.v});
    var order: [8]u32 = undefined;
    var n: usize = 0;
    while (it.next()) |r| {
        try testing.expectEqual(r.v, l.get(it.index()).?.v);
        order[n] = r.v.*;
        n += 1;
        if (r.v.* == 1) it.removeCurrent(); // 5 moves into index 1 and comes next
    }
    try testing.expectEqualSlices(u32, &.{ 0, 1, 5, 2, 3, 4 }, order[0..n]);
}

/// Walk `t` with `it`, removing rows whose `v % 3 == 0`, and check every row live at the start was visited exactly once,
/// in slot order, with `index()` and `id()` naming it.
fn expectRemoveCurrentWalk(t: anytype, it: anytype, live_before: []const u32) !void {
    var visited: [512]u32 = undefined;
    var n: usize = 0;
    while (it.next()) |row| {
        const i = it.index();
        try testing.expect(t.isLive(it.id()));
        try testing.expectEqual(i, it.id().index);
        try testing.expectEqual(t.idAt(i).?, it.id());
        try testing.expect(n == 0 or visited[n - 1] < i);
        visited[n] = i;
        n += 1;
        if (row.v.* % 3 == 0) {
            it.removeCurrent();
            try testing.expect(t.idAt(i) == null);
        }
    }
    try testing.expectEqualSlices(u32, live_before, visited[0..n]);
}

fn liveSlots(t: anytype, out: []u32) []const u32 {
    var n: usize = 0;
    var i: u32 = 0;
    while (i < t.len) : (i += 1) if (t.idAt(i) != null) {
        out[n] = i;
        n += 1;
    };
    return out[0..n];
}

test "table: removeCurrent and index on rows, rowsOf, with and the dense view, across words and layouts" {
    inline for (.{ TableOf(Tiny, 300, .{ .warn = false }), TableOf(Tiny, 300, .{ .layout = .rows, .warn = false }), TableOf(Tiny, .runtime, .{ .layout = .rows, .warn = false }) }) |T| {
        inline for (0..4) |form| {
            var t: T = .{};
            if (T.runtime_capacity) try t.start(testing.allocator, 300);
            defer if (T.runtime_capacity) t.release(testing.allocator);
            var ids: [300]T.Id = undefined;
            for (&ids, 0..) |*id, i| id.* = try t.add(.{ .v = @intCast(i), .flags = .{ .burning = i % 2 == 0 } });
            // Holes, including whole words (64..127) and the first and last slots.
            for (ids, 0..) |id, i| if (i % 7 == 0 or (i >= 64 and i < 128) or i == 299) {
                try testing.expect(t.remove(id));
            };
            var buf: [300]u32 = undefined;
            const before = liveSlots(&t, &buf);
            const live_before = t.count();
            switch (form) {
                0 => {
                    var it = t.rows();
                    try expectRemoveCurrentWalk(&t, &it, before);
                },
                1 => {
                    var it = t.rowsOf(.{.v});
                    try expectRemoveCurrentWalk(&t, &it, before);
                },
                2 => {
                    var it = t.dense();
                    try expectRemoveCurrentWalk(&t, &it, before);
                },
                3 => {
                    var it = t.denseOf(.{.v});
                    try expectRemoveCurrentWalk(&t, &it, before);
                },
                else => unreachable,
            }
            var removed: u32 = 0;
            for (before) |i| {
                if (i % 3 == 0) removed += 1; // v == slot here
            }
            try testing.expectEqual(live_before - removed, t.count());
            var check = t.denseOf(.{.v});
            while (check.next()) |r| try testing.expect(r.v.* % 3 != 0);
            // A filtered iterator removes its current row the same way.
            var burning: u32 = 0;
            var fi = t.rowsOf(.{.v}).with(.{ .burning = true });
            while (fi.next()) |r| {
                try testing.expect(r.v.* % 2 == 0);
                burning += 1;
                fi.removeCurrent();
            }
            var left: u32 = 0;
            var all = t.rows();
            while (all.next()) |r| {
                try testing.expect(!r.flags.burning);
                left += 1;
            }
            try testing.expectEqual(t.count(), left);
            try testing.expect(burning > 0 and left > 0);
        }
    }
}

test "table: removeCurrent then add during rows(): the new row reuses the freed slot and is not visited" {
    var t: Table(Tiny, 8) = .{};
    for (0..4) |i| _ = try t.add(.{ .v = @intCast(i) });
    var seen: [8]u32 = undefined;
    var n: usize = 0;
    var it = t.rows();
    while (it.next()) |r| {
        seen[n] = r.v.*;
        n += 1;
        if (r.v.* == 1) {
            it.removeCurrent();
            const id = try t.add(.{ .v = 50 });
            try testing.expectEqual(@as(u32, 1), id.index);
        }
    }
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3 }, seen[0..n]);
    try testing.expectEqual(@as(u32, 4), t.count());
}

test "table: the dense view's runs cross words and stop at single free slots" {
    const T = TableOf(Tiny, 256, .{ .warn = false });
    inline for (.{ 128, 200, 256 }) |fill| {
        for ([_]?u32{ null, 0, 1, 62, 63, 64, 65, 127, 128, fill - 1 }) |hole| {
            var t: T = .{};
            for (0..fill) |i| _ = try t.add(.{ .v = @intCast(i) });
            if (hole) |h| {
                if (h >= fill) continue;
                try testing.expect(t.remove(t.idAt(h).?));
            }
            var a = t.rowsOf(.{.v});
            var d = t.denseOf(.{.v});
            var n: u32 = 0;
            while (a.next()) |ra| {
                const rd = d.next().?;
                try testing.expectEqual(ra.v.*, rd.v.*);
                try testing.expectEqual(a.index(), d.index());
                n += 1;
            }
            try testing.expect(d.next() == null);
            try testing.expectEqual(t.count(), n);
            // The nested form: a full table is one run, a hole inside it splits it in two.
            var r = t.denseOf(.{.v});
            var b = t.rowsOf(.{.v});
            var nruns: u32 = 0;
            while (r.nextRun()) |run| {
                try testing.expect(run.start < run.end);
                nruns += 1;
                for (run.start..run.end) |i| {
                    const rb = b.next().?;
                    try testing.expectEqual(@as(u32, @intCast(i)), b.index());
                    try testing.expectEqual(rb.v.*, r.row(i).v.*);
                }
            }
            try testing.expect(r.nextRun() == null);
            try testing.expect(b.next() == null);
            const inner = if (hole) |h| h != 0 and h != fill - 1 else false;
            try testing.expectEqual(@as(u32, if (inner) 2 else 1), nruns);
        }
    }
}

test "table: the dense view yields what rows() yields, also when empty, unstarted or const" {
    var t: TableOf(Unit, 200, .{ .warn = false }) = .{};
    var d0 = t.dense();
    try testing.expect(d0.next() == null);
    try testing.expect(d0.next() == null);
    var ids: [200]@TypeOf(t).Id = undefined;
    for (&ids, 0..) |*id, i| id.* = try t.add(.{ .hp = @floatFromInt(i) });
    for (ids, 0..) |id, i| if (i % 5 != 1) {
        _ = t.remove(id);
    };
    var a = t.rows();
    var b = t.dense();
    while (a.next()) |ra| {
        const rb = b.next().?;
        try testing.expectEqual(ra.hp, rb.hp);
        try testing.expectEqual(a.index(), b.index());
        rb.hp.* += 1; // field writes are allowed
    }
    try testing.expect(b.next() == null);
    const ct: *const @TypeOf(t) = &t;
    var sum: f32 = 0;
    var c = ct.denseOf(.{.hp});
    while (c.next()) |r| sum += r.hp.*;
    var want: f32 = 0;
    var all = t.rowsOf(.{.hp});
    while (all.next()) |u| want += u.hp.*;
    try testing.expectEqual(want, sum);
    for (ids) |id| _ = t.remove(id);
    var d1 = t.denseOf(.{.hp});
    try testing.expect(d1.next() == null);

    var d3 = t.denseOf(.{.hp});
    try testing.expect(d3.nextRun() == null);

    var r: TableOf(Tiny, .runtime, .{}) = .{};
    var d2 = r.dense();
    try testing.expect(d2.next() == null);
    var d4 = r.dense();
    try testing.expect(d4.nextRun() == null);
}

// A wide World (about 500 leaf fields over nested structs, arrays and an optional) for the comptime walkers' branch quota:
// `App.headless` (memory.releaseRuntime, hasContainer) and `containerCount` must compile for a game-sized World.
const WideGroup0 = struct { f0: u32 = 0, f1: u32 = 1, f2: u32 = 2, f3: u32 = 3, f4: u32 = 4, f5: u32 = 5, f6: u32 = 6, f7: u32 = 7, f8: u32 = 8, f9: u32 = 9, f10: u32 = 10, f11: u32 = 11, f12: u32 = 12, f13: u32 = 13, f14: u32 = 14, f15: u32 = 15, f16: u32 = 16, f17: u32 = 17, f18: u32 = 18, f19: u32 = 19, f20: u32 = 20, f21: u32 = 21, f22: u32 = 22, f23: u32 = 23, f24: u32 = 24, f25: u32 = 25, f26: u32 = 26, f27: u32 = 27, f28: u32 = 28, f29: u32 = 29, f30: u32 = 30, f31: u32 = 31, f32: u32 = 32, f33: u32 = 33, f34: u32 = 34, f35: u32 = 35, f36: u32 = 36, f37: u32 = 37, f38: u32 = 38, f39: u32 = 39, f40: u32 = 40, f41: u32 = 41, f42: u32 = 42, f43: u32 = 43, f44: u32 = 44, f45: u32 = 45, f46: u32 = 46, f47: u32 = 47, f48: u32 = 48, f49: u32 = 49, f50: u32 = 50, f51: u32 = 51, f52: u32 = 52, f53: u32 = 53, f54: u32 = 54, f55: u32 = 55, f56: u32 = 56, f57: u32 = 57, f58: u32 = 58, f59: u32 = 59, f60: u32 = 60, f61: u32 = 61, f62: u32 = 62, f63: u32 = 63, f64: u32 = 64, f65: u32 = 65, f66: u32 = 66, f67: u32 = 67, f68: u32 = 68, f69: u32 = 69, f70: u32 = 70, f71: u32 = 71, f72: u32 = 72, f73: u32 = 73, f74: u32 = 74, f75: u32 = 75, f76: u32 = 76, f77: u32 = 77, f78: u32 = 78, f79: u32 = 79, };
const WideGroup1 = struct { f0: u32 = 0, f1: u32 = 1, f2: u32 = 2, f3: u32 = 3, f4: u32 = 4, f5: u32 = 5, f6: u32 = 6, f7: u32 = 7, f8: u32 = 8, f9: u32 = 9, f10: u32 = 10, f11: u32 = 11, f12: u32 = 12, f13: u32 = 13, f14: u32 = 14, f15: u32 = 15, f16: u32 = 16, f17: u32 = 17, f18: u32 = 18, f19: u32 = 19, f20: u32 = 20, f21: u32 = 21, f22: u32 = 22, f23: u32 = 23, f24: u32 = 24, f25: u32 = 25, f26: u32 = 26, f27: u32 = 27, f28: u32 = 28, f29: u32 = 29, f30: u32 = 30, f31: u32 = 31, f32: u32 = 32, f33: u32 = 33, f34: u32 = 34, f35: u32 = 35, f36: u32 = 36, f37: u32 = 37, f38: u32 = 38, f39: u32 = 39, f40: u32 = 40, f41: u32 = 41, f42: u32 = 42, f43: u32 = 43, f44: u32 = 44, f45: u32 = 45, f46: u32 = 46, f47: u32 = 47, f48: u32 = 48, f49: u32 = 49, f50: u32 = 50, f51: u32 = 51, f52: u32 = 52, f53: u32 = 53, f54: u32 = 54, f55: u32 = 55, f56: u32 = 56, f57: u32 = 57, f58: u32 = 58, f59: u32 = 59, f60: u32 = 60, f61: u32 = 61, f62: u32 = 62, f63: u32 = 63, f64: u32 = 64, f65: u32 = 65, f66: u32 = 66, f67: u32 = 67, f68: u32 = 68, f69: u32 = 69, f70: u32 = 70, f71: u32 = 71, f72: u32 = 72, f73: u32 = 73, f74: u32 = 74, f75: u32 = 75, f76: u32 = 76, f77: u32 = 77, f78: u32 = 78, f79: u32 = 79, };
const WideGroup2 = struct { f0: u32 = 0, f1: u32 = 1, f2: u32 = 2, f3: u32 = 3, f4: u32 = 4, f5: u32 = 5, f6: u32 = 6, f7: u32 = 7, f8: u32 = 8, f9: u32 = 9, f10: u32 = 10, f11: u32 = 11, f12: u32 = 12, f13: u32 = 13, f14: u32 = 14, f15: u32 = 15, f16: u32 = 16, f17: u32 = 17, f18: u32 = 18, f19: u32 = 19, f20: u32 = 20, f21: u32 = 21, f22: u32 = 22, f23: u32 = 23, f24: u32 = 24, f25: u32 = 25, f26: u32 = 26, f27: u32 = 27, f28: u32 = 28, f29: u32 = 29, f30: u32 = 30, f31: u32 = 31, f32: u32 = 32, f33: u32 = 33, f34: u32 = 34, f35: u32 = 35, f36: u32 = 36, f37: u32 = 37, f38: u32 = 38, f39: u32 = 39, f40: u32 = 40, f41: u32 = 41, f42: u32 = 42, f43: u32 = 43, f44: u32 = 44, f45: u32 = 45, f46: u32 = 46, f47: u32 = 47, f48: u32 = 48, f49: u32 = 49, f50: u32 = 50, f51: u32 = 51, f52: u32 = 52, f53: u32 = 53, f54: u32 = 54, f55: u32 = 55, f56: u32 = 56, f57: u32 = 57, f58: u32 = 58, f59: u32 = 59, f60: u32 = 60, f61: u32 = 61, f62: u32 = 62, f63: u32 = 63, f64: u32 = 64, f65: u32 = 65, f66: u32 = 66, f67: u32 = 67, f68: u32 = 68, f69: u32 = 69, f70: u32 = 70, f71: u32 = 71, f72: u32 = 72, f73: u32 = 73, f74: u32 = 74, f75: u32 = 75, f76: u32 = 76, f77: u32 = 77, f78: u32 = 78, f79: u32 = 79, };
const WideGroup3 = struct { f0: u32 = 0, f1: u32 = 1, f2: u32 = 2, f3: u32 = 3, f4: u32 = 4, f5: u32 = 5, f6: u32 = 6, f7: u32 = 7, f8: u32 = 8, f9: u32 = 9, f10: u32 = 10, f11: u32 = 11, f12: u32 = 12, f13: u32 = 13, f14: u32 = 14, f15: u32 = 15, f16: u32 = 16, f17: u32 = 17, f18: u32 = 18, f19: u32 = 19, f20: u32 = 20, f21: u32 = 21, f22: u32 = 22, f23: u32 = 23, f24: u32 = 24, f25: u32 = 25, f26: u32 = 26, f27: u32 = 27, f28: u32 = 28, f29: u32 = 29, f30: u32 = 30, f31: u32 = 31, f32: u32 = 32, f33: u32 = 33, f34: u32 = 34, f35: u32 = 35, f36: u32 = 36, f37: u32 = 37, f38: u32 = 38, f39: u32 = 39, f40: u32 = 40, f41: u32 = 41, f42: u32 = 42, f43: u32 = 43, f44: u32 = 44, f45: u32 = 45, f46: u32 = 46, f47: u32 = 47, f48: u32 = 48, f49: u32 = 49, f50: u32 = 50, f51: u32 = 51, f52: u32 = 52, f53: u32 = 53, f54: u32 = 54, f55: u32 = 55, f56: u32 = 56, f57: u32 = 57, f58: u32 = 58, f59: u32 = 59, f60: u32 = 60, f61: u32 = 61, f62: u32 = 62, f63: u32 = 63, f64: u32 = 64, f65: u32 = 65, f66: u32 = 66, f67: u32 = 67, f68: u32 = 68, f69: u32 = 69, f70: u32 = 70, f71: u32 = 71, f72: u32 = 72, f73: u32 = 73, f74: u32 = 74, f75: u32 = 75, f76: u32 = 76, f77: u32 = 77, f78: u32 = 78, f79: u32 = 79, };
const WideGroup4 = struct { f0: u32 = 0, f1: u32 = 1, f2: u32 = 2, f3: u32 = 3, f4: u32 = 4, f5: u32 = 5, f6: u32 = 6, f7: u32 = 7, f8: u32 = 8, f9: u32 = 9, f10: u32 = 10, f11: u32 = 11, f12: u32 = 12, f13: u32 = 13, f14: u32 = 14, f15: u32 = 15, f16: u32 = 16, f17: u32 = 17, f18: u32 = 18, f19: u32 = 19, f20: u32 = 20, f21: u32 = 21, f22: u32 = 22, f23: u32 = 23, f24: u32 = 24, f25: u32 = 25, f26: u32 = 26, f27: u32 = 27, f28: u32 = 28, f29: u32 = 29, f30: u32 = 30, f31: u32 = 31, f32: u32 = 32, f33: u32 = 33, f34: u32 = 34, f35: u32 = 35, f36: u32 = 36, f37: u32 = 37, f38: u32 = 38, f39: u32 = 39, f40: u32 = 40, f41: u32 = 41, f42: u32 = 42, f43: u32 = 43, f44: u32 = 44, f45: u32 = 45, f46: u32 = 46, f47: u32 = 47, f48: u32 = 48, f49: u32 = 49, f50: u32 = 50, f51: u32 = 51, f52: u32 = 52, f53: u32 = 53, f54: u32 = 54, f55: u32 = 55, f56: u32 = 56, f57: u32 = 57, f58: u32 = 58, f59: u32 = 59, f60: u32 = 60, f61: u32 = 61, f62: u32 = 62, f63: u32 = 63, f64: u32 = 64, f65: u32 = 65, f66: u32 = 66, f67: u32 = 67, f68: u32 = 68, f69: u32 = 69, f70: u32 = 70, f71: u32 = 71, f72: u32 = 72, f73: u32 = 73, f74: u32 = 74, f75: u32 = 75, f76: u32 = 76, f77: u32 = 77, f78: u32 = 78, f79: u32 = 79, };
const WideGroup5 = struct { f0: u32 = 0, f1: u32 = 1, f2: u32 = 2, f3: u32 = 3, f4: u32 = 4, f5: u32 = 5, f6: u32 = 6, f7: u32 = 7, f8: u32 = 8, f9: u32 = 9, f10: u32 = 10, f11: u32 = 11, f12: u32 = 12, f13: u32 = 13, f14: u32 = 14, f15: u32 = 15, f16: u32 = 16, f17: u32 = 17, f18: u32 = 18, f19: u32 = 19, f20: u32 = 20, f21: u32 = 21, f22: u32 = 22, f23: u32 = 23, f24: u32 = 24, f25: u32 = 25, f26: u32 = 26, f27: u32 = 27, f28: u32 = 28, f29: u32 = 29, f30: u32 = 30, f31: u32 = 31, f32: u32 = 32, f33: u32 = 33, f34: u32 = 34, f35: u32 = 35, f36: u32 = 36, f37: u32 = 37, f38: u32 = 38, f39: u32 = 39, f40: u32 = 40, f41: u32 = 41, f42: u32 = 42, f43: u32 = 43, f44: u32 = 44, f45: u32 = 45, f46: u32 = 46, f47: u32 = 47, f48: u32 = 48, f49: u32 = 49, f50: u32 = 50, f51: u32 = 51, f52: u32 = 52, f53: u32 = 53, f54: u32 = 54, f55: u32 = 55, f56: u32 = 56, f57: u32 = 57, f58: u32 = 58, f59: u32 = 59, f60: u32 = 60, f61: u32 = 61, f62: u32 = 62, f63: u32 = 63, f64: u32 = 64, f65: u32 = 65, f66: u32 = 66, f67: u32 = 67, f68: u32 = 68, f69: u32 = 69, f70: u32 = 70, f71: u32 = 71, f72: u32 = 72, f73: u32 = 73, f74: u32 = 74, f75: u32 = 75, f76: u32 = 76, f77: u32 = 77, f78: u32 = 78, f79: u32 = 79, };
const WideWorld = struct {
    g0: WideGroup0 = .{},
    g1: WideGroup1 = .{},
    g2: WideGroup2 = .{},
    g3: WideGroup3 = .{},
    g4: WideGroup4 = .{},
    g5: WideGroup5 = .{},
    pair: [2]WideGroup0 = .{ .{}, .{} },
    maybe: ?WideGroup1 = null,
    units: Table(Unit, 16) = .{},
    gold: u64 = 0,
};

const WideSim = struct {
    pub const World = WideWorld;
    pub const config = .{ .hz = 30 };

    pub fn start(world: *World, _: *gk_world.Ctx) !void {
        _ = try world.units.add(.{});
    }

    pub fn tick(world: *World, _: *gk_world.Ctx) !void {
        world.gold += world.g5.f79;
    }
};

test "a game-sized World compiles under the walkers' branch quota" {
    var app = try App.headless(testing.allocator, .{ .seed = 1 }, WideSim);
    defer app.deinit();
    try app.tick(2);
    try testing.expectEqual(@as(u64, 158), app.world.gold);
    try testing.expectEqual(@as(usize, 1), gk_world.memory.containerCount(WideWorld));
}

test "Ctx.world: the headless App's Ctx carries its World, typed" {
    const G = struct {
        pub const World = struct { n: u32 = 0 };
        pub fn start(world: *World, ctx: *gk_world.Ctx) !void {
            if (ctx.world(World) != world) return error.WrongWorld;
        }
        pub fn tick(_: *World, ctx: *gk_world.Ctx) !void {
            ctx.world(World).n += 1;
        }
    };
    var app = try gk_world.App.headless(testing.allocator, .{}, G);
    defer app.deinit();
    try app.tick(4);
    try testing.expectEqual(@as(u32, 4), app.world.n);
    // A Ctx not made by an App has none.
    const bare: gk_world.Ctx = .{ .seed = 1 };
    try testing.expect(bare.world_ptr == null);
}

test "codec.invalidValue: a garbage union tag, enum value and bool byte are rejected, legal ones pass" {
    const Kind = enum(u8) { a, b, c };
    const Open = enum(u8) { a, b, _ };
    const U = union(enum(u8)) { a: u32, b: void, c: Kind };
    var u: U = .{ .c = .b };
    try testing.expectEqual(@as(?u64, null), codec.invalidValue(U, &u));
    u = .{ .b = {} };
    try testing.expectEqual(@as(?u64, null), codec.invalidValue(U, &u));
    @memset(std.mem.asBytes(&u), 0xaa); // what an undefined slot holds in Debug
    try testing.expectEqual(@as(?u64, 0xaa), codec.invalidValue(U, &u));

    var k: Kind = .c;
    try testing.expectEqual(@as(?u64, null), codec.invalidValue(Kind, &k));
    std.mem.asBytes(&k)[0] = 3;
    try testing.expectEqual(@as(?u64, 3), codec.invalidValue(Kind, &k));
    // A non-exhaustive enum has no illegal value.
    var o: Open = .a;
    std.mem.asBytes(&o)[0] = 0xaa;
    try testing.expectEqual(@as(?u64, null), codec.invalidValue(Open, &o));

    var b = false;
    try testing.expectEqual(@as(?u64, null), codec.invalidValue(bool, &b));
    b = true;
    try testing.expectEqual(@as(?u64, null), codec.invalidValue(bool, &b));
    std.mem.asBytes(&b)[0] = 2;
    try testing.expectEqual(@as(?u64, 2), codec.invalidValue(bool, &b));
    // Other types are always legal.
    const x: u32 = 0xaaaaaaaa;
    try testing.expectEqual(@as(?u64, null), codec.invalidValue(u32, &x));
}

test "memory walk checks a union tag before it switches (GKIT-63): a legal tag is walked, an undefined one is what the check rejects" {
    const W = struct {
        u: union(enum(u8)) { none, t: TableOf(Tiny, 4, .{ .warn = false }) } = .none,
    };
    const w = try testing.allocator.create(W);
    defer testing.allocator.destroy(w);
    w.* = .{ .u = .{ .t = .{} } };
    var out: [gk_world.containerCount(W)]gk_world.MemoryEntry = undefined;
    try testing.expectEqualStrings("u.t", gk_world.memoryReport(w, &out)[0].path);
    // `walk` runs `codec.assertValid` on the union first: in a safety build the garbage tag below panics with
    // "gk_world: invalid tag 0xaa in union ..." instead of reaching the switch. A panic cannot be caught in-process, so
    // the test pins the predicate the guard uses, on this World's own union.
    @memset(std.mem.asBytes(&w.u), 0xaa);
    try testing.expectEqual(@as(?u64, 0xaa), codec.invalidValue(@TypeOf(w.u), &w.u));
}
