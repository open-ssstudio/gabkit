# Rich label render fixture

The font is a regular static subset of the checked-in Noto Sans test font. Its license is in
[OFL.txt](../../../src/text/testdata/OFL.txt). Regenerate it from the repository root with
`hb-subset ui/src/text/testdata/NotoSans-test.ttf --variations=wdth=100,wght=400 --unicodes=U+0020-007E,U+00E9,U+FFFD --output-file=ui/tools/testdata/rich/fixture.ttf`.
Using a static regular face exercises both synthetic weight and synthetic slant.

Build `ui` and `host` with `zig build`, then run from the repository root. The reference
`golden.png` was rendered on llvmpipe. The review's NVIDIA render differed from it at glyph
antialiasing and three icon-edge texels (989 pixels total, maximum channel difference 217).
Raylib and SDL matched pixel for pixel on each device. Use llvmpipe for exact golden comparison.
On hardware, compare the two renderers on the same device.

```sh
fixture=ui/tools/testdata/rich
out=ui/artifacts/rich-check
mkdir -p "$out"
export LIBGL_ALWAYS_SOFTWARE=1
export VK_DRIVER_FILES=/usr/share/vulkan/icd.d/lvp_icd.x86_64.json
ui/zig-out/bin/ui-bake "$fixture" -o "$out/rich.uib" --rich-names "$fixture/names.zon" --fonts "$fixture/fonts.zon" --verify
for screen in Rich Gold; do
    ui/zig-out/bin/ui-shot "$out/rich.uib" "$screen" 320 120 "$out/$screen-raylib.png" "$fixture" --assets "$fixture" --bg 1c1520
    host/zig-out/bin/host-shot "$out/rich.uib" "$screen" 320 120 "$out/$screen-sdl.png" "$fixture" --assets "$fixture" --bg 1c1520
done
```

Compare decoded RGB pixels using Pillow. The Gold samples exercise opaque and faded full-color
icons and an icon with tint inheritance enabled.

```sh
python3 - "$fixture" "$out" <<'PY'
from pathlib import Path
import sys
from PIL import Image

fixture, out = map(Path, sys.argv[1:])
golden = Image.open(fixture / "golden.png").convert("RGB")
for renderer in ("raylib", "sdl"):
    rich = Image.open(out / f"Rich-{renderer}.png").convert("RGB")
    assert rich.tobytes() == golden.tobytes(), renderer
    gold = Image.open(out / f"Gold-{renderer}.png").convert("RGB")
    assert gold.getpixel((25, 35)) == (245, 185, 89), renderer
    assert gold.getpixel((129, 35)) == (121, 75, 48), renderer
    assert gold.getpixel((233, 35)) == (245, 139, 22), renderer
PY
```
