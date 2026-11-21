const std = @import("std");
const anim = @import("gk_anim");
const pack = @import("pack.zig");
const png = @import("png.zig");
const astc = @import("astc.zig");
const input = @import("import.zig");
const bake = @import("bake.zig");
const diagnostics = @import("diagnostics.zig");
const Scale = @import("scale.zig").Scale;
const testing = std.testing;

fn load(comptime name: []const u8) !anim.SpriteSet {
    const Embedded = struct {
        const data = @embedFile(name);
        const aligned: [data.len]u8 align(4) = data.*;
    };
    return anim.SpriteSet.load(&Embedded.aligned);
}

fn durations(set: anim.SpriteSet, clip: anim.Clip, expected: []const u32) !void {
    const frames = set.frames[clip.first_frame..][0..clip.frame_count];
    try testing.expectEqual(expected.len, frames.len);
    for (expected, frames) |ms, frame| try testing.expectEqual(ms, frame.duration_ms);
}

test "PNG wildcard ordering, sidecar settings, deduplicated pixels, typed ids" {
    const ids = @import("example");
    const set = try load("example_blob");
    const walk = set.clips[@backingInt(ids.Clip.walk)];
    const attack = set.clips[@backingInt(ids.Clip.attack)];
    try durations(set, walk, &.{ 80, 80 });
    try durations(set, attack, &.{ 35, 60 });
    var player: anim.Player = .{};
    try ids.play(&player, .attack, .{});
    try testing.expect(@typeInfo(@TypeOf(ids.play)).@"fn".param_types[1] == ids.Clip);
    var buffer: [1]anim.Event = undefined;
    var sink: anim.EventSink = .{ .buffer = &buffer };
    player.step(set, 35, &sink);
    try testing.expectEqual(@backingInt(ids.Event.impact), sink.items()[0].id);
    const first = set.regions[set.frames[walk.first_frame].region];
    const second = set.regions[set.frames[walk.first_frame + 1].region];
    try testing.expectEqual(@as(u16, 1), first.trim_x);
    try testing.expectEqual(@as(u16, 4), second.trim_x);
    try testing.expectEqual(@as(f32, 2.5), first.pivot_x);
    try testing.expectEqual(@as(f32, 1.25), second.pivot_x);
    try testing.expectEqual(first.page, second.page);
    try testing.expectEqual(first.x, second.x);
    try testing.expectEqual(first.y, second.y);
    try testing.expectEqual(@backingInt(anim.Alpha.premultiplied), set.pages[0].alpha);
    const image = try png.decode(testing.allocator, @embedFile("example_page"));
    defer testing.allocator.free(image.pixels);
    try testing.expectEqual(set.pages[0].width, image.width);
    try testing.expectEqual(set.pages[0].height, image.height);
    try testing.expectEqual(png.Pixel{ 120, 0, 0, 128 }, image.pixels[@as(usize, first.y) * image.width + first.x]);
}

test "Caelus crops the frame and converts its authored untrimmed bottom-left pivot" {
    const ids = @import("caelus");
    const set = try load("caelus_blob");
    _ = ids.Event;
    const clip = set.clips[@backingInt(ids.Clip.swipe_left)];
    try durations(set, clip, &.{100});
    try testing.expectEqual(@backingInt(anim.Alpha.straight), set.pages[0].alpha);
    const r = set.regions[set.frames[clip.first_frame].region];
    try testing.expectEqual(@as(u16, 3), r.w);
    try testing.expectEqual(@as(u16, 2), r.h);
    try testing.expectEqual(@as(u16, 2), r.trim_x);
    try testing.expectEqual(@as(u16, 1), r.trim_y);
    try testing.expectEqual(@as(f32, 6.75), r.pivot_x);
    try testing.expectEqual(@as(f32, 4.5), r.pivot_y);
    const image = try png.decode(testing.allocator, @embedFile("caelus_page"));
    defer testing.allocator.free(image.pixels);
    const top = @as(usize, r.y) * image.width + r.x;
    try testing.expectEqualSlices(png.Pixel, &.{ .{ 0, 255, 0, 255 }, .{ 240, 0, 0, 128 }, .{ 0, 0, 255, 255 } }, image.pixels[top..][0..3]);
    try testing.expectEqualSlices(png.Pixel, &.{ .{ 255, 255, 0, 255 }, .{ 0, 255, 255, 255 }, .{ 255, 0, 255, 255 } }, image.pixels[top + image.width ..][0..3]);
}

