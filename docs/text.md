# GabKit UI text engine

`gk_ui_text` implements the `gk_ui_text_api.Engine` contract. Its Latin, Vietnamese and CJK pipeline uses HarfBuzz for shaping, libunibreak for line and grapheme boundaries, and FreeType for glyphs. The UI core can use the contract independently. Each engine belongs to one thread and shares its font faces, shaped words and atlas across all layouts on that thread.

## Integration

A Zig host requests the text module with `.text = true` on its UI package dependency. The UI core receives the `gk_ui_text_api` module from the same package. Use that import inside the UI core and in the host so the runtime and the text engine share the same Zig types.

```zig
var text = try gk_ui_text.Engine.init(allocator, io, .{});
defer text.deinit();
try text.loadCatalog(gk_ui_text.bundled_catalog);
const engine = text.apiEngine();
const body = try engine.style("body");

const layout = try engine.layout(&.{
    .style = body,
    .text = "Tiếng Việt và 日本語。",
    .lang = "vi",
    .max_width = 240,
});
defer engine.release(layout.id);
// Collect engine.glyphs(layout.id), apply engine.takeUploads(), then draw.
```

Set `Options.text_scale` from the OS content size and call `setTextScale` when it changes. Rebuild active layouts after changing it. Canvas metrics use the scaled style size and the primary face’s natural line height. `Request.scale` controls bitmap raster resolution. Changing device zoom preserves the measured size, wrapping and baseline in either mode by default. With
`Request.shrink`, the engine may choose a new canvas em at a different zoom to keep its reduced device em
on whole pixels. `Layout.em` gives the chosen size.

## Shaping and layout

The engine replaces each invalid UTF-8 byte with U+FFFD, including bytes in a truncated sequence. It finds line and grapheme boundaries and itemizes each paragraph by script and font coverage. It tries to keep a whole grapheme in one font so the face can position combining marks. Paragraphs use a single base direction. For neutral paragraphs, each `Request.direction` can override the engine’s default interface direction.
Numeric strings retain digit order, and strong LTR paragraphs keep their LTR alignment in an RTL interface. SheenBidi and mixed-direction reordering are U7 work.

The engine shapes runs between word or legal line-break boundaries. Its shared four-way cache keys entries by face and variation, bitmap size class in 1/64 canvas pixels, OpenType features, script, direction, language and codepoints. It stores normalized advances and offsets in em units. The default is 1,024 sets. Short runs of up to 16 codepoints and 24 output glyphs share a fixed-stride cache. Longer runs use reusable scratch storage.

`Wrap.word` honors the Unicode line opportunities, including Japanese punctuation, and lets an indivisible word overflow if it exceeds the width of an empty line. Both wrapping modes trim trailing whitespace from each line’s advance and measured width. Hard breaks include CRLF, Unicode line separators and paragraph separators. `max_lines` caps the paragraph block and adds U+2026 when it fits, reshaping the surviving prefix at a grapheme boundary. Alignment uses the offered width, or the widest line for an unbounded block. The metrics width is the widest line’s advance.
`Engine.lines` returns each line’s width, signed inset, direction, and glyph and link-cell ranges. Glyph and link coordinates include
positive insets. The UI runtime applies the negative part for an overflowing wrapped line, including link hit testing. Unwrapped paragraphs also align independently to the UI box.

`prewarmAt` shapes and rasterizes a batch using the screen’s language, bitmap zoom, wrap width and line cap. It continues after individual `OutOfMemory` failures and returns the number of strings that failed. `prewarm` uses default requests and reports `OutOfMemory` if any strings failed. Prewarming releases its own pins after each string, so a batch can exceed the atlas budget and leave the most recently used glyphs resident. Apply `takeUploads` before opening the screen.

`prewarmSet` warms a character set rather than strings: `PrewarmSet{ .styles, .scripts, .glyphs, .lang, .scale }` takes
styles (empty = all; one whose fonts cannot be loaded is skipped), script presets (`latin`, `vietnamese`, `cyrillic`, `greek`,
`kana`), the distinct characters of a UTF-8 `glyphs` string, a language tag under 128 bytes and the bitmap scale. Glyphs
missing from the atlas are rasterized on worker threads (`Options.raster_threads`; null = up to three, 0 = engine thread
only, values above 7 are clamped to 7). `prewarmSet` returns when they are resident, with the number of glyphs that could not be made resident (the atlas had no
room, or an allocation failed; 0 when everything fit); `prewarmFinish` returns the same count and `prewarmSkipped` reads it
again. `prewarmStart` returns after loading the fonts and opening the atlas page, and cancels a warm still running (glyphs
it already merged stay resident); `prewarmPoll(max_glyphs)` then advances one
bounded step per call (analyze, wait for the workers, or insert at most `max_glyphs` glyphs) until it returns `.done`.
`prewarmFinish` waits for the warm in flight; the
engine thread rasterizes beside the workers while it waits. An error from a poll ends the warm and leaves the engine usable.
The engine stays single-threaded for callers: use it from one thread and keep it at one address while a warm runs (checked
in debug builds). While an async warm runs it owns the worker threads, so layouts in that time rasterize their own missing
glyphs one by one on the engine thread. Layouts and `prewarmAt` batch their missing glyphs the same way on the first miss;
only reserved layouts that games render per frame (`use_reserved_layout`, `reserve_layout`) rasterize inline, to keep their
zero-allocation promise. FreeType allocations made on worker threads are not in the `native_alloc` counts.

