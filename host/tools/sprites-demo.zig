//! 2D sprite features demo (GKIT-115): pivot, tiling and scrolling, the glow and cracks materials.
//!
//!   zig build sprites-demo                        writes artifacts/sprites/NAME.png, each scene enlarged 3 times
//!   zig build sprites-demo -- --out DIR           the pictures into DIR
//!   zig build sprites-demo -- --check             renders and asserts the pixels each scene must have
//!
//! Every scene is a small target drawn through the real drawer and then enlarged with a nearest-filtered sprite, so a
//! person can look at the real pixels.
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;

const Color = ui.draw.Color;
const Rect = ui.draw.Rect;
const white: Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
const enlarge = 3;
const usage = "usage: zig build sprites-demo -- [--out DIR] [--check]\n";

/// A 16 x 16 flag: a pole on the left and a red banner with a white corner, so a turn and a pivot are easy to read.
fn flagPixels() [16 * 16 * 4]u8 {
    var out = std.mem.zeroes([16 * 16 * 4]u8);
    for (0..16) |y| for (0..16) |x| {
        const pole = x == 1 or x == 2;
        const banner = x >= 3 and x < 15 and y >= 1 and y < 9;
        const corner = x >= 13 and x < 15 and y >= 1 and y < 3;
        const px: [4]u8 = if (pole) .{ 226, 200, 150, 255 } else if (corner) .{ 255, 255, 255, 255 } else if (banner) .{ 214, 52, 60, 255 } else .{ 0, 0, 0, 0 };
        out[(y * 16 + x) * 4 ..][0..4].* = px;
    };
    return out;
}

/// A 16 x 16 brick tile whose edges are mortar, so it repeats with no seam and a scroll is easy to read.
fn brickPixels() [16 * 16 * 4]u8 {
    var out: [16 * 16 * 4]u8 = undefined;
    for (0..16) |y| for (0..16) |x| {
        const row = y / 8;
        const bx = (x + row * 8) % 16;
        const mortar = y % 8 == 0 or bx == 0;
        const shade: u8 = @intCast(150 + ((x * 7 + y * 13) % 5) * 8);
        const px: [4]u8 = if (mortar) .{ 70, 62, 58, 255 } else .{ shade, @intCast(shade / 3 + 20), @intCast(shade / 4 + 16), 255 };
        out[(y * 16 + x) * 4 ..][0..4].* = px;
    };
    return out;
}

/// A 24 x 24 blob with a darker belly and two eyes: a silhouette that is not round, so a glow has something to follow.
fn blobPixels() [24 * 24 * 4]u8 {
    var out = std.mem.zeroes([24 * 24 * 4]u8);
    for (0..24) |y| for (0..24) |x| {
        const dx = (@as(f32, @floatFromInt(x)) + 0.5 - 12) / 11;
        const dy = (@as(f32, @floatFromInt(y)) + 0.5 - 14) / 9;
        const horn = (x == 6 or x == 17) and y >= 1 and y < 5;
        if (dx * dx + dy * dy > 1 and !horn) continue;
        const eye = (x == 8 or x == 9 or x == 14 or x == 15) and (y == 11 or y == 12);
        const px: [4]u8 = if (eye) .{ 250, 244, 232, 255 } else if (y > 18) .{ 70, 140, 80, 255 } else .{ 96, 188, 104, 255 };
        out[(y * 24 + x) * 4 ..][0..4].* = px;
    };
    return out;
}

