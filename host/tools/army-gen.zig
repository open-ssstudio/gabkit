//! Build-time art generator for the army demo: three team soldiers, team tents, a shadow and decor,
//! plus the `.anim.zon` manifest. It reuses horde-gen's supersampled raster helpers.
const std = @import("std");
const hg = @import("horde-gen.zig");

const Color = hg.Color;
const ink = hg.ink;
const tau: f32 = std.math.tau;

const Team = struct { name: []const u8, tunic: Color, dark: Color };
const teams = [_]Team{
    .{ .name = "red", .tunic = .{ .r = 0.86, .g = 0.20, .b = 0.20 }, .dark = .{ .r = 0.55, .g = 0.10, .b = 0.12 } },
    .{ .name = "blue", .tunic = .{ .r = 0.22, .g = 0.45, .b = 0.92 }, .dark = .{ .r = 0.12, .g = 0.24, .b = 0.60 } },
    .{ .name = "gold", .tunic = .{ .r = 0.96, .g = 0.76, .b = 0.18 }, .dark = .{ .r = 0.66, .g = 0.46, .b = 0.08 } },
};

const skin = Color{ .r = 0.96, .g = 0.76, .b = 0.58 };
const steel = Color{ .r = 0.72, .g = 0.76, .b = 0.82 };
const steel_dark = Color{ .r = 0.46, .g = 0.50, .b = 0.58 };
const leather = Color{ .r = 0.40, .g = 0.26, .b = 0.16 };
const wood = Color{ .r = 0.62, .g = 0.44, .b = 0.24 };
const canvas_cream = Color{ .r = 0.93, .g = 0.87, .b = 0.70 };
const canvas_shade = Color{ .r = 0.78, .g = 0.70, .b = 0.52 };

const Clip = enum { idle, walk, attack };

fn clipFrames(clip: Clip) usize {
    return switch (clip) {
        .idle => 2,
        .walk => 6,
        .attack => 4,
    };
}

fn limb(x0: f32, y0: f32, x1: f32, y1: f32, r: f32, c: Color) void {
    hg.capsule(x0, y0, x1, y1, r + 1.1, ink);
    hg.capsule(x0, y0, x1, y1, r, c);
}

/// Filled triangle, same supersampling as the other helpers.
fn tri(x0: f32, y0: f32, x1: f32, y1: f32, x2: f32, y2: f32, c: Color) void {
    const s: f32 = hg.ss;
    const lo_x: i32 = @intFromFloat(@floor(@min(x0, @min(x1, x2)) * s));
    const hi_x: i32 = @intFromFloat(@ceil(@max(x0, @max(x1, x2)) * s));
    const lo_y: i32 = @intFromFloat(@floor(@min(y0, @min(y1, y2)) * s));
    const hi_y: i32 = @intFromFloat(@ceil(@max(y0, @max(y1, y2)) * s));
    var iy = lo_y;
    while (iy <= hi_y) : (iy += 1) {
        const py = (@as(f32, @floatFromInt(iy)) + 0.5) / s;
        var ix = lo_x;
        while (ix <= hi_x) : (ix += 1) {
            const px = (@as(f32, @floatFromInt(ix)) + 0.5) / s;
            const e0 = (x1 - x0) * (py - y0) - (y1 - y0) * (px - x0);
            const e1 = (x2 - x1) * (py - y1) - (y2 - y1) * (px - x1);
            const e2 = (x0 - x2) * (py - y2) - (y0 - y2) * (px - x2);
            if ((e0 >= 0 and e1 >= 0 and e2 >= 0) or (e0 <= 0 and e1 <= 0 and e2 <= 0)) hg.put(ix, iy, c);
        }
    }
}

