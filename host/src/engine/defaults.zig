//! The default engine plugins, each wrapping a host subsystem through its existing API: `render`, `ui`, `audio`,
//! `assets`, `devtools`, `agent` and `profiler`. Add them with `try app.add(engine.defaults)`, or pick some.
const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const App = @import("app.zig").App;
const Ctx = @import("app.zig").Ctx;
const Frame = @import("frame.zig").Frame;

pub const render = @import("render.zig");
pub const ui = @import("ui.zig");

/// Adds every default plugin in the order they depend on each other: render binds the frame buffers first, ui and
/// the profiler overlay add to them, and the agent registers its commands once the others exist.
pub fn defaults(app: *App) !void {
    try app.add(render);
    try app.add(ui);
    try app.add(audio);
    try app.add(assets);
    try app.add(devtools);
    try app.add(agent);
    try app.add(profiler);
}

/// The audio mixer, opened by the game: `try ctx.get(engine.audio).open(.{ .clips = 8, .voices = 16 })`. A game that
/// never opens it never touches the audio device. The mixer closes at shutdown.
pub const audio = struct {
    pub const name = "audio";
    pub const transient = true;
    pub const State = struct {
        mixer: ?*host.audio.Mixer = null,

        pub fn open(s: *State, options: host.audio.Options) !*host.audio.Mixer {
            std.debug.assert(s.mixer == null);
            s.mixer = try host.audio.Mixer.init(std.heap.c_allocator, options);
            return s.mixer.?;
        }
    };
    pub fn deinit(s: *State, _: *Ctx) void {
        if (s.mixer) |mixer| mixer.deinit();
        s.mixer = null;
    }
};

/// Baked asset reads through the root the host opened from `Config.asset_root`.
pub const assets = struct {
    pub const name = "assets";
    pub const State = struct {
        pub fn read(_: *State, a: std.mem.Allocator, path: []const u8) ![]u8 {
            return host.assets.read(a, path);
        }
        pub fn readInto(_: *State, path: []const u8, buf: []u8) !usize {
            return host.assets.readInto(path, buf);
        }
        pub fn size(_: *State, path: []const u8) !usize {
            return host.assets.size(path);
        }
        pub fn exists(_: *State, path: []const u8) bool {
            return host.assets.exists(path);
        }
    };
};

/// The dev tools (settings registry, overlay, console, overrides file). `start` makes the registry, so a game's
/// `start` registers its settings (`host.tune.register(&ctx.get(engine.devtools).dev, ...)`) and `ready` attaches.
/// Without `-Dagent-control` the plugin is empty.
pub const devtools = struct {
    pub const name = "devtools";
    pub const transient = true;
    pub const State = struct {
        dev: host.devtools.Dev = .{},
        initialised: bool = false,
    };

    pub fn start(s: *State, ctx: *Ctx) !void {
        if (!host.devtools.enabled) return;
        if (ctx.host == null) return;
        try s.dev.init(ctx.app.gpa, .{});
        s.initialised = true;
    }

    pub fn ready(s: *State, ctx: *Ctx) !void {
        if (!host.devtools.enabled) return;
        const hc = ctx.host orelse return;
        try s.dev.attach(hc);
    }

    /// The host detaches an attached instance at shutdown before the game quits; both calls are safe to repeat.
    pub fn deinit(s: *State, ctx: *Ctx) void {
        if (!host.devtools.enabled or !s.initialised) return;
        if (ctx.host) |hc| s.dev.detach(hc);
        s.dev.deinit();
        s.initialised = false;
    }
};

/// Agent control: registers `resume` (clears a paused failure) and the `engine` query (ticks, seed, failure) next
/// to the game's own commands.
pub const agent = struct {
    pub const name = "agent";
    pub const State = struct {};

    pub fn start(_: *State, ctx: *Ctx) !void {
        const hc = ctx.host orelse return;
        try hc.agent.register("resume", ctx.app, resumeRun);
        try hc.agent.registerQuery("engine", ctx.app, query);
    }

    fn resumeRun(userdata: ?*anyopaque, _: []const u8) !void {
        const app: *App = @ptrCast(@alignCast(userdata));
        app.resumeRun();
    }

    fn query(userdata: ?*anyopaque, w: *std.Io.Writer) !void {
        const app: *App = @ptrCast(@alignCast(userdata));
        try w.print("{{\"ticks\":{d},\"seed\":{d},\"paused\":{}", .{ app.ctx.ticks, app.ctx.seed, app.failure != null });
        if (app.failure) |failure| {
            try w.print(",\"failure\":{{\"hook\":\"{s}\",\"plugin\":\"{s}\",\"error\":\"{s}\"}}", .{ @tagName(failure.hook), failure.who, @errorName(failure.err) });
        }
        try w.writeAll("}");
    }
};

/// The profiler: the per-hook zones are the App's own (`engine.<hook>.<plugin>`); this plugin plots tick count and
/// draws the overlay (`Config.profiler_key`, `gk-ctl profile show`) over everything else.
pub const profiler = struct {
    pub const name = "profiler";
    pub const State = struct {};

    pub fn frame(_: *State, ctx: *Ctx) !void {
        host.profiler.plot("engine.ticks", ctx.ticks);
    }

    pub fn draw(_: *State, f: *Frame) !void {
        try f.above.pushAll(host.profiler.overlay(8, 8, 2));
    }
};
