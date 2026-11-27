//! Render targets and the post chain (docs/host.md, "Render targets and post-processing"): pixels against CPU
//! references, the world/UI split, the frame-boundary rule, tier pass counts and the post-off default path.
const std = @import("std");
const host = @import("../root.zig");
const gk_rng = @import("gk_rng");
const gpu = host.gpu;
const ui = host.ui;
const sdl = host.sdl;
const post = @import("../src/gpu/post.zig");

const Color = ui.draw.Color;

fn gpuDevice() !gpu.Device {
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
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
        var prng = gk_rng.Rng.init(seed);
        for (0..cells) |cy| for (0..cells) |cx| {
            const c = rgb(@as(u8, @truncate(prng.next() >> 8)), @as(u8, @truncate(prng.next() >> 8)), @as(u8, @truncate(prng.next() >> 8)));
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
        try std.testing.expectEqual(row.mips, drawer.builtin.bloom.mip_count);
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
    try std.testing.expectEqual(@as(u32, 1), drawer.post.created);
    try std.testing.expectEqual(@as(u32, 2), drawer.builtin.bloom.created);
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
    try std.testing.expectEqual(@as(u8, 0), drawer.builtin.bloom.mip_count);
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

// ---- HDR, tonemaps, posterize, dither, pixel-art upscale, grain (G3-0) ----

fn byteOf(c: u8) f32 {
    return @as(f32, @floatFromInt(c)) / 255;
}

fn at4(pixels: []const u8, w: usize, x: usize, y: usize, c: usize) u8 {
    return pixels[(y * w + x) * 4 + c];
}

/// At most `allowed` bytes of `actual` may differ from `expected` by more than `tolerance` (a value on a rounding boundary
/// can land either side on a GPU).
fn expectMostly(label: []const u8, actual: []const u8, expected: []const u8, tolerance: u8, allowed: usize) !void {
    var bad: usize = 0;
    for (expected, actual) |e, a| {
        const d = if (e > a) e - a else a - e;
        if (d > tolerance) bad += 1;
    }
    if (bad > allowed) {
        std.debug.print("{s}: {d} of {d} bytes differ by more than {d} (allowed {d})\n", .{ label, bad, expected.len, tolerance, allowed });
        return error.PixelMismatch;
    }
}

fn litScene(storage: []gpu.Layer, scene: []const gpu.World, lights: gpu.LightLayer, params: gpu.PostParams) []const gpu.Layer {
    storage[0] = .post_world;
    storage[1] = .{ .world = scene };
    storage[2] = .{ .lights = lights };
    storage[3] = .{ .post = params };
    return storage[0..4];
}

const hdr_medium: gpu.PostConfig = .{ .quality = .medium, .hdr = true };

test "HDR: lights brighten past the albedo, the sum above 1 survives to the exposure, and RGBA8 clamps it" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const size = 32;
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    // Albedo 0.4; the ambient is white (1) and a flat light adds 2: the sum is 3, so the lit pixel is 1.2 in the world target.
    const albedo = rgb(102, 102, 102);
    const scene = [_]gpu.World{solid(0, 0, size, size, albedo)};
    const lights = [_]gpu.PointLight{.{ .pos = .{ 16, 16 }, .radius = 100, .intensity = 2, .falloff = 0 }};
    const layer: gpu.LightLayer = .{ .ambient = rgb(255, 255, 255), .point = &lights };
    var pixels: [size * size * 4]u8 = undefined;
    var storage: [4]gpu.Layer = undefined;
    // HDR: exposure -2 stops (x 0.25) of 0.4 * 3 = 1.2 gives 0.3, so the sum was not clamped.
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 64 });
    defer drawer.deinit();
    try drawer.enableLighting(.{ .quality = .medium, .scale = 1 });
    try drawer.enablePost(hdr_medium);
    try drawer.warm(.{ .target = target });
    const params: gpu.PostParams = .{ .tonemap = .none, .exposure_ev = -2 };
    _ = try composed(&drawer, target, .{ .clear = clear_color, .layers = litScene(&storage, &scene, layer, params) });
    try target.readRgba(&pixels);
    try std.testing.expect(drawer.hdrActive());
    try std.testing.expect(post.hdr_format == drawer.post.worldTargetFormat());
    try std.testing.expect(drawer.light.hdr);
    const hdr_value = byteOf(at4(&pixels, size, 16, 16, 0));
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), hdr_value, 0.01);
    // Exposure 0 with no tonemap clamps the 1.2 to white; the unlit albedo is 0.4, so the lights brightened the pixel.
    _ = try composed(&drawer, target, .{ .clear = clear_color, .layers = litScene(&storage, &scene, layer, .{ .tonemap = .none }) });
    try target.readRgba(&pixels);
    try std.testing.expectEqual(@as(u8, 255), at4(&pixels, size, 16, 16, 0));
    // The same frame without HDR: the light target clamps at 1, so the lit pixel is just the albedo, and exposure sees 0.4.
    var ldr = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 64 });
    defer ldr.deinit();
    try ldr.enableLighting(.{ .quality = .medium, .scale = 1 });
    try ldr.enablePost(.{ .quality = .medium });
    try ldr.warm(.{ .target = target });
    _ = try composed(&ldr, target, .{ .clear = clear_color, .layers = litScene(&storage, &scene, layer, params) });
    try target.readRgba(&pixels);
    try std.testing.expect(!ldr.hdrActive());
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), byteOf(at4(&pixels, size, 16, 16, 0)), 0.01);
}

