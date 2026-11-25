//! Stands in for `mesh_bake.zig` when the baker is built without mesh support (GabKit build option `-Dmesh=false`, the
//! default for a package that depends on GabKit): the cgltf and meshoptimizer packages are then never fetched.

const kinds = @import("kinds.zig");
const settings = @import("settings.zig");
const cache = @import("cache.zig");

pub fn bake(c: *kinds.Context, s: settings.Mesh) kinds.Error!cache.Object {
    _ = s;
    return c.fail("this baker was built without mesh support; depend on GabKit with `b.dependency(\"gabkit\", .{{ .mesh = true }})` to bake glTF files", .{});
}
