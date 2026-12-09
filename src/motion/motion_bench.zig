//! Benchmark for `Motions.step` (`zig build motion-bench`, not part of `test`, always ReleaseFast): a bank of N motions
//! stepped at 60 Hz. Cases at 1,000, 10,000 and 64,000 slots:
//!
//! - `plain`: N linear f32 tweens from 0 to 10 over 100 s, none finishing. The setup of the LitMotion comparison.
//! - `eased`: the plain case with `out_quad`, a non-linear ease, which the vector step evaluates with vector arithmetic too.
//! - `vec2` and `color`: N linear vec2 tweens, N linear colour tweens (four lanes), none finishing, read with `get`.
//! - `sparse`: the plain case with only N of 64,000 slots in use, to see what a mostly empty bank costs.
//! - `mixed`: tweens with eases, delays, endless yoyo loops, shakes, punches and four-slot sequences (about 45 percent of
//!   the slots are plain root tweens), so a fast path for the plain case cannot hide a slowdown of the general path.
//! - `mixed-grouped`: the same tweens as `mixed`, started in runs of 16 of one kind, so plain tweens sit next to each other.
//! - `general`: only shakes, punches, four-slot sequences and tweens on a curve, so no slot takes a fast path.
//!
//! Per case it prints the median wall time of `step`, and of `step` plus a read of every motion's value into a heap object
//! of its own (the way a game uses the bank), in ms and ns per slot, and the user-space instructions per step (Linux
//! `perf_event_open`, counted over 600 steps; the thread is pinned to a P-core). Run it under `gk-bench-lock` for wall time.
const std = @import("std");
const motion = @import("gk_motion");

const Motions = motion.Motions;
const Spec = motion.motions.Spec;
const Handle = motion.motions.Handle;
const linux = std.os.linux;
const PERF = linux.PERF;

const warmup = 600;
const samples = 600;
const dt: f32 = 1.0 / 60.0;

/// A game object that receives one value. 32 bytes: the size of a small malloc chunk, so the targets are spread like heap objects.
const Target = struct { value: f32 = 0, pad: [7]f32 = @splat(0) };

fn startPlainVec2(bank: *Motions, hs: []Handle, n: u32) !u32 {
    for (hs[0..n]) |*h| h.* = try bank.start(Spec.tween([2]f32, .{ 0, 1 }, .{ 10, 5 }, .{ .duration = 100, .ease = .linear }));
    return n;
}

fn startPlainColor(bank: *Motions, hs: []Handle, n: u32) !u32 {
    for (hs[0..n]) |*h| h.* = try bank.start(Spec.tween(motion.motions.Rgba, .{ .r = 0, .g = 40, .b = 80, .a = 255 }, .{ .r = 255, .g = 200, .b = 10, .a = 0 }, .{ .duration = 100, .ease = .linear }));
    return n;
}

fn startPlainEased(bank: *Motions, hs: []Handle, n: u32) !u32 {
    for (hs[0..n]) |*h| h.* = try bank.start(Spec.tween(f32, 0, 10, .{ .duration = 100, .ease = .out_quad }));
    return n;
}

fn startPlain(bank: *Motions, hs: []Handle, n: u32) !u32 {
    for (hs[0..n]) |*h| h.* = try bank.start(Spec.tween(f32, 0, 10, .{ .duration = 100, .ease = .linear }));
    return n;
}

const curve_keys = [_]motion.Key{ motion.Key.linear(0, 0), motion.Key.linear(0.5, 2), motion.Key.linear(1, 1) };

