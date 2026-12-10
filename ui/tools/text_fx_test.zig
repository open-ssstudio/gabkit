//! Text effects through a real engine: the hook's call pattern, the built-ins on screen, and the guarantees (plain draw
//! for unknown ids, identical lists without effects, no allocation on warm frames, reduced motion).
const std = @import("std");
const ui = @import("gk_ui");
const shaped = @import("gk_ui_text");
const fxm = @import("gk_ui_fx");
const a = std.testing.allocator;
const fx = ui.text_fx;
const draw = ui.draw;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

const Fixture = struct {
    project: ui.Project,
    engine: shaped.Engine,
    arena: *std.heap.ArenaAllocator,
    buffers: ui.rich.Buffers,

    fn init() !Fixture {
        return initWith("fixture.ttf", @embedFile("testdata/rich/fixture.ttf"));
    }

    /// The same fixture with another font (the Arabic test face for right-to-left text).
    fn initWith(comptime path: []const u8, comptime bytes: []const u8) !Fixture {
        var project = try ui.Project.load(a, @embedFile("rich.uib"));
        errdefer project.deinit();
        const assets: []const shaped.FontAsset = &.{.{ .path = path, .bytes = bytes }};
        const files: []const shaped.FontFile = &.{.{ .path = path }};
        var engine = try shaped.Engine.init(a, .failing, .{ .assets = assets, .default_fonts = files });
        errdefer engine.deinit();
        _ = try engine.addStyle(.{ .name = "body", .fonts = files, .size = 19 });
        const arena = try a.create(std.heap.ArenaAllocator);
        errdefer a.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const cap: ui.rich.Capacity = .{ .text = 64, .runs = 4, .styles = 4, .objects = 0, .links = 0, .slots = 0, .depth = 2 };
        return .{ .project = project, .engine = engine, .arena = arena, .buffers = try cap.alloc(arena.allocator()) };
    }

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        a.destroy(f.arena);
        f.engine.deinit();
        f.project.deinit();
    }

    fn open(f: *Fixture, allocator: std.mem.Allocator, registry: ?*const fx.Registry, reduced: bool) !ui.Screen {
        return f.project.create(allocator, "Rich", .{
            .pixels = .{ 320, 120 },
            .engine = f.engine.apiEngine(),
            .text_fx = registry,
            .reduced_motion = reduced,
        });
    }

    /// Replace the label's text with `text` under effect `id` (zero is plain).
    fn setText(f: *Fixture, label: ui.NodeHandle, text: []const u8, id: u16) !void {
        var b = ui.rich.Builder.init(f.buffers);
        try b.push(.{ .fx = id });
        try b.text(text);
        try b.pop();
        try label.setRich(b.result());
    }
};

const max_glyphs = 32;
const Quads = struct {
    n: usize = 0,
    g: [max_glyphs]draw.Glyph = undefined,
    /// Underline and strike rules, in order.
    rules: usize = 0,
    r: [max_glyphs]draw.Solid = undefined,

    fn items(q: *const Quads) []const draw.Glyph {
        return q.g[0..q.n];
    }
    fn visible(q: *const Quads) usize {
        var n: usize = 0;
        for (q.items()) |g| n += @intFromBool(g.tint.a > 0);
        return n;
    }
};

/// The glyph commands of a node in the screen's next frame.
fn quadsOf(screen: *ui.Screen, node: ui.NodeHandle) !Quads {
    const frame = try screen.frame();
    const span = screen.commands(node.id).?;
    var q: Quads = .{};
    for (frame.list.commands[span.begin..span.end]) |c| switch (c) {
        .glyph => |g| {
            q.g[q.n] = g;
            q.n += 1;
        },
        .solid => |r| {
            q.r[q.rules] = r;
            q.rules += 1;
        },
        else => {},
    };
    return q;
}

fn labelOf(screen: *ui.Screen) ui.NodeHandle {
    return screen.node(screen.runtime.find("Label").?);
}

const Probe = struct {
    calls: u32 = 0,
    first: u32 = 99,
    last_len: usize = 0,

    pub fn apply(p: *Probe, ctx: fx.RunCtx, glyphs: []fx.GlyphXform) bool {
        p.calls += 1;
        p.first = ctx.first;
        p.last_len = glyphs.len;
        // The first quad is hidden, the second half transparent and red, the third turned, the fourth doubled.
        if (glyphs.len >= 4) {
            glyphs[0].visible = false;
            glyphs[1].alpha = 0.5;
            glyphs[1].color = .{ 1, 0, 0 };
            glyphs[2].rotation = std.math.pi / 2.0;
            glyphs[3].scale = .{ 2, 2 };
            glyphs[3].offset = .{ 5, -3 };
        }
        return false;
    }
};

