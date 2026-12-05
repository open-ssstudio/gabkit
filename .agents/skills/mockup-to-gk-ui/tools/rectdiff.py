#!/usr/bin/env python3
"""Compares the rectangles of a board (board.mjs rects.json) with those of a GabKit render (ui-shot --rects). The pass/fail
check of the mockup-to-gk-ui loop: a pixel diff is noisy because text renders differently, rectangles are not.

    python3 rectdiff.py BOARD_RECTS.json SHOT_RECTS.json [--tol 2] [--only Prefix/] [--ignore Prefix/ ...]
                        [--sheet OUT.png --board-png board.png --shot-png shot.png]

Both files hold {"size": [w, h], "nodes": {"Path": [x, y, w, h]}} in pixels of the same canvas. Prints every shared path
whose largest edge error is above --tol, worst first, then the paths only one side has. Exit 0 if none of them, else 1.
--sheet writes the board and the shot side by side (needs Pillow), with the nodes that are off outlined in red on both.
"""
import argparse
import json
import sys


def load(path):
    data = json.loads(open(path).read())
    return data['size'], data['nodes']


def sheet(a, rows, only_board, board, shot):
    from PIL import Image, ImageDraw
    left, right = Image.open(a.board_png).convert('RGB'), Image.open(a.shot_png).convert('RGB')
    out = Image.new('RGB', (left.width + right.width + 8, max(left.height, right.height)), (40, 40, 40))
    out.paste(left, (0, 0))
    out.paste(right, (left.width + 8, 0))
    d = ImageDraw.Draw(out)
    for _, path, b, s in rows:
        d.rectangle((b[0], b[1], b[0] + b[2], b[1] + b[3]), outline=(255, 60, 60))
        d.rectangle((left.width + 8 + s[0], s[1], left.width + 8 + s[0] + s[2], s[1] + s[3]), outline=(255, 60, 60))
    for path in only_board:
        b = board[path]
        d.rectangle((b[0], b[1], b[0] + b[2], b[1] + b[3]), outline=(255, 200, 0))
    out.save(a.sheet)


def main():
    p = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    p.add_argument('board')
    p.add_argument('shot')
    p.add_argument('--tol', type=float, default=2.0, help='pixels of error allowed on x, y, right edge and bottom edge')
    p.add_argument('--only', action='append', default=[], help='compare only paths that start with this (repeatable)')
    p.add_argument('--ignore', action='append', default=[], help='skip paths that start with this (repeatable)')
    p.add_argument('--sheet', help='write the board and the shot side by side to this PNG')
    p.add_argument('--board-png')
    p.add_argument('--shot-png')
    a = p.parse_args()
    if a.sheet and not (a.board_png and a.shot_png):
        p.error('--sheet needs --board-png and --shot-png')
    (bs, board), (ss, shot) = load(a.board), load(a.shot)
    if [round(v) for v in bs] != [round(v) for v in ss]:
        print(f'warning: board is {bs[0]:g}x{bs[1]:g}, shot is {ss[0]:g}x{ss[1]:g}; rects are compared as they are', file=sys.stderr)
    keep = lambda path: (not a.only or any(path.startswith(o) for o in a.only)) and not any(path.startswith(i) for i in a.ignore)
    rows, shared = [], 0
    for path, b in board.items():
        if not keep(path) or path not in shot:
            continue
        shared += 1
        s = shot[path]
        # Edges, not width and height: a node that is 3 px too wide and 3 px left is only 3 px off at its right edge.
        err = [abs(b[0] - s[0]), abs(b[1] - s[1]), abs(b[0] + b[2] - s[0] - s[2]), abs(b[1] + b[3] - s[1] - s[3])]
        if max(err) > a.tol:
            rows.append((max(err), path, b, s))
    rows.sort(key=lambda r: -r[0])
    for worst, path, b, s in rows:
        print(f'{worst:7.1f}  {path}\n         board {b[0]:.1f},{b[1]:.1f} {b[2]:.1f}x{b[3]:.1f}   shot {s[0]:.1f},{s[1]:.1f} {s[2]:.1f}x{s[3]:.1f}')
    only_board = [k for k in board if keep(k) and k not in shot]
    only_shot = [k for k in shot if keep(k) and k not in board]
    if only_board:
        print('\nonly on the board (name missing or hidden in the screen):', ', '.join(only_board))
    if only_shot:
        print(f'\nonly in the screen ({len(only_shot)}, no data-gk on the board): ' + ', '.join(only_shot[:12]) + (' ...' if len(only_shot) > 12 else ''))
    if a.sheet:
        sheet(a, rows, only_board, board, shot)
    print(f'\n{shared} compared, {len(rows)} off by more than {a.tol:g} px, {len(only_board)} missing from the screen')
    return 1 if rows or only_board else 0


if __name__ == '__main__':
    sys.exit(main())
