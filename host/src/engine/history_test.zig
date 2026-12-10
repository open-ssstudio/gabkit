//! The rewind history (D1) headless: rewind and replay round trips, branching, verify, the full log, cuts and repro
//! files. The live restart's carry is in tests/live_restart.zig.
const std = @import("std");
const testing = std.testing;
const engine = @import("engine.zig");
const loop_mod = @import("loop.zig");
const Loop = loop_mod.Loop;
const history = @import("history.zig");
const gk_world = @import("gk_world");
const bookmarks = @import("../devtools/bookmarks.zig");

const Hist = struct {
    pub const config: engine.Config = .{ .title = "hist", .hz = 10 };
    pub const World = struct {
        rng: engine.Rng = .{ .s = @splat(1) },
        total: u64 = 0,
        steps: u32 = 0,
        frames: f32 = 0,
        typed: u32 = 0,
        /// The game's view of the window and the foreground (events).
        width: f32 = 0,
        foreground: bool = true,
        rows: gk_world.TableOf(struct { v: u32 = 0 }, .runtime, .{ .warn = false }) = .{},
    };

    /// State outside the World: a game that reads it is not deterministic.
    var leak: u64 = 0;
    var nondeterministic = false;
    /// "A bug": the tick that makes `steps` this value fails.
    var fail_at: ?u32 = null;

    pub fn start(world: *World, ctx: *engine.Ctx) !void {
        world.rng = ctx.rng(.hist);
        try world.rows.start(engine.appOf(ctx).gpa, 64);
    }

    pub fn tick(world: *World, _: *engine.Ctx) !void {
        if (fail_at) |f| if (world.steps + 1 == f) return error.Boom;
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
            .resized => |m| world.width = m.pixels[0],
            .background => world.foreground = false,
            .foreground => world.foreground = true,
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

/// A live restart while `loop` is in history, as `writeRestart` and `initHistory` do it: the restart image with its
/// `gk.history` carry, restored into a new Loop whose history then takes the carry.
fn restartInto(gpa: std.mem.Allocator, loop: *L) !*L {
    const carry = (try Ops.restartState(loop, gpa)).?;
    defer gpa.free(carry);
    const states = [_]gk_world.snapshot.State{.{ .name = history.state_name, .bytes = carry }};
    const image = try loop.core.writeSnapshotAllocWith(gpa, &states);
    defer gpa.free(image);
    const next = try gpa.create(L);
    errdefer gpa.destroy(next);
    try next.setup(gpa, null, &.{}, .{ .seed = 9, .hz = 10 });
    errdefer next.teardown();
    var report: gk_world.RestoreReport = .{};
    try next.restore(image, &report);
    try next.startHistory(30, 256 << 20, 1 << 20);
    Ops.load(next, image, &report);
    return next;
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
    // A save from later in another run (a load to an earlier tick is the test below).
    const other = try newLoop(testing.allocator, 1 << 20);
    defer freeLoop(testing.allocator, other);
    try play(other, 70);
    const image = try other.writeSnapshotAlloc(testing.allocator);
    defer testing.allocator.free(image);
    try play(loop, 40);
    var report: gk_world.RestoreReport = .{};
    try loop.restore(image, &report);
    try testing.expectEqual(@as(u32, 1), loop.hist.cuts);
    const cut = loop.hist.newest().?;
    try testing.expect(cut.cut);
    try testing.expectEqual(@as(u64, 70), cut.tick);
    try play(loop, 15);
    const head = loop.hash();
    try testing.expectEqual(@as(u64, 85), loop.hist.head_tick);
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
    loop.core.world.typed = 99;
    Ops.onEdit(loop, .set, "typed", "99");
    try testing.expect(!loop.hist.in_history);
    try play(loop, 10);
    const head = loop.hash();
    _ = try Ops.rewind(loop, 11);
    _ = try Ops.replayTo(loop, null, true, false);
    try testing.expectEqual(head, loop.hash());
}

test "engine headless: a snapshot load to an earlier tick starts the window at the load" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const loop = try newLoop(testing.allocator, 1 << 20);
    defer freeLoop(testing.allocator, loop);
    try play(loop, 40);
    const image = try loop.writeSnapshotAlloc(testing.allocator);
    defer testing.allocator.free(image);
    try play(loop, 60);
    var report: gk_world.RestoreReport = .{};
    try loop.restore(image, &report);
    // The images after tick 40 were another timeline: the cut image is the oldest, and the ticks stay in order.
    const h = &loop.hist;
    try testing.expectEqual(@as(u64, 40), h.from());
    try testing.expect(h.slot(0).cut);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("hist 0 s | 40 / 40", Ops.status(loop, &buf));
    try play(loop, 15);
    const head = loop.hash();
    const r = try Ops.rewind(loop, 45);
    try testing.expectEqual(@as(u64, 45), r.tick);
    try testing.expectEqualStrings("hist 1 s | 45 / 55 | IN HISTORY", Ops.status(loop, &buf));
    try testing.expectError(error.OutOfWindow, Ops.rewind(loop, 39));
    _ = try Ops.replayTo(loop, null, true, false);
    try testing.expectEqual(head, loop.hash());
}

test "engine headless: dev-tools writes in history are undone and keep the carried future; live they are cuts" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const gpa = testing.allocator;
    const loop = try newLoop(gpa, 1 << 20);
    defer freeLoop(gpa, loop);
    try play(loop, 60);
    const head = loop.hash();
    _ = try Ops.rewind(loop, 20);
    const next = try restartInto(gpa, loop);
    defer freeLoop(gpa, next);
    const h = &next.hist;
    try testing.expect(h.in_history);
    const end = h.log.end;
    const at_cursor = next.hash();

    // The overrides file loads at the first boundary and sets a tunable of the World: undone, not a branch.
    next.core.world.typed = 777;
    Ops.hookWritten(next, false);
    try testing.expect(h.in_history);
    try testing.expectEqual(end, h.log.end);
    try testing.expectEqual(at_cursor, next.hash());
    // A game command that wrote nothing is neither a cut nor a branch.
    Ops.hookBefore(next);
    Ops.hookWritten(next, true);
    try testing.expect(h.in_history);
    try testing.expectEqual(@as(u64, 0), h.cuts);

    const r = try Ops.replayTo(next, null, true, false);
    try testing.expect(!r.diverged);
    try testing.expect(r.checked >= 4);
    try testing.expectEqual(@as(u64, 60), next.core.tick_count);
    try testing.expectEqual(head, next.hash());
    // The replay took images as it went (ticks 30 to 60), so the next rewind does not start at the cursor.
    try testing.expect(h.count >= 5);
    try testing.expectEqual(@as(u64, 50), (try Ops.rewind(next, 55)).image_tick);
    _ = try Ops.replayTo(next, null, false, false);

    // Live, a game command that wrote the World is a cut.
    Ops.hookBefore(next);
    next.core.world.typed += 1;
    Ops.hookWritten(next, true);
    try testing.expectEqual(@as(u64, 1), h.cuts);
}

