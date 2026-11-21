//! Build-time art generator for the horde demo. Draws the enemy frames, hero marker,
//! shadow and the `.anim.zon` manifest; the sprite baker turns them into one atlas.
const std = @import("std");

const tau: f32 = std.math.tau;
pub const ss = 2; // supersampling factor
const max_w = 192;
const max_h = 192;
const frame_w = 128;
const frame_h = 128;
const hi_w = max_w * ss;

pub const Color = struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32 = 1,
};

pub const ink = Color{ .r = 0.055, .g = 0.06, .b = 0.10 };
pub const white = Color{ .r = 1, .g = 1, .b = 1 };
const shadow_c = Color{ .r = 0.01, .g = 0.02, .b = 0.05, .a = 0.32 };

const blob_body = Color{ .r = 0.25, .g = 0.85, .b = 0.45 };
const blob_belly = Color{ .r = 0.55, .g = 0.98, .b = 0.66 };
const blob_spot = Color{ .r = 0.10, .g = 0.55, .b = 0.30 };

const beetle_shell = Color{ .r = 0.88, .g = 0.38, .b = 0.16 };
const beetle_head = Color{ .r = 0.45, .g = 0.16, .b = 0.10 };
const beetle_horn = Color{ .r = 0.98, .g = 0.82, .b = 0.48 };
const beetle_spot = Color{ .r = 0.55, .g = 0.16, .b = 0.08 };

const bat_body = Color{ .r = 0.58, .g = 0.32, .b = 0.85 };
const bat_wing = Color{ .r = 0.40, .g = 0.18, .b = 0.62 };
const bat_eye = Color{ .r = 1.0, .g = 0.86, .b = 0.30 };

const Kind = enum { blob, beetle, bat };
const Clip = enum { walk, attack, hit, die };
const kinds = [_]Kind{ .blob, .beetle, .bat };

var hi: [max_w * ss * max_h * ss]Color = undefined;
var out_px: [max_w * max_h]png.Pixel = undefined;
var canvas_w: i32 = frame_w;
var canvas_h: i32 = frame_h;

const png = struct {
    const Pixel = [4]u8;
    extern fn stbi_write_png_to_mem(bytes: [*]const u8, stride: c_int, w: c_int, h: c_int, channels: c_int, len: *c_int) ?[*]u8;

    fn encode(a: std.mem.Allocator, pixels: []const Pixel, w: usize, h: usize) ![]u8 {
        var len: c_int = 0;
        const raw = stbi_write_png_to_mem(@ptrCast(pixels.ptr), @intCast(w * 4), @intCast(w), @intCast(h), 4, &len) orelse
            return error.EncodeFailed;
        defer std.c.free(@ptrCast(raw));
        return a.dupe(u8, raw[0..@intCast(len)]);
    }
};

pub fn clear(w: i32, h: i32) void {
    canvas_w = w;
    canvas_h = h;
    const transparent = Color{ .r = 0, .g = 0, .b = 0, .a = 0 };
    for (0..@intCast(h * ss)) |y| {
        @memset(hi[y * hi_w .. y * hi_w + @as(usize, @intCast(w * ss))], transparent);
    }
}

pub fn put(ix: i32, iy: i32, c: Color) void {
    if (ix < 0 or iy < 0 or ix >= canvas_w * ss or iy >= canvas_h * ss) return;
    const i: usize = @intCast(iy * hi_w + ix);
    const d = &hi[i];
    const a = std.math.clamp(c.a, 0, 1);
    if (a <= 0) return;
    d.r = c.r * a + d.r * (1 - a);
    d.g = c.g * a + d.g * (1 - a);
    d.b = c.b * a + d.b * (1 - a);
    d.a = a + d.a * (1 - a);
}

pub fn ellipse(cx: f32, cy: f32, rx: f32, ry: f32, c: Color) void {
    if (rx <= 0 or ry <= 0) return;
    const s: f32 = ss;
    var iy: i32 = @intFromFloat(@floor((cy - ry) * s));
    const iy_end: i32 = @intFromFloat(@ceil((cy + ry) * s));
    while (iy <= iy_end) : (iy += 1) {
        const py = (@as(f32, @floatFromInt(iy)) + 0.5) / s;
        var ix: i32 = @intFromFloat(@floor((cx - rx) * s));
        const ix_end: i32 = @intFromFloat(@ceil((cx + rx) * s));
        while (ix <= ix_end) : (ix += 1) {
            const px = (@as(f32, @floatFromInt(ix)) + 0.5) / s;
            const dx = (px - cx) / rx;
            const dy = (py - cy) / ry;
            if (dx * dx + dy * dy <= 1) put(ix, iy, c);
        }
    }
}

