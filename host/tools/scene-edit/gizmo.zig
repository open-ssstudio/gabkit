//! The same world-space segments drive drawing, hover, and the projected agent targets.
const std = @import("std");
const g3 = @import("gk_scene3d");
const nav = @import("navigation.zig");
const model = @import("model.zig");
const V = g3.Vec3;

pub const Tool = enum { move, rotate, scale };
pub const Handle = enum(u8) { x, y, z, xy, xz, yz, uniform };
pub const Segment = struct { a: V, b: V, handle: Handle };
const basis = [_]V{ .unit_x, .unit_y, .unit_z };

pub const Gizmo = struct {
    center: V,
    planar: bool,
    axes: [3]V,
    size: f32,
    segments: std.ArrayList(Segment) = .empty,

    fn line(g: *Gizmo, a: std.mem.Allocator, handle: Handle, p: V, q: V) !void {
        try g.segments.append(a, .{ .a = g.center.add(p.scale(g.size)), .b = g.center.add(q.scale(g.size)), .handle = handle });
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
        var g: Gizmo = .{ .center = center, .planar = mode == .@"2d", .axes = axes, .size = 72 * nav.unitsPerPixel(c, center, view.height) };
        errdefer g.segments.deinit(a);
        const axis_count: usize = if (mode == .@"2d") 2 else 3;
        if (tool == .rotate) {
            for (0..3) |i| {
                if (mode == .@"2d" and i != 2) continue;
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
            const inv = c.view.inverse().?;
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

    pub fn begin(g: Gizmo, tool: Tool, h: Handle, c: g3.Camera, ray: g3.Ray, start: g3.Trs, world_rotation: g3.Quat, parent_inverse: g3.Mat4, parent_rotation: g3.Quat) ?Drag {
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
        const normal = if (tool == .rotate) axis else if (second) |v| axis.cross(v) else ray.dir.sub(axis.scale(ray.dir.dot(axis))).normalizeOrNull() orelse return null;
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
                const a = d.anchor.sub(d.center).normalizeOrNull() orelse return null;
                const b = point.sub(d.center).normalizeOrNull() orelse return null;
                const angle = std.math.atan2(d.axis.dot(a.cross(b)), a.dot(b));
                const local_axis = d.parent_rotation.conjugate().rotate(d.axis);
                result.rotation = g3.Quat.fromAxisAngle(local_axis, quantize(angle, snap.enabled, snap.rotate * std.math.pi / 180.0)).mul(d.start.rotation).normalize();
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
