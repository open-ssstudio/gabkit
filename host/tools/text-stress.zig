const std = @import("std");
const host = @import("gk_host");
const intl = @import("text-stress-intl.zig");
const workload = @import("text-stress-scene.zig");
const metrics = @import("text-stress-metrics.zig");
const rendering = @import("text-stress-render.zig");
const Runner = rendering.Runner;
const Panel = rendering.Panel;
const Sample = metrics.Sample;
const sdl = host.sdl;
const gpu = host.gpu;
const ui = host.ui;
const Phase = workload.Phase;
const Preset = workload.Preset;

const warm_frames = 60;
const measured_frames = workload.phase_frames;
const presets = std.enums.values(Preset);
const fps = workload.fps;
const phases = workload.legacy_phases;
const atlas: host.text.AtlasConfig = .{};

const Options = struct {
    action: union(enum) {
        window,
        bench,
        video: []const u8,
        shots: []const u8,
        parity: []const u8,
    } = .window,
    preset: ?Preset = null,
    mode: ui.text_api.GlyphMode = .sdf,
    share: u8 = 25,
    font: ?[]const u8 = null,
    cache_geometry: bool = true,
    paint_table: bool = true,
    paint_only: bool = false,
    international: bool = false,
    no_vsync: bool = false,

    fn selectedPhases(opts: Options) []const Phase {
        if (opts.international) return workload.intl_phases;
        return if (opts.paint_only) workload.paint_phases else phases;
    }

    fn parse(args: []const [:0]const u8) !Options {
        var opts: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--dense")) {
                opts.preset = .dense;
            } else if (std.mem.eql(u8, arg, "--standard")) {
                opts.preset = .standard;
            } else if (std.mem.eql(u8, arg, "--bitmap")) {
                opts.mode = .bitmap;
            } else if (std.mem.eql(u8, arg, "--sdf")) {
                opts.mode = .sdf;
            } else if (std.mem.eql(u8, arg, "--uncached")) {
                opts.cache_geometry = false;
            } else if (std.mem.eql(u8, arg, "--no-paint-table")) {
                opts.paint_table = false;
            } else if (std.mem.eql(u8, arg, "--intl")) {
                opts.international = true;
            } else if (std.mem.eql(u8, arg, "--no-vsync")) {
                opts.no_vsync = true;
            } else if (std.mem.eql(u8, arg, "--paint")) {
                opts.paint_only = true;
            } else if (std.mem.eql(u8, arg, "--bench")) {
                if (opts.action != .window) return error.InvalidArguments;
                opts.action = .bench;
            } else {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                const value = args[i];
                if (std.mem.eql(u8, arg, "--rich-percent")) {
                    opts.share = try std.fmt.parseInt(u8, value, 10);
                    if (opts.share > 100) return error.InvalidArguments;
                } else if (std.mem.eql(u8, arg, "--font")) {
                    opts.font = value;
                } else if (opts.action != .window) {
                    return error.InvalidArguments;
                } else if (std.mem.eql(u8, arg, "--video")) {
                    if (!std.mem.endsWith(u8, value, ".mp4")) return error.InvalidArguments;
                    opts.action = .{ .video = value };
                } else if (std.mem.eql(u8, arg, "--shots")) {
                    opts.action = .{ .shots = value };
                } else if (std.mem.eql(u8, arg, "--parity")) {
                    opts.action = .{ .parity = value };
                } else return error.InvalidArguments;
            }
        }
        if (opts.paint_only and opts.action != .bench) return error.InvalidArguments;
        if (opts.international and (opts.paint_only or opts.action == .parity or opts.action == .shots)) return error.InvalidArguments;
        if (!opts.cache_geometry and opts.action != .bench) return error.InvalidArguments;
        if (opts.no_vsync and opts.action != .window) return error.InvalidArguments;
        if (opts.action == .video and ((!opts.international and opts.mode != .sdf) or opts.preset != null)) return error.InvalidArguments;
        return opts;
    }
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const usage =
        "usage: zig build text-stress -- [--bench | --video FILE.mp4 | --shots DIR | --parity DIR] " ++
        "[--standard | --dense] [--sdf | --bitmap] [--uncached] [--paint | --intl] [--no-vsync] [--no-paint-table] [--rich-percent 0..100] [--font MONOSPACE.ttf]\n";
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        std.debug.print("{s}", .{usage});
        return;
    }
    const opts = Options.parse(args[1..]) catch |err| {
        std.debug.print("{s}", .{usage});
        return err;
    };
    if (opts.international) try intl.checkDesktopFonts(init.io);
    try metrics.Memory.install();
    const fonts = try workload.Fonts.detect(init.io, opts.font);
    if (fonts.count == 0) {
        std.debug.print("Using bundled Noto Sans; rainbow diagonals are approximate with proportional glyphs.\n", .{});
    } else std.debug.print("Monospace: {s}\n", .{fonts.files[0].path});
    if (opts.action == .window) {
        if (opts.no_vsync and !sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_MAIN_CALLBACK_RATE, "0", sdl.SDL_HINT_OVERRIDE))
            return error.UncappedCallbacksUnavailable;
        window_options = .{ .init = init, .opts = opts, .fonts = fonts };
        const argv = try a.allocSentinel([*c]u8, args.len, null);
        for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
        const rc = host.app.Callbacks(Window).run(@intCast(argv.len), argv.ptr);
        if (rc != 0) return error.WindowFailed;
        return;
    }
    runOffscreen(init, opts, &fonts) catch |err| {
        std.debug.print("text-stress: {s}: {s}\n", .{ @errorName(err), sdl.SDL_GetError() });
        return err;
    };
}

