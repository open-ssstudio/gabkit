//! Vec3, Vec4, Quat, Mat4 and TRS. Right-handed, Y up, column vectors; `Mat4` is column-major (`m[col * 4 + row]`), so
//! `Mat4.m` uploads to a GPU uniform as is. Every operation is total: degenerate input (zero-length vectors, zero axes,
//! singular matrices) gives a defined result or null, never NaN.

const std = @import("std");

const eps: f32 = 1e-12;

pub const Vec3 = extern struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,

    pub const zero: Vec3 = .{};
    pub const one: Vec3 = .{ .x = 1, .y = 1, .z = 1 };
    pub const unit_x: Vec3 = .{ .x = 1 };
    pub const unit_y: Vec3 = .{ .y = 1 };
    pub const unit_z: Vec3 = .{ .z = 1 };

    pub fn init(x: f32, y: f32, z: f32) Vec3 {
        return .{ .x = x, .y = y, .z = z };
    }
    pub fn splat(v: f32) Vec3 {
        return .{ .x = v, .y = v, .z = v };
    }
    pub fn add(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z };
    }
    pub fn sub(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z };
    }
    pub fn mul(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x * b.x, .y = a.y * b.y, .z = a.z * b.z };
    }
    pub fn scale(a: Vec3, s: f32) Vec3 {
        return .{ .x = a.x * s, .y = a.y * s, .z = a.z * s };
    }
    pub fn neg(a: Vec3) Vec3 {
        return .{ .x = -a.x, .y = -a.y, .z = -a.z };
    }
    pub fn dot(a: Vec3, b: Vec3) f32 {
        return a.x * b.x + a.y * b.y + a.z * b.z;
    }
    pub fn cross(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.y * b.z - a.z * b.y, .y = a.z * b.x - a.x * b.z, .z = a.x * b.y - a.y * b.x };
    }
    pub fn lengthSq(a: Vec3) f32 {
        return a.dot(a);
    }
    pub fn length(a: Vec3) f32 {
        return @sqrt(a.dot(a));
    }
    pub fn lerp(a: Vec3, b: Vec3, t: f32) Vec3 {
        return a.add(b.sub(a).scale(t));
    }
    pub fn min(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = @min(a.x, b.x), .y = @min(a.y, b.y), .z = @min(a.z, b.z) };
    }
    pub fn max(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = @max(a.x, b.x), .y = @max(a.y, b.y), .z = @max(a.z, b.z) };
    }
    /// Unit vector, or null when the length is zero or not finite.
    pub fn normalizeOrNull(a: Vec3) ?Vec3 {
        const l2 = a.lengthSq();
        if (!(l2 > eps) or !std.math.isFinite(l2)) return null;
        return a.scale(1 / @sqrt(l2));
    }
    /// Unit vector, or `fallback` for a degenerate input.
    pub fn normalize(a: Vec3, fallback: Vec3) Vec3 {
        return a.normalizeOrNull() orelse fallback;
    }
    pub fn isFinite(a: Vec3) bool {
        return std.math.isFinite(a.x) and std.math.isFinite(a.y) and std.math.isFinite(a.z);
    }
};

pub const Vec4 = extern struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,
    w: f32 = 0,

    pub fn init(x: f32, y: f32, z: f32, w: f32) Vec4 {
        return .{ .x = x, .y = y, .z = z, .w = w };
    }
    pub fn fromVec3(v: Vec3, w: f32) Vec4 {
        return .{ .x = v.x, .y = v.y, .z = v.z, .w = w };
    }
    pub fn xyz(a: Vec4) Vec3 {
        return .{ .x = a.x, .y = a.y, .z = a.z };
    }
    pub fn dot(a: Vec4, b: Vec4) f32 {
        return a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w;
    }
    pub fn add(a: Vec4, b: Vec4) Vec4 {
        return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z, .w = a.w + b.w };
    }
    pub fn sub(a: Vec4, b: Vec4) Vec4 {
        return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z, .w = a.w - b.w };
    }
    pub fn scale(a: Vec4, s: f32) Vec4 {
        return .{ .x = a.x * s, .y = a.y * s, .z = a.z * s, .w = a.w * s };
    }
};

