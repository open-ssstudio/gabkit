#version 450
// Additive wet-only height sources. The water map's R mask is sampled per fragment, so a ring at a
// shoreline cannot inject onto the land side; the wave stencil independently gates its neighbors.
layout(location=0) in vec2 rel;
layout(location=1) flat in vec3 shape;
layout(location=2) in vec2 map_uv;
layout(location=0) out float out_height;
layout(set=2,binding=0) uniform sampler2D t_water;

void main() {
    if (any(lessThan(map_uv, vec2(0.0))) || any(greaterThan(map_uv, vec2(1.0))) || textureLod(t_water, map_uv, 0.0).r < 0.5) discard;
    float radius = max(abs(shape.x), 0.02);
    float distance = length(rel);
    float profile;
    if (shape.x < 0.0) {
        float sigma = max(shape.z, 1e-3);
        float delta = abs(distance - radius);
        profile = exp(-0.5 * delta * delta / (sigma * sigma));
    } else {
        float q = distance / radius;
        profile = exp(-4.5 * q * q);
    }
    out_height = shape.y * profile;
}
