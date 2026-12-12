//! Agent control, part 1: scripted runs. `Agent` lives in `app.Context.agent`; the host pumps it once per frame, before
//! `tick`, and delivers the inputs it returns through the same paths as SDL input. See docs/host.md "Agent control".
//! Every step is a command the live-control socket (control.zig) feeds one at a time through the same state machine.
const std = @import("std");
const host = @import("../../root.zig");
const profiler = @import("../profiler.zig");
const sdl = host.sdl;
const ui = host.ui;
const Vec2 = host.input.Vec2;
const world_path = @import("gk_world").path;
const hostlog = @import("../log.zig");
const process_env = @import("../process_env.zig");
pub const format = @import("script.zig");
pub const flags = @import("flags.zig");
pub const record = @import("record.zig");
pub const media = @import("media.zig");
pub const control = @import("control.zig");
pub const wire = @import("wire.zig");
pub const protocol = @import("protocol.zig");
/// Entries for `host.agent.logLine` and `host.agent.logFn`, which feed live control's `logs`.
pub const logLine = control.logLine;
pub const logFn = control.logFn;
/// False in builds without the `agent-control` option: every live-control path below is then dead code.
const live_on = control.enabled;
/// False in builds without the `capture` option (`-Dcapture`, `HostOptions.capture`): `--gk-capture`, `--gk-record`, the live `record`
/// command and the `media_start` and `media_stop` steps are then refused, and none of that code is compiled. Shots stay.
pub const capture_on = media.enabled;
pub const capture_off_message = media.off_message;
pub const Script = format.Script;
pub const Step = format.Step;
pub const Target = format.Target;
pub const Flags = flags.Flags;

/// What the agent's pad does in one frame.
pub const PadInput = union(enum) {
    /// The pad plugs in.
    connect,
    /// The pad goes away.
    disconnect,
    /// A button goes down or comes up.
    button: struct { button: host.pad.Button, down: bool },
    /// An axis moves to `value`: -1 to 1 for a stick axis, 0 to 1 for a trigger.
    axis: struct { axis: host.pad.Axis, value: f32 },
};

/// Input the agent asks the host to inject this frame.
pub const Input = union(enum) {
    pointer_down: Vec2,
    pointer_move: Vec2,
    pointer_up: Vec2,
    /// A gesture abandoned (live control's `cancel`, or its client left): the pointer is cancelled, never released, so
    /// nothing is dropped, tapped or fired by it.
    pointer_cancel,
    /// Delivered as `Event.hover` and `Event.wheel`, only when the game set `Config.hover_and_wheel`.
    hover: Vec2,
    wheel: host.app.Wheel,
    /// Agent finger `index` (0 to 9) changes; the host delivers it as `Event.finger` under a reserved contact id and
    /// fails the step when the game did not set `Config.fingers`. A cancel carries no position.
    finger: struct { index: u8, phase: host.input.FingerPhase, pos: Vec2 },
    key: format.KeyPress,
    key_raw: format.RawKey,
    /// The release of a `key` or `key_raw`, sent on the frame after it.
    key_up: format.RawKey,
    /// The agent's pad (`pad.agent_id`) changes; the host delivers it as an SDL gamepad event.
    pad: PadInput,
    /// Borrowed from the script.
    text: []const u8,
};

pub const exit_script_failed = 2;

/// Screen entries `Agent.init` reserves, so a game with up to this many screens never allocates for them.
const reserved_screens = 16;