/// Rotation quaternion, x y z w with w the scalar part (the glTF and GKMS order). `a.mul(b)` applies `b` first.
pub const Quat = extern struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,
    w: f32 = 1,

    pub const identity: Quat = .{};

    pub fn init(x: f32, y: f32, z: f32, w: f32) Quat {
        return .{ .x = x, .y = y, .z = z, .w = w };
    }
    /// Rotation by `radians` about `axis` (right-handed: counter-clockwise looking down the axis). A zero axis gives identity.
    pub fn fromAxisAngle(axis: Vec3, radians: f32) Quat {
        const n = axis.normalizeOrNull() orelse return identity;
        if (!std.math.isFinite(radians)) return identity;
        const h = radians * 0.5;
        const s = @sin(h);
        return .{ .x = n.x * s, .y = n.y * s, .z = n.z * s, .w = @cos(h) };
    }
    /// Euler angles in radians: roll about Z first, then pitch about X, then yaw about Y (YXZ, the usual camera order),
    /// that is `yaw(Y) * pitch(X) * roll(Z)`.
    pub fn fromEuler(pitch: f32, yaw: f32, roll: f32) Quat {
        const qy = fromAxisAngle(Vec3.unit_y, yaw);
        const qx = fromAxisAngle(Vec3.unit_x, pitch);
        const qz = fromAxisAngle(Vec3.unit_z, roll);
        return qy.mul(qx).mul(qz).normalize();
    }
    pub fn mul(a: Quat, b: Quat) Quat {
        return .{
            .x = a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
            .y = a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
            .z = a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
            .w = a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z,
        };
    }
    pub fn conjugate(a: Quat) Quat {
        return .{ .x = -a.x, .y = -a.y, .z = -a.z, .w = a.w };
    }
    pub fn dot(a: Quat, b: Quat) f32 {
        return a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w;
    }
    /// Unit quaternion; identity for a zero or non-finite input.
    pub fn normalize(a: Quat) Quat {
        const l2 = a.dot(a);
        if (!(l2 > eps) or !std.math.isFinite(l2)) return identity;
        const inv = 1 / @sqrt(l2);
        return .{ .x = a.x * inv, .y = a.y * inv, .z = a.z * inv, .w = a.w * inv };
    }
    /// Rotates `v` by the unit quaternion `a`.
    pub fn rotate(a: Quat, v: Vec3) Vec3 {
        const q: Vec3 = .{ .x = a.x, .y = a.y, .z = a.z };
        const t = q.cross(v).scale(2);
        return v.add(t.scale(a.w)).add(q.cross(t));
    }
    /// Shortest-arc spherical interpolation of unit quaternions.
    pub fn slerp(a: Quat, b: Quat, t: f32) Quat {
        var d = a.dot(b);
        var bb = b;
        if (d < 0) {
            d = -d;
            bb = .{ .x = -b.x, .y = -b.y, .z = -b.z, .w = -b.w };
        }
        if (d > 0.9995) { // nearly parallel: nlerp, and the sine below would vanish
            return (Quat{ .x = a.x + (bb.x - a.x) * t, .y = a.y + (bb.y - a.y) * t, .z = a.z + (bb.z - a.z) * t, .w = a.w + (bb.w - a.w) * t }).normalize();
        }
        const theta = std.math.acos(@min(d, 1));
        const s = @sin(theta);
        const wa = @sin((1 - t) * theta) / s;
        const wb = @sin(t * theta) / s;
        return (Quat{ .x = a.x * wa + bb.x * wb, .y = a.y * wa + bb.y * wb, .z = a.z * wa + bb.z * wb, .w = a.w * wa + bb.w * wb }).normalize();
    }
    pub fn isFinite(a: Quat) bool {
        return std.math.isFinite(a.x + a.y + a.z + a.w);
    }
};