test "engine headless: a tick that fails in a replay after a restart restarts at the cursor and keeps the failed tick" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const gpa = testing.allocator;
    const loop = try newLoop(gpa, 1 << 20);
    defer freeLoop(gpa, loop);
    try play(loop, 60);
    const head = loop.hash();
    _ = try Ops.rewind(loop, 20);

    // The new code has a bug at tick 35.
    const next = try restartInto(gpa, loop);
    defer freeLoop(gpa, next);
    next.app.pause_on_error = true;
    Hist.fail_at = 35;
    defer Hist.fail_at = null;
    const r = try Ops.replayTo(next, null, true, false);
    try testing.expect(r.stopped != null);
    try testing.expect(next.app.failure != null);
    try testing.expect(next.hist.in_history);
    try testing.expectEqual(Ops.Rebuilt.rebuilt, Ops.rebuildBeforeFailure(next));
    try testing.expect(next.app.failure == null);
    try testing.expect(next.hist.in_history);
    try testing.expectEqual(@as(u64, 34), next.core.tick_count);

    // Fixed and restarted again: the carried log still holds tick 35 and on.
    Hist.fail_at = null;
    const fixed = try restartInto(gpa, next);
    defer freeLoop(gpa, fixed);
    const again = try Ops.replayTo(fixed, null, true, false);
    try testing.expect(again.stopped == null);
    try testing.expect(!again.diverged);
    try testing.expectEqual(@as(u64, 60), fixed.core.tick_count);
    try testing.expectEqual(head, fixed.hash());
}

test "engine headless: after a divergence, a rewind checks the carried hashes again" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const gpa = testing.allocator;
    const loop = try newLoop(gpa, 1 << 20);
    defer freeLoop(gpa, loop);
    try play(loop, 60);
    _ = try Ops.rewind(loop, 20);
    const next = try restartInto(gpa, loop);
    defer freeLoop(gpa, next);
    // "Changed code": the run now reads state outside the World, so it differs from the carried hashes.
    Hist.nondeterministic = true;
    defer Hist.nondeterministic = false;
    const first = try Ops.replayTo(next, null, true, false);
    try testing.expect(first.diverged);
    try testing.expect(next.hist.carried.?.diverged);
    try testing.expect(next.hist.carried.?.skip == null);
    // Later differences follow from the first: not reported again on this pass.
    _ = try Ops.rewind(next, 25);
    const second = try Ops.replayTo(next, null, true, false);
    try testing.expect(second.diverged);
    try testing.expect(second.checked >= 1);
}

test "engine headless: replay restores each image's seed, and a logged edit that no longer applies stops it" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const gpa = testing.allocator;
    const loop = try newLoop(gpa, 1 << 20);
    defer freeLoop(gpa, loop);
    try play(loop, 30);
    // A save from another run, with another seed.
    const other = try newLoop(gpa, 1 << 20);
    defer freeLoop(gpa, other);
    other.core.seed = 77;
    try play(other, 5);
    const image = try other.writeSnapshotAlloc(gpa);
    defer gpa.free(image);
    var report: gk_world.RestoreReport = .{};
    try loop.restore(image, &report);
    try testing.expectEqual(@as(u64, 77), loop.core.seed);
    try play(loop, 12);
    _ = try Ops.rewind(loop, 6);
    try testing.expectEqual(@as(u64, 77), loop.core.seed);

    // An edit whose row the World no longer has does not apply on replay.
    const edits = try newLoop(gpa, 1 << 20);
    defer freeLoop(gpa, edits);
    try play(edits, 20);
    Ops.onEdit(edits, .despawn, "rows#999", "");
    try play(edits, 3);
    _ = try Ops.rewind(edits, 15);
    const r = try Ops.replayTo(edits, null, false, false);
    try testing.expectEqualStrings("a logged edit did not apply", r.stopped.?);
}

