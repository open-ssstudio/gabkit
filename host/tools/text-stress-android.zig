const std = @import("std");
const host = @import("gk_host");
const workload = @import("text-stress-scene.zig");
const metrics = @import("text-stress-metrics.zig");
const Runner = @import("text-stress-render.zig").Runner;
const sdl = host.sdl;
pub const panic = host.crash.panic;

comptime {
    host.app.Callbacks(Game).exportMobile();
}

extern "log" fn __android_log_write(priority: c_int, tag: [*:0]const u8, message: [*:0]const u8) c_int;
extern "c" fn __system_property_get(name: [*:0]const u8, value: [*]u8) c_int;
const MallInfo = extern struct {
    arena: usize,
    ordblks: usize,
    smblks: usize,
    hblks: usize,
    hblkhd: usize,
    usmblks: usize,
    fsmblks: usize,
    uordblks: usize,
    fordblks: usize,
    keepcost: usize,
};
// Bionic's malloc.h aliases mallinfo2 to this symbol and uses size_t for both structs.
extern "c" fn mallinfo() MallInfo;

const phases = workload.legacy_phases;
const Pair = struct { preset: workload.Preset, mode: host.ui.text_api.GlyphMode };
const pairs: []const Pair = &.{
    .{ .preset = .standard, .mode = .sdf },
    .{ .preset = .dense, .mode = .sdf },
    .{ .preset = .standard, .mode = .bitmap },
    .{ .preset = .dense, .mode = .bitmap },
};
const duration = 8 * std.time.ns_per_s;
const soak_interval = 30 * std.time.ns_per_s;
const soak_duration = 600 * std.time.ns_per_s;
const rich_frames = 8 * workload.fps;
const allocator = std.heap.c_allocator;
const system_io = std.Io.Threaded.global_single_threaded.io();
const font_paths = [_][]const u8{
    "fonts/LiberationMono-Regular.ttf",
    "fonts/LiberationMono-Bold.ttf",
    "fonts/LiberationMono-Italic.ttf",
    "fonts/LiberationMono-BoldItalic.ttf",
};

