"""Make the benchmark's small, flat-color pixel sprites."""
from pathlib import Path

from PIL import Image, ImageDraw

out = Path(__file__).resolve().parents[1] / "assets" / "pixel"
out.mkdir(exist_ok=True)


def save(image, name, scale):
    image.resize((image.width * scale, image.height * scale), Image.Resampling.NEAREST).save(
        out / f"{name}.png", optimize=True
    )


def arena():
    image = Image.new("RGB", (120, 120), "#394b67")
    d = ImageDraw.Draw(image)
    d.rectangle((0, 35, 119, 60), fill="#47797a")
    for left, top in ((11, 19), (49, 12), (83, 22)):
        d.rectangle((left, top, left + 21, top + 3), fill="#a4b9bd")
        d.rectangle((left + 4, top - 3, left + 14, top), fill="#a4b9bd")
    d.polygon(((0, 48), (21, 40), (32, 47), (49, 48), (54, 58), (0, 60)), fill="#627380")
    d.polygon(((71, 57), (88, 42), (99, 46), (117, 39), (119, 57)), fill="#5d6e82")
    d.rectangle((0, 59, 119, 119), fill="#927b5d")
    for y in (64, 71, 80, 93, 109):
        d.line((0, y, 119, y), fill="#705e51")
    for x in (7, 30, 53, 70, 91, 114):
        d.line((60 + (x - 60) // 4, 59, x, 119), fill="#705e51")
    for x, tower_h in ((0, 45), (27, 19), (90, 17), (110, 43)):
        d.rectangle((x, 59 - tower_h, x + 9, 60), fill="#473f48")
        d.rectangle((x + 1, 58 - tower_h, x + 7, 58), fill="#bd9b6e")
        d.rectangle((x, 56 - tower_h, x + 9, 59 - tower_h), fill="#d7b17e")
    d.rectangle((0, 113, 119, 119), fill="#524845")
    save(image, "arena", 5)


def courier(name, action):
    image = Image.new("RGBA", (38, 35))
    d = ImageDraw.Draw(image)
    ink = "#273048"
    steel = "#819Cb3"
    brass = "#ffe283"
    red = "#ea6651"
    lunge = action == "strike"
    lean = 4 if lunge else (-2 if action == "windup" else 0)
    x = 16 + lean
    d.polygon(((x - 4, 12), (x - 11, 13), (x - 16, 17), (x - 12, 18), (x - 4, 16)), fill=red)
    d.rectangle((x - 5, 10, x + 5, 20), fill=ink)
    d.rectangle((x - 4, 11, x + 4, 17), fill=steel)
    d.rectangle((x - 1, 3, x + 6, 9), fill=ink)
    d.rectangle((x + 1, 5, x + 6, 9), fill="#f7c69a")
    d.rectangle((x - 2, 9, x + 4, 12), fill=red)
    d.point((x + 5, 6), fill=ink)
    d.line((x - 3, 19, x - 7, 29 if lunge else 32), fill=ink, width=4)
    d.line((x + 3, 19, x + 8, 32), fill=ink, width=4)
    d.line((x - 7, 32, x - 3, 32), fill=steel, width=2)
    d.line((x + 7, 32, x + 11, 32), fill=steel, width=2)
    if lunge:
        hand, tip, back = (x + 10, 13), (35, 10), (x - 6, 17)
    elif action == "guard":
        hand, tip, back = (x + 4, 15), (x + 14, 14), (x - 8, 16)
    elif action == "windup":
        hand, tip, back = (x - 5, 14), (x - 10, 3), (x + 1, 24)
    elif action == "recover":
        hand, tip, back = (x + 5, 17), (x + 14, 25), (x, 11)
    else:
        hand, tip, back = (x + 6, 15), (x + 11, 4), (x + 5, 29)
    d.line((x, 13, *hand), fill=steel, width=3)
    d.line((*back, *tip), fill="#9f6a47", width=2)
    d.rectangle((tip[0] - 2, tip[1] - 2, tip[0] + 2, tip[1] + 2), fill=brass)
    image = image.crop(image.getbbox())
    save(image, name, 6)


def enemies():
    beetle = Image.new("RGBA", (32, 21))
    d = ImageDraw.Draw(beetle)
    for x in (5, 12, 20, 26):
        d.line((x, 12, x - 2, 19), fill="#34323d", width=4)
    d.polygon(((3, 10), (11, 3), (22, 2), (30, 7), (30, 14), (4, 15)), fill="#4c4441")
    d.polygon(((8, 10), (13, 5), (22, 4), (27, 8), (27, 11), (8, 12)), fill="#cc9e63")
    d.rectangle((4, 9, 7, 12), fill="#fff091")
    save(beetle, "scarab", 6)

    sentinel = Image.new("RGBA", (25, 35))
    d = ImageDraw.Draw(sentinel)
    d.rectangle((7, 20, 10, 33), fill="#403942")
    d.rectangle((16, 21, 20, 33), fill="#403942")
    d.polygon(((7, 7), (18, 7), (21, 13), (22, 27), (5, 25), (4, 12)), fill="#3e5553")
    d.rectangle((7, 9, 18, 21), fill="#78916b")
    d.rectangle((7, 5, 17, 11), fill="#443d49")
    d.rectangle((7, 7, 11, 9), fill="#86efd0")
    d.line((8, 15, 4, 20, 2, 24), fill="#b48b65", width=3)
    save(sentinel, "sentinel", 6)

    boss = Image.new("RGBA", (36, 37))
    d = ImageDraw.Draw(boss)
    d.polygon(((16, 1), (26, 4), (33, 13), (32, 23), (23, 29), (19, 35), (9, 26), (5, 13)), fill="#30354b")
    d.polygon(((16, 4), (24, 7), (29, 14), (27, 23), (15, 28), (10, 21), (9, 13)), fill="#535874")
    d.ellipse((11, 8, 25, 22), fill="#c98443", outline="#6b4a46", width=2)
    d.rectangle((15, 12, 21, 18), fill="#ffea89")
    d.line((1, 20, 7, 24, 16, 26, 29, 22, 34, 17), fill="#ecc479", width=2)
    save(boss, "orrery", 6)


arena()
for name, action in (
    ("courier", "idle"), ("courier-windup", "windup"), ("courier-strike", "strike"),
    ("courier-recover", "recover"), ("courier-guard", "guard"),
):
    courier(name, action)
enemies()
