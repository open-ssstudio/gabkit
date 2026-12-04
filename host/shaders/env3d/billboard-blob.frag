#version 450
layout(location=0) in vec2 v_uv;
layout(location=1) flat in float v_strength;
layout(location=0) out vec4 out_color;

void main() {
    float r = dot(v_uv, v_uv);
    float a = (1.0 - smoothstep(0.1, 1.0, r)) * v_strength;
    out_color = vec4(0.0, 0.0, 0.0, a);
}
