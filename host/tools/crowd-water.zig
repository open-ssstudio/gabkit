//! The --water demo's hand-drawn pool map and a small isolated GPU fixture for the water hook.
const std = @import("std");
const host = @import("gk_host");
const env3d = @import("gk_env3d");
const gpu = host.gpu;
const sdl = host.sdl;
const g3 = host.scene3d;
const Vec3 = g3.Vec3;
const Mat4 = g3.Mat4;

const map_side = env3d.water_map_side;
pub const rect: [4]f32 = .{ -10, -8, 10, 8 };
pub const level: f32 = 0.10;
/// The two fire markers sit just inside the main pool's irregular bank, where their reflected rays land in the water.
const braziers: [2][3]f32 = .{ .{ -5.8, 2.8, -1.0 }, .{ 5.8, 2.8, -1.0 } };

const pool_outline = [_][2]f32{
    .{ -6.0, -2.1 },  .{ -5.3, -3.65 }, .{ -3.4, -4.15 }, .{ -1.5, -3.55 },
    .{ 0.5, -4.05 },  .{ 2.3, -3.55 },  .{ 4.3, -3.4 },   .{ 5.9, -2.55 },
    .{ 6.35, -1.2 },  .{ 5.9, 0.05 },   .{ 6.2, 1.8 },    .{ 5.2, 3.35 },
    .{ 3.35, 4.0 },   .{ 1.4, 3.55 },   .{ -0.4, 4.25 },  .{ -2.4, 3.75 },
    .{ -4.25, 3.15 }, .{ -5.7, 2.55 },  .{ -6.15, 1.0 },  .{ -5.55, -0.1 },
};

/// Writes the 256 x 256 R8 pool mask. The main pool is a deliberately uneven hand-authored marsh outline; an oval puddle sits
/// to its north-east. The map uses `rect` in world x/z and is independent of the demo's frame allocator.
pub fn mask(out: []u8) void {
    @memset(out, 0);
    const count = @min(out.len, map_side * map_side);
    const dx = (rect[2] - rect[0]) / @as(f32, @floatFromInt(map_side));
    const dz = (rect[3] - rect[1]) / @as(f32, @floatFromInt(map_side));
    for (0..count) |index| {
        const ix = index % map_side;
        const iz = index / map_side;
        const x = rect[0] + (@as(f32, @floatFromInt(ix)) + 0.5) * dx;
        const z = rect[1] + (@as(f32, @floatFromInt(iz)) + 0.5) * dz;
        const puddle_x = (x - 7.45) / 1.25;
        const puddle_z = (z - 5.35) / 0.82;
        if (insideOutline(x, z) or puddle_x * puddle_x + puddle_z * puddle_z <= 1) out[index] = 255;
    }
}

fn insideOutline(x: f32, z: f32) bool {
    var inside = false;
    var previous = pool_outline.len - 1;
    for (pool_outline, 0..) |point, i| {
        const other = pool_outline[previous];
        if ((point[1] > z) != (other[1] > z)) {
            const cross_x = (other[0] - point[0]) * (z - point[1]) / (other[1] - point[1]) + point[0];
            if (x < cross_x) inside = !inside;
        }
        previous = i;
    }
    return inside;
}

const CheckFixture = struct {
    camera: g3.Camera,
    settings: env3d.Water3d = .{},
    field: ?*env3d.Field3d = null,
    ground_fog_water: bool = false,
    core_fog: ?gpu.Fog3d = null,
    core_fog_probe: bool = false,
    billboards: [1]gpu.Billboard3d = undefined,
    show_billboard: bool = false,
    /// The wading probe: the scene names the water level as its clip height, and the unit can be hidden for a reference frame.
    wade_clip: bool = false,
    show_unit: bool = true,
    bright: bool = false,
    fog: *env3d.GroundFogEffect,
    fog_settings: env3d.GroundFog3d = .{
        .radius = 40,
        .fog_height = 1.1,
        .density = 14,
        .lighting = 0.30,
        .color = .{ 0.05, 0.07, 0.11 },
        .coverage_cutoff = 0.03,
        .coverage_softness = 0.22,
        .shadows = false,
    },
    instances: [5]gpu.Instance3d,
    units: [1]gpu.VatInstance3d,
    scene_effects: [2]gpu.SceneEffect3d = undefined,
    post_effects: [1]gpu.PostEffect = undefined,
    scene: gpu.Scene3d = undefined,
    layers: [5]gpu.Layer = undefined,

    fn frame(
        f: *CheckFixture,
        water: *env3d.WaterEffect,
        reflection: f32,
        fog_cover: f32,
        surface_on: bool,
        reflection_on: bool,
        dof_on: bool,
    ) gpu.Frame {
        f.fog_settings.field = if (f.field) |field| .{ .texture = field.texture(), .rect = field.rect() } else null;
        f.settings = .{
            .reflection = reflection,
            .ground_fog = if (f.ground_fog_water) f.fog_settings else null,
            .fog_cover = if (f.ground_fog_water) null else fog_cover,
            .ambient = .{ 0.20, 0.24, 0.32 },
            .surface_color = if (f.core_fog_probe) .{ 0.10, 0.10, 0.10 } else .{ 0.002, 0.003, 0.005 },
            .shore_width = 0.42,
            .foam_gain = if (dof_on) 0.08 else 0,
            .ripple_strength = 0.9,
        };
        f.scene_effects[0] = water.surface(&f.settings);
        f.scene_effects[1] = f.fog.effect(&f.fog_settings);
        f.post_effects[0] = water.reflect(&f.settings);
        f.scene = .{
            .camera = f.camera,
            .clear = .{ .color_depth = .{ .r = 12, .g = 17, .b = 28, .a = 255 } },
            .lighting = .{ .sun = null, .ambient = .{ .flat = if (f.bright) .{ 1, 1, 1 } else .{ 0.018, 0.02, 0.026 } } },
            .instances = &f.instances,
            .vat_instances = if (f.show_unit) &f.units else &.{},
            .clip_height = if (f.wade_clip) level else null,
            .billboards = if (f.show_billboard) &f.billboards else &.{},
            .effects = if (surface_on) f.scene_effects[0..if (fog_cover > 0 or f.ground_fog_water) @as(usize, 2) else 1] else &.{},
            .fog = f.core_fog,
            .dof = if (dof_on) .{
                .focus = .{ .band = .{ .center = 0.5, .half_width = 0.19, .falloff = 0.25 } },
                .max_radius = 3,
                .quality = .low,
            } else null,
        };
        var n: usize = 0;
        if (f.field) |field| {
            f.layers[n] = field.layer();
            n += 1;
        }
        f.layers[n] = water.layer();
        n += 1;
        f.layers[n] = .post_world;
        n += 1;
        f.layers[n] = .{ .scene3d = f.scene };
        n += 1;
        f.layers[n] = .{ .post = .{ .effects = if (reflection_on) &f.post_effects else &.{} } };
        n += 1;
        return .{ .layers = f.layers[0..n] };
    }
};

