#version 310 es
// A test fixture for the live shader reload check (tests/shader_live.zig): a composite override's replacement that paints one flat colour.
// Rebuild with `sh scripts/shaders.sh --fragment tests/data/live-solid.frag --out tests/data`.
precision highp float;
layout(location = 0) in vec2 uv;
layout(location = 0) out vec4 pixel;
void main() {
    pixel = vec4(0.0, 1.0, 0.0, 1.0) + vec4(uv * 0.0, 0.0, 0.0);
}
