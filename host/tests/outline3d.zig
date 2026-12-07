//! The outline and the see-through silhouette (docs/3d.md "Outline and see-through silhouette"): pixels on lavapipe for a static, a
//! skinned and a VAT instance. The CPU lists are in `scene3d_cpu.zig`.
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const g3 = host.scene3d;
const Vec3 = g3.Vec3;
const Mat4 = g3.Mat4;
const gk_mesh = @import("gk_mesh");
const format = gk_mesh.format;
const write = gk_mesh.write;
const vat = gk_mesh.vat;
const base = @import("scene3d.zig");
const Rig = base.Rig;
const size = base.size;

const testing = std.testing;

const grey: host.ui.draw.Color = .{ .r = 60, .g = 60, .b = 60, .a = 255 };
const Shot = [size * size * 4]u8;
const Subject = enum { static, skinned, vat };
const red_outline: gpu.Outline3d = .{ .color = .{ 1, 0, 0, 1 }, .width = 4 };
const green_silhouette: gpu.Silhouette3d = .{ .color = .{ 0, 1, 0, 1 } };

fn lookCamera(eye: Vec3) g3.Camera {
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(eye, Vec3.zero, Vec3.unit_y);
    return cam;
}

fn pixel(shot: *const Shot, x: usize, y: usize) [3]u8 {
    return shot[(y * size + x) * 4 ..][0..3].*;
}

fn isRed(c: [3]u8) bool {
    return c[0] > 200 and c[1] < 60 and c[2] < 60;
}

fn isGreen(c: [3]u8) bool {
    return c[1] > 200 and c[0] < 60 and c[2] < 60;
}

fn isGrey(c: [3]u8) bool {
    return c[0] == grey.r and c[1] == grey.g and c[2] == grey.b;
}

/// Pixels of `shot` in columns `x0..x1` for which `test_fn` holds.
fn count(shot: *const Shot, x0: usize, x1: usize, comptime test_fn: fn ([3]u8) bool) usize {
    var n: usize = 0;
    for (0..size) |y| for (x0..x1) |x| {
        if (test_fn(pixel(shot, x, y))) n += 1;
    };
    return n;
}

