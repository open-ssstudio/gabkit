//! Sprite cards, the colour flash and billboard picking (docs/3d.md "Sprite cards", "Colour flash"): the card basis against the
//! formulas of the unlit-mesh cards it replaces, feet on the ground, the orthographic and straight-down fallbacks, pick hits and
//! misses, flash sanitising and the zero-amount identity, and the GPU output (lavapipe in CI).
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const g3 = host.scene3d;
const Vec3 = g3.Vec3;
const Mat4 = g3.Mat4;
const scene3d_gpu = @import("scene3d.zig");
const fixture = @import("anim_fixture.zig");

const testing = std.testing;
const tol: f32 = 2e-5;

/// resss03's camera: perspective, 45 degrees down, 28 degrees of vertical field of view, portrait.
const vw: f32 = 360;
const vh: f32 = 800;

fn gameCamera() g3.Camera {
    var cam = g3.Camera.perspective(std.math.degreesToRadians(28), vw / vh, 0.5, 80, .metal);
    cam.lookAt(Vec3.init(0, 13.04, 10.30), Vec3.init(0, 0, -2.74), Vec3.unit_y);
    return cam;
}

fn near(a: Vec3, b: Vec3) !void {
    try testing.expectApproxEqAbs(a.x, b.x, tol);
    try testing.expectApproxEqAbs(a.y, b.y, tol);
    try testing.expectApproxEqAbs(a.z, b.z, tol);
}

/// The unlit-mesh cards' formulas (resss03 `CardFacing` / `CardBasis`), with the camera's pitch read from the view matrix entries
/// they used: rise = m[5], lean = -m[9].
fn reference(cam: g3.Camera, foot: Vec3) struct { right: Vec3, up: Vec3 } {
    const eye = cam.position().?;
    const to_eye = eye.sub(foot);
    const h = Vec3.init(to_eye.x, 0, @max(to_eye.z, @abs(to_eye.x))).normalize(Vec3.unit_z);
    const right = Vec3.unit_y.cross(h).normalize(Vec3.unit_x);
    const heading = right.cross(Vec3.unit_y);
    const rise = cam.view.m[5];
    const lean = -cam.view.m[9];
    return .{ .right = right, .up = Vec3.unit_y.scale(rise).sub(heading.scale(lean)) };
}

fn bill(tex: gpu.Texture, at: [3]f32) gpu.Billboard3d {
    return .{ .texture = tex, .src = .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .position = at, .size = .{ 1, 1.5 }, .mode = .card };
}

fn groundPoint(cam: g3.Camera, x: f32, y: f32) !Vec3 {
    const ray = cam.unproject(x, y, .{ .width = vw, .height = vh }).?;
    const t = ray.intersectPlane(g3.Plane.fromNormalPoint(Vec3.unit_y, Vec3.zero)).?;
    return ray.at(t);
}

test "the card basis matches the unlit-mesh formulas at the centre and at the screen edges, and the feet stay on the ground" {
    const cam = gameCamera();
    const basis = gpu.BillboardBasis3d.of(&cam);
    const inset: f32 = 4;
    const spots = [_][2]f32{
        .{ vw / 2, vh / 2 },     .{ inset, vh / 2 },       .{ vw - inset, vh / 2 }, .{ vw / 2, inset },
        .{ vw / 2, vh - inset }, .{ inset, inset },        .{ vw - inset, inset },  .{ inset, vh - inset },
        .{ vw - inset, vh - inset },
    };
    for (spots) |s| {
        const foot = try groundPoint(cam, s[0], s[1]);
        const want = reference(cam, foot);
        const axes = basis.cardAxes(foot, null);
        try near(axes.right, want.right);
        try near(axes.up, want.up);
        // Unit, perpendicular, no roll (right is horizontal), and the tilt is the camera's 45 degrees.
        try testing.expectApproxEqAbs(@as(f32, 1), axes.up.length(), tol);
        try testing.expectApproxEqAbs(@as(f32, 0), axes.right.dot(axes.up), tol);
        try testing.expectEqual(@as(f32, 0), axes.right.y);
        try testing.expectApproxEqAbs(@cos(std.math.degreesToRadians(45)), axes.up.y, 1e-4);
        // The feet: the bottom corners are on y = 0, the top ones are up the tilted axis.
        var card = bill(undefined, .{ foot.x, foot.y, foot.z });
        card.size = .{ 1, 1.5 };
        const via_mode = basis.axes(&card);
        try near(via_mode.right, axes.right);
        try near(via_mode.up, axes.up);
        for ([2]f32{ -0.5, 0.5 }) |x| {
            const bottom = foot.add(axes.right.scale(x));
            try testing.expectApproxEqAbs(@as(f32, 0), bottom.y, tol);
        }
        const top = foot.add(axes.up.scale(1.5));
        try testing.expectApproxEqAbs(1.5 * axes.up.y, top.y, tol);
    }
}

