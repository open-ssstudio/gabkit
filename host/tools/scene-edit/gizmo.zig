//! The same world-space segments drive drawing, hover, and the projected agent targets.
const std = @import("std");
const g3 = @import("gk_scene3d");
const nav = @import("navigation.zig");
const model = @import("model.zig");
const V = g3.Vec3;

pub const Tool = enum { move, rotate, scale };
pub const Handle = enum(u8) { x, y, z, xy, xz, yz, uniform };
pub const Segment = struct { a: V, b: V, handle: Handle, faded: bool = false };
const basis = [_]V{ .unit_x, .unit_y, .unit_z };
const min_axis_pixels = 6.0;
const edge_on_dot = 0.16;

pub const Gizmo = struct {
    center: V,
    planar: bool,
    axes: [3]V,
    size: f32,
    axis_visible: [3]bool,
    ring_tangent: [3]V = @splat(.zero),
    ring_tangent_active: [3]bool = @splat(false),
    segments: std.ArrayList(Segment) = .empty,

    fn line(g: *Gizmo, a: std.mem.Allocator, handle: Handle, p: V, q: V) !void {
        try g.lineWithStyle(a, handle, p, q, false);
    }

    fn lineWithStyle(g: *Gizmo, a: std.mem.Allocator, handle: Handle, p: V, q: V, faded: bool) !void {
        try g.segments.append(a, .{ .a = g.center.add(p.scale(g.size)), .b = g.center.add(q.scale(g.size)), .handle = handle, .faded = faded });
    }

    pub fn build(a: std.mem.Allocator, tool: Tool, mode: model.Mode, center: V, rotation: g3.Quat, c: g3.Camera, view: g3.Viewport) !Gizmo {
        var axes = basis;
        if (mode == .@"2d") {
            const planar = rotation.rotate(.unit_x).mul(V.init(1, 1, 0)).normalize(.unit_x);
            axes = .{ planar, V.unit_z.cross(planar), .unit_z };
        } else {
            for (&axes) |*axis| {
                axis.* = rotation.rotate(axis.*);
            }
        }
        const inv = c.view.inverse().?;
        const camera_back = inv.transformDir(.unit_z).normalize(.unit_z);
        const facing = switch (c.projection) {
            .ortho => camera_back,
            .perspective => inv.transformPoint(.zero).sub(center).normalize(camera_back),
        };
        const size = 72 * nav.unitsPerPixel(c, center, view.height);
        var g: Gizmo = .{
            .center = center,
            .planar = mode == .@"2d",
            .axes = axes,
            .size = size,
            .axis_visible = .{
                projectedLength(c, view, center, center.add(axes[0].scale(size))) >= min_axis_pixels,
                projectedLength(c, view, center, center.add(axes[1].scale(size))) >= min_axis_pixels,
                projectedLength(c, view, center, center.add(axes[2].scale(size))) >= min_axis_pixels,
            },
        };
        errdefer g.segments.deinit(a);
        const axis_count: usize = if (mode == .@"2d") 2 else 3;
        if (tool == .rotate) {
            for (0..3) |i| {
                if (mode == .@"2d" and i != 2) continue;
                const axis = axes[i];
                if (@abs(facing.dot(axis)) < edge_on_dot) {
                    // The ring plane is nearly parallel to the view. Show a short, faded tangent grip instead.
                    // Its pointer motion maps to angular motion in the camera-facing plane.
                    const tangent = axis.cross(camera_back).normalizeOrNull() orelse continue;
                    g.ring_tangent[i] = tangent;
                    g.ring_tangent_active[i] = true;
                    try g.lineWithStyle(a, @fromBackingInt(@intCast(i)), tangent.scale(0.76), tangent.scale(0.94), true);
                    continue;
                }
                const u = axes[(i + 1) % 3];
                const v = axes[(i + 2) % 3];
                const handle: Handle = @fromBackingInt(@intCast(i));
                var prev = u;
                for (1..49) |k| {
                    const rad = 2 * std.math.pi * @as(f32, @floatFromInt(k)) / 48;
                    const p = u.scale(@cos(rad)).add(v.scale(@sin(rad)));
                    try g.line(a, handle, prev, p);
                    prev = p;
                }
            }
            return g;
        }
        for (axes[0..axis_count], 0..) |axis, i| {
            if (!g.axis_visible[i]) continue;
            const handle: Handle = @fromBackingInt(@intCast(i));
            const wing = axes[if (mode == .@"2d") 1 - i else (i + 1) % 3].scale(0.08);
            try g.line(a, handle, axis.scale(0.17), axis);
            if (tool == .move) {
                try g.line(a, handle, axis, axis.scale(0.78).add(wing));
                try g.line(a, handle, axis, axis.scale(0.78).sub(wing));
            } else {
                const lo = axis.scale(0.88);
                const hi = axis.scale(1.04);
                try g.line(a, handle, lo.add(wing), hi.add(wing));
                try g.line(a, handle, hi.add(wing), hi.sub(wing));
                try g.line(a, handle, hi.sub(wing), lo.sub(wing));
                try g.line(a, handle, lo.sub(wing), lo.add(wing));
            }
        }
        if (tool == .move) {
            for ([_][2]usize{ .{ 0, 1 }, .{ 0, 2 }, .{ 1, 2 } }, 0..) |pair, i| {
                if (mode == .@"2d" and i != 0) break;
                const normal = axes[pair[0]].cross(axes[pair[1]]).normalizeOrNull() orelse continue;
                if (@abs(normal.dot(facing)) < edge_on_dot) continue;
                if (!g.axis_visible[pair[0]] or !g.axis_visible[pair[1]]) continue;
                const u = axes[pair[0]];
                const v = axes[pair[1]];
                const h: Handle = @fromBackingInt(@intCast(i + 3));
                const lo = u.add(v).scale(0.24);
                const ul = u.scale(0.43).add(v.scale(0.24));
                const vl = v.scale(0.43).add(u.scale(0.24));
                const hi = u.add(v).scale(0.43);
                try g.line(a, h, lo, ul);
                try g.line(a, h, ul, hi);
                try g.line(a, h, hi, vl);
                try g.line(a, h, vl, lo);
            }
        } else {
            const right = inv.transformDir(.unit_x).scale(0.10);
            const up = inv.transformDir(.unit_y).scale(0.10);
            try g.line(a, .uniform, right, up);
            try g.line(a, .uniform, up, right.neg());
            try g.line(a, .uniform, right.neg(), up.neg());
            try g.line(a, .uniform, up.neg(), right);
        }
        return g;
    }

    pub fn hit(g: Gizmo, c: g3.Camera, vp: g3.Viewport, p: [2]f32) ?Handle {
        var nearest: f32 = 7 * 7;
        var handle: ?Handle = null;
        for (g.segments.items) |s| {
            const a = c.project(s.a, vp) orelse continue;
            const b = c.project(s.b, vp) orelse continue;
            if (a.depth < 0 or a.depth > 1 or b.depth < 0 or b.depth > 1) continue;
            const d = distanceSq(p, a, b) orelse continue;
            if (d < nearest) {
                nearest = d;
                handle = s.handle;
            }
        }
        return handle;
    }

    /// Pick a projected segment midpoint that resolves back to this handle.
    pub fn target(g: Gizmo, c: g3.Camera, vp: g3.Viewport, handle: Handle) ?g3.camera.Projected {
        if (handle == .uniform) {
            if (c.project(g.center, vp)) |p| if (g.hit(c, vp, .{ p.x, p.y }) == handle) return p;
        }
        for (g.segments.items) |s| {
            if (s.handle != handle) continue;
            const p = c.project(s.a.lerp(s.b, 0.5), vp) orelse continue;
            if (g.hit(c, vp, .{ p.x, p.y }) == handle) return p;
        }
        return null;
    }
};

