//! The engine App: the plugin registry, the plugin state and the per-run context. It is not generic over the game:
//! the game's World lives in `Loop(Game)`, and plugins reach engine state through `Ctx`.
//!
//! A plugin is a struct with an optional `pub const State` and optional hooks, or a function `fn (*App) !void` that adds
//! other plugins. Hooks run in the order plugins were added, then the game's. There is no scheduler and no query
//! injection: every call is visible in the order it was registered.
const std = @import("std");
const builtin = @import("builtin");
const host = @import("../../root.zig");
const Rng = @import("gk_rng").Rng;
const fnv64 = @import("gk_hash").fnv64;
const Frame = @import("frame.zig").Frame;

pub const Event = host.app.Event;

/// Tests that expect a failure set this so a passing run prints nothing (`zig build` shows stderr as a failed command).
pub var quiet_in_tests = false;
pub const max_plugins = 32;

/// The hook names, in the order one run reaches them: `start`, `ready` once; `tick`, `frame`, `draw`, `present` and
/// `event` while running; `deinit` once.
pub const Hook = enum { start, ready, tick, frame, draw, present, event, deinit };

/// Why the run is held: the hook that failed, the plugin or game that owned it, and the error.
/// `id` is the plugin entry's id, null for the game.
pub const Failure = struct { hook: Hook, who: [:0]const u8, err: anyerror, id: ?*const anyopaque = null };

/// The state type of plugin `P`: its `State`, or `void`.
pub fn StateOf(comptime P: type) type {
    return if (@hasDecl(P, "State")) P.State else void;
}

pub fn pluginName(comptime P: type) [:0]const u8 {
    return if (@hasDecl(P, "name")) P.name else @typeName(P);
}

pub const Ctx = struct {
    app: *App,
    /// The host context: window, device, input, agent. Null when the App runs without a window (tests, simulations);
    /// plugins that need it do nothing then.
    host: ?*host.app.Context = null,
    /// Arguments left after the host took its `--gk-*` flags.
    args: []const [*c]u8 = &.{},
    seed: u64,
    /// The fixed tick length in seconds.
    dt: f32,
    /// Ticks completed so far; inside a tick it is the index of that tick.
    ticks: u64 = 0,
    /// Simulated seconds: `ticks * dt`.
    time: f64 = 0,
    /// How far this frame is into the next tick; valid in `frame`, and in `draw` through `Frame.alpha`.
    alpha: f32 = 0,

    /// The state of plugin `P`. Asking for a plugin that was never added is a bug in the game's `plugins`.
    pub fn get(ctx: *Ctx, comptime P: type) *StateOf(P) {
        return ctx.app.get(P) orelse @panic("engine: plugin not added: " ++ comptime pluginName(P));
    }

    /// A generator for the named stream (GKIT-D42): seeded `ctx.seed ^ fnv64(@tagName(stream))`, so the same seed and
    /// name always give the same sequence and different names give independent sequences. Keep the result in the
    /// World, which is where its state belongs.
    pub fn rng(ctx: *const Ctx, comptime stream: anytype) Rng {
        return Rng.init(ctx.seed ^ comptime fnv64(@tagName(stream)));
    }

    /// Ends the run at the next frame boundary.
    pub fn quit(ctx: *Ctx) void {
        if (ctx.host) |h| h.stop = true;
        ctx.app.quit_requested = true;
    }
};

const Hooks = struct {
    start: ?LifecycleFn = null,
    ready: ?LifecycleFn = null,
    tick: ?LifecycleFn = null,
    frame: ?LifecycleFn = null,
    deinit: ?LifecycleFn = null,
    draw: ?DrawFn = null,
    present: ?DrawFn = null,
    event: ?EventFn = null,
};
const LifecycleFn = *const fn (*App, ?*anyopaque) anyerror!void;
const DrawFn = *const fn (*Frame, ?*anyopaque) anyerror!void;
const EventFn = *const fn (*App, ?*anyopaque, Event) anyerror!void;

pub const Entry = struct {
    id: *const anyopaque,
    name: [:0]const u8,
    state: ?*anyopaque,
    bytes: []u8,
    alignment: std.mem.Alignment,
    /// State that `start` rebuilds after a restore or reload, so a snapshot skips it.
    transient: bool,
    hooks: Hooks,
    started: bool = false,
};

