#version 450
// The interaction field's crowd splat: one disc per point, blended into the state texture the sim pass just wrote (LOAD).
// Two pipelines draw it with a colour write mask: mode 0 writes R only (carve: blend src * a + dst * (1 - a) is the sim's
// mix(carved, 1, a)), mode 1 writes GB only (velocity: the capsule brush's drag toward the point's velocity plus an outward
// shove, gated by speed so a standing point does not damp the flow). A is never written (rain reserves it).
layout(location=0) in vec2 rel;
layout(location=1) flat in vec2 vel;
layout(location=0) out vec4 out_c;
layout(set=3,binding=0,std140) uniform Splat {
    vec4 a;          // x: mode (0 carve, 1 velocity), y: radius (uv), z: alpha gain (strength * (1 - exp(-rate * dt))), w: one texel (uv)
    vec4 b;          // x: drag 0..1, y: push speed (uv/s), z: speed gate (uv/s: the wave speed), w: push reach (uv)
};

// smoothstep with its edges in order (as field-sim.frag).
float sstep(float lo, float hi, float x) {
    return smoothstep(lo, max(hi, lo + 1e-6), x);
}

void main() {
    float r = a.y;
    float dist = length(rel);
    if (a.x < 0.5) {
        float cover = 1.0 - sstep(r * 0.7, r * 1.1 + a.w, dist);
        out_c = vec4(1.0, 0.0, 0.0, cover * a.z);
    } else {
        float speed = length(vel);
        float m = (1.0 - sstep(r, r * 2.0 + b.w, dist)) * sstep(0.0, b.z, speed);
        vec2 outward = rel / max(dist, 1e-5);
        vec2 t = vel * b.x + outward * min(speed, b.y);
        // Below the sim's own 0.5 uv/s clamp, so the clamp is never what limits it.
        t *= min(1.0, 0.45 / max(length(t), 1e-5));
        out_c = vec4(0.0, t, m * a.z);
    }
}
