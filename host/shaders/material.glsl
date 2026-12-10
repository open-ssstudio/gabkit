// Prelude of every sprite-material fragment shader: the built-ins (sprite-material.frag) and a game's own. Include it
// with `#extension GL_GOOGLE_include_directive : require` and `#include "material.glsl"` (glslang -I host/shaders).
// shaders.sh compiles each fragment shader eight times: -DSPRITE_ARRAY (atlas array pages), -DMATERIAL_STRAIGHT (the
// straight-alpha blend pipeline), -DMATERIAL_MASKED and -DMATERIAL_GLYPH (below) select the variants, so one source
// serves all of them.
//
// Contract: read the sprite with materialSource(), edit the premultiplied result, write pixel = materialResult(c).
// The game's parameters are one std140 block at set 3, binding 0, 64 bytes at most (the Drawer pushes 64 bytes):
//     layout(set=3, binding=0, std140) uniform Params { vec4 a; vec4 b; };
// Per-sprite and per-instance data: `flash.a` is the instance's 8-bit weight (SpriteInstance.flash, or
// Sprite.flash.a), 0..1; `region` is the sprite's atlas region (x0, y0, x1, y1) in texels, the same on both paths. On a
// UI node it is the node's rectangle in the texels of each piece drawn (a nine-slice cell, a tile window, a fill piece, a
// glyph), so (materialTexel() - region.xy) / (region.zw - region.xy) runs 0 to 1 across the whole node.
// GABKIT_MATERIAL_ABI is the version of this contract (the varyings, samplers and block binding below, and the
// helper semantics). shaders.sh records it beside every compiled material (NAME.abi) and Drawer.registerMaterial
// refuses a shader built against another one. Bump it with any change a compiled shader could notice.
// -DMATERIAL_MASKED (with -DMATERIAL_STRAIGHT) builds the variant a UI node's material uses under a soft mask: it
// declares the mask block and samplers of mask.glsl (set 3 binding 1, set 2 bindings 2 to 5) and materialResult scales the
// result by softMask(), as the plain sprite's mask shader does. A game shader changes nothing for it.
// -DMATERIAL_GLYPH (with -DSPRITE_ARRAY and -DMATERIAL_STRAIGHT) builds the variant a UI text's material draws its glyphs
// with: the image is the text atlas, whose red channel is a glyph's coverage or signed distance, and the helpers read it as
// the glyph's shape, so materialSource() is the drawn glyph (its fill over its outline) and materialAlphaAt() its alpha.
// `region` is the text node's rectangle in the glyph's texels. A game shader changes nothing for it either; one that
// samples imageTexture itself sees the atlas, not a sprite.
#ifndef GABKIT_MATERIAL_GLSL
#define GABKIT_MATERIAL_GLSL
#define GABKIT_MATERIAL_ABI 1
#ifdef MATERIAL_MASKED
#define MASK_UBO_BINDING 1
#define MASK_SAMPLER_BASE 2
#include "mask.glsl"
#endif
layout(location=0) in vec2 texcoord;
layout(location=1) in vec4 color;
layout(location=2) flat in vec4 mode;     // x: blend code, w: array layer
#ifdef MATERIAL_GLYPH
// A glyph has no flash.
const vec4 flash = vec4(0.0);
#else
layout(location=3) flat in vec4 flash;    // a: per-instance weight
#endif
layout(location=4) flat in vec4 region;
#ifdef MATERIAL_GLYPH
// The glyph's look, from the material vertex stage: x the outline width in atlas texels, z the SDF weight; the outline
// colour, straight. mode.y is the SDF spread (0 for a bitmap glyph) and mode.z the edge softness. glyphCell is the
// glyph's own texels in the atlas (x0, y0, x1, y1): a tap outside it would read a neighbouring glyph.
layout(location=5) flat in vec3 glyphShape;
layout(location=6) flat in vec4 glyphOutline;
layout(location=7) flat in vec4 glyphCell;
#endif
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

// Whether a texel position lies in the sprite's region; the upper bound is exclusive, so the first texel of a
// neighbouring region is outside.
bool materialInside(vec2 texel) {
    return texel.x >= region.x && texel.y >= region.y && texel.x < region.z && texel.y < region.w;
}

#ifdef MATERIAL_GLYPH
// Whether a texel position lies in the glyph's own cell of the atlas.
bool materialInGlyph(vec2 texel) {
    return texel.x >= glyphCell.x && texel.y >= glyphCell.y && texel.x < glyphCell.z && texel.y < glyphCell.w;
}

