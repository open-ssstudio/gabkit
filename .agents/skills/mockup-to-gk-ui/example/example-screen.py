#!/usr/bin/env python3
"""A small worked screen written with gkzon.py, matching example/board.html (640x360). Neutral names and colours: a game's own
generator does the same with its own parts.

    python3 example-screen.py OUT_DIR    # writes OUT_DIR/Sample.ui.zon, OUT_DIR/tex/*.png, OUT_DIR/fonts.zon

The board's `data-gk` names are the node paths here (`Panel/Head/Title` is the Title in Head in Panel under the screen root).
"""
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent / 'tools'))
from gkzon import *

OUT = pathlib.Path(sys.argv[1])
styles = set()
BORDER = {}


def T(name, s, size, color='#e6edf3', **k):
    """A one-line label as wide and high as its text."""
    styles.add(size)
    return text(name, None, None, '.fit', '.fit', s, f's{size}', color, **k)


def frame(name, line, fill, b, r):
    """One frame texture per look. `fill` is '#RRGGBB', ('#RRGGBB', opacity) or None. The nine-slice border is the CSS border plus the radius."""
    fill = (0, 0, 0, 0) if fill is None else rgba(*fill) if isinstance(fill, tuple) else rgba(fill)
    frame_texture(OUT, name, 8 + 2 * (b + r), b, rgba(line), fill, r)
    BORDER[name] = b + r


def box(name, tex, w, h, kids='', kind='column', gap=0, px=0, py=0, **k):
    return stack(kind, name, k.pop('x', None), k.pop('y', None), w, h, kids, gap, props=nine_props(tex, BORDER[tex]) + pad(px, py) + k.pop('props', ''), **k)


def panel():
    head = row('Head', None, None, '.fill', '.fit', T('Title', 'Status', 20) + T('Value', 'Lv 7', 16, '#e3b341'), main='space_between', cross='center')
    fill = node('Fill', 0, 0, '.{ .percent = 60 }', '.fill', ', .sprite = .{ .tex = "tex/white.png", .tint = "#3fa968" }')
    meter = node('Meter', None, None, '.fill', 14, nine_props('track', BORDER['track']) + pad(1, 1), fill)
    slots = row('Slots', None, None, '.fill', '.fit', ''.join(node(f'S{i}', None, None, 44, 44, nine_props('slot', BORDER['slot'])) for i in range(1, 5)), gap=8)
    # A CSS border of 1 px and padding of 6 x 14 is a .padding of 7 x 15.
    buttons = row('Buttons', None, None, '.fill', '.fit', ''.join(box(n, 'btn', '.fit', '.fit', T('Label', label, 16), kind='row', px=15, py=7) for n, label in (('Ok', 'OK'), ('Cancel', 'Cancel'))), gap=8)
    return box('Panel', 'panel', 300, '.fit', head + meter + slots + buttons, gap=10, px=14, py=12, x=20, y=20, cross='stretch')


def progress():
    fill = node('Fill', 0, 0, '.{ .percent = 35 }', '.fill', ', .sprite = .{ .tex = "tex/white.png", .tint = "#4f9ee0" }')
    return node('Progress', 20, -16, '.{ .parent = -40 }', 22, nine_props('bar', BORDER['bar']) + pad(2, 2) + anchored('bottom_start'), fill)


frame('panel', '#4f7aa8', ('#16202c', .9), 2, 4)
frame('track', '#05080c', '#1a2430', 1, 0)
frame('slot', '#4f7aa8', '#111a24', 2, 3)
frame('btn', '#6b8cae', None, 1, 3)
frame('bar', '#2d4a5e', '#0b1620', 2, 0)
solid_texture(OUT, 'white')
write(OUT, 'Sample', screen('Sample', 640, 360, panel() + progress()))
(OUT / 'fonts.zon').write_text('.{\n.families = .{\n' + ''.join(f'.{{ .name = "s{n}", .size = {n}, .file = "NotoSans.ttf.zst" }},\n' for n in sorted(styles)) + '},\n}\n')
print(f'wrote {OUT}/Sample.ui.zon, {len(TEXTURES)} textures, {len(styles)} text styles')
