#version 450
layout(location=0) out vec2 texcoord;
layout(location=1) out vec4 color;
layout(location=2) flat out vec4 mode;
layout(location=3) flat out vec4 flash;
// The sprite-material varyings (material.glsl, GABKIT_MATERIAL_ABI 1) are the same set sprite-instanced-material.vert
// writes, so one compiled material shader draws sprite layers and particle layers alike.
layout(location=4) flat out vec4 region;
layout(set=1,binding=0,std140) uniform Layer {
    vec4 view;      // pixelToClip, origin (target pixels)
    vec4 sheet;     // layer scale, 1 / texture size, material padding in texels
    vec4 tint;
    vec4 flashColor; // only the rgb is read (it is black: the particle layer's weight carries no colour)
    uvec4 counts;   // first instance, region count, blend code, snap
};
// ParticleInstance, 8 words: x, y, scale, rotation, region | flags << 16, tint rgba8, scale_y, reserved. Material
// variant of sprite-particle.vert (this file; `reserved` bits 0..7 are the per-instance material weight, the role
// SpriteInstance.flash plays for sprites). The region lookup, clamp, snap and order are textually identical to
// sprite-particle.vert; keep the two in step.
layout(set=0,binding=0,std430) readonly buffer Regions { uint regions[]; };
layout(set=0,binding=1,std430) readonly buffer Instances { uint instances[]; };

// The region lookup, clamp, snap and order below are textually identical to sprite-instanced.vert (an include would
// change that shader's committed artifacts); keep the two in step.
const uint order[6] = uint[6](0u, 2u, 1u, 2u, 3u, 1u);

// Mirrors snapScaledEdges in batch.zig.
vec2 snapEdges(float origin, float size) {
    float extent = abs(size);
    float low = floor(origin + (size - extent) * 0.5 + 0.5);
    return size < 0.0 ? vec2(low + extent, low) : vec2(low, low + extent);
}

void main() {
    uint vertex = uint(gl_VertexIndex);
    uint at = (counts.x + vertex / 6u) * 8u;
    uint corner = order[vertex % 6u];
    vec2 anchor = vec2(uintBitsToFloat(instances[at]), uintBitsToFloat(instances[at + 1u]));
    float scale = uintBitsToFloat(instances[at + 2u]);
    float rotation = uintBitsToFloat(instances[at + 3u]);
    uint bits = instances[at + 4u];
    bool flip = (bits & 0x10000u) != 0u;
    vec4 instanceTint = unpackUnorm4x8(instances[at + 5u]);
    float scaleY = uintBitsToFloat(instances[at + 6u]);
    if (scaleY == 0.0) scaleY = scale;
    uint weight = instances[at + 7u] & 255u;

    // Region words: page|x<<16, y|w<<16, h|trim_x<<16, trim_y|source_w<<16, ..., pivot_x, pivot_y.
    uint r = min(bits & 65535u, counts.y - 1u) * 7u;
    uint w0 = regions[r];
    uint w1 = regions[r + 1u];
    uint w2 = regions[r + 2u];
    uint w3 = regions[r + 3u];
    vec2 src = vec2(float(w0 >> 16), float(w1 & 65535u));
    vec2 size = vec2(float(w1 >> 16), float(w2 & 65535u));
    vec2 trim = vec2(float(w2 >> 16), float(w3 & 65535u));
    vec2 pivot = vec2(uintBitsToFloat(regions[r + 5u]), uintBitsToFloat(regions[r + 6u]));

    // Corner offsets from the pivot anchor: flip, then scale, then rotate about the anchor (radians, clockwise
    // positive in y-down target pixels). With no rotation this is SpriteSet.quad followed by Batch.quad, including
    // edge snapping. With a rotation, snap rounds the pivot anchor to a whole pixel (the quad then turns about it
    // unsnapped); that is not Batch.quad's rounding of a rotated sprite's top-left corner.
    vec2 offset = trim - pivot;
    offset.x = flip ? -offset.x - size.x : offset.x;
    // The region's own bounds in texels, for materials that clamp to it; then grow the quad by the material's padding
    // on every side, as sprite-instanced-material.vert does (before the snap).
    region = vec4(src, src + size);
    offset -= sheet.w;
    size += 2.0 * sheet.w;
    src -= sheet.w;
    vec2 k = vec2(scale, scaleY) * sheet.x;
    precise vec2 at_pixel = view.zw + anchor * sheet.x;
    uint ix = corner & 1u;
    uint iy = corner >> 1;
    vec2 pixel;
    if (rotation == 0.0) {
        precise vec2 low = at_pixel + offset * k;
        precise vec2 extent = size * k;
        vec2 xs = counts.w != 0u ? snapEdges(low.x, extent.x) : vec2(low.x, low.x + extent.x);
        vec2 ys = counts.w != 0u ? snapEdges(low.y, extent.y) : vec2(low.y, low.y + extent.y);
        pixel = vec2(xs[ix], ys[iy]);
    } else {
        if (counts.w != 0u) at_pixel = floor(at_pixel + 0.5);
        vec2 local = (offset + vec2(float(ix), float(iy)) * size) * k;
        float c = cos(rotation);
        float s = sin(rotation);
        pixel = at_pixel + vec2(local.x * c - local.y * s, local.x * s + local.y * c);
    }

    vec2 u = flip ? vec2(src.x + size.x, src.x) : vec2(src.x, src.x + size.x);
    vec2 v = vec2(src.y, src.y + size.y);
    texcoord = vec2(u[ix], v[iy]) * sheet.yz;
    // Per-instance tint is straight; premultiply it for the premultiplied blends (codes 0 and 3), like Batch.quad's
    // callers do on the CPU. The layer tint is already premultiplied by its owner when the blend is.
    if (counts.z == 0u || counts.z == 3u) instanceTint.rgb *= instanceTint.a;
    color = tint * instanceTint;
    mode = vec4(float(counts.z), 0.0, 0.0, float(w0 & 65535u));
    flash = weight == 0u ? vec4(0.0) : vec4(flashColor.rgb, float(weight) / 255.0);
    gl_Position = vec4(pixel * view.xy + vec2(-1.0, 1.0), 0.0, 1.0);
}
