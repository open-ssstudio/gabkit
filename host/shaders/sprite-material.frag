#version 450
#extension GL_GOOGLE_include_directive : require
#include "material.glsl"
// The built-in materials, one shader switched by a kind (the MaterialId): 1 flash, 2 tint, 3 outline, 4 dissolve,
// 5 palette, 6 grayscale. Outline is the heaviest kind: 8 texel fetches per ring, up to 4 rings. Parameters (docs/host.md, "Sprite materials"):
//   p0.x base amount, added to the instance weight; p0.y, p0.z kind-specific (palette: row); p0.w kind
//   p1   colour (flash rgb, tint rgba, outline rgba, dissolve edge rgba)
layout(set=3,binding=0,std140) uniform Material { vec4 p0; vec4 p1; vec4 p2; vec4 p3; };

// Integer hash: exact on the CPU, so a test reproduces the pattern bit for bit.
float noiseAt(ivec2 cell) {
    uint h = uint(cell.x) * 374761393u + uint(cell.y) * 668265263u;
    h = (h ^ (h >> 13)) * 1274126177u;
    h ^= h >> 16;
    return float(h & 255u) / 256.0;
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
    }
    pixel = materialResult(c);
}
