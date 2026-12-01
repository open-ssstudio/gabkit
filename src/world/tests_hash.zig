//! The world hash is a persisted value (saves, replays and goldens carry it): these tests pin it, for a broad set of
//! World shapes, to the values the first implementation produced, and check every one against the unbuffered hasher.
//! A faster hasher must keep every number here unchanged.

const std = @import("std");
const testing = std.testing;
const gk_world = @import("root.zig");
const codec = gk_world.codec;
const FixedString = @import("gk_collections").FixedString;

const Table = gk_world.Table;
const TableOf = gk_world.TableOf;
const List = gk_world.List;
const ListOf = gk_world.ListOf;

const Flags = packed struct(u8) { a: bool = false, b: bool = false, c: bool = false, _pad: u5 = 0 };
const Color = enum(u8) { red, green, blue };
const Open = enum(u16) { a, b, c, _ };
const Mode = union(enum) { idle, chase: u32, shoot: struct { x: f32 = 0, y: f32 = 0 }, pair: [3]u16, small: u5 };
const Inner = struct { a: u8 = 0, b: u16 = 0, c: f64 = 0, v: @Vector(3, f32) = @splat(0) };
const Raw = struct { a: u32 = 0, b: u32 = 0, c: [4]f32 = @splat(0) };
const Wide = struct {
    n: usize = 0,
    s: isize = 0,
    i5: u5 = 0,
    i24: i24 = 0,
    i48: i48 = 0,
    b: bool = false,
    flags: Flags = .{},
    e: Color = .red,
    o: Open = .a,
    f: f64 = 0,
    h: f16 = 0,
};
const Peer = Table(Raw, 16);

/// Every kind of field the codec writes, in one row.
const Rich = struct {
    inner: Inner = .{},
    opt: ?Inner = null,
    opt_int: ?u32 = null,
    mode: Mode = .idle,
    arr: [3]Inner = @splat(.{}),
    raw: Raw = .{},
    raw_arr: [8]Raw = @splat(.{}),
    bytes: [300]u8 = @splat(0),
    name: FixedString(24) = .{},
    peer: Peer.Id = .{},
    peers: [2]Peer.Id = @splat(.{}),
    wide: Wide = .{},
    flags: Flags = .{},
    vec: @Vector(4, i16) = @splat(0),
    tail: u8 = 0,
};

const Plain = struct { a: u32 = 0, b: u16 = 0, c: u8 = 0 };
const Big = struct { head: u16 = 0, blob: [5000]u8 = @splat(0), tail: u32 = 0 };

/// Report every pin that moved (all at once, so a run shows every new value), then fail.
var moved: u32 = 0;

fn pin(line: u32, want: u64, got: u64) void {
    if (want == got) return;
    std.debug.print("PIN line {d}: want 0x{x}, got 0x{x}\n", .{ line, want, got });
    moved += 1;
}

fn done() !void {
    defer moved = 0;
    try testing.expectEqual(@as(u32, 0), moved);
}

const Rng = struct {
    s: u64,

    fn next(r: *Rng) u64 {
        r.s ^= r.s << 13;
        r.s ^= r.s >> 7;
        r.s ^= r.s << 17;
        return r.s;
    }
};

