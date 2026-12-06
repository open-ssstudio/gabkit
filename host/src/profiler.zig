//! Frame profiler: scoped CPU timelines, frame counters and the zero-dependency overlay.
//! The frame thread drains fixed single-producer rings and owns the history, budgets and captures.
const std = @import("std");
const sdl = @import("sdl");
const dev = @import("gpu/device.zig");
const gpu_timing = dev.gpu_timing;
const batch = @import("gpu/batch.zig");
const draw = @import("gk_ui").draw;
const timeline = @import("profile_timeline.zig");
const data = @import("profile_capture.zig");
const profile_writer = @import("profile_writer.zig");
const hwc = @import("hw_counters.zig");
const cache = @import("cache_topology.zig");

pub const enabled = @import("host_options").profiler;
/// Hardware counter access for tools and tests (status, info, topology).
pub const hardware = @import("hw_counters.zig");
pub const caches = @import("cache_topology.zig");
/// Maximum configured frames kept (four seconds at 60 Hz).
pub const ring_len = timeline.history_len;
pub const Config = timeline.Config;
var config: Config = .{};
/// Distinct scope names per frame; more are counted in `scopes_dropped` and not timed.
pub const max_scopes = 24;

/// The timeline zone around each blocking present call (the swapchain acquire and the presenting submit). The profiler
/// panel and `gk-ctl profile top` label it a wait and exclude it from cost; `gk-prof summary` reports it as a wait.
pub const present_wait_zone = data.present_wait_zone;

pub fn nowNs() u64 {
    return sdl.SDL_GetTicksNS();
}

/// Per-scope totals for a frame. `hw` sums the hardware counter deltas of the `hw_calls` calls that were counted, and
/// `hw_mask` holds the events complete in every one of those calls; `items` is what all the scope's calls declared with
/// `Scoped.items` and `hw_items` what the counted calls declared, the denominator of the per-item hardware ratios.
pub const ScopeTime = struct {
    name: []const u8 = "",
    ns: u64 = 0,
    calls: u32 = 0,
    hw_calls: u32 = 0,
    items: u64 = 0,
    hw_items: u64 = 0,
    hw: hwc.Counts = hwc.no_counts,
    hw_mask: u16 = 0,

    inline fn add(s: *ScopeTime, ns: u64, counted: ?hwc.Delta, item_count: u64) void {
        s.ns +|= ns;
        s.calls +|= 1;
        s.items +|= item_count;
        if (counted) |c| {
            s.hw_mask = if (s.hw_calls == 0) c.mask else s.hw_mask & c.mask;
            s.hw_calls +|= 1;
            s.hw_items +|= item_count;
            for (&s.hw, c.counts) |*total, v| total.* +|= v;
        }
    }
};

/// One allocation tag's activity in a frame: successful allocations and frees (growth counts as an allocation, shrinking
/// as a free) through the tag's `CountingAllocator`s, and the bytes live under the tag at the end of the frame.
pub const TagAlloc = struct {
    name: []const u8 = "",
    allocs: u64 = 0,
    frees: u64 = 0,
    live_bytes: u64 = 0,
};
pub const max_tags = timeline.max_tags;

/// Render stages with their own hardware counters (`stage`, docs/host.md "Hardware counters", Render stages).
pub const Stage = data.Stage;
pub const stage_count = data.stage_count;

/// One stage's counters in a frame, like `ScopeTime`: `calls` counts the times the stage ran with counting on, `hw_calls`
/// the ones that yielded a counted interval (a call is not counted when the scope stack is full or no counted interval
/// came back), `mask` the events complete in every counted call and `counts` the counted calls' sums. `calls == 0`: the
/// stage did not run. The sums cover the whole stage only when `hw_calls == calls`.
pub const StageHw = struct {
    calls: u32 = 0,
    hw_calls: u32 = 0,
    mask: u16 = 0,
    counts: hwc.Counts = hwc.no_counts,

    inline fn add(s: *StageHw, d: ?hwc.Delta) void {
        s.calls +|= 1;
        const c = d orelse return;
        s.mask = if (s.hw_calls == 0) c.mask else s.mask & c.mask;
        s.hw_calls +|= 1;
        for (&s.counts, c.counts) |*total, v| total.* +|= v;
    }

    /// The count of `e` over the whole stage, or null when the stage did not run, a call was not counted or `e` was not
    /// counted completely.
    pub fn count(s: StageHw, e: hwc.Event) ?u64 {
        return if (s.calls != 0 and s.hw_calls == s.calls and s.mask & hwc.bit(e) != 0) s.counts[@intFromEnum(e)] else null;
    }
};

/// A frame's hardware counter deltas for the frame thread. `valid` is false when the counters are unavailable.
pub const Hw = struct {
    valid: bool = false,
    /// A counter group was multiplexed by the kernel and its counts are scaled estimates.
    multiplexed: bool = false,
    /// `hw_counters.Event` bits that were counted.
    mask: u16 = 0,
    counts: hwc.Counts = hwc.no_counts,

    /// The count of `e`, or null when it was not counted completely.
    pub fn count(h: Hw, e: hwc.Event) ?u64 {
        return if (h.valid and h.mask & hwc.bit(e) != 0) h.counts[@intFromEnum(e)] else null;
    }

    pub fn ipc(h: Hw) ?f64 {
        return if (h.has(.instructions, .cycles)) hwc.ipc(&h.counts) else null;
    }

    /// `miss` over `total` in percent, from the same PMUs, or null.
    pub fn percent(h: Hw, miss: hwc.Event, total: hwc.Event) ?f64 {
        return if (h.has(miss, total)) hwc.percent(&h.counts, miss, total) else null;
    }

    fn has(h: Hw, a: hwc.Event, b: hwc.Event) bool {
        return h.valid and h.mask & (hwc.bit(a) | hwc.bit(b)) == hwc.bit(a) | hwc.bit(b);
    }
};

/// What one frame cost. Times are nanoseconds. `gpu_ns` is an approximation, see `Profiler.gpu_sync`.
pub const FrameStats = struct {
    index: u64 = 0,
    /// Wall time from the previous frame's start to this one's: the delivered time of the previous frame (N-1), not of this
    /// one. Frame N's own delivered time is `recent(N+1).frame_ns`, see `Profiler.deliveredNs`.
    frame_ns: u64 = 0,
    /// CPU work: the game's `tick`s and `frame` callbacks, including the drawer's CPU work and its fence waits
    /// (`fence_wait_ns`), minus `present_wait_ns`.
    cpu_ns: u64 = 0,
    ticks: u32 = 0,
    // The drawer's stages of the last present in the frame.
    setup_ns: u64 = 0,
    prepare_ns: u64 = 0,
    staging_ns: u64 = 0,
    acquire_ns: u64 = 0,
    encode_ns: u64 = 0,
    submit_ns: u64 = 0,
    /// Time the CPU blocked waiting for a frame's fence: when this is large the GPU is the bottleneck. Exact.
    fence_wait_ns: u64 = 0,
    /// Time the drawer blocked in the swapchain acquire and in the submit that presents, until the display released a
    /// frame (vsync, the compositor or GPU back-pressure). Idle time, not cost: `cpu_ns` excludes it, and for frame N
    /// `frame_ns(N+1)` is about `cpu_ns(N) + present_wait_ns(N)` plus ~30 us of host loop. Zone `present_wait_zone`.
    present_wait_ns: u64 = 0,
    /// Approximate GPU time of a frame: from its submit to the moment we saw its fence signalled, so at most one
    /// frame late (and including queueing and presentation). SDL GPU exposes no timestamp queries. Zero when no
    /// fence was seen this frame.
    gpu_ns: u64 = 0,
    draws: u32 = 0,
    vertices: u32 = 0,
    quads: u32 = 0,
    /// Sprite and particle instances drawn from storage buffers.
    instances: u32 = 0,
    /// Atlas glyph regions, deferred textures and region tables uploaded.
    uploads: u32 = 0,
    /// Everything copied to the GPU: vertices, paints, instances, particles, atlas pixels, deferred textures.
    upload_bytes: u64 = 0,
    textures_created: u32 = 0,
    texture_bytes_created: u64 = 0,
    /// GPU memory of the drawer's textures and atlas pages now.
    texture_bytes_resident: u64 = 0,
    atlas_pages: u32 = 0,
    /// Draws whose material differs from the previous draw's: each is a batching break (docs/host.md, "Sprite materials").
    material_switches: u32 = 0,
    /// Passes of the post chain (bloom levels and the composite); 0 with post off.
    post_passes: u32 = 0,
    /// Light passes, including contributor passes, and the lights drawn (docs/host.md, "2D lighting").
    light_passes: u32 = 0,
    lights: u32 = 0,
    /// Lights over the tier's cap that were not drawn.
    lights_dropped: u32 = 0,
    shadow_occluders_dropped: u32 = 0,
    shadow_segments_dropped: u32 = 0,
    light_contributors_skipped: u32 = 0,
    command_buffers: u32 = 0,
    submits: u32 = 0,
    /// GPU creates or submits that broke the frame-boundary rule (docs/host.md); always zero in a correct game.
    violations: u32 = 0,
    presents: u32 = 0,
    scope_count: u8 = 0,
    scopes_dropped: u32 = 0,
    /// Retained for source and wire compatibility. Worker scopes now go to their own lanes.
    scopes_foreign: u32 = 0,
    scopes: [max_scopes]ScopeTime = @splat(.{}),
    allocs: u64 = 0,
    alloc_bytes: u64 = 0,
    frees: u64 = 0,
    free_bytes: u64 = 0,
    alloc_violation: bool = false,
    /// Per-tag allocation counts of the frame: the first `max_tags` tags, ascending by label id (a hash slot of the name, so
    /// which tags overflow is arbitrary but stable). A tag that has allocated at some point is listed in every later frame, with zero counts when
    /// it was quiet; `tags_dropped` counts the tags that did not fit.
    tag_count: u8 = 0,
    tags_dropped: u8 = 0,
    tags: [max_tags]TagAlloc = @splat(.{}),
    zones_dropped: u32 = 0,
    gpu_sync: bool = false,
    gpu_split: bool = false,
    start_ns: u64 = 0,
    has_timeline: bool = false,
    hw: Hw = .{},
    /// Per-stage hardware counters, indexed by `Stage`.
    stages: [stage_count]StageHw = @splat(.{}),
};

/// What the drawer reports for a present.
pub const PresentSample = struct {
    setup_ns: u64 = 0,
    prepare_ns: u64 = 0,
    staging_ns: u64 = 0,
    acquire_ns: u64 = 0,
    encode_ns: u64 = 0,
    submit_ns: u64 = 0,
    draws: usize = 0,
    vertices: usize = 0,
    quads: usize = 0,
    instances: usize = 0,
    uploads: usize = 0,
    upload_bytes: u64 = 0,
    resident_bytes: u64 = 0,
    atlas_pages: usize = 0,
    material_switches: usize = 0,
    post_passes: usize = 0,
    light_passes: usize = 0,
    lights: usize = 0,
    lights_dropped: usize = 0,
    shadow_occluders_dropped: usize = 0,
    shadow_segments_dropped: usize = 0,
    light_contributors_skipped: usize = 0,
};

/// End on the originating thread, in reverse order of creation.
pub const Scoped = if (enabled) struct {
    span: timeline.Span = .{},
    legacy_name: ?[]const u8 = null,
    start: u64 = 0,
    hw: hwc.Slot = .{},
    item_count: u64 = 0,

    /// Declares how many items this scope processed (cumulative over calls of the same scope name); the profiler
    /// reports counter deltas per item. Needs `var s = scope(...)`.
    pub inline fn items(s: *Scoped, n: u64) void {
        s.item_count +|= n;
    }

    pub inline fn end(s: Scoped) void {
        const elapsed = timeline.endSpan(s.span);
        if (s.legacy_name) |name| {
            const counted = hwc.scopeEnd(s.hw);
            if (timeline.mainActive()) global.addScope(name, s.span.labelId(), elapsed orelse timeline.nowNs() -| s.start, counted, s.item_count);
        }
    }
} else struct {
    pub inline fn items(_: *Scoped, _: u64) void {}
    pub inline fn end(_: Scoped) void {}
};

/// End on the thread that began it, in reverse order of creation, like `Scoped`.
pub const StageScope = if (enabled) struct {
    slot: hwc.Slot = .{},
    id: Stage = @enumFromInt(0),

    pub inline fn end(s: StageScope) void {
        if (s.slot.index == 0) return;
        stageEnd(s);
    }
} else struct {
    pub inline fn end(_: StageScope) void {}
};

/// Counts the calling frame thread's hardware counters over a render stage into `FrameStats.stages` (a call between
/// `beginFrame` and `endFrame`; calls of one stage in a frame add up). The host brackets its drawer and 3D stages with it
/// (`Stage`). Compiled out with the profiler. With the profiler on and per-scope counting not available (counters closed
/// or failed, no x86-64 `rdpmc`, off the frame thread), a scope costs two tests to begin and one to end; counting costs
/// two counter reads, so keep it to stages, not per-item work.
pub inline fn stage(comptime id: Stage) StageScope {
    if (!enabled) return .{};
    if (!hwc.scopesCount() or !timeline.mainActive()) return .{};
    return stageBegin(id);
}

// The counting paths stay out of line, so the inlined part in a caller is only the tests.
noinline fn stageBegin(id: Stage) StageScope {
    return .{ .slot = hwc.scopeBegin(), .id = id };
}

noinline fn stageEnd(s: StageScope) void {
    global.addStage(s.id, hwc.scopeEnd(s.slot));
}

/// Names are program-lifetime UTF-8 strings, normally literals. Main-thread scopes also feed the legacy totals.
pub inline fn scope(name: []const u8) Scoped {
    if (!enabled) return .{};
    const span = timeline.begin(name);
    const main = timeline.mainThread();
    return .{
        .span = span,
        .legacy_name = if (main) name else null,
        .start = if (span.valid()) span.start_ns else timeline.nowNs(),
        .hw = if (main and timeline.mainActive()) hwc.scopeBegin() else .{},
    };
}

pub const begin = scope;

/// A timeline zone that leaves the 24 legacy scope slots available to the game.
pub inline fn zone(comptime name: []const u8) Scoped {
    if (!enabled) return .{};
    return .{ .span = timeline.begin(name) };
}

/// Registers the calling thread for its lifetime. A thread that starts recording first is named "worker".
pub inline fn registerThread(name: []const u8) void {
    if (enabled) timeline.registerThread(name);
}

/// Releases the worker lane and disables implicit registration until the next explicit registration.
pub inline fn unregisterThread() void {
    if (enabled) timeline.unregisterThread();
}

/// Ends the worker's current job. Counts and clears any unfinished zones on the calling worker.
pub inline fn workerIdle() void {
    if (enabled) timeline.workerIdle();
}