test "the camera's pitch holds at any yaw: the card at the aim point lies in the camera's own plane" {
    var cam = g3.Camera.perspective(0.5, 0.5, 0.5, 80, .metal);
    cam.lookAt(Vec3.init(8, 8, 0), Vec3.zero, Vec3.unit_y);
    const basis = gpu.BillboardBasis3d.of(&cam);
    const axes = basis.cardAxes(Vec3.zero, null);
    // Facing +X (toward the eye), so right is -Z; the card's up is the camera's up there.
    try near(axes.right, Vec3.init(0, 0, -1));
    try near(axes.up, Vec3.init(-1, 1, 0).scale(@as(f32, 0.70710678)));
    try near(axes.up, Vec3.init(cam.view.m[1], cam.view.m[5], cam.view.m[9]));
}

test "an orthographic camera yaws the card toward the camera direction, wherever the card is" {
    var cam = g3.Camera.ortho(20, 0.45, 0.5, 80, .metal);
    cam.lookAt(Vec3.init(0, 13.04, 10.30), Vec3.init(0, 0, -2.74), Vec3.unit_y);
    const basis = gpu.BillboardBasis3d.of(&cam);
    for ([_]Vec3{ Vec3.zero, Vec3.init(6, 0, -3), Vec3.init(-9, 0, 5) }) |foot| {
        const axes = basis.cardAxes(foot, null);
        try near(axes.right, Vec3.unit_x);
        try near(axes.up, Vec3.init(0, @cos(std.math.degreesToRadians(45)), -@sin(std.math.degreesToRadians(45))));
    }
    // A yawed orthographic camera: the heading is the reverse of the forward's XZ.
    cam.lookAt(Vec3.init(10, 10, 0), Vec3.zero, Vec3.unit_y);
    const yawed = gpu.BillboardBasis3d.of(&cam).cardAxes(Vec3.init(3, 0, 3), null);
    try near(yawed.right, Vec3.init(0, 0, -1));
}

test "an eye straight above the foot falls back to the camera's direction, and a camera looking straight down to its up axis" {
    var cam = g3.Camera.perspective(1.0, 1.0, 0.5, 80, .metal);
    cam.lookAt(Vec3.init(0, 10, 0), Vec3.init(0, 0, -5), Vec3.unit_y);
    const above = gpu.BillboardBasis3d.of(&cam).cardAxes(Vec3.init(0, 0, 0), null);
    // The foot is under the eye: the heading is the camera's forward reversed, +Z.
    try near(above.right, Vec3.unit_x);
    try testing.expect(above.up.isFinite());
    try testing.expectApproxEqAbs(@as(f32, 1), above.up.length(), tol);
    try testing.expect(above.up.z < 0 and above.up.y > 0);

    // Straight down with the screen's up toward -Z: the card lies flat, its top toward -Z.
    cam.lookAt(Vec3.init(0, 10, 0), Vec3.zero, Vec3.init(0, 0, -1));
    const down = gpu.BillboardBasis3d.of(&cam).cardAxes(Vec3.zero, null);
    try near(down.right, Vec3.unit_x);
    try near(down.up, Vec3.init(0, 0, -1));
    // Any other foot turns toward the eye but stays inside the camera's frame: here `b` is +Z, `r` is +X, the foot is beside the eye's
    // nadir (tf = 0, ts = -4), so the heading is 45 degrees off the camera's and the card does not mirror.
    const aside = gpu.BillboardBasis3d.of(&cam).cardAxes(Vec3.init(4, 0, 0), null);
    try near(aside.right, Vec3.init(@sqrt(0.5), 0, @sqrt(0.5)));
    try testing.expect(aside.right.x > 0);

    // Not finite: no NaN comes out.
    const bad = gpu.BillboardBasis3d.of(&cam).cardAxes(Vec3.init(std.math.nan(f32), 0, 0), null);
    try testing.expect(bad.right.isFinite() and bad.up.isFinite());
}

test "a pitch override replaces the camera's, and a non-finite one is ignored" {
    const cam = gameCamera();
    const basis = gpu.BillboardBasis3d.of(&cam);
    const foot = Vec3.init(2, 0, -1);
    const upright = basis.cardAxes(foot, 0);
    try near(upright.up, Vec3.unit_y);
    const axis_y = basis.axes(&.{ .texture = undefined, .src = undefined, .position = .{ 2, 0, -1 }, .size = .{ 1, 1 }, .mode = .axis_y });
    try testing.expect(axis_y.up.y == 1);
    const tilted = basis.cardAxes(foot, 0.3);
    try testing.expectApproxEqAbs(@cos(@as(f32, 0.3)), tilted.up.y, tol);
    const default = basis.cardAxes(foot, null);
    try near(basis.cardAxes(foot, std.math.nan(f32)).up, default.up);
    try near(basis.cardAxes(foot, std.math.inf(f32)).up, default.up);
}

