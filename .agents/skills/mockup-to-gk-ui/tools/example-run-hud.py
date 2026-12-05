#!/usr/bin/env python3
"""Worked example: the run HUD of resss04's Main board (1920x1080) as a GabKit screen, written with gkzon.py.

    python3 example-run-hud.py OUT_DIR       # writes OUT_DIR/Hud.ui.zon, OUT_DIR/tex/*.png, OUT_DIR/fonts.zon

The board's data-gk names are the node paths below (`Player/Head/Portrait` is the Portrait under Head under Player). SVG icons
and the concept art are not converted: icon slots keep their size and stay empty.
"""
import math
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent / 'tools'))
from gkzon import *

OUT = pathlib.Path(sys.argv[1])
styles = set()
GOLD, TEXT, QUIET = '#e8b04a', '#efe4c8', '#c9bfa6'
LOOKS = dict(blue='#5f8fd0', red='#b5533a', gold='#c79a3e', grey='#6a6a72')  # border colours of the board's weapon slots


def T(name, s, size, color=TEXT, h='.fit', **k):
    """A one-line label as wide as its text and as high as its line (or `h`), in the style for this pixel size."""
    styles.add(size)
    return text(name, None, None, '.fit', h, s, f's{size}', color, **k)


def frames():
    """One texture per look. The CSS border is the texture's line, the radius is baked in; the nine-slice border is border + radius."""
    panel_fill = rgba('#090b11', .86)
    for name, line, fill, b, r in [
        ('panel', '#6b5326', panel_fill, 2, 4), ('panel_blue', '#3d4f6e', panel_fill, 2, 4), ('mini', '#6b5326', rgba('#06080e', .9), 2, 4),
        ('portrait', '#8a6a2e', rgba('#17130c'), 2, 3), ('pslot', '#4a4030', rgba('#12141c'), 1, 3),
        ('slot_blue', '#5f8fd0', rgba('#12141c'), 2, 3), ('slot_red', '#b5533a', rgba('#12141c'), 2, 3), ('slot_gold', '#c79a3e', rgba('#12141c'), 2, 3),
        ('slot_grey', '#6a6a72', rgba('#12141c'), 2, 3),
        ('abil_gold', '#e2aa3c', rgba('#090b11', .9), 2, 4), ('abil_dim', '#6b5326', rgba('#090b11', .9), 2, 4), ('abil_blue', '#5f8fd0', rgba('#090b11', .9), 2, 4),
        ('track_hp', '#0a0b10', rgba('#24110f'), 1, 0), ('track_light', '#0a0b10', rgba('#221a0c'), 1, 0), ('track_boss', '#0a0b10', rgba('#1b0d0c'), 1, 0),
        ('track_xp', '#2d4a5e', rgba('#08121a'), 2, 3), ('chip_key', '#8a7a5a', (0, 0, 0, 0), 1, 3), ('chip_hint', '#6a604a', (0, 0, 0, 0), 1, 3),
        ('chip_pad', '#4a5a7a', (0, 0, 0, 0), 1, 9),
    ]:
        size = 8 + 2 * (b + r)
        frame_texture(OUT, name, size, b, rgba(line) if isinstance(line, str) else line, fill, r)
        BORDER[name] = b + r
    solid_texture(OUT, 'white')


BORDER = {}


def box(name, tex, w, h, kids='', kind='column', gap=0, main='start', cross='start', px=0, py=0, props='', x=None, y=None):
    """A framed container: the frame texture, the padding (CSS border + padding), and a row or column of children."""
    return stack(kind, name, x, y, w, h, kids, gap, main, cross, nine_props(tex, BORDER[tex]) + pad(px, py) + props)


def fill_bar(name, track, w, h, percent, color):
    """A track with a bar over it: the bar is a share of the track's inside, like `width: 62%` on the board. `track` is a
    frame texture, or a '#RRGGBB' for a plain track."""
    fill = node('Fill', 0, 0, f'.{{ .percent = {percent} }}', '.fill', f', .sprite = .{{ .tex = "tex/white.png", .tint = "{color}" }}')
    if track.startswith('#'):
        return node(name, None, None, w, h, f', .sprite = .{{ .tex = "tex/white.png", .tint = "{track}" }}', fill)
    return node(name, None, None, w, h, nine_props(track, BORDER[track]) + pad(1, 1), fill)


def solid(name, x, y, w, h, color, props=''):
    return node(name, x, y, w, h, f', .sprite = .{{ .tex = "tex/white.png", .tint = "{color}" }}{props}')


