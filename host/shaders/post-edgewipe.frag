#version 310 es
// The edge wipe of a frame transition (defaults/edgewipe.zig, docs/host.md "Frame transitions"): the live frame and the frame snapshot, one
// revealed over the other behind a moving edge. The edge is straight or a sine wave (`geo`), with an optional band (a solid colour or a game's
// strip texture) on the revealing layer and a soft drop shadow on the layer below. Everything is in pixels of the target (origin top left, y
// down); the CPU has put the edge's position in `geo0.z`, so a progress of 0 shows only the layer below and 1 only the revealing layer, exactly
// (the pixels are fetched, not filtered, and the edge's margin keeps the band and the shadow off screen at both ends). No storage buffer.
precision highp float;
precision highp sampler2D;
layout(location=0) in highp vec2 uv;
layout(location=0) out vec4 pixel;
layout(set=2,binding=0) uniform sampler2D live;
layout(set=2,binding=1) uniform sampler2D snap;
layout(set=2,binding=2) uniform sampler2D strip;
layout(set=3,binding=0,std140) uniform Params {
    vec4 geo0;   // x, y: the direction the edge moves in (unit); z: the edge's position along it, px; w: wave amplitude, px
    vec4 geo1;   // x, y: along the edge (unit, perpendicular to the direction); z: wave number, rad/px; w: wave phase, rad
    vec4 band;   // band colour rgb and its opacity
    vec4 misc;   // x: band thickness, px; y: shadow reach, px; z: shadow opacity at the edge; w: 1 when the snapshot is the revealing layer
    vec4 opts;   // x: 1 when the band is the strip texture
};

void main() {
    vec2 frag = gl_FragCoord.xy;
    vec4 a = texelFetch(live, min(ivec2(frag), textureSize(live, 0) - 1), 0);
    vec4 b = texelFetch(snap, min(ivec2(frag), textureSize(snap, 0) - 1), 0);
    bool snap_reveals = misc.w > 0.5;
    vec4 top = snap_reveals ? b : a;
    vec4 under = snap_reveals ? a : b;

    float along = dot(frag, geo1.xy);
    float dist = dot(frag, geo0.xy) - (geo0.z + geo0.w * sin(along * geo1.z + geo1.w));

    // The revealing layer, with its band at the edge.
    vec3 over = top.rgb;
    if (misc.x > 0.0 && dist > -misc.x) {
        vec4 bc = band;
        if (opts.x > 0.5) {
            vec2 size = vec2(textureSize(strip, 0));
            float t = clamp((dist + misc.x) / misc.x, 0.0, 1.0);
            // An explicit level: this lookup sits in non-uniform control flow, where implicit derivatives are undefined.
            bc = textureLod(strip, vec2(fract(along / (misc.x * size.x / size.y)), t), 0.0);
            bc.a *= band.a;
        }
        over = mix(top.rgb, bc.rgb, bc.a);
    }

    // The layer below, darkened by the revealing layer's shadow.
    vec3 below = under.rgb;
    if (misc.y > 0.0) {
        float x = clamp(max(dist, 0.0) / misc.y, 0.0, 1.0);
        below *= 1.0 - misc.z * (1.0 - x) * (1.0 - x);
    }

    float cover = clamp(0.5 - dist, 0.0, 1.0);
    pixel = mix(vec4(below, under.a), vec4(over, top.a), cover);
}
