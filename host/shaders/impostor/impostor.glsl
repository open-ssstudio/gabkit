// Impostor crowd (docs/impostors.md): what the sprite and shadow vertex shaders share. An enemy is one 32-byte
// record (two uvec4: position and scale, then heading, time, clip and tint, flash) in the renderer's effect storage buffer; the quad is four
// vertices of a strip with no vertex data. Facing and frame are picked here from the heading, the camera and the clock.
#include "classic-fog.glsl"
layout(set=0,binding=0,std430) readonly buffer Records { uvec4 rec[]; };
layout(set=0,binding=1,std430) readonly buffer Lit { uvec4 lit[]; };
layout(set=1,binding=0,std140) uniform Frame {
    mat4 view_proj;
    vec4 back;       // xyz: the unit vector towards the camera (orthographic), w: 1 when orthographic
    vec4 eye;        // xyz: the camera's position
    vec4 sun_dir;    // xyz: towards the sun, w: 1 when it is on
    vec4 sun_color;
    vec4 sky;
    vec4 ground;
    vec4 quad;       // x: half width (m), y: bottom (m, negative: under the pivot), z: top (m), w: the depth bias toward the camera (m)
    vec4 sprite;     // x: facings, y: atlas columns, z: a cell's width in uv, w: its height in uv
    vec4 look;       // x: 1 when the set has an emission map, y: the lighting height (m), z: output exponent (1 / 2.2 or 1), w: 1 when the scene has a light buffer
    vec4 blob;       // x: the shadow's radius (m), y: its strength, z: its height above the ground (m), w: 1 to blend the two nearest facings
    vec4 box;        // xy: the scene's drawn rectangle in target pixels, zw: its size
    uvec4 lit_info;  // absolute vec4 offsets into lit[]: x: the lights, z: cluster cells, w: cluster indices; y: where the enemies start in rec[] (vec4s)
    vec4 grid;       // x, y, z: cluster counts, w: 1 when the projection is orthographic
    vec4 depth_map;  // x: near, y: far, z: slice scale
    vec4 view_z;     // the view depth of a world point is dot(view_z.xyz, p) + view_z.w
    vec4 screen;     // xy: the viewport origin in target pixels, zw: clusters per pixel
    vec4 clips[16];   // x: first frame, y: frame count, z: frames per second, w: 1 when it loops
    ClassicFog cfog;  // the scene's distance fog (classic-fog.glsl); color.w == 0: off
};

const float TAU = 6.28318530718;

struct Enemy {
    vec3 pos;
    float scale;
    float heading;
    float time;
    uint clip;
    vec3 tint;
    vec4 flash;      // rgb: the flash colour (linear), a: how far the enemy is mixed toward it
};

Enemy enemyAt(uint id) {
    uvec4 a = rec[lit_info.y + id * 2u];
    uvec4 b = rec[lit_info.y + id * 2u + 1u];
    Enemy e;
    e.pos = uintBitsToFloat(a.xyz);
    e.scale = uintBitsToFloat(a.w);
    e.heading = uintBitsToFloat(b.x);
    e.time = uintBitsToFloat(b.y);
    e.clip = b.z & 255u;
    e.flash = vec4(float(b.w & 255u), float((b.w >> 8u) & 255u), float((b.w >> 16u) & 255u), float((b.w >> 24u) & 255u)) * (1.0 / 255.0);
    e.tint = vec3(float((b.z >> 8u) & 255u), float((b.z >> 16u) & 255u), float((b.z >> 24u) & 255u)) * (1.0 / 255.0);
    return e;
}

// The unit vector from the enemy towards the camera.
vec3 towardCamera(vec3 pos) {
    return back.w > 0.5 ? back.xyz : normalize(eye.xyz - pos);
}

// The atlas cells (column, row) of the enemy's facing and frame. The facing is the heading relative to the camera: rounded to one of
// `sprite.x`, or with `blob.w` set the two facings it lies between (`a` and `b`) and the weight of `b` (`w`, 0 to 1). Without it `w` is 0 and
// only `a` is read. The frame is the clip's clock, looping or held on the last.
struct Cells {
    uvec2 a;
    uvec2 b;
    float w;
};