/// An isolated orthographic scene: emissive bank braziers, a dark upright silhouette, and the module's water surface and mirror.
/// All mirror checks use paired frames with identical scene geometry and differ only in reflection/fog/wake settings.
pub fn check(a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, soldier: gpu.VatId, idle: u32) !void {
    // The HDR world preserves the fire's radiance until the water samples it. Bloom is explicitly off so it cannot blur light
    // beyond the water mask, while the scene's DOF remains enabled for the shoreline comparison.
    try drawer.enablePost(.{
        .quality = .medium,
        .hdr = true,
        .bloom_mips = 0,
        .effects = .{ .bloom = false, .grade = false, .vignette = false, .flash = false, .grain = false, .posterize = false, .tonemap = true },
    });

    var water = try env3d.WaterEffect.init(a);
    defer water.deinit();
    var fog = env3d.GroundFogEffect.init(a);
    defer fog.deinit();
    defer drawer.wait() catch {};
    var water_map: [map_side * map_side]u8 = undefined;
    mask(&water_map);
    try water.setMap(rect, level, &water_map);
    try water.prepare(drawer, .{ .drawable = .{ target.width, target.height } });
    try water.listenFormats();
    const viewport = drawer.worldPixels(target.width, target.height);
    try drawer.prepareDof(.{ .viewport = viewport });
    try fog.prepare(drawer, .{ .viewport = viewport, .shadows = false });

    const ground_bytes = try host.shapes.plane(a, 24, 1, .{ .base_color = .{ 0.035, 0.041, 0.052, 1 }, .metallic = 0, .roughness = 1 }, &.{});
    defer a.free(ground_bytes);
    const post_bytes = try host.shapes.cube(a, 1, .{ .base_color = .{ 0.012, 0.014, 0.018, 1 }, .metallic = 0, .roughness = 1 }, &.{});
    defer a.free(post_bytes);
    const flame_bytes = try host.shapes.sphere(a, 0.34, 12, 8, .{ .base_color = .{ 0, 0, 0, 1 }, .emissive = .{ 18, 5.5, 1.0 }, .metallic = 0, .roughness = 1 }, &.{});
    defer a.free(flame_bytes);
    const ground = try drawer.loadMesh(ground_bytes, null);
    defer drawer.unloadMesh(ground);
    const post = try drawer.loadMesh(post_bytes, null);
    defer drawer.unloadMesh(post);
    const flame = try drawer.loadMesh(flame_bytes, null);
    defer drawer.unloadMesh(flame);
    const billboard_texture = try drawer.loadRgba(&.{ 255, 0, 255, 255 }, 1, 1, 4);
    defer drawer.releaseTexture(billboard_texture);
    defer drawer.wait() catch {};

    const width: f32 = @floatFromInt(target.width);
    const height: f32 = @floatFromInt(target.height);
    var camera = g3.Camera.ortho(20, width / height, 0.1, 80, .metal);
    camera.lookAt(Vec3.init(0, 22, 18), Vec3.zero, Vec3.unit_y);
    const instances: [5]gpu.Instance3d = .{
        .{ .mesh = ground, .world = Mat4.translation(Vec3.init(0, -0.015, 0)) },
        .{ .mesh = post, .world = Mat4.fromTrs(.{ .translation = Vec3.init(braziers[0][0], 1.18, braziers[0][2]), .scale = Vec3.init(0.46, 2.36, 0.46) }) },
        .{ .mesh = post, .world = Mat4.fromTrs(.{ .translation = Vec3.init(braziers[1][0], 1.18, braziers[1][2]), .scale = Vec3.init(0.46, 2.36, 0.46) }) },
        .{ .mesh = flame, .world = Mat4.translation(Vec3.init(braziers[0][0], braziers[0][1], braziers[0][2])) },
        .{ .mesh = flame, .world = Mat4.translation(Vec3.init(braziers[1][0], braziers[1][1], braziers[1][2])) },
    };
    var fixture: CheckFixture = .{
        .camera = camera,
        .instances = instances,
        .fog = &fog,
        .units = .{.{
            .vat = soldier,
            .clip = idle,
            .time = 0.23,
            .tint = .{ 0.12, 0.14, 0.18, 1 },
            .world = Mat4.fromTrs(.{ .translation = Vec3.init(0, 0, -0.45), .scale = Vec3.splat(1.35) }),
        }},
    };
    const billboard_position = Vec3.init(2.1, 1.4, -0.45);
    fixture.billboards[0] = .{
        .texture = billboard_texture,
        .src = .{ .x = 0, .y = 0, .w = 1, .h = 1 },
        .position = .{ billboard_position.x, billboard_position.y, billboard_position.z },
        .size = .{ 1.1, 1.1 },
        .pivot = .{ 0.5, 0.5 },
        .blend = true,
    };

    for (braziers) |lamp| {
        const point = mirrorWaterPoint(camera, lamp, target.width, target.height) orelse return error.InvalidMirrorProbe;
        try expect(mapWater(&water_map, point.x, point.z), "each brazier's mirror ray lands inside the pool");
    }
    const silhouette_point = mirrorWaterPoint(camera, .{ 0, 1.48, -0.45 }, target.width, target.height) orelse return error.InvalidMirrorProbe;
    try expect(mapWater(&water_map, silhouette_point.x, silhouette_point.z), "the silhouette mirror ray lands inside the pool");

    const pixels_len = try std.math.mul(usize, try std.math.mul(usize, @intCast(target.width), @intCast(target.height)), 4);
    const full = try a.alloc(u8, pixels_len);
    defer a.free(full);
    const no_reflection = try a.alloc(u8, pixels_len);
    defer a.free(no_reflection);
    const fogged = try a.alloc(u8, pixels_len);
    defer a.free(fogged);
    const fogged_off = try a.alloc(u8, pixels_len);
    defer a.free(fogged_off);
    const core_fog_water = try a.alloc(u8, pixels_len);
    defer a.free(core_fog_water);
    const core_fog_ground = try a.alloc(u8, pixels_len);
    defer a.free(core_fog_ground);
    const clear_water = try a.alloc(u8, pixels_len);
    defer a.free(clear_water);
    const clear_ground = try a.alloc(u8, pixels_len);
    defer a.free(clear_ground);
    const dry = try a.alloc(u8, pixels_len);
    defer a.free(dry);
    const wake = try a.alloc(u8, pixels_len);
    defer a.free(wake);
    const repeat = try a.alloc(u8, pixels_len);
    defer a.free(repeat);
    const dof_off = try a.alloc(u8, pixels_len);
    defer a.free(dof_off);
    const no_dof_off = try a.alloc(u8, pixels_len);
    defer a.free(no_dof_off);
    const field_reflection = try a.alloc(u8, pixels_len);
    defer a.free(field_reflection);
    const field_reflection_off = try a.alloc(u8, pixels_len);
    defer a.free(field_reflection_off);
    const billboard_water = try a.alloc(u8, pixels_len);
    defer a.free(billboard_water);
    const billboard_control = try a.alloc(u8, pixels_len);
    defer a.free(billboard_control);

    // The very first composed water frame uploads the copied map and consumes all pre-warmed formats.
    water.begin(0, 0);
    try shoot(drawer, target, &fixture, &water, full, 0.8, 0, true, true, true);
    try shoot(drawer, target, &fixture, &water, no_reflection, 0, 0, true, false, true);
    const lamp_luma = [2]i32{
        mirrorLuma(full, target.width, target.height, camera, braziers[0], 3),
        mirrorLuma(full, target.width, target.height, camera, braziers[1], 3),
    };
    const lamp_off = [2]i32{
        mirrorLuma(no_reflection, target.width, target.height, camera, braziers[0], 3),
        mirrorLuma(no_reflection, target.width, target.height, camera, braziers[1], 3),
    };
    for (0..2) |i| try expect(lamp_luma[i] >= lamp_off[i] * 3 + 8, "each brazier mirror is at least three times brighter than reflection off");

    const silhouette = mirrorLuma(full, target.width, target.height, camera, .{ 0, 1.48, -0.45 }, 3);
    const open_water = mirrorLuma(full, target.width, target.height, camera, .{ 2.1, 1.48, -0.45 }, 3);
    try expect(silhouette + 5 < open_water, "the water mirrors a dark silhouette against brighter open water");

    // Draw the thick slab in both samples. Use a controlled rest cover so the test exercises partial attenuation
    // without depending on the interaction field's carve history.
    try shoot(drawer, target, &fixture, &water, fogged, 0.8, 0.995, true, true, true);
    try shoot(drawer, target, &fixture, &water, fogged_off, 0, 0.995, true, false, true);
    const fog_lift = meanLampLift(fogged, fogged_off, target.width, target.height, camera);
    const clear_lift = meanLampLift(full, no_reflection, target.width, target.height, camera);
    if (!(clear_lift > 8 and fog_lift * 10 < clear_lift)) {
        std.debug.print("water fog probe lift {d} vs {d} clear\n", .{ fog_lift, clear_lift });
        return error.WaterFogCheck;
    }

    // The core volumetric fog belongs to the scene; both the water in-pass surface and the adjacent
    // dry ground must receive the same volume at the same view ray. Pick an edge pixel where those
    // two horizontal intersections fall on opposite sides of the actual water mask.
    fixture.core_fog = .{
        .density = 0.35,
        .height = 0,
        .height_falloff = 0,
        .albedo = .{ 0.65, 0.72, 0.88 },
        .ambient = 12,
        .sun_scale = 0,
        .lights_scale = 0,
        .max_distance = 80,
        .quality = .low,
        .history_weight = 0,
    };
    fixture.core_fog_probe = true;
    try shoot(drawer, target, &fixture, &water, core_fog_water, 0, 0, true, false, false);
    try shoot(drawer, target, &fixture, &water, core_fog_ground, 0, 0, false, false, false);
    fixture.core_fog = null;
    try shoot(drawer, target, &fixture, &water, clear_water, 0, 0, true, false, false);
    try shoot(drawer, target, &fixture, &water, clear_ground, 0, 0, false, false, false);
    fixture.core_fog_probe = false;
    const fog_probe = fogProbePixels(camera, target.width, target.height, &water_map, clear_water, clear_ground) orelse return error.InvalidFogProbe;
    const fog_edge = fog_probe.water;
    const core_water_luma = pixelLuma(core_fog_water, target.width, fog_edge);
    const core_ground_luma = pixelLuma(core_fog_ground, target.width, fog_edge);
    const clear_water_luma = pixelLuma(clear_water, target.width, fog_edge);
    const clear_ground_luma = pixelLuma(clear_ground, target.width, fog_edge);
    try expect(
        core_water_luma > clear_water_luma + 8 and core_ground_luma > clear_ground_luma + 8,
        "core volumetric fog visibly reaches both the water and adjacent ground",
    );
    try expect(clear_water_luma < 115 and @abs(clear_water_luma - clear_ground_luma) >= 8, "the clear-water fixture control is distinct from its adjacent dry ground");
    try expect(@abs(clear_water_luma - core_ground_luma) > 12, "the clear-water control would fail the fogged-ground parity check if surface fog were skipped");
    try expect(@abs(core_water_luma - core_ground_luma) <= 12, "core volumetric fog leaves no dark hole at the water edge");
    const neighbor_water_luma = pixelLuma(core_fog_water, target.width, fog_probe.water);
    const neighbor_ground_luma = pixelLuma(core_fog_water, target.width, fog_probe.land);
    const clear_neighbor_water = pixelLuma(clear_water, target.width, fog_probe.water);
    const clear_neighbor_ground = pixelLuma(clear_water, target.width, fog_probe.land);
    try expect(neighbor_water_luma > clear_neighbor_water + 8 and neighbor_ground_luma > clear_neighbor_ground + 8, "core fog reaches adjacent water and dry-ground pixels");
    try expect(@abs(neighbor_water_luma - neighbor_ground_luma) <= 16, "adjacent fogged water and ground pixels have no dark step");

    // The water effects must not touch pixels away from water and its shore band, even though the scene runs DOF. No bloom is
    // enabled in the post config above. The external simulation layer is present in both frames and is invisible by itself.
    try shoot(drawer, target, &fixture, &water, dry, 0, 0, false, false, true);
    const map_cell = @max((rect[2] - rect[0]) / @as(f32, @floatFromInt(map_side)), (rect[3] - rect[1]) / @as(f32, @floatFromInt(map_side)));
    const world_px = drawer.worldPixels(target.width, target.height);
    const screen_pitch_on_water = planePixelPitch(camera, target.width, target.height, level) orelse return error.InvalidDofProbe;
    const dof_pixels_at_target = 3 * @as(f32, @floatFromInt(target.height)) / @as(f32, @floatFromInt(world_px[1]));
    const dof_radius_world = dof_pixels_at_target * screen_pitch_on_water;
    const changed_outside = changedOutsideWater(full, dry, target.width, target.height, camera, &water_map, map_cell + dof_radius_world);
    try expect(changed_outside == 0, "water causes zero changed pixels outside its shore band under DOF and no bloom");

    // A dedicated no-DOF pair covers the revised hook contract: Water3d's Needs.depth keeps the scene depth on its own.
    try shoot(drawer, target, &fixture, &water, dof_off, 0.8, 0, true, true, false);
    try shoot(drawer, target, &fixture, &water, no_dof_off, 0, 0, true, false, false);
    const no_dof_lift = meanLampLift(dof_off, no_dof_off, target.width, target.height, camera);
    try expect(no_dof_lift > 8, "water reflection works with DOF disabled");

    // Feed Water3d and the real GroundFogEffect the same GPU Field3d texture. The carved disc is
    // centred on the left brazier's mirror hit; its reflection must survive there while the equally
    // bright right brazier stays hidden by the uncarved slab.
    var field = try env3d.Field3d.init(a, drawer, .{
        .size = 32,
        .resolution = 128,
        .params = .{ .refill = 0, .carve_rate = 200, .wave_speed = 0 },
    });
    defer field.deinit();
    defer drawer.wait() catch {};
    fixture.field = &field;
    fixture.ground_fog_water = true;
    const hole_center = mirrorWaterPoint(camera, braziers[0], target.width, target.height) orelse return error.InvalidMirrorProbe;
    field.begin(.{ 0, 0 }, 1.0 / 60.0);
    field.disc(.{ .center = .{ hole_center.x, hole_center.z }, .radius = 2.0, .strength = 1, .softness = 0.15 });
    try shoot(drawer, target, &fixture, &water, field_reflection_off, 0, 0, true, false, false);
    try shoot(drawer, target, &fixture, &water, field_reflection, 0.8, 0, true, true, false);
    fixture.field = null;
    fixture.ground_fog_water = false;
    const carved_lift = mirrorLuma(field_reflection, target.width, target.height, camera, braziers[0], 3) -
        mirrorLuma(field_reflection_off, target.width, target.height, camera, braziers[0], 3);
    const uncarved_lift = mirrorLuma(field_reflection, target.width, target.height, camera, braziers[1], 3) -
        mirrorLuma(field_reflection_off, target.width, target.height, camera, braziers[1], 3);
    try expect(carved_lift > 8 and carved_lift > uncarved_lift * 3 + 8, "the real ground-fog field reveals reflection only in its carved hole");

    // The water plane writes depth in the opaque-phase hook, then the blended billboard above it
    // must remain visible. Compare its center pixel to the same billboard with the water effect off;
    // the latter also verifies that the probe is sampling the sprite over the pool.
    fixture.field = null;
    fixture.ground_fog_water = false;
    fixture.show_billboard = true;
    const billboard_center = camera.project(billboard_position, .{
        .width = @floatFromInt(target.width),
        .height = @floatFromInt(target.height),
    }) orelse return error.InvalidBillboardProbe;
    const billboard_ray = camera.unproject(billboard_center.x, billboard_center.y, .{
        .width = @floatFromInt(target.width),
        .height = @floatFromInt(target.height),
    }) orelse return error.InvalidBillboardProbe;
    if (@abs(billboard_ray.dir.y) < 1e-6) return error.InvalidBillboardProbe;
    const billboard_water_t = (level - billboard_ray.origin.y) / billboard_ray.dir.y;
    if (billboard_water_t < 0) return error.InvalidBillboardProbe;
    const billboard_under = billboard_ray.at(billboard_water_t);
    try expect(mapWater(&water_map, billboard_under.x, billboard_under.z), "the blended billboard probe lies above the pool");
    try shoot(drawer, target, &fixture, &water, billboard_water, 0, 0, true, false, false);
    try shoot(drawer, target, &fixture, &water, billboard_control, 0, 0, false, false, false);
    fixture.show_billboard = false;
    try shoot(drawer, target, &fixture, &water, full, 0, 0, true, false, false);
    try shoot(drawer, target, &fixture, &water, dry, 0, 0, false, false, false);
    const billboard_water_rgb = windowMean(billboard_water, target.width, target.height, billboard_center.x, billboard_center.y, 1);
    const billboard_control_rgb = windowMean(billboard_control, target.width, target.height, billboard_center.x, billboard_center.y, 1);
    const billboard_empty_rgb = windowMean(full, target.width, target.height, billboard_center.x, billboard_center.y, 1);
    const water_off_rgb = windowMean(dry, target.width, target.height, billboard_center.x, billboard_center.y, 1);
    const billboard_delta = maxRgbDelta(billboard_water_rgb, billboard_control_rgb);
    const water_surface_delta = maxRgbDelta(billboard_empty_rgb, water_off_rgb);
    std.debug.print("water blended billboard probe at {d},{d}: RGB {d}/{d}/{d} water+billboard, {d}/{d}/{d} billboard-only, {d}/{d}/{d} water-only, {d}/{d}/{d} water-off; deltas billboard {d}, surface {d}\n", .{
        @as(i32, @intFromFloat(billboard_center.x)),
        @as(i32, @intFromFloat(billboard_center.y)),
        billboard_water_rgb[0],
        billboard_water_rgb[1],
        billboard_water_rgb[2],
        billboard_control_rgb[0],
        billboard_control_rgb[1],
        billboard_control_rgb[2],
        billboard_empty_rgb[0],
        billboard_empty_rgb[1],
        billboard_empty_rgb[2],
        water_off_rgb[0],
        water_off_rgb[1],
        water_off_rgb[2],
        billboard_delta,
        water_surface_delta,
    });
    try expect(
        billboard_control_rgb[0] > 160 and billboard_control_rgb[2] > 160 and billboard_control_rgb[1] < 80,
        "the water-off control sees the bright magenta billboard",
    );
    try expect(billboard_delta <= 12, "the opaque water surface leaves a blended billboard above the pool visible");
    try expect(maxRgbDelta(billboard_water_rgb, billboard_empty_rgb) > 80, "the blended billboard adds a visible color over the water surface");
    try expect(water_surface_delta > 8, "the mapped water surface changes its pixel against the water-off control");

    // Wading clip (G3-1d): the unit stands in the pool with `wade` set and the scene names the water level. A close, low orthographic
    // camera (bright ambient, bright unit) frames its feet. With the surface off, the flagged unit has nothing below the level and the
    // unflagged control shows its legs there; with the surface on, the flagged unit's band is the plain water of the no-unit frame.
    {
        const saved_camera = fixture.camera;
        const saved_tint = fixture.units[0].tint;
        const unit_xz = [2]f32{ 0, -0.45 };
        var probe_camera = g3.Camera.ortho(1.6, width / height, 0.1, 80, .metal);
        const probe_focus = Vec3.init(unit_xz[0], 0.25, unit_xz[1]);
        probe_camera.lookAt(Vec3.init(probe_focus.x, probe_focus.y + 7, probe_focus.z + 20), probe_focus, Vec3.unit_y);
        fixture.camera = probe_camera;
        fixture.bright = true;
        fixture.wade_clip = true;
        fixture.units[0].tint = .{ 0.9, 0.25, 0.1, 1 };
        const ref_dry = try a.alloc(u8, pixels_len);
        defer a.free(ref_dry);
        const ref_wet = try a.alloc(u8, pixels_len);
        defer a.free(ref_wet);
        const wade_dry = try a.alloc(u8, pixels_len);
        defer a.free(wade_dry);
        const control_dry = try a.alloc(u8, pixels_len);
        defer a.free(control_dry);
        const wade_wet = try a.alloc(u8, pixels_len);
        defer a.free(wade_wet);
        const control_wet = try a.alloc(u8, pixels_len);
        defer a.free(control_wet);

        fixture.show_unit = false;
        try shoot(drawer, target, &fixture, &water, ref_dry, 0, 0, false, false, false);
        try shoot(drawer, target, &fixture, &water, ref_wet, 0, 0, true, false, false);
        fixture.show_unit = true;
        fixture.units[0].wade = true;
        try shoot(drawer, target, &fixture, &water, wade_dry, 0, 0, false, false, false);
        try shoot(drawer, target, &fixture, &water, wade_wet, 0, 0, true, false, false);
        const wade_stats = drawer.scene3dStats();
        fixture.units[0].wade = false;
        try shoot(drawer, target, &fixture, &water, control_dry, 0, 0, false, false, false);
        try shoot(drawer, target, &fixture, &water, control_wet, 0, 0, true, false, false);
        const control_stats = drawer.scene3dStats();
        fixture.units[0].tint = saved_tint;
        fixture.camera = saved_camera;
        fixture.bright = false;
        fixture.wade_clip = false;

        try expect(wade_stats.wade > 0 and wade_stats.wade_ignored == 0, "the wading unit is clipped, not ignored (Stats.wade > 0, wade_ignored == 0)");
        try expect(control_stats.wade == 0 and control_stats.wade_ignored == 0, "the unflagged control is not counted as wading");
        // Below the level (0.01 to 0.04 m: far enough under it that no ray through them reaches a leg surface above the water) and above it (0.15 to 0.45 m), across the unit's legs.
        const below = bandChanged(wade_dry, ref_dry, target.width, target.height, probe_camera, unit_xz, .{ 0.01, 0.04 });
        const control_below = bandChanged(control_dry, ref_dry, target.width, target.height, probe_camera, unit_xz, .{ 0.01, 0.04 });
        const above = bandChanged(wade_dry, ref_dry, target.width, target.height, probe_camera, unit_xz, .{ 0.15, 0.45 });
        const wet_below = bandChanged(wade_wet, ref_wet, target.width, target.height, probe_camera, unit_xz, .{ 0.01, 0.04 });
        const wet_control_below = bandChanged(control_wet, ref_wet, target.width, target.height, probe_camera, unit_xz, .{ 0.01, 0.04 });
        const wet_above = bandChanged(wade_wet, ref_wet, target.width, target.height, probe_camera, unit_xz, .{ 0.15, 0.45 });
        std.debug.print("water wade probe: changed band samples vs no-unit frame (of {d}) surface off: below level wade {d} control {d}, above {d}; surface on: below wade {d} control {d}, above {d}; Stats.wade {d}, wade_ignored {d}\n", .{
            band_samples, below, control_below, above, wet_below, wet_control_below, wet_above, wade_stats.wade, wade_stats.wade_ignored,
        });
        try expect(control_below >= band_samples / 4, "the unflagged control shows the unit's legs below the waterline (probe is sensitive)");
        try expect(below == 0, "the wading unit's lower body is cut below the water level");
        try expect(above >= band_samples / 4, "the wading unit's upper body is still drawn above the level");
        try expect(wet_below == 0, "a pixel below the waterline on the wading unit shows water, not the unit's leg");
        try expect(wet_above >= band_samples / 4, "the wading unit still stands above the water surface");
    }

    // Foam is off in this pair. The walking hero's wake changes the mirror, then the frozen field repeats it byte-for-byte.
    water.begin(1.0 / 60.0, 0);
    water.wake(.{ -0.8, -0.45 }, .{ 0.8, -0.45 }, 0.7, 1);
    try shoot(drawer, target, &fixture, &water, wake, 0.8, 0, true, true, false);
    try expect(pixelHash(wake) != pixelHash(dof_off), "a hero wake changes the water reflection");
    try shoot(drawer, target, &fixture, &water, repeat, 0.8, 0, true, true, false);
    try expect(std.mem.eql(u8, wake, repeat), "the same frozen ripple state renders byte-identically");

    // Exercise reset and source retention over zero-step frames, then 3,000 source-free updates on a 16 x 16 target. Only the
    // external water layer runs in these frames, so the final readback measures the ripple state directly.
    const tiny = try gpu.Offscreen.init(drawer.device, 16, 16);
    defer tiny.deinit();
    defer drawer.wait() catch {};
    water.reset();
    const only_water = [_]gpu.Layer{water.layer()};
    const steps_before = water.stats().ripple_steps;
    water.begin(0, 0);
    _ = try drawer.render(tiny, .{ .layers = &only_water });
    water.begin(1.0 / 60.0, 0);
    _ = try drawer.render(tiny, .{ .layers = &only_water });
    const after_reset = water.stats().ripple_steps;
    water.begin(1.0 / 60.0 + 1.0 / 144.0, 0);
    water.impact(.{ 0, 0 }, 0.85, 0.65);
    _ = try drawer.render(tiny, .{ .layers = &only_water });
    try expect(water.stats().ripple_steps == after_reset, "a zero-step frame does not advance ripples");
    water.begin(2.0 / 60.0, 0);
    _ = try drawer.render(tiny, .{ .layers = &only_water });
    const seeded = try readRippleStability(a, drawer, &water);
    try expect(seeded.max_abs > 0.001, "a source queued on a zero-step frame survives until the next ripple step");
    const after_source = water.stats().ripple_steps;
    for (3..3003) |step| {
        water.begin(@as(f32, @floatFromInt(step)) / 60.0, 0);
        _ = try drawer.render(tiny, .{ .layers = &only_water });
    }
    try drawer.wait();
    const ripple_steps = water.stats().ripple_steps - steps_before;
    const stable_steps = water.stats().ripple_steps - after_source;
    const stability = try readRippleStability(a, drawer, &water);
    try expect(ripple_steps >= 3002 and stable_steps >= 3000, "the external layer ran reset, a retained source, and 3,000 source-free updates");
    try expect(stability.max_abs < 0.05 and stability.max_gradient < 0.05, "the source-free ripple field damps to a stable near-zero surface");

    const steps_144hz = try measureRippleCadence(drawer, tiny, &water, 144);
    const steps_30hz = try measureRippleCadence(drawer, tiny, &water, 30);
    try expect(
        steps_144hz >= 59 and steps_144hz <= 61 and steps_30hz >= 59 and steps_30hz <= 61 and @abs(@as(i64, @intCast(steps_144hz)) - @as(i64, @intCast(steps_30hz))) <= 1,
        "144 Hz and 30 Hz clocks take the same fixed ripple steps over one second",
    );

    const stats = water.stats();
    std.debug.print("crowd-demo water check: passed (brazier mirror luma {d}/{d} vs {d}/{d} off; silhouette/open {d}/{d}; fog lift at 0.995/0 cover {d}/{d}; outside changes {d}; DOF-off lift {d}; wake hash {x}; {d} ripple steps ({d} source-free), max |h| {d:.5}, max gradient {d:.5}; {d} reflection draws, {d} surface draws, {d} misses, {d} bytes)\n", .{
        lamp_luma[0], lamp_luma[1],      lamp_off[0],            lamp_off[1],            silhouette,          open_water,   fog_lift,    clear_lift, changed_outside, no_dof_lift, pixelHash(wake), ripple_steps,
        stable_steps, stability.max_abs, stability.max_gradient, stats.reflection_draws, stats.surface_draws, stats.misses, stats.bytes,
    });
    std.debug.print("water review probes: core fog same-ray water/ground {d}/{d} (clear {d}/{d}), adjacent {d}/{d} (clear {d}/{d}) luma at {d},{d}; carved/un-carved reflection lift {d}/{d}; ripple cadence 144/30 Hz {d}/{d} steps\n", .{
        core_water_luma,
        core_ground_luma,
        clear_water_luma,
        clear_ground_luma,
        neighbor_water_luma,
        neighbor_ground_luma,
        clear_neighbor_water,
        clear_neighbor_ground,
        fog_edge[0],
        fog_edge[1],
        carved_lift,
        uncarved_lift,
        steps_144hz,
        steps_30hz,
    });
}