test "tonemaps match the CPU formulas on values above 1" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const size = 64;
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const scene_data = try Scene.init(a.allocator(), size, 5);
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 128 });
    defer drawer.deinit();
    try drawer.enablePost(hdr_medium);
    try drawer.warm(.{ .target = target });
    var pixels: [size * size * 4]u8 = undefined;
    var expected: [size * size * 4]u8 = undefined;
    const modes = [_]struct { tonemap: gpu.PostTonemap, mode: u8 }{
        .{ .tonemap = .none, .mode = 0 },
        .{ .tonemap = .pbr_neutral, .mode = 1 },
        .{ .tonemap = .agx, .mode = 2 },
        .{ .tonemap = .agx_punchy, .mode = 3 },
        .{ .tonemap = .neutral_2d, .mode = 4 },
        .{ .tonemap = .auto, .mode = 4 },
    };
    // +1 stop pushes the brighter blocks above 1 (a value of 0.8 becomes 1.6).
    for (modes) |m| for ([_]f32{ 0, 1 }) |ev| {
        _ = try renderPost(&drawer, &target, scene_data.commands, .{ .tonemap = m.tonemap, .exposure_ev = ev }, &pixels);
        for (0..size * size) |i| {
            var c: [3]f32 = undefined;
            for (0..3) |k| c[k] = byteOf(scene_data.pixels[i * 4 + k]) * std.math.exp2(ev);
            const out = post.reference.tonemap(c, m.mode);
            for (0..3) |k| expected[i * 4 + k] = toByte(out[k]);
            expected[i * 4 + 3] = 255;
        }
        // A mediump pow or log2 on the GPU is within a couple of levels of the CPU's, and exact 0.5 roundings flip.
        expectMostly(@tagName(m.tonemap), &pixels, &expected, 5, size * size * 4 / 50) catch |err| {
            std.debug.print("exposure {d}\n", .{ev});
            return err;
        };
    };
}

test "tonemap works on an RGBA8 world too, and auto is none there" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const size = 32;
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const scene = [_]gpu.World{solid(0, 0, size, size, rgb(220, 140, 60))};
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium });
    try drawer.warm(.{ .target = target });
    var pixels: [size * size * 4]u8 = undefined;
    _ = try renderPost(&drawer, &target, &scene, .{}, &pixels);
    try std.testing.expectEqual(@as(u8, 220), at4(&pixels, size, 5, 5, 0));
    _ = try renderPost(&drawer, &target, &scene, .{ .tonemap = .pbr_neutral }, &pixels);
    const want = post.reference.tonemap(.{ byteOf(220), byteOf(140), byteOf(60) }, 1);
    try std.testing.expectApproxEqAbs(want[0], byteOf(at4(&pixels, size, 5, 5, 0)), 0.02);
    try std.testing.expectApproxEqAbs(want[2], byteOf(at4(&pixels, size, 5, 5, 2)), 0.02);
}

test "posterize: levels per channel, and the Bayer dither follows the reference" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const size = 64;
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scene_data = try Scene.init(arena.allocator(), size, 11);
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 128 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium });
    try drawer.warm(.{ .target = target });
    var pixels: [size * size * 4]u8 = undefined;
    var expected: [size * size * 4]u8 = undefined;
    for ([_]u16{ 2, 4, 8, 32 }) |levels| for ([_]f32{ 0, 1 }) |dither| {
        _ = try renderPost(&drawer, &target, scene_data.commands, .{ .posterize = .{ .levels = levels, .dither = dither, .origin = .{ 3, 5 } } }, &pixels);
        for (0..size) |y| for (0..size) |x| for (0..3) |k| {
            const v = byteOf(scene_data.pixels[(y * size + x) * 4 + k]);
            const bayer = post.reference.bayer8(@as(i32, @intCast(x)) + 3, @as(i32, @intCast(y)) + 5);
            expected[(y * size + x) * 4 + k] = toByte(post.reference.posterize(v, levels, dither, bayer));
            expected[(y * size + x) * 4 + 3] = 255;
        };
        try expectMostly("posterize", &pixels, &expected, 1, size * size * 3 / 100);
        // Only `levels` distinct values per channel appear.
        var seen: [256]bool = @splat(false);
        for (0..size * size) |i| seen[pixels[i * 4]] = true;
        var distinct: usize = 0;
        for (seen) |s| distinct += @intFromBool(s);
        try std.testing.expect(distinct <= levels);
    };
}

