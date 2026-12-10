#version 450
#extension GL_GOOGLE_include_directive : require
#include "material.glsl"
// The built-in materials, one shader switched by a kind (the MaterialId): 1 flash, 2 tint, 3 outline, 4 dissolve,
// 5 palette, 6 grayscale, 7 glow, 8 cracks. Outline takes 8 texel fetches per ring, up to 4 rings, for the pixels the sprite does not cover; glow takes 32 bilinear gathers for the
// pixels the sprite does not cover. Parameters (docs/host.md, "Sprite materials"):
//   p0.x base amount, added to the instance weight (cracks: the damage, no weight); p0.y, p0.z kind-specific (palette: row;
//        glow: core and soft texels; cracks: pattern offset in texels); p0.w kind
//   p1   colour (flash rgb, tint rgba, outline rgba, dissolve edge rgba, glow rgba, crack ink rgba)
//   p2   cracks: the edge colour rgba
layout(set=3,binding=0,std140) uniform Material { vec4 p0; vec4 p1; vec4 p2; vec4 p3; };

// Integer hash: exact on the CPU, so a test reproduces the pattern bit for bit.
float noiseAt(ivec2 cell) {
    uint h = uint(cell.x) * 374761393u + uint(cell.y) * 668265263u;
    h = (h ^ (h >> 13)) * 1274126177u;
    h ^= h >> 16;
    return float(h & 255u) / 256.0;
}

// Whether the crack pattern shows at a sprite-space texel position (in texels from the region's centre) at this damage.
bool crackAt(vec2 local, float damage) {
    ivec2 size = textureSize(auxTexture, 0);
    ivec2 cell = ivec2(floor(local));
    // A floored remainder: `%` of a negative cell is not defined.
    ivec2 wrapped = cell - size * ivec2(floor((vec2(cell) + 0.5) / vec2(size)));
    return texelFetch(auxTexture, wrapped, 0).r > 1.0 - damage;
}

// The sprite's alpha before the tint, filtered bilinearly, at a texel position; zero outside the region. One gather reads the
// 2 x 2 texels the filter blends, and a texel outside the region counts as empty, so a neighbour in the atlas never bleeds in.
float glowAlphaAt(vec2 texel) {
    vec2 p = texel - 0.5;
    vec2 base = floor(p);
    vec2 f = p - base;
    vec2 uv = (base + 1.0) / materialTextureSize();
#ifdef MATERIAL_GLYPH
    // A glyph's shape is its red channel; its outline counts as covered.
    vec4 red = textureGather(imageTexture, vec3(uv, mode.w), 0);
    vec4 g = vec4(materialGlyphCoverage(red.x, glyphShape.x), materialGlyphCoverage(red.y, glyphShape.x),
                  materialGlyphCoverage(red.z, glyphShape.x), materialGlyphCoverage(red.w, glyphShape.x));
#elif defined(SPRITE_ARRAY)
    vec4 g = textureGather(imageTexture, vec3(uv, mode.w), 3);
#else
    vec4 g = textureGather(imageTexture, uv, 3);
#endif
    vec2 c0 = base + 0.5;
    vec2 c1 = base + 1.5;
#ifdef MATERIAL_GLYPH
    // A glyph's region is the whole text; its own cell keeps a neighbouring glyph of the atlas out.
    vec4 bounds = glyphCell;
#else
    vec4 bounds = region;
#endif
    float x0 = (c0.x >= bounds.x && c0.x < bounds.z) ? 1.0 - f.x : 0.0;
    float x1 = (c1.x >= bounds.x && c1.x < bounds.z) ? f.x : 0.0;
    float y0 = (c0.y >= bounds.y && c0.y < bounds.w) ? 1.0 - f.y : 0.0;
    float y1 = (c1.y >= bounds.y && c1.y < bounds.w) ? f.y : 0.0;
    // Gather order: (x0, y1), (x1, y1), (x1, y0), (x0, y0).
    return g.w * x0 * y0 + g.z * x1 * y0 + g.y * x1 * y1 + g.x * x0 * y1;
}

