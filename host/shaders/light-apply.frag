#version 310 es
// The light target multiplied onto the world (docs/host.md, "2D lighting"): a fullscreen triangle in the world pass,
// drawn at the lights layer's place in the world pass with the blend dst * src, so the world pixel becomes world * light. The light target is
// low resolution and read with bilinear filtering. Alpha is kept by the blend state.
precision mediump float;
precision highp sampler2D;
layout(location=0) in highp vec2 uv;
layout(location=0) out vec4 pixel;
layout(set=2,binding=0) uniform sampler2D lightMap;
void main() {
    pixel = vec4(texture(lightMap, uv).rgb, 1.0);
}
