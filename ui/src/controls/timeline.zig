//! Timeline controls, the parts of a dock that edits clips like a video editor: `TimeRuler` (seconds across a node,
//! ticks and their labels, marks as flags and the playhead's head), `TrackList` (the names column, one text row per track)
//! and `KeyRows` (one row of bars per track: a block is a bar, a step a short tick, a key a thin line). All three draw with
//! `Tree.setRects` on one node each and move the playhead with `setPositionOffset`, so neither a redraw nor playing runs
//! a layout, and none of them allocates after `init` (the rect buffers are fixed: past them, bars are cut and counted in
//! `cut`).
//!
//! They hold no clip and no selection: the caller owns the model, passes it to `draw`, asks `hit` what is under the
//! pointer and decides what an edit does. `Ruler` maps time to pixels, `snapDelta` snaps a move to marks, the playhead
//! and other bars, `dragBar` moves or trims one bar, and `easeCurve` draws an ease as a small curve (for a picker, or
//! inside a bar). Coordinates are canvas pixels from the top-left of the control's node (`local`).
const std = @import("std");
const ui = @import("gk_ui");
const motion = ui.motion_bind.motion_module;

const Id = ui.host.Id;
const RectFill = ui.draw.RectFill;
const Rect = ui.draw.Rect;
const Color = ui.draw.Color;

/// The named eases of `gk_motion`, which a tween bar draws.
pub const Ease = motion.Ease;

/// Seconds to pixels along a ruler.
pub const Ruler = struct {
    /// Seconds at the left edge.
    start: f32 = 0,
    /// Pixels per second.
    scale: f32 = 200,

    /// The most zoomed-out view `fit` and `zoom` allow, in pixels per second.
    pub const min_scale: f32 = 10;
    /// The most zoomed-in view `fit` and `zoom` allow, in pixels per second.
    pub const max_scale: f32 = 20_000;

    /// The pixel position of time `t`, from the left edge.
    pub fn x(r: Ruler, t: f32) f32 {
        return (t - r.start) * r.scale;
    }

    /// The time at pixel position `px` from the left edge.
    pub fn time(r: Ruler, px: f32) f32 {
        return r.start + px / r.scale;
    }

    /// The tick step in seconds: the first of 1, 2 and 5 times a power of ten that keeps ticks `min_px` apart or more.
    pub fn step(r: Ruler, min_px: f32) f32 {
        for ([_]f32{ 0.001, 0.01, 0.1, 1, 10, 100 }) |decade| {
            for ([_]f32{ 1, 2, 5 }) |k| if (decade * k * r.scale >= min_px) return decade * k;
        }
        return 1000;
    }

    /// Shows `length` seconds across `width` pixels from time 0, with a tenth to spare.
    pub fn fit(r: *Ruler, length: f32, width: f32) void {
        r.start = 0;
        r.scale = std.math.clamp(width / @max(length * 1.1, 0.01), min_scale, max_scale);
    }

    /// Zooms by `factor`, keeping the time under `at_px` where it is. The start never goes below 0.
    pub fn zoom(r: *Ruler, factor: f32, at_px: f32) void {
        const t = r.time(at_px);
        r.scale = std.math.clamp(r.scale * factor, min_scale, max_scale);
        r.start = @max(0, t - at_px / r.scale);
    }

    /// Moves the view by `px` pixels (positive shows later times).
    pub fn pan(r: *Ruler, px: f32) void {
        r.start = @max(0, r.start + px / r.scale);
    }
};

/// What a bar shows.
pub const BarKind = enum {
    /// A tween block with a duration: a bar with its ease drawn inside.
    tween,
    /// A tween with no duration: a short tick at its start.
    step,
    /// A ring, a shake or a wobble added on top.
    oscillation,
    /// Another clip used here: one grouped bar.
    use,
    /// An event key: a thin line.
    key,
};

