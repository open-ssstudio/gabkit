//! Clip playback (clip.zig): evaluation, events, writers, `then`, loops, states that play clips, hot reload carry.
const std = @import("std");
const zon = @import("zon.zig");
const bake = @import("bake.zig");
const uib = @import("uib.zig");
const host = @import("host.zig");
const tree = @import("tree.zig");
const clip = @import("clip.zig");
const bindings = @import("bindings.zig");
const motion = @import("gk_motion");

const testing = std.testing;
const a = testing.allocator;
const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x20\x00\x00\x00\x18";

const source =
    \\.{ .name = "Hud", .kind = .screen, .canvas = .{ 100, 100 },
    \\  .root = .{ .name = "Root", .children = .{
    \\    .{ .name = "Box", .size = .{ .w = 40, .h = 40 }, .sprite = .{ .tex = "sheet.png" } },
    \\    .{ .name = "Bar", .sprite = .{ .tex = "sheet.png" }, .fill = .{ .kind = .from_start } },
    \\    .{ .name = "Sparks", .particles = .{ .effect = "sparks", .play = false } },
    \\    .{ .name = "Card", .instance = "Card" },
    \\  } },
    \\  .states = .{
    \\    .look = .{ .shown = .{ .{ "Box", .x, 5 } }, .hidden = .{ .{ "Box", .x, 0 } }, .plain = .{ .{ "Box", .x, 9 } } },
    \\    .view = .{ .open = .{ .{ "Box", .visible, true } }, .closed = .{ .{ "Box", .visible, false } } },
    \\  },
    \\  .transitions = .{
    \\    .look = .{ .states = .{ .shown = .{ .clip = "drop" }, .hidden = .{ .clip = "lift" } } },
    \\    .view = .{ .states = .{ .closed = .{ .clip = "lift" } } },
    \\  },
    \\  .events = .{ "land", "done" },
    \\  .clips = .{
    \\    .drop = .{
    \\      .length = 1,
    \\      .pivots = .{ .Box = .{ 0.5, 1 } },
    \\      .tracks = .{
    \\        .{ "Box", .offset_y, .{ .{ .at = 0.2, .dur = 0.4, .from = -100, .to = 0, .ease = .in_quad } } },
    \\        .{ "Box", .alpha, .{ .{ .dur = 0.5, .to = 100 } } },
    \\        .{ "Box", .squash, .{ .{ .at = 0.6, .dur = 0.4, .ring = .{ .amount = 0.3, .hz = 3, .decay = 0.12 } } } },
    \\        .{ "Bar", .fill_amount, .{ .{ .at = 0.5, .to = 0.25 } } },
    \\      },
    \\      .keys = .{ .{ .at = 0.6, .event = "land", .burst = "Sparks" }, .{ .at = 1, .event = "done" } },
    \\      .then = "idle",
    \\    },
    \\    .idle = .{ .length = 0.5, .loop = true, .tracks = .{ .{ "Box", .rotation, .{ .{ .dur = 0.5, .wobble = .{ .amount = 5, .hz = 2 } } } } } },
    \\    .lift = .{ .length = 0.4, .tracks = .{ .{ "Box", .offset_y, .{ .{ .dur = 0.4, .to = -50 } } } } },
    \\    .shake = .{ .length = 0.5, .tracks = .{ .{ "Box", .offset, .{ .{ .dur = 0.5, .shake = .{ .amount = .{ 4, 4 }, .hz = 30 } } } } } },
    \\    .fade = .{ .length = 0.5, .tracks = .{ .{ "Box", .alpha, .{ .{ .dur = 0.5, .to = 0 } } } } },
    \\  },
    \\}
;

const card =
    \\.{ .name = "Card", .kind = .component,
    \\  .root = .{ .name = "Card", .size = .{ .w = 10, .h = 10 }, .children = .{ .{ .name = "Face", .size = .{ .w = 10, .h = 10 }, .sprite = .{ .tex = "sheet.png" } } } },
    \\  .clips = .{ .pop = .{ .length = 0.2, .tracks = .{ .{ "Face", .scale, .{ .{ .dur = 0.2, .from = 0, .to = 1 } } } } } },
    \\}
;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    bytes: []align(8) u8,
    project: host.Project,
    screen: host.Screen,

    fn init(allocator: std.mem.Allocator, sources: []const [:0]const u8) !*Fixture {
        const f = try a.create(Fixture);
        errdefer a.destroy(f);
        f.arena = .init(a);
        errdefer f.arena.deinit();
        const model = try bakeModel(&f.arena, sources);
        f.bytes = try uib.write(a, model);
        errdefer a.free(f.bytes);
        f.project = try host.Project.load(a, f.bytes);
        errdefer f.project.deinit();
        f.screen = try f.project.create(allocator, "Hud", .{ .pixels = .{ 100, 100 } });
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.screen.deinit();
        f.project.deinit();
        a.free(f.bytes);
        f.arena.deinit();
        a.destroy(f);
    }

    fn node(f: *Fixture, path: []const u8) *tree.Node {
        return &f.screen.runtime.nodes[f.screen.runtime.find(path).?];
    }
};

fn bakeModel(arena: *std.heap.ArenaAllocator, sources: []const [:0]const u8) !uib.Model {
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sheet.png", .data = png });
    const palette = try bake.readPalette(&diag, "palette.json", "{}");
    const inputs = try arena.allocator().alloc(bake.Input, sources.len);
    for (sources, inputs, 0..) |text, *input, i| {
        const path = if (i == 0) "Hud.ui.zon" else try std.fmt.allocPrint(arena.allocator(), "Doc{d}.ui.zon", .{i});
        input.* = .{ .path = path, .document = try zon.parse(a, path, text, &diag) };
    }
    return bake.build(a, &diag, testing.io, tmp.dir, inputs, palette) catch |err| {
        for (diag.messages.items) |m| std.debug.print("{s}\n", .{m});
        return err;
    };
}

