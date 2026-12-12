pub const sdl = @import("sdl");
pub const ui = @import("gk_ui");
pub const text = @import("gk_ui_text");
pub const input = @import("gk_ui_policy").input;
pub const safe_area = @import("gk_ui_policy").safe_area;
pub const assets = @import("src/assets.zig");
pub const asset_pack = @import("src/asset_pack.zig");
pub const crash = @import("src/crash.zig");
/// The device's clocks as a `gk_clock.Sample`, raised as `Event.clock` by `Config.clock` (docs/clock.md).
pub const device_clock = @import("src/device_clock.zig");
/// The host's own log lines and `errorText`; a hardened build links none of their text (docs/host.md "Hardened builds").
pub const log = @import("src/log.zig");
pub const watchdog = @import("src/watchdog.zig");
pub const share = @import("src/share.zig");
pub const keyboard = @import("src/keyboard.zig");
/// Back-gesture strips and system gesture exclusion (docs/host.md "System bars, cutout and gesture exclusion").
pub const gestures = @import("src/gestures.zig");
/// Battery, thermal status and the frame cap (docs/host.md "Device power and thermal").
pub const power = @import("src/power.zig");
/// How the main process ended since the last launch, from `ApplicationExitInfo` on Android 11 and newer (docs/analytics.md "Vendor kills and ANRs").
pub const exit_info = @import("src/exit_info.zig");
/// Android surface scale: smaller window buffers that the display scales up (docs/host.md "Surface scale").
pub const surface = @import("src/surface.zig");
/// Vibration: `play(id)` and `oneShot` (docs/host.md "Haptics").
pub const haptics = @import("src/haptics.zig");
/// The player's accessibility settings: reduced motion from Android and iOS, with an override for games and desktop (docs/host.md "Reduced motion").
pub const accessibility = @import("src/accessibility.zig");
/// Plays the sound and haptic cues clip keys raise (docs/ui-stack.md "Cue keys").
pub const ui_cues = @import("src/ui_cues.zig");
/// Gamepads: SDL gamepad events as slots, buttons, sticks and triggers, and `Navigator` for moving the UI focus by pad or
/// arrow keys (docs/host.md "Gamepads").
pub const pad = @import("src/pad.zig");
/// Online and metered state of the default network, as a hint (docs/host.md "Connectivity").
pub const connectivity = @import("src/connectivity.zig");
/// Local notifications: permission, scheduling and which notification opened the app (docs/host.md "Local notifications").
pub const notifications = @import("src/notifications.zig");
/// `host.openUrl(url)` opens an http or https page in the browser (docs/host.md "Local notifications", "Open a web page").
pub const openUrl = @import("src/open_url.zig").open;
/// The device's preferred languages, to pick the first launch's language (docs/loc.md "Choosing the first language").
pub const locale = @import("src/locale.zig");
/// Whether the player's own music is playing (docs/host.md "Audio focus").
pub const music = @import("src/music.zig");
/// The 2D camera and world view: `View2d` maps a canvas or a world to window pixels, `Camera2d` pans, zooms, shakes and punches it
/// (docs/host.md "2D camera and world view").
pub const view2d = @import("src/gpu/view2d.zig");
pub const View2d = view2d.View2d;
pub const Camera2d = view2d.Camera2d;
/// World-anchored floating text and damage numbers (docs/host.md "World text").
pub const WorldText = @import("src/world_text.zig");

// Lazy analysis would skip the Android-only bodies in every build that does not call them; `zig build cross` must compile them.
comptime {
    if (@import("builtin").abi.isAndroid()) {
        _ = &connectivity.Tracker.start;
        _ = &connectivity.Tracker.stop;
        _ = &connectivity.Tracker.poll;
        _ = &notifications.Notifications.start;
        _ = &notifications.Notifications.requestPermission;
        _ = &notifications.Notifications.defineChannel;
        _ = &notifications.Notifications.schedule;
        _ = &notifications.Notifications.cancel;
        _ = &notifications.Notifications.cancelAll;
        _ = &notifications.Notifications.poll;
        _ = &music.noteWillEnterForeground;
    }
}
pub const code_cache_android = @import("src/code_cache_android.zig");
/// Phone presets of `--gk-device` (docs/host.md "Fake safe area and device presets").
pub const device_presets = @import("src/device_presets.zig");
pub const app = @import("src/app.zig");
/// The engine App and plugin contract: a game declares a World, `start`, `tick` and `draw`, and plugins hold the engine's state (docs/engine.md).
pub const engine = @import("src/engine/engine.zig");
/// Agents: scripted runs (`--gk-script`, `--gk-headless`, recording) and live control (`--gk-listen`, `gk-ctl`); see
/// docs/host.md "Agent control".
pub const agent = @import("src/agent/agent.zig");
pub const devtools = @import("src/devtools/dev.zig");
pub const console = devtools.console;
pub const tune = @import("src/devtools/tune.zig");
pub const audio = @import("src/audio.zig");
/// Store, ads and identity glue (docs/host.md "Store, ads and identity"): Play Billing / StoreKit 2 / fake store for
/// `gk_store`, AppLovin MAX / fake ads, Play Games and Game Center identity and secure credential storage for `gk_auth`.
pub const gk_store = @import("gk_store");
pub const gk_auth = @import("gk_auth");
pub const glue_wire = @import("src/glue_wire.zig");
pub const store = @import("src/store.zig");
pub const ads = @import("src/ads.zig");
pub const credentials = @import("src/credentials.zig");
pub const identity = @import("src/identity.zig");
pub const analytics = @import("src/analytics.zig");
pub const firebase = @import("src/firebase.zig");
/// The Effekseer binding exists only when the host is built with `.effekseer = true` (docs/host.md "Effects").
pub const efk = if (@import("host_options").effekseer)
    @import("src/efk/root.zig")
