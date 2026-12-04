#version 450
// Ground-truth ambient occlusion (docs/3d.md "Ambient occlusion"): a horizon search over a few screen-space slices through the
// depth buffer, after J. Jimenez, X. Wu, A. Pesce, A. Jarabo, "Practical Real-Time Strategies for Accurate Indirect Occlusion"
// (SIGGRAPH 2016) and the structure of Intel's XeGTAO (MIT licence; the notice follows): the cosine-weighted
// visibility integral of the arc between the two horizons, clamped to the normal's hemisphere, with the samples' influence
// fading out over the last part of the radius. Written from the paper and that public description. The normal comes from the depth
// (the neighbour closer in depth on each axis); the slice and step offsets rotate per pixel with an interleaved gradient noise, which
// ao-blur.frag removes. The taps read ao-depth.frag's texture of view depths at the occlusion's size (a quarter of the depth buffer's texels and one fetch each, no division); the pixel itself and the four neighbours its normal uses come from the depth buffer. Output: x the visibility (1 = open), y the pixel's view depth for the blur, -1e30 for no surface.
// XeGTAO (https://github.com/GameTechDev/XeGTAO), SPDX-License-Identifier: MIT. Its authors are Filip Strugar and Steve Mccalla.
// MIT License
//
// Copyright (C) 2016-2021, Intel Corporation
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.
layout(location=0) in vec2 uv;
layout(location=0) out vec4 out_ao;     // x: the visibility, y: the view depth of the pixel (-1e30 for none), read by ao-blur.frag
layout(set=2,binding=0) uniform sampler2D t_depth;
layout(set=2,binding=1) uniform sampler2D t_view;   // view z of the pixel (scale * i, scale * j) at texel (i, j), made by ao-depth.frag
layout(set=3,binding=0,std140) uniform Params {
    vec4 zmap;      // view z = (x + y * depth) / (z + w * depth) for the projection as the scene pass draws it (the viewport crop included)
    vec4 xmap;      // x: 1 / a, y: c / a, z: t / a, w: g, for clip.x = a * vx + c * vz + t and clip.w = g * vz + h
    vec4 ymap;      // the same for clip.y, w: h
    vec4 box;       // the viewport in target pixels: xy origin, zw size
    vec4 radius;    // x: radius in world units, y: intensity, z: falloff multiplier, w: falloff add (weight = saturate(dist * z + w))
    vec4 setup;     // x: 1 when orthographic, y: slices, z: steps per side, w: target pixels per AO texel (1 or 2), the tap lattice
    vec4 scale;     // x: pixels of radius per world unit (orthographic) or at view depth 1 (perspective), y: the largest radius in pixels
};

const float PI = 3.14159265359;
const float HALF_PI = 1.57079632679;

float noise2(vec2 p) {
    return fract(52.9829189 * fract(dot(p, vec2(0.06711056, 0.00583715))));
}

ivec2 clampPx(ivec2 p) {
    ivec2 lo = ivec2(floor(box.xy));
    ivec2 hi = ivec2(ceil(box.xy + box.zw)) - 1;
    return clamp(p, lo, hi);
}

// The view position of a pixel from its depth, by the structure of the projection (no rotation: a scale, a shear by the view z and
// a translation per axis) instead of a full matrix product.
vec3 viewOfZ(ivec2 px, float vz) {
    vec2 ndc = (vec2(px) + 0.5 - box.xy) / box.zw * 2.0 - 1.0;
    ndc.y = -ndc.y;
    float w = xmap.w * vz + ymap.w;
    return vec3(ndc.x * w * xmap.x - vz * xmap.y - xmap.z, ndc.y * w * ymap.x - vz * ymap.y - ymap.z, vz);
}

vec3 viewOf(ivec2 px, float z) {
    return viewOfZ(px, (zmap.x + zmap.y * z) / (zmap.z + zmap.w * z));
}

vec3 viewPos(ivec2 px) {
    px = clampPx(px);
    return viewOf(px, texelFetch(t_depth, px, 0).r);
}