/// One bar in a row of `KeyRows`: a block, a use or a key of a clip.
pub const Bar = struct {
    /// Seconds from the clip's start.
    start: f32,
    /// Seconds; 0 for a step or a key.
    dur: f32 = 0,
    kind: BarKind = .tween,
    /// The ease drawn inside a tween bar.
    ease: Ease = .linear,
    /// Drawn with an outline.
    selected: bool = false,
    /// The caller's tag for the bar (a block's place in the source).
    tag: u32 = 0,

    /// Seconds from the clip's start to the bar's end.
    pub fn end(b: Bar) f32 {
        return b.start + b.dur;
    }

    /// A bar whose ends can be dragged.
    pub fn trimmable(b: Bar) bool {
        return b.kind == .tween or b.kind == .oscillation;
    }
};

/// One track's row of bars.
pub const Row = struct {
    bars: []const Bar,
    /// Drawn lit.
    selected: bool = false,
};

/// Which part of a bar a pointer is on: its body moves it, its ends trim it.
pub const Part = enum { body, start, end };

/// What a pointer is on: bar `bar` of row `row`, and which part of it.
pub const Hit = struct { row: u32, bar: u32, part: Part };

/// Pixels at each end of a bar that trim it rather than move it.
pub const edge_px: f32 = 5;

/// A bar's new start and duration after `delta` seconds of drag on `part`: the body moves (kept within 0 to `length`),
/// the start trims (the end stays), the end trims (the start stays). A trimmed bar keeps `min_dur`.
pub fn dragBar(part: Part, start: f32, dur: f32, delta: f32, length: f32, min_dur: f32) struct { start: f32, dur: f32 } {
    return switch (part) {
        .body => .{ .start = std.math.clamp(start + delta, 0, @max(0, length - dur)), .dur = dur },
        .start => blk: {
            const end = start + dur;
            const s = std.math.clamp(start + delta, 0, @max(0, end - min_dur));
            break :blk .{ .start = s, .dur = end - s };
        },
        .end => .{ .start = start, .dur = std.math.clamp(dur + delta, min_dur, @max(min_dur, length - start)) },
    };
}

/// The snap of a move: `delta` seconds after snapping, and the time it snapped to (null: no snap).
pub const Snapped = struct { delta: f32, at: ?f32 };

/// Snaps a move of `raw` seconds: the moving `edges` (seconds before the move) are tried against every candidate time and
/// the closest pair within `threshold` seconds wins.
pub fn snapDelta(raw: f32, edges: []const f32, candidates: []const f32, threshold: f32) Snapped {
    var best: Snapped = .{ .delta = raw, .at = null };
    var best_d = threshold;
    for (edges) |e| for (candidates) |c| {
        const d = c - (e + raw);
        if (@abs(d) <= best_d) {
            best_d = @abs(d);
            best = .{ .delta = raw + d, .at = c };
        }
    };
    return best;
}

/// Draws `ease` as dots inside `box` (y down; 0 at the bottom of the box, 1 at its top, with room for an overshoot of
/// a quarter each way). Returns the rects written, at most `out.len`.
pub fn easeCurve(ease: Ease, box: Rect, tint: Color, out: []RectFill) usize {
    if (box.w < 2 or box.h < 2 or out.len < 2) return 0;
    const n: usize = @min(out.len, @as(usize, @intFromFloat(std.math.clamp(box.w / 2, 2, 64))));
    const dot: f32 = 2;
    for (0..n) |i| {
        const u = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n - 1));
        const v = std.math.clamp(motion.evaluate(ease, u), -0.25, 1.25);
        const y = box.y + box.h - (v + 0.25) / 1.5 * box.h;
        out[i] = .{ .rect = .{ .x = box.x + u * (box.w - dot), .y = std.math.clamp(y - dot / 2, box.y, box.y + box.h - dot), .w = dot, .h = dot }, .tint = tint };
    }
    return n;
}