fn bakeErrors(arena: *std.heap.ArenaAllocator, text: [:0]const u8) ![]const []const u8 {
    var diag: zon.Diagnostics = .{ .arena = arena.allocator() };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sheet.png", .data = png });
    const palette = try bake.readPalette(&diag, "palette.json", "{}");
    const inputs = try arena.allocator().alloc(bake.Input, 2);
    inputs[0] = .{ .path = "Hud.ui.zon", .document = try zon.parse(a, "Hud.ui.zon", text, &diag) };
    inputs[1] = .{ .path = "Card.ui.zon", .document = try zon.parse(a, "Card.ui.zon", card, &diag) };
    if (bake.build(a, &diag, testing.io, tmp.dir, inputs, palette)) |_| return &.{} else |err| switch (err) {
        error.BakeFailed => return diag.messages.items,
        else => return err,
    }
}

const Clip = enum(u32) { drop, idle, lift, shake, fade };

fn approx(expected: f32, actual: f32) !void {
    try testing.expectApproxEqAbs(expected, actual, 1e-4);
}

test "a clip's pose is a function of its time: stepping and seeking agree, before a tween its start holds" {
    const f = try Fixture.init(a, &.{ source, card });
    defer f.deinit();
    const s = &f.screen;
    const box = f.node("Box");
    const h = try s.play(Clip.drop, .{});
    // At 0 the offset tween (from 0.2) holds its `from`; the alpha tween captures the authored 255.
    try approx(-100, box.paint.dy);
    try testing.expectEqual(@as(u8, 255), box.p.alpha);
    try testing.expectEqual(@as(?[2]f32, .{ 0.5, 1 }), box.paint.pivot);
    var stepped: [20][3]f32 = undefined;
    for (&stepped) |*row| {
        _ = s.step(0.02);
        row.* = .{ box.paint.dy, @floatFromInt(box.p.alpha), box.paint.sy };
    }
    try approx(0.4, s.clipTime(h).?);
    // The in_quad tween at 0.4: halfway through its time, a quarter of its way.
    try approx(-75, box.paint.dy);
    for (stepped, 1..) |row, i| {
        try s.seek(h, @as(f32, @floatFromInt(i)) * 0.02, .{});
        try approx(row[0], box.paint.dy);
        try approx(row[1], @floatFromInt(box.p.alpha));
        try approx(row[2], box.paint.sy);
    }
    // The ring is gk_motion's: squash 1 + 0.3 * wobble, as height times it.
    try s.seek(h, 0.7, .{});
    const w = 1 + 0.3 * motion.wobble(0.1, 3, 0.12);
    try approx(w, box.paint.sy);
    try approx(1 / w, box.paint.sx);
    // A step applies at its time and not before.
    try approx(f.node("Bar").p.fill.?.amount, 0.25);
    try s.seek(h, 0.3, .{});
    try approx(1, f.node("Bar").p.fill.?.amount);
}

test "keys are reported once each in order, backwards in reverse, and a skip marks the rest skipped" {
    const f = try Fixture.init(a, &.{ source, card });
    defer f.deinit();
    const s = &f.screen;
    const h = try s.play(Clip.drop, .{});
    _ = s.step(0.5);
    try testing.expect(s.pollClipEvent() == null);
    _ = s.step(0.25);
    const land = s.pollClipEvent().?;
    try testing.expectEqual(clip.EventKind.key, land.kind);
    try testing.expectEqual(@as(u32, 0), land.event);
    try testing.expectEqual(f.screen.runtime.find("Sparks"), land.burst);
    try testing.expectEqualSlices(tree.Id, &.{f.screen.runtime.find("Sparks").?}, s.runtime.clips.takeBursts());
    try testing.expect(s.pollClipEvent() == null);
    // Backwards over the key reports it again; a seek reports nothing unless asked.
    try s.reverse(h);
    _ = s.step(0.25);
    try testing.expectEqual(@as(u32, 0), s.pollClipEvent().?.event);
    try s.seek(h, 0.9, .{});
    try testing.expect(s.pollClipEvent() == null);
    try s.seek(h, 0.5, .{ .events = true });
    try testing.expectEqual(@as(u32, 0), s.pollClipEvent().?.event);
    try s.setSpeed(h, 1);
    try s.skip(h);
    const skipped = [_]clip.Event{ s.pollClipEvent().?, s.pollClipEvent().?, s.pollClipEvent().? };
    try testing.expect(skipped[0].skipped and skipped[0].event == 0);
    try testing.expect(skipped[1].skipped and skipped[1].event == 1);
    try testing.expectEqual(clip.EventKind.ended, skipped[2].kind);
    // `then` started the looping idle clip under the same handle.
    try testing.expectEqual(clip.Status.playing, s.clipStatus(h).?);
    _ = s.step(1.2);
    try approx(0.2, s.clipTime(h).?);
}

test "an ended clip holds at no cost, and a paused or finished track writes nothing" {
    const f = try Fixture.init(a, &.{ source, card });
    defer f.deinit();
    const s = &f.screen;
    const h = try s.play(Clip.lift, .{});
    _ = s.step(0.5);
    try testing.expectEqual(clip.Status.held, s.clipStatus(h).?);
    try approx(-50, f.node("Box").paint.dy);
    try testing.expectEqual(clip.EventKind.ended, s.pollClipEvent().?.kind);
    const revision = s.runtime.revision;
    _ = s.step(0.1);
    try testing.expectEqual(revision, s.runtime.revision);
    // Played backwards from the end it plays again.
    try s.reverse(h);
    _ = s.step(0.2);
    try approx(-25, f.node("Box").paint.dy);
    try s.pause(h);
    const paused = s.runtime.revision;
    _ = s.step(0.1);
    try testing.expectEqual(paused, s.runtime.revision);
    try s.unpause(h);
    _ = s.step(0.3);
    try approx(0, f.node("Box").paint.dy);
    try testing.expect(s.stop(h, true));
    try testing.expect(!s.stop(h, true));
    try testing.expectError(error.InvalidHandle, s.pause(h));
}

