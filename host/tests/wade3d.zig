//! The wading clip (docs/3d.md "Wading clip"): an instance that opts in is clipped below `Scene3d.clip_height` in the colour pass and in
//! the shadow maps; everything else, and every frame with the level null, is as it was. Pixels on lavapipe, the CPU records on a
//! `HeadlessDrawer`.
const std = @import("std");
const host = @import("../root.zig");
const gpu = host.gpu;
const g3 = host.scene3d;
const Vec3 = g3.Vec3;
const Mat4 = g3.Mat4;
const fixture = @import("anim_fixture.zig");
const base = @import("scene3d.zig");
const Rig = base.Rig;
const size = base.size;

const testing = std.testing;

const grey: host.ui.draw.Color = .{ .r = 60, .g = 60, .b = 60, .a = 255 };
const strip_color = [4]f32{ 0.9, 0.6, 0.3, 1 };
const Shot = [size * size * 4]u8;
const Subject = enum { static, skinned, vat };

fn lookCamera(eye: Vec3, target: Vec3) g3.Camera {
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(eye, target, Vec3.unit_y);
    return cam;
}

fn lum(c: [3]u8) f32 {
    return (@as(f32, @floatFromInt(c[0])) + @as(f32, @floatFromInt(c[1])) + @as(f32, @floatFromInt(c[2]))) / 3.0;
}

/// The strip as a skinned model (rest pose), as its VAT (one still clip), and a cube: the three kinds of wader.
const Wader = struct {
    skinned: gpu.MeshId,
    vat: gpu.VatId,
    pal: []const [16]f32,
    bytes: []u8,
    vat_bytes: []u8,

    fn init(a: std.mem.Allocator, drawer: *gpu.Drawer) !Wader {
        const bytes = try fixture.skinnedBlob(a, false, strip_color);
        errdefer a.free(bytes);
        const skinned = try drawer.loadMesh(bytes, null);
        const identity = Mat4.identity.m;
        const poses = [_]fixture.Pose{ fixture.pose(&.{ identity, fixture.bend(0, 0) }), fixture.pose(&.{ identity, fixture.bend(0, 0) }) };
        const bent = [_]fixture.Pose{fixture.pose(&.{ identity, fixture.bend(0, 0.35) })};
        const vat_bytes = try fixture.vatBlob(a, bytes, &.{
            .{ .name = "still", .fps = 2, .loop = true, .poses = &poses },
            .{ .name = "bent", .fps = 2, .loop = false, .poses = &bent },
        });
        errdefer a.free(vat_bytes);
        const vat = try drawer.loadVat(skinned, vat_bytes);
        const pal = try fixture.palette(a, false, 0, 0);
        return .{ .skinned = skinned, .vat = vat, .pal = pal, .bytes = bytes, .vat_bytes = vat_bytes };
    }

    fn deinit(w: Wader, a: std.mem.Allocator) void {
        a.free(w.pal);
        a.free(w.vat_bytes);
        a.free(w.bytes);
    }
};

/// The lists of one scene with one subject in it (and the ground, if asked), alive until the next call.
const Lists = struct {
    inst: [2]gpu.Instance3d = undefined,
    crowd: [1]gpu.VatInstance3d = undefined,
    n_inst: usize = 0,
    n_crowd: usize = 0,

    fn set(l: *Lists, rig: *const Rig, w: Wader, subject: Subject, world: Mat4, wade: bool) void {
        l.n_inst = 0;
        l.n_crowd = 0;
        switch (subject) {
            .static => {
                l.inst[0] = .{ .mesh = w.skinned, .world = world, .wade = wade };
                l.n_inst = 1;
            },
            .skinned => {
                l.inst[0] = .{ .mesh = w.skinned, .world = world, .skin = w.pal, .wade = wade };
                l.n_inst = 1;
            },
            .vat => {
                l.crowd[0] = .{ .vat = w.vat, .world = world, .wade = wade };
                l.n_crowd = 1;
            },
        }
        _ = rig;
    }
};

