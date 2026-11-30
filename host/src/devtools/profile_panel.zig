//! A bounded view of DT-P history and its recorded zones. A selection owns its snapshot.
const std = @import("std");
const host = @import("../../root.zig");
const timeline = @import("../profile_timeline.zig");
const capture = @import("../profile_capture.zig");
const Time = @import("../dev_time.zig").Time;
const profiler = host.profiler;
const gpu = host.gpu;
const ui = host.ui;
const Id = ui.host.Id;
const Rect = ui.draw.Rect;

// The plotted rectangles sit at fixed offsets inside the ProfileView component (`ui/ProfileView.ui.zon` places the
// labels around them); the shell tells the tab where the view is.
const graph_top = 72;
const graph_height = 64;
const lanes_top = 214;
const lanes_left = 88;
const history_count = 120;
const rows = 6;
const top_count = 5;
const lane_height = 16;
const zone_height = 16;

const background = rgb(19, 20, 26);
const faint = rgb(43, 46, 55);
const accent = rgb(63, 136, 234);
const warm = rgb(233, 185, 73);
const colors = [_]ui.draw.Color{ accent, rgb(95, 201, 164), rgb(182, 142, 247), warm, rgb(98, 194, 217), rgb(232, 131, 167) };

const Snapshot = struct {
    frame: profiler.FrameStats = .{},
    events: [timeline.max_events]capture.Event = undefined,
    count: usize = 0,

    fn take(s: *Snapshot, frame: *const profiler.FrameStats) void {
        s.frame = frame.*;
        const source = if (frame.has_timeline) timeline.recent(frame.index).slice() else &.{};
        s.count = source.len;
        @memcpy(s.events[0..source.len], source);
    }
};
const Zone = struct {
    self: u64 = 0,
    total: u64 = 0,
    calls: u32 = 0,
};

