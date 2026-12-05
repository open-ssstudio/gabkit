//! The post-processing hook (docs/host.md "Post-processing hooks"): code outside the host (a game, or a module like `gk_env3d`) adds
//! fullscreen passes to the post chain without the renderer importing it. A frame's `PostParams.effects` lists `PostEffect`s; for each the
//! renderer calls `accept` while composing (CPU only), and `draw` while encoding, between the passes of its `Stage`, with the chain's
//! current texture to read and a target of the renderer's to write. `ensure` (called from `Drawer.preparePostEffect`) builds the
//! pipelines; nothing is created while a frame is composed or encoded. A frame with an empty list pays nothing.
//!
//! A second list, `Frame.frame_effects` (`FrameEffect`), runs after the last layer on the whole frame (`Stage.frame`): screen transitions
//! (docs/host.md "Frame transitions"). It uses the same vtable and `PassParams`; the layers draw into a frame target and the effects chain
//! from it to the drawable.
//!
//! The composite stays one fused pass (tonemap, grade, vignette, dither, grain); effects run around it, not inside it. Two effects
//! feed it: the chain's picture, and a "bloom slot" that an effect fills (`publishBloom`) and the composite adds with the slot's intensity.
//! The renderer's own bloom and depth of field are such effects (`defaults/bloom.zig`, `defaults/dof.zig`), built on this file alone.
const std = @import("std");
const builtin = @import("builtin");
const host = @import("../../root.zig");
const sdl = host.sdl;
const dev = @import("device.zig");
const hook = @import("hook.zig");
const pipeline = @import("pipeline.zig");
const post = @import("post.zig");
const builtin_shaders = @import("builtin_shaders.zig");

/// The tonemap and effect-flag types `CompositeLook` carries.
pub const Tonemap = post.Tonemap;
pub const Effects = post.Effects;
pub const Device = dev.Device;
/// The compose-window guard and the frame-boundary marker (`Boundary.enter`) an effect's GPU creation runs inside.
pub const Guard = dev.Guard;
pub const Boundary = dev.Boundary;
pub const rgba = dev.rgba;
/// Bytes of a texture, for an effect that reports its memory.
pub const textureBytes = dev.textureBytes;
/// The format of the HDR world target (RGBA16F).
pub const hdr_format: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_R16G16B16A16_FLOAT;
/// A shader of the pair `{ spirv, msl }` the host embeds for each backend.
pub const shader = pipeline.shader;
pub const typeTag = hook.typeTag;
pub const PayloadWriter = hook.PayloadWriter;
pub const Error = hook.Error;
pub const AcceptError = hook.AcceptError;
pub const payloadAs = hook.payloadAs;
pub const EnsureParams = hook.EnsureParams;
pub const EnsureFn = hook.EnsureFn;
pub const slot_rgba8 = hook.slot_rgba8;
pub const slot_swapchain = hook.slot_swapchain;
pub const slot_hdr = hook.slot_hdr;
pub const slot_count = hook.slot_count;
pub const vtableOf = hook.vtableOf;
pub const clampFinite = hook.clampFinite;
/// Source over target, one plus one on every channel: the blend of an additive pass (`FullscreenPipes.blend`).
pub const additive_blend: sdl.SDL_GPUColorTargetBlendState = pipeline.additive;

/// Where in the chain an effect runs. The chain, in order: the world pass, depth of field, **`hdr_scene`**, the bloom levels,
/// **`hdr_pre_composite`**, the composite (one pass into the RGBA8 look target when an effect follows it, else straight into the primary
/// target), **`ldr`**, the pixel-art upscale (or, with a `final` effect, the upscale or copy to the drawable's size), **`final`**, and, after
/// the frame's last layer, **`frame`** (`Frame.frame_effects`, not `PostParams.effects`).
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
    /// in pixel-art mode a scaling pass runs first.
    final,
    /// The whole frame after its last layer, UI included (`Frame.frame_effects`): RGBA8 or the swapchain's format (the primary target's) at the
    /// drawable's size. The last effect writes the drawable. `PostEffect` lists refuse this stage (`Drawer.acceptPostEffects` skips it and counts `Stats.post_effects_skipped`;
    /// `Drawer.preparePostEffect` returns `error.FrameStageEffect`); `FrameEffect` has it. Adding this member breaks a consumer's exhaustive `switch` on `Stage`.
    frame,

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
    /// The drawer's frame serial: the same for every `accept` of a frame, different from the last frame's (state that spans a frame's brackets
    /// resets when it changes). The drawer always fills it; 0 means "not tracked", and the built-in bloom then keeps the highest level count it has seen.
    frame: u64 = 0,
};

