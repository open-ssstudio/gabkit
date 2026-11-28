//! Frame profiler: CPU scopes, the drawer's stage times and per-frame counters in a fixed ring of the last frames.
//! Compiled to nothing when the `profiler` build option is off (default: on in Debug, off otherwise): every method below
//! then returns at once and the ring has no storage. Nothing here allocates. One thread (the game's, the one that calls
//! `beginFrame`) drives it: a scope ended on any other thread is dropped and counted in `scopes_foreign`, never timed.
//! See docs/host.md "Frame profiler".
const std = @import("std");
const sdl = @import("sdl");
const dev = @import("gpu/device.zig");
const batch = @import("gpu/batch.zig");
const draw = @import("gk_ui").draw;

pub const enabled = @import("host_options").profiler;
/// Frames kept (four seconds at 60 Hz).
pub const ring_len = 240;
/// Distinct scope names per frame; more are counted in `scopes_dropped` and not timed.
pub const max_scopes = 24;

pub fn nowNs() u64 {
    return sdl.SDL_GetTicksNS();
}

pub const ScopeTime = struct { name: []const u8 = "", ns: u64 = 0, calls: u32 = 0 };

/// What one frame cost. Times are nanoseconds. `gpu_ns` is an approximation, see `Profiler.gpu_sync`.
pub const FrameStats = struct {
    index: u64 = 0,
    /// Wall time from the previous frame's start to this one's: the delivered frame time.
    frame_ns: u64 = 0,
    /// The game's `tick`s and `frame` callbacks, which include the drawer's CPU work and its blocking waits.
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
    /// Light passes (0 or 1) and the lights drawn (docs/host.md, "2D lighting"); 0 with lighting off.
    light_passes: u32 = 0,
    lights: u32 = 0,
    /// Lights over the tier's cap that were not drawn.
    lights_dropped: u32 = 0,
    shadow_occluders_dropped: u32 = 0,
    shadow_segments_dropped: u32 = 0,
    command_buffers: u32 = 0,
    submits: u32 = 0,
    /// GPU creates or submits that broke the frame-boundary rule (docs/host.md); always zero in a correct game.
    violations: u32 = 0,
    presents: u32 = 0,
    scope_count: u8 = 0,
    scopes_dropped: u32 = 0,
    /// Scopes ended on a thread other than the frame's, which are not timed (see the module doc).
    scopes_foreign: u32 = 0,
    scopes: [max_scopes]ScopeTime = @splat(.{}),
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
};

/// A running scope; `end` adds its time to the frame. Empty (and free) when the profiler is off.
pub const Scoped = struct {
    name: []const u8 = "",
    start: u64 = 0,

    pub fn end(s: Scoped) void {
        if (!enabled) return;
        global.addScope(s.name, nowNs() -| s.start);
    }
};

/// `const s = profiler.scope("ai"); defer s.end();` adds the time to scope "ai" in the current frame. `name` must be
/// a string that outlives the program (a literal): scopes are matched by pointer first.
pub fn scope(name: []const u8) Scoped {
    if (!enabled) return .{};
    return .{ .name = name, .start = nowNs() };
}

pub const begin = scope;

pub const Metric = enum {
    frame_ms,
    cpu_ms,
    gpu_ms,
    fence_wait_ms,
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

/// Whether `name` is a metric `metricValue` knows: a `Metric` field, or `scope:NAME`.
pub fn knownMetric(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "scope:") and name.len > "scope:".len or std.meta.stringToEnum(Metric, name) != null;
}

pub fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

/// One frame's value of a metric: `frame_ms`, `draws`, ... or `scope:NAME` (the scope's milliseconds).
pub fn metricValue(f: *const FrameStats, name: []const u8) ?f64 {
    if (std.mem.startsWith(u8, name, "scope:")) {
        const want = name["scope:".len..];
        for (f.scopes[0..f.scope_count]) |s| if (std.mem.eql(u8, s.name, want)) return ms(s.ns);
        return 0;
    }
    const metric = std.meta.stringToEnum(Metric, name) orelse return null;
    return switch (metric) {
        .frame_ms => ms(f.frame_ns),
        .cpu_ms => ms(f.cpu_ns),
        .gpu_ms => ms(f.gpu_ns),
        .fence_wait_ms => ms(f.fence_wait_ns),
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
        .command_buffers => @floatFromInt(f.command_buffers),
        .submits => @floatFromInt(f.submits),
        .violations => @floatFromInt(f.violations),
    };
}

