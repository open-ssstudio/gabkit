//! Text editing model: a fixed UTF-8 buffer with a caret, a selection and an IME preedit.
//! Line breaks never enter the text unless `Options.multiline`; then every line-break codepoint becomes one `\n`.
//! No allocation, no SDL and no UI tree. Offsets are bytes on grapheme boundaries (unicode.zig).

const std = @import("std");
const uni = @import("unicode.zig");

pub const Filter = struct {
    ctx: ?*anyopaque = null,
    /// The codepoint to insert in place of `cp`, or null to drop it. Must be deterministic.
    map: *const fn (ctx: ?*anyopaque, cp: u21) ?u21,
};

pub const Range = struct { start: usize, end: usize };

pub const Options = struct {
    /// Limit in codepoints, applied with the byte capacity of the storage.
    max_codepoints: usize = std.math.maxInt(usize),
    filter: ?Filter = null,
    /// Keep line breaks: CR LF, CR, VT, FF, NEL, LS and PS enter the text as one `\n` each.
    multiline: bool = false,
    /// A multi-line filter sees `\n` only when this is set; otherwise line breaks bypass it.
    filter_newlines: bool = false,
};

/// What to draw: the text with the preedit inline at the caret, optionally masked.
pub const View = struct {
    text: []const u8,
    /// Insertion point in `text`: inside the preedit while composing.
    caret: usize,
    selection: Range,
    preedit: Range,
};

/// Bytes `Editor.view` can need for storage of the given capacities.
pub fn viewCapacity(text_capacity: usize, preedit_capacity: usize, masked: bool) usize {
    return (text_capacity + preedit_capacity) * if (masked) @as(usize, 4) else 1;
}

