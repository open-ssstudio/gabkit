//! Text FX hook: the runner, the sanitizer and the registry. The emitter's use of it is tested with a real engine in
//! `tools/text_fx_test.zig`.
const std = @import("std");
const text = @import("gk_ui_text_api");
const fx = @import("text_fx.zig");
const testing = std.testing;

const Counter = struct {
    calls: u32 = 0,
    firsts: [8]u32 = @splat(0),
    lens: [8]usize = @splat(0),
    live: bool = false,

    pub fn apply(c: *Counter, ctx: fx.RunCtx, glyphs: []fx.GlyphXform) bool {
        if (c.calls < c.firsts.len) {
            c.firsts[c.calls] = ctx.first;
            c.lens[c.calls] = glyphs.len;
        }
        c.calls += 1;
        for (glyphs) |*g| g.offset[0] = @floatFromInt(ctx.fx);
        return c.live;
    }
};

fn quads(comptime ids: []const u16) [ids.len]text.RichGlyph {
    var out: [ids.len]text.RichGlyph = undefined;
    for (&out, ids, 0..) |*g, id, i| g.* = .{ .fx = id, .order = @intCast(i) };
    return out;
}

test "one call per contiguous run of equal ids, plain glyphs untouched" {
    var counter: Counter = .{ .live = true };
    const entries = [_]fx.Entry{.{ .id = 1, .fx = fx.TextFx.of(Counter, &counter, "count") }};
    const reg: fx.Registry = .{ .entries = &entries };
    const rich = quads(&.{ 0, 1, 1, 1, 0, 1, 1, 2, 2 });
    var xf: [rich.len]fx.GlyphXform = undefined;
    var stats: fx.Stats = .{};
    const state = fx.applyRuns(&reg, &rich, &xf, .{ .time = 2, .start_time = 0.5, .reduced_motion = false }, &stats);
    try testing.expectEqual(fx.State.live, state);
    try testing.expectEqual(2, counter.calls);
    try testing.expectEqualSlices(u32, &.{ 1, 5 }, counter.firsts[0..2]);
    try testing.expectEqualSlices(usize, &.{ 3, 2 }, counter.lens[0..2]);
    try testing.expectEqual(1, stats.unknown_runs);
    try testing.expectEqual(2, stats.applied_runs);
    for (xf, 0..) |x, i| {
        try testing.expectEqual(i, x.index);
        const moved = i == 1 or i == 2 or i == 3 or i == 5 or i == 6;
        try testing.expectEqual(moved, x.offset[0] == 1);
        if (!moved) try testing.expect(x.isIdentity());
    }
}

test "settled and unknown-only texts report no live effect" {
    var counter: Counter = .{};
    const entries = [_]fx.Entry{.{ .id = 1, .fx = fx.TextFx.of(Counter, &counter, "count") }};
    const reg: fx.Registry = .{ .entries = &entries };
    var stats: fx.Stats = .{};
    const rich = quads(&.{ 1, 1 });
    var xf: [2]fx.GlyphXform = undefined;
    try testing.expectEqual(fx.State.settled, fx.applyRuns(&reg, &rich, &xf, .{ .time = 0, .start_time = 0, .reduced_motion = false }, &stats));
    const unknown = quads(&.{ 9, 9 });
    // Only unknown ids: plain text, not an effect text.
    try testing.expectEqual(fx.State.none, fx.applyRuns(&reg, &unknown, &xf, .{ .time = 0, .start_time = 0, .reduced_motion = false }, &stats));
    try testing.expectEqual(1, stats.unknown_runs);
    try testing.expect(!fx.hasFx(&quads(&.{ 0, 0 })));
    try testing.expect(fx.hasFx(&unknown));
}

test "sanitize replaces non-finite fields and clamps ranges" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    var x: fx.GlyphXform = .{ .offset = .{ nan, 1e9 }, .scale = .{ nan, 1e9 }, .rotation = inf, .color = .{ -1, nan, 2 }, .alpha = nan };
    x = x.sanitized();
    try testing.expectEqual([2]f32{ 0, fx.GlyphXform.max_offset }, x.offset);
    try testing.expectEqual([2]f32{ 1, fx.GlyphXform.max_scale }, x.scale);
    try testing.expectEqual(@as(f32, 0), x.rotation);
    try testing.expectEqual([3]f32{ 0, 1, 1 }, x.color);
    try testing.expectEqual(@as(f32, 1), x.alpha);
    try testing.expect(x.visible);
    try testing.expect(!(fx.GlyphXform{ .scale = .{ 0, 1 } }).sanitized().visible);
    try testing.expect((fx.GlyphXform{}).sanitized().isIdentity());
}

test "bind resolves names through the catalog" {
    var counter: Counter = .{};
    const names = [_]text.rich.Named(u16){ .{ .name = "a", .value = 4 }, .{ .name = "b", .value = 9 } };
    var out: [2]fx.Entry = undefined;
    const bound = try fx.bind(&names, &.{.{ .name = "b", .fx = fx.TextFx.of(Counter, &counter, "b") }}, &out);
    try testing.expectEqual(9, bound[0].id);
    try testing.expectError(error.UnknownName, fx.bind(&names, &.{.{ .name = "c", .fx = bound[0].fx }}, &out));
    try testing.expectEqual(0, (try fx.bindKnown(&names, &.{.{ .name = "c", .fx = bound[0].fx }}, &out)).len);
    var one: [1]fx.Entry = undefined;
    try testing.expectError(error.NoSpace, fx.bind(&names, &.{ .{ .name = "a", .fx = bound[0].fx }, .{ .name = "b", .fx = bound[0].fx } }, &one));
    const reg: fx.Registry = .{ .entries = bound };
    try testing.expect(reg.find(9) != null and reg.find(4) == null);
}
