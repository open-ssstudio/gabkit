// Sharp pixel-art sampling for sprites (`Filter.sharp`), included by sprite.frag and sprite-straight.frag under
// -DSPRITE_SHARP. Pair it with a bilinear sampler and a vertex stage that writes the sprite's source bounds
// (quad-material.vert or sprite-instanced-material.vert).
//
// Every art pixel stays flat, and only a band about one screen pixel wide around each texel edge is blended. The maths
// is `post.zig` `reference.sharpBilinear`, per texture axis, with the scale taken from the screen-space derivatives so
// rotated, flipped and scaled sprites work. Below one screen pixel per texel the scale is 1 and the result is plain
// bilinear (trilinear with mips). The position is kept between the centres of the first and last texel the sprite's source
// rectangle touches, so a sprite in an atlas never blends in its neighbour.
layout(location=4) flat in vec4 region; // x0, y0, x1, y1 of the sprite's source rectangle, in texels

vec2 sharpUv(vec2 uv, vec2 size) {
    vec2 texel = uv * size;
    // Texels under one screen pixel on each texture axis. The lower limit only keeps the division finite.
    vec2 footprint = clamp(fwidth(texel), vec2(1.0 / 1024.0), vec2(1.0));
    vec2 base = floor(texel);
    vec2 d = texel - base - 0.5;
    vec2 range = 0.5 - 0.5 * footprint;
    vec2 at = base + 0.5 + (d - clamp(d, -range, range)) / footprint;
    // The centres of the texels the rectangle touches (a sliver of 1/64 texel does not count, as the rectangle's edge may
    // be fractional). A rectangle under one texel, or with no width, reads the centre of its one texel.
    vec2 lo = floor(region.xy + 1.0 / 64.0) + 0.5;
    vec2 hi = max(lo, ceil(region.zw - 1.0 / 64.0) - 0.5);
    return clamp(at, lo, hi) / size;
}
