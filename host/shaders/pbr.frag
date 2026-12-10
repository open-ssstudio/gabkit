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
// SLIM (the pbr-lit-slim* variants, with LIGHTS) is the lit shader for a scene with no shadow maps and no rain: it leaves out the sun's and
// the lights' shadow lookups and the wet block, which such a scene never runs (the sun's shadow factor is 1, a light's shadow slice is -1,
// `wet.x` is 0), so the image is the same and the compiler need not keep that code's registers. The Scene and Material blocks, the samplers and the
// varyings stay declared as in the full variant, so one set of bindings serves both.
// WET (with SLIM) keeps the wet block: the slim shader for a scene with rain and no shadow maps. DRY is SLIM without it.
#if defined(SLIM) && !defined(WET)
#define DRY
#define SLIM_WIDEN 0.0
#else
#define SLIM_WIDEN (wet2.y * puddle_w)
#endif
layout(location=0) in vec3 v_world;
// Every varying but the world position and the UV is mediump (RelaxedPrecision): the vertex stage writes them as half floats, which cuts
// the tile-based GPU's varying traffic by about 40% (104 to 62 bytes a vertex). The world position feeds the lighting distance, shadow and cluster lookups and stays highp; so does the
// UV, which is a texture coordinate that tiles far past 1.
layout(location=1) in mediump vec3 v_normal;
layout(location=2) in mediump vec4 v_tangent;
layout(location=3) in vec2 v_uv;
layout(location=4) in mediump vec4 v_color;
layout(location=5) flat in mediump vec2 v_override;
layout(location=6) flat in mediump vec3 v_emissive;
layout(location=7) in mediump float v_cfog;
layout(location=8) flat in mediump vec4 v_flash;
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
    vec4 sun_shadow; // x: cascade count (0: none), y: fade start depth, z: fade end depth, w: shadow lift (1 - the sun's shadow strength)
    vec4 splits;     // the far view depth of each cascade
    vec4 shadow_bias; // x: normal offset in texels, y: offset toward the light in texels, zw: 1 / atlas size
    vec4 wet;        // x: wetness 0 to 1 (0: the wet path is off and the shading is untouched), y: puddle cover, z: puddle noise scale (1 / m), w: ripple strength
    vec4 wet2;       // x: the puddles' sky reflection boost, y: a light's glint radius (m), z: the clock (s), w: ripple density (the rain's intensity)
    vec4 wet_map;    // xy: the rain occlusion map's window centre (x, z), z: 1 / its side (m), w: 1 when the map holds
    vec4 wet_map2;   // x: the map's top (the world y of stored depth 1), y: its depth range (m), z: footstep ripples used
    vec4 wet_stamp[8]; // xy: a footstep ripple's place (x, z), z: its age (s), w: its strength
    vec4 wet_pool[4];  // xy: a pool the game placed (x, z), z: its radius (m); used up to wet_map2.w
    vec4 wet3;       // x: 1 for the cheap wetness (darker and glossier only: no map lookup, puddles, ripples or glints), 0 for the full one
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
layout(set=2,binding=8) uniform sampler2D t_rain;
layout(set=2,binding=9,std430) readonly buffer Lit { uvec4 lit[]; };
#else
layout(set=2,binding=7) uniform sampler2D t_rain;
layout(set=2,binding=8,std430) readonly buffer Lit { uvec4 lit[]; };
#endif
#else
#ifdef AO
layout(set=2,binding=6) uniform sampler2D t_ao;
layout(set=2,binding=7) uniform sampler2D t_rain;
layout(set=2,binding=8,std430) readonly buffer Lit { uvec4 lit[]; };
#else
layout(set=2,binding=6) uniform sampler2D t_rain;
layout(set=2,binding=7,std430) readonly buffer Lit { uvec4 lit[]; };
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
    uvec4 flags;     // x: bit 0 normal map, bit 1 base colour is sRGB, bit 2 emissive is sRGB, bit 3 metal-roughness map, bit 4 occlusion map, bit 5 emissive map, bit 6 flat primitive (the facet normal replaces the vertex normal)
#ifdef LIGHTS
    vec4 wet_params; // x: porosity (how much of the rain's darkening the material takes; 1 default)
#endif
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

