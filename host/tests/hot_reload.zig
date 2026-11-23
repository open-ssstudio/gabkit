//! Asset hot reload end to end: runs the hot reload example headless on a scratch copy of its asset root, edits each kind of
//! asset (texture, sprite frame, config, loc, clip, music) and checks the game followed through shots and queries, breaks
//! assets and checks the old ones stay with a diagnostic, then starts a second game that only accepts pushes and sends it a
//! changed pack with `gk-ctl push`. Arguments: the example, gk-ctl, the baker, the host directory, a scratch directory.
const std = @import("std");

const Io = std.Io;

const Harness = struct {
    a: std.mem.Allocator,
    io: Io,
    env: *std.process.Environ.Map,
    example: []const u8,
    ctl: []const u8,
    baker: []const u8,
    root: []const u8,
    scratch: []const u8,

    fn path(h: Harness, comptime fmt: []const u8, args: anytype) ![]u8 {
        return std.fmt.allocPrint(h.a, "{s}/" ++ fmt, .{h.scratch} ++ args);
    }

    fn gk(h: Harness, game_dir: []const u8, args: []const []const u8) !std.process.RunResult {
        const argv = try h.a.alloc([]const u8, args.len + 3);
        argv[0] = h.ctl;
        argv[1] = "--dir";
        argv[2] = game_dir;
        @memcpy(argv[3..], args);
        return std.process.run(h.a, h.io, .{ .argv = argv, .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } } });
    }

    fn ok(h: Harness, game_dir: []const u8, args: []const []const u8) ![]const u8 {
        const result = try h.gk(game_dir, args);
        if (!std.meta.eql(result.term, std.process.Child.Term{ .exited = 0 })) {
            std.debug.print("gk-ctl {s}: {any}\n{s}{s}\n", .{ args[0], result.term, result.stdout, result.stderr });
            return error.CtlFailed;
        }
        return result.stdout;
    }

    /// Polls `get NAME` until its reply holds `needle` (and not `absent`), for up to `seconds`.
    fn waitGet(h: Harness, dir: []const u8, name: []const u8, needle: []const u8, seconds: u32) !void {
        var tries: u32 = 0;
        var last: []const u8 = "";
        while (tries < seconds * 10) : (tries += 1) {
            const result = try h.gk(dir, &.{ "get", name });
            last = result.stdout;
            if (std.mem.indexOf(u8, last, needle) != null) return;
            try h.io.sleep(.fromMilliseconds(100), .awake);
        }
        std.debug.print("get {s}: no {s} within {d} s; last reply: {s}\n", .{ name, needle, seconds, last });
        return error.Timeout;
    }

    fn write(h: Harness, rel: []const u8, bytes: []const u8) !void {
        // Written to a temporary name and renamed over, like an editor's atomic save.
        const dst = try h.path("assets/{s}", .{rel});
        const tmp = try std.fmt.allocPrint(h.a, "{s}.tmp~", .{dst});
        try Io.Dir.cwd().writeFile(h.io, .{ .sub_path = tmp, .data = bytes });
        try Io.Dir.cwd().rename(tmp, Io.Dir.cwd(), dst, h.io);
    }

    fn read(h: Harness, p: []const u8) ![]u8 {
        return Io.Dir.cwd().readFileAlloc(h.io, p, h.a, .limited(64 << 20));
    }

    fn data(h: Harness, name: []const u8) ![]u8 {
        return h.read(try std.fmt.allocPrint(h.a, "{s}/tests/data/hot/{s}", .{ h.root, name }));
    }
};

const Rgb = [3]u8;

fn near(got: Rgb, want: Rgb) bool {
    for (got, want) |g, w| if (@abs(@as(i32, g) - @as(i32, w)) > 12) return false;
    return true;
}

const Shot = struct {
    width: usize,
    height: usize,
    channels: usize,
    pixels: []u8,

    /// The colour at (fx, fy) as fractions of the image.
    fn at(s: Shot, fx: f32, fy: f32) Rgb {
        const x: usize = @intFromFloat(fx * @as(f32, @floatFromInt(s.width)));
        const y: usize = @intFromFloat(fy * @as(f32, @floatFromInt(s.height)));
        const i = (y * s.width + x) * s.channels;
        return .{ s.pixels[i], s.pixels[i + 1], s.pixels[i + 2] };
    }
};