test "a custom effect gets one call per run and can hide, fade, tint, turn, scale and move quads" {
    var f = try Fixture.init();
    defer f.deinit();
    var probe: Probe = .{};
    const entries = [_]fx.Entry{.{ .id = 1, .fx = fx.TextFx.of(Probe, &probe, "probe") }};
    const reg: fx.Registry = .{ .entries = &entries };
    var plain_screen = try f.open(a, null, false);
    defer plain_screen.deinit();
    var screen = try f.open(a, &reg, false);
    defer screen.deinit();
    try f.setText(labelOf(&plain_screen), "ABCDEF", 1);
    try f.setText(labelOf(&screen), "ABCDEF", 1);
    const plain = try quadsOf(&plain_screen, labelOf(&plain_screen));
    const fxq = try quadsOf(&screen, labelOf(&screen));
    try equal(1, probe.calls);
    try equal(0, probe.first);
    try equal(6, probe.last_len);
    try equal(plain.n, fxq.n);
    try equal(@as(u8, 0), fxq.g[0].tint.a);
    try equal(plain.g[1].tint.a / 2 + plain.g[1].tint.a % 2, fxq.g[1].tint.a);
    try equal(@as(u8, 0), fxq.g[1].tint.g);
    try expect(fxq.g[2].affine != null and @abs(fxq.g[2].affine.?.xx) < 1e-5 and @abs(fxq.g[2].affine.?.yx) > 0.99);
    try expect(fxq.g[3].dst.w > plain.g[3].dst.w * 1.9);
    try expect(fxq.g[4].affine == null);
    try equal(plain.g[4], fxq.g[4]);
    try equal(plain.g[5], fxq.g[5]);
    // The same text drew once; a second frame with no change does not call the effect again.
    _ = try screen.frame();
    try equal(1, probe.calls);
}

test "unknown and unregistered ids draw plain and are counted" {
    var f = try Fixture.init();
    defer f.deinit();
    var none = try f.open(a, null, false);
    defer none.deinit();
    const empty: fx.Registry = .{};
    var blank = try f.open(a, &empty, false);
    defer blank.deinit();
    var probe: Probe = .{};
    const entries = [_]fx.Entry{.{ .id = 5, .fx = fx.TextFx.of(Probe, &probe, "other") }};
    const other: fx.Registry = .{ .entries = &entries };
    var elsewhere = try f.open(a, &other, false);
    defer elsewhere.deinit();
    var reference: ?Quads = null;
    for ([_]*ui.Screen{ &none, &blank, &elsewhere }) |screen| {
        try f.setText(labelOf(screen), "Hello", 1);
        const q = try quadsOf(screen, labelOf(screen));
        if (reference) |r| {
            try equal(r.n, q.n);
            for (r.items(), q.items()) |x, y| try std.testing.expectEqualDeep(x, y);
        } else reference = q;
    }
    try equal(0, none.textFxStats().unknown_runs);
    try equal(1, blank.textFxStats().unknown_runs);
    try equal(1, elsewhere.textFxStats().unknown_runs);
    try equal(0, probe.calls);
}

test "without effect text the display list is identical with an empty, a populated and no registry" {
    var f = try Fixture.init();
    defer f.deinit();
    var set: fxm.text.Set = .{};
    var entries: [4]fx.Entry = undefined;
    const names = [_]ui.rich.Named(u16){ .{ .name = "wave", .value = 1 }, .{ .name = "shake", .value = 2 }, .{ .name = "typewriter", .value = 3 }, .{ .name = "rainbow", .value = 4 } };
    const full: fx.Registry = .{ .entries = try set.bind(&names, &entries) };
    const empty: fx.Registry = .{};
    var none = try f.open(a, null, false);
    defer none.deinit();
    var blank = try f.open(a, &empty, false);
    defer blank.deinit();
    var loaded = try f.open(a, &full, false);
    defer loaded.deinit();
    for (0..3) |frame_no| {
        const base = try none.frame();
        const base_len = base.list.commands.len;
        try expect(base_len > 4);
        const x = try blank.frame();
        try std.testing.expectEqualDeep(base.list.commands, x.list.commands);
        const y = try loaded.frame();
        try std.testing.expectEqualDeep(base.list.commands, y.list.commands);
        const dt: f32 = 0.1 * @as(f32, @floatFromInt(frame_no + 1));
        for ([_]*ui.Screen{ &none, &blank, &loaded }) |screen| _ = screen.step(dt);
    }
    try equal(0, loaded.textFxStats().applied_runs);
}

test "wave moves glyphs at a fixed clock and the clock sets the output" {
    var f = try Fixture.init();
    defer f.deinit();
    var set: fxm.text.Set = .{ .wave = .{ .amplitude = 8, .speed = 1, .period = 1000 } };
    var entries: [4]fx.Entry = undefined;
    const names = [_]ui.rich.Named(u16){.{ .name = "wave", .value = 1 }};
    const reg: fx.Registry = .{ .entries = try set.bind(&names, &entries) };
    var plain_screen = try f.open(a, null, false);
    defer plain_screen.deinit();
    var screen = try f.open(a, &reg, false);
    defer screen.deinit();
    try f.setText(labelOf(&plain_screen), "WAVES", 1);
    try f.setText(labelOf(&screen), "WAVES", 1);
    const plain = try quadsOf(&plain_screen, labelOf(&plain_screen));
    screen.setFxClock(0.25);
    const up = try quadsOf(&screen, labelOf(&screen));
    for (plain.items(), up.items()) |p, q| try std.testing.expectApproxEqAbs(p.dst.y - 8, q.dst.y, 1.01);
    screen.setFxClock(0.75);
    const down = try quadsOf(&screen, labelOf(&screen));
    for (plain.items(), down.items()) |p, q| try std.testing.expectApproxEqAbs(p.dst.y + 8, q.dst.y, 1.01);
    // The same clock gives the same output.
    screen.setFxClock(0.25);
    const again = try quadsOf(&screen, labelOf(&screen));
    for (up.items(), again.items()) |p, q| try std.testing.expectEqualDeep(p, q);
}

