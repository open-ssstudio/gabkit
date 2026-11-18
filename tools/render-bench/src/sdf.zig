//! SDF shape quads, standing in for Apos.Shapes (see the approximation notes in the report).
//! The Apos.Shapes shader source is not in the NuGet package (only the compiled DLL), so this is an equivalent written
//! from scratch: each shape is a bounding quad whose fragment shader evaluates a rounded-rect or ellipse distance,
//! anti-aliases the edge with a 1 px ramp and mixes fill and border.
//!
//! Per-quad parameters ride in raylib's stock vertex format so quads batch normally:
//!   position.z   = half width px | half height px << 10 | fill alpha (0..15) << 20   (exact in a float, < 2^24)
//!   texcoord     = pixel offset from the shape centre
//!   colour.rgb   = fill; colour.a = ellipse << 7 | border (0.5 unit steps) << 4 | corner radius (units)
//! The border colour is the fill darkened (or the fill itself when the fill alpha is 0, for rings).
const std = @import("std");
const builtin = @import("builtin");
const rl = @import("rl");

const is_android = builtin.abi.isAndroid();

const vs_head = if (is_android) "#version 100\n" else "#version 330\n#define attribute in\n#define varying out\n";
const fs_head = if (is_android)
    "#version 100\n#ifdef GL_FRAGMENT_PRECISION_HIGH\nprecision highp float;\n#else\nprecision mediump float;\n#endif\n#define FRAG_OUT gl_FragColor\n"
else
    "#version 330\nout vec4 finalColor;\n#define varying in\n#define FRAG_OUT finalColor\n";

const vs_body =
    \\attribute vec3 vertexPosition;
    \\attribute vec2 vertexTexCoord;
    \\attribute vec4 vertexColor;
    \\uniform mat4 mvp;
    \\uniform float uUnit;
    \\varying vec2 vLocal;
    \\varying vec2 vHalf;
    \\varying vec2 vRB;
    \\varying vec4 vFill;
    \\varying float vEll;
    \\void main() {
    \\    float z = vertexPosition.z;
    \\    float aq = floor(z / 1048576.0);
    \\    float r1 = z - aq * 1048576.0;
    \\    float hh = floor(r1 / 1024.0);
    \\    float hw = r1 - hh * 1024.0;
    \\    float flags = floor(vertexColor.a * 255.0 + 0.5);
    \\    float ell = floor(flags / 128.0);
    \\    float f2 = flags - ell * 128.0;
    \\    float bq = floor(f2 / 16.0);
    \\    float rq = f2 - bq * 16.0;
    \\    vLocal = vertexTexCoord;
    \\    vHalf = vec2(hw, hh);
    \\    vRB = vec2(rq * uUnit, bq * 0.5 * uUnit);
    \\    vFill = vec4(vertexColor.rgb, aq / 15.0);
    \\    vEll = ell;
    \\    gl_Position = mvp * vec4(vertexPosition.xy, 0.0, 1.0);
    \\}
    \\
;

const fs_body =
    \\varying vec2 vLocal;
    \\varying vec2 vHalf;
    \\varying vec2 vRB;
    \\varying vec4 vFill;
    \\varying float vEll;
    \\void main() {
    \\    vec2 p = vLocal;
    \\    float sd;
    \\    if (vEll > 0.5) {
    \\        vec2 r = max(vHalf, vec2(0.5));
    \\        float k0 = length(p / r);
    \\        float k1 = length(p / (r * r));
    \\        sd = k1 > 0.0 ? k0 * (k0 - 1.0) / k1 : -min(r.x, r.y);
    \\    } else {
    \\        float rad = min(vRB.x, min(vHalf.x, vHalf.y));
    \\        vec2 q = abs(p) - vHalf + vec2(rad);
    \\        sd = min(max(q.x, q.y), 0.0) + length(max(q, vec2(0.0))) - rad;
    \\    }
    \\    float cover = clamp(0.5 - sd, 0.0, 1.0);
    \\    vec4 c = vFill;
    \\    if (vRB.y > 0.0) {
    \\        float inner = clamp(0.5 - (sd + vRB.y), 0.0, 1.0);
    \\        vec3 bc = vFill.a > 0.0 ? vFill.rgb * 0.45 : vFill.rgb;
    \\        c = vec4(mix(bc, vFill.rgb, inner), mix(1.0, vFill.a, inner));
    \\    }
    \\    FRAG_OUT = vec4(c.rgb, c.a * cover);
    \\}
    \\
;

var shader: rl.Shader = undefined;
/// Pixels per canvas unit; shape sizes below are in units.
pub var unit: f32 = 1;
/// Quads submitted since the scene last zeroed it (diagnostics).
pub var frame_quads: u32 = 0;

pub fn init(px_per_unit: f32) void {
    unit = px_per_unit;
    shader = rl.LoadShaderFromMemory(vs_head ++ vs_body, fs_head ++ fs_body);
    const loc = rl.GetShaderLocation(shader, "uUnit");
    rl.SetShaderValue(shader, loc, &unit, rl.SHADER_UNIFORM_FLOAT);
}

/// Start a run of SDF quads; ends any plain-sprite batch first (BeginShaderMode flushes).
pub fn begin() void {
    rl.BeginShaderMode(shader);
}

pub fn end() void {
    rl.EndShaderMode();
}

pub const Color = struct { r: u8, g: u8, b: u8, a: u8 = 255 };

fn quad(cx: f32, cy: f32, hw_f: f32, hh_f: f32, radius: f32, border: f32, is_ell: bool, c: Color) void {
    const hw: f32 = @max(1, @round(hw_f));
    const hh: f32 = @max(1, @round(hh_f));
    const a4: f32 = @round(@as(f32, @floatFromInt(c.a)) * 15.0 / 255.0);
    const z: f32 = hw + hh * 1024.0 + a4 * 1048576.0;
    const rq: u8 = @intFromFloat(std.math.clamp(@round(radius), 0, 15));
    const bq: u8 = @intFromFloat(std.math.clamp(@round(border * 2), 0, 7));
    const flags: u8 = (if (is_ell) @as(u8, 128) else 0) | (bq << 4) | rq;
    frame_quads += 1;
    const m = 2.0; // AA margin around the shape
    const ex = hw + m;
    const ey = hh + m;
    rl.rlBegin(rl.RL_QUADS);
    rl.rlColor4ub(c.r, c.g, c.b, flags);
    rl.rlTexCoord2f(-ex, -ey);
    rl.rlVertex3f(cx - ex, cy - ey, z);
    rl.rlTexCoord2f(-ex, ey);
    rl.rlVertex3f(cx - ex, cy + ey, z);
    rl.rlTexCoord2f(ex, ey);
    rl.rlVertex3f(cx + ex, cy + ey, z);
    rl.rlTexCoord2f(ex, -ey);
    rl.rlVertex3f(cx + ex, cy - ey, z);
    rl.rlEnd();
}

/// Rounded rectangle; x,y,w,h, corner radius and border width in canvas units (radius 0..15, border 0..3.5).
pub fn rect(x: f32, y: f32, w: f32, h: f32, radius: f32, border: f32, c: Color) void {
    quad((x + w / 2) * unit, (y + h / 2) * unit, w / 2 * unit, h / 2 * unit, radius, border, false, c);
}

/// Ellipse centred on cx,cy with radii rx,ry (units).
pub fn ellipse(cx: f32, cy: f32, rx: f32, ry: f32, border: f32, c: Color) void {
    quad(cx * unit, cy * unit, rx * unit, ry * unit, 0, border, true, c);
}
