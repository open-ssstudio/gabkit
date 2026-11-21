//! Grapheme and word boundaries over valid UTF-8 for the editing model.
//!
//! Grapheme clusters approximate UAX #29: CR LF, combining marks and joiners (a table of the common blocks, not the
//! full Extend property), a joiner followed by a pictograph, regional-indicator pairs and Hangul syllables. A rarer
//! script's mark may split from its base here; the text engine's caret stops stay authoritative for drawing.

const std = @import("std");

fn at(text: []const u8, i: usize) struct { cp: u21, len: usize } {
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
    if (i + len > text.len) return .{ .cp = 0xfffd, .len = 1 };
    return .{ .cp = std.unicode.utf8Decode(text[i..][0..len]) catch 0xfffd, .len = len };
}

fn startBefore(text: []const u8, i: usize) usize {
    var j = i - 1;
    while (j > 0 and text[j] & 0xc0 == 0x80) j -= 1;
    return j;
}

const Range = struct { u21, u21 };

const extend = [_]Range{
    .{ 0x0300, 0x036f },   .{ 0x0483, 0x0489 },   .{ 0x0591, 0x05bd },   .{ 0x05bf, 0x05bf },   .{ 0x05c1, 0x05c2 },
    .{ 0x05c4, 0x05c5 },   .{ 0x05c7, 0x05c7 },   .{ 0x0610, 0x061a },   .{ 0x064b, 0x065f },   .{ 0x0670, 0x0670 },
    .{ 0x06d6, 0x06dc },   .{ 0x06df, 0x06e4 },   .{ 0x06e7, 0x06e8 },   .{ 0x06ea, 0x06ed },   .{ 0x0900, 0x0903 },
    .{ 0x093a, 0x093c },   .{ 0x093e, 0x094f },   .{ 0x0951, 0x0957 },   .{ 0x0962, 0x0963 },   .{ 0x0e31, 0x0e31 },
    .{ 0x0e34, 0x0e3a },   .{ 0x0e47, 0x0e4e },   .{ 0x1ab0, 0x1aff },   .{ 0x1dc0, 0x1dff },   .{ 0x200c, 0x200d },
    .{ 0x20d0, 0x20ff },   .{ 0x302a, 0x302f },   .{ 0x3099, 0x309a },   .{ 0xfe00, 0xfe0f },   .{ 0xfe20, 0xfe2f },
    .{ 0x1f3fb, 0x1f3ff }, .{ 0xe0020, 0xe007f }, .{ 0xe0100, 0xe01ef },
};

const pictographic = [_]Range{
    .{ 0x00a9, 0x00a9 },   .{ 0x00ae, 0x00ae },   .{ 0x203c, 0x203c }, .{ 0x2049, 0x2049 }, .{ 0x2122, 0x2122 },
    .{ 0x2139, 0x2139 },   .{ 0x2194, 0x21aa },   .{ 0x231a, 0x23ff }, .{ 0x24c2, 0x24c2 }, .{ 0x25aa, 0x25fe },
    .{ 0x2600, 0x27bf },   .{ 0x2934, 0x2935 },   .{ 0x2b05, 0x2b55 }, .{ 0x3030, 0x3030 }, .{ 0x303d, 0x303d },
    .{ 0x3297, 0x3299 },   .{ 0x1f000, 0x1faff },
};

fn within(table: []const Range, cp: u21) bool {
    for (table) |r| if (cp >= r[0] and cp <= r[1]) return true;
    return false;
}

fn isControl(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7f and cp < 0xa0) or cp == 0x2028 or cp == 0x2029 or cp == 0x200b;
}

fn isRegional(cp: u21) bool {
    return cp >= 0x1f1e6 and cp <= 0x1f1ff;
}

const Jamo = enum { other, l, v, t, lv, lvt };

fn jamo(cp: u21) Jamo {
    return switch (cp) {
        0x1100...0x115f, 0xa960...0xa97c => .l,
        0x1160...0x11a7, 0xd7b0...0xd7c6 => .v,
        0x11a8...0x11ff, 0xd7cb...0xd7fb => .t,
        0xac00...0xd7a3 => if ((cp - 0xac00) % 28 == 0) .lv else .lvt,
        else => .other,
    };
}

fn hangulJoins(a: u21, b: u21) bool {
    const x = jamo(a);
    const y = jamo(b);
    return switch (x) {
        .l => y == .l or y == .v or y == .lv or y == .lvt,
        .lv, .v => y == .v or y == .t,
        .lvt, .t => y == .t,
        .other => false,
    };
}

