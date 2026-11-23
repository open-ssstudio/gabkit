// Prelude of every sprite-material fragment shader: the built-ins (sprite-material.frag) and a game's own. Include it
// with `#extension GL_GOOGLE_include_directive : require` and `#include "material.glsl"` (glslang -I host/shaders).
// shaders.sh compiles each fragment shader four times: -DSPRITE_ARRAY (atlas array pages) and -DMATERIAL_STRAIGHT
// (the straight-alpha blend pipeline) select the variants, so one source serves all of them.
//
// Contract: read the sprite with materialSource(), edit the premultiplied result, write pixel = materialResult(c).
// The game's parameters are one std140 block at set 3, binding 0, 64 bytes at most (the Drawer pushes 64 bytes):
//     layout(set=3, binding=0, std140) uniform Params { vec4 a; vec4 b; };
// Per-sprite and per-instance data: `flash.a` is the instance's 8-bit weight (SpriteInstance.flash, or
// Sprite.flash.a), 0..1; `region` is the sprite's atlas region (x0, y0, x1, y1) in texels, the same on both paths.
#ifndef GABKIT_MATERIAL_GLSL
#define GABKIT_MATERIAL_GLSL
layout(location=0) in vec2 texcoord;
layout(location=1) in vec4 color;
layout(location=2) flat in vec4 mode;     // x: blend code, w: array layer
layout(location=3) flat in vec4 flash;    // a: per-instance weight
layout(location=4) flat in vec4 region;
layout(location=0) out vec4 pixel;
#ifdef SPRITE_ARRAY
layout(set=2,binding=0) uniform sampler2DArray imageTexture;
#else
layout(set=2,binding=0) uniform sampler2D imageTexture;
#endif
// Second texture of the material (a palette LUT); the drawer's 1x1 white texture when the material has none.
layout(set=2,binding=1) uniform sampler2D auxTexture;

vec2 materialTextureSize() { return vec2(textureSize(imageTexture, 0).xy); }

// The pixel's position in texels of the image texture.
vec2 materialTexel() { return texcoord * materialTextureSize(); }

bool materialInside(vec2 texel) {
    return texel.x >= region.x && texel.y >= region.y && texel.x <= region.z && texel.y <= region.w;
}

// Raw texture sample at a texel position; the uniform control flow keeps implicit derivatives valid.
vec4 materialFetch(vec2 texel) {
    vec2 uv = texel / materialTextureSize();
#ifdef SPRITE_ARRAY
    return texture(imageTexture, vec3(uv, mode.w));
#else
    return texture(imageTexture, uv);
#endif
}

// Alpha (after the tint) the sprite has at a texel position; zero outside the region, so a neighbour in the atlas
// never bleeds into an outline.
float materialAlphaAt(vec2 texel) {
    float a = materialFetch(texel).a * color.a;
    return materialInside(texel) ? a : 0.0;
}

// The sprite's pixel, premultiplied, tinted and masked to the region.
vec4 materialSource() {
    vec4 c = materialFetch(materialTexel()) * color;
    if (!materialInside(materialTexel())) c = vec4(0.0);
    if (mode.x == 1.0 || mode.x == 2.0)
        c.rgb *= c.a;
    return c;
}

// Converts a premultiplied result for the pipeline: additive blends carry zero alpha, the straight-alpha pipeline
// wants straight colour.
vec4 materialResult(vec4 c) {
#ifdef MATERIAL_STRAIGHT
    c.rgb = c.a > 0.0 ? c.rgb / c.a : vec3(0.0);
#else
    if (mode.x == 2.0 || mode.x == 3.0)
        c.a = 0.0;
#endif
    return c;
}
#endif