test "Aseprite uses JSON member order for tags, slice keys and sidecar events" {
    const ids = @import("aseprite");
    const set = try load("aseprite_blob");
    const run = set.clips[@backingInt(ids.Clip.run)];
    const rewind = set.clips[@backingInt(ids.Clip.rewind)];
    const bounce = set.clips[@backingInt(ids.Clip.bounce)];
    const back_bounce = set.clips[@backingInt(ids.Clip.back_bounce)];
    try durations(set, run, &.{ 40, 55, 75 });
    try durations(set, rewind, &.{ 75, 55, 40 });
    try durations(set, bounce, &.{ 40, 55, 75 });
    try durations(set, back_bounce, &.{ 75, 55, 40 });
    try testing.expectEqual(@backingInt(anim.Loop.once), rewind.loop_mode);
    try testing.expectEqual(@backingInt(anim.Loop.ping_pong), bounce.loop_mode);
    try testing.expectEqual(@backingInt(anim.Loop.ping_pong), back_bounce.loop_mode);
    try testing.expectEqual(@backingInt(ids.Event.wind_down), set.events[0].id);
    try testing.expectEqual(@backingInt(ids.Event.hit_), set.events[1].id);
    try testing.expectEqual(@as(f32, 4), set.regions[0].pivot_x);
    try testing.expectEqual(@as(f32, 4), set.regions[1].pivot_y);
    try testing.expectEqual(@as(f32, 0.5), set.regions[2].pivot_x);
    try testing.expectEqual(@as(f32, 1), set.regions[2].pivot_y);
}

test "multipage MaxRects packing keeps padded rectangles disjoint and extrudes edge texels" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sources: [30]pack.Source = undefined;
    for (&sources, 0..) |*source, i| {
        const w: u16 = @intCast(1 + (i * 17) % 7);
        const h: u16 = @intCast(1 + (i * 13) % 5);
        const pixels = try a.alloc(png.Pixel, @as(usize, w) * h);
        for (pixels, 0..) |*pixel, j| pixel.* = .{ @intCast(i), @intCast(j), 0, 255 };
        source.* = .{
            .name = "fixture",
            .image = .{ .width = w, .height = h, .pixels = pixels },
            .source_w = w,
            .source_h = h,
            .pivot_x = 0,
            .pivot_y = 0,
        };
    }
    const opts: pack.Options = .{ .page_size = 16, .padding = 2 };
    const result = try pack.pack(a, &sources, opts, .{});
    const again = try pack.pack(a, &sources, opts, .{});
    try testing.expect(result.images.len > 1);
    try testing.expectEqualDeep(result, again);
    for (result.regions, sources, 0..) |r, source, i| {
        for (result.regions[0..i]) |other| {
            if (r.page != other.page) continue;
            try testing.expect(r.x + r.w + 4 <= other.x or other.x + other.w + 4 <= r.x or
                r.y + r.h + 4 <= other.y or other.y + other.h + 4 <= r.y);
        }
        const page = result.images[r.page];
        try testing.expect(page.width <= opts.page_size and page.height <= opts.page_size);
        for (0..@as(usize, r.h) + 4) |y| {
            for (0..@as(usize, r.w) + 4) |x| {
                const sx = @min(x -| 2, r.w - 1);
                const sy = @min(y -| 2, r.h - 1);
                try testing.expectEqual(source.image.pixels[sy * r.w + sx], page.pixels[(@as(usize, r.y - 2) + y) * page.width + r.x - 2 + x]);
            }
        }
    }
}

