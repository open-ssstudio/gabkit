//! Animated point lights and polar shadows. --check also prices a frozen frame
//! against the same scene without occlusion. --shot captures a fixed pose.
const std = @import("std");
const host = @import("gk_host");
const sdl = host.sdl;
const gpu = host.gpu;
const common = @import("demo-common.zig");
const Shadow2d = gpu.shadow2d.Shadow2d;

pub const width = 640;
pub const height = 384;
pub const colors = [_]host.ui.draw.Color{
    rgb(255, 174, 92), rgb(93, 195, 255), rgb(255, 103, 111), rgb(117, 247, 192), rgb(211, 158, 255),
};
const origins: [colors.len][2]f32 = .{ .{ 119, 133 }, .{ 490, 98 }, .{ 515, 284 }, .{ 286, 303 }, .{ 316, 82 } };
const boxes = [_]gpu.Occluder2d.Box{
    .{ .min = .{ 198, 80 }, .max = .{ 222, 258 } },
    .{ .min = .{ 356, 150 }, .max = .{ 480, 171 } },
    .{ .min = .{ 108, 261 }, .max = .{ 154, 309 } },
    .{ .min = .{ 334, 227 }, .max = .{ 386, 276 } },
    .{ .min = .{ 522, 154 }, .max = .{ 566, 199 } },
};
const obstacles = blk: {
    var out: [boxes.len]gpu.Occluder2d = undefined;
    for (boxes, &out) |box, *o| o.* = .{ .shape = .{ .box = box } };
    break :blk out;
};

fn rgb(r: u8, g: u8, b: u8) host.ui.draw.Color {
    return .{ .r = r, .g = g, .b = b, .a = 255 };
}

fn rect(x: f32, y: f32, w: f32, h: f32, tint: host.ui.draw.Color) gpu.World {
    return .{ .solid = .{ .dst = .{ .x = x, .y = y, .w = w, .h = h }, .tint = tint } };
}

pub const Scene = struct {
    floor: [256]gpu.World = undefined,
    floor_len: usize = 0,
    markers: [3 * colors.len]gpu.World = undefined,
    points: [Shadow2d.max_lights]gpu.PointLight = undefined,
    layers: [5]gpu.Layer = undefined,
    settings: Shadow2d.Settings = .{ .occluders = &obstacles },
    contributor: [1]gpu.LightContributor = undefined,

    pub fn init() Scene {
        var scene: Scene = .{};
        scene.add(rect(0, 0, width, height, rgb(34, 45, 55)));
        scene.add(rect(16, 16, width - 32, height - 32, rgb(138, 153, 164)));
        for (0..11) |y| for (0..19) |x| {
            const variation: u8 = @intCast((x * 13 + y * 23) % 16);
            scene.add(rect(@floatFromInt(17 + x * 32), @floatFromInt(17 + y * 32), 30, 30, rgb(158 + variation, 169 + variation, 179 + variation)));
        };
        for (boxes, 0..) |b, i| {
            const x, const y = b.min;
            const w = b.max[0] - x;
            const h = b.max[1] - y;
            const wall = i < 2;
            scene.add(rect(x, y, w, h, if (wall) rgb(104, 122, 139) else rgb(151, 106, 72)));
            scene.add(rect(x + 3, y + 3, w - 6, h - 6, if (wall) rgb(191, 207, 221) else rgb(218, 173, 113)));
            scene.add(rect(x + 6, y + 6, w - 12, h - 12, if (wall) rgb(155, 171, 191) else rgb(167, 114, 76)));
            const seams: usize = if (wall) 5 else 3;
            for (1..seams) |n| {
                const k: f32 = @as(f32, @floatFromInt(n)) / @as(f32, @floatFromInt(seams));
                if (h > w) scene.add(rect(x + 6, y + h * k, w - 12, 2, rgb(105, 117, 133))) else scene.add(rect(x + w * k, y + 6, 2, h - 12, rgb(105, 93, 84)));
            }
        }
        return scene;
    }

    fn add(scene: *Scene, command: gpu.World) void {
        scene.floor[scene.floor_len] = command;
        scene.floor_len += 1;
    }

    pub fn frame(scene: *Scene, shadows: *Shadow2d, on: bool, t: f32, light_count: usize) gpu.Frame {
        for (scene.points[0..light_count], 0..) |*light, i| {
            const k = i % colors.len;
            const phase = t * (0.7 + @as(f32, @floatFromInt(k)) * 0.13) + @as(f32, @floatFromInt(i)) * 2.17;
            const x = origins[k][0] + 22 * @cos(phase);
            const y = origins[k][1] + 17 * @sin(phase);
            light.* = .{ .pos = .{ x, y }, .radius = 160 + @as(f32, @floatFromInt(k)) * 9, .color = colors[k], .intensity = if (i < colors.len) 1.6 else 0.12, .falloff = 1.45 };
            if (i < colors.len) {
                scene.markers[3 * i ..][0..3].* = .{
                    rect(x - 4, y - 3, 8, 6, rgb(34, 37, 48)),
                    rect(x - 2, y - 4, 4, 8, colors[k]),
                    rect(x - 1, y - 1, 2, 2, rgb(255, 255, 255)),
                };
            }
        }
        scene.contributor[0] = shadows.contributor(&scene.settings);
        scene.layers = .{
            .post_world,
            .{ .world = scene.floor[0..scene.floor_len] },
            .{ .lights = .{ .ambient = rgb(36, 42, 56), .point = scene.points[0..light_count], .contributors = if (on) &scene.contributor else &.{} } },
            .{ .world = &scene.markers },
            .{ .post = .{} },
        };
        return .{ .clear = rgb(13, 17, 23), .layers = &scene.layers };
    }
};

