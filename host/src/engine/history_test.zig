//! The rewind history (D1) headless: rewind and replay round trips, branching, verify, the full log, cuts and repro
//! files. The live restart's carry is in tests/live_restart.zig.
const std = @import("std");
const testing = std.testing;
const engine = @import("engine.zig");
const loop_mod = @import("loop.zig");
const Loop = loop_mod.Loop;
const history = @import("history.zig");
const gk_world = @import("gk_world");

const Hist = struct {
    pub const config: engine.Config = .{ .title = "hist", .hz = 10 };
    pub const World = struct {
        rng: engine.Rng = .{ .s = @splat(1) },
        total: u64 = 0,
        steps: u32 = 0,
        frames: f32 = 0,
        typed: u32 = 0,
        rows: gk_world.TableOf(struct { v: u32 = 0 }, .runtime, .{ .warn = false }) = .{},
    };

    /// State outside the World: a game that reads it is not deterministic.
    var leak: u64 = 0;
    var nondeterministic = false;

    pub fn start(world: *World, ctx: *engine.Ctx) !void {
        world.rng = ctx.rng(.hist);
        try world.rows.start(engine.appOf(ctx).gpa, 64);
    }

    pub fn tick(world: *World, _: *engine.Ctx) !void {
        world.total +%= world.rng.next() >> 40;
        if (nondeterministic) {
            leak += 1;
            world.total +%= leak;
        }
        world.steps += 1;
        if (world.steps % 7 == 0 and world.rows.count() < 32) _ = world.rows.add(.{ .v = world.steps }) catch {};
    }

    pub fn frame(world: *World, ctx: *engine.Ctx) !void {
        world.frames += ctx.frame_dt * 3 + ctx.alpha;
    }

    pub fn event(world: *World, _: *engine.Ctx, ev: engine.Event) !void {
        switch (ev) {
            .text => |t| world.typed += @intCast(t.len),
            else => {},
        }
    }
};

const L = Loop(Hist);
const Ops = L.History;

fn newLoop(gpa: std.mem.Allocator, log_bytes: usize) !*L {
    const loop = try gpa.create(L);
    errdefer gpa.destroy(loop);
    try loop.setup(gpa, null, &.{}, .{ .seed = 9, .hz = 10 });
    errdefer loop.teardown();
    try loop.startHistory(30, 256 << 20, log_bytes);
    return loop;
}

fn freeLoop(gpa: std.mem.Allocator, loop: *L) void {
    loop.teardown();
    gpa.destroy(loop);
}

/// Ticks with frames between them (uneven dt and alpha) and a text event now and then.
fn play(loop: *L, ticks: usize) !void {
    for (0..ticks) |i| {
        try loop.tickN(1);
        const f: f32 = @floatFromInt(i % 5);
        try loop.frameOnce(.{ 100, 100 }, 0.1 * f, 0.0161 + 0.0007 * f);
        try loop.frameOnce(.{ 100, 100 }, 0.05 * f, 0.0173);
        if (i % 9 == 4) try loop.eventOnce(.{ .text = "hé" });
    }
}

test "engine headless: history rewinds and replays to the same World at the head" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const loop = try newLoop(testing.allocator, 1 << 20);
    defer freeLoop(testing.allocator, loop);
    try play(loop, 120);
    const head = loop.hash();
    const frames = loop.core.world.frames;
    try testing.expectEqual(@as(u64, 120), loop.hist.head_tick);

    const r = try Ops.rewind(loop, 47);
    try testing.expectEqual(@as(u64, 47), r.tick);
    try testing.expectEqual(@as(u64, 47), loop.core.tick_count);
    try testing.expect(loop.hist.in_history);
    try testing.expect(r.image_tick <= 47);
    try testing.expect(loop.hash() != head);

    // `frame` hooks run again from the log with the logged alpha and dt.
    const back = try Ops.replayTo(loop, null, false, false);
    try testing.expect(back.stopped == null);
    try testing.expect(!loop.hist.in_history);
    try testing.expectEqual(@as(u64, 120), loop.core.tick_count);
    try testing.expectEqual(@as(u32, @bitCast(frames)), @as(u32, @bitCast(loop.core.world.frames)));
    try testing.expectEqual(head, loop.hash());

    // Replayed tick by tick with the image check on: still the same.
    _ = try Ops.rewind(loop, 3);
    const checked = try Ops.replayTo(loop, null, true, false);
    try testing.expect(!checked.diverged);
    try testing.expect(checked.checked >= 10);
    try testing.expectEqual(head, loop.hash());
}

