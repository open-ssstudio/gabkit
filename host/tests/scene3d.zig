//! The 3D renderer on the GPU (lavapipe in CI): depth ordering, reversed-Z, the viewport rect, a scene inside
//! `post_world` and inside an offscreen target, a UI 3D view clipped by a scissor, a missing texture, and the 2D
//! no-cost guarantee (docs/3d.md "Renderer").
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const ui = host.ui;
const sdl = host.sdl;
const g3 = host.scene3d;
const Vec3 = g3.Vec3;
const Mat4 = g3.Mat4;
const Color = ui.draw.Color;

const testing = std.testing;
pub const size = 128;

pub fn gpuDevice() !gpu.Device {
    return gpuDeviceWith(.{});
}

pub fn gpuDeviceWith(options: gpu.Device.Options) !gpu.Device {
    sdl.SDL_SetMainReady();
    try testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    return gpu.Device.initWith(options) catch {
        sdl.SDL_Quit();
        return error.SkipZigTest;
    };
}

const grey: Color = .{ .r = 60, .g = 60, .b = 60, .a = 255 };
const blue: Color = .{ .r = 0, .g = 0, .b = 255, .a = 255 };

pub const Rig = struct {
    device: gpu.Device,
    drawer: gpu.Drawer,
    target: gpu.Offscreen,
    cube: gpu.MeshId,
    pixels: [size * size * 4]u8 = undefined,

    pub fn init(a: std.mem.Allocator) !*Rig {
        return initWith(a, .{});
    }

    pub fn initWith(a: std.mem.Allocator, options: gpu.Device.Options) !*Rig {
        var device = try gpuDeviceWith(options);
        errdefer sdl.SDL_Quit();
        errdefer device.deinit();
        const r = try a.create(Rig);
        errdefer a.destroy(r);
        r.device = device;
        r.drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 64 });
        errdefer r.drawer.deinit();
        r.target = try gpu.Offscreen.init(device, size, size);
        errdefer r.target.deinit();
        const bytes = try host.shapes.cube(a, 1, .{ .metallic = 0, .roughness = 1 }, &.{});
        defer a.free(bytes);
        r.cube = try r.drawer.loadMesh(bytes, null);
        return r;
    }

    pub fn deinit(r: *Rig, a: std.mem.Allocator) void {
        r.target.deinit();
        r.drawer.deinit();
        r.device.deinit();
        sdl.SDL_Quit();
        a.destroy(r);
    }

    pub fn render(r: *Rig, frame: gpu.Frame) !void {
        _ = try r.drawer.render(r.target, frame);
        try r.target.readRgba(&r.pixels);
    }

    /// As a game's render callback runs it, inside the compose window.
    pub fn renderComposed(r: *Rig, frame: gpu.Frame) !void {
        {
            gpu.Guard.compose_open = true;
            defer gpu.Guard.compose_open = false;
            _ = try r.drawer.render(r.target, frame);
        }
        try r.target.readRgba(&r.pixels);
    }

    pub fn px(r: *const Rig, x: usize, y: usize) [3]u8 {
        return r.pixels[(y * size + x) * 4 ..][0..3].*;
    }
};

fn camera() g3.Camera {
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 0, 6), Vec3.zero, Vec3.unit_y);
    return cam;
}

fn flat() gpu.Lighting3d {
    return .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } };
}

fn cubeAt(rig: *const Rig, x: f32, y: f32, z: f32, scale: f32, tint: [4]f32) gpu.Instance3d {
    return .{
        .mesh = rig.cube,
        .world = Mat4.fromTrs(.{ .translation = Vec3.init(x, y, z), .scale = Vec3.splat(scale) }),
        .tint = tint,
    };
}

fn red(c: [3]u8) bool {
    return c[0] > 200 and c[1] < 80 and c[2] < 80;
}

fn green(c: [3]u8) bool {
    return c[1] > 190 and c[0] < 80 and c[2] < 80;
}

fn isBlue(c: [3]u8) bool {
    return c[2] > 200 and c[0] < 80 and c[1] < 80;
}

fn isGrey(c: [3]u8) bool {
    return c[0] == grey.r and c[1] == grey.g and c[2] == grey.b;
}

test "depth orders opaque instances whatever the submission order, and reversed-Z keeps far geometry" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const near = cubeAt(rig, 0, 0, 1, 2, .{ 1, 0, 0, 1 });
    const far = cubeAt(rig, 0.4, 0, -6, 6, .{ 0, 1, 0, 1 });
    for ([2][2]gpu.Instance3d{ .{ near, far }, .{ far, near } }) |list| {
        const layers = [_]gpu.Layer{.{ .scene3d = .{ .camera = camera(), .clear = .{ .color_depth = grey }, .lighting = flat(), .instances = &list } }};
        try rig.render(.{ .layers = &layers });
        try testing.expect(red(rig.px(64, 64)));
        // Right of the near cube only the far one shows.
        try testing.expect(green(rig.px(100, 64)));
        try testing.expect(isGrey(rig.px(2, 2)));
    }
    // 90 m away of a 100 m far plane (depth about 0.01 in reversed-Z): still drawn.
    const distant = [_]gpu.Instance3d{cubeAt(rig, 0, 0, -84, 40, .{ 1, 0, 0, 1 })};
    const layers = [_]gpu.Layer{.{ .scene3d = .{ .camera = camera(), .clear = .{ .color_depth = grey }, .lighting = flat(), .instances = &distant } }};
    try rig.render(.{ .layers = &layers });
    try testing.expect(red(rig.px(64, 64)));
}

test "the viewport rect confines the scene; 2D layers draw under and over it" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{cubeAt(rig, 0, 0, 0, 8, .{ 1, 0, 0, 1 })};
    const under = [_]gpu.World{.{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = size, .h = size }, .tint = .{ .r = 0, .g = 200, .b = 0, .a = 255 } } }};
    const over = [_]gpu.World{.{ .solid = .{ .dst = .{ .x = 36, .y = 36, .w = 16, .h = 16 }, .tint = blue } }};
    const layers = [_]gpu.Layer{
        .{ .world = &under },
        .{ .scene3d = .{
            .camera = camera(),
            .viewport = .{ .x = 32, .y = 32, .width = 64, .height = 64 },
            .clear = .depth,
            .lighting = flat(),
            .instances = &list,
        } },
        .{ .world = &over },
    };
    try rig.render(.{ .layers = &layers, .clear = grey });
    try testing.expect(green(rig.px(10, 10)));
    try testing.expect(green(rig.px(120, 64)));
    try testing.expect(green(rig.px(64, 100)));
    try testing.expect(red(rig.px(80, 80)));
    try testing.expect(isBlue(rig.px(44, 44)));
}