fn checkPixels(a: std.mem.Allocator, device: gpu.Device, drawer: *gpu.Drawer, shadows: *Shadow2d, with_shadows: bool) !void {
    const side = 64;
    var target = try gpu.Offscreen.init(device, side, side);
    defer target.deinit();
    try drawer.setLightConfig(.{ .quality = .medium, .scale = 1 });
    defer drawer.setLightConfig(.{ .quality = .medium }) catch unreachable;
    const wall = [_]gpu.Occluder2d{.{ .shape = .{ .box = .{ .min = .{ 25, 12 }, .max = .{ 29, 52 } } } }};
    const contributor = shadows.contributor(&.{ .occluders = &wall });
    const ambient: u8 = 24;
    var points = [_]gpu.PointLight{.{ .pos = .{ 14.5, 32.5 }, .radius = 48, .falloff = 0, .intensity = 0.5 }};
    var layers = [_]gpu.Layer{
        .post_world,
        .{ .world = &.{rect(0, 0, side, side, rgb(255, 255, 255))} },
        .{ .lights = .{ .ambient = rgb(ambient, ambient, ambient), .point = &points } },
        .{ .post = .{} },
    };
    const frame: gpu.Frame = .{ .layers = &layers };
    const pixels = try a.alloc(u8, side * side * 4);
    defer a.free(pixels);
    _ = try drawer.render(target, frame);
    try target.readRgba(pixels);
    const front_index = (32 * side + 20) * 4;
    const behind_index = (32 * side + 40) * 4;
    const front = pixels[front_index];
    const behind = pixels[behind_index];
    if (@abs(@as(i16, front) - 152) > 1 or @abs(@as(i16, behind) - 152) > 1) return error.BareLightPixels;
    if (!with_shadows) {
        std.debug.print("lighting-demo check: 2 pixel assertions passed (front={d}, behind={d})\n", .{ front, behind });
        return;
    }
    try drawer.prepareLightContributor(contributor, Shadow2d.hint);
    layers[2].lights.contributors = &.{contributor};
    const stats = try drawer.render(target, frame);
    if (stats.light_contributors_skipped != 0) return error.ShadowsSkipped;
    try target.readRgba(pixels);
    const shaded_front = pixels[front_index];
    const shaded_behind = pixels[behind_index];
    if (@abs(@as(i16, front) - shaded_front) > 1) return error.FrontLightChanged;
    if (@as(u16, shaded_behind) + 100 > behind) return error.ShadowTooBright;

    points[0].pos = .{ 40.5, 32.5 };
    _ = try drawer.render(target, frame);
    try target.readRgba(pixels);
    if (pixels[(32 * side + 34) * 4] < 140) return error.SeamFrontLight;
    for (31..34) |y| {
        if (@abs(@as(i16, pixels[(y * side + 20) * 4]) - ambient) > 1) return error.SeamLeak;
    }

    points[0].pos = .{ 27, 32 };
    _ = try drawer.render(target, frame);
    try target.readRgba(pixels);
    var leaks: usize = 0;
    for (0..side) |y| for (0..side) |x| {
        if (x >= 25 and x < 29 and y >= 12 and y < 52) continue;
        if (@abs(@as(i16, pixels[(y * side + x) * 4]) - ambient) > 1) leaks += 1;
    };
    if (leaks != 0 or pixels[(32 * side + 27) * 4] < 140) return error.ClosedBoxLeak;
    std.debug.print("lighting-demo --shadows check passed: front {d}->{d}, behind {d}->{d}, closed-box leak pixels {d}, negative-X seam dark on both sides\n", .{ front, shaded_front, behind, shaded_behind, leaks });
}