test "the writer started last wins: a clip takes a value from a bind and a state, and gives it up to later ones" {
    const f = try Fixture.init(a, &.{ source, card });
    defer f.deinit();
    const s = &f.screen;
    const id = s.runtime.find("Box").?;
    var bank = try motion.Motions.init(a, .{ .capacity = 4, .event_capacity = 4 });
    defer bank.deinit(a);
    try s.reserveMotionBinds(4);
    _ = try s.node(id).tweenTo(&bank, .paint_offset, .{ 0, 30 }, .{ .duration = 1 });
    try testing.expect(s.node(id).motionBound(.paint_offset));
    const h = try s.play(Clip.lift, .{});
    try testing.expect(!s.node(id).motionBound(.paint_offset));
    _ = s.step(0.2);
    try approx(-25, s.runtime.nodes[id].paint.dy);
    // A direct write takes the offset back; the clip no longer moves it, and a restore leaves it alone.
    try s.node(id).setPaintChannels(.{ .offset = true }, .{ .dy = 7 });
    _ = s.step(0.1);
    try approx(7, s.runtime.nodes[id].paint.dy);
    // A later clip on the same value takes it from an earlier one.
    const first = try s.play(Clip.drop, .{});
    const second = try s.play(Clip.lift, .{ .start_at = 0.4 });
    _ = s.step(0.1);
    try approx(-50, s.runtime.nodes[id].paint.dy);
    // The first still owns alpha and squash; stopping it with restore puts alpha back, not the offset.
    try testing.expect(s.stop(first, true));
    try testing.expectEqual(@as(u8, 255), s.runtime.nodes[id].p.alpha);
    try approx(-50, s.runtime.nodes[id].paint.dy);
    try testing.expect(s.stop(second, true));
    try approx(0, s.runtime.nodes[id].paint.dy);
    _ = h;
}

test "a state that names a clip plays it, and another state of the category interrupts it" {
    const f = try Fixture.init(a, &.{ source, card });
    defer f.deinit();
    const s = &f.screen;
    const box = f.node("Box");
    try s.node(0).setState("look", "shown");
    try approx(5, box.p.offset[0]);
    try approx(-100, box.paint.dy);
    // A tool scrubs the state's clip through its handle.
    const state_clip = s.stateClip("look").?;
    try testing.expect(s.stateClip("view") == null);
    try s.seek(state_clip, 0.6, .{});
    try approx(0, box.paint.dy);
    try s.seek(state_clip, 0, .{});
    _ = s.step(0.5);
    try testing.expect(box.p.alpha < 255);
    // The lift clip takes the offset; the drop clip stops and puts the alpha it still owned back.
    try s.node(0).setState("look", "hidden");
    try testing.expectEqual(@as(u8, 255), box.p.alpha);
    _ = s.step(0.4);
    try approx(-50, box.paint.dy);
    // A state without a clip stops the lift clip and the offset goes back to rest.
    try s.node(0).setState("look", "plain");
    try approx(0, box.paint.dy);
    try approx(9, box.p.offset[0]);
    try testing.expectEqual(@as(usize, 0), s.runtime.clips.live);
}

test "a component's clip plays on an item through the generated play, and a removed item drops it" {
    const f = try Fixture.init(a, &.{ source, card });
    defer f.deinit();
    const s = &f.screen;
    try s.reserve("Card", 2);
    const item = try s.addItem(0, "Card");
    const face = try s.runtime.itemNode(item, 1);
    const h = try s.playNamed("pop", .{ .on = item });
    try approx(1e-4, s.runtime.readNode(face).?.paint.sx);
    _ = s.step(0.1);
    try approx(0.5, s.runtime.readNode(face).?.paint.sx);
    // The static instance of the component plays it too.
    _ = try s.playNamed("pop", .{ .on = s.runtime.find("Card").? });
    try s.removeItem(item);
    try testing.expect(s.clipStatus(h) == null);
    try testing.expectError(error.UnknownClip, s.playNamed("pop", .{}));
    try testing.expectError(error.UnknownNode, s.playNamed("pop", .{ .on = s.runtime.find("Box").? }));
}

test "a shake is the same at every seek, loops wrap and report their keys every pass" {
    const f = try Fixture.init(a, &.{ source, card });
    defer f.deinit();
    const s = &f.screen;
    const box = f.node("Box");
    const h = try s.play(Clip.shake, .{ .loops = 3 });
    _ = s.step(0.13);
    const at = .{ box.paint.dx, box.paint.dy };
    try testing.expect(at[0] != 0 and @abs(at[0]) <= 4);
    try s.seek(h, 0.4, .{});
    try s.seek(h, 0.13, .{});
    try testing.expectEqual(at, .{ box.paint.dx, box.paint.dy });
    _ = s.step(1.5);
    try testing.expectEqual(clip.Status.held, s.clipStatus(h) orelse .held);
    const drop = try s.play(Clip.drop, .{ .loops = 0 });
    _ = s.step(2.75);
    var lands: usize = 0;
    while (s.pollClipEvent()) |e| lands += @intFromBool(e.kind == .key and e.event == 0 and e.handle.slot == drop.slot);
    try testing.expectEqual(@as(usize, 3), lands);
}