pub const Tab = if (profiler.enabled) struct {
    thread_nodes: [rows]Id = undefined,
    zones: [top_count][4]Id = undefined,
    graph_indices: [history_count]u64 = undefined,
    graph_count: usize = 0,
    snapshot: Snapshot = .{},
    pinned: bool = false,
    has_frame: bool = false,
    last_observed: ?u64 = null,
    lane_offset: usize = 0,
    pause_on_spike: bool = false,
    threshold_ms: f64 = 16.6,
    pending: ?profiler.CaptureRequest = null,
    handle: ?profiler.CaptureHandle = null,
    plot: [history_count + timeline.max_events + rows + 32]gpu.World = undefined,
    plot_count: usize = 0,
    hovered: ?[2]f32 = null,
    /// Where the ProfileView sits in the shell canvas, and its width; set by the shell before `draw`.
    origin: [2]f32 = .{ 0, 0 },
    width: f32 = 328,

    fn graphRect(tab: *const Tab) Rect {
        return .{ .x = tab.origin[0], .y = tab.origin[1] + graph_top, .w = tab.width, .h = graph_height };
    }

    fn lanesRect(tab: *const Tab) Rect {
        return .{ .x = tab.origin[0] + lanes_left, .y = tab.origin[1] + lanes_top, .w = tab.width - lanes_left, .h = rows * lane_height };
    }

    /// The plotted rectangles, for the shell's overlap check.
    pub fn plotRects(tab: *const Tab) [2]Rect {
        return .{ tab.graphRect(), tab.lanesRect() };
    }

    pub fn bind(tab: *Tab, screen: *ui.Screen) !void {
        const threads = find(screen, "Threads");
        const top = find(screen, "Top");
        try screen.reserve("DtLine", rows);
        try screen.reserve("ProfileZone", top_count);
        for (&tab.thread_nodes, 0..) |*id, i| {
            id.* = try screen.addItem(threads, "DtLine");
            const node = screen.node(id.*);
            try node.setPositionOffset(.{ 0, lane_height * asFloat(i) });
            try node.set(.w, .{ .px = lanes_left - 4 });
            try node.set(.h, .{ .px = lane_height });
            try node.reserveText(64, null);
        }
        for (&tab.zones, 0..) |*cells, i| {
            const id = try screen.addItem(top, "ProfileZone");
            try screen.node(id).setPositionOffset(.{ 0, zone_height * asFloat(i) });
            for (cells, [_][]const u8{ "Zone", "Self", "Total", "Calls" }) |*cell, name| {
                cell.* = screen.runtime.findFrom(id, name).?;
                try screen.node(cell.*).reserveText(96, null);
            }
        }
        inline for (.{ "Threshold", "Selected", "Counters", "Memory", "ZoneInfo" }) |name|
            try screen.node(find(screen, name)).reserveText(160, null);
        inline for (.{ "PauseSpike", "GpuSync" }) |name|
            try screen.node(find(screen, name ++ "/Label")).reserveText(40, null);
    }

    pub fn observe(tab: *Tab, time: *Time) void {
        const frame = profiler.global.recent(0) orelse return;
        if (tab.last_observed == frame.index) return;
        tab.last_observed = frame.index;
        if (tab.pause_on_spike and !time.paused and profiler.ms(frame.frame_ns) > tab.threshold_ms) {
            time.setPaused(true);
            tab.snapshot.take(frame);
            tab.pinned = true;
            tab.has_frame = true;
        }
    }

    pub fn control(tab: *Tab, screen: *ui.Screen, id: Id) bool {
        if (id == find(screen, "Capture")) {
            tab.pending = .{ .frames = 120 };
        } else if (id == find(screen, "ArmSpike")) {
            tab.pending = .{ .spike = .{ .ms = tab.threshold_ms, .before = @intCast(@min(profiler.global.ring.len -| 1, 60)) } };
        } else if (id == find(screen, "PauseSpike")) {
            tab.pause_on_spike = !tab.pause_on_spike;
        } else if (id == find(screen, "GpuSync")) {
            profiler.global.gpu_sync = !profiler.global.gpu_sync;
            if (!profiler.global.gpu_sync) profiler.global.gpu_split = false;
        } else if (id == find(screen, "Down")) {
            tab.threshold_ms = @max(1, tab.threshold_ms - 1);
        } else if (id == find(screen, "Up")) {
            tab.threshold_ms = @min(1000, tab.threshold_ms + 1);
        } else if (id == find(screen, "Latest")) {
            tab.pinned = false;
            tab.lane_offset = 0;
        } else return false;
        return true;
    }

    pub fn startCapture(tab: *Tab, agent: *const host.agent.Agent) ?[]const u8 {
        const request = tab.pending orelse return null;
        tab.pending = null;
        if (agent.ownsCapture()) {
            tab.handle = null;
            return "CapturePending";
        }
        tab.handle = profiler.startCapture(request, agent.captureDir(), null) catch |err| return @errorName(err);
        return "Capture queued";
    }

    pub fn captureMessage(tab: *Tab, buf: []u8) ?[]const u8 {
        const handle = tab.handle orelse return null;
        return switch (handle.status()) {
            .pending => if (handle.submitted()) "Writing profile capture…" else "Waiting for capture frames…",
            .ready => std.fmt.bufPrint(buf, "Saved {s}", .{handle.path}) catch "Profile capture saved",
            .failed => @errorName(handle.failure() orelse error.CaptureFailed),
            .idle => "Capture ended",
        };
    }

    pub fn clickGraph(tab: *Tab, x: f32, y: f32) bool {
        const graph = tab.graphRect();
        if (!contains(graph, x, y)) return false;
        if (tab.graph_count == 0) return true;
        const index: usize = @min(tab.graph_count - 1, @as(usize, @intFromFloat((x - graph.x) * asFloat(tab.graph_count) / graph.w)));
        const requested = tab.graph_indices[index];
        const newest = profiler.global.recent(0) orelse return true;
        const frame = profiler.global.recent(@intCast(newest.index -| requested)) orelse return true;
        tab.snapshot.take(frame);
        tab.pinned = true;
        tab.has_frame = true;
        tab.lane_offset = 0;
        return true;
    }

    pub fn wheel(tab: *Tab, x: f32, y: f32, dy: f32) bool {
        if (!contains(tab.lanesRect(), x, y)) return false;
        if (dy < 0) tab.lane_offset += 1 else tab.lane_offset -|= 1;
        return true;
    }

    pub fn draw(tab: *Tab, screen: *ui.Screen) ![]const gpu.World {
        const latest = profiler.global.recent(0);
        if (!tab.pinned) {
            tab.has_frame = latest != null;
            if (latest) |frame| tab.snapshot.take(frame);
        }
        tab.plot_count = 0;
        tab.makeGraph();
        try write(screen, find(screen, "Threshold"), "{d:.1} ms", .{tab.threshold_ms});
        try label(screen, find(screen, "PauseSpike/Label"), if (tab.pause_on_spike) "Spike pause: on" else "Spike pause: off");
        try label(screen, find(screen, "GpuSync/Label"), if (profiler.global.gpu_sync) "GPU sync: on" else "GPU sync: off");
        if (!tab.has_frame) {
            try label(screen, find(screen, "Selected"), "Waiting for completed frames");
            return tab.plot[0..tab.plot_count];
        }
        const frame = &tab.snapshot.frame;
        try write(screen, find(screen, "Selected"), "Frame {d}{s}  {d:.2} ms  CPU {d:.2}  GPU {d:.2} est.", .{
            frame.index,
            if (tab.pinned) " pinned" else "",
            profiler.ms(frame.frame_ns),
            profiler.ms(frame.cpu_ns),
            profiler.ms(frame.gpu_ns),
        });
        try write(screen, find(screen, "Counters"), "{d} ticks  {d} draws  {d} quads  {d} KiB up  {d} dropped", .{
            frame.ticks, frame.draws, frame.quads, frame.upload_bytes / 1024, frame.zones_dropped,
        });
        try write(screen, find(screen, "Memory"), "Alloc {d} / {d} B  freed {d} B  tex {d:.1} MiB", .{
            frame.allocs, frame.alloc_bytes, frame.free_bytes, @as(f64, @floatFromInt(frame.texture_bytes_resident)) / (1024 * 1024),
        });
        const events = tab.snapshot.events[0..tab.snapshot.count];
        try tab.makeTimeline(screen, events);
        try tab.makeTop(screen, events);
        return tab.plot[0..tab.plot_count];
    }

    fn makeGraph(tab: *Tab) void {
        const graph = tab.graphRect();
        tab.solid(graph, background);
        const count = @min(profiler.global.count(), history_count);
        tab.graph_count = count;
        if (count == 0) return;
        var top = tab.threshold_ms * 1.2;
        for (0..count) |i| top = @max(top, profiler.ms(profiler.global.recent(i).?.frame_ns));
        const step = graph.w / asFloat(count);
        for (0..count) |i| {
            const sample = profiler.global.recent(count - 1 - i).?;
            tab.graph_indices[i] = sample.index;
            const ms = profiler.ms(sample.frame_ns);
            const h: f32 = @max(1, graph.h * @as(f32, @floatCast(ms / top)));
            const selected = tab.has_frame and tab.snapshot.frame.index == sample.index;
            tab.solid(.{ .x = graph.x + step * asFloat(i), .y = graph.y + graph.h - h, .w = @max(1, step - 1), .h = h }, if (selected) ui.draw.Color.white else if (ms > tab.threshold_ms) warm else accent);
        }
        const y = graph.y + graph.h * (1 - @as(f32, @floatCast(tab.threshold_ms / top)));
        tab.solid(.{ .x = graph.x, .y = y, .w = graph.w, .h = 1 }, rgb(164, 114, 67));
    }

    fn makeTimeline(tab: *Tab, screen: *ui.Screen, events: []const capture.Event) !void {
        const lanes = tab.lanesRect();
        tab.solid(lanes, background);
        var tracks: std.StaticBitSet(timeline.max_tracks) = .empty;
        var end = tab.snapshot.frame.start_ns +| tab.snapshot.frame.cpu_ns;
        const start = tab.snapshot.frame.start_ns;
        for (events) |e| {
            if (e.kind == .live_bytes or e.end_ns < start) continue;
            tracks.set(e.thread);
            end = @max(end, e.end_ns);
        }
        const duration = @max(1, end -| start);
        const count = tracks.count();
        tab.lane_offset = @min(tab.lane_offset, count -| rows);
        var iter = tracks.iterator(.{});
        var indices: [timeline.max_tracks]?usize = @splat(null);
        for (0..tab.lane_offset) |_| _ = iter.next();
        for (tab.thread_nodes, 0..) |id, i| {
            const track = iter.next();
            const thread = if (track) |n| timeline.threadName(n) else "";
            try label(screen, id, thread);
            if (track) |n| indices[n] = i;
            tab.solid(.{ .x = lanes.x, .y = lanes.y + lane_height * asFloat(i), .w = lanes.w, .h = 1 }, faint);
        }
        var hover: ?capture.Event = null;
        for (events) |e| {
            if (e.kind == .live_bytes or e.end_ns < start) continue;
            const row = indices[e.thread] orelse continue;
            const low = lanes.w * asFloat(e.start_ns -| start) / asFloat(duration);
            const high = lanes.w * asFloat(e.end_ns -| start) / asFloat(duration);
            const base = lanes.y + lane_height * asFloat(row);
            const y = base + if (e.kind == .zone) 2 + asFloat(@min(e.depth, 3)) * 3 else 1;
            const bar: Rect = .{
                .x = lanes.x + @min(low, lanes.w - 1),
                .y = y,
                .w = @min(@max(1, high - low), lanes.w - @min(low, lanes.w - 1)),
                .h = if (e.kind == .zone) 3 else lane_height - 2,
            };
            if (tab.hovered) |p| if (contains(bar, p[0], p[1])) {
                hover = e;
            };
            tab.solid(bar, if (e.kind == .zone) colors[e.name % colors.len] else ui.draw.Color.white);
        }
        if (hover) |e| {
            try write(screen, find(screen, "ZoneInfo"), "{s}  {d:.3} ms  {d} allocs", .{
                prefix(timeline.name(e.name), 60), profiler.ms(e.end_ns -| e.start_ns), e.allocs,
            });
        } else {
            try write(screen, find(screen, "ZoneInfo"), "{d:.2} ms span  {d} thread{s}{s}", .{
                profiler.ms(duration), count, if (count == 1) "" else "s",
                if (count > rows) "  scroll for more" else "",
            });
        }
    }

    fn makeTop(tab: *Tab, screen: *ui.Screen, events: []const capture.Event) !void {
        var totals: [timeline.max_names]Zone = @splat(.{});
        var self_ns: [timeline.max_events]u64 = undefined;
        var order: [timeline.max_events]usize = undefined;
        capture.zoneSelfTimesInto(events, &self_ns, &order);
        for (events, 0..) |event, i| {
            if (event.kind != .zone) continue;
            const total = &totals[event.name];
            total.self +|= self_ns[i];
            total.total +|= event.end_ns -| event.start_ns;
            total.calls += 1;
        }
        for (tab.zones) |cells| {
            const index = best: {
                var best: ?usize = null;
                for (&totals, 0..) |*zone, i| {
                    if (zone.calls == 0) continue;
                    if (best == null or zone.self > totals[best.?].self) best = i;
                }
                break :best best;
            };
            if (index) |i| {
                const zone = totals[i];
                totals[i].calls = 0;
                try label(screen, cells[0], prefix(timeline.name(@intCast(i)), 96));
                try write(screen, cells[1], "{d:.3}", .{profiler.ms(zone.self)});
                try write(screen, cells[2], "{d:.3}", .{profiler.ms(zone.total)});
                try write(screen, cells[3], "{d}", .{zone.calls});
            } else for (cells) |cell| try label(screen, cell, "");
        }
    }

    fn solid(tab: *Tab, rect: Rect, color: ui.draw.Color) void {
        tab.plot[tab.plot_count] = .{ .solid = .{ .dst = rect, .tint = color } };
        tab.plot_count += 1;
    }
} else struct {};

fn rgb(r: u8, g: u8, b: u8) ui.draw.Color {
    return .{ .r = r, .g = g, .b = b, .a = 255 };
}

fn contains(rect: Rect, x: f32, y: f32) bool {
    return x >= rect.x and x < rect.x + rect.w and y >= rect.y and y < rect.y + rect.h;
}

fn asFloat(n: anytype) f32 {
    return @floatFromInt(n);
}

fn find(screen: *const ui.Screen, comptime name: []const u8) Id {
    return screen.runtime.find("WinProfiler/Body/Profile/" ++ name).?;
}

fn prefix(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var n = max;
    while (n > 0 and text[n] & 0xc0 == 0x80) n -= 1;
    return text[0..n];
}

fn label(screen: *ui.Screen, id: Id, text: []const u8) !void {
    try screen.node(id).set(.text, .{ .literal = text });
}

fn write(screen: *ui.Screen, id: Id, comptime fmt: []const u8, args: anytype) !void {
    var buffer: [160]u8 = undefined;
    try label(screen, id, std.fmt.bufPrint(&buffer, fmt, args) catch "");
}