/// Two closed cubes of 1 m, the second 1.2 m behind the first and 0.3 m to the right, so the model is not convex: seen from the front the first cube hides a
/// part of the second. Smooth corner normals (diagonal, so a vertex moves `width` pixels along the diagonal and its edge by about 0.7 of it). It is a skinned model
/// (one joint), its VAT (a still clip, a second frame the same) and plain.
/// The animation fixture's strip is a flat sheet, which an outline cannot grow: its normals face the camera.
const Strip = struct {
    mesh: gpu.MeshId,
    vat: gpu.VatId,
    pal: []const [16]f32,
    bytes: []u8,
    vat_bytes: []u8,

    const corner_count = 16;

    fn corner(i: usize) [3]f32 {
        const back: f32 = if (i >= 8) 1 else 0;
        return .{ (if (i & 1 != 0) @as(f32, 0.5) else -0.5) + 0.3 * back, if (i & 2 != 0) 0.5 else -0.5, (if (i & 4 != 0) @as(f32, 0.5) else -0.5) - 1.2 * back };
    }

    fn normal(i: usize) [3]f32 {
        const k = i % 8;
        return .{ if (k & 1 != 0) 0.57735026 else -0.57735026, if (k & 2 != 0) 0.57735026 else -0.57735026, if (k & 4 != 0) 0.57735026 else -0.57735026 };
    }

    fn snorm(v: f32) i16 {
        return @intFromFloat(@round(std.math.clamp(v, -1, 1) * 32767));
    }

    /// The 12 triangles, wound counter-clockwise seen from outside.
    fn indices() [72]u16 {
        const faces = [6][4]u16{ .{ 1, 3, 7, 5 }, .{ 0, 4, 6, 2 }, .{ 2, 6, 7, 3 }, .{ 0, 1, 5, 4 }, .{ 4, 5, 7, 6 }, .{ 0, 2, 3, 1 } };
        var out: [72]u16 = undefined;
        for (0..2) |cube| for (faces, 0..) |f, k| {
            const b: u16 = @intCast(cube * 8);
            out[cube * 36 + k * 6 ..][0..6].* = .{ b + f[0], b + f[1], b + f[2], b + f[0], b + f[2], b + f[3] };
        };
        return out;
    }

    fn vertices(a: std.mem.Allocator) ![]u8 {
        var pos: [corner_count][3]f32 = undefined;
        var nrm: [corner_count][3]f32 = undefined;
        for (0..corner_count) |i| {
            pos[i] = corner(i);
            nrm[i] = normal(i);
        }
        return vertexBytes(a, &pos, &nrm);
    }

    fn init(a: std.mem.Allocator, drawer: *gpu.Drawer) !Strip {
        const v = try vertices(a);
        defer a.free(v);
        var sv: [corner_count * 8]u8 = undefined;
        for (0..corner_count) |i| sv[i * 8 ..][0..8].* = .{ 0, 0, 0, 0, 255, 0, 0, 0 };
        const idx = indices();
        const bytes = try write.build(a, .{
            .nodes = &.{ .{ .name = "root" }, .{ .parent = 0 }, .{ .mesh = 0, .skin = 0, .name = "cube" } },
            .meshes = &.{.{ .first_primitive = 0, .primitive_count = 1 }},
            .primitives = &.{.{ .material = 0, .flags = format.prim_has_uv, .vertices = v, .indices = .{ .u16 = &idx }, .skin = 0, .skin_vertices = &sv }},
            .materials = &.{.{ .base_color = .{ 0.3, 0.4, 0.9, 1 }, .metallic = 0, .roughness = 0.6 }},
            .skins = &.{.{ .joints = &.{.{ .node = 1, .ibm = Mat4.identity.m }} }},
        });
        errdefer a.free(bytes);
        const mesh = try drawer.loadMesh(bytes, null);
        var texels: [2 * corner_count][4]u16 = undefined;
        const lo = [3]f32{ -0.5, -0.5, -1.7 };
        const hi = [3]f32{ 0.8, 0.5, 0.5 };
        for (0..2) |f| for (0..corner_count) |i| {
            const q = vat.quantizePosition(lo, hi, corner(i));
            texels[f * corner_count + i] = .{ q[0], q[1], q[2], vat.encodeNormal(normal(i)) };
        };
        const vat_bytes = try vat.build(a, .{
            .mesh_hash = vat.meshHash(bytes),
            .prims = &.{.{ .mesh_primitive = 0, .vertex_count = corner_count }},
            .clips = &.{.{ .name = "still", .frame_count = 2, .fps = 2, .loop = true, .aabb_min = lo, .aabb_max = hi }},
            .bound_min = lo,
            .bound_max = hi,
            .max_size = 256,
            .texels = &texels,
        });
        errdefer a.free(vat_bytes);
        const id = try drawer.loadVat(mesh, vat_bytes);
        const pal = try a.dupe([16]f32, &.{Mat4.identity.m});
        return .{ .mesh = mesh, .vat = id, .pal = pal, .bytes = bytes, .vat_bytes = vat_bytes };
    }

    fn deinit(s: Strip, a: std.mem.Allocator) void {
        a.free(s.pal);
        a.free(s.vat_bytes);
        a.free(s.bytes);
    }
};

fn vertexBytes(a: std.mem.Allocator, pos: []const [3]f32, nrm: []const [3]f32) ![]u8 {
    const out = try a.alloc(u8, pos.len * format.vertex_stride);
    for (pos, nrm, 0..) |p, n, i| {
        const b = out[i * format.vertex_stride ..][0..format.vertex_stride];
        for (p, 0..) |x, k| std.mem.writeInt(u32, b[k * 4 ..][0..4], @bitCast(x), .little);
        const n4 = [4]i16{ Strip.snorm(n[0]), Strip.snorm(n[1]), Strip.snorm(n[2]), 0 };
        const t4 = [4]i16{ 32767, 0, 0, 32767 };
        for (n4, 0..) |x, k| std.mem.writeInt(i16, b[format.vertex_normal_offset + k * 2 ..][0..2], x, .little);
        for (t4, 0..) |x, k| std.mem.writeInt(i16, b[format.vertex_tangent_offset + k * 2 ..][0..2], x, .little);
        for ([2]f32{ 0, 0 }, 0..) |x, k| std.mem.writeInt(u32, b[format.vertex_uv_offset + k * 4 ..][0..4], @bitCast(x), .little);
        b[format.vertex_color_offset..][0..4].* = .{ 255, 255, 255, 255 };
    }
    return out;
}