/// Plays every clip of every document of `sources` on one screen and seeks it on another, frame by frame up to its length:
/// both draw the same commands. Returns how many clips it checked.
fn expectSeekDrawsAsPlayed(sources: []const [:0]const u8) !usize {
    const played = try Fixture.init(a, sources);
    defer played.deinit();
    const sought = try Fixture.init(a, sources);
    defer sought.deinit();
    // A power-of-two step keeps the played clock exact, so both screens evaluate the same times.
    const dt: f32 = 1.0 / 64.0;
    var checked: usize = 0;
    const model = played.project.model;
    for (model.documents) |d| for (d.clip_names, d.clips(model), 0..) |name, c, id| {
        // A component's clips play on its instance in the screen, named as the component.
        const on: ?tree.Id = if (d.kind == .component) played.screen.runtime.find(d.name) orelse continue else null;
        if (d.kind != .component and !std.mem.eql(u8, d.name, "Hud")) continue;
        const hp = try played.screen.play(@as(u32, @intCast(id)), .{ .on = on });
        const hs = try sought.screen.play(@as(u32, @intCast(id)), .{ .on = on });
        var i: f32 = 1;
        while (i * dt < c.length) : (i += 1) {
            _ = played.screen.step(dt);
            try sought.screen.seek(hs, i * dt, .{});
            try testing.expectEqual(played.screen.clipTime(hp), sought.screen.clipTime(hs));
            const want = (try played.screen.collect()).list.commands;
            const got = (try sought.screen.collect()).list.commands;
            testing.expectEqualDeep(want, got) catch |err| {
                std.debug.print("clip '{s}' at {d}\n", .{ name, i * dt });
                return err;
            };
        }
        _ = played.screen.stop(hp, true);
        _ = sought.screen.stop(hs, true);
        while (played.screen.pollClipEvent()) |_| {}
        while (sought.screen.pollClipEvent()) |_| {}
        checked += 1;
    };
    return checked;
}

test "seeking any clip to a time draws the same as playing it there, for every clip of the fixtures" {
    try testing.expectEqual(@as(usize, 6), try expectSeekDrawsAsPlayed(&.{ source, card }));
    try testing.expectEqual(@as(usize, 8), try expectSeekDrawsAsPlayed(&.{reduced_source}));
}

test "64 clips play with no allocation per frame once the screen exists" {
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    const w = &text.writer;
    try w.writeAll(".{ .name = \"Hud\", .kind = .screen, .canvas = .{ 100, 100 }, .root = .{ .name = \"Root\", .children = .{\n");
    for (0..64) |i| try w.print("  .{{ .name = \"N{d}\", .size = .{{ .w = 8, .h = 8 }}, .sprite = .{{ .tex = \"sheet.png\" }} }},\n", .{i});
    try w.writeAll("} },\n.clips = .{\n");
    // Four tracks each, as in `ui-bench --clips`: an eased offset, a scale ring, an alpha tween and a rotation wobble.
    for (0..64) |i| try w.print(
        \\  .c{d} = .{{ .length = 1, .loop = true, .tracks = .{{
        \\    .{{ "N{d}", .offset_y, .{{ .{{ .dur = 0.5, .from = 0, .to = -20, .ease = .out_quad }}, .{{ .at = 0.5, .dur = 0.5, .to = 0, .ease = .in_quad }} }} }},
        \\    .{{ "N{d}", .scale, .{{ .{{ .dur = 1, .ring = .{{ .amount = 0.2, .hz = 3, .decay = 0.3 }} }} }} }},
        \\    .{{ "N{d}", .alpha, .{{ .{{ .dur = 1, .from = 100, .to = 255 }} }} }},
        \\    .{{ "N{d}", .rotation, .{{ .{{ .dur = 1, .wobble = .{{ .amount = 5, .hz = 2 }} }} }} }},
        \\  }} }},
        \\
    , .{ i, i, i, i, i });
    try w.writeAll("} }\n");
    try w.writeByte(0);
    const written = text.written();
    var counting = std.testing.FailingAllocator.init(a, .{});
    const f = try Fixture.init(counting.allocator(), &.{written[0 .. written.len - 1 :0]});
    defer f.deinit();
    const s = &f.screen;
    try s.reserveClips(64, 64);
    var name: [8]u8 = undefined;
    for (0..64) |i| _ = try s.playNamed(try std.fmt.bufPrint(&name, "c{d}", .{i}), .{ .start_at = @as(f32, @floatFromInt(i)) / 64 });
    const dt: f32 = 1.0 / 60.0;
    // One loop of every clip warms the draw list.
    for (0..60) |_| {
        _ = s.step(dt);
        _ = try s.collect();
    }
    const before = [2]usize{ counting.allocations, counting.resize_index };
    for (0..240) |_| {
        try testing.expectEqual(@as(usize, 64), s.step(dt).clips);
        _ = try s.collect();
    }
    try testing.expectEqual(before, [2]usize{ counting.allocations, counting.resize_index });
    try testing.expectEqual(@as(u32, 64), s.runtime.clips.live);
}

test "clips step with no allocation once the screen exists" {
    var counting = std.testing.FailingAllocator.init(a, .{});
    const f = try Fixture.init(counting.allocator(), &.{ source, card });
    defer f.deinit();
    const s = &f.screen;
    var before: [2]usize = undefined;
    for (0..3) |pass| {
        // The first pass warms the state selection's scratch lists.
        if (pass == 1) before = .{ counting.allocations, counting.resize_index };
        const h = try s.play(Clip.drop, .{});
        for (0..120) |_| {
            _ = s.step(1.0 / 60.0);
            while (s.pollClipEvent()) |_| {}
            _ = s.runtime.clips.takeBursts();
        }
        try s.seek(h, 0.3, .{ .events = true });
        try s.reverse(h);
        _ = s.step(0.2);
        try s.node(0).setState("look", "shown");
        _ = s.step(0.3);
        try s.node(0).setState("look", "hidden");
        _ = s.step(0.5);
        _ = s.stop(h, true);
    }
    try testing.expectEqual(before, [2]usize{ counting.allocations, counting.resize_index });
}

