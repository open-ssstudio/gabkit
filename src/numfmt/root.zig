//! gk_numfmt: locale-aware number formatting for GabKit rich-text and localization arguments (`{n:SPEC}`).
//!
//! std-only, deterministic and allocation-free: a result is written into a caller buffer, with no libc locale and
//! no platform call. Floats are rounded on their exact binary value written out in decimal (half away from zero),
//! with integer arithmetic only, so the same value always prints the same text on every target.
//! The grammar and the rules are in docs/formats/rich-text.md ("Number specifiers").

const std = @import("std");

pub const Symbols = struct {
    /// The decimal separator; never empty.
    decimal: []const u8 = ".",
    /// The thousands separator of `N`; empty means no grouping.
    group: []const u8 = ",",
    /// The percent pattern: text around exactly one `{}`, which stands for the number.
    percent: []const u8 = "{}%",

    pub const separator_max = 8;
    pub const percent_max = 16;
    /// Separates the three fields in a blob's single pool string (the baker rejects control characters in a field).
    pub const field_separator = '\x1f';

    pub const default: Symbols = .{};

    pub fn isDefault(s: Symbols) bool {
        const d: Symbols = .{};
        return std.mem.eql(u8, s.decimal, d.decimal) and std.mem.eql(u8, s.group, d.group) and std.mem.eql(u8, s.percent, d.percent);
    }

    /// Why the symbols cannot be used, or null when they are valid.
    pub fn problem(s: Symbols) ?[]const u8 {
        for ([_][]const u8{ s.decimal, s.group, s.percent }) |field| {
            if (!std.unicode.utf8ValidateSlice(field)) return "is not valid UTF-8";
            for (field) |c| if (c < 0x20 or c == 0x7f) return "contains a control character";
            for (field) |c| if (c >= '0' and c <= '9') return "contains a digit";
            // C1 controls are U+0080..U+009F, encoded C2 80..C2 9F.
            for (field, 0..) |c, i| if (c == 0xc2 and i + 1 < field.len and field[i + 1] >= 0x80 and field[i + 1] <= 0x9f)
                return "contains a control character";
        }
        if (std.mem.eql(u8, s.decimal, s.group)) return "decimal and group must differ";
        if (s.decimal.len == 0) return "decimal must not be empty";
        if (s.decimal.len > separator_max or s.group.len > separator_max) return "a separator is longer than 8 bytes";
        if (s.percent.len > percent_max) return "the percent pattern is longer than 16 bytes";
        const at = std.mem.indexOf(u8, s.percent, "{}") orelse return "the percent pattern needs one {}";
        const rest = s.percent[at + 2 ..];
        if (std.mem.indexOf(u8, rest, "{}") != null) return "the percent pattern has more than one {}";
        if (std.mem.indexOfAny(u8, s.percent[0..at], "{}") != null or std.mem.indexOfAny(u8, rest, "{}") != null)
            return "the percent pattern may only use braces in its {}";
        return null;
    }

    /// The blob encoding: decimal, group and percent joined by `field_separator`. `out` needs at most 34 bytes.
    pub fn encode(s: Symbols, out: []u8) []u8 {
        const parts = [_][]const u8{ s.decimal, field_separator_str, s.group, field_separator_str, s.percent };
        var n: usize = 0;
        for (parts) |p| {
            @memcpy(out[n..][0..p.len], p);
            n += p.len;
        }
        return out[0..n];
    }

    const field_separator_str: []const u8 = &.{field_separator};

    /// Read `encode`'s output; null when it is malformed or `problem` is set. An empty string is the default.
    pub fn decode(bytes: []const u8) ?Symbols {
        if (bytes.len == 0) return .{};
        const first = std.mem.indexOfScalar(u8, bytes, field_separator) orelse return null;
        const second = std.mem.indexOfScalarPos(u8, bytes, first + 1, field_separator) orelse return null;
        const s: Symbols = .{ .decimal = bytes[0..first], .group = bytes[first + 1 .. second], .percent = bytes[second + 1 ..] };
        return if (s.problem() == null) s else null;
    }
};

