#version 310 es
// A point light (docs/host.md, "2D lighting"): one quad per light from quad.vert, uv 0 to 1 across it. The colour is the
// light's, mode.y its intensity and mode.z its falloff exponent; the pixel is colour * intensity * (1 - d)^falloff with d
// the distance from the centre (0) to the radius (1) and nothing outside. Zero alpha makes the sprite pipeline's blend
// additive. No texture, one exp2 and one log2 per pixel, mediump maths.
precision mediump float;
layout(location=0) in highp vec2 texcoord;
layout(location=1) in vec4 color;
layout(location=2) flat in vec4 mode;
layout(location=0) out vec4 pixel;
void main() {
    highp float d = length(texcoord * 2.0 - 1.0);
    float t = 1.0 - d;
    float a = t > 0.0 ? exp2(mode.z * log2(t)) : 0.0;
    pixel = vec4(color.rgb * (mode.y * a), 0.0);
}
