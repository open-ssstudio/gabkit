#version 310 es
// A 2D shape (docs/host.md, "2D shapes"): one quad from quad.vert, drawn from a distance field. No texture.
//
// The quad's vertex data, as `gpu.shape2d.Quad` writes it:
//   texcoord       local pixels from the shape's centre (the quad is turned with the shape, so this is the shape's own frame;
//                  with `pixel` the quad is axis aligned and mode.yz turn it into the shape's frame here)
//   color          the shape's colour (the gradient's start)
//   mode.x         flags: 1 arc, 2 dash, 4 additive, 8 ellipse, 16 round arc caps, 32 dash around a ring, bits 6-7 gradient, 256 and 512 pixel centre on a corner
//   mode.yz        cosine and sine of the turn from texcoord's frame into the shape's
//   mode.w         art pixel size, 0 for smooth edges
//   outlineColor   the gradient's end colour
//   shadowColor    half width, half height, corner radius, stroke
//   offsetAndBold  dash on, period, phase; or an arc's half sweep as cosine and sine
// The shape is a rounded box (a disc is one with the corner at the radius), or an ellipse. A stroke keeps a band inside its
// edge, an arc cuts it to a wedge pointing up, a dash cuts it along the line or the ring. Smooth coverage is one pixel wide:
// the distance in pixels, clamped. Pixel coverage is all or nothing at the middle of each art pixel. Premultiplied output;
// additive writes alpha 0, which the premultiplied blend turns into an add.
precision highp float;
precision highp int;
layout(location=0) in highp vec2 texcoord;
layout(location=1) in vec4 color;
layout(location=2) flat in vec4 mode;
layout(location=3) flat in vec4 outlineColor;
layout(location=4) flat in vec4 shadowColor;
layout(location=5) flat in vec3 offsetAndBold;
layout(location=0) out vec4 pixel;

const uint ARC = 1u;
const uint DASH = 2u;
const uint ADDITIVE = 4u;
const uint ELLIPSE = 8u;
const uint ROUND = 16u;
const uint RING_DASH = 32u;

// The distance to a box of half size `h` with corners of radius `c`, negative inside.
float roundedBox(vec2 p, vec2 h, float c) {
    vec2 q = abs(p) - h + c;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - c;
}

// The offset from the middle of the nearest dash, for dashes of length `on` every `period` along `s`.
float dashOffset(float s, float on, float period) {
    return mod(s + 0.5 * (period - on), period) - 0.5 * period;
}

void main() {
    uint flags = uint(mode.x + 0.5);
    float art = mode.w;
    // One pixel of the target, in the shape's units. Read before any branch: derivatives need uniform control flow.
    float w = length(vec2(dFdx(texcoord.x), dFdy(texcoord.x)));
    // The art pixel under this pixel's centre, as an offset from the shape's centre. The centre is the middle of an art pixel,
    // or a corner between four on an axis flagged 256 (x) or 512 (y). A pixel centre can sit exactly on the edge between two
    // art pixels (every other pixel at 2.5x): the nudge decides such a tie the same way on every GPU, toward the art pixel on
    // the right or below.
    vec2 e = vec2((flags & 256u) != 0u ? 0.0 : 0.5, (flags & 512u) != 0u ? 0.0 : 0.5);
    vec2 uv = art > 0.0 ? (floor(texcoord / art + e + 0.001) + (0.5 - e)) * art : texcoord;
    vec2 p = vec2(mode.y * uv.x + mode.z * uv.y, -mode.z * uv.x + mode.y * uv.y);
    vec2 h = shadowColor.xy;
    float corner = shadowColor.z;
    float stroke = shadowColor.w;

    float d;
    if ((flags & ELLIPSE) != 0u) {
        // The first-order distance to an ellipse: exact on the edge, close near it.
        float k0 = length(p / h);
        float k1 = length(p / (h * h));
        d = k1 > 1e-6 ? k0 * (k0 - 1.0) / k1 : -min(h.x, h.y);
    } else {
        d = roundedBox(p, h, corner);
    }
    if (stroke > 0.0) d = max(d, -d - stroke);

    if ((flags & DASH) != 0u) {
        float on = offsetAndBold.x;
        float period = offsetAndBold.y;
        if ((flags & RING_DASH) != 0u) {
            float mid = h.x - 0.5 * stroke;
            // The nudge keeps atan defined at the exact centre, where the dash is clipped away by the stroke anyway.
            float s = atan(p.y, p.x + 1e-20) * mid + offsetAndBold.z;
            d = max(d, abs(dashOffset(s, on, period)) - 0.5 * on);
        } else {
            // On a line `corner` is the half width with round caps and zero without: a dash is a rounded box in its own
            // frame, and the whole line's own shape still clips it.
            vec2 q = vec2(dashOffset(p.x + offsetAndBold.z, on, period), p.y);
            d = max(d, roundedBox(q, vec2(0.5 * on + corner, h.y), corner));
        }
    }

    if ((flags & ARC) != 0u) {
        // Fold the wedge's two sides onto one, with its middle pointing along +y, and cut along the edge.
        // The cut is the distance to the wedge's side, a ray from the centre, so it holds for any sweep up to a full turn:
        // the side leaves along (sin, cos) of the half sweep and the outside is the side of (cos, -sin).
        vec2 q = vec2(abs(p.x), -p.y);
        vec2 side = vec2(offsetAndBold.y, offsetAndBold.x);
        float cut = length(q - side * max(dot(q, side), 0.0)) * sign(dot(q, vec2(offsetAndBold.x, -offsetAndBold.y)));
        d = max(d, cut);
        if ((flags & ROUND) != 0u) {
            float mid = h.x - 0.5 * stroke;
            vec2 end = vec2(mid * offsetAndBold.y, mid * offsetAndBold.x);
            d = min(d, length(q - end) - 0.5 * stroke);
        }
    }

    vec4 col = color;
    uint g = (flags >> 6) & 3u;
    if (g != 0u) {
        float t = g == 1u ? p.y / (2.0 * h.y) + 0.5 : (g == 2u ? p.x / (2.0 * h.x) + 0.5 : length(p / h));
        col = mix(color, outlineColor, clamp(t, 0.0, 1.0));
    }

    float cover = art > 0.0 ? step(d, 0.0) : clamp(0.5 - d / w, 0.0, 1.0);
    float a = col.a * cover;
    pixel = vec4(col.rgb * a, (flags & ADDITIVE) != 0u ? 0.0 : a);
}
