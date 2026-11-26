#version 450
#extension GL_GOOGLE_include_directive : require
// The rain streaks: one instance per drop, six vertices per instance and no vertex data. The drop's place is a hash of its index
// advanced by the clock on a torus around the volume's centre; it is hidden under whatever the occlusion map says is above it and
// drawn as a camera-facing quad stretched along its velocity. See rain.glsl.
#include "rain.glsl"
layout(location=0) out vec2 v_uv;
layout(location=1) out vec4 v_color;
layout(location=2) out vec3 v_world;
layout(location=3) flat out float v_kind;

void main() {
    uint corner = uint(gl_VertexIndex) % 6u;
    // Two triangles over x in -1..1 (across), y in 0..1 (0 the tail, 1 the head).
    float cx = (corner == 1u || corner == 2u || corner == 4u) ? 1.0 : -1.0;
    float ty = (corner == 2u || corner == 4u || corner == 5u) ? 1.0 : 0.0;
    uint i = uint(gl_InstanceIndex);
    uint seed = ids.x;
    vec2 e = box.zw * 2.0;
    float x = wrapAround(hash01(i, seed, 0u) * e.x + vel.x * fall.z, box.x, e.x);
    float y = fall.x + mod(hash01(i, seed, 1u) * fall.y + vel.y * fall.z, fall.y);
    float z = wrapAround(hash01(i, seed, 2u) * e.y + vel.z * fall.z, box.y, e.y);
    v_uv = vec2(cx, ty);
    v_kind = 0.0;
    v_color = vec4(0.0);
    v_world = vec3(x, y, z);
    // A drop below what it lands on has hit it.
    float land = landingHeight(vec2(x, z));
    if (y < land) {
        gl_Position = hidden;
        return;
    }
    vec3 axis = normalize(vel.xyz);
    // The tail never reaches below what the drop lands on (a drop just above a roof does not poke under it).
    float len = min(vel.w * (0.75 + 0.5 * hash01(i, seed, 3u)), (y - land) / max(-axis.y, 1e-3));
    vec3 head = vec3(x, y, z);
    vec3 mid = head - axis * (len * 0.5);
    vec3 to_cam = toCamera(mid);
    vec3 side = cross(axis, to_cam);
    float side_len = length(side);
    side = side_len > 1e-4 ? side / side_len : vec3(1.0, 0.0, 0.0);
    float depth = dot(view_z.xyz, mid) + view_z.w;
    float wpp = metresPerPixel(depth);
    // At least about a pixel wide, with the opacity lowered to keep the same amount of water.
    float width = max(shape.x, 1.25 * wpp);
    float opacity = shape.y * clamp(shape.x / width, 0.55, 1.0);
    // Fade at the volume's sides and top, and (perspective) close to the eye.
    float top = 1.0 - smoothstep(fall.y - 2.0, fall.y, y - fall.x);
    float near_fade = camera.w > 0.5 ? 1.0 : smoothstep(0.6, 2.6, depth);
    opacity *= edgeFade(head) * top * near_fade;
    vec3 p = mix(head - axis * len, head, ty) + side * (cx * width * 0.5);
    v_color = vec4(rainLight(mid, to_cam), opacity);
    v_world = p;
    gl_Position = view_proj * vec4(p, 1.0);
}
