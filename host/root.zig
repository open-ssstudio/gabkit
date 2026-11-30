pub const sdl = @import("sdl");
pub const ui = @import("gk_ui");
pub const text = @import("gk_ui_text");
pub const input = @import("gk_ui_policy").input;
pub const safe_area = @import("gk_ui_policy").safe_area;
pub const assets = @import("src/assets.zig");
pub const asset_pack = @import("src/asset_pack.zig");
pub const crash = @import("src/crash.zig");
pub const share = @import("src/share.zig");
pub const keyboard = @import("src/keyboard.zig");
pub const app = @import("src/app.zig");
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
/// Built-in cube, sphere and plane meshes as GKMS blobs (placeholders, tests, demos).
pub const shapes = @import("src/gpu/shapes.zig");
/// The headless 3D maths (`Camera`, `Mat4`, `Aabb`, ...) and the GKMS mesh format, as `Layer.scene3d` and `Drawer.loadMesh` take them.
pub const scene3d = @import("gk_scene3d");
pub const mesh = @import("gk_mesh");
/// Frame profiler: CPU scopes, counters, GPU time approximation and an overlay; docs/host.md "Frame profiler".
pub const profiler = @import("src/profiler.zig");

pub const shaders = struct {
    pub const vertex = .{ @embedFile("shaders/quad.vert.spv"), @embedFile("shaders/quad.vert.msl") };
    pub const sprite_straight = .{ @embedFile("shaders/sprite-straight.frag.spv"), @embedFile("shaders/sprite-straight.frag.msl") };
    pub const sprite = .{ @embedFile("shaders/sprite.frag.spv"), @embedFile("shaders/sprite.frag.msl") };
    pub const sprite_array = .{ @embedFile("shaders/sprite-array.frag.spv"), @embedFile("shaders/sprite-array.frag.msl") };
    pub const sprite_straight_array = .{ @embedFile("shaders/sprite-straight-array.frag.spv"), @embedFile("shaders/sprite-straight-array.frag.msl") };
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
    pub const shadow = .{ @embedFile("shaders/shadow.frag.spv"), @embedFile("shaders/shadow.frag.msl") };
    pub const shadow_mask = .{ @embedFile("shaders/shadow-mask.frag.spv"), @embedFile("shaders/shadow-mask.frag.msl") };
    /// The skinned and the vertex-animation-texture variants of `pbr_vertex` (docs/3d.md "GPU skinning", "VAT crowds").
    pub const pbr_skin_vertex = .{ @embedFile("shaders/pbr-skin.vert.spv"), @embedFile("shaders/pbr-skin.vert.msl") };
    pub const pbr_vat_vertex = .{ @embedFile("shaders/pbr-vat.vert.spv"), @embedFile("shaders/pbr-vat.vert.msl") };
    /// The same three with the wading clip's clip distance written (docs/3d.md "Wading clip"); `device.clip_distance` says whether the device runs them.
    pub const pbr_vertex_clip = .{ @embedFile("shaders/pbr-clip.vert.spv"), @embedFile("shaders/pbr-clip.vert.msl") };
    pub const pbr_skin_vertex_clip = .{ @embedFile("shaders/pbr-skin-clip.vert.spv"), @embedFile("shaders/pbr-skin-clip.vert.msl") };
    pub const pbr_vat_vertex_clip = .{ @embedFile("shaders/pbr-vat-clip.vert.spv"), @embedFile("shaders/pbr-vat-clip.vert.msl") };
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
    pub const ao_blur = .{ @embedFile("shaders/ao-blur.frag.spv"), @embedFile("shaders/ao-blur.frag.msl") };
    pub const dof = .{ @embedFile("shaders/dof.frag.spv"), @embedFile("shaders/dof.frag.msl") };
    /// The built-in sprite materials: premultiplied, atlas array, straight-alpha, straight-alpha array.
    pub const sprite_material = .{ @embedFile("shaders/sprite-material.frag.spv"), @embedFile("shaders/sprite-material.frag.msl") };
    pub const sprite_material_array = .{ @embedFile("shaders/sprite-material-array.frag.spv"), @embedFile("shaders/sprite-material-array.frag.msl") };
    pub const sprite_material_straight = .{ @embedFile("shaders/sprite-material-straight.frag.spv"), @embedFile("shaders/sprite-material-straight.frag.msl") };
    pub const sprite_material_straight_array = .{ @embedFile("shaders/sprite-material-straight-array.frag.spv"), @embedFile("shaders/sprite-material-straight-array.frag.msl") };
    /// `shaders/custom/checker.frag`, compiled through `scripts/shaders.sh` as a game's material shader would be: the
    /// worked example of docs/host.md "Sprite materials" and the custom-material test's shader.
    pub const checker = .{ @embedFile("shaders/custom/checker.frag.spv"), @embedFile("shaders/custom/checker.frag.msl") };
    pub const checker_array = .{ @embedFile("shaders/custom/checker-array.frag.spv"), @embedFile("shaders/custom/checker-array.frag.msl") };
    pub const checker_straight = .{ @embedFile("shaders/custom/checker-straight.frag.spv"), @embedFile("shaders/custom/checker-straight.frag.msl") };
    pub const checker_straight_array = .{ @embedFile("shaders/custom/checker-straight-array.frag.spv"), @embedFile("shaders/custom/checker-straight-array.frag.msl") };
    /// `shaders/custom/lit-normal.frag`: the normal-mapped sprite material (register it with `Drawer.registerMaterial`, two samplers; `gpu.normalMaterial` builds the sprite's material).
    pub const lit_normal = .{ @embedFile("shaders/custom/lit-normal.frag.spv"), @embedFile("shaders/custom/lit-normal.frag.msl") };
    pub const lit_normal_array = .{ @embedFile("shaders/custom/lit-normal-array.frag.spv"), @embedFile("shaders/custom/lit-normal-array.frag.msl") };
    pub const lit_normal_straight = .{ @embedFile("shaders/custom/lit-normal-straight.frag.spv"), @embedFile("shaders/custom/lit-normal-straight.frag.msl") };
    pub const lit_normal_straight_array = .{ @embedFile("shaders/custom/lit-normal-straight-array.frag.spv"), @embedFile("shaders/custom/lit-normal-straight-array.frag.msl") };
};

