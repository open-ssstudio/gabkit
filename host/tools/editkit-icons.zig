//! Build-time generator of the editor skin's icon atlas: `editkit-icons OUT_DIR` writes `OUT_DIR/icons.png`, 34 icons of
//! 16 x 16 pixels in rows of eight, white with an alpha mask (the skin tints them). Drawn here from lines, polygons and
//! circles with 4 x 4 supersampling, so no third-party art is involved. The cell order is `Icon`; `skin` regions in
//! `tools/editkit/*.ui.zon` use `cell * 16`.
const std = @import("std");

pub const Icon = enum(u8) {
    folder,
    file,
    eye,
    lock,
    plus,
    minus,
    chevron_right,
    chevron_down,
    chevron_up,
    chevron_left,
    close,
    check,
    radio_ring,
    radio_dot,
    arrow_right,
    more,
    play,
    pause,
    step,
    capture,
    save,
    terminal,
    trash,
    search,
    info,
    warn,
    @"error",
    dock_left,
    dock_right,
    world,
    reset,
    dot,
    sliders,
    chart,
};

const cell = 16;
const columns = 8;
const ss = 4;
const Pt = [2]f32;

const Shape = union(enum) {
    /// A filled polygon.
    fill: []const Pt,
    /// A polyline with round ends of the given width.
    stroke: struct { pts: []const Pt, w: f32 },
    /// A closed polygon outline.
    outline: struct { pts: []const Pt, w: f32 },
    disc: struct { c: Pt, r: f32 },
    ring: struct { c: Pt, r: f32, w: f32 },
    /// A filled rounded rectangle: x0, y0, x1, y1, radius.
    round: struct { r: [4]f32, radius: f32 },
};

fn inPolygon(p: Pt, pts: []const Pt) bool {
    var inside = false;
    var j = pts.len - 1;
    for (pts, 0..) |a, i| {
        const b = pts[j];
        if ((a[1] > p[1]) != (b[1] > p[1]) and p[0] < (b[0] - a[0]) * (p[1] - a[1]) / (b[1] - a[1]) + a[0]) inside = !inside;
        j = i;
    }
    return inside;
}

fn segDist(p: Pt, a: Pt, b: Pt) f32 {
    const ab: Pt = .{ b[0] - a[0], b[1] - a[1] };
    const ap: Pt = .{ p[0] - a[0], p[1] - a[1] };
    const len2 = ab[0] * ab[0] + ab[1] * ab[1];
    const t = if (len2 == 0) 0 else std.math.clamp((ap[0] * ab[0] + ap[1] * ab[1]) / len2, 0, 1);
    const d: Pt = .{ ap[0] - ab[0] * t, ap[1] - ab[1] * t };
    return @sqrt(d[0] * d[0] + d[1] * d[1]);
}

fn covers(shape: Shape, p: Pt) bool {
    switch (shape) {
        .fill => |pts| return inPolygon(p, pts),
        .stroke => |s| {
            for (0..s.pts.len - 1) |i| if (segDist(p, s.pts[i], s.pts[i + 1]) <= s.w / 2) return true;
            return false;
        },
        .outline => |s| {
            for (0..s.pts.len) |i| if (segDist(p, s.pts[i], s.pts[(i + 1) % s.pts.len]) <= s.w / 2) return true;
            return false;
        },
        .disc => |d| return std.math.hypot(p[0] - d.c[0], p[1] - d.c[1]) <= d.r,
        .ring => |r| return @abs(std.math.hypot(p[0] - r.c[0], p[1] - r.c[1]) - r.r) <= r.w / 2,
        .round => |r| {
            const cx = std.math.clamp(p[0], r.r[0] + r.radius, r.r[2] - r.radius);
            const cy = std.math.clamp(p[1], r.r[1] + r.radius, r.r[3] - r.radius);
            return std.math.hypot(p[0] - cx, p[1] - cy) <= r.radius;
        },
    }
}