fn project(cam: g3.Camera, p: Vec3) [2]f32 {
    const r = cam.project(p, .{ .width = vw, .height = vh }).?;
    return .{ r.x, r.y };
}

fn pick(cam: g3.Camera, at: [2]f32, list: []const gpu.Billboard3d, max_t: f32) ?gpu.BillboardHit3d {
    return gpu.pickBillboards3d(&cam, .{ .width = vw, .height = vh }, at[0], at[1], list, .{ .max_t = max_t });
}

test "picking hits the card's quad, misses outside it, and the bounds are inclusive" {
    const cam = gameCamera();
    const tex: gpu.Texture = undefined;
    const list = [_]gpu.Billboard3d{ bill(tex, .{ -1.5, 0, 0 }), bill(tex, .{ 1.5, 0, -2 }) };
    const inf = std.math.inf(f32);
    const basis = gpu.BillboardBasis3d.of(&cam);
    for (list, 0..) |bb, i| {
        const foot = Vec3.init(bb.position[0], bb.position[1], bb.position[2]);
        const axes = basis.axes(&bb);
        const centre = project(cam, foot.add(axes.up.scale(0.75)));
        const hit = pick(cam, centre, &list, inf).?;
        try testing.expectEqual(i, hit.index);
        try testing.expect(hit.t > 0);
        // The pick ray meets the quad where the vertex path puts the point: its distance is the camera's.
        const ray = cam.unproject(centre[0], centre[1], .{ .width = vw, .height = vh }).?;
        try near(ray.at(hit.t), foot.add(axes.up.scale(0.75)));
        // Just inside and just outside each edge (a pixel is the unit that matters; the edges are inclusive).
        const edges = [4]Vec3{
            foot.add(axes.right.scale(-0.5)).add(axes.up.scale(0.75)), foot.add(axes.right.scale(0.5)).add(axes.up.scale(0.75)),
            foot.add(axes.up.scale(0)),                                 foot.add(axes.up.scale(1.5)),
        };
        const outward = [4]Vec3{ axes.right.neg(), axes.right, axes.up.neg(), axes.up };
        for (edges, outward) |edge, dir| {
            const a = project(cam, edge);
            const b = project(cam, edge.add(dir.scale(0.05)));
            const len = @sqrt((b[0] - a[0]) * (b[0] - a[0]) + (b[1] - a[1]) * (b[1] - a[1]));
            const step = [2]f32{ (b[0] - a[0]) / len, (b[1] - a[1]) / len };
            const inside = [2]f32{ a[0] - step[0] * 0.5, a[1] - step[1] * 0.5 };
            const outside = [2]f32{ a[0] + step[0] * 0.5, a[1] + step[1] * 0.5 };
            const got_in = pick(cam, inside, list[i .. i + 1], inf);
            try testing.expect(got_in != null);
            try testing.expect(pick(cam, outside, list[i .. i + 1], inf) == null);
        }
    }
    // Empty ground, an empty list, a non-finite point and an empty viewport.
    try testing.expect(pick(cam, .{ vw / 2, 40 }, &list, inf) == null);
    try testing.expect(pick(cam, project(cam, Vec3.init(-1.5, 0.5, 0)), &.{}, inf) == null);
    try testing.expect(pick(cam, .{ std.math.nan(f32), 5 }, &list, inf) == null);
    try testing.expect(gpu.pickBillboards3d(&cam, .{ .width = 0, .height = 0 }, 5, 5, &list, .{}) == null);
}

test "picking returns the nearest card along the ray, and a max distance rejects farther hits" {
    const cam = gameCamera();
    const tex: gpu.Texture = undefined;
    // Two cards on one pick ray: the camera looks along the line through (0, 0, -2.74); stack a near and a far card on it.
    const ray = cam.unproject(vw / 2, vh / 2, .{ .width = vw, .height = vh }).?;
    const far_at = ray.at(30);
    const near_at = ray.at(22);
    var near_card = bill(tex, .{ near_at.x, near_at.y, near_at.z });
    near_card.pivot = .{ 0.5, 0.5 };
    near_card.size = .{ 4, 4 };
    var far_card = bill(tex, .{ far_at.x, far_at.y, far_at.z });
    far_card.pivot = .{ 0.5, 0.5 };
    far_card.size = .{ 4, 4 };
    const centre = [2]f32{ vw / 2, vh / 2 };
    const both = [_]gpu.Billboard3d{ far_card, near_card };
    const hit = pick(cam, centre, &both, std.math.inf(f32)).?;
    try testing.expectEqual(@as(usize, 1), hit.index);
    try testing.expectApproxEqAbs(@as(f32, 22), hit.t, 0.05);
    // The ground along the ray is at t about 18.5 (y = 0): both cards are beyond it.
    const ground = ray.intersectPlane(g3.Plane.fromNormalPoint(Vec3.unit_y, Vec3.zero)).?;
    try testing.expect(pick(cam, centre, &both, ground) == null);
    try testing.expect(pick(cam, centre, &both, 25).?.index == 1);
    const by_ray = gpu.pickBillboardsRay3d(&cam, ray, &both, .{});
    try testing.expectEqual(@as(usize, 1), by_ray.?.index);
}