fn shoot(
    drawer: *gpu.Drawer,
    target: *gpu.Offscreen,
    fixture: *CheckFixture,
    water: *env3d.WaterEffect,
    output: []u8,
    reflection: f32,
    fog_cover: f32,
    surface_on: bool,
    reflection_on: bool,
    dof_on: bool,
) !void {
    _ = try drawer.render(target.*, fixture.frame(water, reflection, fog_cover, surface_on, reflection_on, dof_on));
    try drawer.wait();
    try target.readRgba(output);
}

fn mirrorLuma(pixels: []const u8, w: u32, h: u32, camera: g3.Camera, source: [3]f32, radius: usize) i32 {
    const mirrored = Vec3.init(source[0], 2 * level - source[1], source[2]);
    const projected = camera.project(mirrored, .{ .width = @floatFromInt(w), .height = @floatFromInt(h) }) orelse return 0;
    return luma(windowMean(pixels, w, h, projected.x, projected.y, radius));
}

fn mirrorWaterPoint(camera: g3.Camera, source: [3]f32, w: u32, h: u32) ?Vec3 {
    const mirrored = Vec3.init(source[0], 2 * level - source[1], source[2]);
    const viewport: g3.Viewport = .{ .width = @floatFromInt(w), .height = @floatFromInt(h) };
    const projected = camera.project(mirrored, viewport) orelse return null;
    const ray = camera.unproject(projected.x, projected.y, viewport) orelse return null;
    if (@abs(ray.dir.y) < 1e-6) return null;
    const t = (level - ray.origin.y) / ray.dir.y;
    if (t < 0) return null;
    return ray.at(t);
}

