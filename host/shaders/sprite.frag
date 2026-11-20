#version 450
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
void main() {
    vec4 c = texture(imageTexture, SPRITE_COORD) * color;
    // The shared sprite pipeline uses premultiplied source-over. Zero alpha makes it additive.
    if (mode.x == 1.0 || mode.x == 2.0)
        c.rgb *= c.a;
    if (flash.a > 0.0)
        c.rgb = mix(c.rgb, flash.rgb * c.a, flash.a);
    if (mode.x == 2.0 || mode.x == 3.0)
        c.a = 0.0;
    pixel = c;
}
