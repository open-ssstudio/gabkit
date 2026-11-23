#version 450
// One triangle that covers the target: vertex 0, 1, 2 at uv (0,0), (2,0), (0,2). No vertex input, no uniforms.
layout(location=0) out vec2 uv;
void main() {
    vec2 p = vec2(float((gl_VertexIndex << 1) & 2), float(gl_VertexIndex & 2));
    uv = p;
    gl_Position = vec4(p.x * 2.0 - 1.0, 1.0 - p.y * 2.0, 0.0, 1.0);
}
