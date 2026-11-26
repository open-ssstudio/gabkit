#version 310 es
// The shockwave post effect (an example of the post hook, docs/host.md "Post-processing hooks"): a ring that bends the picture outward.
// The ring is a gaussian of the distance to `center` (in screen heights, so it is round) around `radius`; inside it the lookup moves toward the
// centre by `strength` (a fraction of the screen height), so the picture bulges at the ring. A rim of 0 width, a centre on a pixel or a
// strength of 0 leaves the picture as it was.
precision mediump float;
precision highp sampler2D;
layout(location=0) in highp vec2 uv;
layout(location=0) out vec4 pixel;
layout(set=2,binding=0) uniform sampler2D scene;
layout(set=3,binding=0,std140) uniform Params {
    highp vec4 ring;    // xy: centre in uv, z: radius, w: half-width (both in screen heights, at least 0.0001)
    highp vec4 shape;   // x: strength (screen heights), y: aspect (width / height, at least 0.0001), zw: unused
};

void main() {
    highp vec2 d = uv - ring.xy;
    d.x *= shape.y;
    highp float dist = length(d);
    highp float k = (dist - ring.z) / ring.w;
    highp float amount = shape.x * exp(-k * k) * sign(k);
    highp vec2 dir = dist > 0.00001 ? d / dist : vec2(0.0);
    highp vec2 shift = dir * amount;
    shift.x /= shape.y;
    pixel = texture(scene, uv - shift);
}