const Rig = struct {
    h: gpu.HeadlessDrawer,
    tex: gpu.Texture,
    cube: gpu.MeshId,

    fn init(a: std.mem.Allocator) !Rig {
        var h = try gpu.HeadlessDrawer.init(a, .{ .max_quads = 16 });
        errdefer h.deinit();
        const bytes = try host.shapes.cube(a, 1, .{}, &.{});
        defer a.free(bytes);
        const tex = h.texture(4, 4);
        const cube = try h.loadMesh(bytes, null);
        return .{ .h = h, .tex = tex, .cube = cube };
    }

    fn deinit(r: *Rig) void {
        r.h.deinit();
    }

    fn prepare(r: *Rig, scene: gpu.Scene3d) !void {
        const layers = [_]gpu.Layer{.{ .scene3d = scene }};
        _ = try r.h.prepare(360, 800, .{ .layers = &layers });
    }
};

test "a flash of amount zero leaves the instance record and the billboard vertices as they were, and flash is sanitised" {
    var rig = try Rig.init(testing.allocator);
    defer rig.deinit();
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const plain: gpu.Instance3d = .{ .mesh = rig.cube };
    const list = [_]gpu.Instance3d{
        plain,
        .{ .mesh = rig.cube, .flash = .{ 1, 0.5, 0.25, 0 } }, // amount 0: colour irrelevant
        .{ .mesh = rig.cube, .flash = .{ 1, 1, 1, 1 } },
        .{ .mesh = rig.cube, .flash = .{ 2, -3, nan, 7 } }, // clamped and sanitised: rgb 1, 0, 0, amount 1
        .{ .mesh = rig.cube, .flash = .{ 1, 1, 1, nan } }, // a non-finite amount is no flash
        .{ .mesh = rig.cube, .flash = .{ 1, inf, 0, 0.5 } }, // a non-finite colour component is 0
    };
    try rig.prepare(.{ .camera = gameCamera(), .instances = &list });
    const records = rig.h.inner.scene.records.items;
    try testing.expectEqual(@as(usize, 6), records.len);
    // The draw groups identical instances; find each by its flash floats. Zero amount, NaN amount: two zero floats, bit for bit.
    var zero: usize = 0;
    var full: usize = 0;
    var clamped: usize = 0;
    var half: usize = 0;
    for (records) |r| {
        const a: u32 = @bitCast(r.v[22]);
        const b: u32 = @bitCast(r.v[23]);
        if (a == 0 and b == 0) zero += 1;
        if (r.v[22] == @as(f32, 4095 << 12 | 4095) and r.v[23] == @as(f32, 4095 << 12 | 4095)) full += 1;
        if (r.v[22] == @as(f32, 4095 << 12) and r.v[23] == @as(f32, 4095)) clamped += 1;
        if (r.v[22] == @as(f32, 4095 << 12) and r.v[23] == @as(f32, 2048)) half += 1;
    }
    try testing.expectEqual(@as(usize, 3), zero);
    try testing.expectEqual(@as(usize, 1), full);
    try testing.expectEqual(@as(usize, 1), clamped);
    try testing.expectEqual(@as(usize, 1), half);

    // Billboards: the flash is a `Color` (rgb and the weight in alpha), four bytes per vertex, weight 0 by default.
    const cards = [_]gpu.Billboard3d{
        bill(rig.tex, .{ 0, 0, 0 }),
        blk: {
            var b = bill(rig.tex, .{ 1, 0, 0 });
            b.flash = .{ .r = 255, .g = 255, .b = 0, .a = 128 };
            break :blk b;
        },
    };
    try rig.prepare(.{ .camera = gameCamera(), .billboards = &cards });
    const vertices = rig.h.inner.scene.vertices.items;
    try testing.expectEqual(@as(usize, 8), vertices.len);
    for (vertices[0..4]) |v| try testing.expectEqual([4]u8{ 255, 255, 255, 0 }, v.flash);
    for (vertices[4..8]) |v| try testing.expectEqual([4]u8{ 255, 255, 0, 128 }, v.flash);
}