/// A static model of the back cube of `Strip` (opaque) and the front cube (alpha tested, fully opaque pixels), as two primitives of one mesh.
fn maskedPair(a: std.mem.Allocator, drawer: *gpu.Drawer) !gpu.MeshId {
    var pos: [2][8][3]f32 = undefined;
    var nrm: [2][8][3]f32 = undefined;
    for (0..8) |i| {
        pos[0][i] = Strip.corner(8 + i);
        pos[1][i] = Strip.corner(i);
        nrm[0][i] = Strip.normal(i);
        nrm[1][i] = Strip.normal(i);
    }
    const back = try vertexBytes(a, &pos[0], &nrm[0]);
    defer a.free(back);
    const front = try vertexBytes(a, &pos[1], &nrm[1]);
    defer a.free(front);
    const idx = Strip.indices()[0..36].*;
    const bytes = try write.build(a, .{
        .nodes = &.{.{ .mesh = 0 }},
        .meshes = &.{.{ .first_primitive = 0, .primitive_count = 2 }},
        .primitives = &.{
            .{ .material = 0, .flags = format.prim_has_uv, .vertices = back, .indices = .{ .u16 = &idx } },
            .{ .material = 1, .flags = format.prim_has_uv, .vertices = front, .indices = .{ .u16 = &idx } },
        },
        .materials = &.{
            .{ .base_color = .{ 0.3, 0.4, 0.9, 1 }, .metallic = 0, .roughness = 0.6 },
            .{ .base_color = .{ 0.9, 0.4, 0.3, 1 }, .metallic = 0, .roughness = 0.6, .alpha_mode = .mask },
        },
    });
    defer a.free(bytes);
    return drawer.loadMesh(bytes, null);
}

/// A double sided blue square of 1 m in the XY plane whose normals lean to +x, so an outline moves it to the right on the screen.
fn leaningSheet(a: std.mem.Allocator, drawer: *gpu.Drawer) !gpu.MeshId {
    const pos = [4][3]f32{ .{ -0.5, -0.5, 0 }, .{ 0.5, -0.5, 0 }, .{ 0.5, 0.5, 0 }, .{ -0.5, 0.5, 0 } };
    const nrm = [4][3]f32{ .{ 0.6, 0, 0.8 }, .{ 0.6, 0, 0.8 }, .{ 0.6, 0, 0.8 }, .{ 0.6, 0, 0.8 } };
    const v = try vertexBytes(a, &pos, &nrm);
    defer a.free(v);
    const idx = [6]u16{ 0, 1, 2, 0, 2, 3 };
    const bytes = try write.build(a, .{
        .nodes = &.{.{ .mesh = 0 }},
        .meshes = &.{.{ .first_primitive = 0, .primitive_count = 1 }},
        .primitives = &.{.{ .material = 0, .flags = format.prim_has_uv, .vertices = v, .indices = .{ .u16 = &idx } }},
        .materials = &.{.{ .base_color = .{ 0, 0, 1, 1 }, .metallic = 0, .roughness = 0.6, .double_sided = true }},
    });
    defer a.free(bytes);
    return drawer.loadMesh(bytes, null);
}

