#!/usr/bin/env bash
# Bakes screens of snkrx's Gum project with gum-bake, from a private copy (snkrx is read-only here).
# Usage: gum/scripts/snkrx-bake.sh [--out DIR [--cs-namespace NS]] [Root ...]  (default: Home; a root is a name or a `Prefix/`)
# --out DIR (or SNKRX_OUT) exports the bakes, their .deps files and referenced FontCache PNGs.
# --cs-namespace NS (or SNKRX_CS_NAMESPACE) also exports typed C# bindings for each named root.
# Env:   SNKRX_SRC  snkrx's `src` folder (default ~/ws/snkrx-inspr/src)
#        GUMCLI     (required) an executable that behaves like `gumcli` 2026.10.1.1, e.g. the one
#                   `dotnet tool install --tool-path DIR gumcli --version 2026.10.1.1` puts in DIR (resss02 no longer provides one)
#        SNKRX_TEXT_SCALES  space-separated text scales k (e.g. "2 3"): also generates the FontCache pages at
#                   FontSize * k and bakes them in (`gum-bake --text-scale k`), so `Tree.setTextScale(k)` draws text from
#                   pages rasterized at k times the size (Gum's font oversampling). Default: none. A product that is not a whole
#                   number is rounded up (the page `ceil(FontSize * k - 1e-4)`), and the runtime draws a text from the smallest
#                   baked page at or above its raster size, so a few scales cover any device zoom up to the largest.
#        SNKRX_EXTRA_TEXTURES  space-separated PNG paths, relative to the Gum project folder (as its SourceFile values are,
#                   `../../Snapback.Desktop/Content/Ui/x.png`), baked into the texture table with `gum-bake --texture` so the
#                   host can set a SourceFile to them at runtime. Default: every unit-*.png and art_map-*.png of
#                   Snapback.Desktop/Content/Ui (Home's Profile.Art and Stage.Map swaps). Set it empty for none.
# Output (all under gum/artifacts/, git-ignored):
#   snkrx-gum/            mirror of the folders the project references, same relative layout as snkrx's src/:
#                           Snapback.Game/Gum/ (the project), Snapback.Desktop/Content/{Ui,Fonts}
#   snkrx-fonts/fonts/    TTFs gumcli finds through XDG_DATA_HOME (no system font install)
#   snkrx/<Root>.bin      baked data
#
# Fonts: snkrx rasterizes text at runtime with KernSmith, registering its TTFs under the names "Lilita One" and
# "Fredoka SemiBold". gumcli (also KernSmith) finds a font by name only among installed fonts, and for Fredoka the
# file name and the `name` table both have to say "Fredoka SemiBold" (the TTF says "Fredoka Light"). So the script
# puts Lilita unchanged and a renamed Fredoka into a private font directory and points XDG_DATA_HOME at it.
#
# Text scales: gumcli's `fonts` has no size option, it bakes the FontSize of every variable it finds. So for each scale
# k the script makes a private copy of the project (snkrx-fonts/scaled-k<k>/) whose integer FontSize values are
# multiplied by k (rounded up to a whole number, as the baker names it: ceil(FontSize * k - 1e-4)), runs `gumcli fonts`
# on it, and copies the resulting pages (named by their raster size, e.g. Font30Lilita_One for a 10 at k = 3) into the
# project's FontCache. A text whose FontScale is not 1 (raster FontSize*FontScale*k) gets no page of its own: the runtime
# draws it from the smallest baked page at or above its raster size, or the regular page when there is none.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"        # gum/
src="${SNKRX_SRC:-$HOME/ws/snkrx-inspr/src}"
gumcli="${GUMCLI:-}"
art="$here/artifacts"
mirror="$art/snkrx-gum"
bake="$here/zig-out/bin/gum-bake"
[ -x "$bake" ] || { echo "build first: (cd $here && zig build -Doptimize=ReleaseSafe)" >&2; exit 2; }
[ -x "$gumcli" ] || { echo "GUMCLI must name an executable gumcli (got '$gumcli')" >&2; exit 2; }
[ -f "$src/Snapback.Game/Gum/Snapback.gumx" ] || { echo "no Snapback.gumx under $src" >&2; exit 2; }
export_dir="${SNKRX_OUT:-}"
cs_namespace="${SNKRX_CS_NAMESPACE:-}"
roots=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --out)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { echo "--out needs a directory" >&2; exit 2; }
      export_dir="$2"
      shift
      ;;
    --cs-namespace)
      [ "$#" -ge 2 ] && [ -n "$2" ] && [[ "$2" != --* ]] || { echo "--cs-namespace needs a namespace" >&2; exit 2; }
      cs_namespace="$2"
      shift
      ;;
    --*) echo "unknown option: $1" >&2; exit 2 ;;
    *) roots+=("$1") ;;
  esac
  shift
done
[ "${#roots[@]}" -gt 0 ] || roots=(Home)
if [ -n "$cs_namespace" ]; then
  [ -n "$export_dir" ] || { echo "--cs-namespace needs --out or SNKRX_OUT" >&2; exit 2; }
  for root in "${roots[@]}"; do
    [[ "$root" != */ ]] || { echo "--cs-namespace needs named roots, got prefix: $root" >&2; exit 2; }
  done
fi

fonts="$art/snkrx-fonts"
output="$art/snkrx"
if [ -n "$export_dir" ]; then
  mkdir -p "$here/.zig-cache"
  scratch="$(mktemp -d "$here/.zig-cache/snkrx-bake.XXXXXX")"
  trap 'rm -rf -- "$scratch"' EXIT
  mirror="$scratch/mirror"
  fonts="$scratch/fonts"
  output="$export_dir"