var window_options: struct { init: std.process.Init, opts: Options, fonts: workload.Fonts } = undefined;

const Window = struct {
    pub const config: host.app.Config = .{ .title = "GabKit text stress", .width = 450, .height = 900 };

    runner: Runner,
    phase_start: u64,
    phase_index: usize,
    frame_index: usize,
    skip: bool,

    pub fn init(w: *Window, ctx: *host.app.Context, _: [][*c]u8) !void {
        const opts = window_options.opts;
        try setPresentMode(ctx, opts.no_vsync);
        try w.runner.init(window_options.init.gpa, window_options.init.io, ctx.device, &window_options.fonts, opts.preset orelse .standard, opts.mode, opts.share, opts.international, .desktop);
        errdefer w.runner.deinit();
        w.runner.paint_table = opts.paint_table;
        w.phase_index = 0;
        w.skip = false;
        try w.start(ctx.window);
    }

    fn setPresentMode(ctx: *const host.app.Context, no_vsync: bool) !void {
        const device = ctx.device.handle;
        const window = ctx.window;
        const sdr = sdl.SDL_GPU_SWAPCHAINCOMPOSITION_SDR;
        if (!no_vsync) {
            if (!sdl.SDL_SetGPUSwapchainParameters(device, window, sdr, sdl.SDL_GPU_PRESENTMODE_VSYNC))
                return error.VsyncUnavailable;
            host.gpu.gpu_clock.noteGamePresent(sdl.SDL_GPU_PRESENTMODE_VSYNC, sdr);
            return;
        }
        const choices = .{
            .{ sdl.SDL_GPU_PRESENTMODE_IMMEDIATE, "immediate" },
            .{ sdl.SDL_GPU_PRESENTMODE_MAILBOX, "mailbox" },
        };
        inline for (choices) |choice| {
            if (sdl.SDL_WindowSupportsGPUPresentMode(device, window, choice[0]) and
                sdl.SDL_SetGPUSwapchainParameters(device, window, sdr, choice[0]))
            {
                std.debug.print("Present mode: {s}\n", .{choice[1]});
                host.gpu.gpu_clock.noteGamePresent(choice[0], sdr);
                return;
            }
        }
        std.debug.print("--no-vsync requires immediate or mailbox presentation.\n", .{});
        return error.NoVsyncUnavailable;
    }

    fn start(w: *Window, window: *sdl.SDL_Window) !void {
        try w.runner.start(window_options.opts.selectedPhases()[w.phase_index]);
        _ = sdl.SDL_SetWindowTitle(window, w.runner.phase.name());
        w.phase_start = sdl.SDL_GetTicksNS();
        w.frame_index = 0;
    }

    pub fn event(w: *Window, ctx: *host.app.Context, e: host.app.Event) !void {
        switch (e) {
            .pointer_up => |p| {
                if (p.type == .tap) w.skip = true;
            },
            .back => ctx.stop = true,
            .sdl => |ev| {
                if (ev.type == sdl.SDL_EVENT_KEY_DOWN and !ev.key.repeat) {
                    if (ev.key.key == sdl.SDLK_ESCAPE) ctx.stop = true;
                    if (ev.key.key == sdl.SDLK_SPACE) w.skip = true;
                }
            },
            .foreground => try w.start(ctx.window),
            else => {},
        }
    }

    pub fn tick(_: *Window, _: *host.app.Context, _: f32) !void {}

    pub fn frame(w: *Window, ctx: *host.app.Context, _: f32) !void {
        var now = sdl.SDL_GetTicksNS();
        if (w.skip or now - w.phase_start >= workload.phase_seconds * std.time.ns_per_s) {
            w.skip = false;
            w.phase_index = (w.phase_index + 1) % window_options.opts.selectedPhases().len;
            try w.start(ctx.window);
            now = sdl.SDL_GetTicksNS();
        }
        const screen = w.runner.scene.activeScreen(w.runner.phase);
        screen.view = ctx.metrics.apply(&screen.runtime);
        if (w.runner.panel) |*panel| panel.screen.view = ctx.metrics.apply(&panel.screen.runtime);
        const animation_frame: usize = @intCast((now - w.phase_start) * fps / std.time.ns_per_s);
        _ = w.runner.frame(.{ .window = ctx.window }, animation_frame, now, w.frame_index >= warm_frames, window_options.opts.no_vsync) catch |err| {
            if (err == error.SwapchainUnavailable) return;
            return err;
        };
        w.frame_index += 1;
    }

    pub fn quit(w: *Window, _: *host.app.Context) void {
        w.runner.deinit();
    }
};

