//! The scene kind through `lib.run`: instances, variants, overrides, mounts, references, the generated module, the
//! incremental cache and every diagnostic of docs/scene.md "Validation".

const std = @import("std");
const lib = @import("lib.zig");
const scene_bake = @import("scene_bake.zig");
const gk_scene = @import("gabkit").scene;
const gk_assets = @import("gk_assets");
const Io = std.Io;
const testing = std.testing;

const Prop = struct {
    fire: bool = false,
    block_half: [2]u8 = .{ 0, 0 },
};
const Door = struct {
    target: gk_scene.ObjectRef = .{},
    model: gk_scene.AssetRef(&.{.mesh}) = .{},
};
const Shape = union(enum) { none, circle: f32, box: [2]f32 };
const Trigger = struct {
    shape: Shape = .none,
    limit: ?struct { count: ?u8 = null } = null,
    label: gk_scene.Text(16) = .{},
};
const def = scene_bake.sceneDef(.{ .prop = Prop, .door = Door, .trigger = Trigger });

const triangle =
    \\{"asset":{"version":"2.0"},"buffers":[{"uri":"data:application/octet-stream;base64,AAAAAAAAAAAAAAAAAACAPwAAAAAAAAAAAAAAAAAAgD8AAAAA","byteLength":36}],"bufferViews":[{"buffer":0,"byteLength":36}],"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]}],"meshes":[{"name":"m","primitives":[{"attributes":{"POSITION":0}}]}],"nodes":[{"mesh":0}],"scenes":[{"nodes":[0]}],"scene":0}
;

const brazier =
    \\.{
    \\    .root = .{
    \\        .name = "Brazier",
    \\        .mesh = .{ .asset = "props/brazier.gltf" },
    \\        .prop = .{ .fire = true },
    \\        .children = .{
    \\            .{ .name = "Glow", .position = .{ 0, 1, 0 }, .light = .{ .color = .{ 255, 90, 24 }, .range = 6 } },
    \\        },
    \\    },
    \\}
;

const gate =
    \\.{
    \\    .root = .{
    \\        .name = "Gate",
    \\        .door = .{ .target = "BossSpawn", .model = "props/brazier.gltf" },
    \\        .children = .{
    \\            .{ .name = "Brazier1", .instance = "props/brazier.scene.zon", .position = .{ 2, 0, 0 }, .rotation = .{ 0, 90, 0 }, .scale = 2,
    \\               .overrides = .{ .@"Glow.light.range" = 8, .@"prop.block_half" = .{ 3, 1 } } },
    \\            .{ .name = "Brazier2", .instance = "props/brazier.scene.zon", .position = .{ -2, 0, 0 } },
    \\            .{ .name = "BossSpawn", .position = .{ 0, 0, -6 }, .exported = true },
    \\        },
    \\    },
    \\}
;

const gate_variant =
    \\.{
    \\    .extends = "levels/gate.scene.zon",
    \\    .root = .{
    \\        .overrides = .{
    \\            .@"Brazier1.mesh.asset" = "props/door.gltf",
    \\            .@"Brazier2/Glow.light.color" = .{ 120, 255, 140 },
    \\            .@"Brazier2.active" = false,
    \\        },
    \\        .children = .{
    \\            .{ .name = "Vines", .mount = "Brazier1", .position = .{ 0, 2, 0 } },
    \\        },
    \\    },
    \\}
;

const Project = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    base: []const u8,

    fn init() !*Project {
        const p = try testing.allocator.create(Project);
        p.tmp = testing.tmpDir(.{ .iterate = true });
        p.arena = std.heap.ArenaAllocator.init(testing.allocator);
        p.base = try p.tmp.dir.realPathFileAlloc(testing.io, ".", p.arena.allocator());
        try p.write("props/brazier.gltf", triangle);
        try p.write("props/door.gltf", triangle);
        try p.write("props/brazier.scene.zon", brazier);
        return p;
    }

    fn deinit(p: *Project) void {
        p.tmp.cleanup();
        p.arena.deinit();
        testing.allocator.destroy(p);
    }

    fn write(p: *Project, rel: []const u8, data: []const u8) !void {
        const full = try std.fmt.allocPrint(p.arena.allocator(), "src/{s}", .{rel});
        if (std.fs.path.dirname(full)) |d| try p.tmp.dir.createDirPath(testing.io, d);
        try p.tmp.dir.writeFile(testing.io, .{ .sub_path = full, .data = data });
    }

    fn path(p: *Project, rel: []const u8) []const u8 {
        return std.fs.path.join(p.arena.allocator(), &.{ p.base, rel }) catch @panic("oom");
    }

    const Result = struct { outcome: lib.Outcome, err: []const u8 };

    fn bake(p: *Project) !Result {
        var out: Io.Writer.Allocating = .init(p.arena.allocator());
        var err: Io.Writer.Allocating = .init(p.arena.allocator());
        const outcome = try lib.run(testing.allocator, testing.io, .{
            .source = p.path("src"),
            .out = p.path("out"),
            .cache = p.path("cache"),
            .identity = .{ 1, 2 },
            .scenes = &def,
        }, &out.writer, &err.writer);
        return .{ .outcome = outcome, .err = err.written() };
    }

    fn read(p: *Project, rel: []const u8) ![]u8 {
        return p.tmp.dir.readFileAllocOptions(testing.io, rel, p.arena.allocator(), .limited(1 << 24), .fromByteUnits(gk_assets.alignment), null);
    }

    fn scene(p: *Project, scene_path: []const u8) !gk_scene.Scene {
        const pack = try gk_assets.Pack.parse(try p.read("out/main.gkpack"));
        try pack.verify();
        const s = try gk_scene.Scene.parse(pack.findKind(gk_assets.idOfPath(scene_path), .scene).?.payload);
        try s.verify();
        return s;
    }
};

