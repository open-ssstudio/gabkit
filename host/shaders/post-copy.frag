#version 310 es
// A pass-through post effect (the pixel-exact copy the post hook's tests use, docs/host.md "Post-processing hooks"): every pixel of the
// target is the input's texel at the same coordinates, read without filtering. No uniform.
precision mediump float;
precision highp sampler2D;
layout(location=0) in highp vec2 uv;
layout(location=0) out vec4 pixel;
layout(set=2,binding=0) uniform sampler2D scene;

void main() {
    pixel = texelFetch(scene, min(ivec2(gl_FragCoord.xy), textureSize(scene, 0) - 1), 0);
}
