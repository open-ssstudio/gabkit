#version 450
// Bounded 2-D wave step for Ripple's 256x256 R16_FLOAT height state. The R channel of the fixed
// water map is the fixture contract: 1 means wet, 0 means land. Previous wave steps and source
// splats both write zero on land, so only the pixel center needs a mask fetch; integer neighbors
// use texelFetch and out-of-range reads are absorbing zero at the outer edge.
layout(location=0) in vec2 uv;
layout(location=0) out float out_height;
layout(set=2,binding=0) uniform sampler2D t_current;
layout(set=2,binding=1) uniform sampler2D t_previous;
layout(set=2,binding=2) uniform sampler2D t_water;
layout(set=2,binding=3) uniform sampler2D t_impulse;
layout(set=3,binding=0,std140) uniform Params {
    vec4 rect;    // minimum xz, maximum xz in world metres
    vec4 params;  // fixed dt, damping per second, wave speed m/s, height clamp m
    vec4 control; // x: sources enabled, y: previous history enabled
};

float currentAt(ivec2 p, ivec2 size) {
    if (any(lessThan(p, ivec2(0))) || any(greaterThanEqual(p, size))) return 0.0;
    return texelFetch(t_current, p, 0).r;
}

void main() {
    if (textureLod(t_water, uv, 0.0).r < 0.5) {
        out_height = 0.0;
        return;
    }

    ivec2 size = textureSize(t_current, 0);
    ivec2 p = clamp(ivec2(floor(uv * vec2(size))), ivec2(0), size - 1);
    float here = texelFetch(t_current, p, 0).r;
    float before = control.y > 0.5 ? texelFetch(t_previous, p, 0).r : 0.0;
    float left = currentAt(p + ivec2(-1, 0), size);
    float right = currentAt(p + ivec2(1, 0), size);
    float down = currentAt(p + ivec2(0, -1), size);
    float up = currentAt(p + ivec2(0, 1), size);

    vec2 world_size = max(rect.zw - rect.xy, vec2(1e-4));
    vec2 cell = world_size / vec2(size);
    float dt = params.x;
    float speed = params.z;
    // Respect the explicit 2-D CFL bound even for unusually small world rectangles.
    vec2 weight = pow(speed * dt / cell, vec2(2.0));
    float total = weight.x + weight.y;
    if (total > 0.45) weight *= 0.45 / total;
    float lap = weight.x * (left + right - 2.0 * here) + weight.y * (down + up - 2.0 * here);
    float impulse = control.x > 0.5 ? texelFetch(t_impulse, p, 0).r : 0.0;
    float attenuation = exp(-max(params.y, 0.0) * dt);
    float next_height = (2.0 * here - before + lap + impulse) * attenuation;
    out_height = clamp(next_height, -params.w, params.w);
}
