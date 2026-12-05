//! Sharp sprite demo (GKIT-108): the same pixel art drawn with `point`, `linear` and `sharp` side by side, at 2.5x by default.
//!
//!   zig build sharp-demo                          writes artifacts/sharp/sharp-actual.png and sharp-x3.png
//!   zig build sharp-demo -- --out DIR --scale 3.3 the pictures into DIR, the art at another scale
//!   zig build sharp-demo -- --check               renders and asserts the three looks differ and agree at 1x
//!
//! Left to right: point (one pip above the panel), linear (two pips), sharp (three pips). Each panel has a mushroom at the
//! scale, a rotated one, a 1x one, thin stripes at the scale and at 3.3x, and a row of three mushrooms half a pixel apart,
//! which shimmers with `point` when it moves. Mushroom and stripes share one 32 x 16 texture, so the stripes touch the
//! mushroom's right edge: `linear` shows them there. `sharp-actual.png` is the picture at its real size, `sharp-x3.png` the
//! same pixels enlarged three times for looking at.
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;

const panel_w = 160;
const height = 164;
const width = panel_w * 3;
const enlarge = 3;
const usage = "usage: zig build sharp-demo -- [--out DIR] [--scale S] [--check]\n";

const mushroom = [16][]const u8{
    "....kkkkkkkk....",
    "..kkrrrrrrrrkk..",
    ".krrrwwwrrrrrrk.",
    ".krrwwwwrrrwwrk.",
    "krrrwwwwrrwwwwrk",
    "krrrrwwrrrrwwrrk",
    "krrrrrrrrrrrrrrk",
    "krrwwrrrrrwwrrrk",
    ".kkkkkkkkkkkkkk.",
    "...kbbbbbbbbk...",
    "...kbbbbbbbbk...",
    "...kbbkbbkbbk...",
    "...kbbbbbbbbk...",
    "...kssbbbbssk...",
    "....kksssssk....",
    ".....kkkkkkk....",
};

fn paletteColor(c: u8) [4]u8 {
    return switch (c) {
        'k' => .{ 28, 20, 36, 255 },
        'r' => .{ 214, 52, 60, 255 },
        'w' => .{ 250, 244, 232, 255 },
        'b' => .{ 238, 214, 170, 255 },
        's' => .{ 178, 140, 106, 255 },
        else => .{ 0, 0, 0, 0 },
    };
}

/// The 32 x 16 atlas: the mushroom on the left (premultiplied, so its edges blend cleanly) and one-pixel stripes on the right.
fn atlas() [32 * 16 * 4]u8 {
    var out: [32 * 16 * 4]u8 = undefined;
    for (0..16) |y| for (0..32) |x| {
        var px: [4]u8 = undefined;
        if (x < 16) {
            px = paletteColor(mushroom[y][x]);
        } else {
            const u = x - 16;
            const on = u % 2 == 0 or y % 4 == 0;
            px = if (on) .{ 120, 220, 255, 255 } else .{ 16, 24, 56, 255 };
        }
        out[(y * 32 + x) * 4 ..][0..4].* = px;
    };
    return out;
}

const mushroom_src: ui.draw.Rect = .{ .x = 0, .y = 0, .w = 16, .h = 16 };
const stripes_src: ui.draw.Rect = .{ .x = 16, .y = 0, .w = 16, .h = 16 };

const Scene = struct {
    worlds: [3 * 16]gpu.World = undefined,
    len: usize = 0,

    fn add(s: *Scene, world: gpu.World) void {
        s.worlds[s.len] = world;
        s.len += 1;
    }

    fn art(s: *Scene, texture: gpu.Texture, filter: gpu.Filter, src: ui.draw.Rect, x: f32, y: f32, scale: f32, rotation: f32) void {
        s.add(.{ .sprite = .{
            .texture = texture,
            .src = src,
            .dst = .{ .x = x, .y = y, .w = src.w * scale, .h = src.h * scale },
            .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
            .blend = .premultiplied_alpha,
            .filter = filter,
            .rotation = rotation,
        } });
    }

    fn panel(s: *Scene, texture: gpu.Texture, filter: gpu.Filter, index: usize, scale: f32) void {
        const left: f32 = @floatFromInt(index * panel_w);
        const back: ui.draw.Color = if (index % 2 == 0) .{ .r = 34, .g = 38, .b = 52, .a = 255 } else .{ .r = 42, .g = 46, .b = 62, .a = 255 };
        s.add(.{ .solid = .{ .dst = .{ .x = left, .y = 0, .w = panel_w, .h = height }, .tint = back } });
        for (0..index + 1) |pip| {
            const x = left + 6 + @as(f32, @floatFromInt(pip)) * 6;
            s.add(.{ .solid = .{ .dst = .{ .x = x, .y = 3, .w = 4, .h = 4 }, .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 }, .blend = .straight_alpha } });
        }
        s.art(texture, filter, mushroom_src, left + 10, 12, scale, 0);
        s.art(texture, filter, mushroom_src, left + 62, 12, scale, 0.35);
        s.art(texture, filter, mushroom_src, left + 124, 12, 1, 0);
        s.art(texture, filter, stripes_src, left + 10, 62, scale, 0);
        s.art(texture, filter, stripes_src, left + 60, 62, 3.3, 0);
        for (0..3) |i| {
            const phase: f32 = @floatFromInt(i);
            s.art(texture, filter, mushroom_src, left + 6 + phase * 50.5, 118, scale, 0);
        }
    }
};