// A glyph's coverage, 0 to 1, from the atlas's red channel, its shape grown by `grow` atlas texels (an SDF's outline).
float materialGlyphCoverage(float red, float grow) {
    if (mode.y == 0.0) return red;
    float distance = (red - 128.0 / 255.0) * (2.0 * mode.y) + glyphShape.z + grow;
    return smoothstep(-mode.z, mode.z, distance);
}

// The drawn glyph's alpha (its fill, or its outline where that shows) for an atlas red channel, with the tint's alpha.
float materialGlyphAlpha(float red) {
    float fill = materialGlyphCoverage(red, 0.0) * color.a;
    if (glyphShape.x <= 0.0) return fill;
    return fill + glyphOutline.a * materialGlyphCoverage(red, glyphShape.x) * (1.0 - fill);
}
#endif

// Raw texture sample at a texel position; the uniform control flow keeps implicit derivatives valid. A glyph's is white
// with its fill's coverage as alpha.
vec4 materialFetch(vec2 texel) {
    vec2 uv = texel / materialTextureSize();
#ifdef MATERIAL_GLYPH
    return vec4(1.0, 1.0, 1.0, materialGlyphCoverage(texture(imageTexture, vec3(uv, mode.w)).r, 0.0));
#elif defined(SPRITE_ARRAY)
    return texture(imageTexture, vec3(uv, mode.w));
#else
    return texture(imageTexture, uv);
#endif
}

// Alpha (after the tint) the sprite has at a texel position; zero outside the region. It reads the one texel the
// position falls in (no filtering, no mip), so a tap never sees a neighbour in the atlas whatever the sampler.
float materialAlphaAt(vec2 texel) {
#ifdef MATERIAL_GLYPH
    // A glyph's taps filter (an SDF's edge is smooth) and are cut to the glyph's own cell, not to the region (the whole text).
    if (!materialInGlyph(texel)) return 0.0;
    return materialGlyphAlpha(texture(imageTexture, vec3(texel / materialTextureSize(), mode.w)).r);
#else
    if (!materialInside(texel)) return 0.0;
    // The region is in the real texture's texels, and a tiled sprite's runs past the texture: wrap into what is bound,
    // which also keeps a stand-in (the drawer's 1x1 placeholder while a lazy texture is not ready) in range, since an
    // out-of-range texelFetch is undefined.
#ifdef SPRITE_ARRAY
    ivec3 size = textureSize(imageTexture, 0);
    ivec2 at = ivec2(floor(texel));
    at -= size.xy * ivec2(floor(vec2(at) / vec2(size.xy)));
    float a = texelFetch(imageTexture, ivec3(at, clamp(int(mode.w + 0.5), 0, size.z - 1)), 0).a;
#else
    ivec2 size = textureSize(imageTexture, 0);
    ivec2 at = ivec2(floor(texel));
    at -= size * ivec2(floor(vec2(at) / vec2(size)));
    float a = texelFetch(imageTexture, at, 0).a;
#endif
    return a * color.a;
#endif
}

// The sprite's pixel, premultiplied, tinted and masked to the region. A glyph's is the drawn glyph: its fill in the tint
// over its outline, premultiplied, as the text shader draws it (no shadow).
vec4 materialSource() {
#ifdef MATERIAL_GLYPH
    float red = texture(imageTexture, vec3(texcoord, mode.w)).r;
    float fill = materialGlyphCoverage(red, 0.0) * color.a;
    vec4 g = vec4(color.rgb * fill, fill);
    if (glyphShape.x > 0.0) {
        float edge = glyphOutline.a * materialGlyphCoverage(red, glyphShape.x);
        g += vec4(glyphOutline.rgb * edge, edge) * (1.0 - fill);
    }
    return g;
#else
    vec4 c = materialFetch(materialTexel()) * color;
    if (!materialInside(materialTexel())) c = vec4(0.0);
    if (mode.x == 1.0 || mode.x == 2.0)
        c.rgb *= c.a;
    return c;
#endif
}

// Converts a premultiplied result for the pipeline: additive blends carry zero alpha, the straight-alpha pipeline
// wants straight colour.
vec4 materialResult(vec4 c) {
#ifdef MATERIAL_STRAIGHT
    c.rgb = c.a > 0.0 ? c.rgb / c.a : vec3(0.0);
#ifdef MATERIAL_MASKED
    // A transparent pixel (the padding of a glow) reads no mask texture.
    if (c.a > 0.0) c.a *= softMask();
#endif
#else
#ifdef MATERIAL_MASKED
    c *= softMask();
#endif
    if (mode.x == 2.0 || mode.x == 3.0)
        c.a = 0.0;
#endif
    return c;
}
#endif