pub const Agent = struct {
    /// What a game and the dev tools register into: commands, actions, queries and World queries. Each entry is 32 to 96 bytes
    /// of the Agent, so the caps cost kilobytes (256 commands 20 KiB, 256 actions 24 KiB, 256 queries 20 KiB, 256 World queries 8 KiB).
    pub const max_commands = 256;
    pub const max_action_reply = 56 * 1024;
    pub const max_inputs = 32;
    pub const Status = enum { running, passed, failed };
    pub const max_queries = 256;
    pub const max_world_queries = 256;
    /// `args` is the step's argument string, empty when none.
    pub const CommandFn = *const fn (userdata: ?*anyopaque, args: []const u8) anyerror!void;
    /// Writes one JSON value, the answer of a `get` over live control. An error fails the `get`.
    pub const QueryFn = *const fn (userdata: ?*anyopaque, w: *std.Io.Writer) anyerror!void;
    /// Writes a complete editor action reply, such as `{"ok":true,"result":...}`.
    /// Failures use a string `error` with optional sibling `code` and `hint` fields.
    pub const ActionFn = *const fn (userdata: ?*anyopaque, args: []const u8, writer: *std.Io.Writer) anyerror!void;
    pub const Live = enum { running, done, done_next_frame, failed };

    pub const Arg = struct {
        name: []const u8,
        type: []const u8,
        required: bool = false,
        /// JSON literal text, kept as text for clients to parse according to `type`.
        default: ?[]const u8 = null,
        doc: []const u8,
    };

    pub const Spec = struct {
        description: []const u8,
        args: []const Arg = &.{},
        example: []const u8,
    };

    pub const ScreenEntry = struct { name: ?[]const u8, screen: *ui.Screen };
    /// Receives a file uploaded with the live `push` command, for hot reload (`host.asset_reload`). One upload at a time.
    pub const PushSink = struct {
        userdata: ?*anyopaque,
        /// A new upload named `name` of `size` bytes; replaces one in progress.
        begin: *const fn (userdata: ?*anyopaque, name: []const u8, size: u64) anyerror!void,
        /// The next bytes of the upload, `offset` bytes from its start (always in order).
        chunk: *const fn (userdata: ?*anyopaque, offset: u64, bytes: []const u8) anyerror!void,
        /// The upload is complete (`hash` is its xxHash3-64 when the client sent one); writes one JSON value, the result.
        end: *const fn (userdata: ?*anyopaque, hash: ?u64, w: *std.Io.Writer) anyerror!void,
        /// The upload is abandoned (the client said so or disconnected).
        abort: *const fn (userdata: ?*anyopaque) void,
    };
    /// How `wait_until` and `expect` read the World without knowing its type: the engine Loop installs one
    /// (`engine/world_agent.zig`). `check` is `world.path.check`; it never allocates.
    pub const WorldAccess = struct {
        userdata: ?*anyopaque,
        check: *const fn (userdata: ?*anyopaque, path: []const u8, op: world_path.Op, value: world_path.Value, d: *world_path.Diag) world_path.Error!bool,
    };
    /// A named condition on the World a game registers (`engine.worldQuery`): `.{ .query = "boss_alive" }`, or with an
    /// argument `.{ .query = .{ .name = "rune_ready", .arg = .fire } }`. `run` converts `arg` to the query's own type and
    /// answers; a missing, surplus or unreadable argument is `error.BadArg` with the reason in `d`. It never allocates.
    pub const WorldQuery = struct {
        name: []const u8,
        userdata: ?*anyopaque,
        run: RunFn,
        pub const RunFn = *const fn (userdata: ?*anyopaque, arg: format.Literal, d: *world_path.Diag) error{BadArg}!bool;
    };
    pub const Command = struct { name: []const u8, userdata: ?*anyopaque, run: CommandFn, spec: ?Spec = null };
    pub const Query = struct { name: []const u8, userdata: ?*anyopaque, run: QueryFn, spec: ?Spec = null };
    pub const Action = struct { name: []const u8, userdata: ?*anyopaque, run: ActionFn, spec: Spec, script_reply: []u8 };
    /// Resolves a tool's projected targets (for example, a viewport handle) to drawable pixels.
    pub const PointerTargets = struct {
        userdata: ?*anyopaque,
        resolve: *const fn (userdata: ?*anyopaque, path: []const u8, press: bool) ?Vec2,
    };
    const Press = struct { from: Vec2, to: Vec2, frames: u32, moves: bool };
    const FingerLeg = struct { index: u8, from: Vec2, to: Vec2, up: bool };
    const max_fingers = host.input.max_fingers;
    pub const Found = struct { screen: *ui.Screen, id: ui.tree.Id };
    const Cond = enum { visible, hidden, exists, text };
    const capture_timeout_s = 10;

    /// Allocates the script, the recording, live control's buffers and nothing else; replaced in tests to prove the frame path allocates nothing.
    gpa: std.mem.Allocator = std.heap.c_allocator,
    push_sink: ?PushSink = null,
    /// Per-frame work is needed: a script, a recording, a fixed step or live control.
    on: bool = false,
    /// The game's name, for live control's discovery file and `hello`.
    name: []const u8 = "",
    headless: bool = false,
    /// Live control (control.zig); null unless `--gk-listen`, and then the only cost of it per frame is this check.
    /// Without the build option it is `void` and nothing that uses it is compiled.
    control: if (live_on) ?*control.Control else void = if (live_on) null else {},
    /// The current step is a live command: its failure is a reply, not the end of the run.
    live_step: bool = false,
    step_failed: bool = false,
    /// A `run` script of live control: its failure is a reply, not the exit code.
    script_live: bool = false,
    /// The script's first frame, so `max_frames` counts from it.
    script_start: u32 = 0,
    /// A script failed, or input could not be delivered: `exitCode` is 2.
    exit_failed: bool = false,
    /// The `quit` command asked for the host to stop.
    stop_requested: bool = false,
    seed: ?u64 = null,
    /// Frames advance one tick of `1 / fixed_hz` each, whatever the wall clock says.
    fixed_hz: ?u16 = null,
    hz: u16 = 60,
    out_dir: []const u8 = ".",
    out_explicit: bool = false,
    /// The frame being processed; the first is 0.
    frame: u32 = 0,
    status: Status = .running,

    has_script: bool = false,
    /// Why the run is held (a failed hook the engine paused on), shown by live control's `hello`; empty when nothing is.
    held: [held_capacity]u8 = undefined,
    held_len: u8 = 0,
    script_name: []const u8 = "",
    steps: []const Step = &.{},
    max_frames: u32 = 36000,
    arena: ?std.heap.ArenaAllocator = null,
    recorder: if (capture_on) ?record.Recorder else void = if (capture_on) null else {},
    record_path: []const u8 = "",
    record_buf: [512]u8 = undefined,

    /// Grows on `addScreen` (never per frame); `removeScreen` keeps the capacity. `init` reserves `reserved_screens`.
    screens: std.ArrayList(ScreenEntry) = .empty,
    commands: [max_commands]Command = undefined,
    command_count: u16 = 0,
    actions: [max_commands]Action = undefined,
    action_count: u16 = 0,
    action_buf: []u8 = &.{},
    queries: [max_queries]Query = undefined,
    query_count: u16 = 0,
    world_access: ?WorldAccess = null,
    /// The engine's rewind history (D1), set by the engine Loop when history is on: in history, live control's `resume`
    /// branches and input steps are refused.
    history: ?HistoryHook = null,
    world_queries: [max_world_queries]WorldQuery = undefined,
    world_query_count: u16 = 0,
    world_diag: world_path.Diag = .{},
    pointer_targets: ?PointerTargets = null,

    next: u32 = 0,
    current: ?Step = null,
    current_index: u32 = 0,
    kind: []const u8 = "",
    phase: u8 = 0,
    count: u32 = 0,
    press: Press = undefined,
    inputs: [max_inputs]Input = undefined,
    input_len: u8 = 0,
    /// Agent fingers that are down (bit n is finger n) and where each last was. They outlive a step, so a script or live
    /// command can hold one while it does something else; the end of a script, or a cancelled step, cancels them.
    held_fingers: u16 = 0,
    /// The script left `.running` (passed, failed, timed out, or its input could not be delivered): the next `pump` cancels
    /// the fingers still held. One-shot, so a live finger a later command holds is left alone.
    cancel_script_fingers: bool = false,
    finger_pos: [max_fingers]Vec2 = undefined,
    /// The legs the current `finger_move`, `fingers` or `pinch` step moves.
    finger_legs: [max_fingers]FingerLeg = undefined,
    finger_leg_count: u8 = 0,
    /// The frame the current pointer press began, for hold timing under a fixed step.
    press_frame: u32 = 0,
    /// The key whose release is due on the next frame.
    release: ?format.RawKey = null,
    /// The agent's pad is plugged in, and the button of a `pad` press whose release is due on the next frame.
    pad_on: bool = false,
    pad_release: ?host.pad.Button = null,
    shot_pending: bool = false,
    /// Video and audio capture (media.zig); idle unless a `media_start` step or `--gk-capture` began it.
    media: if (capture_on) media.Media else void = if (capture_on) .{} else {},
    /// The running capture was started by a script's `media_start`, so the script's end stops it.
    media_from_script: bool = false,
    /// This agent started the profiler capture and must release it on failure or cancellation.
    capture: ?profiler.CaptureHandle = null,
    capture_waiting: bool = false,
    capture_wait_started_ns: if (profiler.enabled) ?u64 else void = if (profiler.enabled) null else {},
    capture_timed_out: if (profiler.enabled) ?profiler.CaptureHandle else void = if (profiler.enabled) null else {},
    shot_buf: [1024:0]u8 = undefined,
    shot_len: usize = 0,
    reason: [256]u8 = undefined,
    reason_len: usize = 0,
    scratch: [192]u8 = undefined,
    name_buf: [256]u8 = undefined,

    /// `--gk-record` or a live `record start` is recording input.
    pub fn recording(a: *const Agent) bool {
        return capture_on and a.recorder != null;
    }

    pub fn captureDir(a: *const Agent) []const u8 {
        return if (!a.out_explicit and std.mem.eql(u8, a.out_dir, ".")) "artifacts" else a.out_dir;
    }

    /// Keep a finished capture's handle valid until its script or live reply has collected it.
    pub fn ownsCapture(a: *const Agent) bool {
        if (a.capture != null) return true;
        if (live_on) if (a.control) |c| return c.capture != null;
        return false;
    }

    /// Builds the agent from the parsed flags in place (`a` is where it will live: the Agent holds the registries, so it
    /// is far too big to build as a stack value and copy). Prints the reason and returns `error.InvalidScript` for a script
    /// that cannot be read, parsed or validated; call before SDL starts. On an error `a` is left empty.
    /// `fixed_step` is `Config.fixed_step`: the rate a script, recording or capture forces when `--gk-fixed-step` gives none.
    pub fn init(a: *Agent, f: Flags, hz: u16, fixed_step: ?u16) error{InvalidScript}!void {
        a.* = .{ .hz = hz, .seed = f.seed, .out_dir = f.out, .out_explicit = f.out_explicit, .fixed_hz = f.fixed_hz, .headless = f.headless };
        errdefer a.deinit();
        // A failed reserve only means the first attach allocates.
        a.screens.ensureTotalCapacity(a.gpa, reserved_screens) catch {};
        if (f.script) |path| try a.loadScript(path);
        // A recording is in frames, so the game must run on frame time for it to replay the same.
        if ((a.has_script or f.record != null or f.capture != null) and a.fixed_hz == null) a.fixed_hz = fixed_step orelse hz;
        if (a.fixed_hz) |fixed| {
            if (fixed == 0) {
                a.complain("gk: the fixed step must be at least 1 Hz\n", .{});
                return error.InvalidScript;
            }
            a.hz = fixed;
        }
        if (comptime !capture_on) {
            const flag = if (f.capture != null) "--gk-capture" else if (f.record != null) "--gk-record" else "";
            if (flag.len != 0) {
                a.complain("gk: {s}: " ++ capture_off_message ++ "\n", .{flag});
                return error.InvalidScript;
            }
        } else {
            if (f.record) |path| {
                a.recorder = record.Recorder.init(a.gpa);
                a.record_path = path;
            }
            if (f.capture) |path| {
                var buf: [media.max_dir + 1]u8 = undefined;
                const dir = a.outPath(&buf, path) orelse "";
                a.media.start(a.gpa, a.hz, dir, .{ .dir = dir }) catch |failure| {
                    a.complain("gk: --gk-capture {s}: {s}\n", .{ path, hostlog.errorText(failure) });
                    return error.InvalidScript;
                };
            }
        }
        a.on = a.has_script or (capture_on and a.recorder != null) or a.fixed_hz != null;
    }

    /// Starts live control on 127.0.0.1:`port` (0 picks a port) when the host was built with it. Call once SDL is up.
    pub fn listen(a: *Agent, port: u16, name: []const u8) !void {
        if (!live_on) return error.AgentControlDisabled;
        a.name = name;
        try control.Control.start(a, port, name, true);
    }

    pub fn deinit(a: *Agent) void {
        a.stopMedia() catch |failure| std.debug.print("gk: capture failed to finish: {s}\n", .{hostlog.errorText(failure)});
        a.cancelOwnedCapture();
        if (live_on) if (a.control) |c| c.deinit(a);
        if (a.arena) |*arena| arena.deinit();
        if (capture_on) if (a.recorder) |*r| r.deinit();
        if (a.action_buf.len != 0) a.gpa.free(a.action_buf);
        a.screens.deinit(a.gpa);
        a.* = .{};
    }

    fn loadScript(a: *Agent, path: []const u8) error{InvalidScript}!void {
        const gpa = a.gpa;
        const pathz = gpa.dupeSentinel(u8, path, 0) catch return error.InvalidScript;
        defer gpa.free(pathz);
        var size: usize = 0;
        const raw = sdl.SDL_LoadFile(pathz.ptr, &size) orelse {
            std.debug.print("script {s}: cannot read: {s}\n", .{ path, sdl.SDL_GetError() });
            return error.InvalidScript;
        };
        defer sdl.SDL_free(raw);
        try a.setScript(path, @as([*]const u8, @ptrCast(raw))[0..size]);
    }

    /// Parses and validates `bytes`; on failure prints the line and column (or the step) and returns `error.InvalidScript`.
    pub fn setScript(a: *Agent, name: []const u8, bytes: []const u8) error{InvalidScript}!void {
        if (a.arena == null) a.arena = .init(a.gpa);
        const arena = a.arena.?.allocator();
        const source = arena.dupeSentinel(u8, bytes, 0) catch return error.InvalidScript;
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        const parsed = format.parse(a.gpa, arena, source, &diagnostics) catch |failure| {
            if (failure == error.ParseZon) a.complain("{f}", .{diagnostics.fmt(name)}) else a.complain("script {s}: out of memory\n", .{name});
            return error.InvalidScript;
        };
        if (format.validate(parsed)) |problem| {
            if (problem.step == 0)
                a.complain("script {s}: {s}\n", .{ name, problem.message })
            else
                a.complain("script {s} step {d}: {s}\n", .{ name, problem.step, problem.message });
            return error.InvalidScript;
        }
        a.has_script = true;
        a.script_name = name;
        a.steps = parsed.steps;
        a.max_frames = parsed.max_frames;
        if (a.seed == null) a.seed = parsed.seed;
    }

    /// Prints a message and keeps it for `reasonText`, which live control returns to the client.
    fn complain(a: *Agent, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&a.reason, fmt, args) catch a.reason[0..];
        a.reason_len = text.len;
        std.debug.print("{s}", .{text});
    }

    /// Loads a script for live control's `run`, replacing the finished one. The script runs on the following frames,
    /// the same as a script from `--gk-script`, and `scriptDone` is told when it ends. Allocates: parsing is exempt.
    pub fn startScript(a: *Agent, name: []const u8, bytes: []const u8) error{InvalidScript}!void {
        a.cancelOwnedCapture();
        if (a.arena) |*arena| _ = arena.reset(.retain_capacity);
        a.has_script = false;
        if (a.arena == null) a.arena = .init(a.gpa);
        const owned = a.arena.?.allocator().dupe(u8, name) catch return error.InvalidScript;
        try a.setScript(owned, bytes);
        a.script_live = true;
        a.status = .running;
        a.next = 0;
        a.current = null;
        a.script_start = a.frame;
    }

    /// The live script is over: the executor is free for commands again.
    pub fn endScript(a: *Agent) void {
        // A capture the script left running would outlive it: the game stays silent and writes an image every frame.
        if (a.media_from_script) a.endMedia();
        a.cancelOwnedCapture();
        a.cancel_script_fingers = true;
        a.has_script = false;
        a.script_live = false;
        a.status = .running;
        a.current = null;
        a.steps = &.{};
        a.next = 0;
    }

    /// Lets scripts address `screen`'s nodes by path. With a `name`, paths start with `name/`; without one the path is
    /// relative to the screen root. The screen must stay alive until `removeScreen`. Register screens front to back:
    /// the first is hit-tested first when checking for cover and naming recorded taps.
    pub fn addScreen(a: *Agent, name: ?[]const u8, screen: *ui.Screen) error{OutOfMemory}!void {
        try a.screens.append(a.gpa, .{ .name = name, .screen = screen });
    }

    /// Makes room for `n` more screens, so a caller that removes and re-adds several can do it without a failure
    /// halfway (`addScreenAssumeCapacity`).
    pub fn reserveScreens(a: *Agent, n: usize) error{OutOfMemory}!void {
        try a.screens.ensureUnusedCapacity(a.gpa, n);
    }

    /// `addScreen` after `reserveScreens` (or `removeScreen`) made room.
    pub fn addScreenAssumeCapacity(a: *Agent, name: ?[]const u8, screen: *ui.Screen) void {
        a.screens.appendAssumeCapacity(.{ .name = name, .screen = screen });
    }

    pub fn hasScreen(a: *const Agent, screen: *const ui.Screen) bool {
        for (a.screens.items) |entry| if (entry.screen == screen) return true;
        return false;
    }

    pub fn removeScreen(a: *Agent, screen: *ui.Screen) void {
        var kept: usize = 0;
        for (a.screens.items) |entry| {
            if (entry.screen == screen) continue;
            a.screens.items[kept] = entry;
            kept += 1;
        }
        a.screens.shrinkRetainingCapacity(kept);
    }

    /// Makes `call` steps with this `name` run `run`. `name` must outlive the agent.
    pub fn register(a: *Agent, name: []const u8, userdata: ?*anyopaque, callback: CommandFn) error{TooManyCommands}!void {
        try a.registerWithSpec(name, userdata, callback, null);
    }

    /// Makes `call` steps with this `name` run `run`, and exposes `spec` to live-control help. All spec strings must
    /// outlive the agent.
    pub fn registerWithSpec(a: *Agent, name: []const u8, userdata: ?*anyopaque, callback: CommandFn, spec: ?Spec) error{TooManyCommands}!void {
        if (a.command_count == max_commands) return error.TooManyCommands;
        a.commands[a.command_count] = .{ .name = name, .userdata = userdata, .run = callback, .spec = spec };
        a.command_count += 1;
    }

    /// Makes `get` over live control answer with what `callback` writes. `name` must outlive the agent.
    pub fn registerQuery(a: *Agent, name: []const u8, userdata: ?*anyopaque, callback: QueryFn) error{TooManyCommands}!void {
        try a.registerQueryWithSpec(name, userdata, callback, null);
    }

    /// Makes `get` over live control answer with what `callback` writes, and exposes `spec` to live-control help. All
    /// spec strings must outlive the agent.
    pub fn registerQueryWithSpec(a: *Agent, name: []const u8, userdata: ?*anyopaque, callback: QueryFn, spec: ?Spec) error{TooManyCommands}!void {
        if (a.query_count == max_queries) return error.TooManyCommands;
        a.queries[a.query_count] = .{ .name = name, .userdata = userdata, .run = callback, .spec = spec };
        a.query_count += 1;
    }

    /// Makes `wait_until` and `expect` steps with a `.world` condition read the World through `access`.
    pub fn setWorldAccess(a: *Agent, access: WorldAccess) void {
        a.world_access = access;
    }

    /// Makes `.{ .query = name }` conditions answer with `run`. `name` must outlive the agent.
    pub fn registerWorldQuery(a: *Agent, name: []const u8, userdata: ?*anyopaque, callback: WorldQuery.RunFn) error{TooManyCommands}!void {
        if (a.world_query_count == max_world_queries) return error.TooManyCommands;
        a.world_queries[a.world_query_count] = .{ .name = name, .userdata = userdata, .run = callback };
        a.world_query_count += 1;
    }

    /// Registers a synchronous editor action. Its response buffer is allocated once here and reused by scripted
    /// `call` steps; the action's spec strings must outlive the agent.
    pub fn registerAction(a: *Agent, name: []const u8, userdata: ?*anyopaque, spec: Spec, callback: ActionFn) !void {
        if (a.action_count == max_commands) return error.TooManyCommands;
        if (a.action_buf.len == 0) a.action_buf = try a.gpa.alloc(u8, max_action_reply);
        try a.registerActionBuffered(name, userdata, spec, callback, a.action_buf);
    }

    /// Uses caller-owned reply storage for scripted calls. The storage must outlive the registration.
    pub fn registerActionBuffered(a: *Agent, name: []const u8, userdata: ?*anyopaque, spec: Spec, callback: ActionFn, script_reply: []u8) error{TooManyCommands}!void {
        if (a.action_count == max_commands) return error.TooManyCommands;
        a.actions[a.action_count] = .{ .name = name, .userdata = userdata, .run = callback, .spec = spec, .script_reply = script_reply };
        a.action_count += 1;
    }

    /// Validates the envelope an action callback writes and returns its success flag. A failure must carry the
    /// one failure shape, non-empty `error`, `code` and `hint` strings, otherwise the envelope is invalid (null).
    pub fn actionReplyOk(bytes: []const u8) ?bool {
        const Envelope = struct { ok: ?bool = null, @"error": ?[]const u8 = null, code: ?[]const u8 = null, hint: ?[]const u8 = null };
        var scratch: [4096]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&scratch);
        const envelope = std.json.parseFromSliceLeaky(Envelope, fba.allocator(), bytes, .{ .ignore_unknown_fields = true }) catch return null;
        const ok = envelope.ok orelse return null;
        if (!ok) {
            const text = envelope.@"error" orelse return null;
            const code = envelope.code orelse return null;
            const hint = envelope.hint orelse return null;
            if (text.len == 0 or code.len == 0 or hint.len == 0) return null;
        }
        return ok;
    }

    /// Writes the failure an action returns: `{"ok":false,"error":...,"code":...,"hint":...}`. `code` is one of
    /// `wire.Code`'s names or a name the game defines.
    pub fn writeFailure(writer: *std.Io.Writer, code: []const u8, text: []const u8, hint: []const u8) std.Io.Writer.Error!void {
        try std.json.Stringify.value(.{ .ok = false, .@"error" = text, .code = code, .hint = hint }, .{}, writer);
    }

    /// Installs the receiver of live `push` uploads (null removes it). Called by `host.asset_reload`.
    /// Removing it also aborts an upload in progress, so the removed receiver is never called again.
    pub fn setPushSink(a: *Agent, sink: ?PushSink) void {
        if (sink == null) if (live_on) if (a.control) |c| if (c.pushing) |old| {
            old.abort(old.userdata);
            c.pushing = null;
        };
        a.push_sink = sink;
    }

    /// A hook of the game failed while a live `run` script was running: the script fails with `text` as its reason, so
    /// the client's reply is `ok:false`. A script whose last step passed this frame is not reported yet (`scriptDone`
    /// runs at `endFrame`), so a failure in the same frame still fails it. False when no live script is running or it
    /// already failed (nothing changes then).
    pub fn failLiveScript(a: *Agent, text: []const u8) bool {
        if (!a.script_live or !a.has_script or a.status == .failed) return false;
        a.kind = "hook";
        a.fail("{s}", .{text});
        return true;
    }

    pub fn exitCode(a: *const Agent) u8 {
        return if (a.exit_failed) exit_script_failed else 0;
    }

    /// The host should stop: the script is over (passed, failed or quit), or live control said `quit`. Live control keeps
    /// the game running after a script ends.
    pub fn finished(a: *const Agent) bool {
        return a.stop_requested or (a.has_script and a.status != .running and !a.listening());
    }

    pub const held_capacity = 200;

    /// Records why the run is held, for `hello`. The text is copied (and cut to `held_capacity`).
    pub fn holdRun(a: *Agent, text: []const u8) void {
        const n = @min(text.len, held_capacity);
        @memcpy(a.held[0..n], text[0..n]);
        a.held_len = @intCast(n);
    }

    pub const HistoryHook = struct {
        userdata: ?*anyopaque,
        in_history: *const fn (?*anyopaque) bool,
        /// Drops the future after the cursor and goes live; returns the tick it branched at.
        branch: *const fn (?*anyopaque) u64,
    };

    /// The run is paused in the engine's rewind history.
    pub fn inHistory(a: *const Agent) bool {
        const h = a.history orelse return false;
        return h.in_history(h.userdata);
    }

    /// Branches the history when the run is in it; the tick it branched at, or null.
    pub fn branchHistory(a: *Agent) ?u64 {
        const h = a.history orelse return null;
        if (!h.in_history(h.userdata)) return null;
        return h.branch(h.userdata);
    }

    pub fn unhold(a: *Agent) void {
        a.held_len = 0;
    }

    pub fn heldText(a: *const Agent) []const u8 {
        return a.held[0..a.held_len];
    }

    /// Live control is on.
    pub fn listening(a: *const Agent) bool {
        if (!live_on) return false;
        return a.control != null;
    }

    pub fn liveTime(a: *Agent) ?*@import("../dev_time.zig").Time {
        if (live_on) if (a.control) |c| return &c.time;
        return null;
    }

    /// The clock the shell's `Clock` sees: real time, or live control's scaled time.
    pub fn clockNs(a: *const Agent, now: u64) u64 {
        if (live_on) if (a.control) |c| return c.scaledNow(now);
        return now;
    }

    /// Ticks to run this frame: the clock's `planned`, or what live control's pause, step and speed make of it.
    pub fn tickPlan(a: *const Agent, fixed: bool, planned: u8, max: u8) u8 {
        if (live_on) if (a.control) |c| return c.tickPlan(fixed, planned, max);
        return planned;
    }

    /// Nothing paces a headless frame: sleep a little while listening, so an idle game does not spin a core.
    pub fn pace(a: *const Agent) void {
        if (live_on) if (a.control != null and a.headless) sdl.SDL_Delay(1);
    }

    /// Why the run failed; empty otherwise.
    pub fn message(a: *const Agent) []const u8 {
        return if (a.status == .failed) a.reason[0..a.reason_len] else "";
    }

    /// The last failure or complaint, whatever the status.
    pub fn reasonText(a: *const Agent) []const u8 {
        return a.reason[0..a.reason_len];
    }

    /// Simulated time of the current frame in nanoseconds.
    pub fn timeNs(a: *const Agent) u64 {
        return @as(u64, a.frame) * std.time.ns_per_s / a.hz;
    }

    // Running a script

    /// Runs the steps due this frame and returns the input to inject before `tick`. The first frame is a warm-up so
    /// the game has laid out its screens; steps start on frame 1.
    pub fn pump(a: *Agent) []const Input {
        a.input_len = 0;
        if (profiler.enabled) a.capture_waiting = false;
        if (a.frame < 1) return &.{};
        if (live_on) if (a.control) |c| c.poll(a);
        const scripted = a.has_script and a.status == .running;
        // A script that ended outside this function (an input that could not be delivered, the frame cap) leaves its
        // fingers down: cancel them before anything else.
        a.takeScriptFingers();
        if (!scripted and !a.listening()) return a.inputs[0..a.input_len];
        if (a.release) |key| {
            a.emit(.{ .key_up = key });
            a.release = null;
        }
        if (a.pad_release) |button| {
            a.emit(.{ .pad = .{ .button = .{ .button = button, .down = false } } });
            a.pad_release = null;
        }
        if (!scripted) {
            if (live_on) if (a.control) |c| c.drive(a);
            return a.inputs[0..a.input_len];
        }
        if (a.frame -| a.script_start > a.max_frames) {
            a.fail("not finished after {d} frames (max_frames)", .{a.max_frames});
            return &.{};
        }
        while (a.status == .running) {
            if (a.current == null) {
                if (a.next >= a.steps.len) {
                    a.status = .passed;
                    a.cancel_script_fingers = true;
                    break;
                }
                a.current = a.steps[a.next];
                a.current_index = a.next;
                a.kind = @tagName(std.meta.activeTag(a.steps[a.next]));
                a.next += 1;
                a.phase = 0;
                a.count = 0;
            }
            if (!a.run(a.current.?)) break;
        }
        a.takeScriptFingers();
        return a.inputs[0..a.input_len];
    }

    /// Call after the frame: fails a requested shot the game did not capture, then advances the frame counter.
    pub fn endFrame(a: *Agent) void {
        if (a.shot_pending and a.status == .running) {
            a.shot_pending = false;
            a.fail("the game did not capture the frame; call host.agent.captureFrame from frame()", .{});
        }
        if (capture_on) a.media.endFrame() catch |failure| a.mediaFailed(failure);
        a.frame +%= 1;
        if (live_on) {
            if (a.control) |c| {
                // A live script is over once its frame is: input it injected last may still fail on delivery.
                if (a.script_live and a.status != .running) c.scriptDone(a);
                c.endFrame(a);
            }
        }
    }

    fn plugPad(a: *Agent) void {
        if (a.pad_on) return;
        a.pad_on = true;
        a.emit(.{ .pad = .connect });
    }

    fn emit(a: *Agent, input: Input) void {
        std.debug.assert(a.input_len < max_inputs);
        a.inputs[a.input_len] = input;
        a.input_len += 1;
    }

    fn fail(a: *Agent, comptime fmt: []const u8, args: anytype) void {
        a.cancelOwnedCapture();
        const text = std.fmt.bufPrint(&a.reason, fmt, args) catch a.reason[0..];
        a.reason_len = text.len;
        a.current = null;
        // A live command's failure is the reply to it; nothing else has failed.
        if (a.live_step) {
            a.step_failed = true;
            return;
        }
        a.status = .failed;
        a.cancel_script_fingers = true;
        if (!a.script_live) a.exit_failed = true;
        std.debug.print("script {s} step {d} ({s}): {s}\n", .{ a.script_name, a.current_index + 1, a.kind, text });
    }

    // Live commands: one step at a time through `run`, the code the script loop uses.

    /// Starts `step` as the current step. Call only when no script runs and no live step is current.
    pub fn beginLive(a: *Agent, step: Step) void {
        std.debug.assert(a.current == null);
        a.current = step;
        a.kind = @tagName(std.meta.activeTag(step));
        a.phase = 0;
        a.count = 0;
        a.live_step = true;
        a.step_failed = false;
    }

    /// Runs the live step for this frame. `done_next_frame` means it injected input or asked for a shot this frame and
    /// has nothing more to do; the host delivers that and the frame ends before the answer is known.
    pub fn runLive(a: *Agent) Live {
        const step = a.current orelse return .done;
        const more = a.run(step);
        if (a.step_failed) return .failed;
        if (a.current != null) return .running;
        return if (more) .done else .done_next_frame;
    }

    pub fn endLive(a: *Agent) void {
        a.live_step = false;
        a.step_failed = false;
    }

    /// Drops the current step (live control's `cancel`, or its client left). A press in progress is cancelled, so the
    /// game's pointer is not left down and the gesture completes nothing.
    pub fn cancelStep(a: *Agent) void {
        a.cancelOwnedCapture();
        if (a.current) |step| switch (step) {
            .tap, .long_press, .drag => if (a.phase == 1) a.emit(.pointer_cancel),
            // The step moves these fingers: leave none of them down.
            .finger_move, .fingers, .pinch => if (a.phase == 1) {
                for (a.finger_legs[0..a.finger_leg_count]) |leg| if (a.isHeld(leg.index)) a.emitFinger(leg.index, .cancel, leg.to);
            },
            else => {},
        };
        a.current = null;
        a.endLive();
    }

    /// For the host: input that cannot be delivered fails the step that sent it.
    pub fn failInput(a: *Agent, comptime fmt: []const u8, args: anytype) void {
        a.fail(fmt, args);
    }

    fn note(a: *Agent, comptime fmt: []const u8, args: anytype) []const u8 {
        return std.fmt.bufPrint(&a.scratch, fmt, args) catch a.scratch[0..];
    }

    fn cancelOwnedCapture(a: *Agent) void {
        if (a.capture) |handle| handle.cancel();
        a.capture = null;
        if (profiler.enabled) {
            a.capture_waiting = false;
            a.capture_wait_started_ns = null;
        }
    }

    /// Keeps the publication deadline active even when SDL skips rendering.
    pub fn pollCaptureDeadline(a: *Agent) void {
        if (!profiler.enabled) return;
        const handle = a.capture orelse return;
        if (handle.status() != .pending or !handle.submitted()) return;
        a.waitForCapture(sdl.SDL_GetTicksNS());
        if (live_on and a.script_live and a.status == .failed) {
            if (a.control) |c| c.scriptDone(a);
        }
    }

    pub fn captureWriterStalled(a: *const Agent) bool {
        if (!profiler.enabled) return false;
        const handle = a.capture_timed_out orelse return false;
        return handle.status() == .pending;
    }

    fn waitForCapture(a: *Agent, now: u64) void {
        const start = a.capture_wait_started_ns orelse now;
        if (now -| start >= capture_timeout_s * std.time.ns_per_s) {
            a.capture_timed_out = a.capture;
            a.fail("profiler capture publication timed out after {d} seconds", .{capture_timeout_s});
            return;
        }
        a.capture_wait_started_ns = start;
        a.capture_waiting = true;
    }

    /// True when the step is done and the next one may start in this frame; false ends the frame's work.
    fn run(a: *Agent, step: Step) bool {
        switch (step) {
            .wait_frames => |n| return a.wait(n),
            .wait_seconds => |s| return a.wait(std.math.lossyCast(u32, @round(s * @as(f32, @floatFromInt(a.hz))))),
            .tap => |t| return a.pressStep(t, t, 1, false),
            .long_press => |p| return a.pressStep(p.target, p.target, p.frames, false),
            .drag => |d| return a.pressStep(d.from, d.to, d.frames, true),
            .finger_down => |f| {
                if (a.isHeld(f.finger)) return a.failFalse("finger {d} is already down", .{f.finger});
                const at = a.resolve(f.at, true) orelse return false;
                a.emitFinger(f.finger, .down, at);
            },
            .finger_move => |m| {
                if (a.phase == 0) {
                    if (!a.isHeld(m.finger)) return a.failFalse("finger {d} is not down", .{m.finger});
                    const to = a.resolve(m.to, false) orelse return false;
                    a.finger_legs[0] = .{ .index = m.finger, .from = a.finger_pos[m.finger], .to = to, .up = false };
                    a.finger_leg_count = 1;
                    a.phase = 1;
                    a.count = 0;
                }
                return a.moveFingers(m.frames);
            },
            .finger_up => |f| {
                if (!a.isHeld(f.finger)) return a.failFalse("finger {d} is not down", .{f.finger});
                a.emitFinger(f.finger, .up, a.finger_pos[f.finger]);
            },
            .finger_cancel => |f| {
                if (!a.isHeld(f)) return a.failFalse("finger {d} is not down", .{f});
                a.emitFinger(f, .cancel, a.finger_pos[f]);
            },
            .fingers => |f| {
                if (a.phase == 0) {
                    var downs: u8 = 0;
                    a.finger_leg_count = 0;
                    for (f.tracks) |t| {
                        var from: Vec2 = undefined;
                        if (t.from) |start| {
                            if (a.isHeld(t.finger)) return a.failFalse("finger {d} is already down: drop its from", .{t.finger});
                            from = a.resolve(start, true) orelse return false;
                            downs += 1;
                        } else {
                            if (!a.isHeld(t.finger)) return a.failFalse("finger {d} is not down: give its track a from", .{t.finger});
                            from = a.finger_pos[t.finger];
                        }
                        const to = a.resolve(t.to, false) orelse return false;
                        a.finger_legs[a.finger_leg_count] = .{ .index = t.finger, .from = from, .to = to, .up = t.up };
                        a.finger_leg_count += 1;
                    }
                    for (f.tracks, a.finger_legs[0..a.finger_leg_count]) |t, leg| if (t.from != null) a.emitFinger(leg.index, .down, leg.from);
                    a.phase = 1;
                    a.count = 0;
                    if (downs > 0) return false;
                }
                return a.moveFingers(f.frames);
            },
            .pinch => |p| {
                if (a.phase == 0) {
                    if (a.isHeld(0) or a.isHeld(1)) return a.failFalse("pinch needs fingers 0 and 1 to be up", .{});
                    const c = a.resolve(p.center, true) orelse return false;
                    a.finger_legs[0] = .{ .index = 0, .from = .{ .x = c.x - p.from / 2, .y = c.y }, .to = .{ .x = c.x - p.to / 2, .y = c.y }, .up = true };
                    a.finger_legs[1] = .{ .index = 1, .from = .{ .x = c.x + p.from / 2, .y = c.y }, .to = .{ .x = c.x + p.to / 2, .y = c.y }, .up = true };
                    a.finger_leg_count = 2;
                    a.emitFinger(0, .down, a.finger_legs[0].from);
                    a.emitFinger(1, .down, a.finger_legs[1].from);
                    a.phase = 1;
                    a.count = 0;
                    return false;
                }
                return a.moveFingers(p.frames);
            },
            .hover => |t| a.emit(.{ .hover = a.resolve(t, false) orelse return false }),
            .wheel => |w| a.emit(.{ .wheel = .{ .position = a.resolve(w.target, false) orelse return false, .dx = w.dx, .dy = w.dy } }),
            .key => |k| {
                a.emit(.{ .key = k });
                const sdl_key = host.app.keyToSdl(k.key, k.shift, k.ctrl, k.alt);
                a.release = .{ .code = sdl_key.code, .mod = sdl_key.mod };
            },
            .key_raw => |k| {
                a.emit(.{ .key_raw = k });
                a.release = k;
            },
            .pad => |q| switch (q) {
                .connect => {
                    if (!a.pad_on) a.emit(.{ .pad = .connect });
                    a.pad_on = true;
                },
                .disconnect => {
                    if (a.pad_on) a.emit(.{ .pad = .disconnect });
                    a.pad_on = false;
                },
                .button => |b| {
                    a.plugPad();
                    a.emit(.{ .pad = .{ .button = .{ .button = b, .down = true } } });
                    a.pad_release = b;
                },
                .button_down => |b| {
                    a.plugPad();
                    a.emit(.{ .pad = .{ .button = .{ .button = b, .down = true } } });
                },
                .button_up => |b| {
                    a.plugPad();
                    a.emit(.{ .pad = .{ .button = .{ .button = b, .down = false } } });
                },
                .axis => |m| {
                    a.plugPad();
                    a.emit(.{ .pad = .{ .axis = .{ .axis = m.axis, .value = m.value } } });
                },
            },
            .text => |t| a.emit(.{ .text = t }),
            .wait_until => |w| {
                const unmet = switch (a.checkWait(w)) {
                    .holds => return a.done(),
                    .unmet => |reason| reason,
                    // A path or value that cannot be right will not become right by waiting.
                    .broken => |reason| {
                        a.fail("{s}", .{reason});
                        return false;
                    },
                };
                if (a.count >= w.timeout_frames) {
                    a.fail("timed out after {d} frames: {s}", .{ w.timeout_frames, unmet });
                    return false;
                }
                a.count += 1;
                return false;
            },
            .expect => |e| {
                const unmet = switch (e) {
                    .visible => |p| a.check(.visible, p, ""),
                    .not_visible => |p| a.check(.hidden, p, ""),
                    .exists => |p| a.check(.exists, p, ""),
                    .text => |t| a.check(.text, t.path, t.equals),
                    .budget => |b| a.checkBudget(b),
                    .world => |c| switch (a.checkWorld(c)) {
                        .holds => null,
                        .unmet, .broken => |reason| reason,
                    },
                    .query => a.note("a query was not resolved by script.parse", .{}),
                    .query_cond => |q| switch (a.checkQuery(q)) {
                        .holds => null,
                        .unmet, .broken => |reason| reason,
                    },
                };
                if (unmet) |reason| {
                    a.fail("{s}", .{reason});
                    return false;
                }
                return a.done();
            },
            .shot => |path| {
                _ = a.requestShot(path) orelse {
                    a.fail("the shot path is too long, absolute, or has a .. component; use a relative path under --gk-out", .{});
                    return false;
                };
            },
            .media_start => |m| {
                if (comptime !capture_on) {
                    a.fail("media_start: " ++ capture_off_message, .{});
                    return false;
                }
                if (a.media.active) {
                    a.fail("a capture is already running; end it with media_stop", .{});
                    return false;
                }
                if (a.fixed_hz == null) {
                    a.fail("capture needs a fixed step (--gk-fixed-step, or a script run)", .{});
                    return false;
                }
                var buf: [media.max_dir + 1]u8 = undefined;
                const dir = a.outPath(&buf, m.dir) orelse {
                    a.fail("the capture directory is too long", .{});
                    return false;
                };
                a.media.start(a.gpa, a.hz, dir, .{ .dir = dir, .every = m.every, .video = m.video, .audio = m.audio }) catch |failure| {
                    a.fail("media_start failed: {s} {s}", .{ hostlog.errorText(failure), sdl.SDL_GetError() });
                    return false;
                };
                a.media_from_script = true;
                return a.done();
            },
            .media_stop => {
                if (comptime !capture_on) {
                    a.fail("media_stop: " ++ capture_off_message, .{});
                    return false;
                }
                if (!a.media.active) {
                    a.fail("media_stop without a running capture", .{});
                    return false;
                }
                a.stopMedia() catch |failure| {
                    a.fail("media_stop failed: {s} {s}", .{ hostlog.errorText(failure), sdl.SDL_GetError() });
                    return false;
                };
                return a.done();
            },
            .capture => |request| {
                if (!profiler.enabled) {
                    a.fail("the profiler is not compiled in; build with -Dprofiler=true", .{});
                    return false;
                }
                if (a.phase == 0) {
                    a.capture = profiler.startCapture(request, a.captureDir(), null) catch |failure| {
                        a.fail("profiler capture failed: {s}", .{hostlog.errorText(failure)});
                        return false;
                    };
                    a.phase = 1;
                    return false;
                }
                const handle = a.capture.?;
                switch (handle.status()) {
                    .idle => {
                        a.fail("profiler capture stopped before completion", .{});
                        return false;
                    },
                    .pending => {
                        if (handle.submitted()) a.waitForCapture(sdl.SDL_GetTicksNS());
                        return false;
                    },
                    .ready => {
                        a.capture = null;
                        a.capture_wait_started_ns = null;
                        return a.done();
                    },
                    .failed => {
                        a.fail("profiler capture failed: {s}", .{hostlog.errorText(handle.failure().?)});
                        return false;
                    },
                }
            },
            .call => |c| {
                if (a.findAction(c.name)) |action| {
                    var writer: std.Io.Writer = .fixed(action.script_reply);
                    action.run(action.userdata, c.args, &writer) catch |failure| {
                        a.fail("action \"{s}\" failed: {s}", .{ c.name, if (failure == error.WriteFailed) "reply_too_large" else hostlog.errorText(failure) });
                        return false;
                    };
                    const ok = actionReplyOk(writer.buffered()) orelse {
                        a.fail("action \"{s}\" returned an invalid reply", .{c.name});
                        return false;
                    };
                    if (!ok) {
                        a.fail("action \"{s}\" returned ok:false", .{c.name});
                        return false;
                    }
                    return a.done();
                }
                const command = for (a.commands[0..a.command_count]) |cmd| {
                    if (std.mem.eql(u8, cmd.name, c.name)) break cmd;
                } else {
                    if (std.mem.startsWith(u8, c.name, "tune.") or std.mem.eql(u8, c.name, "tune"))
                        a.fail("no command \"{s}\" is registered: the dev tools are not attached (needs -Dagent-control and a game that attaches `Dev`; engine.devtools attaches none in an engine run with no host). --tune-file is not needed", .{c.name})
                    else
                        a.fail("no command \"{s}\" is registered", .{c.name});
                    return false;
                };
                command.run(command.userdata, c.args) catch |failure| {
                    a.fail("command \"{s}\" failed: {s}", .{ c.name, hostlog.errorText(failure) });
                    return false;
                };
                return a.done();
            },
            .clip => |c| return a.clipStep(c),
            .log => |m| {
                std.debug.print("{s}: {s}\n", .{ if (a.live_step) "agent" else a.script_name, m });
                if (live_on) control.logLine(m);
                return a.done();
            },
            .quit => {
                a.status = .passed;
                a.cancel_script_fingers = true;
            },
        }
        a.current = null;
        return false;
    }

    /// Whether `path` may name a shot: relative, with no `..` component, so a shot lands under `--gk-out` (or the working directory).
    pub fn shotPathOk(path: []const u8) bool {
        if (path.len == 0 or std.fs.path.isAbsolute(path)) return false;
        var parts = std.mem.tokenizeAny(u8, path, "/\\");
        while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
        return true;
    }

    /// Asks for a PNG of the frame drawn next (what a script's `shot` step and the live `shot` command do), written when the game
    /// calls `captureFrame` for it. `path` is relative with no `..` (`shotPathOk`) and lands under `--gk-out`. Returns the resolved
    /// path, valid until the next shot request, or null when the path is not allowed or does not fit. A second request in the same
    /// frame replaces the first. The engine's `gallery` plugin uses it.
    pub fn requestShot(a: *Agent, path: []const u8) ?[:0]const u8 {
        if (!shotPathOk(path)) return null;
        const written = a.outPath(a.shot_buf[0..a.shot_buf.len], path) orelse return null;
        a.shot_buf[written.len] = 0;
        a.shot_len = written.len;
        a.shot_pending = true;
        return a.shot_buf[0..written.len :0];
    }

    /// `requestShot` for a path under `captureDir()`, the folder the history repro files and play-test marks go in: `rel` is
    /// relative with no `..`, as for `requestShot`.
    pub fn requestCaptureShot(a: *Agent, rel: []const u8) ?[:0]const u8 {
        if (!shotPathOk(rel)) return null;
        const written = std.fmt.bufPrint(a.shot_buf[0..a.shot_buf.len], "{s}/{s}", .{ a.captureDir(), rel }) catch return null;
        a.shot_buf[written.len] = 0;
        a.shot_len = written.len;
        a.shot_pending = true;
        return a.shot_buf[0..written.len :0];
    }

    /// `path` as a shot would resolve it: absolute, or under `--gk-out`.
    fn outPath(a: *const Agent, buf: []u8, path: []const u8) ?[]const u8 {
        if (std.fs.path.isAbsolute(path) or std.mem.eql(u8, a.out_dir, ".")) {
            if (path.len > buf.len) return null;
            @memcpy(buf[0..path.len], path);
            return buf[0..path.len];
        }
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ a.out_dir, path }) catch null;
    }

    /// Ends a running capture and says what it wrote. The files are closed even on error.
    fn stopMedia(a: *Agent) !void {
        if (comptime !capture_on) return;
        a.media_from_script = false;
        const dir = a.media.dir[0..a.media.dir_len];
        const summary = (try a.media.stop()) orelse return;
        std.debug.print("capture {s}: {d} images, {d} audio frames\n", .{ dir, summary.images, summary.audio_frames });
    }

    /// Ends the capture at the end of the run (the host calls it before reading `exitCode`): a capture that cannot be
    /// finished fails the run.
    pub fn endMedia(a: *Agent) void {
        a.stopMedia() catch |failure| a.captureFailed("capture failed to finish: {s} {s}", .{ hostlog.errorText(failure), sdl.SDL_GetError() });
    }

    /// A capture failure no script step owns (`--gk-capture`, or the end of the run): it fails the run and stops it
    /// unless live control keeps the game up. A live script's run is not failed by it.
    fn captureFailed(a: *Agent, comptime fmt: []const u8, args: anytype) void {
        std.debug.print("gk: " ++ fmt ++ "\n", args);
        if (!a.script_live) a.exit_failed = true;
        if (!a.listening()) a.stop_requested = true;
    }

    /// A frame's capture failed: the capture is over. A running script fails at its current step; with no script the
    /// failure is the capture's own, not a live command's.
    fn mediaFailed(a: *Agent, failure: anyerror) void {
        if (comptime !capture_on) return;
        _ = a.media.stop() catch {};
        a.media_from_script = false;
        if (a.has_script and a.status == .running) {
            a.fail("media capture failed: {s} {s}", .{ hostlog.errorText(failure), sdl.SDL_GetError() });
        } else a.captureFailed("capture failed: {s} {s}", .{ hostlog.errorText(failure), sdl.SDL_GetError() });
    }

    fn failFalse(a: *Agent, comptime fmt: []const u8, args: anytype) bool {
        a.fail(fmt, args);
        return false;
    }

    fn isHeld(a: *const Agent, index: u8) bool {
        return a.held_fingers & (@as(u16, 1) << @intCast(index)) != 0;
    }

    fn emitFinger(a: *Agent, index: u8, phase: host.input.FingerPhase, pos: Vec2) void {
        const bit = @as(u16, 1) << @intCast(index);
        switch (phase) {
            .down => a.held_fingers |= bit,
            .move => {},
            .up, .cancel => a.held_fingers &= ~bit,
        }
        if (phase != .cancel) a.finger_pos[index] = pos;
        a.emit(.{ .finger = .{ .index = index, .phase = phase, .pos = pos } });
    }

    fn takeScriptFingers(a: *Agent) void {
        if (!a.cancel_script_fingers) return;
        a.cancel_script_fingers = false;
        a.cancelHeldFingers();
    }

    /// The host dropped these agent fingers (bit n is finger n): focus loss, minimize or background cancelled them.
    pub fn forgetFingers(a: *Agent, mask: u16) void {
        a.held_fingers &= ~mask;
    }

    /// Cancels every finger the agent holds (the end of a script).
    fn cancelHeldFingers(a: *Agent) void {
        for (0..max_fingers) |i| if (a.isHeld(@intCast(i))) a.emitFinger(@intCast(i), .cancel, a.finger_pos[i]);
    }

    /// One frame of the current legs' straight-line move over `frames` frames; the last frame lifts the legs that go up.
    fn moveFingers(a: *Agent, frames: u32) bool {
        a.count += 1;
        const last = a.count >= frames;
        const t = @as(f32, @floatFromInt(a.count)) / @as(f32, @floatFromInt(frames));
        for (a.finger_legs[0..a.finger_leg_count]) |leg| {
            const pos: Vec2 = if (last) leg.to else .{ .x = leg.from.x + (leg.to.x - leg.from.x) * t, .y = leg.from.y + (leg.to.y - leg.from.y) * t };
            a.emitFinger(leg.index, .move, pos);
        }
        if (last) {
            for (a.finger_legs[0..a.finger_leg_count]) |leg| if (leg.up) a.emitFinger(leg.index, .up, leg.to);
            a.current = null;
        }
        return false;
    }

    /// The registered screen and the instance root (null for the screen's own) a clip is meant for: the node `on` names, or
    /// else the first screen whose document has a clip `name`. Failures are recorded and return null.
    fn clipOwner(a: *Agent, c: format.ClipStep) ?struct { screen: *ui.Screen, on: ?ui.tree.Id } {
        if (c.on) |path| {
            const found = a.find(path) orelse {
                a.fail("clip \"{s}\": no node \"{s}\"", .{ c.name, path });
                return null;
            };
            return .{ .screen = found.screen, .on = found.id };
        }
        for (a.screens.items) |entry| {
            if (entry.screen.hasClip(c.name, null)) return .{ .screen = entry.screen, .on = null };
        }
        a.fail("clip \"{s}\": no screen has a clip of that name that plays on its own", .{c.name});
        return null;
    }

    /// `play` starts the clip and leaves it to the game's time. `seek` poses it and holds it there, starting it paused when
    /// it does not play yet, so a shot after it shows that time whatever the frame rate.
    fn clipStep(a: *Agent, c: format.ClipStep) bool {
        const owner = a.clipOwner(c) orelse return false;
        const screen = owner.screen;
        const handle = switch (c.action) {
            .play => screen.playNamed(c.name, .{ .start_at = c.at, .speed = c.speed, .on = owner.on }),
            .seek => if (screen.clipHandle(c.name, owner.on)) |h| h else screen.playNamed(c.name, .{ .on = owner.on }),
        } catch |failure| {
            a.fail("clip \"{s}\": {s}", .{ c.name, hostlog.errorText(failure) });
            return false;
        };
        if (c.action == .seek) {
            screen.pause(handle) catch {};
            screen.seek(handle, c.at orelse 0, .{}) catch |failure| {
                a.fail("clip \"{s}\": {s}", .{ c.name, hostlog.errorText(failure) });
                return false;
            };
        }
        return a.done();
    }

    fn done(a: *Agent) bool {
        a.current = null;
        return true;
    }

    fn wait(a: *Agent, frames: u32) bool {
        if (a.count >= frames) return a.done();
        a.count += 1;
        return false;
    }

    /// Down in this frame, then (for a drag) a move per frame, then up `frames` frames after the down.
    fn pressStep(a: *Agent, from: Target, to: Target, frames: u32, moves: bool) bool {
        if (a.phase == 0) {
            const start = a.resolve(from, true) orelse return false;
            const end = if (moves) (a.resolve(to, false) orelse return false) else start;
            a.press = .{ .from = start, .to = end, .frames = frames, .moves = moves };
            a.phase = 1;
            a.count = 0;
            a.emit(.{ .pointer_down = start });
            return false;
        }
        a.count += 1;
        const p = a.press;
        if (a.count < frames) {
            if (p.moves) {
                const t = @as(f32, @floatFromInt(a.count)) / @as(f32, @floatFromInt(frames));
                a.emit(.{ .pointer_move = .{ .x = p.from.x + (p.to.x - p.from.x) * t, .y = p.from.y + (p.to.y - p.from.y) * t } });
            }
        } else {
            if (p.moves) a.emit(.{ .pointer_move = p.to });
            a.emit(.{ .pointer_up = p.to });
            a.current = null;
        }
        return false;
    }

    // Looking at the UI

    /// A path starting with a registered screen's name addresses that screen; unnamed screens take the whole path.
    pub fn find(a: *const Agent, path: []const u8) ?Found {
        for (a.screens.items) |entry| {
            const rest = if (entry.name) |name| strip(path, name) orelse continue else path;
            if (entry.screen.runtime.find(rest)) |id| return .{ .screen = entry.screen, .id = id };
        }
        return null;
    }

    fn strip(path: []const u8, name: []const u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, path, name)) return null;
        if (path.len == name.len) return "";
        return if (path[name.len] == '/') path[name.len + 1 ..] else null;
    }

    /// Drawable pixels for a target: the centre of the node's rect through the screen's layout mapping.
    /// Failures are recorded and return null. A press must not land on an unrelated node drawn over the target.
    pub fn resolve(a: *Agent, t: Target, press: bool) ?Vec2 {
        const path = t.path orelse return .{ .x = t.x.?, .y = t.y.? };
        const found = a.find(path) orelse {
            if (a.pointer_targets) |targets| {
                if (targets.resolve(targets.userdata, path, press)) |point| return point;
            }
            a.fail("node \"{s}\" does not exist", .{path});
            return null;
        };
        const info = found.screen.read(found.id) catch |failure| {
            a.fail("cannot lay out \"{s}\": {s}", .{ path, hostlog.errorText(failure) });
            return null;
        };
        if (!info.visible) {
            a.fail("node \"{s}\" is not visible", .{path});
            return null;
        }
        if (info.rect.w <= 0 or info.rect.h <= 0) {
            a.fail("node \"{s}\" has no area", .{path});
            return null;
        }
        const rt = &found.screen.runtime;
        const centre = ui.layout.canvasToDevice(rt, .{ info.rect.x + info.rect.w / 2, info.rect.y + info.rect.h / 2 });
        if (press) {
            // Screens are registered front to back: a front screen's node over the target covers it, though its
            // root is only the canvas. In the target's own screen the hit must be the target or inside it; an
            // ancestor or nothing means a clip hides the centre, and the search stops there, not behind it.
            for (a.screens.items) |entry| {
                const entry_rt = &entry.screen.runtime;
                const hit = entry.screen.hitTest(centre[0], centre[1], null) catch null;
                if (entry.screen == found.screen) {
                    const id = hit orelse {
                        a.fail("node \"{s}\" is not hittable at its centre (clipped)", .{path});
                        return null;
                    };
                    if (contains(entry_rt, found.id, id)) break;
                    if (contains(entry_rt, id, found.id)) {
                        a.fail("node \"{s}\" is not hittable at its centre (clipped)", .{path});
                    } else {
                        a.fail("\"{s}\" is covered at its centre by \"{s}\"", .{ path, entry_rt.readNode(id).?.p.name });
                    }
                    return null;
                }
                const id = hit orelse continue;
                if (entry_rt.slot(id).? == 0) continue;
                a.fail("\"{s}\" is covered at its centre by \"{s}\"", .{ path, entry_rt.readNode(id).?.p.name });
                return null;
            }
        }
        return .{ .x = centre[0], .y = centre[1] };
    }

    /// Whether `inner` is `outer` or one of its descendants.
    fn contains(rt: *const ui.tree.Tree, outer: ui.tree.Id, inner: ui.tree.Id) bool {
        const target = rt.slot(outer) orelse return false;
        var index: ?ui.tree.Index = rt.slot(inner);
        while (index) |i| : (index = rt.nodes[i].parent) if (i == target) return true;
        return false;
    }

    /// The text a node shows now: a literal, or a key through the active locale. Null for rich text and non-text nodes.
    pub fn textOf(a: *const Agent, path: []const u8) ?[]const u8 {
        return textOfId(a.find(path) orelse return null);
    }

    pub fn textOfId(found: Found) ?[]const u8 {
        const rt = &found.screen.runtime;
        const style = (rt.readNode(found.id) orelse return null).p.text orelse return null;
        return switch (style.str) {
            .literal => |s| s,
            .key => |k| if (rt.localize) |loc| loc.lookup(loc.ptr, k) else k,
            else => null,
        };
    }

    pub fn findAction(a: *const Agent, name: []const u8) ?Action {
        for (a.actions[0..a.action_count]) |action| {
            if (std.mem.eql(u8, action.name, name)) return action;
        }
        return null;
    }

    pub fn findCommand(a: *const Agent, name: []const u8) ?Command {
        for (a.commands[0..a.command_count]) |command| {
            if (std.mem.eql(u8, command.name, name)) return command;
        }
        return null;
    }

    /// Null when the budget holds over the profiler's recent frames, else what was measured.
    pub fn checkBudget(a: *Agent, b: format.Budget) ?[]const u8 {
        if (!profiler.enabled) return "the profiler is not compiled in; build with -Dprofiler=true";
        const got = profiler.global.measure(b.metric, b.agg, b.frames) catch |failure| return switch (failure) {
            error.NoFrames => a.note("no frame has been measured for {s} yet; wait a few frames first", .{b.metric}),
            error.UnknownMetric => a.note("unknown metric name: {s}", .{b.metric}),
            error.DataDropped => a.note("budget unavailable for {s}: data dropped", .{b.metric}),
            error.Unavailable => a.note("budget unavailable for {s}: hardware counters are not available ({s})", .{ b.metric, profiler.hardwareReason() }),
        };
        if (b.op.holds(got, b.value)) return null;
        const frames = if (b.agg == .last) 1 else @min(b.frames, profiler.global.count());
        return a.note("budget broken: {s} {s} over {d} frame{s} is {d:.3}, expected {s} {d}", .{ b.metric, @tagName(b.agg), frames, if (frames == 1) "" else "s", got, b.op.symbol(), b.value });
    }

    /// Null when the condition holds, else why not.
    fn check(a: *Agent, cond: Cond, path: []const u8, want: []const u8) ?[]const u8 {
        const found = a.find(path) orelse return if (cond == .hidden) null else a.note("node \"{s}\" does not exist", .{path});
        switch (cond) {
            .exists => return null,
            .visible, .hidden => {
                const info = found.screen.read(found.id) catch |failure| return a.note("cannot lay out \"{s}\": {s}", .{ path, hostlog.errorText(failure) });
                if (cond == .visible) return if (info.visible) null else a.note("node \"{s}\" is not visible", .{path});
                return if (!info.visible) null else a.note("node \"{s}\" is visible", .{path});
            },
            .text => {
                const got = a.textOf(path) orelse return a.note("node \"{s}\" has no readable text", .{path});
                return if (std.mem.eql(u8, got, want)) null else a.note("text of \"{s}\" is \"{s}\", expected \"{s}\"", .{ path, got, want });
            },
        }
    }

    /// `unmet` may hold later; `broken` (an unknown path, a value of the wrong kind, an unregistered query) never will.
    const Outcome = union(enum) { holds, unmet: []const u8, broken: []const u8 };

    fn fromNode(unmet: ?[]const u8) Outcome {
        return if (unmet) |reason| .{ .unmet = reason } else .holds;
    }

    /// Reads one World condition. A row that is not there yet (`units#3`) is unmet; a path that names nothing is broken.
    fn checkWorld(a: *Agent, c: format.WorldCond) Outcome {
        const access = a.world_access orelse return .{ .broken = "this game has no World the agent can read (it does not run on the engine Loop)" };
        const holds = access.check(access.userdata, c.path, c.op, c.target(), &a.world_diag) catch |failure| return switch (failure) {
            error.Absent => .{ .unmet = a.world_diag.text() },
            else => .{ .broken = a.world_diag.text() },
        };
        return if (holds) .holds else .{ .unmet = a.world_diag.text() };
    }

    fn checkQuery(a: *Agent, call: format.QueryCond) Outcome {
        const name = call.name;
        for (a.world_queries[0..a.world_query_count]) |q| {
            if (!std.mem.eql(u8, q.name, name)) continue;
            const holds = q.run(q.userdata, call.arg, &a.world_diag) catch return .{ .broken = a.note("query \"{s}\": {s}", .{ name, a.world_diag.text() }) };
            if (holds) return .holds;
            return .{ .unmet = if (call.arg.kind == .none)
                a.note("query \"{s}\" is false", .{name})
            else
                a.note("query \"{s}\" with arg {f} is false", .{ name, call.arg }) };
        }
        return .{ .broken = a.note("no World query \"{s}\" is registered (the game registers it with engine.worldQuery)", .{name}) };
    }

    fn checkWait(a: *Agent, w: format.WaitUntil) Outcome {
        if (w.world) |c| return a.checkWorld(c);
        if (w.query_cond) |q| return a.checkQuery(q);
        if (w.visible) |p| return fromNode(a.check(.visible, p, ""));
        if (w.hidden) |p| return fromNode(a.check(.hidden, p, ""));
        if (w.exists) |p| return fromNode(a.check(.exists, p, ""));
        const t = w.text_equals.?;
        return fromNode(a.check(.text, t.path, t.equals));
    }

    // Recording

    /// Call for every pointer event the host accepts. A no-op unless recording.
    pub fn recordDown(a: *Agent, pos: Vec2) void {
        if (comptime !capture_on) return;
        const r = &(a.recorder orelse return);
        r.down(a.frame, pos, a.nameAt(pos)) catch recordFailed();
    }

    /// `kind` is the pointer tracker's classification of the press, from `Tracker.up`.
    pub fn recordUp(a: *Agent, pos: Vec2, kind: host.input.InputType) void {
        if (comptime !capture_on) return;
        const r = &(a.recorder orelse return);
        r.up(a.frame, pos, kind) catch recordFailed();
    }

    /// Key repeats and bare modifier presses are not recorded: a script's `key` has no repeat, and modifiers travel
    /// in the `mod` of the key they modify.
    pub fn recordKey(a: *Agent, code: u32, mod: u16, repeat: bool) void {
        if (comptime !capture_on) return;
        const r = &(a.recorder orelse return);
        if (repeat) return;
        switch (code) {
            sdl.SDLK_LCTRL, sdl.SDLK_RCTRL, sdl.SDLK_LSHIFT, sdl.SDLK_RSHIFT, sdl.SDLK_LALT, sdl.SDLK_RALT, sdl.SDLK_LGUI, sdl.SDLK_RGUI => return,
            else => {},
        }
        r.key(a.frame, code, mod) catch recordFailed();
    }

    /// A real pad's event, as the step that replays it on the agent's pad. Events of the agent's own pad are not recorded.
    pub fn recordPad(a: *Agent, e: *const sdl.SDL_Event) void {
        if (comptime !capture_on) return;
        const r = &(a.recorder orelse return);
        const step: format.PadStep = switch (e.type) {
            sdl.SDL_EVENT_GAMEPAD_ADDED => if (e.gdevice.which == host.pad.agent_id) return else .connect,
            sdl.SDL_EVENT_GAMEPAD_REMOVED => if (e.gdevice.which == host.pad.agent_id) return else .disconnect,
            sdl.SDL_EVENT_GAMEPAD_BUTTON_DOWN, sdl.SDL_EVENT_GAMEPAD_BUTTON_UP => blk: {
                if (e.gbutton.which == host.pad.agent_id) return;
                const button = std.enums.fromInt(host.pad.Button, e.gbutton.button) orelse return;
                break :blk if (e.gbutton.down) .{ .button_down = button } else .{ .button_up = button };
            },
            sdl.SDL_EVENT_GAMEPAD_AXIS_MOTION => blk: {
                if (e.gaxis.which == host.pad.agent_id) return;
                const axis = std.enums.fromInt(host.pad.Axis, e.gaxis.axis) orelse return;
                break :blk .{ .axis = .{ .axis = axis, .value = std.math.clamp(@as(f32, @floatFromInt(e.gaxis.value)) / 32767, -1, 1) } };
            },
            else => return,
        };
        r.pad(a.frame, step) catch recordFailed();
    }

    pub fn recordText(a: *Agent, bytes: []const u8) void {
        if (comptime !capture_on) return;
        const r = &(a.recorder orelse return);
        r.text(a.frame, bytes) catch recordFailed();
    }

    fn recordFailed() void {
        sdl.SDL_Log("GabKit agent: recording ran out of memory; the script is incomplete");
    }

    /// The path of the frontmost node under `pos` when it names that node uniquely, else null.
    fn nameAt(a: *Agent, pos: Vec2) ?[]const u8 {
        for (a.screens.items) |entry| {
            const rt = &entry.screen.runtime;
            const hit = (entry.screen.hitTest(pos.x, pos.y, null) catch continue) orelse continue;
            var index = rt.slot(hit) orelse continue;
            var end = a.name_buf.len;
            while (index != 0) {
                const name = rt.nodes[index].p.name;
                if (end < name.len + 1) return null;
                end -= name.len;
                @memcpy(a.name_buf[end..][0..name.len], name);
                end -= 1;
                a.name_buf[end] = '/';
                index = rt.nodes[index].parent orelse break;
            }
            if (end == a.name_buf.len) continue;
            var path: []const u8 = a.name_buf[end + 1 ..];
            if (entry.name) |name| {
                if (end < name.len + 1) return null;
                end -= name.len;
                @memcpy(a.name_buf[end..][0..name.len], name);
                a.name_buf[end + name.len] = '/';
                path = a.name_buf[end..];
            }
            const again = a.find(path) orelse return null;
            return if (again.screen == entry.screen and again.id == hit) path else null;
        }
        return null;
    }

    /// Writes the recording, if any, to `--gk-record`'s path. Call once at shutdown.
    pub fn finishRecording(a: *Agent) void {
        if (comptime !capture_on) return;
        a.writeRecording() catch {};
    }

    fn writeRecording(a: *Agent) error{RecordFailed}!void {
        if (comptime !capture_on) return;
        const r = &(a.recorder orelse return);
        var out: std.Io.Writer.Allocating = .init(a.gpa);
        defer out.deinit();
        r.write(&out.writer, a.seed) catch {
            a.complain("GabKit agent: recording ran out of memory; the script is incomplete\n", .{});
            return error.RecordFailed;
        };
        const pathz = a.gpa.dupeSentinel(u8, a.record_path, 0) catch {
            a.complain("GabKit agent: recording ran out of memory; the script is incomplete\n", .{});
            return error.RecordFailed;
        };
        defer a.gpa.free(pathz);
        if (!sdl.SDL_SaveFile(pathz.ptr, out.written().ptr, out.written().len)) {
            a.complain("gk: cannot write {s}: {s}\n", .{ a.record_path, sdl.SDL_GetError() });
            return error.RecordFailed;
        }
        std.debug.print("gk: recorded {d} steps to {s}\n", .{ r.steps.items.len, a.record_path });
    }

    /// Live control: records from now to `path`, written by `stopRecording`. False when the path does not fit.
    pub fn startRecording(a: *Agent, path: []const u8) bool {
        if (comptime !capture_on) return false;
        if (path.len > a.record_buf.len) return false;
        @memcpy(a.record_buf[0..path.len], path);
        a.record_path = a.record_buf[0..path.len];
        a.recorder = record.Recorder.init(a.gpa);
        // The recording replays from its own first frame.
        a.recorder.?.cursor = a.frame;
        return true;
    }

    /// Writes the recording and returns its step count; `reasonText` says why when it cannot.
    pub fn stopRecording(a: *Agent) error{RecordFailed}!usize {
        if (comptime !capture_on) return 0;
        const steps = (a.recorder orelse return 0).steps.items.len;
        try a.writeRecording();
        a.recorder.?.deinit();
        a.recorder = null;
        return steps;
    }
};