fn pixelDrawer(device: gpu.Device, config: gpu.PostConfig) !gpu.Drawer {
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 128 });
    errdefer drawer.deinit();
    try drawer.enablePost(config);
    return drawer;
}

test "pixel-art mode: the world is low-res, passes include the resolve, and the headless count and digest agree" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const w = 128;
    const h = 256;
    var target = try gpu.Offscreen.init(device, w, h);
    defer target.deinit();
    const config: gpu.PostConfig = .{ .quality = .medium, .pixel_height = 64, .hdr = true };
    var drawer = try pixelDrawer(device, config);
    defer drawer.deinit();
    try drawer.warm(.{ .target = target });
    const scene = [_]gpu.World{solid(0, 0, w, h, rgb(90, 140, 200))};
    var storage: [3]gpu.Layer = undefined;
    const params: gpu.PostParams = .{ .bloom = .{ .threshold = 0.1, .intensity = 0.4 }, .posterize = .{ .levels = 8, .dither = 1 }, .subpixel = .{ 0.25, 0 } };
    const layers = withPost(&.{}, params, &scene, &.{}, &storage);
    const stats = try composed(&drawer, target, .{ .clear = clear_color, .layers = layers });
    // 32 x 64 visible plus one overscan texel on the right and bottom.
    try std.testing.expectEqual(@as(u32, 33), drawer.post.width);
    try std.testing.expectEqual(@as(u32, 65), drawer.post.height);
    try std.testing.expect(drawer.post.look != null);
    // World, 3 bloom downs, 2 ups, the resolve, and the primary pass (the upscale).
    try std.testing.expectEqual(@as(usize, 1 + 3 + 2 + 1 + 1), stats.passes);
    try std.testing.expectEqual(@as(usize, 1 + 3 + 2 + 1), stats.post_passes);
    const scale = post.pixelScale(config, w, h).?;
    try std.testing.expectEqual(@as(f32, 4), scale[0]);
    try std.testing.expectEqual(@as(f32, 4), scale[1]);
    try std.testing.expectEqual(scale, drawer.postPixelScale(w, h).?);
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 128 });
    defer headless.deinit();
    try headless.enablePost(config);
    const dry = try headless.prepare(w, h, .{ .clear = clear_color, .layers = layers });
    try std.testing.expectEqual(stats.passes, dry.passes);
    try std.testing.expectEqual(stats.post_passes, dry.post_passes);
    try std.testing.expectEqual(stats.draws, dry.draws);
    try std.testing.expectEqual(drawer.frameDigest(), headless.digest());
    // The look target is resident memory: RGBA16F world + mips, plus the RGBA8 look.
    try std.testing.expect(drawer.post.bytes() > 32 * 64 * 8 + 32 * 64 * 4);
}

test "pixel-art upscale: sharp-bilinear positions across a texel seam, as the reference computes them" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const w = 128;
    const h = 128;
    const scale: f32 = 4;
    var target = try gpu.Offscreen.init(device, w, h);
    defer target.deinit();
    var drawer = try pixelDrawer(device, .{ .quality = .medium, .pixel_height = 32 });
    defer drawer.deinit();
    try drawer.warm(.{ .target = target });
    // Black on the left, white from texel 8 (x = 32 in drawable pixels) on.
    const scene = [_]gpu.World{solid(32, 0, w - 32, h, rgb(255, 255, 255))};
    var pixels: [w * h * 4]u8 = undefined;
    for ([_]f32{ 0, 0.3, 0.55 }) |shift| {
        _ = try renderPost(&drawer, &target, &scene, .{ .subpixel = .{ shift, 0 } }, &pixels);
        for (20..44) |x| {
            const t = (@as(f32, @floatFromInt(x)) + 0.5) / scale + shift;
            const p = post.reference.sharpBilinear(t, scale);
            const u = p - 0.5;
            const i = @floor(u);
            const f = u - i;
            const src = struct {
                fn at(texel: f32) f32 {
                    return if (texel >= 8) 1 else 0;
                }
            }.at;
            const want = src(i) * (1 - f) + src(i + 1) * f;
            const got = byteOf(at4(&pixels, w, x, 10, 0));
            std.testing.expectApproxEqAbs(want, got, 0.03) catch |err| {
                std.debug.print("shift {d}, x {d}: want {d}, got {d}\n", .{ shift, x, want, got });
                return err;
            };
        }
    }
}

