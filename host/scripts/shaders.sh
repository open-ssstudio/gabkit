#!/bin/sh
# Regenerates the committed SPIR-V and MSL (docs/host.md, "Build and tools").
#   shaders.sh GLSLANG_SRC SPIRV_CROSS_SRC                       every GabKit shader, in host/shaders
#   shaders.sh GLSLANG_SRC SPIRV_CROSS_SRC --material SRC.frag --out DIR
#                                                                one game's sprite-material shader: the eight variants,
#                                                                NAME.abi, NAME.layout.zon (its parameter block) and SHA256SUMS in DIR
#   shaders.sh --list                                            every GabKit shader as ARTIFACT, SOURCE and DEFINES, tab-separated
#                                                                (needs no tools; the live reload reads it)
#   shaders.sh [TOOLS] --artifact NAME [--artifact NAME]... --out DIR
#                                                                only these GabKit shaders, as DIR/NAME.spv and DIR/NAME.msl
#   shaders.sh [TOOLS] --fragment SRC.frag --out DIR             one game's plain fragment shader (a post effect), as
#                                                                DIR/NAME.frag.spv and DIR/NAME.frag.msl, like a hand-run glslang and SPIRV-Cross
#   shaders.sh --work DIR ...                                    the same, building the tools under DIR/gabkit-shader-work
# With GABKIT_GLSLANG and GABKIT_SPIRV_CROSS set to built executables the two source arguments are not needed and
# nothing is built; otherwise the two tools are built under GABKIT_SHADER_WORK (default host/artifacts/shader-build), or under
# DIR/gabkit-shader-work with a leading `--work DIR` (the consumer build passes its cache). A material source includes
# GabKit's material.glsl (found through -I host/shaders).
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
work=${GABKIT_SHADER_WORK:-$here/artifacts/shader-build}
# --work DIR (first argument): build the tools under DIR/gabkit-shader-work (the consumer build passes its cache).
if [ "${1:-}" = "--work" ]; then
  work=$2/gabkit-shader-work
  shift 2
fi
glslang_bin=${GABKIT_GLSLANG:-}
cross_bin=${GABKIT_SPIRV_CROSS:-}
list=
if [ "${1:-}" = "--list" ]; then
  list=1
  shift
fi
if [ -z "$list" ] && { [ -z "$glslang_bin" ] || [ -z "$cross_bin" ]; }; then
  glslang=$(cd "$1" && pwd)
  cross=$(cd "$2" && pwd)
  shift 2
  mkdir -p "$work"
  cmake -S "$glslang" -B "$work/glslang" -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DENABLE_OPT=OFF -DENABLE_HLSL=OFF -DGLSLANG_TESTS=OFF -DGLSLANG_ENABLE_INSTALL=OFF
  cmake --build "$work/glslang" --target glslang-standalone -j 4
  cmake -S "$cross" -B "$work/cross" -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DSPIRV_CROSS_ENABLE_TESTS=OFF
  cmake --build "$work/cross" --target spirv-cross -j 4
  glslang_bin=$work/glslang/StandAlone/glslang
  cross_bin=$work/cross/spirv-cross
fi
material=
fragment=
artifacts=
out=
while [ $# -gt 0 ]; do
  case "$1" in
    --material) material=$2; shift 2 ;;
    --fragment) fragment=$2; shift 2 ;;
    --artifact) artifacts="$artifacts $2"; shift 2 ;;
    --out) out=$2; shift 2 ;;
    *) echo "shaders.sh: unknown argument $1" >&2; exit 2 ;;
  esac
done
if [ -n "$material$fragment$artifacts" ]; then
  [ -n "$out" ] || { echo "shaders.sh: --material, --fragment and --artifact need --out DIR" >&2; exit 2; }
  [ -n "$material" ] && material=$(cd "$(dirname "$material")" && pwd)/$(basename "$material")
  [ -n "$fragment" ] && fragment=$(cd "$(dirname "$fragment")" && pwd)/$(basename "$fragment")
  mkdir -p "$out"
  out=$(cd "$out" && pwd)
fi
shaders=$here/shaders
abi=$(sed -n 's/^#define GABKIT_MATERIAL_ABI \([0-9][0-9]*\).*/\1/p' "$shaders/material.glsl")
[ -n "$abi" ] || { echo "shaders.sh: material.glsl has no GABKIT_MATERIAL_ABI" >&2; exit 1; }