/// Prepare storage before game callbacks or workers start. Run on the frame thread.
pub fn init(options: Config) !void {
    if (!enabled) return;
    try options.validate();
    const ring = try std.heap.page_allocator.alloc(FrameStats, options.history_frames);
    errdefer std.heap.page_allocator.free(ring);
    const new_overlay = if (overlay_state == null) try createOverlay() else null;
    errdefer if (new_overlay) |state| std.heap.page_allocator.destroy(state);
    try timeline.prepareMainWith(options);
    if (new_overlay) |state| overlay_state = state;
    hwc.open();
    std.heap.page_allocator.free(global.ring);
    global = .{ .ring = ring, .overlay = global.overlay, .gpu_sync = global.gpu_sync, .gpu_split = global.gpu_split, .uncap = global.uncap };
    config = options;
}

pub fn deinit() void {
    if (!enabled) return;
    if (capture.armed or capture.reserved) cancelCapture();
    capture.join();
    global.deinit();
    if (overlay_state) |state| std.heap.page_allocator.destroy(state);
    overlay_state = null;
    timeline.deinitMain();
    hwc.close();
    config = .{};
}

pub fn prepareMainThread() void {
    if (!enabled) return;
    hwc.open();
    timeline.prepareMain();
    if (overlay_state == null) overlay_state = createOverlay() catch null;
    if (global.ring.len == 0) {
        global.ring = std.heap.page_allocator.alloc(FrameStats, config.history_frames) catch return;
    }
}

fn createOverlay() !*Overlay {
    const state = try std.heap.page_allocator.create(Overlay);
    state.len = 0;
    return state;
}

pub inline fn mark(name: []const u8) void {
    if (enabled) timeline.point(name, .mark, 0);
}

/// Appends one finite sample to a game-defined counter track. Accepts integers and floats.
pub inline fn plot(name: []const u8, value: anytype) void {
    if (!enabled) return;
    const number: f64 = switch (@typeInfo(@TypeOf(value))) {
        .int, .comptime_int => @floatFromInt(value),
        .float, .comptime_float => @floatCast(value),
        else => @compileError("profiler.plot needs an integer or float"),
    };
    if (std.math.isFinite(number)) timeline.point(name, .plot, number);
}

/// Why the hardware counters are off, for messages; empty while they work.
pub fn hardwareReason() []const u8 {
    return if (enabled) hwc.reason() else "profiler not compiled in";
}

var regions: if (enabled) cache.Regions else void = if (enabled) .{} else {};

/// Reports the size of a named memory region (a table, a pool, a texture set) so the overlay and `gk-ctl profile` can
/// say which CPU cache level it fits in. Frame thread only, each frame or when the size changes (a call from another
/// thread is ignored, and asserts in Debug); `name` must live for the process. Up to 32 regions; further new names are
/// ignored. No allocation.
pub inline fn memoryRegion(name: []const u8, bytes: u64) void {
    if (!enabled) return;
    const main = timeline.mainThread();
    std.debug.assert(main);
    if (main) _ = regions.set(name, bytes);
}

pub const Metric = enum {
    frame_ms,
    cpu_ms,
    gpu_ms,
    fence_wait_ms,
    present_wait_ms,
    setup_ms,
    prepare_ms,
    staging_ms,
    acquire_ms,
    encode_ms,
    submit_ms,
    ticks,
    draws,
    vertices,
    quads,
    instances,
    uploads,
    upload_bytes,
    textures_created,
    texture_bytes_created,
    texture_bytes_resident,
    atlas_pages,
    material_switches,
    post_passes,
    light_passes,
    lights,
    lights_dropped,
    command_buffers,
    submits,
    violations,
    shadow_occluders_dropped,
    shadow_segments_dropped,
    light_contributors_skipped,
    allocs,
    alloc_bytes,
    frees,
    free_bytes,
    cycles,
    instructions,
    ipc,
    branches,
    branch_miss,
    branch_miss_pct,
    l1d_loads,
    l1d_miss,
    l1d_miss_pct,
    llc_ref,
    llc_miss,
    llc_miss_pct,
    dtlb_miss,
};

pub const Agg = enum { last, avg, max, p95 };

pub const Op = enum {
    lt,
    le,
    gt,
    ge,
    eq,

    pub fn holds(op: Op, got: f64, want: f64) bool {
        return switch (op) {
            .lt => got < want,
            .le => got <= want,
            .gt => got > want,
            .ge => got >= want,
            .eq => got == want,
        };
    }

    pub fn symbol(op: Op) []const u8 {
        return switch (op) {
            .lt => "<",
            .le => "<=",
            .gt => ">",
            .ge => ">=",
            .eq => "==",
        };
    }
};

/// Checks metric syntax before recording starts. Named metrics are resolved when measured.
pub fn knownMetric(name: []const u8) bool {
    for ([_][]const u8{ "scope:", "zone:", "plot:", "stage:", "allocs:", "frees:" }) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return name.len > prefix.len;
    }
    return std.meta.stringToEnum(Metric, name) != null;
}

pub fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

/// One frame's value of a metric: `frame_ms`, `draws`, ... or `scope:NAME` (the scope's milliseconds).
pub fn metricValue(f: *const FrameStats, name: []const u8) ?f64 {
    return readMetric(f, name) catch null;
}

const MetricError = error{ UnknownMetric, DataDropped, Unavailable };

/// Hardware counter metrics need the events they derive from; a frame without them is unavailable, never zero.
fn hwMetric(f: *const FrameStats, metric: Metric) MetricError!f64 {
    const E = hwc.Event;
    const need: u16 = switch (metric) {
        .cycles => hwc.bit(.cycles),
        .instructions => hwc.bit(.instructions),
        .ipc => hwc.bit(.cycles) | hwc.bit(.instructions),
        .branches => hwc.bit(.branches),
        .branch_miss => hwc.bit(.branch_misses),
        .branch_miss_pct => hwc.bit(.branches) | hwc.bit(.branch_misses),
        .l1d_loads => hwc.bit(.l1d_loads),
        .l1d_miss => hwc.bit(.l1d_miss),
        .l1d_miss_pct => hwc.bit(.l1d_loads) | hwc.bit(.l1d_miss),
        .llc_ref => hwc.bit(.llc_ref),
        .llc_miss => hwc.bit(.llc_miss),
        .llc_miss_pct => hwc.bit(.llc_ref) | hwc.bit(.llc_miss),
        .dtlb_miss => hwc.bit(.dtlb_miss),
        else => unreachable,
    };
    if (!f.hw.valid or f.hw.mask & need != need) return error.Unavailable;
    const c = &f.hw.counts;
    const at = struct {
        fn get(counts: *const hwc.Counts, e: E) f64 {
            return @floatFromInt(counts[@intFromEnum(e)]);
        }
    }.get;
    return switch (metric) {
        .cycles => at(c, .cycles),
        .instructions => at(c, .instructions),
        .ipc => hwc.ipc(c),
        .branches => at(c, .branches),
        .branch_miss => at(c, .branch_misses),
        .branch_miss_pct => hwc.percent(c, .branch_misses, .branches),
        .l1d_loads => at(c, .l1d_loads),
        .l1d_miss => at(c, .l1d_miss),
        .l1d_miss_pct => hwc.percent(c, .l1d_miss, .l1d_loads),
        .llc_ref => at(c, .llc_ref),
        .llc_miss => at(c, .llc_miss),
        .llc_miss_pct => hwc.percent(c, .llc_miss, .llc_ref),
        .dtlb_miss => at(c, .dtlb_miss),
        else => unreachable,
    };
}

fn readMetric(f: *const FrameStats, name: []const u8) MetricError!f64 {
    // `stage:NAME`: the stage's user-space instructions in the frame, unavailable when it was not counted.
    if (std.mem.startsWith(u8, name, "stage:")) {
        const id = std.meta.stringToEnum(Stage, name["stage:".len..]) orelse return error.UnknownMetric;
        const instructions = f.stages[@intFromEnum(id)].count(.instructions) orelse return error.Unavailable;
        return @floatFromInt(instructions);
    }
    // `allocs:TAG` and `frees:TAG`: the frame's counted allocations or frees under an allocation tag.
    for ([_][]const u8{ "allocs:", "frees:" }) |prefix| if (std.mem.startsWith(u8, name, prefix)) {
        const want = name[prefix.len..];
        // Only a name an allocator has tagged is a tag: a zone, scope or plot name is not one, however it is spelled.
        const id = timeline.findName(want) orelse return error.UnknownMetric;
        if (!timeline.isTagged(id)) return error.UnknownMetric;
        for (f.tags[0..f.tag_count]) |t| if (std.mem.eql(u8, t.name, want)) return @floatFromInt(if (prefix[0] == 'a') t.allocs else t.frees);
        return if (f.tags_dropped == 0) 0 else error.DataDropped;
    };
    if (std.mem.startsWith(u8, name, "scope:")) {
        const want = name["scope:".len..];
        _ = timeline.findName(want) orelse return error.UnknownMetric;
        for (f.scopes[0..f.scope_count]) |s| if (std.mem.eql(u8, s.name, want)) return ms(s.ns);
        return if (f.scopes_dropped == 0) 0 else error.DataDropped;
    }
    if (std.mem.startsWith(u8, name, "zone:")) {
        const id = timeline.findName(name["zone:".len..]) orelse return error.UnknownMetric;
        var total: ?u64 = null;
        if (enabled and f.has_timeline) for (timeline.recent(f.index).slice()) |event| {
            if (event.kind == .zone and event.name == id)
                total = (total orelse 0) +| (event.end_ns - event.start_ns);
        };
        return if (total) |ns| ms(ns) else if (f.zones_dropped == 0) 0 else error.DataDropped;
    }
    if (std.mem.startsWith(u8, name, "plot:")) {
        const id = timeline.findName(name["plot:".len..]) orelse return error.UnknownMetric;
        var newest: u64 = 0;
        var value: ?f64 = null;
        if (enabled and f.has_timeline) for (timeline.recent(f.index).slice()) |event| {
            if (event.kind == .plot and event.start_ns >= newest and event.name == id) {
                newest = event.start_ns;
                value = event.value;
            }
        };
        return value orelse if (f.zones_dropped == 0) 0 else error.DataDropped;
    }
    const metric = std.meta.stringToEnum(Metric, name) orelse return error.UnknownMetric;
    return switch (metric) {
        .frame_ms => ms(f.frame_ns),
        .cpu_ms => ms(f.cpu_ns),
        .gpu_ms => ms(f.gpu_ns),
        .fence_wait_ms => ms(f.fence_wait_ns),
        .present_wait_ms => ms(f.present_wait_ns),
        .setup_ms => ms(f.setup_ns),
        .prepare_ms => ms(f.prepare_ns),
        .staging_ms => ms(f.staging_ns),
        .acquire_ms => ms(f.acquire_ns),
        .encode_ms => ms(f.encode_ns),
        .submit_ms => ms(f.submit_ns),
        .ticks => @floatFromInt(f.ticks),
        .draws => @floatFromInt(f.draws),
        .vertices => @floatFromInt(f.vertices),
        .quads => @floatFromInt(f.quads),
        .instances => @floatFromInt(f.instances),
        .uploads => @floatFromInt(f.uploads),
        .upload_bytes => @floatFromInt(f.upload_bytes),
        .textures_created => @floatFromInt(f.textures_created),
        .texture_bytes_created => @floatFromInt(f.texture_bytes_created),
        .texture_bytes_resident => @floatFromInt(f.texture_bytes_resident),
        .atlas_pages => @floatFromInt(f.atlas_pages),
        .material_switches => @floatFromInt(f.material_switches),
        .post_passes => @floatFromInt(f.post_passes),
        .light_passes => @floatFromInt(f.light_passes),
        .lights => @floatFromInt(f.lights),
        .lights_dropped => @floatFromInt(f.lights_dropped),
        .shadow_occluders_dropped => @floatFromInt(f.shadow_occluders_dropped),
        .shadow_segments_dropped => @floatFromInt(f.shadow_segments_dropped),
        .light_contributors_skipped => @floatFromInt(f.light_contributors_skipped),
        .command_buffers => @floatFromInt(f.command_buffers),
        .submits => @floatFromInt(f.submits),
        .violations => @floatFromInt(f.violations),
        .allocs => @floatFromInt(f.allocs),
        .alloc_bytes => @floatFromInt(f.alloc_bytes),
        .frees => @floatFromInt(f.frees),
        .free_bytes => @floatFromInt(f.free_bytes),
        .cycles, .instructions, .ipc, .branches, .branch_miss, .branch_miss_pct, .l1d_loads, .l1d_miss, .l1d_miss_pct, .llc_ref, .llc_miss, .llc_miss_pct, .dtlb_miss => hwMetric(f, metric),
    };
}

