//! Scene runtime demo (docs/scene.md "Drawing a scene"): resss04's four landmarks from `tests/fixtures/scene-project`,
//! baked by `addAssets(.., .scene_components = ..)`, placed on a 2 x 2 grid and drawn through `host.scene.Draw`. The game's
//! part is `gk_scene.instantiate` with a `Spawner` over the fixture's types file: it marks each landmark's boss spawn.
//!
//! The fixture's meshes are one-triangle placeholders, so the resolver here gives each prop a stand-in shape (a cube or a
//! sphere sized for the prop); a game resolves the same ids to its baked meshes. The lights are the scenes' own.
//!
//!   zig build scene-demo -- --shot FILE.png   one frame, 1280 x 720
//!   zig build scene-demo -- --check           row counts, zero allocation per frame and pixel probes (part of `zig build test`)
const std = @import("std");
const host = @import("gk_host");
const gk_assets = @import("gk_assets");
const gk_scene = @import("gk_scene");
const types = @import("scene_types");
const demo_common = @import("demo-common.zig");
const gpu = host.gpu;
const sdl = host.sdl;
const g3 = host.scene3d;
const Vec3 = g3.Vec3;
const Mat4 = g3.Mat4;

const usage = "usage: zig build scene-demo -- --shot FILE.png | --check\n";
const width = 1280;
const height = 720;
const sky: host.ui.draw.Color = .{ .r = 22, .g = 24, .b = 34, .a = 255 };

const main_file = @embedFile("scene_pack");
const main_bytes: [main_file.len]u8 align(gk_assets.alignment) = main_file.*;

/// The four landmarks and where each stands.
const placements = [_]struct { path: []const u8, at: [3]f32 }{
    .{ .path = "landmarks/beacon_gate.scene.zon", .at = .{ -15, 0, -13 } },
    .{ .path = "landmarks/bone_shrine.scene.zon", .at = .{ 15, 0, -13 } },
    .{ .path = "landmarks/ruined_keep.scene.zon", .at = .{ -15, 0, 15 } },
    .{ .path = "landmarks/lavafall.scene.zon", .at = .{ 15, 0, 15 } },
};

const max_objects = 64;
const max_rows = 256;

/// A stand-in shape per prop mesh: a cube edge or a sphere radius in metres, and a colour.
const Stand = struct { path: []const u8, cube: bool, size: f32, color: [4]f32 };
const stands = [_]Stand{
    .{ .path = "props/cw_keep.gltf", .cube = true, .size = 6, .color = .{ 0.42, 0.4, 0.38, 1 } },
    .{ .path = "props/cw_wall.gltf", .cube = true, .size = 3, .color = .{ 0.5, 0.47, 0.42, 1 } },
    .{ .path = "props/cw_tower_ruin.gltf", .cube = true, .size = 3.4, .color = .{ 0.38, 0.36, 0.36, 1 } },
    .{ .path = "props/cw_statue.gltf", .cube = true, .size = 1.6, .color = .{ 0.6, 0.6, 0.56, 1 } },
    .{ .path = "props/cw_lavafall.gltf", .cube = true, .size = 4, .color = .{ 0.9, 0.3, 0.06, 1 } },
    .{ .path = "props/cw_well.gltf", .cube = false, .size = 1.2, .color = .{ 0.35, 0.42, 0.5, 1 } },
    .{ .path = "props/cw_brazier.gltf", .cube = false, .size = 0.45, .color = .{ 0.25, 0.2, 0.18, 1 } },
    .{ .path = "props/cw_basalt.gltf", .cube = false, .size = 1.4, .color = .{ 0.16, 0.15, 0.16, 1 } },
    .{ .path = "props/cw_bones.gltf", .cube = false, .size = 0.6, .color = .{ 0.85, 0.8, 0.68, 1 } },
    .{ .path = "props/cw_vent.gltf", .cube = false, .size = 0.8, .color = .{ 0.3, 0.12, 0.08, 1 } },
    .{ .path = "jungle/vines.gltf", .cube = false, .size = 0.8, .color = .{ 0.2, 0.45, 0.18, 1 } },
};