fn meanLampLift(on: []const u8, off: []const u8, w: u32, h: u32, camera: g3.Camera) i32 {
    var sum: i32 = 0;
    for (braziers) |lamp| {
        sum += mirrorLuma(on, w, h, camera, lamp, 3) - mirrorLuma(off, w, h, camera, lamp, 3);
    }
    return @divTrunc(sum, 2);
}

fn windowMean(pixels: []const u8, w: u32, h: u32, x: f32, y: f32, radius: usize) [3]u8 {
    const width: usize = @intCast(w);
    const height: usize = @intCast(h);
    const r = @min(radius, @min(width, height) / 2 - 1);
    const rf: f32 = @floatFromInt(r);
    const xmax: f32 = @floatFromInt(w - 1);
    const ymax: f32 = @floatFromInt(h - 1);
    const cx: usize = @intFromFloat(std.math.clamp(x, rf, xmax - rf));
    const cy: usize = @intFromFloat(std.math.clamp(y, rf, ymax - rf));
    var sum = [3]u64{ 0, 0, 0 };
    var count: u64 = 0;
    for (cy - r..cy + r + 1) |py| for (cx - r..cx + r + 1) |px| {
        const at = (py * width + px) * 4;
        for (0..3) |channel| sum[channel] += pixels[at + channel];
        count += 1;
    };
    return .{ @intCast(sum[0] / count), @intCast(sum[1] / count), @intCast(sum[2] / count) };
}

