const std = @import("std");
const host = @import("gk_host");
const workload = @import("text-stress-scene.zig");
const metrics = @import("text-stress-metrics.zig");
const sdl = host.sdl;
const gpu = host.gpu;
const ui = host.ui;
const Phase = workload.Phase;
const Preset = workload.Preset;
const dark: ui.draw.Color = .{ .r = 9, .g = 17, .b = 28, .a = 255 };
const atlas: host.text.AtlasConfig = .{};

const Target = union(enum) { offscreen: gpu.Offscreen, window: *sdl.SDL_Window };
const PanelSource = enum { window, shots, video, mobile };
const PanelConfig = union(enum) {
    none,
    desktop,
    mobile: struct {
        model: []const u8,
        assets: []const host.text.FontAsset,
        fallback: host.text.FallbackProvider,
    },
};

pub const Runner = struct {
    ui_count: std.testing.FailingAllocator,
    text_count: std.testing.FailingAllocator,
    drawer_count: std.testing.FailingAllocator,
    engine: host.text.Engine,
    timer: metrics.TextTimer,
    scene: workload.Scene,
    drawer: gpu.Drawer,
    panel: ?Panel,
    kit_texture: ?gpu.Texture = null,
    paint_table: bool = true,
    mode: ui.text_api.GlyphMode,
    device_name: []const u8,
    phase: Phase = .fill,
    phase_started_at: u64 = 0,
    cache_geometry: bool = true,
    geometry_revision: u64 = 0,
    scroll_glyphs: usize = 0,
    profile_drawer: bool = false,
    history: [512]Timed = undefined,
    head: usize = 0,
    history_len: usize = 0,
    latest: ?metrics.Sample = null,
    accumulated: [4]metrics.Allocation = @splat(.{}),
    deferred_allocations: [4]metrics.Allocation = @splat(.{}),
    queued_uploads: UploadCount = .{},

    const Timed = struct { times: metrics.Times, stamp: u64 };

    pub fn init(r: *Runner, a: std.mem.Allocator, io: std.Io, device: gpu.Device, fonts: *const workload.Fonts, preset: Preset, mode: ui.text_api.GlyphMode, share: u8, international: bool, panel_config: PanelConfig) !void {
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
            .device_name = if (panel_config == .mobile) std.mem.span(device.name()) else panelDeviceName(device),
        };
        r.engine = try .init(r.text_count.allocator(), io, .{
            .atlas = atlas,
            .assets = if (panel_config == .mobile) panel_config.mobile.assets else host.text.bundled_assets,
            .fallback = if (panel_config == .mobile) panel_config.mobile.fallback else .none,
        });
        errdefer r.engine.deinit();
        r.timer = .{ .engine = r.engine.apiEngine() };
        r.scene = try .init(a, r.ui_count.allocator(), &r.engine, r.timer.apiEngine(), fonts, preset, mode, share, international, panel_config == .mobile);
        errdefer r.scene.deinit();
        r.drawer = try .init(r.drawer_count.allocator(), device, .{});
        errdefer r.drawer.deinit();
        const pixels = workload.kitPixels();
        r.kit_texture = try r.drawer.loadRgba(&pixels, workload.kit_size, workload.kit_size, workload.kit_size * 4);
        errdefer r.drawer.releaseTexture(r.kit_texture.?);
        switch (panel_config) {
            .none => {},
            .desktop => r.panel = try .init(a, &r.engine, fonts, mode, null, international),
            .mobile => |mobile| r.panel = try .init(r.ui_count.allocator(), &r.engine, fonts, mode, mobile.model, international),
        }
    }

    pub fn deinit(r: *Runner) void {
        if (r.panel) |*panel| panel.deinit();
        r.drawer.releaseTexture(r.kit_texture.?);
        r.drawer.deinit();
        r.scene.deinit();
        r.engine.deinit();
    }

    pub fn start(r: *Runner, phase: Phase) !void {
        try r.scene.reset(phase);
        if (r.phase != phase) r.geometry_revision +%= 1;
        r.phase = phase;
        if (phase.usesIntl()) r.phase_started_at = sdl.SDL_GetTicksNS();
        r.clearHistory();
        r.latest = null;
        r.accumulated = @splat(.{});
        r.deferred_allocations = @splat(.{});
        if (r.panel != null and r.panel.?.model == null) std.debug.print("{s} / {s}\n", .{ @tagName(r.scene.preset), phase.name() });
    }

    pub fn clearHistory(r: *Runner) void {
        r.history_len = 0;
        r.head = 0;
    }

    fn allocations(r: *const Runner) [4]metrics.Allocation {
        return .{ .read(&r.ui_count), .read(&r.text_count), .read(&r.drawer_count), metrics.Memory.read() };
    }

    pub fn frame(r: *Runner, target: Target, index: ?usize, stamp: u64, warmed: bool, wait_for_frame: bool) !metrics.Sample {
        const wall_start = if (wait_for_frame) sdl.SDL_GetTicksNS() else 0;
        const mobile = if (r.panel) |panel| panel.model != null else false;
        const before_panel = if (mobile) r.allocations() else undefined;
        const source: PanelSource = if (mobile) .mobile else if (target == .window) .window else .shots;
        const overlay = if (r.panel) |*panel| try panel.collect(r, stamp, warmed, source) else null;
        const before = if (mobile) before_panel else r.allocations();
        r.timer.ns = 0;
        r.timer.calls = 0;
        const start_ns = metrics.cpuTime();
        if (index) |frame_index| {
            const live_elapsed = if (target == .window and r.phase.usesIntl()) stamp -| r.phase_started_at else null;
            try r.scene.update(r.phase, frame_index, live_elapsed);
        }
        const screen = r.scene.activeScreen(r.phase);
        const rebuilds = screen.cache.rebuilds;
        const patches = screen.cache.patches;
        const margins = screen.cache.margin_rebuilds;
        _ = try ui.layout.ensure(&screen.runtime, screen.view);
        const layout_ns = metrics.cpuTime();
        const shape_in_layout = r.timer.ns;
        const display = try screen.cache.getPaint(&screen.runtime, r.paint_table and r.phase.usesPaint());
        if (display.changed) r.geometry_revision +%= 1;
        const commands = display.list.commands;
        const emit_ns = metrics.cpuTime();
        const layers = [_]gpu.Layer{
            .{ .ui = .{
                .commands = commands,
                .paint_table = display.list.paint_table,
                .mask_table = display.list.mask_table,
                .textures = if (r.phase.usesList()) (&r.kit_texture)[0..1] else &.{},
                .canvas_scale = screen.runtime.scale,
                .revision = if (r.cache_geometry) r.geometry_revision else null,
                .patched = display.patched,
            } },
            .{ .world = if (r.panel) |*panel| &.{panel.backdrop} else &.{} },
            .{ .ui = .{ .commands = overlay orelse &.{} } },
        };
        const text = gpu.Text.capture(r.timer.apiEngine());
        const snapshot_ns = if (r.profile_drawer) metrics.cpuTime() - emit_ns else 0;
        var profile: gpu.Profile = .{
            .clock = if (r.profile_drawer) metrics.cpuTime else null,
            .on_stage = if (mobile) metrics.Memory.setStage else null,
        };
        const frame_data: gpu.Frame = .{
            .layers = &layers,
            .text = text,
            .clear = dark,
            .profile = if (r.profile_drawer or mobile) &profile else null,
        };
        const stats = switch (target) {
            .offscreen => |offscreen| try r.drawer.render(offscreen, frame_data),
            .window => |window| r.drawer.present(window, frame_data) catch |err| {
                if (mobile and err == error.SwapchainUnavailable) {
                    // The drawer retains these uploads and submits them when the swapchain returns.
                    r.queued_uploads.add(frame_data.text.?.uploads);
                    if (warmed) metrics.addAllocations(&r.deferred_allocations, allocationDelta(before, r.allocations()));
                }
                return err;
            },
        };
        const end_ns = metrics.cpuTime();
        const presented_at = if (mobile) sdl.SDL_GetTicksNS() else stamp;
        const fence_ns = if (wait_for_frame) ns: {
            try r.drawer.wait();
            break :ns sdl.SDL_GetTicksNS() - wall_start;
        } else 0;
        const after = r.allocations();

        var uploads = r.queued_uploads;
        uploads.add(frame_data.text.?.uploads);
        r.queued_uploads = .{};
        var allocs = allocationDelta(before, after);
        metrics.addAllocations(&allocs, r.deferred_allocations);
        r.deferred_allocations = @splat(.{});
        if (r.phase.usesList() and display.changed and display.patched == null) {
            r.scroll_glyphs = 0;
            for (commands) |*command| r.scroll_glyphs += @intFromBool(command.* == .glyph);
        }
        const sample: metrics.Sample = .{
            .presented_at = presented_at,
            .times = .{
                .total = end_ns - start_ns,
                .fence = fence_ns,
                .layout = layout_ns - start_ns - shape_in_layout,
                .shaping = r.timer.ns,
                .emit = emit_ns - layout_ns - (r.timer.ns - shape_in_layout),
                .drawer = end_ns - emit_ns,
                .snapshot = snapshot_ns,
                .gpu = profile.times,
            },
            .glyphs = if (r.phase.usesList()) r.scroll_glyphs else commands.len,
            .vertex_bytes = stats.vertex_upload_bytes,
            .paint_bytes = stats.paint_upload_bytes,
            .rebuilds = @intCast(screen.cache.rebuilds - rebuilds),
            .patches = @intCast(screen.cache.patches - patches),
            .margin_rebuilds = @intCast(screen.cache.margin_rebuilds - margins),
            .draw_calls = stats.draws,
            .shape_calls = r.timer.calls,
            .uploads = uploads.count,
            .upload_bytes = uploads.bytes,
            .pages = r.engine.stats().atlas_bytes / (@as(usize, atlas.page_size) * atlas.page_size),
            .allocations = allocs,
            .sdl_live = metrics.Memory.liveBytes(),
            .wrap_width = if (r.phase.usesIntl()) r.scene.international.?.wrap_width else 0,
            .line_count = if (r.phase.usesIntl()) r.scene.international.?.lineCount(r.timer.engine) else 0,
        };
        if (r.panel != null) r.record(sample, presented_at, warmed);
        return sample;
    }

    pub fn record(r: *Runner, sample: metrics.Sample, stamp: u64, warmed: bool) void {
        r.history[r.head] = .{ .times = sample.times, .stamp = stamp };
        r.head = (r.head + 1) % r.history.len;
        r.history_len = @min(r.history_len + 1, r.history.len);
        r.latest = sample;
        if (warmed) metrics.addAllocations(&r.accumulated, sample.allocations);
    }

    pub fn offscreenSample(r: *Runner, target: gpu.Offscreen, index: ?usize) !metrics.Sample {
        return r.frame(.{ .offscreen = target }, index, 0, false, true);
    }
};

