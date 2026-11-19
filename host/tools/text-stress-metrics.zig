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
    var original_malloc: sdl.SDL_malloc_func = null;
    var original_calloc: sdl.SDL_calloc_func = null;
    var original_realloc: sdl.SDL_realloc_func = null;
    var original_free: sdl.SDL_free_func = null;

    pub fn install() !void {
        sdl.SDL_GetMemoryFunctions(&original_malloc, &original_calloc, &original_realloc, &original_free);
        if (!sdl.SDL_SetMemoryFunctions(malloc, calloc, realloc, original_free)) return error.SdlAllocator;
    }

    pub fn read() Allocation {
        return .{ .calls = calls.load(.monotonic), .bytes = bytes.load(.monotonic) };
    }

    fn count(size: usize) void {
        _ = calls.fetchAdd(1, .monotonic);
        _ = bytes.fetchAdd(size, .monotonic);
    }

    fn malloc(size: usize) callconv(.c) ?*anyopaque {
        count(size);
        return original_malloc.?(size);
    }

    fn calloc(n: usize, size: usize) callconv(.c) ?*anyopaque {
        count(n *| size);
        return original_calloc.?(n, size);
    }

    fn realloc(ptr: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
        count(size);
        return original_realloc.?(ptr, size);
    }
};

pub const Times = struct {
    total: u64,
    layout: u64,
    shaping: u64,
    emit: u64,
    drawer: u64,
};

pub const Quantiles = struct { median: f64 = 0, p95: f64 = 0, max: f64 = 0 };

pub fn summarize(samples: []const Times, scratch: []u64) [5]Quantiles {
    var result: [5]Quantiles = @splat(.{});
    if (samples.len == 0) return result;
    const values = scratch[0..samples.len];
    inline for (.{ "total", "layout", "shaping", "emit", "drawer" }, &result) |field, *q| {
        for (samples, values) |sample, *value| value.* = @field(sample, field);
        std.mem.sort(u64, values, {}, std.sort.asc(u64));
        q.* = .{
            .median = ms(values[(values.len - 1) / 2]),
            .p95 = ms(values[(values.len * 95 + 99) / 100 - 1]),
            .max = ms(values[values.len - 1]),
        };
    }
    return result;
}

pub fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000;
}

pub fn cpuTime() u64 {
    if (!builtin.abi.isAndroid()) return sdl.SDL_GetTicksNS();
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
    shape_calls: usize,
    uploads: usize,
    upload_bytes: usize,
    pages: usize,
    allocations: [4]Allocation,

    pub fn matchesScene(sample: Sample, replay: Sample) bool {
        return sample.glyphs == replay.glyphs and sample.draw_calls == replay.draw_calls and
            sample.shape_calls == replay.shape_calls and sample.uploads == replay.uploads and
            sample.upload_bytes == replay.upload_bytes and sample.pages == replay.pages;
    }
};

pub fn addAllocations(out: *[4]Allocation, values: [4]Allocation) void {
    for (out, values) |*total, value| {
        total.calls += value.calls;
        total.bytes += value.bytes;
    }
}

pub const table_header = "| Phase | CPU frame | Update + layout | Shaping | Emit | Drawer | Glyph range | Max draws/frame | Layout calls | Uploads / bytes | Peak pages | UI alloc | Text alloc | Drawer alloc | SDL alloc |";
pub const table_separator = "| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |";

pub const Totals = struct {
    min_glyphs: ?usize = null,
    max_glyphs: usize = 0,
    max_draws: usize = 0,
    shape_calls: usize = 0,
    uploads: usize = 0,
    upload_bytes: usize = 0,
    pages: usize = 0,
    allocs: [4]Allocation = @splat(.{}),

    pub fn add(t: *Totals, sample: Sample) void {
        t.min_glyphs = @min(t.min_glyphs orelse sample.glyphs, sample.glyphs);
        t.max_glyphs = @max(t.max_glyphs, sample.glyphs);
        t.max_draws = @max(t.max_draws, sample.draw_calls);
        t.shape_calls += sample.shape_calls;
        t.uploads += sample.uploads;
        t.upload_bytes += sample.upload_bytes;
        t.pages = @max(t.pages, sample.pages);
        addAllocations(&t.allocs, sample.allocations);
    }

    pub fn format(t: Totals, buf: []u8, name: []const u8, quantiles: [5]Quantiles) ![:0]const u8 {
        var writer = std.Io.Writer.fixed(buf);
        try writer.print("| {s} |", .{name});
        if (t.min_glyphs) |min_glyphs| {
            for (quantiles) |q| try writer.print(" {d:.3}/{d:.3}/{d:.3} |", .{ q.median, q.p95, q.max });
            try writer.print(" {d}-{d} | {d} | {d} | {d}/{d} | {d} |", .{
                min_glyphs, t.max_glyphs, t.max_draws, t.shape_calls, t.uploads, t.upload_bytes, t.pages,
            });
            for (t.allocs) |a| try writer.print(" {d}/{d} |", .{ a.calls, a.bytes });
        } else {
            for (0..14) |_| try writer.writeAll(" - |");
        }
        try writer.writeByte(0);
        return writer.buffered()[0 .. writer.end - 1 :0];
    }
};