test "a scene inside post_world draws into the world target and survives the composite" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    try rig.drawer.enablePost(.{ .quality = .high });
    const list = [_]gpu.Instance3d{cubeAt(rig, 0, 0, 0, 2, .{ 1, 0, 0, 1 })};
    const layers = [_]gpu.Layer{
        .post_world,
        .{ .scene3d = .{ .camera = camera(), .clear = .{ .color_depth = blue }, .lighting = flat(), .instances = &list } },
        .{ .post = .{} },
    };
    try rig.renderComposed(.{ .layers = &layers, .clear = grey });
    const centre = rig.px(64, 64);
    try testing.expect(centre[0] > 160 and centre[1] < 80 and centre[2] < 80);
    const corner = rig.px(3, 3);
    try testing.expect(corner[2] > 160 and corner[0] < 80);
}

test "a scene in an HDR world draws with RGBA16F pipelines built up front and creates none on a warm frame" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    // The scene pipelines exist before HDR is asked for (RGBA8), then the HDR set is built beside the sprite one.
    try rig.drawer.prepare3d();
    try testing.expect(!rig.drawer.scene.hasPipelines(sdl.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_FLOAT));
    try rig.drawer.enablePost(.{ .quality = .medium, .hdr = true });
    // The GPU may refuse RGBA16F; the test then checks the same for the RGBA8 world.
    const hdr = rig.drawer.postWorldFormat() == sdl.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_FLOAT;
    try testing.expect(rig.drawer.scene.hasPipelines(rig.drawer.postWorldFormat()));
    const list = [_]gpu.Instance3d{cubeAt(rig, 0, 0, 0, 2, .{ 1, 0, 0, 1 })};
    const layers = [_]gpu.Layer{
        .post_world,
        .{ .scene3d = .{ .camera = camera(), .clear = .{ .color_depth = blue }, .lighting = flat(), .instances = &list } },
        .{ .post = .{ .tonemap = .none } },
    };
    const counters = gpu.gpu_counters;
    try rig.renderComposed(.{ .layers = &layers, .clear = grey });
    try testing.expect(rig.drawer.hdrActive() == hdr);
    const before = counters.*;
    for (0..4) |_| try rig.renderComposed(.{ .layers = &layers, .clear = grey });
    try testing.expectEqual(@as(u64, 0), counters.violations - before.violations);
    try testing.expectEqual(before.textures_created, counters.textures_created);
    const centre = rig.px(64, 64);
    try testing.expect(centre[0] > 160 and centre[1] < 80 and centre[2] < 80);
    try testing.expect(isBlue(rig.px(3, 3)));
}

// A scene3d layer first used under HDR builds its pipelines in the other order: at the frame boundary, HDR set included.
test "a scene3d layer first used under HDR builds the RGBA16F pipelines at the frame boundary" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    try rig.drawer.enablePost(.{ .quality = .medium, .hdr = true });
    const list = [_]gpu.Instance3d{cubeAt(rig, 0, 0, 0, 2, .{ 1, 0, 0, 1 })};
    const layers = [_]gpu.Layer{
        .post_world,
        .{ .scene3d = .{ .camera = camera(), .clear = .{ .color_depth = blue }, .lighting = flat(), .instances = &list } },
        .{ .post = .{ .tonemap = .none } },
    };
    try rig.renderComposed(.{ .layers = &layers, .clear = grey });
    try testing.expect(rig.drawer.scene.hasPipelines(rig.drawer.postWorldFormat()));
    try testing.expect(rig.px(64, 64)[0] > 160);
}

test "a scene after an offscreen layer renders into that target, not the main one" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    var other = try gpu.Offscreen.init(rig.device, size, size);
    defer other.deinit();
    const list = [_]gpu.Instance3d{cubeAt(rig, 0, 0, 0, 2, .{ 1, 0, 0, 1 })};
    const layers = [_]gpu.Layer{
        .{ .offscreen = .{ .target = other, .clear = .{ .r = 0, .g = 0, .b = 0, .a = 255 } } },
        .{ .scene3d = .{ .camera = camera(), .clear = .depth, .lighting = flat(), .instances = &list } },
        .main,
    };
    try rig.render(.{ .layers = &layers, .clear = grey });
    try testing.expect(isGrey(rig.px(64, 64)));
    var read: [size * size * 4]u8 = undefined;
    try other.readRgba(&read);
    try testing.expect(red(read[(64 * size + 64) * 4 ..][0..3].*));
    try testing.expectEqual([3]u8{ 0, 0, 0 }, read[(2 * size + 2) * 4 ..][0..3].*);
}

test "a UI 3D view draws its scene as a quad that the scissor clips" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{cubeAt(rig, 0, 0, 0, 2, .{ 1, 0, 0, 1 })};
    const Ctx = struct {
        list: []const gpu.Instance3d,
        fn scene(ctx: ?*anyopaque, w: u32, h: u32) gpu.Scene3d {
            _ = w;
            _ = h;
            const self: *const @This() = @ptrCast(@alignCast(ctx.?));
            return .{ .camera = camera(), .clear = .{ .color_depth = blue }, .lighting = flat(), .instances = self.list };
        }
    };
    var ctx: Ctx = .{ .list = &list };
    try rig.drawer.setView3d(1, .{ .ctx = &ctx, .scene = Ctx.scene });
    const commands = [_]ui.draw.Command{
        .{ .scissor_push = .{ .x = 0, .y = 0, .w = 64, .h = size } },
        .{ .view3d = .{ .id = 1, .dst = .{ .x = 0, .y = 0, .w = size, .h = size } } },
        .scissor_pop,
    };
    const layers = [_]gpu.Layer{.{ .ui = .{ .commands = &commands } }};
    try rig.render(.{ .layers = &layers, .clear = grey });
    try testing.expect(isBlue(rig.px(8, 8)));
    try testing.expect(red(rig.px(50, 64)));
    try testing.expect(isGrey(rig.px(80, 64)));
    try testing.expect(isGrey(rig.px(120, 8)));
    // An unregistered view draws nothing.
    try rig.drawer.setView3d(1, null);
    try rig.render(.{ .layers = &layers, .clear = grey });
    try testing.expect(isGrey(rig.px(8, 8)));
}

