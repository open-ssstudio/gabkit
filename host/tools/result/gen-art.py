#!/usr/bin/env python3
"""Draws result-demo's placeholder art (original shapes, no third-party material): python3 -I gen-art.py [outdir].

The wave edge is one shallow S: lower on the left, higher on the right, y(x) = A cos(2 pi (x - 180) / 1440). The masks
and the ribbons share it, so a ribbon laid over a mask node lines up with that node's edge at any pose.
"""
import math
import sys
from PIL import Image, ImageDraw, ImageFilter

out = sys.argv[1] if len(sys.argv) > 1 else "."
SS = 2  # supersampling

W = 1080
PERIOD = 1440.0
AMP = 100.0
PHASE = 180.0
MASK_H = 2520
LOWER_ROW = 2300  # the lower mask's edge, solid above
UPPER_ROW = 220  # the upper mask's edge, solid below
RIB_W, RIB_H = 1440, 260
LOWER_RIB_ROW = 90  # the ribbon's edge row: stripes hang below
UPPER_RIB_ROW = 170  # stripes rise above


def wave(x):
    return AMP * math.cos(2 * math.pi * (x - PHASE) / PERIOD)


def save(img, name):
    img.save(f"{out}/{name}", optimize=True)


def ss_image(size, mode="RGBA", fill=(0, 0, 0, 0)):
    return Image.new(mode, (size[0] * SS, size[1] * SS), fill)


def down(img, size):
    return img.resize(size, Image.LANCZOS)


def mask_texture(name, row, solid_above):
    big = Image.new("L", (W * SS, MASK_H * SS), 0)
    d = ImageDraw.Draw(big)
    edge = [(x * SS, (row + wave(x)) * SS) for x in range(0, W + 1)]
    if solid_above:
        poly = [(0, 0), (W * SS, 0)] + list(reversed(edge))
    else:
        poly = [(0, MASK_H * SS), (W * SS, MASK_H * SS)] + list(reversed(edge))
    d.polygon(poly, fill=255)
    a = big.resize((W, MASK_H), Image.LANCZOS)
    img = Image.new("RGBA", (W, MASK_H), (255, 255, 255, 0))
    img.putalpha(a)
    save(img, name)


# Stripes, outward from the band: offset below the edge, thickness, phase shift (brush-stroke look), colour.
STRIPES = [
    (10, 10, 0, (0xF4, 0xC9, 0x6B, 255)),  # pale yellow
    (23, 13, 16, (0xE8, 0x89, 0x2B, 255)),  # orange
    (39, 8, 34, (0xC8, 0x55, 0x3D, 255)),  # red
    (51, 5, 52, (0x5B, 0xA8, 0x9A, 255)),  # teal
]


def ribbon(name, row, down_side):
    big = ss_image((RIB_W, RIB_H))
    d = ImageDraw.Draw(big)
    for i, (off, thick, phi, col) in enumerate(STRIPES):
        top, bot = [], []
        for u in range(0, RIB_W + 1):
            x = u - 180  # screen x of texture column u when the ribbon node sits at x = -180
            t = thick * (1 + 0.3 * math.cos(2 * math.pi * (u + 200 * i) / PERIOD))
            c = row + wave(x - phi)
            if down_side:
                top.append((u * SS, (c + off) * SS))
                bot.append((u * SS, (c + off + t) * SS))
            else:
                top.append((u * SS, (c - off - t) * SS))
                bot.append((u * SS, (c - off) * SS))
        d.polygon(top + list(reversed(bot)), fill=col)
    save(down(big, (RIB_W, RIB_H)), name)


def glint():
    w, h = 480, RIB_H
    img = Image.new("RGBA", (w, h))
    px = img.load()
    for x in range(w):
        a = math.exp(-(((x - w / 2) / 95.0) ** 2))
        for y in range(h):
            px[x, y] = (255, 233, 150, int(235 * a))
    save(img, "glint.png")


def white():
    save(Image.new("RGBA", (4, 4), (255, 255, 255, 255)), "white.png")


def watermark():
    # Three large emblems (rings, a toothed wheel, a lozenge), white: the node's alpha makes them a faint pattern.
    w, h = 1080, 560
    big = ss_image((w, h))
    d = ImageDraw.Draw(big)
    for cx in (200, 560, 920):
        cy = 250
        for r, wd in ((190, 14), (150, 6), (96, 22)):
            d.ellipse(((cx - r) * SS, (cy - r) * SS, (cx + r) * SS, (cy + r) * SS), outline=(255, 255, 255, 255), width=wd * SS)
        for k in range(16):
            a = math.tau * k / 16
            p = [
                (cx + math.cos(a - 0.07) * 190, cy + math.sin(a - 0.07) * 190),
                (cx + math.cos(a) * 236, cy + math.sin(a) * 236),
                (cx + math.cos(a + 0.07) * 190, cy + math.sin(a + 0.07) * 190),
            ]
            d.polygon([(x * SS, y * SS) for x, y in p], fill=(255, 255, 255, 255))
        d.polygon([((cx) * SS, (cy - 70) * SS), ((cx + 40) * SS, cy * SS), (cx * SS, (cy + 70) * SS), ((cx - 40) * SS, cy * SS)], fill=(255, 255, 255, 255))
    save(down(big, (w, h)), "watermark.png")