test "frames larger than 65535 pixels pack without u16 index overflow" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w: u16 = 300;
    const h: u16 = 300;
    const pixels = try a.alloc(png.Pixel, @as(usize, w) * h);
    for (pixels, 0..) |*pixel, j| pixel.* = .{ @truncate(j), @truncate(j >> 8), 7, 255 };
    const sources = [_]pack.Source{.{
        .name = "large",
        .image = .{ .width = w, .height = h, .pixels = pixels },
        .source_w = w,
        .source_h = h,
        .pivot_x = 0,
        .pivot_y = 0,
    }};
    const result = try pack.pack(a, &sources, .{ .page_size = 512, .padding = 1 }, .{});
    const r = result.regions[0];
    const page = result.images[r.page];
    try testing.expectEqual(pixels[pixels.len - 1], page.pixels[(@as(usize, r.y) + h - 1) * page.width + r.x + w - 1]);
}

test "bake emits every declared atlas page and references both from the blob" {
    const set = try load("multipage_blob");
    const pngs = .{ @embedFile("multipage_page_0"), @embedFile("multipage_page_1") };
    try testing.expectEqual(pngs.len, set.pages.len);
    inline for (pngs, 0..) |bytes, i| {
        const image = try png.decode(testing.allocator, bytes);
        defer testing.allocator.free(image.pixels);
        try testing.expectEqual(set.pages[i].width, image.width);
        try testing.expectEqual(set.pages[i].height, image.height);
    }
    const walk = set.clips[@backingInt(@import("example").Clip.walk)];
    const attack = set.clips[@backingInt(@import("example").Clip.attack)];
    const hold_tile = set.regions[set.frames[walk.first_frame].region];
    const attack_tile = set.regions[set.frames[attack.first_frame + 1].region];
    try testing.expect(hold_tile.page != attack_tile.page);
}

test "bake rejects oversized frames and identifiers that collide after sanitizing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    diagnostics.expected_test_error = true;
    defer diagnostics.expected_test_error = false;
    const set: input.Result = .{
        .sources = &.{.{
            .name = "wide",
            .image = .{ .width = 2, .height = 1, .pixels = &.{ .{ 255, 0, 0, 255 }, .{ 255, 0, 0, 255 } } },
            .source_w = 2,
            .source_h = 1,
            .pivot_x = 1,
            .pivot_y = 1,
        }},
        .clips = &.{
            .{ .name = "Swipe Left", .frames = &.{0} },
            .{ .name = "swipe-left", .frames = &.{0} },
        },
        .default_ms = 50,
    };
    try testing.expectError(error.OversizedFrame, bake.bake(a, set, .{ .page_size = 3 }));
    try testing.expectError(error.IdentifierCollision, bake.bake(a, set, .{}));
}

test "bake rejects a frame that only overflows the page once rounded to ASTC blocks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    diagnostics.expected_test_error = true;
    defer diagnostics.expected_test_error = false;
    const set: input.Result = .{
        .sources = &.{.{
            .name = "wide",
            .image = .{ .width = 8, .height = 1, .pixels = &@as([8]png.Pixel, @splat(.{ 255, 0, 0, 255 })) },
            .source_w = 8,
            .source_h = 1,
            .pivot_x = 0,
            .pivot_y = 0,
        }},
        .clips = &.{.{ .name = "all", .frames = &.{0} }},
        .default_ms = 50,
    };
    // 8px plus 1px extrusion each side fills a 10px page, but rounds to 12px in 6x6 blocks.
    _ = try bake.bake(a, set, .{ .page_size = 10 });
    try testing.expectError(error.OversizedFrame, bake.bake(a, set, .{ .page_size = 10, .astc = .@"6x6", .astc_threads = 1 }));
}