test "typewriter reveals by the text's age and then stops costing re-emission" {
    var f = try Fixture.init();
    defer f.deinit();
    var set: fxm.text.Set = .{ .typewriter = .{ .chars_per_second = 10 } };
    var entries: [4]fx.Entry = undefined;
    const names = [_]ui.rich.Named(u16){.{ .name = "typewriter", .value = 1 }};
    const reg: fx.Registry = .{ .entries = try set.bind(&names, &entries) };
    var screen = try f.open(a, &reg, false);
    defer screen.deinit();
    const node = labelOf(&screen);
    try f.setText(node, "ABCDEFGH", 1);
    var q = try quadsOf(&screen, node);
    try equal(8, q.n);
    try equal(0, q.visible());
    _ = screen.step(0.35);
    q = try quadsOf(&screen, node);
    try equal(4, q.visible());
    _ = screen.step(0.2);
    q = try quadsOf(&screen, node);
    try equal(6, q.visible());
    _ = screen.step(5);
    q = try quadsOf(&screen, node);
    try equal(8, q.visible());
    // Finished: a later step leaves the cached list alone.
    _ = screen.step(0.5);
    try expect(!(try screen.frame()).changed);
    // Restarting begins again at the next frame.
    try screen.restartTextFx(node.id);
    q = try quadsOf(&screen, node);
    try equal(0, q.visible());
    // New text restarts too.
    _ = screen.step(1);
    try f.setText(node, "ABCD", 1);
    q = try quadsOf(&screen, node);
    try equal(0, q.visible());
}

test "reduced motion: motion stops and the typewriter shows everything" {
    var f = try Fixture.init();
    defer f.deinit();
    var set: fxm.text.Set = .{ .wave = .{ .amplitude = 8, .speed = 1, .period = 1000 }, .typewriter = .{ .chars_per_second = 10 } };
    var entries: [4]fx.Entry = undefined;
    const names = [_]ui.rich.Named(u16){ .{ .name = "wave", .value = 1 }, .{ .name = "typewriter", .value = 2 } };
    const reg: fx.Registry = .{ .entries = try set.bind(&names, &entries) };
    var plain_screen = try f.open(a, null, false);
    defer plain_screen.deinit();
    var calm = try f.open(a, &reg, true);
    defer calm.deinit();
    var lively = try f.open(a, &reg, false);
    defer lively.deinit();
    for ([_]u16{ 1, 2 }) |id| {
        try f.setText(labelOf(&plain_screen), "WAVES", 0);
        try f.setText(labelOf(&calm), "WAVES", id);
        try f.setText(labelOf(&lively), "WAVES", id);
        const plain = try quadsOf(&plain_screen, labelOf(&plain_screen));
        calm.setFxClock(0.25);
        lively.setFxClock(0.05);
        const still = try quadsOf(&calm, labelOf(&calm));
        for (plain.items(), still.items()) |p, q| try std.testing.expectEqualDeep(p, q);
        const moving = try quadsOf(&lively, labelOf(&lively));
        try expect(id == 1 or moving.visible() < plain.n);
        if (id == 1) try expect(moving.g[0].dst.y != plain.g[0].dst.y);
        // Flipping the switch at runtime takes effect on the next frame.
        lively.setReducedMotion(true);
        const flipped = try quadsOf(&lively, labelOf(&lively));
        for (plain.items(), flipped.items()) |p, q| try std.testing.expectEqualDeep(p, q);
        lively.setReducedMotion(false);
    }
}