test "a mesh whose texture cannot be found draws with the default texture" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const bytes = try host.shapes.cube(a, 1, .{ .metallic = 0, .roughness = 1, .textures = .{
        .{ .image = 0, .srgb = true },
        .{},
        .{ .image = 1 },
        .{},
        .{},
    } }, &.{ .{ .uri = "missing.png" }, .{ .uri = "also-missing.png" } });
    defer a.free(bytes);
    const Resolver = struct {
        fn none(_: ?*anyopaque, _: []const u8) ?gpu.Texture {
            return null;
        }
    };
    const with_resolver = try rig.drawer.loadMesh(bytes, .{ .resolve = Resolver.none });
    const without = try rig.drawer.loadMesh(bytes, null);
    for ([2]gpu.MeshId{ with_resolver, without }) |mesh| {
        const list = [_]gpu.Instance3d{.{ .mesh = mesh, .world = Mat4.scaling(Vec3.splat(2)), .tint = .{ 1, 0, 0, 1 } }};
        const layers = [_]gpu.Layer{.{ .scene3d = .{ .camera = camera(), .clear = .{ .color_depth = grey }, .lighting = flat(), .instances = &list } }};
        try rig.render(.{ .layers = &layers });
        try testing.expect(red(rig.px(64, 64)));
    }
    // Garbage is an error, not a crash.
    try testing.expectError(error.CorruptData, rig.drawer.loadMesh("not a mesh", null));
}

test "a frame without a scene3d layer builds no 3D pipeline and no depth target" {
    const a = testing.allocator;
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 16 });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const world = [_]gpu.World{.{ .solid = .{ .dst = .{ .x = 0, .y = 0, .w = 64, .h = 64 }, .tint = blue } }};
    const layers = [_]gpu.Layer{.{ .world = &world }};
    for (0..3) |_| _ = try drawer.render(target, .{ .layers = &layers, .clear = grey });
    try drawer.wait();
    try testing.expect(!drawer.scene.ready);
    for (drawer.scene.depth) |d| try testing.expect(d.texture == null);
    try testing.expectEqual(@as(u32, 0), drawer.scene3dStats().draws);
}

test "a warm 3D frame is steady-state allocation free on the GPU path" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var counter = std.testing.FailingAllocator.init(testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 16 });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const bytes = try host.shapes.cube(testing.allocator, 1, .{}, &.{});
    defer testing.allocator.free(bytes);
    const cube = try drawer.loadMesh(bytes, null);
    var list: [300]gpu.Instance3d = undefined;
    for (&list, 0..) |*inst, i| inst.* = .{ .mesh = cube, .world = Mat4.translation(Vec3.init(@as(f32, @floatFromInt(i % 20)) - 10, 0, -@as(f32, @floatFromInt(i / 20)))) };
    // A registered view in the frame too: its pass, texture and quad are part of the steady state.
    var view_ctx: ViewCtx = .{ .list = list[0..40] };
    try drawer.setView3d(1, view_ctx.view());
    const commands = [_]ui.draw.Command{.{ .view3d = .{ .id = 1, .dst = .{ .x = 0, .y = 0, .w = 48, .h = 48 } } }};
    const layers = [_]gpu.Layer{
        .{ .scene3d = .{ .camera = camera(), .clear = .{ .color_depth = grey }, .instances = &list } },
        .{ .ui = .{ .commands = &commands } },
    };
    for (0..3) |_| _ = try drawer.render(target, .{ .layers = &layers });
    try drawer.wait();
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    for (0..8) |_| _ = try drawer.render(target, .{ .layers = &layers });
    try drawer.wait();
    try testing.expectEqual(allocations, counter.allocations);
    try testing.expectEqual(resizes, counter.resize_index);
}

/// One view whose scene is a red cube on `clear`, for the view tests below.
const ViewCtx = struct {
    list: []const gpu.Instance3d,
    clear: gpu.Clear3d = .{ .color_depth = blue },
    fn scene(ctx: ?*anyopaque, w: u32, h: u32) gpu.Scene3d {
        _ = w;
        _ = h;
        const self: *const ViewCtx = @ptrCast(@alignCast(ctx.?));
        return .{ .camera = camera(), .clear = self.clear, .lighting = flat(), .instances = self.list };
    }
    fn view(self: *ViewCtx) gpu.View3d {
        return .{ .ctx = self, .scene = scene };
    }
};

test "views come and go: a dozen distinct ids over time each get a slot, none fails a frame" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{cubeAt(rig, 0, 0, 0, 2, .{ 1, 0, 0, 1 })};
    var ctx: ViewCtx = .{ .list = &list };
    // Each id is registered, drawn for a few frames and removed, the next taking the freed slot.
    for (1..13) |id| {
        const view_id: u16 = @intCast(id);
        try rig.drawer.setView3d(view_id, ctx.view());
        const commands = [_]ui.draw.Command{.{ .view3d = .{ .id = view_id, .dst = .{ .x = 0, .y = 0, .w = size, .h = size } } }};
        const layers = [_]gpu.Layer{.{ .ui = .{ .commands = &commands } }};
        for (0..3) |_| {
            try rig.render(.{ .layers = &layers, .clear = grey });
            try testing.expect(isBlue(rig.px(8, 8)));
            try testing.expect(red(rig.px(64, 64)));
        }
        try rig.drawer.setView3d(view_id, null);
    }
    // Eight at once fill the table; a ninth cannot register, and the frame still renders the eight.
    var commands: [8]ui.draw.Command = undefined;
    for (&commands, 0..) |*c, i| {
        const view_id: u16 = @intCast(100 + i);
        try rig.drawer.setView3d(view_id, ctx.view());
        c.* = .{ .view3d = .{ .id = view_id, .dst = .{ .x = 0, .y = 0, .w = 32, .h = 32 } } };
    }
    try testing.expectError(error.TooManyViews, rig.drawer.setView3d(200, ctx.view()));
    const layers = [_]gpu.Layer{.{ .ui = .{ .commands = &commands } }};
    try rig.render(.{ .layers = &layers, .clear = grey });
    try testing.expect(isBlue(rig.px(4, 4)));
}