fn expectOk(r: Project.Result) !void {
    if (r.outcome.status != .ok) {
        std.debug.print("bake failed:\n{s}\n", .{r.err});
        return error.TestUnexpectedResult;
    }
}

test "instances, overrides, references and the generated module" {
    const p = try Project.init();
    defer p.deinit();
    try p.write("levels/gate.scene.zon", gate);
    const r = try p.bake();
    try expectOk(r);
    try testing.expectEqualStrings("", r.err);

    const s = try p.scene("levels/gate.scene.zon");
    // Gate, Brazier1, Brazier1/Glow, Brazier2, Brazier2/Glow, BossSpawn.
    try testing.expectEqual(@as(u32, 6), s.len());
    const b1 = s.find(gk_scene.keyOf("Brazier1")).?;
    const glow1 = s.find(gk_scene.keyOf("Brazier1/Glow")).?;
    const spawn = s.find(gk_scene.keyOf("BossSpawn")).?;
    try testing.expectEqual(@as(?u32, b1), s.object(glow1).parent);
    try testing.expectEqual(@as(f32, 2), s.object(b1).local.scale.y);
    try testing.expect(s.object(spawn).exported);
    try testing.expectEqual(gk_assets.idOfPath("props/brazier.scene.zon"), s.object(glow1).origin);
    try testing.expectEqual(gk_assets.idOfPath("levels/gate.scene.zon"), s.object(b1).origin);

    // The instance overrode one light and one prop; the other instance keeps the prefab's values.
    var lights = try s.components(gk_scene.builtin, .light);
    try testing.expectEqual(@as(u32, 2), lights.len());
    while (lights.next()) |l| {
        try testing.expectEqual(@as(f32, if (l.object == glow1) 8 else 6), l.value.range);
        try testing.expectEqual(@as([3]u8, .{ 255, 90, 24 }), l.value.color);
    }
    var props = try s.components(.{ .prop = Prop }, .prop);
    const first = props.next().?;
    try testing.expectEqual(b1, first.object);
    try testing.expectEqual(@as([2]u8, .{ 3, 1 }), first.value.block_half);
    try testing.expectEqual(@as([2]u8, .{ 0, 0 }), props.next().?.value.block_half);

    // The door on the root points at BossSpawn and names the mesh by id.
    var doors = try s.components(.{ .door = Door }, .door);
    const door = doors.next().?;
    try testing.expectEqual(@as(u32, 0), door.object);
    try testing.expectEqual(@as(?u32, spawn), door.value.target.get());
    try testing.expectEqual(gk_assets.idOfPath("props/brazier.gltf"), door.value.model.get().?.id);

    // World transforms: Glow sits 1 above Brazier1, which is scaled by 2 at x = 2.
    var world: [6]gk_scene.Mat4 = undefined;
    s.worldTransforms(.{}, &world);
    try testing.expectApproxEqAbs(@as(f32, 2), world[glow1].m[12], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 2), world[glow1].m[13], 1e-5);

    const module = try p.read("out/gen/scene_gate.zig");
    try testing.expect(std.mem.find(u8, module, try std.fmt.allocPrint(p.arena.allocator(), "BossSpawn = {d},", .{spawn})) != null);
    try testing.expect(std.mem.find(u8, module, try std.fmt.allocPrint(p.arena.allocator(), "structure_hash: u64 = 0x{x:0>16}", .{s.structureHash()})) != null);
    try testing.expect(std.mem.find(u8, module, "pub const components = [_][]const u8{ \"mesh\", \"light\", \"prop\", \"door\", };") != null);
    const assets = try p.read("out/assets.zig");
    try testing.expect(std.mem.find(u8, assets, "pub const Scene = enum(u64)") != null);
    try testing.expect(std.mem.find(u8, assets, "pub const scene_gate = @import(\"gen/scene_gate.zig\");") != null);
}

