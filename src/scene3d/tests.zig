const std = @import("std");
const testing = std.testing;
const math = @import("math.zig");
const geom = @import("geom.zig");
const camera = @import("camera.zig");
const frustum = @import("frustum.zig");
const scene = @import("scene.zig");
const gk_mesh = @import("gk_mesh");

const Vec3 = math.Vec3;
const Vec4 = math.Vec4;
const Quat = math.Quat;
const Mat4 = math.Mat4;
const Trs = math.Trs;
const Camera = camera.Camera;

fn near(a: f32, b: f32, tol: f32) !void {
    try testing.expect(@abs(a - b) <= tol);
}
fn nearVec(a: Vec3, b: Vec3, tol: f32) !void {
    try near(a.x, b.x, tol);
    try near(a.y, b.y, tol);
    try near(a.z, b.z, tol);
}
fn finiteMat(a: Mat4) bool {
    for (a.m) |x| if (!std.math.isFinite(x)) return false;
    return true;
}

// --- math ----------------------------------------------------------------------------------------------------------

test "quaternions: axis-angle rotates right-handed, euler order is yaw * pitch * roll" {
    const q = Quat.fromAxisAngle(Vec3.unit_y, std.math.pi / 2.0);
    try nearVec(q.rotate(Vec3.unit_x), Vec3.init(0, 0, -1), 1e-6); // +90 degrees about Y turns +X to -Z
    try nearVec(Quat.fromAxisAngle(Vec3.unit_z, std.math.pi / 2.0).rotate(Vec3.unit_x), Vec3.unit_y, 1e-6);
    // Euler: roll first (about Z), then pitch (X), then yaw (Y).
    const e = Quat.fromEuler(std.math.pi / 2.0, std.math.pi / 2.0, 0);
    const manual = Quat.fromAxisAngle(Vec3.unit_y, std.math.pi / 2.0).rotate(Quat.fromAxisAngle(Vec3.unit_x, std.math.pi / 2.0).rotate(Vec3.unit_z));
    try nearVec(e.rotate(Vec3.unit_z), manual, 1e-6);
    // Composition and conjugate.
    const a = Quat.fromAxisAngle(Vec3.init(1, 2, 3), 0.7);
    const b = Quat.fromAxisAngle(Vec3.init(-1, 0, 2), 1.9);
    const v = Vec3.init(0.3, -2, 5);
    try nearVec(a.mul(b).rotate(v), a.rotate(b.rotate(v)), 1e-5);
    try nearVec(a.conjugate().rotate(a.rotate(v)), v, 1e-5);
    // slerp ends and midpoint.
    const half = Quat.slerp(Quat.identity, Quat.fromAxisAngle(Vec3.unit_y, 1.0), 0.5);
    try near(half.dot(Quat.fromAxisAngle(Vec3.unit_y, 0.5)), 1, 1e-6);
    try near(Quat.slerp(a, b, 0).dot(a), 1, 1e-6);
    try near(Quat.slerp(a, b, 1).dot(b), 1, 1e-6);
}

test "matrices: TRS composes T*R*S, matches the quaternion, inverts" {
    const trs: Trs = .{ .translation = Vec3.init(1, 2, 3), .rotation = Quat.fromAxisAngle(Vec3.unit_y, std.math.pi / 2.0), .scale = Vec3.init(2, 1, 1) };
    const mat = trs.toMat4();
    // Scale first (x 2), then rotate (+X to -Z), then translate.
    try nearVec(mat.transformPoint(Vec3.unit_x), Vec3.init(1, 2, 3 - 2), 1e-6);
    try nearVec(mat.transformDir(Vec3.unit_x), Vec3.init(0, 0, -2), 1e-6);
    const inv = mat.inverse().?;
    try nearVec(inv.transformPoint(mat.transformPoint(Vec3.init(4, -5, 6))), Vec3.init(4, -5, 6), 1e-5);
    const id = mat.mul(inv);
    for (0..4) |c| for (0..4) |r| try near(id.at(r, c), if (r == c) 1 else 0, 1e-5);
    try testing.expectEqual(mat.m, mat.transpose().transpose().m);
    // Column-major layout: the translation is in m[12..15].
    try testing.expectEqual(@as(f32, 1), mat.m[12]);
    try testing.expectEqual(@as(f32, 3), mat.m[14]);
}

