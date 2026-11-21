#!/usr/bin/env bash
# Pixel comparison of one snkrx screen: Gum's own renderer (gumcli) against GabKit's (gum-shot, raylib backend).
# Usage: GUMCLI=/path/gumcli gum/scripts/snkrx-proof.sh [Root]      (default Home; run snkrx-bake.sh first)
# Writes gum/artifacts/snkrx-ref/<Root>-{gum,gk}.png and -diff.png. The canvas is the gumx's (270x480); gumcli has no
# zoom option (--width/--height change the canvas, not the scale), so there is no 4x variant.
# The project's TextureFilter is Linear, so gum-shot runs with --filter bilinear on edge-bled textures (Gum bleeds on
# load, see png-bleed.py).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
gumcli="${GUMCLI:-}"
[ -x "$gumcli" ] || { echo "GUMCLI must name an executable gumcli 2026.10.1.1 (got '$gumcli')" >&2; exit 2; }
root="${1:-Home}"
art="$here/artifacts"
proj="$art/snkrx-gum/Snapback.Game/Gum"
out="$art/snkrx-ref"
bled="$art/snkrx-bleed"
mkdir -p "$out" "$bled/Snapback.Game/Gum"
w=$(grep -o '<DefaultCanvasWidth>[0-9]*' "$proj/Snapback.gumx" | grep -o '[0-9]*$')
h=$(grep -o '<DefaultCanvasHeight>[0-9]*' "$proj/Snapback.gumx" | grep -o '[0-9]*$')

env -u DISPLAY -u WAYLAND_DISPLAY "$gumcli" screenshot "$proj/Snapback.gumx" "$root" --output "$out/$root-gum.png" --width "$w" --height "$h" \
  --background 1C1520 | tail -1
python3 -I "$here/scripts/png-bleed.py" "$art/snkrx-gum/Snapback.Desktop/Content/Ui" "$bled/Snapback.Desktop/Content/Ui"
python3 -I "$here/scripts/png-bleed.py" "$proj/FontCache" "$bled/Snapback.Game/Gum/FontCache"
"$here/zig-out/bin/gum-bake" "$art/snkrx/${root//\//_}.bin" --dump-draw "$root" >"$out/$root.json"
"$here/zig-out/bin/gum-shot" --json "$out/$root.json" --project-dir "$bled/Snapback.Game/Gum" --out "$out/$root-gk.png" \
  --size "${w}x${h}" --filter bilinear >/dev/null
"$here/zig-out/bin/gum-diff" "$out/$root-gum.png" "$out/$root-gk.png" "$out/$root-diff.png" --tol 0
