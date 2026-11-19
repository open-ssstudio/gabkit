#!/usr/bin/env python3 -I
"""Writes a copy of a TrueType font whose family (name IDs 1, 4, 6, 16, 17) is renamed.

usage: ttf-rename.py <in.ttf> <out.ttf> <family>

gumcli (KernSmith) finds a font by the family name in the font's `name` table, while snkrx registers its TTFs under
a chosen name at runtime (`KernSmithFontCreator.RegisterFont`). snkrx's Fredoka-SemiBold.ttf still says
"Fredoka Light", so gumcli can only find it after this rename. Glyph data is untouched.
"""
import struct
import sys


def main(src, dst, family, style=None):
    b = bytearray(open(src, "rb").read())
    n = struct.unpack(">H", b[4:6])[0]
    dir_off = None
    for i in range(n):
        o = 12 + 16 * i
        if b[o:o + 4] == b"name":
            dir_off = o
    if dir_off is None:
        sys.exit("no name table")
    _, _, off, ln = struct.unpack(">4sIII", b[dir_off:dir_off + 16])
    fmt, cnt, so = struct.unpack(">HHH", b[off:off + 6])
    recs = []
    for j in range(cnt):
        p, e, l, nid, L, O = struct.unpack(">6H", b[off + 6 + 12 * j:off + 18 + 12 * j])
        recs.append((p, e, l, nid, bytes(b[off + so + O:off + so + O + L])))
    ps_name = family.replace(" ", "-")
    out = []
    for p, e, l, nid, s in recs:
        if nid in (16, 17):  # typographic family/style would win over ID 1
            continue
        if nid == 2 and style:
            s = style.encode("utf-16-be" if p in (0, 3) else "latin1")
        if nid in (1, 4, 6):
            text = ps_name if nid == 6 else family
            s = text.encode("utf-16-be" if p in (0, 3) else "latin1")
        out.append((p, e, l, nid, s))
    out.sort(key=lambda r: r[:4])
    strings = bytearray()
    entries = bytearray()
    for p, e, l, nid, s in out:
        entries += struct.pack(">6H", p, e, l, nid, len(s), len(strings))
        strings += s
    table = struct.pack(">HHH", 0, len(out), 6 + 12 * len(out)) + entries + strings
    csum = 0
    padded = bytes(table) + b"\0" * (-len(table) % 4)
    for k in range(0, len(padded), 4):
        csum = (csum + struct.unpack(">I", padded[k:k + 4])[0]) & 0xFFFFFFFF
    while len(b) % 4:
        b += b"\0"
    new_off = len(b)
    b += padded
    b[dir_off + 4:dir_off + 16] = struct.pack(">III", csum, new_off, len(table))
    open(dst, "wb").write(b)


if len(sys.argv) not in (4, 5):
    sys.exit(__doc__)
main(*sys.argv[1:])
