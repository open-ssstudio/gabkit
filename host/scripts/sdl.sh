#!/bin/sh
set -eu
source=$1
work=$2
archive=$3
patch_file=$4
shift 4
mkdir -p "$work/source"
work=$(cd "$work" && pwd)
# Apply the compatibility patch in scratch, leaving the pinned package cache intact.
cp -a "$source/." "$work/source/"
patch --batch -d "$work/source" -p1 < "$patch_file"
if [ "$#" -eq 0 ]; then
  set -- -DSDL_WAYLAND=ON -DSDL_WAYLAND_LIBDECOR=OFF -DSDL_X11_XCURSOR=OFF -DSDL_X11_XINPUT=OFF \
    -DSDL_X11_XFIXES=OFF -DSDL_X11_XRANDR=OFF -DSDL_X11_XSCRNSAVER=OFF \
    -DSDL_X11_XSYNC=OFF -DSDL_X11_XTEST=OFF
fi
cmake -S "$work/source" -B "$work/build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DSDL_SHARED=OFF -DSDL_STATIC=ON -DSDL_STATIC_PIC=ON \
  -DSDL_TEST_LIBRARY=OFF -DSDL_TESTS=OFF -DSDL_EXAMPLES=OFF \
  -DSDL_OPENGL=OFF -DSDL_OPENGLES=OFF -DSDL_RENDER=OFF -DSDL_CAMERA=OFF \
  "$@"
cmake --build "$work/build" --target SDL3-static -j 4
cp "$work/build/libSDL3.a" "$archive"