pub fn rotEllipse(cx: f32, cy: f32, rx: f32, ry: f32, angle: f32, c: Color) void {
    const ca = @cos(angle);
    const sa = @sin(angle);
    const r = @max(rx, ry);
    const s: f32 = ss;
    var iy: i32 = @intFromFloat(@floor((cy - r) * s));
    const iy_end: i32 = @intFromFloat(@ceil((cy + r) * s));
    while (iy <= iy_end) : (iy += 1) {
        const py = (@as(f32, @floatFromInt(iy)) + 0.5) / s;
        var ix: i32 = @intFromFloat(@floor((cx - r) * s));
        const ix_end: i32 = @intFromFloat(@ceil((cx + r) * s));
        while (ix <= ix_end) : (ix += 1) {
            const px = (@as(f32, @floatFromInt(ix)) + 0.5) / s;
            const dx = px - cx;
            const dy = py - cy;
            const u = (dx * ca + dy * sa) / rx;
            const v = (-dx * sa + dy * ca) / ry;
            if (u * u + v * v <= 1) put(ix, iy, c);
        }
    }
}

pub fn ring(cx: f32, cy: f32, radius: f32, thickness: f32, c: Color) void {
    const s: f32 = ss;
    const outer = radius + thickness * 0.5;
    var iy: i32 = @intFromFloat(@floor((cy - outer) * s));
    const iy_end: i32 = @intFromFloat(@ceil((cy + outer) * s));
    while (iy <= iy_end) : (iy += 1) {
        const py = (@as(f32, @floatFromInt(iy)) + 0.5) / s;
        var ix: i32 = @intFromFloat(@floor((cx - outer) * s));
        const ix_end: i32 = @intFromFloat(@ceil((cx + outer) * s));
        while (ix <= ix_end) : (ix += 1) {
            const px = (@as(f32, @floatFromInt(ix)) + 0.5) / s;
            const d = @sqrt((px - cx) * (px - cx) + (py - cy) * (py - cy));
            if (@abs(d - radius) <= thickness * 0.5) put(ix, iy, c);
        }
    }
}

pub fn capsule(x0: f32, y0: f32, x1: f32, y1: f32, r: f32, c: Color) void {
    const s: f32 = ss;
    var iy: i32 = @intFromFloat(@floor((@min(y0, y1) - r) * s));
    const iy_end: i32 = @intFromFloat(@ceil((@max(y0, y1) + r) * s));
    while (iy <= iy_end) : (iy += 1) {
        const py = (@as(f32, @floatFromInt(iy)) + 0.5) / s;
        var ix: i32 = @intFromFloat(@floor((@min(x0, x1) - r) * s));
        const ix_end: i32 = @intFromFloat(@ceil((@max(x0, x1) + r) * s));
        while (ix <= ix_end) : (ix += 1) {
            const px = (@as(f32, @floatFromInt(ix)) + 0.5) / s;
            const dx = x1 - x0;
            const dy = y1 - y0;
            const len2 = dx * dx + dy * dy;
            var t: f32 = 0;
            if (len2 > 0) t = std.math.clamp(((px - x0) * dx + (py - y0) * dy) / len2, 0, 1);
            const ex = px - (x0 + t * dx);
            const ey = py - (y0 + t * dy);
            if (ex * ex + ey * ey <= r * r) put(ix, iy, c);
        }
    }
}

pub fn eye(x: f32, y: f32, r: f32, look_x: f32) void {
    ellipse(x, y, r, r, white);
    ellipse(x + look_x, y, r * 0.55, r * 0.55, ink);
    ellipse(x + look_x - r * 0.22, y - r * 0.25, r * 0.18, r * 0.18, white);
}

fn xEye(x: f32, y: f32, r: f32) void {
    capsule(x - r, y - r, x + r, y + r, r * 0.35, ink);
    capsule(x - r, y + r, x + r, y - r, r * 0.35, ink);
}