pub const Profiler = struct {
    ring: [if (enabled) ring_len else 0]FrameStats = undefined,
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
    /// The thread that began the current frame; scopes ended elsewhere are dropped (`addScope`).
    frame_thread: std.atomic.Value(u64) = .init(0),
    /// Scopes dropped this frame because another thread ended them.
    foreign_scopes: std.atomic.Value(u32) = .init(0),

    /// Start of the game's callbacks for one frame.
    pub fn beginFrame(p: *Profiler) void {
        if (!enabled) return;
        const now = nowNs();
        p.cur = .{ .index = p.finished };
        p.cur.frame_ns = if (p.prev_start == 0) 0 else now -| p.prev_start;
        p.prev_start = now;
        p.frame_start = now;
        p.base = dev.counters;
        p.foreign_scopes.store(0, .monotonic);
        p.frame_thread.store(threadId(), .release);
        p.in_frame = true;
    }

    pub fn setTicks(p: *Profiler, ticks: u32) void {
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
        f.presents += 1;
    }

    /// End of the game's callbacks: folds the GPU counters in and pushes the frame into the ring.
    pub fn endFrame(p: *Profiler) void {
        if (!enabled or !p.in_frame) return;
        p.in_frame = false;
        const now = dev.counters;
        const f = &p.cur;
        f.cpu_ns = nowNs() -| p.frame_start;
        f.scopes_foreign = p.foreign_scopes.load(.monotonic);
        f.textures_created = @intCast(now.textures_created - p.base.textures_created);
        f.texture_bytes_created = now.texture_bytes_created - p.base.texture_bytes_created;
        f.command_buffers = @intCast(now.command_buffers - p.base.command_buffers);
        f.submits = @intCast(now.submits - p.base.submits);
        f.violations = @intCast(now.violations - p.base.violations);
        f.fence_wait_ns = now.fence_wait_ns - p.base.fence_wait_ns;
        const samples = now.gpu_samples - p.base.gpu_samples;
        if (samples != 0) f.gpu_ns = (now.gpu_latency_ns - p.base.gpu_latency_ns) / samples;
        p.ring[p.finished % ring_len] = f.*;
        p.finished += 1;
    }

    fn threadId() u64 {
        return @intCast(std.Thread.getCurrentId());
    }

    fn addScope(p: *Profiler, name: []const u8, ns: u64) void {
        // The frame's data is single-threaded: a scope another thread ends would race `scopes` and `scope_count`.
        const frame_thread = p.frame_thread.load(.acquire);
        if (frame_thread != threadId()) {
            if (frame_thread != 0) _ = p.foreign_scopes.fetchAdd(1, .monotonic);
            return;
        }
        if (!p.in_frame) return;
        const f = &p.cur;
        for (f.scopes[0..f.scope_count]) |*s| {
            if (s.name.ptr == name.ptr and s.name.len == name.len or std.mem.eql(u8, s.name, name)) {
                s.ns += ns;
                s.calls += 1;
                return;
            }
        }
        if (f.scope_count == max_scopes) {
            f.scopes_dropped += 1;
            return;
        }
        f.scopes[f.scope_count] = .{ .name = name, .ns = ns, .calls = 1 };
        f.scope_count += 1;
    }

    /// Frames available, at most `ring_len`.
    pub fn count(p: *const Profiler) usize {
        if (!enabled) return 0;
        return @intCast(@min(p.finished, ring_len));
    }

    /// The `i`th newest finished frame (0 is the latest).
    pub fn recent(p: *const Profiler, i: usize) ?*const FrameStats {
        if (!enabled or i >= p.count()) return null;
        return &p.ring[(p.finished - 1 - i) % ring_len];
    }

    /// `agg` of `metric` over the newest `frames` finished frames; null for an unknown metric or no finished frame.
    pub fn aggregate(p: *const Profiler, metric: []const u8, agg: Agg, frames: usize) ?f64 {
        if (!enabled) return null;
        const n = @min(@max(frames, 1), p.count());
        if (n == 0) return null;
        var values: [if (enabled) ring_len else 0]f64 = undefined;
        for (0..n) |i| values[i] = metricValue(p.recent(i).?, metric) orelse return null;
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
        try w.print("\"gpu_sync\":{},\"total\":{d},\"kept\":{d},\"frames\":[", .{ p.gpu_sync, p.finished, p.count() });
        var i = take;
        while (i > 0) {
            i -= 1;
            const f = p.recent(i).?;
            try w.print("{s}{{\"i\":{d},\"frame_ms\":{d:.3},\"cpu_ms\":{d:.3},\"gpu_ms\":{d:.3},\"fence_wait_ms\":{d:.3},\"ticks\":{d}," ++
                "\"stages_ms\":{{\"setup\":{d:.3},\"prepare\":{d:.3},\"staging\":{d:.3},\"acquire\":{d:.3},\"encode\":{d:.3},\"submit\":{d:.3}}}," ++
                "\"draws\":{d},\"vertices\":{d},\"quads\":{d},\"instances\":{d},\"uploads\":{d},\"upload_bytes\":{d}," ++
                "\"textures_created\":{d},\"texture_bytes_created\":{d},\"texture_bytes_resident\":{d},\"atlas_pages\":{d},\"material_switches\":{d},\"post_passes\":{d},\"light_passes\":{d},\"lights\":{d},\"lights_dropped\":{d}", .{
                if (i == take - 1) "" else ",",
                f.index,
                ms(f.frame_ns),
                ms(f.cpu_ns),
                ms(f.gpu_ns),
                ms(f.fence_wait_ns),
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
            try w.print(",\"shadow_occluders_dropped\":{d},\"shadow_segments_dropped\":{d},\"command_buffers\":{d},\"submits\":{d},\"violations\":{d}", .{
                f.shadow_occluders_dropped,
                f.shadow_segments_dropped,
                f.command_buffers,
                f.submits,
                f.violations,
            });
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
        for ([_][]const u8{ "frame_ms", "cpu_ms", "gpu_ms" }, 0..) |name, k| {
            try w.print("{s}\"{s}\":{{\"avg\":{d:.3},\"p95\":{d:.3},\"max\":{d:.3}}}", .{
                if (k == 0) "" else ",",
                name,
                p.aggregate(name, .avg, take) orelse 0,
                p.aggregate(name, .p95, take) orelse 0,
                p.aggregate(name, .max, take) orelse 0,
            });
        }
        try w.writeByte('}');
    }
};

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
    fn text(o: *Overlay, x: f32, y: f32, scale: f32, text_bytes: []const u8, color: draw.Color) f32 {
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
        const height = pad * 2 + graph_h + line * @as(f32, @floatFromInt(5 + scope_lines)) + scale;
        o.rect(x, y, width, height, .{ .r = 8, .g = 12, .b = 18, .a = 200 });
        // Graph, oldest left.
        const gx = x + pad;
        const gy = y + pad;
        const bar = (width - 2 * pad) / graph_frames;
        const n = @min(p.count(), graph_frames);
        var i = n;
        while (i > 0) {
            i -= 1;
            const f = p.recent(i).?;
            const v = ms(f.frame_ns);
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
        o.printLine(&ty, x + pad, scale, white, std.fmt.bufPrint(&buf, "CPU {d:.1}  GPU~ {d:.1}  WAIT {d:.1}", .{ ms(last.cpu_ns), ms(last.gpu_ns), ms(last.fence_wait_ns) }) catch "");
        o.printLine(&ty, x + pad, scale, white, std.fmt.bufPrint(&buf, "DRAWS {d}  VERT {d}  INST {d}", .{ last.draws, last.vertices, last.instances }) catch "");
        var up: [16]u8 = undefined;
        var res: [16]u8 = undefined;
        var made: [16]u8 = undefined;
        o.printLine(&ty, x + pad, scale, white, std.fmt.bufPrint(&buf, "UP {d} / {s}  TEX +{d} {s} / {s}", .{ last.uploads, size(&up, last.upload_bytes), last.textures_created, size(&made, last.texture_bytes_created), size(&res, last.texture_bytes_resident) }) catch "");
        o.printLine(&ty, x + pad, scale, if (last.violations != 0) .{ .r = 230, .g = 80, .b = 70, .a = 255 } else dim, std.fmt.bufPrint(&buf, "ATLAS {d}  CMD {d}  SUBMIT {d}  BAD {d}", .{ last.atlas_pages, last.command_buffers, last.submits, last.violations }) catch "");
        for (last.scopes[0..scope_lines]) |s| o.printLine(&ty, x + pad, scale, dim, std.fmt.bufPrint(&buf, "{s} {d:.2} MS", .{ s.name, ms(s.ns) }) catch "");
        return o.quads[0..o.len];
    }

    fn printLine(o: *Overlay, y: *f32, x: f32, scale: f32, color: draw.Color, bytes: []const u8) void {
        _ = o.text(x, y.*, scale, bytes, color);
        y.* += 6 * scale;
    }
};

/// "812", "56K" or "4.2M" for a byte count.
fn size(buf: []u8, bytes: u64) []const u8 {
    const f: f64 = @floatFromInt(bytes);
    return (if (bytes >= 1 << 20) std.fmt.bufPrint(buf, "{d:.1}M", .{f / (1 << 20)}) else if (bytes >= 1 << 10) std.fmt.bufPrint(buf, "{d:.0}K", .{f / (1 << 10)}) else std.fmt.bufPrint(buf, "{d}", .{bytes})) catch "";
}

var overlay_state: Overlay = .{};

/// The overlay's quads while it is shown (F3, `gk-ctl profile show`), else none: append it to the frame's layers as
/// `.{ .world = host.profiler.overlay(8, 8, 2) }`, last so it covers the scene.
pub fn overlay(x: f32, y: f32, scale: f32) []const batch.World {
    if (!enabled or !global.overlay) return &.{};
    return overlay_state.build(&global, x, y, scale);
}

/// The profiler the host drives (around every game frame) and the drawer reports to.
pub var global: Profiler = .{};

test "scopes, counters and the ring" {
    if (!enabled) return error.SkipZigTest;
    var p: Profiler = .{};
    for (0..ring_len + 10) |i| {
        p.beginFrame();
        const s = scope("sim");
        s.end();
        const t = scope("sim");
        t.end();
        p.setTicks(2);
        p.present(.{ .draws = i, .instances = 5, .resident_bytes = 100, .shadow_occluders_dropped = 2, .shadow_segments_dropped = 5 });
        p.endFrame();
    }
    try std.testing.expectEqual(@as(usize, ring_len), p.count());
    // Scopes feed the process-wide profiler; this local one saw none.
    try std.testing.expectEqual(@as(u8, 0), p.recent(0).?.scope_count);
    try std.testing.expectEqual(@as(u32, ring_len + 9), p.recent(0).?.draws);
    try std.testing.expectEqual(@as(f64, ring_len + 8), metricValue(p.recent(1).?, "draws").?);
    try std.testing.expectEqual(@as(f64, 2), p.aggregate("shadow_occluders_dropped", .last, 1).?);
    try std.testing.expectEqual(@as(f64, 5), p.aggregate("shadow_segments_dropped", .last, 1).?);
    try std.testing.expectEqual(@as(?f64, null), metricValue(p.recent(0).?, "nope"));
    try std.testing.expectEqual(@as(f64, ring_len + 9), p.aggregate("draws", .max, 30).?);
    try std.testing.expectEqual(@as(f64, ring_len + 9), p.aggregate("draws", .last, 1).?);
    try std.testing.expect(p.aggregate("draws", .p95, 100).? <= ring_len + 9);
    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try p.writeJson(&w, 3);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "\"frames\":[{") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "\"shadow_occluders_dropped\":2,\"shadow_segments_dropped\":5") != null);
}