/// True when there is no grapheme boundary at byte `i`, 0 < i < text.len.
fn joins(text: []const u8, i: usize) bool {
    const before = startBefore(text, i);
    const a = at(text, before).cp;
    const b = at(text, i).cp;
    if (a == '\r' and b == '\n') return true;
    if (isControl(a) or isControl(b)) return false;
    if (within(&extend, b) or (a == 0x200d and within(&pictographic, b)) or hangulJoins(a, b)) return true;
    if (!isRegional(a) or !isRegional(b)) return false;
    var run: usize = 0;
    var j = i;
    while (j > 0) {
        const start = startBefore(text, j);
        if (!isRegional(at(text, start).cp)) break;
        run += 1;
        j = start;
    }
    return run % 2 == 1;
}

pub fn nextCodepoint(text: []const u8, i: usize) usize {
    return i + at(text, i).len;
}

/// The grapheme boundary after `i`; `i` must be a boundary below `text.len`.
pub fn next(text: []const u8, i: usize) usize {
    var j = i + at(text, i).len;
    while (j < text.len and joins(text, j)) j += at(text, j).len;
    return j;
}

/// The grapheme boundary before `i`; `i` must be a boundary above zero.
pub fn prev(text: []const u8, i: usize) usize {
    var j = startBefore(text, i);
    while (j > 0 and joins(text, j)) j = startBefore(text, j);
    return j;
}

/// The grapheme boundary at or before `i`.
pub fn floor(text: []const u8, i: usize) usize {
    var j = @min(i, text.len);
    while (j > 0 and j < text.len and (text[j] & 0xc0 == 0x80 or joins(text, j))) j -= 1;
    return j;
}

/// The grapheme boundary at or after `i`.
pub fn ceil(text: []const u8, i: usize) usize {
    const at_or_before = floor(text, i);
    return if (at_or_before == i or at_or_before >= text.len) at_or_before else next(text, at_or_before);
}

pub fn count(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i = next(text, i)) n += 1;
    return n;
}

pub const Class = enum { space, punct, word };

pub fn class(cp: u21) Class {
    return switch (cp) {
        ' ', '\t', '\n', '\r', 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => .space,
        0x21...0x2f, 0x3a...0x40, 0x5b...0x5e, 0x60, 0x7b...0x7e, 0xa1...0xa9, 0xab...0xb4, 0xb6...0xb9, 0xbb...0xbf, 0xd7, 0xf7 => .punct,
        0x2010...0x2027, 0x2030...0x205e, 0x3001...0x3003, 0x3008...0x3011, 0xff01...0xff0f, 0xff1a...0xff20 => .punct,
        else => .word,
    };
}

/// Start of the word before `i`: skips spaces and punctuation backwards, then the word.
pub fn wordBefore(text: []const u8, i: usize) usize {
    var j = i;
    while (j > 0) {
        const start = startBefore(text, j);
        if (class(at(text, start).cp) == .word) break;
        j = start;
    }
    while (j > 0) {
        const start = startBefore(text, j);
        if (class(at(text, start).cp) != .word) break;
        j = start;
    }
    return floor(text, j);
}

/// End of the word after `i`: skips spaces and punctuation forwards, then the word.
pub fn wordAfter(text: []const u8, i: usize) usize {
    var j = i;
    while (j < text.len and class(at(text, j).cp) != .word) j += at(text, j).len;
    while (j < text.len and class(at(text, j).cp) == .word) j += at(text, j).len;
    return floor(text, j);
}

const testing = std.testing;

test "grapheme boundaries keep marks, CRLF, joiner sequences, flags and Hangul together" {
    const text = "a\u{302}\u{301}b\r\nc\u{1f468}\u{200d}\u{1f469}\u{1f1fa}\u{1f1f8}\u{1f1eb}\u{1100}\u{1161}\u{11a8}\u{ac01}";
    var expected: [32]usize = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i = next(text, i)) {
        expected[n] = i;
        n += 1;
    }
    try testing.expectEqualSlices(usize, &.{ 0, 5, 6, 8, 9, 20, 28, 32, 41 }, expected[0..n]);
    try testing.expectEqual(@as(usize, 9), count(text));
    var back: [32]usize = undefined;
    var m: usize = 0;
    i = text.len;
    while (i > 0) {
        i = prev(text, i);
        back[m] = i;
        m += 1;
    }
    std.mem.reverse(usize, back[0..m]);
    try testing.expectEqualSlices(usize, expected[0..n], back[0..m]);
    try testing.expectEqual(@as(usize, 0), floor(text, 3));
    try testing.expectEqual(@as(usize, 5), floor(text, 5));
}

test "word motion skips spaces and punctuation" {
    const text = "  héllo, wörld  ";
    try testing.expectEqual(@as(usize, 8), wordAfter(text, 0));
    try testing.expectEqual(@as(usize, 16), wordAfter(text, 8));
    try testing.expectEqual(@as(usize, 18), wordAfter(text, 16));
    try testing.expectEqual(@as(usize, 10), wordBefore(text, 15));
    try testing.expectEqual(@as(usize, 2), wordBefore(text, 10));
    try testing.expectEqual(@as(usize, 0), wordBefore(text, 2));
}