test "a variant re-dresses its base and keeps its keys" {
    const p = try Project.init();
    defer p.deinit();
    try p.write("levels/gate.scene.zon", gate);
    try p.write("levels/gate_jungle.scene.zon", gate_variant);
    try expectOk(try p.bake());
    const base = try p.scene("levels/gate.scene.zon");
    const v = try p.scene("levels/gate_jungle.scene.zon");
    try testing.expectEqual(base.len() + 1, v.len());
    // Every object of the base keeps its key, so a save or a hot reload finds it again.
    for (0..base.len()) |i| try testing.expect(v.find(base.object(@intCast(i)).key) != null);

    const b1 = v.find(gk_scene.keyOf("Brazier1")).?;
    const b2 = v.find(gk_scene.keyOf("Brazier2")).?;
    const vines = v.find(gk_scene.keyOf("Brazier1/Vines")).?;
    try testing.expectEqual(@as(?u32, b1), v.object(vines).parent);
    try testing.expect(!v.object(b2).active);
    var meshes = try v.components(gk_scene.builtin, .mesh);
    while (meshes.next()) |m| {
        const want = if (m.object == b1) "props/door.gltf" else "props/brazier.gltf";
        try testing.expectEqual(gk_assets.idOfPath(want), m.value.asset.get().?.id);
    }
    var lights = try v.components(gk_scene.builtin, .light);
    while (lights.next()) |l| {
        const want: [3]u8 = if (v.object(l.object).parent.? == b2) .{ 120, 255, 140 } else .{ 255, 90, 24 };
        try testing.expectEqual(want, l.value.color);
    }
    // The export survives the variant; a variant's own file is the origin of what it adds.
    try testing.expect(v.object(v.find(gk_scene.keyOf("BossSpawn")).?).exported);
    try testing.expectEqual(gk_assets.idOfPath("levels/gate_jungle.scene.zon"), v.object(vines).origin);
}