const band_samples: usize = 9 * 6;

/// Counts the samples of a band of world points (nine across the unit's legs, six heights between `heights`) at which two renders differ.
fn bandChanged(a_px: []const u8, b_px: []const u8, w: u32, h: u32, camera: g3.Camera, xz: [2]f32, heights: [2]f32) usize {
    var changed: usize = 0;
    for (0..9) |ix| {
        for (0..6) |iy| {
            const x = xz[0] + (@as(f32, @floatFromInt(ix)) - 4) * 0.05;
            const y = heights[0] + (heights[1] - heights[0]) * @as(f32, @floatFromInt(iy)) / 5;
            const p = camera.project(Vec3.init(x, y, xz[1]), .{ .width = @floatFromInt(w), .height = @floatFromInt(h) }) orelse continue;
            if (maxRgbDelta(windowMean(a_px, w, h, p.x, p.y, 1), windowMean(b_px, w, h, p.x, p.y, 1)) > 24) changed += 1;
        }
    }
    return changed;
}

fn luma(rgb: [3]u8) i32 {
    return @divTrunc(2 * @as(i32, rgb[0]) + 5 * @as(i32, rgb[1]) + rgb[2], 8);
}

fn maxRgbDelta(a: [3]u8, b: [3]u8) u8 {
    var delta: u8 = 0;
    for (0..3) |channel| {
        delta = @max(delta, if (a[channel] >= b[channel]) a[channel] - b[channel] else b[channel] - a[channel]);
    }
    return delta;
}

