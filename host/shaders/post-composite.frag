#version 310 es
// The final post pass: world + bloom, colour grade, vignette, flash, in that order, written opaque to the primary
// target. Each effect is skipped by a uniform branch when its amount is zero (the branch is uniform across the draw).
// Colour maths is mediump; coordinates and the LUT lookup stay highp (a 1024 x 32 strip needs more than half precision).
precision mediump float;
precision highp sampler2D;
layout(location=0) in highp vec2 uv;
layout(location=0) out vec4 pixel;
layout(set=2,binding=0) uniform sampler2D world;
layout(set=2,binding=1) uniform sampler2D bloom;
layout(set=2,binding=2) uniform sampler2D lut;
layout(set=3,binding=0,std140) uniform Params {
    vec4 flash;      // rgb: colour, a: amount
    vec4 vignette;   // rgb: colour, a: intensity
    vec4 shape;      // x: vignette radius, y: vignette end (radius + softness), z: bloom intensity, w: grade strength
    vec4 grade;      // x: LUT size N (the strip is N * N wide, N high), yzw unused
};

// Trilinear lookup in an N x N x N cube laid out as N slices side by side (x: slice * N + red, y: green, slice: blue).
vec3 gradeColor(vec3 c) {
    highp float n = grade.x;
    highp vec3 p = clamp(c, 0.0, 1.0) * (n - 1.0);
    highp float slice = min(floor(p.b), n - 2.0);
    highp float t = p.b - slice;
    highp vec2 inv = vec2(1.0 / (n * n), 1.0 / n);
    highp float y = (p.g + 0.5) * inv.y;
    highp float x0 = (slice * n + p.r + 0.5) * inv.x;
    highp float x1 = x0 + n * inv.x;
    return mix(texture(lut, vec2(x0, y)).rgb, texture(lut, vec2(x1, y)).rgb, t);
}

void main() {
    vec3 c = texture(world, uv).rgb;
    if (shape.z > 0.0) c += texture(bloom, uv).rgb * shape.z;
    if (shape.w > 0.0) c = mix(c, gradeColor(c), shape.w);
    if (vignette.a > 0.0) {
        // 0 at the centre, 1 in the corners, so the shape follows the screen's aspect.
        highp float d = length(uv - vec2(0.5)) * 1.41421356;
        c = mix(c, vignette.rgb, smoothstep(shape.x, shape.y, d) * vignette.a);
    }
    if (flash.a > 0.0) c = mix(c, flash.rgb, flash.a);
    pixel = vec4(clamp(c, 0.0, 1.0), 1.0);
}
