#version 450
#extension GL_GOOGLE_include_directive : require
#include "classic-fog.glsl"
// Camera-facing or axis-locked sprites in a 3D scene: the corners are built on the CPU, so this is a plain transform.
layout(location=0) in vec3 a_position;
layout(location=1) in vec2 a_uv;
layout(location=2) in vec4 a_color;
layout(location=3) in vec4 a_flash; // rgb and amount of the sprite's colour flash (billboard.frag)
layout(location=0) out vec2 v_uv;
layout(location=1) out vec4 v_color;
layout(location=2) out vec3 v_world;
layout(location=3) out float v_cfog;
layout(location=4) flat out vec4 v_flash;
layout(set=1,binding=0,std140) uniform Scene {
    mat4 view_proj;
    uvec4 draw;      // x: first instance (the Metal instance id does not include the draw's base instance)
    ClassicFog cfog; // zero but in a per-vertex distance fog's scene (docs/3d.md "Distance fog")
};

void main() {
    v_uv = a_uv;
    v_color = a_color;
    v_flash = a_flash;
    v_world = a_position;
    v_cfog = cfog.mode.y > 0.5 ? classicFogFactor(cfog, a_position) : 0.0;
    gl_Position = view_proj * vec4(a_position, 1.0);
}