fn shoot(rig: *Rig, scene: gpu.Scene3d) !Shot {
    const layers = [_]gpu.Layer{.{ .scene3d = scene }};
    try rig.render(.{ .layers = &layers });
    return rig.pixels;
}

fn isBackground(shot: *const Shot, x: usize, y: usize) bool {
    const p = shot[(y * size + x) * 4 ..][0..3];
    return p[0] == grey.r and p[1] == grey.g and p[2] == grey.b;
}

const strip_world = Mat4.translation(Vec3.init(0, -1, 0));

fn stripScene(l: *const Lists, clip: ?f32) gpu.Scene3d {
    return .{
        .camera = lookCamera(Vec3.init(0, 0, 3.5), Vec3.zero),
        .clear = .{ .color_depth = grey },
        .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } },
        .instances = l.inst[0..l.n_inst],
        .vat_instances = l.crowd[0..l.n_crowd],
        .clip_height = clip,
    };
}

/// Rows of the strip's pixels: `covered` in rows 0 to 63 (the half above the level), `under` below it, in `shot`.
fn halves(shot: *const Shot) struct { above: usize, under: usize } {
    var above: usize = 0;
    var under: usize = 0;
    for (0..size) |y| for (0..size) |x| {
        if (isBackground(shot, x, y)) continue;
        if (y < size / 2) above += 1 else under += 1;
    };
    return .{ .above = above, .under = under };
}

test "an opted-in unit is clipped at the water level, hard: nothing under the line, the upper half as it was" {
    const a = testing.allocator;
    const rig = try Rig.initWith(a, .{ .wading_clip = true });
    defer rig.deinit(a);
    const w = try Wader.init(a, &rig.drawer);
    defer w.deinit(a);
    var l: Lists = .{};
    inline for (.{ .static, .skinned, .vat }) |subject| {
        l.set(rig, w, subject, strip_world, false);
        const whole = try shoot(rig, stripScene(&l, 0));
        const full = halves(&whole);
        try testing.expect(full.above > 800 and full.under > 800);
        // Opted in: the level is y = 0, the middle row of the picture (the camera looks along -Z from y = 0).
        l.set(rig, w, subject, strip_world, true);
        const cut = try shoot(rig, stripScene(&l, 0));
        try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().wade);
        const parts = halves(&cut);
        try testing.expectEqual(@as(usize, 0), parts.under);
        try testing.expectEqual(full.above, parts.above);
        // The part above is the unclipped picture, pixel for pixel, but for the edge row.
        for (0..size / 2 - 1) |y| for (0..size) |x| {
            for (0..3) |k| try testing.expect(@abs(@as(i16, cut[(y * size + x) * 4 + k]) - @as(i16, whole[(y * size + x) * 4 + k])) <= 2);
        };
        // A level above the whole unit draws nothing of it; one below it draws all of it.
        try testing.expectEqual(@as(usize, 0), halves(&(try shoot(rig, stripScene(&l, 5)))).above);
        const dry = try shoot(rig, stripScene(&l, -5));
        try testing.expectEqualSlices(u8, &whole, &dry);
    }
}

test "the unit opts in and the scene names a level: without either, the unit draws whole and the frame is the unflagged frame" {
    const a = testing.allocator;
    const rig = try Rig.initWith(a, .{ .wading_clip = true });
    defer rig.deinit(a);
    const w = try Wader.init(a, &rig.drawer);
    defer w.deinit(a);
    var l: Lists = .{};
    inline for (.{ .static, .skinned, .vat }) |subject| {
        l.set(rig, w, subject, strip_world, false);
        const plain = try shoot(rig, stripScene(&l, null));
        // A level with no opted-in unit: props and terrain are not clipped.
        const level_only = try shoot(rig, stripScene(&l, 0));
        try testing.expectEqualSlices(u8, &plain, &level_only);
        try testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().wade);
        // An opted-in unit with no level (null, or not a number) is not clipped either.
        l.set(rig, w, subject, strip_world, true);
        const flag_only = try shoot(rig, stripScene(&l, null));
        try testing.expectEqualSlices(u8, &plain, &flag_only);
        const nan = try shoot(rig, stripScene(&l, std.math.nan(f32)));
        try testing.expectEqualSlices(u8, &plain, &nan);
        try testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().wade);
    }
}

