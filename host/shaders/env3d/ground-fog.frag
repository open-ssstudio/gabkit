#version 450
#extension GL_GOOGLE_include_directive : require
// Ground fog: the fragment. The fog's shape (a smooth layer depth for the opacity, a smooth normal for the shading) comes from the vertex
// stage, which evaluates it with four taps one texel apart and lets the rasteriser interpolate it (with a disturbance texture or carvers the
// carve is applied per pixel). The MOTION variants bake it all into a world-space target instead (see BAKE below).
// The opacity is a fake volume: the length of the view ray between the fog's surface and the scene behind it (the scene's depth, kept by
// its pass), shaped so that the fog thins to nothing at its top. The fog is lit like a rough surface (a wrapped Lambert of the sun with its cascaded shadow plus the ambient, SHADOW)
// mixed with its own colour by `lighting`. Output is encoded like the scene's (misc.x).
#ifdef MOTION
// The MOTION fog is baked (ground-fog-baked.frag draws it): this shader, built with BAKE, evaluates its shape and lighting once per texel of
// a world-space target instead of once per pixel.
#ifndef BAKE
#error MOTION is only built with BAKE
#endif
#define MOTION_NORMAL
layout(location=1) out vec4 out_color; // the lit colour, before the scene's distance fog and the output encoding
layout(location=0) out vec4 out_shape; // x: layer depth, y: density, z: floor fade (0: no fog)
layout(set=2,binding=0) uniform sampler2D t_noise;
layout(set=2,binding=1) uniform sampler2D t_disturb;
layout(set=2,binding=2) uniform sampler2D t_detail;
#ifdef SHADOW
layout(set=2,binding=3) uniform sampler2DShadow t_shadow;
layout(set=2,binding=4,std430) readonly buffer Lit { uvec4 lit[]; };
#endif
#else
layout(location=0) in vec3 v_world;
layout(location=1) in vec4 v_shape;
layout(location=2) in float v_carved;
layout(location=0) out vec4 out_color;
layout(set=2,binding=0) uniform sampler2D t_noise;
layout(set=2,binding=1) uniform sampler2D t_disturb;
layout(set=2,binding=2) uniform sampler2D t_depth;
layout(set=2,binding=3) uniform sampler2D t_detail;
#ifdef SHADOW
layout(set=2,binding=4) uniform sampler2DShadow t_shadow;
layout(set=2,binding=5,std430) readonly buffer Lit { uvec4 lit[]; };
#endif
#endif
#define GFOG_UBO_SET 3
#include "ground-fog.glsl"

#ifdef SHADOW
vec4 ld(uint i) { return uintBitsToFloat(lit[i]); }
#ifndef SHAFTS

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
#endif

#ifdef FX
// pbr.frag's light falloff (the windowed inverse square, softened by `core`) and spot cone for the light at fx_lights[3 * i].
float fxAtten(int i, vec3 to_light, float core, float bowl_core, out float bowl) {
    vec4 a = fx_lights[i * 3];
    vec4 b = fx_lights[i * 3 + 1];
    vec4 c = fx_lights[i * 3 + 2];
    float dist2 = dot(to_light, to_light);
    float ratio = dist2 * a.w * a.w;
    // The window is 0 from the range on: both terms are 0 there, so skip the rest.
    bowl = 0.0;
    if (ratio >= 1.0) return 0.0;
    float window = 1.0 - ratio * ratio;
    float falloff = window * window;
    float atten = core > 0.0 ? falloff / (dist2 + core) : 0.0;
    bowl = bowl_core > 0.0 ? falloff / (dist2 + bowl_core) : 0.0;
    if (c.w > 0.0) {
        float cone = clamp(dot(-to_light, c.xyz) * inversesqrt(max(dist2, 1e-8)) * c.w + b.w, 0.0, 1.0);
        atten *= cone * cone;
        bowl *= cone * cone;
    }
    return atten;
}
#endif

#ifdef SHAFTS
const int shaft_steps = 6;