/// The palette the controls draw with.
pub const Colors = struct {
    tick: Color = rgb(0x5A5F6D),
    tick_minor: Color = rgb(0x3B3F4B),
    beyond: Color = .{ .r = 0, .g = 0, .b = 0, .a = 90 },
    mark: Color = rgb(0xE0C47C),
    mark_hot: Color = rgb(0xFFE7A3),
    row: Color = rgb(0x1B1D23),
    row_alt: Color = rgb(0x1F2128),
    row_selected: Color = rgb(0x26344A),
    tween: Color = rgb(0x2F6DB5),
    tween_edge: Color = rgb(0x4F8FDB),
    oscillation: Color = rgb(0x7A4FBF),
    oscillation_edge: Color = rgb(0x9C74DB),
    use: Color = rgb(0x3E8A50),
    use_edge: Color = rgb(0x5DB070),
    key: Color = rgb(0xE0C47C),
    curve: Color = .{ .r = 230, .g = 238, .b = 255, .a = 200 },
    selected: Color = rgb(0xFFB84D),
    snap: Color = rgb(0xFF5F87),
    box: Color = .{ .r = 90, .g = 162, .b = 255, .a = 60 },
    box_edge: Color = rgb(0x5AA2FF),

    fn rgb(hex: u24) Color {
        return .{ .r = @truncate(hex >> 16), .g = @truncate(hex >> 8), .b = @truncate(hex), .a = 255 };
    }
};

fn rectOf(screen: *ui.Screen, id: Id) !Rect {
    return (try screen.read(id)).rect;
}

/// A text node whose text is written only when it changes. Text past `cap` bytes (the storage reserved on the node) is
/// cut on a UTF-8 boundary.
const Text = struct {
    id: Id,
    cap: usize,
    buf: [64]u8 = undefined,
    len: usize = 0,
    shown: bool = true,

    fn init(screen: *ui.Screen, id: Id, cap: usize) !Text {
        std.debug.assert(cap <= 64);
        try screen.node(id).reserveText(cap, null);
        return .{ .id = id, .cap = cap };
    }

    fn put(t: *Text, screen: *ui.Screen, s: []const u8) !void {
        var n = @min(s.len, t.cap);
        while (n < s.len and n > 0 and s[n] & 0xC0 == 0x80) n -= 1;
        const cut = s[0..n];
        if (!t.shown) {
            try screen.node(t.id).set(.visible, true);
            t.shown = true;
        }
        if (std.mem.eql(u8, cut, t.buf[0..t.len])) return;
        @memcpy(t.buf[0..cut.len], cut);
        t.len = cut.len;
        try screen.node(t.id).set(.text, .{ .literal = cut });
    }

    fn hide(t: *Text, screen: *ui.Screen) !void {
        if (!t.shown) return;
        try screen.node(t.id).set(.visible, false);
        t.shown = false;
    }

    fn place(t: *Text, screen: *ui.Screen, x: f32, y: f32) !void {
        try screen.node(t.id).setPositionOffset(.{ x, y });
    }
};

/// The most tick labels and mark flags a `TimeRuler` shows.
pub const max_labels = 32;
/// The width the ruler allows per byte of a label or a flag name when it keeps them apart.
const glyph_w: f32 = 6;
const max_ruler_rects = 512;

