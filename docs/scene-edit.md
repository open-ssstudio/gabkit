# Scene editor

`scene-edit` is the desktop GabKit tool for previewing glTF assets and arranging an in-memory scene. It uses the game 3D drawer inside a GabKit UI viewport.

```sh
zig build scene-edit -- --root /path/to/models
zig build scene-edit -- --root /path/to/models --root /path/to/props --mode 2d
zig build scene-edit -- --root /path/to/models --check script.zon --shot out.png
```

You can also run the same step from `host/` with paths relative to that directory. Each `--root` adds a folder tree. Click a `.glb` or `.gltf` to preview it. **Place** adds it at the origin. Drag a file to the viewport to place it on the grid plane. **Return to scene** restores the scene camera after a preview. A skinned asset has a clip dropdown and Play/Pause in the inspector. Placing a previewed asset carries its playback into the new object.

The asset baker runs in-process when a root is first used. It honours folder defaults and file-specific `<file>.import.zon` settings. Use `--cache DIR` to choose the bake cache and pack directory. It defaults to `$XDG_CACHE_HOME/gabkit/scene-edit` or `$HOME/.cache/gabkit/scene-edit`. A root is indexed on launch, then the first preview verifies or populates its bake cache. Asset edits on disk are picked up on the next launch. An invalid mesh or texture fails its root's bake and reports the source in the console.

## Controls

| Action | Input |
|---|---|
| Pick an object or clear the selection | Click a mesh or empty viewport space |
| Orbit in 3D | Right drag or Alt + left drag |
| Pan | Middle drag or Shift + right drag. In 2D, right drag or Alt + left drag also pans |
| Zoom toward the pointer | Wheel over the viewport |
| Front, side, top ortho | Numpad 1, 3, 7 or toolbar buttons |
| Return to perspective | **Perspective** or start orbiting |
| Frame selection, preview, or all objects if unselected | F |
| Move, rotate, scale | W, E, R or toolbar buttons |
| Change gizmo basis | **World / Local** |
| Snap | Toggle **Snap** and set the adjacent move (metres), rotate (degrees), and scale (fraction) steps |
| Rename, duplicate, delete | Hierarchy buttons or F2, Ctrl+D, Delete |
| Reparent | Drag a hierarchy row into another object or the Scene row. Local TRS is preserved |
| Undo and redo | Ctrl+Z and Ctrl+Shift+Z, or toolbar buttons |

In the inspector, drag a numeric field to scrub or click it to type. Rotation fields display Euler XYZ degrees and store a quaternion. The gizmo also edits local TRS through the parent transform. World-axis scaling projects onto local axes so the model can stay in TRS form. In 2D, the viewport looks down -Z, move and scale use the XY axes, and rotation uses Z.

## Preview resss04 and KayKit

From the GabKit root, export resss04's art to the local artifact directory and open the models.

```sh
node /home/gabins/ws/resss04/tools/cw-export/export.mjs "$PWD/host/artifacts/se1/resss04-art"
zig build scene-edit -- --root host/artifacts/se1/resss04-art
```

Open the KayKit dungeon GLBs in place. The editor can use embedded PNG and JPEG images from GLB buffer views.

```sh
zig build scene-edit -- --root /home/gabins/ws/resss04/art/vendor/kaykit-dungeon-remastered/addons/kaykit_dungeon_remastered/Assets/gltf
```

## Agent control

`--check SCRIPT` runs a host agent script headless. `--shot FILE` captures a PNG headless and exits. Combine them to capture the final script state. A relative shot from a script resolves under `--gk-out` if supplied. The installed Debug tool also accepts `--gk-listen` for live control.

| Command | Argument |
|---|---|
| `select_path` | Slash-separated hierarchy path, numeric ID, or empty to clear |
| `preview_asset` | Root-relative asset path, or the canonical absolute path when roots overlap |
| `place_asset` | ZON object with `.path` and optional `.position = .{ x, y, z }` |
| `set_transform` | ZON object with optional `.position`, `.rotation` in Euler degrees, and `.scale` |
| `undo`, `redo`, `frame`, `pause_clip` | Empty |
| `play_clip` | Clip name, or empty to resume |
| `drag_handle` | ZON object with `.handle` and `.amount` in world units, degrees, or scale fraction. Optional `.second` for plane moves |

Live `get scene` returns the model as JSON, `get selection` returns the selected object, and `get handles` returns visible handle targets in drawable pixels. The smoke script uses projected handle positions and the same pointer handlers as the window.

```sh
cd host
zig build test-scene-edit-agent
zig build scene-edit-fixtures
zig build scene-edit -- --root zig-out/scene-edit-fixtures --check tools/scene-edit/smoke.zon
```

SE1 provides model preview and mesh editing in memory. Scene and prefab persistence, runtime loading, and sprite editing are later milestones.
