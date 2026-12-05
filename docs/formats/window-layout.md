# Window layout file (`devtools-windows.json`)

The layout of the floating windows of GabKit UI's `Window` control (`window.Set.write` and `parse`, `ui/src/controls/window.zig`).
The dev tools keep it as `devtools-windows.json` beside the overrides file ([devtools.md](../devtools.md#shell-and-floating-windows)).
The control does no file I/O: the owner stores the bytes, writing the file atomically. The current version is 3. A reader
accepts versions 2 and 3 and nothing else.

## Version 3

One JSON object:

```json
{"version":3,"customized":true,"idle_fade":1.00,"dock_sizes":[320,320,240],"windows":[
 {"name":"tunables","x":0,"y":52,"w":320,"h":566,"collapsed":false,"z":1,"visible":true,"opacity":1.00,
  "dock":"left","group":0,"active":true,"slot":0}]}
```

| Field | Meaning | Range, when read |
|---|---|---|
| `version` | The format version | 2 or 3, else the file is not a layout |
| `customized` | The user arranged the layout, so the owner stops recomputing its first-run layout | bool |
| `idle_fade` | Opacity factor of windows the pointer is not over | 0.1 to 1 |
| `dock_sizes` | How far the left and right columns reach in, and how tall the bottom strip is, canvas pixels | 0 to 100000, then at most half the width (columns) or 60% of the height (strip) of the bounds |
| `windows` | One entry per window, matched by name | at most 16 entries |

Per window:

| Field | Meaning | Range, when read |
|---|---|---|
| `name` | The window's key: letters, digits and underscores | an unknown name is skipped |
| `x`, `y`, `w`, `h` | The expanded rectangle, canvas pixels | -100000 to 100000, then clamped into the bounds at the window's minimum size; a non-finite value keeps the default |
| `collapsed` | Folded to its title bar | bool |
| `z` | Stacking order, low first | 0 to 60000; the values are ranked 1..n again after a read, so only their order carries over |
| `visible` | Open in the layout | bool |
| `opacity` | The window's own transparency | 0.1 to 1 |
| `dock` | `float`, `left`, `right` or `bottom` | an unknown name reads as `float` |
| `slot` | The order among the units of one edge, low first | 0 to 255 |
| `group` | 0 for none; windows with the same nonzero number are the tabs of one frame | 0 to 255 |
| `active` | The shown tab of a group | bool |

A field that is absent keeps the window's default, and an unknown field is ignored. A field of the wrong type makes the
whole file not a layout. Names the reader does not know are skipped, so a window the game no longer registers does
no harm, and a window the file does not name keeps its default (a game's own window starts closed at its first-run place).
A name that appears twice takes the later entry's fields over the earlier one's.

## Version 2

The same object with version 2, no `dock_sizes` and none of `dock`, `group`, `active` and `slot`. A version-2 file reads
as an all-floating layout; those fields are ignored if a hand-edited file has them. The next change writes version 3.

## Limits

- At most 6 KiB (`Set.max_file_bytes`) and 16 windows are read. A larger file, a file with more entries, bytes that are not
  JSON of this shape, or another version change nothing and return `error.NotALayout`. The owner logs one warning and keeps
  the file until the user resets the layout.
- `write` needs `128 + 256 * windows` bytes at most (`Set.writeBound`).

## Group repair

After a read the groups are made sound, whatever the file says:

- A window that is not `visible` is not in a group.
- A group with a single window is dissolved.
- A group has exactly one `active` window: with none, its first window; with several, its first active one.
- The windows of a group take the rectangle, fold, dock and slot of the shown one.
- Docked windows are laid out again from `dock`, `slot` and `dock_sizes`, so their saved rectangle is not used. The left
  and right columns together leave the game at least a quarter of the width or 160 px, narrowing below the windows' minimum
  width when they must.
