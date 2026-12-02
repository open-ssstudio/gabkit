//! gk_world.save: the format, a round trip over every type tag, marks, the migration matrix, damage fuzzing and
//! allocation bounds.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const json = std.json;
const gk = @import("root.zig");
const save = gk.save;
const Table = gk.Table;
const TableOf = gk.TableOf;
const List = gk.List;
const ListOf = gk.ListOf;
const FixedString = @import("gk_collections").FixedString;
const Rng = @import("gk_rng").Rng;

/// Counts bytes and calls through `child`: the live total, its peak and the number of allocations.
const Counting = struct {
    child: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,
    count: usize = 0,

    fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn grew(self: *Counting, old: usize, new: usize) void {
        self.live = self.live - old + new;
        self.peak = @max(self.peak, self.live);
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(len, a, ra) orelse return null;
        self.count += 1;
        self.grew(0, len);
        return p;
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(m, a, n, ra)) return false;
        self.grew(m.len, n);
        return true;
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(m, a, n, ra) orelse return null;
        self.count += 1;
        self.grew(m.len, n);
        return p;
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.child.rawFree(m, a, ra);
        self.grew(m.len, 0);
    }
};

fn parse(a: std.mem.Allocator, text: []const u8) !json.Value {
    return json.parseFromSliceLeaky(json.Value, a, text, .{ .parse_numbers = false });
}

fn writeAlloc(gpa: std.mem.Allocator, world: anytype) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try save.write(world, &aw.writer);
    return aw.toOwnedSlice();
}

// -- the format -------------------------------------------------------------------------------------------------------

const Phase = enum(u8) { idle, choosing, fighting };
const Battle = struct { wave: u32 = 0, phase: Phase = .idle, boss: ?u8 = null };
const Foe = struct { hp: u16 = 0 };
const Bolt = struct { dmg: u8 = 0 };
const Shot = union(enum) { bolt: Bolt, fizzle };
const FormatWorld = struct {
    pub const save = .{ .battle, .units, .shots };
    battle: Battle = .{},
    units: Table(Foe, 8) = .{},
    shots: List(Shot, 4) = .{},
    flow: [4]f32 = @splat(1), // derived: not saved
};

fn formatWorld(w: *FormatWorld) !void {
    w.battle = .{ .wave = 12, .phase = .choosing };
    _ = try w.units.add(.{ .hp = 40 });
    _ = try w.units.add(.{ .hp = 9 });
    var c = try w.units.add(.{ .hp = 1 });
    _ = try w.units.add(.{ .hp = 70 });
    // Slot 2 freed twice: generation 3, on the free list.
    _ = w.units.remove(c);
    c = try w.units.add(.{ .hp = 2 });
    _ = w.units.remove(c);
    _ = try w.shots.push(.{ .bolt = .{ .dmg = 5 } });
    _ = try w.shots.push(.fizzle);
    w.flow = @splat(9);
}

test "save format: canonical, minified, fields in declaration order" {
    var w: FormatWorld = .{};
    try formatWorld(&w);
    var buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try save.write(&w, &out);
    try testing.expectEqualStrings(
        "{\"battle\":{\"wave\":12,\"phase\":\"choosing\",\"boss\":null}," ++
            "\"units\":{\"len\":4,\"free\":[2],\"gen\":[1,1,3,1],\"rows\":[{\"hp\":40},{\"hp\":9},{\"hp\":70}]}," ++
            "\"shots\":[{\"tag\":\"bolt\",\"value\":{\"dmg\":5}},{\"tag\":\"fizzle\"}]}",
        out.buffered(),
    );
    try testing.expectEqualStrings(
        "{battle:{wave:u32;phase:enum(u8){idle=0,choosing=1,fighting=2};boss:?u8};units:table{hp:u16};shots:listunion(enum(u1){bolt=0,fizzle=1}){bolt:{dmg:u8};fizzle:void}}",
        save.signature(FormatWorld),
    );
}

test "save write allocates nothing and reports a full writer" {
    var w: FormatWorld = .{};
    try formatWorld(&w);
    var counting: Counting = .{ .child = testing.allocator };
    var aw: std.Io.Writer.Allocating = try .initCapacity(counting.allocator(), 4096);
    defer aw.deinit();
    const before = counting.count;
    try save.write(&w, &aw.writer);
    try testing.expectEqual(before, counting.count);

    var small: [16]u8 = undefined;
    var out: std.Io.Writer = .fixed(&small);
    try testing.expectError(error.WriteFailed, save.write(&w, &out));
}

