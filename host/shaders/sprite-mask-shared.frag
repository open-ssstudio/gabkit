#version 450
#extension GL_GOOGLE_include_directive : require
// sprite.frag under a soft mask, for the particle runs of a UI effect node: array texture, premultiplied source-over
// (zero alpha makes it additive). The straight blend uses sprite-mask-array.frag.
layout(location=0) in vec2 texcoord;
layout(location=1) in vec4 color;
layout(location=2) flat in vec4 mode;
layout(location=3) flat in vec4 flash;
layout(location=0) out vec4 pixel;
layout(set=2,binding=0) uniform sampler2DArray imageTexture;
#include "mask.glsl"
void main() {
    vec4 c = texture(imageTexture, vec3(texcoord, mode.w)) * color;
    if (mode.x == 1.0 || mode.x == 2.0)
        c.rgb *= c.a;
    if (flash.a > 0.0)
        c.rgb = mix(c.rgb, flash.rgb * c.a, flash.a);
    // The result is premultiplied: the coverage scales every channel.
    c *= softMask();
    if (mode.x == 2.0 || mode.x == 3.0)
        c.a = 0.0;
    pixel = c;
}