test "VAT flash mixes in linear colour, leaves its neighbour alone and preserves wading" {
    const a = testing.allocator;
    const rig = try Rig.initWith(a, .{ .wading_clip = true });
    defer rig.deinit(a);
    const w = try Wader.init(a, &rig.drawer);
    defer w.deinit(a);

    var l: Lists = .{};
    var crowd = [_]gpu.VatInstance3d{
        .{ .vat = w.vat, .world = Mat4.translation(Vec3.init(-0.7, -1, 0)), .blend_clip = 1, .wade = true },
        .{ .vat = w.vat, .world = Mat4.translation(Vec3.init(0.7, -1, 0)) },
    };
    var scene = stripScene(&l, 0);
    scene.vat_instances = &crowd;
    scene.lighting.output = .linear;
    const unblended = try shoot(rig, scene);
    crowd[0].blend = 0.4;
    const plain = try shoot(rig, scene);
    try testing.expect(!std.mem.eql(u8, &unblended, &plain));

    const flash = [4]f32{ 0.1, 0.9, 0.6, 0.5 };
    crowd[0].flash = flash;
    crowd[1].flash = .{ 0, 1, 1, std.math.nan(f32) };
    const flashed = try shoot(rig, scene);
    var mixed: usize = 0;
    var unchanged: usize = 0;
    for (0..size) |y| for (0..size) |x| {
        const at = (y * size + x) * 4;
        if (x >= size / 2 or isBackground(&plain, x, y)) {
            try testing.expectEqual(plain[at..][0..4].*, flashed[at..][0..4].*);
            if (x >= size / 2 and !isBackground(&plain, x, y)) unchanged += 1;
        } else {
            try testing.expect(y < size / 2);
            for (flash[0..3], 0..) |channel, k| {
                const expected = (@as(f32, @floatFromInt(plain[at + k])) + 255 * channel) * 0.5;
                try testing.expectApproxEqAbs(expected, @as(f32, @floatFromInt(flashed[at + k])), 1.5);
            }
            mixed += 1;
        }
    };
    try testing.expect(mixed > 500 and unchanged > 1000);
}

test "wading units and plain ones share a draw: only the flagged instance is cut" {
    const a = testing.allocator;
    const rig = try Rig.initWith(a, .{ .wading_clip = true });
    defer rig.deinit(a);
    const w = try Wader.init(a, &rig.drawer);
    defer w.deinit(a);
    var list = [_]gpu.Instance3d{
        .{ .mesh = w.skinned, .world = Mat4.translation(Vec3.init(-0.6, -1, 0)), .skin = w.pal, .wade = true },
        .{ .mesh = w.skinned, .world = Mat4.translation(Vec3.init(0.6, -1, 0)), .skin = w.pal },
    };
    var cam = g3.Camera.perspective(0.9, 1.0, 0.1, 100, .metal);
    cam.lookAt(Vec3.init(0, 0, 4), Vec3.zero, Vec3.unit_y);
    const shot = try shoot(rig, .{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 1, 1, 1 } } }, .instances = &list, .clip_height = 0 });
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().wade);
    var left_under: usize = 0;
    var right_under: usize = 0;
    for (size / 2 + 2..size) |y| for (0..size) |x| {
        if (isBackground(&shot, x, y)) continue;
        if (x < size / 2) left_under += 1 else right_under += 1;
    };
    try testing.expectEqual(@as(usize, 0), left_under);
    try testing.expect(right_under > 800);
}

