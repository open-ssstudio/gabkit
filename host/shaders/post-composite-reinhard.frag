#version 310 es
// The Reinhard composite (an example of the composite override, docs/host.md "Replace the composite"): the world plus the bloom slot, the
// renderer's exposure, an extended Reinhard tonemap with a configurable white point, the renderer's vignette and flash, written opaque. It
// has no grade, grain or posterize: an override drops what it does not draw. Like the built-in tonemaps it works on linear light (the encoded
// value decoded with gamma 2.2, and encoded again), and it scrubs the world sample first (NaN becomes 0, values clamp to 65000), so a stray
// Inf cannot reach the screen. Every division has a positive divisor, and no power or smoothstep is taken of an invalid value.
precision highp float;
precision highp sampler2D;
layout(location=0) in vec2 uv;
layout(location=0) out vec4 pixel;
layout(set=2,binding=0) uniform sampler2D world;
layout(set=2,binding=1) uniform sampler2D bloom;
layout(set=3,binding=0,std140) uniform Params {
    vec4 look;      // x: exposure (linear scale), y: white point squared (at least 0.01), z: bloom intensity (0 = none), w: unused
    vec4 vignette;  // rgb: colour, a: intensity
    vec4 shape;     // x: vignette radius, y: vignette end, zw: unused
    vec4 flash;     // rgb: colour, a: amount
};

float scrub1(float x, float hi) {
    // Bit patterns, not isnan(): Metal compiles with fast-math, which may assume no NaN and fold isnan() away.
    uint u = floatBitsToUint(x);
    uint b = u & 0x7fffffffu;
    if (b > 0x7f800000u) return 0.0;                       // NaN
    if (b == 0x7f800000u) return (u >> 31) != 0u ? 0.0 : hi; // -Inf, +Inf
    return clamp(x, 0.0, hi);
}

vec3 scrub(vec3 c) {
    return vec3(scrub1(c.r, 65000.0), scrub1(c.g, 65000.0), scrub1(c.b, 65000.0));
}

void main() {
    vec3 c = scrub(texture(world, uv).rgb);
    if (look.z > 0.0) c += scrub(texture(bloom, uv).rgb) * look.z;
    c = min(c * look.x, vec3(65000.0));
    // Extended Reinhard on linear light: L (1 + L / W^2) / (1 + L), which maps the white point to 1.
    vec3 lin = pow(c, vec3(2.2));
    vec3 mapped = lin * (1.0 + lin / max(look.y, 0.01)) / (1.0 + lin);
    c = pow(mapped, vec3(1.0 / 2.2));
    if (vignette.a > 0.0) {
        float d = length(uv - vec2(0.5)) * 1.41421356;
        float t = shape.y > shape.x ? smoothstep(shape.x, shape.y, d) : step(shape.y, d);
        c = mix(c, vignette.rgb, t * vignette.a);
    }
    if (flash.a > 0.0) c = mix(c, flash.rgb, flash.a);
    pixel = vec4(clamp(c, 0.0, 1.0), 1.0);
}