/// A parsed specifier: `F<d>`, `P`, `P<d>`, `N`, `N<d>`, `D<w>` or `O<k>`. ASCII, case-sensitive.
pub const Spec = struct {
    kind: Kind,
    /// Decimals for `F`, `P` and `N`; the width for `D`.
    digits: u8 = 0,
    /// A bare `P`: up to six decimals with trailing zeros trimmed.
    trim: bool = false,
    /// The `k` of `O<k>`.
    offset: i32 = 0,

    pub const Kind = enum { fixed, percent, number, pad, offset };
    /// The longest specifier text (`O-999999999`).
    pub const max_len = 11;
    pub const max_decimals = 6;

    /// Null when `text` is not in the grammar. The text is the part after the colon, without the braces.
    pub fn parse(text: []const u8) ?Spec {
        if (text.len == 0 or text.len > max_len) return null;
        const rest = text[1..];
        switch (text[0]) {
            'F' => return if (singleDigit(rest, 0, max_decimals)) |d| .{ .kind = .fixed, .digits = d } else null,
            'N' => {
                if (rest.len == 0) return .{ .kind = .number };
                return if (singleDigit(rest, 0, max_decimals)) |d| .{ .kind = .number, .digits = d } else null;
            },
            'P' => {
                if (rest.len == 0) return .{ .kind = .percent, .digits = max_decimals, .trim = true };
                return if (singleDigit(rest, 0, max_decimals)) |d| .{ .kind = .percent, .digits = d } else null;
            },
            'D' => return if (singleDigit(rest, 1, 9)) |w| .{ .kind = .pad, .digits = w } else null,
            'O' => {
                const negative = rest.len != 0 and rest[0] == '-';
                const digits = rest[@intFromBool(negative)..];
                if (digits.len == 0 or digits.len > 9 or (digits[0] == '0' and (digits.len > 1 or negative))) return null;
                var k: i32 = 0;
                for (digits) |c| {
                    if (!std.ascii.isDigit(c)) return null;
                    k = k * 10 + (c - '0');
                }
                return .{ .kind = .offset, .offset = if (negative) -k else k };
            },
            else => return null,
        }
    }

    fn singleDigit(text: []const u8, lo: u8, hi: u8) ?u8 {
        if (text.len != 1 or !std.ascii.isDigit(text[0])) return null;
        const d = text[0] - '0';
        return if (d >= lo and d <= hi) d else null;
    }

    /// `D` and `O` apply to integers only; the other kinds take an int or a float.
    pub fn integerOnly(s: Spec) bool {
        return s.kind == .pad or s.kind == .offset;
    }
};

pub const SlotText = struct {
    index: u8,
    /// The byte length of the whole `{n}` or `{n:SPEC}`.
    len: usize,
    /// The text after the colon; empty for `{n}`.
    spec: []const u8,
};

/// The argument slot at the start of `s`, if it is well formed: `{n}` (n is one digit) or `{n:SPEC}` with a valid SPEC.
/// The one scanner for slots, shared by the rich-text parser and the catalog.
pub fn slotAt(s: []const u8) ?SlotText {
    if (s.len < 3 or s[0] != '{' or !std.ascii.isDigit(s[1])) return null;
    if (s[2] == '}') return .{ .index = s[1] - '0', .len = 3, .spec = "" };
    if (s[2] != ':') return null;
    const close = std.mem.indexOfScalarPos(u8, s[0..@min(s.len, 4 + Spec.max_len)], 3, '}') orelse return null;
    const spec = s[3..close];
    if (Spec.parse(spec) == null) return null;
    return .{ .index = s[1] - '0', .len = close + 1, .spec = spec };
}