test "live effects re-emit without allocating over 64 warm frames" {
    var f = try Fixture.init();
    defer f.deinit();
    var set: fxm.text.Set = .{ .scramble = .{ .chars_per_second = 2 } };
    var entries: [5]fx.Entry = undefined;
    const names = [_]ui.rich.Named(u16){ .{ .name = "wave", .value = 1 }, .{ .name = "shake", .value = 2 }, .{ .name = "typewriter", .value = 3 }, .{ .name = "rainbow", .value = 4 }, .{ .name = "scramble", .value = 5 } };
    const reg: fx.Registry = .{ .entries = try set.bind(&names, &entries) };
    var ui_counts = std.testing.FailingAllocator.init(a, .{});
    var screen = try f.open(ui_counts.allocator(), &reg, false);
    defer screen.deinit();
    const node = labelOf(&screen);
    const cap: ui.rich.Capacity = .{ .text = 64, .runs = 8, .styles = 8, .objects = 0, .links = 0, .slots = 0, .depth = 2 };
    var b = ui.rich.Builder.init(try cap.alloc(f.arena.allocator()));
    for ([_][]const u8{ "wavy ", "shake ", "typed ", "rainbow ", "scrambled" }, 1..) |word, id| {
        try b.push(.{ .fx = @intCast(id) });
        try b.text(word);
        try b.pop();
    }
    try node.setRich(b.result());
    for (0..4) |_| {
        _ = screen.step(1.0 / 60.0);
        _ = try screen.frame();
    }
    const calls = screen.textFxStats().applied_runs;
    try expect(calls >= 5);
    const allocations = ui_counts.allocations;
    const bytes = ui_counts.allocated_bytes;
    var changed: usize = 0;
    for (0..64) |_| {
        _ = screen.step(1.0 / 60.0);
        changed += @intFromBool((try screen.frame()).changed);
    }
    try equal(allocations, ui_counts.allocations);
    try equal(bytes, ui_counts.allocated_bytes);
    try equal(64, changed);
    try expect(screen.textFxStats().applied_runs >= calls + 64 * 5 - 64);
}

fn at(m: ?draw.Affine, x: f32, y: f32) [2]f32 {
    return if (m) |a_| a_.point(x, y) else .{ x, y };
}

/// A text of `id` with underlines, to see rules next to their glyphs.
fn setUnderlined(f: *Fixture, node: ui.NodeHandle, text: []const u8, id: u16) !void {
    var b = ui.rich.Builder.init(f.buffers);
    try b.push(.{ .fx = id, .underline = true });
    try b.text(text);
    try b.pop();
    try node.setRich(b.result());
}

test "a wave keeps each rule on its character and follows codepoints, not quads" {
    var f = try Fixture.init();
    defer f.deinit();
    // Two characters per cycle: a rule keyed by its quad index would sit half a cycle from its glyph.
    var set: fxm.text.Set = .{ .wave = .{ .amplitude = 8, .speed = 1, .period = 2 } };
    var entries: [4]fx.Entry = undefined;
    const names = [_]ui.rich.Named(u16){.{ .name = "wave", .value = 1 }};
    const reg: fx.Registry = .{ .entries = try set.bind(&names, &entries) };
    var plain_screen = try f.open(a, null, false);
    defer plain_screen.deinit();
    var screen = try f.open(a, &reg, false);
    defer screen.deinit();
    try setUnderlined(&f, labelOf(&plain_screen), "WAVES", 1);
    try setUnderlined(&f, labelOf(&screen), "WAVES", 1);
    const plain = try quadsOf(&plain_screen, labelOf(&plain_screen));
    screen.setFxClock(0.2);
    const waved = try quadsOf(&screen, labelOf(&screen));
    try equal(5, plain.n);
    try equal(5, plain.rules);
    try equal(plain.n, waved.n);
    try equal(plain.rules, waved.rules);
    var moved = false;
    for (0..plain.n) |i| {
        const dg = waved.g[i].dst.y - plain.g[i].dst.y;
        const dr = waved.r[i].dst.y - plain.r[i].dst.y;
        try std.testing.expectApproxEqAbs(dg, dr, 1.01);
        moved = moved or @abs(dg) > 2;
    }
    try expect(moved);
    // Neighbouring characters are a half cycle apart.
    try expect(@abs((waved.g[0].dst.y - plain.g[0].dst.y) - (waved.g[1].dst.y - plain.g[1].dst.y)) > 4);
}

test "an underline shakes with its character" {
    var f = try Fixture.init();
    defer f.deinit();
    var set: fxm.text.Set = .{ .shake = .{ .amplitude = 6 } };
    var entries: [4]fx.Entry = undefined;
    const names = [_]ui.rich.Named(u16){.{ .name = "shake", .value = 1 }};
    const reg: fx.Registry = .{ .entries = try set.bind(&names, &entries) };
    var plain_screen = try f.open(a, null, false);
    defer plain_screen.deinit();
    var screen = try f.open(a, &reg, false);
    defer screen.deinit();
    try setUnderlined(&f, labelOf(&plain_screen), "abc", 1);
    try setUnderlined(&f, labelOf(&screen), "abc", 1);
    const plain = try quadsOf(&plain_screen, labelOf(&plain_screen));
    screen.setFxClock(0.4);
    const shaken = try quadsOf(&screen, labelOf(&screen));
    try equal(3, shaken.n);
    try equal(3, shaken.rules);
    var differ = false;
    for (0..3) |i| {
        const gx = shaken.g[i].dst.x - plain.g[i].dst.x;
        const gy = shaken.g[i].dst.y - plain.g[i].dst.y;
        try std.testing.expectApproxEqAbs(gx, shaken.r[i].dst.x - plain.r[i].dst.x, 1.01);
        try std.testing.expectApproxEqAbs(gy, shaken.r[i].dst.y - plain.r[i].dst.y, 1.01);
        differ = differ or @abs(gx) > 0.5 or @abs(gy) > 0.5;
    }
    try expect(differ);
}