test "engine headless: capture hashes no image; a restart hashes the images after the cursor, correctly" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const gpa = testing.allocator;
    const loop = try newLoop(gpa, 1 << 20);
    defer freeLoop(gpa, loop);
    const h = &loop.hist;
    try play(loop, 60);
    _ = try Ops.rewind(loop, 13);
    _ = try Ops.replayTo(loop, null, false, false);
    // Steady capture, a rewind and an unchecked replay: no image hash.
    try testing.expectEqual(@as(u64, 0), h.hashed);
    for (0..h.count) |i| try testing.expect(h.slot(i).hash == null);

    _ = try Ops.rewind(loop, 25);
    const carry = (try Ops.restartState(loop, gpa)).?;
    defer gpa.free(carry);
    // Only the images after the cursor (ticks 30 to 60), each once.
    try testing.expectEqual(@as(u64, 4), h.hashed);
    const d = history.decode(carry).?;
    try testing.expectEqual(@as(u32, 4), d.hash_count);
    for (0..d.hash_count) |k| {
        const x = d.hash(k);
        const i = h.imageAtOrBefore(x.tick).?;
        try testing.expectEqual(x.tick, h.slot(i).tick);
        try testing.expectEqual(gk_world.snapshot.hash(h.slot(i).world), x.hash);
    }
    // Cached: a second restart hashes nothing more.
    const again = (try Ops.restartState(loop, gpa)).?;
    gpa.free(again);
    try testing.expectEqual(@as(u64, 4), h.hashed);
    // An overwritten slot forgets its hash.
    _ = try Ops.replayTo(loop, null, false, false);
    try play(loop, 40);
    try testing.expect(h.newest().?.hash == null);
}

test "engine headless: an agent World edit leaves a later dev-tools write in the same frame a cut" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const loop = try newLoop(testing.allocator, 1 << 20);
    defer freeLoop(testing.allocator, loop);
    const h = &loop.hist;
    try play(loop, 12);
    // `gk-ctl world set` (no dev-tools command around it): logged, not a cut.
    loop.core.world.typed = 5;
    Ops.onEdit(loop, .set, "typed", "5");
    try testing.expectEqual(@as(u64, 0), h.cuts);
    // A game command that writes the World, the same frame.
    Ops.hookBefore(loop);
    loop.core.world.typed += 1;
    Ops.hookWritten(loop, true);
    try testing.expectEqual(@as(u64, 1), h.cuts);
    // A World tunable applied after another agent edit, the same frame.
    Ops.onEdit(loop, .set, "typed", "6");
    loop.core.world.total +%= 1;
    Ops.hookWritten(loop, false);
    try testing.expectEqual(@as(u64, 2), h.cuts);
    // A console `set` (an edit inside a command) is logged, not also a cut; a command that edits and then writes more is.
    Ops.hookBefore(loop);
    loop.core.world.typed = 9;
    Ops.onEdit(loop, .set, "typed", "9");
    Ops.hookWritten(loop, true);
    try testing.expectEqual(@as(u64, 2), h.cuts);
    Ops.hookBefore(loop);
    loop.core.world.typed = 10;
    Ops.onEdit(loop, .set, "typed", "10");
    loop.core.world.total +%= 1;
    Ops.hookWritten(loop, true);
    try testing.expectEqual(@as(u64, 3), h.cuts);
    // All of it replays.
    try play(loop, 5);
    const head = loop.hash();
    _ = try Ops.rewind(loop, 3);
    _ = try Ops.replayTo(loop, null, true, false);
    try testing.expectEqual(head, loop.hash());
}

test "engine headless: window and foreground events seen in history reach the game after the branch, logged" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const loop = try newLoop(testing.allocator, 1 << 20);
    defer freeLoop(testing.allocator, loop);
    try play(loop, 20);
    _ = try Ops.rewind(loop, 12);
    const metrics: @FieldType(engine.Event, "resized") = .{ .pixels = .{ 640, 480 }, .window = .{ 640, 480 }, .pixel_density = 1, .display_scale = 1, .safe = @splat(0) };
    var wide = metrics;
    wide.pixels[0] = 800;
    Ops.holdEvent(loop, .{ .resized = metrics });
    Ops.holdEvent(loop, .{ .resized = wide });
    Ops.holdEvent(loop, .background);
    Ops.holdEvent(loop, .foreground);
    Ops.holdEvent(loop, .background);
    try testing.expectEqual(@as(f32, 0), loop.core.world.width);
    _ = Ops.branch(loop);
    Ops.deliverHeld(loop);
    try testing.expectEqual(@as(f32, 800), loop.core.world.width);
    try testing.expect(!loop.core.world.foreground);
    try testing.expect(loop.hist.held_resize == null and loop.hist.held_focus == null);
    // Logged: a rewind and replay sees them again.
    try play(loop, 4);
    const head = loop.hash();
    _ = try Ops.rewind(loop, 11);
    _ = try Ops.replayTo(loop, null, true, false);
    try testing.expectEqual(head, loop.hash());
}

/// Plays with two dev-tools cuts in it (game commands that wrote the World), so a restart's future holds cuts.
fn playWithCuts(loop: *L) !void {
    try play(loop, 20);
    Ops.hookBefore(loop);
    loop.core.world.total +%= 77;
    Ops.hookWritten(loop, true);
    try play(loop, 15);
    Ops.hookBefore(loop);
    loop.core.world.typed += 3;
    Ops.hookWritten(loop, true);
    try play(loop, 15);
}