pub const Value = union(enum) { int: i64, float: f64 };
pub const Error = error{NoSpaceLeft};

/// Format `value` with `spec` and the locale `symbols` into `out`; the result is a slice of `out`.
///
/// - `F<d>` fixed decimals; `N<d>` the same with grouped thousands; `P<d>` the value times 100 with the locale's percent
///   pattern (a bare `P` trims trailing zeros of up to six decimals). Rounding is half away from zero on the exact value:
///   2.25 `F1` is `2.3`, and 1.005 `F2` is `1.00` because the double nearest 1.005 is just below it.
/// - A result that rounds to zero has no sign: -0.0 and -0.001 `F1` print `0.0`.
/// - `D<w>` zero-pads an integer to `w` digits after its sign; `O<k>` adds `k` (saturating at the i64 limits).
///   A float given to `D` or `O` is first rounded half away from zero to an integer (saturating).
/// - NaN prints `nan` and the infinities `inf` and `-inf`, for every specifier.
/// - An int is exact for `F`, `N` and `P`: no conversion to a float happens.
pub fn format(out: []u8, spec: Spec, value: Value, symbols: Symbols) Error![]u8 {
    switch (value) {
        .float => |v| if (!std.math.isFinite(v)) {
            const text = if (std.math.isNan(v)) "nan" else if (v < 0) "-inf" else "inf";
            if (text.len > out.len) return error.NoSpaceLeft;
            @memcpy(out[0..text.len], text);
            return out[0..text.len];
        },
        .int => {},
    }
    if (spec.integerOnly()) return formatInteger(out, spec, integerOf(value));
    var d: Decimal = undefined;
    switch (value) {
        .int => |v| d.setInt(v),
        .float => |v| d.setFloat(v),
    }
    if (spec.kind == .percent and !d.isZero()) d.point += 2;
    d.round(spec.digits);
    var w: Writer = .{ .out = out };
    var prefix: []const u8 = "";
    var suffix: []const u8 = "";
    if (spec.kind == .percent) {
        // A valid pattern has exactly one `{}`; without one the number follows the whole pattern.
        const at = std.mem.indexOf(u8, symbols.percent, "{}") orelse symbols.percent.len;
        prefix = symbols.percent[0..at];
        suffix = if (at < symbols.percent.len) symbols.percent[at + 2 ..] else "";
    }
    try w.put(prefix);
    if (d.negative and !d.isZero()) try w.put("-");
    const int_digits: usize = if (d.point > 0) @intCast(d.point) else 0;
    if (int_digits == 0) try w.put("0");
    for (0..int_digits) |i| {
        try w.put(&.{d.at(@intCast(i))});
        const left = int_digits - i - 1;
        if (spec.kind == .number and left != 0 and left % 3 == 0) try w.put(symbols.group);
    }
    var decimals: usize = spec.digits;
    if (spec.trim) while (decimals > 0 and d.at(d.point + @as(i32, @intCast(decimals)) - 1) == '0') : (decimals -= 1) {};
    if (decimals != 0) {
        try w.put(symbols.decimal);
        for (0..decimals) |i| try w.put(&.{d.at(d.point + @as(i32, @intCast(i)))});
    }
    try w.put(suffix);
    return w.done();
}

fn integerOf(value: Value) i64 {
    return switch (value) {
        .int => |v| v,
        .float => |v| blk: {
            const r = std.math.round(v);
            if (r >= 9223372036854775807.0) break :blk std.math.maxInt(i64);
            if (r <= -9223372036854775808.0) break :blk std.math.minInt(i64);
            break :blk @intFromFloat(r);
        },
    };
}