test "engine headless: history frame-hook writes replay exactly between two ticks" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const loop = try newLoop(testing.allocator, 1 << 20);
    defer freeLoop(testing.allocator, loop);
    try play(loop, 15);
    // Frames only, after the last tick: replay to the head runs them on the World of tick 15.
    for (0..6) |i| try loop.frameOnce(.{ 100, 100 }, 0.3, 0.001 * @as(f32, @floatFromInt(i + 1)));
    const want: u32 = @bitCast(loop.core.world.frames);
    _ = try Ops.rewind(loop, 12);
    _ = try Ops.replayTo(loop, null, false, false);
    try testing.expectEqual(want, @as(u32, @bitCast(loop.core.world.frames)));
    try testing.expect(!loop.hist.in_history);
}

test "engine headless: history verify passes a deterministic game and catches state outside the World" {
    if (comptime !history.enabled) return error.SkipZigTest;
    {
        const loop = try newLoop(testing.allocator, 1 << 20);
        defer freeLoop(testing.allocator, loop);
        try play(loop, 60);
        const head = loop.hash();
        const v = try Ops.verify(loop, 0, std.math.maxInt(u64));
        try testing.expect(!v.mismatch);
        try testing.expect(v.stopped == null);
        try testing.expectEqual(@as(u32, 6), v.checked);
        // The live World is put back.
        try testing.expectEqual(head, loop.hash());
        try testing.expectEqual(@as(u64, 60), loop.core.tick_count);
    }
    Hist.nondeterministic = true;
    defer Hist.nondeterministic = false;
    const loop = try newLoop(testing.allocator, 1 << 20);
    defer freeLoop(testing.allocator, loop);
    try play(loop, 30);
    const v = try Ops.verify(loop, 0, std.math.maxInt(u64));
    try testing.expect(v.mismatch);
    try testing.expectEqual(@as(u32, 1), v.checked);
    const d = &loop.hist.div;
    try testing.expectEqual(@as(u64, 0), d.from);
    try testing.expectEqual(@as(u64, 10), d.to);
    try testing.expectEqualStrings("total", d.list()[0].path.slice());
}

test "engine headless: a tick from history branches and drops the future" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const loop = try newLoop(testing.allocator, 1 << 20);
    defer freeLoop(testing.allocator, loop);
    try play(loop, 50);
    _ = try Ops.rewind(loop, 23);
    try testing.expect(loop.hist.in_history);
    try loop.tickN(1);
    try testing.expect(!loop.hist.in_history);
    try testing.expectEqual(@as(u64, 24), loop.hist.head_tick);
    try testing.expectEqual(loop.hist.log.end, loop.hist.cursor);
    try testing.expect(loop.hist.newest().?.tick <= 24);
    // The old future is gone: the head is the new run.
    try testing.expectError(error.OutOfWindow, Ops.rewind(loop, 30));
    try play(loop, 10);
    const head = loop.hash();
    _ = try Ops.rewind(loop, 20);
    _ = try Ops.replayTo(loop, null, false, false);
    try testing.expectEqual(head, loop.hash());
}

test "engine headless: a full log drops the oldest images and allocates nothing" {
    if (comptime !history.enabled) return error.SkipZigTest;
    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    const gpa = counting.allocator();
    const loop = try newLoop(gpa, 4096);
    defer freeLoop(gpa, loop);
    try play(loop, 40);
    const before = counting.allocations;
    try play(loop, 400);
    try testing.expectEqual(before, counting.allocations);
    const h = &loop.hist;
    try testing.expect(h.dropped > 0);
    try testing.expect(h.log.used() <= 4096);
    // About 23 bytes a tick (a tick and two frames): 4 KiB holds under 180 ticks.
    try testing.expect(h.from() > 250 and h.head_tick - h.from() < 180);
    try testing.expectError(error.OutOfWindow, Ops.rewind(loop, 100));
    const head = loop.hash();
    _ = try Ops.rewind(loop, h.from());
    _ = try Ops.replayTo(loop, null, false, false);
    try testing.expectEqual(head, loop.hash());
}

