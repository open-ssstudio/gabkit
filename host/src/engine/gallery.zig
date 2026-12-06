//! The gallery plugin: one looping scene at a time, a clock the developer can pause, scrub and step, and a still per scene.
//! The game owns the scenes (`State.add`); the plugin owns the clock, the keys, the `gallery.*` agent actions and the stills.
//! Dev builds only (`-Dagent-control`, like the dev tools): in any other build the plugin is `add` and nothing else, so a game
//! needs no guard. Reference: docs/dev-loop.md "Effect gallery" and docs/shot-gate.md "Gallery stills".
//!
//! A scene is a draw function of the clock, `draw(userdata, frame, t)`, which for a stateless effect (`particles.stateless.emit`,
//! `gpu.Bolt` with `.time = t`) is a pure function of `t`: a still at `t` is exact however the clock got there. A scene that keeps
//! state gives a `tick` too; the plugin then rebuilds it for any time by `init` and fixed steps, so its still is exact as well.
const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const Agent = host.agent.Agent;
const Json = host.agent.protocol.Json;
const app_mod = @import("app.zig");
const Ctx = app_mod.Ctx;
const appOf = app_mod.appOf;
const hostOf = app_mod.hostOf;
const Frame = @import("frame.zig").Frame;
const gk_world = @import("gk_world");
const world_agent = @import("world_agent.zig");
const hostlog = @import("../log.zig");
const Writer = std.Io.Writer;

/// The plugin does something only in a build with dev tools.
pub const enabled = host.devtools.enabled;

/// The length of one step of a scene's `tick`, and of one `gallery step`: 60 Hz.
pub const step_seconds: f64 = 1.0 / 60.0;
/// The most scenes one gallery holds.
pub const max_scenes = 64;
/// Where the clock of a scene with no `length` wraps, in seconds. A scene with a `tick` replays up to that many steps to reach the end.
pub const max_time: f64 = 600;

/// One scene, owned by the game. `name` and `userdata` must outlive the run.
pub const Scene = struct {
    /// What `gallery scene NAME` takes and the file name of its still (`NAME.png`): no `/`, `\` or `..`.
    name: []const u8,
    /// Seconds in one loop; the clock wraps at it. Zero (a looping effect that has no seam) wraps at `max_time`.
    length: f32 = 0,
    /// The time of the still that `gallery shots` and the shot gate take.
    still: f32 = 0,
    userdata: ?*anyopaque = null,
    /// Runs when the scene starts, and again whenever a scene with a `tick` has to go back to time 0. It may write the World.
    init: ?*const fn (userdata: ?*anyopaque, ctx: *Ctx) anyerror!void = null,
    /// For a scene that keeps state: runs once per fixed step (`step_seconds`) with the time at the start of the step.
    tick: ?*const fn (userdata: ?*anyopaque, ctx: *Ctx, t: f64) anyerror!void = null,
    /// Draws the scene at time `t` into the frame (`f.below`, `f.layer`, ...). Read the World with `f.readWorld`. Null: the game's own
    /// `draw` draws the scene.
    draw: ?*const fn (userdata: ?*anyopaque, f: *Frame, t: f64) anyerror!void = null,
};

pub const AddError = error{ TooManyScenes, DuplicateScene, BadScene };

fn validName(n: []const u8) bool {
    return n.len != 0 and std.mem.indexOfAny(u8, n, "/\\") == null and !std.mem.eql(u8, n, ".") and !std.mem.eql(u8, n, "..");
}

const Off = struct {
    pub const name = "gallery";
    pub const State = struct {
        /// Does nothing in a build without dev tools.
        pub fn add(_: *State, _: Scene) AddError!void {}
    };
};