fn formatInteger(out: []u8, spec: Spec, v: i64) Error![]u8 {
    switch (spec.kind) {
        .offset => return std.fmt.bufPrint(out, "{d}", .{v +| spec.offset}) catch error.NoSpaceLeft,
        .pad => {
            var w: Writer = .{ .out = out };
            if (v < 0) try w.put("-");
            var buf: [20]u8 = undefined;
            const digits = std.fmt.bufPrint(&buf, "{d}", .{@abs(v)}) catch unreachable;
            for (0..@as(usize, spec.digits) -| digits.len) |_| try w.put("0");
            try w.put(digits);
            return w.done();
        },
        else => unreachable,
    }
}

const Writer = struct {
    out: []u8,
    n: usize = 0,

    fn put(w: *Writer, bytes: []const u8) Error!void {
        if (bytes.len > w.out.len - w.n) return error.NoSpaceLeft;
        @memcpy(w.out[w.n..][0..bytes.len], bytes);
        w.n += bytes.len;
    }

    fn done(w: *Writer) []u8 {
        return w.out[0..w.n];
    }
};

/// The exact decimal expansion of a number: `digits[0..len]` with the decimal point `point` digits from the left
/// (`point` may be negative or exceed `len`; the missing digits are zeros).
const Decimal = struct {
    /// 5^1074 times a 53-bit mantissa has 767 digits.
    const max_digits = 800;
    digits: [max_digits]u8,
    len: usize,
    point: i32,
    negative: bool,

    fn at(d: *const Decimal, index: i32) u8 {
        if (index < 0 or index >= d.len) return '0';
        return d.digits[@intCast(index)];
    }

    fn isZero(d: *const Decimal) bool {
        for (d.digits[0..d.len]) |c| if (c != '0') return false;
        return true;
    }

    fn setInt(d: *Decimal, v: i64) void {
        d.negative = v < 0;
        var buf: [20]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d}", .{@abs(v)}) catch unreachable;
        @memcpy(d.digits[0..text.len], text);
        d.len = text.len;
        d.point = @intCast(text.len);
    }

    const base = 1_000_000_000;
    const word_count = 88;

    fn setFloat(d: *Decimal, v: f64) void {
        const bits: u64 = @bitCast(v);
        d.negative = bits >> 63 != 0;
        const exp_bits: u32 = @intCast((bits >> 52) & 0x7ff);
        const frac = bits & ((@as(u64, 1) << 52) - 1);
        var m: u64 = if (exp_bits == 0) frac else frac | (@as(u64, 1) << 52);
        var e: i32 = if (exp_bits == 0) -1074 else @as(i32, @intCast(exp_bits)) - 1075;
        if (m == 0) return d.setInt(0);
        while (m & 1 == 0 and e < 0) {
            m >>= 1;
            e += 1;
        }
        // The value is m * 2^e; for e < 0 that is m * 5^-e / 10^-e, so the digits are those of an integer.
        var words: [word_count]u32 = undefined;
        var n: usize = 0;
        var rest = m;
        while (rest != 0) : (n += 1) {
            words[n] = @intCast(rest % base);
            rest /= base;
        }
        var left: u32 = @abs(e);
        const factor_base: u64 = if (e > 0) 2 else 5;
        const chunk_max: u32 = if (e > 0) 29 else 13;
        while (left != 0) {
            const chunk = @min(left, chunk_max);
            left -= chunk;
            const factor = std.math.pow(u64, factor_base, chunk);
            var carry: u64 = 0;
            for (words[0..n]) |*word| {
                const product = @as(u64, word.*) * factor + carry;
                word.* = @intCast(product % base);
                carry = product / base;
            }
            while (carry != 0) : (n += 1) {
                words[n] = @intCast(carry % base);
                carry /= base;
            }
        }
        var len: usize = 0;
        var i = n;
        while (i > 0) {
            i -= 1;
            var chunk: [9]u8 = undefined;
            var w = words[i];
            for (0..9) |j| {
                chunk[8 - j] = '0' + @as(u8, @intCast(w % 10));
                w /= 10;
            }
            const skip: usize = if (i == n - 1) std.mem.indexOfNone(u8, &chunk, "0").? else 0;
            @memcpy(d.digits[len..][0 .. 9 - skip], chunk[skip..]);
            len += 9 - skip;
        }
        d.len = len;
        d.point = @as(i32, @intCast(len)) + (if (e < 0) e else 0);
    }

    /// Round half away from zero to `decimals` fractional digits. The exact expansion is known, so the next digit
    /// decides: five or more rounds the magnitude up.
    fn round(d: *Decimal, decimals: u8) void {
        const kept = d.point + decimals;
        if (kept >= @as(i32, @intCast(d.len))) return;
        if (kept < 0) {
            d.len = 0;
            return;
        }
        const keep: usize = @intCast(kept);
        const up = d.digits[keep] >= '5';
        d.len = keep;
        if (!up) return;
        var i = d.len;
        while (i > 0) {
            i -= 1;
            if (d.digits[i] == '9') {
                d.digits[i] = '0';
            } else {
                d.digits[i] += 1;
                return;
            }
        }
        // Carried out of the first digit (or there were none): a new leading one.
        std.mem.copyBackwards(u8, d.digits[1 .. d.len + 1], d.digits[0..d.len]);
        d.digits[0] = '1';
        d.len += 1;
        d.point += 1;
    }
};

