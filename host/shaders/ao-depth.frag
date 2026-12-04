#version 450
// The ambient occlusion's view depths (docs/3d.md "Ambient occlusion"): one texel (i, j) holds the view z of the depth buffer's
// pixel (scale * i, scale * j), the one the occlusion texel stands for, so ao.frag's taps read a texture a quarter of the depth buffer's
// size (at half resolution) with the division already done. The view z of a pixel with no surface is that of the far end of
// the depth range, as the depth buffer's clear value gives it.
layout(location=0) in vec2 uv;
layout(location=0) out vec4 out_z;
layout(set=2,binding=0) uniform sampler2D t_depth;
layout(set=3,binding=0,std140) uniform Params {
    vec4 zmap;      // view z = (x + y * depth) / (z + w * depth), as ao.frag
    vec4 setup;     // x: pixels per texel (1 or 2)
};

void main() {
    float z = texelFetch(t_depth, ivec2(gl_FragCoord.xy) * int(setup.x + 0.5), 0).r;
    out_z = vec4((zmap.x + zmap.y * z) / (zmap.z + zmap.w * z), 0.0, 0.0, 0.0);
}