test "card billboards build quads with their feet on the ground, finite whatever the input" {
    var rig = try Rig.init(testing.allocator);
    defer rig.deinit();
    const cam = gameCamera();
    var cards = [_]gpu.Billboard3d{ bill(rig.tex, .{ 0.5, 0, -1 }), bill(rig.tex, .{ -3, 0, 2 }), bill(rig.tex, .{ 0, 0, 0 }) };
    try rig.prepare(.{ .camera = cam, .billboards = &cards });
    const vertices = rig.h.inner.scene.vertices.items;
    try testing.expectEqual(@as(usize, 12), vertices.len);
    // Corner order: top left, top right, bottom left, bottom right. The bottom ones are on y = 0 in every card.
    // (The opaque cards are sorted by depth, so the order is not the list's.)
    for (0..3) |i| {
        try testing.expectApproxEqAbs(@as(f32, 0), vertices[i * 4 + 2].pos[1], tol);
        try testing.expectApproxEqAbs(@as(f32, 0), vertices[i * 4 + 3].pos[1], tol);
        for (vertices[i * 4 ..][0..4]) |v| for (v.pos) |c| try testing.expect(std.math.isFinite(c));
        // Every card shares the camera's tilt: its top edge is 1.5 * cos(45 degrees) up.
        try testing.expectApproxEqAbs(1.5 * @cos(std.math.degreesToRadians(45)), vertices[i * 4].pos[1], 1e-4);
    }
    // A pitch override leans the card by its own angle.
    cards[2].pitch = 0.2;
    try rig.prepare(.{ .camera = cam, .billboards = cards[2..3] });
    try testing.expectApproxEqAbs(1.5 * @cos(@as(f32, 0.2)), rig.h.inner.scene.vertices.items[0].pos[1], 1e-4);
}

test "a warm card frame with flashes is steady-state allocation free, and picking allocates nothing" {
    var counter = std.testing.FailingAllocator.init(testing.allocator, .{});
    var rig = try Rig.init(counter.allocator());
    defer rig.deinit();
    var cards: [64]gpu.Billboard3d = undefined;
    for (&cards, 0..) |*c, i| {
        const f: f32 = @floatFromInt(i);
        c.* = bill(rig.tex, .{ @mod(f, 8) - 4, 0, -@floor(f / 8) });
        c.blend = i % 2 == 0;
        c.flash = .{ .r = 255, .g = 255, .b = 255, .a = @as(u8, @intCast(i % 3)) * 127 };
    }
    var cubes: [8]gpu.Instance3d = undefined;
    for (&cubes, 0..) |*c, i| c.* = .{ .mesh = rig.cube, .world = Mat4.translation(Vec3.init(@floatFromInt(i), 0, 0)), .flash = .{ 1, 0, 0, 0.5 } };
    const scene: gpu.Scene3d = .{ .camera = gameCamera(), .billboards = &cards, .instances = &cubes };
    for (0..3) |_| try rig.prepare(scene);
    const allocations = counter.allocations;
    const resizes = counter.resize_index;
    for (0..20) |n| {
        try rig.prepare(scene);
        _ = pick(gameCamera(), .{ 180, 400 + @as(f32, @floatFromInt(n)) }, &cards, std.math.inf(f32));
    }
    try testing.expectEqual(allocations, counter.allocations);
    try testing.expectEqual(resizes, counter.resize_index);
}

// -- on the GPU ---------------------------------------------------------------------------------------------------------------

const size = scene3d_gpu.size;

fn smallCamera() g3.Camera {
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 60, .metal);
    cam.lookAt(Vec3.init(0, 5, 5), Vec3.zero, Vec3.unit_y);
    return cam;
}

fn flatLight() gpu.Lighting3d {
    return .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } };
}

fn srgbToLinear(v: u8) f32 {
    const c = @as(f32, @floatFromInt(v)) / 255;
    return if (c <= 0.04045) c / 12.92 else std.math.pow(f32, (c + 0.055) / 1.055, 2.4);
}

fn linearToSrgb(l: f32) i32 {
    const c = if (l <= 0.0031308) l * 12.92 else 1.055 * std.math.pow(f32, l, @as(f32, 1.0) / 2.4) - 0.055;
    return @intFromFloat(@round(c * 255));
}

fn pixelAt(rig: *const scene3d_gpu.Rig, p: [2]f32) [3]u8 {
    return rig.px(@intFromFloat(p[0]), @intFromFloat(p[1]));
}

