#version 450
#extension GL_GOOGLE_include_directive : require
#include "classic-fog.glsl"
// Metal-rough PBR fragment stage: the glTF 2.0 specification's metallic-roughness BRDF (Appendix B: Lambert diffuse
// weighted by 1 - F, GGX normal distribution, height-correlated Smith visibility, Schlick Fresnel) under one directional
// light, with a flat or hemispheric ambient. The ambient specular uses the analytic environment BRDF fit of
// B. Karis, "Physically Based Shading on Mobile" (2014). Variants: ALPHA_MASK discards below the cutoff, ALPHA_BLEND
// writes the base alpha, neither forces alpha 1. Output is linear radiance; `misc.x` selects sRGB encoding and clamp.
// LIGHTS (the pbr-lit* variants, docs/3d.md "Lights and shadows") adds the clustered point and spot lights, the cascaded sun
// shadow and the shadowed lights: one storage buffer per scene holds the light list, the shadow slices (view-projection,
// atlas rect, bias) and the cluster grid; one comparison sampler reads the shadow atlas. Without LIGHTS the shader is the
// sun and the ambient only. FOG (the pbr-fog* and pbr-lit-fog* variants, docs/3d.md "Volumetric fog") applies the integrated fog
// volume to the shaded colour, in linear radiance before the output encoding: colour * transmittance + in-scattered light.
// The classic distance fog (docs/3d.md "Distance fog") is a uniform of every variant, not a variant: it mixes the shaded colour with one
// flat colour by the distance, per pixel or from the vertex stage, after the volumetric fog.
// AO multiplies the screen-space ambient occlusion into the ambient and indirect term, never the direct sun or point lights.
layout(location=0) in vec3 v_world;
layout(location=1) in vec3 v_normal;
layout(location=2) in vec4 v_tangent;
layout(location=3) in vec2 v_uv;
layout(location=4) in vec4 v_color;
layout(location=5) flat in vec2 v_override;
layout(location=6) flat in vec3 v_emissive;
layout(location=7) in float v_cfog;
layout(location=0) out vec4 out_color;
layout(set=2,binding=0) uniform sampler2D t_base;
layout(set=2,binding=1) uniform sampler2D t_mr;
layout(set=2,binding=2) uniform sampler2D t_normal;
layout(set=2,binding=3) uniform sampler2D t_occlusion;
layout(set=2,binding=4) uniform sampler2D t_emissive;
layout(set=3,binding=0,std140) uniform Scene {
    vec4 sun_dir;    // xyz: unit vector towards the light, w: 1 when the sun is on
    vec4 sun_color;  // rgb: colour * intensity (1 lights a white diffuse surface to 1)
    vec4 sky;        // rgb: ambient from above (the flat ambient is sky = ground)
    vec4 ground;     // rgb: ambient from below
    vec4 camera;     // xyz: camera position, or the unit vector towards an orthographic camera; w: 1 when orthographic
    vec4 misc;       // x: 1 encodes the output as sRGB, 2 as unclamped gamma 2.2
#ifdef LIGHTS
    uvec4 lit_info;  // absolute vec4 offsets into lit[]: x: the scene's lights, y: shadow slices, z: cluster cells, w: cluster indices
    vec4 grid;       // x, y, z: cluster counts, w: 1 when the projection is orthographic
    vec4 depth_map;  // x: near, y: far, z: slice scale (perspective: nz / ln(far / near), orthographic: nz / (far - near)), w: light count
    vec4 view_z;     // the view depth of a world point is dot(view_z.xyz, p) + view_z.w
    vec4 screen;     // xy: the viewport origin in target pixels, zw: clusters per pixel
    vec4 sun_shadow; // x: cascade count (0: none), y: fade start depth, z: fade end depth
    vec4 splits;     // the far view depth of each cascade
    vec4 shadow_bias; // x: normal offset in texels, y: offset toward the light in texels, zw: 1 / atlas size
#endif
    ClassicFog cfog; // last, so its offset follows the lit fields (docs/3d.md "Distance fog")
};
// AO (the pbr-*-ao* variants, docs/3d.md "Ambient occlusion") multiplies the screen-space ambient occlusion into the ambient term
// only: the sampler sits behind the variant's other samplers and the light buffer behind it.
#ifdef LIGHTS
layout(set=2,binding=5) uniform sampler2DShadow t_shadow;
#ifdef FOG
layout(set=2,binding=6) uniform sampler3D t_fog;
#ifdef AO
layout(set=2,binding=7) uniform sampler2D t_ao;
layout(set=2,binding=8,std430) readonly buffer Lit { uvec4 lit[]; };
#else
layout(set=2,binding=7,std430) readonly buffer Lit { uvec4 lit[]; };
#endif
#else
#ifdef AO
layout(set=2,binding=6) uniform sampler2D t_ao;
layout(set=2,binding=7,std430) readonly buffer Lit { uvec4 lit[]; };
#else
layout(set=2,binding=6,std430) readonly buffer Lit { uvec4 lit[]; };
#endif
#endif
#elif defined(FOG)
layout(set=2,binding=5) uniform sampler3D t_fog;
#ifdef AO
layout(set=2,binding=6) uniform sampler2D t_ao;
#endif
#elif defined(AO)
layout(set=2,binding=5) uniform sampler2D t_ao;
#endif
layout(set=3,binding=1,std140) uniform Material {
    vec4 base_color;
    vec4 emissive;   // rgb factor, w: occlusion strength
    vec4 params;     // metallic, roughness, normal scale, alpha cutoff
    uvec4 flags;     // x: bit 0 normal map, bit 1 base colour is sRGB, bit 2 emissive is sRGB
};
#ifdef FOG
// The integrated fog volume (docs/3d.md "Volumetric fog"): a view-aligned grid over the viewport, one texel per column and
// slice, holding the in-scattered radiance (rgb) and the transmittance (a) from the camera to the middle of the slice.
layout(set=3,binding=2,std140) uniform FogApply {
    vec4 fog_screen; // xy: the viewport origin in target pixels, zw: 1 / its size
    vec4 fog_depth;  // view depth d of a fragment with depth z: d = (x - y * z) / (z' * z - w), x, y, z', w = fog_depth
    vec4 fog_slice;  // x: 1 when orthographic, y: the volume's near depth, z: slice scale (orthographic: N / (far - near), else N / ln(far / near)), w: N
};

