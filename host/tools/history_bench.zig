//! `zig build history-bench`: the rewind history's costs (D1) by instruction counts (Linux perf counter, user space) and
//! wall time, on a ReleaseFast host with live control: the steady per-tick capture at 1k and 10k entities (the tick
//! record plus one image a second, amortised), the per-frame log record, and a rewind's latency (an image copy plus up
//! to a second of replayed ticks), and a live restart in history 5 s and 25 s back (the `gk.history` carry written, its
//! image hashes computed then, and read by the new build; the replay back to the head is not part of it).
//! `zig build history-bench-debug` runs the same on a Debug host, the dev profile.
const std = @import("std");
const gk_host = @import("gk_host");
const engine = gk_host.engine;
const linux = std.os.linux;

fn Bench(comptime n: u32) type {
    return struct {
        pub const config: engine.Config = .{ .title = "history bench", .hz = 60 };
        const Unit = struct { x: i32 = 0, y: i32 = 0, hp: u32 = 100, mana: u32 = 0 };
        pub const World = struct {
            rng: engine.Rng = .{ .s = @splat(1) },
            units: engine.world.TableOf(Unit, .runtime, .{ .warn = false }) = .{},
            ticks: u64 = 0,
        };

        pub fn plugins(_: *engine.App) !void {}

        pub fn start(world: *World, ctx: *engine.Ctx) !void {
            world.rng = ctx.rng(.bench);
            try world.units.start(engine.appOf(ctx).gpa, n);
            for (0..n) |i| _ = try world.units.add(.{ .x = @intCast(i), .y = @intCast(i * 3) });
        }

        /// Touches a sixteenth of the units a tick, like a game that moves what is on screen.
        pub fn tick(world: *World, _: *engine.Ctx) !void {
            world.ticks += 1;
            var i: u32 = @intCast(world.ticks % 16);
            while (i < n) : (i += 16) {
                const id = world.units.idAt(i) orelse continue;
                const u = world.units.get(id).?;
                u.x.* +%= @intCast(world.rng.next() & 3);
                u.hp.* -%= 1;
            }
        }
    };
}

/// A user-space instruction counter for this thread.
const Counter = struct {
    fd: i32,

    fn open() ?Counter {
        var attr: linux.perf_event_attr = .{
            .type = .HARDWARE,
            .config = @intFromEnum(linux.PERF.COUNT.HW.INSTRUCTIONS),
            .flags = .{ .disabled = false, .exclude_kernel = true, .exclude_hv = true },
        };
        const rc = linux.perf_event_open(&attr, 0, -1, -1, 0);
        if (linux.errno(rc) != .SUCCESS) return null;
        return .{ .fd = @intCast(rc) };
    }

    fn read(c: Counter) u64 {
        var v: u64 = 0;
        const rc = linux.read(c.fd, std.mem.asBytes(&v), 8);
        if (linux.errno(rc) != .SUCCESS or rc != 8) std.debug.print("history bench: counter read failed ({t}, {d})\n", .{ linux.errno(rc), rc });
        return v;
    }
};

fn now() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

const Sample = struct { instr: u64, ns: u64 };

fn measure(counter: ?Counter, comptime f: anytype, args: anytype) !Sample {
    const c0 = if (counter) |c| c.read() else 0;
    const t0 = now();
    try @call(.auto, f, args);
    const t1 = now();
    const c1 = if (counter) |c| c.read() else 0;
    return .{ .instr = c1 - c0, .ns = t1 - t0 };
}

