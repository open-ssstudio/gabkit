#!/usr/bin/env bash
# Bakes screens of snkrx's Gum project with gum-bake, from a private copy (snkrx is read-only here).
# Usage: gum/scripts/snkrx-bake.sh [Root ...]     (default: Home; a root is a screen/component name or a `Prefix/`)
# Env:   SNKRX_SRC  snkrx's `src` folder (default ~/ws/snkrx-inspr/src)
#        RESSS_REPO resss02 checkout whose tools/gum.sh runs gumcli (default ~/ws/idle-001)
#        SNKRX_TEXT_SCALES  space-separated text scales k (e.g. "2 3"): also generates the FontCache pages at
#                   FontSize * k and bakes them in (`gum-bake --text-scale k`), so `Tree.setTextScale(k)` draws text from
#                   pages rasterized at k times the size (Gum's font oversampling). Default: none.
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
# multiplied by k, runs `gumcli fonts` on it, and copies the resulting pages (named by their raster size, e.g.
# Font30Lilita_One for a 10 at k = 3) into the project's FontCache. A FontSize*k that is not a whole number cannot be
# written to the int variable and is skipped, so is a text whose FontScale is not 1 (raster FontSize*FontScale*k):
# the runtime draws those from the regular page, as Gum does without the file.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"        # gum/
src="${SNKRX_SRC:-$HOME/ws/snkrx-inspr/src}"
repo="${RESSS_REPO:-$HOME/ws/idle-001}"
art="$here/artifacts"
mirror="$art/snkrx-gum"
proj="$mirror/Snapback.Game/Gum"
bake="$here/zig-out/bin/gum-bake"
[ -x "$bake" ] || { echo "build first: (cd $here && zig build -Doptimize=ReleaseSafe)" >&2; exit 2; }
[ -f "$src/Snapback.Game/Gum/Snapback.gumx" ] || { echo "no Snapback.gumx under $src" >&2; exit 2; }
roots=("$@"); [ "${#roots[@]}" -gt 0 ] || roots=(Home)

mkdir -p "$mirror/Snapback.Game/Gum" "$mirror/Snapback.Desktop/Content/Ui" "$mirror/Snapback.Desktop/Content/Fonts" "$art/snkrx"
rsync -a --delete "$src/Snapback.Game/Gum/" "$proj/"
rsync -a --delete "$src/Snapback.Desktop/Content/Ui/" "$mirror/Snapback.Desktop/Content/Ui/"
rsync -a --delete "$src/Snapback.Desktop/Content/Fonts/" "$mirror/Snapback.Desktop/Content/Fonts/"

fonts="$art/snkrx-fonts"
mkdir -p "$fonts/fonts"
cp "$mirror/Snapback.Desktop/Content/Fonts/LilitaOne-Regular.ttf" "$fonts/fonts/LilitaOne-Regular.ttf"
python3 -I "$here/scripts/ttf-rename.py" "$mirror/Snapback.Desktop/Content/Fonts/Fredoka-SemiBold.ttf" \
  "$fonts/fonts/FredokaSemiBold.ttf" "Fredoka SemiBold"

# the rsync above removed any FontCache from the copy, so every font is generated fresh
(cd "$repo" && tools/dotnet.sh tool restore >/dev/null)
fonts_out="$(XDG_DATA_HOME="$fonts" GUM_TOOLS_RESTORED=1 "$repo/tools/gum.sh" fonts "$proj/Snapback.gumx" 2>&1)"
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
import pathlib, re, sys
root, k = pathlib.Path(sys.argv[1]), float(sys.argv[2])
# <Variable ... Name="Inst.FontSize" ...> ... <Value xsi:type="xsd:int">N</Value>
pat = re.compile(r'(Name="(?:[A-Za-z0-9_]+\.)*FontSize"[^>]*>\s*<Value xsi:type="xsd:int">)(\d+)(</Value>)')
skipped = set()
def mul(m):
    v = int(m.group(2)) * k
    if v != int(v):
        skipped.add(m.group(2))
        return m.group(0)
    return m.group(1) + str(int(v)) + m.group(3)
n = 0
for f in list(root.rglob("*.gusx")) + list(root.rglob("*.gucx")) + list(root.rglob("*.gutx")):
    t = f.read_text(encoding="utf-8")
    u = pat.sub(mul, t)
    if u != t:
        f.write_text(u, encoding="utf-8")
        n += 1
if skipped:
    print(f"k={k:g}: FontSize {sorted(skipped, key=int)} * k is not a whole number, left as is", file=sys.stderr)
print(f"k={k:g}: scaled FontSize in {n} files")
PY
  out="$(XDG_DATA_HOME="$fonts" GUM_TOOLS_RESTORED=1 "$repo/tools/gum.sh" fonts "$scaled/Snapback.gumx" 2>&1)"
  if grep -q "is not installed" <<<"$out"; then echo "$out" | grep "is not installed" | sort -u >&2; exit 1; fi
  echo "k=$k: $(echo "$out" | tail -1)"
  cp -n "$scaled"/FontCache/* "$proj/FontCache/"
  text_scale_args+=(--text-scale "$k")
done

status=0
for root in "${roots[@]}"; do
  name="${root%/}"
  out="$art/snkrx/${name//\//_}.bin"
  echo "== $root"
  "$bake" "$proj/Snapback.gumx" "$out" --root "$root" ${text_scale_args[@]+"${text_scale_args[@]}"} || status=1
done
exit $status
