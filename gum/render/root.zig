//! gk_gum_raylib: raylib renderer for gk_gum draw lists, plus offscreen PNG rendering and pixel diffing.
pub const rl = @import("rl");
pub const renderer = @import("renderer.zig");
pub const diff = @import("diff.zig");
pub const scene = @import("scene.zig");

pub const Renderer = renderer.Renderer;
pub const Window = renderer.Window;
pub const Offscreen = renderer.Offscreen;
pub const Filter = renderer.Filter;

test {
    _ = renderer;
    _ = diff;
    _ = scene;
    _ = @import("render_test.zig");
}