const t = std.testing;

fn run(spec_text: []const u8, value: Value, symbols: Symbols) ![]const u8 {
    const S = struct {
        var buf: [1200]u8 = undefined;
    };
    return format(&S.buf, Spec.parse(spec_text).?, value, symbols);
}

fn expectFmt(expected: []const u8, spec_text: []const u8, value: Value) !void {
    try t.expectEqualStrings(expected, try run(spec_text, value, .{}));
}

const de: Symbols = .{ .decimal = ",", .group = ".", .percent = "{} %" };
const fr: Symbols = .{ .decimal = ",", .group = "\u{202f}", .percent = "{}\u{202f}%" };
const tr: Symbols = .{ .decimal = ",", .group = ".", .percent = "%{}" };

test "specifier grammar" {
    try t.expectEqual(Spec{ .kind = .fixed, .digits = 3 }, Spec.parse("F3").?);
    try t.expectEqual(Spec{ .kind = .percent, .digits = 6, .trim = true }, Spec.parse("P").?);
    try t.expectEqual(Spec{ .kind = .percent, .digits = 1 }, Spec.parse("P1").?);
    try t.expectEqual(Spec{ .kind = .number }, Spec.parse("N").?);
    try t.expectEqual(Spec{ .kind = .number, .digits = 2 }, Spec.parse("N2").?);
    try t.expectEqual(Spec{ .kind = .pad, .digits = 3 }, Spec.parse("D3").?);
    try t.expectEqual(Spec{ .kind = .offset, .offset = 2 }, Spec.parse("O2").?);
    try t.expectEqual(Spec{ .kind = .offset, .offset = -12 }, Spec.parse("O-12").?);
    try t.expectEqual(Spec{ .kind = .offset, .offset = 0 }, Spec.parse("O0").?);
    try t.expectEqual(Spec{ .kind = .offset, .offset = 999999999 }, Spec.parse("O999999999").?);
    try t.expectEqual(Spec{ .kind = .offset, .offset = -999999999 }, Spec.parse("O-999999999").?);
    for ([_][]const u8{
        "", "F", "F7", "F10", "Fx", "f1", "p", "n1", "P7", "N7", "D", "D0", "D10", "D03", "O", "O-", "O+2", "O02", "O-0", "O1000000000",
        "Q", "F 1", "1", ":", "F-1", "O2x",
    }) |bad| try t.expect(Spec.parse(bad) == null);
    try t.expect(Spec.parse("D3").?.integerOnly() and Spec.parse("O1").?.integerOnly());
    try t.expect(!Spec.parse("F1").?.integerOnly() and !Spec.parse("P").?.integerOnly() and !Spec.parse("N").?.integerOnly());
}

