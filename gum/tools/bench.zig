//! gum-bench: per-change CPU cost of the runtime on a baked screen, split into layout and emission.
//!
//!   gum-bench <baked.bin> <ELEMENT> <canvas W> <canvas H> <TEXT VAR> [--zoom Z] [--text-scale K] [--frames N]
//!   gum-bench <baked.bin> <ELEMENT> <canvas W> <canvas H> --verify STEPS [SEED]
//!
//! `--verify` runs the incremental-update check of src/twin.zig on the screen: random writes, each step compared
//! against a full rebuild of a twin tree. Exit code 1 on the first difference.
//! Each frame sets TEXT VAR (an `Inst.Text` path on the root) to one of 64 values, then lays out and emits, as a host
//! that changes one label per frame does. It also times an unchanged frame, and layout and emission on their own.

const std = @import("std");
const Io = std.Io;
const gum = @import("gk_gum");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var out_buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &out_buf);
    const w = &out.interface;
    defer w.flush() catch {};
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 6) {
        try w.writeAll("usage: gum-bench <baked.bin> <ELEMENT> <W> <H> <TEXT VAR> [--zoom Z] [--text-scale K] [--frames N]\n");
        std.process.exit(2);
    }
    if (std.mem.eql(u8, args[5], "--verify")) {
        const steps = try std.fmt.parseInt(usize, if (args.len > 6) args[6] else "2000", 10);
        const seed = if (args.len > 7) try std.fmt.parseInt(u64, args[7], 0) else 1;
        const vbytes = try Io.Dir.cwd().readFileAlloc(io, args[1], arena, .limited(1 << 30));
        const vd = try gum.data.read(arena, vbytes);
        var tw = try gum.twin.Twin.init(gpa, &vd, args[2], try std.fmt.parseFloat(f32, args[3]), try std.fmt.parseFloat(f32, args[4]));
        defer tw.deinit();
        var stats: gum.twin.Stats = .{};
        var prng = std.Random.DefaultPrng.init(seed);
        tw.check(&stats) catch |e| return fail(w, e, 0);
        for (0..steps) |k| tw.step(prng.random(), &stats) catch |e| return fail(w, e, k + 1);
        try w.print("{s}: {d} steps identical to a full rebuild ({d} patched lists, {d} rebuilt)\n", .{ args[2], stats.steps, stats.patched, stats.rebuilt });
        return;
    }
    var zoom: f32 = 1;
    var k: f32 = 1;
    var frames: usize = 2000;
    var i: usize = 6;
    while (i + 1 < args.len) : (i += 2) {
        const v = args[i + 1];
        if (std.mem.eql(u8, args[i], "--zoom")) zoom = try frac(v) else if (std.mem.eql(u8, args[i], "--text-scale")) k = try frac(v) else if (std.mem.eql(u8, args[i], "--frames")) frames = try std.fmt.parseInt(usize, v, 10) else return error.UnknownFlag;
    }
    const bytes = try Io.Dir.cwd().readFileAlloc(io, args[1], arena, .limited(1 << 30));
    const d = try gum.data.read(arena, bytes);
    const t = try gum.tree.Tree.init(gpa, &d, args[2]);
    defer t.deinit();
    const cw = try std.fmt.parseFloat(f32, args[3]);
    const ch = try std.fmt.parseFloat(f32, args[4]);
    const text_var = args[5];
    t.setZoom(zoom);
    t.setTextScale(k);
    var cache = gum.emit.Cache.init(gpa);
    defer cache.deinit();

    var same: [64][16]u8 = undefined;
    var same_s: [64][]const u8 = undefined;
    var vary_s: [64][]const u8 = undefined;
    var vary: [64][16]u8 = undefined;
    for (0..64) |j| {
        same_s[j] = try std.fmt.bufPrint(&same[j], "{d},{d:0>3}", .{ 10 + j * 37 / 1000, (j * 37) % 1000 });
        vary_s[j] = try std.fmt.bufPrint(&vary[j], "{d}", .{std.math.pow(u64, 7, j % 12 + 1)});
    }

    // warm up
    for (0..64) |j| try frame(t, &cache, text_var, same_s[j], cw, ch);
    for (0..64) |j| try frame(t, &cache, text_var, vary_s[j], cw, ch);

    try w.print("{s} {d}x{d} zoom {d} text-scale {d}, {d} frames, layout {s}\n", .{ args[2], cw, ch, zoom, k, frames, if (t.layout_settled) "settled" else "not settled (every change lays out in full)" });
    var timer = Timer{ .io = io };

    timer.start();
    for (0..frames) |f| try frame(t, &cache, text_var, same_s[f & 63], cw, ch);
    try report(w, "text set, same length", timer.lap(), frames);

    timer.start();
    for (0..frames) |f| try frame(t, &cache, text_var, vary_s[f % 64], cw, ch);
    try report(w, "text set, varying length", timer.lap(), frames);

    timer.start();
    for (0..frames) |_| try frame(t, &cache, text_var, vary_s[63], cw, ch);
    try report(w, "unchanged", timer.lap(), frames);

    timer.start();
    for (0..frames) |_| {
        t.touch();
        try gum.layout.layout(t, cw, ch);
    }
    try report(w, "full layout only", timer.lap(), frames);

    var ea = std.heap.ArenaAllocator.init(gpa);
    defer ea.deinit();
    timer.start();
    for (0..frames) |_| {
        _ = ea.reset(.retain_capacity);
        _ = try gum.emit.emit(t, ea.allocator());
    }
    try report(w, "full emit only", timer.lap(), frames);
}

fn frame(t: *gum.tree.Tree, cache: *gum.emit.Cache, text_var: []const u8, v: []const u8, cw: f32, ch: f32) !void {
    try t.setString(t.root, text_var, v);
    _ = try gum.layout.ensure(t, cw, ch);
    const f = try cache.get(t);
    std.mem.doNotOptimizeAway(f.list.commands.len);
}

fn frac(s: []const u8) !f32 {
    if (std.mem.indexOfScalar(u8, s, '/')) |i| return try std.fmt.parseFloat(f32, s[0..i]) / try std.fmt.parseFloat(f32, s[i + 1 ..]);
    return std.fmt.parseFloat(f32, s);
}

const Timer = struct {
    io: Io,
    t0: Io.Timestamp = undefined,

    fn start(tm: *Timer) void {
        tm.t0 = Io.Timestamp.now(tm.io, .awake);
    }

    fn lap(tm: *Timer) i96 {
        return tm.t0.untilNow(tm.io, .awake).toNanoseconds();
    }
};

fn report(w: *Io.Writer, name: []const u8, ns: i96, frames: usize) !void {
    const us = @as(f64, @floatFromInt(ns)) / 1000.0 / @as(f64, @floatFromInt(frames));
    try w.print("  {s:<26} {d:>8.1} us/frame\n", .{ name, us });
}

fn fail(w: *Io.Writer, e: anyerror, step: usize) !void {
    try w.print("verify: {s} at step {d}\n", .{ @errorName(e), step });
    try w.flush();
    std.process.exit(1);
}