fn distanceSq(p: [2]f32, a: g3.camera.Projected, b: g3.camera.Projected) ?f32 {
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const len = dx * dx + dy * dy;
    if (len < 0.5) return null;
    const t = std.math.clamp(((p[0] - a.x) * dx + (p[1] - a.y) * dy) / len, 0, 1);
    const ex = p[0] - a.x - dx * t;
    const ey = p[1] - a.y - dy * t;
    return ex * ex + ey * ey;
}

fn projectedLength(c: g3.Camera, vp: g3.Viewport, a: V, b: V) f32 {
    const pa = c.project(a, vp) orelse return 0;
    const pb = c.project(b, vp) orelse return 0;
    if (pa.depth < 0 or pa.depth > 1 or pb.depth < 0 or pb.depth > 1) return 0;
    const dx = pb.x - pa.x;
    const dy = pb.y - pa.y;
    return @sqrt(dx * dx + dy * dy);
}

pub const Snap = struct { enabled: bool = false, move: f32 = 0.25, rotate: f32 = 15, scale: f32 = 0.1 };

pub const Drag = struct {
    tool: Tool,
    planar: bool,
    handle: Handle,
    center: V,
    axis: V,
    second: ?V,
    plane: g3.Plane,
    anchor: V,
    size: f32,
    start: g3.Trs,
    world_rotation: g3.Quat,
    parent_inverse: g3.Mat4,
    parent_rotation: g3.Quat,
    screen_tangent: bool,
    tangent: V,

    pub fn begin(g: Gizmo, tool: Tool, h: Handle, c: g3.Camera, ray: g3.Ray, start: g3.Trs, world_rotation: g3.Quat, parent_inverse: g3.Mat4, parent_rotation: g3.Quat) ?Drag {
        if (!std.math.isFinite(g.size) or g.size <= 0) return null;
        const inv = c.view.inverse() orelse return null;
        const screen_up = inv.transformDir(.unit_y);
        const axis = switch (h) {
            .x, .xy, .xz => g.axes[0],
            .y, .yz => g.axes[1],
            .z => g.axes[2],
            .uniform => screen_up,
        };
        const second: ?V = switch (h) {
            .xy => g.axes[1],
            .yz, .xz => g.axes[2],
            else => null,
        };
        const axis_index: ?usize = if (tool == .rotate and @backingInt(h) < 3) @intCast(@backingInt(h)) else null;
        const screen_tangent = if (axis_index) |i| g.ring_tangent_active[i] else false;
        const tangent = if (screen_tangent) g.ring_tangent[axis_index.?].normalizeOrNull() orelse return null else V.zero;
        const normal = if (screen_tangent) inv.transformDir(.unit_z) else if (tool == .rotate) axis else if (second) |v| axis.cross(v) else ray.dir.sub(axis.scale(ray.dir.dot(axis))).normalizeOrNull() orelse return null;
        const plane = g3.Plane.fromNormalPoint(normal, g.center);
        const anchor = ray.at(ray.intersectPlane(plane) orelse return null);
        return .{
            .tool = tool,
            .planar = g.planar,
            .handle = h,
            .center = g.center,
            .axis = axis,
            .second = second,
            .plane = plane,
            .anchor = anchor,
            .size = g.size,
            .start = start,
            .world_rotation = world_rotation,
            .parent_inverse = parent_inverse,
            .parent_rotation = parent_rotation,
            .screen_tangent = screen_tangent,
            .tangent = tangent,
        };
    }

    pub fn sample(d: Drag, ray: g3.Ray, snap: Snap) ?g3.Trs {
        const point = ray.at(ray.intersectPlane(d.plane) orelse return null);
        const delta = point.sub(d.anchor);
        var result = d.start;
        switch (d.tool) {
            .move => {
                var shift = d.axis.scale(quantize(delta.dot(d.axis), snap.enabled, snap.move));
                if (d.second) |v| shift = shift.add(v.scale(quantize(delta.dot(v), snap.enabled, snap.move)));
                result.translation = d.start.translation.add(d.parent_inverse.transformDir(shift));
            },
            .rotate => {
                const angle = if (d.screen_tangent) blk: {
                    break :blk delta.dot(d.tangent) / d.size;
                } else blk: {
                    const a = d.anchor.sub(d.center).normalizeOrNull() orelse return null;
                    const b = point.sub(d.center).normalizeOrNull() orelse return null;
                    break :blk std.math.atan2(d.axis.dot(a.cross(b)), a.dot(b));
                };
                const radians = quantize(angle, snap.enabled, snap.rotate * std.math.pi / 180.0);
                if (radians != 0) {
                    const local_axis = d.parent_rotation.conjugate().rotate(d.axis);
                    result.rotation = g3.Quat.fromAxisAngle(local_axis, radians).mul(d.start.rotation).normalize();
                }
            },
            .scale => {
                const amount = quantize(delta.dot(d.axis) / d.size, snap.enabled, snap.scale);
                const factor = @max(0.001, 1 + amount);
                if (d.handle == .uniform) {
                    result.scale = d.start.scale.scale(factor);
                } else {
                    // Project world scaling onto the local axes because the model stores TRS without shear.
                    const v = d.world_rotation.conjugate().rotate(d.axis);
                    result.scale = d.start.scale.mul(V.one.add(v.mul(v).scale(factor - 1)));
                }
            },
        }
        if (d.planar) result.scale.z = d.start.scale.z;
        return if (model.Model.validTransform(result)) result else null;
    }
};

