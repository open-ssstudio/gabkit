//! Restore hardening tests (GKIT-13.5 reviews): duplicate names and values, single-variant tags, restored capacities and
//! the restore budget, zero-size rows, dropped free-list slots, declared integer widths, dropped-field validation and
//! the state section.

const std = @import("std");
const testing = std.testing;
const gk_world = @import("root.zig");
const FixedString = @import("gk_collections").FixedString;

const snapshot = gk_world.snapshot;
const registry = gk_world.registry;
const TableOf = gk_world.TableOf;
const Report = gk_world.RestoreReport;

/// A growing byte string for hand-built images.
const B = struct {
    buf: [8192]u8 = undefined,
    n: usize = 0,

    fn b(s: *B, x: []const u8) void {
        @memcpy(s.buf[s.n..][0..x.len], x);
        s.n += x.len;
    }
    fn u8_(s: *B, x: u8) void {
        s.b(&.{x});
    }
    fn u32_(s: *B, x: u32) void {
        std.mem.writeInt(u32, s.buf[s.n..][0..4], x, .little);
        s.n += 4;
    }
    fn slice(s: *const B) []const u8 {
        return s.buf[0..s.n];
    }
};

/// A full image around `sig` and `world` bytes with the given raw state section (its bytes after the length).
fn imageWith(out: *B, sig: []const u8, world: []const u8, states: []const u8) []const u8 {
    out.* = .{};
    out.b("GKWI");
    out.u32_(20);
    out.u32_(1);
    out.b(&@as([16]u8, @splat(0)));
    out.u32_(@intCast(sig.len));
    out.b(sig);
    out.u32_(@intCast(world.len));
    out.b(world);
    out.u32_(@intCast(states.len));
    out.b(states);
    return out.slice();
}

fn image(out: *B, sig: []const u8, world: []const u8) []const u8 {
    return imageWith(out, sig, world, &.{ 0, 0, 0, 0 });
}

fn restoreErr(comptime W: type, gpa: std.mem.Allocator, x: *W, img: []const u8) ?anyerror {
    var report: Report = .{};
    _ = snapshot.restore(gpa, img, x, &report) catch |e| return e;
    return null;
}

const Row = struct { v: u32 = 0 };
const Tab = TableOf(Row, .runtime, .{ .warn = false });
const Lst = gk_world.ListOf(Row, .runtime, .{ .warn = false });

/// An encoded `table{v:u32}` holding one live row.
fn tableOne(out: *B, gen: u32, v: u32) void {
    out.u32_(4); // image capacity
    out.u32_(1); // slots used
    out.u32_(0); // free count
    out.u32_(gen);
    out.u32_(v);
}

test "duplicate member names are BadImage" {
    const gpa = testing.allocator;
    var img: B = .{};
    const V = struct { a: u8 = 0 };
    var v: V = .{};
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(V, gpa, &v, image(&img, "{a:u8;a:u8}", &.{ 1, 2 })));
    const E = struct { e: enum(u8) { a, b } = .a };
    var e: E = .{};
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(E, gpa, &e, image(&img, "{e:enum(u8){a=0,b=1,a=2}}", &.{2})));
    // A duplicate union variant.
    const UV = struct { u: union(enum) { x: u8, y: u8 } = .{ .x = 0 } };
    var u: UV = .{};
    const usig = "{u:union(enum(u8){x=0,y=1}){x:u8;y:u8;x:u8}}";
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(UV, gpa, &u, image(&img, usig, &.{ 0, 1 })));

    // Duplicated runtime-table fields in an optional and in a union: rejected at parse, nothing allocated.
    const O = struct { o: ?Tab = null };
    const osig = comptime registry.signature(O);
    const dup_o = "{o:" ++ osig[3 .. osig.len - 1] ++ ";o:" ++ osig[3 .. osig.len - 1] ++ "}";
    var wb: B = .{};
    wb.u8_(1);
    tableOne(&wb, 1, 7);
    wb.u8_(1);
    tableOne(&wb, 0, 8);
    const o = try gpa.create(O);
    defer gpa.destroy(o);
    o.* = .{};
    defer gk_world.memory.releaseRuntime(gpa, o);
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(O, gpa, o, image(&img, dup_o, wb.slice())));
    const UW = struct { u: union(enum) { none, t: Tab } = .none };
    const usig2 = comptime registry.signature(UW);
    const dup_u = "{u:" ++ usig2[3 .. usig2.len - 1] ++ ";u:" ++ usig2[3 .. usig2.len - 1] ++ "}";
    wb = .{};
    for (0..2) |_| {
        wb.u8_(1);
        tableOne(&wb, 1, 5);
    }
    const uw = try gpa.create(UW);
    defer gpa.destroy(uw);
    uw.* = .{};
    defer gk_world.memory.releaseRuntime(gpa, uw);
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(UW, gpa, uw, image(&img, dup_u, wb.slice())));
}

