#version 450
// The interaction field's debug view (docs/3d.md "Interaction field (G3-5a)"): the state drawn as data into an RGBA8 texture.
// R = how much is carved (0 rest, 1 cleared), G = how much is piled (the pile, times 4: it is small), B = the speed
// (1 at 2 m/s), A = 1.
layout(location=0) in vec2 uv;
layout(location=0) out vec4 out_color;
layout(set=2,binding=0) uniform sampler2D t_state;
layout(set=3,binding=0,std140) uniform Params {
    vec4 a;  // x: metres per uv unit (the window's size)
};

void main() {
    vec4 s = textureLod(t_state, uv, 0.0);
    float speed = length(s.gb) * a.x;
    out_color = vec4(clamp(s.r, 0.0, 1.0), clamp(-s.r * 4.0, 0.0, 1.0), clamp(speed * 0.5, 0.0, 1.0), 1.0);
}
