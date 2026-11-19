//! Per-node text measurement cache (`layout.measureText`). Laying out and emitting a text measure it up to three ways
//! (unbounded for an intrinsic width, against `MaxWidth` for a children-relative height, against the node width when
//! drawn), and Gum's wrap decodes, splits and measures the string each time. The cache keeps, per node:
//!
//! * the key: a copy of the text bytes (compared by value, so a same-length write into `Node.text_buf` or a direct
//!   write to `Node.p` is still seen) and the properties that pick the font or scale the result;
//! * the regular font those properties resolve to, and the decoded code points;
//! * the wrap result for the last `ways` effective wrap widths (`ceil(width / FontScale)`), in owned buffers.
//!
//! Buffers grow by doubling in the tree's arena and are reused while they fit, as `Node.text_buf` is, so a label
//! rewritten every frame stops allocating once warm.

const std = @import("std");
const Allocator = std.mem.Allocator;
const data = @import("data.zig");
const font = @import("font.zig");

pub const ways = 3;

/// The text properties a measurement depends on. Font strings are interned by the tree, but compared by value.
pub const Key = struct {
    font: []const u8 = "",
    font_size: f32 = 0,
    bold: bool = false,
    italic: bool = false,
    outline: i32 = 0,
    use_custom: bool = false,
    custom_font: []const u8 = "",
    smooth: bool = true,
    font_scale: f32 = 0,
    line_mult: f32 = 0,
    max_lines: ?i32 = null,

    pub fn eql(a: *const Key, b: *const Key) bool {
        return std.mem.eql(u8, a.font, b.font) and a.font_size == b.font_size and a.bold == b.bold and
            a.italic == b.italic and a.outline == b.outline and a.use_custom == b.use_custom and
            std.mem.eql(u8, a.custom_font, b.custom_font) and a.smooth == b.smooth and a.font_scale == b.font_scale and
            a.line_mult == b.line_mult and std.meta.eql(a.max_lines, b.max_lines);
    }
};

pub const Entry = struct {
    used: bool = false,
    /// Effective integer wrap width, null for unconstrained.
    ww: ?i32 = null,
    wrapped: font.Wrapped = .{ .lines = &.{}, .widths = &.{}, .required_width = 0, .required_height = 0 },
    w: f32 = 0,
    h: f32 = 0,
    // owned storage `wrapped` points into
    cps: []u32 = &.{},
    lines: [][]const u32 = &.{},
    widths: []i32 = &.{},
};

pub const TextCache = struct {
    valid: bool = false,
    key: Key = .{},
    text: []u8 = &.{},
    text_len: usize = 0,
    cps: []u32 = &.{},
    cps_len: usize = 0,
    font: ?*const data.Font = null,
    entries: [ways]Entry = @splat(.{}),
    /// Entry the next miss replaces (round robin).
    next: u8 = 0,
    /// Measurements served and computed, for tests and benchmarks.
    hits: u32 = 0,
    misses: u32 = 0,

    /// True when the cache was filled from `text` and `key`.
    pub fn matches(c: *const TextCache, text: []const u8, key: *const Key) bool {
        return c.valid and c.key.eql(key) and std.mem.eql(u8, c.text[0..c.text_len], text);
    }

    /// Refills the key, the font and the code points; forgets every wrap result.
    pub fn reset(c: *TextCache, a: Allocator, text: []const u8, key: Key, f: *const data.Font) Allocator.Error!void {
        c.valid = false;
        try grow(u8, a, &c.text, text.len);
        try grow(u32, a, &c.cps, text.len);
        @memcpy(c.text[0..text.len], text);
        c.text_len = text.len;
        c.cps_len = font.decodeInto(c.cps, text);
        c.key = key;
        c.font = f;
        for (&c.entries) |*e| e.used = false;
        c.next = 0;
        c.valid = true;
    }

    pub fn codepoints(c: *const TextCache) []const u32 {
        return c.cps[0..c.cps_len];
    }

    pub fn find(c: *TextCache, ww: ?i32) ?*const Entry {
        for (&c.entries) |*e| if (e.used and std.meta.eql(e.ww, ww)) {
            c.hits +%= 1;
            return e;
        };
        return null;
    }

    /// Stores `lines` (wrapped from `codepoints()` at `ww`, possibly in scratch memory) as an owned entry.
    pub fn store(c: *TextCache, a: Allocator, ww: ?i32, lines: []const []const u32, scale: f32, line_mult: f32) Allocator.Error!*const Entry {
        c.misses +%= 1;
        const e = &c.entries[c.next];
        c.next = @intCast((c.next + 1) % ways);
        e.used = false;
        var total: usize = 0;
        for (lines) |l| total += l.len;
        try grow(u32, a, &e.cps, total);
        try grow([]const u32, a, &e.lines, lines.len);
        try grow(i32, a, &e.widths, lines.len);
        var at: usize = 0;
        for (lines, 0..) |l, i| {
            @memcpy(e.cps[at .. at + l.len], l);
            e.lines[i] = e.cps[at .. at + l.len];
            at += l.len;
        }
        const f = c.font.?;
        const req = font.requiredSizeInto(f, e.lines[0..lines.len], e.widths[0..lines.len]);
        const pre_h: i32 = data.sat(i32, @as(f32, @floatFromInt(req.required_height)) * line_mult + 0.5, 1e7);
        e.* = .{
            .used = true,
            .ww = ww,
            .wrapped = req,
            .w = @as(f32, @floatFromInt(req.required_width)) * scale,
            .h = @as(f32, @floatFromInt(pre_h)) * scale,
            .cps = e.cps,
            .lines = e.lines,
            .widths = e.widths,
        };
        return e;
    }
};

/// Grows `buf` to hold `n` items (doubling, at least 16), keeping it when it fits. Contents are not kept.
fn grow(comptime T: type, a: Allocator, buf: *[]T, n: usize) Allocator.Error!void {
    if (n <= buf.len) return;
    buf.* = try a.alloc(T, @max(n, 2 * buf.len, 16));
}