test "degenerate input never produces NaN" {
    const zero_axis = Quat.fromAxisAngle(Vec3.zero, 1);
    try testing.expect(zero_axis.isFinite() and zero_axis.w == 1);
    try testing.expect(Quat.fromAxisAngle(Vec3.unit_y, std.math.nan(f32)).isFinite());
    try testing.expect(Quat.init(0, 0, 0, 0).normalize().w == 1);
    try testing.expect(Quat.init(std.math.inf(f32), 0, 0, 0).normalize().isFinite());
    try testing.expect(Vec3.zero.normalize(Vec3.unit_x).x == 1);
    try testing.expect(Vec3.zero.normalizeOrNull() == null);
    // A scale of zero is a legal (flat) matrix, but not invertible.
    const flat = (Trs{ .scale = Vec3.init(0, 1, 1) }).toMat4();
    try testing.expect(finiteMat(flat) and flat.inverse() == null);
    try testing.expect((Mat4{ .m = @splat(0) }).inverse() == null);
    // lookAt: eye == target, up parallel to the view direction.
    try testing.expect(finiteMat(Mat4.lookAt(Vec3.one, Vec3.one, Vec3.unit_y)));
    const v = Mat4.lookAt(Vec3.zero, Vec3.unit_y, Vec3.unit_y);
    try testing.expect(finiteMat(v));
    try nearVec(v.transformDir(Vec3.unit_y), Vec3.init(0, 0, -1), 1e-6); // still looks along the requested direction
    // slerp of opposite and equal quaternions stays finite.
    const q = Quat.fromAxisAngle(Vec3.unit_x, 1);
    try testing.expect(Quat.slerp(q, q, 0.3).isFinite() and Quat.slerp(q, Quat.init(-q.x, -q.y, -q.z, -q.w), 0.5).isFinite());
}

test "lookAt: right-handed view, -Z forward" {
    const view = Mat4.lookAt(Vec3.init(0, 0, 5), Vec3.zero, Vec3.unit_y);
    try nearVec(view.transformPoint(Vec3.zero), Vec3.init(0, 0, -5), 1e-6); // the target is 5 ahead (-Z)
    try nearVec(view.transformPoint(Vec3.init(1, 0, 5)), Vec3.init(1, 0, 0), 1e-6); // +X stays right
    try nearVec(view.transformPoint(Vec3.init(0, 1, 5)), Vec3.init(0, 1, 0), 1e-6); // +Y stays up
    const side = Mat4.lookAt(Vec3.init(10, 0, 0), Vec3.zero, Vec3.unit_y);
    try nearVec(side.transformPoint(Vec3.zero), Vec3.init(0, 0, -10), 1e-5);
}

// --- camera --------------------------------------------------------------------------------------------------------

test "reversed-Z: near maps to 1 and far to 0 on both clip spaces, perspective and ortho" {
    for ([_]camera.ClipSpace{ .vulkan, .metal }) |clip| {
        var cams = [_]Camera{ Camera.perspective(1.0, 1.5, 0.5, 200, clip), Camera.ortho(10, 1.5, 0.5, 200, clip) };
        for (&cams) |*c| {
            c.lookAt(Vec3.zero, Vec3.init(0, 0, -1), Vec3.unit_y);
            const vp = c.viewProjection();
            const n = vp.mulVec4(Vec4.init(0, 0, -0.5, 1));
            const f = vp.mulVec4(Vec4.init(0, 0, -200, 1));
            try near(n.z / n.w, 1, 1e-5);
            try near(f.z / f.w, 0, 1e-5);
            const mid = vp.mulVec4(Vec4.init(0, 0, -20, 1));
            const d = mid.z / mid.w;
            try testing.expect(d > 0 and d < 1);
        }
    }
}