pub const Profiler = struct {
    ring: []FrameStats = &.{},
    scope_slots: [if (enabled) timeline.max_names else 0]u8 = @splat(0),
    /// Frames finished so far; the newest is `ring[(finished - 1) % ring_len]`.
    finished: u64 = 0,
    cur: FrameStats = .{},
    in_frame: bool = false,
    frame_start: u64 = 0,
    prev_start: u64 = 0,
    base: dev.Counters = .{},
    /// The overlay is shown (F3, or `gk-ctl profile show`); a game draws it with `host.profiler.overlay`.
    overlay: bool = false,
    /// Wait for each frame's fence right after its submit, which measures `gpu_ns` exactly (to the fence) but stops the
    /// CPU from running ahead of the GPU: use it to find out how long the GPU takes, not to measure the frame rate.
    gpu_sync: bool = false,
    /// Experimental pass group timings. Requires gpu_sync.
    gpu_split: bool = false,
    /// Present without a frame cap (immediate or mailbox) so the GPU keeps its clock up: set by `gk-ctl profile uncap-on`, and implied by
    /// `gpu_sync`. See `measuring` and docs/dev-loop.md "Measuring GPU time".
    uncap: bool = false,

    /// A GPU measurement is on, so the host should present uncapped (`gpu.clock.sync`).
    pub fn measuring(p: *const Profiler) bool {
        return enabled and (p.gpu_sync or p.uncap);
    }

    pub fn deinit(p: *Profiler) void {
        if (!enabled) return;
        std.heap.page_allocator.free(p.ring);
        p.* = .{};
    }

    /// Start of the game's callbacks for one frame.
    pub inline fn beginFrame(p: *Profiler) void {
        if (enabled) p.beginEnabledFrame();
    }

    fn beginEnabledFrame(p: *Profiler) void {
        if (p.ring.len == 0) {
            if (p == &global) {
                prepareMainThread();
                if (p.ring.len == 0) return;
            } else {
                p.ring = std.heap.page_allocator.alloc(FrameStats, ring_len) catch return;
            }
        }
        const now = timeline.nowNs();
        p.cur = .{ .index = p.finished, .start_ns = now };
        p.cur.frame_ns = if (p.prev_start == 0) 0 else now -| p.prev_start;
        p.prev_start = now;
        p.frame_start = now;
        p.base = dev.counters;
        if (p == &global) {
            hwc.open();
            timeline.beginMain();
            @memset(&p.scope_slots, 0);
            hwc.frameBegin();
        }
        p.in_frame = true;
    }

    pub inline fn setTicks(p: *Profiler, ticks: u32) void {
        if (enabled) p.cur.ticks = ticks;
    }

    /// The drawer reports each present; a frame with several (a screenshot) sums the counters and keeps the last stages.
    pub fn present(p: *Profiler, s: PresentSample) void {
        if (!enabled or !p.in_frame) return;
        const f = &p.cur;
        f.setup_ns = s.setup_ns;
        f.prepare_ns = s.prepare_ns;
        f.staging_ns = s.staging_ns;
        f.acquire_ns = s.acquire_ns;
        f.encode_ns = s.encode_ns;
        f.submit_ns = s.submit_ns;
        f.draws += @intCast(s.draws);
        f.vertices += @intCast(s.vertices);
        f.quads += @intCast(s.quads);
        f.instances += @intCast(s.instances);
        f.uploads += @intCast(s.uploads);
        f.upload_bytes += s.upload_bytes;
        f.texture_bytes_resident = s.resident_bytes;
        f.atlas_pages = @intCast(s.atlas_pages);
        f.material_switches += @intCast(s.material_switches);
        f.post_passes += @intCast(s.post_passes);
        f.light_passes += @intCast(s.light_passes);
        f.lights += @intCast(s.lights);
        f.lights_dropped += @intCast(s.lights_dropped);
        f.shadow_occluders_dropped +|= @intCast(@min(s.shadow_occluders_dropped, std.math.maxInt(u32)));
        f.shadow_segments_dropped +|= @intCast(@min(s.shadow_segments_dropped, std.math.maxInt(u32)));
        f.light_contributors_skipped +|= @intCast(@min(s.light_contributors_skipped, std.math.maxInt(u32)));
        f.presents += 1;
    }

    /// End of the game's callbacks: folds the GPU counters in and pushes the frame into the ring.
    pub inline fn endFrame(p: *Profiler) void {
        if (enabled) p.endEnabledFrame();
    }

    /// An agent pump can end the run or wait for a capture before simulation starts.
    pub inline fn discardFrame(p: *Profiler) void {
        if (!enabled or !p.in_frame) return;
        p.in_frame = false;
        p.prev_start = if (p.recent(0)) |last| last.start_ns else 0;
        if (p == &global) {
            timeline.discardMain();
            capture.armReserved(config);
        }
    }

    fn endEnabledFrame(p: *Profiler) void {
        if (!p.in_frame) return;
        p.in_frame = false;
        const now = dev.counters;
        const f = &p.cur;
        const end_ns = timeline.nowNs();
        f.present_wait_ns = now.present_wait_ns - p.base.present_wait_ns;
        f.cpu_ns = (end_ns -| p.frame_start) -| f.present_wait_ns;
        f.gpu_sync = p.gpu_sync;
        f.gpu_split = p.gpu_sync and p.gpu_split;
        f.textures_created = @intCast(now.textures_created - p.base.textures_created);
        f.texture_bytes_created = now.texture_bytes_created - p.base.texture_bytes_created;
        f.command_buffers = @intCast(now.command_buffers - p.base.command_buffers);
        f.submits = @intCast(now.submits - p.base.submits);
        f.violations = @intCast(now.violations - p.base.violations);
        f.fence_wait_ns = now.fence_wait_ns - p.base.fence_wait_ns;
        const samples = now.gpu_samples - p.base.gpu_samples;
        if (samples != 0) f.gpu_ns = (now.gpu_latency_ns - p.base.gpu_latency_ns) / samples;
        if (p == &global) {
            if (hwc.frameEnd()) |d| f.hw = .{ .valid = true, .multiplexed = hwc.info().multiplexed, .mask = d.mask, .counts = d.counts };
            timeline.endMain();
            const frame = timeline.collect(p.frame_start, end_ns);
            f.allocs = frame.memory.allocs;
            f.alloc_bytes = frame.memory.alloc_bytes;
            f.frees = frame.memory.frees;
            f.free_bytes = frame.memory.free_bytes;
            f.alloc_violation = p.finished != 0 and f.allocs != 0;
            f.tag_count = frame.tag_count;
            f.tags_dropped = frame.tags_dropped;
            for (frame.tags[0..frame.tag_count], f.tags[0..frame.tag_count]) |t, *out| out.* = .{ .name = timeline.name(t.id), .allocs = t.allocs, .frees = t.frees, .live_bytes = t.live_bytes };
            f.zones_dropped = frame.dropped;
            f.has_timeline = true;
            if (capture.armed) advanceCapture(p, frame.slice());
            timeline.keep(p.finished);
        }
        p.ring[p.finished % p.ring.len] = f.*;
        p.finished += 1;
        if (p == &global) capture.armReserved(config);
    }

    fn addStage(p: *Profiler, id: Stage, d: ?hwc.Delta) void {
        if (p.in_frame) p.cur.stages[@intFromEnum(id)].add(d);
    }

    inline fn addScope(p: *Profiler, name: []const u8, id: ?u16, ns: u64, counted: ?hwc.Delta, items: u64) void {
        const f = &p.cur;
        if (id) |interned| {
            const slot = &p.scope_slots[interned];
            if (slot.* != 0) {
                f.scopes[slot.* - 1].add(ns, counted, items);
                return;
            }
            if (f.scope_count < max_scopes) slot.* = f.scope_count + 1;
        } else {
            // A rejected timeline label can still feed an existing flat budget.
            for (f.scopes[0..f.scope_count]) |*s| {
                if (std.mem.eql(u8, s.name, name)) {
                    s.add(ns, counted, items);
                    return;
                }
            }
        }
        if (f.scope_count == max_scopes) {
            f.scopes_dropped += 1;
            return;
        }
        f.scopes[f.scope_count] = .{ .name = name };
        f.scopes[f.scope_count].add(ns, counted, items);
        f.scope_count += 1;
    }

    /// Frames available, at most `ring_len`.
    pub fn count(p: *const Profiler) usize {
        if (!enabled) return 0;
        return @intCast(@min(p.finished, p.ring.len));
    }

    /// The `i`th newest finished frame (0 is the latest).
    pub fn recent(p: *const Profiler, i: usize) ?*const FrameStats {
        if (!enabled or i >= p.count()) return null;
        return &p.ring[(p.finished - 1 - i) % p.ring.len];
    }

    /// The delivered time of the `i`th newest frame: the next frame's `frame_ns`, since `frame_ns` measures the frame before
    /// it. The newest frame has no next one yet, so it reports its callback span (`cpu_ns + present_wait_ns`).
    pub fn deliveredNs(p: *const Profiler, i: usize) u64 {
        const f = p.recent(i).?;
        return if (i > 0) p.recent(i - 1).?.frame_ns else f.cpu_ns +| f.present_wait_ns;
    }

    /// `agg` of `metric` over the newest `frames` finished frames, or null when unavailable.
    pub fn aggregate(p: *const Profiler, metric: []const u8, agg: Agg, frames: usize) ?f64 {
        return p.measure(metric, agg, frames) catch null;
    }

    pub fn measure(p: *const Profiler, metric: []const u8, agg: Agg, frames: usize) error{ NoFrames, UnknownMetric, DataDropped, Unavailable }!f64 {
        if (!enabled) return error.NoFrames;
        const n = @min(if (agg == .last) 1 else @max(frames, 1), p.count());
        if (n == 0) return error.NoFrames;
        var values: [if (enabled) ring_len else 0]f64 = undefined;
        for (0..n) |i| values[i] = try readMetric(p.recent(i).?, metric);
        const window = values[0..n];
        switch (agg) {
            .last => return window[0],
            .avg => {
                var sum: f64 = 0;
                for (window) |v| sum += v;
                return sum / @as(f64, @floatFromInt(n));
            },
            .max => {
                var best = window[0];
                for (window) |v| best = @max(best, v);
                return best;
            },
            .p95 => {
                std.mem.sort(f64, window, {}, std.sort.asc(f64));
                return window[@min(n - 1, (n * 95 + 99) / 100 - 1)];
            },
        }
    }

    /// Writes `"frames":[...]` (oldest first) and a summary of the newest `n`, as the body of a JSON object.
    pub fn writeJson(p: *const Profiler, w: *std.Io.Writer, n: usize) std.Io.Writer.Error!void {
        const take = @min(n, p.count());
        try w.print("\"gpu_sync\":{},\"gpu_split\":{},\"total\":{d},\"kept\":{d},\"frames\":[", .{ p.gpu_sync, p.gpu_split, p.finished, p.count() });
        var i = take;
        while (i > 0) {
            i -= 1;
            const f = p.recent(i).?;
            try w.print("{s}{{\"i\":{d},\"frame_ms\":{d:.3},\"cpu_ms\":{d:.3},\"gpu_ms\":{d:.3},\"fence_wait_ms\":{d:.3},\"present_wait_ms\":{d:.3},\"ticks\":{d}," ++
                "\"stages_ms\":{{\"setup\":{d:.3},\"prepare\":{d:.3},\"staging\":{d:.3},\"acquire\":{d:.3},\"encode\":{d:.3},\"submit\":{d:.3}}}," ++
                "\"draws\":{d},\"vertices\":{d},\"quads\":{d},\"instances\":{d},\"uploads\":{d},\"upload_bytes\":{d}," ++
                "\"textures_created\":{d},\"texture_bytes_created\":{d},\"texture_bytes_resident\":{d},\"atlas_pages\":{d},\"material_switches\":{d},\"post_passes\":{d},\"light_passes\":{d},\"lights\":{d},\"lights_dropped\":{d}", .{
                if (i == take - 1) "" else ",",
                f.index,
                ms(f.frame_ns),
                ms(f.cpu_ns),
                ms(f.gpu_ns),
                ms(f.fence_wait_ns),
                ms(f.present_wait_ns),
                f.ticks,
                ms(f.setup_ns),
                ms(f.prepare_ns),
                ms(f.staging_ns),
                ms(f.acquire_ns),
                ms(f.encode_ns),
                ms(f.submit_ns),
                f.draws,
                f.vertices,
                f.quads,
                f.instances,
                f.uploads,
                f.upload_bytes,
                f.textures_created,
                f.texture_bytes_created,
                f.texture_bytes_resident,
                f.atlas_pages,
                f.material_switches,
                f.post_passes,
                f.light_passes,
                f.lights,
                f.lights_dropped,
            });
            try w.print(",\"shadow_occluders_dropped\":{d},\"shadow_segments_dropped\":{d},\"light_contributors_skipped\":{d},\"command_buffers\":{d},\"submits\":{d},\"violations\":{d}", .{
                f.shadow_occluders_dropped,
                f.shadow_segments_dropped,
                f.light_contributors_skipped,
                f.command_buffers,
                f.submits,
                f.violations,
            });
            try w.print(",\"allocs\":{d},\"alloc_bytes\":{d},\"frees\":{d},\"free_bytes\":{d},\"alloc_violation\":{},\"zones_dropped\":{d}", .{
                f.allocs, f.alloc_bytes, f.frees, f.free_bytes, f.alloc_violation, f.zones_dropped,
            });
            if (f.hw.valid) {
                try w.writeAll(",\"hw\":[");
                for (f.hw.counts, 0..) |v, k| {
                    if (k != 0) try w.writeByte(',');
                    if (f.hw.mask & (@as(u16, 1) << @as(u4, @intCast(k))) != 0) try w.print("{d}", .{v}) else try w.writeAll("null");
                }
                try w.writeByte(']');
            }
            try writeStageHw(w, f);
            try writeTags(w, f);
            if (f.scope_count != 0) {
                try w.writeAll(",\"scopes_ms\":{");
                for (f.scopes[0..f.scope_count], 0..) |s, k| {
                    if (k != 0) try w.writeByte(',');
                    try std.json.Stringify.encodeJsonString(s.name, .{}, w);
                    try w.print(":{d:.3}", .{ms(s.ns)});
                }
                try w.writeByte('}');
            }
            if (f.scopes_foreign != 0) try w.print(",\"scopes_foreign\":{d}", .{f.scopes_foreign});
            try w.writeByte('}');
        }
        try w.writeAll("],\"summary\":{");
        for ([_][]const u8{ "frame_ms", "cpu_ms", "present_wait_ms", "gpu_ms", "allocs", "alloc_bytes" }, 0..) |name, k| {
            try w.print("{s}\"{s}\":{{\"avg\":{d:.3},\"p95\":{d:.3},\"max\":{d:.3}}}", .{
                if (k == 0) "" else ",",
                name,
                p.aggregate(name, .avg, take) orelse 0,
                p.aggregate(name, .p95, take) orelse 0,
                p.aggregate(name, .max, take) orelse 0,
            });
        }
        try w.writeAll("},\"live_bytes\":{");
        if (p.recent(0)) |frame| if (frame.has_timeline) {
            var first = true;
            for (timeline.recent(frame.index).slice()) |event| {
                if (event.kind != .live_bytes) continue;
                if (!first) try w.writeByte(',');
                first = false;
                try std.json.Stringify.encodeJsonString(timeline.name(event.name), .{}, w);
                try w.print(":{d}", .{event.value});
            }
        };
        try w.writeAll("},\"hw\":");
        try writeHw(w, p, @min(take, 30));
    }
};

/// `,"tags_dropped":D,"tag_allocs":{"TAG":{"allocs":N,"frees":M,"live_bytes":B}}` for the frame's allocation tags (nothing
/// before the first counted allocation); `tags_dropped` counts the tags the fixed table could not hold.
fn writeTags(w: *std.Io.Writer, f: *const FrameStats) std.Io.Writer.Error!void {
    if (f.tag_count == 0) return;
    try w.print(",\"tags_dropped\":{d},\"tag_allocs\":{{", .{f.tags_dropped});
    for (f.tags[0..f.tag_count], 0..) |t, i| {
        if (i != 0) try w.writeByte(',');
        try std.json.Stringify.encodeJsonString(t.name, .{}, w);
        try w.print(":{{\"allocs\":{d},\"frees\":{d},\"live_bytes\":{d}}}", .{ t.allocs, t.frees, t.live_bytes });
    }
    try w.writeByte('}');
}

/// `,"stage_hw":{"NAME":{"calls":N,"hw_calls":M,"hw":[...]}}` for the stages that ran with counting on (nothing when none
/// did): `hw` is in the order of the frame's `hw` array, `null` for an event not counted completely; the values sum the
/// `hw_calls` counted calls, all of them when `hw_calls == calls`.
fn writeStageHw(w: *std.Io.Writer, f: *const FrameStats) std.Io.Writer.Error!void {
    var first = true;
    for (f.stages, 0..) |st, i| {
        if (st.calls == 0) continue;
        try w.writeAll(if (first) ",\"stage_hw\":{" else ",");
        first = false;
        try w.print("\"{s}\":{{\"calls\":{d},\"hw_calls\":{d},\"hw\":[", .{ data.stage_names[i], st.calls, st.hw_calls });
        for (st.counts, 0..) |v, k| {
            if (k != 0) try w.writeByte(',');
            if (st.hw_calls != 0 and st.mask & (@as(u16, 1) << @as(u4, @intCast(k))) != 0) try w.print("{d}", .{v}) else try w.writeAll("null");
        }
        try w.writeAll("]}");
    }
    if (!first) try w.writeByte('}');
}