pub const Editor = struct {
    buf: []u8,
    len: usize = 0,
    count: usize = 0,
    max_codepoints: usize,
    filter: ?Filter,
    multiline: bool,
    filter_newlines: bool,
    caret: usize = 0,
    anchor: usize = 0,
    pre: []u8,
    pre_len: usize = 0,
    pre_caret: usize = 0,

    /// The storage slices must outlive the editor; their lengths are the byte capacities.
    pub fn init(text_storage: []u8, preedit_storage: []u8, options: Options) Editor {
        return .{ .buf = text_storage, .pre = preedit_storage, .max_codepoints = options.max_codepoints, .filter = options.filter, .multiline = options.multiline, .filter_newlines = options.filter_newlines };
    }

    pub fn text(e: *const Editor) []const u8 {
        return e.buf[0..e.len];
    }

    pub fn selection(e: *const Editor) Range {
        return .{ .start = @min(e.anchor, e.caret), .end = @max(e.anchor, e.caret) };
    }

    pub fn hasSelection(e: *const Editor) bool {
        return e.anchor != e.caret;
    }

    pub fn composing(e: *const Editor) bool {
        return e.pre_len != 0;
    }

    pub fn preedit(e: *const Editor) []const u8 {
        return e.pre[0..e.pre_len];
    }

    pub fn codepoints(e: *const Editor) usize {
        return e.count;
    }

    /// Replace everything with `bytes`, cut at the capacity and the codepoint limit. The filter is not applied. Line
    /// breaks are dropped in a single-line editor and normalized to `\n` in a multi-line one. `bytes` may be the
    /// editor's own text. The caret moves to the end and the selection and preedit clear. Returns whether the text changed.
    pub fn setText(e: *Editor, bytes: []const u8) bool {
        if (!std.unicode.utf8ValidateSlice(bytes)) return false;
        var n: usize = 0;
        var cps: usize = 0;
        var i: usize = 0;
        while (i < bytes.len and cps < e.max_codepoints) {
            const c = e.decode(bytes, i);
            if (c.brk and !e.multiline) {
                i += c.src;
                continue;
            }
            const size = std.unicode.utf8CodepointSequenceLength(c.cp) catch unreachable;
            if (n + size > e.buf.len) break;
            n += size;
            i += c.src;
            cps += 1;
        }
        const scanned = i;
        var changed = n != e.len;
        n = 0;
        i = 0;
        while (i < scanned) {
            const c = e.decode(bytes, i);
            i += c.src;
            if (c.brk and !e.multiline) continue;
            var enc: [4]u8 = undefined;
            const size = std.unicode.utf8Encode(c.cp, &enc) catch unreachable;
            if (n < e.len and !std.mem.eql(u8, e.buf[n..][0..size], enc[0..size])) changed = true;
            @memmove(e.buf[n..][0..size], enc[0..size]);
            n += size;
        }
        e.len = n;
        e.count = cps;
        e.caret = n;
        e.anchor = n;
        e.pre_len = 0;
        return changed;
    }

    const Decoded = struct { cp: u21, src: usize, brk: bool };

    // The codepoint at `i` and the source bytes it takes: a multi-line editor turns every line break into `\n`, and CR LF
    // into one.
    fn decode(e: *const Editor, bytes: []const u8, i: usize) Decoded {
        const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch unreachable;
        const cp = std.unicode.utf8Decode(bytes[i..][0..len]) catch unreachable;
        if (!isLineBreak(cp)) return .{ .cp = cp, .src = len, .brk = false };
        const pair = cp == '\r' and i + len < bytes.len and bytes[i + len] == '\n';
        return .{ .cp = if (e.multiline) '\n' else cp, .src = len + @intFromBool(pair), .brk = true };
    }

    /// Replace the selection with `bytes` through the filter, within the byte capacity and the codepoint limit.
    /// Rejects invalid UTF-8 whole; nothing changes when no codepoint is accepted. Ends any composition.
    /// Returns whether the text changed.
    pub fn insert(e: *Editor, bytes: []const u8) bool {
        e.pre_len = 0;
        if (!std.unicode.utf8ValidateSlice(bytes)) return false;
        const sel = e.selection();
        const room_bytes = e.buf.len - (e.len - (sel.end - sel.start));
        const sel_cps = countCodepoints(e.buf[sel.start..sel.end]);
        const room_cps = e.max_codepoints -| (e.count - sel_cps);
        const taken = e.accept(bytes, room_bytes, room_cps, null);
        if (taken.bytes == 0) return false;
        const tail = e.len - sel.end;
        @memmove(e.buf[sel.start + taken.bytes ..][0..tail], e.buf[sel.end..][0..tail]);
        _ = e.accept(bytes, room_bytes, room_cps, e.buf[sel.start..][0..taken.bytes]);
        e.count = e.count - sel_cps + taken.cps;
        e.len = e.len - (sel.end - sel.start) + taken.bytes;
        e.caret = uni.ceil(e.text(), sel.start + taken.bytes);
        e.anchor = e.caret;
        return true;
    }

    // Filters `bytes` into `dest` (when given) until a limit is reached; returns what fits.
    fn accept(e: *const Editor, bytes: []const u8, room_bytes: usize, room_cps: usize, dest: ?[]u8) struct { bytes: usize, cps: usize } {
        var n: usize = 0;
        var cps: usize = 0;
        var i: usize = 0;
        while (i < bytes.len and cps < room_cps) {
            const c = e.decode(bytes, i);
            i += c.src;
            if (c.brk and !e.multiline) continue;
            var mapped = c.cp;
            if (e.filter) |f| if (!c.brk or e.filter_newlines) {
                mapped = f.map(f.ctx, c.cp) orelse continue;
            };
            if (!std.unicode.utf8ValidCodepoint(mapped)) continue;
            if (isLineBreak(mapped)) {
                if (!e.multiline) continue;
                mapped = '\n';
            }
            const size = std.unicode.utf8CodepointSequenceLength(mapped) catch continue;
            if (n + size > room_bytes) break;
            if (dest) |out| _ = std.unicode.utf8Encode(mapped, out[n..][0..size]) catch unreachable;
            n += size;
            cps += 1;
        }
        return .{ .bytes = n, .cps = cps };
    }

    /// Deletes the selection, or the grapheme before the caret. Returns whether the text changed.
    pub fn backspace(e: *Editor) bool {
        e.pre_len = 0;
        if (e.hasSelection()) return e.deleteSelection();
        if (e.caret == 0) return false;
        e.anchor = uni.prev(e.text(), e.caret);
        return e.deleteSelection();
    }

    /// Deletes the selection, or the grapheme after the caret. Returns whether the text changed.
    pub fn delete(e: *Editor) bool {
        e.pre_len = 0;
        if (e.hasSelection()) return e.deleteSelection();
        if (e.caret == e.len) return false;
        e.anchor = uni.next(e.text(), e.caret);
        return e.deleteSelection();
    }

    pub fn deleteSelection(e: *Editor) bool {
        const sel = e.selection();
        if (sel.start == sel.end) return false;
        e.count -= countCodepoints(e.buf[sel.start..sel.end]);
        @memmove(e.buf[sel.start..][0 .. e.len - sel.end], e.buf[sel.end..e.len]);
        e.len -= sel.end - sel.start;
        e.caret = sel.start;
        e.anchor = sel.start;
        return true;
    }

    pub fn moveLeft(e: *Editor, extend: bool) void {
        e.pre_len = 0;
        if (!extend and e.hasSelection()) return e.moveTo(e.selection().start, false);
        e.moveTo(if (e.caret == 0) 0 else uni.prev(e.text(), e.caret), extend);
    }

    pub fn moveRight(e: *Editor, extend: bool) void {
        e.pre_len = 0;
        if (!extend and e.hasSelection()) return e.moveTo(e.selection().end, false);
        e.moveTo(if (e.caret == e.len) e.len else uni.next(e.text(), e.caret), extend);
    }

    /// To the start of the previous word.
    pub fn wordLeft(e: *Editor, extend: bool) void {
        e.pre_len = 0;
        e.moveTo(uni.wordBefore(e.text(), e.caret), extend);
    }

    /// To the end of the next word.
    pub fn wordRight(e: *Editor, extend: bool) void {
        e.pre_len = 0;
        e.moveTo(uni.wordAfter(e.text(), e.caret), extend);
    }

    pub fn home(e: *Editor, extend: bool) void {
        e.pre_len = 0;
        e.moveTo(0, extend);
    }

    pub fn end(e: *Editor, extend: bool) void {
        e.pre_len = 0;
        e.moveTo(e.len, extend);
    }

    pub fn selectAll(e: *Editor) void {
        e.pre_len = 0;
        e.anchor = 0;
        e.caret = e.len;
    }

    /// Put the caret on the grapheme boundary at or before `byte`, optionally extending the selection.
    pub fn moveTo(e: *Editor, byte: usize, extend: bool) void {
        e.pre_len = 0;
        e.caret = uni.floor(e.text(), byte);
        if (!extend) e.anchor = e.caret;
    }

    /// Show an IME composition at the caret without committing it. `cursor` is a byte offset into `bytes`.
    /// An empty string cancels. Line breaks are dropped and text longer than the preedit storage is cut at a codepoint.
    /// Starting a composition deletes the selection; returns whether it did.
    pub fn setPreedit(e: *Editor, bytes: []const u8, cursor: usize) bool {
        if (bytes.len == 0) {
            e.pre_len = 0;
            return false;
        }
        if (!std.unicode.utf8ValidateSlice(bytes)) return false;
        var n: usize = 0;
        var shown_cursor: ?usize = null;
        var i: usize = 0;
        while (i < bytes.len) {
            const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch unreachable;
            const cp = std.unicode.utf8Decode(bytes[i..][0..len]) catch unreachable;
            if (shown_cursor == null and i >= cursor) shown_cursor = n;
            if (!isLineBreak(cp)) {
                if (n + len > e.pre.len) break;
                @memcpy(e.pre[n..][0..len], bytes[i..][0..len]);
                n += len;
            }
            i += len;
        }
        if (n == 0) {
            e.pre_len = 0;
            return false;
        }
        const changed = e.pre_len == 0 and e.deleteSelection();
        e.pre_len = n;
        e.pre_caret = uni.floor(e.pre[0..n], shown_cursor orelse n);
        return changed;
    }

    pub fn cancelPreedit(e: *Editor) void {
        e.pre_len = 0;
    }

    /// Compose what to draw into `out` (`viewCapacity` bytes always suffice). With a mask each grapheme, preedit
    /// included, becomes that codepoint.
    pub fn view(e: *const Editor, out: []u8, mask: ?u21) error{NoSpace}!View {
        var w: Writer = .{ .out = out, .mask = mask };
        const t = e.text();
        try w.put(t[0..e.caret]);
        const pre_start = w.n;
        try w.put(e.preedit());
        const pre_end = w.n;
        try w.put(t[e.caret..]);
        const sel = e.selection();
        return .{
            .text = out[0..w.n],
            .caret = pre_start + if (e.composing()) w.mapped(e.preedit()[0..e.pre_caret]) else 0,
            .selection = .{ .start = w.mapped(t[0..sel.start]), .end = w.mapped(t[0..sel.end]) },
            .preedit = .{ .start = pre_start, .end = pre_end },
        };
    }

    const Writer = struct {
        out: []u8,
        mask: ?u21,
        n: usize = 0,

        fn put(w: *Writer, src: []const u8) error{NoSpace}!void {
            const bullet = w.mask orelse {
                if (w.n + src.len > w.out.len) return error.NoSpace;
                @memcpy(w.out[w.n..][0..src.len], src);
                w.n += src.len;
                return;
            };
            var i: usize = 0;
            while (i < src.len) : (i = uni.next(src, i)) {
                if (w.n + 4 > w.out.len) return error.NoSpace;
                w.n += std.unicode.utf8Encode(bullet, w.out[w.n..]) catch return error.NoSpace;
            }
        }

        fn mapped(w: *const Writer, prefix: []const u8) usize {
            const bullet = w.mask orelse return prefix.len;
            return uni.count(prefix) * (std.unicode.utf8CodepointSequenceLength(bullet) catch 0);
        }
    };
};