test "clip spaces differ only in the y flip" {
    const v = Camera.perspective(1.0, 1.0, 0.1, 100, .vulkan);
    const mtl = Camera.perspective(1.0, 1.0, 0.1, 100, .metal);
    const pv = v.projectionMatrix();
    const pm = mtl.projectionMatrix();
    try testing.expectEqual(-pm.m[5], pv.m[5]);
    for ([_]usize{ 0, 10, 11, 14 }) |i| try testing.expectEqual(pm.m[i], pv.m[i]);
    // A point above the axis is in the upper half of the screen in both.
    for ([_]camera.ClipSpace{ .vulkan, .metal }) |clip| {
        var c = Camera.perspective(1.0, 1.0, 0.1, 100, clip);
        c.lookAt(Vec3.zero, Vec3.init(0, 0, -1), Vec3.unit_y);
        const vp: camera.Viewport = .{ .width = 200, .height = 100 };
        const up = c.project(Vec3.init(0, 1, -5), vp).?;
        const down = c.project(Vec3.init(0, -1, -5), vp).?;
        try testing.expect(up.y < 50 and down.y > 50); // screen y grows downwards
        const right = c.project(Vec3.init(1, 0, -5), vp).?;
        try testing.expect(right.x > 100);
    }
}

test "project and unproject round trip, the ray passes through the point" {
    for ([_]camera.ClipSpace{ .vulkan, .metal }) |clip| {
        var c = Camera.perspective(0.9, 16.0 / 9.0, 0.1, 500, clip);
        c.lookAt(Vec3.init(3, 4, 10), Vec3.init(0, 1, 0), Vec3.unit_y);
        const vp: camera.Viewport = .{ .x = 10, .y = 20, .width = 1280, .height = 720 };
        const target = Vec3.init(1, 2, -3);
        const p = c.project(target, vp).?;
        try testing.expect(p.depth > 0 and p.depth < 1);
        const ray = c.unproject(p.x, p.y, vp).?;
        try near(ray.dir.length(), 1, 1e-5);
        const eye = c.position().?;
        try nearVec(eye, Vec3.init(3, 4, 10), 1e-4);
        // The ray hits a small sphere at the point; its origin lies on the near plane, in front of the eye.
        try testing.expect(ray.intersectSphere(.{ .center = target, .radius = 0.05 }) != null);
        try testing.expect(ray.origin.sub(eye).length() > 0.09);
        // The viewport centre looks along the camera's forward.
        const mid = c.unproject(10 + 640, 20 + 360, vp).?;
        try nearVec(mid.dir, Vec3.init(-3, -3, -10).normalize(Vec3.zero), 1e-4);
    }
    // Orthographic: parallel rays.
    var o = Camera.ortho(10, 1.0, 0.1, 100, .vulkan);
    o.lookAt(Vec3.init(0, 0, 10), Vec3.zero, Vec3.unit_y);
    const vp: camera.Viewport = .{ .width = 100, .height = 100 };
    const r1 = o.unproject(10, 10, vp).?;
    const r2 = o.unproject(90, 60, vp).?;
    try nearVec(r1.dir, r2.dir, 1e-5);
    try nearVec(r1.dir, Vec3.init(0, 0, -1), 1e-5);
    const p = o.project(Vec3.init(2.5, 0, 0), vp).?;
    try near(p.x, 75, 1e-3);
    try near(p.y, 50, 1e-3);
}

test "project is null behind the camera, unproject is null for an empty viewport" {
    var c = Camera.perspective(1.0, 1.0, 0.1, 100, .vulkan);
    c.lookAt(Vec3.zero, Vec3.init(0, 0, -1), Vec3.unit_y);
    const vp: camera.Viewport = .{ .width = 100, .height = 100 };
    try testing.expect(c.project(Vec3.init(0, 0, 5), vp) == null);
    try testing.expect(c.project(Vec3.init(std.math.nan(f32), 0, -1), vp) == null);
    try testing.expect(c.unproject(1, 1, .{ .width = 0, .height = 100 }) == null);
    try testing.expect(c.unproject(std.math.nan(f32), 1, vp) == null);
}

