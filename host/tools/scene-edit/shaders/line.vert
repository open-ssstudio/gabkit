#version 450
// A screen-sized quad around one world-space segment. Six generated vertices avoid a per-frame vertex buffer.
layout(location=0) out vec4 v_color;
layout(set=1,binding=0,std140) uniform LineParams {
    mat4 view_proj;
    vec4 a;
    vec4 b;
    vec4 viewport;
    vec4 color;
    vec4 line;
};

void main() {
    vec4 ca = view_proj * vec4(a.xyz, 1.0);
    vec4 cb = view_proj * vec4(b.xyz, 1.0);
    const float minimum_w = 0.0001;
    if (ca.w <= minimum_w && cb.w <= minimum_w) {
        gl_Position = vec4(2.0, 0.0, 0.0, 1.0);
        v_color = vec4(0.0);
        return;
    }
    if (ca.w <= minimum_w) {
        float t = (minimum_w - ca.w) / (cb.w - ca.w);
        ca = mix(ca, cb, t);
        ca.w = minimum_w;
    }
    if (cb.w <= minimum_w) {
        float t = (minimum_w - cb.w) / (ca.w - cb.w);
        cb = mix(cb, ca, t);
        cb.w = minimum_w;
    }
    vec2 na = ca.xy / ca.w;
    vec2 nb = cb.xy / cb.w;
    vec2 pixel_direction = (nb - na) * vec2(viewport.z, -viewport.w);
    float direction_length = length(pixel_direction);
    vec2 pixel_normal = direction_length > 0.0001
        ? vec2(-pixel_direction.y, pixel_direction.x) / direction_length
        : vec2(0.0, 1.0);
    vec2 ndc_offset = pixel_normal * vec2(2.0 / viewport.z, -2.0 / viewport.w) * line.x * 0.5;

    const vec2 corners[6] = vec2[6](
        vec2(0.0, -1.0), vec2(0.0, 1.0), vec2(1.0, -1.0),
        vec2(1.0, -1.0), vec2(0.0, 1.0), vec2(1.0, 1.0)
    );
    vec2 corner = corners[gl_VertexIndex];
    vec4 clip = mix(ca, cb, corner.x);
    clip.xy += ndc_offset * corner.y * clip.w;
    gl_Position = clip;
    v_color = color;
}
