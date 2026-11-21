# Frame-by-frame sprites

`gabkit.anim` (also `gk_anim`) is headless sprite presentation. **The simulation decides; animation
describes.** Gameplay decides when to start an attack and when damage happens. A sprite event can play
a sound or spawn a visual effect. A simulation must never wait for a sprite event or an animation to finish.

## Bake one atlas per asset scope

Put the inputs for a scope in a dedicated directory. The host-side baker uses the pinned stb PNG codec
and needs Zig and host libc. It writes `<name>.gkss`, `<name>.zig` and `<name>-0.png`, `<name>-1.png`,
etc. Add [`--astc`](#astc-pages) for GPU-compressed `<name>-0.astc`, etc. See the [sprite-set layout](formats/sprite-set.md) for the binary contract.

```sh
zig build sprite-bake -- bulldog assets/bulldog out/bulldog
zig build sprite-bake -- bulldog export out/bulldog --format aseprite --descriptor bulldog.json
zig build sprite-example
```

Use a separate output directory for each manual bake configuration. The CLI overwrites its output names
and leaves older files in place. The blob gives the authoritative page count.

From a Zig game's build:

```zig
const gabkit = @import("gabkit");
const dep = b.dependency("gabkit", .{ .target = target, .optimize = optimize });
const bulldog = gabkit.addSpriteSet(b, dep, .{
    .name = "bulldog",
    .source = b.path("assets/bulldog"),
    .scale = 0.25,
});
game.addImport("bulldog", bulldog.zig_module);
game.addAnonymousImport("bulldog_blob", .{ .root_source_file = bulldog.blob });
for (bulldog.pages, 0..) |page, i| {
    b.getInstallStep().dependOn(&b.addInstallFile(page, b.fmt("bulldog-{d}.png", .{i})).step);
}
```

The helper runs the native baker and tracks the input directory. Its default `.page_count = 1` gives
one individual page path and checks the bake produced exactly one page. Set an exact count for a known
multipage set, or set `.page_count = null` and package the returned `.directory` to support a changing
count. With null, `.pages` is empty and the directory contains every output. The CLI discovers the count
by default. Keep the output directory outside the input directory.

Choose the bake scale by dividing the typical draw size in pixels by the untrimmed source size on
the same axis. For example, bake a 256 px sprite normally drawn at 64 px with `--scale 1/4` or
`--scale 0.25`. The manifest accepts `.scale = "1/4"` or `.scale = 0.25`. The build helper
accepts `.scale_ratio = "1/4"` or `.scale = 0.25`, with `scale_ratio` taking precedence.
CLI and build values override the manifest. The default is 1 and the valid range is
`0 < scale <= 1`.

One rational factor `n/d` applies to both axes of every frame. Explicit ratios are reduced and
support denominators up to 4,294,967,295. Decimal values use the nearest positive fraction to
the parsed binary64 value with a denominator of at most 4096. Ties favor a smaller denominator
and then a smaller numerator.

Each baked source dimension is `ceil(source_size * n/d)`. The baker area-averages in premultiplied
RGBA, treating omitted sheet borders and coverage beyond the source edge in a trailing partial texel
as transparent, then trims and deduplicates. Straight-alpha pages convert the averaged color back
to straight RGBA. Trim offsets locate the first retained texel on that grid, and pivots are
multiplied by `n/d` with fractional coordinates preserved. Quads use baked pixels. The generated
module exposes `scale_num` and `scale_den` to convert source-pixel coordinates into baked pixels.
Use `scale_den / scale_num` as a floating-point draw scale to recover source-space registration.

The baker trims alpha-zero borders. An entirely transparent image becomes one clear texel. Identical
trimmed RGBA frames share a tile, including when their pivots and trim offsets differ. The baker sorts
unique tiles by decreasing long side, then short side, then first input occurrence. It uses MaxRects
best short side fit, then best long side fit, then first page and free rectangle encountered. It opens
more pages as needed and crops each page to its used extent. The default page cap is 2048 pixels per
axis and the configurable maximum is 4096. One pixel of edge extrusion is the default. Set
`--page-size` and `--padding` (positive) or the corresponding build options to suit the scope.
An oversized tile reports the source frame's name. The default multiplies RGB by alpha with integer
rounding. Use `--straight` or `.premultiply = false` for straight RGBA. The resulting alpha mode is
recorded per page.

## ASTC pages

A PNG page costs 32 bits per pixel in GPU memory. `--astc 4x4|5x5|6x6|8x8` (build option
`.astc = .@"4x4"`) also encodes every page as ASTC, 8, 5.12, 3.56 or 2 bits per pixel, and writes
`<name>-<i>.astc` beside `<name>-<i>.png`. Larger blocks are smaller and blurrier. The encoder is ARM
astc-encoder 5.7.1, built from source into the baker only: LDR profile (linear, matching the host's
`R8G8B8A8_UNORM` pages), medium quality, encoded from the same RGBA as the PNG after the premultiply or
straight conversion. It uses every CPU core. The bytes do not depend on the thread count or the CPU.
Any other `--astc` value is a usage error. The blob and the generated module's ids do not change, apart
from `pub const astc_block: ?[2]u8`, which is `.{ 4, 4 }` and so on when baked with ASTC and null otherwise.
Without `--astc` the blob and PNG pages are unchanged; the generated module gains `astc_block = null`.

With ASTC on, each tile's footprint (the tile plus its extrusion) is rounded up to whole blocks on both
axes and placed on the block grid, so no block holds pixels of two sprites and compression error cannot
bleed colour across sprites. The rounding area is transparent. Page dimensions are block multiples, and the
PNG pages use the same dimensions, so the `.gkss` page records match both files. The rounding costs atlas
area, so a scope may need more pages. A tile whose rounded footprint exceeds `--page-size` is an oversized
tile.

The build helper returns `.astc_pages`, which follow the rule of `.pages`: individual paths with a
`.page_count`, empty with `.page_count = null` (the `.directory` holds every `.astc` file then). It is also
empty without `.astc`. Install both formats and pick at scope load. `supportsAstc` asks the GPU whether it
samples the block size:

```zig
const bulldog = gabkit.addSpriteSet(b, dep, .{ .name = "bulldog", .source = b.path("assets/bulldog"), .astc = .@"4x4" });
for (bulldog.astc_pages, 0..) |page, i| {
    b.getInstallStep().dependOn(&b.addInstallFile(page, b.fmt("bulldog-{d}.astc", .{i})).step);
}
```

```zig
// png_pages and astc_pages hold the bytes of bulldog-<i>.png and bulldog-<i>.astc in page order.
const pages = if (Bulldog.astc_block) |block|
    (if (drawer.supportsAstc(block)) astc_pages else png_pages)
else
    png_pages;
const atlas = try drawer.loadSpriteSet(set, pages, .{});
```

The host recognises `.astc` bytes by their magic and uploads the blocks without decoding them. All pages
of a set must share one format. ASTC pages have no mip levels. PNG stays the desktop path: most desktop
GPUs do not sample ASTC.

## PNG frames and `.anim.zon`

Use one PNG per frame in the input directory, with any chroma key already converted to transparency. Apple CgBI PNGs are unsupported.
The default manifest filename is `sprites.anim.zon`. Use `--manifest` or `.manifest` for another name.

```zig
.{
    .scale = 0.25,
    .default_pivot = .{ 0.5, 1.0 },
    .default_ms = 90,
    .pivots = .{.{ .frame = "attack_3.png", .pivot = .{ 0.4, 0.9 } }},
    .clips = .{
        .{ .name = .idle, .frames = .{"idle_*"} },
        .{
            .name = .attack,
            .frames = .{ "attack_1.png", "attack_2.png", "attack_3.png" },
            .durations_ms = .{ 50, 100, 60 },
            .loop = .once,
            .events = .{.{ .frame = 1, .name = .impact }},
        },
    },
}
```

A name can be a string or a ZON enum literal. Frame patterns are exact names or a prefix followed by
`*`. A wildcard matches the prefix followed by decimal digits before the last file extension.
It sorts by numeric value, then by full name. Exact PNG names include `.png`. The expanded list
determines the zero-based event indices. A clip uses `.ms` or `.durations_ms` when specified, otherwise
a frame's imported duration, otherwise `.default_ms`. Every frame needs a positive duration.

Pivots in the manifest are normalized in the **untrimmed source**, with top-left origin and increasing
Y downward. The default `{0.5, 1.0}` is bottom centre. Per-frame overrides win over imported pivots.
Coordinates outside the frame are allowed. Loop modes are `.loop` (default), `.once` and `.ping_pong`.

Generated `Clip` and `Event` enums use dense `u16` ids. Names are lowercased in ASCII, non-alphanumeric
bytes become underscores, and an underscore prefix makes leading digits, keywords, and the lone
underscore valid. Collisions within either enum are bake errors. Clip ids follow clip declaration
order (imported tags first). Event ids follow the first appearance in the authoring data.
IDs may change when reordering authored content. Blob and generated Zig source are a matched pair.
The generated module's `play` function takes that set's `Clip` type. When wiring up CLI-generated code
manually, give the module a `gk_anim` import from the GabKit dependency.

## JSON-hash sheets

Use `--format caelus` or `--format aseprite`, or set `.format` in the build helper. The default
descriptor is `sheet.json`. The PNG is `meta.image` if present, otherwise the descriptor's stem with
`.png`. `--image` or `.image` overrides either. Each filename is relative to the input directory
and has no directory components. Export one sheet page per descriptor. Multipage input descriptors,
overlapping frame rectangles, JSON arrays, and scaled sheet metadata are unsupported. Turn packer
rotation off before exporting. The importer rejects frames marked `rotated: true`. It crops `frame`
in page pixels and uses `spriteSourceSize` and `sourceSize` to place the crop in the original source
before trimming and repacking. The tests use handwritten descriptors and generated PNGs.

- **Caelus** requires a sidecar for clips. JSON carries the authored pivot, normalized in the
  untrimmed source with a bottom-left origin. The baker converts it to top-left source pixels as
  `x * sourceSize.w` and `(1 - y) * sourceSize.h`. When a Caelus alignment preset is selected,
  the JSON still carries the authored pivot. Unity's `.meta` applies the preset, so the pivots
  can differ.
- **Aseprite** reads per-frame `duration`, `meta.frameTags` and `meta.slices`. Frame indices use JSON
  member order. Export all frames in one sheet, without a frame range, layer split, tag filter, or
  tag split. Aseprite does not rotate frames. Tag endpoints are inclusive. Forward and reverse map to loops, and ping-pong
  starts at the first tag frame (last for `pingpong_reverse`). Tag repeat counts are ignored.
  A slice pivot is a top-left-origin pixel offset from the active key's bounds. The last key at
  or before the current frame applies until the next key. A key without a pivot clears that
  slice's pivot. Multiple active slice pivots on a frame are ambiguous and fail the bake.
  An optional sidecar can match a tag by name to supply events or override its loop mode,
  durations, or frames. A new clip must declare its frames. An explicitly named sidecar must exist.

## Load, step and draw

Load the blob once at scope load. Its immutable bytes must be four-byte aligned and outlive the
`SpriteSet`, which borrows its tables without allocation. When embedding, declare an aligned
constant such as `const blob align(4) = @embedFile("bulldog_blob").*;`. At scope load, pass the baked
PNG bytes in numbered page order to `drawer.loadSpriteSet(set, pages, .{})`. The SDL host checks the
page count and dimensions against the blob and uploads one
[texture array](host.md#drawing-and-uploads).

Retain the array handle for the scope and release it once with `drawer.releaseTexture(atlas)`. The stored RGB
bytes already encode the alpha mode. Select `.premultiplied_alpha` or `.straight_alpha` to match the
page, and premultiply tint RGB for premultiplied blending. The default extrusion is for level-zero
bilinear sampling. Lower mip levels need larger gutters.

```zig
const Bulldog = @import("bulldog");
const anim = @import("gabkit").anim;

var player: anim.Player = .{};
try Bulldog.play(&player, .attack, .{ .restart = true, .speed = 1 });
var event_buffer: [8]anim.Event = undefined;
var events: anim.EventSink = .{ .buffer = &event_buffer };
player.step(set, dt_ms, &events);
if (player.frame(set)) |region| {
    const q = set.quad(region, .{ .x = enemy_x, .y = feet_y, .flip_x = facing_left });
    // Use atlas as gpu.Sprite.texture and q.page as gpu.Sprite.layer.
    // Copy q.src and q.dst into gpu.Sprite rects.
}
```

The player occupies 16 bytes or less and reads only the supplied set and delta. Use the same set
throughout a playback, or restart when switching sets. The current frame is available immediately
after `play`, and the next `step` emits its entry events even at zero delta. If the clip or current
frame is outside the supplied set, `frame` returns null and `step` does nothing. A step appends every
subsequent frame entry in traversal order, including entries at exact boundaries, wraparounds,
and backwards ping-pong traversal. Ping-pong holds endpoints once per cycle. A once clip holds its
last frame and reports finished when that frame's duration elapses. Replaying the active clip updates
its speed without disturbing time unless `.restart` is true.

Speed is quantized down to unsigned Q16.16. For example, 0 pauses and 2 doubles time. Negative,
nonfinite, and values at or above 65536 return `InvalidSpeed`. Fractional milliseconds carry between
steps. In an `EventSink`, `items()` shows stored entries and `overflow` counts unstored entries
with saturating `u64` arithmetic. Reinitialize the sink or reset both counters when consuming it.
When sharing one sink across entities, record `sink.len` before each `step` and read
`sink.items()[start..]` afterwards for that entity's stored events.
With a full sink, complete cycles are counted arithmetically. Playback, quad generation, and the
stable ascending `sortByY` helper use zero allocations and read no clock. Y sorting takes one
caller-owned scratch index per input index and preserves ties.

`quad` anchors the untrimmed source pivot at the requested point and positions the tight rectangle
with its baked trim offset. A horizontal flip mirrors the destination around the anchor and
returns a reversed source interval (right-edge X and negative width). Keep the source width signed
when constructing `gpu.World.sprite` commands. Submit sprites in draw order. Page changes within the
same array share a batch when the sampler, pipeline, and other draw state match.

### Instanced sprites

A large crowd from one set can skip the per-sprite `gpu.World` command. Load with
`drawer.loadSpriteSheet(set, pages, .{})` instead of `loadSpriteSet`. It returns a `gpu.SpriteSheet`: the
same texture array plus the region table, uploaded once. Release it with `drawer.releaseSpriteSheet(sheet)`.
Each frame, write one 16-byte `gpu.SpriteInstance` per sprite in draw order (anchor `x`, `y` in layer units,
uniform `scale`, the region index from `Player.frame`, a flip flag and a 0..255 flash weight) and submit them as
one `.sprites` layer. The vertex shader builds each quad from the region table with the same math as
`set.quad`, then maps layer units to target pixels with the layer's `origin` and `scale`. Panning or zooming
the camera changes those two numbers, not the instances.

```zig
instances[n] = .{ .x = e.x, .y = e.y, .scale = e.scale, .region = region, .flags = if (e.flip) gpu.SpriteInstance.flip_x else 0 };
// layers: .{ .sprites = .{ .sheet = sheet, .instances = instances[0..n], .origin = .{ ox, oy }, .scale = view_scale } }
```

Pixels match the `gpu.World` path for the same scene, including flip, flash, snapping and the four alpha
blends. A layer applies one tint, one flash colour, one blend (`straight_alpha`, `premultiplied_alpha`,
`additive` or `additive_premultiplied`) and one filter to all its instances. Stay on `gpu.World` for
rotation, shear, non-uniform scale, per-sprite tint or blend, or any other blend mode. Both paths can share a
frame, for example solids as `.world` below a `.sprites` layer. For depth order, keep the index array across
frames and call `resortByY` on it: it costs about O(n) for a nearly sorted order and falls back to
`sortByY` otherwise. See [instanced sprite layers](host.md#instanced-sprite-layers) for buffers,
revisions and limits.