/// Like `startMixed`, but nothing in it is a plain root tween.
fn startGeneral(bank: *Motions, hs: []Handle, n: u32) !u32 {
    var count: u32 = 0;
    var k: u32 = 0;
    while (bank.used() < n) : (k += 1) {
        const left = n - bank.used();
        switch (k % 4) {
            0 => hs[count] = try bank.start(Spec.shake([2]f32, .{ 0, 0 }, .{ 3, 3 }, .{ .duration = 100, .frequency = 30, .seed = k + 1 })),
            1 => hs[count] = try bank.start(Spec.punch(f32, 0, 5, .{ .duration = 100, .frequency = 8 })),
            2 => hs[count] = try bank.start(Spec.tween(f32, 0, 10, .{ .duration = 100, .curve = .{ .keys = &curve_keys } })),
            else => {
                if (left < 4) {
                    hs[count] = try bank.start(Spec.punch(f32, 0, 5, .{ .duration = 100 }));
                } else {
                    const seq = try bank.sequence(.{ .loops = .{ .count = 5 } });
                    hs[count] = try bank.append(seq, Spec.punch(f32, 0, 1, .{ .duration = 30 }));
                    count += 1;
                    hs[count] = try bank.join(seq, Spec.tween([3]f32, @splat(0), @splat(1), .{ .duration = 25, .delay = 1, .curve = .{ .keys = &curve_keys } }));
                    count += 1;
                    hs[count] = try bank.insert(seq, 10, Spec.shake(f32, 5, 1, .{ .duration = 40, .seed = k + 1 }));
                }
            },
        }
        count += 1;
    }
    return count;
}

/// Starts motions until the bank has `n` slots in use. Returns the number of readable (non-sequence) handles in `hs`.
fn startMixed(bank: *Motions, hs: []Handle, n: u32, group: u32) !u32 {
    const eases = [_]motion.Ease{ .linear, .in_quad, .out_cubic, .in_out_sine, .out_back, .in_out_quad };
    var count: u32 = 0;
    var k: u32 = 0;
    while (bank.used() < n) : (k += 1) {
        const left = n - bank.used();
        switch ((k / group) % 8) {
            0, 1, 2 => hs[count] = try bank.start(Spec.tween(f32, 0, 10, .{ .duration = 100, .ease = eases[k % eases.len] })),
            3 => hs[count] = try bank.start(Spec.tween([2]f32, .{ 0, 1 }, .{ 10, 5 }, .{ .duration = 90, .delay = 4, .ease = .out_cubic })),
            4 => hs[count] = try bank.start(Spec.tween(f32, 0, 1, .{ .duration = 1, .loops = .infinite, .loop_type = .yoyo, .ease = .in_out_sine })),
            5 => hs[count] = try bank.start(Spec.shake([2]f32, .{ 0, 0 }, .{ 3, 3 }, .{ .duration = 100, .frequency = 30, .seed = k + 1 })),
            6 => hs[count] = try bank.start(Spec.punch(f32, 0, 5, .{ .duration = 100, .frequency = 8 })),
            else => {
                if (left < 4) {
                    hs[count] = try bank.start(Spec.tween(f32, 0, 10, .{ .duration = 100 }));
                } else {
                    const seq = try bank.sequence(.{ .loops = .{ .count = 5 } });
                    hs[count] = try bank.append(seq, Spec.tween(f32, 0, 1, .{ .duration = 30, .ease = .out_quad }));
                    count += 1;
                    hs[count] = try bank.join(seq, Spec.tween([3]f32, @splat(0), @splat(1), .{ .duration = 25, .delay = 1 }));
                    count += 1;
                    hs[count] = try bank.insert(seq, 10, Spec.tween(f32, 5, 0, .{ .duration = 40, .ease = .in_out_quad }));
                }
            },
        }
        count += 1;
    }
    return count;
}