test "the dither does not swim: a sub-pixel camera offset leaves the low-res pattern where it is" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const w = 128;
    const h = 128;
    var target = try gpu.Offscreen.init(device, w, h);
    defer target.deinit();
    var drawer = try pixelDrawer(device, .{ .quality = .medium, .pixel_height = 32 });
    defer drawer.deinit();
    try drawer.warm(.{ .target = target });
    const scene = [_]gpu.World{solid(0, 0, w, h, rgb(128, 128, 128))};
    var a_pixels: [w * h * 4]u8 = undefined;
    var b_pixels: [w * h * 4]u8 = undefined;
    const base: gpu.PostParams = .{ .posterize = .{ .levels = 4, .dither = 1 } };
    _ = try renderPost(&drawer, &target, &scene, base, &a_pixels);
    var shifted = base;
    shifted.subpixel = .{ 0.1, 0.1 };
    _ = try renderPost(&drawer, &target, &scene, shifted, &b_pixels);
    // Inside a texel (output pixels 1 and 2 of its 4) a shift of 0.1 texel keeps the same texel and stays in the flat part,
    // so every such pixel is unchanged: the pattern is locked to the low-res grid, only the seams move.
    var checked: usize = 0;
    var levels: [256]bool = @splat(false);
    for (4..h - 4) |y| for (4..w - 4) |x| {
        levels[at4(&a_pixels, w, x, y, 0)] = true;
        if (x % 4 == 0 or x % 4 == 3 or y % 4 == 0 or y % 4 == 3) continue;
        try std.testing.expectEqual(at4(&a_pixels, w, x, y, 0), at4(&b_pixels, w, x, y, 0));
        checked += 1;
    };
    try std.testing.expect(checked > 1000);
    // The pattern is really there: two posterized values mix (85 and 170 for a mid grey at 4 levels).
    var distinct: usize = 0;
    for (levels) |s| distinct += @intFromBool(s);
    try std.testing.expect(distinct >= 2);
    // The pattern is the 8 x 8 Bayer one in low-res pixels: texel (x, y) is lit when 128/255 clears the Bayer threshold.
    for (2..30) |ty| for (2..30) |tx| {
        const want = toByte(post.reference.posterize(byteOf(128), 4, 1, post.reference.bayer8(@intCast(tx), @intCast(ty))));
        const got = at4(&a_pixels, w, tx * 4 + 1, ty * 4 + 1, 0);
        try std.testing.expect(@as(i32, got) - want <= 1 and @as(i32, want) - got <= 1);
    };
}

test "grain is deterministic from the seed and changes with it" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const size = 32;
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var drawer = try pixelDrawer(device, .{ .quality = .medium });
    defer drawer.deinit();
    try drawer.warm(.{ .target = target });
    const scene = [_]gpu.World{solid(0, 0, size, size, rgb(128, 128, 128))};
    var a: [size * size * 4]u8 = undefined;
    var b: [size * size * 4]u8 = undefined;
    var c: [size * size * 4]u8 = undefined;
    _ = try renderPost(&drawer, &target, &scene, .{ .grain = .{ .strength = 0.1, .seed = 7 } }, &a);
    _ = try renderPost(&drawer, &target, &scene, .{ .grain = .{ .strength = 0.1, .seed = 7 } }, &b);
    _ = try renderPost(&drawer, &target, &scene, .{ .grain = .{ .strength = 0.1, .seed = 8 } }, &c);
    try std.testing.expectEqualSlices(u8, &a, &b);
    try std.testing.expect(!std.mem.eql(u8, &a, &c));
    // Peak to peak 0.1 around 128: every pixel is within 128 +- 13 and they are not all equal.
    var min: u8 = 255;
    var max: u8 = 0;
    for (0..size * size) |i| {
        min = @min(min, a[i * 4]);
        max = @max(max, a[i * 4]);
    }
    try std.testing.expect(max > min and max <= 128 + 14 and min >= 128 - 14);
    // The low tier has no grain.
    try drawer.setPostConfig(.{ .quality = .low });
    _ = try renderPost(&drawer, &target, &scene, .{ .grain = .{ .strength = 0.1, .seed = 7 } }, &a);
    try std.testing.expectEqual(@as(u8, 128), a[0]);
    try std.testing.expectEqual(@as(u8, 128), a[(size * size - 1) * 4]);
}

test "RGBA16F unsupported: the world falls back to RGBA8 and lights clamp again" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const size = 32;
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 64 });
    defer drawer.deinit();
    try drawer.enableLighting(.{ .quality = .medium, .scale = 1 });
    try drawer.enablePost(.{ .quality = .medium });
    // The GPU "cannot" do RGBA16F: the request is accepted, the pipelines are not built, the world stays RGBA8.
    drawer.post.support = .{ .color_target = false };
    try drawer.setPostConfig(hdr_medium);
    try std.testing.expect(!drawer.hdr_ready);
    try drawer.warm(.{ .target = target });
    const scene = [_]gpu.World{solid(0, 0, size, size, rgb(102, 102, 102))};
    const lights = [_]gpu.PointLight{.{ .pos = .{ 16, 16 }, .radius = 100, .intensity = 2, .falloff = 0 }};
    var storage: [4]gpu.Layer = undefined;
    var pixels: [size * size * 4]u8 = undefined;
    _ = try composed(&drawer, target, .{ .clear = clear_color, .layers = litScene(&storage, &scene, .{ .ambient = rgb(255, 255, 255), .point = &lights }, .{ .exposure_ev = -2 }) });
    try target.readRgba(&pixels);
    try std.testing.expect(!drawer.hdrActive());
    try std.testing.expectEqual(post.worldFormat(true, drawer.post.support), post.WorldFormat.rgba8);
    try std.testing.expect(@import("../src/gpu/device.zig").rgba == drawer.post.worldTargetFormat());
    // Same as the plain RGBA8 path: the lit value is the albedo (0.4) and exposure -2 makes it 0.1.
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), byteOf(at4(&pixels, size, 16, 16, 0)), 0.01);
    // Once the GPU can, the same drawer gets HDR (the pipelines are built at setPostConfig, outside the compose window).
    drawer.post.support = .{};
    try drawer.setPostConfig(hdr_medium);
    try std.testing.expect(drawer.hdr_ready);
    _ = try composed(&drawer, target, .{ .clear = clear_color, .layers = litScene(&storage, &scene, .{ .ambient = rgb(255, 255, 255), .point = &lights }, .{ .exposure_ev = -2, .tonemap = .none }) });
    try std.testing.expect(drawer.hdrActive());
}