fn mapWater(map: []const u8, x: f32, z: f32) bool {
    if (x < rect[0] or x >= rect[2] or z < rect[1] or z >= rect[3]) return false;
    const ix: usize = @intFromFloat((x - rect[0]) / (rect[2] - rect[0]) * @as(f32, @floatFromInt(map_side)));
    const iz: usize = @intFromFloat((z - rect[1]) / (rect[3] - rect[1]) * @as(f32, @floatFromInt(map_side)));
    return map[iz * map_side + ix] >= 128;
}

fn nearWater(map: []const u8, x: f32, z: f32, radius_m: f32) bool {
    const cell_x = (rect[2] - rect[0]) / @as(f32, @floatFromInt(map_side));
    const cell_z = (rect[3] - rect[1]) / @as(f32, @floatFromInt(map_side));
    const cx: i32 = @intFromFloat(@floor((x - rect[0]) / cell_x));
    const cz: i32 = @intFromFloat(@floor((z - rect[1]) / cell_z));
    const rx: i32 = @intFromFloat(@ceil(radius_m / cell_x));
    const rz: i32 = @intFromFloat(@ceil(radius_m / cell_z));
    const side: i32 = @intCast(map_side);
    const z0 = @max(0, cz - rz);
    const z1 = @min(side, cz + rz + 1);
    const x0 = @max(0, cx - rx);
    const x1 = @min(side, cx + rx + 1);
    var iz = z0;
    while (iz < z1) : (iz += 1) {
        var ix = x0;
        while (ix < x1) : (ix += 1) {
            const dx = (x - (rect[0] + (@as(f32, @floatFromInt(ix)) + 0.5) * cell_x));
            const dz = (z - (rect[1] + (@as(f32, @floatFromInt(iz)) + 0.5) * cell_z));
            if (dx * dx + dz * dz <= radius_m * radius_m and map[@as(usize, @intCast(iz)) * map_side + @as(usize, @intCast(ix))] >= 128) return true;
        }
    }
    return false;
}