/// The ground a unit's shadow falls on, seen from a corner: the sun travels (0, -1, -1), so the shadow of a point at height h lands h metres behind the unit.
fn shadowRatio(rig: *Rig, l: *const Lists, ground: gpu.Instance3d, clip: ?f32, at_z: f32) !f32 {
    var list: [2]gpu.Instance3d = .{ ground, undefined };
    var n: usize = 1;
    for (l.inst[0..l.n_inst]) |inst| {
        list[n] = inst;
        n += 1;
    }
    const cam = lookCamera(Vec3.init(8, 8, 3), Vec3.init(0, 0, -1));
    const lighting: gpu.Lighting3d = .{ .sun = .{ .direction = .{ 0, -1, -1 }, .intensity = 1 }, .ambient = .{ .flat = .{ 0.05, 0.05, 0.05 } } };
    var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = lighting, .instances = list[0..n], .vat_instances = l.crowd[0..l.n_crowd], .clip_height = clip };
    const open = try shoot(rig, scene);
    scene.shadows = .{ .cascades = 1, .sun_resolution = 1024, .light_resolution = 256, .max_distance = 30 };
    const shadowed = try shoot(rig, scene);
    const s = cam.project(Vec3.init(0, 0, at_z), .{ .width = size, .height = size }).?;
    const px: usize = @intFromFloat(s.x);
    const py: usize = @intFromFloat(s.y);
    const lit = lum(open[(py * size + px) * 4 ..][0..3].*);
    try testing.expect(lit > 100);
    return lum(shadowed[(py * size + px) * 4 ..][0..3].*) / lit;
}

/// The sun cascade's caster count for the lists with the level at `clip`.
fn casterCount(rig: *Rig, l: *const Lists, ground: gpu.Instance3d, clip: ?f32) !u32 {
    var list: [2]gpu.Instance3d = .{ ground, undefined };
    var n: usize = 1;
    for (l.inst[0..l.n_inst]) |inst| {
        list[n] = inst;
        n += 1;
    }
    const lighting: gpu.Lighting3d = .{ .sun = .{ .direction = .{ 0, -1, -1 }, .intensity = 1 }, .ambient = .{ .flat = .{ 0.05, 0.05, 0.05 } } };
    _ = try shoot(rig, .{
        .camera = lookCamera(Vec3.init(8, 8, 3), Vec3.init(0, 0, -1)),
        .clear = .{ .color_depth = grey },
        .lighting = lighting,
        .instances = list[0..n],
        .vat_instances = l.crowd[0..l.n_crowd],
        .shadows = .{ .cascades = 1, .sun_resolution = 256, .light_resolution = 256, .max_distance = 30 },
        .clip_height = clip,
    });
    return rig.drawer.scene3dStats().shadow_casters_cascade[0];
}

test "a wading caster's part under the water casts no shadow, the part above still does" {
    const a = testing.allocator;
    const rig = try Rig.initWith(a, .{ .wading_clip = true });
    defer rig.deinit(a);
    const w = try Wader.init(a, &rig.drawer);
    defer w.deinit(a);
    const ground: gpu.Instance3d = .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, -0.05, 0), .scale = Vec3.init(30, 0.1, 30) }) };
    var l: Lists = .{};
    inline for (.{ .static, .skinned, .vat }) |subject| {
        // The strip stands on the ground (y 0 to 2) with the water at 1 m. Its shadow at 0.5 m behind it is the legs', at 1.5 m the upper half's.
        l.set(rig, w, subject, Mat4.identity, false);
        try testing.expect(try shadowRatio(rig, &l, ground, 1, -0.5) < 0.4);
        try testing.expect(try shadowRatio(rig, &l, ground, 1, -1.5) < 0.4);
        l.set(rig, w, subject, Mat4.identity, true);
        const legs = try shadowRatio(rig, &l, ground, 1, -0.5);
        const upper = try shadowRatio(rig, &l, ground, 1, -1.5);
        try testing.expect(legs > 0.8);
        try testing.expect(upper < 0.4);
        // A unit entirely under the water casts nothing at all (and is not even a caster: the CPU skip, apart from the GPU clip).
        try testing.expect(try shadowRatio(rig, &l, ground, 3, -1.5) > 0.8);
        const dry_casters = try casterCount(rig, &l, ground, null);
        try testing.expect(dry_casters >= 2);
        try testing.expectEqual(dry_casters - 1, try casterCount(rig, &l, ground, 3));
        try testing.expectEqual(dry_casters, try casterCount(rig, &l, ground, 1));
        // The level off: the shadow is back, the flag is not enough.
        try testing.expect(try shadowRatio(rig, &l, ground, null, -0.5) < 0.4);
    }
}