test "HDR asked for while composing builds its pipelines at the next frame boundary" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const size = 32;
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 64 });
    defer drawer.deinit();
    try drawer.enablePost(.{ .quality = .medium });
    try drawer.warm(.{ .target = target });
    const scene = [_]gpu.World{solid(0, 0, size, size, rgb(90, 90, 90))};
    var pixels: [size * size * 4]u8 = undefined;
    {
        gpu.Guard.compose_open = true;
        defer gpu.Guard.compose_open = false;
        try drawer.setPostConfig(hdr_medium);
        try std.testing.expect(!drawer.hdr_ready);
    }
    _ = try renderPost(&drawer, &target, &scene, .{}, &pixels);
    try std.testing.expect(drawer.hdr_ready and drawer.hdrActive());
    try std.testing.expectError(error.InvalidPostConfig, drawer.setPostConfig(.{ .quality = .medium, .pixel_height = 4 }));
}

test "HDR and pixel-art frames are steady-state allocation free and create no objects once warm" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const w = 128;
    const h = 128;
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 16 });
    defer drawer.deinit();
    try drawer.enableLighting(.{ .quality = .medium });
    try drawer.enablePost(.{ .quality = .high, .hdr = true, .pixel_height = 64 });
    var target = try gpu.Offscreen.init(device, w, h);
    defer target.deinit();
    const scene = [_]gpu.World{solid(0, 0, w, h, rgb(90, 90, 90))};
    const lights = [_]gpu.PointLight{.{ .pos = .{ 64, 64 }, .radius = 60, .intensity = 3 }};
    var storage: [4]gpu.Layer = undefined;
    var seed: u32 = 0;
    var params: gpu.PostParams = .{ .bloom = .{ .threshold = 0.1, .intensity = 0.5 }, .posterize = .{ .levels = 16, .dither = 0.5 }, .grain = .{ .strength = 0.02 }, .tonemap = .agx };
    const first = litScene(&storage, &scene, .{ .point = &lights }, params);
    try drawer.warm(.{ .target = target, .frame = .{ .clear = clear_color, .layers = first } });
    _ = try composed(&drawer, target, .{ .clear = clear_color, .layers = first });
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    const created = drawer.post.created;
    for (0..8) |_| {
        seed += 1;
        params.grain.seed = seed;
        params.subpixel = .{ @as(f32, @floatFromInt(seed)) * 0.1, 0 };
        _ = try composed(&drawer, target, .{ .clear = clear_color, .layers = litScene(&storage, &scene, .{ .point = &lights }, params) });
    }
    try drawer.wait();
    try std.testing.expectEqual(allocations, counter.allocations);
    try std.testing.expectEqual(resizes, counter.resize_index);
    try std.testing.expectEqual(created, drawer.post.created);
}

// ---- G3-0 review fixes ----

test "pixel-art overscan: the sub-pixel shift slides real picture into the right and bottom edge columns" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const w = 128;
    const h = 128;
    var target = try gpu.Offscreen.init(device, w, h);
    defer target.deinit();
    var drawer = try pixelDrawer(device, .{ .quality = .medium, .pixel_height = 32 });
    defer drawer.deinit();
    try drawer.warm(.{ .target = target });
    var pixels: [w * h * 4]u8 = undefined;
    // White only beyond the drawable (layer units past 128 and 128), where the overscan texel is: the edge shows black
    // until the camera's fraction slides the picture left (or up).
    const right = [_]gpu.World{solid(w, 0, 8, h + 8, rgb(255, 255, 255))};
    const bottom = [_]gpu.World{solid(0, h, w + 8, 8, rgb(255, 255, 255))};
    _ = try renderPost(&drawer, &target, &right, .{}, &pixels);
    try std.testing.expectEqual(@as(u8, 0), at4(&pixels, w, w - 1, 10, 0));
    var previous: u8 = 0;
    for ([_]f32{ 0.25, 0.5, 0.75, 0.95 }) |shift| {
        _ = try renderPost(&drawer, &target, &right, .{ .subpixel = .{ shift, 0 } }, &pixels);
        // The last screen column holds the picture one fraction further right: it only gets brighter, and the left stays put.
        const edge = at4(&pixels, w, w - 1, 10, 0);
        try std.testing.expect(edge >= previous);
        previous = edge;
        try std.testing.expectEqual(@as(u8, 0), at4(&pixels, w, 10, 10, 0));
    }
    try std.testing.expect(previous > 200);
    _ = try renderPost(&drawer, &target, &bottom, .{}, &pixels);
    try std.testing.expectEqual(@as(u8, 0), at4(&pixels, w, 10, h - 1, 0));
    _ = try renderPost(&drawer, &target, &bottom, .{ .subpixel = .{ 0, 0.95 } }, &pixels);
    try std.testing.expect(at4(&pixels, w, 10, h - 1, 0) > 200);
    try std.testing.expectEqual(@as(u8, 0), at4(&pixels, w, 10, 10, 0));
}

