// The ground fog's uniform block (docs/3d.md "Ground fog (G3-4d)"), shared by ground-fog.glsl and ground-fog-baked.frag. The including shader
// defines GFOG_UBO_SET (the uniform block's set) and FX, MOTION, SHAFTS as its variant needs before the include.
#include "classic-fog.glsl"

layout(set=GFOG_UBO_SET,binding=0,std140) uniform Fog {
    mat4 view_proj;
    vec4 grid;       // xy: the mesh centre (snapped to a texel), z: its size in metres, w: quads per side
    vec4 look;       // x: fog height, y: base world Y, z: hill scale, w: coverage scale
    vec4 drift;      // xy: the hills' offset in noise-uv, zw: the second layer's
    vec4 cover;      // xy: the coverage offset in noise-uv, z: cutoff, w: softness
    vec4 disc;       // xy: the player (the disc's centre), z: radius, w: edge softness
    vec4 tint;       // rgb: fog colour (linear), a: density
    vec4 shading;    // x: lighting, y: ground softness, z: camera fade, w: output encoding (0 linear, 1 sRGB, 2 gamma 2.2)
    vec4 eye;        // xyz: the camera, or the unit vector towards an orthographic one; w: 1 when orthographic
    vec4 fwd;        // xyz: the camera's forward axis, w: quads a side of a fog tile (the vertex shader)
    vec4 clip_map;   // clip z = x * d + y and clip w = z * d + w at view depth d
    vec4 screen;     // xy: the target's size in pixels, z: 1 when the sun shadow is on, w: carver count
    vec4 sun;        // xyz: unit vector towards the sun, w: 1 when it is on
    vec4 sun_color;
    vec4 sky;
    vec4 ground;
    vec4 field;      // the disturbance texture's world rect: xy: min x and z, zw: 1 / size (zw = 0: no texture)
    vec4 carver[8];  // x, y: centre, z: radius, w: strength
    uvec4 lit_info;  // y: the scene's shadow slice table (absolute vec4 offset into lit[])
    vec4 sun_shadow; // x: cascade count (0: none), y: fade start depth, z: fade end depth
    vec4 splits;     // the far view depth of each cascade
    vec4 shadow_bias; // x: normal offset in texels, y: offset toward the light in texels, zw: 1 / atlas size
    ClassicFog dfog;  // the scene's classic distance fog (color.w == 0: off), which the fog surface takes like any other surface
    vec4 detail;     // billows, self-shading, erosion, wisps
    vec4 detail_phase; // xy: tiled anchor, z: billow churn, w: ribbon churn
    vec4 ribbon;     // xy: wind axis, zw: tiled ribbon anchor
    vec4 finish;     // contact fade (m), light bowls, alpha dither gain, contact floor world Y
    vec4 pixel;      // xy: world-pixel offset modulo the dither tile; zw: detail atlas slice tilt per metre
    vec4 bake_rect;  // the baked shape's world rectangle (MOTION): xy min, zw max, in metres
    vec4 bake_map;   // x: the bake's texel size (m), y: 1 / (texel size * bake target size), zw: the drawn part of the target in texels
#ifdef FX
    // G3-4e, the FX variants only: flow-map advection and the lights in the fog.
    vec4 fx_flow;     // x: flow gain (0: off), y: period (s), z: largest displacement (m), w: weight of phase b
    vec4 fx_phase;    // x: phase a (0..1), y: phase b, z: light count, w: glow limit (0: off)
    vec4 fx_light;    // x: diffuse gain, y: glow gain, z: glow height (fraction of the layer), w: glow core (m^2)
    vec4 fx_lights[48]; // 16 lights of 3 vec4s: xyz position, w 1 / range; rgb colour * intensity, w spot offset; xyz spot axis, w spot scale (> 0: a spot)
#ifdef MOTION
    vec4 fx_motion;   // x: idle warp amplitude (m), y: advect detail, zw: ages of the two idle phases, with opposite signs
    vec4 fx_detail_wind_and_carve; // xy: the slice warp's wind offset (noise-uv), z: carve density power, w: idle phase b weight
#endif
#endif
#ifdef SHAFTS
    ivec4 shaft_slices;
    uvec4 shaft_params; // local count, atlas taps, FX replacement mask, two-bit shaft index per FX slot
    vec4 shaft_jitter;  // xyz: Halton offsets for march and atlas taps
    vec4 shaft_lights[12];
#endif
};

