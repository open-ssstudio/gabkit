#version 450
#extension GL_GOOGLE_include_directive : require
#include "material.glsl"
// The built-in materials, one shader switched by a kind (the MaterialId): 1 flash, 2 tint, 3 outline, 4 dissolve,
// 5 palette, 6 grayscale, 7 glow, 8 cracks. Outline takes 8 texel fetches per ring, up to 4 rings; glow takes 32 for the pixels the
// sprite does not cover. Parameters (docs/host.md, "Sprite materials"):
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

// 32 points of the unit disk, evenly spread by area (a golden-angle spiral: point i is at radius sqrt((i + 0.5) / 32), angle
// i * 2.39996). The glow reads the sprite's alpha at these points scaled by its reach; mirrored in tests/drawer.zig.
const vec2 glowPoints[32] = vec2[32](
    vec2(0.1250000, 0.0000000), vec2(-0.1596450, 0.1462479), vec2(0.0244362, -0.2784383), vec2(0.2012222, 0.2624588),
    vec2(-0.3692676, -0.0653182), vec2(0.3498025, -0.2225157), vec2(-0.1170021, 0.4352419), vec2(-0.2231357, -0.4296341),
    vec2(0.4841151, 0.1767981), vec2(-0.5036411, 0.2078957), vec2(0.2427883, -0.5188245), vec2(0.1794144, 0.5720013),
    vec2(-0.5407570, -0.3133797), vec2(0.6343695, -0.1394644), vec2(-0.3871458, 0.5506751), vec2(-0.0894397, -0.6901996),
    vec2(0.5490718, 0.4627583), vec2(-0.7388785, 0.0305549), vec2(0.5389551, -0.5363323), vec2(-0.0360582, 0.7797915),
    vec2(-0.5128175, -0.6145268), vec2(0.8123596, 0.1093018), vec2(-0.6883106, 0.4789086), vec2(0.1880861, -0.8360614),
    vec2(0.4350333, 0.7591911), vec2(-0.8504484, -0.2713162), vec2(0.8261024, -0.3816803), vec2(-0.3578882, 0.8551556),
    vec2(-0.3194073, -0.8880338), vec2(0.8499086, 0.4466882), vec2(-0.9440346, 0.2488445), vec2(0.5365958, -0.8345298));

// Whether the crack pattern shows at a sprite-space texel position (in texels from the region's centre) at this damage.
bool crackAt(vec2 local, float damage) {
    ivec2 size = textureSize(auxTexture, 0);
    ivec2 cell = ivec2(floor(local));
    ivec2 wrapped = ((cell % size) + size) % size;
    return texelFetch(auxTexture, wrapped, 0).r > 1.0 - damage;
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
        // parts take the share they really have, so the glow follows the shape and is never a round halo. A covered pixel
        // needs no glow and reads nothing.
        float core = max(p0.y, 0.0);
        float reach = core + max(p0.z, 0.0);
        if (c.a < 1.0 && reach > 0.0) {
            vec2 at = materialTexel();
            float share = 0.0;
            for (int i = 0; i < 32; i++)
                share += materialAlphaAt(at + glowPoints[i] * reach);
            share /= 32.0;
            float x = min(core / reach, 0.999);
            float edgeShare = max((acos(x) - x * sqrt(1.0 - x * x)) / 3.14159265, 0.02);
            float glow = smoothstep(0.0, 1.0, share / edgeShare);
            float oa = p1.a * glow * t;
            c = c + vec4(p1.rgb * oa, oa) * (1.0 - c.a);
        }
    } else if (kind == 8) {
        // Cracks from a tiling pattern in the aux texture, drawn only where the sprite is. The pattern is read in the
        // sprite's own texels, its centre on the region's centre, moved by (p0.y, p0.z). A pattern value v shows once the
        // damage p0.x is above 1 - v. The edge colour fills the pixel one texel right and down of a crack.
        vec2 local = materialTexel() - (region.xy + region.zw) * 0.5 + vec2(textureSize(auxTexture, 0)) * 0.5 + p0.yz;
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
