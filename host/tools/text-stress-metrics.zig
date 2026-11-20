const std = @import("std");
const builtin = @import("builtin");
const host = @import("gk_host");
const api = host.ui.text_api;
const sdl = host.sdl;

// Time the concrete text engine at its UI boundary, including rasterization on a miss.
pub const TextTimer = struct {
    engine: api.Engine,
    ns: u64 = 0,
    calls: usize = 0,

    pub fn apiEngine(timer: *TextTimer) api.Engine {
        return .{ .ptr = timer, .vtable = &.{
            .style = style,
            .layout = layout,
            .glyphs = glyphs,
            .richGlyphs = richGlyphs,
            .lines = lines,
            .linkCells = linkCells,
            .release = release,
            .atlasInfo = atlasInfo,
            .takeUploads = takeUploads,
        } };
    }

    fn get(ptr: *anyopaque) *TextTimer {
        return @ptrCast(@alignCast(ptr));
    }

    fn style(ptr: *anyopaque, name: []const u8) api.Error!api.StyleId {
        return get(ptr).engine.style(name);
    }

    fn layout(ptr: *anyopaque, req: *const api.Request) api.Error!api.Layout {
        const timer = get(ptr);
        const now = cpuTime();
        defer timer.ns += cpuTime() - now;
        timer.calls += 1;
        return timer.engine.layout(req);
    }

    fn glyphs(ptr: *anyopaque, id: api.LayoutId) []const api.Glyph {
        return get(ptr).engine.glyphs(id);
    }

    fn richGlyphs(ptr: *anyopaque, id: api.LayoutId) []const api.RichGlyph {
        return get(ptr).engine.richGlyphs(id);
    }

    fn lines(ptr: *anyopaque, id: api.LayoutId) []const api.Line {
        return get(ptr).engine.lines(id);
    }

    fn linkCells(ptr: *anyopaque, id: api.LayoutId) []const api.LinkCell {
        return get(ptr).engine.linkCells(id);
    }

    fn release(ptr: *anyopaque, id: api.LayoutId) void {
        get(ptr).engine.release(id);
    }

    fn atlasInfo(ptr: *anyopaque, id: u16) api.AtlasInfo {
        return get(ptr).engine.atlasInfo(id);
    }

    fn takeUploads(ptr: *anyopaque) []const api.Upload {
        return get(ptr).engine.takeUploads();
    }
};

pub const Allocation = struct {
    calls: usize = 0,
    bytes: usize = 0,

    pub fn read(counter: *const std.testing.FailingAllocator) Allocation {
        return .{ .calls = counter.alloc_index, .bytes = counter.allocated_bytes };
    }
};

pub const Memory = struct {
    var calls: std.atomic.Value(usize) = .init(0);
    var bytes: std.atomic.Value(usize) = .init(0);
    var live: std.atomic.Value(isize) = .init(0);
    pub const Stage = host.gpu.Profile.Stage;
    pub const StageCalls = std.EnumArray(Stage, usize);
    var stage_calls = std.EnumArray(Stage, std.atomic.Value(usize)).initFill(.init(0));
    threadlocal var stage: Stage = .outside;
    var original_malloc: sdl.SDL_malloc_func = null;
    var original_calloc: sdl.SDL_calloc_func = null;
    var original_realloc: sdl.SDL_realloc_func = null;
    var original_free: sdl.SDL_free_func = null;

    pub fn install() !void {
        // sdl_allocator_check.c checks the actual SDL build configuration. SDL's original
        // functions wrap libc here, so libc's usable-size queries accept their pointers.
        comptime if (!builtin.link_libc) @compileError("SDL allocation metrics require libc");
        sdl.SDL_GetOriginalMemoryFunctions(&original_malloc, &original_calloc, &original_realloc, &original_free);
        if (!sdl.SDL_SetMemoryFunctions(malloc, calloc, realloc, free)) return error.SdlAllocator;
    }

    pub fn read() Allocation {
        return .{ .calls = calls.load(.monotonic), .bytes = bytes.load(.monotonic) };
    }

    pub fn liveBytes() isize {
        return live.load(.monotonic);
    }

    pub fn setStage(next: Stage) void {
        stage = next;
    }

    pub fn stageCalls() StageCalls {
        var result: StageCalls = undefined;
        for (&result.values, &stage_calls.values) |*out, *counter| out.* = counter.load(.monotonic);
        return result;
    }

    pub fn formatStages(writer: *std.Io.Writer, baseline: StageCalls) !void {
        const now = stageCalls();
        inline for (std.enums.values(Stage)) |scope| {
            try writer.print(" {s}={d}", .{ @tagName(scope), now.get(scope) - baseline.get(scope) });
        }
    }

    fn usableSize(ptr: ?*anyopaque) isize {
        const allocation = ptr orelse return 0;
        const size = switch (builtin.os.tag) {
            .linux, .freebsd, .serenity => std.c.malloc_usable_size(allocation),
            .macos => std.c.malloc_size(allocation),
            .windows => std.c._msize(allocation),
            else => 0,
        };
        return @intCast(size);
    }

    fn count(size: usize) void {
        _ = calls.fetchAdd(1, .monotonic);
        _ = bytes.fetchAdd(size, .monotonic);
        if (builtin.abi.isAndroid()) _ = stage_calls.getPtr(stage).fetchAdd(1, .monotonic);
    }

    fn malloc(size: usize) callconv(.c) ?*anyopaque {
        count(size);
        const ptr = original_malloc.?(size);
        _ = live.fetchAdd(usableSize(ptr), .monotonic);
        return ptr;
    }

    fn calloc(n: usize, size: usize) callconv(.c) ?*anyopaque {
        count(n *| size);
        const ptr = original_calloc.?(n, size);
        _ = live.fetchAdd(usableSize(ptr), .monotonic);
        return ptr;
    }

    fn realloc(ptr: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
        count(size);
        // SDL normalizes zero to one. A failed realloc retains the original allocation.
        const old = usableSize(ptr);
        const next = original_realloc.?(ptr, size);
        if (next != null) _ = live.fetchAdd(usableSize(next) - old, .monotonic);
        return next;
    }

    fn free(ptr: ?*anyopaque) callconv(.c) void {
        _ = live.fetchSub(usableSize(ptr), .monotonic);
        original_free.?(ptr);
    }
};