/// Call from `frame()` after presenting: while a capture runs (`media_start`, `--gk-capture`), writes this frame as an
/// image (docs/host.md "Capture video and audio"); and when a script asked for a shot this frame, renders `frame` again into an
/// offscreen target the size of the drawable and writes it as a PNG. Costs a flag test otherwise. Shots allocate, which
/// the zero-allocation rule exempts; the flag is the only per-frame cost.
pub fn captureFrame(ctx: *host.app.Context, drawer: *host.gpu.Drawer, frame: host.gpu.Frame) void {
    const a = &ctx.agent;
    if (capture_on) if (a.media.active) a.media.drawnFrame(ctx, drawer, frame) catch |failure| a.mediaFailed(failure);
    if (!a.shot_pending) return;
    a.shot_pending = false;
    const path = a.shot_buf[0..a.shot_len :0];
    writeShot(ctx, drawer, frame, path) catch |failure| a.fail("shot \"{s}\" failed: {s} {s}", .{ path, hostlog.errorText(failure), sdl.SDL_GetError() });
}

fn writeShot(ctx: *host.app.Context, drawer: *host.gpu.Drawer, frame: host.gpu.Frame, path: [:0]const u8) !void {
    if (std.fs.path.dirname(path)) |dir| {
        var buf: [1024:0]u8 = undefined;
        if (dir.len >= buf.len) return error.PathTooLong;
        @memcpy(buf[0..dir.len], dir);
        buf[dir.len] = 0;
        if (!sdl.SDL_CreateDirectory(&buf)) return error.CreateDirectory;
    }
    var target = try host.gpu.Offscreen.init(ctx.device, @intFromFloat(ctx.metrics.pixels[0]), @intFromFloat(ctx.metrics.pixels[1]));
    defer target.deinit();
    try media.renderAgain(drawer, target, frame);
    try target.writePng(std.heap.c_allocator, path);
}

