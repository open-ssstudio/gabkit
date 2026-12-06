#version 450
#extension GL_GOOGLE_include_directive : require
#include "classic-fog.glsl"
// Blob shadows (docs/3d.md "Blob shadows"): the ground quads are built on the CPU in the billboard vertex format, so this is a plain transform.
layout(location=0) in vec3 a_position;
layout(location=1) in vec2 a_uv;    // -1 to 1 across the quad: the ellipse is the unit circle of this space
layout(location=2) in vec4 a_color; // x: opacity, y: softness
layout(location=0) out vec2 v_uv;
layout(location=1) out vec2 v_shape;
layout(location=2) out vec3 v_world;
layout(location=3) out float v_cfog;
layout(set=1,binding=0,std140) uniform Scene {
    mat4 view_proj;
    uvec4 draw;      // unused: the same block as billboard.vert
    ClassicFog cfog; // zero but in a per-vertex distance fog's scene (docs/3d.md "Distance fog")
};

void main() {
    v_uv = a_uv;
    v_shape = a_color.xy;
    v_world = a_position;
    v_cfog = cfog.mode.y > 0.5 ? classicFogFactor(cfog, a_position) : 0.0;
    gl_Position = view_proj * vec4(a_position, 1.0);
}