### Reserving capacity for changing strings

Call `Engine.reserveText` during setup after registering the styles the engine will use. For example, an
engine shared by counters and name labels might reserve:

```zig
try engine.reserveText(.{
    .classes = &.{
        .{ .max_text_bytes = 40, .max_glyphs = 40, .max_lines = 1, .layouts = 300 },
        .{ .max_text_bytes = 400, .max_glyphs = 400, .max_lines = 6, .layouts = 8 },
    },
    .atlas_entries = 513,
});
```

Set the top-level layout limits and leave `classes` empty to reserve a single class. With
`classes`, put the layout limits in each entry and keep the atlas settings at the top level.
Mixing both forms returns `error.InvalidReserve`. With all layout fields at their defaults,
an atlas-only call leaves layout classes as they were.
Shared shaping, line-breaking and ellipsis scratch uses the largest configured bound for each
dimension. Later calls can raise limits and slot counts by class index or append new classes.

- `max_text_bytes` bounds the UTF-8 sent to layout, including substituted arguments.
- `max_glyphs` counts shaped glyphs in the input, including whitespace and OpenType expansions. The
  engine reserves additional scratch for the ellipsis and a reshaped prefix.
- `max_lines` bounds retained lines per layout, after request truncation. It defaults to one line
  per possible input byte plus one. The engine sizes the shared line-breaking scratch from the
  input byte bound so it can inspect lines it later drops.
- Set `max_rich_styles` for attributed requests, using `0` for an empty style table.
  `max_objects` bounds inline objects per layout and defaults to the input byte limit. The engine
  budgets up to two decoration quads per glyph and one link cell per glyph or object.
- `layouts` sizes the pool for changing labels. Budget two per changing UI node across all screens,
  plus one spare for transient use, and any concurrent direct engine requests using the reserve.
  For `NodeHandle.reserveText`, the sum of the storage and argument byte budgets is a lower-bound
  hint capped at the largest class's byte limit. Each layout selects the smallest class by
  `max_text_bytes`, breaking ties by class index, that covers the hint, actual UTF-8 bytes, shaped
  glyphs, retained lines, rich styles, and objects. A node can move between classes as its text or
  wrapping changes. If no class meets every bound, the engine can use spare slot capacity in
  a class that meets the hint.
  Use `NodeHandle.reserveTextInClass` to pin an index. Direct requests can use
  `Request.use_reserved_layout = true` for automatic selection without a hint, or
  `Request.reserve_layout` for a hint or explicit index. The engine best-fits free slots within the
  selected class. When its slots are exhausted or no slot fits, the layout uses ordinary storage,
  which can allocate. Static nodes also use ordinary slots. A successful reserved
  request increments `Engine.stats().reserve_misses` once if it falls back or grows Zig layout scratch.
  Engine prewarming leaves the counter alone. Query a live handle with `Engine.isReserved`.
- `atlas_entries` is a soft cap on resident raster keys. A key includes the face, glyph, mode, and
  bitmap size and weight variants. Insertion at or above the cap evicts the least-recently-used
  unpinned entry. If every entry is pinned, insertion can grow the atlas within the configured
  page limits and increments `Engine.stats().atlas_over_budget` on success. To avoid growth,
  budget the full pinned set, including released layouts awaiting the next upload snapshot.
  Reserving after use preserves the atlas's existing entry slots. A later reserve can raise the
  cap and retains any larger cap already established.

`TextCapacity.sdf_pages` and `bitmap_pages` reserve CPU backing for each mode, defaulting to one
page per registered mode. Set these to cover the atlas pages needed by the pinned set.
`Options.atlas` limits the total pages in each mode. The engine tries placement and eviction on
existing pages first, then lazily allocates another configured page if necessary. A default
1024×1024 page uses about 2.06 MiB for the CPU pixels, upload snapshot, and tile ownership. The
first upload for a page still occurs when a glyph uses it.

With the default 1,024 sets and four ways, the fixed-stride shape cache takes one allocation of
about 2.9 MiB, independent of the text reserve. Each entry borrows the registered style feature
slice. The coverage table holds inline keys of up to eight codepoints. Reserve opens the
registered font chains and the requested rich face variants.

Reserve before the usual warm-up. In-budget updates reuse Zig storage when the glyphs fit the
reserved atlas pages and entry count. Warm all needed glyph variants, including the ellipsis,
bitmap sizes and weights, to avoid native rasterization allocations during updates. A never-seen
glyph rasterizes on its first use, and an evicted glyph rasterizes again on its next use. Apply
the dirty rows from `takeUploads` before drawing. HarfBuzz preallocates its buffer at reserve
time. Warming the language and shaping combinations also initializes its internal caches.
OS fallback can allocate when it discovers a new face or cmap. System faces that fail a coverage
probe are closed. Later text requests can exceed the text or layout reserve and grow storage.

