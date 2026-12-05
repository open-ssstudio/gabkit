//! The world text scene (GKIT-115.7): damage numbers and labels anchored in a 960 x 1600 world, seen through a 480 x 800 canvas
//! and a camera. Top to bottom: four pops of one look at ages 0, 0.1, 0.3 and 0.5 s (born big, settled, rising, fading); one
//! number that three quick hits on the same enemy merged into; three numbers on one enemy in three lanes; an outline over a bright
//! panel and a shadow and a prefix over a dark one; steady labels, one pulled inside the left edge and one cut by it. A label at
//! the top is cut by the area, so the letterbox bar stays clean.
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const Rig = @import("rig.zig").Rig;
const Color = @import("rig.zig").Color;
const WorldText = host.WorldText;
const Look = WorldText.Look;

pub const name = "text";

const canvas: [2]f32 = .{ 480, 800 };
const world_size: [2]f32 = .{ 960, 1600 };
/// The canvas point (0, 0) is this world point: the camera looks at the middle of the world, a little off.
const origin: [2]f32 = .{ 150, 100 };
const tile: f32 = 40;
const bar_colour: Color = .{ .r = 10, .g = 10, .b = 14, .a = 255 };
const white: Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
const gold: Color = .{ .r = 255, .g = 200, .b = 40, .a = 255 };
const ink: Color = .{ .r = 20, .g = 20, .b = 30, .a = 255 };
const green: Color = .{ .r = 90, .g = 230, .b = 110, .a = 255 };
const bright_panel: Color = .{ .r = 235, .g = 235, .b = 215, .a = 255 };
const dark_panel: Color = .{ .r = 20, .g = 24, .b = 40, .a = 255 };
const enemy_colour: Color = .{ .r = 190, .g = 60, .b = 70, .a = 255 };

/// The ages of the three numbers in the lanes, oldest first. All are before the fade, so each is the full colour.
const lane_ages = [3]f32{ 0.3, 0.15, 0 };
const sizes = [_][2]u32{ .{ 720, 1600 }, .{ 1080, 1920 } };

fn at(x: f32, y: f32) [2]f32 {
    return .{ origin[0] + x, origin[1] + y };
}

const Style = struct { pop: host.ui.text_api.StyleId, small: host.ui.text_api.StyleId };

/// What the check needs to find again after the drawing.
const Spots = struct {
    ages: [4][2]f32,
    merged: [2]f32,
    lanes: [3][2]f32,
    outlined: [2]f32,
    prefixed: [2]f32,
    edge: [2]f32,
    reference: [2]f32,
    cut: [2]f32,
    top: [2]f32,
    line: f32,
};

pub fn run(rig: *const Rig) !void {
    var engine = try host.text.Engine.init(rig.a, rig.io, .{ .atlas = .{}, .assets = host.text.bundled_assets, .fallback = .none });
    defer engine.deinit();
    const style: Style = .{
        .pop = try engine.addStyle(.{ .name = "pop", .fonts = host.text.bundled_fonts, .size = 24, .mode = .sdf }),
        .small = try engine.addStyle(.{ .name = "small", .fonts = host.text.bundled_fonts, .size = 14, .mode = .sdf }),
    };
    // What a game does at setup: reserve the layouts the numbers use, and warm their characters.
    try engine.reserveText(.{ .classes = &.{WorldText.layout_class}, .atlas_entries = 256 });
    _ = try engine.prewarmSet(.{ .glyphs = "0123456789+-BOSCLIPED" });
    for (sizes) |size| try one(rig, &engine, style, size);
}