/// A single-line editor drops these; a multi-line one turns each into `\n`.
fn isLineBreak(cp: u21) bool {
    return switch (cp) {
        '\n', '\r', 0x0b, 0x0c, 0x85, 0x2028, 0x2029 => true,
        else => false,
    };
}

fn countCodepoints(bytes: []const u8) usize {
    var n: usize = 0;
    for (bytes) |b| n += @intFromBool(b & 0xc0 != 0x80);
    return n;
}

const testing = std.testing;

fn upperLetters(_: ?*anyopaque, cp: u21) ?u21 {
    if (cp >= '0' and cp <= '9') return null;
    if (cp >= 'a' and cp <= 'z') return cp - 32;
    return cp;
}

test "insert filters and transforms per codepoint and replaces the selection" {
    var buf: [16]u8 = undefined;
    var pre: [8]u8 = undefined;
    var e: Editor = .init(&buf, &pre, .{ .filter = .{ .map = upperLetters } });
    try testing.expect(e.insert("a1b2c"));
    try testing.expectEqualStrings("ABC", e.text());
    try testing.expect(!e.insert("123"));
    try testing.expect(!e.insert("\xff"));
    try testing.expectEqualStrings("ABC", e.text());
    e.moveTo(1, false);
    e.moveRight(true);
    try testing.expectEqual(Range{ .start = 1, .end = 2 }, e.selection());
    // A fully rejected insert keeps the selection and the text.
    try testing.expect(!e.insert("99"));
    try testing.expect(e.hasSelection());
    try testing.expect(e.insert("xyz"));
    try testing.expectEqualStrings("AXYZC", e.text());
    try testing.expectEqual(@as(usize, 4), e.caret);
    try testing.expect(!e.hasSelection());
    try testing.expectEqual(@as(usize, 5), e.codepoints());
}