fn drawBlob(clip: Clip, i: usize) void {
    const p = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(clipFrames(clip)));
    const ground: f32 = 124;
    var cx: f32 = 64;
    var sx: f32 = 1;
    var sy: f32 = 1;
    var bob: f32 = 0;
    switch (clip) {
        .walk => {
            const t = tau * p;
            bob = @sin(t) * 2.5;
            sy = 1 - 0.06 * @abs(@sin(t));
            sx = 1 + 0.06 * @abs(@sin(t));
        },
        .attack => {
            const l: [6]f32 = .{ 0, 0.10, 0.40, 0.75, 0.55, 0.25 };
            cx += l[i] * 26;
            sx = 1 + l[i] * 0.28;
            sy = 1 - l[i] * 0.14;
        },
        .hit => {
            cx -= 4 + @as(f32, @floatFromInt(i)) * 4;
            sx = 1.10;
            sy = 0.86;
        },
        .die => {
            const d: [5]f32 = .{ 0.10, 0.28, 0.50, 0.72, 0.90 };
            sx = 1 + d[i] * 0.55;
            sy = 1 - d[i] * 0.55;
        },
    }
    const rx = 34 * sx;
    const ry = 31 * sy;
    const cy = ground - ry + bob;

    ellipse(cx, cy, rx + 2.5, ry + 2.5, ink);
    ellipse(cx, cy, rx, ry, blob_body);
    // Feet sit in front of the body so the silhouette is not a plain circle.
    ellipse(cx - 17, ground - 4, 11.5, 7.5, ink);
    ellipse(cx - 17, ground - 4, 9, 5.5, blob_body);
    ellipse(cx + 17, ground - 4, 11.5, 7.5, ink);
    ellipse(cx + 17, ground - 4, 9, 5.5, blob_body);
    ellipse(cx - rx * 0.44, cy - ry * 0.34, 5.5, 4.5, blob_spot);
    ellipse(cx + rx * 0.20, cy - ry * 0.56, 4.5, 4.0, blob_spot);
    ellipse(cx + rx * 0.52, cy - ry * 0.10, 3.5, 3.0, blob_spot);

    const ey = cy - ry * 0.14;
    const ex = rx * 0.40;
    if (clip == .die) {
        xEye(cx - ex, ey, 6);
        xEye(cx + ex, ey, 6);
    } else {
        eye(cx - ex, ey, 7.5, 2.5);
        eye(cx + ex, ey, 7.5, 2.5);
    }
    if (clip != .attack) {
        capsule(cx - 5, cy + ry * 0.18, cx - 1, cy + ry * 0.26, 1.0, ink);
        capsule(cx - 1, cy + ry * 0.26, cx + 5, cy + ry * 0.18, 1.0, ink);
    }
    if (clip == .attack and i == 3) {
        ellipse(cx + 2, cy + ry * 0.34, 9, 7, ink);
        ellipse(cx + 2, cy + ry * 0.34, 5.5, 4, Color{ .r = 0.75, .g = 0.25, .b = 0.30 });
    }
}

fn drawBeetle(clip: Clip, i: usize) void {
    const p = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(clipFrames(clip)));
    const ground: f32 = 124;
    var cx: f32 = 64;
    var lift: f32 = 0;
    var squash: f32 = 1;
    var leg_wave: f32 = 0;
    switch (clip) {
        .walk => {
            leg_wave = 7;
            lift = @sin(tau * p) * 1.5;
        },
        .attack => {
            const l: [6]f32 = .{ 0, 0.15, 0.55, 0.90, 0.60, 0.25 };
            cx += l[i] * 14;
            leg_wave = -l[i] * 5;
            squash = 1 + l[i] * 0.08;
        },
        .hit => {
            cx -= 4 + @as(f32, @floatFromInt(i)) * 4;
            leg_wave = 12;
            squash = 0.92;
        },
        .die => {
            const lift_steps: [5]f32 = .{ 0, 3, 8, 14, 20 };
            const squash_steps: [5]f32 = .{ 0, 0.08, 0.18, 0.30, 0.42 };
            lift = -lift_steps[i];
            squash = 1 - squash_steps[i];
            leg_wave = 16;
        },
    }
    const by = ground - 24 + lift;

    // legs behind the shell
    for ([2]f32{ -1, 1 }) |side| {
        for (0..3) |j| {
            const b = by + 10;
            const fx = cx + side * (35 + @as(f32, @floatFromInt(j)) * 2) + @sin(p * tau * 2 + @as(f32, @floatFromInt(j)) * 1.7) * leg_wave;
            const fy = ground - 2 - @abs(@sin(p * tau * 2 + @as(f32, @floatFromInt(j)) * 1.7)) * (if (clip == .walk) @as(f32, 5) else 0);
            capsule(cx + side * 17, b, fx, fy, 2.6, ink);
        }
    }

    ellipse(cx, by, 36 * squash, 25, ink);
    ellipse(cx, by, 33.5 * squash, 22.5, beetle_shell);
    capsule(cx, by - 21, cx, by + 21, 1.3, beetle_spot);
    ellipse(cx - 15, by - 9, 6, 4.5, beetle_spot);
    ellipse(cx + 11, by - 14, 5, 3.5, beetle_spot);
    ellipse(cx + 16, by + 5, 4, 3, beetle_spot);

    const head_x = cx + 29 * squash;
    ellipse(head_x, by + 3, 14, 13, ink);
    ellipse(head_x, by + 3, 11.5, 10.5, beetle_head);
    capsule(head_x + 8, by - 6, head_x + 22, by - 22, 5.2, ink);
    capsule(head_x + 8, by - 6, head_x + 22, by - 22, 3.4, beetle_horn);
    if (clip == .attack and i == 3) {
        capsule(head_x + 22, by - 22, head_x + 40, by - 34, 2.4, white);
        ring(head_x + 40, by - 34, 6, 2.5, white);
    }

    if (clip == .die) {
        xEye(head_x + 4, by, 3.5);
    } else {
        eye(head_x + 5, by - 2, 3.8, 1.4);
    }
}

