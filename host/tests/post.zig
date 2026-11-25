//! Render targets and the post chain (docs/host.md, "Render targets and post-processing"): pixels against CPU
//! references, the world/UI split, the frame-boundary rule, tier pass counts and the post-off default path.
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const ui = host.ui;
const sdl = host.sdl;
const post = @import("../src/gpu/post.zig");

const Color = ui.draw.Color;

fn gpuDevice() !gpu.Device {
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, "offscreen", sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    return gpu.Device.init() catch {
        sdl.SDL_Quit();
        return error.SkipZigTest;
    };
}

fn rgb(r: u8, g: u8, b: u8) Color {
    return .{ .r = r, .g = g, .b = b, .a = 255 };
}

fn solid(x: f32, y: f32, w: f32, h: f32, c: Color) gpu.World {
    return .{ .solid = .{ .dst = .{ .x = x, .y = y, .w = w, .h = h }, .tint = c } };
}

/// One frame inside the compose window, as a game's `render` callback runs it.
fn composed(drawer: *gpu.Drawer, target: gpu.Offscreen, frame: gpu.Frame) !gpu.Stats {
    gpu.Guard.compose_open = true;
    defer gpu.Guard.compose_open = false;
    return drawer.render(target, frame);
}

fn readPixels(target: *gpu.Offscreen, pixels: []u8) !void {
    try target.readRgba(pixels);
}

fn expectNear(label: []const u8, actual: []const u8, expected: []const u8, tolerance: u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    var worst: u8 = 0;
    var at: usize = 0;
    for (expected, actual, 0..) |e, a, i| {
        const d = if (e > a) e - a else a - e;
        if (d > worst) {
            worst = d;
            at = i;
        }
    }
    if (worst > tolerance) {
        std.debug.print("{s}: differs from the reference by up to {d} at byte {d} (expected {d}, got {d}), tolerance {d}\n", .{ label, worst, at, expected[at], actual[at], tolerance });
        return error.PixelMismatch;
    }
}

fn toByte(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
}

fn smoothstep(a: f32, b: f32, x: f32) f32 {
    const t = std.math.clamp((x - a) / (b - a), 0, 1);
    return t * t * (3 - 2 * t);
}

/// A scene of 8 x 8 blocks of pseudo-random colours over a `size` x `size` target, with its pixels as bytes (RGBA).
const Scene = struct {
    size: usize,
    commands: []gpu.World,
    pixels: []u8,

    fn init(a: std.mem.Allocator, size: usize, seed: u64) !Scene {
        const cells = 8;
        const cell = size / cells;
        const commands = try a.alloc(gpu.World, cells * cells);
        const pixels = try a.alloc(u8, size * size * 4);
        var prng = std.Random.DefaultPrng.init(seed);
        for (0..cells) |cy| for (0..cells) |cx| {
            const c = rgb(prng.random().int(u8), prng.random().int(u8), prng.random().int(u8));
            commands[cy * cells + cx] = solid(@floatFromInt(cx * cell), @floatFromInt(cy * cell), @floatFromInt(cell), @floatFromInt(cell), c);
            for (0..cell) |y| for (0..cell) |x| {
                const at = ((cy * cell + y) * size + cx * cell + x) * 4;
                pixels[at..][0..4].* = .{ c.r, c.g, c.b, 255 };
            };
        };
        return .{ .size = size, .commands = commands, .pixels = pixels };
    }

    fn deinit(s: Scene, a: std.mem.Allocator) void {
        a.free(s.commands);
        a.free(s.pixels);
    }
};

const clear_color: Color = rgb(0, 0, 0);

/// A strip LUT of size `n` (n * n wide, n high): `map` takes the lattice colour in 0 to 1 and returns the entry's.
fn lutStrip(a: std.mem.Allocator, n: usize, map: *const fn ([3]f32) [3]f32) ![]u8 {
    const pixels = try a.alloc(u8, n * n * n * 4);
    for (0..n) |g| for (0..n * n) |x| {
        const slice = x / n;
        const r = x % n;
        const in: [3]f32 = .{
            @as(f32, @floatFromInt(r)) / @as(f32, @floatFromInt(n - 1)),
            @as(f32, @floatFromInt(g)) / @as(f32, @floatFromInt(n - 1)),
            @as(f32, @floatFromInt(slice)) / @as(f32, @floatFromInt(n - 1)),
        };
        const out = map(in);
        pixels[(g * n * n + x) * 4 ..][0..4].* = .{ toByte(out[0]), toByte(out[1]), toByte(out[2]), 255 };
    };
    return pixels;
}

fn identity(c: [3]f32) [3]f32 {
    return c;
}

fn invert(c: [3]f32) [3]f32 {
    return .{ 1 - c[0], 1 - c[1], 1 - c[2] };
}

fn rotate(c: [3]f32) [3]f32 {
    return .{ c[2], c[0], c[1] };
}

fn withPost(layers: []const gpu.Layer, params: gpu.PostParams, scene: []const gpu.World, tail: []const gpu.Layer, storage: []gpu.Layer) []const gpu.Layer {
    _ = layers;
    storage[0] = .post_world;
    storage[1] = .{ .world = scene };
    storage[2] = .{ .post = params };
    for (tail, 0..) |layer, i| storage[3 + i] = layer;
    return storage[0 .. 3 + tail.len];
}