const Meshes = struct {
    ids: [stands.len]u64,
    meshes: [stands.len]gpu.MeshId,
    marker: gpu.MeshId,
    ground: gpu.MeshId,

    fn init(a: std.mem.Allocator, drawer: *gpu.Drawer) !Meshes {
        var m: Meshes = undefined;
        for (stands, &m.ids, &m.meshes) |s, *id, *slot| {
            id.* = gk_assets.idOfPath(s.path);
            const material: host.shapes.MaterialIn = .{ .base_color = s.color, .metallic = 0, .roughness = 0.85 };
            const bytes = if (s.cube) try host.shapes.cube(a, s.size, material, &.{}) else try host.shapes.sphere(a, s.size, 20, 12, material, &.{});
            defer a.free(bytes);
            slot.* = try drawer.loadMesh(bytes, null);
        }
        const marker = try host.shapes.sphere(a, 0.5, 16, 8, .{ .base_color = .{ 0.9, 0.1, 0.12, 1 }, .metallic = 0 }, &.{});
        defer a.free(marker);
        m.marker = try drawer.loadMesh(marker, null);
        const ground = try host.shapes.plane(a, 80, 1, .{ .base_color = .{ 0.14, 0.13, 0.12, 1 }, .metallic = 0, .roughness = 1 }, &.{});
        defer a.free(ground);
        m.ground = try drawer.loadMesh(ground, null);
        return m;
    }

    fn mesh(ctx: ?*anyopaque, id: u64) ?gpu.MeshId {
        const m: *const Meshes = @ptrCast(@alignCast(ctx.?));
        for (m.ids, m.meshes) |known, mesh_id| if (known == id) return mesh_id;
        return null;
    }
};

/// The game's side: what `instantiate` hands its Spawner. Here only the boss spawn of each landmark, as a marker.
const Spawned = struct {
    transforms: []const Mat4,
    markers: std.ArrayList(Mat4),
    props: u32 = 0,
    fires: u32 = 0,

    pub fn landmark(s: *Spawned, _: gk_scene.Placed, l: types.Landmark) !void {
        const spawn = l.boss_spawn.get() orelse return;
        try s.markers.appendBounded(s.transforms[spawn]);
    }

    pub fn prop(s: *Spawned, _: gk_scene.Placed, p: types.Prop) !void {
        s.props += 1;
        if (p.fire) s.fires += 1;
    }
};

fn rootOf(at: [3]f32) g3.Trs {
    return .{ .translation = Vec3.init(at[0], at[1], at[2]) };
}

const Demo = struct {
    scenes: [placements.len]gk_scene.Scene,
    draws: [placements.len]host.scene.Draw,
    transforms: [placements.len][max_objects]Mat4,
    spawned: Spawned,
    marker_storage: [placements.len]Mat4,
    instance_storage: [max_rows]gpu.Instance3d,
    light_storage: [max_rows]gpu.Light3d,
    out: host.scene.Draw.Out,
    meshes: Meshes,

    fn init(d: *Demo, a: std.mem.Allocator, drawer: *gpu.Drawer) !void {
        d.meshes = try Meshes.init(a, drawer);
        const pack = try gk_assets.Pack.parse(&main_bytes);
        d.spawned = .{ .transforms = &.{}, .markers = .initBuffer(&d.marker_storage) };
        for (placements, &d.scenes, &d.draws, &d.transforms) |p, *scene, *draw, *transforms| {
            const id = gk_assets.idOfPath(p.path);
            scene.* = try gk_scene.Scene.parse(pack.findKind(id, .scene).?.payload);
            try scene.verify();
            std.debug.assert(scene.len() <= max_objects);
            var missing: host.scene.Missing = undefined;
            draw.* = host.scene.Draw.init(a, scene.*, .{ .ctx = &d.meshes, .mesh = Meshes.mesh }, &missing) catch |err| {
                if (err == error.MissingAsset) std.debug.print("scene-demo: no mesh for {s} {x}\n", .{ missing.component, missing.id });
                return err;
            };
            d.spawned.transforms = transforms;
            try gk_scene.instantiate(scene.*, types.components, Spawned, &d.spawned, .{
                .scene_id = id,
                .root = rootOf(p.at),
                .transforms = transforms,
            });
        }
        d.out = .{ .instances = .initBuffer(&d.instance_storage), .lights = .initBuffer(&d.light_storage) };
    }

    fn deinit(d: *Demo) void {
        for (&d.draws) |*draw| draw.deinit();
    }

    /// One frame's rows: the scenes' meshes and lights, the ground and the markers. Allocates nothing.
    fn frame(d: *Demo) !gpu.Scene3d {
        d.out.clear();
        d.out.instances.appendBounded(.{ .mesh = d.meshes.ground }) catch unreachable;
        for (&d.draws, d.scenes, &d.transforms, placements) |*draw, scene, *transforms, p| {
            // The transforms must be the given scene's: after a hot reload `instantiate` (or this) runs again first.
            scene.worldTransforms(rootOf(p.at), transforms);
            try draw.append(scene, transforms, &d.out);
        }
        for (d.spawned.markers.items) |m| try d.out.instances.appendBounded(.{ .mesh = d.meshes.marker, .world = m, .emissive = .{ 0.6, 0.02, 0.02 } });
        var cam = g3.Camera.perspective(std.math.degreesToRadians(40), @as(f32, width) / @as(f32, height), 0.5, 200, .metal);
        cam.lookAt(Vec3.init(0, 50, 66), Vec3.init(0, 0, 6), Vec3.unit_y);
        return .{
            .camera = cam,
            .clear = .{ .color_depth = sky },
            .lighting = .{
                .sun = .{ .direction = .{ -0.35, -0.9, -0.3 }, .color = .{ 0.75, 0.8, 1 }, .intensity = 0.55 },
                .ambient = .{ .hemisphere = .{ .sky = .{ 0.12, 0.14, 0.22 }, .ground = .{ 0.05, 0.04, 0.04 } } },
            },
            .instances = d.out.instances.items,
            .lights = d.out.lights.items,
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const env = demo_common.Env.from(init);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var shot: ?[:0]const u8 = null;
    var check = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--shot") and i + 1 < args.len) {
            i += 1;
            shot = args[i];
        } else if (std.mem.eql(u8, args[i], "--check")) {
            check = true;
        } else {
            std.debug.print("{s}", .{usage});
            std.process.exit(1);
        }
    }
    if (shot == null and !check) {
        std.debug.print("{s}", .{usage});
        std.process.exit(1);
    }

    const a = env.gpa;
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(a, device, .{ .linear = true });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, width, height);
    defer target.deinit();
    const demo = try a.create(Demo);
    defer a.destroy(demo);
    try demo.init(a, &drawer);
    defer demo.deinit();

    if (shot) |path| {
        const layers = [_]gpu.Layer{.{ .scene3d = try demo.frame() }};
        _ = try drawer.render(target, .{ .layers = &layers, .clear = sky });
        try demo_common.ensureParent(env.io, path);
        try target.writePng(a, path);
        std.debug.print("scene-demo: {d} landmarks, {d} meshes, {d} lights, {d} props ({d} on fire), wrote {s}\n", .{
            placements.len, demo.out.instances.items.len - 1 - demo.spawned.markers.items.len, demo.out.lights.items.len, demo.spawned.props, demo.spawned.fires, path,
        });
    }
    if (check) try runCheck(a, &drawer, &target, demo);
}