/// A shadowed spot light's picture of a 2 m cube standing on the ground, the water at 1 m: the ground at `x` of the box's right side.
fn spotShadow(rig: *Rig, wade: bool, shadowed: bool, clip: ?f32, x: f32) !f32 {
    var list = [_]gpu.Instance3d{
        .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, -0.05, 0), .scale = Vec3.init(30, 0.1, 30) }) },
        .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 1, 0), .scale = Vec3.init(1, 2, 1) }), .wade = wade },
    };
    // The low light at (-6, 2.5, 0): the box under 1 m shades the ground from x = 0.5 to 4.8 and the box above 1 m from x = 3.2 on, so x = 1.5 is in the lower
    // part's shadow alone (lit once it is clipped) and x = 6 in the upper part's.
    var lights = [_]gpu.Light3d{.{ .kind = .spot, .position = .{ -6, 2.5, 0 }, .direction = .{ 6, -2.5, 0 }, .range = 16, .intensity = 60, .inner_angle = 0.5, .outer_angle = 0.8, .shadow = shadowed }};
    const cam = lookCamera(Vec3.init(3, 8, 7), Vec3.init(3, 0, 0));
    _ = try shoot(rig, .{
        .camera = cam,
        .clear = .{ .color_depth = grey },
        .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 0.02, 0.02, 0.02 } } },
        .instances = &list,
        .lights = &lights,
        .shadows = .{ .sun_resolution = 256, .light_resolution = 512, .spots = 1, .points = 1 },
        .clip_height = clip,
    });
    const p = cam.project(Vec3.init(x, 0, 0), .{ .width = size, .height = size }).?;
    return lum(rig.pixels[(@as(usize, @intFromFloat(p.y)) * size + @as(usize, @intFromFloat(p.x))) * 4 ..][0..3].*);
}

test "the spot atlas clips at the water level: the part under it casts no shadow, with the level at 1 m" {
    const a = testing.allocator;
    const rig = try Rig.initWith(a, .{ .wading_clip = true });
    defer rig.deinit(a);
    const lit = try spotShadow(rig, true, false, 1, 1.5);
    try testing.expect(lit > 15);
    // x = 1.5 is the shadow of the box under 1 m; x = 6 the shadow of what is above it.
    try testing.expect(try spotShadow(rig, false, true, 1, 1.5) < lit * 0.3);
    try testing.expect(try spotShadow(rig, true, true, 1, 1.5) > lit * 0.8);
    const far = try spotShadow(rig, true, false, 1, 6.0);
    try testing.expect(far > 15);
    // The upper part still casts: x = 6 is as dark as under the whole box (the floor is the ambient term), well under the open ground.
    const upper = try spotShadow(rig, true, true, 1, 6.0);
    try testing.expect(upper < far * 0.7);
    try testing.expectApproxEqAbs(try spotShadow(rig, false, true, null, 6.0), upper, 2);
    try testing.expect(try spotShadow(rig, true, true, null, 1.5) < lit * 0.3);
}