pub const App = struct {
    gpa: std.mem.Allocator,
    ctx: Ctx,
    entries: [max_plugins]Entry = undefined,
    count: usize = 0,
    /// Set while a hook failure holds the run; see `check`.
    failure: ?Failure = null,
    /// Hold the run on a hook failure when there is no host (tests set it). With a host the rule is `shouldHold`,
    /// decided at failure time: live agent control (`gk-ctl`) and no script.
    pause_on_error: bool = false,
    quit_requested: bool = false,
    /// The seed came from the OS, because neither `--gk-seed` nor a script gave one.
    seed_entropy: bool = false,
    note: [note_capacity]u8 = undefined,
    note_len: usize = 0,

    /// Initialises in place: `ctx.app` points back at the App, so it must not move afterwards.
    pub fn init(app: *App, gpa: std.mem.Allocator, seed: u64, dt: f32) void {
        app.* = .{ .gpa = gpa, .ctx = .{ .app = app, .seed = seed, .dt = dt } };
    }

    /// Frees plugin state. `Loop` runs the plugins' `deinit` hooks first.
    pub fn deinit(app: *App) void {
        for (app.plugins()) |*entry| if (entry.bytes.len != 0) app.gpa.rawFree(entry.bytes, entry.alignment, @returnAddress());
        app.count = 0;
    }

    pub fn plugins(app: *App) []Entry {
        return app.entries[0..app.count];
    }

    /// One line naming the held failure: `tick hook of game failed: Boom`. Empty when nothing is held.
    pub fn failureText(app: *const App) []const u8 {
        return app.note[0..app.note_len];
    }

    /// Adds a plugin: a struct type, or a function `fn (*App) !void` that adds others. Order is the call order.
    pub fn add(app: *App, comptime plugin: anytype) !void {
        const T = @TypeOf(plugin);
        if (T == type) return app.addPlugin(plugin);
        if (@typeInfo(T) == .@"fn") return plugin(app);
        @compileError("engine: add takes a plugin struct or a function fn (*App) !void, found " ++ @typeName(T));
    }

    fn addPlugin(app: *App, comptime P: type) !void {
        for (app.plugins()) |entry| if (entry.id == typeId(P)) return error.PluginAlreadyAdded;
        if (app.count == max_plugins) return error.TooManyPlugins;
        app.entries[app.count] = try app.makeEntry(P);
        app.count += 1;
    }

    /// Puts plugin `New` where `Old` is, keeping the hook order: a game swaps one default (`engine.render`) for its own.
    /// Only before the plugins start, so it belongs in the game's `plugins` function.
    pub fn replace(app: *App, comptime Old: type, comptime New: type) !void {
        for (app.plugins()) |entry| if (entry.id == typeId(New)) return error.PluginAlreadyAdded;
        for (app.plugins()) |*entry| {
            if (entry.id != typeId(Old)) continue;
            if (entry.started) return error.PluginStarted;
            const made = try app.makeEntry(New);
            if (entry.bytes.len != 0) app.gpa.rawFree(entry.bytes, entry.alignment, @returnAddress());
            entry.* = made;
            return;
        }
        return error.PluginNotAdded;
    }

    fn makeEntry(app: *App, comptime P: type) !Entry {
        const S = StateOf(P);
        var bytes: []u8 = &.{};
        var state: ?*anyopaque = null;
        if (S != void and @sizeOf(S) == 0) {
            state = @ptrFromInt(@alignOf(S));
        } else if (S != void) {
            const alignment: std.mem.Alignment = .of(S);
            const raw = app.gpa.rawAlloc(@sizeOf(S), alignment, @returnAddress()) orelse return error.OutOfMemory;
            bytes = raw[0..@sizeOf(S)];
            const typed: *S = @ptrCast(@alignCast(raw));
            typed.* = .{};
            state = typed;
        }
        return .{
            .id = typeId(P),
            .name = pluginName(P),
            .state = state,
            .bytes = bytes,
            .alignment = .of(if (S == void) u8 else S),
            .transient = @hasDecl(P, "transient") and P.transient,
            .hooks = hooksOf(P),
        };
    }

    /// The state of plugin `P`, or null when it was not added.
    pub fn get(app: *App, comptime P: type) ?*StateOf(P) {
        const S = StateOf(P);
        if (S == void) @compileError("engine: plugin " ++ pluginName(P) ++ " has no State");
        const id = typeId(P);
        for (app.plugins()) |entry| if (entry.id == id) return @ptrCast(@alignCast(entry.state.?));
        return null;
    }

    /// Logs a failed hook with its name, in the console and in the crash report's log lines. Long names are cut so
    /// the hook, the plugin and the error always print.
    pub fn report(app: *App, hook: Hook, who: [:0]const u8, err: anyerror) void {
        _ = app;
        if (builtin.is_test and quiet_in_tests) return;
        var inner: [note_capacity]u8 = undefined;
        var line: [note_capacity + 16]u8 = undefined;
        const text = std.fmt.bufPrint(&line, "engine: {s}", .{failureLine(&inner, hook, who, err)}) catch "engine: hook failed";
        host.crash.log(text);
        host.sdl.SDL_Log("%.*s", @as(c_int, @intCast(text.len)), text.ptr);
    }

    /// Whether a failure now is held rather than ending the run: somebody is there to look and resume, which is live
    /// agent control with no script driving the run. Decided at failure time, because a live `run` starts a script
    /// after the launch.
    fn shouldHold(app: *const App) bool {
        const hc = app.ctx.host orelse return app.pause_on_error;
        return hc.agent.listening() and !hc.agent.has_script;
    }

    /// The error rule for the running hooks (`tick`, `frame`, `draw`, `present`, `event`). A failure is logged with
    /// its hook name. Under live agent control with no script the first one is kept in `failure`, the run is held
    /// and the agent's pause state is set, so `gk-ctl resume` clears it. A live `gk-ctl run` script fails with the
    /// failure text instead (the reply is `ok:false`) and the game goes on. Any other time the error ends the run.
    pub fn check(app: *App, hook: Hook, who: [:0]const u8, result: anyerror!void) !void {
        return app.checkAs(hook, who, null, result);
    }

    /// `check` for plugin `id` (an `Entry.id`; null for the game).
    pub fn checkAs(app: *App, hook: Hook, who: [:0]const u8, id: ?*const anyopaque, result: anyerror!void) !void {
        result catch |err| {
            if (app.shouldHold()) {
                if (app.failure != null) return;
                app.report(hook, who, err);
                app.hold(hook, who, id, err);
                return;
            }
            app.report(hook, who, err);
            if (app.ctx.host) |hc| if (hc.agent.script_live) {
                var buf: [note_capacity]u8 = undefined;
                _ = hc.agent.failLiveScript(failureLine(&buf, hook, who, err));
                return;
            };
            return err;
        };
    }

    /// The error rule for `start` and `ready`: log, then fail the launch.
    pub fn require(app: *App, hook: Hook, who: [:0]const u8, result: anyerror!void) !void {
        result catch |err| {
            app.report(hook, who, err);
            return err;
        };
    }

    fn hold(app: *App, hook: Hook, who: [:0]const u8, id: ?*const anyopaque, err: anyerror) void {
        app.failure = .{ .hook = hook, .who = who, .err = err, .id = id };
        app.note_len = failureLine(&app.note, hook, who, err).len;
        const hc = app.ctx.host orelse return;
        hc.agent.holdRun(app.failureText());
        // The agent's own pause state: ticks stop, `hello` says paused, `gk-ctl resume` resumes.
        const time = hc.agent.liveTime() orelse return;
        if (time.paused) {
            // A failure inside a stepped tick: that tick did not complete, and the step ends.
            if (hook == .tick) time.stepped_ticks -%= 1;
            time.interruptStep();
        } else time.setPaused(true);
    }

    /// Clears a held failure so ticking resumes with the state as it is. The Loop calls it when `gk-ctl resume` has
    /// cleared the agent's pause; tests call it directly.
    pub fn resumeRun(app: *App) void {
        app.failure = null;
        app.note_len = 0;
        if (app.ctx.host) |hc| hc.agent.unhold();
    }
};