fn runCheck(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo) !void {
    // Rows: one instance per mesh component, one light per light component, a marker per landmark.
    var meshes: u32 = 0;
    var lights: u32 = 0;
    for (demo.scenes) |scene| {
        meshes += try scene.count(gk_scene.builtin, .mesh);
        lights += try scene.count(gk_scene.builtin, .light);
    }
    const scene3d = try demo.frame();
    try expect(demo.spawned.markers.items.len == placements.len, "a boss spawn marker per landmark");
    try expect(scene3d.instances.len == 1 + meshes + placements.len, "an instance per mesh component");
    try expect(scene3d.lights.len == lights and lights != 0, "a light per light component");
    try expect(demo.spawned.props == 46, "46 props across the four landmarks");

    // The rows of a frame allocate nothing once the draws resolved their assets.
    var counting = std.testing.FailingAllocator.init(a, .{});
    for (&demo.draws) |*draw| draw.gpa = counting.allocator();
    defer for (&demo.draws) |*draw| {
        draw.gpa = a;
    };
    for (0..3) |_| _ = try demo.frame();
    try expect(counting.allocations == 0, "no allocation per frame");

    // Pixels: the sky in the top corner, something lit at the middle of each landmark.
    const layers = [_]gpu.Layer{.{ .scene3d = scene3d }};
    _ = try drawer.render(target.*, .{ .layers = &layers, .clear = sky });
    try drawer.wait();
    const pixels = try a.alloc(u8, width * height * 4);
    defer a.free(pixels);
    try target.readRgba(pixels);
    const corner = pixels[0..3];
    try expect(corner[0] == sky.r and corner[1] == sky.g and corner[2] == sky.b, "the sky in the top left corner");
    var lit: usize = 0;
    for (0..height) |y| for (0..width) |x| {
        const p = pixels[(y * width + x) * 4 ..][0..3];
        if (@as(u32, p[0]) + p[1] + p[2] > 3 * 90) lit += 1;
    };
    try expect(lit > width * height / 200, "lit props on screen");
    std.debug.print("scene-demo --check: {d} instances, {d} lights, {d} bright pixels: ok\n", .{ scene3d.instances.len, scene3d.lights.len, lit });
}

fn expect(ok: bool, what: []const u8) !void {
    if (ok) return;
    std.debug.print("scene-demo --check failed: {s}\n", .{what});
    return error.CheckFailed;
}