test "a text that is hidden, transparent or culled stops re-emitting until it shows again" {
    var f = try Fixture.init();
    defer f.deinit();
    var set: fxm.text.Set = .{};
    var entries: [4]fx.Entry = undefined;
    const names = [_]ui.rich.Named(u16){.{ .name = "shake", .value = 2 }};
    const reg: fx.Registry = .{ .entries = try set.bind(&names, &entries) };
    var screen = try f.open(a, &reg, false);
    defer screen.deinit();
    const node = labelOf(&screen);
    const root = screen.node(screen.runtime.find("").?);
    try f.setText(node, "Shaky", 2);
    _ = try screen.frame();
    try expect(screen.textFxLive());
    for ([_]enum { hidden, transparent, ancestor }{ .hidden, .transparent, .ancestor }) |how| {
        switch (how) {
            .hidden => try node.set(.visible, false),
            .transparent => try node.set(.alpha, 0),
            .ancestor => try root.set(.visible, false),
        }
        _ = try screen.frame();
        _ = screen.step(1.0 / 60.0);
        _ = try screen.frame();
        // Settled: further steps neither mark the tree nor bump its revision, and the host may stop stepping.
        try expect(!screen.textFxLive());
        const revision = screen.runtime.revision;
        for (0..5) |_| {
            _ = screen.step(1.0 / 60.0);
            _ = try screen.frame();
        }
        try equal(revision, screen.runtime.revision);
        // Showing it again re-emits it, live.
        switch (how) {
            .hidden => try node.set(.visible, true),
            .transparent => try node.set(.alpha, 255),
            .ancestor => try root.set(.visible, true),
        }
        const before = try quadsOf(&screen, node);
        try expect(screen.textFxLive());
        _ = screen.step(0.1);
        const after = try quadsOf(&screen, node);
        try equal(before.n, after.n);
        try expect(before.n > 0);
        try expect(!std.meta.eql(before.g[0].dst, after.g[0].dst) or !std.meta.eql(before.g[1].dst, after.g[1].dst));
    }
}

test "the node table is not scanned or marked when no text is live" {
    var f = try Fixture.init();
    defer f.deinit();
    var set: fxm.text.Set = .{ .typewriter = .{ .chars_per_second = 10 } };
    var entries: [4]fx.Entry = undefined;
    const names = [_]ui.rich.Named(u16){.{ .name = "typewriter", .value = 1 }};
    const reg: fx.Registry = .{ .entries = try set.bind(&names, &entries) };
    var screen = try f.open(a, &reg, false);
    defer screen.deinit();
    // The baked rich text has no effect: a registry alone makes nothing live.
    _ = try screen.frame();
    try equal(@as(u32, 0), screen.runtime.fx_live);
    var revision = screen.runtime.revision;
    _ = screen.step(0.1);
    try equal(revision, screen.runtime.revision);
    try f.setText(labelOf(&screen), "ABC", 1);
    _ = try screen.frame();
    try equal(@as(u32, 1), screen.runtime.fx_live);
    _ = screen.step(5);
    _ = try screen.frame();
    _ = screen.step(0.1);
    _ = try screen.frame();
    try equal(@as(u32, 0), screen.runtime.fx_live);
    try expect(!screen.textFxLive());
    revision = screen.runtime.revision;
    _ = screen.step(0.1);
    try equal(revision, screen.runtime.revision);
}

test "an explicit start makes a frame independent of the frames before it" {
    var f = try Fixture.init();
    defer f.deinit();
    var set: fxm.text.Set = .{ .typewriter = .{ .chars_per_second = 10 } };
    var entries: [4]fx.Entry = undefined;
    const names = [_]ui.rich.Named(u16){.{ .name = "typewriter", .value = 1 }};
    const reg: fx.Registry = .{ .entries = try set.bind(&names, &entries) };
    var history = try f.open(a, &reg, false);
    defer history.deinit();
    var fresh = try f.open(a, &reg, false);
    defer fresh.deinit();
    var naive = try f.open(a, &reg, false);
    defer naive.deinit();
    for ([_]*ui.Screen{ &history, &fresh, &naive }) |screen| try f.setText(labelOf(screen), "ABCDEFGH", 1);
    history.setTextFxStart(0);
    fresh.setTextFxStart(0);
    _ = try history.frame();
    history.setFxClock(0.35);
    const a_q = try quadsOf(&history, labelOf(&history));
    fresh.setFxClock(0.35);
    const b_q = try quadsOf(&fresh, labelOf(&fresh));
    naive.setFxClock(0.35);
    const c_q = try quadsOf(&naive, labelOf(&naive));
    try equal(4, a_q.visible());
    try equal(4, b_q.visible());
    for (a_q.items(), b_q.items()) |x, y| try std.testing.expectEqualDeep(x, y);
    // Without it the text starts when it first draws.
    try equal(0, c_q.visible());
    // Rebasing a started text moves its age: 0.25 s of text at 10 characters a second is three glyphs.
    history.setTextFxStart(0.1);
    try equal(3, (try quadsOf(&history, labelOf(&history))).visible());
    history.setTextFxStart(null);
    // A restart begins at the clock whatever was set.
    try history.restartTextFx(labelOf(&history).id);
    try equal(0, (try quadsOf(&history, labelOf(&history))).visible());
}

