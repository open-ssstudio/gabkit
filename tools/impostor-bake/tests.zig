//! Tests of the impostor baker on small committed models: `tests/fixtures/impostor/hero.gltf` (a skinned, animated figure with a sword, made by
//! `tools/asset-bake/fixture_gltf.zig`) and `tests/fixtures/assets-project/models/cube.gltf` (a static cube with an external buffer).
const std = @import("std");
const layout_mod = @import("gk_impostor_layout");
const bake = @import("bake.zig");
const pipeline = @import("pipeline.zig");
const output = @import("output.zig");
const image = @import("image.zig");

const hero = "tests/fixtures/impostor/hero.gltf";
const cube = "tests/fixtures/assets-project/models/cube.gltf";
const scratch = "artifacts/impostor-bake-test";

fn request(model: []const u8, work: []const u8) pipeline.Request {
    return .{ .model = model, .work = work, .ppm = 16, .directions = 4, .supersample = 2, .atlas_width = 256 };
}

fn clipsOf(names: []const []const u8, frames: u32, out: []pipeline.ClipArg) []const pipeline.ClipArg {
    for (names, 0..) |n, i| out[i] = .{ .name = n, .frames = frames };
    return out[0..names.len];
}

fn countAtOrAbove(rgba: []const u8, alpha: u8) usize {
    var n: usize = 0;
    var i: usize = 3;
    while (i < rgba.len) : (i += 4) {
        if (rgba[i] >= alpha) n += 1;
    }
    return n;
}

test "a skinned model bakes to a valid set with its clips" {
    const io = std.testing.io;
    var clips: [2]pipeline.ClipArg = undefined;
    var req = request(hero, scratch ++ "/skinned");
    req.clips = clipsOf(&.{ "walk", "attack" }, 3, &clips);
    var baked = try pipeline.bakeModel(std.testing.allocator, io, req);
    defer baked.deinit();
    const l = baked.layout;
    try layout_mod.validate(l);
    try std.testing.expectEqual(@as(usize, 2), l.clips.len);
    try std.testing.expectEqualStrings("walk", l.clips[0].name);
    try std.testing.expectEqual(@as(u32, 3), l.clips[1].first_frame);
    try std.testing.expectEqual(@as(u32, 4), l.directions);
    try std.testing.expectEqual(@as(usize, l.width) * l.height * 4, baked.color.len);
    try std.testing.expectEqual(baked.color.len, baked.normal.len);
    try std.testing.expect(countAtOrAbove(baked.color, 128) > 100);
    // The normal texture is only where the model is.
    try std.testing.expect(baked.normal[3] == 0 or countAtOrAbove(baked.normal, 255) > 0);
}

test "the same input gives the same bytes" {
    const io = std.testing.io;
    var clips: [1]pipeline.ClipArg = undefined;
    var a_req = request(hero, scratch ++ "/same-a");
    a_req.clips = clipsOf(&.{"attack"}, 3, &clips);
    var b_req = a_req;
    b_req.work = scratch ++ "/same-b";
    var a = try pipeline.bakeModel(std.testing.allocator, io, a_req);
    defer a.deinit();
    var b = try pipeline.bakeModel(std.testing.allocator, io, b_req);
    defer b.deinit();
    try std.testing.expectEqualSlices(u8, a.color, b.color);
    try std.testing.expectEqualSlices(u8, a.normal, b.normal);
    try std.testing.expectEqual(a.layout.width, b.layout.width);
    try std.testing.expectEqual(a.layout.half_width, b.layout.half_width);
    const png_a = try image.encode(std.testing.allocator, a.color, a.layout.width, a.layout.height);
    defer std.testing.allocator.free(png_a);
    const png_b = try image.encode(std.testing.allocator, b.color, b.layout.width, b.layout.height);
    defer std.testing.allocator.free(png_b);
    try std.testing.expectEqualSlices(u8, png_a, png_b);
}

