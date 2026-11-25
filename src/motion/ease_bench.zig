//! Microbenchmark for `gk_motion.evaluate` (`zig build ease-bench`, not part of `test`): ns per call for every ease
//! that uses a transcendental function, with the deterministic `dmath` maths the library uses now against the
//! platform maths (`@sin`, `@cos`, `std.math.pow`) it replaced. The legacy column is the old formulas, kept here only to
//! be timed. The sum of the results is printed so the loops are not optimised away.
const std = @import("std");
const motion = @import("gk_motion");
const dmath = @import("gk_numeric").dmath;

const math = std.math;
const calls: usize = 4_000_000;

const Ease = motion.Ease;

fn legacy(ease: Ease, t: f32) f32 {
    const pi: f32 = math.pi;
    return switch (ease) {
        .in_sine => 1 - @cos(t * pi / 2),
        .out_sine => @sin(t * pi / 2),
        .in_out_sine => -(@cos(pi * t) - 1) / 2,
        .in_expo => if (t == 0) 0 else math.pow(f32, 2, 10 * t - 10),
        .out_expo => if (t == 1) 1 else 1 - math.pow(f32, 2, -10 * t),
        .in_out_expo => if (t == 0) 0 else if (t == 1) 1 else if (t < 0.5)
            math.pow(f32, 2, 20 * t - 10) / 2
        else
            (2 - math.pow(f32, 2, -20 * t + 10)) / 2,
        .in_elastic => blk: {
            if (t == 0) break :blk 0;
            if (t == 1) break :blk 1;
            const c4: f32 = 2 * pi / 3;
            break :blk -math.pow(f32, 2, 10 * t - 10) * @sin((t * 10 - 10.75) * c4);
        },
        .out_elastic => blk: {
            if (t == 0) break :blk 0;
            if (t == 1) break :blk 1;
            const c4: f32 = 2 * pi / 3;
            break :blk math.pow(f32, 2, -10 * t) * @sin((t * 10 - 0.75) * c4) + 1;
        },
        .in_out_elastic => blk: {
            if (t == 0) break :blk 0;
            if (t == 1) break :blk 1;
            const c5: f32 = 2 * pi / 4.5;
            const s = @sin((20 * t - 11.125) * c5);
            break :blk if (t < 0.5)
                -(math.pow(f32, 2, 20 * t - 10) * s) / 2
            else
                (math.pow(f32, 2, -20 * t + 10) * s) / 2 + 1;
        },
        .in_out_back => blk: {
            const s: f32 = 1.70158 * 1.525;
            break :blk if (t < 0.5)
                (math.pow(f32, 2 * t, 2) * ((s + 1) * 2 * t - s)) / 2
            else
                (math.pow(f32, 2 * t - 2, 2) * ((s + 1) * (t * 2 - 2) + s) + 2) / 2;
        },
        else => motion.evaluate(ease, t),
    };
}

fn timeEase(io: std.Io, comptime which: enum { now, old }, ease: Ease, sink: *f32) f64 {
    var acc: f32 = 0;
    const start = std.Io.Clock.awake.now(io);
    var i: usize = 0;
    while (i < calls) : (i += 1) {
        // Varies t over (0, 1) without a division in the loop.
        const t: f32 = @as(f32, @floatFromInt((i * 2654435761) & 0xffff)) / 65536.0 + 1.0 / 131072.0;
        acc += switch (which) {
            .now => motion.evaluate(ease, t),
            .old => legacy(ease, t),
        };
    }
    const ns: f64 = @floatFromInt(start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
    sink.* += acc;
    return ns / @as(f64, @floatFromInt(calls));
}

fn timeFn(io: std.Io, comptime f: anytype, sink: *f32) f64 {
    var acc: f32 = 0;
    const start = std.Io.Clock.awake.now(io);
    var i: usize = 0;
    while (i < calls) : (i += 1) {
        const x: f32 = @as(f32, @floatFromInt((i * 2654435761) & 0xffff)) / 65536.0 * 20.0 - 10.0;
        acc += f(x);
    }
    const ns: f64 = @floatFromInt(start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
    sink.* += acc;
    return ns / @as(f64, @floatFromInt(calls));
}

fn dPow2(x: f32) f32 {
    return dmath.pow(2, x);
}
fn dExp2(x: f32) f32 {
    return dmath.exp2(x);
}
fn sPow2(x: f32) f32 {
    return math.pow(f32, 2, x);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var sink: f32 = 0;
    std.debug.print("{d} calls per row, ReleaseFast. ns/call:\n\n{s:<16} {s:>10} {s:>10} {s:>8}\n", .{ calls, "ease", "platform", "dmath", "ratio" });
    const eases = [_]Ease{ .linear, .in_sine, .out_sine, .in_out_sine, .in_expo, .out_expo, .in_out_expo, .in_elastic, .out_elastic, .in_out_elastic, .in_out_back, .out_back };
    inline for (eases) |e| {
        // Warm-up, then the measured run.
        _ = timeEase(io, .now, e, &sink);
        const old = timeEase(io, .old, e, &sink);
        const new = timeEase(io, .now, e, &sink);
        std.debug.print("{s:<16} {d:>10.2} {d:>10.2} {d:>7.2}x\n", .{ @tagName(e), old, new, new / old });
    }
    std.debug.print("\nprimitives (x in -10..10):\n", .{});
    inline for (.{
        .{ "std @sin", struct {
            fn f(x: f32) f32 {
                return @sin(x);
            }
        }.f },
        .{ "dmath.sin", dmath.sin },
        .{ "std pow(2,x)", sPow2 },
        .{ "dmath.pow(2,x)", dPow2 },
        .{ "dmath.exp2", dExp2 },
    }) |row| {
        _ = timeFn(io, row[1], &sink);
        std.debug.print("{s:<16} {d:>10.2}\n", .{ row[0], timeFn(io, row[1], &sink) });
    }
    std.debug.print("\n(checksum {d})\n", .{sink});
}
