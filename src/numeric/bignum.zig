//! Idle-game short number format: `1.5K`, `3.2M`, `7B`, `12T`, then two-letter suffixes `aa`, `ab`, ...
//!
//! Rules (GabKit's own; GabCore's quirks are dropped):
//! - Suffix per power of 1000: 0 none, 1 `K`, 2 `M`, 3 `B`, 4 `T`, then group g >= 5 is two lowercase letters,
//!   index `g - 5` read as base 26 (`aa` = 1e15, `ab` = 1e18, ..., `az`, `ba`, ...). The table is 26 * 26 = 676
//!   suffixes, up to 1e2042, past `f64`'s 1e308. No letter pair is skipped (GabCore skipped "dd").
//! - Below 1000 the value prints as a plain integer, truncated toward zero (`12.75` -> `12`). From 1000 up it
//!   abbreviates (GabCore abbreviated only from 1e4 for floats, and from 1e3 for u32).
//! - Truncation, never rounding: `999_999` -> `999.99K` with 2 decimals. Floats are truncated on their shortest
//!   round-trip decimal digits, so `12.34K` stays `12.34K` and `999.9999999999999` stays `999`.
//! - `decimals` fractional digits (default 2) follow the abbreviated number; trailing zeros are trimmed
//!   (`1.5K`, `1K`) unless `trim_zeros` is false.
//! - A negative value gets `-`, except when it truncates to `0` (no `-0`).
//! - Non-finite floats print `NaN`, `inf`, `-inf`.
//! - No exponent cap: every finite `f64` and every `u128`/`i128` formats.
//!
//! No allocation; output goes to the caller's buffer.

const std = @import("std");

pub const Options = struct {
    /// Fractional digits after an abbreviated number (not used below 1000).
    decimals: u8 = 2,
    trim_zeros: bool = true,
};

/// A buffer this long fits any output with `decimals <= 9`.
pub const max_len = 32;

/// `value` is any integer or float type up to 128 / 64 bits wide (comptime literals included).
pub fn format(buf: []u8, value: anytype, opts: Options) error{CapacityExceeded}![]u8 {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .comptime_int => return if (value < 0) format(buf, @as(i128, value), opts) else format(buf, @as(u128, value), opts),
        .comptime_float => return format(buf, @as(f64, value), opts),
        .int => {
            var tmp: [48]u8 = undefined;
            const abs = @abs(value);
            const digits = std.fmt.bufPrint(&tmp, "{d}", .{abs}) catch unreachable;
            return compose(buf, value < 0, digits, @intCast(digits.len - 1), opts);
        },
        .float => |f| {
            comptime std.debug.assert(f.bits <= 64);
            if (std.math.isNan(value)) return copy(buf, "NaN");
            if (std.math.isInf(value)) return copy(buf, if (value < 0) "-inf" else "inf");
            // Scientific text with the shortest round-trip digits: "d[.ddd]e[-]x".
            var tmp: [64]u8 = undefined;
            var w = std.Io.Writer.fixed(&tmp);
            w.print("{e}", .{@abs(value)}) catch unreachable;
            const text = w.buffered();
            const e_at = std.mem.indexOfScalar(u8, text, 'e').?;
            var dig: [40]u8 = undefined;
            var n: usize = 0;
            for (text[0..e_at]) |c| {
                if (c == '.') continue;
                dig[n] = c;
                n += 1;
            }
            const exp = std.fmt.parseInt(i32, text[e_at + 1 ..], 10) catch unreachable;
            return compose(buf, std.math.signbit(value), dig[0..n], exp, opts);
        },
        else => @compileError("bignum.format: unsupported type " ++ @typeName(T)),
    }
}

/// `digits` are the significant decimal digits `d1 d2 d3 ...` of |value| (just "0" for zero) and `exp` is the
/// power of ten of `d1`, so |value| = d1.d2d3... * 10^exp.
fn compose(buf: []u8, negative: bool, digits: []const u8, exp: i32, opts: Options) error{CapacityExceeded}![]u8 {
    var out: Out = .{ .buf = buf };
    const is_zero = digits.len == 1 and digits[0] == '0';
    if (is_zero or exp < 3) {
        // Integer part only: exp + 1 leading digits (none when |value| < 1).
        const int_len: usize = if (is_zero or exp < 0) 0 else @intCast(exp + 1);
        const nonzero = !is_zero and int_len > 0;
        if (negative and nonzero) try out.byte('-');
        if (int_len == 0) try out.byte('0') else try out.digits(digits, 0, int_len);
        return out.result();
    }

    const group: usize = @intCast(@divTrunc(exp, 3));
    const lead: usize = @intCast(@mod(exp, 3) + 1);
    if (negative) try out.byte('-');
    try out.digits(digits, 0, lead);

    var frac_len: usize = opts.decimals;
    if (opts.trim_zeros) {
        // Drop trailing zeros: digits past the available ones are zero, so only real digits can survive.
        var keep: usize = 0;
        for (0..frac_len) |i| {
            const at = lead + i;
            if (at < digits.len and digits[at] != '0') keep = i + 1;
        }
        frac_len = keep;
    }
    if (frac_len > 0) {
        try out.byte('.');
        try out.digits(digits, lead, lead + frac_len);
    }
    try out.suffix(group);
    return out.result();
}