pub const Press = union(enum) { miss, blocked, drag: Drag };

pub fn press(
    g: Gizmo,
    tool: Tool,
    c: g3.Camera,
    vp: g3.Viewport,
    point: [2]f32,
    start: g3.Trs,
    world_rotation: g3.Quat,
    parent_inverse: ?g3.Mat4,
    parent_rotation: g3.Quat,
) Press {
    const handle = g.hit(c, vp, point) orelse return .miss;
    const ray = c.unproject(point[0], point[1], vp) orelse return .blocked;
    const inverse = parent_inverse orelse return .blocked;
    const drag = Drag.begin(g, tool, handle, c, ray, start, world_rotation, inverse, parent_rotation) orelse return .blocked;
    return .{ .drag = drag };
}

fn quantize(value: f32, enabled: bool, step: f32) f32 {
    return if (enabled and step > 0) @round(value / step) * step else value;
}

test "projected gizmo drag follows its axis with snapping and parent scaling" {
    const vp: g3.Viewport = .{ .width = 800, .height = 600 };
    const c = (nav.Navigation{}).camera(.@"3d", vp, .vulkan);
    var g = try Gizmo.build(std.testing.allocator, .move, .@"3d", .zero, .identity, c, vp);
    defer g.segments.deinit(std.testing.allocator);
    const p = g.target(c, vp, .x).?;
    const ray = c.unproject(p.x, p.y, vp).?;
    const d = Drag.begin(g, .move, .x, c, ray, .{}, .identity, g3.Mat4.scaling(V.splat(0.5)), .identity).?;
    const end = c.project(d.anchor.add(V.init(0.62, 0, 0)), vp).?;
    const result = d.sample(c.unproject(end.x, end.y, vp).?, .{ .enabled = true }).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), result.translation.x, 0.001);
    try std.testing.expectEqual(@as(f32, 0), result.translation.y);
}

