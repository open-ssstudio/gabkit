//! Planes, rays, boxes and spheres, and the ray tests. A ray hit is the parameter `t >= 0` along `origin + t * dir`; a
//! miss is null. A zero or non-finite direction never hits.

const std = @import("std");
const m = @import("math.zig");
const Vec3 = m.Vec3;
const Mat4 = m.Mat4;

/// `normal . p + d = 0`; points with a positive signed distance are on the side the normal points to.
pub const Plane = struct {
    normal: Vec3,
    d: f32,

    pub fn fromNormalPoint(normal: Vec3, point: Vec3) Plane {
        const n = normal.normalize(Vec3.unit_y);
        return .{ .normal = n, .d = -n.dot(point) };
    }
    pub fn distance(p: Plane, point: Vec3) f32 {
        return p.normal.dot(point) + p.d;
    }
};

pub const Ray = struct {
    origin: Vec3,
    dir: Vec3,

    pub fn at(r: Ray, t: f32) Vec3 {
        return r.origin.add(r.dir.scale(t));
    }

    fn valid(r: Ray) bool {
        return r.origin.isFinite() and r.dir.isFinite() and r.dir.lengthSq() > 1e-24;
    }

    pub fn intersectPlane(r: Ray, p: Plane) ?f32 {
        if (!r.valid()) return null;
        const denom = p.normal.dot(r.dir);
        if (@abs(denom) < 1e-12) return null; // parallel
        const t = -(p.normal.dot(r.origin) + p.d) / denom;
        return if (t >= 0 and std.math.isFinite(t)) t else null;
    }

    /// Double-sided ray/triangle hit, including the edges. Uses f64 intermediates so the
    /// determinant scales with the triangle and ray without a world-unit epsilon.
    pub fn intersectTriangle(r: Ray, a: Vec3, b: Vec3, c: Vec3) ?f32 {
        if (!r.valid() or !a.isFinite() or !b.isFinite() or !c.isFinite()) return null;
        const V = @Vector(3, f64);
        const from = struct {
            fn vec(v: Vec3) V {
                return .{ v.x, v.y, v.z };
            }
            fn cross(x: V, y: V) V {
                return .{ x[1] * y[2] - x[2] * y[1], x[2] * y[0] - x[0] * y[2], x[0] * y[1] - x[1] * y[0] };
            }
        };
        const ab = from.vec(b) - from.vec(a);
        const ac = from.vec(c) - from.vec(a);
        const direction = from.vec(r.dir);
        const p = from.cross(direction, ac);
        const det = @reduce(.Add, ab * p);
        if (det == 0) return null;
        const offset = from.vec(r.origin) - from.vec(a);
        const u = @reduce(.Add, offset * p) / det;
        if (u < 0 or u > 1) return null;
        const q = from.cross(offset, ab);
        const v = @reduce(.Add, direction * q) / det;
        if (v < 0 or u + v > 1) return null;
        const t: f32 = @floatCast(@reduce(.Add, ac * q) / det);
        return if (t >= 0 and std.math.isFinite(t)) t else null;
    }

    /// Slab test. An origin inside the box hits at t = 0.
    pub fn intersectAabb(r: Ray, box: Aabb) ?f32 {
        if (!r.valid() or !box.isValid()) return null;
        var t_min: f32 = 0;
        var t_max: f32 = std.math.inf(f32);
        const o = [3]f32{ r.origin.x, r.origin.y, r.origin.z };
        const d = [3]f32{ r.dir.x, r.dir.y, r.dir.z };
        const lo = [3]f32{ box.min.x, box.min.y, box.min.z };
        const hi = [3]f32{ box.max.x, box.max.y, box.max.z };
        for (0..3) |i| {
            if (d[i] == 0) {
                if (o[i] < lo[i] or o[i] > hi[i]) return null;
                continue;
            }
            const inv = 1 / d[i];
            var t0 = (lo[i] - o[i]) * inv;
            var t1 = (hi[i] - o[i]) * inv;
            if (t0 > t1) std.mem.swap(f32, &t0, &t1);
            t_min = @max(t_min, t0);
            t_max = @min(t_max, t1);
            if (t_min > t_max) return null;
        }
        return t_min;
    }

    /// The nearest hit at t >= 0; an origin inside the sphere hits where the ray leaves it.
    pub fn intersectSphere(r: Ray, s: Sphere) ?f32 {
        if (!r.valid() or !(s.radius >= 0) or !s.center.isFinite()) return null;
        const oc = r.origin.sub(s.center);
        const a = r.dir.dot(r.dir);
        const b = oc.dot(r.dir);
        const c = oc.dot(oc) - s.radius * s.radius;
        const disc = b * b - a * c;
        if (disc < 0 or !std.math.isFinite(disc)) return null;
        const root = @sqrt(disc);
        const t0 = (-b - root) / a;
        if (t0 >= 0) return t0;
        const t1 = (-b + root) / a;
        return if (t1 >= 0) t1 else null;
    }
};

