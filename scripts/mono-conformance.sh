#!/usr/bin/env bash
# Builds libgabkit, the bindings and the Gum tools, then runs the GabKit.Mono conformance app: pixel-identical to Gum's own
# renders (tolerance 0), or with --bench the per-frame CPU and allocation of GabKit.Mono vs Gum.MonoGame. With no args it runs
# the snkrx Home cases when gum/artifacts/snkrx/Home.bin exists (gum/scripts/snkrx-bake.sh, snkrx-proof.sh). Other args pass to the
# app (see Program.cs), e.g. --gum-project DIR --gumx Name.gumx --bin Home.bin --screen Home:540x960:ref.png. resss02's Gum
# project (the former default, with gum/tests/ref) was removed in U4b, so the resss02 Forge/Shop cases need that project from
# resss02 history passed with --gum-project (gum/tests/README.md).
# DOTNET_DIR (required) and the state layout are the same as in scripts/csharp-smoke.sh.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
zig="${ZIG:-$HOME/.local/bin/zig}"
dn="${DOTNET_DIR:-}"
[[ -n "$dn" && -x "$dn/dotnet" ]] || { echo "DOTNET_DIR must name a .NET SDK directory containing 'dotnet' (got '${dn}')" >&2; exit 2; }

"$zig" build abi bindings -Doptimize=ReleaseSafe # what ships (cross builds are ReleaseSafe); Debug made the bench ~15x slower
(cd gum && "$zig" build -Doptimize=ReleaseSafe)

export DOTNET_ROOT="$dn" DOTNET_CLI_HOME="$root/artifacts/dotnet-home" DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1 \
  DOTNET_CLI_TELEMETRY_OPTOUT=1 NUGET_PACKAGES="$root/artifacts/packages" \
  NUGET_HTTP_CACHE_PATH="$root/artifacts/nuget-http-cache"
export LD_LIBRARY_PATH="$root/zig-out/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
props=(-c Release -p:GabKitBindings="$root/zig-out/bindings" -p:GabKitLib="$root/zig-out/lib")
proj=mono/GabKit.Mono.Conformance/GabKit.Mono.Conformance.csproj
"$dn/dotnet" build "$proj" "${props[@]}" -v q --nologo | grep -E "error|Warn|Error" || true
app=(env "DOTNET_ROOT=$dn" "$dn/dotnet" "$root/artifacts/mono/bin/GabKit.Mono.Conformance/Release/net11.0/GabKit.Mono.Conformance.dll" --repo "$root")

status=0
# the resss02 default screens are gone: the first run needs explicit args (a project and screens)
if [[ $# -gt 0 ]]; then "${app[@]}" "$@" || status=1; fi

# The snkrx Home screen (Linear filter, 270x480) when its bake and Gum's reference exist (gum/scripts/snkrx-bake.sh, snkrx-proof.sh).
snk=gum/artifacts/snkrx-gum/Snapback.Game/Gum
if [[ $# -eq 0 || "$1" == "--bench" ]] && [[ -f gum/artifacts/snkrx/Home.bin && -f gum/artifacts/snkrx-ref/Home-gum.png ]]; then
  "${app[@]}" "$@" --out artifacts/mono/conformance-home --gum-project "$snk" --gumx Snapback.gumx --bin gum/artifacts/snkrx/Home.bin \
    --canvas 270x480 --screen Home:270x480:gum/artifacts/snkrx-ref/Home-gum.png --text-var Profile.LevelText \
    --split Scene --paint-transform Gifts --swap Profile.Art=../../Snapback.Desktop/Content/Ui/unit-pip.png \
    --swap Stage.Map=../../Snapback.Desktop/Content/Ui/art_map-glasshollow.png || status=1
fi

# The same screen zoomed (canvas * zoom), against Gum.MonoGame in-process with Camera.Zoom = zoom and text oversampling from the
# prebuilt FontCache pages (Home.bin is baked with --text-scale 2 3 2.6666667, gum/scripts/snkrx-bake.sh). Tolerance 0, except
# zoom 8/3 with k = 8/3: Gum asks for the 53.33-style pages, which do not exist, and keeps its regular font, while GabKit draws
# from the smallest baked page above the raster size (oversampled, crisper). That case is informational; it saves a text crop of
# both renders and prints the pixel count that differs in it. GabKit alone must resolve every Home text node to a raster page.
if [[ $# -eq 0 && -f gum/artifacts/snkrx/Home.bin ]]; then
  zoomed() { # zoom, text scale, [extra app args]
    local z="$1" k="$2"; shift 2
    local w h
    w=$(python3 -c "from fractions import Fraction as F; print(round(270*F('$z')))")
    h=$(python3 -c "from fractions import Fraction as F; print(round(480*F('$z')))")
    "${app[@]}" --out "artifacts/mono/conformance-home-z${z//\//_}-k${k//\//_}" --gum-project "$snk" --gumx Snapback.gumx \
      --bin gum/artifacts/snkrx/Home.bin --canvas 270x480 --screen "Home:${w}x${h}" --zoom "$z" --text-scale "$k" --gum-ref "$@"
  }
  zoomed 2 2 --expect-oversampled || status=1
  zoomed 3 3 --expect-oversampled || status=1
  zoomed 8/3 8/3 --informational --expect-oversampled --crop-node Coins || status=1
  # k=3 at zoom 8/3: Gum swaps the 15px text to its Font40 page itself (15 * 8/3), GabKit draws it from Font45.
  zoomed 8/3 3 --informational || true
  # A viewport off the target's corner (a letterboxed window drawing straight to the back buffer): clips must follow it.
  "${app[@]}" --out artifacts/mono/conformance-home-viewport --gum-project "$snk" --gumx Snapback.gumx \
    --bin gum/artifacts/snkrx/Home.bin --canvas 270x480 --screen Home:270x480 --viewport-offset 13,7 --gum-ref || status=1
fi
exit $status