/// Renders `scene` through the chain with `params` into a `size` square target and returns its pixels.
fn renderPost(drawer: *gpu.Drawer, target: *gpu.Offscreen, scene: []const gpu.World, params: gpu.PostParams, pixels: []u8) !gpu.Stats {
    var storage: [4]gpu.Layer = undefined;
    const layers = withPost(&.{}, params, scene, &.{}, &storage);
    const stats = try composed(drawer, target.*, .{ .clear = clear_color, .layers = layers });
    try readPixels(target, pixels);
    return stats;
}

test "post off by default: nothing is created and the output is the frame without post layers" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const counters = gpu.gpu_counters;
    const a = std.testing.allocator;
    const size = 64;
    const scene = try Scene.init(a, size, 1);
    defer scene.deinit(a);
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var plain_pixels: [size * size * 4]u8 = undefined;
    var pixels: [size * size * 4]u8 = undefined;

    var never = try gpu.Drawer.init(a, device, .{ .max_quads = 128 });
    defer never.deinit();
    try never.warm(.{ .target = target });
    const plain = try composed(&never, target, .{ .clear = clear_color, .layers = &.{.{ .world = scene.commands }} });
    try readPixels(&target, &plain_pixels);
    const before = counters.*;
    const stats = try renderPost(&never, &target, scene.commands, .{ .flash = .{ .amount = 1 } }, &pixels);
    try std.testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
    try std.testing.expectEqual(@as(u64, 0), counters.textures_created - before.textures_created);
    try std.testing.expectEqual(plain.passes, stats.passes);
    try std.testing.expectEqual(@as(usize, 1), stats.passes);
    try std.testing.expectEqual(@as(usize, 0), stats.post_passes);
    try std.testing.expectEqual(plain.draws, stats.draws);
    try std.testing.expect(never.post.world == null);
    try std.testing.expectEqualSlices(u8, &plain_pixels, &pixels);

    // Enabled at the off tier: the same.
    var off = try gpu.Drawer.init(a, device, .{ .max_quads = 128 });
    defer off.deinit();
    try off.enablePost(.{ .quality = .off });
    try off.warm(.{ .target = target });
    const off_before = counters.*;
    const off_stats = try renderPost(&off, &target, scene.commands, .{ .flash = .{ .amount = 1 } }, &pixels);
    try std.testing.expectEqual(@as(u64, 0), counters.violations - off_before.violations);
    try std.testing.expectEqual(@as(u64, 0), counters.textures_created - off_before.textures_created);
    try std.testing.expectEqual(@as(usize, 1), off_stats.passes);
    try std.testing.expectEqual(@as(usize, 0), off_stats.post_passes);
    try std.testing.expect(off.post.world == null);
    try std.testing.expectEqualSlices(u8, &plain_pixels, &pixels);
}

test "neutral post is a copy at full scale, materials included" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const a = std.testing.allocator;
    const size = 64;
    const scene = try Scene.init(a, size, 2);
    defer scene.deinit(a);
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 128 });
    defer drawer.deinit();
    try drawer.enableMaterials();
    try drawer.enablePost(.{ .quality = .high });
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const texels = [_]u8{ 255, 255, 255, 255 } ++ .{ 255, 255, 255, 255 } ++ .{ 255, 255, 255, 255 } ++ .{ 255, 255, 255, 255 };
    const tex = try drawer.loadRgba(&texels, 2, 2, 8);
    defer drawer.releaseTexture(tex);
    const material: gpu.Material = .tint(rgb(255, 64, 0), .multiply);
    var world: [65]gpu.World = undefined;
    @memcpy(world[0..64], scene.commands);
    world[64] = .{ .sprite = .{
        .texture = tex,
        .src = .{ .x = 0, .y = 0, .w = 2, .h = 2 },
        .dst = .{ .x = 8, .y = 8, .w = 32, .h = 32 },
        .tint = rgb(255, 255, 255),
        .material = &material,
    } };
    try drawer.warm(.{ .target = target });
    var plain: [size * size * 4]u8 = undefined;
    var pixels: [size * size * 4]u8 = undefined;
    _ = try composed(&drawer, target, .{ .clear = clear_color, .layers = &.{.{ .world = &world }} });
    try readPixels(&target, &plain);
    const stats = try renderPost(&drawer, &target, &world, .{}, &pixels);
    // The world pass, the composite's main pass; no bloom without intensity.
    try std.testing.expectEqual(@as(usize, 2), stats.passes);
    try std.testing.expectEqual(@as(usize, 1), stats.post_passes);
    try expectNear("neutral composite", &pixels, &plain, 1);
    // The tint material is visible in the result: the sprite area is not the scene's colour.
    try std.testing.expect(!std.mem.eql(u8, plain[(24 * size + 24) * 4 ..][0..3], scene.pixels[(24 * size + 24) * 4 ..][0..3]));
}

