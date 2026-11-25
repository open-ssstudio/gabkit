//! gk_scene3d: the headless 3D maths and scene core. Right-handed, Y up, metres; reversed-Z depth; Vulkan and Metal clip
//! space (docs/3d.md). std and `gk_mesh` only: no GPU, no SDL, no allocation after `Scene.init`.
//!
//! - `math`: Vec3, Vec4, Quat, Mat4, Trs.
//! - `geom`: Plane, Ray, Aabb, Sphere and the ray tests.
//! - `camera`: perspective and orthographic cameras, look-at, project and unproject.
//! - `frustum`: planes from a view-projection matrix, box and sphere culling.
//! - `scene`: the flat node table with world-matrix propagation.

pub const math = @import("math.zig");
pub const geom = @import("geom.zig");
pub const camera = @import("camera.zig");
pub const frustum = @import("frustum.zig");
pub const scene = @import("scene.zig");

pub const Vec3 = math.Vec3;
pub const Vec4 = math.Vec4;
pub const Quat = math.Quat;
pub const Mat4 = math.Mat4;
pub const Trs = math.Trs;
pub const Plane = geom.Plane;
pub const Ray = geom.Ray;
pub const Aabb = geom.Aabb;
pub const Sphere = geom.Sphere;
pub const Camera = camera.Camera;
pub const ClipSpace = camera.ClipSpace;
pub const Viewport = camera.Viewport;
pub const Frustum = frustum.Frustum;
pub const Visibility = frustum.Visibility;
pub const Scene = scene.Scene;

test {
    _ = @import("tests.zig");
}