test "a resize keeps the text's age and a locale change restarts it" {
    var f = try Fixture.init();
    defer f.deinit();
    var set: fxm.text.Set = .{ .typewriter = .{ .chars_per_second = 10 } };
    var entries: [4]fx.Entry = undefined;
    const names = [_]ui.rich.Named(u16){.{ .name = "typewriter", .value = 1 }};
    const reg: fx.Registry = .{ .entries = try set.bind(&names, &entries) };
    var screen = try f.open(a, &reg, false);
    defer screen.deinit();
    const node = labelOf(&screen);
    try f.setText(node, "ABCDEFGH", 1);
    _ = try screen.frame();
    _ = screen.step(0.35);
    try equal(4, (try quadsOf(&screen, node)).visible());
    screen.setZoom(1.25);
    const resized = try quadsOf(&screen, node);
    try equal(8, resized.n);
    try equal(4, resized.visible());
    screen.setLocale("fr", false, null);
    try equal(0, (try quadsOf(&screen, node)).visible());
}

test "after many steps the patched list equals a fresh rebuild at the same clock" {
    var f = try Fixture.init();
    defer f.deinit();
    var set: fxm.text.Set = .{ .typewriter = .{ .chars_per_second = 12, .fade = 2 } };
    var entries: [4]fx.Entry = undefined;
    const names = [_]ui.rich.Named(u16){ .{ .name = "wave", .value = 1 }, .{ .name = "shake", .value = 2 }, .{ .name = "typewriter", .value = 3 }, .{ .name = "rainbow", .value = 4 } };
    const reg: fx.Registry = .{ .entries = try set.bind(&names, &entries) };
    const Setup = enum { plain, paint_transform, dynamic_paint, no_table };
    for ([_]Setup{ .plain, .paint_transform, .dynamic_paint, .no_table }) |setup| {
        var patched = try f.open(a, &reg, false);
        defer patched.deinit();
        var rebuilt = try f.open(a, &reg, false);
        defer rebuilt.deinit();
        const table = setup != .no_table;
        for ([_]*ui.Screen{ &patched, &rebuilt }) |screen| {
            const node = labelOf(screen);
            var b = ui.rich.Builder.init(f.buffers);
            for ([_][]const u8{ "wave ", "shake ", "typed ", "hue" }, 1..) |word, id| {
                try b.push(.{ .fx = @intCast(id), .underline = id == 1 });
                try b.text(word);
                try b.pop();
            }
            try node.setRich(b.result());
            switch (setup) {
                .paint_transform => try node.setPaintTransform(.{ .dx = 5, .dy = 3, .sx = 1.1, .sy = 1.1 }),
                .dynamic_paint => {
                    try node.setDynamicPaint(.{ .transform = true });
                    try node.setPaintTransform(.{ .dx = 2, .dy = -2 });
                },
                else => {},
            }
            screen.setTextFxStart(0);
        }
        _ = try patched.collectPaint(table);
        var patches: u64 = 0;
        for (0..24) |_| {
            _ = patched.step(1.0 / 60.0);
            const frame = try patched.collectPaint(table);
            patches += @intFromBool(frame.patched != null);
        }
        // The steps went through the patch path, not full rebuilds.
        try expect(patches > 0);
        rebuilt.setFxClock(patched.runtime.fx_clock);
        const want = try rebuilt.collectPaint(table);
        const got = try patched.collectPaint(table);
        try std.testing.expectEqualDeep(want.list.commands, got.list.commands);
        try std.testing.expectEqualDeep(want.list.paint_table, got.list.paint_table);
        if (setup == .paint_transform or setup == .dynamic_paint) try expect(got.list.paint_table.len > 1);
    }
}

