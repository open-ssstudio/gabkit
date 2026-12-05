// Soft masks for UI runs (docs/ui-stack.md "Soft masks", docs/host.md "Soft masks"). Included by the *-mask.frag
// shaders, which need `pixel` (their straight-alpha result) before they scale its alpha by softMask().
//
// A run lists up to two nested masks, outermost first. Each level carries the inverse affine from device pixels to the
// mask node's destination space and four knots per axis: where the destination space breaks (rectangle edges, and the
// nine-slice borders) and the texture coordinate at each knot. Between knots the map is linear, which is both a sprite
// (no inner knots) and a nine-slice. Outside the outer knots the mask is 0 (1 when inverted). No offscreen pass: the
// position comes from gl_FragCoord, in the target's pixels, and maskHead.xy scales it to the UI's logical pixels.
//
// Mask textures bind at set 2 beside the sprite: MASK_SAMPLER_BASE (default 1) and the next are level 0 as a 2D texture
// and as an array layer 0, the two after them level 1. The kind the level uses is in its flags; the other binding holds
// a placeholder. The uniform block is at set 3, binding MASK_UBO_BINDING (default 0). A material variant moves both
// (material.glsl, -DMATERIAL_MASKED): its parameter block is binding 0 and its auxiliary texture sampler 1.
#ifndef MASK_UBO_BINDING
#define MASK_UBO_BINDING 0
#endif
#ifndef MASK_SAMPLER_BASE
#define MASK_SAMPLER_BASE 1
#endif
struct MaskLevel {
    vec4 row0;  // xyz: u = dot(row0.xyz, vec3(pixel, 1)); w: the mask node's alpha
    vec4 row1;  // xyz: v likewise; w: flags (1 invert, 2 textured, 4 array texture)
    vec4 kx;    // destination-space knots along x
    vec4 ky;
    vec4 ux;    // texture coordinate at each x knot
    vec4 uy;
};
layout(set=3,binding=MASK_UBO_BINDING,std140) uniform Mask {
    vec4 maskHead;      // x, y: logical pixels per fragment pixel; z: levels in use (1 or 2)
    MaskLevel maskLevel[2];
};
layout(set=2,binding=MASK_SAMPLER_BASE) uniform sampler2D maskImage0;
layout(set=2,binding=MASK_SAMPLER_BASE+1) uniform sampler2DArray maskArray0;
layout(set=2,binding=MASK_SAMPLER_BASE+2) uniform sampler2D maskImage1;
layout(set=2,binding=MASK_SAMPLER_BASE+3) uniform sampler2DArray maskArray1;

float maskKnot(vec4 k, vec4 u, float p) {
    if (p < k.y) return mix(u.x, u.y, clamp((p - k.x) / max(k.y - k.x, 1e-6), 0.0, 1.0));
    if (p < k.z) return mix(u.y, u.z, clamp((p - k.y) / max(k.z - k.y, 1e-6), 0.0, 1.0));
    return mix(u.z, u.w, clamp((p - k.z) / max(k.w - k.z, 1e-6), 0.0, 1.0));
}

float maskCoverage(int level, vec2 pixel) {
    MaskLevel m = maskLevel[level];
    vec2 p = vec2(dot(m.row0.xyz, vec3(pixel, 1.0)), dot(m.row1.xyz, vec3(pixel, 1.0)));
    int flags = int(m.row1.w + 0.5);
    float a = 0.0;
    if (p.x >= m.kx.x && p.x <= m.kx.w && p.y >= m.ky.x && p.y <= m.ky.w) {
        a = m.row0.w;
        if ((flags & 2) != 0) {
            vec2 uv = vec2(maskKnot(m.kx, m.ux, p.x), maskKnot(m.ky, m.uy, p.y));
            float shape;
            if ((flags & 4) != 0)
                shape = level == 0 ? textureLod(maskArray0, vec3(uv, 0.0), 0.0).a : textureLod(maskArray1, vec3(uv, 0.0), 0.0).a;
            else
                shape = level == 0 ? textureLod(maskImage0, uv, 0.0).a : textureLod(maskImage1, uv, 0.0).a;
            a *= shape;
        }
    }
    return (flags & 1) != 0 ? 1.0 - a : a;
}

float softMask() {
    vec2 pixel = gl_FragCoord.xy * maskHead.xy;
    float coverage = maskCoverage(0, pixel);
    if (maskHead.z > 1.5) coverage *= maskCoverage(1, pixel);
    return coverage;
}