// One light's diffuse and specular on the surface: `l` points to the light, `n_dot_l` is clamp(dot(n, l), 0, 1), `light_color` is its radiance scale
// (the sun's intensity, or a point light's intensity times its falloff and shadow); 1 lights a white diffuse surface facing it to 1.
// The glTF BRDF times pi: Lambert's 1/pi and the GGX distribution's 1/pi cancel against the light's pi, so neither is written.
vec3 surfaceLight(vec3 l, float n_dot_l, vec3 light_color, vec3 n, vec3 v, mediump vec3 f0, mediump vec3 diffuse_color, float a2, float n_dot_v) {
    vec3 h = normalize(l + v);
    float n_dot_h = clamp(dot(n, h), 0.0, 1.0);
    float m = 1.0 - clamp(dot(v, h), 0.0, 1.0);
    float m2 = m * m;
    vec3 fresnel = f0 + (1.0 - f0) * (m2 * m2 * m);
    float d_denom = n_dot_h * n_dot_h * (a2 - 1.0) + 1.0;
    float visibility = 0.5 / max(n_dot_l * sqrt(n_dot_v * n_dot_v * (1.0 - a2) + a2) + n_dot_v * sqrt(n_dot_l * n_dot_l * (1.0 - a2) + a2), 1e-5);
    // diffuse * (1 - fresnel) + specular * fresnel
    return mix(diffuse_color, vec3(a2 * visibility / (d_denom * d_denom)), fresnel) * light_color * n_dot_l;
}

#ifdef LIGHTS
#ifndef DRY
// Rain (G3-5b, docs/3d.md "Rain (G3-5b)"): wetness, puddles and ripples. Everything below runs only when `wet.x > 0`, so a scene
// without rain shades exactly as it did.
uint wetHash(uint x) {
    x ^= x >> 16;
    x *= 0x7feb352du;
    x ^= x >> 15;
    x *= 0x846ca68bu;
    x ^= x >> 16;
    return x;
}

float wetUnit(uint h) { return float(h >> 8) * (1.0 / 16777216.0); }

float wetCell(ivec2 c) { return wetUnit(wetHash(uint(c.x) * 0x9E3779B1u + wetHash(uint(c.y) + 0x7F4A7C15u))); }

float valueNoise(vec2 p) {
    vec2 i = floor(p);
    vec2 f = fract(p);
    vec2 u = f * f * (3.0 - 2.0 * f);
    ivec2 c = ivec2(i);
    return mix(mix(wetCell(c), wetCell(c + ivec2(1, 0)), u.x), mix(wetCell(c + ivec2(0, 1)), wetCell(c + ivec2(1, 1)), u.x), u.y);
}

// The ground's puddle noise in 0..1, in world space so a puddle stays where it is.
float puddleNoise(vec2 p) {
    return 0.5 * valueNoise(p) + 0.3 * valueNoise(p * 2.03 + vec2(17.0, 5.0)) + 0.2 * valueNoise(p * 4.11 + vec2(3.0, 29.0));
}

// How far inside a puddle the ground point `p` is, in noise units (0 at the edge, negative outside): the world noise against a threshold
// that falls as the wetness rises and shifts with a low-frequency patch term (so puddles gather in places and vary in size), and the
// pools the game placed, each an irregular disc.
float puddleDepth(vec2 p, float cover) {
    float patch_v = valueNoise(p * wet.z * 0.3 + vec2(5.3, 9.1));
    float thr = mix(0.85, 0.42, cover) + (0.5 - patch_v) * 0.2;
    float d = puddleNoise(p * wet.z) - thr;
    int pools = int(wet_map2.w);
    for (int i = 0; i < 4; ++i) {
        if (i >= pools) break;
        vec4 q = wet_pool[i];
        float r = max(q.z, 0.01);
        float edge = r * (0.8 + 0.4 * valueNoise(p * 1.7 + q.xy));
        d = max(d, 0.6 * (edge - length(p - q.xy)) / r);
    }
    return d;
}

