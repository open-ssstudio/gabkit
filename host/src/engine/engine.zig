//! `host.engine`: the App and plugin contract. See docs/engine.md.
const std = @import("std");
const builtin = @import("builtin");
const hostroot = @import("../../root.zig");
const app_mod = @import("app.zig");
const world_mod = @import("gk_world");
const defaults_mod = @import("defaults.zig");
const loop_mod = @import("loop.zig");
const gallery_mod = @import("gallery.zig");

pub const App = app_mod.App;
/// The one core context, `gabkit.world.Ctx` (`seed`, `ticks`, `hz`, `dt`, `time`, `alpha`, `ctx.rng(.name)`,
/// `ctx.get(Plugin)`): the type a plain `gabkit.world.App.headless` run gives the same `tick` function.
pub const Ctx = app_mod.Ctx;
/// The engine App behind a Ctx, for plugins.
pub const appOf = app_mod.appOf;
/// The host context (window, device, input, agent) behind a Ctx; null when the run has no window. Not reachable in a
/// plain gk_world headless run.
pub const host = app_mod.hostOf;
/// The arguments left after the host took its `--gk-*` flags.
pub const args = app_mod.args;
/// Ends the run at the next frame boundary.
pub const quit = app_mod.quit;
/// Registers a named World condition for scripts and gk-ctl: `try engine.worldQuery(ctx, world, "boss_alive", bossAlive)` in
/// `start`, with `fn bossAlive(world: *const World) bool`; then `.{ .wait_until = .{ .query = "boss_alive" } }` and
/// `.{ .expect = .{ .query = "boss_alive" } }`. Does nothing without a host (headless).
pub const worldQuery = @import("world_agent.zig").worldQuery;
/// gk_world: `Table`, `List`, the registry, snapshot and the headless App the Loop runs on.
pub const world = @import("gk_world");
/// gk_save: the save envelope, slots (`Store`) and the World module (`WorldModule`, `Doc.putApp`, `Doc.applyApp`);
/// docs/world.md "Saves".
pub const save = @import("gk_save");
/// gk_io: the file runtime a save `Store` works over.
pub const io = @import("gk_io");
/// Live restart with state under `zig build dev` (docs/dev-loop.md "Live restart with state"); desktop dev builds.
pub const live = @import("live.zig");
pub const Hook = app_mod.Hook;
pub const Failure = app_mod.Failure;
pub const StateOf = app_mod.StateOf;
pub const max_plugins = app_mod.max_plugins;
pub const Frame = @import("frame.zig").Frame;
/// Frame list capacities: `pub const frame_capacity: engine.FrameCapacity = .{ .world = 8192 };` in the game module.
pub const FrameCapacity = @import("frame.zig").Capacity;
const Loop = loop_mod.Loop;
pub const default_seed = loop_mod.default_seed;

/// `hostroot.app.Config` field for field.
pub const Config = hostroot.app.Config;
pub const Event = hostroot.app.Event;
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
pub const analytics = defaults_mod.analytics;
/// Writes the game's `Save` when the app goes to the background, is terminated or quits (docs/engine.md "Saves").
pub const saves = defaults_mod.saves;
/// Device settings in their own file next to the saves: `engine.settings.load(save.Settings(Module), ctx)` and `save` (docs/formats/save.md
/// "Device settings").
pub const settings = @import("settings.zig");
/// Opt-in, dev builds: one looping scene at a time with a clock you can pause, scrub and step, keys, `gk-ctl gallery` commands and a
/// still per scene for the shot gate. Add it with `try app.add(engine.gallery)`, then give it scenes with
/// `try ctx.get(engine.gallery).?.add(.{ ... })` in `start`. In a build without dev tools it is `add` and nothing else (docs/dev-loop.md
/// "Effect gallery").
pub const gallery = gallery_mod.gallery;
/// What a gallery scene is: a name, a loop length, a still time, and `init`, `tick` and `draw` functions that the game owns.
pub const GalleryScene = gallery_mod.Scene;
/// Opt-in: caps to 30 fps at `.severe` thermal status or worse (docs/host.md "Device power and thermal").
pub const thermal = defaults_mod.thermal;