test "save load: ids, the free list and the next spawn slot survive; unsaved fields keep the live value" {
    const gpa = testing.allocator;
    var w: FormatWorld = .{};
    try formatWorld(&w);
    const text = try writeAlloc(gpa, &w);
    defer gpa.free(text);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const v = try parse(arena.allocator(), text);

    var b: FormatWorld = .{};
    b.flow = @splat(3);
    var report: gk.RestoreReport = .{};
    try save.apply(gpa, v, &b, &report, .{});
    try testing.expect(report.isClean());
    try testing.expectEqual(gk.hash(&w.units), gk.hash(&b.units));
    try testing.expectEqual(@as(f32, 3), b.flow[0]);
    // The next spawn reuses slot 2 at generation 3, as in the saved World.
    const id = try b.units.add(.{});
    try testing.expectEqual(@as(u32, 2), id.index);
    try testing.expectEqual(@as(u32, 3), id.generation);
    const id2 = try w.units.add(.{});
    try testing.expect(id.eql(id2));
}

// -- every type tag ---------------------------------------------------------------------------------------------------

const Open = enum(u16) { one = 1, two = 2, _ };
const Flags = packed struct(u8) { burning: bool = false, frozen: bool = false, _pad: u6 = 0 };
const Packed = packed struct(u16) { a: u4 = 0, b: u12 = 0 };
const Hero = struct { hp: u16 = 10, name: FixedString(12) = .{} };
const Heroes = Table(Hero, 8);
const Beam = union(enum) { bolt: Bolt, fizzle, beam: f32 };
const Unit = struct {
    pub const save_skip = .{.cache};
    hp: i32 = 10,
    target: ?Heroes.Id = null,
    flags: Flags = .{},
    cache: [4]f32 = @splat(7),
};
const Inner = struct { x: u5 = 0, y: f16 = 0 };
const Deep = struct { v: u8 = 3 };
const Nested = struct { deep: Deep = .{} };

const Everything = struct {
    pub const save = .all;
    b: bool = false,
    small: u5 = 0,
    neg: i64 = 0,
    big: u64 = 0,
    h: f16 = 0,
    f: f32 = 0,
    d: f64 = 0,
    inf: f32 = 0,
    phase: Phase = .idle,
    open: Open = .one,
    flags: Flags = .{},
    pk: Packed = .{},
    vec: @Vector(3, i16) = @splat(0),
    bools: @Vector(2, bool) = @splat(false),
    arr: [3]Inner = @splat(.{}),
    opt: ?Inner = null,
    opt_none_id: ?Heroes.Id = null,
    id: Heroes.Id = .{},
    none_id: Heroes.Id = .{},
    shot: Beam = .fizzle,
    beam: Beam = .fizzle,
    name: FixedString(24) = .{},
    rng: Rng = .{},
    heroes: Heroes = .{},
    units: TableOf(Unit, 6, .{ .layout = .rows }) = .{},
    shots: List(Beam, 8) = .{},
    flags_list: List(Flags, 4) = .{},
    rt_heroes: TableOf(Hero, .runtime, .{ .warn = false }) = .{},
    rt_list: ListOf(Inner, .runtime, .{ .warn = false }) = .{},
    nested: Nested = .{},
};

fn startEverything(w: *Everything, gpa: std.mem.Allocator) !void {
    w.* = .{};
    try w.rt_heroes.start(gpa, 5);
    try w.rt_list.start(gpa, 4);
}