test "engine headless: a restart carries the cut images after the cursor, and replay crosses them" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const gpa = testing.allocator;
    const loop = try newLoop(gpa, 1 << 20);
    defer freeLoop(gpa, loop);
    try playWithCuts(loop);
    try testing.expectEqual(@as(u64, 2), loop.hist.cuts);
    const head = loop.hash();
    _ = try Ops.rewind(loop, 10);
    const next = try restartInto(gpa, loop);
    defer freeLoop(gpa, next);
    var cut_images: usize = 0;
    for (0..next.hist.count) |i| {
        if (next.hist.slot(i).cut) cut_images += 1;
    }
    try testing.expectEqual(@as(usize, 2), cut_images);
    const r = try Ops.replayTo(next, null, true, false);
    try testing.expect(r.stopped == null);
    try testing.expect(!r.diverged);
    try testing.expectEqual(@as(u64, 50), next.core.tick_count);
    try testing.expectEqual(head, next.hash());
}

/// The restart image of `loop` (in history) with its carry changed by `corrupt`, loaded into a new Loop: never a panic,
/// and a carry the checks refuse leaves a new history.
fn loadCorrupted(gpa: std.mem.Allocator, loop: *L, carry: []const u8, comptime corrupt: anytype, arg: anytype) !bool {
    const bad = try gpa.dupe(u8, carry);
    defer gpa.free(bad);
    corrupt(bad, arg);
    const states = [_]gk_world.snapshot.State{.{ .name = history.state_name, .bytes = bad }};
    const image = try loop.core.writeSnapshotAllocWith(gpa, &states);
    defer gpa.free(image);
    const next = try newLoopRestored(gpa, image);
    defer freeLoop(gpa, next);
    if (next.hist.in_history) _ = Ops.replayTo(next, null, true, false) catch {};
    return next.hist.carried != null;
}

fn newLoopRestored(gpa: std.mem.Allocator, image: []const u8) !*L {
    const next = try gpa.create(L);
    errdefer gpa.destroy(next);
    try next.setup(gpa, null, &.{}, .{ .seed = 9, .hz = 10 });
    errdefer next.teardown();
    var report: gk_world.RestoreReport = .{};
    try next.restore(image, &report);
    try next.startHistory(30, 256 << 20, 1 << 20);
    Ops.load(next, image, &report);
    return next;
}

fn putU64(b: []u8, at: usize, v: u64) void {
    std.mem.writeInt(u64, b[at..][0..8], v, .little);
}

test "engine headless: a carry with fields out of range or out of order is refused, never a panic" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const gpa = testing.allocator;
    const loop = try newLoop(gpa, 1 << 20);
    defer freeLoop(gpa, loop);
    try playWithCuts(loop);
    _ = try Ops.rewind(loop, 10);
    const carry = (try Ops.restartState(loop, gpa)).?;
    defer gpa.free(carry);
    const d = history.decode(carry).?;
    try testing.expect(history.invalid(&d) == null);
    try testing.expectEqual(@as(u32, 2), d.image_count);
    const row0 = history.header_bytes + 4;
    const len0 = std.mem.readInt(u32, carry[row0 + 33 ..][0..4], .little);
    const row1 = row0 + 37 + len0;
    const hashes = row1 + 37 + std.mem.readInt(u32, carry[row1 + 33 ..][0..4], .little) + 4;
    const C = struct {
        fn set(b: []u8, at_v: [2]u64) void {
            putU64(b, @intCast(at_v[0]), at_v[1]);
        }
        fn flags(b: []u8, at: usize) void {
            b[at] = 0;
        }
        fn byte(b: []u8, at: usize) void {
            b[at] = 0xff;
        }
    };
    // The intact carry is taken.
    try testing.expect(try loadCorrupted(gpa, loop, carry, C.set, [2]u64{ 12, std.mem.readInt(u64, carry[12..20], .little) }));
    const cases = [_][2]u64{
        .{ 20, 0 }, // the head before the cursor
        .{ 36, 1 << 40 }, // the cursor offset past the log
        .{ row0 + 8, 1 << 40 }, // an image offset past the log
        .{ row1 + 8, 0 }, // the images out of log order
        .{ row1, 0 }, // the images out of tick order
        .{ row0, 1 << 40 }, // an image after the head
        .{ hashes, 0 }, // a hash before the cursor
        .{ hashes + 16, 1 }, // the hashes out of order
    };
    for (cases) |c| try testing.expect(!try loadCorrupted(gpa, loop, carry, C.set, c));
    try testing.expect(!try loadCorrupted(gpa, loop, carry, C.flags, row1 + 16)); // a restart image that is no cut
    // Every byte of the header and the first image row's fixed part, garbled.
    for (0..row0 + 37) |at| _ = try loadCorrupted(gpa, loop, carry, C.byte, at);
}

test "engine headless: replay compares no image it took itself" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const gpa = testing.allocator;
    const loop = try newLoop(gpa, 1 << 20);
    defer freeLoop(gpa, loop);
    try play(loop, 70);
    const head = loop.hash();
    const bytes = try Ops.reproAlloc(loop, gpa);
    defer gpa.free(bytes);
    // A shallower ring: the repro's newest images do not fit, so replay takes them again as it passes.
    const other = try gpa.create(L);
    defer gpa.destroy(other);
    try other.setup(gpa, null, &.{}, .{ .seed = 1, .hz = 10 });
    defer other.teardown();
    var report: gk_world.RestoreReport = .{};
    try other.restore(bytes, &report);
    try other.startHistory(3, 256 << 20, 1 << 20);
    Ops.load(other, bytes, &report);
    const h = &other.hist;
    const loaded = h.count;
    try testing.expectEqual(@as(usize, 4), loaded);
    const r = try Ops.replayTo(other, null, true, false);
    try testing.expect(!r.diverged);
    try testing.expectEqual(head, other.hash());
    // Only the loaded images after the cursor are checked.
    try testing.expectEqual(@as(u32, @intCast(loaded - 1)), r.checked);
}

