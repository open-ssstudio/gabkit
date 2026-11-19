const std = @import("std");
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
        const now = sdl.SDL_GetTicksNS();
        defer timer.ns += sdl.SDL_GetTicksNS() - now;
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
