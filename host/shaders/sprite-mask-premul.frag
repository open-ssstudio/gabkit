#version 450
#extension GL_GOOGLE_include_directive : require
// sprite.frag under a soft mask, for 2D sprite runs on the premultiplied pipeline (a UI 3D view's texture): the coverage
// scales every channel. The array texture case is sprite-mask-shared.frag.
layout(location=0) in vec2 texcoord;
layout(location=1) in vec4 color;
layout(location=2) flat in vec4 mode;
layout(location=3) flat in vec4 flash;
layout(location=0) out vec4 pixel;
layout(set=2,binding=0) uniform sampler2D imageTexture;
#include "mask.glsl"
void main() {
    vec4 c = texture(imageTexture, texcoord) * color;
    if (mode.x == 1.0 || mode.x == 2.0)
        c.rgb *= c.a;
    if (flash.a > 0.0)
        c.rgb = mix(c.rgb, flash.rgb * c.a, flash.a);
    c *= softMask();
    if (mode.x == 2.0 || mode.x == 3.0)
        c.a = 0.0;
    pixel = c;
}
