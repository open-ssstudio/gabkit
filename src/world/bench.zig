//! Table iteration and snapshot benchmark: `zig build world-bench` (ReleaseFast) and `zig build world-bench-debug`.
//! Ported from the GKIT-N90 prototype: a 248-byte entity, ns per entity per loop, median of nine samples.

const std = @import("std");
const builtin = @import("builtin");
const gk = @import("gk_world");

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

pub fn main() !void {
    std.debug.print("gk_world bench, {s}, Unit is {d} bytes\n", .{ @tagName(builtin.mode), @sizeOf(Unit) });
    try run(1_000);
    try run(10_000);
    try run(100_000);
    try snapshotBench(1_000);
    try snapshotBench(10_000);
    try snapshotBench(100_000);
}
