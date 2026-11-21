# Effekseer sample effects

Test and demo inputs for `host.efk` (`tests/efk.zig`, `tests/efk_render.zig`, `zig build efk-demo`, `zig build fx-bench`). All are Effekseer's own
samples, MIT licensed with the rest of Effekseer (`host/third_party/effekseer/LICENSE`), copied unchanged from tag 1808:

- `*.efkefc`, `Texture/Laser*`, `Texture/Particle0*`, `Texture/Cloud01.png`, `Model/Cube.efkmodel`: `Examples/Resources`
  (`square_r`, `square_b`, `Laser01`, `GpuParticles_mesh_simple`, `GpuParticles_sprite_simple`, `GpuParticles_trails_simple`).
- `*.efk`, `Model/block.efkmodel`, `Texture/stonewallnormal_mini.png`, `Texture/Particle04_clear_*.png`: `Dev/Cpp/Test/Resource`
  (`block_simple` and `block` are lit models, `Simple_Ring_Shape1`, `Simple_Track1`, `Simple_Ribbon_Parent`, and
  `Simple_Distortion`, which uses a feature that is not drawn, and `Simple_Sprite_FixedYAxis`, the plain sprite emitter `fx-bench`
  plays against GabKit's particles).
