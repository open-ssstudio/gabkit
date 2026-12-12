//! CLDR cardinal plural categories: which form of a text a number selects in a language.
//!
//! A language's rules are CLDR's own rule text (`i = 1 and v = 0`, `n % 10 = 2..4 and n % 100 != 12..14`), stored in each
//! locale blob and evaluated here, so there is no language table at run time and a CLDR update is only a re-bake.
//! Evaluation is deterministic and never allocates. See docs/loc.md "Plurals".
//!
//! Supported: the operands `n i v w f t`; `e` and `c` (compact exponents) read as 0, so 1000000 is `many` in French
//! and 1 million written as `1c6` is not told apart from 1000000. Ordinal rules are not supported.

const std = @import("std");
const numfmt = @import("gk_numfmt");

/// The six CLDR categories, in the order the blob stores them. `other` is every language's catch-all.
pub const Category = enum(u3) { zero, one, two, few, many, other };

/// The number of categories in `Category`.
pub const category_count = 6;

/// The number a rule looks at, as CLDR defines the operands of its decimal representation. The fraction digits are
/// the visible ones: 1.0 and 1 differ (`v` is 1 and 0), which is why English says "1.0 apples".
pub const Operands = struct {
    /// `i`: the integer digits (the absolute value).
    i: u64 = 0,
    /// `v`: the count of visible fraction digits, with trailing zeros.
    v: u8 = 0,
    /// `w`: the same without trailing zeros.
    w: u8 = 0,
    /// `f`: the visible fraction digits as an integer.
    f: u64 = 0,
    /// `t`: `f` without trailing zeros.
    t: u64 = 0,

    /// The operands of a whole number: only `i` is set, so it has no fraction digits. The sign is dropped.
    pub fn fromInt(value: i64) Operands {
        return .{ .i = @abs(value) };
    }

    /// The operands of a decimal text such as `12.50` (an optional leading `-`). Null if it is not one.
    /// At most 18 fraction digits are read; more are dropped, and the integer part saturates.
    pub fn parse(text: []const u8) ?Operands {
        var s = text;
        if (s.len != 0 and s[0] == '-') s = s[1..];
        const dot = std.mem.indexOfScalar(u8, s, '.') orelse s.len;
        if (dot == 0) return null;
        var o: Operands = .{};
        for (s[0..dot]) |c| {
            if (!std.ascii.isDigit(c)) return null;
            o.i = digitStep(o.i, c);
        }
        if (dot == s.len) return o;
        const frac = s[dot + 1 ..];
        if (frac.len == 0) return null;
        var kept: u8 = 0;
        for (frac) |c| {
            if (!std.ascii.isDigit(c)) return null;
            if (kept == 18) continue;
            o.f = o.f * 10 + (c - '0');
            kept += 1;
        }
        o.v = kept;
        o.t = o.f;
        o.w = kept;
        while (o.t != 0 and o.t % 10 == 0) : (o.t /= 10) o.w -= 1;
        if (o.t == 0) o.w = 0;
        return o;
    }

    /// The operands of the number as it is shown, so the text and its form agree. A specifier is applied as the display
    /// applies it: `F1` and `N2` fix the fraction digits, `P` shows the number times 100, `D3` and `O1` round a float to
    /// an integer first and `O1` then adds 1. With no specifier a float shows the shortest text that reads back exactly. A
    /// float of 1e18 or more, or a non-finite one, has the largest integer part and no fraction.
    pub fn of(value: numfmt.Value, spec_text: []const u8) Operands {
        var buf: [512]u8 = undefined;
        const spec = numfmt.Spec.parse(spec_text) orelse return switch (value) {
            .int => |v| fromInt(v),
            .float => |x| blk: {
                const a = @abs(x);
                if (!std.math.isFinite(a) or a >= 1e18) break :blk .{ .i = std.math.maxInt(u64) };
                const shown = std.fmt.bufPrint(&buf, "{d}", .{a}) catch return .{};
                break :blk parse(shown) orelse .{};
            },
        };
        switch (value) {
            .float => |x| if (!std.math.isFinite(x) or @abs(x) >= 1e18) return .{ .i = std.math.maxInt(u64) },
            .int => {},
        }
        // Plain symbols: a point, no grouping, and a percent pattern that is only the number.
        const shown = numfmt.format(&buf, spec, value, .{ .group = "", .percent = "{}" }) catch return .{};
        return parse(shown) orelse .{};
    }
};

/// `n * 10 + digit`, saturating.
fn digitStep(n: u64, digit: u8) u64 {
    const shifted = std.math.mul(u64, n, 10) catch return std.math.maxInt(u64);
    return std.math.add(u64, shifted, digit - '0') catch std.math.maxInt(u64);
}

