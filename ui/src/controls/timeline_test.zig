//! The timeline controls' geometry (timeline.zig): the ruler, bar drags and trims, snapping, hit parts, ease curves.
const std = @import("std");
const tl = @import("timeline.zig");
const testing = std.testing;

test "ruler: time and pixels, tick steps, fit, zoom about the pointer, pan" {
    var r: tl.Ruler = .{ .start = 1, .scale = 100 };
    try testing.expectEqual(@as(f32, 50), r.x(1.5));
    try testing.expectEqual(@as(f32, 1.5), r.time(50));
    try testing.expectEqual(@as(f32, 0.5), r.step(40));
    try testing.expectEqual(@as(f32, 1), r.step(70));
    r.scale = 1000;
    try testing.expectEqual(@as(f32, 0.1), r.step(70));
    r.fit(2, 440);
    try testing.expectEqual(@as(f32, 0), r.start);
    try testing.expectApproxEqAbs(@as(f32, 200), r.scale, 1e-3);
    const under = r.time(100);
    r.zoom(2, 100);
    try testing.expectApproxEqAbs(under, r.time(100), 1e-5);
    r.zoom(1e9, 0);
    try testing.expectEqual(tl.Ruler.max_scale, r.scale);
    r.pan(-1e6);
    try testing.expectEqual(@as(f32, 0), r.start);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("1.5", tl.formatSeconds(&buf, 1.5, 0.5));
    try testing.expectEqualStrings("2", tl.formatSeconds(&buf, 2, 1));
    try testing.expectEqualStrings("0.25", tl.formatSeconds(&buf, 0.25, 0.05));
}

test "dragBar: a body moves inside the clip, a start trim keeps the end, an end trim keeps the start" {
    var m = tl.dragBar(.body, 0.5, 0.3, 0.2, 2, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.7), m.start, 1e-6);
    try testing.expectEqual(@as(f32, 0.3), m.dur);
    m = tl.dragBar(.body, 0.5, 0.3, 5, 2, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 1.7), m.start, 1e-6);
    m = tl.dragBar(.body, 0.5, 0.3, -5, 2, 0.01);
    try testing.expectEqual(@as(f32, 0), m.start);
    m = tl.dragBar(.start, 0.5, 0.3, 0.1, 2, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.6), m.start, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.2), m.dur, 1e-6);
    m = tl.dragBar(.start, 0.5, 0.3, 1, 2, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.79), m.start, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.01), m.dur, 1e-6);
    m = tl.dragBar(.end, 0.5, 0.3, 0.4, 2, 0.01);
    try testing.expectEqual(@as(f32, 0.5), m.start);
    try testing.expectApproxEqAbs(@as(f32, 0.7), m.dur, 1e-6);
    m = tl.dragBar(.end, 0.5, 0.3, 9, 2, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 1.5), m.dur, 1e-6);
    m = tl.dragBar(.end, 0.5, 0.3, -9, 2, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0.01), m.dur, 1e-6);
}

test "snapDelta: the closest edge and candidate within the threshold win" {
    // A bar from 0.5 to 0.8 moved by 0.18: its end (0.98) is 0.02 from the mark at 1, its start (0.68) 0.07 from 0.75.
    const s = tl.snapDelta(0.18, &.{ 0.5, 0.8 }, &.{ 0.75, 1.0 }, 0.05);
    try testing.expectApproxEqAbs(@as(f32, 0.2), s.delta, 1e-6);
    try testing.expectEqual(@as(?f32, 1.0), s.at);
    const none = tl.snapDelta(0.1, &.{0.5}, &.{ 0.0, 1.0 }, 0.05);
    try testing.expectEqual(@as(f32, 0.1), none.delta);
    try testing.expect(none.at == null);
}

test "key rows: a press finds the topmost bar and the part, in the scrolled rows" {
    var k = tl.KeyRows.init(undefined, 0, null, 18);
    k.ruler = .{ .start = 0, .scale = 100 };
    const row0 = [_]tl.Bar{ .{ .start = 0, .dur = 1 }, .{ .start = 0.5, .dur = 0.5, .kind = .oscillation } };
    const row1 = [_]tl.Bar{ .{ .start = 0.2, .kind = .step }, .{ .start = 1, .kind = .key } };
    const rows = [_]tl.Row{ .{ .bars = &row0 }, .{ .bars = &row1 } };
    // The oscillation drawn last is on top where they overlap.
    try testing.expectEqual(tl.Hit{ .row = 0, .bar = 1, .part = .body }, k.hit(&rows, 75, 9).?);
    try testing.expectEqual(tl.Hit{ .row = 0, .bar = 0, .part = .start }, k.hit(&rows, 2, 9).?);
    try testing.expectEqual(tl.Hit{ .row = 0, .bar = 1, .part = .end }, k.hit(&rows, 98, 9).?);
    try testing.expectEqual(tl.Hit{ .row = 0, .bar = 0, .part = .body }, k.hit(&rows, 30, 9).?);
    // Steps and keys are moved, never trimmed, and have a little slack.
    try testing.expectEqual(tl.Hit{ .row = 1, .bar = 0, .part = .body }, k.hit(&rows, 22, 27).?);
    try testing.expectEqual(tl.Hit{ .row = 1, .bar = 1, .part = .body }, k.hit(&rows, 102, 27).?);
    try testing.expect(k.hit(&rows, 60, 27) == null);
    try testing.expect(k.hit(&rows, 30, 40) == null);
    k.first = 1;
    try testing.expectEqual(tl.Hit{ .row = 1, .bar = 0, .part = .body }, k.hit(&rows, 20, 9).?);
    try testing.expectEqual(@as(?usize, 1), k.rowAt(5, rows.len));
    try testing.expectEqual(@as(?usize, null), k.rowAt(20, rows.len));
}

test "easeCurve: dots inside the box, rising for an ease in and overshooting for a back ease" {
    var out: [64]@import("gk_ui").draw.RectFill = undefined;
    const box: @import("gk_ui").draw.Rect = .{ .x = 10, .y = 20, .w = 60, .h = 30 };
    const n = tl.easeCurve(.in_quad, box, .white, &out);
    try testing.expectEqual(@as(usize, 30), n);
    for (out[0..n]) |d| {
        try testing.expect(d.rect.x >= box.x and d.rect.x + d.rect.w <= box.x + box.w + 0.001);
        try testing.expect(d.rect.y >= box.y and d.rect.y + d.rect.h <= box.y + box.h + 0.001);
    }
    // y grows downwards: the start is low, the end high.
    try testing.expect(out[0].rect.y > out[n - 1].rect.y);
    const m = tl.easeCurve(.out_back, box, .white, &out);
    var top: f32 = box.y + box.h;
    for (out[0..m]) |d| top = @min(top, d.rect.y);
    try testing.expect(top < out[m - 1].rect.y);
    try testing.expectEqual(@as(usize, 0), tl.easeCurve(.linear, .{ .x = 0, .y = 0, .w = 1, .h = 10 }, .white, &out));
    // One dot is no curve.
    try testing.expectEqual(@as(usize, 0), tl.easeCurve(.linear, box, .white, out[0..1]));
}
