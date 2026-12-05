//! The 2D world demo (GKIT-115): one scene per feature in `tools/world2d/`, each drawn in a smooth and a pixel panel at 1x and
//! 2.5x, at two phone sizes.
//!
//!   zig build world2d-demo                         every scene, writing artifacts/world2d/NAME-WxH-Sx.png
//!   zig build world2d-demo -- --scene shapes       one scene
//!   zig build world2d-demo -- --out DIR            the pictures into DIR
//!   zig build world2d-demo -- --check              renders 720 x 1600 at both scales and asserts each scene's pixels
//!
//! To add a scene: put a file in `tools/world2d/` that exports a `scene.Scene` (see `scene.zig`) and list it in `scenes`.
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const sdl = host.sdl;
const scene = @import("world2d/scene.zig");

const scenes = [_]scene.Scene{
    @import("world2d/shapes.zig").shapes_scene,
};

const sizes = [_][2]u32{ .{ 720, 1600 }, .{ 1080, 1920 } };
const units = [_]f32{ 1, 2.5 };
const usage = "usage: zig build world2d-demo -- [--scene NAME] [--out DIR] [--check]\n";
const clear: scene.Color = .{ .r = 12, .g = 14, .b = 20, .a = 255 };

pub fn main(init: std.process.Init) !void {
    defer sdl.SDL_Quit();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    run(init, args[1..]) catch |failure| {
        std.debug.print("world2d-demo: {s}: {s}\n", .{ @errorName(failure), sdl.SDL_GetError() });
        return failure;
    };
}

fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    var out_dir: []const u8 = "artifacts/world2d";
    var only: ?[]const u8 = null;
    var check_only = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--out") and i + 1 < args.len) {
            i += 1;
            out_dir = args[i];
        } else if (std.mem.eql(u8, args[i], "--scene") and i + 1 < args.len) {
            i += 1;
            only = args[i];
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
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 2048 });
    defer drawer.deinit();
    const worlds = try a.alloc(gpu.World, 2048);
    defer a.free(worlds);
    if (!check_only) try std.Io.Dir.cwd().createDirPath(init.io, out_dir);

    var matched = false;
    for (scenes) |s| {
        if (only) |name| if (!std.mem.eql(u8, name, s.name)) continue;
        matched = true;
        try s.enable(&drawer);
        for (sizes, 0..) |size, size_index| for (units) |unit| {
            if (check_only and size_index != 0) continue;
            try renderScene(a, &drawer, device, s, size, unit, worlds, if (check_only) null else out_dir);
        };
    }
    if (!matched) {
        std.debug.print("world2d-demo: no scene named {s}\n", .{only.?});
        return error.UnknownScene;
    }
    std.debug.print("world2d-demo: all checks passed\n", .{});
}

fn renderScene(a: std.mem.Allocator, drawer: *gpu.Drawer, device: gpu.Device, s: scene.Scene, size: [2]u32, unit: f32, worlds: []gpu.World, out_dir: ?[]const u8) !void {
    var canvas: scene.Canvas = .{ .worlds = worlds };
    const width: f32 = @floatFromInt(size[0]);
    const height: f32 = @floatFromInt(size[1]);
    const looks = [2]scene.Look{
        .{ .area = .{ .x = 0, .y = 0, .w = width / 2, .h = height }, .unit = unit, .pixel = false },
        .{ .area = .{ .x = width / 2, .y = 0, .w = width / 2, .h = height }, .unit = unit, .pixel = true },
    };
    for (looks) |look| s.draw(&canvas, look);
    var target = try gpu.Offscreen.init(device, size[0], size[1]);
    defer target.deinit();
    _ = try drawer.render(target, .{ .clear = clear, .layers = &.{.{ .world = canvas.worlds[0..canvas.len] }} });
    const pixels = try a.alloc(u8, @as(usize, size[0]) * size[1] * 4);
    defer a.free(pixels);
    try target.readRgba(pixels);
    for (looks) |look| s.check(.{ .rgba = pixels, .width = size[0] }, look) catch |failure| {
        std.debug.print("world2d-demo: {s} at {d}x{d}, {d}x: check failed\n", .{ s.name, size[0], size[1], unit });
        return failure;
    };
    if (out_dir) |dir| {
        const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}-{d}x{d}-{d}x.png", .{ dir, s.name, size[0], size[1], unit }, 0);
        defer a.free(path);
        try target.writePng(a, path);
        std.debug.print("world2d-demo: {s}\n", .{path});
    }
}