fn runOffscreen(init: std.process.Init, opts: Options, fonts: *const workload.Fonts) !void {
    const high_load = opts.action == .bench and printLoad(init.io);
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    defer sdl.SDL_Quit();
    var device = try gpu.Device.init();
    defer device.deinit();
    std.debug.print("GPU: {s}\n", .{device.name()});

    var target = try gpu.Offscreen.init(device, workload.width, workload.height);
    defer target.deinit();
    switch (opts.action) {
        .bench => {
            for (presets) |preset| {
                if (opts.preset) |selected| if (preset != selected) continue;
                var r: Runner = undefined;
                try r.init(init.gpa, init.io, device, fonts, preset, opts.mode, opts.share, opts.international, .none);
                defer r.deinit();
                r.cache_geometry = opts.cache_geometry;
                r.profile_drawer = true;
                r.paint_table = opts.paint_table;
                try bench(&r, target, high_load, opts.selectedPhases());
            }
        },
        .video => |path| try video(init, device, &target, fonts, opts, path),
        .shots => |path| {
            var r: Runner = undefined;
            try r.init(init.gpa, init.io, device, fonts, opts.preset orelse .standard, opts.mode, opts.share, opts.international, .desktop);
            defer r.deinit();
            try shots(init, device, &r, &target, path);
        },
        .parity => |dir| {
            var r: Runner = undefined;
            try r.init(init.gpa, init.io, device, fonts, opts.preset orelse .standard, opts.mode, opts.share, opts.international, .none);
            defer r.deinit();
            try paintParity(init, &r, &target, dir);
        },
        .window => unreachable,
    }
}