const Game = struct {
    pub const config: host.app.Config = .{
        .title = "GabKit Text Stress",
        .app_version = "1.0",
        .width = workload.width,
        .height = workload.height,
        .pre_init = preInit,
    };

    runner: Runner,
    runner_ready: bool = false,
    fonts: workload.Fonts = .{},
    font_assets: [font_paths.len + host.text.bundled_assets.len]host.text.FontAsset = undefined,
    font_memory: std.heap.ArenaAllocator = .init(allocator),
    system_fonts: ?host.text.SystemFonts = null,
    model: [92]u8 = undefined,
    model_len: usize = 0,
    pair: usize = 0,
    phase: usize = 0,
    sequence: []const workload.Phase = phases,
    warm_left: usize = 0,
    prime: bool = false,
    update_index: usize = 0,
    skip: bool = false,
    previous_present: ?u64 = null,
    elapsed: u64 = 0,
    soak: bool = false,
    selected: ?workload.Phase = null,
    paint_table: bool = true,
    wait_for_frame: bool = false,
    soak_next: u64 = 0,
    phase_calls: metrics.Memory.StageCalls = .initFill(0),
    pixels: ?[2]f32 = null,
    totals: metrics.Totals = .{},
    // Eight seconds of timings even at 240 Hz. Counts include every sampled frame.
    timings: [2048]metrics.Times = undefined,
    timing_count: usize = 0,
    rows: [pairs.len * phases.len][640]u8 = undefined,
    first_present: bool = false,
    resumed: bool = false,

    fn preInit(_: *const host.app.PreInitContext) !void {
        try metrics.Memory.install();
        if (!sdl.SDL_SetHint(sdl.SDL_HINT_ORIENTATIONS, "Portrait")) return error.PortraitUnavailable;
    }

    pub fn init(g: *Game, ctx: *host.app.Context, _: [][*c]u8) !void {
        g.* = .{ .runner = undefined };
        errdefer g.quit(ctx);
        g.model_len = @intCast(@max(0, __system_property_get("ro.product.model", &g.model)));
        var mode: [92]u8 = undefined;
        const len = __system_property_get("debug.gabkit.textstress.mode", &mode);
        var value = mode[0..@intCast(@max(0, len))];
        if (std.mem.endsWith(u8, value, "-fence")) {
            g.wait_for_frame = true;
            value = value[0 .. value.len - "-fence".len];
        }
        g.soak = std.mem.eql(u8, value, "soak");
        var name = value;
        if (std.mem.endsWith(u8, value, "-cpu")) {
            g.paint_table = false;
            name = value[0 .. value.len - "-cpu".len];
        }
        if (std.mem.eql(u8, name, "intl")) {
            g.sequence = workload.intl_phases;
        } else if (std.meta.stringToEnum(workload.Phase, name)) |phase| {
            g.selected = phase;
            if (phase.usesIntl()) {
                g.sequence = workload.intl_phases;
                g.phase = if (phase == .rewrap) 0 else 1;
            } else g.phase = @backingInt(phase);
        }
        if (g.soak) log("Soak Fill / standard / sdf for 600 active seconds after warm-up");
        for (font_paths, &g.fonts.files, g.font_assets[0..font_paths.len]) |path, *file, *asset| {
            file.* = .{ .path = path };
            asset.* = .{ .path = path, .bytes = try host.assets.read(g.font_memory.allocator(), path) };
            g.fonts.count += 1;
        }

        @memcpy(g.font_assets[font_paths.len..], host.text.bundled_assets);
        if (g.sequence[0].usesIntl()) {
            g.system_fonts = host.text.SystemFonts.android(allocator, system_io) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => fonts: {
                    log("Intl could not read the Android system font catalog");
                    break :fonts null;
                },
            };
        }

        if (!sdl.SDL_SetWindowFullscreen(ctx.window, true)) return error.FullscreenUnavailable;
        if (!sdl.SDL_SetGPUSwapchainParameters(ctx.device.handle, ctx.window, sdl.SDL_GPU_SWAPCHAINCOMPOSITION_SDR, sdl.SDL_GPU_PRESENTMODE_VSYNC))
            return error.VsyncUnavailable;
        log("Present mode: vsync");
        if (g.wait_for_frame) log("Frame-to-fence timing enabled. Each frame waits for GPU completion and the timing includes any FIFO vblank wait.");
        try g.startPair(ctx);
    }

    fn startPair(g: *Game, ctx: *host.app.Context) !void {
        if (g.runner_ready) {
            g.runner.deinit();
            g.runner_ready = false;
        }
        const pair = pairs[g.pair];
        const model = if (g.model_len == 0) "unknown" else g.model[0..g.model_len];
        const international = g.sequence[0].usesIntl();
        const io = if (international) system_io else std.Io.failing;
        const assets = if (international) &g.font_assets else g.font_assets[0..font_paths.len];
        try g.runner.init(allocator, io, ctx.device, &g.fonts, pair.preset, pair.mode, 25, international, .{ .mobile = .{
            .model = model,
            .assets = assets,
            .fallback = if (g.system_fonts) |*fonts| fonts.provider() else .none,
        } });
        g.runner_ready = true;
        g.runner.profile_drawer = !g.soak;
        g.runner.paint_table = g.paint_table;
        g.pixels = null;
        try g.startPhase();
    }

    fn startPhase(g: *Game) !void {
        g.elapsed = 0;
        g.soak_next = 0;
        try g.warmPhase();
    }

    fn warmPhase(g: *Game) !void {
        const phase = g.sequence[g.phase];
        try g.runner.start(phase);
        g.warm_left = switch (phase) {
            .fill, .colour, .rainbow, .slide, .fade, .tint, .parked_timer, .clipped_fade, .scrolled_fade, .hidden_tween, .button_pulse => 60,
            .scroll, .scroll_timer, .clipped_rows, .rewrap, .rewrap_churn => workload.phase_frames,
            .rich_text => rich_frames,
        };
        g.prime = false;
        g.update_index = 0;
        g.previous_present = null;
        g.totals = .{};
        g.timing_count = 0;
    }

    pub fn event(g: *Game, ctx: *host.app.Context, e: host.app.Event) !void {
        switch (e) {
            .pointer_up => |p| {
                if (p.type == .tap and !g.soak) g.skip = true;
            },
            .back => ctx.stop = true,
            .background, .foreground => {
                g.interruptPresentation();
                if (e == .foreground) g.resumed = g.first_present;
                log(if (e == .background) "Background" else "Foreground");
            },
            else => {},
        }
    }

    fn interruptPresentation(g: *Game) void {
        g.previous_present = null;
        g.runner.clearHistory();
    }

    pub fn tick(_: *Game, _: *host.app.Context, _: f32) !void {}

    pub fn frame(g: *Game, ctx: *host.app.Context, _: f32) !void {
        if (!g.soak and (g.skip or g.elapsed >= duration)) {
            g.skip = false;
            try g.advance(ctx);
        }

        const screen = g.runner.scene.activeScreen(g.runner.phase);
        const view = ctx.metrics.apply(&screen.runtime);
        const panel = &g.runner.panel.?;
        screen.view = view;
        panel.screen.view = ctx.metrics.apply(&panel.screen.runtime);
        if (g.pixels == null or !std.meta.eql(g.pixels.?, view.pixels)) {
            if (g.pixels != null) {
                if (g.soak) {
                    log("Soak re-warm (viewport change)");
                    try g.warmPhase();
                } else {
                    try g.startPhase();
                }
            }
            try panel.prewarm();
            g.pixels = view.pixels;
        }

        const warmed = g.warm_left == 0 and !g.prime;
        const index = if (!g.prime) g.nextUpdateIndex() else null;
        const sample = g.runner.frame(.{ .window = ctx.window }, index, sdl.SDL_GetTicksNS(), warmed, g.wait_for_frame) catch |err| switch (err) {
            error.SwapchainUnavailable => {
                g.interruptPresentation();
                return;
            },
            else => return err,
        };

        if (!g.first_present) {
            g.first_present = true;
            log("First frame presented");
        } else if (g.resumed) {
            g.resumed = false;
            log("Resumed frame presented");
        }

        if (warmed) {
            if (g.previous_present) |last| g.elapsed += sample.presented_at - last;
            g.previous_present = sample.presented_at;
            if (g.soak) {
                if (g.elapsed >= g.soak_next) {
                    try logSoak(g.elapsed);
                    g.soak_next = (g.elapsed / soak_interval + 1) * soak_interval;
                }
                if (g.elapsed >= soak_duration) {
                    log("Soak complete");
                    ctx.stop = true;
                }
                return;
            }
            g.totals.add(sample);
            if (g.timing_count < g.timings.len) {
                g.timings[g.timing_count] = sample.times;
                g.timing_count += 1;
            }
        } else if (g.prime) {
            g.prime = false;
            g.phase_calls = metrics.Memory.stageCalls();
        } else {
            g.warm_left -= 1;
            if (g.warm_left == 0) {
                // Replay the same rich inputs and resolve plain rows before measuring paint-only updates.
                try g.runner.start(g.sequence[g.phase]);
                g.update_index = 0;
                g.prime = true;
            }
        }
    }

    fn nextUpdateIndex(g: *Game) usize {
        if (g.runner.phase == .rich_text and g.update_index == rich_frames) {
            // Fast displays can present more updates than the warm-up covered.
            g.runner.scene.rng = .init(workload.seed);
            g.update_index = 0;
        }
        const index = if (g.runner.phase == .rainbow and g.warm_left == 0)
            @max(g.update_index, @as(usize, @intCast(g.elapsed * workload.fps / std.time.ns_per_s)))
        else
            g.update_index;
        g.update_index = index + 1;
        return index;
    }

    fn advance(g: *Game, ctx: *host.app.Context) !void {
        const pair = pairs[g.pair];
        var name_buf: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "{s} / {s} / {s}{s}", .{
            g.sequence[g.phase].name(),                                                            @tagName(pair.preset), @tagName(pair.mode),
            if (g.runner.phase.usesPaint()) (if (g.paint_table) " / table" else " / CPU") else "",
        });
        var scratch: [g.timings.len]u64 = undefined;
        const q = metrics.summarize(g.timings[0..g.timing_count], &scratch);
        log(try g.totals.format(&g.rows[g.pair * g.sequence.len + g.phase], name, q));
        if (g.timing_count != 0) {
            var profile_buf: [256]u8 = undefined;
            log(try metrics.formatProfile(&profile_buf, name, g.timings[0..g.timing_count], &scratch));
            var alloc_buf: [384]u8 = undefined;
            var writer = std.Io.Writer.fixed(&alloc_buf);
            try writer.print("{s} SDL calls by stage |", .{name});
            try metrics.Memory.formatStages(&writer, g.phase_calls);
            if (g.runner.phase.usesPaint()) {
                var paint_buf: [256]u8 = undefined;
                log(try g.totals.formatPaint(&paint_buf, name));
            }
            try logBuffered(&writer);
        }
        if (g.selected != null) return g.startPhase();
        g.phase += 1;
        if (g.phase < g.sequence.len) return g.startPhase();

        g.phase = 0;
        g.pair += 1;
        if (g.pair == pairs.len) {
            log("Full cycle (ms median/p95/max, CPU columns measure app-thread time)");
            log(metrics.tableHeader("Frame to fence (vsync)"));
            log(metrics.table_separator);
            for (g.rows[0 .. pairs.len * g.sequence.len]) |*row| log(row[0..std.mem.sliceTo(row, 0).len :0]);
            g.pair = 0;
        }
        try g.startPair(ctx);
    }

    pub fn quit(g: *Game, _: *host.app.Context) void {
        if (g.runner_ready) g.runner.deinit();
        if (g.system_fonts) |*fonts| fonts.deinit();
        g.font_memory.deinit();
    }
};