fn measure(drawer: *gpu.Drawer, target: gpu.Offscreen, scene: *Scene, shadows: *Shadow2d, light_count: usize, allocations: *const std.testing.FailingAllocator) !void {
    const draws = [_]bool{ false, true };
    for (draws) |on| {
        for (0..6) |_| _ = try drawer.render(target, scene.frame(shadows, on, 2.25, light_count));
        try drawer.wait();
    }
    const before = allocations.allocated_bytes;
    var samples: [2][31]u64 = undefined;
    var stats: [2]gpu.Stats = undefined;
    for (0..samples[0].len) |i| {
        for (0..2) |j| {
            const k = (i + j) % 2;
            const start = sdl.SDL_GetTicksNS();
            stats[k] = try drawer.render(target, scene.frame(shadows, draws[k], 2.25, light_count));
            try drawer.wait();
            samples[k][i] = sdl.SDL_GetTicksNS() - start;
        }
        if (stats[0].draws != stats[1].draws or stats[0].passes != stats[1].passes or
            stats[1].light_contributors_skipped != 0 or stats[1].uploads != stats[0].uploads or
            stats[1].upload_bytes != stats[0].upload_bytes) return error.ShadowBudget;
    }
    const bytes = allocations.allocated_bytes - before;
    if (bytes != 0) return error.ShadowBudget;
    for (&samples) |*n| std.mem.sort(u64, n, {}, std.sort.asc(u64));
    const bare: f64 = @as(f64, @floatFromInt(samples[0][15])) / 1e6;
    const shaded: f64 = @as(f64, @floatFromInt(samples[1][15])) / 1e6;
    std.debug.print("{d} points, {d} draws, {d} render passes, {d} extra uploads ({d} B/frame), {d} B atlas, {d} B allocations; median fenced ms/frame {d:.3} bare, {d:.3} shadows, delta {d:.3}\n", .{
        light_count,          stats[1].draws, stats[1].passes, stats[1].uploads - stats[0].uploads, stats[1].upload_bytes - stats[0].upload_bytes,
        Shadow2d.atlas_bytes, bytes,          bare,            shaded,                              shaded - bare,
    });
}

