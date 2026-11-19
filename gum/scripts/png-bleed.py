#!/usr/bin/env python3 -I
"""Copies PNGs applying Gum's load-time edge bleed (RenderingLibrary/Content/RgbaPixels.cs BleedTransparentEdges).

usage: png-bleed.py <src dir> <dst dir>      (every *.png below src, same relative paths)

Gum gives fully transparent texels (alpha 0) the mean RGB of their non-transparent 8-neighbours, so Linear filtering
does not darken edges. gumcli does it when it loads a texture; the raylib backend does not, so the proof script
renders from bled copies. Needs Pillow.
"""
import os
import sys

from PIL import Image


def bleed(im):
    w, h = im.size
    src = im.tobytes()
    out = bytearray(src)
    for y in range(h):
        for x in range(w):
            i = (y * w + x) * 4
            if src[i + 3] != 0:
                continue
            r = g = b = n = 0
            for ny in (y - 1, y, y + 1):
                if ny < 0 or ny >= h:
                    continue
                for nx in (x - 1, x, x + 1):
                    if (nx == x and ny == y) or nx < 0 or nx >= w:
                        continue
                    j = (ny * w + nx) * 4
                    if src[j + 3] != 0:
                        r += src[j]
                        g += src[j + 1]
                        b += src[j + 2]
                        n += 1
            if n:
                out[i], out[i + 1], out[i + 2] = r // n, g // n, b // n
    return Image.frombytes("RGBA", (w, h), bytes(out))


def main(src, dst):
    for root, _, files in os.walk(src):
        for f in files:
            if not f.endswith(".png"):
                continue
            p = os.path.join(root, f)
            t = os.path.join(dst, os.path.relpath(p, src))
            if os.path.exists(t) and os.path.getmtime(t) >= os.path.getmtime(p):
                continue
            os.makedirs(os.path.dirname(t), exist_ok=True)
            bleed(Image.open(p).convert("RGBA")).save(t)


if len(sys.argv) != 3:
    sys.exit(__doc__)
main(*sys.argv[1:])
