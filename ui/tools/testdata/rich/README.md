# Rich label render fixture

The font is a regular static subset of the checked-in Noto Sans test font. Its license is in
[OFL.txt](../../../src/text/testdata/OFL.txt). Regenerate it from the repository root with
`hb-subset ui/src/text/testdata/NotoSans-test.ttf --variations=wdth=100,wght=400 --unicodes=U+0020-007E,U+00E9,U+FFFD --output-file=ui/tools/testdata/rich/fixture.ttf`.
Using a static regular face exercises both synthetic weight and synthetic slant.

Build the two packages with `zig build`, then run from the repository root.

```sh
fixture=ui/tools/testdata/rich
ui/zig-out/bin/ui-bake "$fixture" -o ui/artifacts/rich.uib --rich-names "$fixture/names.zon" --fonts "$fixture/fonts.zon" --verify
ui/zig-out/bin/ui-shot ui/artifacts/rich.uib Rich 320 120 ui/artifacts/rich-raylib.png "$fixture" --assets "$fixture" --bg 1c1520
host/zig-out/bin/host-shot ui/artifacts/rich.uib Rich 320 120 host/artifacts/rich-sdl.png "$fixture" --assets "$fixture" --bg 1c1520
```

Compare decoded pixels against `golden.png`. Raylib and SDL use different PNG encoders.
