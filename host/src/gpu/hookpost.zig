//! The post-processing hook (docs/host.md "Post-processing hooks"): code outside the host (a game, or a module like `gk_env3d`) adds
//! fullscreen passes to the post chain without the renderer importing it. A frame's `PostParams.effects` lists `PostEffect`s; for each the
//! renderer calls `accept` while composing (CPU only), and `draw` while encoding, between the passes of its `Stage`, with the chain's
//! current texture to read and a target of the renderer's to write. `ensure` (called from `Drawer.preparePostEffect`) builds the
//! pipelines; nothing is created while a frame is composed or encoded. A frame with an empty list pays nothing.
//!
//! The composite stays one fused pass (tonemap, grade, vignette, dither, grain); effects run around it, not inside it.
const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const dev = @import("device.zig");
const hook = @import("hook.zig");
const pipeline = @import("pipeline.zig");

pub const Device = dev.Device;
/// The compose-window guard and the frame-boundary marker (`Boundary.enter`) an effect's GPU creation runs inside.
pub const Guard = dev.Guard;
pub const Boundary = dev.Boundary;
pub const rgba = dev.rgba;
/// The format of the HDR world target (RGBA16F).
pub const hdr_format: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_FLOAT;
/// A shader of the pair `{ spirv, msl }` the host embeds for each backend.
pub const shader = pipeline.shader;
pub const typeTag = hook.typeTag;
pub const PayloadWriter = hook.PayloadWriter;
pub const payloadAs = hook.payloadAs;
pub const EnsureParams = hook.EnsureParams;
pub const EnsureFn = hook.EnsureFn;
pub const slot_rgba8 = hook.slot_rgba8;
pub const slot_swapchain = hook.slot_swapchain;
pub const slot_hdr = hook.slot_hdr;
pub const slot_count = hook.slot_count;
pub const vtableOf = hook.vtableOf;
pub const clampFinite = hook.clampFinite;

/// Where in the chain an effect runs. The chain, in order: the world pass, depth of field, **`hdr_scene`**, the bloom levels,
/// **`hdr_pre_composite`**, the composite (one pass into the RGBA8 look target when an effect follows it, else straight into the primary
/// target), **`ldr`**, the pixel-art upscale (or, with a `final` effect, the upscale or copy to the drawable's size), **`final`**.
pub const Stage = enum(u8) {
    /// On the world colour after the world pass and depth of field, before the bloom, so the bloom sees its output. In the world target's
    /// format (RGBA16F with HDR, else RGBA8) and size. Not seen by the 2D lights' multiply (that is inside the world pass).
    hdr_scene,
    /// After the bloom, before the composite: the bloom does not see it, the composite does. Same format and size as `hdr_scene`.
    hdr_pre_composite,
    /// After the composite, on the tonemapped RGBA8 picture at the world target's size (the low-res picture in pixel-art mode), before
    /// the pixel-art resolve and upscale.
    ldr,
    /// The post bracket's final world image: RGBA8 at the drawable's size, after the pixel-art upscale, below any UI layer drawn after the
    /// bracket (that UI is not seen by it). Outside pixel-art mode it shares the `ldr` targets (they are at the drawable's size already);
    /// in pixel-art mode a scaling pass runs first. A frame-level stage after the last layer is planned (X7), not built.
    final,

    /// The effect reads and writes the world target's format (RGBA16F or RGBA8), not RGBA8.
    pub fn onWorld(stage: Stage) bool {
        return stage == .hdr_scene or stage == .hdr_pre_composite;
    }
};

/// What `accept` is told: all CPU, valid for the call only. `size` is the size of the textures the stage reads and writes: the world target's
/// for the `hdr_*` stages, the look target's for `ldr` (the drawable's, except in pixel-art mode where it is the low-res world's), the
/// drawable's for `final`.
pub const AcceptParams = struct {
    stage: Stage,
    size: [2]u32,
    /// Their format and its format slot (`EnsureParams.formats`): RGBA16F in the HDR slot for an HDR world, else RGBA8. `PassParams.format`
    /// and `format_slot` are what `draw` is given and are authoritative: they follow the targets actually used.
    format: sdl.SDL_GPUTextureFormat,
    format_slot: usize,
    /// The world target is RGBA16F.
    hdr: bool,
    /// Pixel-art mode runs: the world target is low-res.
    pixel_art: bool,
    /// The drawable's size, and which post bracket of the frame this is (0 for the first).
    drawable: [2]u32,
    index: u32,
};

