`legacy.uib` was baked with `ui-bake` from commit `392ca7a` using this `Legacy.ui.zon`:

```zig
.{
    .kind = .screen,
    .name = "Legacy",
    .canvas = .{ 32, 24 },
    .root = .{
        .name = "Root",
        .text = .{ .style = "body", .str = "v1" },
    },
}
```


`legacy-v3.uib` was baked with `ui-bake` from commit `4f5455a` using the same screen
with `.str = "v3"`, `.wrap = .none` and `.shrink = .{ .min_scale = 0.5 }`.
