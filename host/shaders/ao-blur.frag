#version 450
// The ambient occlusion's denoise (docs/3d.md "Ambient occlusion"), along one axis at the occlusion's size: 7 taps, each a gaussian
// of the distance in texels times how close the tap's view depth is to the centre's, so occlusion does not cross a silhouette.
// Every texel holds the visibility in x and the view depth of the pixel it stands for in y (-1e30 where the pixel has no surface: a view depth can be 0 or less with a negative near plane), written by
// ao.frag and passed on here, so a tap is one fetch and no depth is rebuilt from the depth buffer. The full-size texture is made by
// ao-up.frag.
layout(location=0) in vec2 uv;
layout(location=0) out vec4 out_ao;
layout(set=2,binding=0) uniform sampler2D t_ao;
layout(set=3,binding=0,std140) uniform Params {
    vec4 setup;     // x, y: the step between taps (1, 0 along x or 0, 1 along y), z: depth tolerance in world units, w: and per unit of depth
};

void main() {
    ivec2 frag = ivec2(gl_FragCoord.xy);
    ivec2 step_px = ivec2(setup.xy);
    ivec2 last = textureSize(t_ao, 0) - 1;
    vec2 centre = texelFetch(t_ao, frag, 0).rg;
    if (centre.y < -1e29) {
        out_ao = vec4(1.0, -1e30, 0.0, 0.0);
        return;
    }
    float sum = centre.x;
    float weight = 1.0;
    for (int k = -3; k <= 3; ++k) {
        if (k == 0) continue;
        vec2 t = texelFetch(t_ao, clamp(frag + step_px * k, ivec2(0), last), 0).rg;
        if (t.y < -1e29) continue;
        float dd = (t.y - centre.y) / (setup.z + setup.w * centre.y);
        float w = exp(-0.18 * float(k * k) - dd * dd);
        sum += t.x * w;
        weight += w;
    }
    out_ao = vec4(sum / weight, centre.y, 0.0, 0.0);
}