Cells cellsOf(Enemy e, vec3 b) {
    float n = sprite.x;
    float x = (e.heading - atan(b.x, b.z)) * (n / TAU);
    bool blend = blob.w > 0.5;
    float low = floor(x);
    float ka = mod(blend ? low : floor(x + 0.5), n);
    float kb = mod(low + 1.0, n);
    vec4 c = clips[e.clip & 15u];
    float t = max(e.time, 0.0) * c.z;
    float f = c.w > 0.5 ? mod(floor(t), c.y) : min(floor(t), c.y - 1.0);
    float row = (c.x + f) * n;
    uint cols = uint(sprite.y);
    uint ia = uint(row + ka);
    uint ib = uint(row + kb);
    Cells r;
    r.a = uvec2(ia % cols, ia / cols);
    r.b = uvec2(ib % cols, ib / cols);
    r.w = blend ? x - low : 0.0;
    return r;
}

vec3 rightOf(vec3 b) {
    return normalize(vec3(b.z, 0.0, -b.x));
}

// The fog amount at the enemy's centre: one value per enemy, as the fog changes little across a card.
float fogOf(vec3 centre) {
    return cfog.color.w > 0.0 ? classicFogFactor(cfog, centre) : 0.0;
}

vec4 ld(uint i) { return uintBitsToFloat(lit[i]); }

// The point and spot lights of the cluster the enemy's centre is in, as the sum of their light (`colour`) and the luminance-weighted mean
// direction to them (`dir`, shorter than 1 when they surround it). The cluster cell is found as the fragment shaders find theirs, from
// the screen position of the point.
void gatherLights(vec3 world, out vec3 colour, out vec3 dir) {
    colour = vec3(0.0);
    dir = vec3(0.0);
    if (look.w < 0.5) return;
    vec4 clip = view_proj * vec4(world, 1.0);
    vec2 ndc = clip.xy / clip.w;
    vec2 frag = box.xy + vec2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5) * box.zw;
    float depth = dot(view_z.xyz, world) + view_z.w;
    float slice = grid.w > 0.5 ? (depth - depth_map.x) * depth_map.z : log(max(depth, depth_map.x) / depth_map.x) * depth_map.z;
    uint nx = uint(grid.x);
    uint ny = uint(grid.y);
    uint k = uint(clamp(slice, 0.0, grid.z - 1.0));
    uint i = uint(clamp((frag.x - screen.x) * screen.z, 0.0, grid.x - 1.0));
    uint j = uint(clamp((frag.y - screen.y) * screen.w, 0.0, grid.y - 1.0));
    uint cell = min((k * ny + j) * nx + i, uint(grid.x * grid.y * grid.z) - 1u);
    uint entry = lit[lit_info.z + (cell >> 2u)][cell & 3u];
    uint last = (entry >> 8u) + min(entry & 255u, 48u);
    float weight = 0.0;
    for (uint at = entry >> 8u; at < last; ++at) {
        uint li = lit[lit_info.w + (at >> 2u)][at & 3u];
        uint rec = lit_info.x + li * 4u;
        vec4 a = ld(rec);
        vec3 to_light = a.xyz - world;
        float dist2 = dot(to_light, to_light);
        float ratio = dist2 * a.w * a.w;
        float window = clamp(1.0 - ratio * ratio, 0.0, 1.0);
        if (window <= 0.0) continue;
        float atten = window * window / (dist2 + 0.0625);
        if (uintBitsToFloat(lit[rec + 1u].w) > 0.5) {
            vec4 c = ld(rec + 2u);
            float cone = clamp(dot(-to_light, c.xyz) * inversesqrt(max(dist2, 1e-8)) * c.w + uintBitsToFloat(lit[rec + 3u].x), 0.0, 1.0);
            atten *= cone * cone;
        }
        vec3 e = ld(rec + 1u).rgb * atten;
        float lum = dot(e, vec3(0.3, 0.5, 0.2));
        colour += e;
        dir += to_light * (inversesqrt(max(dist2, 1e-8)) * lum);
        weight += lum;
    }
    dir = weight > 0.0 ? dir / weight : vec3(0.0);
}

// The irradiance on a surface with normal `n` from the hemisphere ambient, the sun and the gathered lights. The lights' term is a lambert
// that goes flat as they surround the enemy (a short `dir`), so a ring of torches lights every side.
vec3 irradiance(vec3 n, vec3 colour, vec3 dir) {
    vec3 sum = mix(ground.rgb, sky.rgb, n.y * 0.5 + 0.5);
    if (sun_dir.w > 0.5) sum += sun_color.rgb * clamp(dot(n, sun_dir.xyz), 0.0, 1.0);
    sum += colour * clamp(dot(n, dir) + 0.4 * (1.0 - length(dir)), 0.0, 1.0);
    return sum;
}
