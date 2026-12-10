The shape of resss04's four landmark templates (`data/maps/procedural.json`, release-0.4.0) and one biome variant, as
scenes, baked by `zig build test-asset-bake` through `addAssets(.., .scene_components = scene_types.zig)` and read back by
`tools/asset-bake/scene_build_test.zig`. The meshes are one-triangle placeholders, not the game's art. Units are metres
(the game's source is in centimetres and thousandths). `assets/` is the asset root; `scene_types.zig` is the game's types
file.