// The fog between the camera and this fragment: rgb the in-scattered radiance, a the transmittance.
vec4 fogAt() {
    float z = gl_FragCoord.z;
    float d = (fog_depth.x - fog_depth.y * z) / (fog_depth.z * z - fog_depth.w);
    float s = fog_slice.x > 0.5 ? (d - fog_slice.y) * fog_slice.z : log(max(d, fog_slice.y) / fog_slice.y) * fog_slice.z;
    vec2 uv = (gl_FragCoord.xy - fog_screen.xy) * fog_screen.zw;
    vec4 v = textureLod(t_fog, vec3(uv, clamp(s / fog_slice.w, 0.0, 1.0)), 0.0);
    // The first texel holds the middle of the first slice: fade in over its half so a fragment at the near plane sees no fog.
    float f = clamp(s * 2.0, 0.0, 1.0);
    return vec4(v.rgb * f, mix(1.0, v.a, f));
}
#endif

const float PI = 3.14159265359;

vec3 srgbToLinear(vec3 c) {
    return mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(0.04045, c));
}

vec3 linearToSrgb(vec3 c) {
    c = clamp(c, 0.0, 1.0);
    return mix(c * 12.92, 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055, step(0.0031308, c));
}

vec3 ambientAt(vec3 d) {
    return mix(ground.rgb, sky.rgb, d.y * 0.5 + 0.5);
}

vec3 envBrdf(vec3 f0, float roughness, float n_dot_v) {
    const vec4 c0 = vec4(-1.0, -0.0275, -0.572, 0.022);
    const vec4 c1 = vec4(1.0, 0.0425, 1.04, -0.04);
    vec4 r = roughness * c0 + c1;
    float a004 = min(r.x * r.x, exp2(-9.28 * n_dot_v)) * r.x + r.y;
    vec2 ab = vec2(-1.04, 1.04) * a004 + r.zw;
    return f0 * ab.x + ab.y;
}