test "a far plane near the f32 limit keeps the projection finite" {
    for ([_]camera.ClipSpace{ .vulkan, .metal }) |clip| {
        const c = Camera.perspective(1.0, 1.5, 10, 3e38, clip);
        try testing.expect(finiteMat(c.projectionMatrix()));
        const vp = c.projectionMatrix().mulVec4(Vec4.init(0, 0, -10, 1));
        try near(vp.z / vp.w, 1, 1e-4);
    }
}

test "constructors sanitize degenerate parameters" {
    const nan = std.math.nan(f32);
    const cams = [_]Camera{
        Camera.perspective(0, 0, 0, 0, .vulkan),
        Camera.perspective(nan, nan, nan, nan, .metal),
        Camera.perspective(10, -1, -1, -5, .vulkan),
        Camera.ortho(0, 0, nan, nan, .metal),
        Camera.ortho(-4, -4, 5, 1, .vulkan),
    };
    for (cams) |c| {
        try testing.expect(finiteMat(c.projectionMatrix()) and finiteMat(c.viewProjection()));
    }
    var c = Camera.perspective(1, 1, 0.1, 10, .vulkan);
    c.setAspect(0);
    try testing.expect(finiteMat(c.projectionMatrix()));
    c.setWorld(Mat4{ .m = @splat(0) }); // singular: ignored
    try testing.expect(finiteMat(c.view));
    c.setWorld(Mat4.translation(Vec3.init(0, 0, 3)));
    try nearVec(c.position().?, Vec3.init(0, 0, 3), 1e-6);
}

// --- frustum -------------------------------------------------------------------------------------------------------

test "frustum culls boxes and spheres (perspective, both clip spaces)" {
    for ([_]camera.ClipSpace{ .vulkan, .metal }) |clip| {
        var c = Camera.perspective(std.math.pi / 2.0, 1.0, 1, 100, clip);
        c.lookAt(Vec3.zero, Vec3.init(0, 0, -1), Vec3.unit_y);
        const fr = frustum.Frustum.fromViewProjection(c.viewProjection());
        for (fr.planes) |p| try near(p.normal.length(), 1, 1e-5);
        try testing.expect(fr.containsPoint(Vec3.init(0, 0, -10)));
        try testing.expect(!fr.containsPoint(Vec3.init(0, 0, 1))); // behind
        try testing.expect(!fr.containsPoint(Vec3.init(0, 0, -0.5))); // before the near plane
        try testing.expect(!fr.containsPoint(Vec3.init(0, 0, -101))); // beyond the far plane
        try testing.expect(!fr.containsPoint(Vec3.init(20, 0, -10))); // off to the right (45 degree half angle)
        try testing.expect(fr.containsPoint(Vec3.init(9, 9, -10)));

        const inside = geom.Aabb.fromCenterHalf(Vec3.init(0, 0, -20), Vec3.splat(1));
        try testing.expectEqual(frustum.Visibility.inside, fr.cullAabb(inside));
        const straddle = geom.Aabb.fromCenterHalf(Vec3.init(0, 0, -100), Vec3.splat(5));
        try testing.expectEqual(frustum.Visibility.intersecting, fr.cullAabb(straddle));
        try testing.expectEqual(frustum.Visibility.outside, fr.cullAabb(geom.Aabb.fromCenterHalf(Vec3.init(0, 0, 10), Vec3.splat(1))));
        try testing.expectEqual(frustum.Visibility.outside, fr.cullAabb(geom.Aabb.fromCenterHalf(Vec3.init(-50, 0, -10), Vec3.splat(1))));

        try testing.expectEqual(frustum.Visibility.inside, fr.cullSphere(.{ .center = Vec3.init(0, 0, -20), .radius = 1 }));
        try testing.expectEqual(frustum.Visibility.intersecting, fr.cullSphere(.{ .center = Vec3.init(0, 0, -0.5), .radius = 1 }));
        try testing.expectEqual(frustum.Visibility.outside, fr.cullSphere(.{ .center = Vec3.init(0, 30, -10), .radius = 1 }));
        // Reversed-Z: the near plane faces +Z side inward, the far plane the other way.
        try testing.expect(fr.side(.near).normal.z < 0 and fr.side(.far).normal.z > 0);
    }
}

