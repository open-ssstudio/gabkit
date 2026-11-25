#version 450
// Metal-rough PBR fragment stage: the glTF 2.0 specification's metallic-roughness BRDF (Appendix B: Lambert diffuse
// weighted by 1 - F, GGX normal distribution, height-correlated Smith visibility, Schlick Fresnel) under one directional
// light, with a flat or hemispheric ambient. The ambient specular uses the analytic environment BRDF fit of
// B. Karis, "Physically Based Shading on Mobile" (2014). Variants: ALPHA_MASK discards below the cutoff, ALPHA_BLEND
// writes the base alpha, neither forces alpha 1. Output is linear radiance; `misc.x` selects sRGB encoding and clamp.
layout(location=0) in vec3 v_world;
layout(location=1) in vec3 v_normal;
layout(location=2) in vec4 v_tangent;
layout(location=3) in vec2 v_uv;
layout(location=4) in vec4 v_color;
layout(location=5) flat in vec2 v_override;
layout(location=6) flat in vec3 v_emissive;
layout(location=0) out vec4 out_color;
layout(set=2,binding=0) uniform sampler2D t_base;
layout(set=2,binding=1) uniform sampler2D t_mr;
layout(set=2,binding=2) uniform sampler2D t_normal;
layout(set=2,binding=3) uniform sampler2D t_occlusion;
layout(set=2,binding=4) uniform sampler2D t_emissive;
layout(set=3,binding=0,std140) uniform Scene {
    vec4 sun_dir;    // xyz: unit vector towards the light, w: 1 when the sun is on
    vec4 sun_color;  // rgb: colour * intensity (1 lights a white diffuse surface to 1)
    vec4 sky;        // rgb: ambient from above (the flat ambient is sky = ground)
    vec4 ground;     // rgb: ambient from below
    vec4 camera;     // xyz: camera position, or the unit vector towards an orthographic camera; w: 1 when orthographic
    vec4 misc;       // x: 1 encodes the output as sRGB, 2 as unclamped gamma 2.2
};
layout(set=3,binding=1,std140) uniform Material {
    vec4 base_color;
    vec4 emissive;   // rgb factor, w: occlusion strength
    vec4 params;     // metallic, roughness, normal scale, alpha cutoff
    uvec4 flags;     // x: bit 0 normal map, bit 1 base colour is sRGB, bit 2 emissive is sRGB
};

const float PI = 3.14159265359;

vec3 srgbToLinear(vec3 c) {
    return mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(0.04045, c));
}

vec3 linearToSrgb(vec3 c) {
    c = clamp(c, 0.0, 1.0);
    return mix(c * 12.92, 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055, step(0.0031308, c));
}

vec3 ambientAt(vec3 d) {
    return mix(ground.rgb, sky.rgb, d.y * 0.5 + 0.5);
}

vec3 envBrdf(vec3 f0, float roughness, float n_dot_v) {
    const vec4 c0 = vec4(-1.0, -0.0275, -0.572, 0.022);
    const vec4 c1 = vec4(1.0, 0.0425, 1.04, -0.04);
    vec4 r = roughness * c0 + c1;
    float a004 = min(r.x * r.x, exp2(-9.28 * n_dot_v)) * r.x + r.y;
    vec2 ab = vec2(-1.04, 1.04) * a004 + r.zw;
    return f0 * ab.x + ab.y;
}

void main() {
    vec4 base = texture(t_base, v_uv);
    if ((flags.x & 2u) != 0u) base.rgb = srgbToLinear(base.rgb);
    base *= base_color * v_color;
    float alpha = base.a;
#if defined(ALPHA_MASK)
    if (alpha < params.w) discard;
    alpha = 1.0;
#elif !defined(ALPHA_BLEND)
    alpha = 1.0;
#endif

    // The shading frame of the face seen: a back face of a double-sided material flips the normal, the tangent and the
    // bitangent together (glTF's rule), so a normal map's bumps keep their handedness on the inside.
    vec3 n = normalize(v_normal);
    if ((flags.x & 1u) != 0u) {
        vec3 t = normalize(v_tangent.xyz);
        t = normalize(t - n * dot(n, t));
        vec3 b = cross(n, t) * v_tangent.w;
        if (!gl_FrontFacing) {
            n = -n;
            t = -t;
            b = -b;
        }
        vec3 tn = texture(t_normal, v_uv).xyz * 2.0 - 1.0;
        tn.xy *= params.z;
        n = normalize(mat3(t, b, n) * tn);
    } else if (!gl_FrontFacing) {
        n = -n;
    }
    vec3 v = camera.w > 0.5 ? camera.xyz : normalize(camera.xyz - v_world);

    vec4 mr = texture(t_mr, v_uv);
    float metallic = v_override.x >= 0.0 ? v_override.x : mr.b * params.x;
    float roughness = v_override.y >= 0.0 ? v_override.y : mr.g * params.y;
    metallic = clamp(metallic, 0.0, 1.0);
    roughness = clamp(roughness, 0.045, 1.0);
    float ao = 1.0 + emissive.w * (texture(t_occlusion, v_uv).r - 1.0);
    vec3 glow = texture(t_emissive, v_uv).rgb;
    if ((flags.x & 4u) != 0u) glow = srgbToLinear(glow);
    glow = glow * emissive.rgb + v_emissive;

    vec3 f0 = mix(vec3(0.04), base.rgb, metallic);
    vec3 diffuse_color = base.rgb * (1.0 - metallic);
    float a = roughness * roughness;
    float a2 = a * a;
    float n_dot_v = max(dot(n, v), 1e-4);
    vec3 color = vec3(0.0);
    if (sun_dir.w > 0.5) {
        vec3 l = sun_dir.xyz;
        vec3 h = normalize(l + v);
        float n_dot_l = clamp(dot(n, l), 0.0, 1.0);
        float n_dot_h = clamp(dot(n, h), 0.0, 1.0);
        float v_dot_h = clamp(dot(v, h), 0.0, 1.0);
        vec3 fresnel = f0 + (1.0 - f0) * pow(1.0 - v_dot_h, 5.0);
        float d_denom = n_dot_h * n_dot_h * (a2 - 1.0) + 1.0;
        float distribution = a2 / (PI * d_denom * d_denom);
        float visibility = 0.5 / max(n_dot_l * sqrt(n_dot_v * n_dot_v * (1.0 - a2) + a2) + n_dot_v * sqrt(n_dot_l * n_dot_l * (1.0 - a2) + a2), 1e-5);
        vec3 specular = fresnel * distribution * visibility;
        vec3 diffuse = (1.0 - fresnel) * diffuse_color / PI;
        color += (diffuse + specular) * sun_color.rgb * PI * n_dot_l;
    }
    vec3 r = reflect(-v, n);
    vec3 env = ambientAt(normalize(mix(r, n, a)));
    color += (ambientAt(n) * diffuse_color + env * envBrdf(f0, roughness, n_dot_v)) * ao;
    color += glow;
    // 1: sRGB, clamped (an 8-bit target). 2: gamma 2.2 unclamped (an RGBA16F target: the post composite decodes with 2.2 and
    // tonemaps, so a lit highlight above 1 survives).
    if (misc.x > 1.5) color = pow(max(color, vec3(0.0)), vec3(1.0 / 2.2));
    else if (misc.x > 0.5) color = linearToSrgb(color);
    out_color = vec4(color, alpha);
}