test "limits count codepoints and bytes independently" {
    var buf: [8]u8 = undefined;
    var pre: [4]u8 = undefined;
    var e: Editor = .init(&buf, &pre, .{ .max_codepoints = 3 });
    try testing.expect(e.insert("é界日本"));
    try testing.expectEqualStrings("é界日", e.text());
    try testing.expectEqual(@as(usize, 3), e.codepoints());
    try testing.expect(!e.insert("x"));
    // Replacing a selection frees its room.
    e.selectAll();
    try testing.expect(e.insert("abcd"));
    try testing.expectEqualStrings("abc", e.text());
    // Bytes run out before codepoints: 8 bytes hold two 3-byte characters and a 2-byte one only.
    var buf2: [8]u8 = undefined;
    var narrow: Editor = .init(&buf2, &pre, .{});
    try testing.expect(narrow.insert("日本é語"));
    try testing.expectEqualStrings("日本é", narrow.text());
    try testing.expectEqual(@as(usize, 3), narrow.codepoints());
    try testing.expect(narrow.setText("日本語x"));
    try testing.expectEqualStrings("日本", narrow.text());
    try testing.expectEqual(@as(usize, 6), narrow.caret);
}

test "backspace, delete and motion work by grapheme and word" {
    var buf: [64]u8 = undefined;
    var pre: [8]u8 = undefined;
    var e: Editor = .init(&buf, &pre, .{});
    try testing.expect(e.insert("ax\u{302}\u{301} bc, de"));
    try testing.expect(e.backspace());
    try testing.expect(e.backspace());
    try testing.expectEqualStrings("ax\u{302}\u{301} bc, ", e.text());
    e.wordLeft(false);
    try testing.expectEqual(@as(usize, 7), e.caret);
    e.wordLeft(false);
    try testing.expectEqual(@as(usize, 0), e.caret);
    e.home(false);
    e.moveRight(false);
    try testing.expectEqual(@as(usize, 1), e.caret);
    e.moveRight(false);
    try testing.expectEqual(@as(usize, 6), e.caret);
    try testing.expect(e.backspace());
    try testing.expectEqualStrings("a bc, ", e.text());
    try testing.expectEqual(@as(usize, 6), e.codepoints());
    e.home(false);
    try testing.expect(e.delete());
    try testing.expectEqualStrings(" bc, ", e.text());
    e.end(true);
    try testing.expectEqual(Range{ .start = 0, .end = 5 }, e.selection());
    e.moveLeft(false);
    try testing.expectEqual(@as(usize, 0), e.caret);
    e.wordRight(true);
    try testing.expectEqual(Range{ .start = 0, .end = 3 }, e.selection());
    e.moveRight(false);
    try testing.expectEqual(@as(usize, 3), e.caret);
    try testing.expect(!e.hasSelection());
    e.selectAll();
    try testing.expect(e.delete());
    try testing.expectEqualStrings("", e.text());
    try testing.expect(!e.backspace() and !e.delete());
    e.moveLeft(true);
    e.moveRight(true);
    try testing.expectEqual(@as(usize, 0), e.caret);
}