/// The time ruler: ticks every `Ruler.step`, a label on each major tick, the time past the clip's end shaded, marks as
/// flags with their names, and the playhead's head (a node of its own). A pointer on the ruler scrubs; `markAt` says
/// whether it is on a flag instead.
pub const TimeRuler = struct {
    screen: *ui.Screen,
    node: Id,
    head: ?Id,
    labels: [max_labels]Text = undefined,
    label_len: usize = 0,
    flags: [max_labels]Text = undefined,
    flag_len: usize = 0,
    ruler: Ruler = .{},
    colors: Colors = .{},
    rects: [max_ruler_rects]RectFill = undefined,
    len: usize = 0,
    /// Flag x positions of the last draw (local pixels) and the marks they show, for `markAt`.
    flag_x: [max_labels]f32 = undefined,
    flag_mark: [max_labels]usize = undefined,
    flag_count: usize = 0,

    /// A named time drawn as a flag: `t` seconds from the clip's start.
    pub const Mark = struct { name: []const u8, t: f32 };

    /// `labels` and `flags` are text nodes inside `node` (placed with position offsets from its top-left); `head` is
    /// moved along it. Reserves text storage for every label.
    pub fn init(screen: *ui.Screen, node: Id, labels: []const Id, flags: []const Id, head: ?Id) !TimeRuler {
        var r: TimeRuler = .{ .screen = screen, .node = node, .head = head };
        r.label_len = @min(labels.len, max_labels);
        for (labels[0..r.label_len], 0..) |id, i| r.labels[i] = try .init(screen, id, 16);
        r.flag_len = @min(flags.len, max_labels);
        for (flags[0..r.flag_len], 0..) |id, i| r.flags[i] = try .init(screen, id, 32);
        return r;
    }

    fn push(r: *TimeRuler, rect: Rect, tint: Color) void {
        if (r.len == r.rects.len) return;
        r.rects[r.len] = .{ .rect = rect, .tint = tint };
        r.len += 1;
    }

    /// Draws the ticks, labels and flags of a clip `length` seconds long. `hot` is the mark to highlight. A tick label that
    /// would run into a mark's flag is left out: the flag wins.
    pub fn draw(r: *TimeRuler, length: f32, marks: []const Mark, hot: ?usize) !void {
        const box = try rectOf(r.screen, r.node);
        r.len = 0;
        const end_x = r.ruler.x(length);
        if (end_x < box.w) r.push(.{ .x = @max(0, end_x), .y = 0, .w = box.w - @max(0, end_x), .h = box.h }, r.colors.beyond);
        // The flags first, so the labels can keep off them. Text widths are estimated (`glyph_w` per byte).
        var flag_end: [max_labels]f32 = undefined;
        r.flag_count = 0;
        for (marks, 0..) |m, i| {
            const px = r.ruler.x(m.t);
            if (px < -4 or px > box.w) continue;
            const tint = if (hot == i) r.colors.mark_hot else r.colors.mark;
            r.push(.{ .x = px, .y = 0, .w = 1, .h = box.h }, tint);
            r.push(.{ .x = px - 3, .y = 0, .w = 7, .h = 6 }, tint);
            if (r.flag_count < r.flag_len) {
                try r.flags[r.flag_count].put(r.screen, m.name);
                try r.flags[r.flag_count].place(r.screen, px + 5, -1);
                r.flag_x[r.flag_count] = px;
                r.flag_mark[r.flag_count] = i;
                flag_end[r.flag_count] = px + 5 + @as(f32, @floatFromInt(@min(m.name.len, r.flags[r.flag_count].cap))) * glyph_w;
                r.flag_count += 1;
            }
        }
        for (r.flags[r.flag_count..r.flag_len]) |*f| try f.hide(r.screen);
        const major = r.ruler.step(70);
        const minor = major / 5;
        const first: i64 = @intFromFloat(@floor(r.ruler.start / minor));
        var used: usize = 0;
        var k: i64 = first;
        while (true) : (k += 1) {
            const t = @as(f32, @floatFromInt(k)) * minor;
            const px = r.ruler.x(t);
            if (px > box.w) break;
            if (px < 0) continue;
            const is_major = @mod(k, 5) == 0;
            const h: f32 = if (is_major) box.h * 0.5 else box.h * 0.25;
            r.push(.{ .x = px, .y = box.h - h, .w = 1, .h = h }, if (is_major) r.colors.tick else r.colors.tick_minor);
            if (is_major and used < r.label_len) {
                var buf: [16]u8 = undefined;
                const text = formatSeconds(&buf, t, major);
                const x0 = px + 3;
                const x1 = x0 + @as(f32, @floatFromInt(text.len)) * glyph_w;
                const clear = for (r.flag_x[0..r.flag_count], flag_end[0..r.flag_count]) |fx, fe| {
                    if (x0 < fe and x1 > fx - 3) break false;
                } else true;
                if (clear) {
                    try r.labels[used].put(r.screen, text);
                    try r.labels[used].place(r.screen, x0, 0);
                    used += 1;
                }
            }
        }
        for (r.labels[used..r.label_len]) |*l| try l.hide(r.screen);
        try r.screen.node(r.node).setRects(r.rects[0..r.len]);
    }

    /// The mark (its place in the list the last `draw` took) whose flag is under local `x`.
    pub fn markAt(r: *const TimeRuler, x: f32) ?usize {
        var best: ?usize = null;
        var best_d: f32 = 5;
        for (r.flag_x[0..r.flag_count], r.flag_mark[0..r.flag_count]) |fx, mark| {
            const d = @abs(fx - x);
            if (d <= best_d) {
                best_d = d;
                best = mark;
            }
        }
        return best;
    }

    /// Moves the head node to time `t` (its own x is its left edge: it is centred on the time).
    pub fn setPlayhead(r: *TimeRuler, t: f32) !void {
        const h = r.head orelse return;
        const w = (try rectOf(r.screen, h)).w;
        try r.screen.node(h).setPositionOffset(.{ r.ruler.x(t) - w / 2, 0 });
    }
};

