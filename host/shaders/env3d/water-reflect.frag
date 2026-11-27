#version 450
#extension GL_GOOGLE_include_directive : require

layout(location=0) in vec2 uv;
layout(location=0) out vec4 out_color;

layout(set=2,binding=0) uniform sampler2D t_scene;
layout(set=2,binding=1) uniform sampler2D t_depth;
layout(set=2,binding=2) uniform sampler2D t_map;
layout(set=2,binding=3) uniform sampler2D t_wave;
layout(set=2,binding=4) uniform sampler2D t_field;

#include "water-shore.glsl"

layout(set=3,binding=0,std140) uniform WaterReflect {
    mat4 inv_view_proj;
    vec4 rect;          // water map: min x, min z, max x, max z
    vec4 up;            // xy: screen uv per metre of projected world-up; z: surface depth bias
    vec4 tint;           // rgb: linear reflection multiplier; w: constant Fresnel/strength
    vec4 surface;        // level, surface epsilon, march max height, hit tolerance
    vec4 wave;           // displacement strength (m), vertical stretch (m), time (s), output encoding
    vec4 foam;           // rgb: linear shoreline foam; w: shoreline width (m)
    vec4 ambient;        // rgb: linear fallback; w: point-light count
    vec4 fog_rect;       // field window: min x, min z, inverse width, inverse height
    vec4 fog;            // rest fog cover, field valid, foam gain, unused
    vec4 light_pos[8];   // xyz: position; w: inverse range
    vec4 light_color[8]; // rgb: radiance scale
} water;

const int march_steps = 16;

bool insideUv(vec2 p) {
    return all(greaterThanEqual(p, vec2(0.0))) && all(lessThan(p, vec2(1.0)));
}

vec3 decodeInput(vec3 c) {
    if (water.wave.w > 1.5) return pow(max(c, vec3(0.0)), vec3(2.2));
    if (water.wave.w > 0.5) {
        c = clamp(c, 0.0, 1.0);
        vec3 lo = c / 12.92;
        vec3 hi = pow((c + 0.055) / 1.055, vec3(2.4));
        return mix(lo, hi, step(vec3(0.04045), c));
    }
    return c;
}

vec3 encodeOutput(vec3 c) {
    if (water.wave.w > 1.5) return pow(max(c, vec3(0.0)), vec3(1.0 / 2.2));
    if (water.wave.w > 0.5) {
        c = clamp(c, 0.0, 1.0);
        vec3 lo = c * 12.92;
        vec3 hi = 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055;
        return mix(lo, hi, step(vec3(0.0031308), c));
    }
    return c;
}

bool unproject(vec2 sample_uv, float depth, out vec3 world) {
    vec2 ndc = vec2(sample_uv.x * 2.0 - 1.0, 1.0 - sample_uv.y * 2.0);
    vec4 h = water.inv_view_proj * vec4(ndc, depth, 1.0);
    if (abs(h.w) < 1e-8) return false;
    world = h.xyz / h.w;
    return !any(isnan(world)) && !any(isinf(world));
}

bool mapCoords(vec2 xz, out vec2 map_uv) {
    vec2 extent = water.rect.zw - water.rect.xy;
    if (any(lessThanEqual(extent, vec2(1e-6)))) return false;
    map_uv = (xz - water.rect.xy) / extent;
    return insideUv(map_uv);
}

void waveSample(vec2 map_uv, out float height, out vec2 gradient) {
    height = 0.0;
    gradient = vec2(0.0);
    if (!insideUv(map_uv)) return;

    ivec2 size = textureSize(t_wave, 0);
    ivec2 p = clamp(ivec2(floor(map_uv * vec2(size))), ivec2(0), size - 1);
    float c = texelFetch(t_wave, p, 0).r;
    float l = texelFetch(t_wave, clamp(p + ivec2(-1, 0), ivec2(0), size - 1), 0).r;
    float r = texelFetch(t_wave, clamp(p + ivec2(1, 0), ivec2(0), size - 1), 0).r;
    float u = texelFetch(t_wave, clamp(p + ivec2(0, -1), ivec2(0), size - 1), 0).r;
    float d = texelFetch(t_wave, clamp(p + ivec2(0, 1), ivec2(0), size - 1), 0).r;
    vec2 extent = water.rect.zw - water.rect.xy;
    vec2 metres_per_texel = extent / vec2(size);
    float strength = max(water.wave.x, 0.0);
    height = c * strength;
    gradient = vec2((r - l) / (2.0 * max(metres_per_texel.x, 1e-6)),
                    (d - u) / (2.0 * max(metres_per_texel.y, 1e-6))) * strength;
}