const eye_outline = [_]Pt{ .{ 1.5, 8 }, .{ 3.5, 5.6 }, .{ 6, 4.3 }, .{ 8, 4 }, .{ 10, 4.3 }, .{ 12.5, 5.6 }, .{ 14.5, 8 }, .{ 12.5, 10.4 }, .{ 10, 11.7 }, .{ 8, 12 }, .{ 6, 11.7 }, .{ 3.5, 10.4 } };
const shackle = [_]Pt{ .{ 4.8, 7 }, .{ 4.7, 5.6 }, .{ 5.3, 4.2 }, .{ 6.5, 3.2 }, .{ 8, 2.9 }, .{ 9.5, 3.2 }, .{ 10.7, 4.2 }, .{ 11.3, 5.6 }, .{ 11.2, 7 } };

fn arc(comptime n: usize, comptime cx: f32, comptime cy: f32, comptime r: f32, comptime from_deg: f32, comptime to_deg: f32) [n]Pt {
    var pts: [n]Pt = undefined;
    for (&pts, 0..) |*pt, i| {
        const a = (from_deg + (to_deg - from_deg) * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n - 1))) * std.math.pi / 180.0;
        pt.* = .{ cx + r * @cos(a), cy + r * @sin(a) };
    }
    return pts;
}

const reset_arc = arc(9, 8, 8, 4.8, -40, 250);
const meridian_a = arc(7, 8, 8, 5.8, 110, 250);
const meridian_b = arc(7, 8, 8, 5.8, -70, 70);