test "F rounds half away from zero on the exact value" {
    try expectFmt("2.3", "F1", .{ .float = 2.25 });
    try expectFmt("-2.3", "F1", .{ .float = -2.25 });
    try expectFmt("2.2", "F1", .{ .float = 2.2499 });
    try expectFmt("3", "F0", .{ .float = 2.5 });
    try expectFmt("-3", "F0", .{ .float = -2.5 });
    try expectFmt("1", "F0", .{ .float = 0.5 });
    try expectFmt("0", "F0", .{ .float = 0.4999999 });
    try expectFmt("0.13", "F2", .{ .float = 0.125 });
    // The double nearest 1.005 is 1.00499999999999989..., so the exact value rounds down.
    try expectFmt("1.00", "F2", .{ .float = 1.005 });
    try expectFmt("1.01", "F2", .{ .float = 1.0050000000000001 });
    try expectFmt("10.0", "F1", .{ .float = 9.96 });
    try expectFmt("1000", "F0", .{ .float = 999.5 });
    try expectFmt("0.10", "F2", .{ .float = 0.1 });
    try expectFmt("0.100000", "F6", .{ .float = 0.1 });
    try expectFmt("0.0", "F1", .{ .float = 0.04 });
    try expectFmt("0.1", "F1", .{ .float = 0.05000000000000000277 });
    try expectFmt("0.00", "F2", .{ .float = 0.001 });
    try expectFmt("123456789.12", "F2", .{ .float = 123456789.123456 });
    try expectFmt("5.00", "F2", .{ .float = 5 });
}

test "negative zero and values that round to zero have no sign" {
    try expectFmt("0", "F0", .{ .float = -0.0 });
    try expectFmt("0.0", "F1", .{ .float = -0.0 });
    try expectFmt("0.0", "F1", .{ .float = -0.04 });
    try expectFmt("-0.1", "F1", .{ .float = -0.05000000000000000277 });
    try expectFmt("0", "N", .{ .float = -0.4 });
    try expectFmt("0", "D1", .{ .float = -0.0 });
    try expectFmt("0%", "P", .{ .float = -0.0 });
    try t.expectEqualStrings("0 %", try run("P", .{ .float = -0.0 }, de));
}

test "large and tiny floats are exact" {
    try expectFmt("1000000000000000000000.0", "F1", .{ .float = 1e21 });
    try expectFmt("99999999999999991611392", "F0", .{ .float = 1e23 });
    try expectFmt("9007199254740993", "F0", .{ .int = 9007199254740993 });
    try expectFmt("0.000000", "F6", .{ .float = 5e-324 });
    try expectFmt("0.000000", "F6", .{ .float = 2.2250738585072014e-308 });
    try expectFmt("0.000002", "F6", .{ .float = 0.0000015 });
    try expectFmt("0.000000", "F6", .{ .float = 0.0000005 });
    try expectFmt("0.000000", "F6", .{ .float = 0.00000049999 });
    const max = try run("F0", .{ .float = std.math.floatMax(f64) }, .{});
    try t.expectEqual(@as(usize, 309), max.len);
    try t.expect(std.mem.startsWith(u8, max, "17976931348623157081452742373170435679807056752584499659891747680315726078002853876058955863276687817154045895351438246423432132688946418276846754670353751698604991057655128207624549009038932894407586850845513394230458323690322294816580855933212334827479782620414472316873817718091929988125040402618412485836"));
    try t.expect(std.mem.endsWith(u8, max, "858368"));
    const grouped = try run("N0", .{ .float = std.math.floatMax(f64) }, .{});
    try t.expectEqual(@as(usize, 309 + 102), grouped.len);
    var small: [8]u8 = undefined;
    try t.expectError(error.NoSpaceLeft, format(&small, Spec.parse("F0").?, .{ .float = 1e300 }, .{}));
    try t.expectError(error.NoSpaceLeft, format(&small, Spec.parse("F2").?, .{ .float = 1234567.0 }, .{}));
}

