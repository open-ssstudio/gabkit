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
#ifdef GABKIT_MATERIAL
// A UI text's glyph under a material (material.glsl, MATERIAL_GLYPH): its outline colour. The other varyings keep their
// material meaning (region in the shadow slot, layer in mode.w); offsetAndBold carries the outline width and the weight.
layout(location=6) flat out vec4 materialGlyphOutline;
// A glyph's own cell in the atlas (x0, y0, x1, y1), in the slot a sprite's flash takes; read only by the glyph variants.
layout(location=7) flat out vec4 materialGlyphCell;
#endif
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
#ifdef GABKIT_MATERIAL
    // A glyph's outline arrives as whole numbers a float holds exactly: rgb in 24 bits, then alpha and the width in 1/256
    // atlas texel. Sprites leave both zero.
    uint rgb = uint(glyphOffsetAndBold.x);
    uint alphaWidth = uint(glyphOffsetAndBold.y);
    materialGlyphOutline = vec4(float((rgb >> 16) & 255u), float((rgb >> 8) & 255u), float(rgb & 255u), float(alphaWidth >> 16)) / 255.0;
    offsetAndBold = vec3(float(alphaWidth & 65535u) / 256.0, 0.0, glyphOffsetAndBold.z);
    materialGlyphCell = glyphOutline;
#endif
    uint slot = layerAndSlot >> 16;
    if (slot != 0u) {
        PaintEntry paint = entries[slot];
        pixel = vec2(dot(paint.x.xyz, vec3(position, 1)), dot(paint.y.xyz, vec3(position, 1)));
        // Match the CPU's 8-bit tint multiplication before coverage and blending.
        color = floor(color * paint.tint * 255.0 + 0.5) / 255.0;
        outlineColor.a = floor(outlineColor.a * paint.tint.a * 255.0 + 0.5) / 255.0;
#ifdef GABKIT_MATERIAL
        // A sprite material keeps its region bounds in the shadow slot, and a glyph its text's region: neither fades.
        // An SDF glyph (spread in mode.y) takes the slot's scale into its softness and outline, as glyph.frag's do.
        if (mode.y > 0.0) {
            materialGlyphOutline.a = floor(materialGlyphOutline.a * paint.tint.a * 255.0 + 0.5) / 255.0;
            float lo = min(0.01, mode.y * 0.5);
            float softness = mode.z < 0.0 ? -mode.z : mode.z / paint.x.w;
            mode.z = clamp(softness, lo, mode.y - lo);
            offsetAndBold.x = min(offsetAndBold.x, mode.y - mode.z);
        }
#else
        shadowColor.a = floor(shadowColor.a * paint.tint.a * 255.0 + 0.5) / 255.0;
        if (mode.y > 0.0) {
            float lo = min(0.01, mode.y * 0.5);
            float softness = mode.z < 0.0 ? -mode.z : mode.z / paint.x.w;
            mode.z = clamp(softness, lo, mode.y - lo);
            mode.w = min(mode.w, mode.y - mode.z);
        }
#endif
    }
    gl_Position = vec4(pixel * pixelToClip + vec2(-1, 1), 0, 1);
}
