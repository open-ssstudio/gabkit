#version 310 es
// A channel rotation for the post hook's tests (docs/host.md "Post-processing hooks"): rgb becomes gbr, alpha kept. Exact in RGBA8 and
// RGBA16F, so a chain of them reads back as the input rotated that many times. The texel is read without filtering. No uniform.
precision mediump float;
precision highp sampler2D;
layout(location=0) in highp vec2 uv;
layout(location=0) out vec4 pixel;
layout(set=2,binding=0) uniform sampler2D scene;

void main() {
    ivec2 p = min(ivec2(gl_FragCoord.xy), textureSize(scene, 0) - 1);
    vec4 c = texelFetch(scene, p, 0);
    pixel = vec4(c.g, c.b, c.r, c.a);
}