fn fillEverything(w: *Everything) !void {
    w.b = true;
    w.small = 31;
    w.neg = std.math.minInt(i64);
    w.big = std.math.maxInt(u64);
    w.h = 0.1;
    w.f = std.math.nan(f32);
    w.d = 1.0 / 3.0;
    w.inf = -std.math.inf(f32);
    w.phase = .fighting;
    w.open = @enumFromInt(77);
    w.flags = .{ .frozen = true };
    w.pk = .{ .a = 9, .b = 4000 };
    w.vec = .{ 1, -2, 3 };
    w.bools = .{ true, false };
    w.arr[1] = .{ .x = 17, .y = -2.5 };
    w.opt = .{ .x = 3, .y = 1e-3 };
    w.opt_none_id = Heroes.Id.none; // present, but none
    const a = try w.heroes.add(.{ .hp = 1 });
    const b = try w.heroes.add(.{ .hp = 2 });
    const c = try w.heroes.add(.{ .hp = 3 });
    const d = try w.heroes.add(.{ .hp = 4, .name = try .init("Mög \"x\"\n\\") });
    _ = w.heroes.remove(b);
    _ = w.heroes.remove(c);
    _ = try w.heroes.add(.{ .hp = 5 }); // slot 2 again, generation 2
    _ = w.heroes.remove(d);
    w.id = a;
    _ = try w.units.add(.{ .hp = -7, .target = a, .flags = .{ .burning = true } });
    _ = try w.units.add(.{ .hp = 8 });
    _ = try w.shots.push(.{ .bolt = .{ .dmg = 5 } });
    _ = try w.shots.push(.fizzle);
    _ = try w.shots.push(.{ .beam = 0.25 });
    _ = try w.flags_list.push(.{ .burning = true });
    w.shot = .{ .bolt = .{ .dmg = 250 } };
    w.beam = .{ .beam = 1e30 };
    try w.name.set("Mög \"x\"\n\\\x01");
    w.rng = Rng.init(42);
    _ = w.rng.next();
    _ = try w.rt_heroes.add(.{ .hp = 11 });
    const r = try w.rt_heroes.add(.{ .hp = 12 });
    _ = w.rt_heroes.remove(r);
    _ = try w.rt_list.push(.{ .x = 2, .y = 0.5 });
    w.nested.deep.v = 9;
}

test "save round trip: every type tag, same hash, same bytes" {
    const gpa = testing.allocator;
    const a = try gpa.create(Everything);
    defer gpa.destroy(a);
    try startEverything(a, gpa);
    defer gk.memory.releaseRuntime(gpa, a);
    try fillEverything(a);
    const text = try writeAlloc(gpa, a);
    defer gpa.free(text);

    const b = try gpa.create(Everything);
    defer gpa.destroy(b);
    try startEverything(b, gpa);
    defer gk.memory.releaseRuntime(gpa, b);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var report: gk.RestoreReport = .{};
    try save.apply(gpa, try parse(arena.allocator(), text), b, &report, .{});
    try testing.expect(report.isClean());
    try testing.expectEqual(gk.hash(a), gk.hash(b));
    const again = try writeAlloc(gpa, b);
    defer gpa.free(again);
    try testing.expectEqualStrings(text, again);

    try testing.expect(std.mem.indexOf(u8, text, "\"f\":\"nan\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"inf\":\"-inf\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"open\":77") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"big\":18446744073709551615") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"opt_none_id\":{\"index\":4294967295,\"generation\":0}") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"none_id\":null") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"flags\":{\"burning\":false,\"frozen\":true}") != null);
    try testing.expect(std.mem.indexOf(u8, text, "cache") == null); // save_skip
}

test "save: text that is not UTF-8 is written as U+FFFD and stays valid JSON" {
    const W = struct {
        pub const save = .all;
        name: FixedString(8) = .{},
    };
    var w: W = .{};
    try w.name.set("a\xffb\xc3");
    var buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try save.write(&w, &out);
    try testing.expectEqualStrings("{\"name\":\"a\\ufffdb\\ufffd\"}", out.buffered());
}

// -- marks ------------------------------------------------------------------------------------------------------------

const SkipRow = struct {
    pub const save_skip = .{ .cache, "scratch" };
    x: u8 = 0,
    cache: u32 = 5,
    scratch: f32 = 1,
};
const Marked = struct {
    pub const save = .{ .rows, .a };
    a: u8 = 0,
    b: u16 = 0,
    rows: Table(SkipRow, 4) = .{},
};

