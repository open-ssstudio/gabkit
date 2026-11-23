#version 450
layout(location=0) out vec2 texcoord;
layout(location=1) out vec4 color;
layout(location=2) flat out vec4 mode;
layout(location=3) flat out vec4 flash;
#ifdef GABKIT_MATERIAL
// Sprite-material pipelines only (sprite-instanced-material.vert): the region bounds in texels.
layout(location=4) flat out vec4 region;
#endif
layout(set=1,binding=0,std140) uniform Layer {
    vec4 view;      // pixelToClip, origin (target pixels)
    vec4 sheet;     // layer scale, 1 / texture size, material padding in texels (material variant only)
    vec4 tint;
    vec4 flashColor;
    uvec4 counts;   // first instance, region count, blend code, snap
};
// SpriteInstance: x, y, scale, then region | flags << 16 | flash << 24.
layout(set=0,binding=0,std430) readonly buffer Regions { uint regions[]; };
layout(set=0,binding=1,std430) readonly buffer Instances { uint instances[]; };

// Same triangles as the quad index buffer: corner bit 0 selects x, bit 1 selects y.
const uint order[6] = uint[6](0u, 2u, 1u, 2u, 3u, 1u);

// Mirrors snapScaledEdges in batch.zig.
vec2 snapEdges(float origin, float size) {
    float extent = abs(size);
    float low = floor(origin + (size - extent) * 0.5 + 0.5);
    return size < 0.0 ? vec2(low + extent, low) : vec2(low, low + extent);
}

void main() {
    uint vertex = uint(gl_VertexIndex);
    uint at = (counts.x + vertex / 6u) * 4u;
    uint corner = order[vertex % 6u];
    vec2 anchor = vec2(uintBitsToFloat(instances[at]), uintBitsToFloat(instances[at + 1u]));
    float scale = uintBitsToFloat(instances[at + 2u]);
    uint bits = instances[at + 3u];
    bool flip = (bits & 0x10000u) != 0u;
    uint weight = bits >> 24;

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

    // SpriteSet.quad at (origin + anchor * layer scale, scale * layer scale), in the CPU's operation
    // order; precise stops fused multiply-adds from moving snap and coverage edges.
    vec2 offset = trim - pivot;
    offset.x = flip ? -offset.x - size.x : offset.x;
#ifdef GABKIT_MATERIAL
    // The region's own bounds in texels, for materials that clamp to it; then grow the quad by the material's
    // padding on every side. The padding grows the quad before the snap, so toggling it can move a snapped,
    // non-integer-scaled sprite by a pixel (docs/host.md, "Sprite materials").
    region = vec4(src, src + size);
    offset -= sheet.w;
    size += 2.0 * sheet.w;
    src -= sheet.w;
#endif
    float s = scale * sheet.x;
    precise vec2 at_pixel = view.zw + anchor * sheet.x;
    precise vec2 low = at_pixel + offset * s;
    precise vec2 extent = size * s;
    vec2 xs = counts.w != 0u ? snapEdges(low.x, extent.x) : vec2(low.x, low.x + extent.x);
    vec2 ys = counts.w != 0u ? snapEdges(low.y, extent.y) : vec2(low.y, low.y + extent.y);
    uint ix = corner & 1u;
    uint iy = corner >> 1;
    vec2 pixel = vec2(xs[ix], ys[iy]);

    vec2 u = flip ? vec2(src.x + size.x, src.x) : vec2(src.x, src.x + size.x);
    vec2 v = vec2(src.y, src.y + size.y);
    texcoord = vec2(u[ix], v[iy]) * sheet.yz;
    color = tint;
    mode = vec4(float(counts.z), 0.0, 0.0, float(w0 & 65535u));
    flash = weight == 0u ? vec4(0.0) : vec4(flashColor.rgb, float(weight) / 255.0);
    gl_Position = vec4(pixel * view.xy + vec2(-1.0, 1.0), 0.0, 1.0);
}
