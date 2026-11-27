//! The test rig of the environment module's GPU tests: a device, a drawer, an offscreen target and a cube (as the host's own 3D tests build one).
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const sdl = host.sdl;
const env = @import("../../src/env3d/ground_fog.zig");
const rain_env = @import("../../src/env3d/rain.zig");
const testing = std.testing;
pub const size = 128;

/// The effect object the test scenes list (`Rig.fx`, or a test's own).
pub var active: *env.GroundFogEffect = undefined;

pub fn gpuDevice() !gpu.Device {
    sdl.SDL_SetMainReady();
    try testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    return gpu.Device.init() catch {
        sdl.SDL_Quit();
        return error.SkipZigTest;
    };
}

pub const Rig = struct {
    device: gpu.Device,
    drawer: gpu.Drawer,
    target: gpu.Offscreen,
    cube: gpu.MeshId,
    fx: env.GroundFogEffect,
    rain: rain_env.RainEffect,
    pixels: [size * size * 4]u8 = undefined,

    pub fn init(a: std.mem.Allocator) !*Rig {
        var device = try gpuDevice();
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
        r.fx = env.GroundFogEffect.init(a);
        r.rain = rain_env.RainEffect.init();
        active = &r.fx;
        return r;
    }

    pub fn deinit(r: *Rig, a: std.mem.Allocator) void {
        r.drawer.wait() catch {};
        r.fx.deinit();
        r.rain.deinit();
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