test "save marks: `save` picks top-level fields, `save_skip` trims nested types" {
    const gpa = testing.allocator;
    try testing.expectEqualStrings("{a:u8;rows:table{x:u8}}", save.signature(Marked));
    try testing.expectEqual(@as(usize, 2), save.fields(Marked).len);
    var w: Marked = .{ .a = 1, .b = 2 };
    _ = try w.rows.add(.{ .x = 3, .cache = 9, .scratch = 2 });
    const text = try writeAlloc(gpa, &w);
    defer gpa.free(text);
    try testing.expectEqualStrings("{\"a\":1,\"rows\":{\"len\":1,\"free\":[],\"gen\":[1],\"rows\":[{\"x\":3}]}}", text);

    var b: Marked = .{ .b = 77 };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var report: gk.RestoreReport = .{};
    try save.apply(gpa, try parse(arena.allocator(), text), &b, &report, .{});
    try testing.expectEqual(@as(u8, 1), b.a);
    try testing.expectEqual(@as(u16, 77), b.b); // not saved: the live value stays
    const row = b.rows.read(.{ .index = 0, .generation = 1 }).?;
    try testing.expectEqual(@as(u8, 3), row.x);
    try testing.expectEqual(@as(u32, 5), row.cache); // skipped: the row default
}

// -- migration ------------------------------------------------------------------------------------------------------

const Mode1 = enum { a, b, c };
const Mode2 = enum { a, c };
const Shot1 = union(enum) { bolt: Bolt, gone: u8, fizzle };
const Shot2 = union(enum) { bolt: Bolt, fizzle };
const Row1 = struct { hp: u16 = 0 };
const Row2 = struct { hp: i8 = 0, armor: u8 = 4 };

const Mig1 = struct {
    pub const save = .all;
    hp: u16 = 0,
    old_name: u8 = 0,
    gone: u8 = 0,
    ratio: f32 = 0,
    big: u32 = 0,
    mode: Mode1 = .a,
    frac: f32 = 0,
    shot: Shot1 = .fizzle,
    flag: bool = false,
    items: List(u8x, 8) = .{},
    rows: Table(Row1, 8) = .{},
    many: Table(Row1, 8) = .{},
};
const u8x = struct { v: u8 = 0 };

fn mig1Text(gpa: std.mem.Allocator) ![]u8 {
    var w: Mig1 = .{ .hp = 60000, .old_name = 4, .gone = 1, .ratio = 3, .big = 300, .mode = .b, .frac = 2.5, .shot = .{ .gone = 1 }, .flag = true };
    for (0..3) |i| _ = try w.items.push(.{ .v = @intCast(i) });
    _ = try w.rows.add(.{ .hp = 1 });
    _ = try w.rows.add(.{ .hp = 500 });
    for (0..5) |_| _ = try w.many.add(.{ .hp = 2 });
    return writeAlloc(gpa, &w);
}

/// Mig1 read by a later build: every field migrates by name.
const Clean = struct {
    pub const save = .all;
    pub const renamed = .{ .new_name = "old_name" };
    hp: u32 = 0, // widened
    new_name: u8 = 0, // renamed
    added: u8 = 77, // keeps its start value
    ratio: u16 = 0, // float to int, whole
    many: Table(Row1, 8) = .{},
};

test "save migration: rename, widen, add, drop and whole floats migrate by name" {
    const gpa = testing.allocator;
    const text = try mig1Text(gpa);
    defer gpa.free(text);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const v = try parse(arena.allocator(), text);
    for ([_]save.OnFieldError{ .fail, .default }) |mode| {
        var w: Clean = .{};
        var report: gk.RestoreReport = .{};
        try save.apply(gpa, v, &w, &report, .{ .on_field_error = mode });
        try testing.expectEqual(@as(u32, 60000), w.hp);
        try testing.expectEqual(@as(u8, 4), w.new_name);
        try testing.expectEqual(@as(u8, 77), w.added);
        try testing.expectEqual(@as(u16, 3), w.ratio);
        try testing.expectEqual(@as(u32, 5), w.many.count());
        try testing.expect(report.renamed.contains("Clean.old_name -> new_name"));
        try testing.expect(report.added.contains("Clean.added"));
        try testing.expect(report.dropped.contains("Clean.gone"));
        try testing.expect(report.dropped.contains("Clean.rows"));
        try testing.expectEqual(@as(u32, 0), report.reset.count);
    }
    // A float written as a whole number reads as one; a float form converts when it is whole.
    var w: Clean = .{};
    var report: gk.RestoreReport = .{};
    try save.apply(gpa, try parse(arena.allocator(), "{\"ratio\":1e2,\"hp\":7.0}"), &w, &report, .{});
    try testing.expectEqual(@as(u16, 100), w.ratio);
    try testing.expectEqual(@as(u32, 7), w.hp);
    try testing.expect(report.converted.contains("Clean.ratio"));
    try testing.expect(report.converted.contains("Clean.hp"));
}