/// Headless runs prefer Mesa's lavapipe: a software rasteriser claims the offscreen window's swapchain on any machine
/// and renders the same pixels everywhere. Only when the user has not chosen a Vulkan driver. Call before SDL starts.
pub fn applyHeadless() void {
    _ = sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE);
    _ = sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_AUDIO_DRIVER, "dummy", sdl.SDL_HINT_OVERRIDE);
    if (@import("builtin").os.tag != .linux) return;
    if (process_env.get("VK_DRIVER_FILES") != null or process_env.get("VK_ICD_FILENAMES") != null) return;
    const arch = @tagName(@import("builtin").cpu.arch);
    for ([_][]const u8{ "/usr/share/vulkan/icd.d", "/etc/vulkan/icd.d", "/usr/local/share/vulkan/icd.d" }) |dir| {
        var buf: [128:0]u8 = undefined;
        const found = std.fmt.bufPrint(&buf, "{s}/lvp_icd.{s}.json", .{ dir, arch }) catch return;
        buf[found.len] = 0;
        if (sdl.SDL_GetPathInfo(&buf, null)) {
            _ = sdl.SDL_setenv_unsafe("VK_DRIVER_FILES", &buf, 0);
            return;
        }
    }
}

// Tests

pub const TestUi = struct {
    engine: host.text.Engine,
    project: ui.Project,
    screen: ui.Screen,

    const nodes = [_]ui.uib.Node{
        .{ .end = 6, .component = null, .local = .{ .name = "Root" } },
        .{ .end = 2, .component = null, .local = .{ .name = "Box", .offset = .{ 10, 20 }, .size = .{ .w = .{ .px = 30 }, .h = .{ .px = 40 } } } },
        .{ .end = 3, .component = null, .local = .{
            .name = "Label",
            .offset = .{ 10, 70 },
            .size = .{ .w = .{ .px = 60 }, .h = .{ .px = 20 } },
            .text = .{ .style = "t", .str = .{ .literal = "3" } },
        } },
        .{ .end = 4, .component = null, .local = .{ .name = "Under", .offset = .{ 50, 20 }, .size = .{ .w = .{ .px = 30 }, .h = .{ .px = 40 } } } },
        .{ .end = 5, .component = null, .local = .{ .name = "Over", .offset = .{ 50, 20 }, .size = .{ .w = .{ .px = 30 }, .h = .{ .px = 40 } } } },
        .{ .end = 6, .component = null, .local = .{ .name = "Gone", .visible = false, .offset = .{ 10, 120 }, .size = .{ .w = .{ .px = 30 }, .h = .{ .px = 40 } } } },
    };

    pub fn init(t: *TestUi, pixels: [2]f32) !void {
        try t.initNodes(pixels, &nodes);
    }

    fn initNodes(t: *TestUi, pixels: [2]f32, tree_nodes: []const ui.uib.Node) !void {
        const a = std.testing.allocator;
        t.engine = try host.text.Engine.init(a, .failing, .{});
        errdefer t.engine.deinit();
        _ = try t.engine.addStyle(.{ .name = "t", .fonts = host.text.bundled_fonts[0..1], .size = 14 });
        t.project = .{
            .arena = .init(a),
            .model = .{
                .documents = &.{.{ .name = "Test", .kind = .screen, .canvas = .{ 100, 200 }, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} }},
                .nodes = tree_nodes,
                .textures = &.{},
            },
            .content_hash = 0,
        };
        t.screen = try t.project.create(a, "Test", .{ .pixels = pixels, .engine = t.engine.apiEngine() });
    }

    pub fn deinit(t: *TestUi) void {
        t.screen.deinit();
        t.project.deinit();
        t.engine.deinit();
    }
};

