#version 310 es
// The pixel-art upscale: the RGBA8 look target (the world at a low resolution, already tonemapped, graded, posterized and
// dithered) to the screen with a sharp-bilinear filter. Inside a low-res pixel the colour is that pixel's, nearest-neighbour
// crisp; only a one-screen-pixel seam between two low-res pixels blends bilinearly, so pixels stay crisp at a non-integer
// scale and no column is wider than its neighbours by more than a screen pixel. `shift` is the camera's fractional offset
// in low-res pixels: the image slides by it, so a camera snapped to the low-res grid scrolls smoothly at full resolution.
// The look target has one overscan texel on the right and bottom (shift is 0 to 1), so the slide shows real picture at the
// edges; beyond the target the edge pixel repeats (clamp to edge).
precision mediump float;
precision highp sampler2D;
layout(location=0) in highp vec2 uv;
layout(location=0) out vec4 pixel;
layout(set=2,binding=0) uniform sampler2D look;
layout(set=3,binding=0,std140) uniform Params {
    highp vec4 size;    // xy: visible size in texels (screen size / zw), zw: screen pixels per texel (at least 1)
    highp vec4 shift;   // xy: offset in texels (the sample position moves by it), zw: the look target's size in texels (with overscan)
};

void main() {
    highp vec2 texel = uv * size.xy + shift.xy;
    highp vec2 base = floor(texel);
    highp vec2 scale = max(size.zw, vec2(1.0));
    highp vec2 range = 0.5 - 0.5 / scale;
    highp vec2 d = (texel - base) - 0.5;
    highp vec2 f = (d - clamp(d, -range, range)) * scale + 0.5;
    pixel = vec4(texture(look, (base + f) / shift.zw).rgb, 1.0);
}
