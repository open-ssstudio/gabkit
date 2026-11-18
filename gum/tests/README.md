# gum conformance references

`tests/ref/*.png` are screenshots of the 15 resss02 screens (Forge, Shop, and the 13 `Gallery/*` screens) produced by
Gum's own renderer: `gumcli` 2026.10.1.1 (MonoGame/KNI backend), 1080 px wide (the 1080×2160 reference), background `1C1520`. They are the ground
truth for `zig build test-gum`.

```bash
zig build test-gum -Dgum-project=$HOME/ws/idle-001/ui/Resss02.gumx   # skips without -Dgum-project
```

The test (`render/conformance_test.zig`) bakes the project, renders every screen through the raylib backend and
diffs it against `tests/ref/<Name>.png`. Per-screen tolerance and allowed ratio are in its `cases` table; all are 0
today (bit-exact). A failure leaves the render and a diff image in `artifacts/gum-conformance/`.

## Regenerating the references

Only needed when the resss02 UI changes or gumcli is bumped:

```bash
gum/render/ref-shots.sh                  # all screens into ~/ws/gabkit/artifacts/gum/ref (OUT=... to change)
gum/render/ref-shots.sh Forge Gallery/Chip   # a subset
cp ~/ws/gabkit/artifacts/gum/ref/*.png gum/tests/ref/
```

`ref-shots.sh` runs the repo-local gumcli through `tools/gum.sh` of `RESSS_REPO` (default `~/ws/idle-001`). Update the
gumcli version above when `.config/dotnet-tools.json` there changes.

Gum renders with a different GL orientation, texture-coordinate arithmetic and sprite snapping than raylib's defaults; the
renderer reproduces them (see the header of `render/renderer.zig`), which is why the diff can be exact.