/// A 32 x 32 crack mask: value 255 for the early cracks and 128 for the heavy ones, 0 elsewhere.
fn crackPixels() [32 * 32 * 4]u8 {
    var out = std.mem.zeroes([32 * 32 * 4]u8);
    for (0..32 * 32) |i| out[i * 4 + 3] = 255;
    const early = [_][4]i32{ .{ 4, 2, 15, 15 }, .{ 15, 15, 29, 9 }, .{ 15, 15, 17, 24 }, .{ 17, 24, 12, 31 } };
    const heavy = [_][4]i32{ .{ 15, 15, 3, 21 }, .{ 15, 15, 26, 27 }, .{ 22, 12, 26, 2 }, .{ 9, 18, 2, 30 }, .{ 24, 14, 31, 18 } };
    for (heavy) |l| line(&out, l, 128);
    for (early) |l| line(&out, l, 255);
    return out;
}

fn line(out: *[32 * 32 * 4]u8, l: [4]i32, value: u8) void {
    const steps: i32 = @intCast(@max(@abs(l[2] - l[0]), @abs(l[3] - l[1])));
    var i: i32 = 0;
    while (i <= steps) : (i += 1) {
        const x: usize = @intCast(l[0] + @divTrunc((l[2] - l[0]) * i + @divTrunc(steps, 2), steps));
        const y: usize = @intCast(l[1] + @divTrunc((l[3] - l[1]) * i + @divTrunc(steps, 2), steps));
        out[(y * 32 + x) * 4] = value;
    }
}

const Scene = struct {
    name: []const u8,
    width: u32,
    height: u32,
    clear: Color,
};