pub fn main(init: std.process.Init) !void {
    defer sdl.SDL_Quit();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    run(init.gpa, init.io, args[1..]) catch |failure| {
        std.debug.print("sharp-demo: {s}: {s}\n", .{ @errorName(failure), sdl.SDL_GetError() });
        return failure;
    };
}

/// The whole demo with `main`'s arguments; the iOS metal check (`tools/metal-check.zig`) calls it too.
pub fn run(gpa: std.mem.Allocator, io: std.Io, args: []const [:0]const u8) !void {
    var out_dir: []const u8 = "artifacts/sharp";
    var scale: f32 = 2.5;
    var check_only = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--out") and i + 1 < args.len) {
            i += 1;
            out_dir = args[i];
        } else if (std.mem.eql(u8, args[i], "--scale") and i + 1 < args.len) {
            i += 1;
            scale = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, args[i], "--check")) {
            check_only = true;
        } else {
            std.debug.print("{s}", .{usage});
            return error.InvalidArguments;
        }
    }
    const a = gpa;
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 256 });
    defer drawer.deinit();
    try drawer.enableSharp();
    const pixels = atlas();
    const texture = try drawer.loadRgba(&pixels, 32, 16, 32 * 4);
    defer drawer.releaseTexture(texture);

    var scene: Scene = .{};
    for ([_]gpu.Filter{ .point, .linear, .sharp }, 0..) |filter, index| scene.panel(texture, filter, index, scale);
    var actual = try gpu.Offscreen.init(device, width, height);
    defer actual.deinit();
    _ = try drawer.render(actual, .{ .clear = .{ .r = 0, .g = 0, .b = 0, .a = 255 }, .layers = &.{.{ .world = scene.worlds[0..scene.len] }} });

    if (check_only) return check(a, &actual);

    // The enlarged copy: the picture as a point-filtered sprite on a bigger target.
    var big = try gpu.Offscreen.init(device, width * enlarge, height * enlarge);
    defer big.deinit();
    const zoom: gpu.Sprite = .{
        .texture = actual.asTexture(),
        .src = .{ .x = 0, .y = 0, .w = width, .h = height },
        .dst = .{ .x = 0, .y = 0, .w = width * enlarge, .h = height * enlarge },
        .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        .blend = .replace,
        .filter = .point,
    };
    _ = try drawer.render(big, .{ .layers = &.{.{ .world = &.{.{ .sprite = zoom }} }} });
    try std.Io.Dir.cwd().createDirPath(io, out_dir);
    const actual_path = try std.fmt.allocPrintSentinel(a, "{s}/sharp-actual.png", .{out_dir}, 0);
    defer a.free(actual_path);
    const big_path = try std.fmt.allocPrintSentinel(a, "{s}/sharp-x3.png", .{out_dir}, 0);
    defer a.free(big_path);
    try actual.writePng(a, actual_path);
    try big.writePng(a, big_path);
    std.debug.print("sharp-demo: {s} and {s} (point, linear, sharp from the left, at {d}x)\n", .{ actual_path, big_path, scale });
}

fn check(a: std.mem.Allocator, actual: *gpu.Offscreen) !void {
    const pixels = try a.alloc(u8, width * height * 4);
    defer a.free(pixels);
    try actual.readRgba(pixels);
    var differing: [3]usize = .{ 0, 0, 0 };
    var one_x_differs: usize = 0;
    for (0..height) |y| for (0..panel_w) |x| {
        const at = (y * width + x) * 4;
        const linear = (y * width + x + panel_w) * 4;
        const sharp = (y * width + x + 2 * panel_w) * 4;
        // Panels differ in the pips and the background tone, so compare the art only: below the pip row, left of the 1x mushroom.
        if (y < 10) continue;
        if (!std.mem.eql(u8, pixels[at + 0 .. at + 3], pixels[sharp + 0 .. sharp + 3])) differing[0] += 1;
        if (!std.mem.eql(u8, pixels[linear + 0 .. linear + 3], pixels[sharp + 0 .. sharp + 3])) differing[1] += 1;
        if (!std.mem.eql(u8, pixels[at + 0 .. at + 3], pixels[linear + 0 .. linear + 3])) differing[2] += 1;
        // The 1x mushroom (x 124..140, y 12..28) is the same art pixel for pixel under point and sharp.
        if (x >= 124 and x < 140 and y >= 12 and y < 28 and !std.mem.eql(u8, pixels[at + 0 .. at + 3], pixels[sharp + 0 .. sharp + 3])) one_x_differs += 1;
    };
    for (differing, [_][]const u8{ "point and sharp", "linear and sharp", "point and linear" }) |count, what| {
        if (count < 1500) {
            std.debug.print("sharp-demo: check failed: {s} look alike ({d} pixels differ)\n", .{ what, count });
            return error.CheckFailed;
        }
    }
    if (one_x_differs != 0) {
        std.debug.print("sharp-demo: check failed: sharp at 1x differs from point in {d} pixels\n", .{one_x_differs});
        return error.CheckFailed;
    }
    std.debug.print("sharp-demo: all checks passed\n", .{});
}
