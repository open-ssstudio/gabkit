//! The default engine plugins, each wrapping a host subsystem through its existing API: `render`, `ui`, `audio`,
//! `assets`, `devtools`, `agent`, `profiler` and `saves`. Add them with `try app.add(engine.defaults)`, or pick some.
const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const App = @import("app.zig").App;
const Ctx = @import("app.zig").Ctx;
const appOf = @import("app.zig").appOf;
const hostOf = @import("app.zig").hostOf;
const Frame = @import("frame.zig").Frame;

pub const render = @import("render.zig");
pub const ui = @import("ui.zig");
pub const thermal = @import("thermal.zig");
pub const saves = @import("saves.zig");
const hostlog = @import("../log.zig");

/// Adds every default plugin. The order is the hook order; the Loop binds the frame's storage before any `draw`, so
/// nothing depends on `render` coming first. A game swaps one with `app.replace(engine.render, Mine)` after this.
pub fn defaults(app: *App) !void {
    try app.add(render);
    try app.add(ui);
    try app.add(audio);
    try app.add(assets);
    try app.add(devtools);
    try app.add(agent);
    try app.add(profiler);
    try app.add(saves);
}

/// The audio mixer, opened by the game: `try ctx.get(engine.audio).?.open(.{ .clips = 8, .voices = 16 })`. A game that
/// never opens it never touches the audio device. The mixer closes at shutdown (this plugin has no `start`, and its
/// `deinit` still runs). Allocations go through a counting view tagged "audio".
///
/// Lifecycle: on `background` the mixer pauses (`pause_in_background`) and on `foreground` it resumes, but only when it
/// was running at the background and this plugin paused it: a mixer the game paused itself, in its own `event` or
/// earlier, stays the game's. `low_memory` frees finished streams (`reclaim_on_low_memory`). Replays and rewind history
/// (`App.past`) never touch the mixer. A game that pauses itself in its own handler needs no change.
pub const audio = struct {
    pub const name = "audio";
    pub const transient = true;
    pub const State = struct {
        counting: host.profiler.CountingAllocator = .{ .backing = std.heap.c_allocator, .tag = "audio" },
        mixer: ?*host.audio.Mixer = null,
        pause_in_background: bool = true,
        reclaim_on_low_memory: bool = true,
        /// This plugin paused the mixer at the latest `background`.
        paused_by_us: bool = false,

        pub fn open(s: *State, options: host.audio.Options) !*host.audio.Mixer {
            std.debug.assert(s.mixer == null);
            s.mixer = try host.audio.Mixer.init(s.counting.allocator(), options);
            return s.mixer.?;
        }
    };

    /// Before the game's `event`: the foreground resume and the memory trim.
    pub fn event(s: *State, ctx: *Ctx, ev: host.app.Event) !void {
        if (appOf(ctx).past) return;
        const mixer = s.mixer orelse return;
        switch (ev) {
            .foreground => if (s.paused_by_us) {
                s.paused_by_us = false;
                mixer.@"resume"() catch |err| hostlog.line(.warn, "engine: the audio did not resume: %s", .{hostlog.errorText(err).ptr});
            },
            .low_memory => if (s.reclaim_on_low_memory) {
                _ = mixer.reclaimStreams();
            },
            else => {},
        }
    }

    /// After the game's `event`, so a game that paused the mixer in its own `background` handler is seen as having done so.
    pub fn after_event(s: *State, ctx: *Ctx, ev: host.app.Event) !void {
        if (ev != .background or !s.pause_in_background or appOf(ctx).past) return;
        const mixer = s.mixer orelse return;
        if (!mixer.isRunning()) return;
        s.paused_by_us = true;
        mixer.pause() catch |err| hostlog.line(.warn, "engine: the audio did not pause: %s", .{hostlog.errorText(err).ptr});
    }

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

const DevtoolsState = struct {
    dev: host.devtools.Dev = .{},
    initialised: bool = false,
};

/// The dev tools (settings registry, overlay, console, overrides file, and the red banner that shows a failed dev build's
/// first error along the bottom until the next good build: `Dev.buildBanner`, docs/dev-loop.md). `start` makes the registry, so a game's
/// `start` registers its settings (`host.tune.register(&ctx.get(engine.devtools).?.dev, ...)`) and `ready` attaches.
/// `draw` puts the dev overlay on top of the frame (`Frame.top`, composed after the UI and `above`, so it is last
/// whatever the plugin order); a game that still pushes `dev.frame(hc)` through `f.layer` is not drawn twice. Without
/// `-Dagent-control` the plugin is only its state: it has no hooks, so nothing runs. Headless (no window) it only keeps
/// the registry, so registering settings works and nothing attaches.
pub const devtools = if (host.devtools.enabled) struct {
    pub const name = "devtools";
    pub const transient = true;
    pub const State = DevtoolsState;

    pub fn start(s: *State, ctx: *Ctx) !void {
        try s.dev.init(appOf(ctx).gpa, .{});
        s.initialised = true;
    }

    pub fn ready(s: *State, ctx: *Ctx) !void {
        const hc = hostOf(ctx) orelse return;
        try s.dev.attach(hc);
    }

    /// The overlay layer, when the panel is open and painted; the host prepared its contents before the frame.
    pub fn draw(s: *State, f: *Frame) !void {
        const hc = hostOf(f.ctx) orelse return;
        if (!s.initialised) return;
        // Over the UI and under the dev panel. It is skipped, never failed, when the frame list has no room.
        if (s.dev.buildBanner(f.size)) |b| {
            if (f.above.buf.len - f.above.len >= b.bars.len + b.text.len) {
                try f.above.pushAll(b.bars);
                try f.above.pushAll(b.text);
            }
        }
        if (s.dev.frame(hc)) |layer| f.top = layer;
    }

    /// The host detaches an attached instance at shutdown before the game quits; both calls are safe to repeat.
    pub fn deinit(s: *State, ctx: *Ctx) void {
        if (!s.initialised) return;
        if (hostOf(ctx)) |hc| s.dev.detach(hc);
        s.dev.deinit();
        s.initialised = false;
    }
} else struct {
    pub const name = "devtools";
    pub const transient = true;
    pub const State = DevtoolsState;
};

/// Agent control: registers the `engine` query (ticks, seed, pause state and the held failure) next to the game's own
/// commands. A failed hook pauses through the agent's own pause state, so `gk-ctl resume` is the way out.
pub const agent = struct {
    pub const name = "agent";
    pub const State = struct {};

    pub fn start(_: *State, ctx: *Ctx) !void {
        const hc = hostOf(ctx) orelse return;
        try hc.agent.registerQuery("engine", appOf(ctx), query);
    }

    fn query(userdata: ?*anyopaque, w: *std.Io.Writer) !void {
        const app: *App = @ptrCast(@alignCast(userdata));
        const hc = app.host;
        const live_paused = if (hc) |h| if (h.agent.liveTime()) |t| t.paused else false else false;
        try w.print("{{\"ticks\":{d},\"seed\":{d},\"seed_source\":\"{s}\",\"paused\":{}", .{
            app.ticks,
            app.seed,
            if (app.seed_entropy) "entropy" else "given",
            live_paused or app.failure != null,
        });
        if (app.failure) |failure| {
            const Json = host.agent.protocol.Json;
            try w.print(",\"failure\":{{\"hook\":\"{s}\",\"plugin\":{f},\"error\":\"{s}\"}}", .{ @tagName(failure.hook), Json{ .s = failure.who }, hostlog.errorText(failure.err) });
        }
        // The rewind history (D1): {on, from, head, cursor, in_history}.
        if (app.history_query) |q| {
            try w.writeAll(",\"history\":");
            try q.write(q.userdata, w);
        } else if (comptime @import("history.zig").enabled) try w.writeAll(",\"history\":{\"on\":false}");
        try w.writeAll("}");
    }
};

/// The profiler: the per-hook zones are the App's own (`engine.<hook>.<plugin>`); this plugin plots tick count and
/// draws the overlay (`Config.profiler_key`, `gk-ctl profile show`) over the UI and under the dev overlay (`Frame.top`). While a hook failure is held
/// it also draws one line along the bottom naming the hook, the plugin and the error (profiler builds only).
pub const profiler = struct {
    pub const name = "profiler";
    pub const State = struct {
        note: host.profiler.Overlay = .{},
    };

    pub fn frame(_: *State, ctx: *Ctx) !void {
        host.profiler.plot("engine.ticks", ctx.ticks);
    }

    pub fn draw(s: *State, f: *Frame) !void {
        try f.above.pushAll(host.profiler.overlay(8, 8, 2));
        if (!host.profiler.enabled or appOf(f.ctx).failure == null) return;
        const scale = 2;
        const fit: usize = @intFromFloat(@max(0, (f.size[0] - 24) / (4 * scale)));
        const text = appOf(f.ctx).failureText();
        const shown = text[0..@min(text.len, fit)];
        const y = f.size[1] - 8 - (6 * scale + 4);
        s.note.len = 0;
        _ = s.note.text(12, y + 2, scale, shown, .{ .r = 255, .g = 255, .b = 255, .a = 255 });
        const w = @as(f32, @floatFromInt(shown.len)) * 4 * scale + 8;
        try f.above.push(.{ .solid = .{ .dst = .{ .x = 8, .y = y, .w = w, .h = 6 * scale + 4 }, .tint = .{ .r = 170, .g = 30, .b = 30, .a = 230 } } });
        try f.above.pushAll(s.note.quads[0..s.note.len]);
    }
};

/// Analytics (docs/analytics.md): pumps the game's `host.analytics.Analytics` once a frame and on `background`, keeps
/// the Crashlytics `gk_tick` key fresh (`host.firebase`), and registers the `analytics` agent query in builds with the
/// log sink. Opt-in, not in `defaults`: `try app.add(engine.analytics)`. The game owns the `Analytics` value.
pub const analytics = struct {
    pub const name = "analytics";
    pub const State = struct {};

    pub fn start(_: *State, ctx: *Ctx) !void {
        if (host.analytics.platform != .log) return;
        const hc = hostOf(ctx) orelse return;
        try hc.agent.registerQuery("analytics", null, host.analytics.query);
    }

    pub fn frame(_: *State, ctx: *Ctx) !void {
        host.analytics.pumpActive();
        if (host.firebase.enabled) host.firebase.updateKeys(appOf(ctx).ticks, sdl.SDL_GetTicks(), false);
    }

    pub fn event(_: *State, ctx: *Ctx, ev: host.app.Event) !void {
        if (ev != .background) return;
        host.analytics.pumpActive();
        if (host.firebase.enabled) host.firebase.updateKeys(appOf(ctx).ticks, sdl.SDL_GetTicks(), true);
    }
};