test "a transition clip must name a clip of its document and take no duration; it round trips the binary" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const timed = try bakeErrors(&arena,
        \\.{ .name = "Hud", .kind = .screen, .root = .{ .name = "Root" },
        \\  .states = .{ .look = .{ .on = .{}, .off = .{} } },
        \\  .transitions = .{ .look = .{ .states = .{ .off = .{ .clip = "c", .duration_ms = 5 } } } },
        \\  .clips = .{ .c = .{ .length = 1 } },
        \\}
    );
    try testing.expectEqual(@as(usize, 1), timed.len);
    try testing.expect(std.mem.indexOf(u8, timed[0], ".transitions.look.states.off: a transition with a clip takes no duration_ms") != null);
    const unknown = try bakeErrors(&arena,
        \\.{ .name = "Hud", .kind = .screen, .root = .{ .name = "Root" },
        \\  .states = .{ .look = .{ .on = .{}, .off = .{} } },
        \\  .transitions = .{ .look = .{ .default = .{ .clip = "nope" } } },
        \\  .clips = .{ .c = .{ .length = 1 } },
        \\}
    );
    try testing.expectEqual(@as(usize, 1), unknown.len);
    try testing.expect(std.mem.indexOf(u8, unknown[0], ".transitions.look.default: no clip 'nope'") != null);
    const model = try bakeModel(&arena, &.{ source, card });
    const bytes = try uib.write(a, model);
    defer a.free(bytes);
    const back = try uib.read(a, arena.allocator(), bytes);
    const hud = back.documents[for (back.documents, 0..) |d, i| {
        if (std.mem.eql(u8, d.name, "Hud")) break i;
    } else unreachable];
    try testing.expectEqualStrings("drop", hud.states[0].states[0].transition.?.clip);
    // The generated bindings give each document with clips a typed `play`.
    const generated = try bindings.generate(a, back, 0);
    defer a.free(generated);
    try testing.expect(std.mem.indexOf(u8, generated, "pub fn play(self: Self, clip: Clip") != null);
}

test "playing a clip again restarts it from the authored values, which a stop with restore puts back" {
    const f = try Fixture.init(a, &.{ source, card });
    defer f.deinit();
    const s = &f.screen;
    const box = f.node("Box");
    const first = try s.play(Clip.drop, .{});
    _ = s.step(0.25);
    try testing.expect(box.p.alpha < 255);
    const again = try s.play(Clip.drop, .{});
    try testing.expect(s.clipStatus(first) == null);
    try testing.expectEqual(@as(u8, 255), box.p.alpha);
    _ = s.step(0.25);
    try testing.expect(s.stop(again, true));
    try testing.expectEqual(@as(u8, 255), box.p.alpha);
    try approx(0, box.paint.dy);
}

test "a then chain restores the authored screen: on stop, on a restart and on a state switch" {
    const f = try Fixture.init(a, &.{ source, card });
    defer f.deinit();
    const s = &f.screen;
    const box = f.node("Box");
    const bar = f.node("Bar");
    const authored_fill = bar.p.fill.?.amount;
    // drop ends at 1 and hands over to idle, which keys only the rotation.
    const h = try s.play(Clip.drop, .{});
    _ = s.step(1.1);
    try testing.expectEqual(@as(u8, 100), box.p.alpha);
    try approx(0.25, bar.p.fill.?.amount);
    try testing.expect(box.paint.rotation != 0);
    try testing.expect(s.stop(h, true));
    try testing.expectEqual(@as(u8, 255), box.p.alpha);
    try approx(authored_fill, bar.p.fill.?.amount);
    try approx(0, box.paint.dy);
    try approx(0, box.paint.rotation);
    try approx(1, box.paint.sy);
    // A restart after the chain moved on starts from the authored values again.
    _ = try s.play(Clip.drop, .{});
    _ = s.step(1.1);
    const again = try s.play(Clip.drop, .{});
    try testing.expectEqual(@as(u8, 255), box.p.alpha);
    try approx(authored_fill, bar.p.fill.?.amount);
    _ = s.stop(again, true);
    // A state whose clip chained on is switched off the same way.
    try s.node(0).setState("look", "shown");
    _ = s.step(1.1);
    try s.node(0).setState("look", "plain");
    try testing.expectEqual(@as(u8, 255), box.p.alpha);
    try approx(authored_fill, bar.p.fill.?.amount);
    try approx(0, box.paint.rotation);
}

test "a clip that takes a value from another clip restores the authored value, not the other clip's pose" {
    const f = try Fixture.init(a, &.{ source, card });
    defer f.deinit();
    const s = &f.screen;
    const box = f.node("Box");
    const drop = try s.play(Clip.drop, .{});
    _ = s.step(0.25);
    try testing.expect(box.p.alpha < 255);
    const fade = try s.play(Clip.fade, .{});
    _ = s.step(0.25);
    try testing.expect(s.stop(fade, true));
    try testing.expectEqual(@as(u8, 255), box.p.alpha);
    _ = s.stop(drop, true);
}

test "a state that hides a node with a clip keeps it visible until the clip ends, and transitioning says so" {
    const f = try Fixture.init(a, &.{ source, card });
    defer f.deinit();
    const s = &f.screen;
    const id = s.runtime.find("Box").?;
    // A view navigator hides a view by selecting its hidden state, then waits for `transitioning(view)`.
    try s.node(0).setState("view", "closed");
    try testing.expect(s.runtime.nodes[id].p.visible);
    try testing.expect(s.transitioning(0) and s.transitioning(id));
    _ = s.step(0.2);
    try testing.expect(s.runtime.nodes[id].p.visible and s.transitioning(0));
    try approx(-25, s.runtime.nodes[id].paint.dy);
    _ = s.step(0.25);
    try testing.expect(!s.runtime.nodes[id].p.visible);
    try testing.expect(!s.transitioning(0));
    // A state clip counts for its own length only, not for the looping clip its `then` starts.
    try s.node(0).setState("look", "shown");
    try testing.expect(s.transitioning(0));
    _ = s.step(1.1);
    try testing.expect(!s.transitioning(0));
}

