//! Restore hardening tests (GKIT-13.5 re-review): duplicate names, single-variant tags, capacities of unpaired runtime
//! containers, zero-size rows, dropped free-list slots, declared integer widths and the state section.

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
    buf: [4096]u8 = undefined,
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

test "runtime containers without a live counterpart take the image's capacity, bounded" {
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
    try testing.expectEqual(@as(u32, 84), y.pets.capacity()); // min(100, 10 * 2 + 64)
    try testing.expectEqual(@as(u32, 84), y.bag.capacity());
    try testing.expectEqual(@as(u32, 64), y.empty.capacity()); // min(100, 0 * 2 + 64)
    try testing.expectEqual(@as(u32, 0), y.unstarted.capacity()); // saved unstarted: stays startable
    try testing.expectEqual(@as(u32, 20), y.o.?.capacity()); // saved 20, 5 rows
    _ = try y.pets.add(.{});
    _ = try y.bag.push(.{});
    _ = try y.empty.add(.{});
    _ = try y.o.?.add(.{});
    try y.unstarted.start(gpa, 3);
    _ = try y.unstarted.add(.{});

    // A live container that was grown keeps its size on a later restore.
    const z = try gpa.create(Caps);
    defer gpa.destroy(z);
    z.* = .{};
    defer gk_world.memory.releaseRuntime(gpa, z);
    try z.pets.start(gpa, 4);
    _ = try snapshot.restore(gpa, img, z, &report);
    try testing.expectEqual(@as(u32, 10), z.pets.capacity()); // grown to the slots in use
    const small = try gpa.create(Caps);
    defer gpa.destroy(small);
    small.* = .{};
    defer gk_world.memory.releaseRuntime(gpa, small);
    const img2 = try snapshot.writeAlloc(gpa, small, .{});
    defer gpa.free(img2);
    _ = try snapshot.restore(gpa, img2, z, &report);
    try testing.expectEqual(@as(u32, 10), z.pets.capacity());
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