#ifdef LIGHTS
// One light's diffuse and specular on the surface: `l` points to the light, `light_color` is its radiance scale (the sun's
// intensity, or a point light's intensity times its falloff and shadow); 1 lights a white diffuse surface facing it to 1.
vec3 surfaceLight(vec3 l, vec3 light_color, vec3 n, vec3 v, vec3 f0, vec3 diffuse_color, float a2, float n_dot_v) {
    vec3 h = normalize(l + v);
    float n_dot_l = clamp(dot(n, l), 0.0, 1.0);
    float n_dot_h = clamp(dot(n, h), 0.0, 1.0);
    float v_dot_h = clamp(dot(v, h), 0.0, 1.0);
    vec3 fresnel = f0 + (1.0 - f0) * pow(1.0 - v_dot_h, 5.0);
    float d_denom = n_dot_h * n_dot_h * (a2 - 1.0) + 1.0;
    float distribution = a2 / (PI * d_denom * d_denom);
    float visibility = 0.5 / max(n_dot_l * sqrt(n_dot_v * n_dot_v * (1.0 - a2) + a2) + n_dot_v * sqrt(n_dot_l * n_dot_l * (1.0 - a2) + a2), 1e-5);
    vec3 specular = fresnel * distribution * visibility;
    vec3 diffuse = (1.0 - fresnel) * diffuse_color / PI;
    return (diffuse + specular) * light_color * PI * n_dot_l;
}

vec4 ld(uint i) { return uintBitsToFloat(lit[i]); }

// Compares `world` (already offset for the bias) with the depth of shadow slice `slice`; 1 lit, 0 in shadow, 1 outside the map.
float shadowSlice(uint slice, vec3 world, bool wide) {
    uint at = lit_info.y + slice * 6u;
    vec4 clip = ld(at) * world.x + ld(at + 1u) * world.y + ld(at + 2u) * world.z + ld(at + 3u);
    vec3 ndc = clip.xyz / clip.w;
    vec2 uv = vec2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
    if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0 || ndc.z < 0.0 || ndc.z > 1.0) return 1.0;
    vec4 rect = ld(at + 4u);
    // Keep the taps inside the slice's tile: the neighbouring tile is another light's map.
    vec2 inset = 2.0 / rect.zw;
    uv = clamp(uv, inset, 1.0 - inset);
    vec2 base = (rect.xy + uv * rect.zw) * shadow_bias.zw;
    float lit_sum = 0.0;
    if (wide) {
        for (int y = -1; y <= 1; ++y)
            for (int x = -1; x <= 1; ++x)
                lit_sum += texture(t_shadow, vec3(base + vec2(x, y) * shadow_bias.zw, ndc.z));
        return lit_sum * (1.0 / 9.0);
    }
    lit_sum += texture(t_shadow, vec3(base + vec2(-0.75, -0.25) * shadow_bias.zw, ndc.z));
    lit_sum += texture(t_shadow, vec3(base + vec2(0.25, -0.75) * shadow_bias.zw, ndc.z));
    lit_sum += texture(t_shadow, vec3(base + vec2(0.75, 0.25) * shadow_bias.zw, ndc.z));
    lit_sum += texture(t_shadow, vec3(base + vec2(-0.25, 0.75) * shadow_bias.zw, ndc.z));
    return lit_sum * 0.25;
}

// The receiver is moved along its normal (by texels of the map at that distance) and toward the light before the compare.
vec3 shadowReceiver(uint slice, vec3 world, vec3 n, vec3 l, float n_dot_l, float dist) {
    vec4 p = ld(lit_info.y + slice * 6u + 5u);
    float texel = p.x + p.y * dist;
    float sin_theta = sqrt(max(1.0 - n_dot_l * n_dot_l, 0.0));
    return world + n * (shadow_bias.x * texel * sin_theta) + l * (shadow_bias.y * texel);
}

float sunShadow(vec3 world, vec3 n, vec3 l, float n_dot_l, float depth) {
    int count = int(sun_shadow.x);
    if (count == 0) return 1.0;
    int c = 0;
    while (c < count - 1 && depth > splits[c]) ++c;
    float lit_amount = shadowSlice(uint(c), shadowReceiver(uint(c), world, n, l, n_dot_l, 0.0), true);
    // Beyond the last cascade's distance the map fades out to lit.
    float fade = clamp((depth - sun_shadow.y) / max(sun_shadow.z - sun_shadow.y, 1e-4), 0.0, 1.0);
    return mix(lit_amount, 1.0, fade);
}