/// `W` holds one field the Mig1 save cannot fill: `.fail` fails with `err` at `failed` and leaves the World as it
/// was; `.default` keeps the start value and lists `failed`'s field in `reset`.
fn expectFieldFailure(comptime W: type, text: []const u8, err: anyerror, failed: []const u8, reset: []const u8) !void {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const v = try parse(arena.allocator(), text);

    var w: W = .{};
    const before = gk.hash(&w);
    var report: gk.RestoreReport = .{};
    try testing.expectError(err, save.apply(gpa, v, &w, &report, .{}));
    try testing.expectEqualStrings(failed, report.failedPath());
    try testing.expectEqual(before, gk.hash(&w));

    try save.apply(gpa, v, &w, &report, .{ .on_field_error = .default });
    try testing.expect(report.reset.contains(reset));
    try testing.expectEqual(@as(usize, 0), report.failed_len);
}

const BigOut = struct {
    pub const save = .all;
    big: u8 = 5,
};
const ModeOut = struct {
    pub const save = .all;
    mode: Mode2 = .c,
};
const FracOut = struct {
    pub const save = .all;
    frac: i32 = 6,
};
const ShotOut = struct {
    pub const save = .all;
    shot: Shot2 = .{ .bolt = .{ .dmg = 3 } },
};
const FlagOut = struct {
    pub const save = .all;
    flag: u8 = 2,
};
const ItemsOut = struct {
    pub const save = .all;
    items: List(u8x, 2) = .{},
};
const ManyOut = struct {
    pub const save = .all;
    many: Table(Row1, 4) = .{},
};
const RowsOut = struct {
    pub const save = .all;
    rows: Table(Row2, 8) = .{},
};

test "save migration matrix: each failure under .fail and .default" {
    const gpa = testing.allocator;
    const text = try mig1Text(gpa);
    defer gpa.free(text);
    try expectFieldFailure(BigOut, text, error.OutOfRange, "BigOut.big", "BigOut.big");
    try expectFieldFailure(ModeOut, text, error.UnknownVariant, "ModeOut.mode.?", "ModeOut.mode");
    try expectFieldFailure(FracOut, text, error.OutOfRange, "FracOut.frac", "FracOut.frac");
    try expectFieldFailure(ShotOut, text, error.UnknownVariant, "ShotOut.shot.?", "ShotOut.shot");
    try expectFieldFailure(FlagOut, text, error.TypeChanged, "FlagOut.flag", "FlagOut.flag");
    try expectFieldFailure(ItemsOut, text, error.CapacityExceeded, "ItemsOut.items", "ItemsOut.items");
    try expectFieldFailure(ManyOut, text, error.CapacityExceeded, "ManyOut.many", "ManyOut.many");
    try expectFieldFailure(RowsOut, text, error.OutOfRange, "RowsOut.rows.Row2.hp", "RowsOut.rows.Row2.hp");

    // Under .default the failed fields keep their start values; the row field that did not fit takes its default.
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const v = try parse(arena.allocator(), text);
    var report: gk.RestoreReport = .{};
    var big: BigOut = .{};
    try save.apply(gpa, v, &big, &report, .{ .on_field_error = .default });
    try testing.expectEqual(@as(u8, 5), big.big);
    var shot: ShotOut = .{};
    try save.apply(gpa, v, &shot, &report, .{ .on_field_error = .default });
    try testing.expectEqual(@as(u8, 3), shot.shot.bolt.dmg);
    var rows: RowsOut = .{};
    try save.apply(gpa, v, &rows, &report, .{ .on_field_error = .default });
    try testing.expectEqual(@as(u32, 2), rows.rows.count());
    try testing.expectEqual(@as(i8, 1), rows.rows.read(.{ .index = 0, .generation = 1 }).?.hp);
    try testing.expectEqual(@as(i8, 0), rows.rows.read(.{ .index = 1, .generation = 1 }).?.hp);
    try testing.expectEqual(@as(u8, 4), rows.rows.read(.{ .index = 1, .generation = 1 }).?.armor);
    var items: ItemsOut = .{};
    _ = try items.items.push(.{ .v = 9 });
    try save.apply(gpa, v, &items, &report, .{ .on_field_error = .default });
    try testing.expectEqual(@as(u32, 1), items.items.len());
    try testing.expectEqual(@as(u8, 9), items.items.read(0).?.v);
}

