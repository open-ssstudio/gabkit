//! GabKit umbrella module: `@import("gabkit")` re-exports every subsystem. Games may import single modules
//! (`gk_rng`, `gk_config`, …) instead.

pub const anim = @import("gk_anim");
pub const foundation = @import("gk_foundation");
pub const dmath = @import("gk_dmath");
pub const hash = @import("gk_hash");
pub const rng = @import("gk_rng");
pub const collections = @import("gk_collections");
pub const world = @import("gk_world");
pub const numeric = @import("gk_numeric");
pub const io = @import("gk_io");
pub const config = @import("gk_config");
pub const save = @import("gk_save");
pub const flow = @import("gk_flow");
pub const sequencing = @import("gk_sequencing");
pub const motion = @import("gk_motion");
pub const parts = @import("gk_parts");
pub const ui_policy = @import("gk_ui_policy");
pub const touch = @import("gk_touch");
pub const particles = @import("gk_particles");
pub const assets = @import("gk_assets");
pub const mesh = @import("gk_mesh");
pub const scene3d = @import("gk_scene3d");
pub const scene = @import("gk_scene");
pub const impostor_layout = @import("gk_impostor_layout");
pub const gkan = @import("gk_gkan");
pub const loc = @import("gk_loc");
pub const numfmt = @import("gk_numfmt");
pub const store = @import("gk_store");
pub const auth = @import("gk_auth");
pub const analytics = @import("gk_analytics");
pub const clock = @import("gk_clock");

pub const Status = foundation.Status;
pub const Rng = rng.Rng;