pub const Aabb = struct {
    min: Vec3,
    max: Vec3,

    pub fn fromCenterHalf(c: Vec3, half: Vec3) Aabb {
        return .{ .min = c.sub(half), .max = c.add(half) };
    }
    pub fn isValid(b: Aabb) bool {
        return b.min.isFinite() and b.max.isFinite() and b.min.x <= b.max.x and b.min.y <= b.max.y and b.min.z <= b.max.z;
    }
    pub fn center(b: Aabb) Vec3 {
        return b.min.add(b.max).scale(0.5);
    }
    pub fn halfExtent(b: Aabb) Vec3 {
        return b.max.sub(b.min).scale(0.5);
    }
    pub fn contains(b: Aabb, p: Vec3) bool {
        return p.x >= b.min.x and p.x <= b.max.x and p.y >= b.min.y and p.y <= b.max.y and p.z >= b.min.z and p.z <= b.max.z;
    }
    /// The box that bounds this one after an affine transform.
    pub fn transform(b: Aabb, mat: Mat4) Aabb {
        const c = mat.transformPoint(b.center());
        const h = b.halfExtent();
        const e: Vec3 = .{
            .x = @abs(mat.m[0]) * h.x + @abs(mat.m[4]) * h.y + @abs(mat.m[8]) * h.z,
            .y = @abs(mat.m[1]) * h.x + @abs(mat.m[5]) * h.y + @abs(mat.m[9]) * h.z,
            .z = @abs(mat.m[2]) * h.x + @abs(mat.m[6]) * h.y + @abs(mat.m[10]) * h.z,
        };
        return fromCenterHalf(c, e);
    }
};

pub const Sphere = struct {
    center: Vec3,
    radius: f32,

    /// The sphere after an affine transform; the radius grows by the largest axis scale.
    pub fn transform(s: Sphere, mat: Mat4) Sphere {
        const sx = Vec3.init(mat.m[0], mat.m[1], mat.m[2]).length();
        const sy = Vec3.init(mat.m[4], mat.m[5], mat.m[6]).length();
        const sz = Vec3.init(mat.m[8], mat.m[9], mat.m[10]).length();
        return .{ .center = mat.transformPoint(s.center), .radius = s.radius * @max(sx, @max(sy, sz)) };
    }
};

test "ray triangle is double sided and returns the unnormalized ray parameter" {
    const r: Ray = .{ .origin = Vec3.init(0.25, 0.25, 4), .dir = Vec3.init(0, 0, -2) };
    try std.testing.expectEqual(@as(?f32, 2), r.intersectTriangle(.zero, .unit_x, .unit_y));
    try std.testing.expectEqual(@as(?f32, 2), r.intersectTriangle(.zero, .unit_y, .unit_x));
    try std.testing.expect(r.intersectTriangle(.zero, .unit_x, .unit_x) == null);
    try std.testing.expect((Ray{ .origin = Vec3.init(0.75, 0.75, 4), .dir = r.dir }).intersectTriangle(.zero, .unit_x, .unit_y) == null);
    try std.testing.expect((Ray{ .origin = r.origin, .dir = r.dir.neg() }).intersectTriangle(.zero, .unit_x, .unit_y) == null);
    try std.testing.expect((Ray{ .origin = r.origin, .dir = .unit_x }).intersectTriangle(.zero, .unit_x, .unit_y) == null);
    try std.testing.expect((Ray{ .origin = r.origin, .dir = .zero }).intersectTriangle(.zero, .unit_x, .unit_y) == null);
}
