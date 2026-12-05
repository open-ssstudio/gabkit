// Classic distance fog (docs/3d.md "Distance fog"): one flat colour, clear up to `start`, fully fogged from `end`. Included by the
// four 3D vertex shaders (the per-vertex factor) and the two 3D fragment shaders (the per-pixel factor and the mix). The block is
// 5 vec4 at the end of the vertex `Scene` uniform (pbr.vert, pbr-skin.vert, pbr-vat.vert, billboard.vert) and of the fragment
// `Scene` uniform (pbr.frag, after the lights' fields) or the billboard fragment block, always the same layout. color.w == 0 is the
// fog off: nothing below runs, and a scene without it renders exactly as it did before the fog existed.
struct ClassicFog {
    vec4 color;  // rgb: the fog colour (linear, the space the scene renders in), w: the largest fog amount (max_opacity); 0: off
    vec4 curve;  // x: start distance, y: 1 / (end - start), z: curve (0 linear, 1 exp, 2 exp2), w: density
    vec4 mode;   // x: 1 for the eye distance (a perspective camera), 2 for the horizontal distance from eye.xz (around_point), y: 1 for the per-vertex factor, z: output encoding of the target (0 linear, 1 sRGB, 2 gamma 2.2), w: the exp curves' normaliser
    vec4 view_z; // the view depth of a world point p is dot(view_z.xyz, p) + view_z.w
    vec4 eye;    // xyz: the camera position, or with mode.x == 2 the point the fog is centred on
};

// The fog amount at world position `world`, already scaled by the largest amount: 0 up to start, color.w from end on.
float classicFogFactor(ClassicFog f, vec3 world) {
    float d;
    if (f.mode.x > 1.5) d = length(world.xz - f.eye.xz);
    else if (f.mode.x > 0.5) d = distance(world, f.eye.xyz);
    else d = dot(f.view_z.xyz, world) + f.view_z.w;
    float t = clamp((d - f.curve.x) * f.curve.y, 0.0, 1.0);
    if (t >= 1.0) return f.color.w;
    if (f.curve.z > 1.5) {
        float u = f.curve.w * t;
        t = (1.0 - exp(-u * u)) * f.mode.w;
    } else if (f.curve.z > 0.5) {
        t = (1.0 - exp(-f.curve.w * t)) * f.mode.w;
    }
    return min(t, 1.0) * f.color.w;
}