const Setup = struct {
    inst: [2]gpu.Instance3d = undefined,
    crowd: [1]gpu.VatInstance3d = undefined,
    n_inst: usize = 0,
    n_crowd: usize = 0,

    /// One subject at `world`, with the outline and silhouette asked for, and a wall in front of its right half when `wall`.
    fn set(l: *Setup, rig: *const Rig, strip: Strip, subject: Subject, world: Mat4, outline: ?gpu.Outline3d, silhouette: ?gpu.Silhouette3d, wall: bool) void {
        l.n_inst = 0;
        l.n_crowd = 0;
        switch (subject) {
            .static => l.inst[0] = .{ .mesh = strip.mesh, .world = world, .outline = outline, .silhouette = silhouette },
            .skinned => l.inst[0] = .{ .mesh = strip.mesh, .world = world, .skin = strip.pal, .outline = outline, .silhouette = silhouette },
            .vat => l.crowd[0] = .{ .vat = strip.vat, .world = world, .outline = outline, .silhouette = silhouette },
        }
        if (subject == .vat) l.n_crowd = 1 else l.n_inst = 1;
        if (wall) {
            l.inst[l.n_inst] = .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(1, 0, 1.5), .scale = Vec3.init(2, 4, 0.2) }), .tint = .{ 0.5, 0.5, 0.5, 1 } };
            l.n_inst += 1;
        }
    }

    fn scene(l: *const Setup, eye: Vec3) gpu.Scene3d {
        return l.sceneWith(lookCamera(eye));
    }

    fn sceneWith(l: *const Setup, camera: g3.Camera) gpu.Scene3d {
        return .{
            .camera = camera,
            .clear = .{ .color_depth = grey },
            .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } },
            .instances = l.inst[0..l.n_inst],
            .vat_instances = l.crowd[0..l.n_crowd],
        };
    }
};

fn shoot(rig: *Rig, scene: gpu.Scene3d) !Shot {
    const layers = [_]gpu.Layer{.{ .scene3d = scene }};
    try rig.render(.{ .layers = &layers });
    return rig.pixels;
}

/// The width in pixels of the red run left of the subject on the middle row: from the first red pixel to the first one that is not red.
fn ringWidth(shot: *const Shot) usize {
    return ringWith(shot, isRed);
}

fn ringWith(shot: *const Shot, comptime red: fn ([3]u8) bool) usize {
    const y = size / 2;
    var x: usize = 0;
    while (x < size and !red(pixel(shot, x, y))) x += 1;
    var n: usize = 0;
    while (x + n < size and red(pixel(shot, x + n, y))) n += 1;
    return n;
}

fn isRedish(c: [3]u8) bool {
    return c[0] > 140 and c[1] < 100 and c[2] < 100;
}

fn orthoCamera(eye: Vec3) g3.Camera {
    var cam = g3.Camera.ortho(4, 1.0, 0.1, 1000, .metal);
    cam.lookAt(eye, Vec3.zero, Vec3.unit_y);
    return cam;
}

const strip_world = Mat4.identity;

test "an outline is a ring of its width in pixels on every kind of subject, and does not change the subject" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const strip = try Strip.init(a, &rig.drawer);
    defer strip.deinit(a);
    var l: Setup = .{};
    inline for (.{ .static, .skinned, .vat }) |subject| {
        l.set(rig, strip, subject, strip_world, null, null, false);
        const plain = try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)));
        try testing.expectEqual(@as(usize, 0), count(&plain, 0, size, isRed));
        l.set(rig, strip, subject, strip_world, red_outline, null, false);
        const outlined = try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)));
        try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().fx_draws);
        // The ring is about 4 pixels (the strip is narrow, so its own pixels are the part that is not red).
        const w = ringWidth(&outlined);
        try testing.expect(w >= 3 and w <= 5);
        // The outline adds pixels only where the plain frame was background (on the left, where the first cube hides the second).
        for (0..size) |y| for (0..size / 2) |x| {
            if (!isGrey(pixel(&plain, x, y))) try testing.expectEqual(pixel(&plain, x, y), pixel(&outlined, x, y));
        };
    }
}

