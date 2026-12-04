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
    vec4 c = SPRITE_TEXTURE * color;
    // The shared sprite pipeline uses premultiplied source-over. Zero alpha makes it additive.
    if (mode.x == 1.0 || mode.x == 2.0)
        c.rgb *= c.a;
    if (flash.a > 0.0)
        c.rgb = mix(c.rgb, flash.rgb * c.a, flash.a);
    if (mode.x == 2.0 || mode.x == 3.0)
        c.a = 0.0;
    pixel = c;
}
