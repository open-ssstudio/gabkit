#version 450
layout(location=0) in vec2 texcoord;
layout(location=1) in vec4 color;
layout(location=0) out vec4 pixel;
layout(set=2,binding=0) uniform sampler2D imageTexture;
void main() {
    pixel = texture(imageTexture, texcoord) * color;
}
