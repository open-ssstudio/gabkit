//! The hooks the 3D renderer offers environment modules (docs/3d.md "Environment module hooks"): code outside the host that
//! draws into a scene after the scene's main pass (`gk_env3d`: ground fog, and later rain, snow and water) without the renderer
//! importing it. A scene lists `SceneEffect`s; for each, the renderer calls the effect's `accept` while composing (CPU only, the
//! scene's numbers in `SceneParams`), its `ensure` at the frame boundary (create GPU objects for the target formats the renderer
//! has built) and its `draw` after the scene's main pass has ended, with the scene's depth stored and sampleable.
//! A scene with no effect pays nothing.
//! An effect may also draw inside the scene's main pass before the blended draws (`VTable.draw_in_pass_opaque`) or after them
//! (`VTable.draw_in_pass`), with the depth attached. It can ask the renderer for the top-down occlusion map (`Needs.occlusion`: roofs and walls marked `Instance3d.occluder` seen from
//! above), which the renderer draws before the pass and hands back in `PassParams.occlusion`.
const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const dev = @import("device.zig");
const batch = @import("batch.zig");
const pipeline = @import("pipeline.zig");
const post = @import("post.zig");
const hook = @import("hook.zig");
const s3 = @import("scene3d.zig");
/// The occlusion map's pure maths (window, matrix, `groundCentre`): what a requester needs to build an `OcclusionRequest` and read an `OcclusionPass`.
pub const wet3d = @import("wet3d.zig");

pub const Texture = batch.Texture;
pub const Device = dev.Device;
/// The compose-window guard and the frame-boundary marker an effect's GPU creation runs inside (`Boundary.enter`).
pub const Guard = dev.Guard;
pub const Boundary = dev.Boundary;
pub const rgba = dev.rgba;
pub const coverage = dev.coverage;
pub const textureBytes = dev.textureBytes;
/// The format of the HDR world target (RGBA16F).
pub const hdr_format = post.hdr_format;
/// The format of the scene's depth texture (D32, reversed-Z).
pub const depth_format = s3.depth_format;
/// A shader of the pair `{ spirv, msl }` the host embeds for each backend.
pub const shader = pipeline.shader;
pub const Light = s3.Light;
/// What an effect asks of the occlusion map (`Needs.occlusion`), the map's window as the renderer keeps it, and its refresh schedule.
pub const OcclusionRequest = wet3d.Request;
pub const OcclusionWindow = wet3d.Window;
pub const OcclusionRefresh = wet3d.Refresh;

/// The classic distance fog's block (`ClassicFog` in classic-fog.glsl): the last member of the scene block of every 3D shader. All zero is the fog off.
pub const ClassicFog = s3.ClassicFogUniform;
/// The scene block the surface shaders take: the sun (xyz direction towards it, w 1 when there is one; colour times intensity), the ambient (sky and
/// ground), the camera (xyz the eye, or the back axis of an orthographic view; w 1 when orthographic) and `misc[0]`, the output encoding.
pub const SceneBlock = s3.SceneUniform;
/// The volumetric fog's fragment uniform (FogApply in pbr.frag): the viewport, the depth mapping and the slice mapping of the volume.
pub const FogApply = s3.FogApply;
/// Maps a texture handle the game holds (a `Texture.handle`) to the GPU texture to bind; use it for every texture an effect takes from the game.
pub const Resolver = s3.Resolver;

/// What an accepted effect needs from the renderer.
pub const Needs = struct {
    /// The scene's depth is stored and sampleable in `PassParams.depth` (it costs the depth's store, like depth of field).
    depth: bool = false,
    /// The top-down occlusion map of the scene's `Instance3d.occluder` instances (docs/3d.md "Occlusion map"), drawn before the main pass and
    /// handed back in `PassParams.occlusion`. One map per frame, for the first scene (in scene order) that asks: a later scene's request is
    /// refused (`OcclusionPass.valid` false). Served only to a scene drawn through the lit pipelines (`SceneParams.lit`). A scene that sets
    /// `Scene3d.wet` with its own `occlusion` request decides the map; the effect's request is used when it does not.
    occlusion: ?OcclusionRequest = null,
};

