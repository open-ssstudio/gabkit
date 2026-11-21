//! Build-time art for the particle examples: a handful of procedural 64x64 sprites and their `.anim.zon`
//! manifest, one clip each (`dot`, `star`, `ring`, `spark`, `smoke`, `coin`, `twinkle`). The sprite baker turns
//! them into the `fx` set the preview tool and the example effects use. No third-party art.
const std = @import("std");

const size = 64;
const Px = [4]u8;

const png = struct {
    extern fn stbi_write_png_to_mem(bytes: [*]const u8, stride: c_int, w: c_int, h: c_int, channels: c_int, len: *c_int) ?[*]u8;

    fn encode(a: std.mem.Allocator, pixels: []const Px) ![]u8 {
        var len: c_int = 0;
        const raw = stbi_write_png_to_mem(@ptrCast(pixels.ptr), size * 4, size, size, 4, &len) orelse return error.EncodeFailed;
        defer std.c.free(@ptrCast(raw));
        return a.dupe(u8, raw[0..@intCast(len)]);
    }
};

const Rgba = struct { r: f32, g: f32, b: f32, a: f32 };

fn smooth(x: f32) f32 {
    const t = std.math.clamp(x, 0, 1);
    return t * t * (3 - 2 * t);
}

/// Pixel centre in -1..1, y down.
fn at(i: usize) f32 {
    return (@as(f32, @floatFromInt(i)) + 0.5) / (size / 2.0) - 1;
}

fn dot(x: f32, y: f32) Rgba {
    const r = @sqrt(x * x + y * y);
    return .{ .r = 1, .g = 1, .b = 1, .a = smooth(1 - r) };
}

fn star(x: f32, y: f32, s: f32) Rgba {
    const p = @abs(x) / s;
    const q = @abs(y) / s;
    const arms = std.math.clamp(1 - (std.math.pow(f32, p, 0.7) + std.math.pow(f32, q, 0.7)), 0, 1);
    const core = smooth(1 - @sqrt(p * p + q * q) * 2.2);
    return .{ .r = 1, .g = 1, .b = 1, .a = @min(1, arms * arms + core) };
}

fn ring(x: f32, y: f32) Rgba {
    const d = (@sqrt(x * x + y * y) - 0.78) / 0.1;
    return .{ .r = 1, .g = 1, .b = 1, .a = @exp(-d * d) };
}

fn spark(x: f32, y: f32) Rgba {
    const along = std.math.clamp(1 - @abs(x), 0, 1);
    const across = y / 0.09;
    return .{ .r = 1, .g = 1, .b = 1, .a = @exp(-across * across) * along * along };
}

fn smoke(x: f32, y: f32) Rgba {
    const blobs = [_][3]f32{ .{ 0, 0, 0.62 }, .{ -0.3, 0.15, 0.42 }, .{ 0.32, 0.1, 0.45 }, .{ 0.05, -0.3, 0.4 }, .{ -0.1, 0.35, 0.36 } };
    var a: f32 = 0;
    for (blobs) |b| {
        const dx = x - b[0];
        const dy = y - b[1];
        a = @max(a, smooth(1 - @sqrt(dx * dx + dy * dy) / b[2]));
    }
    return .{ .r = 1, .g = 1, .b = 1, .a = a * 0.85 };
}

/// A coin turned `phase` radians about its vertical axis.
fn coin(x: f32, y: f32, phase: f32) Rgba {
    const w = @max(@abs(@cos(phase)), 0.14) * 0.86;
    const e = @sqrt((x / w) * (x / w) + (y / 0.86) * (y / 0.86)); // 1 at the rim
    const edge = smooth((1 - e) * 14);
    if (edge <= 0) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    const rim = smooth((e - 0.78) * 9);
    const shine = std.math.clamp(0.5 - (x + y) * 0.35, 0, 1);
    const face: [3]f32 = .{ 1.0, 0.78 + 0.18 * shine, 0.18 + 0.3 * shine };
    const dark: [3]f32 = .{ 0.82, 0.5, 0.08 };
    return .{
        .r = face[0] + (dark[0] - face[0]) * rim,
        .g = face[1] + (dark[1] - face[1]) * rim,
        .b = face[2] + (dark[2] - face[2]) * rim,
        .a = edge,
    };
}


fn paint(a: std.mem.Allocator, io: std.Io, out: std.Io.Dir, name: []const u8, ctx: anytype, comptime f: anytype) !void {
    var pixels: [size * size]Px = undefined;
    for (0..size) |iy| {
        for (0..size) |ix| {
            const c: Rgba = f(ctx, at(ix), at(iy));
            pixels[iy * size + ix] = .{
                byte(c.r),
                byte(c.g),
                byte(c.b),
                byte(c.a),
            };
        }
    }
    const bytes = try png.encode(a, &pixels);
    try out.writeFile(io, .{ .sub_path = name, .data = bytes });
}

fn byte(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) return error.MissingOutputDirectory;
    var out = try std.Io.Dir.cwd().createDirPathOpen(io, args[1], .{});
    defer out.close(io);

    try paint(a, io, out, "dot.png", {}, struct {
        fn f(_: void, x: f32, y: f32) Rgba {
            return dot(x, y);
        }
    }.f);
    try paint(a, io, out, "star.png", @as(f32, 1), struct {
        fn f(s: f32, x: f32, y: f32) Rgba {
            return star(x, y, s);
        }
    }.f);
    try paint(a, io, out, "ring.png", {}, struct {
        fn f(_: void, x: f32, y: f32) Rgba {
            return ring(x, y);
        }
    }.f);
    try paint(a, io, out, "spark.png", {}, struct {
        fn f(_: void, x: f32, y: f32) Rgba {
            return spark(x, y);
        }
    }.f);
    try paint(a, io, out, "smoke.png", {}, struct {
        fn f(_: void, x: f32, y: f32) Rgba {
            return smoke(x, y);
        }
    }.f);
    const phases = [_]f32{ 0, std.math.pi / 4.0, std.math.pi / 2.0, 3 * std.math.pi / 4.0 };
    for (phases, 0..) |phase, i| {
        try paint(a, io, out, try std.fmt.allocPrint(a, "coin_{d}.png", .{i}), phase, struct {
            fn f(p: f32, x: f32, y: f32) Rgba {
                return coin(x, y, p);
            }
        }.f);
    }
    const scales = [_]f32{ 0.5, 0.75, 1.0 };
    for (scales, 0..) |scale, i| {
        try paint(a, io, out, try std.fmt.allocPrint(a, "twinkle_{d}.png", .{i}), scale, struct {
            fn f(s: f32, x: f32, y: f32) Rgba {
                return star(x, y, s);
            }
        }.f);
    }

    try out.writeFile(io, .{ .sub_path = "sprites.anim.zon", .data =
        \\.{
        \\    .default_pivot = .{ 0.5, 0.5 },
        \\    .default_ms = 90,
        \\    .clips = .{
        \\        .{ .name = .dot, .frames = .{"dot.png"} },
        \\        .{ .name = .star, .frames = .{"star.png"} },
        \\        .{ .name = .ring, .frames = .{"ring.png"} },
        \\        .{ .name = .spark, .frames = .{"spark.png"} },
        \\        .{ .name = .smoke, .frames = .{"smoke.png"} },
        \\        .{ .name = .coin, .frames = .{"coin_*"} },
        \\        .{ .name = .twinkle, .frames = .{"twinkle_*"} },
        \\    },
        \\}
        \\
    });
}