else
    @compileError("Effekseer is disabled; build the host with .effekseer = true (zig build -Deffekseer=true)");
pub const particles = @import("src/particles.zig");
/// Hot reload of `.ui.zon` sources while a game runs (docs/host.md "UI hot reload"); needs `-Dui-hot-reload`, on for Debug.
pub const ui_reload = @import("src/ui_reload.zig");
/// Hot reload of baked assets while a game runs (textures, sprite sheets, audio, config, loc) from a source watcher or a
/// `gk-ctl push` (docs/assets.md "Hot reload (A3)"); needs `-Dasset-hot-reload`, on for Debug.
pub const asset_reload = @import("src/asset_reload.zig");
/// Live shaders: edit a sprite material's GLSL and the running game follows within a second (docs/host.md "Live shaders");
/// compiled in with live control (`host.devtools.enabled`), so Debug builds only by default.
pub const shader_reload = @import("src/shader_reload.zig");
pub const image = @import("src/gpu/image.zig");
pub const gpu = @import("src/gpu/drawer.zig");
/// Baked scenes on the host: `scene.Draw` turns a scene's meshes, sprites, lights and particles into draw rows (docs/scene.md).
pub const scene = @import("src/scene.zig");
/// Built-in cube, sphere and plane meshes as GKMS blobs (placeholders, tests, demos).
pub const shapes = @import("src/gpu/shapes.zig");
/// The headless 3D maths (`Camera`, `Mat4`, `Aabb`, ...) and the GKMS mesh format, as `Layer.scene3d` and `Drawer.loadMesh` take them.
pub const scene3d = @import("gk_scene3d");
pub const mesh = @import("gk_mesh");
/// Frame profiler: CPU scopes, counters, GPU time approximation and an overlay; docs/host.md "Frame profiler".
pub const profiler = @import("src/profiler.zig");

/// The built-in shader `name`, a declaration of `shaders`: the embedded pair at compile time, or in a live build (`shader_reload`) the
/// reloaded one. Every built-in pipeline is made through it.
pub const builtinShader = @import("src/gpu/builtin_shaders.zig").builtinShader;

