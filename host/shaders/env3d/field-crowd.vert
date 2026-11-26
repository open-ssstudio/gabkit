#version 450
// The interaction field's crowd splat (docs/3d.md "Interaction field (G3-5a)"): one instance-rate point of the crowd
// becomes a quad around it in the field's window. Instance: xy = the point in window uv, zw = its velocity in uv/s.
layout(location=0) in vec4 inst;
layout(location=0) out vec2 rel;
layout(location=1) flat out vec2 vel;
layout(set=1,binding=0,std140) uniform Quad {
    vec4 a;          // x: the quad's half side (uv), yzw unused
};

void main() {
    // A triangle strip: vertex 0..3 at the corners (-1,-1), (1,-1), (-1,1), (1,1).
    vec2 corner = vec2(float(gl_VertexIndex & 1), float((gl_VertexIndex >> 1) & 1)) * 2.0 - 1.0;
    rel = corner * a.x;
    vel = inst.zw;
    vec2 p = inst.xy + rel;
    // Window uv (0, 0 at the top left of the texture) to clip space, as post.vert.
    gl_Position = vec4(p.x * 2.0 - 1.0, 1.0 - p.y * 2.0, 0.0, 1.0);
}