test "the outline is as wide on screen at any distance, and a wider one is wider" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const strip = try Strip.init(a, &rig.drawer);
    defer strip.deinit(a);
    var l: Setup = .{};
    l.set(rig, strip, .skinned, strip_world, red_outline, null, false);
    const near = ringWidth(&(try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)))));
    l.set(rig, strip, .skinned, Mat4.translation(Vec3.init(0, 0, -4)), red_outline, null, false);
    const far = ringWidth(&(try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)))));
    try testing.expect(near >= 3 and far >= 3);
    try testing.expect(@max(near, far) - @min(near, far) <= 1);
    l.set(rig, strip, .skinned, strip_world, .{ .color = .{ 1, 0, 0, 1 }, .width = 9 }, null, false);
    const wide = ringWidth(&(try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)))));
    try testing.expect(wide >= 2 * near - 1 and wide >= 5 and wide <= 8);
}

test "no outline and no silhouette is the frame as it was; a zero width and a colourless one draw nothing" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const strip = try Strip.init(a, &rig.drawer);
    defer strip.deinit(a);
    var l: Setup = .{};
    inline for (.{ .static, .skinned, .vat }) |subject| {
        l.set(rig, strip, subject, strip_world, null, null, true);
        const plain = try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)));
        l.set(rig, strip, subject, strip_world, .{ .width = 0 }, .{ .color = .{ 1, 1, 1, 0 } }, true);
        const none = try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)));
        try testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().fx_draws);
        try testing.expectEqualSlices(u8, &plain, &none);
    }
}

test "a silhouette fills what a wall hides, flat, and only that, for every kind of subject" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const strip = try Strip.init(a, &rig.drawer);
    defer strip.deinit(a);
    var l: Setup = .{};
    inline for (.{ .static, .skinned, .vat }) |subject| {
        // The wall covers the right half of the picture. Nothing is green without a silhouette.
        l.set(rig, strip, subject, strip_world, null, null, true);
        try testing.expectEqual(@as(usize, 0), count(&(try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)))), 0, size, isGreen));
        l.set(rig, strip, subject, strip_world, null, green_silhouette, true);
        const hidden = try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)));
        try testing.expect(count(&hidden, size / 2, size, isGreen) > 100);
        // The visible half is the subject itself: no green, and no tie with its own surface along the edge of the wall.
        try testing.expectEqual(@as(usize, 0), count(&hidden, 0, size / 2 - 2, isGreen));
        // With no wall nothing hides the subject, so the silhouette draws nowhere.
        l.set(rig, strip, subject, strip_world, null, green_silhouette, false);
        const open = try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)));
        try testing.expectEqual(@as(usize, 0), count(&open, 0, size, isGreen));
        try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().fx_draws);
    }
}

test "a translucent silhouette mixes with what it covers" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const strip = try Strip.init(a, &rig.drawer);
    defer strip.deinit(a);
    var l: Setup = .{};
    l.set(rig, strip, .skinned, strip_world, null, null, true);
    const wall = try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)));
    l.set(rig, strip, .skinned, strip_world, null, .{ .color = .{ 0, 1, 0, 0.5 } }, true);
    const mixed = try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)));
    var changed: usize = 0;
    for (0..size) |y| for (size / 2..size) |x| {
        const w = pixel(&wall, x, y);
        const m = pixel(&mixed, x, y);
        if (std.mem.eql(u8, &w, &m)) continue;
        changed += 1;
        // Half green over the grey wall: green rises, red and blue fall.
        try testing.expect(m[1] > w[1] and m[0] < w[0]);
    };
    try testing.expect(changed > 100);
}

test "an outline and a silhouette follow the wading clip" {
    const a = testing.allocator;
    const rig = try Rig.initWith(a, .{ .wading_clip = true });
    defer rig.deinit(a);
    const strip = try Strip.init(a, &rig.drawer);
    defer strip.deinit(a);
    var l: Setup = .{};
    inline for (.{ .skinned, .vat }) |subject| {
        l.set(rig, strip, subject, strip_world, red_outline, null, false);
        switch (subject) {
            .skinned => l.inst[0].wade = true,
            else => l.crowd[0].wade = true,
        }
        var scene = l.scene(Vec3.init(0, 0, 3.5));
        scene.clip_height = 0; // the middle row of the picture
        const shot = try shoot(rig, scene);
        var above: usize = 0;
        var under: usize = 0;
        for (0..size) |y| for (0..size) |x| {
            if (isRed(pixel(&shot, x, y))) {
                if (y < size / 2) above += 1 else under += 1;
            }
        };
        try testing.expect(above > 100);
        try testing.expectEqual(@as(usize, 0), under);
    }
}