test "the AO prepass clips at the water level: a pillar wading at 1 m leaves no contact darkening at its foot" {
    const a = testing.allocator;
    const rig = try Rig.initWith(a, .{ .wading_clip = true });
    defer rig.deinit(a);
    var list = [_]gpu.Instance3d{
        .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, -0.1, 0), .scale = Vec3.init(40, 0.2, 40) }) },
        .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 1, 0), .scale = Vec3.init(1, 2, 1) }), .tint = .{ 0.5, 0.5, 0.5, 1 } },
    };
    const cam = lookCamera(Vec3.init(0, 3, 6), Vec3.init(0, 0.3, 0));
    const contact = Vec3.init(0, 0, 0.58);
    const at = cam.project(contact, .{ .width = size, .height = size }).?;
    var scene: gpu.Scene3d = .{
        .camera = cam,
        .clear = .{ .color_depth = grey },
        .lighting = .{ .sun = null, .ambient = .{ .flat = .{ 0.8, 0.8, 0.8 } } },
        .instances = &list,
        .ao = .{ .radius = 0.6, .intensity = 2, .half_resolution = false },
    };
    const probe = struct {
        fn lumAt(r: *const Rig, x: f32, y: f32) f32 {
            return lum(r.pixels[(@as(usize, @intFromFloat(y)) * size + @as(usize, @intFromFloat(x))) * 4 ..][0..3].*);
        }
    };
    _ = try shoot(rig, scene);
    if (rig.drawer.aoInfo().state == .unsupported) return error.SkipZigTest;
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().ao_scenes);
    // The whole pillar stands on the ground: the foot darkens (the other AO tests' contact).
    const whole = probe.lumAt(rig, at.x, at.y);
    scene.ao = null;
    _ = try shoot(rig, scene);
    const flat = probe.lumAt(rig, at.x, at.y);
    try testing.expect(whole < flat * 0.95);
    // Flagged, with the level at 1 m: the lower metre is gone, from the picture and from the AO depth, so the ground at its foot is as bright as without AO.
    list[1].wade = true;
    scene.clip_height = 1;
    scene.ao = .{ .radius = 0.6, .intensity = 2, .half_resolution = false };
    _ = try shoot(rig, scene);
    try testing.expectEqual(@as(u32, 1), rig.drawer.scene3dStats().wade);
    try testing.expect(probe.lumAt(rig, at.x, at.y) > flat * 0.97);
}

test "a changed water level redraws the on-demand occlusion map, and the same level does not" {
    const a = testing.allocator;
    const rig = try Rig.initWith(a, .{ .wading_clip = true });
    defer rig.deinit(a);
    var list = [_]gpu.Instance3d{
        .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, -0.1, 0), .scale = Vec3.init(40, 0.2, 40) }) },
        .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 3, 0), .scale = Vec3.init(4, 0.2, 4) }), .occluder = true, .wade = true },
    };
    var scene: gpu.Scene3d = .{
        .camera = lookCamera(Vec3.init(0, 4, 9), Vec3.zero),
        .clear = .{ .color_depth = grey },
        .lighting = .{ .sun = .{ .direction = .{ 0.2, -1, -0.3 }, .intensity = 2 }, .ambient = .{ .flat = .{ 0.2, 0.2, 0.2 } } },
        .instances = &list,
        .wet = .{ .occlusion = .{ .refresh = .on_demand } },
    };
    _ = try shoot(rig, scene);
    // A device without what the lit variants need draws no wet scene.
    if (rig.drawer.scene3dStats().wet_scenes == 0) return error.SkipZigTest;
    scene.clip_height = 1;
    _ = try shoot(rig, scene);
    try testing.expect(rig.drawer.scene3dStats().occlusion_draws > 0);
    _ = try shoot(rig, scene);
    try testing.expectEqual(@as(u32, 0), rig.drawer.scene3dStats().occlusion_draws);
}

fn countPipes(p: anytype) usize {
    var n: usize = 0;
    inline for (.{ "mesh", "skin", "vat", "lit", "billboard" }) |name| for (@field(p, name)) |h| {
        n += @intFromBool(h != null);
    };
    return n;
}

/// Every 3D pipeline the renderer holds.
pub fn pipelineCount(rig: *const Rig) usize {
    const state = &rig.drawer.scene;
    var n: usize = 0;
    for (state.pipes) |set| n += countPipes(set.pipes) + countPipes(set.fog) + countPipes(set.ao) + countPipes(set.ao_fog);
    for (state.shadow_pipes) |h| n += @intFromBool(h != null);
    for (state.ao_depth_pipes) |h| n += @intFromBool(h != null);
    return n;
}