/// Seconds as a ruler label: as many decimals as the tick step needs.
pub fn formatSeconds(buf: []u8, t: f32, tick: f32) []const u8 {
    const v = if (@abs(t) < 1e-6) 0 else t;
    return (if (tick >= 1)
        std.fmt.bufPrint(buf, "{d:.0}", .{v})
    else if (tick >= 0.1)
        std.fmt.bufPrint(buf, "{d:.1}", .{v})
    else if (tick >= 0.01)
        std.fmt.bufPrint(buf, "{d:.2}", .{v})
    else
        std.fmt.bufPrint(buf, "{d:.3}", .{v})) catch "";
}

/// The most rows a `TrackList` shows at once.
pub const max_rows = 32;

/// The names column: one text node per visible row, the rows striped and the selected ones lit. Rows scroll by whole rows
/// with `KeyRows.first`.
pub const TrackList = struct {
    screen: *ui.Screen,
    node: Id,
    names: [max_rows]Text = undefined,
    len: usize = 0,
    row_h: f32,
    colors: Colors = .{},
    rects: [max_rows]RectFill = undefined,

    /// `names` are text nodes inside `node`, placed with position offsets, one per row that fits.
    pub fn init(screen: *ui.Screen, node: Id, names: []const Id, row_h: f32) !TrackList {
        var l: TrackList = .{ .screen = screen, .node = node, .row_h = row_h };
        l.len = @min(names.len, max_rows);
        for (names[0..l.len], 0..) |id, i| l.names[i] = try .init(screen, id, 64);
        return l;
    }

    /// Shows `labels[first..]` and lights the rows `selected` says.
    pub fn draw(l: *TrackList, labels: []const []const u8, first: usize, selected: []const bool) !void {
        const box = try rectOf(l.screen, l.node);
        var n: usize = 0;
        var i: usize = 0;
        while (i < l.len) : (i += 1) {
            const row = first + i;
            const y = @as(f32, @floatFromInt(i)) * l.row_h;
            if (row >= labels.len or y >= box.h) {
                try l.names[i].hide(l.screen);
                continue;
            }
            const sel = row < selected.len and selected[row];
            l.rects[n] = .{ .rect = .{ .x = 0, .y = y, .w = box.w, .h = l.row_h - 1 }, .tint = if (sel) l.colors.row_selected else if (row % 2 == 0) l.colors.row else l.colors.row_alt };
            n += 1;
            try l.names[i].put(l.screen, labels[row]);
            try l.names[i].place(l.screen, 6, y);
        }
        try l.screen.node(l.node).setRects(l.rects[0..n]);
    }

    /// The row under local `y`, counting from `first`; null below the last.
    pub fn rowAt(l: *const TrackList, y: f32, first: usize, count: usize) ?usize {
        if (y < 0) return null;
        const row = first + @as(usize, @intFromFloat(y / l.row_h));
        return if (row < count) row else null;
    }
};