pub const Times = struct {
    total: u64,
    fence: u64,
    layout: u64,
    shaping: u64,
    emit: u64,
    drawer: u64,
    snapshot: u64,
    gpu: host.gpu.Profile.Times,
};

pub const Quantiles = struct { median: f64 = 0, p95: f64 = 0, max: f64 = 0 };

pub fn summarize(samples: []const Times, scratch: []u64) [6]Quantiles {
    var result: [6]Quantiles = @splat(.{});
    if (samples.len == 0) return result;
    const values = scratch[0..samples.len];
    inline for (.{ "total", "fence", "layout", "shaping", "emit", "drawer" }, &result) |field, *q| {
        for (samples, values) |sample, *value| value.* = @field(sample, field);
        q.* = sortedQuantiles(values);
    }
    return result;
}

fn sortedQuantiles(values: []u64) Quantiles {
    if (values.len == 0) return .{};
    std.mem.sort(u64, values, {}, std.sort.asc(u64));
    return .{
        .median = ms(values[(values.len - 1) / 2]),
        .p95 = ms(values[(values.len * 95 + 99) / 100 - 1]),
        .max = ms(values[values.len - 1]),
    };
}

pub fn formatProfile(buf: []u8, name: []const u8, samples: []const Times, scratch: []u64) ![:0]const u8 {
    const values = scratch[0..samples.len];
    for (samples, values) |sample, *value| value.* = sample.snapshot;
    const snapshot = sortedQuantiles(values).median;
    var writer = std.Io.Writer.fixed(buf);
    try writer.print("{s} drawer median ms | snapshot {d:.3}", .{ name, snapshot });
    inline for (.{ "setup", "prepare", "staging", "acquire", "encode", "submit" }) |field| {
        for (samples, values) |sample, *value| value.* = @field(sample.gpu, field);
        try writer.print(" | {s} {d:.3}", .{ field, sortedQuantiles(values).median });
    }
    try writer.writeByte(0);
    return writer.buffered()[0 .. writer.end - 1 :0];
}

pub fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000;
}

pub fn cpuTime() u64 {
    if (builtin.os.tag != .linux) return sdl.SDL_GetTicksNS();
    // The window's vsync and staging fences can block inside the drawer.
    var time: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &time) != 0) @panic("Cannot read thread CPU time");
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

pub const Sample = struct {
    times: Times,
    presented_at: u64,
    glyphs: usize,
    draw_calls: usize,
    vertex_bytes: usize,
    paint_bytes: usize,
    rebuilds: usize,
    patches: usize,
    margin_rebuilds: usize,
    shape_calls: usize,
    uploads: usize,
    upload_bytes: usize,
    pages: usize,
    allocations: [4]Allocation,
    sdl_live: isize,
    wrap_width: f32,
    line_count: usize,

    pub fn matchesScene(sample: Sample, replay: Sample) bool {
        return sample.glyphs == replay.glyphs and sample.draw_calls == replay.draw_calls and
            sample.shape_calls == replay.shape_calls and sample.uploads == replay.uploads and
            sample.upload_bytes == replay.upload_bytes and sample.pages == replay.pages and
            sample.wrap_width == replay.wrap_width and sample.line_count == replay.line_count;
    }
};