/// The bloom slot: the texture the composite adds to the picture (in the world target's format, any size: it is sampled bilinearly) and the
/// factor it adds it with. An effect fills it with `publishBloom`; the renderer's bloom (`defaults/bloom.zig`) is the usual filler.
pub const BloomSlot = struct { texture: *sdl.SDL_GPUTexture, intensity: f32 };

/// The per-call state `draw` shares with the renderer (`PassParams.ctx`): the render passes it began and the bloom slot. A later effect of the
/// same bracket sees what an earlier one published in `slot`.
pub const Context = struct {
    /// Passes begun through `begin` and `beginOn` (what the frame's `Stats.draws` counts for the effect; at least 1 when `draw` returns true).
    passes: u32 = 0,
    /// The bloom slot: null until an effect of the bracket publishes one. Read it to sample a bloom made earlier in the chain.
    bloom: ?BloomSlot = null,
};

/// What `resize` is told, at a frame boundary: the targets the effect's stage reads and writes, as they are now.
pub const ResizeParams = struct {
    device: Device,
    stage: Stage,
    /// The effect's settings of this frame (`PostEffect.settings`; the type `typeTag` names), valid for the call only.
    settings: *const anyopaque,
    /// The stage's picture: its size and format (`AcceptParams.size`, `format`, `format_slot`; the numbers the next `draw` gets). A size of
    /// `.{ 0, 0 }` means **release**: the post targets are gone (post went off or the off tier), sent once on that transition to the effects the
    /// frame lists; the effect frees the textures it made for a size (idempotently). An effect whose `accept` merely declines keeps them. It is
    /// called again with a size when it draws. **The `frame` stage never sends the release**: its `resize` gets the frame's size for each effect the
    /// frame accepted (and for the effect `prepareFrameEffect` is given a drawable for), and a frame effect frees what it made in its own `deinit`.
    size: [2]u32,
    format: sdl.SDL_GPUTextureFormat,
    format_slot: usize,
    hdr: bool,
    pixel_art: bool,
    drawable: [2]u32,
};

pub const ResizeFn = *const fn (owner: *anyopaque, p: *const ResizeParams) hook.Error!void;

/// Snapshot slots a drawer keeps (`Drawer.prepareSnapshot`): the numbers `PassParams.snapshots` is indexed by.
pub const snapshot_slots = 4;

/// What `draw` is given. `draw` records its own render pass(es) on `cmd` (`begin` opens one on `target`, `beginOn` one on a target of the
/// effect's own), reading `input`, and creates no GPU object. It returns true when it drew; false (a missing pipeline, an unprepared effect)
/// leaves the chain as it was and is counted in `Stats.post_effects_skipped` (on the frame stage, `Stats.frame_effects_skipped`). An effect that wrote `target` advances the chain to it; one
/// with `VTable.passthrough` leaves the chain alone (and `target` is then `input`). A frame encoded more than once (`Drawer.warm`) calls it
/// again with the same payload.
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
    /// The depth of a 3D scene of **this bracket** that keeps it (a scene with `Scene3d.dof`, `soft_particles` or `keep_depth` drawn between its `post_world`
    /// and its `post` layer), sampleable (the depth format, reverse-mapped by the scene's `clip_map` like the renderer's own passes) at the world
    /// target's size; null when the bracket has none (another bracket's scene is not offered), and for every stage but `hdr_scene` and
    /// `hdr_pre_composite`.
    depth: ?*sdl.SDL_GPUTexture,
    /// What the effect shares with the renderer: see `Context`.
    ctx: *Context,
    /// The frame snapshots (`Drawer.captureFrame`), RGBA8, sampleable, at the drawable's size, by slot: null for a slot that was never
    /// prepared or captured, was released, or whose size is not the drawable's now (the game re-prepares and re-captures after a resize).
    /// Only the `frame` stage is offered them; every other stage gets all null. An effect that needs one and finds null returns false.
    snapshots: [snapshot_slots]?*sdl.SDL_GPUTexture = @splat(null),
};