fn paintParity(init: std.process.Init, r: *Runner, target: *gpu.Offscreen, dir: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(init.io, dir);
    const pixels = @as(usize, target.width) * target.height;
    const cpu = try init.gpa.alloc(u8, pixels * 4);
    defer init.gpa.free(cpu);
    const table = try init.gpa.alloc(u8, pixels * 4);
    defer init.gpa.free(table);
    for (workload.paint_phases) |phase| {
        const offsets: []const f32 = if (phase == .scroll or phase == .slide) &.{ 0, 0.375 } else &.{0};
        for (offsets) |fraction| {
            const kind = if (fraction == 0) "whole" else "fractional";
            r.paint_table = true;
            try r.start(phase);
            for (0..4) |_| _ = try r.offscreenSample(target.*, null);
            try r.scene.updatePaint(phase, 13, fraction);
            const sample = try r.offscreenSample(target.*, null);
            switch (phase) {
                .scroll, .slide, .fade, .tint, .clipped_fade, .scrolled_fade, .clipped_rows => {
                    if (sample.vertex_bytes != 0 or sample.paint_bytes == 0 or sample.rebuilds != 0 or sample.patches != 0)
                        return error.PaintParityRebuiltGeometry;
                },
                .scroll_timer, .parked_timer, .hidden_tween, .button_pulse => {
                    if (sample.rebuilds != 0) return error.PaintParityRebuiltGeometry;
                },
                else => unreachable,
            }
            try target.readRgba(table);
            try writeParityPng(init, target, dir, phase, kind, "table", r.mode);

            r.paint_table = false;
            _ = try r.offscreenSample(target.*, null);
            try target.readRgba(cpu);
            try writeParityPng(init, target, dir, phase, kind, "cpu", r.mode);
            var ae: usize = 0;
            for (0..pixels) |i| {
                ae += @intFromBool(!std.mem.eql(u8, cpu[i * 4 ..][0..4], table[i * 4 ..][0..4]));
            }
            std.debug.print("{s} / {s} / {s}: AE {d}\n", .{ phase.name(), @tagName(r.mode), kind, ae });
            if (fraction == 0 and ae != 0) return error.WholePixelParity;
        }
    }
}

fn writeParityPng(init: std.process.Init, target: *gpu.Offscreen, dir: []const u8, phase: Phase, kind: []const u8, path: []const u8, mode: ui.text_api.GlyphMode) !void {
    const a = init.arena.allocator();
    const name = try std.fmt.allocPrint(a, "{s}-{s}-{s}-{s}.png", .{ @tagName(phase), @tagName(mode), kind, path });
    try target.writePng(init.gpa, try std.fs.path.joinZ(a, &.{ dir, name }));
}

fn printLoad(io: std.Io) bool {
    var buffer: [128]u8 = undefined;
    const load = std.Io.Dir.cwd().readFile(io, "/proc/loadavg", &buffer) catch {
        std.debug.print("load average: unavailable\n", .{});
        return false;
    };
    var fields = std.mem.tokenizeAny(u8, load, " \t\n");
    const minute = fields.next() orelse "?";
    std.debug.print("load average: {s}, {s}, {s}\n", .{ minute, fields.next() orelse "?", fields.next() orelse "?" });
    return (std.fmt.parseFloat(f64, minute) catch 0) > 2;
}

