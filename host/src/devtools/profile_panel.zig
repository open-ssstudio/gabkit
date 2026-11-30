//! A bounded view of DT-P history and its recorded zones. A selection owns its snapshot.
const std = @import("std");
const host = @import("../../root.zig");
const timeline = @import("../profile_timeline.zig");
const capture = @import("../profile_capture.zig");
const Time = @import("../dev_time.zig").Time;
const profiler = host.profiler;
const ui = host.ui;
const Id = ui.host.Id;
const Rect = ui.draw.Rect;

// The plots are the `Graph` and `Lanes` nodes of the ProfileView component (`ui/ProfileView.ui.zon`), clipped boxes
// whose bars are a fixed pool of `DtQuad` sprites made in `bind`: they draw in the window's own layer, under any window
// in front of it and inside its body. The offsets below mirror those nodes, for the hit tests in canvas pixels; the
// shell tells the tab where the view is.
const graph_top = 72;
const graph_height = 64;
const lanes_top = 214;
const lanes_left = 88;
const history_count = 120;
const rows = 6;
const top_count = 5;
const lane_height = 16;
const zone_height = 16;
/// The shortest real time between two draws for a newer frame while following the latest: 4 Hz, like the status bar.
/// One redraw re-lays out about 640 pooled bars (about 2.8 ms in Debug), so a faster rate breaks the dev UI budget
/// (0.5 ms per frame) on a slow-presenting window.
const follow_interval_ns = 250 * std.time.ns_per_ms;