/// 48x64 frame, facing right, feet on y = 62.
fn drawSoldier(team: Team, clip: Clip, i: usize) void {
    const f: f32 = @floatFromInt(i);
    const ground: f32 = 62;
    const cx: f32 = 18;
    var bob: f32 = 0;
    var lean: f32 = 0;
    var swing: f32 = 0;
    // Spear butt and tip, relative to cx.
    var butt: [2]f32 = .{ 14, 60 };
    var tip: [2]f32 = .{ 14, 4 };
    switch (clip) {
        .idle => bob = f,
        .walk => {
            const p = tau * f / 6;
            bob = -@abs(@sin(p)) * 2.5;
            swing = @sin(p) * 7;
            lean = 1;
        },
        .attack => {
            const butts = [4][2]f32{ .{ -10, 42 }, .{ -4, 38 }, .{ 2, 36 }, .{ -2, 38 } };
            const tips = [4][2]f32{ .{ 14, 22 }, .{ 22, 32 }, .{ 24, 35 }, .{ 20, 31 } };
            butt = butts[i];
            tip = tips[i];
            const leans = [4]f32{ -1, 1, 3, 1 };
            lean = leans[i];
            swing = 5;
        },
    }
    const x = cx + lean;
    const hip = 42 + bob;

    limb(x, hip, cx - swing, ground - 1, 2.6, leather);
    limb(x, hip, cx + swing + 1, ground, 2.8, leather);
    // Spear shaft behind the body, steel head on the tip.
    const sx0 = cx + butt[0];
    const sx1 = cx + tip[0];
    limb(sx0, butt[1] + bob, sx1, tip[1] + bob, 1.1, wood);
    const dx = sx1 - sx0;
    const dy = tip[1] - butt[1];
    const len = @sqrt(dx * dx + dy * dy);
    hg.capsule(sx1, tip[1] + bob, sx1 + dx / len * 6, tip[1] + bob + dy / len * 6, 1.9, ink);
    hg.capsule(sx1, tip[1] + bob, sx1 + dx / len * 5, tip[1] + bob + dy / len * 5, 1.0, steel);

    hg.ellipse(x, 33 + bob, 10.4, 13.4, ink);
    hg.ellipse(x, 33 + bob, 9, 12, team.tunic);
    hg.capsule(x - 8, 41 + bob, x + 8, 41 + bob, 1.2, leather);
    limb(x, 28 + bob, x + 7, 36 + bob, 2.2, skin);

    hg.ellipse(x + 1, 19 + bob, 7.6, 7.8, ink);
    hg.ellipse(x + 1, 19 + bob, 6.4, 6.6, skin);
    hg.ellipse(x + 4, 20 + bob, 1.2, 1.2, ink);
    hg.ellipse(x, 14.5 + bob, 8.9, 7.2, ink);
    hg.ellipse(x, 14.5 + bob, 7.7, 6.0, steel);
    hg.ellipse(x - 1, 12.5 + bob, 4, 2.2, Color{ .r = 0.9, .g = 0.93, .b = 0.97 });
    limb(x - 3, 9 + bob, x - 9, 5 + bob, 2.4, team.tunic);

    hg.ellipse(x + 7, 35 + bob, 7.6, 11, ink);
    hg.ellipse(x + 7, 35 + bob, 6.3, 9.7, team.dark);
    hg.ellipse(x + 7, 35 + bob, 4.4, 7.8, team.tunic);
    hg.ellipse(x + 7, 35 + bob, 2, 2, steel);
}

/// 96x80 frame, base on y = 77. Frame 1 waves the flag.
fn drawTent(team: Team, i: usize) void {
    tri(48, 14, 3, 77, 93, 77, ink);
    tri(48, 17, 8, 75, 88, 75, canvas_cream);
    tri(48, 17, 8, 75, 48, 75, canvas_shade);
    tri(48, 36, 35, 75, 61, 75, leather);
    tri(48, 40, 39, 75, 57, 75, Color{ .r = 0.16, .g = 0.10, .b = 0.08 });
    // Team valance along the base and a stripe up the left edge.
    tri(8, 75, 22, 62, 24, 75, team.tunic);
    tri(88, 75, 74, 62, 72, 75, team.tunic);
    tri(34, 52, 48, 40, 62, 52, team.dark);
    tri(37, 52, 48, 43, 59, 52, team.tunic);
    hg.capsule(48, 16, 48, 3, 1.6, ink);
    hg.capsule(48, 16, 48, 4, 0.9, wood);
    const wave: f32 = if (i == 0) 0 else 4;
    tri(49, 2, 70, 5 + wave, 49, 12, ink);
    tri(49.5, 3.5, 66, 6 + wave, 49.5, 10.5, team.tunic);
}

fn drawShadow() void {
    hg.clear(64, 24);
    hg.ellipse(32, 12, 28, 9, Color{ .r = 0.01, .g = 0.04, .b = 0.02, .a = 0.30 });
    hg.ellipse(32, 12, 20, 6, Color{ .r = 0.01, .g = 0.04, .b = 0.02, .a = 0.28 });
}

