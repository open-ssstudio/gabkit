// Ground fog (docs/3d.md "Ground fog (G3-4d)"), shared by ground-fog.vert and ground-fog.frag: the fog's height field. Ported from
// OrdinaryCicada's "Cheap Interactive Ground Fog" (CC0): two scrolling samples of a seamless noise texture make the hills, a slow
// coverage noise thins them out, the disc's edge fades them, and a disturbance (the carved amount: a texture a simulation feeds,
// or the static carvers) pushes them down. The including shader declares t_noise (set 0 / 2, binding 0), t_disturb (binding 1)
// and defines GFOG_UBO_SET (the uniform block's set) before the include, which declares the `Fog` block.
#include "classic-fog.glsl"

layout(set=GFOG_UBO_SET,binding=0,std140) uniform Fog {
    mat4 view_proj;
    vec4 grid;       // xy: the mesh centre (snapped to a texel), z: its size in metres, w: quads per side
    vec4 look;       // x: fog height, y: base world Y, z: hill scale, w: coverage scale
    vec4 drift;      // xy: the hills' offset in noise-uv, zw: the second layer's
    vec4 cover;      // xy: the coverage offset in noise-uv, z: cutoff, w: softness
    vec4 disc;       // xy: the player (the disc's centre), z: radius, w: edge softness
    vec4 tint;       // rgb: fog colour (linear), a: density
    vec4 shading;    // x: lighting, y: ground softness, z: camera fade, w: output encoding (0 linear, 1 sRGB, 2 gamma 2.2)
    vec4 eye;        // xyz: the camera, or the unit vector towards an orthographic one; w: 1 when orthographic
    vec4 fwd;        // xyz: the camera's forward axis, w: 1 when the draw is indexed over (quads + 1)^2 unique vertices, 0 for 6 vertices a quad
    vec4 clip_map;   // clip z = x * d + y and clip w = z * d + w at view depth d
    vec4 screen;     // xy: the target's size in pixels, z: 1 when the sun shadow is on, w: carver count
    vec4 sun;        // xyz: unit vector towards the sun, w: 1 when it is on
    vec4 sun_color;
    vec4 sky;
    vec4 ground;
    vec4 field;      // the disturbance texture's world rect: xy: min x and z, zw: 1 / size (zw = 0: no texture)
    vec4 carver[8];  // x, y: centre, z: radius, w: strength
    uvec4 lit_info;  // y: the scene's shadow slice table (absolute vec4 offset into lit[])
    vec4 sun_shadow; // x: cascade count (0: none), y: fade start depth, z: fade end depth
    vec4 splits;     // the far view depth of each cascade
    vec4 shadow_bias; // x: normal offset in texels, y: offset toward the light in texels, zw: 1 / atlas size
    ClassicFog dfog;  // the scene's classic distance fog (color.w == 0: off), which the fog surface takes like any other surface
    vec4 detail;     // billows, self-shading, erosion, wisps
    vec4 detail_phase; // xy: tiled anchor, z: billow churn, w: ribbon churn
    vec4 ribbon;     // xy: wind axis, zw: tiled ribbon anchor
    vec4 finish;     // contact fade (m), light bowls, alpha dither gain, contact floor world Y
    vec4 pixel;      // xy: world-pixel offset modulo the dither tile; zw: detail atlas slice tilt per metre
#ifdef FX
    // G3-4e, the FX variants only: flow-map advection and the lights in the fog.
    vec4 fx_flow;     // x: flow gain (0: off), y: period (s), z: largest displacement (m), w: weight of phase b
    vec4 fx_phase;    // x: phase a (0..1), y: phase b, z: light count, w: glow limit (0: off)
    vec4 fx_light;    // x: diffuse gain, y: glow gain, z: glow height (fraction of the layer), w: glow core (m^2)
    vec4 fx_lights[48]; // 16 lights of 3 vec4s: xyz position, w 1 / range; rgb colour * intensity, w spot offset; xyz spot axis, w spot scale (> 0: a spot)
#ifdef MOTION
    vec4 fx_motion;   // x: idle warp amplitude (m), y: advect detail, zw: ages of the two idle phases, with opposite signs
    vec4 fx_detail_wind_and_carve; // xy: the slice warp's wind offset (noise-uv), z: carve density power, w: idle phase b weight
#endif
#endif
#ifdef SHAFTS
    ivec4 shaft_slices;
    uvec4 shaft_params; // local count, atlas taps, FX replacement mask, two-bit shaft index per FX slot
    vec4 shaft_jitter;  // xyz: Halton offsets for march and atlas taps
    vec4 shaft_lights[12];
#endif
};