test "a renamed field and its new name in one image: the second claimant is dropped" {
    const gpa = testing.allocator;
    const V = struct {
        pub const renamed = .{ .a = "a_old" };
        a: u8 = 0,
    };
    var img: B = .{};
    var v: V = .{};
    var report: Report = .{};
    _ = try snapshot.restore(gpa, image(&img, "{a_old:u8;a:u8}", &.{ 1, 2 }), &v, &report);
    try testing.expectEqual(@as(u8, 1), v.a);
    try testing.expectEqual(@as(u32, 1), report.dropped.count);
    _ = try snapshot.restore(gpa, image(&img, "{a:u8;a_old:u8}", &.{ 5, 6 }), &v, &report);
    try testing.expectEqual(@as(u8, 5), v.a);
    try testing.expectEqual(@as(u32, 1), report.dropped.count);

    // The same with a runtime table behind an optional and behind a union: the dropped copy is skipped, and
    // testing.allocator proves nothing leaks or is freed twice.
    const O = struct {
        pub const renamed = .{ .o = "old_o" };
        o: ?Tab = null,
    };
    const osig = comptime registry.signature(struct { o: ?Tab = null });
    const inner = osig[3 .. osig.len - 1];
    const sig_o = "{old_o:" ++ inner ++ ";o:" ++ inner ++ "}";
    var wb: B = .{};
    wb.u8_(1);
    tableOne(&wb, 1, 7);
    wb.u8_(1);
    tableOne(&wb, 1, 8);
    const o = try gpa.create(O);
    defer gpa.destroy(o);
    o.* = .{};
    defer gk_world.memory.releaseRuntime(gpa, o);
    _ = try snapshot.restore(gpa, image(&img, sig_o, wb.slice()), o, &report);
    try testing.expectEqual(@as(u32, 1), o.o.?.count());

    const U = struct {
        pub const renamed = .{ .u = "old_u" };
        u: union(enum) { none, t: Tab } = .none,
    };
    const usig = comptime registry.signature(struct { u: union(enum) { none, t: Tab } = .none });
    const uinner = usig[3 .. usig.len - 1];
    const sig_u = "{old_u:" ++ uinner ++ ";u:" ++ uinner ++ "}";
    wb = .{};
    for (0..2) |_| {
        wb.u8_(1);
        tableOne(&wb, 1, 5);
    }
    const u = try gpa.create(U);
    defer gpa.destroy(u);
    u.* = .{};
    defer gk_world.memory.releaseRuntime(gpa, u);
    _ = try snapshot.restore(gpa, image(&img, sig_u, wb.slice()), u, &report);
    try testing.expectEqual(@as(u32, 1), u.u.t.count());
}

test "a single-variant enum and union round trip (u0 tag)" {
    const gpa = testing.allocator;
    const OneE = enum { only };
    const OneU = union(enum) { only: u8 };
    const ZW = struct { e: OneE = .only, u: OneU = .{ .only = 3 }, k: u8 = 1 };
    var x: ZW = .{ .k = 9, .u = .{ .only = 4 } };
    const img = try snapshot.writeAlloc(gpa, &x, .{});
    defer gpa.free(img);
    var y: ZW = .{};
    var report: Report = .{};
    _ = try snapshot.restore(gpa, img, &y, &report);
    try testing.expectEqual(@as(u8, 9), y.k);
    try testing.expectEqual(@as(u8, 4), y.u.only);
    try testing.expect(report.isClean());
    try testing.expectEqual(gk_world.hash(&x), gk_world.hash(&y));
}

