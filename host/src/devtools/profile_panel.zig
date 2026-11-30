//! A bounded view of DT-P history and its recorded zones. A selection owns its snapshot.
const std = @import("std");
const host = @import("../../root.zig");
const timeline = @import("../profile_timeline.zig");
const capture = @import("../profile_capture.zig");
const call_tree = @import("call_tree.zig");
const Time = @import("../dev_time.zig").Time;
const profiler = host.profiler;
const ui = host.ui;
const Id = ui.host.Id;
const Rect = ui.draw.Rect;
const RectFill = ui.draw.RectFill;
const Color = ui.draw.Color;

// The plots are the `Graph` and `Lanes` nodes of the ProfileView component (`ui/ProfileView.ui.zon`): clipped boxes
// whose bars are rect lists (`setRects`), so they draw in the window's own layer, under any window in front of it and
// inside its body, and a redraw re-emits two commands instead of laying out a node per bar. The call tree is a pool of
// `ProfileZone` rows in `Tree`. The offsets below mirror those nodes, for the hit tests in canvas pixels; the shell
// tells the tab where the view is and how tall it is.
const graph_top = 72;
const graph_height = 64;
const lanes_top = 230;
const lanes_left = 88;
const tree_top = 372;
const history_count = 120;
const rows = 6;
const lane_height = 16;
const row_height = 16;
/// The call tree's row pool: as many rows as a tall window shows; the window's height picks how many are used.
const tree_rows = 64;
/// The indent per depth, and the deepest indent, so a deep row keeps room for its name.
const indent = 10;
const max_indent = 12;
/// The shortest real time between two draws for a newer frame while following the latest: 4 Hz, like the status bar.
/// A redraw re-renders the whole dev UI (about 1 to 2 ms in Debug), so 10 Hz stays over the dev UI budget (0.5 ms per
/// frame) on a fast-presenting window.
const follow_interval_ns = 250 * std.time.ns_per_ms;

const faint = rgb(0x2B2E37);
const accent = rgb(0x3F88EA);
const warm = rgb(0xE9B949);
const white = rgb(0xFFFFFF);
const threshold_line = rgb(0xA47243);
const colors = [_]Color{ accent, rgb(0x5FC9A4), rgb(0xB68EF7), warm, rgb(0x62C2D9), rgb(0xE883A7) };
// Label tints, all `#RRGGBB` so a rewrite reuses the node's tint string.
const text_tint = "#D8DBE2";
const dim_tint = "#8E94A3";
const pick_tint = "#6AA5F2";
/// One bar per history sample and the threshold line.
const graph_pool = history_count + 1;
/// The lane separators and one bar per timeline event: the whole worst case, nothing is dropped.
const lanes_pool = rows + timeline.max_events;
/// Expanded or collapsed rows the user toggled, by name path; the least recently toggled is forgotten past this.
const expansion_slots = 256;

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
const Row = struct { indent: Id, arrow: Id, zone: Id, total: Id, self: Id, calls: Id };
const Expansion = struct { path: u64, open: bool };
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
    lane: u8,
    hovered_row: ?usize,
    tree_offset: usize,
    tree_version: u32,
    width: f32,
    height: f32,
};