test "import rejects malformed manifests and malformed, rotated, or overlapping descriptors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var dir = testing.tmpDir(.{});
    defer dir.cleanup();
    diagnostics.expected_test_error = true;
    defer diagnostics.expected_test_error = false;

    const manifest = "sprites.anim.zon";
    try dir.dir.writeFile(io, .{ .sub_path = manifest, .data = ".{ .default_ms = }" });
    try testing.expectError(error.ParseZon, input.load(a, io, dir.dir, .{}));

    try dir.dir.writeFile(io, .{ .sub_path = manifest, .data = @embedFile("fixtures/caelus.anim.zon") });
    try dir.dir.writeFile(io, .{ .sub_path = "sheet.png", .data = @embedFile("caelus_page") });
    const descriptors = .{
        .{ error.MissingField, "{\"frames\":{\"swipe\":{}}}" },
        .{
            error.RotatedFrame,
            \\{"frames":{"swipe":{"frame":{"x":0,"y":0,"w":2,"h":1},"rotated":true}}}
        },
        .{
            error.OverlappingSheetRects,
            \\{"frames":{"first":{"frame":{"x":0,"y":0,"w":2,"h":2}},
            \\"second":{"frame":{"x":1,"y":1,"w":2,"h":2}}}}
        },
    };
    inline for (descriptors) |case| {
        try dir.dir.writeFile(io, .{ .sub_path = "sheet.json", .data = case[1] });
        try testing.expectError(case[0], input.load(a, io, dir.dir, .{ .format = .caelus }));
    }
}

test "all bake outputs are byte-deterministic across independent arenas" {
    var first = std.heap.ArenaAllocator.init(testing.allocator);
    defer first.deinit();
    var second = std.heap.ArenaAllocator.init(testing.allocator);
    defer second.deinit();
    const set: input.Result = .{
        .sources = &.{.{
            .name = "red",
            .image = .{ .width = 2, .height = 1, .pixels = &.{ .{ 255, 0, 0, 127 }, .{ 0, 255, 0, 192 } } },
            .source_w = 2,
            .source_h = 1,
            .pivot_x = 0.5,
            .pivot_y = 1,
        }},
        .clips = &.{.{ .name = "blink", .frames = &.{0} }},
        .default_ms = 50,
        .scale = .{ .num = 1, .den = 2 },
    };
    const lhs = try bake.bake(first.allocator(), set, .{});
    const rhs = try bake.bake(second.allocator(), set, .{});
    try testing.expectEqualDeep(lhs, rhs);
}

test "box filter uses one grid and includes transparent trailing coverage on both axes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const result = try pack.pack(arena.allocator(), &.{.{
        .name = "pattern",
        .image = .{ .width = 3, .height = 3, .pixels = &.{
            .{ 0, 0, 0, 255 },  .{ 90, 0, 0, 255 },  .{ 210, 0, 0, 255 },
            .{ 60, 0, 0, 255 }, .{ 150, 0, 0, 255 }, .{ 255, 0, 0, 255 },
            .{ 0, 0, 0, 255 },  .{ 0, 0, 0, 255 },   .{ 0, 0, 0, 255 },
        } },
        .source_w = 3,
        .source_h = 3,
        .pivot_x = 1,
        .pivot_y = 3,
    }}, .{}, .{ .num = 1, .den = 2 });
    const r = result.regions[0];
    try testing.expectEqual(@as(u16, 2), r.w);
    try testing.expectEqual(@as(u16, 2), r.h);
    try testing.expectEqual(@as(f32, 0.5), r.pivot_x);
    try testing.expectEqual(@as(f32, 1.5), r.pivot_y);
    const page = result.images[r.page];
    const top = @as(usize, r.y) * page.width + r.x;
    try testing.expectEqualSlices(png.Pixel, &.{ .{ 75, 0, 0, 255 }, .{ 116, 0, 0, 128 } }, page.pixels[top..][0..r.w]);
    try testing.expectEqualSlices(png.Pixel, &.{ .{ 0, 0, 0, 128 }, .{ 0, 0, 0, 64 } }, page.pixels[top + page.width ..][0..r.w]);
}