fn renderCard(rig: *scene3d_gpu.Rig, cam: g3.Camera, clear: gpu.Clear3d, card: gpu.Billboard3d) !void {
    const list = [_]gpu.Billboard3d{card};
    try renderScene(rig, .{ .camera = cam, .clear = clear, .lighting = flatLight(), .billboards = &list });
}

fn renderScene(rig: *scene3d_gpu.Rig, scene: gpu.Scene3d) !void {
    const layers = [_]gpu.Layer{.{ .scene3d = scene }};
    try rig.render(.{ .layers = &layers });
}

test "a card draws on the GPU, a flash of amount zero changes no pixel, and the flash mixes toward its colour" {
    const a = testing.allocator;
    const rig = try scene3d_gpu.Rig.init(a);
    defer rig.deinit(a);
    var px: [64]u8 = undefined;
    for (0..16) |i| px[i * 4 ..][0..4].* = .{ 40, 160, 80, 255 };
    const tex = try rig.drawer.loadRgba(&px, 4, 4, 16);
    defer rig.drawer.releaseTexture(tex);
    const cam = smallCamera();
    const clear: gpu.Clear3d = .{ .color_depth = .{ .r = 60, .g = 60, .b = 60, .a = 255 } };
    const vp: g3.Viewport = .{ .width = size, .height = size };
    for ([2]bool{ false, true }) |blend| {
        var card: gpu.Billboard3d = .{ .texture = tex, .src = .{ .x = 0, .y = 0, .w = 4, .h = 4 }, .position = .{ 0, 0, 0 }, .size = .{ 2, 2 }, .mode = .card, .blend = blend };
        const axes = gpu.BillboardBasis3d.of(&cam).axes(&card);
        const mid = cam.project(axes.up.scale(1), vp).?;
        const centre = [2]f32{ mid.x, mid.y };
        try renderCard(rig, cam, clear, card);
        const base = pixelAt(rig, centre);
        // The card is visible: the texture's colour (display colours, so exact up to the target's rounding).
        try testing.expect(@abs(@as(i32, base[1]) - 160) <= 1 and @abs(@as(i32, base[0]) - 40) <= 1);
        const base_pixels = rig.pixels;
        // Amount 0 with a colour: the same frame.
        card.flash = .{ .r = 255, .g = 0, .b = 0, .a = 0 };
        try renderCard(rig, cam, clear, card);
        try testing.expectEqualSlices(u8, &base_pixels, &rig.pixels);
        // Full red, then half: display colours mixed.
        card.flash = .{ .r = 255, .g = 0, .b = 0, .a = 255 };
        try renderCard(rig, cam, clear, card);
        const red = pixelAt(rig, centre);
        try testing.expect(red[0] >= 254 and red[1] <= 1 and red[2] <= 1);
        card.flash = .{ .r = 255, .g = 0, .b = 0, .a = 128 };
        try renderCard(rig, cam, clear, card);
        const half = pixelAt(rig, centre);
        try testing.expect(@abs(@as(i32, half[0]) - 148) <= 2 and @abs(@as(i32, half[1]) - 80) <= 2 and @abs(@as(i32, half[2]) - 40) <= 2);
    }
}

test "an instance's flash mixes the lit colour toward its colour in linear light, and amount zero changes no pixel" {
    const a = testing.allocator;
    const rig = try scene3d_gpu.Rig.init(a);
    defer rig.deinit(a);
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 0, 6), Vec3.zero, Vec3.unit_y);
    const clear: gpu.Clear3d = .{ .color_depth = .{ .r = 60, .g = 60, .b = 60, .a = 255 } };
    var cube: gpu.Instance3d = .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.zero, .scale = Vec3.splat(3) }), .tint = .{ 0.2, 0.2, 0.2, 1 } };
    const run = struct {
        fn go(r: *scene3d_gpu.Rig, c: g3.Camera, k: gpu.Clear3d, inst: *const gpu.Instance3d) !void {
            const list = [_]gpu.Instance3d{inst.*};
            try renderScene(r, .{ .camera = c, .clear = k, .lighting = flatLight(), .instances = &list });
        }
    }.go;
    try run(rig, cam, clear, &cube);
    const base = rig.px(64, 64);
    const base_pixels = rig.pixels;
    // Dark grey (linear 0.2 plus a little ambient specular).
    try testing.expect(base[0] > 100 and base[0] < 150 and base[0] == base[1] and base[1] == base[2]);
    cube.flash = .{ 0, 1, 0, 0 };
    try run(rig, cam, clear, &cube);
    try testing.expectEqualSlices(u8, &base_pixels, &rig.pixels);
    cube.flash = .{ 1, 1, 1, 1 };
    try run(rig, cam, clear, &cube);
    try testing.expectEqual([3]u8{ 255, 255, 255 }, rig.px(64, 64));
    cube.flash = .{ 1, 0, 0, 1 };
    try run(rig, cam, clear, &cube);
    const red = rig.px(64, 64);
    try testing.expect(red[0] == 255 and red[1] == 0 and red[2] == 0);
    // Half white in linear light: the base colour decoded, mixed halfway to 1, encoded.
    const lin = srgbToLinear(base[0]);
    const want = linearToSrgb(lin + (1 - lin) * 0.5);
    cube.flash = .{ 1, 1, 1, 0.5 };
    try run(rig, cam, clear, &cube);
    const half = rig.px(64, 64);
    try testing.expect(@abs(@as(i32, half[0]) - want) <= 3 and half[0] == half[1] and half[1] == half[2]);
    // Out of range or non-finite input is clamped or ignored, never a stray colour.
    cube.flash = .{ 5, -5, std.math.nan(f32), 9 };
    try run(rig, cam, clear, &cube);
    const wild = rig.px(64, 64);
    try testing.expect(wild[0] == 255 and wild[1] == 0 and wild[2] == 0);
}