pub const Tab = if (profiler.enabled) struct {
    thread_nodes: [rows]Id = undefined,
    /// The lane shown on each timeline row by the last draw.
    row_tracks: [rows]?u8 = @splat(null),
    cells: [tree_rows]Row = undefined,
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
    graph_node: Id = undefined,
    lanes_node: Id = undefined,
    /// The plots' bars, relative to their node; the nodes borrow them until the next `draw`.
    graph_rects: [graph_pool]RectFill = undefined,
    lane_rects: [lanes_pool]RectFill = undefined,
    graph_used: usize = 0,
    lanes_used: usize = 0,
    hovered: ?[2]f32 = null,
    /// Where the ProfileView sits in the shell canvas, and its size; set by the shell before `draw`.
    origin: [2]f32 = .{ 0, 0 },
    width: f32 = 328,
    height: f32 = 500,
    /// The lane whose call tree is shown: the main thread until a thread label is clicked.
    lane: u8 = 0,
    tree: call_tree.Tree = .{},
    /// The tree's shown rows, in order: the nodes whose ancestors are all expanded.
    flat: [call_tree.capacity]u16 = undefined,
    flat_len: usize = 0,
    /// The hottest path (by work, wait left out): expanded by default.
    hot: std.StaticBitSet(call_tree.capacity) = .empty,
    /// The toggles, the most recent last.
    expansions: [expansion_slots]Expansion = undefined,
    expansions_len: usize = 0,
    tree_offset: usize = 0,
    /// Bumped by a toggle, so `due` draws again.
    tree_version: u32 = 0,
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
            .lane = tab.lane,
            .hovered_row = tab.hoveredRow(),
            .tree_offset = tab.tree_offset,
            .tree_version = tab.tree_version,
            .width = tab.width,
            .height = tab.height,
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

    fn threadsRect(tab: *const Tab) Rect {
        return .{ .x = tab.origin[0], .y = tab.origin[1] + lanes_top, .w = lanes_left - 4, .h = rows * lane_height };
    }

    fn treeRect(tab: *const Tab) Rect {
        return .{ .x = tab.origin[0], .y = tab.origin[1] + tree_top, .w = tab.width, .h = asFloat(tab.visibleRows()) * row_height };
    }

    /// The call tree rows the view's height shows.
    fn visibleRows(tab: *const Tab) usize {
        const room = @max(0, tab.height - tree_top);
        return @min(tree_rows, @as(usize, @intFromFloat(room / row_height)));
    }

    /// The call tree row under the pointer.
    fn hoveredRow(tab: *const Tab) ?usize {
        const p = tab.hovered orelse return null;
        return tab.rowAt(p[0], p[1]);
    }

    /// The plotted rectangles in canvas pixels, for tests.
    pub fn plotRects(tab: *const Tab) [2]Rect {
        return .{ tab.graphRect(), tab.lanesRect() };
    }

    /// The thread labels' and the shown call tree rows' rectangles in canvas pixels, for tests.
    pub fn treeRects(tab: *const Tab) [2]Rect {
        return .{ tab.threadsRect(), tab.treeRect() };
    }

    pub fn bind(tab: *Tab, screen: *ui.Screen) !void {
        const threads = find(screen, "Threads");
        const tree = find(screen, "Tree");
        tab.graph_node = find(screen, "Graph");
        tab.lanes_node = find(screen, "Lanes");
        try screen.reserve("DtLine", rows);
        try screen.reserve("ProfileZone", tree_rows);
        for (&tab.thread_nodes, 0..) |*id, i| {
            id.* = try screen.addItem(threads, "DtLine");
            const node = screen.node(id.*);
            try node.setPositionOffset(.{ 0, lane_height * asFloat(i) });
            try node.set(.w, .{ .px = lanes_left - 4 });
            try node.set(.h, .{ .px = lane_height });
            try node.reserveText(64, null);
            try sizeTint(node);
        }
        for (&tab.cells, 0..) |*row, i| {
            const id = try screen.addItem(tree, "ProfileZone");
            try screen.node(id).setPositionOffset(.{ 0, row_height * asFloat(i) });
            const at = struct {
                fn cell(s: *ui.Screen, parent: Id, comptime name: []const u8) Id {
                    return s.runtime.findFrom(parent, name).?;
                }
            };
            row.* = .{
                .indent = at.cell(screen, id, "Indent"),
                .arrow = at.cell(screen, id, "Arrow"),
                .zone = at.cell(screen, id, "Zone"),
                .total = at.cell(screen, id, "Total"),
                .self = at.cell(screen, id, "Self"),
                .calls = at.cell(screen, id, "Calls"),
            };
            for ([_]Id{ row.zone, row.total, row.self, row.calls }) |cell| try screen.node(cell).reserveText(96, null);
            try sizeTint(screen.node(row.zone));
            try screen.node(row.arrow).set(.alpha, 0);
        }
        inline for (.{ "Threshold", "Selected", "Hw", "Counters", "Memory", "ZoneInfo", "TreeTitle/Zone" }) |name|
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
            tab.tree_offset = 0;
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

    /// A press in the view: on the graph it pins that frame, on a thread label it shows that lane's call tree, on a
    /// call tree row with children it expands or collapses it. False when the press hit none of them.
    pub fn click(tab: *Tab, x: f32, y: f32) bool {
        if (contains(tab.threadsRect(), x, y)) {
            const row: usize = @intFromFloat((y - tab.threadsRect().y) / lane_height);
            if (tab.row_tracks[@min(row, rows - 1)]) |track| if (track != tab.lane) {
                tab.lane = track;
                tab.tree_offset = 0;
            };
            return true;
        }
        if (tab.rowAt(x, y)) |row| {
            const at = tab.tree_offset + row;
            if (at < tab.flat_len and tab.tree.nodes[tab.flat[at]].kids_len > 0) tab.toggle(tab.flat[at]);
            return true;
        }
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
        if (contains(tab.treeRect(), x, y)) {
            // `dy` is positive for wheel down here, as for the console and the Tunables grid: later rows.
            if (dy > 0) tab.tree_offset = @min(tab.tree_offset + 3, tab.flat_len -| tab.visibleRows()) else tab.tree_offset -|= 3;
            return true;
        }
        if (!contains(tab.lanesRect(), x, y)) return false;
        if (dy > 0) tab.lane_offset += 1 else tab.lane_offset -|= 1;
        return true;
    }

    /// The call tree row at a canvas point.
    fn rowAt(tab: *const Tab, x: f32, y: f32) ?usize {
        const box = tab.treeRect();
        if (!contains(box, x, y)) return null;
        return @intFromFloat((y - box.y) / row_height);
    }

    /// Whether `node` shows its children: the user's last toggle of its name path, else the first two depths and the
    /// hottest path.
    fn expanded(tab: *const Tab, node: u16) bool {
        const n = tab.tree.nodes[node];
        for (tab.expansions[0..tab.expansions_len]) |e| if (e.path == n.path) return e.open;
        return n.depth < 2 or tab.hot.isSet(node);
    }

    fn toggle(tab: *Tab, node: u16) void {
        const path = tab.tree.nodes[node].path;
        const open = !tab.expanded(node);
        tab.tree_version +%= 1;
        // A toggled path moves to the end; a full list forgets its first, the least recently toggled.
        const len = tab.expansions_len;
        const drop: ?usize = for (tab.expansions[0..len], 0..) |e, i| {
            if (e.path == path) break i;
        } else if (len == expansion_slots) 0 else null;
        if (drop) |i| {
            std.mem.copyForwards(Expansion, tab.expansions[i .. len - 1], tab.expansions[i + 1 .. len]);
            tab.expansions_len -= 1;
        }
        tab.expansions[tab.expansions_len] = .{ .path = path, .open = open };
        tab.expansions_len += 1;
    }

    /// Writes the labels, the plots' rect lists and the call tree rows. Nothing allocates: the bars and the rows live
    /// in the tab, the row nodes are the pool made in `bind`.
    pub fn draw(tab: *Tab, screen: *ui.Screen) !void {
        const latest = profiler.global.recent(0);
        if (!tab.pinned) {
            tab.has_frame = latest != null;
            if (latest) |frame| tab.snapshot.take(frame);
        }
        tab.graph_used = 0;
        tab.lanes_used = 0;
        defer {
            screen.node(tab.graph_node).setRects(tab.graph_rects[0..tab.graph_used]) catch {};
            screen.node(tab.lanes_node).setRects(tab.lane_rects[0..tab.lanes_used]) catch {};
        }
        try tab.makeGraph();
        try write(screen, find(screen, "Threshold"), "{d:.1} ms", .{tab.threshold_ms});
        try label(screen, find(screen, "PauseSpike/Label"), if (tab.pause_on_spike) "Spike pause: on" else "Spike pause: off");
        try label(screen, find(screen, "GpuSync/Label"), if (profiler.global.gpu_sync) "GPU sync: on" else "GPU sync: off");
        if (!tab.has_frame) {
            try label(screen, find(screen, "Selected"), "Waiting for completed frames");
            try label(screen, find(screen, "ZoneInfo"), "");
            tab.flat_len = 0;
            try tab.makeTree(screen);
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
        try writeHw(screen, find(screen, "Hw"), frame.hw);
        try write(screen, find(screen, "Counters"), "{d} ticks  {d} draws  {d} quads  {d} KiB up  {d} dropped", .{
            frame.ticks, frame.draws, frame.quads, frame.upload_bytes / 1024, frame.zones_dropped,
        });
        try write(screen, find(screen, "Memory"), "Alloc {d} / {d} B  freed {d} B  tex {d:.1} MiB", .{
            frame.allocs, frame.alloc_bytes, frame.free_bytes, @as(f64, @floatFromInt(frame.texture_bytes_resident)) / (1024 * 1024),
        });
        const events = tab.snapshot.events[0..tab.snapshot.count];
        tab.tree.build(events, tab.lane, timeline.findName(profiler.present_wait_zone));
        tab.hot = .empty;
        var at: u16 = 0;
        while (tab.tree.hottest(&tab.tree.nodes[at])) |k| : (at = k) tab.hot.set(k);
        tab.flatten();
        try tab.makeTimeline(screen, events);
        try tab.makeTree(screen);
    }

    /// Lists the shown rows: a depth-first walk of the tree that enters expanded nodes only.
    fn flatten(tab: *Tab) void {
        tab.flat_len = 0;
        var stack: [call_tree.max_depth]struct { node: u16, next: u16 } = undefined;
        stack[0] = .{ .node = 0, .next = 0 };
        var depth: usize = 1;
        while (depth > 0) {
            const top = &stack[depth - 1];
            const kids = tab.tree.children(&tab.tree.nodes[top.node]);
            if (top.next == kids.len) {
                depth -= 1;
                continue;
            }
            const k = kids[top.next];
            top.next += 1;
            tab.flat[tab.flat_len] = k;
            tab.flat_len += 1;
            if (tab.tree.nodes[k].kids_len > 0 and tab.expanded(k)) {
                stack[depth] = .{ .node = k, .next = 0 };
                depth += 1;
            }
        }
        tab.tree_offset = @min(tab.tree_offset, tab.flat_len -| tab.visibleRows());
    }

    fn makeTree(tab: *Tab, screen: *ui.Screen) !void {
        try write(screen, find(screen, "TreeTitle/Zone"), "Call tree: {s}", .{prefix(timeline.threadName(tab.lane), 48)});
        const visible = tab.visibleRows();
        const hovered = tab.hoveredRow();
        for (&tab.cells, 0..) |row, i| {
            const at = tab.tree_offset + i;
            if (i >= visible or at >= tab.flat_len) {
                try screen.node(row.arrow).set(.alpha, 0);
                const empty = i == 0 and visible > 0 and tab.has_frame;
                try label(screen, row.zone, if (empty) "No zones on this thread in this frame" else "");
                try screen.node(row.zone).set(.tint, dim_tint);
                for ([_]Id{ row.total, row.self, row.calls }) |cell| try label(screen, cell, "");
                continue;
            }
            const n = tab.tree.nodes[tab.flat[at]];
            try screen.node(row.indent).set(.w, .{ .px = indent * asFloat(@min(n.depth, max_indent)) });
            const arrow = screen.node(row.arrow);
            if (n.kids_len == 0) {
                try arrow.set(.alpha, 0);
            } else {
                try arrow.set(.alpha, 255);
                try arrow.set(.region, if (tab.expanded(tab.flat[at])) .{ 112, 0, 16, 16 } else .{ 96, 0, 16, 16 });
            }
            const name = prefix(timeline.name(n.name), 90);
            if (n.wait) try write(screen, row.zone, "{s} (wait)", .{name}) else try label(screen, row.zone, name);
            try screen.node(row.zone).set(.tint, if (hovered == i) pick_tint else if (n.wait) dim_tint else text_tint);
            try write(screen, row.total, "{d:.3}", .{profiler.ms(n.total_ns)});
            try write(screen, row.self, "{d:.3}", .{profiler.ms(n.self_ns)});
            try write(screen, row.calls, "{d}", .{n.calls});
        }
    }

    /// The tree node of the hovered call tree row, whose bars the timeline highlights.
    fn hoveredNode(tab: *const Tab) ?u16 {
        const row = tab.hoveredRow() orelse return null;
        const at = tab.tree_offset + row;
        return if (at < tab.flat_len) tab.flat[at] else null;
    }

    fn makeGraph(tab: *Tab) !void {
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
            try tab.solid(.graph, .{ .x = graph.x + step * asFloat(i), .y = graph.y + graph.h - h, .w = @max(1, step - 1), .h = h }, if (selected) white else if (ms > tab.threshold_ms) warm else accent);
        }
        const y = graph.y + graph.h * (1 - @as(f32, @floatCast(tab.threshold_ms / top)));
        try tab.solid(.graph, .{ .x = graph.x, .y = y, .w = graph.w, .h = 1 }, threshold_line);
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
        for (tab.thread_nodes, &tab.row_tracks, 0..) |id, *shown, i| {
            const track = iter.next();
            const thread = if (track) |n| timeline.threadName(n) else "";
            try label(screen, id, thread);
            try screen.node(id).set(.tint, if (track != null and track.? == tab.lane) pick_tint else text_tint);
            shown.* = if (track) |n| @intCast(n) else null;
            if (track) |n| indices[n] = i;
            try tab.solid(.lanes, .{ .x = lanes.x, .y = lanes.y + lane_height * asFloat(i), .w = lanes.w, .h = 1 }, faint);
        }
        const picked = tab.hoveredNode();
        var hover: ?capture.Event = null;
        for (events, 0..) |e, at| {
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
            const lit = picked != null and e.thread == tab.lane and tab.tree.event_node[at] == picked.?;
            try tab.solid(.lanes, bar, if (lit or e.kind != .zone) white else colors[e.name % colors.len]);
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

    /// Adds a bar to a plot's rect list, from a canvas rectangle to the plot node's own pixels.
    fn solid(tab: *Tab, plot: enum { graph, lanes }, rect: Rect, tint: Color) !void {
        const box = if (plot == .graph) tab.graphRect() else tab.lanesRect();
        const used = if (plot == .graph) &tab.graph_used else &tab.lanes_used;
        const bars: []RectFill = if (plot == .graph) &tab.graph_rects else &tab.lane_rects;
        // The lists hold the worst case (`graph_pool`, `lanes_pool`).
        std.debug.assert(used.* < bars.len);
        if (used.* >= bars.len) return;
        bars[used.*] = .{ .rect = .{ .x = rect.x - box.x, .y = rect.y - box.y, .w = rect.w, .h = rect.h }, .tint = tint };
        used.* += 1;
    }
} else struct {};

/// The history position of frame `index` when a newer frame follows it there, so its delivered time is exact.
fn exactAge(index: u64, latest: ?*const profiler.FrameStats) ?usize {
    const newest = latest orelse return null;
    const age = newest.index -| index;
    return if (age > 0 and age < profiler.global.count()) @intCast(age) else null;
}

/// A write of a tint that differs from the node's sizes its tint string once; later `#RRGGBB` writes reuse it.
fn sizeTint(node: ui.host.NodeHandle) !void {
    try node.set(.tint, "#000000");
    try node.set(.tint, text_tint);
}

fn rgb(comptime hex: u24) Color {
    return .{ .r = @truncate(hex >> 16), .g = @truncate(hex >> 8), .b = @truncate(hex), .a = 255 };
}

/// The selected frame's hardware counters; `~` marks estimates the kernel scaled from multiplexed counting.
fn writeHw(screen: *ui.Screen, id: Id, hw: profiler.Hw) !void {
    if (!hw.valid) return label(screen, id, "HW counters N/A");
    const mark = if (hw.multiplexed) "~" else "";
    var buffer: [160]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    const parts = [_]struct { []const u8, ?f64, []const u8 }{
        .{ "IPC ", hw.ipc(), "" },
        .{ "  BR miss ", hw.percent(.branch_misses, .branches), "%" },
        .{ "  L1d miss ", hw.percent(.l1d_miss, .l1d_loads), "%" },
        .{ "  LLC miss ", hw.percent(.llc_miss, .llc_ref), "%" },
    };
    for (parts) |part| {
        out.writeAll(part[0]) catch break;
        if (part[1]) |v| out.print("{s}{d:.2}{s}", .{ mark, v, part[2] }) catch break else out.writeAll("N/A") catch break;
    }
    try label(screen, id, out.buffered());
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

test "devtools panel call tree expansions forget the least recently toggled path, not a repeated one" {
    if (profiler.enabled) {
        const tab = try std.testing.allocator.create(Tab);
        defer std.testing.allocator.destroy(tab);
        tab.* = .{};
        const count = expansion_slots + 2;
        tab.tree.len = count;
        // Deep rows off the hottest path: collapsed until toggled.
        for (tab.tree.nodes[0..count], 0..) |*n, i| n.* = .{ .name = @intCast(i), .depth = 5, .path = i + 1 };
        for (0..expansion_slots) |i| tab.toggle(@intCast(i));
        try std.testing.expectEqual(expansion_slots, tab.expansions_len);
        // Toggling row 0 again closes it and makes it the most recent: the next new path forgets row 1 instead.
        tab.toggle(0);
        try std.testing.expect(!tab.expanded(0));
        tab.toggle(expansion_slots);
        try std.testing.expectEqual(expansion_slots, tab.expansions_len);
        try std.testing.expect(tab.expanded(expansion_slots));
        try std.testing.expect(!tab.expanded(1));
        try std.testing.expect(tab.expanded(2));
        tab.toggle(0);
        try std.testing.expect(tab.expanded(0));
        tab.toggle(expansion_slots + 1);
        try std.testing.expect(!tab.expanded(2));
        try std.testing.expect(tab.expanded(0) and tab.expanded(3));
        for (tab.expansions[0..tab.expansions_len], 0..) |e, i| for (tab.expansions[0..i]) |o| try std.testing.expect(o.path != e.path);
    }
}