test "downscale filters premultiplied edges and deduplicates after filtering and trimming" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const red: png.Pixel = .{ 255, 0, 0, 255 };
    const clear_blue: png.Pixel = .{ 0, 0, 255, 0 };
    const clear: png.Pixel = @splat(0);
    const sources: [2]pack.Source = .{
        .{
            .name = "full",
            .image = .{ .width = 4, .height = 1, .pixels = &.{ clear, clear, red, clear_blue } },
            .source_w = 4,
            .source_h = 1,
            .pivot_x = 2.5,
            .pivot_y = 1,
        },
        .{
            .name = "crop",
            .image = .{ .width = 1, .height = 1, .pixels = &.{red} },
            .source_w = 4,
            .source_h = 1,
            .trim_x = 1,
            .pivot_x = 2.5,
            .pivot_y = 1,
        },
    };
    for ([_]bool{ true, false }) |premultiply| {
        const result = try pack.pack(arena.allocator(), &sources, .{ .premultiply = premultiply }, .{ .num = 1, .den = 2 });
        const full, const crop = result.regions[0..2].*;
        try testing.expectEqual(@as(u16, 1), full.trim_x);
        try testing.expectEqual(@as(u16, 0), crop.trim_x);
        try testing.expectEqual(@as(u16, 2), full.source_w);
        try testing.expectEqual(@as(u16, 1), full.source_h);
        try testing.expectEqual(@as(f32, 1.25), full.pivot_x);
        try testing.expectEqual(full.page, crop.page);
        try testing.expectEqual(full.x, crop.x);
        try testing.expectEqual(full.y, crop.y);
        const page = result.images[full.page];
        try testing.expectEqual(@as(png.Pixel, .{ if (premultiply) 64 else 255, 0, 0, 64 }), page.pixels[@as(usize, full.y) * page.width + full.x]);
    }
}