// 1 where rain reaches the surface point `p` (normal `n`), 0 under an occluder of the rain map: the point is compared with the
// highest occluder over it, four taps blended. A wall is read one step out from its face, where the open air is, and the underside of
// a thin awning (a face looking down) is read below it, where it is dry, not at its own height, which is the occluder's top.
float rainExposure(vec3 p0, vec3 n) {
    if (wet_map.w < 0.5) return 1.0;
    vec3 p = vec3(p0.x, p0.y + min(n.y, 0.0) * 0.35, p0.z);
    vec2 xz = p.xz + n.xz * 0.35;
    vec2 q = (xz - wet_map.xy) * wet_map.z + 0.5;
    if (q.x < 0.0 || q.x > 1.0 || q.y < 0.0 || q.y > 1.0) return 1.0;
    vec2 size = vec2(textureSize(t_rain, 0));
    vec2 t = q * size - 0.5;
    vec2 f = fract(t);
    vec2 px = 1.0 / size;
    vec2 b = (floor(t) + 0.5) * px;
    vec4 h = vec4(textureLod(t_rain, b, 0.0).r, textureLod(t_rain, b + vec2(px.x, 0.0), 0.0).r,
                  textureLod(t_rain, b + vec2(0.0, px.y), 0.0).r, textureLod(t_rain, b + px, 0.0).r);
    vec4 top = wet_map2.x - (1.0 - h) * wet_map2.y;
    vec4 e = vec4(smoothstep(-0.25, -0.02, p.y - top.x), smoothstep(-0.25, -0.02, p.y - top.y),
                  smoothstep(-0.25, -0.02, p.y - top.z), smoothstep(-0.25, -0.02, p.y - top.w));
    return mix(mix(e.x, e.y, f.x), mix(e.z, e.w, f.x), f.y);
}

// The slope of the water's surface from the rain's rings and the footsteps' (dh/dx, dh/dz): two layers of rings on a hashed grid,
// each cell holding one ring that expands to 0.3 of the cell and fades, and the stamps' rings.
vec2 rippleSlope(vec2 p) {
    vec2 g = vec2(0.0);
    for (int layer = 0; layer < 2; ++layer) {
        float cs = layer == 0 ? 0.9 : 1.37;
        vec2 q = p / cs + (layer == 0 ? vec2(0.0) : vec2(37.2, 11.9));
        vec2 local = fract(q);
        uint hh = wetHash(uint(ivec2(floor(q)).x) * 0x9E3779B1u + wetHash(uint(ivec2(floor(q)).y) + 0x7F4A7C15u * uint(layer + 1)));
        uint h1 = wetHash(hh + 1u);
        uint h2 = wetHash(hh + 2u);
        uint h3 = wetHash(hh + 3u);
        // The rain's intensity decides how many cells ring.
        if (wetUnit(h3) > wet2.w) continue;
        vec2 centre = 0.35 + 0.3 * vec2(wetUnit(hh), wetUnit(h1));
        float period = 0.8 + 0.6 * wetUnit(h2);
        float age = fract(wet2.z / period + wetUnit(wetHash(h3 + 7u)));
        vec2 d = (local - centre) * cs;
        float dist = length(d);
        float x = dist - age * 0.3 * cs;
        float amp = (1.0 - age) * (1.0 - age);
        float tilt = amp * exp(-x * x / 0.0012) * sin(x * 70.0) * 0.5;
        g += d / max(dist, 1e-4) * tilt;
    }
    for (int i = 0; i < 8; ++i) {
        if (float(i) >= wet_map2.z) break;
        vec4 s = wet_stamp[i];
        vec2 d = p - s.xy;
        float dist = length(d);
        float x = dist - s.z * 1.6;
        float tilt = s.w * exp(-s.z * 2.2) * exp(-x * x / 0.004) * sin(x * 55.0) * 0.7;
        g += d / max(dist, 1e-4) * tilt;
    }
    return g * wet.w;
}

#endif
vec4 ld(uint i) { return uintBitsToFloat(lit[i]); }
#ifndef SLIM

// Compares `world` (already offset for the bias) with the depth of shadow slice `slice`; 1 lit, 0 in shadow, 1 outside the map.
float shadowSlice(uint slice, vec3 world, bool wide) {
    uint at = lit_info.y + slice * 6u;
    vec4 clip = ld(at) * world.x + ld(at + 1u) * world.y + ld(at + 2u) * world.z + ld(at + 3u);
    vec3 ndc = clip.xyz / clip.w;
    vec2 uv = vec2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
    if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0 || ndc.z < 0.0 || ndc.z > 1.0) return 1.0;
    // The tile's size now and its origin when the tap position is known, so the rect is never live as a whole.
    vec2 size = ld(at + 4u).zw;
    // Keep the taps inside the slice's tile: the neighbouring tile is another light's map.
    vec2 inset = 2.0 / size;
    uv = clamp(uv, inset, 1.0 - inset);
    vec2 base = (ld(at + 4u).xy + uv * size) * shadow_bias.zw;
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
    return mix(mix(lit_amount, 1.0, fade), 1.0, sun_shadow.w);
}

