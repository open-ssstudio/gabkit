#version 450
layout(location=0) in vec2 position;
layout(location=1) in vec2 uv;
layout(location=2) in vec4 tint;
layout(location=3) in vec3 glyphMode;
layout(location=7) in uint layerAndSlot;
layout(location=4) in vec4 glyphOutline;
layout(location=5) in vec4 glyphShadow;
layout(location=6) in vec3 glyphOffsetAndBold;
layout(location=0) out vec2 texcoord;
layout(location=1) out vec4 color;
layout(location=2) flat out vec4 mode;
layout(location=3) flat out vec4 outlineColor;
layout(location=4) flat out vec4 shadowColor;
layout(location=5) flat out vec3 offsetAndBold;
layout(set=1,binding=0,std140) uniform View { vec2 pixelToClip; };
struct PaintEntry { vec4 x; vec4 y; vec4 tint; };
layout(set=0,binding=0,std430) readonly buffer PaintTable { PaintEntry entries[]; };
void main() {
    vec2 pixel = position;
    texcoord = uv;
    color = tint;
    mode = vec4(float(layerAndSlot & 65535u), glyphMode);
    outlineColor = glyphOutline;
    shadowColor = glyphShadow;
    offsetAndBold = glyphOffsetAndBold;
    uint slot = layerAndSlot >> 16;
    if (slot != 0u) {
        PaintEntry paint = entries[slot];
        pixel = vec2(dot(paint.x.xyz, vec3(position, 1)), dot(paint.y.xyz, vec3(position, 1)));
        // Match the CPU's 8-bit tint multiplication before coverage and blending.
        color = floor(color * paint.tint * 255.0 + 0.5) / 255.0;
        outlineColor.a = floor(outlineColor.a * paint.tint.a * 255.0 + 0.5) / 255.0;
#ifndef GABKIT_MATERIAL
        shadowColor.a = floor(shadowColor.a * paint.tint.a * 255.0 + 0.5) / 255.0;
#endif
        if (mode.y > 0.0) {
#ifdef GABKIT_MATERIAL
            // Only glyphs read the shadow colour; a sprite material keeps its region bounds there.
            shadowColor.a = floor(shadowColor.a * paint.tint.a * 255.0 + 0.5) / 255.0;
#endif
            float lo = min(0.01, mode.y * 0.5);
            float softness = mode.z < 0.0 ? -mode.z : mode.z / paint.x.w;
            mode.z = clamp(softness, lo, mode.y - lo);
            mode.w = min(mode.w, mode.y - mode.z);
        }
    }
    gl_Position = vec4(pixel * pixelToClip + vec2(-1, 1), 0, 1);
}