fn drawBat(clip: Clip, i: usize) void {
    const p = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(clipFrames(clip)));
    const cx: f32 = 64;
    var cy: f32 = 62;
    var wing: f32 = 0.25;
    var sx: f32 = 1;
    var sy: f32 = 1;
    switch (clip) {
        .walk => {
            cy += @sin(tau * p) * 4;
            wing = 0.15 + @sin(tau * p) * 0.45;
        },
        .attack => {
            const d: [6]f32 = .{ -8, 10, 28, 40, 24, 6 };
            cy += d[i];
            wing = if (i == 2 or i == 3) 0.05 else 0.25;
        },
        .hit => {
            cy -= 10;
            wing = 0.95;
            sx = 0.9;
            sy = 1.1;
        },
        .die => {
            const d: [5]f32 = .{ 12, 30, 48, 58, 60 };
            const grow: [5]f32 = .{ 0, 0.1, 0.2, 0.3, 0.4 };
            cy += d[i];
            wing = 1.15;
            sx = 1 + grow[i];
            sy = 1 - grow[i];
        },
    }

    rotEllipse(cx - 30, cy - 2, 33 * sx, 10 * sy, wing, ink);
    rotEllipse(cx + 30, cy - 2, 33 * sx, 10 * sy, -wing, ink);
    rotEllipse(cx - 30, cy - 2, 30 * sx, 7.5 * sy, wing, bat_wing);
    rotEllipse(cx + 30, cy - 2, 30 * sx, 7.5 * sy, -wing, bat_wing);

    ellipse(cx, cy, 16 * sx, 20 * sy, ink);
    ellipse(cx, cy, 13.5 * sx, 17.5 * sy, bat_body);
    ellipse(cx, cy + 8, 8, 7, Color{ .r = 0.72, .g = 0.55, .b = 0.92, .a = 0.55 });
    capsule(cx - 8, cy - 13, cx - 12, cy - 27, 4, ink);
    capsule(cx + 8, cy - 13, cx + 12, cy - 27, 4, ink);
    capsule(cx - 8, cy - 14, cx - 11, cy - 25, 2.2, bat_wing);
    capsule(cx + 8, cy - 14, cx + 11, cy - 25, 2.2, bat_wing);

    if (clip == .die) {
        xEye(cx - 5.5, cy - 6, 3);
        xEye(cx + 5.5, cy - 6, 3);
    } else {
        eye(cx - 5.5, cy - 6, 3.4, 1);
        eye(cx + 5.5, cy - 6, 3.4, 1);
    }
    capsule(cx - 4, cy + 9, cx - 4, cy + 13, 1.1, white);
    capsule(cx + 4, cy + 9, cx + 4, cy + 16, 1.1, white);
}

fn drawHero() void {
    clear(192, 192);
    const cx: f32 = 96;
    const cy: f32 = 96;
    ellipse(cx, cy, 88, 88, Color{ .r = 1, .g = 0.92, .b = 0.55, .a = 0.05 });
    ellipse(cx, cy, 68, 68, Color{ .r = 1, .g = 0.90, .b = 0.50, .a = 0.07 });
    ellipse(cx, cy, 50, 50, Color{ .r = 1, .g = 0.88, .b = 0.45, .a = 0.10 });
    ring(cx, cy, 38, 3.5, Color{ .r = 1.0, .g = 0.86, .b = 0.40 });
    ellipse(cx, cy, 26, 26, Color{ .r = 0.98, .g = 0.84, .b = 0.42 });
    ellipse(cx, cy, 17, 17, Color{ .r = 1.0, .g = 0.97, .b = 0.86 });
    ellipse(cx, cy, 8, 8, white);
}

