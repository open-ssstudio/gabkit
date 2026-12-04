#version 450
#extension GL_GOOGLE_include_directive : require
layout(location=0) in vec2 texcoord;
layout(location=1) in vec4 color;
layout(location=2) flat in vec4 mode;
layout(location=3) flat in vec4 flash;
layout(location=0) out vec4 pixel;
#ifdef SPRITE_SHARP
#include "sprite-sharp.glsl"
#define SPRITE_UV sharpUv(texcoord, SPRITE_SIZE)
// The level of detail follows the sprite's own coordinates, not the flattened ones, so a minified sprite mips like linear.
#define SPRITE_TEXTURE textureGrad(imageTexture, SPRITE_COORD, dFdx(texcoord), dFdy(texcoord))
#else
#define SPRITE_UV texcoord
#define SPRITE_TEXTURE texture(imageTexture, SPRITE_COORD)
#endif
#ifdef SPRITE_ARRAY
layout(set=2,binding=0) uniform sampler2DArray imageTexture;
#define SPRITE_SIZE vec2(textureSize(imageTexture, 0).xy)
#define SPRITE_COORD vec3(SPRITE_UV, mode.w)
#else
layout(set=2,binding=0) uniform sampler2D imageTexture;
#define SPRITE_SIZE vec2(textureSize(imageTexture, 0))
#define SPRITE_COORD SPRITE_UV
#endif
void main() {
    pixel = SPRITE_TEXTURE * color;
    if (flash.a > 0.0) {
        // Dedicated blend pipelines may also operate on premultiplied input.
        vec3 target = mode.x == 4.0 ? flash.rgb * pixel.a : flash.rgb;
        pixel.rgb = mix(pixel.rgb, target, flash.a);
    }
}
