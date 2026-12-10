# Scene editor

`scene-edit` is the desktop GabKit tool for previewing glTF assets and arranging an in-memory scene. It uses the game 3D drawer inside a GabKit UI viewport.

```sh
zig build scene-edit -- --root /path/to/models
zig build scene-edit -- --root /path/to/models --root /path/to/props --mode 2d
zig build scene-edit -- --root /path/to/models --check script.zon --shot out.png
```

You can also run the same step from `host/` with paths relative to that directory. Each `--root` adds a folder tree. Click a `.glb` or `.gltf` to preview it. **Place** adds it at the origin. Drag a file to the viewport to place it on the grid plane. **Return to scene** restores the scene camera after a preview. A skinned asset has a clip dropdown and Play/Pause in the inspector. Placing a previewed asset carries its playback into the new object.

The asset browser indexes the roots at launch. Opening a mesh runs the baker in-process for that file and its referenced textures, with folder defaults and file-specific `<file>.import.zon` settings. The next open checks the source, its settings, and its dependencies for edits. A failed bake reports its diagnostic in the console and retries when the source, a referenced texture, or their import settings change, or when you click **Reload**. Each root shares one on-disk cache of baked objects, and loaded meshes share GPU textures with matching IDs and payloads. Bake settings and baker changes can leave old cache objects on disk. The cache identity hashes a Debug executable
that links the same single-mesh bake and embedded-image paths as the editor. A changed asset is used for new previews and placements. Existing scene objects keep the version they were placed with. Use `--cache DIR` to choose the bake cache directory. It defaults to `$XDG_CACHE_HOME/gabkit/scene-edit` or `$HOME/.cache/gabkit/scene-edit`.

## Scene files

`--scene FILE.scene.zon` (or the `open_scene` command) opens a scene file of an asset root ([scene.md](scene.md)). The
editor bakes it, shows every object of the expanded scene with its meshes, and edits the file itself:

```sh
zig build scene-edit -- --root tests/fixtures/scene-project/assets --scene tests/fixtures/scene-project/assets/landmarks/beacon_gate.scene.zon
gk-scene --root assets exec --cmd 'open_scene {"path":"assets/levels/room.scene.zon"}' --cmd 'set_field {"ref":"Marker","field":"light.range","value":"4"}'
```

- **Editable:** the transform, `active`, `exported` and the component fields of the file's own objects, including an
  instance's own transform and fields. `set_transform` (and the gizmo) writes `.position`, `.rotation` (Euler degrees)
  and `.scale` and drops a field that is back at its default. `set_field` takes the value as one ZON expression
  (`"field":"light.color","value":".{ 255, 90, 24 }"`; anything more is `invalid_arg`); `clear_field` removes a field or, with a bare component name,
  the component.
- **Read-only:** what an instance or a variant's base brings in (`read_only`); edit it in its own file. Prefab mode,
  which edits an instance's prefab in place, is 0.4.0. Adding, renaming, reparenting and deleting objects in a file is
  not built yet: Place, Rename, Duplicate and Delete are greyed out, a drop does nothing, and the commands return
  `not_in_scene_file`.
- **Save:** every edit is one splice of the file text through the same ZON editor as the UI editor, so comments and
  formatting stay. The file is written atomically and baked again; a value the bake rejects puts the old text back
  (`bake_rejected`) and `document` lists the diagnostics. A game running with asset hot reload picks the new bake up.
- **Undo:** `undo` and `redo` step through the file's own edits as text. A file changed by another program is never
  overwritten (`changed_on_disk`): `reload` reads it again and clears the undo history.
- **Game components:** the editor bakes with the built-in components only. Pass `--scene-baker EXE`, the game's
  `gk-asset-bake` built with its scene components, so scenes with game components open; the editor runs its
  `scene outline` for each bake.

`document` returns the open file: its objects (`id`, `path`, `origin`, `editable`, transform, components), the undo and
redo depth and the bake's diagnostics. A mesh draws when its asset is a glTF file of the scene's root.

## Controls

| Action | Input |
|---|---|
| Pick an object or clear the selection | Click a mesh or empty viewport space |
| Orbit in 3D | Right drag or Alt + left drag |
| Pan | Middle drag or Shift + right drag. In 2D, right drag or Alt + left drag also pans |
| Zoom toward the pointer | Wheel over the viewport |
| Front, side, top ortho | Numpad 1, 3, 7 or toolbar buttons in 3D mode |
| Return to perspective | **Perspective** or start orbiting |
| Frame selection, preview, or all objects if unselected | F |
| Move, rotate, scale | W, E, R or toolbar buttons |
| Change gizmo basis | **World / Local** |
| Snap | Toggle **Snap** and set the adjacent move (metres), rotate (degrees), and scale (fraction) steps |
| Rename, duplicate, delete | Hierarchy buttons or F2, Ctrl+D, Delete |
| Reparent | Drag a hierarchy row into another object or the Scene row. Local TRS is preserved |
| Undo and redo | Ctrl+Z and Ctrl+Shift+Z, or toolbar buttons |
| Run a command | Ctrl+P, type a command name or abbreviation, use Up/Down to choose a match, and press Enter |