// Same reversed-Z comparison and slice record as the froxel inject. The inset keeps jitter and filtering inside a tile.
float shaftShadow(uint slice, vec3 world, uint taps) {
    uint at = lit_info.y + slice * 6u;
    vec4 clip = ld(at) * world.x + ld(at + 1u) * world.y + ld(at + 2u) * world.z + ld(at + 3u);
    if (clip.w <= 1e-6) return 1.0;
    vec3 ndc = clip.xyz / clip.w;
    vec2 uv = vec2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
    if (any(lessThan(uv, vec2(0.0))) || any(greaterThan(uv, vec2(1.0))) || ndc.z < 0.0 || ndc.z > 1.0) return 1.0;
    vec4 rect = ld(at + 4u);
    vec2 inset = 2.0 / max(rect.zw, vec2(4.0));
    vec2 base = (rect.xy + clamp(uv, inset, 1.0 - inset) * rect.zw) * shadow_bias.zw;
    if (taps == 1u) return textureLod(t_shadow, vec3(base, ndc.z), 0.0);
    // Opposite pairs keep the centroid fixed. Rotate the pattern with the frame's Halton offsets.
    vec2 axis = (shaft_jitter.yz - 0.5) * 0.6 + vec2(0.7, 0.2);
    vec2 cross_axis = vec2(-axis.y, axis.x);
    float sum = textureLod(t_shadow, vec3(base + axis * shadow_bias.zw, ndc.z), 0.0)
              + textureLod(t_shadow, vec3(base - axis * shadow_bias.zw, ndc.z), 0.0);
    if (taps == 3u) sum += textureLod(t_shadow, vec3(base, ndc.z), 0.0);
    if (taps == 4u) {
        sum += textureLod(t_shadow, vec3(base + cross_axis * shadow_bias.zw, ndc.z), 0.0)
             + textureLod(t_shadow, vec3(base - cross_axis * shadow_bias.zw, ndc.z), 0.0);
    }
    return sum / float(taps);
}

float sampleSunShadow(vec3 world, float depth, int count, uint taps) {
    int c = 0;
    while (c < count - 1 && depth > splits[c]) ++c;
    float fade = clamp((depth - sun_shadow.y) / max(sun_shadow.z - sun_shadow.y, 1e-4), 0.0, 1.0);
    return mix(shaftShadow(uint(c), world, taps), 1.0, fade);
}

uint localShaftSlice(int i, bool spot, vec3 to_light) {
    uint slice = uint(shaft_slices[i]);
    if (spot) return slice;
    vec3 m = -to_light;
    vec3 am = abs(m);
    uint face = am.x >= am.y && am.x >= am.z ? (m.x >= 0.0 ? 0u : 1u)
        : (am.y >= am.z ? (m.y >= 0.0 ? 2u : 3u) : (m.z >= 0.0 ? 4u : 5u));
    return slice + face;
}

vec3 sampleLocalShaft(int i, vec3 world, float core, float bowl_core, uint taps, out vec3 bowl) {
    bowl = vec3(0.0);
    vec4 a = shaft_lights[i * 3];
    vec3 to_light = a.xyz - world;
    float dist2 = dot(to_light, to_light);
    float ratio = dist2 * a.w * a.w;
    if (ratio >= 1.0) return vec3(0.0);
    vec4 b = shaft_lights[i * 3 + 1];
    vec4 c = shaft_lights[i * 3 + 2];
    float cone = 1.0;
    if (c.w > 0.0) {
        cone = clamp(dot(-to_light, c.xyz) * inversesqrt(max(dist2, 1e-8)) * c.w + b.w, 0.0, 1.0);
        if (cone <= 0.0) return vec3(0.0);
    }
    uint slice = localShaftSlice(i, c.w > 0.0, to_light);
    float window = 1.0 - ratio * ratio;
    float atten = window * cone;
    float shadow = shaftShadow(slice, world, taps);
    if (bowl_core > 0.0) bowl = b.rgb * (atten * atten / (dist2 + bowl_core) * shadow);
    return b.rgb * (atten * atten / (dist2 + core) * shadow);
}

void marchShafts(vec3 start, vec3 ray, float ray_len, float depth, out float sun_visibility, out vec3 glow, out vec3 bowls) {
    sun_visibility = 1.0;
    glow = vec3(0.0);
    bowls = vec3(0.0);
    int cascades = screen.z > 0.5 ? int(sun_shadow.x) : 0;
    int n = fx_light.y > 0.0 || finish.y > 0.0 ? int(min(shaft_params.x, 4u)) : 0;
    if ((n == 0 && cascades == 0) || ray_len <= 1e-5) return;
    // Leave half a nominal step clear of opaque depth, even at the largest phase.
    float steps = float(shaft_steps);
    float len_step = ray_len * (steps - 0.5) / (steps * steps);
    vec3 step_world = ray * len_step;
    float step_depth = dot(step_world, fwd.xyz);
    float pixel_phase = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715))));
    float phase = fract(shaft_jitter.x + pixel_phase);
    uint taps = clamp(shaft_params.y, 1u, 4u);
    vec3 world = start + step_world * phase;
    float sample_depth = depth + step_depth * phase;
    float weight_sum = float(shaft_steps) * (float(shaft_steps - 1) * 0.5 + phase);
    float core = max(fx_light.w, 1e-3);
    float bowl_core = finish.y > 0.0 ? max(0.15, fx_light.w * 1.6) : 0.0;
    float sun_sum = 0.0;
    for (int step = 0; step < shaft_steps; ++step) {
        float weight = float(step) + phase;
        if (cascades > 0) sun_sum += weight * sampleSunShadow(world, sample_depth, cascades, taps);
        for (int i = 0; i < n; ++i) {
            vec3 bowl;
            glow += weight * sampleLocalShaft(i, world, core, bowl_core, taps, bowl);
            if (bowl_core > 0.0) bowls += weight * bowl;
        }
        world += step_world;
        sample_depth += step_depth;
    }
    if (cascades > 0) sun_visibility = sun_sum / weight_sum;
    glow /= weight_sum;
    if (bowl_core > 0.0) bowls /= weight_sum;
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