# A sprite-material fragment shader (it includes material.glsl) is built in eight variants, named NAME.frag
# (premultiplied pipeline), NAME-array.frag (atlas array pages, -DSPRITE_ARRAY), NAME-straight.frag and
# NAME-straight-array.frag (the straight-alpha pipeline, -DMATERIAL_STRAIGHT), NAME-masked-straight.frag and
# NAME-masked-straight-array.frag (a UI node's material under a soft mask, -DMATERIAL_MASKED), and
# NAME-glyph-straight-array.frag and NAME-glyph-masked-straight-array.frag (a UI text's glyphs, -DMATERIAL_GLYPH), each
# as .spv and .msl, plus NAME.abi.
# The embedded source hash covers the source, material.glsl and anything either includes.
build_material() {
  src=$1
  dir=$2
  name=$(basename "$src" .frag)
  for variant in "|" "-array|-DSPRITE_ARRAY" "-straight|-DMATERIAL_STRAIGHT" "-straight-array|-DSPRITE_ARRAY -DMATERIAL_STRAIGHT" "-masked-straight|-DMATERIAL_STRAIGHT -DMATERIAL_MASKED" "-masked-straight-array|-DSPRITE_ARRAY -DMATERIAL_STRAIGHT -DMATERIAL_MASKED" "-glyph-straight-array|-DSPRITE_ARRAY -DMATERIAL_STRAIGHT -DMATERIAL_GLYPH" "-glyph-masked-straight-array|-DSPRITE_ARRAY -DMATERIAL_STRAIGHT -DMATERIAL_MASKED -DMATERIAL_GLYPH"; do
    suffix=${variant%%|*}
    defines=${variant#*|}
    artifact=$dir/$name$suffix.frag
    # shellcheck disable=SC2086
    "$glslang_bin" --target-env vulkan1.0 -V "-I$shaders" "-I$(dirname "$src")" $defines "$src" -o "$artifact.spv"
    "$cross_bin" "$artifact.spv" --msl --msl-version 20000 --msl-decoration-binding --output "$artifact.msl"
    sed -i '${/^$/d;}' "$artifact.msl"
    python3 "$here/scripts/shader-source-hash.py" "-I$shaders" "$src" "$artifact"
  done
  echo "$abi" > "$dir/$name.abi"
}

# The GabKit shaders of host/shaders: one row per compiled file, `ARTIFACT SOURCE [DEFINES...]`. A source is built into several
# artifacts by its defines. `--list` prints the rows as tab-separated columns (the live reload reads them), `--artifact NAME`
# builds one row into `--out DIR`, and a plain run builds every row in host/shaders.
table() {
  cat <<'EOT'
quad.vert quad.vert
sprite-instanced.vert sprite-instanced.vert
quad-material.vert quad.vert -DGABKIT_MATERIAL
sprite-instanced-material.vert sprite-instanced.vert -DGABKIT_MATERIAL
sprite-particle.vert sprite-particle.vert
sprite-particle-material.vert sprite-particle-material.vert
sprite.frag sprite.frag
sprite-straight.frag sprite-straight.frag
sprite-array.frag sprite.frag -DSPRITE_ARRAY
sprite-straight-array.frag sprite-straight.frag -DSPRITE_ARRAY
sprite-sharp.frag sprite.frag -DSPRITE_SHARP
sprite-sharp-array.frag sprite.frag -DSPRITE_SHARP -DSPRITE_ARRAY
sprite-straight-sharp.frag sprite-straight.frag -DSPRITE_SHARP
sprite-straight-sharp-array.frag sprite-straight.frag -DSPRITE_SHARP -DSPRITE_ARRAY
glyph.frag glyph.frag
sprite-mask.frag sprite-mask.frag
sprite-mask-array.frag sprite-mask.frag -DSPRITE_ARRAY
sprite-mask-shared.frag sprite-mask-shared.frag
sprite-mask-premul.frag sprite-mask-premul.frag
glyph-mask.frag glyph-mask.frag
post.vert post.vert
post-down.frag post-down.frag
post-down-first.frag post-down.frag -DPREFILTER
post-down-first-hdr.frag post-down.frag -DPREFILTER -DHDR
post-up.frag post-up.frag
post-composite.frag post-composite.frag
post-composite-reinhard.frag post-composite-reinhard.frag
post-upscale.frag post-upscale.frag
post-shockwave.frag post-shockwave.frag
post-scanline.frag post-scanline.frag
post-copy.frag post-copy.frag
post-rotate.frag post-rotate.frag
post-edgewipe.frag post-edgewipe.frag
light-point.frag light-point.frag
light-point-occluded.frag light-point-occluded.frag
light-apply.frag light-apply.frag
shape.frag shape.frag
pbr.vert pbr.vert
pbr-skin.vert pbr-skin.vert
pbr-vat.vert pbr-vat.vert
pbr-clip.vert pbr.vert -DCLIP
pbr-skin-clip.vert pbr-skin.vert -DCLIP
pbr-vat-clip.vert pbr-vat.vert -DCLIP
pbr-shadow.vert pbr.vert -DPOOLED_CASTER
pbr-skin-shadow.vert pbr-skin.vert -DPOOLED_CASTER
pbr-vat-shadow.vert pbr-vat.vert -DPOOLED_CASTER
pbr-shadow-clip.vert pbr.vert -DPOOLED_CASTER -DCLIP
pbr-skin-shadow-clip.vert pbr-skin.vert -DPOOLED_CASTER -DCLIP
pbr-vat-shadow-clip.vert pbr-vat.vert -DPOOLED_CASTER -DCLIP
pbr.frag pbr.frag
pbr-mask.frag pbr.frag -DALPHA_MASK
pbr-blend.frag pbr.frag -DALPHA_BLEND
pbr-lit.frag pbr.frag -DLIGHTS
pbr-lit-mask.frag pbr.frag -DLIGHTS -DALPHA_MASK
pbr-lit-blend.frag pbr.frag -DLIGHTS -DALPHA_BLEND
pbr-lit-slim.frag pbr.frag -DLIGHTS -DSLIM
pbr-lit-slim-mask.frag pbr.frag -DLIGHTS -DSLIM -DALPHA_MASK
pbr-lit-slim-blend.frag pbr.frag -DLIGHTS -DSLIM -DALPHA_BLEND
pbr-lit-slim-wet.frag pbr.frag -DLIGHTS -DSLIM -DWET
pbr-lit-slim-wet-mask.frag pbr.frag -DLIGHTS -DSLIM -DWET -DALPHA_MASK
pbr-lit-slim-wet-blend.frag pbr.frag -DLIGHTS -DSLIM -DWET -DALPHA_BLEND
shadow.frag shadow.frag
shadow-mask.frag shadow-mask.frag
billboard.vert billboard.vert
billboard.frag billboard.frag
billboard-blend.frag billboard.frag -DBLEND
pbr-fog.frag pbr.frag -DFOG
pbr-fog-mask.frag pbr.frag -DFOG -DALPHA_MASK
pbr-fog-blend.frag pbr.frag -DFOG -DALPHA_BLEND
pbr-lit-fog.frag pbr.frag -DLIGHTS -DFOG
pbr-lit-fog-mask.frag pbr.frag -DLIGHTS -DFOG -DALPHA_MASK
pbr-lit-fog-blend.frag pbr.frag -DLIGHTS -DFOG -DALPHA_BLEND
billboard-fog.frag billboard.frag -DFOG
billboard-fog-blend.frag billboard.frag -DFOG -DBLEND
blob-shadow.vert blob-shadow.vert
blob-shadow.frag blob-shadow.frag
blob-shadow-fog.frag blob-shadow.frag -DFOG
fog-inject.comp fog-inject.comp
fog-integrate.comp fog-integrate.comp
pbr-ao.frag pbr.frag -DAO
pbr-ao-mask.frag pbr.frag -DAO -DALPHA_MASK
pbr-lit-ao.frag pbr.frag -DLIGHTS -DAO
pbr-lit-ao-mask.frag pbr.frag -DLIGHTS -DAO -DALPHA_MASK
pbr-fog-ao.frag pbr.frag -DFOG -DAO
pbr-fog-ao-mask.frag pbr.frag -DFOG -DAO -DALPHA_MASK
pbr-lit-fog-ao.frag pbr.frag -DLIGHTS -DFOG -DAO
pbr-lit-fog-ao-mask.frag pbr.frag -DLIGHTS -DFOG -DAO -DALPHA_MASK
ao.frag ao.frag
ao-blur.frag ao-blur.frag
ao-up.frag ao-up.frag
ao-depth.frag ao-depth.frag
dof.frag dof.frag
dof-low.frag dof-low.frag
dof-low-down.frag dof-low.frag -DDOF_DOWN
dof-low-blur.frag dof-low.frag -DDOF_BLUR
dof-mid.frag dof-mid.frag
dof-mid-down.frag dof-mid.frag -DDOF_DOWN
dof-mid-gather.frag dof-mid.frag -DDOF_GATHER
outline.vert outline.vert
outline-skin.vert outline-skin.vert
outline-vat.vert outline-vat.vert
outline-clip.vert outline.vert -DCLIP
outline-skin-clip.vert outline-skin.vert -DCLIP
outline-vat-clip.vert outline-vat.vert -DCLIP
outline.frag outline.frag
EOT
}

# build_artifact NAME SOURCE DEFINES DIR: builds one table row (SOURCE is relative to host/shaders, where this runs) as
# DIR/NAME.spv and DIR/NAME.msl, with the source hash stamped and the Metal fix-ups of the row applied.
build_artifact() {
  name=$1
  source=$2
  defines=$3
  artifact=$4/$name
  # shellcheck disable=SC2086
  "$glslang_bin" --target-env vulkan1.0 -V "-I$shaders" $defines "$source" -o "$artifact.spv"
  # The wading-clip stages write a hardware clip distance; the Metal copy for the fragment stage ([[user(clip0)]]) is dropped, no fragment reads it.
  case "$name" in
    pbr*-clip.vert | outline*-clip.vert) cross_extra=--msl-no-clip-distance-user-varying ;;
    *) cross_extra= ;;
  esac
  # shellcheck disable=SC2086
  "$cross_bin" "$artifact.spv" --msl --msl-version 20000 --msl-decoration-binding $cross_extra --output "$artifact.msl"
  case "$name" in
    quad.vert | quad-material.vert)
      # SPIR-V has separate descriptor sets. SDL Metal puts storage after uniforms.
      sed -i -E 's/(const device PaintTable\& [[:alnum:]_]+) \[\[buffer\(0\)\]\]/\1 [[buffer(1)]]/' "$artifact.msl"
      grep -q 'PaintTable.*\[\[buffer(1)\]\]' "$artifact.msl"
      ;;
    sprite-instanced.vert | sprite-instanced-material.vert | sprite-particle.vert | sprite-particle-material.vert)
      # Same shift for the two storage buffers (regions, instances) behind the uniform block.
      sed -i -E 's/(const device [[:alnum:]_]+\& [[:alnum:]_]+) \[\[buffer\(1\)\]\]/\1 [[buffer(2)]]/; s/(const device [[:alnum:]_]+\& [[:alnum:]_]+) \[\[buffer\(0\)\]\]/\1 [[buffer(1)]]/' "$artifact.msl"
      grep -q 'Regions& [[:alnum:]_]* \[\[buffer(1)\]\].*Instances& [[:alnum:]_]* \[\[buffer(2)\]\]' "$artifact.msl"
      ;;
    pbr-lit-fog-ao*.frag)
      # As pbr-lit-fog*.frag with the screen-space occlusion sampler (binding 7) and the rain map (binding 8) before the lights'
      # storage buffer (binding 9).
      sed -i -E 's/(const device Lit\& [[:alnum:]_]+) \[\[buffer\(9\)\]\]/\1 [[buffer(3)]]/' "$artifact.msl"
      grep -q 'Lit& [[:alnum:]_]* \[\[buffer(3)\]\]' "$artifact.msl"
      ;;
    pbr-lit-ao*.frag)
      # As pbr-lit*.frag with the occlusion sampler (binding 6) and the rain map (binding 7) before the storage buffer (binding 8).
      sed -i -E 's/(const device Lit\& [[:alnum:]_]+) \[\[buffer\(8\)\]\]/\1 [[buffer(2)]]/' "$artifact.msl"
      grep -q 'Lit& [[:alnum:]_]* \[\[buffer(2)\]\]' "$artifact.msl"
      ;;
    pbr-lit-fog*.frag)
      # The lights' storage buffer (set 2, after the six samplers, the fog volume and the rain map) sits behind the Scene,
      # Material and FogApply uniform blocks.
      sed -i -E 's/(const device Lit\& [[:alnum:]_]+) \[\[buffer\(8\)\]\]/\1 [[buffer(3)]]/' "$artifact.msl"
      grep -q 'Lit& [[:alnum:]_]* \[\[buffer(3)\]\]' "$artifact.msl"
      ;;
    pbr-lit*.frag)
      # The lights' storage buffer (set 2, after the six samplers and the rain map) sits behind the Scene and Material uniform blocks.
      sed -i -E 's/(const device Lit\& [[:alnum:]_]+) \[\[buffer\(7\)\]\]/\1 [[buffer(2)]]/' "$artifact.msl"
      grep -q 'Lit& [[:alnum:]_]* \[\[buffer(2)\]\]' "$artifact.msl"
      ;;
    fog-inject.comp)
      # SDL Metal numbers a compute pass's textures sampled first, then read-write storage ones, and its buffers uniform
      # blocks first: the scatter volume is texture 3 (after the atlas, history and modulation), the light buffer buffer 2.
      sed -i -E 's/(access::write> o_scatter) \[\[texture\(0\)\]\]/\1 [[texture(3)]]/; s/(const device Lit\& [[:alnum:]_]+) \[\[buffer\(3\)\]\]/\1 [[buffer(2)]]/' "$artifact.msl"
      grep -q 'o_scatter \[\[texture(3)\]\]' "$artifact.msl"
      grep -q 'Lit& [[:alnum:]_]* \[\[buffer(2)\]\]' "$artifact.msl"
      ;;
    fog-integrate.comp)
      # The integrated volume is texture 1, behind the scatter volume it reads.
      sed -i -E 's/(access::write> o_fog) \[\[texture\(0\)\]\]/\1 [[texture(1)]]/' "$artifact.msl"
      grep -q 'o_fog \[\[texture(1)\]\]' "$artifact.msl"
      ;;
    pbr.vert | pbr-clip.vert | pbr-shadow.vert | pbr-shadow-clip.vert | outline.vert | outline-clip.vert)
      # The instance storage buffer sits behind the one uniform block.
      sed -i -E 's/(const device Instances\& [[:alnum:]_]+) \[\[buffer\(0\)\]\]/\1 [[buffer(1)]]/' "$artifact.msl"
      grep -q 'Instances& [[:alnum:]_]* \[\[buffer(1)\]\]' "$artifact.msl"
      ;;
    pbr-skin.vert | pbr-skin-clip.vert | pbr-skin-shadow.vert | pbr-skin-shadow-clip.vert | outline-skin.vert | outline-skin-clip.vert)
      # Two storage buffers (instances, palette) behind the one uniform block.
      sed -i -E 's/(const device Palette\& [[:alnum:]_]+) \[\[buffer\(1\)\]\]/\1 [[buffer(2)]]/; s/(const device Instances\& [[:alnum:]_]+) \[\[buffer\(0\)\]\]/\1 [[buffer(1)]]/' "$artifact.msl"
      grep -q 'Instances& [[:alnum:]_]* \[\[buffer(1)\]\].*Palette& [[:alnum:]_]* \[\[buffer(2)\]\]' "$artifact.msl"
      ;;
    pbr-vat.vert | pbr-vat-clip.vert | pbr-vat-shadow.vert | pbr-vat-shadow-clip.vert | outline-vat.vert | outline-vat-clip.vert)
      # Two storage buffers (instances, atlas) behind the one uniform block, as for pbr-skin.vert.
      sed -i -E 's/(const device Atlas\& [[:alnum:]_]+) \[\[buffer\(1\)\]\]/\1 [[buffer(2)]]/; s/(const device Instances\& [[:alnum:]_]+) \[\[buffer\(0\)\]\]/\1 [[buffer(1)]]/' "$artifact.msl"
      grep -q 'Instances& [[:alnum:]_]* \[\[buffer(1)\]\].*Atlas& [[:alnum:]_]* \[\[buffer(2)\]\]' "$artifact.msl"
      ;;
  esac
  sed -i '${/^$/d;}' "$artifact.msl"
  python3 "$here/scripts/shader-source-hash.py" "$source" "$artifact"
}

