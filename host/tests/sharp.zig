//! `Filter.sharp` (docs/host.md, "Sharp sprites"): the reference maths, pixel tests of the rendered result against a CPU
//! model of the shader at 1x, 2x, 2.5x and 3.3x, the atlas edge, and the paths that fall back to nearest.
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const ui = host.ui;
const sdl = host.sdl;
const drawer_tests = @import("drawer.zig");
const reference = @import("../src/gpu/post.zig").reference;

const size = 72;
const clear: ui.draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
const white: ui.draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
const Rgba = [4]u8;

fn delta(a: u8, b: u8) i32 {
    return @intCast(@abs(@as(i32, a) - b));
}
const Image = [size * size * 4]u8;

// The footprint form the shader uses (texels under one screen pixel) against the reference's scale form.
fn shaderTexel(texel: f32, footprint: f32) f32 {
    const f = std.math.clamp(footprint, 1.0 / 1024.0, 1.0);
    const base = @floor(texel);
    const d = texel - base - 0.5;
    const range = 0.5 - 0.5 * f;
    return base + 0.5 + (d - std.math.clamp(d, -range, range)) / f;
}

test "the shader's footprint form is the post upscale's sharp bilinear" {
    var scale: f32 = 0.25;
    while (scale < 12) : (scale += 0.173) {
        var texel: f32 = -1.3;
        while (texel < 5) : (texel += 0.0371) {
            const want = reference.sharpBilinear(texel, scale);
            try std.testing.expectApproxEqAbs(want, shaderTexel(texel, 1 / scale), 2e-4);
        }
    }
}

test "sharp bilinear keeps texels flat, blends one pixel at each edge and is plain bilinear below 1x" {
    // 2.5 pixels per texel: the middle 0.6 texels of each texel read the texel centre exactly.
    for ([_]f32{ 3.2, 3.5, 3.79 }) |texel| try std.testing.expectApproxEqAbs(@as(f32, 3.5), reference.sharpBilinear(texel, 2.5), 1e-5);
    // It is continuous across a texel edge and reaches the neighbour's centre half a pixel later.
    try std.testing.expectApproxEqAbs(@as(f32, 4), reference.sharpBilinear(4, 2.5), 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 3.5), reference.sharpBilinear(4 - 0.5 / 2.5 * 0.999, 2.5) + 0.5 * 0.001, 0.02);
    // The blend is one screen pixel wide: the position moves a whole texel over 1 / scale texels.
    const span = reference.sharpBilinear(4 + 0.2, 2.5) - reference.sharpBilinear(4 - 0.2, 2.5);
    try std.testing.expectApproxEqAbs(@as(f32, 1), span, 1e-5);
    // At or below one pixel per texel it is the identity, so a minified sprite is as smooth as `linear`.
    for ([_]f32{ 1, 0.5, 0.1 }) |scale| for ([_]f32{ 0.1, 1.5, 7.77 }) |texel|
        try std.testing.expectApproxEqAbs(texel, reference.sharpBilinear(texel, scale), 1e-5);
    // Monotonic.
    var last: f32 = -1;
    var texel: f32 = 0;
    while (texel < 4) : (texel += 0.01) {
        const at = reference.sharpBilinear(texel, 3.3);
        try std.testing.expect(at >= last);
        last = at;
    }
}

/// An opaque pixel-art texture of `w` x `h` made of a few distinct colours, `seed` picks the pattern.
fn artPixels(comptime w: usize, comptime h: usize, seed: usize) [w * h * 4]u8 {
    const palette = [_]Rgba{
        .{ 230, 40, 40, 255 }, .{ 40, 200, 70, 255 }, .{ 50, 70, 240, 255 },
        .{ 250, 220, 40, 255 }, .{ 20, 20, 20, 255 }, .{ 245, 245, 245, 255 },
    };
    var out: [w * h * 4]u8 = undefined;
    for (0..h) |y| for (0..w) |x| {
        const pick = (x * 7 + y * 13 + (x ^ y) * 3 + seed * 5) % palette.len;
        out[(y * w + x) * 4 ..][0..4].* = palette[pick];
    };
    return out;
}

