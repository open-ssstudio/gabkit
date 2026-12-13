# UI blob v4–v13 (`GKUI`)

GabKit UI uses one `*.ui.zon` per screen or component. `ui-bake` validates a project and writes one
`*.uib`. Source of truth: `ui/src/schema.zig`, `zon.zig`, `bake.zig`, and `uib.zig`.

## Source

Canonical ZON uses declaration order for record fields, preserves map-entry and list order, and
ends with a newline. It omits fields equal to their defaults by content and retains explicitly
authored defaults on nodes with state selections. The reader rejects nesting
deeper than 256 braces, unknown fields, wrong value kinds, and duplicate map or record keys. Diagnostics
identify the file, line, column, and field path. The baker continues validation across the documents
it can parse. See [UI stack §3](../ui-stack.md#3-source-format-uizon) for a component example.

- Override keys and exposure addresses use `path.property`, split at the last dot. A bare
  property addresses the scope root. Paths use `/` between case-sensitive node names. Node names
  cannot contain `/` or `.`. The scope is the document for exposures and state patches, and the
  instance or extended root for overrides.
- Overrides map addresses to values, such as `.@"Label.h" = 48`. Exposures map public names
  to address strings, such as `.label = "Label.text"`. A categorized state exposure uses
  `.{ "path.state", "category" }`. An uncategorized state exposure uses a plain address string.
- States map categories to state names and each state to an ordered tuple of patches.
  A patch is `.{ "path", .property, value }` and `""` addresses the scope root.
  A state selection value is a category-to-state map, such as `.{ .button = "pressed", .size = "large" }`.
  Use the map as a node's `.state` field, a bare or qualified `state` override value, or the third
  item of a state patch, such as `.{ "Buy", .state, .{ .button = "pressed" } }`. Use the
  reserved key `.none` for the uncategorized group in declarations and selections.
  Each target path can select at most one state per category in an override scope or state patch list.
  A node's `.state` field shares the override scope and comes before its overrides.
- A property has the same value syntax in node fields, overrides, and patches. Sizes are bare pixel
  numbers, `.fit` (equivalent to `.{ .fit = 0 }`), `.{ .fit = extra }`, `.fill`,
  `.{ .fill = weight }`, `.{ .percent = amount }`, `.{ .parent = extra }`,
  `.{ .texture = amount }`, `.{ .aspect = multiplier }`, or `.{ .texture_aspect = multiplier }`.
  The additive `extra` values are signed canvas pixels. Text is a plain string or
  `.{ .key = "catalog.key" }`. Rich text uses `.{ .rich = "<b>markup</b>" }`, or
  `.{ .rich_key = .{ .key = "catalog.key", .source = "<b>fallback</b>" } }`.
  A rich localization key has one source string across declarations. The baker reports markup errors
  at the byte offset in the decoded source string. Use `null` to clear optional bounds, regions, font file references, outlines or shrink settings.

- An instance or extended root inherits its prototype's properties, children and categories. Set inherited
  properties through `overrides`. Additional children follow inherited children at the destination in
  declaration order. A child with `mount` attaches to an inherited parent at that path, relative to the
  child's declaring parent. The baker checks instance/extends DAGs, mount targets, child name collisions,
  and categories declared by both a component and one of its bases.
- A node may carry `.generated = true`: a source-only marker for nodes a generator wrote (it applies to the node's whole
  subtree). The baker accepts and ignores it, and it is not carried in the binary, so schema ids and signatures are
  unchanged. The UI editor refuses every edit of a marked node and its subtree, and also deleting, duplicating, renaming or
  re-parenting a node that holds one (that would delete, copy or re-path generated content through its ancestor);
  replacing or removing its `children` field, or setting or removing `generated` by hand, is refused too. Reordering
  such a node among its siblings, adding children to it, and renaming the root (paths start below it) stay allowed.
- Percentages use 100 for a full extent. In free placement and stacks that set `gum_positions`, the optional
  `x_percent` and `y_percent` fields set the axis origin relative to the parent content extent and can
  be cleared with `null`. The pixel offset still applies. The pivot uses fractions from start/top, padding is symmetric
  horizontal/vertical, and a sprite or nine-slice can specify an optional four-integer PNG region.
  A node can reserve a GPU paint entry with `.dynamic = .{ .transform = true, .color = true }`.
  See [paint tables](../ui-stack.md#paint-tables) for the runtime contract.
  The `rotation` field defaults to zero degrees and turns counterclockwise on screen about `pivot`.
  RTL mirrors the horizontal pivot and preserves the angle's sign. Rotation affects paint and hit geometry.
  `fill`, `filter` and `tile` are optional node fields (v12). `.fill = .{ .amount = 1, .kind = .radial, .start_angle = 0,
  .clockwise = true }` draws part of a sprite or nine-slice (`kind` is `.radial`, `.from_start`, `.from_end`, `.from_top`
  or `.from_bottom`); `amount` is clamped to 0..1 when drawn and `start_angle` is degrees counterclockwise from the top, the
  sign of `rotation`. `.filter = .point` (or `.linear`, `.sharp`) picks the sampling filter of a sprite, nine-slice or inline
  text icon; a node without one takes its nearest ancestor's, then the host default. `.tile = .{ .scale = 1, .offset = .{ 0, 0 } }`
  repeats a whole sprite texture (`scale` above 0 is canvas pixels per texel, `offset` is in whole repeats). `fill` needs a sprite or
  nine-slice, `tile` a sprite, and a tiled sprite cannot have a `region`. The properties `fill_amount` and `tile_offset`
  (an override, exposure or state patch value) write `fill.amount` and `tile.offset`; `filter` has no property.
  `flip_x` and `flip_y` are boolean node fields and properties (v13) that mirror the texture of a sprite, nine-slice or
  tile; a node without a sprite or nine-slice rejects them ([UI stack, Flip](../ui-stack.md#flip)).
  A nine-slice's `border_scale` multiplies the source border to compute the destination border. An empty
  texture path hides the renderable. `texture_aspect` multiplies the source aspect on width and its
  reciprocal on height. Bounds must be ordered. A region must fit its PNG, and twice the nine-slice
  border must fit the smaller extent of a nonempty region or full PNG. A zero-sized region retains its
  authored source extent and emits no draw command. These checks include the effective
  values after applying an override or a state patch list.
- `asset_root` defaults to `.` relative to the supplied bake project directory. Texture and font references
  use paths relative to that asset directory. Parent segments are allowed for shared or imported assets.
  The baker checks PNG signatures and IHDR dimensions, checks that explicit font files exist, and rebases
  and normalizes the stored paths relative to the bake project root.
  The palette is a JSON object of token to six-digit RGB hex, with an optional leading `#`. Direct tints use
  `#RRGGBB`. Baked tints are uppercase hex. Style names and localization keys belong to host catalogs,
  which the runtime passes to the host's catalog. Use the [font family map](ui-fonts.md) to resolve imported
  styles to shaped font assets. The legacy optional font file retains source metadata. Text fields `halign`, `valign`, `wrap`, `max_lines`, `line_height` and
  `outline` and `shrink` are patchable. `halign` and `valign` default to `.start`, `wrap` defaults to `.word`,
  `max_lines = 0` allows unlimited lines, and `line_height = 1` preserves the style's natural line height.
  `outline` carries a width in canvas pixels and an RGB byte triplet that defaults to black.
  `shrink = .{}` enables [shrink to fit](../ui-stack.md#5-text), with optional `min_scale` in (0, 1].
- `.transitions` maps a state category (`.none` for the uncategorized group) to a record with an optional
  `default = .{ .duration_ms, .ease, .delay_ms }` and an optional `states` map of state name to the same record. A
  state's record replaces the category default when that state is entered. `duration_ms` and `delay_ms` default to
  zero and must be finite and non-negative; `ease` defaults to `.linear` and names any `ui_policy.motion.Ease` except
  `.unset` and `.custom_curve`. A zero duration and delay is instant, so a state can opt out of its category's
  default. The baker rejects unknown categories and states, duplicate keys and invalid values with the file, line and
  field path, then stores each record on the matching category or state. The runtime contract is in
  [UI stack §6](../ui-stack.md#6-states-controls-animation).
- `.events` (a list of names), `.curves` (a map of name to `gk_motion.Key` lists) and `.clips` (a map of name to clip)
  are document fields (v13). The format, the rules and how the bake expands a clip are in
  [UI stack, Clips](../ui-stack.md#clips).
- `ui-bake --rich-names names.zon` accepts `.icons` entries with a `.name` and a PNG path as `.value`,
  relative to the bake directory. See [rich-text icons](rich-text.md#baked-inline-icons) for tint behavior.
  Icons occupy one em and align to the baseline. The entries are
  registered in declaration order at the head of the project's texture table. The optional `.styles`
  and `.fx` lists map names to numeric catalog IDs. For a generated font sidecar, rich style IDs must
  be consecutive from zero. A custom host catalog must use the IDs supplied at bake. Named colors
  use the project palette.

## Binary

Version history — v1 (`392ca7a`), v2 (rich text with a baked style and FX catalog), v3 (shrink-to-fit text), v4 (node paint rotation), v5 (document canvas scaler), v6 (dynamic paint hints), v7 (state transitions), v8 (soft masks: node fields `mask`, `mask_show_graphic`, `mask_invert` and their properties), v9 (UI particles: the node field `particles`; pinned, schema id `0x8cbe1ee5859f6713` = `particles_schema_id` in `ui/src/uib.zig`), v10 (hit padding: the node field `hit_padding`, an f32 pair of canvas px each side, and the `hit_padding` property tag, the last property ordinal, `pair` value tag; pinned, schema id `0x33d9ddab93ad7caf` = `hit_padding_schema_id`), v11 (3D views: the node field `view3d`, a `u16` id appended after `hit_padding`, and the `view3d` property tag, the last property ordinal, whose patch value is a `count`; pinned, schema id `0x132195791c8b3edd` = `view3d_schema_id`). Each pinned version has a compile-time check that fails when its schema changes (a change needs the next version; write, decode and size each have an explicit arm per version). The writer emits v8 only when a node or patch uses a mask, v9 only when a node has `particles` (it carries mask data too, if any), and v10 only when a node, patch or exposure uses `hit_padding` (it carries particles and mask data too, if any); and v11 only when a node, override, exposure or state patch uses `view3d` (it carries the older data too, if any); v12 (node fill, filter and tile: the node fields `fill` (`?Fill`: `f32 amount`, `enum kind`, `f32 start_angle`, `bool clockwise`), `filter` (`?Filter`: `point`, `linear`, `sharp`) and `tile` (`?Tile`: `f32 scale`, `f32[2] offset`), appended in that order after `view3d`, and the property tags `fill_amount` (a `number`) and `tile_offset` (a `pair`, any finite numbers), the last two property ordinals; pinned, schema id `0x4e52df830a198fa3` = `fill_schema_id`). The writer emits v12 only when a node has one of the three fields, or an override, exposure, state patch, state reset or authored-default bit names `fill_amount` or `tile_offset` (it carries the older data too, if any). Any other model keeps its older bytes, and an older reader path rejects the data of a newer version. The reader still takes v1 to v12.

v13 (clips, flip and materials; pinned, schema id `0xbc35c3a73d9a58d3` = `clip_schema_id`, re-pinned in 0.3.0 before any
stable release wrote it, when transitions gained `clip`, the clip target `material` joined, `clip_key` gained `sound` and `haptic`,
the clip target `parent_axes` joined, and block records became compact in 0.3.0-rc.2, so a blob baked by the public
`v0.3.0-rc.1` fails with `SchemaMismatch` until it is baked again): the node fields `flip_x` and
`flip_y` (booleans, appended after `tile`) and the property tags `flip_x` and `flip_y` (`boolean` values, the last two
property ordinals); the document fields `clip_names` (a slice of strings), `first_clip` (u32) and `events` (a slice of
strings), appended after the scaler; the transition field `clip` (a string, empty for a timed transition; a transition
naming a clip has zero duration and delay and a linear ease, and the clip is one of the declaring document's
`clip_names`); each node record's `material` and `material_block` (u32 each, after its fields); and nine model slices
after the nodes (see the grammar below). The schema signature lists the clip target's tags like any other enum, and
`parent_axes` (after `material`) is the last `schema.ClipTarget` ordinal. The writer emits v13 only when a document has clips, events, curves
or materials, or a node, override, exposure, state patch, state reset or authored-default bit uses `flip_x` or `flip_y`.
Every other model keeps its v12 or older bytes. The source-only node field `material` (`?NodeMaterial`) and document
field `materials` are not encoded: the bake turns them into the records below.

Little-endian. All offsets are bytes from the start of the blob unless stated otherwise. The writer returns an
8-byte-aligned buffer. Records start at 8-byte alignment and each encoded word starts at a multiple of 4; the
reader uses byte reads and also accepts buffers at an unaligned address. There is no platform struct padding.
`uib.read` allocates typed record arrays in the caller's arena, and its strings borrow the input buffer.
For file-based loading, `uib.load` owns the decoded model and string pool. It releases the encoded file
before graph validation. Both calls release the temporary validation allocations before returning.

```text
0      [4]u8  magic "GKUI"
4      u16    format_version = 4 to 13
6      u16    header_size = 32
8      u64    content_hash     XxHash3-64 (seed 0) over bytes [16 .. total_size)
16     u32    total_size       must equal byte length
20     u32    pool_off         4-aligned, immediately after the record stream
24     u64    schema_id        XxHash3-64 (seed 0) of the encoded model type signature
32 ... records
pool_off ... interned UTF-8 string bytes
```

```text
records  := rich_catalog slice(texture) slice(document) slice(node)
            slice(clip) slice(track) slice(block) slice(clip_key) slice(pivot)    // v13 and later
            slice(curve) slice(curve_key)                                          // v13 and later
            slice(material) slice(u32[16](material_block))                        // v13 and later
rich_catalog := slice(u32(style_id)) slice(u32(fx_id))
texture  := str(path) u32(width) u32(height)
document := str(name) enum(kind) optional(canvas[2]) optional(base_doc_index)
            u32(root_node_index) slice(exposure) slice(category) slice(str(behavior))
            tagged(canvas_scaler)  // v5 and later
            slice(str(clip_name)) u32(first_clip) slice(str(event))   // v13 and later
node     := u32(subtree_end) optional(component_doc_index) node_fields
            u32(material) u32(material_block)                                  // v13 and later
category := str(name) slice(state) optional(transition)   // transition: v7 and later
state    := str(name) slice(patch) slice(state_reset) optional(transition)   // transition: v7 and later
transition := f32(duration_ms) enum(ease) f32(delay_ms) str(clip)   // clip: v13 and later
state_reset := str(node_path) enum(property)
patch    := str(node_path) enum(property) tagged(value)
selection := str(category) str(state_name)
exposure := str(name) str(node_path) enum(property) str(category)
str      := u32(pool_relative_offset) u32(byte_length)
range    := u32(start) u32(len)
clip     := f32(length) bool(loop) u32(then) u32(reduced) range(tracks) range(keys) range(pivots)
track    := u32(node) u32(target) u32(param) range(blocks)
block    := u32(header) f32(start) f32(duration)?            // duration: not on a step
            f32[lanes](from)?                                 // from: a tween that is neither a step nor captures
            f32[lanes](to)
            u32(curve)?                                       // a tween whose ease is custom_curve
            f32(hz) f32(decay)?  f32(hz) u32(seed)?  f32(hz)? // a ring, a shake, a wobble
header   := bits 0-1 kind, 2-9 ease, 10 capture, 11-12 fade, 13 step; bits 14-31 zero
clip_key := f32(time) u32(event) u32(burst) u32(sound) u32(haptic)
pivot    := u32(node) f32[2](pivot)
curve    := range(curve_keys)
curve_key := f32(time) f32(value) f32(in_tangent) f32(out_tangent) enum(interp)
material := str(name) str(shader) u64(layout_hash) u32(size) u32(pad) u32(texture) u32(node_size) u32(time)
            u32[16](block)
```

- Each `slice` is a u32 item count followed by the items. Each `optional` is a u32 0 or 1 followed by the
  payload when set. The u64 authored-default mask is encoded as two little-endian u32 words.
  Other scalars, booleans (0 or 1), enum ordinals and union tags are u32 words. Floats are IEEE
  754 binary32 bit patterns. Arrays store their fixed number of elements consecutively. A tagged union stores
  its tag followed by its payload, with no additional bytes for a void payload. A state value is a slice
  of selections, as is the node's `state` field. The uncategorized group has an empty category string.
- `node_fields` follows `schema.Node` declaration order, skipping `instance` and `children` (the record
  header and the pre-order node ranges describe both). All nested structs and tagged unions likewise follow
  declaration order in `schema.zig`. The `authored_defaults` mask uses property ordinals as bit positions
  to preserve explicitly written default values on nodes with state selections. Changes to the
  published format's encoded order, tags, or types require a binary version change. The schema ID hashes
  a compile-time signature of encoded field names, types and order, and enum and union tags with their
  numeric values. A hash-valid blob with a different schema ID returns `SchemaMismatch`. The
  reader accepts v1 with the pre-rich-text schema ID and no catalog prefix, and v2 with the rich-text
  schema ID. v3 appends `Text.shrink` as an optional f32 `min_scale` record and appends the
  `shrink` property and value tags. v1 and v2 default `Text.shrink` to null.
  v4 appends the f32 `Node.rotation` field and the `rotation` property tag, which uses the existing
  `number` value tag. v1–v3 default rotation to zero.
- v5 appends the scaler to each document. Tags 0 through 3 are `letterbox` (void),
  `constant_pixel_size` (f32 scale factor), `scale_with_screen_size` (optional f32 pair, enum screen
  match mode, f32 match), and `constant_physical_size` (enum physical unit, f32 fallback DPI, f32 default
  sprite DPI). The enum orders follow `schema.CanvasScaler`. v5 also appends the boolean
  `Node.ignore_safe_area` field and the `ignore_safe_area` property tag, which uses the existing
  `boolean` value tag. v1–v4 default to `letterbox` and `ignore_safe_area = false`. The writer emits
  byte-identical v4 when every document uses `letterbox` and the model has no authored bleed flag
  or reference to the bleed property, provided no node enables a dynamic hint.
- v6 appends `Node.dynamic` as two boolean words in order, `transform` then `color`. Both default to
  false in earlier blobs. The writer emits v6 when any node enables either hint.
- v7 appends an optional transition to each category and to each state, after the fields above. Both are absent in
  earlier blobs, which therefore have no transitions. The duration and delay are milliseconds, finite and
  non-negative, and the ease is the numeric `ui_policy.motion.Ease` value, which must be a named ease other
  than `unset` and `custom_curve`. The baker stores a category transition only when it is not instant, and a state
  transition whenever one is declared, so an instant state override survives. The writer emits v7 when any category
  or state has a transition, and the lowest fitting version otherwise.
  The schema ID hashes the ease as a plain `u8`, so adding eases to `ui_policy.motion` does not change it.
- The text string union keeps v1 tags 0 (literal) and 1 (localization key) with a string payload.
  Tag 4 holds an optional localization key followed by a u32 length, the raw
  [GKRT record](rich-text.md), and zero padding to a multiple of four bytes. Tags 2 and 3 are source-only.
  Decoded GKRT bytes belong to the model arena. Rich wire objects use texture-table indices.
  The catalog prefix contains sorted unique IDs from the bake's rich names. The loader checks
  every explicit GKRT style ID and every nonzero FX ID against those lists. FX ID zero means no effect.
  The font sidecar must supply every declared rich style ID.
- v13 clips. The records are flat; ranges index the model slices named in the grammar, and `0xFFFFFFFF`
  (`uib.no_index`) marks an absent `then`, `reduced`, `curve` or `burst`. A key's `sound` and `haptic` are host ids for a cue (zero for none; the reader does not check them). A document's clips are
  `clips[first_clip ..][0 .. clip_names.len]`, documents follow each other in order, and the clips' track, key and pivot
  ranges, and the tracks' block ranges, tile their slices in order with no gaps. `then` and `reduced` index a clip of the
  same document. `node` and `burst` are node indices in one instance of the document (0 is its root, the index the
  bindings use); `event` indexes the document's `events`. Tracks are sorted by node then target with one track per pair
  and at least one block; blocks by start, and tweens on a track never overlap; keys by time; pivots by node. Times lie
  within `0..length`. `target` is the `schema.ClipTarget` ordinal and `param` is zero except on a `material` track, where it
  packs the parameter's byte offset (bits 0 to 15, a multiple of 4) and its float lanes (bits 16 to 23, 1 to 4); several
  material tracks on one node are sorted by offset and their bytes do not overlap. Block kinds are tween, ring, shake and wobble. Values use the target's lanes (one for a number or a
  flag, two for a pair, four for an RGBA colour from 0 to 1, a material parameter's own lanes) and the other lanes are zero. A tween has a named ease other
  than `unset`, and `custom_curve` exactly when `curve` is set; `capture` (start from the node's value at play) only on
  the first tween of a track; a zero `duration` is a step; `visible` and `parent_axes` take steps only. An oscillation has `ease = unset`,
  no `from`, `duration` and `hz` above zero, `decay` above zero for a ring and zero otherwise, a `seed` only on a shake and
  a `fade` (`none`, `in`, `out`) only on a wobble; `tint`, `visible` and `parent_axes` take none. Each curve is a valid `gk_motion.Curve`
  and the curves tile `curve_keys`.
- v13 block records are compact: a block keeps only the fields its kind uses, and its values only the lanes of its track.
  The reader takes `lanes` from the track that owns the block (1 for a number or a flag, 2 for a pair, 4 for a colour,
  a material parameter's own), so `block` is read in track order: the tracks' block ranges must tile `blocks` in order,
  and the block count must equal their sum. The header packs the kind (`tween`, `ring`, `shake`, `wobble` = 0 to 3),
  the ease ordinal (`unset` on an oscillation), `capture`, the fade (`none`, `in`, `out` = 0 to 2) and `step`, which
  is set exactly on a tween of zero duration: a step has no `duration` and no `from` (it reads back as `from = to`), and
  a tween with a `duration` word of zero is refused. A capturing tween has no `from` (zero). The reader fills what a
  record leaves out the way the baker does: lanes past the track's, `hz`, `decay` and `seed` zero, `curve`
  `0xFFFFFFFF`. A header with a bit past 13, a step on an oscillation or an unknown fade is refused. The writer refuses
  a block whose dropped fields are not those values, so every block round trips exactly. The other clip records are
  fixed-size.
  The reader checks the values the baker checks, so a player can trust a loaded blob: finite lengths, times, values,
  amounts, `hz`, `decay` and pivots; `alpha` 0 to 255, `squash` above 0, `w` and `h` not negative, `visible` and `parent_axes` 0 or 1 and
  `tint` channels 0 to 1 in a tween's `to`, and in its `from` unless it captures (then `from` is zero); a step has
  `from == to` and a linear ease. It also instantiates each document with clips and checks the rules that depend on its
  nodes: `fill_amount` needs a fill, `tile_offset` a tile and `w`/`h` a pixel size on that axis; a burst node has
  `particles` with `play = false`; no two tracks of one node write the same value (`scale` with `scale_x`, `offset`
  with `offset_y`); a material track's node has a material whose `size` holds the parameter; and `reduced` names neither
  its own clip nor a clip with a `reduced` of its own.
- v13 materials ([UI stack, Materials](../ui-stack.md#materials)). `materials` holds every document's presets in document
  order. `layout_hash` is `gk_ui.material_layout.hash` of the shader's layout ([material-layout.md](material-layout.md))
  when the screen was baked. `size` (at most 64, a multiple of 4) is the bytes of `block` the shader uses; `pad` is 0 to 16
  texels; `texture` indexes `textures` or is `0xFFFFFFFF`; `node_size` and `time` are byte offsets of the members the
  runtime fills (inside `size`, 4-aligned) or `0xFFFFFFFF`. `block` is the preset's 64-byte std140 parameter block as
  little-endian words. A node's `material` indexes `materials` or is `0xFFFFFFFF`, and its `material_block` indexes
  `material_blocks` (the node's own copy of the block, when it changes a preset value) or is `0xFFFFFFFF`. A node without
  a material has no block. A node with a material has a sprite (tiled and filled included), a nine-slice or a text; the
  reader refuses one with none of them. Readers before 0.3.0 M6 also refused a material on a tiled or filled sprite and on
  a nine-slice or text node; the layout is unchanged, so the version stays 13.
- Documents are sorted by UTF-8 name bytes. Each document's local nodes occupy one contiguous pre-order range.
  `subtree_end` is the exclusive end index of the node and its local descendants, so the next sibling is
  at that index. The base and component references are document indices. Reusable component nodes are
  stored once. Property addresses have been checked in this graph and retain their interned path and
  typed property for instantiation.
- Textures after the rich icon entries are ordered by first reference during validation in the sorted project. Sprite, nine-slice and property
  assignments share the interned texture path with the table entry. All strings are deduplicated in
  first-use order. Each distinct nonempty string occupies a contiguous, non-overlapping range. An empty
  string is `{0,0}`, and strings have no terminators.

The reader checks the schema ID, content hash, record and string extents, discriminants, booleans,
finite floats, required strings, patch value types, texture table membership and dimensions,
pre-order subtree ranges, and base/instance references and cycles. It checks property and state
addresses against the stored graph, and validates bounds and texture regions and borders on nodes
and on the values affected by each patch list. Selections in node fields and overrides contribute to defaults.
Matching Gum, each assignment list applies state selections in authored order before applying its
ordinary writes in authored order. Later selections win over earlier selections, and ordinary writes
win over all selections in the list. The baker records the missing property writes for each state from the
union of the category's writes, including writes made by nested selections. These entries restore the
instantiated base value, including ordinary instance overrides and authored selections outside the
category. The baker checks coupled properties such as size bounds against these defaults on the
defining document. The runtime checks the complete assignment batch on each concrete instance.
The canonical writer preserves selection order and emits only source assignments. A `.gap` patch
requires a stack at that point in the list. Cyclic selections and excessive expansion fail validation. Both tools bound graph work
by decoded size, counting the record stream, header, and the full length of every string reference.
State expansion also has a budget of 64 times the authored assignment work, with a minimum of
4,000,000 work units. Each document can instantiate up to 64 times the number of stored nodes in the
model, with a floor of 1,024 and a maximum of 65,536 instantiated nodes. The reader reports
`ValidationLimit` when a budget is exceeded. Slice counts must fit the
remaining record bytes at the minimum encoded size of their item type. With `--verify`,
`ui-bake` checks each source file against its canonical writer and checks that decoding and
re-encoding the binary reproduces the bytes.