const note_capacity = 192;

fn failureLine(buf: []u8, hook: Hook, who: []const u8, err: anyerror) []const u8 {
    return std.fmt.bufPrint(buf, "{s} hook of {s:.64} failed: {s:.64}", .{ @tagName(hook), who, @errorName(err) }) catch buf[0..0];
}

fn typeId(comptime T: type) *const anyopaque {
    return &struct {
        const tag = T;
        var unique: u8 = 0;
    }.unique;
}

fn hooksOf(comptime P: type) Hooks {
    return .{
        .start = lifecycle(P, .start),
        .ready = lifecycle(P, .ready),
        .tick = lifecycle(P, .tick),
        .frame = lifecycle(P, .frame),
        .deinit = lifecycle(P, .deinit),
        .draw = drawHook(P, .draw),
        .present = drawHook(P, .present),
        .event = eventHook(P),
    };
}

/// Calls a plugin hook: `(state, args...)` when the plugin has a `State`, `(args...)` otherwise.
fn callHook(comptime P: type, comptime f: anytype, state: ?*anyopaque, args: anytype) anyerror!void {
    const S = StateOf(P);
    const full = if (S == void) args else .{@as(*S, @ptrCast(@alignCast(state.?)))} ++ args;
    if (@typeInfo(@typeInfo(@TypeOf(f)).@"fn".return_type.?) == .error_union) {
        try @call(.auto, f, full);
    } else {
        @call(.auto, f, full);
    }
}

fn lifecycle(comptime P: type, comptime hook: Hook) ?LifecycleFn {
    if (!@hasDecl(P, @tagName(hook))) return null;
    return &struct {
        fn run(app: *App, state: ?*anyopaque) anyerror!void {
            const zone = host.profiler.zone("engine." ++ @tagName(hook) ++ "." ++ pluginName(P));
            defer zone.end();
            try callHook(P, @field(P, @tagName(hook)), state, .{&app.ctx});
        }
    }.run;
}

