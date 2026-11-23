//! Pseudo-localization: accented Latin, +35% length, tags and arguments kept. It makes truncation and hard-coded
//! text visible without a translation. Characters in `[[directive]]` spans stay as they are, because the game
//! reads those; so do tags, escapes, `{n}` arguments and anything that is not an ASCII letter.

const std = @import("std");
const loc = @import("gk_loc");
const Allocator = std.mem.Allocator;

pub const code = "pseudo";
pub const name = "Pseudo (accented, +35%)";
/// The length-only preview locale: the source text with the +35% padding and nothing else changed, so a layout
/// can be checked against longer translations without the accents hiding the real words.
pub const length_code = "length";
pub const length_name = "Length (+35%)";

pub const Mode = enum { pseudo, length };

/// Distinct number symbols, so a number that the game formatted by hand or a specifier that no locale handled stands
/// out: a middle dot for the decimal separator, a broken bar for the group separator and a percent sign on both sides.
/// All are Latin-1, so every font the game ships (and GabKit's bundled Noto Sans subset) draws them.
pub const numbers: loc.numfmt.Symbols = .{ .decimal = "\u{b7}", .group = "\u{a6}", .percent = "%{}%" };

// Accented forms come only from Latin-1 and Latin Extended-A, which nearly every Latin font covers: a look-alike from a
// rarer block (Latin Extended-B or Additional) draws as an empty .notdef in a font without it and hides the letter. Letters
// with no accented form there (b, f, m, p, q, v, x) stay plain.
const lower = [26][]const u8{
    "\u{e5}", "b",      "\u{e7}", "\u{10f}", "\u{e9}",  "f",       "\u{11f}", "\u{125}", "\u{ed}", "\u{135}", "\u{137}", "\u{13a}", "m",
    "\u{f1}", "\u{f6}", "p",      "q",       "\u{155}", "\u{161}", "\u{163}", "\u{fc}",  "v",      "\u{175}", "x",       "\u{fd}",  "\u{17e}",
};
const upper = [26][]const u8{
    "\u{c5}", "B",      "\u{c7}", "\u{10e}", "\u{c9}",  "F",       "\u{11e}", "\u{124}", "\u{cd}", "\u{134}", "\u{136}", "\u{139}", "M",
    "\u{d1}", "\u{d6}", "P",      "Q",       "\u{154}", "\u{160}", "\u{162}", "\u{dc}",  "V",      "\u{174}", "X",       "\u{dd}",  "\u{17d}",
};

pub const open = "\u{ab}";
pub const close = "\u{bb}";
pub const filler = '~';

/// Transform GKRT markup. Empty input (an intentionally empty string) stays empty.
pub fn transform(a: Allocator, markup: []const u8) Allocator.Error![]u8 {
    return transformMode(a, markup, .pseudo);
}

/// `transform` in one of two modes: `.pseudo` accents the letters, wraps the text in guillemets and pads it by 35%;
/// `.length` only pads it (the same count of `~` fillers after the unchanged text).
pub fn transformMode(a: Allocator, markup: []const u8, mode: Mode) Allocator.Error![]u8 {
    if (markup.len == 0) return a.alloc(u8, 0);
    const accent = mode == .pseudo;
    var out: std.ArrayList(u8) = .empty;
    if (accent) try out.appendSlice(a, open);
    var letters: usize = 0;
    var i: usize = 0;
    var directive = false;
    while (i < markup.len) {
        const c = markup[i];
        if (!directive and std.mem.startsWith(u8, markup[i..], "[[")) directive = true;
        if (directive) {
            try out.append(a, c);
            if (std.mem.startsWith(u8, markup[i..], "]]")) {
                try out.append(a, ']');
                i += 1;
                directive = false;
            }
            i += 1;
            continue;
        }
        switch (c) {
            '<' => {
                const end = std.mem.indexOfScalarPos(u8, markup, i + 1, '>') orelse markup.len - 1;
                try out.appendSlice(a, markup[i .. end + 1]);
                i = end + 1;
            },
            '\\' => {
                const n = @min(2, markup.len - i);
                try out.appendSlice(a, markup[i..][0..n]);
                letters += 1;
                i += n;
            },
            '{' => {
                const n = if (loc.numfmt.slotAt(markup[i..])) |slot| slot.len else @min(3, markup.len - i);
                try out.appendSlice(a, markup[i..][0..n]);
                letters += 1;
                i += n;
            },
            'a'...'z' => {
                if (accent) try out.appendSlice(a, lower[c - 'a']) else try out.append(a, c);
                letters += 1;
                i += 1;
            },
            'A'...'Z' => {
                if (accent) try out.appendSlice(a, upper[c - 'A']) else try out.append(a, c);
                letters += 1;
                i += 1;
            },
            else => {
                const len = std.unicode.utf8ByteSequenceLength(c) catch 1;
                const n = @min(len, markup.len - i);
                try out.appendSlice(a, markup[i..][0..n]);
                letters += 1;
                i += n;
            },
        }
    }
    const pad = (letters * 35 + 99) / 100;
    try out.appendNTimes(a, filler, pad);
    if (accent) try out.appendSlice(a, close);
    return out.items;
}

test "accents, padding, tags, arguments and directives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("", try transform(a, ""));
    const one = try transform(a, "Play");
    try std.testing.expectEqualStrings("\u{ab}P\u{13a}\u{e5}\u{fd}~~\u{bb}", one);
    try std.testing.expect(std.mem.startsWith(u8, one, "\u{ab}"));
    try std.testing.expect(std.mem.endsWith(u8, one, "~~\u{bb}"));
    const tagged = try transform(a, "<b>Hi</b> {0} \\<x [[prediction:slot]]");
    try std.testing.expect(std.mem.indexOf(u8, tagged, "<b>") != null);
    try std.testing.expect(std.mem.indexOf(u8, tagged, "</b>") != null);
    try std.testing.expect(std.mem.indexOf(u8, tagged, "{0}") != null);
    const spec = try transform(a, "Gain {0:P1} of {1:N2} and {2:D3}.");
    try std.testing.expect(std.mem.indexOf(u8, spec, "{0:P1}") != null);
    try std.testing.expect(std.mem.indexOf(u8, spec, "{1:N2}") != null);
    try std.testing.expect(std.mem.indexOf(u8, spec, "{2:D3}") != null);
    try std.testing.expect(std.mem.indexOf(u8, tagged, "\\<") != null);
    try std.testing.expect(std.mem.indexOf(u8, tagged, "[[prediction:slot]]") != null);
}

test "length mode keeps the text and only pads it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("", try transformMode(a, "", .length));
    try std.testing.expectEqualStrings("Play~~", try transformMode(a, "Play", .length));
    const tagged = try transformMode(a, "<b>Hi</b> {0}", .length);
    try std.testing.expect(std.mem.startsWith(u8, tagged, "<b>Hi</b> {0}~"));
}