test "vignette matches the reference at the corners and the centre" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const a = std.testing.allocator;
    const size = 64;
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 128 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .high });
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    try drawer.warm(.{ .target = target });
    const base = rgb(200, 100, 50);
    const scene = [_]gpu.World{solid(0, 0, size, size, base)};
    var pixels: [size * size * 4]u8 = undefined;
    var expected: [size * size * 4]u8 = undefined;
    const cases = [_]gpu.PostParams{
        .{ .vignette = .{ .intensity = 1, .radius = 0.4, .softness = 0.4, .color = rgb(0, 0, 0) } },
        .{ .vignette = .{ .intensity = 0.6, .radius = 0.2, .softness = 0.7, .color = rgb(255, 0, 40) } },
    };
    for (cases) |params| {
        _ = try renderPost(&drawer, &target, &scene, params, &pixels);
        const v = params.vignette;
        const tint = [3]f32{ @as(f32, @floatFromInt(v.color.r)) / 255, @as(f32, @floatFromInt(v.color.g)) / 255, @as(f32, @floatFromInt(v.color.b)) / 255 };
        for (0..size) |y| for (0..size) |x| {
            const u = (@as(f32, @floatFromInt(x)) + 0.5) / size - 0.5;
            const w = (@as(f32, @floatFromInt(y)) + 0.5) / size - 0.5;
            const d = @sqrt(u * u + w * w) * std.math.sqrt2;
            const f = smoothstep(v.radius, v.radius + v.softness, d) * v.intensity;
            const src = [3]u8{ base.r, base.g, base.b };
            for (0..3) |c| {
                const s = @as(f32, @floatFromInt(src[c])) / 255;
                expected[(y * size + x) * 4 + c] = toByte(s + (tint[c] - s) * f);
            }
            expected[(y * size + x) * 4 + 3] = 255;
        };
        try expectNear("vignette", &pixels, &expected, 2);
    }
    // The first case: the centre is untouched and the corners are nearly black.
    _ = try renderPost(&drawer, &target, &scene, cases[0], &pixels);
    try std.testing.expectEqualSlices(u8, &.{ 200, 100, 50, 255 }, pixels[(32 * size + 32) * 4 ..][0..4]);
    for (pixels[0..3]) |c| try std.testing.expect(c < 12);
}

test "flash at 0, 0.5 and 1" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const a = std.testing.allocator;
    const size = 32;
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .high });
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    try drawer.warm(.{ .target = target });
    const base = rgb(40, 120, 200);
    const scene = [_]gpu.World{solid(0, 0, size, size, base)};
    var pixels: [size * size * 4]u8 = undefined;
    for ([_]f32{ 0, 0.5, 1 }) |amount| {
        _ = try renderPost(&drawer, &target, &scene, .{ .flash = .{ .color = rgb(255, 0, 100), .amount = amount } }, &pixels);
        const expected = [4]u8{
            toByte((40.0 + (255.0 - 40.0) * amount) / 255),
            toByte((120.0 + (0.0 - 120.0) * amount) / 255),
            toByte((200.0 + (100.0 - 200.0) * amount) / 255),
            255,
        };
        for ([_]usize{ 0, size * size / 2 + 5, size * size - 1 }) |at| try expectNear("flash", pixels[at * 4 ..][0..4], &expected, 2);
    }
}

test "colour grade: identity changes nothing, known LUTs map known colours, strength mixes" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const a = std.testing.allocator;
    const size = 64;
    const scene = try Scene.init(a, size, 3);
    defer scene.deinit(a);
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 128 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .high });
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    try drawer.warm(.{ .target = target });
    var pixels: [size * size * 4]u8 = undefined;
    var expected: [size * size * 4]u8 = undefined;

    const Case = struct { map: *const fn ([3]f32) [3]f32, strength: f32 };
    const cases = [_]Case{ .{ .map = identity, .strength = 1 }, .{ .map = invert, .strength = 1 }, .{ .map = rotate, .strength = 1 }, .{ .map = invert, .strength = 0.5 } };
    for (cases, 0..) |case, k| {
        // Both strip sizes the docs name: 256 x 16 and 1024 x 32.
        for ([_]usize{ 16, 32 }) |n| {
            const lut_pixels = try lutStrip(a, n, case.map);
            defer a.free(lut_pixels);
            const lut = try drawer.loadRgba(lut_pixels, @intCast(n * n), @intCast(n), @intCast(n * n * 4));
            defer drawer.releaseTexture(lut);
            _ = try renderPost(&drawer, &target, scene.commands, .{ .grade = .{ .lut = lut, .strength = case.strength } }, &pixels);
            for (0..size * size) |i| {
                const c = [3]f32{ @as(f32, @floatFromInt(scene.pixels[i * 4])) / 255, @as(f32, @floatFromInt(scene.pixels[i * 4 + 1])) / 255, @as(f32, @floatFromInt(scene.pixels[i * 4 + 2])) / 255 };
                const mapped = case.map(c);
                for (0..3) |ch| expected[i * 4 + ch] = toByte(c[ch] + (mapped[ch] - c[ch]) * case.strength);
                expected[i * 4 + 3] = 255;
            }
            var label_buffer: [48]u8 = undefined;
            try expectNear(try std.fmt.bufPrint(&label_buffer, "grade case {d} LUT {d}", .{ k, n }), &pixels, &expected, 3);
        }
    }
    // A LUT that is not N * N by N is refused when the frame is prepared, before anything draws.
    const bad = try drawer.loadRgba(&(@as([64]u8, @splat(255))), 4, 4, 16);
    defer drawer.releaseTexture(bad);
    try std.testing.expectError(error.BadLut, renderPost(&drawer, &target, scene.commands, .{ .grade = .{ .lut = bad, .strength = 1 } }, &pixels));
}