test "editing a prefab rebakes the scenes that use it and nothing else" {
    const p = try Project.init();
    defer p.deinit();
    try p.write("levels/gate.scene.zon", gate);
    try p.write("levels/empty.scene.zon", ".{ .root = .{ .name = \"Empty\" } }");
    const first = try p.bake();
    try expectOk(first);
    // 2 meshes, the prefab and 2 scenes.
    try testing.expectEqual(@as(u32, 5), first.outcome.baked);
    const again = try p.bake();
    try testing.expect(again.outcome.up_to_date);

    try p.write("props/brazier.scene.zon", std.mem.replaceOwned(u8, p.arena.allocator(), brazier, ".range = 6", ".range = 7") catch unreachable);
    const edited = try p.bake();
    try expectOk(edited);
    // The prefab and the gate that instances it; the meshes and the empty scene come from the cache.
    try testing.expectEqual(@as(u32, 2), edited.outcome.baked);
    const s = try p.scene("levels/gate.scene.zon");
    var lights = try s.components(gk_scene.builtin, .light);
    while (lights.next()) |l| if (l.object != s.find(gk_scene.keyOf("Brazier1/Glow")).?) try testing.expectEqual(@as(f32, 7), l.value.range);

    // Adding an unrelated asset changes what references may resolve to: scenes rebake, meshes stay cached.
    try p.write("props/extra.gltf", triangle);
    const added = try p.bake();
    try expectOk(added);
    try testing.expectEqual(@as(u32, 4), added.outcome.baked);
}

test "unions, nested optionals and text through the bake" {
    const p = try Project.init();
    defer p.deinit();
    try p.write("levels/t.scene.zon",
        \\.{ .root = .{ .name = "T", .children = .{
        \\    .{ .name = "A", .trigger = .{ .shape = .none } },
        \\    .{ .name = "B", .trigger = .{ .shape = .{ .circle = 2.5 }, .limit = .{ .count = 3 }, .label = "gate" } },
        \\    .{ .name = "C", .trigger = .{ .shape = .{ .box = .{ 1, 2 } }, .limit = .{} } },
        \\} } }
    );
    try expectOk(try p.bake());
    const s = try p.scene("levels/t.scene.zon");
    var it = try s.components(.{ .trigger = Trigger }, .trigger);
    const a = it.next().?.value;
    try testing.expect(a.shape == .none and a.limit == null and a.label.len == 0);
    const b = it.next().?.value;
    try testing.expectEqual(@as(f32, 2.5), b.shape.circle);
    try testing.expectEqual(@as(?u8, 3), b.limit.?.count);
    try testing.expectEqualStrings("gate", b.label.slice());
    const c = it.next().?.value;
    try testing.expectEqual([2]f32{ 1, 2 }, c.shape.box);
    try testing.expectEqual(@as(?u8, null), c.limit.?.count);
}

test "a prefab's errors are reported by its own bake, and once by a scene that uses it" {
    const p = try Project.init();
    defer p.deinit();
    try p.write("props/bad.scene.zon", ".{ .root = .{ .name = \"Bad\", .colour = 1 } }");
    try p.write("levels/a.scene.zon", ".{ .root = .{ .name = \"A\", .children = .{ .{ .name = \"X\", .instance = \"props/bad.scene.zon\" } } } }");
    try p.write("levels/b.scene.zon", ".{ .root = .{ .name = \"B\", .children = .{ .{ .name = \"Y\", .instance = \"levels/a.scene.zon\" } } } }");
    const r = try p.bake();
    try testing.expectEqual(lib.Status.errors, r.outcome.status);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, r.err, "unknown object field 'colour'"));
    try testing.expect(std.mem.find(u8, r.err, "levels/a.scene.zon:1:71: error: 'props/bad.scene.zon' has errors") != null);
    try testing.expect(std.mem.find(u8, r.err, "levels/b.scene.zon:1:71: error: 'levels/a.scene.zon' has errors") != null);
    try testing.expectEqual(@as(u32, 3), r.outcome.errors);
}