test "frustum of an orthographic camera and of a degenerate matrix" {
    var c = Camera.ortho(10, 1, 1, 50, .metal);
    c.lookAt(Vec3.zero, Vec3.init(0, 0, -1), Vec3.unit_y);
    const fr = frustum.Frustum.fromViewProjection(c.viewProjection());
    try testing.expect(fr.containsPoint(Vec3.init(4.9, -4.9, -2)));
    try testing.expect(!fr.containsPoint(Vec3.init(5.1, 0, -2)));
    try testing.expectEqual(frustum.Visibility.outside, fr.cullSphere(.{ .center = Vec3.init(0, 0, -60), .radius = 1 }));
    // A zero matrix has no volume; it must not produce NaN planes or panic.
    const z = frustum.Frustum.fromViewProjection(.{ .m = @splat(0) });
    for (z.planes) |p| try testing.expect(std.math.isFinite(p.normal.x) and std.math.isFinite(p.d));
    _ = z.cullAabb(geom.Aabb.fromCenterHalf(Vec3.zero, Vec3.one));
}

test "aabb and sphere transform" {
    const box = geom.Aabb.fromCenterHalf(Vec3.zero, Vec3.init(1, 2, 3));
    const rot = Mat4.fromQuat(Quat.fromAxisAngle(Vec3.unit_y, std.math.pi / 2.0)).mul(Mat4.translation(Vec3.init(10, 0, 0)));
    const t = box.transform(Mat4.translation(Vec3.init(10, 0, 0)).mul(Mat4.fromQuat(Quat.fromAxisAngle(Vec3.unit_y, std.math.pi / 2.0))));
    try nearVec(t.min, Vec3.init(7, -2, -1), 1e-5);
    try nearVec(t.max, Vec3.init(13, 2, 1), 1e-5);
    _ = rot;
    const s = geom.Sphere.transform(.{ .center = Vec3.unit_x, .radius = 2 }, (Trs{ .translation = Vec3.unit_y, .scale = Vec3.init(1, 3, 2) }).toMat4());
    try nearVec(s.center, Vec3.init(1, 1, 0), 1e-6);
    try near(s.radius, 6, 1e-6);
}

// --- ray tests -----------------------------------------------------------------------------------------------------