const Art = struct {
    pixels: []const u8,
    w: usize,
    h: usize,

    fn texel(a: Art, x: i64, y: i64) [4]f32 {
        const cx: usize = @intCast(std.math.clamp(x, 0, @as(i64, @intCast(a.w)) - 1));
        const cy: usize = @intCast(std.math.clamp(y, 0, @as(i64, @intCast(a.h)) - 1));
        var out: [4]f32 = undefined;
        for (&out, a.pixels[(cy * a.w + cx) * 4 ..][0..4]) |*o, v| o.* = @floatFromInt(v);
        return out;
    }

    /// Bilinear at a position in texels (centres at +0.5) with clamp-to-edge, like the sampler.
    fn bilinear(a: Art, x: f32, y: f32) [4]f32 {
        const fx = x - 0.5;
        const fy = y - 0.5;
        const ix: i64 = @intFromFloat(@floor(fx));
        const iy: i64 = @intFromFloat(@floor(fy));
        const tx = fx - @floor(fx);
        const ty = fy - @floor(fy);
        const p00 = a.texel(ix, iy);
        const p10 = a.texel(ix + 1, iy);
        const p01 = a.texel(ix, iy + 1);
        const p11 = a.texel(ix + 1, iy + 1);
        var out: [4]f32 = undefined;
        for (&out, 0..) |*o, i| o.* = (p00[i] * (1 - tx) + p10[i] * tx) * (1 - ty) + (p01[i] * (1 - tx) + p11[i] * tx) * ty;
        return out;
    }
};

/// The first and last texel centre the shader keeps the sample between, for a source span from `lo` to `hi` texels.
fn centres(lo: f32, hi: f32) [2]f32 {
    const first = @floor(lo + 1.0 / 64.0) + 0.5;
    return .{ first, @max(first, @ceil(hi - 1.0 / 64.0) - 0.5) };
}

/// What a sprite draws in the one pixel centred at (cx, cy), or null where it does not cover it: a CPU model of the
/// sharp shader and the straight-alpha pipeline over an opaque clear. `margin` leaves out pixels whose centre is that
/// close to the quad's edge, where coverage is a rasteriser's call.
fn model(art: Art, s: gpu.Sprite, cx: f32, cy: f32, margin: f32) ?[4]f32 {
    const sw = s.src.w;
    const sh = s.src.h;
    const mx = s.dst.x + s.dst.w * 0.5;
    const my = s.dst.y + s.dst.h * 0.5;
    const sin = @sin(s.rotation);
    const cos = @cos(s.rotation);
    const vx = cx - mx;
    const vy = cy - my;
    // Into the quad's own frame (the inverse of the rotation about its centre).
    const ux = cos * vx + sin * vy + s.dst.w * 0.5;
    const uy = -sin * vx + cos * vy + s.dst.h * 0.5;
    if (ux < margin or uy < margin or ux > s.dst.w - margin or uy > s.dst.h - margin) {
        if (ux < -margin or uy < -margin or ux > s.dst.w + margin or uy > s.dst.h + margin) return .{ 0, 0, 0, 255 };
        return null;
    }
    const texel_x = s.src.x + ux / s.dst.w * sw;
    const texel_y = s.src.y + uy / s.dst.h * sh;
    const foot_x = @abs(sw / s.dst.w) * (@abs(cos) + @abs(sin));
    const foot_y = @abs(sh / s.dst.h) * (@abs(cos) + @abs(sin));
    const at_x = std.math.clamp(shaderTexel(texel_x, foot_x), centres(@min(s.src.x, s.src.x + sw), @max(s.src.x, s.src.x + sw))[0], centres(@min(s.src.x, s.src.x + sw), @max(s.src.x, s.src.x + sw))[1]);
    const at_y = std.math.clamp(shaderTexel(texel_y, foot_y), centres(@min(s.src.y, s.src.y + sh), @max(s.src.y, s.src.y + sh))[0], centres(@min(s.src.y, s.src.y + sh), @max(s.src.y, s.src.y + sh))[1]);
    var c = art.bilinear(at_x, at_y);
    const tint = [3]f32{ @floatFromInt(s.tint.r), @floatFromInt(s.tint.g), @floatFromInt(s.tint.b) };
    const flash: f32 = @as(f32, @floatFromInt(s.flash.a)) / 255;
    const flash_rgb = [3]f32{ @floatFromInt(s.flash.r), @floatFromInt(s.flash.g), @floatFromInt(s.flash.b) };
    for (0..3) |i| {
        const tinted = c[i] * tint[i] / 255;
        c[i] = tinted + (flash_rgb[i] - tinted) * flash;
    }
    c[3] = 255;
    return c;
}