// The periodic 3D field in fog_detail.zig: 32 slices, with 64x64 samples and wrapping gutters.
vec3 fieldSlice(vec2 uv, float slice) {
    vec2 tile = vec2(mod(slice, 8.0), floor(slice / 8.0));
    return textureLod(t_detail, (tile * 66.0 + uv) / vec2(528.0, 264.0), 0.0).rgb;
}

vec3 fieldAt(vec2 xy, float z) {
    vec2 uv = fract(xy) * 64.0 + 1.5;
    float slice = fract(z) * 32.0;
    float i = floor(slice);
    return mix(fieldSlice(uv, i), fieldSlice(uv, mod(i + 1.0, 32.0)), slice - i);
}

#ifdef MOTION
vec3 billowAt(vec2 local, float warp) {
    return fieldAt(local * 0.125 + detail_phase.xy, detail_phase.z + dot(local, pixel.zw) + warp);
}

float strandAt(vec2 local, float warp) {
    vec2 axes = vec2(dot(local, ribbon.xy), dot(local, vec2(-ribbon.y, ribbon.x)));
    return fieldAt(axes / vec2(18.0, 4.0) + ribbon.zw, detail_phase.w + dot(axes, pixel.zw) + warp).r;
}

float sliceWarp(vec2 xz) {
    vec2 uv = xz / (8.0 * 1.618034) + vec2(0.1237, 0.3891);
#ifdef FX
    uv += fx_detail_wind_and_carve.xy;
#endif
    return 0.3 * noiseAt(uv);
}

#endif

float ditherAlpha(float alpha) {
    ivec2 cell = (ivec2(gl_FragCoord.xy) + ivec2(pixel.xy)) & 31;
    float threshold = (texelFetch(t_detail, cell, 0).a * 255.0 + 0.5) / 256.0;
    // Stochastic rounding preserves the local mean and leaves fully clear or opaque pixels alone.
    float levels = 24.0;
    float a = alpha * levels;
    return mix(alpha, (floor(a) + step(threshold, fract(a))) / levels, finish.z);
}

