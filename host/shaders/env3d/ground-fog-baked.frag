#version 450
#extension GL_GOOGLE_include_directive : require
// Ground fog, MOTION variants: the fragment of the mesh that shows the baked fog (ground-fog.frag, built with BAKE, writes it per texel of a
// world-space target). Two bilinear taps give the layer depth, the density and the lit colour; what stays per pixel is what depends on the
// scene behind the fog or on the screen: the depth tap, the opacity along the view ray, the contact fade, the alpha dither and the scene's
// distance fog.
layout(location=0) in vec3 v_world;
layout(location=0) out vec4 out_color;
layout(set=2,binding=0) uniform sampler2D t_bake_shape; // x: layer depth, y: density, z: floor fade
layout(set=2,binding=1) uniform sampler2D t_bake_color;
layout(set=2,binding=2) uniform sampler2D t_depth;
layout(set=2,binding=3) uniform sampler2D t_detail;
#define GFOG_UBO_SET 3
#include "ground-fog-ubo.glsl"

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

float ditherAlpha(float alpha) {
    ivec2 cell = (ivec2(gl_FragCoord.xy) + ivec2(pixel.xy)) & 31;
    float threshold = (texelFetch(t_detail, cell, 0).a * 255.0 + 0.5) / 256.0;
    // Stochastic rounding preserves the local mean and leaves fully clear or opaque pixels alone.
    float levels = 24.0;
    float a = alpha * levels;
    return mix(alpha, (floor(a) + step(threshold, fract(a))) / levels, finish.z);
}

void main() {
    // Texel centres of the bake's rectangle, so a fragment at its edge reads the last texel and not past it.
    vec2 xz = clamp(v_world.xz, bake_rect.xy + 0.5 * bake_map.x, bake_rect.zw - 0.5 * bake_map.x);
    vec2 uv = (xz - bake_rect.xy) * bake_map.y;
    vec4 shape = textureLod(t_bake_shape, uv, 0.0);
    float layer = shape.x;
    float density = shape.y;
    float floor_fade = shape.z;
    if (floor_fade <= 0.0) discard;

    bool ortho = eye.w > 0.5;
    vec3 to_frag = v_world - eye.xyz;
    float frag_dist = ortho ? viewDepth(gl_FragCoord.z) : length(to_frag);
    vec3 dir = ortho ? fwd.xyz : to_frag / max(frag_dist, 1e-4);
    float scene_depth = viewDepth(textureLod(t_depth, gl_FragCoord.xy / screen.xy, 0.0).r);
    float frag_depth = viewDepth(gl_FragCoord.z);
    float forward_cos = max(dot(dir, fwd.xyz), 1e-4);
    float descent = max(-dir.y, 0.02);
    vec3 surface = v_world;
    if (any(greaterThan(detail, vec4(0.0)))) {
        // Move the effective top along this pixel's ray. The original mesh remains the raster proxy.
        float macro_layer = v_world.y - look.y - 0.02;
        float shift = (macro_layer - layer) / descent * smoothstep(0.02, 0.22, -dir.y);
        surface += dir * shift;
        frag_depth += shift * forward_cos;
        frag_dist = ortho ? frag_depth : max(frag_dist + shift, 0.0);
    }
    float ray_len = max(scene_depth - frag_depth, 0.0) / forward_cos;
    float slab = max(layer, 0.001);
    float t_base = slab / descent;
    float thickness = ray_len <= t_base ? ray_len * ray_len * descent / slab : ray_len;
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

    vec4 lit = textureLod(t_bake_color, uv, 0.0);
    vec3 c = lit.rgb / max(lit.a, 1e-4);
    if (dfog.color.w > 0.0) c = mix(c, dfog.color.rgb, classicFogFactor(dfog, surface));
    out_color = vec4(encodeOut(c), alpha);
}