// Overlay

/// Solid quads the overlay needs at most: panel, graph bars, budget line, and the text (one quad per run of lit
/// pixels of a 3 x 5 glyph).
pub const overlay_capacity = 2048;
pub const graph_frames = 90;

const font_rows = blk: {
    var table: [128][5]u3 = @splat(@splat(0));
    const digits = [10][5]u3{ .{ 7, 5, 5, 5, 7 }, .{ 2, 6, 2, 2, 7 }, .{ 7, 1, 7, 4, 7 }, .{ 7, 1, 7, 1, 7 }, .{ 5, 5, 7, 1, 1 }, .{ 7, 4, 7, 1, 7 }, .{ 7, 4, 7, 5, 7 }, .{ 7, 1, 1, 1, 1 }, .{ 7, 5, 7, 5, 7 }, .{ 7, 5, 7, 1, 7 } };
    for (digits, 0..) |rows, i| table['0' + i] = rows;
    const letters = [26][5]u3{
        .{ 2, 5, 7, 5, 5 }, .{ 6, 5, 6, 5, 6 }, .{ 3, 4, 4, 4, 3 }, .{ 6, 5, 5, 5, 6 }, .{ 7, 4, 6, 4, 7 }, .{ 7, 4, 6, 4, 4 }, .{ 3, 4, 5, 5, 3 },
        .{ 5, 5, 7, 5, 5 }, .{ 7, 2, 2, 2, 7 }, .{ 1, 1, 1, 5, 2 }, .{ 5, 5, 6, 5, 5 }, .{ 4, 4, 4, 4, 7 }, .{ 5, 7, 7, 5, 5 }, .{ 6, 5, 5, 5, 5 },
        .{ 2, 5, 5, 5, 2 }, .{ 6, 5, 6, 4, 4 }, .{ 2, 5, 5, 6, 3 }, .{ 6, 5, 6, 5, 5 }, .{ 3, 4, 2, 1, 6 }, .{ 7, 2, 2, 2, 2 }, .{ 5, 5, 5, 5, 7 },
        .{ 5, 5, 5, 5, 2 }, .{ 5, 5, 7, 7, 5 }, .{ 5, 5, 2, 5, 5 }, .{ 5, 5, 2, 2, 2 }, .{ 7, 1, 2, 4, 7 },
    };
    for (letters, 0..) |rows, i| {
        table['A' + i] = rows;
        table['a' + i] = rows;
    }
    table['.'] = .{ 0, 0, 0, 0, 2 };
    table[':'] = .{ 0, 2, 0, 2, 0 };
    table['/'] = .{ 1, 1, 2, 4, 4 };
    table['+'] = .{ 0, 2, 7, 2, 0 };
    table['-'] = .{ 0, 0, 7, 0, 0 };
    table['~'] = .{ 0, 3, 6, 0, 0 };
    table['%'] = .{ 5, 1, 2, 4, 5 };
    // Punctuation common in compiler errors and file names, as far as 3 x 5 allows.
    table['_'] = .{ 0, 0, 0, 0, 7 };
    table['\''] = .{ 2, 2, 0, 0, 0 };
    table['"'] = .{ 5, 5, 0, 0, 0 };
    table['`'] = .{ 4, 2, 0, 0, 0 };
    table['('] = .{ 1, 2, 2, 2, 1 };
    table[')'] = .{ 4, 2, 2, 2, 4 };
    table['['] = .{ 3, 2, 2, 2, 3 };
    table[']'] = .{ 6, 2, 2, 2, 6 };
    table['{'] = .{ 3, 2, 6, 2, 3 };
    table['}'] = .{ 6, 2, 3, 2, 6 };
    table['<'] = .{ 1, 2, 4, 2, 1 };
    table['>'] = .{ 4, 2, 1, 2, 4 };
    table['='] = .{ 0, 7, 0, 7, 0 };
    table[','] = .{ 0, 0, 0, 2, 4 };
    table[';'] = .{ 0, 2, 0, 2, 4 };
    table['?'] = .{ 7, 1, 2, 0, 2 };
    table['!'] = .{ 2, 2, 2, 0, 2 };
    table['@'] = .{ 7, 5, 7, 4, 3 };
    table['*'] = .{ 0, 5, 2, 5, 0 };
    table['&'] = .{ 2, 5, 2, 5, 3 };
    table['#'] = .{ 5, 7, 5, 7, 5 };
    table['|'] = .{ 2, 2, 2, 2, 2 };
    table['\\'] = .{ 4, 4, 2, 1, 1 };
    table['^'] = .{ 2, 5, 0, 0, 0 };
    break :blk table;
};

fn lit(row: u3, column: usize) bool {
    const bits: u8 = row;
    return bits >> @intCast(2 - column) & 1 == 1;
}

/// Builds the overlay's quads into caller storage; the quads are in target pixels.
pub const Overlay = struct {
    quads: [if (enabled) overlay_capacity else 0]batch.World = undefined,
    len: usize = 0,

    fn rect(o: *Overlay, x: f32, y: f32, w: f32, h: f32, color: draw.Color) void {
        if (!enabled or o.len == overlay_capacity) return;
        o.quads[o.len] = .{ .solid = .{ .dst = .{ .x = x, .y = y, .w = w, .h = h }, .tint = color } };
        o.len += 1;
    }

    /// Draws `text` with its top-left at (x, y); a font pixel is `scale` target pixels. Returns the width drawn.
    pub fn text(o: *Overlay, x: f32, y: f32, scale: f32, text_bytes: []const u8, color: draw.Color) f32 {
        var cx = x;
        for (text_bytes) |byte| {
            const rows = font_rows[byte & 127];
            for (rows, 0..) |row, r| {
                var c: usize = 0;
                while (c < 3) {
                    if (!lit(row, c)) {
                        c += 1;
                        continue;
                    }
                    var end = c;
                    while (end < 2 and lit(row, end + 1)) end += 1;
                    o.rect(cx + @as(f32, @floatFromInt(c)) * scale, y + @as(f32, @floatFromInt(r)) * scale, @as(f32, @floatFromInt(end - c + 1)) * scale, scale, color);
                    c = end + 1;
                }
            }
            cx += 4 * scale;
        }
        return cx - x;
    }

    /// Frame-time graph (bars up to 33.3 ms, a line at the 16.6 ms budget) over the counters, top-left at (x, y).
    /// Quads are valid until the next `build`.
    pub fn build(o: *Overlay, p: *const Profiler, x: f32, y: f32, scale: f32) []const batch.World {
        if (!enabled) return &.{};
        o.len = 0;
        const white: draw.Color = .{ .r = 235, .g = 235, .b = 235, .a = 255 };
        const dim: draw.Color = .{ .r = 150, .g = 160, .b = 170, .a = 255 };
        const pad = 2 * scale;
        const line = 6 * scale;
        const width = 4 * 38 * scale + 2 * pad;
        const graph_h = 14 * scale;
        const scope_lines: usize = if (p.recent(0)) |f| @min(f.scope_count, 4) else 0;
        const region_lines: usize = @min(regions.len, 3);
        const hw_lines: usize = if (hwc.status() == .open) 2 else 1;
        // The slowest GPU passes (docs/host.md "GPU pass timing"), when the device timed any.
        var pass_rows: [gpu_timing.label_count]gpu_timing.Row = undefined;
        const pass_lines: usize = @min(if (gpu_timing.status() == .on) gpu_timing.stats().ranked(&pass_rows) else 0, 4);
        const height = pad * 2 + graph_h + line * @as(f32, @floatFromInt(5 + scope_lines + hw_lines + region_lines + pass_lines)) + scale;
        o.rect(x, y, width, height, .{ .r = 8, .g = 12, .b = 18, .a = 200 });
        // Graph, oldest left.
        const gx = x + pad;
        const gy = y + pad;
        const bar = (width - 2 * pad) / graph_frames;
        const n = @min(p.count(), graph_frames);
        var i = n;
        while (i > 0) {
            i -= 1;
            const v = ms(p.deliveredNs(i));
            const h: f32 = @floatCast(@min(v / 33.3, 1) * graph_h);
            const color: draw.Color = if (v <= 16.7) .{ .r = 80, .g = 200, .b = 110, .a = 255 } else if (v <= 33.3) .{ .r = 230, .g = 190, .b = 60, .a = 255 } else .{ .r = 230, .g = 80, .b = 70, .a = 255 };
            o.rect(gx + @as(f32, @floatFromInt(n - 1 - i)) * bar, gy + graph_h - h, bar, h, color);
        }
        o.rect(gx, gy + graph_h - 16.6 / 33.3 * graph_h, width - 2 * pad, @max(1, scale * 0.5), .{ .r = 255, .g = 255, .b = 255, .a = 120 });
        var ty = gy + graph_h + scale;
        var buf: [96]u8 = undefined;
        const window = @min(p.count(), 30);
        const frame_avg = p.aggregate("frame_ms", .avg, window) orelse 0;
        const last = p.recent(0) orelse &FrameStats{};
        o.printLine(&ty, x + pad, scale, white, std.fmt.bufPrint(&buf, "FRAME {d:.1} MS  {d:.0} FPS", .{ frame_avg, if (frame_avg > 0) 1000 / frame_avg else 0 }) catch "");
        o.printLine(&ty, x + pad, scale, white, std.fmt.bufPrint(&buf, "WORK {d:.1} WAIT {d:.1} GPU~ {d:.1} FEN {d:.1}", .{ ms(last.cpu_ns), ms(last.present_wait_ns), ms(last.gpu_ns), ms(last.fence_wait_ns) }) catch "");
        o.printLine(&ty, x + pad, scale, white, std.fmt.bufPrint(&buf, "DRAWS {d}  VERT {d}  INST {d}", .{ last.draws, last.vertices, last.instances }) catch "");
        var up: [16]u8 = undefined;
        var res: [16]u8 = undefined;
        var made: [16]u8 = undefined;
        o.printLine(&ty, x + pad, scale, white, std.fmt.bufPrint(&buf, "UP {d} / {s}  TEX +{d} {s} / {s}", .{ last.uploads, size(&up, last.upload_bytes), last.textures_created, size(&made, last.texture_bytes_created), size(&res, last.texture_bytes_resident) }) catch "");
        o.printLine(&ty, x + pad, scale, if (last.violations != 0) .{ .r = 230, .g = 80, .b = 70, .a = 255 } else dim, std.fmt.bufPrint(&buf, "ATLAS {d}  CMD {d}  SUBMIT {d}  BAD {d}", .{ last.atlas_pages, last.command_buffers, last.submits, last.violations }) catch "");
        if (hwc.status() != .open) {
            o.printLine(&ty, x + pad, scale, dim, "HW COUNTERS N/A");
        } else if (!last.hw.valid) {
            o.printLine(&ty, x + pad, scale, dim, "HW COUNTERS WAITING");
            o.printLine(&ty, x + pad, scale, dim, "");
        } else {
            const approx: []const u8 = if (last.hw.multiplexed) "~" else "";
            var n1: [12]u8 = undefined;
            var n2: [12]u8 = undefined;
            var p1: [12]u8 = undefined;
            var p2: [12]u8 = undefined;
            var p3: [12]u8 = undefined;
            var ipc_buf: [12]u8 = undefined;
            const ipc_text = if (last.hw.ipc()) |v| std.fmt.bufPrint(&ipc_buf, "{d:.2}", .{v}) catch "" else "N/A";
            o.printLine(&ty, x + pad, scale, white, std.fmt.bufPrint(&buf, "{s}IPC {s}  L1D MISS {s}  LLC {s}", .{ approx, ipc_text, optPercent(&p1, last.hw.percent(.l1d_miss, .l1d_loads)), optPercent(&p2, last.hw.percent(.llc_miss, .llc_ref)) }) catch "");
            o.printLine(&ty, x + pad, scale, white, std.fmt.bufPrint(&buf, "LLC MISS {s}  DTLB {s}  BR {s}", .{ optEvents(&n1, last.hw.count(.llc_miss)), optEvents(&n2, last.hw.count(.dtlb_miss)), optPercent(&p3, last.hw.percent(.branch_misses, .branches)) }) catch "");
        }
        const topo = cache.get();
        for (regions.slice()[0..region_lines]) |region| {
            var sz: [16]u8 = undefined;
            var lv: [8]u8 = undefined;
            o.printLine(&ty, x + pad, scale, dim, std.fmt.bufPrint(&buf, "{s} {s} {s}", .{ region.name, size(&sz, region.bytes), cache.fitLabel(topo, region.bytes, &lv) }) catch "");
        }
        for (last.scopes[0..scope_lines]) |s| o.printLine(&ty, x + pad, scale, dim, std.fmt.bufPrint(&buf, "{s} {d:.2} MS", .{ s.name, ms(s.ns) }) catch "");
        for (pass_rows[0..pass_lines]) |r| o.printLine(&ty, x + pad, scale, white, std.fmt.bufPrint(&buf, "GPU {s} {d:.2} MS", .{ @tagName(r.label), @as(f64, @floatFromInt(r.median_ns)) / 1e6 }) catch "");
        return o.quads[0..o.len];
    }

    fn printLine(o: *Overlay, y: *f32, x: f32, scale: f32, color: draw.Color, bytes: []const u8) void {
        _ = o.text(x, y.*, scale, bytes, color);
        y.* += 6 * scale;
    }
};

/// A percentage or "N/A" for a value the counters could not provide.
fn optPercent(buf: []u8, v: ?f64) []const u8 {
    return if (v) |x| std.fmt.bufPrint(buf, "{d:.1}%", .{x}) catch "" else "N/A";
}

fn optEvents(buf: []u8, n: ?u64) []const u8 {
    return if (n) |x| eventCount(buf, x) else "N/A";
}

/// "812", "56K" or "4.2M" for an event count.
fn eventCount(buf: []u8, n: u64) []const u8 {
    const f: f64 = @floatFromInt(n);
    return (if (n >= 1_000_000) std.fmt.bufPrint(buf, "{d:.1}M", .{f / 1e6}) else if (n >= 10_000) std.fmt.bufPrint(buf, "{d:.0}K", .{f / 1e3}) else std.fmt.bufPrint(buf, "{d}", .{n})) catch "";
}

/// "812", "56K" or "4.2M" for a byte count.
fn size(buf: []u8, bytes: u64) []const u8 {
    const f: f64 = @floatFromInt(bytes);
    return (if (bytes >= 1 << 20) std.fmt.bufPrint(buf, "{d:.1}M", .{f / (1 << 20)}) else if (bytes >= 1 << 10) std.fmt.bufPrint(buf, "{d:.0}K", .{f / (1 << 10)}) else std.fmt.bufPrint(buf, "{d}", .{bytes})) catch "";
}

