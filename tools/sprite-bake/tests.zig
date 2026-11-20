const std = @import("std");
const anim = @import("gk_anim");
const pack = @import("pack.zig");
const png = @import("png.zig");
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