const PastProbe = struct {
    pub const name = "past_probe";
    pub const State = struct { live: u32 = 0, past: u32 = 0, held: u32 = 0 };
    pub fn after_event(s: *State, ctx: *engine.Ctx, ev: engine.Event) void {
        if (ev != .background) return;
        const app = engine.appOf(ctx);
        if (app.past) s.past += 1 else s.live += 1;
        if (app.inHistory()) s.held += 1;
    }
};
const HistPast = struct {
    pub const config = Hist.config;
    pub const World = Hist.World;
    pub const start = Hist.start;
    pub const tick = Hist.tick;
    pub const frame = Hist.frame;
    pub const event = Hist.event;
    pub fn plugins(app: *engine.App) !void {
        try app.add(engine.defaults);
        try app.add(PastProbe);
    }
};

test "engine headless: a logged background is past when the replay delivers it again, and live otherwise, in history too" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const gpa = testing.allocator;
    const P = Loop(HistPast);
    const loop = try gpa.create(P);
    defer gpa.destroy(loop);
    try loop.setup(gpa, null, &.{}, .{ .seed = 9, .hz = 10 });
    defer loop.teardown();
    try loop.startHistory(30, 256 << 20, 1 << 20);
    const probe = loop.app.get(PastProbe).?;
    for (0..6) |_| {
        try loop.tickN(1);
        try loop.frameOnce(.{ 100, 100 }, 0.1, 0.016);
    }
    try loop.eventOnce(.background);
    try testing.expectEqual(@as(u32, 1), probe.live);
    try loop.tickN(4);
    _ = try P.History.rewind(loop, 3);
    // In history a live lifecycle event reaches the plugins only. It is real (not `past`), and `inHistory` tells the
    // saves plugin that the World is the past.
    try testing.expect(loop.app.inHistory());
    try loop.event(undefined, .background);
    try testing.expectEqual(@as(u32, 0), probe.past);
    try testing.expectEqual(@as(u32, 2), probe.live);
    try testing.expectEqual(@as(u32, 1), probe.held);
    // A replay delivers the logged event again as the past.
    _ = try P.History.replayTo(loop, null, true, false);
    try testing.expectEqual(@as(u32, 1), probe.past);
    try testing.expectEqual(@as(u32, 2), probe.live);
    try testing.expect(!loop.app.past);
}

/// A game with the optional `restored` hook, which changes the World (as the touch pad's does).
const Restoring = struct {
    pub const config: engine.Config = .{ .title = "restoring", .hz = 10 };
    pub const World = struct {
        steps: u32 = 0,
        restored: u32 = 0,
        rows: gk_world.TableOf(struct { v: u32 = 0 }, .runtime, .{ .warn = false }) = .{},
    };
    var fail = false;
    /// The hook changes nothing (a pad with no finger down).
    var idempotent = false;
    var calls: u32 = 0;
    /// The `frame` hook fails (a failure in the last records of a replay).
    var frame_fails = false;

    pub fn frame(_: *World, _: *engine.Ctx) !void {
        if (frame_fails) return error.Boom;
    }

    pub fn start(world: *World, ctx: *engine.Ctx) !void {
        try world.rows.start(engine.appOf(ctx).gpa, 64);
    }

    pub fn tick(world: *World, _: *engine.Ctx) !void {
        world.steps += 1;
    }

    pub fn restored(world: *World, _: *engine.Ctx) !void {
        calls += 1;
        if (fail) return error.Boom;
        if (idempotent) return;
        world.restored += 1;
    }
};
const R = Loop(Restoring);

fn newRestoring(gpa: std.mem.Allocator, options: loop_mod.SetupOptions) !*R {
    const loop = try gpa.create(R);
    errdefer gpa.destroy(loop);
    try loop.setup(gpa, null, &.{}, options);
    errdefer loop.teardown();
    try loop.startHistory(30, 256 << 20, 1 << 20);
    return loop;
}

fn freeRestoring(gpa: std.mem.Allocator, loop: *R) void {
    loop.teardown();
    gpa.destroy(loop);
}

/// How many cut images the history holds at `tick`: two means a cut that was taken twice.
fn cutCount(loop: *R) usize {
    var n: usize = 0;
    for (0..loop.hist.count) |i| {
        if (loop.hist.slot(i).cut) n += 1;
    }
    return n;
}

fn cutsAt(loop: *R, tick: u64) usize {
    var n: usize = 0;
    for (0..loop.hist.count) |i| {
        const slot = loop.hist.slot(i);
        if (slot.cut and slot.tick == tick) n += 1;
    }
    return n;
}

