//! `Loop(Game)`: the engine side of one game. It owns the App and the World, runs the plugin hooks and the game's
//! functions in order, and plugs into the host's SDL callbacks (`host.app.Callbacks`), which keep the fixed-step
//! clock, input routing, agent control, dev tools and profiler frames. `engine.main(Game)` is `Callbacks(Loop(Game))`.
//!
//! The game module declares (everything marked optional may be left out):
//!
//!     pub const config: engine.Config = .{ .title = "...", .hz = 30 };
//!     pub const World = struct { ... };                                    // plain data, every field defaulted
//!     pub fn plugins(app: *engine.App) !void { try app.add(engine.defaults); }   // optional; defaults to that
//!     pub fn start(world: *World, ctx: *engine.Ctx) !void                  // once per process, on the new World (before a live-restart restore)
//!     pub fn tick(world: *World, ctx: *engine.Ctx) !void                  // fixed rate
//!     pub fn frame(world: *World, ctx: *engine.Ctx) !void                 // optional, once per frame
//!     pub fn draw(world: *const World, f: *engine.Frame) !void            // optional
//!     pub fn event(world: *World, ctx: *engine.Ctx, ev: engine.Event) !void   // optional
//!     pub const Save = engine.save.WorldModule(World, .{});                // optional: `engine.saves` writes it on background and quit
//!     pub fn quit(world: *World, ctx: *engine.Ctx) void                    // optional, before plugins deinit
//!     pub const frame_capacity: engine.FrameCapacity = .{ .world = 8192 }; // optional, see frame.zig
const std = @import("std");
const builtin = @import("builtin");
const host = @import("../../root.zig");
const sdl = host.sdl;
const app_mod = @import("app.zig");
const App = app_mod.App;
const Ctx = app_mod.Ctx;
const appOf = app_mod.appOf;
const Hook = app_mod.Hook;
const saves = @import("saves.zig");
const Event = app_mod.Event;
const frame_mod = @import("frame.zig");
const Frame = frame_mod.Frame;
const gk_world = @import("gk_world");
const live_mod = @import("live.zig");
const history_mod = @import("history.zig");
const render = @import("render.zig");
const ui_plugin = @import("ui.zig");

/// What `Ctx.seed` is for a run that gives none. Only a build without agent control that nothing drives (no `--gk-seed`, no script, no
/// `--gk-record`) takes a fresh seed from the OS instead, logs it and reports it in `gk-ctl get engine`.
pub const default_seed: u64 = 0;

/// What decides whether a run keeps a rewind history (D1).
pub const HistoryRun = struct {
    /// `--gk-history SECONDS`, which wins (0: off).
    flag: ?u16 = null,
    /// `Config.history.seconds` (the build's `-Dhistory-seconds`).
    configured: u16,
    /// The restored image carries a history (a live restart in history, or a repro file).
    carried: bool = false,
    /// Under the `zig build dev` watcher.
    watched: bool = false,
    /// `--gk-listen`.
    listening: bool = false,
    /// A script drives the run.
    scripted: bool = false,
};

/// The history depth in seconds for a run: on under the watcher or with `--gk-listen`, off for scripts and plain
/// headless runs, unless `--gk-history` says otherwise; a carried history turns it on.
pub fn historySeconds(r: HistoryRun) u16 {
    if (r.flag) |s| return s;
    if (r.carried) return @max(1, r.configured);
    return if ((r.watched or r.listening) and !r.scripted) r.configured else 0;
}

pub const SetupOptions = struct {
    seed: u64 = default_seed,
    /// Ticks per second.
    hz: u32,
    /// The seed came from the OS (`get engine` says so).
    entropy: bool = false,
    /// A World image (live restart, `--gk-restore`) restored over the World after the game's `start`, with migration;
    /// fields that cannot migrate take their defaults. The `ready` hooks see its seed and tick; the caller sets them on the
    /// core App. Borrowed for the call.
    restore: ?live_mod.Restore = null,
};

fn entropySeed() u64 {
    var seed: u64 = undefined;
    std.Io.Threaded.global_single_threaded.io().random(std.mem.asBytes(&seed));
    return seed;
}

/// Lifecycle events still reach the game while a failure is held; input and the rest do not.
fn isLifecycle(ev: Event) bool {
    return switch (ev) {
        .resized, .background, .foreground, .low_memory, .terminating => true,
        else => false,
    };
}