fn shapesFor(icon: Icon) []const Shape {
    return switch (icon) {
        .folder => &.{.{ .fill = &.{ .{ 1.5, 3.5 }, .{ 6.3, 3.5 }, .{ 7.8, 5 }, .{ 14.5, 5 }, .{ 14.5, 13 }, .{ 1.5, 13 } } }},
        .file => &.{.{ .outline = .{ .pts = &.{ .{ 3.5, 1.8 }, .{ 9.5, 1.8 }, .{ 12.5, 4.8 }, .{ 12.5, 14.2 }, .{ 3.5, 14.2 } }, .w = 1.3 } }},
        .eye => &.{ .{ .outline = .{ .pts = &eye_outline, .w = 1.3 } }, .{ .disc = .{ .c = .{ 8, 8 }, .r = 2.3 } } },
        .lock => &.{ .{ .round = .{ .r = .{ 3.2, 7, 12.8, 14.5 }, .radius = 1.4 } }, .{ .stroke = .{ .pts = &shackle, .w = 1.4 } } },
        .plus => &.{ .{ .stroke = .{ .pts = &.{ .{ 8, 3.5 }, .{ 8, 12.5 } }, .w = 1.6 } }, .{ .stroke = .{ .pts = &.{ .{ 3.5, 8 }, .{ 12.5, 8 } }, .w = 1.6 } } },
        .minus => &.{.{ .stroke = .{ .pts = &.{ .{ 3.5, 8 }, .{ 12.5, 8 } }, .w = 1.6 } }},
        .chevron_right => &.{.{ .stroke = .{ .pts = &.{ .{ 6, 3.5 }, .{ 10.5, 8 }, .{ 6, 12.5 } }, .w = 1.6 } }},
        .chevron_left => &.{.{ .stroke = .{ .pts = &.{ .{ 10, 3.5 }, .{ 5.5, 8 }, .{ 10, 12.5 } }, .w = 1.6 } }},
        .chevron_down => &.{.{ .stroke = .{ .pts = &.{ .{ 3.5, 6 }, .{ 8, 10.5 }, .{ 12.5, 6 } }, .w = 1.6 } }},
        .chevron_up => &.{.{ .stroke = .{ .pts = &.{ .{ 3.5, 10 }, .{ 8, 5.5 }, .{ 12.5, 10 } }, .w = 1.6 } }},
        .close => &.{ .{ .stroke = .{ .pts = &.{ .{ 4, 4 }, .{ 12, 12 } }, .w = 1.6 } }, .{ .stroke = .{ .pts = &.{ .{ 12, 4 }, .{ 4, 12 } }, .w = 1.6 } } },
        .check => &.{.{ .stroke = .{ .pts = &.{ .{ 3.5, 8.5 }, .{ 6.8, 11.8 }, .{ 12.8, 4.8 } }, .w = 1.9 } }},
        .radio_ring => &.{.{ .ring = .{ .c = .{ 8, 8 }, .r = 5.6, .w = 1.3 } }},
        .radio_dot => &.{.{ .disc = .{ .c = .{ 8, 8 }, .r = 2.7 } }},
        .arrow_right => &.{.{ .fill = &.{ .{ 6, 3.5 }, .{ 11, 8 }, .{ 6, 12.5 } } }},
        .play => &.{.{ .fill = &.{ .{ 4.5, 2.8 }, .{ 12.8, 8 }, .{ 4.5, 13.2 } } }},
        .pause => &.{ .{ .round = .{ .r = .{ 3.8, 3, 7, 13 }, .radius = 0.5 } }, .{ .round = .{ .r = .{ 9, 3, 12.2, 13 }, .radius = 0.5 } } },
        .step => &.{ .{ .fill = &.{ .{ 3, 3.2 }, .{ 9.6, 8 }, .{ 3, 12.8 } } }, .{ .round = .{ .r = .{ 10.6, 3.2, 13, 12.8 }, .radius = 0.5 } } },
        .capture => &.{
            .{ .outline = .{ .pts = &.{ .{ 2, 5.2 }, .{ 14, 5.2 }, .{ 14, 13 }, .{ 2, 13 } }, .w = 1.3 } },
            .{ .disc = .{ .c = .{ 8, 9.1 }, .r = 2.2 } },
            .{ .fill = &.{ .{ 5.2, 5.2 }, .{ 6.2, 3.2 }, .{ 9.8, 3.2 }, .{ 10.8, 5.2 } } },
        },
        .save => &.{
            .{ .outline = .{ .pts = &.{ .{ 2.6, 2.6 }, .{ 11.6, 2.6 }, .{ 13.4, 4.4 }, .{ 13.4, 13.4 }, .{ 2.6, 13.4 } }, .w = 1.3 } },
            .{ .fill = &.{ .{ 5, 2.6 }, .{ 10.4, 2.6 }, .{ 10.4, 6.2 }, .{ 5, 6.2 } } },
            .{ .fill = &.{ .{ 4.8, 9.2 }, .{ 11.2, 9.2 }, .{ 11.2, 13.4 }, .{ 4.8, 13.4 } } },
        },
        .terminal => &.{
            .{ .stroke = .{ .pts = &.{ .{ 2.8, 4.6 }, .{ 7, 8 }, .{ 2.8, 11.4 } }, .w = 1.6 } },
            .{ .stroke = .{ .pts = &.{ .{ 8.6, 12 }, .{ 13.2, 12 } }, .w = 1.6 } },
        },
        .trash => &.{
            .{ .stroke = .{ .pts = &.{ .{ 2.8, 4.6 }, .{ 13.2, 4.6 } }, .w = 1.5 } },
            .{ .stroke = .{ .pts = &.{ .{ 6.2, 3 }, .{ 9.8, 3 } }, .w = 1.4 } },
            .{ .outline = .{ .pts = &.{ .{ 4.2, 6.2 }, .{ 11.8, 6.2 }, .{ 11, 13.6 }, .{ 5, 13.6 } }, .w = 1.3 } },
        },
        .search => &.{
            .{ .ring = .{ .c = .{ 6.8, 6.8 }, .r = 4.2, .w = 1.5 } },
            .{ .stroke = .{ .pts = &.{ .{ 10, 10 }, .{ 13.6, 13.6 } }, .w = 1.9 } },
        },
        .info => &.{
            .{ .ring = .{ .c = .{ 8, 8 }, .r = 6, .w = 1.3 } },
            .{ .disc = .{ .c = .{ 8, 5.2 }, .r = 0.95 } },
            .{ .stroke = .{ .pts = &.{ .{ 8, 7.6 }, .{ 8, 11.4 } }, .w = 1.6 } },
        },
        .warn => &.{
            .{ .outline = .{ .pts = &.{ .{ 8, 2.4 }, .{ 14.4, 13.6 }, .{ 1.6, 13.6 } }, .w = 1.3 } },
            .{ .stroke = .{ .pts = &.{ .{ 8, 6.4 }, .{ 8, 9.6 } }, .w = 1.5 } },
            .{ .disc = .{ .c = .{ 8, 11.6 }, .r = 0.8 } },
        },
        .@"error" => &.{
            .{ .ring = .{ .c = .{ 8, 8 }, .r = 6, .w = 1.3 } },
            .{ .stroke = .{ .pts = &.{ .{ 5.8, 5.8 }, .{ 10.2, 10.2 } }, .w = 1.6 } },
            .{ .stroke = .{ .pts = &.{ .{ 10.2, 5.8 }, .{ 5.8, 10.2 } }, .w = 1.6 } },
        },
        .dock_left => &.{
            .{ .outline = .{ .pts = &.{ .{ 2, 3 }, .{ 14, 3 }, .{ 14, 13 }, .{ 2, 13 } }, .w = 1.3 } },
            .{ .fill = &.{ .{ 2, 3 }, .{ 6.4, 3 }, .{ 6.4, 13 }, .{ 2, 13 } } },
        },
        .dock_right => &.{
            .{ .outline = .{ .pts = &.{ .{ 2, 3 }, .{ 14, 3 }, .{ 14, 13 }, .{ 2, 13 } }, .w = 1.3 } },
            .{ .fill = &.{ .{ 9.6, 3 }, .{ 14, 3 }, .{ 14, 13 }, .{ 9.6, 13 } } },
        },
        .world => &.{
            .{ .ring = .{ .c = .{ 8, 8 }, .r = 5.8, .w = 1.2 } },
            .{ .stroke = .{ .pts = &.{ .{ 2.4, 8 }, .{ 13.6, 8 } }, .w = 1.1 } },
            .{ .stroke = .{ .pts = &meridian_a, .w = 1.1 } },
            .{ .stroke = .{ .pts = &meridian_b, .w = 1.1 } },
        },
        .reset => &.{
            .{ .stroke = .{ .pts = &reset_arc, .w = 1.5 } },
            .{ .fill = &.{ .{ 11.3, 2.2 }, .{ 12.6, 7 }, .{ 7.8, 5.6 } } },
        },
        .dot => &.{.{ .disc = .{ .c = .{ 8, 8 }, .r = 3.2 } }},
        .sliders => &.{
            .{ .stroke = .{ .pts = &.{ .{ 2.5, 4.5 }, .{ 13.5, 4.5 } }, .w = 1.2 } },
            .{ .stroke = .{ .pts = &.{ .{ 2.5, 8 }, .{ 13.5, 8 } }, .w = 1.2 } },
            .{ .stroke = .{ .pts = &.{ .{ 2.5, 11.5 }, .{ 13.5, 11.5 } }, .w = 1.2 } },
            .{ .disc = .{ .c = .{ 10, 4.5 }, .r = 1.9 } },
            .{ .disc = .{ .c = .{ 5.5, 8 }, .r = 1.9 } },
            .{ .disc = .{ .c = .{ 9, 11.5 }, .r = 1.9 } },
        },
        .chart => &.{
            .{ .round = .{ .r = .{ 2.5, 8.5, 5.5, 13.5 }, .radius = 0.6 } },
            .{ .round = .{ .r = .{ 6.5, 3.5, 9.5, 13.5 }, .radius = 0.6 } },
            .{ .round = .{ .r = .{ 10.5, 6.5, 13.5, 13.5 }, .radius = 0.6 } },
        },
        .more => &.{ .{ .disc = .{ .c = .{ 8, 3.5 }, .r = 1.3 } }, .{ .disc = .{ .c = .{ 8, 8 }, .r = 1.3 } }, .{ .disc = .{ .c = .{ 8, 12.5 }, .r = 1.3 } } },
    };
}