test "a steep camera never mirrors or flips a card across the eye's nadir, and the heading is continuous" {
    // Pitch 80.5 degrees, over the 76 degrees (90 - fov / 2) from which a foot can lie between the nadir and the screen's bottom.
    var cam = g3.Camera.perspective(std.math.degreesToRadians(28), vw / vh, 0.5, 80, .metal);
    cam.lookAt(Vec3.init(0, 12, 1), Vec3.init(0, 0, -1), Vec3.unit_y);
    const basis = gpu.BillboardBasis3d.of(&cam);
    // Feet on both sides of the nadir (z = 1), left and right of the eye. The screen's right is +X, its up is -Z.
    for ([_]f32{ -2, -0.3, 0.3, 2 }) |x| {
        var prev: ?gpu.BillboardAxes3d = null;
        var z: f32 = -4;
        while (z <= 8) : (z += 0.05) {
            const axes = basis.cardAxes(Vec3.init(x, 0, z), null);
            try testing.expect(axes.right.isFinite() and axes.up.isFinite());
            try testing.expectApproxEqAbs(@as(f32, 1), axes.right.length(), tol);
            // Never opposes the screen's right: the sprite is not mirrored, `flip_x` keeps its meaning.
            try testing.expect(axes.right.x > 0.5);
            // The top leans away from the heading and rises: it is never upside down.
            try testing.expect(axes.up.y > 0);
            if (prev) |p| {
                // Continuous: a 5 cm step of the foot turns the card by a few degrees at most, with no snap across the nadir.
                try testing.expect(axes.right.dot(p.right) > 0.97);
                try testing.expect(axes.up.dot(p.up) > 0.97);
            }
            prev = axes;
        }
    }
    // Straight under the eye: the camera's own heading.
    try near(basis.cardAxes(Vec3.init(0, 0, 1), null).right, Vec3.unit_x);
}

test "picking uses the viewport's aspect, as the drawer does, whatever the camera's was" {
    const cam = gameCamera();
    var wrong = cam;
    wrong.setAspect(2.5); // the caller's camera was built for another window
    const vp: g3.Viewport = .{ .width = vw, .height = vh };
    const card: gpu.Billboard3d = .{ .texture = undefined, .src = undefined, .position = .{ 1.5, 0, -2 }, .size = .{ 1, 1 }, .mode = .card };
    const list = [_]gpu.Billboard3d{card};
    const axes = gpu.BillboardBasis3d.of(&cam).axes(&card);
    const mid = cam.project(Vec3.init(1.5, 0, -2).add(axes.up.scale(0.5)), vp).?;
    const right = gpu.pickBillboards3d(&cam, vp, mid.x, mid.y, &list, .{});
    const mismatched = gpu.pickBillboards3d(&wrong, vp, mid.x, mid.y, &list, .{});
    try testing.expect(right != null and mismatched != null);
    try testing.expectEqual(right.?.index, mismatched.?.index);
    try testing.expectApproxEqAbs(right.?.t, mismatched.?.t, 1e-3);
    // An empty viewport keeps the camera's own aspect and never crashes.
    _ = gpu.pickBillboards3d(&wrong, .{ .width = 0, .height = 0 }, 1, 1, &list, .{});
}

fn stripCamera() g3.Camera {
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 0, 3.5), Vec3.zero, Vec3.unit_y);
    return cam;
}

