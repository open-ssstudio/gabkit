// Rain (G3-5b, docs/3d.md "Rain (G3-5b)"): what the streak and splash vertex shaders share. A drop is its index and the clock:
// `hash01` mirrors host/src/env3d/rain.zig, so the CPU tests check the formulas the GPU runs. The block is the vertex uniform
// (set 1, binding 0) of rain.vert and splash.vert; the occlusion map is a vertex sampler (set 0, binding 0).
layout(set=0,binding=0) uniform sampler2D t_rain;
layout(set=1,binding=0,std140) uniform Rain {
    mat4 view_proj;
    vec4 camera;      // xyz: the eye, or the unit vector towards an orthographic camera; w: 1 when orthographic
    vec4 view_z;      // the view depth of a world point is dot(view_z.xyz, p) + view_z.w
    vec4 box;         // xy: the volume's centre (x, z), zw: its half extent (x, z)
    vec4 fall;        // x: the floor's y, y: the volume's height, z: the clock (s), w: the splash life (s)
    vec4 vel;         // xyz: a drop's velocity, w: the streak length (m)
    vec4 shape;       // x: width (m), y: opacity, z: metres per pixel (orthographic), w: metres per pixel per metre of depth
    vec4 tint;        // rgb: the water's colour, w: the glow
    vec4 sun_dir;     // xyz: towards the sun, w: 1 when it is on
    vec4 sun_color;
    vec4 sky;
    vec4 ground;
    vec4 pl0;         // xyz: a point light's position, w: 1 / its range
    vec4 pl0c;        // rgb: its colour * intensity, w: 1 when it is used
    vec4 pl1;
    vec4 pl1c;
    vec4 map;         // xy: the occlusion map's window centre, z: 1 / its side, w: 1 when the map holds
    vec4 map2;        // x: the map's top (world y of stored depth 1), y: its depth range, z: the splash ring's largest radius, w: the crown's height
    uvec4 ids;        // x: the seed
};

uint hash(uint x) {
    x ^= x >> 16;
    x *= 0x7feb352du;
    x ^= x >> 15;
    x *= 0x846ca68bu;
    x ^= x >> 16;
    return x;
}

float hash01(uint index, uint seed, uint channel) {
    uint h = hash(index * 0x9E3779B1u + hash(seed * 0x85EBCA6Bu + channel * 0xC2B2AE35u));
    return float(h >> 8) * (1.0 / 16777216.0);
}

float wrapAround(float x, float centre, float period) {
    return centre + mod(x - centre + period * 0.5, period) - period * 0.5;
}

// The height of what the drops land on at (x, z): the highest occluder of the map there, or the floor.
float landingHeight(vec2 xz) {
    float h = fall.x;
    if (map.w > 0.5) {
        vec2 uv = (xz - map.xy) * map.z + 0.5;
        if (uv.x >= 0.0 && uv.x <= 1.0 && uv.y >= 0.0 && uv.y <= 1.0) {
            float d = textureLod(t_rain, uv, 0.0).r;
            h = max(h, map2.x - (1.0 - d) * map2.y);
        }
    }
    return h;
}

// The light a drop at `p` catches, seen from the direction `to_cam`: the ambient, the sun and the two lights the CPU ranked, each
// scattering forward (a drop between the light and the eye glows), and the glow that keeps rain faintly visible in the dark.
vec3 rainLight(vec3 p, vec3 to_cam) {
    vec3 e = 0.5 * (sky.rgb + ground.rgb);
    if (sun_dir.w > 0.5) {
        float f = max(-dot(sun_dir.xyz, to_cam), 0.0);
        e += sun_color.rgb * (0.12 + 0.88 * f * f);
    }
    for (int i = 0; i < 2; ++i) {
        vec4 pl = i == 0 ? pl0 : pl1;
        vec4 pc = i == 0 ? pl0c : pl1c;
        if (pc.w < 0.5) continue;
        vec3 d = pl.xyz - p;
        float d2 = dot(d, d);
        float ratio = d2 * pl.w * pl.w;
        float window = clamp(1.0 - ratio * ratio, 0.0, 1.0);
        float atten = window * window / (d2 + 0.0625);
        vec3 l = d * inversesqrt(max(d2, 1e-6));
        float f = max(-dot(l, to_cam), 0.0);
        e += pc.rgb * atten * (0.3 + 0.7 * f * f);
    }
    return tint.rgb * e + vec3(tint.w);
}

// How much of a drop's opacity survives at the volume's edges, so the wrap of the torus never pops: the sides, and for a streak the top.
float edgeFade(vec3 p) {
    vec2 q = abs(p.xz - box.xy) / box.zw;
    float side = (1.0 - smoothstep(0.8, 1.0, q.x)) * (1.0 - smoothstep(0.8, 1.0, q.y));
    return side;
}

// Metres per pixel at the world point with view depth `depth`.
float metresPerPixel(float depth) {
    return camera.w > 0.5 ? shape.z : shape.w * max(depth, 0.1);
}

vec3 toCamera(vec3 p) {
    return camera.w > 0.5 ? camera.xyz : normalize(camera.xyz - p + vec3(0.0, 1e-4, 0.0));
}

const vec4 hidden = vec4(2.0, 2.0, 2.0, 1.0);