test "a skip and a seek report keys without starting their particle bursts" {
    const f = try Fixture.init(a, &.{ source, card });
    defer f.deinit();
    const s = &f.screen;
    const h = try s.play(Clip.drop, .{});
    try s.seek(h, 0.9, .{ .events = true });
    try testing.expect(s.pollClipEvent().?.burst == null);
    try testing.expectEqual(@as(usize, 0), s.runtime.clips.takeBursts().len);
    try s.seek(h, 0, .{});
    try s.skip(h);
    try testing.expect(s.pollClipEvent().?.burst == null);
    try testing.expectEqual(@as(usize, 0), s.runtime.clips.takeBursts().len);
}

// ---- reduced motion and cue keys ------------------------------------------------------------------------------------

const reduced_head =
    \\.{ .name = "Hud", .kind = .screen, .canvas = .{ 100, 100 },
    \\  .root = .{ .name = "Root", .children = .{ .{ .name = "Box", .size = .{ .w = 40, .h = 40 }, .sprite = .{ .tex = "sheet.png" } } } },
    \\  .states = .{ .pose = .{ .shown = .{ .{ "Box", .x, 5 } }, .hidden = .{ .{ "Box", .x, 0 } } } },
    \\  .transitions = .{ .pose = .{ .states = .{ .shown = .{ .clip = "plain" }, .hidden = .{ .clip = "open" } } } },
    \\  .events = .{ "land", "done" },
    \\  .clips = .{
    \\    .open = .{
    \\      .length = 1,
    \\      .tracks = .{ .{ "Box", .offset_y, .{ .{ .dur = 1, .from = -100, .to = 0 } } } },
    \\      .keys = .{ .{ .at = 0.5, .event = "land", .sound = 7, .haptic = 2 }, .{ .at = 1, .event = "done" } },
    \\      .reduced = "open_calm",
    \\    },
    \\    .open_calm = .{
    \\      .length = 0.2,
    \\      .tracks = .{ .{ "Box", .alpha, .{ .{ .dur = 0.2, .from = 0, .to = 255 } } } },
    \\      .keys = .{ .{ .at = 0.2, .event = "done", .haptic = 3 } },
    \\    },
    \\    .plain = .{
    \\      .length = 1,
    \\      .tracks = .{ .{ "Box", .offset_x, .{ .{ .dur = 1, .from = 0, .to = 20 } } } },
    \\      .keys = .{ .{ .at = 0.5, .event = "land", .sound = 9, .haptic = 16 } },
    \\    },
    \\    .chain = .{
    \\      .length = 0.5,
    \\      .tracks = .{ .{ "Box", .offset_y, .{ .{ .dur = 0.5, .from = 0, .to = -10 } } } },
    \\      .then = "plain",
    \\    },
    \\    .ping = .{ .length = 0.2, .tracks = .{ .{ "Box", .offset_y, .{ .{ .dur = 0.2, .from = 0, .to = -5 } } } }, .keys = .{ .{ .at = 0.1, .event = "land" } }, .then = "pong" },
    \\    .pong = .{ .length = 0.2, .tracks = .{ .{ "Box", .offset_y, .{ .{ .dur = 0.2, .from = -5, .to = 0 } } } }, .then = "ping" },
    \\    .open2 = .{ .length = 1, .tracks = .{ .{ "Box", .offset_x, .{ .{ .dur = 1, .from = 0, .to = 9 } } } }, .reduced = "open_calm" },
    \\    .many = .{ .length = 0.5, .tracks = .{ .{ "Box", .offset_x, .{ .{ .dur = 0.5, .from = 0, .to = 9 } } } }, .keys = .{
;
const many_count = clip.cue_capacity + 4;
const many_keys = blk: {
    var out: []const u8 = "";
    for (0..many_count) |_| out = out ++ ".{ .at = 0.1, .event = \"land\", .sound = 1 }, ";
    break :blk out;
};
const reduced_tail =
    \\    } },
    \\  },
    \\}
;
const reduced_source = std.fmt.comptimePrint("{s} {s}{s}", .{ reduced_head, many_keys, reduced_tail });

const ReducedClip = enum(u32) { open, open_calm, plain, chain, ping, pong, open2, many };

test "a cue key fires once when played, and not on a seek or a skip" {
    const f = try Fixture.init(a, &.{reduced_source});
    defer f.deinit();
    const s = &f.screen;
    const h = try s.play(ReducedClip.open, .{});
    _ = s.step(0.4);
    try testing.expectEqual(@as(usize, 0), s.takeClipCues().len);
    _ = s.step(0.2);
    const cues = s.takeClipCues();
    try testing.expectEqual(@as(usize, 1), cues.len);
    try testing.expectEqual(@as(u32, 7), cues[0].sound);
    try testing.expectEqual(@as(u32, 2), cues[0].haptic);
    _ = s.step(0.1);
    try testing.expectEqual(@as(usize, 0), s.takeClipCues().len);
    // A seek back and a seek over the key report it and raise nothing.
    try s.seek(h, 0.2, .{});
    try s.seek(h, 0.9, .{ .events = true });
    try testing.expectEqual(@as(u32, 0), s.pollClipEvent().?.event);
    try testing.expectEqual(@as(usize, 0), s.takeClipCues().len);
    // A skip from the start reports every key as skipped and raises nothing.
    try s.seek(h, 0, .{});
    while (s.pollClipEvent()) |_| {}
    try s.skip(h);
    try testing.expect(s.pollClipEvent().?.skipped);
    try testing.expectEqual(@as(usize, 0), s.takeClipCues().len);
}

test "a cue key plays backwards too, and a cue-less key raises none" {
    const f = try Fixture.init(a, &.{reduced_source});
    defer f.deinit();
    const s = &f.screen;
    _ = try s.play(ReducedClip.open, .{ .start_at = 1, .speed = -1 });
    _ = s.step(0.6);
    try testing.expectEqual(@as(usize, 1), s.takeClipCues().len);
    // The key at 1 ("done") has no ids, so only the one at 0.5 raised a cue.
    try testing.expect(s.pollClipEvent().?.event == 1);
}

