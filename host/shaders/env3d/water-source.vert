#version 450
// Per-source quad over the water map's world rectangle. Instance fields are x, z, signed radius,
// height impulse. A negative radius selects a ring while preserving signed source strength.
layout(location=0) in vec4 inst;
layout(location=0) out vec2 rel;
layout(location=1) flat out vec3 shape;
layout(location=2) out vec2 map_uv;
layout(set=1,binding=0,std140) uniform Quad {
    vec4 rect;  // minimum world xz, maximum world xz
    vec4 texel; // world-space texel width and height
};

void main() {
    vec2 corner = vec2(float(gl_VertexIndex & 1), float((gl_VertexIndex >> 1) & 1)) * 2.0 - 1.0;
    float radius = abs(inst.z);
    bool ring = inst.z < 0.0;
    float sigma = max(min(texel.x, texel.y) * 1.5, radius * 0.08);
    float extent = ring ? radius + 3.0 * sigma : radius * 2.5;
    rel = corner * extent;
    shape = vec3(inst.z, inst.w, sigma);
    vec2 world = inst.xy + rel;
    vec2 size = max(rect.zw - rect.xy, vec2(1e-5));
    map_uv = (world - rect.xy) / size;
    gl_Position = vec4(map_uv.x * 2.0 - 1.0, 1.0 - map_uv.y * 2.0, 0.0, 1.0);
}