const Rig = struct {
    a: std.mem.Allocator,
    device: gpu.Device,
    drawer: *gpu.Drawer,
    flag: gpu.Texture,
    brick: gpu.Texture,
    blob: gpu.Texture,
    crack: gpu.Texture,
    out_dir: []const u8,
    io: std.Io,
    check_only: bool,

    fn marker(x: f32, y: f32, color: Color) gpu.World {
        return .{ .solid = .{ .dst = .{ .x = x - 1.5, .y = y - 1.5, .w = 3, .h = 3 }, .tint = color } };
    }

    fn flagSprite(r: Rig, x: f32, y: f32, scale: f32) gpu.Sprite {
        return .{
            .texture = r.flag,
            .src = .{ .x = 0, .y = 0, .w = 16, .h = 16 },
            .dst = .{ .x = x, .y = y, .w = 16 * scale, .h = 16 * scale },
            .tint = white,
            .filter = .point,
        };
    }

    /// Draws the scene, then writes it and an enlarged copy, or hands the pixels to `check`.
    fn finish(r: Rig, scene: Scene, world: []const gpu.World, pixels: []u8) !void {
        var target = try gpu.Offscreen.init(r.device, scene.width, scene.height);
        defer target.deinit();
        _ = try r.drawer.render(target, .{ .clear = scene.clear, .layers = &.{.{ .world = world }} });
        try target.readRgba(pixels);
        if (r.check_only) return;
        var big = try gpu.Offscreen.init(r.device, scene.width * enlarge, scene.height * enlarge);
        defer big.deinit();
        const zoom: gpu.Sprite = .{
            .texture = target.asTexture(),
            .src = .{ .x = 0, .y = 0, .w = @floatFromInt(scene.width), .h = @floatFromInt(scene.height) },
            .dst = .{ .x = 0, .y = 0, .w = @floatFromInt(scene.width * enlarge), .h = @floatFromInt(scene.height * enlarge) },
            .tint = white,
            .blend = .replace,
            .filter = .point,
        };
        _ = try r.drawer.render(big, .{ .layers = &.{.{ .world = &.{.{ .sprite = zoom }} }} });
        try std.Io.Dir.cwd().createDirPath(r.io, r.out_dir);
        const path = try std.fmt.allocPrintSentinel(r.a, "{s}/{s}.png", .{ r.out_dir, scene.name }, 0);
        defer r.a.free(path);
        try big.writePng(r.a, path);
        std.debug.print("sprites-demo: {s}\n", .{path});
    }

    fn pixelAt(pixels: []const u8, width: u32, x: usize, y: usize) [3]u8 {
        return pixels[(y * width + x) * 4 ..][0..3].*;
    }

    /// The flag turned a quarter about three points: its centre (the old behaviour), its top left corner and the foot of
    /// its pole; then scaled about the foot. A ghost of the unturned flag and a dot on each pivot show where it is.
    fn pivot(r: Rig) !void {
        const scene: Scene = .{ .name = "pivot", .width = 240, .height = 120, .clear = .{ .r = 24, .g = 28, .b = 40, .a = 255 } };
        var world: [16]gpu.World = undefined;
        var n: usize = 0;
        const cases = [_]struct { x: f32, pivot: [2]f32, scale: f32 }{
            .{ .x = 8, .pivot = .{ 0.5, 0.5 }, .scale = 1 },
            .{ .x = 72, .pivot = .{ 0, 0 }, .scale = 1 },
            .{ .x = 120, .pivot = .{ 0.1, 1 }, .scale = 1 },
            .{ .x = 176, .pivot = .{ 0.1, 1 }, .scale = 1.6 },
        };
        for (cases) |c| {
            var ghost = r.flagSprite(c.x, 36, 2);
            ghost.dst.w = 32;
            ghost.dst.h = 32;
            ghost.tint = .{ .r = 255, .g = 255, .b = 255, .a = 70 };
            world[n] = .{ .sprite = ghost };
            n += 1;
            var turned = ghost;
            turned.tint = white;
            turned.rotation = std.math.pi / 2.0;
            turned.pivot = c.pivot;
            turned.scale = .{ c.scale, c.scale };
            world[n] = .{ .sprite = turned };
            n += 1;
            world[n] = marker(c.x + 32 * c.pivot[0], 36 + 32 * c.pivot[1], .{ .r = 80, .g = 255, .b = 120, .a = 255 });
            n += 1;
        }
        const pixels = try r.a.alloc(u8, scene.width * scene.height * 4);
        defer r.a.free(pixels);
        try r.finish(scene, world[0..n], pixels);
        if (!r.check_only) return;
        // Turned about the top left corner, the flag lies to the lower left of that corner: its pole (x 2..4 of 16, scaled
        // 2x) ends up along the top edge of the ghost's box, and nothing is drawn right of the corner.
        const corner_x = 72;
        const solid = struct {
            fn isRed(p: [3]u8) bool {
                return p[0] > 150 and p[1] < 100;
            }
        };
        if (!solid.isRed(pixelAt(pixels, scene.width, corner_x - 12, 36 + 12))) return error.CheckFailed;
        if (solid.isRed(pixelAt(pixels, scene.width, corner_x + 20, 36 + 12))) return error.CheckFailed;
    }

    /// One brick texture drawn three ways: repeated 4 x 4, the same scrolled by a quarter and a half tile, and repeated 2 x 2
    /// with a linear filter and the repeat count of one axis negative, which mirrors it.
    fn tile(r: Rig) !void {
        const scene: Scene = .{ .name = "tile", .width = 232, .height = 80, .clear = .{ .r = 24, .g = 28, .b = 40, .a = 255 } };
        const cases = [_]struct { tile: gpu.Tile, filter: gpu.Filter }{
            .{ .tile = .{ .repeat = .{ 4, 4 } }, .filter = .point },
            .{ .tile = .{ .repeat = .{ 4, 4 }, .scroll = .{ 0.25, 0.5 } }, .filter = .point },
            .{ .tile = .{ .repeat = .{ -2.5, 2 }, .scroll = .{ 0, 0.25 } }, .filter = .linear },
        };
        var world: [cases.len]gpu.World = undefined;
        for (cases, 0..) |c, i| world[i] = .{ .sprite = .{
            .texture = r.brick,
            .src = .{ .x = 0, .y = 0, .w = 16, .h = 16 },
            .dst = .{ .x = 8 + 74 * @as(f32, @floatFromInt(i)), .y = 8, .w = 64, .h = 64 },
            .tint = white,
            .filter = c.filter,
            .tile = c.tile,
        } };
        const pixels = try r.a.alloc(u8, scene.width * scene.height * 4);
        defer r.a.free(pixels);
        try r.finish(scene, &world, pixels);
        if (!r.check_only) return;
        // Panel 1 is the tile 4 times across: pixel (x, y) and (x + 16, y + 16) are the same brick. Panel 2 has the pattern
        // moved 4 pixels right and 8 down, so its pixel (x + 4, y + 8) is panel 1's (x, y).
        for ([_][2]usize{ .{ 3, 5 }, .{ 20, 11 }, .{ 40, 30 } }) |at| {
            const base = pixelAt(pixels, scene.width, 8 + at[0], 8 + at[1]);
            if (!std.mem.eql(u8, &base, &pixelAt(pixels, scene.width, 8 + at[0] + 16, 8 + at[1] + 16))) return error.CheckFailed;
            if (!std.mem.eql(u8, &base, &pixelAt(pixels, scene.width, 8 + 74 + at[0] + 4, 8 + at[1] + 8))) return error.CheckFailed;
        }
    }

    fn blobSprite(r: Rig, x: f32, y: f32, material: ?*const gpu.Material) gpu.Sprite {
        return .{
            .texture = r.blob,
            .src = .{ .x = 0, .y = 0, .w = 24, .h = 24 },
            .dst = .{ .x = x, .y = y, .w = 72, .h = 72 },
            .tint = white,
            .filter = .point,
            .material = material,
        };
    }

    /// Four glows round the same blob: the game's orange and rare purple at 2 + 7 texels, the danger red at 0 + 4, and a
    /// faint green one. The blob is drawn at 3x, so its texels are three pixels wide and a glow of 9 texels is 27 pixels.
    fn glow(r: Rig) !void {
        const scene: Scene = .{ .name = "glow", .width = 440, .height = 130, .clear = .{ .r = 28, .g = 24, .b = 34, .a = 255 } };
        const lines = [_]gpu.Material{
            .glow(.{ .r = 255, .g = 154, .b = 60, .a = 255 }, 2, 7, 1),
            .glow(.{ .r = 176, .g = 108, .b = 255, .a = 255 }, 2, 7, 1),
            .glow(.{ .r = 232, .g = 72, .b = 44, .a = 255 }, 0, 4, 1),
            .glow(.{ .r = 79, .g = 214, .b = 154, .a = 255 }, 2, 7, 0.4),
        };
        var world: [lines.len]gpu.World = undefined;
        for (&lines, 0..) |*m, i| world[i] = .{ .sprite = r.blobSprite(27 + 110 * @as(f32, @floatFromInt(i)), 29, m) };
        const pixels = try r.a.alloc(u8, scene.width * scene.height * 4);
        defer r.a.free(pixels);
        try r.finish(scene, &world, pixels);
        if (!r.check_only) return;
        // The first blob's leftmost opaque column is texel 1, three pixels in. Two pixels beside it, inside the 2 texel core,
        // the glow is the full orange; beyond its 9 texels (27 pixels) it is the background.
        const near = pixelAt(pixels, scene.width, 27 + 1, 29 + 42);
        if (!(near[0] > 230 and near[1] > 130 and near[1] < 180 and near[2] < 100)) return error.CheckFailed;
        if (!std.mem.eql(u8, &pixelAt(pixels, scene.width, 1, 29 + 42), &.{ 28, 24, 34 })) return error.CheckFailed;
        // Inside the sprite the glow is not drawn at all, and the glow fades: halfway out it is dimmer than the core.
        const mid = pixelAt(pixels, scene.width, 27 + 3 - 17, 29 + 42);
        if (!(mid[0] < near[0] and mid[0] > 28)) return error.CheckFailed;
    }

    /// The same blob at three damages with a crack mask tiled over it: whole, early cracks, early and heavy cracks.
    fn cracks(r: Rig) !void {
        const scene: Scene = .{ .name = "cracks", .width = 264, .height = 96, .clear = .{ .r = 40, .g = 34, .b = 46, .a = 255 } };
        const ink: Color = .{ .r = 0x12, .g = 0x0c, .b = 0x10, .a = 255 };
        const edge: Color = .{ .r = 0xc4, .g = 0xa0, .b = 0x78, .a = 255 };
        const stages = [_]gpu.Material{
            .cracks(r.crack, 0, ink, edge, .{ 0, 0 }),
            .cracks(r.crack, 0.3, ink, edge, .{ 0, 0 }),
            .cracks(r.crack, 0.7, ink, edge, .{ 0, 0 }),
        };
        var world: [stages.len]gpu.World = undefined;
        for (&stages, 0..) |*m, i| world[i] = .{ .sprite = r.blobSprite(8 + 86 * @as(f32, @floatFromInt(i)), 12, m) };
        const pixels = try r.a.alloc(u8, scene.width * scene.height * 4);
        defer r.a.free(pixels);
        try r.finish(scene, &world, pixels);
        if (!r.check_only) return;
        // Count ink pixels per stage and make sure none lies outside the blob's silhouette (the corner box).
        var ink_count: [3]usize = .{ 0, 0, 0 };
        for (0..3) |i| {
            const left = 8 + 86 * i;
            for (0..72) |y| for (0..72) |x| {
                const p = pixelAt(pixels, scene.width, left + x, 12 + y);
                if (p[0] < 30 and p[1] < 24 and p[2] < 30) ink_count[i] += 1;
            };
            const corner = pixelAt(pixels, scene.width, left + 1, 12 + 70);
            if (!std.mem.eql(u8, &corner, &.{ 40, 34, 46 })) return error.CheckFailed;
        }
        if (ink_count[0] != 0 or ink_count[1] < 100 or ink_count[2] < ink_count[1] + 100) return error.CheckFailed;
    }
};

