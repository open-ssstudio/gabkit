# Scenes and prefabs

A scene is a tree of named objects, each with a local transform and components, written by hand or by a tool in a
`*.scene.zon` file. A prefab is a scene too: any scene can be placed inside another (`.instance`) or re-dressed by a
variant (`.extends`). The asset bake expands every instance and variant, checks every value against its Zig type and
writes one flat `GKSC` blob per file ([formats/scene.md](formats/scene.md)). At run time `gk_scene` reads that blob
headless: no text parsing, and no allocation after `Scene.parse`, which allocates nothing either.

Scenes are for content with a hierarchy, reuse or a spatial editor: set pieces, props with lights, levels. A flat list
(a formation, a grid of rows) stays a config table.

What 0.3.0 has: the source format, the bake with its checks, the read API, spawning into the game's rows
(`instantiate`), drawing the built-in components on the host (`host.scene.Draw`), hot reload with a diff by key, and
opening and saving scene files in the scene editor ([scene-edit.md](scene-edit.md#scene-files)). Instances are shown
there but not editable: prefab mode is 0.4.0.

## Source format (`*.scene.zon`)

A prop prefab with a light child:

```zig
// props/brazier.scene.zon
.{
    .root = .{
        .name = "Brazier",
        .mesh = .{ .asset = "props/cw_brazier.gltf" },
        .prop = .{ .fire = true }, // a game component
        .children = .{
            .{
                .name = "Glow",
                .position = .{ 0, 1.02, 0 },
                .light = .{ .color = .{ 255, 90, 24 }, .range = 6, .intensity = 20 },
            },
        },
    },
}
```

A set piece made of instances:

```zig
// landmarks/beacon_gate.scene.zon
.{
    .root = .{
        .name = "BeaconGate",
        .landmark = .{ .kind = .beacon_gate, .boss_spawn = "BossSpawn" },
        .children = .{
            .{ .name = "Keep1", .instance = "props/keep.scene.zon", .rotation = .{ 0, 34, 0 }, .scale = 0.76 },
            .{ .name = "Wall2", .instance = "props/wall.scene.zon", .position = .{ -12.56, 0, 3.51 },
               .overrides = .{ .@"prop.block_half" = .{ 1, 3 } } },  // a bare address is the instance's root
            .{ .name = "Brazier3", .instance = "props/brazier.scene.zon", .position = .{ -4.85, 0, 6.32 },
               .overrides = .{ .@"Glow.light.range" = 4.9 } },
            .{ .name = "BossSpawn", .position = .{ 0, 0, -6 }, .exported = true },
        },
    },
}
```

A variant, the same set piece for another biome:

```zig
// landmarks/beacon_gate_jungle.scene.zon
.{
    .extends = "landmarks/beacon_gate.scene.zon",
    .root = .{
        .overrides = .{
            .@"Keep1.mesh.asset" = "jungle/temple_door.gltf",
            .@"Brazier3/Glow.light.color" = .{ 120, 255, 140 },
            .@"Wall2.active" = false,
        },
        .children = .{
            .{ .name = "Vines", .mount = "Keep1", .instance = "jungle/vines.scene.zon" },
        },
    },
}
```

`tests/fixtures/scene-project` holds resss04's four landmarks and this variant in full.

### Document

| Field | What |
|---|---|
| `root` | The root object. Required |
| `extends` | Makes the file a variant of another scene, by its path from the asset root |
| `mode` | `.@"3d"` (default) or `.@"2d"`: the scene editor's camera. The runtime ignores it |

### Objects

| Field | Default | What |
|---|---|---|
| `name` | required | Unique among its siblings. No `/` or `.`, and not a component or object field name, so an override address is never ambiguous |
| `position` | `.{ 0, 0, 0 }` | Relative to the parent |
| `rotation` | `.{ 0, 0, 0 }` | Euler degrees, applied X first, then Y, then Z (the scene editor's inspector order) |
| `scale` | `1` | One number or three; never 0 |
| `active` | `true` | `false` switches the object off. Its children keep their own flag; the game decides what an inactive parent means |
| `exported` | `false` | Names the object in the generated module (below) |
| `instance` | none | Makes the object a copy of that scene's root and its children |
| `overrides` | none | On an instance or a variant root: values to change inside it (below) |
| `mount` | none | On a child of an instance or a variant root: the object inside it to attach to, by path |
| `children` | none | A list of objects |
| one field per component | none | `mesh`, `light`, a game component, ... |

Unknown fields are errors. A component is written as its Zig struct in ZON; omitted fields take the type's defaults.

### Instances and variants

- **Instance.** `.instance = "props/keep.scene.zon"` copies that scene's root and children. The instance's own `name`,
  `position`, `rotation`, `scale`, `active` and `exported` replace the root's (an instance's transform starts at the
  identity, not at the prefab root's). It may add components the root does not have; a component the root has already is
  changed through an override. Its `children` attach to the root, or to the object `mount` names.
- **Variant.** `.extends` on the document. The base is copied whole, then the variant root's own fields, components,
  overrides and children apply. The base's objects keep their keys, so a save or a reload finds them again.
- **Exports.** The objects a file marks `exported`, and those of the base it extends, are exported. Objects inside an
  instanced prefab are not: the prefab's markers are for the prefab's own module.
- Instances and variants may nest up to 8 deep. A cycle is an error that lists the chain.
- An object cannot be removed from what an instance or variant brings in; switch it off with `.active = false`.

### Overrides

An override maps an address to a value. The address is an object path inside the instance (or variant), then a field:

| Address | Changes |
|---|---|
| `Glow.light.range` | One field of a component of the object `Glow` |
| `Brazier1/Glow.light.color` | The same, deeper: object names joined by `/` |
| `Glow.light` | The whole component |
| `Glow.active`, `Glow.position`, `Glow.rotation`, `Glow.scale` | The object's own flag or transform |
| `prop.block_half`, `active` | A bare address: the instance or variant root itself |

The value is parsed against the field's type. An override can only change a component the object has; add a component
in the prefab, or on the instance's own line for the root.

### References

- **Assets.** A field of type `gk_scene.AssetRef(&.{.mesh})` (or any list of `gk_assets.Kind`) is written as a path from
  the asset root and baked to the asset's id and kind. The asset may be in any pack; the generated module lists the ids a
  scene uses so the game can load those packs first.
- **Objects.** A field of type `gk_scene.ObjectRef` is written as a path relative to the object that holds the component:
  `"BossSpawn"` is a child, `".."` the parent, `"../Door"` a sibling, `"."` the object itself. It is baked to the
  object's index in the flattened scene.

### Built-in components

| Name | Type | Fields |
|---|---|---|
| `mesh` | `gk_scene.Mesh` | `asset` (mesh, required), `metallic`, `roughness` (optional material overrides), `cast_shadow` (true), `occluder` |
| `sprite` | `gk_scene.Sprite` | `asset` (texture or sprite set, required), `frame`, `size` (world units), `pivot` (0.5, 0), `tint`, `billboard` |
| `light` | `gk_scene.Light` | `kind` (`point`, `spot`), `color`, `intensity` (1), `range` (10), `inner_angle`, `outer_angle` (half angles, degrees), `shadow`; `color` is sRGB |
| `particles` | `gk_scene.Particles` | `effect` (particles asset, required), `play` (true) |

`gk_scene.builtin` is the set of them, for `Scene.components`.

## Game components

A game's components are plain Zig structs that follow the World row rules (every field has a default, no containers;
`docs/world.md`). The game lists them once, in a types file that both its rules and its baker import:

```zig
// src/scene_types.zig
const gk_scene = @import("gk_scene");

pub const Prop = struct {
    block_half: [2]u8 = .{ 0, 0 },
    fire: bool = false,
};

pub const Landmark = struct {
    kind: enum(u8) { beacon_gate, bone_shrine } = .beacon_gate,
    boss_spawn: gk_scene.ObjectRef = .{},
};

pub const components = .{ .prop = Prop, .landmark = Landmark };
```

```zig
// build.zig
const assets = gabkit.addAssets(b, gabkit_dep, .{
    .source = b.path("assets"),
    .scene_components = b.path("src/scene_types.zig"),
});
```

`addAssets` builds `gk-asset-bake` with that file (once per build, shared by every profile), and the file can import
`gk_scene`. A text field is a `gk_scene.Text(N)`, written as a string of at most `N` bytes; a union field is written as
`.variant` for a variant without a value or `.{ .variant = value }`. Without `.scene_components` a scene can use the built-in components only. A component name cannot be a
built-in one or an object field name (a compile error in the baker). A game that also has its own config schemas builds
its own baker ([assets.md](assets.md) "In a game's build").

A component may also declare `pub const scene_required = .{"field"}`: the bake fails when a scene leaves that
`AssetRef` empty (the built-in `mesh`, `sprite` and `particles` do this for their asset).

## Validation

The bake reports in the asset bake's format, `path:line:col: error|warning: message`, naming the object path and field,
and writes nothing when there is an error.

Errors:

- An unknown field, a value of the wrong kind, a missing `name`, two siblings with one name, a `/` or `.` in a name, a
  name that is a component or field name, a number that is not finite or does not fit its type, a zero scale.
- An `instance` or `extends` that is missing, not a scene, or in a cycle (the message lists the chain); nesting deeper
  than 8.
- An override address that does not exist (the message names the nearest object that does), a field the type does not
  have, or a component the target lacks.
- A `mount` that does not exist; a mounted child whose name an inherited object already has; a component added on an
  instance whose root already has it.
- An asset that is missing or of the wrong kind; an `ObjectRef` that points nowhere; a required asset left empty.
- Two exported objects with one name, or an exported object named `index` or `key` (the generated enum's functions).
- Two object paths with one 64-bit key (a hash collision): the message names both.

Warning: an override that sets the value the object already has. A hand edit or a changed prefab is the usual cause.

Each file reports its own problems when it is baked. A scene that instances or extends a file with errors reports one
line, at its reference: `'props/bad.scene.zon' has errors; they are reported where that scene is baked`. A cycle, the
nesting limit and an object reference that points nowhere are reported by the scene being baked, since they depend on
how it uses the file.

### Agent tools

Both run without a window and print JSON. Run them with the baker the game's build uses (the `.scene_components` one):

```sh
gk-asset-bake scene validate assets                                  # every scene of the root; exit 1 on an error
gk-asset-bake scene validate assets landmarks/beacon_gate.scene.zon  # named scenes only
gk-asset-bake scene inspect zig-out/assets/main.gkpack landmarks/beacon_gate.scene.zon
```

`validate` prints `{"ok", "errors", "warnings", "diagnostics": [{"location", "severity", "message"}]}`. `inspect` prints
the scene's objects (index, parent, key, transform, flags, origin) and its component rows. The name `gk-scene` is the
scene editor's own CLI, so these live under the baker.

```sh
gk-asset-bake scene outline assets landmarks/beacon_gate.scene.zon
```

`outline` bakes one scene in memory and prints what an editor shows: the diagnostics, then every object of the expanded
scene (index, parent, name, path, key, transform, flags and `origin`, the file it came from) and the component rows. The
scene editor reads it to open a file.

## The bake

The kind is `scene`, asset kind 18 in packs. A scene's sidecar takes `.pack`, `.name` and `.seal` like any asset; it
has no settings of its own. Generated names are unique per kind, so a prop prefab and a landmark with one file name need
`.name` in one sidecar.

A scene's cache key holds its file, every scene file it instances or extends (transitively), the component types the
baker was built with, and the path and kind of every asset in the root. Editing a prefab bakes it and the scenes that use
it again, and nothing else; adding, removing or renaming an asset bakes every scene again, which is cheap because a scene
reads no other asset's bytes.

Each scene also writes `gen/scene_<name>.zig`, imported by `assets.zig` as `scene_<name>`:

```zig
pub const id: u64 = 0x...;              // gk_assets.idOfPath
pub const structure_hash: u64 = 0x...;  // compare with Scene.structureHash()
pub const Exported = enum(u32) {         // the exported objects: index in the scene, and key
    BossSpawn = 15,
    pub fn index(e: Exported) u32;
    pub fn key(e: Exported) u64;
};
pub const assets = [_]u64{ ... };        // the asset ids its components name, sorted
pub const components = [_][]const u8{ "mesh", "light", "prop", "landmark" };
```

## Runtime (`gk_scene`)

```zig
const gk_scene = @import("gk_scene");
const ids = @import("assets");
const scene_types = @import("scene_types.zig");

const scene = try gk_scene.Scene.parse(pack.findKind(ids.Scene.beacon_gate.id(), .scene).?.payload);
if (scene.structureHash() != ids.scene_beacon_gate.structure_hash) return error.StaleScene;

// Objects in pre-order; object 0 is the root.
const spawn = scene.object(ids.scene_beacon_gate.Exported.BossSpawn.index());

// World transforms, into a caller buffer of scene.len() matrices.
scene.worldTransforms(placement, transforms);

// Typed component rows: the set and the name come from one declaration.
var props = try scene.components(scene_types.components, .prop);
while (props.next()) |row| place(row.object, transforms[row.object], row.value);
var lights = try scene.components(gk_scene.builtin, .light);

// Saves and hot reload name an object by its key.
const i = scene.find(gk_scene.keyOf("Keep1/Glow")); // ?u32
```

| API | What |
|---|---|
| `Scene.parse(bytes)` | Checks the structure once and returns a view; allocates nothing. The bytes must outlive it |
| `Scene.verify()` | The content hash over the whole blob: for tests and debug builds |
| `len()`, `object(i)` | Objects: `parent`, `subtree_end`, `key`, `local` (`Trs`), `active`, `exported`, `origin` (asset id of the file the object came from) |
| `find(key)` | Binary search of the key column |
| `worldTransforms(root, out)` | `out[i]` = parent's world matrix × local, from a root placement, in one pre-order pass |
| `components(set, .name)` | An iterator of `{ object, value }` rows; `at(r)` reads any row and a copy restarts it. Each call decodes and checks every row (O(rows)), so call it at load and keep the iterator, not once per frame. `error.SchemaMismatch` when the table was baked from a type with another layout (rebake), `error.CorruptData` for a bad value or an object reference past the scene. An absent table is an empty iterator |
| `count(set, .name)` | The rows of one component, to check room before spawning |
| `contentHash()`, `structureHash()` | Pin the content in a replay; detect a blob whose objects moved |

Keys are xxHash3-64 of the object's name path below the root, so they survive reordering and unrelated edits. A renamed
object is a new object to a save.

## Spawning (`instantiate`)

The game's rows come from a `Spawner`: a struct with one function per component it wants, named after the component.

```zig
const Spawner = struct {
    pub fn prop(w: *World, at: gk_scene.Placed, p: scene_types.Prop) !void {
        try w.props.add(.{ .pos = at.world.transformPoint(.zero), .fire = p.fire, .origin = at.origin });
    }
    pub fn light(w: *World, at: gk_scene.Placed, l: gk_scene.Light) !void { ... }
};

try gk_scene.instantiate(scene, scene_types.components, Spawner, &world, .{
    .scene_id = ids.Scene.beacon_gate.id(),
    .root = .{ .translation = spot },
    .transforms = transforms, // scene.len() matrices, filled first
});
```

`instantiate` fills `transforms` with the world matrices, then walks the objects in pre-order and calls the Spawner once
per component row, in the order the Spawner declares its functions. A function's name must be a component of the set or
a built-in one (a compile error otherwise). The first error a function returns stops the walk. It allocates nothing.

`Placed` carries the object's index, parent, key, world matrix, `active` flag and `origin`: `(scene id, key)`, the pair a
row keeps so that a save or a hot reload can find its object again. A switched-off object, and everything below it, is
still spawned, with `active = false`: the game decides what that means.

## Hot reload

A scene is a blob asset, so the host's asset reload watches it like any other (`Reload.watchBlob(gk_scene.Scene, id,
.scene)`; `Scene.load` is the hook it calls). The slot then holds the new scene. The old view stays readable until the
next reload, so the game diffs in `Options.on_reload`, when `report.changes` lists the scene's id, and keeps the new
view for the next time:

```zig
fn onReload(userdata: ?*anyopaque, report: *const host.asset_reload.Report) void {
    const g: *Game = @ptrCast(@alignCast(userdata.?));
    for (report.changes) |c| if (c.id == ids.Scene.beacon_gate.id()) {
        const changes = gk_scene.diff(g.spawned, g.slot.*, scene_types.components, &g.change_buf) catch unreachable;
        g.patch(changes);
        g.spawned = g.slot.*;
    };
}
```

`gk_scene.diff(old, new, set, out)` lists what changed by key, in ascending key order:

| `Change` | Meaning |
|---|---|
| `old == null` | Added |
| `new == null` | Removed |
| `moved` | The local transform changed, on the object or on an ancestor |
| `changed` | A component row holds another value, or a component was added or removed |
| `switched` | `active` changed, on the object or on an ancestor |

`set` is the game's component set. Object references in its components are compared by their target's key, so an
added object that shifts indices changes nothing, and a reference that now points at another object is `changed` even
when the index is the same. References in components outside `set` are compared by index. The descendants of a moved or
switched object are listed with the same flag, since their world transform or effective `active` may differ.
`out.len >= old.len() + new.len()` is always enough.

After a reload, run `worldTransforms` again on the new scene before placing or drawing: the old matrices belong to the
old scene's indices. Then the game picks one of two patterns:

- **Respawn.** Despawn every row whose `origin.scene` is the scene and `instantiate` it again. Simplest, and right for
  content without run-time state (props, lights, decoration).
- **Patch.** Walk the diff: despawn the rows of removed keys, spawn added ones, re-place rows whose key is `moved` or
  `switched`, and respawn only the `changed` ones. Rows with state (health, timers) keep it.

`host.scene.Draw` needs neither: it re-resolves its assets on the first `append` after the content hash changed.

## Drawing a scene (`host.scene.Draw`)

`host.scene.Draw` turns the built-in components into rows for the existing renderers:

```zig
var draw = try host.scene.Draw.init(gpa, scene, .{ .ctx = &meshes, .mesh = Meshes.resolve }, &missing);
defer draw.deinit();

// Each frame, into caller buffers (`.initBuffer`), allocating nothing:
out.clear();
try draw.append(scene, transforms, &out);
// out.instances -> Scene3d.instances, out.lights -> Scene3d.lights, out.billboards -> Scene3d.billboards
```

| Component | Row |
|---|---|
| `mesh` | `gpu.Instance3d` at the object's world matrix, with the material overrides; `cast_shadow = false` casts nothing |
| `light` | `gpu.Light3d` at the object's position, shining along its forward axis (-Z); the colour bytes are sRGB, as a colour picker gives them, decoded to linear; the angles are half angles in degrees |
| `sprite` with `billboard` | `gpu.Billboard3d` card, its size times the object's world scale |
| `sprite` | `host.scene.Sprite`, a flat sprite with its world matrix, for the game's 2D layer |
| `particles` | `host.scene.Emitter`: the game plays the effect in its `particles.System` and moves it to `position` |

The `Resolver` maps asset ids to what the game loaded (a drawer mesh, a texture region, an effect handle). `init` fails
with `error.MissingAsset` and names the id and component when one resolves to nothing. After a reload, `append` resolves
again; a failure draws nothing and `append` returns that error again until the scene changes. Pass `append` the
transforms of the scene it is given. Objects that are switched off, or below one, draw nothing. `zig build scene-demo` (host) draws resss04's landmarks fixture this way.