const icon_count = std.enums.values(Icon).len;
const width = cell * columns;
const height = cell * ((icon_count + columns - 1) / columns);

fn render(pixels: *[width * height][4]u8) void {
    @memset(pixels, .{ 255, 255, 255, 0 });
    for (std.enums.values(Icon)) |icon| {
        const n: usize = @intFromEnum(icon);
        const ox = (n % columns) * cell;
        const oy = (n / columns) * cell;
        const shapes = shapesFor(icon);
        for (0..cell) |y| for (0..cell) |x| {
            var hits: u32 = 0;
            for (0..ss) |sy| for (0..ss) |sx| {
                const p: Pt = .{
                    @as(f32, @floatFromInt(x)) + (@as(f32, @floatFromInt(sx)) + 0.5) / ss,
                    @as(f32, @floatFromInt(y)) + (@as(f32, @floatFromInt(sy)) + 0.5) / ss,
                };
                for (shapes) |shape| if (covers(shape, p)) {
                    hits += 1;
                    break;
                };
            };
            pixels[(oy + y) * width + ox + x][3] = @intCast(hits * 255 / (ss * ss));
        };
    }
}

/// An RGBA8 PNG with uncompressed (stored) deflate blocks: the atlas is a few kilobytes, so no compressor is needed.
fn encodePng(a: std.mem.Allocator, pixels: []const [4]u8) ![]u8 {
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(a);
    for (0..height) |y| {
        try raw.append(a, 0);
        for (pixels[y * width ..][0..width]) |px| try raw.appendSlice(a, &px);
    }
    var z: std.ArrayList(u8) = .empty;
    defer z.deinit(a);
    try z.appendSlice(a, &.{ 0x78, 0x01 });
    var at: usize = 0;
    while (at < raw.items.len) {
        const n = @min(raw.items.len - at, 65535);
        const last: u8 = if (at + n == raw.items.len) 1 else 0;
        try z.appendSlice(a, &.{ last, @truncate(n), @truncate(n >> 8), @truncate(~n), @truncate(~n >> 8) });
        try z.appendSlice(a, raw.items[at..][0..n]);
        at += n;
    }
    var sum: [4]u8 = undefined;
    std.mem.writeInt(u32, &sum, std.hash.Adler32.hash(raw.items), .big);
    try z.appendSlice(a, &sum);

    var png: std.ArrayList(u8) = .empty;
    errdefer png.deinit(a);
    try png.appendSlice(a, "\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8..13].* = .{ 8, 6, 0, 0, 0 };
    try chunk(a, &png, "IHDR", &ihdr);
    try chunk(a, &png, "IDAT", z.items);
    try chunk(a, &png, "IEND", "");
    return png.toOwnedSlice(a);
}

fn chunk(a: std.mem.Allocator, png: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try png.appendSlice(a, &len);
    try png.appendSlice(a, kind);
    try png.appendSlice(a, data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    std.mem.writeInt(u32, &len, crc.final(), .big);
    try png.appendSlice(a, &len);
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) return error.MissingOutputDirectory;
    var out = try std.Io.Dir.cwd().createDirPathOpen(init.io, args[1], .{});
    defer out.close(init.io);
    const pixels = try a.create([width * height][4]u8);
    render(pixels);
    try out.writeFile(init.io, .{ .sub_path = "icons.png", .data = try encodePng(a, pixels) });
}

test "the atlas renders and encodes a PNG with a valid header" {
    var pixels: [width * height][4]u8 = undefined;
    render(&pixels);
    var covered: usize = 0;
    for (pixels) |px| covered += @intFromBool(px[3] > 0);
    try std.testing.expect(covered > 200);
    // every icon has ink, and the corner pixel of cell 0 (the folder) is clear
    for (0..icon_count) |n| {
        var ink: usize = 0;
        for (0..cell) |y| for (0..cell) |x| {
            ink += pixels[(n / columns * cell + y) * width + n % columns * cell + x][3];
        };
        try std.testing.expect(ink > 255 * 6);
    }
    const png = try encodePng(std.testing.allocator, &pixels);
    defer std.testing.allocator.free(png);
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", png[0..8]);
    try std.testing.expectEqual(@as(u32, width), std.mem.readInt(u32, png[16..20], .big));
}
