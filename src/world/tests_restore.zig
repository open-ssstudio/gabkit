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
    out.u32_(snapshot.format_version);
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
const memory_Lacking = gk_world.memory.Lacking;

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

test "runtime containers restore exactly the saved capacity" {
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

    // A smaller live container takes the saved capacity; a later image that saved it unstarted leaves it unstarted.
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
    try testing.expectEqual(@as(u32, 0), z.pets.capacity());
    try testing.expectEqual(@as(u32, 0), z.bag.capacity());
    try z.pets.start(gpa, 7);
    _ = try z.pets.add(.{});
}

test "a List of zero-size rows round trips; a length past the capacity is BadImage" {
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

    // Zero-size rows in the image and the World: no bytes and no loop, so any length up to the capacity is cheap.
    const RW = struct { l: gk_world.ListOf(Empty, .runtime, .{ .warn = false }) = .{} };
    const sig = comptime registry.signature(RW);
    var wb: B = .{};
    wb.u32_(1 << 22);
    wb.u32_(1 << 21);
    var ib: B = .{};
    var r: RW = .{};
    defer gk_world.memory.releaseRuntime(gpa, &r);
    try testing.expectEqual(@as(?anyerror, null), restoreErr(RW, gpa, &r, image(&ib, sig, wb.slice())));
    try testing.expectEqual(@as(u32, 1 << 21), r.l.len());
    try testing.expectEqual(@as(u32, 1 << 22), r.l.capacity());
    wb = .{};
    wb.u32_(1 << 21);
    wb.u32_((1 << 21) + 1);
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

    // A live table of 1000 over an image of 512 restores at 512 slots, charged at 512: the live capacity does not
    // enter the charge.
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
    try testing.expectError(error.RestoreBudgetExceeded, snapshot.restoreWith(gpa, img2, big, &report, .{ .max_container_bytes = need - 1 }));
    try testing.expectEqual(h1, gk_world.hash(big));
    try testing.expectEqual(@as(u32, 1000), big.t.capacity());
    try testing.expectEqual(@as(u32, 1), big.t.count());
    _ = try snapshot.restoreWith(gpa, img2, big, &report, .{ .max_container_bytes = need });
    try testing.expectEqual(@as(u32, 512), big.t.capacity());
    try testing.expectEqual(@as(u32, 0), big.t.count());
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

    // An image list of empty rows claiming 2^20 of them into a List of 2 KiB rows: the saved capacity is charged
    // before any row is made, and it is over the budget.
    wb.u32_(0xffff_ffff);
    wb.u32_(1 << 20);
    const x = try testing.allocator.create(BW);
    defer testing.allocator.destroy(x);
    x.* = .{};
    defer gk_world.memory.releaseRuntime(gpa, x);
    try testing.expectEqual(@as(?anyerror, error.RestoreBudgetExceeded), restoreErr(BW, gpa, x, image(&ib, "{l:list{}}", wb.slice())));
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

    // Zero-size rows in the World and the image allocate nothing, but every later hash, size and `rows` pass loops over
    // the length, so each slot is charged one byte: a 4-billion-row list is over the default budget.
    const Empty = struct {};
    const EW = struct { l: gk_world.ListOf(Empty, .runtime, .{ .warn = false }) = .{}, k: u8 = 0 };
    var e: EW = .{};
    defer gk_world.memory.releaseRuntime(gpa, &e);
    wb = .{};
    wb.u32_(0xffff_fff0);
    wb.u32_(0xffff_fff0);
    wb.u8_(1);
    lim.largest = 0;
    try testing.expectEqual(@as(?anyerror, error.RestoreBudgetExceeded), restoreErr(EW, gpa, &e, image(&ib, "{l:list{};k:u8}", wb.slice())));
    try testing.expectEqual(@as(u32, 0), e.l.len());
    try testing.expectEqual(@as(u8, 0), e.k);
    // A small one still restores, with no allocation.
    wb = .{};
    wb.u32_(1 << 20);
    wb.u32_((1 << 20) - 3);
    wb.u8_(1);
    try testing.expectEqual(@as(?anyerror, null), restoreErr(EW, gpa, &e, image(&ib, "{l:list{};k:u8}", wb.slice())));
    try testing.expectEqual(@as(u32, (1 << 20) - 3), e.l.len());
    try testing.expectEqual(@as(u8, 1), e.k);
    try testing.expect(lim.largest < 64 << 10);
}

test "a union tag outside the variants is BadImage and leaves the World unchanged" {
    const gpa = testing.allocator;
    const U = union(enum(u8)) { a: u32, b: void };
    const W = struct { u: U = .{ .b = {} }, k: u8 = 0 };
    var x: W = .{ .u = .{ .a = 5 }, .k = 3 };
    const h0 = snapshot.hash(&x);
    var ib: B = .{};
    // Same signature (read directly) and a migrated one (`a` widened), both with tag 7.
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(W, gpa, &x, image(&ib, comptime registry.signature(W), &.{ 7, 9 })));
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(W, gpa, &x, image(&ib, "{u:union(enum(u8){a=0,b=1}){a:u16;b:void};k:u8}", &.{ 7, 9 })));
    try testing.expectEqual(h0, snapshot.hash(&x));
    try testing.expectEqual(@as(u32, 5), x.u.a);
}

test "a World far larger than the stack restores (no World-sized temporary)" {
    const gpa = testing.allocator;
    // 16 MiB of comptime-capacity rows, twice the usual 8 MiB main-thread stack.
    const HW = struct { l: gk_world.List(struct { a: u8 = 7 }, 1 << 24) = .{}, k: u8 = 0 };
    const x = try gpa.create(HW);
    defer gpa.destroy(x);
    x.* = .{ .k = 4 };
    for (0..3) |i| _ = try x.l.push(.{ .a = @intCast(i) });
    const img = try snapshot.writeAlloc(gpa, x, .{});
    defer gpa.free(img);
    const y = try gpa.create(HW);
    defer gpa.destroy(y);
    y.* = .{};
    // On a 4 MiB thread stack: the main thread's stack size depends on how the test binary starts (with or without libc).
    const Run = struct {
        fn run(a: std.mem.Allocator, bytes: []const u8, to: *HW, out: *?anyerror) void {
            var report: Report = .{};
            out.* = if (snapshot.restore(a, bytes, to, &report)) |_| null else |e| e;
        }
    };
    var err: ?anyerror = error.NotRun;
    const t = try std.Thread.spawn(.{ .stack_size = 4 << 20 }, Run.run, .{ gpa, img, y, &err });
    t.join();
    try testing.expectEqual(@as(?anyerror, null), err);
    try testing.expectEqual(@as(u32, 3), y.l.len());
    try testing.expectEqual(@as(u8, 2), y.l.read(2).?.a);
    try testing.expectEqual(@as(u8, 4), y.k);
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

// -- exact saved capacity, zero-byte rows, budgets, non-exhaustive enums (GKIT-13.5 round 5) ---------------------

const RewindWorld = struct { b: Lst = .{}, t: Tab = .{}, spare: Tab = .{}, gold: u32 = 0 };

/// Push until full; returns how many pushes and adds succeeded.
fn fill(x: *RewindWorld, n: u32) u32 {
    var ok: u32 = 0;
    for (0..n) |i| {
        if (x.b.push(.{ .v = @intCast(i) })) |_| ok += 1 else |_| {}
        if (x.t.add(.{ .v = @intCast(i) })) |_| ok += 1 else |_| {}
    }
    return ok;
}

test "a rewind replays the saved run: exact saved capacity, same hash, same CapacityExceeded point" {
    const gpa = testing.allocator;
    const x = try gpa.create(RewindWorld);
    x.* = .{};
    defer destroyWorld(gpa, x);
    try x.b.start(gpa, 4);
    try x.t.start(gpa, 4);
    _ = try x.b.push(.{ .v = 1 });
    _ = try x.t.add(.{ .v = 1 });
    // `spare` is saved unstarted.
    const img = try snapshot.writeAlloc(gpa, x, .{});
    defer gpa.free(img);

    // The original run, from the image into a fresh World.
    const orig = try gpa.create(RewindWorld);
    orig.* = .{};
    defer destroyWorld(gpa, orig);
    var report: Report = .{};
    _ = try snapshot.restore(gpa, img, orig, &report);
    const orig_ok = fill(orig, 6);

    // The live run grows its containers and starts `spare`, then rewinds to the image.
    try x.b.resize(gpa, 8);
    try x.t.resize(gpa, 8);
    try x.spare.start(gpa, 16);
    _ = try x.spare.add(.{});
    _ = fill(x, 2);
    _ = try snapshot.restore(gpa, img, x, &report);
    try testing.expectEqual(@as(u32, 4), x.b.capacity());
    try testing.expectEqual(@as(u32, 4), x.t.capacity());
    try testing.expectEqual(@as(u32, 0), x.spare.capacity()); // saved unstarted: unstarted again
    try testing.expectEqual(orig_ok, fill(x, 6));
    try testing.expectEqual(gk_world.hash(orig), gk_world.hash(x));
    try testing.expectError(error.CapacityExceeded, x.b.push(.{}));
    try testing.expectError(error.CapacityExceeded, x.t.add(.{}));
    // An unstarted container starts again normally (no assert, and the leak checker sees no lost storage).
    try x.spare.start(gpa, 3);
    _ = try x.spare.add(.{});

    // Repeated rewinds never grow memory.
    var fa = std.testing.FailingAllocator.init(gpa, .{});
    const a = fa.allocator();
    const y = try gpa.create(RewindWorld);
    y.* = .{};
    defer gpa.destroy(y);
    defer gk_world.memory.releaseRuntime(a, y);
    _ = try snapshot.restore(a, img, y, &report);
    const held = fa.allocated_bytes - fa.freed_bytes;
    for (0..20) |k| {
        try y.b.resize(a, @intCast(8 + k));
        if (k % 2 == 0) try y.spare.start(a, 5) else _ = fill(y, 3);
        _ = try snapshot.restore(a, img, y, &report);
        try testing.expectEqual(held, fa.allocated_bytes - fa.freed_bytes);
        try testing.expectEqual(@as(u32, 4), y.b.capacity());
    }
}

test "every allocation failure during a rewind is atomic" {
    const ta = testing.allocator;
    const src = try ta.create(RewindWorld);
    src.* = .{};
    defer destroyWorld(ta, src);
    try src.b.start(ta, 4);
    try src.t.start(ta, 6);
    _ = fill(src, 3);
    const img = try snapshot.writeAlloc(ta, src, .{});
    defer ta.free(img);

    const live = try ta.create(RewindWorld);
    live.* = .{ .gold = 5 };
    defer destroyWorld(ta, live);
    try live.b.start(ta, 9);
    try live.spare.start(ta, 2);
    _ = try live.spare.add(.{ .v = 3 });
    const h0 = gk_world.hash(live);
    var report: Report = .{};
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(ta, .{ .fail_index = i });
        if (snapshot.restore(fa.allocator(), img, live, &report)) |_| {
            try testing.expect(!fa.has_induced_failure);
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(h0, gk_world.hash(live));
            try testing.expectEqual(@as(u32, 9), live.b.capacity());
            try testing.expectEqual(@as(u32, 0), live.t.capacity());
            try testing.expectEqual(@as(u32, 2), live.spare.capacity());
        }
    }
    try testing.expect(i > 3);
    try testing.expectEqual(gk_world.hash(src), gk_world.hash(live));
    try testing.expectEqual(@as(u32, 4), live.b.capacity());
    try testing.expectEqual(@as(u32, 6), live.t.capacity());
    try testing.expectEqual(@as(u32, 0), live.spare.capacity());
}