const Fixture = struct {
    device: gpu.Device,
    drawer: gpu.Drawer,
    target: gpu.Offscreen,

    fn init(fixture: *Fixture, options: gpu.Options) !void {
        fixture.device = try drawer_tests.materialDevice();
        errdefer {
            fixture.device.deinit();
            sdl.SDL_Quit();
        }
        fixture.drawer = try gpu.Drawer.init(std.testing.allocator, fixture.device, options);
        errdefer fixture.drawer.deinit();
        try fixture.drawer.enableSharp();
        fixture.target = try gpu.Offscreen.init(fixture.device, size, size);
    }

    fn deinit(fixture: *Fixture) void {
        fixture.target.deinit();
        fixture.drawer.deinit();
        fixture.device.deinit();
        sdl.SDL_Quit();
    }

    fn render(fixture: *Fixture, sprites: []const gpu.Sprite, out: *Image) !void {
        var world: [8]gpu.World = undefined;
        for (sprites, 0..) |sprite, i| world[i] = .{ .sprite = sprite };
        _ = try fixture.drawer.render(fixture.target, .{ .clear = clear, .layers = &.{.{ .world = world[0..sprites.len] }} });
        try fixture.target.readRgba(out);
    }

    /// Draws one sprite and compares every pixel with the model, within `tolerance` levels.
    fn expectModel(fixture: *Fixture, art: Art, sprite: gpu.Sprite, label: []const u8, tolerance: f32) !void {
        var got: Image = undefined;
        try fixture.render(&.{sprite}, &got);
        var worst: f32 = 0;
        var covered: usize = 0;
        for (0..size) |y| for (0..size) |x| {
            const want = model(art, sprite, @as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5, 0.02) orelse continue;
            if (want[0] != 0 or want[1] != 0 or want[2] != 0) covered += 1;
            for (0..3) |c| {
                const off = @abs(@as(f32, @floatFromInt(got[(y * size + x) * 4 + c])) - want[c]);
                if (off > worst) {
                    worst = off;
                    if (off > tolerance) std.debug.print("sharp pixel ({d},{d}) channel {d} ({s}): got {d}, model {d:.1}\n", .{ x, y, c, label, got[(y * size + x) * 4 + c], want[c] });
                }
            }
        };
        // A blank frame would match a model that covers nothing.
        try std.testing.expect(covered > @as(usize, @intFromFloat(sprite.dst.w * sprite.dst.h * 0.3)));
        try std.testing.expect(worst <= tolerance);
    }
};

fn quad(texture: gpu.Texture, x: f32, y: f32, scale: f32, w: f32, h: f32) gpu.Sprite {
    return .{
        .texture = texture,
        .src = .{ .x = 0, .y = 0, .w = w, .h = h },
        .dst = .{ .x = x, .y = y, .w = w * scale, .h = h * scale },
        .tint = white,
        .filter = .sharp,
    };
}

test "sharp sprites match the shader model at 1x, 2x, 2.5x and 3.3x, still and moving" {
    var f: Fixture = undefined;
    try f.init(.{ .max_quads = 16 });
    defer f.deinit();
    const pixels = artPixels(8, 8, 0);
    const tex = try f.drawer.loadRgba(&pixels, 8, 8, 32);
    defer f.drawer.releaseTexture(tex);
    const art: Art = .{ .pixels = &pixels, .w = 8, .h = 8 };
    for ([_]f32{ 1, 2, 2.5, 3.3 }) |scale| {
        for ([_][2]f32{ .{ 5, 7 }, .{ 5.25, 7.6 }, .{ 6.5, 5.1 } }) |at| {
            var label: [64]u8 = undefined;
            const text = try std.fmt.bufPrint(&label, "scale {d} at {d},{d}", .{ scale, at[0], at[1] });
            try f.expectModel(art, quad(tex, at[0], at[1], scale, 8, 8), text, 3);
        }
    }
}

test "sharp at 1x on whole pixels draws what point draws" {
    var f: Fixture = undefined;
    try f.init(.{ .max_quads = 16 });
    defer f.deinit();
    const pixels = artPixels(8, 8, 1);
    const tex = try f.drawer.loadRgba(&pixels, 8, 8, 32);
    defer f.drawer.releaseTexture(tex);
    var sharp: Image = undefined;
    var point: Image = undefined;
    var s = quad(tex, 9, 11, 1, 8, 8);
    try f.render(&.{s}, &sharp);
    s.filter = .point;
    try f.render(&.{s}, &point);
    for (sharp, point) |a, b| try std.testing.expect(delta(a, b) <= 1);
}

