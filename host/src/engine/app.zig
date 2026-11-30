//! The engine App: the plugin registry, the plugin state and the per-run context. It is not generic over the game:
//! the game's World lives in `Loop(Game)`, and plugins reach engine state through `Ctx`.
//!
//! A plugin is a struct with an optional `pub const State` and optional hooks, or a function `fn (*App) !void` that adds
//! other plugins. Hooks run in the order plugins were added, then the game's. There is no scheduler and no query
//! injection: every call is visible in the order it was registered.
const std = @import("std");
const host = @import("../../root.zig");
const Rng = @import("gk_rng").Rng;
const fnv64 = @import("gk_hash").fnv64;
const Frame = @import("frame.zig").Frame;

pub const Event = host.app.Event;
pub const max_plugins = 32;

/// The hook names, in the order one run reaches them: `start`, `ready` once; `tick`, `frame`, `draw`, `present` and
/// `event` while running; `deinit` once.
pub const Hook = enum { start, ready, tick, frame, draw, present, event, deinit };

/// Why ticking is paused: the hook that failed, the plugin or game that owned it, and the error.
pub const Failure = struct { hook: Hook, who: [:0]const u8, err: anyerror };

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

    /// A generator for the named stream, seeded from the run seed: the same seed and name always give the same
    /// sequence, and different names give independent sequences. Keep the result in the World, which is where
    /// its state belongs.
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
    /// Set while a hook failure pauses the run (dev builds); see `check`.
    failure: ?Failure = null,
    /// Pause on a hook failure instead of ending the run. Dev builds pause; release builds end.
    pause_on_error: bool = host.devtools.enabled,
    quit_requested: bool = false,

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

    /// Adds a plugin: a struct type, or a function `fn (*App) !void` that adds others. Order is the call order.
    pub fn add(app: *App, comptime plugin: anytype) !void {
        const T = @TypeOf(plugin);
        if (T == type) return app.addPlugin(plugin);
        if (@typeInfo(T) == .@"fn") return plugin(app);
        @compileError("engine: add takes a plugin struct or a function fn (*App) !void, found " ++ @typeName(T));
    }

    fn addPlugin(app: *App, comptime P: type) !void {
        const id = typeId(P);
        for (app.plugins()) |entry| if (entry.id == id) return error.PluginAlreadyAdded;
        if (app.count == max_plugins) return error.TooManyPlugins;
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
        app.entries[app.count] = .{
            .id = id,
            .name = pluginName(P),
            .state = state,
            .bytes = bytes,
            .alignment = .of(if (S == void) u8 else S),
            .transient = @hasDecl(P, "transient") and P.transient,
            .hooks = hooksOf(P),
        };
        app.count += 1;
    }

    /// The state of plugin `P`, or null when it was not added.
    pub fn get(app: *App, comptime P: type) ?*StateOf(P) {
        const S = StateOf(P);
        if (S == void) @compileError("engine: plugin " ++ pluginName(P) ++ " has no State");
        const id = typeId(P);
        for (app.plugins()) |entry| if (entry.id == id) return @ptrCast(@alignCast(entry.state.?));
        return null;
    }

    /// Logs a failed hook with its name, in the console and in the crash report's log lines.
    pub fn report(app: *App, hook: Hook, who: [:0]const u8, err: anyerror) void {
        _ = app;
        var line: [160]u8 = undefined;
        const text = std.fmt.bufPrint(&line, "engine: {s} hook of {s} failed: {s}", .{ @tagName(hook), who, @errorName(err) }) catch "engine: hook failed";
        host.crash.log(text);
        host.sdl.SDL_Log("%.*s", @as(c_int, @intCast(text.len)), text.ptr);
    }

    /// The error rule for the running hooks (`tick`, `frame`, `draw`, `present`, `event`). A failure is logged with its
    /// hook name. With `pause_on_error` it is kept in `failure` and ticking pauses; otherwise the error ends the app.
    pub fn check(app: *App, hook: Hook, who: [:0]const u8, result: anyerror!void) !void {
        result catch |err| {
            app.report(hook, who, err);
            if (!app.pause_on_error) return err;
            if (app.failure == null) app.failure = .{ .hook = hook, .who = who, .err = err };
        };
    }

    /// The error rule for `start` and `ready`: log, then fail the launch.
    pub fn require(app: *App, hook: Hook, who: [:0]const u8, result: anyerror!void) !void {
        result catch |err| {
            app.report(hook, who, err);
            return err;
        };
    }

    /// Clears a pause so ticking resumes with the state as it is (`gk-ctl call resume`).
    pub fn resumeRun(app: *App) void {
        app.failure = null;
    }
};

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