var overlay_state: ?*Overlay = null;

/// The overlay's quads while it is shown (F3, `gk-ctl profile show`), else none: append it to the frame's layers as
/// `.{ .world = host.profiler.overlay(8, 8, 2) }`, last so it covers the scene.
pub inline fn overlay(x: f32, y: f32, scale: f32) []const batch.World {
    if (!enabled or !global.overlay) return &.{};
    return buildOverlay(x, y, scale);
}

fn buildOverlay(x: f32, y: f32, scale: f32) []const batch.World {
    const state = overlay_state orelse return &.{};
    return state.build(&global, x, y, scale);
}

/// The profiler the host drives (around every game frame) and the drawer reports to.
pub var global: Profiler = .{};

/// A tagged view of an allocator. Keep this value at a stable address until all of its allocations are freed.
pub const CountingAllocator = struct {
    backing: std.mem.Allocator,
    tag: []const u8 = "game",

    pub fn allocator(a: *const CountingAllocator) std.mem.Allocator {
        if (!enabled) return a.backing;
        return .{ .ptr = @constCast(a), .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    /// The allocator under `a` when `a` is a counting view, else `a`: a module that counts under its own tag wraps
    /// this, so its blocks are not counted twice.
    pub fn unwrap(a: std.mem.Allocator) std.mem.Allocator {
        if (!enabled or a.vtable != &vtable) return a;
        const view: *const CountingAllocator = @ptrCast(@alignCast(a.ptr));
        return view.backing;
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
        const a: *const CountingAllocator = @ptrCast(@alignCast(ptr));
        const result = a.backing.rawAlloc(len, alignment, address) orelse return null;
        timeline.allocation(a.tag, .{ .allocs = 1, .alloc_bytes = len });
        return result;
    }

    fn resize(ptr: *anyopaque, old: []u8, alignment: std.mem.Alignment, len: usize, address: usize) bool {
        const a: *const CountingAllocator = @ptrCast(@alignCast(ptr));
        if (!a.backing.rawResize(old, alignment, len, address)) return false;
        a.resized(old.len, len);
        return true;
    }

    fn remap(ptr: *anyopaque, old: []u8, alignment: std.mem.Alignment, len: usize, address: usize) ?[*]u8 {
        const a: *const CountingAllocator = @ptrCast(@alignCast(ptr));
        const result = a.backing.rawRemap(old, alignment, len, address) orelse return null;
        a.resized(old.len, len);
        return result;
    }

    fn resized(a: *const CountingAllocator, old: usize, len: usize) void {
        if (len > old) timeline.allocation(a.tag, .{ .allocs = 1, .alloc_bytes = len - old });
        if (old > len) timeline.allocation(a.tag, .{ .frees = 1, .free_bytes = old - len });
    }

    fn free(ptr: *anyopaque, old: []u8, alignment: std.mem.Alignment, address: usize) void {
        const a: *const CountingAllocator = @ptrCast(@alignCast(ptr));
        a.backing.rawFree(old, alignment, address);
        timeline.allocation(a.tag, .{ .frees = 1, .free_bytes = old.len });
    }
};

const game_allocator: if (enabled) CountingAllocator else void = if (enabled) .{ .backing = std.heap.c_allocator } else {};

pub fn gameAllocator() std.mem.Allocator {
    return if (enabled) game_allocator.allocator() else std.heap.c_allocator;
}

pub const CaptureRequest = profile_writer.Request;
pub const max_capture_frames = profile_writer.max_frames;
var capture: if (enabled) profile_writer.Capture else void = if (enabled) .{} else {};

pub const CaptureHandle = struct {
    /// Aliases the current capture's path until the next successful start.
    path: []const u8,
    generation: u64,

    pub fn status(handle: CaptureHandle) profile_writer.Status {
        return if (enabled and handle.generation == capture.generation) capture.status() else .idle;
    }

    pub fn failure(handle: CaptureHandle) ?anyerror {
        return if (enabled and handle.generation == capture.generation) capture.failure() else null;
    }

    pub fn submitted(handle: CaptureHandle) bool {
        return enabled and handle.generation == capture.generation and !capture.reserved and !capture.armed;
    }

    pub fn cancel(handle: CaptureHandle) void {
        if (handle.status() == .pending) cancelCapture();
    }
};

pub fn startCapture(request: CaptureRequest, out_dir: []const u8, basename: ?[]const u8) !CaptureHandle {
    if (!enabled) return error.ProfilerDisabled;
    // In-frame callers reserve the handle now. Allocation and recording start after the measured frame.
    const path = try capture.requestFile(request, out_dir, basename, global.finished, config, global.in_frame);
    return .{ .path = path, .generation = capture.generation };
}

pub fn cancelCapture() void {
    if (enabled) capture.cancel();
}

pub fn captureStatus() profile_writer.Status {
    return if (enabled) capture.status() else .idle;
}

/// `scopes` receives the stage records the returned frame points into, so it must outlive the frame's encoding.
fn capturedFrame(frame: *const FrameStats, events: []const data.Event, scopes: *[stage_count]data.ScopeRecord) data.Frame {
    var counters: [data.counter_names.len]u64 = undefined;
    inline for (data.counter_names[0..data.base_counter_count], counters[0..data.base_counter_count]) |name, *value| {
        const field = @field(frame.*, name);
        value.* = if (@TypeOf(field) == bool) @intFromBool(field) else field;
    }
    const hw_base = data.base_counter_count;
    for (0..hwc.event_count) |e| counters[hw_base + e] = if (frame.hw.valid and frame.hw.mask & (@as(u16, 1) << @as(u4, @intCast(e))) != 0) frame.hw.counts[e] else 0;
    counters[hw_base + hwc.event_count] = if (frame.hw.valid) data.hw_flag_valid | (if (frame.hw.multiplexed) data.hw_flag_multiplexed else 0) | @as(u64, frame.hw.mask) << data.hw_flag_mask_shift else 0;
    var records: usize = 0;
    for (frame.stages, 0..) |st, i| {
        if (st.calls == 0) continue;
        scopes[records] = .{ .scope = @intCast(i), .calls = st.calls, .hw_calls = st.hw_calls, .mask = st.mask, .counts = st.counts };
        records += 1;
    }
    return .{ .index = frame.index, .start_ns = frame.start_ns, .counters = counters, .events = events, .scopes = scopes[0..records] };
}

fn advanceCapture(p: *const Profiler, events: []const data.Event) void {
    switch (capture.request) {
        .frames => {},
        .spike => |spike| {
            if (ms(p.cur.frame_ns) <= spike.ms) return;
            var remaining = @min(spike.before, p.count());
            while (remaining != 0) {
                remaining -= 1;
                const frame = p.recent(remaining).?;
                var scopes: [stage_count]data.ScopeRecord = undefined;
                if (!capture.add(capturedFrame(frame, timeline.recent(frame.index).slice(), &scopes))) return;
            }
        },
    }
    var scopes: [stage_count]data.ScopeRecord = undefined;
    if (!capture.add(capturedFrame(&p.cur, events, &scopes))) return;
    switch (capture.request) {
        .frames => |count| if (capture.written == count) capture.submit(),
        .spike => capture.submit(),
    }
}

pub const Query = enum { top, zones, spikes };

/// Writes the live-query payload as a JSON object body.
pub fn writeQuery(w: *std.Io.Writer, query: Query, frames: usize, spike_ms: f64) std.Io.Writer.Error!void {
    if (!enabled) return;
    const n = @min(frames, global.count());
    switch (query) {
        .top => try writeTop(w, n),
        .zones => {
            const events = if (global.recent(0)) |frame| timeline.recent(frame.index).slice() else &.{};
            try w.writeAll("\"zones\":[");
            var written: usize = 0;
            var count: usize = 0;
            var truncated = false;
            for (events) |event| {
                if (event.kind != .zone) continue;
                if (count == 128 or !try writeQueryRow(w, &written, .{
                    .name = timeline.name(event.name),
                    .thread = timeline.threadName(event.thread),
                    .depth = event.depth,
                    .start_ns = event.start_ns,
                    .end_ns = event.end_ns,
                    .allocs = event.allocs,
                    .alloc_bytes = event.alloc_bytes,
                    .frees = event.frees,
                    .free_bytes = event.free_bytes,
                })) {
                    truncated = true;
                    break;
                }
                count += 1;
            }
            try w.print("],\"truncated\":{},", .{truncated});
            try writeScopeRows(w, &global, @min(1, n));
            try w.writeAll(",\"hw\":");
            try writeHw(w, &global, 1);
        },
        .spikes => {
            try w.print("\"threshold_ms\":{d},\"spikes\":[", .{spike_ms});
            var first = true;
            for (0..n) |i| {
                const frame = global.recent(i).?;
                if (ms(frame.frame_ns) <= spike_ms) continue;
                if (!first) try w.writeByte(',');
                first = false;
                try std.json.Stringify.value(.{ .i = frame.index, .frame_ms = ms(frame.frame_ns), .allocs = frame.allocs }, .{}, w);
            }
            try w.writeByte(']');
        },
    }
}

fn writeTop(w: *std.Io.Writer, n: usize) std.Io.Writer.Error!void {
    const Row = struct {
        id: u16 = 0,
        time: u64 = 0,
        /// Time blocked in present waits that ran inside this zone.
        waited: u64 = 0,
        calls: u64 = 0,

        fn work(r: @This()) u64 {
            return r.time -| r.waited;
        }

        /// By cost without the waits, so the wait zone sinks and never reads as the top cost.
        fn most(wait_id: ?u16, a: @This(), b: @This()) bool {
            const wa = if (wait_id != null and a.id == wait_id.?) 0 else a.work();
            const wb = if (wait_id != null and b.id == wait_id.?) 0 else b.work();
            return if (wa == wb) a.id < b.id else wa > wb;
        }
    };
    var rows: [timeline.max_names]Row = @splat(.{});
    const wait_id = timeline.findName(present_wait_zone);
    for (0..n) |i| {
        const events = timeline.recent(global.recent(i).?.index).slice();
        // The time present waits inside a zone (same thread, contained) spent blocked is idle, not cost.
        var waited: [timeline.max_events]u64 = undefined;
        var order: [timeline.max_events]usize = undefined;
        if (wait_id) |id| data.zoneWaitedInto(events, id, &waited, &order) else @memset(waited[0..events.len], 0);
        for (events, 0..) |event, k| {
            if (event.kind != .zone) continue;
            const row = &rows[event.name];
            row.id = event.name;
            row.time +|= event.end_ns - event.start_ns;
            row.calls += 1;
            row.waited +|= waited[k];
        }
    }
    var len: usize = 0;
    for (rows) |row| {
        if (row.calls == 0) continue;
        rows[len] = row;
        len += 1;
    }
    std.mem.sort(Row, rows[0..len], wait_id, Row.most);
    try w.print("\"frames\":{d},\"top\":[", .{n});
    var written: usize = 0;
    var truncated = len > 64;
    for (rows[0..@min(64, len)]) |row| {
        const is_wait = wait_id != null and row.id == wait_id.?;
        if (!try writeQueryRow(w, &written, .{ .name = timeline.name(row.id), .total_ms = ms(row.time), .work_ms = if (is_wait) 0 else ms(row.work()), .calls = row.calls, .wait = is_wait })) {
            truncated = true;
            break;
        }
    }
    try w.print("],\"truncated\":{}", .{truncated});
    try w.writeAll(",");
    try writeScopeRows(w, &global, n);
    try w.writeAll(",\"hw\":");
    try writeHw(w, &global, n);
}

const ScopeRow = struct {
    name: []const u8,
    total_ms: f64,
    calls: u64,
    items: u64,
    hw_calls: u64,
    cycles: ?u64 = null,
    instructions: ?u64 = null,
    ipc: ?f64 = null,
    l1d_miss: ?u64 = null,
    llc_ref: ?u64 = null,
    llc_miss: ?u64 = null,
    dtlb_miss: ?u64 = null,
    branch_miss: ?u64 = null,
    llc_miss_per_item: ?f64 = null,
    l1d_miss_per_item: ?f64 = null,
};

/// `"scopes":[...]`: the legacy `profiler.scope` totals over the newest `n` frames, with hardware counter sums and
/// misses per declared item, then `"scopes_truncated"`. Counter fields are null when the scope was not counted (no
/// rdpmc, or counters unavailable) or the event was not counted completely in every call.
fn writeScopeRows(w: *std.Io.Writer, p: *const Profiler, n: usize) std.Io.Writer.Error!void {
    var acc: [2 * max_scopes]ScopeTime = undefined;
    var len: usize = 0;
    for (0..n) |i| for (p.recent(i).?.scopes[0..p.recent(i).?.scope_count]) |s| {
        const slot = for (acc[0..len]) |*a| {
            if (std.mem.eql(u8, a.name, s.name)) break a;
        } else if (len < acc.len) blk: {
            acc[len] = .{ .name = s.name };
            len += 1;
            break :blk &acc[len - 1];
        } else continue;
        slot.ns +|= s.ns;
        slot.calls +|= s.calls;
        slot.items +|= s.items;
        slot.hw_items +|= s.hw_items;
        if (s.hw_calls != 0) {
            slot.hw_mask = if (slot.hw_calls == 0) s.hw_mask else slot.hw_mask & s.hw_mask;
            slot.hw_calls +|= s.hw_calls;
            for (&slot.hw, s.hw) |*total, v| total.* +|= v;
        }
    };
    try w.writeAll("\"scopes\":[");
    var written: usize = 0;
    var truncated = false;
    for (acc[0..len]) |a| {
        var row: ScopeRow = .{ .name = a.name, .total_ms = ms(a.ns), .calls = a.calls, .items = a.items, .hw_calls = a.hw_calls };
        if (a.hw_calls != 0) {
            const h: Hw = .{ .valid = true, .mask = a.hw_mask, .counts = a.hw };
            row.cycles = h.count(.cycles);
            row.instructions = h.count(.instructions);
            row.ipc = h.ipc();
            row.l1d_miss = h.count(.l1d_miss);
            row.llc_ref = h.count(.llc_ref);
            row.llc_miss = h.count(.llc_miss);
            row.dtlb_miss = h.count(.dtlb_miss);
            row.branch_miss = h.count(.branch_misses);
            if (a.hw_items != 0) {
                if (row.llc_miss) |v| row.llc_miss_per_item = hwc.ratio(v, a.hw_items);
                if (row.l1d_miss) |v| row.l1d_miss_per_item = hwc.ratio(v, a.hw_items);
            }
        }
        var storage: [1024]u8 = undefined;
        var json: std.Io.Writer = .fixed(&storage);
        std.json.Stringify.value(row, .{}, &json) catch {
            truncated = true;
            continue;
        };
        const bytes = json.buffered();
        if (written + bytes.len + 1 > 8 * 1024) {
            truncated = true;
            break;
        }
        if (written != 0) try w.writeByte(',');
        try w.writeAll(bytes);
        written += bytes.len + 1;
    }
    try w.print("],\"scopes_truncated\":{}", .{truncated});
}

/// Average of a hardware metric over the newest `n` frames that have it, or null when none does.
fn hwAverage(p: *const Profiler, name: []const u8, n: usize) ?f64 {
    var sum: f64 = 0;
    var got: usize = 0;
    for (0..@min(n, p.count())) |i| {
        if (metricValue(p.recent(i).?, name)) |v| {
            sum += v;
            got += 1;
        }
    }
    return if (got == 0) null else sum / @as(f64, @floatFromInt(got));
}

/// The hardware counter object of the profile replies: status, PMUs, newest-frame averages, cache sizes and regions.
fn writeHw(w: *std.Io.Writer, p: *const Profiler, n: usize) std.Io.Writer.Error!void {
    const info = hwc.info();
    try w.print("{{\"state\":\"{s}\",\"rdpmc\":{},\"per_scope\":{},\"multiplexed\":{},\"reason\":", .{ @tagName(info.state), info.rdpmc, info.rdpmc and info.state == .open, info.multiplexed });
    try std.json.Stringify.encodeJsonString(hwc.reason(), .{}, w);
    try w.writeAll(",\"pmus\":[");
    for (0..info.pmu_count) |i| {
        const d = hwc.pmuDesc(i).?;
        if (i != 0) try w.writeByte(',');
        try w.print("{{\"name\":\"{s}\",\"type\":{d},\"cpus\":{d}}}", .{ d.nameSlice(), d.type_id, d.cpus.count });
    }
    try w.writeAll("],\"events\":[");
    var first = true;
    inline for (std.enums.values(hwc.Event)) |e| if (info.avail & hwc.bit(e) != 0) {
        try w.print("{s}\"{s}\"", .{ if (first) "" else ",", @tagName(e) });
        first = false;
    };
    try w.writeAll("],\"partial\":[");
    first = true;
    inline for (std.enums.values(hwc.Event)) |e| if (info.partial & hwc.bit(e) != 0) {
        try w.print("{s}\"{s}\"", .{ if (first) "" else ",", @tagName(e) });
        first = false;
    };
    try w.writeAll("],\"frame\":");
    if (p.recent(0)) |newest| if (info.state == .open and newest.hw.valid) {
        const frames = @max(n, 1);
        try w.print("{{\"frames\":{d}", .{@min(frames, p.count())});
        inline for (.{ "cycles", "instructions", "ipc", "l1d_miss", "l1d_miss_pct", "llc_ref", "llc_miss", "llc_miss_pct", "dtlb_miss", "branch_miss_pct" }) |name| {
            try w.print(",\"{s}\":", .{name});
            if (hwAverage(p, name, frames)) |v| try w.print("{d:.3}", .{v}) else try w.writeAll("null");
        }
        try w.writeByte('}');
    } else try w.writeAll("null") else try w.writeAll("null");
    const topo = cache.get();
    try w.writeAll(",\"caches\":[");
    var levels: [cache.max_levels]cache.Level = undefined;
    for (topo.dataLevels(&levels), 0..) |l, i| {
        try w.print("{s}{{\"level\":{d},\"kind\":\"{s}\",\"size\":{d},\"line\":{d}}}", .{ if (i == 0) "" else ",", l.level, @tagName(l.kind), l.size, l.line });
    }
    try w.writeAll("],\"regions\":[");
    for (regions.slice(), 0..) |region, i| {
        var lv: [8]u8 = undefined;
        if (i != 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try std.json.Stringify.encodeJsonString(region.name, .{}, w);
        try w.print(",\"bytes\":{d},\"fits\":\"{s}\",\"exceeds\":", .{ region.bytes, cache.fitLabel(topo, region.bytes, &lv) });
        var ex: [8]u8 = undefined;
        if (topo.exceeds(region.bytes)) |l| try w.print("\"{s}\"", .{cache.levelLabel(l, &ex)}) else try w.writeAll("null");
        try w.writeByte('}');
    }
    try w.writeAll("]}");
}

fn writeQueryRow(w: *std.Io.Writer, written: *usize, row: anytype) std.Io.Writer.Error!bool {
    var storage: [4096]u8 = undefined;
    var json: std.Io.Writer = .fixed(&storage);
    try std.json.Stringify.value(row, .{}, &json);
    const bytes = json.buffered();
    const comma: usize = @intFromBool(written.* != 0);
    const total = written.* + bytes.len + comma;
    // Leave space for the live response envelope in its 56 KiB line.
    if (total > 40 * 1024) return false;
    if (comma != 0) try w.writeByte(',');
    try w.writeAll(bytes);
    written.* = total;
    return true;
}

test "scopes, counters and the ring" {
    if (!enabled) return error.SkipZigTest;
    defer deinit();
    var p: Profiler = .{};
    defer p.deinit();
    for (0..ring_len + 10) |i| {
        p.beginFrame();
        const s = scope("sim");
        s.end();
        const t = scope("sim");
        t.end();
        p.setTicks(2);
        p.present(.{ .draws = i, .instances = 5, .resident_bytes = 100, .shadow_occluders_dropped = 2, .shadow_segments_dropped = 5, .light_contributors_skipped = 3 });
        p.endFrame();
    }
    try std.testing.expectEqual(@as(usize, ring_len), p.count());
    // Scopes feed the process-wide profiler; this local one saw none.
    try std.testing.expectEqual(@as(u8, 0), p.recent(0).?.scope_count);
    try std.testing.expectEqual(@as(u32, ring_len + 9), p.recent(0).?.draws);
    try std.testing.expectEqual(@as(f64, ring_len + 8), metricValue(p.recent(1).?, "draws").?);
    try std.testing.expectEqual(@as(f64, 2), p.aggregate("shadow_occluders_dropped", .last, 1).?);
    try std.testing.expectEqual(@as(f64, 5), p.aggregate("shadow_segments_dropped", .last, 1).?);
    try std.testing.expectEqual(@as(f64, 3), p.aggregate("light_contributors_skipped", .last, 1).?);
    try std.testing.expectEqual(@as(?f64, null), metricValue(p.recent(0).?, "nope"));
    try std.testing.expectEqual(@as(f64, ring_len + 9), p.aggregate("draws", .max, 30).?);
    try std.testing.expectEqual(@as(f64, ring_len + 9), p.aggregate("draws", .last, 1).?);
    try std.testing.expect(p.aggregate("draws", .p95, 100).? <= ring_len + 9);
    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try p.writeJson(&w, 3);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "\"frames\":[{") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "\"shadow_occluders_dropped\":2,\"shadow_segments_dropped\":5,\"light_contributors_skipped\":3") != null);
}

