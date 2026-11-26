#version 450
#extension GL_GOOGLE_include_directive : require
// Ground fog: the fragment. The mesh is only as fine as its grid, so the fog's shape is recomputed per pixel with four taps one texel
// apart: a smooth normal for the shading and a smooth layer depth for the opacity. The opacity is a fake volume: the length of the view
// ray between the fog's surface and the scene behind it (the scene's depth, kept by its pass), shaped so that the fog thins to nothing
// at its top. The fog is lit like a rough surface (a wrapped Lambert of the sun with its cascaded shadow plus the ambient, SHADOW)
// mixed with its own colour by `lighting`. Output is encoded like the scene's (misc.x).
layout(location=0) in vec3 v_world;
layout(location=0) out vec4 out_color;
layout(set=2,binding=0) uniform sampler2D t_noise;
layout(set=2,binding=1) uniform sampler2D t_disturb;
layout(set=2,binding=2) uniform sampler2D t_depth;
#ifdef SHADOW
layout(set=2,binding=3) uniform sampler2DShadow t_shadow;
layout(set=2,binding=4,std430) readonly buffer Lit { uvec4 lit[]; };
#endif
#define GFOG_UBO_SET 3
#include "ground-fog.glsl"

#ifdef SHADOW
vec4 ld(uint i) { return uintBitsToFloat(lit[i]); }

float shadowSlice(uint slice, vec3 world) {
    uint at = lit_info.y + slice * 6u;
    vec4 clip = ld(at) * world.x + ld(at + 1u) * world.y + ld(at + 2u) * world.z + ld(at + 3u);
    vec3 ndc = clip.xyz / clip.w;
    vec2 uv = vec2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
    if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0 || ndc.z < 0.0 || ndc.z > 1.0) return 1.0;
    vec4 rect = ld(at + 4u);
    vec2 inset = 2.0 / rect.zw;
    uv = clamp(uv, inset, 1.0 - inset);
    vec2 base = (rect.xy + uv * rect.zw) * shadow_bias.zw;
    float sum = 0.0;
    sum += texture(t_shadow, vec3(base + vec2(-0.75, -0.25) * shadow_bias.zw, ndc.z));
    sum += texture(t_shadow, vec3(base + vec2(0.25, -0.75) * shadow_bias.zw, ndc.z));
    sum += texture(t_shadow, vec3(base + vec2(0.75, 0.25) * shadow_bias.zw, ndc.z));
    sum += texture(t_shadow, vec3(base + vec2(-0.25, 0.75) * shadow_bias.zw, ndc.z));
    return sum * 0.25;
}

// The sun's shadow on a point of the fog's surface (pbr.frag's `sunShadow`, four taps): the cascade of its view depth, faded to lit
// past the last.
float sunShadowAt(vec3 world, vec3 n, float n_dot_l, float depth) {
    int count = int(sun_shadow.x);
    if (count == 0) return 1.0;
    int c = 0;
    while (c < count - 1 && depth > splits[c]) ++c;
    vec4 p = ld(lit_info.y + uint(c) * 6u + 5u);
    float sin_theta = sqrt(max(1.0 - n_dot_l * n_dot_l, 0.0));
    vec3 receiver = world + n * (shadow_bias.x * p.x * sin_theta) + sun.xyz * (shadow_bias.y * p.x);
    float lit_amount = shadowSlice(uint(c), receiver);
    float fade = clamp((depth - sun_shadow.y) / max(sun_shadow.z - sun_shadow.y, 1e-4), 0.0, 1.0);
    return mix(lit_amount, 1.0, fade);
}
#endif

#ifdef FX
// pbr.frag's light falloff (the windowed inverse square, softened by `core`) and spot cone for the light at fx_lights[3 * i].
float fxAtten(int i, vec3 to_light, float core) {
    vec4 a = fx_lights[i * 3];
    vec4 b = fx_lights[i * 3 + 1];
    vec4 c = fx_lights[i * 3 + 2];
    float dist2 = dot(to_light, to_light);
    float ratio = dist2 * a.w * a.w;
    float window = clamp(1.0 - ratio * ratio, 0.0, 1.0);
    float atten = window * window / (dist2 + core);
    if (c.w > 0.0) {
        float cone = clamp(dot(-to_light, c.xyz) * inversesqrt(max(dist2, 1e-8)) * c.w + b.w, 0.0, 1.0);
        atten *= cone * cone;
    }
    return atten;
}
#endif

float viewDepth(float z) {
    return (z * clip_map.w - clip_map.y) / (clip_map.x - z * clip_map.z);
}

vec3 encodeOut(vec3 c) {
    if (shading.w > 1.5) return pow(max(c, vec3(0.0)), vec3(1.0 / 2.2));
    if (shading.w > 0.5) {
        c = clamp(c, 0.0, 1.0);
        return mix(c * 12.92, 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055, step(0.0031308, c));
    }
    return c;
}