test "sharp keeps tint, flash, flips and rotation, in the shared and the straight pipelines" {
    var f: Fixture = undefined;
    try f.init(.{ .max_quads = 16 });
    defer f.deinit();
    const pixels = artPixels(8, 8, 2);
    const tex = try f.drawer.loadRgba(&pixels, 8, 8, 32);
    defer f.drawer.releaseTexture(tex);
    const art: Art = .{ .pixels = &pixels, .w = 8, .h = 8 };

    var base = quad(tex, 18.25, 20.5, 2.5, 8, 8);
    base.tint = .{ .r = 200, .g = 150, .b = 255, .a = 255 };
    base.flash = .{ .r = 255, .g = 64, .b = 0, .a = 90 };
    try f.expectModel(art, base, "straight, tint and flash", 3);
    // Premultiplied alpha takes the shared fragment shader; opaque art gives the same pixels.
    var premultiplied = base;
    premultiplied.blend = .premultiplied_alpha;
    try f.expectModel(art, premultiplied, "premultiplied, tint and flash", 3);

    var flipped = quad(tex, 12.5, 14.25, 3.3, 8, 8);
    flipped.src = .{ .x = 8, .y = 8, .w = -8, .h = -8 };
    try f.expectModel(art, flipped, "flipped both ways", 3);

    var turned = quad(tex, 20.5, 18.25, 2.5, 8, 8);
    turned.rotation = 0.3;
    try f.expectModel(art, turned, "rotated 0.3", 4);
    turned.rotation = 0.785398;
    try f.expectModel(art, turned, "rotated 45 degrees", 4);
    turned.src = .{ .x = 8, .y = 0, .w = -8, .h = 8 };
    turned.rotation = -1.1;
    try f.expectModel(art, turned, "flipped and rotated", 4);
}

test "a quarter turn and a mirror give the same pixels as sharp drawing the sprite upright" {
    var f: Fixture = undefined;
    try f.init(.{ .max_quads = 16 });
    defer f.deinit();
    const pixels = artPixels(8, 8, 3);
    const tex = try f.drawer.loadRgba(&pixels, 8, 8, 32);
    defer f.drawer.releaseTexture(tex);
    // 20 x 20 pixels about a whole-pixel centre: the pixel grid maps onto itself.
    var upright: Image = undefined;
    var mirrored: Image = undefined;
    var turned: Image = undefined;
    var s = quad(tex, 26, 26, 2.5, 8, 8);
    try f.render(&.{s}, &upright);
    s.src = .{ .x = 8, .y = 0, .w = -8, .h = 8 };
    try f.render(&.{s}, &mirrored);
    s.src = .{ .x = 0, .y = 0, .w = 8, .h = 8 };
    s.rotation = std.math.pi / 2.0;
    try f.render(&.{s}, &turned);
    var worst_mirror: i32 = 0;
    var worst_turn: i32 = 0;
    for (26..46) |y| for (26..46) |x| {
        // A quarter turn clockwise about the centre (36, 36) sends pixel (x, y) to (36 - (y - 36) - 1, 36 + (x - 36)).
        const turned_x: usize = @intCast(36 - (@as(i32, @intCast(y)) - 36) - 1);
        const turned_y: usize = @intCast(36 + (@as(i32, @intCast(x)) - 36));
        for (0..3) |c| {
            const here = upright[(y * size + x) * 4 + c];
            worst_mirror = @max(worst_mirror, delta(here, mirrored[(y * size + (71 - x)) * 4 + c]));
            worst_turn = @max(worst_turn, delta(here, turned[(turned_y * size + turned_x) * 4 + c]));
        }
    };
    try std.testing.expect(worst_mirror <= 2);
    try std.testing.expect(worst_turn <= 3);
}

// Four flat quadrants: the atlas case, two differently coloured regions touching on each of their edges.
fn quadrants() [8 * 8 * 4]u8 {
    const colors = [4]Rgba{ .{ 255, 0, 0, 255 }, .{ 0, 0, 255, 255 }, .{ 0, 255, 0, 255 }, .{ 255, 255, 0, 255 } };
    var out: [8 * 8 * 4]u8 = undefined;
    for (0..8) |y| for (0..8) |x| {
        out[(y * 8 + x) * 4 ..][0..4].* = colors[(y / 4) * 2 + x / 4];
    };
    return out;
}