// Sprite tints: the node keeps the slice, so these are static.
const faint = "#2B2E37";
const accent = "#3F88EA";
const warm = "#E9B949";
const white = "#FFFFFF";
const threshold_line = "#A47243";
const colors = [_][]const u8{ accent, "#5FC9A4", "#B68EF7", warm, "#62C2D9", "#E883A7" };
/// One bar per history sample and the threshold line.
const graph_pool = history_count + 1;
/// The lane separators and one bar per timeline event: the whole worst case, nothing is dropped.
const lanes_pool = rows + timeline.max_events;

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
/// What a `draw` depends on: while none of it changes, drawing again would write the same nodes.
const View = struct {
    newest: ?u64,
    pinned: bool,
    /// Whether the selected frame's delivered time is exact (a newer frame follows it in the history) or its span.
    exact: bool,
    selected: u64,
    hovered: ?[2]f32,
    threshold_ms: f64,
    pause_on_spike: bool,
    gpu_sync: bool,
    lane_offset: usize,
    width: f32,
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
    graph_quads: [graph_pool]Id = undefined,
    lane_quads: [lanes_pool]Id = undefined,
    graph_used: usize = 0,
    lanes_used: usize = 0,
    /// Quads shown by the previous `draw`, so only the ones that went unused are hidden.
    graph_shown: usize = 0,
    lanes_shown: usize = 0,
    hovered: ?[2]f32 = null,
    /// Where the ProfileView sits in the shell canvas, and its width; set by the shell before `draw`.
    origin: [2]f32 = .{ 0, 0 },
    width: f32 = 328,
    /// What the last drawn frame showed, for `due`; null draws next time.
    shown: ?View = null,
    /// The host time (`profiler.nowNs`) of the last draw.
    drawn_ns: u64 = 0,

    /// Whether to `draw` now, given the host time `now_ns` (`profiler.nowNs()`). A change of the pinned frame, the hover
    /// over the timeline, a control or the width draws at once; a newer frame while following the latest draws at most
    /// every `follow_interval_ns` of real time, so the plots and the labels are not rewritten every frame. A pinned frame
    /// with nothing else changing does no work.
    pub fn due(tab: *Tab, now_ns: u64) bool {
        const hovered: ?[2]f32 = if (tab.hovered) |p| (if (contains(tab.lanesRect(), p[0], p[1])) p else null) else null;
        const latest = profiler.global.recent(0);
        const now: View = .{
            .newest = if (tab.pinned) null else if (latest) |frame| frame.index else null,
            .pinned = tab.pinned,
            .exact = if (tab.pinned) exactAge(tab.snapshot.frame.index, latest) != null else false,
            .selected = if (tab.pinned) tab.snapshot.frame.index else 0,
            .hovered = hovered,
            .threshold_ms = tab.threshold_ms,
            .pause_on_spike = tab.pause_on_spike,
            .gpu_sync = profiler.global.gpu_sync,
            .lane_offset = tab.lane_offset,
            .width = tab.width,
        };
        if (tab.shown) |last| {
            if (std.meta.eql(now, last)) return false;
            var only_newer = now;
            only_newer.newest = last.newest;
            if (now_ns -| tab.drawn_ns < follow_interval_ns and std.meta.eql(only_newer, last)) return false;
        }
        tab.shown = now;
        tab.drawn_ns = now_ns;
        return true;
    }

    /// The next `due` draws (the window came back on screen).
    pub fn invalidate(tab: *Tab) void {
        tab.shown = null;
    }

    fn graphRect(tab: *const Tab) Rect {
        return .{ .x = tab.origin[0], .y = tab.origin[1] + graph_top, .w = tab.width, .h = graph_height };
    }

    fn lanesRect(tab: *const Tab) Rect {
        return .{ .x = tab.origin[0] + lanes_left, .y = tab.origin[1] + lanes_top, .w = tab.width - lanes_left, .h = rows * lane_height };
    }

    /// The plotted rectangles in canvas pixels, for tests.
    pub fn plotRects(tab: *const Tab) [2]Rect {
        return .{ tab.graphRect(), tab.lanesRect() };
    }

    pub fn bind(tab: *Tab, screen: *ui.Screen) !void {
        const threads = find(screen, "Threads");
        const top = find(screen, "Top");
        try screen.reserve("DtLine", rows);
        try screen.reserve("ProfileZone", top_count);
        try screen.reserve("DtQuad", graph_pool + lanes_pool);
        for ([_]struct { []Id, Id }{ .{ &tab.graph_quads, find(screen, "Graph") }, .{ &tab.lane_quads, find(screen, "Lanes") } }) |pool| {
            for (pool[0]) |*id| {
                id.* = try screen.addItem(pool[1], "DtQuad");
                // A first write of a different tint sizes the node's tint string once; later `#RRGGBB` writes reuse it.
                try screen.node(id.*).set(.tint, "#000000");
                try screen.node(id.*).set(.visible, false);
            }
        }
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

    /// Writes the labels and the plot quads. Nothing allocates: the quads are the pools made in `bind`.
    pub fn draw(tab: *Tab, screen: *ui.Screen) !void {
        const latest = profiler.global.recent(0);
        if (!tab.pinned) {
            tab.has_frame = latest != null;
            if (latest) |frame| tab.snapshot.take(frame);
        }
        tab.graph_used = 0;
        tab.lanes_used = 0;
        defer tab.hideUnused(screen) catch {};
        try tab.makeGraph(screen);
        try write(screen, find(screen, "Threshold"), "{d:.1} ms", .{tab.threshold_ms});
        try label(screen, find(screen, "PauseSpike/Label"), if (tab.pause_on_spike) "Spike pause: on" else "Spike pause: off");
        try label(screen, find(screen, "GpuSync/Label"), if (profiler.global.gpu_sync) "GPU sync: on" else "GPU sync: off");
        if (!tab.has_frame) {
            try label(screen, find(screen, "Selected"), "Waiting for completed frames");
            try label(screen, find(screen, "ZoneInfo"), "");
            return;
        }
        const frame = &tab.snapshot.frame;
        // `frame_ns` times the frame before, so this frame's delivered time is the next frame's. The newest one has no next
        // frame yet (and an old pinned one may have left the history): show its callback span instead.
        const age = exactAge(frame.index, latest);
        const exact = age != null;
        const delivered = if (age) |i| profiler.global.deliveredNs(i) else frame.cpu_ns +| frame.present_wait_ns;
        try write(screen, find(screen, "Selected"), "Frame {d}{s}  {d:.2} ms{s}  Work {d:.2}  Wait {d:.2}  GPU~ {d:.2}", .{
            frame.index,
            if (tab.pinned) " pinned" else "",
            profiler.ms(delivered),
            if (exact) "" else " (span)",
            profiler.ms(frame.cpu_ns),
            profiler.ms(frame.present_wait_ns),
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
    }

    fn hideUnused(tab: *Tab, screen: *ui.Screen) !void {
        for (tab.graph_quads[tab.graph_used..@max(tab.graph_used, tab.graph_shown)]) |id| try screen.node(id).set(.visible, false);
        for (tab.lane_quads[tab.lanes_used..@max(tab.lanes_used, tab.lanes_shown)]) |id| try screen.node(id).set(.visible, false);
        tab.graph_shown = tab.graph_used;
        tab.lanes_shown = tab.lanes_used;
    }

    fn makeGraph(tab: *Tab, screen: *ui.Screen) !void {
        const graph = tab.graphRect();
        const count = @min(profiler.global.count(), history_count);
        tab.graph_count = count;
        if (count == 0) return;
        var top = tab.threshold_ms * 1.2;
        for (0..count) |i| top = @max(top, profiler.ms(profiler.global.deliveredNs(i)));
        const step = graph.w / asFloat(count);
        for (0..count) |i| {
            const sample = profiler.global.recent(count - 1 - i).?;
            tab.graph_indices[i] = sample.index;
            const ms = profiler.ms(profiler.global.deliveredNs(count - 1 - i));
            const h: f32 = @max(1, graph.h * @as(f32, @floatCast(ms / top)));
            const selected = tab.has_frame and tab.snapshot.frame.index == sample.index;
            try tab.solid(screen, .graph, .{ .x = graph.x + step * asFloat(i), .y = graph.y + graph.h - h, .w = @max(1, step - 1), .h = h }, if (selected) white else if (ms > tab.threshold_ms) warm else accent);
        }
        const y = graph.y + graph.h * (1 - @as(f32, @floatCast(tab.threshold_ms / top)));
        try tab.solid(screen, .graph, .{ .x = graph.x, .y = y, .w = graph.w, .h = 1 }, threshold_line);
    }

    fn makeTimeline(tab: *Tab, screen: *ui.Screen, events: []const capture.Event) !void {
        const lanes = tab.lanesRect();
        var tracks: std.StaticBitSet(timeline.max_tracks) = .empty;
        // The callbacks' span: work plus the present wait.
        var end = tab.snapshot.frame.start_ns +| tab.snapshot.frame.cpu_ns +| tab.snapshot.frame.present_wait_ns;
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
            try tab.solid(screen, .lanes, .{ .x = lanes.x, .y = lanes.y + lane_height * asFloat(i), .w = lanes.w, .h = 1 }, faint);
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
            try tab.solid(screen, .lanes, bar, if (e.kind == .zone) colors[e.name % colors.len] else white);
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
        // The present wait is idle time until vsync, not cost: it stays out of the table (the Wait figure above shows it).
        const wait_id = timeline.findName(profiler.present_wait_zone);
        for (events, 0..) |event, i| {
            if (event.kind != .zone) continue;
            if (wait_id != null and event.name == wait_id.?) continue;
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

    /// Places the next quad of a pool over a canvas rectangle, relative to the pool's box.
    fn solid(tab: *Tab, screen: *ui.Screen, pool: enum { graph, lanes }, rect: Rect, tint: []const u8) !void {
        const box = if (pool == .graph) tab.graphRect() else tab.lanesRect();
        const used = if (pool == .graph) &tab.graph_used else &tab.lanes_used;
        const quads: []const Id = if (pool == .graph) &tab.graph_quads else &tab.lane_quads;
        // The pools hold the worst case (`graph_pool`, `lanes_pool`).
        std.debug.assert(used.* < quads.len);
        if (used.* >= quads.len) return;
        const node = screen.node(quads[used.*]);
        used.* += 1;
        try node.set(.x, rect.x - box.x);
        try node.set(.y, rect.y - box.y);
        try node.set(.w, .{ .px = rect.w });
        try node.set(.h, .{ .px = rect.h });
        try node.set(.tint, tint);
        try node.set(.visible, true);
    }
} else struct {};

/// The history position of frame `index` when a newer frame follows it there, so its delivered time is exact.
fn exactAge(index: u64, latest: ?*const profiler.FrameStats) ?usize {
    const newest = latest orelse return null;
    const age = newest.index -| index;
    return if (age > 0 and age < profiler.global.count()) @intCast(age) else null;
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
