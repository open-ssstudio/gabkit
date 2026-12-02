//! Table iteration, snapshot and save benchmark: `zig build world-bench` (ReleaseFast) and `zig build world-bench-debug`.
//! Ported from the GKIT-N90 prototype: a 248-byte entity, ns per entity per loop, median of nine samples.

const std = @import("std");
const builtin = @import("builtin");
const gk = @import("gk_world");
const gk_save = @import("gk_save");

fn now() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

const V2 = @Vector(2, f32);
const Body = struct { pos: V2 = @splat(0), vel: V2 = @splat(0), radius: f32 = 8 };
const Health = struct { hp: f32 = 100, max: f32 = 100, shield: f32 = 0 };
const Unit = struct {
    body: Body = .{},
    health: Health = .{},
    burn: f32 = 0,
    team: u32 = 0,
    target: u64 = 0,
    cooldown: f32 = 0,
    stats: [16]f32 = @splat(0),
    status: [8]u64 = @splat(0),
    name: [64]u8 = @splat(0),
};

const dt: f32 = 1.0 / 60.0;
const dtv: V2 = @splat(dt);
const release = builtin.mode != .debug;

fn Bench(comptime n: u32) type {
    return struct {
        aos: [n]Unit,
        soa: [n]Body,
        table: gk.TableOf(Unit, n, .{ .warn = false }),

        fn init(b: *@This()) !void {
            b.table = .{};
            for (0..n) |i| {
                const f: f32 = @floatFromInt(i);
                var u: Unit = .{};
                u.body.pos = .{ f, f * 0.5 };
                u.body.vel = .{ 1.0 + f * 0.001, -0.5 };
                b.aos[i] = u;
                b.soa[i] = u.body;
                _ = try b.table.add(u);
            }
        }
    };
}

fn moveAos(b: anytype) void {
    for (&b.aos) |*u| u.body.pos += u.body.vel * dtv;
}
fn moveSoa(b: anytype) void {
    for (&b.soa) |*x| x.pos += x.vel * dtv;
}
fn moveCol(b: anytype) void {
    for (b.table.col(.body)) |*x| x.pos += x.vel * dtv;
}
fn moveRows(b: anytype) void {
    var it = b.table.rows();
    while (it.next()) |u| u.body.pos += u.body.vel * dtv;
}
fn moveRowsOf(b: anytype) void {
    var it = b.table.rowsOf(.{.body});
    while (it.next()) |u| u.body.pos += u.body.vel * dtv;
}

fn measure(comptime n: u32, b: anytype, comptime f: anytype, passes: u32) f64 {
    var samples: [9]f64 = undefined;
    for (&samples) |*s| {
        const t0 = now();
        for (0..passes) |_| {
            f(b);
            std.mem.doNotOptimizeAway(b);
        }
        s.* = @as(f64, @floatFromInt(now() - t0)) / @as(f64, @floatFromInt(passes)) / @as(f64, @floatFromInt(n));
    }
    std.mem.sort(f64, &samples, {}, std.sort.asc(f64));
    return samples[4];
}

fn verdict(ok: bool) []const u8 {
    return if (ok) "ok" else "OVER BUDGET";
}

/// The snapshot budgets are for optimised builds at 10k entities; a Debug run or another size only reports the times.
fn snapVerdict(n: u32, ok: bool) []const u8 {
    return if (!release) "release only" else if (n != 10_000) "10k only" else verdict(ok);
}