test "NaN and infinity have fixed text for every specifier" {
    for ([_][]const u8{ "F2", "P", "N1", "D3", "O2" }) |spec| {
        try expectFmt("nan", spec, .{ .float = std.math.nan(f64) });
        try expectFmt("inf", spec, .{ .float = std.math.inf(f64) });
        try expectFmt("-inf", spec, .{ .float = -std.math.inf(f64) });
    }
}

test "N groups thousands with the locale's separators" {
    try expectFmt("12,345.6", "N1", .{ .float = 12345.6 });
    try expectFmt("12,346", "N", .{ .float = 12345.6 });
    try expectFmt("1,000,000", "N", .{ .int = 1000000 });
    try expectFmt("999", "N", .{ .int = 999 });
    try expectFmt("1,000", "N", .{ .int = 1000 });
    try expectFmt("-1,234.50", "N2", .{ .float = -1234.5 });
    try expectFmt("1,000", "N", .{ .float = 999.5 });
    try expectFmt("0.50", "N2", .{ .float = 0.5 });
    try expectFmt("-9,223,372,036,854,775,808", "N", .{ .int = std.math.minInt(i64) });
    try t.expectEqualStrings("12.345,6", try run("N1", .{ .float = 12345.6 }, de));
    try t.expectEqualStrings("1\u{202f}234\u{202f}567,00", try run("N2", .{ .int = 1234567 }, fr));
    try t.expectEqualStrings("12345,6", try run("N1", .{ .float = 12345.6 }, .{ .decimal = ",", .group = "" }));
}

test "P multiplies by 100 and applies the locale's percent pattern" {
    try expectFmt("25%", "P", .{ .float = 0.25 });
    try expectFmt("25.5%", "P", .{ .float = 0.255 });
    try expectFmt("12.345678%", "P", .{ .float = 0.12345678 });
    try expectFmt("7%", "P", .{ .float = 0.07 });
    try expectFmt("28.5%", "P1", .{ .float = 0.285 });
    try expectFmt("25.0%", "P1", .{ .float = 0.25 });
    try expectFmt("25%", "P0", .{ .float = 0.254 });
    try expectFmt("26%", "P0", .{ .float = 0.255 });
    try expectFmt("100%", "P", .{ .int = 1 });
    try expectFmt("-50%", "P", .{ .float = -0.5 });
    try expectFmt("0%", "P", .{ .float = 0 });
    try expectFmt("150%", "P0", .{ .float = 1.5 });
    try expectFmt("0.01%", "P2", .{ .float = 0.0001 });
    try expectFmt("1234567.89%", "P2", .{ .float = 12345.6789 });
    try t.expectEqualStrings("25 %", try run("P", .{ .float = 0.25 }, de));
    try t.expectEqualStrings("25,5 %", try run("P", .{ .float = 0.255 }, de));
    try t.expectEqualStrings("25,5\u{202f}%", try run("P1", .{ .float = 0.255 }, fr));
    try t.expectEqualStrings("%25", try run("P", .{ .float = 0.25 }, tr));
    try t.expectEqualStrings("%-12,5", try run("P1", .{ .float = -0.125 }, tr));
}

test "D pads with zeros after the sign and O adds an offset" {
    try expectFmt("007", "D3", .{ .int = 7 });
    try expectFmt("-007", "D3", .{ .int = -7 });
    try expectFmt("12345", "D3", .{ .int = 12345 });
    try expectFmt("0", "D1", .{ .int = 0 });
    try expectFmt("000000000", "D9", .{ .int = 0 });
    try expectFmt("-9223372036854775808", "D3", .{ .int = std.math.minInt(i64) });
    try expectFmt("009", "D3", .{ .float = 8.5 });
    try expectFmt("9", "O2", .{ .int = 7 });
    try expectFmt("5", "O-2", .{ .int = 7 });
    try expectFmt("-1", "O-2", .{ .int = 1 });
    try expectFmt("7", "O0", .{ .int = 7 });
    try expectFmt("9223372036854775807", "O5", .{ .int = std.math.maxInt(i64) });
    try expectFmt("-9223372036854775808", "O-5", .{ .int = std.math.minInt(i64) });
    try expectFmt("9", "O1", .{ .float = 7.5 });
    try expectFmt("9223372036854775807", "D1", .{ .float = 1e30 });
}

