#!/bin/sh
# Regenerates the committed SPIR-V and MSL (docs/host.md, "Build and tools").
#   shaders.sh GLSLANG_SRC SPIRV_CROSS_SRC                       every GabKit shader, in host/shaders
#   shaders.sh GLSLANG_SRC SPIRV_CROSS_SRC --material SRC.frag --out DIR
#                                                                one game's sprite-material shader: the six variants,
#                                                                NAME.abi and SHA256SUMS in DIR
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
if [ -z "$glslang_bin" ] || [ -z "$cross_bin" ]; then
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
out=
while [ $# -gt 0 ]; do
  case "$1" in
    --material) material=$2; shift 2 ;;
    --out) out=$2; shift 2 ;;
    *) echo "shaders.sh: unknown argument $1" >&2; exit 2 ;;
  esac
done
if [ -n "$material" ]; then
  [ -n "$out" ] || { echo "shaders.sh: --material needs --out DIR" >&2; exit 2; }
  material=$(cd "$(dirname "$material")" && pwd)/$(basename "$material")
  mkdir -p "$out"
  out=$(cd "$out" && pwd)
fi
shaders=$here/shaders
abi=$(sed -n 's/^#define GABKIT_MATERIAL_ABI \([0-9][0-9]*\).*/\1/p' "$shaders/material.glsl")
[ -n "$abi" ] || { echo "shaders.sh: material.glsl has no GABKIT_MATERIAL_ABI" >&2; exit 1; }