test "an outline grows a closed mesh on every side by its width" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const cube: [1]gpu.Instance3d = .{.{ .mesh = rig.cube, .world = Mat4.identity, .tint = .{ 0.2, 0.4, 0.9, 1 }, .outline = red_outline }};
    var scene: gpu.Scene3d = .{
        .camera = lookCamera(Vec3.init(0, 0, 3.5)),
        .clear = .{ .color_depth = grey },
        .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } },
        .instances = &cube,
    };
    const shot = try shoot(rig, scene);
    // On the middle row: red, the cube, red, with the ring 4 pixels wide on both sides.
    const y = size / 2;
    var x: usize = 0;
    while (isGrey(pixel(&shot, x, y))) x += 1;
    var left: usize = 0;
    while (isRed(pixel(&shot, x + left, y))) left += 1;
    var right_end: usize = size - 1;
    while (isGrey(pixel(&shot, right_end, y))) right_end -= 1;
    var right: usize = 0;
    while (isRed(pixel(&shot, right_end - right, y))) right += 1;
    try testing.expect(left >= 3 and left <= 5 and right >= 3 and right <= 5);
    // In a viewport of a quarter of the target the ring is still 4 pixels.
    scene.viewport = .{ .x = 0, .y = 0, .width = size / 2, .height = size / 2 };
    const small = try shoot(rig, scene);
    const ym = size / 4;
    var xs: usize = 0;
    while (isGrey(pixel(&small, xs, ym))) xs += 1;
    var ring: usize = 0;
    while (isRed(pixel(&small, xs + ring, ym))) ring += 1;
    try testing.expect(ring >= 3 and ring <= 5);
}

test "a silhouette never shows through the subject's own parts, but a character behind a silhouetted one shows none there" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const strip = try Strip.init(a, &rig.drawer);
    defer strip.deinit(a);
    var l: Setup = .{};
    // Open view of the two cubes, the first hiding a part of the second: not one silhouette pixel.
    inline for (.{ .static, .skinned, .vat }) |subject| {
        l.set(rig, strip, subject, strip_world, null, .{ .color = .{ 0, 1, 0, 1 } }, false);
        const open = try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)));
        try testing.expectEqual(@as(usize, 0), count(&open, 0, size, isGreen));
        // The same with an opaque outline too.
        l.set(rig, strip, subject, strip_world, red_outline, .{ .color = .{ 0, 1, 0, 1 } }, false);
        const both = try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)));
        try testing.expectEqual(@as(usize, 0), count(&both, 0, size, isGreen));
        try testing.expect(count(&both, 0, size, isRed) > 50);
    }
    // A second silhouetted subject behind the first is hidden by it only, so it shows none there: the documented trade for the draw order.
    l.set(rig, strip, .static, strip_world, null, .{ .color = .{ 0, 1, 0, 1 } }, false);
    l.inst[1] = .{ .mesh = strip.mesh, .world = Mat4.translation(Vec3.init(0, 0, -4)), .silhouette = .{ .color = .{ 0, 1, 0, 1 } } };
    l.n_inst = 2;
    const stacked = try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)));
    try testing.expectEqual(@as(usize, 0), count(&stacked, 0, size, isGreen));
}

