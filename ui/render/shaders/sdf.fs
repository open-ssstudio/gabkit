// Prepend #version 100 or #version 330 to match the host's vertex shader.
#if __VERSION__ >= 130
in vec2 fragTexCoord;
in vec4 fragColor;
out vec4 finalColor;
#define SAMPLE texture
#define OUTPUT finalColor
#else
#ifdef GL_FRAGMENT_PRECISION_HIGH
precision highp float;
#else
precision mediump float;
#endif
varying vec2 fragTexCoord;
varying vec4 fragColor;
#define SAMPLE texture2D
#define OUTPUT gl_FragColor
#endif

uniform sampler2D texture0;
uniform vec4 colDiffuse;
uniform int bitmapMode;
uniform float spread;
uniform float softness;
uniform float syntheticBold;
uniform float outlineWidth;
uniform vec4 outlineColor;
uniform vec2 shadowOffset;
uniform vec4 shadowColor;
uniform float glowWidth;
uniform vec4 glowColor;
uniform vec2 atlasTexel;

vec4 over(vec4 foreground, vec4 background) {
    float alpha = foreground.a + background.a * (1.0 - foreground.a);
    vec3 rgb = foreground.rgb * foreground.a + background.rgb * background.a * (1.0 - foreground.a);
    return vec4(rgb / max(alpha, 0.0001), alpha);
}

float boldDistance(float sampleValue) {
    return (sampleValue - 128.0 / 255.0) * (2.0 * spread) + syntheticBold;
}

void main() {
    float sampleValue = SAMPLE(texture0, fragTexCoord).r;
    vec4 fill = fragColor * colDiffuse;
    if (bitmapMode != 0) {
        OUTPUT = vec4(fill.rgb, fill.a * sampleValue);
        return;
    }

    float distance = boldDistance(sampleValue);
    float coverage = smoothstep(-softness, softness, distance);
    vec4 color = vec4(0.0);
    if (glowWidth > 0.0) {
        color = vec4(glowColor.rgb, glowColor.a * smoothstep(-glowWidth, softness, distance));
    }
    if (shadowColor.a > 0.0) {
        vec2 shift = clamp(shadowOffset, vec2(-spread), vec2(spread)) * atlasTexel;
        float shadowDistance = boldDistance(SAMPLE(texture0, fragTexCoord - shift).r);
        float shadow = smoothstep(-softness - 0.75, softness + 0.75, shadowDistance);
        color = over(vec4(shadowColor.rgb, shadowColor.a * shadow), color);
    }
    if (outlineWidth > 0.0) {
        float outline = smoothstep(-softness, softness, distance + outlineWidth);
        color = over(vec4(outlineColor.rgb, outlineColor.a * outline), color);
    }
    OUTPUT = over(vec4(fill.rgb, fill.a * coverage), color);
}