fn run(comptime n: u32) !void {
    const B = Bench(n);
    const b = try std.heap.page_allocator.create(B);
    defer std.heap.page_allocator.destroy(b);
    try b.init();
    const passes: u32 = if (release) @max(20, 20_000_000 / n) else @max(3, 2_000_000 / n);
    const aos = measure(n, b, moveAos, passes);
    const soa = measure(n, b, moveSoa, passes);
    const col = measure(n, b, moveCol, passes);
    const rows = measure(n, b, moveRows, passes);
    const rows_of = measure(n, b, moveRowsOf, passes);
    std.debug.print("{d:>7} entities  array {d:6.2}  hand SoA {d:6.2}  col() {d:6.2}  rows() {d:6.2}  rowsOf(.body) {d:6.2}  (ns per entity)\n", .{ n, aos, soa, col, rows, rows_of });
    if (release) {
        std.debug.print("          col/handSoA {d:.2}x (budget 1.10x: {s})   rows() {d:.2} ns per entity (budget 1 ns: {s})\n", .{ col / soa, verdict(col / soa <= 1.10), rows, verdict(rows <= 1.0) });
    } else {
        std.debug.print("          dev budgets: rowsOf under 10 ns: {s}   rows under 20 ns: {s}\n", .{ verdict(rows_of < 10), verdict(rows < 20) });
    }
}

// -- snapshot -----------------------------------------------------------------------------------------------

const Unit2 = struct {
    body: Body = .{},
    health: Health = .{},
    burn: f64 = 0, // widened from f32
    team: u32 = 0,
    target: u64 = 0,
    cooldown: f32 = 0,
    stats: [16]f32 = @splat(0),
    status: [8]u64 = @splat(0),
    name: [64]u8 = @splat(0),
    armor: u16 = 5, // added
};

fn World1(comptime n: u32) type {
    return struct { units: gk.TableOf(Unit, n, .{ .warn = false }) = .{}, gold: u64 = 0 };
}
fn World2(comptime n: u32) type {
    return struct { units: gk.TableOf(Unit2, n, .{ .warn = false }) = .{}, gold: u64 = 0 };
}

fn medianMs(samples: []f64) f64 {
    std.mem.sort(f64, samples, {}, std.sort.asc(f64));
    return samples[samples.len / 2];
}

fn snapshotBench(comptime SnapN: u32) !void {
    const gpa = std.heap.page_allocator;
    const w1 = try gpa.create(World1(SnapN));
    defer gpa.destroy(w1);
    w1.* = .{};
    for (0..SnapN) |i| {
        var u: Unit = .{};
        u.body.pos = .{ @floatFromInt(i), 1 };
        _ = try w1.units.add(u);
    }
    const size = try gk.snapshot.size(w1, .{});
    const buf = try gpa.alloc(u8, size);
    defer gpa.free(buf);
    var samples: [9]f64 = undefined;
    for (&samples) |*s| {
        const t0 = now();
        _ = try gk.snapshot.write(w1, buf, .{});
        s.* = @as(f64, @floatFromInt(now() - t0)) / 1e6;
    }
    const write_ms = medianMs(&samples);

    var report: gk.RestoreReport = .{};
    const w1b = try gpa.create(World1(SnapN));
    defer gpa.destroy(w1b);
    w1b.* = .{};
    for (&samples) |*s| {
        const t0 = now();
        _ = try gk.snapshot.restore(gpa, buf, w1b, &report);
        s.* = @as(f64, @floatFromInt(now() - t0)) / 1e6;
    }
    const same_ms = medianMs(&samples);

    const w2 = try gpa.create(World2(SnapN));
    defer gpa.destroy(w2);
    w2.* = .{};
    for (&samples) |*s| {
        const t0 = now();
        _ = try gk.snapshot.restore(gpa, buf, w2, &report);
        s.* = @as(f64, @floatFromInt(now() - t0)) / 1e6;
    }
    const mig_ms = medianMs(&samples);
    var h: u64 = 0;
    for (&samples) |*s| {
        const t0 = now();
        h = gk.hash(w1);
        s.* = @as(f64, @floatFromInt(now() - t0)) / 1e6;
    }
    const hash_ms = medianMs(&samples);
    std.debug.print(
        "snapshot at {d} entities ({d} bytes): write {d:.2} ms (budget 5, release: {s})  restore {d:.2} ms  restore with migration {d:.2} ms (budget 10, release: {s})  hash {d:.2} ms (budget 1.5x write, release: {s}) ({x})\n",
        .{ SnapN, size, write_ms, snapVerdict(SnapN, write_ms < 5), same_ms, mig_ms, snapVerdict(SnapN, mig_ms < 10), hash_ms, snapVerdict(SnapN, hash_ms <= 1.5 * write_ms), h },
    );
    std.debug.print("          migration report: added {d}, converted {d}, dropped {d}\n", .{ report.added.count, report.converted.count, report.dropped.count });
}