test "a lower alpha cut keeps more of the model than a plain cut" {
    const io = std.testing.io;
    var clips: [1]pipeline.ClipArg = undefined;
    var plain_req = request(hero, scratch ++ "/cut");
    plain_req.clips = clipsOf(&.{"attack"}, 2, &clips);
    plain_req.alpha_cut = 0.5;
    var kept_req = plain_req;
    kept_req.alpha_cut = 0.2;
    var plain = try pipeline.bakeModel(std.testing.allocator, io, plain_req);
    defer plain.deinit();
    var kept = try pipeline.bakeModel(std.testing.allocator, io, kept_req);
    defer kept.deinit();
    try std.testing.expectEqualSlices(u8, plain.coverage, kept.coverage);
    // The alpha test cuts at 128: a lower cut passes texels with less coverage.
    try std.testing.expect(countAtOrAbove(kept.color, 128) > countAtOrAbove(plain.color, 128));
    // Fully covered texels stay opaque either way.
    try std.testing.expect(countAtOrAbove(plain.color, 255) > 0);
}

test "a static model bakes as one frame" {
    const io = std.testing.io;
    var baked = try pipeline.bakeModel(std.testing.allocator, io, request(cube, scratch ++ "/static"));
    defer baked.deinit();
    try layout_mod.validate(baked.layout);
    try std.testing.expectEqual(@as(usize, 1), baked.layout.clips.len);
    try std.testing.expectEqualStrings("static", baked.layout.clips[0].name);
    try std.testing.expect(countAtOrAbove(baked.color, 128) > 20);
}

test "a clip the model lacks is an error" {
    const io = std.testing.io;
    var clips: [1]pipeline.ClipArg = undefined;
    var req = request(hero, scratch ++ "/noclip");
    req.clips = clipsOf(&.{"cartwheel"}, 2, &clips);
    // The asset bake rejects the unknown clip name before the rasteriser sees it.
    try std.testing.expect(std.meta.isError(pipeline.bakeModel(std.testing.allocator, io, req)));
}

test "files: the manifest parses back and the frames come with a sprite manifest" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var clips: [2]pipeline.ClipArg = undefined;
    var req = request(hero, scratch ++ "/files");
    req.clips = clipsOf(&.{ "walk", "attack" }, 2, &clips);
    req.name = "hero";
    var baked = try pipeline.bakeModel(a, io, req);
    defer baked.deinit();
    const dir = scratch ++ "/files-out";
    try output.writeSet(a, io, dir, "hero", baked);
    try output.writeFrames(a, io, dir ++ "/frames", baked);

    const zon = try std.Io.Dir.cwd().readFileAllocOptions(io, dir ++ "/hero.zon", a, .limited(1 << 20), .of(u8), 0);
    defer a.free(zon);
    var parse_arena = std.heap.ArenaAllocator.init(a);
    defer parse_arena.deinit();
    var diag: std.zon.parse.Diagnostics = undefined;
    const parsed = try std.zon.parse.fromSlice(layout_mod.Layout, .{ .gpa = a, .arena = parse_arena.allocator(), .source = zon, .diagnostics = &diag });
    try layout_mod.validate(parsed);
    try std.testing.expectEqual(baked.layout.width, parsed.width);
    try std.testing.expectEqualStrings("hero-color.png", parsed.textureOf(.color).?.file);

    const png = try std.Io.Dir.cwd().readFileAlloc(io, dir ++ "/hero-color.png", a, .limited(1 << 24));
    defer a.free(png);
    const dec = try image.decode(a, png);
    defer a.free(dec.rgba);
    try std.testing.expectEqual(baked.layout.width, dec.width);
    try std.testing.expectEqualSlices(u8, baked.color, dec.rgba);

    const sprites = try std.Io.Dir.cwd().readFileAlloc(io, dir ++ "/frames/sprites.anim.zon", a, .limited(1 << 20));
    defer a.free(sprites);
    try std.testing.expect(std.mem.indexOf(u8, sprites, "\"attack_d090\"") != null);
    var d = try std.Io.Dir.cwd().openDir(io, dir ++ "/frames", .{ .iterate = true });
    defer d.close(io);
    var pngs: usize = 0;
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (std.mem.endsWith(u8, e.name, ".png")) pngs += 1;
    }
    // Two clips of two frames, from four directions.
    try std.testing.expectEqual(@as(usize, 2 * 2 * 4), pngs);
}

