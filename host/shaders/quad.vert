#version 450
layout(location=0) in vec2 position;
layout(location=1) in vec2 uv;
layout(location=2) in vec4 tint;
layout(location=3) in vec4 glyphMode;
layout(location=4) in vec4 glyphOutline;
layout(location=5) in vec4 glyphShadow;
layout(location=6) in vec3 glyphOffsetAndBold;
layout(location=0) out vec2 texcoord;
layout(location=1) out vec4 color;
layout(location=2) flat out vec4 mode;
layout(location=3) flat out vec4 outlineColor;
layout(location=4) flat out vec4 shadowColor;
layout(location=5) flat out vec3 offsetAndBold;
layout(set=1,binding=0,std140) uniform View { vec2 pixelToClip; float straightOnly; };
void main() {
    gl_Position = vec4(position * pixelToClip + vec2(-1, 1), 0, 1);
    texcoord = uv;
    color = tint;
    mode = glyphMode;
    if (straightOnly != 0.0)
        mode.x = 0.0;
    outlineColor = glyphOutline;
    shadowColor = glyphShadow;
    offsetAndBold = glyphOffsetAndBold;
}