fn one(rig: *const Rig, engine: *host.text.Engine, style: Style, size: [2]u32) !void {
    const a = rig.a;
    const api = engine.apiEngine();
    const pixels_f: [2]f32 = .{ @floatFromInt(size[0]), @floatFromInt(size[1]) };
    const screen = host.View2d.fit(pixels_f, canvas, .{});
    var cam: host.Camera2d = .init(canvas, 7);
    cam.bounds = .{ .x = 0, .y = 0, .w = world_size[0], .h = world_size[1] };
    _ = cam.view(screen);
    cam.lookAt(.{ origin[0] + canvas[0] / 2, origin[1] + canvas[1] / 2 });
    const v = cam.view(screen);

    var t: WorldText = try .init(a, .{ .pops = 32, .labels = 16, .glyphs = 512 });
    defer t.deinit();
    var spots: Spots = undefined;
    {
        const line = try api.layout(&.{ .style = style.pop, .text = "0", .max_width = null, .wrap = .none, .use_reserved_layout = true });
        spots.line = line.metrics.h;
        api.release(line.id);
    }
    // One enemy per number, drawn under it.
    var enemies: [16][2]f32 = undefined;
    var enemy_count: usize = 0;

    // Two quick hits on one enemy: the second, inside the merge time, joins the first. The step comes first, so it ages nothing else.
    const plain: Look = .{ .style = style.pop, .color = white };
    spots.merged = at(120, 330);
    t.pop(.{ .at = spots.merged, .value = 30, .target = 2, .look = plain });
    t.step(0.2);
    t.pop(.{ .at = spots.merged, .value = 25, .target = 2, .look = plain });
    t.step(0.08);
    enemies[enemy_count] = .{ spots.merged[0], spots.merged[1] + 30 };
    enemy_count += 1;

    // Four ages of one look.
    const aged: Look = .{ .style = style.pop, .color = gold, .outline = .{ .width = 2, .color = ink } };
    const ages = [4]f32{ 0, 0.1, 0.3, 0.5 };
    for (ages, 0..) |age, i| {
        spots.ages[i] = at(70 + 100 * @as(f32, @floatFromInt(i)), 150);
        t.pop(.{ .at = spots.ages[i], .value = 120, .age = age, .look = aged });
        enemies[enemy_count] = .{ spots.ages[i][0], spots.ages[i][1] + 30 };
        enemy_count += 1;
    }

    // Three slow hits on another: three lanes.
    const lane_look: Look = .{ .style = style.pop, .color = white, .merge = 0.1 };
    const lane_at = at(300, 330);
    for (lane_ages, 0..) |age, i| {
        t.pop(.{ .at = lane_at, .value = 12 + 6 * @as(i64, @intCast(i)), .target = 3, .age = age, .look = lane_look });
        spots.lanes[i] = lane_at;
    }
    enemies[enemy_count] = .{ lane_at[0], lane_at[1] + 30 };
    enemy_count += 1;

    // An outline over a bright panel, and a shadow and a prefix over a dark one.
    spots.outlined = at(110, 480);
    spots.prefixed = at(380, 480);
    t.pop(.{ .at = spots.outlined, .value = 120, .age = 0.2, .look = .{ .style = style.pop, .color = white, .outline = .{ .width = 2, .color = ink } } });
    t.pop(.{ .at = at(280, 480), .value = 999, .age = 0.2, .look = .{ .style = style.pop, .color = gold, .shadow = .{ .offset = .{ 2, 2 }, .color = .{ .r = 0, .g = 0, .b = 0, .a = 200 } } } });
    t.pop(.{ .at = spots.prefixed, .value = 35, .age = 0.2, .look = .{ .style = style.pop, .color = green, .prefix = "+", .outline = .{ .width = 1.5, .color = ink } } });

    // Steady labels: hit points over two enemies, a word, and the edges.
    const small: Look = .{ .style = style.small, .color = white, .outline = .{ .width = 1.5, .color = ink } };
    t.label(.{ .at = at(90, 610), .value = 100, .look = small });
    t.label(.{ .at = at(240, 610), .value = 2500, .look = .{ .style = style.small, .color = gold, .outline = .{ .width = 1.5, .color = ink } } });
    t.label(.{ .at = at(390, 610), .text = "BOSS", .look = .{ .style = style.pop, .color = .{ .r = 255, .g = 90, .b = 90, .a = 255 }, .outline = .{ .width = 2, .color = ink } } });
    for ([_][2]f32{ at(90, 640), at(240, 640), at(390, 640) }) |p| {
        enemies[enemy_count] = p;
        enemy_count += 1;
    }
    spots.reference = at(240, 720);
    spots.edge = at(2, 760);
    spots.cut = at(2, 700);
    spots.top = at(240, 4);
    const edge_look: Look = .{ .style = style.pop, .color = white, .inside = true };
    t.label(.{ .at = spots.reference, .value = 777, .look = edge_look });
    t.label(.{ .at = spots.edge, .value = 777, .look = edge_look });
    t.label(.{ .at = spots.cut, .value = 777, .look = plain });
    t.label(.{ .at = spots.top, .text = "CLIP", .look = plain });

    var world: std.ArrayList(gpu.World) = .empty;
    defer world.deinit(a);
    const columns: i32 = @intFromFloat(world_size[0] / tile);
    const rows: i32 = @intFromFloat(world_size[1] / tile);
    var ty: i32 = 0;
    while (ty < rows) : (ty += 1) {
        var tx: i32 = 0;
        while (tx < columns) : (tx += 1) {
            const dst = v.rect(.{ .x = @as(f32, @floatFromInt(tx)) * tile, .y = @as(f32, @floatFromInt(ty)) * tile, .w = tile, .h = tile });
            try world.append(a, .{ .solid = .{ .dst = dst, .tint = tileColour(tx, ty) } });
        }
    }
    try world.append(a, .{ .solid = .{ .dst = v.rect(.{ .x = origin[0], .y = origin[1] + 430, .w = 240, .h = 100 }), .tint = bright_panel } });
    try world.append(a, .{ .solid = .{ .dst = v.rect(.{ .x = origin[0] + 240, .y = origin[1] + 430, .w = 240, .h = 100 }), .tint = dark_panel } });
    for (enemies[0..enemy_count]) |p| {
        try world.append(a, .{ .solid = .{ .dst = v.rect(.{ .x = p[0] - 14, .y = p[1] - 14, .w = 28, .h = 28 }), .tint = enemy_colour } });
    }
    for (screen.bars().slice()) |r| try world.append(a, .{ .solid = .{ .dst = r, .tint = bar_colour } });

    const text_layer = try t.layer(api, v);
    const pixels = try a.alloc(u8, size[0] * size[1] * 4);
    defer a.free(pixels);
    var target = try gpu.Offscreen.init(rig.device, size[0], size[1]);
    defer target.deinit();
    const layers = [_]gpu.Layer{ .{ .world = world.items }, text_layer };
    _ = try rig.drawer.render(target, .{ .clear = bar_colour, .layers = &layers, .text = gpu.Text.capture(api) });
    try target.readRgba(pixels);
    var path_buffer: [96]u8 = undefined;
    const label = try std.fmt.bufPrint(&path_buffer, "text-{d}x{d}", .{ size[0], size[1] });
    if (!rig.check_only) {
        try std.Io.Dir.cwd().createDirPath(rig.io, rig.out_dir);
        const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}.png", .{ rig.out_dir, label }, 0);
        defer a.free(path);
        try target.writePng(a, path);
        std.debug.print("world2d-demo: {s}\n", .{path});
    }
    if (rig.check_only) try verify(label, size[0], screen, v, spots, ages, pixels);
}

