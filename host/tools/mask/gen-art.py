#!/usr/bin/env python3
"""Draws the mask demo's art (original shapes, no third-party material): python3 -I gen-art.py [outdir]."""
import math
import sys
from PIL import Image, ImageDraw, ImageFilter

out = sys.argv[1] if len(sys.argv) > 1 else "."
SS = 4  # supersampling


def save(img, name):
    img.save(f"{out}/{name}")


def white(size):
    save(Image.new("RGBA", size, (255, 255, 255, 255)), "white.png")


def portrait(n=128):
    img = Image.new("RGBA", (n, n))
    px = img.load()
    for y in range(n):
        for x in range(n):
            t = (x + y) / (2 * n)
            px[x, y] = (int(40 + 200 * t), int(120 + 80 * (1 - t)), int(230 - 150 * t), 255)
    d = ImageDraw.Draw(img)
    d.ellipse((n * 0.58, n * 0.1, n * 0.9, n * 0.42), fill=(255, 226, 120, 255))
    d.polygon([(0, n), (0, n * 0.7), (n * 0.3, n * 0.5), (n * 0.55, n * 0.78), (n * 0.8, n * 0.55), (n, n * 0.75), (n, n)], fill=(36, 70, 96, 255))
    d.polygon([(0, n), (0, n * 0.88), (n * 0.4, n * 0.7), (n, n * 0.9), (n, n)], fill=(22, 40, 58, 255))
    for k in range(0, n, 16):  # a grid, so the mask's edge reads against something regular
        d.line((k, 0, k, n), fill=(255, 255, 255, 60))
        d.line((0, k, n, k), fill=(255, 255, 255, 60))
    save(img, "portrait.png")


def star(n=64):
    big = n * SS
    mask = Image.new("L", (big, big), 0)
    d = ImageDraw.Draw(mask)
    c = big / 2
    pts = []
    for i in range(12):
        r = big * (0.47 if i % 2 == 0 else 0.30)
        a = math.pi * 2 * i / 12 - math.pi / 2
        pts.append((c + r * math.cos(a), c + r * math.sin(a)))
    d.polygon(pts, fill=255)
    mask = mask.filter(ImageFilter.GaussianBlur(big * 0.035)).resize((n, n), Image.LANCZOS)
    img = Image.new("RGBA", (n, n), (255, 255, 255, 0))
    img.putalpha(mask)
    save(img, "star.png")


def panel(n=32, radius=8):
    big = n * SS
    mask = Image.new("L", (big, big), 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, big - 1, big - 1), radius * SS, fill=255)
    mask = mask.resize((n, n), Image.LANCZOS)
    img = Image.new("RGBA", (n, n), (255, 255, 255, 0))
    img.putalpha(mask)
    save(img, "panel.png")


def fade(n=48, edge=16):
    img = Image.new("RGBA", (n, n), (255, 255, 255, 0))
    px = img.load()
    for x in range(n):
        d = min(x + 0.5, n - x - 0.5) / edge
        a = int(255 * min(1.0, max(0.0, d)) ** 1.5)
        for y in range(n):
            px[x, y] = (255, 255, 255, a)
    save(img, "fade.png")


white((4, 4))
portrait()
star()
panel()
fade()