test "a quad's turn composes with a rotated and with a mirrored node" {
    var f = try Fixture.init();
    defer f.deinit();
    var probe: Probe = .{};
    const entries = [_]fx.Entry{.{ .id = 1, .fx = fx.TextFx.of(Probe, &probe, "probe") }};
    const reg: fx.Registry = .{ .entries = &entries };
    for ([_]enum { rotated, mirrored, both }{ .rotated, .mirrored, .both }) |how| {
        var plain_screen = try f.open(a, null, false);
        defer plain_screen.deinit();
        var screen = try f.open(a, &reg, false);
        defer screen.deinit();
        for ([_]*ui.Screen{ &plain_screen, &screen }) |s| {
            const node = labelOf(s);
            try f.setText(node, "ABCDEF", 1);
            if (how != .mirrored) try node.set(.rotation, 15);
            if (how != .rotated) try node.setPaintTransform(.{ .sx = -1 });
        }
        const plain = try quadsOf(&plain_screen, labelOf(&plain_screen));
        const turned = try quadsOf(&screen, labelOf(&screen));
        const base = plain.g[2];
        const quad = turned.g[2];
        try std.testing.expectEqualDeep(base.dst, quad.dst);
        try expect(quad.affine != null);
        // Turning about the quad's centre leaves the centre where the node put it.
        const cx = base.dst.x + base.dst.w / 2;
        const cy = base.dst.y + base.dst.h / 2;
        const want = at(base.affine, cx, cy);
        const got = at(quad.affine, cx, cy);
        try std.testing.expectApproxEqAbs(want[0], got[0], 0.01);
        try std.testing.expectApproxEqAbs(want[1], got[1], 0.01);
        // The linear part keeps its area (a quarter turn) and differs from the untouched quad's.
        const m = quad.affine.?;
        const area = m.xx * m.yy - m.xy * m.yx;
        const n: draw.Affine = base.affine orelse .{ .xx = 1, .xy = 0, .yx = 0, .yy = 1, .dx = 0, .dy = 0 };
        try std.testing.expectApproxEqAbs(n.xx * n.yy - n.xy * n.yx, area, 0.001);
        try expect(!m.snapped);
        try expect(@abs(m.xx - n.xx) > 0.01 or @abs(m.xy - n.xy) > 0.01);
        // The other quads keep the node's own affine.
        try std.testing.expectEqualDeep(plain.g[4].affine, turned.g[4].affine);
    }
}

test "a typewriter span split into visual runs by a nested span reveals in reading order (Arabic, right to left)" {
    var f = try Fixture.initWith("arabic.ttf", @embedFile("arabic.ttf"));
    defer f.deinit();
    var set: fxm.text.Set = .{ .typewriter = .{ .chars_per_second = 10 } };
    var entries: [4]fx.Entry = undefined;
    const names = [_]ui.rich.Named(u16){.{ .name = "typewriter", .value = 1 }};
    const reg: fx.Registry = .{ .entries = try set.bind(&names, &entries) };
    var screen = try f.open(a, &reg, false);
    defer screen.deinit();
    const node = labelOf(&screen);
    // Six letters of one typewriter span with the middle two under another id (plain): the span is two visual runs.
    var b = ui.rich.Builder.init(f.buffers);
    try b.push(.{ .fx = 1 });
    try b.text("\u{628}\u{628}");
    try b.push(.{ .fx = 2 });
    try b.text("\u{628}\u{628}");
    try b.pop();
    try b.text("\u{628}\u{628}");
    try b.pop();
    try node.setRich(b.result());
    var q = try quadsOf(&screen, node);
    try expect(q.n >= 6);
    // Right to left: the logically first letters are rightmost. Quads of id 2 are always drawn.
    var left: usize = 0;
    var right: usize = 0;
    for (0..q.n) |i| {
        if (q.g[i].dst.x < q.g[left].dst.x) left = i;
        if (q.g[i].dst.x > q.g[right].dst.x) right = i;
    }
    _ = screen.step(0.05);
    q = try quadsOf(&screen, node);
    // Half a character in: the first letter shows, the last letter of the span (leftmost) does not, as one span.
    try expect(q.g[right].tint.a > 0);
    try expect(q.g[left].tint.a == 0);
    _ = screen.step(0.4);
    q = try quadsOf(&screen, node);
    try expect(q.g[right].tint.a > 0);
    try expect(q.g[left].tint.a == 0);
    // Past the span's end everything shows.
    _ = screen.step(5);
    q = try quadsOf(&screen, node);
    try equal(q.n, q.visible());
}

test "scramble draws other glyphs of the span in the slots, centred on them, then settles to the plain text" {
    var f = try Fixture.init();
    defer f.deinit();
    var set: fxm.text.Set = .{ .scramble = .{ .chars_per_second = 4, .jitter = 0 } };
    var entries: [5]fx.Entry = undefined;
    const names = [_]ui.rich.Named(u16){.{ .name = "scramble", .value = 1 }};
    const reg: fx.Registry = .{ .entries = try set.bind(&names, &entries) };
    var plain_screen = try f.open(a, null, false);
    defer plain_screen.deinit();
    var screen = try f.open(a, &reg, false);
    defer screen.deinit();
    try f.setText(labelOf(&plain_screen), "ABCDEF", 1);
    try f.setText(labelOf(&screen), "ABCDEF", 1);
    const plain = try quadsOf(&plain_screen, labelOf(&plain_screen));
    screen.setFxClock(0);
    const mid = try quadsOf(&screen, labelOf(&screen));
    try equal(plain.n, mid.n);
    var swapped: usize = 0;
    for (plain.items(), mid.items()) |p, q| {
        if (std.meta.eql(p.src, q.src)) continue;
        swapped += 1;
        // The glyph drawn in a slot is centred on the slot's ink and sits on the same baseline as the slot's own.
        try std.testing.expectApproxEqAbs(p.dst.x + p.dst.w / 2, q.dst.x + q.dst.w / 2, 1.01);
    }
    try expect(swapped >= 4);
    // The same clock gives the same frame.
    const again = try quadsOf(&screen, labelOf(&screen));
    for (mid.items(), again.items()) |p, q| try std.testing.expectEqualDeep(p, q);
    // Past the last settle time the text is the plain text and stops costing re-emission.
    screen.setFxClock(5);
    const done = try quadsOf(&screen, labelOf(&screen));
    for (plain.items(), done.items()) |p, q| try std.testing.expectEqualDeep(p, q);
    try expect(!screen.textFxLive());
    // Reduced motion shows the plain text from the start.
    var calm = try f.open(a, &reg, true);
    defer calm.deinit();
    try f.setText(labelOf(&calm), "ABCDEF", 1);
    const calm_q = try quadsOf(&calm, labelOf(&calm));
    for (plain.items(), calm_q.items()) |p, q| try std.testing.expectEqualDeep(p, q);
}