fn bench(r: *Runner, target: gpu.Offscreen, high_load: bool, selected: []const Phase) !void {
    if (selected[0].usesIntl()) {
        std.debug.print("\n{s} / {s}, {d} warm-up and {d} measured frames per phase, 25% paragraph churn\n", .{
            @tagName(r.scene.preset), @tagName(r.mode), measured_frames, measured_frames,
        });
    } else std.debug.print(
        "\n{s} / {s}, {d} measured frames per phase, {d}% random rich\n" ++
            "Warm-up: {d} frames for standard phases, {d} for rich text, rainbow and scroll.\n",
        .{ @tagName(r.scene.preset), @tagName(r.mode), measured_frames, r.scene.share, warm_frames, measured_frames },
    );
    std.debug.print(
        "Times in ms, median / p95 / max. Linux uses app-thread CPU time for CPU columns.\n" ++
            "Uploads count atlas rectangles; allocations are calls / requested growth bytes.\n",
        .{},
    );
    if (high_load) std.debug.print("WARNING: 1-minute load average above 2 at start; timings may be noisy.\n", .{});
    std.debug.print("{s}\n{s}\n", .{ metrics.tableHeader("Frame, no vsync"), metrics.table_separator });
    if (!selected[0].usesIntl()) std.debug.print("Paint table {s}\n", .{if (r.paint_table) "enabled" else "disabled"});
    var profiles: [phases.len][256]u8 = undefined;
    var uploads: [phases.len][256]u8 = undefined;
    var wrap_details: [workload.intl_phases.len][256]u8 = undefined;
    for (selected, profiles[0..selected.len], uploads[0..selected.len], 0..) |phase, *profile, *upload, phase_index| {
        try preparePhase(r, target, phase);
        var timing: [measured_frames]metrics.Times = undefined;
        var totals: metrics.Totals = .{};
        var min_width = std.math.inf(f32);
        var max_width: f32 = 0;
        var min_lines: usize = std.math.maxInt(usize);
        var max_lines: usize = 0;
        const before = r.engine.stats();
        for (&timing, 0..) |*times, i| {
            const sample = try r.offscreenSample(target, i);
            times.* = sample.times;
            totals.add(sample);
            try verifyRewrap(r, sample);
            if (phase.usesIntl()) {
                min_width = @min(min_width, sample.wrap_width);
                max_width = @max(max_width, sample.wrap_width);
                min_lines = @min(min_lines, sample.line_count);
                max_lines = @max(max_lines, sample.line_count);
            }
            if (phase == .rainbow and sample.shape_calls != r.scene.nodes.len - 1) return error.RainbowDidNotRelayout;
            if (phase == .rich_text and sample.shape_calls != r.scene.richRows()) return error.RichRowsDidNotRelayout;
        }
        var scratch: [measured_frames]u64 = undefined;
        var row: [512]u8 = undefined;
        const line = try totals.format(&row, phase.name(), metrics.summarize(&timing, &scratch));
        std.debug.print("{s}\n", .{line});
        _ = try metrics.formatProfile(profile, phase.name(), &timing, &scratch);
        _ = try totals.formatPaint(upload, phase.name());
        if (phase.usesIntl()) {
            const after = r.engine.stats();
            _ = try std.fmt.bufPrintSentinel(&wrap_details[phase_index], "{s} | width {d:.1}-{d:.1} px | lines {d}-{d} | new atlas pages {d} | evictions {d} | word-cache hits/misses {d}/{d}", .{
                phase.name(),                                                                               min_width,                          max_width,                              min_lines,                                  max_lines,
                (after.atlas_bytes - before.atlas_bytes) / (@as(usize, atlas.page_size) * atlas.page_size), after.evictions - before.evictions, after.shaped_hits - before.shaped_hits, after.shaped_misses - before.shaped_misses,
            }, 0);
        }
        if (phase == .colour and (totals.shape_calls != 0 or totals.uploads != 0)) return error.ColourChangedLayout;
    }
    if (selected[0].usesIntl()) for (wrap_details[0..selected.len]) |*detail| {
        std.debug.print("{s}\n", .{std.mem.sliceTo(detail, 0)});
    };
    for (profiles[0..selected.len], uploads[0..selected.len]) |*profile, *upload| {
        std.debug.print("{s}\n{s}\n", .{ std.mem.sliceTo(profile, 0), std.mem.sliceTo(upload, 0) });
    }
}

fn verifyRewrap(r: *const Runner, sample: Sample) !void {
    if (r.phase.usesIntl() and (sample.shape_calls < r.scene.international.?.count or sample.line_count == 0))
        return error.IntlDidNotRelayout;
}

fn preparePhase(r: *Runner, target: gpu.Offscreen, phase: Phase) !void {
    try r.start(phase);
    // Warm the width cycle and churn machinery. The Han cursor continues into measurement.
    const count: usize = if (phase == .rich_text or phase == .rainbow or phase.scrolls() or phase.usesIntl()) measured_frames else warm_frames;
    for (0..count) |i| _ = try r.offscreenSample(target, i);
    try r.start(phase);
    for (0..3) |_| _ = try r.offscreenSample(target, null);
}

