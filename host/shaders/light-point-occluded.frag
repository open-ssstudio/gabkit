#version 310 es
precision mediump float;
// RG stores opaque depth and a hard-edge bit. BA holds translucent depth and opacity.
layout(set=2,binding=0) uniform highp sampler2D atlas;
layout(set=3,binding=0,std140) uniform Occlusion { highp ivec4 shape; }; // width, rows used, PCF half-width, empty-row bits
layout(location=0) in highp vec2 texcoord;
layout(location=1) in vec4 color;
layout(location=2) flat in vec4 mode;
layout(location=0) out vec4 pixel;

highp vec4 entryAt(int bin, int row) {
    int x = bin < 0 ? bin + shape.x : bin;
    if (x >= shape.x) x -= shape.x;
    return texelFetch(atlas, ivec2(x, row), 0);
}

const float hard_flag = 0.5;
const highp float depth_slop = 1.0 / 512.0;

// Signed diamond coordinate in quarters of a turn. Inverse rays and span
// endpoints in shadow2d.zig use the same projection.
float pseudoAngle(vec2 ray) {
    float q = ray.y / (abs(ray.x) + abs(ray.y));
    return ray.x >= 0.0 ? q : (ray.y >= 0.0 ? 2.0 : -2.0) - q;
}

highp float opaqueDepth(highp vec2 rg) {
    highp float packed = dot(rg, vec2(65280.0, 255.0));
    return (packed - 32768.0 * step(hard_flag, rg.x)) / 32767.0;
}

float transmission(vec2 ba, highp float d) {
    return d > ba.x ? 1.0 - ba.y : 1.0;
}

void addTap(int bin, int row, highp float d, highp float far_depth, inout float sum, inout float weight) {
    highp vec4 entry = entryAt(bin, row);
    highp float depth = opaqueDepth(entry.rg);
    // Keep closer taps for soft silhouettes. Ignore taps that jump behind the
    // centre's opaque blocker, such as a ray that samples a farther room wall.
    if (depth <= far_depth) {
        sum += d > depth ? 0.0 : transmission(entry.ba, d);
        weight += 1.0;
    }
}

void main() {
    highp vec2 offset = texcoord * 2.0 - 1.0;
    highp float d = length(offset);
    float t = 1.0 - d;
    float a = t > 0.0 ? exp2(mode.z * log2(t)) : 0.0;
    int row = int(mode.w);
    highp uint empty_rows = uint(shape.w);
    bool empty = row < 32 && (empty_rows & (1u << uint(row))) != 0u;
    vec2 ray = offset;
    if (!empty && row < shape.y && d < 1.0 && any(notEqual(ray, vec2(0.0)))) {
        int bin = int(floor(pseudoAngle(ray) * (float(shape.x) * 0.25)));
        highp vec4 center = entryAt(bin, row);
        highp float depth = opaqueDepth(center.rg);
        highp float far_depth = depth + depth_slop;
        float transmitted = d > depth ? 0.0 : transmission(center.ba, d);
        // Beyond far_depth every eligible tap would return zero. A hard
        // enclosure bin also ignores neighbours, including at its corners.
        if (center.r < hard_flag && d <= far_depth) {
            float weight = 1.0;
            for (int i = 1; i <= shape.z; ++i) {
                addTap(bin - i, row, d, far_depth, transmitted, weight);
                addTap(bin + i, row, d, far_depth, transmitted, weight);
            }
            transmitted /= weight;
        }
        a *= transmitted;
    }
    pixel = vec4(color.rgb * (mode.y * a), 0.0);
}