test "scope times add up inside a frame" {
    if (!enabled) return error.SkipZigTest;
    global = .{};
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
    global = .{};
}

test "scopes ended on another thread are dropped and counted, and names are JSON-escaped" {
    if (!enabled) return error.SkipZigTest;
    global = .{};
    defer global = .{};
    global.beginFrame();
    const Worker = struct {
        fn run() void {
            // Forty names would overflow the 24 slots if a foreign thread could write them.
            const names = [_][]const u8{ "w0", "w1", "w2", "w3", "w4", "w5", "w6", "w7", "w8", "w9" };
            for (0..4) |_| for (names) |name| scope(name).end();
        }
    };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{});
    thread.join();
    scope("quote\"and\\slash").end();
    global.endFrame();
    const f = global.recent(0).?;
    try std.testing.expectEqual(@as(u8, 1), f.scope_count);
    try std.testing.expectEqual(@as(u32, 40), f.scopes_foreign);
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try global.writeJson(&w, 1);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "\"quote\\\"and\\\\slash\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "\"scopes_foreign\":40") != null);
}

test "foreign scopes are reported even when the frame has no scope of its own" {
    if (!enabled) return error.SkipZigTest;
    global = .{};
    defer global = .{};
    global.beginFrame();
    const Worker = struct {
        fn run() void {
            scope("w").end();
        }
    };
    const thread = try std.Thread.spawn(.{}, Worker.run, .{});
    thread.join();
    global.endFrame();
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try global.writeJson(&w, 1);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "\"scopes_foreign\":1") != null);
}
