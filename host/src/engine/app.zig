//! The engine App: the plugin registry, the plugin state and the host handles. It is not generic over the game: the
//! game's World lives in `Loop(Game)`, and every hook receives the one core context, `gabkit.world.Ctx`. A plugin
//! reaches the App through `appOf(ctx)`, the host context through `hostOf(ctx)` and another plugin's state through
//! `ctx.get(Plugin)`, all by the Ctx's `ext` (the App's `Ext`, filled by the Loop).
//!
//! A plugin is a struct with an optional `pub const State` and optional hooks, or a function `fn (*App) !void` that adds
//! other plugins. Hooks run in the order plugins were added, then the game's. There is no scheduler and no query
//! injection: every call is visible in the order it was registered. `after_event` is the one hook that runs after the
//! game's `event`, with the plugins in reverse order, so a plugin can act on what the game just did.
const std = @import("std");
const builtin = @import("builtin");
const host = @import("../../root.zig");
const gk_world = @import("gk_world");
const Frame = @import("frame.zig").Frame;
const hostlog = @import("../log.zig");

pub const Event = host.app.Event;

/// Tests that expect a failure set this so a passing run prints nothing (`zig build` shows stderr as a failed command).
pub var quiet_in_tests = false;
pub const max_plugins = 32;

/// The hook names, in the order one run reaches them: `start`, `ready` once; `tick`, `frame`, `draw`, `present`, `event`
/// and `after_event` while running; `deinit` once. `restored` is the game's, after a World image was put back.
pub const Hook = enum { start, ready, tick, frame, draw, present, event, deinit, after_event, restored };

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

/// The core context (`gabkit.world.Ctx`): the same type a plain headless run gives the game's functions.
pub const Ctx = gk_world.Ctx;

/// The App behind a Ctx the Loop made. A Ctx without the engine's `ext` (a plain gk_world headless run) is a bug here.
pub fn appOf(ctx: *const Ctx) *App {
    return ctx.get(App) orelse @panic("engine: this Ctx has no engine App (is it from a plain gk_world headless run?)");
}

/// The host context (window, device, input, agent), or null when the App runs without a window (tests, simulations);
/// plugins that need it do nothing then.
pub fn hostOf(ctx: *const Ctx) ?*host.app.Context {
    return ctx.get(host.app.Context);
}

/// The arguments left after the host took its `--gk-*` flags (empty without a window, and in a plain gk_world run).
pub fn args(ctx: *const Ctx) []const [*c]u8 {
    const app = ctx.get(App) orelse return &.{};
    return app.args;
}

/// Ends the run at the next frame boundary. Does nothing in a plain gk_world run (no App behind the Ctx).
pub fn quit(ctx: *const Ctx) void {
    const app = ctx.get(App) orelse return;
    app.quit();
}

