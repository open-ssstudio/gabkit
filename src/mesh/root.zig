//! gk_mesh: the GKMS static mesh asset (glTF baked by `gk-asset-bake`), its reader and its writer. Headless: std only.
//!
//! `Mesh.parse` validates every offset, length, reference and index once and returns errors, never asserts, for bad
//! input; after that the accessors cannot fail and allocate nothing. The writer (`write.zig`) is what the baker uses and
//! what the tests use to build blobs, so the layout lives in one place (`format.zig`).

pub const format = @import("format.zig");
pub const read = @import("read.zig");
pub const write = @import("write.zig");
/// The GKVT vertex-animation texture (docs/formats/vat.md): reader, writer and codecs.
pub const vat = @import("vat.zig");

pub const Error = format.Error;
pub const Mesh = read.Mesh;
pub const Node = read.Node;
pub const MeshInfo = read.MeshInfo;
pub const Primitive = read.Primitive;
pub const Skin = read.Skin;
pub const SkinJoint = read.SkinJoint;
pub const Material = read.Material;
pub const TextureRef = read.TextureRef;
pub const Image = read.Image;
pub const Vat = vat.Vat;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("tests.zig");
    _ = @import("vat_tests.zig");
}
