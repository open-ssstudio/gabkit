//! A scanner over GKRT source text that needs no rich-text engine: tags are skipped, escapes resolved and `{n}` and
//! `{n:SPEC}` arguments reported. The strings were validated at bake time, so this reader is lenient and never fails.

const std = @import("std");
const numfmt = @import("gk_numfmt");

pub const Piece = union(enum) {
    /// A run of literal bytes, borrowed from the markup.
    text: []const u8,
    arg: Arg,
};

/// An argument slot: its index and the specifier text after the colon (empty for `{n}`).
pub const Arg = struct { index: u8, spec: []const u8 };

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
                    if (numfmt.slotAt(m[s.pos..])) |slot| {
                        s.pos += slot.len;
                        return .{ .arg = .{ .index = slot.index, .spec = slot.spec } };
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
        .arg => |arg| mask |= @as(u16, 1) << @intCast(arg.index),
        .text => {},
    };
    return mask;
}

/// Whether any argument slot carries a specifier (`{n:SPEC}`).
pub fn hasSpec(markup: []const u8) bool {
    var s: Scanner = .{ .markup = markup };
    while (s.next()) |piece| switch (piece) {
        .arg => |arg| if (arg.spec.len != 0) return true,
        .text => {},
    };
    return false;
}

/// The specifier text of argument `index` in the markup (empty for a plain `{n}`), or null when it is not used. A valid
/// string has one specifier per index, so the first use answers.
pub fn specOf(markup: []const u8, index: u8) ?[]const u8 {
    var s: Scanner = .{ .markup = markup };
    while (s.next()) |piece| switch (piece) {
        .arg => |arg| if (arg.index == index) return arg.spec,
        .text => {},
    };
    return null;
}

/// Markup with its tags and escapes removed; arguments stay as written (`{n}` or `{n:SPEC}`). `out` needs `markup.len` bytes.
pub fn plain(markup: []const u8, out: []u8) []u8 {
    var n: usize = 0;
    var s: Scanner = .{ .markup = markup };
    while (s.next()) |piece| switch (piece) {
        .text => |t| {
            @memcpy(out[n..][0..t.len], t);
            n += t.len;
        },
        .arg => |arg| {
            out[n..][0..2].* = .{ '{', '0' + arg.index };
            n += 2;
            if (arg.spec.len != 0) {
                out[n] = ':';
                @memcpy(out[n + 1 ..][0..arg.spec.len], arg.spec);
                n += 1 + arg.spec.len;
            }
            out[n] = '}';
            n += 1;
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
    try std.testing.expectEqualStrings("{0:P} and {1:O-2}, {2}", plain("<b>{0:P}</b> and {1:O-2}, {2}", &out));
    try std.testing.expectEqual(@as(u16, 0b111), argMask("{0:P} {1:O-2} {2:D3}"));
    try std.testing.expectEqualStrings("P", specOf("{0} {1:N2} {1:N2} {2:P}", 2).?);
    try std.testing.expectEqualStrings("N2", specOf("{0} {1:N2}", 1).?);
    try std.testing.expectEqualStrings("", specOf("a {0}", 0).?);
    try std.testing.expect(specOf("\\{0:P}", 0) == null and specOf("x", 3) == null);
    // A bad specifier is not an argument for the lenient reader: its text stays literal.
    try std.testing.expectEqualStrings("{0:Q}", plain("{0:Q}", &out));
    try std.testing.expectEqual(@as(u16, 0), argMask("{0:Q}"));
    // Lenient on text the baker would have rejected.
    try std.testing.expectEqualStrings("a<b", plain("a<b", &out));
}