#endif
// Point and spot lights of the fragment's cluster, added to `sum` (the sun's light so far). `world` is the fragment, `n` the shading normal.
// Mali (docs/3d.md "Mali: register pressure"): a light's record is read a component group at a time, as the light survives each early
// exit, so the loop does not hold four vec4s of record; the colour is read last. Only `f0` and `diffuse_color` are mediump (the light sum is HDR and overflows half floats), and the
// caller adds the ambient, the occlusion and the emissive after the loop so none of them is live across it.
vec3 clusterLights(vec3 sum, vec3 world, vec3 n, vec3 v, mediump vec3 f0, mediump vec3 diffuse_color, float rough_a, float a2, float n_dot_v, float depth, float widen) {
    uint nx = uint(grid.x);
    uint ny = uint(grid.y);
    float slice = grid.w > 0.5 ? (depth - depth_map.x) * depth_map.z : log(max(depth, depth_map.x) / depth_map.x) * depth_map.z;
    uint k = uint(clamp(slice, 0.0, grid.z - 1.0));
    uint i = uint(clamp((gl_FragCoord.x - screen.x) * screen.z, 0.0, grid.x - 1.0));
    uint j = uint(clamp((gl_FragCoord.y - screen.y) * screen.w, 0.0, grid.y - 1.0));
    // A NaN depth or position must not index past the cell table (a cell is a 32-bit word of the light buffer).
    uint cell = min((k * ny + j) * nx + i, uint(grid.x * grid.y * grid.z) - 1u);
    uint entry = lit[lit_info.z + (cell >> 2u)][cell & 3u];
    uint last = (entry >> 8u) + min(entry & 255u, 48u);
    for (uint at = entry >> 8u; at < last; ++at) {
        uint li = lit[lit_info.w + (at >> 2u)][at & 3u];
        uint rec = lit_info.x + li * 4u;
        vec4 a = ld(rec);        // xyz: position, w: 1 / range
        vec3 to_light = a.xyz - world;
        float dist2 = dot(to_light, to_light);
        float ratio = dist2 * a.w * a.w;
        float window = clamp(1.0 - ratio * ratio, 0.0, 1.0);
        if (window <= 0.0) continue;
        float atten = window * window / (dist2 + 0.0625);
        bool spot = uintBitsToFloat(lit[rec + 1u].w) > 0.5;
        if (spot) {                                         // axis and scale, offset
#ifdef SLIM
            // Read as components, not through a vec4: the vec4 stays live beside the light vector and sets the slim loop's register peak.
            float cone = clamp(dot(-to_light, uintBitsToFloat(lit[rec + 2u].xyz)) * inversesqrt(max(dist2, 1e-8)) * uintBitsToFloat(lit[rec + 2u].w) + uintBitsToFloat(lit[rec + 3u].x), 0.0, 1.0);
#else
            vec4 c = ld(rec + 2u);
            float cone = clamp(dot(-to_light, c.xyz) * inversesqrt(max(dist2, 1e-8)) * c.w + uintBitsToFloat(lit[rec + 3u].x), 0.0, 1.0);
#endif
            atten *= cone * cone;
        }
        if (atten <= 0.0) continue;
        float dist = sqrt(dist2);
        vec3 l = to_light / max(dist, 1e-4);
        float n_dot_l = dot(n, l);
        if (n_dot_l <= 0.0) continue;
#ifndef SLIM
        float shadow_at = uintBitsToFloat(lit[rec + 3u].y);   // the first shadow slice, or -1
        if (shadow_at >= 0.0) {
            uint slice_id = uint(shadow_at);
            if (!spot) {
                // A point light: the cube face is the one of the dominant axis of the light-to-fragment direction.
                vec3 m = -to_light;
                vec3 am = abs(m);
                uint face = am.x >= am.y && am.x >= am.z ? (m.x >= 0.0 ? 0u : 1u) : (am.y >= am.z ? (m.y >= 0.0 ? 2u : 3u) : (m.z >= 0.0 ? 4u : 5u));
                slice_id += face;
            }
            atten *= mix(shadowSlice(slice_id, shadowReceiver(slice_id, world, n, l, n_dot_l, dist), false), 1.0, uintBitsToFloat(lit[rec + 3u].z));
        }
#endif
        // A mirror-like puddle: a light is a lantern of some size, not a point, so the lobe widens with the light's angular radius.
        float a2l = a2;
#ifndef DRY
        if (widen > 0.0) {
            float aw = min(rough_a + widen / (2.0 * max(dist, 0.3)), 1.0);
            a2l = aw * aw;
        }
#endif
        sum += surfaceLight(l, min(n_dot_l, 1.0), ld(rec + 1u).rgb * atten, n, v, f0, diffuse_color, a2l, n_dot_v);
    }
    return sum;
}
#endif