test "a cached prefab used deeper still counts against the nesting limit" {
    const p = try Project.init();
    defer p.deinit();
    var buf: [256]u8 = undefined;
    // d0 -> d1 -> ... -> d8: nine levels, the most a scene may use.
    for (0..scene_bake.max_depth + 1) |i| {
        const text = if (i == scene_bake.max_depth)
            try std.fmt.bufPrint(&buf, ".{{ .root = .{{ .name = \"D{d}\" }} }}", .{i})
        else
            try std.fmt.bufPrint(&buf, ".{{ .root = .{{ .name = \"D{d}\", .children = .{{ .{{ .name = \"N\", .instance = \"d{d}.scene.zon\" }} }} }} }}", .{ i, i + 1 });
        try p.write(try std.fmt.allocPrint(p.arena.allocator(), "d{d}.scene.zon", .{i}), text);
    }
    // `top` meets d1 first (cached, shallow), then d0, whose d1 would be a tenth level.
    try p.write("top.scene.zon", ".{ .root = .{ .name = \"Top\", .children = .{ .{ .name = \"X\", .instance = \"d1.scene.zon\" }, .{ .name = \"Y\", .instance = \"d0.scene.zon\" } } } }");
    const r = try p.bake();
    try testing.expectEqual(lib.Status.errors, r.outcome.status);
    try testing.expect(std.mem.find(u8, r.err, "nest deeper than 8 levels through 'd1.scene.zon'") != null);
    try testing.expectEqual(@as(u32, 1), r.outcome.errors);
}

test "an override equal to the inherited value is a warning, kept with the cached object" {
    const p = try Project.init();
    defer p.deinit();
    try p.write("levels/a.scene.zon",
        \\.{ .root = .{ .name = "A", .children = .{
        \\    .{ .name = "B", .instance = "props/brazier.scene.zon", .overrides = .{ .@"Glow.light.range" = 6 } },
        \\} } }
    );
    // A scene that instances `a` does not repeat its warning.
    try p.write("levels/b.scene.zon", ".{ .root = .{ .name = \"Outer\", .children = .{ .{ .name = \"A\", .instance = \"levels/a.scene.zon\" } } } }");
    const r = try p.bake();
    try expectOk(r);
    try testing.expect(std.mem.find(u8, r.err, "levels/a.scene.zon:2:99: warning: override 'Glow.light.range' sets the value the object already has") != null);
    try testing.expectEqual(@as(u32, 1), r.outcome.warnings);
    // A change elsewhere bakes again from the cache: the warning is replayed.
    try p.write("props/extra.gltf", triangle);
    const again = try p.bake();
    try testing.expect(std.mem.find(u8, again.err, "warning: override 'Glow.light.range'") != null);
}

const Case = struct { file: []const u8, text: []const u8, expect: []const u8, extra: ?[2][]const u8 = null };

