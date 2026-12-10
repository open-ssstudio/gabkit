# Unified asset bake

`gk-asset-bake` turns one asset root (a folder of source files) into packs, typed ids and generated Zig sources. It is
incremental: a second run with nothing changed says so and writes nothing, and changing one file bakes only the assets
that depend on it. The runtime side is `gk_assets` (headless: std and `gk_hash` only); the SDL host opens a pack through
`host.assets`.

Pack format: [`formats/asset-pack.md`](formats/asset-pack.md). The per-kind bakers it drives are existing libraries:
sprite-bake ([anim.md](anim.md)), loc-bake ([loc.md](loc.md)), the config baker, particles validation and `ui-bake`
([ui-stack.md](ui-stack.md)); the mesh kind uses cgltf and meshoptimizer inside the baker ([3d.md](3d.md#libraries)).

## Asset root

The kind of an asset comes from its extension or its folder name.

| Source | Kind | Notes |
|---|---|---|
| `*.png`, `*.jpg`, `*.jpeg` | `texture` | |
| `*.ogg`, `*.wav`, `*.flac`, `*.mp3` | `audio` | Packed as is |
| `*.ttf`, `*.otf`, `*.ttc` | `font` | Packed as is |
| `*.fx.zon` | `particles` | Validated with `particles.load` |
| `*.table.json`, `*.table.csv` | `config_table` | Needs `.table` in its sidecar |
| `*.constants.json` | `config_constants` | |
| `<name>.sprites/` | `sprite_set` | Frames or a sheet plus `sprites.anim.zon` (sprite-bake input) |
| `<name>.loc/` | `loc` | Lokate GabKit output folder (loc-bake input) |
| `<name>.ui/` | `ui` | `*.ui.zon` and `fonts.zon`; baked with `ui-bake` |
| `*.gltf`, `*.glb` | `mesh` | Static meshes baked to a `GKMS` blob ([mesh.md](formats/mesh.md), [3d.md](3d.md)); external buffers are inputs, not assets (list `.bin` under `.ignore`); every image must be a standalone `texture` asset, in any pack (load that pack before using the mesh). A package that depends on GabKit builds the baker without mesh support unless it passes `.mesh = true` ([3d.md](3d.md#libraries)) |
| `*.scene.zon` | `scene` | A scene or prefab, flattened to a `GKSC` blob and `gen/scene_<name>.zig` ([scene.md](scene.md)); its game components need `.scene_components` on `addAssets` |
| anything else | error | Give it a sidecar `.kind = .raw`, or list it under `.ignore` |

Files starting with a dot are skipped. The asset name is the file stem (`hero.png` gives `hero`, `balance.constants.json`
gives `balance`); `.name` in a sidecar overrides it. Two assets of one kind with one name, or any two paths with one id,
are bake errors that name both files. A `.ui` folder's own images and fonts are also scanned as assets.

## Import settings

Settings layer, later overriding earlier, field by field:

1. the defaults in the settings struct;
2. `folder.import.zon` in each directory from the root down (nearer folders override farther ones);
3. the asset's sidecar `<file>.import.zon` (`hero.png.import.zon`, `hero.sprites.import.zon`).

All files are Zig object literals. Unknown keys, unknown kinds, a sidecar with no asset and a settings file that does not
parse are errors that name the file (with line and column when known).

`folder.import.zon` fields: `.pack` (default pack of the folder and below), `.ignore` (file suffixes skipped here and
below, no dot added), `.seal` (see [Sealing](#sealing)), and one optional struct per kind (`.texture = .{ .astc = .@"4x4" }`)
that sets defaults for that kind. Sidecar fields: `.pack`, `.name`, `.kind`, `.seal` plus the kind's own settings.

| Kind | Settings (default) |
|---|---|
| texture | `.filter` linear\|nearest (linear), `.mips` (false; true by default for a texture a mesh's glTF names, unless its import file says otherwise or it is ASTC, which has no mip chain yet and gets a warning), `.premultiply` (false, PNG), `.astc` none\|4x4\|5x5\|6x6\|8x8 (none, PNG), `.max_size` (0: keep) |
| sprite_set | `.format` png\|caelus\|aseprite, `.manifest`, `.descriptor` ("sheet.json"), `.image`, `.page_size` (2048), `.padding` (1), `.premultiply` (true), `.scale` ("" or "0.5", "1/2"), `.astc`, `.png_fallback` |
| audio | `.stream` (false): sets the stream flag |
| font, particles, raw | none |
| config_table | `.table` (required: a schema name registered with the baker), `.index` auto\|sequential\|ranges\|sorted, `.deps` (stems of tables it references), `.keys` (name of a generated key enum) |
| config_constants | `.f32` (false) |
| loc | `.fallback` source\|key, `.missing` warn\|err, `.pseudo`, `.length` |
| ui | `.fonts`, `.palette`, `.rich_names`, `.verify` (true), `.glyphs` (off; see [Glyph atlases](#glyph-atlases)) |
| mesh | `.optimize` (true): vertex cache, overdraw and vertex fetch reordering. `.flat` (false): merge the corners of a flat-shaded model that share a position, texture coordinate, colour and skin weights, and mark its primitives flat (GKMS version 3: the pixel stage shades the facet normal, so the stored normals are placeholders; a primitive whose material has a normal map is left alone with a warning; [3d.md](3d.md#flat-models-gkms-version-3)). Off, the output is unchanged. Vertex-animation texture (a skinned file; [formats/vat.md](formats/vat.md)): `.vat` (false) adds a `vat` pack entry (kind 16, `assets.vatId(mesh id)`) beside the mesh and animation container; `.vat_fps` (30, 1 to 240), `.vat_clips` (names, in order; empty: every non-additive clip), `.vat_once` (clips that are one-shots; the rest loop), `.vat_skin` (0), `.vat_max_size` (4096, 256 to 16384: the texture side limit, a bake over it fails). With `.vat` off the output is unchanged. `.shadow_ratio` (0 = off, up to 1): bake a simplified shadow caster list for each primitive (GKMS version 4: vertices merged by position, about this share of the triangles kept; 0.25 is a good start for a crowd; alpha-masked primitives keep the full list; [formats/mesh.md](formats/mesh.md#shadow-casters-version-4), [3d.md](3d.md#shadow-caster-meshes)). With it 0 the output is unchanged |

The default pack is `main`. Every asset belongs to exactly one pack; a pack is a scope loaded together (a boot pack, a
level pack).

## Running it

```bash
zig build asset-bake -- SOURCE OUT [--check] [--verbose] [--cache DIR] [--ui-bake EXE] [--glyph-bake EXE] [--seal-key FILE] [--pack NAME]...
```

`OUT` receives `<pack>.gkpack` per pack, `assets.zig`, `gen/*.zig` and `asset-bake.outputs`. `--check` changes nothing (it
creates no cache, no scratch files that stay) and exits 0 when running the bake would leave every output byte-identical
(a fresh clone with no cache is current), 2 when an output would change, 1 on errors. `--cache` defaults to
`OUT/.asset-cache` and must be a different directory than OUT. A check takes no lock, so it can run next to a bake; its
UI scratch space is `<cache>/tmp-check/` (a bake's is `<cache>/tmp/`, cleared under the lock; leftovers of a killed check
older than a day are cleared too), and each run deletes only the scratch directories it made.
`--ui-bake` is the `ui-bake` executable of the `ui/` package, needed only when the root has `*.ui` folders (`ui/` and
the root packages depend on each other, so the bake runs it as a subprocess). `--glyph-bake` is that package's
`ui-glyph-bake`, needed only when a `.ui` folder sets `.glyphs`. `--seal-key FILE` is the key of [Sealing](#sealing). `--pack NAME` requires that pack to exist.

All bakers report through one diagnostic format, `path[:line:col]: error|warning: message`, sorted by location; the
output of the third-party bakers' logging is captured into it. A bake with errors writes nothing and leaves the previous
outputs in place.

### In a game's build

```zig
const assets = gabkit.addAssets(b, gabkit_dep, .{
    .source = b.path("assets"),
    .packs = &.{ "main", "boot" },
    .ui_bake = ui_dep.artifact("ui-bake").getEmittedBin(), // only with *.ui folders; inside addGame's create_game, build it once in build()
    .glyph_bake = ui_dep.artifact("ui-glyph-bake").getEmittedBin(), // only when a *.ui folder sets .glyphs
    .imports = &.{.{ .name = "gk_ui", .module = gk_ui }},   // what the generated bindings import
});
exe.root_module.addImport("assets", assets.zig_module);      // typed ids
exe.root_module.addAnonymousImport("main.gkpack", .{ .root_source_file = assets.pack(b, "main") }); // or install it
```

`addAssets` snapshots the source folder, runs the baker as a build step and exposes `directory` (all outputs),
`pack(b, name)` and `zig_module`. Its incremental cache lives in the build's local cache, `asset-bake/<cache_name>` (so `--cache-dir` and
`ZIG_LOCAL_CACHE_DIR` apply, and nothing is written into the source tree). `cache_name` defaults to a hash that identifies `source` (owning package and path, or the generated-file index);
for a generated source (the output of another build step) that is its index in the build graph, so adding or reordering steps renames the default, starts a cold cache and orphans the old directory: pass `.cache_name` explicitly there. Two `addAssets` calls in one build need different names, because two roots sharing a
cache would prune each other's objects. A call that repeats an earlier name with the same source, packs, `ui_bake`, `glyph_bake` and baker
(the same `.baker`, or the default baker of the same core package with the same options apart from `target` and `optimize`)
shares the earlier bake instead: `host.addGame`'s `create_game` runs once per profile, and both profiles get one bake, each
with a typed-id module importing its own core. The same name with different settings is a build error. The Zig build cache still skips the whole step when the source did not change.
Hence an edited file bakes only its own asset even though the step reruns: `1 baked, 12 cached`.

A game with its own config schemas builds its own baker executable around `gk_asset_bake` (`tools/asset-bake/root.zig`,
with its `TableDef`s as `main.zig` does) and passes it as `.baker`. The stock executable links the demo schemas of
`tools/bake/demo_schema.zig`. A game with scene components passes its types file as `.scene_components` instead, and the
build compiles the baker with it ([scene.md](scene.md) "Game components"). A game that needs both builds its own baker
around `cli.main(init, .{ .tables = .., .scenes = &scenes })`, with `const scenes = scene_bake.sceneDef(components)` as
`tools/asset-bake/scene_main.zig` does.

## Incremental cache

Every asset has a 128-bit key over: the baker version, the baker executable's own content hash (a game's own baker built
around `gk_asset_bake` gets this too, unless it sets `Options.identity`; failing to hash the executable is an error), the
kind, the canonical effective settings, the path and name, and the bytes of every input file. What counts as an input is
decided per kind: a texture, audio, font, particles, raw or config file is the file itself; a sprite folder and a loc folder
are their top-level files (dot files included, as sprite-bake reads them); a UI folder is every file below it except
sidecars (`ui-bake` may open any of them). For tables the key also holds the schema id and the keys of the tables they depend on.

A UI bundle also reads files outside its folder (a palette or rich-names file named with `../`, textures and fonts its
documents reference). `ui-bake --depfile` lists every file it read; the list is stored in the cache as `deps/<key>.txt`
and the next run folds those files' contents (or their absence) into the bundle's key, so editing any of them rebakes it. A file
inside the asset root is recorded relative to it (so the record is valid for any copy of the project: the build system
hands the baker a new snapshot directory per source change), a file outside stays an absolute path. If an input changes
while the bundle is being baked (a file time newer than the start of the bake), the result is used for this run but not
cached, no run state is saved, and a warning says to bake again.
(Font files named in `fonts.zon` are only names to the bake and are not inputs.)

Baked results are objects `objects/<key>.gkobj` in the cache directory (checksummed; a damaged object is a miss), written
through a unique temporary file and renamed. A run holds an exclusive lock on the cache directory (`lock`) from start to
end, so concurrent bakes that share a cache take turns. A run:

1. scans and keys everything; if the aggregate key matches `state.txt` and every output file still hashes as recorded,
   it prints `up to date (N assets, M packs, nothing to do)` and stops;
2. otherwise bakes the assets without an object, assembles the packs, and writes only outputs whose bytes differ, each
   through a temporary file and a rename (a running game or a watcher sees the old file or the new one);
3. deletes outputs listed in `asset-bake.outputs` that no longer exist (a deleted source removes its entries, generated
   files and, when empty, its pack) and prunes everything in `objects/` and `deps/` that this run did not use.

On a file system without locks the run warns and continues unlocked; concurrent bakes sharing such a cache are then not
safe. On Windows, replacing an output fails with an access error while a process holds the file open without delete
sharing (a game that has mapped or opened the pack); the hot-reload watcher (A3) has to open packs shareably or bake into
a separate directory.

Pack names and output file names that differ only by case are errors (they would collide on macOS and Windows).
File-system failures are reported with the path and the operation (`out/main.gkpack: error: cannot write: ...`).

Warnings are stored with each object and replayed when an asset is taken from the cache, except on the no-op fast path.
Outputs are deterministic: a fresh bake into another folder is byte-identical.

### Glyph atlases

A `.ui` folder whose settings set `.glyphs` gets one baked glyph atlas per locale of a `.loc` folder
([text.md](text.md#baked-glyph-atlases), [format](formats/glyph-atlas.md)):

```zig
// menu.ui.import.zon
.{ .glyphs = .{ .loc = "loc/ui.loc", .config = "glyphs.zon", .page_size = 1024, .max_pages = 16 } }
```

`.loc` is the `.loc` folder's path from the asset root (required to turn the feature on), `.config` a `glyphs.zon`
relative to the `.ui` folder, `.font_root` where the font map's files are (relative to the `.ui` folder, default the
folder itself; a name not found there is looked up in GabKit's bundled fonts), `.pack` the pack name with `{locale}`
in it (default `glyphs-{locale}`), `.max_pages` (16) and `.page_size` (1024, which must equal the runtime engine's
`atlas.page_size` or the atlas is ignored at load). A layer that sets `.glyphs` replaces the whole struct.

`.strict = true` makes every locale's atlas bake fail on a character no font covers (`ui-glyph-bake --strict`): the bake
exits non-zero and the diagnostic is the warning's text as an `error:`. `.strict_locales = .{ "en", "ja" }` does the same for
the listed locales only, so a game makes its shipped locales strict and keeps `pseudo`, `length` and dev locales lenient
(`.strict = true` includes those). A code in `.strict_locales` that the bundle does not bake is an error. The setting is
part of each atlas's key, so making a locale strict rebakes it.

The bake adds a virtual asset per locale, `<ui path>#glyphs/<code>`, for every locale `languages.json` lists (plus
`pseudo` and `length` when the loc folder bakes them), each a `glyph_atlas` entry (kind 17) with id
`gk_assets.glyphAtlasId(ui id, code)` in its own pack. Its key is the glyph baker's content hash, the bundle's baked bytes,
that locale's baked catalog alone and the files the tool read (font files, `glyphs.zon`, rich names, recorded like a
UI bundle's dependencies), so editing one Japanese cell rebakes the catalog and the `ja` atlas only. Uncovered
characters are warnings (errors for strict locales); overflowing `.max_pages` is an error. The generated module lists the atlases in `entries` (no
enum: find them with `glyphAtlasId`). At runtime, `host.asset_pack.GlyphAtlases.switchTo(engine, ui_id, code)` opens the locale's
pack (its `.pack` pattern, default `glyphs-{locale}`) and loads it before the UI switches locale
([text.md](text.md#baked-glyph-atlases)).

## Ids and the generated module

`assets.zig` holds `Pack` (an enum of the packs), one `enum(u64)` per kind (`Texture`, `SpriteSet`, `Audio`, ...) whose
tags are the ids (`assets.Texture.hero.id()`), an `entries` table (`path`, `id`, `pack`) and an `@import` of every
generated per-asset source (`gen/config_table_units.zig`, `gen/loc_ui.zig`, `gen/sprite_set_hero.zig`,
`gen/ui_menu.zig`, ...). Ids are `gk_assets.idOfPath(path)`; a collision is a bake error.

## Runtime (`gk_assets`)

```zig
const pack = try gk_assets.Pack.parse(bytes); // bytes 16-aligned; validates once
const a = pack.findKind(ids.Texture.hero.id(), .texture) orelse return error.Missing;
```

`find` is a binary search over the table with no allocation; `at(i)`, `len()` and `verify()` (checks every content hash,
O(bytes): a load-time or debug check) complete the API. Sealed entries read as empty until `unseal` ([Sealing](#sealing)). Texture payloads parse with `gk_assets.texture.parse`.

The SDL host helper is `host.asset_pack`: `Pack.open(allocator, "main.gkpack")` reads the file through `host.assets` into
aligned memory; `payload(id, kind)`, `loadTexture(drawer, id)` (PNG, JPEG and ASTC) and `spritePages(set, astc, out)`
(into caller slices) read from it; `close` frees it. `loadTexture` returns the texture with its filter, premultiplied flag
and baked size; called inside `Game.frame` it returns a deferred drawer token, valid for drawer APIs only (see
[host.md](host.md) "No GPU work mid-frame"). The helper reads packs from the `host.assets` root (APK assets on Android). The horde demo
(`host/tools/horde.zig`) embeds its pack and uses `gk_assets.Pack` directly (no `host.assets`), because it has no asset
root at run time.

## Sealing

Sealing encrypts chosen pack entries at bake time, so that unzipping the APK and opening the pack in a hex viewer does not
show your tables, prices or drop rates. It also makes an edited entry fail its check, with one condition (see
[Tampering](#tampering)). It is friction against casual extraction, nothing more: the key ships inside the game, so anyone who pulls it out of the binary, hooks the decrypt call
or dumps memory after load can read the data. Godot and Unreal work the same way. Anything worth money still belongs on
the server.

**Choose entries.** `.seal = true` in an asset's sidecar or in `folder.import.zon`, where it applies to that folder and
below and a nearer file or folder overrides it (`.seal = false`). All the entries an asset produces (sprite pages, locale
blobs) follow it. The baked glyph atlases of a UI bundle are never sealed (the text engine loads them without a key).
The bake warns when one pack holds more than 8 MiB of sealed entries, because they are decrypted when the pack loads.

**One key per game.** `zig build pack-key` creates `secrets/pack.key` (64 hex digits) or keeps the one that is there. In
a game's build, call `gabkit.addPackKeyStep(b, gabkit_dep, .{})` to get the step. `secrets/` is in GabKit's `.gitignore`: add it to
yours, and keep the key in a CI secret and a backup. A lost key only means making a new one and baking again, because no
player data depends on it. Use the same key for every build, or every release changes every sealed pack.

```zig
// build.zig
const assets = gabkit.addAssets(b, gabkit_dep, .{ .source = b.path("assets"), .packs = &.{"main"}, .seal_key = b.path("secrets/pack.key") });
exe.root_module.addImport("pack_key", assets.key_module.?);
// game
var key = @import("pack_key").key();
defer std.crypto.secureZero(u8, &key);
var pack = try host.asset_pack.Pack.openKeyed(gpa, "main.gkpack", &key, &assets.sealed.main); // assets = the typed-id module
```

`openKeyed` needs that list (an empty one is `error.NoExpectedSealed`) and refuses a pack where an id of it is stored in plain
text (`error.NotSealed`) or is missing (`error.NotFound`). It checks the content hashes, then decrypts the sealed
entries where they sit in the loaded pack. There is no second copy, no per-frame cost and no allocation. Views stay slices of the
pack. An entry cannot be read partly or streamed before that, because the check needs the whole entry. The bake writes the
list of the ids it sealed into `assets.zig` as `sealed.<pack>` (only when something is sealed).

A sealed entry of a pack that is not unsealed is an error, not an empty slice: `host.asset_pack.Pack.payload`, the texture and sprite
helpers, `Pack.get` and the hot reload `watch*` calls return `error.Sealed`. (`Pack.find` and `findKind` keep returning an `Asset`, with an
empty payload and `locked` set.) A wrong key or a changed byte is `error.AuthenticationFailed`. A pack that failed is not usable:
the entries before the failing one are decrypted and the failing one is destroyed, so close it. Unsealing twice is
`error.BadSealedPayload`, before anything is decrypted. `gk_assets.Pack.unseal(pack, bytes, &key)` does the same on a pack you
loaded yourself, and `Pack.verify` (call it before `unseal`) skips sealed entries once the pack is unsealed. A pack from a file
never arrives unsealed: `Pack.parse` refuses an entry that carries the unsealed marker (`BadSealedPayload`), and
only `unseal` in your process makes the view unsealed (the deliberate exceptions are `Pack.parseTrusted`, for memory you unsealed
yourself, and the hot reload's `Options.initial_unsealed`; neither is for bytes from outside). For a pack compiled into
the binary (read-only memory) `Pack.unsealInto(id, &key, out)` decrypts one entry into a buffer you own, sized with
`Pack.plainLen(id)`. It authenticates every time: a plain entry is `error.NotSealed` and a marked one `error.BadSealedPayload`.

### Tampering

A sealed entry that is edited fails its tag, so the key is what makes a forged value impossible. But the packs themselves are
not signed: someone without the key can write plain text into an entry, clear its sealed bit and recompute both hashes, and
the pack parses, verifies and reads fine. Sealing only protects the data you read **through the sealed lookup**:
`Pack.findSealed`, `Pack.payloadSealed` (and `host.asset_pack.Pack.payloadSealed`) return `error.NotSealed` for an entry that is
plain, and `openKeyed` and `asset_reload`'s `Options.expect_sealed` take the bake's id list so that such a pack is refused as a
whole. `Pack.expectSealed` fails with `NotSealed` for a plain entry and with `NotFound` for an id the pack lacks, since a forger can
drop an entry as easily as rewrite it. Read prices, drop rates and other trusted data that way. A plain `payload` read of a table
that was sealed will happily return the forger's text.

The forger can also write the `UNSEALED` marker next to plain text, so that an entry looks decrypted already. No bytes from outside the
process are trusted for it: `Pack.parse`, `openKeyed`, `open` and every reload path refuse a marked entry with `BadSealedPayload`,
and the only unsealed view is the one `unseal` makes in your process (apart from the deliberate exceptions `Pack.parseTrusted` and
`Options.initial_unsealed`, which take memory you unsealed yourself and are never for bytes from outside).

The hot reload watcher takes `Options.key`, `Options.expect_sealed` and `Options.seal_key_file` (passed to the baker as
`--seal-key`) and unseals every pack it reads. A `Options.key` needs `Options.expect_sealed` (`init` fails without it), and every
pack, `initial` included, must hold all of its ids as sealed. A pack from a file, a push, `reloadPack` or `initial` that carries
the unsealed marker is refused. `initial` is bytes from outside like a file. To start from a pack you already opened with
`openKeyed`, pass its `view` as `Options.initial_unsealed`: it is copied and used without the key, and `NotUnsealed` if it is not
unsealed. A game with its own baker executable has to read
`--seal-key FILE` the way `main.zig` does (`gk_asset_bake`'s `seal_tool.readKeyFile`, then `Options.seal_key`).

**What the key module does.** `pack_key.key()` rebuilds the key from four XOR shares stored in separate arrays, through volatile reads
in a `noinline` function. A string scan or a key finder that looks for 32 raw bytes finds nothing; `test-asset-bake` builds a
ReleaseSafe binary that uses the module and checks that. A debugger still reads the key from the stack. Wipe your copy with
`std.crypto.secureZero` after use.

**Cache and format.** The incremental cache holds unencrypted objects. A fingerprint of the key is part of the bake state, so
a changed key bakes every pack again but reuses the cached objects (the fingerprint is part of the state only when some asset
seals). The same input and key always bake to the same bytes (the
nonce comes from a keyed hash of the content). A pack with sealed entries is format version 2; a pack with none stays byte for
byte version 1 ([formats/asset-pack.md](formats/asset-pack.md#sealed-payloads-version-2)). Older readers refuse version 2.
The generated `assets.zig` still lists the paths of sealed assets in `entries`; a hardened build should leave those out.

### Data compiled into the game

Data that is not in a pack, such as a JSON file read with `@embedFile`, can be sealed the same way:

```zig
// build.zig
const blob = gabkit.addSealedFile(b, gabkit_dep, .{ .source = b.path("data/economy.json"), .key = b.path("secrets/pack.key"), .name = "economy" });
exe.root_module.addAnonymousImport("economy.sealed", .{ .root_source_file = blob });
exe.root_module.addImport("pack_key", gabkit.addPackKeyModule(b, gabkit_dep, b.path("secrets/pack.key"))); // or `assets.key_module`
```

```zig
// game: five lines
const blob = @embedFile("economy.sealed");
var buf: [seal.blobLen(blob) catch unreachable]u8 = undefined;
var key = @import("pack_key").key();
defer std.crypto.secureZero(u8, &key);
const json = try seal.openBlob(blob, "economy", &key, &buf); // seal = @import("gk_assets").seal
```

`openBlob` copies and decrypts into the buffer, so the binary's own copy stays encrypted. A blob opens only under the name it was
sealed with. Wipe the buffer when you are done with it if the data is sensitive.

## Hot reload (A3)

Edit an asset, see it in the running game. `host.asset_reload` ([host.md](host.md#asset-hot-reload)) watches the asset
root on a desktop, or takes a pack pushed with `gk-ctl push` on a device, and reloads what changed without a restart.
It is development tooling: the host option `-Dasset-hot-reload` is on for Debug builds only, and a build without it has no
watcher, no `push` command and a compile error where `host.asset_reload.Reload` is named.

How a change travels:

1. Desktop: about once a second the watcher hashes every file's path, size and modification time under the asset root
   (dot files skipped). When the hash moved it runs the same incremental `gk-asset-bake` (a no-change run is cheap; the
   bake blocks the frame for its duration). A bake that fails (a corrupt PNG, a config that does not parse) changes
   nothing: the old assets keep running, `diagnostic()` has the baker's text, and the log carries it.
   Device: the changed `<pack>.gkpack` arrives in chunks (`gk-ctl push`, below) and is verified (content hashes) before it
   is queued.
2. At the next `tick`, outside the frame's compose window, the new pack is diffed against the loaded one by id, kind and
   content hash (`gk_assets.diff`; the payloads are not read). Typed ids do not change on an edit, so a game's handles stay.
   A watched asset that is missing from the new pack, or changed kind, refuses the whole reload; so does a blob that no
   longer loads. Nothing is half-applied.
3. Each watched asset of a changed id is reloaded, per kind:

| Kind | What a reload does |
|---|---|
| texture | A second deferred texture is created from the new bytes and, after the frame boundary that uploads it (create, stage, submit), swapped into the first: the handle (`Drawer.Texture`) is unchanged, so are sprite sheets and UI tables that hold it; size, format, layers and mips may change. Until then the old pixels draw. Nothing is created mid-frame (R1: 0 violations). A game's own copies of `Texture` keep the old size: read `TextureSlot.texture`, which the reloader refreshes when the swap lands (`Drawer.textureInfo`, `textureGeneration`). |
| sprite set and its pages | A new region table and page texture are uploaded; the page texture swaps as above and the new region table and the new `SpriteSet` view become visible together, the frame after. Atlas indices keep their meaning where names are unchanged; frames added or removed shift later indices, so the game should resolve names after a reload (`generation` tells it to). |
| audio clip | New PCM replaces the old for every later `play`. A voice already playing the clip continues at the same sample position in the new PCM with a 3 ms crossfade, so there is no click; a looping voice wraps into a shorter clip, a one-shot past its end finishes. The audio thread allocates and frees nothing: the old frames come back through the command ring and are freed on the game thread. |
| streamed music | A new stream is opened (the bytes are copied) at the same source frame and crossfaded in over `Options.music_fade`. The audio thread decides from the old stream's state when the command arrives: playing crossfades, one fading out to stop stays stopped (the new stream is dropped), one pausing or paused leaves the new stream paused, one whose start is still queued starts the new stream. A shorter file restarts at 0; a finished stream is left alone. |
| config, loc, other blobs | `T.load(bytes)` (`Constants.load`, `Table.load`, `Catalog.load`, `SpriteSet.load`) re-runs on the new pack and the slot's value is replaced at the frame boundary (a catalog keeps the game's logging settings). A `gk_ui.LocBridge` needs `bridge.switchTo(slot, ...)` from `on_reload`. See "Lifetime". A changed config shape fails `load` (`SchemaMismatch`), which refuses the reload. |
| UI (`.ui.zon`) | Not part of the pack at run time: `attachUi` ticks the existing `host.ui_reload` from the same call. |
| particles, fonts | Follow-up: `*.fx.zon` has its own `particles.Watcher`; a pack-fed particle or font reload is not built. |

4. `Reload.generation` counts reloads that landed; `Options.on_reload` receives the changed ids; `get assets` over
   `gk-ctl` reports the generation, the last error, the clip generations and the GPU counters.

Lifetime. A blob slot is re-pointed at the newest pack on every reload, changed or not, and the pack before it is kept
one more reload, so a view read this frame never dangles; read slots again each frame rather than holding views across
frames. Music is copied into the mixer, textures and clips are copied at load, so only blob views borrow pack memory.
A texture swap that fails (out of GPU memory) keeps the old pixels and counts in `reload_failures`.

Build gating and costs: the bake and the poll allocate (a reload may allocate); a frame with no reload costs a timer
compare. Playing voices keep playing through a clip or music reload.

Push (device): `gk-asset-bake SRC OUT && gk-ctl push OUT/main.gkpack` sends the pack over live control in 32 KiB chunks
([agent-control.md](formats/agent-control.md#push)); `zig build assets-push` in `host/` does both for the hot reload
example. Only whole packs are pushed (a payload-level upload is not built), and a device must be reachable on the
loopback address live control listens on (a desktop host; forwarding a phone's port is the user's tool).

## Verify

```bash
zig build test-asset-bake --summary all     # unit tests, the end-to-end incremental proof, the build helper in the Zig cache
cd ui && zig build test-assets              # the same with a UI bundle (needs ui-bake)
cd host && zig build test --summary all     # host pack helper
```

`tests/fixtures/seal-project/` and the published test key `tests/fixtures/seal/test.key` cover sealing end to end (bake, the
generated `pack_key` module, unseal, and a scan of a release binary for the key).

`tests/fixtures/assets-project/` has every kind except UI; `tests/fixtures/assets-project-ui/` adds the UI bundle. The
end-to-end driver (`tools/asset-bake/e2e.zig`) bakes the fixture, bakes again (a no-op), changes one file (only it
rebakes), changes one sidecar, deletes a source (outputs removed), and checks the error cases.