test "a skinned instance flashes: full red is pure red, amount zero changes no pixel" {
    const a = testing.allocator;
    const rig = try scene3d_gpu.Rig.init(a);
    defer rig.deinit(a);
    const bytes = try fixture.skinnedBlob(a, false, .{ 0.9, 0.6, 0.3, 1 });
    defer a.free(bytes);
    const skinned = try rig.drawer.loadMesh(bytes, null);
    defer rig.drawer.unloadMesh(skinned);
    const pal = try fixture.palette(a, false, 0.9, 0.4);
    defer a.free(pal);
    const clear: gpu.Clear3d = .{ .color_depth = .{ .r = 60, .g = 60, .b = 60, .a = 255 } };
    var inst: gpu.Instance3d = .{ .mesh = skinned, .world = Mat4.translation(Vec3.init(0, -1, 0)), .skin = pal };
    const run = struct {
        fn go(r: *scene3d_gpu.Rig, i: *const gpu.Instance3d, k: gpu.Clear3d) !void {
            const list = [_]gpu.Instance3d{i.*};
            try renderScene(r, .{ .camera = stripCamera(), .clear = k, .lighting = flatLight(), .instances = &list });
        }
    }.go;
    try run(rig, &inst, clear);
    const base = rig.pixels;
    const mid = rig.px(size / 2, size / 2);
    try testing.expect(!(mid[0] == 60 and mid[1] == 60 and mid[2] == 60)); // the strip covers the centre
    inst.flash = .{ 0, 1, 0, 0 };
    try run(rig, &inst, clear);
    try testing.expectEqualSlices(u8, &base, &rig.pixels);
    inst.flash = .{ 1, 0, 0, 1 };
    try run(rig, &inst, clear);
    try testing.expectEqual([3]u8{ 255, 0, 0 }, rig.px(size / 2, size / 2));
    try testing.expect(!std.mem.eql(u8, &base, &rig.pixels));
}

test "the flash survives the lit and the fogged pipelines" {
    const a = testing.allocator;
    const rig = try scene3d_gpu.Rig.init(a);
    defer rig.deinit(a);
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 0, 6), Vec3.zero, Vec3.unit_y);
    const clear: gpu.Clear3d = .{ .color_depth = .{ .r = 60, .g = 60, .b = 60, .a = 255 } };
    var cube: gpu.Instance3d = .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.zero, .scale = Vec3.splat(3) }) };
    const dark: gpu.Lighting3d = .{ .sun = null, .ambient = .{ .flat = .{ 0.1, 0.1, 0.1 } } };
    const point = [_]gpu.Light3d{.{ .position = .{ 0, 0, 4 }, .range = 12, .intensity = 2, .color = .{ 1, 1, 1 } }};
    const Lit = struct {
        fn go(r: *scene3d_gpu.Rig, c: g3.Camera, k: gpu.Clear3d, inst: *const gpu.Instance3d, lighting: gpu.Lighting3d, lights: []const gpu.Light3d, fog: ?gpu.DistanceFog3d) !void {
            const list = [_]gpu.Instance3d{inst.*};
            try renderScene(r, .{ .camera = c, .clear = k, .lighting = lighting, .instances = &list, .lights = lights, .distance_fog = fog });
        }
    }.go;
    // Lit by a point light: the flash is after the lighting.
    try Lit(rig, cam, clear, &cube, dark, &point, null);
    const lit_base = rig.pixels;
    try testing.expect(rig.px(64, 64)[0] > 60);
    cube.flash = .{ 0, 1, 0, 0 };
    try Lit(rig, cam, clear, &cube, dark, &point, null);
    try testing.expectEqualSlices(u8, &lit_base, &rig.pixels);
    cube.flash = .{ 1, 0, 0, 1 };
    try Lit(rig, cam, clear, &cube, dark, &point, null);
    try testing.expectEqual([3]u8{ 255, 0, 0 }, rig.px(64, 64));
    // Distance fog: the flash is before the fog, so half fog toward blue mixes the red flash with it (linear 0.5 is sRGB 188).
    const fog: gpu.DistanceFog3d = .{ .color = .{ 0, 0, 1 }, .start = 0.01, .end = 0.02, .max_opacity = 0.5 };
    cube.flash = .{ 0, 0, 0, 0 };
    try Lit(rig, cam, clear, &cube, flatLight(), &.{}, fog);
    const fog_base = rig.pixels;
    cube.flash = .{ 1, 0, 0, 0 };
    try Lit(rig, cam, clear, &cube, flatLight(), &.{}, fog);
    try testing.expectEqualSlices(u8, &fog_base, &rig.pixels);
    cube.flash = .{ 1, 0, 0, 1 };
    try Lit(rig, cam, clear, &cube, flatLight(), &.{}, fog);
    const px = rig.px(64, 64);
    try testing.expect(@abs(@as(i32, px[0]) - 188) <= 3 and px[1] <= 1 and @abs(@as(i32, px[2]) - 188) <= 3);
}
