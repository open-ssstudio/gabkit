pub const schema = @import("schema.zig");
pub const zon = @import("zon.zig");
pub const zon_edit = @import("zon_edit.zig");
pub const uib = @import("uib.zig");
pub const bake = @import("bake.zig");
pub const bindings = @import("bindings.zig");
pub const reload = @import("reload.zig");
pub const HotReload = reload.HotReload;

pub const rich = text_api.rich;
pub const rich_wire = text_api.rich_wire;
pub const text_api = @import("gk_ui_text_api");
pub const tree = @import("tree.zig");
pub const layout = @import("layout.zig");
pub const draw = @import("draw.zig");
/// Clipping of a filled sprite or nine-slice cell to quads; see docs/ui-stack.md, "Fill".
pub const fill = @import("fill.zig");
pub const emit = @import("emit.zig");
pub const hit = @import("hit.zig");
/// Bridge from a GabKit `loc` catalog to `Screen.setLocale`; see docs/loc.md.
pub const LocBridge = @import("loc_bridge.zig").LocBridge;
/// Text effect hook (`<fx=name>`): `GlyphXform`, `RunCtx`, `TextFx`, `Registry`; built-ins are in `gk_ui_fx`.
pub const text_fx = @import("text_fx.zig");
pub const twin = @import("twin.zig");
/// Binding `gk_motion` motions to node properties; see docs/motion.md.
pub const motion_bind = @import("motion_bind.zig");
/// Material parameter layouts (the shader's own block, built-ins included); see docs/ui-stack.md, "Materials".
pub const material_layout = @import("material_layout.zig");
/// Per-node material parameters: the block a node draws with and the write path clips use; see docs/ui-stack.md, "Materials".
pub const node_material = @import("node_material.zig");
/// Clip playback: handles, options, events; see docs/ui-stack.md, "Playing clips".
pub const clip = @import("clip.zig");
/// The source of a clip library GabKit ships (`"GkMotion"`), or null; see docs/ui-stack.md, "Clips".
pub const builtinClipLibrary = @import("clip_bake.zig").builtinLibrary;

test {
    _ = zon;
    _ = fill;
    _ = @import("fill_test.zig");
    _ = @import("clip_test.zig");
    _ = @import("clip_runtime_test.zig");
    _ = zon_edit;
    _ = @import("zon_edit_test.zig");
    _ = uib;
    _ = bake;
    _ = reload;
    _ = @import("transition.zig");
    _ = @import("transition_test.zig");
    _ = @import("motion_bind_test.zig");
    _ = @import("runtime_test.zig");
    _ = @import("mask_test.zig");
    _ = @import("hit_padding_test.zig");
    _ = @import("parent_axes_test.zig");
    _ = @import("view3d_test.zig");
    _ = @import("rects_test.zig");
    _ = @import("material_test.zig");
    _ = material_layout;
    _ = @import("text_fx_test.zig");
}

pub const host = @import("host.zig");
pub const Project = host.Project;
pub const Screen = host.Screen;
pub const Frame = host.Frame;
pub const NodeHandle = host.NodeHandle;
pub const fonts = @import("fonts.zig");