/// What `accept` is told about the scene it is added to: all CPU, and valid for the call only.
pub const SceneParams = struct {
    /// `Scene3dStats.frame`: counts frames. A per-frame counter of the effect resets when it changes.
    frame: u64,
    /// The scene's index in the frame.
    index: u32,
    /// The sun, the ambient, the camera and the output encoding, as the surface shaders read them.
    scene: SceneBlock,
    ortho: bool,
    /// The camera's view-projection (the scene's whole viewport, not cropped to the target: `PassParams.view_proj` is), its projection alone and the
    /// projection's x and y scales (a world length of `l` at view depth `d` covers `l * proj_scale[1] / d` of the half viewport height in perspective).
    view_proj: [16]f32,
    proj: [16]f32,
    proj_scale: [2]f32,
    /// The view depth of a world point `p` is dot(view_z.xyz, p) + view_z.w.
    view_z: [4]f32,
    /// The coefficients a, b, c, e of `clip z = a * d + b`, `clip w = c * d + e` for a point at view depth `d` on the view axis.
    clip_map: [4]f32,
    /// The camera's forward axis and `eye`: the camera's position for a perspective camera, the unit axis towards it for an orthographic one (what the
    /// surface shaders read). `position` is the camera's position either way.
    forward: [3]f32,
    eye: [3]f32,
    position: [3]f32,
    /// The scene's viewport in its target's logical pixels (x, y, width, height; `viewport[3]` is the viewport's height) and the target's size.
    viewport: [4]f32,
    target: [2]u32,
    /// The scene's classic distance fog (`mode[2]`, the encoding, is zero here; `PassParams.cfog` has it).
    cfog: ClassicFog,
    /// The scene draws through the lit pipelines (it has lights or shadows): `PassParams.lit` is set when the pass can read them.
    lit: bool,
    /// The frame's volumetric fog applies to this scene.
    fog: bool,
    /// The scene's own light list, for an effect that selects among them (valid for the `accept` call only).
    lights: []const Light,
    /// Granted local shadows in submitted-light order. Culled and budget-denied lights are absent. Valid only during `accept`.
    local_light_shadows: []const LocalLightShadow = &.{},
};

/// One local light the renderer granted shadow atlas space for.
pub const LocalLightShadow = struct {
    /// Index into the submitted `SceneParams.lights` list.
    light_index: u32,
    /// Relative to the slice table at `PassParams.lit.info[1]`. For a point light, the first of six faces (+X, -X, +Y, -Y, +Z, -Z).
    first_slice: u32,
};

/// The lit scene's light buffer and sun shadow, for a scene drawn through the lit pipelines whose shadow atlas and light buffer exist.
pub const LitPass = struct {
    /// Where the scene's chunk of the light buffer is (the first words the lit shaders read).
    info: [4]u32,
    /// The cluster grid (x, y, z counts, w: 1 when orthographic) and the depth mapping (x: near, y: far, z: slice scale) a vertex stage needs to find a cluster cell.
    grid: [4]f32,
    depth_map: [4]f32,
    /// The sun's cascade matrices' mapping, the cascade splits and the bias (`z`, `w` hold the atlas' texel size).
    sun_shadow: [4]f32,
    splits: [4]f32,
    shadow_bias: [4]f32,
    /// The shadow atlas (a depth texture) and its comparison sampler, and the storage buffer of the frame's lights (`GRAPHICS_STORAGE_READ`).
    atlas: *sdl.SDL_GPUTexture,
    atlas_sampler: *sdl.SDL_GPUSampler,
    lights: *sdl.SDL_GPUBuffer,
};

/// The volumetric fog volume the scene was drawn with.
pub const FogPass = struct {
    /// The integrated volume (RGBA16F 3D) and its sampler, and the uniform the fog's apply code reads.
    volume: *sdl.SDL_GPUTexture,
    sampler: *sdl.SDL_GPUSampler,
    apply: FogApply,
};