fn video(init: std.process.Init, device: gpu.Device, target: *gpu.Offscreen, fonts: *const workload.Fonts, opts: Options, path: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(init.io, parent);
    const selected = if (opts.international) workload.intl_phases else workload.original_phases;
    const frames: usize = if (opts.international) workload.intl_video_frames else measured_frames;
    const samples = try init.gpa.alloc(Sample, presets.len * selected.len * frames);
    defer init.gpa.free(samples);
    std.debug.print("Measuring video frames without capture\n", .{});
    try videoPass(init, device, target.*, fonts, opts, selected, frames, samples, null);

    const discord = try std.fmt.allocPrint(init.arena.allocator(), "{s}-discord.mp4", .{path[0 .. path.len - ".mp4".len]});
    const full_output = try std.fmt.allocPrint(init.arena.allocator(), "file:{s}", .{path});
    const small_output = try std.fmt.allocPrint(init.arena.allocator(), "file:{s}", .{discord});
    var encoder = try std.process.spawn(init.io, .{
        .argv = &.{
            "ffmpeg",          "-hide_banner",                                        "-loglevel",     "warning",    "-nostdin",                "-y",
            "-f",              "rawvideo",                                            "-pixel_format", "rgba",       "-video_size",             "1080x2160",
            "-framerate",      "60",                                                  "-i",            "pipe:0",     "-filter_complex_threads", "2",
            "-filter_complex", "split=2[full][small];[small]scale=540:1080[discord]", "-map",          "[full]",     "-c:v",                    "libx264",
            "-threads",        "4",                                                   "-preset",       "veryfast",   "-crf",                    "20",
            "-pix_fmt",        "yuv420p",                                             "-movflags",     "+faststart", full_output,               "-map",
            "[discord]",       "-c:v",                                                "libx264",       "-threads",   "2",                       "-preset",
            "veryfast",        "-crf",                                                "23",            "-maxrate",   "1700k",                   "-bufsize",
            "800k",            "-pix_fmt",                                            "yuv420p",       "-movflags",  "+faststart",              small_output,
        },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .inherit,
    });
    defer encoder.kill(init.io);
    const rgba = try init.gpa.alloc(u8, workload.width * workload.height * 4);
    defer init.gpa.free(rgba);
    var output = try gpu.Offscreen.init(device, workload.width, workload.height);
    defer output.deinit();
    var panel_engine = try host.text.Engine.init(init.gpa, init.io, .{ .atlas = atlas });
    defer panel_engine.deinit();
    var panel = try Panel.init(init.gpa, &panel_engine, fonts, opts.mode, null, opts.international);
    defer panel.deinit();
    var panel_drawer = try gpu.Drawer.init(init.gpa, device, .{});
    defer panel_drawer.deinit();
    var capture: VideoCapture = .{
        .output = &output,
        .engine = &panel_engine,
        .panel = &panel,
        .drawer = &panel_drawer,
        .pipe = encoder.stdin.?,
        .rgba = rgba,
    };
    std.debug.print("Capturing video frames\n", .{});
    try videoPass(init, device, target.*, fonts, opts, selected, frames, samples, &capture);
    try finishEncoder(init.io, &encoder);
    if ((try cwd.statFile(init.io, discord, .{})).size >= 10_000_000) return error.DiscordFileTooLarge;
    std.debug.print("Wrote {s} and {s}\n", .{ path, discord });
}

const VideoCapture = struct {
    output: *gpu.Offscreen,
    engine: *host.text.Engine,
    panel: *Panel,
    drawer: *gpu.Drawer,
    pipe: std.Io.File,
    rgba: []u8,

    fn write(capture: *VideoCapture, io: std.Io, scene: gpu.Offscreen, r: *const Runner, stamp: u64) !void {
        const overlay = try capture.panel.collect(r, stamp, true, .video);
        const rect: ui.draw.Rect = .{ .x = 0, .y = 0, .w = workload.width, .h = workload.height };
        const layers = [_]gpu.Layer{
            .{ .world = &.{
                .{ .sprite = .{
                    .texture = scene.asTexture(),
                    .src = rect,
                    .dst = rect,
                    .tint = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
                    .blend = .replace,
                } },
                capture.panel.backdrop,
            } },
            .{ .ui = .{ .commands = overlay } },
        };
        _ = try capture.drawer.render(capture.output.*, .{ .layers = &layers, .text = .capture(capture.engine.apiEngine()) });
        try capture.output.readRgba(capture.rgba);
        try capture.pipe.writeStreamingAll(io, capture.rgba);
    }
};