test "scope times add up inside a frame" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    defer deinit();
    global.beginFrame();
    for (0..3) |_| {
        const s = scope("a");
        defer s.end();
    }
    const other = scope("b");
    other.end();
    global.endFrame();
    const f = global.recent(0).?;
    try std.testing.expectEqual(@as(u8, 2), f.scope_count);
    try std.testing.expectEqual(@as(u32, 3), f.scopes[0].calls);
    try std.testing.expectEqualStrings("b", f.scopes[1].name);
    try std.testing.expect(metricValue(f, "scope:a").? >= 0);
}

test "the present wait is reported apart from work" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    defer deinit();
    const outer_start = nowNs();
    global.beginFrame();
    const parent = zone("test.submit");
    const wait_zone = zone(present_wait_zone);
    const started = nowNs();
    while (nowNs() - started < 3 * std.time.ns_per_ms) {}
    wait_zone.end();
    const waited = nowNs() - started;
    dev.bump(&dev.counters.present_wait_ns, waited);
    parent.end();
    global.endFrame();
    const outer = nowNs() - outer_start;
    const f = global.recent(0).?;
    try std.testing.expect(f.present_wait_ns >= 3 * std.time.ns_per_ms);
    // Work is the callback span without the wait, so work and wait fit inside what the test measured around the frame.
    // No absolute limit on the work: a loaded machine can stall the test thread anywhere outside the spin.
    try std.testing.expect(f.cpu_ns + waited <= outer);
    try std.testing.expect(metricValue(f, "present_wait_ms").? >= 3);
    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeQuery(&w, .top, 1, 16.6);
    const json = w.buffered();
    const Row = struct { name: []const u8, total_ms: f64, work_ms: f64, wait: bool };
    const object = try std.fmt.allocPrint(std.testing.allocator, "{{{s}}}", .{json});
    defer std.testing.allocator.free(object);
    const parsed = try std.json.parseFromSlice(struct { top: []const Row }, std.testing.allocator, object, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const rows = parsed.value.top;
    // The wait sinks below the zone that contains it, whose work excludes the wait.
    var parent_at: ?usize = null;
    var wait_at: ?usize = null;
    for (rows, 0..) |row, i| {
        if (std.mem.eql(u8, row.name, "test.submit")) parent_at = i;
        if (std.mem.eql(u8, row.name, present_wait_zone)) wait_at = i;
    }
    try std.testing.expect(parent_at.? < wait_at.?);
    try std.testing.expect(rows[wait_at.?].wait);
    try std.testing.expect(!rows[parent_at.?].wait);
    try std.testing.expect(rows[parent_at.?].total_ms >= 3);
    // The parent's work is its time without the wait zone inside it, whatever the machine's load.
    try std.testing.expectApproxEqAbs(rows[parent_at.?].total_ms - rows[wait_at.?].total_ms, rows[parent_at.?].work_ms, 1e-6);
}

test "laneless audio counts one dropped zone per callback" {
    if (!enabled) return error.SkipZigTest;
    try init(.{ .lane_count = 1 });
    defer deinit();
    var audio = timeline.AudioRecorder.init();
    defer audio.deinit();

    global.beginFrame();
    for (0..2) |_| {
        const callback = audio.zone(.callback);
        audio.zone(.mix).end();
        audio.zone(.stream_decode).end();
        callback.end();
    }
    global.endFrame();
    try std.testing.expectEqual(@as(u32, 2), global.recent(0).?.zones_dropped);

    global.beginFrame();
    global.endFrame();
    try std.testing.expectEqual(@as(u32, 0), global.recent(0).?.zones_dropped);
}

test "nested zones keep time, lane and depth" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    defer deinit();
    global.beginFrame();
    const parent = scope("quote\"and\\slash");
    const child = scope("child");
    child.end();
    parent.end();
    global.endFrame();
    const events = timeline.recent(0).slice();
    try std.testing.expectEqual(@as(usize, 2), events.len);
    try std.testing.expectEqual(@as(u8, 1), events[0].depth);
    try std.testing.expectEqual(@as(u8, 0), events[1].depth);
    try std.testing.expectEqual(events[1].thread, events[0].thread);
    try std.testing.expect(events[1].start_ns <= events[0].start_ns);
    try std.testing.expect(events[0].end_ns <= events[1].end_ns);
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try global.writeJson(&w, 1);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "\"quote\\\"and\\\\slash\":") != null);
}

test "thread rings retain worker zones with overflow reported" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    defer deinit();
    global.beginFrame();
    const Worker = struct {
        fn run() void {
            registerThread("worker-test");
            defer unregisterThread();
            for (0..timeline.queue_len + 4) |_| scope("work").end();
        }
    };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{});
    thread.join();
    scope("main-work").end();
    global.endFrame();
    const f = global.recent(0).?;
    try std.testing.expectEqual(@as(u8, 1), f.scope_count);
    try std.testing.expectEqual(@as(u32, 0), f.scopes_foreign);
    try std.testing.expect(f.zones_dropped >= 4);
    const events = timeline.recent(0).slice();
    try std.testing.expect(events.len >= 2);
    try std.testing.expectEqualStrings("main-work", timeline.name(events[0].name));
    try std.testing.expectEqualStrings("work", timeline.name(events[1].name));
    try std.testing.expect(events[0].thread != events[1].thread);
}

test "ctx allocator counts a warm game frame and a quiet frame" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    defer deinit();
    global.beginFrame();
    global.endFrame();
    global.beginFrame();
    const s = scope("allocate");
    const a = gameAllocator();
    const bytes = try a.alloc(u8, 120);
    a.free(bytes);
    s.end();
    global.endFrame();
    const frame = global.recent(0).?;
    try std.testing.expectEqual(@as(u64, 1), frame.allocs);
    try std.testing.expectEqual(@as(u64, 120), frame.alloc_bytes);
    try std.testing.expectEqual(@as(u64, 1), frame.frees);
    try std.testing.expect(frame.alloc_violation);
    const events = timeline.recent(frame.index).slice();
    try std.testing.expect(events.len != 0);
    const event = events[0];
    try std.testing.expectEqual(@as(u64, 1), event.allocs);
    try std.testing.expectEqual(@as(u64, 120), event.free_bytes);
    global.beginFrame();
    global.endFrame();
    try std.testing.expectEqual(@as(u64, 0), global.recent(0).?.allocs);
    try std.testing.expect(!global.recent(0).?.alloc_violation);
}

test "a counting view wrapped over an unwrapped one counts each allocation once" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    defer deinit();
    const game: CountingAllocator = .{ .backing = std.testing.allocator, .tag = "game" };
    try std.testing.expectEqual(std.testing.allocator.vtable, CountingAllocator.unwrap(game.allocator()).vtable);
    try std.testing.expectEqual(std.testing.allocator.vtable, CountingAllocator.unwrap(std.testing.allocator).vtable);
    const effects: CountingAllocator = .{ .backing = CountingAllocator.unwrap(game.allocator()), .tag = "effects" };
    global.beginFrame();
    global.endFrame();
    global.beginFrame();
    const bytes = try effects.allocator().alloc(u8, 64);
    defer effects.allocator().free(bytes);
    global.endFrame();
    const frame = global.recent(0).?;
    try std.testing.expectEqual(@as(u64, 1), frame.allocs);
    // The live bytes land on "effects" only.
    var effects_live: ?f64 = null;
    for (timeline.recent(frame.index).slice()) |event| {
        if (event.kind != .live_bytes) continue;
        const name = timeline.name(event.name);
        try std.testing.expect(!std.mem.eql(u8, name, "game"));
        if (std.mem.eql(u8, name, "effects")) effects_live = event.value;
    }
    try std.testing.expectEqual(@as(?f64, 64), effects_live);
}