def slot_label(name, s, size, color, props):
    """A centred label that does not take part in a stack's flow (the caller anchors it)."""
    styles.add(size)
    return node(name, None, None, '.fit', '.fit', f', .text = .{{ .style = "s{size}", .str = "{s}", .halign = .center, .valign = .center, .wrap = .none, .tint = "{color}" }}{props}')


def player():
    portrait = node('Portrait', None, None, 80, 80, nine_props('portrait', BORDER['portrait']))
    top = row('Top', None, None, '.fill', '.fit', T('Name', 'Wick, the Lampbearer', 22) + T('Level', 'Lv 23', 20, GOLD), main='space_between', cross='end')
    hp = column('Hp', None, None, '.fill', '.fit', row('Labels', None, None, '.fill', '.fit', T('HP', 'HP', 15, QUIET) + T('Value', '186 / 240', 15, QUIET), main='space_between')
                + fill_bar('Bar', 'track_hp', '.fill', 18, 77, '#c8452c'), gap=4, cross='stretch')
    light = column('Light', None, None, '.fill', '.fit', row('Labels', None, None, '.fill', '.fit', T('Name', 'LIGHT · radius 5.2 m', 15, QUIET) + T('Value', '78%', 15, '#ffcf6a'), main='space_between')
                   + fill_bar('Bar', 'track_light', '.fill', 14, 78, '#e2aa3c'), gap=4, cross='stretch')
    info = column('Info', None, None, '.fill', '.fit', top + hp + light, gap=8, cross='stretch')
    head = row('Head', None, None, '.fill', '.fit', portrait + info, gap=14, cross='center')
    weapons = ''
    for i, (look, lvl) in enumerate([('blue', '5'), ('red', '6'), ('gold', '3'), ('grey', '4'), ('grey', '2'), ('blue', '1')]):
        badge = stack('row', 'Level', 2, 2, 20, 18, slot_label('Text', lvl, 13, '#0a0b10', ''), main='center', cross='center',
                      props=f', .sprite = .{{ .tex = "tex/white.png", .tint = "{LOOKS[look]}" }}' + anchored('bottom_end'))
        weapons += node(f'W{i + 1}', None, None, 66, 66, nine_props('slot_' + look, BORDER['slot_' + look]), badge)
    passives = ''
    for i, lvl in enumerate('452312'):
        passives += node(f'P{i + 1}', None, None, 46, 46, nine_props('pslot', BORDER['pslot']), slot_label('Level', lvl, 12, GOLD, anchored('bottom_end', ', .offset = .{ -1, 0 }')))
    return box('Player', 'panel', 476, '.fit', head + row('Weapons', None, None, '.fill', '.fit', weapons, gap=8) + row('Passives', None, None, '.fill', '.fit', passives, gap=8),
               gap=12, cross='stretch', px=18, py=16, x=28, y=24)


def clock():
    # The time is 52 px high: the board's line-height, not the font's line.
    boss = column('Boss', None, None, 360, '.fit', row('Row', None, None, '.fill', '.fit', T('Name', 'Bone Warden', 15, '#f1c7c7') + T('In', 'in 2:13', 15, QUIET), main='space_between')
                  + fill_bar('Bar', 'track_boss', '.fill', 10, 56, '#a8402c'), gap=4, cross='stretch')
    return box('Clock', 'panel', 400, '.fit', T('Time', '12:47', 52, '#ffcf6a', h=52) + T('Wave', 'Wave 9 · Drowned Fen', 18, QUIET) + boss, gap=6, cross='center', px=20, py=12, x=760, y=20,
               props=', .min = .{ .h = 150 }')  # CSS padding is 10 top and 14 bottom (plus the 2 px border); .padding is the same on both


def minimap():
    kids = solid('Ground', 0, 0, '.fill', '.fill', '#0b1020') + solid('Water', 196, 120, 110, 80, '#10233a')
    s = 7.0
    for i in range(140):
        # The board's own generator (a JS linear congruence in doubles), so the dots are the same ones.
        vals = []
        for _ in range(2):
            s = (s * 1103515245.0 + 12345.0) % 2147483648.0
            vals.append(s / 2147483648.0)
        a, d = vals[0] * math.pi * 2, 26 + vals[1] * 110
        x, y = math.floor(146 + math.cos(a) * d * 1.25 + .5), math.floor(94 + math.sin(a) * d * .72 + .5)
        if 2 < x < 292 and 2 < y < 182:
            kids += solid(f'Dot{i}', x, y, 3, 3, '#b5433a')
    kids += solid('Brazier1', 70, 84, 6, 6, '#ff7a2a') + solid('Brazier2', 216, 96, 6, 6, '#ff7a2a') + solid('Hero', 141, 89, 10, 10, '#ffd27a') + solid('Boss', 256, 10, 12, 12, '#f1c7c7', ', .rotation = 45')
    return node('Minimap', None, None, '.fill', 194, nine_props('mini', BORDER['mini']) + pad(2, 2) + ', .clip = true', kids)


