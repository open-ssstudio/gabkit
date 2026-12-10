# Localization (`gk_loc`)

`gabkit.loc` (also `gk_loc`) is a string catalog over Lokate's **GabKit output mode**. Lokate writes one directory of
CSV and JSON files; `gk-loc-bake` validates it and writes one blob per language plus a Zig module of typed keys; the
runtime reads a blob with no allocation per lookup. The module is headless: it imports only `std` and `gk_hash`.

Lokate is now [GabKit Localize Editor](https://github.com/open-ssstudio/gabkit-localize-editor) (its CLI is still `lokate`).

Game rules emit string ids, never text. The UI shows the text.

## The source directory

Lokate's GabKit mode writes, in one directory:

| File | Content |
|---|---|
| `languages.json` | `{ "version": 1, "source": "en", "tables": ["UI", ...], "locales": [{ "code", "name", "number"?, "plural"? }, ...] }`; `number` is `{ "decimal", "group", "percent" }`, each optional, defaulting to `.`, `,` and `{}%` (see Number formats); `plural` is a CLDR locale code whose plural rules the language uses instead of its own code's (see Plurals); the first locale is the source. When `tables` is present, exactly those tables are baked and other CSVs are ignored; without it every `<Table>.csv` is baked |
| `<Table>.csv` | Header `Key,<code>,...` in `languages.json` order; one row per key; cells are GabKit rich text |
| `dynamic.json` | `schemaVersion` 1: tables with entries and typed params (`int`, `float`, `bool`, `string`; a plural key's count param also has `"plural": true`); the language of the templates is `sourceCode` (`"en"`) or `sourceLanguage` (`"en"` or `"English(en)"`) and must equal the `languages.json` source |
| `<Table>.links.json` | Tooltip link targets, `{ "version": 1, "entries": [{ "source": {type, id}, "targets": [...] }] }` |
| `styles.json` | `{ "version": 1, "styles": { "<name>": { "color": "#RRGGBB" or "#RRGGBBAA", "bold", "italic", "size": "N%" or "Nem" } } }` |

Cells are GKRT ([rich text](formats/rich-text.md)): `<b> <i> <style=> <color=> <size=> <icon=/> <link=> <fx=> <nobr>`,
`{0}` to `{9}` (each optionally `{n:SPEC}`, see Number formats), and `\<`, `\{`, `\\`. Game directives such as `[[prediction:slot]]` are plain text.

A key whose row name ends in `#zero`, `#one`, `#two`, `#few`, `#many` or `#other` is a **plural key**: several rows, one entry (see Plurals).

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
    .length = optimize == .Debug, // and a `length` locale (+35% padding only)
    .quiet = true, // default: a good bake prints nothing; warnings are only in missing.txt
});
exe.root_module.addImport("strings", strings.zig_module); // imports gk_loc itself
exe.root_module.addAnonymousImport("strings.en", .{ .root_source_file = strings.blob(b, "en") });
```

`strings.directory` holds everything; `strings.report` is the missing-cell report. By hand:

```sh
zig build loc-bake -- SOURCE_DIR OUT_DIR [--fallback source|key] [--missing warn|error] [--pseudo] [--length] [--quiet]
```

It writes `<code>.gkloc` per locale, `loc.zig` and `missing.txt` (one `table<TAB>key<TAB>locale` line per missing cell,
written even when the bake fails). Exit code 1 means errors, 2 bad usage. `--quiet` prints nothing on success (errors
always print). Every run first deletes the previous run's outputs in OUT_DIR, so a failed bake never leaves stale blobs next to a
new report. A successful run writes `loc-bake.outputs` (one blob name per line); the next run deletes only the names
listed there (plain `*.gkloc` names, never a path, and a link is unlinked, not followed) plus `loc.zig` and
`missing.txt`. With no manifest only `loc.zig` and `missing.txt` go, so OUT_DIR may hold other catalogs' blobs and files. CSV and JSON files in SOURCE_DIR may be symlinks.

### What the baker validates

Every error names the file, table, key, locale and CSV column, and one run lists all of them:

- GKRT parse errors in any cell (bad escape, unterminated tag, bad `{n}`, mismatched close). A cell that is exactly `\e`
  is the empty string, accepted only when the source cell is `\e` too; `\e` next to a non-empty source is an error
  (leave the cell empty to mark the translation missing);
- a translation against its source cell: arguments, icons and links must match (reordering is fine);
- a `<style=name>` that `styles.json` does not define. Unknown **icon, color and fx names are not checked here**: the
  baker does not know the UI's icon and effect catalogs; the UI bake checks those when it loads;
- names that would clash with the generated module: a table or key starting with `gk_`, or a table named like a
  top-level name the module defines (`load`, `fmt`, `text_args`, `locales`, `Locale`, `localeIndex`, `schema_hash`,
  `fallback`, `source_locale`, `entry_count`, `loc`). The generated accessor parameters are `gk_catalog`, `gk_buf`,
  `gk_out`, `gk_w` and `gk_argN`, so any other key name is safe;
- a link source (`type` and `id`) listed twice in one `<Table>.links.json`;
- plural keys: every key has an `other` row, every language has a row for each category its rules need, and each form keeps
  the source's arguments, icons and links, except that a form may leave out or add the count argument;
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

- `Catalog.load(blob)` is a zero-copy view; keep the blob alive. `Catalog.verify()` rehashes the whole blob, header
  included (the content hash covers every byte with its own field read as zero).
- A catalog and a bridge are used by one thread at a time: lookups update the log state in place and are not
  synchronized. Give each thread its own catalog over the same blob, or serialize access.
- `text(key)`, `plain(id)`, `markupOf(id)`, `format(key, args, buf)`, `textByName("UI.play")` (for names that exist only
  at runtime; an unknown name comes back unchanged), `find(name)`. A key is a generated enum, an `Id`, or via `textByName` a string.
- `format` substitutes `{n}` into the plain text. Arguments are inserted literally and never parsed as markup. The template
  decides the order, so a translation may say `{1}` before `{0}`.
- A missing translation shows the baked fallback (source text or `#Table.key`); `isMissing(id)` and `nextMissing` list
  them. In dev builds (`runtime_safety`) the log goes through `std.log.scoped(.gk_loc)`; `setLogging(false/true)`
  overrides:
  - a missing translation is logged once per entry, tracked by one bit per entry id. Catalogs of up to 4096 entries use
    storage inside the `Catalog`; for a larger one call `setLogBuffer` with `logWords()` words. An id beyond the
    storage is not logged, and one "further missing translations ... are not reported" line says so, once;
  - an unknown `textByName` name is logged once while it is among the last 16 distinct unknown names.