void main() {
    int kind = int(p0.w + 0.5);
    float t = clamp(p0.x + flash.a, 0.0, 1.0);
    vec4 c = materialSource();
    if (kind == 1) {
        c.rgb = mix(c.rgb, p1.rgb * c.a, t);
    } else if (kind == 2) {
        if (p0.y < 0.5) {
            vec4 m = vec4(c.rgb * p1.rgb * p1.a, c.a * p1.a);
            c = mix(c, m, t);
        } else {
            c.rgb = min(c.rgb + p1.rgb * p1.a * c.a * t, vec3(c.a));
        }
    } else if (kind == 3) {
        // The ring shows only where the sprite is not opaque, so a covered pixel reads nothing (the same early out as the glow).
        if (c.a < 1.0) {
            float width = clamp(p0.y, 0.0, 4.0);
            int rings = int(ceil(width));
            vec2 at = materialTexel();
            float reach = 0.0;
            for (int k = 1; k <= rings; k++) {
                float r = width * float(k) / float(rings);
                for (int dy = -1; dy <= 1; dy++) {
                    for (int dx = -1; dx <= 1; dx++) {
                        if (dx == 0 && dy == 0) continue;
                        reach = max(reach, materialAlphaAt(at + vec2(float(dx), float(dy)) * r));
                    }
                }
            }
            float oa = p1.a * reach * t;
            c = c + vec4(p1.rgb * oa, oa) * (1.0 - c.a);
        }
    } else if (kind == 4) {
        vec2 local = materialTexel() - region.xy;
        float cell = max(p0.z, 1.0);
        float n = noiseAt(ivec2(floor(local / cell)));
        float band = p0.y * min(1.0, 4.0 * t);
        if (n < t)
            c = vec4(0.0);
        else if (n < t + band)
            c.rgb = mix(c.rgb, p1.rgb * c.a, p1.a);
    } else if (kind == 5) {
        ivec2 lutSize = textureSize(auxTexture, 0);
        float index = c.a > 0.0 ? c.rgb.r / c.a : 0.0;
        vec2 uv = vec2((index * (float(lutSize.x) - 1.0) + 0.5) / float(lutSize.x), (p0.y + 0.5) / float(lutSize.y));
        vec4 lut = texture(auxTexture, uv);
        c.rgb = mix(c.rgb, lut.rgb * c.a, t);
    } else if (kind == 6) {
        float luma = dot(c.rgb, vec3(0.2126, 0.7152, 0.0722));
        c.rgb = mix(c.rgb, vec3(luma), t);
    } else if (kind == 7) {
        // The sprite's own alpha, blurred: the share of the disk of radius `reach` around the pixel that the sprite covers.
        // A straight edge at distance d outside the sprite leaves a known share, so dividing by the share at d = core gives
        // full strength out to `core` texels and then a soft falloff reaching nothing at `reach`; corners, holes and thin
        // parts take the share they really have, so the glow follows the shape and is never a round halo. The 32 points are
        // spread by area (point i is at radius sqrt((i + 0.5) / 32), turned by the golden angle from the one before) and
        // each reads the alpha with bilinear filtering. A tap weighs 1 - r * r (r its share of the reach), so a thin part
        // entering at the rim does not pop; the edge share below is that weighted kernel's. The spiral starts at an angle
        // that depends on the pixel, so what is left of the undersampling is fine grain, not streaks. Coverage ignores
        // the tint, which only fades the result. A covered pixel needs no glow, and a glow of no strength reads nothing.
        float core = max(p0.y, 0.0);
        float reach = core + max(p0.z, 0.0);
        float strength = p1.a * t * color.a;
        float own = c.a / max(color.a, 0.0001);
        if (own < 1.0 && reach > 0.0 && strength > 0.0) {
            vec2 at = materialTexel();
            float spin = 6.2831853 * fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715))));
            vec2 dir = vec2(cos(spin), sin(spin));
            float share = 0.0;
            for (int i = 0; i < 32; i++) {
                float r2 = (float(i) + 0.5) / 32.0;
                share += glowAlphaAt(at + dir * (sqrt(r2) * reach)) * (1.0 - r2);
                dir = vec2(dir.x * -0.7373689 - dir.y * 0.6754903, dir.x * 0.6754903 + dir.y * -0.7373689);
            }
            share /= 16.0;
            float x = min(core / reach, 0.999);
            float edgeShare = max((acos(x) - x * (1.0 + (2.0 / 3.0) * (1.0 - x * x)) * sqrt(1.0 - x * x)) / 3.14159265, 0.02);
            float oa = strength * smoothstep(0.0, 1.0, share / edgeShare);
            c = c + vec4(p1.rgb * oa, oa) * (1.0 - c.a);
        }
    } else if (kind == 8) {
        // Cracks from a tiling pattern in the aux texture, drawn only where the sprite is. The pattern is read in the
        // sprite's own texels, its centre on the region's centre (both rounded down to a texel), moved by (p0.y, p0.z). A pattern value v shows once the
        // damage p0.x is above 1 - v. The edge colour fills the pixel one texel right and down of a crack.
        vec2 local = materialTexel() - floor((region.xy + region.zw) * 0.5) + floor(vec2(textureSize(auxTexture, 0)) * 0.5) + p0.yz;
        float damage = clamp(p0.x, 0.0, 1.0);
        if (damage > 0.0 && c.a > 0.0) {
            if (crackAt(local, damage))
                c.rgb = mix(c.rgb, p1.rgb * c.a, p1.a);
            else if (crackAt(local - vec2(1.0), damage))
                c.rgb = mix(c.rgb, p2.rgb * c.a, p2.a);
        }
    }
    pixel = materialResult(c);
}