const Image = struct {
    w: usize,
    h: usize,
    px: []f32,

    fn init(a: std.mem.Allocator, w: usize, h: usize) !Image {
        const px = try a.alloc(f32, w * h * 3);
        @memset(px, 0);
        return .{ .w = w, .h = h, .px = px };
    }

    fn deinit(i: Image, a: std.mem.Allocator) void {
        a.free(i.px);
    }

    fn at(i: Image, x: isize, y: isize) [3]f32 {
        const cx: usize = @intCast(std.math.clamp(x, 0, @as(isize, @intCast(i.w)) - 1));
        const cy: usize = @intCast(std.math.clamp(y, 0, @as(isize, @intCast(i.h)) - 1));
        return i.px[(cy * i.w + cx) * 3 ..][0..3].*;
    }

    /// Bilinear fetch at normalized (u, v), clamped to the edge, texel centres at half-integers.
    fn sample(i: Image, u: f32, v: f32) [3]f32 {
        const x = u * @as(f32, @floatFromInt(i.w)) - 0.5;
        const y = v * @as(f32, @floatFromInt(i.h)) - 0.5;
        const fx = x - @floor(x);
        const fy = y - @floor(y);
        const x0: isize = @intFromFloat(@floor(x));
        const y0: isize = @intFromFloat(@floor(y));
        var out: [3]f32 = undefined;
        const p00 = i.at(x0, y0);
        const p10 = i.at(x0 + 1, y0);
        const p01 = i.at(x0, y0 + 1);
        const p11 = i.at(x0 + 1, y0 + 1);
        for (0..3) |c| out[c] = (p00[c] * (1 - fx) + p10[c] * fx) * (1 - fy) + (p01[c] * (1 - fx) + p11[c] * fx) * fy;
        return out;
    }

    fn quantize(i: Image) void {
        for (i.px) |*v| v.* = @as(f32, @floatFromInt(toByte(v.*))) / 255;
    }
};

fn bright(c: [3]f32, threshold: f32, knee: f32) [3]f32 {
    const peak = @max(c[0], @max(c[1], c[2]));
    var soft = std.math.clamp(peak - threshold + knee, 0, 2 * knee);
    soft = soft * soft / (4 * knee + 0.0001);
    const scale = @max(soft, peak - threshold) / @max(peak, 0.0001);
    return .{ c[0] * scale, c[1] * scale, c[2] * scale };
}

/// The bloom chain and composite on the CPU for a world image `world` (premultiplied RGB, 0 to 1), `levels` mips.
fn referenceBloom(a: std.mem.Allocator, world: Image, params: gpu.PostParams, levels: usize, out: []u8) !void {
    var mips: [post.max_mips]Image = undefined;
    var made: usize = 0;
    defer for (mips[0..made]) |m| m.deinit(a);
    for (0..levels) |i| {
        const size = post.mipSize(@intCast(world.w), @intCast(world.h), i);
        mips[i] = try Image.init(a, size[0], size[1]);
        made += 1;
        const src = if (i == 0) world else mips[i - 1];
        const dst = mips[i];
        const hx = 1 / @as(f32, @floatFromInt(src.w));
        const hy = 1 / @as(f32, @floatFromInt(src.h));
        for (0..dst.h) |y| for (0..dst.w) |x| {
            const u = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(dst.w));
            const v = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(dst.h));
            var sum = [3]f32{ 0, 0, 0 };
            const taps = [5][3]f32{ .{ 0, 0, 4 }, .{ -hx, -hy, 1 }, .{ hx, -hy, 1 }, .{ -hx, hy, 1 }, .{ hx, hy, 1 } };
            for (taps) |t| {
                var c = src.sample(u + t[0], v + t[1]);
                if (i == 0) c = bright(c, params.bloom.threshold, params.bloom.knee);
                for (0..3) |k| sum[k] += c[k] * t[2];
            }
            for (0..3) |k| dst.px[(y * dst.w + x) * 3 + k] = sum[k] * 0.125;
        };
        dst.quantize();
    }
    var i = levels;
    while (i > 1) {
        i -= 1;
        const dst = mips[i - 1];
        const src = mips[i];
        const hx = 0.5 / @as(f32, @floatFromInt(src.w));
        const hy = 0.5 / @as(f32, @floatFromInt(src.h));
        for (0..dst.h) |y| for (0..dst.w) |x| {
            const u = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(dst.w));
            const v = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(dst.h));
            const taps = [8][3]f32{
                .{ -2 * hx, 0, 1 }, .{ 2 * hx, 0, 1 }, .{ 0, -2 * hy, 1 }, .{ 0, 2 * hy, 1 },
                .{ -hx, -hy, 2 },   .{ hx, -hy, 2 },   .{ -hx, hy, 2 },    .{ hx, hy, 2 },
            };
            var sum = [3]f32{ 0, 0, 0 };
            for (taps) |t| {
                const c = src.sample(u + t[0], v + t[1]);
                for (0..3) |k| sum[k] += c[k] * t[2];
            }
            for (0..3) |k| {
                const p = &dst.px[(y * dst.w + x) * 3 + k];
                p.* = @min(1, p.* + sum[k] * params.bloom.scatter / 12);
            }
        };
        dst.quantize();
    }
    for (0..world.h) |y| for (0..world.w) |x| {
        const u = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(world.w));
        const v = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(world.h));
        const base = world.at(@intCast(x), @intCast(y));
        const glow = if (levels > 0) mips[0].sample(u, v) else [3]f32{ 0, 0, 0 };
        for (0..3) |k| out[(y * world.w + x) * 4 + k] = toByte(base[k] + glow[k] * params.bloom.intensity);
        out[(y * world.w + x) * 4 + 3] = 255;
    };
}

