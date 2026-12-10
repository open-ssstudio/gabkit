//! Compiled by the build against the pack and generated module that `addAssets(.., .scene_components = ..)` produced from
//! `tests/fixtures/scene-project`: resss04's four landmarks and a biome variant, read back with the game's own types file.

const std = @import("std");
const gk_assets = @import("gk_assets");
const gk_scene = @import("gk_scene");
const ids = @import("assets");
const types = @import("scene_types");
const testing = std.testing;

const main_file = @embedFile("main.gkpack");
const main_bytes: [main_file.len]u8 align(gk_assets.alignment) = main_file.*;

fn load(id: u64) !gk_scene.Scene {
    const pack = try gk_assets.Pack.parse(&main_bytes);
    const s = try gk_scene.Scene.parse(pack.findKind(id, .scene).?.payload);
    try s.verify();
    return s;
}

fn propCount(s: gk_scene.Scene) !u32 {
    return s.count(types.components, .prop);
}

test "the four landmarks keep their prop counts" {
    // One prop component per placed prop, as in the game's templates.
    try testing.expectEqual(@as(u32, 9), try propCount(try load(ids.Scene.beacon_gate.id())));
    try testing.expectEqual(@as(u32, 17), try propCount(try load(ids.Scene.bone_shrine.id())));
    try testing.expectEqual(@as(u32, 15), try propCount(try load(ids.Scene.ruined_keep.id())));
    try testing.expectEqual(@as(u32, 5), try propCount(try load(ids.Scene.lavafall.id())));
}

test "beacon gate: instances, per-instance overrides and the exported spawn" {
    const gen = ids.scene_beacon_gate;
    const s = try load(gen.id);
    try testing.expectEqual(gen.structure_hash, s.structureHash());
    // Root, 9 props, a light under the keep and each of the 4 braziers, the spawn marker.
    try testing.expectEqual(@as(u32, 16), s.len());

    const spawn = gen.Exported.BossSpawn;
    try testing.expectEqual(spawn.index(), s.find(spawn.key()).?);
    try testing.expectEqual(gk_scene.keyOf("BossSpawn"), spawn.key());
    var landmark = try s.components(types.components, .landmark);
    const l = landmark.next().?;
    try testing.expectEqual(@as(u32, 0), l.object);
    try testing.expectEqual(types.LandmarkKind.beacon_gate, l.value.kind);
    try testing.expectEqual(@as(?u32, spawn.index()), l.value.boss_spawn.get());

    // Brazier3 and Brazier4 dimmed their light; the other two kept the prefab's.
    var lights = try s.components(gk_scene.builtin, .light);
    try testing.expectEqual(@as(u32, 5), lights.len());
    while (lights.next()) |light| {
        const parent = s.object(s.object(light.object).parent.?).key;
        const want: f32 = if (parent == gk_scene.keyOf("Brazier3") or parent == gk_scene.keyOf("Brazier4")) 4.9 else if (parent == gk_scene.keyOf("Keep1")) 8.2 else 6;
        try testing.expectEqual(want, light.value.range);
    }

    // Wall2 turned its blocking box; Wall1 kept the prefab's.
    var props = try s.components(types.components, .prop);
    while (props.next()) |p| {
        const key = s.object(p.object).key;
        if (key == gk_scene.keyOf("Wall1")) try testing.expectEqual(@as([2]u8, .{ 3, 1 }), p.value.block_half);
        if (key == gk_scene.keyOf("Wall2")) try testing.expectEqual(@as([2]u8, .{ 1, 3 }), p.value.block_half);
    }

    // Each prop came from its prefab file; the gate's own objects from the gate.
    try testing.expectEqual(gk_assets.idOfPath("props/brazier.scene.zon"), s.object(s.find(gk_scene.keyOf("Brazier1/Glow")).?).origin);
    try testing.expectEqual(gen.id, s.object(spawn.index()).origin);

    // The meshes the scene names, for the game to load first.
    try testing.expect(std.mem.indexOfScalar(u64, &gen.assets, ids.Mesh.cw_keep.id()) != null);
    try testing.expect(std.mem.indexOfScalar(u64, &gen.assets, ids.Mesh.temple_door.id()) == null);

    // World transforms: the keep's light sits 8.75 m up, scaled by the keep's 0.76.
    var world: [16]gk_scene.Mat4 = undefined;
    s.worldTransforms(.{}, &world);
    try testing.expectApproxEqAbs(@as(f32, 8.75 * 0.76), world[s.find(gk_scene.keyOf("Keep1/Glow")).?].m[13], 1e-4);
}

test "the jungle variant re-dresses the gate and keeps every key" {
    const base = try load(ids.Scene.beacon_gate.id());
    const v = try load(ids.Scene.beacon_gate_jungle.id());
    try testing.expectEqual(base.len() + 1, v.len());
    for (0..base.len()) |i| try testing.expect(v.find(base.object(@intCast(i)).key) != null);

    const keep = v.find(gk_scene.keyOf("Keep1")).?;
    try testing.expect(!v.object(v.find(gk_scene.keyOf("Wall1")).?).active);
    try testing.expectEqual(@as(?u32, keep), v.object(v.find(gk_scene.keyOf("Keep1/Vines")).?).parent);
    var meshes = try v.components(gk_scene.builtin, .mesh);
    while (meshes.next()) |m| if (m.object == keep) try testing.expectEqual(ids.Mesh.temple_door.id(), m.value.asset.get().?.id);
    var lights = try v.components(gk_scene.builtin, .light);
    while (lights.next()) |l| if (l.object == v.find(gk_scene.keyOf("Brazier1/Glow")).?) try testing.expectEqual([3]u8{ 120, 255, 140 }, l.value.color);
    // The variant keeps the base's export and the landmark's reference to it.
    try testing.expectEqual(ids.scene_beacon_gate_jungle.Exported.BossSpawn.key(), ids.scene_beacon_gate.Exported.BossSpawn.key());
}