fn drawDecor(kind: usize) void {
    const blade_a = Color{ .r = 0.20, .g = 0.55, .b = 0.18 };
    const blade_b = Color{ .r = 0.34, .g = 0.70, .b = 0.24 };
    switch (kind) {
        0 => {
            hg.clear(28, 22);
            const xs = [_]f32{ 6, 10, 14, 18, 22 };
            const tops = [_]f32{ 6, 2, 8, 3, 7 };
            for (xs, tops, 0..) |x, top, j| {
                hg.capsule(x, 20, x + (@as(f32, @floatFromInt(j)) - 2) * 1.6, top, 1.5, if (j % 2 == 0) blade_a else blade_b);
            }
        },
        1 => {
            hg.clear(40, 26);
            hg.ellipse(20, 17, 17.5, 8.5, ink);
            hg.ellipse(20, 17, 16, 7.2, Color{ .r = 0.50, .g = 0.52, .b = 0.56 });
            hg.ellipse(15, 13, 9, 4.5, Color{ .r = 0.64, .g = 0.66, .b = 0.70 });
            hg.ellipse(28, 19, 7, 3, Color{ .r = 0.38, .g = 0.40, .b = 0.45 });
        },
        2 => {
            hg.clear(48, 34);
            hg.ellipse(24, 22, 21.5, 11.5, ink);
            hg.ellipse(24, 22, 20, 10, Color{ .r = 0.14, .g = 0.44, .b = 0.18 });
            hg.ellipse(16, 17, 11, 8, Color{ .r = 0.18, .g = 0.52, .b = 0.22 });
            hg.ellipse(30, 15, 10, 7, Color{ .r = 0.24, .g = 0.62, .b = 0.26 });
            hg.ellipse(21, 14, 5, 3, Color{ .r = 0.38, .g = 0.76, .b = 0.34 });
            for ([_][2]f32{ .{ 14, 21 }, .{ 27, 22 }, .{ 33, 17 } }) |p| hg.ellipse(p[0], p[1], 1.7, 1.7, Color{ .r = 0.92, .g = 0.25, .b = 0.30 });
        },
        else => {
            hg.clear(32, 22);
            for ([_]f32{ 7, 13, 19, 25 }, 0..) |x, j| {
                hg.capsule(x, 20, x, 8 + @as(f32, @floatFromInt(j % 2)) * 5, 0.9, blade_a);
                hg.ellipse(x, 7 + @as(f32, @floatFromInt(j % 2)) * 5, 2.6, 2.6, if (j % 2 == 0) Color{ .r = 0.98, .g = 0.95, .b = 0.80 } else Color{ .r = 0.98, .g = 0.84, .b = 0.30 });
            }
        },
    }
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) return error.MissingOutputDirectory;

    var out = try std.Io.Dir.cwd().createDirPathOpen(io, args[1], .{});
    defer out.close(io);

    // Frames sort by name: the shadow is region 0, decor regions 1..4, then the clips.
    drawShadow();
    try hg.emit(io, out, a, "00_shadow.png");
    for (0..4) |k| {
        drawDecor(k);
        try hg.emit(io, out, a, try std.fmt.allocPrint(a, "01_decor_{d}.png", .{k}));
    }
    for (teams) |team| {
        for (std.enums.values(Clip)) |clip| {
            for (0..clipFrames(clip)) |i| {
                hg.clear(48, 64);
                drawSoldier(team, clip, i);
                try hg.emit(io, out, a, try std.fmt.allocPrint(a, "{s}_{s}_{d}.png", .{ team.name, @tagName(clip), i }));
            }
        }
        for (0..2) |i| {
            hg.clear(96, 80);
            drawTent(team, i);
            try hg.emit(io, out, a, try std.fmt.allocPrint(a, "{s}_tent_{d}.png", .{ team.name, i }));
        }
    }

    var m: std.Io.Writer.Allocating = .init(a);
    defer m.deinit();
    const w = &m.writer;
    try w.writeAll(
        \\.{
        \\    .default_pivot = .{ 0.5, 1.0 },
        \\    .default_ms = 90,
        \\    .pivots = .{
        \\        .{ .frame = "00_shadow.png", .pivot = .{ 0.5, 0.5 } },
        \\    },
        \\    .clips = .{
        \\
    );
    for (teams) |team| {
        const n = team.name;
        try w.print("        .{{ .name = .{s}_idle, .frames = .{{\"{s}_idle_*\"}}, .ms = 450 }},\n", .{ n, n });
        try w.print("        .{{ .name = .{s}_walk, .frames = .{{\"{s}_walk_*\"}} }},\n", .{ n, n });
        try w.print("        .{{ .name = .{s}_attack, .frames = .{{\"{s}_attack_*\"}}, .loop = .once, .events = .{{ .{{ .frame = 2, .name = .strike }} }} }},\n", .{ n, n });
        try w.print("        .{{ .name = .{s}_tent, .frames = .{{\"{s}_tent_*\"}}, .ms = 320 }},\n", .{ n, n });
    }
    try w.writeAll("    },\n}\n");
    try out.writeFile(io, .{ .sub_path = "sprites.anim.zon", .data = w.buffered() });
}
