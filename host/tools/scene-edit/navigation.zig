//! Camera poses and pixel-to-world navigation for the scene viewport.
const std = @import("std");
const g3 = @import("gk_scene3d");
const Mode = @import("model.zig").Mode;
const V = g3.Vec3;

pub const Pose = enum { perspective, front, side, top, iso };

pub const Navigation = struct {
    focus: V = .{ .y = 0.8 },
    distance: f32 = 8,
    height: f32 = 7,
    yaw: f32 = 0.6,
    pitch: f32 = 0.46,
    pose: Pose = .perspective,
    const fov: f32 = std.math.pi / 4.0;

    fn back(n: Navigation, mode: Mode) V {
        if (mode == .@"2d") return .unit_z;
        return switch (n.pose) {
            .perspective, .iso => V.init(@sin(n.yaw) * @cos(n.pitch), @sin(n.pitch), @cos(n.yaw) * @cos(n.pitch)),
            .front => .unit_z,
            .side => .unit_x,
            .top => .unit_y,
        };
    }

    pub fn camera(n: Navigation, mode: Mode, vp: g3.Viewport, clip: g3.ClipSpace) g3.Camera {
        const aspect = vp.width / @max(1, vp.height);
        const perspective = mode == .@"3d" and n.pose == .perspective;
        const eye = n.focus.add(n.back(mode).scale(if (perspective) n.distance else 512));
        var c = if (perspective) g3.Camera.perspective(fov, aspect, 0.01, 2000, clip) else g3.Camera.ortho(n.height, aspect, 0.01, 1400, clip);
        const back_direction = n.back(mode);
        const vertical = mode == .@"3d" and @abs(back_direction.y) > 0.9999;
        c.lookAt(eye, n.focus, if (vertical) V.unit_z.neg() else .unit_y);
        return c;
    }

    pub fn snap(n: *Navigation, mode: Mode, pose: Pose) void {
        if (mode == .@"2d") return;
        const factor = 2 * @tan(fov * 0.5);
        if (n.pose == .perspective and pose != .perspective) n.height = n.distance * factor;
        if (n.pose != .perspective and pose == .perspective) n.distance = n.height / factor;
        n.pose = pose;
    }

    pub fn orbit(n: *Navigation, dx: f32, dy: f32) void {
        n.snap(.@"3d", .perspective);
        n.yaw -= dx * 0.008;
        n.pitch = std.math.clamp(n.pitch + dy * 0.008, -1.54, 1.54);
    }

    pub fn planePoint(c: g3.Camera, vp: g3.Viewport, x: f32, y: f32, plane: g3.Plane) ?V {
        const ray = c.unproject(x, y, vp) orelse return null;
        return ray.at(ray.intersectPlane(plane) orelse return null);
    }

    pub fn pan(n: *Navigation, mode: Mode, vp: g3.Viewport, clip: g3.ClipSpace, from: [2]f32, to: [2]f32) void {
        const c = n.camera(mode, vp, clip);
        const plane = g3.Plane.fromNormalPoint(n.back(mode), n.focus);
        const a = planePoint(c, vp, from[0], from[1], plane) orelse return;
        const b = planePoint(c, vp, to[0], to[1], plane) orelse return;
        n.focus = n.focus.add(a.sub(b));
    }

    pub fn zoom(n: *Navigation, mode: Mode, vp: g3.Viewport, clip: g3.ClipSpace, x: f32, y: f32, steps: f32) void {
        const plane = g3.Plane.fromNormalPoint(n.back(mode), n.focus);
        const old = planePoint(n.camera(mode, vp, clip), vp, x, y, plane) orelse return;
        const factor = @exp(std.math.clamp(-0.14 * steps, -4, 4));
        if (mode == .@"3d" and n.pose == .perspective) {
            n.distance = std.math.clamp(n.distance * factor, 0.06, 600);
        } else {
            n.height = std.math.clamp(n.height * factor, 0.02, 600);
        }
        const next = planePoint(n.camera(mode, vp, clip), vp, x, y, plane) orelse return;
        n.focus = n.focus.add(old.sub(next));
    }

    pub fn frame(n: *Navigation, vp: g3.Viewport, bounds: g3.Aabb) void {
        n.focus = bounds.center();
        const radius = @max(0.025, bounds.halfExtent().length());
        const aspect = @min(1, vp.width / @max(1, vp.height));
        const half_fov = std.math.atan(@tan(fov * 0.5) * @max(0.1, aspect));
        n.distance = 1.15 * radius / @sin(half_fov);
        n.height = 2.3 * radius / @max(0.1, aspect);
    }
};

pub fn unitsPerPixel(c: g3.Camera, p: V, height: f32) f32 {
    return switch (c.projection) {
        .ortho => |o| o.height / @max(1, height),
        .perspective => |o| @max(o.near, -c.view.transformPoint(p).z) * 2 * @tan(o.fov_y * 0.5) / @max(1, height),
    };
}

test "zoom keeps the world point at the cursor in both projections" {
    const vp: g3.Viewport = .{ .x = 25, .y = 50, .width = 700, .height = 400 };
    for ([_]Mode{ .@"2d", .@"3d" }) |mode| {
        var nav: Navigation = .{};
        const plane = g3.Plane.fromNormalPoint(nav.back(mode), nav.focus);
        const point = Navigation.planePoint(nav.camera(mode, vp, .vulkan), vp, 200, 150, plane).?;
        nav.zoom(mode, vp, .vulkan, 200, 150, 2);
        const result = nav.camera(mode, vp, .vulkan).project(point, vp).?;
        try std.testing.expectApproxEqAbs(@as(f32, 200), result.x, 0.01);
        try std.testing.expectApproxEqAbs(@as(f32, 150), result.y, 0.01);
    }
}

test "pose snaps do not change a 2D camera zoom" {
    var navigation: Navigation = .{ .distance = 13, .height = 9 };
    for ([_]Pose{ .front, .side, .top }) |pose| {
        navigation.snap(.@"2d", pose);
        try std.testing.expectEqual(Pose.perspective, navigation.pose);
        try std.testing.expectEqual(@as(f32, 13), navigation.distance);
        try std.testing.expectEqual(@as(f32, 9), navigation.height);
    }
}