test "under reduced motion a clip plays its reduced variant" {
    const f = try Fixture.init(a, &.{reduced_source});
    defer f.deinit();
    const s = &f.screen;
    s.setReducedMotion(true);
    const h = try s.play(ReducedClip.open, .{});
    const box = f.node("Box");
    try testing.expectEqual(clip.Status.playing, s.clipStatus(h).?);
    try testing.expectEqual(@as(u8, 0), box.p.alpha);
    _ = s.step(0.1);
    try testing.expect(box.p.alpha > 100 and box.p.alpha < 160);
    // The authored clip's own track is not touched.
    try approx(0, box.paint.dy);
    _ = s.step(0.2);
    try testing.expectEqual(@as(u8, 255), box.p.alpha);
    const done = s.pollClipEvent().?;
    try testing.expect(!done.skipped);
    try testing.expectEqual(@as(u32, 1), done.event);
    try testing.expectEqual(@intFromEnum(ReducedClip.open_calm), done.clip);
    // A variant plays like any clip: its key raises its cue.
    const cues = s.takeClipCues();
    try testing.expectEqual(@as(usize, 1), cues.len);
    try testing.expectEqual(@as(u32, 3), cues[0].haptic);
    // Switching it off plays the authored clip again.
    s.setReducedMotion(false);
    _ = try s.play(ReducedClip.open, .{});
    try approx(-100, box.paint.dy);
}

test "under reduced motion a clip without a variant jumps to its end and reports its events as skipped" {
    const f = try Fixture.init(a, &.{reduced_source});
    defer f.deinit();
    const s = &f.screen;
    s.setReducedMotion(true);
    const h = try s.play(ReducedClip.plain, .{});
    const box = f.node("Box");
    try approx(20, box.paint.dx);
    try testing.expectEqual(clip.Status.held, s.clipStatus(h).?);
    const land = s.pollClipEvent().?;
    try testing.expect(land.skipped and land.event == 0 and land.kind == .key);
    try testing.expectEqual(clip.EventKind.ended, s.pollClipEvent().?.kind);
    try testing.expect(s.pollClipEvent() == null);
    // The skipped key's cue is not played: a jump would fire every cue of a clip at once.
    try testing.expectEqual(@as(usize, 0), s.takeClipCues().len);
    // The clips of a `then` chain jump too.
    _ = try s.play(ReducedClip.chain, .{});
    try approx(-10, box.paint.dy);
    try approx(20, box.paint.dx);
    var ends: usize = 0;
    while (s.pollClipEvent()) |e| ends += @intFromBool(e.kind == .ended);
    try testing.expectEqual(@as(usize, 2), ends);
    try testing.expectEqual(@as(usize, 0), s.runtime.clips.playing());
    try testing.expectEqual(@as(usize, 0), s.takeClipCues().len);
}

test "under reduced motion a state that plays a clip jumps or plays the variant" {
    const f = try Fixture.init(a, &.{reduced_source});
    defer f.deinit();
    const s = &f.screen;
    s.setReducedMotion(true);
    try s.node(0).setState("pose", "shown");
    try approx(20, f.node("Box").paint.dx);
    try testing.expect(!s.transitioning(0));
    try s.node(0).setState("pose", "hidden");
    _ = s.step(0.1);
    try testing.expect(f.node("Box").p.alpha < 255);
    try testing.expectEqual(@as(usize, 1), s.runtime.clips.playing());
}

test "reduced motion and cue keys allocate nothing once the screen exists" {
    var counting = std.testing.FailingAllocator.init(a, .{});
    const f = try Fixture.init(counting.allocator(), &.{reduced_source});
    defer f.deinit();
    const s = &f.screen;
    var before: [2]usize = undefined;
    for (0..4) |pass| {
        if (pass == 1) before = .{ counting.allocations, counting.resize_index };
        s.setReducedMotion(pass % 2 == 0);
        _ = try s.play(ReducedClip.open, .{});
        _ = try s.play(ReducedClip.chain, .{});
        for (0..30) |_| {
            _ = s.step(1.0 / 30.0);
            _ = s.takeClipCues();
            while (s.pollClipEvent()) |_| {}
        }
        try s.node(0).setState("pose", "shown");
        _ = s.step(0.5);
        try s.node(0).setState("pose", "hidden");
        _ = s.step(0.5);
    }
    try testing.expectEqual(before, [2]usize{ counting.allocations, counting.resize_index });
}

test "under reduced motion a then cycle holds at the end of a clip and floods no queue" {
    const f = try Fixture.init(a, &.{reduced_source});
    defer f.deinit();
    const s = &f.screen;
    s.setReducedMotion(true);
    const h = try s.play(ReducedClip.ping, .{});
    try testing.expectEqual(clip.Status.held, s.clipStatus(h).?);
    try testing.expectEqual(@as(usize, 0), s.runtime.clips.playing());
    try testing.expectEqual(@as(u64, 0), s.runtime.clips.events_dropped);
    var ended: usize = 0;
    while (s.pollClipEvent()) |e| ended += @intFromBool(e.kind == .ended);
    try testing.expect(ended <= f.screen.runtime.model.clips.len);
    // Stepping afterwards animates nothing.
    const before = f.node("Box").paint.dy;
    _ = s.step(0.5);
    try approx(before, f.node("Box").paint.dy);
}

test "the requested clip decides a restart: the switch flips between plays, and clips sharing a variant stay apart" {
    const f = try Fixture.init(a, &.{reduced_source});
    defer f.deinit();
    const s = &f.screen;
    const first = try s.play(ReducedClip.open, .{});
    s.setReducedMotion(true);
    const second = try s.play(ReducedClip.open, .{});
    try testing.expect(s.clipStatus(first) == null);
    try testing.expect(s.clipStatus(second) != null);
    try testing.expectEqual(@as(u32, 1), s.runtime.clips.live);
    // Two clips with one variant each keep a player.
    const third = try s.play(ReducedClip.open2, .{});
    try testing.expectEqual(@as(u32, 2), s.runtime.clips.live);
    try testing.expect(s.clipStatus(second) != null and s.clipStatus(third) != null);
    // The variant's player is found by the clip that was asked for.
    try testing.expectEqual(second, s.clipHandle("open", null).?);
    try testing.expectEqual(third, s.clipHandle("open2", null).?);
    try testing.expectEqual(second, s.clipHandle("open_calm", null).?);
}

