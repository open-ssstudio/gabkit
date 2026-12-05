---
name: mockup-to-gk-ui
description: Use when turning a design mockup (a Claude Design board, a .dc.html page, an HTML/CSS mockup, a PNG board) into GabKit UI screens (`.ui.zon`), when a GabKit screen does not match its mockup (wrong sizes, shifted panels, text that wraps differently, stretched frames), or when setting up a game's screen generator, its kit components, or the check that proves a screen matches its board (`ui-shot --rects`, board.mjs, rectdiff.py).
---

# Mockup to GabKit UI

A mockup is a picture of what the screen should look like. The `.ui.zon` file is the real thing. This skill turns one into the
other with a **measured loop**: render the board, write the screen from a script, render the screen, and compare the
**rectangles** of the named parts. A clean bake proves nothing visual. A pixel diff alone is noisy, because text renders
differently in a browser and in GabKit. The rectangle diff is the pass or fail check. The side-by-side picture is for your eyes.

There is no HTML importer, on purpose. You read the board, you write the screen. The tools only measure.

## What you need

- `node` and Chrome or Chromium (`google-chrome`, `chromium`, or the Playwright cache; `--chrome PATH` or `GK_CHROME` to choose).
  `tools/board.mjs` needs no npm package, runs Chrome with its sandbox on and the network blocked, and takes the screenshot and the rectangles in one run. A `chrome-headless-shell` binary (Playwright cache) is used when found: it has an exact viewport. If no browser is found it stops with a message: say so, do not guess a layout.
- `python3` with Pillow for `gkzon.py` textures and the side-by-side sheet (`uv run --with pillow script.py` works).
- GabKit's `ui-bake` and `ui-shot`: `cd ui && zig build` in a GabKit checkout, or the game's own `zig build` steps. `ui-shot`
  needs the raylib renderer (`-Drenderer=true`, on by default when `ui/` is the root package).
- The skill's files are under `.agents/skills/mockup-to-gk-ui/`: `tools/board.mjs`, `tools/gkzon.py`, `tools/rectdiff.py`,
  `example/board.html` with `example/example-screen.py` (a small board and the generator that matches it, rectangles inside 2 px: copy the pattern, not the content), and [reference/kit.md](reference/kit.md) for components.

Read the `gabkit` skill's [reference/ui.md](../gabkit/reference/ui.md) first if you have not written a `.ui.zon` before, and
`docs/ui-stack.md` sections 3, 4 and 5 for the format, layout and text.

## The loop

