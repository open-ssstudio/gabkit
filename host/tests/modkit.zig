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
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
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
/// the effects, and writes it as the payload; `ensure` counts its calls and keeps the formats it was given.
pub const Probe = struct {
    accepted: [16]u32 = undefined,
    accepted_n: usize = 0,
    ensured: u32 = 0,
    formats: [hp.slot_count]sdl.SDL_GPUTextureFormat = @splat(sdl.SDL_GPU_TEXTUREFORMAT_INVALID),

    pub const Settings = struct {
        id: u32 = 0,
        /// False: `accept` declines (an intensity of 0).
        shows: bool = true,
    };

    pub fn accept(self: *Probe, s: *const Settings, p: *const hp.AcceptParams, out: hp.PayloadWriter) hp.AcceptError!bool {
        _ = p;
        if (self.accepted_n < self.accepted.len) {
            self.accepted[self.accepted_n] = s.id;
            self.accepted_n += 1;
        }
        if (!s.shows) return false;
        try out.put(s.id);
        return true;
    }

    pub fn ensure(self: *Probe, p: *const hp.EnsureParams) hp.Error!void {
        self.formats = p.formats;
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

fn Fullscreen(comptime shader: anytype) type {
    return struct {
        const Self = @This();
        pipes: hp.FullscreenPipes = .{},

        pub const Settings = struct {};

        pub fn accept(self: *Self, s: *const Settings, p: *const hp.AcceptParams, out: hp.PayloadWriter) hp.AcceptError!bool {
            _ = self;
            _ = s;
            _ = p;
            try out.put(@as(u32, 0));
            return true;
        }

        pub fn ensure(self: *Self, p: *const hp.EnsureParams) hp.Error!void {
            try self.pipes.ensure(p, shader, 1, 0, &.{ hp.slot_rgba8, hp.slot_hdr });
        }

        pub fn draw(self: *Self, payload: []align(16) const u8, p: *const hp.PassParams) bool {
            _ = payload;
            return hp.drawFullscreen(p, &self.pipes, &.{});
        }

        pub fn effect(self: *Self, stage: hp.Stage, order: i16) hp.PostEffect {
            const settings: *const Settings = &.{};
            return hp.effect(Self, self, settings, stage, order);
        }

        /// The same effect on the frame stage (`Frame.frame_effects`).
        pub fn frameEffect(self: *Self, order: i16) hp.FrameEffect {
            const settings: *const Settings = &.{};
            return hp.frameEffect(Self, self, settings, order);
        }

        pub fn deinit(self: *Self, device: hp.Device) void {
            self.pipes.deinit(device);
        }
    };
}

/// A post effect that copies its input to its target unchanged (`post-copy.frag`: a pixel-exact `texelFetch`, one sampler, no uniform): a
/// frame with copies in any stage must read back byte for byte as the frame without them.
pub const Copy = Fullscreen(host.shaders.post_copy);

/// A post effect that rotates the colour channels, rgb to gbr with alpha kept (`post-rotate.frag`): exact in RGBA8 and RGBA16F, so it changes
/// the picture, and three of them in a chain give it back. A copy cannot tell a dropped ping-pong result from a kept one; this can.
pub const Rotate = Fullscreen(host.shaders.post_rotate);