const Caps = struct { pets: Tab = .{}, bag: Lst = .{}, empty: Tab = .{}, unstarted: Tab = .{}, o: ?Tab = null };

test "runtime containers restore the saved capacity, or the live one when larger" {
    const gpa = testing.allocator;
    const x = try gpa.create(Caps);
    defer gpa.destroy(x);
    x.* = .{ .o = .{} };
    defer gk_world.memory.releaseRuntime(gpa, x);
    try x.pets.start(gpa, 100);
    try x.bag.start(gpa, 100);
    try x.empty.start(gpa, 100);
    try x.o.?.start(gpa, 20);
    for (0..10) |_| _ = try x.pets.add(.{});
    for (0..10) |_| _ = try x.bag.push(.{});
    for (0..5) |_| _ = try x.o.?.add(.{});
    const img = try snapshot.writeAlloc(gpa, x, .{});
    defer gpa.free(img);

    // A fresh World: nothing is started, and the optional is absent.
    const y = try gpa.create(Caps);
    defer gpa.destroy(y);
    y.* = .{};
    defer gk_world.memory.releaseRuntime(gpa, y);
    var report: Report = .{};
    _ = try snapshot.restore(gpa, img, y, &report);
    try testing.expectEqual(@as(u32, 100), y.pets.capacity()); // the saved capacity, not the slots in use
    try testing.expectEqual(@as(u32, 100), y.bag.capacity());
    try testing.expectEqual(@as(u32, 100), y.empty.capacity());
    try testing.expectEqual(@as(u32, 0), y.unstarted.capacity()); // saved unstarted: stays startable
    try testing.expectEqual(@as(u32, 20), y.o.?.capacity()); // saved 20, 5 rows
    _ = try y.pets.add(.{});
    _ = try y.bag.push(.{});
    _ = try y.empty.add(.{});
    _ = try y.o.?.add(.{});
    try y.unstarted.start(gpa, 3);
    _ = try y.unstarted.add(.{});

    // A smaller live container takes the saved capacity, and keeps it on a later restore of a smaller image.
    const z = try gpa.create(Caps);
    defer gpa.destroy(z);
    z.* = .{};
    defer gk_world.memory.releaseRuntime(gpa, z);
    try z.pets.start(gpa, 4);
    _ = try snapshot.restore(gpa, img, z, &report);
    try testing.expectEqual(@as(u32, 100), z.pets.capacity());
    const small = try gpa.create(Caps);
    defer gpa.destroy(small);
    small.* = .{};
    defer gk_world.memory.releaseRuntime(gpa, small);
    const img2 = try snapshot.writeAlloc(gpa, small, .{});
    defer gpa.free(img2);
    _ = try snapshot.restore(gpa, img2, z, &report);
    try testing.expectEqual(@as(u32, 100), z.pets.capacity());
}

test "a List of zero-size rows round trips; an absurd count is BadImage" {
    const gpa = testing.allocator;
    const Empty = struct {};
    const EW = struct { gold: u8 = 0, l: gk_world.List(Empty, 64) = .{} };
    var x: EW = .{};
    for (0..40) |_| _ = try x.l.push(.{});
    const img = try snapshot.writeAlloc(gpa, &x, .{});
    defer gpa.free(img);
    var y: EW = .{};
    var report: Report = .{};
    _ = try snapshot.restore(gpa, img, &y, &report);
    try testing.expectEqual(@as(u32, 40), y.l.len());

    const RW = struct { l: gk_world.ListOf(Empty, .runtime, .{ .warn = false }) = .{} };
    const sig = comptime registry.signature(RW);
    var wb: B = .{};
    wb.u32_(1 << 22);
    wb.u32_(1 << 21);
    var ib: B = .{};
    var r: RW = .{};
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(RW, gpa, &r, image(&ib, sig, wb.slice())));
}