fn drawShadow() void {
    clear(128, 64);
    ellipse(64, 32, 50, 12, shadow_c);
    ellipse(64, 32, 36, 8, Color{ .r = 0.01, .g = 0.02, .b = 0.05, .a = 0.30 });
}

fn clipFrames(clip: Clip) usize {
    return switch (clip) {
        .walk => 8,
        .attack => 6,
        .hit => 2,
        .die => 5,
    };
}

fn kindName(kind: Kind) []const u8 {
    return @tagName(kind);
}

pub fn emit(io: std.Io, out: std.Io.Dir, a: std.mem.Allocator, name: []const u8) !void {
    const w: usize = @intCast(canvas_w);
    const h: usize = @intCast(canvas_h);
    const inv: f32 = 1.0 / @as(f32, ss * ss);
    for (0..h) |y| {
        for (0..w) |x| {
            var r: f32 = 0;
            var g: f32 = 0;
            var b: f32 = 0;
            var alpha: f32 = 0;
            for (0..ss) |dy| {
                for (0..ss) |dx| {
                    const c = hi[(y * ss + dy) * hi_w + x * ss + dx];
                    r += c.r * c.a;
                    g += c.g * c.a;
                    b += c.b * c.a;
                    alpha += c.a;
                }
            }
            const cov = alpha * inv;
            var rgb = [3]f32{ 0, 0, 0 };
            if (alpha > 0) rgb = .{ r / alpha, g / alpha, b / alpha };
            out_px[y * w + x] = .{
                @intFromFloat(std.math.clamp(rgb[0], 0, 1) * 255),
                @intFromFloat(std.math.clamp(rgb[1], 0, 1) * 255),
                @intFromFloat(std.math.clamp(rgb[2], 0, 1) * 255),
                @intFromFloat(std.math.clamp(cov, 0, 1) * 255),
            };
        }
    }
    const bytes = try png.encode(a, out_px[0 .. w * h], w, h);
    try out.writeFile(io, .{ .sub_path = name, .data = bytes });
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) return error.MissingOutputDirectory;

    var out = try std.Io.Dir.cwd().createDirPathOpen(io, args[1], .{});
    defer out.close(io);

    drawShadow();
    try emit(io, out, a, "00_shadow.png");
    drawHero();
    try emit(io, out, a, "01_hero.png");

    for (kinds) |kind| {
        for (std.enums.values(Clip)) |clip| {
            const count = clipFrames(clip);
            for (0..count) |i| {
                clear(frame_w, frame_h);
                switch (kind) {
                    .blob => drawBlob(clip, i),
                    .beetle => drawBeetle(clip, i),
                    .bat => drawBat(clip, i),
                }
                const name = try std.fmt.allocPrint(a, "{s}_{s}_{d}.png", .{ kindName(kind), @tagName(clip), i });
                try emit(io, out, a, name);
            }
        }
    }

    var m: std.Io.Writer.Allocating = .init(a);
    defer m.deinit();
    const w = &m.writer;
    try w.writeAll(
        \\.{
        \\    .default_pivot = .{ 0.5, 1.0 },
        \\    .default_ms = 80,
        \\    .pivots = .{
        \\        .{ .frame = "00_shadow.png", .pivot = .{ 0.5, 0.5 } },
        \\        .{ .frame = "01_hero.png", .pivot = .{ 0.5, 0.5 } },
        \\    },
        \\    .clips = .{
        \\
    );
    for (kinds) |kind| {
        const k = kindName(kind);
        try w.print("        .{{ .name = .{s}_walk, .frames = .{{\"{s}_walk_*\"}} }},\n", .{ k, k });
        try w.print("        .{{ .name = .{s}_attack, .frames = .{{\"{s}_attack_*\"}}, .loop = .once, .events = .{{ .{{ .frame = 3, .name = .impact }} }} }},\n", .{ k, k });
        try w.print("        .{{ .name = .{s}_hit, .frames = .{{\"{s}_hit_*\"}}, .loop = .once }},\n", .{ k, k });
        try w.print("        .{{ .name = .{s}_die, .frames = .{{\"{s}_die_*\"}}, .loop = .once }},\n", .{ k, k });
    }
    try w.writeAll("    },\n}\n");
    try out.writeFile(io, .{ .sub_path = "sprites.anim.zon", .data = w.buffered() });
}