test "allocations and frees are counted per tag in each frame" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    defer deinit();
    const heap: CountingAllocator = .{ .backing = std.testing.allocator, .tag = "tag-heap" };
    const pool: CountingAllocator = .{ .backing = std.testing.allocator, .tag = "tag-pool" };
    global.beginFrame();
    global.endFrame();
    global.beginFrame();
    const a = try heap.allocator().alloc(u8, 16);
    const b = try heap.allocator().alloc(u8, 32);
    const c = try pool.allocator().alloc(u8, 8);
    heap.allocator().free(a);
    global.endFrame();
    const first = global.recent(0).?;
    const heap_row = for (first.tags[0..first.tag_count]) |t| {
        if (std.mem.eql(u8, t.name, "tag-heap")) break t;
    } else return error.MissingTag;
    try std.testing.expectEqual(@as(u64, 2), heap_row.allocs);
    try std.testing.expectEqual(@as(u64, 1), heap_row.frees);
    try std.testing.expectEqual(@as(u64, 32), heap_row.live_bytes);
    try std.testing.expectEqual(@as(f64, 2), try readMetric(first, "allocs:tag-heap"));
    try std.testing.expectEqual(@as(f64, 1), try readMetric(first, "allocs:tag-pool"));
    try std.testing.expectEqual(@as(f64, 1), try readMetric(first, "frees:tag-heap"));
    try std.testing.expectError(error.UnknownMetric, readMetric(first, "allocs:never-seen"));
    try std.testing.expect(knownMetric("allocs:tag-heap"));
    // The captured live-byte event carries the same counts.
    for (timeline.recent(first.index).slice()) |event| {
        if (event.kind == .live_bytes and std.mem.eql(u8, timeline.name(event.name), "tag-heap")) {
            try std.testing.expectEqual(@as(u64, 2), event.allocs);
            try std.testing.expectEqual(@as(u64, 1), event.frees);
        }
    }
    var json: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json.deinit();
    try global.writeJson(&json.writer, 1);
    try std.testing.expect(std.mem.indexOf(u8, json.written(), "\"tag-heap\":{\"allocs\":2,\"frees\":1,\"live_bytes\":32}") != null);

    // The next frame reports only its own operations; a quiet tag stays listed with zeros.
    global.beginFrame();
    heap.allocator().free(b);
    global.endFrame();
    const second = global.recent(0).?;
    try std.testing.expectEqual(@as(f64, 0), try readMetric(second, "allocs:tag-heap"));
    try std.testing.expectEqual(@as(f64, 1), try readMetric(second, "frees:tag-heap"));
    try std.testing.expectEqual(@as(f64, 0), try readMetric(second, "allocs:tag-pool"));
    pool.allocator().free(c);
}

test "a frame's per-tag counts survive an overflow of its zones" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    try init(.{ .history_frames = 3, .frame_events = 16, .lane_events = 256 });
    defer deinit();
    const heap: CountingAllocator = .{ .backing = std.testing.allocator, .tag = "overflow-heap" };
    global.beginFrame();
    global.endFrame();
    global.beginFrame();
    for (0..100) |_| mark("overflowing");
    const a = try heap.allocator().alloc(u8, 16);
    const b = try heap.allocator().alloc(u8, 16);
    heap.allocator().free(a);
    global.endFrame();
    const frame = global.recent(0).?;
    try std.testing.expect(frame.zones_dropped > 0);
    try std.testing.expectEqual(@as(f64, 2), try readMetric(frame, "allocs:overflow-heap"));
    try std.testing.expectEqual(@as(f64, 1), try readMetric(frame, "frees:overflow-heap"));
    var found = false;
    for (timeline.recent(frame.index).slice()) |event| {
        if (event.kind == .live_bytes and std.mem.eql(u8, timeline.name(event.name), "overflow-heap")) {
            found = true;
            try std.testing.expectEqual(@as(u64, 2), event.allocs);
            try std.testing.expectEqual(@as(u64, 1), event.frees);
        }
    }
    try std.testing.expect(found);
    heap.allocator().free(b);
}

test "tags past the frame table are counted as dropped, and tag metrics name what they cannot read" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    defer deinit();
    const names = comptime blk: {
        var out: [max_tags + 1][]const u8 = undefined;
        for (&out, 0..) |*n, i| n.* = std.fmt.comptimePrint("table-tag-{d}", .{i});
        break :blk out;
    };
    global.beginFrame();
    global.endFrame();
    global.beginFrame();
    mark("only-a-mark");
    var bufs: [max_tags + 1][]u8 = undefined;
    inline for (names, 0..) |tag, i| {
        const counting: CountingAllocator = .{ .backing = std.testing.allocator, .tag = tag };
        bufs[i] = try counting.allocator().alloc(u8, 8);
    }
    global.endFrame();
    const frame = global.recent(0).?;
    try std.testing.expectEqual(@as(u8, max_tags), frame.tag_count);
    try std.testing.expectEqual(@as(u8, 1), frame.tags_dropped);
    // Label ids are hash slots, so which tag overflowed is arbitrary: exactly one is unreadable, the rest read 1.
    var unreadable: usize = 0;
    inline for (names) |tag| {
        if (readMetric(frame, "allocs:" ++ tag)) |value| {
            try std.testing.expectEqual(@as(f64, 1), value);
        } else |err| {
            try std.testing.expectEqual(error.DataDropped, err);
            unreadable += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), unreadable);
    // A name only a mark (or any zone or plot) uses is not a tag.
    try std.testing.expectError(error.UnknownMetric, readMetric(frame, "allocs:only-a-mark"));
    try std.testing.expectError(error.UnknownMetric, readMetric(frame, "frees:only-a-mark"));
    var json: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json.deinit();
    try global.writeJson(&json.writer, 1);
    try std.testing.expect(std.mem.indexOf(u8, json.written(), "\"tags_dropped\":1,\"tag_allocs\":{") != null);
    for (bufs) |buf| std.testing.allocator.free(buf);
}

test "worker allocations between frames count at the next boundary" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    defer deinit();
    global.beginFrame();
    global.endFrame();
    const Worker = struct {
        fn run() void {
            registerThread("memory-worker");
            defer unregisterThread();
            const a = gameAllocator();
            for (0..10_000) |_| {
                const bytes = a.alloc(u8, 27) catch @panic("test allocation failed");
                a.free(bytes);
            }
        }
    };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{});
    thread.join();
    global.beginFrame();
    global.endFrame();
    const frame = global.recent(0).?;
    try std.testing.expectEqual(@as(u64, 10_000), frame.allocs);
    try std.testing.expectEqual(@as(u64, 270_000), frame.alloc_bytes);
    try std.testing.expectEqual(@as(u64, 10_000), frame.frees);
    try std.testing.expectEqual(@as(u64, 270_000), frame.free_bytes);
    try std.testing.expectEqual(@as(u32, 0), frame.zones_dropped);
    try std.testing.expect(frame.alloc_violation);
}

test "spike waits through the threshold and writes the trigger plus preceding history" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    defer deinit();
    const io = std.testing.io;
    const a = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const out = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    _ = try startCapture(.{ .spike = .{ .ms = 20, .before = 2 } }, out, "spike.gkprof");
    try std.testing.expectError(error.CapturePending, startCapture(.{ .frames = 1 }, out, null));
    for ([_]u64{ 9, 12, 17, 20, 21 }, 0..) |time_ms, index| {
        global.beginFrame();
        global.cur.frame_ns = time_ms * std.time.ns_per_ms;
        plot("sample", index);
        mark("test-marker");
        global.endFrame();
        if (index < 4) try std.testing.expectEqual(.pending, captureStatus());
    }
    capture.join();
    try std.testing.expectEqual(.ready, captureStatus());
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const bytes = try tmp.dir.readFileAlloc(io, "spike.gkprof", arena.allocator(), .limited(8192));
    const profile = try data.decode(arena.allocator(), bytes);
    try std.testing.expectEqual(@as(usize, 3), profile.frames.len);
    try std.testing.expectEqual(@as(u64, 2), profile.frames[0].index);
    try std.testing.expectEqual(@as(u64, 4), profile.frames[2].index);
    try std.testing.expectEqual(@as(f64, 4), global.aggregate("plot:sample", .last, 1).?);
    const events = profile.frames[2].events;
    try std.testing.expectEqual(.plot, events[0].kind);
    try std.testing.expectEqual(.mark, events[1].kind);
}

test "a stale capture handle cannot cancel a later request" {
    if (!enabled) return error.SkipZigTest;
    const first = try startCapture(.{ .frames = 1 }, ".", "first.gkprof");
    first.cancel();
    const later = try startCapture(.{ .frames = 2 }, ".", "later.gkprof");
    defer later.cancel();
    first.cancel();
    try std.testing.expectEqual(.idle, first.status());
    try std.testing.expectEqual(.pending, later.status());
}

test "an in-frame capture can be canceled or armed after a discarded frame" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    defer deinit();
    var path: [128]u8 = undefined;
    const out = try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}", .{temp.sub_path});
    global.beginFrame();
    const canceled = try startCapture(.{ .frames = 1 }, out, "canceled.gkprof");
    try std.testing.expectEqual(.pending, canceled.status());
    try std.testing.expect(!canceled.submitted());
    try std.testing.expectError(error.CapturePending, startCapture(.{ .frames = 1 }, out, null));
    canceled.cancel();
    global.discardFrame();
    try std.testing.expectEqual(.idle, canceled.status());

    global.beginFrame();
    const kept = try startCapture(.{ .frames = 1 }, out, "kept.gkprof");
    global.discardFrame();
    try std.testing.expectEqual(@as(usize, 0), global.count());
    try std.testing.expectEqual(.pending, kept.status());
    global.beginFrame();
    global.endFrame();
    capture.join();
    try std.testing.expectEqual(.ready, kept.status());
}

test "a leaked zone every frame preserves parent and legacy scope totals" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    defer deinit();
    var stale: Scoped = .{};
    for (0..200) |i| {
        global.beginFrame();
        const enclosing = scope("enclosing-leak");
        _ = zone("leak");
        enclosing.end();
        // Also leave a whole stack open, for the next frame to clear.
        if (i == 0) stale = scope("leak-at-boundary");
        if (i == 1) {
            const current = zone("fresh");
            stale.end();
            current.end();
        }
        global.endFrame();
        const f = global.recent(0).?;
        try std.testing.expectEqual(@as(u32, if (i == 1) 2 else 1), f.zones_dropped);
        try std.testing.expectEqual(@as(usize, if (i == 1) 2 else 1), timeline.recent(f.index).slice().len);
        if (i == 1) {
            try std.testing.expect(metricValue(f, "scope:leak-at-boundary").? > 0);
            try std.testing.expectEqual(@as(?f64, null), metricValue(f, "zone:leak-at-boundary"));
        }
        try std.testing.expect(metricValue(f, "scope:enclosing-leak").? > 0);
        try std.testing.expect(metricValue(f, "zone:enclosing-leak").? > 0);
    }
}

test "100 worker lifetimes release and reuse drained lanes without relabeling history" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    try init(.{ .lane_count = 2, .history_frames = 120 });
    defer deinit();
    const Worker = struct {
        fn run(label: []const u8, i: usize) void {
            if (i % 2 == 0) registerThread(label);
            defer unregisterThread();
            plot("lifetime", i);
        }
    };
    for (0..100) |i| {
        var buf: [32]u8 = undefined;
        const label = if (i % 2 == 0) try std.fmt.bufPrint(&buf, "lifetime-{d}", .{i}) else "worker";
        const thread = try std.Thread.spawn(.{}, Worker.run, .{ label, i });
        thread.join();
        global.beginFrame();
        global.endFrame();
        try std.testing.expectEqual(@as(u32, 0), global.recent(0).?.zones_dropped);
    }
    for (0..100) |i| {
        var buf: [32]u8 = undefined;
        const label = if (i % 2 == 0) try std.fmt.bufPrint(&buf, "lifetime-{d}", .{i}) else "worker";
        const events = timeline.recent(global.recent(99 - i).?.index).slice();
        for (events) |e| {
            if (e.kind != .plot) continue;
            try std.testing.expectEqualStrings(label, timeline.threadName(e.thread));
            try std.testing.expectEqual(@as(f64, @floatFromInt(i)), e.value);
            break;
        } else return error.MissingWorkerEvent;
    }
}

test "profiler config bounds history and event capacity" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    try init(.{ .history_frames = 3, .frame_events = 2, .lane_events = 4 });
    defer deinit();
    for (0..5) |_| {
        global.beginFrame();
        for (0..5) |_| mark("bounded");
        global.endFrame();
    }
    try std.testing.expectEqual(@as(usize, 3), global.count());
    const frame = global.recent(0).?;
    try std.testing.expectEqual(@as(usize, 2), timeline.recent(frame.index).slice().len);
    try std.testing.expectEqual(@as(u32, 3), frame.zones_dropped);
}

test "capture pressure publishes a valid prefix and releases its buffer" {
    if (!enabled) return error.SkipZigTest;
    try init(.{ .capture_bytes = data.frameByteBound((Config{}).frame_events) });
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    defer deinit();
    var path_buf: [128]u8 = undefined;
    const out = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try std.testing.expectError(error.SpikeCaptureTooLarge, startCapture(.{ .spike = .{ .ms = 20, .before = 1 } }, out, null));
    const handle = try startCapture(.{ .frames = 40 }, out, "truncated.gkprof");
    try std.testing.expectEqual(data.frameByteBound((Config{}).frame_events), capture.buffer.len);
    for (0..40) |_| {
        global.beginFrame();
        for (0..200) |_| mark("pressure");
        global.endFrame();
    }
    capture.join();
    try std.testing.expectEqual(.ready, handle.status());
    try std.testing.expectEqual(@as(usize, 0), capture.buffer.len);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const bytes = try tmp.dir.readFileAlloc(std.testing.io, "truncated.gkprof", arena.allocator(), .limited(data.max_file_bytes));
    const profile = try data.decode(arena.allocator(), bytes);
    try std.testing.expect(profile.truncated);
    try std.testing.expect(profile.frames.len > 0 and profile.frames.len < 40);
    for (profile.frames, 0..) |frame, i| try std.testing.expectEqual(i, frame.index);
}

test "workerIdle drops unfinished jobs and restores an outermost zone" {
    if (!enabled) return error.SkipZigTest;
    try init(.{});
    defer deinit();
    const Worker = struct {
        fn run() void {
            registerThread("job-loop");
            defer unregisterThread();
            for (0..200) |_| {
                _ = zone("unfinished-job");
                workerIdle();
                zone("next-job").end();
            }
        }
    };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{});
    thread.join();
    global.beginFrame();
    global.endFrame();
    const frame = global.recent(0).?;
    try std.testing.expectEqual(@as(u32, 200), frame.zones_dropped);
    const events = timeline.recent(frame.index).slice();
    try std.testing.expectEqual(@as(usize, 200), events.len);
    for (events) |event| try std.testing.expectEqual(@as(u8, 0), event.depth);
}

test "discarding early frames preserves history and leaves space for the next frame's zones" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    try init(.{ .lane_events = 8 });
    defer deinit();
    global.beginFrame();
    global.discardFrame();
    try std.testing.expectEqual(@as(usize, 0), global.count());
    try std.testing.expectEqual(@as(u64, 0), global.prev_start);

    global.beginFrame();
    global.endFrame();
    const start = global.recent(0).?.start_ns;
    for (0..64) |_| {
        global.beginFrame();
        zone("watch while waiting").end();
        global.discardFrame();
    }
    try std.testing.expectEqual(@as(usize, 1), global.count());
    try std.testing.expectEqual(start, global.recent(0).?.start_ns);
    try std.testing.expectEqual(start, global.prev_start);

    global.beginFrame();
    zone("next game frame").end();
    global.endFrame();
    try std.testing.expectEqual(@as(u32, 0), global.recent(0).?.zones_dropped);
    try std.testing.expect(try global.measure("zone:next game frame", .last, 1) > 0);
}

