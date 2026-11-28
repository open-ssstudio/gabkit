const std = @import("std");
const host = @import("gk_host");
const sdl = host.sdl;

const Memory = struct {
    var calls: std.atomic.Value(usize) = .init(0);
    var bytes: std.atomic.Value(usize) = .init(0);
    var original_malloc: sdl.SDL_malloc_func = null;
    var original_calloc: sdl.SDL_calloc_func = null;
    var original_realloc: sdl.SDL_realloc_func = null;
    var original_free: sdl.SDL_free_func = null;

    const Counts = struct {
        calls: usize,
        bytes: usize,

        fn diff(after: Counts, before: Counts) Counts {
            return .{ .calls = after.calls - before.calls, .bytes = after.bytes - before.bytes };
        }
    };

    fn sample() Counts {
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

const Game = struct {
    const warmup = 8;
    const measured = 64;
    pub const config: host.app.Config = .{
        .title = "GabKit counted shell",
        .pre_init = preInit,
        .init_flags = sdl.SDL_INIT_AUDIO,
    };
    var pre_init_ran = false;
    var game_initialized = false;
    var finished = false;
    frames: usize = 0,
    baseline: Memory.Counts = undefined,

    fn preInit(ctx: *const host.app.PreInitContext) !void {
        if (sdl.SDL_WasInit(0) != 0 or ctx.argv.len != 1) return error.HookRanTooLate;
        sdl.SDL_GetMemoryFunctions(&Memory.original_malloc, &Memory.original_calloc, &Memory.original_realloc, &Memory.original_free);
        // Keep SDL's original free so blocks allocated before this hook remain valid.
        if (!sdl.SDL_SetMemoryFunctions(Memory.malloc, Memory.calloc, Memory.realloc, Memory.original_free)) return error.SetMemoryFunctions;
        if (!sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE) or
            !sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_AUDIO_DRIVER, "dummy", sdl.SDL_HINT_OVERRIDE)) return error.SetTestHints;
        pre_init_ran = true;
    }

    pub fn init(game: *Game, _: *host.app.Context, _: [][*c]u8) !void {
        const flags = sdl.SDL_INIT_VIDEO | sdl.SDL_INIT_AUDIO;
        if (!pre_init_ran or sdl.SDL_WasInit(flags) != flags) return error.MissingInitFlags;
        game_initialized = true;
        game.* = .{};
        const startup = Memory.sample();
        if (startup.calls == 0 or startup.bytes == 0) return error.MissingSdlAllocations;
        std.debug.print("SDL callback shell startup: {d} allocation calls, {d} requested bytes\n", .{ startup.calls, startup.bytes });
    }

    pub fn event(_: *Game, _: *host.app.Context, _: host.app.Event) !void {}
    pub fn tick(_: *Game, _: *host.app.Context, _: f32) !void {}

    pub fn frame(game: *Game, ctx: *host.app.Context, _: f32) !void {
        game.frames += 1;
        if (game.frames == warmup) game.baseline = Memory.sample();
        if (host.profiler.enabled) switch (game.frames) {
            warmup + 1 => {
                const zone = host.profiler.scope("test.game-allocation");
                defer zone.end();
                const memory = try ctx.gpa.alloc(u8, 73);
                ctx.gpa.free(memory);
            },
            warmup + 2 => {
                const previous = host.profiler.global.recent(0).?;
                if (previous.allocs != 1 or previous.alloc_bytes != 73 or previous.frees != 1 or
                    previous.free_bytes != 73 or !previous.alloc_violation) return error.GameAllocationMissing;
            },
            warmup + 3 => {
                const previous = host.profiler.global.recent(0).?;
                if (previous.allocs != 0 or previous.alloc_bytes != 0 or previous.alloc_violation)
                    return error.QuietGameFrameAllocated;
            },
            else => {},
        };
        if (game.frames != warmup + measured) return;
        const delta = Memory.sample().diff(game.baseline);
        std.debug.print("SDL callback shell over {d} warm frames: {d} allocation calls, {d} requested bytes\n", .{ measured, delta.calls, delta.bytes });
        if (delta.calls != 0 or delta.bytes != 0) return error.WarmSdlAllocation;
        finished = true;
        ctx.stop = true;
    }

    pub fn quit(_: *Game, _: *host.app.Context) void {}
};

/// Extra arguments go to the shell, so a second run can drive the same measurement with `--gk-script`.
pub fn main(init: std.process.Init) !void {
    sdl.SDL_SetMainReady();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var argv: [8][*c]u8 = undefined;
    if (args.len > argv.len) return error.TooManyArguments;
    for (args, 0..) |arg, i| argv[i] = @constCast(arg.ptr);
    const result = host.app.Callbacks(Game).run(@intCast(args.len), &argv);
    if (Game.pre_init_ran and !Game.game_initialized and result != 0) {
        // The failed run wrote last.txt; a second init rotates it to previous.txt, where pending() reads.
        const config = Game.config;
        try host.crash.init(config.org, config.app_name orelse config.title, config.app_version);
        defer host.crash.deinit();
        var buf: [host.crash.max_report_bytes]u8 = undefined;
        if (host.crash.pending(&buf)) |report| {
            for ([_][]const u8{ "GpuUnavailable", "SwapchainInit" }) |reason| {
                var message: [80]u8 = undefined;
                const expected = try std.fmt.bufPrint(&message, "\nkind: callback\nmessage: {s}\n", .{reason});
                if (std.mem.indexOf(u8, report, expected) != null) {
                    host.crash.clear();
                    std.debug.print("SDL callback shell warm measurement skipped ({s})\n", .{reason});
                    return;
                }
            }
        }
    }
    if (!Game.pre_init_ran or !Game.game_initialized or !Game.finished or result != 0) return error.ShellTestFailed;
}