See [UI stack §5](ui-stack.md#5-text) for the screen and node budgets.

## Rich text

Parse localized templates with `gk_ui_text.rich.parse` and pass the returned UTF-8 and attributes as `Request.text` and `Request.rich`. The grammar in [UI stack §5](ui-stack.md#5-text) is case-sensitive. Names accept ASCII letters, digits, underscores, hyphens, periods and colons. Size accepts a positive finite decimal followed by `%` or `em`, relative to the selected catalog style’s original size. `<style=name>` selects a catalog entry, including its chain, size, features and optional language. The parser retains enclosing paint attributes until their tags close. An opening brace starts a numbered argument slot. Diagnostics report a zero-based byte offset into the markup. An unclosed tag reports the end of input.

`rich.Builder` writes into caller-owned buffers and allocates no memory. Push attributes, append plain UTF-8 or inline objects, and pop to restore previous attributes. `Builder.argument` and `rich.substitute` insert values literally, including angle brackets, braces and backslashes. Templates parsed without values retain the three ASCII characters of each slot and record their codepoint ranges. `substitute` resolves those ranges into separate buffers and inherits the style at the opening brace. Gaps remain gaps. Run intervals are half-open Unicode scalar indices, and adjacent intervals with identical flattened styles coalesce. The builder interns flattened styles with a hash table. Parsed link names borrow the markup and builder link names borrow the supplied names. Other output borrows the supplied buffers.

`rich.Capacity.markup` calculates upper bounds. For N input bytes and T occurrences of `<`, reserve N plus the byte lengths of the argument values at every matching slot spelling for the clean text, T + 1 runs and flattened styles, and T stack frames. Reserve one slot per `{`, one object per `<icon=`, and one link per `<link=` up to 65,535 distinct names. For manually supplied buffers, reserve two u32 `style_lookup` slots per style. Run byte offsets are optional. `Capacity.alloc` accepts one arena for all tables. For substitution of a parsed template, reserve its text bytes plus all replacement bytes, its existing runs and styles, objects, links and slots, and zero stack frames.

`rich_wire` encodes the [versioned rich-text record](formats/rich-text.md) used in baked UI and locale data.
Games can call `rich_validate.importWire` with the original and translated markup and the project's
matching name tables. It returns the issues and a wire record when validation produces no errors.
Translated links keep their IDs from the source string. Use that record in the host's `lookupRich` callback. The wire must remain valid until the next locale change. A null lookup uses the baked source.
Invalid wire records log a warning and use the baked source.

Itemization splits for face and real emphasis, features, language, raster mode and bitmap size class. An interior shaping-style boundary supplies the paragraph via HarfBuzz’s item offset and length. Those cache entries additionally key on the catalog style and the five codepoints of context on each side used by HarfBuzz. Paint-only spans reuse the same shaped words as plain text. The first codepoint of a shaped cluster supplies tint, link, FX, decoration, synthetic weight and slant, and SDF size. SDF size scales the normalized glyph advance, offset and quad after shaping. A requested emphasis uses a real face or variation when the chain has one covering the cluster. The base style defines line metrics at a given size. Larger text can grow the line using those metrics and the requested line-height multiplier. Malformed run ranges, object entries and unrepresentable rich sizes return `InvalidAttributes`.

An attributed U+FFFC emits an icon quad in place of its shaped glyph. Advances, dimensions and bearings are em-relative. Baseline aligns the bottom, cap aligns the top to cap height, and center aligns the icon midpoint halfway between cap height and baseline. A vertical bearing moves the icon up. The surrounding line grows to enclose the icon. The engine suppresses adjacent soft breaks unless whitespace separates the icon from its neighbour. `nobr` suppresses soft breaks inside its span. Hard breaks still end paragraphs.

For attributed layouts, `richGlyphs(id)` returns a side array parallel to `glyphs(id)`, with kind,
one-based index into the flattened style table, tint, link, FX, cluster and logical reveal order.
Plain layouts return an empty side array. Request `.rich = .{}` to collect logical order for
unstyled text. `Layout.em` is the scaled base style size. Order is the zero-based codepoint index of the cluster, so marks and ligatures reveal together in reading order even when quads are emitted right-to-left. `linkAt` takes a layout-local point and returns the link for the shaped pen-advance cell under that point, or zero. Cells span the full line height and include linked whitespace between words. Icons and underline or strike rules share the quad stream and use no atlas entry.

For host drawing, combine quad RGBA8 with the node tint and pass it as vertex colour. Use `kind` to route icon IDs to the host’s icon texture and decoration quads to solid fill. Shear a synthetic italic quad horizontally around its `baseline` by `slant × (baseline − y)`. Apply synthetic `bold` to the distance field for fill, outline, glow and shadow. The per-side offset is `bold × sdf_px / 2` texels, so the total widening matches bitmap synthesis. Bitmap synthesis centers the emboldened FreeType outline before rasterization and caches the result as a separate atlas variant. Bitmap quads use ordinary coverage sampling. `em` supplies per-quad SDF antialiasing scale. A host can pass FX, logical order and time to a vertex or paint stage for wave, shake and fade without relayout. A typewriter can discard quads with `order >= reveal_until`. Layout coordinates and link hit testing describe the unanimated layout.

`rich_validate.validate` checks both sides, comparing occurrences of icon names, link IDs and argument indices. Named styles, palette colours, icons and effects resolve against supplied tables. It returns byte offsets for errors and warns on paint boundaries inside graphemes. Supply `Shaping` with the game’s font catalog and languages to also warn on shaped clusters such as ffi. The CLI runs both checks.

```sh
cd ui
zig build rich-check -- source.zon translation.json names.zon
```

Source and translation are JSON objects or ZON named-field literals mapping keys to strings. The optional names file is a ZON or JSON object with `styles` (font-catalog style entries), `palette`, `icons`, and `fx` (arrays of `name` and `value` records), plus optional `font_root`, `base_style`, `source_lang` and `translation_lang`. The CLI loads the bundled catalog, then adds supplied styles, and defaults to `body`. Errors produce exit status 1 and warnings alone produce status 0.

## Caret stops

`Engine.caretStops(&req, out)` lays a plain-text request out exactly as `layout` would and writes one `caret.Stop` per caret position into the caller's buffer, without a retained layout. It reuses the engine's scratch, so it allocates nothing once warm. `out` needs `req.text.len + 1` entries or the call returns `OutOfMemory`. Rich text, `shrink` and `max_lines` return `InvalidAttributes`, as does an engine whose vtable has no `caretStops`.

A stop has the UTF-8 byte offset, the line, the x of the caret and the line's top and bottom, in layout-local canvas pixels before the node's alignment shift (the runtime's `TextBlock.line_alignment`, the same shift it applies to glyphs). Stops are sorted by byte, one per offset. Each lies on a grapheme boundary and a shaping-cluster boundary, so a combining mark never separates from its base and a ligature such as ffi has no stop inside. The x is the leading edge of the cluster that starts at the offset, which is its left edge in a left-to-right line and its right edge in a right-to-left one. The last stop of a line is its trailing edge, and trailing spaces count: the stop after `ab  ` lies beyond the laid-out width, which excludes them. A soft wrap puts its offset at the start of the next line, so the caret cannot sit at the end of a wrapped line; a hanging space keeps its stop on the line it trails. An empty line has one stop. Each paragraph is one direction, as in layout, so stops run monotonically along a line. Mixed-direction reordering and caret affinity are U7 work with SheenBidi.

`caret.indexAt(stops, x, y)` returns the nearest stop to a layout-local point: `y` selects the line, `x` the stop. `caret.indexOfByte` finds the stop at or before a byte offset. `caret.rectAt` returns the zero-width rectangle spanning the line at a stop. `caret.selectionRects(stops, from, to, out)` fills one rectangle per line for a byte range, ending a line that continues at its last stop, so hanging whitespace is not highlighted.

## Rasterization and atlas

SDF is the default. FreeType renders an unhinted 48 px coverage mask and converts it to a distance field with its `bsdf` renderer, using a fixed 6 texel spread. The coverage pass resolves overlapping outlines. A face variation has one SDF glyph per glyph ID across style sizes and zooms. Bitmap styles render 8-bit coverage at the requested device size in FreeType’s 26.6 units.

The atlas defaults to four SDF and two bitmap layers at 1024 × 1024, for a 6 MiB maximum texture footprint. Configure the shared page dimension and the page count for each mode. Layers are allocated on demand and IDs keep the same mode and dimensions. On pressure, the atlas scores each rectangle by the most recent use of any glyph it overlaps. It chooses the oldest score among rectangles clear of pinned glyphs and evicts only entries that overlap the chosen rectangle. Scoring takes linear time in the number of tiles in the allocated pages of that mode. A glyph or working set that exceeds the budget returns `OutOfMemory` without evicting existing entries for that glyph. A glyph that FreeType cannot load or render keeps its shaped advance and emits no quad. The atlas caches up to 1,024 empty results by face, glyph, mode and raster size.

For each frame, build layouts, collect glyph quads, take and apply the uploads, then draw. `release` invalidates the handle immediately and queues its glyph references. The host can release a layout as soon as it copies the quads into its draw list. `takeUploads` applies queued releases before preparing the upload snapshot, so the rectangles remain protected through the layout phase. A mass relayout such as a language switch can return transient `OutOfMemory` if earlier releases still have pins queued. Retry after `takeUploads` applies the queued releases. Measure-only consumers can call the concrete engine’s `flushReleases()` when released quads are no longer needed, without preparing an upload snapshot. Uploads accumulate until the next `takeUploads` call.

The 32-bit layout handle supports up to 65,536 concurrent slots. Each slot cycles through 65,535 nonzero generations. Stale handles return no quads and ignore release until the slot cycles back to that generation. Discard handles after releasing them.

The allocator packs glyphs on an 8 × 8 texel grid. Padding protects atlas samples, including shader shadow offsets. The CPU keeps page pixels and a second bounded page buffer for upload snapshots, so its pixel storage can reach twice the texture budget. Occupancy, lookup and reference metadata are separate. On first eviction pressure the engine allocates a reusable age buffer of eight bytes per tile in one page. `takeUploads` coalesces dirty rows into one row-major rectangle per changed layer. The first upload initializes the whole layer. The returned rectangle and pixel slices stay valid until the next take, even if a later layout replaces an atlas entry.

`Engine.trim()` gives memory back under pressure (the engine plugin calls it on `low_memory`) and returns the bytes released: every dynamic atlas page that holds no pinned glyph is freed (its glyphs are evicted, the host's GPU texture stays), the age buffer is freed, the layout scratch lists are cut to what `reserveText` sized them to (to zero without a reserve), and the storage of released layouts outside the reserved classes is freed. Pinned glyphs, reserved layouts, baked glyph atlases and the word cache stay, and it does nothing while a warm runs. The next glyph that needs a freed page opens it again and uploads it whole, which allocates once: call it between frames, not in a reserved zero-allocation path.

Hosts upload one channel. Sample coverage directly for bitmap. For SDF, bilinearly sample the distance texture with a midpoint of 128/255. Prepend `#version 330` or `#version 100` to [sdf.fs](../ui/render/shaders/sdf.fs) to match the raylib vertex shader. Supply `spread = 6`, reciprocal atlas dimensions as `atlasTexel`, and an antialiasing half-width near `0.55 × 48 / (canvas size × device scale)`. Outline width, shadow offset and glow width are shader texels. Convert canvas-pixel style defaults using `48 / effective canvas size`. The metrics omit effect padding.

## Baked glyph atlases

A locale's glyphs can be rasterized at bake time instead of on device. `ui-glyph-bake` (in `ui/`) lays out every string
of a locale catalog (`GKLC`) and every UI literal with each SDF style identity of a baked bundle (`.uib` plus its font
catalog), adds digits, the locale's number symbols, `+ - − . , % ×` and `glyphs.zon` `.extra` for strings with
arguments, and writes one `<code>.gkga` per locale ([format](formats/glyph-atlas.md)). Bitmap styles are not baked in
v1 (a note). A character no font of a style covers is a warning by default: it is left out and rasterizes at runtime with
the OS fallback font. With `--strict` it is an error instead (same text, `error:`; the locale writes no atlas and the
tool exits 1), so a release build can fail on a status code rather than on stderr text. More pages than `--max-pages`, or a glyph larger than a page, is an error.

```
ui-glyph-bake --uib F.uib --font-root DIR (--loc DIR | --locale-blob CODE=FILE...) -o OUT
              [--fonts F.uib.fonts.zon] [--rich-names N.zon] [--config glyphs.zon] [--page-size 1024]
              [--max-pages 16] [--report FILE] [--depfile FILE] [--strict]
```

The report lists glyphs per face, pages, fill and bytes per locale. A font name the font root lacks resolves against the
bundled fonts, with a warning. The depfile lists every file read, one absolute path per line; a probed font path that
was absent is listed as `?PATH`, so creating that font later rebakes. `glyphs.zon` is `.{ .extra = "KMBT", .tables = .{ .{ .table = "Chat", .styles = .{"body"} } } }`:
`.tables` narrows the styles a table's strings are laid out with (all SDF styles otherwise). The asset bake runs the tool
per locale when a `.ui` folder sets `.glyphs` ([assets.md](assets.md#glyph-atlases)), with `--strict` for the locales its
`.strict` / `.strict_locales` name.

At runtime, `engine.loadGlyphAtlas(bytes)` registers the atlas as a reserved set (D90): its pages get atlas page ids
after the dynamic pages, are uploaded whole on the first `takeUploads` after the load, are never evicted and do not count
against the dynamic budget, so dynamic text keeps all of it. The pixels are borrowed from `bytes` (zero copy, D91): keep
them alive and unchanged until the set has retired. A baked glyph is found after the dynamic lookup misses, so a frame
pays one extra hash lookup and nothing else; `Stats.baked_hits` counts the hits and `Stats.rasterized` the runtime
rasters. Glyphs are bit-identical to what the runtime rasterizer would make, so baked and runtime glyphs mix freely.

Load the styles first. Faces are matched by font content hash against the files the registered styles and the engine's
default fonts name: the file at the face's recorded path first, the others (a renamed file) only while a face is still
unresolved, so an atlas of Latin faces never loads a CJK fallback font. The result is a `GlyphAtlasLoad`: `.loaded`, or
`.stale_raster` (the blob was baked by another raster version), `.page_size_mismatch` (the engine's `atlas.page_size`
differs), `.corrupt`, `.unsupported_version` or `.too_many_sets` (below), plus the glyph, page and unresolved-face
counts. Only `OutOfMemory` is an error. Anything not loaded logs one `gk_text` warning, changes nothing (the atlases
already loaded stay as they were) and leaves those glyphs to the runtime path, with identical output: stale data is
incomplete, never wrong.

Several atlases can be live at once, one per UI bundle (the bake makes one per bundle and locale); a glyph two of them
hold is served from the lowest set slot (which one is unspecified), with the same pixels. `unloadGlyphAtlas(bytes)` drops the atlas loaded from
`bytes` from lookup at once (allocating nothing); `unloadGlyphAtlases()` drops all. An unloaded atlas's pages retire, and
their ids are free again for pages of the same mode, at the first `takeUploads` with no layout still holding its glyphs
(a release queued in a frame keeps them through that frame's take, so that is at least two takes after the unload).
`glyphAtlasBorrows(bytes)` stays true until then; `glyphAtlasLoaded(bytes)` is true while it is live. So a bundle's
locale switch is: open the new pack, `loadGlyphAtlas`, `unloadGlyphAtlas` the old blob, switch the UI (the relayout hits
the baked glyphs), and close the old pack once `glyphAtlasBorrows` of it is false. At most `max_glyph_atlas_sets` (16)
atlases are live or retiring at once; a load past that returns `.too_many_sets`. A layout that is never released (a
persistent label laid out off the bridge) keeps its atlas retiring, and its slot taken, for as long as it lives.

The host does this bookkeeping with `host.asset_pack.GlyphAtlases`: `switchTo(engine, ui, code)` opens and verifies the
locale's pack (`.pack`, default `glyphs-{locale}`; opened once and shared by every bundle whose atlas it holds), loads
the bundle's atlas, and unloads the bundle's previous one, all or nothing; `collect(engine)` after each `takeUploads`
closes the packs no bundle uses that the engine no longer borrows. `deinit(engine)` unloads its atlases and frees the
packs: call it before the engine's `deinit` (declare the engine first, so `defer` runs it first), with no `takeUploads`
after it. The
lower-level `openGlyphAtlas` / `loadGlyphAtlas` return a `GlyphAtlas` whose `close(engine)` refuses (returns false)
while the engine borrows it.

## Fonts and fallback

The [sample ZON catalog](../ui/src/text/bundled/styles.ui.zon) defines an ordered font chain and size for each style. Optional fields include `mode`, `weight` and `width` variation axes, `italic`, `effects` and global HarfBuzz feature strings such as `"-liga"`. File references accept a face `index` for collections. The Gum importer’s `gum:Fonts/X.ttf:52:o0:regular:upright` names resolve lazily against `Options.font_root` and the configured default chain. `gum:Default:…` uses that chain directly. Imported styles can use FreeType synthesis on static regular fonts. Rich emphasis selects real faces first. Synthetic italic and SDF bold use per-quad paint metadata.

Embedded compressed assets and configured font files are resolved on first use. The engine maps readable files through Zig I/O. It decompresses each zstd font once into a page-backed region that it shares across face indices and variations. The options’ font paths, asset bytes and fallback provider must outlive the engine.

The engine checks every face in the style chain for nominal glyph coverage. Characters with the Unicode 18.0 `Emoji_Presentation` property skip OS fallback. Text-presentation symbols such as ™, ♥, ▶ and ✔ can use monochrome system faces. An uncovered character normally uses the primary face’s `.notdef` glyph and advance. If a fallback face supplies the base of a partially covered grapheme, it shapes the whole grapheme and supplies any missing glyphs in it. An empty `.notdef` outline emits no quad. VS16 sequences keep the monochrome base glyph or its `.notdef` result, with the variation selector handled by HarfBuzz. Color and SVG font tables are excluded, and emoji font families are rejected.

After the chain, the cluster’s script ranks first, followed by request language and style. The engine tries at most 32 distinct OS faces per search. Android reads `/system/etc/fonts.xml` and opens `/system/fonts`, using collection indices and family language tags such as `und-Thai`, `und-Kore`, `und-Jpan`, `und-Hans` and `und-Hant`. The desktop test provider enumerates a configured directory in filename order and exposes face zero. On the first search it reads and caches nominal cmap coverage from candidate fonts, opening full faces only for files that cover the cluster. `FallbackProvider.ios` is the CoreText stub.

The engine closes newly opened faces that lack coverage. It keeps separate bounded caches of 4,096 negative cmap results each for chain and system faces, keyed by font file, face index and codepoint. A second cache holds up to 4,096 coverage results by style, language and codepoint or grapheme. Clusters longer than eight codepoints bypass that cache. If no face covers a grapheme, the base codepoint can get its own search to preserve legible base characters.

The bundled Noto sets cover base Latin, Vietnamese and the shipped Japanese sample strings and kana. Generate each game’s language subsets from its own string table. Supply plain UTF-8 with one resolved string per line. The tool retains base Latin, Vietnamese and common punctuation as well as the table’s characters, and HarfBuzz retains the needed layout and variation data.

Both the bundled and test subsets use the variable fonts from Google Fonts commit `cc5661d43cd4f9aad5567033a8e15ca28dc35c86`. For regeneration, save the two upstream files with the names below under `ui/artifacts/inputs/`. The demo loads the embedded bundles and symbol font. Only font regeneration requires the upstream files. The rich demo uses the committed Latin, Japanese and italic fixtures for its text.

| Local filename | Pinned source | SHA-256 |
|---|---|---|
| `NotoSans.ttf` | [Noto Sans (width and weight)](https://raw.githubusercontent.com/google/fonts/cc5661d43cd4f9aad5567033a8e15ca28dc35c86/ofl/notosans/NotoSans%5Bwdth,wght%5D.ttf) | `bfb7bb691513f12e734dc346c03a03f784912432d7e3fa8e56efcf906fe86b3d` |
| `NotoSansJP.ttf` | [Noto Sans JP (weight)](https://raw.githubusercontent.com/google/fonts/cc5661d43cd4f9aad5567033a8e15ca28dc35c86/ofl/notosansjp/NotoSansJP%5Bwght%5D.ttf) | `c2f3b4d463500a2ddcd3849cded1fceeb9fd6d1c32e6cbecd568453ba50fc68f` |

Regenerate the bundled fonts and test fixtures from the repository root. The test commands use `hb-subset` from HarfBuzz 14.1.0. The first three lines of the bundled string table match the demo paragraphs. The remaining characters and ranges cover test cases for CJK, combining marks, ellipsis, whitespace and malformed UTF-8, as well as the demo’s symbol sample.

```sh
cd ui
zig build font-pack -- artifacts/inputs/NotoSans.ttf src/text/bundled/strings.txt src/text/bundled/NotoSans.ttf.zst
zig build font-pack -- artifacts/inputs/NotoSansJP.ttf src/text/bundled/strings.txt src/text/bundled/NotoSansJP.ttf.zst

mkdir -p artifacts/fix-wave3
{
    head -n 3 src/text/bundled/strings.txt
    printf '%s\n' '山次©™♥▶✔' 'ấ̂́…�'
} > artifacts/fix-wave3/test-strings.txt
for font in NotoSans NotoSansJP; do
    hb-subset "artifacts/inputs/${font}.ttf" \
        --text-file=artifacts/fix-wave3/test-strings.txt \
        --unicodes+=20-7E,2003,3000 --notdef-outline \
        --output-file="src/text/testdata/${font}-test.ttf"
done
```

| Face | Original bytes | Bundled subset bytes | Bundled zstd bytes | Test subset bytes |
|---|---:|---:|---:|---:|
| Noto Sans | 2,049,096 | 176,116 | 96,761 | 68,004 |
| Noto Sans JP | 9,589,900 | 255,980 | 143,301 | 61,284 |
| idle-001 Alegreya Sans Black, sample pack | 267,756 | 64,472 | 32,741 | |

The Arabic shaping test uses a subset of Fedora’s Noto Sans Arabic variable face from `google-noto-vf` for U+0628, which retains its joining forms and dot glyph. The italic fixture subsets the Fedora `google-noto` Noto Sans Italic face for the text `Real italic`. Both were generated with `hb-subset` 14.1.0, `--notdef-outline` and `--name-IDs=0,1,2,4,6,13,14`. The fixtures carry the Noto OFL notice.

### Font sets

A game that changes locale may need other fonts: a Latin pixel face for English, a Japanese face for Japanese, a Thai fallback. A font set is a named list of font changes the game makes current at run time. Styles keep their names and ids, so no screen is recreated.

```zig
try text.addFontSet(.{
    .name = "ja",
    .variants = &.{
        .{ .style = "title", .fonts = &.{.{ .path = "NotoSansJP.ttf.zst" }}, .size = 24 },
    },
    .fallbacks = &.{.{ .path = "NotoSansJP.ttf.zst" }}, // appended to every other style's chain
});
// Later, on a locale change, before the screens relayout:
_ = try text.useFontSet("ja"); // null returns to the fonts the styles were registered with
```

A `FontVariant` replaces the font list of one registered style and may also replace its `size`, `weight`, `width`, `features` and `language`. `fallbacks` are added after the chain of every style, including styles a variant already changed and styles added while the set is active. A style that no variant names keeps its own fonts. A catalog can declare sets too: a top-level `.font_sets = .{ .{ .name = "ja", .variants = .{ ... } } }` beside `.styles`. Games that bake their UI call `addFontSet` after the engine exists. A font that only a set names must be in the assets the engine has (the `assets` passed to `createEngine` or `Options.assets`), as no style names it. A style the engine imports lazily from a `gum:` name keeps its own fonts unless a variant names it, which needs the style imported before `addFontSet`; it gets the set's fallbacks like any other style. The default fonts stay available to every set.

`useFontSet` returns whether the current set changed (false when `name` is already current, and nothing is done). It opens the fonts the switch needs first, so a failure leaves the old fonts in effect: `error.UnknownFontSet` for an unknown name, `error.FontLoad` when none of the fonts of a style the switch changes can be opened (a misspelled path), and `error.OutOfMemory`. A running async prewarm ends. Then it drops what the old fonts left behind and keeps the rest:

| Cache | After a switch |
|---|---|
| Style ids, shaped words of faces another style still names, baked glyph atlases | Kept |
| Coverage results of the styles the switch changed | Dropped (they name the old chain) |
| Shaped words and atlas glyphs of faces no style names any more | Dropped; a glyph a live layout still pins goes once that layout is released, and `trim` frees the pages |
| Opened faces and font bytes | Kept, so switching back reopens nothing. Mapped files cost only the pages touched; a decompressed asset stays in memory |

The live layouts are stale, as after `setTextScale`. `ui.Screen.useFontSet(&engine, name)` switches and calls `refreshText` for that screen, also when the engine already has that set current, so with several screens on one engine call it on each. Texts are laid out once, at the next frame, so a font set and a locale switch in the same frame cost one layout per text whatever their order. Call `prewarmSet` for the new language right after the switch (a Japanese glyph set, a `Request.lang`) so the first frame does not rasterize. A baked glyph atlas resolves its faces against the styles in effect, so make the font set current before `GlyphAtlases.switchTo`.

The switch allocates: new faces and font bytes, the chain lists of styles that gain fallbacks (kept until the next switch) and a few scratch arrays. Once the new text is warm, layouts allocate nothing again (a test counts bytes over warm frames after switching to a Japanese set and back).

## Verification

Run `zig build test --summary all`, `zig build text-bench`, `zig build text-demo` and `zig build cross` from `ui/`. The demo is controlled by the `renderer` build option and exports plain samples to `artifacts/u3-demo/` and the EN, VI and JA rich samples and a synthetic-bold outline comparison to `artifacts/u3b-fix/`. It uses surfaceless EGL on Linux when available. The cross step is a Debug compile check (`-Dcross-optimize=safe` for libraries to ship) for Android arm64 and x86_64 at API 29 and iOS device and simulator arm64. Each iOS output directory contains the Zig and native C/C++ archives. The cross symbols exercise the module and are verification entry points.

The tests embed the corpora from the pinned Unicode 18.0 UCD dependency and load the checked-in font fixtures. With libunibreak 8.0.1 they produce **19,174/19,346** line-break and **843/853** grapheme-break passes and pin the exact mismatch sets. The same library on its supplied Unicode 17.0 corpora produced 19,196/19,338 and 766/766, respectively. The differences below group the Unicode 18 mismatched boundaries by their expected rule.

| Rule | Observed difference | Count |
|---|---|---:|
| LB12.1 | Extra break at glue, for example U+3000 before U+16FE4 | 9 |
| LB15.4 | Extra break before a closing quote in Chinese context | 2 |
| LB16.0 | Extra break between a closing character and small kana | 12 |
| LB20.1 | Extra break after a soft hyphen before an ambiguous class | 18 |
| LB21.04 | Extra break before a conditional Japanese starter such as U+3041 in default mode | 141 |
| LB25.04 | Extra break in the closing punctuation and currency context of a number | 1 |
| LB31.01 | Missing default break after small kana in four contexts | 4 |
| GB9.3 | Extra break in updated Indic conjunct-linker cases | 10 |

Six interleaved ReleaseFast `zig build text-bench` pairs compared the integration through the
glyph side array with `392ca7a`. Both checkouts ran on CPU 2 of an Intel Core i5-13600KF, reversing
the order in alternate pairs. Each warm run laid out 200 strings over 101 measured frames.
Cold runs used 15 fresh engines per case. Times are medians of six run results, with the span
of run medians in parentheses. Paired changes use the median and span of the six within-pair
percentage changes. The ranges include one slower integration run.

| Workload | `392ca7a` | Integration | Paired change |
|---|---:|---:|---:|
| Warm plain screen, median / p95 (µs) | 655.5 / 672 (650–667) | 630 / 637 (624–886) | −3.82% (−4.69% to +32.83%) |
| Warm rich screen, median / p95 (µs) | 736.5 / 748 (732–750) | 766.5 / 789 (756–1,109) | +3.17% (+2.13% to +51.30%) |
| Cold plain Japanese, median (µs) | 30,534 (30,003–30,946) | 30,446 (30,412–35,353) | −0.04% (−0.70% to +15.23%) |
| Cold rich Japanese, median (µs) | 33,848 (33,310–34,069) | 33,528.5 (33,385–35,104) | −0.58% (−1.28% to +3.04%) |
| Cold plain Japanese, median Zig bytes/layout | 2,336,868 | 2,333,832 | |
| Cold rich Japanese, median Zig bytes/layout | 2,344,020 | 2,344,116 | |

The median within-pair warm plain change was −25 µs. The warm benchmark cases allocated zero Zig
bytes per frame and recorded 262,600/262,600 shaped-word cache hits in every run. Each case used one
1 MiB atlas layer.

The retained 200-string tests include glyph access and release. Both allocated zero Zig bytes and
produced zero uploads across nine warmed frames. Initial font mapping and zstd decompression, cache misses and rasterization can allocate inside native libraries. The engine retains Zig scratch buffers and layout slots at their observed high-water marks. New strings, glyph variants or concurrency beyond the warmed working set may grow that storage.

## Licences and notices

Runtime dependencies are HarfBuzz 15.1.0 (MIT, including the Microsoft USE notice), FreeType 2.15.0 (FreeType License), libunibreak 8.0.1 (zlib) and zstd 1.5.7 (BSD-3-Clause). Unicode License V3 covers the HarfBuzz and libunibreak Unicode data and the Unicode 18.0 test corpora. The demo also uses raylib 6.2 (zlib) and a subset of [Adwaita Mono](../ui/tools/text_demo_assets/OFL.txt) for its symbol sample. The Latin, Japanese, Thai, Korean and Arabic test fonts are [Noto subsets](../ui/src/text/testdata/OFL.txt). The HarfBuzz subsetter and zstd compressor are built only for the font-pack tool. Include the [native licences](../ui/src/text/notices/) and [Noto OFL and copyright notice](../ui/src/text/bundled/OFL.txt) when distributing the corresponding binaries or fonts.

Portions of this software are copyright © 2026 The FreeType Project (www.freetype.org). All rights reserved.