fn bloomScene(a: std.mem.Allocator, size: usize, background: u8, spot: u8) !struct { commands: [2]gpu.World, world: Image } {
    const world = try Image.init(a, size, size);
    for (0..size * size) |i| for (0..3) |c| {
        world.px[i * 3 + c] = @as(f32, @floatFromInt(background)) / 255;
    };
    const block = 4;
    const at = size / 2 - block / 2;
    for (at..at + block) |y| for (at..at + block) |x| for (0..3) |c| {
        world.px[(y * size + x) * 3 + c] = @as(f32, @floatFromInt(spot)) / 255;
    };
    return .{
        .commands = .{ solid(0, 0, @floatFromInt(size), @floatFromInt(size), rgb(background, background, background)), solid(@floatFromInt(at), @floatFromInt(at), block, block, rgb(spot, spot, spot)) },
        .world = world,
    };
}

test "bloom: a bright spot spreads like the reference, a scene below the threshold is unchanged" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const a = std.testing.allocator;
    const size = 64;
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .high, .bloom_mips = 3 });
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    try drawer.warm(.{ .target = target });
    var pixels: [size * size * 4]u8 = undefined;
    var expected: [size * size * 4]u8 = undefined;

    const params: gpu.PostParams = .{ .bloom = .{ .threshold = 0.5, .knee = 0.2, .intensity = 1, .scatter = 0.7 } };
    const lit = try bloomScene(a, size, 20, 255);
    defer lit.world.deinit(a);
    const stats = try renderPost(&drawer, &target, &lit.commands, params, &pixels);
    // World pass, 3 down + 2 up, the main pass.
    try std.testing.expectEqual(@as(usize, 7), stats.passes);
    try std.testing.expectEqual(@as(usize, 6), stats.post_passes);
    try referenceBloom(a, lit.world, params, 3, &expected);
    try expectNear("bloom", &pixels, &expected, 3);
    // It spread: texels near the spot are brighter than the background, falling off with distance; the far corner is not.
    const spot = size / 2;
    try std.testing.expect(pixels[(spot * size + spot + 5) * 4] > 20 + 3);
    try std.testing.expectEqual(@as(u8, 20), pixels[0]);
    try std.testing.expect(pixels[(spot * size + spot + 5) * 4] < pixels[(spot * size + spot + 3) * 4]);

    // Below the threshold: nothing feeds the chain, so the output is the world.
    const dim = try bloomScene(a, size, 40, 60);
    defer dim.world.deinit(a);
    _ = try renderPost(&drawer, &target, &dim.commands, params, &pixels);
    var plain: [size * size * 4]u8 = undefined;
    for (0..size * size) |i| {
        const v: u8 = toByte(dim.world.px[i * 3]);
        plain[i * 4 ..][0..4].* = .{ v, v, v, 255 };
    }
    try expectNear("below threshold", &pixels, &plain, 1);

    // Intensity 0 runs no bloom pass at all.
    const quiet = try renderPost(&drawer, &target, &lit.commands, .{ .bloom = .{ .threshold = 0.5, .intensity = 0 } }, &pixels);
    try std.testing.expectEqual(@as(usize, 2), quiet.passes);
    try std.testing.expectEqual(@as(usize, 1), quiet.post_passes);
}

test "UI drawn after post is crisp and unaffected" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const a = std.testing.allocator;
    const size = 64;
    const scene = try Scene.init(a, size, 4);
    defer scene.deinit(a);
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 128 });
    defer drawer.deinit();
    // Half scale: the world is soft, the UI must still land on exact pixels.
    try drawer.enablePost(.{ .quality = .low, .scale = 0.5 });
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    try drawer.warm(.{ .target = target });
    const panel = [_]ui.draw.Command{.{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = 21, .h = 13 }, .tint = rgb(10, 200, 30) } }};
    var storage: [4]gpu.Layer = undefined;
    const params: gpu.PostParams = .{
        .vignette = .{ .intensity = 1, .radius = 0, .softness = 0.5, .color = rgb(255, 255, 255) },
        .flash = .{ .color = rgb(255, 0, 0), .amount = 0.5 },
    };
    const layers = withPost(&.{}, params, scene.commands, &.{.{ .ui = .{ .commands = &panel } }}, &storage);
    _ = try composed(&drawer, target, .{ .clear = clear_color, .layers = layers });
    var pixels: [size * size * 4]u8 = undefined;
    try readPixels(&target, &pixels);
    for (0..13) |y| for (0..21) |x| {
        try std.testing.expectEqualSlices(u8, &.{ 10, 200, 30, 255 }, pixels[(y * size + x) * 4 ..][0..4]);
    };
    // Just outside the panel the post is in effect (flash and vignette pull towards white and red).
    try std.testing.expect(pixels[(13 * size + 5) * 4] >= 127);
    try std.testing.expect(!std.mem.eql(u8, pixels[(13 * size + 5) * 4 ..][0..3], &.{ 10, 200, 30 }));
    // The pixel after the panel's last column is not the panel's colour either.
    try std.testing.expect(!std.mem.eql(u8, pixels[(5 * size + 21) * 4 ..][0..3], &.{ 10, 200, 30 }));
}