fn tileColour(tx: i32, ty: i32) Color {
    return if (@mod(tx + ty, 2) == 0) .{ .r = 88, .g = 140, .b = 86, .a = 255 } else .{ .r = 70, .g = 118, .b = 72, .a = 255 };
}

/// A pixel box, window pixels, edges included at the low side.
const Box = struct { x0: f32, y0: f32, x1: f32, y1: f32 };

fn around(p: [2]f32, half_x: f32, half_y: f32) Box {
    return .{ .x0 = p[0] - half_x, .y0 = p[1] - half_y, .x1 = p[0] + half_x, .y1 = p[1] + half_y };
}

fn count(pixels: []const u8, width: u32, b: Box, want: Color) usize {
    var n: usize = 0;
    var y: usize = @intFromFloat(@max(b.y0, 0));
    while (y < @as(usize, @intFromFloat(b.y1))) : (y += 1) {
        var x: usize = @intFromFloat(@max(b.x0, 0));
        while (x < @as(usize, @intFromFloat(b.x1))) : (x += 1) {
            if (Rig.near(Rig.pixelAt(pixels, width, x, y), want)) n += 1;
        }
    }
    return n;
}

/// Pixels of a warm yellow that the green ground never has: a fading gold over the ground.
fn faded(pixels: []const u8, width: u32, b: Box) usize {
    var n: usize = 0;
    var y: usize = @intFromFloat(@max(b.y0, 0));
    while (y < @as(usize, @intFromFloat(b.y1))) : (y += 1) {
        var x: usize = @intFromFloat(@max(b.x0, 0));
        while (x < @as(usize, @intFromFloat(b.x1))) : (x += 1) {
            const px = Rig.pixelAt(pixels, width, x, y);
            if (px[0] >= 140 and px[2] <= 80) n += 1;
        }
    }
    return n;
}

