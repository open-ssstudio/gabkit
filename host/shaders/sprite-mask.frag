#version 450
#extension GL_GOOGLE_include_directive : require
// sprite-straight.frag under a soft mask (UI runs only: the straight-alpha pipeline).
layout(location=0) in vec2 texcoord;
layout(location=1) in vec4 color;
layout(location=2) flat in vec4 mode;
layout(location=3) flat in vec4 flash;
layout(location=0) out vec4 pixel;
#ifdef SPRITE_ARRAY
layout(set=2,binding=0) uniform sampler2DArray imageTexture;
#define SPRITE_COORD vec3(texcoord, mode.w)
#else
layout(set=2,binding=0) uniform sampler2D imageTexture;
#define SPRITE_COORD texcoord
#endif
#include "mask.glsl"
void main() {
    pixel = texture(imageTexture, SPRITE_COORD) * color;
    if (flash.a > 0.0) {
        vec3 target = mode.x == 4.0 ? flash.rgb * pixel.a : flash.rgb;
        pixel.rgb = mix(pixel.rgb, target, flash.a);
    }
    pixel.a *= softMask();
}