test "list rows that encoded to no bytes migrate to a row with bytes" {
    const gpa = testing.allocator;
    const K1 = enum { a };
    const K2 = enum { a, b };
    const ZV1 = struct { l: gk_world.ListOf(struct { k: K1 = .a }, .runtime, .{ .warn = false }) = .{} };
    const ZV2 = struct { l: gk_world.ListOf(struct { k: K2 = .b }, .runtime, .{ .warn = false }) = .{} };
    var v1: ZV1 = .{};
    defer gk_world.memory.releaseRuntime(gpa, &v1);
    try v1.l.start(gpa, 200);
    for (0..100) |_| _ = try v1.l.push(.{});
    const img = try snapshot.writeAlloc(gpa, &v1, .{});
    defer gpa.free(img);
    var v2: ZV2 = .{};
    defer gk_world.memory.releaseRuntime(gpa, &v2);
    var report: Report = .{};
    _ = try snapshot.restore(gpa, img, &v2, &report); // an enum gains a variant: u0 to u1
    try testing.expectEqual(@as(u32, 100), v2.l.len());
    try testing.expectEqual(@as(u32, 200), v2.l.capacity());
    for (0..100) |i| try testing.expectEqual(K2.a, v2.l.read(@intCast(i)).?.k);

    const Empty = struct {};
    const ZE1 = struct { l: gk_world.ListOf(Empty, .runtime, .{ .warn = false }) = .{}, gold: u8 = 0 };
    const ZE2 = struct { l: gk_world.ListOf(struct { hp: u32 = 10 }, .runtime, .{ .warn = false }) = .{}, gold: u8 = 0 };
    var e1: ZE1 = .{ .gold = 3 };
    defer gk_world.memory.releaseRuntime(gpa, &e1);
    try e1.l.start(gpa, 50);
    for (0..40) |_| _ = try e1.l.push(.{});
    const img2 = try snapshot.writeAlloc(gpa, &e1, .{});
    defer gpa.free(img2);
    var e2: ZE2 = .{};
    defer gk_world.memory.releaseRuntime(gpa, &e2);
    _ = try snapshot.restore(gpa, img2, &e2, &report); // an empty row gains a field
    try testing.expectEqual(@as(u32, 40), e2.l.len());
    try testing.expectEqual(@as(u32, 50), e2.l.capacity());
    try testing.expectEqual(@as(u32, 10), e2.l.read(39).?.hp);
    try testing.expectEqual(@as(u8, 3), e2.gold);

    // Comptime capacity: the capacity bounds the rows, not a constant.
    const ZC = struct { l: gk_world.List(struct { hp: u32 = 10 }, 64) = .{}, gold: u8 = 0 };
    var c: ZC = .{};
    var e3: ZE1 = .{};
    defer gk_world.memory.releaseRuntime(gpa, &e3);
    try e3.l.start(gpa, 64);
    for (0..64) |_| _ = try e3.l.push(.{});
    const img3 = try snapshot.writeAlloc(gpa, &e3, .{});
    defer gpa.free(img3);
    try testing.expectEqual(@as(?anyerror, null), restoreErr(ZC, gpa, &c, img3));
    try testing.expectEqual(@as(u32, 64), c.l.len());
    try e3.l.resize(gpa, 65);
    _ = try e3.l.push(.{});
    const img4 = try snapshot.writeAlloc(gpa, &e3, .{});
    defer gpa.free(img4);
    try testing.expectEqual(@as(?anyerror, error.CapacityExceeded), restoreErr(ZC, gpa, &c, img4));
    const BigEmpty = struct { l: gk_world.List(Empty, 1 << 22) = .{} };
    var be: BigEmpty = .{};
    var wb: B = .{};
    wb.u32_(1 << 22);
    wb.u32_((1 << 20) + 5);
    var ib: B = .{};
    try testing.expectEqual(@as(?anyerror, null), restoreErr(BigEmpty, gpa, &be, image(&ib, comptime registry.signature(BigEmpty), wb.slice())));
    try testing.expectEqual(@as(u32, (1 << 20) + 5), be.l.len());
}

test "a World restores its own image under a budget just above its saved bytes" {
    const Big = struct { x: [256]u64 = @splat(0) };
    const BigTab = TableOf(Big, .runtime, .{ .warn = false, .layout = .rows });
    const LW = struct { t: BigTab = .{} };
    const LG = struct {
        pub const World = LW;
    };
    const gpa = testing.allocator;
    var a = try gk_world.App.headless(gpa, .{}, LG);
    defer a.deinit();
    try a.world.t.start(gpa, 1000);
    _ = try a.world.t.add(.{});
    const img = try a.writeSnapshotAlloc(gpa);
    defer gpa.free(img);
    const saved: usize = 1000 * (@sizeOf(Big) + 16) + (1000 + 63) / 64 * 8;
    var report: Report = .{};
    try testing.expectError(error.RestoreBudgetExceeded, a.restoreWith(img, &report, .{ .max_container_bytes = saved - 1 }));
    try a.restoreWith(img, &report, .{ .max_container_bytes = saved + 1 });
    try testing.expectEqual(@as(u32, 1), a.world.t.count());
}

test "a type section over the limit is BadImage before it is parsed" {
    const gpa = testing.allocator;
    const V = struct { a: u8 = 0, b: u8 = 0 };
    var v: V = .{};
    var ib: B = .{};
    var report: Report = .{};
    const img = image(&ib, "{a:u8;b:u8}", &.{ 1, 2 });
    try testing.expectError(error.BadImage, snapshot.restoreWith(gpa, img, &v, &report, .{ .max_type_bytes = 10 }));
    try testing.expectEqual(V{}, v);
    _ = try snapshot.restoreWith(gpa, img, &v, &report, .{ .max_type_bytes = 11 });
    try testing.expectEqual(V{ .a = 1, .b = 2 }, v);

    // The default limit (1 MiB): a valid 2 MiB section (one long dropped field name) is refused before anything is
    // allocated, and restores when the limit allows it.
    const n: usize = 2 << 20;
    const tail = ":u8;a:u8;b:u8}";
    const big = try gpa.alloc(u8, n + 64);
    defer gpa.free(big);
    var at: usize = 0;
    const put = struct {
        fn bytes(buf: []u8, pos: *usize, x: []const u8) void {
            @memcpy(buf[pos.*..][0..x.len], x);
            pos.* += x.len;
        }
        fn u32_(buf: []u8, pos: *usize, x: u32) void {
            std.mem.writeInt(u32, buf[pos.*..][0..4], x, .little);
            pos.* += 4;
        }
    };
    put.bytes(big, &at, "GKWI");
    put.u32_(big, &at, 20);
    put.u32_(big, &at, snapshot.format_version);
    put.bytes(big, &at, &@as([16]u8, @splat(0)));
    put.u32_(big, &at, @intCast(n));
    put.bytes(big, &at, "{");
    @memset(big[at..][0 .. n - 1 - tail.len], 'x');
    at += n - 1 - tail.len;
    put.bytes(big, &at, tail);
    put.u32_(big, &at, 3);
    put.bytes(big, &at, &.{ 9, 1, 2 });
    put.u32_(big, &at, 4);
    put.u32_(big, &at, 0);
    var lim: Limit = .{ .child = gpa, .limit = 1 << 20 };
    v = .{};
    try testing.expectError(error.BadImage, snapshot.restore(lim.allocator(), big[0..at], &v, &report));
    try testing.expectEqual(@as(usize, 0), lim.largest);
    try testing.expectEqual(V{}, v);
    _ = try snapshot.restoreWith(gpa, big[0..at], &v, &report, .{ .max_type_bytes = n });
    try testing.expectEqual(V{ .a = 1, .b = 2 }, v);
}