test "engine headless: the game's restored hook runs after a restore and when the history goes live, and each run is cut" {
    if (comptime !history.enabled) return error.SkipZigTest;
    Restoring.fail = false;
    const gpa = testing.allocator;
    const loop = try newRestoring(gpa, .{ .seed = 9, .hz = 10 });
    defer freeRestoring(gpa, loop);
    try loop.tickN(20);
    try testing.expectEqual(@as(u32, 0), loop.core.world.restored);

    // An image put back: the hook runs once, and one image holds what it did.
    const image = try loop.writeSnapshotAlloc(gpa);
    defer gpa.free(image);
    try loop.tickN(5);
    var report: gk_world.RestoreReport = .{};
    try loop.restore(image, &report);
    try testing.expectEqual(@as(u32, 1), loop.core.world.restored);
    try testing.expectEqual(@as(usize, 1), cutsAt(loop, 20));
    try loop.tickN(10);

    // A rewind is the log's own past: no hook. Replaying to the head makes the World live again: the hook runs.
    _ = try R.History.rewind(loop, 25);
    try testing.expectEqual(@as(u32, 1), loop.core.world.restored);
    _ = try R.History.replayTo(loop, null, false, false);
    try testing.expect(!loop.hist.in_history);
    try testing.expectEqual(@as(u32, 2), loop.core.world.restored);

    // Stepping across the head does the same.
    _ = try R.History.rewind(loop, 29);
    try R.History.stepTick(loop);
    try testing.expectEqual(@as(u32, 1), loop.core.world.restored);
    try R.History.stepTick(loop);
    try testing.expect(!loop.hist.in_history);
    // (The cut record at the head carries the World the last time it went live, 2; the hook adds one.)
    try testing.expectEqual(@as(u32, 3), loop.core.world.restored);

    // So does a rewind to the head itself.
    _ = try R.History.rewind(loop, 25);
    _ = try R.History.rewind(loop, loop.hist.head_tick);
    try testing.expect(!loop.hist.in_history);
    try testing.expectEqual(@as(u32, 4), loop.core.world.restored);

    // Play in history branches: the hook runs, and the cut puts one image at the branch.
    _ = try R.History.rewind(loop, 28);
    const before = loop.core.world.restored;
    try loop.tickN(1);
    try testing.expectEqual(before + 1, loop.core.world.restored);
    try testing.expectEqual(@as(usize, 1), cutsAt(loop, 28));
    try loop.tickN(4);
    const r = try R.History.rewind(loop, 28);
    try testing.expectEqual(@as(u64, 28), r.image_tick);
    try testing.expectEqual(before + 1, loop.core.world.restored);
}

test "engine headless: restore and cut while in history take one image, not two" {
    if (comptime !history.enabled) return error.SkipZigTest;
    Restoring.fail = false;
    const gpa = testing.allocator;
    const loop = try newRestoring(gpa, .{ .seed = 9, .hz = 10 });
    defer freeRestoring(gpa, loop);
    try loop.tickN(30);
    const image = try loop.writeSnapshotAlloc(gpa);
    defer gpa.free(image);
    var report: gk_world.RestoreReport = .{};

    _ = try R.History.rewind(loop, 25);
    try loop.restore(image, &report);
    try testing.expect(!loop.hist.in_history);
    try testing.expectEqual(@as(u32, 1), loop.core.world.restored);
    try testing.expectEqual(@as(usize, 1), cutsAt(loop, 30));

    try loop.tickN(10);
    _ = try R.History.rewind(loop, 35);
    try testing.expect(loop.hist.in_history);
    R.History.cut(loop);
    try testing.expect(!loop.hist.in_history);
    try testing.expectEqual(@as(u32, 2), loop.core.world.restored);
    try testing.expectEqual(@as(usize, 1), cutsAt(loop, 35));
}

test "engine headless: a live restart runs the hook once, after the history started, and replays through the cut" {
    if (comptime !history.enabled) return error.SkipZigTest;
    Restoring.fail = false;
    const gpa = testing.allocator;
    const first = try newRestoring(gpa, .{ .seed = 9, .hz = 10 });
    try first.tickN(20);
    const image = try first.writeSnapshotAlloc(gpa);
    defer gpa.free(image);
    freeRestoring(gpa, first);

    const loop = try gpa.create(R);
    defer gpa.destroy(loop);
    try loop.setup(gpa, null, &.{}, .{ .seed = 9, .hz = 10, .restore = .{ .image = image, .seed = 9, .ticks = 20 } });
    defer loop.teardown();
    loop.core.tick_count = 20;
    try loop.startHistory(30, 256 << 20, 1 << 20);
    try testing.expectEqual(@as(u32, 0), loop.core.world.restored);
    try loop.finishRestart();
    try testing.expectEqual(@as(u32, 1), loop.core.world.restored);
    try loop.finishRestart(); // once
    try testing.expectEqual(@as(u32, 1), loop.core.world.restored);
    try testing.expectEqual(@as(usize, 1), cutsAt(loop, 20));
    try loop.tickN(15);

    // The same build replays through the cut record without a difference, and the hook runs where the World goes live.
    _ = try R.History.rewind(loop, 22);
    const res = try R.History.replayTo(loop, null, true, false);
    try testing.expect(!res.diverged);
    try testing.expect(res.stopped == null);
    try testing.expectEqual(@as(u32, 2), loop.core.world.restored);
}

test "engine headless: a failing restored hook is held, swallowed or fails the restart" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const gpa = testing.allocator;
    const loop = try newRestoring(gpa, .{ .seed = 9, .hz = 10 });
    defer freeRestoring(gpa, loop);
    try loop.tickN(10);
    const image = try loop.writeSnapshotAlloc(gpa);
    defer gpa.free(image);
    var report: gk_world.RestoreReport = .{};
    Restoring.fail = true;
    defer Restoring.fail = false;

    // Not held (no agent control): logged and swallowed, saves off.
    try loop.restore(image, &report);
    try testing.expect(loop.app.failure == null);
    try testing.expect(loop.app.aborted);

    // Held (a live agent without a script): the run stops and says which hook.
    loop.app.pause_on_error = true;
    try loop.restore(image, &report);
    try testing.expectEqual(engine.Hook.restored, loop.app.failure.?.hook);
    loop.app.resumeRun();

    // A live restart: the launch fails.
    loop.live.restored = true;
    loop.live.finished = false;
    try testing.expectError(error.Boom, loop.finishRestart());
}