const cases = [_]Case{
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .colour = 1 } }", .expect = "a.scene.zon:1:38: error: unknown object field 'colour'" },
    .{ .file = "a.scene.zon", .text = ".{ .rot = .{ .name = \"A\" } }", .expect = "error: unknown scene field 'rot'" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .position = .{ 1, 2, 3 } } }", .expect = "a.scene.zon:1:12: error: an object needs a `.name`" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .children = .{ .{ .name = \"B\" }, .{ .name = \"B\" } } } }", .expect = "error: 'A' has two children named 'B'" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A/B\" } }", .expect = "error: object name 'A/B' contains '/' or '.'" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"light\" } }", .expect = "error: object name 'light' is a component name" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .scale = .{ 1, 0, 1 } } }", .expect = "error: `scale` cannot be zero" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .position = .{ 1, inf, 1 } } }", .expect = "error: 'position' must be a finite number" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .light = .{ .range = \"far\" } } }", .expect = "error: 'light.range' takes a number" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .light = .{ .kind = .area } } }", .expect = "error: 'light.kind': 'area' is not one of: point, spot" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .prop = .{ .block_half = .{ 1, 300 } } } }", .expect = "error: 'prop.block_half': out of range for u8" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .mesh = .{} } }", .expect = "error: mesh.asset is required" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .mesh = .{ .asset = \"props/missing.gltf\" } } }", .expect = "error: 'mesh.asset': 'props/missing.gltf' is not an asset of this root" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .mesh = .{ .asset = \"props/brazier.scene.zon\" } } }", .expect = "error: 'mesh.asset': 'props/brazier.scene.zon' is a scene asset; this field takes a mesh" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .door = .{ .target = \"../Nowhere\" } } }", .expect = "error: object reference '../Nowhere' points nowhere from ''" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .children = .{ .{ .name = \"X\", .instance = \"props/none.scene.zon\" } } } }", .expect = "error: 'props/none.scene.zon' is not a scene of this asset root" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .children = .{ .{ .name = \"X\", .instance = \"props/brazier.gltf\" } } } }", .expect = "error: 'props/brazier.gltf' is a mesh asset, not a scene" },
    .{
        .file = "a.scene.zon",
        .text = ".{ .root = .{ .name = \"A\", .children = .{ .{ .name = \"X\", .instance = \"b.scene.zon\" } } } }",
        .extra = .{ "b.scene.zon", ".{ .extends = \"a.scene.zon\", .root = .{} }" },
        .expect = "error: instances and variants form a cycle: a.scene.zon -> b.scene.zon -> a.scene.zon",
    },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .children = .{ .{ .name = \"X\", .instance = \"props/brazier.scene.zon\", .overrides = .{ .@\"Glw.light.range\" = 2 } } } } }", .expect = "error: override 'Glw.light.range': no such object (the nearest that exists is the root)" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .children = .{ .{ .name = \"X\", .instance = \"props/brazier.scene.zon\", .overrides = .{ .@\"Glow.mesh.metallic\" = 1 } } } } }", .expect = "error: override 'Glow.mesh.metallic': 'Glow' has no mesh component" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .children = .{ .{ .name = \"X\", .instance = \"props/brazier.scene.zon\", .overrides = .{ .@\"Glow.light.radius\" = 2 } } } } }", .expect = "error: 'Glow.light.radius': no field 'radius' in Light" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .children = .{ .{ .name = \"X\", .instance = \"props/brazier.scene.zon\", .prop = .{} } } } }", .expect = "error: 'X' already has a prop component from its prefab" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .children = .{ .{ .name = \"X\", .instance = \"props/brazier.scene.zon\", .children = .{ .{ .name = \"V\", .mount = \"Nope\" } } } } } }", .expect = "error: `mount` = 'Nope': no such object" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .children = .{ .{ .name = \"X\", .instance = \"props/brazier.scene.zon\", .children = .{ .{ .name = \"Glow\" } } } } } }", .expect = "error: child 'Glow' collides with an object of the same name in 'X'" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .children = .{ .{ .name = \"V\", .mount = \"A\" } } } }", .expect = "error: `mount` places a child inside an instance or a variant" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .children = .{ .{ .name = \"B\", .children = .{ .{ .name = \"S\", .exported = true } } }, .{ .name = \"C\", .children = .{ .{ .name = \"S\", .exported = true } } } } } }", .expect = "error: two exported objects are named 'S' ('B/S' and 'C/S')" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .overrides = .{} } }", .expect = "error: `overrides` change an instance or a variant" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .children = .{ .{ .name = \"X\", .instance = \"props/brazier.scene.zon\", .overrides = .{ .mesh = .{} } } } } }", .expect = "error: mesh.asset is required" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .children = .{ .{ .name = \"index\", .exported = true } } } }", .expect = "error: 'index' cannot be exported under the name 'index'" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\", .door = .{ .target = \"B/\" }, .children = .{ .{ .name = \"B\" } } } }", .expect = "error: object reference 'B/' points nowhere from ''" },
    .{ .file = "a.scene.zon", .text = ".{ .root = .{ .name = \"A\" ", .expect = "a.scene.zon:1:" },
};

test "diagnostics name the file, line, column and field" {
    for (cases) |c| {
        const p = try Project.init();
        defer p.deinit();
        try p.write(c.file, c.text);
        if (c.extra) |e| try p.write(e[0], e[1]);
        const r = try p.bake();
        if (r.outcome.status != .errors or std.mem.find(u8, r.err, c.expect) == null) {
            std.debug.print("case {s}: expected '{s}' in:\n{s}\n", .{ c.text, c.expect, r.err });
            return error.TestUnexpectedResult;
        }
    }
}

test "nesting deeper than the limit is an error" {
    const p = try Project.init();
    defer p.deinit();
    var buf: [256]u8 = undefined;
    for (0..scene_bake.max_depth + 2) |i| {
        const text = if (i == scene_bake.max_depth + 1)
            try std.fmt.bufPrint(&buf, ".{{ .root = .{{ .name = \"L{d}\" }} }}", .{i})
        else
            try std.fmt.bufPrint(&buf, ".{{ .root = .{{ .name = \"L{d}\", .children = .{{ .{{ .name = \"N\", .instance = \"l{d}.scene.zon\" }} }} }} }}", .{ i, i + 1 });
        try p.write(try std.fmt.allocPrint(p.arena.allocator(), "l{d}.scene.zon", .{i}), text);
    }
    const r = try p.bake();
    try testing.expectEqual(lib.Status.errors, r.outcome.status);
    try testing.expect(std.mem.find(u8, r.err, "nest deeper than 8 levels") != null);
}

test "validate and inspect" {
    const p = try Project.init();
    defer p.deinit();
    try p.write("levels/gate.scene.zon", gate);
    try p.write("levels/bad.scene.zon", ".{ .root = .{ .name = \"A\", .colour = 1 } }");
    var out: Io.Writer.Allocating = .init(p.arena.allocator());
    try testing.expect(try scene_bake.validate(testing.allocator, testing.io, &def, p.path("src"), &.{"levels/gate.scene.zon"}, &out.writer));
    try testing.expectEqualStrings("{\"ok\":true,\"errors\":0,\"warnings\":0,\"diagnostics\":[]}\n", out.written());
    out.clearRetainingCapacity();
    try testing.expect(!try scene_bake.validate(testing.allocator, testing.io, &def, p.path("src"), &.{}, &out.writer));
    try testing.expect(std.mem.find(u8, out.written(), "\"location\":\"levels/bad.scene.zon:1:38\"") != null);

    try p.write("levels/bad.scene.zon", ".{ .root = .{ .name = \"A\" } }");
    try expectOk(try p.bake());
    out.clearRetainingCapacity();
    try scene_bake.inspect(testing.allocator, testing.io, &def, p.path("out/main.gkpack"), "levels/gate.scene.zon", &out.writer);
    const json = try std.json.parseFromSlice(std.json.Value, p.arena.allocator(), out.written(), .{});
    try testing.expectEqual(@as(usize, 6), json.value.object.get("objects").?.array.items.len);
    try testing.expectEqual(@as(usize, 2), json.value.object.get("components").?.object.get("light").?.array.items.len);
}

test "outline: names, paths and origins of the flattened objects, or the diagnostics" {
    const p = try Project.init();
    defer p.deinit();
    try p.write("levels/gate.scene.zon", gate);
    try p.write("levels/bad.scene.zon", ".{ .root = .{ .name = \"A\", .colour = 1 } }");
    var out: Io.Writer.Allocating = .init(p.arena.allocator());
    try testing.expect(try scene_bake.outline(testing.allocator, testing.io, &def, p.path("src"), "levels/gate.scene.zon", &out.writer));
    const json = try std.json.parseFromSlice(std.json.Value, p.arena.allocator(), out.written(), .{});
    const objects = json.value.object.get("objects").?.array.items;
    try testing.expectEqual(@as(usize, 6), objects.len);
    const glow = objects[2].object;
    try testing.expectEqualStrings("Glow", glow.get("name").?.string);
    try testing.expectEqualStrings("Brazier1/Glow", glow.get("path").?.string);
    try testing.expectEqualStrings("props/brazier.scene.zon", glow.get("origin").?.string);
    try testing.expectEqualStrings("Gate", objects[0].object.get("name").?.string);
    try testing.expectEqualStrings("levels/gate.scene.zon", objects[5].object.get("origin").?.string);
    try testing.expectEqual(@as(usize, 2), json.value.object.get("components").?.object.get("light").?.array.items.len);

    out.clearRetainingCapacity();
    try testing.expect(!try scene_bake.outline(testing.allocator, testing.io, &def, p.path("src"), "levels/bad.scene.zon", &out.writer));
    const bad = try std.json.parseFromSlice(std.json.Value, p.arena.allocator(), out.written(), .{});
    try testing.expect(bad.value.object.get("objects") == null);
    try testing.expectEqual(@as(i64, 1), bad.value.object.get("errors").?.integer);
}
