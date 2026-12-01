//! Parallel glyph rasterization for cold text.
//!
//! FreeType's bitmap-to-SDF step costs about 0.7 ms per 48 px glyph, so a screen of new glyphs
//! is the whole of a cold layout (docs/ui-stack.md section 5). This module spreads a batch of
//! missing glyphs over short-lived worker threads. Each worker has its own FreeType library and
//! faces over the engine's read-only font bytes, so the output is bit-identical to rasterizing on
//! the engine's faces. Workers never touch the atlas, HarfBuzz or any engine state: the engine
//! thread copies the finished bitmaps into the atlas.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("text_native");
const api = @import("gk_ui_text_api");
const font = @import("fonts.zig");
const glyph_atlas = @import("atlas.zig");

/// Fewest missing glyphs worth a thread start. Below it the engine rasterizes inline.
pub const min_batch = 6;
/// Hard cap on worker threads: `Options.raster_threads` above it is clamped.
pub const max_workers = 7;

pub const Task = struct {
    key: glyph_atlas.Key,
    face: font.FaceKey,
    /// Read-only font bytes, owned by the engine's font blob for the life of the batch.
    bytes: []const u8,
    max_edge: u16,
};

pub const Ready = glyph_atlas.Ready;

/// Worker threads to use beside the engine thread: `requested` or, when null, up to three.
pub fn resolveWorkers(requested: ?u8) u8 {
    if (builtin.single_threaded) return 0;
    if (requested) |n| return @min(n, max_workers);
    const cpus = std.Thread.getCpuCount() catch 1;
    return @intCast(@min(cpus -| 1, 3));
}

/// A worker's private FreeType state. Faces live for one batch because a system font blob can be
/// replaced by a different font at the same index between batches.
pub const Context = struct {
    lib: c.FT_Library = null,
    faces: std.ArrayList(Face) = .empty,
    /// Bitmap copies handed to the engine; released after the engine consumed the batch.
    arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator),

    const Face = struct {
        key: font.FaceKey,
        bytes: [*]const u8,
        ft: c.FT_Face,
        embolden: f32,
        raster_size: u32 = 0,
    };

    fn deinit(ctx: *Context) void {
        ctx.endBatch();
        ctx.faces.deinit(std.heap.c_allocator);
        if (ctx.lib != null) _ = c.FT_Done_Library(ctx.lib);
        ctx.arena.deinit();
    }

    fn endBatch(ctx: *Context) void {
        for (ctx.faces.items) |face| _ = c.FT_Done_Face(face.ft);
        ctx.faces.clearRetainingCapacity();
    }

    fn open(ctx: *Context, task: Task) ?*Face {
        for (ctx.faces.items) |*cached| {
            if (cached.bytes == task.bytes.ptr and std.meta.eql(cached.key, task.face)) return cached;
        }
        if (ctx.lib == null) ctx.lib = font.newLibrary(&font.worker_memory) catch return null;
        ctx.faces.ensureUnusedCapacity(std.heap.c_allocator, 1) catch return null;
        const opened = font.openFtFace(ctx.lib, std.heap.c_allocator, task.face, task.bytes, null) catch return null;
        ctx.faces.appendAssumeCapacity(.{ .key = task.face, .bytes = task.bytes.ptr, .ft = opened.ft, .embolden = opened.embolden });
        return &ctx.faces.items[ctx.faces.items.len - 1];
    }

    /// Anything that is not a clean result stays `.pending`, and the engine rasterizes that glyph itself.
    /// With `engine_fonts` (the engine thread only) the glyph is rasterized on the engine's own open face, so this
    /// context neither creates a library nor reopens faces.
    fn raster(ctx: *Context, task: Task, engine_fonts: ?*font.Fonts) Ready {
        const mode: api.GlyphMode = @fromBackingInt(@intCast(task.key.mode));
        const result = if (engine_fonts) |fonts|
            fonts.faces.items[task.key.face].raster(task.key.glyph, task.key.size, mode, task.key.embolden, task.max_edge)
        else blk: {
            const opened = ctx.open(task) orelse return .{};
            break :blk font.rasterGlyph(opened.ft, &opened.raster_size, opened.embolden, task.key.glyph, task.key.size, mode, task.key.embolden, task.max_edge);
        };
        const slot = result catch |err| return .{ .state = .failed, .err = err };
        const bitmap = slot.bitmap;
        const empty: Ready = .{ .state = .empty };
        if (bitmap.width == 0 or bitmap.rows == 0 or bitmap.buffer == null) return empty;
        const stride: usize = @abs(bitmap.pitch);
        const pixels = ctx.arena.allocator().alloc(u8, @as(usize, bitmap.width) * bitmap.rows) catch return .{};
        for (0..bitmap.rows) |row| {
            const src = if (bitmap.pitch >= 0) row else bitmap.rows - row - 1;
            @memcpy(pixels[row * bitmap.width ..][0..bitmap.width], bitmap.buffer[src * stride ..][0..bitmap.width]);
        }
        return .{
            .state = .bitmap,
            .width = bitmap.width,
            .rows = bitmap.rows,
            .left = slot.bitmap_left,
            .top = slot.bitmap_top,
            .gray_ok = bitmap.pixel_mode == c.FT_PIXEL_MODE_GRAY and bitmap.num_grays == if (mode == .sdf) @as(c_ushort, 255) else 256,
            .pixels = pixels,
        };
    }
};