test "uniform scaling in 2D leaves depth scale alone" {
    const vp: g3.Viewport = .{ .width = 800, .height = 600 };
    const c = (nav.Navigation{}).camera(.@"2d", vp, .vulkan);
    var g = try Gizmo.build(std.testing.allocator, .scale, .@"2d", .zero, .identity, c, vp);
    defer g.segments.deinit(std.testing.allocator);
    const target = g.target(c, vp, .uniform).?;
    const start: g3.Trs = .{ .scale = V.init(1, 2, 3) };
    const d = Drag.begin(g, .scale, .uniform, c, c.unproject(target.x, target.y, vp).?, start, .identity, .identity, .identity).?;
    const end = c.project(d.anchor.add(d.axis.scale(g.size * 0.5)), vp).?;
    const s = d.sample(c.unproject(end.x, end.y, vp).?, .{}).?.scale;
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), s.x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 3), s.y, 0.001);
    try std.testing.expectEqual(@as(f32, 3), s.z);
}

test "projected axis and edge-on plane handles are hidden" {
    const vp: g3.Viewport = .{ .width = 800, .height = 600 };
    var navigation: nav.Navigation = .{};
    navigation.snap(.@"3d", .front);
    const c = navigation.camera(.@"3d", vp, .vulkan);
    var g = try Gizmo.build(std.testing.allocator, .move, .@"3d", .zero, .identity, c, vp);
    defer g.segments.deinit(std.testing.allocator);
    try std.testing.expect(!g.axis_visible[2]);
    try std.testing.expect(g.target(c, vp, .z) == null);
    try std.testing.expect(g.target(c, vp, .xz) == null);
}