test "scale rejects values outside (0, 1] and nonfinite values" {
    for ([_]f64{ 0, -0.5, 1.0001, std.math.inf(f64), std.math.nan(f64) }) |invalid| {
        try testing.expectError(error.InvalidScale, Scale.fromDecimal(invalid));
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const io = testing.io;
    var dir = testing.tmpDir(.{});
    defer dir.cleanup();
    diagnostics.expected_test_error = true;
    defer diagnostics.expected_test_error = false;
    for ([_][]const u8{ ".{ .scale = 0.0 }", ".{ .scale = \"1/0\" }" }) |manifest| {
        try dir.dir.writeFile(io, .{ .sub_path = "sprites.anim.zon", .data = manifest });
        try testing.expectError(error.InvalidScale, input.load(arena.allocator(), io, dir.dir, .{ .scale = .{} }));
    }
}

test "scale resolves exact ratios and nearest positive fractions" {
    try testing.expectEqual(Scale{ .num = 1, .den = 8 }, try Scale.parse("2/16"));
    try testing.expectEqual(Scale{ .num = 10, .den = 81 }, try Scale.parse("0.123456789"));
    try testing.expectEqual(Scale{ .num = 1, .den = 4096 }, try Scale.parse("5e-324"));
    try testing.expectEqual(Scale{ .num = 100000, .den = 262147 }, try Scale.parse("100000/262147"));
    for ([_][]const u8{ "2/1", "0/1", "1/0", "one/eight", "1/4294967296" }) |invalid| {
        try testing.expectError(error.InvalidScale, Scale.parse(invalid));
    }
}

test "scaled Caelus and Aseprite sheets preserve crop geometry and authored pivots" {
    try testing.expectEqual(1, @import("caelus_scaled").scale_num);
    try testing.expectEqual(2, @import("caelus_scaled").scale_den);
    try testing.expectEqual(1, @import("aseprite_scaled").scale_num);
    try testing.expectEqual(2, @import("aseprite_scaled").scale_den);
    try testing.expectEqual(1, @import("caelus").scale_num);
    try testing.expectEqual(1, @import("caelus").scale_den);
    const caelus = try load("caelus_scaled_blob");
    const aseprite = try load("aseprite_scaled_blob");
    for ([_]anim.SpriteSet{ caelus, aseprite }) |set| {
        const r = set.regions[0];
        try testing.expectEqual(@as(u16, 5), r.source_w);
        try testing.expectEqual(@as(u16, 3), r.source_h);
        try testing.expectEqual(@as(u16, 1), r.trim_x);
        try testing.expectEqual(@as(u16, 0), r.trim_y);
        try testing.expectEqual(@as(u16, 2), r.w);
        try testing.expectEqual(@as(u16, 2), r.h);
    }
    try testing.expectEqual(@as(f32, 3.375), caelus.regions[0].pivot_x);
    try testing.expectEqual(@as(f32, 2.25), caelus.regions[0].pivot_y);
    try testing.expectEqual(@as(f32, 2), aseprite.regions[0].pivot_x);
    try testing.expectEqual(@as(f32, 2), aseprite.regions[0].pivot_y);
    const image = try png.decode(testing.allocator, @embedFile("aseprite_scaled_page"));
    defer testing.allocator.free(image.pixels);
    const r = aseprite.regions[0];
    try testing.expectEqual(png.Pixel{ 30, 64, 0, 96 }, image.pixels[@as(usize, r.y) * image.width + r.x]);
}

test "Apple CgBI PNG is rejected before decoding as straight RGBA" {
    const cgbi = "\x89PNG\r\n\x1a\n\x00\x00\x00\x00CgBI\x00\x00\x00\x00";
    try testing.expectError(error.UnsupportedPng, png.decode(testing.allocator, cgbi));
}

/// PSNR over the pixels whose `mask` entry is set.
fn psnr(lhs: []const png.Pixel, rhs: []const png.Pixel, mask: []const bool) f64 {
    var squares: f64 = 0;
    var count: usize = 0;
    for (lhs, rhs, mask) |l, r, covered| {
        if (!covered) continue;
        count += 1;
        for (l, r) |a, b| {
            const d = @as(f64, @floatFromInt(a)) - @as(f64, @floatFromInt(b));
            squares += d * d;
        }
    }
    if (squares == 0) return std.math.inf(f64);
    return 10 * std.math.log10(255.0 * 255.0 / (squares / @as(f64, @floatFromInt(count * 4))));
}

/// Asserts a region's padded footprint is whole blocks inside its page, starts on the block grid, and marks it in `mask`.
fn expectFootprint(r: anim.Region, options: pack.Options, page: anim.Page, mask: ?[]bool) !void {
    const b = options.astc.?.size();
    const x = r.x - options.padding;
    const y = r.y - options.padding;
    const w = pack.footprint(r.w, options);
    const h = pack.footprint(r.h, options);
    try testing.expectEqual(@as(u32, 0), x % b);
    try testing.expectEqual(@as(u32, 0), y % b);
    try testing.expectEqual(@as(u32, 0), w % b);
    try testing.expectEqual(@as(u32, 0), h % b);
    try testing.expect(x + w <= page.width);
    try testing.expect(y + h <= page.height);
    if (mask) |m| for (y..y + h) |row| @memset(m[row * page.width + x ..][0..w], true);
}

fn expectAstcHeader(file: []const u8, block: astc.Block, width: u16, height: u16) !void {
    const b: u8 = @intCast(block.size());
    try testing.expectEqualSlices(u8, &.{ 0x13, 0xAB, 0xA1, 0x5C, b, b, 1 }, file[0..7]);
    try testing.expectEqual(@as(u32, width), std.mem.readInt(u24, file[7..10], .little));
    try testing.expectEqual(@as(u32, height), std.mem.readInt(u24, file[10..13], .little));
    try testing.expectEqual(@as(u32, 1), std.mem.readInt(u24, file[13..16], .little));
    const count = std.math.divCeil(usize, width, b) catch unreachable;
    try testing.expectEqual(16 + count * (std.math.divCeil(usize, height, b) catch unreachable) * 16, file.len);
}

test "ASTC bakes of the example set match the PNG page and blob, and start tiles on the block grid" {
    inline for (.{
        .{ "example_astc4", astc.Block.@"4x4", @import("example_astc4") },
        .{ "example_astc6", astc.Block.@"6x6", @import("example_astc6") },
    }) |case| {
        const block = case[1];
        const b = block.size();
        const ids = case[2];
        try testing.expectEqual(@as(?[2]u8, .{ @intCast(b), @intCast(b) }), ids.astc_block);
        const set = try load(case[0] ++ "_blob");
        const file = @embedFile(case[0] ++ "_astc");
        const image = try png.decode(testing.allocator, @embedFile(case[0] ++ "_png"));
        defer testing.allocator.free(image.pixels);
        try testing.expectEqual(set.pages[0].width, image.width);
        try testing.expectEqual(set.pages[0].height, image.height);
        try testing.expectEqual(@as(u16, 0), image.width % b);
        try testing.expectEqual(@as(u16, 0), image.height % b);
        try expectAstcHeader(file, block, image.width, image.height);
        for (set.regions) |r| try expectFootprint(r, .{ .astc = block }, set.pages[r.page], null);
    }
}

fn syntheticSprites(a: std.mem.Allocator, sources: []pack.Source, clip_frames: []u16) !void {
    for (sources, clip_frames, 0..) |*source, *frame, i| {
        frame.* = @intCast(i);
        const w: u16 = @intCast(14 + i * 3);
        const h: u16 = @intCast(18 + i * 2);
        const pixels = try a.alloc(png.Pixel, @as(usize, w) * h);
        for (pixels, 0..) |*pixel, j| {
            const x: f32 = @floatFromInt(j % w);
            const y: f32 = @floatFromInt(j / w);
            const nx = (x + 0.5) / @as(f32, @floatFromInt(w)) * 2 - 1;
            const ny = (y + 0.5) / @as(f32, @floatFromInt(h)) * 2 - 1;
            const edge = std.math.clamp((1 - @sqrt(nx * nx + ny * ny)) * 3, 0, 1);
            const alpha: u8 = @intFromFloat(edge * 255);
            const r: u8 = @intFromFloat((nx * 0.25 + 0.5) * 255);
            const g: u8 = @intFromFloat((ny * 0.25 + 0.5) * 255);
            pixel.* = .{ @intCast(@as(u16, r) * alpha / 255), @intCast(@as(u16, g) * alpha / 255), @intCast(@as(u16, @intCast(90 + i * 10)) * alpha / 255), alpha };
        }
        source.* = .{ .name = "synthetic", .image = .{ .width = w, .height = h, .pixels = pixels }, .source_w = w, .source_h = h, .pivot_x = 0, .pivot_y = 0 };
    }
}

test "ASTC bakes are independent of thread count, align every tile and stay above 35 dB" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sources: [12]pack.Source = undefined;
    const frames = try a.alloc(u16, sources.len);
    try syntheticSprites(a, &sources, frames);
    const set: input.Result = .{
        .sources = &sources,
        .clips = &.{.{ .name = "all", .frames = frames }},
        .default_ms = 50,
    };
    for ([_]astc.Block{ .@"4x4", .@"6x6" }) |block| {
        const b = block.size();
        const options: pack.Options = .{ .page_size = 128, .padding = 2, .astc = block, .astc_threads = 1 };
        const one = try bake.bake(a, set, options);
        var many_options = options;
        many_options.astc_threads = 5;
        const many = try bake.bake(a, set, many_options);
        try testing.expectEqualDeep(one, many);
        const view = try anim.SpriteSet.load(one.blob);
        try testing.expect(view.pages.len > 1);
        try testing.expectEqual(view.pages.len, one.pages.len);
        try testing.expectEqual(view.pages.len, one.astc_pages.len);
        const encoder: astc.Encoder = try .init(block, 0);
        defer encoder.deinit();
        for (view.pages, one.pages, one.astc_pages, 0..) |page, png_bytes, file, page_index| {
            try testing.expectEqual(@as(u16, 0), page.width % b);
            try testing.expectEqual(@as(u16, 0), page.height % b);
            try expectAstcHeader(file, block, page.width, page.height);
            const image = try png.decode(a, png_bytes);
            try testing.expectEqual(page.width, image.width);
            try testing.expectEqual(page.height, image.height);
            const decoded = try encoder.decode(a, file, page.width, page.height);
            const mask = try a.alloc(bool, image.pixels.len);
            @memset(mask, false);
            for (view.regions) |r| if (r.page == page_index) try expectFootprint(r, options, page, mask);
            try testing.expect(psnr(image.pixels, decoded, mask) >= 35);
        }
    }
}