test "setText cuts, clears selection and composition, and reports change" {
    var buf: [16]u8 = undefined;
    var pre: [8]u8 = undefined;
    var e: Editor = .init(&buf, &pre, .{ .max_codepoints = 4 });
    try testing.expect(e.setText("Hello"));
    try testing.expectEqualStrings("Hell", e.text());
    try testing.expect(!e.setText("Hell"));
    try testing.expect(!e.setText("\xc3"));
    e.selectAll();
    _ = e.setPreedit("ni", 1);
    try testing.expect(e.setText("ab"));
    try testing.expect(!e.composing() and !e.hasSelection());
    try testing.expectEqual(@as(usize, 2), e.caret);
}

test "composition shows inline, commits through insert and cancels" {
    var buf: [16]u8 = undefined;
    var pre: [8]u8 = undefined;
    var out: [64]u8 = undefined;
    var e: Editor = .init(&buf, &pre, .{ .max_codepoints = 4 });
    _ = e.insert("ab");
    e.moveTo(1, false);
    try testing.expect(!e.setPreedit("にほ", 3));
    try testing.expect(e.composing());
    var v = try e.view(&out, null);
    try testing.expectEqualStrings("aにほb", v.text);
    try testing.expectEqual(Range{ .start = 1, .end = 7 }, v.preedit);
    try testing.expectEqual(@as(usize, 4), v.caret);
    try testing.expectEqualStrings("ab", e.text());
    // The preedit does not count against the limit; the commit replaces it.
    try testing.expect(e.insert("日"));
    try testing.expect(!e.composing());
    try testing.expectEqualStrings("a日b", e.text());
    // Starting a composition deletes the selection; a cancel leaves the text.
    e.selectAll();
    try testing.expect(e.setPreedit("x", 1));
    try testing.expectEqualStrings("", e.text());
    e.cancelPreedit();
    try testing.expect(!e.composing());
    v = try e.view(&out, null);
    try testing.expectEqualStrings("", v.text);
    // Preedit is cut at a codepoint boundary of its storage; an empty one cancels.
    _ = e.setPreedit("日本語", 100);
    try testing.expectEqualStrings("日本", e.preedit());
    try testing.expectEqual(@as(usize, 6), e.pre_caret);
    try testing.expect(!e.setPreedit("", 0) and !e.composing());
    try testing.expect(!e.setPreedit("\xff", 0) and !e.composing());
}