fn drawHook(comptime P: type, comptime hook: Hook) ?DrawFn {
    if (!@hasDecl(P, @tagName(hook))) return null;
    return &struct {
        fn run(f: *Frame, state: ?*anyopaque) anyerror!void {
            const zone = host.profiler.zone("engine." ++ @tagName(hook) ++ "." ++ pluginName(P));
            defer zone.end();
            try callHook(P, @field(P, @tagName(hook)), state, .{f});
        }
    }.run;
}

fn eventHook(comptime P: type) ?EventFn {
    if (!@hasDecl(P, "event")) return null;
    return &struct {
        fn run(app: *App, state: ?*anyopaque, ev: Event) anyerror!void {
            const zone = host.profiler.zone("engine.event." ++ pluginName(P));
            defer zone.end();
            try callHook(P, P.event, state, .{ &app.ctx, ev });
        }
    }.run;
}

const testing = std.testing;

const Counter = struct {
    pub const name = "counter";
    pub const State = struct { ticks: u32 = 0, started: bool = false, order: u8 = 0 };
    pub fn start(s: *State, _: *Ctx) !void {
        s.started = true;
    }
    pub fn tick(s: *State, _: *Ctx) !void {
        s.ticks += 1;
    }
};
const Stateless = struct {
    pub fn tick(ctx: *Ctx) void {
        _ = ctx;
    }
};
fn addBoth(app: *App) !void {
    try app.add(Counter);
    try app.add(Stateless);
}

test "engine plugins: add runs functions, keeps order and refuses duplicates" {
    var app: App = undefined;
    app.init(testing.allocator, 1, 1.0 / 30.0);
    defer app.deinit();
    try app.add(addBoth);
    try testing.expectEqual(@as(usize, 2), app.count);
    try testing.expectEqualStrings("counter", app.entries[0].name);
    try testing.expectEqual(error.PluginAlreadyAdded, app.add(Counter));
    try testing.expect(app.get(Counter) != null);
    try testing.expect(app.entries[1].state == null);
    const entry = app.entries[0];
    try entry.hooks.start.?(&app, entry.state);
    try entry.hooks.tick.?(&app, entry.state);
    try testing.expectEqual(@as(u32, 1), app.ctx.get(Counter).ticks);
    try testing.expect(app.ctx.get(Counter).started);
    try app.entries[1].hooks.tick.?(&app, null);
}

test "engine ctx: streams are seeded by name and run seed" {
    var app: App = undefined;
    app.init(testing.allocator, 42, 0.1);
    defer app.deinit();
    var a = app.ctx.rng(.combat);
    var b = app.ctx.rng(.combat);
    var c = app.ctx.rng(.loot);
    try testing.expectEqual(a.next(), b.next());
    try testing.expect(a.next() != c.next());
}

test "engine check: pauses in dev mode and returns the error otherwise" {
    quiet_in_tests = true;
    defer quiet_in_tests = false;
    var app: App = undefined;
    app.init(testing.allocator, 0, 0.1);
    defer app.deinit();
    app.pause_on_error = true;
    try app.check(.tick, "game", error.Boom);
    try testing.expectEqual(error.Boom, app.failure.?.err);
    app.resumeRun();
    try testing.expect(app.failure == null);
    app.pause_on_error = false;
    try testing.expectError(error.Boom, app.check(.tick, "game", error.Boom));
    try testing.expect(app.failure == null);
}

test "engine check: a long name is cut and the hook and the error still print" {
    quiet_in_tests = true;
    defer quiet_in_tests = false;
    var app: App = undefined;
    app.init(testing.allocator, 0, 0.1);
    defer app.deinit();
    app.pause_on_error = true;
    const who: [:0]const u8 = "pppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppppp";
    try app.check(.draw, who, error.OutOfMemory);
    const text = app.failureText();
    try testing.expect(std.mem.startsWith(u8, text, "draw hook of "));
    try testing.expect(std.mem.endsWith(u8, text, "failed: OutOfMemory"));
}

test "engine plugins: replace keeps the position and refuses a missing or duplicate plugin" {
    var app: App = undefined;
    app.init(testing.allocator, 1, 0.1);
    defer app.deinit();
    try app.add(Stateless);
    try app.add(Counter);
    try app.replace(Stateless, Replacement);
    try testing.expectEqualStrings("replacement", app.entries[0].name);
    try testing.expectEqualStrings("counter", app.entries[1].name);
    try testing.expectError(error.PluginNotAdded, app.replace(Stateless, Third));
    try testing.expectError(error.PluginAlreadyAdded, app.replace(Counter, Replacement));
}

const Third = struct {
    pub const name = "third";
};

const Replacement = struct {
    pub const name = "replacement";
    pub const State = struct { n: u32 = 0 };
};