fn verify(label: []const u8, width: u32, screen: host.View2d, v: host.View2d, s: Spots, ages: [4]f32, pixels: []const u8) !void {
    const fail = struct {
        fn at(l: []const u8, what: []const u8) error{CheckFailed} {
            std.debug.print("world2d-demo: {s}: {s}\n", .{ l, what });
            return error.CheckFailed;
        }
    }.at;
    const look: Look = .{ .style = 0 };
    const lift = struct {
        fn of(l: Look, age: f32, scale: f32) f32 {
            return l.rise * age / l.life * scale;
        }
    }.of;

    // Each age has its gold, except the last, which has faded.
    for (s.ages, ages, 0..) |p, age, i| {
        const centre = v.toScreen(p);
        const box = around(.{ centre[0], centre[1] - lift(look, age, v.scale) }, 24, 12);
        const solid = count(pixels, width, box, gold);
        if (i < 3 and solid < 20) return fail(label, "a pop is missing");
        if (i == 3 and (solid != 0 or faded(pixels, width, box) < 20)) return fail(label, "the oldest pop has not faded");
        if (i < 3 and count(pixels, width, around(.{ centre[0], centre[1] - lift(look, age, v.scale) }, 40, 24), ink) < 20) return fail(label, "a pop has no outline");
    }

    // Two quick hits are one number: there is text at its place and none in the lane above.
    const merged = v.toScreen(s.merged);
    const merged_box = around(.{ merged[0], merged[1] - lift(look, 0.08, v.scale) }, 22, 12);
    if (count(pixels, width, merged_box, white) < 20) return fail(label, "the merged number is missing");
    const lane_gap = s.line * v.scale;
    if (count(pixels, width, around(.{ merged[0], merged[1] - lift(look, 0.08, v.scale) - lane_gap }, 30, 8), white) != 0) return fail(label, "the merged hits made two numbers");

    // Three lanes, each one line above the one below.
    for (s.lanes, lane_ages, 0..) |p, age, i| {
        const centre = v.toScreen(p);
        const y = centre[1] - lift(look, age, v.scale) - @as(f32, @floatFromInt(i)) * lane_gap;
        if (count(pixels, width, around(.{ centre[0], y }, 22, 8), white) < 12) return fail(label, "a lane is empty");
    }

    // The outline shows over the bright panel, and the prefixed pop is green.
    const outlined = v.toScreen(s.outlined);
    const outlined_box = around(.{ outlined[0], outlined[1] - lift(look, 0.2, v.scale) }, 40, 24);
    if (count(pixels, width, outlined_box, white) < 20 or count(pixels, width, outlined_box, ink) < 40) return fail(label, "no outline on the bright panel");
    const prefixed = v.toScreen(s.prefixed);
    if (count(pixels, width, around(.{ prefixed[0], prefixed[1] - lift(look, 0.2, v.scale) }, 48, 24), green) < 30) return fail(label, "the prefixed pop is missing");

    // `inside` keeps a label at the edge whole, and without it the area cuts the label.
    const half = 48 * v.scale / 1.5;
    const whole = count(pixels, width, around(v.toScreen(s.reference), half, 24), white);
    const edge_y = v.toScreen(s.edge)[1];
    const kept = count(pixels, width, .{ .x0 = screen.area.x, .y0 = edge_y - 24, .x1 = screen.area.x + 2 * half, .y1 = edge_y + 24 }, white);
    const cut_y = v.toScreen(s.cut)[1];
    const clipped = count(pixels, width, .{ .x0 = screen.area.x, .y0 = cut_y - 24, .x1 = screen.area.x + 2 * half, .y1 = cut_y + 24 }, white);
    if (whole < 40 or kept * 100 < whole * 80 or kept * 100 > whole * 120) return fail(label, "a label at the edge was not kept whole");
    if (clipped * 100 > whole * 75 or clipped == 0) return fail(label, "a label past the edge was not cut");
    // The glyph itself: the column at the area's left edge is clear for the kept label and has ink for the cut one.
    const edge_column: Box = .{ .x0 = screen.area.x, .y0 = edge_y - 24, .x1 = screen.area.x + 1, .y1 = edge_y + 24 };
    const cut_column: Box = .{ .x0 = screen.area.x, .y0 = cut_y - 24, .x1 = screen.area.x + 1, .y1 = cut_y + 24 };
    if (count(pixels, width, edge_column, white) != 0) return fail(label, "the label at the edge touches it");
    if (count(pixels, width, cut_column, white) == 0) return fail(label, "the cut label does not reach the edge");

    // The label at the top is cut by the area: it shows inside and leaves the bar clean.
    const top = v.toScreen(s.top);
    if (count(pixels, width, around(top, 40, 20), white) < 20) return fail(label, "the top label is missing");
    const bar_y = screen.area.y - 6;
    if (count(pixels, width, .{ .x0 = top[0] - 60, .y0 = bar_y - 4, .x1 = top[0] + 60, .y1 = bar_y + 4 }, bar_colour) != 120 * 8) return fail(label, "text spilled into the bar");
}