if [ -n "$list" ]; then
  table | while read -r name source defines; do printf '%s\t%s\t%s\n' "$name" "$source" "$defines"; done
  exit 0
fi
if [ -n "$material" ]; then
  build_material "$material" "$out"
  # The layout file (docs/formats/material-layout.md): the parameter block's members, from reflection of the plain variant.
  name=$(basename "$material" .frag)
  mkdir -p "$work"
  "$cross_bin" "$out/$name.frag.spv" --reflect --output "$work/$name.reflect.json"
  python3 "$here/scripts/material-layout.py" "$work/$name.reflect.json" "$name" "$out/$name.layout.zon"
  rm -f "$work/$name.reflect.json"
  (cd "$out" && sha256sum -- *.frag.spv *.frag.msl *.abi *.layout.zon > SHA256SUMS)
  exit 0
fi
if [ -n "$fragment" ]; then
  name=$(basename "$fragment")
  "$glslang_bin" --target-env vulkan1.0 -V "-I$shaders" "-I$(dirname "$fragment")" "$fragment" -o "$out/$name.spv"
  "$cross_bin" "$out/$name.spv" --msl --msl-version 20000 --msl-decoration-binding --output "$out/$name.msl"
  exit 0
fi
if [ -n "$artifacts" ]; then
  cd "$shaders"
  # The names are words, never patterns. At most GABKIT_SHADER_JOBS (4) rows build at once; each writes its own files.
  set -f
  jobs=${GABKIT_SHADER_JOBS:-4}
  case "$jobs" in ''|*[!0-9]*|0) jobs=4 ;; esac
  status=0
  running=0
  pids=
  for wanted in $artifacts; do
    (
      table | { found=; while read -r name source defines; do
        [ "$name" = "$wanted" ] || continue
        build_artifact "$name" "$source" "$defines" "$out"
        found=1
      done; [ -n "$found" ] || { echo "shaders.sh: no shader named $wanted (shaders.sh --list)" >&2; exit 1; }; }
    ) &
    pids="$pids $!"
    running=$((running + 1))
    if [ "$running" -ge "$jobs" ]; then
      for pid in $pids; do wait "$pid" || status=1; done
      pids=
      running=0
    fi
  done
  for pid in $pids; do wait "$pid" || status=1; done
  set +f
  exit "$status"