test "a window present records its acquire and submit waits and an offscreen render records none" {
    if (!enabled) return error.SkipZigTest;
    const agent = @import("agent/agent.zig");
    const drawer_mod = @import("gpu/drawer.zig");
    deinit();
    agent.applyHeadless();
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    try init(.{});
    defer deinit();
    const window = sdl.SDL_CreateWindow("Present wait", 128, 128, 0) orelse return error.TestWindow;
    defer sdl.SDL_DestroyWindow(window);
    var device = try dev.Device.init();
    defer device.deinit();
    try std.testing.expect(sdl.SDL_ClaimWindowForGPUDevice(device.handle, window));
    defer sdl.SDL_ReleaseWindowFromGPUDevice(device.handle, window);
    var drawer = try drawer_mod.Drawer.init(std.testing.allocator, device, .{ .max_quads = 64 });
    defer drawer.deinit();
    var target = try drawer_mod.Offscreen.init(device, 64, 64);
    defer target.deinit();

    global.beginFrame();
    _ = try drawer.present(window, .{});
    global.endFrame();
    // Zone names are published on first use, so look it up after the present.
    const wait_id = timeline.findName(present_wait_zone);
    try std.testing.expect(wait_id != null);
    const presented = global.recent(0).?;
    var waits: usize = 0;
    for (timeline.recent(presented.index).slice()) |event| {
        if (event.kind == .zone and wait_id != null and event.name == wait_id.?) waits += 1;
    }
    // One for the swapchain acquire, one for the submit that presents.
    try std.testing.expectEqual(@as(usize, 2), waits);
    try std.testing.expect(presented.present_wait_ns > 0);

    global.beginFrame();
    _ = try drawer.render(target, .{});
    global.endFrame();
    const rendered = global.recent(0).?;
    for (timeline.recent(rendered.index).slice()) |event| {
        try std.testing.expect(!(event.kind == .zone and wait_id != null and event.name == wait_id.?));
    }
    try std.testing.expectEqual(@as(u64, 0), rendered.present_wait_ns);
}

test "hardware counter metric names are known and gate on availability" {
    for ([_][]const u8{ "ipc", "l1d_miss", "l1d_miss_pct", "llc_ref", "llc_miss", "llc_miss_pct", "dtlb_miss", "branch_miss_pct", "cycles", "instructions", "l1d_loads", "branches", "branch_miss" }) |name| {
        try std.testing.expect(knownMetric(name));
    }
    var f: FrameStats = .{};
    try std.testing.expectEqual(@as(?f64, null), metricValue(&f, "ipc"));
    try std.testing.expectError(error.Unavailable, readMetric(&f, "llc_miss"));
    const E = hwc.Event;
    f.hw = .{ .valid = true, .mask = hwc.bit(.cycles) | hwc.bit(.instructions) | hwc.bit(.llc_miss) | hwc.bit(.llc_ref) };
    f.hw.counts[@intFromEnum(E.cycles)] = 1000;
    f.hw.counts[@intFromEnum(E.instructions)] = 2500;
    f.hw.counts[@intFromEnum(E.llc_ref)] = 400;
    f.hw.counts[@intFromEnum(E.llc_miss)] = 100;
    try std.testing.expectEqual(@as(f64, 2.5), metricValue(&f, "ipc").?);
    try std.testing.expectEqual(@as(f64, 100), metricValue(&f, "llc_miss").?);
    try std.testing.expectEqual(@as(f64, 25), metricValue(&f, "llc_miss_pct").?);
    // The L1d events were not counted on this machine: unavailable, never zero.
    try std.testing.expectEqual(@as(?f64, null), metricValue(&f, "l1d_miss_pct"));
}

test "a counter the PMU lacked is unavailable in frames, scopes and ratios, never zero" {
    var h: Hw = .{ .valid = true, .mask = hwc.bit(.l1d_loads) | hwc.bit(.cycles) | hwc.bit(.instructions) };
    h.counts[@intFromEnum(hwc.Event.l1d_loads)] = 1000;
    h.counts[@intFromEnum(hwc.Event.cycles)] = 100;
    h.counts[@intFromEnum(hwc.Event.instructions)] = 150;
    try std.testing.expectEqual(@as(?u64, 1000), h.count(.l1d_loads));
    try std.testing.expectEqual(@as(?u64, null), h.count(.l1d_miss));
    try std.testing.expectEqual(@as(?f64, null), h.percent(.l1d_miss, .l1d_loads));
    try std.testing.expectEqual(@as(?f64, 1.5), h.ipc());
    var f: FrameStats = .{ .hw = h };
    try std.testing.expectEqual(@as(?f64, null), metricValue(&f, "l1d_miss"));
    try std.testing.expectEqual(@as(?f64, null), metricValue(&f, "l1d_miss_pct"));
    try std.testing.expectEqual(@as(?f64, 1000), metricValue(&f, "l1d_loads"));
    // A scope sums its calls and keeps only the events complete in every call.
    var scope_time: ScopeTime = .{};
    var call: hwc.Delta = .{ .mask = hwc.bit(.cycles) | hwc.bit(.l1d_miss) };
    call.counts[@intFromEnum(hwc.Event.l1d_miss)] = 5;
    scope_time.add(10, call, 4);
    call.mask = hwc.bit(.cycles);
    scope_time.add(10, call, 4);
    try std.testing.expectEqual(hwc.bit(.cycles), scope_time.hw_mask);
    try std.testing.expectEqual(@as(u64, 8), scope_time.items);
    scope_time.add(10, null, 100);
    // `items` counts every call; the per-item hardware ratios use only the counted ones.
    try std.testing.expectEqual(@as(u64, 108), scope_time.items);
    try std.testing.expectEqual(@as(u64, 8), scope_time.hw_items);
    try std.testing.expectEqual(@as(u32, 3), scope_time.calls);
}

test "memory regions are listed by the profile reply" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    try init(.{});
    defer deinit();
    memoryRegion("units", 2_400_000);
    memoryRegion("units", 2_500_000);
    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeHw(&w, &global, 1);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "\"name\":\"units\",\"bytes\":2500000,\"fits\":\"") != null);
}

test "scopes carry counter deltas and misses per item" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    defer deinit();
    global.beginFrame();
    var s = scope("hw-work");
    s.items(1000);
    var x: u64 = 1;
    for (0..200_000) |i| x = x *% 6364136223846793005 +% i;
    std.mem.doNotOptimizeAway(x);
    s.end();
    global.endFrame();
    const f = global.recent(0).?;
    if (hwc.status() != .open) {
        try std.testing.expect(!f.hw.valid);
        try std.testing.expect(hardwareReason().len != 0);
        return;
    }
    try std.testing.expect(f.hw.valid);
    try std.testing.expect(metricValue(f, "cycles").? > 100_000);
    try std.testing.expectEqual(@as(u64, 1000), f.scopes[0].items);
    if (hwc.info().rdpmc) {
        try std.testing.expectEqual(@as(u32, 1), f.scopes[0].hw_calls);
        try std.testing.expect(f.scopes[0].hw[@intFromEnum(hwc.Event.cycles)] > 100_000);
        try std.testing.expect(f.scopes[0].hw[@intFromEnum(hwc.Event.cycles)] <= f.hw.counts[@intFromEnum(hwc.Event.cycles)]);
    }
    var buf: [16384]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeQuery(&w, .top, 1, 16.6);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "\"scopes\":[{\"name\":\"hw-work\"") != null);
}

test "stage scopes count instructions per stage when per-scope counters work, and nothing otherwise" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    defer deinit();
    global.beginFrame();
    const outer = stage(.@"drawer.prepare");
    var x: u64 = 1;
    for (0..100_000) |i| x = x *% 6364136223846793005 +% i;
    const inner = stage(.@"scene3d.sort");
    for (0..200_000) |i| x = x *% 6364136223846793005 +% i;
    std.mem.doNotOptimizeAway(x);
    inner.end();
    // The same stage again in the frame adds up.
    stage(.@"scene3d.sort").end();
    outer.end();
    global.endFrame();
    const f = global.recent(0).?;
    const prepare = f.stages[@intFromEnum(Stage.@"drawer.prepare")];
    const sort = f.stages[@intFromEnum(Stage.@"scene3d.sort")];
    if (!hwc.scopesCount()) {
        // No counters: no stage was counted, and the scope never took a slot.
        for (f.stages) |st| try std.testing.expectEqual(@as(u32, 0), st.calls);
        try std.testing.expectEqual(@as(?u64, null), prepare.count(.instructions));
        try std.testing.expectError(error.Unavailable, readMetric(f, "stage:scene3d.sort"));
        return;
    }
    try std.testing.expectEqual(@as(u32, 1), prepare.calls);
    try std.testing.expectEqual(@as(u32, 2), sort.calls);
    const sort_instructions = sort.count(.instructions) orelse return error.TestUnexpectedResult;
    const prepare_instructions = prepare.count(.instructions) orelse return error.TestUnexpectedResult;
    try std.testing.expect(sort_instructions > 200_000);
    // The outer stage includes the inner one and is inside the frame's own count.
    try std.testing.expect(prepare_instructions >= sort_instructions + 100_000);
    try std.testing.expect(prepare_instructions <= f.hw.count(.instructions).?);
    try std.testing.expectEqual(@as(f64, @floatFromInt(sort_instructions)), try readMetric(f, "stage:scene3d.sort"));
    try std.testing.expectError(error.Unavailable, readMetric(f, "stage:scene3d.encode_ao"));
    try std.testing.expectError(error.UnknownMetric, readMetric(f, "stage:nonsense"));
    try std.testing.expect(knownMetric("stage:scene3d.sort"));
}

test "with the counters off a stage scope takes no slot" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    defer deinit();
    hwc.disable();
    global.beginFrame();
    const s = stage(.@"drawer.encode");
    try std.testing.expectEqual(@as(u8, 0), s.slot.index);
    s.end();
    global.endFrame();
    for (global.recent(0).?.stages) |st| try std.testing.expectEqual(@as(u32, 0), st.calls);
}

test "stage counters are in the profile JSON and a capture file, and absent when not counted" {
    if (!enabled) return error.SkipZigTest;
    deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    defer deinit();
    const io = std.testing.io;
    var path_buf: [128]u8 = undefined;
    const out = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    _ = try startCapture(.{ .frames = 2 }, out, "stages.gkprof");
    for (0..2) |n| {
        global.beginFrame();
        // Inject what a counted stage would have recorded, so the path from frame to file does not need a PMU.
        if (n == 1) {
            var d: hwc.Delta = .{ .mask = hwc.bit(.instructions) | hwc.bit(.cycles) };
            d.counts[@intFromEnum(hwc.Event.instructions)] = 1234;
            d.counts[@intFromEnum(hwc.Event.cycles)] = 777;
            global.cur.stages[@intFromEnum(Stage.@"scene3d.vat")].add(d);
            global.cur.stages[@intFromEnum(Stage.@"scene3d.vat")].add(d);
            // A stage that ran twice with one call not counted (a full scope stack): both calls, one counted.
            global.cur.stages[@intFromEnum(Stage.@"scene3d.sort")].add(d);
            global.cur.stages[@intFromEnum(Stage.@"scene3d.sort")].add(null);
            // A stage that ran and was not counted at all.
            global.cur.stages[@intFromEnum(Stage.@"drawer.submit")].add(null);
        }
        global.endFrame();
    }
    capture.join();
    try std.testing.expectEqual(.ready, captureStatus());

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const bytes = try tmp.dir.readFileAlloc(io, "stages.gkprof", arena.allocator(), .limited(1 << 20));
    const profile = try data.decode(arena.allocator(), bytes);
    try std.testing.expectEqual(@as(u16, 6), profile.version);
    try std.testing.expectEqual(@as(usize, 2), profile.frames.len);
    try std.testing.expectEqual(@as(usize, 0), profile.frames[0].scopes.len);
    const records = profile.frames[1].scopes;
    try std.testing.expectEqual(@as(usize, 3), records.len);
    try std.testing.expectEqualStrings("drawer.submit", profile.scope_names[records[0].scope]);
    try std.testing.expectEqual(@as(u32, 1), records[0].calls);
    try std.testing.expectEqual(@as(u32, 0), records[0].hw_calls);
    try std.testing.expectEqual(@as(u16, 0), records[0].mask);
    try std.testing.expectEqualStrings("scene3d.vat", profile.scope_names[records[1].scope]);
    try std.testing.expectEqual(@as(u32, 2), records[1].calls);
    try std.testing.expectEqual(@as(u32, 2), records[1].hw_calls);
    try std.testing.expectEqual(@as(u64, 2468), records[1].counts[@intFromEnum(hwc.Event.instructions)]);
    try std.testing.expectEqual(@as(u64, 1554), records[1].counts[@intFromEnum(hwc.Event.cycles)]);
    try std.testing.expectEqual(@as(u64, 0), records[1].counts[@intFromEnum(hwc.Event.llc_miss)]);
    try std.testing.expectEqualStrings("scene3d.sort", profile.scope_names[records[2].scope]);
    try std.testing.expectEqual(@as(u32, 2), records[2].calls);
    try std.testing.expectEqual(@as(u32, 1), records[2].hw_calls);

    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try global.writeJson(&w, 2);
    const json = w.buffered();
    const stage_hw = std.mem.indexOf(u8, json, "\"stage_hw\":{\"drawer.submit\":{\"calls\":1,\"hw_calls\":0,\"hw\":[null,null,null,null,null,null,null,null,null]},\"scene3d.vat\":{\"calls\":2,\"hw_calls\":2,\"hw\":[1554,2468,null,null,null,null,null,null,null]},\"scene3d.sort\":{\"calls\":2,\"hw_calls\":1,\"hw\":[777,1234,null,null,null,null,null,null,null]}}") orelse return error.TestUnexpectedResult;
    // Only the second frame has the key.
    try std.testing.expect(std.mem.indexOf(u8, json[0..stage_hw], "stage_hw") == null);
    try std.testing.expectEqual(@as(f64, 2468), try readMetric(global.recent(0).?, "stage:scene3d.vat"));
    // A stage with an uncounted call has no whole-stage value, and neither has one that was never counted.
    try std.testing.expectError(error.Unavailable, readMetric(global.recent(0).?, "stage:scene3d.sort"));
    try std.testing.expectError(error.Unavailable, readMetric(global.recent(0).?, "stage:drawer.submit"));
}

test "stage scopes compile to nothing without the profiler" {
    if (enabled) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 0), @sizeOf(StageScope));
    stage(.@"drawer.prepare").end();
    try std.testing.expectEqual(@as(?u64, null), StageHw.count(.{}, .instructions));
    try std.testing.expectEqualStrings("profiler not compiled in", hardwareReason());
}

test {
    _ = hwc;
    _ = cache;
}
