//! gk_impostor: the optional impostor module of the 3D renderer (docs/impostors.md). An impostor is a flat picture of a 3D model captured
//! from several directions; a horde of far-away enemies is drawn as one upright, alpha-tested card each instead of a skinned or VAT mesh.
//! The module depends on the host's gpu module (`gk_host`) and reaches the renderer only through its public hooks (`gpu.hooks3d`, as
//! `gk_env3d` does); the renderer never imports it, so a game that does not import `gk_impostor` compiles none of this code or its shaders.
//! A game adds it in its build: `exe.root_module.addImport("gk_impostor", host_dep.module("gk_impostor"))`.
const impostor = @import("src/impostor/impostor.zig");

pub const shaders = @import("src/impostor/shaders.zig");

/// `ImpostorEffect.init(&drawer, atlas)` uploads a baked atlas; `effect(&settings)` goes in `Scene3d.effects`. `zig build impostor-bake` (or `gabkit.addImpostors` in a build) bakes the atlas.
pub const ImpostorEffect = impostor.ImpostorEffect;
/// The settings of one scene: its enemies and how they are lit and shadowed.
pub const Impostors3d = impostor.Impostors3d;
/// A unit's height on the screen in pixels, and the thresholds and the call that choose between its model and its card.
pub const screenHeight = impostor.screenHeight;
pub const CardSwitch = impostor.CardSwitch;
pub const useCard = impostor.useCard;
/// One enemy: where it stands, which way it faces and which frame of which clip it shows.
pub const Impostor = impostor.Impostor;
/// A baked set as the game holds it: the manifest and the texture files.
pub const Atlas = impostor.Atlas;
pub const Image = impostor.Image;
/// The manifest `impostor-bake` writes (docs/formats/impostor.md), re-exported from `gk_impostor_layout`.
pub const Layout = impostor.Layout;
pub const TextureKind = impostor.TextureKind;
pub const Clip = impostor.Clip;
pub const Texture = impostor.Texture;
/// What the effect did in the last frame (`ImpostorEffect.stats`).
pub const Stats = impostor.Stats;
/// The most clips one set holds.
pub const max_clips = impostor.max_clips;

test {
    _ = @import("tests/impostor.zig");
}