const Out = struct {
    buf: []u8,
    len: usize = 0,

    fn byte(o: *Out, c: u8) error{CapacityExceeded}!void {
        if (o.len >= o.buf.len) return error.CapacityExceeded;
        o.buf[o.len] = c;
        o.len += 1;
    }

    /// Digits `from..to` of `digits`, zero for positions past its end.
    fn digits(o: *Out, d: []const u8, from: usize, to: usize) error{CapacityExceeded}!void {
        for (from..to) |i| try o.byte(if (i < d.len) d[i] else '0');
    }

    fn suffix(o: *Out, group: usize) error{CapacityExceeded}!void {
        switch (group) {
            0 => {},
            1 => try o.byte('K'),
            2 => try o.byte('M'),
            3 => try o.byte('B'),
            4 => try o.byte('T'),
            else => {
                const i = group - 5;
                std.debug.assert(i < 26 * 26); // unreachable for f64 and 128-bit integers
                try o.byte('a' + @as(u8, @intCast(i / 26)));
                try o.byte('a' + @as(u8, @intCast(i % 26)));
            },
        }
    }

    fn result(o: *Out) []u8 {
        return o.buf[0..o.len];
    }
};

fn copy(buf: []u8, s: []const u8) error{CapacityExceeded}![]u8 {
    if (s.len > buf.len) return error.CapacityExceeded;
    @memcpy(buf[0..s.len], s);
    return buf[0..s.len];
}

fn expectFmt(expected: []const u8, value: anytype, opts: Options) !void {
    var buf: [max_len]u8 = undefined;
    try std.testing.expectEqualStrings(expected, try format(&buf, value, opts));
}

test "integers and suffix ladder" {
    const o: Options = .{};
    try expectFmt("0", 0, o);
    try expectFmt("999", 999, o);
    try expectFmt("1K", 1000, o);
    try expectFmt("1.5K", 1500, o);
    try expectFmt("1.23K", 1234, o);
    try expectFmt("12.34K", 12_345, o);
    try expectFmt("999.99K", 999_999, o);
    try expectFmt("3.2M", 3_200_000, o);
    try expectFmt("7B", 7_000_000_000, o);
    try expectFmt("12T", 12_000_000_000_000, o);
    try expectFmt("1aa", 1_000_000_000_000_000, o);
    try expectFmt("1.5ab", 1_500_000_000_000_000_000, o);
    try expectFmt("-1.5K", -1500, o);
    try expectFmt("340.28ah", std.math.maxInt(u128), o);
    try expectFmt("-170.14ah", std.math.minInt(i128), o);
}

test "options" {
    try expectFmt("1.50K", 1500, .{ .trim_zeros = false });
    try expectFmt("1K", 1000, .{ .decimals = 0 });
    try expectFmt("1K", 1999, .{ .decimals = 0 }); // truncation, not rounding
    try expectFmt("12.345K", 12_345, .{ .decimals = 3 });
    try expectFmt("1.500K", 1500, .{ .decimals = 3, .trim_zeros = false });
    try expectFmt("1.000K", 1000, .{ .decimals = 3, .trim_zeros = false });
}

test "floats" {
    const o: Options = .{};
    try expectFmt("12", @as(f64, 12.75), o);
    try expectFmt("0", @as(f64, -0.75), o); // no "-0"
    try expectFmt("0", @as(f64, 0), o);
    try expectFmt("0", @as(f64, -0.0), o);
    try expectFmt("999", @as(f64, 999.9999999999999), o);
    try expectFmt("1.5K", @as(f32, 1500.0), o);
    try expectFmt("12.34K", @as(f32, 12345), o);
    try expectFmt("12.34K", @as(f64, 12345.6789), o);
    try expectFmt("-3.2M", @as(f64, -3.2e6), o);
    try expectFmt("1.5aa", @as(f64, 1.5e15), o);
    try expectFmt("1ab", @as(f64, 1e18), o);
    try expectFmt("179.76dt", @as(f64, std.math.floatMax(f64)), o);
    try expectFmt("340.28ah", @as(f32, std.math.floatMax(f32)), o);
    try expectFmt("NaN", std.math.nan(f64), o);
    try expectFmt("inf", std.math.inf(f64), o);
    try expectFmt("-inf", -std.math.inf(f32), o);
}

test "buffer too small" {
    var buf: [3]u8 = undefined;
    try std.testing.expectError(error.CapacityExceeded, format(&buf, 1500, .{}));
    try std.testing.expectEqualStrings("NaN", try format(&buf, std.math.nan(f64), .{}));
    try std.testing.expectError(error.CapacityExceeded, format(&buf, -std.math.inf(f64), .{}));
    var one: [1]u8 = undefined;
    try std.testing.expectError(error.CapacityExceeded, format(&one, @as(u32, 12), .{}));
}