pub fn Loop(comptime Game: type) type {
    comptime {
        for ([_][]const u8{ "config", "World", "start", "tick" }) |decl| {
            if (!@hasDecl(Game, decl)) @compileError("engine: the game module needs `pub " ++ decl ++ "`");
        }
        if (@typeInfo(Game.World) != .@"struct") @compileError("engine: World must be a struct");
        if (@hasDecl(Game, "Save")) {
            const bad = "engine: `pub const Save` must be `engine.save.WorldModule(World, .{...})` for the game's own World";
            if (@TypeOf(Game.Save) != type) @compileError(bad);
            if (!@hasDecl(Game.Save, "World") or !@hasDecl(Game.Save, "id") or Game.Save.World != Game.World) @compileError(bad);
        }
    }
    return struct {
        const Self = @This();
        pub const World = Game.World;
        /// The host reads this at comptime, so it is a `const`.
        pub const config: host.app.Config = Game.config;
        pub const capacity: frame_mod.Capacity = if (@hasDecl(Game, "frame_capacity")) Game.frame_capacity else .{};

        /// The plugin hooks around the game's `start` and `tick`, as the game module the core App runs: the same
        /// `World`, so one headless path serves plain gk_world runs and the engine.
        const CoreGame = struct {
            pub const World = Game.World;
            pub const config = .{ .hz = Game.config.hz };

            /// Plugin `start` hooks, then the game's `start`, then (live restart) the image over the World, then `ready`
            /// hooks: `ready` sees the final World, fresh or restored.
            pub fn start(world: *Game.World, ctx: *Ctx) !void {
                const app = appOf(ctx);
                // A failed launch tears the started plugins down here, while the World still stands: their `deinit` sees
                // it as it does at shutdown, and `ctx.world(W)` works in any `deinit`.
                errdefer {
                    var undo = ctx.*;
                    undo.starting = false;
                    const self: *Self = @alignCast(@fieldParentPtr("app", app));
                    self.teardownPlugins(&undo);
                }
                for (app.plugins()) |*entry| {
                    if (entry.hooks.start) |hook| try app.require(.start, entry.name, hook(ctx, entry.state));
                    // Every plugin whose start passed (or that has none) gets its `deinit`.
                    entry.started = true;
                }
                {
                    const zone = host.profiler.zone("engine.start.game");
                    defer zone.end();
                    try app.require(.start, "game", Game.start(world, ctx));
                }
                restoreAfterStart(app, world, ctx);
                for (app.plugins()) |*entry| {
                    const ready = entry.hooks.ready orelse continue;
                    try app.require(.ready, entry.name, ready(ctx, entry.state));
                }
            }

            /// Plugin `tick` hooks in order, then the game's. A held failure ends the tick with `error.TickHeld`, so the
            /// core App does not count it.
            pub fn tick(world: *Game.World, ctx: *Ctx) !void {
                const app = appOf(ctx);
                for (app.plugins()) |*entry| {
                    const hook = entry.hooks.tick orelse continue;
                    try app.checkAs(.tick, entry.name, entry.id, hook(ctx, entry.state));
                    if (app.failure != null) return error.TickHeld;
                }
                {
                    const zone = host.profiler.zone("engine.tick.game");
                    defer zone.end();
                    try app.check(.tick, "game", Game.tick(world, ctx));
                }
                if (app.failure != null) return error.TickHeld;
            }
        };
        pub const Core = gk_world.Headless(CoreGame);

        app: App,
        core: Core,
        storage: frame_mod.Storage = .{},
        started: bool = false,
        live: if (live_mod.enabled) live_mod.Live else void = if (live_mod.enabled) .{} else {},
        /// The rewind history (D1): a ring of World images and the input log between them. Off until `init` or
        /// `startHistory` starts it; compiled out with the live restart.
        hist: if (history_mod.enabled) history_mod.History(Game.World) else void = if (history_mod.enabled) .{} else {},
        pub const History = if (history_mod.enabled) @import("history_loop.zig").Ops(Self) else void;

        /// The live restart (GKIT-D82): the game's `start` ran on a fresh World (sizing containers, registering queries,
        /// tunables and UI), then the image replaces the World's data, with its tick and seed. A container new in this
        /// build, or one reset, keeps what `start` gave it (`lacking = .take`). A restore that fails changes nothing (all
        /// or nothing), so the game goes on with the fresh World its `start` made, at the launch seed, and it is logged.
        fn restoreAfterStart(app: *App, world: *Game.World, ctx: *Ctx) void {
            if (comptime !live_mod.enabled) return;
            const self: *Self = @alignCast(@fieldParentPtr("app", app));
            const r = self.live.restore orelse return;
            const zone = host.profiler.zone("engine.start.restore");
            defer zone.end();
            _ = gk_world.snapshot.restoreWith(app.gpa, r.image, world, &self.live.report, .{ .on_field_error = .default, .lacking = .take }) catch |err| {
                const path = self.live.report.failedPath();
                live_mod.log("live: the image did not restore ({s}{s}{s}); going on with the fresh World", .{ @errorName(err), if (path.len != 0) " at " else "", path });
                return;
            };
            self.live.restored = true;
            ctx.seed = r.seed;
            ctx.ticks = r.ticks;
            ctx.time = @as(f64, @floatFromInt(r.ticks)) * ctx.dt;
        }

        /// Prepares the App and the core App, which runs the `start` hooks, then the game's `start`, then the `ready`
        /// hooks. `hc` is null when stepping without a window. The Loop must not move afterwards.
        pub fn setup(self: *Self, gpa: std.mem.Allocator, hc: ?*host.app.Context, args: []const [*c]u8, options: SetupOptions) !void {
            self.app.init(gpa);
            errdefer self.app.deinit();
            self.started = false;
            self.storage = try frame_mod.Storage.init(gpa, capacity);
            errdefer self.storage.deinit(gpa);
            self.app.host = hc;
            self.app.restored = if (hc) |h| h.restore_image != null else false;
            if (comptime history_mod.enabled) self.app.history_held = &self.hist.in_history;
            self.app.render_options = config.render;
            self.app.org = config.org;
            self.app.app_name = config.app_name orelse config.title;
            self.app.args = args;
            self.app.seed = options.seed;
            self.app.seed_entropy = options.entropy;
            if (comptime live_mod.enabled) {
                self.live = .{ .restore = options.restore };
                self.hist = .{};
                if (hc != null) self.live.attach();
                self.app.live = self.live.active;
            }
            if (@hasDecl(Game, "plugins")) try Game.plugins(&self.app) else try self.app.add(@import("defaults.zig").defaults);
            // A game that declares `Save` gets the saves plugin writing it (docs/engine.md "Saves").
            if (comptime @hasDecl(Game, "Save")) if (self.app.get(saves)) |s| s.autoWorld(Game.Save);
            self.core = try Core.init(gpa, .{ .seed = options.seed, .hz = options.hz, .ext = &self.app.ext });
            // A game `start` that loaded a save took its clock (`Ctx.setClock`, GKIT-D106).
            self.app.ticks = self.core.tick_count;
            self.app.seed = self.core.seed;
            self.started = true;
            if (comptime live_mod.enabled) self.live.restore = null;
        }

        /// The quit save (`engine.saves`), then the game's `quit`, then plugin `deinit` hooks in reverse order, then the plugin state and the frame storage.
        pub fn teardown(self: *Self) void {
            var ctx = self.core.context();
            // Before the game's `quit` and before any plugin deinit: the World and every plugin are whole. What `quit`
            // writes is not in this save; the background and terminating saves cover it.
            if (self.started) if (self.app.get(saves)) |s| s.quitSave(&ctx);
            // The game's `quit` may free the effects the shader reloader watches: it lets go of them first.
            if (self.app.get(render)) |r| render.unwatchPipes(r);
            if (self.started and @hasDecl(Game, "quit")) Game.quit(self.core.world, &ctx);
            self.teardownPlugins(&ctx);
            self.app.resumeRun();
            self.storage.deinit(self.app.gpa);
            if (comptime history_mod.enabled) History.deinit(self);
            self.app.deinit();
            self.core.deinit();
            self.started = false;
        }

        fn teardownPlugins(self: *Self, ctx: *Ctx) void {
            var i = self.app.count;
            while (i > 0) {
                i -= 1;
                const entry = &self.app.entries[i];
                if (!entry.started) continue;
                entry.started = false;
                const hook = entry.hooks.deinit orelse continue;
                hook(ctx, entry.state) catch |err| self.app.report(.deinit, entry.name, err);
            }
        }

        /// The host's agent pause was cleared (`gk-ctl resume`): drop the held failure and go on.
        fn syncHold(self: *Self, hc: ?*host.app.Context) void {
            if (self.app.failure == null) return;
            const h = hc orelse return;
            // A live `run` started while a failure is held cannot pass across it.
            _ = h.agent.failLiveScript(self.app.failureText());
            const time = h.agent.liveTime() orelse return;
            if (!time.paused) {
                self.app.resumeRun();
                // The World keeps the failed hook's partial effects, which the log cannot replay.
                if (comptime history_mod.enabled) History.cut(self);
            }
        }

        /// One fixed tick through the core App: plugin `tick` hooks in order, then the game's. Does nothing while a
        /// failure is held.
        pub fn tickOnce(self: *Self) !void {
            const app = &self.app;
            if (app.failure != null) return;
            // A live tick from history (a headless caller; the host replays instead) branches: the future is dropped.
            if (comptime history_mod.enabled) if (self.hist.in_history and !self.hist.replaying) {
                _ = History.branch(self);
            };
            self.core.tick(1) catch |err| switch (err) {
                error.TickHeld => return,
                else => return err,
            };
            app.ticks = self.core.tick_count;
            if (comptime history_mod.enabled) History.onTick(self);
        }

        /// Starts the rewind history without a host (tests and tools): `seconds` of images, one a second.
        pub fn startHistory(self: *Self, seconds: u16, max_bytes: usize, log_bytes: usize) !void {
            if (comptime !history_mod.enabled) return error.HistoryUnavailable;
            try History.start(self, .{ .seconds = seconds, .max_bytes = max_bytes, .log_bytes = log_bytes }, seconds);
        }

        /// Runs `n` ticks without a window; stops early when the game asked to quit.
        pub fn tickN(self: *Self, n: usize) !void {
            for (0..n) |_| {
                if (self.app.quit_requested) return;
                try self.tickOnce();
            }
        }

        /// A hash of the whole World (`gabkit.world.hash`), for determinism tests, goldens and agent checks.
        pub fn hash(self: *const Self) u64 {
            return self.core.hash();
        }

        /// The World, tick count and seed as an image the core App restores (`gk.app` state). `error.TickHeld` while a
        /// failure is held: the World then holds the failed tick's partial effects, which resume re-runs.
        pub fn writeSnapshotAlloc(self: *const Self, gpa: std.mem.Allocator) ![]u8 {
            if (self.app.failure != null) return error.TickHeld;
            return self.core.writeSnapshotAlloc(gpa);
        }

        /// Replaces the World, tick count and seed from an image with the default restore options; all or nothing.
        /// Plugin state is not in the image.
        pub fn restore(self: *Self, image: []const u8, report: *gk_world.RestoreReport) gk_world.snapshot.RestoreError!void {
            return self.restoreWith(image, report, .{});
        }

        /// `restore` under `options` (the restore budget and type-section limit); on any failure nothing changes.
        pub fn restoreWith(self: *Self, image: []const u8, report: *gk_world.RestoreReport, options: gk_world.snapshot.RestoreOptions) gk_world.snapshot.RestoreError!void {
            try self.core.restoreWith(image, report, options);
            self.app.ticks = self.core.tick_count;
            self.app.seed = self.core.seed;
            // The hook runs before the cut, so the image holds what it did. In history, `cut` branches first, and the
            // branch runs the hook and cuts.
            if (comptime history_mod.enabled) {
                if (!self.hist.in_history) _ = self.notifyRestored();
                // A loaded World is not in the log: a cut.
                History.cut(self);
            } else _ = self.notifyRestored();
        }

        /// After a live restart or `--gk-restore` (`Config` `options.restore`) restored the World: runs the game's
        /// `restored` hook once, after the plugins' `ready` hooks and after the history started and took its carry
        /// (`Callbacks.init` does it; a headless caller calls it after `startHistory`), so what the hook changes sits
        /// behind a cut record and a repro saved in history still replays. A carried history that is in history skips it:
        /// Play's branch runs it. A failure is the launch's. Does nothing when the World was not restored.
        pub fn finishRestart(self: *Self) !void {
            if (comptime !(live_mod.enabled and @hasDecl(Game, "restored"))) return;
            if (!self.live.restored or self.live.finished) return;
            self.live.finished = true;
            if (comptime history_mod.enabled) if (self.hist.on and self.hist.in_history) return;
            var ctx = self.core.context();
            const before = gk_world.snapshot.hash(self.core.world);
            try self.app.require(.restored, "game", Game.restored(self.core.world, &ctx));
            if (comptime history_mod.enabled) if (self.hist.on and gk_world.snapshot.hash(self.core.world) != before) History.cutNow(self);
        }

        /// Runs the game's optional `restored` hook: its World was just replaced from an image (or the rewind history
        /// went live), so state that mirrors the outside world (held fingers, the window) is stale. A failure is the
        /// hook's. True when the game has the hook: the World may have changed, and the history needs a cut.
        pub fn notifyRestored(self: *Self) bool {
            if (comptime !@hasDecl(Game, "restored")) return false;
            var ctx = self.core.context();
            self.app.check(.restored, "game", Game.restored(self.core.world, &ctx)) catch {};
            return true;
        }

        /// The hook that failed, when it is `hook` of plugin `id` (null: the game): a held failure is not retried every
        /// frame.
        fn failedHere(app: *const App, hook: Hook, id: ?*const anyopaque) bool {
            const failure = app.failure orelse return false;
            return failure.hook == hook and failure.id == id;
        }

        /// One frame. While a failure is held the `frame` hooks and the game's `frame` are skipped, but `draw`
        /// (on the const World), `present` and the overlays still run, so the window, shots and the profiler work.
        /// A draw hook that fails leaves out whatever it pushed.
        pub fn frameOnce(self: *Self, size: [2]f32, alpha: f32, dt: f32) !void {
            const app = &self.app;
            var ctx = self.core.context();
            ctx.alpha = alpha;
            ctx.frame_dt = dt;
            // In history the World is the past: only `draw` runs, so the World stays what the log replays.
            const in_history = if (comptime history_mod.enabled) self.hist.in_history else false;
            if (!in_history) {
                try self.frameHooks(&ctx);
                if (comptime history_mod.enabled) History.onFrame(self, alpha, dt);
            }
            var f = self.storage.frame(&ctx, alpha, size);
            // `draw` and `present` read the World const through `f.readWorld`; `f.ctx.world` stays a `frame`-time tool.
            ctx.world_ptr = null;
            // Before every `draw` hook, so plugins in any order and the game can lay out text, even when the ui plugin's own `draw` is skipped.
            if (ctx.get(ui_plugin)) |ui_state| {
                if (ui_state.engine) |*text_engine| f.text_engine = text_engine.apiEngine();
            }
            for (app.plugins()) |*entry| {
                const hook = entry.hooks.draw orelse continue;
                if (failedHere(app, .draw, entry.id)) continue;
                const mark = f.mark();
                const r = hook(&f, entry.state);
                // A draw hook that failed leaves out whatever it pushed, whichever failure is held.
                if (r) |_| {} else |_| f.rewind(mark);
                try app.checkAs(.draw, entry.name, entry.id, r);
            }
            if (@hasDecl(Game, "draw") and !failedHere(app, .draw, null)) {
                const zone = host.profiler.zone("engine.draw.game");
                defer zone.end();
                const mark = f.mark();
                const r = Game.draw(self.core.world, &f);
                if (r) |_| {} else |_| f.rewind(mark);
                try app.check(.draw, "game", r);
            }
            // The screens paint after the game's `draw` so a frame it skips (`skipPresent`) pays for no layout or paint.
            if (!f.skip_present) if (ctx.get(ui_plugin)) |ui_state| {
                const id = gk_world.typeId(ui_plugin);
                if (!failedHere(app, .draw, id)) {
                    const zone = host.profiler.zone("engine.paint.ui");
                    defer zone.end();
                    try app.checkAs(.draw, ui_plugin.name, id, ui_plugin.paint(ui_state, &f));
                }
            };
            if (comptime live_mod.enabled) try self.drawNotice(&f);
            // Once, after every layout of the frame (screens, plugins and the game's `draw`): the engine hands each upload out once.
            if (f.text == null) if (f.text_engine) |text_engine| {
                f.text = .capture(text_engine);
            };
            if (f.skip_present) self.holdText(&f) else for (app.plugins()) |*entry| {
                const hook = entry.hooks.present orelse continue;
                if (failedHere(app, .present, entry.id)) {
                    // The held failure skips the render plugin's present as a skipped frame does: its glyph uploads wait.
                    if (entry.id == gk_world.typeId(render)) self.holdText(&f);
                    continue;
                }
                try app.checkAs(.present, entry.name, entry.id, hook(&f, entry.state));
            }
        }

        /// The glyph uploads of a frame whose present does not run (`skipPresent`, or a held failure of the render plugin's
        /// present) were captured above, and the text engine hands each out once, so the drawer keeps them for the next frame
        /// that presents (`Drawer.holdText`). A game that replaced the render plugin owns its drawer and holds them itself. An atlas
        /// with no layer left for them ends the run, as the render plugin's present does.
        fn holdText(self: *Self, f: *const Frame) void {
            const text = f.text orelse return;
            const state = self.core.context().get(render) orelse return;
            const drawer = &(state.drawer orelse return);
            drawer.holdText(text) catch |failure| switch (failure) {
                error.AtlasCapacity => {
                    host.log.line(.warn, "%s", .{sdl.SDL_GetError()});
                    app_mod.quit(f.ctx);
                },
                else => host.log.line(.warn, "engine: a skipped frame's glyph uploads could not be kept: %s", .{host.log.errorText(failure).ptr}),
            };
        }

        /// The plugin `frame` hooks, then the game's; skipped while a failure is held. Also the replay of a `frame` record.
        pub fn frameHooks(self: *Self, ctx: *Ctx) !void {
            const app = &self.app;
            if (app.failure == null) {
                for (app.plugins()) |*entry| {
                    const hook = entry.hooks.frame orelse continue;
                    try app.checkAs(.frame, entry.name, entry.id, hook(ctx, entry.state));
                    if (app.failure != null) break;
                }
            }
            if (app.failure == null and @hasDecl(Game, "frame")) {
                const zone = host.profiler.zone("engine.frame.game");
                defer zone.end();
                try app.check(.frame, "game", Game.frame(self.core.world, ctx));
            }
        }

        pub fn deliver(self: *Self, ev: Event) !void {
            return self.deliverTo(ev, true);
        }

        /// One event to the plugins, then (`game`) to the game.
        fn deliverTo(self: *Self, ev: Event, game: bool) !void {
            const app = &self.app;
            if (app.failure != null and !isLifecycle(ev)) return;
            var ctx = self.core.context();
            for (app.plugins()) |*entry| {
                const hook = entry.hooks.event orelse continue;
                try app.checkAs(.event, entry.name, entry.id, hook(&ctx, entry.state, ev));
            }
            if (game and @hasDecl(Game, "event")) {
                const zone = host.profiler.zone("engine.event.game");
                defer zone.end();
                try app.check(.event, "game", Game.event(self.core.world, &ctx, ev));
            }
            // After the game, so a plugin acts on what the game's handler just did; the last plugin goes first.
            var i = app.count;
            while (i > 0) {
                i -= 1;
                const entry = &app.entries[i];
                const hook = entry.hooks.after_event orelse continue;
                try app.checkAs(.after_event, entry.name, entry.id, hook(&ctx, entry.state, ev));
            }
        }

        // The `host.app.Callbacks` game contract.

        pub fn init(self: *Self, hc: *host.app.Context, args: [][*c]u8) !void {
            const hz: u32 = hc.agent.fixed_hz orelse config.hz;
            // The OS seed is for a build without agent control that nobody drives; anything driven (`Context.driven`: a script, a recording, a given seed) or
            // any dev build is reproducible by default.
            const entropy = !hc.driven() and !host.devtools.enabled;
            const seed = hc.agent_seed orelse if (entropy) entropySeed() else default_seed;
            // A live restart continues the image's run: its seed and tick, once the restore succeeded.
            const planned: ?live_mod.Restore = if (comptime live_mod.enabled) planRestore(hc) else null;
            // `--gk-record` saves the seed it ran with.
            hc.agent.seed = seed;
            if (entropy) host.log.line(.info, "engine: seed %llu from the OS; pass --gk-seed %llu to repeat this run", .{ @as(c_ulonglong, seed), @as(c_ulonglong, seed) });
            try self.setup(hc.gpa, hc, args, .{ .seed = seed, .hz = hz, .entropy = entropy, .restore = planned });
            hc.agent.seed = self.core.seed; // a loaded save's seed
            // Once per process, after `start` and any restore (the restore keeps the World's address, so the tunables
            // registered by pointer stay valid).
            // A hardened build links no World path: the World actions and tunables carry every field name (docs/host.md "Hardened builds").
            if (comptime !host.log.harden) {
                try @import("world_agent.zig").register(Self, self, &hc.agent);
                try @import("world_agent.zig").registerTunables(Self, self);
            }
            if (comptime live_mod.enabled) {
                if (self.live.restored) {
                    const r = planned.?;
                    self.core.tick_count = r.ticks;
                    self.core.seed = r.seed;
                    self.app.ticks = r.ticks;
                    self.app.seed = r.seed;
                    hc.agent.seed = r.seed;
                    self.reportRestore(hc);
                }
                try hc.agent.register("engine.fresh", self, freshCommand);
                self.live.announce(sdl.SDL_GetTicksNS());
            }
            if (comptime history_mod.enabled) self.initHistory(hc);
            try self.finishRestart();
        }

        /// History is on under the `zig build dev` watcher or with `--gk-listen`, never for a script, unless
        /// `--gk-history SECONDS` says otherwise (0: off); a repro file opened with `--gk-restore` turns it on.
        fn initHistory(self: *Self, hc: *host.app.Context) void {
            // History is a dev tool: a failure to set it up is logged, and the game runs without it.
            History.register(self, &hc.agent) catch |err| live_mod.log("history: the agent actions were not registered ({s}); the toolbar and console still drive history", .{@errorName(err)});
            const cfg = config.history orelse return;
            const carried = self.live.restored and if (hc.restore_image) |image| hasHistory(image) else false;
            const seconds = historySeconds(.{ .flag = hc.history_flag, .configured = cfg.seconds, .carried = carried, .watched = self.live.active, .listening = hc.agent.listening(), .scripted = hc.agent.has_script });
            if (seconds == 0) return;
            History.start(self, cfg, seconds) catch |err| {
                live_mod.log("history: not started ({s})", .{@errorName(err)});
                return;
            };
            if (carried) History.load(self, hc.restore_image.?, &self.live.report);
            History.attach(self, hc) catch |err| live_mod.log("history: the toolbar and console commands were not added ({s}); gk-ctl still drives history", .{@errorName(err)});
        }

        fn hasHistory(image: []const u8) bool {
            const info = gk_world.snapshot.inspect(image) catch return false;
            return info.state(history_mod.state_name) != null;
        }

        const game_name: []const u8 = config.app_name orelse config.title;

        fn planRestore(hc: *host.app.Context) ?live_mod.Restore {
            const image = hc.restore_image orelse return null;
            return switch (live_mod.plan(image, game_name)) {
                .restore => |r| .{ .image = image, .seed = r.seed, .ticks = r.ticks },
                .fresh => |why| {
                    live_mod.log("live: {s}; starting a fresh World", .{why});
                    return null;
                },
            };
        }

        /// `gk-ctl fresh`: start again with a fresh World. Only under the `zig build dev` watcher, which relaunches it.
        fn freshCommand(userdata: ?*anyopaque, args: []const u8) !void {
            _ = args;
            if (comptime !live_mod.enabled) return error.LiveRestartUnavailable;
            const self: *Self = @ptrCast(@alignCast(userdata));
            if (!self.live.active) return error.NotUnderZigBuildDev;
            self.live.fresh_requested = true;
        }

        /// Called by the host at every frame boundary, minimized or not: a fresh World or a restart into a newer build
        /// ends the run with the exit code the watcher reads.
        pub fn boundary(self: *Self, hc: *host.app.Context) void {
            if (comptime !live_mod.enabled) return;
            const l = &self.live;
            if (!l.active or hc.stop) return;
            if (l.fresh_requested) {
                l.deleteImage();
                live_mod.log("live: a fresh World was asked for; the watcher starts the game again", .{});
                hc.exit_code = live_mod.exit_fresh;
                hc.stop = true;
                return;
            }
            if (!l.announced) l.announce(sdl.SDL_GetTicksNS());
            if (!l.restartWanted(sdl.SDL_GetTicksNS())) return;
            self.writeRestart(hc) catch |err| {
                live_mod.log("live: the restart image was not written ({s}); the new build starts fresh", .{@errorName(err)});
                hc.exit_code = 1;
                hc.stop = true;
                return;
            };
            hc.exit_code = live_mod.exit_restart;
            hc.stop = true;
        }

        fn writeRestart(self: *Self, hc: *host.app.Context) !void {
            const l = &self.live;
            // The held tick left partial effects; the image is the World before it, so the fixed build runs it again. The
            // history rebuilds it: live, the newest image replayed to the log's end; in history (the tick failed in a
            // replay), the World at the cursor, and the carried log still holds the failed tick. The process ends after
            // this, so the live World is used.
            if (self.app.failure) |failure| if (failure.hook == .tick) {
                switch (History.rebuildBeforeFailure(self)) {
                    .rebuilt => live_mod.log("live: a tick failure is held; the image is the World before that tick (tick {d})", .{self.core.tick_count}),
                    .off => live_mod.log("live: warning: a tick failure is held but history is off; the image holds the failed tick's partial effects", .{}),
                    .stopped => |why| live_mod.log("live: warning: a tick failure is held and rebuilding the World before it stopped at tick {d} ({s}); the image is that World", .{ self.core.tick_count, why }),
                }
            };
            const source = self.core;
            var x: c_int = 0;
            var y: c_int = 0;
            var w: c_int = 0;
            var h: c_int = 0;
            const window: ?live_mod.Rect = if (sdl.SDL_GetWindowPosition(hc.window, &x, &y) and sdl.SDL_GetWindowSize(hc.window, &w, &h))
                .{ .x = x, .y = y, .w = w, .h = h }
            else
                null;
            var state_buf: [live_mod.max_state]u8 = undefined;
            const t0 = sdl.SDL_GetTicksNS();
            const carry = try History.restartState(self, self.app.gpa);
            defer if (carry) |bytes| self.app.gpa.free(bytes);
            const states = [_]gk_world.snapshot.State{
                .{ .name = live_mod.state_name, .bytes = live_mod.encodeState(&state_buf, window, game_name) },
                .{ .name = history_mod.state_name, .bytes = carry orelse "" },
            };
            const image = try source.writeSnapshotAllocWith(self.app.gpa, states[0 .. if (carry != null) 2 else 1]);
            if (carry) |bytes| live_mod.log("history: the restart carries {d} bytes of history to tick {d} ({d:.1} ms)", .{ bytes.len, self.hist.head_tick, @as(f64, @floatFromInt(sdl.SDL_GetTicksNS() - t0)) / std.time.ns_per_ms });
            defer self.app.gpa.free(image);
            try l.writeImage(image);
        }

        /// Says what the restore did: the console and the log always, the overlay for a while when fields were reset.
        fn reportRestore(self: *Self, hc: *host.app.Context) void {
            const r = &self.live.report;
            // A field that could not migrate is in `converted` too (`schema.Report`); it counts once, as reset.
            var converted: u32 = 0;
            var conv = r.converted.iterate();
            while (conv.next()) |path| {
                if (path.len != 0 and !r.reset.contains(path)) converted += 1;
            }
            live_mod.log("live: restored the World at tick {d} ({d} reset, {d} added, {d} dropped, {d} converted)", .{ self.core.tick_count, r.reset.count, r.added.count, r.dropped.count, converted });
            const lists = [_]struct { []const u8, *const gk_world.schema.PathList }{ .{ "reset to its default", &r.reset }, .{ "added", &r.added }, .{ "dropped", &r.dropped }, .{ "converted", &r.converted }, .{ "renamed", &r.renamed } };
            for (lists) |entry| {
                var it = entry[1].iterate();
                while (it.next()) |path| {
                    // A reset field's type changed too; it is listed once, as reset.
                    if (path.len == 0 or (entry[1] == &r.converted and r.reset.contains(path))) continue;
                    var buf: [256]u8 = undefined;
                    const line = std.fmt.bufPrint(&buf, "live restore: {s} {s}", .{ path, entry[0] }) catch buf[0..];
                    live_mod.log("{s}", .{line});
                    if (comptime host.devtools.enabled) if (hc.dev) |dev| dev.logAs(if (entry[1] == &r.reset) .warn else .info, .engine, line);
                }
            }
            if (r.reset.count == 0) return;
            var buf: [192]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            w.print("RESTORED; {d} FIELD(S) RESET:", .{r.reset.count}) catch {};
            var it = r.reset.iterate();
            while (it.next()) |path| if (path.len != 0) w.print(" {s}", .{path}) catch break;
            self.live.setNotice(sdl.SDL_GetTicksNS(), w.buffered());
        }

        fn drawNotice(self: *Self, f: *Frame) !void {
            const l = &self.live;
            if (l.notice_len == 0) return;
            if (sdl.SDL_GetTicksNS() >= l.notice_until) {
                l.notice_len = 0;
                return;
            }
            const scale = 2;
            const fit: usize = @intFromFloat(@max(0, (f.size[0] - 24) / (4 * scale)));
            const shown = l.notice[0..@min(l.notice_len, fit)];
            const y = 8 + 6 * scale + 8;
            l.note.len = 0;
            _ = l.note.text(12, y + 2, scale, shown, .{ .r = 255, .g = 255, .b = 255, .a = 255 });
            const width = @as(f32, @floatFromInt(shown.len)) * 4 * scale + 8;
            try f.above.push(.{ .solid = .{ .dst = .{ .x = 8, .y = y, .w = width, .h = 6 * scale + 4 }, .tint = .{ .r = 150, .g = 100, .b = 20, .a = 230 } } });
            try f.above.pushAll(l.note.quads[0..l.note.len]);
        }

        /// The fixed step is the core App's (`hz` from `--gk-fixed-step` or `Config.hz`), so the host's `dt` is not used.
        pub fn tick(self: *Self, hc: *host.app.Context, dt: f32) !void {
            _ = dt;
            self.syncHold(hc);
            if (comptime history_mod.enabled) {
                History.sync(self);
                // A step while paused in history replays the next tick from the log.
                if (self.hist.in_history) return History.stepTick(self);
            }
            if (self.app.failure != null) {
                // `gk-ctl step` reached a held failure: no tick ran, so the step must not count it.
                if (hc.agent.liveTime()) |time| {
                    time.stepped_ticks -%= 1;
                    time.interruptStep();
                }
                return;
            }
            try self.tickOnce();
        }

        pub fn frame(self: *Self, hc: *host.app.Context, alpha: f32) !void {
            self.syncHold(hc);
            if (comptime history_mod.enabled) History.sync(self);
            try self.frameOnce(hc.metrics.pixels, alpha, hc.frame_dt);
        }

        pub fn event(self: *Self, hc: *host.app.Context, ev: Event) !void {
            if (comptime live_mod.enabled) if (self.live.active) switch (ev) {
                .sdl => |raw| if (raw.type == sdl.SDL_EVENT_KEY_DOWN and raw.key.key == live_mod.fresh_key) {
                    // The watcher's key: the game does not see it.
                    if (!raw.key.repeat) self.live.fresh_requested = true;
                    return;
                },
                else => {},
            };
            self.syncHold(hc);
            if (comptime history_mod.enabled) if (self.hist.in_history) {
                // In history the game sees no input (Play branches). Lifecycle events reach the plugins only: the game's
                // `event` could write the past World, which the log would not hold.
                if (isLifecycle(ev)) {
                    try self.deliverTo(ev, false);
                    // The game gets the latest window size and foreground state once the run is live again.
                    History.holdEvent(self, ev);
                }
                return;
            };
            try self.eventOnce(ev);
        }

        /// Delivers one event to the plugins and the game and logs it in the history.
        pub fn eventOnce(self: *Self, ev: Event) !void {
            try self.deliver(ev);
            if (comptime history_mod.enabled) History.onEvent(self, ev);
        }

        pub fn quit(self: *Self, hc: *host.app.Context) void {
            _ = hc;
            self.teardown();
        }
    };
}