fn videoPass(init: std.process.Init, device: gpu.Device, target: gpu.Offscreen, fonts: *const workload.Fonts, opts: Options, selected: []const Phase, frames: usize, samples: []Sample, capture: ?*VideoCapture) !void {
    var next: usize = 0;
    for (presets) |preset| {
        var r: Runner = undefined;
        try r.init(init.gpa, init.io, device, fonts, preset, opts.mode, opts.share, opts.international, .none);
        defer r.deinit();
        for (selected) |phase| {
            std.debug.print("{s} / {s}\n", .{ @tagName(preset), phase.name() });
            try preparePhase(&r, target, phase);
            for (samples[next..][0..frames], 0..) |*stored, i| {
                if (capture) |output| {
                    const rendered = try r.frame(.{ .offscreen = target }, i, 0, false, false);
                    if (!stored.matchesScene(rendered)) {
                        std.debug.print("Video replay differs at {s} / {s}, frame {d}\n", .{ @tagName(preset), phase.name(), i });
                        return error.VideoReplayMismatch;
                    }
                    const stamp = i * std.time.ns_per_s / fps;
                    r.record(stored.*, stamp, true);
                    try output.write(init.io, target, &r, stamp);
                } else {
                    stored.* = try r.offscreenSample(target, i);
                    try verifyRewrap(&r, stored.*);
                }
            }
            next += frames;
        }
    }
}

fn shots(init: std.process.Init, device: gpu.Device, r: *Runner, target: *gpu.Offscreen, dir: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(init.io, dir);
    const a = init.arena.allocator();
    for (workload.original_phases) |phase| {
        try r.start(phase);
        for (0..warm_frames + 1) |i| {
            _ = try r.frame(.{ .offscreen = target.* }, i, i * std.time.ns_per_s / fps, i >= warm_frames, true);
        }
        const path = try std.fs.path.joinZ(a, &.{ dir, switch (phase) {
            .fill => "fill.png",
            .colour => "random-colour.png",
            .rich_text => "random-rich-text.png",
            .rainbow => "rainbow.png",
            else => unreachable,
        } });
        try target.writePng(init.gpa, path);
    }

    const path = try std.fs.path.join(a, &.{ dir, "rainbow.gif" });
    var encoder = try std.process.spawn(init.io, .{
        .argv = &.{
            "magick", "-limit", "thread", "4",                     "-size", "540x1080", "-depth",  "8",
            "rgba:-", "-set",   "delay",  "%[fx:mod(t,3)==2?4:3]", "-loop", "0",        "-layers", "Optimize",
            path,
        },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .inherit,
    });
    defer encoder.kill(init.io);
    // Render the animated preview at half resolution to avoid staging full-size frames for ImageMagick.
    var half = try gpu.Offscreen.init(device, workload.width / 2, workload.height / 2);
    defer half.deinit();
    const rgba = try init.gpa.alloc(u8, half.width * half.height * 4);
    defer init.gpa.free(rgba);
    const pixels = [2]f32{ workload.width / 2, workload.height / 2 };
    r.scene.screen.setCanvas(pixels, null);
    r.panel.?.screen.setCanvas(pixels, null);
    try r.start(.rainbow);
    for (0..2 * fps) |i| {
        _ = try r.frame(.{ .offscreen = half }, i, i * std.time.ns_per_s / fps, i >= warm_frames, true);
        if (i % 2 != 0) continue;
        try half.readRgba(rgba);
        try encoder.stdin.?.writeStreamingAll(init.io, rgba);
    }
    try finishEncoder(init.io, &encoder);
    std.debug.print("Wrote four PNGs and {s}\n", .{path});
}

fn finishEncoder(io: std.Io, child: *std.process.Child) !void {
    child.stdin.?.close(io);
    child.stdin = null;
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return error.EncoderFailed;
}