#ifdef BAKE
// One texel of the baked fog (docs/3d.md "Ground fog on a tiler"): the shape, the detail and the lighting of the fog at a world position, seen along
// the view direction of its surface point. ground-fog-baked.frag takes the opacity from the layer depth and the density and the colour from the
// lighting, so it makes no noise, detail or shadow tap. What this drops against a per-pixel evaluation is the scene's depth: the shafts march to
// the bottom of the slab, never to an object standing in it.
void main() {
    vec2 xz = bake_rect.xy + gl_FragCoord.xy * bake_map.x;
    vec2 curl = fx_motion.x > 0.0 ? idleCurl(xz) : vec2(0.0);
    vec3 bank;
    vec2 offset_a, offset_b, coverage_xz;
    float weight, profile, amount, disc_edge;
    vec2 amount_slope;
    float layer = fogDepth(xz, curl, bank, offset_a, offset_b, weight, coverage_xz, profile, amount, amount_slope, disc_edge);
    out_color = vec4(0.0);
    out_shape = vec4(0.0);
    if (layer <= 0.0 && (detail.w <= 0.0 || bank.x <= 0.0)) return;
    // The fog's surface as the mesh has it, and the view ray through it.
    float macro_layer = layer;
    vec3 surface = vec3(xz.x, look.y + 0.02 + macro_layer, xz.y);
    bool ortho = eye.w > 0.5;
    vec3 dir = ortho ? fwd.xyz : normalize(surface - eye.xyz);
    float forward_cos = max(dot(dir, fwd.xyz), 1e-4);
    float descent = max(-dir.y, 0.02);
    vec4 clip = view_proj * vec4(surface, 1.0);
    float frag_depth = viewDepth(clip.z / clip.w);

    float density = tint.a;
    float lip = 0.0;
    float lip_crease = 1.0;
    float curl_shade = 1.0;
    if (fx_detail_wind_and_carve.z > 0.0) {
        if (bank.y > 0.0) density *= pow(max(1.0 - bank.y, 0.0), fx_detail_wind_and_carve.z);
        lip = smoothstep(0.025, 0.48, -bank.y);
    }
    float crease = 1.0;
    float streamer = 0.0;
    vec2 billow_slope = vec2(0.0);
    if (any(greaterThan(detail, vec4(0.0)))) {
        vec2 local = xz - grid.xy;
        float cover = clamp(layer / max(look.x, 0.001), 0.0, 1.0);
        float edge = 1.0 - smoothstep(0.28, 0.78, cover);
        edge = max(edge, lip * 0.62);
        bool sample_billows = (cover > 0.0 || (detail.w > 0.0 && bank.x > 0.0)) && (detail.x > 0.0 || detail.y > 0.0);
        // Blend the small idle displacements into a shared detail anchor. Field advection still samples
        // both phases independently, so a strong local flow can wrap without smearing the atlas.
        vec2 idle_a = curl * fx_motion.z;
        vec2 idle_b = curl * fx_motion.w;
        vec2 idle = mix(idle_a, idle_b, weight);
        vec2 detail_a = fx_motion.y > 0.5 ? offset_a - idle_a : vec2(0.0);
        vec2 detail_b = fx_motion.y > 0.5 ? offset_b - idle_b : vec2(0.0);
        vec2 flow_anchor = mix(detail_a, detail_b, weight);
        // Let advected filaments show through the lip while the disturbed fog is still moving.
        float curl_amount = smoothstep(0.035, 0.38, length(flow_anchor));
        edge = max(edge, curl_amount * 0.65);
        bool sample_ribbons = edge > 0.0 && (detail.z > 0.0 || detail.w > 0.0);
        vec2 local_a = local - idle - (weight >= 1.0 ? detail_b : detail_a);
        vec2 local_b = local - idle - detail_b;
        bool blend = weight > 0.0 && weight < 1.0 && any(notEqual(detail_a, detail_b));
        // The low-frequency slice warp is shared across the two phases.
        float warp_a = (sample_billows || sample_ribbons) ? sliceWarp(xz - idle - flow_anchor) : 0.0;
        if (sample_billows) {
            vec3 billow = billowAt(local_a, warp_a);
            if (blend) billow = mix(billow, billowAt(local_b, warp_a), weight);
            float lobe = billow.r;
            // Anchor the broad body to the primary hill while the atlas changes the fine surface.
            if (fx_motion.x > 0.0) lobe = mix(lobe, bank.z, 0.72 * (1.0 - lip));
            float swell = smoothstep(0.17, 0.83, lobe);
            layer *= 1.0 + detail.x * (swell - 0.5) * 1.1;
            density *= 1.0 + detail.x * (swell - 0.5) * 1.35;
            if (detail.y > 0.0) {
                billow_slope = (billow.gb - 0.5) * (9.0 * detail.y * smoothstep(0.0, 0.3, cover));
                crease = 1.0 - detail.y * 0.62 * (1.0 - smoothstep(0.14, 0.64, lobe));
            }
        }
        if (sample_ribbons) {
            float strand = strandAt(local_a, warp_a);
            if (blend) strand = mix(strand, strandAt(local_b, warp_a), weight);
            lip_crease = mix(1.0, 0.68 + 0.5 * smoothstep(0.24, 0.65, strand), lip);
            curl_shade = 1.0 - 0.58 * curl_amount * smoothstep(0.38, 0.68, strand);
            layer *= 1.0 - detail.z * edge * smoothstep(0.36, 0.59, strand);
            streamer = detail.w * clamp(bank.x, 0.0, 1.0) * edge * smoothstep(0.48, 0.78, strand);
            layer += look.x * 0.36 * streamer;
        }
        // Move the effective top along the same ray. The original mesh remains the raster proxy.
        float shift = (macro_layer - layer) / descent * smoothstep(0.02, 0.22, -dir.y);
        surface += dir * shift;
        frag_depth += shift * forward_cos;
    }
    float floor_fade = smoothstep(0.0, max(shading.y, 1e-3), layer);
    if (streamer > 0.0) floor_fade = max(floor_fade, streamer * 0.75);
    out_shape = vec4(layer, density, floor_fade, 0.0);
    if (floor_fade <= 0.0) return;

    if (field.z > 0.0 && profile > 0.0 && disc_edge > 0.0) {
        vec2 uv = (xz - field.xy) * field.zw;
        if (all(greaterThanEqual(uv, vec2(0.0))) && all(lessThanEqual(uv, vec2(1.0)))) {
            amount_slope += disc_edge * fieldFillSlope(uv, bank.y);
        }
    }
    // Span the bilinear noise texels with two taps that share the centre's phase offsets.
    // The product rule adds the independent slope of the carve, pile and disc fade.
    float e = max(grid.z / grid.w, 0.19);
    vec2 dx = vec2(e, 0.0);
    vec2 dz = dx.yx;
    vec2 profiles = vec2(motionProfile(motionHills(xz + dx, offset_a, offset_b, weight), coverage_xz + dx),
                         motionProfile(motionHills(xz + dz, offset_a, offset_b, weight), coverage_xz + dz));
    vec2 rise = look.x * (amount * (profiles - profile) + (profile * e) * amount_slope);
    rise = clamp(rise, -2.0 * e, 2.0 * e);
    vec3 n = normalize(vec3(-rise.x, e, -rise.y));
    if (any(notEqual(billow_slope, vec2(0.0)))) n = normalize(n - vec3(billow_slope.x, 0.0, billow_slope.y));

#ifdef SHAFTS
    float sun_visibility;
    vec3 marched_glow;
    vec3 marched_bowls;
    float slab_exit = max(surface.y - look.y, 0.0) / max(-dir.y, 0.02);
    marchShafts(surface, dir, slab_exit, frag_depth, sun_visibility, marched_glow, marched_bowls);
#endif
    vec3 sun_light = vec3(0.0);
    if (sun.w > 0.5) {
        float n_dot_l = dot(n, sun.xyz);
        float shadow = 1.0;
#ifdef SHAFTS
        shadow = sun_visibility;
#elif defined(SHADOW)
        if (screen.z > 0.5) shadow = sunShadowAt(surface, n, clamp(n_dot_l, 0.0, 1.0), frag_depth);
#endif
        // Godot's diffuse_lambert_wrap at the fog's roughness of 1: (n.l + 1) / 4 (the light's pi cancels the BRDF's 1 / pi), so the
        // fog never goes black on its far side and a crest facing the sun gets half the light a plain Lambert surface would.
        sun_light = sun_color.rgb * (clamp(n_dot_l, -1.0, 1.0) + 1.0) * 0.25 * shadow;
    }
    vec3 ambient = mix(ground.rgb, sky.rgb, n.y * 0.5 + 0.5);
    vec3 c = tint.rgb * shading.x * (sun_light + ambient) + tint.rgb * (1.0 - shading.x);
    if (detail.y > 0.0) c *= crease;
    c *= (1.0 + 0.62 * lip) * lip_crease * curl_shade;
#ifdef FX
    int n_lights = min(int(fx_phase.z), 16);
#ifdef SHAFTS
    if (n_lights > 0 || shaft_params.x > 0u) {
#else
    if (n_lights > 0) {
#endif
        // The lights near the fog (the top few of the scene's, chosen on the CPU): a wrapped Lambert on the surface like the sun's, and an
        // in-scatter glow evaluated inside the column with a softer core so a lantern does not hot-spot. Unshadowed.
        vec3 diffuse = vec3(0.0);
#ifdef SHAFTS
        vec3 glow = marched_glow;
        vec3 bowls = marched_bowls;
#else
        vec3 glow = vec3(0.0);
        vec3 bowls = vec3(0.0);
#endif
        vec3 inside = vec3(surface.x, look.y + 0.02 + fx_light.z * layer, surface.z);
        float bowl_gain = 0.0;
        if (finish.y > 0.0) {
            float rim = smoothstep(0.04, 0.47, bank.y) * (1.0 - smoothstep(0.47, 0.97, bank.y));
            bowl_gain = finish.y * (0.42 + 1.55 * rim);
        }
        float glow_core = fx_light.y > 0.0 ? max(fx_light.w, 1e-3) : 0.0;
        float bowl_core = bowl_gain > 0.0 ? max(0.15, fx_light.w * 1.6) : 0.0;
        for (int i = 0; i < n_lights; ++i) {
            vec3 colour = fx_lights[i * 3 + 1].rgb;
            vec3 lp = fx_lights[i * 3].xyz;
#ifdef SHAFTS
            bool masked = (shaft_params.z & (1u << uint(i))) != 0u;
#endif
            if (fx_light.x > 0.0) {
                vec3 to_light = lp - surface;
                float unused_bowl;
                float atten = fxAtten(i, to_light, 0.0625, 0.0, unused_bowl);
                if (atten > 0.0) {
                    float l_dot = dot(n, to_light) * inversesqrt(max(dot(to_light, to_light), 1e-8));
#ifdef SHAFTS
                    if (masked) {
                        int slot = int((shaft_params.w >> (2u * uint(i))) & 3u);
                        uint slice = localShaftSlice(slot, fx_lights[i * 3 + 2].w > 0.0, to_light);
                        vec4 p = ld(lit_info.y + slice * 6u + 5u);
                        float dist = length(to_light);
                        float texel = p.x + p.y * dist;
                        float cos_theta = clamp(l_dot, 0.0, 1.0);
                        float sin_theta = sqrt(max(1.0 - cos_theta * cos_theta, 0.0));
                        vec3 receiver = surface + n * (shadow_bias.x * texel * sin_theta)
                            + to_light * (shadow_bias.y * texel / max(dist, 1e-4));
                        atten *= shaftShadow(slice, receiver, 1u);
                    }
#endif
                    diffuse += colour * atten * (clamp(l_dot, -1.0, 1.0) + 1.0) * 0.25;
                }
            }
#ifdef SHAFTS
            if (masked) continue;
#endif
            if (glow_core > 0.0 || bowl_core > 0.0) {
                float bowl;
                float atten = fxAtten(i, lp - inside, glow_core, bowl_core, bowl);
                if (glow_core > 0.0) glow += colour * atten;
                if (bowl_core > 0.0) bowls += colour * bowl;
            }
        }
        vec3 albedo = mix(vec3(1.0), tint.rgb / max(max(tint.r, max(tint.g, tint.b)), 1e-4), 0.5);
        vec3 scatter = albedo * glow * fx_light.y;
        if (bowl_gain > 0.0) scatter += albedo * bowls * bowl_gain;
        if (fx_phase.w > 0.0) {
            scatter = clamp(scatter, vec3(0.0), vec3(1e20));
            float peak = max(scatter.r, max(scatter.g, scatter.b));
            scatter *= fx_phase.w / max(fx_phase.w + peak, 1e-6);
        }
        c += tint.rgb * shading.x * fx_light.x * diffuse + scatter;
    }
#endif
    out_color = vec4(c, 0.0);
}
#else
void main() {
    float e = grid.z / grid.w;
    vec2 xz = v_world.xz;
    vec2 bank = vec2(v_shape.w, v_carved);
    float layer = v_shape.x;
    if (pixelCarve()) {
        // The vertex sent the layer depth without the carve: the carve is exact per pixel, so a moving hole does not step across the
        // lattice. At rest (0) it leaves the vertex's value untouched.
        float carved = carveAt(xz);
        float keep = clamp(1.0 - carved, 0.0, 2.0);
        layer *= keep;
        bank = vec2(bank.x * keep, carved);
    }
    if (layer <= 0.0 && (detail.w <= 0.0 || bank.x <= 0.0)) discard;
    vec3 n = normalize(vec3(-v_shape.y, 2.0 * e, -v_shape.z));

    // The scene behind the fog, along the view ray.
    bool ortho = eye.w > 0.5;
    vec3 to_frag = v_world - eye.xyz;
    float frag_dist = ortho ? viewDepth(gl_FragCoord.z) : length(to_frag);
    vec3 dir = ortho ? fwd.xyz : to_frag / max(frag_dist, 1e-4);
    // Empty fragments can already have diverged. The depth texture has one level.
    float scene_depth = viewDepth(textureLod(t_depth, gl_FragCoord.xy / screen.xy, 0.0).r);
    float frag_depth = viewDepth(gl_FragCoord.z);
    float forward_cos = max(dot(dir, fwd.xyz), 1e-4);
    float ray_len = max(scene_depth - frag_depth, 0.0) / forward_cos;

    // Density goes from 0 at the fog top to full at the base, so crests seen from the side fade soft; looking straight down it is the
    // same total as a uniform slab.
    float descent = max(-dir.y, 0.02);
    vec3 surface = v_world;
    float density = tint.a;
    float crease = 1.0;
    float streamer = 0.0;
    if (any(greaterThan(detail, vec4(0.0)))) {
        vec2 local = xz - grid.xy;
        float macro_layer = layer;
        float cover = clamp(layer / max(look.x, 0.001), 0.0, 1.0);
        float edge = 1.0 - smoothstep(0.28, 0.78, cover);
        bool sample_billows = (cover > 0.0 || (detail.w > 0.0 && bank.x > 0.0)) && (detail.x > 0.0 || detail.y > 0.0);
        bool sample_ribbons = edge > 0.0 && (detail.z > 0.0 || detail.w > 0.0);
        // Both planes share a stationary world-space tap with a period of 8 times the golden ratio.
        float slice_warp = (sample_billows || sample_ribbons) ? 0.3 * noiseAt(xz / (8.0 * 1.618034) + vec2(0.1237, 0.3891)) : 0.0;
        if (sample_billows) {
            vec3 billow = fieldAt(local * 0.125 + detail_phase.xy, detail_phase.z + dot(local, pixel.zw) + slice_warp);
            float lobe = smoothstep(0.17, 0.83, billow.r);
            layer *= 1.0 + detail.x * (lobe - 0.5) * 1.1;
            density *= 1.0 + detail.x * (lobe - 0.5) * 1.35;
            if (detail.y > 0.0) {
                n = normalize(n - vec3(billow.g - 0.5, 0.0, billow.b - 0.5) * (9.0 * detail.y * smoothstep(0.0, 0.3, cover)));
                crease = 1.0 - detail.y * 0.62 * (1.0 - smoothstep(0.14, 0.64, billow.r));
            }
        }
        if (sample_ribbons) {
            vec2 axes = vec2(dot(local, ribbon.xy), dot(local, vec2(-ribbon.y, ribbon.x)));
            float strand = fieldAt(axes / vec2(18.0, 4.0) + ribbon.zw, detail_phase.w + dot(axes, pixel.zw) + slice_warp).r;
            layer *= 1.0 - detail.z * edge * smoothstep(0.36, 0.59, strand);
            streamer = detail.w * clamp(bank.x, 0.0, 1.0) * edge * smoothstep(0.48, 0.78, strand);
            layer += look.x * 0.36 * streamer;
        }
        // Move the effective top along the same pixel's ray. The original mesh remains the raster proxy.
        float shift = (macro_layer - layer) / descent * smoothstep(0.02, 0.22, -dir.y);
        surface += dir * shift;
        frag_depth += shift * forward_cos;
        frag_dist = ortho ? frag_depth : max(frag_dist + shift, 0.0);
        ray_len = max(scene_depth - frag_depth, 0.0) / forward_cos;
    }
    float slab = max(layer, 0.001);
    float t_base = slab / descent;
    float thickness = ray_len <= t_base ? ray_len * ray_len * descent / slab : ray_len;
    float floor_fade = smoothstep(0.0, max(shading.y, 1e-3), layer);
    if (streamer > 0.0) floor_fade = max(floor_fade, streamer * 0.75);
    float alpha = (1.0 - exp(-thickness * density)) * floor_fade * smoothstep(0.0, max(shading.z, 1e-3), frag_dist);
    float height_above_floor = surface.y - finish.w + dir.y * ray_len;
    if (finish.x > 0.0 && height_above_floor > 0.002) {
        // Allow a wider transition as perspective depth loses precision.
        float blend_height = ortho ? 0.02 : max(0.02, 0.001 * frag_depth);
        float contact = smoothstep(0.002, 0.002 + blend_height, height_above_floor);
        alpha *= mix(1.0, smoothstep(0.0, finish.x, ray_len), contact);
    }
    if (finish.z > 0.0 && alpha >= 0.002) alpha = ditherAlpha(alpha);
    if (alpha < 0.002) discard;


#ifdef SHAFTS
    float sun_visibility;
    vec3 marched_glow;
    vec3 marched_bowls;
    float slab_exit = max(surface.y - look.y, 0.0) / max(-dir.y, 0.02);
    marchShafts(surface, dir, min(ray_len, slab_exit), frag_depth, sun_visibility, marched_glow, marched_bowls);
#endif
    vec3 sun_light = vec3(0.0);
    if (sun.w > 0.5) {
        float n_dot_l = dot(n, sun.xyz);
        float shadow = 1.0;
#ifdef SHAFTS
        shadow = sun_visibility;
#elif defined(SHADOW)
        if (screen.z > 0.5) shadow = sunShadowAt(surface, n, clamp(n_dot_l, 0.0, 1.0), frag_depth);
#endif
        // Godot's diffuse_lambert_wrap at the fog's roughness of 1: (n.l + 1) / 4 (the light's pi cancels the BRDF's 1 / pi), so the
        // fog never goes black on its far side and a crest facing the sun gets half the light a plain Lambert surface would.
        sun_light = sun_color.rgb * (clamp(n_dot_l, -1.0, 1.0) + 1.0) * 0.25 * shadow;
    }
    vec3 ambient = mix(ground.rgb, sky.rgb, n.y * 0.5 + 0.5);
    vec3 c = tint.rgb * shading.x * (sun_light + ambient) + tint.rgb * (1.0 - shading.x);
    if (detail.y > 0.0) c *= crease;
#ifdef FX
    int n_lights = min(int(fx_phase.z), 16);
#ifdef SHAFTS
    if (n_lights > 0 || shaft_params.x > 0u) {
#else
    if (n_lights > 0) {
#endif
        // The lights near the fog (the top few of the scene's, chosen on the CPU): a wrapped Lambert on the surface like the sun's, and an
        // in-scatter glow evaluated inside the column with a softer core so a lantern does not hot-spot. Unshadowed.
        vec3 diffuse = vec3(0.0);
#ifdef SHAFTS
        vec3 glow = marched_glow;
        vec3 bowls = marched_bowls;
#else
        vec3 glow = vec3(0.0);
        vec3 bowls = vec3(0.0);
#endif
        vec3 inside = vec3(surface.x, look.y + 0.02 + fx_light.z * layer, surface.z);
        float bowl_gain = 0.0;
        if (finish.y > 0.0) {
            float rim = smoothstep(0.04, 0.47, bank.y) * (1.0 - smoothstep(0.47, 0.97, bank.y));
            bowl_gain = finish.y * (0.42 + 1.55 * rim);
        }
        float glow_core = fx_light.y > 0.0 ? max(fx_light.w, 1e-3) : 0.0;
        float bowl_core = bowl_gain > 0.0 ? max(0.15, fx_light.w * 1.6) : 0.0;
        for (int i = 0; i < n_lights; ++i) {
            vec3 colour = fx_lights[i * 3 + 1].rgb;
            vec3 lp = fx_lights[i * 3].xyz;
#ifdef SHAFTS
            bool masked = (shaft_params.z & (1u << uint(i))) != 0u;
#endif
            if (fx_light.x > 0.0) {
                vec3 to_light = lp - surface;
                float unused_bowl;
                float atten = fxAtten(i, to_light, 0.0625, 0.0, unused_bowl);
                if (atten > 0.0) {
                    float l_dot = dot(n, to_light) * inversesqrt(max(dot(to_light, to_light), 1e-8));
#ifdef SHAFTS
                    if (masked) {
                        int slot = int((shaft_params.w >> (2u * uint(i))) & 3u);
                        uint slice = localShaftSlice(slot, fx_lights[i * 3 + 2].w > 0.0, to_light);
                        vec4 p = ld(lit_info.y + slice * 6u + 5u);
                        float dist = length(to_light);
                        float texel = p.x + p.y * dist;
                        float cos_theta = clamp(l_dot, 0.0, 1.0);
                        float sin_theta = sqrt(max(1.0 - cos_theta * cos_theta, 0.0));
                        vec3 receiver = surface + n * (shadow_bias.x * texel * sin_theta)
                            + to_light * (shadow_bias.y * texel / max(dist, 1e-4));
                        atten *= shaftShadow(slice, receiver, 1u);
                    }
#endif
                    diffuse += colour * atten * (clamp(l_dot, -1.0, 1.0) + 1.0) * 0.25;
                }
            }
#ifdef SHAFTS
            if (masked) continue;
#endif
            if (glow_core > 0.0 || bowl_core > 0.0) {
                float bowl;
                float atten = fxAtten(i, lp - inside, glow_core, bowl_core, bowl);
                if (glow_core > 0.0) glow += colour * atten;
                if (bowl_core > 0.0) bowls += colour * bowl;
            }
        }
        vec3 albedo = mix(vec3(1.0), tint.rgb / max(max(tint.r, max(tint.g, tint.b)), 1e-4), 0.5);
        vec3 scatter = albedo * glow * fx_light.y;
        if (bowl_gain > 0.0) scatter += albedo * bowls * bowl_gain;
        if (fx_phase.w > 0.0) {
            scatter = clamp(scatter, vec3(0.0), vec3(1e20));
            float peak = max(scatter.r, max(scatter.g, scatter.b));
            scatter *= fx_phase.w / max(fx_phase.w + peak, 1e-6);
        }
        c += tint.rgb * shading.x * fx_light.x * diffuse + scatter;
    }
#endif
    if (dfog.color.w > 0.0) c = mix(c, dfog.color.rgb, classicFogFactor(dfog, surface));
    out_color = vec4(encodeOut(c), alpha);
}
#endif
