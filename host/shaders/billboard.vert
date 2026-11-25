#version 450
// Camera-facing or axis-locked sprites in a 3D scene: the corners are built on the CPU, so this is a plain transform.
layout(location=0) in vec3 a_position;
layout(location=1) in vec2 a_uv;
layout(location=2) in vec4 a_color;
layout(location=0) out vec2 v_uv;
layout(location=1) out vec4 v_color;
layout(set=1,binding=0,std140) uniform Scene {
    mat4 view_proj;
    uvec4 draw;      // x: first instance (the Metal instance id does not include the draw's base instance)
};

void main() {
    v_uv = a_uv;
    v_color = a_color;
    gl_Position = view_proj * vec4(a_position, 1.0);
}