def badge():
    n = 256
    big = ss_image((n, n))
    d = ImageDraw.Draw(big)
    c = n / 2 * SS
    pts = []
    for i in range(48):  # a stamp: a toothed edge
        a = math.tau * i / 48
        r = (n * 0.49 if i % 2 == 0 else n * 0.45) * SS
        pts.append((c + r * math.cos(a), c + r * math.sin(a)))
    d.polygon(pts, fill=(0xA8, 0x32, 0x2E, 255))
    r = n * 0.40 * SS
    d.ellipse((c - r, c - r, c + r, c + r), fill=(0xC8, 0x55, 0x3D, 255))
    r = n * 0.36 * SS
    d.ellipse((c - r, c - r, c + r, c + r), outline=(0xF3, 0xEB, 0xDD, 255), width=4 * SS)
    save(down(big, (n, n)), "badge.png")


def slot():
    n = 64
    big = ss_image((n, n))
    d = ImageDraw.Draw(big)
    d.rounded_rectangle((0, 0, n * SS - 1, n * SS - 1), 14 * SS, fill=(0x7A, 0x86, 0xA3, 255))
    d.rounded_rectangle((3 * SS, 3 * SS, (n - 3) * SS - 1, (n - 3) * SS - 1), 12 * SS, fill=(0xEE, 0xF1, 0xF7, 255))
    d.rounded_rectangle((3 * SS, (n - 14) * SS, (n - 3) * SS - 1, (n - 3) * SS - 1), 12 * SS, fill=(0xB9, 0xCB, 0xE6, 255))
    save(down(big, (n, n)), "slot.png")


def shadow():
    w, h = 256, 64
    img = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    d.ellipse((12, 10, w - 12, h - 10), fill=(60, 40, 20, 150))
    save(img.filter(ImageFilter.GaussianBlur(7)), "shadow.png")


def dotline():
    w, h = 400, 4
    img = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    for x in range(0, w, 8):
        d.rectangle((x, 0, x + 3, h - 1), fill=(150, 135, 112, 255))
    save(img, "dotline.png")


def glyph():
    n = 96
    big = ss_image((n, n))
    d = ImageDraw.Draw(big)
    for i, hh in enumerate((26, 44, 34)):
        x0 = (22 + i * 20) * SS
        d.rounded_rectangle((x0, (70 - hh) * SS, x0 + 14 * SS, 70 * SS), 3 * SS, fill=(0x8A, 0x7B, 0x66, 255))
    save(down(big, (n, n)), "glyph.png")


def bg():
    # A hollow in a forest: sky, hills, a sandy clearing and a path.
    w, h = 540, 1080
    img = Image.new("RGBA", (w, h))
    px = img.load()
    for y in range(h):
        t = y / h
        for x in range(w):
            if t < 0.22:
                c = (int(150 + 60 * t), int(190 + 40 * t), int(220 - 20 * t))
            else:
                g = (t - 0.22) / 0.78
                c = (int(70 + 70 * g), int(120 + 40 * g), int(60 + 20 * g))
            px[x, y] = c + (255,)
    d = ImageDraw.Draw(img)
    d.ellipse((-60, 330, w + 60, 800), fill=(0xD9, 0xBE, 0x8A, 255))
    d.polygon([(200, 700), (340, 700), (420, 1080), (120, 1080)], fill=(0xC9, 0xAE, 0x7A, 255))
    for (tx, ty, r) in ((60, 300, 70), (180, 270, 60), (400, 290, 75), (500, 330, 55), (40, 880, 80), (480, 900, 90)):
        d.ellipse((tx - r, ty - r, tx + r, ty + r), fill=(0x2E, 0x6B, 0x3A, 255))
        d.ellipse((tx - r * 0.6, ty - r * 0.7, tx + r * 0.3, ty), fill=(0x3A, 0x80, 0x48, 255))
    for k in range(14):  # stones
        x = 150 + (k * 83) % 260
        y = 760 + (k * 47) % 200
        d.ellipse((x, y, x + 22, y + 12), fill=(0x9A, 0x90, 0x80, 255))
    save(img, "bg.png")


