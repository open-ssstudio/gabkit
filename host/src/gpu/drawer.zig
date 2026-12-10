const image = @import("image.zig");
const std = @import("std");
const builtin = @import("builtin");
const hash = @import("gk_hash");
const host = @import("../../root.zig");
const sdl = host.sdl;
const ui = host.ui;
const dev_builtins = @import("../devtools/builtins.zig");
const dev_enabled = @import("host_options").agent_control;
const draw = ui.draw;
const atlas = @import("atlas.zig");
const batch = @import("batch.zig");
const pipeline = @import("pipeline.zig");
const softmask = @import("softmask.zig");
const uiparticles = @import("uiparticles.zig");
const postfx = @import("post.zig");
const framefx = @import("framefx.zig");
const lighting = @import("light.zig");
const preset = @import("preset.zig");
const materials = @import("materials.zig");
const builtin_shaders = @import("builtin_shaders.zig");
const s3 = @import("scene3d.zig");
const dev = @import("device.zig");
const profiler = @import("../profiler.zig");
const hostlog = @import("../log.zig");
const perf_hint = @import("../perf_hint.zig");

pub const Device = dev.Device;
pub const gpu_timing = dev.gpu_timing;
/// Present mode and NVIDIA clock while a GPU measurement is on (`gk-ctl get gpu` `present` and `clock`; docs/dev-loop.md "Measuring GPU time").
pub const gpu_clock = dev.clock;
/// The compose-window guard and the GPU counters (docs/host.md "No GPU work mid-frame").
pub const Guard = dev.Guard;
/// Failed GPU calls and device loss (docs/host.md "GPU failures and device loss").
pub const Health = dev.Health;
pub const isDeviceLoss = dev.isDeviceLoss;
pub const GpuCounters = dev.Counters;
pub const gpu_counters = &dev.counters;
pub const Texture = batch.Texture;
/// Post-processing (docs/host.md "Render targets and post-processing").
pub const PostQuality = postfx.Quality;
pub const PostConfig = postfx.Config;
pub const PostEffects = postfx.Effects;
pub const PostParams = postfx.Params;
pub const PostTonemap = postfx.Tonemap;
pub const PostPosterize = postfx.Posterize;
pub const PostGrain = postfx.Grain;
pub const PostWorldFormat = postfx.WorldFormat;
pub const PostFormatSupport = postfx.FormatSupport;
pub const post_max_mips = postfx.max_mips;
/// Graphics presets (docs/host.md "Graphics presets").
pub const GraphicsLevel = preset.Level;
pub const GraphicsSetting = preset.Setting;
pub const GraphicsPreset = preset.Preset;
/// What a preset does with shadow maps and blob shadows.
pub const ShadowsAndBlobs = preset.ShadowsAndBlobs;
/// 2D lighting (docs/host.md "2D lighting").
pub const LightQuality = lighting.Quality;
pub const LightConfig = lighting.Config;
pub const PointLight = lighting.PointLight;
pub const SpriteLight = lighting.SpriteLight;
pub const LightLayer = lighting.Layer;
pub const NormalLights = lighting.NormalLights;
pub const nearestLights = lighting.nearestLights;
pub const normalMaterial = lighting.normalMaterial;
pub const TextureOptions = struct {
    mips: bool = false,
    /// Hot reload (A3): the texture is always created as a deferred token (even outside the compose window), so a later
    /// `adoptReload` can swap its pixels, size and format without changing the handle the game holds. It exists after the
    /// next frame boundary (`warm` or a frame); until then it draws as a solid, like any texture requested mid-frame.
    reloadable: bool = false,
};
pub const RgbaPage = struct {
    pixels: []const u8,
    width: u32,
    height: u32,
    pitch: u32,
};
pub const Sprite = batch.Sprite;
/// Repeats and scrolls a sprite (`Sprite.tile`).
pub const Tile = batch.Tile;
/// Sprite materials (docs/host.md, "Sprite materials").
pub const Material = materials.Material;
pub const MaterialId = materials.MaterialId;
pub const MaterialDesc = materials.Desc;
pub const TintMode = materials.TintMode;
/// The material shader contract version registered shaders must have been compiled against.
pub const material_abi = materials.abi;
/// A UI node's material from its baked parameter block (docs/host.md, "Materials on UI nodes").
pub const materialFromBlock = materials.fromBlock;
/// A screen's materials for `UiLayer.materials` (docs/host.md, "Materials on UI nodes").
pub const UiMaterials = @import("ui_materials.zig").UiMaterials;
/// The first id `registerMaterial` hands out; lower ids are the built-ins.
pub const materials_first_custom = materials.first_custom;
/// Distinct materials one frame holds, the default included; a UI quad past them draws plain (docs/host.md, "Materials on UI nodes").
pub const max_frame_materials = materials.max_frame_materials;
pub const Blend = batch.Blend;
pub const Filter = batch.Filter;
pub const World = batch.World;
/// 2D shapes: `World.shape`, drawn after `Drawer.enableShapes` (docs/host.md, "2D shapes").
pub const shape2d = @import("shape2d.zig");
/// A 2D shape for `World.shape`.
pub const Shape = shape2d.Shape;
/// Beams, lightning bolts, aim lines and polylines: helpers that fill a slice with `Shape`s (docs/host.md, "Beams, lightning and polylines").
pub const beam2d = @import("beam2d.zig");
/// A glowing beam with running pulses.
pub const Beam = beam2d.Beam;
/// A lightning bolt that changes shape at a set rate.
pub const Bolt = beam2d.Bolt;
/// A dashed aim line with an optional target ring.
pub const AimLine = beam2d.AimLine;
/// A line through several points, with joins and a taper.
pub const Polyline = beam2d.Polyline;
/// 3D scenes (docs/3d.md "Renderer"): `Layer.scene3d`, `Drawer.loadMesh`, billboards and UI 3D views.
pub const Scene3d = s3.Scene3d;
pub const MeshId = s3.MeshId;
pub const Instance3d = s3.Instance;
pub const VatId = s3.VatId;
pub const VatInstance3d = s3.VatInstance;
pub const CastMask3d = s3.CastMask;
/// A coloured outline around an instance.
pub const Outline3d = s3.Outline;
/// A flat colour where an instance is hidden behind geometry.
pub const Silhouette3d = s3.Silhouette;
/// A soft ground ellipse under an instance.
pub const Blob3d = s3.Blob;
/// A soft ground ellipse at a world point (`Scene3d.blob_shadows`).
pub const BlobShadow3d = s3.BlobShadow;
pub const Billboard3d = s3.Billboard;
pub const Light3d = s3.Light;
pub const LightKind3d = s3.LightKind;
pub const Shadows3d = s3.Shadows;
pub const LightsHint3d = s3.LightsHint;
/// What `prepareOutline` builds ahead of the first frame.
pub const OutlineHint3d = s3.OutlineHint;
pub const Fog3d = s3.Fog3d;
pub const FogNoise3d = s3.FogNoise;
pub const FogModulation3d = s3.FogModulation;
pub const FogQuality3d = s3.FogQuality;
pub const FogHint3d = s3.FogHint;
pub const DistanceFog3d = s3.DistanceFog3d;
pub const DistanceFogCurve3d = s3.DistanceFogCurve;
pub const DistanceFogMetric3d = s3.DistanceFogMetric;
pub const FogState3d = s3.FogState;
pub const Ao3d = s3.Ao3d;
pub const AoQuality3d = s3.AoQuality;
pub const AoHint3d = s3.AoHint;
pub const Dof3d = s3.Dof3d;
pub const DofFocus3d = s3.DofFocus;
pub const DofLens3d = s3.DofLens;
pub const DofBand3d = s3.DofBand;
pub const DofPlane3d = s3.DofPlane;
pub const DofQuality3d = s3.DofQuality;
pub const DofHint3d = s3.DofHint;
pub const SoftHint3d = s3.SoftHint;
/// Wetness, puddles, ripples and the occlusion map (docs/3d.md "Wet surfaces and the occlusion map"): `Scene3d.wet`, `Instance3d.occluder`,
/// `Drawer.prepareOcclusion`, `Drawer.setMeshPorosity`. The streaks, splashes and lightning are `gk_env3d`'s `RainEffect`.
pub const Wet3d = s3.Wet3d;
pub const WetOcclusion3d = s3.WetOcclusion3d;
/// How much of the wet look a preset draws: `full` or `cheap` (`Wet3d.quality`).
pub const WetQuality3d = s3.WetQuality3d;
pub const OcclusionRefresh3d = s3.OcclusionRefresh3d;
pub const WetPuddles3d = s3.WetPuddles3d;
pub const WetStamp3d = s3.WetStamp3d;
pub const WetPool3d = s3.WetPool3d;
pub const BillboardMode = s3.BillboardMode;
/// Sprite cards and picking (docs/3d.md "Sprite cards"): the axes a billboard's quad is built on, and the CPU hit test that shares them.
pub const BillboardBasis3d = s3.BillboardBasis;
pub const BillboardAxes3d = s3.BillboardAxes;
pub const BillboardHit3d = s3.BillboardHit;
pub const PickOptions3d = s3.PickOptions;
pub const pickBillboards3d = s3.pickBillboards;
pub const pickBillboardsRay3d = s3.pickBillboardsRay;
pub const Lighting3d = s3.Lighting;
pub const Sun3d = s3.Sun;
pub const Ambient3d = s3.Ambient;
pub const Output3d = s3.Output;
pub const Clear3d = s3.Clear;
pub const View3d = s3.View;
pub const View3dCallback = s3.ViewCallback;
pub const MeshTextureResolver = s3.TextureResolver;
pub const Scene3dStats = s3.Stats;
/// The hooks the renderer offers environment modules (`gk_env3d`): a scene's `effects`, the types an effect reads and writes, and what its own
/// GPU code shares with the drawer (docs/3d.md "Environment module hooks").
pub const hooks3d = @import("hooks3d.zig");
pub const SceneEffect3d = hooks3d.SceneEffect;
/// The shared kit of the renderer's hooks, and the post-processing hook (docs/host.md "Post-processing hooks"): `PostParams.effects` lists
/// `PostEffect`s, which run by `PostStage` around the composite; `Drawer.preparePostEffect` builds what an effect draws with.
pub const hook = @import("hook.zig");
pub const hookpost = @import("hookpost.zig");
pub const hooklight = @import("hooklight.zig");
const LightHooks = @import("light_hooks.zig");
pub const LightContributor = hooklight.LightContributor;
pub const shadow2d = @import("defaults/shadow2d.zig");
pub const Occluder2d = shadow2d.Occluder2d;
/// The renderer's own bloom and depth of field, as post effects on the same hook (docs/host.md "The built-in bloom and depth of field"): what
/// `PostParams.bloom` and `Scene3d.dof` append, and what a game can build its own owner of to retune them or leave out to replace them.
pub const bloom_effect = @import("defaults/bloom.zig");
pub const dof_effect = @import("defaults/dof.zig");
/// The frame-level screen transition (docs/host.md "Frame transitions"): `Frame.frame_effects` lists `FrameEffect`s; the built-in `EdgeWipe`
/// is one, written against the public hook files like the built-in bloom.
pub const edgewipe_effect = @import("defaults/edgewipe.zig");
pub const FrameEffect = hookpost.FrameEffect;
pub const snapshot_slots = hookpost.snapshot_slots;
pub const PostEffect = hookpost.PostEffect;
pub const PostStage = hookpost.Stage;
/// A composite override (`PostParams.composite`, `Drawer.prepareComposite`): replaces the fused composite's draw (docs/host.md "Replace the composite").
pub const Composite = hookpost.Composite;
/// Example post effects (a shockwave and a scanline tint) written against the public hook files only.
pub const post_examples = @import("post_examples.zig");

/// What `Drawer.preparePostEffect` is told about the frames to come: the drawable's size in pixels the post targets are made for (0: none now).
pub const PostHint = struct { drawable: [2]u32 = .{ 0, 0 } };

/// What `Drawer.prepareFrameEffect` is told about the frames to come: the drawable's size in pixels the frame target is made for (0: none now),
/// and whether they go to a `render` target (`offscreen`: RGBA8) or to a window (`present`: the swapchain's format). `chain` is the most frame
/// effects a frame will list: the chain's partner target (about as big as the frame target) is made only for 2 or more.
pub const FrameHint = struct { drawable: [2]u32 = .{ 0, 0 }, offscreen: bool = false, chain: u8 = 1 };

const sprite_write = @import("sprites.zig");
/// One instanced sprite: 16 bytes, see `sprites.zig`.
pub const SpriteInstance = sprite_write.SpriteInstance;
/// Bulk writer for a `SpriteLayer`'s instances from columns of game data (docs/host.md "Writing instances in bulk").
pub const SpriteColumns = sprite_write.SpriteColumns;
pub const SpriteDefaults = sprite_write.SpriteDefaults;
pub const SpriteWrite = sprite_write.SpriteWrite;
pub const SpriteSplit = sprite_write.SpriteSplit;
pub const SpriteCounts = sprite_write.SpriteCounts;
pub const writeSprites = sprite_write.writeSprites;
pub const writeSpritesSplit = sprite_write.writeSpritesSplit;

/// One instanced particle, for `ParticleLayer`: a rotated, tinted, non-uniformly scaled sprite. Position is the
/// sprite's pivot anchor in layer units, and the quad is flipped, scaled and then rotated about it.
pub const ParticleInstance = extern struct {
    x: f32,
    y: f32,
    /// Horizontal scale, and vertical when `scale_y` is 0. Greater than zero.
    scale: f32,
    /// Radians, clockwise positive in y-down target pixels.
    rotation: f32 = 0,
    /// Index into the sheet's regions. The shader clamps it to `region_count - 1`.
    region: u16,
    /// Bit 0 mirrors around the anchor before the rotation, like `SpriteInstance.flip_x`.
    flags: u8 = 0,
    pad: u8 = 0,
    /// Straight RGBA, red in the low byte (`packColor`). The shader premultiplies it when the layer blend is
    /// premultiplied, then multiplies it by `ParticleLayer.tint`.
    tint: u32 = 0xffff_ffff,
    /// Vertical scale. 0 means the same as `scale`, so a zeroed record stays uniform; a negative value flips
    /// vertically.
    scale_y: f32 = 0,
    /// Bits 0..7: the per-instance amount 0..255 of a layer with a non-default `ParticleLayer.material`, the role
    /// `SpriteInstance.flash` plays for sprites (a material mixes it into its own amount). Ignored by the default
    /// shader. The other 24 bits are reserved and must be 0.
    reserved: u32 = 0,

    pub const flip_x: u8 = 1;

    pub fn packColor(c: draw.Color) u32 {
        return @as(u32, c.r) | @as(u32, c.g) << 8 | @as(u32, c.b) << 16 | @as(u32, c.a) << 24;
    }
};

comptime {
    if (@sizeOf(ParticleInstance) != 32) @compileError("sprite-particle.vert reads 32-byte instances");
}

/// A sprite texture array plus its region table, uploaded once by `Drawer.loadSpriteSheet`.
/// Treat it as opaque: the shader trusts `region_count` to match the buffer.
pub const SpriteSheet = struct {
    texture: Texture,
    regions: *sdl.SDL_GPUBuffer,
    region_count: u32,
};

/// Draws instances from the vertex shader, with no per-sprite CPU geometry.
pub const SpriteLayer = struct {
    sheet: SpriteSheet,
    instances: []const SpriteInstance,
    /// Layer units to target pixels: pixel = origin + p * scale. Camera pan and zoom need not dirty instances.
    origin: [2]f32 = .{ 0, 0 },
    scale: f32 = 1,
    /// Alpha family only: straight_alpha, premultiplied_alpha, additive, additive_premultiplied.
    blend: Blend = .premultiplied_alpha,
    filter: ?Filter = null,
    /// Whole layer, premultiplied when the blend is.
    tint: draw.Color = white,
    /// RGB mixed in by each instance's flash weight; alpha is ignored. With a material the weight is the material's
    /// per-instance amount instead and the colour is ignored.
    flash: draw.Color = white,
    /// The layer's material. The default draws the plain sprite shader; otherwise `SpriteInstance.flash` is the
    /// per-instance amount and the quads grow by `material.pad` texels. Alpha-family blends only.
    material: Material = .default,
    /// Round edges to target pixels like `Sprite.snap`.
    snap: bool = false,
    /// Advance it whenever instance contents change, including in place. Each of the three frame
    /// slots skips staging and copying while revision and slice identity match what it holds, so a
    /// missed bump can alternate old and new contents between frames; Debug fingerprints the
    /// instances and panics instead. The skip covers the leading sprite layers that carry one,
    /// up to `max_resident`, so put static layers before a per-frame layer with a null revision.
    revision: ?u64 = null,
};

/// Draws rotated, tinted particles from the vertex shader in one draw. Same fields as `SpriteLayer` except `flash`
/// and `revision`: particles change every frame, so the slice is staged whole each frame into its own buffer and
/// never skipped. One blend per layer: draw one layer per blend mode, in paint order.
pub const ParticleLayer = struct {
    sheet: SpriteSheet,
    instances: []const ParticleInstance,
    /// Layer units to target pixels: pixel = origin + p * scale.
    origin: [2]f32 = .{ 0, 0 },
    scale: f32 = 1,
    /// Alpha family only: straight_alpha, premultiplied_alpha, additive, additive_premultiplied.
    blend: Blend = .premultiplied_alpha,
    filter: ?Filter = null,
    /// Whole layer, premultiplied when the blend is; it multiplies each instance's tint.
    tint: draw.Color = white,
    /// Unrotated quads round their edges to target pixels like `SpriteLayer.snap`; rotated ones round the anchor.
    snap: bool = false,
    /// The layer's material (docs/host.md, "Sprite materials"): the built-ins and registered custom shaders draw
    /// particles as they draw sprites. `ParticleInstance.tint` is the source tint (the layer tint times it), the low
    /// byte of `ParticleInstance.reserved` is the per-instance amount that `SpriteInstance.flash` is for sprites, and
    /// the quads grow by `material.pad` texels. Alpha-family blends only, like `SpriteLayer.material`; the same
    /// errors (`UnknownMaterial`, `UnsupportedMaterialBlend`). UI effect nodes (`UiParticles`) always draw the default.
    material: Material = .default,
};

const black: draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
const white: draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
const max_dimension = std.math.maxInt(i31);
/// The most a sprite (cookie) light can brighten in an RGBA16F light target: whole steps of additive quads, one draw each.
const light_cookie_steps: f32 = 8;

/// The quads a sprite (cookie) light draws: one per whole step of its intensity plus the remainder under an HDR light target,
/// else one (the RGBA8 target clamps at 1). `grow` reserves exactly this per light; `lightPass` draws at most this many.
fn cookieQuads(intensity: f32, hdr: bool) usize {
    const clamped = @min(if (intensity > 0) intensity else 0, if (hdr) light_cookie_steps else 1);
    return @max(1, @as(usize, @intFromFloat(@ceil(clamped))));
}

const default_upload_bytes = 8 * 1024 * 1024;

pub const Options = struct {
    max_quads: u32 = 8192,
    upload_bytes: u32 = default_upload_bytes,
    max_uploads: u16 = 256,
    bitmap: atlas.Size = .{ .layers = 2 },
    sdf: atlas.Size = .{ .layers = 4 },
    /// Growth cap per glyph mode, below the device limit. Growth doubles the array and briefly keeps
    /// the old one alive, so peak memory is about 1.5x the new array.
    max_atlas_layers: u16 = 64,
    /// Default sprite and UI quad filter when no command override is supplied.
    linear: bool = false,
    /// Time this drawer's frames' GPU passes (docs/host.md "GPU pass timing"). Set it on the one drawer that presents the game's frames:
    /// the timing slots and statistics are process-wide, so a second drawer (a tool panel, an offscreen render) must leave it off.
    gpu_timing: bool = false,
    sdf_spread: f32 = 6,
    /// Override the device pixels per SDF texel carried by the glyph command.
    sdf_scale_override: ?f32 = null,
};

pub const Text = struct {
    engine: ui.text_api.Engine,
    uploads: []const ui.text_api.Upload,

    /// Call once after collecting every screen that shares this engine.
    pub fn capture(engine: ui.text_api.Engine) Text {
        return .{ .engine = engine, .uploads = engine.takeUploads() };
    }
};

pub const UiLayer = struct {
    commands: []const draw.Command,
    paint_table: []const draw.PaintEntry = &.{},
    /// Soft masks (`CommandList.mask_table`); a command's `mask` indexes it. Mask sprites come from `textures`.
    mask_table: []const draw.MaskEntry = &.{},
    /// The draw materials of the screen's material table (`UiMaterials.fill` of `CommandList.material_table`): a quad
    /// command's one-based `material` indexes it.
    /// A table with entries makes the layer prepare fresh each frame, and the layer is never the cached first layer. Read
    /// while the frame is prepared, so the contents may change every frame (docs/host.md "Materials on UI nodes").
    materials: []const Material = &.{},
    textures: []const ?Texture = &.{},
    /// Optional entry for each command. Null uses Options.linear. Glyphs select their own filter.
    filters: []const ?Filter = &.{},
    /// Device pixels per canvas pixel when sdf_scale_override is set.
    canvas_scale: f32 = 1,
    /// In the first layer, reuse geometry while this revision and the layer's slice identities
    /// match. Change the revision whenever command, texture table or filter contents change,
    /// including when repurposing the same backing storage. Debug also fingerprints the full
    /// command list. ReleaseSafe and other release modes check slice identities and hash textures
    /// and filters. A missed bump can draw stale geometry. Null always prepares fresh geometry.
    revision: ?u64 = null,
    /// Commands changed since revision -% 1 in the first layer, as reported by Screen.collect.
    /// Leave null for a rebuild or a change to shared textures or filters.
    patched: ?ui.emit.Cache.Span = null,
    /// This frame's instances for the `.particles` commands (UI effect nodes, docs/host.md "UI particles"), sorted by
    /// `node` (`gk_ui_fx.Fx.batches` is). Null or empty for a layer with none; those are the only kinds the first-layer
    /// geometry cache serves: a layer with any entry is prepared fresh each frame, because its particle runs change
    /// every frame. A game with no live particles this frame passes an empty slice and keeps the cache.
    particles: ?[]const UiParticles = null,
    /// Whether `commands` holds a `view3d` command (`CommandList.has_view3d`). Null: unknown, and the drawer scans the
    /// commands itself (every frame a 3D view is registered). Set it from the command list to skip those scans.
    has_view3d: ?bool = null,

    /// Whether `particles` lists anything: null and empty both mean no particle runs this frame.
    pub fn hasParticles(layer: UiLayer) bool {
        return if (layer.particles) |list| list.len != 0 else false;
    }

    /// Whether `materials` lists anything.
    pub fn hasMaterials(layer: UiLayer) bool {
        return layer.materials.len != 0;
    }
};

/// The instances of one UI effect node and blend for a frame: a `.particles` command draws every entry whose `node`
/// is its own, in list order, at the command's place in draw order (clip, mask and paint pose included).
pub const UiParticles = struct {
    /// The node's tree index, `draw.Particles.node`.
    node: u32,
    sheet: SpriteSheet,
    blend: Blend = .premultiplied_alpha,
    filter: ?Filter = null,
    /// In the node's local space: canvas pixels from the node's rectangle centre, `sheet`-sized as a `ParticleLayer`'s
    /// instances are (scale 1 = the region's texels). The drawer places them with the command's affine.
    instances: []const ParticleInstance,
};

/// A layer that code outside the drawer records and draws, so the drawer depends on none of it. The only user is
/// `host.efk` (Effekseer, built with `.effekseer = true`; see `docs/effects.md`), which makes one with
/// `Manager.externalLayer`; a frame with no external layer pays nothing for it. For each distinct `owner` the frame
/// calls `vtable.prepare` once on the frame's command buffer, outside any render pass and before the first pass, with
/// the bit of every `layer` that owner has in the frame set in `layer_mask`. A window frame acquires its swapchain
/// texture first and, if it then cannot draw (the texture is unavailable, or `prepare` fails), still submits the command
/// buffer, so what was recorded runs. `vtable.finish` follows with whether the command buffer was submitted: when it was
/// not (an error before submit, or a cancelled warm-up), the owner must forget what it recorded as resident.
/// `vtable.draw` runs where the layer sits, inside a pass of command buffer `cmd` whose colour format is `target_format`,
/// and returns its draw count. It leaves its own pipelines and buffers bound; the drawer rebinds what it needs.
pub const ExternalLayer = struct {
    /// Identity of the owner: layers with the same `owner` are prepared together.
    owner: *anyopaque,
    /// The owner's layer number 0..31.
    layer: u5 = 0,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Called once per owner before the frame's command buffer is acquired (and so before `prepare`): create every
        /// GPU texture or buffer the frame's `prepare` will need, because creating a texture is not done while a command
        /// buffer is recording (see docs/host.md, "No GPU work mid-frame").
        reserve: *const fn (owner: *anyopaque) hook.Error!void,
        prepare: *const fn (owner: *anyopaque, cmd: *sdl.SDL_GPUCommandBuffer, layer_mask: u32) hook.Error!void,
        finish: *const fn (owner: *anyopaque, submitted: bool) void,
        draw: *const fn (owner: *anyopaque, cmd: *sdl.SDL_GPUCommandBuffer, pass: *sdl.SDL_GPURenderPass, layer: u5, target_format: sdl.SDL_GPUTextureFormat) hook.Error!u32,
        /// When set, runs in place of `reserve` after the frame slot has been waited. Warm-up can encode these staged contents more than once.
        reserve_frame: ?*const fn (owner: *anyopaque, frame: ReserveFrame) hook.Error!void = null,
    };

    /// What `VTable.reserve_frame` gets: the drawer's device, its identity (compare it with the one the owner was bound
    /// to) and the frame slot whose fence has been waited.
    pub const ReserveFrame = struct {
        device: *sdl.SDL_GPUDevice,
        drawer_id: DrawerId,
        slot: usize,
    };
};

/// A drawer's identity (`Drawer.id`): handed out by `Drawer.init` from a process-wide counter, never reused within a
/// process run, so an owner can tell which drawer calls it without holding a pointer to it.
pub const DrawerId = enum(u64) {
    _,

    var next: std.atomic.Value(u64) = .init(0);

    fn fresh() DrawerId {
        return @enumFromInt(next.fetchAdd(1, .monotonic) + 1);
    }
};

pub const Layer = union(enum) {
    ui: UiLayer,
    world: []const World,
    sprites: SpriteLayer,
    particles: ParticleLayer,
    external: ExternalLayer,
    /// Switch to this target. Null loads its existing contents. Later layers use its pixel coordinates.
    offscreen: struct { target: Offscreen, clear: ?draw.Color = black },
    /// Resume drawing to the primary target, preserving earlier primary layers.
    main,
    /// Start the post-processed world: the layers after this one draw into the drawer's world target (the drawable's size
    /// times the tier's scale, cleared to `Frame.clear`) until the matching `post`. Needs `enablePost`; with post off
    /// (never enabled, or tier `.off`) and no lights layer is in the bracket it does nothing and the layers draw straight to
    /// the primary target. A bracket with a lit group runs with post off too (a world target and a neutral composite).
    post_world,
    /// End the post-processed world: bloom, then one pass that composites the world target through the grade, vignette and
    /// flash onto the primary target, opaque. The layers after it draw on top, crisp, in the same pass. Needs a
    /// preceding `post_world`; does nothing when post is off and the bracket has no lights.
    post: postfx.Params,
    /// The frame's lights (docs/host.md "2D lighting"): the light target is cleared to the ambient colour and the lights
    /// are drawn into it before the world pass. The layer's place in the bracket is where the multiply happens: the layers
    /// before it are lit, the layers after it (sparks, projectiles, Effekseer fire, damage numbers) draw unlit on the lit
    /// world, so they keep their colour and still bloom. Goes inside a `post_world` ... `post` bracket, once per frame
    /// (`error.LightsNotInPost`, `LightsRepeated`). Needs `enableLighting`; with lighting never enabled it does nothing, and
    /// at tier `.off` it is validated like at every tier but draws nothing. The bracket then needs no post tier: lighting
    /// alone is enough: with post off the lit world draws straight to the output (no world target pass, no composite).
    lights: lighting.Layer,
    /// A 3D scene (docs/3d.md "Renderer"): earlier layers on this target draw under it, later ones over it. It breaks the
    /// pass, clears depth, draws with a depth test inside its viewport and resumes the target with no depth test.
    /// Works on the primary target, inside `post_world`, and after `offscreen`.
    scene3d: s3.Scene3d,
};

pub const Frame = struct {
    layers: []const Layer = &.{},
    // Existing single-screen callers can still set the UI layer and surrounding world commands here.
    below_ui: []const World = &.{},
    ui_commands: []const draw.Command = &.{},
    ui_paint_table: []const draw.PaintEntry = &.{},
    ui_mask_table: []const draw.MaskEntry = &.{},
    ui_materials: []const Material = &.{},
    ui_textures: []const ?Texture = &.{},
    ui_canvas_scale: f32 = 1,
    above_ui: []const World = &.{},
    text: ?Text = null,
    clear: draw.Color = black,
    /// Optional caller clock and per-submit CPU timing output, in nanoseconds.
    profile: ?*Profile = null,
    /// The frame-level effects (docs/host.md "Frame transitions"), run after the last layer on the whole picture by `order`, then position. With
    /// an empty list the frame has no frame target, no pass and no digest value. Prepare each owner with `Drawer.prepareFrameEffect`.
    frame_effects: []const FrameEffect = &.{},

    /// True when a particle layer draws a non-default material: the only frames that need the particle-material pipelines.
    /// True when a UI layer with a material table has a glyph that draws with a material. Read only until the text material
    /// pipelines exist.
    fn hasMaterialText(frame: Frame) bool {
        for (frame.layers) |layer| switch (layer) {
            .ui => |display| if (display.hasMaterials() and materialGlyphIn(display.commands)) return true,
            else => {},
        };
        return frame.ui_materials.len != 0 and materialGlyphIn(frame.ui_commands);
    }

    fn materialGlyphIn(commands: []const draw.Command) bool {
        for (commands) |*cmd| if (cmd.* == .glyph and cmd.glyph.material != 0) return true;
        return false;
    }

    fn hasMaterialParticles(frame: Frame) bool {
        for (frame.layers) |layer| switch (layer) {
            .particles => |particles| if (particles.material.id != .default) return true,
            else => {},
        };
        return false;
    }

    /// True when a UI layer carries a mask table.
    fn hasMasks(frame: Frame) bool {
        if (frame.ui_mask_table.len != 0) return true;
        for (frame.layers) |layer| switch (layer) {
            .ui => |display| if (display.mask_table.len != 0) return true,
            else => {},
        };
        return false;
    }

    /// A masked UI layer that also lists particle batches: the only frames that can draw a masked particle run (a
    /// superset: the layer's particle nodes need not be the masked ones).
    fn hasMaskedParticles(frame: Frame) bool {
        for (frame.layers) |layer| switch (layer) {
            .ui => |display| if (display.mask_table.len != 0 and display.hasParticles()) return true,
            else => {},
        };
        return false;
    }

    /// A masked UI layer that also has a material table: the only frames that can draw a UI material under a mask (a
    /// superset: the layer's material nodes need not be the masked ones).
    fn hasMaskedMaterials(frame: Frame) bool {
        for (frame.layers) |layer| switch (layer) {
            .ui => |display| if (display.mask_table.len != 0 and display.hasMaterials()) return true,
            else => {},
        };
        return false;
    }

    /// True when a layer is a `scene3d`.
    fn hasScene3d(frame: Frame) bool {
        for (frame.layers) |layer| if (layer == .scene3d) return true;
        return false;
    }

    fn orderedLayers(frame: Frame, legacy: *[3]Layer) ![]const Layer {
        if (frame.layers.len != 0) {
            if (frame.below_ui.len != 0 or frame.ui_commands.len != 0 or
                frame.ui_paint_table.len != 0 or frame.ui_mask_table.len != 0 or frame.ui_materials.len != 0 or frame.ui_textures.len != 0 or frame.ui_canvas_scale != 1 or frame.above_ui.len != 0) return error.MixedFrameLayers;
            return frame.layers;
        }
        legacy.* = .{
            .{ .world = frame.below_ui },
            .{ .ui = .{
                .commands = frame.ui_commands,
                .paint_table = frame.ui_paint_table,
                .mask_table = frame.ui_mask_table,
                .materials = frame.ui_materials,
                .textures = frame.ui_textures,
                .canvas_scale = frame.ui_canvas_scale,
            } },
            .{ .world = frame.above_ui },
        };
        return legacy;
    }
};

pub const WarmOptions = struct {
    /// Preparation and clip size for the primary passes. Defaults to the window's drawable size
    /// when `window` is set, else 1.
    width: ?u32 = null,
    height: ?u32 = null,
    /// Optional persistent offscreen target. Warm overwrites its contents.
    target: ?Offscreen = null,
    /// Representative boot frame. Warm renders its offscreen layers into their actual targets.
    frame: ?Frame = null,
    /// Claimed window, used to warm its swapchain pipeline set and initialize drawable metrics.
    window: ?*sdl.SDL_Window = null,
    /// Swapchain format for warm without a window. Null reuses any previously created set.
    swapchain_format: ?sdl.SDL_GPUTextureFormat = null,
    /// Minimum distinct textures per command buffer, including render targets.
    /// Null budgets for the boot frame's textures, atlas arrays, solid, and spare entries.
    textures: ?usize = null,
    /// Minimum distinct render targets per Vulkan command buffer. Null adds one spare to the boot frame.
    render_targets: ?usize = null,
};

pub const Profile = struct {
    clock: ?*const fn () u64 = null,
    on_stage: ?*const fn (Stage) void = null,
    times: Times = .{},

    pub const Stage = enum { setup, prepare, staging, acquire, encode, submit, outside };

    pub const Times = struct {
        setup: u64 = 0,
        prepare: u64 = 0,
        staging: u64 = 0,
        acquire: u64 = 0,
        encode: u64 = 0,
        submit: u64 = 0,
    };

    fn begin(profile: ?*Profile, stage: Stage) u64 {
        const p = profile orelse return 0;
        const now = if (p.clock) |clock| clock() else 0;
        if (p.on_stage) |onStage| onStage(stage);
        return now;
    }

    fn mark(profile: ?*Profile, comptime stage: Stage, next: Stage, from: u64) u64 {
        const end = begin(profile, next);
        if (profile) |p| @field(p.times, @tagName(stage)) = end -| from;
        return end;
    }
};

/// A call that blocks in the swapchain acquire or the submit that presents (vsync, the compositor or GPU back-pressure). It
/// gets its own timeline zone and `dev.counters.present_wait_ns`, so the profiler reports idle time apart from work. Window
/// frames only: an offscreen render never presents.
const PresentWait = struct {
    zone: profiler.Scoped,
    start: u64,
    /// The performance hint session's own start, 0 without one (`perf_hint.stamp`): the wait is not CPU work.
    hint: u64,

    inline fn begin() PresentWait {
        return .{
            .zone = profiler.zone(profiler.present_wait_zone),
            .start = if (profiler.enabled) profiler.nowNs() else 0,
            .hint = perf_hint.stamp(),
        };
    }

    inline fn end(wait: PresentWait) void {
        wait.zone.end();
        if (profiler.enabled) dev.bump(&dev.counters.present_wait_ns, profiler.nowNs() -| wait.start);
        perf_hint.noteSince(wait.hint);
    }
};

/// The caller's profile, or one on the host clock when the profiler is on, so every present reports its stage times.
fn ownProfile(frame: Frame, own: *Profile) ?*Profile {
    return frame.profile orelse if (profiler.enabled) own else null;
}

const VertexRange = struct {
    begin: usize,
    end: usize,

    fn bytes(range: VertexRange, vertices: []const batch.Vertex) []const u8 {
        return std.mem.sliceAsBytes(vertices[range.begin..range.end]);
    }
};

const slot_count = 3;
comptime {
    std.debug.assert(s3.slots == slot_count);
    std.debug.assert(gpu_timing.slots == slot_count);
}
// Vulkan: a readback or atlas copy can acquire before SDL's next submit recycles the frame buffers.
// Metal's fence wait does not recycle, so a GPU-bound ring can hold all slots plus the new buffer;
// one more acquire doubles its pool (2, 4, 8) and leaves spares for a copy.
const warm_depth_vulkan = slot_count + 1;
const warm_depth_metal = slot_count + 2;
const warm_pool_metal = 8;

const StagedAtlas = struct {
    staging: *sdl.SDL_GPUTransferBuffer,
    regions: []const atlas.Region,
    scratch_texture: ?*sdl.SDL_GPUTexture = null,
};

const WarmTracking = struct {
    // True for attachments and upload destinations already tracked by the warm commands.
    textures: std.AutoHashMapUnmanaged(*sdl.SDL_GPUTexture, bool) = .empty,
    temporary: std.ArrayList(*sdl.SDL_GPUTexture) = .empty,
    extra_targets: []const *sdl.SDL_GPUTexture = &.{},
    swapchain_target: ?*sdl.SDL_GPUTexture = null,
    hdr_target: ?*sdl.SDL_GPUTexture = null,

    fn init(drawer: *Drawer, options: WarmOptions, frame: Frame, target: Target, uploads: StagedAtlas, format: sdl.SDL_GPUTextureFormat) !WarmTracking {
        const device = drawer.device;
        const a = drawer.allocator;
        var tracking: WarmTracking = .{};
        errdefer tracking.deinit(drawer);

        try tracking.textures.put(a, target.texture.?, true);
        var targets: usize = 1;
        for (drawer.passes.items) |pass| if (pass.offscreen) |offscreen| {
            const entry = try tracking.textures.getOrPut(a, offscreen.texture);
            if (!entry.found_existing) targets += 1;
            entry.value_ptr.* = true;
        };
        // The world target and the bloom levels are attachments too.
        for (drawer.passes.items) |pass| if (drawer.postAttachment(pass)) |texture| {
            const entry = try tracking.textures.getOrPut(a, texture);
            if (!entry.found_existing) targets += 1;
            entry.value_ptr.* = true;
        };
        try tracking.textures.put(a, drawer.solid.?.handle, false);
        if (drawer.solid_array) |texture| try tracking.textures.put(a, texture.handle, false);
        var unallocated_arrays: usize = 0;
        for (drawer.arrays) |array| {
            if (array.handle) |handle| {
                try tracking.textures.put(a, handle, false);
            } else {
                unallocated_arrays += 1;
            }
        }
        var legacy: [3]Layer = undefined;
        for (try frame.orderedLayers(&legacy)) |layer| switch (layer) {
            .world => |commands| for (commands) |command| {
                if (command == .sprite) try tracking.addSample(drawer, command.sprite.texture);
            },
            .sprites => |sprites| try tracking.addSample(drawer, sprites.sheet.texture),
            .particles => |particles| try tracking.addSample(drawer, particles.sheet.texture),
            .ui => |display| for (display.textures) |texture| {
                if (texture) |sample| try tracking.addSample(drawer, sample);
            },
            .post => |p| if (p.grade.lut) |lut| try tracking.addSample(drawer, lut),
            .lights => |l| for (l.sprites) |sprite| try tracking.addSample(drawer, sprite.texture),
            .scene3d => |scene| for (scene.billboards) |b| try tracking.addSample(drawer, b.texture),
            .offscreen, .main, .external, .post_world => {},
        };
        // The scratch upload, if used, occupies one of the spare entries.
        const texture_budget = options.textures orelse try std.math.add(usize, tracking.textures.count(), unallocated_arrays + 4);
        if (uploads.scratch_texture) |scratch| try tracking.textures.put(a, scratch, true);

        if (format != dev.rgba and format != sdl.SDL_GPU_TEXTUREFORMAT_INVALID) {
            if (drawer.warm_swapchain_target == null or drawer.warm_swapchain_format != format) {
                const next = try device.image(1, 1, 1, format, sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET, false);
                if (drawer.warm_swapchain_target) |old| sdl.SDL_ReleaseGPUTexture(device.handle, old);
                drawer.warm_swapchain_target = next;
                drawer.warm_swapchain_format = format;
            }
            tracking.swapchain_target = drawer.warm_swapchain_target;
            try tracking.textures.put(a, tracking.swapchain_target.?, true);
        }
        // The HDR pipelines bind on a 1 x 1 RGBA16F target of their own, like the swapchain set above.
        if (drawer.hdr_ready) {
            if (drawer.warm_hdr_target == null)
                drawer.warm_hdr_target = try device.image(1, 1, 1, postfx.hdr_format, sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET, false);
            tracking.hdr_target = drawer.warm_hdr_target;
            try tracking.textures.put(a, tracking.hdr_target.?, true);
        }

        if (!device.metal) {
            const target_budget = options.render_targets orelse try std.math.add(usize, targets, 1);
            const extra = target_budget -| (targets + @intFromBool(tracking.swapchain_target != null));
            try drawer.warm_targets.ensureTotalCapacityPrecise(a, extra);
            while (drawer.warm_targets.items.len < extra) {
                drawer.warm_targets.appendAssumeCapacity(try device.image(1, 1, 1, dev.rgba, sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET, false));
            }
            tracking.extra_targets = drawer.warm_targets.items[0..extra];
            for (tracking.extra_targets) |attachment| try tracking.textures.put(a, attachment, true);
        }

        const missing = texture_budget -| tracking.textures.count();
        try tracking.temporary.ensureTotalCapacityPrecise(a, missing);
        if (missing != 0 and !device.metal) try waitIdle(device);
        for (0..missing) |i| {
            tracking.temporary.appendAssumeCapacity(try device.image(1, 1, 1, dev.rgba, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, false));
            // Vulkan submits a layout transition for each new sampled texture. With a claimed
            // window it leaves those buffers pending until present or a wait.
            if (!device.metal and ((i + 1) % warm_depth_vulkan == 0 or i + 1 == missing)) try waitIdle(device);
        }
        return tracking;
    }

    fn addSample(tracking: *WarmTracking, drawer: *const Drawer, texture: Texture) !void {
        if (texture.owner) |owner| if (owner != drawer.device.handle) return error.WrongDevice;
        const entry = try tracking.textures.getOrPut(drawer.allocator, drawer.resolve(texture.handle));
        if (!entry.found_existing) entry.value_ptr.* = false;
    }

    fn deinit(tracking: *WarmTracking, drawer: *Drawer) void {
        for (tracking.temporary.items) |texture| sdl.SDL_ReleaseGPUTexture(drawer.device.handle, texture);
        tracking.temporary.deinit(drawer.allocator);
        tracking.textures.deinit(drawer.allocator);
        tracking.* = .{};
    }

    fn waitIdle(device: Device) !void {
        if (!device.waitIdle()) return error.GpuWait;
    }

    fn loadPass(cmd: *sdl.SDL_GPUCommandBuffer, texture: *sdl.SDL_GPUTexture) !*sdl.SDL_GPURenderPass {
        return sdl.SDL_BeginGPURenderPass(cmd, &.{
            .texture = texture,
            .load_op = sdl.SDL_GPU_LOADOP_LOAD,
            .store_op = sdl.SDL_GPU_STOREOP_STORE,
        }, 1, null) orelse error.GpuRenderPass;
    }

    fn encode(tracking: WarmTracking, drawer: *Drawer, cmd: *sdl.SDL_GPUCommandBuffer, target: Target) !void {
        {
            const pass = try loadPass(cmd, target.texture.?);
            defer sdl.SDL_EndGPURenderPass(pass);
            // SDL tracks these resources on bind, before any draw or descriptor update.
            drawer.pipelines.bindAll(pass);
            // The built-in effects' pipelines (RGBA8 slot here, the HDR slot in the HDR pass below), then the registered game effects'.
            drawer.builtin.bloom.bindAll(pass, hook.slot_rgba8);
            drawer.builtin.dof.bindAll(pass, hook.slot_rgba8);
            drawer.ffx.copy.bindAll(pass, hook.slot_rgba8);
            try drawer.warmEffects(pass, dev.rgba, hook.slot_rgba8);
            const solid = drawer.solid.?.handle;
            for (drawer.samplers) |sampler|
                sdl.SDL_BindGPUFragmentSamplers(pass, 0, &.{ .texture = solid, .sampler = sampler }, 1);
            var textures = tracking.textures.iterator();
            while (textures.next()) |entry| {
                if (!entry.value_ptr.* and entry.key_ptr.* != solid)
                    sdl.SDL_BindGPUFragmentSamplers(pass, 0, &.{ .texture = entry.key_ptr.*, .sampler = drawer.samplers[0] }, 1);
            }
            for (tracking.temporary.items) |texture|
                sdl.SDL_BindGPUFragmentSamplers(pass, 0, &.{ .texture = texture, .sampler = drawer.samplers[0] }, 1);
        }
        for (tracking.extra_targets) |texture| sdl.SDL_EndGPURenderPass(try loadPass(cmd, texture));
        if (tracking.swapchain_target) |texture| {
            const pass = try loadPass(cmd, texture);
            defer sdl.SDL_EndGPURenderPass(pass);
            drawer.swapchain_pipelines.bindAll(pass);
            drawer.ffx.copy.bindAll(pass, hook.slot_swapchain);
            try drawer.warmEffects(pass, drawer.warm_swapchain_format, hook.slot_swapchain);
        }
        if (tracking.hdr_target) |texture| {
            const pass = try loadPass(cmd, texture);
            defer sdl.SDL_EndGPURenderPass(pass);
            drawer.hdr_pipelines.bindAll(pass);
            drawer.builtin.bloom.bindAll(pass, hook.slot_hdr);
            drawer.builtin.dof.bindAll(pass, hook.slot_hdr);
            try drawer.warmEffects(pass, postfx.hdr_format, hook.slot_hdr);
        }
    }
};

const VertexRanges = struct {
    // Each fenced slot can accumulate one patch per frame before reuse, plus the live suffix.
    items: [slot_count + 1]VertexRange = undefined,
    len: usize = 0,

    fn include(ranges: *VertexRanges, range: VertexRange) void {
        if (range.begin == range.end) return;
        var merged = range;
        var i: usize = 0;
        while (i < ranges.len) {
            const other = ranges.items[i];
            if (merged.begin <= other.end and other.begin <= merged.end) {
                merged = .{ .begin = @min(merged.begin, other.begin), .end = @max(merged.end, other.end) };
                ranges.len -= 1;
                ranges.items[i] = ranges.items[ranges.len];
            } else i += 1;
        }
        std.debug.assert(ranges.len < ranges.items.len);
        ranges.items[ranges.len] = merged;
        ranges.len += 1;
    }
};

/// Per-slot upload staging beside a GPU storage buffer that grows to a power of two at frame boundaries.
const StorageBuffer = struct {
    staging: ?*sdl.SDL_GPUTransferBuffer = null,
    buffer: ?*sdl.SDL_GPUBuffer = null,
    capacity: usize = 0,

    /// Returns true when the buffers were replaced, which discards what the GPU buffer held.
    fn reserve(storage: *StorageBuffer, device: Device, count: usize, stride: usize) !bool {
        if (storage.capacity >= count) return false;
        const capacity = std.math.ceilPowerOfTwoAssert(usize, count);
        const bytes = std.math.cast(u32, capacity * stride) orelse return error.StorageSize;
        const staging = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, bytes);
        errdefer sdl.SDL_ReleaseGPUTransferBuffer(device.handle, staging);
        const gpu = try buffer(device, sdl.SDL_GPU_BUFFERUSAGE_GRAPHICS_STORAGE_READ, bytes);
        storage.release(device);
        storage.* = .{ .staging = staging, .buffer = gpu, .capacity = capacity };
        return true;
    }

    fn release(storage: StorageBuffer, device: Device) void {
        if (storage.staging) |transfer| sdl.SDL_ReleaseGPUTransferBuffer(device.handle, transfer);
        if (storage.buffer) |gpu| sdl.SDL_ReleaseGPUBuffer(device.handle, gpu);
    }

    /// Releases the buffers (SDL frees them once the GPU is done with them) and returns the bytes held; the next
    /// `reserve` makes them again.
    fn trim(storage: *StorageBuffer, device: Device, stride: usize) usize {
        const held = 2 * storage.capacity * stride;
        storage.release(device);
        storage.* = .{};
        return held;
    }

    fn stage(storage: StorageBuffer, device: Device, offset: usize, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        const raw = sdl.SDL_MapGPUTransferBuffer(device.handle, storage.staging, false) orelse return error.TransferMap;
        const memory: [*]u8 = @ptrCast(raw);
        @memcpy(memory[offset..][0..bytes.len], bytes);
        sdl.SDL_UnmapGPUTransferBuffer(device.handle, storage.staging);
    }
};

/// Sprite layers per frame that a slot can recognise as already resident.
pub const max_resident = 8;

const Slot = struct {
    staging: ?*sdl.SDL_GPUTransferBuffer = null,
    vertices: ?*sdl.SDL_GPUBuffer = null,
    fence: ?*sdl.SDL_GPUFence = null,
    prefix_uploaded: bool = false,
    dirty_vertices: VertexRanges = .{},
    paint: StorageBuffer = .{},
    paint_revision: ?u64 = null,
    instances: StorageBuffer = .{},
    /// Particle layers' 32-byte records, restaged every frame.
    particles: StorageBuffer = .{},
    /// Layers whose instances the GPU buffer holds, in order; empty when unknown.
    resident: [max_resident]struct { revision: u64, instances: []const SpriteInstance, fingerprint: if (check_revision) u64 else void } = undefined,
    resident_len: usize = 0,
    /// Profiler: when the fence was armed and whether its signal was already counted (`host.profiler`).
    submitted_ns: u64 = 0,
    observed: bool = true,
    /// Per-pass GPU timing: the timing slot this slot's last frame recorded into, until its results are read (`gpu_timing.collect`).
    timing: ?u8 = null,

    /// Stores the fence of a submit; the profiler times the GPU from here.
    fn arm(slot: *Slot, fence: *sdl.SDL_GPUFence) void {
        slot.fence = fence;
        if (profiler.enabled) {
            slot.submitted_ns = profiler.nowNs();
            slot.observed = false;
        }
    }

    /// Profiler only: counts the submit-to-signal time of a fence seen signalled, without blocking.
    fn observe(slot: *Slot, device: Device) void {
        if (!profiler.enabled or slot.observed) return;
        const fence = slot.fence orelse return;
        if (!sdl.SDL_QueryGPUFence(device.handle, fence)) return;
        slot.record(profiler.nowNs());
    }

    /// Reads the frame's per-pass timestamps once its fence is seen signalled, without blocking.
    fn observeTiming(slot: *Slot, device: Device) void {
        const index = slot.timing orelse return;
        const fence = slot.fence orelse {
            slot.timing = null;
            return;
        };
        if (!sdl.SDL_QueryGPUFence(device.handle, fence)) return;
        gpu_timing.collect(index);
        slot.timing = null;
    }

    fn record(slot: *Slot, now: u64) void {
        slot.observed = true;
        dev.bump(&dev.counters.gpu_latency_ns, now -| slot.submitted_ns);
        dev.bump(&dev.counters.gpu_samples, 1);
    }

    fn wait(slot: *Slot, device: Device) !void {
        if (slot.fence) |fence| {
            slot.observe(device);
            const blocked_from = if (profiler.enabled) profiler.nowNs() else 0;
            if (!device.waitFence(fence)) return error.GpuWait;
            if (slot.timing) |index| {
                gpu_timing.collect(index);
                slot.timing = null;
            }
            if (profiler.enabled) {
                const now = profiler.nowNs();
                dev.bump(&dev.counters.fence_wait_ns, now -| blocked_from);
                if (!slot.observed) slot.record(now);
            }
            sdl.SDL_ReleaseGPUFence(device.handle, fence);
            slot.fence = null;
        }
    }
};

const QueuedUpload = struct {
    upload: ui.text_api.Upload,
    info: ui.text_api.AtlasInfo,
    start: usize,
};

const UploadCursor = struct {
    item: usize = 0,
    x: u32 = 0,
    y: u32 = 0,
};

const SpriteDraw = struct {
    layer: SpriteLayer,
    /// First instance in the slot's instance buffer.
    base: u32,
};

const ParticleDraw = struct {
    layer: ParticleLayer,
    /// First record in the slot's particle buffer.
    base: u32,
};

/// Layout of the `Layer` block in sprite-instanced.vert and sprite-particle.vert.
const SpriteUniform = extern struct {
    view: [4]f32,
    sheet: [4]f32,
    tint: [4]f32,
    flash: [4]f32,
    counts: [4]u32,
};

const Target = struct {
    texture: ?*sdl.SDL_GPUTexture = null,
    width: u32,
    height: u32,
    window: ?*sdl.SDL_Window = null,
    scratch: bool = false,
    format: sdl.SDL_GPUTextureFormat = dev.rgba,
    /// The texture's size when it differs from `width` x `height`, the logical size layers draw in (the world target
    /// of a tier below scale 1). Zero: the same.
    pw: u32 = 0,
    ph: u32 = 0,

    fn physW(t: Target) u32 {
        return if (t.pw != 0) t.pw else t.width;
    }

    fn physH(t: Target) u32 {
        return if (t.ph != 0) t.ph else t.height;
    }

    /// `clip` in logical pixels as a scissor in the texture's pixels, rounded outwards.
    fn scissor(t: Target, clip: batch.Clip) batch.Clip {
        if (t.pw == 0 and t.ph == 0) return clip;
        const w: i64 = t.width;
        const h: i64 = t.height;
        const pw: i64 = t.physW();
        const ph: i64 = t.physH();
        return .{
            .left = @intCast(@divFloor(@as(i64, clip.left) * pw, w)),
            .top = @intCast(@divFloor(@as(i64, clip.top) * ph, h)),
            .right = @intCast(@min(pw, @divFloor(@as(i64, clip.right) * pw + w - 1, w))),
            .bottom = @intCast(@min(ph, @divFloor(@as(i64, clip.bottom) * ph + h - 1, h))),
        };
    }
};

/// Whether a texture of `w` x `h` has the shape of a window of `layout` pixels, within the rounding of a scaled size.
fn sameShape(layout: DrawableSize.Pixels, w: u32, h: u32) bool {
    const lw: u64 = layout.width;
    const lh: u64 = layout.height;
    const a = lw * h;
    const b = @as(u64, w) * lh;
    return @max(a, b) - @min(a, b) <= lw + lh;
}

/// Android surface scale (`host.surface`): the layout size of a window frame stays the window's pixel size, and the swapchain
/// texture may be smaller. This is the texture size to plan for before the acquire, which is when the depth and snapshot textures
/// are sized. While neither the window nor the scale changed since the last acquire (`last_layout`, `last_scale`), that acquire's size
/// is the plan, whatever it is: the driver may round the scale another way than the host, or clamp it to the window's size, and
/// the plan then agrees with it from the second frame on. After a window or scale change the size the scale asks for (`bufferSize`)
/// is the plan. With the scale off the texture is the window's size. Zeros mean the same as the layout. A wrong plan costs the
/// frame's 3D passes and effects, never a crash, and only for the one frame after a change.
fn predictTexture(layout: DrawableSize.Pixels, last: [2]u32, last_layout: [2]u32, last_scale: f32, active: bool, scale: f32) struct { w: u32, h: u32 } {
    if (!active) return .{ .w = 0, .h = 0 };
    const unchanged = last[0] != 0 and last[1] != 0 and last_layout[0] == layout.width and last_layout[1] == layout.height and last_scale == scale;
    const size = if (unchanged) last else host.surface.bufferSize(layout.width, layout.height, scale);
    if (size[0] == layout.width and size[1] == layout.height) return .{ .w = 0, .h = 0 };
    return .{ .w = size[0], .h = size[1] };
}

/// What `output` becomes once the swapchain texture of `w` x `h` is acquired. A size that differs from the window's is a resize the
/// events had not reported, and `missed_event` asks the caller to correct the cached drawable size. The exception is split mode (a
/// surface scale, or one just turned off): a texture of the window's shape is the scaled picture of it, so the layout stays and the
/// texture size is the swapchain's.
fn adoptTexture(target: Target, w: u32, h: u32, split: bool) struct { output: Target, missed_event: bool } {
    var output = target;
    output.pw = 0;
    output.ph = 0;
    if (w == target.width and h == target.height) return .{ .output = output, .missed_event = false };
    if (split and sameShape(.{ .width = target.width, .height = target.height }, w, h)) {
        output.pw = w;
        output.ph = h;
        return .{ .output = output, .missed_event = false };
    }
    output.width = w;
    output.height = h;
    return .{ .output = output, .missed_event = true };
}

/// The texture size of a window snapshot of `size` window pixels, planned like the frame's (`predictTexture`).
fn snapshotTexture(size: [2]u32, last: [2]u32, last_layout: [2]u32, last_scale: f32, active: bool, scale: f32) [2]u32 {
    const plan = predictTexture(.{ .width = size[0], .height = size[1] }, last, last_layout, last_scale, active, scale);
    return if (plan.w == 0) size else .{ plan.w, plan.h };
}

/// A texture of another shape than the window's in split mode. When the window, asked again, still has the size the frame was laid out
/// in, the window did not change: the texture is the scaled picture of it after all, and it is adopted as split. Otherwise the frame
/// is laid out in the texture's size and `corrected` is the window's real size (or the texture's, when the window gave no answer) for
/// the drawable cache.
fn settleMissed(target: Target, acquired: [2]u32, window: ?DrawableSize.Pixels) struct { output: Target, corrected: ?DrawableSize.Pixels } {
    var output = target;
    if (window) |answer| if (answer.width == target.width and answer.height == target.height) {
        output.pw = acquired[0];
        output.ph = acquired[1];
        return .{ .output = output, .corrected = null };
    };
    output.pw = 0;
    output.ph = 0;
    output.width = acquired[0];
    output.height = acquired[1];
    return .{ .output = output, .corrected = window orelse .{ .width = acquired[0], .height = acquired[1] } };
}

const RenderPass = struct {
    offscreen: ?Offscreen = null,
    clear: ?draw.Color,
    first_run: usize,
    end_run: usize = 0,
    /// A pass of the post chain: the world pass (it has runs) or a bloom level or the pixel-art resolve (they have none; the shader draws them).
    post: postfx.Pass = .none,
    /// The `post_draws` entry whose parameters a bloom or resolve pass uses.
    post_draw: u32 = 0,
    /// A scene pass (`Layer.scene3d`, or a UI 3D view): the index into the 3D state's scene list. It has no runs.
    scene: ?u32 = null,

    /// The primary target's passes: they, and only they, can hold the retained UI prefix.
    fn isMain(pass: RenderPass) bool {
        return pass.offscreen == null and pass.post == .none;
    }
};

const PostDraw = struct {
    params: postfx.Params,
    /// The bloom chain runs for this composite: its level 0 is bound.
    bloom: bool,
    /// The bracket's scene that keeps its depth (depth of field or soft particles): the depth `PassParams.depth` offers its effects. Null: none.
    depth_scene: ?u32 = null,
    /// The composite runs into the look target (pixel-art mode, or a post effect follows it) and the primary pass draws that picture.
    look: bool = false,
    pixel_art: bool = false,
    /// The chain's current texture while encoding: after the world-format effects (`hdr_cur`) and after the RGBA8 ones (`cur`); null before the
    /// first one ran. Reset by `encodeFrame`; `encodeFx` and `encodeFinalIn` advance them.
    hdr_cur: ?*sdl.SDL_GPUTexture = null,
    cur: ?*sdl.SDL_GPUTexture = null,
    /// The bloom slot an effect of the bracket filled while encoding (the built-in bloom, or a game's): the composite adds it. Reset by `encodeFrame`.
    bloom_slot: ?hookpost.BloomSlot = null,
    /// The bracket's accepted composite override (`PostParams.composite`), null when it has none or declined.
    composite: ?CompositeRef = null,
};

/// An accepted composite override of a bracket: the module's owner and vtable, and where its payload sits in `Drawer.fx_bytes`.
const CompositeRef = struct {
    owner: *anyopaque,
    vtable: *const hookpost.CompositeVTable,
    at: u32,
    len: u32,
};

/// The registry of `Drawer.prepareComposite` (`Drawer.composite_capacity`).
const composite_slots = 16;

/// A composite override `prepareComposite` was given: re-ensured at the frame boundary when a format it was built for changed. Gone after
/// `releaseComposite`.
const PreparedComposite = struct {
    owner: *anyopaque,
    ensure: hook.EnsureFn,
    /// The formats `ensure` last ran for.
    formats: [hook.slot_count]sdl.SDL_GPUTextureFormat,
    /// The formats a failed `ensure` was logged for (invalid: none yet), so a failure is logged once per owner and format set.
    failed: [hook.slot_count]sdl.SDL_GPUTextureFormat = @splat(sdl.SDL_GPU_TEXTUREFORMAT_INVALID),
};

/// The registry of `Drawer.addFormatListener` (`Drawer.format_listener_capacity`).
const format_listener_slots = 16;

/// A listener `addFormatListener` was given. Gone after `removeFormatListener`.
const FormatListening = struct {
    owner: *anyopaque,
    notify: hook.FormatNotifyFn,
    /// The formats the listener last heard successfully: a failed `notify` leaves it as it was, so the next change reports the failed slots again.
    seen: [hook.slot_count]sdl.SDL_GPUTextureFormat,
    /// Removed from inside a `notify`: not called again, dropped when the notification round ends (`compactFormatListeners`).
    dead: bool = false,
    /// The formats a failed `notify` was logged for (invalid: none yet), so a failure is logged once per owner and format set.
    failed: [hook.slot_count]sdl.SDL_GPUTextureFormat = @splat(sdl.SDL_GPU_TEXTUREFORMAT_INVALID),
};

/// An accepted post effect of the frame (`PostParams.effects`), listed in run order: the module's owner and vtable, and where its payload
/// sits in `Drawer.fx_bytes`.
const FxRef = struct {
    owner: *anyopaque,
    vtable: *const hookpost.VTable,
    stage: hookpost.Stage,
    order: i16,
    post_draw: u32,
    at: u32,
    len: u32,
    /// Which built-in effect this is (the renderer's, appended for `PostParams.bloom` and `Scene3d.dof`), or a game's. The built-ins are not
    /// in the digest (their settings are), not counted in `Stats.post_effects`, and the depth of field counts in `Scene3dStats.dof_passes`.
    builtin: Builtin = .user,
    /// Render passes the effect declared (`PayloadWriter.declarePasses`).
    passes: u32 = 1,
    /// The effect's settings of the frame (`resize` is given them).
    settings: *const anyopaque,
    /// The frame skips and counts it (`encodeFx`): its `resize` failed this frame.
    skip: bool = false,
};

const Builtin = enum(u8) { user, bloom, dof };

/// The reload a post effect was last refreshed at, by owner (`Drawer.live_listed`).
const LiveSeen = struct { owner: *anyopaque, seen: u32 };

/// The built-in effects' owners and the settings the renderer fills for them while composing a bracket (`accept` reads them at once).
pub const Builtins = struct {
    bloom: bloom_effect.Bloom = .{},
    dof: dof_effect.Dof = .{},
    bloom_settings: bloom_effect.Bloom.Settings = .{},
    dof_settings: dof_effect.Dof.Settings = undefined,
};

const stage_count = @backingInt(hookpost.Stage.frame) + 1;

/// An accepted frame effect (`Frame.frame_effects`), in run order: the module's owner and vtable and where its payload sits in `Drawer.ffx_bytes`.
const FfxRef = struct {
    owner: *anyopaque,
    vtable: *const hookpost.VTable,
    order: i16,
    /// The effect's settings of this frame (valid while composing and for `resize` at the boundary, not at encode).
    settings: *const anyopaque,
    at: u32,
    len: u32,
    passes: u32 = 1,
    /// Its `resize` failed: skipped and counted this frame.
    skip: bool = false,
};

/// The post and frame effects with a `VTable.warm` that `preparePostEffect` and `prepareFrameEffect` registered (`Drawer.effect_registry_capacity`
/// at once), by owner and vtable: what `Drawer.warm` warms.
const effect_registry_slots = 32;
const WarmEffect = struct { owner: *anyopaque, vtable: *const hookpost.VTable };

/// The frame effects `Drawer.prepareFrameEffect` was given (`Drawer.frame_effect_capacity` at once): what the drawer calls `ensure` of again when
/// the swapchain's format changes.
const frame_effect_slots = 16;
const PreparedFrameEffect = struct {
    owner: *anyopaque,
    ensure: hook.EnsureFn,
    /// The formats `ensure` last ran for.
    formats: [hook.slot_count]sdl.SDL_GPUTextureFormat,
    /// The formats a failed `ensure` was logged for, so a failure is logged once per owner and format set.
    failed: [hook.slot_count]sdl.SDL_GPUTextureFormat = @splat(sdl.SDL_GPU_TEXTUREFORMAT_INVALID),
};

/// What `acceptPostEffects` made of a bracket's effects: the accepted range of `Drawer.fx_list` per stage.
const FxPlan = struct {
    begin: [stage_count]u32 = @splat(0),
    end: [stage_count]u32 = @splat(0),
    /// The picture is scaled to the drawable's size before the `final` effects (pixel-art mode, or a world target that is not the drawable's size).
    final_in: bool = false,

    fn count(plan: FxPlan, stage: hookpost.Stage) u32 {
        return plan.end[@backingInt(stage)] - plan.begin[@backingInt(stage)];
    }
};

/// Capacity `preparePostEffect` reserves for effects and their payloads, so a game that prepares its modules allocates nothing in a frame.
const fx_reserve = 8;
/// A bracket's passes with the most bloom levels, a DOF pass, the resolve, `fx_reserve` effects, the scaling pass and the primary pass.
const fx_pass_reserve = 2 * postfx.max_mips + 3 + fx_reserve + 2;
const fx_payload_reserve = 16 << 10;

/// Fingerprint every layer each frame and panic when contents changed without a revision bump: debug builds, or the
/// host build option `check-revision`. Off (and free) otherwise.
const check_revision = @import("host_options").check_revision;

fn uiFingerprint(commands: []const draw.Command) u64 {
    var h: hash.Fnv64 = .{};
    hash.hashValue(&h, commands);
    return h.final();
}

fn instanceFingerprint(instances: []const SpriteInstance) u64 {
    return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(instances));
}

fn bindingFingerprint(layer: UiLayer) u64 {
    var h: hash.Fnv64 = .{};
    for (layer.textures) |entry| {
        h.boolean(entry != null);
        if (entry) |texture| {
            h.int(@intFromPtr(texture.handle));
            h.int(texture.width);
            h.int(texture.height);
            h.int(@intFromPtr(texture.owner));
            h.boolean(texture.mips);
            h.int(texture.layers);
        }
    }
    hash.hashValue(&h, layer.filters);
    return h.final();
}

const Prefix = struct {
    layer: UiLayer,
    width: u32,
    height: u32,
    linear: bool,
    sdf_spread: f32,
    sdf_scale_override: ?f32,
    binding_fingerprint: u64,
    fingerprint: if (check_revision) u64 else void,
    quad_capacity: usize,
    vertices: usize,
    runs: usize,
    moving_clips: usize,
    observed_paint: ?u64 = null,
    visible_paint: ?u64 = null,
    last: ?batch.Run,

    fn matchesStorage(prefix: Prefix, layer: UiLayer, target: Target, options: Options) bool {
        return prefix.width == target.width and prefix.height == target.height and
            prefix.linear == options.linear and prefix.sdf_spread == options.sdf_spread and
            prefix.sdf_scale_override == options.sdf_scale_override and prefix.layer.canvas_scale == layer.canvas_scale and
            prefix.layer.commands.ptr == layer.commands.ptr and prefix.layer.commands.len == layer.commands.len and
            prefix.layer.textures.ptr == layer.textures.ptr and prefix.layer.textures.len == layer.textures.len and
            prefix.layer.paint_table.len == layer.paint_table.len and
            prefix.layer.filters.ptr == layer.filters.ptr and prefix.layer.filters.len == layer.filters.len;
    }
};

const CommandPosition = struct {
    vertex: u32,
    clip: batch.Clip,
    moving_clip: u32,
    scissor: Scissor,

    const Scissor = union(enum) {
        none,
        pop,
        push: struct { bounds: draw.Rect, slot: u16 },

        fn from(cmd: *const draw.Command) Scissor {
            return switch (cmd.*) {
                .scissor_push => |bounds| .{ .push = .{ .bounds = bounds, .slot = 0 } },
                .paint_scissor_push => |clip| .{ .push = .{ .bounds = clip.bounds, .slot = clip.slot } },
                .scissor_pop => .pop,
                else => .none,
            };
        }
    };
};

pub const Stats = struct {
    quads: usize,
    draws: usize,
    /// Vertices the batch holds for the frame (sprite and particle instances are not vertices).
    vertices: usize = 0,
    passes: usize = 1,
    vertex_upload_bytes: usize = 0,
    paint_upload_bytes: usize = 0,
    instance_upload_bytes: usize = 0,
    /// Particle layers' instance transfer, separate from `instance_upload_bytes`.
    particle_upload_bytes: usize = 0,
    /// Window presents only; see `SwapchainTracker`.
    swapchain_generation: u32 = 0,
    swapchain_images_seen: u32 = 0,
    /// Sprite and particle instances staged this frame.
    instances: usize = 0,
    /// Copies to textures and region tables this frame (atlas regions, deferred textures), and every byte copied to
    /// the GPU: vertices, paints, instances, particles, atlas pixels and deferred textures.
    uploads: usize = 0,
    upload_bytes: u64 = 0,
    /// GPU memory of the textures this drawer owns now: loaded images and sprite sheets plus atlas arrays.
    texture_bytes_resident: u64 = 0,
    atlas_pages: usize = 0,
    /// Draws whose material differs from the previous draw's (the default material counts); each is a run break.
    material_switches: usize = 0,
    /// Particle layers with a non-default material that drew with the default shader because the particle-material pipelines
    /// failed to build (`Drawer.materialParticlesFailed`). 0 when the pipelines exist or no layer uses a material.
    particle_material_fallbacks: usize = 0,
    /// Passes of the post chain: the bloom levels and the composite (0 with post off). The world pass is not counted.
    post_passes: usize = 0,
    /// Light render passes, including any pre-light passes, and lights drawn and dropped over the tier's cap.
    light_passes: usize = 0,
    lights: usize = 0,
    lights_dropped: usize = 0,
    light_contributors_skipped: usize = 0,
    /// Points over a published shadow atlas's row budget. They still draw unshadowed.
    shadow_lights_dropped: usize = 0,
    shadow_occluders_dropped: usize = 0,
    shadow_segments_dropped: usize = 0,
    /// Post effects (`PostParams.effects`) drawn this frame, and the ones skipped because a target or pipeline was missing (not prepared:
    /// `Drawer.preparePostEffect`) or the effect declined while drawing. Both 0 without effects.
    post_effects: usize = 0,
    post_effects_skipped: usize = 0,
    /// Composite overrides (`PostParams.composite`) that drew this frame, and the ones whose bracket got the renderer's own composite instead
    /// (not prepared, a pipeline of another format, or `accept` or `draw` returned false). Both 0 without an override.
    composite_overrides: usize = 0,
    composite_overrides_skipped: usize = 0,
    /// Frame effects (`Frame.frame_effects`) that drew this frame (a headless frame counts the ones that accepted), and the ones skipped: not
    /// prepared, no snapshot, a size that no longer fits, or the effect gave up while drawing. Both 0 without frame effects.
    frame_effects: usize = 0,
    frame_effects_skipped: usize = 0,
    /// Snapshot captures (`Drawer.captureFrame`) written at the end of this frame, and the ones dropped (a released snapshot, or one made at
    /// another size than the frame). Render passes the frame stage recorded: the captures', the effects' and the last copy.
    frame_captures: usize = 0,
    frame_captures_skipped: usize = 0,
    frame_passes: usize = 0,
};

/// What the drawer can observe about the window swapchain through SDL 3.4, which exposes neither
/// the image count nor recreation. The generation steps when the acquired extent changes and after
/// a failed or empty acquire. Images seen counts distinct swapchain textures acquired in the current
/// generation: SDL's Vulkan backend returns one stable texture per swapchain image, so it rises to
/// the image count once each image has been presented; Metal reuses one texture, so it stays 1.
/// A recreation at the same size is invisible unless SDL returns new textures.
const SwapchainTracker = struct {
    const capacity = 8;

    generation: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    seen: [capacity]usize = @splat(0),
    seen_len: u32 = 0,

    fn reset(tracker: *SwapchainTracker) void {
        tracker.generation +%= 1;
        tracker.seen_len = 0;
    }

    fn acquired(tracker: *SwapchainTracker, texture: usize, width: u32, height: u32) void {
        if (tracker.seen_len == 0 or width != tracker.width or height != tracker.height) {
            if (tracker.seen_len != 0) tracker.reset();
            tracker.width = width;
            tracker.height = height;
        }
        for (tracker.seen[0..tracker.seen_len]) |known| if (known == texture) return;
        if (tracker.seen_len == capacity) {
            // More distinct textures than any swapchain has: SDL replaced them.
            tracker.reset();
        }
        tracker.seen[tracker.seen_len] = texture;
        tracker.seen_len += 1;
    }
};

test "surface scale keeps the layout size and takes the texture size from the swapchain" {
    const layout: DrawableSize.Pixels = .{ .width = 720, .height = 1600 };
    const target: Target = .{ .width = 720, .height = 1600, .window = null };
    // Off: a texture of another size is a missed resize and replaces the layout, as before.
    const missed = adoptTexture(target, 1600, 720, false);
    try std.testing.expect(missed.missed_event);
    try std.testing.expectEqual(@as(u32, 1600), missed.output.width);
    try std.testing.expectEqual(@as(u32, 0), missed.output.pw);
    const same = adoptTexture(target, 720, 1600, false);
    try std.testing.expect(!same.missed_event);
    try std.testing.expectEqual(@as(u32, 720), same.output.physW());
    // On: the layout stays the window's size and the texture is the swapchain's (a fake 576 x 1280 swapchain).
    const scaled = adoptTexture(target, 576, 1280, true);
    try std.testing.expect(!scaled.missed_event);
    try std.testing.expectEqual(@as(u32, 720), scaled.output.width);
    try std.testing.expectEqual(@as(u32, 1600), scaled.output.height);
    try std.testing.expectEqual(@as(u32, 576), scaled.output.physW());
    try std.testing.expectEqual(@as(u32, 1280), scaled.output.physH());
    // A scissor in layout pixels lands in texture pixels, rounded outwards.
    const clip = scaled.output.scissor(.{ .left = 0, .top = 0, .right = 720, .bottom = 1600 });
    try std.testing.expectEqual(@as(i32, 576), clip.right);
    try std.testing.expectEqual(@as(i32, 1280), clip.bottom);
    // A driver that ignored the request gives the window's size: no split.
    const ignored = adoptTexture(target, 720, 1600, true);
    try std.testing.expectEqual(@as(u32, 0), ignored.output.pw);
    try std.testing.expect(!ignored.missed_event);
    // A texture of another shape is a rotation the events had not reported, also in split mode.
    const turned = adoptTexture(target, 1280, 576, true);
    try std.testing.expect(turned.missed_event);
    try std.testing.expectEqual(@as(u32, 1280), turned.output.width);
    try std.testing.expectEqual(@as(u32, 0), turned.output.pw);

    // The size planned before the acquire. Off: the window's.
    try std.testing.expectEqual(@as(u32, 0), predictTexture(layout, .{ 576, 1280 }, .{ 720, 1600 }, 0.8, false, 0.8).w);
    // On, window and scale unchanged since the last acquire: that acquire's size, even when the driver rounded another way.
    try std.testing.expectEqual(@as(u32, 575), predictTexture(layout, .{ 575, 1279 }, .{ 720, 1600 }, 0.8, true, 0.8).w);
    // Nothing acquired yet, or the window changed (a rotation): the size the scale asks for.
    try std.testing.expectEqual(@as(u32, 576), predictTexture(layout, .{ 0, 0 }, .{ 0, 0 }, 1, true, 0.8).w);
    const rotated = predictTexture(layout, .{ 1280, 576 }, .{ 1600, 720 }, 0.8, true, 0.8);
    try std.testing.expectEqual(@as(u32, 576), rotated.w);
    try std.testing.expectEqual(@as(u32, 1280), rotated.h);
    // A scale turned on with the window unchanged, over a swapchain of the window's size: the new size is planned.
    try std.testing.expectEqual(@as(u32, 576), predictTexture(layout, .{ 720, 1600 }, .{ 720, 1600 }, 1, true, 0.8).w);
    // A scale changed with the window unchanged: the new size is planned for the first frame.
    try std.testing.expectEqual(@as(u32, 504), predictTexture(layout, .{ 576, 1280 }, .{ 720, 1600 }, 0.8, true, 0.7).w);

    // A driver that ignores the scale and clamps the extent to the window: at most one frame is mispredicted, then every frame plans
    // right (no 3D passes or frame effects lost for good).
    var last: [2]u32 = .{ 720, 1600 };
    var last_scale: f32 = 1;
    var wrong: u32 = 0;
    for (0..5) |_| {
        const plan = predictTexture(layout, last, .{ 720, 1600 }, last_scale, true, 0.8);
        const planned: [2]u32 = if (plan.w == 0) .{ 720, 1600 } else .{ plan.w, plan.h };
        if (planned[0] != 720 or planned[1] != 1600) wrong += 1;
        last = .{ 720, 1600 };
        last_scale = 0.8;
    }
    try std.testing.expectEqual(@as(u32, 1), wrong);

    // A split-mode texture of another shape, with the window unchanged when asked again: adopted as the scaled picture.
    const stale = settleMissed(target, .{ 576, 1280 }, .{ .width = 720, .height = 1600 });
    try std.testing.expectEqual(@as(?DrawableSize.Pixels, null), stale.corrected);
    try std.testing.expectEqual(@as(u32, 720), stale.output.width);
    try std.testing.expectEqual(@as(u32, 576), stale.output.physW());
    // The window did change: the frame is laid out in the texture's size and the cache gets the window's size.
    const changed = settleMissed(target, .{ 1280, 576 }, .{ .width = 1600, .height = 720 });
    try std.testing.expectEqual(@as(u32, 1280), changed.output.width);
    try std.testing.expectEqual(@as(u32, 1600), changed.corrected.?.width);
    // No answer from the window: the texture's size is the correction.
    try std.testing.expectEqual(@as(u32, 1280), settleMissed(target, .{ 1280, 576 }, null).corrected.?.width);
}

test "a snapshot is sized like the frame that captures into it" {
    // The scale off: the size as given.
    try std.testing.expectEqual([2]u32{ 720, 1600 }, snapshotTexture(.{ 720, 1600 }, .{ 576, 1280 }, .{ 720, 1600 }, 0.8, false, 0.8));
    // Before the first present (`.resized`, nothing acquired): the size the scale asks for.
    try std.testing.expectEqual([2]u32{ 576, 1280 }, snapshotTexture(.{ 720, 1600 }, .{ 0, 0 }, .{ 0, 0 }, 1, true, 0.8));
    // After a present: the acquire's size for the window's size at that acquire, even rounded another way.
    try std.testing.expectEqual([2]u32{ 575, 1280 }, snapshotTexture(.{ 720, 1600 }, .{ 575, 1280 }, .{ 720, 1600 }, 0.8, true, 0.8));
    // A driver that kept the window's size under the same scale: the same size.
    try std.testing.expectEqual([2]u32{ 720, 1600 }, snapshotTexture(.{ 720, 1600 }, .{ 720, 1600 }, .{ 720, 1600 }, 0.8, true, 0.8));
}

test "swapchain tracker counts images and steps on extent changes and failures" {
    var tracker: SwapchainTracker = .{};
    for ([_]usize{ 1, 2, 3, 1, 2, 3 }) |texture| tracker.acquired(texture, 720, 1600);
    try std.testing.expectEqual(@as(u32, 0), tracker.generation);
    try std.testing.expectEqual(@as(u32, 3), tracker.seen_len);
    tracker.acquired(1, 1600, 720);
    try std.testing.expectEqual(@as(u32, 1), tracker.generation);
    try std.testing.expectEqual(@as(u32, 1), tracker.seen_len);
    tracker.reset();
    tracker.acquired(4, 1600, 720);
    try std.testing.expectEqual(@as(u32, 2), tracker.generation);
    try std.testing.expectEqual(@as(u32, 1), tracker.seen_len);
    for (5..13) |texture| tracker.acquired(texture, 1600, 720);
    try std.testing.expectEqual(@as(u32, 3), tracker.generation);
}

const DrawableSize = struct {
    const Pixels = packed struct(u64) { width: u32, height: u32 };

    window_id: sdl.SDL_WindowID,
    pixels: std.atomic.Value(u64),

    fn read(width: c_int, height: c_int) Pixels {
        return .{ .width = @intCast(@max(width, 0)), .height = @intCast(@max(height, 0)) };
    }

    fn update(userdata: ?*anyopaque, event: [*c]sdl.SDL_Event) callconv(.c) bool {
        if (event.*.type == sdl.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED) {
            const cache: *DrawableSize = @ptrCast(@alignCast(userdata));
            if (cache.window_id == event.*.window.windowID)
                cache.pixels.store(@bitCast(read(event.*.window.data1, event.*.window.data2)), .monotonic);
        }
        return true;
    }
};

/// Deferred texture entries live in fixed blocks so a token (the address of its entry) stays valid while the pool grows.
/// A block is allocated when a request finds no free entry, at load time, never per frame.
const lazy_block_len = 128;
const LazyBlock = [lazy_block_len]Lazy;

/// One page of a deferred ASTC upload inside `LazyJob.bytes`.
const LazyLayer = struct { width: u32, height: u32, offset: u32 };

/// What a deferred texture needs at the frame boundary: its create parameters and the pixels, already decoded and
/// padded on the caller's thread so the request holds no borrowed memory.
const LazyJob = struct {
    bytes: []u8,
    width: u32,
    height: u32,
    layers: u32,
    format: sdl.SDL_GPUTextureFormat,
    usage: sdl.SDL_GPUTextureUsageFlags,
    array: bool,
    levels: u32,
    /// Empty for RGBA (layers are `width * height * 4` bytes each); one entry per page for ASTC.
    astc: []LazyLayer = &.{},
};

/// The handle a game holds for a texture requested mid-compose is the address of its entry: `Drawer.resolve` maps it to
/// the real GPU texture, which exists only after the next frame boundary.
const Lazy = struct {
    const State = enum { free, pending, created, staged, ready, failed };
    state: State = .free,
    texture: ?*sdl.SDL_GPUTexture = null,
    job: ?*LazyJob = null,
    offset: u32 = 0,
    /// What the token stands for now (`Drawer.textureInfo`); a reload replaces them when its swap commits.
    width: u32 = 0,
    height: u32 = 0,
    layers: u32 = 0,
    mips: bool = false,
    bytes: u64 = 0,
    /// Counts completed reload swaps; `Drawer.textureGeneration`.
    generation: u32 = 0,
    /// Reload (`Drawer.adoptReload`): on the token being reloaded, the entry holding the new texture while it uploads; on
    /// that entry, the token it will replace. The swap happens in `commitLazy`, after the frame that uploaded it.
    redirect: ?*Lazy = null,
    follows: ?*Lazy = null,
};

/// Alignment of each deferred upload inside the staging buffer.
const lazy_align = 16;
/// A staging buffer larger than this is released after the frame that needed it.
const lazy_staging_keep = 4 << 20;

/// A sprite-sheet region table whose upload waits for the frame boundary; the buffer itself exists already.
const LazyBuffer = struct { buffer: *sdl.SDL_GPUBuffer, bytes: []u8, offset: u32 = 0 };

pub const Drawer = struct {
    /// Number of fenced slots for resources updated each frame.
    pub const frame_slot_count = slot_count;

    device: Device,
    /// This drawer's identity (`ExternalLayer.ReserveFrame.drawer_id`).
    id: DrawerId,
    allocator: std.mem.Allocator,
    options: Options,
    batch: batch.Batch,
    prefix: ?Prefix = null,
    /// How many times the cached UI prefix was prepared from scratch, and patched in place (tests and measurements).
    prefix_builds: u64 = 0,
    prefix_patches: u64 = 0,
    command_positions: std.ArrayList(CommandPosition) = .empty,
    paint_entries: std.ArrayList(draw.PaintEntry) = .empty,
    /// The frame's resolved soft masks, one-based by a run's `mask` (`appendMasks`).
    frame_masks: std.ArrayList(softmask.Resolved) = .empty,
    last_paint: std.ArrayList(u8) = .empty,
    visible_runs: std.ArrayList(batch.Run) = .empty,
    sprite_draws: std.ArrayList(SpriteDraw) = .empty,
    particle_draws: std.ArrayList(ParticleDraw) = .empty,
    /// The placed instances of this frame's UI effect nodes (`prepareParticles`); the draws above point into it.
    particle_scratch: std.ArrayList(ParticleInstance) = .empty,
    external_draws: std.ArrayList(ExternalLayer) = .empty,
    /// Post composites of the frame being prepared (`Run.post` indexes it) and the post state: tier, targets.
    post_draws: std.ArrayList(PostDraw) = .empty,
    /// The accepted post effects of the frame in run order, their payloads (`hook.PayloadWriter`) and the scratch of the sort. Cleared each
    /// frame; a frame without effects never touches them. Grown once on the first frame with effects, or by `preparePostEffect`.
    fx_list: std.ArrayList(FxRef) = .empty,
    fx_bytes: std.ArrayListAligned(u8, .@"16") = .empty,
    fx_order: std.ArrayList(u32) = .empty,
    /// The bracket's effects as `finishPost` hands them to `acceptPostEffects`: the built-in depth of field, the game's, the built-in bloom.
    fx_input: std.ArrayList(hookpost.PostEffect) = .empty,
    /// The effects a frame lists while post is off: when `ensurePost` releases the post targets (once, on that transition) it tells their `resize`
    /// to release (a size of 0).
    fx_idle: std.ArrayList(hookpost.PostEffect) = .empty,
    /// The 3D scene of the open post bracket that keeps its depth (`scenePass`), moved to its `PostDraw` by `finishPost`.
    bracket_depth: ?u32 = null,
    /// Render passes the built-in bloom declared and did not record this frame (it stands down when an effect filled the bloom slot):
    /// `Stats.passes` and `post_passes` leave them out.
    fx_surplus: usize = 0,
    /// Passthrough effects listed at a stage after the composite: dropped from the plan, counted in `Stats.post_effects_skipped`.
    fx_refused: u32 = 0,
    /// Counts prepared frames (`AcceptParams.frame`).
    frame_serial: u64 = 0,
    logged_resize_failure: bool = false,
    builtin: Builtins = .{},
    /// The frame stage (docs/host.md "Frame transitions"): its targets, copy pipelines and snapshots, the accepted frame effects of the frame
    /// with their payloads and the sort's scratch, and the last frame's counters (`Stats.frame_*`). `ffx_use`: this frame's layers draw into
    /// the frame target (set at the boundary, never in `warm`).
    ffx: framefx.State = .{},
    ffx_list: std.ArrayList(FfxRef) = .empty,
    ffx_bytes: std.ArrayListAligned(u8, .@"16") = .empty,
    ffx_order: std.ArrayList(u32) = .empty,
    ffx_use: bool = false,
    ffx_drawn: u32 = 0,
    ffx_skipped: u32 = 0,
    ffx_captures: u32 = 0,
    ffx_captures_skipped: u32 = 0,
    ffx_passes: u32 = 0,
    /// The frame effects `prepareFrameEffect` was given (the first `ffx_prepared_count` entries; fixed capacity, never allocated), and whether
    /// `refreshFrameEffects` is calling their `ensure` (`prepareFrameEffect` and `releaseFrameEffect` are not allowed from there).
    ffx_prepared: [frame_effect_slots]PreparedFrameEffect = undefined,
    ffx_prepared_count: usize = 0,
    /// The effects `Drawer.warm` warms (the first `warm_effect_count` entries; fixed capacity, never allocated).
    warm_effects: [effect_registry_slots]WarmEffect = undefined,
    warm_effect_count: usize = 0,
    /// `warm` is calling the registered effects' `warm` (the registry must not change under it).
    effects_warming: bool = false,
    ffx_refreshing: bool = false,
    logged_ffx_resize: bool = false,
    /// Effects drawn and skipped by the last encoded frame (`Stats.post_effects`, `post_effects_skipped`).
    fx_drawn: u32 = 0,
    fx_skipped: u32 = 0,
    /// Composite overrides drawn and skipped by the last encoded frame (`Stats.composite_overrides`, `composite_overrides_skipped`), and the ones
    /// whose `accept` declined while composing (counted as skipped).
    comp_drawn: u32 = 0,
    comp_skipped: u32 = 0,
    comp_refused: u32 = 0,
    /// The overrides `prepareComposite` was given (the first `composite_count` entries; fixed capacity, never allocated), and whether a failed
    /// `accept` was logged.
    composite_prepared: [composite_slots]PreparedComposite = undefined,
    composite_count: usize = 0,
    /// True while `refreshComposites` calls owners' `ensure`: `prepareComposite` and `releaseComposite` are not allowed from there.
    composites_refreshing: bool = false,
    /// The `builtin_shaders.reloads` each kind of effect refresh last ran at: the registered ones (composites, frame effects, the built-in
    /// bloom and depth of field), then the post effects a frame lists (live shader reload only).
    live_refreshed: if (materials.live) u32 else void = if (materials.live) 0 else {},
    /// The reload each post effect a frame listed was last refreshed at, by owner (a frame lists an effect now and then: it refreshes the next
    /// time it is listed, not only in the frame after the reload). Live shader reload only.
    live_listed: if (materials.live) std.ArrayList(LiveSeen) else void = if (materials.live) .empty else {},
    logged_composite_accept: bool = false,
    /// The format listeners (`addFormatListener`; the first `format_listener_count` entries, fixed capacity, never allocated), the formats the drawer
    /// last compared them against (one comparison per boundary when nothing changed), and whether `notify` is being called (add and remove
    /// are not allowed from there).
    format_listeners: [format_listener_slots]FormatListening = undefined,
    format_listener_count: usize = 0,
    format_seen: [hook.slot_count]sdl.SDL_GPUTextureFormat = @splat(sdl.SDL_GPU_TEXTUREFORMAT_INVALID),
    format_notifying: bool = false,
    post: postfx.State = .{},
    /// The prepared frame has a world pass: `ensurePost` makes its targets before the command buffer.
    frame_post: bool = false,
    /// A scene with depth of field was added inside the open `post_world` bracket (its pass is recorded at the `post` layer).
    frame_dof: bool = false,
    /// Lighting: tier and target, and what the prepared frame's light layer drew (null without one).
    light: lighting.State = .{},
    light_frame: ?lighting.Frame = null,
    light_hooks: LightHooks = .{},
    light_scratch: [slot_count]?*sdl.SDL_GPUTransferBuffer = @splat(null),
    /// Whether the frame being recorded stacks cookie-light quads for intensities above 1 (HDR), as `grow` sized it.
    cookie_hdr: bool = false,
    logged_external: bool = false,
    instance_count: u32 = 0,
    particle_count: u32 = 0,
    /// Particle layers with a non-default material drawn with the default shader this frame (`Stats.particle_material_fallbacks`).
    particle_fallbacks: u32 = 0,
    paint_revision: u64 = 0,
    passes: std.ArrayList(RenderPass),
    arrays: [2]atlas.Array,
    regions: []atlas.Region,
    atlas_staging: ?*sdl.SDL_GPUTransferBuffer = null,
    atlas_staging_capacity: u32 = 0,
    atlas_slot: ?usize = null,
    queued: std.ArrayList(QueuedUpload) = .empty,
    upload_pixels: std.ArrayList(u8) = .empty,
    /// The joined rows `holdUpload` builds; kept, so skipped frames allocate nothing once it has held a page.
    hold_scratch: std.ArrayList(u8) = .empty,
    logged_growth: bool = false,
    /// A UI node asked for `Filter.sharp` before `enableSharp` (logged once).
    logged_sharp_node: bool = false,
    logged_pass_growth: bool = false,
    logged_atlas_growth: bool = false,
    logged_upload_growth: bool = false,
    unfenced_submit: bool = false,
    swapchain: SwapchainTracker = .{},
    /// Android surface scale: the window's pixel size when the swapchain was last acquired in split mode, and whether the window is (or
    /// was, until a swapchain of the window's own size comes back) drawn into a smaller texture.
    swapchain_layout: [2]u32 = .{ 0, 0 },
    /// The surface scale at the last acquire, with `swapchain_layout`.
    swapchain_scale: f32 = 1,
    surface_split: bool = false,
    slots: [slot_count]Slot = @splat(.{}),
    next_slot: usize = 0,
    index: ?*sdl.SDL_GPUBuffer = null,
    pipelines: pipeline.Set = .{},
    swapchain_pipelines: pipeline.Set = .{},
    /// Materials with pipelines (`enableMaterials`, `registerMaterial`); every pipeline set is built from it.
    materials: materials.Registry = .{},
    /// The `Filter.sharp` pipelines exist (`enableSharp`) in every pipeline set; later sets get them at creation.
    sharp_ready: bool = false,
    /// The 2D shape pipeline exists (`enableShapes`) in every pipeline set; later sets get it at creation.
    shapes_ready: bool = false,
    /// The materials of the frame being prepared; `Run.material` indexes it. Entry 0 is the default material.
    frame_materials: std.ArrayList(Material) = .empty,
    last_material: ?*const Material = null,
    last_material_index: u16 = 0,
    /// The material table filled up in this frame (`useUiMaterial`), and the warning about it was logged. It is logged once
    /// and again only after a frame that fit, so a screen that stays over the limit does not log every frame.
    material_overflow_frame: bool = false,
    material_overflow_logged: bool = false,
    /// A UI text drew plain because its material shader has no glyph variant (`uiMaterialGlyph`); logged once.
    logged_glyph_material: bool = false,
    /// Open-addressing index of `frame_materials` by value (0 is empty: entry 0 is the default and never stored),
    /// cleared when a frame used any material. Twice `max_frame_materials`, so a probe always ends.
    material_index: [2 * materials.max_frame_materials]u16 = @splat(0),
    swapchain_format: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_INVALID,
    /// Nearest, linear, then both with mips, clamped to the edge; the same four again repeating (`Sprite.tile`).
    samplers: [8]?*sdl.SDL_GPUSampler = @splat(null),
    solid: ?Texture = null,
    /// A 1 x 1 array texture for the array sampler a masked run does not use (a mask pipeline binds all five). Built with
    /// the masked pipelines (`ensureMasks`), so a game without masks pays for neither.
    solid_array: ?Texture = null,
    masks_ready: bool = false,
    /// The masked particle pipelines exist too (`pipeline.Set.initMaskedParticles`); built on the first frame that needs
    /// them, or by `prepareMasks`.
    mask_particles_ready: bool = false,
    /// The masked material pipelines exist too (`pipeline.Set.initMaskedMaterials`); built on the first frame that has a
    /// masked UI layer with a material table, or by `prepareMaskedMaterials`.
    mask_materials_ready: bool = false,
    /// The particle-layer material pipelines exist (`pipeline.Set.addMaterialParticles`): built at the first frame boundary with a
    /// particle layer that has a non-default material, or by `prepareParticleMaterials`; from then on every later material and
    /// format gets them at creation.
    material_particles_ready: bool = false,
    /// The lazy build of the particle-layer material pipelines failed (logged once): later frames do not retry it and draw
    /// particle layers with the default shader. A successful `prepareParticleMaterials` clears it, and so does `retryParticleMaterials`
    /// (read it with `materialParticlesFailed`).
    material_particles_failed: bool = false,
    /// The UI text material pipelines exist (`pipeline.Set.addMaterialGlyph`): built at the first frame boundary with a UI
    /// glyph that has a material, or by `prepareTextMaterials`; from then on every later material and format gets them.
    material_glyphs_ready: bool = false,
    /// The 3D state: meshes, pipelines (built when a `scene3d` layer first appears), depth targets, the frame's scenes.
    scene: s3.State = undefined,
    /// UI 3D views already given a pass this frame.
    frame_views: [s3.max_views]u16 = @splat(0),
    frame_view_count: usize = 0,
    warm_target: ?*sdl.SDL_GPUTexture = null,
    warm_atlas: ?*sdl.SDL_GPUTexture = null,
    warm_targets: std.ArrayList(*sdl.SDL_GPUTexture) = .empty,
    warm_swapchain_target: ?*sdl.SDL_GPUTexture = null,
    warm_swapchain_format: sdl.SDL_GPUTextureFormat = sdl.SDL_GPU_TEXTUREFORMAT_INVALID,
    /// The pipelines of the HDR world pass (RGBA16F), built when HDR is first asked for and the GPU can do it
    /// (`prepareHdr`), and the 1 x 1 RGBA16F target `warm` binds them on (made by `warm` when the set exists).
    hdr_pipelines: pipeline.Set = .{},
    hdr_ready: bool = false,
    warm_hdr_target: ?*sdl.SDL_GPUTexture = null,
    /// Test hook: while set, every `prepareHdr` that would build the set fails as if the GPU refused the RGBA16F pipelines.
    /// Nothing clears it; the test that sets it owns the drawer.
    fail_hdr_build: bool = false,
    drawable: ?*DrawableSize = null,
    /// Set only by `HeadlessDrawer`: no GPU object exists, only the CPU-side frame preparation.
    headless: bool = false,
    headless_handles: usize = 0,
    /// Textures requested during the compose window (`dev.Guard.composing`); see `resolve` and `flushLazy`. The
    /// blocks own the entries, `lazy_free` lists the unused ones and `lazy_work` those still `pending`, `created` or
    /// `staged`; both lists are sized for every entry when a block is added, so neither appends can fail afterwards.
    lazy_blocks: std.ArrayList(*LazyBlock) = .empty,
    lazy_free: std.ArrayList(*Lazy) = .empty,
    lazy_work: std.ArrayList(*Lazy) = .empty,
    lazy_buffers: std.ArrayList(LazyBuffer) = .empty,
    /// Tokens with a reload in flight (`Lazy.redirect` set), checked by every `commitLazy`.
    lazy_swaps: std.ArrayList(*Lazy) = .empty,
    /// Reloads whose new texture could not be created or uploaded (the old one stays); for diagnostics and tests.
    reload_failures: u32 = 0,
    /// Grow-only upload buffer for deferred textures, reused across frames (SDL cycles it when still in flight).
    lazy_staging: ?*sdl.SDL_GPUTransferBuffer = null,
    lazy_staging_size: u32 = 0,
    /// Deferred textures whose creation failed (they draw as `solid`; see `textureFailed`).
    lazy_failures: u32 = 0,
    /// Some entry is `pending`, `created` or `staged`, or a region table waits: the boundary has work.
    lazy_dirty: bool = false,
    /// Bytes of the textures this drawer created and has not released (atlas arrays are added by `residentBytes`).
    resident_bytes: u64 = 0,
    /// Copies and bytes the current frame's atlas and deferred-texture uploads made (`Stats.uploads`).
    frame_uploads: u32 = 0,
    frame_upload_bytes: u64 = 0,

    pub fn init(a: std.mem.Allocator, device: Device, options: Options) !Drawer {
        var drawer = try initCpu(a, device, options);
        errdefer drawer.deinit();
        // Reloads that landed before this drawer existed built nothing it holds: its effects are not asked again for them.
        if (comptime materials.live) drawer.live_refreshed = builtin_shaders.reloads;
        const vertex_bytes = drawer.batch.vertices.len * @sizeOf(batch.Vertex);
        try drawer.allocateSlots(&drawer.slots, @intCast(vertex_bytes));
        try drawer.reserveAtlasStaging(options.upload_bytes);
        drawer.index = try drawer.makeIndices();
        drawer.pipelines = try .init(device, dev.rgba, &drawer.materials);
        for (&drawer.samplers, 0..) |*out, i| {
            const filter: sdl.SDL_GPUFilter = if (i % 2 == 0) sdl.SDL_GPU_FILTER_NEAREST else sdl.SDL_GPU_FILTER_LINEAR;
            const mips = i % 4 >= 2;
            const address: sdl.SDL_GPUSamplerAddressMode = if (i < 4) sdl.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE else sdl.SDL_GPU_SAMPLERADDRESSMODE_REPEAT;
            out.* = sdl.SDL_CreateGPUSampler(device.handle, &.{
                .min_filter = filter,
                .mag_filter = filter,
                .mipmap_mode = if (!mips) sdl.SDL_GPU_SAMPLERMIPMAPMODE_NEAREST else sdl.SDL_GPU_SAMPLERMIPMAPMODE_LINEAR,
                .max_lod = if (!mips) 0 else 32,
                .address_mode_u = address,
                .address_mode_v = address,
                .address_mode_w = address,
            }) orelse return error.SamplerCreation;
        }
        drawer.solid = try drawer.loadRgba(&.{ 255, 255, 255, 255 }, 1, 1, 4);
        return drawer;
    }

    /// A placeholder texture of this size for a headless drawer; each call returns a distinct handle.
    fn headlessTexture(drawer: *Drawer, w: u32, h: u32) Texture {
        std.debug.assert(drawer.headless);
        drawer.headless_handles += 1;
        return .{ .handle = @ptrFromInt(0x1000 + 0x100 * drawer.headless_handles), .width = w, .height = h, .owner = drawer.device.handle };
    }

    fn initCpu(a: std.mem.Allocator, device: Device, options: Options) !Drawer {
        if (options.max_quads == 0 or options.max_uploads == 0 or !std.math.isFinite(options.sdf_spread) or options.sdf_spread <= 0)
            return error.InvalidDrawerOptions;
        if (options.sdf_scale_override) |scale|
            if (!std.math.isFinite(scale) or scale <= 0) return error.InvalidDrawerOptions;
        if (options.bitmap.layers > options.max_atlas_layers or options.sdf.layers > options.max_atlas_layers)
            return error.InvalidDrawerOptions;
        if (options.bitmap.layers > device.max_array_layers or options.sdf.layers > device.max_array_layers) {
            _ = sdl.SDL_SetError("GabKit initial atlas layer count exceeds device limit %u", device.max_array_layers);
            return error.AtlasCapacity;
        }
        _ = try std.math.mul(u32, options.max_quads, 4 * @sizeOf(batch.Vertex));
        const geometry = try batch.Batch.init(a, options.max_quads);
        errdefer geometry.deinit(a);
        const bitmap = try atlas.Array.init(a, options.bitmap);
        errdefer a.free(bitmap.pages);
        const sdf = try atlas.Array.init(a, options.sdf);
        errdefer a.free(sdf.pages);
        const regions = try a.alloc(atlas.Region, options.max_uploads);
        errdefer a.free(regions);
        var passes = try std.ArrayList(RenderPass).initCapacity(a, 8);
        errdefer passes.deinit(a);
        var frame_materials = try std.ArrayList(Material).initCapacity(a, materials.max_frame_materials);
        errdefer frame_materials.deinit(a);
        frame_materials.appendAssumeCapacity(.default);
        return .{
            .frame_materials = frame_materials,
            .device = device,
            .id = .fresh(),
            .allocator = a,
            .options = options,
            .batch = geometry,
            .passes = passes,
            .arrays = .{ bitmap, sdf },
            .regions = regions,
            .scene = blk: {
                var state = s3.State.init(a, false);
                state.quad_cap = options.max_quads;
                state.device = device;
                break :blk state;
            },
        };
    }

    fn allocateSlots(drawer: *Drawer, slots: *[slot_count]Slot, vertex_bytes: u32) !void {
        for (slots) |*slot| {
            slot.staging = try drawer.device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, vertex_bytes);
            slot.vertices = try buffer(drawer.device, sdl.SDL_GPU_BUFFERUSAGE_VERTEX, vertex_bytes);
        }
    }

    fn releaseSlots(drawer: *Drawer, slots: [slot_count]Slot) void {
        const gpu = drawer.device.handle;
        for (slots) |slot| {
            if (slot.fence) |fence| sdl.SDL_ReleaseGPUFence(gpu, fence);
            if (slot.staging) |staging| sdl.SDL_ReleaseGPUTransferBuffer(gpu, staging);
            if (slot.vertices) |vertices| sdl.SDL_ReleaseGPUBuffer(gpu, vertices);
            slot.paint.release(drawer.device);
            slot.instances.release(drawer.device);
            slot.particles.release(drawer.device);
        }
    }

    fn releaseGpu(drawer: *Drawer) void {
        const gpu = drawer.device.handle;
        if (drawer.drawable) |cache| drawer.releaseDrawable(cache);
        drawer.releaseSlots(drawer.slots);
        if (drawer.atlas_staging) |staging| sdl.SDL_ReleaseGPUTransferBuffer(gpu, staging);
        if (drawer.lazy_staging) |staging| sdl.SDL_ReleaseGPUTransferBuffer(gpu, staging);
        for (drawer.lazy_blocks.items) |block| for (block) |entry| if (entry.texture) |texture| sdl.SDL_ReleaseGPUTexture(gpu, texture);
        if (drawer.index) |index| sdl.SDL_ReleaseGPUBuffer(gpu, index);
        if (drawer.solid) |solid| drawer.releaseTexture(solid);
        if (drawer.solid_array) |solid| drawer.releaseTexture(solid);
        if (drawer.warm_target) |target| sdl.SDL_ReleaseGPUTexture(gpu, target);
        if (drawer.warm_atlas) |texture| sdl.SDL_ReleaseGPUTexture(gpu, texture);
        for (drawer.warm_targets.items) |target| sdl.SDL_ReleaseGPUTexture(gpu, target);
        if (drawer.warm_swapchain_target) |target| sdl.SDL_ReleaseGPUTexture(gpu, target);
        if (drawer.warm_hdr_target) |target| sdl.SDL_ReleaseGPUTexture(gpu, target);
        drawer.post.release(drawer.device);
        drawer.ffx.deinit(drawer.device);
        drawer.builtin.bloom.deinit(drawer.device);
        drawer.builtin.dof.deinit(drawer.device);
        drawer.light.release(drawer.device);
        drawer.pipelines.deinit(drawer.device);
        drawer.swapchain_pipelines.deinit(drawer.device);
        drawer.hdr_pipelines.deinit(drawer.device);
        for (drawer.samplers) |s| if (s) |handle| sdl.SDL_ReleaseGPUSampler(gpu, handle);
        for (drawer.arrays) |array| if (array.handle) |handle| sdl.SDL_ReleaseGPUTexture(gpu, handle);
    }

    pub fn deinit(drawer: *Drawer) void {
        drawer.scene.device = if (drawer.headless) null else drawer.device;
        if (comptime materials.live) drawer.live_listed.deinit(drawer.allocator);
        drawer.scene.deinit();
        if (!drawer.headless) drawer.releaseGpu();
        for (drawer.lazy_blocks.items) |block| {
            for (block) |*entry| drawer.freeLazyJob(entry);
            drawer.debugForgetBlock(block);
            drawer.allocator.destroy(block);
        }
        drawer.lazy_blocks.deinit(drawer.allocator);
        drawer.lazy_free.deinit(drawer.allocator);
        drawer.lazy_work.deinit(drawer.allocator);
        drawer.lazy_swaps.deinit(drawer.allocator);
        for (drawer.lazy_buffers.items) |pending| drawer.allocator.free(pending.bytes);
        drawer.lazy_buffers.deinit(drawer.allocator);
        for (drawer.arrays) |array| drawer.allocator.free(array.pages);
        drawer.queued.deinit(drawer.allocator);
        drawer.upload_pixels.deinit(drawer.allocator);
        drawer.hold_scratch.deinit(drawer.allocator);
        drawer.warm_targets.deinit(drawer.allocator);
        drawer.allocator.free(drawer.regions);
        drawer.batch.deinit(drawer.allocator);
        drawer.passes.deinit(drawer.allocator);
        drawer.paint_entries.deinit(drawer.allocator);
        drawer.frame_masks.deinit(drawer.allocator);
        drawer.last_paint.deinit(drawer.allocator);
        drawer.visible_runs.deinit(drawer.allocator);
        drawer.sprite_draws.deinit(drawer.allocator);
        drawer.particle_draws.deinit(drawer.allocator);
        drawer.particle_scratch.deinit(drawer.allocator);
        drawer.external_draws.deinit(drawer.allocator);
        drawer.post_draws.deinit(drawer.allocator);
        drawer.fx_list.deinit(drawer.allocator);
        drawer.fx_bytes.deinit(drawer.allocator);
        drawer.light_hooks.deinit(drawer.allocator, drawer.device, &drawer.light_scratch);
        drawer.fx_input.deinit(drawer.allocator);
        drawer.fx_idle.deinit(drawer.allocator);
        drawer.fx_order.deinit(drawer.allocator);
        drawer.ffx_list.deinit(drawer.allocator);
        drawer.ffx_bytes.deinit(drawer.allocator);
        drawer.ffx_order.deinit(drawer.allocator);
        drawer.frame_materials.deinit(drawer.allocator);
        for (drawer.materials.owned) |bytes| drawer.allocator.free(bytes);
        if (comptime materials.live) drawer.allocator.free(drawer.materials.builtin_owned);
        drawer.command_positions.deinit(drawer.allocator);
    }

    /// Releases the per-slot paint, sprite-instance and particle storage buffers, which grow to the largest frame seen
    /// and never shrink, and returns the GPU bytes released. The next frame that needs them makes them again, once. For
    /// a low-memory trim at the frame boundary (between `present` calls); a headless drawer holds none.
    pub fn trim(drawer: *Drawer) usize {
        if (drawer.headless) return 0;
        var freed: usize = 0;
        for (&drawer.slots) |*slot| {
            freed += slot.paint.trim(drawer.device, @sizeOf(draw.PaintEntry));
            freed += slot.instances.trim(drawer.device, @sizeOf(SpriteInstance));
            freed += slot.particles.trim(drawer.device, @sizeOf(ParticleInstance));
            slot.paint_revision = null;
            slot.resident_len = 0;
        }
        return freed;
    }

    pub fn wait(drawer: *Drawer) !void {
        std.debug.assert(!drawer.headless);
        try drawer.waitUnfenced();
        for (&drawer.slots) |*slot| try slot.wait(drawer.device);
    }

    /// Prime frame submission on the render thread during boot.
    pub fn warm(drawer: *Drawer, options: WarmOptions) !void {
        std.debug.assert(!drawer.headless);
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        try drawer.flushLazy();
        const device = drawer.device;
        const gpu = device.handle;
        if (options.target) |target| {
            if (target.device.handle != gpu) return error.WrongDevice;
        }
        // Cheap at boot; lets warm follow already-rendered frames.
        try drawer.wait();
        var window_size: DrawableSize.Pixels = .{ .width = 1, .height = 1 };
        const format = if (options.window) |window| blk: {
            const format = try drawer.windowFormat(window);
            window_size = try drawer.drawableSize(window);
            break :blk format;
        } else options.swapchain_format orelse drawer.swapchain_format;
        const width = options.width orelse window_size.width;
        const height = options.height orelse window_size.height;
        if (options.swapchain_format == sdl.SDL_GPU_TEXTUREFORMAT_INVALID) return error.SwapchainAcquire;
        // A boot frame with a masked UI layer builds the mask pipelines here, off the first real frame.
        if (options.frame) |boot| try drawer.ensureMasks(boot);
        if (options.frame) |boot| drawer.ensureParticleMaterials(boot);
        if (options.frame) |boot| try drawer.ensureTextMaterials(boot);
        _ = try drawer.pipelinesForFormat(format);
        drawer.refreshComposites();
        drawer.refreshFrameEffects();
        drawer.refreshEffects(false);
        // A digest read after `warm` is of no frame effects: the last frame's list is not this one's.
        drawer.ffx_list.clearRetainingCapacity();
        drawer.ffx_bytes.clearRetainingCapacity();
        if (options.frame) |boot| try drawer.ensureScene3d(boot, format);
        drawer.notifyFormats();
        drawer.atlas_slot = null;
        drawer.prefix = null;
        defer drawer.prefix = null;
        errdefer for (&drawer.arrays) |*array| array.rollback();

        const target: Target = if (options.target) |target|
            .{ .texture = target.texture, .width = target.width, .height = target.height }
        else blk: {
            _ = try rgbaBytes(width, height);
            // Retain the tiny attachments so Vulkan defers their allocating destruction to teardown.
            if (drawer.warm_target == null)
                drawer.warm_target = try device.image(1, 1, 1, dev.rgba, sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET, false);
            break :blk .{ .texture = drawer.warm_target, .width = width, .height = height, .scratch = true };
        };

        const sample: Frame = .{
            .clear = if (options.frame) |frame| frame.clear else black,
            .ui_commands = &.{.{ .solid = .{
                .dst = .{ .x = 0, .y = 0, .w = 1, .h = 1 },
                .tint = .{ .r = 255, .g = 255, .b = 255, .a = 0 },
                .paint_slot = 1,
            } }},
            .ui_paint_table = &.{ .{}, .{} },
        };
        const frame = options.frame orelse sample;
        try drawer.queueFrameText(frame.text);
        try drawer.prepareFrame(target, frame);
        if (drawer.batch.used == 0) {
            // Keep even clear-only offscreen passes when adding the fallback draw.
            var legacy: [3]Layer = undefined;
            const layers = try frame.orderedLayers(&legacy);
            const with_sample = try drawer.allocator.alloc(Layer, layers.len + 2);
            defer drawer.allocator.free(with_sample);
            @memcpy(with_sample[0..layers.len], layers);
            with_sample[layers.len..][0..2].* = .{
                .main,
                .{ .ui = .{ .commands = sample.ui_commands, .paint_table = sample.ui_paint_table } },
            };
            drawer.prefix = null;
            try drawer.prepareFrame(target, .{ .layers = with_sample, .clear = frame.clear });
        }
        try drawer.ensurePost(target.width, target.height);
        if (drawer.paint_entries.items.len == 1) try drawer.paint_entries.append(drawer.allocator, .{});
        const paints = std.mem.sliceAsBytes(drawer.paint_entries.items);
        const ranges = [_]VertexRange{.{ .begin = 0, .end = drawer.batch.used }};
        var instance_bytes: usize = 0;
        var particle_bytes: usize = 0;
        for (&drawer.slots) |*slot| {
            _ = try slot.paint.reserve(device, drawer.paint_entries.items.len, @sizeOf(draw.PaintEntry));
            _ = try drawer.stageVertices(slot, &ranges);
            try slot.paint.stage(device, 0, paints);
            slot.paint_revision = null;
            slot.resident_len = 0;
            instance_bytes = try drawer.stageInstances(slot);
            particle_bytes = try drawer.stageParticles(slot);
        }
        drawer.batch.resolveClips(drawer.paint_entries.items);
        const staging_bytes = drawer.atlasUploadBytes();
        const count = drawer.queued.items.len;
        // Fit the complete boot snapshot in one mapping even if normal frames split uploads.
        var needed: usize = 0;
        for (drawer.queued.items) |item|
            needed = try std.math.add(usize, std.mem.alignForward(usize, needed, 4), @as(usize, item.upload.w) * item.upload.h);
        const bytes = std.math.cast(u32, needed) orelse return error.AtlasUploadSize;
        try drawer.reserveAtlasStaging(@max(bytes, staging_bytes));
        const staging = drawer.atlas_staging.?;
        const regions = if (count > drawer.regions.len) try drawer.allocator.alloc(atlas.Region, count) else drawer.regions;
        defer if (count > drawer.regions.len) drawer.allocator.free(regions);

        const sample_region: atlas.Region = .{ .offset = 0, .layer = 0, .mode = .bitmap, .x = 0, .y = 0, .w = 1, .h = 1 };
        var cursor: UploadCursor = .{};
        const uploads: StagedAtlas = if (count == 0) blk: {
            if (drawer.warm_atlas == null)
                drawer.warm_atlas = try device.image(1, 1, 1, dev.coverage, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, true);
            const raw = sdl.SDL_MapGPUTransferBuffer(gpu, staging, false) orelse return error.TransferMap;
            @as(*u8, @ptrCast(raw)).* = 0;
            sdl.SDL_UnmapGPUTransferBuffer(gpu, staging);
            break :blk .{ .staging = staging, .regions = (&sample_region)[0..1], .scratch_texture = drawer.warm_atlas };
        } else .{
            .staging = staging,
            .regions = try drawer.stageUploadBatch(&cursor, staging, drawer.atlas_staging_capacity, regions),
        };
        std.debug.assert(cursor.item == count);

        var tracking = try WarmTracking.init(drawer, options, frame, target, uploads, format);
        defer tracking.deinit(drawer);
        errdefer drawer.finishExternal(false);
        const depth: usize = if (device.metal) warm_depth_metal else warm_depth_vulkan;
        var command_storage: [warm_pool_metal]?*sdl.SDL_GPUCommandBuffer = @splat(null);
        const commands = command_storage[0..depth];
        defer for (command_storage) |cmd| if (cmd) |pending| {
            _ = sdl.SDL_CancelGPUCommandBuffer(pending);
        };
        var fence_storage: [warm_depth_metal]?*sdl.SDL_GPUFence = @splat(null);
        const fences = fence_storage[0..depth];
        defer {
            // After a failed submit or wait, buffers may still run; SDL would recycle live fences.
            if (drawer.unfenced_submit and sdl.SDL_WaitForGPUIdle(gpu)) drawer.unfenced_submit = false;
            for (fences) |fence| if (fence) |submitted| sdl.SDL_ReleaseGPUFence(gpu, submitted);
        }

        try drawer.reserveExternal();
        // Textures created since the last submit get their first layout transition (SDL's Vulkan patch records it in a
        // preamble of the next submit): send that out in an empty buffer of its own, not in the first of a batch whose
        // siblings are still recording.
        drawer.unfenced_submit = true;
        if (!device.submit(try device.command())) return error.GpuSubmit;
        // Acquire the entire batch before submitting any of it so pool depth cannot depend on GPU timing.
        for (commands, 0..) |*out, i| {
            out.* = try device.command();
            try drawer.prepareExternal(out.*.?);
            _ = drawer.encodeFrame(out.*.?, &drawer.slots[i % slot_count], target, drawer.pipelines, 0, &ranges, paints.len, instance_bytes, particle_bytes, uploads);
            try tracking.encode(drawer, out.*.?, target);
        }
        drawer.unfenced_submit = true;
        for (commands, fences) |*out, *fence| {
            const cmd = out.*.?;
            out.* = null;
            fence.* = device.submitFenced(cmd) orelse return error.GpuSubmit;
        }
        // Metal only recycles completed command buffers on a device wait or another submit.
        const waited = if (device.metal)
            sdl.SDL_WaitForGPUIdle(gpu)
        else
            sdl.SDL_WaitForGPUFences(gpu, true, fences.ptr, @intCast(fences.len));
        if (!waited) {
            dev.Health.failed("warm wait");
            return error.GpuWait;
        }
        drawer.unfenced_submit = false;
        drawer.finishExternal(true);
        // The wait also recycles startup copies. Prime the next buffers in the Vulkan LIFO
        // pool and the full eight-buffer Metal pool.
        const recycled = if (device.metal) &command_storage else commands;
        for (recycled, 0..) |*out, i| {
            out.* = try device.command();
            try drawer.prepareExternal(out.*.?);
            _ = drawer.encodeFrame(out.*.?, &drawer.slots[i % slot_count], target, drawer.pipelines, 0, &ranges, paints.len, instance_bytes, particle_bytes, uploads);
            try tracking.encode(drawer, out.*.?, target);
        }
        for (recycled) |*out| {
            const cmd = out.*.?;
            out.* = null;
            if (!sdl.SDL_CancelGPUCommandBuffer(cmd)) return error.GpuCancel;
        }
        // Their prepares never ran: forget what they recorded.
        drawer.finishExternal(false);
        tracking.deinit(drawer);
        // Vulkan can allocate while reclaiming the temporary resources' memory regions.
        if (!device.metal) try WarmTracking.waitIdle(device);
        for (&drawer.arrays) |*array| array.committed = array.count;
        drawer.queued.clearRetainingCapacity();
        drawer.upload_pixels.clearRetainingCapacity();
    }

    fn waitUnfenced(drawer: *Drawer) !void {
        if (!drawer.unfenced_submit) return;
        if (!drawer.device.waitIdle()) return error.GpuWait;
        drawer.unfenced_submit = false;
    }

    /// Detects PNG or JPEG by signature and uploads RGBA pixels.
    pub fn loadImage(drawer: *Drawer, bytes: []const u8, options: TextureOptions) !Texture {
        if (try image.format(bytes) == .jpeg) return drawer.loadJpeg(bytes, options);
        const scratch = std.heap.c_allocator;
        const decoded = image.decodeCpu(scratch, bytes) catch |cpu_failure| switch (cpu_failure) {
            // SDL accepts a few malformed PNGs the CPU decoder rejects, such as bad chunk CRCs.
            // Size limits and allocation failures are final.
            error.ImageDecode => return drawer.loadPngWithOptions(bytes, options) catch |failure| switch (failure) {
                error.PngStream, error.PngDecode, error.PngConvert => error.ImageDecode,
                else => |other| other,
            },
            else => |other| return other,
        };
        defer decoded.deinit(scratch);
        return drawer.loadRgbaWithOptions(decoded.rgba, decoded.width, decoded.height, decoded.width * 4, options);
    }

    pub fn loadJpeg(drawer: *Drawer, jpeg: []const u8, options: TextureOptions) !Texture {
        const decoded = try image.decodeJpeg(jpeg);
        defer decoded.deinit();
        return drawer.loadRgbaWithOptions(decoded.pixels, decoded.width, decoded.height, decoded.width * 4, options);
    }

    pub fn loadPng(drawer: *Drawer, png: []const u8) !Texture {
        return drawer.loadPngWithOptions(png, .{});
    }

    fn loadPngWithOptions(drawer: *Drawer, png: []const u8, options: TextureOptions) !Texture {
        const rgba = try image.decodePng(png);
        defer sdl.SDL_DestroySurface(rgba);
        if (rgba.w <= 0 or rgba.h <= 0 or rgba.pitch <= 0) return error.InvalidTextureSize;
        const w: u32 = @intCast(rgba.w);
        const h: u32 = @intCast(rgba.h);
        const pitch: u32 = @intCast(rgba.pitch);
        const pixels: [*]const u8 = @ptrCast(rgba.pixels orelse return error.PngConvert);
        return drawer.loadRgbaWithOptions(pixels[0 .. @as(usize, pitch) * h], w, h, pitch, options);
    }

    pub fn loadRgba(drawer: *Drawer, pixels: []const u8, w: u32, h: u32, pitch: u32) !Texture {
        return drawer.loadRgbaWithOptions(pixels, w, h, pitch, .{});
    }

    pub fn loadRgbaWithOptions(drawer: *Drawer, pixels: []const u8, w: u32, h: u32, pitch: u32, options: TextureOptions) !Texture {
        return drawer.uploadPages(&.{.{ .pixels = pixels, .width = w, .height = h, .pitch = pitch }}, false, options);
    }

    /// Decode PNG or JPEG pages in layer order using only the CPU image decoder, or upload `.astc`
    /// pages without decoding. All pages must share one format and, for ASTC, one block size.
    pub fn loadImageArray(drawer: *Drawer, pages: []const []const u8, options: TextureOptions) !Texture {
        return drawer.loadImages(pages, null, options);
    }

    /// Load baked pages (PNG, JPEG or ASTC) and check their dimensions against set.pages.
    pub fn loadSpriteSet(drawer: *Drawer, set: anytype, pages: []const []const u8, options: TextureOptions) !Texture {
        if (pages.len != set.pages.len) return error.SpritePageMismatch;
        return drawer.loadImages(pages, set.pages, options);
    }

    /// `loadSpriteSet` plus one upload of the region table for `SpriteLayer`.
    pub fn loadSpriteSheet(drawer: *Drawer, set: anytype, pages: []const []const u8, options: TextureOptions) !SpriteSheet {
        // sprite-instanced.vert reads little-endian 7-word regions.
        comptime {
            const R = @TypeOf(set.regions[0]);
            std.debug.assert(@sizeOf(R) == 28 and builtin.cpu.arch.endian() == .little);
            std.debug.assert(@offsetOf(R, "page") == 0 and @offsetOf(R, "x") == 2 and @offsetOf(R, "y") == 4 and
                @offsetOf(R, "w") == 6 and @offsetOf(R, "h") == 8 and @offsetOf(R, "trim_x") == 10 and
                @offsetOf(R, "trim_y") == 12 and @offsetOf(R, "pivot_x") == 20 and @offsetOf(R, "pivot_y") == 24);
        }
        if (set.regions.len == 0) return error.SpriteSetEmpty;
        const count = std.math.cast(u32, set.regions.len) orelse return error.SpriteSetEmpty;
        const texture = try drawer.loadSpriteSet(set, pages, options);
        errdefer drawer.releaseTexture(texture);

        const device = drawer.device;
        const bytes = std.mem.sliceAsBytes(set.regions);
        const size = std.math.cast(u32, bytes.len) orelse return error.StorageSize;
        const regions = try buffer(device, sdl.SDL_GPU_BUFFERUSAGE_GRAPHICS_STORAGE_READ, size);
        errdefer sdl.SDL_ReleaseGPUBuffer(device.handle, regions);
        if (dev.Guard.composing()) {
            // The buffer exists; its contents arrive in the frame's copy pass, before any draw that reads them.
            const owned = try drawer.allocator.dupe(u8, bytes);
            errdefer drawer.allocator.free(owned);
            try drawer.lazy_buffers.append(drawer.allocator, .{ .buffer = regions, .bytes = owned });
            drawer.lazy_dirty = true;
            return .{ .texture = texture, .regions = regions, .region_count = count };
        }
        const transfer = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, size);
        defer sdl.SDL_ReleaseGPUTransferBuffer(device.handle, transfer);
        {
            const raw = sdl.SDL_MapGPUTransferBuffer(device.handle, transfer, false) orelse return error.TransferMap;
            defer sdl.SDL_UnmapGPUTransferBuffer(device.handle, transfer);
            @memcpy(@as([*]u8, @ptrCast(raw))[0..bytes.len], bytes);
        }
        const cmd = try device.command();
        const pass = sdl.SDL_BeginGPUCopyPass(cmd);
        sdl.SDL_UploadToGPUBuffer(pass, &.{ .transfer_buffer = transfer }, &.{ .buffer = regions, .size = size }, false);
        sdl.SDL_EndGPUCopyPass(pass);
        if (!device.submit(cmd)) return error.GpuSubmit;
        return .{ .texture = texture, .regions = regions, .region_count = count };
    }

    pub fn releaseSpriteSheet(drawer: *Drawer, sheet: SpriteSheet) void {
        drawer.releaseRegions(sheet.regions);
        drawer.releaseTexture(sheet.texture);
    }

    /// Releases a sprite sheet's region table alone (a reload replaces the table and keeps the texture token). SDL keeps
    /// it alive for submitted frames that read it.
    pub fn releaseRegions(drawer: *Drawer, regions: *sdl.SDL_GPUBuffer) void {
        var i: usize = 0;
        while (i < drawer.lazy_buffers.items.len) : (i += 1) {
            if (drawer.lazy_buffers.items[i].buffer != regions) continue;
            drawer.allocator.free(drawer.lazy_buffers.swapRemove(i).bytes);
            break;
        }
        sdl.SDL_ReleaseGPUBuffer(drawer.device.handle, regions);
    }

    /// Whether `.astc` pages with this block footprint can be uploaded and sampled as array layers.
    pub fn supportsAstc(drawer: *const Drawer, block: [2]u8) bool {
        const format_id = image.astcFormat(block) orelse return false;
        return drawer.supportsArray(format_id);
    }

    fn supportsArray(drawer: *const Drawer, format_id: sdl.SDL_GPUTextureFormat) bool {
        return sdl.SDL_GPUTextureSupportsFormat(drawer.device.handle, format_id, sdl.SDL_GPU_TEXTURETYPE_2D_ARRAY, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER);
    }

    fn loadImages(drawer: *Drawer, pages: []const []const u8, metadata: anytype, options: TextureOptions) !Texture {
        try drawer.checkArrayLayers(pages.len);
        const compressed = try image.format(pages[0]) == .astc;
        var width: u32 = 0;
        var height: u32 = 0;
        for (pages, 0..) |bytes, i| {
            if ((try image.format(bytes) == .astc) != compressed) return error.MixedTextureFormats;
            const size = try image.dimensions(bytes);
            if (@TypeOf(metadata) != @TypeOf(null)) {
                if (size.width != metadata[i].width or size.height != metadata[i].height) return error.SpritePageMismatch;
            }
            width = @max(width, size.width);
            height = @max(height, size.height);
        }
        if (compressed) return drawer.uploadAstc(pages, width, height, options);
        return drawer.uploadTexture(pages, width, height, true, options);
    }

    /// Uploads the blocks as they are. A smaller page fills the top left of its layer; the rest of
    /// that layer is left undefined.
    fn uploadAstc(drawer: *Drawer, pages: []const []const u8, w: u32, h: u32, options: TextureOptions) !Texture {
        const first = try image.astcInfo(pages[0]);
        var total: u32 = 0;
        for (pages) |bytes| {
            const info = try image.astcInfo(bytes);
            if (info.format != first.format) return error.MixedTextureFormats;
            // Upload regions are whole blocks.
            if (info.width % info.block[0] != 0 or info.height % info.block[1] != 0) return error.InvalidTextureSize;
            total = std.math.add(u32, total, @intCast(info.payloadLen())) catch return error.InvalidTextureSize;
        }
        if (options.mips) return error.AstcMips;
        if (!drawer.supportsArray(first.format)) return error.UnsupportedTextureFormat;
        const device = drawer.device;
        const layers: u32 = @intCast(pages.len);
        if (dev.Guard.composing() or options.reloadable) {
            const bytes = try drawer.allocator.alloc(u8, total);
            errdefer drawer.allocator.free(bytes);
            const infos = try drawer.allocator.alloc(LazyLayer, pages.len);
            errdefer drawer.allocator.free(infos);
            var offset: u32 = 0;
            for (pages, infos) |page, *out| {
                const info = image.astcInfo(page) catch unreachable; // Validated above.
                const payload = info.payload(page);
                @memcpy(bytes[offset..][0..payload.len], payload);
                out.* = .{ .width = info.width, .height = info.height, .offset = offset };
                offset += @intCast(payload.len);
            }
            return drawer.deferTexture(.{ .bytes = bytes, .width = w, .height = h, .layers = layers, .format = first.format, .usage = sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, .array = true, .levels = 1, .astc = infos });
        }
        const texture = try device.image(w, h, layers, first.format, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, true);
        errdefer sdl.SDL_ReleaseGPUTexture(device.handle, texture);
        const staging = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, total);
        defer sdl.SDL_ReleaseGPUTransferBuffer(device.handle, staging);
        {
            const raw = sdl.SDL_MapGPUTransferBuffer(device.handle, staging, false) orelse return error.TransferMap;
            defer sdl.SDL_UnmapGPUTransferBuffer(device.handle, staging);
            const dest: [*]u8 = @ptrCast(raw);
            var offset: usize = 0;
            for (pages) |bytes| {
                const payload = (image.astcInfo(bytes) catch unreachable).payload(bytes); // Validated above.
                @memcpy(dest[offset..][0..payload.len], payload);
                offset += payload.len;
            }
        }
        const cmd = try device.command();
        const pass = sdl.SDL_BeginGPUCopyPass(cmd);
        var offset: u32 = 0;
        for (pages, 0..) |bytes, layer| {
            const info = image.astcInfo(bytes) catch unreachable;
            sdl.SDL_UploadToGPUTexture(pass, &.{ .transfer_buffer = staging, .offset = offset }, &.{
                .texture = texture,
                .layer = @intCast(layer),
                .w = info.width,
                .h = info.height,
                .d = 1,
            }, false);
            offset += @intCast(info.payloadLen());
        }
        sdl.SDL_EndGPUCopyPass(pass);
        if (!device.submit(cmd)) return error.GpuSubmit;
        const bytes = dev.textureBytes(w, h, layers, 1, first.format);
        drawer.resident_bytes += bytes;
        return .{ .handle = texture, .width = w, .height = h, .owner = device.handle, .mips = false, .layers = layers, .bytes = bytes };
    }

    /// Upload RGBA8 pages in layer order, padding the right and bottom with transparent black.
    pub fn loadRgbaArray(drawer: *Drawer, pages: []const RgbaPage, options: TextureOptions) !Texture {
        try drawer.checkArrayLayers(pages.len);
        return drawer.uploadPages(pages, true, options);
    }

    fn checkArrayLayers(drawer: *const Drawer, count: usize) !void {
        if (count == 0) return error.InvalidTextureSize;
        if (count > @min(drawer.device.max_array_layers, 1 << 16)) return error.TextureArrayCapacity;
    }

    fn uploadPages(drawer: *Drawer, pages: []const RgbaPage, array: bool, options: TextureOptions) !Texture {
        std.debug.assert(!drawer.headless);
        var w: u32 = 0;
        var h: u32 = 0;
        for (pages) |page| {
            if (page.width == 0 or page.height == 0) return error.InvalidTextureSize;
            _ = try rgbaBytes(page.width, page.height);
            const stride = page.width * 4;
            if (page.pitch < stride or @as(u64, page.height - 1) * page.pitch + stride > page.pixels.len)
                return error.InvalidTextureSize;
            w = @max(w, page.width);
            h = @max(h, page.height);
        }
        return drawer.uploadTexture(pages, w, h, array, options);
    }

    fn uploadTexture(drawer: *Drawer, pages: anytype, w: u32, h: u32, array: bool, options: TextureOptions) !Texture {
        const layer_bytes = try rgbaBytes(w, h);
        const layers: u32 = @intCast(pages.len);
        const bytes = try rgbaArrayBytes(w, h, layers);
        const device = drawer.device;
        const levels = if (options.mips) std.math.log2_int(u32, @max(w, h)) + 1 else 1;
        const usage = sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER | (if (levels > 1) sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET else 0);
        if (array and !sdl.SDL_GPUTextureSupportsFormat(device.handle, dev.rgba, sdl.SDL_GPU_TEXTURETYPE_2D_ARRAY, usage))
            return error.TextureCreation;
        if (dev.Guard.composing() or options.reloadable) {
            const owned = try drawer.allocator.alloc(u8, bytes);
            errdefer drawer.allocator.free(owned);
            try fillPages(owned.ptr, pages, w, h, layer_bytes);
            return drawer.deferTexture(.{ .bytes = owned, .width = w, .height = h, .layers = layers, .format = dev.rgba, .usage = usage, .array = array, .levels = levels });
        }
        const texture = try device.imageWithLevels(w, h, layers, dev.rgba, usage, array, levels);
        errdefer sdl.SDL_ReleaseGPUTexture(device.handle, texture);
        const staging = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, bytes);
        defer sdl.SDL_ReleaseGPUTransferBuffer(device.handle, staging);
        {
            const raw = sdl.SDL_MapGPUTransferBuffer(device.handle, staging, false) orelse return error.TransferMap;
            defer sdl.SDL_UnmapGPUTransferBuffer(device.handle, staging);
            try fillPages(@ptrCast(raw), pages, w, h, layer_bytes);
        }
        const cmd = try device.command();
        const pass = sdl.SDL_BeginGPUCopyPass(cmd);
        for (0..layers) |layer| {
            sdl.SDL_UploadToGPUTexture(pass, &.{ .transfer_buffer = staging, .offset = @as(u32, @intCast(layer)) * layer_bytes }, &.{
                .texture = texture,
                .layer = @intCast(layer),
                .w = w,
                .h = h,
                .d = 1,
            }, false);
        }
        sdl.SDL_EndGPUCopyPass(pass);
        if (levels > 1) generateMips(device, cmd, texture, w, h, levels, layers);
        if (!device.submit(cmd)) return error.GpuSubmit;
        const resident = dev.textureBytes(w, h, layers, levels, dev.rgba);
        drawer.resident_bytes += resident;
        return .{ .handle = texture, .width = w, .height = h, .owner = device.handle, .mips = levels > 1, .layers = if (array) layers else 0, .bytes = resident };
    }

    /// Decodes (JPEG and PNG pages) and pads every page into `dest`, layer after layer.
    fn fillPages(dest: [*]u8, pages: anytype, w: u32, h: u32, layer_bytes: u32) !void {
        for (pages, 0..) |page, layer| {
            const padded = dest[layer * layer_bytes ..][0..layer_bytes];
            if (@TypeOf(page) == RgbaPage) {
                copyPage(padded, w, h, page);
            } else {
                const scratch = std.heap.c_allocator;
                const decoded = try image.decodeCpu(scratch, page);
                defer decoded.deinit(scratch);
                copyPage(padded, w, h, .{
                    .pixels = decoded.rgba,
                    .width = decoded.width,
                    .height = decoded.height,
                    .pitch = decoded.width * 4,
                });
            }
        }
    }

    fn copyPage(padded: []u8, width: u32, height: u32, page: RgbaPage) void {
        if (page.width != width or page.height != height) @memset(padded, 0);
        const stride = width * 4;
        const row_bytes = page.width * 4;
        for (0..page.height) |y| @memcpy(padded[y * stride ..][0..row_bytes], page.pixels[y * page.pitch ..][0..row_bytes]);
    }

    pub fn releaseTexture(drawer: *Drawer, texture: Texture) void {
        std.debug.assert(!drawer.headless);
        drawer.prefix = null;
        // SDL counts each command buffer's use of a resource, so a release while a submitted frame still reads the
        // texture only destroys it after that frame completes.
        if (drawer.lazyEntry(texture.handle)) |entry| {
            if (entry.redirect) |next| drawer.dropReload(entry, next);
            if (entry.follows) |token| token.redirect = null;
            if (entry.texture) |real| {
                sdl.SDL_ReleaseGPUTexture(drawer.device.handle, real);
                // The entry knows what it holds now; the caller's copy of the token may predate a reload swap.
                drawer.resident_bytes -|= entry.bytes;
            }
            drawer.freeLazyJob(entry);
            for (drawer.lazy_work.items, 0..) |queued, i| {
                if (queued != entry) continue;
                _ = drawer.lazy_work.swapRemove(i);
                break;
            }
            entry.* = .{};
            drawer.lazy_free.appendAssumeCapacity(entry);
            return;
        }
        drawer.resident_bytes -|= texture.bytes;
        sdl.SDL_ReleaseGPUTexture(drawer.device.handle, texture.handle);
    }

    /// The entry a token addresses, if `handle` is one of this drawer's tokens.
    fn lazyEntry(drawer: *const Drawer, handle: *sdl.SDL_GPUTexture) ?*Lazy {
        const at = @intFromPtr(handle);
        for (drawer.lazy_blocks.items) |block| {
            const base = @intFromPtr(block);
            if (at >= base and at < base + @sizeOf(LazyBlock)) return @ptrFromInt(at);
        }
        if (builtin.mode == .debug and debugForeignToken(drawer, at))
            std.debug.panic("texture token issued by another Drawer: a deferred texture belongs to the drawer that loaded it", .{});
        return null;
    }

    /// Starts a hot reload of the token `into` (a texture made with `reloadable`) with `from`, a texture just loaded with
    /// `reloadable` from the new bytes by any loader (`loadImage`, `loadSpriteSet`, ...): `into` keeps its handle, keeps
    /// drawing the old pixels, and after the frame boundary that uploads `from` (create, stage, submit) its GPU texture,
    /// size, layers, mips and byte count are replaced and the old GPU texture is released (SDL keeps it alive for frames
    /// still in flight). `from` is consumed: do not use or release it. Nothing is created here, so it is safe in `tick`;
    /// asserts outside the compose window. A second reload before the first lands replaces it. If the new texture cannot
    /// be created, `into` keeps the old one and `reload_failures` counts it (`reloadPending` turns false either way).
    /// Game-held `Texture` copies keep the old size: `textureInfo` gives the current one once `textureGeneration` moved.
    pub fn adoptReload(drawer: *Drawer, into: Texture, from: Texture) void {
        std.debug.assert(!dev.Guard.composing());
        const target = drawer.lazyEntry(into.handle) orelse @panic("adoptReload: the texture was not made with TextureOptions.reloadable");
        const next = drawer.lazyEntry(from.handle) orelse @panic("adoptReload: the new texture was not made with TextureOptions.reloadable");
        std.debug.assert(target != next and next.follows == null and next.redirect == null);
        if (target.redirect) |older| drawer.dropReload(target, older);
        target.redirect = next;
        next.follows = target;
        drawer.lazy_swaps.append(drawer.allocator, target) catch {
            // Out of memory for a pointer: give up the reload, keep the old texture.
            target.redirect = null;
            next.follows = null;
            drawer.releaseTexture(from);
            drawer.reload_failures += 1;
            return;
        };
        drawer.prefix = null;
        drawer.lazy_dirty = true;
    }

    /// True while a reload started by `adoptReload` has not landed (or failed) yet.
    pub fn reloadPending(drawer: *const Drawer, texture: Texture) bool {
        const entry = drawer.lazyEntry(texture.handle) orelse return false;
        return entry.redirect != null;
    }

    /// How many reload swaps of this token have landed; 0 for a real texture.
    pub fn textureGeneration(drawer: *const Drawer, texture: Texture) u32 {
        const entry = drawer.lazyEntry(texture.handle) orelse return 0;
        return entry.generation;
    }

    /// The token's current value: same handle, the size, layers, mips and bytes of what it draws now. A reload that changed
    /// the size is visible here once its swap landed; a game refreshes its copies from it when `textureGeneration` moved.
    pub fn textureInfo(drawer: *const Drawer, texture: Texture) Texture {
        const entry = drawer.lazyEntry(texture.handle) orelse return texture;
        var info = texture;
        info.width = entry.width;
        info.height = entry.height;
        info.layers = entry.layers;
        info.mips = entry.mips;
        info.bytes = entry.bytes;
        return info;
    }

    /// Cancels the reload of `target` that was heading for `next`, and frees `next`.
    fn dropReload(drawer: *Drawer, target: *Lazy, next: *Lazy) void {
        target.redirect = null;
        next.follows = null;
        for (drawer.lazy_swaps.items, 0..) |queued, i| {
            if (queued != target) continue;
            _ = drawer.lazy_swaps.swapRemove(i);
            break;
        }
        drawer.releaseTexture(.{ .handle = @ptrCast(next), .width = 0, .height = 0, .bytes = next.bytes });
    }

    /// After a frame's submit: lands every reload whose new texture is ready (the old GPU texture is released, the token
    /// now means the new one) and drops the ones whose new texture failed.
    fn commitSwaps(drawer: *Drawer) void {
        var i: usize = 0;
        while (i < drawer.lazy_swaps.items.len) {
            const target = drawer.lazy_swaps.items[i];
            const next = target.redirect.?;
            // A token still waiting for its own first upload lands the reload after it.
            if (target.state != .ready and target.state != .failed) {
                i += 1;
                continue;
            }
            switch (next.state) {
                .ready => {
                    if (target.texture) |old| {
                        sdl.SDL_ReleaseGPUTexture(drawer.device.handle, old);
                        drawer.resident_bytes -|= target.bytes;
                    }
                    target.texture = next.texture;
                    target.state = .ready;
                    target.width = next.width;
                    target.height = next.height;
                    target.layers = next.layers;
                    target.mips = next.mips;
                    target.bytes = next.bytes;
                    target.generation +%= 1;
                    target.redirect = null;
                    next.texture = null;
                    next.follows = null;
                    next.* = .{};
                    drawer.lazy_free.appendAssumeCapacity(next);
                },
                .failed => {
                    drawer.reload_failures += 1;
                    target.redirect = null;
                    next.follows = null;
                    next.* = .{};
                    drawer.lazy_free.appendAssumeCapacity(next);
                },
                else => {
                    i += 1;
                    continue;
                },
            }
            _ = drawer.lazy_swaps.swapRemove(i);
        }
    }

    /// Where a deferred texture's pixels went in the last staging buffer (null for a real texture); for tests.
    pub fn stagedOffset(drawer: *const Drawer, texture: Texture) ?u32 {
        const entry = drawer.lazyEntry(texture.handle) orelse return null;
        return entry.offset;
    }

    /// True when a texture requested during the compose window could not be created at the frame boundary (it draws as
    /// a solid). False for a real texture and for one that is pending or ready.
    pub fn textureFailed(drawer: *const Drawer, texture: Texture) bool {
        const entry = drawer.lazyEntry(texture.handle) orelse return false;
        return entry.state == .failed;
    }

    /// The GPU texture to bind for `handle`. A texture requested during the compose window has a placeholder handle
    /// until the frame boundary creates it; it resolves to `solid` before that and for good when its creation failed.
    /// Tokens belong to the drawer that issued them (Debug builds panic on a foreign one).
    pub fn resolve(drawer: *const Drawer, handle: *sdl.SDL_GPUTexture) *sdl.SDL_GPUTexture {
        const entry = drawer.lazyEntry(handle) orelse return handle;
        return switch (entry.state) {
            .staged, .ready => entry.texture.?,
            else => drawer.solid.?.handle,
        };
    }

    /// Debug-only registry of every drawer's blocks, so `resolve` can tell a foreign token from a real texture.
    const debug_blocks = struct {
        const capacity = 256;
        var slots: [capacity]std.atomic.Value(usize) = @splat(.init(0));
        var owners: [capacity]std.atomic.Value(usize) = @splat(.init(0));
    };

    fn debugRememberBlock(drawer: *const Drawer, block: *const LazyBlock) void {
        if (builtin.mode != .debug) return;
        for (&debug_blocks.slots, &debug_blocks.owners) |*slot, *owner| {
            if (slot.cmpxchgStrong(0, @intFromPtr(block), .acq_rel, .monotonic) != null) continue;
            owner.store(@intFromPtr(drawer), .release);
            return;
        }
    }

    fn debugForgetBlock(_: *const Drawer, block: *const LazyBlock) void {
        if (builtin.mode != .debug) return;
        for (&debug_blocks.slots) |*slot| _ = slot.cmpxchgStrong(@intFromPtr(block), 0, .acq_rel, .monotonic);
    }

    fn debugForeignToken(drawer: *const Drawer, at: usize) bool {
        for (&debug_blocks.slots, &debug_blocks.owners) |*slot, *owner| {
            const base = slot.load(.acquire);
            if (base != 0 and at >= base and at < base + @sizeOf(LazyBlock) and owner.load(.acquire) != @intFromPtr(drawer)) return true;
        }
        return false;
    }

    fn growLazy(drawer: *Drawer) !void {
        const block = try drawer.allocator.create(LazyBlock);
        errdefer drawer.allocator.destroy(block);
        @memset(block, .{});
        try drawer.lazy_blocks.append(drawer.allocator, block);
        errdefer _ = drawer.lazy_blocks.pop();
        const total = drawer.lazy_blocks.items.len * lazy_block_len;
        try drawer.lazy_free.ensureTotalCapacity(drawer.allocator, total);
        try drawer.lazy_work.ensureTotalCapacity(drawer.allocator, total);
        for (block) |*entry| drawer.lazy_free.appendAssumeCapacity(entry);
        drawer.debugRememberBlock(block);
    }

    /// Hands out an entry for `job`, whose pixels the drawer now owns. Drawer thread only, like every loader.
    fn deferTexture(drawer: *Drawer, job: LazyJob) !Texture {
        // On an error the caller still owns `job.bytes` and `job.astc`.
        if (drawer.lazy_free.items.len == 0) try drawer.growLazy();
        const owned = try drawer.allocator.create(LazyJob);
        owned.* = job;
        const entry = drawer.lazy_free.pop().?;
        const bytes = dev.textureBytes(job.width, job.height, job.layers, job.levels, job.format);
        entry.* = .{ .state = .pending, .job = owned, .width = job.width, .height = job.height, .layers = if (job.array) job.layers else 0, .mips = job.levels > 1, .bytes = bytes };
        drawer.lazy_work.appendAssumeCapacity(entry);
        drawer.lazy_dirty = true;
        return .{
            .handle = @ptrCast(entry),
            .width = job.width,
            .height = job.height,
            .owner = drawer.device.handle,
            .mips = job.levels > 1,
            .layers = if (job.array) job.layers else 0,
            .bytes = bytes,
        };
    }

    fn freeLazyJob(drawer: *Drawer, entry: *Lazy) void {
        const job = entry.job orelse return;
        drawer.allocator.free(job.bytes);
        drawer.allocator.free(job.astc);
        drawer.allocator.destroy(job);
        entry.job = null;
    }

    /// Frame boundary, step 1 (before the frame's command buffer exists): creates every deferred texture. A failed
    /// creation marks that texture `failed` (it draws as `solid`, `textureFailed` says so), is counted and logged, and
    /// does not fail the frame. Only a lost device does.
    fn createLazy(drawer: *Drawer) !void {
        for (drawer.lazy_work.items) |entry| {
            if (entry.state != .pending) continue;
            const job = entry.job.?;
            if (drawer.device.imageWithLevels(job.width, job.height, job.layers, job.format, job.usage, job.array, job.levels)) |texture| {
                entry.texture = texture;
                entry.state = .created;
                drawer.resident_bytes += dev.textureBytes(job.width, job.height, job.layers, job.levels, job.format);
            } else |err| {
                if (err == error.DeviceLost) return err;
                dev.Health.report("deferred texture {d}x{d}x{d} could not be created ({s}); it draws as a solid", .{ job.width, job.height, job.layers, hostlog.errorText(err) });
                drawer.lazy_failures += 1;
                drawer.freeLazyJob(entry);
                entry.state = .failed;
            }
        }
    }

    /// `stageLazy`, but a burst that cannot be staged (the transfer buffer cannot be created, or the pixels are too big
    /// for one) does not fail every following frame: the textures of the burst are marked failed (they draw as `solid`,
    /// like a texture whose creation failed) and the rest, the small region tables, are staged again. Only a lost device
    /// or a failure of that second try is an error.
    fn stageLazyRecovering(drawer: *Drawer) !void {
        const uploads = drawer.frame_uploads;
        const upload_bytes = drawer.frame_upload_bytes;
        drawer.stageLazy() catch |err| {
            if (err == error.DeviceLost) return err;
            dev.Health.report("deferred texture upload could not be staged ({s}); its textures draw as solids", .{hostlog.errorText(err)});
            for (drawer.lazy_work.items) |entry| {
                if (entry.state != .created and entry.state != .staged) continue;
                const job = entry.job.?;
                drawer.resident_bytes -|= dev.textureBytes(job.width, job.height, job.layers, job.levels, job.format);
                sdl.SDL_ReleaseGPUTexture(drawer.device.handle, entry.texture.?);
                entry.texture = null;
                drawer.freeLazyJob(entry);
                entry.state = .failed;
                drawer.lazy_failures += 1;
            }
            drawer.frame_uploads = uploads;
            drawer.frame_upload_bytes = upload_bytes;
            try drawer.stageLazy();
        };
    }

    /// Step 2: copies the pixels of every created texture and every waiting region table into the staging buffer, each
    /// at a 16-byte aligned offset (an ASTC upload must start on a block, and RGBA pixels before it would leave it odd).
    /// Entries stay `staged` (and their pixels kept) until `commitLazy`, so a frame that fails before its submit retries.
    fn stageLazy(drawer: *Drawer) !void {
        var total: u64 = 0;
        for (drawer.lazy_work.items) |entry| {
            if (entry.state == .created or entry.state == .staged) {
                total = std.mem.alignForward(u64, total, lazy_align) + entry.job.?.bytes.len;
                drawer.frame_uploads += 1;
            }
        }
        for (drawer.lazy_buffers.items) |pending| {
            total = std.mem.alignForward(u64, total, lazy_align) + pending.bytes.len;
            drawer.frame_uploads += 1;
        }
        drawer.frame_upload_bytes += total;
        if (total == 0) return;
        const size = std.math.cast(u32, total) orelse return error.StorageSize;
        const gpu = drawer.device.handle;
        if (drawer.lazy_staging == null or size > drawer.lazy_staging_size) {
            if (drawer.lazy_staging) |old| sdl.SDL_ReleaseGPUTransferBuffer(gpu, old);
            drawer.lazy_staging = null;
            const capacity = std.math.ceilPowerOfTwo(u32, @max(size, 64 * 1024)) catch size;
            drawer.lazy_staging = try drawer.device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, capacity);
            drawer.lazy_staging_size = capacity;
        }
        const staging = drawer.lazy_staging.?;
        const raw = sdl.SDL_MapGPUTransferBuffer(gpu, staging, true) orelse return error.TransferMap;
        defer sdl.SDL_UnmapGPUTransferBuffer(gpu, staging);
        const dest: [*]u8 = @ptrCast(raw);
        var offset: u32 = 0;
        for (drawer.lazy_work.items) |entry| {
            if (entry.state != .created and entry.state != .staged) continue;
            const bytes = entry.job.?.bytes;
            offset = std.mem.alignForward(u32, offset, lazy_align);
            @memcpy(dest[offset..][0..bytes.len], bytes);
            entry.offset = offset;
            entry.state = .staged;
            offset += @intCast(bytes.len);
        }
        for (drawer.lazy_buffers.items) |*pending| {
            offset = std.mem.alignForward(u32, offset, lazy_align);
            @memcpy(dest[offset..][0..pending.bytes.len], pending.bytes);
            pending.offset = offset;
            offset += @intCast(pending.bytes.len);
        }
    }

    /// Step 3: records the uploads and mip generation into the frame's own command buffer, ahead of its render passes.
    fn encodeLazy(drawer: *Drawer, cmd: *sdl.SDL_GPUCommandBuffer) void {
        const timing = gpu_timing.scope(cmd, .upload);
        defer timing.end();
        const staging = drawer.lazy_staging orelse return;
        const copy = sdl.SDL_BeginGPUCopyPass(cmd);
        for (drawer.lazy_work.items) |entry| {
            if (entry.state != .staged) continue;
            const job = entry.job.?;
            if (job.astc.len != 0) {
                for (job.astc, 0..) |page, layer| {
                    sdl.SDL_UploadToGPUTexture(copy, &.{ .transfer_buffer = staging, .offset = entry.offset + page.offset }, &.{
                        .texture = entry.texture,
                        .layer = @intCast(layer),
                        .w = page.width,
                        .h = page.height,
                        .d = 1,
                    }, false);
                }
                continue;
            }
            const layer_bytes = job.width * job.height * 4;
            for (0..job.layers) |layer| {
                sdl.SDL_UploadToGPUTexture(copy, &.{ .transfer_buffer = staging, .offset = entry.offset + @as(u32, @intCast(layer)) * layer_bytes }, &.{
                    .texture = entry.texture,
                    .layer = @intCast(layer),
                    .w = job.width,
                    .h = job.height,
                    .d = 1,
                }, false);
            }
        }
        for (drawer.lazy_buffers.items) |pending| {
            sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = staging, .offset = pending.offset }, &.{ .buffer = pending.buffer, .size = @intCast(pending.bytes.len) }, false);
        }
        sdl.SDL_EndGPUCopyPass(copy);
        for (drawer.lazy_work.items) |entry| {
            if (entry.state != .staged) continue;
            const job = entry.job.?;
            if (job.levels > 1) generateMips(drawer.device, cmd, entry.texture.?, job.width, job.height, job.levels, job.layers);
        }
    }

    /// After the frame's submit succeeded: the pixels are on their way, drop the CPU copies and the work list.
    fn commitLazy(drawer: *Drawer) void {
        if (!drawer.lazy_dirty) return;
        var i: usize = 0;
        while (i < drawer.lazy_work.items.len) {
            const entry = drawer.lazy_work.items[i];
            if (entry.state == .staged) {
                drawer.freeLazyJob(entry);
                entry.state = .ready;
            }
            if (entry.state == .ready or entry.state == .failed) _ = drawer.lazy_work.swapRemove(i) else i += 1;
        }
        drawer.commitSwaps();
        for (drawer.lazy_buffers.items) |pending| drawer.allocator.free(pending.bytes);
        drawer.lazy_buffers.clearRetainingCapacity();
        // The submitted command buffer holds its own reference to the transfer buffer. Keep it for the next load unless
        // a one-off burst made it big.
        if (drawer.lazy_staging_size > lazy_staging_keep) {
            if (drawer.lazy_staging) |staging| sdl.SDL_ReleaseGPUTransferBuffer(drawer.device.handle, staging);
            drawer.lazy_staging = null;
            drawer.lazy_staging_size = 0;
        }
        drawer.lazy_dirty = false;
    }

    /// Creates and uploads every deferred texture now, with a command buffer of its own, and waits for it. `warm` and the
    /// frame loop's callers outside the compose window use it; the frame itself does this inside `renderTarget`.
    pub fn flushLazy(drawer: *Drawer) !void {
        std.debug.assert(!drawer.headless);
        std.debug.assert(!dev.Guard.composing()); // Inside the compose window this would create and submit mid-frame.
        if (!drawer.lazy_dirty) return;
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        try drawer.waitUnfenced();
        try drawer.createLazy();
        try drawer.stageLazyRecovering();
        const cmd = try drawer.device.command();
        drawer.encodeLazy(cmd);
        const fence = drawer.device.submitFenced(cmd) orelse {
            drawer.unfenced_submit = true;
            return error.GpuSubmit;
        };
        defer sdl.SDL_ReleaseGPUFence(drawer.device.handle, fence);
        if (!drawer.device.waitFence(fence)) return error.GpuWait;
        drawer.commitLazy();
    }

    fn makeIndices(drawer: *Drawer) !*sdl.SDL_GPUBuffer {
        const device = drawer.device;
        const bytes = drawer.options.max_quads * (6 * @sizeOf(u32));
        const ib = try buffer(device, sdl.SDL_GPU_BUFFERUSAGE_INDEX, bytes);
        errdefer sdl.SDL_ReleaseGPUBuffer(device.handle, ib);
        const transfer = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, bytes);
        defer sdl.SDL_ReleaseGPUTransferBuffer(device.handle, transfer);
        const raw = sdl.SDL_MapGPUTransferBuffer(device.handle, transfer, false) orelse return error.TransferMap;
        const indices: [*]u32 = @ptrCast(@alignCast(raw));
        for (0..drawer.options.max_quads) |i| {
            const n: u32 = @intCast(i * 4);
            indices[i * 6 ..][0..6].* = .{ n, n + 2, n + 1, n + 2, n + 3, n + 1 };
        }
        sdl.SDL_UnmapGPUTransferBuffer(device.handle, transfer);
        const cmd = try device.command();
        const pass = sdl.SDL_BeginGPUCopyPass(cmd);
        sdl.SDL_UploadToGPUBuffer(pass, &.{ .transfer_buffer = transfer }, &.{ .buffer = ib, .size = bytes }, false);
        sdl.SDL_EndGPUCopyPass(pass);
        if (!device.submit(cmd)) return error.GpuSubmit;
        return ib;
    }

    fn prepare(drawer: *Drawer, layers: []const Layer, main: Target, clear: draw.Color, head: ?UiLayer, head_quads: usize) !void {
        const tuning = if (dev_enabled) dev_builtins.active() else null;
        drawer.passes.clearRetainingCapacity();
        drawer.scene.reset();
        drawer.frame_view_count = 0;
        drawer.batch.reset(if (drawer.prefix) |prefix| prefix.moving_clips else 0);
        drawer.batch.beginPass(main.width, main.height);
        drawer.sprite_draws.clearRetainingCapacity();
        drawer.particle_draws.clearRetainingCapacity();
        drawer.particle_scratch.clearRetainingCapacity();
        drawer.external_draws.clearRetainingCapacity();
        drawer.post_draws.clearRetainingCapacity();
        drawer.fx_list.clearRetainingCapacity();
        drawer.fx_idle.clearRetainingCapacity();
        drawer.fx_refused = 0;
        drawer.comp_refused = 0;
        drawer.fx_bytes.clearRetainingCapacity();
        drawer.bracket_depth = null;
        drawer.builtin.bloom.wanted = 0;
        drawer.frame_serial +%= 1;
        drawer.post.fx_frame = .{};
        drawer.frame_post = false;
        drawer.frame_dof = false;
        if (drawer.frame_materials.items.len > 1) @memset(&drawer.material_index, 0);
        drawer.frame_materials.items.len = 1;
        drawer.last_material = null;
        drawer.last_material_index = 0;
        if (!drawer.material_overflow_frame) drawer.material_overflow_logged = false;
        drawer.material_overflow_frame = false;
        drawer.batch.material = 0;
        drawer.batch.material_pad = 0;
        drawer.instance_count = 0;
        drawer.particle_count = 0;
        drawer.particle_fallbacks = 0;
        var active: RenderPass = .{ .clear = clear, .first_run = 0 };
        var main_started = false;
        var post_open = false;
        // The open bracket runs (post on, or lighting on and a `lights` layer inside), whether the frame had a `lights`
        // layer in a bracket yet, and whether this bracket's `lights` layer was reached (the multiply is then in the world pass).
        var bracket_on = false;
        var lights_seen = false;
        var lights_applied = false;
        var lit_direct = false;
        drawer.light_frame = null;
        drawer.light_hooks.reset();
        const post_on = drawer.post.on();
        const sample: batch.Sample = if (drawer.options.linear) .sprite_linear else .sprite_point;
        if (drawer.prefix) |prefix| {
            const base = drawer.paint_entries.items.len - 1;
            try drawer.appendPaint(head.?.paint_table);
            try drawer.appendMasks(head.?, base);
            drawer.batch.used = prefix.vertices;
            drawer.batch.run_count = prefix.runs;
            // The previous suffix may have extended the last prefix run.
            if (prefix.last) |last| drawer.batch.runs[prefix.runs - 1] = last;
        } else if (head) |display| {
            try drawer.prepareUi(display, sample, true);
            const runs = drawer.batch.run_count;
            if (display.paint_table.len > 1 and runs > 1)
                try drawer.visible_runs.ensureTotalCapacity(drawer.allocator, runs - 1);
            drawer.prefix = .{
                .layer = display,
                .width = main.width,
                .height = main.height,
                .linear = drawer.options.linear,
                .sdf_spread = drawer.options.sdf_spread,
                .sdf_scale_override = drawer.options.sdf_scale_override,
                .binding_fingerprint = bindingFingerprint(display),
                .fingerprint = if (check_revision) uiFingerprint(display.commands) else {},
                .quad_capacity = head_quads,
                .vertices = drawer.batch.used,
                .runs = runs,
                .moving_clips = drawer.batch.moving_clips.items.len,
                .last = if (runs > 0) drawer.batch.runs[runs - 1] else null,
            };
            drawer.prefix_builds += 1;
            for (&drawer.slots) |*slot| {
                slot.prefix_uploaded = false;
                slot.dirty_vertices.len = 0;
            }
        }
        for (layers, 0..) |layer, layer_index| switch (layer) {
            .world => |commands| {
                try drawer.world(commands, sample);
            },
            .sprites => |sprites| {
                try drawer.spriteLayer(sprites, sample);
            },
            .particles => |particles| {
                try drawer.particleLayer(particles, sample);
            },
            .external => |external| {
                try drawer.externalLayer(external);
            },
            .ui => |display| {
                if (drawer.scene.hasViews()) try drawer.viewPasses(display);
                try drawer.prepareUi(display, sample, false);
            },
            .scene3d => |scene| {
                try drawer.scenePass(&active, main, &main_started, if (tuning) |settings| settings.sceneParams(scene) else scene);
            },
            .offscreen => |next| {
                if (post_open) return error.PostLayerOrder;
                if (next.target.device.handle != drawer.device.handle) return error.WrongDevice;
                if (next.target.texture == main.texture) return error.PrimaryTargetAlias;
                if (try drawer.finishPass(active, main, false)) main_started = true;
                active = .{ .offscreen = next.target, .clear = next.clear, .first_run = drawer.batch.run_count };
                drawer.batch.beginPass(next.target.width, next.target.height);
            },
            .post_world => {
                if (post_open) return error.PostNested;
                if (active.offscreen != null) return error.PostNotOnMain;
                post_open = true;
                lights_applied = false;
                // The light layer of this bracket, found ahead so its pass is recorded before the world pass (the multiply is
                // then a run of the world pass, wherever the `lights` layer sits: layers after it draw unlit, and bloom).
                const lights = bracketLights(layers[layer_index + 1 ..]);
                if (lights != null) {
                    if (lights_seen) return error.LightsRepeated;
                    lights_seen = true;
                    if (drawer.light.enabled) try validateLights(lights.?.*);
                }
                const lit = lights != null and drawer.light.on();
                // Lights with post off: no effect reads the world, so a world target and a copy of it to the output would only cost
                // a pass (2 to 3 ms on a Mali-G57). The light pass is recorded as usual and the world and the multiply draw into the
                // primary pass, which nothing has drawn yet. A 3D scene in the bracket keeps the world pass (its depth of field,
                // depth and pixel grid belong to it).
                lit_direct = lit and !post_on and !main_started and active.isMain() and active.scene == null and active.first_run == drawer.batch.run_count and bracketPlain(layers[layer_index + 1 ..]);
                bracket_on = (post_on or lit) and !lit_direct;
                if (!bracket_on and !lit_direct) continue;
                const logical = if (lit_direct) [2]u32{ main.width, main.height } else postfx.logicalSize(drawer.post.effective(), main.width, main.height);
                if (bracket_on) {
                    drawer.frame_post = true;
                    if (try drawer.finishPass(active, main, false)) main_started = true;
                }
                if (lit) try drawer.lightPass(main, logical, lights.?.*, sample, if (dev_enabled) tuning else {});
                if (lit_direct) {
                    // The primary pass goes on after the light pass, from the runs the light pass left.
                    active.first_run = drawer.batch.run_count;
                    drawer.batch.beginPass(main.width, main.height);
                } else {
                    active = .{ .post = .world, .clear = clear, .first_run = drawer.batch.run_count };
                    drawer.batch.beginPass(logical[0], logical[1]);
                }
            },
            .post => |params| {
                if (!post_open) return error.PostUnpaired;
                post_open = false;
                if (!bracket_on) {
                    try drawer.noteIdle(params.effects);
                    if (params.composite != null) _ = drawer.refuseComposite();
                    continue;
                }
                try drawer.finishPost(&active, &main_started, if (tuning) |settings| settings.postParams(params) else params, main, clear);
            },
            .lights => {
                if (!post_open) return error.LightsNotInPost;
                if (lights_applied) return error.LightsRepeated;
                lights_applied = true;
                if (!(bracket_on or lit_direct) or !drawer.light.on()) continue;
                // The multiply: the lit world is what the world target holds when the layers after this one draw on it.
                drawer.batch.lightApplyRun(drawer.solid.?);
            },
            .main => {
                if (post_open) return error.PostLayerOrder;
                if (active.offscreen == null) continue;
                _ = try drawer.finishPass(active, main, false);
                active = .{ .clear = if (main_started) null else clear, .first_run = drawer.batch.run_count };
                drawer.batch.beginPass(main.width, main.height);
            },
        };
        if (post_open) return error.PostUnpaired;
        if (try drawer.finishPass(active, main, !main_started)) main_started = true;
        if (!main_started) {
            drawer.passes.appendAssumeCapacity(.{
                .clear = clear,
                .first_run = drawer.batch.run_count,
                .end_run = drawer.batch.run_count,
            });
        }
    }

    /// A `scene3d` layer: the scene gets a pass of its own on the active target, and the active pass resumes after it
    /// loading what the scene drew. An active pass with no runs yet becomes the scene pass (it keeps its clear).
    fn scenePass(drawer: *Drawer, active: *RenderPass, main: Target, main_started: *bool, scene: s3.Scene3d) !void {
        // The active pass's size: an offscreen target's, the world pass of post-processing's logical size (the drawable, plus
        // the overscan texel in pixel-art mode), else the main target's.
        const size: [2]u32 = if (active.offscreen) |t| .{ t.width, t.height } else if (active.post == .world) postfx.logicalSize(drawer.post.effective(), main.width, main.height) else .{ main.width, main.height };
        const w = size[0];
        const h = size[1];
        // Depth of field works on the HDR world colour: only a scene drawing into the post world target has it.
        var added = scene;
        if (added.dof != null and active.post != .world) {
            added.dof = null;
            drawer.scene.stats.dof_ignored += 1;
        }
        // Only a post bracket's effects read a kept depth (a lights-only bracket with post off has none).
        if (active.post != .world or !drawer.post.on()) added.keep_depth = false;
        // The pixel grid billboards with `pixel_scale` snap to: the world target's pixels per layer unit (more or fewer than 1 on a scaled
        // world target or in pixel-art mode).
        drawer.scene.pixel_grid = .{ 1, 1 };
        if (active.post == .world and active.offscreen == null and w != 0 and h != 0) {
            const physical = postfx.physicalSize(drawer.post.effective(), main.width, main.height);
            drawer.scene.pixel_grid = .{ @as(f32, @floatFromInt(physical[0])) / @as(f32, @floatFromInt(w)), @as(f32, @floatFromInt(physical[1])) / @as(f32, @floatFromInt(h)) };
        }
        const index = try drawer.scene.addScene(added, w, h);
        if (drawer.scene.dof_frame) |dof_index| if (dof_index == index) {
            drawer.frame_dof = true;
        };
        // The open bracket's effects may sample this scene's depth when it keeps it (`PassParams.depth`).
        if (active.post == .world and drawer.scene.keepsDepth(index)) drawer.bracket_depth = index;
        const at = drawer.batch.run_count;
        var pass: RenderPass = undefined;
        if (active.first_run == at and active.scene == null) {
            pass = active.*;
        } else {
            if (try drawer.finishPass(active.*, main, false)) main_started.* = true;
            pass = .{ .offscreen = active.offscreen, .post = active.post, .post_draw = active.post_draw, .clear = null, .first_run = at };
        }
        switch (scene.clear) {
            .color_depth => |c| pass.clear = c,
            // The colour itself is the fog's, encoded for the target when the pass is encoded (`State.encode`).
            .fog => if (scene.distance_fog != null) {
                pass.clear = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
            },
            else => {},
        }
        pass.first_run = at;
        pass.end_run = at;
        pass.scene = index;
        drawer.passes.appendAssumeCapacity(pass);
        if (pass.isMain()) main_started.* = true;
        active.* = .{ .offscreen = pass.offscreen, .post = pass.post, .post_draw = pass.post_draw, .clear = null, .first_run = at };
        drawer.batch.beginPass(w, h);
    }

    /// Gives every registered 3D view a UI layer names (`draw.Command.view3d`) a pass of its own, rendered ahead of the
    /// frame's other passes into the view's drawer-owned colour texture. The view's quad is then an ordinary UI quad.
    fn viewPasses(drawer: *Drawer, display: UiLayer) !void {
        if (!mayHaveViews(display)) return;
        for (display.commands) |*cmd| {
            const v = switch (cmd.*) {
                .view3d => |*view| view,
                else => continue,
            };
            const registered = drawer.scene.viewFor(v.id) orelse continue;
            if (drawer.viewThisFrame(v.id)) continue;
            // A view with no slot, or past the frame's limit, draws nothing; the frame still renders.
            if (drawer.frame_view_count == s3.max_views) continue;
            const w = viewPixels(v.dst.w);
            const h = viewPixels(v.dst.h);
            const target = try drawer.scene.viewTarget(drawer.device, v.id, w, h) orelse continue;
            drawer.frame_views[drawer.frame_view_count] = v.id;
            drawer.frame_view_count += 1;
            var scene = registered.scene(registered.ctx, w, h);
            // The view renders into the corner of its (bucket-sized) texture that its pixel size covers.
            scene.viewport = .{ .x = 0, .y = 0, .width = @floatFromInt(w), .height = @floatFromInt(h) };
            // The frame's one fog volume belongs to the world's scene, not to a UI view (docs/3d.md "Volumetric fog"); so do
            // the occlusion, the depth of field and the soft particles.
            scene.fog = null;
            scene.ao = null;
            scene.dof = null;
            scene.soft_particles = false;
            scene.keep_depth = false;
            drawer.scene.pixel_grid = .{ 1, 1 };
            const index = try drawer.scene.addScene(scene, target.tw, target.th);
            const at = drawer.batch.run_count;
            // The texture holds premultiplied colour, so the clear is premultiplied too.
            const clear: draw.Color = switch (scene.clear) {
                .color_depth => |c| premultiplied(c),
                .fog => if (scene.distance_fog != null) draw.Color{ .r = 0, .g = 0, .b = 0, .a = 255 } else .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                else => .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            };
            drawer.passes.appendAssumeCapacity(.{
                .offscreen = .{ .device = drawer.device, .texture = target.texture orelse drawer.solid.?.handle, .width = target.tw, .height = target.th },
                .clear = clear,
                .first_run = at,
                .end_run = at,
                .scene = index,
            });
        }
    }

    fn premultiplied(c: draw.Color) draw.Color {
        const a: u16 = c.a;
        return .{ .r = @intCast((c.r * a + 127) / 255), .g = @intCast((c.g * a + 127) / 255), .b = @intCast((c.b * a + 127) / 255), .a = c.a };
    }

    fn viewPixels(v: f32) u32 {
        if (!(v >= 1)) return 1;
        return @intFromFloat(@min(@ceil(v), 4096));
    }

    fn viewThisFrame(drawer: *const Drawer, id: u16) bool {
        for (drawer.frame_views[0..drawer.frame_view_count]) |seen| if (seen == id) return true;
        return false;
    }

    /// True when a UI layer carries a command for a registered 3D view: its view textures change every frame, so the
    /// layer cannot be the retained prefix.
    fn hasViewCommands(drawer: *const Drawer, display: UiLayer) bool {
        return drawer.scene.hasViews() and mayHaveViews(display);
    }

    /// Whether a UI layer holds a `view3d` command: its flag when the caller gave one, else a scan.
    fn mayHaveViews(display: UiLayer) bool {
        if (display.has_view3d) |known| return known;
        for (display.commands) |*cmd| if (cmd.* == .view3d) return true;
        return false;
    }

    /// True when a UI layer of the frame has a `view3d` command a registered view will draw.
    fn hasViewLayer(drawer: *const Drawer, frame: Frame) bool {
        if (!drawer.scene.hasViews()) return false;
        for (frame.layers) |layer| if (layer == .ui and drawer.hasViewCommands(layer.ui)) return true;
        for (frame.ui_commands) |*cmd| if (cmd.* == .view3d) return true;
        return false;
    }

    /// Return whether the primary attachment was recorded.
    fn finishPass(drawer: *Drawer, active: RenderPass, main: Target, require_main: bool) !bool {
        const end = drawer.batch.run_count;
        // An empty primary pass is dropped. An empty world pass is dropped only when it has no clear: that is the world pass a
        // `scene3d` layer resumed (its scene pass has stored to the target), whose LOAD/STORE would read and write the whole target
        // for nothing. A world pass with a clear stays even when empty: it clears the world target the chain then reads.
        if (active.first_run == end) {
            if (active.isMain() and !require_main) return false;
            if (active.post == .world and active.clear == null) return false;
        }
        // The world target is no texture a game can name, so nothing can feed back into it.
        const attachment = if (active.offscreen) |target| target.texture else if (active.post != .none) null else main.texture;
        for (drawer.batch.runs[active.first_run..end]) |run| {
            if (run.owner) |owner| if (owner != drawer.device.handle) return error.WrongDevice;
            if (run.texture == attachment) return error.TextureFeedback;
        }
        var pass = active;
        pass.end_run = end;
        drawer.passes.appendAssumeCapacity(pass);
        return active.isMain();
    }

    /// Ends the world pass at a `post` layer: records the bloom levels and the composite run, and resumes the primary
    /// target for the layers on top.
    fn finishPost(drawer: *Drawer, active: *RenderPass, main_started: *bool, params: postfx.Params, main: Target, clear: draw.Color) !void {
        const config = drawer.post.effective();
        const effects = config.resolve().effects;
        if (effects.grade and params.grade.strength > 0) if (params.grade.lut) |lut| {
            if (lut.owner) |owner| if (owner != drawer.device.handle) return error.WrongDevice;
            // The live texture: a reloaded LUT may have another N than the game's copy of the value.
            if (postfx.lutSize(drawer.textureInfo(lut)) == null) return error.BadLut;
            if (lut.handle == main.texture) return error.TextureFeedback;
        };
        _ = try drawer.finishPass(active.*, main, false);
        const size = postfx.physicalSize(config, main.width, main.height);
        const levels: u8 = if (params.bloom.intensity > 0) postfx.mipCount(config, size[0], size[1]) else 0;
        const index: u32 = @intCast(drawer.post_draws.items.len);
        const at = drawer.batch.run_count;
        const dof = drawer.frame_dof;
        drawer.frame_dof = false;
        const depth_scene = drawer.bracket_depth;
        drawer.bracket_depth = null;
        const pixel_art = postfx.pixelArt(config, main.height);
        // The effects are accepted (CPU) before the passes are listed: their stages say where each goes. The bloom and the depth of field are
        // among them (the built-ins), at the ends of `hdr_scene`.
        const input = try drawer.builtinEffects(params, levels, dof, size);
        const plan: FxPlan = if (input.len != 0) try drawer.acceptPostEffects(input, index, size, main, pixel_art) else .{};
        const through_look = pixel_art or plan.count(.ldr) + plan.count(.final) != 0;
        const composite: ?CompositeRef = if (params.composite) |c| (if (drawer.post.on()) drawer.acceptComposite(c, index, size, main, pixel_art, through_look) else drawer.refuseComposite()) else null;
        drawer.appendFx(plan, .hdr_scene, at, index);
        drawer.appendFx(plan, .hdr_pre_composite, at, index);
        // Pixel-art mode, or an effect after the composite: the chain runs at the world target's size into the look target, the primary pass only upscales or copies it.
        if (through_look)
            drawer.passes.appendAssumeCapacity(.{ .post = .resolve, .clear = null, .first_run = at, .end_run = at, .post_draw = index });
        drawer.appendFx(plan, .ldr, at, index);
        if (plan.final_in) drawer.passes.appendAssumeCapacity(.{ .post = .final_in, .clear = null, .first_run = at, .end_run = at, .post_draw = index });
        drawer.appendFx(plan, .final, at, index);
        active.* = .{ .clear = if (main_started.*) null else clear, .first_run = at };
        drawer.batch.beginPass(main.width, main.height);
        var stored = params;
        stored.effects = &.{};
        stored.composite = null;
        drawer.post_draws.appendAssumeCapacity(.{ .params = stored, .bloom = levels != 0, .depth_scene = depth_scene, .look = through_look, .pixel_art = pixel_art, .composite = composite });
        drawer.batch.postRun(drawer.solid.?, index);
    }

    /// The bracket's effect list: the built-in depth of field when the bracket's scene has it, the game's effects (with post on), the built-in
    /// bloom when its levels run. Their `order` puts the depth of field first and the bloom last among the `hdr_scene` effects.
    fn builtinEffects(drawer: *Drawer, params: postfx.Params, levels: u8, dof: bool, size: [2]u32) ![]const hookpost.PostEffect {
        const list = &drawer.fx_input;
        list.clearRetainingCapacity();
        const a = drawer.allocator;
        // The depth of field is listed (and counted as a pass) whenever the bracket's scene has it, as the fixed chain counted it; with no numbers
        // (the scene's viewport misses the target) it draws nothing.
        if (dof) {
            drawer.builtin.dof_settings = .{ .uniform = drawer.scene.dofUniform(size) };
            try list.append(a, drawer.builtin.dof.effect(&drawer.builtin.dof_settings));
        }
        if (drawer.post.on()) try list.appendSlice(a, params.effects) else try drawer.noteIdle(params.effects);
        if (levels != 0) {
            const b = params.bloom;
            drawer.builtin.bloom_settings = .{ .threshold = b.threshold, .knee = b.knee, .intensity = b.intensity, .scatter = b.scatter, .levels = levels };
            try list.append(a, drawer.builtin.bloom.effect(&drawer.builtin.bloom_settings));
        }
        return list.items;
    }

    /// Remembers effects that draw nothing this frame, so `ensurePost` can tell them to release what they hold.
    fn noteIdle(drawer: *Drawer, effects: []const hookpost.PostEffect) !void {
        for (effects) |e| if (e.vtable.resize != null) try drawer.fx_idle.append(drawer.allocator, e);
    }

    /// Offers the bracket's effects, in stage, order and list order, to their owners (`accept`, CPU only) and lists those that draw in
    /// `fx_list` with their payloads. Records which post targets the frame needs. A failure leaves none of this bracket's.
    fn acceptPostEffects(drawer: *Drawer, list: []const hookpost.PostEffect, index: u32, size: [2]u32, main: Target, pixel_art: bool) !FxPlan {
        const begin = drawer.fx_list.items.len;
        const bytes_begin = drawer.fx_bytes.items.len;
        errdefer {
            drawer.fx_list.shrinkRetainingCapacity(begin);
            drawer.fx_bytes.shrinkRetainingCapacity(bytes_begin);
        }
        try drawer.fx_order.resize(drawer.allocator, list.len);
        hook.sortedIndices(list, drawer.fx_order.items);
        const hdr = drawer.post.wantsHdr();
        var plan: FxPlan = .{};
        var needs: postfx.FxStages = .{};
        const drawable: [2]u32 = .{ main.width, main.height };
        // Outside pixel-art mode everything after the composite is at the drawable's size (the look target is), so `final` runs on the look
        // pair and no scaling pass is needed; in pixel-art mode the picture is scaled up before the `final` effects.
        plan.final_in = pixel_art;
        const look_size = if (pixel_art) size else drawable;
        for (drawer.fx_order.items) |k| {
            const e = list[k];
            if (std.debug.runtime_safety) std.debug.assert(e.vtable.tag == e.tag);
            const on_world = e.stage.onWorld();
            const params: hookpost.AcceptParams = .{
                .stage = e.stage,
                .size = switch (e.stage) {
                    .hdr_scene, .hdr_pre_composite => size,
                    .ldr => look_size,
                    .final, .frame => drawable,
                },
                .format = if (on_world and hdr) postfx.hdr_format else dev.rgba,
                .format_slot = if (on_world and hdr) hook.slot_hdr else hook.slot_rgba8,
                .hdr = hdr,
                .pixel_art = pixel_art,
                .drawable = drawable,
                .index = index,
                .frame = drawer.frame_serial,
            };
            const kind: Builtin = if (e.owner == @as(*anyopaque, &drawer.builtin.bloom)) .bloom else if (e.owner == @as(*anyopaque, &drawer.builtin.dof)) .dof else .user;
            // A passthrough effect keeps the chain's picture: there is none to keep after the composite. It never enters the plan (a stage with
            // an entry would route the frame through the look target), and is counted as skipped.
            if ((e.vtable.passthrough and !on_world) or e.stage == .frame) {
                drawer.fx_refused += 1;
                continue;
            }
            const at = drawer.fx_bytes.items.len;
            var passes: u32 = 1;
            const draws = try e.vtable.accept(e.owner, e.settings, &params, .{ .list = &drawer.fx_bytes, .a = drawer.allocator, .passes = &passes });
            if (!draws) {
                drawer.fx_bytes.shrinkRetainingCapacity(at);
                continue;
            }
            // A world-format effect that keeps the chain's picture needs no second target.
            if (!e.vtable.passthrough) needs = needs.merge(postfx.FxStages.of(e.stage));
            const slot = drawer.fx_list.items.len;
            try drawer.fx_list.append(drawer.allocator, .{ .owner = e.owner, .vtable = e.vtable, .stage = e.stage, .order = e.order, .post_draw = index, .at = @intCast(at), .len = @intCast(drawer.fx_bytes.items.len - at), .builtin = kind, .passes = passes, .settings = e.settings });
            const st = @backingInt(e.stage);
            if (plan.end[st] == plan.begin[st]) plan.begin[st] = @intCast(slot);
            plan.end[st] = @intCast(slot + 1);
        }
        plan.final_in = plan.final_in and plan.count(.final) != 0;
        drawer.post.fx_frame = drawer.post.fx_frame.merge(needs);
        return plan;
    }

    /// Offers the bracket's composite override to its owner (`accept`, CPU only) and keeps its record in `fx_bytes`. Null when it declines (counted
    /// as skipped: the renderer's own composite draws).
    fn acceptComposite(drawer: *Drawer, c: hookpost.Composite, index: u32, size: [2]u32, main: Target, pixel_art: bool, through_look: bool) ?CompositeRef {
        if (std.debug.runtime_safety) std.debug.assert(c.vtable.tag == c.tag);
        // An owner that is not registered (never prepared, or released) is not asked: it may be about to be freed. A headless drawer registers
        // too (`prepareComposite`), so its digest and skips are a GPU drawer's.
        if (!drawer.compositeRegistered(c.owner)) return drawer.refuseComposite();
        const drawable: [2]u32 = .{ main.width, main.height };
        const format: sdl.SDL_GPUTextureFormat = if (through_look) dev.rgba else main.format;
        const params: hookpost.CompositeAccept = .{
            .size = if (through_look) (if (pixel_art) size else drawable) else drawable,
            .format = format,
            .format_slot = if (format == dev.rgba) hook.slot_rgba8 else hook.slot_swapchain,
            .look = through_look,
            .hdr = drawer.post.wantsHdr(),
            .pixel_art = pixel_art,
            .drawable = drawable,
            .index = index,
            .frame = drawer.frame_serial,
        };
        const at = drawer.fx_bytes.items.len;
        // An `accept` that fails (its own error, or the record's allocation) is a skipped override, never a failed frame.
        const shows = c.vtable.accept(c.owner, c.settings, &params, .{ .list = &drawer.fx_bytes, .a = drawer.allocator }) catch |err| {
            drawer.fx_bytes.shrinkRetainingCapacity(at);
            if (!drawer.logged_composite_accept) {
                drawer.logged_composite_accept = true;
                hostlog.line(.warn, "GabKit composite override skipped, its accept failed: %s", .{hostlog.errorText(err).ptr});
            }
            drawer.comp_refused += 1;
            return null;
        };
        if (!shows) {
            drawer.fx_bytes.shrinkRetainingCapacity(at);
            drawer.comp_refused += 1;
            return null;
        }
        return .{ .owner = c.owner, .vtable = c.vtable, .at = @intCast(at), .len = @intCast(drawer.fx_bytes.items.len - at) };
    }

    fn compositeRegistered(drawer: *const Drawer, owner: *anyopaque) bool {
        for (drawer.composite_prepared[0..drawer.composite_count]) |e| if (e.owner == owner) return true;
        return false;
    }

    /// A composite override the frame cannot offer (post is off, or the bracket only lights): the renderer draws what it draws, and the override is counted.
    fn refuseComposite(drawer: *Drawer) ?CompositeRef {
        drawer.comp_refused += 1;
        return null;
    }

    /// Lists the passes of one stage's accepted effects.
    fn appendFx(drawer: *Drawer, plan: FxPlan, stage: hookpost.Stage, at: usize, index: u32) void {
        const st = @backingInt(stage);
        for (plan.begin[st]..plan.end[st]) |k|
            drawer.passes.appendAssumeCapacity(.{ .post = .{ .fx = @intCast(k) }, .clear = null, .first_run = at, .end_run = at, .post_draw = index });
    }

    /// Whether the bracket that starts before `layers` has nothing that needs the world target when post is off: a 3D scene (its depth
    /// of field, depth and pixel grid belong to the world pass) keeps the world target.
    fn bracketPlain(layers: []const Layer) bool {
        for (layers) |layer| switch (layer) {
            .scene3d => return false,
            .post => return true,
            else => {},
        };
        return true;
    }

    /// The first `lights` layer before the next `post` in `layers` (the rest of an open bracket), if any.
    fn bracketLights(layers: []const Layer) ?*const lighting.Layer {
        for (layers) |*layer| switch (layer.*) {
            .lights => |*l| return l,
            .post => return null,
            else => {},
        };
        return null;
    }

    /// Records the light pass of a lit bracket (cleared to the ambient colour, the lights as quads) ahead of the world
    /// pass, so the light target is complete when the world pass reads it; the `lights` layer later adds only the multiply.
    fn lightPass(drawer: *Drawer, main: Target, logical: [2]u32, authored: lighting.Layer, sample: batch.Sample, tuning: if (dev_enabled) ?*dev_builtins.Settings else void) !void {
        const layer = if (dev_enabled) if (tuning) |settings| settings.lightParams(authored) else authored else authored;
        const zone = profiler.zone("host.drawer.light");
        defer zone.end();
        const resolved = drawer.light.config.resolve();
        const light_pass: RenderPass = .{ .post = .light, .clear = layer.ambient, .first_run = drawer.batch.run_count };
        drawer.batch.beginPass(logical[0], logical[1]);
        const point_start = drawer.batch.used;
        var frame: lighting.Frame = .{ .ambient = layer.ambient, .point = 0, .sprites = 0, .dropped = 0 };
        const width: f32 = @floatFromInt(logical[0]);
        const height: f32 = @floatFromInt(logical[1]);
        for (layer.point) |source| {
            const l = if (dev_enabled) if (tuning) |settings| settings.pointParams(source) else source else source;
            const quad = hooklight.pointQuad(l, layer.origin, layer.scale, logical) orelse continue;
            if (frame.point + frame.sprites >= resolved.max_lights) {
                frame.dropped += 1;
                continue;
            }
            frame.point += 1;
            // The target saturates at 1 and the shader holds these in mediump: clamp so they cannot reach inf.
            drawer.batch.pointLight(drawer.solid.?, quad.center, quad.half, l.color, @min(l.intensity, 1024), @min(l.falloff, 64));
        }
        std.debug.assert(drawer.batch.used - point_start == @as(usize, frame.point) * 4);
        for (layer.sprites) |l| {
            const cx = layer.origin[0] + l.pos[0] * layer.scale;
            const cy = layer.origin[1] + l.pos[1] * layer.scale;
            const w = l.size[0] * layer.scale;
            const h = l.size[1] * layer.scale;
            // The bounding circle of the rotated quad decides whether it can reach the screen.
            const reach = 0.5 * @sqrt(w * w + h * h);
            if (!std.math.isFinite(cx + cy + reach)) continue;
            if (cx + reach <= 0 or cy + reach <= 0 or cx - reach >= width or cy - reach >= height) continue;
            if (frame.point + frame.sprites >= resolved.max_lights) {
                frame.dropped += 1;
                continue;
            }
            frame.sprites += 1;
            // The tint is 8-bit and cannot hold more than 1, so an intensity above 1 draws the quad again for each whole step
            // plus the remainder (additive blending sums them). Only an RGBA16F light target keeps that sum: the RGBA8 one
            // clamps at 1 (as in R4), and `light_cookie_steps` bounds the cost.
            // `cookie_hdr` is what `grow` reserved room for this frame, so the draw can never outgrow it.
            var rest = std.math.clamp(l.intensity, 0, if (drawer.cookie_hdr) light_cookie_steps else 1);
            var steps: usize = 0;
            while (steps == 0 or rest > 0.002) : (steps += 1) {
                const part = @min(rest, 1);
                rest -= part;
                drawer.batch.quad(.{
                    .texture = l.texture,
                    .layer = l.layer,
                    .src = l.src,
                    .dst = .{ .x = cx - w * 0.5, .y = cy - h * 0.5, .w = w, .h = h },
                    .tint = scaleColor(l.color, part),
                    .blend = if (l.premultiplied) .additive_premultiplied else .additive,
                    .rotation = l.rotation,
                }, spriteSampleFor(l.texture, null, sample), .{}, null);
            }
        }
        _ = try drawer.finishPass(light_pass, main, false);
        drawer.light_frame = frame;
        if (layer.contributors.len != 0) {
            drawer.prepareHdr();
            const world_size = postfx.physicalSize(drawer.post.effective(), main.width, main.height);
            const size = lighting.targetSize(drawer.light.config, world_size[0], world_size[1]);
            const format = drawer.postWorldFormat();
            const params: hooklight.AcceptParams = .{
                .geometry = .{
                    .size = size,
                    .logical_size = logical,
                    .target_scale = .{
                        @as(f32, @floatFromInt(size[0])) / @as(f32, @floatFromInt(logical[0])),
                        @as(f32, @floatFromInt(size[1])) / @as(f32, @floatFromInt(logical[1])),
                    },
                    .origin = layer.origin,
                    .scale = layer.scale,
                    .quality = drawer.light.config.quality,
                },
                .format = format,
                .format_slot = if (format == dev.rgba) hook.slot_rgba8 else hook.slot_hdr,
                .point = layer.point,
                .point_count = frame.point,
            };
            const pre_light = blk: {
                const accept_zone = profiler.zone("host.drawer.light.accept");
                defer accept_zone.end();
                break :blk drawer.light_hooks.accept(drawer.device, drawer.headless, drawer.lightFormats(), params, layer.contributors);
            };
            if (pre_light) {
                // Point vertices are consecutive before the sprite-light runs.
                for (0..frame.point) |i| {
                    for (drawer.batch.vertices[point_start + 4 * i ..][0..4]) |*v|
                        v.glyph.mode[2] = @floatFromInt(i);
                }
            }
        }
    }

    fn validateLights(layer: lighting.Layer) !void {
        for ([_]f32{ layer.scale, layer.origin[0], layer.origin[1] }) |v| if (!std.math.isFinite(v)) return error.InvalidLightLayer;
        if (layer.scale <= 0) return error.InvalidLightLayer;
        for (layer.point) |l| {
            for ([_]f32{ l.pos[0], l.pos[1], l.radius, l.intensity, l.falloff }) |v| if (!std.math.isFinite(v)) return error.InvalidLight;
            if (l.radius <= 0 or l.intensity < 0 or l.falloff < 0) return error.InvalidLight;
        }
        for (layer.sprites) |l| {
            for ([_]f32{ l.pos[0], l.pos[1], l.size[0], l.size[1], l.rotation, l.intensity }) |v| if (!std.math.isFinite(v)) return error.InvalidLight;
            if (l.size[0] <= 0 or l.size[1] <= 0 or l.intensity < 0) return error.InvalidLight;
            if (l.layer >= @max(1, l.texture.layers)) return error.InvalidTextureLayer;
        }
    }

    fn scaleColor(c: draw.Color, k: f32) draw.Color {
        const f = struct {
            fn at(v: u8, k2: f32) u8 {
                return @intFromFloat(@round(@as(f32, @floatFromInt(v)) * k2));
            }
        }.at;
        return .{ .r = f(c.r, k), .g = f(c.g, k), .b = f(c.b, k), .a = 255 };
    }

    /// Creates or resizes the post targets for the prepared frame, and releases them when the tier is off. Frame boundary
    /// only: callers hold the `Boundary`. One target set follows one output size (the last frame's): a game that renders
    /// post frames to outputs of different sizes alternately recreates the set every frame (logged once).
    fn ensurePost(drawer: *Drawer, width: u32, height: u32) !void {
        if (drawer.headless) return;
        // A game that drops to the off tier gets its memory back at the next boundary.
        if (!drawer.post.on() and !drawer.light.on() and drawer.post.world != null) {
            drawer.post.release(drawer.device);
            drawer.builtin.bloom.releaseLevels(drawer.device);
            drawer.builtin.dof.releaseHalf(drawer.device);
            // Once, on this transition: the effects the frame lists are told to release (a size of 0). An effect that merely declines in `accept`
            // keeps its textures.
            drawer.releaseListedEffects();
        }
        if (!drawer.light.on() and drawer.light.target != null) drawer.light.release(drawer.device);
        if (!drawer.frame_post) {
            // Post went off (or on) since the last boundary: the HDR slot's listeners hear it here, before the frame records.
            drawer.notifyFormats();
            // A lit frame with post off that has no world pass: only the light target, at the drawable's size (the off tier's world size).
            if (drawer.light_frame != null) {
                drawer.post.sizeDirect(drawer.device, width, height);
                try drawer.light.ensure(drawer.device, width, height, false);
                drawer.light_hooks.resize(drawer.device);
            }
            return;
        }
        // The HDR pipelines come first: a setPostConfig made while composing could not build them.
        drawer.prepareHdr();
        drawer.notifyFormats();
        drawer.refreshEffects(true);
        try drawer.post.ensure(drawer.device, width, height);
        try drawer.post.ensureFx(drawer.device);
        try drawer.resizeEffects();
        if (drawer.light_frame != null) {
            try drawer.light.ensure(drawer.device, drawer.post.width, drawer.post.height, drawer.post.hdr);
            drawer.light_hooks.resize(drawer.device);
        }
    }

    /// The geometry of `stage`'s picture as the post targets are now (`hookpost.ResizeParams`).
    fn resizeParams(drawer: *const Drawer, stage: hookpost.Stage, settings: *const anyopaque) hookpost.ResizeParams {
        const drawable: [2]u32 = .{ drawer.post.out_w, drawer.post.out_h };
        const on_world = stage.onWorld();
        const size: [2]u32 = switch (stage) {
            .hdr_scene, .hdr_pre_composite => .{ drawer.post.width, drawer.post.height },
            .ldr => if (drawer.post.look != null) .{ drawer.post.look_w, drawer.post.look_h } else drawable,
            .final, .frame => drawable,
        };
        const hdr = on_world and drawer.post.hdr;
        return .{
            .device = drawer.device,
            .stage = stage,
            .settings = settings,
            .size = size,
            .format = if (on_world) drawer.post.worldTargetFormat() else dev.rgba,
            .format_slot = if (hdr) hook.slot_hdr else hook.slot_rgba8,
            .hdr = drawer.post.hdr,
            .pixel_art = drawer.post.pixelMode(),
            .drawable = drawable,
        };
    }

    /// Tells the frame's accepted effects the post targets' sizes now (`hookpost.VTable.resize`), and builds the built-in depth of field's pipelines
    /// the first frame that has it. The built-in bloom's levels follow the tier (`Bloom.floor`) whether or not the frame draws a bloom, so one that
    /// fades in later finds them made and the tier's release (no levels) frees them. A game effect whose `resize` fails is logged once and
    /// skipped (counted in `Stats.post_effects_skipped`), never a failed frame. Frame boundary, after the targets are made.
    fn resizeEffects(drawer: *Drawer) !void {
        try drawer.sizeBuiltinBloom();
        for (drawer.fx_list.items) |*ref| {
            if (ref.builtin == .dof) try drawer.ensureDofEffect();
            if (ref.builtin == .bloom or ref.skip) continue;
            const resize = ref.vtable.resize orelse continue;
            resize(ref.owner, &drawer.resizeParams(ref.stage, ref.settings)) catch |err| {
                ref.skip = true;
                if (!drawer.logged_resize_failure) {
                    drawer.logged_resize_failure = true;
                    hostlog.line(.warn, "GabKit post effect skipped: its resize failed (%s)", .{hostlog.errorText(err).ptr});
                }
            };
        }
    }

    /// Sizes the built-in bloom's levels for the post targets as they are now: the tier's count, plus what a bracket of the frame asked for.
    fn sizeBuiltinBloom(drawer: *Drawer) !void {
        const bloom = &drawer.builtin.bloom;
        bloom.floor = postfx.mipCount(drawer.post.effective(), drawer.post.width, drawer.post.height);
        try bloom.resize(&drawer.resizeParams(.hdr_scene, &drawer.builtin.bloom_settings));
    }

    /// Tells the effects the frame lists to release what they made for a size (`ResizeParams.size` 0), when the post targets are released.
    /// Each owner once; a failing release is not a failed frame.
    fn releaseListedEffects(drawer: *Drawer) void {
        for (drawer.fx_idle.items, 0..) |e, i| {
            const resize = e.vtable.resize orelse continue;
            var seen = false;
            for (drawer.fx_idle.items[0..i]) |before| seen = seen or before.owner == e.owner;
            if (seen) continue;
            var params = drawer.resizeParams(e.stage, e.settings);
            params.size = .{ 0, 0 };
            resize(e.owner, &params) catch {};
        }
    }

    /// Builds the built-in bloom's pipelines for the formats the drawer has now.
    fn ensureBloomEffect(drawer: *Drawer) !void {
        try drawer.builtin.bloom.ensure(&.{ .device = drawer.device, .formats = drawer.postFormats() });
    }

    /// Builds the built-in depth of field's pipelines for the formats the drawer has now. A GPU that refuses them turns the depth of field off, once.
    fn ensureDofEffect(drawer: *Drawer) !void {
        drawer.builtin.dof.ensure(&.{ .device = drawer.device, .formats = drawer.postFormats() }) catch |err| switch (err) {
            error.PipelineCreation, error.ShaderCreation => {
                hostlog.line(.warn, "GabKit depth of field off: creating its resources failed: %s", .{sdl.SDL_GetError()});
                drawer.scene.dof_state = .unsupported;
                drawer.scene.stats.dof_scenes = 0;
            },
            else => return err,
        };
    }

    /// Builds the HDR world pass's pipelines (every sprite, glyph, material, particle and mask pipeline in RGBA16F, the bloom
    /// chain, the lights) the first time the config asks for HDR on a GPU that can do it. Boot-time work: `enablePost` and
    /// `setPostConfig` call it when not composing, and the frame boundary calls it for a config set while composing. It
    /// builds nothing without an HDR request, so a game that never sets `.hdr` pays nothing. It cannot fail the caller: if
    /// the GPU refuses the set, the drawer logs once, takes RGBA16F as unsupported and carries on in RGBA8.
    fn prepareHdr(drawer: *Drawer) void {
        if (drawer.hdr_ready or drawer.headless) return;
        if (!drawer.post.wantsHdr()) return;
        drawer.buildHdr() catch |err| {
            drawer.post.support.color_target = false;
            materialFailure("HDR pipelines could not be built ({s}); the world stays RGBA8", .{hostlog.errorText(err)});
        };
    }

    fn buildHdr(drawer: *Drawer) !void {
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        if (drawer.fail_hdr_build) return error.HdrBuildFailed;
        var set = try pipeline.Set.init(drawer.device, postfx.hdr_format, &drawer.materials);
        errdefer set.deinit(drawer.device);
        if (drawer.sharp_ready) try set.initSharp(drawer.device, postfx.hdr_format);
        if (drawer.shapes_ready) try set.initShape(drawer.device, postfx.hdr_format);
        // The built-in bloom's RGBA16F pipelines (the set's `hdr_ready` is not true yet, so the formats are named here).
        try drawer.builtin.bloom.ensure(&.{ .device = drawer.device, .formats = .{ dev.rgba, drawer.swapchain_format, postfx.hdr_format } });
        if (drawer.light.enabled) try set.initLight(drawer.device, postfx.hdr_format);
        if (drawer.masks_ready) try set.initMasked(drawer.device, postfx.hdr_format);
        if (drawer.mask_materials_ready) try set.initMaskedMaterials(drawer.device, postfx.hdr_format, &drawer.materials);
        if (drawer.mask_particles_ready) try set.initMaskedParticles(drawer.device, postfx.hdr_format);
        if (drawer.material_particles_ready) try set.initMaterialParticles(drawer.device, postfx.hdr_format, &drawer.materials);
        if (drawer.material_glyphs_ready) try set.initMaterialGlyphs(drawer.device, postfx.hdr_format, &drawer.materials);
        // A scene3d layer inside the post_world bracket renders into the RGBA16F world target.
        if (drawer.scene.ready) try drawer.scene.build(drawer.device, postfx.hdr_format);
        drawer.hdr_pipelines = set;
        drawer.hdr_ready = true;
    }

    /// The colour format the world pass renders in (or will, before the first post frame has made the targets): RGBA16F when
    /// the config asks for HDR and the GPU granted it, else RGBA8. Code that creates pipelines per target format, such as
    /// Effekseer, must warm this format after `enablePost` (`Manager.warm(effects, .{ .format = drawer.postWorldFormat() })`),
    /// because a pipeline created during a frame is an R1 violation. After a fallback it is RGBA8 again.
    pub fn postWorldFormat(drawer: *const Drawer) sdl.SDL_GPUTextureFormat {
        return if (drawer.post.wantsHdr()) postfx.hdr_format else dev.rgba;
    }

    /// The world target is RGBA16F now (HDR was asked for and the GPU granted it). False before the first post frame has made
    /// the targets, with post off, and after the RGBA8 fallback.
    pub fn hdrActive(drawer: *const Drawer) bool {
        return drawer.post.world != null and drawer.post.hdr;
    }

    /// Pixel-art mode's layer units per low-res pixel for a drawable of `width` x `height` (`post.pixelScale`), or null when
    /// the mode is off. A game snaps its camera to a multiple of it.
    pub fn postPixelScale(drawer: *const Drawer, width: u32, height: u32) ?[2]f32 {
        if (!drawer.post.on()) return null;
        return postfx.pixelScale(drawer.post.config, width, height);
    }

    /// The texture a post pass draws into.
    fn postAttachment(drawer: *const Drawer, pass: RenderPass) ?*sdl.SDL_GPUTexture {
        return switch (pass.post) {
            .none => null,
            .world => drawer.post.world,
            .light => drawer.light.target,
            .resolve => drawer.post.look,
            // The effects pick their own pair (`encodeFx`).
            .fx, .final_in => null,
        };
    }

    /// The light target, drawn in the world's logical pixels like the world target.
    fn lightTarget(drawer: *const Drawer) Target {
        return .{ .texture = drawer.light.target, .width = drawer.postLogical()[0], .height = drawer.postLogical()[1], .pw = drawer.light.width, .ph = drawer.light.height, .format = drawer.post.worldTargetFormat() };
    }

    fn lightsDrawn(drawer: *const Drawer) usize {
        return if (drawer.light_frame) |lit| lit.point + lit.sprites else 0;
    }

    /// Light passes in the prepared frame (0 or 1).
    fn countLightPasses(drawer: *const Drawer) usize {
        var n: usize = 0;
        for (drawer.passes.items) |pass| {
            if (pass.post == .light) n += 1;
        }
        return n;
    }

    /// The logical size the world and light targets draw in (the drawable, plus the overscan texel in pixel-art mode).
    fn postLogical(drawer: *const Drawer) [2]u32 {
        return postfx.logicalSize(drawer.post.effective(), drawer.post.out_w, drawer.post.out_h);
    }

    fn worldTarget(drawer: *const Drawer) Target {
        return .{ .texture = drawer.post.world, .width = drawer.postLogical()[0], .height = drawer.postLogical()[1], .pw = drawer.post.width, .ph = drawer.post.height, .format = drawer.post.worldTargetFormat() };
    }

    /// The post chain's render passes plus composites in the prepared frame: an effect counts the passes it declared (the bloom's levels).
    fn countPostPasses(drawer: *const Drawer) usize {
        var n: usize = drawer.post_draws.items.len;
        for (drawer.passes.items) |pass| switch (pass.post) {
            .resolve, .final_in => n += 1,
            .fx => |k| n += drawer.fx_list.items[k].passes,
            else => {},
        };
        return n;
    }

    /// Render passes of the prepared frame: the entries of `passes`, and the extra passes the effects declared. This is a prediction: a headless
    /// drawer's counts cannot see the built-in bloom stand down for an effect that publishes the bloom slot, while the GPU stats subtract the passes
    /// it did not record (`fx_surplus`).
    fn countPasses(drawer: *const Drawer) usize {
        var n: usize = drawer.passes.items.len;
        for (drawer.fx_list.items) |ref| n += ref.passes - 1;
        return n;
    }

    fn appendPaint(drawer: *Drawer, table: []const draw.PaintEntry) !void {
        if (table.len <= 1) return;
        if (table.len - 1 > draw.PaintEntry.max_slots - drawer.paint_entries.items.len) return error.PaintTableCapacity;
        try drawer.paint_entries.appendSlice(drawer.allocator, table[1..]);
    }

    /// Resolves the layer's soft masks for this frame: each entry's pose is the current value of its paint slot, which
    /// is why a scroll or a move updates the table and never the vertices.
    fn appendMasks(drawer: *Drawer, display: UiLayer, paint_base: usize) !void {
        if (display.mask_table.len == 0) return;
        if (display.mask_table.len > std.math.maxInt(u16) - drawer.frame_masks.items.len) return error.MaskTableCapacity;
        try drawer.frame_masks.ensureUnusedCapacity(drawer.allocator, display.mask_table.len);
        for (display.mask_table) |entry| {
            const texture = if (entry.texture) |id| try lookup(display.textures, id) else null;
            if (entry.slot != 0 and entry.slot >= display.paint_table.len) return error.BadPaintSlot;
            const pose = if (entry.slot == 0) null else drawer.paint_entries.items[paint_base + entry.slot];
            drawer.frame_masks.appendAssumeCapacity(softmask.resolve(entry, texture, pose));
        }
    }

    fn prepareUi(drawer: *Drawer, display: UiLayer, default: batch.Sample, cache_positions: bool) !void {
        if (display.filters.len != 0 and display.filters.len != display.commands.len) return error.BadFilterCount;
        const base = drawer.paint_entries.items.len - 1;
        const mask_base: u16 = @intCast(drawer.frame_masks.items.len);
        try drawer.appendPaint(display.paint_table);
        try drawer.appendMasks(display, base);
        defer drawer.batch.paint_slot = 0;
        if (cache_positions) try drawer.command_positions.resize(drawer.allocator, display.commands.len);
        // Commands are read through a pointer: a `Command` is large (a glyph), and a by-value capture copies it per command.
        for (display.commands, 0..) |*cmd, i| {
            if (cache_positions) {
                const geometry = &drawer.batch;
                drawer.command_positions.items[i] = .{
                    .vertex = @intCast(geometry.used),
                    .clip = geometry.clips[geometry.depth],
                    .moving_clip = geometry.moving_stack[geometry.depth],
                    .scissor = .from(cmd),
                };
            }
            if (cmd.* == .particles) {
                try drawer.prepareParticles(display, &cmd.particles, base, mask_base, default);
                continue;
            }
            try drawer.prepareUiCommand(&drawer.batch, display, cmd, i, default, base, mask_base);
        }
        if (drawer.batch.depth != 0) return error.BadScissor;
    }

    /// Resolves a command's one-based mask refs to the frame's table.
    fn frameMasks(display: UiLayer, refs: draw.MaskRefs, mask_base: u16) !draw.MaskRefs {
        var frame_refs = draw.no_masks;
        for (refs, &frame_refs) |ref, *out| {
            if (ref == 0) continue;
            if (ref > display.mask_table.len) return error.BadMaskRef;
            out.* = mask_base + ref;
        }
        return frame_refs;
    }

    fn entryOrder(node: u32, entry: UiParticles) std.math.Order {
        return std.math.order(node, entry.node);
    }

    /// A UI effect node: places each listed batch of the node by the command's pose and the paint slot's current one,
    /// and records one particle run per batch, so a sibling drawn before or after it keeps its order, and the run
    /// carries the scissor and the soft masks of the node. Nothing is recorded without a list or inside an empty clip.
    fn prepareParticles(drawer: *Drawer, display: UiLayer, p: *const draw.Particles, base: usize, mask_base: u16, default: batch.Sample) !void {
        const lists = display.particles orelse return;
        if (builtin.mode == .debug and lists.len > 1) for (lists[0 .. lists.len - 1], lists[1..]) |a, b| std.debug.assert(a.node <= b.node);
        if (p.paint_slot != 0 and p.paint_slot >= display.paint_table.len) return error.BadPaintSlot;
        const refs = try frameMasks(display, p.mask, mask_base);
        const entry: ?draw.PaintEntry = if (p.paint_slot == 0) null else drawer.paint_entries.items[base + p.paint_slot];
        const pose = uiparticles.compose(p.affine, entry);
        const slot_color: [4]f32 = if (entry) |e| e.color else @splat(1);
        drawer.batch.mask = refs;
        defer drawer.batch.mask = draw.no_masks;
        // `lists` is sorted by node (the `UiLayer.particles` contract), so the node's entries are one run.
        var first = std.sort.lowerBound(UiParticles, lists, p.node, entryOrder);
        while (first < lists.len and lists[first].node == p.node) : (first += 1) {
            const list = lists[first];
            if (list.instances.len == 0) continue;
            // The layer tint carries the node's alpha and the slot's colour; premultiplied blends premultiply it.
            var tint: [4]f32 = undefined;
            const base_tint = [4]f32{ @floatFromInt(p.tint.r), @floatFromInt(p.tint.g), @floatFromInt(p.tint.b), @floatFromInt(p.tint.a) };
            for (&tint, base_tint, slot_color) |*out, c, k| out.* = std.math.clamp(c * k, 0, 255);
            if (list.blend == .premultiplied_alpha or list.blend == .additive_premultiplied)
                for (tint[0..3]) |*c| {
                    c.* = c.* * tint[3] / 255;
                };
            const at = drawer.particle_scratch.items.len;
            if (drawer.particle_scratch.capacity - at < list.instances.len) return error.ParticleScratch;
            const out = drawer.particle_scratch.addManyAsSliceAssumeCapacity(list.instances.len);
            if (!uiparticles.place(out, list.instances, pose)) {
                drawer.particle_scratch.items.len = at;
                continue;
            }
            const layer: ParticleLayer = .{
                .sheet = list.sheet,
                .instances = out,
                .blend = list.blend,
                .filter = list.filter,
                .tint = .{
                    .r = @intFromFloat(@round(tint[0])),
                    .g = @intFromFloat(@round(tint[1])),
                    .b = @intFromFloat(@round(tint[2])),
                    .a = @intFromFloat(@round(tint[3])),
                },
            };
            const before = drawer.particle_draws.items.len;
            try drawer.particleLayer(layer, default);
            if (drawer.particle_draws.items.len == before) drawer.particle_scratch.items.len = at;
        }
    }

    /// The sample of a UI command: the layer's per-command filter, else the command's own (a node's `filter`), else `default`.
    /// An explicit layer filter of `sharp` fails the frame before `enableSharp`; a node's draws `point` and says so once,
    /// because a bundle authored for sharp art should still show.
    fn uiSample(drawer: *Drawer, display: UiLayer, own: ?Filter, i: usize, default: batch.Sample) !batch.Sample {
        if (display.filters.len != 0) if (display.filters[i]) |explicit| {
            if (explicit == .sharp and !drawer.sharp_ready) return error.SharpNotEnabled;
            return spriteSample(explicit, default);
        };
        if (own == .sharp and !drawer.sharp_ready) {
            if (!drawer.logged_sharp_node) {
                drawer.logged_sharp_node = true;
                hostlog.line(.warn, "GabKit UI: a node asks for the sharp filter but Drawer.enableSharp was not called; it draws point", .{});
            }
            return .sprite_point;
        }
        return spriteSample(own, default);
    }

    fn prepareUiCommand(drawer: *Drawer, geometry: *batch.Batch, display: UiLayer, cmd: *const draw.Command, i: usize, default: batch.Sample, base: usize, mask_base: u16) !void {
        const own: ?Filter = switch (cmd.*) {
            .quad => |q| q.filter,
            .nine_slice => |q| q.filter,
            else => null,
        };
        const sample = try drawer.uiSample(display, own, i, default);
        const slot = switch (cmd.*) {
            inline .quad, .solid, .glyph, .nine_slice, .view3d, .rects => |q| q.paint_slot,
            .paint_scissor_push => |clip| clip.slot,
            else => 0,
        };
        if (slot != 0 and slot >= display.paint_table.len) return error.BadPaintSlot;
        geometry.paint_slot = if (slot == 0) 0 else @intCast(base + slot);
        // Refs are one-based into the layer's table; a run holds them one-based into the frame's.
        const refs: draw.MaskRefs = switch (cmd.*) {
            inline .quad, .solid, .glyph, .nine_slice, .view3d, .rects => |q| q.mask,
            else => draw.no_masks,
        };
        geometry.mask = try frameMasks(display, refs, mask_base);
        defer geometry.mask = draw.no_masks;
        switch (cmd.*) {
            .quad => |q| {
                const texture = try lookup(display.textures, q.texture);
                if (q.material != 0) _ = try drawer.useUiMaterial(geometry, display, q.material, texture.layers != 0);
                defer geometry.material = 0;
                try uiQuad(geometry, q, texture, sample);
            },
            .solid => |q| geometry.quad(.{
                .texture = drawer.solid.?,
                .src = .{ .x = 0, .y = 0, .w = 1, .h = 1 },
                .dst = q.dst,
                .tint = q.tint,
            }, sample, .{}, q.affine),
            .rects => |*r| for (0..r.items.len) |k| if (r.solid(k)) |q| geometry.quad(.{
                .texture = drawer.solid.?,
                .src = .{ .x = 0, .y = 0, .w = 1, .h = 1 },
                .dst = q.dst,
                .tint = q.tint,
            }, sample, .{}, q.affine),
            .nine_slice => |q| {
                const texture = try lookup(display.textures, q.texture);
                if (q.material != 0) _ = try drawer.useUiMaterial(geometry, display, q.material, texture.layers != 0);
                defer geometry.material = 0;
                geometry.nineSlice(q, texture, sample);
            },
            // The view's texture holds premultiplied colour (the scene blends over a transparent clear), so it composites
            // with the premultiplied blend and a premultiplied tint.
            .view3d => |*q| if (drawer.viewThisFrame(q.id)) if (drawer.scene.viewTexture(q.id)) |view| {
                geometry.quad(.{
                    .texture = .{ .handle = view.texture orelse drawer.solid.?.handle, .width = view.tw, .height = view.th, .owner = drawer.device.handle },
                    .src = .{ .x = 0, .y = 0, .w = @floatFromInt(view.w), .h = @floatFromInt(view.h) },
                    .dst = q.dst,
                    .tint = premultiplied(q.tint),
                    .blend = .premultiplied_alpha,
                }, sample, .{}, q.affine);
            },
            .scissor_push => |clip| try geometry.push(clip),
            .paint_scissor_push => |clip| try geometry.pushPaint(clip.bounds, geometry.paint_slot),
            .scissor_pop => try geometry.pop(),
            .glyph => |*g| if (g.material != 0) try drawer.uiMaterialGlyph(geometry, display, g, display.canvas_scale) else try drawer.glyph(geometry, g.*, display.canvas_scale),
            // A frame-by-frame run that `prepareParticles` records; the cached prefix never holds one.
            .particles => {},
        }
    }

    /// Makes the material of a UI command (`material`, one-based into the layer's table) the batch's for the command's
    /// quads: they draw like world sprites with that material and the straight-alpha blend, under the command's paint pose
    /// and soft masks. A sprite grows by the material's padding; a nine-slice grows on its outer edges; a fill or tile
    /// draws its pieces unpadded, each with the whole node as its region. False, and the batch stays plain, for the default
    /// preset and when the frame's material table is full (logged once, and again only after a frame that fit). A
    /// material under a mask needs the masked variant of its shader. Such a layer is never cached (`UiLayer.hasMaterials`),
    /// so `geometry` is the drawer's own batch, which the material state lives on. The caller resets `geometry.material`.
    fn useUiMaterial(drawer: *Drawer, geometry: *batch.Batch, display: UiLayer, material: u16, array: bool) !bool {
        if (material > display.materials.len) return error.BadMaterialRef;
        const m = &display.materials[material - 1];
        if (m.id == .default) return false;
        std.debug.assert(geometry == &drawer.batch);
        drawer.useMaterial(m, .straight_alpha, array) catch |err| switch (err) {
            // A full frame table never ends the frame: the command draws with the plain shader.
            error.TooManyMaterials => {
                drawer.material_overflow_frame = true;
                if (!drawer.material_overflow_logged) hostlog.scoped(.default).warn("ui: more than {d} distinct materials in one frame; the rest draw without their material", .{materials.max_frame_materials - 1});
                drawer.material_overflow_logged = true;
                return false;
            },
            else => return err,
        };
        if (geometry.mask[0] != 0 and !drawer.materials.supportsMasked(m.id, array)) return error.UnmaskableMaterial;
        return true;
    }

    /// A glyph of a text node with a material (`Glyph.material`): the material's glyph variant (`-DMATERIAL_GLYPH`) reads
    /// the atlas as the glyph's shape, so `materialSource()` is the drawn glyph (its fill over its outline, an SDF's
    /// softness and weight included) and the region is the text node's rectangle (`Glyph.node`). Taps stay inside the
    /// glyph's own atlas cell. No padding and no shadow. A material the drawer has not registered fails as on a sprite; a
    /// shader compiled before the glyph variants existed draws the text plain, logged once.
    fn uiMaterialGlyph(drawer: *Drawer, geometry: *batch.Batch, display: UiLayer, g: *const draw.Glyph, canvas_scale: f32) !void {
        if (g.dst.w <= 0 or g.dst.h <= 0 or g.src.w <= 0 or g.src.h <= 0) return;
        if (!try drawer.useUiMaterial(geometry, display, g.material, true)) return drawer.glyph(geometry, g.*, canvas_scale);
        defer {
            geometry.material = 0;
            geometry.region = null;
        }
        if (!drawer.materials.supportsGlyph(display.materials[g.material - 1].id, geometry.mask[0] != 0)) {
            if (!drawer.logged_glyph_material) {
                drawer.logged_glyph_material = true;
                hostlog.line(.warn, "GabKit UI: a text's material shader has no glyph variant (compile it again with shaders.sh --material); the text draws plain", .{});
            }
            geometry.material = 0;
            return drawer.glyph(geometry, g.*, canvas_scale);
        }
        geometry.material_pad = 0;
        const array = drawer.arrays[@backingInt(g.mode)];
        const layer = array.find(g.atlas) orelse return error.BadAtlasId;
        const texture: Texture = .{ .handle = array.handle.?, .width = array.size.width, .height = array.size.height };
        // The material vertex stage reads: mode (spread, softness, layer); the outline packed into whole numbers a float
        // holds exactly (rgb in 24 bits; alpha and the width in 1/256 texel in 24) and the weight; and the glyph's own cell
        // in the slot a sprite's flash takes.
        var style: batch.GlyphStyle = .{};
        style.layer_and_slot = 1;
        style.mode = .{ 0, 0, @floatFromInt(layer) };
        style.outline = .{ g.src.x, g.src.y, g.src.x + g.src.w, g.src.y + g.src.h };
        var width: f32 = 0;
        var outline: draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
        if (g.mode == .sdf) {
            const sdf = drawer.sdfStyle(g.*, canvas_scale);
            style.mode[0] = sdf.spread;
            style.mode[1] = sdf.softness;
            if (g.outline) |o| {
                width = sdf.outline_width;
                outline = o.color;
            }
            style.offset_and_bold[2] = g.sdf_bold;
        }
        const rgb: u32 = @as(u32, outline.r) << 16 | @as(u32, outline.g) << 8 | outline.b;
        const alpha_width: u32 = @as(u32, outline.a) << 16 | @as(u32, @intFromFloat(std.math.clamp(@round(width * 256), 0, 65535)));
        style.offset_and_bold[0] = @floatFromInt(rgb);
        style.offset_and_bold[1] = @floatFromInt(alpha_width);
        geometry.region = batch.Batch.nodeRegion(g.src, g.dst, g.node);
        geometry.quad(.{ .texture = texture, .src = g.src, .dst = g.dst, .tint = g.tint, .shear = g.shear }, glyphSample(g.*), style, g.affine);
    }

    fn glyphSample(g: draw.Glyph) batch.Sample {
        return if (g.mode == .sdf or (if (g.affine) |m| !m.snapped else false)) .glyph_linear else .glyph_point;
    }

    /// An SDF glyph's spread, edge softness and outline width in atlas texels, as both glyph paths pass them to the vertex
    /// stage. A glyph in a paint slot (`paint_slot != 0`) keeps its softness and width unclamped: the vertex stage clamps
    /// them after the slot's scale (a negative softness is already in atlas texels, under `sdf_scale_override`).
    fn sdfStyle(drawer: *const Drawer, g: draw.Glyph, canvas_scale: f32) struct { spread: f32, softness: f32, outline_width: f32, canvas_factor: f32 } {
        const spread = drawer.options.sdf_spread;
        const override = drawer.options.sdf_scale_override;
        const device_factor = if (override) |scale| 1 / scale else g.sdf_texels_per_device_pixel;
        const canvas_factor = if (override) |scale| canvas_scale / scale else g.sdf_texels_per_canvas;
        const min_softness = @min(0.01, spread * 0.5);
        const dynamic = g.paint_slot != 0;
        const raw = 0.55 * device_factor;
        const softness = if (!dynamic)
            std.math.clamp(raw, min_softness, spread - min_softness)
        else if (override != null) -raw else raw;
        const width = if (g.outline) |o| (if (dynamic) o.width * canvas_factor else @min(o.width * canvas_factor, spread - softness)) else 0;
        return .{ .spread = spread, .softness = softness, .outline_width = width, .canvas_factor = canvas_factor };
    }

    /// A UI quad. A tile (`q.tiled`) draws its source as a window onto the whole texture, which runs past it: the window's
    /// size is the repeat count and its origin the scroll. It is always one piece with the repeating samplers, so a window
    /// of exactly one repeat is still a tile: the sampler, `sharp` fallback and run do not change with the scroll, and a
    /// scrolling tile patches in place. With a fill the pieces carry the window's texels the same way.
    fn uiQuad(geometry: *batch.Batch, q: draw.Quad, texture: Texture, sample: batch.Sample) !void {
        const s: Sprite = .{ .texture = texture, .src = q.src, .dst = q.dst, .tint = q.tint };
        if (q.isTiled()) for ([_]f32{ q.src.x, q.src.y, q.src.w, q.src.h }) |v| if (!std.math.isFinite(v)) return error.InvalidSpriteTile;
        if (q.fill) |f| return geometry.filled(s, sample, q.affine, f, q.dst, q.isTiled());
        // A whole bar is the plain quad's one piece, and a tile needs the piece to carry its repeating run.
        if (q.isTiled()) return geometry.filled(s, sample, q.affine, .{ .amount = 1, .kind = .from_start }, q.dst, true);
        geometry.quad(s, sample, .{}, q.affine);
    }

    fn patchPrefix(drawer: *Drawer, display: UiLayer) !bool {
        const span = display.patched orelse return false;
        if (span.begin >= span.end or span.end > display.commands.len) return false;
        const prefix = &drawer.prefix.?;
        if (prefix.binding_fingerprint != bindingFingerprint(display)) return false;
        const positions = drawer.command_positions.items;
        const runs = drawer.batch.runs[0..prefix.runs];
        if (prefix.last) |last| runs[runs.len - 1] = last;
        const range: VertexRange = .{
            .begin = positions[span.begin].vertex,
            .end = if (span.end == positions.len) prefix.vertices else positions[span.end].vertex,
        };
        // Locate the first cached run that can overlap the span.
        var left: usize = 0;
        var right = runs.len;
        while (left < right) {
            const mid = left + (right - left) / 2;
            if (runEnd(runs[mid]) <= range.begin) left = mid + 1 else right = mid;
        }
        // A single UI command emits at most the nine cells of a nine-slice, each in up to `fill.max_pieces` pieces; a rect
        // list is patched one rect at a time.
        var vertices: [9 * ui.fill.max_pieces * 4]batch.Vertex = undefined;
        var one_run: [1]batch.Run = undefined;
        var patch: UiPatch = .{
            .runs = runs,
            .run_index = left,
            .scratch = .{ .vertices = &vertices, .runs = &one_run, .chunk_vertices = vertices.len, .a = drawer.allocator },
            .sample = if (drawer.options.linear) .sprite_linear else .sprite_point,
        };
        for (display.commands[span.begin..span.end], span.begin..) |*command, i| {
            const position = positions[i];
            const scissor: CommandPosition.Scissor = .from(command);
            if (!std.meta.eql(position.scissor, scissor)) return false;
            if (scissor != .none) continue;
            patch.position = position;
            patch.cursor = position.vertex;
            patch.end = if (i + 1 == span.end) range.end else positions[i + 1].vertex;
            switch (command.*) {
                // Patched in place while it draws as many quads as before (the same items, or as many visible);
                // otherwise the layer is rebuilt.
                .rects => |*r| {
                    // Bail before writing when the drawn count changed. Each drawn rect is one quad of 4 vertices, and
                    // none under an empty clip (`Batch.quad`); the checks after writing still catch the rest.
                    const clip = position.clip;
                    if (clip.left != clip.right and clip.top != clip.bottom) {
                        var drawn: usize = 0;
                        for (0..r.items.len) |k| drawn += @intFromBool(r.solid(k) != null);
                        if (drawn * 4 != patch.end - patch.cursor) return false;
                    }
                    for (0..r.items.len) |k| if (r.solid(k)) |q| {
                        const one: draw.Command = .{ .solid = q };
                        if (!try drawer.patchCommand(&patch, display, &one, i)) return false;
                    };
                },
                else => if (!try drawer.patchCommand(&patch, display, command, i)) return false,
            }
            if (patch.cursor != patch.end) return false;
        }
        if (runs.len != 0) prefix.last = runs[runs.len - 1];
        prefix.layer = display;
        prefix.fingerprint = if (check_revision) uiFingerprint(display.commands) else {};
        for (&drawer.slots) |*slot| {
            if (slot.prefix_uploaded) slot.dirty_vertices.include(range);
        }
        drawer.prefix_patches += 1;
        return true;
    }

    /// `patchPrefix`'s walk over the cached vertices and runs of the patched span.
    const UiPatch = struct {
        runs: []batch.Run,
        run_index: usize,
        scratch: batch.Batch,
        sample: batch.Sample,
        position: CommandPosition = undefined,
        /// The next cached vertex the command writes, and the end of the command's cached vertices.
        cursor: usize = 0,
        end: usize = 0,
    };

    /// Writes one command's quads over the cached vertices at `patch.cursor`. False when they do not fit the command's
    /// cached vertices or runs; the layer is then rebuilt.
    fn patchCommand(drawer: *Drawer, patch: *UiPatch, display: UiLayer, command: *const draw.Command, i: usize) !bool {
        const scratch = &patch.scratch;
        scratch.reset(0);
        scratch.clips[0] = patch.position.clip;
        scratch.moving_stack[0] = patch.position.moving_clip;
        try drawer.prepareUiCommand(scratch, display, command, i, patch.sample, 0, 0);
        const end = patch.cursor + scratch.used;
        if (end > patch.end) return false;
        if (scratch.used == 0) return true;
        const next = scratch.runs[0];
        const previous_slot = drawer.batch.vertices[patch.cursor].glyph.layer_and_slot >> 16;
        if (previous_slot != next.paint_slot) return false;
        const prefix = &drawer.prefix.?;
        while (true) {
            const run = &patch.runs[patch.run_index];
            if (run.texture != next.texture or run.owner != next.owner or run.array != next.array or run.sample != next.sample or run.wrap != next.wrap or
                !std.meta.eql(run.mask, next.mask) or
                run.sprite_pipeline != next.sprite_pipeline or run.straight_only != next.straight_only) return false;
            // Retain a conservative bound for runs that also cover unpatched vertices.
            const bounds = [4]f32{
                @min(run.bounds[0], next.bounds[0]), @min(run.bounds[1], next.bounds[1]),
                @max(run.bounds[2], next.bounds[2]), @max(run.bounds[3], next.bounds[3]),
            };
            if (run.paint_slot != 0 and !std.meta.eql(run.bounds, bounds)) {
                run.bounds = bounds;
                prefix.visible_paint = null;
            }
            const run_end = runEnd(run.*);
            if (end >= run_end) patch.run_index += 1;
            if (end <= run_end) break;
        }
        @memcpy(drawer.batch.vertices[patch.cursor..end], scratch.vertices[0..scratch.used]);
        patch.cursor = end;
        return true;
    }

    fn runEnd(run: batch.Run) usize {
        return @as(usize, @intCast(run.base_vertex)) + (@as(usize, run.first) + run.count) / 6 * 4;
    }

    fn world(drawer: *Drawer, commands: []const World, sample: batch.Sample) !void {
        const src: draw.Rect = .{ .x = 0, .y = 0, .w = 1, .h = 1 };
        for (commands) |cmd| switch (cmd) {
            .sprite => |s| {
                if (s.layer >= @max(1, s.texture.layers)) return error.InvalidTextureLayer;
                if (s.filter == .sharp and !drawer.sharp_ready) return error.SharpNotEnabled;
                if (s.tile.active() and !tileFits(s)) return error.InvalidSpriteTile;
                if (s.material) |m| {
                    if (m.id != .default) {
                        try drawer.useMaterial(m, s.blend, s.texture.layers != 0);
                        defer drawer.batch.material = 0;
                        drawer.batch.quad(s, spriteSampleFor(s.texture, s.filter, sample), .{}, null);
                        continue;
                    }
                }
                drawer.batch.quad(s, spriteSampleFor(s.texture, s.filter, sample), .{}, null);
            },
            .solid => |q| drawer.batch.quad(.{ .texture = drawer.solid.?, .src = src, .dst = q.dst, .tint = q.tint, .blend = q.blend }, sample, .{}, null),
            .shape => |s| {
                if (!drawer.shapes_ready) return error.ShapesNotEnabled;
                drawer.batch.shapeQuad(drawer.solid.?, s);
            },
        };
    }

    /// Validates a sprite or particle layer and reserves its records after `used.*` in the slot's instance buffer.
    /// Returns the first record, or null when nothing is drawn (no instances, or an empty clip).
    fn reserveInstances(drawer: *const Drawer, layer: anytype, used: *u32) !?u32 {
        const sheet = layer.sheet;
        if (sheet.texture.layers == 0 or sheet.region_count == 0) return error.InvalidSpriteSheet;
        switch (layer.blend) {
            .straight_alpha, .premultiplied_alpha, .additive, .additive_premultiplied => {},
            else => return error.UnsupportedSpriteBlend,
        }
        for ([_]f32{ layer.scale, layer.origin[0], layer.origin[1] }) |value|
            if (!std.math.isFinite(value)) return error.InvalidSpriteLayer;
        if (layer.instances.len == 0) return null;
        const clip = drawer.batch.clips[drawer.batch.depth];
        if (clip.left == clip.right or clip.top == clip.bottom) return null;
        const count = std.math.cast(u32, layer.instances.len) orelse return error.StorageSize;
        const base = used.*;
        used.* = try std.math.add(u32, base, count);
        return base;
    }

    /// The errors `useMaterial` gives for `m` under `blend`, from the registry alone (no pipeline needs to exist).
    fn checkMaterial(drawer: *const Drawer, m: *const Material, blend: Blend, array: bool) !void {
        switch (blend) {
            .straight_alpha, .premultiplied_alpha, .additive, .additive_premultiplied => {},
            else => return error.UnsupportedMaterialBlend,
        }
        if (m.pad > materials.max_pad) return error.InvalidMaterial;
        if (!drawer.materials.supports(m.id, blend == .straight_alpha, array)) return error.UnknownMaterial;
    }

    /// Interns `m` in the frame's table and makes it the material of the next quad or run. Fails when the material is
    /// not registered, lacks the variant the blend needs, or the frame uses more than `max_frame_materials`.
    fn useMaterial(drawer: *Drawer, m: *const Material, blend: Blend, array: bool) !void {
        try drawer.checkMaterial(m, blend, array);
        const index: u16 = blk: {
            if (drawer.last_material == m) break :blk drawer.last_material_index;
            const table = drawer.frame_materials.items;
            // Neighbouring sprites usually share a material: compare with the last one before hashing 64 bytes.
            if (drawer.last_material_index != 0 and table[drawer.last_material_index].eql(m)) break :blk drawer.last_material_index;
            const mask = drawer.material_index.len - 1;
            var at: usize = materials.hash(m) & mask;
            while (true) : (at = (at + 1) & mask) {
                const found = drawer.material_index[at];
                if (found == 0) {
                    if (table.len == materials.max_frame_materials) return error.TooManyMaterials;
                    drawer.frame_materials.appendAssumeCapacity(m.*);
                    drawer.material_index[at] = @intCast(table.len);
                    break :blk @intCast(table.len);
                }
                if (table[found].eql(m)) break :blk found;
            }
        };
        drawer.last_material = m;
        drawer.last_material_index = index;
        drawer.batch.material = index;
        drawer.batch.material_pad = m.pad;
    }

    fn spriteLayer(drawer: *Drawer, layer: SpriteLayer, sample: batch.Sample) !void {
        if (layer.filter == .sharp and !drawer.sharp_ready) return error.SharpNotEnabled;
        const base = try drawer.reserveInstances(layer, &drawer.instance_count) orelse return;
        if (layer.material.id != .default) {
            try drawer.useMaterial(&layer.material, layer.blend, true);
            // `layer` is a copy on this stack frame: its address says nothing about the next layer's material.
            drawer.last_material = null;
        }
        defer drawer.batch.material = 0;
        const index: u32 = @intCast(drawer.sprite_draws.items.len);
        drawer.sprite_draws.appendAssumeCapacity(.{ .layer = layer, .base = base });
        drawer.batch.instancedRun(layer.sheet.texture, spriteSampleFor(layer.sheet.texture, layer.filter, sample), layer.blend == .straight_alpha, index);
    }

    fn particleLayer(drawer: *Drawer, layer: ParticleLayer, sample: batch.Sample) !void {
        const base = try drawer.reserveInstances(layer, &drawer.particle_count) orelse return;
        // After a failed lazy build (`ensureParticleMaterials`) the layer draws with the default particle shader, but the
        // material is still checked, so the same frame fails the same way on every device.
        if (layer.material.id != .default) {
            if (drawer.material_particles_failed) {
                try drawer.checkMaterial(&layer.material, layer.blend, true);
                drawer.particle_fallbacks += 1;
            } else {
                try drawer.useMaterial(&layer.material, layer.blend, true);
                drawer.last_material = null;
            }
        }
        defer drawer.batch.material = 0;
        const index: u32 = @intCast(drawer.particle_draws.items.len);
        drawer.particle_draws.appendAssumeCapacity(.{ .layer = layer, .base = base });
        drawer.batch.particleRun(layer.sheet.texture, spriteSampleFor(layer.sheet.texture, layer.filter, sample), layer.blend == .straight_alpha, index);
    }

    fn externalLayer(drawer: *Drawer, layer: ExternalLayer) !void {
        const clip = drawer.batch.clips[drawer.batch.depth];
        if (clip.left == clip.right or clip.top == clip.bottom) return;
        const index: u32 = @intCast(drawer.external_draws.items.len);
        drawer.external_draws.appendAssumeCapacity(layer);
        drawer.batch.externalRun(drawer.solid.?, index);
    }

    /// Tells every owner of the frame's external layers whether what `prepareExternal` recorded for it was submitted.
    fn finishExternal(drawer: *Drawer, submitted: bool) void {
        const layers = drawer.external_draws.items;
        for (layers, 0..) |layer, i| {
            const seen = for (layers[0..i]) |earlier| {
                if (earlier.owner == layer.owner) break true;
            } else false;
            if (!seen) layer.vtable.finish(layer.owner, submitted);
        }
    }

    /// Submits a command buffer that cannot draw the frame: either its swapchain texture is acquired (SDL cannot cancel
    /// that) or it only exists for the external layers' uploads and compute. Without external layers there is nothing
    /// to run and it is cancelled.
    fn submitWithoutFrame(drawer: *Drawer, cmd: *sdl.SDL_GPUCommandBuffer) void {
        if (drawer.external_draws.items.len == 0) {
            _ = sdl.SDL_CancelGPUCommandBuffer(cmd);
            return;
        }
        // SDL may present the acquired texture or recycle the buffer without a fence.
        drawer.unfenced_submit = true;
        const blocked = PresentWait.begin();
        const submitted = drawer.device.submit(cmd);
        blocked.end();
        drawer.finishExternal(submitted);
    }

    /// Lets every owner of the frame's external layers create its GPU resources before the command buffer exists.
    fn reserveExternal(drawer: *Drawer) !void {
        // Owners that reserved before a later one failed must not keep a reservation nothing consumes.
        errdefer drawer.finishExternal(false);
        const layers = drawer.external_draws.items;
        for (layers, 0..) |layer, i| {
            const seen = for (layers[0..i]) |earlier| {
                if (earlier.owner == layer.owner) break true;
            } else false;
            if (seen) continue;
            if (layer.vtable.reserve_frame) |reserve| {
                try reserve(layer.owner, .{ .device = drawer.device.handle, .drawer_id = drawer.id, .slot = drawer.next_slot });
            } else {
                try layer.vtable.reserve(layer.owner);
            }
        }
    }

    /// Prepares every owner of the frame's external layers once, with all its layers, outside any render pass.
    fn prepareExternal(drawer: *Drawer, cmd: *sdl.SDL_GPUCommandBuffer) !void {
        const layers = drawer.external_draws.items;
        for (layers, 0..) |layer, i| {
            var seen = false;
            var mask: u32 = 0;
            for (layers, 0..) |other, j| {
                if (other.owner != layer.owner) continue;
                if (j < i) seen = true;
                mask |= @as(u32, 1) << other.layer;
            }
            if (seen) continue;
            try layer.vtable.prepare(layer.owner, cmd, mask);
        }
    }

    fn glyph(drawer: *const Drawer, geometry: *batch.Batch, g: draw.Glyph, canvas_scale: f32) !void {
        if (g.dst.w <= 0 or g.dst.h <= 0 or g.src.w <= 0 or g.src.h <= 0) return;
        const array = drawer.arrays[@backingInt(g.mode)];
        const layer = array.find(g.atlas) orelse return error.BadAtlasId;
        const texture: Texture = .{ .handle = array.handle.?, .width = array.size.width, .height = array.size.height };
        var style: batch.GlyphStyle = .{};
        style.layer_and_slot = layer;
        if (g.mode == .sdf) {
            const sdf = drawer.sdfStyle(g, canvas_scale);
            style.mode[0] = sdf.spread;
            style.mode[1] = sdf.softness;
            if (g.outline) |o| {
                style.mode[2] = sdf.outline_width;
                style.outline = color(o.color);
            }
            style.offset_and_bold[2] = g.sdf_bold;
            if (g.shadow) |s| {
                style.shadow = color(s.color);
                style.offset_and_bold[0..2].* = .{
                    std.math.clamp(s.offset[0] * sdf.canvas_factor, -sdf.spread, sdf.spread) / @as(f32, @floatFromInt(texture.width)),
                    std.math.clamp(s.offset[1] * sdf.canvas_factor, -sdf.spread, sdf.spread) / @as(f32, @floatFromInt(texture.height)),
                };
            }
        }
        geometry.quad(.{ .texture = texture, .src = g.src, .dst = g.dst, .tint = g.tint, .shear = g.shear }, glyphSample(g), style, g.affine);
    }

    fn reserveAtlasPage(drawer: *Drawer, info: ui.text_api.AtlasInfo, id: u16) !void {
        const index = @backingInt(info.mode);
        const array = &drawer.arrays[index];
        if (drawer.arrays[1 - @as(usize, index)].find(id) != null) return error.InvalidAtlasSize;
        try array.validatePage(info);
        if (array.find(id) == null and array.count == array.pages.len) {
            const limit = @min(drawer.device.max_array_layers, drawer.options.max_atlas_layers);
            if (array.count == limit) {
                _ = sdl.SDL_SetError("GabKit %s atlas has no layer for page %u (limit %u)", @tagName(info.mode).ptr, @as(c_uint, id), limit);
                return error.AtlasCapacity;
            }
            array.pages = try drawer.allocator.realloc(array.pages, @min(@as(u32, array.count) * 2, limit));
        }
        _ = try array.reservePage(info, id);
    }

    /// Retain a valid snapshot until a submission succeeds.
    fn queueFrameText(drawer: *Drawer, text: ?Text) !void {
        if (text) |snapshot| drawer.queueUploads(snapshot) catch |failure| switch (failure) {
            error.OutOfMemory => return error.UploadQueueAllocation,
            else => return failure,
        };
    }

    /// Keeps the glyph uploads of a frame that is not drawn, for the next frame that is. `Text.capture` takes the uploads
    /// from the text engine, which hands each out once, so a frame that is captured but then never rendered (the engine's
    /// `Frame.skipPresent`) would lose them and its glyphs would never show. The drawer copies the pixels and applies them,
    /// in order, before the next frame's own.
    ///
    /// The held set stays bounded however many frames are skipped: the text engine uploads whole rows of a page, so rows
    /// that overlap or touch a held band of the same page join it into one band, the newer pixels over the older. Bands that
    /// do not touch stay apart (the rows between them are not known here). The held pixels never exceed one page per atlas
    /// page, and rows a held band already has are written in place. Allocates only while the held pixels or the join buffer
    /// grow to a size they have not had before.
    pub fn holdText(drawer: *Drawer, text: Text) !void {
        if (text.uploads.len == 0) return;
        // Validate against both applied and pending pages without publishing the new mapping, as `queueUploads` does.
        defer for (&drawer.arrays) |*array| array.rollback();
        for (drawer.queued.items) |item| try drawer.reserveAtlasPage(item.info, item.upload.atlas);
        var capacity_error = false;
        for (text.uploads) |u| {
            const info = text.engine.atlasInfo(u.atlas);
            try atlas.Array.validateUpload(info, u);
            drawer.reserveAtlasPage(info, u.atlas) catch |failure| switch (failure) {
                error.AtlasCapacity => {
                    capacity_error = true;
                    continue;
                },
                else => return failure,
            };
            try drawer.holdUpload(u, info);
        }
        if (capacity_error) return error.AtlasCapacity;
    }

    /// Whether a queued upload is a band of whole rows of a page that is `info.w` wide.
    fn wholeRows(item: QueuedUpload, info: ui.text_api.AtlasInfo) bool {
        return item.info.w == info.w and item.upload.x == 0 and item.upload.w == info.w;
    }

    /// Adds `u` to the queue, joining the held bands of its page that it overlaps or touches (see `holdText`).
    fn holdUpload(drawer: *Drawer, u: ui.text_api.Upload, info: ui.text_api.AtlasInfo) !void {
        var lo = u.y;
        var hi = u.y + u.h;
        var joins = false;
        // A partial-width upload has no rows to join: a page that holds one keeps its uploads in order instead.
        var rows_only = u.x == 0 and u.w == info.w;
        for (drawer.queued.items) |item| {
            if (item.upload.atlas == u.atlas and !wholeRows(item, info)) rows_only = false;
        }
        if (rows_only) {
            var grew = true;
            while (grew) {
                grew = false;
                for (drawer.queued.items) |item| {
                    if (item.upload.atlas != u.atlas) continue;
                    const top = item.upload.y;
                    const end = top + item.upload.h;
                    if (top > hi or end < lo) continue;
                    joins = true;
                    if (top < lo or end > hi) grew = true;
                    lo = @min(lo, top);
                    hi = @max(hi, end);
                }
            }
        }
        const w: usize = info.w;
        if (rows_only and joins) {
            // A held band that already has all the new rows takes them in place.
            for (drawer.queued.items) |item| {
                if (item.upload.atlas != u.atlas or item.upload.y > u.y or item.upload.y + item.upload.h < u.y + u.h) continue;
                @memcpy(drawer.upload_pixels.items[item.start + (u.y - item.upload.y) * w ..][0..u.pixels.len], u.pixels);
                return;
            }
        }
        if (!rows_only or !joins) {
            try drawer.upload_pixels.ensureUnusedCapacity(drawer.allocator, u.pixels.len);
            try drawer.queued.ensureUnusedCapacity(drawer.allocator, 1);
            var placement = u;
            placement.pixels = &.{};
            drawer.queued.appendAssumeCapacity(.{ .upload = placement, .info = info, .start = drawer.upload_pixels.items.len });
            drawer.upload_pixels.appendSliceAssumeCapacity(u.pixels);
            return;
        }
        // The joined band: the held bands it covers in queue order, then the new rows over them.
        try drawer.hold_scratch.resize(drawer.allocator, (hi - lo) * w);
        const merged = drawer.hold_scratch.items;
        try drawer.queued.ensureUnusedCapacity(drawer.allocator, 1);
        try drawer.upload_pixels.ensureUnusedCapacity(drawer.allocator, merged.len);
        const items = drawer.queued.items;
        for (items) |item| {
            if (item.upload.atlas != u.atlas or item.upload.y < lo or item.upload.y + item.upload.h > hi) continue;
            @memcpy(merged[(item.upload.y - lo) * w ..][0 .. item.upload.h * w], drawer.upload_pixels.items[item.start..][0 .. item.upload.h * w]);
        }
        @memcpy(merged[(u.y - lo) * w ..][0..u.pixels.len], u.pixels);
        // Drop the bands it replaces, closing the gaps in the pixel store.
        var kept: usize = 0;
        var cursor: usize = 0;
        for (items) |item| {
            if (item.upload.atlas == u.atlas and item.upload.y >= lo and item.upload.y + item.upload.h <= hi) continue;
            const bytes = @as(usize, item.upload.w) * item.upload.h;
            std.mem.copyForwards(u8, drawer.upload_pixels.items[cursor..][0..bytes], drawer.upload_pixels.items[item.start..][0..bytes]);
            drawer.queued.items[kept] = item;
            drawer.queued.items[kept].start = cursor;
            kept += 1;
            cursor += bytes;
        }
        drawer.queued.shrinkRetainingCapacity(kept);
        drawer.upload_pixels.shrinkRetainingCapacity(cursor);
        var placement = u;
        placement.y = lo;
        placement.h = hi - lo;
        placement.pixels = &.{};
        drawer.queued.appendAssumeCapacity(.{ .upload = placement, .info = info, .start = cursor });
        drawer.upload_pixels.appendSliceAssumeCapacity(merged);
    }

    fn queueUploads(drawer: *Drawer, text: Text) !void {
        if (text.uploads.len == 0) return;
        const queued_count = drawer.queued.items.len;
        const queued_bytes = drawer.upload_pixels.items.len;
        var end = queued_bytes;
        for (text.uploads) |u| end = try std.math.add(usize, end, u.pixels.len);
        {
            const pixel_capacity = drawer.upload_pixels.capacity;
            const queue_capacity = drawer.queued.capacity;
            defer if (!drawer.logged_upload_growth and
                ((pixel_capacity != 0 and drawer.upload_pixels.capacity != pixel_capacity) or
                    (queue_capacity != 0 and drawer.queued.capacity != queue_capacity)))
            {
                drawer.logged_upload_growth = true;
                hostlog.line(.info, "GabKit drawer grew atlas upload queue capacity at a frame boundary", .{});
            };
            try drawer.upload_pixels.ensureTotalCapacity(drawer.allocator, end);
            try drawer.queued.ensureUnusedCapacity(drawer.allocator, text.uploads.len);
        }

        // Validate against both applied and pending pages without publishing the new mapping.
        defer for (&drawer.arrays) |*array| array.rollback();
        for (drawer.queued.items) |item| try drawer.reserveAtlasPage(item.info, item.upload.atlas);
        var keep_snapshot = false;
        errdefer if (!keep_snapshot) {
            drawer.queued.shrinkRetainingCapacity(queued_count);
            drawer.upload_pixels.shrinkRetainingCapacity(queued_bytes);
        };
        var capacity_error = false;
        for (text.uploads) |u| {
            const info = text.engine.atlasInfo(u.atlas);
            try atlas.Array.validateUpload(info, u);
            drawer.reserveAtlasPage(info, u.atlas) catch |failure| switch (failure) {
                error.AtlasCapacity => {
                    capacity_error = true;
                    continue;
                },
                else => return failure,
            };
            const start = drawer.upload_pixels.items.len;
            var placement = u;
            placement.pixels = &.{};
            drawer.queued.appendAssumeCapacity(.{
                .upload = placement,
                .info = info,
                .start = start,
            });
            drawer.upload_pixels.appendSliceAssumeCapacity(u.pixels);
        }
        // The valid portion is owned even when the requested configuration exceeds the GPU limit.
        keep_snapshot = true;
        if (capacity_error) return error.AtlasCapacity;
    }

    fn uiQuadCapacity(display: UiLayer) !usize {
        var quads: usize = 0;
        for (display.commands) |*cmd| quads = try std.math.add(usize, quads, switch (cmd.*) {
            .quad => |q| if (q.fill) |f| ui.fill.pieceCount(f, false) else 1,
            .glyph, .solid, .view3d => 1,
            .nine_slice => |q| if (q.fill) |f| ui.fill.pieceCount(f, true) else 9,
            .rects => |r| r.items.len,
            .scissor_push, .paint_scissor_push, .scissor_pop => 0,
            // Its runs: one per listed batch, added below.
            .particles => 0,
        });
        if (display.particles) |lists| quads = try std.math.add(usize, quads, lists.len);
        return quads;
    }

    fn grow(drawer: *Drawer, layers: []const Layer, head_quads: usize) !void {
        drawer.cookie_hdr = drawer.post.wantsHdr();
        var quads = head_quads;
        var passes: usize = 1;
        var sprite_layers: usize = 0;
        var particle_layers: usize = 0;
        var scratch_instances: usize = 0;
        var external_layers: usize = 0;
        var post_layers: usize = 0;
        var fx_total: usize = 0;
        var fx_most: usize = 0;
        for (layers) |layer| switch (layer) {
            .world => |commands| quads = try std.math.add(usize, quads, commands.len),
            // An instanced run takes a run slot but no vertices.
            .sprites => {
                quads = try std.math.add(usize, quads, 1);
                sprite_layers += 1;
            },
            .particles => {
                quads = try std.math.add(usize, quads, 1);
                particle_layers += 1;
            },
            .external => {
                quads = try std.math.add(usize, quads, 1);
                external_layers += 1;
            },
            .ui => |display| {
                quads = try std.math.add(usize, quads, try uiQuadCapacity(display));
                for (display.particles orelse &.{}) |list| {
                    particle_layers += 1;
                    scratch_instances = try std.math.add(usize, scratch_instances, list.instances.len);
                }
            },
            .main, .offscreen => passes = try std.math.add(usize, passes, 1),
            // The scene pass and the pass that resumes the target after it.
            .scene3d => passes = try std.math.add(usize, passes, 2),
            .post_world => {},
            // The multiply run in the world pass, one quad per light, and the light pass.
            .lights => |l| {
                const cap: usize = if (drawer.light.on()) drawer.light.config.resolve().max_lights else 0;
                // `lightPass` culls off-screen lights before it counts against `max_lights`, so which lights draw depends on the
                // frame, not on their order here. The bound that holds whatever is culled: one quad per light that can draw,
                // plus the extra stacked quads of the cookies, at most the sum over all sprite lights and at most
                // `max_lights` cookies of the full stack.
                const steps: usize = if (drawer.cookie_hdr) @intFromFloat(light_cookie_steps) else 1;
                var extra: usize = 0;
                for (l.sprites) |sprite| extra = try std.math.add(usize, extra, cookieQuads(sprite.intensity, drawer.cookie_hdr) - 1);
                extra = @min(extra, @min(cap, l.sprites.len) * (steps - 1));
                const lights = @min(cap, try std.math.add(usize, l.point.len, l.sprites.len));
                quads = try std.math.add(usize, quads, 1 + lights + extra);
                passes = try std.math.add(usize, passes, 1);
            },
            // A world pass, up to `max_mips` down and `max_mips - 1` up passes, the pixel-art resolve and the resumed primary pass.
            .post => |params| {
                quads = try std.math.add(usize, quads, 1);
                passes = try std.math.add(usize, passes, 2 * postfx.max_mips + 3);
                post_layers += 1;
                // The effects' passes and the scaling pass before the `final` ones.
                if (params.effects.len != 0) {
                    passes = try std.math.add(usize, passes, params.effects.len + 1);
                    fx_total = try std.math.add(usize, fx_total, params.effects.len);
                    fx_most = @max(fx_most, params.effects.len);
                }
            },
        };
        // A registered 3D view takes one pass per UI view command; the table is small and fixed.
        if (drawer.scene.hasViews()) passes = try std.math.add(usize, passes, s3.max_views);
        if (passes > drawer.passes.capacity) {
            try drawer.passes.ensureTotalCapacity(drawer.allocator, passes);
            if (!drawer.logged_pass_growth) {
                drawer.logged_pass_growth = true;
                hostlog.line(.info, "GabKit drawer grew render pass capacity at a frame boundary", .{});
            }
        }
        try drawer.sprite_draws.ensureTotalCapacity(drawer.allocator, sprite_layers);
        try drawer.particle_draws.ensureTotalCapacity(drawer.allocator, particle_layers);
        try drawer.particle_scratch.ensureTotalCapacity(drawer.allocator, scratch_instances);
        try drawer.external_draws.ensureTotalCapacity(drawer.allocator, external_layers);
        try drawer.post_draws.ensureTotalCapacity(drawer.allocator, post_layers);
        if (post_layers != 0) {
            // The built-in depth of field and bloom are effects of every bracket that has them.
            try drawer.fx_list.ensureTotalCapacity(drawer.allocator, fx_total + 2 * post_layers);
            try drawer.fx_order.ensureTotalCapacity(drawer.allocator, fx_most + 2);
            try drawer.fx_input.ensureTotalCapacity(drawer.allocator, fx_most + 2);
            try drawer.fx_idle.ensureTotalCapacity(drawer.allocator, fx_total);
            try drawer.fx_bytes.ensureTotalCapacity(drawer.allocator, fx_payload_reserve);
        }
        if (quads > drawer.batch.vertices.len / 4) {
            const capacity = @max(quads, drawer.batch.vertices.len / 2);
            const vertex_bytes = std.math.cast(u32, try std.math.mul(usize, capacity, 4 * @sizeOf(batch.Vertex))) orelse
                return error.VertexSizeOverflow;
            var next_batch = try batch.Batch.init(drawer.allocator, @intCast(capacity));
            errdefer next_batch.deinit(drawer.allocator);
            next_batch.chunk_vertices = drawer.batch.chunk_vertices;
            var next_slots: [slot_count]Slot = @splat(.{});
            if (!drawer.headless) {
                errdefer drawer.releaseSlots(next_slots);
                try drawer.allocateSlots(&next_slots, vertex_bytes);
                try drawer.wait();
                drawer.releaseSlots(drawer.slots);
            }
            drawer.batch.deinit(drawer.allocator);
            drawer.batch = next_batch;
            drawer.prefix = null;
            drawer.slots = next_slots;
            drawer.atlas_slot = null;
            if (!drawer.logged_growth) {
                drawer.logged_growth = true;
                hostlog.line(.info, "GabKit drawer grew vertex capacity at a frame boundary", .{});
            }
        }
    }

    fn ensureAtlasTextures(drawer: *Drawer) !void {
        for (drawer.queued.items) |item| try drawer.reserveAtlasPage(item.info, item.upload.atlas);
        if (drawer.headless) {
            for (&drawer.arrays) |*array| {
                if (array.count == 0 or (array.handle != null and array.count <= array.size.layers)) continue;
                array.handle = drawer.headlessTexture(array.size.width, array.size.height).handle;
                drawer.prefix = null;
                array.size.layers = @intCast(array.pages.len);
            }
            return;
        }
        const device = drawer.device;
        for (&drawer.arrays) |*array| {
            if (array.count == 0 or (array.handle != null and array.count <= array.size.layers)) continue;
            const layers: u16 = @intCast(array.pages.len);
            const next = try device.image(array.size.width, array.size.height, layers, dev.coverage, sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, true);
            errdefer sdl.SDL_ReleaseGPUTexture(device.handle, next);
            if (array.handle) |old| {
                const cmd = try device.command();
                const copy = sdl.SDL_BeginGPUCopyPass(cmd);
                for (0..array.committed) |layer| {
                    const loc: sdl.SDL_GPUTextureLocation = .{ .texture = old, .layer = @intCast(layer) };
                    var dest = loc;
                    dest.texture = next;
                    sdl.SDL_CopyGPUTextureToTexture(copy, &loc, &dest, array.size.width, array.size.height, 1, false);
                }
                sdl.SDL_EndGPUCopyPass(copy);
                if (!device.submit(cmd)) return error.GpuSubmit;
                sdl.SDL_ReleaseGPUTexture(device.handle, old);
            }
            array.handle = next;
            drawer.prefix = null;
            if (layers > array.size.layers and !drawer.logged_atlas_growth) {
                drawer.logged_atlas_growth = true;
                hostlog.line(.info, "GabKit drawer grew atlas array layers at a frame boundary", .{});
            }
            array.size.layers = layers;
        }
    }

    fn waitAtlas(drawer: *Drawer) !void {
        if (drawer.atlas_slot) |i| {
            try drawer.slots[i].wait(drawer.device);
            drawer.atlas_slot = null;
        }
    }

    fn stageUploadBatch(drawer: *Drawer, cursor: *UploadCursor, staging: *sdl.SDL_GPUTransferBuffer, staging_bytes: u32, regions: []atlas.Region) ![]const atlas.Region {
        const gpu = drawer.device.handle;
        const raw = sdl.SDL_MapGPUTransferBuffer(gpu, staging, false) orelse return error.TransferMap;
        defer sdl.SDL_UnmapGPUTransferBuffer(gpu, staging);
        const memory: [*]u8 = @ptrCast(raw);
        var count: usize = 0;
        var end: usize = 0;
        const queued = drawer.queued.items;
        while (cursor.item < queued.len and count < regions.len) : (count += 1) {
            const offset = std.mem.alignForward(usize, end, 4);
            if (offset >= staging_bytes) break;
            const item = queued[cursor.item];
            const u = item.upload;
            const available: u32 = @intCast(staging_bytes - offset);
            // Use whole rows when possible. A narrow buffer can split an individual row.
            const rows = if (cursor.x == 0) available / u.w else 0;
            const w = @min(u.w - cursor.x, available);
            const h = @max(1, @min(u.h - cursor.y, rows));
            const bytes = @as(usize, w) * h;
            const start = item.start + @as(usize, cursor.y) * u.w + cursor.x;
            @memcpy(memory[offset..][0..bytes], drawer.upload_pixels.items[start..][0..bytes]);
            end = offset + bytes;
            const array = drawer.arrays[@backingInt(item.info.mode)];
            regions[count] = .{
                .offset = @intCast(offset),
                .layer = array.find(u.atlas).?,
                .mode = item.info.mode,
                .x = u.x + cursor.x,
                .y = u.y + cursor.y,
                .w = w,
                .h = h,
            };
            cursor.x += w;
            if (cursor.x == u.w) {
                cursor.x = 0;
                cursor.y += h;
            }
            if (cursor.y == u.h) {
                cursor.item += 1;
                cursor.y = 0;
            }
        }
        return regions[0..count];
    }

    fn encodeUploads(drawer: *Drawer, cmd: *sdl.SDL_GPUCommandBuffer, uploads: StagedAtlas) void {
        const timing = gpu_timing.scope(cmd, .upload);
        defer timing.end();
        const copy = sdl.SDL_BeginGPUCopyPass(cmd);
        defer sdl.SDL_EndGPUCopyPass(copy);
        for (uploads.regions) |region| {
            sdl.SDL_UploadToGPUTexture(copy, &.{ .transfer_buffer = uploads.staging, .offset = region.offset }, &.{
                .texture = uploads.scratch_texture orelse drawer.arrays[@backingInt(region.mode)].handle,
                .layer = region.layer,
                .x = region.x,
                .y = region.y,
                .w = region.w,
                .h = region.h,
                .d = 1,
            }, false);
        }
    }

    fn atlasUploadBytes(drawer: *const Drawer) u32 {
        return if (drawer.options.upload_bytes == 0) default_upload_bytes else drawer.options.upload_bytes;
    }

    fn reserveAtlasStaging(drawer: *Drawer, bytes: u32) !void {
        if (bytes <= drawer.atlas_staging_capacity) return;
        const device = drawer.device;
        const next = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD, bytes);
        if (drawer.atlas_staging) |old| sdl.SDL_ReleaseGPUTransferBuffer(device.handle, old);
        drawer.atlas_staging = next;
        drawer.atlas_staging_capacity = bytes;
    }

    fn uploadBeforeDraw(drawer: *Drawer, slot: *Slot) ![]const atlas.Region {
        if (drawer.queued.items.len == 0) return &.{};
        try drawer.waitAtlas();
        var cursor: UploadCursor = .{};
        const staging_bytes = drawer.atlasUploadBytes();
        try drawer.reserveAtlasStaging(staging_bytes);
        const staging = drawer.atlas_staging.?;
        while (true) {
            const regions = try drawer.stageUploadBatch(&cursor, staging, staging_bytes, drawer.regions);
            drawer.frame_uploads += @intCast(regions.len);
            for (regions) |region| drawer.frame_upload_bytes += @as(u64, region.w) * region.h;
            if (cursor.item == drawer.queued.items.len) return regions;
            const cmd = try drawer.device.command();
            drawer.encodeUploads(cmd, .{ .staging = staging, .regions = regions });
            slot.arm(drawer.device.submitFenced(cmd) orelse {
                drawer.unfenced_submit = true;
                return error.GpuSubmit;
            });
            drawer.atlas_slot = drawer.next_slot;
            try drawer.waitAtlas();
        }
    }

    pub fn render(drawer: *Drawer, target: Offscreen, frame: Frame) !Stats {
        return drawer.renderLaidOut(target, .{ target.width, target.height }, frame);
    }

    /// `render` for a frame laid out in `layout` pixels into a target of another size: every layer, clip and pixel size is in `layout`
    /// pixels and the picture is the whole layout, scaled to the target. This is what the Android surface scale does to a window.
    pub fn renderLaidOut(drawer: *Drawer, target: Offscreen, layout: [2]u32, frame: Frame) !Stats {
        std.debug.assert(!drawer.headless);
        var own: Profile = .{ .clock = profiler.nowNs };
        const prof = ownProfile(frame, &own);
        errdefer {
            if (prof) |p| if (p.on_stage) |onStage| onStage(.outside);
        }
        const ready = blk: {
            const setup_zone = profiler.zone("host.drawer.setup");
            defer setup_zone.end();
            const start = Profile.begin(prof, .setup);
            try drawer.queueFrameText(frame.text);
            if (drawer.device.handle != target.device.handle) return error.WrongDevice;
            try drawer.ensureMasks(frame);
            drawer.ensureParticleMaterials(frame);
            try drawer.ensureTextMaterials(frame);
            drawer.refreshEffects(false);
            try drawer.ensureScene3d(frame, null);
            break :blk Profile.mark(prof, .setup, .prepare, start);
        };
        const split = layout[0] != target.width or layout[1] != target.height;
        return drawer.renderTarget(.{ .texture = target.texture, .width = layout[0], .height = layout[1], .pw = if (split) target.width else 0, .ph = if (split) target.height else 0 }, frame, prof, drawer.pipelines, ready);
    }

    pub fn present(drawer: *Drawer, window: *sdl.SDL_Window, frame: Frame) !Stats {
        std.debug.assert(!drawer.headless);
        // The frame is composed: the compose window closes until the host opens the next one.
        dev.Guard.compose_open = false;
        var own: Profile = .{ .clock = profiler.nowNs };
        const prof = ownProfile(frame, &own);
        errdefer {
            if (prof) |p| if (p.on_stage) |onStage| onStage(.outside);
        }
        const setup = blk: {
            const setup_zone = profiler.zone("host.drawer.setup");
            defer setup_zone.end();
            const start = Profile.begin(prof, .setup);
            try drawer.queueFrameText(frame.text);
            try drawer.ensureMasks(frame);
            drawer.ensureParticleMaterials(frame);
            try drawer.ensureTextMaterials(frame);
            const pipelines = try drawer.pipelinesForFormat(try drawer.windowFormat(window));
            drawer.refreshComposites();
            drawer.refreshFrameEffects();
            drawer.refreshEffects(false);
            try drawer.ensureScene3d(frame, drawer.swapchain_format);
            drawer.notifyFormats();
            const pixels = try drawer.drawableSize(window);
            break :blk .{ .pipelines = pipelines, .pixels = pixels, .ready = Profile.mark(prof, .setup, .prepare, start) };
        };
        if (host.surface.active()) drawer.surface_split = true;
        const texture = predictTexture(setup.pixels, .{ drawer.swapchain.width, drawer.swapchain.height }, drawer.swapchain_layout, drawer.swapchain_scale, host.surface.active(), host.surface.scale());
        return drawer.renderTarget(.{ .window = window, .width = setup.pixels.width, .height = setup.pixels.height, .format = try drawer.windowFormat(window), .pw = texture.w, .ph = texture.h }, frame, prof, setup.pipelines, setup.ready);
    }

    fn windowFormat(drawer: *const Drawer, window: *sdl.SDL_Window) !sdl.SDL_GPUTextureFormat {
        const format = sdl.SDL_GetGPUSwapchainTextureFormat(drawer.device.handle, window);
        if (format == sdl.SDL_GPU_TEXTUREFORMAT_INVALID) return error.SwapchainAcquire;
        return format;
    }

    /// Opts in to post-processing (docs/host.md "Render targets and post-processing"): builds the post pipelines now, in
    /// every format the drawer has, and sets the tier. Call it at boot, before the first frame or between frames. A
    /// game that never calls it pays nothing: `Layer.post_world` and `Layer.post` do nothing. Safe to repeat: it then
    /// only sets the tier, like `setPostConfig`.
    pub fn enablePost(drawer: *Drawer, config: PostConfig) !void {
        if (drawer.post.enabled) return drawer.setPostConfig(config);
        if (dev.Guard.composing()) return error.PostEnabledWhileComposing;
        try config.validate();
        if (!drawer.headless) {
            const boundary = dev.Boundary.enter();
            defer boundary.leave();
            try drawer.pipelines.initPost(drawer.device, dev.rgba);
            if (drawer.swapchain_format != sdl.SDL_GPU_TEXTUREFORMAT_INVALID and drawer.swapchain_format != dev.rgba)
                try drawer.swapchain_pipelines.initPost(drawer.device, drawer.swapchain_format);
            drawer.post.support = postfx.queryHdrSupport(drawer.device.handle);
            try drawer.ensureBloomEffect();
        }
        drawer.post.config = config;
        drawer.post.enabled = true;
        drawer.prepareHdr();
        drawer.notifyFormats();
    }

    /// Changes the tier or its overrides. Safe at any time: no GPU object is touched here, and the next frame creates
    /// or resizes the targets at its own boundary. Nothing calls this for you: tiers never switch by themselves.
    pub fn setPostConfig(drawer: *Drawer, config: PostConfig) !void {
        if (!drawer.post.enabled) return error.PostNotEnabled;
        try config.validate();
        drawer.post.config = config;
        // Asking for HDR for the first time builds the RGBA16F pipelines: do it now unless the frame is being composed, when
        // the next frame boundary does it (a pipeline built mid-frame is an R1 violation).
        if (!dev.Guard.composing() and !dev.Guard.frame_recording) {
            drawer.prepareHdr();
            drawer.notifyFormats();
        }
    }

    pub fn postConfig(drawer: *const Drawer) PostConfig {
        return drawer.post.config;
    }

    /// The tier a game gets by default on this GPU (`post.pickQuality`): a heuristic on the device name.
    pub fn defaultPostQuality(drawer: *const Drawer) PostQuality {
        return postfx.pickQuality(std.mem.span(drawer.device.name()));
    }

    /// The preset a player's choice gives on this GPU (docs/host.md "Graphics presets"): `.auto` is the device's level by its name.
    pub fn graphicsPreset(drawer: *const Drawer, setting: GraphicsSetting) GraphicsPreset {
        return GraphicsPreset.init(setting, std.mem.span(drawer.device.name()));
    }

    /// Opts in to 2D lighting (docs/host.md "2D lighting"): builds the light pipelines now (RGBA8, the world target's format) and the post composite (in every format the drawer
    /// has; a lit bracket ends with it even when post is off), and sets the tier. Call it at boot,
    /// before the first frame or between frames. A game that never calls it pays nothing: `Layer.lights` does nothing.
    /// Safe to repeat: it then only sets the tier, like `setLightConfig`.
    pub fn enableLighting(drawer: *Drawer, config: LightConfig) !void {
        if (drawer.light.enabled) {
            drawer.light.config = config;
            return;
        }
        if (dev.Guard.composing()) return error.LightingEnabledWhileComposing;
        if (!drawer.headless) {
            const boundary = dev.Boundary.enter();
            defer boundary.leave();
            try drawer.pipelines.initPost(drawer.device, dev.rgba);
            try drawer.pipelines.initLight(drawer.device, dev.rgba);
            if (drawer.hdr_ready) try drawer.hdr_pipelines.initLight(drawer.device, postfx.hdr_format);
            if (drawer.swapchain_format != sdl.SDL_GPU_TEXTUREFORMAT_INVALID and drawer.swapchain_format != dev.rgba) {
                try drawer.swapchain_pipelines.initPost(drawer.device, drawer.swapchain_format);
                try drawer.swapchain_pipelines.initLightApply(drawer.device, drawer.swapchain_format);
            }
        }
        drawer.light.config = config;
        drawer.light.enabled = true;
    }

    pub const light_contributor_capacity = LightHooks.capacity;

    fn lightFormats(drawer: *const Drawer) [hook.slot_count]sdl.SDL_GPUTextureFormat {
        const invalid = sdl.SDL_GPU_TEXTUREFORMAT_INVALID;
        return .{ dev.rgba, invalid, if (drawer.hdr_ready) postfx.hdr_format else invalid };
    }

    /// Registers a contributor and reserves its pipelines and upload capacity at a frame boundary.
    /// Release its registration before destroying the owner. A format change re-runs ensure
    /// at the next boundary that uses this contributor.
    pub fn prepareLightContributor(drawer: *Drawer, item: LightContributor, hint: hooklight.PrepareHint) !void {
        if (dev.Guard.composing() or dev.Guard.frame_recording) return error.LightContributorWhileComposing;
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        drawer.prepareHdr();
        try drawer.light_hooks.prepare(drawer.allocator, drawer.device, drawer.lightFormats(), slot_count, &drawer.light_scratch, item, hint, drawer.headless);
    }

    pub fn releaseLightContributor(drawer: *Drawer, owner: *anyopaque) void {
        std.debug.assert(!dev.Guard.frame_recording);
        drawer.light_hooks.release(owner);
    }

    /// Changes the lighting tier or its overrides. Safe at any time: the next frame creates or resizes the light target at
    /// its own boundary. Nothing calls this for you: tiers never switch by themselves.
    pub fn setLightConfig(drawer: *Drawer, config: LightConfig) !void {
        if (!drawer.light.enabled) return error.LightingNotEnabled;
        drawer.light.config = config;
    }

    pub fn lightConfig(drawer: *const Drawer) LightConfig {
        return drawer.light.config;
    }

    /// The lighting tier a game gets by default on this GPU (`light.pickQuality`): a heuristic on the device name.
    pub fn defaultLightQuality(drawer: *const Drawer) LightQuality {
        return lighting.pickQuality(std.mem.span(drawer.device.name()));
    }

    /// The light target's size now (0 x 0 until the first lit frame has run).
    pub fn lightTargetSize(drawer: *const Drawer) [2]u32 {
        return .{ drawer.light.width, drawer.light.height };
    }

    /// Normal-mapped sprites are allowed: lighting is on and the tier (or its override) says so. A game picks
    /// `lighting.normalMaterial` or its flat material by this.
    pub fn normalMapsOn(drawer: *const Drawer) bool {
        return drawer.light.on() and drawer.light.config.resolve().normal_maps;
    }

    /// Opts in to the built-in materials (`Material.flash`, `tint`, `outline`, `dissolve`, `palette`, `grayscale`):
    /// builds their pipelines now. Call it at boot, before the first frame, or between frames; a game that never
    /// calls it pays nothing. Safe to repeat.
    pub fn enableMaterials(drawer: *Drawer) !void {
        if (drawer.materials.builtin) return;
        try drawer.addMaterialPipelines(0, null);
        drawer.materials.builtin = true;
        drawer.materials.generation +%= 1;
    }

    /// Opts in to `Filter.sharp`: builds its six pipelines in every target format the drawer has now, and in every one it
    /// creates later. Call it at boot or on a loading screen, like `enableMaterials`. A game that never calls it pays nothing.
    /// Drawing a `.sharp` sprite, sprite layer or an entry of `UiLayer.filters` without it fails the frame with
    /// `error.SharpNotEnabled`; a UI node's own `filter = .sharp` draws `point` and is logged once. The cached UI geometry is
    /// dropped, so those nodes draw `sharp` from the next frame.
    /// Call it between frames: inside `Game.frame` it fails with `error.SharpEnabledWhileComposing`. Safe to repeat, and if
    /// it fails nothing is left half built.
    pub fn enableSharp(drawer: *Drawer) !void {
        if (drawer.sharp_ready) return;
        if (dev.Guard.composing()) return error.SharpEnabledWhileComposing;
        if (!drawer.headless) {
            const boundary = dev.Boundary.enter();
            defer boundary.leave();
            try drawer.pipelines.initSharp(drawer.device, dev.rgba);
            errdefer drawer.pipelines.releaseSharp(drawer.device);
            if (drawer.hdr_ready) try drawer.hdr_pipelines.initSharp(drawer.device, postfx.hdr_format);
            errdefer if (drawer.hdr_ready) drawer.hdr_pipelines.releaseSharp(drawer.device);
            if (drawer.swapchain_format != sdl.SDL_GPU_TEXTUREFORMAT_INVALID and drawer.swapchain_format != dev.rgba)
                try drawer.swapchain_pipelines.initSharp(drawer.device, drawer.swapchain_format);
        }
        drawer.sharp_ready = true;
        // The cached UI prefix has the nodes that asked for sharp drawn as point.
        drawer.prefix = null;
    }

    /// Opts in to 2D shapes (`World.shape`): builds the shape pipeline in every target format the drawer has now, and in every
    /// one it creates later. Call it at boot or on a loading screen, like `enableSharp`. A game that never calls it pays
    /// nothing, and drawing a shape without it fails the frame with `error.ShapesNotEnabled`.
    /// Call it between frames: inside `Game.frame` it fails with `error.ShapesEnabledWhileComposing`. Safe to repeat, and if
    /// it fails nothing is left half built.
    pub fn enableShapes(drawer: *Drawer) !void {
        if (drawer.shapes_ready) return;
        if (dev.Guard.composing()) return error.ShapesEnabledWhileComposing;
        if (!drawer.headless) {
            const boundary = dev.Boundary.enter();
            defer boundary.leave();
            try drawer.pipelines.initShape(drawer.device, dev.rgba);
            errdefer drawer.pipelines.releaseShape(drawer.device);
            if (drawer.hdr_ready) try drawer.hdr_pipelines.initShape(drawer.device, postfx.hdr_format);
            errdefer if (drawer.hdr_ready) drawer.hdr_pipelines.releaseShape(drawer.device);
            if (drawer.swapchain_format != sdl.SDL_GPU_TEXTUREFORMAT_INVALID and drawer.swapchain_format != dev.rgba)
                try drawer.swapchain_pipelines.initShape(drawer.device, drawer.swapchain_format);
        }
        drawer.shapes_ready = true;
    }

    /// Registers a custom material shader (docs/host.md, "Sprite materials") and returns the id to build
    /// `Material.custom` with. Builds its pipelines in every format the drawer has, so register at boot. At most
    /// `materials.max_custom` per drawer.
    ///
    /// The drawer copies the shader bytes: the slices in `desc` need not outlive the call (a pack-loaded shader
    /// may be freed), and a pipeline rebuild for a new swapchain format uses the copy. `desc.abi` must equal
    /// `materials.abi` (shaders.sh stamps it next to each compiled material), else `error.MaterialAbiMismatch`.
    pub fn registerMaterial(drawer: *Drawer, desc: MaterialDesc) !MaterialId {
        if (desc.abi != materials.abi) {
            materialFailure("material '{s}' was compiled against material ABI {d}, this host is ABI {d}: rebuild it with host/scripts/shaders.sh", .{ desc.name, desc.abi, materials.abi });
            return error.MaterialAbiMismatch;
        }
        if (desc.samplers == 0 or desc.samplers > 2) {
            materialFailure("material '{s}': samplers must be 1 or 2, not {d}", .{ desc.name, desc.samplers });
            return error.InvalidMaterial;
        }
        if (dev.Guard.composing()) return error.MaterialRegisteredWhileComposing;
        const slot = for (drawer.materials.custom, 1..) |entry, i| {
            if (entry == null) break i;
        } else {
            materialFailure("material '{s}': all {d} custom material slots are taken", .{ desc.name, materials.max_custom });
            return error.TooManyMaterials;
        };
        const owned = try copyMaterialDesc(drawer.allocator, desc);
        errdefer drawer.allocator.free(owned.bytes);
        drawer.addMaterialPipelines(slot, owned.desc) catch |err| {
            materialFailure("material '{s}': building its pipelines failed: {s}", .{ desc.name, hostlog.errorText(err) });
            return err;
        };
        drawer.materials.custom[slot - 1] = owned.desc;
        drawer.materials.generation +%= 1;
        drawer.materials.owned[slot - 1] = owned.bytes;
        return @fromBackingInt(@intCast(materials.first_custom + slot - 1));
    }

    /// Dev builds: swaps the shader of a material that is already registered (`id` from `registerMaterial`, or any built-in
    /// id for the shared built-in shader, once `enableMaterials` ran) for `desc`, with the new pipelines built in every set
    /// the drawer has. Call it between frames (never inside the compose window), as `host.shader_reload` does. Atomic: on
    /// any error the old shader keeps drawing and the error is returned and logged. Materials made with `Material.custom`
    /// keep working: ids and parameter blocks do not change, only the code behind them.
    pub fn reloadMaterial(drawer: *Drawer, id: MaterialId, desc: MaterialDesc) !void {
        if (comptime !materials.live) @compileError("Drawer.reloadMaterial needs live control on a desktop target");
        if (desc.abi != materials.abi) {
            materialFailure("material '{s}' was compiled against material ABI {d}, this host is ABI {d}", .{ desc.name, desc.abi, materials.abi });
            return error.MaterialAbiMismatch;
        }
        if (desc.samplers == 0 or desc.samplers > 2) {
            materialFailure("material '{s}': samplers must be 1 or 2, not {d}", .{ desc.name, desc.samplers });
            return error.InvalidMaterial;
        }
        if (dev.Guard.composing()) return error.MaterialRegisteredWhileComposing;
        const slot = materials.shaderSlot(id) orelse return error.UnknownMaterial;
        if (slot == 0) {
            if (!drawer.materials.builtin) return error.UnknownMaterial;
        } else if (drawer.materials.custom[slot - 1] == null) return error.UnknownMaterial;
        const registered = drawer.materialSamplers(id).?;
        if (registered != desc.samplers) {
            materialFailure("material '{s}': it was registered with {d} samplers, the reloaded shader declares {d}", .{ desc.name, registered, desc.samplers });
            return error.InvalidMaterial;
        }
        var owned = try copyMaterialDesc(drawer.allocator, desc);
        errdefer drawer.allocator.free(owned.bytes);
        // A reload without a layout file keeps the registered layout hash.
        if (owned.desc.layout_hash == null and slot != 0) owned.desc.layout_hash = drawer.materials.custom[slot - 1].?.layout_hash;
        drawer.swapMaterialPipelines(slot, owned.desc) catch |err| {
            materialFailure("material '{s}': rebuilding its pipelines failed: {s}", .{ desc.name, hostlog.errorText(err) });
            return err;
        };
        if (slot == 0) {
            drawer.allocator.free(drawer.materials.builtin_owned);
            drawer.materials.builtin_desc = owned.desc;
            drawer.materials.builtin_owned = owned.bytes;
        } else {
            drawer.allocator.free(drawer.materials.owned[slot - 1]);
            drawer.materials.custom[slot - 1] = owned.desc;
            drawer.materials.owned[slot - 1] = owned.bytes;
        }
        drawer.materials.generation +%= 1;
    }

    /// Live shader reload (docs/host.md "Live shaders"): after a reload landed (`builtin_shaders.reloads` moved), calls `ensure` again for what
    /// the drawer keeps that was built from a shader, so each rebuilds the pipelines its `FullscreenPipes` mark stale. `listed` false: the
    /// composites, frame effects, light contributors and frame copy `prepare*` registered, and the built-in bloom and depth of field, once per
    /// reload. `listed` true: the post effects `preparePostEffect` ran for (`live_listed`; one never prepared is left alone), each once per reload the
    /// next time a frame lists it. Reloads before the drawer was made do not count (`init`). A failure is logged once per reload and the old pipelines keep drawing. Frame boundary only.
    fn refreshEffects(drawer: *Drawer, comptime listed: bool) void {
        if (comptime !materials.live) return;
        if (drawer.headless) return;
        const reloads = builtin_shaders.reloads;
        if (reloads == 0) return;
        if (listed) {
            var formats: ?[hook.slot_count]sdl.SDL_GPUTextureFormat = null;
            for (drawer.fx_list.items) |ref| {
                if (ref.builtin != .user) continue;
                // Only an effect `preparePostEffect` ran `ensure` for: the drawer never builds one the game left unprepared.
                const one: *LiveSeen = for (drawer.live_listed.items) |*known| {
                    if (known.owner == ref.owner) break known;
                } else continue;
                if (one.seen == reloads) continue;
                one.seen = reloads;
                const boundary = dev.Boundary.enter();
                defer boundary.leave();
                if (formats == null) formats = drawer.postFormats();
                ref.vtable.ensure(ref.owner, &.{ .device = drawer.device, .formats = formats.? }) catch |err|
                    hostlog.line(.warn, "GabKit post effect not rebuilt after a shader reload: %s", .{hostlog.errorText(err).ptr});
            }
            return;
        }
        if (drawer.live_refreshed == reloads) return;
        drawer.live_refreshed = reloads;
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        if (drawer.post.enabled) drawer.ensureBloomEffect() catch |err|
            hostlog.line(.warn, "GabKit bloom not rebuilt after a shader reload: %s", .{hostlog.errorText(err).ptr});
        // Not `ensureDofEffect`: a failed reload keeps the old pipelines and never turns the effect off.
        if (drawer.builtin.dof.low_down != null) drawer.builtin.dof.ensure(&.{ .device = drawer.device, .formats = drawer.postFormats() }) catch |err|
            hostlog.line(.warn, "GabKit depth of field not rebuilt after a shader reload: %s", .{hostlog.errorText(err).ptr});
        drawer.light_hooks.reload(drawer.device);
        const composite_formats = drawer.compositeFormats();
        drawer.composites_refreshing = true;
        for (drawer.composite_prepared[0..drawer.composite_count]) |e| {
            e.ensure(e.owner, &.{ .device = drawer.device, .formats = composite_formats }) catch |err|
                hostlog.line(.warn, "GabKit composite override not rebuilt after a shader reload: %s", .{hostlog.errorText(err).ptr});
        }
        drawer.composites_refreshing = false;
        const frame_formats = drawer.frameFormats();
        drawer.ffx_refreshing = true;
        defer drawer.ffx_refreshing = false;
        if (drawer.ffx.copy_ready) drawer.ffx.ensureCopy(drawer.device, frame_formats) catch |err|
            hostlog.line(.warn, "GabKit frame stage copy not rebuilt after a shader reload: %s", .{hostlog.errorText(err).ptr});
        for (drawer.ffx_prepared[0..drawer.ffx_prepared_count]) |e| {
            e.ensure(e.owner, &.{ .device = drawer.device, .formats = frame_formats }) catch |err|
                hostlog.line(.warn, "GabKit frame effect not rebuilt after a shader reload: %s", .{hostlog.errorText(err).ptr});
        }
    }

    /// Live builds: builds every built-in sprite, UI, text, post, lighting and 3D pipeline again from the shaders `builtinShader` gives now
    /// (`shader_reload.Reload.watchBuiltins` has just changed them), then releases the old ones. All or nothing: on an error the old
    /// pipelines keep drawing. Effects built from a built-in shader (the bloom, a game's `FullscreenPipes`) are refreshed at the next
    /// boundary (`refreshEffects`). Call it between frames, never inside the compose window. Not rebuilt: the fog's compute pipelines.
    pub fn reloadBuiltins(drawer: *Drawer) !void {
        if (comptime !materials.live) @compileError("Drawer.reloadBuiltins needs live control on a desktop target");
        if (dev.Guard.composing()) return error.MaterialRegisteredWhileComposing;
        if (drawer.headless) return;
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        const sets = [_]struct { set: *pipeline.Set, format: sdl.SDL_GPUTextureFormat, on: bool }{
            .{ .set = &drawer.pipelines, .format = dev.rgba, .on = true },
            .{ .set = &drawer.hdr_pipelines, .format = postfx.hdr_format, .on = drawer.hdr_ready },
            .{ .set = &drawer.swapchain_pipelines, .format = drawer.swapchain_format, .on = drawer.swapchain_format != sdl.SDL_GPU_TEXTUREFORMAT_INVALID and drawer.swapchain_format != dev.rgba },
        };
        var next: [sets.len]?pipeline.Set = @splat(null);
        errdefer for (next) |built| if (built) |set| set.deinit(drawer.device);
        for (sets, &next) |s, *made| {
            if (s.on) made.* = try s.set.rebuildLike(drawer.device, s.format, &drawer.materials);
        }
        try drawer.scene.reloadShaders(drawer.device);
        for (sets, next) |s, made| {
            const set = made orelse continue;
            const old = s.set.*;
            s.set.* = set;
            old.deinit(drawer.device);
        }
        // The cached UI prefix and the sets copied into a frame in flight are the old pipelines' (SDL keeps them alive until done).
        drawer.prefix = null;
    }

    /// The samplers the registered shader of `id` reads (1 or 2), or null when `id` has no shader here (`.default`, an
    /// unregistered slot, or the built-ins before `enableMaterials`).
    pub fn materialSamplers(drawer: *const Drawer, id: MaterialId) ?u8 {
        const slot = materials.shaderSlot(id) orelse return null;
        if (slot == 0) {
            if (!drawer.materials.builtin) return null;
            return (if (comptime materials.live) drawer.materials.builtin_desc orelse pipeline.builtinMaterial() else pipeline.builtinMaterial()).samplers;
        }
        return (drawer.materials.custom[slot - 1] orelse return null).samplers;
    }

    /// Replaces one material shader's pipelines in every set that has them, all or none.
    fn swapMaterialPipelines(drawer: *Drawer, slot: usize, desc: MaterialDesc) !void {
        if (drawer.headless) return;
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        const Swap = struct { set: *pipeline.Set, format: sdl.SDL_GPUTextureFormat, on: bool };
        const targets = [_]Swap{
            .{ .set = &drawer.pipelines, .format = dev.rgba, .on = true },
            .{ .set = &drawer.hdr_pipelines, .format = postfx.hdr_format, .on = drawer.hdr_ready },
            .{ .set = &drawer.swapchain_pipelines, .format = drawer.swapchain_format, .on = drawer.swapchain_format != sdl.SDL_GPU_TEXTUREFORMAT_INVALID },
        };
        var old: [targets.len]pipeline.MaterialPipes = undefined;
        var done: usize = 0;
        errdefer for (targets[0..done], old[0..done]) |t, previous| {
            if (t.on) t.set.restoreMaterial(drawer.device, slot, previous);
        };
        for (targets, &old) |t, *previous| {
            if (t.on) previous.* = try t.set.stageMaterial(drawer.device, t.format, slot, desc);
            done += 1;
        }
        for (targets, old) |t, previous| {
            if (t.on) pipeline.Set.releaseMaterialPipes(drawer.device, previous);
        }
    }

    /// Registration errors are logged with the material's name; a test run downgrades them (the test runner fails on
    /// error-level logs, and a test of the refusal itself must pass).
    inline fn materialFailure(comptime fmt: []const u8, args: anytype) void {
        if (@import("builtin").is_test) hostlog.scoped(.default).warn(fmt, args) else hostlog.scoped(.default).err(fmt, args);
    }

    /// One 4-byte-aligned allocation holding every code blob of `desc` (SPIR-V wants word alignment) and a `Desc`
    /// whose slices point into it.
    fn copyMaterialDesc(a: std.mem.Allocator, desc: MaterialDesc) !struct { desc: MaterialDesc, bytes: []align(4) u8 } {
        const codes = [_]?materials.Code{ desc.fragment, desc.fragment_array, desc.fragment_straight, desc.fragment_straight_array, desc.fragment_masked_straight, desc.fragment_masked_straight_array, desc.fragment_glyph, desc.fragment_glyph_masked };
        var total: usize = desc.name.len;
        if (comptime materials.live) total += desc.source.len;
        for (codes) |code| if (code) |pair| for (pair) |blob| {
            total += std.mem.alignForward(usize, blob.len, 4);
        };
        total = std.mem.alignForward(usize, total, 4);
        const bytes = try a.alignedAlloc(u8, .@"4", total);
        var at: usize = 0;
        var out = desc;
        var copies: [codes.len]?materials.Code = undefined;
        for (codes, &copies) |code, *copy| {
            const pair = code orelse {
                copy.* = null;
                continue;
            };
            var made: materials.Code = undefined;
            for (pair, &made) |blob, *slot| {
                @memcpy(bytes[at..][0..blob.len], blob);
                slot.* = bytes[at..][0..blob.len];
                at += std.mem.alignForward(usize, blob.len, 4);
            }
            copy.* = made;
        }
        @memcpy(bytes[at..][0..desc.name.len], desc.name);
        out.name = bytes[at..][0..desc.name.len];
        at += desc.name.len;
        if (comptime materials.live) {
            @memcpy(bytes[at..][0..desc.source.len], desc.source);
            out.source = bytes[at..][0..desc.source.len];
        }
        out.fragment = copies[0].?;
        out.fragment_array = copies[1].?;
        out.fragment_straight = copies[2];
        out.fragment_straight_array = copies[3];
        out.fragment_masked_straight = copies[4];
        out.fragment_masked_straight_array = copies[5];
        out.fragment_glyph = copies[6];
        out.fragment_glyph_masked = copies[7];
        return .{ .desc = out, .bytes = bytes };
    }

    /// Builds one material shader's pipelines in the sets that exist (a headless drawer has none), or none at all
    /// when it fails: a registration is atomic.
    fn addMaterialPipelines(drawer: *Drawer, slot: usize, custom: ?MaterialDesc) !void {
        if (dev.Guard.composing()) return error.MaterialRegisteredWhileComposing;
        if (drawer.headless) return;
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        const desc = custom orelse pipeline.builtinMaterial();
        const particles = drawer.material_particles_ready;
        const glyphs = drawer.material_glyphs_ready;
        try drawer.pipelines.addMaterial(drawer.device, dev.rgba, slot, desc);
        errdefer drawer.pipelines.removeMaterial(drawer.device, slot);
        if (particles) try drawer.pipelines.addMaterialParticles(drawer.device, dev.rgba, slot, desc);
        if (glyphs) try drawer.pipelines.addMaterialGlyph(drawer.device, dev.rgba, slot, desc);
        if (drawer.hdr_ready) try drawer.hdr_pipelines.addMaterial(drawer.device, postfx.hdr_format, slot, desc);
        errdefer if (drawer.hdr_ready) drawer.hdr_pipelines.removeMaterial(drawer.device, slot);
        if (drawer.hdr_ready and particles) try drawer.hdr_pipelines.addMaterialParticles(drawer.device, postfx.hdr_format, slot, desc);
        if (drawer.hdr_ready and glyphs) try drawer.hdr_pipelines.addMaterialGlyph(drawer.device, postfx.hdr_format, slot, desc);
        if (drawer.swapchain_format != sdl.SDL_GPU_TEXTUREFORMAT_INVALID) {
            drawer.swapchain_pipelines.addMaterial(drawer.device, drawer.swapchain_format, slot, desc) catch |err| {
                drawer.swapchain_pipelines.removeMaterial(drawer.device, slot);
                return err;
            };
            if (particles) drawer.swapchain_pipelines.addMaterialParticles(drawer.device, drawer.swapchain_format, slot, desc) catch |err| {
                drawer.swapchain_pipelines.removeMaterial(drawer.device, slot);
                return err;
            };
            if (glyphs) drawer.swapchain_pipelines.addMaterialGlyph(drawer.device, drawer.swapchain_format, slot, desc) catch |err| {
                drawer.swapchain_pipelines.removeMaterial(drawer.device, slot);
                return err;
            };
        }
    }

    /// Builds the UI text material pipelines at the first frame boundary whose frame has a glyph with a material, in every
    /// pipeline set the drawer has; later sets and materials get them at creation. Never mid-frame: this runs at the top of
    /// `render`, `present` and `warm`, under `Boundary`. Until then a frame with UI materials looks through its commands
    /// for such a glyph. A game with material text calls `prepareTextMaterials` at a loading screen instead.
    fn ensureTextMaterials(drawer: *Drawer, frame: Frame) !void {
        if (drawer.headless or drawer.material_glyphs_ready or !frame.hasMaterialText()) return;
        try drawer.buildTextMaterials();
    }

    /// Builds the UI text material pipelines now, for every material registered so far and every later one, so a loading
    /// screen pays for them instead of the first frame that draws a text with a material. Frame boundary only: inside the
    /// compose window it fails with `error.TextMaterialsPreparedWhileComposing`. Idempotent; a no-op on a headless drawer. A
    /// game that never puts a material on a text never builds them.
    pub fn prepareTextMaterials(drawer: *Drawer) !void {
        if (dev.Guard.composing()) return error.TextMaterialsPreparedWhileComposing;
        if (drawer.headless or drawer.material_glyphs_ready) return;
        try drawer.buildTextMaterials();
    }

    fn buildTextMaterials(drawer: *Drawer) !void {
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        try drawer.pipelines.initMaterialGlyphs(drawer.device, dev.rgba, &drawer.materials);
        errdefer drawer.pipelines.releaseMaterialGlyphs(drawer.device);
        if (drawer.hdr_ready) try drawer.hdr_pipelines.initMaterialGlyphs(drawer.device, postfx.hdr_format, &drawer.materials);
        errdefer if (drawer.hdr_ready) drawer.hdr_pipelines.releaseMaterialGlyphs(drawer.device);
        if (drawer.swapchain_format != sdl.SDL_GPU_TEXTUREFORMAT_INVALID and drawer.swapchain_format != dev.rgba)
            try drawer.swapchain_pipelines.initMaterialGlyphs(drawer.device, drawer.swapchain_format, &drawer.materials);
        drawer.material_glyphs_ready = true;
    }

    /// Builds the particle-layer material pipelines (`ParticleLayer.material`) at the first frame boundary whose frame has a
    /// particle layer with a non-default material, in every pipeline set the drawer has; later sets and materials get them at
    /// creation. Never mid-frame: this runs at the top of `render`, `present` and `warm`, under `Boundary`. A game that draws
    /// materials on particle layers calls `prepareParticleMaterials` at a loading screen instead. It cannot fail the frame: if
    /// the GPU refuses the pipelines, the drawer logs once, stops retrying and draws particle layers with the default shader.
    fn ensureParticleMaterials(drawer: *Drawer, frame: Frame) void {
        if (drawer.headless or drawer.material_particles_ready or drawer.material_particles_failed or !frame.hasMaterialParticles()) return;
        drawer.buildParticleMaterials() catch |err| {
            drawer.material_particles_failed = true;
            materialFailure("particle-layer material pipelines could not be built ({s}); particle layers draw with the default shader", .{hostlog.errorText(err)});
        };
    }

    /// Builds the particle-layer material pipelines now, for every material registered so far and, from then on, every later one,
    /// so a loading screen pays for them instead of the first frame that draws a material on a particle layer. Frame boundary only:
    /// inside the compose window it fails with `error.ParticleMaterialsPreparedWhileComposing`. Idempotent; a no-op on a headless
    /// drawer. A game that never draws a material on a particle layer never builds them (no pipelines, no cost).
    pub fn prepareParticleMaterials(drawer: *Drawer) !void {
        if (dev.Guard.composing()) return error.ParticleMaterialsPreparedWhileComposing;
        if (drawer.headless or drawer.material_particles_ready) return;
        try drawer.buildParticleMaterials();
    }

    /// True while the lazy build of the particle-layer material pipelines is latched as failed: particle layers with a material
    /// draw with the default shader (`Stats.particle_material_fallbacks` counts them per frame). A game can check it at a
    /// loading screen, after a frame or `prepareParticleMaterials`, and call `retryParticleMaterials`.
    pub fn materialParticlesFailed(drawer: *const Drawer) bool {
        return drawer.material_particles_failed;
    }

    /// Clears the failed latch so the next frame boundary with a material particle layer tries the build again (once more,
    /// then it latches again if the GPU still refuses). No-op while nothing failed. `prepareParticleMaterials` retries at once
    /// and returns the error instead.
    pub fn retryParticleMaterials(drawer: *Drawer) void {
        drawer.material_particles_failed = false;
    }

    fn buildParticleMaterials(drawer: *Drawer) !void {
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        try drawer.pipelines.initMaterialParticles(drawer.device, dev.rgba, &drawer.materials);
        errdefer drawer.pipelines.releaseMaterialParticles(drawer.device);
        if (drawer.hdr_ready) try drawer.hdr_pipelines.initMaterialParticles(drawer.device, postfx.hdr_format, &drawer.materials);
        errdefer if (drawer.hdr_ready) drawer.hdr_pipelines.releaseMaterialParticles(drawer.device);
        if (drawer.swapchain_format != sdl.SDL_GPU_TEXTUREFORMAT_INVALID and drawer.swapchain_format != dev.rgba)
            try drawer.swapchain_pipelines.initMaterialParticles(drawer.device, drawer.swapchain_format, &drawer.materials);
        drawer.material_particles_ready = true;
        drawer.material_particles_failed = false;
    }

    /// Builds the soft-mask pipelines and the dummy array texture at the first frame boundary with a masked UI layer, in
    /// every pipeline set the drawer has; later sets (`pipelinesForFormat`) get them at creation. Never mid-frame: this
    /// runs at the top of `render`, `present` and `warm`, under `Boundary`. A game that uses masks calls `prepareMasks`
    /// at a loading screen instead, so the first masked frame does not compile pipelines.
    fn ensureMasks(drawer: *Drawer, frame: Frame) !void {
        if (drawer.headless or !frame.hasMasks()) return;
        if (!drawer.masks_ready) try drawer.buildMasks();
        if (!drawer.mask_particles_ready and frame.hasMaskedParticles()) try drawer.buildMaskParticles();
        if (!drawer.mask_materials_ready and frame.hasMaskedMaterials()) try drawer.buildMaskMaterials();
    }

    /// Builds the masked material pipelines now (and the soft-mask pipelines they need), for every material registered so far
    /// and every later one, so a loading screen pays for them instead of the first frame that draws a UI material under a mask.
    /// Frame boundary only: inside the compose window it fails with `error.MasksPreparedWhileComposing`. Idempotent; a no-op on
    /// a headless drawer. A game with masks but no material on a masked node never builds them.
    pub fn prepareMaskedMaterials(drawer: *Drawer) !void {
        if (dev.Guard.composing()) return error.MasksPreparedWhileComposing;
        if (drawer.headless) return;
        if (!drawer.masks_ready) try drawer.buildMasks();
        if (!drawer.mask_materials_ready) try drawer.buildMaskMaterials();
    }

    fn buildMaskMaterials(drawer: *Drawer) !void {
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        try drawer.pipelines.initMaskedMaterials(drawer.device, dev.rgba, &drawer.materials);
        errdefer drawer.pipelines.releaseMaskedMaterials(drawer.device);
        if (drawer.hdr_ready) try drawer.hdr_pipelines.initMaskedMaterials(drawer.device, postfx.hdr_format, &drawer.materials);
        errdefer if (drawer.hdr_ready) drawer.hdr_pipelines.releaseMaskedMaterials(drawer.device);
        if (drawer.swapchain_format != sdl.SDL_GPU_TEXTUREFORMAT_INVALID and drawer.swapchain_format != dev.rgba)
            try drawer.swapchain_pipelines.initMaskedMaterials(drawer.device, drawer.swapchain_format, &drawer.materials);
        drawer.mask_materials_ready = true;
    }

    /// Builds the soft-mask pipelines and the dummy array texture now, so a loading screen pays for them instead of the
    /// first masked frame. Call it at a frame boundary only (outside `Game.frame`): inside the compose window it fails with
    /// `error.MasksPreparedWhileComposing`. Idempotent; a no-op on a headless drawer. Without it the build happens
    /// lazily at the first frame boundary whose frame has a masked UI layer.
    pub fn prepareMasks(drawer: *Drawer) !void {
        if (dev.Guard.composing()) return error.MasksPreparedWhileComposing;
        if (drawer.headless) return;
        if (!drawer.masks_ready) try drawer.buildMasks();
        if (!drawer.mask_particles_ready) try drawer.buildMaskParticles();
    }

    fn buildMaskParticles(drawer: *Drawer) !void {
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        try drawer.pipelines.initMaskedParticles(drawer.device, dev.rgba);
        errdefer drawer.pipelines.releaseMaskedParticles(drawer.device);
        if (drawer.hdr_ready) try drawer.hdr_pipelines.initMaskedParticles(drawer.device, postfx.hdr_format);
        errdefer if (drawer.hdr_ready) drawer.hdr_pipelines.releaseMaskedParticles(drawer.device);
        if (drawer.swapchain_format != sdl.SDL_GPU_TEXTUREFORMAT_INVALID and drawer.swapchain_format != dev.rgba)
            try drawer.swapchain_pipelines.initMaskedParticles(drawer.device, drawer.swapchain_format);
        drawer.mask_particles_ready = true;
    }

    fn buildMasks(drawer: *Drawer) !void {
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        if (drawer.solid_array == null)
            drawer.solid_array = try drawer.loadRgbaArray(&.{.{ .pixels = &.{ 255, 255, 255, 255 }, .width = 1, .height = 1, .pitch = 4 }}, .{});
        errdefer if (drawer.solid_array) |texture| {
            drawer.releaseTexture(texture);
            drawer.solid_array = null;
        };
        try drawer.pipelines.initMasked(drawer.device, dev.rgba);
        errdefer drawer.pipelines.releaseMasked(drawer.device);
        if (drawer.hdr_ready) try drawer.hdr_pipelines.initMasked(drawer.device, postfx.hdr_format);
        errdefer if (drawer.hdr_ready) drawer.hdr_pipelines.releaseMasked(drawer.device);
        if (drawer.swapchain_format != sdl.SDL_GPU_TEXTUREFORMAT_INVALID and drawer.swapchain_format != dev.rgba)
            try drawer.swapchain_pipelines.initMasked(drawer.device, drawer.swapchain_format);
        drawer.masks_ready = true;
    }

    /// Builds the 3D pipelines when the frame has a `scene3d` layer (or a registered view exists) and they are not built
    /// yet: for the RGBA8 targets, the HDR world's RGBA16F once that is built (`buildHdr` covers the other order) and, when given, the
    /// swapchain format. Frame boundary only.
    fn ensureScene3d(drawer: *Drawer, frame: Frame, swapchain: ?sdl.SDL_GPUTextureFormat) !void {
        if (drawer.headless) return;
        if (!drawer.scene.ready and !frame.hasScene3d() and !drawer.hasViewLayer(frame)) return;
        const format = swapchain orelse sdl.SDL_GPU_TEXTUREFORMAT_INVALID;
        const wants_swapchain = format != sdl.SDL_GPU_TEXTUREFORMAT_INVALID and format != dev.rgba;
        if (drawer.scene.ready and (!wants_swapchain or drawer.scene.hasPipelines(format))) return;
        try drawer.buildScene3d(if (wants_swapchain) format else null);
    }

    fn buildScene3d(drawer: *Drawer, swapchain: ?sdl.SDL_GPUTextureFormat) !void {
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        try drawer.scene.build(drawer.device, dev.rgba);
        if (swapchain) |format| try drawer.scene.build(drawer.device, format);
        if (drawer.hdr_ready) try drawer.scene.build(drawer.device, postfx.hdr_format);
    }

    /// Builds the 3D pipelines now (the metal-rough PBR set and the billboard pair, for the RGBA8 targets and the
    /// swapchain format once known), so a loading screen pays for them instead of the first frame with a `scene3d`
    /// layer. Frame boundary only: inside the compose window it fails with `error.Scene3dPreparedWhileComposing`.
    /// Idempotent; a no-op on a headless drawer.
    pub fn prepare3d(drawer: *Drawer) !void {
        if (dev.Guard.composing()) return error.Scene3dPreparedWhileComposing;
        if (drawer.headless) return;
        const window = if (drawer.swapchain_format != sdl.SDL_GPU_TEXTUREFORMAT_INVALID) drawer.swapchain_format else drawer.device.window_format;
        try drawer.buildScene3d(if (window != sdl.SDL_GPU_TEXTUREFORMAT_INVALID) window else null);
    }

    /// Builds the pipelines of `Instance3d.outline` and `Instance3d.silhouette` now (the kinds `hint` names, for static meshes always), so the first
    /// frame that draws an outline creates nothing (docs/3d.md "Outline and see-through silhouette"). It calls `prepare3d` first; call it again
    /// after the swapchain format is known if the first call ran before the window's first frame. Frame boundary only
    /// (`error.Scene3dPreparedWhileComposing`); idempotent; a no-op on a headless drawer.
    pub fn prepareOutline(drawer: *Drawer, hint: OutlineHint3d) !void {
        if (dev.Guard.composing()) return error.Scene3dPreparedWhileComposing;
        if (drawer.headless) return;
        try drawer.prepare3d();
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        try drawer.scene.prepareFx(drawer.device, hint);
    }

    /// Builds what scenes with lights and shadows need, now: the lit pipelines (static meshes, and skinned and VAT geometry when
    /// `hint` says so), the shadow caster pipelines, and the shadow atlas sized for `hint.shadows`, so a loading screen pays for
    /// them and the first lit frame creates nothing (docs/3d.md "Lights and shadows"). It calls `prepare3d` first; call it
    /// again after the swapchain format is known if the first call ran before the window's first frame. Frame boundary only
    /// (`error.Scene3dPreparedWhileComposing`); idempotent; a no-op on a headless drawer.
    pub fn prepareLights(drawer: *Drawer, hint: LightsHint3d) !void {
        if (dev.Guard.composing()) return error.Scene3dPreparedWhileComposing;
        if (drawer.headless) return;
        try drawer.prepare3d();
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        var h = hint;
        h.formats |= s3.State.pipeBit(drawer.sceneTargetFormat());
        try drawer.scene.prepareLights(drawer.device, h);
    }

    /// Builds what scenes with `Scene3d.fog` need, now: the fog volumes for `hint.viewport` (physical pixels: `worldPixels`
    /// for a full-target scene) at `hint.quality`, the compute pipelines, the fog variants of the 3D pipelines and the
    /// lit chunk a fog scene uses (the shadow atlas at its least size and its sampler), so the first fogged frame creates
    /// nothing (docs/3d.md "Volumetric fog"). It calls `prepare3d` first; call it again after the swapchain format is known if the first call ran before the
    /// window's first frame, and call `prepareLights` for the lights and shadows of a fogged scene. Frame boundary only
    /// (`error.Scene3dPreparedWhileComposing`); idempotent; a no-op on a headless drawer and on a device that cannot run
    /// the fog (`fogInfo`).
    pub fn prepareFog(drawer: *Drawer, hint: FogHint3d) !void {
        if (dev.Guard.composing()) return error.Scene3dPreparedWhileComposing;
        if (drawer.headless) return;
        try drawer.prepare3d();
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        try drawer.scene.prepareFog(drawer.device, hint);
    }

    /// The size in physical pixels of the target a `scene3d` layer draws into on the post world pass (or the primary target),
    /// for a drawable of `width` x `height`: what `FogHint3d.viewport` takes for a scene that fills it. Pixel-art mode gives
    /// its low-res world size plus the overscan texel; a quality tier gives the drawable times its scale.
    pub fn worldPixels(drawer: *const Drawer, width: u32, height: u32) [2]u32 {
        if (!drawer.post.on()) return .{ width, height };
        return postfx.physicalSize(drawer.post.config, width, height);
    }

    /// The size in layer units a `scene3d` layer draws in on the post world pass, for a drawable of `width` x `height`: the drawable's, plus
    /// the overscan texel in pixel-art mode (`dof_effect.SceneView.target`).
    pub fn worldLayerPixels(drawer: *const Drawer, width: u32, height: u32) [2]u32 {
        if (!drawer.post.on()) return .{ width, height };
        return postfx.logicalSize(drawer.post.effective(), width, height);
    }

    /// The target a 3D scene's pass draws into: the world target with post on, else the drawable (the window's format before its first frame,
    /// RGBA8 without a window).
    fn sceneTargetFormat(drawer: *const Drawer) sdl.SDL_GPUTextureFormat {
        if (drawer.post.enabled) return drawer.postWorldFormat();
        if (drawer.swapchain_format != sdl.SDL_GPU_TEXTUREFORMAT_INVALID) return drawer.swapchain_format;
        return if (drawer.device.window_format != sdl.SDL_GPU_TEXTUREFORMAT_INVALID) drawer.device.window_format else dev.rgba;
    }

    /// Builds what a scene with `Scene3d.ao` needs, now: the occlusion textures for `hint.viewport`, the occlusion and blur
    /// pipelines, the occlusion variants of the pipelines of the shapes the hint names, the depth-only prepass pipelines and a
    /// readable depth texture, so the first frame with occlusion creates nothing (docs/3d.md "Ambient occlusion"). Call
    /// `prepareLights` and `prepareFog` for the lights and the fog of the same scene. Frame boundary only
    /// (`error.Scene3dPreparedWhileComposing`); idempotent; a no-op on a headless drawer and on a device that cannot run it
    /// (`aoInfo`).
    pub fn prepareAo(drawer: *Drawer, hint: AoHint3d) !void {
        if (dev.Guard.composing()) return error.Scene3dPreparedWhileComposing;
        if (drawer.headless) return;
        try drawer.prepare3d();
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        var h = hint;
        h.formats |= s3.State.pipeBit(drawer.sceneTargetFormat());
        try drawer.scene.prepareAo(drawer.device, h);
    }

    /// Builds what a scene with `Scene3d.dof` needs, now: the built-in blur effect's pipelines (the formats the drawer has: call it again after
    /// the swapchain format or the HDR pipelines exist) and the depth texture the scene keeps for it for a world target of `hint.viewport`
    /// (docs/3d.md "Depth of field"), plus the half-size targets of `hint.quality` (none for `.high`); the blur's second target is made with the
    /// post targets. Frame boundary only; idempotent; a no-op on a headless drawer.
    pub fn prepareDof(drawer: *Drawer, hint: DofHint3d) !void {
        if (dev.Guard.composing()) return error.Scene3dPreparedWhileComposing;
        if (drawer.headless) return;
        try drawer.prepare3d();
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        drawer.prepareHdr();
        try drawer.scene.prepareDof(drawer.device, hint);
        try drawer.ensureDofEffect();
        try drawer.builtin.dof.prepare(drawer.device, if (hint.viewport[0] == 0 or hint.viewport[1] == 0) .{ 1280, 720 } else hint.viewport, hint.quality);
        // The blur writes the chain's second world-format target: kept from now on, made now when the world target exists.
        drawer.post.fx_sticky = drawer.post.fx_sticky.merge(.{ .hdr = true });
        if (drawer.post.on()) try drawer.post.ensureFx(drawer.device);
    }

    /// Builds the occlusion map at `resolution` texels now (`Wet3d.occlusion`, an effect's `Needs.occlusion`), so the first frame with a map creates
    /// nothing (docs/3d.md "Occlusion map"). A scene with a map draws through the lit pipelines: call `prepareLights` for them. Frame boundary only
    /// (`error.Scene3dPreparedWhileComposing`); idempotent; a no-op on a headless drawer.
    pub fn prepareOcclusion(drawer: *Drawer, resolution: u32) !void {
        if (dev.Guard.composing()) return error.Scene3dPreparedWhileComposing;
        if (drawer.headless) return;
        try drawer.prepare3d();
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        try drawer.scene.prepareOcclusion(drawer.device, resolution);
    }

    /// Builds the depth texture a scene with `Scene3d.soft_particles` keeps, now, so the first frame with soft particles creates
    /// nothing. Frame boundary only; idempotent; a no-op on a headless drawer.
    pub fn prepareSoftParticles(drawer: *Drawer, hint: SoftHint3d) !void {
        if (dev.Guard.composing()) return error.Scene3dPreparedWhileComposing;
        if (drawer.headless) return;
        try drawer.prepare3d();
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        try drawer.scene.prepareSoft(drawer.device, hint);
    }

    /// Builds what an environment module's effect needs, now (`gk_env3d`'s `GroundFogEffect.prepare` calls it; docs/3d.md "Environment module hooks"):
    /// `prepare3d` first, then `ensure` of `owner` inside the frame-boundary marker (it creates the module's textures, buffers and pipelines for the
    /// target formats the renderer has built; call it again after the swapchain format is known if the first call ran before the window's first frame),
    /// then the readable depth texture for a world target of `viewport` physical pixels (0: none), which an effect that samples the scene's depth
    /// needs. Frame boundary only (`error.Scene3dPreparedWhileComposing`); a no-op on a headless drawer.
    pub fn prepareSceneEffect(drawer: *Drawer, owner: *anyopaque, ensure: hooks3d.EnsureFn, viewport: [2]u32) !void {
        if (dev.Guard.composing()) return error.Scene3dPreparedWhileComposing;
        if (drawer.headless) return;
        try drawer.prepare3d();
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        try drawer.scene.prepareEffect(drawer.device, owner, ensure, viewport);
    }

    // ---- the frame stage (docs/host.md "Frame transitions") ----------------------------------------------------------------------------

    /// The most frame effects `prepareFrameEffect` keeps at once.
    pub const frame_effect_capacity = frame_effect_slots;

    /// The format slot the frame stage draws in for a target of `format`: an RGBA8 target (an `Offscreen`, or an RGBA8 swapchain, which has no
    /// slot of its own) takes the RGBA8 slot, any other swapchain format the swapchain's.
    pub fn frameSlot(format: sdl.SDL_GPUTextureFormat) usize {
        return if (format == dev.rgba) hook.slot_rgba8 else hook.slot_swapchain;
    }

    /// The format slots a frame effect and the frame stage's copy are built for: RGBA8 (an `Offscreen`, or an RGBA8 swapchain) and the swapchain's.
    /// The frame stage is never drawn in the HDR slot, so toggling HDR changes nothing for it (it must not re-run any `ensure`).
    fn frameFormats(drawer: *const Drawer) [hook.slot_count]sdl.SDL_GPUTextureFormat {
        return .{ dev.rgba, drawer.swapchain_format, sdl.SDL_GPU_TEXTUREFORMAT_INVALID };
    }

    /// Builds what a frame effect draws with, now: `ensure` of the effect's owner inside the frame-boundary marker (its pipelines for the formats
    /// the drawer has built), the renderer's copy pipelines, the reserve for the frame's effect lists, and, with a drawable size in `hint`, the
    /// frame target (and its partner when `hint.chain` is 2 or more) and the effect's `resize` (R1: nothing is created while a frame records).
    /// The drawer remembers the owner (at most `frame_effect_capacity` at once, `error.FrameEffectRegistryFull` beyond) and calls `ensure` again
    /// at the next boundary (`present`, `warm`) when the swapchain's format changed, so a format change, or a first present after this call
    /// (the format is not known yet), is never met by a creation while a frame records. **The owner must call `releaseFrameEffect` before it is
    /// freed.** A frame target made here waits for its first use. An effect that was not prepared is skipped and counted
    /// (`Stats.frame_effects_skipped`), never created while a frame records. A passthrough effect is refused (`error.PassthroughOffWorld`): the
    /// frame stage has no picture to keep. Frame boundary only (`error.PostPreparedWhileComposing`); a no-op on a headless drawer. Does not
    /// need `enablePost`.
    pub fn prepareFrameEffect(drawer: *Drawer, effect: FrameEffect, hint: FrameHint) !void {
        if (dev.Guard.composing()) return error.PostPreparedWhileComposing;
        if (std.debug.runtime_safety) std.debug.assert(effect.vtable.tag == effect.tag);
        std.debug.assert(!drawer.ffx_refreshing); // not from an `ensure` the drawer is calling at a boundary
        if (effect.vtable.passthrough) return error.PassthroughOffWorld;
        if (drawer.headless) return;
        const formats = drawer.frameFormats();
        const known: ?*PreparedFrameEffect = for (drawer.ffx_prepared[0..drawer.ffx_prepared_count]) |*e| {
            if (e.owner == effect.owner) break e;
        } else null;
        if (known == null and drawer.ffx_prepared_count == frame_effect_capacity) return error.FrameEffectRegistryFull;
        const warm_added = try drawer.registerWarm(effect.owner, effect.vtable);
        errdefer if (warm_added) drawer.dropWarm(effect.owner, effect.vtable);
        const entry = known orelse blk: {
            drawer.ffx_prepared_count += 1;
            break :blk &drawer.ffx_prepared[drawer.ffx_prepared_count - 1];
        };
        // Remembered even when `ensure` fails: the next boundary retries only when a format changed.
        entry.* = .{ .owner = effect.owner, .ensure = effect.vtable.ensure, .formats = formats };
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        try effect.vtable.ensure(effect.owner, &.{ .device = drawer.device, .formats = formats });
        try drawer.ffx.ensureCopy(drawer.device, formats);
        try drawer.ffx_list.ensureTotalCapacity(drawer.allocator, fx_reserve);
        try drawer.ffx_order.ensureTotalCapacity(drawer.allocator, fx_reserve);
        try drawer.ffx_bytes.ensureTotalCapacity(drawer.allocator, fx_payload_reserve);
        if (hint.drawable[0] != 0 and hint.drawable[1] != 0) {
            const format: sdl.SDL_GPUTextureFormat = if (hint.offscreen or drawer.swapchain_format == sdl.SDL_GPU_TEXTUREFORMAT_INVALID) dev.rgba else drawer.swapchain_format;
            try drawer.ffx.ensure(drawer.device, hint.drawable[0], hint.drawable[1], format, hint.chain >= 2);
            if (effect.vtable.resize) |resize| try resize(effect.owner, &frameResizeParams(drawer.device, effect.settings, hint.drawable, format));
        }
    }

    /// The most effects with a `VTable.warm` that `preparePostEffect` and `prepareFrameEffect` keep for `warm` at once.
    pub const effect_registry_capacity = effect_registry_slots;

    /// Remembers an effect with a `VTable.warm` for `warm` (once per owner and vtable); true when the pair is new, so a prepare that fails
    /// after it can drop it again (`dropWarm`).
    fn registerWarm(drawer: *Drawer, owner: *anyopaque, vtable: *const hookpost.VTable) !bool {
        std.debug.assert(!drawer.effects_warming);
        if (vtable.warm == null) return false;
        for (drawer.warm_effects[0..drawer.warm_effect_count]) |e| {
            if (e.owner == owner and e.vtable == vtable) return false;
        }
        if (drawer.warm_effect_count == effect_registry_capacity) return error.EffectRegistryFull;
        drawer.warm_effects[drawer.warm_effect_count] = .{ .owner = owner, .vtable = vtable };
        drawer.warm_effect_count += 1;
        return true;
    }

    fn dropWarm(drawer: *Drawer, owner: *anyopaque, vtable: *const hookpost.VTable) void {
        for (drawer.warm_effects[0..drawer.warm_effect_count], 0..) |e, i| {
            if (e.owner != owner or e.vtable != vtable) continue;
            drawer.warm_effect_count -= 1;
            drawer.warm_effects[i] = drawer.warm_effects[drawer.warm_effect_count];
            return;
        }
    }

    /// Forgets every effect of `owner` that `preparePostEffect` or `prepareFrameEffect` registered for `warm`. **A game calls it before it frees
    /// a post effect it prepared** (the drawer keeps the pointer to call `VTable.warm`; `releaseFrameEffect` does it for a frame effect). Safe for
    /// an owner never prepared; `deinit` needs nothing. Also drops what the live shader reload remembers of the owner. Not from inside a `warm` hook.
    pub fn forgetEffect(drawer: *Drawer, owner: *anyopaque) void {
        std.debug.assert(!drawer.effects_warming);
        if (comptime materials.live) {
            for (drawer.live_listed.items, 0..) |one, i| if (one.owner == owner) {
                _ = drawer.live_listed.swapRemove(i);
                break;
            };
        }
        var i: usize = 0;
        while (i < drawer.warm_effect_count) {
            if (drawer.warm_effects[i].owner == owner) {
                drawer.warm_effect_count -= 1;
                drawer.warm_effects[i] = drawer.warm_effects[drawer.warm_effect_count];
            } else i += 1;
        }
    }

    /// Calls `VTable.warm` of every registered effect on a warm pass of format slot `slot`.
    fn warmEffects(drawer: *Drawer, pass: *sdl.SDL_GPURenderPass, format: sdl.SDL_GPUTextureFormat, slot: usize) hook.Error!void {
        std.debug.assert(!drawer.effects_warming);
        drawer.effects_warming = true;
        defer drawer.effects_warming = false;
        const params: hookpost.WarmParams = .{ .pass = pass, .format = format, .format_slot = slot, .sampler = drawer.samplers[0].? };
        for (drawer.warm_effects[0..drawer.warm_effect_count]) |e| try e.vtable.warm.?(e.owner, params);
    }

    /// Forgets a frame effect's owner (`prepareFrameEffect`): the drawer stops calling its `ensure` at frame boundaries and its `warm`
    /// (`forgetEffect` of the owner). Call it before the owner is freed (and before its `deinit`). Safe for an owner that was never prepared;
    /// not from inside an `ensure` the drawer calls at a boundary.
    pub fn releaseFrameEffect(drawer: *Drawer, owner: *anyopaque) void {
        std.debug.assert(!drawer.ffx_refreshing);
        drawer.forgetEffect(owner);
        for (drawer.ffx_prepared[0..drawer.ffx_prepared_count], 0..) |e, i| {
            if (e.owner != owner) continue;
            drawer.ffx_prepared_count -= 1;
            drawer.ffx_prepared[i] = drawer.ffx_prepared[drawer.ffx_prepared_count];
            return;
        }
    }

    /// At a frame boundary, after the swapchain's format is known: calls `ensure` again for the prepared frame effects (and the renderer's copy
    /// pipelines) built for another swapchain format (`frameFormats`: turning HDR on or off changes nothing here). A failure is logged once per owner and format set and never fails the frame: the effect is then
    /// skipped and counted (its `draw` finds no pipeline for the format).
    fn refreshFrameEffects(drawer: *Drawer) void {
        if (drawer.headless) return;
        if (drawer.ffx_prepared_count == 0 and !drawer.ffx.copy_ready) return;
        const formats = drawer.frameFormats();
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        drawer.ffx_refreshing = true;
        defer drawer.ffx_refreshing = false;
        if (drawer.ffx.copy_ready) drawer.ffx.ensureCopy(drawer.device, formats) catch |err| {
            hostlog.line(.warn, "GabKit frame stage copy not rebuilt for a new format: %s", .{hostlog.errorText(err).ptr});
        };
        for (drawer.ffx_prepared[0..drawer.ffx_prepared_count]) |*e| {
            if (std.mem.eql(sdl.SDL_GPUTextureFormat, &e.formats, &formats)) continue;
            e.formats = formats;
            e.ensure(e.owner, &.{ .device = drawer.device, .formats = formats }) catch |err| {
                if (!std.mem.eql(sdl.SDL_GPUTextureFormat, &e.failed, &formats)) {
                    e.failed = formats;
                    hostlog.line(.warn, "GabKit frame effect not rebuilt for a new format: %s", .{hostlog.errorText(err).ptr});
                }
            };
        }
    }

    /// The `ResizeParams` of the frame stage: the picture is the whole frame at the drawable's size in the target's format. There is no release
    /// call (a size of 0): a frame effect frees what it made in its own `deinit`.
    fn frameResizeParams(device: Device, settings: *const anyopaque, size: [2]u32, format: sdl.SDL_GPUTextureFormat) hookpost.ResizeParams {
        return .{
            .device = device,
            .stage = .frame,
            .settings = settings,
            .size = size,
            .format = format,
            .format_slot = frameSlot(format),
            .hdr = false,
            .pixel_art = false,
            .drawable = size,
        };
    }

    /// Makes the RGBA8 texture of snapshot `slot` (`0 ..< snapshot_slots`) at `size`, replacing the slot's old texture (its capture is lost). The
    /// game releases it (`releaseSnapshot`). A snapshot is offered to the frame effects only while its size is the drawable's: after a resize,
    /// prepare it again at the new size and capture again. `size` is the window's pixel size; with the Android surface scale the texture is
    /// made at the swapchain's size for it, so it matches the picture it captures. Frame boundary only (`error.PostPreparedWhileComposing`); a no-op on a headless drawer.
    pub fn prepareSnapshot(drawer: *Drawer, slot: usize, size: [2]u32) !void {
        if (dev.Guard.composing()) return error.PostPreparedWhileComposing;
        if (slot >= hookpost.snapshot_slots) return error.BadSnapshotSlot;
        _ = try rgbaBytes(size[0], size[1]);
        if (drawer.headless) {
            // Nothing to make: only whether the slot is prepared (so `captureFrame` answers as a GPU drawer does).
            drawer.ffx.snaps[slot] = .{ .width = size[0], .height = size[1] };
            return;
        }
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        try drawer.ffx.ensureCopy(drawer.device, drawer.frameFormats());
        const texture = drawer.snapshotSize(size);
        try drawer.ffx.makeSnapshot(drawer.device, slot, texture[0], texture[1]);
    }

    /// The texture size of a window snapshot of `size` window pixels: the size the frame plans for (`predictTexture`) while the surface
    /// scale is on, so a snapshot prepared in `.resized` or before the first present matches the frame that captures into it.
    fn snapshotSize(drawer: *const Drawer, size: [2]u32) [2]u32 {
        return snapshotTexture(size, .{ drawer.swapchain.width, drawer.swapchain.height }, drawer.swapchain_layout, drawer.swapchain_scale, host.surface.active(), host.surface.scale());
    }

    /// Queues a capture: at the end of the **next** frame, after its last layer and before its frame effects, the picture is copied into the
    /// snapshot (RGBA8, the drawable's size; effects of that frame and later ones see it). Allowed while composing (it only sets a flag). A slot
    /// that was never prepared is `error.SnapshotNotPrepared`; one released or made at another size by then drops the capture, counted in
    /// `Stats.frame_captures_skipped`. A frame that captures routes its layers through the frame target, and its output is byte for byte what it
    /// would have been. A headless drawer answers the same errors and captures nothing.
    pub fn captureFrame(drawer: *Drawer, slot: usize) !void {
        if (slot >= hookpost.snapshot_slots) return error.BadSnapshotSlot;
        if (drawer.headless) return if (drawer.ffx.snaps[slot].width == 0) error.SnapshotNotPrepared else {};
        if (drawer.ffx.snaps[slot].texture == null) return error.SnapshotNotPrepared;
        drawer.ffx.snaps[slot].pending = true;
    }

    /// Releases snapshot `slot`'s texture (idempotent). An effect that needs it is skipped from the next frame on. Allowed any time the GPU is
    /// not recording this frame's texture creation (a release, not a creation); a no-op on a headless drawer.
    pub fn releaseSnapshot(drawer: *Drawer, slot: usize) void {
        if (slot >= hookpost.snapshot_slots) return;
        if (drawer.headless) {
            drawer.ffx.snaps[slot] = .{};
            return;
        }
        drawer.ffx.releaseSnapshot(drawer.device, slot);
    }

    /// Offers the frame's effects, in `order` then list position, to their owners (`accept`, CPU only) and lists those that draw in `ffx_list`
    /// with their payloads. Clears the stage's counters. A failure leaves none of them.
    fn acceptFrameEffects(drawer: *Drawer, target: Target, list: []const FrameEffect) !void {
        drawer.ffx_list.clearRetainingCapacity();
        drawer.ffx_bytes.clearRetainingCapacity();
        drawer.ffx_drawn = 0;
        drawer.ffx_skipped = 0;
        drawer.ffx_captures = 0;
        drawer.ffx_captures_skipped = 0;
        drawer.ffx_passes = 0;
        if (list.len == 0) return;
        errdefer {
            drawer.ffx_list.clearRetainingCapacity();
            drawer.ffx_bytes.clearRetainingCapacity();
        }
        try drawer.ffx_order.resize(drawer.allocator, list.len);
        hook.sortedIndices(list, drawer.ffx_order.items);
        const drawable: [2]u32 = .{ target.physW(), target.physH() };
        const params: hookpost.AcceptParams = .{
            .stage = .frame,
            .size = drawable,
            .format = target.format,
            .format_slot = frameSlot(target.format),
            .hdr = false,
            .pixel_art = false,
            .drawable = drawable,
            .index = 0,
            .frame = drawer.frame_serial,
        };
        for (drawer.ffx_order.items) |k| {
            const e = list[k];
            if (std.debug.runtime_safety) std.debug.assert(e.vtable.tag == e.tag);
            // The frame stage has no picture to keep: a passthrough effect is refused, skipped and counted.
            if (e.vtable.passthrough) {
                drawer.ffx_skipped += 1;
                continue;
            }
            const at = drawer.ffx_bytes.items.len;
            var passes: u32 = 1;
            const draws = try e.vtable.accept(e.owner, e.settings, &params, .{ .list = &drawer.ffx_bytes, .a = drawer.allocator, .passes = &passes });
            if (!draws) {
                drawer.ffx_bytes.shrinkRetainingCapacity(at);
                continue;
            }
            try drawer.ffx_list.append(drawer.allocator, .{ .owner = e.owner, .vtable = e.vtable, .order = e.order, .settings = e.settings, .at = @intCast(at), .len = @intCast(drawer.ffx_bytes.items.len - at), .passes = passes });
        }
    }

    /// At the frame boundary, after `acceptFrameEffects`: decides whether this frame's layers go through the frame target (a frame effect was
    /// accepted, or a capture is queued and valid), makes its targets and the copy pipelines, calls the effects' `resize`, drops captures that
    /// cannot be taken, and releases the targets when no output kind uses the stage any more. Sets `ffx_use`.
    ///
    /// A drawable with no pixels has no stage: its effects are skipped and counted, its captures dropped and counted (a texture of no size
    /// cannot be made, and the frame would fail every time).
    ///
    /// Targets are tracked **per output kind** (a window's `present`, an `Offscreen`'s `render`) by the frame serial each last used the stage at:
    /// a frame that does not use the stage releases them unless the other kind used them on the frame before, so `present` with a wipe
    /// interleaved with `render(Offscreen)` without effects keeps them. A kind that stops rendering is no longer waited for after one frame of
    /// the drawer (any output): the first frame that does not use the stage, whichever kind, then releases the targets.
    fn ensureFrameStage(drawer: *Drawer, target: Target) !void {
        drawer.ffx_use = false;
        const kind: usize = @intFromBool(target.window != null);
        const sized = target.width != 0 and target.height != 0;
        var capturing = false;
        for (&drawer.ffx.snaps) |*snap| {
            if (!snap.pending) continue;
            if (!sized or snap.texture == null or snap.width != target.physW() or snap.height != target.physH()) {
                snap.pending = false;
                drawer.ffx_captures_skipped += 1;
            } else capturing = true;
        }
        if (!sized and drawer.ffx_list.items.len != 0) {
            drawer.ffx_skipped += @intCast(drawer.ffx_list.items.len);
            drawer.ffx_list.clearRetainingCapacity();
            drawer.ffx_bytes.clearRetainingCapacity();
        }
        const effects = drawer.ffx_list.items.len;
        if (effects == 0 and !capturing) {
            // This kind does not use the stage now; the targets go when the other kind has not used it on the frame before either (a stage never
            // used, only prepared, keeps its targets for the first frame that does).
            const st = &drawer.ffx;
            const was_used = st.last_used[0] != 0 or st.last_used[1] != 0;
            st.last_used[kind] = 0;
            const other = st.last_used[1 - kind];
            const other_idle = other == 0 or drawer.frame_serial -% other > 1;
            if (was_used and other_idle) {
                st.release(drawer.device);
                st.last_used = .{ 0, 0 };
            }
            return;
        }
        try drawer.ffx.ensureCopy(drawer.device, drawer.frameFormats());
        try drawer.ffx.ensure(drawer.device, target.physW(), target.physH(), target.format, effects >= 2);
        drawer.ffx.last_used[kind] = drawer.frame_serial;
        drawer.ffx_use = true;
        // The effects size what they own for this frame, at the boundary (never while recording); one whose `resize` fails is skipped and counted.
        for (drawer.ffx_list.items) |*ref| {
            const resize = ref.vtable.resize orelse continue;
            resize(ref.owner, &frameResizeParams(drawer.device, ref.settings, .{ target.physW(), target.physH() }, target.format)) catch |err| {
                ref.skip = true;
                if (!drawer.logged_ffx_resize) {
                    drawer.logged_ffx_resize = true;
                    hostlog.line(.warn, "GabKit frame effect skipped: its resize failed (%s)", .{hostlog.errorText(err).ptr});
                }
            };
        }
    }

    /// The frame stage's passes, after the last layer: the queued snapshot captures (a copy of the layers' picture), then the effects chained from
    /// the frame target to the drawable (the last one that draws writes `output`; the others alternate between the frame target and its partner;
    /// one that gives up leaves the chain as it was), then a copy to the drawable when nothing wrote it. Returns the passes recorded.
    fn encodeFrameStage(drawer: *Drawer, cmd: *sdl.SDL_GPUCommandBuffer, frame_slot: usize, output: Target) usize {
        const st = &drawer.ffx;
        const a = st.a.?;
        const out = output.texture.?;
        const format_slot = frameSlot(output.format);
        // The slot must name the pipelines of the output's own format: the renderer's copy and every prepared effect were built for it (an
        // RGBA8 swapchain has no swapchain slot, so a slot chosen by output kind instead of format would find nothing here).
        std.debug.assert(st.copy.built[format_slot] == output.format);
        if (std.debug.runtime_safety) for (drawer.ffx_list.items) |ref| {
            for (drawer.ffx_prepared[0..drawer.ffx_prepared_count]) |e| {
                if (e.owner == ref.owner) std.debug.assert(e.formats[format_slot] == output.format);
            }
        };
        // A window frame whose acquired size is not the size it was composed at (a resize the events had not reported) cannot chain: the effects
        // are skipped and counted, and the picture is copied as it is.
        const fits = output.physW() == st.width and output.physH() == st.height;
        const nearest = drawer.samplers[0].?;
        var passes: usize = 0;
        for (&st.snaps) |*snap| {
            if (!snap.pending) continue;
            snap.pending = false;
            if (fits and snap.texture != null and framefx.copyPass(cmd, &st.copy, hook.slot_rgba8, a, snap.texture.?, nearest)) {
                snap.ready = true;
                drawer.ffx_captures += 1;
                passes += 1;
            } else drawer.ffx_captures_skipped += 1;
        }
        var snapshots: [hookpost.snapshot_slots]?*sdl.SDL_GPUTexture = @splat(null);
        if (fits) for (st.snaps, 0..) |snap, i| {
            if (snap.ready and snap.texture != null and snap.width == st.width and snap.height == st.height) snapshots[i] = snap.texture;
        };
        var cur = a;
        const n = drawer.ffx_list.items.len;
        for (drawer.ffx_list.items, 0..) |ref, i| {
            if (!fits or ref.skip) {
                drawer.ffx_skipped += 1;
                continue;
            }
            const last = i + 1 == n;
            const target = if (last) out else if (cur == a) st.b orelse {
                drawer.ffx_skipped += 1;
                continue;
            } else a;
            var ctx: hookpost.Context = .{};
            const payload: []align(16) const u8 = @alignCast(drawer.ffx_bytes.items[ref.at..][0..ref.len]);
            const drew = ref.vtable.draw(ref.owner, payload, &.{
                .cmd = cmd,
                .frame_slot = frame_slot,
                .stage = .frame,
                .input = cur,
                .target = target,
                .format = output.format,
                .format_slot = format_slot,
                .size = .{ st.width, st.height },
                .linear = drawer.samplers[1].?,
                .nearest = nearest,
                .depth = null,
                .ctx = &ctx,
                .snapshots = snapshots,
            });
            if (!drew) {
                drawer.ffx_skipped += 1;
                continue;
            }
            drawer.ffx_drawn += 1;
            passes += @max(ctx.passes, 1);
            cur = target;
        }
        if (cur != out) {
            if (framefx.copyPass(cmd, &st.copy, format_slot, cur, out, nearest)) passes += 1;
        }
        drawer.ffx_passes = @intCast(passes);
        return passes;
    }

    /// The target formats a post effect's `ensure` builds for, by format slot (`hook.EnsureParams`): RGBA8, the swapchain's and the HDR world's
    /// (invalid: not built yet).
    fn postFormats(drawer: *const Drawer) [hook.slot_count]sdl.SDL_GPUTextureFormat {
        return .{
            dev.rgba,
            drawer.swapchain_format,
            if (drawer.hdr_ready) postfx.hdr_format else sdl.SDL_GPU_TEXTUREFORMAT_INVALID,
        };
    }

    /// Builds what a post effect draws with, now (docs/host.md "Post-processing hooks"): the HDR pipelines when the config asks for HDR,
    /// `ensure` of the effect's owner inside the frame-boundary marker (its pipelines for the formats the drawer has built: call it again
    /// after the swapchain format is known if the first call ran before the window's first frame), the reserve for the frame's effect lists,
    /// and the targets of the effect's stage for a drawable of `hint.drawable` (0: made when a frame first draws it, at its boundary).
    /// An effect that was not prepared is skipped and counted (`Stats.post_effects_skipped`), never created while a frame records.
    /// Frame boundary only (`error.PostPreparedWhileComposing`); needs `enablePost` (`error.PostNotEnabled`); a no-op on a headless drawer.
    pub fn preparePostEffect(drawer: *Drawer, effect: PostEffect, hint: PostHint) !void {
        if (dev.Guard.composing()) return error.PostPreparedWhileComposing;
        if (std.debug.runtime_safety) std.debug.assert(effect.vtable.tag == effect.tag);
        if (drawer.headless) return;
        if (!drawer.post.enabled) return error.PostNotEnabled;
        if (effect.vtable.passthrough and !effect.stage.onWorld()) return error.PassthroughOffWorld;
        if (effect.stage == .frame) return error.FrameStageEffect;
        const warm_added = try drawer.registerWarm(effect.owner, effect.vtable);
        errdefer if (warm_added) drawer.dropWarm(effect.owner, effect.vtable);
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        drawer.prepareHdr();
        try effect.vtable.ensure(effect.owner, &.{ .device = drawer.device, .formats = drawer.postFormats() });
        if (comptime materials.live) drawer.markPrepared(effect.owner);
        try drawer.fx_list.ensureTotalCapacity(drawer.allocator, fx_reserve);
        try drawer.fx_order.ensureTotalCapacity(drawer.allocator, fx_reserve);
        try drawer.fx_bytes.ensureTotalCapacity(drawer.allocator, fx_payload_reserve);
        try drawer.passes.ensureTotalCapacity(drawer.allocator, fx_pass_reserve);
        if (!effect.vtable.passthrough) drawer.post.fx_sticky = drawer.post.fx_sticky.merge(postfx.FxStages.of(effect.stage));
        if (hint.drawable[0] != 0 and hint.drawable[1] != 0 and drawer.post.on()) {
            try drawer.post.ensure(drawer.device, hint.drawable[0], hint.drawable[1]);
            try drawer.post.ensureFx(drawer.device);
            try drawer.sizeBuiltinBloom();
            if (effect.vtable.resize) |resize| try resize(effect.owner, &drawer.resizeParams(effect.stage, effect.settings));
        }
    }

    /// Live shader reload: remembers that `owner` was prepared at the current reload; only prepared effects are asked to `ensure` again
    /// when a frame lists them (`refreshEffects`), so an effect that was never prepared stays skipped.
    fn markPrepared(drawer: *Drawer, owner: *anyopaque) void {
        for (drawer.live_listed.items) |*one| if (one.owner == owner) {
            one.seen = builtin_shaders.reloads;
            return;
        };
        // Out of memory: the effect is not refreshed by a reload (it still draws its last pipelines).
        drawer.live_listed.append(drawer.allocator, .{ .owner = owner, .seen = builtin_shaders.reloads }) catch {};
    }

    /// The format slots a composite override is built for: RGBA8 (the look target, an RGBA8 render target) and the swapchain's. The composite is never
    /// drawn in the HDR slot, so toggling HDR changes nothing for it.
    fn compositeFormats(drawer: *const Drawer) [hook.slot_count]sdl.SDL_GPUTextureFormat {
        return .{ dev.rgba, drawer.swapchain_format, sdl.SDL_GPU_TEXTUREFORMAT_INVALID };
    }

    /// The most composite overrides `prepareComposite` keeps at once (a game has a handful: one per post bracket it replaces the composite of).
    pub const composite_capacity = composite_slots;

    /// Builds what a composite override draws with, now (docs/host.md "Replace the composite"): `ensure` of the override's owner inside the
    /// frame-boundary marker, for the RGBA8 slot (the look target, drawn into in pixel-art mode and when an `ldr` or `final` effect follows, and an
    /// RGBA8 primary target) and the swapchain's (the primary pass). The drawer remembers the owner (at most `composite_capacity` at once,
    /// `error.CompositeRegistryFull` beyond) and calls `ensure` again at the next boundary when the swapchain's format changed (`present`, `warm`),
    /// so a format change is never met by a creation while a frame records; call it once the swapchain's format is known or let that do it. Also
    /// makes the post targets for `hint.drawable`. An override that was not prepared (or whose `ensure` failed) is replaced by the renderer's own
    /// composite and counted (`Stats.composite_overrides_skipped`), never created while a frame records.
    /// **The owner must call `releaseComposite` before it is freed**: the drawer holds its pointer for those boundary calls. Preparing the same
    /// owner again (the same address, even of another module type) replaces what was remembered.
    /// Frame boundary only (`error.PostPreparedWhileComposing`); needs `enablePost` (`error.PostNotEnabled`); a headless drawer only registers the owner.
    pub fn prepareComposite(drawer: *Drawer, composite: Composite, hint: PostHint) !void {
        if (dev.Guard.composing()) return error.PostPreparedWhileComposing;
        if (std.debug.runtime_safety) std.debug.assert(composite.vtable.tag == composite.tag);
        std.debug.assert(!drawer.composites_refreshing); // not from an `ensure` the drawer is calling at a boundary
        if (!drawer.headless and !drawer.post.enabled) return error.PostNotEnabled;
        const formats = drawer.compositeFormats();
        const entry: *PreparedComposite = for (drawer.composite_prepared[0..drawer.composite_count]) |*e| {
            if (e.owner == composite.owner) break e;
        } else blk: {
            if (drawer.composite_count == composite_capacity) return error.CompositeRegistryFull;
            drawer.composite_count += 1;
            break :blk &drawer.composite_prepared[drawer.composite_count - 1];
        };
        // Remembered even when `ensure` fails: the next boundary retries only when a format changed.
        entry.* = .{ .owner = composite.owner, .ensure = composite.vtable.ensure, .formats = formats };
        // A headless drawer only registers the owner (so it offers the same overrides a GPU drawer would): there is nothing to build.
        if (drawer.headless) return;
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        try composite.vtable.ensure(composite.owner, &.{ .device = drawer.device, .formats = formats });
        if (hint.drawable[0] != 0 and hint.drawable[1] != 0 and drawer.post.on()) try drawer.post.ensure(drawer.device, hint.drawable[0], hint.drawable[1]);
    }

    /// Forgets a composite override's owner (`prepareComposite`): the drawer stops calling its `ensure` at frame boundaries. Call it before the
    /// owner is freed (and before its `deinit`, which releases its GPU objects but cannot reach the drawer). Safe for an owner that was never
    /// prepared, or already released. Any frame boundary, but never from inside an `ensure` the drawer calls at a boundary (`prepareComposite` neither);
    /// a frame that still lists a released override is not offered to it: the renderer's composite draws and the frame counts it skipped.
    pub fn releaseComposite(drawer: *Drawer, owner: *anyopaque) void {
        std.debug.assert(!drawer.composites_refreshing); // not from an `ensure` the drawer is calling at a boundary
        for (drawer.composite_prepared[0..drawer.composite_count], 0..) |e, i| {
            if (e.owner != owner) continue;
            drawer.composite_count -= 1;
            drawer.composite_prepared[i] = drawer.composite_prepared[drawer.composite_count];
            return;
        }
    }

    /// At a frame boundary, after the swapchain's format is known: calls `ensure` again for the prepared composite overrides built for another
    /// format. A failure is logged once per owner and format set and never fails the frame: the override then draws nothing, and its bracket gets
    /// the renderer's composite.
    fn refreshComposites(drawer: *Drawer) void {
        if (drawer.composite_count == 0) return;
        const formats = drawer.compositeFormats();
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        drawer.composites_refreshing = true;
        defer drawer.composites_refreshing = false;
        for (drawer.composite_prepared[0..drawer.composite_count]) |*e| {
            if (std.mem.eql(sdl.SDL_GPUTextureFormat, &e.formats, &formats)) continue;
            e.formats = formats;
            e.ensure(e.owner, &.{ .device = drawer.device, .formats = formats }) catch |err| {
                if (!std.mem.eql(sdl.SDL_GPUTextureFormat, &e.failed, &formats)) {
                    e.failed = formats;
                    hostlog.line(.warn, "GabKit composite override not rebuilt for a new format: %s", .{hostlog.errorText(err).ptr});
                }
            };
        }
    }

    /// The most format listeners `addFormatListener` keeps at once.
    pub const format_listener_capacity = format_listener_slots;

    /// The formats a format listener hears (`hook.FormatChange`, slot semantics there): RGBA8, the swapchain's, and RGBA16F while the world pass
    /// renders in it. All invalid on a headless drawer.
    fn listenFormats(drawer: *const Drawer) [hook.slot_count]sdl.SDL_GPUTextureFormat {
        if (drawer.headless) return @splat(sdl.SDL_GPU_TEXTUREFORMAT_INVALID);
        return .{
            dev.rgba,
            drawer.swapchain_format,
            if (drawer.hdr_ready and drawer.post.wantsHdr()) postfx.hdr_format else sdl.SDL_GPU_TEXTUREFORMAT_INVALID,
        };
    }

    /// Registers `listener` to hear when the format slots change (`hook.FormatChange`), so a module that builds pipelines per colour format (Effekseer:
    /// `efk.Manager.listenFormats`) builds them at the frame boundary instead of on the first frame that needs them. At most `format_listener_capacity`
    /// at once (`error.FormatListenerRegistryFull` beyond); adding the same owner (the same address) again replaces its entry.
    ///
    /// Optional and additive: nothing depends on a listener for correctness (a module's `ensure` polling `EnsureParams.formats` stays the source of
    /// truth). A boundary costs one comparison of the three formats (a presented frame has two boundaries: `present` and its post targets), whether
    /// there are listeners or not, and a call only when one of them changed.
    ///
    /// `notify` is called inside the frame-boundary marker (creation allowed), never while a frame records (and never from inside another `notify`):
    /// from `warm` and `present` after the scene3d pipelines are ready for the format, from `render`'s post-target step, and at once from `enablePost`
    /// and `setPostConfig` when they are called between frames. A change made while composing or while the frame records (a post config set from a
    /// draw callback) is heard at the next boundary. `enableLighting` changes no slot. A `notify` error is logged once per owner and format set and never
    /// fails a frame; the listener's last-heard formats stay as they were, so the next change reports the failed slots again (nothing retries without a
    /// change).
    ///
    /// Adding notifies once at once with the current formats (`previous` all invalid, `changed` every built slot), so a module that registers late is
    /// warmed. A headless drawer has no formats: the listener is registered and never notified.
    /// Frame boundary only: `error.FormatListenerWhileComposing` while composing or recording, and `error.FormatListenerWhileNotifying` from a `notify`
    /// (add is refused there, not queued). **The owner must call `removeFormatListener` before it is freed.**
    pub fn addFormatListener(drawer: *Drawer, listener: hook.FormatListener) !void {
        if (dev.Guard.composing() or dev.Guard.frame_recording) return error.FormatListenerWhileComposing;
        if (drawer.format_notifying) return error.FormatListenerWhileNotifying;
        const first = drawer.format_listener_count == 0;
        const entry: *FormatListening = for (drawer.format_listeners[0..drawer.format_listener_count]) |*e| {
            if (e.owner == listener.owner) break e;
        } else blk: {
            if (drawer.format_listener_count == format_listener_slots) return error.FormatListenerRegistryFull;
            drawer.format_listener_count += 1;
            break :blk &drawer.format_listeners[drawer.format_listener_count - 1];
        };
        const none: [hook.slot_count]sdl.SDL_GPUTextureFormat = @splat(sdl.SDL_GPU_TEXTUREFORMAT_INVALID);
        entry.* = .{ .owner = listener.owner, .notify = listener.notify, .seen = none };
        const now = drawer.listenFormats();
        // The only listener has nobody to starve: the boundaries compare against what it just heard, so a failed first call is not retried by the
        // next boundary without a change.
        if (first) drawer.format_seen = now;
        drawer.notifyListener(entry, now);
        drawer.compactFormatListeners();
    }

    /// Forgets a format listener: no more calls. Idempotent (a listener never added, or already removed, is fine). Call it before the owner is
    /// freed. Allowed from inside a `notify` (its own or another listener's): the entry is marked and not called again, and dropped when the round ends.
    pub fn removeFormatListener(drawer: *Drawer, owner: *anyopaque) void {
        for (drawer.format_listeners[0..drawer.format_listener_count], 0..) |*e, i| {
            if (e.owner != owner or e.dead) continue;
            if (drawer.format_notifying) {
                e.dead = true;
                return;
            }
            drawer.format_listener_count -= 1;
            drawer.format_listeners[i] = drawer.format_listeners[drawer.format_listener_count];
            return;
        }
    }

    /// Drops the entries marked dead (outside any notification round), keeping the order of the rest.
    fn compactFormatListeners(drawer: *Drawer) void {
        if (drawer.format_notifying) return;
        var live: usize = 0;
        for (0..drawer.format_listener_count) |i| {
            if (drawer.format_listeners[i].dead) continue;
            drawer.format_listeners[live] = drawer.format_listeners[i];
            live += 1;
        }
        drawer.format_listener_count = live;
    }

    /// Tells one listener whose last-heard formats differ from `now` (inside `Boundary`). A failed `notify` is logged once per format set and leaves
    /// `seen` as it was.
    fn notifyListener(drawer: *Drawer, e: *FormatListening, now: [hook.slot_count]sdl.SDL_GPUTextureFormat) void {
        if (e.dead) return;
        const mask = hook.changedMask(e.seen, now);
        if (mask == 0) return;
        const previous = e.seen;
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        const was = drawer.format_notifying;
        drawer.format_notifying = true;
        defer drawer.format_notifying = was;
        e.notify(e.owner, &.{ .device = drawer.device, .formats = now, .previous = previous, .changed = mask }) catch |err| {
            if (!std.mem.eql(sdl.SDL_GPUTextureFormat, &e.failed, &now)) {
                e.failed = now;
                hostlog.line(.warn, "GabKit format listener failed for a new format: %s", .{hostlog.errorText(err).ptr});
            }
            return;
        };
        e.seen = now;
    }

    /// At a frame boundary, after the formats could have changed: tells the listeners whose last-heard formats differ. One comparison when nothing
    /// changed. Not while the frame records or from inside a `notify` (the next boundary hears it then).
    fn notifyFormats(drawer: *Drawer) void {
        const now = drawer.listenFormats();
        if (std.mem.eql(sdl.SDL_GPUTextureFormat, &now, &drawer.format_seen)) return;
        if (drawer.format_notifying or dev.Guard.frame_recording) return;
        drawer.format_seen = now;
        // By index against the count, which no `notify` changes (add is refused, remove marks).
        var i: usize = 0;
        while (i < drawer.format_listener_count) : (i += 1) drawer.notifyListener(&drawer.format_listeners[i], now);
        drawer.compactFormatListeners();
    }

    /// The depth texture of the frame's scene with `Scene3d.soft_particles`, which the effects layers after its pass sample; null
    /// when the frame has none, and for a layer drawn before that pass (its fade is then off).
    pub fn softDepth(drawer: *const Drawer) ?*sdl.SDL_GPUTexture {
        return drawer.scene.softDepth();
    }

    /// The occlusion's state (`unsupported` once the device or its resources cannot run it), the size of its textures and their
    /// total bytes (0 until created).
    pub fn aoInfo(drawer: *const Drawer) s3.State.AoInfo {
        return drawer.scene.aoInfo();
    }

    /// The fog's state (`unsupported` once the device or its pipelines cannot run it), the grid of its volumes and their
    /// total bytes (0 until created).
    pub fn fogInfo(drawer: *const Drawer) s3.State.FogInfo {
        return drawer.scene.fogInfo();
    }

    /// Parses a GKMS mesh (docs/formats/mesh.md) and uploads its buffers. Frame boundary only
    /// (`error.MeshLoadedWhileComposing`): no allocation or GPU work happens per frame afterwards. `resolver` maps a
    /// material's image path to a texture the game loaded; no resolver, an unknown path or a failed texture falls back to
    /// the slot's default (white, no normal map).
    pub fn loadMesh(drawer: *Drawer, bytes: []const u8, resolver: ?s3.TextureResolver) !MeshId {
        if (dev.Guard.composing()) return error.MeshLoadedWhileComposing;
        if (drawer.headless) return drawer.scene.loadMesh(drawer.device, bytes, resolver);
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        return drawer.scene.loadMesh(drawer.device, bytes, resolver);
    }

    /// Releases a mesh's GPU buffers; frames already submitted finish with them. The id is dead afterwards.
    pub fn unloadMesh(drawer: *Drawer, id: MeshId) void {
        drawer.scene.unloadMesh(id);
    }

    /// Parses a GKVT vertex-animation texture (docs/formats/vat.md) baked for the model `mesh` and uploads its atlas.
    /// Frame boundary only (`error.VatLoadedWhileComposing`). `error.VatMismatch` when the blob was baked for another
    /// mesh file. A `Scene3d.vat_instances` entry then draws the crowd from it.
    pub fn loadVat(drawer: *Drawer, mesh: MeshId, bytes: []const u8) !VatId {
        if (dev.Guard.composing()) return error.VatLoadedWhileComposing;
        if (drawer.headless) return drawer.scene.loadVat(drawer.device, mesh, bytes);
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        return drawer.scene.loadVat(drawer.device, mesh, bytes);
    }

    /// Releases a VAT's texture once frames in flight are done. The id is dead afterwards.
    pub fn unloadVat(drawer: *Drawer, id: VatId) void {
        drawer.scene.unloadVat(id);
    }

    /// The clips of a loaded VAT (0 for a dead id), for a game that chooses a clip by index.
    pub fn vatClipCount(drawer: *const Drawer, id: VatId) u32 {
        return drawer.scene.vatClipCount(id);
    }

    /// Sets the metres a skinned model's culling bound grows beyond the box its joints' bind matrices place (default a quarter
    /// of the longest edge of that box); an animation that reaches farther than that needs a larger margin, or `Instance3d.skin_margin`.
    pub fn setSkinMargin(drawer: *Drawer, id: MeshId, metres: f32) void {
        drawer.scene.setSkinMargin(id, metres);
    }

    /// Sets how much of the rain's darkening a model takes (0 to 1; the default 1): a metal or sealed surface takes less. It sets every
    /// primitive of the model and only matters in a scene with `Scene3d.wet` (docs/3d.md "Wet surfaces and the occlusion map").
    pub fn setMeshPorosity(drawer: *Drawer, id: MeshId, porosity: f32) void {
        drawer.scene.setPorosity(id, porosity);
    }

    /// Registers (or with null removes) the scene that UI 3D view `id` (`draw.Command.view3d`, the node property
    /// `view3d`) shows. The callback runs once per frame while the frame is prepared. At most `s3.max_views` registered.
    pub fn setView3d(drawer: *Drawer, id: u16, view: ?View3d) !void {
        try drawer.scene.setView(id, view);
    }

    /// 3D work of the last prepared frame: instances seen and culled, draws, billboards.
    pub fn scene3dStats(drawer: *const Drawer) Scene3dStats {
        return drawer.scene.stats;
    }

    fn pipelinesForFormat(drawer: *Drawer, format: sdl.SDL_GPUTextureFormat) !pipeline.Set {
        if (format == dev.rgba or format == sdl.SDL_GPU_TEXTUREFORMAT_INVALID) return drawer.pipelines;
        if (format != drawer.swapchain_format) {
            var next = try pipeline.Set.init(drawer.device, format, &drawer.materials);
            errdefer next.deinit(drawer.device);
            if (drawer.sharp_ready) try next.initSharp(drawer.device, format);
            if (drawer.shapes_ready) try next.initShape(drawer.device, format);
            if (drawer.post.enabled or drawer.light.enabled) try next.initPost(drawer.device, format);
            if (drawer.light.enabled) try next.initLightApply(drawer.device, format);
            if (drawer.masks_ready) try next.initMasked(drawer.device, format);
            if (drawer.mask_materials_ready) try next.initMaskedMaterials(drawer.device, format, &drawer.materials);
            if (drawer.mask_particles_ready) try next.initMaskedParticles(drawer.device, format);
            if (drawer.material_particles_ready) try next.initMaterialParticles(drawer.device, format, &drawer.materials);
            if (drawer.material_glyphs_ready) try next.initMaterialGlyphs(drawer.device, format, &drawer.materials);
            if (drawer.scene.ready) try drawer.scene.build(drawer.device, format);
            drawer.swapchain_pipelines.deinit(drawer.device);
            drawer.swapchain_pipelines = next;
            drawer.swapchain_format = format;
        }
        return drawer.swapchain_pipelines;
    }

    fn drawableSize(drawer: *Drawer, window: *sdl.SDL_Window) !DrawableSize.Pixels {
        const id = sdl.SDL_GetWindowID(window);
        if (id == 0) return error.WindowMetrics;
        const previous = drawer.drawable;
        const matching = if (previous) |cache| cache.window_id == id else false;
        // Public watches miss disabled events and events discarded by a global SDL filter.
        if (matching and sdl.SDL_EventEnabled(sdl.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED) and !sdl.SDL_GetEventFilter(null, null))
            return @bitCast(previous.?.pixels.load(.monotonic));
        var w: c_int = 0;
        var h: c_int = 0;
        if (!sdl.SDL_GetWindowSizeInPixels(window, &w, &h)) return error.WindowMetrics;
        const pixels = DrawableSize.read(w, h);
        if (matching) {
            previous.?.pixels.store(@bitCast(pixels), .monotonic);
            return pixels;
        }
        // Drawer can move after init. SDL's event userdata needs a stable address.
        const cache = try drawer.allocator.create(DrawableSize);
        errdefer drawer.allocator.destroy(cache);
        cache.* = .{ .window_id = id, .pixels = .init(@bitCast(pixels)) };
        if (!sdl.SDL_AddEventWatch(DrawableSize.update, cache)) return error.WindowMetrics;
        if (previous) |old| drawer.releaseDrawable(old);
        drawer.drawable = cache;
        return pixels;
    }

    fn releaseDrawable(drawer: *Drawer, cache: *DrawableSize) void {
        sdl.SDL_RemoveEventWatch(DrawableSize.update, cache);
        drawer.allocator.destroy(cache);
    }

    fn prepareFrame(drawer: *Drawer, target: Target, frame: Frame) !void {
        var legacy: [3]Layer = undefined;
        const layers = try frame.orderedLayers(&legacy);
        const head = if (layers[0] == .ui and layers[0].ui.revision != null and !layers[0].ui.hasParticles() and !layers[0].ui.hasMaterials() and !drawer.hasViewCommands(layers[0].ui)) layers[0].ui else null;
        const suffix = if (head != null) layers[1..] else layers;
        try drawer.ensureAtlasTextures();
        if (drawer.prefix) |prefix| {
            // A patch that fails partway has rewritten some cached vertices: never reuse that prefix.
            errdefer drawer.prefix = null;
            if (head == null or !prefix.matchesStorage(head.?, target, drawer.options)) {
                drawer.prefix = null;
            } else if (prefix.layer.revision == head.?.revision) {
                const bindings_changed = prefix.binding_fingerprint != bindingFingerprint(head.?);
                if (check_revision and (bindings_changed or prefix.fingerprint != uiFingerprint(head.?.commands)))
                    @panic("UiLayer contents changed without advancing revision");
                if (bindings_changed) drawer.prefix = null;
            } else if (head.?.revision.? != prefix.layer.revision.? +% 1 or !try drawer.patchPrefix(head.?)) {
                drawer.prefix = null;
            }
        }
        const head_quads = if (drawer.prefix) |prefix|
            prefix.quad_capacity
        else if (head) |display|
            try uiQuadCapacity(display)
        else
            0;
        try drawer.grow(suffix, head_quads);
        drawer.paint_entries.clearRetainingCapacity();
        drawer.frame_masks.clearRetainingCapacity();
        try drawer.paint_entries.append(drawer.allocator, .{});
        try drawer.prepare(suffix, target, frame.clear, head, head_quads);
    }

    fn stageVertices(drawer: *Drawer, slot: *Slot, ranges: []const VertexRange) !usize {
        const device = drawer.device;
        var vertex_bytes: usize = 0;
        if (ranges.len != 0) {
            const raw = sdl.SDL_MapGPUTransferBuffer(device.handle, slot.staging, false) orelse return error.TransferMap;
            const memory: [*]u8 = @ptrCast(raw);
            for (ranges) |range| {
                const offset = range.begin * @sizeOf(batch.Vertex);
                const bytes = range.bytes(drawer.batch.vertices);
                @memcpy(memory[offset..][0..bytes.len], bytes);
                vertex_bytes += bytes.len;
            }
            sdl.SDL_UnmapGPUTransferBuffer(device.handle, slot.staging);
        }

        return vertex_bytes;
    }

    /// Binds each scene pass's depth texture (created or resized now, never while the command buffer records) and stages
    /// the frame's instance records and billboard vertices.
    fn stageScenes(drawer: *Drawer, output: Target, slot: *const Slot) !void {
        if (drawer.scene.scenes.items.len == 0) return;
        for (drawer.passes.items) |pass| {
            const index = pass.scene orelse continue;
            const target = drawer.passTarget(pass, output);
            try drawer.scene.bindDepth(drawer.device, index, target.physW(), target.physH(), target.format);
        }
        try drawer.scene.stage(drawer.device, drawer.slotIndex(slot));
    }

    fn slotIndex(drawer: *const Drawer, slot: *const Slot) usize {
        return @divExact(@intFromPtr(slot) - @intFromPtr(&drawer.slots[0]), @sizeOf(Slot));
    }

    /// The target a pass draws into (`output` is the primary target as acquired).
    fn passTarget(drawer: *const Drawer, pass: RenderPass, output: Target) Target {
        return if (pass.offscreen) |t|
            .{ .texture = t.texture, .width = t.width, .height = t.height }
        else if (pass.post == .world)
            drawer.worldTarget()
        else if (pass.post == .light)
            drawer.lightTarget()
        else
            output;
    }

    /// Stage this frame's sprite layers back to back unless the slot already holds exactly them.
    /// Returns the bytes to copy.
    fn stageInstances(drawer: *Drawer, slot: *Slot) !usize {
        const draws = drawer.sprite_draws.items;
        if (draws.len == 0) return 0;
        const device = drawer.device;
        if (try slot.instances.reserve(device, drawer.instance_count, @sizeOf(SpriteInstance))) slot.resident_len = 0;
        // Leading layers the slot still holds keep their bytes: their bases depend only on earlier layers.
        var keep: usize = 0;
        while (keep < @min(draws.len, slot.resident_len)) : (keep += 1) {
            const d = draws[keep];
            const r = slot.resident[keep];
            const revision = d.layer.revision orelse break;
            if (revision != r.revision or d.layer.instances.ptr != r.instances.ptr or d.layer.instances.len != r.instances.len) break;
            if (check_revision and r.fingerprint != instanceFingerprint(d.layer.instances))
                @panic("SpriteLayer instances changed without advancing revision");
        }
        // The rest is resident again only after the copy is submitted.
        slot.resident_len = keep;
        if (keep == draws.len) return 0;
        for (draws[keep..]) |d| try slot.instances.stage(device, d.base * @sizeOf(SpriteInstance), std.mem.sliceAsBytes(d.layer.instances));
        return (@as(usize, drawer.instance_count) - draws[keep].base) * @sizeOf(SpriteInstance);
    }

    /// Stage every particle layer back to back. Particles have no residency, so it is the whole buffer each frame.
    /// Returns the bytes to copy.
    fn stageParticles(drawer: *Drawer, slot: *Slot) !usize {
        const draws = drawer.particle_draws.items;
        if (draws.len == 0) return 0;
        _ = try slot.particles.reserve(drawer.device, drawer.particle_count, @sizeOf(ParticleInstance));
        for (draws) |d| try slot.particles.stage(drawer.device, d.base * @sizeOf(ParticleInstance), std.mem.sliceAsBytes(d.layer.instances));
        return @as(usize, drawer.particle_count) * @sizeOf(ParticleInstance);
    }

    /// Extend the slot's resident prefix through the leading layers that carry a revision.
    fn markResident(drawer: *const Drawer, slot: *Slot) void {
        const draws = drawer.sprite_draws.items;
        var i = slot.resident_len;
        while (i < @min(draws.len, max_resident)) : (i += 1) {
            const d = draws[i];
            slot.resident[i] = .{
                .revision = d.layer.revision orelse break,
                .instances = d.layer.instances,
                .fingerprint = if (check_revision) instanceFingerprint(d.layer.instances) else {},
            };
        }
        slot.resident_len = i;
    }

    /// What `prepareCpu` leaves for the GPU half of a frame.
    const CpuFrame = struct {
        /// The paint table as bytes; empty when the frame has only the identity entry.
        paints: []const u8,
        visible_prefix: usize,
    };

    /// The CPU half of a frame, shared by the GPU path and `HeadlessDrawer`: batch geometry (reusing the UI prefix
    /// when the layer allows), advance the paint revision, resolve clips and the visible prefix. Callers roll back
    /// the atlas and prefix on error.
    fn prepareCpu(drawer: *Drawer, target: Target, frame: Frame) !CpuFrame {
        try drawer.prepareFrame(target, frame);
        try drawer.acceptFrameEffects(target, frame.frame_effects);
        const paints: []const u8 = if (drawer.paint_entries.items.len == 1) &.{} else blk: {
            const bytes = std.mem.sliceAsBytes(drawer.paint_entries.items);
            if (!std.mem.eql(u8, bytes, drawer.last_paint.items)) {
                try drawer.last_paint.resize(drawer.allocator, bytes.len);
                @memcpy(drawer.last_paint.items, bytes);
                drawer.paint_revision +%= 1;
            }
            break :blk bytes;
        };
        drawer.batch.resolveClips(drawer.paint_entries.items);
        return .{ .paints = paints, .visible_prefix = drawer.visiblePrefix() };
    }

    /// The frame is submitted: its atlas pages are committed and its glyph uploads are consumed.
    fn commitCpu(drawer: *Drawer) void {
        for (&drawer.arrays) |*array| array.committed = array.count;
        drawer.queued.clearRetainingCapacity();
        drawer.upload_pixels.clearRetainingCapacity();
    }

    fn quadCount(drawer: *const Drawer) usize {
        return drawer.batch.used / 4 + drawer.instance_count + drawer.particle_count;
    }

    /// The draw calls `encodeFrame` issues for the prepared runs, without encoding them. An external layer reports
    /// its own count when it draws, so it counts none here.
    fn countDraws(drawer: *const Drawer, visible_prefix: usize) usize {
        var draws: usize = drawer.scene.stats.draws;
        for (drawer.passes.items) |pass| {
            // A resolve pass is one draw and has no runs; an effect has one per pass it declared (the bloom's levels).
            if (pass.post.isChain()) {
                draws += switch (pass.post) {
                    .fx => |k| drawer.fx_list.items[k].passes,
                    else => 1,
                };
                continue;
            }
            const runs = drawer.batch.runs[pass.first_run..pass.end_run];
            const prefix = if (pass.first_run == 0 and pass.isMain()) visible_prefix else 0;
            if (prefix != 0) for (drawer.visible_runs.items) |run| {
                if (!run.external) draws += 1;
            };
            for (runs[prefix..]) |run| {
                if (!run.external and drawer.visibleClip(run) != null) draws += 1;
            }
        }
        return draws;
    }

    /// Draws (the ones `countDraws` counts) whose material differs from the previous draw's, over the whole frame.
    fn countMaterialSwitches(drawer: *const Drawer, visible_prefix: usize) usize {
        if (drawer.frame_materials.items.len == 1) return 0;
        var switches: usize = 0;
        var previous: u16 = 0;
        for (drawer.passes.items) |pass| {
            const runs = drawer.batch.runs[pass.first_run..pass.end_run];
            const prefix = if (pass.first_run == 0 and pass.isMain()) visible_prefix else 0;
            // The retained UI prefix is all default material.
            for (runs[prefix..]) |run| {
                if (run.external or drawer.visibleClip(run) == null) continue;
                if (run.material != previous) switches += 1;
                previous = run.material;
            }
        }
        return switches;
    }

    /// A digest of the frame the CPU half last prepared: every vertex (positions quantized to 1/64 px, the rest to
    /// 1/1024), each run's texture (by order of first use, never the handle), clip, count and flags, and every sprite
    /// and particle instance. Quantizing hides last-bit float noise but cannot make it architecture independent: a
    /// value within an ulp of a rounding step can still flip, and rotated sprites take their vertices through the
    /// platform's `@sin`/`@cos` (batch.zig), which differ between libms. It is exact for one toolchain and target,
    /// which is what a golden needs; the caller must feed it bit-exact inputs. Valid after `render`, `present` or `HeadlessDrawer.prepare` and before the
    /// next frame, and the same on all three: it is how a headless check proves it matches the real path.
    pub fn frameDigest(drawer: *const Drawer) u64 {
        var digest: Digest = .{};
        const b = &drawer.batch;
        digest.add(b.used);
        digest.add(b.run_count);
        digest.add(drawer.instance_count);
        digest.add(drawer.particle_count);
        digest.add(drawer.paint_entries.items.len);
        for (b.vertices[0..b.used]) |vertex| {
            digest.value(vertex.xy, 64);
            digest.value(vertex.uv, 1024);
            digest.value(vertex.tint, 1);
            digest.value(vertex.glyph, 1024);
        }
        var textures: TextureOrdinals = .{};
        for (b.runs[0..b.run_count]) |run| {
            digest.add(if (run.external) 0 else textures.of(run.texture));
            digest.value(.{ run.array, run.sample, run.sprite_pipeline, run.straight_only, run.paint_slot }, 1);
            digest.value(.{ run.first, run.base_vertex, run.count, run.instanced, run.external, run.particles }, 1);
            // Only a repeating run adds to the digest, so every frame without a tile keeps its golden.
            if (run.wrap) digest.add(0x77726170);
            // Lighting adds to the digest only for the runs it owns, so every other frame keeps its golden.
            if (run.light or run.light_apply) digest.value(.{ run.light, run.light_apply }, 1);
            // Only a shape run adds to the digest, so every frame without shapes keeps its golden.
            if (run.shape) digest.add(0x73686170);
            // Only a non-default material adds to the digest, so every frame without one keeps its golden.
            if (run.material != 0) digest.material(&textures, drawer.frame_materials.items[run.material]);
            // Only a masked run adds to the digest, so every frame without a mask keeps its golden.
            if (run.mask[0] != 0) for (run.mask) |ref| {
                digest.add(ref);
                if (ref == 0) continue;
                const resolved = drawer.frame_masks.items[ref - 1];
                digest.add(if (resolved.texture) |t| textures.of(t) else 0);
                digest.value(resolved.level, 1024);
            };
            if (drawer.visibleClip(run)) |clip| {
                digest.add(1);
                digest.value(clip, 1);
            } else digest.add(0);
        }
        // Instanced layers: the layer's state and every instance (positions to 1/64 like vertices).
        for (drawer.sprite_draws.items) |d| {
            digest.add(textures.of(d.layer.sheet.texture.handle));
            digest.value(.{ d.base, d.layer.origin, d.layer.scale, d.layer.blend, d.layer.tint, d.layer.flash, d.layer.snap }, 64);
            if (d.layer.material.id != .default) digest.material(&textures, d.layer.material);
            digest.add(d.layer.instances.len);
            for (d.layer.instances) |instance| digest.value(instance, 64);
        }
        for (drawer.particle_draws.items) |d| {
            digest.add(textures.of(d.layer.sheet.texture.handle));
            digest.value(.{ d.base, d.layer.origin, d.layer.scale, d.layer.blend, d.layer.tint, d.layer.snap }, 64);
            if (d.layer.material.id != .default) digest.material(&textures, d.layer.material);
            digest.add(d.layer.instances.len);
            for (d.layer.instances) |instance| digest.value(instance, 64);
        }
        // Post adds to the digest only when the frame has a post composite, so every other frame keeps its golden.
        if (drawer.post_draws.items.len != 0) {
            digest.add(0x706f7374);
            digest.add(drawer.countPostPasses());
            const resolved = drawer.post.effective().resolve();
            // The four legacy effect bits only: the digest of a frame that uses none of the HDR-era options stays as it was.
            digest.value(.{ resolved.scale, resolved.mips, resolved.effects.bloom, resolved.effects.grade, resolved.effects.vignette, resolved.effects.flash }, 1024);
            if (resolved.hdr or resolved.pixel_height != 0) {
                digest.add(0x686472);
                digest.value(.{ resolved.hdr, resolved.pixel_height, resolved.effects.grain, resolved.effects.posterize, resolved.effects.tonemap }, 1);
            }
            for (drawer.post_draws.items) |d| {
                const p = d.params;
                digest.value(.{ p.bloom.threshold, p.bloom.knee, p.bloom.intensity, p.bloom.scatter, p.grade.strength }, 1024);
                digest.value(.{ p.vignette.intensity, p.vignette.radius, p.vignette.softness, p.vignette.color }, 1024);
                digest.value(.{ p.flash.color, p.flash.amount, d.bloom }, 1024);
                digest.add(if (p.grade.lut) |t| textures.of(t.handle) else 0);
                if (p.extended()) {
                    digest.add(0x6c6f6f6b);
                    digest.value(.{ p.exposure_ev, p.tonemap, p.posterize.levels, p.posterize.dither, p.posterize.origin, p.grain.strength, p.grain.seed }, 1024);
                    digest.value(.{ p.grade.nearest, p.grade.dither, p.subpixel }, 1024);
                    // The tier's switches decide whether those parameters do anything, so they belong beside them.
                    digest.value(.{ resolved.hdr, resolved.effects.grain, resolved.effects.posterize, resolved.effects.tonemap }, 1);
                }
            }
            // The effects add to the digest only when the frame has some: what runs, where, in which order, with which record. The built-in
            // bloom and depth of field are not among them: their settings are in the digest already (`PostParams.bloom`, the scene).
            var game_effects: usize = 0;
            for (drawer.fx_list.items) |e| game_effects += @intFromBool(e.builtin == .user);
            if (game_effects != 0) {
                digest.add(0x706678);
                digest.add(game_effects);
                for (drawer.fx_list.items) |e| {
                    if (e.builtin != .user) continue;
                    digest.value(.{ e.vtable.tag, e.stage, e.order, e.post_draw, e.len }, 1);
                    const words = std.mem.bytesAsSlice(u64, @as([]align(8) const u8, @alignCast(drawer.fx_bytes.items[e.at..][0..e.len])));
                    for (words) |w| digest.add(w);
                }
            }
            // A composite override adds to the digest only when a bracket has one: its tag and record.
            for (drawer.post_draws.items, 0..) |d, bracket| if (d.composite) |c| {
                digest.add(0x636f6d70);
                digest.value(.{ bracket, c.vtable.tag, c.len }, 1);
                const words = std.mem.bytesAsSlice(u64, @as([]align(8) const u8, @alignCast(drawer.fx_bytes.items[c.at..][0..c.len])));
                for (words) |w| digest.add(w);
            };
        }
        // Frame effects add to the digest only when the frame has some: their tags, order and records. A capture changes no picture and is not in it.
        if (drawer.ffx_list.items.len != 0) {
            digest.add(0x66726678);
            digest.add(drawer.ffx_list.items.len);
            for (drawer.ffx_list.items) |e| {
                digest.value(.{ e.vtable.tag, e.order, e.len }, 1);
                const words = std.mem.bytesAsSlice(u64, @as([]align(8) const u8, @alignCast(drawer.ffx_bytes.items[e.at..][0..e.len])));
                for (words) |w| digest.add(w);
            }
        }
        const contributors = drawer.light_hooks.frame.entries();
        if (contributors.len != 0) {
            digest.add(0x6c636f6e);
            digest.add(contributors.len);
            for (contributors) |ref| {
                digest.value(.{ ref.item.tag, ref.item.order, ref.payload.len }, 1);
                for (std.mem.bytesAsSlice(u64, ref.payload)) |word| digest.add(word);
            }
        }
        // The lights are in the vertices and runs above; the ambient colour and the light target's tier are not.
        if (drawer.light_frame) |lit| {
            const resolved = drawer.light.config.resolve();
            digest.add(0x6c696768);
            digest.value(.{ lit.ambient, lit.point, lit.sprites, lit.dropped, resolved.scale, resolved.max_lights }, 1024);
        }
        // 3D adds to the digest only when the frame has a scene, so every 2D frame keeps its golden.
        if (drawer.scene.scenes.items.len != 0) {
            digest.add(0x33645f73);
            digest.add(drawer.scene.scenes.items.len);
            for (drawer.scene.scenes.items) |scene| {
                digest.value(scene.view_proj, 1024);
                digest.value(scene.viewport, 64);
                digest.add(scene.draws_end - scene.draws_begin);
                // Only a scene that keeps its depth for its post effects adds to the digest, so every other frame keeps its golden.
                if (scene.keep) digest.add(0x6b656570);
                // Only a scene with blob shadows adds to the digest, so every other frame keeps its golden.
                if (scene.blob_count != 0) {
                    digest.add(0x626c6f62);
                    digest.add(scene.blob_count);
                    for (drawer.scene.vertices.items[scene.blob_first..][0 .. scene.blob_count * 4]) |v| digest.value(.{ v.pos, v.uv, v.color }, 1024);
                }
            }
            // Hash the draws and records as if every caster reference still had an inline record.
            // This keeps the digest independent of record sharing and GPU buffer offsets.
            var record_count: u32 = 0;
            for (drawer.scene.scenes.items) |scene| {
                for (drawer.scene.draws.items[scene.draws_begin..scene.draws_end]) |d| {
                    const first = if (d.kind == .billboard) d.first else record_count;
                    digest.value(.{ @backingInt(d.kind), d.mesh, d.prim, d.variant, first, d.count }, 1);
                    if (d.kind == .vat) digest.add(d.aux);
                    if (d.kind != .billboard) record_count += d.count;
                }
                for (drawer.scene.shadow_draws.items[scene.caster_draws_begin..scene.caster_draws_end]) |d| record_count += d.count;
            }
            digest.add(record_count);
            const records = drawer.scene.records.items;
            for (drawer.scene.scenes.items) |scene| {
                for (drawer.scene.draws.items[scene.draws_begin..scene.draws_end]) |d| {
                    if (d.kind == .billboard) continue;
                    for (records[d.first..][0..d.count]) |r| digest.instance(r, d.kind == .vat);
                }
                for (drawer.scene.shadow_draws.items[scene.caster_draws_begin..scene.caster_draws_end]) |d| {
                    const indices = drawer.scene.caster_indices.items[d.first..][0..d.count];
                    for (indices) |index| digest.instance(records[index], d.kind == .vat);
                }
            }
            // Skinned frames add their palettes; every other frame keeps its digest.
            if (drawer.scene.palette.items.len != 0) {
                digest.add(drawer.scene.palette.items.len);
                for (drawer.scene.palette.items) |m| digest.value(m, 1024);
            }
            // Lit frames add their light buffer and shadow maps; every other frame keeps its digest.
            if (drawer.scene.lit.items.len != 0) {
                digest.add(0x6c697433);
                digest.add(drawer.scene.lit.items.len);
                // The light and slice records are floats (quantised like every float here), the cluster cells and the light
                // index list integers: each scene's chunk says where one kind ends and the next begins.
                const words = drawer.scene.lit.items;
                for (drawer.scene.scenes.items, 0..) |scene, n| {
                    if (!scene.lit) continue;
                    const info = scene.lit_extra.lit_info;
                    var end: usize = words.len;
                    for (drawer.scene.scenes.items[n + 1 ..]) |next| if (next.lit) {
                        end = next.lit_extra.lit_info[0];
                        break;
                    };
                    digest.value(info, 1);
                    digest.value(.{ scene.lit_extra.grid, scene.lit_extra.depth_map, scene.lit_extra.sun_shadow, scene.lit_extra.splits, scene.lit_extra.shadow_bias }, 1024);
                    for (words[info[0]..info[2]]) |w| digest.value(@as([4]f32, @bitCast(w)), 1024);
                    for (words[info[2]..end]) |w| digest.value(w, 1);
                }
                digest.add(drawer.scene.shadow_views.items.len);
                for (drawer.scene.shadow_views.items) |v| digest.value(.{ v.matrix, v.rect, v.draws_end - v.draws_begin }, 1024);
                var first: u32 = 0;
                for (drawer.scene.scenes.items) |scene| {
                    for (drawer.scene.draws.items[scene.draws_begin..scene.draws_end]) |d| {
                        if (d.kind != .billboard) first += d.count;
                    }
                    for (drawer.scene.shadow_draws.items[scene.caster_draws_begin..scene.caster_draws_end]) |sd| {
                        digest.value(.{ @backingInt(sd.kind), sd.mesh, sd.prim, sd.variant, first, sd.count, sd.aux }, 1);
                        first += sd.count;
                    }
                }
            }
        }
        return digest.final();
    }

    fn renderTarget(drawer: *Drawer, target: Target, frame: Frame, profile: ?*Profile, pipelines: pipeline.Set, start: u64) !Stats {
        if (dev.Health.lost()) return error.DeviceLost;
        const boundary = dev.Boundary.enter();
        defer boundary.leave();
        try drawer.waitUnfenced();
        errdefer drawer.prefix = null;
        const device = drawer.device;
        errdefer for (&drawer.arrays) |*array| array.rollback();
        drawer.frame_uploads = 0;
        drawer.frame_upload_bytes = 0;
        if (profiler.enabled) for (&drawer.slots) |*other| other.observe(device);
        if (drawer.options.gpu_timing) {
            gpu_timing.frameStart();
            // Oldest frame first, so the statistics see the frames in the order they were rendered.
            for (0..drawer.slots.len) |i| drawer.slots[(drawer.next_slot + i) % drawer.slots.len].observeTiming(device);
        }
        // Textures the game requested while composing are created now, before this frame's command buffer exists.
        if (drawer.lazy_dirty) try drawer.createLazy();
        var cpu: CpuFrame = undefined;
        var slot: *Slot = undefined;
        const prepared = blk: {
            const zone = profiler.zone("host.drawer.prepare");
            defer zone.end();
            const counted = profiler.stage(.@"drawer.prepare");
            defer counted.end();
            cpu = try drawer.prepareCpu(target, frame);
            slot = &drawer.slots[drawer.next_slot];
            try slot.wait(device);
            if (try slot.paint.reserve(device, drawer.paint_entries.items.len, @sizeOf(draw.PaintEntry))) slot.paint_revision = null;
            break :blk Profile.mark(profile, .prepare, .staging, start);
        };

        var uploads: []const atlas.Region = undefined;
        var dirty: VertexRanges = undefined;
        var ranges: []const VertexRange = undefined;
        var vertex_bytes: usize = undefined;
        var paints: []const u8 = undefined;
        var instance_bytes: usize = undefined;
        var particle_bytes: usize = undefined;
        const visible_prefix = cpu.visible_prefix;
        const staged = blk: {
            const zone = profiler.zone("host.drawer.staging");
            defer zone.end();
            const counted = profiler.stage(.@"drawer.staging");
            defer counted.end();
            uploads = try drawer.uploadBeforeDraw(slot);
            const prefix_vertices = if (drawer.prefix) |prefix| prefix.vertices else 0;
            const reuse_prefix = drawer.prefix != null and slot.prefix_uploaded;
            dirty = if (reuse_prefix) slot.dirty_vertices else VertexRanges{};
            dirty.include(.{ .begin = if (reuse_prefix) prefix_vertices else 0, .end = drawer.batch.used });
            ranges = dirty.items[0..dirty.len];
            vertex_bytes = try drawer.stageVertices(slot, ranges);

            paints = if (slot.paint_revision == drawer.paint_revision) &.{} else cpu.paints;
            try slot.paint.stage(device, 0, paints);
            instance_bytes = try drawer.stageInstances(slot);
            particle_bytes = try drawer.stageParticles(slot);
            if (drawer.lazy_dirty) try drawer.stageLazyRecovering();
            break :blk Profile.mark(profile, .staging, .acquire, prepared);
        };
        // The post targets are made or resized here too, never while the command buffer records. They are laid out in the target's
        // logical size, like the layers, whatever the size of the texture they end up in.
        try drawer.ensurePost(target.width, target.height);
        try drawer.ensureFrameStage(target);
        defer drawer.ffx_use = false;
        try drawer.stageScenes(target, slot);
        // External owners create their GPU resources now: no texture is created while the command buffer records.
        try drawer.reserveExternal();
        const atlas_uploads: ?StagedAtlas = if (uploads.len == 0) null else .{
            .staging = drawer.atlas_staging.?,
            .regions = uploads,
        };
        const split_sync = profiler.enabled and profiler.global.gpu_sync and profiler.global.gpu_split;
        var cmd: *sdl.SDL_GPUCommandBuffer = undefined;
        var output = target;
        var timed = false;
        defer if (timed) gpu_timing.release(cmd);
        var frame_recording = false;
        defer {
            if (frame_recording) dev.Guard.frame_recording = false;
        }
        const acquired = blk: {
            const zone = profiler.zone("host.drawer.acquire");
            defer zone.end();
            if (split_sync) {
                const upload_cmd = device.command() catch |err| {
                    drawer.finishExternal(false);
                    return err;
                };
                dev.Guard.frame_recording = true;
                frame_recording = true;
                if (drawer.lazy_dirty) drawer.encodeLazy(upload_cmd);
                drawer.encodeFrameUploads(upload_cmd, slot, ranges, paints.len, instance_bytes, particle_bytes, atlas_uploads);
                {
                    const split_zone = profiler.zone("gpu.split.uploads");
                    var split_zone_active = true;
                    defer {
                        if (split_zone_active) split_zone.end();
                    }
                    const fence = device.submitFenced(upload_cmd) orelse {
                        drawer.unfenced_submit = true;
                        drawer.finishExternal(false);
                        return error.GpuSubmit;
                    };
                    const wait_start = profiler.nowNs();
                    const waited = device.waitFence(fence);
                    split_zone.end();
                    split_zone_active = false;
                    dev.bump(&dev.counters.fence_wait_ns, profiler.nowNs() -| wait_start);
                    sdl.SDL_ReleaseGPUFence(device.handle, fence);
                    if (!waited) {
                        drawer.unfenced_submit = true;
                        drawer.finishExternal(false);
                        return error.GpuWait;
                    }
                }
            }
            cmd = device.command() catch |err| {
                drawer.finishExternal(false);
                return err;
            };
            if (!frame_recording) {
                dev.Guard.frame_recording = true;
                frame_recording = true;
            }
            if (target.window) |window| {
                const blocked = PresentWait.begin();
                const got_swapchain = sdl.SDL_WaitAndAcquireGPUSwapchainTexture(cmd, window, &output.texture, &output.width, &output.height);
                blocked.end();
                if (!got_swapchain) {
                    dev.Health.failed("swapchain acquire");
                    _ = sdl.SDL_CancelGPUCommandBuffer(cmd);
                    drawer.finishExternal(false);
                    drawer.swapchain.reset();
                    return if (dev.Health.lost()) error.DeviceLost else error.SwapchainAcquire;
                }
                if (output.texture == null) {
                    // Nothing to draw into, but the external layers' uploads and compute steps still run.
                    drawer.swapchain.reset();
                    // Deferred textures are uploaded first: an external layer may sample them while it prepares. The entries
                    // stay staged (this buffer is not a presented frame), so the next frame uploads them again, harmlessly.
                    if (!split_sync and drawer.lazy_dirty) drawer.encodeLazy(cmd);
                    drawer.prepareExternal(cmd) catch {};
                    drawer.submitWithoutFrame(cmd);
                    return error.SwapchainUnavailable;
                }
                const split = drawer.surface_split;
                const seen_before = drawer.swapchain.width == output.width and drawer.swapchain.height == output.height;
                drawer.swapchain.acquired(@intFromPtr(output.texture), output.width, output.height);
                if (split and !seen_before)
                    hostlog.line(.info, "GabKit surface scale: the swapchain is %ux%u for a %ux%u window", .{ output.width, output.height, target.width, target.height });
                const adopted = adoptTexture(target, output.width, output.height, split);
                const acquired_texture = output.texture;
                output = adopted.output;
                output.texture = acquired_texture;
                if (adopted.missed_event) {
                    // Recover from a missed event without overwriting a newer size from the watch. In split mode the acquired size is
                    // not the window's, so the window is asked.
                    var answer: ?DrawableSize.Pixels = null;
                    if (split) {
                        var w: c_int = 0;
                        var h: c_int = 0;
                        if (sdl.SDL_GetWindowSizeInPixels(target.window.?, &w, &h)) answer = DrawableSize.read(w, h);
                    }
                    const settled = settleMissed(target, .{ output.width, output.height }, if (split) answer else null);
                    output = settled.output;
                    output.texture = acquired_texture;
                    if (settled.corrected) |actual| {
                        const before: DrawableSize.Pixels = .{ .width = target.width, .height = target.height };
                        _ = drawer.drawable.?.pixels.cmpxchgStrong(@bitCast(before), @bitCast(actual), .monotonic, .monotonic);
                    } else {
                        drawer.swapchain_layout = .{ target.width, target.height };
                        drawer.swapchain_scale = host.surface.scale();
                    }
                } else {
                    drawer.swapchain_layout = .{ target.width, target.height };
                    drawer.swapchain_scale = host.surface.scale();
                    // The scale is off and the swapchain is the window's size again.
                    if (split and !host.surface.active() and output.pw == 0) drawer.surface_split = false;
                }
            }
            // Only a frame that has its target and reaches the fenced submit is timed.
            timed = drawer.options.gpu_timing and gpu_timing.begin(cmd, drawer.slotIndex(slot));
            // Deferred textures are uploaded before the external layers prepare, which may sample them (compute steps do).
            if (!split_sync and drawer.lazy_dirty) drawer.encodeLazy(cmd);
            // After the acquire: a window frame cannot cancel its command buffer any more, so a failure here submits it.
            drawer.prepareExternal(cmd) catch |err| {
                if (target.window != null) {
                    drawer.submitWithoutFrame(cmd);
                } else {
                    _ = sdl.SDL_CancelGPUCommandBuffer(cmd);
                    drawer.finishExternal(false);
                }
                return err;
            };
            break :blk Profile.mark(profile, .acquire, .encode, staged);
        };
        const draws = blk: {
            const zone = profiler.zone("host.drawer.encode");
            defer zone.end();
            const counted = profiler.stage(.@"drawer.encode");
            defer counted.end();
            break :blk if (split_sync)
                drawer.encodeFrameDraw(cmd, slot, output, pipelines, visible_prefix)
            else
                drawer.encodeFrame(cmd, slot, output, pipelines, visible_prefix, ranges, paints.len, instance_bytes, particle_bytes, atlas_uploads);
        };
        const encoded = Profile.mark(profile, .encode, .submit, acquired);
        const submit_zone = profiler.zone("host.drawer.submit");
        const submit_counted = profiler.stage(.@"drawer.submit");
        var submit_zone_active = true;
        defer {
            if (submit_zone_active) {
                submit_counted.end();
                submit_zone.end();
            }
        }
        {
            const render_zone: profiler.Scoped = if (split_sync) profiler.zone("gpu.split.render") else .{};
            defer render_zone.end();
            // SDL submits the buffer and presents it here; with vsync on, the present can block until the next refresh.
            // An offscreen render presents nothing: its submit is work, not a wait.
            const blocked = if (target.window != null) PresentWait.begin() else null;
            const fence = device.submitFenced(cmd);
            if (blocked) |waited| waited.end();
            if (drawer.light_hooks.frame.len != 0) drawer.light_hooks.finish(fence != null);
            slot.arm(fence orelse {
                // SDL may have submitted the copy before the swapchain presentation failed.
                drawer.unfenced_submit = true;
                drawer.finishExternal(false);
                if (timed) gpu_timing.abandon(drawer.slotIndex(slot));
                return error.GpuSubmit;
            });
            if (timed) slot.timing = @intCast(drawer.slotIndex(slot));
            if (split_sync) slot.wait(device) catch {};
        }
        drawer.finishExternal(true);
        drawer.commitLazy();
        slot.prefix_uploaded = drawer.prefix != null;
        slot.dirty_vertices.len = 0;
        if (paints.len != 0) slot.paint_revision = drawer.paint_revision;
        if (instance_bytes != 0) drawer.markResident(slot);
        if (uploads.len != 0) drawer.atlas_slot = drawer.next_slot;
        drawer.next_slot = (drawer.next_slot + 1) % drawer.slots.len;
        const instances = @as(usize, drawer.instance_count) + drawer.particle_count;
        drawer.commitCpu();
        // Sync-only mode preserves the normal submit and bookkeeping order.
        if (profiler.enabled and profiler.global.gpu_sync and !split_sync) slot.wait(device) catch {};
        _ = Profile.mark(profile, .submit, .outside, encoded);
        submit_counted.end();
        submit_zone.end();
        submit_zone_active = false;
        const stats: Stats = .{
            .quads = drawer.quadCount(),
            .draws = draws,
            .vertices = drawer.batch.used,
            .passes = drawer.countPasses() - drawer.fx_surplus + drawer.light_hooks.frame.passes,
            .vertex_upload_bytes = vertex_bytes,
            .paint_upload_bytes = paints.len,
            .instance_upload_bytes = instance_bytes,
            .particle_upload_bytes = particle_bytes,
            .swapchain_generation = if (target.window != null) drawer.swapchain.generation else 0,
            .swapchain_images_seen = if (target.window != null) drawer.swapchain.seen_len else 0,
            .instances = instances,
            .uploads = drawer.frame_uploads,
            .upload_bytes = drawer.frame_upload_bytes + vertex_bytes + paints.len + instance_bytes + particle_bytes,
            .texture_bytes_resident = drawer.residentBytes(),
            .atlas_pages = drawer.atlasPages(),
            .material_switches = drawer.countMaterialSwitches(visible_prefix),
            .particle_material_fallbacks = drawer.particle_fallbacks,
            .post_passes = drawer.countPostPasses() - drawer.fx_surplus,
            .light_passes = drawer.countLightPasses() + drawer.light_hooks.frame.passes,
            .lights = drawer.lightsDrawn(),
            .lights_dropped = if (drawer.light_frame) |lit| lit.dropped else 0,
            .light_contributors_skipped = drawer.light_hooks.frame.skipped,
            .shadow_lights_dropped = drawer.light_hooks.frame.shadow_lights_dropped,
            .shadow_occluders_dropped = drawer.light_hooks.frame.shadow_drops.occluders,
            .shadow_segments_dropped = drawer.light_hooks.frame.shadow_drops.segments,
            .post_effects = drawer.fx_drawn,
            .post_effects_skipped = drawer.fx_skipped + drawer.fx_refused,
            .composite_overrides = drawer.comp_drawn,
            .composite_overrides_skipped = drawer.comp_skipped + drawer.comp_refused,
            .frame_effects = drawer.ffx_drawn,
            .frame_effects_skipped = drawer.ffx_skipped,
            .frame_captures = drawer.ffx_captures,
            .frame_captures_skipped = drawer.ffx_captures_skipped,
            .frame_passes = drawer.ffx_passes,
        };
        if (profiler.enabled) {
            const t = if (profile) |p| p.times else Profile.Times{};
            profiler.global.present(.{
                .setup_ns = t.setup,
                .prepare_ns = t.prepare,
                .staging_ns = t.staging,
                .acquire_ns = t.acquire,
                .encode_ns = t.encode,
                .submit_ns = t.submit,
                .draws = stats.draws,
                .vertices = stats.vertices,
                .quads = stats.quads,
                .instances = stats.instances,
                .uploads = stats.uploads,
                .upload_bytes = stats.upload_bytes,
                .resident_bytes = stats.texture_bytes_resident,
                .atlas_pages = stats.atlas_pages,
                .material_switches = stats.material_switches,
                .post_passes = stats.post_passes,
                .light_passes = stats.light_passes,
                .lights = stats.lights,
                .lights_dropped = stats.lights_dropped,
                .shadow_occluders_dropped = stats.shadow_occluders_dropped,
                .shadow_segments_dropped = stats.shadow_segments_dropped,
                .light_contributors_skipped = stats.light_contributors_skipped,
            });
        }
        return stats;
    }

    /// GPU memory of the textures this drawer owns: loaded images and sheets, the glyph atlas arrays and the post
    /// targets (the world target and the bloom levels). Textures of other owners (render targets, Effekseer) are not
    /// counted.
    pub fn residentBytes(drawer: *const Drawer) u64 {
        var total = drawer.resident_bytes + drawer.post.bytes() + drawer.builtin.bloom.bytes() + drawer.builtin.dof.bytes() + drawer.light.bytes() + drawer.ffx.bytes();
        for (drawer.arrays) |array| {
            if (array.handle != null) total += dev.textureBytes(array.size.width, array.size.height, array.size.layers, 1, dev.coverage);
        }
        return total;
    }

    /// Atlas pages in use over both glyph modes.
    pub fn atlasPages(drawer: *const Drawer) usize {
        var total: usize = 0;
        for (drawer.arrays) |array| total += array.count;
        return total;
    }

    fn prepareLightPass(drawer: *Drawer, cmd: *sdl.SDL_GPUCommandBuffer, slot: *Slot, target: Target) ?hooklight.PointOcclusion {
        const zone = profiler.zone("host.drawer.light.pre_light");
        defer zone.end();
        const frame = &drawer.light_hooks.frame;
        var scratch: hooklight.ScratchUpload = .{
            .device = drawer.device,
            .cmd = cmd,
            .transfer = drawer.light_scratch[drawer.slotIndex(slot)],
        };
        var occlusion: ?hooklight.PointOcclusion = null;
        for (frame.refs[0..frame.len]) |*ref| {
            if (!ref.ready) continue;
            const pre = ref.item.vtable.preLight orelse continue;
            ref.invoked_pre_light = true;
            scratch.limit = scratch.cursor + ref.scratch_bytes;
            const result = pre(ref.item.owner, ref.item.settings, ref.payload, &.{
                .light = &frame.light,
                .target = target.texture.?,
                .cmd = cmd,
                .nearest = drawer.samplers[0].?,
                .linear = drawer.samplers[1].?,
                .scratch = &scratch,
                .point_occlusion = occlusion,
            }) orelse {
                ref.ready = false;
                frame.skipped += 1;
                continue;
            };
            frame.passes += result.passes;
            frame.pre_draws += result.draws;
            if (result.point_occlusion) |map| {
                if (occlusion != null or map.texture == target.texture or map.columns < 4 or map.rows == 0 or
                    map.rows > frame.light.point_count or map.filter_radius > 2)
                {
                    ref.ready = false;
                    frame.skipped += 1;
                    continue;
                }
                occlusion = map;
                frame.shadow_lights_dropped = frame.light.point_count - map.rows;
            }
        }
        drawer.frame_uploads += scratch.uploads;
        drawer.frame_upload_bytes += scratch.bytes;
        return occlusion;
    }

    fn drawLightContributors(drawer: *Drawer, cmd: *sdl.SDL_GPUCommandBuffer, pass: *sdl.SDL_GPURenderPass, target: Target, occlusion: ?hooklight.PointOcclusion) usize {
        const zone = profiler.zone("host.drawer.light.draw");
        defer zone.end();
        const frame = &drawer.light_hooks.frame;
        const w = target.physW();
        const h = target.physH();
        var draws: usize = 0;
        for (frame.entries()) |ref| {
            if (!ref.ready) continue;
            sdl.SDL_SetGPUScissor(pass, &.{ .x = 0, .y = 0, .w = @intCast(w), .h = @intCast(h) });
            sdl.SDL_SetGPUViewport(pass, &.{ .x = 0, .y = 0, .w = @floatFromInt(w), .h = @floatFromInt(h), .min_depth = 0, .max_depth = 1 });
            draws += ref.item.vtable.draw(ref.item.owner, ref.payload, &.{
                .light = &frame.light,
                .target = target.texture.?,
                .cmd = cmd,
                .render = pass,
                .nearest = drawer.samplers[0].?,
                .linear = drawer.samplers[1].?,
                .point_occlusion = occlusion,
            }) orelse skipped: {
                frame.skipped += 1;
                break :skipped 0;
            };
        }
        return draws;
    }

    fn encodeFrame(drawer: *Drawer, cmd: *sdl.SDL_GPUCommandBuffer, slot: *Slot, output: Target, pipelines: pipeline.Set, visible_prefix: usize, ranges: []const VertexRange, paint_bytes: usize, instance_bytes: usize, particle_bytes: usize, uploads: ?StagedAtlas) usize {
        drawer.encodeFrameUploads(cmd, slot, ranges, paint_bytes, instance_bytes, particle_bytes, uploads);
        return drawer.encodeFrameDraw(cmd, slot, output, pipelines, visible_prefix);
    }

    /// Records the frame's texture and buffer copies. Kept separate so opt-in split profiling can submit and wait for
    /// this complete upload group before acquiring the swapchain command buffer.
    fn encodeFrameUploads(drawer: *Drawer, cmd: *sdl.SDL_GPUCommandBuffer, slot: *Slot, ranges: []const VertexRange, paint_bytes: usize, instance_bytes: usize, particle_bytes: usize, uploads: ?StagedAtlas) void {
        if (uploads) |staged| drawer.encodeUploads(cmd, staged);
        const scene_bytes = drawer.scene.staged.any();
        if (ranges.len != 0 or paint_bytes != 0 or instance_bytes != 0 or particle_bytes != 0 or scene_bytes) {
            const timing = gpu_timing.scope(cmd, .upload);
            defer timing.end();
            const copy = sdl.SDL_BeginGPUCopyPass(cmd);
            if (scene_bytes) drawer.scene.upload(copy, drawer.slotIndex(slot));
            if (paint_bytes != 0) sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = slot.paint.staging }, &.{
                .buffer = slot.paint.buffer,
                .size = @intCast(paint_bytes),
            }, false);
            // Staged instances are always the suffix after the resident layers.
            const instance_offset: u32 = @intCast(@as(usize, drawer.instance_count) * @sizeOf(SpriteInstance) - instance_bytes);
            if (instance_bytes != 0) sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = slot.instances.staging, .offset = instance_offset }, &.{
                .buffer = slot.instances.buffer,
                .offset = instance_offset,
                .size = @intCast(instance_bytes),
            }, false);
            if (particle_bytes != 0) sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = slot.particles.staging }, &.{
                .buffer = slot.particles.buffer,
                .size = @intCast(particle_bytes),
            }, false);
            for (ranges) |range| {
                const offset: u32 = @intCast(range.begin * @sizeOf(batch.Vertex));
                sdl.SDL_UploadToGPUBuffer(copy, &.{ .transfer_buffer = slot.staging, .offset = offset }, &.{
                    .buffer = slot.vertices,
                    .offset = offset,
                    .size = @intCast((range.end - range.begin) * @sizeOf(batch.Vertex)),
                }, false);
            }
            sdl.SDL_EndGPUCopyPass(copy);
        }
    }

    fn encodeFrameDraw(drawer: *Drawer, cmd: *sdl.SDL_GPUCommandBuffer, slot: *Slot, output: Target, pipelines: pipeline.Set, visible_prefix: usize) usize {
        var draws: usize = 0;
        // The frame stage: the primary target's passes draw into the frame target, which the stage's passes then read.
        var main_out = output;
        if (drawer.ffx_use) main_out.texture = drawer.ffx.a;
        drawer.fx_drawn = 0;
        drawer.fx_skipped = 0;
        drawer.comp_drawn = 0;
        drawer.comp_skipped = 0;
        drawer.fx_surplus = 0;
        for (drawer.post_draws.items) |*d| {
            d.hdr_cur = null;
            d.cur = null;
            d.bloom_slot = null;
        }
        for (drawer.passes.items) |pass| {
            if (pass.post.isChain()) {
                const zone = switch (pass.post) {
                    .resolve => profiler.zone("host.drawer.post.resolve"),
                    .fx => profiler.zone("host.drawer.post.effect"),
                    .final_in => profiler.zone("host.drawer.post.final_in"),
                    else => unreachable,
                };
                defer zone.end();
                draws += switch (pass.post) {
                    .resolve => drawer.encodeResolve(cmd, drawer.slotIndex(slot), pass),
                    .fx => |k| drawer.encodeFx(cmd, drawer.slotIndex(slot), pass, k),
                    .final_in => drawer.encodeFinalIn(cmd, pass),
                    else => unreachable,
                };
                continue;
            }
            const offscreen = pass.offscreen;
            const pass_target = drawer.passTarget(pass, main_out);
            if (pass.scene) |index| {
                if (index < drawer.scene.scenes.items.len) {
                    // The target says its format: RGBA8 for an offscreen target, RGBA8 or (an HDR world) RGBA16F for the
                    // world target; the primary target's is the swapchain's, or RGBA8 when it has no window.
                    const format: sdl.SDL_GPUTextureFormat = if (offscreen != null or pass.post == .world) pass_target.format else if (pass_target.window == null) dev.rgba else drawer.swapchain_format;
                    const resolver: s3.Resolver = .{ .ctx = drawer, .resolve = resolveTexture };
                    draws += drawer.scene.encode(cmd, drawer.slotIndex(slot), pass_target.texture.?, pass_target.physW(), pass_target.physH(), format, pass.clear, index, drawer.index, drawer.solid.?.handle, resolver);
                }
                continue;
            }
            // The offscreen targets are RGBA8; the world and light targets are RGBA8 or, for an HDR world, RGBA16F.
            const pass_pipelines = if (offscreen != null) drawer.pipelines else if (pass.post == .world or pass.post == .light) drawer.worldPipelines() else pipelines;
            const runs = drawer.batch.runs[pass.first_run..pass.end_run];
            const prefix = if (pass.first_run == 0 and pass.isMain()) visible_prefix else 0;
            const timing = gpu_timing.scope(cmd, if (offscreen != null) .offscreen else switch (pass.post) {
                .world => .world,
                .light => .light2d,
                else => .ui,
            });
            defer timing.end();
            const light_zone: profiler.Scoped = if (pass.post == .light) profiler.zone("host.drawer.light") else .{};
            defer light_zone.end();
            // warm records several command buffers at once. Contributors with scratch
            // transfers run only in submitted frames whose slot has already been fenced.
            if (pass.post == .light and drawer.light_hooks.frame.len != 0 and dev.Guard.frame_recording) {
                const occlusion = drawer.prepareLightPass(cmd, slot, pass_target);
                draws += drawer.light_hooks.frame.pre_draws;
                draws += drawer.encode(cmd, slot, pass_target, pass.clear, runs, pass_pipelines, prefix, true, occlusion);
            } else {
                draws += drawer.encode(cmd, slot, pass_target, pass.clear, runs, pass_pipelines, prefix, false, null);
            }
        }
        if (drawer.ffx_use) {
            const zone = profiler.zone("host.drawer.post.frame_effects");
            defer zone.end();
            const timing = gpu_timing.scope(cmd, .frame_fx);
            defer timing.end();
            _ = drawer.encodeFrameStage(cmd, drawer.slotIndex(slot), output);
        }
        return draws;
    }

    fn resolveTexture(ctx: *anyopaque, handle: *sdl.SDL_GPUTexture) *sdl.SDL_GPUTexture {
        const drawer: *const Drawer = @ptrCast(@alignCast(ctx));
        return drawer.resolve(handle);
    }

    fn visibleClip(drawer: *const Drawer, run: batch.Run) ?batch.Clip {
        const clip = if (run.moving_clip == 0) run.clip else drawer.batch.moving_clips.items[run.moving_clip - 1].resolved;
        if (clip.left == clip.right or clip.top == clip.bottom) return null;
        if (run.paint_slot != 0 and outside(run, clip, drawer.paint_entries.items[run.paint_slot])) return null;
        return clip;
    }

    fn visiblePrefix(drawer: *Drawer) usize {
        const prefix = if (drawer.prefix) |*p| p else return 0;
        if (prefix.layer.paint_table.len <= 1 or prefix.runs <= 1) return 0;
        const revision = drawer.paint_revision;
        const stable = prefix.observed_paint == revision;
        prefix.observed_paint = revision;
        if (!stable) return 0;
        // The suffix may extend the final prefix run. Resolve that run during encode.
        const end = prefix.runs - 1;
        if (prefix.visible_paint != revision) {
            drawer.visible_runs.clearRetainingCapacity();
            for (drawer.batch.runs[0..end]) |run| {
                var visible = run;
                visible.clip = drawer.visibleClip(run) orelse continue;
                drawer.visible_runs.appendAssumeCapacity(visible);
            }
            prefix.visible_paint = revision;
        }
        return end;
    }

    /// The pipelines of the world and light targets: the HDR set when the world is RGBA16F, else the main RGBA8 set.
    fn worldPipelines(drawer: *const Drawer) pipeline.Set {
        return if (drawer.post.hdr and drawer.hdr_ready) drawer.hdr_pipelines else drawer.pipelines;
    }

    /// The colour the composite of `d` reads: the last world-format effect's result (the depth of field's, a shockwave's), else the world target.
    fn postSource(drawer: *const Drawer, d: PostDraw) *sdl.SDL_GPUTexture {
        return d.hdr_cur orelse drawer.post.world.?;
    }

    /// One post effect's passes (`PostParams.effects`, and the built-in bloom and depth of field): reads the chain's current texture of its stage,
    /// writes the stage's other texture of the pair, and makes that the current one when the effect drew (a passthrough effect leaves the chain
    /// and is given its input as the target). The pairs are the world target and its partner (the world-format stages), the look target and its
    /// partner (`ldr`, and `final` when no scaling pass ran) and the two drawable-sized targets (`final` after `encodeFinalIn`). An effect with
    /// no target or pipeline is skipped and counted, never created.
    fn encodeFx(drawer: *Drawer, cmd: *sdl.SDL_GPUCommandBuffer, frame_slot: usize, pass: RenderPass, k: u32) usize {
        const ref = drawer.fx_list.items[k];
        const d = &drawer.post_draws.items[pass.post_draw];
        if (ref.skip) {
            if (ref.builtin == .user) drawer.fx_skipped += 1;
            return 0;
        }
        var input: *sdl.SDL_GPUTexture = undefined;
        var target: *sdl.SDL_GPUTexture = undefined;
        var size: [2]u32 = .{ drawer.post.width, drawer.post.height };
        var format: sdl.SDL_GPUTextureFormat = dev.rgba;
        var format_slot: usize = hook.slot_rgba8;
        const found = switch (ref.stage) {
            .hdr_scene, .hdr_pre_composite => blk: {
                const base = drawer.post.world orelse break :blk false;
                input = d.hdr_cur orelse base;
                if (ref.vtable.passthrough) {
                    target = input;
                } else {
                    const partner = drawer.post.fx.hdr orelse break :blk false;
                    target = if (input == partner) base else partner;
                }
                format = drawer.post.worldTargetFormat();
                if (drawer.post.hdr) format_slot = hook.slot_hdr;
                break :blk true;
            },
            .ldr, .final => blk: {
                const look = drawer.post.look orelse break :blk false;
                input = d.cur orelse look;
                if (drawer.finalIndex(input)) |i| {
                    target = drawer.post.fx.final[1 - i] orelse break :blk false;
                    size = drawer.post.fx.final_size;
                } else {
                    const partner = drawer.post.fx.ldr orelse break :blk false;
                    target = if (input == look) partner else look;
                    size = .{ drawer.post.look_w, drawer.post.look_h };
                }
                break :blk true;
            },
            // Frame effects are not in `fx_list` (`encodeFrameStage` runs them), and `acceptPostEffects` refuses the stage.
            .frame => unreachable,
        };
        const timing = gpu_timing.scope(cmd, switch (ref.builtin) {
            .user => .post_fx,
            .bloom => .bloom,
            .dof => .dof,
        });
        defer timing.end();
        const user = ref.builtin == .user;
        if (!found) {
            if (user) drawer.fx_skipped += 1;
            if (ref.builtin == .bloom) drawer.fx_surplus += ref.passes;
            return 0;
        }
        const payload: []align(16) const u8 = @alignCast(drawer.fx_bytes.items[ref.at..][0..ref.len]);
        var ctx: hookpost.Context = .{ .bloom = d.bloom_slot };
        const depth: ?*sdl.SDL_GPUTexture = if (ref.stage.onWorld()) if (d.depth_scene) |scene| drawer.scene.postDepth(scene, .{ drawer.post.width, drawer.post.height }) else null else null;
        const drew = ref.vtable.draw(ref.owner, payload, &.{
            .cmd = cmd,
            .frame_slot = frame_slot,
            .stage = ref.stage,
            .input = input,
            .target = target,
            .format = format,
            .format_slot = format_slot,
            .size = size,
            .linear = drawer.samplers[1].?,
            .nearest = drawer.samplers[0].?,
            .depth = depth,
            .ctx = &ctx,
        });
        if (!drew) {
            if (user) drawer.fx_skipped += 1;
            // The built-in bloom stood down (an effect filled the bloom slot first): the passes it declared were not recorded.
            if (ref.builtin == .bloom) drawer.fx_surplus += ref.passes -| ctx.passes;
            return 0;
        }
        if (user) drawer.fx_drawn += 1;
        if (ref.builtin == .dof) drawer.scene.stats.dof_passes += 1;
        d.bloom_slot = ctx.bloom;
        if (!ref.vtable.passthrough) {
            if (ref.stage.onWorld()) d.hdr_cur = target else d.cur = target;
        }
        return @max(ctx.passes, 1);
    }

    /// The index of `texture` among the two drawable-sized `final` targets, or null.
    fn finalIndex(drawer: *const Drawer, texture: *sdl.SDL_GPUTexture) ?usize {
        for (drawer.post.fx.final, 0..) |t, i| if (t == texture) return i;
        return null;
    }

    /// Scales the picture to the drawable's size ahead of the `final` effects: the pixel-art upscale (or the plain copy of a scaled world
    /// target) from the chain's RGBA8 picture into the first `final` target.
    fn encodeFinalIn(drawer: *Drawer, cmd: *sdl.SDL_GPUCommandBuffer, pass: RenderPass) usize {
        const d = &drawer.post_draws.items[pass.post_draw];
        const look = drawer.post.look orelse return 0;
        const target = drawer.post.fx.final[0] orelse return 0;
        const up = drawer.pipelines.post.upscale orelse return 0;
        const timing = gpu_timing.scope(cmd, .upscale);
        defer timing.end();
        const input = d.cur orelse look;
        const sub: [2]f32 = if (d.pixel_art) d.params.subpixel else .{ 0, 0 };
        const uniform = postfx.upscaleUniform(drawer.post.width, drawer.post.height, drawer.post.out_w, drawer.post.out_h, drawer.postLogical(), sub);
        const scale_pass = sdl.SDL_BeginGPURenderPass(cmd, &.{
            .texture = target,
            .load_op = sdl.SDL_GPU_LOADOP_DONT_CARE,
            .store_op = sdl.SDL_GPU_STOREOP_STORE,
        }, 1, null) orelse return 0;
        defer sdl.SDL_EndGPURenderPass(scale_pass);
        sdl.SDL_BindGPUGraphicsPipeline(scale_pass, up);
        sdl.SDL_BindGPUFragmentSamplers(scale_pass, 0, &.{ .texture = input, .sampler = drawer.samplers[1] }, 1);
        sdl.SDL_PushGPUFragmentUniformData(cmd, 0, &uniform, @sizeOf(postfx.UpscaleUniform));
        sdl.SDL_DrawGPUPrimitives(scale_pass, 3, 1, 0, 0);
        d.cur = target;
        return 1;
    }

    /// Fills the composite's uniform block and sampler bindings for `d`.
    fn compositeInputs(drawer: *Drawer, d: PostDraw, bindings: *[3]sdl.SDL_GPUTextureSamplerBinding) postfx.CompositeUniform {
        const solid = drawer.solid.?.handle;
        const lut_size: u32 = if (d.params.grade.lut) |t| postfx.lutSize(drawer.textureInfo(t)) orelse 0 else 0;
        // The bloom slot an effect filled this frame (the built-in bloom's level 0, or a game's texture) and its intensity.
        var params = d.params;
        if (d.bloom_slot) |slot| params.bloom.intensity = slot.intensity;
        const uniform = postfx.compositeUniform(params, drawer.post.effective().resolve().effects, d.bloom_slot != null, lut_size, drawer.post.hdr);
        const sampler = drawer.samplers[1];
        bindings.* = .{
            .{ .texture = drawer.postSource(d), .sampler = sampler },
            .{ .texture = if (d.bloom_slot) |slot| slot.texture else solid, .sampler = sampler },
            .{ .texture = if (uniform.shape[3] > 0) drawer.resolve(d.params.grade.lut.?.handle) else solid, .sampler = sampler },
        };
        return uniform;
    }

    /// The named, sanitized form of the composite's resolved block (`hookpost.CompositeLook`): the shader's uniform layout stays internal.
    fn compositeLook(u: *const postfx.CompositeUniform, has_lut: bool, effects: postfx.Effects) hookpost.CompositeLook {
        const f = hook.clampFinite;
        const tonemap: postfx.Tonemap = switch (@as(u8, @intFromFloat(f(u.look[1], 0, 4, 0)))) {
            1 => .pbr_neutral,
            2 => .agx,
            3 => .agx_punchy,
            4 => .neutral_2d,
            else => .none,
        };
        // `end` stays above `radius` by more than fp32 can absorb (the gap grows with a huge radius), without changing a curve that has one.
        const radius = f(u.shape[0], -1e4, 1e4, 0);
        const end = @max(f(u.shape[1], -1e4, 1e4, 1), radius + @max(1e-3, @abs(radius) * 1e-5));
        return .{
            .exposure = f(u.look[0], 0, 65000, 1),
            .tonemap = tonemap,
            .bloom_intensity = f(u.shape[2], 0, 1e6, 0),
            .vignette = .{ .color = .{ f(u.vignette[0], 0, 1, 0), f(u.vignette[1], 0, 1, 0), f(u.vignette[2], 0, 1, 0) }, .intensity = f(u.vignette[3], 0, 1, 0), .radius = radius, .end = end },
            .flash = .{ .color = .{ f(u.flash[0], 0, 1, 0), f(u.flash[1], 0, 1, 0), f(u.flash[2], 0, 1, 0) }, .amount = f(u.flash[3], 0, 1, 0) },
            .grade = .{ .strength = f(u.shape[3], 0, 1, 0), .lut_size = if (has_lut) @intFromFloat(f(u.grade[0], 0, 64, 0)) else 0, .nearest = u.grade[1] > 0, .dither = f(u.grade[2], 0, 1, 0) },
            .grain = .{ .strength = f(u.fx[0], 0, 1e6, 0), .seed = @intFromFloat(f(u.fx[1], 0, 16777215, 0)) },
            .posterize = .{ .steps = @intFromFloat(f(u.look[2], 0, 255, 0)), .dither = f(u.look[3], 0, 1, 0), .origin = .{ @intFromFloat(f(u.fx[2], 0, 7, 0)), @intFromFloat(f(u.fx[3], 0, 7, 0)) } },
            .effects = effects,
        };
    }

    /// Draws the bracket's composite override inside the open `pass` (the primary pass, or the resolve pass into the look target) from the values
    /// `compositeInputs` resolved. False (the override declined, or is not prepared for the format): the caller draws the renderer's own composite.
    fn drawCompositeOverride(drawer: *Drawer, cmd: *sdl.SDL_GPUCommandBuffer, pass: *sdl.SDL_GPURenderPass, frame_slot: usize, d: PostDraw, bindings: *const [3]sdl.SDL_GPUTextureSamplerBinding, uniform: *const postfx.CompositeUniform, format: sdl.SDL_GPUTextureFormat, size: [2]u32) bool {
        const ref = d.composite.?;
        const solid = drawer.solid.?.handle;
        const lut = bindings[2].texture.?;
        const payload: []align(16) const u8 = @alignCast(drawer.fx_bytes.items[ref.at..][0..ref.len]);
        const drew = ref.vtable.draw(ref.owner, payload, &.{
            .cmd = cmd,
            .pass = pass,
            .frame_slot = frame_slot,
            .format = format,
            .format_slot = if (format == dev.rgba) hook.slot_rgba8 else hook.slot_swapchain,
            .size = size,
            .source = bindings[0].texture.?,
            .bloom = d.bloom_slot,
            .lut = if (lut != solid) lut else null,
            .solid = solid,
            .builtin = compositeLook(uniform, lut != solid, drawer.post.effective().resolve().effects),
            .hdr = drawer.post.hdr,
            .pixel_art = d.pixel_art,
            .look = d.look,
            .frame = drawer.frame_serial,
            .linear = drawer.samplers[1].?,
            .nearest = drawer.samplers[0].?,
        });
        if (drew) drawer.comp_drawn += 1 else drawer.comp_skipped += 1;
        return drew;
    }

    /// The fused composite: the world target (plus bloom level 0), exposure, tonemap, the grade, vignette, flash, grain and
    /// posterize, written opaque. In pixel-art mode the composite already ran in the resolve pass, and this draws the
    /// sharp-bilinear upscale of its result instead.
    fn drawComposite(drawer: *Drawer, cmd: *sdl.SDL_GPUCommandBuffer, pass: *sdl.SDL_GPURenderPass, frame_slot: usize, target: Target, pipelines: pipeline.Set, d: PostDraw) usize {
        if (d.look) {
            const look = drawer.post.look orelse return 0;
            const up = pipelines.post.upscale orelse {
                std.debug.assert(false); // enablePost builds it for every format the drawer has
                return 0;
            };
            // The picture the chain ended with. Outside pixel-art mode it is at the drawable's size (the look pair or a `final` target) and
            // the pass is a 1:1 copy. In pixel-art mode it is the look target or its partner at the world target's size, upscaled with the
            // camera's sub-pixel shift (a `final` target there is the drawable's size already: a 1:1 copy).
            const source = d.cur orelse look;
            const uniform = if (!d.pixel_art or drawer.finalIndex(source) != null)
                postfx.upscaleUniform(drawer.post.out_w, drawer.post.out_h, drawer.post.out_w, drawer.post.out_h, .{ drawer.post.out_w, drawer.post.out_h }, .{ 0, 0 })
            else
                postfx.upscaleUniform(drawer.post.width, drawer.post.height, drawer.post.out_w, drawer.post.out_h, drawer.postLogical(), d.params.subpixel);
            sdl.SDL_BindGPUGraphicsPipeline(pass, up);
            sdl.SDL_BindGPUFragmentSamplers(pass, 0, &.{ .texture = source, .sampler = drawer.samplers[1] }, 1);
            sdl.SDL_PushGPUFragmentUniformData(cmd, 0, &uniform, @sizeOf(postfx.UpscaleUniform));
            sdl.SDL_DrawGPUPrimitives(pass, 3, 1, 0, 0);
            return 1;
        }
        const p = pipelines.post.composite orelse {
            std.debug.assert(false); // enablePost builds it for every format the drawer has
            return 0;
        };
        var bindings: [3]sdl.SDL_GPUTextureSamplerBinding = undefined;
        const uniform = drawer.compositeInputs(d, &bindings);
        if (d.composite != null and drawer.drawCompositeOverride(cmd, pass, frame_slot, d, &bindings, &uniform, target.format, .{ target.physW(), target.physH() })) return 1;
        sdl.SDL_BindGPUGraphicsPipeline(pass, p);
        sdl.SDL_BindGPUFragmentSamplers(pass, 0, &bindings, bindings.len);
        sdl.SDL_PushGPUFragmentUniformData(cmd, 0, &uniform, @sizeOf(postfx.CompositeUniform));
        sdl.SDL_DrawGPUPrimitives(pass, 3, 1, 0, 0);
        return 1;
    }

    /// Pixel-art mode's resolve pass: the composite at the world target's size into the RGBA8 look target, so posterize and
    /// dither work on low-res pixels. The upscale in the primary pass then only resamples it.
    fn encodeResolve(drawer: *Drawer, cmd: *sdl.SDL_GPUCommandBuffer, frame_slot: usize, pass: RenderPass) usize {
        const p = drawer.pipelines.post.composite orelse {
            std.debug.assert(false);
            return 0;
        };
        const look = drawer.post.look orelse return 0;
        var bindings: [3]sdl.SDL_GPUTextureSamplerBinding = undefined;
        const d = drawer.post_draws.items[pass.post_draw];
        const uniform = drawer.compositeInputs(d, &bindings);
        const timing = gpu_timing.scope(cmd, .resolve);
        defer timing.end();
        const resolve_pass = sdl.SDL_BeginGPURenderPass(cmd, &.{
            .texture = look,
            .load_op = sdl.SDL_GPU_LOADOP_DONT_CARE,
            .store_op = sdl.SDL_GPU_STOREOP_STORE,
        }, 1, null) orelse return 0;
        defer sdl.SDL_EndGPURenderPass(resolve_pass);
        if (d.composite != null and drawer.drawCompositeOverride(cmd, resolve_pass, frame_slot, d, &bindings, &uniform, dev.rgba, .{ drawer.post.look_w, drawer.post.look_h })) return 1;
        sdl.SDL_BindGPUGraphicsPipeline(resolve_pass, p);
        sdl.SDL_BindGPUFragmentSamplers(resolve_pass, 0, &bindings, bindings.len);
        sdl.SDL_PushGPUFragmentUniformData(cmd, 0, &uniform, @sizeOf(postfx.CompositeUniform));
        sdl.SDL_DrawGPUPrimitives(resolve_pass, 3, 1, 0, 0);
        return 1;
    }

    /// The multiply of the light target onto the world: one fullscreen triangle, bilinear light.
    fn drawLightApply(drawer: *Drawer, pass: *sdl.SDL_GPURenderPass, pipelines: pipeline.Set) usize {
        const p = pipelines.light.apply orelse {
            std.debug.assert(false); // enableLighting builds it
            return 0;
        };
        const light = drawer.light.target orelse return 0;
        sdl.SDL_BindGPUGraphicsPipeline(pass, p);
        sdl.SDL_BindGPUFragmentSamplers(pass, 0, &.{ .texture = light, .sampler = drawer.samplers[1] }, 1);
        sdl.SDL_DrawGPUPrimitives(pass, 3, 1, 0, 0);
        return 1;
    }

    /// The sprite and both mask levels' samplers (a pipeline binds all five; the unused kind holds a placeholder) and the
    /// fragment uniform, for a run under a soft mask.
    /// Binds the sprite, the mask textures and the mask block of a masked run. A material's run (`aux` is its second texture)
    /// has that texture at sampler 1, so the mask samplers start at 2 and the mask block is uniform 1; the material's
    /// parameters keep uniform 0 (shaders/material.glsl with -DMATERIAL_MASKED).
    fn bindMasked(drawer: *Drawer, cmd: *sdl.SDL_GPUCommandBuffer, pass: *sdl.SDL_GPURenderPass, run: batch.Run, sprite_sampler: usize, target: Target, aux: ?*sdl.SDL_GPUTexture) void {
        const solid = drawer.solid.?.handle;
        const solid_array = drawer.solid_array.?.handle;
        const linear = drawer.samplers[1];
        var uniform = std.mem.zeroes(softmask.Uniform);
        var bindings: [6]sdl.SDL_GPUTextureSamplerBinding = undefined;
        bindings[0] = .{ .texture = drawer.resolve(run.texture), .sampler = drawer.samplers[sprite_sampler] };
        const first: usize = if (aux != null) 2 else 1;
        // Nearest and unmipped whatever the sprite's filter: a LUT or noise texture is looked up by index, not filtered.
        if (aux) |texture| bindings[1] = .{ .texture = texture, .sampler = drawer.samplers[0] };
        var levels: f32 = 0;
        for (run.mask, 0..) |ref, k| {
            var plain = solid;
            var array = solid_array;
            if (ref != 0) {
                const resolved = drawer.frame_masks.items[ref - 1];
                uniform.level[k] = resolved.level;
                levels = @floatFromInt(k + 1);
                if (resolved.texture) |t| {
                    const handle = drawer.resolve(t);
                    // A deferred mask texture that is not ready yet is the solid: the mask shows everything.
                    if (resolved.level.flags() & 4 != 0) array = if (handle == solid) solid_array else handle else plain = handle;
                }
            }
            bindings[first + 2 * k] = .{ .texture = plain, .sampler = linear };
            bindings[first + 1 + 2 * k] = .{ .texture = array, .sampler = linear };
        }
        uniform.head = .{
            @as(f32, @floatFromInt(target.width)) / @as(f32, @floatFromInt(target.physW())),
            @as(f32, @floatFromInt(target.height)) / @as(f32, @floatFromInt(target.physH())),
            levels,
            0,
        };
        sdl.SDL_BindGPUFragmentSamplers(pass, 0, &bindings, @intCast(first + 4));
        sdl.SDL_PushGPUFragmentUniformData(cmd, @intFromBool(aux != null), &uniform, @sizeOf(softmask.Uniform));
    }

    fn encode(drawer: *Drawer, cmd: *sdl.SDL_GPUCommandBuffer, slot: *Slot, target: Target, clear: ?draw.Color, runs: []const batch.Run, pipelines: pipeline.Set, visible_prefix: usize, comptime with_lights: bool, occlusion: ?hooklight.PointOcclusion) usize {
        const c = color(clear orelse black);
        const pass = sdl.SDL_BeginGPURenderPass(cmd, &.{
            .texture = target.texture,
            .load_op = if (clear != null) sdl.SDL_GPU_LOADOP_CLEAR else sdl.SDL_GPU_LOADOP_LOAD,
            .store_op = sdl.SDL_GPU_STOREOP_STORE,
            .clear_color = .{ .r = c[0], .g = c[1], .b = c[2], .a = c[3] },
        }, 1, null);
        if (pass == null) return 0;
        defer sdl.SDL_EndGPURenderPass(pass);
        if (runs.len == 0) return if (with_lights) drawer.drawLightContributors(cmd, pass.?, target, occlusion) else 0;
        const transform: [4]f32 = .{ 2 / @as(f32, @floatFromInt(target.width)), -2 / @as(f32, @floatFromInt(target.height)), 0, 0 };
        sdl.SDL_PushGPUVertexUniformData(cmd, 0, &transform, @sizeOf(@TypeOf(transform)));
        sdl.SDL_BindGPUVertexStorageBuffers(pass, 0, &slot.paint.buffer, 1);
        sdl.SDL_BindGPUVertexBuffers(pass, 0, &.{ .buffer = slot.vertices }, 1);
        sdl.SDL_BindGPUIndexBuffer(pass, &.{ .buffer = drawer.index }, sdl.SDL_GPU_INDEXELEMENTSIZE_32BIT);
        var active_pipeline: ?*sdl.SDL_GPUGraphicsPipeline = null;
        var active_clip: ?batch.Clip = null;
        var active_texture: ?*sdl.SDL_GPUTexture = null;
        var active_sampler: usize = 0;
        var draws: usize = 0;
        // An instanced draw replaces the uniform block and storage slot 0 that vertex runs rely on.
        var shared_stale = false;
        // An external layer replaces the vertex and index buffers too.
        var vertex_stale = false;
        inline for (.{ true, false }) |cached| {
            const selected = if (cached)
                (if (visible_prefix != 0) drawer.visible_runs.items else &.{})
            else
                runs[visible_prefix..];
            for (selected) |run| {
                const visible = if (cached) run.clip else drawer.visibleClip(run) orelse continue;
                const clip: batch.Clip = if (target.scratch) .{ .left = 0, .top = 0, .right = 1, .bottom = 1 } else visible;
                if (run.post) {
                    const full: batch.Clip = if (target.scratch) .{ .left = 0, .top = 0, .right = 1, .bottom = 1 } else .full(target.physW(), target.physH());
                    sdl.SDL_SetGPUScissor(pass, &.{ .x = full.left, .y = full.top, .w = full.right - full.left, .h = full.bottom - full.top });
                    draws += drawer.drawComposite(cmd, pass.?, drawer.slotIndex(slot), target, pipelines, drawer.post_draws.items[run.first]);
                    active_pipeline = null;
                    active_clip = null;
                    active_texture = null;
                    shared_stale = true;
                    vertex_stale = true;
                    continue;
                }
                if (run.light_apply) {
                    const full: batch.Clip = .full(target.physW(), target.physH());
                    sdl.SDL_SetGPUScissor(pass, &.{ .x = full.left, .y = full.top, .w = full.right - full.left, .h = full.bottom - full.top });
                    draws += drawer.drawLightApply(pass.?, pipelines);
                    active_pipeline = null;
                    active_clip = null;
                    active_texture = null;
                    shared_stale = true;
                    vertex_stale = true;
                    continue;
                }
                if (run.external) {
                    const layer = drawer.external_draws.items[run.first];
                    const full: batch.Clip = if (target.scratch) .{ .left = 0, .top = 0, .right = 1, .bottom = 1 } else .full(target.physW(), target.physH());
                    sdl.SDL_SetGPUScissor(pass, &.{ .x = full.left, .y = full.top, .w = full.right - full.left, .h = full.bottom - full.top });
                    draws += layer.vtable.draw(layer.owner, cmd, pass.?, layer.layer, target.format) catch |err| failed: {
                        if (!drawer.logged_external) {
                            drawer.logged_external = true;
                            hostlog.line(.warn, "GabKit external layer not drawn: %s", .{hostlog.errorText(err).ptr});
                        }
                        break :failed 0;
                    };
                    active_pipeline = null;
                    active_clip = null;
                    active_texture = null;
                    shared_stale = true;
                    vertex_stale = true;
                    continue;
                }
                const material: Material = drawer.frame_materials.items[run.material];
                // A material under a soft mask (a UI node's) has its own masked variant; `uiMaterialQuad` checked it exists.
                const masked_material = material.id != .default and run.mask[0] != 0;
                const masked = if (material.id == .default) pipelines.maskedFor(run) else null;
                const p = if (masked_material) pipelines.maskedMaterialFor(run, material.id) else if (material.id != .default) pipelines.forMaterial(run, material.id) else masked orelse pipelines.forRun(run);
                var occluded_indices: u32 = 0;
                if (with_lights and run.light) if (occlusion) |o| {
                    const first_vertex = @as(usize, @intCast(run.base_vertex)) + @as(usize, run.first) / 6 * 4;
                    const first_row: u32 = @intFromFloat(drawer.batch.vertices[first_vertex].glyph.mode[2]);
                    occluded_indices = @min(run.count, (o.rows -| first_row) * 6);
                };
                const map = if (occluded_indices != 0) occlusion else null;
                const selected_pipe = if (map != null)
                    drawer.light_hooks.occluded[drawer.light_hooks.frame.light.format_slot].?
                else
                    p;
                if (active_pipeline != selected_pipe) {
                    sdl.SDL_BindGPUGraphicsPipeline(pass, selected_pipe);
                    if (map) |o| {
                        const shape: [4]i32 = .{ o.columns, o.rows, o.filter_radius, @bitCast(o.empty_rows) };
                        sdl.SDL_PushGPUFragmentUniformData(cmd, 0, &shape, @sizeOf(@TypeOf(shape)));
                        sdl.SDL_BindGPUFragmentSamplers(pass, 0, &.{ .texture = o.texture, .sampler = drawer.samplers[0] }, 1);
                    }
                    active_pipeline = selected_pipe;
                    active_texture = null;
                }
                if (!std.meta.eql(active_clip, @as(?batch.Clip, clip))) {
                    const rect = target.scissor(clip);
                    sdl.SDL_SetGPUScissor(pass, &.{
                        .x = rect.left,
                        .y = rect.top,
                        .w = rect.right - rect.left,
                        .h = rect.bottom - rect.top,
                    });
                    active_clip = clip;
                }
                const sampler: usize = @as(usize, @as(u8, switch (run.sample) {
                    .sprite_point, .glyph_point => 0,
                    .sprite_linear, .glyph_linear, .sprite_sharp => 1,
                    .sprite_mip_point => 2,
                    .sprite_mip_linear, .sprite_mip_sharp => 3,
                })) + @as(usize, if (run.wrap) 4 else 0);
                const aux = if (material.id == .default) null else if (material.texture) |t| drawer.resolve(t.handle) else drawer.solid.?.handle;
                if (masked != null or masked_material) {
                    drawer.bindMasked(cmd, pass.?, run, sampler, target, if (masked_material) aux else null);
                    // The next unmasked run binds its one sampler again.
                    active_texture = null;
                } else if (!run.light and !run.shape and (active_texture != run.texture or active_sampler != sampler)) {
                    sdl.SDL_BindGPUFragmentSamplers(pass, 0, &.{ .texture = drawer.resolve(run.texture), .sampler = drawer.samplers[sampler] }, 1);
                    active_texture = run.texture;
                    active_sampler = sampler;
                }
                if (material.id != .default) {
                    // Parameter block (fragment set 3) and the second sampler, rebound with every material run (a masked one
                    // bound the sampler with the masks).
                    sdl.SDL_PushGPUFragmentUniformData(cmd, 0, &material.params, @sizeOf(@TypeOf(material.params)));
                    // Nearest and unmipped whatever the sprite's filter: a LUT or noise texture is looked up by index, not filtered.
                    if (!masked_material) sdl.SDL_BindGPUFragmentSamplers(pass, 1, &.{ .texture = aux.?, .sampler = drawer.samplers[0] }, 1);
                }
                if (run.particles) {
                    drawParticles(cmd, pass, slot, target, drawer.particle_draws.items[run.first]);
                    shared_stale = true;
                } else if (run.instanced) {
                    drawInstanced(cmd, pass, slot, target, drawer.sprite_draws.items[run.first]);
                    shared_stale = true;
                } else {
                    if (shared_stale) {
                        sdl.SDL_PushGPUVertexUniformData(cmd, 0, &transform, @sizeOf(@TypeOf(transform)));
                        sdl.SDL_BindGPUVertexStorageBuffers(pass, 0, &slot.paint.buffer, 1);
                        shared_stale = false;
                    }
                    if (vertex_stale) {
                        sdl.SDL_BindGPUVertexBuffers(pass, 0, &.{ .buffer = slot.vertices }, 1);
                        sdl.SDL_BindGPUIndexBuffer(pass, &.{ .buffer = drawer.index }, sdl.SDL_GPU_INDEXELEMENTSIZE_32BIT);
                        vertex_stale = false;
                    }
                    const count = if (map != null) occluded_indices else run.count;
                    sdl.SDL_DrawGPUIndexedPrimitives(pass, count, 1, run.first, run.base_vertex, 0);
                    if (count != run.count) {
                        // Only the run straddling the atlas budget needs a second draw.
                        sdl.SDL_BindGPUGraphicsPipeline(pass, p);
                        active_pipeline = p;
                        sdl.SDL_DrawGPUIndexedPrimitives(pass, run.count - count, 1, run.first + count, run.base_vertex, 0);
                        draws += 1;
                    }
                }
                draws += 1;
            }
        }
        if (with_lights) draws += drawer.drawLightContributors(cmd, pass.?, target, occlusion);
        return draws;
    }
};

/// Texture handles numbered by order of first use, so a digest never contains a pointer. A frame with more than 256
/// distinct textures numbers the rest 257.
const TextureOrdinals = struct {
    seen: [256]?*sdl.SDL_GPUTexture = @splat(null),

    fn of(t: *TextureOrdinals, handle: *sdl.SDL_GPUTexture) u64 {
        for (&t.seen, 1..) |*slot, ordinal| {
            if (slot.* == null) slot.* = handle;
            if (slot.* == handle) return ordinal;
        }
        return t.seen.len + 1;
    }
};

/// Order-sensitive 64-bit digest for `Drawer.frameDigest`; floats are quantized to absorb last-bit noise.
const Digest = struct {
    state: u64 = 0xcbf29ce484222325,

    fn add(d: *Digest, v: u64) void {
        d.state = (std.math.rotl(u64, d.state, 5) ^ v) *% 0x9e3779b97f4a7c15;
    }

    fn instance(d: *Digest, r: s3.Record, vat: bool) void {
        if (vat) {
            const unpacked = r.vatForDigest();
            d.value(unpacked.v, 1024);
            if (unpacked.flash[1] != 0) d.value(unpacked.flash, 1);
        } else d.value(r.v, 1024);
    }

    fn value(d: *Digest, v: anytype, comptime scale: f32) void {
        const T = @TypeOf(v);
        switch (@typeInfo(T)) {
            .float => {
                const scaled = @round(v * scale);
                d.add(if (std.math.isNan(scaled)) 0 else @bitCast(@as(i64, @intFromFloat(std.math.clamp(scaled, -1e15, 1e15)))));
            },
            .int => |info| d.add(if (info.signedness == .signed) @bitCast(@as(i64, v)) else v),
            .bool => d.add(@intFromBool(v)),
            .@"enum" => d.add(@backingInt(v)),
            .array => for (v) |item| d.value(item, scale),
            .@"struct" => inline for (@typeInfo(T).@"struct".field_names) |name| d.value(@field(v, name), scale),
            else => @compileError("Digest cannot hash " ++ @typeName(T)),
        }
    }

    fn material(d: *Digest, textures: *TextureOrdinals, m: Material) void {
        d.add(@as(u64, 0x6d6174) << 16 | @backingInt(m.id));
        d.add(m.pad);
        d.value(m.params, 1024);
        d.add(if (m.texture) |t| textures.of(t.handle) else 0);
    }

    fn final(d: Digest) u64 {
        var z = d.state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }
};

/// A drawer with no GPU behind it, for hermetic CPU-side checks and benchmarks. `prepare` runs the very code `render`
/// runs before it touches the GPU (`Drawer.prepareCpu`: glyph queueing, atlas bookkeeping, geometry batching, UI
/// prefix caching, paint revisions, clip resolution) and counts the draws `encodeFrame` would issue. Every texture
/// handle is a placeholder that nothing dereferences, and the wrapper exposes nothing that would hand one to SDL.
pub const HeadlessDrawer = struct {
    /// The drawer the CPU half runs on. Never call its GPU methods (`render`, `present`, `wait`, loaders): the
    /// device behind it does not exist, and they assert it.
    inner: Drawer,

    pub fn init(a: std.mem.Allocator, options: Options) !HeadlessDrawer {
        return initWith(a, options, .{});
    }

    /// `init` with the device options a game would pass to `Device.initWith`: the fake device supports clip distance when `wading_clip` asks.
    pub fn initWith(a: std.mem.Allocator, options: Options, device_options: Device.Options) !HeadlessDrawer {
        const fake: Device = .{ .handle = @ptrFromInt(0x1000), .metal = false, .max_array_layers = 2048, .max_compute_threads = 0, .clip_distance = device_options.wading_clip };
        var drawer = try Drawer.initCpu(a, fake, options);
        drawer.headless = true;
        drawer.scene.headless = true;
        drawer.solid = drawer.headlessTexture(1, 1);
        drawer.solid_array = drawer.headlessTexture(1, 1);
        return .{ .inner = drawer };
    }

    pub fn deinit(h: *HeadlessDrawer) void {
        h.inner.deinit();
    }

    /// `Drawer.enableMaterials` without the pipelines: materials batch and digest like on the GPU path.
    pub fn enableMaterials(h: *HeadlessDrawer) !void {
        try h.inner.enableMaterials();
    }

    /// `Drawer.enableSharp` without the pipelines.
    pub fn enableSharp(h: *HeadlessDrawer) !void {
        try h.inner.enableSharp();
    }

    /// `Drawer.enableShapes` without the pipeline.
    pub fn enableShapes(h: *HeadlessDrawer) !void {
        try h.inner.enableShapes();
    }

    pub fn registerMaterial(h: *HeadlessDrawer, desc: MaterialDesc) !MaterialId {
        return h.inner.registerMaterial(desc);
    }

    /// `Drawer.enablePost` without the pipelines and targets: post passes and runs batch and digest like on the GPU path.
    pub fn enablePost(h: *HeadlessDrawer, config: PostConfig) !void {
        try h.inner.enablePost(config);
    }

    pub fn setPostConfig(h: *HeadlessDrawer, config: PostConfig) !void {
        try h.inner.setPostConfig(config);
    }

    /// `Drawer.enableLighting` without the pipelines and targets: light passes and runs batch and digest like on the GPU path.
    pub fn enableLighting(h: *HeadlessDrawer, config: LightConfig) !void {
        try h.inner.enableLighting(config);
    }

    pub fn setLightConfig(h: *HeadlessDrawer, config: LightConfig) !void {
        try h.inner.setLightConfig(config);
    }

    pub fn prepareLightContributor(h: *HeadlessDrawer, item: LightContributor, hint: hooklight.PrepareHint) !void {
        return h.inner.prepareLightContributor(item, hint);
    }

    pub fn releaseLightContributor(h: *HeadlessDrawer, owner: *anyopaque) void {
        h.inner.releaseLightContributor(owner);
    }

    /// `Drawer.loadMesh` without the buffers: the CPU draw-list code runs on the mesh's bounds and materials.
    pub fn loadMesh(h: *HeadlessDrawer, bytes: []const u8, resolver: ?s3.TextureResolver) !MeshId {
        return h.inner.loadMesh(bytes, resolver);
    }

    pub fn unloadMesh(h: *HeadlessDrawer, id: MeshId) void {
        h.inner.unloadMesh(id);
    }

    pub fn loadVat(h: *HeadlessDrawer, mesh: MeshId, bytes: []const u8) !VatId {
        return h.inner.loadVat(mesh, bytes);
    }

    pub fn unloadVat(h: *HeadlessDrawer, id: VatId) void {
        h.inner.unloadVat(id);
    }

    pub fn vatClipCount(h: *const HeadlessDrawer, id: VatId) u32 {
        return h.inner.vatClipCount(id);
    }

    pub fn setSkinMargin(h: *HeadlessDrawer, id: MeshId, metres: f32) void {
        h.inner.setSkinMargin(id, metres);
    }

    pub fn setMeshPorosity(h: *HeadlessDrawer, id: MeshId, porosity: f32) void {
        h.inner.setMeshPorosity(id, porosity);
    }

    pub fn setView3d(h: *HeadlessDrawer, id: u16, view: ?View3d) !void {
        try h.inner.setView3d(id, view);
    }

    /// `Drawer.scene3dStats` of the last `prepare`.
    pub fn scene3dStats(h: *const HeadlessDrawer) Scene3dStats {
        return h.inner.scene3dStats();
    }

    /// The last prepared frame's 3D draw list: scenes, draws and instance records.
    pub fn scene3dCounts(h: *const HeadlessDrawer) struct { scenes: usize, draws: usize, records: usize, billboard_vertices: usize } {
        const state = &h.inner.scene;
        return .{ .scenes = state.scenes.items.len, .draws = state.draws.items.len, .records = state.records.items.len, .billboard_vertices = state.vertices.items.len };
    }

    /// A placeholder texture of this size; each call returns a distinct handle.
    pub fn texture(self: *HeadlessDrawer, w: u32, h: u32) Texture {
        return self.inner.headlessTexture(w, h);
    }

    /// The CPU half of `Drawer.render` for a `width` x `height` target. The frame counts as submitted.
    pub fn prepare(h: *HeadlessDrawer, width: u32, height: u32, frame: Frame) !Stats {
        const drawer = &h.inner;
        try drawer.queueFrameText(frame.text);
        errdefer drawer.prefix = null;
        errdefer for (&drawer.arrays) |*array| array.rollback();
        const cpu = try drawer.prepareCpu(.{ .width = width, .height = height }, frame);
        const stats: Stats = .{
            .quads = drawer.quadCount(),
            .draws = drawer.countDraws(cpu.visible_prefix),
            .vertices = drawer.batch.used,
            .passes = drawer.countPasses(),
            .instances = @as(usize, drawer.instance_count) + drawer.particle_count,
            .atlas_pages = drawer.atlasPages(),
            .material_switches = drawer.countMaterialSwitches(cpu.visible_prefix),
            .particle_material_fallbacks = drawer.particle_fallbacks,
            .post_passes = drawer.countPostPasses(),
            .light_passes = drawer.countLightPasses(),
            .lights = drawer.lightsDrawn(),
            .lights_dropped = if (drawer.light_frame) |lit| lit.dropped else 0,
            .light_contributors_skipped = drawer.light_hooks.frame.skipped,
            .shadow_occluders_dropped = drawer.light_hooks.frame.shadow_drops.occluders,
            .shadow_segments_dropped = drawer.light_hooks.frame.shadow_drops.segments,
            // What a GPU frame would count as skipped before encoding (an unregistered, declining or failing override); a draw that gives up is GPU-only.
            .composite_overrides_skipped = drawer.comp_refused,
            // The frame effects that accepted: what a GPU frame would try to draw.
            .frame_effects = drawer.ffx_list.items.len,
        };
        drawer.commitCpu();
        return stats;
    }

    /// See `Drawer.prepareComposite`: registers the owner (no GPU object exists to build).
    pub fn prepareComposite(h: *HeadlessDrawer, composite: Composite) !void {
        return h.inner.prepareComposite(composite, .{});
    }

    /// See `Drawer.prepareFrameEffect`: nothing to build on a headless drawer (the frame effects still accept and digest in `prepare`).
    pub fn prepareFrameEffect(h: *HeadlessDrawer, effect: FrameEffect, hint: FrameHint) !void {
        return h.inner.prepareFrameEffect(effect, hint);
    }

    /// See `Drawer.releaseFrameEffect`: nothing was built or remembered on a headless drawer (a no-op, safe to call for symmetry).
    pub fn releaseFrameEffect(h: *HeadlessDrawer, owner: *anyopaque) void {
        h.inner.releaseFrameEffect(owner);
    }

    /// See `Drawer.forgetEffect`: nothing was registered on a headless drawer (a no-op, safe to call for symmetry).
    pub fn forgetEffect(h: *HeadlessDrawer, owner: *anyopaque) void {
        h.inner.forgetEffect(owner);
    }

    /// See `Drawer.prepareSnapshot`: validates the slot and size; there is no texture to make.
    pub fn prepareSnapshot(h: *HeadlessDrawer, slot: usize, size: [2]u32) !void {
        return h.inner.prepareSnapshot(slot, size);
    }

    /// See `Drawer.captureFrame`: answers the same errors (a slot never prepared is `error.SnapshotNotPrepared`); nothing is captured.
    pub fn captureFrame(h: *HeadlessDrawer, slot: usize) !void {
        return h.inner.captureFrame(slot);
    }

    /// See `Drawer.releaseSnapshot`.
    pub fn releaseSnapshot(h: *HeadlessDrawer, slot: usize) void {
        h.inner.releaseSnapshot(slot);
    }

    /// See `Drawer.addFormatListener`: registers the listener, which a headless drawer never notifies (it has no formats).
    pub fn addFormatListener(h: *HeadlessDrawer, listener: hook.FormatListener) !void {
        return h.inner.addFormatListener(listener);
    }

    /// See `Drawer.removeFormatListener`.
    pub fn removeFormatListener(h: *HeadlessDrawer, owner: *anyopaque) void {
        h.inner.removeFormatListener(owner);
    }

    /// See `Drawer.releaseComposite`.
    pub fn releaseComposite(h: *HeadlessDrawer, owner: *anyopaque) void {
        h.inner.releaseComposite(owner);
    }

    /// See `Drawer.frameDigest`.
    pub fn digest(h: *const HeadlessDrawer) u64 {
        return h.inner.frameDigest();
    }
};

fn layerUniform(target: Target, layer: anytype, flash: draw.Color, base: u32) SpriteUniform {
    const sheet = layer.sheet;
    return .{
        .view = .{ 2 / @as(f32, @floatFromInt(target.width)), -2 / @as(f32, @floatFromInt(target.height)), layer.origin[0], layer.origin[1] },
        .sheet = .{ layer.scale, 1 / @as(f32, @floatFromInt(sheet.texture.width)), 1 / @as(f32, @floatFromInt(sheet.texture.height)), if (@hasField(@TypeOf(layer), "material")) @floatFromInt(layer.material.pad) else 0 },
        .tint = color(layer.tint),
        .flash = color(flash),
        .counts = .{
            base,
            sheet.region_count,
            // Same codes as Batch.quad gives sprites in `layer_and_slot`.
            switch (layer.blend) {
                .straight_alpha => 1,
                .additive => 2,
                .additive_premultiplied => 3,
                else => 0,
            },
            @intFromBool(layer.snap),
        },
    };
}

fn drawInstanced(cmd: *sdl.SDL_GPUCommandBuffer, pass: ?*sdl.SDL_GPURenderPass, slot: *const Slot, target: Target, sprites: SpriteDraw) void {
    const layer = sprites.layer;
    const uniform = layerUniform(target, layer, layer.flash, sprites.base);
    const buffers = [2]?*sdl.SDL_GPUBuffer{ layer.sheet.regions, slot.instances.buffer };
    sdl.SDL_BindGPUVertexStorageBuffers(pass, 0, &buffers, buffers.len);
    sdl.SDL_PushGPUVertexUniformData(cmd, 0, &uniform, @sizeOf(SpriteUniform));
    sdl.SDL_DrawGPUPrimitives(pass, @intCast(layer.instances.len * 6), 1, 0, 0);
}

fn drawParticles(cmd: *sdl.SDL_GPUCommandBuffer, pass: ?*sdl.SDL_GPURenderPass, slot: *const Slot, target: Target, particles: ParticleDraw) void {
    const layer = particles.layer;
    const uniform = layerUniform(target, layer, .{ .r = 0, .g = 0, .b = 0, .a = 0 }, particles.base);
    const buffers = [2]?*sdl.SDL_GPUBuffer{ layer.sheet.regions, slot.particles.buffer };
    sdl.SDL_BindGPUVertexStorageBuffers(pass, 0, &buffers, buffers.len);
    sdl.SDL_PushGPUVertexUniformData(cmd, 0, &uniform, @sizeOf(SpriteUniform));
    sdl.SDL_DrawGPUPrimitives(pass, @intCast(layer.instances.len * 6), 1, 0, 0);
}

fn isTranslation(entry: draw.PaintEntry) bool {
    return entry.x[0] == 1 and entry.x[1] == 0 and entry.y[0] == 0 and entry.y[1] == 1;
}

fn outside(run: batch.Run, clip: batch.Clip, entry: draw.PaintEntry) bool {
    if (!isTranslation(entry)) return false;
    return run.bounds[0] + entry.x[2] >= @as(f32, @floatFromInt(clip.right)) or
        run.bounds[1] + entry.y[2] >= @as(f32, @floatFromInt(clip.bottom)) or
        run.bounds[2] + entry.x[2] <= @as(f32, @floatFromInt(clip.left)) or
        run.bounds[3] + entry.y[2] <= @as(f32, @floatFromInt(clip.top));
}

fn generateMips(device: Device, cmd: *sdl.SDL_GPUCommandBuffer, texture: *sdl.SDL_GPUTexture, w: u32, h: u32, levels: u32, layers: u32) void {
    const last: u5 = @intCast(levels - 1);
    if (device.metal or (@min(w, h) >> last) != 0) {
        sdl.SDL_GenerateMipmapsForGPUTexture(cmd, texture);
        return;
    }

    // SDL 3.4.20's Vulkan generator shifts both axes without clamping the shorter axis to 1.
    for (0..layers) |layer| {
        var source: sdl.SDL_GPUBlitRegion = .{ .texture = texture, .layer_or_depth_plane = @intCast(layer), .w = w, .h = h };
        for (1..levels) |level| {
            const dest: sdl.SDL_GPUBlitRegion = .{
                .texture = texture,
                .mip_level = @intCast(level),
                .layer_or_depth_plane = source.layer_or_depth_plane,
                .w = @max(1, source.w / 2),
                .h = @max(1, source.h / 2),
            };
            sdl.SDL_BlitGPUTexture(cmd, &.{ .source = source, .destination = dest, .load_op = sdl.SDL_GPU_LOADOP_DONT_CARE, .filter = sdl.SDL_GPU_FILTER_LINEAR });
            source = dest;
        }
    }
}

/// Whether a tiled sprite can draw: finite repeats and scroll, the source covers the whole texture (the sampler
/// wraps at the texture's edge, not a region's) and there is no material (its shader clamps to the region).
fn tileFits(s: Sprite) bool {
    for (s.tile.repeat ++ s.tile.scroll) |v| if (!std.math.isFinite(v)) return false;
    if (if (s.material) |m| m.id != .default else false) return false;
    const whole_x = @min(s.src.x, s.src.x + s.src.w) == 0 and @abs(s.src.w) == @as(f32, @floatFromInt(s.texture.width));
    const whole_y = @min(s.src.y, s.src.y + s.src.h) == 0 and @abs(s.src.h) == @as(f32, @floatFromInt(s.texture.height));
    return whole_x and whole_y;
}

fn spriteSample(filter: ?Filter, default: batch.Sample) batch.Sample {
    return switch (filter orelse return default) {
        .point => .sprite_point,
        .linear => .sprite_linear,
        .sharp => .sprite_sharp,
    };
}

fn spriteSampleFor(texture: Texture, filter: ?Filter, default: batch.Sample) batch.Sample {
    const base = spriteSample(filter, default);
    if (!texture.mips) return base;
    return switch (base) {
        .sprite_linear => .sprite_mip_linear,
        .sprite_sharp => .sprite_mip_sharp,
        else => .sprite_mip_point,
    };
}

fn lookup(textures: []const ?Texture, id: draw.TextureId) !Texture {
    if (id >= textures.len) return error.BadTextureId;
    return textures[id] orelse error.BadTextureId;
}

fn color(c: draw.Color) [4]f32 {
    return .{
        @as(f32, @floatFromInt(c.r)) / 255, @as(f32, @floatFromInt(c.g)) / 255,
        @as(f32, @floatFromInt(c.b)) / 255, @as(f32, @floatFromInt(c.a)) / 255,
    };
}

fn buffer(device: Device, usage: sdl.SDL_GPUBufferUsageFlags, bytes: u32) !*sdl.SDL_GPUBuffer {
    return sdl.SDL_CreateGPUBuffer(device.handle, &.{ .usage = usage, .size = bytes }) orelse error.BufferCreation;
}

fn rgbaBytes(w: u32, h: u32) !u32 {
    if (w == 0 or h == 0 or w > max_dimension or h > max_dimension) return error.InvalidTextureSize;
    return std.math.mul(u32, try std.math.mul(u32, w, h), 4);
}

fn rgbaArrayBytes(w: u32, h: u32, layers: u32) !u32 {
    return std.math.mul(u32, try rgbaBytes(w, h), layers);
}

pub const Offscreen = struct {
    device: Device,
    texture: *sdl.SDL_GPUTexture,
    width: u32,
    height: u32,
    download: ?*sdl.SDL_GPUTransferBuffer = null,

    /// The new target starts transparent black, so a first pass that loads (`clear = null`) or a sampler
    /// never sees undefined memory (Vulkan and Metal leave fresh images undefined; drivers may recycle them).
    pub fn init(device: Device, w: u32, h: u32) !Offscreen {
        _ = try rgbaBytes(w, h);
        const texture = try device.image(w, h, 1, dev.rgba, sdl.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | sdl.SDL_GPU_TEXTUREUSAGE_SAMPLER, false);
        errdefer sdl.SDL_ReleaseGPUTexture(device.handle, texture);
        const cmd = try device.command();
        const pass = sdl.SDL_BeginGPURenderPass(cmd, &.{
            .texture = texture,
            .load_op = sdl.SDL_GPU_LOADOP_CLEAR,
            .store_op = sdl.SDL_GPU_STOREOP_STORE,
            .clear_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        }, 1, null) orelse {
            _ = sdl.SDL_CancelGPUCommandBuffer(cmd);
            return error.GpuSubmit;
        };
        sdl.SDL_EndGPURenderPass(pass);
        if (!device.submit(cmd)) return error.GpuSubmit;
        return .{ .device = device, .texture = texture, .width = w, .height = h };
    }

    /// Borrow the color attachment as a sprite texture for a drawer on the same device.
    /// The Offscreen still owns the attachment.
    pub fn asTexture(target: Offscreen) Texture {
        return .{ .handle = target.texture, .width = target.width, .height = target.height, .owner = target.device.handle };
    }

    pub fn deinit(target: Offscreen) void {
        if (target.download) |handle| sdl.SDL_ReleaseGPUTransferBuffer(target.device.handle, handle);
        sdl.SDL_ReleaseGPUTexture(target.device.handle, target.texture);
    }

    pub fn readRgba(target: *Offscreen, output: []u8) !void {
        const size = try rgbaBytes(target.width, target.height);
        if (output.len != size) return error.InvalidReadbackSize;
        const device = target.device;
        if (target.download == null) target.download = try device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_DOWNLOAD, size);
        const cmd = try device.command();
        const pass = sdl.SDL_BeginGPUCopyPass(cmd);
        sdl.SDL_DownloadFromGPUTexture(pass, &.{ .texture = target.texture, .w = target.width, .h = target.height, .d = 1 }, &.{ .transfer_buffer = target.download });
        sdl.SDL_EndGPUCopyPass(pass);
        const fence = device.submitFenced(cmd) orelse return error.GpuSubmit;
        defer sdl.SDL_ReleaseGPUFence(device.handle, fence);
        if (!device.waitFence(fence)) return error.GpuWait;
        const raw = sdl.SDL_MapGPUTransferBuffer(device.handle, target.download, false) orelse return error.TransferMap;
        defer sdl.SDL_UnmapGPUTransferBuffer(device.handle, target.download);
        const pixels: [*]const u8 = @ptrCast(raw);
        @memcpy(output, pixels[0..size]);
    }

    pub fn writePng(target: *Offscreen, a: std.mem.Allocator, path: [:0]const u8) !void {
        const pixels = try a.alloc(u8, try rgbaBytes(target.width, target.height));
        defer a.free(pixels);
        try target.readRgba(pixels);
        for (0..pixels.len / 4) |i| pixels[i * 4 + 3] = 255;
        const surface = sdl.SDL_CreateSurfaceFrom(@intCast(target.width), @intCast(target.height), sdl.SDL_PIXELFORMAT_RGBA32, pixels.ptr, @intCast(target.width * 4)) orelse return error.PngSurface;
        defer sdl.SDL_DestroySurface(surface);
        if (!sdl.SDL_SavePNG(surface, path)) return error.PngEncode;
    }
};

test {
    _ = image;
    _ = atlas;
    _ = sprite_write;
    _ = @import("ui_materials.zig");
}

test "trim releases the per-slot storage buffers and a headless drawer holds none" {
    const fake: Device = .{ .handle = @ptrFromInt(0x1000), .metal = false, .max_array_layers = 2048, .max_compute_threads = 0, .clip_distance = false };
    // Null handles: nothing for SDL to release, so only the bookkeeping is checked.
    var storage: StorageBuffer = .{ .capacity = 64 };
    try std.testing.expectEqual(@as(usize, 2 * 64 * 32), storage.trim(fake, 32));
    try std.testing.expectEqual(@as(usize, 0), storage.capacity);
    try std.testing.expectEqual(@as(usize, 0), storage.trim(fake, 32));
    var h = try HeadlessDrawer.init(std.testing.allocator, .{});
    defer h.deinit();
    try std.testing.expectEqual(@as(usize, 0), h.inner.trim());
}
