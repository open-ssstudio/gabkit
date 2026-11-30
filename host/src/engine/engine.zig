//! `host.engine`: the App and plugin contract. See docs/engine.md.
const std = @import("std");
const builtin = @import("builtin");
const host = @import("../../root.zig");
const app_mod = @import("app.zig");
const defaults_mod = @import("defaults.zig");
const loop_mod = @import("loop.zig");

pub const App = app_mod.App;
pub const Ctx = app_mod.Ctx;
pub const Hook = app_mod.Hook;
pub const Failure = app_mod.Failure;
pub const StateOf = app_mod.StateOf;
pub const max_plugins = app_mod.max_plugins;
pub const Frame = @import("frame.zig").Frame;
/// Frame list capacities: `pub const frame_capacity: engine.FrameCapacity = .{ .world = 8192 };` in the game module.
pub const FrameCapacity = @import("frame.zig").Capacity;
const Loop = loop_mod.Loop;
pub const default_seed = loop_mod.default_seed;

/// `host.app.Config` field for field.
pub const Config = host.app.Config;
pub const Event = host.app.Event;
pub const Rng = @import("gk_rng").Rng;
/// Fixed, encoding-exact hashing (`hashValue` over any plain value), for World hashes in tests and goldens.
pub const hash = @import("gk_hash");

pub const defaults = defaults_mod.defaults;
pub const render = defaults_mod.render;
pub const ui = defaults_mod.ui;
pub const audio = defaults_mod.audio;
pub const assets = defaults_mod.assets;
pub const devtools = defaults_mod.devtools;
pub const agent = defaults_mod.agent;
pub const profiler = defaults_mod.profiler;

/// The program entry for a game: `pub fn main(init: std.process.Init) !void { return engine.main(Game, init); }`.
/// Quits with the host's exit code, so a failed script still reaches the shell as code 2.
pub fn main(comptime Game: type, init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const argv = try arena.allocSentinel([*c]u8, args.len, null);
    for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    const result = host.app.Callbacks(Loop(Game)).run(@intCast(argv.len), argv.ptr);
    if (result != 0) std.process.exit(@intCast(result));
}

/// Exports the SDL callbacks for a mobile build (the analogue of `host.app.Callbacks(Game).exportMobile`):
/// `comptime { engine.exportMobile(Game); }` in the game's root file; it exports nothing on desktop, so it needs no guard.
pub fn exportMobile(comptime Game: type) void {
    if (!(builtin.abi.isAndroid() or builtin.os.tag == .ios)) return;
    host.app.Callbacks(Loop(Game)).exportMobile();
}

pub const HeadlessOptions = struct {
    seed: u64 = default_seed,
    /// Tick rate; the game's `Config.hz` when null.
    hz: ?u16 = null,
};

/// A game stepped without a window, the SDL host or any plugin that needs them (the default plugins stand down).
/// This is the only way tests and simulations touch a running game; the loop behind it is not public, and the
/// `gk_world` machinery will sit behind the same handle.
pub fn Headless(comptime Game: type) type {
    return struct {
        const Self = @This();
        gpa: std.mem.Allocator,
        loop: *Loop(Game),

        /// Runs `n` fixed ticks; stops early when the game quit (`ctx.quit()`).
        pub fn tick(h: *Self, n: usize) !void {
            try h.loop.tickN(n);
        }

        /// A hash of the whole World (`hash.hashValue`): the same seed and ticks give the same value.
        pub fn hash(h: *const Self) u64 {
            return h.loop.hash();
        }

        pub fn world(h: *const Self) *const Game.World {
            return &h.loop.world;
        }

        /// Ticks completed.
        pub fn ticks(h: *const Self) u64 {
            return h.loop.app.ctx.ticks;
        }

        /// Runs the game's `quit` and the plugins' `deinit`, then frees everything.
        pub fn deinit(h: *Self) void {
            h.loop.teardown();
            h.gpa.destroy(h.loop);
        }
    };
}

/// Starts `Game` headless: its `start` has run and the World is on tick 0. Pair it with `deinit`.
pub fn headless(comptime Game: type, gpa: std.mem.Allocator, options: HeadlessOptions) !Headless(Game) {
    const loop = try gpa.create(Loop(Game));
    errdefer gpa.destroy(loop);
    const hz = options.hz orelse Game.config.hz;
    try loop.setup(gpa, null, &.{}, .{ .seed = options.seed, .dt = 1 / @as(f32, @floatFromInt(hz)) });
    return .{ .gpa = gpa, .loop = loop };
}

test {
    _ = app_mod;
    _ = @import("headless_test.zig");
}