test "cues the game does not take within the frame are dropped, and a full queue counts its losses" {
    const f = try Fixture.init(a, &.{reduced_source});
    defer f.deinit();
    const s = &f.screen;
    _ = try s.play(ReducedClip.open, .{});
    _ = s.step(0.6);
    _ = s.step(0.01);
    try testing.expectEqual(@as(usize, 0), s.takeClipCues().len);
    _ = try s.play(ReducedClip.many, .{});
    _ = s.step(0.2);
    try testing.expectEqual(@as(usize, clip.cue_capacity), s.takeClipCues().len);
    try testing.expectEqual(@as(u64, 4), s.runtime.clips.cues_dropped);
}

test "a clip's length: one pass or its then chain, by handle or by name" {
    const f = try Fixture.init(a, &.{reduced_source});
    defer f.deinit();
    const s = &f.screen;
    try approx(0.5, s.clipLengthNamed("chain", null, .pass).?);
    try approx(1.5, s.clipLengthNamed("chain", null, .chain).?);
    try testing.expectEqual(std.math.inf(f32), s.clipLengthNamed("ping", null, .chain).?);
    try testing.expect(s.clipLengthNamed("nope", null, .pass) == null);
    const h = try s.play(ReducedClip.chain, .{});
    try approx(1.5, s.clipLength(h, .chain).?);
    // Once the chain moves on, the handle measures the clip it plays now.
    _ = s.step(0.6);
    try approx(1, s.clipLength(h, .pass).?);
    _ = s.stop(h, true);
    try testing.expect(s.clipLength(h, .pass) == null);
    // Under reduced motion the handle measures the variant, and the name the authored clip.
    s.setReducedMotion(true);
    try testing.expect(s.reducedMotion());
    const calm = try s.play(ReducedClip.open, .{});
    try approx(0.2, s.clipLength(calm, .pass).?);
    try approx(1, s.clipLengthNamed("open", null, .pass).?);
}

test "a looping clip's chain never ends" {
    const f = try Fixture.init(a, &.{ source, card });
    defer f.deinit();
    try approx(0.5, f.screen.clipLengthNamed("idle", null, .pass).?);
    try testing.expectEqual(std.math.inf(f32), f.screen.clipLengthNamed("drop", null, .chain).?);
    try approx(0.4, f.screen.clipLengthNamed("lift", null, .chain).?);
}

test "under reduced motion the handle of a clip that jumped to its end stays valid until the game stops it" {
    const f = try Fixture.init(a, &.{reduced_source});
    defer f.deinit();
    const s = &f.screen;
    s.setReducedMotion(true);
    const h = try s.play(ReducedClip.plain, .{});
    try testing.expectEqual(clip.Status.held, s.clipStatus(h).?);
    // Another clip takes its only value: a clip that ended by playing would be freed, this one holds.
    _ = try s.play(ReducedClip.many, .{});
    try testing.expectEqual(clip.Status.held, s.clipStatus(h).?);
    try s.pause(h);
    try s.seek(h, 0.5, .{});
    try testing.expectEqual(clip.Status.paused, s.clipStatus(h).?);
    try s.seek(h, 1, .{});
    try testing.expect(s.stop(h, true));
    try testing.expect(s.clipStatus(h) == null);
}

test "a clip played with ignore_reduced_motion plays as authored under reduced motion" {
    const f = try Fixture.init(a, &.{reduced_source});
    defer f.deinit();
    const s = &f.screen;
    const box = f.node("Box");
    s.setReducedMotion(true);
    const h = try s.play(ReducedClip.plain, .{ .ignore_reduced_motion = true });
    try testing.expectEqual(clip.Status.playing, s.clipStatus(h).?);
    try approx(0, box.paint.dx);
    try testing.expect(s.pollClipEvent() == null);
    try s.pause(h);
    try s.seek(h, 0.5, .{});
    try approx(10, box.paint.dx);
    // A clip with a variant plays itself, not the variant.
    const open = try s.play(ReducedClip.open, .{ .ignore_reduced_motion = true });
    try approx(1, s.clipLength(open, .pass).?);
    try approx(-100, box.paint.dy);
}

test "a clip that reduced motion pinned at its end stays pinned over a hot reload" {
    const f = try Fixture.init(a, &.{reduced_source});
    defer f.deinit();
    const s = &f.screen;
    s.setReducedMotion(true);
    const h = try s.play(ReducedClip.plain, .{});
    // `many`, played with the switch off, takes the pinned clip's only value.
    s.setReducedMotion(false);
    _ = try s.play(ReducedClip.many, .{});
    var carried: [4]clip.Carried = undefined;
    var released: [8]clip.Released = undefined;
    const taken = clip.takeForReload(&s.runtime, &carried, &released);
    try testing.expectEqual(@as(usize, 2), taken.carried);
    try testing.expect(carried[0].pinned and !carried[1].pinned);
    var fresh = try tree.Tree.init(a, s.runtime.model, "Hud", null);
    defer fresh.deinit();
    for (carried[0..taken.carried]) |c| try testing.expect(clip.carryTo(&fresh, c, 0));
    // A later writer of the same value frees a held clip that owns nothing, but not a pinned one.
    _ = try clip.play(&fresh, @intFromEnum(ReducedClip.many), .{});
    try testing.expectEqual(clip.Status.held, clip.statusOf(&fresh, h).?);
    try testing.expect(clip.stop(&fresh, h, true));
}