test "an int is formatted exactly, with no float conversion" {
    try expectFmt("5.00", "F2", .{ .int = 5 });
    try expectFmt("-9223372036854775808.0", "F1", .{ .int = std.math.minInt(i64) });
    try expectFmt("9223372036854775807", "F0", .{ .int = std.math.maxInt(i64) });
    try t.expectEqualStrings("1.234,00", try run("N2", .{ .int = 1234 }, de));
}

test "symbols validate, encode and decode" {
    try t.expect((Symbols{}).problem() == null);
    try t.expect(de.problem() == null and fr.problem() == null and tr.problem() == null);
    try t.expect((Symbols{ .decimal = "" }).problem() != null);
    try t.expect((Symbols{ .percent = "%" }).problem() != null);
    try t.expect((Symbols{ .percent = "{}{}" }).problem() != null);
    try t.expect((Symbols{ .percent = "{ {}" }).problem() != null);
    try t.expect((Symbols{ .percent = "{}%}" }).problem() != null);
    try t.expect((Symbols{ .group = "\x1f" }).problem() != null);
    try t.expect((Symbols{ .group = "\u{85}" }).problem() != null);
    try t.expect((Symbols{ .decimal = "\u{a0}" }).problem() == null);
    try t.expect((Symbols{ .decimal = "," }).problem() != null); // equals the default group
    try t.expect((Symbols{ .decimal = ",", .group = "," }).problem() != null);
    try t.expect((Symbols{ .group = "1" }).problem() != null);
    try t.expect((Symbols{ .percent = "{}0%" }).problem() != null);
    try t.expect((Symbols{ .decimal = "123456789" }).problem() != null);
    try t.expect((Symbols{ .percent = "\xff{}" }).problem() != null);
    try t.expect((Symbols{}).isDefault() and !de.isDefault());
    var buf: [40]u8 = undefined;
    for ([_]Symbols{ .{}, de, fr, tr, .{ .group = "" } }) |s| {
        const bytes = s.encode(&buf);
        const back = Symbols.decode(bytes).?;
        try t.expectEqualStrings(s.decimal, back.decimal);
        try t.expectEqualStrings(s.group, back.group);
        try t.expectEqualStrings(s.percent, back.percent);
    }
    try t.expect(Symbols.decode("").?.isDefault());
    try t.expect(Symbols.decode(",") == null);
    try t.expect(Symbols.decode(",\x1f.") == null);
    try t.expect(Symbols.decode(",\x1f.\x1fno braces") == null);
}

test "slots: {n} and {n:SPEC}" {
    const plain = slotAt("{3}x").?;
    try t.expectEqual(@as(u8, 3), plain.index);
    try t.expectEqual(@as(usize, 3), plain.len);
    try t.expectEqualStrings("", plain.spec);
    const spec = slotAt("{0:P1} rest").?;
    try t.expectEqual(@as(usize, 6), spec.len);
    try t.expectEqualStrings("P1", spec.spec);
    try t.expectEqualStrings("O-999999999", slotAt("{9:O-999999999}").?.spec);
    for ([_][]const u8{ "", "{", "{0", "{a}", "{10}", "{0:}", "{0:Q}", "{0:F9}", "{0:F1", "{0 }", "{0:F1 }", "{0:O1000000000}", "{0:P}}x"[0..4], "0}" }) |bad|
        try t.expect(slotAt(bad) == null);
}
