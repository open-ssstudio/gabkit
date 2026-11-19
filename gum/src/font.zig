//! BMFont (text format) parsing and Gum's text measuring and word wrapping, ported from Gum's `BitmapFont.cs`
//! (`MeasureString`, `GetRequiredWidthAndHeight`) and `IWrappedText.UpdateLines`. Text is handled as Unicode code
//! points (`[]const u32`); Gum works on UTF-16 units, which is the same for the BMP.
//!
//! Kerning pairs in the .fnt are ignored, exactly as Gum ignores them when measuring and drawing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const data = @import("data.zig");

pub const Parsed = struct {
    font: data.Font,
    /// `file=` of each `page` line, relative to the .fnt; `font.pages` is left for the caller to fill.
    page_files: []const []const u8,
};

pub const ParseError = error{ BadFont, OutOfMemory };

const Tokens = struct {
    line: []const u8,
    pos: usize = 0,

    /// Next `key=value` pair (value unquoted) or a bare word as key with an empty value.
    fn next(t: *Tokens) ?struct { key: []const u8, value: []const u8 } {
        while (t.pos < t.line.len and std.ascii.isWhitespace(t.line[t.pos])) t.pos += 1;
        if (t.pos >= t.line.len) return null;
        const start = t.pos;
        while (t.pos < t.line.len and t.line[t.pos] != '=' and !std.ascii.isWhitespace(t.line[t.pos])) t.pos += 1;
        const key = t.line[start..t.pos];
        if (t.pos >= t.line.len or t.line[t.pos] != '=') return .{ .key = key, .value = "" };
        t.pos += 1;
        if (t.pos < t.line.len and t.line[t.pos] == '"') {
            t.pos += 1;
            const vs = t.pos;
            while (t.pos < t.line.len and t.line[t.pos] != '"') t.pos += 1;
            const v = t.line[vs..t.pos];
            if (t.pos < t.line.len) t.pos += 1;
            return .{ .key = key, .value = v };
        }
        const vs = t.pos;
        while (t.pos < t.line.len and !std.ascii.isWhitespace(t.line[t.pos])) t.pos += 1;
        return .{ .key = key, .value = t.line[vs..t.pos] };
    }
};

fn num(comptime T: type, s: []const u8) ParseError!T {
    return std.fmt.parseInt(T, s, 10) catch error.BadFont;
}

pub fn parse(arena: Allocator, name: []const u8, bytes: []const u8) ParseError!Parsed {
    var font: data.Font = .{ .name = name, .line_height = 0, .base = 0, .outline = 0, .pages = &.{}, .chars = &.{} };
    var chars: std.ArrayList(data.Char) = .empty;
    var pages: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var have_common = false;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        var t: Tokens = .{ .line = line };
        const tag = t.next().?.key;
        if (std.mem.eql(u8, tag, "info")) {
            while (t.next()) |kv| if (std.mem.eql(u8, kv.key, "outline")) {
                font.outline = try num(i32, kv.value);
            };
        } else if (std.mem.eql(u8, tag, "common")) {
            have_common = true;
            while (t.next()) |kv| {
                if (std.mem.eql(u8, kv.key, "lineHeight")) font.line_height = try num(i32, kv.value);
                if (std.mem.eql(u8, kv.key, "base")) font.base = try num(i32, kv.value);
            }
        } else if (std.mem.eql(u8, tag, "page")) {
            var id: usize = 0;
            var file: []const u8 = "";
            while (t.next()) |kv| {
                if (std.mem.eql(u8, kv.key, "id")) id = try num(usize, kv.value);
                if (std.mem.eql(u8, kv.key, "file")) file = kv.value;
            }
            if (id != pages.items.len) return error.BadFont;
            try pages.append(arena, try arena.dupe(u8, file));
        } else if (std.mem.eql(u8, tag, "char")) {
            var c: data.Char = .{ .id = 0, .x = 0, .y = 0, .w = 0, .h = 0, .xoffset = 0, .yoffset = 0, .xadvance = 0, .page = 0 };
            while (t.next()) |kv| {
                const k = kv.key;
                if (std.mem.eql(u8, k, "id")) c.id = try num(u32, kv.value);
                if (std.mem.eql(u8, k, "x")) c.x = try num(u16, kv.value);
                if (std.mem.eql(u8, k, "y")) c.y = try num(u16, kv.value);
                if (std.mem.eql(u8, k, "width")) c.w = try num(u16, kv.value);
                if (std.mem.eql(u8, k, "height")) c.h = try num(u16, kv.value);
                if (std.mem.eql(u8, k, "xoffset")) c.xoffset = try num(i16, kv.value);
                if (std.mem.eql(u8, k, "yoffset")) c.yoffset = try num(i16, kv.value);
                if (std.mem.eql(u8, k, "xadvance")) c.xadvance = try num(i16, kv.value);
                if (std.mem.eql(u8, k, "page")) c.page = try num(u8, kv.value);
            }
            try chars.append(arena, c);
        }
    }
    if (!have_common or pages.items.len == 0 or font.line_height <= 0) return error.BadFont;
    std.mem.sort(data.Char, chars.items, {}, struct {
        fn lt(_: void, a: data.Char, b: data.Char) bool {
            return a.id < b.id;
        }
    }.lt);
    for (chars.items) |c| if (c.page >= pages.items.len) return error.BadFont;
    font.chars = chars.items;
    return .{ .font = font, .page_files = pages.items };
}

