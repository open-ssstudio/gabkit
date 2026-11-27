#version 450

layout(location=0) out vec2 v_uv;
layout(location=1) out vec3 v_world;

layout(set=1,binding=0,std140) uniform WaterSurface {
    mat4 view_proj;
    vec4 rect;    // min x, min z, max x, max z
    vec4 tint;    // rgb: linear surface tint; w: output encoding
    vec4 surface; // x: water level, y: reversed-Z clip-depth bias toward the camera
} water;

const vec2 corners[6] = vec2[6](
    vec2(0.0, 0.0),
    vec2(1.0, 0.0),
    vec2(1.0, 1.0),
    vec2(0.0, 0.0),
    vec2(1.0, 1.0),
    vec2(0.0, 1.0)
);

void main() {
    vec2 uv = corners[gl_VertexIndex];
    vec3 world = vec3(mix(water.rect.x, water.rect.z, uv.x),
                      water.surface.x,
                      mix(water.rect.y, water.rect.w, uv.y));
    v_uv = uv;
    v_world = world;
    gl_Position = water.view_proj * vec4(world, 1.0);
    gl_Position.z += water.surface.y * gl_Position.w;
}