pub fn addAllocations(out: *[4]Allocation, values: [4]Allocation) void {
    for (out, values) |*total, value| {
        total.calls += value.calls;
        total.bytes += value.bytes;
    }
}

pub fn tableHeader(comptime fence_label: []const u8) [:0]const u8 {
    return "| Phase | CPU frame | " ++ fence_label ++ " | Update + layout | Shaping | Emit | Drawer | Glyph range | Max draws/frame | Layout calls | Uploads / bytes | Peak pages | UI alloc | Text alloc | Drawer alloc | SDL alloc | SDL live B |";
}
pub const table_separator = "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |";

pub const Totals = struct {
    min_glyphs: ?usize = null,
    max_glyphs: usize = 0,
    max_draws: usize = 0,
    frames: usize = 0,
    vertex_bytes: usize = 0,
    peak_vertex_bytes: usize = 0,
    paint_bytes: usize = 0,
    peak_paint_bytes: usize = 0,
    rebuilds: usize = 0,
    patches: usize = 0,
    margin_rebuilds: usize = 0,
    shape_calls: usize = 0,
    uploads: usize = 0,
    upload_bytes: usize = 0,
    pages: usize = 0,
    allocs: [4]Allocation = @splat(.{}),
    sdl_live: isize = 0,

    pub fn add(t: *Totals, sample: Sample) void {
        t.min_glyphs = @min(t.min_glyphs orelse sample.glyphs, sample.glyphs);
        t.max_glyphs = @max(t.max_glyphs, sample.glyphs);
        t.max_draws = @max(t.max_draws, sample.draw_calls);
        t.frames += 1;
        t.vertex_bytes += sample.vertex_bytes;
        t.peak_vertex_bytes = @max(t.peak_vertex_bytes, sample.vertex_bytes);
        t.paint_bytes += sample.paint_bytes;
        t.peak_paint_bytes = @max(t.peak_paint_bytes, sample.paint_bytes);
        t.rebuilds += sample.rebuilds;
        t.patches += sample.patches;
        t.margin_rebuilds += sample.margin_rebuilds;
        t.shape_calls += sample.shape_calls;
        t.uploads += sample.uploads;
        t.upload_bytes += sample.upload_bytes;
        t.pages = @max(t.pages, sample.pages);
        addAllocations(&t.allocs, sample.allocations);
        t.sdl_live = sample.sdl_live;
    }

    pub fn formatPaint(t: Totals, buf: []u8, name: []const u8) ![:0]const u8 {
        const frames = @max(1, t.frames);
        const row = try std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s} | bytes/frame mean/peak: vertices {d}/{d}, paint {d}/{d}, atlas {d} mean | rebuilds {d}, patches {d}, margin exits {d}", .{
            name,                    t.vertex_bytes / frames, t.peak_vertex_bytes, t.paint_bytes / frames, t.peak_paint_bytes,
            t.upload_bytes / frames, t.rebuilds,              t.patches,           t.margin_rebuilds,
        });
        buf[row.len] = 0;
        return buf[0..row.len :0];
    }

    pub fn format(t: Totals, buf: []u8, name: []const u8, quantiles: [6]Quantiles) ![:0]const u8 {
        var writer = std.Io.Writer.fixed(buf);
        try writer.print("| {s} |", .{name});
        if (t.min_glyphs) |min_glyphs| {
            for (quantiles, 0..) |q, i| {
                if (i == 1 and q.max == 0) {
                    try writer.writeAll(" - |");
                } else {
                    try writer.print(" {d:.3}/{d:.3}/{d:.3} |", .{ q.median, q.p95, q.max });
                }
            }
            try writer.print(" {d}-{d} | {d} | {d} | {d}/{d} | {d} |", .{
                min_glyphs, t.max_glyphs, t.max_draws, t.shape_calls, t.uploads, t.upload_bytes, t.pages,
            });
            for (t.allocs) |a| try writer.print(" {d}/{d} |", .{ a.calls, a.bytes });
            try writer.print(" {d} |", .{t.sdl_live});
        } else {
            for (0..16) |_| try writer.writeAll(" - |");
        }
        try writer.writeByte(0);
        return writer.buffered()[0 .. writer.end - 1 :0];
    }
};
