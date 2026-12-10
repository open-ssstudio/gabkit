//! gk_ui_fx: the built-in text effects at fixed times, through the public hook only.
const std = @import("std");
const ui = @import("gk_ui");
const d = @import("text_defaults.zig");

const fx = ui.text_fx;
const testing = std.testing;
const near = testing.expectApproxEqAbs;

fn run(comptime n: usize) [n]fx.GlyphXform {
    var out: [n]fx.GlyphXform = undefined;
    for (&out, 0..) |*g, i| g.* = .{ .index = @intCast(i), .order = @intCast(i) };
    return out;
}

fn ctx(time: f64, n: u32) fx.RunCtx {
    return .{ .fx = 1, .time = time, .start_time = 0, .first = 0, .glyph_count = n, .order_end = n, .span_first = 0, .span_end = n, .reduced_motion = false };
}

test "wave lifts each glyph by a sine along the text" {
    var w: d.Wave = .{ .amplitude = 4, .speed = 1, .period = 8 };
    var g = run(5);
    try testing.expect(w.apply(ctx(0.25, 5), &g));
    try near(-4, g[0].offset[1], 1e-4);
    try near(0, g[2].offset[1], 1e-4);
    try near(4, g[4].offset[1], 1e-4);
    try near(0, g[0].offset[0], 0);
    // One full cycle later it is the same.
    var h = run(5);
    _ = w.apply(ctx(1.25, 5), &h);
    for (g, h) |a, b| try near(a.offset[1], b.offset[1], 1e-3);
    // A zero period falls back instead of dividing by zero.
    var bad: d.Wave = .{ .period = 0, .speed = std.math.nan(f32) };
    var k = run(3);
    _ = bad.apply(ctx(3, 3), &k);
    for (k) |x| try testing.expect(std.math.isFinite(x.offset[1]));
}

test "shake is deterministic, bounded, and steps at its rate" {
    var s: d.Shake = .{ .amplitude = 2, .rate = 10 };
    var a = run(6);
    var b = run(6);
    var c = run(6);
    _ = s.apply(ctx(0.51, 6), &a);
    _ = s.apply(ctx(0.59, 6), &b); // the same step of a tenth of a second
    _ = s.apply(ctx(0.61, 6), &c); // the next one
    var moved = false;
    for (a, b, c) |x, y, z| {
        try testing.expectEqual(x.offset, y.offset);
        try testing.expect(@abs(x.offset[0]) <= 2 and @abs(x.offset[1]) <= 2);
        moved = moved or x.offset[0] != z.offset[0];
    }
    try testing.expect(moved);
    try testing.expect(a[0].offset[0] != a[1].offset[0]);
    // A run starting later in the text draws the same offsets for the same glyph indices.
    var tail = [_]fx.GlyphXform{ .{ .index = 4, .order = 4 }, .{ .index = 5, .order = 5 } };
    _ = s.apply(ctx(0.51, 6), &tail);
    try testing.expectEqual(a[4].offset, tail[0].offset);
    try testing.expectEqual(a[5].offset, tail[1].offset);
}

test "typewriter reveals in logical order, with an optional fade" {
    var t: d.Typewriter = .{ .chars_per_second = 10 };
    var g = run(10);
    try testing.expect(t.apply(ctx(0.35, 10), &g));
    var shown: usize = 0;
    for (g) |x| shown += @intFromBool(x.visible);
    try testing.expectEqual(4, shown);
    try testing.expect(g[3].visible and !g[4].visible);
    var all = run(10);
    try testing.expect(!t.apply(ctx(2, 10), &all));
    for (all) |x| try testing.expect(x.visible and x.alpha == 1);
    // Nothing before the text starts, and a delay waits.
    var none = run(10);
    _ = t.apply(ctx(0, 10), &none);
    for (none) |x| try testing.expect(!x.visible);
    var delayed: d.Typewriter = .{ .chars_per_second = 10, .delay = 1 };
    var late = run(10);
    _ = delayed.apply(ctx(1.35, 10), &late);
    try testing.expect(late[3].visible and !late[4].visible);
    // A fade of two characters: the newest glyph is partly visible.
    var soft: d.Typewriter = .{ .chars_per_second = 10, .fade = 2 };
    var f = run(10);
    try testing.expect(soft.apply(ctx(0.35, 10), &f));
    try near(1, f[0].alpha, 1e-6);
    try near(0.25, f[3].alpha, 1e-5);
    try testing.expect(!f[4].visible);
    var done = run(10);
    try testing.expect(!soft.apply(ctx(5, 10), &done));
    // Age counts from the text's own start.
    var started = run(10);
    var late_ctx = ctx(10.35, 10);
    late_ctx.start_time = 10;
    _ = t.apply(late_ctx, &started);
    try testing.expect(started[3].visible and !started[4].visible);
}