def cat(draw, ox, oy, s, fur, belly, armor, cape=None):
    """A standing cat in 0..1000 units scaled by s at (ox, oy); original shapes."""
    def P(pts):
        return [(ox + x * s, oy + y * s) for x, y in pts]

    if cape:
        draw.polygon(P([(300, 330), (700, 330), (840, 900), (160, 900)]), fill=cape)
    draw.polygon(P([(640, 700), (900, 640), (930, 700), (700, 800)]), fill=fur)  # tail
    draw.rounded_rectangle([ox + 330 * s, oy + 760 * s, ox + 450 * s, oy + 990 * s], 30 * s, fill=fur)  # legs
    draw.rounded_rectangle([ox + 550 * s, oy + 760 * s, ox + 670 * s, oy + 990 * s], 30 * s, fill=fur)
    draw.rounded_rectangle([ox + 300 * s, oy + 400 * s, ox + 700 * s, oy + 800 * s], 90 * s, fill=armor)  # torso
    draw.ellipse([ox + 390 * s, oy + 470 * s, ox + 610 * s, oy + 760 * s], fill=belly)
    draw.rounded_rectangle([ox + 300 * s, oy + 620 * s, ox + 700 * s, oy + 680 * s], 20 * s, fill=(0x8A, 0x5A, 0x2B, 255))
    draw.polygon(P([(270, 190), (330, 20), (470, 150)]), fill=fur)  # ears
    draw.polygon(P([(730, 190), (670, 20), (530, 150)]), fill=fur)
    draw.polygon(P([(310, 160), (338, 70), (410, 140)]), fill=(0xF2, 0xB8, 0xB0, 255))
    draw.polygon(P([(690, 160), (662, 70), (590, 140)]), fill=(0xF2, 0xB8, 0xB0, 255))
    draw.ellipse([ox + 250 * s, oy + 120 * s, ox + 750 * s, oy + 500 * s], fill=fur)  # head
    for ex in (390, 610):
        draw.ellipse([ox + (ex - 42) * s, oy + 260 * s, ox + (ex + 42) * s, oy + 350 * s], fill=(255, 255, 255, 255))
        draw.ellipse([ox + (ex - 20) * s, oy + 275 * s, ox + (ex + 20) * s, oy + 340 * s], fill=(0x22, 0x2A, 0x3A, 255))
    draw.polygon(P([(470, 390), (530, 390), (500, 430)]), fill=(0xE0, 0x8A, 0x8A, 255))
    for k in (-1, 1):
        for dy in (0, 30):
            draw.line(P([(500 + k * 60, 420 + dy), (500 + k * 250, 400 + dy * 1.4)]), fill=(255, 255, 255, 220), width=max(1, int(4 * s)))


def hero():
    w, h = 700, 1000
    big = ss_image((w, h))
    d = ImageDraw.Draw(big)
    s = SS * 1.0
    cat(d, -150 * s, 0, s, (0xE9, 0xA2, 0x4B, 255), (0xFB, 0xE9, 0xC8, 255), (0x4A, 0x6F, 0xB5, 255), cape=(0xB8, 0x3A, 0x3A, 255))
    # sword
    d.polygon([((820 - 150) * s, 330 * s), ((850 - 150) * s, 330 * s), ((850 - 150) * s, 780 * s), ((835 - 150) * s, 810 * s), ((820 - 150) * s, 780 * s)], fill=(0xD8, 0xDE, 0xE8, 255))
    save(down(big, (w, h)), "hero.png")


def duo(name, fur, belly, armor):
    w, h = 256, 384
    big = ss_image((w, h))
    d = ImageDraw.Draw(big)
    s = SS * 0.36
    cat(d, -230 * s, 0, s, fur, belly, armor)
    save(down(big, (w, h)), name)


def icons():
    n = 128
    big = ss_image((n, n))
    d = ImageDraw.Draw(big)
    c = n / 2 * SS
    r = n * 0.40 * SS
    d.ellipse((c - r, c - r, c + r, c + r), fill=(0xE8, 0xB4, 0x2B, 255), outline=(0xA8, 0x74, 0x10, 255), width=6 * SS)
    r = n * 0.26 * SS
    d.ellipse((c - r, c - r, c + r, c + r), outline=(0xFF, 0xE0, 0x7A, 255), width=5 * SS)
    save(down(big, (n, n)), "icon-0.png")
    big = ss_image((n, n))
    d = ImageDraw.Draw(big)
    d.rounded_rectangle((18 * SS, 54 * SS, 110 * SS, 108 * SS), 8 * SS, fill=(0x8E, 0x5B, 0x2E, 255), outline=(0x5A, 0x34, 0x16, 255), width=4 * SS)
    d.rounded_rectangle((18 * SS, 30 * SS, 110 * SS, 62 * SS), 18 * SS, fill=(0xB0, 0x74, 0x3A, 255), outline=(0x5A, 0x34, 0x16, 255), width=4 * SS)
    d.rectangle((58 * SS, 54 * SS, 70 * SS, 82 * SS), fill=(0xE8, 0xB4, 0x2B, 255))
    save(down(big, (n, n)), "icon-1.png")


white()
mask_texture("wave-lower.png", LOWER_ROW, True)
mask_texture("wave-upper.png", UPPER_ROW, False)
ribbon("ribbon.png", LOWER_RIB_ROW, True)
ribbon("ribbon-up.png", UPPER_RIB_ROW, False)
glint()
watermark()
badge()
slot()
shadow()
dotline()
glyph()
bg()
hero()
duo("duo-a.png", (0xD9, 0x8E, 0x45, 255), (0xFB, 0xE9, 0xC8, 255), (0x3F, 0x5E, 0x9A, 255))
duo("duo-b.png", (0x8C, 0x8F, 0x9C, 255), (0xE8, 0xEA, 0xF0, 255), (0xB8, 0x6A, 0x2E, 255))
icons()