test "a view that tweens its size keeps its texture until it outgrows it" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{cubeAt(rig, 0, 0, 0, 2, .{ 1, 0, 0, 1 })};
    var ctx: ViewCtx = .{ .list = &list };
    try rig.drawer.setView3d(1, ctx.view());
    var commands = [_]ui.draw.Command{.{ .view3d = .{ .id = 1, .dst = .{ .x = 0, .y = 0, .w = 70, .h = 70 } } }};
    const layers = [_]gpu.Layer{.{ .ui = .{ .commands = &commands } }};
    try rig.render(.{ .layers = &layers, .clear = grey });
    const creates = rig.drawer.scene.view_creates;
    try testing.expectEqual(@as(u32, 1), creates);
    // Between 65 and 128 pixels a view fits its 128 texture: a tween across them creates nothing.
    for (0..40) |i| {
        const edge: f32 = 70 + @as(f32, @floatFromInt(i)) * 1.4;
        commands[0].view3d.dst = .{ .x = 0, .y = 0, .w = edge, .h = edge };
        try rig.render(.{ .layers = &layers, .clear = grey });
        try testing.expect(isBlue(rig.px(2, 2)));
        try testing.expect(red(rig.px(@intFromFloat(edge / 2), @intFromFloat(edge / 2))));
    }
    try testing.expectEqual(creates, rig.drawer.scene.view_creates);
    // Past the texture it reallocates once.
    commands[0].view3d.dst = .{ .x = 0, .y = 0, .w = 129, .h = 129 };
    try rig.render(.{ .layers = &layers, .clear = grey });
    try testing.expectEqual(creates + 1, rig.drawer.scene.view_creates);
}

test "a viewport partly off the target draws its visible part, and an empty one draws nothing" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{cubeAt(rig, 0, 0, 0, 2, .{ 1, 0, 0, 1 })};
    var scene: gpu.Scene3d = .{ .camera = camera(), .clear = .{ .color_depth = grey }, .lighting = flat(), .instances = &list };
    scene.viewport = .{ .x = -50, .y = 0, .width = size, .height = size };
    var layers = [_]gpu.Layer{.{ .scene3d = scene }};
    try rig.render(.{ .layers = &layers });
    // The cube's centre is at x = 14; its left part is cut off by the target.
    try testing.expect(red(rig.px(14, 64)));
    try testing.expect(red(rig.px(30, 64)));
    try testing.expect(isGrey(rig.px(100, 64)));
    // Entirely off the target, or empty: nothing is drawn (and nothing breaks).
    for ([_]g3.Viewport{
        .{ .x = -300, .y = 0, .width = size, .height = size },
        .{ .x = 0, .y = 0, .width = 0, .height = size },
        .{ .x = 0, .y = 0, .width = size, .height = std.math.nan(f32) },
    }) |vp| {
        scene.viewport = vp;
        layers[0] = .{ .scene3d = scene };
        try rig.render(.{ .layers = &layers, .clear = grey });
        try testing.expect(isGrey(rig.px(64, 64)));
    }
}

/// Renders the scene of one cube in a 64 x 64 viewport at (x, y) and returns the render in `rig.pixels`.
fn renderAt(rig: *Rig, x: f32, y: f32) !void {
    const list = [_]gpu.Instance3d{cubeAt(rig, 0, 0, 0, 2, .{ 1, 0, 0, 1 })};
    var scene: gpu.Scene3d = .{ .camera = camera(), .clear = .{ .color_depth = grey }, .lighting = flat(), .instances = &list };
    scene.viewport = .{ .x = x, .y = y, .width = 64, .height = 64 };
    const layers = [_]gpu.Layer{.{ .scene3d = scene }};
    try rig.render(.{ .layers = &layers });
}

/// The 64 x 64 viewport at (x, y) hangs over the target; its visible part must equal the same part of the viewport
/// moved fully onto the target at (rx, ry), within one level.
fn expectOverhang(rig: *Rig, x: i32, y: i32, rx: i32, ry: i32) !void {
    try renderAt(rig, @floatFromInt(rx), @floatFromInt(ry));
    const reference = rig.pixels;
    try renderAt(rig, @floatFromInt(x), @floatFromInt(y));
    var reds: usize = 0;
    var checked: usize = 0;
    for (0..size) |py| for (0..size) |px_| {
        const lx = @as(i32, @intCast(px_)) - x;
        const ly = @as(i32, @intCast(py)) - y;
        if (lx < 0 or ly < 0 or lx >= 64 or ly >= 64) {
            // Outside the viewport the target keeps its clear colour.
            try testing.expect(isGrey(rig.px(px_, py)));
            continue;
        }
        const ref = reference[(@as(usize, @intCast(ry + ly)) * size + @as(usize, @intCast(rx + lx))) * 4 ..][0..3];
        const got = rig.px(px_, py);
        for (got, ref) |g, r| try testing.expect(@abs(@as(i32, g) - r) <= 1);
        checked += 1;
        if (red(got)) reds += 1;
    };
    // The comparison is not vacuous: part of the cube is in the visible region.
    try testing.expect(checked > 100 and reds > 20);
}

test "a viewport hanging over any edge draws its visible part where the whole rect would put it, with no SDL assertion" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    // Right and bottom (the edges SDL's viewport check rejects), then left, top, and corners.
    try expectOverhang(rig, 100, 20, 36, 20);
    try expectOverhang(rig, 20, 100, 20, 36);
    try expectOverhang(rig, 100, 100, 36, 36);
    try expectOverhang(rig, -30, 20, 0, 20);
    try expectOverhang(rig, 20, -30, 20, 0);
    try expectOverhang(rig, -30, -30, 0, 0);
    try expectOverhang(rig, -30, 100, 0, 36);
    try expectOverhang(rig, 100, -30, 36, 0);
    // A fractional position hangs over the edge too.
    try expectOverhang(rig, -29, 20, 0, 20);
}

test "a viewport wholly off the target to the right or bottom draws nothing" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    for ([_][2]f32{ .{ 128, 0 }, .{ 0, 128 }, .{ 300, 300 }, .{ -64, 0 }, .{ 0, -64 } }) |at| {
        try renderAt(rig, at[0], at[1]);
        for (0..size) |py| for (0..size) |px_| try testing.expect(isGrey(rig.px(px_, py)));
    }
}

test "a view that regrows past 2731 stays within 4096 a side" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const first = (try rig.drawer.scene.viewTarget(rig.device, 1, 2000, 2000)).?;
    try testing.expect(first.tw >= 2000 and first.tw <= 4096);
    // 1.5 x 2800 is 4200: the texture is capped at 4096 and still holds the view.
    const grown = (try rig.drawer.scene.viewTarget(rig.device, 1, 2800, 2800)).?;
    try testing.expectEqual(@as(u32, 4096), grown.tw);
    try testing.expectEqual(@as(u32, 4096), grown.th);
    const full = (try rig.drawer.scene.viewTarget(rig.device, 1, 4096, 4096)).?;
    try testing.expectEqual(@as(u32, 4096), full.tw);
}

