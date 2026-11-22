//! A scanner over GKRT source text that needs no rich-text engine: tags are skipped, escapes resolved and `{n}`
//! arguments reported. The strings were validated at bake time, so this reader is lenient and never fails.

const std = @import("std");

pub const Piece = union(enum) {
    /// A run of literal bytes, borrowed from the markup.
    text: []const u8,
    arg: u8,
};

pub const Scanner = struct {
    markup: []const u8,
    pos: usize = 0,

    pub fn next(s: *Scanner) ?Piece {
        const m = s.markup;
        while (s.pos < m.len) {
            switch (m[s.pos]) {
                '<' => {
                    if (std.mem.indexOfScalarPos(u8, m, s.pos + 1, '>')) |end| {
                        s.pos = end + 1;
                        continue;
                    }
                    const rest = m[s.pos..];
                    s.pos = m.len;
                    return .{ .text = rest };
                },
                '\\' => {
                    if (s.pos + 1 < m.len and std.mem.indexOfScalar(u8, "<{\\", m[s.pos + 1]) != null) {
                        const piece = m[s.pos + 1 ..][0..1];
                        s.pos += 2;
                        return .{ .text = piece };
                    }
                    s.pos += 1;
                    return .{ .text = m[s.pos - 1 ..][0..1] };
                },
                '{' => {
                    if (s.pos + 2 < m.len and std.ascii.isDigit(m[s.pos + 1]) and m[s.pos + 2] == '}') {
                        const index = m[s.pos + 1] - '0';
                        s.pos += 3;
                        return .{ .arg = index };
                    }
                    s.pos += 1;
                    return .{ .text = m[s.pos - 1 ..][0..1] };
                },
                else => {
                    const start = s.pos;
                    while (s.pos < m.len and std.mem.indexOfScalar(u8, "<\\{", m[s.pos]) == null) s.pos += 1;
                    return .{ .text = m[start..s.pos] };
                },
            }
        }
        return null;
    }
};

/// The bits of the argument indices (0..9) the markup uses.
pub fn argMask(markup: []const u8) u16 {
    var mask: u16 = 0;
    var s: Scanner = .{ .markup = markup };
    while (s.next()) |piece| switch (piece) {
        .arg => |index| mask |= @as(u16, 1) << @intCast(index),
        .text => {},
    };
    return mask;
}

/// Markup with its tags and escapes removed; arguments stay as their `{n}` spelling. `out` needs `markup.len` bytes.
pub fn plain(markup: []const u8, out: []u8) []u8 {
    var n: usize = 0;
    var s: Scanner = .{ .markup = markup };
    while (s.next()) |piece| switch (piece) {
        .text => |t| {
            @memcpy(out[n..][0..t.len], t);
            n += t.len;
        },
        .arg => |index| {
            out[n..][0..3].* = .{ '{', '0' + index, '}' };
            n += 3;
        },
    };
    return out[0..n];
}

test "scanner skips tags, resolves escapes and finds arguments" {
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Hi {0}, a<b {1}\\", plain("<b>Hi</b> {0}, a\\<b <color=#fff>{1}</color>\\\\", &out));
    try std.testing.expectEqual(@as(u16, 0b11), argMask("{1} <i>{0}</i> {1}"));
    try std.testing.expectEqual(@as(u16, 0), argMask("\\{0}"));
    try std.testing.expectEqualStrings("{0}", plain("\\{0}", &out));
    try std.testing.expectEqualStrings("x", plain("<icon=gem/>x", &out));
    try std.testing.expectEqualStrings("", plain("", &out));
    // Lenient on text the baker would have rejected.
    try std.testing.expectEqualStrings("a<b", plain("a<b", &out));
}