/// What `draw` is given. `draw` records its own render pass(es) on `cmd` (`begin` opens one on `target`), reading `input`, and creates no GPU
/// object. It returns true when it drew into `target`; false (a missing pipeline, an unprepared effect) leaves the chain as it was and
/// is counted in `Stats.post_effects_skipped`. A frame encoded more than once (`Drawer.warm`) calls it again with the same payload.
pub const PassParams = struct {
    cmd: *sdl.SDL_GPUCommandBuffer,
    /// The frame in flight's slot (`Drawer`'s ring), not to be mixed up with `format_slot`.
    frame_slot: usize,
    stage: Stage,
    /// The chain's current picture, sampleable, in `format`; never the same texture as `target`.
    input: *sdl.SDL_GPUTexture,
    /// The texture to write (a colour target of the renderer's, `size` big, in `format`). What it held is dead: write every pixel.
    target: *sdl.SDL_GPUTexture,
    format: sdl.SDL_GPUTextureFormat,
    format_slot: usize,
    size: [2]u32,
    /// A linear and a nearest sampler, both clamped to the edge.
    linear: *sdl.SDL_GPUSampler,
    nearest: *sdl.SDL_GPUSampler,
};

pub const VTable = struct {
    /// A debug-only check compares `tag` with `PostEffect.tag` (`typeTag` of the settings type) before `accept`.
    tag: usize,
    /// While composing (CPU only; no GPU object may be created): the stage's numbers in, the effect's record written with
    /// `PayloadWriter.put`. Returns true to draw, false when the settings cannot show (an intensity of 0). `settings` is the pointer of
    /// `PostEffect.settings`, valid for this call only. The record is plain data: no pointers or handles (the digest hashes its bytes, and
    /// it is copied around), so the same inputs give the same digest.
    accept: *const fn (owner: *anyopaque, settings: *const anyopaque, p: *const AcceptParams, out: PayloadWriter) anyerror!bool,
    /// From `Drawer.preparePostEffect`, once per owner: create the GPU objects for `EnsureParams.formats`. Runs inside `Boundary`.
    ensure: EnsureFn,
    /// While encoding, outside any pass, with the record `accept` wrote.
    draw: *const fn (owner: *anyopaque, payload: []align(16) const u8, p: *const PassParams) bool,
};

/// One effect of a frame (`PostParams.effects`): the module's owner object (pipelines, counters; one per module and effect type, shared
/// by every bracket that uses it), the settings for this frame and the vtable. Effects run by `stage`, then `order` (lower first), then list
/// position.
pub const PostEffect = struct {
    owner: *anyopaque,
    settings: *const anyopaque,
    /// `typeTag(T)` of the type `settings` points to; the renderer asserts it equals the vtable's (safe builds only).
    tag: usize,
    vtable: *const VTable,
    stage: Stage,
    order: i16 = 0,
};

/// A `PostEffect` of module type `M` (see `vtableOf`: `M.Settings`, `accept`, `ensure`, `draw`).
pub fn effect(comptime M: type, owner: *M, settings: *const M.Settings, stage: Stage, order: i16) PostEffect {
    return .{
        .owner = owner,
        .settings = settings,
        .tag = typeTag(M.Settings),
        .vtable = vtableOf(VTable, M),
        .stage = stage,
        .order = order,
    };
}

/// Opens a render pass on `p.target` (nothing loaded, the result stored) for a fullscreen draw; null when SDL refuses. End it with
/// `SDL_EndGPURenderPass`. The viewport is the whole target.
pub fn begin(p: *const PassParams) ?*sdl.SDL_GPURenderPass {
    return sdl.SDL_BeginGPURenderPass(p.cmd, &.{
        .texture = p.target,
        .load_op = sdl.SDL_GPU_LOADOP_DONT_CARE,
        .store_op = sdl.SDL_GPU_STOREOP_STORE,
    }, 1, null);
}

/// The fullscreen vertex shader (post.vert: one triangle from the vertex index, `uv` 0 to 1 from the top left; no input, no uniform).
/// The caller releases it after building its pipelines.
pub fn fullscreenVertex(device: Device) !*sdl.SDL_GPUShader {
    return shader(device, host.shaders.post_vertex, sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 0, 0);
}