test "a free list that repeats a slot past a smaller capacity is BadImage" {
    const gpa = testing.allocator;
    const TW = struct { t: gk_world.Table(Row, 2) = .{} };
    const sig = comptime registry.signature(TW);
    var wb: B = .{};
    // Four slots used; slots 2 and 3 are said to be free but 3 is listed twice (slot 2 is really live).
    wb.u32_(4);
    wb.u32_(4);
    wb.u32_(2);
    wb.u32_(3);
    wb.u32_(3);
    for (0..4) |_| wb.u32_(1);
    wb.u32_(10);
    wb.u32_(11);
    var ib: B = .{};
    var x: TW = .{};
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(TW, gpa, &x, image(&ib, sig, wb.slice())));

    // The same table with each tail slot listed once is a valid shrink.
    wb = .{};
    wb.u32_(4);
    wb.u32_(4);
    wb.u32_(2);
    wb.u32_(3);
    wb.u32_(2);
    for (0..4) |_| wb.u32_(1);
    wb.u32_(10);
    wb.u32_(11);
    try testing.expectEqual(@as(?anyerror, null), restoreErr(TW, gpa, &x, image(&ib, sig, wb.slice())));
    try testing.expectEqual(@as(u32, 2), x.t.count());
}

test "an image value outside its declared width or text length is BadImage" {
    const gpa = testing.allocator;
    var ib: B = .{};
    const V = struct { a: u32 = 0 };
    var v: V = .{};
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(V, gpa, &v, image(&ib, "{a:u29}", &.{ 0xff, 0xff, 0xff, 0xff })));
    try testing.expectEqual(@as(?anyerror, null), restoreErr(V, gpa, &v, image(&ib, "{a:u29}", &.{ 0xff, 0xff, 0xff, 0x1f })));
    try testing.expectEqual(@as(u32, (1 << 29) - 1), v.a);
    const S = struct { a: i32 = 0 };
    var s: S = .{};
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(S, gpa, &s, image(&ib, "{a:i12}", &.{ 0xff, 0x7f })));
    try testing.expectEqual(@as(?anyerror, null), restoreErr(S, gpa, &s, image(&ib, "{a:i12}", &.{ 0xff, 0xff })));
    try testing.expectEqual(@as(i32, -1), s.a);

    const T = struct { s: FixedString(4) = .{} };
    var t: T = .{};
    var tb: B = .{};
    tb.u32_(4);
    tb.b("abcd");
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(T, gpa, &t, image(&ib, "{s:text(2)}", tb.slice())));
    tb = .{};
    tb.u32_(2);
    tb.b("ab");
    try testing.expectEqual(@as(?anyerror, null), restoreErr(T, gpa, &t, image(&ib, "{s:text(2)}", tb.slice())));
}

test "the state section must be exact and nothing may follow it" {
    const gpa = testing.allocator;
    const V = struct { a: u8 = 0 };
    var v: V = .{};
    var ib: B = .{};
    const sig = "{a:u8}";
    try testing.expectEqual(@as(?anyerror, null), restoreErr(V, gpa, &v, image(&ib, sig, &.{7})));
    // Trailing bytes after the last section.
    var long: B = .{};
    long.b(image(&ib, sig, &.{7}));
    long.b("xyz");
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(V, gpa, &v, long.slice()));
    // A count with no entries behind it, and bytes after the last entry.
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(V, gpa, &v, imageWith(&ib, sig, &.{7}, &.{ 1, 0, 0, 0 })));
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(V, gpa, &v, imageWith(&ib, sig, &.{7}, &.{ 0, 0, 0, 0, 9 })));
    // One good entry.
    var st: B = .{};
    st.u32_(1);
    st.u32_(1);
    st.b("n");
    st.u32_(2);
    st.b("ab");
    try testing.expectEqual(@as(?anyerror, null), restoreErr(V, gpa, &v, imageWith(&ib, sig, &.{7}, st.slice())));
}

// -- restored capacity and the restore budget (GKIT-13.5 final review) ------------------------------------------

const Battle = struct { turn: u32 = 0, bullets: Tab = .{} };
const BattleWorld = struct { gold: u32 = 0, battle: ?Battle = null };