// Level 0 in both stages, as the Godot project's `fog_depth` does (`textureLod(noise_tex, ..., 0.0)`): its fragment taps never use the
// mip chain either, and a mip would soften the lumps.
float noiseAt(vec2 uv) { return textureLod(t_noise, uv, 0.0).r; }

// Use the same falloffs for the height and the normal stencil.
#define CARVE_AT(c, xz) ((c).w * (1.0 - smoothstep(0.0, max((c).z, 1e-3), distance((xz), (c).xy))))
#define DISC_EDGE_AT(xz) (1.0 - smoothstep(disc.z - max(disc.w, 1e-3), disc.z, distance((xz), disc.xy)))

#ifdef FX
// The flow map's displacement (m) of one phase: the field's velocity (m/s) over the phase's age, compressed smoothly towards `fx_flow.z`
// so a fast flow never stretches the noise.
vec2 flowOffset(vec2 vel_ms, float phase) {
    vec2 off = vel_ms * (fx_flow.x * phase * fx_flow.y);
    return off / (1.0 + length(off) / max(fx_flow.z, 1e-3));
}
#endif

#ifdef MOTION
float motionFill(float carved) {
    // Keep a full, bright lip without a steep enough crest to fold the raster proxy.
    if (fx_detail_wind_and_carve.z > 0.0 && carved < 0.0) {
        return 1.0 - 0.45 * max(carved, -1.0);
    }
    return clamp(1.0 - carved, 0.0, 2.0);
}

#ifdef MOTION_NORMAL
vec2 fieldFillSlope(vec2 uv, float carved) {
    // Span at least one field texel per axis (10 cm, or a coarse field's texel) so the derivative cannot show the edges
    // of bilinear cells. Call only inside the field, so each forward tap can leave the window on just one axis.
    vec2 step_m = max(vec2(0.10), 1.0 / (vec2(textureSize(t_disturb, 0)) * field.zw));
    vec2 next = uv + step_m * field.zw;
    vec2 forward = vec2(next.x <= 1.0 ? textureLod(t_disturb, vec2(next.x, uv.y), 0.0).r : 0.0,
                        next.y <= 1.0 ? textureLod(t_disturb, vec2(uv.x, next.y), 0.0).r : 0.0);
    if (all(equal(forward, vec2(carved)))) return vec2(0.0);
    return (vec2(motionFill(forward.x), motionFill(forward.y)) - motionFill(carved)) / step_m;
}
#endif

vec2 idleCurl(vec2 xz) {
    // A central difference of the stationary stream function. Rotating its gradient gives zero divergence and no drift.
    vec2 p = xz * 0.033 + drift.xy + vec2(0.387, 0.137);
    const vec2 dx = vec2(0.018, 0.0);
    vec2 grad = vec2(noiseAt(p + dx) - noiseAt(p - dx), noiseAt(p + dx.yx) - noiseAt(p - dx.yx));
    return vec2(grad.y, -grad.x) * (3.2 * fx_motion.x);
}

vec2 fieldOffset(vec2 vel, float age, float speed_per_age) {
    return vel * (age / (1.0 + speed_per_age * age));
}

vec2 hillSamples(vec2 p) {
    return vec2(noiseAt(p + drift.xy), noiseAt(p * 1.7 + drift.zw));
}

vec2 motionHills(vec2 xz, vec2 offset_a, vec2 offset_b, float weight) {
    vec2 layers = hillSamples((xz - (weight >= 1.0 ? offset_b : offset_a)) * look.z);
    if (weight > 0.0 && weight < 1.0 && any(notEqual(offset_a, offset_b))) {
        layers = mix(layers, hillSamples((xz - offset_b) * look.z), weight);
    }
    return layers;
}

float motionProfile(vec2 layers, vec2 coverage_xz) {
    float hills = smoothstep(0.2, 0.8, layers.x * 0.6 + layers.y * 0.4);
    float coverage = smoothstep(cover.z, cover.z + max(cover.w, 1e-3), noiseAt(coverage_xz * look.w + cover.xy));
    return coverage * mix(0.4, 1.2, hills);
}

void motionOffsets(vec2 vel, vec2 curl, out vec2 offset_a, out vec2 offset_b, out float weight) {
    // A phase resets at zero weight. Use the uniform clock to skip its tap and ease back into the blend.
    weight = fx_flow.x > 0.0 ? fx_flow.w : fx_detail_wind_and_carve.w;
    weight = clamp((weight - 0.02) / 0.96, 0.0, 1.0);
    offset_a = curl * fx_motion.z;
    offset_b = curl * fx_motion.w;
    if (fx_flow.x > 0.0 && dot(vel, vel) > 1e-8) {
        vel *= fx_flow.x * fx_flow.y;
        float speed = length(vel) / max(fx_flow.z, 1e-3);
        if (weight < 1.0) offset_a += fieldOffset(vel, fx_phase.x, speed);
        if (weight > 0.0) offset_b += fieldOffset(vel, fx_phase.y, speed);
    }
}
#endif

