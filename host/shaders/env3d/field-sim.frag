#version 450
// The interaction field's step (docs/3d.md "Interaction field (G3-5a)"): a shallow-water sim in one fragment pass over the
// last state, written to the next. R = carved (0 rest, 1 cleared, < 0 piled), GB = velocity in uv/s, A reserved (0).
// The fog height is h = 1 - R. Velocity moves it (continuity), height differences push it back (pressure), a stamp carves
// and stirs it, and it relaxes to rest by itself (refill).
//
// Ported from "Cheap Interactive Ground Fog" by OrdinaryCicada (CC0), fog_trail.gdshader: the sim, the vorticity
// confinement, the capsule brush and the burst ring are that shader's; the body mask camera is replaced by the disc and
// capsule stamps (a stamp carves by its own shape), and the window scroll is the same read-shifted-by-the-scroll.
layout(location=0) in vec2 uv;
layout(location=0) out vec4 out_state;
layout(set=2,binding=0) uniform sampler2D t_prev;
layout(set=3,binding=0,std140) uniform Params {
    vec4 a;          // x: dt, y: refill rate (1/s), z: velocity damping (1/s), w: diffusion 0..1
    vec4 b;          // x: wave speed (uv/s), y: vorticity confinement (uv), z: carve rate (1/s), w: inject rate (1/s)
    vec4 c;          // xy: the window's scroll since the last step (uv), z: push speed (uv/s), w: push reach (uv)
    vec4 d;          // x: 1 / resolution, y: stamp count, z: drag 0..1, w: 1 to ignore the previous state (a reset)
    vec4 rim;        // xy: world origin, z: size (0: legacy), w: refill per texel this pass
    // Three vec4 per stamp: [0] xy from, zw to (uv); [1] x radius (uv), y strength, zw velocity (uv/s);
    // For a burst, [1].z is the signed tangential push as a fraction of the outward speed.
    // [2] x kind (0 capsule, 1 disc, 2 ring), y disc softness or ring width (uv), z ring pile 0..1 (0 = none), w ring push speed (uv/s).
    vec4 stamps[192];
    // The stamps whose reach touches each column and each row of the tile grid (field3d.zig `tile_count`): bit i of (x low, y high)
    // is stamp i. A texel visits only the stamps of its column and row masks, in order.
    uvec4 tile_cols[16];
    uvec4 tile_rows[16];
};

// smoothstep with its edges in order: equal edges (a zero radius, softness or wave speed) are 0/0 in smoothstep.
float sstep(float a, float b, float x) {
    return smoothstep(a, max(b, a + 1e-6), x);
}

// Outside the window the field is at rest: nobody has been there yet.
vec4 prevAt(vec2 p) {
    if (d.w > 0.5 || any(lessThan(p, vec2(0.0))) || any(greaterThan(p, vec2(1.0)))) return vec4(0.0);
    return textureLod(t_prev, p, 0.0);
}

float rimHash(vec2 cell) {
    vec3 p = fract(vec3(cell.xyx) * 0.1031);
    p += dot(p, p.yzx + 33.33);
    return fract((p.x + p.y) * p.z);
}

float rimNoise(vec2 world) {
    vec2 p = world * 1.35;
    vec2 i = floor(p), f = fract(p);
    vec2 w = f * f * (3.0 - 2.0 * f);
    return mix(mix(rimHash(i), rimHash(i + vec2(1.0, 0.0)), w.x),
               mix(rimHash(i + vec2(0.0, 1.0)), rimHash(i + 1.0), w.x), w.y);
}

const int tile_count = 16;

// Mirrored in field3d.zig for the pass count.
const float rim_span = 0.24;
const float rim_max_variation = 1.95;

