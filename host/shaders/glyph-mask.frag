#version 450
#extension GL_GOOGLE_include_directive : require
// glyph.frag under a soft mask: the glyph's straight alpha, outline and shadow included, is scaled by the mask.
layout(location=0) in vec2 texcoord;
layout(location=1) in vec4 color;
layout(location=0) out vec4 pixel;
layout(set=2,binding=0) uniform sampler2DArray atlas;
layout(location=2) flat in vec4 mode;
layout(location=3) flat in vec4 outlineColor;
layout(location=4) flat in vec4 shadowColor;
layout(location=5) flat in vec3 offsetAndBold;
#include "mask.glsl"
vec4 over(vec4 fg, vec4 bg) {
    float alpha = fg.a + bg.a * (1.0 - fg.a);
    vec3 rgb = fg.rgb * fg.a + bg.rgb * bg.a * (1.0 - fg.a);
    return vec4(rgb / max(alpha, 0.0001), alpha);
}
float distanceAt(vec2 uv) {
    return (texture(atlas, vec3(uv, mode.x)).r - 128.0 / 255.0) * (2.0 * mode.y) + offsetAndBold.z;
}
vec4 shadeGlyph() {
    if (mode.y == 0.0) return vec4(color.rgb, color.a * texture(atlas, vec3(texcoord, mode.x)).r);
    float distance = distanceAt(texcoord);
    float softness = mode.z;
    vec4 under = vec4(0);
    if (shadowColor.a > 0.0) {
        float shadow = smoothstep(-softness - 0.75, softness + 0.75, distanceAt(texcoord - offsetAndBold.xy));
        under = vec4(shadowColor.rgb, shadowColor.a * shadow);
    }
    if (mode.w > 0.0) {
        float outline = smoothstep(-softness, softness, distance + mode.w);
        under = over(vec4(outlineColor.rgb, outlineColor.a * outline), under);
    }
    return over(vec4(color.rgb, color.a * smoothstep(-softness, softness, distance)), under);
}
void main() {
    pixel = shadeGlyph();
    pixel.a *= softMask();
}
