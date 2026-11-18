//! Benchmark scenes. Add one by writing a `Scene` and appending it to `scenes`; a tap on screen advances to the next.
const std = @import("std");
const rl = @import("rl");

const sc = @import("scene.zig");
const snk = @import("snk.zig");
const story = @import("story.zig");

pub const Phase = sc.Phase;
pub const Scene = sc.Scene;

pub const scenes = [_]Scene{ ladder, snk.fight_old, snk.fight_now, snk.pause_old, snk.pause_now, snk.sdf_ladder, story.home, story.story, story.story_home, story.story_atlas };

// ---- scene 0: fill ladder --------------------------------------------------------------
// N full-screen alpha-blended quads sampling a generated 64x64 RGBA texture; N cycles 1,2,4,8,16 every 4 s.

const ladder = Scene{
    .name = "fill ladder",
    .duration = 20.0,
    .init = ladderInit,
    .update = ladderUpdate,
    .draw = ladderDraw,
    .phase = ladderPhase,
};

const ladder_ns = [_]u32{ 1, 2, 4, 8, 16 };
const ladder_step_s = 4.0;

var ladder_tex: rl.Texture2D = undefined;

fn ladderInit(w: f32, h: f32) void {
    _ = w;
    _ = h;
    const size = 64;
    var px: [size * size * 4]u8 = undefined;
    for (0..size) |y| {
        for (0..size) |x| {
            const i = (y * size + x) * 4;
            const fx = (@as(f32, @floatFromInt(x)) + 0.5) / size * 2.0 - 1.0;
            const fy = (@as(f32, @floatFromInt(y)) + 0.5) / size * 2.0 - 1.0;
            const r = @min(1.0, @sqrt(fx * fx + fy * fy));
            const checker: f32 = if ((x / 8 + y / 8) % 2 == 0) 1.0 else 0.75;
            px[i + 0] = @intFromFloat(255.0 * checker);
            px[i + 1] = @intFromFloat(255.0 * (1.0 - r) * checker);
            px[i + 2] = @intFromFloat(255.0 * r * checker);
            px[i + 3] = @intFromFloat(255.0 * (1.0 - 0.5 * r)); // never fully opaque, so every layer really blends
        }
    }
    const img = rl.Image{
        .data = &px,
        .width = size,
        .height = size,
        .mipmaps = 1,
        .format = rl.PIXELFORMAT_UNCOMPRESSED_R8G8B8A8,
    };
    ladder_tex = rl.LoadTextureFromImage(img); // uploads a copy
    rl.SetTextureFilter(ladder_tex, rl.TEXTURE_FILTER_BILINEAR);
}

fn ladderUpdate(t: f64) void {
    _ = t;
}

fn ladderStep(t: f64) usize {
    return @as(usize, @intFromFloat(t / ladder_step_s)) % ladder_ns.len;
}

fn ladderPhase(t: f64) Phase {
    const n = ladder_ns[ladderStep(t)];
    return .{ .id = n, .units = n };
}

fn ladderDraw(t: f64, w: f32, h: f32) void {
    rl.ClearBackground(.{ .r = 16, .g = 16, .b = 24, .a = 255 });
    const n = ladder_ns[ladderStep(t)];
    const src = rl.Rectangle{ .x = 0, .y = 0, .width = 64, .height = 64 };
    const dst = rl.Rectangle{ .x = 0, .y = 0, .width = w, .height = h };
    for (0..n) |i| {
        // Vary the tint per layer so no two consecutive quads are identical.
        const k: u8 = @intCast(i * 13 % 64);
        const tint = rl.Color{ .r = 255 - k, .g = 200 + k / 2, .b = 190 + k, .a = 110 };
        rl.DrawTexturePro(ladder_tex, src, dst, .{ .x = 0, .y = 0 }, 0, tint);
    }
}
