#!/bin/sh
set -eu
glslang=$1
cross=$2
cd "$(dirname "$0")/.."
work=$PWD/artifacts/shader-build
mkdir -p "$work"
cmake -S "$glslang" -B "$work/glslang" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DENABLE_OPT=OFF -DENABLE_HLSL=OFF -DGLSLANG_TESTS=OFF -DGLSLANG_ENABLE_INSTALL=OFF
cmake --build "$work/glslang" --target glslang-standalone -j 4
cmake -S "$cross" -B "$work/cross" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DSPIRV_CROSS_ENABLE_TESTS=OFF
cmake --build "$work/cross" --target spirv-cross -j 4
cd shaders
# Sprite materials: every fragment shader that includes material.glsl is built in four variants, named
# NAME.frag (premultiplied pipeline), NAME-array.frag, NAME-straight.frag and NAME-straight-array.frag; the array
# variants use atlas array pages (-DSPRITE_ARRAY), the straight ones the straight-alpha pipeline (-DMATERIAL_STRAIGHT).
# Every shaders/custom/NAME.frag is a custom material (drop a file there and rerun). A game's own material shader goes through the same loop (docs/host.md, "Sprite materials").
material_variants() {
  for artifact in "$1.frag" "$1-array.frag" "$1-straight.frag" "$1-straight-array.frag"; do echo "$artifact"; done
}
for artifact in quad.vert sprite-instanced.vert sprite-particle.vert sprite.frag sprite-straight.frag sprite-array.frag sprite-straight-array.frag glyph.frag $(material_variants sprite-material) $(for f in custom/*.frag; do material_variants "${f%.frag}"; done); do
  source=$artifact
  set -- "-I$PWD"
  includes=
  case "$artifact" in
    *-array.frag)
      source=${artifact%-array.frag}.frag
      set -- "$@" -DSPRITE_ARRAY
      ;;
  esac
  case "$source" in
    *-straight.frag)
      case "$source" in
        sprite-straight.frag) ;;
        *)
          source=${source%-straight.frag}.frag
          set -- "$@" -DMATERIAL_STRAIGHT
          ;;
      esac
      ;;
  esac
  if grep -q '#include "material.glsl"' "$source"; then includes=material.glsl; fi
  "$work/glslang/StandAlone/glslang" --target-env vulkan1.0 -V "$@" "$source" -o "$artifact.spv"
  "$work/cross/spirv-cross" "$artifact.spv" --msl --msl-version 20000 --msl-decoration-binding --output "$artifact.msl"
  if [ "$artifact" = quad.vert ]; then
    # SPIR-V has separate descriptor sets. SDL Metal puts storage after uniforms.
    sed -i -E 's/(const device PaintTable\& [[:alnum:]_]+) \[\[buffer\(0\)\]\]/\1 [[buffer(1)]]/' "$source.msl"
    grep -q 'PaintTable.*\[\[buffer(1)\]\]' "$source.msl"
  fi
  if [ "$artifact" = sprite-instanced.vert ] || [ "$artifact" = sprite-particle.vert ]; then
    # Same shift for the two storage buffers (regions, instances) behind the uniform block.
    sed -i -E 's/(const device [[:alnum:]_]+\& [[:alnum:]_]+) \[\[buffer\(1\)\]\]/\1 [[buffer(2)]]/; s/(const device [[:alnum:]_]+\& [[:alnum:]_]+) \[\[buffer\(0\)\]\]/\1 [[buffer(1)]]/' "$source.msl"
    grep -q 'Regions& [[:alnum:]_]* \[\[buffer(1)\]\].*Instances& [[:alnum:]_]* \[\[buffer(2)\]\]' "$source.msl"
  fi
  sed -i '${/^$/d;}' "$artifact.msl"
  python3 ../scripts/shader-source-hash.py "$source" "$artifact" $includes
done
mkdir -p "$work/efk-metal"
for source in effekseer/*.vert effekseer/*.frag effekseer/*.comp; do
  # Effekseer's sources are already in SDL's SPIR-V layout (scripts/efk-shaders.py). SDL Metal wants storage
  # buffers behind the uniforms, so MSL comes from a variant that differs only in those bindings.
  "$work/glslang/StandAlone/glslang" --target-env vulkan1.0 -V "$source" -o "$source.spv"
  variant=$work/efk-metal/${source#effekseer/}
  python3 -I ../scripts/efk-shaders.py metal "$source" "$variant"
  "$work/glslang/StandAlone/glslang" --target-env vulkan1.0 -V "$variant" -o "$variant.spv"
  "$work/cross/spirv-cross" "$variant.spv" --msl --msl-version 20000 --msl-decoration-binding --output "$source.msl"
  sed -i '${/^$/d;}' "$source.msl"
  python3 ../scripts/shader-source-hash.py "$source" "$source"
done
sha256sum quad.vert* sprite-instanced.vert* sprite-particle.vert* sprite.frag* sprite-straight.frag* sprite-array.frag* sprite-straight-array.frag* glyph.frag* material.glsl sprite-material*.frag* custom/*.frag* effekseer/*.vert* effekseer/*.frag* effekseer/*.comp* > SHA256SUMS
