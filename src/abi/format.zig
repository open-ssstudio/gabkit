//! Formatting exports: idle-game short numbers, durations and game versions, all written into caller buffers.
//!
//! Convention (shared with `gk_last_error`): a formatter copies as much text as fits into `buf` (UTF-8, not
//! NUL-terminated) and returns the full length, so a result above `len` means truncation. A buffer of
//! 48 bytes always fits any output.

const std = @import("std");
const numeric = @import("gk_numeric");
const foundation = @import("gk_foundation");
const core = @import("core.zig");

const gk_status = core.gk_status;
const gk_runtime = core.gk_runtime;

/// Sizes a buffer for every formatter in this file (the largest of them, with decimals up to 9).
pub const format_max: u32 = 48;

comptime {
    std.debug.assert(numeric.bignum.max_len <= format_max);
    std.debug.assert(numeric.format.max_duration_len <= format_max);
    std.debug.assert(numeric.GameVersion.max_len <= format_max);
}

fn emit(text: []const u8, buf: ?[*]u8, len: usize) usize {
    core.copyOut(text, buf, len);
    return text.len;
}

fn bigOpts(decimals: u8, trim_zeros: u8) numeric.bignum.Options {
    return .{ .decimals = @min(decimals, 9), .trim_zeros = trim_zeros != 0 };
}

/// Short number: `1.5K`, `3.2M`, ..., then `aa`, `ab`, ... Truncates, never rounds. Below 1000 prints the plain
/// integer; `decimals` (clamped to 9) fractional digits follow abbreviated values, trailing zeros trimmed when
/// `trim_zeros` is non-zero.
pub export fn gk_bignum_format_u64(value: u64, decimals: u8, trim_zeros: u8, buf: ?[*]u8, len: usize) usize {
    var tmp: [format_max]u8 = undefined;
    return emit(numeric.bignum.format(&tmp, value, bigOpts(decimals, trim_zeros)) catch unreachable, buf, len);
}

/// `gk_bignum_format_u64` for a signed value (`-` prefix; never `-0`).
pub export fn gk_bignum_format_i64(value: i64, decimals: u8, trim_zeros: u8, buf: ?[*]u8, len: usize) usize {
    var tmp: [format_max]u8 = undefined;
    return emit(numeric.bignum.format(&tmp, value, bigOpts(decimals, trim_zeros)) catch unreachable, buf, len);
}

/// `gk_bignum_format_u64` for a double: truncated on its shortest round-trip digits; `NaN`, `inf`, `-inf`.
pub export fn gk_bignum_format_f64(value: f64, decimals: u8, trim_zeros: u8, buf: ?[*]u8, len: usize) usize {
    var tmp: [format_max]u8 = undefined;
    return emit(numeric.bignum.format(&tmp, value, bigOpts(decimals, trim_zeros)) catch unreachable, buf, len);
}

/// Two most significant units, truncating: `3d 4h`, `1h 05m`, `5m 03s`, `45s`, `0s`.
pub export fn gk_duration_format(total_seconds: u64, buf: ?[*]u8, len: usize) usize {
    var tmp: [format_max]u8 = undefined;
    return emit(numeric.formatDuration(&tmp, total_seconds) catch unreachable, buf, len);
}

/// `major.minor.patch`.
pub const gk_game_version = numeric.GameVersion;

/// Exactly three dot-separated unsigned decimal numbers fitting in u32; anything else is `invalid_argument`
/// (never a silent "max version").
pub export fn gk_game_version_parse(rt: ?*gk_runtime, text: ?[*]const u8, len: usize, out: ?*gk_game_version) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const s = core.strOf(text, len) orelse return core.fail(rt, .invalid_argument, "null version text with length {d}", .{len});
    out_p.* = gk_game_version.parse(s) catch return core.fail(rt, .invalid_argument, "'{s}' is not major.minor.patch", .{s});
    return .ok;
}