/// The most any pixel of `got` inside the sprite's quad is from `want` (a flat region colour), for a sprite with no
/// rotation; the quad's pixels are those whose centre it covers.
fn worstFromFlat(got: *const Image, s: gpu.Sprite, want: Rgba) i32 {
    var worst: i32 = 0;
    for (0..size) |y| for (0..size) |x| {
        const cx = @as(f32, @floatFromInt(x)) + 0.5;
        const cy = @as(f32, @floatFromInt(y)) + 0.5;
        if (cx < s.dst.x + 0.02 or cy < s.dst.y + 0.02 or cx > s.dst.x + s.dst.w - 0.02 or cy > s.dst.y + s.dst.h - 0.02) continue;
        for (0..3) |c| worst = @max(worst, delta(got[(y * size + x) * 4 + c], want[c]));
    };
    return worst;
}

test "a sharp sprite in an atlas never shows the region next to it, and linear does" {
    var f: Fixture = undefined;
    try f.init(.{ .max_quads = 16 });
    defer f.deinit();
    const pixels = quadrants();
    const tex = try f.drawer.loadRgba(&pixels, 8, 8, 32);
    defer f.drawer.releaseTexture(tex);
    // Page two layers of the same quadrants for the array path, swapped so a wrong layer shows.
    var swapped: [8 * 8 * 4]u8 = undefined;
    for (0..8) |y| for (0..8) |x| {
        swapped[(y * 8 + x) * 4 ..][0..4].* = pixels[((7 - y) * 8 + x) * 4 ..][0..4].*;
    };
    const array = try f.drawer.loadRgbaArray(&.{
        .{ .pixels = &swapped, .width = 8, .height = 8, .pitch = 32 },
        .{ .pixels = &pixels, .width = 8, .height = 8, .pitch = 32 },
    }, .{});
    defer f.drawer.releaseTexture(array);
    const colors = [4]Rgba{ .{ 255, 0, 0, 255 }, .{ 0, 0, 255, 255 }, .{ 0, 255, 0, 255 }, .{ 255, 255, 0, 255 } };
    var linear_leaked = false;
    for (0..4) |quadrant| {
        const qx: f32 = @floatFromInt((quadrant % 2) * 4);
        const qy: f32 = @floatFromInt((quadrant / 2) * 4);
        for ([_]f32{ 2.5, 3.3, 7 }) |scale| for ([_][2]f32{ .{ 6, 7 }, .{ 6.4, 7.7 } }) |at| {
            for ([_]gpu.Texture{ tex, array }) |texture| {
                var s = quad(texture, at[0], at[1], scale, 4, 4);
                s.src = .{ .x = qx, .y = qy, .w = 4, .h = 4 };
                if (texture.layers != 0) s.layer = 1;
                var got: Image = undefined;
                try f.render(&.{s}, &got);
                try std.testing.expect(worstFromFlat(&got, s, colors[quadrant]) <= 1);
                // Flipped in both axes: the same four edges from the other side.
                s.src = .{ .x = qx + 4, .y = qy + 4, .w = -4, .h = -4 };
                try f.render(&.{s}, &got);
                try std.testing.expect(worstFromFlat(&got, s, colors[quadrant]) <= 1);
                if (texture.layers == 0 and scale == 3.3) {
                    s.filter = .linear;
                    s.src = .{ .x = qx, .y = qy, .w = 4, .h = 4 };
                    try f.render(&.{s}, &got);
                    if (worstFromFlat(&got, s, colors[quadrant]) > 20) linear_leaked = true;
                }
            }
        };
    }
    // The check means something: the same sprites drawn with linear do show the neighbours.
    try std.testing.expect(linear_leaked);
    // And rotated: every pixel stays a blend of the region's own colour only, so it equals the colour.
    var s = quad(tex, 20.5, 22.25, 3.3, 4, 4);
    s.src = .{ .x = 4, .y = 0, .w = 4, .h = 4 };
    s.rotation = 0.6;
    var got: Image = undefined;
    try f.render(&.{s}, &got);
    var checked: usize = 0;
    for (0..size) |y| for (0..size) |x| {
        const p = got[(y * size + x) * 4 ..][0..3];
        // Blue region over black: only blue may be lit.
        if (p[0] > 1 or p[1] > 1) return error.NeighbourShowed;
        if (p[2] > 0) checked += 1;
    };
    try std.testing.expect(checked > 100);
}