fn testAgent(ts: *TestUi, source: []const u8) !Agent {
    var a: Agent = .{ .hz = 60 };
    errdefer a.deinit();
    try a.setScript("test.zon", source);
    try a.addScreen(null, &ts.screen);
    return a;
}

test "a path target resolves to the node centre in drawable pixels, scaled and letterboxed" {
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    var a: Agent = .{};
    try a.addScreen(null, &ts.screen);
    const box: Target = .{ .path = "Box" };
    const p = a.resolve(box, true).?;
    try std.testing.expectEqual(Vec2{ .x = 50, .y = 80 }, p);
    try std.testing.expectEqual(ts.screen.runtime.find("Box"), (try ts.screen.hitTest(p.x, p.y, null)));

    // A wider drawable letterboxes the 100 x 200 canvas: the same node moves right by the margin.
    ts.screen.view = ui.layout.defaultView(&ts.screen.runtime, .{ 400, 400 });
    const wide = a.resolve(box, true).?;
    try std.testing.expectEqual(@as(f32, 150), wide.x);
    try std.testing.expectEqual(@as(f32, 80), wide.y);
    try std.testing.expectEqual(ts.screen.runtime.find("Box"), (try ts.screen.hitTest(wide.x, wide.y, null)));
    try std.testing.expectEqual(Vec2{ .x = 3, .y = 4 }, a.resolve(.{ .x = 3, .y = 4 }, true).?);
}

test "a screen name prefixes paths when given" {
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    var a: Agent = .{};
    try a.addScreen("Main", &ts.screen);
    try std.testing.expect(a.find("Main/Box") != null);
    try std.testing.expect(a.find("Main") != null);
    try std.testing.expect(a.find("Box") == null);
    try std.testing.expect(a.find("Mainly/Box") == null);
    a.removeScreen(&ts.screen);
    try std.testing.expect(a.find("Main/Box") == null);
}

/// A baked screen with clips, for the clip steps: `Hud` has the clips `drop` and `loopy`, and a component instance `Card` whose
/// document has the clip `pop`.
const ClipUi = struct {
    arena: std.heap.ArenaAllocator,
    bytes: []align(8) u8,
    project: ui.Project,
    screen: ui.Screen,

    const hud =
        \\.{ .name = "Hud", .kind = .screen, .canvas = .{ 100, 200 },
        \\  .root = .{ .name = "Root", .children = .{
        \\    .{ .name = "Box", .size = .{ .w = 40, .h = 40 } },
        \\    .{ .name = "Card", .instance = "Card" },
        \\  } },
        \\  .clips = .{
        \\    .drop = .{ .length = 1, .tracks = .{ .{ "Box", .offset_y, .{ .{ .dur = 1, .from = 0, .to = 100 } } } } },
        \\    .loopy = .{ .length = 1, .loop = true, .tracks = .{ .{ "Box", .rotation, .{ .{ .dur = 1, .from = 0, .to = 90 } } } } },
        \\    .intro = .{ .length = 0.5, .then = "outro", .tracks = .{ .{ "Box", .offset_x, .{ .{ .dur = 0.5, .from = 0, .to = 50 } } } } },
        \\    .outro = .{ .length = 1, .tracks = .{ .{ "Box", .scale, .{ .{ .dur = 1, .from = 1, .to = 2 } } } } },
        \\  },
        \\}
    ;
    const card =
        \\.{ .name = "Card", .kind = .component,
        \\  .root = .{ .name = "Card", .size = .{ .w = 10, .h = 10 }, .children = .{ .{ .name = "Face", .size = .{ .w = 10, .h = 10 } } } },
        \\  .clips = .{ .pop = .{ .length = 0.5, .tracks = .{ .{ "Face", .scale, .{ .{ .dur = 0.5, .from = 0, .to = 1 } } } } } },
        \\}
    ;

    fn init(c: *ClipUi) !void {
        const gpa = std.testing.allocator;
        c.arena = .init(gpa);
        errdefer c.arena.deinit();
        var diag: ui.zon.Diagnostics = .{ .arena = c.arena.allocator() };
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const palette = try ui.bake.readPalette(&diag, "palette.json", "{}");
        const inputs = [_]ui.bake.Input{
            .{ .path = "Hud.ui.zon", .document = try ui.zon.parse(gpa, "Hud.ui.zon", hud, &diag) },
            .{ .path = "Card.ui.zon", .document = try ui.zon.parse(gpa, "Card.ui.zon", card, &diag) },
        };
        const model = try ui.bake.build(gpa, &diag, std.testing.io, tmp.dir, &inputs, palette);
        c.bytes = try ui.uib.write(gpa, model);
        errdefer gpa.free(c.bytes);
        c.project = try ui.Project.load(gpa, c.bytes);
        errdefer c.project.deinit();
        c.screen = try c.project.create(gpa, "Hud", .{ .pixels = .{ 100, 200 } });
    }

    fn deinit(c: *ClipUi) void {
        c.screen.deinit();
        c.project.deinit();
        std.testing.allocator.free(c.bytes);
        c.arena.deinit();
    }
};

test "clip steps play a clip, pose it and hold it, on the screen or on a component instance" {
    var cu: ClipUi = undefined;
    try cu.init();
    defer cu.deinit();
    var a: Agent = .{ .hz = 60 };
    defer a.deinit();
    try a.setScript("clips.zon",
        \\.{ .steps = .{
        \\    .{ .clip = .{ .action = .seek, .name = "drop", .at = 0.5 } },
        \\    .{ .clip = .{ .name = "loopy", .at = 0.25 } },
        \\    .{ .clip = .{ .action = .seek, .name = "pop", .at = 0.25, .on = "Card" } },
        \\} }
    );
    try a.addScreen(null, &cu.screen);
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);
    try drive(&a, 10, &seen);
    try std.testing.expectEqual(Agent.Status.passed, a.status);
    const box = &cu.screen.runtime.nodes[cu.screen.runtime.slot(cu.screen.runtime.find("Box").?).?];
    // Seek poses the clip, holds it paused at that time and does not advance with the game.
    const drop = cu.screen.clipHandle("drop", null).?;
    try std.testing.expectEqual(ui.clip.Status.paused, cu.screen.clipStatus(drop).?);
    try std.testing.expectEqual(@as(f32, 0.5), cu.screen.clipTime(drop).?);
    _ = cu.screen.step(1);
    try std.testing.expectEqual(@as(f32, 0.5), cu.screen.clipTime(drop).?);
    try std.testing.expectEqual(@as(f32, 50), box.paint.dy);
    // Play starts at `at` and runs with the screen's step.
    const loopy = cu.screen.clipHandle("loopy", null).?;
    try std.testing.expectEqual(ui.clip.Status.playing, cu.screen.clipStatus(loopy).?);
    try std.testing.expectEqual(@as(f32, 0.25), cu.screen.clipTime(loopy).?);
    // A component instance's clip is found through its root node, and is not the screen's.
    const card = cu.screen.runtime.find("Card").?;
    try std.testing.expect(cu.screen.clipHandle("pop", card) != null);
    try std.testing.expect(cu.screen.clipHandle("pop", null) == null);
    try std.testing.expect(cu.screen.hasClip("pop", card) and !cu.screen.hasClip("pop", null));
}

/// Runs `script` against the screen of `cu` until it passes.
fn runClipScript(cu: *ClipUi, script: [:0]const u8) !void {
    var a: Agent = .{ .hz = 60 };
    defer a.deinit();
    try a.setScript("seek.zon", script);
    try a.addScreen(null, &cu.screen);
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);
    try drive(&a, 10, &seen);
    try std.testing.expectEqual(Agent.Status.passed, a.status);
}

test "seek poses a clip that is playing, held or chained and lists the clip that plays" {
    var cu: ClipUi = undefined;
    try cu.init();
    defer cu.deinit();
    const screen = &cu.screen;
    // Playing: seek poses the same player and pauses it.
    try runClipScript(&cu, ".{ .steps = .{ .{ .clip = .{ .name = \"loopy\" } } } }");
    const playing = screen.clipHandle("loopy", null).?;
    try std.testing.expectEqual(ui.clip.Status.playing, screen.clipStatus(playing).?);
    try runClipScript(&cu, ".{ .steps = .{ .{ .clip = .{ .action = .seek, .name = \"loopy\", .at = 0.25 } } } }");
    const posed = screen.clipHandle("loopy", null).?;
    try std.testing.expectEqual(ui.clip.Status.paused, screen.clipStatus(posed).?);
    try std.testing.expectEqual(@as(f32, 0.25), screen.clipTime(posed).?);
    // Held: a clip that ended is posed again from its end.
    try runClipScript(&cu, ".{ .steps = .{ .{ .clip = .{ .name = \"drop\" } } } }");
    _ = screen.step(2);
    try std.testing.expectEqual(ui.clip.Status.held, screen.clipStatus(screen.clipHandle("drop", null).?).?);
    try runClipScript(&cu, ".{ .steps = .{ .{ .clip = .{ .action = .seek, .name = \"drop\", .at = 0.5 } } } }");
    const held = screen.clipHandle("drop", null).?;
    try std.testing.expectEqual(ui.clip.Status.paused, screen.clipStatus(held).?);
    try std.testing.expectEqual(@as(f32, 0.5), screen.clipTime(held).?);
    // Chained: after `intro` hands off to `outro` the player is outro's, and a list reports outro playing, intro idle.
    try runClipScript(&cu, ".{ .steps = .{ .{ .clip = .{ .name = \"intro\" } } } }");
    _ = screen.step(0.6);
    try std.testing.expect(screen.clipHandle("intro", null) == null);
    const chained = screen.clipHandle("outro", null).?;
    try std.testing.expectEqual(ui.clip.Status.playing, screen.clipStatus(chained).?);
    // Seeking `intro` now restarts it, and poses it at the time asked.
    try runClipScript(&cu, ".{ .steps = .{ .{ .clip = .{ .action = .seek, .name = \"intro\", .at = 0.25 } } } }");
    const again = screen.clipHandle("intro", null).?;
    try std.testing.expectEqual(ui.clip.Status.paused, screen.clipStatus(again).?);
    try std.testing.expectEqual(@as(f32, 0.25), screen.clipTime(again).?);
    try std.testing.expect(screen.clipHandle("outro", null) == null);
    const box = &screen.runtime.nodes[screen.runtime.slot(screen.runtime.find("Box").?).?];
    try std.testing.expectEqual(@as(f32, 25), box.paint.dx);
}

test "a clip step without at starts at the clip's own start, which is the end for a reverse clip" {
    var cu: ClipUi = undefined;
    try cu.init();
    defer cu.deinit();
    try runClipScript(&cu, ".{ .steps = .{ .{ .clip = .{ .name = \"drop\", .speed = -1 } } } }");
    const handle = cu.screen.clipHandle("drop", null).?;
    try std.testing.expectEqual(@as(f32, 1), cu.screen.clipTime(handle).?);
}

test "the script clipShotScenes writes loads, and its shot is named like the scene" {
    var a: Agent = .{ .hz = 60 };
    defer a.deinit();
    try a.setScript("clip-intro-0200ms.zon", ".{ .seed = 1, .steps = .{ .{ .clip = .{ .action = .seek, .name = \"intro\", .at = 0.2, .on = \"Hud/Card\" } }, .{ .wait_frames = 1 }, .{ .shot = \"intro-0200ms.png\" }, .quit } }\n");
    try std.testing.expectEqual(format.ClipStep.Action.seek, a.steps[0].clip.action);
    try std.testing.expectEqual(@as(?f32, 0.2), a.steps[0].clip.at);
}

