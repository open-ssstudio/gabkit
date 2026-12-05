//! The GPU state of the frame stage (docs/host.md "Frame transitions"): the frame target the layers draw into while `Frame.frame_effects` or a
//! snapshot capture needs it, its partner for chains, the copy pipelines, and the game-owned frame snapshots. The drawer drives it; nothing here
//! records a frame by itself. Textures and pipelines are created at a frame boundary only (`ensure`, `prepareSnapshot`), never while recording.
const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const dev = @import("device.zig");
const hook = @import("hook.zig");
const hookpost = @import("hookpost.zig");

/// A snapshot slot: an RGBA8 UNORM texture the game made (`prepareSnapshot`) at a size, whether a capture is queued, and whether it holds a frame.
/// The capture is exact for an RGBA8 or BGRA8 UNORM drawable (the default). A game that sets an sRGB or 10-bit swapchain itself gets a copy
/// through that format (an sRGB frame target is sampled decoded to linear, a 10-bit one is quantized to 8 bits) into the UNORM texture: not the
/// pixels the screen showed, and the loss is visible in dark gradients. Snapshots in other formats are not built.
pub const Snapshot = struct {
    texture: ?*sdl.SDL_GPUTexture = null,
    width: u32 = 0,
    height: u32 = 0,
    /// `captureFrame` asked: the next frame's end writes it.
    pending: bool = false,
    /// A capture has written it since it was made.
    ready: bool = false,
};

pub const State = struct {
    /// The frame target (the layers' picture) and its partner (the chain's second texture, made when a frame chains two effects). Both are in
    /// the primary target's format at its size.
    a: ?*sdl.SDL_GPUTexture = null,
    b: ?*sdl.SDL_GPUTexture = null,
    width: u32 = 0,
    height: u32 = 0,
    format: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_INVALID,
    /// The `Drawer.frame_serial` of the last frame that used the stage, per output kind (0: an `Offscreen`'s `render`, 1: a window's `present`; 0
    /// is never). The targets go when a frame that does not use the stage finds no other kind that used it on the frame before.
    last_used: [2]u64 = .{ 0, 0 },
    /// `ensureCopy` has run (the drawer rebuilds the copy pipelines for a new swapchain format from then on).
    copy_ready: bool = false,
    /// Targets made, for tests (the stage allocates nothing in a steady state).
    created: u32 = 0,
    /// The renderer's own copy (`post-copy.frag`: a pixel-exact `texelFetch`) in the RGBA8 and swapchain slots: the snapshot capture, and the
    /// last hop when no effect wrote the drawable.
    copy: hookpost.FullscreenPipes = .{},
    snaps: [hookpost.snapshot_slots]Snapshot = @splat(.{}),

    /// Builds the copy pipelines for the slots whose format changed. Frame boundary only.
    pub fn ensureCopy(state: *State, device: dev.Device, formats: [hook.slot_count]sdl.SDL_GPUTextureFormat) !void {
        state.copy_ready = true;
        try state.copy.ensure(&.{ .device = device, .formats = formats }, host.builtinShader("post_copy"), 1, 0, &.{ hook.slot_rgba8, hook.slot_swapchain });
    }

    /// Makes the targets for a `width` x `height` frame in `format` (`want_b`: also the partner), after remaking them when the size or format
    /// changed. Frame boundary only.
    pub fn ensure(state: *State, device: dev.Device, width: u32, height: u32, format: sdl.SDL_GPUTextureFormat, want_b: bool) !void {
        if (state.a != null and (state.width != width or state.height != height or state.format != format)) state.release(device);
        const usage = sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER;
        if (state.a == null) {
            state.a = try device.image(width, height, 1, format, usage, false);
            state.created += 1;
            state.width = width;
            state.height = height;
            state.format = format;
        }
        if (want_b and state.b == null) {
            state.b = try device.image(width, height, 1, format, usage, false);
            state.created += 1;
        }
    }

    /// Releases the frame targets (the snapshots are the game's, and stay).
    pub fn release(state: *State, device: dev.Device) void {
        if (state.a) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
        if (state.b) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
        state.a = null;
        state.b = null;
        state.width = 0;
        state.height = 0;
        state.format = sdl.SDL_GPU_TEXTUREFORMAT_INVALID;
    }

    /// GPU memory of the frame targets (not the snapshots).
    pub fn bytes(state: *const State) u64 {
        var total: u64 = 0;
        if (state.a != null) total += dev.textureBytes(state.width, state.height, 1, 1, state.format);
        if (state.b != null) total += dev.textureBytes(state.width, state.height, 1, 1, state.format);
        return total;
    }

    /// Makes the slot's snapshot texture (RGBA8 UNORM, `width` x `height`), replacing a texture it held (its capture is gone: `ready` false).
    pub fn makeSnapshot(state: *State, device: dev.Device, slot: usize, width: u32, height: u32) !void {
        const usage = sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER;
        const texture = try device.image(width, height, 1, dev.rgba, usage, false);
        state.releaseSnapshot(device, slot);
        state.snaps[slot] = .{ .texture = texture, .width = width, .height = height };
    }

    pub fn releaseSnapshot(state: *State, device: dev.Device, slot: usize) void {
        if (state.snaps[slot].texture) |t| sdl.SDL_ReleaseGPUTexture(device.handle, t);
        state.snaps[slot] = .{};
    }

    /// Everything the state holds: the targets, the pipelines and the snapshots.
    pub fn deinit(state: *State, device: dev.Device) void {
        state.release(device);
        state.copy.deinit(device);
        for (0..state.snaps.len) |i| state.releaseSnapshot(device, i);
    }
};

/// One pass copying `src` to `dst` pixel for pixel with the copy pipeline of `slot` (the format `dst` is in); false when there is none or SDL
/// refuses the pass. Writes every pixel of `dst`.
pub fn copyPass(cmd: *sdl.SDL_GPUCommandBuffer, copy: *const hookpost.FullscreenPipes, slot: usize, src: *sdl.SDL_GPUTexture, dst: *sdl.SDL_GPUTexture, sampler: *sdl.SDL_GPUSampler) bool {
    const pipe = copy.pipeline(slot) orelse return false;
    const info: sdl.SDL_GPUColorTargetInfo = .{ .texture = dst, .load_op = sdl.SDL_GPU_LOADOP_DONT_CARE, .store_op = sdl.SDL_GPU_STOREOP_STORE };
    const pass = sdl.SDL_BeginGPURenderPass(cmd, &info, 1, null) orelse return false;
    defer sdl.SDL_EndGPURenderPass(pass);
    sdl.SDL_BindGPUGraphicsPipeline(pass, pipe);
    sdl.SDL_BindGPUFragmentSamplers(pass, 0, &.{ .texture = src, .sampler = sampler }, 1);
    sdl.SDL_DrawGPUPrimitives(pass, 3, 1, 0, 0);
    return true;
}