// -- damage ---------------------------------------------------------------------------------------------------------

fn expectCorrupt(text: []const u8, failed: []const u8) !void {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var w: FormatWorld = .{};
    try formatWorld(&w);
    const before = gk.hash(&w);
    var report: gk.RestoreReport = .{};
    try testing.expectError(error.CorruptData, save.apply(gpa, try parse(arena.allocator(), text), &w, &report, .{ .on_field_error = .default }));
    try testing.expectEqualStrings(failed, report.failedPath());
    try testing.expectEqual(before, gk.hash(&w));
}

test "save damage: table structure is checked, the World is unchanged" {
    const head = "{\"battle\":{},\"shots\":[],\"units\":";
    try expectCorrupt(head ++ "{\"len\":2,\"free\":[],\"gen\":[1,0],\"rows\":[{},{}]}}", "FormatWorld.units"); // generation 0
    try expectCorrupt(head ++ "{\"len\":2,\"free\":[1,1],\"gen\":[1,1],\"rows\":[]}}", "FormatWorld.units"); // listed twice
    try expectCorrupt(head ++ "{\"len\":2,\"free\":[2],\"gen\":[1,1],\"rows\":[{}]}}", "FormatWorld.units"); // out of range
    try expectCorrupt(head ++ "{\"len\":2,\"free\":[],\"gen\":[1,1],\"rows\":[{}]}}", "FormatWorld.units"); // row count
    try expectCorrupt(head ++ "{\"len\":2,\"free\":[],\"gen\":[1],\"rows\":[{},{}]}}", "FormatWorld.units"); // gen count
    try expectCorrupt(head ++ "{\"len\":-1,\"free\":[],\"gen\":[],\"rows\":[]}}", "FormatWorld.units");
    try expectCorrupt(head ++ "{\"free\":[],\"gen\":[],\"rows\":[]}}", "FormatWorld.units");
    try expectCorrupt(head ++ "{\"len\":0,\"free\":{},\"gen\":[],\"rows\":[]}}", "FormatWorld.units");
    try expectCorrupt("[]", "FormatWorld");
}

test "save damage fuzz: 10k seeded edits never panic, leave the World unchanged on error and allocate within bounds" {
    const gpa = testing.allocator;
    const base = try gpa.create(Everything);
    defer gpa.destroy(base);
    try startEverything(base, gpa);
    defer gk.memory.releaseRuntime(gpa, base);
    try fillEverything(base);
    const text = try writeAlloc(gpa, base);
    defer gpa.free(text);
    const good = gk.hash(base);

    var counting: Counting = .{ .child = gpa };
    const cgpa = counting.allocator();
    const w = try gpa.create(Everything);
    defer gpa.destroy(w);
    try startEverything(w, cgpa);
    defer gk.memory.releaseRuntime(cgpa, w);
    try fillEverything(w);

    var rng = Rng.init(0x5a7e);
    var edited: std.ArrayList(u8) = .empty;
    defer edited.deinit(gpa);
    const alphabet = "0123456789-+.eE\"{}[],:tfnul \\x";
    var applied: usize = 0;
    var peak: usize = 0;
    for (0..10_000) |n| {
        edited.clearRetainingCapacity();
        try edited.appendSlice(gpa, text);
        const edits = 1 + rng.below(4);
        for (0..edits) |_| {
            if (edited.items.len == 0) break;
            const at = rng.below(@intCast(edited.items.len));
            switch (rng.below(4)) {
                0 => edited.items[at] = alphabet[rng.below(alphabet.len)],
                1 => _ = edited.orderedRemove(at),
                2 => try edited.insert(gpa, at, alphabet[rng.below(alphabet.len)]),
                else => {
                    // Repeat a digit run: big numbers and long arrays.
                    const len = @min(edited.items.len - at, 1 + rng.below(8));
                    var copy: [8]u8 = undefined;
                    @memcpy(copy[0..len], edited.items[at..][0..len]);
                    try edited.insertSlice(gpa, at, copy[0..len]);
                },
            }
        }
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const v = parse(arena.allocator(), edited.items) catch continue;
        const mode: save.OnFieldError = if (n % 2 == 0) .fail else .default;
        const before = gk.hash(w);
        var report: gk.RestoreReport = .{};
        const live_before = counting.live;
        counting.peak = live_before;
        if (save.apply(cgpa, v, w, &report, .{ .on_field_error = mode })) {
            applied += 1;
        } else |_| try testing.expectEqual(before, gk.hash(w));
        try testing.expectEqual(live_before, counting.live); // the scratch World and its storage are given back
        peak = @max(peak, counting.peak - live_before);
        // Back to the good World for the next edit.
        if (gk.hash(w) != good) {
            try save.apply(cgpa, try parse(arena.allocator(), text), w, &report, .{});
            try testing.expectEqual(good, gk.hash(w));
        }
    }
    // One scratch World plus its runtime containers, never more, whatever the input.
    const rt_bytes = 5 * (@sizeOf(Hero) + 16) + 8 + 4 * @sizeOf(Inner);
    try testing.expect(peak <= @sizeOf(Everything) + rt_bytes + 512);
    try testing.expect(applied > 0);
}