test "engine headless: an edit made in history is logged before the hook and its cut, so it replays once" {
    if (comptime !history.enabled) return error.SkipZigTest;
    Restoring.fail = false;
    Restoring.idempotent = false;
    const gpa = testing.allocator;
    const loop = try newRestoring(gpa, .{ .seed = 9, .hz = 10 });
    defer freeRestoring(gpa, loop);
    try loop.tickN(20);
    _ = try R.History.rewind(loop, 12);
    try testing.expect(loop.hist.in_history);

    var out_buf: [128]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var diag: gk_world.path.Diag = .{};
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try gk_world.path.spawn(loop.core.world, "rows", "{\"v\":7}", arena.allocator(), &out, &diag);
    R.History.onEdit(loop, .spawn, "rows", "{\"v\":7}");
    try testing.expect(!loop.hist.in_history);
    try testing.expectEqual(@as(usize, 1), loop.core.world.rows.count());
    try testing.expectEqual(@as(u32, 1), loop.core.world.restored);

    try loop.tickN(5);
    _ = try R.History.rewind(loop, 13);
    const res = try R.History.replayTo(loop, null, true, false);
    try testing.expect(res.stopped == null);
    try testing.expect(!res.diverged);
    try testing.expectEqual(@as(usize, 1), loop.core.world.rows.count());
}

test "engine headless: a replay that ends live with a failure held waits for the resume to run the hook" {
    if (comptime !history.enabled) return error.SkipZigTest;
    Restoring.fail = false;
    Restoring.idempotent = false;
    const gpa = testing.allocator;
    const loop = try newRestoring(gpa, .{ .seed = 9, .hz = 10 });
    defer freeRestoring(gpa, loop);
    try loop.tickN(10);
    try loop.frameOnce(.{ 100, 100 }, 0.5, 0.016);
    _ = try R.History.rewind(loop, 10);
    try testing.expect(loop.hist.in_history);
    const before = loop.core.world.restored;

    // The last record, a frame, fails in the replay: the run is held, and the replay still ends live.
    loop.app.pause_on_error = true;
    Restoring.frame_fails = true;
    _ = try R.History.replay(loop, .{ .pos = loop.hist.log.end }, false, false);
    Restoring.frame_fails = false;
    try testing.expect(loop.app.failure != null);
    try testing.expect(!loop.hist.in_history);
    try testing.expectEqual(before, loop.core.world.restored);
    try testing.expect(loop.hist.restored_pending);

    // The resume (`syncHold`) drops the failure and cuts: the deferred hook runs before that cut.
    loop.app.resumeRun();
    R.History.cut(loop);
    try testing.expectEqual(before + 1, loop.core.world.restored);
    try testing.expect(!loop.hist.restored_pending);
    try testing.expectEqual(@as(usize, 1), cutsAt(loop, 10));
}

test "engine headless: a hook that changes nothing takes no image, so Back and Live do not push the window out" {
    if (comptime !history.enabled) return error.SkipZigTest;
    Restoring.fail = false;
    Restoring.idempotent = true;
    defer Restoring.idempotent = false;
    const gpa = testing.allocator;
    const loop = try newRestoring(gpa, .{ .seed = 9, .hz = 10 });
    defer freeRestoring(gpa, loop);
    try loop.tickN(35);
    const cuts = cutCount(loop);
    const images = loop.hist.count;
    Restoring.calls = 0;

    for (0..4) |_| {
        _ = try R.History.rewind(loop, 15);
        _ = try R.History.replayTo(loop, null, false, false);
        try testing.expect(!loop.hist.in_history);
    }
    try testing.expectEqual(@as(u32, 4), Restoring.calls);
    try testing.expectEqual(cuts, cutCount(loop));
    try testing.expectEqual(images, loop.hist.count);

    // A branch too.
    _ = try R.History.rewind(loop, 15);
    try loop.tickN(1);
    try testing.expectEqual(@as(u32, 5), Restoring.calls);
    try testing.expectEqual(cuts, cutCount(loop));
}

