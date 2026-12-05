# Kit components, states and galleries

Read this when you write the pieces a screen repeats. A board is made of a few kinds of piece used many times. Build each
once, as a component, and let the screens use it.

## One component per repeated piece

- Walk the board and list every piece that appears twice or more: a button, a slot, a card, a bar, a chip, a currency pill,
  a tab. Each is one `.ui.zon` component (`.kind = .component`, a name such as `Kit/Slot`). A screen uses it with
  `.instance = "Kit/Slot"` and overrides what differs (`.overrides = .{ .@"Level.text" = ... }`).
- A piece that appears once stays inside its screen. Do not make a component for it "in case".
- **Variants are state categories, not copies.** `Kit/Slot` with `.states = .{ .look = .{ .blue = ..., .red = ... } }` and
  `.state = .{ .look = "blue" }` on the instance. A look that changes a tint, a texture or a visibility is a state. A look that
  changes the structure (a different set of children) is a second component that `.extends` the first.
- Name the exposed parts a screen sets (`.exposes = .{ .label = "Label.text" }`), so the screen does not reach into the
  component's tree. The game sets text and fill through the generated typed handles.
- **Textures by shape, not by colour.** One `white.png` for every flat colour, tinted per node. One nine-slice frame per look
  (line colour, fill, radius): `gkzon.frame_texture`. The `slot_blue` and `slot_red` of a board are two frames only because
  their line colour is in the texture; a tinted white frame cannot tint line and fill apart. Never one texture per size.
- Keep the **component's size in the component** and the **position in the screen**: a `Kit/Slot` is 66 wide; the screen
  places it with a row, an anchor or an offset.

## A gallery per component

A component you cannot see alone is a component you cannot check. For each component write a gallery screen
(`Gallery/Slot`) that shows every look and size side by side, built by the same generator, and render it:

```sh
ui-shot run.uib Gallery/Slot 600 200 slot.png fonts
```

Look at the PNG. A wrong border, a stretched corner and a tint that does not reach the frame show here, in one small picture,
and not as a diff in a screen that has twenty parts. Keep the galleries in the game's shot gate if it has one
(`docs/shot-gate.md`), so a later change to the kit shows up as a diff there.

## Building the kit

1. Make the textures the kit needs (`frame_texture`, `solid_texture`, the game's art).
2. Write each component with the generator, with its states and exposes.
3. Write its gallery, render it, look, fix.
4. Only then build the screens from the components, and run the rectangle diff on them.

A screen that uses a kit component compares as fast as one that does not: `--rects` lists the component's nodes under the
instance's path (`Slot1/Level`; the screen's root name is not in a path). A component's inner names are part of the game's code. Rename them only with the game.

## Lists that change at run time

A list the game fills (the weapons the player owns, the inventory) is not a loop in the generator. Write the item as a
component, and the game calls `reserve(&screen, n)` once and `add(&screen, parent)` per item (docs/ui-stack.md, section 2).
The board's repeated items then show the **component**, and the generator writes the list's container and, for the check, a
fixed number of items in the screen so the diff has something to compare. Do not ship the fixed items if the game adds them.

## What to leave to the game

The generator writes structure and static look. It does not write numbers the game computes (a bar's fill, a counter, a
cooldown). Leave the fill at the board's value so the diff passes, and let the game write the real one through `.set(...)`.
