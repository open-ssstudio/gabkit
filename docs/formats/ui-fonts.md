# UI font family map v1

`ui-import --fonts map.zon` checks the family names used in the imported project. Missing mappings are
reported once per family. Import retains the Gum family and size in each style name, together with weight,
posture, outline and smoothing flags. For custom BMFont styles the lookup key is the authored font file
and the map supplies the replacement size. `--summary` prints diagnostic counts and lines that need action.
The full report remains in the output directory.

`ui-bake --fonts map.zon` resolves baked styles, including styles used by overrides and states, and
writes a catalog beside the UI blob as `<output>.uib.fonts.zon` when the output is named `<output>.uib`.
A missing family or size fails the bake with the style name. Font paths are relative to the font asset root
chosen by the host. The host reads and supplies the bytes.

```zig
.{
    .version = 1,
    .families = .{
        .{
            .name = "Fredoka SemiBold",
            .file = "src/Snapback.Desktop/Content/Fonts/Fredoka-SemiBold.ttf",
            .weight = 600,
            .static_face = true,
            .mode = .sdf,
        },
        .{
            .name = "body",
            .file = "Fonts/Body.ttf",
            .size = 18,
            .mode = .bitmap,
            .fallbacks = .{"Fonts/BodySymbols.ttf"},
        },
    },
    .fallbacks = .{"Fonts/LiberationSans-Regular.ttf"},
}
```

- The case-sensitive name is a Gum font name, the Gum font path, or a native `.ui.zon` style name.
- `file` identifies the primary face and each fallback path identifies one further face. The family
  fallbacks run before the map-wide fallbacks. Duplicate paths across the chain are removed.
- `weight` specifies the face weight. Its default is the weight in the imported style, or 400 for a native
  style. Set `static_face = true` when the file already contains the selected weight. It suppresses synthetic
  bold even for static files that report a regular face in their flags.
- `size` is in canvas pixels. It defaults to the size encoded in the imported style. Supply it for native
  styles and custom `.fnt` replacements. If present it overrides the encoded size.
- `mode` defaults to `.sdf`. Imported styles with smoothing disabled use bitmap coverage. The raylib
  screenshot tool can override the mode for comparisons with `--mode sdf|bitmap`.

The version 2 sidecar contains `binding_hash`, the same hash of the whole `.uib` used by generated Zig
bindings, and `styles`. Each style has an exact name, ordered `files`, size, weight, static face flag,
mode and italic flag. Re-bake version 1 sidecars to add the hash.

`gk_ui.fonts.Catalog.parse` reads the sidecar. `Project.loadWithCatalog` and `Catalog.createEngine` check
the hash against the project and return `error.StaleFontCatalog` on mismatch. Both check that the catalog
contains every style named by a baked node, override or state, returning `error.UnresolvedFontStyles` if
any are missing. `Catalog.createEngine` registers the styles with `gk_ui_text` using the host's font bytes.
Hosts that register styles directly can use `Project.load` to load the blob alone.
The [binary UI format](ui-bin.md) stores style names as before. The engine resolves the names to style IDs.
Example maps live in [ui/tools/font_maps](../../ui/tools/font_maps).
