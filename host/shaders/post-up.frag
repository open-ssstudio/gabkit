#version 310 es
// Bloom upsample, dual filter: eight taps (four edge midpoints once, four diagonals twice) from the smaller level,
// scaled by `scatter` and added to the larger level by the pipeline's additive blend.
precision mediump float;
precision highp sampler2D;
layout(location=0) in highp vec2 uv;
layout(location=0) out vec4 pixel;
layout(set=2,binding=0) uniform sampler2D source;
layout(set=3,binding=0,std140) uniform Params {
    vec4 texel;   // xy: half a source texel in uv, z: scatter (weight of this level), w unused
};

void main() {
    highp vec2 h = texel.xy;
    vec3 sum = texture(source, uv + vec2(-2.0 * h.x, 0.0)).rgb;
    sum += texture(source, uv + vec2(2.0 * h.x, 0.0)).rgb;
    sum += texture(source, uv + vec2(0.0, -2.0 * h.y)).rgb;
    sum += texture(source, uv + vec2(0.0, 2.0 * h.y)).rgb;
    sum += 2.0 * texture(source, uv + vec2(-h.x, -h.y)).rgb;
    sum += 2.0 * texture(source, uv + vec2(h.x, -h.y)).rgb;
    sum += 2.0 * texture(source, uv + vec2(-h.x, h.y)).rgb;
    sum += 2.0 * texture(source, uv + vec2(h.x, h.y)).rgb;
    pixel = vec4(sum * (texel.z / 12.0), 0.0);
}