test "password view masks each grapheme and maps selection and caret" {
    var buf: [32]u8 = undefined;
    var pre: [8]u8 = undefined;
    var out: [viewCapacity(32, 8, true)]u8 = undefined;
    var e: Editor = .init(&buf, &pre, .{});
    _ = e.insert("ae\u{301}ç");
    e.moveTo(1, false);
    e.moveRight(true);
    var v = try e.view(&out, 0x2022);
    try testing.expectEqualStrings("•••", v.text);
    try testing.expectEqual(Range{ .start = 3, .end = 6 }, v.selection);
    try testing.expectEqual(@as(usize, 6), v.caret);
    e.end(false);
    _ = e.setPreedit("ab", 1);
    v = try e.view(&out, 0x2022);
    try testing.expectEqualStrings("•••••", v.text);
    try testing.expectEqual(Range{ .start = 9, .end = 15 }, v.preedit);
    try testing.expectEqual(@as(usize, 12), v.caret);
    var tiny: [4]u8 = undefined;
    try testing.expectError(error.NoSpace, e.view(&tiny, 0x2022));
}

fn surrogates(_: ?*anyopaque, cp: u21) ?u21 {
    return switch (cp) {
        'S' => 0xd800,
        'H' => 0x110000,
        'L' => '\n',
        else => cp,
    };
}

