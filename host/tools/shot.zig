const std = @import("std");
const shot_view = @import("gk_ui_shot_view");
const host = @import("gk_host");
const Scene = @import("scene").Scene;
const sdl = host.sdl;
const gpu = host.gpu;
const ui = host.ui;

pub fn main(init: std.process.Init) !void {
    defer sdl.SDL_Quit();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    run(init, args[1..]) catch |failure| {
        std.debug.print("host-shot: {s}: {s}\n", .{ @errorName(failure), sdl.SDL_GetError() });
        return failure;
    };
}

fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    if (args.len == 1 and ui.schema.eql(args[0], "--world-benchmark"))
        return @import("world-bench.zig").run(init.gpa);
    if (args.len < 6) {
        std.debug.print("usage: host-shot <file.uib> <element> <W> <H> <out.png> <font asset root> [--mode sdf|bitmap] [--assets DIR] [--reference WIDTH,HEIGHT] [--zoom Z] " ++ shot_view.usage ++ " [--bg RRGGBB] [--filter point|linear] [--benchmark FRAMES [--uncached]] [--runtime-texture NODE=FILE]\n       host-shot --world-benchmark\n", .{});
        if (args.len == 0) return;
        return error.InvalidArguments;
    }
    const width = try std.fmt.parseInt(u31, args[2], 10);
    const height = try std.fmt.parseInt(u31, args[3], 10);
    if (width == 0 or height == 0) return error.InvalidSize;
    const pixels: [2]f32 = .{ @floatFromInt(width), @floatFromInt(height) };
    var assets = std.fs.path.dirname(args[0]) orelse ".";
    var reference: ?[2]f32 = null;
    var zoom: f32 = 1;
    var scaler: ?ui.schema.CanvasScaler = null;
    var safe: [4]f32 = .{ 0, 0, 0, 0 };
    var options: gpu.Options = .{};
    var mode: ?ui.text_api.GlyphMode = null;
    var background: ui.draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
    var benchmark: u16 = 0;
    var uncached = false;
    var runtime_texture: ?shot_view.RuntimeTexture = null;
    var i: usize = 6;
    while (i < args.len) {
        const key = args[i];
        if (ui.schema.eql(key, "--uncached")) {
            uncached = true;
            i += 1;
            continue;
        }
        if (i + 1 == args.len) return error.InvalidArguments;
        const value = args[i + 1];
        if (ui.schema.eql(key, "--assets")) {
            assets = value;
        } else if (ui.schema.eql(key, "--mode")) {
            mode = std.meta.stringToEnum(ui.text_api.GlyphMode, value) orelse return error.InvalidGlyphMode;
        } else if (ui.schema.eql(key, "--reference")) {
            const comma = std.mem.indexOfScalar(u8, value, ',') orelse return error.InvalidSize;
            reference = .{ try std.fmt.parseFloat(f32, value[0..comma]), try std.fmt.parseFloat(f32, value[comma + 1 ..]) };
        } else if (ui.schema.eql(key, "--zoom")) {
            zoom = try std.fmt.parseFloat(f32, value);
        } else if (ui.schema.eql(key, "--scaler")) {
            scaler = try shot_view.parseScaler(value);
        } else if (ui.schema.eql(key, "--safe")) {
            safe = try shot_view.parseSafe(value);
        } else if (ui.schema.eql(key, "--filter")) {
            if (!ui.schema.eql(value, "point") and !ui.schema.eql(value, "linear")) return error.InvalidFilter;
            options.linear = ui.schema.eql(value, "linear");
        } else if (ui.schema.eql(key, "--bg")) {
            if (value.len != 6) return error.InvalidColor;
            var hex: [7]u8 = undefined;
            hex[0] = '#';
            @memcpy(hex[1..], value);
            background = ui.draw.Color.parse(&hex, 255) orelse return error.InvalidColor;
        } else if (ui.schema.eql(key, "--runtime-texture")) {
            runtime_texture = try shot_view.RuntimeTexture.parse(value);
        } else if (ui.schema.eql(key, "--benchmark")) {
            benchmark = try std.fmt.parseInt(u16, value, 10);
        } else return error.UnknownOption;
        i += 2;
    }

    if (uncached and benchmark == 0) return error.InvalidArguments;

    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    var device = try gpu.Device.init();
    defer device.deinit();
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const a = counter.allocator();
    var drawer = try gpu.Drawer.init(a, device, options);
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, width, height);
    defer target.deinit();
    var scene: Scene = undefined;
    try scene.init(init, a, args[0], args[1], args[5], assets, pixels, mode);
    defer scene.deinit(&drawer);
    scene.uncached = uncached;
    scene.screen.setCanvas(pixels, reference);
    scene.screen.setZoom(zoom);
    scene.screen.setScaler(scaler);
    scene.screen.setSafeArea(safe);
    if (runtime_texture) |replacement| try scene.registerTexture(&drawer, replacement.node, replacement.path);
    var frame = try scene.frame(&drawer);
    frame.clear = background;
    const stats = try drawer.render(target, frame);
    std.debug.print("{s} {d}x{d}: {d} commands, {d} quads, {d} draws on {s}\n", .{ args[1], width, height, frame.layers[0].ui.commands.len, stats.quads, stats.draws, device.name() });

    if (benchmark > 0) {
        const samples = try a.alloc(u64, benchmark);
        defer a.free(samples);
        for (0..12) |_| {
            frame = try scene.frame(&drawer);
            frame.clear = background;
            _ = try drawer.render(target, frame);
            try drawer.wait();
        }
        const start = counter.allocated_bytes;
        for (samples) |*sample| {
            const now = sdl.SDL_GetTicksNS();
            frame = try scene.frame(&drawer);
            frame.clear = background;
            _ = try drawer.render(target, frame);
            try drawer.wait();
            sample.* = sdl.SDL_GetTicksNS() - now;
        }
        const bytes = counter.allocated_bytes - start;
        std.mem.sort(u64, samples, {}, std.sort.asc(u64));
        const p50 = samples[(samples.len - 1) / 2];
        const p95 = samples[(samples.len * 95 + 99) / 100 - 1];
        std.debug.print("{s}, {d} frames, median {d:.3} ms, p95 {d:.3} ms, {d} host allocation bytes total\n", .{ if (uncached) "uncached" else "cached", samples.len, @as(f64, @floatFromInt(p50)) / 1e6, @as(f64, @floatFromInt(p95)) / 1e6, bytes });
        if (bytes != 0) return error.FrameAllocated;
    }
    try target.writePng(a, args[4]);
}