const Ne = enum(u8) { a, b, _ };
const Ne2 = enum(u8) { a, b, c, _ };
const UnitId = enum(u16) { _ };

test "non-exhaustive enums: any value of the width restores, drops, migrates by raw value" {
    const gpa = testing.allocator;
    const NX1 = struct { e: Ne = .a, k: u8 = 0, id: UnitId = @enumFromInt(0), oid: ?UnitId = null };
    const NX2 = struct { k: u8 = 0 };
    const NX3 = struct { e: Ne2 = .a, k: u8 = 0, id: enum(u32) { _ } = @enumFromInt(0), oid: ?UnitId = null };
    try testing.expectEqualStrings("{e:enum(u8){a=0,b=1,_};k:u8;id:enum(u16){_};oid:?enum(u16){_}}", comptime registry.signature(NX1));
    var x: NX1 = .{ .e = @enumFromInt(77), .k = 5, .id = @enumFromInt(4000), .oid = @enumFromInt(9) };
    const img = try snapshot.writeAlloc(gpa, &x, .{});
    defer gpa.free(img);
    var report: Report = .{};

    var same: NX1 = .{};
    _ = try snapshot.restore(gpa, img, &same, &report);
    try testing.expectEqual(x, same);
    try testing.expect(report.isClean());

    var y: NX2 = .{};
    _ = try snapshot.restore(gpa, img, &y, &report); // the fields dropped
    try testing.expectEqual(@as(u8, 5), y.k);

    var z: NX3 = .{};
    _ = try snapshot.restore(gpa, img, &z, &report); // kept, the enum gained a variant, the id widened
    try testing.expectEqual(@as(u8, 77), @intFromEnum(z.e));
    try testing.expectEqual(@as(u32, 4000), @intFromEnum(z.id));
    try testing.expectEqual(@as(u16, 9), @intFromEnum(z.oid.?));
    try testing.expectEqual(@as(u8, 5), z.k);
    // A named value still maps by name; an unnamed one that a newer enum names maps by raw value.
    var ib: B = .{};
    var nz: NX3 = .{};
    try testing.expectEqual(@as(?anyerror, null), restoreErr(NX3, gpa, &nz, image(&ib, "{e:enum(u8){b=1,_}}", &.{1})));
    try testing.expectEqual(Ne2.b, nz.e);
    try testing.expectEqual(@as(?anyerror, null), restoreErr(NX3, gpa, &nz, image(&ib, "{e:enum(u8){a=0,b=1,_}}", &.{2})));
    try testing.expectEqual(Ne2.c, nz.e);
    // Into an exhaustive enum an unnamed value must name a member by its raw value.
    const EX = struct { e: enum(u8) { a, b, c } = .a };
    var ex: EX = .{};
    try testing.expectEqual(@as(?anyerror, null), restoreErr(EX, gpa, &ex, image(&ib, "{e:enum(u8){a=0,b=1,_}}", &.{2})));
    try testing.expectEqual(@as(u8, 2), @intFromEnum(ex.e));
    try testing.expectEqual(@as(?anyerror, error.UnknownVariant), restoreErr(EX, gpa, &ex, image(&ib, "{e:enum(u8){a=0,b=1,_}}", &.{77})));
    // A wider raw value than the World's enum holds.
    const NS = struct { e: enum(u4) { a, _ } = .a };
    var ns: NS = .{};
    try testing.expectEqual(@as(?anyerror, error.OutOfRange), restoreErr(NS, gpa, &ns, image(&ib, "{e:enum(u8){a=0,_}}", &.{77})));
    // An exhaustive image enum keeps the strict member check, kept or dropped.
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(NX3, gpa, &nz, image(&ib, "{e:enum(u8){a=0,b=1}}", &.{77})));
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(NX2, gpa, &y, image(&ib, "{e:enum(u8){a=0,b=1};k:u8}", &.{ 77, 1 })));
    try testing.expectEqual(@as(?anyerror, null), restoreErr(NX2, gpa, &y, image(&ib, "{e:enum(u8){a=0,b=1,_};k:u8}", &.{ 77, 1 })));
    // Outside the declared width is damage in either kind.
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(NX2, gpa, &y, image(&ib, "{e:enum(u3){a=0,_};k:u8}", &.{ 8, 1 })));
}

test "enum signatures: member values must fit the width, and `_` only closes the list" {
    const gpa = testing.allocator;
    const V = struct { k: u8 = 0 };
    var v: V = .{};
    var ib: B = .{};
    const cases = [_]struct { []const u8, []const u8, ?anyerror }{
        .{ "{z:enum(u3){p=0,q=7};k:u8}", &.{ 7, 1 }, null },
        .{ "{z:enum(u3){p=0,q=8};k:u8}", &.{ 0, 1 }, error.BadImage },
        .{ "{z:enum(i4){p=-8,q=7};k:u8}", &.{ 0xf8, 1 }, null },
        .{ "{z:enum(i4){p=-9};k:u8}", &.{ 0, 1 }, error.BadImage },
        .{ "{z:enum(u0){p=1};k:u8}", &.{1}, error.BadImage },
        .{ "{z:enum(u8){_,p=1};k:u8}", &.{ 0, 1 }, error.BadImage },
        .{ "{z:enum(u8){p=1,_,q=2};k:u8}", &.{ 0, 1 }, error.BadImage },
        .{ "{z:enum(u8){_};k:u8}", &.{ 200, 1 }, null },
        .{ "{z:union(enum(u8){a=0,_}){a:u8};k:u8}", &.{ 1, 1 }, error.BadImage },
    };
    for (cases) |c| {
        v = .{};
        testing.expectEqual(c[2], restoreErr(V, gpa, &v, image(&ib, c[0], c[1]))) catch |err| {
            std.debug.print("case {s}\n", .{c[0]});
            return err;
        };
    }
}

test "a dropped table repeating a free slot is BadImage" {
    const gpa = testing.allocator;
    const V = struct { k: u8 = 0 };
    var v: V = .{};
    var ib: B = .{};
    var wb: B = .{};
    for ([_]u32{ 2, 2, 2, 1, 1, 1, 1 }) |n| wb.u32_(n);
    wb.u8_(1);
    try testing.expectEqual(@as(?anyerror, error.BadImage), restoreErr(V, gpa, &v, image(&ib, "{z:table{v:u8};k:u8}", wb.slice())));
    wb = .{};
    for ([_]u32{ 2, 2, 2, 1, 0, 1, 1 }) |n| wb.u32_(n);
    wb.u8_(1);
    try testing.expectEqual(@as(?anyerror, null), restoreErr(V, gpa, &v, image(&ib, "{z:table{v:u8};k:u8}", wb.slice())));
    try testing.expectEqual(@as(u8, 1), v.k);
}

// -- restore peak memory (GKIT-13.19) ----------------------------------------------------------------------------

