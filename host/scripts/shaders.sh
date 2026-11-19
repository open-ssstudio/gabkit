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
for source in quad.vert sprite.frag sprite-straight.frag glyph.frag; do
  "$work/glslang/StandAlone/glslang" --target-env vulkan1.0 -V "$source" -o "$source.spv"
  "$work/cross/spirv-cross" "$source.spv" --msl --msl-version 20000 --msl-decoration-binding --output "$source.msl"
  sed -i '${/^$/d;}' "$source.msl"
  python3 ../scripts/shader-source-hash.py "$source"
done
sha256sum quad.vert* sprite.frag* sprite-straight.frag* glyph.frag* > SHA256SUMS
