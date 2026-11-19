const std = @import("std");
const host = @import("gk_host");
const workload = @import("text-stress-scene.zig");
const metrics = @import("text-stress-metrics.zig");
const sdl = host.sdl;
const gpu = host.gpu;
const ui = host.ui;
const Phase = workload.Phase;
const Preset = workload.Preset;

const warm_frames = 60;
const measured_frames = workload.phase_frames;
const presets = std.enums.values(Preset);
const fps = workload.fps;
const phases = std.enums.values(Phase);
const dark: ui.draw.Color = .{ .r = 9, .g = 17, .b = 28, .a = 255 };
const atlas: host.text.AtlasConfig = .{};

const Options = struct {
    action: union(enum) {
        window,
        bench,
        video: []const u8,
        shots: []const u8,
    } = .window,
    preset: ?Preset = null,
    mode: ui.text_api.GlyphMode = .sdf,
    share: u8 = 25,
    font: ?[]const u8 = null,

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
                } else return error.InvalidArguments;
            }
        }
        if (opts.action == .video and (opts.mode != .sdf or opts.preset != null)) return error.InvalidArguments;
        return opts;
    }
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const usage =
        "usage: zig build text-stress -- [--bench | --video FILE.mp4 | --shots DIR] " ++
        "[--standard | --dense] [--sdf | --bitmap] [--rich-percent 0..100] [--font MONOSPACE.ttf]\n";
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        std.debug.print("{s}", .{usage});
        return;
    }
    const opts = Options.parse(args[1..]) catch |err| {
        std.debug.print("{s}", .{usage});
        return err;
    };
    try metrics.Memory.install();
    const fonts = try workload.Fonts.detect(init.io, opts.font);
    if (fonts.count == 0) {
        std.debug.print("Using bundled Noto Sans; rainbow diagonals are approximate with proportional glyphs.\n", .{});
    } else std.debug.print("Monospace: {s}\n", .{fonts.files[0].path});
    if (opts.action == .window) {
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

const Target = union(enum) { offscreen: gpu.Offscreen, window: *sdl.SDL_Window };
const PanelSource = enum { window, shots, video };

const Sample = struct {
    times: metrics.Times,
    glyphs: usize,
    draw_calls: usize,
    shape_calls: usize,
    uploads: usize,
    upload_bytes: usize,
    pages: usize,
    allocations: [4]metrics.Allocation,

    fn matchesScene(sample: Sample, replay: Sample) bool {
        return sample.glyphs == replay.glyphs and sample.draw_calls == replay.draw_calls and
            sample.shape_calls == replay.shape_calls and sample.uploads == replay.uploads and
            sample.upload_bytes == replay.upload_bytes and sample.pages == replay.pages;
    }
};

const Runner = struct {
    ui_count: std.testing.FailingAllocator,
    text_count: std.testing.FailingAllocator,
    drawer_count: std.testing.FailingAllocator,
    engine: host.text.Engine,
    timer: metrics.TextTimer,
    scene: workload.Scene,
    drawer: gpu.Drawer,
    panel: ?Panel,
    mode: ui.text_api.GlyphMode,
    device_name: []const u8,
    phase: Phase = .fill,
    history: [512]Timed = undefined,
    head: usize = 0,
    history_len: usize = 0,
    latest: ?Sample = null,
    accumulated: [4]metrics.Allocation = @splat(.{}),

    const Timed = struct { times: metrics.Times, stamp: u64 };

    fn init(r: *Runner, init_args: std.process.Init, device: gpu.Device, fonts: *const workload.Fonts, preset: Preset, mode: ui.text_api.GlyphMode, share: u8, show_panel: bool) !void {
        const a = init_args.gpa;
        r.* = .{
            .ui_count = .init(a, .{}),
            .text_count = .init(a, .{}),
            .drawer_count = .init(a, .{}),
            .engine = undefined,
            .timer = undefined,
            .scene = undefined,
            .drawer = undefined,
            .panel = null,
            .mode = mode,
            .device_name = panelDeviceName(device),
        };
        r.engine = try .init(r.text_count.allocator(), init_args.io, .{ .atlas = atlas });
        errdefer r.engine.deinit();
        r.timer = .{ .engine = r.engine.apiEngine() };
        r.scene = try .init(a, r.ui_count.allocator(), &r.engine, r.timer.apiEngine(), fonts, preset, mode, share);
        errdefer r.scene.deinit();
        r.drawer = try .init(r.drawer_count.allocator(), device, .{});
        errdefer r.drawer.deinit();
        if (show_panel) r.panel = try .init(a, &r.engine, fonts, mode);
    }

    fn deinit(r: *Runner) void {
        if (r.panel) |*panel| panel.deinit();
        r.drawer.deinit();
        r.scene.deinit();
        r.engine.deinit();
    }

    fn start(r: *Runner, phase: Phase) !void {
        try r.scene.reset(phase);
        r.phase = phase;
        r.history_len = 0;
        r.head = 0;
        r.latest = null;
        r.accumulated = @splat(.{});
        if (r.panel != null) std.debug.print("{s} / {s}\n", .{ @tagName(r.scene.preset), phase.name() });
    }

    fn allocations(r: *const Runner) [4]metrics.Allocation {
        return .{ .read(&r.ui_count), .read(&r.text_count), .read(&r.drawer_count), metrics.Memory.read() };
    }

    fn frame(r: *Runner, target: Target, index: ?usize, stamp: u64, warmed: bool) !Sample {
        const overlay = if (r.panel) |*panel| try panel.collect(r, stamp, warmed, if (target == .window) .window else .shots) else null;
        const before = r.allocations();
        r.timer.ns = 0;
        r.timer.calls = 0;
        const start_ns = sdl.SDL_GetTicksNS();
        if (index) |frame_index| try r.scene.update(r.phase, frame_index);
        const screen = &r.scene.screen;
        _ = try ui.layout.ensure(&screen.runtime, screen.view);
        const layout_ns = sdl.SDL_GetTicksNS();
        const shape_in_layout = r.timer.ns;
        const commands = (try screen.cache.get(&screen.runtime)).list.commands;
        const emit_ns = sdl.SDL_GetTicksNS();
        const layers = [_]gpu.Layer{
            .{ .ui = .{ .commands = commands } },
            .{ .world = if (r.panel) |*panel| &.{panel.backdrop} else &.{} },
            .{ .ui = .{ .commands = overlay orelse &.{} } },
        };
        const frame_data: gpu.Frame = .{ .layers = &layers, .text = .capture(r.timer.apiEngine()), .clear = dark };
        const stats = switch (target) {
            .offscreen => |offscreen| try r.drawer.render(offscreen, frame_data),
            .window => |window| try r.drawer.present(window, frame_data),
        };
        const end_ns = sdl.SDL_GetTicksNS();
        const after = r.allocations();

        const uploads = frame_data.text.?.uploads;
        var bytes: usize = 0;
        for (uploads) |upload| bytes += upload.pixels.len;
        const sample: Sample = .{
            .times = .{
                .total = end_ns - start_ns,
                .layout = layout_ns - start_ns - shape_in_layout,
                .shaping = r.timer.ns,
                .emit = emit_ns - layout_ns - (r.timer.ns - shape_in_layout),
                .drawer = end_ns - emit_ns,
            },
            .glyphs = commands.len, // This screen emits only glyph commands.
            .draw_calls = stats.draws,
            .shape_calls = r.timer.calls,
            .uploads = uploads.len,
            .upload_bytes = bytes,
            .pages = r.engine.stats().atlas_bytes / (@as(usize, atlas.page_size) * atlas.page_size),
            .allocations = allocationDelta(before, after),
        };
        if (r.panel != null) r.record(sample, stamp, warmed);
        return sample;
    }

    fn record(r: *Runner, sample: Sample, stamp: u64, warmed: bool) void {
        r.history[r.head] = .{ .times = sample.times, .stamp = stamp };
        r.head = (r.head + 1) % r.history.len;
        r.history_len = @min(r.history_len + 1, r.history.len);
        r.latest = sample;
        if (warmed) addAllocations(&r.accumulated, sample.allocations);
    }

    fn preparePhase(r: *Runner, target: gpu.Offscreen, phase: Phase) !void {
        try r.start(phase);
        // Exercise every rich frame, including the late shaped-word cache entries, before replaying it.
        const count: usize = switch (phase) {
            .fill, .colour => warm_frames,
            .rich_text, .rainbow => measured_frames,
        };
        for (0..count) |i| _ = try r.offscreenSample(target, i);
        try r.start(phase);
        // Resolve the reset's plain rows before timing the first animated update.
        _ = try r.offscreenSample(target, null);
    }

    fn offscreenSample(r: *Runner, target: gpu.Offscreen, index: ?usize) !Sample {
        const sample = try r.frame(.{ .offscreen = target }, index, 0, false);
        try r.drawer.wait();
        return sample;
    }
};

fn panelDeviceName(device: gpu.Device) []const u8 {
    const name = std.mem.span(device.name());
    return if (std.mem.indexOf(u8, name, "llvmpipe") != null) "lavapipe" else name;
}

fn allocationDelta(before: [4]metrics.Allocation, after: [4]metrics.Allocation) [4]metrics.Allocation {
    var result: [4]metrics.Allocation = undefined;
    for (&result, before, after) |*delta, b, a| delta.* = .{ .calls = a.calls - b.calls, .bytes = a.bytes - b.bytes };
    return result;
}

fn addAllocations(out: *[4]metrics.Allocation, values: [4]metrics.Allocation) void {
    for (out, values) |*total, value| {
        total.calls += value.calls;
        total.bytes += value.bytes;
    }
}

const Panel = struct {
    screen: ui.Screen,
    nodes: *[12]ui.uib.Node,
    backdrop: gpu.World,

    fn init(a: std.mem.Allocator, engine: *host.text.Engine, fonts: *const workload.Fonts, mode: ui.text_api.GlyphMode) !Panel {
        const label_names = [_][]const u8{ "Title", "Activity", "Total", "Layout", "Shaping", "Emit", "Drawer", "Atlas", "Allocations", "AllocBytes", "Footer" };
        _ = try engine.addStyle(.{ .name = "panel", .fonts = fonts.chain(), .size = 25, .mode = mode });
        _ = try engine.addStyle(.{ .name = "panel-title", .fonts = fonts.chain(), .size = 33, .mode = mode });
        const nodes = try a.create([label_names.len + 1]ui.uib.Node);
        errdefer a.destroy(nodes);
        nodes[0] = workload.root(nodes.len);
        var y: f32 = 1757;
        for (label_names, nodes[1..], 1..) |name, *node, index| {
            const title = index == 1;
            const pitch: f32 = if (title) 46 else 33;
            const tint = if (title) "#91E3FF" else if (index == label_names.len) "#AAC1D2" else "#F3F8FF";
            node.* = workload.label(index, name, if (title) "panel-title" else "panel", "", tint, 42, y, pitch);
            y += pitch;
        }
        return .{
            .screen = try workload.makeScreen(a, engine.apiEngine(), nodes),
            .nodes = nodes,
            .backdrop = .{ .solid = .{ .dst = undefined, .tint = .{ .r = 12, .g = 24, .b = 41, .a = 249 } } },
        };
    }

    fn deinit(panel: *Panel) void {
        const a = panel.screen.runtime.a;
        panel.screen.deinit();
        a.destroy(panel.nodes);
    }

    fn collect(panel: *Panel, r: *const Runner, stamp: u64, warmed: bool, source: PanelSource) ![]const ui.draw.Command {
        var samples: [512]metrics.Times = undefined;
        var count: usize = 0;
        var oldest = stamp;
        for (0..r.history_len) |i| {
            const index = (r.head + r.history.len - 1 - i) % r.history.len;
            const entry = r.history[index];
            if (stamp - entry.stamp >= std.time.ns_per_s) break;
            samples[count] = entry.times;
            oldest = entry.stamp;
            count += 1;
        }
        var scratch: [512]u64 = undefined;
        const q = metrics.summarize(samples[0..count], &scratch);
        const cpu_fps = if (q[0].median > 0) 1000 / q[0].median else 0;
        const display_fps = if (stamp == oldest) 0 else @as(f64, @floatFromInt(count)) * 1000 / metrics.ms(stamp - oldest);
        const stats = r.latest;
        try panel.line(1, "{s} / {s} / {s}", .{ r.phase.name(), @tagName(r.scene.preset), @tagName(r.mode) });
        try panel.line(2, "{d} glyphs  |  {d} draws  |  {d:.0} {s} fps", .{
            if (stats) |s| s.glyphs else 0,                  if (stats) |s| s.draw_calls else 0,
            if (source == .window) display_fps else cpu_fps, if (source == .window) "display" else "CPU equivalent",
        });
        const labels = [_][]const u8{ "CPU frame", "Update + layout", "Text shaping", "Emit", "Drawer" };
        for (labels, q, 3..) |name, quantile, index|
            try panel.line(index, "{s: <16} {d: >7.3} ms median  {d: >7.3} ms p95", .{ name, quantile.median, quantile.p95 });
        try panel.line(8, "Atlas {d} pg  |  Uploads {d} / {d} B per frame", .{
            if (stats) |s| s.pages else 0, if (stats) |s| s.uploads else 0, if (stats) |s| s.upload_bytes else 0,
        });
        if (warmed) {
            const a = r.accumulated;
            try panel.line(9, "Alloc calls  UI {d}  Text {d}  Draw {d}  SDL {d}", .{ a[0].calls, a[1].calls, a[2].calls, a[3].calls });
            try panel.line(10, "Alloc bytes  UI {d}  Text {d}  Draw {d}  SDL {d}", .{ a[0].bytes, a[1].bytes, a[2].bytes, a[3].bytes });
        } else {
            try panel.line(9, "Allocations since warm-up", .{});
            try panel.line(10, "Warming up", .{});
        }
        switch (source) {
            .window => try panel.line(11, "Space / tap to advance     Esc to quit", .{}),
            .shots => try panel.line(11, "CPU time measured before readback / {s}", .{r.device_name}),
            .video => try panel.line(11, "CPU time measured in an uncaptured pass / {s}", .{r.device_name}),
        }
        const collected = try panel.screen.collect();
        const scaled = panel.screen.runtime.scale;
        const origin = ui.layout.origin(&panel.screen.runtime);
        panel.backdrop.solid.dst = .{
            .x = origin[0] + 24 * scaled,
            .y = origin[1] + 1741 * scaled,
            .w = 1032 * scaled,
            .h = 395 * scaled,
        };
        return collected.list.commands;
    }

    fn line(panel: *Panel, index: usize, comptime fmt: []const u8, args: anytype) !void {
        var buf: [256]u8 = undefined;
        const content = try std.fmt.bufPrint(&buf, fmt, args);
        const id = panel.screen.runtime.publicId(@intCast(index));
        try panel.screen.node(id).set(.text, .{ .literal = content });
    }
};

var window_options: struct { init: std.process.Init, opts: Options, fonts: workload.Fonts } = undefined;

const Window = struct {
    pub const config: host.app.Config = .{ .title = "GabKit text stress", .width = 450, .height = 900 };

    runner: Runner,
    phase_start: u64,
    phase_index: usize,
    frame_index: usize,
    skip: bool,

    pub fn init(w: *Window, ctx: *host.app.Context, _: [][*c]u8) !void {
        if (!sdl.SDL_SetGPUSwapchainParameters(ctx.device.handle, ctx.window, sdl.SDL_GPU_SWAPCHAINCOMPOSITION_SDR, sdl.SDL_GPU_PRESENTMODE_VSYNC))
            return error.VsyncUnavailable;
        const opts = window_options.opts;
        try w.runner.init(window_options.init, ctx.device, &window_options.fonts, opts.preset orelse .standard, opts.mode, opts.share, true);
        errdefer w.runner.deinit();
        w.phase_index = 0;
        w.skip = false;
        try w.start(ctx.window);
    }

    fn start(w: *Window, window: *sdl.SDL_Window) !void {
        try w.runner.start(phases[w.phase_index]);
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
            w.phase_index = (w.phase_index + 1) % phases.len;
            try w.start(ctx.window);
            now = sdl.SDL_GetTicksNS();
        }
        w.runner.scene.screen.view = ctx.metrics.apply(&w.runner.scene.screen.runtime);
        if (w.runner.panel) |*panel| panel.screen.view = ctx.metrics.apply(&panel.screen.runtime);
        const animation_frame: usize = @intCast((now - w.phase_start) * fps / std.time.ns_per_s);
        _ = w.runner.frame(.{ .window = ctx.window }, animation_frame, now, w.frame_index >= warm_frames) catch |err| {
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
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, "offscreen");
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
                try r.init(init, device, fonts, preset, opts.mode, opts.share, false);
                defer r.deinit();
                try bench(&r, target, high_load);
            }
        },
        .video => |path| try video(init, device, &target, fonts, opts, path),
        .shots => |path| {
            var r: Runner = undefined;
            try r.init(init, device, fonts, opts.preset orelse .standard, opts.mode, opts.share, true);
            defer r.deinit();
            try shots(init, device, &r, &target, path);
        },
        .window => unreachable,
    }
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