test "a single-line editor drops line breaks and filter results that are not codepoints" {
    var buf: [32]u8 = undefined;
    var pre: [8]u8 = undefined;
    var e: Editor = .init(&buf, &pre, .{});
    try testing.expect(e.insert("a\nb\r\nc\u{b}\u{c}\u{85}\u{2028}\u{2029}d"));
    try testing.expectEqualStrings("abcd", e.text());
    try testing.expectEqual(@as(usize, 4), e.codepoints());
    try testing.expect(!e.insert("\n\r"));
    try testing.expect(e.setText("x\ny\u{2028}z"));
    try testing.expectEqualStrings("xyz", e.text());
    try testing.expect(!e.setText("xy\nz"));
    try testing.expectEqual(@as(usize, 3), e.caret);
    try testing.expect(!e.setText(e.text()));
    try testing.expect(e.setText("\n"));
    try testing.expectEqualStrings("", e.text());

    var bad: Editor = .init(&buf, &pre, .{ .filter = .{ .map = surrogates } });
    try testing.expect(bad.insert("aSbHcL"));
    try testing.expectEqualStrings("abc", bad.text());
    try testing.expect(!bad.insert("SH"));
}

test "an insert before a combining mark leaves the caret after the grapheme it formed" {
    var buf: [16]u8 = undefined;
    var pre: [8]u8 = undefined;
    var e: Editor = .init(&buf, &pre, .{});
    try testing.expect(e.setText("\u{301}x"));
    e.home(false);
    try testing.expect(e.insert("e"));
    try testing.expectEqualStrings("e\u{301}x", e.text());
    try testing.expectEqual(@as(usize, 3), e.caret);
    try testing.expect(e.insert("b"));
    try testing.expectEqualStrings("e\u{301}bx", e.text());
}

test "a preedit drops line breaks and keeps its cursor on the shown text" {
    var buf: [16]u8 = undefined;
    var pre: [8]u8 = undefined;
    var e: Editor = .init(&buf, &pre, .{});
    _ = e.insert("xy");
    try testing.expect(!e.setPreedit("a\nb\r\u{2028}c", 4));
    try testing.expectEqualStrings("abc", e.preedit());
    try testing.expectEqual(@as(usize, 2), e.pre_caret);
    try testing.expect(!e.setPreedit("\n\r", 0));
    try testing.expect(!e.composing());
}

test "a multi-line editor keeps line breaks as one newline each and filters skip them" {
    var buf: [16]u8 = undefined;
    var pre: [8]u8 = undefined;
    var e: Editor = .init(&buf, &pre, .{ .multiline = true });
    try testing.expect(e.insert("a\r\nb\rc\u{85}d\u{2028}e"));
    try testing.expectEqualStrings("a\nb\nc\nd\ne", e.text());
    try testing.expectEqual(@as(usize, 9), e.codepoints());
    // setText normalizes in place, also from the editor's own text.
    try testing.expect(!e.setText(e.text()));
    try testing.expect(e.setText("x\r\ny\u{2029}z"));
    try testing.expectEqualStrings("x\ny\nz", e.text());
    try testing.expectEqual(@as(usize, 5), e.codepoints());
    // A preedit still has no line breaks.
    _ = e.setPreedit("a\nb", 0);
    try testing.expectEqualStrings("ab", e.preedit());

    const digits = struct {
        fn map(_: ?*anyopaque, cp: u21) ?u21 {
            return if (cp >= '0' and cp <= '9') null else cp;
        }
        fn nl(_: ?*anyopaque, cp: u21) ?u21 {
            return if (cp == '\n') null else cp;
        }
    };
    var f: Editor = .init(&buf, &pre, .{ .multiline = true, .filter = .{ .map = digits.map }, .max_codepoints = 4 });
    try testing.expect(f.insert("1\n2a\n3b\nc"));
    try testing.expectEqualStrings("\na\nb", f.text());
    var g: Editor = .init(&buf, &pre, .{ .multiline = true, .filter = .{ .map = digits.nl }, .filter_newlines = true });
    try testing.expect(g.insert("a\nb"));
    try testing.expectEqualStrings("ab", g.text());
    // The byte capacity counts the one-byte newline, not the source bytes.
    var tiny: [3]u8 = undefined;
    var h: Editor = .init(&tiny, &pre, .{ .multiline = true });
    try testing.expect(h.insert("a\u{2028}b\u{2028}c"));
    try testing.expectEqualStrings("a\nb", h.text());
}