1. **Name the board.** Every part of the board you want to place exactly carries `data-gk="Path"` in its HTML, where `Path`
   is the node path in the screen (see Naming). A Claude Design prompt that works: "Add a `data-gk` attribute to every
   container, panel, bar, button and text, with a short PascalCase name; nest the names as the elements nest, joined by `/`
   (`data-gk="Panel/Head/Title"`). Repeated items are named `S1`, `S2`." If the board has no names, use `--select
   Path=CSS` rules, or add the attributes to a **copy** of the board. Never edit the designer's file.
2. **Render the board** at its design size, in the game's font, with its rectangles:

   ```sh
   node .agents/skills/mockup-to-gk-ui/tools/board.mjs design/Board.html --size 640x360 --out artifacts/ref/status \
     --style "@font-face{font-family:GK;src:url(file:///abs/path/NotoSans.ttf)} *{font-family:GK !important;font-weight:400 !important;letter-spacing:0 !important} img{display:none}" \
     --select 'Panel/Slots/S1=[data-gk="Panel/Slots"] > :first-child'
   ```

   It writes `board.png` and `rects.json` (`{"size", "nodes": {"Path": [x, y, w, h]}}`, board pixels, from the root's top-left;
   `--root CSS` makes that element the board: it is moved to the top-left, so the picture and the rectangles start at its corner).
   The page is a box of exactly `--size` (absolute `right:` and `bottom:` count from it), so `vw` and `vh` units still see the
   browser's own viewport: avoid them. The board must render the same every time (no random data, no animation); the probe runs
   after `--wait` ms (default 500) of page time. Local files outside the board's folder are not readable unless `--allow-file-access`. A `.dc.html` board needs the design runtime (`./support.js`) to expand `sc-for`,
   `sc-if` and `{{ }}`: when it is not next to the board, give one with `--support`. **The network is blocked** (`--proxy-server`
   to nowhere), so web fonts and remote images do not load; `--net` allows it, only when you trust the board. Fonts must come
   from local files: the `--style` above swaps in a font file GabKit can also draw (a `.ttf`; the game's bundled fonts are
   `.ttf.zst`, decompress with `zstd -d`), so the text widths compare. Look at `board.png` before going on.
3. **Inventory the pieces.** List what repeats (buttons, slots, bars, cards, chips). Each is one component
   ([reference/kit.md](reference/kit.md)). List the textures by **shape**, not by colour. Icons and art come from the game's
   art pipeline; the board only tells you where they sit.
4. **Write the screen from a script**, not by hand: one generator per game (`tools/write_screens.py` style), built on
   `tools/gkzon.py`. Mirror the board's DOM nesting 1:1: a flex column is a `.column`, a flex row a `.row`, an absolutely
   positioned element a free-layout child with an anchor. Use the table below. A small screen may be hand-written.
5. **Bake and render** at the board's size:

   ```sh
   ui-bake ui/ -o run.uib --fonts ui/fonts.zon
   ui-shot run.uib Sample 640 360 sample.png fonts --assets ui --rects sample.rects.json
   ```

   or `cd ui && zig build shot -- ...` with the same arguments. `fonts` is the font asset root (the folder the font map's
   files are relative to). `--assets` is the folder the textures (`tex/...`) are in, if it is not the `.uib`'s own. Do not
   pass `--verify` to `ui-bake` for generated files: it demands the editor's canonical formatting. `--rects` writes `{"size", "scale", "nodes": {"Path": [x, y, w, h]}}` in shot pixels.
6. **Compare**:

   ```sh
   python3 .agents/skills/mockup-to-gk-ui/tools/rectdiff.py artifacts/ref/sample.rects.json sample.rects.json --tol 2 \
     --sheet sample-sheet.png --board-png artifacts/ref/status/board.png --shot-png sample.png
   ```

   It lists every shared path whose x, y, right edge or bottom edge is off by more than `--tol` pixels, worst first, then
   the names only one side has. `--only Prefix/` and `--ignore Prefix/` narrow it. **Look at the sheet** (board left, shot
   right, the off nodes outlined): the numbers say how far, the picture says whether it matters.
7. **Fix the measured cause**, in the generator, and loop from step 5. A hand-tuned pixel constant gets a comment naming the
   CSS it stands in for. Stop when the diff is empty at the tolerance, or the remaining entries are explained in a comment
   (text height, a missing icon). Report what you did not convert.

`ui-shot` renders with raylib: no soft masks, no materials, no sharp filter. Rectangles do not depend on that. For the
real look, shot the screen in the game's host (`gk-ctl shot`, `docs/shot-gate.md`).

## Canvas and scaler

Author the screen at the **board's size** and render the board at that size, so one board pixel is one canvas pixel and the
rectangles compare directly. Set `.canvas` to it. The scaler decides what other aspect ratios do:

| Game | `.scaler` |
|---|---|
| portrait phone, whole screen always visible | `.scale_with_screen_size = .{ .screen_match_mode = .expand }` |
| portrait phone, height always fits | `.scale_with_screen_size = .{ .match = 1 }` |
| landscape PC, fixed 16:9 reference | `.scale_with_screen_size = .{ .screen_match_mode = .expand }` |

Anchor every part to the edge or corner it belongs to (`right:`, `bottom:`, `margin-left: auto` on the board). A panel placed
as an offset from the top-left drifts off its edge on another ratio. Full-screen art goes on a direct child of the root with
`.ignore_safe_area = true`. Check the screen at 9:16 and a tall 9:21 phone with `--scaler`, `--safe` and other sizes, and with
`--reference W,H` when the shot is not at the canvas size. A shot at another size than the board still has rects in shot
pixels: compare at the board's size.

## CSS to `.ui.zon`

| Board CSS | GabKit |
|---|---|
| `display: flex; flex-direction: column` + `gap` | `.layout = .{ .column = .{ .gap = G } }` |
| `display: flex` (row) + `gap` | `.layout = .{ .row = .{ .gap = G } }` |
| `justify-content: center / flex-end / space-between` | `.align_main = .center / .end / .space_between` |
| `align-items: center / flex-end / stretch` | `.align_cross = .center / .end / .stretch` |
| `flex: 1`, `flex-grow: 1` | `.size = .{ .w = .fill }` (or `.h`); `.{ .fill = 2 }` for weight 2 |
| `width: auto`, `height: auto`, content-sized | `.fit` (or `.{ .fit = N }` to add N pixels) |
| `width: 100%` | `.fill` in a stack; `.{ .percent = 100 }` of the parent's content box |
| `width: 62%` (a bar's fill) | `.{ .percent = 62 }` on a child of a track with the CSS border as `.padding` |
| `calc(100% - 56px)` | `.{ .parent = -56 }` |
| `padding: Y X` | `.padding = .{ X, Y }`. **A CSS border adds to the padding**: `border 2` + `padding 14 16` is `.padding = .{ 18, 16 }` |
| `box-sizing: content-box` with a border | the node is `content + 2 * border` wide: write the outer size |
| `position: absolute; left: L; top: T` | child of a free-layout node: `.offset = .{ L, T }` (default anchor `.top_start`) |
| `right: R`, `bottom: B` | `.anchor = .top_end` / `.bottom_start` / `.bottom_end`, `.pivot` to match (`.{ 1, 0 }` for `.top_end`), `.offset = .{ -R, T }` or `.{ L, -B }`: a negative offset moves inward from the right or bottom edge. `gkzon.anchored` writes the anchor and pivot |
| `left: 0; right: 0` | `.size = .{ .w = .fill }` on a free child; or `.anchor = .stretch` |
| `margin-left: auto` in a row | give the siblings `.align_main = .space_between`, or anchor the node `.end` |
| `margin-top: N` in a stack | a spacer node of height N, or `.offset` on the child |
| `min-width`, `max-width` | `.min = .{ .w = N }`, `.max = .{ .w = N }` |
| `overflow: hidden` | `.clip = true` (a rectangle clip). A rounded or shaped clip: `.mask = true` with a nine-slice or sprite shape |
| `border: Npx solid C; border-radius: R; background: B` | one **nine-slice** texture drawn by `gkzon.frame_texture`: `.nine = .{ .tex, .border = N + R }`, stretched by the node. The border is in the texture, one texture per look |
| `border-image: url(t) S fill / W` on a 2x raster | `.nine = .{ .tex, .border = S, .border_scale = 0.5 }` (the slice is in texture pixels, the width in canvas pixels) |
| `background: #RRGGBB` (flat) | `.sprite = .{ .tex = "tex/white.png", .tint = "#RRGGBB" }` on a node: one white texture for every flat colour |
| `background: rgba(r,g,b,a)` | bake the alpha into the frame texture, or `.alpha` on the node (it also fades the children) |
| `background: linear-gradient`, `box-shadow`, `filter: grayscale()`, `sepia()`, `blur()` | GabKit has none: **bake it into a texture** (Pillow, in the generator). A `grayscale(1) sepia(.35) brightness(.5)` locked look is a second texture (`name_grey`) made from the first |
| `radial-gradient` glow, a round globe | a sprite with a radial alpha, or `.mask = true` on a round shape over a `.fill = .{ .kind = .radial }` for a cooldown or level ring (docs/ui-stack.md "Soft masks", "Fill") |
| a progress bar, cooldown sweep | `.fill = .{ .amount, .kind = .from_start / .radial }` on the sprite, written at runtime with `.set(.fill_amount, x)` |
| `transform: rotate(45deg)` | `.rotation = 45` (counterclockwise, about the pivot) |
| `transform: scale()`, `opacity` | the paint transform at runtime, `.alpha` |
| `text-shadow` of 1 to 2 px in the outline colour | `.text.outline = .{ .width = 2, .color = .{ r, g, b } }` |
| `color` | `.text.tint = "#RRGGBB"` |
| `font-size`, `font-family`, `font-weight` | a style name from the game's font map (`.style = "s22"`); one style per family, size and weight |
| `text-align` | `.halign = .start / .center / .end`; `.valign` for the vertical |
| `white-space: nowrap` | `.wrap = .none`; a wrapped paragraph keeps `.wrap = .word` with a fixed `.w` and `.h = .fit` |
| `letter-spacing` | none: put the spacing in the font style, or leave it |
| `line-height` | `.line_height = k` (a factor of the font's line) |
| `<br>` or a break the designer chose | write `\n` in the string; do not let the font break it differently |
| `<svg>` icon, `<img>` | a sprite from the game's art. Keep the node's size; leave it empty until the art exists |
| `sc-for` list | a loop in the generator, one named node per item (`S1`, `S2`), or a component with `reserve` and `add` for runtime lists |
| `sc-if`, a hidden state | `.visible = false` on the node, or a state category |

## Naming rules

- A name is unique among its siblings and stable: game code finds nodes by path (`nodes.@"/Panel/Meter"()`). Rename a node
  in the generator and in the game in one change.
- PascalCase for parts the game or this check addresses (`Panel`, `Meter`, `Slots`), lowercase for parts nobody addresses
  (`icon`, `frame`). A part that repeats in a box may repeat its lowercase name (`Bag3/icon`).
- **Name every container too.** `ui-shot --rects` lists only nodes whose whole path is named, and a path through an unnamed
  node, or under a hidden one, is left out. A generator never writes an empty name.
- The board's `data-gk` is the same path as the screen's: `Panel/Head/Title` is the Title in Head in Panel under the
  screen root. The root's own name is not in the path.
- Items of one list are `S1`, `S2` (one-based), the way the game indexes them. A label inside a box is `Label` or `Text`; a
  number is `Value` or `Count`.
- Parts that must not take a tap (a decoration over a button) are named so the game can skip them, or have no name in the
  game's hit rules. Keep the rule in one place, the generator.

## What to compare

Compare **boxes you chose**: panels, rows, bars, slots, labels. Do not compare:

- Anything with an `<svg>` or an image whose art is not in yet: its box is a placeholder.
- Text boxes at the pixel. A text node is as high as its font's line, and the browser's is a little different. Use the
  default tolerance of 2 and expect text rows to be 1 to 3 px off. If **every** row is off in the same direction by about
  the same amount, the font size or line height differs: fix that, not the rows.
- Box shadows, glows and gradients, which have no rectangle.

A diff that is large for one container and small for its children means the container's padding or gap is wrong. A diff that
grows down a stack means one early row has the wrong height, so fix the first off row, rebuild, and read again.

## Pitfalls

- **Missing names:** a rectangle diff with "only on the board" entries means the screen has no node with that path. Fix the
  generator's names, not the board's.
- **Wrong tag for repeats:** `data-gk` on an element inside `sc-for` names every copy the same, and the first wins. Name the
  list's container, and use `--select` with `:nth-child` for one or two items.
- **Text that wraps:** a label with `.wrap = .none` and a width smaller than its text overflows its box (and the rect is the
  box). Give such a label `.fit`, or a width from the board.
- **A glyph the font lacks:** a text symbol such as `−` (U+2212) or a script the bundled Noto subset does not cover shows as a
  gap in the shot. Pick the font for the game's languages first (`docs/text.md`); the width diff will not tell you.
- **The font differs:** compare text only after the board and the game use the same font file (step 2). Web fonts in a board are not the game's fonts unless the game bundles them.
- **A border counts twice:** CSS `border: 2px` with `padding: 14px 16px` on a `border-box` is `.padding = .{ 18, 16 }`. On
  `content-box` the outer size is `width + 2 * border + 2 * padding`. Read the board's measured rect, not the CSS number.
- **Nine-slice corners:** the node's `.border` must be at least the corner radius plus the line, or the corner stretches. One
  border width per texture.
- **Stretched frames:** a frame is a nine-slice, never a sprite stretched to the node. A texture that is not a frame stays a
  sprite at its own size (`.size` in pixels, or `.texture`).
- **A frame inside a stack:** put the frame on the panel node itself (`.nine` next to `.layout`), not as a child: a child of a
  row or column takes part in the flow. A child that must not (a decoration) takes `.ignore_layout = true`.
- **`.fill` on the cross axis:** in a column, a child's `.w = .fill` stretches only when the column has
  `.align_cross = .stretch`. Otherwise give a width.
- **`sc-if` and states:** build the shown case and name the hidden parts; hide them with `.visible = false` so the game can
  turn them on. A hidden node is not in `--rects`, so its absence on the shot side is not a diff but one on the board's side
  ("only on the board"): leave `data-gk` off hidden parts.
- **Gradients and filters:** bake them (table). A grey locked picture is `name_grey.png` next to `name.png`.
- **Generated files:** write them with the generator only; mark them `.generated = true` if the editor opens the folder.
  Hand fixes in a generated file are lost on the next run.
- **`--rects` is in shot pixels:** at a shot size other than the canvas, or with a zoom, scale one side first. Prefer shooting
  at the board's size.
- **Do not trust a clean bake or a passing test:** only the render and the diff say it matches.

## When the diff is clean

Show the sheet, the diff report and the list of what was not converted (icons, art, gradients, other ratios). Then wire the
screen into the game: generated bindings, the nodes the code writes, a test or a `gk-ctl shot` in the game's own shot gate.
The owner approves a new look; never run `approve-shots`.
