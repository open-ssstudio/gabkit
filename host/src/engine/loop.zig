//! `Loop(Game)`: the engine side of one game. It owns the App and the World, runs the plugin hooks and the game's
//! functions in order, and plugs into the host's SDL callbacks (`host.app.Callbacks`), which keep the fixed-step
//! clock, input routing, agent control, dev tools and profiler frames. `engine.main(Game)` is `Callbacks(Loop(Game))`.
//!
//! The game module declares (everything marked optional may be left out):
//!
//!     pub const config: engine.Config = .{ .title = "...", .hz = 30 };
//!     pub const World = struct { ... };                                    // plain data, every field defaulted
//!     pub fn plugins(app: *engine.App) !void { try app.add(engine.defaults); }   // optional; defaults to that
//!     pub fn start(world: *World, ctx: *engine.Ctx) !void                  // once, on the new World
//!     pub fn tick(world: *World, ctx: *engine.Ctx) !void                  // fixed rate
//!     pub fn frame(world: *World, ctx: *engine.Ctx) !void                 // optional, once per frame
//!     pub fn draw(world: *const World, f: *engine.Frame) !void            // optional
//!     pub fn event(world: *World, ctx: *engine.Ctx, ev: engine.Event) !void   // optional
//!     pub fn quit(world: *World, ctx: *engine.Ctx) void                    // optional, before plugins deinit
//!     pub const frame_capacity: engine.FrameCapacity = .{ .world = 8192 }; // optional, see frame.zig
const std = @import("std");
const builtin = @import("builtin");
const host = @import("../../root.zig");
const sdl = host.sdl;
const app_mod = @import("app.zig");
const App = app_mod.App;
const Ctx = app_mod.Ctx;
const Hook = app_mod.Hook;
const Event = app_mod.Event;
const frame_mod = @import("frame.zig");
const Frame = frame_mod.Frame;
const Hasher = @import("gk_hash").Fnv64;
const hashValue = @import("gk_hash").hashValue;

/// What `Ctx.seed` is for a run that gives none. Only a release build that nothing drives (no `--gk-seed`, no script, no
/// `--gk-record`) takes a fresh seed from the OS instead, logs it and reports it in `gk-ctl get engine`.
pub const default_seed: u64 = 0;

