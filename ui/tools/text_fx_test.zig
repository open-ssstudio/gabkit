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
        var project = try ui.Project.load(a, @embedFile("rich.uib"));
        errdefer project.deinit();
        const assets: []const shaped.FontAsset = &.{.{ .path = "fixture.ttf", .bytes = @embedFile("testdata/rich/fixture.ttf") }};
        const files: []const shaped.FontFile = &.{.{ .path = "fixture.ttf" }};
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

const max_glyphs = 16;
const Quads = struct {
    n: usize = 0,
    g: [max_glyphs]draw.Glyph = undefined,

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
    for (frame.list.commands[span.begin..span.end]) |c| if (c == .glyph) {
        q.g[q.n] = c.glyph;
        q.n += 1;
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
    var set: fxm.text.Set = .{};
    var entries: [4]fx.Entry = undefined;
    const names = [_]ui.rich.Named(u16){ .{ .name = "wave", .value = 1 }, .{ .name = "shake", .value = 2 }, .{ .name = "typewriter", .value = 3 }, .{ .name = "rainbow", .value = 4 } };
    const reg: fx.Registry = .{ .entries = try set.bind(&names, &entries) };
    var ui_counts = std.testing.FailingAllocator.init(a, .{});
    var screen = try f.open(ui_counts.allocator(), &reg, false);
    defer screen.deinit();
    const node = labelOf(&screen);
    var b = ui.rich.Builder.init(f.buffers);
    for ([_][]const u8{ "wavy ", "shake ", "typed ", "rainbow" }, 1..) |word, id| {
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
    try expect(calls >= 4);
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
    try expect(screen.textFxStats().applied_runs >= calls + 64 * 4 - 64);
}