/// A pipeline drawing the fullscreen triangle with fragment shader `fs` into `format`, no blend and no depth: what `draw` binds after
/// `begin`. Frame boundary only (`Guard.pipelineCreation`).
pub fn fullscreenPipeline(device: Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, format: sdl.SDL_GPUTextureFormat) !*sdl.SDL_GPUGraphicsPipeline {
    Guard.pipelineCreation();
    const color = [_]sdl.SDL_GPUColorTargetDescription{.{ .format = format }};
    return sdl.SDL_CreateGPUGraphicsPipeline(device.handle, &.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .primitive_type = sdl.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST,
        .rasterizer_state = .{ .cull_mode = sdl.SDL_GPU_CULLMODE_NONE, .enable_depth_clip = true },
        .target_info = .{ .color_target_descriptions = &color, .num_color_targets = color.len },
    }) orelse error.PipelineCreation;
}

/// The pipelines of a fullscreen effect, one per format slot (`EnsureParams.formats`): what a one-shader effect keeps as its state. `ensure`
/// builds the slots in `wanted` whose format is known and changed (the vertex shader is built and released inside), `pipeline(slot)` is the
/// one `draw` binds, null when that slot was never built (`draw` then returns false and the frame counts a skip). The fragment shader is
/// described by its pair of files and its sampler and uniform counts; `drawFullscreen` binds one sampler (the input) and at most one uniform.
pub const FullscreenPipes = struct {
    pipes: [hook.slot_count]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
    built: [hook.slot_count]sdl.SDL_GPUTextureFormat = @splat(sdl.SDL_GPU_TEXTUREFORMAT_INVALID),
    samplers: u32 = 0,
    uniforms: u32 = 0,

    pub fn ensure(self: *FullscreenPipes, p: *const hook.EnsureParams, fragment: [2][]const u8, samplers: u32, uniforms: u32, wanted: []const usize) !void {
        self.samplers = samplers;
        self.uniforms = uniforms;
        var vs: ?*sdl.SDL_GPUShader = null;
        var fs: ?*sdl.SDL_GPUShader = null;
        defer {
            if (vs) |s| sdl.SDL_ReleaseGPUShader(p.device.handle, s);
            if (fs) |s| sdl.SDL_ReleaseGPUShader(p.device.handle, s);
        }
        for (wanted) |slot| {
            const format = p.formats[slot];
            if (format == sdl.SDL_GPU_TEXTUREFORMAT_INVALID or (self.pipes[slot] != null and self.built[slot] == format)) continue;
            if (vs == null) vs = try fullscreenVertex(p.device);
            if (fs == null) fs = try shader(p.device, fragment, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, samplers, uniforms, 0);
            const made = try fullscreenPipeline(p.device, vs.?, fs.?, format);
            if (self.pipes[slot]) |old| sdl.SDL_ReleaseGPUGraphicsPipeline(p.device.handle, old);
            self.pipes[slot] = made;
            self.built[slot] = format;
        }
    }

    pub fn pipeline(self: *const FullscreenPipes, slot: usize) ?*sdl.SDL_GPUGraphicsPipeline {
        return self.pipes[slot];
    }

    pub fn deinit(self: *FullscreenPipes, device: Device) void {
        for (&self.pipes) |*pipe| {
            if (pipe.*) |old| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, old);
            pipe.* = null;
        }
        self.built = @splat(sdl.SDL_GPU_TEXTUREFORMAT_INVALID);
    }
};

/// Draws the whole of a one-shader effect: opens a pass on `p.target`, binds the pipeline of `p.format_slot` from `pipes`, `p.input` (linear)
/// and the uniform record (none when `uniform` is empty), and draws the fullscreen triangle. The pipes must have been built with one
/// sampler and one uniform (none with an empty `uniform`): asserted. False (nothing recorded, the chain unchanged) when the slot has no
/// pipeline or SDL refuses the pass.
pub fn drawFullscreen(p: *const PassParams, pipes: *const FullscreenPipes, uniform: []const u8) bool {
    const pipe = pipes.pipeline(p.format_slot) orelse return false;
    std.debug.assert(pipes.samplers == 1 and pipes.uniforms == @intFromBool(uniform.len != 0));
    const pass = begin(p) orelse return false;
    defer sdl.SDL_EndGPURenderPass(pass);
    sdl.SDL_BindGPUGraphicsPipeline(pass, pipe);
    sdl.SDL_BindGPUFragmentSamplers(pass, 0, &.{ .texture = p.input, .sampler = p.linear }, 1);
    if (uniform.len != 0) sdl.SDL_PushGPUFragmentUniformData(p.cmd, 0, uniform.ptr, @intCast(uniform.len));
    sdl.SDL_DrawGPUPrimitives(pass, 3, 1, 0, 0);
    return true;
}
