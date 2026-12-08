const std = @import("std");
const dm = @import("gk_dmath");
const vectors = @import("dmath_vectors.zig");
const Rng = @import("gk_rng").Rng;
const golden = @embedFile("dmath_vectors.txt");

test "dmath regenerates all committed vectors" {
    const buffer = try std.testing.allocator.alloc(u8, golden.len + 4096);
    defer std.testing.allocator.free(buffer);
    var writer = std.Io.Writer.fixed(buffer);
    try vectors.write(&writer);
    var expected = std.mem.splitScalar(u8, golden, '\n');
    var actual = std.mem.splitScalar(u8, writer.buffered(), '\n');
    while (expected.next()) |line| try std.testing.expectEqualStrings(line, actual.next() orelse return error.MissingRow);
    try std.testing.expectEqual(null, actual.next());
}

fn fromHex(comptime Float: type, token: []const u8) !Float {
    const Uint = @Int(.unsigned, @bitSizeOf(Float));
    return @bitCast(try std.fmt.parseInt(Uint, token, 16));
}

fn ulps(actual: anytype, expected: @TypeOf(actual)) !u64 {
    const T = @TypeOf(actual);
    const U = @Int(.unsigned, @bitSizeOf(T));
    const a: U = @bitCast(actual);
    const b: U = @bitCast(expected);
    if (std.math.isNan(expected)) {
        const canonical = if (T == f32) @as(U, 0x7fc00000) else @as(U, 0x7ff8000000000000);
        try std.testing.expectEqual(canonical, a);
        return 0;
    }
    if (std.math.isInf(expected) or std.math.isInf(actual) or std.math.isNan(actual)) {
        try std.testing.expectEqual(b, a);
        return 0;
    }
    try std.testing.expectEqual(@as(U, 0), (a ^ b) >> (@bitSizeOf(T) - 1));
    return @max(a, b) - @min(a, b);
}

fn powReference(comptime T: type, x: f64, y: f64) T {
    if (y == 0 or x == 1) return 1;
    if (std.math.isNan(x) or std.math.isNan(y)) return std.math.nan(T);
    if (x == 0 or std.math.isInf(x) or std.math.isInf(y)) return @floatCast(std.math.pow(f64, x, y));
    if (x < 0 and y != @trunc(y)) return std.math.nan(T);
    const p = @as(f128, y) * @log(@as(f128, @abs(x)));
    const result: T = @floatCast(if (p > 800) std.math.inf(f128) else if (p < -800) 0 else @exp(p));
    return if (x < 0 and y * 0.5 != @trunc(y * 0.5)) -result else result;
}

fn check32(max: *u64, actual: f32, expected: anytype) !void {
    const rounded: f32 = if (@TypeOf(expected) == f32) expected else @floatCast(expected);
    const distance = try ulps(actual, rounded);
    max.* = @max(distance, max.*);
    try std.testing.expect(distance <= 1);
}

const Accuracy = struct {
    sin: u64 = 0,
    cos: u64 = 0,
    sincos_sin: u64 = 0,
    sincos_cos: u64 = 0,
    atan: u64 = 0,
    atan2: u64 = 0,
    pow: u64 = 0,
    sqrt: u64 = 0,
    pow64: u64 = 0,
    round_even: u64 = 0,
    round_away: u64 = 0,
    lerp: u64 = 0,
};

