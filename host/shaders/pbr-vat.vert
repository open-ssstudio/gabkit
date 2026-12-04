#version 450
#extension GL_GOOGLE_include_directive : require
#include "classic-fog.glsl"
#include "pbr-flash.glsl"
// Vertex-animation-texture PBR mesh vertex stage (docs/3d.md "VAT crowds", docs/formats/vat.md). The vertex stream is
// the GKMS 40-byte vertex (position and normal are not read from it: they come from the atlas; the normal, tangent, uv
// and colour attributes of the bind pose are). The atlas is the GKVT texels (8 bytes each, RGBA16 little-endian) in a
// read-only storage buffer, read as integers and divided by 65535 here, so every texel is exact (SDL's GPU API takes no
// integer-format sampler): rgb the object-space position quantised over the mesh's box, a the octahedral normal (low
// byte x, high byte y). Texel i of frame f, vertex v is f * frame_vertices + v: a plain index into the buffer (the
// atlas rows are only how the file stores it). The per-instance record shares pbr.vert's 24-word layout, with the animation in
// words 16 to 22, computed on the CPU (the clip's frame arithmetic stays out of the shader): the two frames and the
// fraction of the first clip (16, 17, 18), of the optional second clip (19, 20, 21) and the weight of the second (22).
// The first clip's two frame words use the low 20 bits for the index and the high 12 for red/green flash.
// Float 23 holds packed blue/amount, with wading in its sign bit.
// A vertex's frame index is the index value (the draw's base vertex is 0), plus the primitive's base.
layout(location=0) in vec3 a_position;
layout(location=1) in vec4 a_normal;
layout(location=2) in vec4 a_tangent;
layout(location=3) in vec2 a_uv;
layout(location=4) in vec4 a_color;
#ifdef POOLED_CASTER
layout(location=7) in uint a_caster_record;
#endif
layout(location=0) out vec3 v_world;
layout(location=1) out mediump vec3 v_normal;
layout(location=2) out mediump vec4 v_tangent;
layout(location=3) out vec2 v_uv;
layout(location=4) out mediump vec4 v_color;
layout(location=5) flat out mediump vec2 v_override;
layout(location=6) flat out mediump vec3 v_emissive;
layout(location=7) out mediump float v_cfog;
layout(location=8) flat out mediump vec4 v_flash;
#ifdef CLIP
// Wading clip (docs/3d.md "Wading clip"), built as pbr-vat-clip.vert: an instance with the wade flag is clipped by the hardware below the
// world height `uintBitsToFloat(draw.y)`; every other instance writes a positive distance, which clips nothing.
out gl_PerVertex {
    vec4 gl_Position;
    float gl_ClipDistance[1];
};
#endif
// Packed frame words can have subnormal or NaN float encodings. Load them as integers to preserve their bits on Metal.
// The 24-word record as six uvec4 loads (words 4k to 4k + 3 in inst[at + k]).
layout(set=0,binding=0,std430) readonly buffer Instances { uvec4 inst[]; };
layout(set=0,binding=1,std430) readonly buffer Atlas { uvec2 texel[]; };
layout(set=1,binding=0,std140) uniform Scene {
    mat4 view_proj;
    uvec4 draw;      // x: first instance, z: vertices per frame, w: this primitive's first vertex in a frame
    vec4 bound_min;  // xyz: the quantisation box, w: 1 skips the normal and the tangent (a flat primitive, a shadow draw)
    vec4 bound_size;
    ClassicFog cfog; // zero but in a per-vertex distance fog's scene (docs/3d.md "Distance fog")
};

vec3 oct_decode(uint v) {
    vec2 p = vec2(float(v & 255u), float(v >> 8u)) * (2.0 / 255.0) - 1.0;
    vec3 n = vec3(p, 1.0 - abs(p.x) - abs(p.y));
    if (n.z < 0.0) n.xy = (1.0 - abs(n.yx)) * vec2(n.x >= 0.0 ? 1.0 : -1.0, n.y >= 0.0 ? 1.0 : -1.0);
    return normalize(n);
}

void fetch(uint frame, uint vertex, out vec3 pos, out vec3 nrm) {
    uint i = frame * draw.z + vertex;
    uvec2 t = texel[i]; // x: r | g << 16, y: b | a << 16 (the little-endian RGBA16 texel)
    uvec3 q = uvec3(t.x & 65535u, t.x >> 16u, t.y & 65535u);
    pos = bound_min.xyz + vec3(q) * (1.0 / 65535.0) * bound_size.xyz;
    nrm = bound_min.w > 0.5 ? vec3(0.0, 1.0, 0.0) : oct_decode(t.y >> 16u);
}

