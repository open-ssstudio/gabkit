//! View frustum from a view-projection matrix, with box and sphere culling.
//!
//! The six planes are read off the matrix (Gribb-Hartmann) for clip space x, y in [-w, w] and z in [0, w] - reversed-Z
//! or not, Vulkan or Metal, perspective or orthographic, because the inside test is the same in every case. Normals
//! point inward and are unit length, so `Plane.distance` is a real distance (positive is inside).

const std = @import("std");
const m = @import("math.zig");
const Vec3 = m.Vec3;
const Vec4 = m.Vec4;
const Mat4 = m.Mat4;
const geom = @import("geom.zig");

pub const Side = enum(u3) { left, right, bottom, top, near, far };

pub const Visibility = enum { outside, intersecting, inside };

pub const Frustum = struct {
    planes: [6]geom.Plane,

    /// Planes of the view volume of `view_proj`. The near plane is the one at NDC z = 1 under reversed-Z (`z <= w`) and
    /// the far plane is z = 0.
    pub fn fromViewProjection(vp: Mat4) Frustum {
        const r0 = vp.row(0);
        const r1 = vp.row(1);
        const r2 = vp.row(2);
        const r3 = vp.row(3);
        return .{ .planes = .{
            plane(r3.add(r0)), // left:   x >= -w
            plane(r3.sub(r0)), // right:  x <= w
            plane(r3.add(r1)), // bottom: y >= -w
            plane(r3.sub(r1)), // top:    y <= w
            plane(r3.sub(r2)), // near:   z <= w (reversed-Z: near is 1)
            plane(r2), //         far:    z >= 0
        } };
    }

    pub fn side(f: *const Frustum, s: Side) geom.Plane {
        return f.planes[@intFromEnum(s)];
    }

    pub fn containsPoint(f: *const Frustum, p: Vec3) bool {
        for (f.planes) |pl| if (pl.distance(p) < 0) return false;
        return true;
    }

    /// Conservative: a box near a frustum corner can be reported as intersecting although it is outside.
    pub fn cullAabb(f: *const Frustum, box: geom.Aabb) Visibility {
        const c = box.center();
        const h = box.halfExtent();
        var all_inside = true;
        for (f.planes) |pl| {
            const r = h.x * @abs(pl.normal.x) + h.y * @abs(pl.normal.y) + h.z * @abs(pl.normal.z);
            const d = pl.distance(c);
            if (d < -r) return .outside;
            if (d < r) all_inside = false;
        }
        return if (all_inside) .inside else .intersecting;
    }

    pub fn cullSphere(f: *const Frustum, s: geom.Sphere) Visibility {
        var all_inside = true;
        for (f.planes) |pl| {
            const d = pl.distance(s.center);
            if (d < -s.radius) return .outside;
            if (d < s.radius) all_inside = false;
        }
        return if (all_inside) .inside else .intersecting;
    }
};

/// A plane from clip-space coefficients, normalized; a degenerate one (zero normal) accepts everything.
fn plane(v: Vec4) geom.Plane {
    const n = v.xyz();
    const l = n.length();
    if (!(l > 1e-12) or !std.math.isFinite(l)) return .{ .normal = Vec3.unit_y, .d = std.math.floatMax(f32) };
    const inv = 1 / l;
    return .{ .normal = n.scale(inv), .d = v.w * inv };
}