- A plain `{n}` prints a float as the shortest string that round-trips, with `.` as the decimal separator, in every locale.
  For locale-aware numbers write a specifier (`{0:F1}`, `{0:P}`, `{0:N1}`; see Number formats): `format` then uses the
  locale's decimal and group separators and percent pattern.
- A plural key is one entry. `format` and `textArgs` pick the form their count argument selects (see Plurals);
  `text`, `plain` and `markupOf` give its `other` form.
- `linkTargets(table, type, id)` returns the tooltip link targets of a source row.
- Switching language is loading another blob. The catalogs of one bake share ids and the schema hash, which also folds in
  each entry's source-language `{n}` set, so a template that gains an argument changes the generated accessors.

## Choosing the first language

On the first launch a game has no saved language. `host.locale.preferred()` reads the languages the player set on the device,
most preferred first, and `Preferred.pick` maps them to the codes of the game's catalogs (`languages.json`):

```zig
const first = host.locale.preferred();
const codes = [_][]const u8{ "en", "vi" }; // the locales the game ships, in `languages.json` order
const language = first.pick(&codes) orelse 0; // 0 is the source language
```

Save the result in the profile. The player's own choice wins from then on, so ask the device only while the profile has no
language. For each preferred tag, `pick` tries a code equal to the whole tag (`pt_BR`), then a code equal to its language (`pt`),
then any code of that language (`pt_PT`), and then goes on to the next tag. A game that offers `vi` finds a Vietnamese
device, and an English-only game gets `null`. Codes compare without case and `-` equals `_`.

- **Tags.** A tag is `language` or `language_COUNTRY` (`vi`, `en_US`), read by `SDL_GetPreferredLocales`: Android takes the
  system's locale list (`LocaleList`, including a per-app language), iOS and macOS `NSLocale.preferredLanguages`, Linux the
  `LANG` and `LANGUAGE` variables. On Apple systems a script stays in the language (`zh-Hant_TW`), so
  give a script-based game language a code that equals the whole tag. Android's old Java codes `in`, `iw` and `ji` come back
  as `id`, `he` and `yi`. At most 8 tags of 24 bytes are kept.