pub fn main(init: std.process.Init) !void {
    defer sdl.SDL_Quit();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    run(init, args[1..]) catch |failure| {
        std.debug.print("sprites-demo: {s}: {s}\n", .{ @errorName(failure), sdl.SDL_GetError() });
        return failure;
    };
}

fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    var out_dir: []const u8 = "artifacts/sprites";
    var check_only = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--out") and i + 1 < args.len) {
            i += 1;
            out_dir = args[i];
        } else if (std.mem.eql(u8, args[i], "--check")) {
            check_only = true;
        } else {
            std.debug.print("{s}", .{usage});
            return error.InvalidArguments;
        }
    }
    const a = init.gpa;
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 1024 });
    defer drawer.deinit();
    try drawer.enableMaterials();
    const flag_pixels = flagPixels();
    const flag = try drawer.loadRgba(&flag_pixels, 16, 16, 16 * 4);
    defer drawer.releaseTexture(flag);
    const brick_pixels = brickPixels();
    const brick = try drawer.loadRgba(&brick_pixels, 16, 16, 16 * 4);
    defer drawer.releaseTexture(brick);
    const blob_pixels = blobPixels();
    const blob = try drawer.loadRgba(&blob_pixels, 24, 24, 24 * 4);
    defer drawer.releaseTexture(blob);
    const crack_pixels = crackPixels();
    const crack = try drawer.loadRgba(&crack_pixels, 32, 32, 32 * 4);
    defer drawer.releaseTexture(crack);
    const rig: Rig = .{ .a = a, .device = device, .drawer = &drawer, .flag = flag, .brick = brick, .blob = blob, .crack = crack, .out_dir = out_dir, .io = init.io, .check_only = check_only };
    try rig.pivot();
    try rig.tile();
    try rig.glow();
    try rig.cracks();
    if (check_only) std.debug.print("sprites-demo: all checks passed\n", .{});
}