const Hooks = struct {
    start: ?LifecycleFn = null,
    ready: ?LifecycleFn = null,
    tick: ?LifecycleFn = null,
    frame: ?LifecycleFn = null,
    deinit: ?LifecycleFn = null,
    draw: ?DrawFn = null,
    present: ?DrawFn = null,
    event: ?EventFn = null,
    after_event: ?EventFn = null,
};
const LifecycleFn = *const fn (*Ctx, ?*anyopaque) anyerror!void;
const DrawFn = *const fn (*Frame, ?*anyopaque) anyerror!void;
const EventFn = *const fn (*Ctx, ?*anyopaque, Event) anyerror!void;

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
    /// The host context; null when stepping without a window.
    host: ?*host.app.Context = null,
    /// Arguments left after the host took its `--gk-*` flags.
    args: []const [*c]u8 = &.{},
    /// `Config.render`, which the Loop copies in at setup: what `engine.render` gives `Drawer.init`.
    render_options: host.gpu.Options = .{},
    /// What `ctx.get` reaches: the Loop passes `&app.ext` to the core App as the Ctx's `ext`.
    ext: gk_world.Ext = undefined,
    /// Mirrors of the core App's tick count and seed, kept by the Loop for the agent's `engine` query, which has no Ctx.
    ticks: u64 = 0,
    seed: u64 = 0,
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
    /// The run is under the `zig build dev` watcher (live restarts, `gk-ctl fresh`, F5), known before any `start`. A game
    /// that keeps saves skips them then: the watcher's image and a fresh World are what the run must start from.
    live: bool = false,
    /// A logged event is being replayed (rewind history, D1). Plugins that act on the outside world (audio, saves)
    /// do nothing for it: the event already happened once.
    past: bool = false,
    /// Points at the history's "the World is held at the cursor" flag; null when history is off. Read with
    /// `inHistory`. A live lifecycle event arriving then is real (audio and trims act on it), but the World is the
    /// past, so nothing saves it.
    history_held: ?*const bool = null,
    /// A `tick`, `frame`, `event` or `after_event` hook failed (held or not): the World may be half-mutated, and a
    /// save would keep that. Never cleared; the saves plugin refuses to write once it is set.
    aborted: bool = false,
    /// `--gk-restore` gave the start state (a live restart or repro image): like a driven run, nothing is saved.
    restored: bool = false,
    /// `Config.org` and the app name (`Config.app_name` or the title), which the Loop copies in at setup; the per-user
    /// data directory is named by them.
    org: [:0]const u8 = "GabKit",
    app_name: [:0]const u8 = "",
    /// Writes the rewind history's `get engine` object (D1); set by the Loop when history is on.
    history_query: ?HistoryQuery = null,
    note: [note_capacity]u8 = undefined,
    note_len: usize = 0,

    /// Initialises in place: `ext` points back at the App, so it must not move afterwards.
    pub fn init(app: *App, gpa: std.mem.Allocator) void {
        app.* = .{ .gpa = gpa };
        app.ext = .{ .ptr = app, .get = extGet };
    }

    /// A Ctx on this App for code that has no core App behind it (unit tests of hooks).
    pub fn testCtx(app: *App) Ctx {
        return .{ .seed = app.seed, .ext = &app.ext };
    }

    /// Whether the World is held in the past at the history's cursor (dev builds with history on).
    pub fn inHistory(app: *const App) bool {
        return if (app.history_held) |held| held.* else false;
    }

    /// Ends the run at the next frame boundary.
    pub fn quit(app: *App) void {
        if (app.host) |h| h.stop = true;
        app.quit_requested = true;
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
        hostlog.line(.warn, "%.*s", .{ @as(c_int, @intCast(text.len)), text.ptr });
    }

    /// Whether a failure now is held rather than ending the run: somebody is there to look and resume, which is live
    /// agent control with no script driving the run. Decided at failure time, because a live `run` starts a script
    /// after the launch.
    pub fn shouldHold(app: *const App) bool {
        const hc = app.host orelse return app.pause_on_error;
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
            if (hook == .tick or hook == .frame or hook == .event or hook == .after_event or hook == .restored) app.aborted = true;
            if (app.shouldHold()) {
                if (app.failure != null) return;
                app.report(hook, who, err);
                app.hold(hook, who, id, err);
                return;
            }
            app.report(hook, who, err);
            if (app.host) |hc| if (hc.agent.script_live) {
                var buf: [note_capacity]u8 = undefined;
                if (hc.agent.failLiveScript(failureLine(&buf, hook, who, err))) return;
                // The script already failed this frame and its reply is pending: nothing drives the run now, so hold.
                if (hc.agent.listening()) {
                    if (app.failure == null) app.hold(hook, who, id, err);
                    return;
                }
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
        const hc = app.host orelse return;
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
        if (app.host) |hc| hc.agent.unhold();
    }
};

pub const HistoryQuery = struct {
    userdata: *anyopaque,
    write: *const fn (userdata: *anyopaque, w: *std.Io.Writer) anyerror!void,
};

const note_capacity = 192;

fn failureLine(buf: []u8, hook: Hook, who: []const u8, err: anyerror) []const u8 {
    return std.fmt.bufPrint(buf, "{s} hook of {s:.64} failed: {s:.64}", .{ @tagName(hook), who, hostlog.errorText(err) }) catch buf[0..0];
}

const typeId = gk_world.typeId;

