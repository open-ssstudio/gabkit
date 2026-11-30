//! GabKit's deterministic generator: xoshiro256** seeded through SplitMix64. The algorithm is copied here, not
//! taken from std, so a Zig upgrade can never change a replay. The state is 32 bytes; `save`/`load` give its
//! fixed little-endian encoding, so resuming mid-run is a copy, not a replay of draws.
//!
//! Draw contract (part of the replay format, change only with a version bump):
//! - `next` is one xoshiro256** step.
//! - `below(n)` uses Lemire's multiply-shift on the high 32 bits of `next`, rejecting biased draws.
//! - `float01` uses the top 24 bits of `next`; `float01Wide` the top 53 bits.

const std = @import("std");

const Rng = @This();

/// The generator state. The default is the state `init(0)` gives (never the all-zero state, which xoshiro cannot
/// leave), so an `Rng` can be a field of a struct with a default value, e.g. a World, before it is seeded.
s: [4]u64 = stateOf(0),

fn stateOf(seed: u64) [4]u64 {
    var sm = seed;
    var out: [4]u64 = undefined;
    for (&out) |*w| w.* = splitMix64(&sm);
    return out;
}

pub fn init(seed: u64) Rng {
    return .{ .s = stateOf(seed) };
}

pub fn splitMix64(x: *u64) u64 {
    x.* +%= 0x9e3779b97f4a7c15;
    var z = x.*;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

pub fn next(r: *Rng) u64 {
    const s = &r.s;
    const result = std.math.rotl(u64, s[1] *% 5, 7) *% 9;
    const t = s[1] << 17;
    s[2] ^= s[0];
    s[3] ^= s[1];
    s[1] ^= s[2];
    s[0] ^= s[3];
    s[2] ^= t;
    s[3] = std.math.rotl(u64, s[3], 45);
    return result;
}

/// Uniform in [0, n). `n` must be > 0.
pub fn below(r: *Rng, n: u32) u32 {
    std.debug.assert(n > 0);
    var m: u64 = @as(u64, @as(u32, @truncate(r.next() >> 32))) * n;
    var low: u32 = @truncate(m);
    if (low < n) {
        const threshold = (0 -% n) % n;
        while (low < threshold) {
            m = @as(u64, @as(u32, @truncate(r.next() >> 32))) * n;
            low = @truncate(m);
        }
    }
    return @intCast(m >> 32);
}

/// Uniform in [lo, hi). Requires lo < hi.
pub fn range(r: *Rng, lo: i32, hi: i32) i32 {
    std.debug.assert(lo < hi);
    const span: u32 = @intCast(@as(i64, hi) - lo);
    return @intCast(@as(i64, lo) + r.below(span));
}

/// Uniform in [0, 1) with 24 bits of precision (every value exactly representable).
pub fn float01(r: *Rng) f32 {
    return @as(f32, @floatFromInt(r.next() >> 40)) * 0x1.0p-24;
}

/// Uniform in [0, 1) with 53 bits of precision.
pub fn float01Wide(r: *Rng) f64 {
    return @as(f64, @floatFromInt(r.next() >> 11)) * 0x1.0p-53;
}

/// True with probability `p` (clamped to [0, 1]). Always consumes one draw.
pub fn chance(r: *Rng, p: f32) bool {
    return r.float01() < p;
}

/// Fisher–Yates, from the last index down.
pub fn shuffle(r: *Rng, comptime T: type, items: []T) void {
    var i = items.len;
    while (i > 1) {
        i -= 1;
        const j = r.below(@intCast(i + 1));
        std.mem.swap(T, &items[i], &items[j]);
    }
}

/// Fixed encoding: the four state words, little-endian.
pub fn save(r: Rng) [32]u8 {
    var out: [32]u8 = undefined;
    for (r.s, 0..) |w, i| std.mem.writeInt(u64, out[i * 8 ..][0..8], w, .little);
    return out;
}

pub fn load(bytes: [32]u8) Rng {
    var r: Rng = undefined;
    for (&r.s, 0..) |*w, i| w.* = std.mem.readInt(u64, bytes[i * 8 ..][0..8], .little);
    return r;
}

/// An independent child stream (one draw from the parent), e.g. one per battle.
pub fn fork(r: *Rng) Rng {
    return init(r.next());
}

test "matches the published xoshiro256** and SplitMix64 vectors" {
    var r: Rng = .{ .s = .{ 1, 2, 3, 4 } };
    const expect = [_]u64{ 11520, 0, 1509978240, 1215971899390074240 };
    for (expect) |e| try std.testing.expectEqual(e, r.next());

    var sm: u64 = 0;
    try std.testing.expectEqual(@as(u64, 0xe220a8397b1dcdaf), splitMix64(&sm));
}

test "pinned seed-42 sequence (replay contract)" {
    var r = Rng.init(42);
    try std.testing.expectEqual(@as(u64, 0x15780b2e0c2ec716), r.next());
    try std.testing.expectEqual(@as(u64, 0x6104d9866d113a7e), r.next());
    try std.testing.expectEqual(@as(u64, 0xae17533239e499a1), r.next());
    var q = Rng.init(42);
    try std.testing.expectEqual(@as(u32, 8), q.below(100));
    try std.testing.expectEqual(@as(u32, 37), q.below(100));
    try std.testing.expectEqual(@as(u32, 68), q.below(100));
}

test "save and load resume the stream" {
    var a = Rng.init(7);
    _ = a.next();
    var b = Rng.load(a.save());
    for (0..100) |_| try std.testing.expectEqual(a.next(), b.next());
}

test "below and range stay in bounds" {
    var r = Rng.init(1);
    var seen: [7]bool = @splat(false);
    for (0..10_000) |_| {
        const v = r.below(7);
        try std.testing.expect(v < 7);
        seen[v] = true;
        const x = r.range(-3, 4);
        try std.testing.expect(x >= -3 and x < 4);
        const f = r.float01();
        try std.testing.expect(f >= 0 and f < 1);
    }
    for (seen) |s| try std.testing.expect(s);
}

test shuffle {
    var r = Rng.init(9);
    var xs = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7 };
    r.shuffle(u8, &xs);
    var sum: u32 = 0;
    for (xs) |x| sum += x;
    try std.testing.expectEqual(@as(u32, 28), sum);
}