# A sprite-material fragment shader (it includes material.glsl) is built in six variants, named NAME.frag
# (premultiplied pipeline), NAME-array.frag (atlas array pages, -DSPRITE_ARRAY), NAME-straight.frag and
# NAME-straight-array.frag (the straight-alpha pipeline, -DMATERIAL_STRAIGHT), and NAME-masked-straight.frag and
# NAME-masked-straight-array.frag (a UI node's material under a soft mask, -DMATERIAL_MASKED), each as .spv and .msl,
# plus NAME.abi.
# The embedded source hash covers the source, material.glsl and anything either includes.
build_material() {
  src=$1
  dir=$2
  name=$(basename "$src" .frag)
  for variant in "|" "-array|-DSPRITE_ARRAY" "-straight|-DMATERIAL_STRAIGHT" "-straight-array|-DSPRITE_ARRAY -DMATERIAL_STRAIGHT" "-masked-straight|-DMATERIAL_STRAIGHT -DMATERIAL_MASKED" "-masked-straight-array|-DSPRITE_ARRAY -DMATERIAL_STRAIGHT -DMATERIAL_MASKED"; do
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

if [ -n "$material" ]; then
  build_material "$material" "$out"
  (cd "$out" && sha256sum -- *.frag.spv *.frag.msl *.abi > SHA256SUMS)
  exit 0
fi

cd "$shaders"
build_material "$PWD/sprite-material.frag" "$PWD"
for f in custom/*.frag; do build_material "$PWD/$f" "$PWD/custom"; done
for artifact in quad.vert sprite-instanced.vert quad-material.vert sprite-instanced-material.vert sprite-particle.vert sprite-particle-material.vert sprite.frag sprite-straight.frag sprite-array.frag sprite-straight-array.frag sprite-sharp.frag sprite-sharp-array.frag sprite-straight-sharp.frag sprite-straight-sharp-array.frag glyph.frag sprite-mask.frag sprite-mask-array.frag sprite-mask-shared.frag sprite-mask-premul.frag glyph-mask.frag post.vert post-down.frag post-down-first.frag post-down-first-hdr.frag post-up.frag post-composite.frag post-composite-reinhard.frag post-upscale.frag post-shockwave.frag post-scanline.frag post-copy.frag post-rotate.frag post-edgewipe.frag light-point.frag light-point-occluded.frag light-apply.frag shape.frag pbr.vert pbr-skin.vert pbr-vat.vert pbr-clip.vert pbr-skin-clip.vert pbr-vat-clip.vert pbr-shadow.vert pbr-skin-shadow.vert pbr-vat-shadow.vert pbr-shadow-clip.vert pbr-skin-shadow-clip.vert pbr-vat-shadow-clip.vert pbr.frag pbr-mask.frag pbr-blend.frag pbr-lit.frag pbr-lit-mask.frag pbr-lit-blend.frag pbr-lit-slim.frag pbr-lit-slim-mask.frag pbr-lit-slim-blend.frag pbr-lit-slim-wet.frag pbr-lit-slim-wet-mask.frag pbr-lit-slim-wet-blend.frag shadow.frag shadow-mask.frag billboard.vert billboard.frag billboard-blend.frag pbr-fog.frag pbr-fog-mask.frag pbr-fog-blend.frag pbr-lit-fog.frag pbr-lit-fog-mask.frag pbr-lit-fog-blend.frag billboard-fog.frag billboard-fog-blend.frag fog-inject.comp fog-integrate.comp pbr-ao.frag pbr-ao-mask.frag pbr-lit-ao.frag pbr-lit-ao-mask.frag pbr-fog-ao.frag pbr-fog-ao-mask.frag pbr-lit-fog-ao.frag pbr-lit-fog-ao-mask.frag ao.frag ao-blur.frag ao-up.frag ao-depth.frag dof.frag dof-low.frag dof-low-down.frag dof-low-blur.frag dof-mid.frag dof-mid-down.frag dof-mid-gather.frag; do
  source=$artifact
  set -- "-I$PWD"
  case "$artifact" in
    sprite-particle-material.vert)
      # Its own source (not the GABKIT_MATERIAL variant of sprite-particle.vert): the default particle shader's artifacts stay put.
      ;;
    *-material.vert)
      source=${artifact%-material.vert}.vert
      set -- "$@" -DGABKIT_MATERIAL
      ;;
    # Sharp pixel-art sampling (Filter.sharp): the same sources with the bounds clamp and the derivative maths in.
    sprite-sharp.frag | sprite-sharp-array.frag)
      source=sprite.frag
      set -- "$@" -DSPRITE_SHARP
      case "$artifact" in *-array.frag) set -- "$@" -DSPRITE_ARRAY ;; esac
      ;;
    sprite-straight-sharp.frag | sprite-straight-sharp-array.frag)
      source=sprite-straight.frag
      set -- "$@" -DSPRITE_SHARP
      case "$artifact" in *-array.frag) set -- "$@" -DSPRITE_ARRAY ;; esac
      ;;
    sprite-array.frag | sprite-straight-array.frag)
      source=${artifact%-array.frag}.frag
      set -- "$@" -DSPRITE_ARRAY
      ;;
    sprite-mask-array.frag)
      source=sprite-mask.frag
      set -- "$@" -DSPRITE_ARRAY
      ;;
    post-down-first.frag)
      source=post-down.frag
      set -- "$@" -DPREFILTER
      ;;
    post-down-first-hdr.frag)
      source=post-down.frag
      set -- "$@" -DPREFILTER -DHDR
      ;;
    # The wading clip's vertex stages (docs/3d.md "Wading clip"): the same sources with the clip distance written.
    pbr-clip.vert)
      source=pbr.vert
      set -- "$@" -DCLIP
      ;;
    pbr-skin-clip.vert)
      source=pbr-skin.vert
      set -- "$@" -DCLIP
      ;;
    pbr-vat-clip.vert)
      source=pbr-vat.vert
      set -- "$@" -DCLIP
      ;;
    pbr*-shadow.vert)
      source=${artifact%-shadow.vert}.vert
      set -- "$@" -DPOOLED_CASTER
      ;;
    pbr*-shadow-clip.vert)
      source=${artifact%-shadow-clip.vert}.vert
      set -- "$@" -DPOOLED_CASTER -DCLIP
      ;;
    # The depth of field's half-size passes (docs/3d.md "Depth of field"): one source each, the pass picked by a define.
    dof-low-down.frag)
      source=dof-low.frag
      set -- "$@" -DDOF_DOWN
      ;;
    dof-low-blur.frag)
      source=dof-low.frag
      set -- "$@" -DDOF_BLUR
      ;;
    dof-mid-down.frag)
      source=dof-mid.frag
      set -- "$@" -DDOF_DOWN
      ;;
    dof-mid-gather.frag)
      source=dof-mid.frag
      set -- "$@" -DDOF_GATHER
      ;;
    pbr-mask.frag)
      source=pbr.frag
      set -- "$@" -DALPHA_MASK
      ;;
    pbr-blend.frag)
      source=pbr.frag
      set -- "$@" -DALPHA_BLEND
      ;;
    pbr-lit.frag)
      source=pbr.frag
      set -- "$@" -DLIGHTS
      ;;
    pbr-lit-mask.frag)
      source=pbr.frag
      set -- "$@" -DLIGHTS -DALPHA_MASK
      ;;
    pbr-lit-slim.frag)
      source=pbr.frag
      set -- "$@" -DLIGHTS -DSLIM
      ;;
    pbr-lit-slim-mask.frag)
      source=pbr.frag
      set -- "$@" -DLIGHTS -DSLIM -DALPHA_MASK
      ;;
    pbr-lit-slim-blend.frag)
      source=pbr.frag
      set -- "$@" -DLIGHTS -DSLIM -DALPHA_BLEND
      ;;
    pbr-lit-slim-wet.frag)
      source=pbr.frag
      set -- "$@" -DLIGHTS -DSLIM -DWET
      ;;
    pbr-lit-slim-wet-mask.frag)
      source=pbr.frag
      set -- "$@" -DLIGHTS -DSLIM -DWET -DALPHA_MASK
      ;;
    pbr-lit-slim-wet-blend.frag)
      source=pbr.frag
      set -- "$@" -DLIGHTS -DSLIM -DWET -DALPHA_BLEND
      ;;
    pbr-lit-blend.frag)
      source=pbr.frag
      set -- "$@" -DLIGHTS -DALPHA_BLEND
      ;;
    billboard-blend.frag)
      source=billboard.frag
      set -- "$@" -DBLEND
      ;;
    pbr-fog.frag)
      source=pbr.frag
      set -- "$@" -DFOG
      ;;
    pbr-fog-mask.frag)
      source=pbr.frag
      set -- "$@" -DFOG -DALPHA_MASK
      ;;
    pbr-fog-blend.frag)
      source=pbr.frag
      set -- "$@" -DFOG -DALPHA_BLEND
      ;;
    pbr-lit-fog.frag)
      source=pbr.frag
      set -- "$@" -DLIGHTS -DFOG
      ;;
    pbr-lit-fog-mask.frag)
      source=pbr.frag
      set -- "$@" -DLIGHTS -DFOG -DALPHA_MASK
      ;;
    pbr-lit-fog-blend.frag)
      source=pbr.frag
      set -- "$@" -DLIGHTS -DFOG -DALPHA_BLEND
      ;;
    pbr-ao.frag)
      source=pbr.frag
      set -- "$@" -DAO
      ;;
    pbr-ao-mask.frag)
      source=pbr.frag
      set -- "$@" -DAO -DALPHA_MASK
      ;;
    pbr-lit-ao.frag)
      source=pbr.frag
      set -- "$@" -DLIGHTS -DAO
      ;;
    pbr-lit-ao-mask.frag)
      source=pbr.frag
      set -- "$@" -DLIGHTS -DAO -DALPHA_MASK
      ;;
    pbr-fog-ao.frag)
      source=pbr.frag
      set -- "$@" -DFOG -DAO
      ;;
    pbr-fog-ao-mask.frag)
      source=pbr.frag
      set -- "$@" -DFOG -DAO -DALPHA_MASK
      ;;
    pbr-lit-fog-ao.frag)
      source=pbr.frag
      set -- "$@" -DLIGHTS -DFOG -DAO
      ;;
    pbr-lit-fog-ao-mask.frag)
      source=pbr.frag
      set -- "$@" -DLIGHTS -DFOG -DAO -DALPHA_MASK
      ;;
    billboard-fog.frag)
      source=billboard.frag
      set -- "$@" -DFOG
      ;;
    billboard-fog-blend.frag)
      source=billboard.frag
      set -- "$@" -DFOG -DBLEND
      ;;
  esac
  "$glslang_bin" --target-env vulkan1.0 -V "$@" "$source" -o "$artifact.spv"
  # The wading-clip stages write a hardware clip distance; the Metal copy for the fragment stage ([[user(clip0)]]) is dropped, no fragment reads it.
  case "$artifact" in
    pbr*-clip.vert) cross_extra=--msl-no-clip-distance-user-varying ;;
    *) cross_extra= ;;
  esac
  # shellcheck disable=SC2086
  "$cross_bin" "$artifact.spv" --msl --msl-version 20000 --msl-decoration-binding $cross_extra --output "$artifact.msl"
  case "$artifact" in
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
    pbr.vert | pbr-clip.vert | pbr-shadow.vert | pbr-shadow-clip.vert)
      # The instance storage buffer sits behind the one uniform block.
      sed -i -E 's/(const device Instances\& [[:alnum:]_]+) \[\[buffer\(0\)\]\]/\1 [[buffer(1)]]/' "$artifact.msl"
      grep -q 'Instances& [[:alnum:]_]* \[\[buffer(1)\]\]' "$artifact.msl"
      ;;
    pbr-skin.vert | pbr-skin-clip.vert | pbr-skin-shadow.vert | pbr-skin-shadow-clip.vert)
      # Two storage buffers (instances, palette) behind the one uniform block.
      sed -i -E 's/(const device Palette\& [[:alnum:]_]+) \[\[buffer\(1\)\]\]/\1 [[buffer(2)]]/; s/(const device Instances\& [[:alnum:]_]+) \[\[buffer\(0\)\]\]/\1 [[buffer(1)]]/' "$artifact.msl"
      grep -q 'Instances& [[:alnum:]_]* \[\[buffer(1)\]\].*Palette& [[:alnum:]_]* \[\[buffer(2)\]\]' "$artifact.msl"
      ;;
    pbr-vat.vert | pbr-vat-clip.vert | pbr-vat-shadow.vert | pbr-vat-shadow-clip.vert)
      # Two storage buffers (instances, atlas) behind the one uniform block, as for pbr-skin.vert.
      sed -i -E 's/(const device Atlas\& [[:alnum:]_]+) \[\[buffer\(1\)\]\]/\1 [[buffer(2)]]/; s/(const device Instances\& [[:alnum:]_]+) \[\[buffer\(0\)\]\]/\1 [[buffer(1)]]/' "$artifact.msl"
      grep -q 'Instances& [[:alnum:]_]* \[\[buffer(1)\]\].*Atlas& [[:alnum:]_]* \[\[buffer(2)\]\]' "$artifact.msl"
      ;;
  esac
  sed -i '${/^$/d;}' "$artifact.msl"
  python3 ../scripts/shader-source-hash.py "$source" "$artifact"
done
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
sha256sum quad.vert* quad-material.vert* sprite-instanced.vert* sprite-instanced-material.vert* sprite-particle.vert* sprite-particle-material.vert* sprite.frag* sprite-straight.frag* sprite-array.frag* sprite-straight-array.frag* sprite-sharp*.frag* sprite-straight-sharp*.frag* sprite-sharp.glsl glyph.frag* sprite-mask*.frag* glyph-mask.frag* mask.glsl classic-fog.glsl pbr-flash.glsl post.vert* post-down.frag* post-down-first.frag.* post-down-first-hdr.frag.* post-up.frag* post-composite.frag* post-composite-reinhard.frag* post-upscale.frag* post-shockwave.frag* post-scanline.frag* post-copy.frag* post-rotate.frag* post-edgewipe.frag* light-point.frag* light-point-occluded.frag* light-apply.frag* shape.frag* pbr.vert* pbr-skin.vert* pbr-vat.vert* pbr-clip.vert* pbr-skin-clip.vert* pbr-vat-clip.vert* pbr*-shadow*.vert.* pbr.frag* pbr-mask.frag* pbr-blend.frag* pbr-lit.frag* pbr-lit-mask.frag* pbr-lit-blend.frag* pbr-lit-slim*.frag* shadow.frag* shadow-mask.frag* billboard.vert* billboard.frag* billboard-blend.frag* pbr-fog.frag* pbr-fog-mask.frag* pbr-fog-blend.frag* pbr-lit-fog.frag* pbr-lit-fog-mask.frag* pbr-lit-fog-blend.frag* billboard-fog.frag* billboard-fog-blend.frag* fog-inject.comp* fog-integrate.comp* pbr-ao.frag* pbr-ao-mask.frag* pbr-lit-ao.frag* pbr-lit-ao-mask.frag* pbr-fog-ao.frag* pbr-fog-ao-mask.frag* pbr-lit-fog-ao.frag* pbr-lit-fog-ao-mask.frag* ao.frag* ao-blur.frag* ao-up.frag* ao-depth.frag* dof.frag* dof-low*.frag* dof-mid*.frag* dof-common.glsl material.glsl sprite-material*.frag* sprite-material.abi custom/*.frag* custom/*.abi effekseer/*.vert* effekseer/*.frag* effekseer/*.comp* > SHA256SUMS