- **Nothing to read.** `preferred().count` is 0 when the platform says nothing (no `LANG`, a minimal container). `pick` then
  gives `null`: use the source language. `SDL_PREFERRED_LOCALES=vi_VN,en` in the environment replaces the system's list, which
  is how to try a language on a desktop. `gk-ctl get locale` prints what the host read.
- **Cost.** Ask once at start. On Android it calls into Java. The list changes only when the player edits the system
  settings, and the host does not report that: a game reads it again on its next launch.
- **Tested.** The tag parsing, the hint and the matching are tested on the desktop. Android and iOS read the system with
  SDL's own code, as above, and have not been run on a device for this.

## Showing text in GabKit UI

A `.ui.zon` text node bound to `.str = .{ .key = "UI.play" }` shows plain text; `.rich_key = .{ .key = ..., .source = ... }`
shows rich text. Connect a catalog with `gk_ui.LocBridge`, which `loc` and `ui` do not import into each other:

```zig
const Bridge = gk_ui.LocBridge(gk.loc.Catalog);
var bridge = try Bridge.init(gpa, &catalog, "vi-VN", false, names); // names: the game's rich.Names
defer bridge.deinit(); // before the screens are deinit'd
try bridge.attach(&screen); // localizes the screen and remembers it

// Later, another language, for every attached screen at once:
try bridge.switchTo(&other_catalog, "ja", false);
bridge.detach(&screen); // before screen.deinit() if the screen dies before the bridge
```

`init` and `switchTo` parse every entry's markup once with `names` and keep the encoded wire; a frame never parses or
allocates. An entry whose markup the names reject (`bridge.rejected()` counts them) uses the source baked into the
screen. The bridge owns the set of screens it localizes: a screen is localized only through `attach`, and `switchTo`
builds the whole new language first, re-localizes every attached screen (which drops the wires they cached), and only
then frees the old one, so a tapped link or a cached wire never reads freed memory. If `switchTo` runs out of memory it
returns `error.OutOfMemory` with the old language fully working. `attach` allocates (it grows the screen list); `detach` allocates nothing; `switchTo` allocates only the new language. The bridge value may move (screens point at a heap state, not at the bridge), and like a catalog
it is used by one thread at a time. `attach` is the only way to localize a screen with a bridge: do not call
`Screen.setLocale` with the bridge's lookup or copy `runtime.localize` to another tree, because a switch would not reach it
and would free what it uses. Detach a screen (or `bridge.deinit()`) before `screen.deinit()`: write `defer screen.deinit()`
first and `defer bridge.deinit()` after it. `Screen.deinit` asserts, in safe builds, that the screen is no longer attached
(`Screen.localizer`); an owner hook that auto-detaches would need a back-pointer and a callback in every screen, so
the assert is the chosen guard. In dev builds the bridge logs each rejected entry once with its first issue, and each
`rich_key` name that is not in the catalog once. Text set with `setTextArgs` is not re-formatted by `switchTo`: see Number formats. Test: `cd ui && zig build test-loc`.

### Fonts per locale