/// Column-major 4x4; `m[col * 4 + row]`.
pub const Mat4 = extern struct {
    m: [16]f32,

    pub const identity: Mat4 = .{ .m = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 } };

    pub fn at(a: Mat4, r: usize, c: usize) f32 {
        return a.m[c * 4 + r];
    }
    pub fn row(a: Mat4, r: usize) Vec4 {
        return .{ .x = a.m[r], .y = a.m[4 + r], .z = a.m[8 + r], .w = a.m[12 + r] };
    }
    pub fn column(a: Mat4, c: usize) Vec4 {
        return .{ .x = a.m[c * 4], .y = a.m[c * 4 + 1], .z = a.m[c * 4 + 2], .w = a.m[c * 4 + 3] };
    }

    /// `a * b`: applies `b` first.
    pub fn mul(a: Mat4, b: Mat4) Mat4 {
        var out: Mat4 = undefined;
        for (0..4) |c| {
            for (0..4) |r| {
                var s: f32 = 0;
                for (0..4) |k| s += a.m[k * 4 + r] * b.m[c * 4 + k];
                out.m[c * 4 + r] = s;
            }
        }
        return out;
    }
    pub fn mulVec4(a: Mat4, v: Vec4) Vec4 {
        return .{
            .x = a.m[0] * v.x + a.m[4] * v.y + a.m[8] * v.z + a.m[12] * v.w,
            .y = a.m[1] * v.x + a.m[5] * v.y + a.m[9] * v.z + a.m[13] * v.w,
            .z = a.m[2] * v.x + a.m[6] * v.y + a.m[10] * v.z + a.m[14] * v.w,
            .w = a.m[3] * v.x + a.m[7] * v.y + a.m[11] * v.z + a.m[15] * v.w,
        };
    }
    /// A point through an affine matrix (w = 1, no divide).
    pub fn transformPoint(a: Mat4, p: Vec3) Vec3 {
        return a.mulVec4(Vec4.fromVec3(p, 1)).xyz();
    }
    /// A direction through the upper 3x3 (w = 0).
    pub fn transformDir(a: Mat4, d: Vec3) Vec3 {
        return a.mulVec4(Vec4.fromVec3(d, 0)).xyz();
    }
    pub fn transpose(a: Mat4) Mat4 {
        var out: Mat4 = undefined;
        for (0..4) |c| for (0..4) |r| {
            out.m[c * 4 + r] = a.m[r * 4 + c];
        };
        return out;
    }
    pub fn translation(t: Vec3) Mat4 {
        var out = identity;
        out.m[12] = t.x;
        out.m[13] = t.y;
        out.m[14] = t.z;
        return out;
    }
    pub fn scaling(s: Vec3) Mat4 {
        var out = identity;
        out.m[0] = s.x;
        out.m[5] = s.y;
        out.m[10] = s.z;
        return out;
    }
    pub fn fromQuat(q: Quat) Mat4 {
        return fromTrs(.{ .rotation = q });
    }
    pub fn fromTrs(t: Trs) Mat4 {
        const q = t.rotation.normalize();
        const xx = q.x * q.x;
        const yy = q.y * q.y;
        const zz = q.z * q.z;
        const xy = q.x * q.y;
        const xz = q.x * q.z;
        const yz = q.y * q.z;
        const wx = q.w * q.x;
        const wy = q.w * q.y;
        const wz = q.w * q.z;
        return .{ .m = .{
            (1 - 2 * (yy + zz)) * t.scale.x, 2 * (xy + wz) * t.scale.x,       2 * (xz - wy) * t.scale.x,       0,
            2 * (xy - wz) * t.scale.y,       (1 - 2 * (xx + zz)) * t.scale.y, 2 * (yz + wx) * t.scale.y,       0,
            2 * (xz + wy) * t.scale.z,       2 * (yz - wx) * t.scale.z,       (1 - 2 * (xx + yy)) * t.scale.z, 0,
            t.translation.x,                 t.translation.y,                 t.translation.z,                 1,
        } };
    }

    /// The inverse, or null when the matrix is singular or not finite (the determinant is below 1e-30).
    pub fn inverse(a: Mat4) ?Mat4 {
        const m = a.m;
        var inv: [16]f32 = undefined;
        inv[0] = m[5] * m[10] * m[15] - m[5] * m[11] * m[14] - m[9] * m[6] * m[15] + m[9] * m[7] * m[14] + m[13] * m[6] * m[11] - m[13] * m[7] * m[10];
        inv[4] = -m[4] * m[10] * m[15] + m[4] * m[11] * m[14] + m[8] * m[6] * m[15] - m[8] * m[7] * m[14] - m[12] * m[6] * m[11] + m[12] * m[7] * m[10];
        inv[8] = m[4] * m[9] * m[15] - m[4] * m[11] * m[13] - m[8] * m[5] * m[15] + m[8] * m[7] * m[13] + m[12] * m[5] * m[11] - m[12] * m[7] * m[9];
        inv[12] = -m[4] * m[9] * m[14] + m[4] * m[10] * m[13] + m[8] * m[5] * m[14] - m[8] * m[6] * m[13] - m[12] * m[5] * m[10] + m[12] * m[6] * m[9];
        inv[1] = -m[1] * m[10] * m[15] + m[1] * m[11] * m[14] + m[9] * m[2] * m[15] - m[9] * m[3] * m[14] - m[13] * m[2] * m[11] + m[13] * m[3] * m[10];
        inv[5] = m[0] * m[10] * m[15] - m[0] * m[11] * m[14] - m[8] * m[2] * m[15] + m[8] * m[3] * m[14] + m[12] * m[2] * m[11] - m[12] * m[3] * m[10];
        inv[9] = -m[0] * m[9] * m[15] + m[0] * m[11] * m[13] + m[8] * m[1] * m[15] - m[8] * m[3] * m[13] - m[12] * m[1] * m[11] + m[12] * m[3] * m[9];
        inv[13] = m[0] * m[9] * m[14] - m[0] * m[10] * m[13] - m[8] * m[1] * m[14] + m[8] * m[2] * m[13] + m[12] * m[1] * m[10] - m[12] * m[2] * m[9];
        inv[2] = m[1] * m[6] * m[15] - m[1] * m[7] * m[14] - m[5] * m[2] * m[15] + m[5] * m[3] * m[14] + m[13] * m[2] * m[7] - m[13] * m[3] * m[6];
        inv[6] = -m[0] * m[6] * m[15] + m[0] * m[7] * m[14] + m[4] * m[2] * m[15] - m[4] * m[3] * m[14] - m[12] * m[2] * m[7] + m[12] * m[3] * m[6];
        inv[10] = m[0] * m[5] * m[15] - m[0] * m[7] * m[13] - m[4] * m[1] * m[15] + m[4] * m[3] * m[13] + m[12] * m[1] * m[7] - m[12] * m[3] * m[5];
        inv[14] = -m[0] * m[5] * m[14] + m[0] * m[6] * m[13] + m[4] * m[1] * m[14] - m[4] * m[2] * m[13] - m[12] * m[1] * m[6] + m[12] * m[2] * m[5];
        inv[3] = -m[1] * m[6] * m[11] + m[1] * m[7] * m[10] + m[5] * m[2] * m[11] - m[5] * m[3] * m[10] - m[9] * m[2] * m[7] + m[9] * m[3] * m[6];
        inv[7] = m[0] * m[6] * m[11] - m[0] * m[7] * m[10] - m[4] * m[2] * m[11] + m[4] * m[3] * m[10] + m[8] * m[2] * m[7] - m[8] * m[3] * m[6];
        inv[11] = -m[0] * m[5] * m[11] + m[0] * m[7] * m[9] + m[4] * m[1] * m[11] - m[4] * m[3] * m[9] - m[8] * m[1] * m[7] + m[8] * m[3] * m[5];
        inv[15] = m[0] * m[5] * m[10] - m[0] * m[6] * m[9] - m[4] * m[1] * m[10] + m[4] * m[2] * m[9] + m[8] * m[1] * m[6] - m[8] * m[2] * m[5];
        const det = m[0] * inv[0] + m[1] * inv[4] + m[2] * inv[8] + m[3] * inv[12];
        if (!(@abs(det) > 1e-30) or !std.math.isFinite(det)) return null;
        const d = 1 / det;
        for (&inv) |*x| x.* *= d;
        for (inv) |x| if (!std.math.isFinite(x)) return null;
        return .{ .m = inv };
    }

    /// View matrix of a camera at `eye` looking at `target`, right-handed: the camera looks down -Z, +Y is up. A zero
    /// view direction looks down -Z; an `up` parallel to the view direction is replaced by an axis that is not.
    pub fn lookAt(eye: Vec3, target: Vec3, up: Vec3) Mat4 {
        const f = target.sub(eye).normalize(Vec3.init(0, 0, -1));
        var r = f.cross(up).normalizeOrNull();
        if (r == null) {
            const alt: Vec3 = if (@abs(f.y) < 0.99) Vec3.unit_y else Vec3.unit_z;
            r = f.cross(alt).normalize(Vec3.unit_x);
        }
        const s = r.?;
        const u = s.cross(f);
        return .{ .m = .{
            s.x, u.x, -f.x, 0,
            s.y, u.y, -f.y, 0,
            s.z, u.z, -f.z, 0,
            -s.dot(eye), -u.dot(eye), f.dot(eye), 1,
        } };
    }
};

/// Translation, rotation, scale; composed as `T * R * S`.
pub const Trs = extern struct {
    translation: Vec3 = Vec3.zero,
    rotation: Quat = Quat.identity,
    scale: Vec3 = Vec3.one,

    pub const identity: Trs = .{};

    pub fn toMat4(t: Trs) Mat4 {
        return Mat4.fromTrs(t);
    }
    pub fn isFinite(t: Trs) bool {
        return t.translation.isFinite() and t.rotation.isFinite() and t.scale.isFinite();
    }
};
