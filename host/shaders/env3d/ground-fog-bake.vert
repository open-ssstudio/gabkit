#version 450
// Ground fog bake: one triangle over the bake's viewport. The fragment shader (ground-fog.frag, built with BAKE) takes its world position
// from gl_FragCoord.
void main() {
    gl_Position = vec4(float((gl_VertexIndex << 1) & 2) * 2.0 - 1.0, float(gl_VertexIndex & 2) * 2.0 - 1.0, 0.0, 1.0);
}
