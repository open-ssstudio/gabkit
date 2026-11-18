#!/usr/bin/env bash
# Reference screenshots from Gum's own renderer (gumcli, MonoGame backend) for every screen of the resss02 project.
# Usage: gum/render/ref-shots.sh [Screen ...]        (default: all; names as in ui/Screens, e.g. Forge Gallery/Panel)
# Env:   RESSS_REPO (default ~/ws/idle-001)   OUT (default ~/ws/gabkit/artifacts/gum/ref)
# Writes only into $OUT (here) and the repo's git-ignored artifacts/ (gumcli's tool cache); nothing else in the repo.
# Heights match tools/gumkit.py (`galleries()` / `screens()`); width is 540, background 1C1520, as `gumkit.py --shots`.
set -euo pipefail

repo="${RESSS_REPO:-$HOME/ws/idle-001}"
out="${OUT:-$HOME/ws/gabkit/artifacts/gum/ref}"

declare -A heights=(
  [Gallery/Panel]=160 [Gallery/KitButton]=172 [Gallery/IconButton]=96 [Gallery/Ribbon]=94 [Gallery/ItemCell]=196
  [Gallery/Chip]=62 [Gallery/ProgressBar]=112 [Gallery/StepTrack]=56 [Gallery/Badge]=64 [Gallery/SectionHeader]=68
  [Gallery/CurrencyPill]=82 [Gallery/OfferCard]=300 [Gallery/TabBar]=86 [Forge]=960 [Shop]=960
)

if [ "$#" -gt 0 ]; then names=("$@"); else names=(Forge Shop "${!heights[@]}"); fi
# keep the order stable and drop the duplicate when Forge/Shop are also in the array
mapfile -t names < <(printf '%s\n' "${names[@]}" | awk '!seen[$0]++')

mkdir -p "$out"
cd "$repo"
tools/dotnet.sh tool restore >/dev/null
export GUM_TOOLS_RESTORED=1
for name in "${names[@]}"; do
  h="${heights[$name]:-}"
  [ -n "$h" ] || { echo "unknown screen: $name" >&2; exit 2; }
  png="$out/${name##*/}.png"
  # gumcli 2026.10.1.1 writes the PNG and then hangs instead of exiting (seen on this machine), so run it in its own
  # process group, wait until the PNG exists and its size stops changing, then kill the group.
  rm -f "$png"
  setsid tools/gum.sh screenshot ui/Resss02.gumx "$name" --output "$png" --width 540 --height "$h" \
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