fn fill(comptime T: type, v: *T, r: *Rng) void {
    switch (@typeInfo(T)) {
        .void => {},
        .bool => v.* = r.next() & 1 == 1,
        .int => |i| v.* = @bitCast(@as(@Int(.unsigned, i.bits), @truncate(r.next()))),
        .float => |f| v.* = @bitCast(@as(@Int(.unsigned, f.bits), @truncate(r.next() & 0x3fff_ffff_ffff_ffff))),
        .@"enum" => |e| {
            if (e.mode == .exhaustive) {
                v.* = std.enums.values(T)[r.next() % e.field_names.len];
            } else v.* = @enumFromInt(@as(e.tag_type, @truncate(r.next())));
        },
        .vector => |vi| {
            var arr: [vi.len]vi.child = undefined;
            for (&arr) |*e| fill(vi.child, e, r);
            v.* = arr;
        },
        .array => for (v) |*e| fill(@typeInfo(T).array.child, e, r),
        .optional => |o| if (r.next() % 3 == 0) {
            v.* = null;
        } else {
            var p: o.child = undefined;
            fill(o.child, &p, r);
            v.* = p;
        },
        .@"struct" => |st| {
            if (comptime gk_world.registry.isText(T)) {
                var buf: [T.capacity]u8 = undefined;
                const n = r.next() % (T.capacity + 1);
                for (buf[0..n]) |*b| b.* = @truncate(r.next());
                v.set(buf[0..n]) catch unreachable;
                return;
            }
            inline for (st.field_names, st.field_types, st.field_attrs) |name, FT, attr| {
                if (attr.@"comptime") continue;
                if (comptime st.layout == .@"packed") {
                    var tmp: FT = undefined;
                    fill(FT, &tmp, r);
                    @field(v.*, name) = tmp;
                } else fill(FT, &@field(v.*, name), r);
            }
        },
        .@"union" => |u| {
            const k = r.next() % u.field_names.len;
            inline for (u.field_names, u.field_types, 0..) |name, FT, i| {
                if (i == k) {
                    var p: FT = undefined;
                    fill(FT, &p, r);
                    v.* = @unionInit(T, name, p);
                    return;
                }
            }
        },
        else => @compileError("fill: " ++ @typeName(T)),
    }
}

/// Add `n` random rows, then remove every third live one (so the free list and generations are not trivial).
fn fillTable(t: anytype, comptime Row: type, n: usize, r: *Rng) !void {
    var ids: [4096]@TypeOf(t.*).Id = undefined;
    for (0..n) |i| {
        var row: Row = undefined;
        fill(Row, &row, r);
        ids[i] = try t.add(row);
    }
    var i: usize = 1;
    while (i < n) : (i += 3) _ = t.remove(ids[i]);
    // Reuse a few freed slots so a slot with generation 2 exists.
    for (0..n / 8) |_| {
        var row: Row = undefined;
        fill(Row, &row, r);
        _ = try t.add(row);
    }
}

fn fillList(l: anytype, comptime Row: type, n: usize, r: *Rng) !void {
    for (0..n) |_| {
        var row: Row = undefined;
        fill(Row, &row, r);
        _ = try l.push(row);
    }
    var i: u32 = 2;
    while (i < n / 2) : (i += 4) l.swapRemove(i);
}

fn hashChecked(world: anytype) !u64 {
    const W = @typeInfo(@TypeOf(world)).pointer.child;
    var d = codec.Sink.hashingDirect();
    codec.write(&d, W, world);
    const h = gk_world.hash(world);
    try testing.expectEqual(d.finishHash(), h);
    return h;
}

fn pinWorld(comptime W: type, comptime fillFn: anytype, seed: u64) !u64 {
    const w = try testing.allocator.create(W);
    defer testing.allocator.destroy(w);
    w.* = .{};
    var r: Rng = .{ .s = seed };
    try fillFn(w, &r);
    return hashChecked(w);
}

const Cols = struct { rich: TableOf(Rich, 400, .{ .warn = false }) = .{}, raw: TableOf(Raw, 300, .{ .warn = false }) = .{}, gold: u64 = 0 };
const Rows = struct { rich: TableOf(Rich, 400, .{ .layout = .rows, .warn = false }) = .{}, raw: TableOf(Raw, 300, .{ .layout = .rows, .warn = false }) = .{}, gold: u64 = 0 };
const Lists = struct {
    rich: ListOf(Rich, 400, .{ .warn = false }) = .{},
    raw: ListOf(Raw, 300, .{ .warn = false }) = .{},
    plain: ListOf(Plain, 5000, .{ .warn = false }) = .{},
    head: u8 = 3,
};
const ListsRows = struct {
    rich: ListOf(Rich, 400, .{ .layout = .rows, .warn = false }) = .{},
    raw: ListOf(Raw, 300, .{ .layout = .rows, .warn = false }) = .{},
    plain: ListOf(Plain, 5000, .{ .layout = .rows, .warn = false }) = .{},
    head: u8 = 3,
};
const Mixed = struct {
    a: u8 = 0,
    nest: struct { t: TableOf(Plain, 700, .{ .warn = false }) = .{}, inner: Inner = .{}, name: FixedString(10) = .{} } = .{},
    opt: ?Inner = null,
    mode: Mode = .idle,
    arr: [4]Raw = @splat(.{}),
    big: TableOf(Big, 20, .{ .warn = false }) = .{},
    bigr: ListOf(Big, 20, .{ .layout = .rows, .warn = false }) = .{},
    wide: Wide = .{},
    z: u64 = 0,
};