/// Counts the bytes held through it: `now` and the most held since `mark`.
const Peak = struct {
    child: std.mem.Allocator,
    now: usize = 0,
    peak: usize = 0,

    fn allocator(p: *Peak) std.mem.Allocator {
        return .{ .ptr = p, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn mark(p: *Peak) void {
        p.peak = p.now;
    }
    fn grew(p: *Peak, old: usize, new: usize) void {
        p.now = p.now - old + new;
        p.peak = @max(p.peak, p.now);
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        const r = p.child.rawAlloc(len, a, ra) orelse return null;
        p.grew(0, len);
        return r;
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        if (!p.child.rawResize(m, a, n, ra)) return false;
        p.grew(m.len, n);
        return true;
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        const r = p.child.rawRemap(m, a, n, ra) orelse return null;
        p.grew(m.len, n);
        return r;
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        p.child.rawFree(m, a, ra);
        p.now -= m.len;
    }
};

const Wide64 = struct { v: u32 = 0, pad: [15]u32 = @splat(0) }; // 64 bytes
const PeakWorld = struct {
    t: TableOf(Wide64, .runtime, .{ .warn = false }) = .{},
    l: gk_world.ListOf(Wide64, .runtime, .{ .warn = false }) = .{},
    gold: u32 = 0,
};

test "a rewind holds the live World plus the saved containers at its peak, not twice the live World" {
    var pk: Peak = .{ .child = testing.allocator };
    const gpa = pk.allocator();
    const saved_cap = 8192;
    const live_cap = 8 * saved_cap;
    const x = try gpa.create(PeakWorld);
    x.* = .{};
    defer destroyWorld(gpa, x);
    try x.t.start(gpa, saved_cap);
    try x.l.start(gpa, saved_cap);
    for (0..1000) |i| {
        _ = try x.t.add(.{ .v = @intCast(i) });
        _ = try x.l.push(.{ .v = @intCast(i) });
    }
    const img = try snapshot.writeAlloc(testing.allocator, x, .{});
    defer testing.allocator.free(img);
    const h = gk_world.hash(x);
    const at_save = pk.now;

    // The run grows its containers, then rewinds.
    try x.t.resize(gpa, live_cap);
    try x.l.resize(gpa, live_cap);
    const live = pk.now;
    pk.mark();
    var report: Report = .{};
    _ = try snapshot.restore(gpa, img, x, &report);
    try testing.expectEqual(h, gk_world.hash(x));
    try testing.expectEqual(@as(u32, saved_cap), x.t.capacity());
    try testing.expectEqual(@as(u32, saved_cap), x.l.capacity());
    try testing.expectEqual(at_save, pk.now);
    const saved = pk.now - @sizeOf(PeakWorld);
    // The bound: the live World, the saved containers and 64 KiB for the scratch World struct and the parsed type
    // section. Measured: live 9224 KiB, saved 1153 KiB, peak 1156 KiB over the live World. Before GKIT-13.19 the
    // scratch World first took every container at the live capacity: 9227 KiB over it, twice the live World.
    try testing.expect(pk.peak <= live + saved + (64 << 10));
}

const MigInner1 = struct { turn: u32 = 0, bullets: Tab = .{} };
const MigInner2 = struct { turn: u32 = 0, bullets: Tab = .{}, more: Tab = .{} };
/// The saved World. `MigNew` adds containers the image lacks: a field (`extra`), one in a nested struct (`s.t`), an
/// array element (`arr[1]`), and one inside the optional and the union payload (`more`).
const MigOld = struct {
    t: Tab = .{},
    arr: [1]Lst = @splat(.{}),
    s: struct { a: u32 = 0 } = .{},
    o: ?MigInner1 = null,
    u: union(enum) { none, t: Tab, i: MigInner1 } = .none,
    gold: u32 = 0,
};
const MigNew = struct {
    t: Tab = .{},
    arr: [2]Lst = @splat(.{}),
    s: struct { a: u32 = 0, t: Tab = .{} } = .{},
    o: ?MigInner2 = null,
    u: union(enum) { none, t: Tab, i: MigInner2 } = .none,
    extra: Tab = .{},
    gold: u32 = 0,
};

fn migImage(gpa: std.mem.Allocator) ![]u8 {
    const x = try gpa.create(MigOld);
    x.* = .{ .s = .{ .a = 3 }, .gold = 11 };
    defer destroyWorld(gpa, x);
    try x.t.start(gpa, 6);
    _ = try x.t.add(.{ .v = 1 });
    _ = try x.t.add(.{ .v = 2 });
    try x.arr[0].start(gpa, 5);
    _ = try x.arr[0].push(.{ .v = 4 });
    x.o = .{ .turn = 7 };
    try x.o.?.bullets.start(gpa, 4);
    _ = try x.o.?.bullets.add(.{ .v = 5 });
    x.u = .{ .i = .{ .turn = 8 } };
    try x.u.i.bullets.start(gpa, 3);
    return snapshot.writeAlloc(gpa, x, .{});
}

fn migLive(gpa: std.mem.Allocator) !*MigNew {
    const y = try gpa.create(MigNew);
    y.* = .{ .gold = 5 };
    errdefer destroyWorld(gpa, y);
    try y.t.start(gpa, 100);
    _ = try y.t.add(.{ .v = 9 });
    try y.arr[0].start(gpa, 9);
    try y.arr[1].start(gpa, 7);
    try y.s.t.start(gpa, 12);
    y.u = .{ .t = .{} };
    try y.u.t.start(gpa, 8);
    try y.extra.start(gpa, 20);
    _ = try y.extra.add(.{ .v = 1 });
    return y;
}

test "a migrating restore is atomic at every allocation, budget and late BadImage; lacked containers start like live" {
    const ta = testing.allocator;
    const img = try migImage(ta);
    defer ta.free(img);
    var report: Report = .{};

    // Every allocation fails once: the live World (hash, capacities, storage pointers: all of its bytes) is unchanged.
    const live = try migLive(ta);
    defer destroyWorld(ta, live);
    const h0 = gk_world.hash(live);
    const before = try ta.dupe(u8, std.mem.asBytes(live));
    defer ta.free(before);
    var i: usize = 0;
    while (true) : (i += 1) {
        var fa = std.testing.FailingAllocator.init(ta, .{ .fail_index = i });
        if (snapshot.restore(fa.allocator(), img, live, &report)) |_| {
            try testing.expect(!fa.has_induced_failure);
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(h0, gk_world.hash(live));
            try testing.expectEqualSlices(u8, before, std.mem.asBytes(live));
        }
    }
    try testing.expect(i > 6);
    // Image containers take the saved capacity, lacked ones the live World's (unstarted inside the optional and union).
    try testing.expectEqual(@as(u32, 6), live.t.capacity());
    try testing.expectEqual(@as(u32, 2), live.t.count());
    try testing.expectEqual(@as(u32, 5), live.arr[0].capacity());
    try testing.expectEqual(@as(u32, 1), live.arr[0].len());
    try testing.expectEqual(@as(u32, 7), live.arr[1].capacity());
    try testing.expectEqual(@as(u32, 3), live.s.a);
    try testing.expectEqual(@as(u32, 12), live.s.t.capacity());
    try testing.expectEqual(@as(u32, 7), live.o.?.turn);
    try testing.expectEqual(@as(u32, 4), live.o.?.bullets.capacity());
    try testing.expectEqual(@as(u32, 0), live.o.?.more.capacity());
    try testing.expectEqual(@as(u32, 8), live.u.i.turn);
    try testing.expectEqual(@as(u32, 3), live.u.i.bullets.capacity());
    try testing.expectEqual(@as(u32, 0), live.u.i.more.capacity());
    try testing.expectEqual(@as(u32, 20), live.extra.capacity());
    try testing.expectEqual(@as(u32, 0), live.extra.count());
    try testing.expectEqual(@as(u32, 11), live.gold);

    // Every budget short of the image's containers fails at one of them and changes nothing.
    const b = try migLive(ta);
    defer destroyWorld(ta, b);
    const bb = try ta.dupe(u8, std.mem.asBytes(b));
    defer ta.free(bb);
    var budget: usize = 0;
    while (true) : (budget += 1) {
        if (snapshot.restoreWith(ta, img, b, &report, .{ .max_container_bytes = budget })) |_| break else |err| {
            try testing.expectEqual(error.RestoreBudgetExceeded, err);
            try testing.expectEqualSlices(u8, bb, std.mem.asBytes(b));
        }
    }
    // t (6 slots of 4-byte rows, 20 bytes a slot plus a mask word), arr[0] (5 x 4), o.bullets (4), u.i.bullets (3).
    try testing.expectEqual(@as(usize, 128 + 20 + 88 + 68), budget);
    try testing.expectEqual(@as(u32, 20), b.extra.capacity());

    // A byte past the World: BadImage after every image container was allocated, and nothing changes.
    const c = try migLive(ta);
    defer destroyWorld(ta, c);
    const cb = try ta.dupe(u8, std.mem.asBytes(c));
    defer ta.free(cb);
    const at = 32 + std.mem.readInt(u32, img[28..32], .little); // the world section's length
    const wl = std.mem.readInt(u32, img[at..][0..4], .little);
    const long = try ta.alloc(u8, img.len + 1);
    defer ta.free(long);
    @memcpy(long[0 .. at + 4 + wl], img[0 .. at + 4 + wl]);
    std.mem.writeInt(u32, long[at..][0..4], wl + 1, .little);
    long[at + 4 + wl] = 0;
    @memcpy(long[at + 5 + wl ..], img[at + 4 + wl ..]);
    try testing.expectError(error.BadImage, snapshot.restore(ta, long, c, &report));
    try testing.expectEqualSlices(u8, cb, std.mem.asBytes(c));
}

const CleanW = struct {
    arr: [2]Tab = @splat(.{}),
    o_null: ?Tab = null,
    o_set: ?Tab = null,
    u: union(enum) { none, t: Tab } = .none,
};

test "an unchanged container array, optional and union restore clean" {
    const gpa = testing.allocator;
    const x = try gpa.create(CleanW);
    x.* = .{};
    defer destroyWorld(gpa, x);
    try x.arr[0].start(gpa, 6);
    _ = try x.arr[0].add(.{ .v = 1 });
    try x.arr[1].start(gpa, 3);
    x.o_set = .{};
    try x.o_set.?.start(gpa, 4);
    _ = try x.o_set.?.add(.{ .v = 2 });
    x.u = .{ .t = .{} };
    try x.u.t.start(gpa, 5);
    _ = try x.u.t.add(.{ .v = 3 });
    const img = try snapshot.writeAlloc(gpa, x, .{});
    defer gpa.free(img);

    const y = try gpa.create(CleanW);
    y.* = .{};
    defer destroyWorld(gpa, y);
    var report: Report = .{};
    _ = try snapshot.restore(gpa, img, y, &report);
    try testing.expectEqual(@as(u32, 0), report.converted.count);
    try testing.expect(report.isClean());
    try testing.expectEqual(gk_world.hash(x), gk_world.hash(y));
    try testing.expect(y.o_null == null);
    try testing.expectEqual(@as(u32, 1), y.o_set.?.count());
    try testing.expectEqual(@as(u32, 1), y.u.t.count());
}

test "a changed container array, optional and union are still reported converted" {
    const gpa = testing.allocator;
    const Row2 = struct { v: u32 = 0, w: u8 = 0 };
    const Tab2 = TableOf(Row2, .runtime, .{ .warn = false });
    const Old = struct { arr: [2]Tab = @splat(.{}), o: ?Tab = null, u: union(enum) { none, t: Tab } = .none, grown: [2]Tab = @splat(.{}), v: union(enum) { none, t: Tab } = .none };
    const New = struct {
        arr: [2]Tab2 = @splat(.{}),
        o: ?Tab2 = null,
        u: union(enum) { none, t: Tab2 } = .none,
        grown: [3]Tab = @splat(.{}),
        v: union(enum) { none, t: Tab, extra: u8 } = .none,
    };
    const x = try gpa.create(Old);
    x.* = .{};
    defer destroyWorld(gpa, x);
    try x.arr[0].start(gpa, 4);
    x.o = .{};
    try x.o.?.start(gpa, 4);
    x.u = .{ .t = .{} };
    try x.u.t.start(gpa, 4);
    const img = try snapshot.writeAlloc(gpa, x, .{});
    defer gpa.free(img);

    const y = try gpa.create(New);
    y.* = .{};
    defer destroyWorld(gpa, y);
    var report: Report = .{};
    _ = try snapshot.restore(gpa, img, y, &report);
    try testing.expect(!report.isClean());
    try testing.expect(report.converted.contains("New.arr"));
    try testing.expect(report.converted.contains("New.o"));
    try testing.expect(report.converted.contains("New.u"));
    try testing.expect(report.converted.contains("New.grown"));
    try testing.expect(report.converted.contains("New.v"));
}

// ---------------------------------------------------------------------------------------------------------------
// on_field_error = .default (GKIT-D68)

const FRow1 = struct { a: u32 = 0, hp: i32 = 0 };
const FRow2 = struct { a: u32 = 0, hp: u16 = 9 };
const FKind = enum { x, y };
const FWorld1 = struct {
    kept: u32 = 0,
    narrow: u32 = 0,
    kind: u32 = 0,
    rows: TableOf(FRow1, 8, .{ .warn = false }) = .{},
};
const FWorld2 = struct {
    kept: u32 = 0,
    narrow: u8 = 3,
    kind: FKind = .y,
    added: u16 = 7,
    rows: TableOf(FRow2, 8, .{ .warn = false }) = .{},
};

fn fImage(gpa: std.mem.Allocator) ![]u8 {
    var w: FWorld1 = .{ .kept = 42, .narrow = 1000, .kind = 1 };
    _ = try w.rows.add(.{ .a = 1, .hp = 10 });
    _ = try w.rows.add(.{ .a = 2, .hp = -5 });
    _ = try w.rows.add(.{ .a = 3, .hp = 30 });
    _ = try w.rows.add(.{ .a = 4, .hp = -1 });
    return snapshot.writeAlloc(gpa, &w, .{});
}

test "on_field_error: .fail names the field and changes nothing" {
    const gpa = testing.allocator;
    const img = try fImage(gpa);
    defer gpa.free(img);
    var w: FWorld2 = .{ .kept = 5 };
    var report: Report = .{};
    try testing.expectError(error.OutOfRange, snapshot.restoreWith(gpa, img, &w, &report, .{}));
    try testing.expectEqualStrings("FWorld2.narrow", report.failedPath());
    try testing.expectEqual(@as(u32, 5), w.kept);
    try testing.expectEqual(@as(u32, 0), report.reset.count);
}

test "on_field_error: .default resets the failing fields, converts the rest, and lists each path once" {
    const gpa = testing.allocator;
    const img = try fImage(gpa);
    defer gpa.free(img);
    var w: FWorld2 = .{ .kept = 5 };
    var report: Report = .{};
    _ = try snapshot.restoreWith(gpa, img, &w, &report, .{ .on_field_error = .default });
    try testing.expectEqual(@as(u32, 42), w.kept);
    try testing.expectEqual(@as(u8, 3), w.narrow);
    try testing.expectEqual(FKind.y, w.kind);
    try testing.expectEqual(@as(u16, 7), w.added);
    try testing.expect(report.added.contains("FWorld2.added"));
    try testing.expectEqual(@as(u32, 4), w.rows.count());
    const want = [_]struct { a: u32, hp: u16 }{ .{ .a = 1, .hp = 10 }, .{ .a = 2, .hp = 9 }, .{ .a = 3, .hp = 30 }, .{ .a = 4, .hp = 9 } };
    for (want, 0..) |x, i| {
        const row = w.rows.read(.{ .index = @intCast(i), .generation = 1 }).?;
        try testing.expectEqual(x.a, row.a);
        try testing.expectEqual(x.hp, row.hp);
    }
    try testing.expectEqual(@as(u32, 3), report.reset.count);
    try testing.expect(report.reset.contains("FWorld2.narrow"));
    try testing.expect(report.reset.contains("FWorld2.kind"));
    try testing.expect(report.reset.contains("FWorld2.rows.FRow2.hp"));
    try testing.expectEqualStrings("", report.failedPath());
    try testing.expect(!report.isClean());
}

test "on_field_error: .default still fails on damage and leaves the World unchanged" {
    const gpa = testing.allocator;
    const S = struct { narrow: u8 = 3, ok: bool = false, kept: u8 = 1 };
    var w: S = .{ .narrow = 9, .ok = true, .kept = 8 };
    var world: B = .{};
    world.u32_(1000); // narrow: OutOfRange, reset
    world.u8_(2); // ok: not a bool
    world.u8_(7);
    var img: B = .{};
    var report: Report = .{};
    try testing.expectError(error.BadImage, snapshot.restoreWith(gpa, image(&img, "{narrow:u32;ok:bool;kept:u8}", world.slice()), &w, &report, .{ .on_field_error = .default }));
    try testing.expectEqual(@as(u8, 9), w.narrow);
    try testing.expect(w.ok);
    try testing.expectEqual(@as(u8, 8), w.kept);

    // A failing field whose own bytes are damaged is damage, not a reset.
    const E1 = struct { k: enum(u8) { a, b } = .a };
    const T = struct { k: u8 = 0 };
    _ = E1;
    var t: T = .{ .k = 4 };
    var w2: B = .{};
    w2.u8_(9); // not a member of the image enum
    var img2: B = .{};
    try testing.expectError(error.BadImage, snapshot.restoreWith(gpa, image(&img2, "{k:enum(u8){a=0;b=1}}", w2.slice()), &t, &report, .{ .on_field_error = .default }));
    try testing.expectEqual(@as(u8, 4), t.k);
}

test "on_field_error: .default empties a comptime container whose rows no longer fit" {
    const gpa = testing.allocator;
    const Big = struct { kept: u32 = 0, rows: TableOf(FRow2, 16, .{ .warn = false }) = .{} };
    const Small = struct { kept: u32 = 0, rows: TableOf(FRow2, 4, .{ .warn = false }) = .{}, other: u8 = 0 };
    var big: Big = .{ .kept = 8 };
    for (0..10) |i| _ = try big.rows.add(.{ .a = @intCast(i) });
    const img = try snapshot.writeAlloc(gpa, &big, .{});
    defer gpa.free(img);
    var small: Small = .{};
    _ = try small.rows.add(.{ .a = 99 });
    var report: Report = .{};
    try testing.expectError(error.CapacityExceeded, snapshot.restoreWith(gpa, img, &small, &report, .{}));
    try testing.expectEqualStrings("Small.rows", report.failedPath());
    try testing.expectEqual(@as(u32, 1), small.rows.count());

    _ = try snapshot.restoreWith(gpa, img, &small, &report, .{ .on_field_error = .default });
    try testing.expectEqual(@as(u32, 8), small.kept);
    try testing.expectEqual(@as(u32, 0), small.rows.count());
    try testing.expectEqual(@as(u32, 1), report.reset.count);
    try testing.expect(report.reset.contains("Small.rows"));
    try testing.expectEqualStrings("", report.failedPath());
    _ = try small.rows.add(.{}); // usable
}

test "on_field_error: .default releases a half-read container field; a changed struct field starts like the live World's" {
    const gpa = testing.allocator;
    const U1 = union(enum) { t: Tab, x: u8 };
    const U2 = union(enum) { t: Tab, n: u8 };
    const A1 = struct { arr: [2]U1 = .{ .{ .x = 0 }, .{ .x = 0 } }, gold: u32 = 0 };
    const A2 = struct { arr: [2]U2 = .{ .{ .n = 1 }, .{ .n = 2 } }, gold: u32 = 0 };
    var a1: A1 = .{ .gold = 4 };
    a1.arr[0] = .{ .t = .{} };
    defer gk_world.memory.releaseRuntime(gpa, &a1);
    try a1.arr[0].t.start(gpa, 16);
    _ = try a1.arr[0].t.add(.{ .v = 1 });
    a1.arr[1] = .{ .x = 5 }; // a variant A2 lacks, after elem 0 allocated its table
    const img = try snapshot.writeAlloc(gpa, &a1, .{});
    defer gpa.free(img);
    var a2: A2 = .{};
    defer gk_world.memory.releaseRuntime(gpa, &a2);
    var report: Report = .{};
    try testing.expectError(error.UnknownVariant, snapshot.restoreWith(gpa, img, &a2, &report, .{}));
    _ = try snapshot.restoreWith(gpa, img, &a2, &report, .{ .on_field_error = .default });
    try testing.expectEqual(@as(u32, 4), a2.gold);
    try testing.expectEqual(@as(u8, 1), a2.arr[0].n);
    try testing.expectEqual(@as(u8, 2), a2.arr[1].n);
    try testing.expect(report.reset.contains("A2.arr"));
    try testing.expectEqual(@as(u32, 1), report.reset.count);

    // A u32 became a struct with a runtime container: the field resets and the container starts like the live World's.
    const S1 = struct { g: u32 = 5, x: u32 = 9 };
    const S2 = struct { g: struct { l: Lst = .{} } = .{}, x: u32 = 0 };
    var s1: S1 = .{};
    const img2 = try snapshot.writeAlloc(gpa, &s1, .{});
    defer gpa.free(img2);
    var s2: S2 = .{};
    defer gk_world.memory.releaseRuntime(gpa, &s2);
    try s2.g.l.start(gpa, 10);
    _ = try snapshot.restoreWith(gpa, img2, &s2, &report, .{ .on_field_error = .default });
    try testing.expectEqual(@as(u32, 9), s2.x);
    try testing.expectEqual(@as(u32, 10), s2.g.l.capacity());
    try testing.expectEqual(@as(u32, 0), s2.g.l.len());
    try testing.expect(report.reset.contains("S2.g"));
}

test "on_field_error: .default resets to the value the enclosing default gives, per field and per array element" {
    const gpa = testing.allocator;
    const Stats1 = struct { hp: u32 = 0, lvl: u8 = 0 };
    const Stats2 = struct { hp: u16 = 1, lvl: u8 = 0 };
    const W1 = struct { hero: Stats1 = .{}, units: [3]Stats1 = @splat(.{}) };
    const W2 = struct { hero: Stats2 = .{ .hp = 100 }, units: [3]Stats2 = .{ .{ .hp = 5 }, .{ .hp = 6 }, .{ .hp = 7 } } };
    var w1: W1 = .{ .hero = .{ .hp = 70_000, .lvl = 3 } };
    w1.units[0] = .{ .hp = 11, .lvl = 1 };
    w1.units[1] = .{ .hp = 90_000, .lvl = 2 };
    w1.units[2] = .{ .hp = 80_000, .lvl = 4 };
    const img = try snapshot.writeAlloc(gpa, &w1, .{});
    defer gpa.free(img);
    var w2: W2 = .{};
    var report: Report = .{};
    _ = try snapshot.restoreWith(gpa, img, &w2, &report, .{ .on_field_error = .default });
    try testing.expectEqual(@as(u16, 100), w2.hero.hp); // the field default `.{ .hp = 100 }`, not Stats2's 1
    try testing.expectEqual(@as(u8, 3), w2.hero.lvl);
    try testing.expectEqual(@as(u16, 11), w2.units[0].hp);
    try testing.expectEqual(@as(u16, 6), w2.units[1].hp); // each element its own array default
    try testing.expectEqual(@as(u16, 7), w2.units[2].hp);
    try testing.expectEqual(@as(u8, 4), w2.units[2].lvl);
    try testing.expectEqual(@as(u32, 2), report.reset.count);
    try testing.expect(report.reset.contains("W2.hero.hp"));
    try testing.expect(report.reset.contains("W2.units[].hp"));
}

test "on_field_error: .default in lists of a changed row type inside an array resets per row; every list starts once" {
    const gpa = testing.allocator;
    const R1 = struct { v: u32 = 0 };
    const R2 = struct { v: u8 = 0 };
    const Slot1 = struct { lists: [2]gk_world.ListOf(R1, .runtime, .{ .warn = false }) = .{ .{}, .{} } };
    const Slot2 = struct { lists: [2]gk_world.ListOf(R2, .runtime, .{ .warn = false }) = .{ .{}, .{} }, tag: u8 = 0 };
    const W1 = struct { slots: [2]Slot1 = .{ .{}, .{} } };
    const W2 = struct { slots: [2]Slot2 = .{ .{}, .{} } };
    var w1: W1 = .{};
    defer gk_world.memory.releaseRuntime(gpa, &w1);
    for (&w1.slots, 0..) |*slot, i| for (&slot.lists, 0..) |*l, j| {
        try l.start(gpa, 4);
        // Slot 1's first list holds a value a u8 cannot: only that row's field resets.
        _ = try l.push(.{ .v = if (i == 1 and j == 0) 300 else @intCast(10 * i + j + 1) });
        _ = try l.push(.{ .v = 7 });
    };
    const img = try snapshot.writeAlloc(gpa, &w1, .{});
    defer gpa.free(img);
    var w2: W2 = .{};
    defer gk_world.memory.releaseRuntime(gpa, &w2);
    for (&w2.slots) |*slot| for (&slot.lists) |*l| try l.start(gpa, 8);
    var report: Report = .{};
    _ = try snapshot.restoreWith(gpa, img, &w2, &report, .{ .on_field_error = .default });
    for (w2.slots, 0..) |slot, i| for (slot.lists, 0..) |l, j| {
        try testing.expectEqual(@as(u32, 4), l.capacity()); // the saved capacity, allocated once by the read
        try testing.expectEqual(@as(u32, 2), l.len());
        const want: u8 = if (i == 1 and j == 0) 0 else @intCast(10 * i + j + 1);
        try testing.expectEqual(want, l.read(0).?.v);
        try testing.expectEqual(@as(u8, 7), l.read(1).?.v);
    };
    try testing.expectEqual(@as(u32, 1), report.reset.count);
}

test "startLike starts only unstarted containers: a reset member's instances read before stay as read" {
    const gpa = testing.allocator;
    const S = struct { lists: [2]Lst = .{ .{}, .{} } };
    var live: S = .{};
    defer gk_world.memory.releaseRuntime(gpa, &live);
    for (&live.lists) |*l| try l.start(gpa, 8);
    var dst: S = .{};
    defer gk_world.memory.releaseRuntime(gpa, &dst);
    try dst.lists[0].start(gpa, 3);
    _ = try dst.lists[0].push(.{});
    try gk_world.memory.startLike(gpa, &dst, &live);
    try testing.expectEqual(@as(u32, 3), dst.lists[0].capacity());
    try testing.expectEqual(@as(u32, 1), dst.lists[0].len());
    try testing.expectEqual(@as(u32, 8), dst.lists[1].capacity());
}

test "memory.copy: an independent copy with the same hash; no allocation once capacities match" {
    const gpa = testing.allocator;
    const CW = struct {
        gold: u32 = 0,
        tab: Tab = .{},
        lst: Lst = .{},
        fixed: gk_world.List(Row, 4) = .{},
        cols: gk_world.ListOf(Row, .runtime, .{ .warn = false, .layout = .rows }) = .{},
        maybe: ?struct { l: Lst = .{} } = null,
    };
    var src: CW = .{ .gold = 7 };
    defer gk_world.memory.releaseRuntime(gpa, &src);
    try src.tab.start(gpa, 8);
    try src.lst.start(gpa, 4);
    try src.cols.start(gpa, 2);
    const id = try src.tab.add(.{ .v = 1 });
    _ = try src.tab.add(.{ .v = 2 });
    _ = src.tab.remove(id);
    _ = try src.lst.push(.{ .v = 3 });
    _ = try src.fixed.push(.{ .v = 4 });
    _ = try src.cols.push(.{ .v = 5 });
    var dst: CW = .{};
    defer gk_world.memory.releaseRuntime(gpa, &dst);
    try gk_world.memory.copy(gpa, &dst, &src);
    try testing.expectEqual(snapshot.hash(&src), snapshot.hash(&dst));
    try testing.expect(dst.tab.store.data.v.ptr != src.tab.store.data.v.ptr);

    // The same capacities again: no allocation at all, and the copy follows the source.
    _ = try src.tab.add(.{ .v = 9 });
    src.gold = 8;
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try gk_world.memory.copy(failing.allocator(), &dst, &src);
    try testing.expectEqual(snapshot.hash(&src), snapshot.hash(&dst));

    // A changed capacity reallocates; the source changing afterwards leaves the copy alone.
    try src.lst.resize(gpa, 16);
    try gk_world.memory.copy(gpa, &dst, &src);
    try testing.expectEqual(@as(u32, 16), dst.lst.capacity());
    const before = snapshot.hash(&dst);
    src.lst.clear();
    try testing.expectEqual(before, snapshot.hash(&dst));

    // An optional holding a container is copied fresh each time, and freed when the source's turns null.
    src.maybe = .{};
    try src.maybe.?.l.start(gpa, 3);
    _ = try src.maybe.?.l.push(.{ .v = 6 });
    try gk_world.memory.copy(gpa, &dst, &src);
    try testing.expectEqual(snapshot.hash(&src), snapshot.hash(&dst));
    try testing.expect(dst.maybe.?.l.store.data.v.ptr != src.maybe.?.l.store.data.v.ptr);
    // While it stays non-null the copy reuses its storage: no allocation.
    _ = try src.maybe.?.l.push(.{ .v = 7 });
    var failing2 = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try gk_world.memory.copy(failing2.allocator(), &dst, &src);
    try testing.expectEqual(snapshot.hash(&src), snapshot.hash(&dst));
    gk_world.memory.releaseRuntime(gpa, &src.maybe.?);
    src.maybe = null;
    try gk_world.memory.copy(gpa, &dst, &src);
    try testing.expect(dst.maybe == null);
}

test "memory.copy: a non-null optional or a same-tag union holding a runtime list copies without allocating" {
    const gpa = testing.allocator;
    const Fight = struct { wave: u32 = 0, bullets: Lst = .{} };
    const Phase = union(enum) { idle: void, fight: Fight };
    const CW = struct { battle: ?Fight = null, phase: Phase = .idle };
    var src: CW = .{ .battle = .{ .wave = 1 }, .phase = .{ .fight = .{} } };
    defer gk_world.memory.releaseRuntime(gpa, &src);
    try src.battle.?.bullets.start(gpa, 64);
    try src.phase.fight.bullets.start(gpa, 32);
    var dst: CW = .{};
    defer gk_world.memory.releaseRuntime(gpa, &dst);
    try gk_world.memory.copy(gpa, &dst, &src);
    for (0..10) |t| {
        _ = try src.battle.?.bullets.push(.{ .v = @intCast(t) });
        _ = try src.phase.fight.bullets.push(.{ .v = @intCast(t) });
        src.battle.?.wave += 1;
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
        try gk_world.memory.copy(failing.allocator(), &dst, &src);
        try testing.expectEqual(snapshot.hash(&src), snapshot.hash(&dst));
    }
    try testing.expectEqual(@as(u32, 10), dst.battle.?.bullets.len());
    // A changed tag releases and copies fresh.
    gk_world.memory.releaseRuntime(gpa, &src.phase);
    src.phase = .idle;
    try gk_world.memory.copy(gpa, &dst, &src);
    try testing.expect(dst.phase == .idle);
    // Non-null, then null, then non-null again: presence changes release and copy fresh.
    gk_world.memory.releaseRuntime(gpa, &src.battle);
    src.battle = null;
    try gk_world.memory.copy(gpa, &dst, &src);
    try testing.expect(dst.battle == null);
    src.battle = .{ .wave = 9 };
    try src.battle.?.bullets.start(gpa, 16);
    _ = try src.battle.?.bullets.push(.{ .v = 5 });
    try gk_world.memory.copy(gpa, &dst, &src);
    try testing.expectEqual(snapshot.hash(&src), snapshot.hash(&dst));
    try testing.expectEqual(@as(u32, 16), dst.battle.?.bullets.capacity());
    try testing.expectEqual(@as(u32, 5), dst.battle.?.bullets.read(0).?.v);
    _ = try src.battle.?.bullets.push(.{ .v = 6 });
    try testing.expectEqual(@as(u32, 1), dst.battle.?.bullets.len()); // independent storage
}

test "lacking = .take: a container saved unstarted is the live one; one saved smaller grows to the live capacity" {
    const gpa = testing.allocator;
    const W = struct { gold: u32 = 0, drops: Lst = .{}, tab: Tab = .{} };
    // Scenario A: the old build never started `drops`; the new `start` does.
    var old: W = .{ .gold = 5 };
    defer gk_world.memory.releaseRuntime(gpa, &old);
    try old.tab.start(gpa, 4);
    const kept = try old.tab.add(.{ .v = 1 });
    _ = try old.tab.add(.{ .v = 2 });
    const img_a = try snapshot.writeAlloc(gpa, &old, .{});
    defer gpa.free(img_a);
    // Scenario B: the image holds `drops` at 64 rows of capacity; the new `start` raises it to 256 (and the table to 16).
    try old.drops.start(gpa, 64);
    for (0..64) |i| _ = try old.drops.push(.{ .v = @intCast(i) });
    const img_b = try snapshot.writeAlloc(gpa, &old, .{});
    defer gpa.free(img_b);

    for ([_]memory_Lacking{ .take, .start_like }) |how| {
        var live: W = .{};
        defer gk_world.memory.releaseRuntime(gpa, &live);
        try live.drops.start(gpa, 64);
        _ = try live.drops.push(.{ .v = 99 });
        try live.tab.start(gpa, 4);
        var report: Report = .{};
        _ = try snapshot.restoreWith(gpa, img_a, &live, &report, .{ .on_field_error = .default, .lacking = how });
        try testing.expectEqual(@as(u32, 5), live.gold);
        if (how == .take) {
            try testing.expectEqual(@as(u32, 64), live.drops.capacity());
            try testing.expectEqual(@as(u32, 99), live.drops.read(0).?.v);
            _ = try live.drops.push(.{ .v = 100 });
        } else try testing.expectEqual(@as(u32, 0), live.drops.capacity()); // exact: a rewind replays the saved run
        try testing.expectEqual(@as(u32, 1), live.tab.read(kept).?.v);
    }
    for ([_]memory_Lacking{ .take, .start_like }) |how| {
        var live: W = .{};
        defer gk_world.memory.releaseRuntime(gpa, &live);
        try live.drops.start(gpa, 256);
        try live.tab.start(gpa, 16);
        var report: Report = .{};
        _ = try snapshot.restoreWith(gpa, img_b, &live, &report, .{ .on_field_error = .default, .lacking = how });
        try testing.expectEqual(@as(u32, 64), live.drops.len());
        try testing.expectEqual(@as(u32, 63), live.drops.read(63).?.v);
        try testing.expectEqual(@as(u32, 1), live.tab.read(kept).?.v);
        if (how == .take) {
            try testing.expectEqual(@as(u32, 256), live.drops.capacity());
            _ = try live.drops.push(.{ .v = 64 }); // the replayed tick that overflowed 64 now fits
            try testing.expectEqual(@as(u32, 16), live.tab.capacity());
            for (0..14) |_| _ = try live.tab.add(.{ .v = 3 });
            try testing.expectEqual(@as(u32, 1), live.tab.read(kept).?.v);
        } else {
            try testing.expectEqual(@as(u32, 64), live.drops.capacity());
            try testing.expectEqual(@as(u32, 4), live.tab.capacity());
        }
    }
}

test "lacking = .take: a member reset in one array element still grows and fills the elements that read fine" {
    const gpa = testing.allocator;
    const F1 = struct { wave: u32 = 0, bullets: Lst = .{} };
    const F2 = struct { wave: u32 = 0, bullets: Lst = .{}, boss: u32 = 0 };
    const S1 = union(enum) { a: F1, c: F1 };
    const S2 = union(enum) { a: F2 }; // no `c`: an element saved as `c` resets its `slot`
    const U1 = struct { slot: S1 = .{ .a = .{} } };
    const U2 = struct { slot: S2 = .{ .a = .{} }, added: u32 = 0 };
    const W1 = struct { units: [2]U1 = @splat(.{}) };
    const W2 = struct { units: [2]U2 = @splat(.{}) };
    var old: W1 = .{ .units = .{ .{ .slot = .{ .a = .{ .wave = 3 } } }, .{ .slot = .{ .c = .{ .wave = 4 } } } } };
    defer gk_world.memory.releaseRuntime(gpa, &old);
    try old.units[0].slot.a.bullets.start(gpa, 16);
    _ = try old.units[0].slot.a.bullets.push(.{ .v = 1 });
    try old.units[1].slot.c.bullets.start(gpa, 16);
    const img = try snapshot.writeAlloc(gpa, &old, .{});
    defer gpa.free(img);

    var live: W2 = .{};
    defer gk_world.memory.releaseRuntime(gpa, &live);
    for (&live.units, 0..) |*u, i| {
        try u.slot.a.bullets.start(gpa, 64);
        u.slot.a.boss = 70 + @as(u32, @intCast(i));
        u.added = 7 + @as(u32, @intCast(i));
    }
    _ = try live.units[1].slot.a.bullets.push(.{ .v = 9 });
    var report: Report = .{};
    _ = try snapshot.restoreWith(gpa, img, &live, &report, .{ .on_field_error = .default, .lacking = .take });
    try testing.expect(report.reset.contains("W2.units[].slot"));
    // Read fine: the image's rows at the live capacity, and the field added since the save from `start`.
    try testing.expectEqual(@as(u32, 3), live.units[0].slot.a.wave);
    try testing.expectEqual(@as(u32, 64), live.units[0].slot.a.bullets.capacity());
    try testing.expectEqual(@as(u32, 1), live.units[0].slot.a.bullets.read(0).?.v);
    try testing.expectEqual(@as(u32, 70), live.units[0].slot.a.boss);
    // Reset: default plain data, the live list, and the added field from `start`.
    try testing.expectEqual(@as(u32, 0), live.units[1].slot.a.wave);
    try testing.expectEqual(@as(u32, 64), live.units[1].slot.a.bullets.capacity());
    try testing.expectEqual(@as(u32, 9), live.units[1].slot.a.bullets.read(0).?.v);
    try testing.expectEqual(@as(u32, 71), live.units[1].slot.a.boss);
    try testing.expectEqual(@as(u32, 7), live.units[0].added);
    try testing.expectEqual(@as(u32, 8), live.units[1].added);
}

test "lacking = .take: a present optional and a same-tag union pair with the live World's" {
    const gpa = testing.allocator;
    const F1 = struct { wave: u32 = 0, bullets: Lst = .{} };
    const F2 = struct { wave: u32 = 0, bullets: Lst = .{}, boss: u32 = 0 };
    const P1 = union(enum) { idle: void, fight: F1 };
    const P2 = union(enum) { idle: void, fight: F2 };
    const W1 = struct { battle: ?F1 = null, phase: P1 = .idle };
    const W2 = struct { battle: ?F2 = null, phase: P2 = .idle };
    var old: W1 = .{ .battle = .{ .wave = 3 }, .phase = .{ .fight = .{ .wave = 4 } } };
    defer gk_world.memory.releaseRuntime(gpa, &old);
    try old.battle.?.bullets.start(gpa, 8);
    _ = try old.battle.?.bullets.push(.{ .v = 1 });
    try old.phase.fight.bullets.start(gpa, 8);
    const img = try snapshot.writeAlloc(gpa, &old, .{});
    defer gpa.free(img);

    {
        var live: W2 = .{ .battle = .{ .boss = 77 }, .phase = .{ .fight = .{ .boss = 55 } } };
        defer gk_world.memory.releaseRuntime(gpa, &live);
        try live.battle.?.bullets.start(gpa, 32);
        try live.phase.fight.bullets.start(gpa, 32);
        var report: Report = .{};
        _ = try snapshot.restoreWith(gpa, img, &live, &report, .{ .on_field_error = .default, .lacking = .take });
        try testing.expectEqual(@as(u32, 3), live.battle.?.wave);
        try testing.expectEqual(@as(u32, 77), live.battle.?.boss);
        try testing.expectEqual(@as(u32, 32), live.battle.?.bullets.capacity());
        try testing.expectEqual(@as(u32, 1), live.battle.?.bullets.read(0).?.v);
        try testing.expectEqual(@as(u32, 4), live.phase.fight.wave);
        try testing.expectEqual(@as(u32, 55), live.phase.fight.boss);
        try testing.expectEqual(@as(u32, 32), live.phase.fight.bullets.capacity());
    }
    {
        // The live World has neither: the image's values with their saved capacities, added fields at their defaults.
        var live: W2 = .{};
        defer gk_world.memory.releaseRuntime(gpa, &live);
        var report: Report = .{};
        _ = try snapshot.restoreWith(gpa, img, &live, &report, .{ .on_field_error = .default, .lacking = .take });
        try testing.expectEqual(@as(u32, 0), live.battle.?.boss);
        try testing.expectEqual(@as(u32, 8), live.battle.?.bullets.capacity());
        try testing.expectEqual(@as(u32, 0), live.phase.fight.boss);
    }
}

test "lacking = .take: every allocation failure leaves the live World whole" {
    const gpa = testing.allocator;
    const V1 = struct { drops: Lst = .{}, tab: Tab = .{} };
    const V2 = struct { drops: Lst = .{}, tab: Tab = .{}, extra: Lst = .{} };
    var old: V1 = .{};
    defer gk_world.memory.releaseRuntime(gpa, &old);
    try old.drops.start(gpa, 4);
    _ = try old.drops.push(.{ .v = 1 });
    const img = try snapshot.writeAlloc(gpa, &old, .{});
    defer gpa.free(img);
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var live: V2 = .{};
        defer gk_world.memory.releaseRuntime(gpa, &live);
        try live.drops.start(gpa, 32);
        _ = try live.drops.push(.{ .v = 99 });
        try live.tab.start(gpa, 8);
        try live.extra.start(gpa, 8);
        _ = try live.extra.push(.{ .v = 5 });
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        var report: Report = .{};
        if (snapshot.restoreWith(failing.allocator(), img, &live, &report, .{ .on_field_error = .default, .lacking = .take })) |_| {
            try testing.expectEqual(@as(u32, 32), live.drops.capacity());
            try testing.expectEqual(@as(u32, 1), live.drops.read(0).?.v);
            try testing.expectEqual(@as(u32, 8), live.tab.capacity());
            try testing.expectEqual(@as(u32, 5), live.extra.read(0).?.v);
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(@as(u32, 32), live.drops.capacity());
            try testing.expectEqual(@as(u32, 99), live.drops.read(0).?.v);
            try testing.expectEqual(@as(u32, 8), live.tab.capacity());
            try testing.expectEqual(@as(u32, 5), live.extra.read(0).?.v);
        }
    }
    try testing.expect(fail_index > 0);
}

test "lacking = .take: every field the image lacks keeps the live World's value; .start_like gives defaults" {
    const gpa = testing.allocator;
    const Rng = @import("gk_rng").Rng;
    const V1 = struct { gold: u32 = 0, units: [2]u32 = @splat(0), hero: struct { hp: u32 = 0 } = .{} };
    const V2 = struct {
        gold: u32 = 0,
        units: [3]u32 = @splat(0),
        hero: struct { hp: u32 = 0, mana: u32 = 0 } = .{},
        boss_rng: Rng = .{},
        fixed: gk_world.List(Row, 8) = .{},
    };
    var v1: V1 = .{ .gold = 5, .units = .{ 1, 2 }, .hero = .{ .hp = 30 } };
    const img = try snapshot.writeAlloc(gpa, &v1, .{});
    defer gpa.free(img);
    for ([_]memory_Lacking{ .take, .start_like }) |how| {
        // What `start` made.
        var live: V2 = .{ .gold = 1, .units = .{ 7, 8, 9 }, .hero = .{ .hp = 1, .mana = 40 }, .boss_rng = Rng.init(77) };
        for (0..3) |i| _ = try live.fixed.push(.{ .v = @intCast(i + 10) });
        var report: Report = .{};
        _ = try snapshot.restoreWith(gpa, img, &live, &report, .{ .on_field_error = .default, .lacking = how });
        try testing.expectEqual(@as(u32, 5), live.gold);
        try testing.expectEqual(@as(u32, 1), live.units[0]);
        try testing.expectEqual(@as(u32, 2), live.units[1]);
        try testing.expectEqual(@as(u32, 30), live.hero.hp);
        if (how == .take) {
            try testing.expectEqual(@as(u32, 9), live.units[2]);
            try testing.expectEqual(@as(u32, 40), live.hero.mana);
            var want = Rng.init(77);
            try testing.expectEqual(want.next(), live.boss_rng.next());
            try testing.expectEqual(@as(u32, 3), live.fixed.len());
            try testing.expectEqual(@as(u32, 12), live.fixed.read(2).?.v);
        } else {
            try testing.expectEqual(@as(u32, 0), live.units[2]);
            try testing.expectEqual(@as(u32, 0), live.hero.mana);
            try testing.expectEqual(@as(u32, 0), live.fixed.len());
        }
    }
}

test "lacking = .take: a container new in this build or reset keeps what the live World's holds" {
    const gpa = testing.allocator;
    const V1 = struct { gold: u32 = 0, kind: u32 = 0 };
    const V2 = struct { gold: u32 = 0, kind: struct { l: Lst = .{} } = .{}, drops: Lst = .{} };
    var v1: V1 = .{ .gold = 5, .kind = 3 };
    const img = try snapshot.writeAlloc(gpa, &v1, .{});
    defer gpa.free(img);
    var live: V2 = .{};
    defer gk_world.memory.releaseRuntime(gpa, &live);
    try live.drops.start(gpa, 64);
    _ = try live.drops.push(.{ .v = 1 });
    try live.kind.l.start(gpa, 4);
    var report: Report = .{};
    _ = try snapshot.restoreWith(gpa, img, &live, &report, .{ .on_field_error = .default, .lacking = .take });
    try testing.expectEqual(@as(u32, 5), live.gold);
    try testing.expectEqual(@as(u32, 64), live.drops.capacity());
    try testing.expectEqual(@as(u32, 1), live.drops.len());
    try testing.expectEqual(@as(u32, 1), live.drops.read(0).?.v);
    _ = try live.drops.push(.{ .v = 2 });
    try testing.expect(report.reset.contains("V2.kind"));
    try testing.expectEqual(@as(u32, 4), live.kind.l.capacity());
}

test "writeSnapshotAllocWith stores extra state entries after gk.app" {
    const gpa = testing.allocator;
    var a = try gk_world.App.headless(gpa, .{ .seed = 3 }, UnitsGame);
    defer a.deinit();
    try a.world.units.start(gpa, 10);
    _ = try a.world.units.add(.{ .v = 7 });
    try a.tick(5);
    const extra = [_]snapshot.State{ .{ .name = "win", .bytes = "abc" }, .{ .name = "z", .bytes = "" } };
    const img = try a.writeSnapshotAllocWith(gpa, &extra);
    defer gpa.free(img);
    const info = try snapshot.inspect(img);
    try testing.expectEqualStrings("abc", info.state("win").?);
    try testing.expectEqualStrings("", info.state("z").?);
    try testing.expectEqual(@as(usize, 16), info.state("gk.app").?.len);

    var b = try gk_world.App.headless(gpa, .{}, UnitsGame);
    defer b.deinit();
    try b.world.units.start(gpa, 10);
    var report: Report = .{};
    try b.restore(img, &report);
    try testing.expectEqual(a.hash(), b.hash());
    try testing.expectEqual(@as(u64, 5), b.tick_count);
    try testing.expectEqual(@as(u64, 3), b.seed);
}

test "peek reads the builds and the layout signature from the start of an image, and says when the prefix is short" {
    const W = struct { n: u32 = 0 };
    var w: W = .{};
    const img = try snapshot.writeAlloc(testing.allocator, &w, .{ .gabkit_build = 3, .game_build = 7 });
    defer testing.allocator.free(img);
    const p = try snapshot.peek(img);
    try testing.expectEqual(@as(u64, 3), p.gabkit_build);
    try testing.expectEqual(@as(u64, 7), p.game_build);
    try testing.expectEqualStrings(registry.signature(W), p.type_text);
    try testing.expectEqualStrings(p.type_text, (try snapshot.inspect(img)).type_text);
    // The prefix that ends the signature is enough.
    _ = try snapshot.peek(img[0 .. 4 + 4 + 20 + 4 + p.type_text.len]);
    for ([_]usize{ 0, 3, 7, 20, 31, 4 + 4 + 20 + 4 + p.type_text.len - 1 }) |n| try testing.expectError(error.Truncated, snapshot.peek(img[0..n]));
    var bad = try testing.allocator.dupe(u8, img);
    defer testing.allocator.free(bad);
    bad[0] = 'X';
    try testing.expectError(error.BadImage, snapshot.peek(bad));
}