fn bench(r: *Runner, target: gpu.Offscreen, high_load: bool) !void {
    std.debug.print(
        "\n{s} / {s}, {d} measured frames per phase, {d}% random rich\n" ++
            "Warm-up: {d} frames for Fill and Random colour, {d} for each rich phase.\n" ++
            "CPU time in ms, median / p95 / max. Post-submit GPU waits are excluded.\n" ++
            "Uploads count atlas rectangles; allocations are calls / requested growth bytes.\n",
        .{ @tagName(r.scene.preset), @tagName(r.mode), measured_frames, r.scene.share, warm_frames, measured_frames },
    );
    if (high_load) std.debug.print("WARNING: 1-minute load average above 2 at start; timings may be noisy.\n", .{});
    std.debug.print(
        "| Phase | CPU frame | Update + layout | Shaping | Emit | Drawer | Glyph range | Max draws/frame | Layout calls | Uploads / bytes | Peak pages | UI alloc | Text alloc | Drawer alloc | SDL alloc |\n" ++
            "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |\n",
        .{},
    );
    for (phases) |phase| {
        try r.preparePhase(target, phase);
        var timing: [measured_frames]metrics.Times = undefined;
        var min_glyphs: usize = std.math.maxInt(usize);
        var max_glyphs: usize = 0;
        var max_draws: usize = 0;
        var shape_calls: usize = 0;
        var uploads: usize = 0;
        var upload_bytes: usize = 0;
        var pages: usize = 0;
        var allocs: [4]metrics.Allocation = @splat(.{});
        for (&timing, 0..) |*times, i| {
            const sample = try r.offscreenSample(target, i);
            times.* = sample.times;
            min_glyphs = @min(min_glyphs, sample.glyphs);
            max_glyphs = @max(max_glyphs, sample.glyphs);
            max_draws = @max(max_draws, sample.draw_calls);
            shape_calls += sample.shape_calls;
            uploads += sample.uploads;
            upload_bytes += sample.upload_bytes;
            pages = @max(pages, sample.pages);
            addAllocations(&allocs, sample.allocations);
            if (phase == .rainbow and sample.shape_calls != r.scene.nodes.len - 1) return error.RainbowDidNotRelayout;
            if (phase == .rich_text and sample.shape_calls != r.scene.richRows()) return error.RichRowsDidNotRelayout;
        }
        var scratch: [measured_frames]u64 = undefined;
        const q = metrics.summarize(&timing, &scratch);
        std.debug.print("| {s} |", .{phase.name()});
        for (q) |t| std.debug.print(" {d:.3}/{d:.3}/{d:.3} |", .{ t.median, t.p95, t.max });
        std.debug.print(" {d}-{d} | {d} | {d} | {d}/{d} | {d} |", .{ min_glyphs, max_glyphs, max_draws, shape_calls, uploads, upload_bytes, pages });
        for (allocs) |a| std.debug.print(" {d}/{d} |", .{ a.calls, a.bytes });
        std.debug.print("\n", .{});
        if (phase == .colour and (shape_calls != 0 or uploads != 0)) return error.ColourChangedLayout;
    }
}