// Point and spot lights of the fragment's cluster. `world` is the fragment, `n` the shading normal.
vec3 clusterLights(vec3 world, vec3 n, vec3 v, vec3 f0, vec3 diffuse_color, float a2, float n_dot_v, float depth) {
    vec3 sum = vec3(0.0);
    uint nx = uint(grid.x);
    uint ny = uint(grid.y);
    float slice = grid.w > 0.5 ? (depth - depth_map.x) * depth_map.z : log(max(depth, depth_map.x) / depth_map.x) * depth_map.z;
    uint k = uint(clamp(slice, 0.0, grid.z - 1.0));
    uint i = uint(clamp((gl_FragCoord.x - screen.x) * screen.z, 0.0, grid.x - 1.0));
    uint j = uint(clamp((gl_FragCoord.y - screen.y) * screen.w, 0.0, grid.y - 1.0));
    // A NaN depth or position must not index past the cell table (a cell is a 32-bit word of the light buffer).
    uint cell = min((k * ny + j) * nx + i, uint(grid.x * grid.y * grid.z) - 1u);
    uint entry = lit[lit_info.z + (cell >> 2u)][cell & 3u];
    uint count = min(entry & 255u, 48u);
    uint first = entry >> 8u;
    for (uint e = 0u; e < count; ++e) {
        uint at = first + e;
        uint li = lit[lit_info.w + (at >> 2u)][at & 3u];
        uint rec = lit_info.x + li * 4u;
        vec4 a = ld(rec);        // xyz: position, w: 1 / range
        vec4 b = ld(rec + 1u);   // rgb: colour * intensity, w: 1 for a spot
        vec4 c = ld(rec + 2u);   // xyz: spot axis, w: spot scale
        vec4 d = ld(rec + 3u);   // x: spot offset, y: first shadow slice or -1
        vec3 to_light = a.xyz - world;
        float dist2 = dot(to_light, to_light);
        float ratio = dist2 * a.w * a.w;
        float window = clamp(1.0 - ratio * ratio, 0.0, 1.0);
        float atten = window * window / (dist2 + 0.0625);
        if (b.w > 0.5) {
            float cone = clamp(dot(-to_light, c.xyz) * inversesqrt(max(dist2, 1e-8)) * c.w + d.x, 0.0, 1.0);
            atten *= cone * cone;
        }
        if (atten <= 0.0) continue;
        float dist = sqrt(dist2);
        vec3 l = to_light / max(dist, 1e-4);
        float n_dot_l = dot(n, l);
        if (n_dot_l <= 0.0) continue;
        if (d.y >= 0.0) {
            uint slice_id = uint(d.y);
            if (b.w < 0.5) {
                // A point light: the cube face is the one of the dominant axis of the light-to-fragment direction.
                vec3 m = -to_light;
                vec3 am = abs(m);
                uint face = am.x >= am.y && am.x >= am.z ? (m.x >= 0.0 ? 0u : 1u) : (am.y >= am.z ? (m.y >= 0.0 ? 2u : 3u) : (m.z >= 0.0 ? 4u : 5u));
                slice_id += face;
            }
            atten *= shadowSlice(slice_id, shadowReceiver(slice_id, world, n, l, n_dot_l, dist), false);
        }
        sum += surfaceLight(l, b.rgb * atten, n, v, f0, diffuse_color, a2, n_dot_v);
    }
    return sum;
}
#endif