test "scaled world target: layers draw in drawable pixels, and clips scale with it" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const a = std.testing.allocator;
    const size = 64;
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .low, .scale = 0.5 });
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    try drawer.warm(.{ .target = target });
    const scene = [_]gpu.World{
        solid(0, 0, size, size, rgb(0, 0, 255)),
        solid(16, 16, 32, 32, rgb(255, 255, 0)),
    };
    var pixels: [size * size * 4]u8 = undefined;
    _ = try renderPost(&drawer, &target, &scene, .{}, &pixels);
    try std.testing.expectEqual(@as(u32, 32), drawer.post.width);
    try std.testing.expectEqual(@as(u32, 32), drawer.post.height);
    // The yellow square covers logical 16..48: its middle and the blue outside are exact; the edge is within a texel.
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 0, 255 }, pixels[(32 * size + 32) * 4 ..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, pixels[(4 * size + 4) * 4 ..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, pixels[(32 * size + 60) * 4 ..][0..4]);
    const inside = pixels[(32 * size + 19) * 4 ..][0..3];
    try std.testing.expect(inside[0] == 255 and inside[1] == 255);
    const outside = pixels[(32 * size + 12) * 4 ..][0..3];
    try std.testing.expect(outside[0] == 0 and outside[1] == 0);
}

test "tiers: pass counts and target sizes are as documented" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const a = std.testing.allocator;
    const size = 64;
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const scene = [_]gpu.World{solid(0, 0, size, size, rgb(90, 90, 90))};
    const params: gpu.PostParams = .{ .bloom = .{ .threshold = 0.1, .intensity = 0.5 }, .vignette = .{ .intensity = 0.3 } };
    const Row = struct { quality: gpu.PostQuality, passes: usize, post_passes: usize, world: u32, mips: u8 };
    const rows = [_]Row{
        .{ .quality = .off, .passes = 1, .post_passes = 0, .world = 0, .mips = 0 },
        .{ .quality = .low, .passes = 2, .post_passes = 1, .world = 64, .mips = 0 },
        .{ .quality = .medium, .passes = 7, .post_passes = 6, .world = 64, .mips = 3 },
        .{ .quality = .high, .passes = 11, .post_passes = 10, .world = 64, .mips = 5 },
    };
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .off });
    try drawer.warm(.{ .target = target });
    var headless = try gpu.HeadlessDrawer.init(a, .{ .max_quads = 16 });
    defer headless.deinit();
    try headless.enablePost(.{ .quality = .off });
    var pixels: [size * size * 4]u8 = undefined;
    for (rows) |row| {
        try drawer.setPostConfig(.{ .quality = row.quality });
        const stats = try renderPost(&drawer, &target, &scene, params, &pixels);
        try std.testing.expectEqual(row.passes, stats.passes);
        try std.testing.expectEqual(row.post_passes, stats.post_passes);
        try std.testing.expectEqual(row.mips, drawer.post.mip_count);
        if (row.world != 0) {
            try std.testing.expectEqual(row.world, drawer.post.width);
            try std.testing.expectEqual(row.world, drawer.post.height);
            for (0..row.mips) |i| {
                const s = post.mipSize(row.world, row.world, i);
                try std.testing.expectEqual(row.world >> @intCast(i + 1), s[0]);
            }
        }
        // The headless path counts the same passes and draws.
        try headless.setPostConfig(.{ .quality = row.quality });
        var storage: [3]gpu.Layer = undefined;
        const layers = withPost(&.{}, params, &scene, &.{}, &storage);
        const dry = try headless.prepare(size, size, .{ .clear = clear_color, .layers = layers });
        try std.testing.expectEqual(row.passes, dry.passes);
        try std.testing.expectEqual(row.post_passes, dry.post_passes);
        try std.testing.expectEqual(stats.draws, dry.draws);
        try std.testing.expectEqual(drawer.frameDigest(), headless.digest());
    }
    // Overrides: scale and mips are the tier's unless the game says otherwise.
    try drawer.setPostConfig(.{ .quality = .high, .scale = 0.5, .bloom_mips = 2 });
    const stats = try renderPost(&drawer, &target, &scene, params, &pixels);
    try std.testing.expectEqual(@as(usize, 1 + 3 + 1), stats.passes);
    try std.testing.expectEqual(@as(u32, 32), drawer.post.width);
    // The bloom textures are counted in the resident bytes, and dropping to off gives them back at the next frame.
    try std.testing.expect(drawer.post.bytes() > 0);
    const with_post = drawer.residentBytes();
    try drawer.setPostConfig(.{ .quality = .off });
    _ = try renderPost(&drawer, &target, &scene, params, &pixels);
    try std.testing.expect(drawer.post.world == null);
    try std.testing.expectEqual(@as(u64, 0), drawer.post.bytes());
    try std.testing.expect(drawer.residentBytes() < with_post);
}