pub const shaders = struct {
    pub const vertex = .{ @embedFile("shaders/quad.vert.spv"), @embedFile("shaders/quad.vert.msl") };
    pub const sprite_straight = .{ @embedFile("shaders/sprite-straight.frag.spv"), @embedFile("shaders/sprite-straight.frag.msl") };
    pub const sprite = .{ @embedFile("shaders/sprite.frag.spv"), @embedFile("shaders/sprite.frag.msl") };
    pub const sprite_array = .{ @embedFile("shaders/sprite-array.frag.spv"), @embedFile("shaders/sprite-array.frag.msl") };
    pub const sprite_straight_array = .{ @embedFile("shaders/sprite-straight-array.frag.spv"), @embedFile("shaders/sprite-straight-array.frag.msl") };
    /// `Filter.sharp` variants of `sprite`, `sprite_array`, `sprite_straight` and `sprite_straight_array` (shaders/sprite-sharp.glsl).
    pub const sprite_sharp = .{ @embedFile("shaders/sprite-sharp.frag.spv"), @embedFile("shaders/sprite-sharp.frag.msl") };
    pub const sprite_sharp_array = .{ @embedFile("shaders/sprite-sharp-array.frag.spv"), @embedFile("shaders/sprite-sharp-array.frag.msl") };
    pub const sprite_straight_sharp = .{ @embedFile("shaders/sprite-straight-sharp.frag.spv"), @embedFile("shaders/sprite-straight-sharp.frag.msl") };
    pub const sprite_straight_sharp_array = .{ @embedFile("shaders/sprite-straight-sharp-array.frag.spv"), @embedFile("shaders/sprite-straight-sharp-array.frag.msl") };
    pub const vertex_material = .{ @embedFile("shaders/quad-material.vert.spv"), @embedFile("shaders/quad-material.vert.msl") };
    pub const sprite_instanced_material = .{ @embedFile("shaders/sprite-instanced-material.vert.spv"), @embedFile("shaders/sprite-instanced-material.vert.msl") };
    pub const sprite_instanced = .{ @embedFile("shaders/sprite-instanced.vert.spv"), @embedFile("shaders/sprite-instanced.vert.msl") };
    /// `sprite_particle` with the sprite-material varyings, the padding and the per-instance weight (`ParticleLayer.material`).
    pub const sprite_particle_material = .{ @embedFile("shaders/sprite-particle-material.vert.spv"), @embedFile("shaders/sprite-particle-material.vert.msl") };
    pub const sprite_particle = .{ @embedFile("shaders/sprite-particle.vert.spv"), @embedFile("shaders/sprite-particle.vert.msl") };
    pub const glyph = .{ @embedFile("shaders/glyph.frag.spv"), @embedFile("shaders/glyph.frag.msl") };
    /// Soft-mask variants of `sprite_straight`, `sprite_straight_array` and `glyph` (shaders/mask.glsl).
    pub const sprite_mask = .{ @embedFile("shaders/sprite-mask.frag.spv"), @embedFile("shaders/sprite-mask.frag.msl") };
    pub const sprite_mask_array = .{ @embedFile("shaders/sprite-mask-array.frag.spv"), @embedFile("shaders/sprite-mask-array.frag.msl") };
    /// `sprite_mask` for particle runs: array texture, premultiplied-over or additive (`sprite_mask_array` is the straight one).
    pub const sprite_mask_shared = .{ @embedFile("shaders/sprite-mask-shared.frag.spv"), @embedFile("shaders/sprite-mask-shared.frag.msl") };
    /// `sprite_mask_shared` for a 2D texture (a UI 3D view): premultiplied-over, the coverage scaling every channel.
    pub const sprite_mask_premul = .{ @embedFile("shaders/sprite-mask-premul.frag.spv"), @embedFile("shaders/sprite-mask-premul.frag.msl") };
    pub const glyph_mask = .{ @embedFile("shaders/glyph-mask.frag.spv"), @embedFile("shaders/glyph-mask.frag.msl") };
    /// Post-processing (docs/host.md "Render targets and post-processing"): the fullscreen triangle, the bloom
    /// downsample (plain and with the threshold prefilter), the additive bloom upsample and the fused composite.
    pub const post_vertex = .{ @embedFile("shaders/post.vert.spv"), @embedFile("shaders/post.vert.msl") };
    pub const post_down = .{ @embedFile("shaders/post-down.frag.spv"), @embedFile("shaders/post-down.frag.msl") };
    pub const post_down_first = .{ @embedFile("shaders/post-down-first.frag.spv"), @embedFile("shaders/post-down-first.frag.msl") };
    pub const post_down_first_hdr = .{ @embedFile("shaders/post-down-first-hdr.frag.spv"), @embedFile("shaders/post-down-first-hdr.frag.msl") };
    pub const post_up = .{ @embedFile("shaders/post-up.frag.spv"), @embedFile("shaders/post-up.frag.msl") };
    pub const post_composite = .{ @embedFile("shaders/post-composite.frag.spv"), @embedFile("shaders/post-composite.frag.msl") };
    /// The example composite override (`gpu.post_examples.ReinhardComposite`).
    pub const post_composite_reinhard = .{ @embedFile("shaders/post-composite-reinhard.frag.spv"), @embedFile("shaders/post-composite-reinhard.frag.msl") };
    /// The pixel-art upscale (sharp bilinear with the camera's sub-pixel shift) from the RGBA8 look target to the screen.
    pub const post_upscale = .{ @embedFile("shaders/post-upscale.frag.spv"), @embedFile("shaders/post-upscale.frag.msl") };
    pub const post_shockwave = .{ @embedFile("shaders/post-shockwave.frag.spv"), @embedFile("shaders/post-shockwave.frag.msl") };
    pub const post_rotate = .{ @embedFile("shaders/post-rotate.frag.spv"), @embedFile("shaders/post-rotate.frag.msl") };
    pub const post_copy = .{ @embedFile("shaders/post-copy.frag.spv"), @embedFile("shaders/post-copy.frag.msl") };
    /// The frame transition's edge wipe (`gpu.edgewipe_effect`): the live frame and a snapshot behind a moving edge, with a band and a shadow.
    pub const post_edgewipe = .{ @embedFile("shaders/post-edgewipe.frag.spv"), @embedFile("shaders/post-edgewipe.frag.msl") };
    pub const post_scanline = .{ @embedFile("shaders/post-scanline.frag.spv"), @embedFile("shaders/post-scanline.frag.msl") };
    /// 2D lighting (docs/host.md "2D lighting"): the point light's falloff quad and the multiply of the light target onto the world.
    pub const light_point = .{ @embedFile("shaders/light-point.frag.spv"), @embedFile("shaders/light-point.frag.msl") };
    pub const light_point_occluded = .{ @embedFile("shaders/light-point-occluded.frag.spv"), @embedFile("shaders/light-point-occluded.frag.msl") };
    pub const light_apply = .{ @embedFile("shaders/light-apply.frag.spv"), @embedFile("shaders/light-apply.frag.msl") };
    /// 2D shapes (docs/host.md "2D shapes"): the distance-field fragment shader behind the sprite vertex stage.
    pub const shape = .{ @embedFile("shaders/shape.frag.spv"), @embedFile("shaders/shape.frag.msl") };
    /// The 3D renderer (docs/3d.md "Renderer"): the metal-rough PBR mesh pass in its three alpha modes and the billboard pass.
    pub const pbr_vertex = .{ @embedFile("shaders/pbr.vert.spv"), @embedFile("shaders/pbr.vert.msl") };
    pub const pbr = .{ @embedFile("shaders/pbr.frag.spv"), @embedFile("shaders/pbr.frag.msl") };
    pub const pbr_mask = .{ @embedFile("shaders/pbr-mask.frag.spv"), @embedFile("shaders/pbr-mask.frag.msl") };
    pub const pbr_blend = .{ @embedFile("shaders/pbr-blend.frag.spv"), @embedFile("shaders/pbr-blend.frag.msl") };
    /// The same three with the clustered lights and the shadow lookups (docs/3d.md "Lights and shadows"), and the two depth-only
    /// shadow caster fragments (opaque, alpha mask).
    pub const pbr_lit = .{ @embedFile("shaders/pbr-lit.frag.spv"), @embedFile("shaders/pbr-lit.frag.msl") };
    pub const pbr_lit_mask = .{ @embedFile("shaders/pbr-lit-mask.frag.spv"), @embedFile("shaders/pbr-lit-mask.frag.msl") };
    pub const pbr_lit_blend = .{ @embedFile("shaders/pbr-lit-blend.frag.spv"), @embedFile("shaders/pbr-lit-blend.frag.msl") };
    pub const pbr_lit_slim = .{ @embedFile("shaders/pbr-lit-slim.frag.spv"), @embedFile("shaders/pbr-lit-slim.frag.msl") };
    pub const pbr_lit_slim_mask = .{ @embedFile("shaders/pbr-lit-slim-mask.frag.spv"), @embedFile("shaders/pbr-lit-slim-mask.frag.msl") };
    pub const pbr_lit_slim_blend = .{ @embedFile("shaders/pbr-lit-slim-blend.frag.spv"), @embedFile("shaders/pbr-lit-slim-blend.frag.msl") };
    pub const pbr_lit_slim_wet = .{ @embedFile("shaders/pbr-lit-slim-wet.frag.spv"), @embedFile("shaders/pbr-lit-slim-wet.frag.msl") };
    pub const pbr_lit_slim_wet_mask = .{ @embedFile("shaders/pbr-lit-slim-wet-mask.frag.spv"), @embedFile("shaders/pbr-lit-slim-wet-mask.frag.msl") };
    pub const pbr_lit_slim_wet_blend = .{ @embedFile("shaders/pbr-lit-slim-wet-blend.frag.spv"), @embedFile("shaders/pbr-lit-slim-wet-blend.frag.msl") };
    pub const shadow = .{ @embedFile("shaders/shadow.frag.spv"), @embedFile("shaders/shadow.frag.msl") };
    pub const shadow_mask = .{ @embedFile("shaders/shadow-mask.frag.spv"), @embedFile("shaders/shadow-mask.frag.msl") };
    /// The skinned and the vertex-animation-texture variants of `pbr_vertex` (docs/3d.md "GPU skinning", "VAT crowds").
    pub const pbr_skin_vertex = .{ @embedFile("shaders/pbr-skin.vert.spv"), @embedFile("shaders/pbr-skin.vert.msl") };
    pub const pbr_vat_vertex = .{ @embedFile("shaders/pbr-vat.vert.spv"), @embedFile("shaders/pbr-vat.vert.msl") };
    /// The same three with the wading clip's clip distance written (docs/3d.md "Wading clip"); `device.clip_distance` says whether the device runs them.
    pub const pbr_vertex_clip = .{ @embedFile("shaders/pbr-clip.vert.spv"), @embedFile("shaders/pbr-clip.vert.msl") };
    pub const pbr_skin_vertex_clip = .{ @embedFile("shaders/pbr-skin-clip.vert.spv"), @embedFile("shaders/pbr-skin-clip.vert.msl") };
    pub const pbr_vat_vertex_clip = .{ @embedFile("shaders/pbr-vat-clip.vert.spv"), @embedFile("shaders/pbr-vat-clip.vert.msl") };
    /// The outline and see-through silhouette passes (docs/3d.md "Outline and see-through silhouette"): one flat fragment shader, and a vertex stage for each of
    /// the static, skinned and VAT geometry, each with its wading-clip twin.
    pub const outline_vertex = .{ @embedFile("shaders/outline.vert.spv"), @embedFile("shaders/outline.vert.msl") };
    pub const outline_skin_vertex = .{ @embedFile("shaders/outline-skin.vert.spv"), @embedFile("shaders/outline-skin.vert.msl") };
    pub const outline_vat_vertex = .{ @embedFile("shaders/outline-vat.vert.spv"), @embedFile("shaders/outline-vat.vert.msl") };
    pub const outline_vertex_clip = .{ @embedFile("shaders/outline-clip.vert.spv"), @embedFile("shaders/outline-clip.vert.msl") };
    pub const outline_skin_vertex_clip = .{ @embedFile("shaders/outline-skin-clip.vert.spv"), @embedFile("shaders/outline-skin-clip.vert.msl") };
    pub const outline_vat_vertex_clip = .{ @embedFile("shaders/outline-vat-clip.vert.spv"), @embedFile("shaders/outline-vat-clip.vert.msl") };
    pub const outline = .{ @embedFile("shaders/outline.frag.spv"), @embedFile("shaders/outline.frag.msl") };
    /// Depth-only variants read the caster pool index from the instanced vertex stream.
    pub const shadow_vertex = .{ @embedFile("shaders/pbr-shadow.vert.spv"), @embedFile("shaders/pbr-shadow.vert.msl") };
    pub const shadow_vertex_clip = .{ @embedFile("shaders/pbr-shadow-clip.vert.spv"), @embedFile("shaders/pbr-shadow-clip.vert.msl") };
    pub const shadow_skin_vertex = .{ @embedFile("shaders/pbr-skin-shadow.vert.spv"), @embedFile("shaders/pbr-skin-shadow.vert.msl") };
    pub const shadow_skin_vertex_clip = .{ @embedFile("shaders/pbr-skin-shadow-clip.vert.spv"), @embedFile("shaders/pbr-skin-shadow-clip.vert.msl") };
    pub const shadow_vat_vertex = .{ @embedFile("shaders/pbr-vat-shadow.vert.spv"), @embedFile("shaders/pbr-vat-shadow.vert.msl") };
    pub const shadow_vat_vertex_clip = .{ @embedFile("shaders/pbr-vat-shadow-clip.vert.spv"), @embedFile("shaders/pbr-vat-shadow-clip.vert.msl") };
    pub const billboard_vertex = .{ @embedFile("shaders/billboard.vert.spv"), @embedFile("shaders/billboard.vert.msl") };
    pub const billboard = .{ @embedFile("shaders/billboard.frag.spv"), @embedFile("shaders/billboard.frag.msl") };
    pub const billboard_blend = .{ @embedFile("shaders/billboard-blend.frag.spv"), @embedFile("shaders/billboard-blend.frag.msl") };
    /// The fog variants (docs/3d.md "Volumetric fog"): the PBR and billboard fragments that apply the integrated fog volume, and the
    /// two compute passes that build it (inject and light the froxels, then integrate each column).
    pub const pbr_fog = .{ @embedFile("shaders/pbr-fog.frag.spv"), @embedFile("shaders/pbr-fog.frag.msl") };
    pub const pbr_fog_mask = .{ @embedFile("shaders/pbr-fog-mask.frag.spv"), @embedFile("shaders/pbr-fog-mask.frag.msl") };
    pub const pbr_fog_blend = .{ @embedFile("shaders/pbr-fog-blend.frag.spv"), @embedFile("shaders/pbr-fog-blend.frag.msl") };
    pub const pbr_lit_fog = .{ @embedFile("shaders/pbr-lit-fog.frag.spv"), @embedFile("shaders/pbr-lit-fog.frag.msl") };
    pub const pbr_lit_fog_mask = .{ @embedFile("shaders/pbr-lit-fog-mask.frag.spv"), @embedFile("shaders/pbr-lit-fog-mask.frag.msl") };
    pub const pbr_lit_fog_blend = .{ @embedFile("shaders/pbr-lit-fog-blend.frag.spv"), @embedFile("shaders/pbr-lit-fog-blend.frag.msl") };
    pub const billboard_fog = .{ @embedFile("shaders/billboard-fog.frag.spv"), @embedFile("shaders/billboard-fog.frag.msl") };
    pub const billboard_fog_blend = .{ @embedFile("shaders/billboard-fog-blend.frag.spv"), @embedFile("shaders/billboard-fog-blend.frag.msl") };
    pub const blob_shadow_vertex = .{ @embedFile("shaders/blob-shadow.vert.spv"), @embedFile("shaders/blob-shadow.vert.msl") };
    pub const blob_shadow = .{ @embedFile("shaders/blob-shadow.frag.spv"), @embedFile("shaders/blob-shadow.frag.msl") };
    pub const blob_shadow_fog = .{ @embedFile("shaders/blob-shadow-fog.frag.spv"), @embedFile("shaders/blob-shadow-fog.frag.msl") };
    pub const fog_inject = .{ @embedFile("shaders/fog-inject.comp.spv"), @embedFile("shaders/fog-inject.comp.msl") };
    pub const fog_integrate = .{ @embedFile("shaders/fog-integrate.comp.spv"), @embedFile("shaders/fog-integrate.comp.msl") };
    pub const pbr_ao = .{ @embedFile("shaders/pbr-ao.frag.spv"), @embedFile("shaders/pbr-ao.frag.msl") };
    pub const pbr_ao_mask = .{ @embedFile("shaders/pbr-ao-mask.frag.spv"), @embedFile("shaders/pbr-ao-mask.frag.msl") };
    pub const pbr_lit_ao = .{ @embedFile("shaders/pbr-lit-ao.frag.spv"), @embedFile("shaders/pbr-lit-ao.frag.msl") };
    pub const pbr_lit_ao_mask = .{ @embedFile("shaders/pbr-lit-ao-mask.frag.spv"), @embedFile("shaders/pbr-lit-ao-mask.frag.msl") };
    pub const pbr_fog_ao = .{ @embedFile("shaders/pbr-fog-ao.frag.spv"), @embedFile("shaders/pbr-fog-ao.frag.msl") };
    pub const pbr_fog_ao_mask = .{ @embedFile("shaders/pbr-fog-ao-mask.frag.spv"), @embedFile("shaders/pbr-fog-ao-mask.frag.msl") };
    pub const pbr_lit_fog_ao = .{ @embedFile("shaders/pbr-lit-fog-ao.frag.spv"), @embedFile("shaders/pbr-lit-fog-ao.frag.msl") };
    pub const pbr_lit_fog_ao_mask = .{ @embedFile("shaders/pbr-lit-fog-ao-mask.frag.spv"), @embedFile("shaders/pbr-lit-fog-ao-mask.frag.msl") };
    pub const ao = .{ @embedFile("shaders/ao.frag.spv"), @embedFile("shaders/ao.frag.msl") };
    pub const ao_depth = .{ @embedFile("shaders/ao-depth.frag.spv"), @embedFile("shaders/ao-depth.frag.msl") };
    pub const ao_blur = .{ @embedFile("shaders/ao-blur.frag.spv"), @embedFile("shaders/ao-blur.frag.msl") };
    pub const ao_up = .{ @embedFile("shaders/ao-up.frag.spv"), @embedFile("shaders/ao-up.frag.msl") };
    pub const dof = .{ @embedFile("shaders/dof.frag.spv"), @embedFile("shaders/dof.frag.msl") };
    pub const dof_low = .{ @embedFile("shaders/dof-low.frag.spv"), @embedFile("shaders/dof-low.frag.msl") };
    pub const dof_low_down = .{ @embedFile("shaders/dof-low-down.frag.spv"), @embedFile("shaders/dof-low-down.frag.msl") };
    pub const dof_low_blur = .{ @embedFile("shaders/dof-low-blur.frag.spv"), @embedFile("shaders/dof-low-blur.frag.msl") };
    pub const dof_mid = .{ @embedFile("shaders/dof-mid.frag.spv"), @embedFile("shaders/dof-mid.frag.msl") };
    pub const dof_mid_down = .{ @embedFile("shaders/dof-mid-down.frag.spv"), @embedFile("shaders/dof-mid-down.frag.msl") };
    pub const dof_mid_gather = .{ @embedFile("shaders/dof-mid-gather.frag.spv"), @embedFile("shaders/dof-mid-gather.frag.msl") };
    /// The built-in sprite materials: premultiplied, atlas array, straight-alpha, straight-alpha array.
    pub const sprite_material = .{ @embedFile("shaders/sprite-material.frag.spv"), @embedFile("shaders/sprite-material.frag.msl") };
    pub const sprite_material_array = .{ @embedFile("shaders/sprite-material-array.frag.spv"), @embedFile("shaders/sprite-material-array.frag.msl") };
    pub const sprite_material_straight = .{ @embedFile("shaders/sprite-material-straight.frag.spv"), @embedFile("shaders/sprite-material-straight.frag.msl") };
    pub const sprite_material_straight_array = .{ @embedFile("shaders/sprite-material-straight-array.frag.spv"), @embedFile("shaders/sprite-material-straight-array.frag.msl") };
    /// The same under a soft mask, for a UI node's material: straight-alpha, 2D and atlas array.
    pub const sprite_material_masked_straight = .{ @embedFile("shaders/sprite-material-masked-straight.frag.spv"), @embedFile("shaders/sprite-material-masked-straight.frag.msl") };
    pub const sprite_material_masked_straight_array = .{ @embedFile("shaders/sprite-material-masked-straight-array.frag.spv"), @embedFile("shaders/sprite-material-masked-straight-array.frag.msl") };
    /// The glyphs of a UI text with a material (`-DMATERIAL_GLYPH`): straight-alpha on the atlas array, plain and under a soft mask.
    pub const sprite_material_glyph = .{ @embedFile("shaders/sprite-material-glyph-straight-array.frag.spv"), @embedFile("shaders/sprite-material-glyph-straight-array.frag.msl") };
    pub const sprite_material_glyph_masked = .{ @embedFile("shaders/sprite-material-glyph-masked-straight-array.frag.spv"), @embedFile("shaders/sprite-material-glyph-masked-straight-array.frag.msl") };
    /// `shaders/custom/checker.frag`, compiled through `scripts/shaders.sh` as a game's material shader would be: the
    /// worked example of docs/host.md "Sprite materials" and the custom-material test's shader.
    pub const checker = .{ @embedFile("shaders/custom/checker.frag.spv"), @embedFile("shaders/custom/checker.frag.msl") };
    pub const checker_array = .{ @embedFile("shaders/custom/checker-array.frag.spv"), @embedFile("shaders/custom/checker-array.frag.msl") };
    pub const checker_straight = .{ @embedFile("shaders/custom/checker-straight.frag.spv"), @embedFile("shaders/custom/checker-straight.frag.msl") };
    pub const checker_straight_array = .{ @embedFile("shaders/custom/checker-straight-array.frag.spv"), @embedFile("shaders/custom/checker-straight-array.frag.msl") };
    pub const checker_masked_straight = .{ @embedFile("shaders/custom/checker-masked-straight.frag.spv"), @embedFile("shaders/custom/checker-masked-straight.frag.msl") };
    pub const checker_masked_straight_array = .{ @embedFile("shaders/custom/checker-masked-straight-array.frag.spv"), @embedFile("shaders/custom/checker-masked-straight-array.frag.msl") };
    pub const checker_glyph = .{ @embedFile("shaders/custom/checker-glyph-straight-array.frag.spv"), @embedFile("shaders/custom/checker-glyph-straight-array.frag.msl") };
    pub const checker_glyph_masked = .{ @embedFile("shaders/custom/checker-glyph-masked-straight-array.frag.spv"), @embedFile("shaders/custom/checker-glyph-masked-straight-array.frag.msl") };
    /// `shaders/custom/sheen.frag`: a band of light that sweeps across a whole UI node as `phase` runs 0 to 1, on a sprite,
    /// a nine-slice, a tile, a fill or a text alike (docs/host.md "Materials on UI nodes"; `mask-demo --material-kinds`).
    pub const sheen = .{ @embedFile("shaders/custom/sheen.frag.spv"), @embedFile("shaders/custom/sheen.frag.msl") };
    pub const sheen_array = .{ @embedFile("shaders/custom/sheen-array.frag.spv"), @embedFile("shaders/custom/sheen-array.frag.msl") };
    pub const sheen_straight = .{ @embedFile("shaders/custom/sheen-straight.frag.spv"), @embedFile("shaders/custom/sheen-straight.frag.msl") };
    pub const sheen_straight_array = .{ @embedFile("shaders/custom/sheen-straight-array.frag.spv"), @embedFile("shaders/custom/sheen-straight-array.frag.msl") };
    pub const sheen_masked_straight = .{ @embedFile("shaders/custom/sheen-masked-straight.frag.spv"), @embedFile("shaders/custom/sheen-masked-straight.frag.msl") };
    pub const sheen_masked_straight_array = .{ @embedFile("shaders/custom/sheen-masked-straight-array.frag.spv"), @embedFile("shaders/custom/sheen-masked-straight-array.frag.msl") };
    pub const sheen_glyph = .{ @embedFile("shaders/custom/sheen-glyph-straight-array.frag.spv"), @embedFile("shaders/custom/sheen-glyph-straight-array.frag.msl") };
    pub const sheen_glyph_masked = .{ @embedFile("shaders/custom/sheen-glyph-masked-straight-array.frag.spv"), @embedFile("shaders/custom/sheen-glyph-masked-straight-array.frag.msl") };
    /// `shaders/custom/lit-normal.frag`: the normal-mapped sprite material (register it with `Drawer.registerMaterial`, two samplers; `gpu.normalMaterial` builds the sprite's material).
    pub const lit_normal = .{ @embedFile("shaders/custom/lit-normal.frag.spv"), @embedFile("shaders/custom/lit-normal.frag.msl") };
    pub const lit_normal_array = .{ @embedFile("shaders/custom/lit-normal-array.frag.spv"), @embedFile("shaders/custom/lit-normal-array.frag.msl") };
    pub const lit_normal_straight = .{ @embedFile("shaders/custom/lit-normal-straight.frag.spv"), @embedFile("shaders/custom/lit-normal-straight.frag.msl") };
    pub const lit_normal_straight_array = .{ @embedFile("shaders/custom/lit-normal-straight-array.frag.spv"), @embedFile("shaders/custom/lit-normal-straight-array.frag.msl") };
    pub const lit_normal_masked_straight = .{ @embedFile("shaders/custom/lit-normal-masked-straight.frag.spv"), @embedFile("shaders/custom/lit-normal-masked-straight.frag.msl") };
    pub const lit_normal_masked_straight_array = .{ @embedFile("shaders/custom/lit-normal-masked-straight-array.frag.spv"), @embedFile("shaders/custom/lit-normal-masked-straight-array.frag.msl") };
};