/// One language's rules: the condition of each category except `other`; an empty text means the language has no such
/// category. The text is CLDR's (`i = 1 and v = 0`).
pub const Rules = struct {
    zero: []const u8 = "",
    one: []const u8 = "",
    two: []const u8 = "",
    few: []const u8 = "",
    many: []const u8 = "",

    /// The rule text of a category, empty when the language has no such category. Always empty for `other`.
    pub fn text(r: Rules, c: Category) []const u8 {
        return switch (c) {
            .zero => r.zero,
            .one => r.one,
            .two => r.two,
            .few => r.few,
            .many => r.many,
            .other => "",
        };
    }

    /// Bit `Category` set for every category the language has; `other` is always set.
    pub fn mask(r: Rules) u8 {
        var m: u8 = 1 << @intFromEnum(Category.other);
        for ([_]Category{ .zero, .one, .two, .few, .many }) |c| {
            if (r.text(c).len != 0) m |= @as(u8, 1) << @intFromEnum(c);
        }
        return m;
    }

    /// Whether every rule text parses.
    pub fn valid(r: Rules) bool {
        for ([_]Category{ .zero, .one, .two, .few, .many }) |c| {
            const t = r.text(c);
            if (t.len != 0 and evaluate(t, .{}) == null) return false;
        }
        return true;
    }

    /// The category a number selects. Rules that do not parse never match, so the result is `other`.
    pub fn select(r: Rules, o: Operands) Category {
        for ([_]Category{ .zero, .one, .two, .few, .many }) |c| {
            const t = r.text(c);
            if (t.len != 0 and (evaluate(t, o) orelse false)) return c;
        }
        return .other;
    }
};

/// Evaluate one CLDR condition. Null when the text is not in the grammar (`or`, `and`, `=`, `!=`, `%`, lists and ranges).
pub fn evaluate(rule: []const u8, o: Operands) ?bool {
    var p: Parser = .{ .s = rule, .o = o };
    const result = p.orCondition();
    p.skip();
    if (p.bad or p.pos != rule.len) return null;
    return result;
}

const Parser = struct {
    s: []const u8,
    o: Operands,
    pos: usize = 0,
    bad: bool = false,

    /// A number that may carry a fraction: the integral operands only match whole numbers (CLDR: `n = 2..4` is false for 2.5).
    const Value = struct { int: u64, whole: bool = true };

    fn skip(p: *Parser) void {
        while (p.pos < p.s.len and p.s[p.pos] == ' ') p.pos += 1;
    }

    fn word(p: *Parser, w: []const u8) bool {
        p.skip();
        const rest = p.s[p.pos..];
        if (!std.mem.startsWith(u8, rest, w) or (rest.len > w.len and rest[w.len] != ' ')) return false;
        p.pos += w.len;
        return true;
    }

    fn orCondition(p: *Parser) bool {
        var result = p.andCondition();
        while (p.word("or")) {
            const next = p.andCondition();
            result = result or next;
        }
        return result;
    }

    fn andCondition(p: *Parser) bool {
        var result = p.relation();
        while (p.word("and")) {
            const next = p.relation();
            result = result and next;
        }
        return result;
    }

    fn number(p: *Parser) u64 {
        p.skip();
        const start = p.pos;
        var n: u64 = 0;
        while (p.pos < p.s.len and std.ascii.isDigit(p.s[p.pos])) : (p.pos += 1) {
            n = digitStep(n, p.s[p.pos]);
        }
        if (p.pos == start) p.bad = true;
        return n;
    }

    fn relation(p: *Parser) bool {
        p.skip();
        if (p.pos >= p.s.len) {
            p.bad = true;
            return false;
        }
        var value: Value = switch (p.s[p.pos]) {
            'n' => .{ .int = p.o.i, .whole = p.o.f == 0 },
            'i' => .{ .int = p.o.i },
            'v' => .{ .int = p.o.v },
            'w' => .{ .int = p.o.w },
            'f' => .{ .int = p.o.f },
            't' => .{ .int = p.o.t },
            'c', 'e' => .{ .int = 0 },
            else => {
                p.bad = true;
                return false;
            },
        };
        p.pos += 1;
        p.skip();
        if (p.pos < p.s.len and p.s[p.pos] == '%') {
            p.pos += 1;
            const m = p.number();
            if (m == 0) p.bad = true else value.int %= m;
        }
        p.skip();
        var negate = false;
        if (std.mem.startsWith(u8, p.s[p.pos..], "!=")) {
            negate = true;
            p.pos += 2;
        } else if (p.pos < p.s.len and p.s[p.pos] == '=') {
            p.pos += 1;
        } else {
            p.bad = true;
            return false;
        }
        var matched = false;
        while (true) {
            const lo = p.number();
            var hi = lo;
            if (std.mem.startsWith(u8, p.s[p.pos..], "..")) {
                p.pos += 2;
                hi = p.number();
            }
            if (value.whole and value.int >= lo and value.int <= hi) matched = true;
            p.skip();
            if (p.pos < p.s.len and p.s[p.pos] == ',') p.pos += 1 else break;
            if (p.bad) break;
        }
        return matched != negate;
    }
};