test "below 1x sharp is as smooth as linear, with and without mips" {
    var f: Fixture = undefined;
    try f.init(.{ .max_quads = 16 });
    defer f.deinit();
    const big = artPixels(32, 32, 4);
    const plain = try f.drawer.loadRgba(&big, 32, 32, 128);
    defer f.drawer.releaseTexture(plain);
    const mipped = try f.drawer.loadRgbaWithOptions(&big, 32, 32, 128, .{ .mips = true });
    defer f.drawer.releaseTexture(mipped);
    for ([_]gpu.Texture{ plain, mipped }) |texture| {
        for ([_]f32{ 0.5, 0.37, 0.8, 1 }) |scale| {
            var s = quad(texture, 10.3, 9.6, scale, 32, 32);
            var sharp: Image = undefined;
            var linear: Image = undefined;
            try f.render(&.{s}, &sharp);
            s.filter = .linear;
            try f.render(&.{s}, &linear);
            var worst: i32 = 0;
            for (sharp, linear) |a, b| worst = @max(worst, delta(a, b));
            if (worst > 3) std.debug.print("sharp differs from linear below 1x: scale {d}, mips {}, worst {d}\n", .{ scale, texture.mips, worst });
            try std.testing.expect(worst <= 3);
        }
    }
}

test "sprites with a material, a replace blend, or a particle layer draw nearest, not blurred" {
    var f: Fixture = undefined;
    try f.init(.{ .max_quads = 16 });
    defer f.deinit();
    try f.drawer.enableMaterials();
    const pixels = artPixels(8, 8, 5);
    const tex = try f.drawer.loadRgba(&pixels, 8, 8, 32);
    defer f.drawer.releaseTexture(tex);
    var sharp: Image = undefined;
    var point: Image = undefined;

    const flash = gpu.Material.flash(.{ .r = 255, .g = 0, .b = 0, .a = 255 }, 0.25);
    var s = quad(tex, 12.25, 10.5, 3.3, 8, 8);
    s.material = &flash;
    try f.render(&.{s}, &sharp);
    s.filter = .point;
    try f.render(&.{s}, &point);
    try std.testing.expectEqualSlices(u8, &point, &sharp);

    s = quad(tex, 12.25, 10.5, 3.3, 8, 8);
    s.blend = .replace;
    try f.render(&.{s}, &sharp);
    s.filter = .point;
    try f.render(&.{s}, &point);
    try std.testing.expectEqualSlices(u8, &point, &sharp);
}

test "a sharp sprite layer matches sharp world sprites, on every blend and with snapping" {
    var device = try drawer_tests.materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 4 });
    defer drawer.deinit();
    try drawer.enableSharp();
    const fixture: drawer_tests.SheetFixture = .{};
    const sheet = try drawer.loadSpriteSheet(fixture, &drawer_tests.SheetFixture.pngs, .{});
    defer drawer.releaseSpriteSheet(sheet);
    var layer: gpu.SpriteLayer = .{ .sheet = sheet, .instances = &drawer_tests.sheet_instances, .filter = .sharp };
    try drawer_tests.expectSheetPixels(&drawer, device, layer, "sharp, premultiplied");
    layer.scale = 2.5;
    layer.origin = .{ 3.5, 9.25 };
    try drawer_tests.expectSheetPixels(&drawer, device, layer, "sharp, 2.5x");
    layer.blend = .straight_alpha;
    layer.tint = .{ .r = 200, .g = 150, .b = 255, .a = 180 };
    layer.scale = 3.3;
    try drawer_tests.expectSheetPixels(&drawer, device, layer, "sharp, straight, 3.3x");
    layer.blend = .additive;
    layer.scale = 2;
    layer.snap = true;
    try drawer_tests.expectSheetPixels(&drawer, device, layer, "sharp, additive, snap");
}