// -- rewind (D1): raw copy and diff ---------------------------------------------------------------------------------

/// `memory.copy` (a ring image into the live World: no allocation, capacities match), `diff` of equal Worlds, `diff` of
/// Worlds with one differing row, and the hash for comparison; ms per call, median of nine.
fn rewindBench(comptime n: u32) !void {
    const gpa = std.heap.page_allocator;
    const a = try gpa.create(World1(n));
    defer gpa.destroy(a);
    a.* = .{};
    for (0..n) |i| _ = try a.units.add(fillUnit(i));
    const b = try gpa.create(World1(n));
    defer gpa.destroy(b);
    b.* = .{};
    var samples: [9]f64 = undefined;
    // The first copy touches the pages of `b`; the timed ones are the steady state.
    try gk.memory.copy(gpa, b, a);
    for (&samples) |*s| {
        const t0 = now();
        try gk.memory.copy(gpa, b, a);
        std.mem.doNotOptimizeAway(b);
        s.* = @as(f64, @floatFromInt(now() - t0)) / 1e6;
    }
    const copy_ms = medianMs(&samples);
    var out: [gk.max_differences]gk.Difference = undefined;
    var found: usize = 0;
    for (&samples) |*s| {
        const t0 = now();
        found = gk.diff(a, b, &.{}, &out).len;
        s.* = @as(f64, @floatFromInt(now() - t0)) / 1e6;
    }
    const same_ms = medianMs(&samples);
    if (found != 0) return error.DiffOfEqualWorlds;
    b.units.get(b.units.idAt(@intCast(n - 1)).?).?.burn.* = 1;
    for (&samples) |*s| {
        const t0 = now();
        found = gk.diff(a, b, &.{}, &out).len;
        s.* = @as(f64, @floatFromInt(now() - t0)) / 1e6;
    }
    const last_ms = medianMs(&samples);
    if (found != 1) return error.DiffMissedRow;
    var h: u64 = 0;
    for (&samples) |*s| {
        const t0 = now();
        h = gk.hash(a);
        std.mem.doNotOptimizeAway(h);
        s.* = @as(f64, @floatFromInt(now() - t0)) / 1e6;
    }
    const hash_ms = medianMs(&samples);
    std.debug.print(
        "rewind at {d} entities: memory.copy {d:.3} ms  diff equal {d:.3} ms  diff, last row differs {d:.3} ms  hash {d:.3} ms (diff budget: about one hash, {d:.2}x)\n",
        .{ n, copy_ms, same_ms, last_ms, hash_ms, same_ms / hash_ms },
    );
}

// -- save (E6) ----------------------------------------------------------------------------------------------

fn SaveWorld(comptime Row: type, comptime n: u32) type {
    return struct {
        pub const save = .all;
        units: gk.TableOf(Row, n, .{ .warn = false }) = .{},
        gold: u64 = 0,
    };
}

const Kind = enum(u8) { melee, ranged, caster, support };

/// A wide gameplay row: 46 scalar fields of mixed types (counters, stats, flags, enums).
const Wide = blk: {
    var names: [46][]const u8 = undefined;
    var types: [46]type = undefined;
    var attrs: [46]std.builtin.Type.Struct.FieldAttributes = undefined;
    for (0..46) |i| {
        names[i] = std.fmt.comptimePrint("field_{d}", .{i});
        types[i] = switch (i % 6) {
            0 => u32,
            1 => f32,
            2 => i16,
            3 => bool,
            4 => Kind,
            else => u64,
        };
        attrs[i] = .{ .default_value_ptr = &std.mem.zeroes(types[i]) };
    }
    break :blk @Struct(.auto, null, &names, &types, &attrs);
};

