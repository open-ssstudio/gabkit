#version 450
// Shadow caster of an alpha-mask material: discards under the material's cutoff, as pbr-mask.frag does for the colour pass.
layout(location=3) in vec2 v_uv;
layout(location=4) in mediump vec4 v_color;
layout(set=2,binding=0) uniform sampler2D t_base;
layout(set=3,binding=0,std140) uniform Material {
    vec4 base_color;
    vec4 emissive;
    vec4 params;     // metallic, roughness, normal scale, alpha cutoff
    uvec4 flags;
};

void main() {
    float alpha = texture(t_base, v_uv).a * base_color.a * v_color.a;
    if (alpha < params.w) discard;
}
