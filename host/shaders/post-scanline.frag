#version 310 es
// A scanline and tint post effect (an example of the post hook, docs/host.md "Post-processing hooks") on the tonemapped RGBA8 picture:
// the colour is mixed toward `tint` by its amount, and every `period`-th row of texels is darkened by `dim`.
precision mediump float;
precision highp sampler2D;
layout(location=0) in highp vec2 uv;
layout(location=0) out vec4 pixel;
layout(set=2,binding=0) uniform sampler2D scene;
layout(set=3,binding=0,std140) uniform Params {
    highp vec4 tint;    // rgb: colour, a: amount 0 to 1
    highp vec4 scan;    // x: dim 0 to 1, y: period in rows (at least 1), z: the picture's height in rows (at least 1), w: unused
};

void main() {
    highp vec3 c = texture(scene, uv).rgb;
    c = mix(c, tint.rgb, tint.a);
    highp float row = floor(uv.y * scan.z);
    highp float on = mod(row, scan.y) < 1.0 ? 1.0 : 0.0;
    c *= 1.0 - scan.x * on;
    pixel = vec4(c, 1.0);
}