test "a UI quad and a nine-slice take the filter per command, and a sharp quad draws as the sharp world sprite" {
    var f: Fixture = undefined;
    try f.init(.{ .max_quads = 32 });
    defer f.deinit();
    const pixels = artPixels(8, 8, 6);
    const tex = try f.drawer.loadRgba(&pixels, 8, 8, 32);
    defer f.drawer.releaseTexture(tex);
    var textures = [_]?gpu.Texture{tex};
    var filters = [_]?gpu.Filter{.sharp};
    const commands = [_]ui.draw.Command{.{ .quad = .{
        .texture = 0,
        .src = .{ .x = 0, .y = 0, .w = 8, .h = 8 },
        .dst = .{ .x = 10.25, .y = 12.5, .w = 20, .h = 20 },
        .tint = white,
    } }};
    var got: Image = undefined;
    _ = try f.drawer.render(f.target, .{ .clear = clear, .layers = &.{.{ .ui = .{ .commands = &commands, .textures = &textures, .filters = &filters } }} });
    try f.target.readRgba(&got);
    var world: Image = undefined;
    try f.render(&.{quad(tex, 10.25, 12.5, 2.5, 8, 8)}, &world);
    try std.testing.expectEqualSlices(u8, &world, &got);

    // The same command with `point` differs, so the filter reached the run.
    filters[0] = .point;
    var point: Image = undefined;
    _ = try f.drawer.render(f.target, .{ .clear = clear, .layers = &.{.{ .ui = .{ .commands = &commands, .textures = &textures, .filters = &filters } }} });
    try f.target.readRgba(&point);
    try std.testing.expect(!std.mem.eql(u8, &point, &got));

    // A nine-slice keeps every piece inside its own source rectangle: a 12 x 12 texture of nine flat 4-texel cells, border 4,
    // so each piece is one cell and every pixel of it must be the cell's colour.
    var cells: [12 * 12 * 4]u8 = undefined;
    const cell_color = [9]Rgba{
        .{ 255, 0, 0, 255 },   .{ 0, 255, 0, 255 },   .{ 0, 0, 255, 255 },
        .{ 255, 255, 0, 255 }, .{ 0, 255, 255, 255 }, .{ 255, 0, 255, 255 },
        .{ 255, 128, 0, 255 }, .{ 128, 0, 255, 255 }, .{ 255, 255, 255, 255 },
    };
    for (0..12) |y| for (0..12) |x| {
        cells[(y * 12 + x) * 4 ..][0..4].* = cell_color[(y / 4) * 3 + x / 4];
    };
    const cell_tex = try f.drawer.loadRgba(&cells, 12, 12, 48);
    defer f.drawer.releaseTexture(cell_tex);
    textures[0] = cell_tex;
    filters[0] = .sharp;
    const slice = [_]ui.draw.Command{.{ .nine_slice = .{
        .texture = 0,
        .src = .{ .x = 0, .y = 0, .w = 12, .h = 12 },
        .dst = .{ .x = 8.25, .y = 8.5, .w = 41, .h = 41 },
        .border = 4,
        .dst_border = 10,
        .tint = white,
    } }};
    _ = try f.drawer.render(f.target, .{ .clear = clear, .layers = &.{.{ .ui = .{ .commands = &slice, .textures = &textures, .filters = &filters } }} });
    try f.target.readRgba(&got);
    const xs = [4]f32{ 8.25, 18.25, 39.25, 49.25 };
    const ys = [4]f32{ 8.5, 18.5, 39.5, 49.5 };
    var worst: i32 = 0;
    var checked: usize = 0;
    for (0..size) |y| for (0..size) |x| {
        const cx = @as(f32, @floatFromInt(x)) + 0.5;
        const cy = @as(f32, @floatFromInt(y)) + 0.5;
        var col: usize = 3;
        var row: usize = 3;
        for (0..3) |i| {
            if (cx >= xs[i] + 0.02 and cx <= xs[i + 1] - 0.02) col = i;
            if (cy >= ys[i] + 0.02 and cy <= ys[i + 1] - 0.02) row = i;
        }
        if (col == 3 or row == 3) continue;
        checked += 1;
        for (0..3) |c| worst = @max(worst, delta(got[(y * size + x) * 4 + c], cell_color[row * 3 + col][c]));
    };
    try std.testing.expect(checked > 1200);
    try std.testing.expect(worst <= 1);
}