test "auto under HDR leaves unlit sprite art where LDR puts it, up to the shoulder" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const size = 64;
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const colours = [_]Color{
        rgb(64, 64, 64),   rgb(128, 128, 128), rgb(191, 191, 191), rgb(216, 216, 216),
        rgb(200, 120, 60), rgb(40, 90, 216),   rgb(10, 10, 10),    rgb(216, 30, 100),
    };
    var scene: [colours.len]gpu.World = undefined;
    for (colours, 0..) |c, i| scene[i] = solid(@floatFromInt(i * 8), 0, 8, size, c);
    var ldr = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 32 });
    defer ldr.deinit();
    try ldr.enablePost(.{ .quality = .medium });
    try ldr.warm(.{ .target = target });
    var hdr = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 32 });
    defer hdr.deinit();
    try hdr.enablePost(hdr_medium);
    try hdr.warm(.{ .target = target });
    var a: [size * size * 4]u8 = undefined;
    var b: [size * size * 4]u8 = undefined;
    _ = try renderPost(&ldr, &target, &scene, .{}, &a);
    _ = try renderPost(&hdr, &target, &scene, .{}, &b);
    try std.testing.expect(hdr.hdrActive() and !ldr.hdrActive());
    try expectNear("HDR auto vs LDR", &b, &a, 1);
}

test "Inf and NaN in an HDR world scrub to finite output and leave no black squares from bloom" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const size = 64;
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 128 });
    defer drawer.deinit();
    try drawer.enableLighting(.{ .quality = .medium, .scale = 1 });
    try drawer.enablePost(hdr_medium);
    // 64 lights of 1024 overflow the RGBA16F light target (65536 > 65504) to Inf where they overlap; the black patch of
    // the albedo times Inf is NaN in the world target.
    var scene: [2]gpu.World = .{ solid(0, 0, size, size, rgb(128, 128, 128)), solid(30, 30, 4, 4, rgb(0, 0, 0)) };
    var lights: [64]gpu.PointLight = undefined;
    for (&lights) |*l| l.* = .{ .pos = .{ 32, 32 }, .radius = 8, .intensity = 1024, .falloff = 0 };
    const layer: gpu.LightLayer = .{ .ambient = rgb(255, 255, 255), .point = &lights };
    try drawer.warm(.{ .target = target });
    var storage: [4]gpu.Layer = undefined;
    const params: gpu.PostParams = .{ .bloom = .{ .threshold = 0.3, .intensity = 0.6 } };
    _ = try composed(&drawer, target, .{ .clear = clear_color, .layers = litScene(&storage, &scene, layer, params) });
    var pixels: [size * size * 4]u8 = undefined;
    try target.readRgba(&pixels);
    try std.testing.expect(drawer.hdrActive());
    // The overflowed region is white, and every pixel away from it kept the grey (plus bloom): nothing went black or NaN.
    try std.testing.expectEqual(@as(u8, 255), at4(&pixels, size, 28, 32, 0));
    for (0..size) |y| for (0..size) |x| {
        const dx = if (x > 32) x - 32 else 32 - x;
        const dy = if (y > 32) y - 32 else 32 - y;
        if (dx < 14 and dy < 14) continue;
        for (0..3) |k| std.testing.expect(at4(&pixels, size, x, y, k) >= 100) catch |err| {
            std.debug.print("pixel {d},{d} channel {d} = {d}\n", .{ x, y, k, at4(&pixels, size, x, y, k) });
            return err;
        };
    };
}

test "a failed HDR pipeline build falls back to RGBA8 and the game keeps rendering" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const size = 32;
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 64 });
    defer drawer.deinit();
    drawer.fail_hdr_build = true;
    try drawer.enablePost(hdr_medium);
    try std.testing.expect(!drawer.hdr_ready);
    try std.testing.expect(!drawer.post.wantsHdr());
    try std.testing.expect(drawer.postWorldFormat() == post.formatOf(.rgba8));
    try drawer.warm(.{ .target = target });
    const scene = [_]gpu.World{solid(0, 0, size, size, rgb(90, 140, 200))};
    var pixels: [size * size * 4]u8 = undefined;
    _ = try renderPost(&drawer, &target, &scene, .{}, &pixels);
    try std.testing.expect(!drawer.hdrActive());
    try std.testing.expectEqual(@as(u8, 140), at4(&pixels, size, 5, 5, 1));
    // Asking again does not retry the build (the drawer took the format as unsupported).
    try drawer.setPostConfig(hdr_medium);
    try std.testing.expect(!drawer.hdr_ready);
}