A locale that needs other fonts (Japanese, Thai, a pixel face with Vietnamese letters) uses a text engine font set, defined once with `addFontSet` and made current with `engine.useFontSet("ja")` or `Screen.useFontSet(&engine, "ja")` ([text.md](text.md#font-sets)). Do it in the same frame as `bridge.switchTo`, in either order: both only invalidate text, and each text is laid out once at the next frame. If `switchTo` returns `error.OutOfMemory`, call `useFontSet` again with the previous set so fonts and language agree.

### Baked glyphs per locale

A locale's glyphs can come pre-rasterized from the asset bake (`.glyphs` on the `.ui` folder, [assets.md](assets.md#glyph-atlases)):
one `glyphs-<code>.gkpack` per locale, baked from that locale's catalog, so a Japanese edit rebakes only `ja`. Load it
before switching, so the relayout `switchTo` does hits the baked glyphs:

```zig
// Declared after the engine, so it deinits first: unloads its atlases and frees the packs.
var glyphs: host.asset_pack.GlyphAtlases = .{ .allocator = gpa };
defer glyphs.deinit(&engine);

if (glyphs.switchTo(&engine, ids.Ui.menu.id(), "ja")) |load| {
    std.log.info("ja glyphs: {s}", .{@tagName(load.status)});
} else |e| if (e != error.NotFound) return e; // NotFound: no atlas for this locale, it rasterizes at runtime
try bridge.switchTo(&ja_catalog, "ja", false);
// Every frame, after the engine's takeUploads:
glyphs.collect(&engine);
```

`switchTo` loads the new atlas and unloads the bundle's previous one; that pack closes in `collect` only once the engine
stops borrowing it, which is at least two takes later and never while a layout drawn from it is alive.

A stale atlas (another raster version or page size) loads as `.stale_raster` or `.page_size_mismatch` and changes
nothing on screen; see [text.md](text.md#baked-glyph-atlases).

## Number formats

An argument can carry a specifier, `{n:SPEC}`: `F<d>` fixed decimals, `P`/`P<d>` percent, `N`/`N<d>` grouped thousands,
`D<w>` zero padding, `O<k>` offset (grammar, rounding and the rules in [rich text](formats/rich-text.md)). Examples with
`"decimal": ",", "group": ".", "percent": "{} %"` (German): `{0:P}` on 0.255 gives `25,5 %`, `{0:N1}` on 12345.6 gives
`12.345,6`; with the defaults `25.5%` and `12,345.6`.

- `languages.json` `number` sets the locale's symbols; a missing field keeps its default; the baker reports an unknown
  field, a non-string, an empty separator, a separator over 8 bytes, a pattern without exactly one `{}` or any control
  character. The symbols are stored in the locale blob ([format](formats/loc.md)). Formatting is deterministic: no libc
  locale, no platform call, no allocation.
- The baker checks each specifier against `dynamic.json`: `F`, `P`, `N` need an `int` or `float` param, `D` and `O` an `int`
  param; a bad or conflicting specifier, or a translation whose specifier differs from the source's, is an error.
- `text_args.<Table>.<key>(&catalog, &args, &buf, ...)` takes the catalog and fills `args` with finished strings, one per
  index, each formatted with its specifier and the catalog's symbols; `NodeHandle.setTextArgs` inserts them as they are.
  (Before this it took no catalog and formatted without specifiers, so call sites add the catalog.) The pseudo locale
  uses symbols that no real locale uses (a middle dot `·` for the decimal, a broken bar `¦` for the group, `%{}%` for percent; all Latin-1 so every font draws them), so an unlocalized number stands out.
- The number symbols reject digits, control characters (C0, DEL and C1, U+0080..U+009F) and a `decimal` equal to `group`,
  so a partial `"number": { "decimal": "," }` fails because the default group is also `,`; give both fields.
- A specifier makes the blob need a reader from this version on (header flag, [format](formats/loc.md)); an older reader
  refuses it rather than showing a raw `{0:P}`.
- The finished strings stay on the node. After `bridge.switchTo` (or any language change) call the generated `text_args`
  again, with the new catalog, for every node that has arguments, then `setTextArgs`; until then those nodes show the old
  language's numbers. There is no hook for it.
- `textArgs` takes at most ten arguments and returns `error.MissingArgument` for more.
- `dynamic.json` `params[].source` (the data an argument comes from) is metadata for the editor and the game; the baker ignores it.

## Pseudo-locale

`--pseudo` adds a `pseudo` locale: letters become accented Latin look-alikes from Latin-1 and Latin Extended-A only (b, f, m, p, q, v and x stay plain), so any Latin font draws them; text grows by 35% (padding with `~`) and
is wrapped in `«»`. Tags, `{n}` and `{n:SPEC}` arguments, escapes and `[[...]]` directives are untouched. Load it in a debug build to find
clipped text, hard-coded strings (they stay unaccented) and layouts that cannot grow.

`--length` adds a `length` locale: the source text with only the +35% `~` padding (no accents, no `«»`), so a layout can be checked
against longer translations while the words stay readable. Both options use the same markup rules and work on any source language.
Both appear in the generated `loc.zig` with `.pseudo = true`, which marks a preview locale (the blob's own pseudo flag is set for `pseudo` only).
The UI editor bakes its project's catalog in process with both and offers them in View > Language
([host.md, UI editor](host.md#ui-editor)); `tools/loc-bake/source.zig` reads a source directory for the CLI and the editor.

## Plurals

A language says "1 apple" and "2 apples", Russian has a third form for 2 to 4 and a fourth for 5 to 20, Arabic has six, and
Japanese has one. GabKit follows [CLDR's cardinal plural rules](https://cldr.unicode.org/index/cldr-spec/plural-rules): every
language picks one of up to six **categories** (`zero`, `one`, `two`, `few`, `many`, `other`) from a number. `other` always
exists. The baker writes each language's rules into its blob, so the runtime needs no language table.

**In the sheet.** A plural key is one row per category, named `key#category`, in the same table:

```
Key,en,ru
apples#one,{0} apple,{0} яблоко
apples#few,,{0} яблока
apples#many,,{0} яблок
apples#other,{0} apples,{0} яблока
```

The sheet holds a row for every category that **any** language of `languages.json` needs, `other` always. A language reads
only the rows of its own categories: English reads `one` and `other` and leaves the `few` and `many` cells empty, and the empty
cells are not missing. The baker reports an error when a language needs a row the sheet does not have. A cell its language
needs, left empty, is a missing translation like any other, listed in `missing.txt` by row (`UI<TAB>apples#few<TAB>ru`). The key
is `apples`, takes the place of its `other` row, and has one entry and one generated enum member. A key that really ends in
one of these six names cannot be plain.

The **count** is the argument `{n}` whose number picks the form. In `dynamic.json` mark the param with `"plural": true`;
with no mark it is `{0}`. It must be an `int` or `float`. A form may leave the count out ("One apple") or put it in; every
other argument, icon and link of the source must stay in every form. An `{n:F1}` specifier on the count counts: a count shown
as `1.0` is `other` in English, because CLDR judges the number as it is shown (its visible fraction digits).

**Rules.** The baker finds a language's rules by its code: `vi-VN` tries `vi_VN`, then `vi`; `pt-PT` has its own. A code CLDR
does not know needs `"plural": "<CLDR code>"` in its `languages.json` entry (the same field makes a variant use another
language's rules), and the baker says so when a plural key meets such a language. `--pseudo` and `--length` show the
source's forms. The rules are CLDR's own text (`v = 0 and i % 10 = 1 and i % 100 != 11`), kept in `tools/loc-bake/plural_data.zig`,
generated from CLDR 48 by `tools/loc-bake/gen_plurals.py` (`python3 -I tools/loc-bake/gen_plurals.py plurals.xml tools/loc-bake 48`), and
tested against CLDR's own sample numbers. Only cardinal rules are supported, not ordinals ("1st"), and the compact exponents
`e` and `c` read as 0 (so "1 million" written with `c` is not told from 1000000).

**At run time.** There is no new call to learn. `format` and `textArgs` look at the entry's count argument and use its form:

```zig
const line = try strings.fmt.UI.apples(&catalog, &buf, 3); // "3 apples", "3 яблока"
catalog.text(strings.UI.apples); // the `other` form, `{0}` unsubstituted
catalog.pluralText(strings.UI.apples, .{ .int = 1 }); // one form's plain text, no allocation
catalog.category(strings.UI.apples, .{ .int = 22 }); // .few in Russian
catalog.isPlural(id), catalog.countArg(id), catalog.pluralMarkup(id, .few), catalog.pluralRules();
```

A count that is missing or is not a number picks `other`, and so does a category the language does not have. A form with no
translation shows the language's own `other` when that is translated, else the source language's form, else the `other` of the
source (with `.fallback = .key`, `#Table.key#few`). `isMissing(id)` is true when any form is missing. The selection is exact
integer and decimal arithmetic on the number as shown: deterministic, no allocation, no locale from the machine.

The generated `fmt.<Table>.<key>` for a plural key is the same as for any key. Its `text_args.<Table>.<key>` also **returns the
form** (a `gk_loc.Category`), so the rich text can show it:

```zig
var args: gk.loc.TextArgs = undefined;
const form = try strings.text_args.UI.apples(&catalog, &args, &buf, count);
try node.setTextArgsForm(&args, @intFromEnum(form)); // the bridge looks up that form's template
```

`setTextArgs` (no form) shows `other`. The bridge keeps one wire per form of each plural key, built when the language is
set, so a frame still never parses or allocates. After `bridge.switchTo`, call both again, since the category came from the old
language's rules.

Gender and other selectors are not supported.

## Tests

`zig build test-loc` runs the runtime tests, the baker tests, a golden bake of `tests/fixtures/loc/` (English, Vietnamese
and Japanese, with a missing cell, `\e`, reordered arguments and links), a determinism check, and compiles the generated
module. After an intentional format or fixture change, `zig build loc-golden` rewrites `tests/fixtures/loc/golden/`.