/// Writes `from` values an effect must not be trusted with, cycling over its glyph quads: out of range, a rule, itself,
/// then the last glyph quad of the run (on another line when the text wraps) and the first. A rule's own `from` is set too.
const Hostile = struct {
    pub fn apply(_: *Hostile, _: fx.RunCtx, glyphs: []fx.GlyphXform) bool {
        var rule: u32 = 0;
        var first: u32 = 0;
        var last: u32 = 0;
        var seen = false;
        for (glyphs) |g| {
            if (g.kind != .glyph) {
                rule = g.index;
            } else {
                if (!seen) first = g.index;
                seen = true;
                last = g.index;
            }
        }
        var n: usize = 0;
        for (glyphs) |*g| {
            if (g.kind != .glyph) {
                g.from = first;
                continue;
            }
            g.from = switch (n % 5) {
                0 => std.math.maxInt(u32),
                1 => rule,
                2 => g.index,
                3 => last,
                else => first,
            };
            n += 1;
        }
        return false;
    }
};

test "an effect that writes bad sources cannot corrupt the frame: invalid ones draw plain" {
    var f = try Fixture.init();
    defer f.deinit();
    var hostile: Hostile = .{};
    const entries = [_]fx.Entry{.{ .id = 1, .fx = fx.TextFx.of(Hostile, &hostile, "hostile") }};
    const reg: fx.Registry = .{ .entries = &entries };
    var plain_screen = try f.open(a, null, false);
    defer plain_screen.deinit();
    var screen = try f.open(a, &reg, false);
    defer screen.deinit();
    // Underlined, and long enough to wrap onto a second line.
    const text = "ABCDEFGHIJ ABCDEFGHIJ ABCDEFGHIJ";
    try setUnderlined(&f, labelOf(&plain_screen), text, 0);
    try setUnderlined(&f, labelOf(&screen), text, 1);
    const plain = try quadsOf(&plain_screen, labelOf(&plain_screen));
    const bad = try quadsOf(&screen, labelOf(&screen));
    try equal(plain.n, bad.n);
    try equal(plain.rules, bad.rules);
    // Rules never move. A glyph whose source was invalid (the first three of every five) is the plain glyph.
    for (plain.r[0..plain.rules], bad.r[0..bad.rules]) |p, q| try std.testing.expectEqualDeep(p, q);
    var plain_glyphs: usize = 0;
    for (plain.items(), bad.items(), 0..) |p, q, i| {
        if (i % 5 <= 2) {
            try std.testing.expectEqualDeep(p, q);
            plain_glyphs += 1;
        }
    }
    try expect(plain_glyphs >= 15);
}

test "twin: incremental and rebuilt lists agree with a registry, effect text and a stepping clock" {
    var f = try Fixture.init();
    defer f.deinit();
    var set: fxm.text.Set = .{ .typewriter = .{ .chars_per_second = 12, .fade = 2 } };
    var entries: [4]fx.Entry = undefined;
    const names = [_]ui.rich.Named(u16){ .{ .name = "wave", .value = 1 }, .{ .name = "shake", .value = 2 }, .{ .name = "typewriter", .value = 3 }, .{ .name = "rainbow", .value = 4 } };
    const reg: fx.Registry = .{ .entries = try set.bind(&names, &entries) };
    var twin = try ui.twin.Twin.init(a, f.project.model, "Rich", f.engine.apiEngine(), .{ 320, 120 });
    defer twin.deinit();
    twin.incremental.text_fx = &reg;
    var b = ui.rich.Builder.init(f.buffers);
    for ([_][]const u8{ "wave ", "shake ", "typed ", "hue" }, 1..) |word, id| {
        try b.push(.{ .fx = @intCast(id), .underline = id == 1 });
        try b.text(word);
        try b.pop();
    }
    const label = twin.incremental.find("Label").?;
    try twin.incremental.setRich(label, b.result());
    try twin.reference.setRich(label, b.result());
    var prng = std.Random.DefaultPrng.init(11);
    for (0..120) |i| {
        errdefer std.debug.print("fx twin step {d}\n", .{i});
        _ = twin.incremental.stepTransitions(1.0 / 30.0);
        if (i % 7 == 6) try twin.step(prng.random());
        try twin.check();
    }
    // The copies were exercised: effects ran on both trees at a clock past the start.
    try expect(twin.incremental.fx_clock > 3);
    try expect(twin.reference.fx_stats.applied_runs > 0);
}