/// What `VTable.warm` is given: a render pass open on a 1 x 1 target of `format` (format slot `format_slot`), on one of the command buffers
/// `Drawer.warm` encodes. Bind the effect's pipelines of that slot (`FullscreenPipes.bindAll`) and its own textures with `sampler`
/// (`SDL_BindGPUFragmentSamplers`) so SDL tracks them on that command buffer, as the drawer does for its built-in effects; draw nothing, create
/// nothing, leave the pass open. `bindAll(p.pass, p.format_slot)` does not check the pipelines' built format against `format`: after a
/// swapchain format change, re-`ensure` the effect (prepare it again) before `Drawer.warm`.
pub const WarmParams = struct {
    pass: *sdl.SDL_GPURenderPass,
    format: sdl.SDL_GPUTextureFormat,
    format_slot: usize,
    /// A nearest sampler, clamped to the edge.
    sampler: *sdl.SDL_GPUSampler,
};

pub const VTable = struct {
    /// A debug-only check compares `tag` with `PostEffect.tag` (`typeTag` of the settings type) before `accept`.
    tag: usize,
    /// While composing (CPU only; no GPU object may be created): the stage's numbers in, the effect's record written with
    /// `PayloadWriter.put`. Returns true to draw, false when the settings cannot show (an intensity of 0). `settings` is the pointer of
    /// `PostEffect.settings`, valid for this call only. The record is plain data: no pointers or handles (the digest hashes its bytes, and
    /// it is copied around), so the same inputs give the same digest.
    accept: *const fn (owner: *anyopaque, settings: *const anyopaque, p: *const AcceptParams, out: PayloadWriter) hook.AcceptError!bool,
    /// From `Drawer.preparePostEffect`, once per owner: create the GPU objects for `EnsureParams.formats`. Runs inside `Boundary`.
    ensure: EnsureFn,
    /// While encoding, outside any pass, with the record `accept` wrote.
    draw: *const fn (owner: *anyopaque, payload: []align(16) const u8, p: *const PassParams) bool,
    /// Optional. At the frame boundary, after the post targets are made or resized and before the frame is encoded, for every effect the frame
    /// accepted and (with a drawable size) for the effect `preparePostEffect` is given: the stage's picture size and format as they are now. An
    /// effect that owns size-dependent targets (a bloom's levels) makes or remakes them here, inside `Boundary`, and does nothing when they
    /// already fit; it is called on every such frame, so keep the check cheap and allocate nothing. Never called mid-frame.
    resize: ?ResizeFn = null,
    /// The effect never writes the chain's picture (it draws into targets of its own and publishes them): `draw` is given `input` as `target`,
    /// and it needs no second world-format target made for it. Only for the `hdr_*` stages (`Stage.onWorld`): `preparePostEffect` refuses it
    /// (`error.PassthroughOffWorld`) and a frame skips it, for `ldr` and `final`. The `frame` stage refuses it the same way (`prepareFrameEffect`
    /// returns `error.PassthroughOffWorld`; a frame skips it and counts `Stats.frame_effects_skipped`).
    passthrough: bool = false,
    /// Optional. `Drawer.warm` calls it for an effect `preparePostEffect` or `prepareFrameEffect` registered (`Drawer.forgetEffect` drops it): once
    /// in each format slot's pass of every command buffer warm encodes, where it binds the built-in effects' pipelines. See `WarmParams`. An
    /// error fails `Drawer.warm`.
    warm: ?*const fn (owner: *anyopaque, params: WarmParams) hook.Error!void = null,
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

/// One effect of the frame stage (`Frame.frame_effects`): like `PostEffect` without a stage. Effects run by `order` (lower first), then list
/// position. The module's `accept` is told `Stage.frame` and the drawable's size; `draw` reads `PassParams.input` (the picture so far) and
/// writes `target` (the drawable for the last effect that draws), and may sample `PassParams.snapshots`.
pub const FrameEffect = struct {
    owner: *anyopaque,
    settings: *const anyopaque,
    /// `typeTag(T)` of the type `settings` points to; the renderer asserts it equals the vtable's (safe builds only).
    tag: usize,
    vtable: *const VTable,
    order: i16 = 0,
};

/// A `FrameEffect` of module type `M` (see `vtableOf`: `M.Settings`, `accept`, `ensure`, `draw`).
pub fn frameEffect(comptime M: type, owner: *M, settings: *const M.Settings, order: i16) FrameEffect {
    return .{ .owner = owner, .settings = settings, .tag = typeTag(M.Settings), .vtable = vtableOf(VTable, M), .order = order };
}

/// What a pass does with the target's old contents.
pub const Load = union(enum) {
    /// Nothing is loaded: the pass writes every pixel.
    dont_care,
    /// The old contents stay (an additive pass, a second draw into the same target).
    load,
    /// Cleared to this colour.
    clear: [4]f32,
};

/// Opens a render pass on `texture`, which the effect owns (or `p.target`), for a fullscreen draw; null when SDL refuses. The result is
/// stored; the viewport is the whole target. End it with `SDL_EndGPURenderPass`. Counted in `Context.passes`.
pub fn beginOn(p: *const PassParams, texture: *sdl.SDL_GPUTexture, load: Load) ?*sdl.SDL_GPURenderPass {
    // A pass reads `input`: writing it too is a feedback loop (`target` is `input` only for a passthrough effect, which has textures of its own).
    std.debug.assert(texture != p.input);
    // The tests make "nothing loaded" visible: a pass that says `dont_care` clears to this colour (magenta, and far above 1 in an HDR target), so a
    // pass that leaves a pixel unwritten, or loads what it did not make, fails a test whatever the driver keeps. Release builds are untouched.
    const poison: [4]f32 = .{ 1000, 0, 1000, 1 };
    const effective: Load = if (builtin.is_test and load == .dont_care) .{ .clear = poison } else load;
    const info: sdl.SDL_GPUColorTargetInfo = .{
        .texture = texture,
        .load_op = switch (effective) {
            .dont_care => sdl.SDL_GPU_LOADOP_DONT_CARE,
            .load => sdl.SDL_GPU_LOADOP_LOAD,
            .clear => sdl.SDL_GPU_LOADOP_CLEAR,
        },
        .clear_color = switch (effective) {
            .clear => |c| .{ .r = c[0], .g = c[1], .b = c[2], .a = c[3] },
            else => .{},
        },
        .store_op = sdl.SDL_GPU_STOREOP_STORE,
    };
    const pass = sdl.SDL_BeginGPURenderPass(p.cmd, &info, 1, null) orelse return null;
    p.ctx.passes += 1;
    return pass;
}

/// Opens a render pass on `p.target` (nothing loaded, the result stored) for a fullscreen draw; null when SDL refuses. End it with
/// `SDL_EndGPURenderPass`. The viewport is the whole target.
pub fn begin(p: *const PassParams) ?*sdl.SDL_GPURenderPass {
    return beginOn(p, p.target, .dont_care);
}

/// Fills the bloom slot of the bracket: the composite adds `texture` (a target of the effect's, finished) scaled by `intensity` (0 to 1e6; a
/// non-finite or negative value is 0). The **last** effect to publish wins (the built-in bloom, which runs last in `hdr_scene`, looks at
/// `PassParams.ctx.bloom` first and draws nothing when an earlier effect filled the slot). The slot is empty again at the next bracket. For the
/// `hdr_*` stages only (the composite reads it there).
pub fn publishBloom(p: *const PassParams, texture: *sdl.SDL_GPUTexture, intensity: f32) void {
    std.debug.assert(p.stage.onWorld());
    p.ctx.bloom = .{ .texture = texture, .intensity = clampFinite(intensity, 0, 1e6, 0) };
}

/// The fullscreen vertex shader (post.vert: one triangle from the vertex index, `uv` 0 to 1 from the top left; no input, no uniform).
/// The caller releases it after building its pipelines.
pub fn fullscreenVertex(device: Device) !*sdl.SDL_GPUShader {
    return shader(device, host.builtinShader("post_vertex"), sdl.SDL_GPU_SHADERSTAGE_VERTEX, 0, 0, 0);
}

/// A pipeline drawing the fullscreen triangle with fragment shader `fs` into `format`, no blend and no depth: what `draw` binds after
/// `begin`. Frame boundary only (`Guard.pipelineCreation`).
pub fn fullscreenPipeline(device: Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, format: sdl.SDL_GPUTextureFormat) !*sdl.SDL_GPUGraphicsPipeline {
    return fullscreenPipelineBlend(device, vs, fs, format, .{});
}

/// `fullscreenPipeline` with a blend state (`additive_blend`).
pub fn fullscreenPipelineBlend(device: Device, vs: *sdl.SDL_GPUShader, fs: *sdl.SDL_GPUShader, format: sdl.SDL_GPUTextureFormat, blend: sdl.SDL_GPUColorTargetBlendState) !*sdl.SDL_GPUGraphicsPipeline {
    Guard.pipelineCreation();
    const color = [_]sdl.SDL_GPUColorTargetDescription{.{ .format = format, .blend_state = blend }};
    return sdl.SDL_CreateGPUGraphicsPipeline(device.handle, &.{
        .vertex_shader = vs,
        .fragment_shader = fs,
        .primitive_type = sdl.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST,
        .rasterizer_state = .{ .cull_mode = sdl.SDL_GPU_CULLMODE_NONE, .enable_depth_clip = true },
        .target_info = .{ .color_target_descriptions = &color, .num_color_targets = color.len },
    }) orelse error.PipelineCreation;
}

/// Live shader reload: the epoch of the built-in shader table, which moves when a reload replaced a built-in shader (always 0 in a build
/// without live shaders). An effect that builds its own pipelines from `host.builtinShader` compares it with the epoch it built at.
pub fn builtinEpoch() u32 {
    if (comptime !builtin_shaders.live) return 0;
    return builtin_shaders.overrides.epoch;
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
    /// The blend state the pipelines are built with (set it before `ensure`): none by default.
    blend: sdl.SDL_GPUColorTargetBlendState = .{},
    /// Live shader reload (dev builds only, `host.shader_reload`): see `Live`. Absent in a release or mobile build.
    live: if (live_shaders) Live else void = if (live_shaders) .{} else {},

    const live_shaders = builtin_shaders.live;

    /// What a live reload keeps for one set of pipelines: the fragment shader that replaces the one `ensure` is given, and the marks that
    /// tell `ensure` a slot was built from an older shader.
    pub const Live = struct {
        /// `{ spirv, msl }` that `ensure` builds instead of its `fragment` argument; null: the argument. Owned by the reloader.
        override: ?builtin_shaders.Code = null,
        /// Changes with every `setOverride`.
        epoch: u32 = 0,
        /// The `epoch` (plus the built-in table's, when `builtin`) each slot was last built, or attempted, at.
        built_epoch: [hook.slot_count]u32 = @splat(0),
        /// The last `ensure` was given a GabKit shader (`builtin_shaders.isBuiltin`) and no override: a reload of the built-ins marks these pipes
        /// stale. A game's own shader (the water's reflection) is not affected by it.
        builtin: bool = false,
    };

    /// The marker a slot is compared with: this set's own epoch and, for pipes built from a GabKit shader, the built-in table's.
    fn currentEpoch(self: *const FullscreenPipes) u32 {
        return self.live.epoch +% (if (self.live.builtin) builtin_shaders.overrides.epoch else 0);
    }

    /// Live builds: the next `ensure` builds every slot from `code` instead of its own fragment shader. `null` goes back to it.
    pub fn setOverride(self: *FullscreenPipes, code: ?builtin_shaders.Code) void {
        if (comptime !live_shaders) @compileError("FullscreenPipes.setOverride needs live control on a desktop target");
        self.live.override = code;
        self.live.epoch +%= 1;
    }

    /// Whether `slot` has a pipeline built from an older shader than the current one (live builds; always false otherwise).
    pub fn stale(self: *const FullscreenPipes, slot: usize) bool {
        if (comptime !live_shaders) return false;
        return self.pipes[slot] != null and self.live.built_epoch[slot] != self.currentEpoch();
    }

    /// Whether any built slot is stale.
    pub fn anyStale(self: *const FullscreenPipes) bool {
        for (0..hook.slot_count) |slot| if (self.stale(slot)) return true;
        return false;
    }

    /// Builds the slots in `wanted` that are new, changed in format, or stale. All or nothing: when one slot fails the others
    /// keep what they had. A stale slot that fails keeps its old pipeline and is not tried again until the next reload.
    pub fn ensure(self: *FullscreenPipes, p: *const hook.EnsureParams, fragment: [2][]const u8, samplers: u32, uniforms: u32, wanted: []const usize) !void {
        const pending = try self.build(p, fragment, samplers, uniforms, wanted);
        self.commit(p.device, pending);
    }

    /// What `build` made and has not installed yet.
    pub const Pending = struct {
        made: [hook.slot_count]?*sdl.SDL_GPUGraphicsPipeline = @splat(null),
        formats: [hook.slot_count]sdl.SDL_GPUTextureFormat = @splat(sdl.SDL_GPU_TEXTUREFORMAT_INVALID),
        /// The slots a build was tried for (live reload: a failed one is not tried again for this shader).
        attempted: [hook.slot_count]bool = @splat(false),
    };

    /// `ensure` in two steps, for an effect that must install several sets of pipes together: `build` makes the pipelines, and `commit` (which
    /// cannot fail) installs them and releases the old ones. A set that is not committed goes to `abandon`.
    pub fn build(self: *FullscreenPipes, p: *const hook.EnsureParams, fragment: [2][]const u8, samplers: u32, uniforms: u32, wanted: []const usize) !Pending {
        self.samplers = samplers;
        self.uniforms = uniforms;
        const code = if (comptime live_shaders) (self.live.override orelse fragment) else fragment;
        if (comptime live_shaders) self.live.builtin = self.live.override == null and builtin_shaders.isBuiltin(fragment);
        var pending: Pending = .{ .formats = p.formats };
        errdefer self.abandon(p.device, pending);
        var vs: ?*sdl.SDL_GPUShader = null;
        var fs: ?*sdl.SDL_GPUShader = null;
        defer {
            if (vs) |s| sdl.SDL_ReleaseGPUShader(p.device.handle, s);
            if (fs) |s| sdl.SDL_ReleaseGPUShader(p.device.handle, s);
        }
        for (wanted) |slot| {
            const format = p.formats[slot];
            if (format == sdl.SDL_GPU_TEXTUREFORMAT_INVALID or pending.made[slot] != null) continue;
            if (self.pipes[slot] != null and self.built[slot] == format and !self.stale(slot)) continue;
            pending.attempted[slot] = true;
            if (vs == null) vs = try fullscreenVertex(p.device);
            if (fs == null) fs = try shader(p.device, code, sdl.SDL_GPU_SHADERSTAGE_FRAGMENT, samplers, uniforms, 0);
            pending.made[slot] = try fullscreenPipelineBlend(p.device, vs.?, fs.?, format, self.blend);
        }
        return pending;
    }

    /// Installs what `build` made.
    pub fn commit(self: *FullscreenPipes, device: Device, pending: Pending) void {
        for (pending.made, 0..) |pipe, slot| {
            const created = pipe orelse continue;
            if (self.pipes[slot]) |old| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, old);
            self.pipes[slot] = created;
            self.built[slot] = pending.formats[slot];
            if (comptime live_shaders) self.live.built_epoch[slot] = self.currentEpoch();
        }
    }

    /// Releases what `build` made. A live reload that failed keeps the old pipelines and marks them as tried, so nothing retries it every frame.
    pub fn abandon(self: *FullscreenPipes, device: Device, pending: Pending) void {
        for (pending.made) |pipe| if (pipe) |handle| sdl.SDL_ReleaseGPUGraphicsPipeline(device.handle, handle);
        if (comptime live_shaders) {
            for (pending.attempted, 0..) |was, slot| {
                if (was and self.pipes[slot] != null) self.live.built_epoch[slot] = self.currentEpoch();
            }
        }
    }

    pub fn pipeline(self: *const FullscreenPipes, slot: usize) ?*sdl.SDL_GPUGraphicsPipeline {
        return self.pipes[slot];
    }

    /// Binds the pipeline of `slot` on a pass so SDL tracks it: what `Drawer.warm` does for the built-in effects' pipelines.
    pub fn bindAll(self: *const FullscreenPipes, pass: *sdl.SDL_GPURenderPass, slot: usize) void {
        if (self.pipes[slot]) |pipe| sdl.SDL_BindGPUGraphicsPipeline(pass, pipe);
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

// The composite override (docs/host.md "Replace the composite"). The composite stays one fused pass (tonemap, grade, vignette, flash, grain,
// posterize and the bloom-slot add); a game or module replaces the **whole draw**, not a piece of it, and reads what it wants from `builtin`.

/// What a composite override's `accept` is told: all CPU, valid for the call only. The composite is drawn in one of two places: in the primary
/// pass (`look` false: the drawable's size, in the swapchain's or the render target's format) or, in pixel-art mode and when an `ldr` or `final`
/// effect follows it, in a pass into the RGBA8 look target (`look` true: the look target's size, RGBA8).
pub const CompositeAccept = struct {
    /// The size, format and format slot (`EnsureParams.formats`) of the target the composite writes; `CompositeParams` repeats them for `draw`.
    size: [2]u32,
    format: sdl.SDL_GPUTextureFormat,
    format_slot: usize,
    /// The composite writes the RGBA8 look target (else the primary target).
    look: bool,
    /// The world target is RGBA16F.
    hdr: bool,
    pixel_art: bool,
    /// The drawable's size, and which post bracket of the frame this is (0 for the first).
    drawable: [2]u32,
    index: u32,
    /// The drawer's frame serial, the same for every call of a frame and different from the last frame's.
    frame: u64,
};

/// The renderer's own composite values for the bracket, resolved and sanitized (every float finite and in range), for an override that reuses some
/// of them and drops the rest: a named record, not the layout of any shader's uniform. A neutral value is 0 (1 for `exposure`). What an override
/// draws from it must also be in the record `accept` wrote when it changes the picture: `CompositeParams.builtin` is not in the digest (see "Replace the composite").
pub const CompositeLook = struct {
    /// The exposure as a linear factor (`2^exposure_ev`; 1 when the tier has no tonemap stage).
    exposure: f32,
    /// The tonemap the renderer would apply, `.auto` already resolved (`.none` when the tier drops the tonemap).
    tonemap: Tonemap,
    /// The bloom slot's intensity, 0 when no effect filled the slot.
    bloom_intensity: f32,
    /// Colour in 0..1; `radius` and `end` as the vignette's smoothstep edges (`end` > `radius`); `intensity` 0 when off.
    vignette: struct { color: [3]f32, intensity: f32, radius: f32, end: f32 },
    flash: struct { color: [3]f32, amount: f32 },
    /// `lut_size` is the LUT's N when `CompositeParams.lut` is set (0 otherwise); `strength` 0 when the grade is off.
    grade: struct { strength: f32, lut_size: u32, nearest: bool, dither: f32 },
    /// `strength` 0 when off; `seed` is the 24-bit seed.
    grain: struct { strength: f32, seed: u32 },
    /// `steps` is the number of quantization steps (levels - 1), 0 when off; `origin` is the dither origin modulo 8.
    posterize: struct { steps: u32, dither: f32, origin: [2]u32 },
    /// The tier's resolved effect flags.
    effects: Effects,
};

/// What `draw` is given. The composite is drawn **inside a render pass the renderer owns** (`pass`, already open on the target, viewport and
/// scissor the whole target): `draw` binds its pipeline, samplers and uniform and draws the fullscreen triangle (`drawFullscreenComposite`),
/// and never begins or ends a pass, changes the viewport or scissor, or creates a GPU object. It returns true when it drew; false (nothing
/// recorded: an unprepared slot, a pipeline of another format) makes the renderer draw its own composite instead, so the picture is never
/// blank, and counts it in `Stats.composite_overrides_skipped`.
pub const CompositeParams = struct {
    cmd: *sdl.SDL_GPUCommandBuffer,
    pass: *sdl.SDL_GPURenderPass,
    /// The frame in flight's slot (`Drawer`'s ring), not to be mixed up with `format_slot`.
    frame_slot: usize,
    /// The target's format and its format slot: `slot_rgba8` for the look target and for an RGBA8 primary target, else `slot_swapchain`.
    format: sdl.SDL_GPUTextureFormat,
    format_slot: usize,
    size: [2]u32,
    /// The world picture the composite reads: the world target, or the last `hdr_*` effect's result. RGBA16F with HDR, else RGBA8.
    source: *sdl.SDL_GPUTexture,
    /// The bloom slot an effect of the bracket filled (the built-in bloom's level 0, or a game's), null when none did.
    bloom: ?BloomSlot,
    /// The bracket's colour-grade LUT (a strip of `builtin.grade.lut_size` cubed cells, `Grade.lut`) when the grade is on, else null.
    lut: ?*sdl.SDL_GPUTexture,
    /// A 1 x 1 texture to bind in a sampler slot the override does not use (`drawFullscreenComposite` does it for the bloom and the LUT).
    solid: *sdl.SDL_GPUTexture,
    /// The built-in composite's resolved, sanitized values for this bracket, for an override that reuses some of them.
    builtin: CompositeLook,
    hdr: bool,
    pixel_art: bool,
    look: bool,
    /// The drawer's frame serial, for an effect that varies by frame.
    frame: u64,
    /// A linear and a nearest sampler, both clamped to the edge.
    linear: *sdl.SDL_GPUSampler,
    nearest: *sdl.SDL_GPUSampler,
};

pub const CompositeVTable = struct {
    /// A debug-only check compares `tag` with `Composite.tag` (`typeTag` of the settings type) before `accept`.
    tag: usize,
    /// While composing (CPU only; no GPU object may be created): the numbers in, the override's record written with `PayloadWriter.put` (plain
    /// data: no pointers or handles; the digest hashes its bytes). Returns false when the settings cannot show; the renderer then draws its own
    /// composite and counts it in `Stats.composite_overrides_skipped`.
    accept: *const fn (owner: *anyopaque, settings: *const anyopaque, p: *const CompositeAccept, out: PayloadWriter) hook.AcceptError!bool,
    /// From `Drawer.prepareComposite`, and again at the frame boundary when a format changed: create the GPU objects for `EnsureParams.formats`
    /// (the `slot_rgba8` and `slot_swapchain` slots only: the composite is never drawn in the HDR slot). Runs inside `Boundary`.
    ensure: EnsureFn,
    /// While encoding, inside the open pass, with the record `accept` wrote.
    draw: *const fn (owner: *anyopaque, payload: []align(16) const u8, p: *const CompositeParams) bool,
};

/// A composite override (`PostParams.composite`): the module's owner object, the settings of this frame and the vtable. It replaces the
/// bracket's composite draw one for one (same pass, one draw); a frame without one is byte for byte as without this hook.
pub const Composite = struct {
    owner: *anyopaque,
    settings: *const anyopaque,
    /// `typeTag(T)` of the type `settings` points to; the renderer asserts it equals the vtable's (safe builds only).
    tag: usize,
    vtable: *const CompositeVTable,

    /// A `Composite` of module type `M` (see `vtableOf`: `M.Settings`, `accept`, `ensure`, `draw`).
    pub fn of(comptime M: type, owner: *M, settings: *const M.Settings) Composite {
        return .{ .owner = owner, .settings = settings, .tag = typeTag(M.Settings), .vtable = vtableOf(CompositeVTable, M) };
    }
};

/// Draws the whole of a composite override: binds the pipeline of `p.format_slot` from `pipes` (built for `p.format`, else false and nothing is
/// recorded), the first `pipes.samplers` (1 to 3) of the world picture, the bloom slot (a placeholder when empty) and the LUT (a placeholder when
/// none), all linear, and the uniform record (none when `uniform` is empty), then draws the fullscreen triangle in the open pass.
pub fn drawFullscreenComposite(p: *const CompositeParams, pipes: *const FullscreenPipes, uniform: []const u8) bool {
    const pipe = pipes.pipeline(p.format_slot) orelse return false;
    if (pipes.built[p.format_slot] != p.format) return false;
    std.debug.assert(pipes.samplers >= 1 and pipes.samplers <= 3 and pipes.uniforms == @intFromBool(uniform.len != 0));
    const bindings = [3]sdl.SDL_GPUTextureSamplerBinding{
        .{ .texture = p.source, .sampler = p.linear },
        .{ .texture = if (p.bloom) |slot| slot.texture else p.solid, .sampler = p.linear },
        .{ .texture = p.lut orelse p.solid, .sampler = p.linear },
    };
    sdl.SDL_BindGPUGraphicsPipeline(p.pass, pipe);
    sdl.SDL_BindGPUFragmentSamplers(p.pass, 0, &bindings, pipes.samplers);
    if (uniform.len != 0) sdl.SDL_PushGPUFragmentUniformData(p.cmd, 0, uniform.ptr, @intCast(uniform.len));
    sdl.SDL_DrawGPUPrimitives(p.pass, 3, 1, 0, 0);
    return true;
}

test "live reload marks a built slot stale for a new override and for a changed built-in table" {
    if (comptime !builtin_shaders.live) return error.SkipZigTest;
    var pipes: FullscreenPipes = .{};
    try std.testing.expect(!pipes.anyStale());
    // A slot counts as built once it has a pipeline; a non-null handle that is never used stands in for one.
    const fake: *sdl.SDL_GPUGraphicsPipeline = @ptrFromInt(0x1000);
    pipes.pipes[hook.slot_rgba8] = fake;
    pipes.live.built_epoch[hook.slot_rgba8] = pipes.currentEpoch();
    try std.testing.expect(!pipes.stale(hook.slot_rgba8));
    pipes.setOverride(.{ "spv", "msl" });
    try std.testing.expect(pipes.stale(hook.slot_rgba8));
    try std.testing.expect(pipes.anyStale());
    try std.testing.expect(!pipes.stale(hook.slot_hdr));
    pipes.live.built_epoch[hook.slot_rgba8] = pipes.currentEpoch();
    try std.testing.expect(!pipes.anyStale());
    const saved = builtin_shaders.overrides.snapshot();
    defer builtin_shaders.overrides.restore(saved);
    try builtin_shaders.overrides.put("post_copy", .{ "a", "b" });
    // A game's own shader is not stale for a change of the built-ins; a GabKit one is.
    try std.testing.expect(!pipes.stale(hook.slot_rgba8));
    pipes.live.builtin = true;
    try std.testing.expect(pipes.stale(hook.slot_rgba8));
}