fn record32(max: *Accuracy, name: []const u8, columns: *std.mem.SplitIterator(u8, .scalar)) !void {
    const x = try fromHex(f32, columns.next().?);
    const a = try fromHex(f32, columns.next().?);
    const wide: f128 = x;
    if (std.mem.eql(u8, name, "sin")) {
        try check32(&max.sin, a, @sin(wide));
    } else if (std.mem.eql(u8, name, "cos")) {
        try check32(&max.cos, a, @cos(wide));
    } else if (std.mem.eql(u8, name, "sincos")) {
        const b = try fromHex(f32, columns.next().?);
        try check32(&max.sincos_sin, a, @sin(wide));
        try check32(&max.sincos_cos, b, @cos(wide));
        try std.testing.expectEqual(@as(u32, @bitCast(dm.sin(x))), @as(u32, @bitCast(a)));
        try std.testing.expectEqual(@as(u32, @bitCast(dm.cos(x))), @as(u32, @bitCast(b)));
    } else if (std.mem.eql(u8, name, "atan")) {
        try check32(&max.atan, a, std.math.atan(wide));
    } else if (std.mem.eql(u8, name, "atan2")) {
        const value = try fromHex(f32, columns.next().?);
        try check32(&max.atan2, value, std.math.atan2(@as(f64, x), @as(f64, a)));
    } else if (std.mem.eql(u8, name, "pow")) {
        const value = try fromHex(f32, columns.next().?);
        try check32(&max.pow, value, powReference(f32, x, a));
    } else if (std.mem.eql(u8, name, "sqrt")) {
        max.sqrt = @max(max.sqrt, try ulps(a, @as(f32, @floatCast(@sqrt(wide)))));
        try std.testing.expectEqual(@as(u64, 0), max.sqrt);
    } else if (std.mem.eql(u8, name, "roundHalfAway")) {
        max.round_away = @max(max.round_away, try ulps(a, @as(f32, @floatCast(@round(wide)))));
        try std.testing.expectEqual(@as(u64, 0), max.round_away);
    } else if (std.mem.eql(u8, name, "roundHalfEven")) {
        const away = @round(wide);
        const even = if (@abs(wide - away) == 0.5 and @rem(away, 2) != 0) @trunc(wide) else away;
        max.round_even = @max(max.round_even, try ulps(a, @as(f32, @floatCast(even))));
        try std.testing.expectEqual(@as(u64, 0), max.round_even);
    } else if (std.mem.eql(u8, name, "lerp")) {
        const t = try fromHex(f32, columns.next().?);
        const value = try fromHex(f32, columns.next().?);
        const difference: f32 = @floatCast(@as(f64, a) - @as(f64, x));
        const scaled: f32 = @floatCast(@as(f64, difference) * @as(f64, t));
        const expected: f32 = @floatCast(@as(f64, x) + @as(f64, scaled));
        max.lerp = @max(max.lerp, try ulps(value, expected));
        try std.testing.expectEqual(@as(u64, 0), max.lerp);
    } else return error.UnknownVectorFunction;
}