test "a blended scene over a transparent clear composites into the UI premultiplied" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const bytes = try host.shapes.cube(a, 1, .{ .metallic = 0, .roughness = 1, .alpha_mode = .blend, .base_color = .{ 1, 0, 0, 0.5 } }, &.{});
    defer a.free(bytes);
    const glass = try rig.drawer.loadMesh(bytes, null);
    const list = [_]gpu.Instance3d{.{ .mesh = glass, .world = Mat4.scaling(Vec3.splat(2)) }};
    var ctx: ViewCtx = .{ .list = &list, .clear = .{ .color_depth = .{ .r = 0, .g = 0, .b = 0, .a = 0 } } };
    try rig.drawer.setView3d(1, ctx.view());
    const commands = [_]ui.draw.Command{.{ .view3d = .{ .id = 1, .dst = .{ .x = 0, .y = 0, .w = size, .h = size } } }};
    const layers = [_]gpu.Layer{.{ .ui = .{ .commands = &commands } }};
    // Over black the view's colour is what the glass added: half-transparent red, premultiplied.
    try rig.render(.{ .layers = &layers, .clear = .{ .r = 0, .g = 0, .b = 0, .a = 255 } });
    const over_black = rig.px(64, 64);
    try testing.expect(over_black[0] > 100);
    // Over grey 60 the background keeps its remaining half: the same plus 30 (straight alpha would take the colour
    // down to about half of itself).
    try rig.render(.{ .layers = &layers, .clear = grey });
    const centre = rig.px(64, 64);
    for (0..3) |k| try testing.expect(@abs(@as(i32, centre[k]) - (@as(i32, over_black[k]) + 30)) <= 3);
    try testing.expect(isGrey(rig.px(4, 4)));
}

/// A quad in the XY plane facing +Z, UV with V = 0 at the top, tangent +X with w = +1: what the baker writes for a glTF
/// quad without tangents (the bitangent `cross(N, T) * w` = +Y, toward the image's top, along -V).
fn bakedQuad(a: std.mem.Allocator) ![]u8 {
    const gk_mesh = @import("gk_mesh");
    const format = gk_mesh.format;
    var vertices: [4 * format.vertex_stride]u8 = @splat(0);
    const corners = [4][5]f32{ .{ -1, -1, 0, 0, 1 }, .{ 1, -1, 0, 1, 1 }, .{ 1, 1, 0, 1, 0 }, .{ -1, 1, 0, 0, 0 } };
    for (corners, 0..) |c, v| {
        const at = v * format.vertex_stride;
        for (c[0..3], 0..) |x, k| std.mem.writeInt(u32, vertices[at + k * 4 ..][0..4], @bitCast(x), .little);
        std.mem.writeInt(i16, vertices[at + format.vertex_normal_offset + 4 ..][0..2], 32767, .little);
        std.mem.writeInt(i16, vertices[at + format.vertex_tangent_offset ..][0..2], 32767, .little);
        std.mem.writeInt(i16, vertices[at + format.vertex_tangent_offset + 6 ..][0..2], 32767, .little);
        for (c[3..5], 0..) |x, k| std.mem.writeInt(u32, vertices[at + format.vertex_uv_offset + k * 4 ..][0..4], @bitCast(x), .little);
        vertices[at + format.vertex_color_offset ..][0..4].* = .{ 255, 255, 255, 255 };
    }
    return gk_mesh.write.build(a, .{
        .nodes = &.{.{ .mesh = 0 }},
        .meshes = &.{.{ .first_primitive = 0, .primitive_count = 1 }},
        .primitives = &.{.{ .material = 0, .flags = format.prim_has_uv, .vertices = &vertices, .indices = .{ .u16 = &.{ 0, 1, 2, 0, 2, 3 } } }},
        .materials = &.{.{ .metallic = 0, .roughness = 1, .textures = .{ .{}, .{}, .{ .image = 0 }, .{}, .{} } }},
        .images = &.{.{ .uri = "tilt.png" }},
    });
}

test "a normal map tilted toward the image top brightens when the light comes from the top" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    // Every texel's normal is (0, 0.6, 0.8) in tangent space: green up, glTF's convention.
    var texels: [4 * 4 * 4]u8 = undefined;
    for (0..16) |i| texels[i * 4 ..][0..4].* = .{ 128, 204, 230, 255 };
    const tilt = try rig.drawer.loadRgbaWithOptions(&texels, 4, 4, 16, .{});
    defer rig.drawer.releaseTexture(tilt);
    const Resolver = struct {
        fn find(ctx: ?*anyopaque, _: []const u8) ?gpu.Texture {
            const t: *const gpu.Texture = @ptrCast(@alignCast(ctx.?));
            return t.*;
        }
    };
    var tilt_copy = tilt;
    const bytes = try bakedQuad(a);
    defer a.free(bytes);
    const quad = try rig.drawer.loadMesh(bytes, .{ .ctx = &tilt_copy, .resolve = Resolver.find });
    const list = [_]gpu.Instance3d{.{ .mesh = quad }};
    var lit: [2]u8 = undefined;
    for ([2]f32{ -0.6, 0.6 }, 0..) |y, i| {
        // The direction the light travels: from the top (+Y) it points down, -Y.
        const lighting: gpu.Lighting3d = .{ .sun = .{ .direction = .{ 0, y, -0.8 } }, .ambient = .{ .flat = .{ 0, 0, 0 } } };
        const layers = [_]gpu.Layer{.{ .scene3d = .{ .camera = camera(), .clear = .{ .color_depth = .{ .r = 0, .g = 0, .b = 0, .a = 255 } }, .lighting = lighting, .instances = &list } }};
        try rig.render(.{ .layers = &layers });
        lit[i] = rig.px(64, 64)[0];
    }
    // From the top the mapped normal faces the light (n . l = 1); from the bottom it is 0.28 (0.64 for the plain quad).
    try testing.expect(lit[0] > 200);
    try testing.expect(lit[0] > lit[1] + 60);
}