In the inspector, drag a numeric field to scrub or click it to type. Rotation fields keep each object’s edited Euler XYZ degrees and store a quaternion. Undo, redo and duplicate carry the stored angles with the transform. Agent Euler edits store the supplied angles, and a gizmo rotation derives new angles from the result. The gizmo also edits local TRS through the parent transform. World-axis scaling projects onto local axes so the model can stay in TRS form. In 2D, the viewport looks down -Z, move and scale use the XY axes, and rotation uses Z.

## Preview resss04 and KayKit

From the GabKit root, set `RESSS04` to the resss04 checkout and export its art to the local artifact directory.

```sh
node "$RESSS04/tools/cw-export/export.mjs" "$PWD/host/artifacts/se1/resss04-art"
zig build scene-edit -- --root host/artifacts/se1/resss04-art
```

Open the KayKit dungeon GLBs in place. The editor can use embedded PNG and JPEG images from GLB buffer views.

```sh
zig build scene-edit -- --root "$RESSS04/art/vendor/kaykit-dungeon-remastered/addons/kaykit_dungeon_remastered/Assets/gltf"
```

## Agents

Build `gk-scene` from the GabKit root. It installs the same executable as `scene-edit` under a second name in
`host/zig-out/bin`. On Linux the CLI uses the host's SDL offscreen video driver and the SDL GPU drawer. It runs with
`DISPLAY` and `WAYLAND_DISPLAY` unset and defaults to lavapipe when no Vulkan driver was selected. Rendering uses a
fixed 60 Hz step by default. The `assets`, `inspect` and `bake` CLI commands use the catalog and baker directly and
run without initializing a GPU. Specify `--gk-fixed-step HZ` before the subcommand to change it.

```sh
zig build gk-scene
export PATH="$PWD/host/zig-out/bin:$PATH"
gk-scene help
gk-scene help set_transform
```

The CLI, the GUI command palette, host scripts, and live calls use the same command names. Arguments are JSON objects.
Some commands accept a single bare reference or path. Resolve objects by `#id`, an absolute hierarchy path such as
`/Tower/Lantern`, or a unique name such as `Lantern`. If multiple objects share a name or path, use `#id`. Transforms
use local translation, Euler XYZ degrees or a quaternion in XYZW order, and local scale. If a `set_transform`
supplies both `rotation` and `quaternion`, they must describe the same rotation. Either quaternion sign is accepted.
`open_root` takes a directory path and indexes its tree. Opening a glTF by absolute path when it is outside the
catalog also indexes its entire parent tree. Recordings and history exports reopen discovered roots with
`open_root` to preserve root indices and relative asset references. `bake` warms a directory's cache.

Each command prints a JSON reply of the form `{"ok":true,"result":…}` or
`{"ok":false,"error":"…","code":"…","hint":"…"}`. `exec` prints one reply per command and stops on the
first failure. The CLI sends diagnostics to stderr. Large live queries can page through `scene`, `assets`, and `history` using
`{"limit":30,"offset":0}` and the returned `next_offset`. The scene reply uses arrays inside both `transform` and
`world_transform`: `translation` and `scale` are XYZ, and `rotation` is XYZW. It also includes the world matrix
and indicates whether the world TRS represents that matrix without shear. Exit codes are 0 for success, 1 for usage, 2 for a command error,
and 3 for a bake or I/O failure. `run SCRIPT.zon` runs a host agent script with its expectations and returns the final
`scene` reply.

### resss04 transcript

Set `RESSS04` to the checkout. From the GabKit root, export the art if needed, list the assets, and then inspect the
hero's clips and render a three-pose contact sheet.

```sh
ART="$PWD/host/artifacts/se1/resss04-art"
OUT="$PWD/host/artifacts/se1a"
mkdir -p "$OUT"
test -f "$ART/characters/hero.glb" || node "$RESSS04/tools/cw-export/export.mjs" "$ART"

gk-scene --cache "$OUT/cache" assets "$ART" | jq '.result.files | length'
gk-scene --cache "$OUT/cache" --root "$ART" inspect characters/hero.glb | jq '.result.clips'
gk-scene --cache "$OUT/cache" --gk-out "$OUT" --root "$ART" turntable characters/hero.glb --views 8 --clip walk \
  --times 0,0.25,0.5 --shot hero-turntable.png
```