test "engine headless: a bookmark opens in place at the moment it was saved, and the history goes on from it" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const gpa = testing.allocator;
    const loop = try newLoop(gpa, 1 << 20);
    defer freeLoop(gpa, loop);
    try play(loop, 70);
    // Saved while in history: the moment is the cursor, not the head.
    _ = try Ops.rewind(loop, 33);
    const moment = loop.hash();
    const saved_at = loop.hist.cursor_tick;
    const saved_pos = loop.hist.cursor - loop.hist.log.start;
    const bytes = try Ops.reproAlloc(loop, gpa);
    defer gpa.free(bytes);
    _ = try Ops.replayTo(loop, null, false, false);
    const head = loop.hash();
    try testing.expect(moment != head);

    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var path_buf: [128]u8 = undefined;
    const file = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/b.gkimg", .{temp.sub_path});
    try temp.dir.writeFile(testing.io, .{ .sub_path = "b.gkimg", .data = bytes });

    // Another run, further along, with another seed: the jump replaces all of it.
    const other = try gpa.create(L);
    defer freeLoop(gpa, other);
    try other.setup(gpa, null, &.{}, .{ .seed = 1, .hz = 10 });
    try other.startHistory(30, 256 << 20, 1 << 20);
    try play(other, 15);
    try testing.expectEqual(bookmarks.Compat.ok, Ops.inspectPrefix(other, bytes[0..@min(bytes.len, 4096)]));
    other.core.game_build = 5;
    try testing.expectEqual(bookmarks.Compat.other_build, Ops.inspectPrefix(other, bytes[0..@min(bytes.len, 4096)]));
    other.core.game_build = 0;

    const landed = try Ops.loadFile(other, file, saved_pos);
    try testing.expectEqual(saved_at, landed.tick);
    try testing.expectEqual(moment, other.hash());
    try testing.expect(other.hist.in_history);
    try testing.expectEqual(@as(u64, 70), other.hist.head_tick);
    // The saved run's future is there to replay, and reaches the same head.
    const r = try Ops.replayTo(other, null, false, false);
    try testing.expect(!r.diverged);
    try testing.expectEqual(head, other.hash());
    // Without a position the jump lands at the head, live and paused.
    try testing.expectEqual(@as(u64, 70), (try Ops.loadFile(other, file, null)).tick);
    try testing.expectEqual(head, other.hash());
    try testing.expect(!other.hist.in_history);

    // Saved live: the moment is the head, after the last tick's frame and event records, which a tick number cannot name.
    try play(loop, 5);
    const live_hash = loop.hash();
    const live_pos = loop.hist.cursor - loop.hist.log.start;
    const live_bytes = try Ops.reproAlloc(loop, gpa);
    defer gpa.free(live_bytes);
    try temp.dir.writeFile(testing.io, .{ .sub_path = "live.gkimg", .data = live_bytes });
    const live_file = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/live.gkimg", .{temp.sub_path});
    const opened_live = try Ops.loadFile(other, live_file, live_pos);
    try testing.expectEqual(@as(u64, 75), opened_live.tick);
    try testing.expect(opened_live.warning == null);
    try testing.expectEqual(live_hash, other.hash());
    try testing.expect(!other.hist.in_history);

    // The changed game fails a tick during the replay: the file is loaded all the same, and the reason comes back.
    other.app.pause_on_error = true;
    Hist.fail_at = 73; // the newest image is at tick 70, so the replay to tick 75 crosses it
    defer Hist.fail_at = null;
    const stopped = try Ops.loadFile(other, live_file, live_pos);
    try testing.expect(stopped.warning != null);
    try testing.expectEqual(@as(u64, 72), stopped.tick);
    try testing.expectEqual(@as(u64, 75), other.hist.head_tick);
    try testing.expect(other.hist.in_history);
}

const Other = struct {
    pub const config: engine.Config = .{ .title = "other", .hz = 10 };
    pub const World = struct { n: u32 = 0, m: u32 = 0 };
    pub fn start(_: *World, _: *engine.Ctx) !void {}
    pub fn tick(world: *World, _: *engine.Ctx) !void {
        world.n += 1;
    }
};

test "engine headless: a bookmark from another World layout is refused and changes nothing" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const gpa = testing.allocator;
    const loop = try newLoop(gpa, 1 << 20);
    defer freeLoop(gpa, loop);
    try play(loop, 40);
    const bytes = try Ops.reproAlloc(loop, gpa);
    defer gpa.free(bytes);

    const OtherLoop = Loop(Other);
    const foreign = try gpa.create(OtherLoop);
    defer gpa.destroy(foreign);
    try foreign.setup(gpa, null, &.{}, .{ .seed = 2, .hz = 10 });
    defer foreign.teardown();
    try foreign.startHistory(30, 256 << 20, 1 << 20);
    try foreign.tickN(5);
    const before = foreign.hash();
    const head = foreign.hist.head_tick;
    try testing.expectEqual(bookmarks.Compat.other_layout, OtherLoop.History.inspectPrefix(foreign, bytes));
    try testing.expectError(error.OtherLayout, OtherLoop.History.loadImage(foreign, bytes));
    try testing.expectEqual(before, foreign.hash());
    try testing.expectEqual(head, foreign.hist.head_tick);
    try testing.expect(!foreign.hist.in_history);

    // A prefix that ends inside the header is not an image to judge yet.
    try testing.expectEqual(bookmarks.Compat.unchecked, Ops.inspectPrefix(loop, bytes[0..12]));
    try testing.expectEqual(bookmarks.Compat.unreadable, Ops.inspectPrefix(loop, "not an image"));
}

test "engine headless: a damaged bookmark or one without a history is handled before the World is touched" {
    if (comptime !history.enabled) return error.SkipZigTest;
    const gpa = testing.allocator;
    const loop = try newLoop(gpa, 1 << 20);
    defer freeLoop(gpa, loop);
    try play(loop, 40);
    const bytes = try Ops.reproAlloc(loop, gpa);
    defer gpa.free(bytes);
    const before = loop.hash();

    try testing.expectError(error.NotAnImage, Ops.loadImage(loop, bytes[0 .. bytes.len / 2]));
    try testing.expectError(error.NotAnImage, Ops.loadImage(loop, "not an image at all"));
    // A history entry whose cursor is not the image's tick.
    const bad = try gpa.dupe(u8, bytes);
    defer gpa.free(bad);
    const info = try gk_world.snapshot.inspect(bad);
    const entry = info.state(history.state_name).?;
    const at = @intFromPtr(entry.ptr) - @intFromPtr(bad.ptr);
    std.mem.writeInt(u64, bad[at + 28 ..][0..8], 999, .little);
    try testing.expectError(error.BadHistory, Ops.loadImage(loop, bad));
    try testing.expectEqual(before, loop.hash());
    try testing.expectEqual(@as(u64, 40), loop.hist.head_tick);

    // A plain World image (no history) restores as a state, a cut.
    try play(loop, 5);
    const plain = try loop.writeSnapshotAlloc(gpa);
    defer gpa.free(plain);
    try play(loop, 30);
    try testing.expectEqual(@as(u64, 45), try Ops.loadImage(loop, plain));
    try testing.expectEqual(@as(u64, 45), loop.core.tick_count);
}