/// The program entry for a game: `pub fn main(init: std.process.Init) !void { return engine.main(Game, init); }`.
/// Quits with the host's exit code, so a failed script still reaches the shell as code 2.
///
/// A hardened build (docs/host.md "Hardened builds") takes `std.process.Init.Minimal` and returns nothing:
/// `pub fn main(init: std.process.Init.Minimal) void { engine.main(Game, init) catch std.process.exit(1); }`. With `Init`, std's own
/// start code names the error that stopped it, and that links the name of every error in the program.
pub fn main(comptime Game: type, init: anytype) !void {
    comptime if (hostroot.log.harden and @TypeOf(init) == std.process.Init) @compileError("a hardened build's `main` takes `std.process.Init.Minimal` (docs/host.md \"Hardened builds\")");
    const minimal: std.process.Init.Minimal = if (@TypeOf(init) == std.process.Init) init.minimal else init;
    // The argument list lives as long as the process.
    const arena = if (@TypeOf(init) == std.process.Init) init.arena.allocator() else std.heap.page_allocator;
    const argv_in = try minimal.args.toSlice(arena);
    const argv = try arena.allocSentinel([*c]u8, argv_in.len, null);
    for (argv_in, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    const result = hostroot.app.Callbacks(Loop(Game)).run(@intCast(argv.len), argv.ptr);
    if (result != 0) std.process.exit(@intCast(result));
}

/// Exports the SDL callbacks for a mobile build (the analogue of `hostroot.app.Callbacks(Game).exportMobile`):
/// `comptime { engine.exportMobile(Game); }` in the game's root file; it exports nothing on desktop, so it needs no guard.
pub fn exportMobile(comptime Game: type) void {
    if (!(builtin.abi.isAndroid() or builtin.os.tag == .ios)) return;
    hostroot.app.Callbacks(Loop(Game)).exportMobile();
}

pub const HeadlessOptions = struct {
    seed: u64 = default_seed,
    /// Tick rate; the game's `Config.hz` when null.
    hz: ?u16 = null,
};

/// A game stepped without a window, the SDL host or any plugin that needs them (the default plugins stand down).
/// This is the only way tests and simulations touch a running game; the loop behind it is not public. The World, seed,
/// tick count, snapshot, restore and hash are `gabkit.world.App.headless`'s: the Loop holds one.
pub fn Headless(comptime Game: type) type {
    return struct {
        const Self = @This();
        gpa: std.mem.Allocator,
        loop: *Loop(Game),

        /// Runs `n` fixed ticks; stops early when the game quit (`ctx.quit()`).
        pub fn tick(h: *Self, n: usize) !void {
            try h.loop.tickN(n);
        }

        /// A hash of the whole World (`gabkit.world.hash`): the same seed and ticks give the same value.
        pub fn hash(h: *const Self) u64 {
            return h.loop.hash();
        }

        pub fn world(h: *const Self) *const Game.World {
            return h.loop.core.world;
        }

        /// The World, tick count and seed as an image (`gk.app` state) that `restore` here, or a plain
        /// `gabkit.world.App.headless` of the same World, takes.
        pub fn writeSnapshotAlloc(h: *const Self, gpa: std.mem.Allocator) ![]u8 {
            return h.loop.writeSnapshotAlloc(gpa);
        }

        /// Replaces the World, tick count and seed from an image, all or nothing; plugin state is not in it.
        pub fn restore(h: *Self, image: []const u8, report: *world_mod.RestoreReport) world_mod.snapshot.RestoreError!void {
            return h.loop.restore(image, report);
        }

        /// `restore` under `options`: `max_container_bytes` (past it, `RestoreBudgetExceeded`) and `max_type_bytes`.
        pub fn restoreWith(h: *Self, image: []const u8, report: *world_mod.RestoreReport, options: world_mod.snapshot.RestoreOptions) world_mod.snapshot.RestoreError!void {
            return h.loop.restoreWith(image, report, options);
        }

        /// Ticks completed.
        pub fn ticks(h: *const Self) u64 {
            return h.loop.core.tick_count;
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
    try loop.setup(gpa, null, &.{}, .{ .seed = options.seed, .hz = hz });
    return .{ .gpa = gpa, .loop = loop };
}

test {
    _ = app_mod;
    _ = @import("headless_test.zig");
    _ = @import("history_test.zig");
    _ = @import("settings.zig");
    _ = @import("clock_test.zig");
    _ = @import("history.zig");
    _ = @import("gallery_test.zig");
    _ = @import("ui.zig");
    _ = live;
}