fn battleWorld(gpa: std.mem.Allocator) !*BattleWorld {
    const x = try gpa.create(BattleWorld);
    errdefer gpa.destroy(x);
    x.* = .{ .battle = .{} };
    errdefer gk_world.memory.releaseRuntime(gpa, x);
    try x.battle.?.bullets.start(gpa, 512);
    for (0..10) |i| _ = try x.battle.?.bullets.add(.{ .v = @intCast(i) });
    return x;
}

fn destroyWorld(gpa: std.mem.Allocator, x: anytype) void {
    gk_world.memory.releaseRuntime(gpa, x);
    gpa.destroy(x);
}

test "a container inside an optional restores its saved capacity, not one sized to its rows" {
    const gpa = testing.allocator;
    const x = try battleWorld(gpa);
    defer destroyWorld(gpa, x);
    const img = try snapshot.writeAlloc(gpa, x, .{});
    defer gpa.free(img);

    const y = try gpa.create(BattleWorld);
    y.* = .{};
    defer destroyWorld(gpa, y);
    var report: Report = .{};
    _ = try snapshot.restore(gpa, img, y, &report);
    try testing.expectEqual(gk_world.hash(x), gk_world.hash(y));
    try testing.expectEqual(@as(u32, 512), y.battle.?.bullets.capacity());
    // The restored run has the room the saved run had.
    for (0..100) |_| {
        _ = try x.battle.?.bullets.add(.{});
        _ = try y.battle.?.bullets.add(.{});
    }
    try testing.expectEqual(gk_world.hash(x), gk_world.hash(y));
}

const Units = struct {
    units: Tab = .{},
    gold: u32 = 0,
};
const UnitsGame = struct {
    pub const World = Units;
};

test "a top-level table grown to 1000 restores at 1000 into a fresh App started at 100" {
    const gpa = testing.allocator;
    var a = try gk_world.App.headless(gpa, .{ .seed = 3 }, UnitsGame);
    defer a.deinit();
    try a.world.units.start(gpa, 100);
    try a.world.units.resize(gpa, 1000);
    for (0..150) |i| _ = try a.world.units.add(.{ .v = @intCast(i) });
    const img = try a.writeSnapshotAlloc(gpa);
    defer gpa.free(img);

    var b = try gk_world.App.headless(gpa, .{ .seed = 3 }, UnitsGame);
    defer b.deinit();
    try b.world.units.start(gpa, 100);
    var report: Report = .{};
    try b.restore(img, &report);
    try testing.expectEqual(@as(u32, 1000), b.world.units.capacity());
    try testing.expectEqual(a.hash(), b.hash());
    for (0..850) |_| _ = try b.world.units.add(.{});
    try testing.expectError(error.CapacityExceeded, b.world.units.add(.{}));
}

test "the restore budget: over it is RestoreBudgetExceeded and nothing changes" {
    const gpa = testing.allocator;
    const x = try battleWorld(gpa);
    defer destroyWorld(gpa, x);
    const img = try snapshot.writeAlloc(gpa, x, .{});
    defer gpa.free(img);

    // A live World with a different shape: the optional is absent, gold is set.
    const y = try gpa.create(BattleWorld);
    y.* = .{ .gold = 7 };
    defer destroyWorld(gpa, y);
    const h0 = gk_world.hash(y);
    var report: Report = .{};
    // 512 slots of a 4-byte row: rows, generations, stamps and free list (20 bytes a slot) plus 8 mask words.
    const need: usize = 512 * 20 + 8 * 8;
    try testing.expectError(error.RestoreBudgetExceeded, snapshot.restoreWith(gpa, img, y, &report, .{ .max_container_bytes = need - 1 }));
    try testing.expectEqualStrings("BattleWorld.battle.?.bullets", report.failedPath());
    try testing.expectEqual(h0, gk_world.hash(y));
    try testing.expect(y.battle == null);
    _ = try snapshot.restoreWith(gpa, img, y, &report, .{ .max_container_bytes = need });
    try testing.expectEqual(gk_world.hash(x), gk_world.hash(y));

    // Storage started like the live World counts too: a live table of 1000 over an image of 512 needs 1000 slots.
    const T2 = struct { t: Tab = .{} };
    const big = try gpa.create(T2);
    big.* = .{};
    defer destroyWorld(gpa, big);
    try big.t.start(gpa, 1000);
    _ = try big.t.add(.{ .v = 4 });
    const h1 = gk_world.hash(big);
    const small = try gpa.create(T2);
    small.* = .{};
    defer destroyWorld(gpa, small);
    try small.t.start(gpa, 512);
    const img2 = try snapshot.writeAlloc(gpa, small, .{});
    defer gpa.free(img2);
    try testing.expectError(error.RestoreBudgetExceeded, snapshot.restoreWith(gpa, img2, big, &report, .{ .max_container_bytes = need }));
    try testing.expectEqual(h1, gk_world.hash(big));
    try testing.expectEqual(@as(u32, 1000), big.t.capacity());
    try testing.expectEqual(@as(u32, 1), big.t.count());
}

