#version 450
#extension GL_GOOGLE_include_directive : require
// The splashes: one instance per splash slot, 24 vertices (four quads) per instance. A slot lands somewhere new each cycle, at the
// height of what is under it in the occlusion map: quad 0 is a ring on that surface that expands and fades, quads 1 to 3 are
// droplets of the crown thrown up and back down. Slots between splashes are hidden. See rain.glsl.
#include "rain.glsl"
layout(location=0) out vec2 v_uv;
layout(location=1) out vec4 v_color;
layout(location=2) out vec3 v_world;
layout(location=3) flat out float v_kind;

void main() {
    uint vid = uint(gl_VertexIndex);
    uint quad = vid / 6u;
    uint corner = vid % 6u;
    float cx = (corner == 1u || corner == 2u || corner == 4u) ? 1.0 : -1.0;
    float cy = (corner == 2u || corner == 4u || corner == 5u) ? 1.0 : -1.0;
    uint i = uint(gl_InstanceIndex);
    uint seed = ids.x;
    v_uv = vec2(cx, cy);
    v_kind = quad == 0u ? 1.0 : 2.0;
    v_color = vec4(0.0);
    v_world = vec3(0.0);
    float period = 0.55 + 0.7 * hash01(i, seed, 10u);
    float t = fall.z / period + hash01(i, seed, 11u);
    float cyc = floor(t);
    float age = (t - cyc) * period / fall.w;
    if (age >= 1.0) {
        gl_Position = hidden;
        return;
    }
    uint cycle = uint(mod(cyc, 16777216.0));
    uint k = i * 0x2545F491u + cycle * 0x9E3779B1u;
    vec2 e = box.zw * 2.0;
    vec2 at = vec2(wrapAround(hash01(k, seed, 12u) * e.x, box.x, e.x), wrapAround(hash01(k, seed, 13u) * e.y, box.y, e.y));
    float y0 = landingHeight(at) + 0.01;
    vec3 base = vec3(at.x, y0, at.y);
    vec3 to_cam = toCamera(base);
    float depth = dot(view_z.xyz, base) + view_z.w;
    float wpp = metresPerPixel(depth);
    float fade = (1.0 - age) * (1.0 - age) * edgeFade(base);
    vec3 p;
    float alpha;
    if (quad == 0u) {
        // The ring: at least two pixels across.
        float r = max(map2.z * (0.25 + 0.75 * sqrt(age)), 2.0 * wpp);
        p = base + vec3(cx * r, 0.0, cy * r);
        alpha = min(shape.y * 3.0, 1.0) * fade;
    } else {
        // A crown droplet: thrown out along its own heading, up and back down.
        uint j = quad;
        float heading = 6.2831853 * hash01(k, seed, 14u + j);
        float reach = map2.z * (0.35 + 0.5 * hash01(k, seed, 20u + j));
        float lift = map2.w * (0.6 + 0.8 * hash01(k, seed, 30u + j));
        vec3 centre = base + vec3(cos(heading), 0.0, sin(heading)) * (reach * age) + vec3(0.0, lift * 4.0 * age * (1.0 - age), 0.0);
        // A dot about 1.5 pixels wide and 3 tall, camera facing, upright.
        vec3 right = normalize(cross(vec3(0.0, 1.0, 0.0), to_cam) + vec3(1e-5, 0.0, 0.0));
        float w = max(shape.x * 1.6, 1.5 * wpp);
        p = centre + right * (cx * w * 0.5) + vec3(0.0, cy * w * 1.0, 0.0);
        alpha = min(shape.y * 3.0, 1.0) * (1.0 - age) * edgeFade(base);
    }
    v_color = vec4(rainLight(base + vec3(0.0, 0.1, 0.0), to_cam), alpha);
    v_world = p;
    gl_Position = view_proj * vec4(p, 1.0);
}