test "a clip step with an unknown clip or node fails the script with a message" {
    var cu: ClipUi = undefined;
    try cu.init();
    defer cu.deinit();
    for ([_]struct { []const u8, []const u8 }{
        .{ ".{ .steps = .{ .{ .clip = .{ .name = \"nope\" } } } }", "clip \"nope\": no screen has a clip of that name that plays on its own" },
        .{ ".{ .steps = .{ .{ .clip = .{ .name = \"pop\", .on = \"Missing\" } } } }", "clip \"pop\": no node \"Missing\"" },
        .{ ".{ .steps = .{ .{ .clip = .{ .name = \"drop\", .on = \"Box\" } } } }", "clip \"drop\": UnknownNode" },
    }) |case| {
        var a: Agent = .{ .hz = 60 };
        defer a.deinit();
        try a.setScript("bad.zon", case[0]);
        try a.addScreen(null, &cu.screen);
        var seen: std.ArrayList(Seen) = .empty;
        defer seen.deinit(std.testing.allocator);
        try drive(&a, 10, &seen);
        try std.testing.expectEqual(Agent.Status.failed, a.status);
        try std.testing.expectEqualStrings(case[1], a.message());
    }
    var a: Agent = .{ .hz = 60 };
    defer a.deinit();
    try std.testing.expectError(error.InvalidScript, a.setScript("bad.zon", ".{ .steps = .{ .{ .clip = .{ .name = \"\" } } } }"));
    try std.testing.expectError(error.InvalidScript, a.setScript("bad.zon", ".{ .steps = .{ .{ .clip = .{ .name = \"drop\", .at = -1 } } } }"));
}

const Marks = struct {
    agent: *Agent,
    frames: [8]u32 = undefined,
    n: usize = 0,

    fn mark(userdata: ?*anyopaque, args: []const u8) anyerror!void {
        const self: *Marks = @ptrCast(@alignCast(userdata));
        if (std.mem.eql(u8, args, "boom")) return error.Boom;
        self.frames[self.n] = self.agent.frame;
        self.n += 1;
    }
};

const ActionReplies = struct {
    fn run(_: ?*anyopaque, args: []const u8, writer: *std.Io.Writer) anyerror!void {
        if (std.mem.eql(u8, args, "false")) {
            try Agent.writeFailure(writer, "rejected", "cannot apply", "Choose another item");
        } else if (std.mem.eql(u8, args, "invalid")) {
            try writer.writeAll("not-json");
        } else {
            try writer.writeAll("{\"ok\":true,\"result\":{\"changed\":true}}");
        }
    }
};

test "an action failure must carry error, code and hint" {
    try std.testing.expectEqual(@as(?bool, true), Agent.actionReplyOk("{\"ok\":true,\"result\":1}"));
    try std.testing.expectEqual(@as(?bool, false), Agent.actionReplyOk("{\"ok\":false,\"error\":\"e\",\"code\":\"c\",\"hint\":\"h\"}"));
    try std.testing.expectEqual(@as(?bool, null), Agent.actionReplyOk("{\"ok\":false,\"error\":\"e\",\"code\":\"c\"}"));
    try std.testing.expectEqual(@as(?bool, null), Agent.actionReplyOk("{\"ok\":false,\"error\":\"e\",\"code\":\"\",\"hint\":\"h\"}"));
    try std.testing.expectEqual(@as(?bool, null), Agent.actionReplyOk("{\"ok\":false,\"error\":\"e\",\"code\":\"c\",\"hint\":\"\"}"));
    try std.testing.expectEqual(@as(?bool, null), Agent.actionReplyOk("{\"ok\":false,\"error\":{\"reason\":1},\"code\":\"c\",\"hint\":\"h\"}"));
    var buffer: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try Agent.writeFailure(&w, "rejected", "cannot apply", "Choose another item");
    try std.testing.expectEqual(@as(?bool, false), Agent.actionReplyOk(w.buffered()));
}

const Seen = struct { u32, Input };

fn drive(a: *Agent, until: u32, seen: *std.ArrayList(Seen)) !void {
    while (a.frame < until and !a.finished()) {
        for (a.pump()) |input| try seen.append(std.testing.allocator, .{ a.frame, input });
        a.endFrame();
    }
}

test "a forced fixed step is --gk-fixed-step, then Config.fixed_step, then Config.hz; live play forces none" {
    // Without capture a recording cannot force one; the flag and the script paths are the same code.
    const cases = [_]struct { flag: ?u16, config: ?u16, hz: u16, fixed: ?u16 }{
        .{ .flag = 45, .config = 30, .hz = 60, .fixed = 45 },
        .{ .flag = null, .config = 30, .hz = 60, .fixed = 30 },
        .{ .flag = null, .config = null, .hz = 60, .fixed = 60 },
    };
    if (comptime capture_on) for (cases) |c| {
        // A recording forces a fixed step, as a script and a capture do.
        const a = try std.testing.allocator.create(Agent);
        defer std.testing.allocator.destroy(a);
        try a.init(.{ .record = "unused.zon", .fixed_hz = c.flag }, c.hz, c.config);
        defer a.deinit();
        try std.testing.expectEqual(c.fixed, a.fixed_hz);
        try std.testing.expectEqual(c.fixed.?, a.hz);
    };
    // Nothing forces one: live play keeps the wall clock whatever `Config.fixed_step` says.
    const live = try std.testing.allocator.create(Agent);
    defer std.testing.allocator.destroy(live);
    try live.init(.{}, 60, 30);
    defer live.deinit();
    try std.testing.expectEqual(@as(?u16, null), live.fixed_hz);
    try std.testing.expectEqual(@as(u16, 60), live.hz);
    // The flag alone fixes the step with no script.
    const flagged = try std.testing.allocator.create(Agent);
    defer std.testing.allocator.destroy(flagged);
    try flagged.init(.{ .fixed_hz = 20 }, 60, 30);
    defer flagged.deinit();
    try std.testing.expectEqual(@as(?u16, 20), flagged.fixed_hz);
}

test "steps run at fixed-step frame boundaries and each input step takes its frames" {
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    var a = try testAgent(&ts,
        \\.{ .steps = .{
        \\    .{ .wait_frames = 2 }, .{ .call = .{ .name = "mark" } },
        \\    .{ .wait_seconds = 0.5 }, .{ .call = .{ .name = "mark" } },
        \\    .{ .tap = .{ .path = "Box" } }, .{ .call = .{ .name = "mark" } },
        \\    .quit,
        \\} }
    );
    defer a.deinit();
    var marks: Marks = .{ .agent = &a };
    try a.register("mark", &marks, Marks.mark);
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);
    try drive(&a, 100, &seen);
    try std.testing.expectEqual(Agent.Status.passed, a.status);
    try std.testing.expectEqual(@as(u8, 0), a.exitCode());
    // Frame 0 is a warm-up; wait_frames 2 starts at frame 1, so the call runs at 3; 0.5 s at 60 Hz is 30 frames.
    try std.testing.expectEqualSlices(u32, &.{ 3, 33, 35 }, marks.frames[0..marks.n]);
    try std.testing.expectEqual(@as(usize, 2), seen.items.len);
    try std.testing.expectEqual(@as(u32, 33), seen.items[0][0]);
    try std.testing.expectEqualDeep(Input{ .pointer_down = .{ .x = 50, .y = 80 } }, seen.items[0][1]);
    try std.testing.expectEqual(@as(u32, 34), seen.items[1][0]);
    try std.testing.expectEqualDeep(Input{ .pointer_up = .{ .x = 50, .y = 80 } }, seen.items[1][1]);
    // The driver advanced the counter after the last frame.
    try std.testing.expectEqual(@as(u64, 36 * std.time.ns_per_s / 60), a.timeNs());
}

test "finger steps hold fingers across steps, move in lock step, and the end of the script cancels what is left" {
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    var a = try testAgent(&ts,
        \\.{ .steps = .{
        \\    .{ .finger_down = .{ .finger = 3, .at = .{ .x = 10, .y = 20 } } },
        \\    .{ .finger_move = .{ .finger = 3, .to = .{ .x = 30, .y = 40 }, .frames = 2 } },
        \\    .{ .fingers = .{ .frames = 2, .tracks = .{
        \\        .{ .finger = 3, .to = .{ .x = 50, .y = 40 }, .up = false },
        \\        .{ .finger = 4, .from = .{ .x = 0, .y = 0 }, .to = .{ .x = 4, .y = 8 } },
        \\    } } },
        \\    .{ .pinch = .{ .center = .{ .x = 100, .y = 100 }, .from = 20, .to = 60, .frames = 1 } },
        \\    .quit,
        \\} }
    );
    defer a.deinit();
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);
    try drive(&a, 100, &seen);
    try std.testing.expectEqual(Agent.Status.passed, a.status);
    const Row = struct { u8, host.input.FingerPhase, Vec2 };
    const want = [_]Row{
        .{ 3, .down, .{ .x = 10, .y = 20 } },
        .{ 3, .move, .{ .x = 20, .y = 30 } },
        .{ 3, .move, .{ .x = 30, .y = 40 } },
        // fingers: finger 4 goes down on the first frame, then both move over two frames, finger 4 lifts at the end
        .{ 4, .down, .{ .x = 0, .y = 0 } },
        .{ 3, .move, .{ .x = 40, .y = 40 } },
        .{ 4, .move, .{ .x = 2, .y = 4 } },
        .{ 3, .move, .{ .x = 50, .y = 40 } },
        .{ 4, .move, .{ .x = 4, .y = 8 } },
        .{ 4, .up, .{ .x = 4, .y = 8 } },
        // pinch: fingers 0 and 1 straddle the centre; one frame to the final spread, then up
        .{ 0, .down, .{ .x = 90, .y = 100 } },
        .{ 1, .down, .{ .x = 110, .y = 100 } },
        .{ 0, .move, .{ .x = 70, .y = 100 } },
        .{ 1, .move, .{ .x = 130, .y = 100 } },
        .{ 0, .up, .{ .x = 70, .y = 100 } },
        .{ 1, .up, .{ .x = 130, .y = 100 } },
        // the script ended with finger 3 still down
        .{ 3, .cancel, .{ .x = 50, .y = 40 } },
    };
    try std.testing.expectEqual(want.len, seen.items.len);
    for (want, seen.items) |w, item| try std.testing.expectEqualDeep(w, Row{ item[1].finger.index, item[1].finger.phase, item[1].finger.pos });
    try std.testing.expectEqual(@as(u16, 0), a.held_fingers);

    // misuse fails the step with a reason
    var bad = try testAgent(&ts, ".{ .steps = .{ .{ .finger_up = .{ .finger = 1 } } } }");
    defer bad.deinit();
    seen.clearRetainingCapacity();
    try drive(&bad, 10, &seen);
    try std.testing.expectEqual(Agent.Status.failed, bad.status);
    try std.testing.expectEqualStrings("finger 1 is not down", bad.message());
    var twice = try testAgent(&ts, ".{ .steps = .{ .{ .finger_down = .{ .finger = 1, .at = .{ .x = 0, .y = 0 } } }, .{ .finger_down = .{ .finger = 1, .at = .{ .x = 0, .y = 0 } } } } }");
    defer twice.deinit();
    seen.clearRetainingCapacity();
    try drive(&twice, 10, &seen);
    try std.testing.expectEqualStrings("finger 1 is already down", twice.message());
}

test "the end of a script cancels its fingers once: a live finger after it is left alone, and every way a script ends cancels" {
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);

    // passed: finger 3 is cancelled with the script; a finger held afterwards (a live command's) survives later frames
    var passed = try testAgent(&ts, ".{ .steps = .{ .{ .finger_down = .{ .finger = 3, .at = .{ .x = 1, .y = 2 } } }, .quit } }");
    defer passed.deinit();
    try drive(&passed, 20, &seen);
    try std.testing.expectEqual(Agent.Status.passed, passed.status);
    try std.testing.expectEqual(@as(u8, 3), seen.items[seen.items.len - 1][1].finger.index);
    try std.testing.expectEqual(host.input.FingerPhase.cancel, seen.items[seen.items.len - 1][1].finger.phase);
    passed.held_fingers = 1 << 5;
    passed.finger_pos[5] = .{ .x = 9, .y = 9 };
    try std.testing.expectEqual(@as(usize, 0), passed.pump().len);
    try std.testing.expectEqual(@as(usize, 0), passed.pump().len);
    try std.testing.expectEqual(@as(u16, 1 << 5), passed.held_fingers);

    // the frame cap ends the script from outside the step loop: the next pump cancels
    var capped = try testAgent(&ts, ".{ .max_frames = 3, .steps = .{ .{ .finger_down = .{ .finger = 2, .at = .{ .x = 1, .y = 2 } } }, .{ .wait_frames = 100 } } }");
    defer capped.deinit();
    seen.clearRetainingCapacity();
    try drive(&capped, 50, &seen);
    try std.testing.expectEqual(Agent.Status.failed, capped.status);
    try std.testing.expectEqual(@as(u16, 1 << 2), capped.held_fingers);
    const after = capped.pump();
    try std.testing.expectEqual(@as(usize, 1), after.len);
    try std.testing.expectEqual(host.input.FingerPhase.cancel, after[0].finger.phase);
    try std.testing.expectEqual(@as(u16, 0), capped.held_fingers);
    try std.testing.expectEqual(@as(usize, 0), capped.pump().len);

    // an input the host could not deliver fails the script mid-step
    var refused = try testAgent(&ts, ".{ .steps = .{ .{ .finger_down = .{ .finger = 1, .at = .{ .x = 1, .y = 2 } } }, .{ .wait_frames = 100 } } }");
    defer refused.deinit();
    seen.clearRetainingCapacity();
    try drive(&refused, 5, &seen);
    try std.testing.expectEqual(@as(u16, 1 << 1), refused.held_fingers);
    refused.failInput("delivery failed", .{});
    const lifted = refused.pump();
    try std.testing.expectEqual(@as(usize, 1), lifted.len);
    try std.testing.expectEqual(@as(u8, 1), lifted[0].finger.index);
    try std.testing.expectEqual(@as(u16, 0), refused.held_fingers);
}

test "hover and wheel resolve their target and inject one input each" {
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    var a = try testAgent(&ts,
        \\.{ .steps = .{
        \\    .{ .hover = .{ .path = "Box" } },
        \\    .{ .wheel = .{ .target = .{ .path = "Box" }, .dy = -2 } },
        \\    .{ .hover = .{ .x = 3, .y = 4 } },
        \\    .quit,
        \\} }
    );
    defer a.deinit();
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);
    try drive(&a, 100, &seen);
    try std.testing.expectEqual(Agent.Status.passed, a.status);
    try std.testing.expectEqual(@as(usize, 3), seen.items.len);
    try std.testing.expectEqualDeep(Input{ .hover = .{ .x = 50, .y = 80 } }, seen.items[0][1]);
    try std.testing.expectEqualDeep(Input{ .wheel = .{ .position = .{ .x = 50, .y = 80 }, .dx = 0, .dy = -2 } }, seen.items[1][1]);
    try std.testing.expectEqualDeep(Input{ .hover = .{ .x = 3, .y = 4 } }, seen.items[2][1]);
    // each takes a frame of its own
    try std.testing.expect(seen.items[0][0] < seen.items[1][0] and seen.items[1][0] < seen.items[2][0]);

    var missing = try testAgent(&ts, ".{ .steps = .{ .{ .hover = .{ .path = \"Nope\" } } } }");
    defer missing.deinit();
    seen.clearRetainingCapacity();
    try drive(&missing, 10, &seen);
    try std.testing.expectEqual(Agent.Status.failed, missing.status);
    try std.testing.expectEqualStrings("node \"Nope\" does not exist", missing.message());
    try std.testing.expectEqualStrings("hover", missing.kind);
}

test "a wait_until that never holds fails with exit code 2" {
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    var a = try testAgent(&ts, ".{ .steps = .{ .{ .wait_until = .{ .visible = \"Gone\", .timeout_frames = 3 } } } }");
    defer a.deinit();
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);
    try drive(&a, 100, &seen);
    try std.testing.expectEqual(Agent.Status.failed, a.status);
    try std.testing.expectEqual(@as(u8, 2), a.exitCode());
    try std.testing.expectEqual(@as(u32, 5), a.frame);
    try std.testing.expectEqualStrings("timed out after 3 frames: node \"Gone\" is not visible", a.message());
    try std.testing.expectEqualStrings("wait_until", a.kind);
}

test "expect checks state and names what it saw" {
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    var a = try testAgent(&ts,
        \\.{ .steps = .{
        \\    .{ .expect = .{ .text = .{ .path = "Label", .equals = "3" } } },
        \\    .{ .expect = .{ .visible = "Box" } },
        \\    .{ .expect = .{ .not_visible = "Gone" } },
        \\    .{ .expect = .{ .not_visible = "Missing" } },
        \\    .{ .expect = .{ .exists = "Under" } },
        \\    .{ .expect = .{ .text = .{ .path = "Label", .equals = "4" } } },
        \\} }
    );
    defer a.deinit();
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);
    try drive(&a, 10, &seen);
    try std.testing.expectEqual(Agent.Status.failed, a.status);
    try std.testing.expectEqual(@as(u32, 5), a.current_index);
    try std.testing.expectEqualStrings("text of \"Label\" is \"3\", expected \"4\"", a.message());
}

const ProbeWorld = struct {
    battle: struct { wave: u32 = 0, boss: enum { none, ogre } = .none } = .{},
    flags: packed struct(u8) { burning: bool = false, frozen: bool = false, _pad: u6 = 0 } = .{},
    gold: u16 = 0,

    fn check(userdata: ?*anyopaque, path: []const u8, op: world_path.Op, value: world_path.Value, d: *world_path.Diag) world_path.Error!bool {
        const w: *const ProbeWorld = @ptrCast(@alignCast(userdata));
        return world_path.check(w, path, op, value, d);
    }

    fn bossAlive(userdata: ?*anyopaque, arg: format.Literal, d: *world_path.Diag) error{BadArg}!bool {
        if (arg.kind != .none) {
            d.print("takes no arg", .{});
            return error.BadArg;
        }
        const w: *const ProbeWorld = @ptrCast(@alignCast(userdata));
        return w.battle.boss != .none;
    }

    fn install(w: *ProbeWorld, a: *Agent) !void {
        a.setWorldAccess(.{ .userdata = w, .check = check });
        try a.registerWorldQuery("boss_alive", w, bossAlive);
    }
};