/// Refuses any single request above `limit` and records the largest one.
const Limit = struct {
    child: std.mem.Allocator,
    limit: usize,
    largest: usize = 0,

    fn allocator(self: *Limit) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Limit = @ptrCast(@alignCast(ctx));
        self.largest = @max(self.largest, len);
        if (len > self.limit) return null;
        return self.child.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *Limit = @ptrCast(@alignCast(ctx));
        self.largest = @max(self.largest, n);
        return n <= self.limit and self.child.rawResize(m, a, n, ra);
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *Limit = @ptrCast(@alignCast(ctx));
        self.largest = @max(self.largest, n);
        if (n > self.limit) return null;
        return self.child.rawRemap(m, a, n, ra);
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *Limit = @ptrCast(@alignCast(ctx));
        self.child.rawFree(m, a, ra);
    }
};

test "a tiny image cannot make a restore allocate much: zero-size image rows, huge capacities" {
    const Big = struct { x: [256]u64 = @splat(0) };
    const BW = struct { l: gk_world.ListOf(Big, .runtime, .{ .warn = false, .layout = .rows }) = .{} };
    const BTW = struct { t: TableOf(Big, .runtime, .{ .warn = false, .layout = .rows }) = .{} };
    var lim: Limit = .{ .child = testing.allocator, .limit = 1 << 20 };
    const gpa = lim.allocator();
    var ib: B = .{};
    var wb: B = .{};

    // An image list of empty rows claiming 2^20 of them into a List of 2 KiB rows: each row must cost a byte.
    wb.u32_(0xffff_ffff);
    wb.u32_(1 << 20);
    const x = try testing.allocator.create(BW);
    defer testing.allocator.destroy(x);
    x.* = .{};
    defer gk_world.memory.releaseRuntime(gpa, x);
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(BW, gpa, x, image(&ib, "{l:list{}}", wb.slice())));
    // The same with no rows: the saved capacity alone is over the budget.
    wb = .{};
    wb.u32_(0xffff_ffff);
    wb.u32_(0);
    try testing.expectEqual(@as(?anyerror, error.RestoreBudgetExceeded), restoreErr(BW, gpa, x, image(&ib, "{l:list{}}", wb.slice())));
    // A table of 1000 empty live rows (4 KiB of generations) claiming 2^32-1 slots.
    wb = .{};
    wb.u32_(0xffff_ffff);
    wb.u32_(1000);
    wb.u32_(0);
    for (0..1000) |_| wb.u32_(1);
    const y = try testing.allocator.create(BTW);
    defer testing.allocator.destroy(y);
    y.* = .{};
    defer gk_world.memory.releaseRuntime(gpa, y);
    try testing.expectEqual(@as(?anyerror, error.RestoreBudgetExceeded), restoreErr(BTW, gpa, y, image(&ib, "{t:table{}}", wb.slice())));
    try testing.expectEqual(@as(u32, 0), x.l.capacity());
    try testing.expectEqual(@as(u32, 0), y.t.capacity());
    try testing.expect(lim.largest < 64 << 10);

    // Zero-size rows in the World: the 2^20 bound per list applies, and their capacity costs nothing.
    const Empty = struct {};
    const EW = struct { l: gk_world.ListOf(Empty, .runtime, .{ .warn = false }) = .{} };
    var e: EW = .{};
    defer gk_world.memory.releaseRuntime(gpa, &e);
    wb = .{};
    wb.u32_(0xffff_ffff);
    wb.u32_(1 << 20);
    try testing.expectEqual(@as(?anyerror, null), restoreErr(EW, gpa, &e, image(&ib, "{l:list{}}", wb.slice())));
    try testing.expectEqual(@as(u32, 1 << 20), e.l.len());
    wb = .{};
    wb.u32_(0xffff_ffff);
    wb.u32_((1 << 20) + 1);
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(EW, gpa, &e, image(&ib, "{l:list{}}", wb.slice())));
}