/// Stores -1, 0 or 1 in `out` for a < b, a == b, a > b.
pub export fn gk_game_version_compare(a: ?*const gk_game_version, b: ?*const gk_game_version, out: ?*i32) gk_status {
    const a_p = a orelse return core.nullArg(null, "a");
    const b_p = b orelse return core.nullArg(null, "b");
    const out_p = out orelse return core.nullArg(null, "out");
    out_p.* = switch (a_p.order(b_p.*)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
    return .ok;
}

/// Formats `major.minor.patch` like the other formatters (snprintf convention). A null `v` formats nothing: 0.
pub export fn gk_game_version_format(v: ?*const gk_game_version, buf: ?[*]u8, len: usize) usize {
    const v_p = v orelse return 0;
    var tmp: [format_max]u8 = undefined;
    return emit(v_p.write(&tmp) catch unreachable, buf, len);
}

test "formatters" {
    var buf: [format_max]u8 = undefined;
    var n = gk_bignum_format_u64(1500, 2, 1, &buf, buf.len);
    try std.testing.expectEqualStrings("1.5K", buf[0..n]);
    n = gk_bignum_format_u64(999_999, 2, 0, &buf, buf.len);
    try std.testing.expectEqualStrings("999.99K", buf[0..n]);
    n = gk_bignum_format_i64(-2_500_000, 1, 1, &buf, buf.len);
    try std.testing.expectEqualStrings("-2.5M", buf[0..n]);
    n = gk_bignum_format_f64(std.math.inf(f64), 2, 1, &buf, buf.len);
    try std.testing.expectEqualStrings("inf", buf[0..n]);
    n = gk_bignum_format_f64(1e15, 2, 1, &buf, buf.len);
    try std.testing.expectEqualStrings("1aa", buf[0..n]);
    // Truncation reports the full length.
    var small: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 4), gk_bignum_format_u64(1500, 2, 1, &small, small.len));
    try std.testing.expectEqualStrings("1.", &small);
    n = gk_duration_format(3 * 86_400 + 4 * 3_600 + 59, &buf, buf.len);
    try std.testing.expectEqualStrings("3d 4h", buf[0..n]);
}

test "game version" {
    var a: gk_game_version = undefined;
    var b: gk_game_version = undefined;
    try std.testing.expectEqual(gk_status.ok, gk_game_version_parse(null, "1.2.3", 5, &a));
    try std.testing.expectEqual(gk_status.ok, gk_game_version_parse(null, "1.10.0", 6, &b));
    var cmp: i32 = 9;
    try std.testing.expectEqual(gk_status.ok, gk_game_version_compare(&a, &b, &cmp));
    try std.testing.expectEqual(@as(i32, -1), cmp);
    try std.testing.expectEqual(gk_status.ok, gk_game_version_compare(&b, &a, &cmp));
    try std.testing.expectEqual(@as(i32, 1), cmp);
    try std.testing.expectEqual(gk_status.ok, gk_game_version_compare(&a, &a, &cmp));
    try std.testing.expectEqual(@as(i32, 0), cmp);
    try std.testing.expectEqual(gk_status.invalid_argument, gk_game_version_compare(null, &a, &cmp));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_game_version_compare(&a, &a, null));
    try std.testing.expectEqual(@as(usize, 0), gk_game_version_format(null, null, 0));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_game_version_parse(null, "1.2", 3, &a));
    var buf: [format_max]u8 = undefined;
    const n = gk_game_version_format(&b, &buf, buf.len);
    try std.testing.expectEqualStrings("1.10.0", buf[0..n]);
}

pub const meta = struct {
    pub const params = .{
        .gk_bignum_format_u64 = .{"value", "decimals", "trim_zeros", "buf", "len"},
        .gk_bignum_format_i64 = .{"value", "decimals", "trim_zeros", "buf", "len"},
        .gk_bignum_format_f64 = .{"value", "decimals", "trim_zeros", "buf", "len"},
        .gk_duration_format = .{"total_seconds", "buf", "len"},
        .gk_game_version_parse = .{"rt", "text", "len", "out"},
        .gk_game_version_compare = .{"a", "b", "out"},
        .gk_game_version_format = .{"v", "buf", "len"},
    };
    pub const docs = .{
        .gk_bignum_format_u64 = "Short number: `1.5K`, `3.2M`, ..., then `aa`, `ab`, ... Truncates, never rounds. Below 1000 prints the plain integer; `decimals` (clamped to 9) fractional digits follow abbreviated values, trailing zeros trimmed when `trim_zeros` is non-zero.",
        .gk_bignum_format_i64 = "`gk_bignum_format_u64` for a signed value (`-` prefix; never `-0`).",
        .gk_bignum_format_f64 = "`gk_bignum_format_u64` for a double: truncated on its shortest round-trip digits; `NaN`, `inf`, `-inf`.",
        .gk_duration_format = "Two most significant units, truncating: `3d 4h`, `1h 05m`, `5m 03s`, `45s`, `0s`.",
        .gk_game_version_parse = "Exactly three dot-separated unsigned decimal numbers fitting in u32; anything else is `invalid_argument` (never a silent \"max version\").",
        .gk_game_version_compare = "Stores -1, 0 or 1 in `out` for a < b, a == b, a > b.",
        .gk_game_version_format = "Formats `major.minor.patch` like the other formatters (snprintf convention). A null `v` formats nothing: 0.",
    };
};