float fogCover(vec2 xz) {
    float rest_cover = clamp(water.fog.x, 0.0, 1.0);
    if (water.fog.y < 0.5 || any(lessThanEqual(water.fog_rect.zw, vec2(0.0)))) return rest_cover;
    vec2 field_uv = (xz - water.fog_rect.xy) * water.fog_rect.zw;
    if (!insideUv(field_uv)) return rest_cover;

    float carve = textureLod(t_field, field_uv, 0.0).r;
    return clamp(rest_cover * (1.0 - carve), 0.0, 1.0);
}

bool worldYAtDepth(vec2 sample_uv, float depth, out float world_y) {
    vec2 ndc = vec2(sample_uv.x * 2.0 - 1.0, 1.0 - sample_uv.y * 2.0);
    vec4 clip = vec4(ndc, depth, 1.0);
    // The supplied inverse view-projection is orthographic and affine, so homogeneous w is 1.
    world_y = dot(vec4(water.inv_view_proj[0].y, water.inv_view_proj[1].y,
                       water.inv_view_proj[2].y, water.inv_view_proj[3].y), clip);
    return !isnan(world_y) && !isinf(world_y);
}

bool heightAt(vec2 sample_uv, float requested_height, ivec2 screen_size,
              out float error, out ivec2 pixel) {
    if (!insideUv(sample_uv)) return false;
    pixel = ivec2(floor(sample_uv * vec2(screen_size)));
    if (any(lessThan(pixel, ivec2(0))) || any(greaterThanEqual(pixel, screen_size))) return false;
    float depth = texelFetch(t_depth, pixel, 0).r;
    if (depth <= 1e-7) return false; // reversed-Z sky
    vec2 centre_uv = (vec2(pixel) + 0.5) / vec2(screen_size);
    float world_y;
    if (!worldYAtDepth(centre_uv, depth, world_y)) return false;
    float actual_height = world_y - water.surface.x;
    float epsilon = max(water.surface.y, 0.0);
    float max_height = max(water.surface.z, 0.0) + max(water.surface.w, 0.0);
    if (actual_height <= epsilon || actual_height > max_height) return false;
    error = actual_height - requested_height;
    return true;
}

bool findHit(vec2 start_uv, ivec2 screen_size, float max_height, float tolerance,
             out vec2 hit_uv, out ivec2 hit_pixel) {
    bool have_previous = false;
    float previous_height = 0.0;
    float previous_error = 0.0;
    float step_height = max_height / float(march_steps);

    for (int i = 1; i <= march_steps; ++i) {
        float h = step_height * float(i);
        vec2 candidate_uv = start_uv + 2.0 * h * water.up.xy;
        if (!insideUv(candidate_uv)) break;

        float error;
        ivec2 candidate_pixel;
        if (!heightAt(candidate_uv, h, screen_size, error, candidate_pixel)) {
            have_previous = false; // do not bridge sky, the surface, or a depth discontinuity
            continue;
        }

        if (abs(error) <= tolerance) {
            hit_pixel = candidate_pixel;
            hit_uv = (vec2(candidate_pixel) + 0.5) / vec2(screen_size);
            return true;
        }

        if (have_previous && ((previous_error < 0.0 && error > 0.0) || (previous_error > 0.0 && error < 0.0))) {
            float lo = previous_height;
            float hi = h;
            float lo_error = previous_error;
            bool continuous = true;
            for (int refine = 0; refine < 3; ++refine) {
                float mid = 0.5 * (lo + hi);
                vec2 mid_uv = start_uv + 2.0 * mid * water.up.xy;
                float mid_error;
                ivec2 mid_pixel;
                if (!heightAt(mid_uv, mid, screen_size, mid_error, mid_pixel)) {
                    continuous = false;
                    break;
                }
                if ((lo_error < 0.0 && mid_error > 0.0) || (lo_error > 0.0 && mid_error < 0.0)) {
                    hi = mid;
                } else {
                    lo = mid;
                    lo_error = mid_error;
                }
            }
            if (continuous) {
                float refined_height = 0.5 * (lo + hi);
                vec2 refined_uv = start_uv + 2.0 * refined_height * water.up.xy;
                float refined_error;
                ivec2 refined_pixel;
                if (heightAt(refined_uv, refined_height, screen_size, refined_error, refined_pixel) &&
                    abs(refined_error) <= tolerance) {
                    hit_pixel = refined_pixel;
                    hit_uv = (vec2(refined_pixel) + 0.5) / vec2(screen_size);
                    return true;
                }
            }
        }

        previous_height = h;
        previous_error = error;
        have_previous = true;
    }
    return false;
}