Place and frame five props in one session. The final shot uses the isometric camera and a 960 by 540 output size.
The recording collects the commands that changed the session, including startup mode and roots. Replay it on a fresh
scene and compare the final scene replies.

```sh
gk-scene --cache "$OUT/cache" --gk-out "$OUT" --root "$ART" --record "$OUT/props.zon" exec \
  --cmd 'place_asset {"path":"props/cw_brazier.glb","position":[-1.5,0,0]}' \
  --cmd 'place_asset {"path":"props/cw_charred_tree.glb","position":[1.5,0,-1.4]}' \
  --cmd 'place_asset {"path":"props/cw_bones.glb","position":[0.65,0,0.95]}' \
  --cmd 'place_asset {"path":"props/cw_basalt.glb","position":[-0.7,0,-1.5]}' \
  --cmd 'place_asset {"path":"props/cw_ash.glb","position":[0,0,-0.25]}' \
  --cmd 'select_path' --cmd 'frame' \
  --cmd 'shot {"path":"five-props.png","camera":{"preset":"iso"},"size":[960,540]}' \
  --cmd scene > "$OUT/props.ndjson"
tail -n 1 "$OUT/props.ndjson" > "$OUT/props-scene.json"
gk-scene --cache "$OUT/cache" run "$OUT/props.zon" > "$OUT/props-replayed.json"
cmp "$OUT/props-scene.json" "$OUT/props-replayed.json"
jq '.result.objects[] | [.id,.path]' "$OUT/props-scene.json"
```

Use `gk-scene --cache "$OUT/cache" bake "$ART"` to warm a root and `gk-scene --cache "$OUT/cache" --gk-out "$OUT" --root "$ART" preview characters/hero.glb --clip walk --t 0.25
--camera front --shot hero.png` to sample a single pose. Cameras can also be specified as
`{"yaw":45,"pitch":30,"distance":6}` in degrees and world units or as
`{"eye":[4,3,5],"target":[0,0,0]}`. `isolate` hides everything except the addressed object. Call `isolate` with no
reference to clear isolation, or `show` with no reference to clear isolation and per-object visibility changes.

### Record, replay and drive the window

Launch `zig build scene-edit -- --cache "$OUT/cache" --root "$ART" --record "$OUT/session.zon"`, perform actions, then close the editor to
write the recording. Dragging a gizmo or scrubbing an inspector transform records one committed transform command.
Replay with `gk-scene --cache "$OUT/cache" run "$OUT/session.zon"`. To export only the active undo stack use `history --script` in
`exec`, or call `history` over live control with `{"script":true}` and write the reply's `.result.script` as text. Pass a
`path` with `script:true` to have the editor write a large history export directly to a file.
Recordings are host agent scripts with semantic `.call` steps and the elapsed animation ticks. They reference the
original asset roots by absolute path. The first step checks the editor command set version and fixed-step rate.
If you record with a custom `--gk-fixed-step`, replay with the same flag value. Legacy scripts without a recording
header use the rate of the current session. History exports also check the command set version. They omit the
fixed-step rate because they contain no animation waits.

The scene commands `shot`, `turntable` and `history` write relative to `--gk-out`, or to the current directory by
default. The editor resolves the output directory at startup, so `--gk-out` can itself be a symbolic link.
Use relative file paths without a trailing separator, final `.`, parent-directory components, or symbolic links below
the output directory. History exports open each destination directory without following symbolic links, then replace
the file atomically.

PNG writes use SDL's path-based encoder. A local process that swaps a checked path before the encoder opens it can
redirect the write, and an existing hardlink can expose the write through another path. The loopback, token-gated
editor is a development tool that runs with the user's own filesystem permissions and trust.

Each `reserve_ids` call can skip up to 4096 IDs. History exports split larger gaps into consecutive calls.

For live control, start the Debug editor with `--gk-listen` and build `gk-ctl` in `host/`. Pass `--gk-out` to
the editor and `--dir` to the client to set a shared discovery directory.

```sh
gk-ctl help place_asset
gk-ctl call place_asset --json '{"path":"props/cw_brazier.glb"}'
gk-ctl call object --json '{"ref":"#1"}'
gk-ctl call scene
```

`--check SCRIPT` also accepts legacy SE1 ZON command arguments. A host script can inspect a projected gizmo handle
through `screen_pos` or use pointer targets such as `handles/x` and `handles/x/0.5` to drag through the normal input
path. Move amounts are world units, rotation amounts are degrees, and scale amounts are fractions.

```sh
cd host
zig build test-scene-cli test-scene-edit-agent
```

SE1 provides model preview and mesh editing in memory. Scene and prefab persistence, runtime loading, and sprite editing are later milestones.