fn changedOutsideWater(on: []const u8, off: []const u8, w: u32, h: u32, camera: g3.Camera, map: []const u8, exclusion_m: f32) usize {
    const viewport: g3.Viewport = .{ .width = @floatFromInt(w), .height = @floatFromInt(h) };
    const width: usize = @intCast(w);
    var changed: usize = 0;
    for (0..h) |y| for (0..w) |x| {
        const ray = camera.unproject(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5, viewport) orelse continue;
        if (@abs(ray.dir.y) < 1e-6) continue;
        const t = (level - ray.origin.y) / ray.dir.y;
        if (t < 0) continue;
        const water_point = ray.at(t);
        if (mapWater(map, water_point.x, water_point.z) or nearWater(map, water_point.x, water_point.z, exclusion_m)) continue;
        const at = (@as(usize, @intCast(y)) * width + @as(usize, @intCast(x))) * 4;
        if (!std.mem.eql(u8, on[at .. at + 4], off[at .. at + 4])) changed += 1;
    };
    return changed;
}

fn fogProbePixels(camera: g3.Camera, w: u32, h: u32, map: []const u8, clear_water: []const u8, clear_ground: []const u8) ?struct { water: [2]usize, land: [2]usize } {
    const viewport: g3.Viewport = .{ .width = @floatFromInt(w), .height = @floatFromInt(h) };
    for (0..h) |y| for (0..w) |x| {
        const ray = camera.unproject(@as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5, viewport) orelse continue;
        if (@abs(ray.dir.y) < 1e-6) continue;
        const water_t = (level - ray.origin.y) / ray.dir.y;
        const ground_t = (-0.015 - ray.origin.y) / ray.dir.y;
        if (water_t < 0 or ground_t < 0) continue;
        const water_point = ray.at(water_t);
        const ground_point = ray.at(ground_t);
        if (!mapWater(map, water_point.x, water_point.z) or mapWater(map, ground_point.x, ground_point.z)) continue;
        const water_pixel = [2]usize{ x, y };
        const clear_water_luma = pixelLuma(clear_water, w, water_pixel);
        const clear_ground_luma = pixelLuma(clear_ground, w, water_pixel);
        if (clear_water_luma >= 115 or @abs(clear_water_luma - clear_ground_luma) < 8) continue;
        for ([_][2]usize{ .{ x + 1, y }, .{ x, y + 1 }, .{ x -| 1, y }, .{ x, y -| 1 } }) |neighbor| {
            if (neighbor[0] >= w or neighbor[1] >= h) continue;
            const other_ray = camera.unproject(@as(f32, @floatFromInt(neighbor[0])) + 0.5, @as(f32, @floatFromInt(neighbor[1])) + 0.5, viewport) orelse continue;
            if (@abs(other_ray.dir.y) < 1e-6) continue;
            const other_t = (level - other_ray.origin.y) / other_ray.dir.y;
            if (other_t < 0) continue;
            const other = other_ray.at(other_t);
            if (mapWater(map, other.x, other.z)) continue;
            const other_ground_t = (-0.015 - other_ray.origin.y) / other_ray.dir.y;
            if (other_ground_t < 0) continue;
            const other_ground = other_ray.at(other_ground_t);
            if (mapWater(map, other_ground.x, other_ground.z)) continue;
            if (@abs(other_ground.x) > 12 or @abs(other_ground.z) > 12) continue;
            return .{ .water = water_pixel, .land = neighbor };
        }
    };
    return null;
}