fn fillCols(w: *Cols, r: *Rng) !void {
    try fillTable(&w.rich, Rich, 120, r);
    try fillTable(&w.raw, Raw, 250, r);
    w.gold = r.next();
}
fn fillRows(w: *Rows, r: *Rng) !void {
    try fillTable(&w.rich, Rich, 120, r);
    try fillTable(&w.raw, Raw, 250, r);
    w.gold = r.next();
}
fn fillLists(w: anytype, r: *Rng) !void {
    try fillList(&w.rich, Rich, 90, r);
    try fillList(&w.raw, Raw, 250, r);
    try fillList(&w.plain, Plain, 3000, r);
}
fn fillMixed(w: *Mixed, r: *Rng) !void {
    w.a = @truncate(r.next());
    try fillTable(&w.nest.t, Plain, 600, r);
    fill(Inner, &w.nest.inner, r);
    fill(FixedString(10), &w.nest.name, r);
    fill(?Inner, &w.opt, r);
    fill(Mode, &w.mode, r);
    fill([4]Raw, &w.arr, r);
    try fillTable(&w.big, Big, 12, r);
    try fillList(&w.bigr, Big, 9, r);
    fill(Wide, &w.wide, r);
    w.z = r.next();
}

test "world hash pins: tables, lists, nested containers, both layouts" {
    pin(@src().line, 0xb4f3262ca0b2ac53, try pinWorld(Cols, fillCols, 1));
    pin(@src().line, 0xb4f3262ca0b2ac53, try pinWorld(Rows, fillRows, 1));
    pin(@src().line, 0xeefb16f07366756e, try pinWorld(Lists, fillLists, 2));
    pin(@src().line, 0xeefb16f07366756e, try pinWorld(ListsRows, fillLists, 2));
    pin(@src().line, 0x35604a6740b46b26, try pinWorld(Mixed, fillMixed, 3));
    try done();
}

test "world hash pins: row counts across the hash block boundary" {
    // A Table(Plain) row stream is 7 bytes: sweeping the live count slides every field across the 4 KB block edge.
    const W = struct { t: TableOf(Plain, 1200, .{ .warn = false }) = .{}, l: ListOf(Plain, 1200, .{ .layout = .rows, .warn = false }) = .{}, g: u16 = 9 };
    const w = try testing.allocator.create(W);
    defer testing.allocator.destroy(w);
    var acc: u64 = 0;
    var r: Rng = .{ .s = 77 };
    var n: usize = 0;
    while (n < 1200) : (n += if (n < 40) 1 else 37) {
        w.* = .{};
        for (0..n) |_| {
            var p: Plain = undefined;
            fill(Plain, &p, &r);
            _ = try w.t.add(p);
            _ = try w.l.push(p);
        }
        acc = acc *% 0x9e3779b97f4a7c15 +% try hashChecked(w);
    }
    pin(@src().line, 0xd63ff11585221750, acc);
    try done();
}

fn emptyHash(comptime W: type) !u64 {
    const w = try testing.allocator.create(W);
    defer testing.allocator.destroy(w);
    w.* = .{};
    return hashChecked(w);
}

test "world hash pins: empty and default worlds" {
    pin(@src().line, 0x743df94ee4c78a2a, try emptyHash(Cols));
    pin(@src().line, 0x743df94ee4c78a2a, try emptyHash(Rows));
    pin(@src().line, 0x7cd9f7acee6f2af0, try emptyHash(Lists));
    pin(@src().line, 0x7cd9f7acee6f2af0, try emptyHash(ListsRows));
    pin(@src().line, 0x66ff1e42b9a93e3, try emptyHash(Mixed));
    try done();
}