/// The headless run (`--check` when `shot` is null, else `--shot`); the iOS metal check calls it too.
pub fn offscreen(init: common.Env, with_shadows: bool, shot: ?[:0]const u8) !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    defer sdl.SDL_QuitSubSystem(sdl.SDL_INIT_VIDEO);
    var device = try gpu.Device.init();
    defer device.deinit();
    std.debug.print("GPU: {s}\n", .{device.name()});
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 512 });
    defer drawer.deinit();
    var shadows: Shadow2d = .{};
    defer shadows.deinit(device);
    defer drawer.releaseLightContributor(&shadows);
    try drawer.enableLighting(.{ .quality = .medium });
    if (shot == null) {
        try checkPixels(init.gpa, device, &drawer, &shadows, with_shadows);
        if (!with_shadows) return;
    }

    var scene = Scene.init();
    var target = try gpu.Offscreen.init(device, width, height);
    defer target.deinit();
    if (with_shadows) try drawer.prepareLightContributor(shadows.contributor(&scene.settings), Shadow2d.hint);
    if (shot) |path| {
        const stats = try drawer.render(target, scene.frame(&shadows, with_shadows, 2.25, colors.len));
        if (stats.light_contributors_skipped != 0) return error.ShadowsSkipped;
        try common.ensureParent(init.io, path);
        try target.writePng(init.gpa, path);
        std.debug.print("Wrote {s}\n", .{path});
    } else {
        try measure(&drawer, target, &scene, &shadows, colors.len, &counter);
        try measure(&drawer, target, &scene, &shadows, Shadow2d.max_lights, &counter);
    }
}

var window_allocator: std.mem.Allocator = undefined;
var window_shadows = false;

const Window = struct {
    pub const config: host.app.Config = .{ .title = "GabKit 2D lighting", .width = width, .height = height };
    drawer: gpu.Drawer = undefined,
    shadows: Shadow2d = .{},
    scene: Scene = undefined,
    elapsed: f32 = 0,

    pub fn init(w: *Window, ctx: *host.app.Context, _: [][*c]u8) !void {
        w.drawer = try gpu.Drawer.init(window_allocator, ctx.device, .{ .max_quads = 512 });
        errdefer w.drawer.deinit();
        errdefer w.shadows.deinit(ctx.device);
        w.scene = Scene.init();
        try w.drawer.enableLighting(.{ .quality = .medium });
        if (window_shadows) try w.drawer.prepareLightContributor(w.shadows.contributor(&w.scene.settings), Shadow2d.hint);
    }

    pub fn event(_: *Window, ctx: *host.app.Context, e: host.app.Event) !void {
        switch (e) {
            .back => ctx.stop = true,
            .sdl => |ev| if (ev.type == sdl.SDL_EVENT_KEY_DOWN and ev.key.key == sdl.SDLK_ESCAPE) {
                ctx.stop = true;
            },
            else => {},
        }
    }

    pub fn tick(w: *Window, _: *host.app.Context, dt: f32) !void {
        w.elapsed += dt;
    }

    pub fn frame(w: *Window, ctx: *host.app.Context, _: f32) !void {
        _ = w.drawer.present(ctx.window, w.scene.frame(&w.shadows, window_shadows, w.elapsed, colors.len)) catch |err| {
            if (err == error.SwapchainUnavailable) return;
            return err;
        };
    }

    pub fn quit(w: *Window, ctx: *host.app.Context) void {
        w.drawer.releaseLightContributor(&w.shadows);
        w.shadows.deinit(ctx.device);
        w.drawer.deinit();
    }
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    var check = false;
    var shot: ?[:0]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--shadows")) {
            window_shadows = true;
        } else if (std.mem.eql(u8, arg, "--check")) {
            check = true;
        } else if (std.mem.eql(u8, arg, "--shot") and i + 1 < args.len) {
            i += 1;
            shot = args[i];
        } else {
            std.debug.print("usage: zig build lighting-demo -- [--shadows] [--check | --shot file.png]\n", .{});
            return error.InvalidArguments;
        }
    }
    if (check or shot != null) return offscreen(.from(init), window_shadows, shot);
    window_allocator = init.gpa;
    const argv = try a.allocSentinel([*c]u8, args.len, null);
    for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    if (host.app.Callbacks(Window).run(@intCast(argv.len), argv.ptr) != 0) return error.WindowFailed;
}