test "the outline and the silhouette work with an orthographic camera and a far plane of 1000" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const strip = try Strip.init(a, &rig.drawer);
    defer strip.deinit(a);
    var l: Setup = .{};
    inline for (.{ .static, .skinned, .vat }) |subject| {
        l.set(rig, strip, subject, strip_world, red_outline, null, false);
        const ring = ringWidth(&(try shoot(rig, l.sceneWith(orthoCamera(Vec3.init(0, 0, 30))))));
        try testing.expect(ring >= 2 and ring <= 5);
        l.set(rig, strip, subject, strip_world, null, green_silhouette, true);
        const hidden = try shoot(rig, l.sceneWith(orthoCamera(Vec3.init(0, 0, 30))));
        try testing.expect(count(&hidden, size / 2, size, isGreen) > 100);
        try testing.expectEqual(@as(usize, 0), count(&hidden, 0, size / 2 - 2, isGreen));
    }
}

test "the outline keeps its width next to the near plane and next to the far plane" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const strip = try Strip.init(a, &rig.drawer);
    defer strip.deinit(a);
    var l: Setup = .{};
    inline for (.{ .static, .skinned, .vat }) |subject| {
        // A 10 cm model 0.4 m from a camera whose near plane is 0.1 m.
        var near_cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
        near_cam.lookAt(Vec3.init(0, 0, 0.45), Vec3.zero, Vec3.unit_y);
        l.set(rig, strip, subject, Mat4.fromTrs(.{ .scale = Vec3.init(0.1, 0.1, 0.1) }), red_outline, null, false);
        const near = ringWidth(&(try shoot(rig, l.sceneWith(near_cam))));
        try testing.expect(near >= 2 and near <= 5);
        // A 20 m model 50 to 70 m from the camera, the far plane at 72 m.
        var far_cam = g3.Camera.perspective(0.9, 1.0, 0.1, 72, .metal);
        far_cam.lookAt(Vec3.init(0, 0, 60), Vec3.zero, Vec3.unit_y);
        l.set(rig, strip, subject, Mat4.fromTrs(.{ .scale = Vec3.init(20, 20, 20) }), red_outline, null, false);
        const far = ringWidth(&(try shoot(rig, l.sceneWith(far_cam))));
        try testing.expect(far >= 2 and far <= 5);
    }
}

test "the outline width is in pixels of the viewport at a render scale of one half" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const strip = try Strip.init(a, &rig.drawer);
    defer strip.deinit(a);
    try rig.drawer.enablePost(.{ .quality = .low, .scale = 0.5 });
    var l: Setup = .{};
    l.set(rig, strip, .skinned, strip_world, red_outline, null, false);
    const layers = [_]gpu.Layer{ .post_world, .{ .scene3d = l.scene(Vec3.init(0, 0, 3.5)) }, .{ .post = .{} } };
    try rig.renderComposed(.{ .layers = &layers, .clear = grey });
    const shot = rig.pixels;
    // The world target is 64 pixels wide, so its 2 pixel ring is 4 on the 128 pixel target: the same as at full scale (about 3 pixels).
    const ring = ringWith(&shot, isRedish);
    try testing.expect(ring >= 2 and ring <= 6);
}

test "prepareOutline builds the pipelines ahead, so the first outlined frame creates none" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const strip = try Strip.init(a, &rig.drawer);
    defer strip.deinit(a);
    var l: Setup = .{};
    l.set(rig, strip, .skinned, strip_world, null, null, false);
    _ = try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)));
    l.set(rig, strip, .vat, strip_world, null, null, false);
    _ = try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)));
    try rig.drawer.prepareOutline(.{});
    const created = gpu.gpu_counters.pipelines_created;
    inline for (.{ .static, .skinned, .vat }) |subject| {
        l.set(rig, strip, subject, strip_world, red_outline, green_silhouette, true);
        _ = try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)));
        try testing.expectEqual(created, gpu.gpu_counters.pipelines_created);
        try testing.expect(rig.drawer.scene3dStats().fx_draws >= 2);
    }
}

