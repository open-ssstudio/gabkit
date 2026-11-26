//! A small kit for tests of renderer hooks written by modules (`gpu.hookpost`, later the 3D hooks): an offscreen device, a frame inside the
//! compose window, and `Probe`, a CPU-only module that records what the renderer asked of it. Reuse it; add to it when a hook needs more.
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const sdl = host.sdl;
const hp = gpu.hookpost;

/// An offscreen GPU device (a skipped test when the machine has none); pair with `sdl.SDL_Quit()` and `device.deinit()`.
pub fn gpuDevice() !gpu.Device {
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, "offscreen", sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    return gpu.Device.init() catch {
        sdl.SDL_Quit();
        return error.SkipZigTest;
    };
}

/// One frame inside the compose window, as a game's `render` callback runs it.
pub fn composed(drawer: *gpu.Drawer, target: gpu.Offscreen, frame: gpu.Frame) !gpu.Stats {
    gpu.Guard.compose_open = true;
    defer gpu.Guard.compose_open = false;
    return drawer.render(target, frame);
}

/// A post effect that draws nothing and records its calls: `accept` appends `Settings.id` to `accepted` in the order the renderer offered
/// the effects, and writes it as the payload. `value` is checked for finiteness the way a real effect sanitizes its settings.
pub const Probe = struct {
    accepted: [16]u32 = undefined,
    accepted_n: usize = 0,
    ensured: u32 = 0,

    pub const Settings = struct {
        id: u32 = 0,
        value: f32 = 1,
        /// False: `accept` declines (an intensity of 0).
        shows: bool = true,
    };

    pub fn accept(self: *Probe, s: *const Settings, p: *const hp.AcceptParams, out: hp.PayloadWriter) anyerror!bool {
        _ = p;
        if (self.accepted_n < self.accepted.len) {
            self.accepted[self.accepted_n] = s.id;
            self.accepted_n += 1;
        }
        if (!s.shows) return false;
        try out.put(s.id);
        return true;
    }

    pub fn ensure(self: *Probe, p: *const hp.EnsureParams) anyerror!void {
        _ = p;
        self.ensured += 1;
    }

    pub fn draw(self: *Probe, payload: []align(16) const u8, p: *const hp.PassParams) bool {
        _ = self;
        _ = payload;
        _ = p;
        return false;
    }

    pub fn effect(self: *Probe, settings: *const Settings, stage: hp.Stage, order: i16) hp.PostEffect {
        return hp.effect(Probe, self, settings, stage, order);
    }

    pub fn reset(self: *Probe) void {
        self.accepted_n = 0;
    }

    pub fn ids(self: *const Probe) []const u32 {
        return self.accepted[0..self.accepted_n];
    }
};
