#version 450
// Sprite pixels are display colours and are not lit. Default: alpha test at 0.5 with alpha 1 written (opaque, depth
// written); BLEND: straight alpha for the sorted blend phase (no depth write).
layout(location=0) in vec2 v_uv;
layout(location=1) in vec4 v_color;
layout(location=0) out vec4 out_color;
layout(set=2,binding=0) uniform sampler2D t_sprite;

void main() {
    vec4 c = texture(t_sprite, v_uv) * v_color;
#if defined(BLEND)
    out_color = c;
#else
    if (c.a < 0.5) discard;
    out_color = vec4(c.rgb, 1.0);
#endif
}