test "every allocation failure while restoring capacities is atomic" {
    const ta = testing.allocator;
    const x = try battleWorld(ta);
    defer destroyWorld(ta, x);
    const img = try snapshot.writeAlloc(ta, x, .{});
    defer ta.free(img);

    // Into a live World whose optional is absent and whose units differ, at every allocation.
    const W2 = struct { units: Tab = .{}, b: BattleWorld = .{} };
    const src = try ta.create(W2);
    src.* = .{};
    defer destroyWorld(ta, src);
    try src.units.start(ta, 100);
    try src.units.resize(ta, 1000);
    for (0..30) |i| _ = try src.units.add(.{ .v = @intCast(i) });
    src.b = .{ .battle = .{} };
    try src.b.battle.?.bullets.start(ta, 512);
    _ = try src.b.battle.?.bullets.add(.{ .v = 1 });
    const img2 = try snapshot.writeAlloc(ta, src, .{});
    defer ta.free(img2);

    const live = try ta.create(W2);
    live.* = .{};
    defer destroyWorld(ta, live);
    try live.units.start(ta, 100);
    _ = try live.units.add(.{ .v = 9 });
    const h0 = gk_world.hash(live);
    var report: Report = .{};
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(ta, .{ .fail_index = i });
        if (snapshot.restore(fa.allocator(), img2, live, &report)) |_| {
            try testing.expect(!fa.has_induced_failure);
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(h0, gk_world.hash(live));
            try testing.expectEqual(@as(u32, 100), live.units.capacity());
            try testing.expectEqual(@as(u32, 1), live.units.count());
            try testing.expect(live.b.battle == null);
        }
    }
    try testing.expect(i > 3);
    try testing.expectEqual(gk_world.hash(src), gk_world.hash(live));
    try testing.expectEqual(@as(u32, 1000), live.units.capacity());
    try testing.expectEqual(@as(u32, 512), live.b.battle.?.bullets.capacity());

    // The plain ?Battle World into a fresh World.
    const y = try ta.create(BattleWorld);
    y.* = .{};
    defer destroyWorld(ta, y);
    const hy = gk_world.hash(y);
    i = 0;
    while (true) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(ta, .{ .fail_index = i });
        if (snapshot.restore(fa.allocator(), img, y, &report)) |_| {
            try testing.expect(!fa.has_induced_failure);
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(hy, gk_world.hash(y));
            try testing.expect(y.battle == null);
        }
    }
    try testing.expectEqual(@as(u32, 512), y.battle.?.bullets.capacity());
}

test "an optional payload missing a field keeps the World's default with and without containers" {
    const gpa = testing.allocator;
    const SI = struct { hp: u32 = 1, t: Tab = .{} };
    const SJ = struct { hp: u32 = 1, n: u8 = 0 };
    const IW = struct { o: ?SI = SI{ .hp = 100 } };
    const JW = struct { o: ?SJ = SJ{ .hp = 100 } };
    var ib: B = .{};
    var wb: B = .{};
    wb.u8_(1);
    wb.u32_(0);
    wb.u32_(0);
    wb.u32_(0);
    const x = try gpa.create(IW);
    x.* = .{};
    defer destroyWorld(gpa, x);
    try testing.expectEqual(@as(?anyerror, null), restoreErr(IW, gpa, x, image(&ib, "{o:?{t:table{v:u32}}}", wb.slice())));
    var y: JW = .{};
    try testing.expectEqual(@as(?anyerror, null), restoreErr(JW, gpa, &y, image(&ib, "{o:?{n:u8}}", &.{ 1, 5 })));
    try testing.expectEqual(@as(u32, 100), x.o.?.hp);
    try testing.expectEqual(@as(u32, 100), y.o.?.hp);
    try testing.expectEqual(@as(u8, 5), y.o.?.n);
}