/// Decodes an 8-bit RGB or RGBA, non-interlaced PNG.
fn decodePng(a: std.mem.Allocator, bytes: []const u8) !Shot {
    if (bytes.len < 33 or !std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return error.NotPng;
    var idat: std.ArrayList(u8) = .empty;
    var width: usize = 0;
    var height: usize = 0;
    var channels: usize = 0;
    var at: usize = 8;
    while (at + 12 <= bytes.len) {
        const len = std.mem.readInt(u32, bytes[at..][0..4], .big);
        const kind = bytes[at + 4 ..][0..4];
        const body = bytes[at + 8 ..][0..len];
        if (std.mem.eql(u8, kind, "IHDR")) {
            width = std.mem.readInt(u32, body[0..4], .big);
            height = std.mem.readInt(u32, body[4..8], .big);
            if (body[8] != 8 or body[12] != 0) return error.UnsupportedPng;
            channels = switch (body[9]) {
                2 => 3,
                6 => 4,
                else => return error.UnsupportedPng,
            };
        } else if (std.mem.eql(u8, kind, "IDAT")) try idat.appendSlice(a, body);
        at += 12 + len;
    }
    var input: Io.Reader = .fixed(idat.items);
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    var inflate: std.compress.flate.Decompress = .init(&input, .zlib, window);
    const raw = try inflate.reader.allocRemaining(a, .limited(256 << 20));
    const stride = width * channels;
    if (raw.len != (stride + 1) * height) return error.BadPngSize;
    const pixels = try a.alloc(u8, stride * height);
    for (0..height) |y| {
        const filter = raw[y * (stride + 1)];
        const line = raw[y * (stride + 1) + 1 ..][0..stride];
        const out = pixels[y * stride ..][0..stride];
        for (0..stride) |x| {
            const left: i32 = if (x >= channels) out[x - channels] else 0;
            const up: i32 = if (y > 0) pixels[(y - 1) * stride + x] else 0;
            const corner: i32 = if (x >= channels and y > 0) pixels[(y - 1) * stride + x - channels] else 0;
            const predicted: i32 = switch (filter) {
                0 => 0,
                1 => left,
                2 => up,
                3 => @divFloor(left + up, 2),
                4 => blk: {
                    const p = left + up - corner;
                    const pa = @abs(p - left);
                    const pb = @abs(p - up);
                    const pc = @abs(p - corner);
                    break :blk if (pa <= pb and pa <= pc) left else if (pb <= pc) up else corner;
                },
                else => return error.UnsupportedPng,
            };
            out[x] = @truncate(@as(u32, @intCast(@as(i32, line[x]) + predicted)));
        }
    }
    return .{ .width = width, .height = height, .channels = channels, .pixels = pixels };
}

/// Where the example draws things, as fractions of the shot (example/hot_reload.zig `frame`).
const hero_at = .{ 0.25, 0.35 + 0.2 * 360.0 / 640.0 };
fn cell_at(i: usize) struct { f32, f32 } {
    // The sheet's pivot is bottom-centre: a cell is 0.1 w square above its anchor.
    return .{ 0.55 + 0.12 * @as(f32, @floatFromInt(i)), 0.4 - 0.05 * 360.0 / 640.0 };
}

fn shot(h: Harness, dir: []const u8, name: []const u8) !Shot {
    const file = try h.path("{s}", .{name});
    _ = try h.ok(dir, &.{ "shot", file });
    return decodePng(h.a, try h.read(file));
}

/// Waits until the shot has `want` at (fx, fy); the swap lands a frame or two after the reload says so.
fn waitPixel(h: Harness, dir: []const u8, fx: f32, fy: f32, want: Rgb) !void {
    var tries: u32 = 0;
    var got: Rgb = .{ 0, 0, 0 };
    while (tries < 100) : (tries += 1) {
        got = (try shot(h, dir, "wait.png")).at(fx, fy);
        if (near(got, want)) return;
        try h.io.sleep(.fromMilliseconds(100), .awake);
    }
    std.debug.print("pixel ({d:.3},{d:.3}) is {any}, wanted {any}\n", .{ fx, fy, got, want });
    return error.WrongPixel;
}

fn copyTree(h: Harness, from: []const u8, to: []const u8) !void {
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(h.io, to);
    var dir = try cwd.openDir(h.io, from, .{ .iterate = true });
    defer dir.close(h.io);
    var walker = try dir.walk(h.a);
    defer walker.deinit();
    while (try walker.next(h.io)) |entry| {
        const dst = try std.fmt.allocPrint(h.a, "{s}/{s}", .{ to, entry.path });
        switch (entry.kind) {
            .directory => try cwd.createDirPath(h.io, dst),
            .file => try cwd.writeFile(h.io, .{ .sub_path = dst, .data = try dir.readFileAlloc(h.io, entry.path, h.a, .limited(64 << 20)) }),
            else => {},
        }
    }
}

fn watchdog(io: Io, game: *std.process.Child) void {
    io.sleep(.fromSeconds(240), .awake) catch return;
    game.kill(io);
}

fn spawn(h: Harness, args: []const []const u8, out: []const u8) !std.process.Child {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(h.a, h.example);
    try argv.appendSlice(h.a, args);
    try argv.appendSlice(h.a, &.{ "--gk-listen=0", "--gk-headless", "--gk-out", out });
    var child = try std.process.spawn(h.io, .{ .argv = argv.items, .environ_map = h.env });
    errdefer child.kill(h.io);
    const dog = try std.Thread.spawn(.{}, watchdog, .{ h.io, &child });
    dog.detach();
    return child;
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 6) return error.Usage;
    var h: Harness = .{ .a = a, .io = io, .env = init.environ_map, .example = args[1], .ctl = args[2], .baker = args[3], .root = args[4], .scratch = args[5] };
    const cwd = Io.Dir.cwd();

    cwd.deleteTree(io, h.scratch) catch {};
    try cwd.createDirPath(io, h.scratch);
    try h.env.put("XDG_DATA_HOME", try h.path("prefs", .{}));
    try h.env.put("SDL_AUDIO_DRIVER", "dummy");
    const assets = try h.path("assets", .{});
    const ui_dir = try h.path("ui", .{});
    const baked = try h.path("baked", .{});
    const out = try h.path("out", .{});
    try copyTree(h, try std.fmt.allocPrint(a, "{s}/example/hot/assets", .{h.root}), assets);
    try copyTree(h, try std.fmt.allocPrint(a, "{s}/example/hot/ui", .{h.root}), ui_dir);

    // Without a GPU the example stops at start-up: skip, as the other process tests do.
    const probe = try std.process.run(a, io, .{
        .argv = &.{ h.example, assets, baked, h.baker, ui_dir, "--gk-script", try std.fmt.allocPrint(a, "{s}/example/scripts/reload-probe.zon", .{h.root}), "--gk-headless", "--gk-out", try h.path("probe", .{}) },
        .environ_map = h.env,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } },
    });
    for ([_][]const u8{ "SwapchainInit", "GpuUnavailable" }) |reason| {
        if (std.mem.indexOf(u8, probe.stderr, reason) != null) {
            std.debug.print("hot reload test skipped ({s})\n", .{reason});
            return;
        }
    }
    if (!std.meta.eql(probe.term, std.process.Child.Term{ .exited = 0 })) {
        std.debug.print("the example did not start: {any}\n{s}\n", .{ probe.term, probe.stderr });
        return error.ExampleFailed;
    }

    var game = try spawn(h, &.{ assets, baked, h.baker, ui_dir }, out);
    errdefer game.kill(io);
    _ = try h.ok(out, &.{ "wait-ready", "--timeout", "60" });

    // Baseline: red hero, three frame colours in some order, the baked config, loc and sizes.
    const original_hero: Rgb = .{ 220, 30, 30 };
    const green: Rgb = .{ 30, 200, 30 };
    const magenta: Rgb = .{ 230, 30, 200 };
    const blue: Rgb = .{ 30, 60, 230 };
    var cell: ?usize = null;
    {
        const s = try shot(h, out, "base.png");
        if (!near(s.at(hero_at[0], hero_at[1]), original_hero)) return error.BaselineHero;
        for (0..3) |i| if (near(s.at(cell_at(i)[0], cell_at(i)[1]), green)) {
            cell = i;
        };
        if (cell == null) return error.BaselineSheet;
        try h.waitGet(out, "hot", "\"speed\":7", 10);
        try h.waitGet(out, "hot", "\"title\":\"Idle Guild Hall\"", 10);
        try h.waitGet(out, "hot", "\"hero_w\":64", 10);
        _ = try h.ok(out, &.{ "expect", "text", "Title", "Idle Guild Hall" });
    }
    const fx = cell_at(cell.?)[0];
    const fy = cell_at(cell.?)[1];

    // A texture edit that changes its size: same handle, new pixels and size, no GPU violation.
    try h.write("hero.png", try h.data("hero-blue.png"));
    try h.waitGet(out, "assets", "\"generation\":1", 30);
    try waitPixel(h, out, hero_at[0], hero_at[1], blue);
    try h.waitGet(out, "hot", "\"hero_w\":32", 10);

    // A sprite frame: the region table and its page follow, indices keep their meaning.
    try h.write("walker.sprites/walk_0.png", try h.data("walk_0-magenta.png"));
    try h.waitGet(out, "assets", "\"generation\":2", 30);
    try waitPixel(h, out, fx, fy, magenta);
    try h.waitGet(out, "hot", "\"sheet_regions\":3", 10);

    // Config and loc.
    try h.write("speed.constants.json", "{ \"Speed\": 99 }\n");
    try h.waitGet(out, "assets", "\"generation\":3", 30);
    try h.waitGet(out, "hot", "\"speed\":99", 10);
    _ = try h.ok(out, &.{ "wait-until", "text", "Speed", "99" });
    {
        const csv = try h.read(try h.path("assets/hud.loc/UI.csv", .{}));
        const at = std.mem.indexOf(u8, csv, "Idle <style") orelse return error.FixtureChanged;
        const edited = try std.mem.concat(a, u8, &.{ csv[0..at], "Busy <style", csv[at + "Idle <style".len ..] });
        try h.write("hud.loc/UI.csv", edited);
    }
    try h.waitGet(out, "assets", "\"generation\":4", 30);
    _ = try h.ok(out, &.{ "wait-until", "text", "Title", "Busy Guild Hall" });
    _ = try h.ok(out, &.{ "expect", "text", "Title", "Busy Guild Hall" });

    // Audio: a replaced clip shows up as a clip generation (the audio thread applied it), music crossfades.
    try h.waitGet(out, "assets", "\"clips\":[{\"id\":\"", 5);
    try h.write("click.ogg", try h.data("click-b.ogg"));
    try h.waitGet(out, "assets", "\"generation\":5", 30);
    try h.waitGet(out, "assets", "\"generation\":1}]", 15);
    try h.write("music.ogg", try h.data("music-b.ogg"));
    try h.waitGet(out, "assets", "\"generation\":6", 30);
    try h.waitGet(out, "assets", "\"failures\":0", 5);

    // A corrupt PNG and a broken config: the old assets stay, a diagnostic is reported, nothing is violated.
    try h.write("hero.png", try h.data("hero-corrupt.png"));
    try h.waitGet(out, "assets", "bake failed", 30);
    try h.waitGet(out, "assets", "\"generation\":6", 1);
    try waitPixel(h, out, hero_at[0], hero_at[1], blue);
    try h.write("hero.png", try h.read(try std.fmt.allocPrint(a, "{s}/example/hot/assets/hero.png", .{h.root})));
    try h.waitGet(out, "assets", "\"generation\":7", 30);
    try h.waitGet(out, "assets", "\"error\":null", 5);
    try waitPixel(h, out, hero_at[0], hero_at[1], original_hero);

    try h.write("speed.constants.json", "{ \"Speed\": ");
    try h.waitGet(out, "assets", "bake failed", 30);
    try h.waitGet(out, "hot", "\"speed\":99", 5);
    try h.write("speed.constants.json", "{ \"Speed\": 5 }\n");
    try h.waitGet(out, "hot", "\"speed\":5", 30);

    // R1: no texture or buffer was created inside a frame, and no deferred creation failed.
    try h.waitGet(out, "assets", "\"violations\":0", 5);
    try h.waitGet(out, "assets", "\"reload_failures\":0", 5);

    _ = try h.ok(out, &.{"quit"});
    _ = try game.wait(io);

    try pushTest(h, assets, ui_dir, out);
    std.debug.print("hot reload test passed: texture, sprite frame, config, loc, clip and music followed edits; broken assets kept the old ones; a pushed pack landed\n", .{});
}