test "dmath accuracy against wider reference arithmetic" {
    var max: Accuracy = .{};
    var rows = std.mem.tokenizeScalar(u8, golden, '\n');
    while (rows.next()) |line| {
        if (line[0] == '#') continue;
        errdefer std.debug.print("vector: {s}\n", .{line});
        var columns = std.mem.splitScalar(u8, line, ' ');
        const name = columns.next().?;
        if (std.mem.eql(u8, name, "pow64")) {
            const x = try fromHex(f64, columns.next().?);
            const y = try fromHex(f64, columns.next().?);
            const value = try fromHex(f64, columns.next().?);
            max.pow64 = @max(max.pow64, try ulps(value, powReference(f64, x, y)));
        } else if (std.mem.eql(u8, name, "toI32Sat")) {
            const x = try fromHex(f64, columns.next().?);
            const value = try fromHex(i32, columns.next().?);
            try std.testing.expectEqual(std.math.lossyCast(i32, @as(f128, x)), value);
        } else if (std.mem.eql(u8, name, "toI64Sat")) {
            const x = try fromHex(f64, columns.next().?);
            const value = try fromHex(i64, columns.next().?);
            try std.testing.expectEqual(std.math.lossyCast(i64, @as(f128, x)), value);
        } else {
            try record32(&max, name, &columns);
        }
    }

    var rng = Rng.init(0x3c6ef372fe94f82b);
    for (0..100_000) |_| {
        const x: f32 = @bitCast(@as(u32, @truncate(rng.next())));
        const y: f32 = @bitCast(@as(u32, @truncate(rng.next())));
        const base = @abs(x);
        const exponent = (rng.float01() - 0.5) * 64;
        const wide: f64 = x;
        errdefer std.debug.print("random inputs: x={x}, y={x}, exponent={x}\n", .{ @as(u32, @bitCast(x)), @as(u32, @bitCast(y)), @as(u32, @bitCast(exponent)) });
        try check32(&max.sin, dm.sin(x), @sin(wide));
        try check32(&max.cos, dm.cos(x), @cos(wide));
        try check32(&max.atan, dm.atan(x), std.math.atan(wide));
        try check32(&max.atan2, dm.atan2(y, x), std.math.atan2(@as(f64, y), wide));
        try check32(&max.pow, dm.pow(base, exponent), powReference(f32, base, exponent));
    }
    for ([_]f32{ 0x1.01p0, -0x1.01p0 }) |x| {
        // The exact cube lies at a binary32 midpoint.
        const wide: f128 = x;
        try check32(&max.pow, dm.pow(x, 3), wide * wide * wide);
    }

    for (0..10_000) |i| {
        const x = if (i % 2 == 0) 1 + (rng.float01Wide() - 0.5) * 0x1p-40 else 0.5 + rng.float01Wide();
        const y = (rng.float01Wide() - 0.5) * @as(f64, if (i % 2 == 0) 0x1p51 else 0x1p11);
        max.pow64 = @max(max.pow64, try ulps(dm.pow64(x, y), powReference(f64, x, y)));
    }

    std.debug.print("dmath max ULP: sin {d}, cos {d}, sincos ({d}, {d}), atan {d}, atan2 {d}, pow {d}, sqrt {d}, pow64 {d}, roundHalfEven {d}, roundHalfAway {d}, lerp {d}\n", .{
        max.sin, max.cos, max.sincos_sin, max.sincos_cos, max.atan, max.atan2, max.pow, max.sqrt, max.pow64, max.round_even, max.round_away, max.lerp,
    });
    try std.testing.expect(max.pow64 <= 8);
}

test "dmath rounding, saturation and unfused lerp semantics" {
    const cases = [_]struct { x: f32, even: f32, away: f32 }{
        .{ .x = -2.5, .even = -2, .away = -3 },
        .{ .x = -1.5, .even = -2, .away = -2 },
        .{ .x = -0.5, .even = -0.0, .away = -1 },
        .{ .x = -0x1p-149, .even = -0.0, .away = -0.0 },
        .{ .x = -0.0, .even = -0.0, .away = -0.0 },
        .{ .x = 0.5, .even = 0, .away = 1 },
        .{ .x = 1.5, .even = 2, .away = 2 },
        .{ .x = 2.5, .even = 2, .away = 3 },
        .{ .x = 0x1.fffffep22, .even = 0x1p23, .away = 0x1p23 },
        .{ .x = std.math.inf(f32), .even = std.math.inf(f32), .away = std.math.inf(f32) },
        .{ .x = std.math.nan(f32), .even = std.math.nan(f32), .away = std.math.nan(f32) },
    };
    for (cases) |c| {
        try std.testing.expectEqual(@as(u64, 0), try ulps(dm.roundHalfEven(c.x), c.even));
        try std.testing.expectEqual(@as(u64, 0), try ulps(dm.roundHalfAway(c.x), c.away));
    }
    inline for (.{ .{ i32, dm.toI32Sat, 0x1p31 }, .{ i64, dm.toI64Sat, 0x1p63 } }) |spec| {
        const T, const convert, const bound = spec;
        try std.testing.expectEqual(@as(T, -3), convert(-3.75));
        try std.testing.expectEqual(@as(T, 3), convert(3.75));
        try std.testing.expectEqual(@as(T, 0), convert(std.math.nan(f64)));
        try std.testing.expectEqual(std.math.maxInt(T), convert(bound));
        try std.testing.expectEqual(std.math.minInt(T), convert(-bound));
        try std.testing.expectEqual(std.math.maxInt(T), convert(std.math.inf(f64)));
        try std.testing.expectEqual(std.math.minInt(T), convert(-std.math.inf(f64)));
    }
    try std.testing.expectEqual(@as(i32, 2147483647), dm.toI32Sat(0x1.fffffffffffffp30));
    try std.testing.expectEqual(@as(i64, 9223372036854774784), dm.toI64Sat(0x1.fffffffffffffp62));
    try std.testing.expectEqual(@as(f32, 0x1.000008p-2), dm.lerp(1, 0.25, 0x1.fffffcp-1));
    try std.testing.expectEqual(@as(u64, 0), try ulps(dm.lerp(0, std.math.inf(f32), 0), std.math.nan(f32)));
}