const max_bar_rects = 4096;

/// The rows of bars: the lanes the blocks of each track lie in, under the same ruler as the `TimeRuler`. A selected bar
/// has an outline; a snap shows as a line; a box selection as a lit rectangle. The playhead is a node of its own
/// (`setPlayhead`), so playing moves one node.
pub const KeyRows = struct {
    screen: *ui.Screen,
    node: Id,
    line: ?Id,
    row_h: f32,
    ruler: Ruler = .{},
    /// The first row shown (rows scroll by whole rows).
    first: usize = 0,
    colors: Colors = .{},
    rects: [max_bar_rects]RectFill = undefined,
    len: usize = 0,
    /// Rects that did not fit at the last draw.
    cut: usize = 0,

    /// Draws into the rects of `node`, with rows `row_h` pixels high. `line` is the playhead's node, if any.
    pub fn init(screen: *ui.Screen, node: Id, line: ?Id, row_h: f32) KeyRows {
        return .{ .screen = screen, .node = node, .line = line, .row_h = row_h };
    }

    fn push(k: *KeyRows, rect: Rect, tint: Color) void {
        if (k.len == k.rects.len) {
            k.cut += 1;
            return;
        }
        k.rects[k.len] = .{ .rect = rect, .tint = tint };
        k.len += 1;
    }

    /// What `draw` shows over the bars.
    pub const Extra = struct {
        /// Times of marks, drawn as faint lines through every row.
        marks: []const f32 = &.{},
        /// The clip's length: the time past it is shaded.
        length: f32 = 0,
        /// A snap to show as a line.
        snap: ?f32 = null,
        /// A box selection in local pixels.
        box: ?Rect = null,
    };

    /// Draws the rows `rows[first..]` that fit.
    pub fn draw(k: *KeyRows, rows: []const Row, extra: Extra) !void {
        const box = try rectOf(k.screen, k.node);
        k.len = 0;
        k.cut = 0;
        var i: usize = k.first;
        while (i < rows.len) : (i += 1) {
            const y = @as(f32, @floatFromInt(i - k.first)) * k.row_h;
            if (y >= box.h) break;
            const row = rows[i];
            k.push(.{ .x = 0, .y = y, .w = box.w, .h = k.row_h - 1 }, if (row.selected) k.colors.row_selected else if (i % 2 == 0) k.colors.row else k.colors.row_alt);
            for (row.bars) |b| k.bar(b, y, box.w);
        }
        const end_x = k.ruler.x(extra.length);
        if (end_x < box.w) k.push(.{ .x = @max(0, end_x), .y = 0, .w = box.w - @max(0, end_x), .h = box.h }, k.colors.beyond);
        for (extra.marks) |m| {
            const px = k.ruler.x(m);
            if (px >= 0 and px <= box.w) k.push(.{ .x = px, .y = 0, .w = 1, .h = box.h }, .{ .r = 224, .g = 196, .b = 124, .a = 70 });
        }
        if (extra.snap) |t| {
            const px = k.ruler.x(t);
            if (px >= 0 and px <= box.w) k.push(.{ .x = px, .y = 0, .w = 1, .h = box.h }, k.colors.snap);
        }
        if (extra.box) |b| {
            k.push(b, k.colors.box);
            k.outline(b, k.colors.box_edge);
        }
        try k.screen.node(k.node).setRects(k.rects[0..k.len]);
    }

    fn outline(k: *KeyRows, r: Rect, tint: Color) void {
        k.push(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, tint);
        k.push(.{ .x = r.x, .y = r.y + r.h - 1, .w = r.w, .h = 1 }, tint);
        k.push(.{ .x = r.x, .y = r.y, .w = 1, .h = r.h }, tint);
        k.push(.{ .x = r.x + r.w - 1, .y = r.y, .w = 1, .h = r.h }, tint);
    }

    /// The rectangle of bar `b` in a row at `y` (local pixels; may lie outside the node).
    pub fn barRect(k: *const KeyRows, b: Bar, y: f32) Rect {
        const x0 = k.ruler.x(b.start);
        return switch (b.kind) {
            .step => .{ .x = x0 - 3, .y = y + 3, .w = 7, .h = k.row_h - 7 },
            .key => .{ .x = x0 - 1, .y = y + 1, .w = 3, .h = k.row_h - 3 },
            else => .{ .x = x0, .y = y + 2, .w = @max(3, b.dur * k.ruler.scale), .h = k.row_h - 5 },
        };
    }

    fn bar(k: *KeyRows, b: Bar, y: f32, width: f32) void {
        const r = k.barRect(b, y);
        if (r.x > width or r.x + r.w < 0) return;
        const fill, const edge = switch (b.kind) {
            .tween, .step => .{ k.colors.tween, k.colors.tween_edge },
            .oscillation => .{ k.colors.oscillation, k.colors.oscillation_edge },
            .use => .{ k.colors.use, k.colors.use_edge },
            .key => .{ k.colors.key, k.colors.key },
        };
        k.push(r, edge);
        if (r.w > 2 and r.h > 2) k.push(.{ .x = r.x + 1, .y = r.y + 1, .w = r.w - 2, .h = r.h - 2 }, fill);
        if (b.kind == .tween and r.w >= 16) {
            const n = easeCurve(b.ease, .{ .x = r.x + 3, .y = r.y + 2, .w = r.w - 6, .h = r.h - 4 }, k.colors.curve, k.rects[k.len..]);
            k.len += n;
        }
        if (b.selected) k.outline(.{ .x = r.x - 1, .y = r.y - 1, .w = r.w + 2, .h = r.h + 2 }, k.colors.selected);
    }

    /// The bar under local (`x`, `y`) of `rows`, and the part of it (the topmost bar wins: the last one of its row).
    pub fn hit(k: *const KeyRows, rows: []const Row, x: f32, y: f32) ?Hit {
        if (y < 0) return null;
        const row = k.first + @as(usize, @intFromFloat(y / k.row_h));
        if (row >= rows.len) return null;
        const top = @as(f32, @floatFromInt(row - k.first)) * k.row_h;
        const bars = rows[row].bars;
        var i = bars.len;
        while (i > 0) {
            i -= 1;
            const b = bars[i];
            const r = k.barRect(b, top);
            const slack: f32 = if (b.trimmable()) 0 else 2;
            if (x < r.x - slack or x > r.x + r.w + slack) continue;
            var part: Part = .body;
            if (b.trimmable() and r.w >= 3 * edge_px) {
                if (x <= r.x + edge_px) part = .start else if (x >= r.x + r.w - edge_px) part = .end;
            }
            return .{ .row = @intCast(row), .bar = @intCast(i), .part = part };
        }
        return null;
    }

    /// The row under local `y`, or null below the last of `count`.
    pub fn rowAt(k: *const KeyRows, y: f32, count: usize) ?usize {
        if (y < 0) return null;
        const row = k.first + @as(usize, @intFromFloat(y / k.row_h));
        return if (row < count) row else null;
    }

    /// Moves the playhead line node to time `t`, hidden when it is off the rows.
    pub fn setPlayhead(k: *KeyRows, t: f32) !void {
        const l = k.line orelse return;
        try k.screen.node(l).setPositionOffset(.{ k.ruler.x(t), 0 });
    }
};