test {
    _ = app;
    _ = agent;
    if (devtools.enabled) {
        _ = @import("src/devtools/panel_test.zig");
        _ = @import("src/devtools/agent_bridge.zig");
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
    _ = ui_reload;
    _ = asset_reload;
    _ = shader_reload;
    _ = gpu;
    _ = shapes;
    _ = profiler;
    _ = image;
    _ = @import("src/gpu/batch.zig");
    _ = @import("src/gpu/uiparticles.zig");
    _ = @import("src/gpu/materials.zig");
    _ = @import("tests/drawer.zig");
    _ = @import("tests/post.zig");
    _ = @import("tests/post_hooks.zig");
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
    _ = @import("tests/classic_fog3d.zig");
    _ = @import("tests/ao3d.zig");
    _ = @import("tests/wet3d.zig");
    _ = @import("tests/wade3d.zig");
    _ = @import("src/gpu/scene3d.zig");
    _ = @import("src/gpu/lights3d.zig");
    _ = @import("src/gpu/wet3d.zig");
    _ = @import("src/gpu/post.zig");
    _ = @import("src/gpu/light.zig");
    _ = @import("tests/assets.zig");
    _ = @import("tests/asset_pack.zig");
    if (@import("host_options").effekseer) {
        _ = @import("tests/efk.zig");
        _ = @import("tests/efk_render.zig");
    }
    _ = @import("tests/particles.zig");
    _ = @import("tests/efk_shaders.zig");
}

test "committed shaders match the recorded SHA-256 digests" {
    const std = @import("std");
    const manifest = @embedFile("shaders/SHA256SUMS");
    inline for (.{
        .{ "quad.vert", "quad.vert" },
        .{ "sprite-instanced.vert", "sprite-instanced.vert" },
        .{ "quad-material.vert", "quad.vert" },
        .{ "sprite-instanced-material.vert", "sprite-instanced.vert" },
        .{ "sprite-particle.vert", "sprite-particle.vert" },
        .{ "sprite-particle-material.vert", "sprite-particle-material.vert" },
        .{ "sprite.frag", "sprite.frag" },
        .{ "sprite-straight.frag", "sprite-straight.frag" },
        .{ "sprite-array.frag", "sprite.frag" },
        .{ "sprite-straight-array.frag", "sprite-straight.frag" },
        .{ "glyph.frag", "glyph.frag" },
        .{ "sprite-mask.frag", "sprite-mask.frag", "mask.glsl" },
        .{ "sprite-mask-array.frag", "sprite-mask.frag", "mask.glsl" },
        .{ "sprite-mask-shared.frag", "sprite-mask-shared.frag", "mask.glsl" },
        .{ "glyph-mask.frag", "glyph-mask.frag", "mask.glsl" },
        .{ "pbr.vert", "pbr.vert", "classic-fog.glsl", "pbr-flash.glsl" },
        .{ "pbr-skin.vert", "pbr-skin.vert", "classic-fog.glsl", "pbr-flash.glsl" },
        .{ "pbr-vat.vert", "pbr-vat.vert", "classic-fog.glsl", "pbr-flash.glsl" },
        .{ "pbr-clip.vert", "pbr.vert", "classic-fog.glsl", "pbr-flash.glsl" },
        .{ "pbr-skin-clip.vert", "pbr-skin.vert", "classic-fog.glsl", "pbr-flash.glsl" },
        .{ "pbr-vat-clip.vert", "pbr-vat.vert", "classic-fog.glsl", "pbr-flash.glsl" },
        .{ "pbr-shadow.vert", "pbr.vert", "classic-fog.glsl", "pbr-flash.glsl" },
        .{ "pbr-shadow-clip.vert", "pbr.vert", "classic-fog.glsl", "pbr-flash.glsl" },
        .{ "pbr-skin-shadow.vert", "pbr-skin.vert", "classic-fog.glsl", "pbr-flash.glsl" },
        .{ "pbr-skin-shadow-clip.vert", "pbr-skin.vert", "classic-fog.glsl", "pbr-flash.glsl" },
        .{ "pbr-vat-shadow.vert", "pbr-vat.vert", "classic-fog.glsl", "pbr-flash.glsl" },
        .{ "pbr-vat-shadow-clip.vert", "pbr-vat.vert", "classic-fog.glsl", "pbr-flash.glsl" },
        .{ "pbr-lit.frag", "pbr.frag", "classic-fog.glsl" },
        .{ "pbr-lit-mask.frag", "pbr.frag", "classic-fog.glsl" },
        .{ "pbr-lit-blend.frag", "pbr.frag", "classic-fog.glsl" },
        .{ "pbr-fog.frag", "pbr.frag", "classic-fog.glsl" },
        .{ "pbr-fog-mask.frag", "pbr.frag", "classic-fog.glsl" },
        .{ "pbr-fog-blend.frag", "pbr.frag", "classic-fog.glsl" },
        .{ "pbr-lit-fog.frag", "pbr.frag", "classic-fog.glsl" },
        .{ "pbr-lit-fog-mask.frag", "pbr.frag", "classic-fog.glsl" },
        .{ "pbr-lit-fog-blend.frag", "pbr.frag", "classic-fog.glsl" },
        .{ "billboard-fog.frag", "billboard.frag", "classic-fog.glsl" },
        .{ "billboard-fog-blend.frag", "billboard.frag", "classic-fog.glsl" },
        .{ "fog-inject.comp", "fog-inject.comp" },
        .{ "fog-integrate.comp", "fog-integrate.comp" },
        .{ "shadow.frag", "shadow.frag" },
        .{ "shadow-mask.frag", "shadow-mask.frag" },
        .{ "post.vert", "post.vert" },
        .{ "post-down.frag", "post-down.frag" },
        .{ "post-down-first.frag", "post-down.frag" },
        .{ "post-down-first-hdr.frag", "post-down.frag" },
        .{ "post-up.frag", "post-up.frag" },
        .{ "post-composite.frag", "post-composite.frag" },
        .{ "post-composite-reinhard.frag", "post-composite-reinhard.frag" },
        .{ "post-upscale.frag", "post-upscale.frag" },
        .{ "post-shockwave.frag", "post-shockwave.frag" },
        .{ "post-scanline.frag", "post-scanline.frag" },
        .{ "post-copy.frag", "post-copy.frag" },
        .{ "post-rotate.frag", "post-rotate.frag" },
        .{ "post-edgewipe.frag", "post-edgewipe.frag" },
        .{ "light-point.frag", "light-point.frag" },
        .{ "light-apply.frag", "light-apply.frag" },
        // Material shaders hash their source and material.glsl.
        .{ "sprite-material.frag", "sprite-material.frag", "material.glsl" },
        .{ "sprite-material-array.frag", "sprite-material.frag", "material.glsl" },
        .{ "sprite-material-straight.frag", "sprite-material.frag", "material.glsl" },
        .{ "sprite-material-straight-array.frag", "sprite-material.frag", "material.glsl" },
        .{ "custom/checker.frag", "custom/checker.frag", "material.glsl" },
        .{ "custom/checker-array.frag", "custom/checker.frag", "material.glsl" },
        .{ "custom/checker-straight.frag", "custom/checker.frag", "material.glsl" },
        .{ "custom/checker-straight-array.frag", "custom/checker.frag", "material.glsl" },
        .{ "custom/lit-normal.frag", "custom/lit-normal.frag", "material.glsl" },
        .{ "custom/lit-normal-array.frag", "custom/lit-normal.frag", "material.glsl" },
        .{ "custom/lit-normal-straight.frag", "custom/lit-normal.frag", "material.glsl" },
        .{ "custom/lit-normal-straight-array.frag", "custom/lit-normal.frag", "material.glsl" },
    } ++ @import("src/efk/shaders.zig").artifact_pairs) |pair| {
        const name = pair[0];
        const source_name = pair[1];
        const source = @embedFile("shaders/" ++ source_name) ++ (if (pair.len >= 3) @embedFile("shaders/" ++ pair[2]) else "") ++
            (if (pair.len == 4) @embedFile("shaders/" ++ pair[3]) else "");
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
        var header_buf: [3 + "GabKit source SHA-256: ".len + 64 + 1]u8 = undefined;
        const header = try std.fmt.bufPrint(&header_buf, "// GabKit source SHA-256: {s}\n", .{std.fmt.bytesToHex(digest, .lower)});
        try std.testing.expect(std.mem.startsWith(u8, @embedFile("shaders/" ++ name ++ ".msl"), header));
        try std.testing.expect(hasSpirvSourceHash(@embedFile("shaders/" ++ name ++ ".spv"), header[3 .. header.len - 1]));
        inline for (.{ "", ".msl", ".spv" }) |suffix| {
            const file = if (suffix.len == 0) source_name else name ++ suffix;
            const bytes = @embedFile("shaders/" ++ file);
            var lines = std.mem.tokenizeScalar(u8, manifest, '\n');
            while (lines.next()) |line| {
                if (!std.mem.eql(u8, line[66..], file)) continue;
                var actual: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(bytes, &actual, .{});
                const hex = std.fmt.bytesToHex(actual, .lower);
                try std.testing.expectEqualStrings(line[0..64], &hex);
                break;
            } else return error.MissingShaderDigest;
        }
    }
}

fn hasSpirvSourceHash(bytes: []const u8, marker: []const u8) bool {
    const std = @import("std");
    var offset: usize = 20;
    while (offset + 4 <= bytes.len) {
        const instruction = std.mem.readInt(u32, bytes[offset..][0..4], .little);
        const length = (instruction >> 16) * 4;
        if (length == 0 or length > bytes.len - offset) return false;
        if (instruction & 0xffff == 4 and
            std.mem.eql(u8, marker, std.mem.sliceTo(bytes[offset + 4 ..][0 .. length - 4], 0))) return true;
        offset += length;
    }
    return false;
}