test "a view under a soft mask is masked: the coverage scales all four channels, and a rounded mask cuts the corners" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{cubeAt(rig, 0, 0, 0, 2, .{ 1, 0, 0, 1 })};
    var ctx: ViewCtx = .{ .list = &list };
    try rig.drawer.setView3d(1, ctx.view());
    const commands = [_]ui.draw.Command{.{ .view3d = .{ .id = 1, .dst = .{ .x = 0, .y = 0, .w = size, .h = size }, .mask = .{ 1, 0 } } }};
    // A gradient: alpha 255, 170, 85, 0 at the texel centres 10, 30, 50 and 70 px from the mask's left edge at 8.
    var gradient: [16]u8 = undefined;
    for ([_]u8{ 255, 170, 85, 0 }, 0..) |alpha, i| gradient[i * 4 ..][0..4].* = .{ 255, 255, 255, alpha };
    const gradient_texture = try rig.drawer.loadRgba(&gradient, 4, 1, 16);
    defer rig.drawer.releaseTexture(gradient_texture);
    const textures = [_]?gpu.Texture{ null, gradient_texture };
    const entry: ui.draw.MaskEntry = .{
        .texture = 1,
        .edges = .{ .{ 8, 8, 88, 88 }, .{ 20, 20, 40, 40 } },
        .texels = .{ .{ 0, 0, 4, 4 }, .{ 0, 0, 1, 1 } },
    };
    var layers = [_]gpu.Layer{.{ .ui = .{ .commands = &commands, .mask_table = &.{entry}, .textures = &textures } }};
    try rig.render(.{ .layers = &layers, .clear = grey });
    // Full coverage shows the view's blue; a third of it is a third of blue over two thirds of the grey (all channels
    // scale: alpha alone would leave the blue at 255); none shows the grey; outside the mask's rectangle too.
    try testing.expect(isBlue(rig.px(18, 30)));
    const third = rig.px(58, 30);
    try testing.expect(@abs(@as(i32, third[0]) - 40) <= 10);
    try testing.expect(@abs(@as(i32, third[2]) - 125) <= 10);
    try testing.expect(isGrey(rig.px(78, 30)));
    try testing.expect(isGrey(rig.px(4, 30)));
    try testing.expect(isGrey(rig.px(40, 60)));

    // A rounded mask: 4 x 4 texels, the corner ones clear. The corner shows the background, the edges and the cube show.
    var rounded: [64]u8 = undefined;
    for (0..16) |i| {
        const corner = (i == 0 or i == 3 or i == 12 or i == 15);
        rounded[i * 4 ..][0..4].* = .{ 255, 255, 255, if (corner) 0 else 255 };
    }
    const rounded_texture = try rig.drawer.loadRgba(&rounded, 4, 4, 16);
    defer rig.drawer.releaseTexture(rounded_texture);
    const round_textures = [_]?gpu.Texture{ null, rounded_texture };
    const round_entry: ui.draw.MaskEntry = .{
        .texture = 1,
        .edges = .{ .{ 0, 0, size, size }, .{ 0, 0, size, size } },
        .texels = .{ .{ 0, 0, 4, 4 }, .{ 0, 0, 4, 4 } },
    };
    layers[0] = .{ .ui = .{ .commands = &commands, .mask_table = &.{round_entry}, .textures = &round_textures } };
    try rig.render(.{ .layers = &layers, .clear = grey });
    try testing.expect(isGrey(rig.px(2, 2)));
    try testing.expect(isGrey(rig.px(125, 125)));
    try testing.expect(isBlue(rig.px(64, 4)));
    try testing.expect(red(rig.px(64, 64)));
}

test "a scene in a pixel-art post_world sizes to the world pass: its viewport edge lands on the texel it names" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    // 128 px at 32 low-res rows: four layer units per texel, and a logical world of 132 (one overscan texel).
    try rig.drawer.enablePost(.{ .quality = .medium, .pixel_height = 32 });
    const list = [_]gpu.Instance3d{cubeAt(rig, 0, 0, 0, 6, .{ 1, 0, 0, 1 })};
    // The viewport covers the left 64 layer units: exactly 16 texels in the 132 x 132 world, but 16.5 when the scene thinks
    // the world is 128 wide.
    var scene: gpu.Scene3d = .{ .camera = camera(), .clear = .{ .color_depth = blue }, .lighting = flat(), .instances = &list };
    scene.viewport = .{ .x = 0, .y = 0, .width = 64, .height = 132 };
    const layers = [_]gpu.Layer{ .post_world, .{ .scene3d = scene }, .{ .post = .{ .tonemap = .none } } };
    try rig.renderComposed(.{ .layers = &layers, .clear = grey });
    try testing.expect(red(rig.px(60, 64)));
    // The texel at 64..68 is outside the viewport: the clear, not the cube.
    try testing.expect(!red(rig.px(66, 64)));
    try testing.expect(rig.px(66, 64)[2] > 160);
}

fn litCubeLevel(a: std.mem.Allocator, hdr: bool, emissive: f32, exposure_ev: f32) !struct { level: [3]u8, hdr_active: bool } {
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    try rig.drawer.enablePost(.{ .quality = .medium, .hdr = hdr });
    const bytes = try host.shapes.cube(a, 1, .{ .metallic = 0, .roughness = 1, .base_color = .{ 0.2, 0.2, 0.2, 1 }, .emissive = .{ emissive, emissive, emissive } }, &.{});
    defer a.free(bytes);
    const cube = try rig.drawer.loadMesh(bytes, null);
    const list = [_]gpu.Instance3d{.{ .mesh = cube, .world = Mat4.scaling(Vec3.splat(2)) }};
    const layers = [_]gpu.Layer{
        .post_world,
        .{ .scene3d = .{ .camera = camera(), .clear = .{ .color_depth = grey }, .lighting = flat(), .instances = &list } },
        .{ .post = .{ .tonemap = .none, .exposure_ev = exposure_ev } },
    };
    try rig.renderComposed(.{ .layers = &layers, .clear = grey });
    return .{ .level = rig.px(64, 64), .hdr_active = rig.drawer.hdrActive() };
}

test "a lit 3D surface under HDR post keeps its mid-tone brightness, and an emissive above 1 survives into the composite" {
    const a = testing.allocator;
    // The same lit cube through the RGBA8 world and the HDR world: the two encodings agree to a few levels.
    const ldr = try litCubeLevel(a, false, 0, 0);
    const high = try litCubeLevel(a, true, 0, 0);
    try testing.expect(ldr.level[0] > 90 and ldr.level[0] < 200);
    for (0..3) |k| try testing.expect(@abs(@as(i32, ldr.level[k]) - @as(i32, high.level[k])) <= 8);
    if (!high.hdr_active) return;
    // Exposure -2 scales the encoded value by a quarter: an emissive of 4 is above 1 and, unclamped, stays brighter than 1.
    const one = try litCubeLevel(a, true, 1, -2);
    const four = try litCubeLevel(a, true, 4, -2);
    try testing.expect(@as(i32, four.level[0]) > @as(i32, one.level[0]) + 30);
}