vec3 lightGlints(vec3 world, vec3 normal, vec3 view) {
    vec3 result = vec3(0.0);
    int count = clamp(int(water.ambient.w), 0, 8);
    for (int i = 0; i < 8; ++i) {
        if (i >= count) break;
        vec3 to_light = water.light_pos[i].xyz - world;
        float distance_squared = dot(to_light, to_light);
        if (isinf(distance_squared) || isnan(distance_squared)) continue;
        float inv_distance = inversesqrt(max(distance_squared, 1e-8));
        vec3 l = to_light * inv_distance;
        float ratio = distance_squared * water.light_pos[i].w * water.light_pos[i].w;
        float window = clamp(1.0 - ratio * ratio, 0.0, 1.0);
        float n_dot_l = max(dot(normal, l), 0.0);
        if (n_dot_l <= 0.0) continue;
        vec3 half_vector = l + view;
        half_vector *= inversesqrt(max(dot(half_vector, half_vector), 1e-8));
        float specular = pow(max(dot(normal, half_vector), 0.0), 48.0);
        float attenuation = window * window / (distance_squared + 0.03);
        result += water.light_color[i].rgb * (specular * n_dot_l * attenuation);
    }
    return result;
}

vec3 reflectionAt(vec2 hit_uv, ivec2 hit_pixel, float stretch_metres) {
    vec3 centre = decodeInput(texelFetch(t_scene, hit_pixel, 0).rgb);
    vec2 axis = 2.0 * max(stretch_metres, 0.0) * water.up.xy;
    float weight_sum = 0.5;
    vec3 sum = centre * 0.5;
    vec2 left_uv = hit_uv - axis;
    vec2 right_uv = hit_uv + axis;
    if (insideUv(left_uv)) {
        sum += decodeInput(textureLod(t_scene, left_uv, 0.0).rgb) * 0.25;
        weight_sum += 0.25;
    }
    if (insideUv(right_uv)) {
        sum += decodeInput(textureLod(t_scene, right_uv, 0.0).rgb) * 0.25;
        weight_sum += 0.25;
    }
    return sum / max(weight_sum, 1e-5);
}

void main() {
    ivec2 screen_size = textureSize(t_scene, 0);
    ivec2 pixel = clamp(ivec2(gl_FragCoord.xy), ivec2(0), screen_size - 1);
    vec4 original = texelFetch(t_scene, pixel, 0);

    float depth = texelFetch(t_depth, pixel, 0).r;
    if (depth <= 1e-7) {
        out_color = original;
        return;
    }
    vec2 pixel_uv = (vec2(pixel) + 0.5) / vec2(screen_size);
    float world_y;
    if (!worldYAtDepth(pixel_uv, depth, world_y) || abs(world_y - water.surface.x) > water.surface.y) {
        out_color = original;
        return;
    }
    vec3 world;
    vec2 map_uv;
    if (!unproject(pixel_uv, depth - water.up.z, world) || !mapCoords(world.xz, map_uv)) {
        out_color = original;
        return;
    }
    float shore_distance = waterShoreDistance(map_uv);
    if (shore_distance <= 0.0) {
        out_color = original;
        return;
    }
    float cover = fogCover(world.xz);
    if (cover >= 1.0) {
        out_color = original;
        return;
    }

    float wave_height;
    vec2 wave_gradient;
    waveSample(map_uv, wave_height, wave_gradient);
    float slope = clamp(length(wave_gradient), 0.0, 1.0);
    float start_warp = wave_height + max(water.wave.y, 0.0) * slope;
    vec2 start_uv = pixel_uv + 2.0 * start_warp * water.up.xy;

    vec3 base = decodeInput(original.rgb);
    vec3 lift = vec3(0.0);
    if (water.tint.w > 0.0) {
        vec2 hit_uv;
        ivec2 hit_pixel;
        vec3 reflection;
        if (dot(water.up.xy, water.up.xy) > 1e-10 &&
            findHit(start_uv, screen_size, water.surface.z, water.surface.w, hit_uv, hit_pixel)) {
            reflection = reflectionAt(hit_uv, hit_pixel, water.wave.y * (0.7 + 0.65 * slope));
        } else {
            vec3 back = water.inv_view_proj[2].xyz;
            vec3 view = back * inversesqrt(max(dot(back, back), 1e-8));
            vec3 normal = normalize(vec3(-wave_gradient.x, 1.0, -wave_gradient.y));
            reflection = water.ambient.rgb + lightGlints(world, normal, view);
        }
        lift = reflection * water.tint.rgb * water.tint.w;
    }

    vec2 map_extent = water.rect.zw - water.rect.xy;
    vec2 world_texel = map_extent / vec2(textureSize(t_map, 0));
    float foam_phase = water.wave.z * 2.1 + wave_height * 11.0;
    float foam_width = water.foam.w * (0.94 + 0.06 * sin(foam_phase));
    float foam_amount = waterFoam(shore_distance, foam_width, min(world_texel.x, world_texel.y)) * clamp(water.fog.z, 0.0, 1.0);
    lift += water.foam.rgb * foam_amount;
    lift = min(lift, vec3(4096.0));
    out_color = vec4(encodeOutput(base + lift * (1.0 - cover)), original.a);
}