fn video(init: std.process.Init, device: gpu.Device, target: *gpu.Offscreen, fonts: *const workload.Fonts, opts: Options, path: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(init.io, parent);
    const samples = try init.gpa.alloc(Sample, presets.len * phases.len * measured_frames);
    defer init.gpa.free(samples);
    std.debug.print("Measuring video frames without capture\n", .{});
    try videoPass(init, device, target.*, fonts, opts, samples, null);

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
    var panel = try Panel.init(init.gpa, &panel_engine, fonts, opts.mode);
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
    try videoPass(init, device, target.*, fonts, opts, samples, &capture);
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

fn videoPass(init: std.process.Init, device: gpu.Device, target: gpu.Offscreen, fonts: *const workload.Fonts, opts: Options, samples: []Sample, capture: ?*VideoCapture) !void {
    var next: usize = 0;
    for (presets) |preset| {
        var r: Runner = undefined;
        try r.init(init, device, fonts, preset, opts.mode, opts.share, false);
        defer r.deinit();
        for (phases) |phase| {
            std.debug.print("{s} / {s}\n", .{ @tagName(preset), phase.name() });
            try r.preparePhase(target, phase);
            for (samples[next..][0..measured_frames], 0..) |*stored, i| {
                if (capture) |output| {
                    const rendered = try r.frame(.{ .offscreen = target }, i, 0, false);
                    if (!stored.matchesScene(rendered)) {
                        std.debug.print("Video replay differs at {s} / {s}, frame {d}\n", .{ @tagName(preset), phase.name(), i });
                        return error.VideoReplayMismatch;
                    }
                    const stamp = i * std.time.ns_per_s / fps;
                    r.record(stored.*, stamp, true);
                    try output.write(init.io, target, &r, stamp);
                } else {
                    stored.* = try r.offscreenSample(target, i);
                }
            }
            next += measured_frames;
        }
    }
}

fn shots(init: std.process.Init, device: gpu.Device, r: *Runner, target: *gpu.Offscreen, dir: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(init.io, dir);
    const a = init.arena.allocator();
    for (phases) |phase| {
        try r.start(phase);
        for (0..warm_frames + 1) |i| {
            _ = try r.frame(.{ .offscreen = target.* }, i, i * std.time.ns_per_s / fps, i >= warm_frames);
            try r.drawer.wait();
        }
        const path = try std.fs.path.joinZ(a, &.{ dir, switch (phase) {
            .fill => "fill.png",
            .colour => "random-colour.png",
            .rich_text => "random-rich-text.png",
            .rainbow => "rainbow.png",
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
        _ = try r.frame(.{ .offscreen = half }, i, i * std.time.ns_per_s / fps, i >= warm_frames);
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