test "engine headless: a snapshot load is a cut, and replay crosses it" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const loop = try newLoop(testing.allocator, 1 << 20);
    defer freeLoop(testing.allocator, loop);
    try play(loop, 40);
    const image = try loop.writeSnapshotAlloc(testing.allocator);
    defer testing.allocator.free(image);
    try play(loop, 25);
    var report: gk_world.RestoreReport = .{};
    try loop.restore(image, &report);
    try testing.expectEqual(@as(u32, 1), loop.hist.cuts);
    const cut = loop.hist.newest().?;
    try testing.expect(cut.cut);
    try testing.expectEqual(@as(u64, 40), cut.tick);
    try play(loop, 15);
    const head = loop.hash();
    try testing.expectEqual(@as(u64, 55), loop.hist.head_tick);
    // Before the load: replay runs the old timeline to the cut, then takes the loaded World from its image.
    _ = try Ops.rewind(loop, 20);
    const r = try Ops.replayTo(loop, null, true, false);
    try testing.expect(!r.diverged);
    try testing.expectEqual(head, loop.hash());
}

test "engine headless: a repro file opens in history at its oldest image and replays to its head" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const loop = try newLoop(testing.allocator, 1 << 20);
    defer freeLoop(testing.allocator, loop);
    try play(loop, 70);
    const head = loop.hash();
    const bytes = try Ops.reproAlloc(loop, testing.allocator);
    defer testing.allocator.free(bytes);

    const other = try testing.allocator.create(L);
    defer testing.allocator.destroy(other);
    try other.setup(testing.allocator, null, &.{}, .{ .seed = 1, .hz = 10 });
    defer other.teardown();
    var report: gk_world.RestoreReport = .{};
    try other.restore(bytes, &report);
    try testing.expectEqual(loop.hist.from(), other.core.tick_count);
    try other.startHistory(30, 256 << 20, 1 << 20);
    Ops.load(other, bytes, &report);
    const h = &other.hist;
    try testing.expect(h.in_history);
    try testing.expect(h.carried == null);
    try testing.expectEqual(loop.hist.count, h.count);
    try testing.expectEqual(@as(u64, 70), h.head_tick);
    const r = try Ops.replayTo(other, null, true, false);
    try testing.expect(!r.diverged);
    try testing.expectEqual(head, other.hash());
}

test "engine headless: history is on under the watcher or --gk-listen, off for scripts and plain runs" {
    const run = loop_mod.historySeconds;
    try testing.expectEqual(@as(u16, 0), run(.{ .configured = 30 }));
    try testing.expectEqual(@as(u16, 30), run(.{ .configured = 30, .watched = true }));
    try testing.expectEqual(@as(u16, 30), run(.{ .configured = 30, .listening = true }));
    try testing.expectEqual(@as(u16, 0), run(.{ .configured = 30, .listening = true, .scripted = true }));
    try testing.expectEqual(@as(u16, 12), run(.{ .configured = 30, .scripted = true, .flag = 12 }));
    try testing.expectEqual(@as(u16, 0), run(.{ .configured = 30, .watched = true, .flag = 0 }));
    try testing.expectEqual(@as(u16, 30), run(.{ .configured = 30, .carried = true }));
    // Release and device builds compile it out: the Loop holds no history at all.
    if (comptime !history.enabled) try testing.expectEqual(@as(usize, 0), @sizeOf(@FieldType(L, "hist")));
}

test "engine headless: a World edit in history branches, and edits replay" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const loop = try newLoop(testing.allocator, 1 << 20);
    defer freeLoop(testing.allocator, loop);
    try play(loop, 20);
    _ = try Ops.rewind(loop, 12);
    Ops.beforeEdit(loop);
    try testing.expect(!loop.hist.in_history);
    loop.core.world.typed = 99;
    Ops.onEdit(loop, .set, "typed", "99");
    try play(loop, 10);
    const head = loop.hash();
    _ = try Ops.rewind(loop, 11);
    _ = try Ops.replayTo(loop, null, true, false);
    try testing.expectEqual(head, loop.hash());
}