test "rainbow cycles the hue of the colour multiply" {
    var r: d.Rainbow = .{ .speed = 1, .spread = 1.0 / 3.0 };
    var g = run(3);
    try testing.expect(r.apply(ctx(0, 3), &g));
    try testing.expectEqual([3]f32{ 1, 0, 0 }, g[0].color);
    try near(0, g[1].color[0], 1e-5);
    try near(1, g[1].color[1], 1e-5);
    try near(1, g[2].color[2], 1e-5);
    // A third of a cycle on, glyph 0 has the colour glyph 1 had.
    var h = run(3);
    _ = r.apply(ctx(1.0 / 3.0, 3), &h);
    for (0..3) |c| try near(g[1].color[c], h[0].color[c], 1e-4);
    var grey: d.Rainbow = .{ .saturation = 0, .value = 0.5 };
    var k = run(2);
    _ = grey.apply(ctx(7, 2), &k);
    try testing.expectEqual([3]f32{ 0.5, 0.5, 0.5 }, k[1].color);
}

test "reduced motion: wave and shake stand still, typewriter shows everything, rainbow freezes" {
    var reduced = ctx(0.35, 6);
    reduced.reduced_motion = true;
    var wave: d.Wave = .{};
    var shake: d.Shake = .{};
    var type_: d.Typewriter = .{};
    var rainbow: d.Rainbow = .{ .speed = 3 };
    var w = run(6);
    var s = run(6);
    var t = run(6);
    var r = run(6);
    try testing.expect(!wave.apply(reduced, &w));
    try testing.expect(!shake.apply(reduced, &s));
    try testing.expect(!type_.apply(reduced, &t));
    try testing.expect(!rainbow.apply(reduced, &r));
    for (w, s, t) |a, b, c| try testing.expect(a.isIdentity() and b.isIdentity() and c.isIdentity());
    var later = run(6);
    var reduced_later = reduced;
    reduced_later.time = 9.1;
    _ = rainbow.apply(reduced_later, &later);
    for (r, later) |a, b| try testing.expectEqual(a.color, b.color);
}

test "the set binds the built-ins a catalog declares" {
    var set: d.Set = .{};
    const names = [_]ui.rich.Named(u16){ .{ .name = "shake", .value = 3 }, .{ .name = "custom", .value = 4 }, .{ .name = "wave", .value = 7 } };
    var out: [4]fx.Entry = undefined;
    const entries = try set.bind(&names, &out);
    try testing.expectEqual(2, entries.len);
    const reg: fx.Registry = .{ .entries = entries };
    try testing.expectEqualStrings("wave", reg.find(7).?.tag);
    try testing.expectEqualStrings("shake", reg.find(3).?.tag);
    try testing.expect(reg.find(4) == null);
    // The registry entry's owner is the parameter struct, so it is retuned in place.
    set.wave.amplitude = 9;
    var g = run(1);
    _ = reg.find(7).?.vtable.apply(reg.find(7).?.owner, ctx(0.2, 1), &g);
    try testing.expect(@abs(g[0].offset[1]) > 4);
}

/// Four quads of two characters: a base and its combining mark or underline share an order but not an index.
fn marked() [4]fx.GlyphXform {
    return .{
        .{ .index = 0, .order = 3 },
        .{ .index = 1, .order = 3 },
        .{ .index = 2, .order = 4 },
        .{ .index = 3, .order = 4 },
    };
}

test "wave, shake and rainbow treat the quads of one character alike" {
    var wave: d.Wave = .{ .amplitude = 4, .speed = 1, .period = 8 };
    var shake: d.Shake = .{};
    var rainbow: d.Rainbow = .{};
    var w = marked();
    var s = marked();
    var r = marked();
    _ = wave.apply(ctx(0.3, 4), &w);
    _ = shake.apply(ctx(0.3, 4), &s);
    _ = rainbow.apply(ctx(0.3, 4), &r);
    inline for (.{ w, s, r }) |set| {
        try testing.expectEqual(set[0].offset, set[1].offset);
        try testing.expectEqual(set[2].offset, set[3].offset);
        try testing.expectEqual(set[0].color, set[1].color);
    }
    try testing.expect(w[0].offset[1] != w[2].offset[1]);
    try testing.expect(s[0].offset[0] != s[2].offset[0]);
    // The wavelength is in characters: a mark does not advance the phase.
    var plain = [_]fx.GlyphXform{ .{ .index = 3, .order = 3 }, .{ .index = 4, .order = 4 } };
    _ = wave.apply(ctx(0.3, 4), &plain);
    try testing.expectEqual(plain[0].offset, w[0].offset);
    try testing.expectEqual(plain[1].offset, w[2].offset);
}