void main() {
    float dt = a.x;
    vec2 px = vec2(d.x);
    // Keep the rim stencil wide enough to resolve the same front on fine grids. The refill blend
    // uses the spacing between those samples, so its rate still measures metres per second.
    vec2 span = rim.z > 0.0 ? max(px, vec2(rim_span / rim.z)) : px;
    vec2 base = uv + c.xy;
    vec4 previous = prevAt(base);
    vec2 vel = previous.gb;
    vec4 nl = prevAt(base - vec2(span.x, 0.0));
    vec4 nr = prevAt(base + vec2(span.x, 0.0));
    vec4 nd = prevAt(base - vec2(0.0, span.y));
    vec4 nu = prevAt(base + vec2(0.0, span.y));
    float div = (nr.g - nl.g) / (2.0 * span.x) + (nu.b - nd.b) / (2.0 * span.y);
    // The gradient of carved is minus the gradient of the height.
    vec2 grad_carved = vec2(nr.r - nl.r, nu.r - nd.r) / (2.0 * span);
    // Curl at the four neighbours with a wider stencil.
    vec2 c0 = vel;
    vec2 r2 = prevAt(base + vec2(2.0 * span.x, 0.0)).gb;
    vec2 l2 = prevAt(base - vec2(2.0 * span.x, 0.0)).gb;
    vec2 u2 = prevAt(base + vec2(0.0, 2.0 * span.y)).gb;
    vec2 d2 = prevAt(base - vec2(0.0, 2.0 * span.y)).gb;
    vec3 ru = prevAt(base + span).rgb;
    vec3 rd = prevAt(base + vec2(span.x, -span.y)).rgb;
    vec3 lu = prevAt(base + vec2(-span.x, span.y)).rgb;
    vec3 ld = prevAt(base - span).rgb;
    vec2 inv2 = 1.0 / (2.0 * span);
    float curl = (nr.b - nl.b) * inv2.x - (nu.g - nd.g) * inv2.y;
    float curl_r = (r2.y - c0.y) * inv2.x - (ru.g - rd.g) * inv2.y;
    float curl_l = (c0.y - l2.y) * inv2.x - (lu.g - ld.g) * inv2.y;
    float curl_u = (ru.b - lu.b) * inv2.x - (u2.x - c0.x) * inv2.y;
    float curl_d = (rd.b - ld.b) * inv2.x - (c0.x - d2.x) * inv2.y;
    // Points toward the stronger eddies; the force spins the flow around them so they do not die out.
    vec2 grad_curl = vec2(abs(curl_r) - abs(curl_l), abs(curl_u) - abs(curl_d));
    vec2 n_curl = grad_curl / max(length(grad_curl), 1e-5);
    vec2 confinement = b.y * vec2(n_curl.y, -n_curl.x) * curl;

    // Semi-Lagrangian advection plus a little blur: look back where the fog came from.
    vec2 src = base - vel * dt;
    vec4 here = previous;
    vec4 sr = nr;
    vec4 sl = nl;
    vec4 su = nu;
    vec4 sd = nd;
    // Without flow src is base, and these are the taps above: only a moving texel fetches them again.
    if (any(notEqual(src, base))) {
        here = prevAt(src);
        sr = prevAt(src + vec2(span.x, 0.0));
        sl = prevAt(src - vec2(span.x, 0.0));
        su = prevAt(src + vec2(0.0, span.y));
        sd = prevAt(src - vec2(0.0, span.y));
    }
    vec4 around = (sr + sl + su + sd) * 0.25;
    float blur = rim.z > 0.0 ? min(a.w * 60.0 * dt, 1.0) : a.w;
    vec4 s = mix(here, around, blur);

    // Continuity: spreading flow thins the fog and converging flow piles it up.
    float h = 1.0 - s.r;
    float carved = 1.0 - max(h - h * div * dt, 0.0);
    if (rim.z > 0.0 && carved > 0.0) {
        // An upwind step toward adjacent fog. A flat clear interior has no gradient and stays clear until the front reaches it.
        // Follow the advected carve and reuse its axial taps. The pressure stencil already covers the diagonals at rest.
        float axis_donor = min(min(sr.r, sl.r), min(su.r, sd.r));
        float diagonal_donor = min(min(ru.r, rd.r), min(lu.r, ld.r));
        if (any(notEqual(src, base))) {
            diagonal_donor = min(min(prevAt(src + span).r, prevAt(src + vec2(span.x, -span.y)).r),
                                 min(prevAt(src + vec2(-span.x, span.y)).r, prevAt(src - span).r));
        }
        float gradient = max(here.r - axis_donor, (here.r - diagonal_donor) * 0.70710678);
        if (gradient > 0.0) {
            vec2 world = rim.xy + uv * rim.z;
            float variation = mix(0.30, rim_max_variation, rimNoise(world));
            float k = min(rim.w * variation * (px.x / span.x), 1.0);
            carved = max(0.0, carved - k * gradient);
        }
    } else {
        // Piles still settle in place. With rim refill off this also relaxes every texel of a hole.
        carved *= exp(-a.y * dt);
    }
    vec2 v = (s.gb + (b.x * b.x * grad_carved + confinement) * dt) * exp(-a.z * dt);

    float carve_k = 1.0 - exp(-b.z * dt);
    float inject_k = 1.0 - exp(-b.w * dt);
    float burst_k = 1.0 - exp(-12.0 * dt);
    // This texel's stamps: those whose reach box touches its tile, in stamp order (the order the stamps were pushed in).
    ivec2 tile = ivec2(clamp(floor(uv * float(tile_count)), vec2(0.0), vec2(float(tile_count - 1))));
    uvec2 mask = tile_cols[tile.x].xy & tile_rows[tile.y].xy;
    while ((mask.x | mask.y) != 0u) {
        int i;
        if (mask.x != 0u) {
            i = findLSB(mask.x);
            mask.x &= mask.x - 1u;
        } else {
            i = 32 + findLSB(mask.y);
            mask.y &= mask.y - 1u;
        }
        vec4 s0 = stamps[i * 3];
        vec4 s1 = stamps[i * 3 + 1];
        vec4 s2 = stamps[i * 3 + 2];
        // Past a stamp's reach (the capsule's shove, the disc's rim or the ring's outer tail) it does nothing. Each kind rejects
        // with the cheapest test first (a box, a squared distance): a texel meets most of the stamps outside their reach, and a
        // GPU runs a block of texels together, so the work a stamp costs there is what a rejection leaves.
        if (s2.x < 0.5) {
            float reach = s1.x * 2.0 + c.w + px.x;
            vec2 lo = min(s0.xy, s0.zw) - reach;
            vec2 hi = max(s0.xy, s0.zw) + reach;
            if (any(lessThan(uv, lo)) || any(greaterThan(uv, hi))) continue;
            vec2 ab = s0.zw - s0.xy;
            float t = clamp(dot(uv - s0.xy, ab) / max(dot(ab, ab), 1e-12), 0.0, 1.0);
            vec2 offset = uv - (s0.xy + ab * t);
            float dist = length(offset);
            if (dist > reach) continue;
            // Capsule: carves its own shape, and drags the fog along and shoves it out as fast as the body moves (capped at
            // the push speed); a body that stands still leaves the flow alone.
            float cover = 1.0 - sstep(s1.x * 0.7, s1.x * 1.1 + px.x, dist);
            carved = mix(carved, 1.0, cover * s1.y * carve_k);
            float m = (1.0 - sstep(s1.x, s1.x * 2.0 + c.w, dist)) * s1.y;
            float speed = length(s1.zw);
            m *= sstep(0.0, b.x, speed);
            vec2 outward = offset / max(dist, 1e-5);
            v = mix(v, s1.zw * d.z + outward * min(speed, c.z), m * inject_k);
        } else if (s2.x < 1.5) {
            // Disc: a sustained clear, full inside and soft toward the rim.
            vec2 from = uv - s0.xy;
            float dist2 = dot(from, from);
            if (dist2 > s1.x * s1.x) continue;
            float cover = 1.0 - sstep(s1.x * (1.0 - s2.y), s1.x, sqrt(dist2));
            carved = mix(carved, 1.0, cover * s1.y * carve_k);
        } else {
            // Ring: a burst's front pushes outward and clears inside, so the fog piles at the rim.
            vec2 from = uv - s0.xy;
            float outer = s1.x + (rim.z > 0.0 ? 4.0 : 3.0) * s2.y;
            float dist2 = dot(from, from);
            if (dist2 > outer * outer) continue;
            float rd0 = sqrt(dist2);
            vec2 out_dir = (uv - s0.xy) / max(rd0, 1e-5);
            // exp(-x * x), not pow(x, 2): pow of a negative base is undefined (NaN on real drivers), and a NaN stays in the field.
            float ring_x = (rd0 - s1.x) / max(s2.y, 1e-5);
            float front = ring_x;
            float crest = 0.5;
            float crest_blend = 0.0;
            if (rim.z > 0.0 && s2.z > 0.0 && ring_x > -2.5) {
                crest_blend = smoothstep(-2.5, -1.5, ring_x);
                crest = mix(0.5, rimNoise(rim.xy + uv * rim.z), crest_blend);
                front -= 1.8 * (crest - 0.5);
            }
            float ring = exp(-front * front);
            vec2 push_dir = out_dir;
            if (s1.z != 0.0) push_dir += vec2(-out_dir.y, out_dir.x) * s1.z;
            if (rim.z > 0.0) push_dir *= mix(0.65, 1.35, crest);
            v = mix(v, push_dir * s2.w, ring * s1.y * burst_k);
            float inner = rim.z > 0.0 ? 0.78 : 0.4;
            float clear_k = rim.z > 0.0 ? carve_k : burst_k;
            carved = mix(carved, 1.0, (1.0 - sstep(s1.x * inner, s1.x, rd0)) * s1.y * clear_k);
            // A landing poof: the rim also heaps up to -pile (carved < 0 is fog above rest). Off at 0.
            if (s2.z > 0.0) {
                float pile_weight = ring * burst_k;
                if (crest_blend > 0.0) {
                    // Deposit displaced fog just outside the clearing front, with a corrugated crest.
                    float lip = front - 0.52;
                    pile_weight = mix(pile_weight, exp(-lip * lip * 1.4) * (1.0 - exp(-38.0 * dt)), crest_blend);
                }
                // Keep the original product order for the default path.
                carved = mix(carved, -s2.z, rim.z > 0.0 ? pile_weight * s1.y : ring * s1.y * burst_k);
            }
        }
    }

    v *= min(1.0, 0.5 / max(length(v), 1e-5));
    out_state = vec4(clamp(carved, -1.0, 1.0), v, 0.0);
}