const On = struct {
    pub const name = "gallery";
    /// The scenes are added again at every start.
    pub const transient = true;

    /// Changes asked for by an action, applied by the next `frame` hook (an action has no `Ctx`).
    const Want = struct {
        scene: ?usize = null,
        time: ?f64 = null,
        paused: ?bool = null,
        step: i32 = 0,
        hud: ?bool = null,
        /// The next frame draws no HUD (a shot is coming).
        quiet: bool = false,
    };

    const Phase = enum { first, away, again, compare };
    const path_bytes = 1024;

    /// A `gallery shots` run: every scene is shown at its still time and shot, shown at another time, then shown at the still
    /// time again and shot a second time. The two files must be identical.
    const Job = struct {
        active: bool = false,
        phase: Phase = .first,
        index: usize = 0,
        dir: [256]u8 = undefined,
        dir_len: usize = 0,
        a: [path_bytes + 1]u8 = undefined,
        a_len: usize = 0,
        b: [path_bytes + 1]u8 = undefined,
        b_len: usize = 0,
        back: struct { scene: usize = 0, t: f64 = 0, paused: bool = false } = .{},
    };

    const Report = struct { ran: bool = false, total: usize = 0, differ: usize = 0, failed: usize = 0 };

    pub const State = struct {
        scenes: [max_scenes]Scene = undefined,
        count: usize = 0,
        /// The scene on screen, and its clock in seconds.
        current: usize = 0,
        t: f64 = 0,
        paused: bool = false,
        /// The small text line (scene, time) in the corner.
        hud: bool = true,
        quiet: bool = false,
        /// Fixed steps of the current scene's `tick` already run.
        stepped: u64 = 0,
        want: Want = .{},
        job: Job = .{},
        last: Report = .{},
        agent: ?*Agent = null,
        overlay: host.profiler.Overlay = .{},

        /// Adds a scene. Call it from the game's `start`. Names are unique.
        pub fn add(s: *State, scene: Scene) AddError!void {
            if (s.count == max_scenes) return error.TooManyScenes;
            if (!validName(scene.name) or !std.math.isFinite(scene.length) or !std.math.isFinite(scene.still) or scene.length < 0 or scene.still < 0) return error.BadScene;
            if (s.find(scene.name) != null) return error.DuplicateScene;
            s.scenes[s.count] = scene;
            s.count += 1;
        }

        pub fn find(s: *const State, scene_name: []const u8) ?usize {
            for (s.scenes[0..s.count], 0..) |sc, i| if (std.mem.eql(u8, sc.name, scene_name)) return i;
            return null;
        }

        /// Starts scene `i` at time 0.
        pub fn enter(s: *State, ctx: *Ctx, i: usize) !void {
            std.debug.assert(i < s.count);
            s.current = i;
            s.t = 0;
            s.stepped = 0;
            const sc = s.scenes[i];
            if (sc.init) |f| try f(sc.userdata, ctx);
        }

        /// Puts the clock at `target` seconds, wrapped into the scene's length (`max_time` when it has none). A scene with a `tick` is
        /// rebuilt for it: from `init` when the time goes back.
        pub fn seek(s: *State, ctx: *Ctx, target: f64) !void {
            const sc = s.scenes[s.current];
            var t = if (std.math.isFinite(target)) target else 0;
            t = @mod(t, if (sc.length > 0) @as(f64, sc.length) else max_time);
            if (sc.tick) |tick| {
                const want: u64 = @intFromFloat(@floor(t / step_seconds));
                if (want < s.stepped) {
                    s.stepped = 0;
                    if (sc.init) |f| try f(sc.userdata, ctx);
                }
                while (s.stepped < want) : (s.stepped += 1) try tick(sc.userdata, ctx, @as(f64, @floatFromInt(s.stepped)) * step_seconds);
            }
            s.t = t;
        }

        fn nextScene(s: *State, ctx: *Ctx, by: isize) !void {
            if (s.count == 0) return;
            const n: isize = @intCast(s.count);
            const i: usize = @intCast(@mod(@as(isize, @intCast(s.current)) + by, n));
            try s.enter(ctx, i);
        }

        fn applyWant(s: *State, ctx: *Ctx) !void {
            const w = s.want;
            s.want = .{};
            s.quiet = w.quiet;
            if (w.hud) |h| s.hud = h;
            if (w.paused) |p| s.paused = p;
            if (w.scene) |i| try s.enter(ctx, i);
            if (w.time) |t| try s.seek(ctx, t);
            if (w.step != 0) try s.seek(ctx, s.t + @as(f64, @floatFromInt(w.step)) * step_seconds);
        }

        // ---- the stills ----

        fn startJob(s: *State, dir: []const u8) void {
            const j = &s.job;
            j.* = .{ .active = true };
            @memcpy(j.dir[0..dir.len], dir);
            j.dir_len = dir.len;
            j.back = .{ .scene = s.current, .t = s.t, .paused = s.paused };
            s.last = .{ .ran = false, .total = s.count };
        }

        /// The path of scene `index`'s file in the run's directory, with `suffix` (".png" or ".again.png").
        fn stillPath(s: *State, buf: *[path_bytes + 1]u8, index: usize, suffix: []const u8) []const u8 {
            return std.fmt.bufPrint(buf[0..path_bytes], "{s}/{s}{s}", .{ s.job.dir[0..s.job.dir_len], s.scenes[index].name, suffix }) catch "";
        }

        fn shoot(s: *State, index: usize, suffix: []const u8, file: *[path_bytes + 1]u8, file_len: *usize) void {
            const agent = s.agent orelse return;
            var rel: [path_bytes + 1]u8 = undefined;
            const path = s.stillPath(&rel, index, suffix);
            const resolved = agent.requestShot(path) orelse {
                file_len.* = 0;
                return;
            };
            @memcpy(file[0..resolved.len], resolved);
            file[resolved.len] = 0;
            file_len.* = resolved.len;
        }

        fn runJob(s: *State, ctx: *Ctx) !void {
            const j = &s.job;
            while (true) switch (j.phase) {
                .first => {
                    try s.enter(ctx, j.index);
                    try s.seek(ctx, s.scenes[j.index].still);
                    s.shoot(j.index, ".png", &j.a, &j.a_len);
                    j.phase = .away;
                    return;
                },
                // Another time and back, to prove that scrubbing leaves no trace.
                .away => {
                    try s.seek(ctx, s.scenes[j.index].still + 0.37);
                    j.phase = .again;
                    return;
                },
                .again => {
                    try s.seek(ctx, s.scenes[j.index].still);
                    s.shoot(j.index, ".again.png", &j.b, &j.b_len);
                    j.phase = .compare;
                    return;
                },
                .compare => {
                    s.compareStills();
                    j.index += 1;
                    j.phase = .first;
                    if (j.index < s.count) continue;
                    j.active = false;
                    s.last.ran = true;
                    s.paused = j.back.paused;
                    try s.enter(ctx, j.back.scene);
                    try s.seek(ctx, j.back.t);
                    hostlog.line(.info, "gallery: %d of %d scenes have two identical stills", .{ @as(c_int, @intCast(s.last.total - s.last.differ - s.last.failed)), @as(c_int, @intCast(s.last.total)) });
                    return;
                },
            };
        }

        fn compareStills(s: *State) void {
            const j = &s.job;
            const sc = s.scenes[j.index];
            const same = if (j.a_len == 0 or j.b_len == 0) null else sameFile(j.a[0..j.a_len :0], j.b[0..j.b_len :0]);
            const len: c_int = @intCast(sc.name.len);
            if (same) |identical| {
                if (identical) {
                    _ = sdl.SDL_RemovePath(j.b[0..j.b_len :0].ptr);
                    hostlog.line(.info, "gallery: %.*s: identical at t=%.3f", .{ len, sc.name.ptr, @as(f64, sc.still) });
                } else {
                    s.last.differ += 1;
                    hostlog.line(.warn, "gallery: %.*s: the two stills at t=%.3f DIFFER; kept %s", .{ len, sc.name.ptr, @as(f64, sc.still), j.b[0..j.b_len :0].ptr });
                }
            } else {
                s.last.failed += 1;
                hostlog.line(.warn, "gallery: %.*s: a still was not written", .{ len, sc.name.ptr });
            }
        }

        // ---- the HUD ----

        fn hudLine(s: *const State, buf: []u8) []const u8 {
            const sc = s.scenes[s.current];
            const tail = if (s.paused) "  paused" else "";
            return (if (sc.length > 0)
                std.fmt.bufPrint(buf, "{s} {d}/{d}  t {d:.3} of {d:.3}{s}", .{ sc.name, s.current + 1, s.count, s.t, sc.length, tail })
            else
                std.fmt.bufPrint(buf, "{s} {d}/{d}  t {d:.3}{s}", .{ sc.name, s.current + 1, s.count, s.t, tail })) catch buf[0..0];
        }
    };

    pub fn ready(s: *State, ctx: *Ctx) !void {
        if (s.count == 0) return;
        const argv = app_mod.args(ctx);
        var i: usize = 0;
        while (i < argv.len) : (i += 1) {
            const arg = std.mem.span(argv[i]);
            if (std.mem.eql(u8, arg, "--gallery-scene") and i + 1 < argv.len) {
                i += 1;
                const wanted = std.mem.span(argv[i]);
                s.current = s.find(wanted) orelse {
                    hostlog.line(.warn, "gallery: no scene named %s; showing the first", .{argv[i]});
                    continue;
                };
            } else if (std.mem.eql(u8, arg, "--gallery-time") and i + 1 < argv.len) {
                i += 1;
                s.want.time = std.fmt.parseFloat(f64, std.mem.span(argv[i])) catch null;
            } else if (std.mem.eql(u8, arg, "--gallery-paused")) s.paused = true;
        }
        try s.enter(ctx, s.current);
        if (hostOf(ctx)) |hc| {
            s.agent = &hc.agent;
            if (hc.agent.on or hc.agent.listening()) try register(s, &hc.agent);
        }
    }

    pub fn frame(s: *State, ctx: *Ctx) !void {
        if (s.count == 0 or appOf(ctx).past) return;
        try s.applyWant(ctx);
        if (s.job.active) return s.runJob(ctx);
        if (!s.paused) try s.seek(ctx, s.t + ctx.frame_dt);
    }

    pub fn draw(s: *State, f: *Frame) !void {
        if (s.count == 0) return;
        const sc = s.scenes[s.current];
        if (sc.draw) |d| try d(sc.userdata, f, s.t);
        if (!s.hud or s.quiet or s.job.active) return;
        var buf: [128]u8 = undefined;
        const text = s.hudLine(&buf);
        s.overlay.len = 0;
        const white: host.ui.draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
        const black: host.ui.draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 200 };
        _ = s.overlay.text(11, f.size[1] - 21, 2, text, black);
        _ = s.overlay.text(10, f.size[1] - 22, 2, text, white);
        try f.above.pushAll(s.overlay.quads[0..s.overlay.len]);
    }

    pub fn event(s: *State, ctx: *Ctx, ev: host.app.Event) !void {
        if (s.count == 0 or s.job.active or appOf(ctx).past) return;
        const e = switch (ev) {
            .sdl => |sdl_event| sdl_event,
            else => return,
        };
        if (e.type != sdl.SDL_EVENT_KEY_DOWN) return;
        const repeat = e.key.repeat;
        switch (e.key.key) {
            sdl.SDLK_RIGHT => if (!repeat) try s.nextScene(ctx, 1),
            sdl.SDLK_LEFT => if (!repeat) try s.nextScene(ctx, -1),
            sdl.SDLK_SPACE => if (!repeat) {
                s.paused = !s.paused;
            },
            sdl.SDLK_PERIOD => {
                s.paused = true;
                try s.seek(ctx, s.t + step_seconds);
            },
            sdl.SDLK_COMMA => {
                s.paused = true;
                try s.seek(ctx, s.t - step_seconds);
            },
            sdl.SDLK_UP => try s.seek(ctx, s.t + 0.25),
            sdl.SDLK_DOWN => try s.seek(ctx, s.t - 0.25),
            sdl.SDLK_HOME => if (!repeat) try s.enter(ctx, s.current),
            sdl.SDLK_H => if (!repeat) {
                s.hud = !s.hud;
            },
            else => {},
        }
    }

    // ---- agent actions ----

    const Spec = Agent.Spec;
    const spec_list: Spec = .{
        .description = "The gallery's scenes (name, loop length, still time), the scene on screen, its clock and whether it is paused.",
        .example = "{}",
    };
    const spec_scene: Spec = .{
        .description = "Show a scene from time 0, by name or the next or previous one. The clock keeps its paused state.",
        .args = &.{
            .{ .name = "name", .type = "string", .doc = "A scene's name (gallery.list)." },
            .{ .name = "next", .type = "bool", .doc = "The next scene, wrapping." },
            .{ .name = "prev", .type = "bool", .doc = "The previous scene, wrapping." },
        },
        .example = "{\"name\":\"sparks\"}",
    };
    const spec_time: Spec = .{
        .description = "Set the scene's clock, in seconds. It wraps at the scene's length. A scene with a tick is replayed to it.",
        .args = &.{.{ .name = "t", .type = "f64", .required = true, .doc = "Seconds from the start of the scene." }},
        .example = "{\"t\":0.8}",
    };
    const spec_step: Spec = .{
        .description = "Pause and move the clock by whole steps of 1/60 s; negative goes back.",
        .args = &.{.{ .name = "frames", .type = "i32", .default = "1", .doc = "Steps to move." }},
        .example = "{\"frames\":-1}",
    };
    const spec_none: Spec = .{ .description = "Stop the clock where it is.", .example = "{}" };
    const spec_resume: Spec = .{ .description = "Run the clock again.", .example = "{}" };
    const spec_show: Spec = .{
        .description = "A still: show a scene at a time, paused, with no HUD. Time defaults to the scene's still time. Shot scripts begin with it.",
        .args = &.{
            .{ .name = "scene", .type = "string", .required = true, .doc = "A scene's name." },
            .{ .name = "time", .type = "f64", .doc = "Seconds; default the scene's still time." },
        },
        .example = "{\"scene\":\"sparks\"}",
    };
    const spec_shot: Spec = .{
        .description = "Write a PNG of the frame drawn next, with no HUD: the current scene at the current time. Written by the end of that frame.",
        .args = &.{.{ .name = "path", .type = "string", .doc = "Absolute, or under --gk-out. Default gallery/SCENE.png." }},
        .example = "{}",
    };
    const spec_shots: Spec = .{
        .description = "Shoot every scene at its still time twice, with another time in between, into DIR/SCENE.png, and compare the two. Runs over the next frames: wait for the query gallery.idle and expect gallery.shots_ok (gk-ctl gallery shots does).",
        .args = &.{.{ .name = "dir", .type = "string", .doc = "Absolute, or under --gk-out. Default gallery." }},
        .example = "{\"dir\":\"gallery\"}",
    };

    fn stateOf(userdata: ?*anyopaque) *State {
        return @ptrCast(@alignCast(userdata));
    }

    fn register(s: *State, a: *Agent) !void {
        try a.registerAction("gallery.list", s, spec_list, actList);
        try a.registerAction("gallery.scene", s, spec_scene, actScene);
        try a.registerAction("gallery.time", s, spec_time, actTime);
        try a.registerAction("gallery.step", s, spec_step, actStep);
        try a.registerAction("gallery.pause", s, spec_none, actPause);
        try a.registerAction("gallery.resume", s, spec_resume, actResume);
        try a.registerAction("gallery.show", s, spec_show, actShow);
        try a.registerAction("gallery.shot", s, spec_shot, actShot);
        try a.registerAction("gallery.shots", s, spec_shots, actShots);
        try a.registerQuery("gallery", s, query);
        try a.registerWorldQuery("gallery.idle", s, idle);
        try a.registerWorldQuery("gallery.shots_ok", s, shotsOk);
    }

    fn idle(userdata: ?*anyopaque, _: host.agent.format.Literal, _: *gk_world.path.Diag) error{BadArg}!bool {
        return !stateOf(userdata).job.active;
    }

    fn shotsOk(userdata: ?*anyopaque, _: host.agent.format.Literal, _: *gk_world.path.Diag) error{BadArg}!bool {
        const r = stateOf(userdata).last;
        return r.ran and r.differ == 0 and r.failed == 0;
    }

    const bad_hint = "See gallery.list for the scene names.";

    fn busy(s: *const State, w: *Writer) anyerror!bool {
        if (!s.job.active) return false;
        try world_agent.refuse(w, "wrong_state", "a gallery shots run is in progress", "Wait for the query gallery.idle.");
        return true;
    }

    fn writeState(s: *const State, w: *Writer) !void {
        const sc = s.scenes[s.current];
        try w.print("\"scene\":{f},\"index\":{d},\"time\":{d},\"length\":{d},\"paused\":{}", .{ Json{ .s = sc.name }, s.current, s.t, sc.length, s.paused });
    }

    fn query(userdata: ?*anyopaque, w: *Writer) anyerror!void {
        const s = stateOf(userdata);
        try w.writeByte('{');
        try writeState(s, w);
        try w.print(",\"scenes\":{d},\"shots\":{{\"active\":{},\"done\":{d},\"differ\":{d},\"failed\":{d}}}}}", .{ s.count, s.job.active, s.job.index, s.last.differ, s.last.failed });
    }

    fn actList(userdata: ?*anyopaque, _: []const u8, w: *Writer) anyerror!void {
        const s = stateOf(userdata);
        try w.writeAll("{\"ok\":true,");
        try writeState(s, w);
        try w.writeAll(",\"scenes\":[");
        for (s.scenes[0..s.count], 0..) |sc, i| {
            if (i != 0) try w.writeByte(',');
            try w.print("{{\"name\":{f},\"length\":{d},\"still\":{d}}}", .{ Json{ .s = sc.name }, sc.length, sc.still });
        }
        try w.writeAll("]}");
    }

    fn actScene(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
        const s = stateOf(userdata);
        if (try busy(s, w)) return;
        var scratch: [1024]u8 = undefined;
        const req = (try world_agent.parseArgs(struct { name: ?[]const u8 = null, next: bool = false, prev: bool = false }, &scratch, args, w)) orelse return;
        const n: isize = @intCast(s.count);
        const target: usize = if (req.name) |n_| s.find(n_) orelse return world_agent.refuse(w, "not_found", "no scene has that name", bad_hint) else if (req.next or req.prev)
            @intCast(@mod(@as(isize, @intCast(s.current)) + @as(isize, if (req.next) 1 else -1), n))
        else
            return world_agent.refuse(w, "invalid_arg", "name a scene, or send next or prev", "Send {\"name\":\"sparks\"} or {\"next\":true}.");
        s.want.scene = target;
        s.want.time = null;
        try w.print("{{\"ok\":true,\"scene\":{f},\"index\":{d}}}", .{ Json{ .s = s.scenes[target].name }, target });
    }

    fn actTime(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
        const s = stateOf(userdata);
        if (try busy(s, w)) return;
        var scratch: [512]u8 = undefined;
        const req = (try world_agent.parseArgs(struct { t: ?f64 = null }, &scratch, args, w)) orelse return;
        const t = req.t orelse return world_agent.refuse(w, "invalid_arg", "time needs t", "Send {\"t\":0.8}.");
        if (!std.math.isFinite(t) or t < 0) return world_agent.refuse(w, "invalid_arg", "t must be a finite number of seconds, 0 or more", "Send {\"t\":0.8}.");
        s.want.time = t;
        try w.print("{{\"ok\":true,\"time\":{d}}}", .{t});
    }

    fn actStep(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
        const s = stateOf(userdata);
        if (try busy(s, w)) return;
        var scratch: [512]u8 = undefined;
        const req = (try world_agent.parseArgs(struct { frames: i32 = 1 }, &scratch, args, w)) orelse return;
        s.want.paused = true;
        s.want.step +|= req.frames;
        try w.writeAll("{\"ok\":true}");
    }

    fn actPause(userdata: ?*anyopaque, _: []const u8, w: *Writer) anyerror!void {
        const s = stateOf(userdata);
        if (try busy(s, w)) return;
        s.want.paused = true;
        try w.writeAll("{\"ok\":true}");
    }

    fn actResume(userdata: ?*anyopaque, _: []const u8, w: *Writer) anyerror!void {
        const s = stateOf(userdata);
        if (try busy(s, w)) return;
        s.want.paused = false;
        try w.writeAll("{\"ok\":true}");
    }

    fn actShow(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
        const s = stateOf(userdata);
        if (try busy(s, w)) return;
        var scratch: [1024]u8 = undefined;
        const req = (try world_agent.parseArgs(struct { scene: ?[]const u8 = null, time: ?f64 = null }, &scratch, args, w)) orelse return;
        const wanted = req.scene orelse return world_agent.refuse(w, "invalid_arg", "show needs a scene", "Send {\"scene\":\"sparks\"}.");
        const i = s.find(wanted) orelse return world_agent.refuse(w, "not_found", "no scene has that name", bad_hint);
        const t = req.time orelse s.scenes[i].still;
        if (!std.math.isFinite(t) or t < 0) return world_agent.refuse(w, "invalid_arg", "time must be a finite number of seconds, 0 or more", "Send {\"time\":0.8}.");
        s.want = .{ .scene = i, .time = t, .paused = true, .hud = false, .quiet = true };
        try w.print("{{\"ok\":true,\"scene\":{f},\"time\":{d}}}", .{ Json{ .s = s.scenes[i].name }, t });
    }

    fn actShot(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
        const s = stateOf(userdata);
        if (try busy(s, w)) return;
        const agent = s.agent orelse return world_agent.refuse(w, "wrong_state", "no host window", "Run the game with a window or --gk-headless.");
        var scratch: [2048]u8 = undefined;
        const req = (try world_agent.parseArgs(struct { path: ?[]const u8 = null }, &scratch, args, w)) orelse return;
        var buf: [path_bytes]u8 = undefined;
        const path = req.path orelse std.fmt.bufPrint(&buf, "gallery/{s}.png", .{s.scenes[s.current].name}) catch unreachable;
        const resolved = agent.requestShot(path) orelse return world_agent.refuse(w, "invalid_arg", "the path is too long", "Use a shorter path.");
        s.want.quiet = true;
        try w.print("{{\"ok\":true,\"path\":{f}}}", .{Json{ .s = resolved }});
    }

    fn actShots(userdata: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
        const s = stateOf(userdata);
        if (try busy(s, w)) return;
        if (s.agent == null) return world_agent.refuse(w, "wrong_state", "no host window", "Run the game with a window or --gk-headless.");
        if (s.count == 0) return world_agent.refuse(w, "wrong_state", "the gallery has no scenes", "Add scenes with ctx.get(engine.gallery).?.add(.{ ... }) in start.");
        var scratch: [1024]u8 = undefined;
        const req = (try world_agent.parseArgs(struct { dir: ?[]const u8 = null }, &scratch, args, w)) orelse return;
        const dir = req.dir orelse "gallery";
        if (dir.len == 0 or dir.len > 256) return world_agent.refuse(w, "invalid_arg", "dir must be 1 to 256 bytes", "Send {\"dir\":\"gallery\"}.");
        s.startJob(dir);
        try w.print("{{\"ok\":true,\"scenes\":{d},\"dir\":{f}}}", .{ s.count, Json{ .s = dir } });
    }
};

fn sameFile(a: [:0]const u8, b: [:0]const u8) ?bool {
    var size_a: usize = 0;
    var size_b: usize = 0;
    const pa = sdl.SDL_LoadFile(a.ptr, &size_a) orelse return null;
    defer sdl.SDL_free(pa);
    const pb = sdl.SDL_LoadFile(b.ptr, &size_b) orelse return null;
    defer sdl.SDL_free(pb);
    if (size_a != size_b) return false;
    return std.mem.eql(u8, @as([*]const u8, @ptrCast(pa))[0..size_a], @as([*]const u8, @ptrCast(pb))[0..size_b]);
}

/// The plugin: `try app.add(engine.gallery)`, then `try ctx.get(engine.gallery).?.add(.{ ... })` for each scene in the game's `start`.
pub const gallery = if (enabled) On else Off;