test "world conditions: wait_until and expect pass, and read a path, an enum name and a bare flag" {
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    var world: ProbeWorld = .{ .battle = .{ .wave = 5, .boss = .ogre }, .flags = .{ .burning = true } };
    var a = try testAgent(&ts,
        \\.{ .steps = .{
        \\    .{ .wait_until = .{ .world = .{ .path = "battle.wave", .op = .ge, .value = 3 }, .timeout_frames = 4 } },
        \\    .{ .wait_until = .{ .query = "boss_alive" } },
        \\    .{ .expect = .{ .world = .{ .path = "battle.boss", .value = .ogre } } },
        \\    .{ .expect = .{ .world = .{ .path = "battle.wave", .op = .ne, .value = 4 } } },
        \\    .{ .expect = .{ .world = .{ .path = "flags.burning" } } },
        \\    .{ .expect = .{ .world = .{ .path = "flags.burning", .value = true } } },
        \\    .{ .expect = .{ .query = "boss_alive" } },
        \\    .quit,
        \\} }
    );
    defer a.deinit();
    try world.install(&a);
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);
    try drive(&a, 50, &seen);
    try std.testing.expectEqual(Agent.Status.passed, a.status);
}

test "world conditions: a failed expect and a timed out wait name what was seen" {
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    var world: ProbeWorld = .{ .battle = .{ .wave = 2 } };
    const cases = [_]struct { []const u8, []const u8 }{
        .{ ".{ .steps = .{ .{ .expect = .{ .world = .{ .path = \"battle.wave\", .op = .ge, .value = 3 } } } } }", "battle.wave is 2, expected >= 3" },
        .{ ".{ .steps = .{ .{ .wait_until = .{ .world = .{ .path = \"battle.wave\", .op = .ge, .value = 3 }, .timeout_frames = 3 } } } }", "timed out after 3 frames: battle.wave is 2, expected >= 3" },
        .{ ".{ .steps = .{ .{ .expect = .{ .world = .{ .path = \"battle.boss\", .value = .ogre } } } } }", "battle.boss is none, expected == ogre" },
        .{ ".{ .steps = .{ .{ .expect = .{ .query = \"boss_alive\" } } } }", "query \"boss_alive\" is false" },
        .{ ".{ .steps = .{ .{ .wait_until = .{ .query = \"boss_alive\", .timeout_frames = 2 } } } }", "timed out after 2 frames: query \"boss_alive\" is false" },
        // A path that names nothing fails at once instead of waiting out the timeout.
        .{ ".{ .steps = .{ .{ .wait_until = .{ .world = .{ .path = \"battle.wve\", .value = 1 }, .timeout_frames = 500 } } } }", "battle has no field \"wve\"" },
        .{ ".{ .steps = .{ .{ .expect = .{ .query = \"nope\" } } } }", "no World query \"nope\" is registered" },
    };
    for (cases) |case| {
        var a = try testAgent(&ts, case[0]);
        defer a.deinit();
        try world.install(&a);
        var seen: std.ArrayList(Seen) = .empty;
        defer seen.deinit(std.testing.allocator);
        try drive(&a, 50, &seen);
        try std.testing.expectEqual(Agent.Status.failed, a.status);
        if (std.mem.indexOf(u8, a.message(), case[1]) == null) {
            std.debug.print("message: {s}\nwanted: {s}\n", .{ a.message(), case[1] });
            return error.TestExpectedEqual;
        }
    }
}

test "a script with World conditions serialises and parses back the same" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const source: [:0]const u8 =
        \\.{ .seed = 7, .steps = .{
        \\    .{ .wait_until = .{ .world = .{ .path = "battle.wave", .op = .ge, .value = 3 }, .timeout_frames = 60 } },
        \\    .{ .expect = .{ .world = .{ .path = "units#1.team", .value = .dogs } } },
        \\    .{ .expect = .{ .world = .{ .path = "units#1.flags.burning" } } },
        \\    .{ .expect = .{ .world = .{ .path = "x", .value = true } } },
        \\    .{ .wait_until = .{ .query = "boss_alive" } },
        \\    .{ .expect = .{ .query = .{ .name = "rune_ready", .arg = .fire } } },
        \\    .{ .wait_until = .{ .query = .{ .name = "wave_at_least", .arg = 3 }, .timeout_frames = 9 } },
        \\    .{ .tap = .{ .x = 1, .y = 2 } },
        \\    .quit,
        \\} }
    ;
    const first = try format.parse(std.testing.allocator, arena.allocator(), source, &diagnostics);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try format.serialize(first, &out.writer);
    const text = try arena.allocator().dupeSentinel(u8, out.written(), 0);
    const second = try format.parse(std.testing.allocator, arena.allocator(), text, &diagnostics);
    try std.testing.expectEqual(first.steps.len, second.steps.len);
    try std.testing.expectEqual(@as(?u64, 7), second.seed);
    const w = second.steps[0].wait_until;
    try std.testing.expectEqualStrings("battle.wave", w.world.?.path);
    try std.testing.expectEqual(world_path.Op.ge, w.world.?.op);
    try std.testing.expectEqual(@as(i64, 3), second.steps[0].wait_until.world.?.literal.int);
    try std.testing.expectEqual(@as(u32, 60), w.timeout_frames);
    try std.testing.expectEqualStrings("dogs", second.steps[1].expect.world.literal.text);
    try std.testing.expect(second.steps[3].expect.world.literal.kind == .flag);
    try std.testing.expectEqualStrings("boss_alive", second.steps[4].wait_until.query_cond.?.name);
    try std.testing.expect(second.steps[4].wait_until.query_cond.?.arg.kind == .none);
    try std.testing.expectEqualStrings("rune_ready", second.steps[5].expect.query_cond.name);
    try std.testing.expectEqualStrings("fire", second.steps[5].expect.query_cond.arg.text);
    try std.testing.expect(second.steps[5].expect.query_cond.arg.kind == .name);
    try std.testing.expectEqual(@as(i64, 3), second.steps[6].wait_until.query_cond.?.arg.int);
    try std.testing.expectEqual(@as(u32, 9), second.steps[6].wait_until.timeout_frames);
    try std.testing.expect(second.steps[8] == .quit);
    try std.testing.expect(format.validate(second) == null);
}

test "world conditions: a string value is a name or text, and serialize writes what std.zon.stringify writes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const source =
        \\.{ .steps = .{
        \\    .{ .expect = .{ .world = .{ .path = "units#1.team", .value = "dogs" } } },
        \\    .{ .expect = .{ .world = .{ .path = "units#1.flags", .op = .ne, .value = "burning|frozen" } } },
        \\    .{ .wait_until = .{ .world = .{ .path = "title", .value = "Hello world" } } },
        \\} }
    ;
    const first = try format.parse(std.testing.allocator, arena.allocator(), try arena.allocator().dupeSentinel(u8, source, 0), &diagnostics);
    try std.testing.expect(format.validate(first) == null);
    try std.testing.expectEqualStrings("dogs", first.steps[0].expect.world.literal.text);
    try std.testing.expect(first.steps[0].expect.world.literal.kind == .name);
    try std.testing.expectEqualStrings("Hello world", first.steps[2].wait_until.world.?.literal.text);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try format.serialize(first, &out.writer);
    const again = try format.parse(std.testing.allocator, arena.allocator(), try arena.allocator().dupeSentinel(u8, out.written(), 0), &diagnostics);
    try std.testing.expectEqualStrings("burning|frozen", again.steps[1].expect.world.literal.text);
    try std.testing.expect(again.steps[1].expect.world.op == .ne);
}

test "world conditions: a flag name list and an enum name run against a World" {
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    var world: ProbeWorld = .{ .battle = .{ .boss = .ogre }, .flags = .{ .burning = true, .frozen = true } };
    var a = try testAgent(&ts,
        \\.{ .steps = .{
        \\    .{ .expect = .{ .world = .{ .path = "flags", .value = "burning|frozen" } } },
        \\    .{ .expect = .{ .world = .{ .path = "flags", .op = .ne, .value = "burning" } } },
        \\    .{ .expect = .{ .world = .{ .path = "battle.boss", .value = "ogre" } } },
        \\    .{ .expect = .{ .world = .{ .path = "flags", .value = "burning" } } },
        \\} }
    );
    defer a.deinit();
    try world.install(&a);
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);
    try drive(&a, 20, &seen);
    // The first three hold; the fourth (only burning) is the one that fails.
    try std.testing.expectEqual(Agent.Status.failed, a.status);
    try std.testing.expectEqual(@as(u32, 3), a.current_index);
}

test "world conditions: a malformed one is a problem, and a game without a World fails the step" {
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    for ([_][]const u8{
        ".{ .steps = .{ .{ .expect = .{ .world = .{ .path = \"a..b\" } } } } }",
        ".{ .steps = .{ .{ .expect = .{ .world = .{ .path = \"a.b\", .value = .{ .a = 1 } } } } } }",
        ".{ .steps = .{ .{ .wait_until = .{ .query = \"q\", .visible = \"Box\" } } } }",
        ".{ .steps = .{ .{ .wait_until = .{ .timeout_frames = 2 } } } }",
    }) |source| {
        const arena_source = try arena.allocator().dupeSentinel(u8, source, 0);
        const script = try format.parse(std.testing.allocator, arena.allocator(), arena_source, &diagnostics);
        try std.testing.expect(format.validate(script) != null);
    }
    var a = try testAgent(&ts, ".{ .steps = .{ .{ .expect = .{ .world = .{ .path = \"battle.wave\", .value = 1 } } } } }");
    defer a.deinit();
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);
    try drive(&a, 10, &seen);
    try std.testing.expectEqual(Agent.Status.failed, a.status);
    try std.testing.expect(std.mem.indexOf(u8, a.message(), "no World") != null);
}

test "world conditions: waiting on one allocates nothing per frame" {
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    var counting: std.testing.FailingAllocator = .init(std.heap.c_allocator, .{});
    var a: Agent = .{ .hz = 60, .gpa = counting.allocator() };
    defer a.deinit();
    try a.addScreen(null, &ts.screen);
    try a.setScript("test.zon",
        \\.{ .steps = .{
        \\    .{ .wait_until = .{ .world = .{ .path = "gold", .op = .ge, .value = 1000 }, .timeout_frames = 30 } },
        \\    .quit,
        \\} }
    );
    var world: ProbeWorld = .{};
    try world.install(&a);
    const loaded = .{ counting.alloc_index, counting.resize_index, counting.allocated_bytes, counting.freed_bytes };
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);
    try drive(&a, 200, &seen);
    // It timed out after waiting 30 frames, and none of them touched the allocator.
    try std.testing.expectEqual(Agent.Status.failed, a.status);
    try std.testing.expectEqual(loaded, .{ counting.alloc_index, counting.resize_index, counting.allocated_bytes, counting.freed_bytes });
}

test "expect checks a performance budget against the profiler's recent frames" {
    if (!profiler.enabled) return error.SkipZigTest;
    profiler.global = .{};
    defer profiler.global = .{};
    for ([_]usize{ 5, 8 }) |draws| {
        profiler.global.beginFrame();
        profiler.global.present(.{ .draws = draws });
        profiler.global.endFrame();
    }
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    var a = try testAgent(&ts,
        \\.{ .steps = .{
        \\    .{ .expect = .{ .budget = .{ .metric = "draws", .op = .le, .value = 8, .frames = 2, .agg = .max } } },
        \\    .{ .expect = .{ .budget = .{ .metric = "frame_ms", .op = .lt, .value = 5000 } } },
        \\    .{ .expect = .{ .budget = .{ .metric = "draws", .op = .lt, .value = 6, .agg = .avg } } },
        \\} }
    );
    defer a.deinit();
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);
    try drive(&a, 10, &seen);
    try std.testing.expectEqual(Agent.Status.failed, a.status);
    try std.testing.expectEqual(@as(u32, 2), a.current_index);
    try std.testing.expectEqualStrings("budget broken: draws avg over 2 frames is 6.500, expected < 6", a.message());
    try std.testing.expectEqualStrings("budget broken: draws last over 1 frame is 8.000, expected < 6", a.checkBudget(.{
        .metric = "draws",
        .op = .lt,
        .value = 6,
        .frames = 2,
        .agg = .last,
    }) orelse return error.BudgetPassed);
}

test "a budget with an unknown metric or no frames is a problem" {
    if (!profiler.enabled) return error.SkipZigTest;
    const bad: format.Script = .{ .steps = &.{.{ .expect = .{ .budget = .{ .metric = "fps", .op = .gt, .value = 30 } } }} };
    try std.testing.expectEqualStrings("unknown budget metric (see script.Budget)", format.validate(bad).?.message);
    const zero: format.Script = .{ .steps = &.{.{ .expect = .{ .budget = .{ .metric = "draws", .op = .gt, .value = 30, .frames = 0 } } }} };
    try std.testing.expect(format.validate(zero) != null);
    const fine: format.Script = .{ .steps = &.{.{ .expect = .{ .budget = .{ .metric = "scope:ai", .op = .lt, .value = 2 } } }} };
    try std.testing.expect(format.validate(fine) == null);
}

test "a tap is refused when another node covers the target, and a hidden node cannot be tapped" {
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    var a = try testAgent(&ts, ".{ .steps = .{ .{ .tap = .{ .path = \"Under\" } } } }");
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);
    try drive(&a, 10, &seen);
    try std.testing.expectEqualStrings("\"Under\" is covered at its centre by \"Over\"", a.message());
    a.deinit();
    a = try testAgent(&ts, ".{ .steps = .{ .{ .tap = .{ .path = \"Gone\" } } } }");
    defer a.deinit();
    try drive(&a, 10, &seen);
    try std.testing.expectEqualStrings("node \"Gone\" is not visible", a.message());
}

test "a failing command or a missing one fails the script" {
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    var a = try testAgent(&ts, ".{ .steps = .{ .{ .call = .{ .name = \"mark\", .args = \"boom\" } } } }");
    defer a.deinit();
    var marks: Marks = .{ .agent = &a };
    try a.register("mark", &marks, Marks.mark);
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);
    try drive(&a, 10, &seen);
    try std.testing.expectEqualStrings("command \"mark\" failed: Boom", a.message());
}

test "a scripted tune.set with no dev tools attached says so and does not blame a missing tune file" {
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    var a = try testAgent(&ts, ".{ .steps = .{ .{ .call = .{ .name = \"tune.set\", .args = \"fog.density 1\" } } } }");
    defer a.deinit();
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);
    try drive(&a, 10, &seen);
    try std.testing.expectEqual(.failed, a.status);
    try std.testing.expect(std.mem.indexOf(u8, a.message(), "the dev tools are not attached") != null);
    try std.testing.expect(std.mem.indexOf(u8, a.message(), "--tune-file is not needed") != null);
}

test "scripted call runs an action and fails when its JSON envelope says ok false" {
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    const spec: Agent.Spec = .{ .description = "Test action", .example = "call action" };

    var passed = try testAgent(&ts, ".{ .steps = .{ .{ .call = .{ .name = \"action\" } }, .quit } }");
    defer passed.deinit();
    try passed.registerAction("action", null, spec, ActionReplies.run);
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);
    try drive(&passed, 10, &seen);
    try std.testing.expectEqual(Agent.Status.passed, passed.status);

    var failed = try testAgent(&ts, ".{ .steps = .{ .{ .call = .{ .name = \"action\", .args = \"false\" } } } }");
    defer failed.deinit();
    try failed.registerAction("action", null, spec, ActionReplies.run);
    seen.clearRetainingCapacity();
    try drive(&failed, 10, &seen);
    try std.testing.expectEqual(Agent.Status.failed, failed.status);
    try std.testing.expectEqualStrings("action \"action\" returned ok:false", failed.message());

    var oversized = try testAgent(&ts, ".{ .steps = .{ .{ .call = .{ .name = \"action\" } } } }");
    defer oversized.deinit();
    const Big = struct {
        fn run(_: ?*anyopaque, _: []const u8, out: *std.Io.Writer) !void {
            try out.splatByteAll(' ', Agent.max_action_reply + 1);
        }
    };
    try oversized.registerAction("action", null, spec, Big.run);
    seen.clearRetainingCapacity();
    try drive(&oversized, 10, &seen);
    try std.testing.expectEqualStrings("action \"action\" failed: reply_too_large", oversized.message());

    var invalid = try testAgent(&ts, ".{ .steps = .{ .{ .call = .{ .name = \"action\", .args = \"invalid\" } } } }");
    defer invalid.deinit();
    try invalid.registerAction("action", null, spec, ActionReplies.run);
    seen.clearRetainingCapacity();
    try drive(&invalid, 10, &seen);
    try std.testing.expectEqual(Agent.Status.failed, invalid.status);
    try std.testing.expectEqualStrings("action \"action\" returned an invalid reply", invalid.message());
}

test "the frame cap stops a script that never ends" {
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    var a = try testAgent(&ts, ".{ .max_frames = 5, .steps = .{ .{ .wait_frames = 1000 } } }");
    defer a.deinit();
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);
    try drive(&a, 100, &seen);
    try std.testing.expectEqual(@as(u8, 2), a.exitCode());
    try std.testing.expectEqualStrings("not finished after 5 frames (max_frames)", a.message());
}

test "a recorded event stream replays as the same input at the same frames" {
    if (comptime !capture_on) return error.SkipZigTest;
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    var rec: Agent = .{ .recorder = record.Recorder.init(std.heap.c_allocator) };
    defer rec.deinit();
    try rec.addScreen(null, &ts.screen);
    const box: Vec2 = .{ .x = 50, .y = 80 };
    const corner: Vec2 = .{ .x = 5, .y = 5 };
    rec.frame = 3;
    rec.recordDown(box);
    rec.frame = 4;
    rec.recordUp(box, .tap);
    rec.frame = 6;
    rec.recordKey(sdl.SDLK_BACKSPACE, 0, false);
    rec.recordKey(sdl.SDLK_LSHIFT, 0, false);
    rec.recordKey(sdl.SDLK_BACKSPACE, 0, true);
    rec.frame = 8;
    rec.recordText("ab");
    rec.frame = 10;
    rec.recordDown(corner);
    rec.frame = 13;
    rec.recordUp(corner, .long_press);

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try rec.recorder.?.write(&out.writer, 9);
    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, ".tap = .{ .path = \"Box\" }") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, ".version = 1") != null);

    var play = try testAgent(&ts, text);
    defer play.deinit();
    try std.testing.expectEqual(@as(?u64, 9), play.seed);
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);
    try drive(&play, 40, &seen);
    try std.testing.expectEqual(Agent.Status.passed, play.status);
    const want = [_]Seen{
        .{ 3, .{ .pointer_down = box } },
        .{ 4, .{ .pointer_up = box } },
        .{ 6, .{ .key = .{ .key = .backspace } } },
        .{ 7, .{ .key_up = .{ .code = sdl.SDLK_BACKSPACE, .mod = 0 } } },
        .{ 8, .{ .text = "ab" } },
        .{ 10, .{ .pointer_down = corner } },
        .{ 13, .{ .pointer_up = corner } },
    };
    try std.testing.expectEqual(want.len, seen.items.len);
    for (want, seen.items) |w, got| {
        try std.testing.expectEqual(w[0], got[0]);
        try std.testing.expectEqual(std.meta.activeTag(w[1]), std.meta.activeTag(got[1]));
        switch (w[1]) {
            .text => |s| try std.testing.expectEqualStrings(s, got[1].text),
            else => try std.testing.expectEqualDeep(w[1], got[1]),
        }
    }
}