void main() {
    vec4 base = texture(t_base, v_uv);
    if ((flags.x & 2u) != 0u) base.rgb = srgbToLinear(base.rgb);
    base *= base_color * v_color;
    float alpha = base.a;
    // A flat primitive's facet vector, taken before a cutout's discard: the derivatives of a pixel in a quad with a discarded
    // neighbour are undefined (a uniform branch: every pixel of the draw takes it together).
    vec3 facet = vec3(0.0);
    if ((flags.x & 64u) != 0u) facet = cross(dFdx(v_world), dFdy(v_world));
#if defined(ALPHA_MASK)
    if (alpha < params.w) discard;
    alpha = 1.0;
#elif !defined(ALPHA_BLEND)
    alpha = 1.0;
#endif

    // The shading frame of the face seen: a back face of a double-sided material flips the normal, the tangent and the
    // bitangent together (glTF's rule), so a normal map's bumps keep their handedness on the inside.
    vec3 n = normalize(v_normal);
    if ((flags.x & 64u) != 0u) {
        // A flat primitive (GKMS version 3, no split corners): the facet normal from the screen-space derivatives of the world position,
        // turned to face the viewer, so neither a back face nor a flipped screen axis needs another rule. It has no normal map.
        if (dot(facet, facet) > 0.0) n = normalize(facet); // a sliver without area keeps the vertex normal
        if (dot(n, camera.w > 0.5 ? camera.xyz : camera.xyz - v_world) < 0.0) n = -n;
    } else if ((flags.x & 1u) != 0u) {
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

    // A map the material lacks is skipped (one uniform branch, no tap): the stand-in is white, so the values below are what its sample gave.
    vec4 mr = vec4(1.0);
    if ((flags.x & 8u) != 0u) mr = texture(t_mr, v_uv);
    float metallic = v_override.x >= 0.0 ? v_override.x : mr.b * params.x;
    float roughness = v_override.y >= 0.0 ? v_override.y : mr.g * params.y;
    metallic = clamp(metallic, 0.0, 1.0);
    roughness = clamp(roughness, 0.045, 1.0);
#ifdef LIGHTS
#ifdef DRY
    const float spec_boost = 1.0;
#else
    float spec_boost = 1.0;
    float puddle_w = 0.0;
    if (wet.x > 0.0) {
        // The geometric normal of the face seen decides what rain does to the surface; the normal map does not.
        vec3 ng = n;
        if ((flags.x & 64u) == 0u) {
            ng = normalize(v_normal);
            if (!gl_FrontFacing) ng = -ng;
        }
        if (wet3.x > 0.5) {
            // The cheap wetness (Wet3d.quality = .cheap, the low and medium presets): the same darkening, gloss and specular as the full path
            // on an unsheltered surface, and nothing else, so the phone pays no noise, ripples, map lookups or lights' glint widening.
            float wc = wet.x * mix(0.5, 1.0, clamp(ng.y, 0.0, 1.0));
            base.rgb *= 1.0 - 0.5 * wc * wet_params.x;
            roughness = mix(roughness, max(roughness * 0.4, 0.07), wc * 0.9);
            spec_boost = 1.0 + 0.6 * wc;
        } else {
        float expo = rainExposure(v_world, ng);
        float w = wet.x * expo * mix(0.5, 1.0, clamp(ng.y, 0.0, 1.0));
        // Wet: darker albedo (by the material's porosity), a glossier surface and a stronger specular.
        base.rgb *= 1.0 - 0.5 * w * wet_params.x;
        roughness = mix(roughness, max(roughness * 0.4, 0.07), w * 0.9);
        spec_boost = 1.0 + 0.6 * w;
        // Puddles on flat, exposed ground: where a world-space noise passes a threshold that falls as the wetness rises.
        // Puddles form on the ground only (the volume's floor, which is the map's top less its range), not on a roof or a crate's lid.
        float flat_ground = smoothstep(0.88, 0.985, ng.y) * expo * (1.0 - smoothstep(0.15, 0.5, v_world.y - (wet_map2.x - wet_map2.y)));
        float rim = 0.0;
        if (flat_ground > 0.0) {
            float cover = wet.y * smoothstep(0.35, 1.0, wet.x);
            float depth_in = puddleDepth(v_world.xz, cover);
            puddle_w = smoothstep(0.0, 0.09, depth_in) * flat_ground;
            // The water's edge catches the sky at a grazing angle: a thin bright rim where the puddle begins.
            rim = smoothstep(0.0, 0.02, depth_in) * (1.0 - smoothstep(0.02, 0.1, depth_in)) * flat_ground;
        }
        if (puddle_w > 0.0) {
            vec2 slope = rippleSlope(v_world.xz);
            vec3 flat_n = normalize(vec3(-slope.x, 1.0, -slope.y));
            n = normalize(mix(n, flat_n, puddle_w));
            // Water is dark under what it reflects; a ripple tilts the surface and catches more of the sky.
            base.rgb *= 1.0 - 0.72 * puddle_w;
            roughness = mix(roughness, 0.05, puddle_w);
            metallic = mix(metallic, 0.0, puddle_w);
            spec_boost = mix(spec_boost, wet2.x * (1.0 + 1.5 * rim + 5.0 * min(length(slope), 1.0)), puddle_w);
        }
        }
    }
#endif
#endif
    mediump vec3 f0 = mix(vec3(0.04), base.rgb, metallic);
    mediump vec3 diffuse_color = base.rgb * (1.0 - metallic);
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
#ifdef SLIM
        const float sun_lit = 1.0;
#else
        float sun_lit = sunShadow(v_world, n, sun_dir.xyz, sun_n_dot_l, depth);
#endif
        float a2_sun = a2;
#ifndef DRY
        if (puddle_w > 0.0) {
            float as = min(a + 0.02 * puddle_w, 1.0);
            a2_sun = as * as;
        }
#endif
        color += surfaceLight(sun_dir.xyz, sun_n_dot_l, sun_color.rgb * sun_lit, n, v, f0, diffuse_color, a2_sun, n_dot_v);
#else
        color += surfaceLight(sun_dir.xyz, clamp(dot(n, sun_dir.xyz), 0.0, 1.0), sun_color.rgb, n, v, f0, diffuse_color, a2, n_dot_v);
#endif
    }
#ifdef LIGHTS
    color = clusterLights(color, v_world, n, v, f0, diffuse_color, a, a2, n_dot_v, depth, SLIM_WIDEN);
#endif
    // The occlusion and the emissive are read after the lights: nothing of them is live across the light loop (docs/3d.md "Mali: register pressure").
    float ao = 1.0;
    if ((flags.x & 16u) != 0u) ao += emissive.w * (texture(t_occlusion, v_uv).r - 1.0);
#ifdef AO
    // The screen-space occlusion texture covers the whole target: its texel is the fragment's.
    ao *= texture(t_ao, gl_FragCoord.xy / vec2(textureSize(t_ao, 0))).r;
#endif
    vec3 glow = vec3(1.0);
    if ((flags.x & 32u) != 0u) {
        glow = texture(t_emissive, v_uv).rgb;
        if ((flags.x & 4u) != 0u) glow = srgbToLinear(glow);
    }
    glow = glow * emissive.rgb + v_emissive;
    vec3 r = reflect(-v, n);
    vec3 env = ambientAt(normalize(mix(r, n, a)));
#ifdef LIGHTS
    color += (ambientAt(n) * diffuse_color + env * envBrdf(f0, roughness, n_dot_v) * spec_boost) * ao;
#else
    color += (ambientAt(n) * diffuse_color + env * envBrdf(f0, roughness, n_dot_v)) * ao;
#endif
    color += glow;
    // The colour flash (Instance.flash, linear): after the lighting and the emissive, before the fogs. A zero amount skips it.
    if (v_flash.a > 0.0) color = mix(color, v_flash.rgb, v_flash.a);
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
