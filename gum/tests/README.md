# gum conformance references

`tests/ref/*.png` are screenshots of the 15 resss02 screens (Forge, Shop, and the 13 `Gallery/*` screens) produced by
Gum's own renderer: `gumcli` 2026.10.1.1 (MonoGame/KNI backend), 1080 px wide (the 1080×2160 reference), background `1C1520`.
They are the ground truth for `zig build test-gum`.

**resss02's Gum project was removed in U4b** (its `gumkit` writes GabKit UI ZON only), so there is no default project:
`test-gum` skips without `-Dgum-project`, and the references can be checked or regenerated only against that project from
resss02's git history. The last commit that has it is the one before the "U4b unit D" removal (on branch `gumkit-zon`:
`efa1ebf`); check it out as a throwaway worktree, e.g. `git -C ~/ws/idle-001 worktree add ../idle-001-gum efa1ebf`. snkrx's
`Snapback.gumx` is the remaining Gum project, but it has no checked-in references here (see `gum/scripts/snkrx-proof.sh`).
The references stay committed because they are what the old project rendered and `render/conformance_test.zig` and
`mono/GabKit.Mono.Conformance` still use them.

```bash
zig build test-gum -Dgum-project=$HOME/ws/idle-001-gum/ui/Resss02.gumx   # skips without -Dgum-project
```

The test (`render/conformance_test.zig`) bakes the project, renders every screen through the raylib backend and
diffs it against `tests/ref/<Name>.png`. Per-screen tolerance and allowed ratio are in its `cases` table; all are 0
today (bit-exact). A failure leaves the render and a diff image in `artifacts/gum-conformance/`.

## Regenerating the references

Only needed when gumcli is bumped; resss02's UI no longer changes in Gum. It needs an explicit project and gumcli, with no
defaults:

```bash
GUM_PROJECT=$HOME/ws/idle-001-gum/ui/Resss02.gumx GUMCLI=/path/to/gumcli gum/render/ref-shots.sh   # all screens into ~/ws/gabkit/artifacts/gum/ref (OUT=... to change)
GUM_PROJECT=... GUMCLI=... gum/render/ref-shots.sh Forge Gallery/Chip                              # a subset
cp ~/ws/gabkit/artifacts/gum/ref/*.png gum/tests/ref/
```

`GUMCLI` is any executable that behaves like `gumcli`, e.g. the one `dotnet tool install --tool-path DIR gumcli --version
2026.10.1.1` puts in `DIR`. snkrx's `gum/scripts/snkrx-bake.sh` and `snkrx-proof.sh` take the same `GUMCLI`, and the
`scripts/csharp-smoke.sh` and `scripts/mono-conformance.sh` take `DOTNET_DIR` (a .NET SDK directory); resss02 no longer
provides either.

Gum renders with a different GL orientation, texture-coordinate arithmetic and sprite snapping than raylib's defaults; the
renderer reproduces them (see the header of `render/renderer.zig`), which is why the diff can be exact.