test "rules select the category CLDR defines" {
    const t = std.testing;
    const english: Rules = .{ .one = "i = 1 and v = 0" };
    try t.expectEqual(Category.one, english.select(.fromInt(1)));
    try t.expectEqual(Category.other, english.select(.fromInt(0)));
    try t.expectEqual(Category.other, english.select(.fromInt(2)));
    // 1.0 shows a fraction digit, so English says "1.0 apples".
    try t.expectEqual(Category.other, english.select(Operands.parse("1.0").?));
    try t.expectEqual(Category.other, english.select(Operands.of(.{ .int = 1 }, "F1")));
    try t.expectEqual(Category.one, english.select(Operands.of(.{ .float = 1.0 }, "")));

    const russian: Rules = .{
        .one = "v = 0 and i % 10 = 1 and i % 100 != 11",
        .few = "v = 0 and i % 10 = 2..4 and i % 100 != 12..14",
        .many = "v = 0 and i % 10 = 0 or v = 0 and i % 10 = 5..9 or v = 0 and i % 100 = 11..14",
    };
    try t.expectEqual(Category.one, russian.select(.fromInt(21)));
    try t.expectEqual(Category.few, russian.select(.fromInt(22)));
    try t.expectEqual(Category.many, russian.select(.fromInt(12)));
    try t.expectEqual(Category.many, russian.select(.fromInt(100)));
    try t.expectEqual(Category.other, russian.select(Operands.parse("1.5").?));
    try t.expectEqual(Category.few, russian.select(.fromInt(-3)));

    // A whole-number range does not match a fraction: Polish-style `n = 2..4` is false for 2.5.
    try t.expectEqual(@as(?bool, false), evaluate("n = 2..4", Operands.parse("2.5").?));
    try t.expectEqual(@as(?bool, true), evaluate("n = 2..4", Operands.parse("2.0").?));
    try t.expectEqual(@as(?bool, true), evaluate("n != 2..4", Operands.parse("2.5").?));
    try t.expectEqual(@as(?bool, true), evaluate("n = 0..1 or n = 11..99", .fromInt(50)));
}

test "operands follow CLDR" {
    const t = std.testing;
    const o = Operands.parse("1234.5600").?;
    try t.expectEqual(@as(u64, 1234), o.i);
    try t.expectEqual(@as(u8, 4), o.v);
    try t.expectEqual(@as(u8, 2), o.w);
    try t.expectEqual(@as(u64, 5600), o.f);
    try t.expectEqual(@as(u64, 56), o.t);
    const zero = Operands.parse("0.00").?;
    try t.expectEqual(@as(u8, 2), zero.v);
    try t.expectEqual(@as(u8, 0), zero.w);
    try t.expectEqual(@as(u64, 0), zero.t);
    try t.expect(Operands.parse("") == null and Operands.parse(".5") == null and Operands.parse("1.") == null and Operands.parse("1a") == null);
    // A float shows its shortest form, or the specifier's digits.
    const half = Operands.of(.{ .float = 2.5 }, "");
    try t.expectEqual(@as(u8, 1), half.v);
    try t.expectEqual(@as(u8, 2), Operands.of(.{ .float = 2.0 }, "F2").v);
    try t.expectEqual(@as(u64, 4), Operands.of(.{ .int = 3 }, "O1").i);
    // The number as shown: a percent is times 100, and D and O round a float to an integer first.
    const english: Rules = .{ .one = "i = 1 and v = 0" };
    try t.expectEqual(Category.one, english.select(Operands.of(.{ .float = 0.01 }, "P")));
    try t.expectEqual(Category.other, english.select(Operands.of(.{ .float = 0.5 }, "P")));
    try t.expectEqual(@as(u64, 50), Operands.of(.{ .float = 0.5 }, "P").i);
    try t.expectEqual(@as(u8, 1), Operands.of(.{ .float = 0.015 }, "P").v);
    try t.expectEqual(@as(u64, 100), Operands.of(.{ .int = 1 }, "P").i);
    try t.expectEqual(@as(u64, 7), Operands.of(.{ .float = 6.6 }, "D3").i);
    try t.expectEqual(@as(u64, 2), Operands.of(.{ .float = 1.2 }, "O1").i);
    try t.expectEqual(@as(u8, 0), Operands.of(.{ .float = 1.2 }, "O1").v);
    try t.expectEqual(@as(u64, 12345), Operands.of(.{ .float = 12345.0 }, "N").i);
    try t.expectEqual(@as(u8, 1), Operands.of(.{ .float = 12345.0 }, "N1").v);
    try t.expectEqual(@as(u64, 3), Operands.of(.{ .float = -3.0 }, "").i);
    try t.expectEqual(std.math.maxInt(u64), Operands.of(.{ .float = std.math.inf(f64) }, "").i);
}

test "a malformed rule does not match and does not validate" {
    const t = std.testing;
    try t.expect(evaluate("i = ", .{}) == null);
    try t.expect(evaluate("x = 1", .{}) == null);
    try t.expect(evaluate("i % 0 = 1", .{}) == null);
    try t.expect(evaluate("i = 1 and", .{}) == null);
    try t.expect(evaluate("i = 1 or", .{}) == null);
    try t.expect(!(Rules{ .one = "i == 1" }).valid());
    try t.expect((Rules{ .one = "i = 1,2..3" }).valid());
    try t.expectEqual(Category.other, (Rules{ .one = "garbage" }).select(.fromInt(1)));
}
