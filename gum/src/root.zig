//! gk_gum: a Zig runtime for Gum UI projects (docs/gum-runtime.md). Bake, layout, states, controls; emits a
//! renderer-agnostic command list (draw.zig).

pub const draw = @import("draw.zig");
pub const xml = @import("xml.zig");
pub const data = @import("data.zig");
pub const project = @import("project.zig");
pub const font = @import("font.zig");
pub const tree = @import("tree.zig");
pub const layout = @import("layout.zig");
pub const emit = @import("emit.zig");
pub const hit = @import("hit.zig");
pub const controls = @import("controls/root.zig");
pub const bake = @import("bake.zig");
pub const cs_bindings = @import("cs_bindings.zig");
pub const dump = @import("dump.zig");
pub const twin = @import("twin.zig");
pub const text_cache = @import("text_cache.zig");
pub const fixtures_test = @import("fixtures_test.zig");
pub const project_test = @import("project_test.zig");
pub const tree_test = @import("tree_test.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