fn planePointAtPixel(camera: g3.Camera, w: u32, h: u32, x: f32, y: f32, plane_y: f32) ?Vec3 {
    const viewport: g3.Viewport = .{ .width = @floatFromInt(w), .height = @floatFromInt(h) };
    const ray = camera.unproject(x, y, viewport) orelse return null;
    if (@abs(ray.dir.y) < 1e-6) return null;
    const t = (plane_y - ray.origin.y) / ray.dir.y;
    if (t < 0) return null;
    return ray.at(t);
}

fn planePixelPitch(camera: g3.Camera, w: u32, h: u32, plane_y: f32) ?f32 {
    if (w < 2 or h < 2) return null;
    const cx = @as(f32, @floatFromInt(w)) * 0.5;
    const cy = @as(f32, @floatFromInt(h)) * 0.5;
    const center = planePointAtPixel(camera, w, h, cx, cy, plane_y) orelse return null;
    const right = planePointAtPixel(camera, w, h, cx + 1, cy, plane_y) orelse return null;
    const down = planePointAtPixel(camera, w, h, cx, cy + 1, plane_y) orelse return null;
    const dx = Vec3.init(right.x - center.x, 0, right.z - center.z).length();
    const dy = Vec3.init(down.x - center.x, 0, down.z - center.z).length();
    return @max(dx, dy);
}

fn pixelLuma(pixels: []const u8, w: u32, point: [2]usize) i32 {
    const at = (point[1] * @as(usize, @intCast(w)) + point[0]) * 4;
    return luma(.{ pixels[at], pixels[at + 1], pixels[at + 2] });
}

fn measureRippleCadence(drawer: *gpu.Drawer, target: gpu.Offscreen, water: *env3d.WaterEffect, hz: u32) !u64 {
    water.reset();
    const layers = [_]gpu.Layer{water.layer()};
    const before = water.stats().ripple_steps;
    water.begin(0, 0);
    _ = try drawer.render(target, .{ .layers = &layers });
    for (1..hz + 1) |frame| {
        water.begin(@as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(hz)), 0);
        _ = try drawer.render(target, .{ .layers = &layers });
    }
    return water.stats().ripple_steps - before;
}

fn pixelHash(pixels: []const u8) u64 {
    var hash: u64 = 14695981039346656037;
    for (pixels) |byte| {
        hash ^= byte;
        hash *%= 1099511628211;
    }
    return hash;
}

fn readRippleStability(a: std.mem.Allocator, drawer: *gpu.Drawer, water: *env3d.WaterEffect) !struct { max_abs: f32, max_gradient: f32 } {
    const side = map_side;
    const sample_count: usize = side * side;
    const texture = water.rippleTexture() orelse return error.MissingRippleTexture;
    const byte_count: u32 = @intCast(sample_count * 2);
    const transfer = try drawer.device.transfer(sdl.SDL_GPU_TRANSFERBUFFERUSAGE_DOWNLOAD, byte_count);
    defer sdl.SDL_ReleaseGPUTransferBuffer(drawer.device.handle, transfer);
    const cmd = try drawer.device.command();
    const pass = sdl.SDL_BeginGPUCopyPass(cmd);
    if (pass == null) {
        _ = sdl.SDL_CancelGPUCommandBuffer(cmd);
        return error.GpuSubmit;
    }
    sdl.SDL_DownloadFromGPUTexture(pass, &.{ .texture = texture, .w = @intCast(side), .h = @intCast(side), .d = 1 }, &.{ .transfer_buffer = transfer });
    sdl.SDL_EndGPUCopyPass(pass);
    const fence = drawer.device.submitFenced(cmd) orelse return error.GpuSubmit;
    defer sdl.SDL_ReleaseGPUFence(drawer.device.handle, fence);
    if (!drawer.device.waitFence(fence)) return error.GpuWait;
    const raw = sdl.SDL_MapGPUTransferBuffer(drawer.device.handle, transfer, false) orelse return error.TransferMap;
    defer sdl.SDL_UnmapGPUTransferBuffer(drawer.device.handle, transfer);
    const halves: [*]const u16 = @ptrCast(@alignCast(raw));
    const values = try a.alloc(f32, sample_count);
    defer a.free(values);
    var max_abs: f32 = 0;
    for (values, 0..) |*value, i| {
        value.* = @floatCast(@as(f16, @bitCast(halves[i])));
        if (!std.math.isFinite(value.*)) return error.UnstableRipple;
        max_abs = @max(max_abs, @abs(value.*));
    }
    const dx = (rect[2] - rect[0]) / @as(f32, @floatFromInt(side));
    const dz = (rect[3] - rect[1]) / @as(f32, @floatFromInt(side));
    var max_gradient: f32 = 0;
    for (values, 0..) |value, i| {
        const x = i % side;
        const z = i / side;
        if (x + 1 < side) max_gradient = @max(max_gradient, @abs(value - values[i + 1]) / dx);
        if (z + 1 < side) max_gradient = @max(max_gradient, @abs(value - values[i + side]) / dz);
    }
    return .{ .max_abs = max_abs, .max_gradient = max_gradient };
}

fn expect(ok: bool, message: []const u8) !void {
    if (!ok) {
        std.debug.print("crowd-demo water check failed: {s}\n", .{message});
        return error.WaterCheck;
    }
}