test "materials and masks registered after HDR is on draw in the HDR world, and toggling HDR builds nothing twice" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const a = std.testing.allocator;
    const size = 64;
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 64 });
    defer drawer.deinit();
    try drawer.enablePost(hdr_medium);
    try std.testing.expect(drawer.hdr_ready);
    // After HDR: the built-in materials, which must reach the RGBA16F set.
    try drawer.enableMaterials();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const texels = [_]u8{ 255, 255, 255, 255 } ++ .{ 255, 255, 255, 255 } ++ .{ 255, 255, 255, 255 } ++ .{ 255, 255, 255, 255 };
    const tex = try drawer.loadRgba(&texels, 2, 2, 8);
    defer drawer.releaseTexture(tex);
    const material: gpu.Material = .tint(rgb(255, 64, 0), .multiply);
    const sprite = [_]gpu.World{.{ .sprite = .{
        .texture = tex,
        .src = .{ .x = 0, .y = 0, .w = 2, .h = 2 },
        .dst = .{ .x = 8, .y = 8, .w = 32, .h = 32 },
        .tint = rgb(255, 255, 255),
        .material = &material,
    } }};
    const panel = [_]ui.draw.Command{.{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = size, .h = size }, .tint = rgb(255, 255, 255), .mask = .{ 1, 0 } } }};
    const masks = [_]ui.draw.MaskEntry{.{ .edges = .{ .{ 40, 40, 60, 60 }, .{ 40, 40, 60, 60 } } }};
    var storage: [5]gpu.Layer = undefined;
    storage[0] = .post_world;
    storage[1] = .{ .world = &sprite };
    storage[2] = .{ .ui = .{ .commands = &panel, .mask_table = &masks } };
    storage[3] = .{ .post = .{ .tonemap = .none } };
    const frame: gpu.Frame = .{ .clear = clear_color, .layers = storage[0..4] };
    try drawer.warm(.{ .target = target, .frame = frame });
    const counters = gpu.gpu_counters;
    const before = counters.*;
    var pixels: [size * size * 4]u8 = undefined;
    _ = try composed(&drawer, target, frame);
    try target.readRgba(&pixels);
    try std.testing.expect(drawer.hdrActive());
    // The tint material: red stays, green drops to a quarter, blue is gone. The mask square is white, outside it only the clear.
    try std.testing.expectEqual(@as(u8, 255), at4(&pixels, size, 20, 20, 0));
    try std.testing.expectEqual(@as(u8, 64), at4(&pixels, size, 20, 20, 1));
    try std.testing.expectEqual(@as(u8, 255), at4(&pixels, size, 50, 50, 0));
    try std.testing.expectEqual(@as(u8, 0), at4(&pixels, size, 56, 20, 0));
    // HDR off, then on again: the set is kept, nothing is created, no violation.
    const sprites = drawer.hdr_pipelines.sprites[0][0];
    try std.testing.expect(sprites != null);
    try drawer.setPostConfig(.{ .quality = .medium });
    _ = try composed(&drawer, target, frame);
    try std.testing.expect(!drawer.hdrActive());
    try drawer.setPostConfig(hdr_medium);
    _ = try composed(&drawer, target, frame);
    try std.testing.expect(drawer.hdrActive());
    try std.testing.expect(sprites == drawer.hdr_pipelines.sprites[0][0]);
    try std.testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
}

test "sprite (cookie) lights brighten under HDR like point lights, and clamp at 1 without it" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    const size = 32;
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const scene = [_]gpu.World{solid(0, 0, size, size, rgb(51, 51, 51))};
    var pixels: [size * size * 4]u8 = undefined;
    var storage: [4]gpu.Layer = undefined;
    for ([_]bool{ true, false }) |hdr| {
        var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 64 });
        defer drawer.deinit();
        try drawer.enableLighting(.{ .quality = .medium, .scale = 1 });
        try drawer.enablePost(.{ .quality = .medium, .hdr = hdr });
        const texels = [_]u8{ 255, 255, 255, 255 } ++ .{ 255, 255, 255, 255 } ++ .{ 255, 255, 255, 255 } ++ .{ 255, 255, 255, 255 };
        const cookie = try drawer.loadRgba(&texels, 2, 2, 8);
        defer drawer.releaseTexture(cookie);
        try drawer.warm(.{ .target = target });
        // Ambient black, a cookie of intensity 3.5: the light is 3.5 in HDR (the albedo 0.2 lit to 0.7) and 1 without it.
        const sprites = [_]gpu.SpriteLight{.{ .texture = cookie, .src = .{ .x = 0, .y = 0, .w = 2, .h = 2 }, .pos = .{ 16, 16 }, .size = .{ 32, 32 }, .intensity = 3.5 }};
        _ = try composed(&drawer, target, .{ .clear = clear_color, .layers = litScene(&storage, &scene, .{ .ambient = rgb(0, 0, 0), .sprites = &sprites }, .{ .tonemap = .none }) });
        try target.readRgba(&pixels);
        const got = byteOf(at4(&pixels, size, 16, 16, 0));
        try std.testing.expectApproxEqAbs(if (hdr) @as(f32, 0.7) else 0.2, got, 0.03);
    }
}