/// Glyph lookup with Gum's fallback: a missing code point draws and advances as the space glyph; a font without a
/// space gets an empty glyph advancing a third of the line height.
pub fn glyph(f: *const data.Font, cp: u32) data.Char {
    if (f.char(cp)) |c| return c.*;
    if (f.char(' ')) |c| return c.*;
    return .{ .id = cp, .x = 0, .y = 0, .w = 0, .h = 0, .xoffset = 0, .yoffset = 0, .xadvance = std.math.cast(i16, @divTrunc(f.line_height, 3)) orelse std.math.maxInt(i16), .page = 0 };
}

pub const Style = enum { trim_right, full };

/// `BitmapFont.MeasureString`: sum of advances; in `trim_right` style the last glyph (or the one before a trailing
/// newline) counts only up to its pixel extent. Newlines never add width.
pub fn measure(f: *const data.Font, line: []const u32, style: Style) i32 {
    var total: i32 = 0;
    for (line, 0..) |cp, i| {
        const g = glyph(f, cp);
        const is_last = i == line.len - 1 or (i + 2 == line.len and line[i + 1] == '\n');
        if (is_last and style == .trim_right) {
            if (cp != '\n') total += @as(i32, g.w) + g.xoffset;
        } else if (cp != '\n') {
            total += g.xadvance;
        }
    }
    return total;
}

pub const Wrapped = struct {
    lines: []const []const u32,
    /// Per-line widths (trim_right, without outline padding).
    widths: []const i32,
    /// Widest line plus twice the outline, capped at 4096 (`GetRequiredWidthAndHeight`).
    required_width: i32,
    /// Lines times line height, capped at 4096.
    required_height: i32,
};

/// `IWrappedText.UpdateLines`. `wrapping_width` is `ceil(width / font_scale)` or null for unconstrained.
pub fn wrap(a: Allocator, f: *const data.Font, text: []const u32, wrapping_width: ?i32, max_lines: ?usize) Allocator.Error![]const []const u32 {
    var lines: std.ArrayList([]const u32) = .empty;
    if (text.len == 0 or (max_lines != null and max_lines.? == 0)) return lines.items;
    const ww: i32 = @max(0, wrapping_width orelse std.math.maxInt(i32));

    if (std.mem.indexOfScalar(u32, text, '\n') == null and measure(f, text, .trim_right) <= ww) {
        try lines.append(a, text);
        return lines.items;
    }

    // Words in reverse: the end of the list is the front of the queue.
    var words: std.ArrayList([]const u32) = .empty;
    {
        var pieces = std.mem.splitScalar(u32, text, ' ');
        while (pieces.next()) |p| try words.append(a, p);
        std.mem.reverse([]const u32, words.items);
    }
    var cur: std.ArrayList(u32) = .empty;

    while (words.items.len != 0) {
        const front = words.items[words.items.len - 1];
        var word = front;
        const is_last_word = words.items.len == 1;
        _ = is_last_word;
        var nl_index: ?usize = null;
        if (std.mem.indexOfScalar(u32, front, '\n')) |ni| {
            word = front[0 .. ni + 1];
            nl_index = ni;
        }
        const contains_newline = nl_index != null;

        const line_plus_word: i32 = if (cur.items.len == 0)
            measure(f, word, .trim_right)
        else
            measure(f, cur.items, .full) + measure(f, word, .trim_right);

        var handled = false;
        if (line_plus_word > ww) {
            if (cur.items.len != 0) {
                handled = true;
                try lines.append(a, try a.dupe(u32, cur.items));
                if (max_lines != null and lines.items.len == max_lines.?) break;
                cur.clearRetainingCapacity();
            } else {
                // A single word wider than the line: break it mid-word.
                handled = true;
                if (word.len == 1) {
                    try lines.append(a, word);
                    _ = words.pop();
                } else {
                    var i: usize = 1;
                    while (i < word.len) : (i += 1) {
                        const sub = word[0 .. i + 1];
                        const w = measure(f, sub, .trim_right);
                        if (w >= ww) {
                            if (w == ww) {
                                try lines.append(a, sub);
                                words.items[words.items.len - 1] = front[i + 1 ..];
                            } else {
                                try lines.append(a, word[0..i]);
                                words.items[words.items.len - 1] = front[i..];
                            }
                            break;
                        }
                    }
                }
                cur.clearRetainingCapacity();
            }
        }
        if (!handled) {
            try cur.appendSlice(a, word);
            if (words.items.len > 1 and !contains_newline) try cur.append(a, ' ');
            _ = words.pop();
            if (contains_newline) {
                try lines.append(a, try a.dupe(u32, cur.items));
                if (max_lines != null and lines.items.len == max_lines.?) break;
                cur.clearRetainingCapacity();
                try words.append(a, front[nl_index.? + 1 ..]);
            }
        }
    }
    if (max_lines == null or lines.items.len < max_lines.?) try lines.append(a, try a.dupe(u32, cur.items));
    return lines.items;
}