test "world hash pins: runtime capacity containers" {
    const W = struct {
        t: TableOf(Rich, .runtime, .{ .warn = false }) = .{},
        l: ListOf(Raw, .runtime, .{ .layout = .rows, .warn = false }) = .{},
        k: u32 = 1,
    };
    const gpa = testing.allocator;
    const w = try gpa.create(W);
    defer gpa.destroy(w);
    w.* = .{};
    defer gk_world.memory.releaseRuntime(gpa, w);
    try w.t.start(gpa, 200);
    try w.l.start(gpa, 100);
    var r: Rng = .{ .s = 5 };
    try fillTable(&w.t, Rich, 100, &r);
    try fillList(&w.l, Raw, 60, &r);
    pin(@src().line, 0x7fcf7402b0a0ec74, try hashChecked(w));
    try done();
}

test "xxh3: the streaming hasher equals std.hash.XxHash3 for every length, offset and chunking" {
    const Xxh3 = @import("xxh3.zig").Xxh3;
    const gpa = testing.allocator;
    const data = try gpa.alloc(u8, 9000);
    defer gpa.free(data);
    var r: Rng = .{ .s = 99 };
    for (data) |*b| b.* = @truncate(r.next());
    const std_hash = std.hash.XxHash3.hash;

    // Every length through the 240-byte one-shot range, the first scrambles and the 256-byte buffer refills, at
    // every start offset 0..7 (unaligned loads), fed in one update.
    for (0..8) |off| {
        for (0..4200) |n| {
            var h = Xxh3.init();
            h.update(data[off..][0..n]);
            try testing.expectEqual(std_hash(0, data[off..][0..n]), h.final());
        }
    }
    // Every chunk size 1..299 over lengths at the block (64), one-shot (240), buffer (256), scramble (1024) and
    // larger edges; `final` twice must give the same answer, and an empty update changes nothing.
    const lens = [_]usize{ 0, 1, 63, 64, 65, 239, 240, 241, 255, 256, 257, 319, 320, 321, 511, 512, 513, 1023, 1024, 1025, 1087, 1088, 1089, 2047, 2048, 2049, 3073, 4096, 4097, 8192, 8193 };
    for (lens) |n| {
        const want = std_hash(0, data[0..n]);
        for (1..300) |c| {
            var h = Xxh3.init();
            var at: usize = 0;
            while (at < n) {
                const len = @min(c, n - at);
                h.update(data[at..][0..len]);
                h.update(data[0..0]);
                at += len;
            }
            try testing.expectEqual(want, h.final());
            try testing.expectEqual(want, h.final());
        }
    }
    // Irregular chunks: tiny, odd, around 256 and 1024, and larger than the whole buffer; then more input after `final`.
    var round: usize = 0;
    while (round < 300) : (round += 1) {
        const n = r.next() % (data.len - 700);
        var h = Xxh3.init();
        var at: usize = 0;
        while (at < n) {
            const want: usize = switch (r.next() % 6) {
                0 => r.next() % 8,
                1 => r.next() % 70,
                2 => 250 + r.next() % 12,
                3 => 1020 + r.next() % 10,
                4 => r.next() % 5000,
                else => 4096,
            };
            const len = @min(want, n - at);
            h.update(data[at..][0..len]);
            at += len;
        }
        try testing.expectEqual(std_hash(0, data[0..n]), h.final());
        const extra = r.next() % 700;
        h.update(data[n..][0..extra]);
        try testing.expectEqual(std_hash(0, data[0 .. n + extra]), h.final());
    }
}

// GKIT-D109: release builds keep the saved view's names. The save format is keyed by field, variant and enum names,
// so a name-stripping build (hardening H3) must leave `gk_world.save` alone. This runs in ReleaseFast.
test "save keeps field, variant and enum names in ReleaseFast (D109)" {
    const Saved = struct {
        pub const save = .all;
        hit_points: u16 = 7,
        color: Color = .blue,
        mode: Mode = .{ .chase = 3 },
    };
    const w: Saved = .{};
    var buf: [128]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try gk_world.save.write(&w, &out);
    try testing.expectEqualStrings("{\"hit_points\":7,\"color\":\"blue\",\"mode\":{\"tag\":\"chase\",\"value\":3}}", out.buffered());
}