void main() {
    int lattice = int(setup.w + 0.5);
    ivec2 texel = ivec2(floor(gl_FragCoord.xy));
    ivec2 px = texel * lattice;
    vec2 centre = vec2(px) + 0.5;
    if (centre.x < box.x || centre.y < box.y || centre.x >= box.x + box.z || centre.y >= box.y + box.w) {
        out_ao = vec4(1.0, -1e30, 0.0, 0.0);
        return;
    }
    float z = texelFetch(t_depth, px, 0).r;
    if (z <= 0.0) {
        out_ao = vec4(1.0, -1e30, 0.0, 0.0);
        return;
    }
    bool ortho = setup.x > 0.5;
    vec3 p = viewOf(px, z);
    float dist = max(-p.z, 1e-4);
    float rpx = min(ortho ? scale.x * radius.x : scale.x * radius.x / dist, scale.y);
    if (rpx < 1.5) {
        out_ao = vec4(1.0, -p.z, 0.0, 0.0);
        return;
    }
    // The normal: on each axis the neighbour whose depth is nearer this pixel's.
    vec3 pl = viewPos(px + ivec2(-1, 0));
    vec3 pr = viewPos(px + ivec2(1, 0));
    vec3 pu = viewPos(px + ivec2(0, -1));
    vec3 pd = viewPos(px + ivec2(0, 1));
    // At the viewport's edge the missing neighbour is replaced by the one that exists.
    ivec2 lo = ivec2(floor(box.xy));
    ivec2 hi = ivec2(ceil(box.xy + box.zw)) - 1;
    // The taps stand on the lattice of texels that lie inside the viewport.
    ivec2 texel_lo = (lo + (lattice - 1)) / lattice;
    ivec2 texel_hi = hi / lattice;
    float rtx = rpx / float(lattice);
    // A radius of a few target pixels is smaller than the lattice's step (a tap a texel, 2 pixels, away would overshoot it and the
    // occlusion would fade out): then the taps stand on the full-size pixels, as at full resolution, from this texel's pixel.
    bool fine = lattice > 1 && rpx < 8.0;
    bool right = px.x <= lo.x || (px.x < hi.x && abs(pr.z - p.z) < abs(pl.z - p.z));
    bool up = px.y >= hi.y || (px.y > lo.y && abs(pu.z - p.z) < abs(pd.z - p.z));
    vec3 ex = right ? pr - p : p - pl;
    vec3 ey = up ? pu - p : p - pd;
    vec3 n = normalize(cross(ex, ey));
    vec3 v = ortho ? vec3(0.0, 0.0, 1.0) : normalize(-p);

    float slices = setup.y;
    float steps = setup.z;
    float n0 = noise2(vec2(px));
    float n1 = noise2(vec2(px.yx) + vec2(17.0, 31.0));
    float total = 0.0;
    for (float i = 0.0; i < slices; i += 1.0) {
        float phi = (i + n0) / slices * PI;
        vec2 omega = vec2(cos(phi), -sin(phi));
        vec3 dir = vec3(cos(phi), sin(phi), 0.0);
        vec3 ortho_dir = dir - dot(dir, v) * v;
        vec3 axis = normalize(cross(ortho_dir, v));
        vec3 proj_n = n - axis * dot(n, axis);
        float proj_len = length(proj_n);
        float sign_n = sign(dot(ortho_dir, proj_n));
        float cos_n = clamp(dot(proj_n, v) / max(proj_len, 1e-5), 0.0, 1.0);
        float ang_n = sign_n * acos(cos_n);
        float low0 = cos(ang_n + HALF_PI);
        float low1 = cos(ang_n - HALF_PI);
        float h0 = low0;
        float h1 = low1;
        for (float j = 0.0; j < steps; j += 1.0) {
            float s = (j + n1) / steps;
            s = s * s;
            vec2 off = omega * max(s * (fine ? rpx : rtx), 1.0);
            ivec2 o = ivec2(floor(off + 0.5));
            // A tap clamped onto the centre itself (at the viewport's edge) says nothing about the horizon and is ignored.
            vec3 d0;
            vec3 d1;
            bool own0;
            bool own1;
            if (fine) {
                ivec2 u0 = clampPx(px + o);
                ivec2 u1 = clampPx(px - o);
                d0 = viewPos(u0) - p;
                d1 = viewPos(u1) - p;
                own0 = u0 == px;
                own1 = u1 == px;
            } else {
                ivec2 t0 = clamp(texel + o, texel_lo, texel_hi);
                ivec2 t1 = clamp(texel - o, texel_lo, texel_hi);
                d0 = viewOfZ(t0 * lattice, texelFetch(t_view, t0, 0).r) - p;
                d1 = viewOfZ(t1 * lattice, texelFetch(t_view, t1, 0).r) - p;
                own0 = t0 == texel;
                own1 = t1 == texel;
            }
            float q0 = max(dot(d0, d0), 1e-10);
            float q1 = max(dot(d1, d1), 1e-10);
            float r0 = inversesqrt(q0);
            float r1 = inversesqrt(q1);
            float c0 = own0 ? low0 : mix(low0, dot(d0, v) * r0, clamp(q0 * r0 * radius.z + radius.w, 0.0, 1.0));
            float c1 = own1 ? low1 : mix(low1, dot(d1, v) * r1, clamp(q1 * r1 * radius.z + radius.w, 0.0, 1.0));
            h0 = max(h0, c0);
            h1 = max(h1, c1);
        }
        float a0 = -acos(clamp(h1, -1.0, 1.0));
        float a1 = acos(clamp(h0, -1.0, 1.0));
        a0 = ang_n + clamp(a0 - ang_n, -HALF_PI, HALF_PI);
        a1 = ang_n + clamp(a1 - ang_n, -HALF_PI, HALF_PI);
        float arc0 = (cos_n + 2.0 * a0 * sin(ang_n) - cos(2.0 * a0 - ang_n)) * 0.25;
        float arc1 = (cos_n + 2.0 * a1 * sin(ang_n) - cos(2.0 * a1 - ang_n)) * 0.25;
        total += proj_len * (arc0 + arc1);
    }
    float visibility = clamp(total / slices, 0.0, 1.0);
    out_ao = vec4(clamp(1.0 - radius.y * (1.0 - visibility), 0.0, 1.0), -p.z, 0.0, 0.0);
}