void main() {
    float e = grid.z / grid.w;
    vec2 xz = v_world.xz;
    float d0 = fogDepth(xz + vec2(e, 0.0));
    float d1 = fogDepth(xz - vec2(e, 0.0));
    float d2 = fogDepth(xz + vec2(0.0, e));
    float d3 = fogDepth(xz - vec2(0.0, e));
    float layer = (d0 + d1 + d2 + d3) * 0.25;
    float hx = clamp(d0 - d1, -4.0 * e, 4.0 * e);
    float hz = clamp(d2 - d3, -4.0 * e, 4.0 * e);
    vec3 n = normalize(vec3(-hx, 2.0 * e, -hz));

    // The scene behind the fog, along the view ray.
    bool ortho = eye.w > 0.5;
    vec3 to_frag = v_world - eye.xyz;
    float frag_dist = ortho ? viewDepth(gl_FragCoord.z) : length(to_frag);
    vec3 dir = ortho ? fwd.xyz : to_frag / max(frag_dist, 1e-4);
    float scene_depth = viewDepth(texture(t_depth, gl_FragCoord.xy / screen.xy).r);
    float frag_depth = viewDepth(gl_FragCoord.z);
    float ray_len = max(scene_depth - frag_depth, 0.0) / max(dot(dir, fwd.xyz), 1e-4);

    // Density goes from 0 at the fog top to full at the base, so crests seen from the side fade soft; looking straight down it is the
    // same total as a uniform slab.
    float descent = max(-dir.y, 0.02);
    float slab = max(layer, 0.001);
    float t_base = slab / descent;
    float thickness = ray_len <= t_base ? ray_len * ray_len * descent / slab : ray_len;
    float alpha = (1.0 - exp(-thickness * tint.a)) * smoothstep(0.0, max(shading.y, 1e-3), layer) * smoothstep(0.0, max(shading.z, 1e-3), frag_dist);
    if (alpha < 0.002) discard;

    vec3 sun_light = vec3(0.0);
    if (sun.w > 0.5) {
        float n_dot_l = dot(n, sun.xyz);
        float shadow = 1.0;
#ifdef SHADOW
        if (screen.z > 0.5) shadow = sunShadowAt(v_world, n, clamp(n_dot_l, 0.0, 1.0), frag_depth);
#endif
        // Godot's diffuse_lambert_wrap at the fog's roughness of 1: (n.l + 1) / 4 (the light's pi cancels the BRDF's 1 / pi), so the
        // fog never goes black on its far side and a crest facing the sun gets half the light a plain Lambert surface would.
        sun_light = sun_color.rgb * (clamp(n_dot_l, -1.0, 1.0) + 1.0) * 0.25 * shadow;
    }
    vec3 ambient = mix(ground.rgb, sky.rgb, n.y * 0.5 + 0.5);
    vec3 c = tint.rgb * shading.x * (sun_light + ambient) + tint.rgb * (1.0 - shading.x);
#ifdef FX
    int n_lights = min(int(fx_phase.z), 16);
    if (n_lights > 0) {
        // The lights near the fog (the top few of the scene's, chosen on the CPU): a wrapped Lambert on the surface like the sun's, and an
        // in-scatter glow evaluated inside the column with a softer core so a lantern does not hot-spot. Unshadowed.
        vec3 diffuse = vec3(0.0);
        vec3 glow = vec3(0.0);
        vec3 inside = vec3(v_world.x, look.y + 0.02 + fx_light.z * layer, v_world.z);
        for (int i = 0; i < n_lights; ++i) {
            vec3 colour = fx_lights[i * 3 + 1].rgb;
            vec3 lp = fx_lights[i * 3].xyz;
            if (fx_light.x > 0.0) {
                vec3 to_light = lp - v_world;
                float atten = fxAtten(i, to_light, 0.0625);
                float l_dot = dot(n, to_light) * inversesqrt(max(dot(to_light, to_light), 1e-8));
                diffuse += colour * atten * (clamp(l_dot, -1.0, 1.0) + 1.0) * 0.25;
            }
            if (fx_light.y > 0.0) glow += colour * fxAtten(i, lp - inside, max(fx_light.w, 1e-3));
        }
        vec3 albedo = mix(vec3(1.0), tint.rgb / max(max(tint.r, max(tint.g, tint.b)), 1e-4), 0.5);
        vec3 scatter = albedo * glow * fx_light.y;
        if (fx_phase.w > 0.0) {
            scatter = clamp(scatter, vec3(0.0), vec3(1e20));
            float peak = max(scatter.r, max(scatter.g, scatter.b));
            scatter *= fx_phase.w / max(fx_phase.w + peak, 1e-6);
        }
        c += tint.rgb * shading.x * fx_light.x * diffuse + scatter;
    }
#endif
    if (dfog.color.w > 0.0) c = mix(c, dfog.color.rgb, classicFogFactor(dfog, v_world));
    out_color = vec4(encodeOut(c), alpha);
}
