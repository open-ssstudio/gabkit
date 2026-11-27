#version 450
// RG stores opaque depth and a hard-edge bit. BA holds translucent depth and opacity.
layout(set=2,binding=0) uniform sampler2D atlas;
layout(set=3,binding=0,std140) uniform Occlusion { ivec4 shape; }; // width, rows used, PCF half-width, unused
layout(location=0) in vec2 texcoord;
layout(location=1) in vec4 color;
layout(location=2) flat in vec4 mode;
layout(location=0) out vec4 pixel;

vec4 entryAt(int bin, int row) {
    int x = (bin + shape.x) % shape.x;
    return texelFetch(atlas, ivec2(x, row), 0);
}

const float hard_flag = 127.5 / 255.0;

float visibility(vec4 entry, float d) {
    float packed = dot(entry.rg, vec2(65280.0, 255.0));
    float opaque_depth = (packed - 32768.0 * step(hard_flag, entry.r)) / 32767.0;
    if (d > opaque_depth) return 0.0;
    return d > entry.b ? 1.0 - entry.a : 1.0;
}

void main() {
    vec2 offset = texcoord * 2.0 - 1.0;
    float d = length(offset);
    float t = 1.0 - d;
    float a = t > 0.0 ? exp2(mode.z * log2(t)) : 0.0;
    int row = int(mode.w);
    if (row < shape.y && d > 0.0 && d < 1.0) {
        // A coordinate on the horizontal axis also avoids atan(0, 0) and the undefined x=0 case in GLSL.
        float angle = abs(offset.x) > 0.0 ? atan(offset.y, offset.x) : sign(offset.y) * 1.57079632679;
        int bin = int(floor(fract(angle * 0.15915494309) * float(shape.x)));
        vec4 center = entryAt(bin, row);
        float transmitted = visibility(center, d);
        // Rows for a light inside an opaque shape use conservative depths.
        // Blurring those depths across corners would leak light out of the shape.
        if (center.r < hard_flag && shape.z > 0) {
            for (int i = 1; i <= shape.z; ++i) {
                transmitted += visibility(entryAt(bin - i, row), d);
                transmitted += visibility(entryAt(bin + i, row), d);
            }
            transmitted /= float(2 * shape.z + 1);
        }
        a *= transmitted;
    }
    pixel = vec4(color.rgb * (mode.y * a), 0.0);
}