pub fn panelDeviceName(device: gpu.Device) []const u8 {
    const name = std.mem.span(device.name());
    return if (std.mem.indexOf(u8, name, "llvmpipe") != null) "lavapipe" else name;
}

const UploadCount = struct {
    count: usize = 0,
    bytes: usize = 0,

    fn add(total: *UploadCount, uploads: []const ui.text_api.Upload) void {
        total.count += uploads.len;
        for (uploads) |upload| total.bytes += upload.pixels.len;
    }
};

fn allocationDelta(before: [4]metrics.Allocation, after: [4]metrics.Allocation) [4]metrics.Allocation {
    var result: [4]metrics.Allocation = undefined;
    for (&result, before, after) |*delta, b, a| delta.* = .{ .calls = a.calls - b.calls, .bytes = a.bytes - b.bytes };
    return result;
}

pub const Panel = struct {
    screen: ui.Screen,
    nodes: []ui.uib.Node,
    model: ?[]const u8,
    backdrop: gpu.World,
    international: bool,

    pub fn init(a: std.mem.Allocator, engine: *host.text.Engine, fonts: *const workload.Fonts, mode: ui.text_api.GlyphMode, model: ?[]const u8, international: bool) !Panel {
        const label_names = [_][]const u8{ "Title", "Activity", "Total", "Fence", "Layout", "Shaping", "Emit", "Drawer", "Atlas", "Allocations", "AllocBytes", "Footer", "Device", "GPU", "Live" };
        const names = label_names[0..if (model == null) label_names.len - 3 else label_names.len];
        _ = try engine.addStyle(.{ .name = "panel", .fonts = fonts.chain(), .size = 25, .mode = mode });
        _ = try engine.addStyle(.{ .name = "panel-title", .fonts = fonts.chain(), .size = 33, .mode = mode });
        const nodes = try a.alloc(ui.uib.Node, names.len + 1 + @as(usize, @intFromBool(international)));
        errdefer a.free(nodes);
        nodes[0] = workload.root(nodes.len);
        var y: f32 = (if (model == null) @as(f32, 1724) else 1625) - (if (international) @as(f32, 33) else 0);
        for (names, nodes[1..][0..names.len], 1..) |name, *node, index| {
            const title = index == 1;
            const pitch: f32 = if (title) 46 else 33;
            const tint = if (title) "#91E3FF" else if (index >= 12) "#AAC1D2" else "#F3F8FF";
            node.* = workload.label(index, name, if (title) "panel-title" else "panel", "", tint, 42, y, pitch);
            y += pitch;
        }
        if (international) nodes[nodes.len - 1] = workload.label(nodes.len - 1, "Wrap", "panel", "", "#91E3FF", 42, y, 33);
        return .{
            .international = international,
            .screen = try workload.makeScreen(a, engine.apiEngine(), nodes),
            .nodes = nodes,
            .model = model,
            .backdrop = .{ .solid = .{ .dst = undefined, .tint = .{ .r = 12, .g = 24, .b = 41, .a = 249 } } },
        };
    }

    pub fn deinit(panel: *Panel) void {
        const a = panel.screen.runtime.a;
        panel.screen.deinit();
        a.free(panel.nodes);
    }

    pub fn prewarm(panel: *Panel) !void {
        // Reserve each live row and load all digits at the actual bitmap scale.
        for (1..panel.nodes.len) |index| {
            try panel.line(index, "0123456789 0123456789 0123456789 0123456789 0123456789 0123456789", .{});
        }
        _ = try panel.screen.collect();
    }

    pub fn collect(panel: *Panel, r: *const Runner, stamp: u64, warmed: bool, source: PanelSource) ![]const ui.draw.Command {
        var samples: [512]metrics.Times = undefined;
        var count: usize = 0;
        var oldest = stamp;
        var newest: u64 = 0;
        for (0..r.history_len) |i| {
            const index = (r.head + r.history.len - 1 - i) % r.history.len;
            const entry = r.history[index];
            if (stamp - entry.stamp >= std.time.ns_per_s) break;
            if (count == 0) newest = entry.stamp;
            samples[count] = entry.times;
            oldest = entry.stamp;
            count += 1;
        }
        var scratch: [512]u64 = undefined;
        const q = metrics.summarize(samples[0..count], &scratch);
        const cpu_fps = if (q[0].median > 0) 1000 / q[0].median else 0;
        const display_fps = if (stamp == oldest) 0 else @as(f64, @floatFromInt(count)) * 1000 / metrics.ms(stamp - oldest);
        const presented_fps = if (count < 2 or newest == oldest) 0 else @as(f64, @floatFromInt(count - 1)) * 1000 / metrics.ms(newest - oldest);
        const stats = r.latest;
        try panel.line(1, "{s} / {s} / {s}", .{ r.phase.name(), @tagName(r.scene.preset), @tagName(r.mode) });
        const glyphs = if (stats) |s| s.glyphs else 0;
        const draws = if (stats) |s| s.draw_calls else 0;
        if (source == .mobile) {
            try panel.line(2, "{d} glyphs | {d} draws | {d:.0} CPU fps | {d:.0} presented fps", .{
                glyphs, draws, cpu_fps, presented_fps,
            });
        } else {
            try panel.line(2, "{d} glyphs  |  {d} draws  |  {d:.0} {s} fps", .{
                glyphs,                                                 draws, if (source == .window) display_fps else cpu_fps,
                if (source == .window) "display" else "CPU equivalent",
            });
        }
        try panel.line(3, "{s: <16} {d: >7.3} ms median  {d: >7.3} ms p95", .{ "CPU frame", q[0].median, q[0].p95 });
        const fence_label = if (source == .mobile) "Frame to fence" else "Frame, no vsync";
        if (q[1].median > 0) {
            try panel.line(4, "{s: <16} {d: >7.3} ms median  {d: >7.3} ms p95  {d:.0} fps", .{
                fence_label, q[1].median, q[1].p95, 1000 / q[1].median,
            });
        } else {
            try panel.line(4, "{s: <16} —", .{fence_label});
        }
        const labels = [_][]const u8{ "Update + layout", "Text shaping", "Emit", "Drawer" };
        for (labels, q[2..], 5..) |name, quantile, index|
            try panel.line(index, "{s: <16} {d: >7.3} ms median  {d: >7.3} ms p95", .{ name, quantile.median, quantile.p95 });
        try panel.line(9, "Atlas {d} pg  |  Uploads {d} / {d} B per frame", .{
            if (stats) |s| s.pages else 0, if (stats) |s| s.uploads else 0, if (stats) |s| s.upload_bytes else 0,
        });
        if (warmed or source == .mobile) {
            const a = r.accumulated;
            try panel.line(10, "Alloc calls  UI {d}  Text {d}  Draw {d}  SDL {d}", .{ a[0].calls, a[1].calls, a[2].calls, a[3].calls });
            try panel.line(11, "Alloc bytes  UI {d}  Text {d}  Draw {d}  SDL {d}", .{ a[0].bytes, a[1].bytes, a[2].bytes, a[3].bytes });
        } else {
            try panel.line(10, "Allocations since warm-up", .{});
            try panel.line(11, "Warming up", .{});
        }
        switch (source) {
            .window => try panel.line(12, "Space / tap to advance     Esc to quit", .{}),
            .shots => try panel.line(12, "Timings measured before readback / {s}", .{r.device_name}),
            .mobile => {
                try panel.line(12, "Vsync | Tap / Back{s}", .{if (warmed) "" else " | Warming up"});
                try panel.line(13, "Device {s}", .{panel.model.?});
                try panel.line(14, "GPU {s}", .{r.device_name});
                try panel.line(15, "SDL live since hook {d} B", .{metrics.Memory.liveBytes()});
            },
            .video => try panel.line(12, "Timings measured in an uncaptured pass / {s}", .{r.device_name}),
        }
        if (panel.international) try panel.line(panel.nodes.len - 1, "Wrap {d:.1} px  |  {d} lines", .{
            if (stats) |s| s.wrap_width else 0, if (stats) |s| s.line_count else 0,
        });
        const collected = try panel.screen.collect();
        const scaled = panel.screen.runtime.scale;
        const origin = ui.layout.origin(&panel.screen.runtime);
        const extra: f32 = (if (panel.model == null) @as(f32, 33) else 132) + (if (panel.international) @as(f32, 33) else 0);
        panel.backdrop.solid.dst = .{
            .x = origin[0] + 24 * scaled,
            .y = origin[1] + (1741 - extra) * scaled,
            .w = 1032 * scaled,
            .h = (395 + extra) * scaled,
        };
        return collected.list.commands;
    }

    fn line(panel: *Panel, index: usize, comptime fmt: []const u8, args: anytype) !void {
        var buf: [256]u8 = undefined;
        const content = try std.fmt.bufPrint(&buf, fmt, args);
        const id = panel.screen.runtime.publicId(@intCast(index));
        const node = panel.screen.node(id);
        if (panel.model != null and (index >= 2 and index <= 11 or index >= 15)) {
            // Give each digit a stable shaping-cache key as timings and counters change.
            var display: [1024]u8 = undefined;
            var writer = std.Io.Writer.fixed(&display);
            var after_digit = false;
            for (content) |ch| {
                const digit = std.ascii.isDigit(ch);
                if (digit or after_digit) try writer.writeAll("\u{200b}");
                try writer.writeByte(ch);
                after_digit = digit;
            }
            if (after_digit) try writer.writeAll("\u{200b}");
            return node.set(.text, .{ .literal = writer.buffered() });
        }
        try node.set(.text, .{ .literal = content });
    }
};
