//! RNG exports. The state is the caller's `gk_rng`, so a draw is a function call with no allocation and the host
//! can copy or serialize the state at will. The draw contract is gk_rng.Rng's.

const std = @import("std");
const Rng = @import("gk_rng").Rng;
const core = @import("core.zig");

/// xoshiro256** state; layout-identical to `gk_rng.Rng`.
pub const gk_rng = extern struct { s: [4]u64 };

comptime {
    std.debug.assert(@sizeOf(gk_rng) == @sizeOf(Rng));
    std.debug.assert(@alignOf(gk_rng) == @alignOf(Rng));
    std.debug.assert(@offsetOf(Rng, "s") == 0);
}

fn inner(r: *gk_rng) *Rng {
    return @ptrCast(r);
}

/// Seeds `out` through SplitMix64; the same seed always yields the same stream.
pub export fn gk_rng_init(seed: u64, out: ?*gk_rng) core.gk_status {
    const out_p = out orelse return core.nullArg(null, "out");
    inner(out_p).* = Rng.init(seed);
    return .ok;
}

pub export fn gk_rng_next(r: *gk_rng) u64 {
    return inner(r).next();
}

/// Uniform in [0, n). Returns 0 without drawing when `n` is 0.
pub export fn gk_rng_below(r: *gk_rng, n: u32) u32 {
    if (n == 0) return 0;
    return inner(r).below(n);
}

/// Uniform in [lo, hi). Returns `lo` without drawing when `lo >= hi`.
pub export fn gk_rng_range(r: *gk_rng, lo: i32, hi: i32) i32 {
    if (lo >= hi) return lo;
    return inner(r).range(lo, hi);
}

/// Uniform in [0, 1) with 24 bits of precision.
pub export fn gk_rng_float01(r: *gk_rng) f32 {
    return inner(r).float01();
}

pub const state_bytes = 32;

/// Writes the fixed 32-byte little-endian state encoding. `invalid_argument` if `out` is null or `len` < 32; `rt` (nullable)
/// receives the detail.
pub export fn gk_rng_save(rt: ?*core.gk_runtime, r: ?*const gk_rng, out: ?[*]u8, len: usize) core.gk_status {
    const r_p = r orelse return core.nullArg(rt, "r");
    const dst = out orelse return core.fail(rt, .invalid_argument, "null buffer", .{});
    if (len < state_bytes) return core.fail(rt, .invalid_argument, "rng state needs {d} bytes, buffer has {d}", .{ state_bytes, len });
    const bytes = Rng.save(@as(*const Rng, @ptrCast(r_p)).*);
    @memcpy(dst[0..state_bytes], &bytes);
    return .ok;
}

/// Reads the encoding written by `gk_rng_save`. `invalid_argument` unless `bytes` is non-null and `len` is exactly 32 (the all-zero state
/// is also refused, since xoshiro would emit zeros forever).
pub export fn gk_rng_load(rt: ?*core.gk_runtime, bytes: ?[*]const u8, len: usize, out: ?*gk_rng) core.gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const src = bytes orelse return core.fail(rt, .invalid_argument, "null buffer", .{});
    if (len != state_bytes) return core.fail(rt, .invalid_argument, "rng state needs {d} bytes, got {d}", .{ state_bytes, len });
    const r = Rng.load(src[0..state_bytes].*);
    if (r.s[0] | r.s[1] | r.s[2] | r.s[3] == 0) return core.fail(rt, .corrupt_data, "rng state is all zero", .{});
    inner(out_p).* = r;
    return .ok;
}

test "pinned seed-42 sequence" {
    var r: gk_rng = undefined;
    _ = gk_rng_init(42, &r);
    try std.testing.expectEqual(@as(u64, 0x15780b2e0c2ec716), gk_rng_next(&r));
    try std.testing.expectEqual(@as(u64, 0x6104d9866d113a7e), gk_rng_next(&r));
    try std.testing.expectEqual(@as(u64, 0xae17533239e499a1), gk_rng_next(&r));
    _ = gk_rng_init(42, &r);
    try std.testing.expectEqual(@as(u32, 8), gk_rng_below(&r, 100));
    try std.testing.expectEqual(@as(u32, 37), gk_rng_below(&r, 100));
    try std.testing.expectEqual(@as(u32, 68), gk_rng_below(&r, 100));
    try std.testing.expectEqual(@as(u32, 0), gk_rng_below(&r, 0));
}

test "save and load round trip, bad input reports detail" {
    const rt = core.gk_runtime_create(null);
    defer core.gk_runtime_destroy(rt);
    var a: gk_rng = undefined;
    _ = gk_rng_init(7, &a);
    _ = gk_rng_next(&a);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqual(core.gk_status.ok, gk_rng_save(rt, &a, &buf, buf.len));
    var b: gk_rng = undefined;
    try std.testing.expectEqual(core.gk_status.ok, gk_rng_load(rt, &buf, buf.len, &b));
    for (0..50) |_| try std.testing.expectEqual(gk_rng_next(&a), gk_rng_next(&b));

    try std.testing.expectEqual(core.gk_status.invalid_argument, gk_rng_load(rt, &buf, 31, &b));
    var msg: [64]u8 = undefined;
    const n = core.gk_last_error(rt, &msg, msg.len);
    try std.testing.expectEqualStrings("rng state needs 32 bytes, got 31", msg[0..n]);
    const zero: [32]u8 = @splat(0);
    try std.testing.expectEqual(core.gk_status.corrupt_data, gk_rng_load(null, &zero, 32, &b));
}

test "float01 and range stay in bounds" {
    var r: gk_rng = undefined;
    _ = gk_rng_init(1, &r);
    for (0..1000) |_| {
        const f = gk_rng_float01(&r);
        try std.testing.expect(f >= 0 and f < 1);
        const x = gk_rng_range(&r, -3, 4);
        try std.testing.expect(x >= -3 and x < 4);
    }
    try std.testing.expectEqual(@as(i32, 5), gk_rng_range(&r, 5, 5));
}
