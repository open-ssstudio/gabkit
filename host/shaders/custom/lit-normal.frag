#version 450
#extension GL_GOOGLE_include_directive : require
#include "material.glsl"
// The normal-mapped sprite material of the 2D lighting milestone (docs/host.md, "2D lighting"), built the way a game's own
// material is. The world is lit by the light target (a flat multiply); this material adds the per-pixel part. It shades by
// the *ratio* of the normal-aware light to the flat light, so a pixel with a flat normal is unchanged and the multiply
// onto the world then lights it as usual:
//     ratio = (ambient + sum(w_i * max(N.L_i, 0) / L_i.z)) / (ambient + sum(w_i)),   w_i = weight * (1 - d / radius)^falloff
// L_i is the direction to light i with a height of half its radius. Parameters (lighting.NormalLights): three lights as
// (x, y, radius + falloff / 16, weight) in world-target pixels (the radius in whole pixels, the falloff in quarter steps,
// both packed in z so each light keeps its own), then shape = (unused, ambient weight, normal strength, unused). The
// normal map is the material's second texture, read with the sprite's own uv (same size and layout as the sprite's
// texture; non-array textures), +Y up the image like OpenGL; it is bound nearest.
layout(set=3,binding=0,std140) uniform Params { vec4 light0; vec4 light1; vec4 light2; vec4 shape; };

void lightTerm(vec4 light, vec3 n, vec2 at, inout float num, inout float den) {
    float radius = max(floor(light.z), 1.0);
    float falloff = fract(light.z) * 16.0;
    vec2 d = light.xy - at;
    float t = 1.0 - length(d) / radius;
    if (t <= 0.0 || light.w <= 0.0) return;
    float w = light.w * exp2(falloff * log2(t));
    vec3 l = normalize(vec3(d.x, -d.y, 0.5 * radius));
    num += w * max(dot(n, l), 0.0) / l.z;
    den += w;
}

void main() {
    vec4 c = materialSource();
    vec3 n = texture(auxTexture, texcoord).xyz * 2.0 - 1.0;
    n = normalize(mix(vec3(0.0, 0.0, 1.0), n, shape.z));
    float num = shape.y;
    float den = shape.y;
    vec2 at = gl_FragCoord.xy;
    lightTerm(light0, n, at, num, den);
    lightTerm(light1, n, at, num, den);
    lightTerm(light2, n, at, num, den);
    float k = den > 0.0 ? num / den : 1.0;
    c.rgb *= clamp(k, 0.0, 2.0);
    pixel = materialResult(c);
}