void main() {
    vec4 base = texture(t_base, v_uv);
    if ((flags.x & 2u) != 0u) base.rgb = srgbToLinear(base.rgb);
    base *= base_color * v_color;
    float alpha = base.a;
#if defined(ALPHA_MASK)
    if (alpha < params.w) discard;
    alpha = 1.0;
#elif !defined(ALPHA_BLEND)
    alpha = 1.0;
#endif

    // The shading frame of the face seen: a back face of a double-sided material flips the normal, the tangent and the
    // bitangent together (glTF's rule), so a normal map's bumps keep their handedness on the inside.
    vec3 n = normalize(v_normal);
    if ((flags.x & 1u) != 0u) {
        vec3 t = normalize(v_tangent.xyz);
        t = normalize(t - n * dot(n, t));
        vec3 b = cross(n, t) * v_tangent.w;
        if (!gl_FrontFacing) {
            n = -n;
            t = -t;
            b = -b;
        }
        vec3 tn = texture(t_normal, v_uv).xyz * 2.0 - 1.0;
        tn.xy *= params.z;
        n = normalize(mat3(t, b, n) * tn);
    } else if (!gl_FrontFacing) {
        n = -n;
    }
    vec3 v = camera.w > 0.5 ? camera.xyz : normalize(camera.xyz - v_world);

    vec4 mr = texture(t_mr, v_uv);
    float metallic = v_override.x >= 0.0 ? v_override.x : mr.b * params.x;
    float roughness = v_override.y >= 0.0 ? v_override.y : mr.g * params.y;
    metallic = clamp(metallic, 0.0, 1.0);
    roughness = clamp(roughness, 0.045, 1.0);
    float ao = 1.0 + emissive.w * (texture(t_occlusion, v_uv).r - 1.0);
#ifdef AO
    // The screen-space occlusion texture covers the whole target: its texel is the fragment's.
    ao *= texture(t_ao, gl_FragCoord.xy / vec2(textureSize(t_ao, 0))).r;
#endif
    vec3 glow = texture(t_emissive, v_uv).rgb;
    if ((flags.x & 4u) != 0u) glow = srgbToLinear(glow);
    glow = glow * emissive.rgb + v_emissive;

    vec3 f0 = mix(vec3(0.04), base.rgb, metallic);
    vec3 diffuse_color = base.rgb * (1.0 - metallic);
    float a = roughness * roughness;
    float a2 = a * a;
    float n_dot_v = max(dot(n, v), 1e-4);
    vec3 color = vec3(0.0);
#ifdef LIGHTS
    float depth = dot(view_z.xyz, v_world) + view_z.w;
#endif
    if (sun_dir.w > 0.5) {
#ifdef LIGHTS
        float sun_n_dot_l = clamp(dot(n, sun_dir.xyz), 0.0, 1.0);
        float sun_lit = sunShadow(v_world, n, sun_dir.xyz, sun_n_dot_l, depth);
        color += surfaceLight(sun_dir.xyz, sun_color.rgb * sun_lit, n, v, f0, diffuse_color, a2, n_dot_v);
#else
        vec3 l = sun_dir.xyz;
        vec3 h = normalize(l + v);
        float n_dot_l = clamp(dot(n, l), 0.0, 1.0);
        float n_dot_h = clamp(dot(n, h), 0.0, 1.0);
        float v_dot_h = clamp(dot(v, h), 0.0, 1.0);
        vec3 fresnel = f0 + (1.0 - f0) * pow(1.0 - v_dot_h, 5.0);
        float d_denom = n_dot_h * n_dot_h * (a2 - 1.0) + 1.0;
        float distribution = a2 / (PI * d_denom * d_denom);
        float visibility = 0.5 / max(n_dot_l * sqrt(n_dot_v * n_dot_v * (1.0 - a2) + a2) + n_dot_v * sqrt(n_dot_l * n_dot_l * (1.0 - a2) + a2), 1e-5);
        vec3 specular = fresnel * distribution * visibility;
        vec3 diffuse = (1.0 - fresnel) * diffuse_color / PI;
        color += (diffuse + specular) * sun_color.rgb * PI * n_dot_l;
#endif
    }
#ifdef LIGHTS
    color += clusterLights(v_world, n, v, f0, diffuse_color, a2, n_dot_v, depth);
#endif
    vec3 r = reflect(-v, n);
    vec3 env = ambientAt(normalize(mix(r, n, a)));
    color += (ambientAt(n) * diffuse_color + env * envBrdf(f0, roughness, n_dot_v)) * ao;
    color += glow;
#ifdef FOG
    {
        vec4 fg = fogAt();
        color = color * fg.a + fg.rgb;
    }
#endif
    // Classic distance fog goes last: after the lighting, the occlusion and the volumetric fog, as one flat mix.
    if (cfog.color.w > 0.0) {
        float cf = cfog.mode.y > 0.5 ? v_cfog : classicFogFactor(cfog, v_world);
        color = mix(color, cfog.color.rgb, cf);
    }
    // 1: sRGB, clamped (an 8-bit target). 2: gamma 2.2 unclamped (an RGBA16F target: the post composite decodes with 2.2 and
    // tonemaps, so a lit highlight above 1 survives).
    if (misc.x > 1.5) color = pow(max(color, vec3(0.0)), vec3(1.0 / 2.2));
    else if (misc.x > 0.5) color = linearToSrgb(color);
    out_color = vec4(color, alpha);
}
