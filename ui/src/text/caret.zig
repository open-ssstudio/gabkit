//! Caret stops of a laid-out text and the pure queries over them (docs/text.md, "Caret stops").
//! An engine fills a caller buffer with `Stop`s through `Engine.caretStops`; everything here only reads that buffer.

const std = @import("std");
const api = @import("../text_api.zig");

/// One caret position: a grapheme-cluster boundary that is also a shaping-cluster boundary.
/// Coordinates are layout-local canvas pixels before the line's negative inset or the node's alignment shift,
/// like `Glyph.dst` and `LinkCell`.
pub const Stop = struct {
    /// UTF-8 byte offset into `Request.text`, 0 through `text.len`.
    byte: u32,
    line: u32,
    /// Leading edge of the cluster that starts at `byte`; trailing edge of the text at the end of a line.
    x: f32,
    top: f32,
    bottom: f32,
};

/// Greatest index whose stop has `byte` at or before the given offset; 0 when none does.
pub fn indexOfByte(stops: []const Stop, byte: usize) usize {
    var lo: usize = 0;
    var hi: usize = stops.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (stops[mid].byte <= byte) lo = mid + 1 else hi = mid;
    }
    return lo -| 1;
}

/// The stop nearest to a layout-local point. `y` picks the line (clamped to the first and last), `x` the stop.
pub fn indexAt(stops: []const Stop, x: f32, y: f32) usize {
    if (stops.len == 0) return 0;
    var line = stops[stops.len - 1].line;
    for (stops) |stop| {
        if (y < stop.bottom) {
            line = stop.line;
            break;
        }
    }
    var best: usize = 0;
    var distance = std.math.inf(f32);
    for (stops, 0..) |stop, i| {
        if (stop.line != line) continue;
        const d = @abs(stop.x - x);
        if (d < distance) {
            distance = d;
            best = i;
        }
    }
    return best;
}

/// Zero-width rectangle spanning the line at a stop.
pub fn rectAt(stops: []const Stop, index: usize) api.Rect {
    if (stops.len == 0) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    const stop = stops[@min(index, stops.len - 1)];
    return .{ .x = stop.x, .y = stop.top, .w = 0, .h = stop.bottom - stop.top };
}

/// One rectangle per line for the selection `[from, to)` in bytes. A line that continues into the next one ends at its last
/// stop, so hanging whitespace is not highlighted. Empty rectangles are skipped and extra lines beyond `out` are dropped.
/// A selection across a direction change can be visually discontiguous; it is reported as one span per line.
pub fn selectionRects(stops: []const Stop, from: usize, to: usize, out: []api.Rect) usize {
    return selectionRectsFrom(stops, from, to, 0, out, null, "", 0);
}

/// `selectionRects` that skips the lines before `first_line` (so a scrolled view can spend its few highlight bars on the
/// visible lines). When `lines` is given, `lines[k]` is the line of `out[k]`; it must be at least as long as `out`.
/// With the stops' `text`, a line that has no extent but whose hard line break is selected (an empty line) gets a
/// rectangle `blank_width` wide, so a selection across blank lines shows them.
pub fn selectionRectsFrom(stops: []const Stop, from: usize, to: usize, first_line: u32, out: []api.Rect, lines: ?[]u32, text: []const u8, blank_width: f32) usize {
    if (stops.len == 0 or from >= to) return 0;
    var first = indexOfByte(stops, from);
    if (stops[first].byte < from) first += 1;
    if (first >= stops.len) return 0;
    const last = indexOfByte(stops, to);
    if (last <= first) return 0;
    var count: usize = 0;
    var i = first;
    while (i <= last and count < out.len) {
        const line = stops[i].line;
        var j = i;
        while (j < last and stops[j + 1].line == line) j += 1;
        var width = @abs(stops[j].x - stops[i].x);
        const end = stops[j].byte;
        if (width == 0 and blank_width > 0 and end < to and end < text.len and text[end] == '\n') width = blank_width;
        if (width > 0 and line >= first_line) {
            out[count] = .{ .x = @min(stops[i].x, stops[j].x), .y = stops[i].top, .w = width, .h = stops[i].bottom - stops[i].top };
            if (lines) |l| l[count] = line;
            count += 1;
        }
        i = j + 1;
    }
    return count;
}