test "a dropped field is validated like a kept one" {
    const gpa = testing.allocator;
    const V = struct { a: i32 = 0, k: u8 = 0 };
    var v: V = .{};
    var ib: B = .{};
    const C = struct { []const u8, []const u8, ?anyerror };
    const cases = [_]C{
        .{ "{z:enum(u3){p=0,q=7};k:u8}", &.{ 7, 1 }, null },
        .{ "{z:enum(u3){p=0,q=7};k:u8}", &.{ 8, 1 }, error.BadImage }, // past u3
        .{ "{z:enum(u3){p=0,q=7};k:u8}", &.{ 3, 1 }, error.BadImage }, // not a member
        .{ "{z:u5;k:u8}", &.{ 31, 1 }, null },
        .{ "{z:u5;k:u8}", &.{ 0xff, 1 }, error.BadImage },
        .{ "{z:i12;k:u8}", &.{ 0x00, 0x08, 1 }, error.BadImage },
        .{ "{z:text(2);k:u8}", &.{ 2, 0, 0, 0, 'a', 'b', 1 }, null },
        .{ "{z:text(2);k:u8}", &.{ 4, 0, 0, 0, 'a', 'b', 'c', 'd', 1 }, error.BadImage },
        .{ "{z:?u8;k:u8}", &.{ 1, 7, 1 }, null },
        .{ "{z:?u8;k:u8}", &.{ 7, 1 }, error.BadImage },
        .{ "{z:bool;k:u8}", &.{ 1, 1 }, null },
        .{ "{z:bool;k:u8}", &.{ 7, 1 }, error.BadImage },
        // A dropped table: one live slot of generation 0, then a free slot past the slots used.
        .{ "{z:table{v:u8};k:u8}", &.{ 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 9, 1 }, null },
        .{ "{z:table{v:u8};k:u8}", &.{ 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 9, 1 }, error.BadImage },
        .{ "{z:table{v:u8};k:u8}", &.{ 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1 }, error.BadImage },
        .{ "{z:list{v:u8};k:u8}", &.{ 1, 0, 0, 0, 2, 0, 0, 0, 3, 4, 1 }, error.BadImage }, // len > cap
    };
    for (cases) |c| {
        v = .{};
        const got = restoreErr(V, gpa, &v, image(&ib, c[0], c[1]));
        testing.expectEqual(c[2], got) catch |err| {
            std.debug.print("case {s}\n", .{c[0]});
            return err;
        };
        if (got == null) try testing.expectEqual(@as(u8, 1), v.k);
    }

    // A generation of 0 in a tail slot dropped by a smaller comptime capacity.
    const TW = struct { t: gk_world.Table(Row, 2) = .{} };
    var wb: B = .{};
    for ([_]u32{ 4, 3, 1, 2, 1, 1, 0, 10, 11 }) |n| wb.u32_(n);
    var t: TW = .{};
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(TW, gpa, &t, image(&ib, comptime registry.signature(TW), wb.slice())));
    wb = .{};
    for ([_]u32{ 4, 3, 1, 2, 1, 1, 1, 10, 11 }) |n| wb.u32_(n);
    try testing.expectEqual(@as(?anyerror, null), restoreErr(TW, gpa, &t, image(&ib, comptime registry.signature(TW), wb.slice())));
    try testing.expectEqual(@as(u32, 2), t.t.count());
}

test "an enum or union tag naming one value twice is BadImage" {
    const gpa = testing.allocator;
    var ib: B = .{};
    const E = struct { z: enum(u8) { a, b } = .b };
    var e: E = .{};
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(E, gpa, &e, image(&ib, "{z:enum(u8){a=0,b=0}}", &.{0})));
    try testing.expectEqual(E{}, e);
    const V = struct { k: u8 = 0 };
    var v: V = .{};
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(V, gpa, &v, image(&ib, "{z:enum(u8){a=0,b=0};k:u8}", &.{ 0, 1 })));
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(V, gpa, &v, image(&ib, "{z:union(enum(u8){a=0,b=0}){a:u8;b:u8};k:u8}", &.{ 0, 0, 1 })));
}