// Two frames of one clip, blended by the fraction.
void sample_clip(uint f0, uint f1, float frac, uint vertex, out vec3 pos, out vec3 nrm) {
    vec3 p0, n0, p1, n1;
    fetch(f0, vertex, p0, n0);
    fetch(f1, vertex, p1, n1);
    pos = mix(p0, p1, frac);
    nrm = mix(n0, n1, frac);
}

void main() {
#ifdef POOLED_CASTER
    uint at = a_caster_record * 6u;
#else
    uint at = (draw.x + uint(gl_InstanceIndex)) * 6u;
#endif
    uvec4 w0 = inst[at];
    uvec4 w1 = inst[at + 1u];
    uvec4 w2 = inst[at + 2u];
    uvec4 w3 = inst[at + 3u];
    uvec4 w4 = inst[at + 4u];
    uvec4 w5 = inst[at + 5u];
    vec3 c0 = uintBitsToFloat(w0.xyz);
    vec3 c1 = uintBitsToFloat(uvec3(w0.w, w1.xy));
    vec3 c2 = uintBitsToFloat(uvec3(w1.zw, w2.x));
    vec3 t = uintBitsToFloat(w2.yzw);
    vec4 tint = uintBitsToFloat(w3);
    uint vertex = draw.w + uint(gl_VertexIndex);
    vec3 pos, nrm;
    uint frame0 = w4.x; // word 16
    uint frame1 = w4.y;
    sample_clip(frame0 & 0xfffffu, frame1 & 0xfffffu, uintBitsToFloat(w4.z), vertex, pos, nrm);
    float blend = uintBitsToFloat(w5.z); // word 22
    if (blend > 0.0) {
        vec3 pos2, nrm2;
        sample_clip(uint(uintBitsToFloat(w4.w)), uint(uintBitsToFloat(w5.x)),
                    uintBitsToFloat(w5.y), vertex, pos2, nrm2);
        pos = mix(pos, pos2, blend);
        nrm = mix(nrm, nrm2, blend);
    }
    vec3 world = mat3(c0, c1, c2) * pos + t;
    v_world = world;
    if (bound_min.w > 0.5) {
        // A flat primitive (GKMS version 3) and every shadow draw: no normal is read or turned. The pixel stage derives the facet
        // normal, or the shadow shader needs none.
        v_normal = vec3(0.0, 1.0, 0.0);
        v_tangent = vec4(1.0, 0.0, 0.0, 1.0);
    } else {
        nrm = normalize(nrm);
        // The tangent follows the normal by the shortest rotation from the bind normal to it (twist about the normal is not
        // baked, so a normal-mapped crowd is approximate).
        vec3 a = a_normal.xyz;
        float c = dot(a, nrm);
        vec3 axis = cross(a, nrm);
        vec3 tg = a_tangent.xyz * c + cross(axis, a_tangent.xyz) + axis * (dot(axis, a_tangent.xyz) / (1.0 + c));
        if (c < -0.999) tg = -a_tangent.xyz;
        vec3 n0 = cross(c1, c2);
        float flip = dot(c0, n0) < 0.0 ? -1.0 : 1.0;
        mat3 normal_matrix = mat3(n0, cross(c2, c0), cross(c0, c1)) * flip;
        v_normal = normalize(normal_matrix * nrm); // unit: the instance scale squared would overflow a half float
        v_tangent = vec4(normalize(mat3(c0, c1, c2) * tg), a_tangent.w);
    }
    v_uv = a_uv;
    v_color = a_color * tint;
    v_override = vec2(-1.0);
    v_emissive = vec3(0.0);
    uint flash_ba = w5.w; // word 23
    v_flash = instanceFlash(float((frame0 >> 20u) << 12u | (frame1 >> 20u)), uintBitsToFloat(flash_ba & 0x7fffffffu));
#ifdef CLIP
    bool wade = (flash_ba & 0x80000000u) != 0u;
#endif
    v_cfog = cfog.mode.y > 0.5 ? classicFogFactor(cfog, world) : 0.0;
    gl_Position = view_proj * vec4(world, 1.0);
#ifdef CLIP
    gl_ClipDistance[0] = wade ? world.y - uintBitsToFloat(draw.y) : 1.0;
#endif
}
