# Localization (`gk_loc`)

`gabkit.loc` (also `gk_loc`) is a string catalog over Lokate's **GabKit output mode**. Lokate writes one directory of
CSV and JSON files; `gk-loc-bake` validates it and writes one blob per language plus a Zig module of typed keys; the
runtime reads a blob with no allocation per lookup. The module is headless: it imports only `std` and `gk_hash`.

Game rules emit string ids, never text. The UI shows the text.

## The source directory

Lokate's GabKit mode writes, in one directory:

| File | Content |
|---|---|
| `languages.json` | `{ "version": 1, "source": "en", "tables": ["UI", ...], "locales": [{ "code", "name" }, ...] }`; the first locale is the source. When `tables` is present, exactly those tables are baked and other CSVs are ignored; without it every `<Table>.csv` is baked |
| `<Table>.csv` | Header `Key,<code>,...` in `languages.json` order; one row per key; cells are GabKit rich text |
| `dynamic.json` | `schemaVersion` 1: tables with entries and typed params (`int`, `float`, `bool`, `string`); the language of the templates is `sourceCode` (`"en"`) or `sourceLanguage` (`"en"` or `"English(en)"`) and must equal the `languages.json` source |
| `<Table>.links.json` | Tooltip link targets, `{ "version": 1, "entries": [{ "source": {type, id}, "targets": [...] }] }` |
| `styles.json` | `{ "version": 1, "styles": { "<name>": { "color": "#RRGGBB" or "#RRGGBBAA", "bold", "italic", "size": "N%" or "Nem" } } }` |

Cells are GKRT ([rich text](formats/rich-text.md)): `<b> <i> <style=> <color=> <size=> <icon=/> <link=> <fx=> <nobr>`,
`{0}` to `{9}`, and `\<`, `\{`, `\\`. Game directives such as `[[prediction:slot]]` are plain text.

An **empty cell is a missing translation**. An intentionally empty string is `\e`; Lokate writes it only when the
source cell itself is empty, so a translation that is empty next to a non-empty source is missing. `\e` is recognised
only as the whole cell; inside text it is a bad escape (the only escapes are `\<`, `\{` and `\\`).

## Build

```zig
const gabkit = @import("gabkit");
const dep = b.dependency("gabkit", .{ .target = target, .optimize = optimize });
const strings = gabkit.addLocCatalog(b, dep, .{
    .source = b.path("assets/loc"), // Lokate's GabKit output directory
    .fallback = .source, // or .key: a missing cell shows "#Table.key"
    .missing = .warn, // or .err: missing cells fail the build
    .pseudo = optimize == .Debug, // also bake a `pseudo` locale
});
exe.root_module.addImport("strings", strings.zig_module); // imports gk_loc itself
exe.root_module.addAnonymousImport("strings.en", .{ .root_source_file = strings.blob(b, "en") });
```

`strings.directory` holds everything; `strings.report` is the missing-cell report. By hand:

```sh
zig build loc-bake -- SOURCE_DIR OUT_DIR [--fallback source|key] [--missing warn|error] [--pseudo]
```

It writes `<code>.gkloc` per locale, `loc.zig` and `missing.txt` (one `table<TAB>key<TAB>locale` line per missing cell,
written even when the bake fails). Exit code 1 means errors, 2 bad usage.

### What the baker validates

Every error names the file, table, key, locale and CSV column, and one run lists all of them:

- GKRT parse errors in any cell (bad escape, unterminated tag, bad `{n}`, mismatched close);
- a translation against its source cell: arguments, icons and links must match (reordering is fine);
- a `<style=name>` that `styles.json` does not define. Unknown **icon, color and fx names are not checked here**: the
  baker does not know the UI's icon and effect catalogs; the UI bake checks those when it loads;
- duplicate keys, a header that is not `Key` plus the `languages.json` codes in order, a row of the wrong width, an empty
  source cell;
- `dynamic.json`: its params must be indices `0..n-1` and equal the `{n}` the source text uses; an entry without a row.

Missing cells are warnings, or errors with `--missing error`. The report lists them either way.

## Runtime

```zig
const strings = @import("strings");
const gk = @import("gabkit");

var catalog = try strings.load(@embedFile("strings.vi-VN")); // schema-checked; or gk.loc.Catalog.load(blob)
const text = catalog.text(strings.UI.play); // []const u8, no allocation
var buf: [128]u8 = undefined;
const line = try strings.fmt.Combat.damage(&catalog, &buf, 10.5, 3); // typed arguments, template order
```

- `Catalog.load(blob)` is a zero-copy view; keep the blob alive. `loc.Catalog.verify()` rehashes the content.
- `text(key)`, `plain(id)`, `markupOf(id)`, `format(key, args, buf)`, `textByName("UI.play")` (for names that exist only
  at runtime; an unknown name comes back unchanged), `find(name)`. A key is a generated enum, an `Id`, or via `textByName` a string.
- `format` substitutes `{n}` into the plain text. Arguments are inserted literally and never parsed as markup. The template
  decides the order, so a translation may say `{1}` before `{0}`.
- A missing translation shows the baked fallback (source text or `#Table.key`); `isMissing(id)` and `nextMissing` list
  them. In dev builds (`runtime_safety`) each missing key is logged once through `std.log.scoped(.gk_loc)`;
  `setLogging(false/true)` overrides.
- `linkTargets(table, type, id)` returns the tooltip link targets of a source row.
- Switching language is loading another blob. The catalogs of one bake share ids and the schema hash.

## Showing text in GabKit UI

A `.ui.zon` text node bound to `.str = .{ .key = "UI.play" }` shows plain text; `.rich_key = .{ .key = ..., .source = ... }`
shows rich text. Connect a catalog with `gk_ui.LocBridge`, which `loc` and `ui` do not import into each other:

```zig
const Bridge = gk_ui.LocBridge(gk.loc.Catalog);
var bridge = try Bridge.init(gpa, &catalog, names); // names: the game's rich.Names (styles, palette, icons, fx)
screen.setLocale("vi-VN", false, bridge.localize());

// Later, another language:
try bridge.retarget(&other_catalog);
screen.setLocale("ja", false, bridge.localize()); // before the next frame
```

`init` and `retarget` parse every entry's markup once with `names` and keep the encoded wire; a frame never parses
or allocates. An entry whose markup the names reject (`bridge.rejected` counts them) uses the source baked into the
screen. The bridge must stay at one address while screens use it, and `retarget` invalidates the wires of the previous
language, so call `setLocale` straight after it. Test: `cd ui && zig build test-loc`.

## Pseudo-locale

`--pseudo` adds a `pseudo` locale: letters become accented Latin look-alikes, text grows by 35% (padding with `~`) and
is wrapped in `«»`. Tags, `{n}` arguments, escapes and `[[...]]` directives are untouched. Load it in a debug build to find
clipped text, hard-coded strings (they stay unaccented) and layouts that cannot grow.

## Plurals and gender

Not supported yet. The blob reserves a variants section and a per-entry variants field ([format](formats/loc.md)), so
adding them does not change how a game loads a catalog.

## Tests

`zig build test-loc` runs the runtime tests, the baker tests, a golden bake of `tests/fixtures/loc/` (English, Vietnamese
and Japanese, with a missing cell, `\e`, reordered arguments and links), a determinism check, and compiles the generated
module. After an intentional format or fixture change, `zig build loc-golden` rewrites `tests/fixtures/loc/golden/`.