test "edge-on rotation ring uses a faded screen tangent grip" {
    const vp: g3.Viewport = .{ .width = 800, .height = 600 };
    var navigation: nav.Navigation = .{};
    navigation.snap(.@"3d", .front);
    const c = navigation.camera(.@"3d", vp, .vulkan);
    var g = try Gizmo.build(std.testing.allocator, .rotate, .@"3d", .zero, .identity, c, vp);
    defer g.segments.deinit(std.testing.allocator);
    try std.testing.expect(g.ring_tangent_active[0]);
    try std.testing.expect(g.target(c, vp, .x) != null);
    var faded_grips: usize = 0;
    for (g.segments.items) |segment| {
        if (segment.handle == .x and segment.faded) faded_grips += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), faded_grips);

    const target = g.target(c, vp, .x).?;
    const ray = c.unproject(target.x, target.y, vp).?;
    const drag = Drag.begin(g, .rotate, .x, c, ray, .{}, .identity, .identity, .identity).?;
    try std.testing.expect(drag.screen_tangent);
    const end = c.project(drag.anchor.add(drag.tangent.scale(drag.size * 0.5)), vp).?;
    const result = drag.sample(c.unproject(end.x, end.y, vp).?, .{}).?;
    const expected = g3.Quat.fromAxisAngle(.unit_x, 0.5);
    try std.testing.expect(@abs(result.rotation.dot(expected)) > 1 - 1e-5);
}

test "press distinguishes an empty target from a blocked handle" {
    const vp: g3.Viewport = .{ .width = 800, .height = 600 };
    const c = (nav.Navigation{}).camera(.@"3d", vp, .vulkan);
    var g = try Gizmo.build(std.testing.allocator, .move, .@"3d", .zero, .identity, c, vp);
    defer g.segments.deinit(std.testing.allocator);
    const target = g.target(c, vp, .x).?;
    const captured = press(g, .move, c, vp, .{ target.x, target.y }, .{}, .identity, .identity, .identity);
    try std.testing.expect(std.meta.activeTag(captured) == .drag);
    const hit = press(g, .move, c, vp, .{ target.x, target.y }, .{}, .identity, null, .identity);
    try std.testing.expect(std.meta.activeTag(hit) == .blocked);
    const miss = press(g, .move, c, vp, .{ 0, 0 }, .{}, .identity, .identity, .identity);
    try std.testing.expect(std.meta.activeTag(miss) == .miss);
}

test "press blocks malformed tangent ring state" {
    const vp: g3.Viewport = .{ .width = 800, .height = 600 };
    var navigation: nav.Navigation = .{};
    navigation.snap(.@"3d", .front);
    const c = navigation.camera(.@"3d", vp, .vulkan);
    var g = try Gizmo.build(std.testing.allocator, .rotate, .@"3d", .zero, .identity, c, vp);
    defer g.segments.deinit(std.testing.allocator);
    g.ring_tangent[0] = .zero;
    const target = g.target(c, vp, .x).?;
    const result = press(g, .rotate, c, vp, .{ target.x, target.y }, .{}, .identity, .identity, .identity);
    try std.testing.expect(std.meta.activeTag(result) == .blocked);
}

test "off-center perspective handles use the direction to the actual eye" {
    const a = std.testing.allocator;
    const vp: g3.Viewport = .{ .width = 800, .height = 600 };
    var c = g3.Camera.perspective(std.math.pi / 2.0, 4.0 / 3.0, 0.01, 100, .vulkan);
    c.lookAt(V.init(0, 0, 6), .zero, .unit_y);
    const center = V.init(3, 0, 0);
    const rotation = g3.Quat.fromAxisAngle(.unit_y, -std.math.atan(@as(f32, 0.5)));
    var rings = try Gizmo.build(a, .rotate, .@"3d", center, rotation, c, vp);
    defer rings.segments.deinit(a);
    try std.testing.expect(rings.ring_tangent_active[0]);

    var move = try Gizmo.build(a, .move, .@"3d", center, rotation, c, vp);
    defer move.segments.deinit(a);
    try std.testing.expect(move.target(c, vp, .yz) == null);
}