test "ray-plane, ray-aabb, ray-sphere" {
    const floor = geom.Plane.fromNormalPoint(Vec3.unit_y, Vec3.zero);
    const down: geom.Ray = .{ .origin = Vec3.init(1, 5, 2), .dir = Vec3.init(0, -1, 0) };
    try near(down.intersectPlane(floor).?, 5, 1e-6);
    try testing.expect((geom.Ray{ .origin = Vec3.init(0, 5, 0), .dir = Vec3.unit_y }).intersectPlane(floor) == null); // away
    try testing.expect((geom.Ray{ .origin = Vec3.init(0, 5, 0), .dir = Vec3.unit_x }).intersectPlane(floor) == null); // parallel

    const box = geom.Aabb.fromCenterHalf(Vec3.init(0, 0, -10), Vec3.splat(1));
    try near((geom.Ray{ .origin = Vec3.zero, .dir = Vec3.init(0, 0, -1) }).intersectAabb(box).?, 9, 1e-6);
    try testing.expect((geom.Ray{ .origin = Vec3.zero, .dir = Vec3.init(0, 1, -1) }).intersectAabb(box) == null);
    try testing.expect((geom.Ray{ .origin = Vec3.zero, .dir = Vec3.unit_z }).intersectAabb(box) == null); // box behind
    try testing.expectEqual(@as(f32, 0), (geom.Ray{ .origin = Vec3.init(0, 0, -10), .dir = Vec3.unit_x }).intersectAabb(box).?); // inside
    // An axis-aligned ray outside the slab on an axis with a zero direction component misses.
    try testing.expect((geom.Ray{ .origin = Vec3.init(5, 0, 0), .dir = Vec3.init(0, 0, -1) }).intersectAabb(box) == null);

    const ball: geom.Sphere = .{ .center = Vec3.init(0, 0, -10), .radius = 2 };
    try near((geom.Ray{ .origin = Vec3.zero, .dir = Vec3.init(0, 0, -1) }).intersectSphere(ball).?, 8, 1e-5);
    try near((geom.Ray{ .origin = Vec3.init(0, 0, -10), .dir = Vec3.init(0, 0, -1) }).intersectSphere(ball).?, 2, 1e-5); // from inside
    try testing.expect((geom.Ray{ .origin = Vec3.zero, .dir = Vec3.init(0, 1, 0) }).intersectSphere(ball) == null);
    try testing.expect((geom.Ray{ .origin = Vec3.zero, .dir = Vec3.unit_z }).intersectSphere(ball) == null);
    // Degenerate rays and shapes never hit and never produce NaN.
    const bad: geom.Ray = .{ .origin = Vec3.zero, .dir = Vec3.zero };
    try testing.expect(bad.intersectPlane(floor) == null and bad.intersectAabb(box) == null and bad.intersectSphere(ball) == null);
    const nan_ray: geom.Ray = .{ .origin = Vec3.init(std.math.nan(f32), 0, 0), .dir = Vec3.unit_x };
    try testing.expect(nan_ray.intersectSphere(ball) == null and nan_ray.intersectAabb(box) == null);
    try testing.expect((geom.Ray{ .origin = Vec3.zero, .dir = Vec3.unit_x }).intersectAabb(.{ .min = Vec3.one, .max = Vec3.zero }) == null); // inverted box
    try testing.expect((geom.Ray{ .origin = Vec3.zero, .dir = Vec3.unit_x }).intersectSphere(.{ .center = Vec3.zero, .radius = -1 }) == null);
}

test "picking: a screen ray hits the floor where the point projects from" {
    var c = Camera.perspective(1.0, 1.0, 0.1, 100, .vulkan);
    c.lookAt(Vec3.init(0, 10, 10), Vec3.zero, Vec3.unit_y);
    const vp: camera.Viewport = .{ .width = 400, .height = 400 };
    const spot = Vec3.init(2, 0, -1);
    const px = c.project(spot, vp).?;
    const ray = c.unproject(px.x, px.y, vp).?;
    const t = ray.intersectPlane(geom.Plane.fromNormalPoint(Vec3.unit_y, Vec3.zero)).?;
    try nearVec(ray.at(t), spot, 1e-3);
}

// --- scene ---------------------------------------------------------------------------------------------------------

test "scene: world matrices propagate parent to child, only dirty branches are recomputed" {
    var s = try scene.Scene.init(testing.allocator, 8);
    defer s.deinit(testing.allocator);
    const root = try s.add(null, .{ .translation = Vec3.init(10, 0, 0) });
    const arm = try s.add(root, .{ .translation = Vec3.init(0, 2, 0), .rotation = Quat.fromAxisAngle(Vec3.unit_z, std.math.pi / 2.0) });
    const hand = try s.add(arm, .{ .translation = Vec3.init(1, 0, 0) });
    const other = try s.add(null, .{ .translation = Vec3.init(-5, 0, 0) });
    try testing.expectEqual(@as(u32, 4), s.update());
    // hand: local +X 1, rotated +90 about Z becomes +Y 1, plus arm (0,2,0), plus root (10,0,0).
    try nearVec(s.worldPosition(hand), Vec3.init(10, 3, 0), 1e-5);
    try testing.expectEqual(@as(u32, 0), s.update()); // nothing changed
    s.setTranslation(root, Vec3.init(20, 0, 0));
    try testing.expectEqual(@as(u32, 3), s.update()); // root, arm, hand; not `other`
    try testing.expect(s.moved[root] and s.moved[arm] and s.moved[hand] and !s.moved[other]);
    try nearVec(s.worldPosition(hand), Vec3.init(20, 3, 0), 1e-5);
    s.setRotation(arm, Quat.identity);
    try testing.expectEqual(@as(u32, 2), s.update());
    try nearVec(s.worldPosition(hand), Vec3.init(21, 2, 0), 1e-5);
    // Non-finite edits are ignored, and a non-finite add is stored as identity.
    s.setTranslation(root, Vec3.init(std.math.nan(f32), 0, 0));
    try testing.expectEqual(@as(u32, 0), s.update());
    const bad = try s.add(null, .{ .translation = Vec3.init(std.math.inf(f32), 0, 0) });
    _ = s.update();
    try nearVec(s.worldPosition(bad), Vec3.zero, 0);
}