test "typewriter runs on its own span of the text" {
    var t: d.Typewriter = .{ .chars_per_second = 10 };
    // "Reward: " is eight plain characters, then a three-character span.
    var span = [_]fx.GlyphXform{ .{ .index = 8, .order = 8 }, .{ .index = 9, .order = 9 }, .{ .index = 10, .order = 10 } };
    var c = ctx(0.05, 11);
    c.first = 8;
    c.span_first = 8;
    c.span_end = 11;
    try testing.expect(t.apply(c, &span));
    try testing.expect(span[0].visible and !span[1].visible and !span[2].visible);
    var done = [_]fx.GlyphXform{ .{ .index = 8, .order = 8 }, .{ .index = 9, .order = 9 }, .{ .index = 10, .order = 10 } };
    c.time = 0.5;
    try testing.expect(!t.apply(c, &done));
    for (done) |x| try testing.expect(x.visible);
    // Right-to-left: visual order runs backwards, the reveal follows the logical order.
    var rtl = [_]fx.GlyphXform{ .{ .index = 0, .order = 2 }, .{ .index = 1, .order = 1 }, .{ .index = 2, .order = 0 } };
    _ = t.apply(ctx(0.05, 3), &rtl);
    try testing.expect(!rtl[0].visible and !rtl[1].visible and rtl[2].visible);
}

test "scramble flickers glyphs into the span's own glyphs and settles left to right" {
    var s: d.Scramble = .{ .chars_per_second = 10, .jitter = 0 };
    var g = run(6);
    try testing.expect(s.apply(ctx(0.25, 6), &g));
    // Glyphs 0 and 1 settled at 0.0 and 0.1... and 0.2: three are done, three still draw another glyph of the run.
    for (g, 0..) |x, i| {
        if (i < 3) {
            try testing.expectEqual(null, x.from);
        } else {
            try testing.expect(x.from != null and x.from.? < 6 and x.from.? != i);
        }
    }
    // The same clock gives the same frame, and a later step of the quantized time changes it.
    var again = run(6);
    _ = s.apply(ctx(0.25, 6), &again);
    for (g, again) |a, b| try testing.expectEqual(a.from, b.from);
    var later = run(6);
    _ = s.apply(ctx(0.30, 6), &later);
    var changed = false;
    for (g[3..], later[3..]) |a, b| changed = changed or a.from != b.from;
    try testing.expect(changed);
    // Seeds differ, and everything settles.
    var other: d.Scramble = .{ .chars_per_second = 10, .jitter = 0, .seed = 9 };
    var o = run(6);
    _ = other.apply(ctx(0.25, 6), &o);
    var differs = false;
    for (g[3..], o[3..]) |a, b| differs = differs or a.from != b.from;
    try testing.expect(differs);
    var done = run(6);
    try testing.expect(!s.apply(ctx(1, 6), &done));
    for (done) |x| try testing.expect(x.isIdentity());
}

test "scramble leaves rules and icons alone and never borrows them" {
    var s: d.Scramble = .{ .chars_per_second = 1, .jitter = 0, .delay = 1 };
    var g = [_]fx.GlyphXform{
        .{ .index = 0, .order = 0 },
        .{ .index = 1, .order = 0, .kind = .underline },
        .{ .index = 2, .order = 1 },
        .{ .index = 3, .order = 1, .kind = .underline },
    };
    _ = s.apply(ctx(0, 4), &g);
    try testing.expectEqual(null, g[1].from);
    try testing.expectEqual(null, g[3].from);
    // The only glyph to borrow is the other one; a try that lands on a rule borrows nothing.
    try testing.expect(g[0].from == null or g[0].from.? == 2);
    try testing.expect(g[2].from == null or g[2].from.? == 0);
    try testing.expect(g[0].from != null or g[2].from != null);
}

test "scramble shows the final text for right-to-left runs, clusters and reduced motion" {
    var s: d.Scramble = .{};
    var rtl = [_]fx.GlyphXform{ .{ .index = 0, .order = 2 }, .{ .index = 1, .order = 1 }, .{ .index = 2, .order = 0 } };
    try testing.expect(!s.apply(ctx(0, 3), &rtl));
    var cluster = marked();
    cluster[1].kind = .glyph;
    try testing.expect(!s.apply(ctx(0, 4), &cluster));
    for (rtl) |x| try testing.expect(x.isIdentity());
    for (cluster) |x| try testing.expect(x.isIdentity());
    var reduced = ctx(0, 5);
    reduced.reduced_motion = true;
    var g = run(5);
    try testing.expect(!s.apply(reduced, &g));
    for (g) |x| try testing.expect(x.isIdentity());
    // A span of one has nothing to borrow.
    var one = run(1);
    try testing.expect(!s.apply(ctx(0, 1), &one));
}

test "scramble runs on its own span and tolerates bad parameters" {
    var s: d.Scramble = .{ .chars_per_second = std.math.nan(f32), .jitter = -1, .rate = 0, .delay = std.math.inf(f32) };
    var span = [_]fx.GlyphXform{ .{ .index = 8, .order = 8 }, .{ .index = 9, .order = 9 }, .{ .index = 10, .order = 10 } };
    var c = ctx(0.1, 11);
    c.first = 8;
    c.span_first = 8;
    c.span_end = 11;
    _ = s.apply(c, &span);
    for (span) |x| if (x.from) |f| try testing.expect(f >= 8 and f <= 10);
}