fn readRss() ?u64 {
    const fd = std.c.open("/proc/self/statm", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    var buf: [128]u8 = undefined;
    const n = std.c.read(fd, &buf, buf.len);
    if (n <= 0) return null;
    var fields = std.mem.tokenizeAny(u8, buf[0..@intCast(n)], " \t\n");
    _ = fields.next() orelse return null; // Virtual size.
    const resident = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null;
    const page_size = std.c.sysconf(@backingInt(std.c._SC.PAGESIZE));
    if (page_size <= 0) return null;
    return resident * @as(u64, @intCast(page_size));
}

fn logSoak(elapsed: u64) !void {
    const totals = metrics.Memory.read();
    const heap = mallinfo();
    var buf: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try writer.print(
        "Soak {d}s | SDL live {d} B | SDL calls {d} | mallinfo2 uordblks {d} B | RSS {?d} B | SDL calls by stage",
        .{ elapsed / std.time.ns_per_s, metrics.Memory.liveBytes(), totals.calls, heap.uordblks, readRss() },
    );
    try metrics.Memory.formatStages(&writer, .initFill(0));
    try logBuffered(&writer);
}

fn logBuffered(writer: *std.Io.Writer) !void {
    try writer.writeByte(0);
    log(writer.buffered()[0 .. writer.end - 1 :0]);
}

fn log(message: [:0]const u8) void {
    _ = __android_log_write(4, "GabKitStress", message.ptr);
}