/// The occlusion map as a scene sees it (`PassParams.occlusion`, set when the scene asked for one through `Needs.occlusion` or `Scene3d.wet`).
/// The map is a top-down orthographic depth texture (`depth_format`, reversed-Z, 32-bit float) whose texel at depth `d` holds a surface at the world height
/// `top - (1 - d) * range` (a texel nothing was drawn in reads 0: the height `top - range`, the request's `floor`).
pub const OcclusionPass = struct {
    /// Sample it with `PassParams.nearest` (or bilinear taps of your own); `PassParams.solid` when `valid` is false, so it is always bindable.
    texture: *sdl.SDL_GPUTexture,
    /// The window it covers (centre x, z, half side in metres, texel size) and the column-major matrix it was drawn with.
    window: OcclusionWindow,
    matrix: [16]f32,
    /// The centre the request had.
    centre: [2]f32,
    /// The map holds this scene's data: false when the request was refused (a second scene asked), the scene is not lit, or the map could not
    /// be created. The map persists between refreshes (`OcclusionRequest.refresh`), so true does not mean it was drawn this frame.
    valid: bool,
    /// The height of depth 1 and the span of the depth: height = `top - (1 - depth) * range`.
    top: f32,
    range: f32,
};

/// What `draw` is given. The scene's main pass has ended: its colour is in `target` and its depth, stored, is `depth`. `draw` records its own
/// render passes on `cmd` (loading `target`, so what the scene drew stays) and creates no GPU object. For either in-pass hook the pass is still open:
/// `depth` is null there (it is attached to the pass, not sampleable) and `pass` of the call is the open pass.
pub const PassParams = struct {
    cmd: *sdl.SDL_GPUCommandBuffer,
    /// The frame in flight's slot (`Drawer`'s ring), not to be mixed up with `format_slot`.
    frame_slot: usize,
    frame: u64,
    target: *sdl.SDL_GPUTexture,
    format: sdl.SDL_GPUTextureFormat,
    /// Which of the renderer's three format slots `format` is (the index into `EnsureParams.formats`): pick the pipeline set by it.
    format_slot: usize,
    /// The target's size in physical pixels.
    size: [2]u32,
    /// The scene's viewport clipped to the target: x, y, width, height in physical pixels. Set both the viewport and the scissor to it.
    box: [4]i32,
    /// The scene's viewport as the scene gave it, scaled to the target's physical pixels and not clipped (x, y, width, height; may hang over the
    /// target's edge): for a size in pixels, such as metres per pixel with `SceneParams.proj_scale` and `viewport[3]`.
    viewport: [4]f32,
    /// The view-projection cropped to `box` (the one the scene's own draws used), so a world point lands where the scene's did.
    view_proj: [16]f32,
    /// The scene's depth (`depth_format`, reversed-Z: 0 far, 1 near), stored: sample it. Set only when some accepted effect of the scene returned
    /// `Needs.depth` (the depth is not kept for the others); null otherwise.
    depth: ?*sdl.SDL_GPUTexture,
    /// The occlusion map, when the scene asked for one (`Needs.occlusion`, `Scene3d.wet`); see `OcclusionPass`.
    occlusion: ?OcclusionPass,
    /// The output encoding of the target: 0 linear, 1 sRGB, 2 sRGB on the HDR world.
    encoding: f32,
    /// The scene's classic distance fog with `mode[2]` set to `encoding`.
    cfog: ClassicFog,
    lit: ?LitPass,
    fog: ?FogPass,
    /// The frame's effect storage (`PayloadWriter.storage`): every byte the frame's accepted effects appended, as a storage buffer for the
    /// vertex stage (`GRAPHICS_STORAGE_READ`). Null when none appended anything.
    effect_storage: ?*sdl.SDL_GPUBuffer,
    /// A 1 x 1 white texture and a nearest, clamped sampler: bind them where a shader's slot has nothing (a vertex-stage texture of an effect
    /// that has no map this frame) and for sampling `depth` unfiltered.
    solid: *sdl.SDL_GPUTexture,
    nearest: *sdl.SDL_GPUSampler,
    resolver: Resolver,
};

/// What `ensure` is given: the target formats the renderer has built its 3D pipelines for, by format slot (`PassParams.format_slot`: RGBA8, the swapchain's, the HDR world's;
/// `SDL_GPU_TEXTUREFORMAT_INVALID`: not built). Keep an effect's pipelines per format slot and rebuild a slot whose format changed (the swapchain's can).
pub const EnsureParams = hook.EnsureParams;
pub const EnsureFn = hook.EnsureFn;