test "save: NaN keeps its sign across a load, so a runtime 0/0 resumes with the same hash" {
    const gpa = testing.allocator;
    const W = struct {
        pub const save = .all;
        a: f32 = 0,
        b: f64 = 0,
        c: f32 = 0,
        d: f32 = 0,
        e: f64 = 0,
    };
    var zero: f32 = 0;
    std.mem.doNotOptimizeAway(&zero);
    var zero64: f64 = 0;
    std.mem.doNotOptimizeAway(&zero64);
    var w: W = .{
        .a = zero / zero,
        .b = zero64 / zero64,
        .c = std.math.nan(f32),
        .d = -std.math.nan(f32),
        .e = -std.math.nan(f64),
    };
    try testing.expect(std.math.isNan(w.a) and std.math.isNan(w.b));
    // x86 makes 0/0 the "real indefinite" NaN, sign bit set; aarch64 makes a positive one. Where the hardware gives
    // the negative one the test covers a runtime value, and the explicit `-nan` cases cover the other targets.
    if (builtin.cpu.arch == .x86_64) try testing.expect(std.math.signbit(w.a) and std.math.signbit(w.b));
    try testing.expect(!std.math.signbit(w.c));
    try testing.expect(std.math.signbit(w.d) and std.math.signbit(w.e));

    const text = try writeAlloc(gpa, &w);
    defer gpa.free(text);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var b: W = .{};
    var report: gk.RestoreReport = .{};
    try save.apply(gpa, try parse(arena.allocator(), text), &b, &report, .{});
    try testing.expect(std.math.isNan(b.a) and std.math.isNan(b.b));
    try testing.expectEqual(gk.hash(&w), gk.hash(&b));
    try testing.expectEqual(std.math.signbit(w.a), std.math.signbit(b.a)); // f32 runtime 0/0
    try testing.expectEqual(std.math.signbit(w.b), std.math.signbit(b.b)); // f64 runtime 0/0
    try testing.expect(!std.math.signbit(b.c));
    try testing.expect(std.math.signbit(b.d)); // explicit negative f32 NaN
    try testing.expect(std.math.signbit(b.e)); // explicit negative f64 NaN
    try testing.expect(std.mem.indexOf(u8, text, "\"c\":\"nan\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"d\":\"-nan\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"e\":\"-nan\"") != null);
}

test "save depth: the JSON nesting of the saved view" {
    try testing.expectEqual(@as(usize, 4), save.depth(FormatWorld));
    try testing.expectEqual(@as(usize, 4), save.depth(Marked));
    try testing.expectEqual(@as(usize, 3), save.depth(struct {
        pub const save = .all;
        grid: [2][2]u8 = @splat(@splat(0)),
    }));
}