fn fillWide(i: usize) Wide {
    var r: Wide = .{};
    const info = @typeInfo(Wide).@"struct";
    inline for (info.field_names, info.field_types, 0..) |name, FT, k| {
        const v = i *% 2654435761 +% k * 977;
        @field(r, name) = switch (FT) {
            u32 => @truncate(v),
            f32 => @as(f32, @floatFromInt(v % 100_000)) * 0.37,
            i16 => @as(i16, @truncate(@as(i64, @intCast(v % 60_000)) - 30_000)),
            bool => v % 3 == 0,
            Kind => @enumFromInt(v % 4),
            u64 => v *% 0x9e3779b97f4a7c15,
            else => unreachable,
        };
    }
    return r;
}

fn saveBench(comptime Row: type, comptime n: u32, comptime label: []const u8, fill: fn (usize) Row) !void {
    const gpa = std.heap.page_allocator;
    const W = SaveWorld(Row, n);
    const w = try gpa.create(W);
    defer gpa.destroy(w);
    w.* = .{};
    for (0..n) |i| _ = try w.units.add(fill(i));

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try gk.save.write(w, &aw.writer);
    const size = aw.written().len;
    var samples: [9]f64 = undefined;
    for (&samples) |*s| {
        aw.clearRetainingCapacity();
        const t0 = now();
        try gk.save.write(w, &aw.writer);
        s.* = @as(f64, @floatFromInt(now() - t0)) / 1e6;
    }
    const write_ms = medianMs(&samples);

    const b = try gpa.create(W);
    defer gpa.destroy(b);
    b.* = .{};
    var report: gk.RestoreReport = .{};
    var parse_samples: [9]f64 = undefined;
    for (&samples, &parse_samples) |*s, *p| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const t0 = now();
        const v = try gk_save.Doc.parseValue(arena.allocator(), aw.written());
        const t1 = now();
        try gk.save.apply(gpa, v, b, &report, .{});
        s.* = @as(f64, @floatFromInt(now() - t0)) / 1e6;
        p.* = @as(f64, @floatFromInt(t1 - t0)) / 1e6;
    }
    const load_ms = medianMs(&samples);
    const parse_ms = medianMs(&parse_samples);
    if (gk.hash(w) != gk.hash(b)) return error.SaveRoundTrip;
    // Budgets are for a 1 MB module (E6): scale them by size, and judge them in release only.
    const mb = @as(f64, @floatFromInt(size)) / (1024 * 1024);
    std.debug.print(
        "save {s} at {d} entities ({d:.2} MB): write {d:.2} ms ({d:.1} ms/MB, budget 20: {s})  parse+apply {d:.2} ms (parse {d:.2}; {d:.1} ms/MB, budget 50: {s})\n",
        .{ label, n, mb, write_ms, write_ms / mb, saveVerdict(write_ms / mb < 20), load_ms, parse_ms, load_ms / mb, saveVerdict(load_ms / mb < 50) },
    );
}

fn saveVerdict(ok: bool) []const u8 {
    if (!release) return "n/a in debug";
    return verdict(ok);
}

fn fillUnit(i: usize) Unit {
    var u: Unit = .{};
    u.body.pos = .{ @floatFromInt(i), 1 };
    u.team = @truncate(i % 4);
    u.target = i *% 31;
    for (&u.stats, 0..) |*x, k| x.* = @floatFromInt((i + k) % 97);
    @memcpy(u.name[0..5], "Unit_");
    return u;
}

pub fn main() !void {
    std.debug.print("gk_world bench, {s}, Unit is {d} bytes\n", .{ @tagName(builtin.mode), @sizeOf(Unit) });
    try run(1_000);
    try run(10_000);
    try run(100_000);
    try snapshotBench(1_000);
    try snapshotBench(10_000);
    try snapshotBench(100_000);
    try rewindBench(1_000);
    try rewindBench(10_000);
    try rewindBench(100_000);
    try saveBench(Unit, 1_000, "Unit (248 B)", fillUnit);
    try saveBench(Unit, 10_000, "Unit (248 B)", fillUnit);
    try saveBench(Wide, 1_200, "46-field row", fillWide);
}