test "the wading clip adds no pipeline: the count and the creations match the frame without it, mid-frame and warm" {
    const a = testing.allocator;
    const rig = try Rig.initWith(a, .{ .wading_clip = true });
    defer rig.deinit(a);
    const w = try Wader.init(a, &rig.drawer);
    defer w.deinit(a);
    var crowd: [2]gpu.VatInstance3d = undefined;
    var inst: [3]gpu.Instance3d = undefined;
    const lit: gpu.Lighting3d = .{ .sun = .{ .direction = .{ 0, -1, -1 }, .intensity = 1 }, .ambient = .{ .flat = .{ 0.05, 0.05, 0.05 } } };
    const shadows: gpu.Shadows3d = .{ .cascades = 1, .sun_resolution = 256, .light_resolution = 128, .max_distance = 30 };
    for ([_]bool{ false, true }) |wade| {
        inst = .{
            .{ .mesh = rig.cube, .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, -0.05, 0), .scale = Vec3.init(30, 0.1, 30) }) },
            .{ .mesh = w.skinned, .skin = w.pal, .wade = wade },
            .{ .mesh = w.skinned, .world = Mat4.translation(Vec3.init(1.5, 0, 0)), .wade = wade },
        };
        crowd = .{ .{ .vat = w.vat, .world = Mat4.translation(Vec3.init(-1.5, 0, 0)), .wade = wade }, .{ .vat = w.vat, .world = Mat4.translation(Vec3.init(-3, 0, 0)) } };
        const cam = lookCamera(Vec3.init(0, 4, 6), Vec3.init(0, 1, 0));
        // Warm up with the level null; then the level on and off in the compose window must create nothing and break no rule.
        var scene: gpu.Scene3d = .{ .camera = cam, .clear = .{ .color_depth = grey }, .lighting = lit, .instances = &inst, .vat_instances = &crowd, .shadows = shadows };
        for (0..2) |_| try rig.renderComposed(.{ .layers = &.{.{ .scene3d = scene }} });
        const pipelines = pipelineCount(rig);
        const created = gpu.gpu_counters.pipelines_created;
        const violations = gpu.gpu_counters.violations;
        for ([_]?f32{ 0.5, null, 0.5 }) |level| {
            scene.clip_height = level;
            try rig.renderComposed(.{ .layers = &.{.{ .scene3d = scene }} });
            try testing.expectEqual(pipelines, pipelineCount(rig));
            try testing.expectEqual(created, gpu.gpu_counters.pipelines_created);
            try testing.expectEqual(violations, gpu.gpu_counters.violations);
        }
        try testing.expectEqual(@as(u32, if (wade) 3 else 0), rig.drawer.scene3dStats().wade);
    }
}

/// The VAT strip drawn flagged under a level at 0 and unflagged with no level, on a rig opted in to the wading clip or not. The two rigs never live
/// together (a rig quits SDL).
fn onDevice(a: std.mem.Allocator, opted_in: bool) !struct { flagged: Shot, plain: Shot, wade: u32, ignored: u32 } {
    const rig = try Rig.initWith(a, .{ .wading_clip = opted_in });
    defer rig.deinit(a);
    const w = try Wader.init(a, &rig.drawer);
    defer w.deinit(a);
    var l: Lists = .{};
    l.set(rig, w, .vat, strip_world, true);
    const flagged = try shoot(rig, stripScene(&l, 0));
    const stats = rig.drawer.scene3dStats();
    l.set(rig, w, .vat, strip_world, false);
    return .{ .flagged = flagged, .plain = try shoot(rig, stripScene(&l, null)), .wade = stats.wade, .ignored = stats.wade_ignored };
}

test "a drawer not opted in to the wading clip draws the flagged units whole with the vertex stages of before, and says so" {
    const a = testing.allocator;
    const with = try onDevice(a, true);
    try testing.expectEqual(@as(u32, 1), with.wade);
    try testing.expectEqual(@as(u32, 0), with.ignored);
    try testing.expectEqual(@as(usize, 0), halves(&with.flagged).under);
    const without = try onDevice(a, false);
    try testing.expectEqual(@as(u32, 0), without.wade);
    try testing.expectEqual(@as(u32, 1), without.ignored);
    try testing.expect(halves(&without.flagged).under > 800);
    // The plain stages and the clip stages draw an unflagged frame identically, and the not-opted-in frame is that frame: the clip distance costs no pixel.
    try testing.expectEqualSlices(u8, &with.plain, &without.plain);
    try testing.expectEqualSlices(u8, &without.plain, &without.flagged);
}