test "a failed outline pipeline build is logged and skipped, and the frame draws without it" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const strip = try Strip.init(a, &rig.drawer);
    defer strip.deinit(a);
    var l: Setup = .{};
    gpu.Health.quiet = true;
    defer gpu.Health.quiet = false;
    l.set(rig, strip, .skinned, strip_world, null, null, false);
    const plain = try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)));
    rig.drawer.scene.fail_fx_build = true;
    l.set(rig, strip, .skinned, strip_world, red_outline, null, false);
    const failed = try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)));
    try testing.expectEqualSlices(u8, &plain, &failed);
    // Only the one kind that was asked for is marked, not every kind.
    try testing.expectEqual(@as(u32, 1), @popCount(rig.drawer.scene.fx_failed));
    // The next frame does not ask again (the flag is off now and still nothing is drawn), and the other kinds still work.
    rig.drawer.scene.fail_fx_build = false;
    const again = try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)));
    try testing.expectEqualSlices(u8, &plain, &again);
    l.set(rig, strip, .vat, strip_world, red_outline, null, false);
    try testing.expect(count(&(try shoot(rig, l.scene(Vec3.init(0, 0, 3.5)))), 0, size, isRed) > 50);
}

test "the classic distance fog mixes into an outline and a silhouette like into the scene" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const strip = try Strip.init(a, &rig.drawer);
    defer strip.deinit(a);
    var l: Setup = .{};
    inline for (.{ false, true }) |per_vertex| {
        l.set(rig, strip, .skinned, strip_world, red_outline, green_silhouette, true);
        var scene = l.scene(Vec3.init(0, 0, 3.5));
        const clear = try shoot(rig, scene);
        try testing.expect(count(&clear, size / 2, size, isGreen) > 100);
        // A red fog, about a third of the way to complete at the subject's distance: the green gets red in it, and the red outline stays red.
        scene.distance_fog = .{ .color = .{ 1, 0, 0 }, .start = 0, .end = 10, .per_vertex = per_vertex };
        const fogged = try shoot(rig, scene);
        try testing.expectEqual(@as(usize, 0), count(&fogged, 0, size, isGreen));
        var mixed: usize = 0;
        for (0..size) |y| for (size / 2..size) |x| {
            const c = pixel(&fogged, x, y);
            if (c[0] > 60 and c[1] > 100 and c[2] < 60) mixed += 1;
        };
        try testing.expect(mixed > 100);
    }
}

test "a silhouette does not show through the alpha-tested parts of its own instance" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const pair = try maskedPair(a, &rig.drawer);
    const list = [_]gpu.Instance3d{.{ .mesh = pair, .silhouette = green_silhouette }};
    const scene: gpu.Scene3d = .{
        .camera = lookCamera(Vec3.init(0, 0, 3.5)),
        .clear = .{ .color_depth = grey },
        .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } },
        .instances = &list,
    };
    // In the open the front (alpha-tested) cube hides a part of the back cube: no silhouette there.
    const open = try shoot(rig, scene);
    try testing.expect(count(&open, 0, size, isGrey) < size * size - 2000);
    try testing.expectEqual(@as(usize, 0), count(&open, 0, size, isGreen));
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().silhouettes);
}

test "an outline hull loses the depth test against a double sided sheet with a perspective camera and a far plane of 10000" {
    const a = testing.allocator;
    const rig = try Rig.init(a);
    defer rig.deinit(a);
    const sheet = try leaningSheet(a, &rig.drawer);
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 10000, .metal);
    cam.lookAt(Vec3.init(0, 0, 3.5), Vec3.zero, Vec3.unit_y);
    const list = [_]gpu.Instance3d{.{ .mesh = sheet, .outline = .{ .color = .{ 1, 0, 0, 1 }, .width = 6 } }};
    const scene: gpu.Scene3d = .{
        .camera = cam,
        .clear = .{ .color_depth = grey },
        .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } },
        .instances = &list,
    };
    const shot = try shoot(rig, scene);
    // The sheet covers about columns 45 to 83 and rows 45 to 83. Inside it nothing is red (the hull is behind the sheet), and the halo to its right is.
    var inside: usize = 0;
    var halo: usize = 0;
    for (50..78) |y| {
        for (48..80) |x| {
            if (isRed(pixel(&shot, x, y))) inside += 1;
        }
        for (85..89) |x| {
            if (isRed(pixel(&shot, x, y))) halo += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), inside);
    try testing.expect(halo > 100);
}