/// A scene's per-effect record `accept` writes and `draw` reads back: the renderer keeps the bytes for the frame (16-byte aligned, a multiple of 16).
pub const PayloadWriter = hook.PayloadWriter;
pub const Error = hook.Error;
pub const AcceptError = hook.AcceptError;

/// The first record of `bytes` as a `T` (what one `PayloadWriter.put` of a `T` wrote).
pub const payloadAs = hook.payloadAs;

pub const VTable = struct {
    /// While composing (CPU only; no GPU object may be created): the scene's numbers in, the effect's record for this scene written with
    /// `PayloadWriter.put`. Returns what the draw needs, or null when the effect draws nothing in this scene (settings that cannot show).
    /// `settings` is the pointer of `SceneEffect.settings`, valid for this call only.
    /// A debug-only check compares `tag` with `SceneEffect.tag` (`typeTag` of the settings type) before the call.
    tag: usize,
    accept: *const fn (owner: *anyopaque, settings: *const anyopaque, scene: *const SceneParams, out: PayloadWriter) hook.AcceptError!?Needs,
    /// At the frame boundary, once per owner for each frame that has an accepted effect of it (and from `Drawer.prepareSceneEffect`):
    /// create the GPU objects for `EnsureParams.formats`. Runs inside `Boundary`, so creation is allowed.
    ensure: EnsureFn,
    /// After the scene's main pass, outside any pass, with the record `accept` wrote (it may run again for the same record when a frame is
    /// encoded more than once, as in `Drawer.warm`). Skip (draw nothing) when anything it needs is missing; never create.
    draw: *const fn (owner: *anyopaque, payload: []align(16) const u8, p: *const PassParams) void,
    /// Optional. Runs after opaque and masked draws, before blended draws, in the same open pass. Depth is attached
    /// and `p.depth` is null. Depth writes affect later draws and the stored depth used by soft particles and DOF.
    /// These draws are absent from the AO prepass, shadow maps and occlusion map. The scene's clipped viewport and
    /// scissor are set on entry. Bind your own pipeline and resources. Preserve the viewport and scissor or restore
    /// them to `p.box` with depth range 0..1. The renderer rebinds its pipeline and resources for subsequent scene draws.
    /// Use the supplied payload and pass as in `draw_in_pass`. Keep the pass open and create no GPU objects.
    draw_in_pass_opaque: ?*const fn (owner: *anyopaque, payload: []align(16) const u8, p: *const PassParams, pass: *sdl.SDL_GPURenderPass) void = null,
    /// Optional (null for an effect that samples the scene's depth): called inside the scene's main pass after the blended draws, with the same
    /// payload and `PassParams` (`depth` null: the depth is attached to the pass, loaded and tested against, not sampled), so a thin effect (rain
    /// streaks) costs no extra colour load and store on a tile GPU. Draw with the open `pass`; do not end it, do not begin another, create nothing.
    /// The viewport and scissor are the scene's (`PassParams.box`) already. As for the opaque hook, set your own pipeline and bindings
    /// and leave the viewport and scissor at their scene values. Both hooks can run again when a frame is encoded twice.
    draw_in_pass: ?*const fn (owner: *anyopaque, payload: []align(16) const u8, p: *const PassParams, pass: *sdl.SDL_GPURenderPass) void = null,
};

/// One effect of a scene (`Scene3d.effects`): the module's owner object (pipelines, textures, counters; one per module and effect type, shared
/// by every scene that uses it), the settings for this scene and the vtable.
pub const SceneEffect = struct {
    owner: *anyopaque,
    settings: *const anyopaque,
    /// `typeTag(T)` of the type `settings` points to; the renderer asserts it equals the vtable's (safe builds only).
    tag: usize,
    vtable: *const VTable,
};

/// A tag for a settings type, for `VTable.tag` and `SceneEffect.tag` (the shared kit's, `hook.typeTag`).
pub const typeTag = hook.typeTag;