pub fn requiredSize(a: Allocator, f: *const data.Font, lines: []const []const u32) Allocator.Error!Wrapped {
    return requiredSizeInto(f, lines, try a.alloc(i32, lines.len));
}

/// `requiredSize` with the per-line widths written to `widths` (one per line).
pub fn requiredSizeInto(f: *const data.Font, lines: []const []const u32, widths: []i32) Wrapped {
    std.debug.assert(widths.len == lines.len);
    var rw: i32 = 0;
    var rh: i32 = 0;
    for (lines, widths) |l, *w| {
        rh += f.line_height;
        w.* = measure(f, l, .trim_right);
        rw = @max(rw, w.*);
    }
    rw = @min(rw, 4096);
    rh = @min(rh, 4096);
    if (rw != 0 and f.outline != 0) rw += f.outline * 2;
    return .{ .lines = lines, .widths = widths, .required_width = rw, .required_height = rh };
}

/// `decode` into `out`, which holds at least `s.len` code points (one per byte at most). Returns the count.
pub fn decodeInto(out: []u32, s: []const u8) usize {
    std.debug.assert(out.len >= s.len);
    var n_out: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            out[n_out] = 0xFFFD;
            n_out += 1;
            i += 1;
            continue;
        };
        if (i + n > s.len) {
            out[n_out] = 0xFFFD;
            n_out += 1;
            break;
        }
        out[n_out] = std.unicode.utf8Decode(s[i .. i + n]) catch 0xFFFD;
        n_out += 1;
        i += n;
    }
    return n_out;
}

/// Decodes UTF-8 into code points; invalid bytes become U+FFFD.
pub fn decode(a: Allocator, s: []const u8) Allocator.Error![]u32 {
    const out = try a.alloc(u32, s.len);
    return out[0..decodeInto(out, s)];
}

const test_fnt =
    \\info face="Test Face" size=10 bold=0 italic=0 charset="" unicode=1 stretchH=100 smooth=1 aa=1 padding=0,0,0,0 spacing=1,1 outline=0
    \\common lineHeight=12 base=9 scaleW=64 scaleH=64 pages=1 packed=0
    \\page id=0 file="t_0.png"
    \\chars count=4
    \\char id=32 x=0 y=0 width=3 height=3 xoffset=0 yoffset=9 xadvance=4 page=0 chnl=15
    \\char id=65 x=10 y=0 width=5 height=8 xoffset=0 yoffset=1 xadvance=6 page=0 chnl=15
    \\char id=66 x=20 y=0 width=5 height=8 xoffset=1 yoffset=1 xadvance=7 page=0 chnl=15
    \\char id=10 x=0 y=0 width=0 height=0 xoffset=0 yoffset=0 xadvance=0 page=0 chnl=15
    \\kerning first=65 second=66 amount=-1
;

test "parse fnt and measure" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try parse(a, "T", test_fnt);
    try std.testing.expectEqual(@as(i32, 12), p.font.line_height);
    try std.testing.expectEqual(@as(usize, 4), p.font.chars.len);
    try std.testing.expectEqualStrings("t_0.png", p.page_files[0]);
    const f = &p.font;
    const ab = try decode(a, "AB");
    // A advances 6, trailing B trimmed to w + xoffset = 5 + 1
    try std.testing.expectEqual(@as(i32, 12), measure(f, ab, .trim_right));
    try std.testing.expectEqual(@as(i32, 13), measure(f, ab, .full));
    // missing glyph falls back to space (xadvance 4, trimmed 3)
    try std.testing.expectEqual(@as(i32, 3), measure(f, &[_]u32{'Z'}, .trim_right));
}

test "word wrap" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try parse(a, "T", test_fnt);
    const f = &p.font;
    const text = try decode(a, "AA AA AA");
    // "AA" = 6 + 5 = 11 wide; full "AA AA AA" = 11 + 4 + 11 + 4 + 11 = 41
    const one = try wrap(a, f, text, null, null);
    try std.testing.expectEqual(@as(usize, 1), one.len);
    const w = try wrap(a, f, text, 20, null);
    try std.testing.expectEqual(@as(usize, 3), w.len);
    const two = try wrap(a, f, text, 30, null);
    try std.testing.expectEqual(@as(usize, 2), two.len);
    const capped = try wrap(a, f, text, 20, 2);
    try std.testing.expectEqual(@as(usize, 2), capped.len);
    // explicit newline
    const nl = try wrap(a, f, try decode(a, "A\nB"), null, null);
    try std.testing.expectEqual(@as(usize, 2), nl.len);
    // mid-word break
    const long = try wrap(a, f, try decode(a, "AAAAAA"), 14, null);
    try std.testing.expect(long.len >= 3);
    const req = try requiredSize(a, f, w);
    try std.testing.expectEqual(@as(i32, 36), req.required_height);
}