test "the card and the lighting height both follow the bake scale, and bad options are refused" {
    const io = std.testing.io;
    var one_req = request(hero, scratch ++ "/scale-one");
    var two_req = request(hero, scratch ++ "/scale-two");
    one_req.frames = 1;
    two_req.frames = 1;
    two_req.scale = 2;
    var one = try pipeline.bakeModel(std.testing.allocator, io, one_req);
    defer one.deinit();
    var two = try pipeline.bakeModel(std.testing.allocator, io, two_req);
    defer two.deinit();
    const ratio = two.layout.light_height / one.layout.light_height;
    try std.testing.expect(ratio > 1.8 and ratio < 2.2);
    const top_ratio = two.layout.top / one.layout.top;
    try std.testing.expect(top_ratio > 1.8 and top_ratio < 2.2);

    var bad = one_req;
    bad.work = scratch ++ "/bad";
    bad.scale = std.math.nan(f32);
    try std.testing.expectError(error.BadOptions, pipeline.bakeModel(std.testing.allocator, io, bad));
    bad.scale = 1;
    bad.pitch_deg = 90;
    try std.testing.expectError(error.BadOptions, pipeline.bakeModel(std.testing.allocator, io, bad));
}

/// A copy of the hero in its own folder with `settings` as its `.import.zon`.
fn heroWith(settings: []const u8, dir: []const u8) ![]const u8 {
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    const bytes = try cwd.readFileAlloc(io, hero, std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(bytes);
    const model = try std.fs.path.join(std.testing.allocator, &.{ dir, "hero.gltf" });
    try cwd.writeFile(io, .{ .sub_path = model, .data = bytes });
    const side = try std.fmt.allocPrint(std.testing.allocator, "{s}.import.zon", .{model});
    defer std.testing.allocator.free(side);
    try cwd.writeFile(io, .{ .sub_path = side, .data = settings });
    return model;
}

test "the model's own import settings stay, the request adds to them, and a clash is an error" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    // The file's settings alone: its clips and modes.
    const own = try heroWith(".{ .vat = true, .vat_fps = 24, .vat_clips = .{ \"walk\", \"attack\" }, .vat_once = .{\"attack\"} }", scratch ++ "/own");
    defer a.free(own);
    var baked = try pipeline.bakeModel(a, io, request(own, scratch ++ "/own-work"));
    defer baked.deinit();
    try std.testing.expectEqual(@as(usize, 2), baked.layout.clips.len);
    try std.testing.expect(baked.layout.clips[0].loop and !baked.layout.clips[1].loop);

    // A file that leaves things out gets them from the request.
    const bare = try heroWith(".{ .vat = true }", scratch ++ "/bare");
    defer a.free(bare);
    var clips = [_]pipeline.ClipArg{ .{ .name = "walk", .frames = 2 }, .{ .name = "attack", .frames = 2, .once = true } };
    var req = request(bare, scratch ++ "/bare-work");
    req.clips = &clips;
    req.vat_fps = 12;
    var merged = try pipeline.bakeModel(a, io, req);
    defer merged.deinit();
    try std.testing.expectEqual(@as(usize, 2), merged.layout.clips.len);
    try std.testing.expect(!merged.layout.clips[1].loop);

    // Clashes with the file are errors.
    req = request(own, scratch ++ "/clash-work");
    req.vat_fps = 30;
    try std.testing.expectError(error.SidecarRateConflict, pipeline.bakeModel(a, io, req));
    var other = [_]pipeline.ClipArg{.{ .name = "idle" }};
    req = request(own, scratch ++ "/clash-work");
    req.clips = &other;
    try std.testing.expectError(error.SidecarClipConflict, pipeline.bakeModel(a, io, req));
    var loop = [_]pipeline.ClipArg{.{ .name = "attack", .once = false }};
    req.clips = &loop;
    try std.testing.expectError(error.SidecarModeConflict, pipeline.bakeModel(a, io, req));
}
