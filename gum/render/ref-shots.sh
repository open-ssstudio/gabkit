#!/usr/bin/env bash
# Reference screenshots from Gum's own renderer (gumcli, MonoGame backend) for the screens of the resss02 Gum project.
# resss02's Gum project was removed in U4b: there is no default. Take it from resss02 history (the commit before the U4b
# unit D removal) and pass it explicitly. Heights are those resss02 tools/gumkit used for its screens in canvas units.
# Usage: GUM_PROJECT=/path/Resss02.gumx GUMCLI=/path/gumcli gum/render/ref-shots.sh [Screen ...]
#        (default: all; names as in the project's Screens folder, e.g. Forge Gallery/Panel)
# Env:   GUM_PROJECT (required) the .gumx to render; its folder holds Screens/, Components/, Kit/, FontCache/
#        GUMCLI      (required) an executable that behaves like `gumcli` 2026.10.1.1, e.g. the one
#                    `dotnet tool install --tool-path DIR gumcli --version 2026.10.1.1` puts in DIR
#        OUT         output folder (default ~/ws/gabkit/artifacts/gum/ref)
# Width is 1080, background 1C1520. Writes only into $OUT.
set -euo pipefail

project="${GUM_PROJECT:-}"
gumcli="${GUMCLI:-}"
[ -f "$project" ] || { echo "GUM_PROJECT must name an existing .gumx (got '$project'); resss02's was removed in U4b" >&2; exit 2; }
[ -x "$gumcli" ] || { echo "GUMCLI must name an executable gumcli (got '$gumcli')" >&2; exit 2; }
out="${OUT:-$HOME/ws/gabkit/artifacts/gum/ref}"

declare -A heights=(
  [Gallery/Panel]=320 [Gallery/KitButton]=344 [Gallery/IconButton]=192 [Gallery/Ribbon]=188 [Gallery/ItemCell]=392
  [Gallery/Chip]=124 [Gallery/ProgressBar]=224 [Gallery/StepTrack]=112 [Gallery/Badge]=128 [Gallery/SectionHeader]=136
  [Gallery/CurrencyPill]=164 [Gallery/OfferCard]=600 [Gallery/TabBar]=172 [Forge]=2160 [Shop]=2160
)

if [ "$#" -gt 0 ]; then names=("$@"); else names=(Forge Shop "${!heights[@]}"); fi
# keep the order stable and drop the duplicate when Forge/Shop are also in the array
mapfile -t names < <(printf '%s\n' "${names[@]}" | awk '!seen[$0]++')

mkdir -p "$out"
for name in "${names[@]}"; do
  h="${heights[$name]:-}"
  [ -n "$h" ] || { echo "unknown screen: $name" >&2; exit 2; }
  png="$out/${name##*/}.png"
  # gumcli 2026.10.1.1 writes the PNG and then hangs instead of exiting (seen on this machine), so run it in its own
  # process group, wait until the PNG exists and its size stops changing, then kill the group.
  rm -f "$png"
  # no display: gumcli exits after the screenshot only when it cannot reach one
  setsid env -u DISPLAY -u WAYLAND_DISPLAY "$gumcli" screenshot "$project" "$name" --output "$png" --width 1080 --height "$h" \
    --background 1C1520 >/dev/null 2>&1 &
  pid=$!
  last=-1 ok=0
  for _ in $(seq 1 480); do                                   # up to ~4 minutes
    size=$(stat -c %s "$png" 2>/dev/null || echo 0)
    if [ "$size" -gt 0 ] && [ "$size" = "$last" ]; then ok=1; break; fi
    last=$size
    kill -0 "$pid" 2>/dev/null || { [ -s "$png" ] && ok=1; break; }
    sleep 0.5
  done
  kill -- "-$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  [ "$ok" = 1 ] || { echo "no screenshot produced for $name" >&2; exit 1; }
  echo "$png"
done