test "scene: capacity is fixed, nothing allocates after init" {
    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var s = try scene.Scene.init(fba.allocator(), 3);
    const used = fba.end_index;
    _ = try s.add(null, .{});
    _ = try s.add(0, .{});
    _ = try s.add(1, .{});
    try testing.expectError(error.SceneFull, s.add(null, .{}));
    _ = s.update();
    s.setScale(2, Vec3.splat(2));
    _ = s.update();
    try testing.expectEqual(used, fba.end_index);
    s.clear();
    try testing.expectEqual(@as(u32, 0), s.count);
    _ = try s.add(null, .{});
    // A too-small allocator is an error, not a crash.
    var tiny: [8]u8 = undefined;
    var f2 = std.heap.FixedBufferAllocator.init(&tiny);
    try testing.expectError(error.OutOfMemory, scene.Scene.init(f2.allocator(), 100));
}

test "scene: a baked mesh's node hierarchy is instantiated under a parent, all or nothing" {
    const write = gk_mesh.write;
    const verts: [gk_mesh.format.vertex_stride]u8 = @splat(0);
    var vbytes: [3 * gk_mesh.format.vertex_stride]u8 = undefined;
    for (0..3) |i| @memcpy(vbytes[i * gk_mesh.format.vertex_stride ..][0..gk_mesh.format.vertex_stride], &verts);
    const idx = [_]u16{ 0, 1, 2 };
    // Three position-distinct vertices so the reader's bounds are valid.
    const pos = [_][3]f32{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } };
    for (pos, 0..) |p, i| for (0..3) |k| std.mem.writeInt(u32, vbytes[i * gk_mesh.format.vertex_stride + k * 4 ..][0..4], @bitCast(p[k]), .little);
    const blob = try write.build(testing.allocator, .{
        .nodes = &.{
            .{ .parent = null, .name = "a", .translation = .{ 1, 0, 0 } },
            .{ .parent = 0, .name = "b", .mesh = 0, .translation = .{ 0, 2, 0 } },
        },
        .meshes = &.{.{ .name = "m", .first_primitive = 0, .primitive_count = 1 }},
        .primitives = &.{.{ .flags = 0, .vertices = &vbytes, .indices = .{ .u16 = &idx } }},
        .materials = &.{},
        .images = &.{},
    });
    defer testing.allocator.free(blob);
    const asset = try gk_mesh.Mesh.parse(blob);

    var s = try scene.Scene.init(testing.allocator, 4);
    defer s.deinit(testing.allocator);
    const parent = try s.add(null, .{ .translation = Vec3.init(0, 0, 10) });
    const first = try s.instantiate(parent, asset);
    try testing.expectEqual(@as(u32, 1), first);
    try testing.expectEqual(parent, s.parent[first]);
    try testing.expectEqual(first, s.parent[first + 1]);
    try testing.expectEqual(@as(u32, 0), s.mesh[first + 1]);
    try testing.expectEqual(scene.none, s.mesh[first]);
    _ = s.update();
    try nearVec(s.worldPosition(first + 1), Vec3.init(1, 2, 10), 1e-6);
    // One node of room left: a second instance (2 nodes) is refused whole.
    try testing.expectError(error.SceneFull, s.instantiate(null, asset));
    try testing.expectEqual(@as(u32, 3), s.count);
}