test "an empty world bracket still clears the world target" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const a = std.testing.allocator;
    const size = 32;
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .high });
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var pixels: [size * size * 4]u8 = undefined;
    // A full frame first, so a skipped clear would leave its red behind in the world target.
    const red = [_]gpu.World{solid(0, 0, size, size, rgb(255, 0, 0))};
    _ = try renderPost(&drawer, &target, &red, .{}, &pixels);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, pixels[0..4]);
    var storage: [4]gpu.Layer = undefined;
    const layers = withPost(&.{}, .{}, &.{}, &.{}, &storage);
    const stats = try composed(&drawer, target, .{ .clear = rgb(0, 40, 0), .layers = layers });
    try readPixels(&target, &pixels);
    try std.testing.expectEqual(@as(usize, 2), stats.passes);
    try std.testing.expectEqualSlices(u8, &.{ 0, 40, 0, 255 }, pixels[(size * 16 + 16) * 4 ..][0..4]);
}

test "targets are created and resized only at the frame boundary, including on the first post frame" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const counters = gpu.gpu_counters;
    const a = std.testing.allocator;
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .high, .bloom_mips = 2 });
    var small = try gpu.Offscreen.init(device, 64, 64);
    defer small.deinit();
    var wide = try gpu.Offscreen.init(device, 96, 80);
    defer wide.deinit();
    // No warm with a post frame: the first post frame creates the targets itself.
    const scene = [_]gpu.World{solid(0, 0, 64, 64, rgb(200, 200, 200))};
    const params: gpu.PostParams = .{ .bloom = .{ .threshold = 0.1, .intensity = 1 } };
    var storage: [3]gpu.Layer = undefined;
    const layers = withPost(&.{}, params, &scene, &.{}, &storage);
    var before = counters.*;
    _ = try composed(&drawer, small, .{ .layers = layers });
    try std.testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
    try std.testing.expectEqual(@as(u64, 3), counters.textures_created - before.textures_created);
    try std.testing.expectEqual(@as(u32, 3), drawer.post.created);
    // Same size: nothing is created.
    before = counters.*;
    _ = try composed(&drawer, small, .{ .layers = layers });
    try std.testing.expectEqual(@as(u64, 0), counters.textures_created - before.textures_created);
    // A resize (the window or target changed): recreated at the boundary, no violation.
    before = counters.*;
    _ = try composed(&drawer, wide, .{ .layers = layers });
    try std.testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
    try std.testing.expectEqual(@as(u64, 3), counters.textures_created - before.textures_created);
    try std.testing.expectEqual(@as(u32, 96), drawer.post.width);
    try std.testing.expectEqual(@as(u32, 80), drawer.post.height);
    // A tier change inside the compose window only records the config; the targets follow at the next boundary.
    before = counters.*;
    gpu.Guard.compose_open = true;
    try drawer.setPostConfig(.{ .quality = .low, .scale = 0.5 });
    gpu.Guard.compose_open = false;
    try std.testing.expectEqual(@as(u64, 0), counters.textures_created - before.textures_created);
    _ = try composed(&drawer, wide, .{ .layers = layers });
    try std.testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
    try std.testing.expectEqual(@as(u32, 48), drawer.post.width);
    try std.testing.expectEqual(@as(u8, 0), drawer.post.mip_count);
    // Enabling inside the compose window is refused: pipelines are not built mid-frame.
    var late = try gpu.Drawer.init(a, device, .{ .max_quads = 16 });
    defer late.deinit();
    gpu.Guard.compose_open = true;
    defer gpu.Guard.compose_open = false;
    try std.testing.expectError(error.PostEnabledWhileComposing, late.enablePost(.{}));
}

test "alternating output sizes recreate the targets every frame and say so once" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const a = std.testing.allocator;
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .low });
    var small = try gpu.Offscreen.init(device, 32, 32);
    defer small.deinit();
    var wide = try gpu.Offscreen.init(device, 48, 40);
    defer wide.deinit();
    const scene = [_]gpu.World{solid(0, 0, 32, 32, rgb(10, 20, 30))};
    var storage: [3]gpu.Layer = undefined;
    const layers = withPost(&.{}, .{}, &scene, &.{}, &storage);
    for (0..2) |_| {
        _ = try composed(&drawer, small, .{ .layers = layers });
        _ = try composed(&drawer, wide, .{ .layers = layers });
    }
    try std.testing.expect(drawer.post.warned);
    try std.testing.expectEqual(@as(u32, 4), drawer.post.streak);
    // One size, frame after frame: nothing more is created.
    _ = try composed(&drawer, wide, .{ .layers = layers });
    _ = try composed(&drawer, wide, .{ .layers = layers });
    try std.testing.expectEqual(@as(u32, 4), drawer.post.created);
}

test "post layers must pair, in every tier" {
    const a = std.testing.allocator;
    var headless = try gpu.HeadlessDrawer.init(a, .{ .max_quads = 16 });
    defer headless.deinit();
    const scene = [_]gpu.World{solid(0, 0, 8, 8, rgb(1, 2, 3))};
    for ([_]gpu.PostQuality{ .off, .low }) |quality| {
        try headless.enablePost(.{ .quality = quality });
        try std.testing.expectError(error.PostUnpaired, headless.prepare(8, 8, .{ .layers = &.{ .{ .world = &scene }, .{ .post = .{} } } }));
        try std.testing.expectError(error.PostUnpaired, headless.prepare(8, 8, .{ .layers = &.{ .post_world, .{ .world = &scene } } }));
        try std.testing.expectError(error.PostNested, headless.prepare(8, 8, .{ .layers = &.{ .post_world, .post_world, .{ .post = .{} } } }));
        try std.testing.expectError(error.PostLayerOrder, headless.prepare(8, 8, .{ .layers = &.{ .post_world, .main, .{ .post = .{} } } }));
        _ = try headless.prepare(8, 8, .{ .layers = &.{ .post_world, .{ .world = &scene }, .{ .post = .{} } } });
    }
}