test "a view slot used this frame is not swept when its view unregisters mid-prepare" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const list = [_]gpu.Instance3d{cubeAt(rig, 0, 0, 0, 2, .{ 1, 0, 0, 1 })};
    var ctx: ViewCtx = .{ .list = &list };
    const s = &rig.drawer.scene;
    s.reset();
    for (1..9) |id| {
        try s.setView(@intCast(id), ctx.view());
        try testing.expect(try s.viewTarget(rig.device, @intCast(id), 64, 64) != null);
    }
    // View 1 drew this frame and a callback unregisters it; a ninth view arriving now finds no free slot, and view 1's
    // texture is intact for the pass already recorded.
    const texture = s.viewTexture(1).?.texture;
    try testing.expect(texture != null);
    try s.setView(1, null);
    try s.setView(9, ctx.view());
    try testing.expect(try s.viewTarget(rig.device, 9, 64, 64) == null);
    try testing.expectEqual(texture, s.viewTexture(1).?.texture);
    // The next frame boundary frees it, and the ninth view gets the slot.
    s.reset();
    try testing.expect(try s.viewTarget(rig.device, 9, 64, 64) != null);
    try testing.expect(s.viewTexture(1) == null);
}

// ---------------------------------------------------------------------------------------------------------------------
// GPU skinning and VAT crowds (docs/3d.md "GPU skinning", "VAT crowds"): the strip of `anim_fixture`, posed on the CPU, is
// the reference.

const fixture = @import("anim_fixture.zig");
const strip_color = [4]f32{ 0.9, 0.6, 0.3, 1 };

fn stripCamera() g3.Camera {
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 0, 3.5), Vec3.zero, Vec3.unit_y);
    return cam;
}

/// The strip's world: its 2 m height centred on the origin.
fn stripWorld() Mat4 {
    return Mat4.translation(Vec3.init(0, -1, 0));
}

const Shot = [size * size * 4]u8;

fn shoot(rig: *Rig, scene: gpu.Scene3d) !Shot {
    const layers = [_]gpu.Layer{.{ .scene3d = scene }};
    try rig.render(.{ .layers = &layers });
    return rig.pixels;
}

fn sceneOf(skinned: []const gpu.Instance3d, crowd: []const gpu.VatInstance3d) gpu.Scene3d {
    return .{ .camera = stripCamera(), .clear = .{ .color_depth = grey }, .instances = skinned, .vat_instances = crowd };
}

/// Pixels that differ by more than `tol` in any channel, and how many are not the background.
fn differing(a: *const Shot, b: *const Shot, tol: u8) struct { off: usize, covered: usize } {
    var off: usize = 0;
    var covered: usize = 0;
    var i: usize = 0;
    while (i < a.len) : (i += 4) {
        if (!(a[i] == grey.r and a[i + 1] == grey.g and a[i + 2] == grey.b)) covered += 1;
        for (0..3) |k| if (@abs(@as(i16, a[i + k]) - @as(i16, b[i + k])) > tol) {
            off += 1;
            break;
        };
    }
    return .{ .off = off, .covered = covered };
}

test "GPU skinning matches the CPU linear blend skin, narrow and wide, normals included" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    for ([2]bool{ false, true }) |wide| {
        const skinned_bytes = try fixture.skinnedBlob(a, wide, strip_color);
        defer a.free(skinned_bytes);
        const skinned = try rig.drawer.loadMesh(skinned_bytes, null);
        defer rig.drawer.unloadMesh(skinned);
        const pal = try fixture.palette(a, wide, 0.9, 0.4);
        defer a.free(pal);
        const reference_bytes = try fixture.staticBlob(a, fixture.pose(pal), strip_color);
        defer a.free(reference_bytes);
        const reference = try rig.drawer.loadMesh(reference_bytes, null);
        defer rig.drawer.unloadMesh(reference);
        const gpu_list = [_]gpu.Instance3d{.{ .mesh = skinned, .world = stripWorld(), .skin = pal }};
        const cpu_list = [_]gpu.Instance3d{.{ .mesh = reference, .world = stripWorld() }};
        const on_gpu = try shoot(rig, sceneOf(&gpu_list, &.{}));
        const on_cpu = try shoot(rig, sceneOf(&cpu_list, &.{}));
        const d = differing(&on_gpu, &on_cpu, 3);
        try testing.expect(d.covered > 1500);
        try testing.expect(d.off <= 12);
        // A palette that is too short, and none at all, draw the bind pose through the static pipeline: the identity pose
        // posed on the CPU is the reference.
        const rest = try fixture.palette(a, wide, 0, 0);
        defer a.free(rest);
        const bind_bytes = try fixture.staticBlob(a, fixture.pose(rest), strip_color);
        defer a.free(bind_bytes);
        const bind = try rig.drawer.loadMesh(bind_bytes, null);
        defer rig.drawer.unloadMesh(bind);
        const bind_list = [_]gpu.Instance3d{.{ .mesh = bind, .world = stripWorld() }};
        const reference_bind = try shoot(rig, sceneOf(&bind_list, &.{}));
        const short = [_]gpu.Instance3d{.{ .mesh = skinned, .world = stripWorld(), .skin = pal[0..1] }};
        const bare = [_]gpu.Instance3d{.{ .mesh = skinned, .world = stripWorld() }};
        for ([2][]const gpu.Instance3d{ &short, &bare }) |list| {
            const drawn = try shoot(rig, sceneOf(list, &.{}));
            const bd = differing(&drawn, &reference_bind, 0);
            try testing.expect(bd.covered > 1500);
            try testing.expectEqual(@as(usize, 0), bd.off);
        }
    }
}

