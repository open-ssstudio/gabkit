const std = @import("std");
const Rng = @import("gk_rng").Rng;
const dm = @import("dmath.zig");

pub const edge32 = [_]u32{
    0x00000000, 0x80000000, 0x00000001, 0x80000001, 0x007fffff, 0x807fffff,
    0x00800000, 0x80800000, 0x3effffff, 0xbeffffff, 0x3f000000, 0xbf000000,
    0x3f000001, 0xbf000001, 0x3f7fffff, 0xbf7fffff, 0x3f800000, 0xbf800000,
    0x3f800001, 0xbf800001, 0x3fc00000, 0xbfc00000, 0x40000000, 0xc0000000,
    0x40200000, 0xc0200000, 0x497fffff, 0xc97fffff, 0x49800000, 0xc9800000,
    0x49800001, 0xc9800001, 0x4affffff, 0xcaffffff, 0x4b000000, 0xcb000000,
    0x4b7fffff, 0xcb7fffff, 0x4b800000, 0xcb800000, 0x7f7fffff, 0xff7fffff,
    0x7f800000, 0xff800000, 0x7fc00042, 0xff800042,
};

pub const pair32 = [_]u32{
    0x00000000, 0x80000000, 0x00000001, 0x80000001,
    0x00800000, 0x3f000000, 0xbf000000, 0x3f800000,
    0xbf800000, 0x40000000, 0xc0000000, 0x40400000,
    0xc0400000, 0x7f7fffff, 0x7f800000, 0xff800000,
    0x7f800042, 0xffc00042,
};

pub const edge64 = [_]u64{
    0x0000000000000000, 0x8000000000000000, 0x0000000000000001, 0x8000000000000001,
    0x000fffffffffffff, 0x0010000000000000, 0x3fe0000000000000, 0xbfe0000000000000,
    0x3fefffffffffffff, 0x3ff0000000000000, 0xbff0000000000000, 0x3ff0000000000001,
    0x4000000000000000, 0xc000000000000000, 0x4008000000000000, 0xc008000000000000,
    0x416fffffffffffff, 0x4170000000000000, 0x4330000000000001, 0x433fffffffffffff,
    0x4340000000000000, 0x43efffffffffffff, 0x43f0000000000000, 0x7fefffffffffffff,
    0xffefffffffffffff, 0x7ff0000000000000, 0xfff0000000000000, 0x7ff0000000000042,
    0xfff8000000000042,
};

fn bits32(x: f32) u32 {
    return @bitCast(x);
}

fn bits64(x: f64) u64 {
    return @bitCast(x);
}

fn from32(x: u32) f32 {
    return @bitCast(x);
}

fn from64(x: u64) f64 {
    return @bitCast(x);
}

fn word32(rng: *Rng) f32 {
    return from32(@truncate(rng.next()));
}

fn unit32(rng: *Rng) f32 {
    return rng.float01() * 0x1p1 - 0x1p0;
}

fn unary(out: *std.Io.Writer, comptime name: []const u8, comptime function: anytype) !void {
    for (edge32) |bits| try unaryRow(out, name, function, from32(bits));
    for (0..513) |i| {
        const n: f64 = @floatFromInt(@as(i32, @intCast(i)) - 256);
        try unaryRow(out, name, function, @floatCast(n * 0x1.921fb54442d18p-1));
    }
    for (0..769) |i| {
        const n: f64 = @floatFromInt(@as(i32, @intCast(i)) - 384);
        try unaryRow(out, name, function, @floatCast(n * (0x1.921fb54442d18p2 / 0x1.8p8)));
    }
    var rng = Rng.init(0x6a09e667f3bcc909);
    for (0..720) |_| try unaryRow(out, name, function, word32(&rng));
}

fn unaryRow(out: *std.Io.Writer, comptime name: []const u8, comptime function: anytype, x: f32) !void {
    const result = function(x);
    if (@TypeOf(result) == dm.SinCos) {
        try out.print(name ++ " {x:0>8} {x:0>8} {x:0>8}\n", .{ bits32(x), bits32(result.sin), bits32(result.cos) });
    } else {
        try out.print(name ++ " {x:0>8} {x:0>8}\n", .{ bits32(x), bits32(result) });
    }
}

fn binaryRow(out: *std.Io.Writer, comptime name: []const u8, comptime function: anytype, a: f32, b: f32) !void {
    try out.print(name ++ " {x:0>8} {x:0>8} {x:0>8}\n", .{ bits32(a), bits32(b), bits32(function(a, b)) });
}

fn lerpRow(out: *std.Io.Writer, a: f32, b: f32, t: f32) !void {
    try out.print("lerp {x:0>8} {x:0>8} {x:0>8} {x:0>8}\n", .{ bits32(a), bits32(b), bits32(t), bits32(dm.lerp(a, b, t)) });
}