test "a source rectangle with fractional edges, under a texel, or with no width reads only the texels it touches" {
    var f: Fixture = undefined;
    try f.init(.{ .max_quads = 16 });
    defer f.deinit();
    const pixels = artPixels(8, 8, 7);
    const tex = try f.drawer.loadRgba(&pixels, 8, 8, 32);
    defer f.drawer.releaseTexture(tex);
    const art: Art = .{ .pixels = &pixels, .w = 8, .h = 8 };
    const cases = [_]struct { src: ui.draw.Rect, name: []const u8 }{
        .{ .src = .{ .x = 1.3, .y = 2.2, .w = 3.4, .h = 3.7 }, .name = "fractional" },
        .{ .src = .{ .x = 2.2, .y = 3.1, .w = 0.5, .h = 0.6 }, .name = "under one texel" },
        .{ .src = .{ .x = 4, .y = 1.9, .w = 0, .h = 3 }, .name = "no width" },
        .{ .src = .{ .x = 6.6, .y = 0.4, .w = -2.3, .h = 2.1 }, .name = "flipped and fractional" },
    };
    for (cases) |case| for ([_]f32{ 1, 2.5, 3.3 }) |scale| {
        var s = quad(tex, 9.25, 11.5, scale, 8, 8);
        s.src = case.src;
        s.dst.w = @max(6, @abs(case.src.w) * 4 * scale);
        s.dst.h = @max(6, @abs(case.src.h) * 4 * scale);
        var label: [64]u8 = undefined;
        try f.expectModel(art, s, try std.fmt.bufPrint(&label, "{s} at {d}", .{ case.name, scale }), 3);
    };
}

test "a sharp sprite is not padded by the material that drew before it" {
    var f: Fixture = undefined;
    try f.init(.{ .max_quads = 16 });
    defer f.deinit();
    try f.drawer.enableMaterials();
    const pixels = artPixels(8, 8, 8);
    const tex = try f.drawer.loadRgba(&pixels, 8, 8, 32);
    defer f.drawer.releaseTexture(tex);
    // A padded outline material first, then a plain sharp sprite and a sharp UI quad in the same frame.
    const outline = gpu.Material.outline(.{ .r = 0, .g = 255, .b = 0, .a = 255 }, 3);
    var padded = quad(tex, 4, 4, 2, 8, 8);
    padded.filter = .point;
    padded.material = &outline;
    const plain = quad(tex, 30.25, 12.5, 2.5, 8, 8);
    var alone: Image = undefined;
    try f.render(&.{plain}, &alone);
    var got: Image = undefined;
    try f.render(&.{ padded, plain }, &got);
    // The plain sprite's rows and columns are the same with or without the material before it.
    for (12..36) |y| for (30..52) |x| for (0..3) |c|
        try std.testing.expect(delta(got[(y * size + x) * 4 + c], alone[(y * size + x) * 4 + c]) <= 1);

    var textures = [_]?gpu.Texture{tex};
    var filters = [_]?gpu.Filter{.sharp};
    const commands = [_]ui.draw.Command{.{ .quad = .{
        .texture = 0,
        .src = .{ .x = 0, .y = 0, .w = 8, .h = 8 },
        .dst = .{ .x = 30.25, .y = 12.5, .w = 20, .h = 20 },
        .tint = white,
    } }};
    const frame_layers = [_]gpu.Layer{
        .{ .world = &.{.{ .sprite = padded }} },
        .{ .ui = .{ .commands = &commands, .textures = &textures, .filters = &filters } },
    };
    _ = try f.drawer.render(f.target, .{ .clear = clear, .layers = &frame_layers });
    try f.target.readRgba(&got);
    for (12..36) |y| for (30..52) |x| for (0..3) |c|
        try std.testing.expect(delta(got[(y * size + x) * 4 + c], alone[(y * size + x) * 4 + c]) <= 1);
}

test "drawing sharp before enableSharp is an error, and enabling it later works" {
    var device = try drawer_tests.materialDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(std.testing.allocator, device, .{ .max_quads = 4 });
    defer drawer.deinit();
    const pixels = artPixels(8, 8, 9);
    const tex = try drawer.loadRgba(&pixels, 8, 8, 32);
    defer drawer.releaseTexture(tex);
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const s = quad(tex, 5, 5, 2.5, 8, 8);
    try std.testing.expectError(error.SharpNotEnabled, drawer.render(target, .{ .layers = &.{.{ .world = &.{.{ .sprite = s }} }} }));
    var point = s;
    point.filter = .point;
    _ = try drawer.render(target, .{ .layers = &.{.{ .world = &.{.{ .sprite = point }} }} });
    try drawer.enableSharp();
    try drawer.enableSharp();
    _ = try drawer.render(target, .{ .layers = &.{.{ .world = &.{.{ .sprite = s }} }} });
}