pub const SetupOptions = struct {
    seed: u64 = default_seed,
    dt: f32,
    /// The seed came from the OS (`get engine` says so).
    entropy: bool = false,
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
    }
    return struct {
        const Self = @This();
        pub const World = Game.World;
        /// The host reads this at comptime, so it is a `const`.
        pub const config: host.app.Config = Game.config;
        pub const capacity: frame_mod.Capacity = if (@hasDecl(Game, "frame_capacity")) Game.frame_capacity else .{};

        app: App,
        world: World,
        storage: frame_mod.Storage = .{},
        started: bool = false,

        /// Prepares the App and runs `start` hooks, then the game's `start`, then `ready` hooks. `hc` is null when
        /// stepping without a window. The Loop must not move afterwards.
        pub fn setup(self: *Self, gpa: std.mem.Allocator, hc: ?*host.app.Context, args: []const [*c]u8, options: SetupOptions) !void {
            self.app.init(gpa, options.seed, options.dt);
            errdefer self.app.deinit();
            self.world = .{};
            self.started = false;
            self.storage = try frame_mod.Storage.init(gpa, capacity);
            errdefer self.storage.deinit(gpa);
            const ctx = &self.app.ctx;
            ctx.host = hc;
            ctx.args = args;
            self.app.seed_entropy = options.entropy;
            if (@hasDecl(Game, "plugins")) try Game.plugins(&self.app) else try self.app.add(@import("defaults.zig").defaults);
            errdefer self.teardownPlugins();
            for (self.app.plugins()) |*entry| {
                if (entry.hooks.start) |start| try self.app.require(.start, entry.name, start(&self.app, entry.state));
                // Every plugin whose start passed (or that has none) gets its `deinit`.
                entry.started = true;
            }
            {
                const zone = host.profiler.zone("engine.start.game");
                defer zone.end();
                try self.app.require(.start, "game", Game.start(&self.world, ctx));
            }
            for (self.app.plugins()) |*entry| {
                const ready = entry.hooks.ready orelse continue;
                try self.app.require(.ready, entry.name, ready(&self.app, entry.state));
            }
            self.started = true;
        }

        /// Game `quit`, then plugin `deinit` hooks in reverse order, then the plugin state and the frame storage.
        pub fn teardown(self: *Self) void {
            if (self.started and @hasDecl(Game, "quit")) Game.quit(&self.world, &self.app.ctx);
            self.teardownPlugins();
            self.app.resumeRun();
            self.storage.deinit(self.app.gpa);
            self.app.deinit();
            self.started = false;
        }

        fn teardownPlugins(self: *Self) void {
            var i = self.app.count;
            while (i > 0) {
                i -= 1;
                const entry = &self.app.entries[i];
                if (!entry.started) continue;
                entry.started = false;
                const hook = entry.hooks.deinit orelse continue;
                hook(&self.app, entry.state) catch |err| self.app.report(.deinit, entry.name, err);
            }
        }

        /// The host's agent pause was cleared (`gk-ctl resume`): drop the held failure and go on.
        fn syncHold(self: *Self, hc: ?*host.app.Context) void {
            if (self.app.failure == null) return;
            const h = hc orelse return;
            // A live `run` started while a failure is held cannot pass across it.
            _ = h.agent.failLiveScript(self.app.failureText());
            const time = h.agent.liveTime() orelse return;
            if (!time.paused) self.app.resumeRun();
        }

        /// One fixed tick: plugin `tick` hooks in order, then the game's. Does nothing while a failure is held.
        pub fn tickOnce(self: *Self) !void {
            const app = &self.app;
            if (app.failure != null) return;
            const ctx = &app.ctx;
            for (app.plugins()) |*entry| {
                const hook = entry.hooks.tick orelse continue;
                try app.checkAs(.tick, entry.name, entry.id, hook(app, entry.state));
                if (app.failure != null) return;
            }
            {
                const zone = host.profiler.zone("engine.tick.game");
                defer zone.end();
                try app.check(.tick, "game", Game.tick(&self.world, ctx));
            }
            if (app.failure != null) return;
            ctx.ticks += 1;
            ctx.time = @as(f64, @floatFromInt(ctx.ticks)) * ctx.dt;
        }

        /// Runs `n` ticks without a window; stops early when the game asked to quit.
        pub fn tickN(self: *Self, n: usize) !void {
            for (0..n) |_| {
                if (self.app.quit_requested) return;
                try self.tickOnce();
            }
        }

        /// A hash of the whole World, for determinism tests, goldens and agent checks.
        pub fn hash(self: *const Self) u64 {
            var hasher: Hasher = .{};
            hashValue(&hasher, self.world);
            return hasher.final();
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
        pub fn frameOnce(self: *Self, size: [2]f32, alpha: f32) !void {
            const app = &self.app;
            const ctx = &app.ctx;
            ctx.alpha = alpha;
            if (app.failure == null) {
                for (app.plugins()) |*entry| {
                    const hook = entry.hooks.frame orelse continue;
                    try app.checkAs(.frame, entry.name, entry.id, hook(app, entry.state));
                    if (app.failure != null) break;
                }
            }
            if (app.failure == null and @hasDecl(Game, "frame")) {
                const zone = host.profiler.zone("engine.frame.game");
                defer zone.end();
                try app.check(.frame, "game", Game.frame(&self.world, ctx));
            }
            var f = self.storage.frame(ctx, alpha, size);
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
                const r = Game.draw(&self.world, &f);
                if (r) |_| {} else |_| f.rewind(mark);
                try app.check(.draw, "game", r);
            }
            for (app.plugins()) |*entry| {
                const hook = entry.hooks.present orelse continue;
                if (failedHere(app, .present, entry.id)) continue;
                try app.checkAs(.present, entry.name, entry.id, hook(&f, entry.state));
            }
        }

        fn deliver(self: *Self, ev: Event) !void {
            const app = &self.app;
            if (app.failure != null and !isLifecycle(ev)) return;
            for (app.plugins()) |*entry| {
                const hook = entry.hooks.event orelse continue;
                try app.checkAs(.event, entry.name, entry.id, hook(app, entry.state, ev));
            }
            if (@hasDecl(Game, "event")) {
                const zone = host.profiler.zone("engine.event.game");
                defer zone.end();
                try app.check(.event, "game", Game.event(&self.world, &app.ctx, ev));
            }
        }

        // The `host.app.Callbacks` game contract.

        pub fn init(self: *Self, hc: *host.app.Context, args: [][*c]u8) !void {
            const dt = 1 / @as(f32, @floatFromInt(hc.agent.fixed_hz orelse config.hz));
            // The OS seed is for a release build nobody drives; anything driven (a script, a recording, a given seed) or
            // any dev build is reproducible by default.
            const driven = hc.agent.has_script or hc.agent.recorder != null;
            const entropy = hc.agent_seed == null and !host.devtools.enabled and !driven;
            const seed = hc.agent_seed orelse if (entropy) entropySeed() else default_seed;
            // `--gk-record` saves the seed it ran with.
            hc.agent.seed = seed;
            if (entropy) sdl.SDL_Log("engine: seed %llu from the OS; pass --gk-seed %llu to repeat this run", @as(c_ulonglong, seed), @as(c_ulonglong, seed));
            try self.setup(hc.gpa, hc, args, .{ .seed = seed, .dt = dt, .entropy = entropy });
        }

        pub fn tick(self: *Self, hc: *host.app.Context, dt: f32) !void {
            self.syncHold(hc);
            self.app.ctx.dt = dt;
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
            try self.frameOnce(hc.metrics.pixels, alpha);
        }

        pub fn event(self: *Self, hc: *host.app.Context, ev: Event) !void {
            self.syncHold(hc);
            try self.deliver(ev);
        }

        pub fn quit(self: *Self, hc: *host.app.Context) void {
            _ = hc;
            self.teardown();
        }
    };
}