fi

cd "$shaders"
build_material "$PWD/sprite-material.frag" "$PWD"
for f in custom/*.frag; do build_material "$PWD/$f" "$PWD/custom"; done
table | while read -r name source defines; do build_artifact "$name" "$source" "$defines" "$PWD"; done
# The environment module's shaders (gk_env3d, docs/3d.md "Environment module hooks"): host/shaders/env3d, with its own SHA256SUMS. A source
# includes the host's shared classic-fog.glsl through -I.
(
  cd env3d
  for artifact in ground-fog.vert ground-fog.frag ground-fog-lit.frag ground-fog-fx.vert ground-fog-fx.frag ground-fog-fx-lit.frag ground-fog-shafts.frag ground-fog-motion.vert ground-fog-baked.frag ground-fog-bake.vert ground-fog-bake.frag ground-fog-bake-lit.frag ground-fog-bake-shafts.frag field-sim.frag field-debug.frag field-crowd.vert field-crowd.frag rain.vert splash.vert rain.frag rain-fog.frag water-surface.vert water-surface.frag water-surface-fog.frag water-reflect.frag water-wave.frag water-source.vert water-source.frag; do
    source=$artifact
    set -- "-I$PWD" "-I$shaders"
    case "$artifact" in
      water-surface-fog.frag)
        source=water-surface.frag
        set -- "$@" -DFOG
        ;;
      rain-fog.frag)
        source=rain.frag
        set -- "$@" -DFOG
        ;;
      ground-fog-lit.frag)
        source=ground-fog.frag
        set -- "$@" -DSHADOW
        ;;
      # G3-4e: flow advection and fog lights (docs/3d.md "Ground fog (G3-4d)").
      ground-fog-fx.vert)
        source=ground-fog.vert
        set -- "$@" -DFX
        ;;
      ground-fog-fx.frag)
        source=ground-fog.frag
        set -- "$@" -DFX
        ;;
      ground-fog-shafts.frag)
        source=ground-fog.frag
        set -- "$@" -DFX -DSHADOW -DSHAFTS
        ;;
      ground-fog-fx-lit.frag)
        source=ground-fog.frag
        set -- "$@" -DFX -DSHADOW
        ;;
      ground-fog-motion.vert)
        source=ground-fog.vert
        set -- "$@" -DFX -DMOTION
        ;;
      # The MOTION fog is baked into a world-space target (docs/3d.md "Ground fog on a tiler"): the bake shaders, and the fragment that draws it.
      ground-fog-bake.vert)
        set -- "$@" -DFX -DMOTION
        ;;
      ground-fog-baked.frag)
        set -- "$@" -DFX -DMOTION
        ;;
      ground-fog-bake.frag)
        source=ground-fog.frag
        set -- "$@" -DFX -DMOTION -DBAKE
        ;;
      ground-fog-bake-lit.frag)
        source=ground-fog.frag
        set -- "$@" -DFX -DMOTION -DBAKE -DSHADOW
        ;;
      ground-fog-bake-shafts.frag)
        source=ground-fog.frag
        set -- "$@" -DFX -DMOTION -DBAKE -DSHADOW -DSHAFTS
        ;;
    esac
    "$glslang_bin" --target-env vulkan1.0 -V "$@" "$source" -o "$artifact.spv"
    "$cross_bin" "$artifact.spv" --msl --msl-version 20000 --msl-decoration-binding --output "$artifact.msl"
    case "$artifact" in
      ground-fog-lit.frag | ground-fog-fx-lit.frag | ground-fog-shafts.frag | ground-fog-bake-lit.frag | ground-fog-bake-shafts.frag)
        # One uniform block (buffer 0), so the light buffer is the first storage buffer behind it: SDL Metal puts storage after uniforms.
        sed -i -E 's/(const device Lit\& [[:alnum:]_]+) \[\[buffer\([45]\)\]\]/\1 [[buffer(1)]]/' "$artifact.msl"
        grep -q 'Lit& [[:alnum:]_]* \[\[buffer(1)\]\]' "$artifact.msl"
        ;;
    esac
    sed -i '${/^$/d;}' "$artifact.msl"
    python3 ../../scripts/shader-source-hash.py "-I$shaders" "$source" "$artifact"
  done
  sha256sum ground-fog.glsl ground-fog-ubo.glsl ground-fog.vert* ground-fog.frag* ground-fog-lit.frag* ground-fog-fx.vert* ground-fog-fx.frag* ground-fog-fx-lit.frag* ground-fog-shafts.frag* ground-fog-motion.vert* ground-fog-baked.frag* ground-fog-bake.vert* ground-fog-bake.frag* ground-fog-bake-lit.frag* ground-fog-bake-shafts.frag* field-sim.frag* field-debug.frag* field-crowd.vert* field-crowd.frag* rain.glsl rain.vert* splash.vert* rain.frag* rain-fog.frag* water-shore.glsl water-surface.vert* water-surface.frag* water-surface-fog.frag* water-reflect.frag* water-wave.frag* water-source.vert* water-source.frag* > SHA256SUMS
)
# The impostor module's shaders (gk_impostor, docs/impostors.md): host/shaders/impostor, with its own SHA256SUMS.
(
  cd impostor
  for artifact in impostor.vert impostor-normal.vert impostor.frag impostor-normal.frag impostor-blob.vert impostor-blob.frag; do
    source=$artifact
    set -- "-I$PWD" "-I$shaders"
    case "$artifact" in
      # The flat-lit sprite and the one with the baked normal map.
      impostor-normal.vert)
        source=impostor.vert
        set -- "$@" -DNORMALMAP
        ;;
      impostor-normal.frag)
        source=impostor.frag
        set -- "$@" -DNORMALMAP
        ;;
    esac
    "$glslang_bin" --target-env vulkan1.0 -V "$@" "$source" -o "$artifact.spv"
    "$cross_bin" "$artifact.spv" --msl --msl-version 20000 --msl-decoration-binding --output "$artifact.msl"
    case "$artifact" in
      *.vert)
        # One uniform block (buffer 0), so the storage buffers follow it: the enemies (binding 0) at 1, the light buffer (binding 1) at 2.
        sed -i -E 's/(const device Lit\& [[:alnum:]_]+) \[\[buffer\(1\)\]\]/\1 [[buffer(2)]]/; s/(const device Records\& [[:alnum:]_]+) \[\[buffer\(0\)\]\]/\1 [[buffer(1)]]/' "$artifact.msl"
        ;;
    esac
    sed -i '${/^$/d;}' "$artifact.msl"
    python3 ../../scripts/shader-source-hash.py "-I$shaders" "$source" "$artifact"
  done
  sha256sum impostor.glsl impostor.vert* impostor-normal.vert* impostor.frag* impostor-normal.frag* impostor-blob.vert* impostor-blob.frag* > SHA256SUMS
)
# The scene editor's private line pipeline has its own SHA256SUMS.
(
  cd "$here/tools/scene-edit/shaders"
  for source in line.vert line.frag; do
    "$glslang_bin" --target-env vulkan1.0 -V "$source" -o "$source.spv"
    "$cross_bin" "$source.spv" --msl --msl-version 20000 --msl-decoration-binding --output "$source.msl"
    sed -i -e "s/[[:blank:]]*$//" -e '${/^$/d;}' "$source.msl"
  done
  sha256sum line.vert* line.frag* > SHA256SUMS
)
mkdir -p "$work/efk-metal"
for source in effekseer/*.vert effekseer/*.frag effekseer/*.comp; do
  # Effekseer's sources are already in SDL's SPIR-V layout (scripts/efk-shaders.py). SDL Metal wants storage
  # buffers behind the uniforms, so MSL comes from a variant that differs only in those bindings.
  "$glslang_bin" --target-env vulkan1.0 -V "$source" -o "$source.spv"
  variant=$work/efk-metal/${source#effekseer/}
  python3 -I ../scripts/efk-shaders.py metal "$source" "$variant"
  "$glslang_bin" --target-env vulkan1.0 -V "$variant" -o "$variant.spv"
  "$cross_bin" "$variant.spv" --msl --msl-version 20000 --msl-decoration-binding --output "$source.msl"
  sed -i '${/^$/d;}' "$source.msl"
  python3 ../scripts/shader-source-hash.py "$source" "$source"
done
sha256sum quad.vert* quad-material.vert* sprite-instanced.vert* sprite-instanced-material.vert* sprite-particle.vert* sprite-particle-material.vert* sprite.frag* sprite-straight.frag* sprite-array.frag* sprite-straight-array.frag* sprite-sharp*.frag* sprite-straight-sharp*.frag* sprite-sharp.glsl glyph.frag* sprite-mask*.frag* glyph-mask.frag* mask.glsl classic-fog.glsl pbr-flash.glsl outline.glsl post.vert* post-down.frag* post-down-first.frag.* post-down-first-hdr.frag.* post-up.frag* post-composite.frag* post-composite-reinhard.frag* post-upscale.frag* post-shockwave.frag* post-scanline.frag* post-copy.frag* post-rotate.frag* post-edgewipe.frag* light-point.frag* light-point-occluded.frag* light-apply.frag* shape.frag* pbr.vert* pbr-skin.vert* pbr-vat.vert* pbr-clip.vert* pbr-skin-clip.vert* pbr-vat-clip.vert* pbr*-shadow*.vert.* pbr.frag* pbr-mask.frag* pbr-blend.frag* pbr-lit.frag* pbr-lit-mask.frag* pbr-lit-blend.frag* pbr-lit-slim*.frag* shadow.frag* shadow-mask.frag* billboard.vert* billboard.frag* billboard-blend.frag* pbr-fog.frag* pbr-fog-mask.frag* pbr-fog-blend.frag* pbr-lit-fog.frag* pbr-lit-fog-mask.frag* pbr-lit-fog-blend.frag* billboard-fog.frag* billboard-fog-blend.frag* blob-shadow.vert* blob-shadow*.frag* fog-inject.comp* fog-integrate.comp* pbr-ao.frag* pbr-ao-mask.frag* pbr-lit-ao.frag* pbr-lit-ao-mask.frag* pbr-fog-ao.frag* pbr-fog-ao-mask.frag* pbr-lit-fog-ao.frag* pbr-lit-fog-ao-mask.frag* ao.frag* ao-blur.frag* ao-up.frag* ao-depth.frag* dof.frag* dof-low*.frag* dof-mid*.frag* outline*.vert* outline.frag* dof-common.glsl material.glsl sprite-material*.frag* sprite-material.abi custom/*.frag* custom/*.abi effekseer/*.vert* effekseer/*.frag* effekseer/*.comp* > SHA256SUMS