fn run(comptime n: u32, counter: ?Counter) !void {
    const Game = Bench(n);
    const gpa = std.heap.page_allocator;
    const ticks = 1200;

    // The same ticks without and with the history: the difference is the capture.
    var off = try engine.headless(Game, gpa, .{ .seed = 1 });
    defer off.deinit();
    try off.tick(60);
    const base = try measure(counter, @TypeOf(off).tick, .{ &off, ticks });

    var on = try engine.headless(Game, gpa, .{ .seed = 1 });
    defer on.deinit();
    const loop = on.loop;
    const Ops = @TypeOf(loop.*).History;
    try loop.startHistory(30, 256 << 20, 16 << 20);
    try on.tick(60);
    const with = try measure(counter, @TypeOf(on).tick, .{ &on, ticks });
    if (with.ns == 0) return error.NoTime;

    // A rewind to a second's worth of ticks after an image: the image copy plus 59 replayed ticks.
    const h = &loop.hist;
    const image_tick = h.slot(h.count - 2).tick;
    const head = h.head_tick;
    const rewind = try measure(counter, struct {
        fn f(l: @TypeOf(loop), t: u64) !void {
            _ = try Ops.rewind(l, t);
        }
    }.f, .{ loop, image_tick + 59 });
    const live = try measure(counter, struct {
        fn f(l: @TypeOf(loop)) !void {
            _ = try Ops.replayTo(l, null, false, false);
        }
    }.f, .{loop});
    if (loop.core.tick_count != head) return error.ReplayMissedHead;

    // A live restart in history 5 s and 25 s back (30 s of history, a second's slack at each end): the restart image
    // with its carry (the log from the cursor and the hashes of the images after it, computed then: none are cached),
    // then the new process restoring it and taking the carry.
    try on.tick(30 * 60 - (head - h.from()));
    const near = try restartCost(Game, loop, counter, 5);
    const far = try restartCost(Game, loop, counter, 25);
    // The same with a cut at the head (a dev-tools command that wrote the World): its image is carried whole.
    Ops.cut(loop);
    const far_cut = try restartCost(Game, loop, counter, 25);

    // One frame record (last: the replay above would run them all).
    const frames = 10_000;
    const frame_cost = try measure(counter, struct {
        fn f(l: @TypeOf(loop)) !void {
            for (0..frames) |i| Ops.onFrame(l, 0.5, 0.0166 + @as(f32, @floatFromInt(i & 7)) * 0.0001);
        }
    }.f, .{loop});

    const per = struct {
        fn instr(s: Sample, k: u64) f64 {
            return @as(f64, @floatFromInt(s.instr)) / @as(f64, @floatFromInt(k));
        }
        fn us(s: Sample, k: u64) f64 {
            return @as(f64, @floatFromInt(s.ns)) / @as(f64, @floatFromInt(k)) / 1000.0;
        }
    };
    const kib = @TypeOf(h.*).slotBytes(loop.core.world) / 1024;
    const capture = per.instr(with, ticks) - per.instr(base, ticks);
    std.debug.print("{d} entities ({d} images of {d} KiB, one each {d} ticks):\n", .{ n, h.count, kib, h.interval });
    std.debug.print("  tick without history  {d:>10.0} instr  {d:>8.2} us\n", .{ per.instr(base, ticks), per.us(base, ticks) });
    std.debug.print("  tick with history     {d:>10.0} instr  {d:>8.2} us   capture {d:.0} instr/tick ({d:.1}%)\n", .{ per.instr(with, ticks), per.us(with, ticks), capture, 100 * capture / per.instr(base, ticks) });
    std.debug.print("  frame record          {d:>10.1} instr  {d:>8.3} us\n", .{ per.instr(frame_cost, frames), per.us(frame_cost, frames) });
    std.debug.print("  rewind (59 ticks)     {d:>10.0} instr  {d:>8.2} ms\n", .{ per.instr(rewind, 1), per.us(rewind, 1000) });
    std.debug.print("  replay to head (Live) {d:>10.0} instr  {d:>8.2} ms\n", .{ per.instr(live, 1), per.us(live, 1000) });
    for ([_]Restart{ near, far, far_cut }, [_][]const u8{ "", "", ", 1 cut" }) |r, what| std.debug.print("  restart {d:>2} s back{s:<7} {d:>10.0} instr  {d:>8.2} ms write ({d} hashes)   {d:.0} instr  {d:.2} ms read ({d} KiB restart image)\n", .{ r.back, what, per.instr(r.write, 1), per.us(r.write, 1000), r.hashed, per.instr(r.read, 1), per.us(r.read, 1000), r.kib });
}

const Restart = struct { back: u64, write: Sample, read: Sample, hashed: u64, kib: usize };

/// A restart with the cursor `back` seconds before the head, the image hashes not cached; then back to the head.
fn restartCost(comptime Game: type, loop: anytype, counter: ?Counter, back: u64) !Restart {
    const gpa = std.heap.page_allocator;
    const Ops = @TypeOf(loop.*).History;
    const h = &loop.hist;
    for (0..h.count) |i| h.slot(i).hash = null;
    _ = try Ops.rewind(loop, h.head_tick - back * 60);
    const hashed = h.hashed;
    var image: []u8 = &.{};
    defer gpa.free(image);
    const write = try measure(counter, struct {
        fn f(l: @TypeOf(loop), out: *[]u8) !void {
            const carry = (try Ops.restartState(l, gpa)).?;
            defer gpa.free(carry);
            const states = [_]engine.world.snapshot.State{.{ .name = "gk.history", .bytes = carry }};
            out.* = try l.core.writeSnapshotAllocWith(gpa, &states);
        }
    }.f, .{ loop, &image });
    var next = try engine.headless(Game, gpa, .{ .seed = 1 });
    defer next.deinit();
    const read = try measure(counter, struct {
        fn f(l: @TypeOf(next.loop), bytes: []const u8) !void {
            var report: engine.world.RestoreReport = .{};
            try l.restore(bytes, &report);
            try l.startHistory(30, 256 << 20, 16 << 20);
            @TypeOf(l.*).History.load(l, bytes, &report);
        }
    }.f, .{ next.loop, image });
    if (!next.loop.hist.in_history) return error.RestartNotInHistory;
    _ = try Ops.replayTo(loop, null, false, false);
    return .{ .back = back, .write = write, .read = read, .hashed = h.hashed - hashed, .kib = image.len / 1024 };
}

pub fn main() !void {
    // A hybrid CPU counts a generic hardware event on one core type only: stay on CPU 0.
    var set: linux.cpu_set_t = @splat(0);
    set[0] = 1;
    linux.sched_setaffinity(0, &set) catch std.debug.print("history bench: could not pin to CPU 0; counts may miss another core type\n", .{});
    const counter = Counter.open();
    if (counter == null) std.debug.print("history bench: no instruction counter (perf_event_open refused); wall time only\n", .{});
    try run(1_000, counter);
    try run(10_000, counter);
}
