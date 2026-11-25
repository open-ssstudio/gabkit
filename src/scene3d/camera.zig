//! Camera: a view matrix and a perspective or orthographic projection.
//!
//! Conventions (also docs/3d.md):
//! - World and view space are right-handed, Y up; the camera looks down -Z in view space (the glTF convention).
//! - Depth is **reversed-Z**: the near plane maps to NDC z = 1, the far plane to z = 0, depth range [0, 1]. Use a greater
//!   depth compare, clear depth to 0, and a float depth format. Both backends we target (Vulkan, Metal) use z in [0, 1].
//! - `ClipSpace` is the one thing that differs between them: Vulkan NDC has +y pointing down the screen, Metal's has
//!   +y up. The matrices bake the difference in, so a world-up point lands in the upper half of the screen on both.
//! - Screen space is pixels with the origin at the top-left and +y down, inside a `Viewport`.
//!
//! Constructors sanitize their arguments instead of failing: the field of view is clamped to (0, pi), the aspect, near
//! and the extents to positive finite values, and far to more than near, so the matrices are always finite.

const std = @import("std");
const m = @import("math.zig");
const Vec3 = m.Vec3;
const Vec4 = m.Vec4;
const Mat4 = m.Mat4;
const geom = @import("geom.zig");

pub const ClipSpace = enum { vulkan, metal };

pub const Viewport = struct {
    x: f32 = 0,
    y: f32 = 0,
    width: f32,
    height: f32,
};

/// A world point in screen pixels and its NDC depth (1 at the near plane, 0 at the far plane, reversed-Z).
pub const Projected = struct { x: f32, y: f32, depth: f32 };

pub const Projection = union(enum) {
    perspective: struct { fov_y: f32, aspect: f32, near: f32, far: f32 },
    /// `height` is the world-space height of the view volume.
    ortho: struct { height: f32, aspect: f32, near: f32, far: f32 },
};

pub const Camera = struct {
    projection: Projection,
    clip: ClipSpace,
    /// World to view.
    view: Mat4 = Mat4.identity,

    pub fn perspective(fov_y: f32, aspect: f32, near: f32, far: f32, clip: ClipSpace) Camera {
        const n = positive(near, 0.1);
        return .{ .clip = clip, .projection = .{ .perspective = .{
            .fov_y = if (std.math.isFinite(fov_y)) std.math.clamp(fov_y, 1e-3, std.math.pi - 1e-3) else 1.0,
            .aspect = positive(aspect, 1),
            .near = n,
            .far = if (std.math.isFinite(far) and far > n) far else n * 2,
        } } };
    }

    pub fn ortho(height: f32, aspect: f32, near: f32, far: f32, clip: ClipSpace) Camera {
        const n = if (std.math.isFinite(near)) near else 0;
        return .{ .clip = clip, .projection = .{ .ortho = .{
            .height = positive(height, 1),
            .aspect = positive(aspect, 1),
            .near = n,
            .far = if (std.math.isFinite(far) and far > n) far else n + 1,
        } } };
    }

    pub fn lookAt(c: *Camera, eye: Vec3, target: Vec3, up: Vec3) void {
        c.view = Mat4.lookAt(eye, target, up);
    }

    /// Places the camera with a world matrix (camera to world); a singular one leaves the view unchanged.
    pub fn setWorld(c: *Camera, world: Mat4) void {
        if (world.inverse()) |inv| c.view = inv;
    }

    pub fn setAspect(c: *Camera, aspect: f32) void {
        const a = positive(aspect, 1);
        switch (c.projection) {
            inline else => |*p| p.aspect = a,
        }
    }

    pub fn viewMatrix(c: *const Camera) Mat4 {
        return c.view;
    }

    pub fn projectionMatrix(c: *const Camera) Mat4 {
        const ysign: f32 = if (c.clip == .vulkan) -1 else 1;
        var out: Mat4 = .{ .m = @splat(0) };
        switch (c.projection) {
            .perspective => |p| {
                const f = 1 / @tan(p.fov_y * 0.5);
                // z_ndc = (a * z_view + b) / -z_view with z(-near) = 1 and z(-far) = 0.
                out.m[0] = f / p.aspect;
                out.m[5] = ysign * f;
                out.m[10] = p.near / (p.far - p.near);
                out.m[11] = -1;
                // far / (far - near) first: near * far overflows f32 for a far plane near the type's limit.
                out.m[14] = p.near * (p.far / (p.far - p.near));
            },
            .ortho => |p| {
                out.m[0] = 2 / (p.height * p.aspect);
                out.m[5] = ysign * 2 / p.height;
                out.m[10] = 1 / (p.far - p.near);
                out.m[14] = p.far / (p.far - p.near);
                out.m[15] = 1;
            },
        }
        return out;
    }

    pub fn viewProjection(c: *const Camera) Mat4 {
        return c.projectionMatrix().mul(c.view);
    }

    /// The camera position in world space (null for a singular view matrix, which `lookAt` never produces).
    pub fn position(c: *const Camera) ?Vec3 {
        const inv = c.view.inverse() orelse return null;
        return inv.transformPoint(Vec3.zero);
    }

    /// Screen position of a world point, or null when it is at or behind the camera plane (perspective) or not finite.
    pub fn project(c: *const Camera, world: Vec3, vp: Viewport) ?Projected {
        if (!world.isFinite()) return null;
        const clip = c.viewProjection().mulVec4(Vec4.fromVec3(world, 1));
        if (!(clip.w > 1e-6)) return null;
        const inv_w = 1 / clip.w;
        const nx = clip.x * inv_w;
        const ny = clip.y * inv_w;
        const nz = clip.z * inv_w;
        if (!std.math.isFinite(nx + ny + nz)) return null;
        const sy = if (c.clip == .vulkan) ny * 0.5 + 0.5 else 0.5 - ny * 0.5;
        return .{ .x = vp.x + (nx * 0.5 + 0.5) * vp.width, .y = vp.y + sy * vp.height, .depth = nz };
    }

    /// The world-space ray through a screen pixel. It starts on the near plane and its direction is unit length. Null for
    /// an empty viewport or a non-finite pixel.
    pub fn unproject(c: *const Camera, sx: f32, sy: f32, vp: Viewport) ?geom.Ray {
        if (!(vp.width > 0) or !(vp.height > 0) or !std.math.isFinite(sx + sy)) return null;
        const inv = c.viewProjection().inverse() orelse return null;
        const nx = (sx - vp.x) / vp.width * 2 - 1;
        const fy = (sy - vp.y) / vp.height * 2 - 1;
        const ny = if (c.clip == .vulkan) fy else -fy;
        const near = inv.mulVec4(Vec4.init(nx, ny, 1, 1));
        const far = inv.mulVec4(Vec4.init(nx, ny, 0, 1));
        if (!(@abs(near.w) > 1e-20) or !(@abs(far.w) > 1e-20)) return null;
        const a = near.xyz().scale(1 / near.w);
        const b = far.xyz().scale(1 / far.w);
        const dir = b.sub(a).normalizeOrNull() orelse return null;
        return .{ .origin = a, .dir = dir };
    }
};

fn positive(v: f32, fallback: f32) f32 {
    return if (std.math.isFinite(v) and v > 1e-6) v else fallback;
}