test "dmath exp2 is exact on integers and stays within one ulp of pow(2, x)" {
    var k: i32 = -149;
    while (k <= 127) : (k += 1) {
        const want: f32 = @floatCast(std.math.ldexp(@as(f64, 1), k));
        try std.testing.expectEqual(want, dm.exp2(@floatFromInt(k)));
    }
    try std.testing.expect(std.math.isNan(dm.exp2(std.math.nan(f32))));
    try std.testing.expectEqual(std.math.inf(f32), dm.exp2(128));
    try std.testing.expectEqual(std.math.inf(f32), dm.exp2(std.math.inf(f32)));
    try std.testing.expectEqual(@as(f32, 0), dm.exp2(-std.math.inf(f32)));
    try std.testing.expectEqual(@as(f32, 0), dm.exp2(-200));
    try std.testing.expectEqual(@as(f32, 1), dm.exp2(0));
    var rng = Rng.init(0xe2e2);
    var worst: u64 = 0;
    for (0..200_000) |_| {
        const x: f32 = (rng.float01() * 2 - 1) * 20;
        worst = @max(worst, try ulps(dm.exp2(x), dm.pow(2, x)));
        // And against the binary64 version, which is accurate to well under a binary32 ulp.
        try std.testing.expect(try ulps(dm.exp2(x), @as(f32, @floatCast(dm.exp2_64(x)))) <= 1);
    }
    try std.testing.expect(worst <= 1);
}

test "dmath vector sin, cos and exp2 give the bits of the scalar functions" {
    const specials = [_]f32{
        0,                           -0.0,                   1,                      -1,
        0.5,                         std.math.pi,            std.math.pi / 2.0,      std.math.pi / 4.0,
        0x1p20,                      0x1p20 + 2,             -0x1p20,                1e30,
        -1e30,                       std.math.floatMax(f32), std.math.floatMin(f32), std.math.floatTrueMin(f32),
        -std.math.floatTrueMin(f32), 128,                    127.99999,              -150,
        -150.00002,                  -149.99998,             std.math.inf(f32),      -std.math.inf(f32),
        std.math.nan(f32),           0.99999994,             1.0000001,              22.6,
    };
    var rng = Rng.init(11);
    inline for (.{ 4, 8 }) |n| {
        var xs: [n]f32 = undefined;
        var count: usize = 0;
        var step: usize = 0;
        while (step < 40_000) : (step += 1) {
            for (&xs, 0..) |*x, l| {
                x.* = switch (step % 4) {
                    // Dense sweeps of the arguments the eases use and wider.
                    0 => (@as(f32, @floatFromInt((step * n + l) % 40_000)) - 20_000) / 800.0,
                    1 => @bitCast(@as(u32, @truncate(rng.next()))),
                    2 => (rng.float01() - 0.5) * 64,
                    else => specials[(step * n + l) % specials.len],
                };
            }
            const v: @Vector(n, f32) = xs;
            const s: [n]f32 = dm.sinV(n, v);
            const c: [n]f32 = dm.cosV(n, v);
            const e: [n]f32 = dm.exp2V(n, v);
            for (xs, 0..) |x, l| {
                try std.testing.expectEqual(@as(u32, @bitCast(dm.sin(x))), @as(u32, @bitCast(s[l])));
                try std.testing.expectEqual(@as(u32, @bitCast(dm.cos(x))), @as(u32, @bitCast(c[l])));
                try std.testing.expectEqual(@as(u32, @bitCast(dm.exp2(x))), @as(u32, @bitCast(e[l])));
                count += 1;
            }
        }
        try std.testing.expect(count > 0);
    }
}