// How thick the fog is above the ground at a world point (metres).
#ifdef MOTION
float fogDepth(vec2 world_xz, vec2 curl, out vec3 bank, out vec2 offset_a, out vec2 offset_b, out float weight,
               out vec2 coverage_xz
#ifdef MOTION_NORMAL
               , out float profile, out float amount, out vec2 amount_slope, out float edge
#endif
) {
#else
float fogDepth(vec2 world_xz, out vec2 bank) {
#endif
    // The disturbance texture (G3-5's interaction field): R is carved, 0 at rest, 1 cleared, below 0 piled up. The static carvers
    // stand in when there is no texture (the host sends none of them with one).
    float carved = 0.0;
#ifdef FX
    vec2 vel = vec2(0.0); // the field's flow in metres per second (GB is uv per second over the window)
#endif
#ifdef MOTION_NORMAL
    vec2 fill_slope = vec2(0.0);
#endif
    vec2 fuv = (world_xz - field.xy) * field.zw;
    if (field.z > 0.0 && fuv.x >= 0.0 && fuv.x <= 1.0 && fuv.y >= 0.0 && fuv.y <= 1.0) {
#ifdef FX
        vec3 d = textureLod(t_disturb, fuv, 0.0).rgb;
        carved = d.r;
        // Bring advection to rest before the field window ends, leaving the carve channel unchanged.
#ifdef MOTION
        if (fx_flow.x > 0.0) {
#endif
            vec2 to_edge = min(fuv, 1.0 - fuv);
            float flow_fade = smoothstep(0.0, 0.05, min(to_edge.x, to_edge.y));
            vel = (d.gb / max(field.zw, vec2(1e-6))) * flow_fade;
#ifdef MOTION
        }
#endif
#else
        carved = textureLod(t_disturb, fuv, 0.0).r;
#endif
    }
    int carvers = int(screen.w);
    for (int i = 0; i < carvers; ++i) {
        vec4 c = carver[i];
        // A wide, smooth falloff (flat at the centre and at the rim): a dent, not a crater wall.
#ifdef MOTION_NORMAL
        vec2 radial = world_xz - c.xy;
        float inv_radius = 1.0 / max(c.z, 1e-3);
        float t = clamp(length(radial) * inv_radius, 0.0, 1.0);
        float carve = c.w * (1.0 - t * t * (3.0 - 2.0 * t));
        if (carve > carved) {
            carved = carve;
            fill_slope = (6.0 * c.w * (1.0 - t) * inv_radius * inv_radius) * radial;
        }
#else
        carved = max(carved, CARVE_AT(c, world_xz));
#endif
    }
#ifdef MOTION
    motionOffsets(vel, curl, offset_a, offset_b, weight);
    vec2 layers = motionHills(world_xz, offset_a, offset_b, weight);
    coverage_xz = world_xz - curl * mix(fx_motion.z, fx_motion.w, weight);
#else
    vec2 p = world_xz * look.z;
#ifdef FX
    float n;
    if (fx_flow.x > 0.0 && dot(vel, vel) > 1e-8) {
        // Two phases offset by half a period, cross-faded as one resets (a flow map): the noise is carried along the flow.
        vec2 oa = flowOffset(vel, fx_phase.x) * look.z;
        vec2 ob = flowOffset(vel, fx_phase.y) * look.z;
        float n1 = mix(noiseAt(p + drift.xy - oa), noiseAt(p + drift.xy - ob), fx_flow.w);
        float n2 = mix(noiseAt(p * 1.7 + drift.zw - oa * 1.7), noiseAt(p * 1.7 + drift.zw - ob * 1.7), fx_flow.w);
        n = n1 * 0.6 + n2 * 0.4;
    } else {
        n = noiseAt(p + drift.xy) * 0.6 + noiseAt(p * 1.7 + drift.zw) * 0.4;
    }
#else
    float n = noiseAt(p + drift.xy) * 0.6 + noiseAt(p * 1.7 + drift.zw) * 0.4;
#endif
    float hills = smoothstep(0.2, 0.8, n);
    float coverage = smoothstep(cover.z, cover.z + max(cover.w, 1e-3), noiseAt(world_xz * look.w + cover.xy));
#endif
#ifdef MOTION_NORMAL
    vec2 radial = world_xz - disc.xy;
    float disc_distance = length(radial);
    float disc_width = max(disc.w, 1e-3);
    float disc_start = disc.z - disc_width;
    edge = 1.0 - smoothstep(disc_start, disc.z, disc_distance);
#else
    float edge = DISC_EDGE_AT(world_xz);
#endif
    float uncut = clamp(1.0 - carved, 0.0, 2.0) * edge;
#ifdef MOTION
    bank = vec3(uncut, carved, layers.x);
    float fill = motionFill(carved);
#ifdef MOTION_NORMAL
    amount = fill * edge;
    profile = motionProfile(layers, coverage_xz);
    amount_slope = edge * fill_slope;
    if (edge > 0.0 && edge < 1.0 && disc_distance > 0.0) {
        float t = (disc_distance - disc_start) / disc_width;
        amount_slope -= (6.0 * t * (1.0 - t) * fill / (disc_width * disc_distance)) * radial;
    }
    return look.x * amount * profile;
#else
    return look.x * (fill * edge) * motionProfile(layers, coverage_xz);
#endif
#else
    bank = vec2(uncut, carved);
    float amount = uncut * coverage;
    return look.x * amount * mix(0.4, 1.2, hills);
#endif
}

#ifndef MOTION
float fogDepth(vec2 world_xz) {
    vec2 unused;
    return fogDepth(world_xz, unused);
}
#endif

#ifndef MOTION
// The two halves of fogDepth (`look.x * uncut * coverage * hills`, with `uncut` the carve and the disc's edge), so the vertex stage can
// take the hills and the fragment can apply the carve per pixel: a hole a simulation or a carver moves stays smooth across the lattice.
// `carveAt` is the carved amount of fogDepth (the disturbance texture, or the static carvers) and `baseDepth` its thickness before the
// carve and the disc.
float carveAt(vec2 world_xz) {
    float carved = 0.0;
    vec2 fuv = (world_xz - field.xy) * field.zw;
    if (field.z > 0.0 && fuv.x >= 0.0 && fuv.x <= 1.0 && fuv.y >= 0.0 && fuv.y <= 1.0) carved = textureLod(t_disturb, fuv, 0.0).r;
    int carvers = int(screen.w);
    for (int i = 0; i < carvers; ++i) carved = max(carved, CARVE_AT(carver[i], world_xz));
    return carved;
}

float baseDepth(vec2 world_xz) {
#ifdef FX
    vec2 vel = vec2(0.0);
    vec2 fuv = (world_xz - field.xy) * field.zw;
    if (field.z > 0.0 && fuv.x >= 0.0 && fuv.x <= 1.0 && fuv.y >= 0.0 && fuv.y <= 1.0) {
        vec2 to_edge = min(fuv, 1.0 - fuv);
        float flow_fade = smoothstep(0.0, 0.05, min(to_edge.x, to_edge.y));
        vel = (textureLod(t_disturb, fuv, 0.0).gb / max(field.zw, vec2(1e-6))) * flow_fade;
    }
#endif
    vec2 p = world_xz * look.z;
#ifdef FX
    float n;
    if (fx_flow.x > 0.0 && dot(vel, vel) > 1e-8) {
        vec2 oa = flowOffset(vel, fx_phase.x) * look.z;
        vec2 ob = flowOffset(vel, fx_phase.y) * look.z;
        float n1 = mix(noiseAt(p + drift.xy - oa), noiseAt(p + drift.xy - ob), fx_flow.w);
        float n2 = mix(noiseAt(p * 1.7 + drift.zw - oa * 1.7), noiseAt(p * 1.7 + drift.zw - ob * 1.7), fx_flow.w);
        n = n1 * 0.6 + n2 * 0.4;
    } else {
        n = noiseAt(p + drift.xy) * 0.6 + noiseAt(p * 1.7 + drift.zw) * 0.4;
    }
#else
    float n = noiseAt(p + drift.xy) * 0.6 + noiseAt(p * 1.7 + drift.zw) * 0.4;
#endif
    float coverage = smoothstep(cover.z, cover.z + max(cover.w, 1e-3), noiseAt(world_xz * look.w + cover.xy));
    return look.x * coverage * mix(0.4, 1.2, smoothstep(0.2, 0.8, n));
}

// Whether the fragment applies the carve per pixel (a disturbance texture or static carvers): the vertex then sends the hills' thickness
// instead of the finished layer depth.
bool pixelCarve() { return field.z > 0.0 || screen.w > 0.5; }
#endif