test "a real pad's input records and replays on the agent's pad; the agent's own pad is not recorded" {
    if (comptime !capture_on) return error.SkipZigTest;
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    var rec: Agent = .{ .recorder = record.Recorder.init(std.heap.c_allocator) };
    defer rec.deinit();
    try rec.addScreen(null, &ts.screen);
    var added: sdl.SDL_Event = .{ .gdevice = .{ .type = sdl.SDL_EVENT_GAMEPAD_ADDED, .which = 5 } };
    var down: sdl.SDL_Event = .{ .gbutton = .{ .type = sdl.SDL_EVENT_GAMEPAD_BUTTON_DOWN, .which = 5, .button = sdl.SDL_GAMEPAD_BUTTON_SOUTH, .down = true } };
    var up: sdl.SDL_Event = .{ .gbutton = .{ .type = sdl.SDL_EVENT_GAMEPAD_BUTTON_UP, .which = 5, .button = sdl.SDL_GAMEPAD_BUTTON_SOUTH, .down = false } };
    var axis: sdl.SDL_Event = .{ .gaxis = .{ .type = sdl.SDL_EVENT_GAMEPAD_AXIS_MOTION, .which = 5, .axis = sdl.SDL_GAMEPAD_AXIS_LEFTX, .value = 32767 } };
    var own: sdl.SDL_Event = .{ .gbutton = .{ .type = sdl.SDL_EVENT_GAMEPAD_BUTTON_DOWN, .which = host.pad.agent_id, .button = sdl.SDL_GAMEPAD_BUTTON_EAST, .down = true } };
    rec.frame = 2;
    rec.recordPad(&added);
    rec.frame = 3;
    rec.recordPad(&down);
    rec.recordPad(&own);
    rec.frame = 6;
    rec.recordPad(&up);
    rec.frame = 7;
    rec.recordPad(&axis);
    try std.testing.expectEqual(@as(usize, 6), rec.recorder.?.steps.items.len); // with the waits

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try rec.recorder.?.write(&out.writer, null);
    var play = try testAgent(&ts, out.written());
    defer play.deinit();
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);
    try drive(&play, 20, &seen);
    try std.testing.expectEqual(Agent.Status.passed, play.status);
    var held: bool = false;
    var released: bool = false;
    var moved: bool = false;
    for (seen.items) |item| switch (item[1]) {
        .pad => |q| switch (q) {
            .button => |b| {
                if (b.down) held = true else released = true;
            },
            .axis => moved = true,
            else => {},
        },
        else => {},
    };
    try std.testing.expect(held and released and moved);
}

test "a press records as the tracker classified it, whatever its length" {
    if (comptime !capture_on) return error.SkipZigTest;
    var rec: Agent = .{ .recorder = record.Recorder.init(std.heap.c_allocator) };
    defer rec.deinit();
    // An 80 ms tap (5 frames) is still a tap; a swipe keeps its end points and duration.
    rec.frame = 1;
    rec.recordDown(.{ .x = 10, .y = 10 });
    rec.frame = 6;
    rec.recordUp(.{ .x = 10, .y = 10 }, .tap);
    rec.frame = 8;
    rec.recordDown(.{ .x = 10, .y = 10 });
    rec.frame = 16;
    rec.recordUp(.{ .x = 110, .y = 10 }, .swipe);
    const steps = rec.recorder.?.steps.items;
    try std.testing.expect(steps[0] == .tap);
    // The tap replays in two frames (1, 2), so the next press at 8 waits 5.
    try std.testing.expectEqual(@as(u32, 5), steps[1].wait_frames);
    try std.testing.expectEqual(@as(u32, 8), steps[2].drag.frames);
    try std.testing.expectEqual(@as(?f32, 110), steps[2].drag.to.x);
}

const overlay_nodes = [_]ui.uib.Node{
    .{ .end = 2, .component = null, .local = .{ .name = "Root" } },
    .{ .end = 2, .component = null, .local = .{ .name = "Panel", .size = .{ .w = .{ .px = 100 }, .h = .{ .px = 50 } } } },
};

test "a screen registered in front covers the screens behind it, in checks and in recordings" {
    if (comptime !capture_on) return error.SkipZigTest;
    var front: TestUi = undefined;
    try front.initNodes(.{ 200, 400 }, &overlay_nodes);
    defer front.deinit();
    var back: TestUi = undefined;
    try back.init(.{ 200, 400 });
    defer back.deinit();
    var a: Agent = .{ .recorder = record.Recorder.init(std.heap.c_allocator) };
    defer a.deinit();
    try a.addScreen("Overlay", &front.screen);
    try a.addScreen(null, &back.screen);
    const panel = a.resolve(.{ .path = "Overlay/Panel" }, true).?;
    try std.testing.expectEqual(Vec2{ .x = 100, .y = 50 }, panel);
    try std.testing.expect(a.resolve(.{ .path = "Box" }, true) == null);
    try std.testing.expectEqualStrings("\"Box\" is covered at its centre by \"Panel\"", a.message());
    // Below the panel nothing covers the back screen, and the overlay's bare root does not count as cover.
    try std.testing.expectEqual(Vec2{ .x = 80, .y = 160 }, a.resolve(.{ .path = "Label" }, true).?);
    a.status = .running;
    a.recordDown(.{ .x = 50, .y = 80 });
    a.recordUp(.{ .x = 50, .y = 80 }, .tap);
    try std.testing.expectEqualStrings("Overlay/Panel", a.recorder.?.steps.items[0].tap.path.?);
    a.recordDown(.{ .x = 80, .y = 160 });
    a.recordUp(.{ .x = 80, .y = 160 }, .tap);
    try std.testing.expectEqualStrings("Label", a.recorder.?.steps.items[1].tap.path orelse "?");
}

test "a running script allocates nothing per frame" {
    var ts: TestUi = undefined;
    try ts.init(.{ 200, 400 });
    defer ts.deinit();
    // The script arena and every other allocation of the agent go through the counting allocator from the start.
    var counting: std.testing.FailingAllocator = .init(std.heap.c_allocator, .{});
    var a: Agent = .{ .hz = 60, .gpa = counting.allocator() };
    defer a.deinit();
    try a.addScreen(null, &ts.screen);
    try a.setScript("test.zon",
        \\.{ .steps = .{
        \\    .{ .wait_frames = 2 }, .{ .tap = .{ .path = "Box" } }, .{ .long_press = .{ .target = .{ .x = 5, .y = 5 }, .frames = 4 } },
        \\    .{ .drag = .{ .from = .{ .x = 5, .y = 5 }, .to = .{ .path = "Box" }, .frames = 3 } },
        \\    .{ .key = .{ .key = .left } }, .{ .text = "x" }, .{ .call = .{ .name = "mark" } },
        \\    .{ .wait_until = .{ .visible = "Box" } }, .{ .expect = .{ .text = .{ .path = "Label", .equals = "3" } } },
        \\.{ .log = "done" }, .quit,
        \\} }
    );
    var marks: Marks = .{ .agent = &a };
    try a.register("mark", &marks, Marks.mark);
    // Loading allocated; from here the allocator must not be touched.
    const loaded = .{ counting.alloc_index, counting.resize_index, counting.allocated_bytes, counting.freed_bytes };
    try std.testing.expect(loaded[0] > 0);
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(std.testing.allocator);
    try drive(&a, 200, &seen);
    try std.testing.expectEqual(Agent.Status.passed, a.status);
    try std.testing.expect(seen.items.len > 10);
    try std.testing.expectEqual(loaded, .{ counting.alloc_index, counting.resize_index, counting.allocated_bytes, counting.freed_bytes });
}

const clip_nodes = [_]ui.uib.Node{
    .{ .end = 3, .component = null, .local = .{ .name = "Root" } },
    .{ .end = 3, .component = null, .local = .{ .name = "Clip", .clip = true, .size = .{ .w = .{ .px = 20 }, .h = .{ .px = 20 } } } },
    .{ .end = 3, .component = null, .local = .{ .name = "Far", .offset = .{ 50, 50 }, .size = .{ .w = .{ .px = 10 }, .h = .{ .px = 10 } } } },
};

test "a node clipped away at its centre is not hittable, and the search does not fall through to screens behind" {
    var front: TestUi = undefined;
    try front.initNodes(.{ 200, 400 }, &clip_nodes);
    defer front.deinit();
    var back: TestUi = undefined;
    try back.init(.{ 200, 400 });
    defer back.deinit();
    var a: Agent = .{};
    defer a.deinit();
    try a.addScreen("Clipped", &front.screen);
    try a.addScreen(null, &back.screen);
    try std.testing.expect(a.resolve(.{ .path = "Clipped/Clip/Far" }, true) == null);
    try std.testing.expectEqualStrings("node \"Clipped/Clip/Far\" is not hittable at its centre (clipped)", a.message());
    a.status = .running;
    try std.testing.expect(a.resolve(.{ .path = "Clipped/Clip" }, true) != null);
}

test "profiler budget fails when the requested metric may have been dropped" {
    if (!profiler.enabled) return error.SkipZigTest;
    try profiler.init(.{ .frame_events = 1 });
    defer profiler.deinit();
    var a: Agent = .{};
    const missing = "plot:dropped";
    const budget: format.Budget = .{ .metric = missing, .op = .lt, .value = 1, .frames = 2, .agg = .max };

    profiler.global.beginFrame();
    profiler.plot("retained", 0);
    profiler.plot("dropped", 10);
    profiler.zone("dropped").end();
    inline for (0..profiler.max_scopes + 1) |i| {
        profiler.scope(std.fmt.comptimePrint("budget-scope-{d}", .{i})).end();
    }
    profiler.global.endFrame();
    profiler.global.beginFrame();
    profiler.plot("retained", 0);
    profiler.global.endFrame();
    try std.testing.expectEqualStrings("budget unavailable for " ++ missing ++ ": data dropped", a.checkBudget(budget) orelse return error.BudgetPassed);
    try std.testing.expectEqualStrings("budget unavailable for zone:dropped: data dropped", a.checkBudget(.{
        .metric = "zone:dropped",
        .op = .lt,
        .value = 1,
        .frames = 2,
        .agg = .max,
    }) orelse return error.BudgetPassed);
    const scope_metric = std.fmt.comptimePrint("scope:budget-scope-{d}", .{profiler.max_scopes});
    try std.testing.expectEqualStrings("budget unavailable for " ++ scope_metric ++ ": data dropped", a.checkBudget(.{
        .metric = scope_metric,
        .op = .lt,
        .value = 1,
        .frames = 2,
        .agg = .max,
    }) orelse return error.BudgetPassed);
    try std.testing.expect(a.checkBudget(.{ .metric = "plot:retained", .op = .eq, .value = 0, .frames = 2, .agg = .max }) == null);
    try std.testing.expect(a.checkBudget(.{ .metric = missing, .op = .eq, .value = 0, .frames = 2, .agg = .last }) == null);
}

test "profiler budget fails for misspelled zone, plot and scope names" {
    if (!profiler.enabled) return error.SkipZigTest;
    try profiler.init(.{});
    defer profiler.deinit();
    var a: Agent = .{};

    profiler.global.beginFrame();
    profiler.scope("render").end();
    profiler.plot("enemies", 1);
    profiler.global.endFrame();

    for ([_][]const u8{ "zone:reender", "plot:enemeis", "scope:reender" }) |metric| {
        for ([_]profiler.Op{ .lt, .le }) |op| {
            const reason = a.checkBudget(.{ .metric = metric, .op = op, .value = 1 }) orelse return error.BudgetPassed;
            var buf: [80]u8 = undefined;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "unknown metric name: {s}", .{metric}), reason);
        }
    }
}

test "script capture publication times out in wall time without advancing frames" {
    if (!profiler.enabled) return error.SkipZigTest;
    var a: Agent = .{ .has_script = true, .kind = "capture", .script_name = "timeout.zon" };
    a.waitForCapture(123);
    try std.testing.expect(a.capture_waiting);
    a.capture = .{ .generation = 0, .path = "" };
    a.waitForCapture(123 + 10 * std.time.ns_per_s);
    try std.testing.expect(!a.capture_waiting);
    try std.testing.expectEqual(@as(u64, 0), a.capture_timed_out.?.generation);
    try std.testing.expectEqual(@as(u32, 0), a.frame);
    try std.testing.expectEqual(exit_script_failed, a.exitCode());
    try std.testing.expectEqualStrings("profiler capture publication timed out after 10 seconds", a.message());
}

test "script reports the capture writer's file error" {
    if (!profiler.enabled) return error.SkipZigTest;
    try profiler.init(.{});
    defer profiler.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "not-a-directory", .{});
    file.close(std.testing.io);
    var path_buf: [128]u8 = undefined;
    const out = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/not-a-directory", .{tmp.sub_path});
    var a: Agent = .{ .gpa = std.testing.allocator, .out_dir = out, .frame = 1 };
    defer a.deinit();
    try a.setScript("file-error.zon", ".{ .steps = .{ .{ .capture = .{ .frames = 1 } } } }");
    _ = a.pump();
    profiler.global.beginFrame();
    profiler.global.endFrame();
    while (a.status == .running) {
        _ = a.pump();
        std.Thread.yield() catch {};
    }
    try std.testing.expectEqual(exit_script_failed, a.exitCode());
    try std.testing.expectEqualStrings("profiler capture failed: NotDir", a.message());
}

test "capture is not compiled: --gk-capture and --gk-record are refused, and so are the media steps" {
    if (comptime capture_on) return error.SkipZigTest;
    // Nothing of the capture or the recording is in the Agent.
    try std.testing.expect(@FieldType(Agent, "media") == void);
    try std.testing.expect(@FieldType(Agent, "recorder") == void);
    for ([_]Flags{ .{ .capture = "clip" }, .{ .record = "r.zon" } }) |flags_set| {
        const a = try std.testing.allocator.create(Agent);
        defer std.testing.allocator.destroy(a);
        // The message goes to stderr and the agent is left empty; tests/agent_capture_off.zig reads the message of a real run.
        try std.testing.expectError(error.InvalidScript, a.init(flags_set, 60, null));
    }
    // A script with a media step does not load, and the error names the step.
    var a: Agent = .{ .gpa = std.testing.allocator };
    defer a.deinit();
    try std.testing.expectError(error.InvalidScript, a.setScript("clip.zon", ".{ .steps = .{ .{ .wait_frames = 1 }, .{ .media_start = .{ .dir = \"clip\" } } } }"));
    try std.testing.expect(std.mem.indexOf(u8, a.reasonText(), "clip.zon step 2: media_start: " ++ capture_off_message) != null);
    try std.testing.expectError(error.InvalidScript, a.setScript("stop.zon", ".{ .steps = .{ .media_stop } }"));
    try std.testing.expect(std.mem.indexOf(u8, a.reasonText(), "step 1: media_stop: ") != null);
    // Shots and the rest of a script load as before.
    try a.setScript("ok.zon", ".{ .steps = .{ .{ .wait_frames = 1 }, .{ .shot = \"a.png\" } } }");
}

test "engine gallery: a shot path stays under --gk-out, for a script step, the live command and the gallery: no absolute path, no .. component" {
    var a: Agent = .{ .gpa = std.testing.allocator, .out_dir = "artifacts/shots" };
    defer a.deinit();
    for ([_][]const u8{ "/etc/x.png", "../x.png", "a/../../x.png", "a/..", "a\\..\\b.png", "" }) |bad| {
        try std.testing.expect(a.requestShot(bad) == null);
        try std.testing.expect(!a.shot_pending);
    }
    // Relative paths, dots inside a name, and nested directories are fine; a pending shot resolves under the out directory.
    try std.testing.expectEqualStrings("artifacts/shots/a/b..c.png", a.requestShot("a/b..c.png").?);
    try std.testing.expect(a.shot_pending);
    try std.testing.expectEqualStrings("artifacts/shots/gallery/x.png", a.requestShot("gallery/x.png").?);
    // A script that names a bad path fails at the step, not by writing there.
    try std.testing.expect(Agent.shotPathOk("remote.png"));
    try std.testing.expect(!Agent.shotPathOk("/tmp/x.png"));
}

test "screens register without a cap, and removing them keeps the capacity so a re-register allocates nothing" {
    const a = try std.testing.allocator.create(Agent);
    defer std.testing.allocator.destroy(a);
    a.* = .{ .gpa = std.testing.allocator };
    defer a.screens.deinit(std.testing.allocator);
    try a.screens.ensureTotalCapacity(a.gpa, reserved_screens);
    // Only the pointers are stored; nothing here reads the screens.
    var screens: [100]*ui.Screen = undefined;
    for (&screens, 0..) |*screen, i| screen.* = @ptrFromInt(@alignOf(ui.Screen) * (i + 1));
    for (screens) |screen| try a.addScreen(null, screen);
    try std.testing.expectEqual(@as(usize, 100), a.screens.items.len);
    const grown = a.screens.capacity;
    for (screens) |screen| a.removeScreen(screen);
    try std.testing.expectEqual(@as(usize, 0), a.screens.items.len);
    try std.testing.expectEqual(grown, a.screens.capacity);
    // From here on every allocation fails, so the second round proves the kept capacity serves it.
    a.gpa = std.testing.failing_allocator;
    for (screens) |screen| try a.addScreen(null, screen);
    try std.testing.expectEqual(@as(usize, 100), a.screens.items.len);
    a.gpa = std.testing.allocator;
}