test "VAT instances draw the baked poses, interpolated between frames and blended between clips" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const skinned_bytes = try fixture.skinnedBlob(a, false, strip_color);
    defer a.free(skinned_bytes);
    const skinned = try rig.drawer.loadMesh(skinned_bytes, null);
    const identity = g3.Mat4.identity.m;
    const poses = [_]fixture.Pose{
        fixture.pose(&.{ identity, fixture.bend(0, 0) }),
        fixture.pose(&.{ identity, fixture.bend(0.5, 0.2) }),
        fixture.pose(&.{ identity, fixture.bend(1.0, 0.4) }),
    };
    const flat_poses = [_]fixture.Pose{ poses[0], poses[0] };
    const vat_bytes = try fixture.vatBlob(a, skinned_bytes, &.{
        .{ .name = "bend", .fps = 2, .loop = false, .poses = &poses },
        .{ .name = "rest", .fps = 1, .loop = true, .poses = &flat_poses },
    });
    defer a.free(vat_bytes);
    const crowd_id = try rig.drawer.loadVat(skinned, vat_bytes);
    try testing.expectEqual(@as(u32, 2), rig.drawer.vatClipCount(crowd_id));
    // A VAT baked for another mesh file is refused.
    const other = try fixture.skinnedBlob(a, false, .{ 0.1, 0.2, 0.3, 1 });
    defer a.free(other);
    const other_mesh = try rig.drawer.loadMesh(other, null);
    try testing.expectError(error.VatMismatch, rig.drawer.loadVat(other_mesh, vat_bytes));

    const Case = struct { inst: gpu.VatInstance3d, expect: fixture.Pose };
    const cases = [_]Case{
        // Between frames 1 and 2 of the one-shot clip.
        .{ .inst = .{ .vat = crowd_id, .world = stripWorld(), .clip = 0, .time = 0.75 }, .expect = fixture.mix(poses[1], poses[2], 0.5) },
        // A one-shot clip holds its last frame.
        .{ .inst = .{ .vat = crowd_id, .world = stripWorld(), .clip = 0, .time = 9 }, .expect = poses[2] },
        // Frame 1 of the bend, 25% of the rest clip mixed in.
        .{ .inst = .{ .vat = crowd_id, .world = stripWorld(), .clip = 0, .time = 0.5, .blend_clip = 1, .blend_time = 0.3, .blend = 0.25 }, .expect = fixture.mix(poses[1], poses[0], 0.25) },
    };
    for (cases) |c| {
        const reference_bytes = try fixture.staticBlob(a, c.expect, strip_color);
        defer a.free(reference_bytes);
        const reference = try rig.drawer.loadMesh(reference_bytes, null);
        defer rig.drawer.unloadMesh(reference);
        const crowd = [_]gpu.VatInstance3d{c.inst};
        const cpu_list = [_]gpu.Instance3d{.{ .mesh = reference, .world = stripWorld() }};
        const on_gpu = try shoot(rig, sceneOf(&.{}, &crowd));
        const on_cpu = try shoot(rig, sceneOf(&cpu_list, &.{}));
        const d = differing(&on_gpu, &on_cpu, 4);
        try testing.expect(d.covered > 1500);
        try testing.expect(d.off <= 40);
    }
    // Tint reaches the crowd; an out-of-range clip skips the instance.
    const tinted = [_]gpu.VatInstance3d{ .{ .vat = crowd_id, .world = stripWorld(), .tint = .{ 0, 0, 0, 1 } }, .{ .vat = crowd_id, .clip = 7 } };
    const dark = try shoot(rig, sceneOf(&.{}, &tinted));
    const mid = dark[(size / 2 * size + size / 2) * 4 ..][0..3];
    try testing.expect(mid[0] < 40 and mid[1] < 40 and mid[2] < 40);
}

test "skinned and VAT frames are steady-state allocation free, and static frames build no animation pipeline" {
    var device = try gpuDevice();
    defer sdl.SDL_Quit();
    defer device.deinit();
    var counter = std.testing.FailingAllocator.init(testing.allocator, .{});
    var drawer = try gpu.Drawer.init(counter.allocator(), device, .{ .max_quads = 16 });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, size, size);
    defer target.deinit();
    const a = testing.allocator;
    const cube_bytes = try host.shapes.cube(a, 1, .{}, &.{});
    defer a.free(cube_bytes);
    const cube = try drawer.loadMesh(cube_bytes, null);
    const static_list = [_]gpu.Instance3d{.{ .mesh = cube }};
    const static_layers = [_]gpu.Layer{.{ .scene3d = .{ .camera = camera(), .clear = .{ .color_depth = grey }, .instances = &static_list } }};
    for (0..3) |_| _ = try drawer.render(target, .{ .layers = &static_layers });
    try drawer.wait();
    try testing.expectEqual(@as(u32, 0), drawer.scene.anim_mask);

    const skinned_bytes = try fixture.skinnedBlob(a, false, strip_color);
    defer a.free(skinned_bytes);
    const skinned = try drawer.loadMesh(skinned_bytes, null);
    const identity = g3.Mat4.identity.m;
    const poses = [_]fixture.Pose{ fixture.pose(&.{ identity, fixture.bend(0, 0) }), fixture.pose(&.{ identity, fixture.bend(0.6, 0) }) };
    const vat_bytes = try fixture.vatBlob(a, skinned_bytes, &.{.{ .name = "bend", .fps = 2, .loop = true, .poses = &poses }});
    defer a.free(vat_bytes);
    const crowd_id = try drawer.loadVat(skinned, vat_bytes);
    const pal = try fixture.palette(a, false, 0.5, 0);
    defer a.free(pal);
    var skinned_list: [20]gpu.Instance3d = undefined;
    for (&skinned_list, 0..) |*inst, i| inst.* = .{ .mesh = skinned, .world = Mat4.translation(Vec3.init(@as(f32, @floatFromInt(i)) * 0.2 - 2, -1, 0)), .skin = pal };
    var crowd: [200]gpu.VatInstance3d = undefined;
    for (&crowd, 0..) |*inst, i| inst.* = .{ .vat = crowd_id, .world = Mat4.translation(Vec3.init(@as(f32, @floatFromInt(i % 20)) * 0.2 - 2, -1, -@as(f32, @floatFromInt(i / 20)))), .time = @as(f32, @floatFromInt(i)) * 0.07 };
    const layers = [_]gpu.Layer{.{ .scene3d = sceneOf(&skinned_list, &crowd) }};
    for (0..3) |_| _ = try drawer.render(target, .{ .layers = &layers });
    try drawer.wait();
    try testing.expect(drawer.scene.anim_mask != 0);
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    for (0..8) |_| _ = try drawer.render(target, .{ .layers = &layers });
    try drawer.wait();
    try testing.expectEqual(allocations, counter.allocations);
    try testing.expectEqual(resizes, counter.resize_index);
}