/// One batch in flight. Workers claim tasks from `next` and fill `results[i]`; they publish by
/// bumping `finished` with release order and exiting.
pub const Job = struct {
    tasks: []const Task = &.{},
    results: []Ready = &.{},
    next: std.atomic.Value(usize) = .init(0),
    finished: std.atomic.Value(u8) = .init(0),
    threads: [max_workers]std.Thread = undefined,
    spawned: u8 = 0,

    pub fn run(job: *Job, ctx: *Context, engine_fonts: ?*font.Fonts) void {
        while (true) {
            const i = job.next.fetchAdd(1, .monotonic);
            if (i >= job.tasks.len) return;
            job.results[i] = ctx.raster(job.tasks[i], engine_fonts);
        }
    }

    fn worker(job: *Job, ctx: *Context) void {
        job.run(ctx, null);
        _ = job.finished.fetchAdd(1, .release);
    }

    /// True once every spawned worker has finished its last task.
    pub fn done(job: *const Job) bool {
        return job.finished.load(.acquire) == job.spawned;
    }

    pub fn join(job: *Job) void {
        for (job.threads[0..job.spawned]) |thread| thread.join();
        job.spawned = 0;
        job.finished.store(0, .monotonic);
    }
};

pub const Pool = struct {
    workers: u8,
    /// Heap state, allocated once on first use: the workers and jobs point at it, so the engine can move while a
    /// batch runs. Index 0 serves the engine thread, the rest serve worker threads.
    ctxs: ?*[max_workers + 1]Context = null,

    pub fn init(requested: ?u8) Pool {
        return .{ .workers = resolveWorkers(requested) };
    }

    pub fn deinit(pool: *Pool) void {
        const ctxs = pool.ctxs orelse return;
        for (ctxs) |*ctx| ctx.deinit();
        std.heap.c_allocator.destroy(ctxs);
        pool.ctxs = null;
    }

    fn contexts(pool: *Pool) ?*[max_workers + 1]Context {
        if (pool.ctxs) |ctxs| return ctxs;
        const ctxs = std.heap.c_allocator.create([max_workers + 1]Context) catch return null;
        ctxs.* = @splat(.{});
        pool.ctxs = ctxs;
        return ctxs;
    }

    /// Start workers on `job` and return without waiting. Returns false when no thread could start; the caller
    /// then rasterizes on the engine thread.
    pub fn start(pool: *Pool, job: *Job, tasks: []const Task, results: []Ready) bool {
        job.* = .{ .tasks = tasks, .results = results };
        if (comptime builtin.single_threaded) return false;
        const ctxs = pool.contexts() orelse return false;
        const want = @min(pool.workers, tasks.len);
        for (0..want) |i| {
            job.threads[job.spawned] = std.Thread.spawn(.{ .stack_size = 1 << 20 }, Job.worker, .{ job, &ctxs[i + 1] }) catch break;
            job.spawned += 1;
        }
        return job.spawned != 0;
    }

    /// Rasterize `tasks` into `results`, with the engine thread working beside the workers. Results the pool
    /// could not produce stay `.pending`.
    pub fn run(pool: *Pool, tasks: []const Task, results: []Ready, fonts: *font.Fonts) void {
        var job: Job = .{};
        _ = pool.start(&job, tasks, results);
        pool.assist(&job, fonts);
        job.join();
    }

    /// Work on `job`'s tasks on the engine thread until none are left to claim, on the engine's own faces.
    pub fn assist(pool: *Pool, job: *Job, fonts: *font.Fonts) void {
        const ctxs = pool.contexts() orelse return;
        job.run(&ctxs[0], fonts);
    }

    /// Free the bitmap copies and faces of a consumed batch.
    pub fn endBatch(pool: *Pool) void {
        const ctxs = pool.ctxs orelse return;
        for (ctxs) |*ctx| {
            ctx.endBatch();
            _ = ctx.arena.reset(.{ .retain_with_limit = 64 * 1024 });
        }
    }
};