/// A device-style game: no watcher, only `gk-ctl push`. The pack is bigger than one chunk, so the upload is chunked.
fn pushTest(h: Harness, assets: []const u8, ui_dir: []const u8, out_before: []const u8) !void {
    const a = h.a;
    _ = out_before;
    const baked = try h.path("baked-push", .{});
    const out = try h.path("out-push", .{});
    const pad = try a.alloc(u8, 100 * 1024);
    for (pad, 0..) |*b, i| b.* = @truncate(i *% 2654435761 >> 7);
    try h.write("pad.bin", pad);
    try h.write("pad.bin.import.zon", ".{ .kind = .raw }\n");
    // Back to the original hero and sheet so the pushed change is the only one.
    try h.write("hero.png", try h.read(try std.fmt.allocPrint(a, "{s}/example/hot/assets/hero.png", .{h.root})));
    try h.write("walker.sprites/walk_0.png", try h.read(try std.fmt.allocPrint(a, "{s}/example/hot/assets/walker.sprites/walk_0.png", .{h.root})));
    const bake = try std.process.run(a, h.io, .{ .argv = &.{ h.baker, assets, baked } });
    if (!std.meta.eql(bake.term, std.process.Child.Term{ .exited = 0 })) {
        std.debug.print("{s}\n", .{bake.stderr});
        return error.BakeFailed;
    }

    var game = try spawn(h, &.{ assets, baked, h.baker, ui_dir, "--push-only" }, out);
    errdefer game.kill(h.io);
    _ = try h.ok(out, &.{ "wait-ready", "--timeout", "60" });
    try h.waitGet(out, "assets", "\"generation\":0", 10);
    const red: Rgb = .{ 220, 30, 30 };
    const blue: Rgb = .{ 30, 60, 230 };
    try waitPixel(h, out, hero_at[0], hero_at[1], red);

    // Edit, bake into the same folder, push the changed pack.
    try h.write("hero.png", try h.data("hero-blue.png"));
    const rebake = try std.process.run(a, h.io, .{ .argv = &.{ h.baker, assets, baked } });
    if (!std.meta.eql(rebake.term, std.process.Child.Term{ .exited = 0 })) return error.BakeFailed;
    const pack = try std.fmt.allocPrint(a, "{s}/main.gkpack", .{baked});
    const pushed = try h.ok(out, &.{ "push", pack });
    if (std.mem.indexOf(u8, pushed, "\"queued\":true") == null) {
        std.debug.print("push reply: {s}\n", .{pushed});
        return error.PushNotQueued;
    }
    try h.waitGet(out, "assets", "\"generation\":1", 30);
    try waitPixel(h, out, hero_at[0], hero_at[1], blue);
    try h.waitGet(out, "assets", "\"uploads\":1", 5);
    try h.waitGet(out, "assets", "\"violations\":0", 5);

    // A pack under the wrong name is refused with the game's reason, and the game is untouched.
    const refused = try h.gk(out, &.{ "push", pack, "--name", "other.gkpack" });
    if (!std.meta.eql(refused.term, std.process.Child.Term{ .exited = 2 }) or std.mem.indexOf(u8, refused.stdout, "WrongPack") == null) {
        std.debug.print("wrong-name push: {any} {s}\n", .{ refused.term, refused.stdout });
        return error.PushNotRefused;
    }
    try h.waitGet(out, "assets", "\"generation\":1", 5);

    _ = try h.ok(out, &.{"quit"});
    _ = try game.wait(h.io);
}