test {
    _ = app;
    _ = crash;
    _ = log;
    _ = watchdog;
    _ = engine;
    _ = agent;
    if (devtools.enabled) {
        _ = @import("src/devtools/panel_test.zig");
        _ = @import("src/devtools/call_tree.zig");
        _ = @import("src/devtools/agent_bridge.zig");
        _ = @import("src/devtools/motion_list.zig");
        _ = devtools.builtins;
    }
    _ = @import("src/agent/script.zig");
    _ = @import("src/agent/flags.zig");
    _ = @import("src/agent/wire.zig");
    _ = @import("src/agent/protocol.zig");
    _ = @import("src/agent/control.zig");
    _ = share;
    _ = glue_wire;
    _ = credentials;
    _ = store;
    _ = ads;
    _ = identity;
    _ = @import("tests/store_host.zig");
    _ = @import("tests/ads.zig");
    _ = @import("tests/identity.zig");
    _ = analytics;
    _ = firebase;
    _ = @import("tests/analytics.zig");
    _ = ui_reload;
    _ = asset_reload;
    _ = shader_reload;
    _ = gpu;
    _ = scene;
    _ = shapes;
    _ = profiler;
    _ = power;
    _ = @import("src/perf_hint.zig");
    _ = exit_info;
    _ = surface;
    _ = gestures;
    _ = haptics;
    _ = accessibility;
    _ = ui_cues;
    _ = pad;
    _ = connectivity;
    _ = notifications;
    _ = @import("src/open_url.zig");
    _ = locale;
    _ = @import("src/process_env.zig");
    _ = @import("src/device_clock.zig");
    _ = music;
    _ = view2d;
    _ = WorldText;
    _ = device_presets;
    _ = @import("src/engine/thermal.zig");
    _ = image;
    _ = @import("src/gpu/batch.zig");
    _ = @import("src/gpu/shape2d.zig");
    _ = @import("src/gpu/uiparticles.zig");
    _ = @import("src/gpu/materials.zig");
    _ = @import("src/gpu/builtin_shaders.zig");
    _ = @import("tests/drawer.zig");
    _ = @import("tests/sharp.zig");
    _ = @import("tests/shape2d.zig");
    _ = @import("tests/post.zig");
    _ = @import("tests/post_hooks.zig");
    _ = @import("tests/shader_live.zig");
    _ = @import("tests/frame_transitions.zig");
    _ = @import("tests/composite_hook.zig");
    _ = @import("tests/format_listener.zig");
    _ = @import("src/gpu/hook.zig");
    _ = @import("tests/lighting.zig");
    _ = @import("tests/scene3d_cpu.zig");
    _ = @import("tests/scene3d.zig");
    _ = @import("tests/cards3d.zig");
    _ = @import("tests/lights3d.zig");
    _ = @import("tests/fog3d.zig");
    _ = @import("tests/gpu_timing.zig");
    _ = @import("src/gpu/gpu_timing.zig");
    _ = @import("src/gpu/clock.zig");
    _ = @import("tests/classic_fog3d.zig");
    _ = @import("tests/ao3d.zig");
    _ = @import("tests/flat3d.zig");
    _ = @import("tests/wet3d.zig");
    _ = @import("tests/wade3d.zig");
    _ = @import("tests/outline3d.zig");
    _ = @import("tests/blob3d.zig");
    _ = @import("src/gpu/scene3d.zig");
    _ = @import("src/gpu/lights3d.zig");
    _ = @import("src/gpu/wet3d.zig");
    _ = @import("src/gpu/post.zig");
    _ = @import("src/gpu/light.zig");
    _ = @import("src/gpu/preset.zig");
    _ = @import("tests/assets.zig");
    _ = @import("tests/asset_pack.zig");
    if (@import("host_options").effekseer) {
        _ = @import("tests/efk.zig");
        _ = @import("tests/efk_render.zig");
    }
    _ = @import("tests/particles.zig");
    _ = @import("tests/efk_shaders.zig");
}

// A filtered test run (`zig build test-profiler-off`) compiles only what its tests reach, so the stage scopes' callers are
// named here: the drawer's render stages and the 3D scene's prepare and encode must build with `-Dprofiler=false` too.
test "render stage call sites compile without the profiler" {
    _ = &gpu.Drawer.render;
    _ = &@import("src/gpu/scene3d.zig").State.addScene;
}