test "the LUT reloads in place" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const a = std.testing.allocator;
    const size = 32;
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .high });
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const scene = [_]gpu.World{solid(0, 0, size, size, rgb(50, 100, 200))};
    var pixels: [size * size * 4]u8 = undefined;
    const first = try lutStrip(a, 16, identity);
    defer a.free(first);
    // The reloaded LUT is a 1024 x 32 strip: its N differs from the game's copy of the texture value.
    const second = try lutStrip(a, 32, invert);
    defer a.free(second);
    const lut = try drawer.loadRgbaWithOptions(first, 256, 16, 1024, .{ .reloadable = true });
    const params: gpu.PostParams = .{ .grade = .{ .lut = lut, .strength = 1 } };
    _ = try renderPost(&drawer, &target, &scene, params, &pixels);
    try expectNear("before reload", pixels[0..4], &.{ 50, 100, 200, 255 }, 2);
    const next = try drawer.loadRgbaWithOptions(second, 1024, 32, 4096, .{ .reloadable = true });
    drawer.adoptReload(lut, next);
    _ = try renderPost(&drawer, &target, &scene, params, &pixels);
    _ = try renderPost(&drawer, &target, &scene, params, &pixels);
    try expectNear("after reload", pixels[0..4], &.{ 205, 155, 55, 255 }, 3);
    try std.testing.expectEqual(@as(u32, 32), drawer.textureInfo(lut).height);
    drawer.releaseTexture(lut);
}

test "a frame with post is steady-state allocation free once warm" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const size = 64;
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 16 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .high });
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const scene = [_]gpu.World{solid(0, 0, size, size, rgb(90, 90, 90))};
    var storage: [3]gpu.Layer = undefined;
    const params: gpu.PostParams = .{ .bloom = .{ .threshold = 0.1, .intensity = 0.5 }, .vignette = .{ .intensity = 0.3 }, .flash = .{ .amount = 0.2 } };
    const layers = withPost(&.{}, params, &scene, &.{}, &storage);
    try drawer.warm(.{ .target = target, .frame = .{ .clear = clear_color, .layers = layers } });
    _ = try composed(&drawer, target, .{ .clear = clear_color, .layers = layers });
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    for (0..8) |_| _ = try composed(&drawer, target, .{ .clear = clear_color, .layers = layers });
    try drawer.wait();
    try std.testing.expectEqual(allocations, counter.allocations);
    try std.testing.expectEqual(resizes, counter.resize_index);
}

test "pick a default tier by GPU name" {
    try std.testing.expectEqual(gpu.PostQuality.low, post.pickQuality("llvmpipe (LLVM 21.1.0, 256 bits)"));
    try std.testing.expectEqual(gpu.PostQuality.high, post.pickQuality("NVIDIA GeForce RTX 3060"));
}

test "a masked UI layer inside a scaled post world lands where it was authored" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const a = std.testing.allocator;
    const size = 64;
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    // Half scale: the world target is 32 x 32 for a 64 x 64 frame, so a mask in logical pixels meets physical fragments at
    // twice the coordinates and the shader must scale them back.
    try drawer.enablePost(.{ .quality = .low, .scale = 0.5 });
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    try drawer.warm(.{ .target = target });
    const panel = [_]ui.draw.Command{.{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = size, .h = size }, .tint = rgb(255, 255, 255), .mask = .{ 1, 0 } } }};
    const mask = [_]ui.draw.MaskEntry{.{ .edges = .{ .{ 16, 16, 48, 48 }, .{ 16, 16, 48, 48 } } }};
    var storage: [4]gpu.Layer = undefined;
    storage[0] = .post_world;
    storage[1] = .{ .ui = .{ .commands = &panel, .mask_table = &mask } };
    storage[2] = .{ .post = .{} };
    _ = try composed(&drawer, target, .{ .clear = clear_color, .layers = storage[0..3] });
    try std.testing.expectEqual(@as(u32, 32), drawer.post.width);
    var pixels: [size * size * 4]u8 = undefined;
    try readPixels(&target, &pixels);
    const at = struct {
        fn pixel(p: []const u8, x: usize, y: usize) []const u8 {
            return p[(y * size + x) * 4 ..][0..3];
        }
    }.pixel;
    // Well inside the square (logical 16..48) the quad shows; well outside only the clear colour does.
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255 }, at(&pixels, 32, 32));
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255 }, at(&pixels, 22, 40));
    try std.testing.expect(!std.mem.eql(u8, at(&pixels, 8, 8), &.{ 255, 255, 255 }));
    try std.testing.expect(!std.mem.eql(u8, at(&pixels, 56, 32), &.{ 255, 255, 255 }));
    try std.testing.expect(!std.mem.eql(u8, at(&pixels, 32, 56), &.{ 255, 255, 255 }));
    try std.testing.expect(!std.mem.eql(u8, at(&pixels, 12, 32), &.{ 255, 255, 255 }));
}
