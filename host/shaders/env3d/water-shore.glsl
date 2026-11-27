// Shared smooth water/shore sampling. G stores signed distance in minimum-cell units as
// 128 + 8 * distance, so adjacent mask samples are interpolated across the real cell boundary.
float waterShoreDistance(vec2 map_uv) {
    if (any(lessThan(map_uv, vec2(0.0))) || any(greaterThan(map_uv, vec2(1.0)))) return -16.0;
    ivec2 size = textureSize(t_map, 0);
    vec2 texel = map_uv * vec2(size) - 0.5;
    ivec2 p0 = ivec2(floor(texel));
    ivec2 hi = size - ivec2(1);
    ivec2 p00 = clamp(p0, ivec2(0), hi);
    ivec2 p10 = clamp(p0 + ivec2(1, 0), ivec2(0), hi);
    ivec2 p01 = clamp(p0 + ivec2(0, 1), ivec2(0), hi);
    ivec2 p11 = clamp(p0 + ivec2(1, 1), ivec2(0), hi);
    vec2 f = fract(texel);
    float a = mix(texelFetch(t_map, p00, 0).g, texelFetch(t_map, p10, 0).g, f.x);
    float b = mix(texelFetch(t_map, p01, 0).g, texelFetch(t_map, p11, 0).g, f.x);
    return (mix(a, b, f.y) * 255.0 - 128.0) / 8.0;
}

bool waterWet(vec2 map_uv) {
    return waterShoreDistance(map_uv) > 0.0;
}

float waterBayer4(vec2 screen_position) {
    const int bayer[16] = int[16](
         0,  8,  2, 10,
        12,  4, 14,  6,
         3, 11,  1,  9,
        15,  7, 13,  5
    );
    ivec2 p = ivec2(screen_position) & ivec2(3);
    return (float(bayer[p.y * 4 + p.x]) + 0.5) / 16.0;
}

float waterFoam(float signed_distance_cells, float shore_width_metres, float cell_metres) {
    if (!(shore_width_metres > 0.0) || !(cell_metres > 0.0)) return 0.0;
    float distance_metres = signed_distance_cells * cell_metres;
    // A saturated wet sample is beyond the representable distance, including rivers crossing a map edge.
    float width = min(shore_width_metres, cell_metres * (127.0 / 8.0));
    float coverage = 1.0 - smoothstep(0.0, width, distance_metres);
    return coverage > waterBayer4(gl_FragCoord.xy) ? 1.0 : 0.0;
}