test "many HDR cookie lights stack their quads without overrunning a small vertex buffer" {
    // Each light of intensity 8 draws 8 additive quads under HDR; `grow` must reserve all of them (it used to reserve one per
    // light and tripped the batch's capacity assert, a heap overwrite in release modes).
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 64 });
    defer headless.deinit();
    try headless.enableLighting(.{ .quality = .medium, .scale = 1 });
    try headless.enablePost(.{ .quality = .medium, .hdr = true });
    const cookie = headless.texture(2, 2);
    var lights: [40]gpu.SpriteLight = undefined;
    for (&lights, 0..) |*l, i| l.* = .{ .texture = cookie, .src = .{ .x = 0, .y = 0, .w = 2, .h = 2 }, .pos = .{ 4 + 0.5 * @as(f32, @floatFromInt(i)), 16 }, .size = .{ 16, 16 }, .intensity = 8 };
    var points: [6]gpu.PointLight = undefined;
    for (&points, 0..) |*l, i| l.* = .{ .pos = .{ 4 + 4 * @as(f32, @floatFromInt(i)), 8 }, .radius = 10, .color = rgb(255, 255, 255), .intensity = 1 };
    const scene = [_]gpu.World{solid(0, 0, 32, 32, rgb(51, 51, 51))};
    var storage: [4]gpu.Layer = undefined;
    const layers = litScene(&storage, &scene, .{ .ambient = rgb(0, 0, 0), .point = &points, .sprites = &lights }, .{});
    const hdr_stats = try headless.prepare(32, 32, .{ .clear = clear_color, .layers = layers });
    try std.testing.expect(hdr_stats.quads >= 40 * 8);
    // Without HDR a light is one quad.
    var plain = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 64 });
    defer plain.deinit();
    try plain.enableLighting(.{ .quality = .medium, .scale = 1 });
    try plain.enablePost(.{ .quality = .medium });
    const plain_stats = try plain.prepare(32, 32, .{ .clear = clear_color, .layers = layers });
    try std.testing.expect(plain_stats.quads < hdr_stats.quads);
}

/// 16 point lights and 32 sprite lights under `max_lights = 16` and a 64-quad buffer, HDR: the light pass culls off-screen
/// lights first, so which sprite lights draw their 8 stacked quads depends on the frame, and `grow` must cover any of them.
fn cookieCulling(points_offscreen: bool, sprites_first_off: bool) !void {
    var headless = try gpu.HeadlessDrawer.init(std.testing.allocator, .{ .max_quads = 64 });
    defer headless.deinit();
    try headless.enableLighting(.{ .quality = .medium, .scale = 1, .max_lights = 16 });
    try headless.enablePost(.{ .quality = .medium, .hdr = true });
    const cookie = headless.texture(2, 2);
    var lights: [32]gpu.SpriteLight = undefined;
    for (&lights, 0..) |*l, i| {
        const off = sprites_first_off and i < 16;
        l.* = .{ .texture = cookie, .src = .{ .x = 0, .y = 0, .w = 2, .h = 2 }, .pos = .{ if (off) -500 else 16, 16 }, .size = .{ 16, 16 }, .intensity = if (off) 0.1 else 8 };
    }
    var points: [16]gpu.PointLight = undefined;
    for (&points) |*l| l.* = .{ .pos = .{ if (points_offscreen) -500 else 16, 8 }, .radius = 10, .color = rgb(255, 255, 255), .intensity = 1 };
    const scene = [_]gpu.World{solid(0, 0, 32, 32, rgb(51, 51, 51))};
    var storage: [4]gpu.Layer = undefined;
    const layers = litScene(&storage, &scene, .{ .ambient = rgb(0, 0, 0), .point = if (points_offscreen) &points else &.{}, .sprites = &lights }, .{});
    const stats = try headless.prepare(32, 32, .{ .clear = clear_color, .layers = layers });
    // 16 lights fit; the bright cookies among them draw 8 quads each.
    try std.testing.expect(stats.quads >= 16 * 8);
}

test "cookie lights: off-screen point lights free max_lights slots that the reservation still covers" {
    try cookieCulling(true, false);
}

test "cookie lights: off-screen dim sprite lights listed first do not hide the bright ones behind them from the reservation" {
    try cookieCulling(false, true);
}