/// The `Ext.get` of the App: the App itself, the host context (null without a window) and a plugin's state by its
/// plugin type (null for a stateless plugin or one that was not added).
fn extGet(ptr: *anyopaque, id: gk_world.TypeId) ?*anyopaque {
    const app: *App = @ptrCast(@alignCast(ptr));
    if (id == typeId(App)) return app;
    if (id == typeId(host.app.Context)) return app.host;
    for (app.plugins()) |entry| if (entry.id == id) return entry.state;
    return null;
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
        .event = eventHook(P, "event"),
        .after_event = eventHook(P, "after_event"),
    };
}

/// Calls a plugin hook: `(state, args...)` when the plugin has a `State`, `(args...)` otherwise.
fn callHook(comptime P: type, comptime f: anytype, state: ?*anyopaque, call_args: anytype) anyerror!void {
    const S = StateOf(P);
    const full = if (S == void) call_args else .{@as(*S, @ptrCast(@alignCast(state.?)))} ++ call_args;
    if (@typeInfo(@typeInfo(@TypeOf(f)).@"fn".return_type.?) == .error_union) {
        try @call(.auto, f, full);
    } else {
        @call(.auto, f, full);
    }
}

fn lifecycle(comptime P: type, comptime hook: Hook) ?LifecycleFn {
    if (!@hasDecl(P, @tagName(hook))) return null;
    return &struct {
        fn run(ctx: *Ctx, state: ?*anyopaque) anyerror!void {
            const zone = host.profiler.zone("engine." ++ @tagName(hook) ++ "." ++ pluginName(P));
            defer zone.end();
            try callHook(P, @field(P, @tagName(hook)), state, .{ctx});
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

fn eventHook(comptime P: type, comptime hook: []const u8) ?EventFn {
    if (!@hasDecl(P, hook)) return null;
    return &struct {
        fn run(ctx: *Ctx, state: ?*anyopaque, ev: Event) anyerror!void {
            const zone = host.profiler.zone("engine." ++ hook ++ "." ++ pluginName(P));
            defer zone.end();
            try callHook(P, @field(P, hook), state, .{ ctx, ev });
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
    app.init(testing.allocator);
    defer app.deinit();
    try app.add(addBoth);
    try testing.expectEqual(@as(usize, 2), app.count);
    try testing.expectEqualStrings("counter", app.entries[0].name);
    try testing.expectEqual(error.PluginAlreadyAdded, app.add(Counter));
    try testing.expect(app.get(Counter) != null);
    try testing.expect(app.entries[1].state == null);
    const entry = app.entries[0];
    var ctx = app.testCtx();
    try entry.hooks.start.?(&ctx, entry.state);
    try entry.hooks.tick.?(&ctx, entry.state);
    try testing.expectEqual(@as(u32, 1), ctx.get(Counter).?.ticks);
    try testing.expect(ctx.get(Counter).?.started);
    try app.entries[1].hooks.tick.?(&ctx, null);
}

test "engine ctx: one core Ctx, plugin state by get, the App and no host without a window" {
    var app: App = undefined;
    app.init(testing.allocator);
    defer app.deinit();
    try app.add(Counter);
    try app.add(Stateless);
    var ctx = app.testCtx();
    try testing.expect(ctx.get(Counter) == app.get(Counter).?);
    try testing.expect(ctx.get(Stateless) == null);
    try testing.expect(ctx.get(Third) == null);
    try testing.expect(appOf(&ctx) == &app);
    try testing.expect(hostOf(&ctx) == null);
    quit(&ctx);
    try testing.expect(app.quit_requested);
    // Streams are the core's: seeded by name and run seed.
    ctx.seed = 42;
    var a = ctx.rng(.combat);
    var b = ctx.rng(.combat);
    var c = ctx.rng(.loot);
    try testing.expectEqual(a.next(), b.next());
    try testing.expect(a.next() != c.next());
    // A plain Ctx has no extension.
    const plain: Ctx = .{ .seed = 1 };
    try testing.expect(plain.get(Counter) == null);
}

test "engine check: pauses in dev mode and returns the error otherwise" {
    quiet_in_tests = true;
    defer quiet_in_tests = false;
    var app: App = undefined;
    app.init(testing.allocator);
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
    app.init(testing.allocator);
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
    app.init(testing.allocator);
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