def side():
    group = lambda n, icon, s, color=TEXT: row(n, None, None, '.fit', '.fit', node(icon, None, None, 20, 20) + T('Count', s, 20, color), gap=8, cross='center')
    cur = box('Currency', 'panel', '.fill', '.fit', group('Kills', 'Skull', '4,318') + group('Gold', 'Coin', '1,204', '#ffcf6a'), kind='row', main='space_between', cross='center', px=16, py=12)
    weather = box('Weather', 'panel_blue', '.fill', '.fit', row('Head', None, None, '.fill', '.fit', node('Cloud', None, None, 18, 18) + T('Title', 'Heavy rain · torches −20%', 16, '#cfe0ff'), gap=8, cross='center')
                  + row('Line', None, None, '.fill', '.fit', T('Name', 'Lightning strike', 15, QUIET) + T('Timer', '0:04', 15, '#e6efff'), main='space_between')
                  + fill_bar('Bar', '#0e1526', '.fill', 6, 86, '#9fc0ff'), gap=6, cross='stretch', px=16, py=12)
    return stack('column', 'Side', -28, 24, 300, '.fit', cur + minimap() + weather, gap=10, cross='stretch', props=anchored('top_end'))


def abilities():
    out = ''
    for i, (look, cd, cdtext, key, pad_, name) in enumerate([('gold', 0, '', 'Q', 'LB', 'Flare'), ('dim', 58, '7s', 'E', 'RB', 'Lantern Burst'), ('blue', 0, '', 'Space', 'A', 'Dash ×2')]):
        slot = node('Slot', None, None, 82, 82, nine_props('abil_' + look, BORDER['abil_' + look]) + pad(2, 2) + ', .clip = true',
                    (node('Cooldown', 0, 0, '.fill', f'.{{ .percent = {cd} }}', ', .sprite = .{ .tex = "tex/white.png", .tint = "#020308" }, .alpha = 184') if cd else '')
                    + (slot_label('Text', cdtext, 24, TEXT, anchored('center')) if cdtext else ''))
        keys = row('Keys', None, None, '.fit', '.fit',
                   box('Key', 'chip_key', '.fit', '.fit', T('Text', key, 14), kind='row', px=7, py=2) + box('Pad', 'chip_pad', '.fit', '.fit', T('Text', pad_, 14, '#cfe0ff'), kind='row', px=7, py=2)
                   + T('Name', name, 14, QUIET), gap=6, cross='center')
        out += column(f'A{i + 1}', None, None, '.fit', '.fit', slot + keys, gap=6, cross='center')
    return stack('row', 'Abilities', 0, -62, '.fill', '.fit', out, gap=14, main='center', props=anchored('bottom', ''))


def xp():
    fill = node('Fill', 0, 0, '.{ .percent = 64 }', '.fill', ', .sprite = .{ .tex = "tex/white.png", .tint = "#5fa9e0" }')
    label = T('Label', 'Lv 23 · 64%', 16, TEXT, outline=2, props=anchored('center'))
    return node('Xp', 28, -22, '.{ .parent = -56 }', 26, nine_props('track_xp', BORDER['track_xp']) + pad(2, 2) + anchored('bottom_start'), fill + label)


def hints():
    # An inline chip on the board does not add to its line's height: no vertical padding.
    one = lambda n, k, s: row(n, None, None, '.fit', '.fit', box('Key', 'chip_hint', '.fit', '.fit', T('Text', k, 15), kind='row', px=7, py=0) + T('Name', s, 15, '#a79e8a'), gap=4, cross='center')
    return stack('row', 'Hints', 28, -62, '.fit', '.fit', one('Esc', 'Esc', 'Pause') + one('Tab', 'Tab', 'Build'), gap=16, props=anchored('bottom_start'))


frames()
write(OUT, 'Hud', screen('Hud', 1920, 1080, player() + clock() + side() + abilities() + xp() + hints()))
(OUT / 'fonts.zon').write_text('.{\n.families = .{\n' + ''.join(f'.{{ .name = "s{n}", .size = {n}, .file = "NotoSans.ttf.zst" }},\n' for n in sorted(styles)) + '},\n}\n')
print(f'wrote {OUT}/Hud.ui.zon, {len(TEXTURES)} textures, {len(styles)} text styles')