const Counter = struct {
    fd: i32 = -1,

    fn open() Counter {
        var buf: [32]u8 = undefined;
        const type_id = readNumber("/sys/bus/event_source/devices/cpu_core/type", &buf) orelse 0;
        var attr: linux.perf_event_attr = .{
            .type = .HARDWARE,
            .config = @backingInt(PERF.COUNT.HW.INSTRUCTIONS) | (type_id << 32),
        };
        attr.flags = .{ .disabled = true, .exclude_kernel = true, .exclude_hv = true };
        const rc = linux.perf_event_open(&attr, 0, -1, -1, PERF.FLAG.FD_CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return .{};
        const fd: i32 = @intCast(rc);
        _ = linux.ioctl(fd, PERF.EVENT_IOC.RESET, 0);
        _ = linux.ioctl(fd, PERF.EVENT_IOC.ENABLE, 0);
        return .{ .fd = fd };
    }

    fn read(c: Counter) u64 {
        if (c.fd < 0) return 0;
        var v: u64 = 0;
        _ = linux.read(c.fd, @ptrCast(&v), 8);
        return v;
    }
};

fn readNumber(path: [:0]const u8, buf: []u8) ?u64 {
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    const got = linux.read(fd, buf.ptr, buf.len);
    if (linux.errno(got) != .SUCCESS) return null;
    return std.fmt.parseUnsigned(u64, std.mem.trim(u8, buf[0..got], " \n"), 10) catch null;
}

/// Pins the thread to a core of the P-core PMU (a hybrid CPU's efficiency cores count differently and run slower). The
/// fifth CPU of the list (`first + 4`) is an arbitrary fixed choice away from CPU 0, which takes most of the interrupts:
/// what matters is that every run uses the same P-core. Without the sysfs list (not a hybrid CPU) it does not pin.
fn pin() void {
    var buf: [64]u8 = undefined;
    const rc = linux.open("/sys/bus/event_source/devices/cpu_core/cpus", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    const got = linux.read(fd, &buf, buf.len);
    if (linux.errno(got) != .SUCCESS) return;
    const text = std.mem.trim(u8, buf[0..got], " \n");
    const dash = std.mem.indexOfScalar(u8, text, '-') orelse return;
    const first = std.fmt.parseUnsigned(u6, text[0..dash], 10) catch return;
    var set: linux.cpu_set_t = @splat(0);
    set[0] = @as(usize, 1) << (first + 4);
    linux.sched_setaffinity(0, &set) catch {};
}

fn nowNs(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn median(xs: []f64) f64 {
    std.mem.sort(f64, xs, {}, std.sort.asc(f64));
    return xs[xs.len / 2];
}

const Case = enum { plain, eased, vec2, color, mixed, @"mixed-grouped", general, sparse };

/// A game reads a value as its own type with `get`; the mixed bank has several, so it reads the lanes.
inline fn readValue(bank: *const Motions, comptime which: Case, h: Handle, old: f32) f32 {
    if (which == .mixed or which == .@"mixed-grouped" or which == .general) return if (bank.read(h)) |r| r.lanes[0] else old;
    return switch (which) {
        .vec2 => if (bank.get([2]f32, h)) |v| v[0] + v[1] else old,
        .color => if (bank.get(motion.motions.Rgba, h)) |c| @floatFromInt(@as(u32, c.r) + c.g + c.b + c.a) else old,
        else => bank.get(f32, h) orelse old,
    };
}

fn run(io: std.Io, gpa: std.mem.Allocator, comptime which: Case, n: u32, counter: Counter, sink: *f32) !void {
    const capacity: u32 = if (which == .sparse) 64_000 else n;
    var bank = try Motions.init(gpa, .{ .capacity = capacity, .general_capacity = capacity, .event_capacity = 64, .seed = 1 });
    defer bank.deinit(gpa);
    const hs = try gpa.alloc(Handle, capacity);
    defer gpa.free(hs);
    const readable = switch (which) {
        .plain, .sparse => try startPlain(&bank, hs, n),
        .eased => try startPlainEased(&bank, hs, n),
        .vec2 => try startPlainVec2(&bank, hs, n),
        .color => try startPlainColor(&bank, hs, n),
        .mixed => try startMixed(&bank, hs, n, 1),
        .@"mixed-grouped" => try startMixed(&bank, hs, n, 16),
        .general => try startGeneral(&bank, hs, n),
    };
    const used = bank.used();
    // One object per motion, as in a game that copies each value to its owner.
    const targets = try gpa.alloc(Target, readable);
    defer gpa.free(targets);
    @memset(targets, .{});

    for (0..warmup) |_| _ = bank.step(dt, dt);
    var step_ms: [samples]f64 = undefined;
    for (&step_ms) |*s| {
        const a = nowNs(io);
        _ = bank.step(dt, dt);
        s.* = @as(f64, @floatFromInt(nowNs(io) - a)) / 1e6;
    }
    var both_ms: [samples]f64 = undefined;
    for (&both_ms) |*s| {
        const a = nowNs(io);
        _ = bank.step(dt, dt);
        for (hs[0..readable], targets) |h, *t| t.value = readValue(&bank, which, h, t.value);
        s.* = @as(f64, @floatFromInt(nowNs(io) - a)) / 1e6;
    }
    // Instructions: one count over all steps, then one over steps with the reads.
    const c0 = counter.read();
    for (0..samples) |_| _ = bank.step(dt, dt);
    const c1 = counter.read();
    for (0..samples) |_| {
        _ = bank.step(dt, dt);
        for (hs[0..readable], targets) |h, *t| t.value = readValue(&bank, which, h, t.value);
    }
    const c2 = counter.read();
    for (targets) |t| sink.* += t.value;

    const nf: f64 = @floatFromInt(used);
    const sm = median(&step_ms);
    const bm = median(&both_ms);
    const si: f64 = @as(f64, @floatFromInt(c1 - c0)) / samples;
    const bi: f64 = @as(f64, @floatFromInt(c2 - c1)) / samples;
    std.debug.print("{s:<13} {d:>6} {d:>9.4} {d:>8.2} {d:>10.4} {d:>8.2} {d:>11.0} {d:>7.1} {d:>11.0} {d:>7.1}\n", .{
        @tagName(which), used, sm, sm * 1e6 / nf, bm, bm * 1e6 / nf, si, si / nf, bi, bi / nf,
    });
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = std.heap.page_allocator;
    pin();
    const counter = Counter.open();
    if (counter.fd < 0) std.debug.print("(no instruction counter: perf_event_open denied, instruction columns read 0)\n", .{});
    // The bytes of every array of a plain slot and of a general slot, from the allocation behind a bank (a big one, so the
    // padding of the cache-line aligned arrays rounds away).
    const probe_n = 65536;
    var plain_probe = try Motions.init(gpa, .{ .capacity = probe_n, .general_capacity = 0 });
    var general_probe = try Motions.init(gpa, .{ .capacity = probe_n, .general_capacity = probe_n });
    const plain_bytes = plain_probe.mem.len / probe_n;
    const general_bytes = (general_probe.mem.len - plain_probe.mem.len) / probe_n;
    plain_probe.deinit(gpa);
    general_probe.deinit(gpa);
    std.debug.print("A plain slot is {d} bytes and a general slot {d} more. Median of {d} steps at 60 Hz, ReleaseFast.\n\n", .{ plain_bytes, general_bytes, samples });
    std.debug.print("{s:<13} {s:>6} {s:>9} {s:>8} {s:>10} {s:>8} {s:>11} {s:>7} {s:>11} {s:>7}\n", .{ "case", "slots", "step ms", "ns/slot", "step+rd ms", "ns/slot", "instr/step", "per slot", "instr s+rd", "per slot" });
    var sink: f32 = 0;
    inline for ([_]Case{ .plain, .vec2, .color, .mixed, .@"mixed-grouped", .general }) |which| {
        for ([_]u32{ 1_000, 10_000, 64_000 }) |n| try run(io, gpa, which, n, counter, &sink);
    }
    for ([_]u32{ 10_000, 64_000 }) |n| try run(io, gpa, .eased, n, counter, &sink);
    for ([_]u32{ 100, 1_000 }) |n| try run(io, gpa, .sparse, n, counter, &sink);
    std.debug.print("\n(checksum {d})\n", .{sink});
}