fi
gum_fonts() {
  env -u DISPLAY -u WAYLAND_DISPLAY XDG_DATA_HOME="$fonts" "$gumcli" fonts "$1"
}
proj="$mirror/Snapback.Game/Gum"

mkdir -p "$mirror/Snapback.Game/Gum" "$mirror/Snapback.Desktop/Content/Ui" "$mirror/Snapback.Desktop/Content/Fonts" "$output"
rsync -a --delete "$src/Snapback.Game/Gum/" "$proj/"
rsync -a --delete "$src/Snapback.Desktop/Content/Ui/" "$mirror/Snapback.Desktop/Content/Ui/"
rsync -a --delete "$src/Snapback.Desktop/Content/Fonts/" "$mirror/Snapback.Desktop/Content/Fonts/"

mkdir -p "$fonts/fonts"
cp "$mirror/Snapback.Desktop/Content/Fonts/LilitaOne-Regular.ttf" "$fonts/fonts/LilitaOne-Regular.ttf"
python3 -I "$here/scripts/ttf-rename.py" "$mirror/Snapback.Desktop/Content/Fonts/Fredoka-SemiBold.ttf" \
  "$fonts/fonts/FredokaSemiBold.ttf" "Fredoka SemiBold"

# the rsync above removed any FontCache from the copy, so every font is generated fresh
fonts_out="$(gum_fonts "$proj/Snapback.gumx" 2>&1)"
if grep -q "is not installed" <<<"$fonts_out"; then
  echo "$fonts_out" | grep "is not installed" | sort -u >&2
  echo "gumcli fell back to another font; see the header of this script" >&2
  exit 1
fi
echo "$fonts_out" | tail -1

# pages at the scaled raster sizes (see the header)
text_scale_args=()
for k in ${SNKRX_TEXT_SCALES:-}; do
  scaled="$fonts/scaled-k$k"
  rm -rf "$scaled"
  mkdir -p "$scaled"
  rsync -a --exclude FontCache "$proj/" "$scaled/"
  python3 -I - "$scaled" "$k" <<'PY'
import math, pathlib, re, sys
root, k = pathlib.Path(sys.argv[1]), float(sys.argv[2])
# <Variable ... Name="Inst.FontSize" ...> ... <Value xsi:type="xsd:int">N</Value>
pat = re.compile(r'(Name="(?:[A-Za-z0-9_]+\.)*FontSize"[^>]*>\s*<Value xsi:type="xsd:int">)(\d+)(</Value>)')
def mul(m):
    v = math.ceil(int(m.group(2)) * k - 1e-4)  # the baker's `ceil(raster - 1e-4)`
    return m.group(1) + str(v) + m.group(3)
n = 0
for f in list(root.rglob("*.gusx")) + list(root.rglob("*.gucx")) + list(root.rglob("*.gutx")):
    t = f.read_text(encoding="utf-8")
    u = pat.sub(mul, t)
    if u != t:
        f.write_text(u, encoding="utf-8")
        n += 1
print(f"k={k:g}: scaled FontSize in {n} files")
PY
  out="$(gum_fonts "$scaled/Snapback.gumx" 2>&1)"
  if grep -q "is not installed" <<<"$out"; then echo "$out" | grep "is not installed" | sort -u >&2; exit 1; fi
  echo "k=$k: $(echo "$out" | tail -1)"
  cp -n "$scaled"/FontCache/* "$proj/FontCache/"
  text_scale_args+=(--text-scale "$k")
done

# textures the host swaps in at runtime
extra=()
if [ "${SNKRX_EXTRA_TEXTURES+set}" = set ]; then
  read -r -a extra <<<"$SNKRX_EXTRA_TEXTURES"
else
  for f in "$mirror/Snapback.Desktop/Content/Ui"/unit-*.png "$mirror/Snapback.Desktop/Content/Ui"/art_map-*.png; do
    [ -f "$f" ] && extra+=("../../Snapback.Desktop/Content/Ui/$(basename "$f")")
  done
fi
texture_args=()
for t in ${extra[@]+"${extra[@]}"}; do texture_args+=(--texture "$t"); done
echo "extra textures: ${#extra[@]}"

status=0
for root in "${roots[@]}"; do
  name="${root%/}"
  out="$output/${name//\//_}.bin"
  echo "== $root"
  deps_args=()
  [ -z "$export_dir" ] || deps_args=(--deps "${out%.bin}.deps")
  cs_args=()
  [ -z "$cs_namespace" ] || cs_args=(--emit-cs "$cs_namespace" "${out%.bin}Nodes.g.cs")
  if ! "$bake" "$proj/Snapback.gumx" "$out" --root "$root" "${text_scale_args[@]}" "${texture_args[@]}" "${deps_args[@]}" "${cs_args[@]}"; then
    status=1
    continue
  fi
  [ -n "$export_dir" ] || continue
  echo "wrote ${out%.bin}.deps"
  [ -z "$cs_namespace" ] || echo "wrote ${out%.bin}Nodes.g.cs"
  if ! "$bake" "$out" --list-textures > "$scratch/textures"; then
    status=1
    continue
  fi
  while IFS= read -r path; do
    case "$path" in
      FontCache/*.[pP][nN][gG])
        if [[ "$path/" == */../* ]]; then
          echo "invalid FontCache path: $path" >&2
          status=1
          continue
        fi
        mkdir -p "$output/${path%/*}"
        cp -- "$proj/$path" "$output/$path"
        echo "wrote $output/$path"
        ;;
    esac
  done < "$scratch/textures"
done
exit "$status"