fn pow64Row(out: *std.Io.Writer, x: f64, y: f64) !void {
    try out.print("pow64 {x:0>16} {x:0>16} {x:0>16}\n", .{ bits64(x), bits64(y), bits64(dm.pow64(x, y)) });
}

fn conversionRow(out: *std.Io.Writer, x: f64) !void {
    const i32_bits: u32 = @bitCast(dm.toI32Sat(x));
    const i64_bits: u64 = @bitCast(dm.toI64Sat(x));
    try out.print("toI32Sat {x:0>16} {x:0>8}\ntoI64Sat {x:0>16} {x:0>16}\n", .{ bits64(x), i32_bits, bits64(x), i64_bits });
}

pub fn write(out: *std.Io.Writer) !void {
    try out.writeAll(
        "# GabKit dmath vectors v1\n" ++
            "# Each LF-terminated row: function input-bits... output-bits...\n" ++
            "# Tokens are space-separated lowercase hex without prefixes (8 digits for f32/i32, 16 for f64/i64).\n" ++
            "# IEEE floats and two's-complement integers. sincos outputs sin then cos. atan2 inputs y then x.\n" ++
            "# pow64 uses f64 throughout; toI32Sat and toI64Sat take f64. All other inputs and outputs are f32.\n",
    );
    try unary(out, "sin", dm.sin);
    try unary(out, "cos", dm.cos);
    try unary(out, "sincos", dm.sincos);
    try unary(out, "atan", dm.atan);
    try unary(out, "sqrt", dm.sqrt);
    try unary(out, "roundHalfEven", dm.roundHalfEven);
    try unary(out, "roundHalfAway", dm.roundHalfAway);

    var rng = Rng.init(0xbb67ae8584caa73b);
    for (pair32) |a| for (pair32) |b| {
        try binaryRow(out, "atan2", dm.atan2, from32(a), from32(b));
    };
    for (0..1024) |_| {
        const y = unit32(&rng);
        try binaryRow(out, "atan2", dm.atan2, y, unit32(&rng));
    }
    for (0..672) |_| {
        const y = word32(&rng);
        try binaryRow(out, "atan2", dm.atan2, y, word32(&rng));
    }

    for (pair32) |a| for (pair32) |b| {
        try binaryRow(out, "pow", dm.pow, from32(a), from32(b));
    };
    for (0..1024) |_| {
        const x = rng.float01() * 0x1.388p13;
        try binaryRow(out, "pow", dm.pow, x, unit32(&rng) * 0x1p2);
    }
    for (0..672) |_| {
        const x = from32(@as(u32, @truncate(rng.next())) & 0x7fffffff);
        try binaryRow(out, "pow", dm.pow, x, word32(&rng));
    }

    for (edge64) |a| for (edge64) |b| {
        try pow64Row(out, from64(a), from64(b));
    };
    for (0..640) |_| {
        const x = rng.float01Wide() * 0x1.388p13;
        try pow64Row(out, x, (rng.float01Wide() - 0x1p-1) * 0x1p3);
    }
    for (0..512) |_| {
        const x = from64(rng.next() & 0x7fffffffffffffff);
        try pow64Row(out, x, from64(rng.next()));
    }
    for ([_]f64{ -0x1.0ccp10, -0x1.0c8p10, -0x1.ff8p9, -0x1.ffp9, 0x1.ff8p9, 0x1p10 }) |y| {
        try pow64Row(out, 0x1p1, y);
    }

    for (edge64) |bits| try conversionRow(out, from64(bits));
    for ([_]u64{
        0x41dfffffffffffff, 0x41e0000000000000, 0x41e0000000000001,
        0xc1dfffffffffffff, 0xc1e0000000000000, 0xc1e0000000000001,
        0x43dfffffffffffff, 0x43e0000000000000, 0x43e0000000000001,
        0xc3dfffffffffffff, 0xc3e0000000000000, 0xc3e0000000000001,
    }) |bits| try conversionRow(out, from64(bits));
    for (0..1024) |_| try conversionRow(out, from64(rng.next()));
    for (0..944) |_| try conversionRow(out, (rng.float01Wide() - 0x1p-1) * 0x1p32);

    for (pair32) |a| for (pair32) |b| {
        for ([_]f32{ -0x1p0, 0x0p0, 0x1p-1, 0x1p0 }) |t| try lerpRow(out, from32(a), from32(b), t);
    };
    for (0..704) |_| {
        const a = unit32(&rng);
        const b = unit32(&rng);
        try lerpRow(out, a, b, unit32(&rng));
    }
    try lerpRow(out, 0x1p0, 0x1p-2, 0x1.fffffcp-1);
}

pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.next();
    const path = args.next() orelse return error.MissingOutput;
    var file = try std.Io.Dir.cwd().createFile(init.io, path, .{});
    defer file.close(init.io);
    var buffer: [8192]u8 = undefined;
    var writer = file.writer(init.io, &buffer);
    try write(&writer.interface);
    try writer.interface.flush();
}
