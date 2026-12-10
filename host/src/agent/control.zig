//! Agent control, part 2: live control. A `Control` listens on 127.0.0.1, reads one JSON command per line and runs it at
//! a frame boundary through the same executor as a scripted step (`Agent.beginLive` / `runLive`), so a live `tap` is a
//! script `tap`. Polled once per frame from `Agent.pump`; no threads. See docs/host.md "Agent control: live" and
//! docs/formats/agent-control.md.
const std = @import("std");
const host = @import("../../root.zig");
const sdl = host.sdl;
const ui = host.ui;
const agent_mod = @import("agent.zig");
const Agent = agent_mod.Agent;
const wire = @import("wire.zig");
const Code = wire.Code;
const protocol = @import("protocol.zig");
const profiler = @import("../profiler.zig");
const gpu_timing = @import("../gpu/gpu_timing.zig");
const gpu_clock = @import("../gpu/clock.zig");
const net = @import("net.zig");
const Json = protocol.Json;
const Writer = std.Io.Writer;

/// False in builds without the `agent-control` option: `--gk-listen` is then an error and none of this is linked.
pub const enabled = @import("host_options").agent_control;

/// A reply that is not a shot fits in this many bytes; a command only starts when the output buffer has this much room.
const reply_max = 56 * 1024;
const action_prefix_reserve = 64;
const action_suffix_reserve = 32;
const out_cap = 2 * reply_max;
/// JSON parse scratch: a full line, its escaped strings and the parser's stack.
const scratch_cap = 96 * 1024;
/// Sanity ceiling of the PNG `shot` returns in a reply (no real game frame reaches it; a bigger one needs a path). The
/// reply buffer grows to the shot it carries, up to this.
pub const max_shot_png = 64 * 1024 * 1024;
/// The reply buffer's growth step: a bigger shot rounds its need up to this, so frames of nearly one size share a buffer.
const big_step = 1024 * 1024;
/// Bytes a shot reply adds around the base64 text: the envelope up to `"png_base64":"` and the closing `"}\n`.
const big_envelope = 256;
/// A connection that has not sent a valid token in this long is dropped.
const default_auth_timeout_ns = 5 * std.time.ns_per_s;
const max_tree_depth = 32;
/// Frames one `profile` reply carries (about 600 bytes each).
const max_profile_frames = 64;
const tree_limit = reply_max - 2048;
const Time = @import("../dev_time.zig").Time;
const max_logs = 256;

const busy_reply = "{\"ok\":false,\"error\":\"busy: another client is connected\",\"code\":\"busy\",\"hint\":\"" ++ Code.busy.hint() ++ "\"}\n";
const too_large_reply = "{\"ok\":false,\"error\":\"reply too large\",\"code\":\"reply_too_large\",\"hint\":\"" ++ Code.reply_too_large.hint() ++ "\"}\n";

pub const State = enum {
    idle,
    /// An executor step is running; it is over when `runLive` says so.
    step,
    /// The step finished by injecting input or asking for a shot: the reply goes out at the end of the frame, after the
    /// host delivered the input and the game captured the shot, so a failure there is still the step's.
    settle,
    /// `step N` while paused: the reply goes out after the last tick.
    step_n,
    /// A `run` script: the reply goes out when it ends.
    script,
    /// A profiler capture: the reply goes out after the `.gkprof` file is complete.
    capture,
};

pub const Control = struct {
    gpa: std.mem.Allocator,
    listener: net.Handle,
    client: net.Handle = net.invalid,
    port: u16,
    token: [wire.token_len]u8,
    discovery: [768:0]u8 = undefined,
    discovery_len: usize = 0,
    hooked_log: bool = false,

    // One allocation, split into these.
    block: []u8,
    in: []u8,
    cmd: []u8,
    scratch: []u8,
    out: []u8,
    big: []u8 = &.{},

    /// The sink of an upload begun on this connection and not yet ended.
    pushing: ?Agent.PushSink = null,
    in_len: usize = 0,
    discarding: bool = false,
    authed: bool = false,
    /// The client shut down its sending side: it asks for nothing more but may still read its answers.
    eof: bool = false,
    connected_ns: u64 = 0,
    auth_timeout_ns: u64 = default_auth_timeout_ns,
    conn_gen: u32 = 0,
    cmd_gen: u32 = 0,
    out_len: usize = 0,
    out_sent: usize = 0,
    big_len: usize = 0,
    big_sent: usize = 0,
    /// Replies committed to the client so far (not the busy refusal); tests wait on it.
    replied: u32 = 0,

    fba: std.heap.FixedBufferAllocator = undefined,
    state: State = .idle,
    kind: protocol.Cmd = .hello,
    id: ?i64 = null,
    req: protocol.Request = .{},
    frame: u32 = 0,
    shot_png: bool = false,
    tmp_path: [96]u8 = undefined,
    capture: ?profiler.CaptureHandle = null,

    time: Time = .init(0),
    step_start: u32 = 0,

    /// Starts listening and publishes the discovery file. `name` is the game's name. With `hook_log`, SDL's log output
    /// also fills the ring `logs` reads. Allocates its buffers here; nothing afterwards except documented exceptions.
    pub fn start(a: *Agent, port: u16, name: []const u8, hook_log: bool) !void {
        if (!enabled) return error.AgentControlDisabled;
        const gpa = a.gpa;
        const block = try gpa.alloc(u8, wire.max_line + 1 + wire.max_line + scratch_cap + out_cap);
        errdefer gpa.free(block);
        const listener, const bound = net.listen(port) catch |failure| {
            std.debug.print("gk: cannot listen on 127.0.0.1:{d}\n", .{port});
            return failure;
        };
        errdefer net.close(listener);
        const c = try gpa.create(Control);
        errdefer gpa.destroy(c);
        const now = sdl.SDL_GetTicksNS();
        c.* = .{
            .gpa = gpa,
            .listener = listener,
            .port = bound,
            .token = undefined,
            .block = block,
            .in = block[0 .. wire.max_line + 1],
            .cmd = block[wire.max_line + 1 ..][0..wire.max_line],
            .scratch = block[2 * wire.max_line + 1 ..][0..scratch_cap],
            .out = block[2 * wire.max_line + 1 + scratch_cap ..][0..out_cap],
            .time = .init(now),
        };
        try wire.newToken(std.Io.Threaded.global_single_threaded.io(), &c.token);
        try c.publish(a.captureDir(), name);
        if (hook_log) {
            sdl.SDL_GetLogOutputFunction(&previous_log, &previous_log_data);
            sdl.SDL_SetLogOutputFunction(captureLog, null);
            c.hooked_log = true;
        }
        a.control = c;
        a.on = true;
        std.debug.print("gk: live control on 127.0.0.1:{d}, discovery {s}\n", .{ bound, c.discovery[0..c.discovery_len] });
    }

    fn publish(c: *Control, dir: []const u8, name: []const u8) !void {
        var safe: [64]u8 = undefined;
        const pid = net.pid();
        const path = std.fmt.bufPrint(&c.discovery, "{s}/gk-ctl/{s}-{d}.zon", .{ dir, wire.fileSafe(&safe, name), pid }) catch return error.PathTooLong;
        c.discovery_len = path.len;
        c.discovery[path.len] = 0;
        var dir_buf: [768:0]u8 = undefined;
        const dir_path = std.fmt.bufPrintSentinel(&dir_buf, "{s}/gk-ctl", .{dir}, 0) catch return error.PathTooLong;
        if (!sdl.SDL_CreateDirectory(dir_path.ptr)) return error.CreateDirectory;
        var body: [512]u8 = undefined;
        var w: Writer = .fixed(&body);
        try wire.writeDiscovery(&w, .{ .port = c.port, .token = &c.token, .pid = pid, .name = name });
        if (!net.writePrivate(c.discovery[0..path.len :0], w.buffered())) return error.WriteDiscovery;
    }

    /// Closes the sockets, removes the discovery file and gives the log back. Pending replies, such as `quit`'s, get
    /// a short chance to leave.
    pub fn deinit(c: *Control, a: *Agent) void {
        var tries: u8 = 0;
        while (tries < 20 and c.client != net.invalid and (c.out_len != 0 or c.big_len != 0)) : (tries += 1) {
            c.flush();
            sdl.SDL_Delay(1);
        }
        if (c.capture) |handle| handle.cancel();
        c.dropClient();
        net.close(c.listener);
        net.shutdown();
        _ = sdl.SDL_RemovePath(&c.discovery);
        if (c.hooked_log) sdl.SDL_SetLogOutputFunction(previous_log, previous_log_data);
        const gpa = c.gpa;
        if (c.big.len != 0) gpa.free(c.big);
        gpa.free(c.block);
        gpa.destroy(c);
        a.control = null;
    }

    // Sockets

    /// Once per frame: accepts a client, sends what is queued, reads what has arrived. A command whose client left is
    /// cancelled; a `cancel` queued behind a running command is answered at once.
    pub fn poll(c: *Control, a: *Agent) void {
        // The client first, so one that just left makes room for the next.
        if (c.client != net.invalid) {
            c.flush();
            // Until nothing is waiting, so a client that sent a line and left is seen leaving in this very frame.
            while (c.client != net.invalid and !c.eof and c.in_len < c.in.len) {
                const n = net.recv(c.client, c.in[c.in_len..]) catch |failure| {
                    if (failure == error.Eof) c.eof = true else c.dropClient();
                    break;
                };
                if (n == 0) break;
                c.in_len += n;
            }
            // A client that sent its requests and shut down still gets its answers: it is dropped once every line it
            // sent was answered and the replies are out.
            if (c.client != net.invalid and c.eof and c.state == .idle and c.out_len == 0 and c.big_len == 0 and
                std.mem.indexOfScalar(u8, c.in[0..c.in_len], '\n') == null) c.dropClient();
            if (c.client != net.invalid and !c.authed and sdl.SDL_GetTicksNS() -| c.connected_ns > c.auth_timeout_ns) c.dropClient();
        }
        if (c.client == net.invalid and c.state != .idle) c.cancel(a);
        c.acceptNew(a);
        if (c.client != net.invalid and c.state != .idle) c.peekCancel(a);
    }

    /// Drops the running command, whoever it was for. A press in progress is cancelled.
    fn cancel(c: *Control, a: *Agent) void {
        switch (c.state) {
            .idle => return,
            .step, .settle => a.cancelStep(),
            .step_n => c.time.step_left = 0,
            .capture => {
                if (c.capture) |handle| handle.cancel();
                c.capture = null;
            },
            .script => {
                a.cancelStep();
                a.endScript();
            },
        }
        c.state = .idle;
    }

    /// When the next request waiting is `cancel`, answers the running command with an error and cancels it.
    fn peekCancel(c: *Control, a: *Agent) void {
        if (!c.authed or !c.ready()) return;
        const nl = std.mem.indexOfScalar(u8, c.in[0..c.in_len], '\n') orelse return;
        if (nl > 1024) return;
        var buf: [2048]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const env = protocol.parseEnvelope(fba.allocator(), c.in[0..nl]) catch return;
        if (!std.mem.eql(u8, env.cmd, "cancel")) return;
        if (env.token) |t| if (!wire.tokenEql(t, &c.token)) return;
        if (c.state == .capture)
            c.failStructured(.cancelled, "cancelled", "Start another capture when ready.")
        else
            c.fail(.cancelled, "cancelled", .{});
        c.cancel(a);
        c.consume(nl + 1);
        c.id = env.id;
        c.cmd_gen = c.conn_gen;
        var r = c.reply(true);
        r.raw(",\"cancelled\":true");
        r.end();
    }

    /// A connection that has not proved it knows the token gets one reply and no more.
    fn dropUnauthed(c: *Control) void {
        if (c.authed) return;
        c.flush();
        c.dropClient();
    }

    fn acceptNew(c: *Control, a: *Agent) void {
        // With no client, take one and leave the rest pending: they may be from a client that came and went, and the
        // next frame's read will show that before the next is taken. With one, refuse what is waiting.
        if (c.client == net.invalid) {
            if (net.accept(c.listener)) |h| c.adopt(h);
            return;
        }
        // A client that shut down its sending side is either waiting for its answers or gone; a command of a gone one
        // would hold the slot for good. Someone else asking for it settles which.
        if (c.eof) {
            if (net.accept(c.listener)) |h| {
                c.dropClient();
                c.cancel(a);
                c.adopt(h);
            }
            return;
        }
        var accepted: u8 = 0;
        while (accepted < 4) : (accepted += 1) {
            const h = net.accept(c.listener) orelse break;
            _ = net.send(h, busy_reply) catch 0;
            net.close(h);
        }
    }

    fn adopt(c: *Control, h: net.Handle) void {
        c.client = h;
        c.authed = false;
        c.eof = false;
        c.in_len = 0;
        c.discarding = false;
        c.out_len = 0;
        c.out_sent = 0;
        c.big_len = 0;
        c.big_sent = 0;
        c.connected_ns = sdl.SDL_GetTicksNS();
        c.conn_gen +%= 1;
    }

    fn dropClient(c: *Control) void {
        if (c.client == net.invalid) return;
        // An upload that was cut off must not keep its buffer.
        if (c.pushing) |sink| sink.abort(sink.userdata);
        c.pushing = null;
        net.close(c.client);
        c.client = net.invalid;
        c.eof = false;
        c.in_len = 0;
        c.out_len = 0;
        c.out_sent = 0;
        c.big_len = 0;
        c.big_sent = 0;
    }

    fn flush(c: *Control) void {
        if (c.client == net.invalid) return;
        while (c.out_sent < c.out_len) {
            const n = net.send(c.client, c.out[c.out_sent..c.out_len]) catch return c.dropClient();
            if (n == 0) return;
            c.out_sent += n;
        }
        c.out_len = 0;
        c.out_sent = 0;
        while (c.big_sent < c.big_len) {
            const n = net.send(c.client, c.big[c.big_sent..c.big_len]) catch return c.dropClient();
            if (n == 0) return;
            c.big_sent += n;
        }
        c.big_len = 0;
        c.big_sent = 0;
    }

    const Line = union(enum) { text: []const u8, oversize };

    /// The next request line, copied to `cmd` so it stays valid while a long command runs.
    fn takeLine(c: *Control) ?Line {
        while (true) {
            const nl = std.mem.indexOfScalar(u8, c.in[0..c.in_len], '\n');
            if (c.discarding) {
                const i = nl orelse {
                    c.in_len = 0;
                    return null;
                };
                c.consume(i + 1);
                c.discarding = false;
                continue;
            }
            if (nl) |i| {
                const line = std.mem.trimEnd(u8, c.in[0..i], "\r");
                @memcpy(c.cmd[0..line.len], line);
                c.consume(i + 1);
                if (line.len == 0) continue;
                return .{ .text = c.cmd[0..line.len] };
            }
            if (c.in_len > wire.max_line) {
                c.discarding = true;
                c.in_len = 0;
                return .oversize;
            }
            return null;
        }
    }

    fn consume(c: *Control, n: usize) void {
        std.mem.copyForwards(u8, c.in[0 .. c.in_len - n], c.in[n..c.in_len]);
        c.in_len -= n;
    }

    // Replies

    const Reply = struct {
        c: *Control,
        w: Writer,
        failed: bool = false,
        overflow_hint: ?[]const u8 = null,

        fn print(r: *Reply, comptime fmt: []const u8, args: anytype) void {
            r.w.print(fmt, args) catch {
                r.failed = true;
            };
        }

        fn raw(r: *Reply, bytes: []const u8) void {
            r.w.writeAll(bytes) catch {
                r.failed = true;
            };
        }

        /// Appends the closing brace and commits the reply; one that did not fit becomes a short error. A reply for a
        /// client that has gone away is dropped.
        fn end(r: *Reply) void {
            const c = r.c;
            if (c.client == net.invalid or c.cmd_gen != c.conn_gen) return;
            r.raw("}\n");
            if (r.failed) {
                if (r.overflow_hint) |hint| return c.failStructured(.reply_too_large, "reply too large", hint);
                const fallback = too_large_reply;
                const room = c.out[c.out_len..];
                if (room.len >= fallback.len) {
                    @memcpy(room[0..fallback.len], fallback);
                    c.out_len += fallback.len;
                    c.replied +%= 1;
                }
                return;
            }
            c.out_len += r.w.end;
            c.replied +%= 1;
        }
    };

    fn reply(c: *Control, success: bool) Reply {
        var r: Reply = .{ .c = c, .w = .fixed(c.out[c.out_len..]) };
        if (c.id) |id| r.print("{{\"id\":{d},\"ok\":{},\"frame\":{d}", .{ id, success, c.frame }) else r.print("{{\"ok\":{},\"frame\":{d}", .{ success, c.frame });
        return r;
    }

    fn ok(c: *Control) void {
        var r = c.reply(true);
        r.end();
    }

    /// A failed reply with the code's default hint. Use `failStructured` for a hint specific to the failure.
    fn fail(c: *Control, code: Code, comptime fmt: []const u8, args: anytype) void {
        var buf: [512]u8 = undefined;
        const text = wire.trimUtf8(std.fmt.bufPrint(&buf, fmt, args) catch buf[0..]);
        c.failStructured(code, text, code.hint());
    }

    // Requests

    fn ready(c: *Control) bool {
        return c.client != net.invalid and c.big_len == 0 and c.out.len - c.out_len >= reply_max;
    }

    /// Once per frame, when no script is running: finishes the running command, then starts queued ones until one
    /// takes time or the frame's budget of eight is used.
    pub fn drive(c: *Control, a: *Agent) void {
        c.frame = a.frame;
        var budget: u8 = 8;
        while (budget > 0) : (budget -= 1) {
            switch (c.state) {
                .idle => {},
                .step => switch (a.runLive()) {
                    .running => return,
                    .failed => {
                        c.failStep(a);
                        a.endLive();
                        c.state = .idle;
                    },
                    .done => {
                        c.ok();
                        a.endLive();
                        c.state = .idle;
                    },
                    // The step injected input this frame: the next command starts on the next one.
                    .done_next_frame => {
                        c.state = .settle;
                        break;
                    },
                },
                .capture => {
                    c.finishCapture();
                    if (c.state != .idle) return;
                },
                .settle, .step_n, .script => break,
            }
            if (!c.ready()) break;
            switch (c.takeLine() orelse break) {
                .text => |line| c.begin(a, line),
                .oversize => {
                    c.id = null;
                    c.fail(.line_too_long, "line too long (the limit is {d} bytes)", .{wire.max_line});
                    c.dropUnauthed();
                },
            }
        }
        c.flush();
    }

    /// Call after the frame: replies that wait for the frame's tick or shot go out here.
    pub fn endFrame(c: *Control, a: *Agent) void {
        c.frame = a.frame;
        switch (c.state) {
            .settle => c.settle(a),
            .step_n => if (c.time.step_left == 0 or c.time.interrupted_at != null) {
                const last = c.time.interrupted_at orelse c.time.stepped_ticks;
                var r = c.reply(true);
                r.print(",\"ticks\":{d}", .{last -% c.step_start});
                r.end();
                c.state = .idle;
            },
            .capture => c.finishCapture(),
            else => {},
        }
        c.flush();
    }

    /// A `run` script ended (passed or failed): reply and give the executor back.
    pub fn scriptDone(c: *Control, a: *Agent) void {
        c.frame = a.frame;
        if (a.status == .passed) {
            var r = c.reply(true);
            r.print(",\"steps\":{d}", .{a.steps.len});
            r.end();
        } else c.fail(.step_failed, "step {d} ({s}): {s}", .{ a.current_index + 1, a.kind, a.reasonText() });
        a.endScript();
        c.state = .idle;
        c.flush();
    }

    fn begin(c: *Control, a: *Agent, line: []const u8) void {
        c.id = null;
        c.cmd_gen = c.conn_gen;
        c.fba = .init(c.scratch);
        const scratch = c.fba.allocator();
        const env = protocol.parseEnvelope(scratch, line) catch |failure| {
            c.fail(.invalid_request, "invalid request: {s}", .{@errorName(failure)});
            return c.dropUnauthed();
        };
        c.id = env.id;
        if (!c.authed or env.token != null) {
            const good = if (env.token) |t| wire.tokenEql(t, &c.token) else false;
            if (!good) {
                c.fail(.unauthorized, "{s}", .{if (env.token == null) "token required" else "bad token"});
                c.flush();
                return c.dropClient();
            }
            c.authed = true;
        }
        const cmd = std.meta.stringToEnum(protocol.Cmd, env.cmd) orelse return c.fail(.unknown_command, "unknown command \"{s}\"", .{env.cmd});
        c.req = protocol.parseRequest(scratch, line) catch |failure| {
            if (cmd != .profile) return c.fail(.invalid_arg, "invalid arguments for {s}: {s}", .{ env.cmd, @errorName(failure) });
            var buf: [512]u8 = undefined;
            const message = std.fmt.bufPrint(&buf, "invalid arguments for profile: {s}", .{@errorName(failure)}) catch "invalid arguments for profile";
            return c.failStructured(.invalid_arg, message, "See the profile commands in gk-ctl --help.");
        };
        c.kind = cmd;
        const r = &c.req;
        switch (cmd) {
            .tap, .long_press, .drag, .hover, .wheel, .finger_down, .finger_move, .finger_up, .finger_cancel, .pinch, .key, .key_raw, .pad_connect, .pad_disconnect, .pad_button, .pad_axis, .text, .wait_frames, .wait_seconds, .wait_until, .expect, .log => if (isInput(cmd) and a.inHistory())
                c.failStructured(.wrong_state, "in history: input is not sent into the past", "gk-ctl resume to branch, or replay-to head")
            else switch (protocol.toStep(cmd, r)) {
                .bad => |message| if (cmd == .expect and r.budget != null)
                    c.failStructured(.invalid_arg, message, "Check the budget metric, comparison and frame count.")
                else
                    c.fail(.invalid_arg, "{s}", .{message}),
                .step => |step| {
                    a.beginLive(step);
                    c.state = .step;
                },
            },
            .clip => if (std.mem.eql(u8, r.action orelse "", "list")) c.clipList(a, r) else switch (protocol.toStep(cmd, r)) {
                .bad => |message| c.fail(.invalid_arg, "{s}", .{message}),
                .step => |step| {
                    a.beginLive(step);
                    c.state = .step;
                },
            },
            .call => {
                const name = r.name orelse return c.fail(.invalid_arg, "call needs a name", .{});
                if (a.findAction(name)) |action| {
                    c.callAction(action, r.args);
                } else if (a.findCommand(name) == null) {
                    var message: [512]u8 = undefined;
                    const text = std.fmt.bufPrint(&message, "no action \"{s}\" is registered", .{name}) catch "no action is registered";
                    c.failStructured(.not_found, text, "Use `gk-ctl help` to list registered actions.");
                } else switch (protocol.toStep(cmd, r)) {
                    .bad => |message| c.fail(.invalid_arg, "{s}", .{message}),
                    .step => |step| {
                        a.beginLive(step);
                        c.state = .step;
                    },
                }
            },
            .shot => c.startShot(a, r),
            .hello => c.hello(a),
            .query => c.query(a, r),
            .tree => c.tree(a, r),
            .pause => {
                c.time.setPaused(true);
                c.pauseState();
            },
            .@"resume" => {
                // In the rewind history, resume branches: the future after the cursor is dropped (D1).
                const branched = a.branchHistory();
                c.time.setPaused(false);
                var rep = c.reply(true);
                rep.print(",\"paused\":{}", .{c.time.paused});
                if (branched) |t| rep.print(",\"branched_at\":{d}", .{t});
                rep.end();
            },
            .step => {
                const n = r.n orelse return c.fail(.invalid_arg, "step needs n", .{});
                if (!c.time.paused) return c.fail(.wrong_state, "step needs the game paused; send pause first", .{});
                if (n == 0 or n > 1_000_000) return c.fail(.invalid_arg, "n must be between 1 and 1000000", .{});
                c.time.step_left = n;
                c.time.interrupted_at = null;
                c.step_start = c.time.stepped_ticks;
                c.state = .step_n;
            },
            .speed => {
                const s = r.speed orelse return c.fail(.invalid_arg, "speed needs speed", .{});
                if (!(s >= Time.min_speed and s <= Time.max_speed)) return c.fail(.invalid_arg, "speed must be between {d} and {d}", .{ Time.min_speed, Time.max_speed });
                c.time.setSpeed(s);
                var rep = c.reply(true);
                rep.print(",\"speed\":{d}", .{s});
                rep.end();
            },
            .logs => c.logs(r),
            .profile => c.profile(a, r),
            .commands => c.commands(a, r),
            .get => c.get(a, r),
            // Compiled out with asset hot reload: a release build answers as if the command did not exist.
            .push => if (comptime @import("host_options").asset_hot_reload) c.push(a, r) else c.fail(.unknown_command, "unknown command \"push\"", .{}),
            .record => c.record(a, r),
            // A flow sends input, which the past does not take (as for single input steps).
            .run => if (a.inHistory())
                c.failStructured(.wrong_state, "in history: a flow's input is not sent into the past", "gk-ctl resume to branch, or replay-to head")
            else
                c.runScript(a, r),
            // Nothing is running when a request is read.
            .cancel => {
                var rep = c.reply(true);
                rep.raw(",\"cancelled\":false");
                rep.end();
            },
            .quit => {
                a.stop_requested = true;
                c.ok();
            },
        }
    }

    fn isInput(cmd: protocol.Cmd) bool {
        return switch (cmd) {
            .tap, .long_press, .drag, .hover, .wheel, .finger_down, .finger_move, .finger_up, .finger_cancel, .pinch, .key, .key_raw, .pad_connect, .pad_disconnect, .pad_button, .pad_axis, .text => true,
            else => false,
        };
    }

    fn pauseState(c: *Control) void {
        var r = c.reply(true);
        r.print(",\"paused\":{}", .{c.time.paused});
        r.end();
    }

    fn hello(c: *Control, a: *Agent) void {
        var r = c.reply(true);
        r.print(",\"version\":{d},\"name\":{f},\"pid\":{d},\"paused\":{},\"speed\":{d},\"hz\":{d},\"headless\":{}", .{ wire.version, Json{ .s = a.name }, net.pid(), c.time.paused, c.time.speed, a.hz, a.headless });
        if (a.fixed_hz) |hz| r.print(",\"fixed_hz\":{d}", .{hz}) else r.raw(",\"fixed_hz\":null");
        if (a.heldText().len != 0) r.print(",\"failure\":{f}", .{Json{ .s = a.heldText() }});
        r.end();
    }

    /// `clip` with action `list`: the clips of every screen, or of the component instance `path` names, with the time and
    /// state of the ones that play.
    fn clipList(c: *Control, a: *Agent, req: *const protocol.Request) void {
        const found: ?Agent.Found = if (req.path) |path| (a.find(path) orelse return c.failNodeMissing(path)) else null;
        if (found) |f| if (f.screen.clipDocument(f.id) == null)
            return c.failStructured(.invalid_arg, "node is not the root of a component instance, so it has no clips", "Use `gk-ctl ui clip list` for the screens' clips, or a path to the root of a component instance.");
        var r = c.reply(true);
        r.raw(",\"clips\":[");
        var first = true;
        if (found) |f| {
            writeClips(&r, f.screen, "on", req.path.?, f.id, &first);
        } else for (a.screens.items) |entry| writeClips(&r, entry.screen, "screen", entry.name orelse "", null, &first);
        r.raw("]");
        r.end();
    }

    /// `owner_key` is `screen` (the registered name) or `on` (the path of the instance).
    fn writeClips(r: *Reply, screen: *ui.Screen, comptime owner_key: []const u8, name: []const u8, on: ?ui.tree.Id, first: *bool) void {
        const doc = screen.clipDocument(on) orelse return;
        const model = screen.runtime.model;
        const d = model.documents[doc];
        for (d.clip_names, 0..) |clip_name, i| {
            const clip = model.clips[d.first_clip + i];
            r.print("{s}{{\"" ++ owner_key ++ "\":{f},\"name\":{f},\"length\":{d},\"loop\":{}", .{ if (first.*) "" else ",", Json{ .s = name }, Json{ .s = clip_name }, clip.length, clip.loop });
            first.* = false;
            if (screen.clipHandle(clip_name, on)) |h| {
                r.print(",\"state\":\"{s}\",\"time\":{d}", .{ @tagName(screen.clipStatus(h).?), screen.clipTime(h).? });
            } else r.raw(",\"state\":\"idle\"");
            r.raw("}");
        }
    }

    fn commands(c: *Control, a: *Agent, req: *const protocol.Request) void {
        const selected_name = req.name;
        if (selected_name) |name| {
            if (a.findAction(name) == null and !hasName(a.commands[0..a.command_count], name) and
                !hasName(a.queries[0..a.query_count], name))
            {
                return c.failStructured(.not_found, "No command or query has that name.", "Use gk-ctl help to list registered commands.");
            }
        }
        var r = c.reply(true);
        r.raw(",\"commands\":[");
        var first = true;
        for (a.commands[0..a.command_count]) |cmd| if (matchesName(cmd.name, selected_name)) {
            r.print("{s}{f}", .{ if (first) "" else ",", Json{ .s = cmd.name } });
            first = false;
        };
        for (a.actions[0..a.action_count]) |action| if (matchesName(action.name, selected_name)) {
            r.print("{s}{f}", .{ if (first) "" else ",", Json{ .s = action.name } });
            first = false;
        };
        r.raw("],\"queries\":[");
        first = true;
        for (a.queries[0..a.query_count]) |q| if (matchesName(q.name, selected_name)) {
            r.print("{s}{f}", .{ if (first) "" else ",", Json{ .s = q.name } });
            first = false;
        };
        r.raw("],\"specs\":{");
        first = true;
        var omitted: u32 = 0;
        for (a.commands[0..a.command_count]) |cmd| if (cmd.spec) |spec| {
            if (matchesName(cmd.name, selected_name)) writeSpecIfRoom(&r, &first, &omitted, cmd.name, spec);
        };
        for (a.actions[0..a.action_count]) |action| {
            if (matchesName(action.name, selected_name)) writeSpecIfRoom(&r, &first, &omitted, action.name, action.spec);
        }
        for (a.queries[0..a.query_count]) |q| if (q.spec) |spec| {
            if (matchesName(q.name, selected_name)) writeSpecIfRoom(&r, &first, &omitted, q.name, spec);
        };
        r.raw("}");
        // The names always fit; a registry whose specs do not leaves the later ones out and says so.
        if (omitted != 0) r.print(",\"specs_omitted\":{d},\"hint\":\"{s}\"", .{ omitted, specs_omitted_hint });
        r.overflow_hint = specs_omitted_hint;
        r.end();
    }

    const specs_omitted_hint = "Some specs did not fit the 56 KiB live-control reply; ask for one with gk-ctl help NAME.";
    /// Room kept after the specs for the closing text and the reply's final brace.
    const specs_tail_reserve = 512;

    /// One spec, or nothing (counted in `omitted`) when it would push the reply past its size.
    fn writeSpecIfRoom(r: *Reply, first: *bool, omitted: *u32, name: []const u8, spec: Agent.Spec) void {
        if (r.failed) return;
        const mark = r.w.end;
        var was_first = first.*;
        writeNamedSpec(r, &was_first, name, spec);
        if (r.failed or r.w.end + specs_tail_reserve > @min(r.w.buffer.len, reply_max)) {
            r.w.end = mark;
            r.failed = false;
            omitted.* += 1;
            return;
        }
        first.* = was_first;
    }

    fn hasName(entries: anytype, name: []const u8) bool {
        for (entries) |entry| if (std.mem.eql(u8, entry.name, name)) return true;
        return false;
    }

    fn matchesName(name: []const u8, selected_name: ?[]const u8) bool {
        return if (selected_name) |selected| std.mem.eql(u8, name, selected) else true;
    }

    fn writeNamedSpec(r: *Reply, first: *bool, name: []const u8, spec: Agent.Spec) void {
        r.print("{s}{f}:", .{ if (first.*) "" else ",", Json{ .s = name } });
        first.* = false;
        r.raw("{\"description\":");
        r.print("{f},\"args\":[", .{Json{ .s = spec.description }});
        for (spec.args, 0..) |arg, i| {
            r.print("{s}{{\"name\":{f},\"type\":{f},\"required\":{},\"default\":", .{
                if (i == 0) "" else ",",
                Json{ .s = arg.name },
                Json{ .s = arg.type },
                arg.required,
            });
            if (arg.default) |default| r.print("{f}", .{Json{ .s = default }}) else r.raw("null");
            r.print(",\"doc\":{f}}}", .{Json{ .s = arg.doc }});
        }
        r.raw("],\"example\":");
        r.print("{f}}}", .{Json{ .s = spec.example }});
    }

    fn callAction(c: *Control, action: Agent.Action, args: []const u8) void {
        const reply_start = c.out_len + action_prefix_reserve;
        const end = c.out_len + reply_max - action_suffix_reserve;
        var writer: Writer = .fixed(c.out[reply_start..end]);
        action.run(action.userdata, args, &writer) catch |failure| {
            if (failure == error.WriteFailed) return c.failStructured(
                .reply_too_large,
                "action response exceeded the 56 KiB live-control reply limit",
                "Use limit/offset to page scene, assets or history data, or run the local gk-scene CLI.",
            );
            return c.fail(.action_failed, "action \"{s}\" failed: {s}", .{ action.name, @errorName(failure) });
        };
        const bytes = std.mem.trim(u8, writer.buffered(), " \t\r\n");
        const is_success = Agent.actionReplyOk(bytes) orelse return c.fail(.action_failed, "action \"{s}\" returned an invalid reply", .{action.name});
        if (bytes.len < 2 or bytes[0] != '{' or bytes[bytes.len - 1] != '}')
            return c.fail(.action_failed, "action \"{s}\" returned an invalid reply", .{action.name});

        const body = bytes[1 .. bytes.len - 1];
        var output: Writer = .fixed(c.out[c.out_len..][0..reply_max]);
        if (c.id) |id| output.print("{{\"id\":{d},", .{id}) catch return c.replyTooLarge() else output.writeByte('{') catch return c.replyTooLarge();
        const body_at = output.end;
        const destination = c.out[c.out_len + body_at ..][0..body.len];
        std.mem.copyForwards(u8, destination, body);
        output.end += body.len;
        output.print(",\"frame\":{d}}}\n", .{c.frame}) catch return c.replyTooLarge();
        c.out_len += output.end;
        c.replied +%= 1;
        _ = is_success;
    }

    fn replyTooLarge(c: *Control) void {
        const fallback = too_large_reply;
        const room = c.out[c.out_len..];
        if (room.len < fallback.len) return;
        @memcpy(room[0..fallback.len], fallback);
        c.out_len += fallback.len;
        c.replied +%= 1;
    }

    /// The running live step failed: an `expect` (a plain one or a budget) is `expect_failed`, any other step `step_failed`.
    fn failStep(c: *Control, a: *Agent) void {
        if (c.kind != .expect) return c.fail(.step_failed, "{s}", .{a.reasonText()});
        const hint = if (c.req.budget != null)
            "Check the metric, recent profiler frames and budget threshold."
        else if (c.req.world != null or c.req.query != null)
            "Read the value with `gk-ctl world get PATH`; the check runs at a frame boundary, before the tick."
        else
            "Query the node or take a shot to see the state the expectation saw.";
        c.failStructured(.expect_failed, wire.trimUtf8(a.reasonText()), hint);
    }

    fn failShotTooLarge(c: *Control, size: usize) void {
        var buf: [160]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "the shot is {d} bytes and a reply takes at most {d}", .{ size, max_shot_png }) catch "the shot is too large for a reply";
        c.failStructured(.reply_too_large, text, "Give a path.");
    }

    fn failNodeMissing(c: *Control, path: []const u8) void {
        var buf: [512]u8 = undefined;
        const text = wire.trimUtf8(std.fmt.bufPrint(&buf, "node \"{s}\" does not exist", .{path}) catch buf[0..]);
        c.failStructured(.not_found, text, "Use `gk-ctl tree` to list node paths.");
    }

    fn failStructured(c: *Control, code: Code, message: []const u8, hint: []const u8) void {
        var r = c.reply(false);
        r.print(",\"error\":{f},\"code\":\"{s}\",\"hint\":{f}", .{ Json{ .s = message }, @tagName(code), Json{ .s = hint } });
        r.end();
    }

    fn get(c: *Control, a: *Agent, req: *const protocol.Request) void {
        const name = req.name orelse return c.fail(.invalid_arg, "get needs a name", .{});
        const q = for (a.queries[0..a.query_count]) |q| {
            if (std.mem.eql(u8, q.name, name)) break q;
        } else return c.fail(.not_found, "no query \"{s}\" is registered", .{name});
        var r = c.reply(true);
        r.raw(",\"value\":");
        // Every query gets the same cap: the reply limit, with room for the closing brace and newline.
        const limit = @min(r.w.buffer.len, reply_max) -| "}\n".len;
        var body: Writer = .fixed(r.w.buffer[@min(r.w.end, limit)..limit]);
        q.run(q.userdata, &body) catch |failure| {
            if (failure != error.WriteFailed) return c.fail(.action_failed, "query \"{s}\" failed: {s}", .{ name, @errorName(failure) });
            r.failed = true;
            r.overflow_hint = "The query response exceeded the 56 KiB live-control reply limit. Reduce the number or size of the values it returns.";
            return r.end();
        };
        if (body.end == 0) return c.fail(.action_failed, "query \"{s}\" wrote no value", .{name});
        r.w.end += body.end;
        r.end();
    }

    /// The most raw bytes one `push` chunk may carry (its base64 form fits a request line).
    pub const max_push_chunk = 32 * 1024;
    /// The largest file one `push` may announce.
    pub const max_push_bytes: u64 = 256 * 1024 * 1024;

    fn push(c: *Control, a: *Agent, req: *const protocol.Request) void {
        const sink = a.push_sink orelse return c.fail(.unsupported, "this game does not accept pushed assets (it installs no asset reloader, or hot reload is compiled out)", .{});
        const action = req.action orelse return c.fail(.invalid_arg, "push needs an action: begin, chunk, end or abort", .{});
        if (std.mem.eql(u8, action, "begin")) {
            const name = req.name orelse return c.fail(.invalid_arg, "push begin needs a name", .{});
            const size = req.size orelse return c.fail(.invalid_arg, "push begin needs a size", .{});
            if (size == 0 or size > max_push_bytes) return c.fail(.invalid_arg, "push size must be between 1 and {d} bytes", .{max_push_bytes});
            sink.begin(sink.userdata, name, size) catch |failure| return c.fail(.action_failed, "push begin failed: {s}", .{@errorName(failure)});
            c.pushing = sink;
            var r = c.reply(true);
            r.raw(",\"received\":0");
            r.end();
        } else if (std.mem.eql(u8, action, "chunk")) {
            const offset = req.offset orelse return c.fail(.invalid_arg, "push chunk needs an offset", .{});
            const text = req.data orelse return c.fail(.invalid_arg, "push chunk needs data (base64)", .{});
            const decoder = std.base64.standard.Decoder;
            const len = decoder.calcSizeForSlice(text) catch return c.fail(.invalid_arg, "push chunk data is not base64", .{});
            if (len > max_push_chunk) return c.fail(.invalid_arg, "a push chunk carries at most {d} bytes", .{max_push_chunk});
            const bytes = c.fba.allocator().alloc(u8, len) catch return c.fail(.invalid_arg, "push chunk too large for the request scratch", .{});
            decoder.decode(bytes, text) catch return c.fail(.invalid_arg, "push chunk data is not base64", .{});
            sink.chunk(sink.userdata, offset, bytes) catch |failure| return c.fail(.action_failed, "push chunk failed: {s}", .{@errorName(failure)});
            var r = c.reply(true);
            r.print(",\"received\":{d}", .{offset + bytes.len});
            r.end();
        } else if (std.mem.eql(u8, action, "end")) {
            const hash: ?u64 = if (req.hash) |h| std.fmt.parseInt(u64, h, 16) catch return c.fail(.invalid_arg, "push hash is 16 hex digits", .{}) else null;
            var r = c.reply(true);
            r.raw(",\"push\":");
            const before = r.w.end;
            c.pushing = null;
            sink.end(sink.userdata, hash, &r.w) catch |failure| return c.fail(.action_failed, "push end failed: {s}", .{@errorName(failure)});
            if (r.w.end == before) return c.fail(.action_failed, "push end wrote no result", .{});
            r.end();
        } else if (std.mem.eql(u8, action, "abort")) {
            sink.abort(sink.userdata);
            c.pushing = null;
            c.ok();
        } else c.fail(.invalid_arg, "push action must be begin, chunk, end or abort", .{});
    }

    fn logs(c: *Control, req: *const protocol.Request) void {
        var r = c.reply(true);
        r.raw(",\"lines\":[");
        if (enabled) ring.write(&r, @min(req.n orelse 50, max_logs));
        r.raw("]");
        r.end();
    }

    /// The profiler's newest frames, zones, spikes or capture. `action` can also change profiler switches.
    fn profile(c: *Control, a: *Agent, req: *const protocol.Request) void {
        if (!profiler.enabled) return c.failStructured(
            .unsupported,
            "the profiler is not compiled in; build the game with -Dprofiler=true",
            "Use a Debug build or enable the profiler in the game build.",
        );
        const p = &profiler.global;
        if (req.action) |action| {
            if (std.mem.eql(u8, action, "show")) p.overlay = true else if (std.mem.eql(u8, action, "hide")) p.overlay = false else if (std.mem.eql(u8, action, "toggle")) p.overlay = !p.overlay else if (std.mem.eql(u8, action, "gpu_sync_on")) p.gpu_sync = true else if (std.mem.eql(u8, action, "gpu_sync_off")) p.gpu_sync = false else if (std.mem.eql(u8, action, "gpu_split_on")) {
                p.gpu_sync = true;
                p.gpu_split = true;
            } else if (std.mem.eql(u8, action, "gpu_split_off")) p.gpu_split = false else if (std.mem.eql(u8, action, "uncap_on")) p.uncap = true else if (std.mem.eql(u8, action, "uncap_off")) p.uncap = false else if (std.mem.eql(u8, action, "gpu_passes_on")) gpu_timing.enabled = true else if (std.mem.eql(u8, action, "gpu_passes_off")) gpu_timing.enabled = false else if (std.mem.eql(u8, action, "gpu_passes_split_on")) gpu_timing.scene_split = true else if (std.mem.eql(u8, action, "gpu_passes_split_off")) gpu_timing.scene_split = false else if (std.mem.eql(u8, action, "read") or std.mem.eql(u8, action, "top") or std.mem.eql(u8, action, "zones") or std.mem.eql(u8, action, "spikes") or std.mem.eql(u8, action, "capture")) {} else return c.failStructured(
                .invalid_arg,
                "profile action must be read, top, show, hide, toggle, gpu_sync_on, gpu_sync_off, gpu_split_on, gpu_split_off, uncap_on, uncap_off, gpu_passes_on, gpu_passes_off, gpu_passes_split_on, gpu_passes_split_off, zones, spikes or capture",
                "See the profile commands in gk-ctl --help.",
            );
        }
        if (req.action) |action| {
            if (std.mem.eql(u8, action, "top") or std.mem.eql(u8, action, "zones") or std.mem.eql(u8, action, "spikes")) {
                const frames = req.frames orelse 60;
                if (frames == 0 or frames > profiler.ring_len) return c.failStructured(
                    .invalid_arg,
                    std.fmt.comptimePrint("query frames must be between 1 and {d}", .{profiler.ring_len}),
                    "Choose a valid --frames count.",
                );
                const spike_ms = req.ms orelse 16.6;
                if (!std.math.isFinite(spike_ms) or spike_ms <= 0) return c.failStructured(
                    .invalid_arg,
                    "spike threshold must be finite and greater than zero",
                    "Use a positive finite --ms.",
                );
                var r = c.reply(true);
                r.overflow_hint = "Try fewer frames or use a capture with gk-prof.";
                r.raw(",");
                const query_kind: profiler.Query = if (std.mem.eql(u8, action, "top")) .top else if (std.mem.eql(u8, action, "zones")) .zones else .spikes;
                profiler.writeQuery(&r.w, query_kind, frames, spike_ms) catch {
                    r.failed = true;
                };
                r.end();
                return;
            }
            if (std.mem.eql(u8, action, "capture")) return c.startCapture(a, req);
        }
        var r = c.reply(true);
        r.overflow_hint = "Try fewer frames or use a capture with gk-prof.";
        r.print(",\"overlay\":{},\"gpu_passes\":{},\"gpu_passes_split\":{},\"uncap\":{},\"present_mode\":\"{s}\",", .{ p.overlay, gpu_timing.enabled, gpu_timing.scene_split, p.uncap, @tagName(gpu_clock.presentMode()) });
        p.writeJson(&r.w, @min(req.frames orelse req.n orelse 30, max_profile_frames)) catch {
            r.failed = true;
        };
        r.end();
    }

    fn startCapture(c: *Control, a: *Agent, req: *const protocol.Request) void {
        const frames = req.frames;
        const ms = req.ms;
        if ((frames == null) == (ms == null)) return c.failStructured(
            .invalid_arg,
            "profile capture needs exactly one of frames or ms",
            "Use profile capture N for a fixed length or profile capture-spike --ms T for a spike.",
        );
        if (frames != null and req.before != null) return c.failStructured(
            .invalid_arg,
            "capture before only applies to a spike capture",
            "Use --before with profile capture-spike.",
        );
        const request: profiler.CaptureRequest = if (frames) |n|
            .{ .frames = n }
        else
            .{ .spike = .{ .ms = ms.?, .before = req.before orelse 60 } };
        c.capture = profiler.startCapture(request, a.captureDir(), req.out) catch |failure| return c.failCapture(failure);
        c.state = .capture;
    }

    fn failCapture(c: *Control, failure: anyerror) void {
        var buf: [512]u8 = undefined;
        const message = std.fmt.bufPrint(&buf, "profiler capture failed: {s}", .{@errorName(failure)}) catch "profiler capture failed";
        switch (failure) {
            error.InvalidFrameCount => c.failStructured(.invalid_arg, message, "Choose a capture length from 1 to 4096 frames."),
            error.InvalidSpike => c.failStructured(.invalid_arg, message, "Use a positive finite --ms and a valid --before count."),
            error.SpikeCaptureTooLarge => c.failStructured(.invalid_arg, message, "Try a smaller --before count."),
            error.InvalidCaptureName => c.failStructured(.invalid_arg, message, "Use a .gkprof basename for --out."),
            error.CapturePending => c.failStructured(.capture_pending, message, "Wait for the current capture to finish."),
            else => c.failStructured(.capture_failed, message, "Check the capture settings and output directory."),
        }
    }

    fn finishCapture(c: *Control) void {
        const handle = c.capture.?;
        if (handle.status() == .pending) return;
        c.capture = null;
        switch (handle.status()) {
            .idle => {
                c.state = .idle;
                c.failStructured(.capture_stopped, "profiler capture stopped before completion", "Start another capture.");
            },
            .pending => unreachable,
            .ready => {
                c.state = .idle;
                var r = c.reply(true);
                r.print(",\"path\":{f}", .{Json{ .s = handle.path }});
                r.end();
            },
            .failed => {
                c.state = .idle;
                c.failCapture(handle.failure().?);
            },
        }
    }

    fn record(c: *Control, a: *Agent, req: *const protocol.Request) void {
        if (comptime !agent_mod.capture_on) return c.fail(.unsupported, agent_mod.capture_off_message, .{});
        const action = req.action orelse return c.fail(.invalid_arg, "record needs action start or stop", .{});
        if (std.mem.eql(u8, action, "start")) {
            const path = req.path orelse return c.fail(.invalid_arg, "record start needs a path", .{});
            if (a.recorder != null) return c.fail(.wrong_state, "already recording to {s}", .{a.record_path});
            if (!a.startRecording(path)) return c.fail(.invalid_arg, "the record path is too long", .{});
            var r = c.reply(true);
            r.print(",\"path\":{f},\"fixed_step\":{}", .{ Json{ .s = path }, a.fixed_hz != null });
            r.end();
        } else if (std.mem.eql(u8, action, "stop")) {
            if (a.recorder == null) return c.fail(.wrong_state, "not recording", .{});
            const steps = a.stopRecording() catch return c.fail(.io_failed, "{s}", .{a.reasonText()});
            var r = c.reply(true);
            r.print(",\"steps\":{d},\"path\":{f}", .{ steps, Json{ .s = a.record_path } });
            r.end();
        } else c.fail(.invalid_arg, "record action must be start or stop", .{});
    }

    fn runScript(c: *Control, a: *Agent, req: *const protocol.Request) void {
        var loaded: ?[]const u8 = null;
        var size: usize = 0;
        var raw: ?*anyopaque = null;
        defer if (raw) |ptr| sdl.SDL_free(ptr);
        const name = req.path orelse req.name orelse "live";
        if (req.source) |source| loaded = source else if (req.path) |path| {
            var buf: [1024:0]u8 = undefined;
            const pathz = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return c.fail(.invalid_arg, "the script path is too long", .{});
            raw = sdl.SDL_LoadFile(pathz.ptr, &size);
            if (raw == null) return c.fail(.io_failed, "script {s}: cannot read: {s}", .{ path, std.mem.span(sdl.SDL_GetError()) });
            loaded = @as([*]const u8, @ptrCast(raw.?))[0..size];
        } else return c.fail(.invalid_arg, "run needs a path or source", .{});
        if (a.has_script and a.status == .running) return c.fail(.wrong_state, "a script is already running", .{});
        a.startScript(name, loaded.?) catch return c.fail(.invalid_arg, "{s}", .{a.reasonText()});
        c.state = .script;
    }

    // Looking at the UI

    fn nodeFields(w: *Writer, found: Agent.Found, path: []const u8) !void {
        const rt = &found.screen.runtime;
        try w.print("\"path\":{f}", .{Json{ .s = path }});
        if (found.screen.read(found.id)) |info| {
            const origin = ui.layout.canvasToDevice(rt, .{ info.rect.x, info.rect.y });
            try w.print(",\"visible\":{},\"rect\":{{\"x\":{d},\"y\":{d},\"w\":{d},\"h\":{d}}}", .{ info.visible, origin[0], origin[1], info.rect.w * rt.scale, info.rect.h * rt.scale });
        } else |_| try w.writeAll(",\"visible\":false,\"rect\":null");
        if (Agent.textOfId(found)) |text| try w.print(",\"text\":{f}", .{Json{ .s = text }}) else try w.writeAll(",\"text\":null");
    }

    fn query(c: *Control, a: *Agent, req: *const protocol.Request) void {
        const path = req.path orelse return c.fail(.invalid_arg, "query needs a path", .{});
        const found = a.find(path) orelse return c.failNodeMissing(path);
        var r = c.reply(true);
        r.raw(",");
        nodeFields(&r.w, found, path) catch {
            r.failed = true;
        };
        var children: u32 = 0;
        const rt = &found.screen.runtime;
        var child = rt.nodes[rt.slot(found.id).?].first;
        while (child) |i| : (child = rt.nodes[i].next) children += 1;
        r.print(",\"children\":{d}", .{children});
        r.end();
    }

    fn tree(c: *Control, a: *Agent, req: *const protocol.Request) void {
        const depth = @min(req.depth orelse 3, max_tree_depth);
        var r = c.reply(true);
        r.raw(",\"nodes\":[");
        var first = true;
        var truncated = false;
        if (req.path) |path| {
            const found = a.find(path) orelse return c.failNodeMissing(path);
            truncated = writeTree(&r.w, found, path, depth, &first) catch blk: {
                r.failed = true;
                break :blk true;
            };
        } else for (a.screens.items) |entry| {
            const found: Agent.Found = .{ .screen = entry.screen, .id = entry.screen.runtime.publicId(0) };
            truncated = (writeTree(&r.w, found, entry.name orelse "", depth, &first) catch blk: {
                r.failed = true;
                break :blk true;
            }) or truncated;
        }
        r.print("],\"truncated\":{}", .{truncated});
        r.end();
    }

    /// Writes the subtree of `found` down to `max_depth` levels, parents before children. True when the output limit
    /// or a path too long for the buffer cut it short.
    fn writeTree(w: *Writer, found: Agent.Found, base: []const u8, max_depth: u32, first: *bool) !bool {
        const rt = &found.screen.runtime;
        const root = rt.slot(found.id) orelse return false;
        var path: [512]u8 = undefined;
        var ends: [max_tree_depth + 1]usize = undefined;
        if (base.len > path.len) return true;
        @memcpy(path[0..base.len], base);
        ends[0] = base.len;
        var cut = false;
        var idx = root;
        var depth: u32 = 0;
        while (true) {
            if (w.end > tree_limit) return true;
            if (idx < rt.static_count or rt.nodes[idx].item_root != null) {
                const id = rt.publicId(idx);
                if (!first.*) try w.writeByte(',');
                first.* = false;
                try w.writeByte('{');
                try nodeFields(w, .{ .screen = found.screen, .id = id }, path[0..ends[depth]]);
                try w.print(",\"depth\":{d}}}", .{depth});
            }
            if (depth < max_depth) {
                var child = rt.nodes[idx].first;
                while (child) |i| : (child = rt.nodes[i].next) {
                    if (pushName(&path, &ends, depth + 1, rt.nodes[i].p.name)) {
                        idx = i;
                        depth += 1;
                        break;
                    }
                    cut = true;
                }
                if (child != null) continue;
            }
            // Next sibling, climbing as far as needed.
            while (true) {
                if (idx == root) return cut;
                var sibling = rt.nodes[idx].next;
                while (sibling) |i| : (sibling = rt.nodes[i].next) {
                    if (pushName(&path, &ends, depth, rt.nodes[i].p.name)) break;
                    cut = true;
                }
                if (sibling) |i| {
                    idx = i;
                    break;
                }
                idx = rt.nodes[idx].parent.?;
                depth -= 1;
            }
        }
    }

    /// Sets the path of a node at `depth` to its parent's path plus `name`; false when it does not fit.
    fn pushName(path: *[512]u8, ends: *[max_tree_depth + 1]usize, depth: u32, name: []const u8) bool {
        const at = ends[depth - 1];
        const sep: usize = if (at > 0) 1 else 0;
        if (at + sep + name.len > path.len) return false;
        if (sep == 1) path[at] = '/';
        @memcpy(path[at + sep ..][0..name.len], name);
        ends[depth] = at + sep + name.len;
        return true;
    }

    // Shots

    fn startShot(c: *Control, a: *Agent, req: *const protocol.Request) void {
        c.shot_png = req.path == null;
        // Temporary screenshots live beside the discovery file.
        const path = req.path orelse (if (!a.out_explicit and std.mem.eql(u8, a.out_dir, "."))
            std.fmt.bufPrint(&c.tmp_path, "artifacts/gk-ctl/shot-{d}.png", .{net.pid()})
        else
            std.fmt.bufPrint(&c.tmp_path, "gk-ctl/shot-{d}.png", .{net.pid()})) catch unreachable;
        switch (protocol.toStep(.shot, &.{ .path = path })) {
            .bad => |message| c.fail(.invalid_arg, "{s}", .{message}),
            .step => |step| {
                a.beginLive(step);
                c.state = .step;
            },
        }
    }

    fn settle(c: *Control, a: *Agent) void {
        c.state = .idle;
        defer a.endLive();
        if (a.step_failed) return c.failStep(a);
        if (c.kind == .shot) return c.finishShot(a);
        c.ok();
    }

    fn finishShot(c: *Control, a: *Agent) void {
        const path = a.shot_buf[0..a.shot_len :0];
        if (!c.shot_png) {
            var r = c.reply(true);
            r.print(",\"path\":{f}", .{Json{ .s = path }});
            return r.end();
        }
        var size: usize = 0;
        const raw = sdl.SDL_LoadFile(path.ptr, &size) orelse return c.fail(.io_failed, "cannot read the shot: {s}", .{std.mem.span(sdl.SDL_GetError())});
        defer sdl.SDL_free(raw);
        defer _ = sdl.SDL_RemovePath(path.ptr);
        if (size > max_shot_png) return c.failShotTooLarge(size);
        if (c.client == net.invalid or c.cmd_gen != c.conn_gen) return;
        // A shot is rare and dev-only: the reply buffer is allocated on the first one returned and regrown, kept, when a
        // larger one arrives (nothing is in flight in it: `ready` waits for `big_len == 0`).
        const need = std.mem.alignForward(usize, std.base64.standard.Encoder.calcSize(size) + big_envelope, big_step);
        if (c.big.len < need) {
            const grown = c.gpa.alloc(u8, need) catch return c.fail(.internal, "out of memory", .{});
            if (c.big.len != 0) c.gpa.free(c.big);
            c.big = grown;
        }
        var w: Writer = .fixed(c.big);
        if (c.id) |id| w.print("{{\"id\":{d},\"ok\":true,\"frame\":{d}", .{ id, c.frame }) catch unreachable else w.print("{{\"ok\":true,\"frame\":{d}", .{c.frame}) catch unreachable;
        w.print(",\"format\":\"png\",\"bytes\":{d},\"png_base64\":\"", .{size}) catch unreachable;
        const encoded = std.base64.standard.Encoder.encode(c.big[w.end..], @as([*]const u8, @ptrCast(raw))[0..size]);
        const total = w.end + encoded.len;
        @memcpy(c.big[total..][0..3], "\"}\n");
        c.big_len = total + 3;
        c.big_sent = 0;
        c.replied +%= 1;
    }

    pub fn scaledNow(c: *Control, now: u64) u64 {
        return c.time.scaledNow(now);
    }

    pub fn tickPlan(c: *Control, fixed: bool, planned: u8, max: u8) u8 {
        return c.time.tickPlan(fixed, planned, max);
    }
};

// Logs

var previous_log: sdl.SDL_LogOutputFunction = null;
var previous_log_data: ?*anyopaque = null;

/// Receives every line `logFn` and the SDL capture see, with the scope's name ("" for SDL's). The dev tools set it to
/// feed their console log; it runs on the logging thread, so it must be safe from any thread. The dev tools set and clear
/// it on the host thread (attach and detach) with `setLogSink` while another thread may be logging: the pointer is read
/// and written atomically, and a logger can still call the previous sink for a moment, which is harmless because the
/// sink is a plain function that touches only static state.
pub const LogSink = *const fn (level: std.log.Level, scope: []const u8, text: []const u8) void;
var log_sink: ?LogSink = null;

pub fn setLogSink(sink: ?LogSink) void {
    @atomicStore(?LogSink, &log_sink, sink, .monotonic);
}

pub fn logSink() ?LogSink {
    return @atomicLoad(?LogSink, &log_sink, .monotonic);
}

fn captureLog(_: ?*anyopaque, category: c_int, priority: sdl.SDL_LogPriority, message: [*c]const u8) callconv(.c) void {
    if (message != null) {
        logLine(std.mem.span(message));
        if (enabled) if (logSink()) |sink| {
            const level: std.log.Level = if (priority >= sdl.SDL_LOG_PRIORITY_ERROR) .err else if (priority >= sdl.SDL_LOG_PRIORITY_WARN) .warn else .info;
            sink(level, "", std.mem.span(message));
        };
    }
    if (previous_log) |forward| forward(previous_log_data, category, priority, message);
}

/// The last log lines, for `logs`. Fed by SDL's log output while listening, by `logLine` and by `logFn`.
const ring = struct {
    const line_len = 192;
    var lock: std.atomic.Value(bool) = .init(false);
    var lines: [max_logs][line_len]u8 = undefined;
    var lens: [max_logs]u8 = @splat(0);
    var next: usize = 0;
    var count: usize = 0;

    fn push(line: []const u8) void {
        if (lock.swap(true, .acquire)) return;
        defer lock.store(false, .release);
        // A cut inside a UTF-8 sequence would make the reply invalid.
        const kept = wire.trimUtf8(line[0..@min(line.len, line_len)]);
        @memcpy(lines[next][0..kept.len], kept);
        lens[next] = @intCast(kept.len);
        next = (next + 1) % max_logs;
        count = @min(count + 1, max_logs);
    }

    fn write(r: *Control.Reply, n: usize) void {
        while (lock.swap(true, .acquire)) {}
        defer lock.store(false, .release);
        const take = @min(n, count);
        for (0..take) |i| {
            const slot = (next + max_logs - take + i) % max_logs;
            r.print("{s}{f}", .{ if (i == 0) "" else ",", Json{ .s = lines[slot][0..lens[slot]] } });
        }
    }
};

/// Adds a line to the ring `logs` reads. Safe from any thread; a line that arrives while another is being added is lost.
pub fn logLine(line: []const u8) void {
    if (enabled) ring.push(line);
}

/// The bytes a log line keeps, for the ring and the sink alike.
pub const log_line_bytes = ring.line_len;

/// `fmt` printed into `buf`; a line that does not fit ends in `...` at a character boundary, so a cut is visible.
fn fixedLine(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    const marker = "...";
    var w: Writer = .fixed(buf);
    w.print(fmt, args) catch {
        const kept = wire.trimUtf8(w.buffered()[0..@min(w.buffered().len, buf.len - marker.len)]);
        @memcpy(buf[kept.len..][0..marker.len], marker);
        return buf[0 .. kept.len + marker.len];
    };
    return w.buffered();
}

/// What `report` and `logFn` tell each other on this thread while a report is in flight (`level` is set): the severity the
/// sink should get, and whether `logFn` already fed the ring and the sink.
const ReportState = struct { level: ?std.log.Level = null, fed: bool = false };
threadlocal var report_state: ReportState = .{};

/// A `std.Options.logFn` that also keeps the line for `logs`: `pub const std_options: std.Options = .{ .logFn = host.agent.logFn };`
pub fn logFn(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    var buf: [ring.line_len]u8 = undefined;
    logLine(fixedLine(&buf, "{s}({t}): " ++ format, .{ level.asText(), scope } ++ args));
    if (enabled) if (logSink()) |sink| {
        var text: [ring.line_len]u8 = undefined;
        sink(report_state.level orelse level, @tagName(scope), fixedLine(&text, format, args));
    };
    if (report_state.level != null) report_state.fed = true;
    std.log.defaultLog(level, scope, format, args);
}

/// A line the host reports about itself: it goes to the game's `std.log` (stderr, at the game's `log_level`; `.err` is
/// logged as warn there, since an error log fails `zig test`), and always to `gk-ctl logs` and, while the dev tools
/// listen, to their console at `level`. The game's `logFn` may already feed those (`logFn`, or a wrapper that calls it);
/// then they are left alone, so there is one of each, and when the filter or a custom `logFn` drops the line they are fed
/// here. Nothing allocates.
pub fn report(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void {
    reportThrough(logStd, level, scope, fmt, args);
}

fn logStd(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void {
    const scoped = std.log.scoped(scope);
    switch (level) {
        .warn => scoped.warn(fmt, args),
        .debug => scoped.debug(fmt, args),
        else => scoped.info(fmt, args),
    }
}

/// `report` with the game's `std.log` given, so a test can stand in for the `logFn` and filter the test root lacks.
fn reportThrough(comptime emit: anytype, comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void {
    const std_level: std.log.Level = if (level == .err) .warn else level;
    const saved = report_state;
    report_state = .{ .level = level, .fed = false };
    defer report_state = saved;
    emit(std_level, scope, fmt, args);
    if (report_state.fed) return;
    var buf: [ring.line_len]u8 = undefined;
    logLine(fixedLine(&buf, "{s}({t}): " ++ fmt, .{ std_level.asText(), scope } ++ args));
    if (enabled) if (logSink()) |sink| {
        var text: [ring.line_len]u8 = undefined;
        sink(level, @tagName(scope), fixedLine(&text, fmt, args));
    };
}

// Tests

const TestUi = agent_mod.TestUi;
const Seen = struct { u32, agent_mod.Input };

pub const TestClient = struct {
    stream: std.Io.net.Stream,
    reader: std.Io.net.Stream.Reader,
    writer: std.Io.net.Stream.Writer,
    rbuf: []u8,
    wbuf: [1024]u8 = undefined,

    pub fn connect(port: u16) !*TestClient {
        const io = std.Io.Threaded.global_single_threaded.io();
        const c = try std.testing.allocator.create(TestClient);
        errdefer std.testing.allocator.destroy(c);
        c.rbuf = try std.testing.allocator.alloc(u8, 128 * 1024);
        errdefer std.testing.allocator.free(c.rbuf);
        c.stream = try (std.Io.net.IpAddress{ .ip4 = .loopback(port) }).connect(io, .{ .mode = .stream });
        c.reader = c.stream.reader(io, c.rbuf);
        c.writer = c.stream.writer(io, &c.wbuf);
        return c;
    }

    pub fn close(c: *TestClient) void {
        c.stream.close(std.Io.Threaded.global_single_threaded.io());
        std.testing.allocator.free(c.rbuf);
        std.testing.allocator.destroy(c);
    }

    fn send(c: *TestClient, bytes: []const u8) !void {
        try c.writer.interface.writeAll(bytes);
        try c.writer.interface.flush();
    }

    /// One segment, so Nagle does not hold the newline back until the peer's delayed ACK.
    pub fn sendLine(c: *TestClient, bytes: []const u8) !void {
        try c.writer.interface.writeAll(bytes);
        try c.writer.interface.writeByte('\n');
        try c.writer.interface.flush();
    }

    pub fn line(c: *TestClient) !?[]u8 {
        return c.lineWithin(20_000);
    }

    /// The next line, or `error.Timeout` when nothing arrives within `ms`, so a missing reply fails the test instead of
    /// hanging the suite. A socket receive timeout would not do: Zig's reader treats its EAGAIN as a programmer bug.
    fn lineWithin(c: *TestClient, ms: i32) !?[]u8 {
        if (@import("builtin").os.tag != .windows and c.reader.interface.bufferedLen() == 0) {
            if (!try pollIn(c.stream.socket.handle, ms)) return error.Timeout;
        }
        return c.reader.interface.takeDelimiter('\n') catch |failure| switch (failure) {
            error.ReadFailed => null,
            else => failure,
        };
    }

    /// Whether a line or the end of the stream is waiting. Without poll (Windows) it always says yes.
    fn readable(c: *TestClient) !bool {
        if (@import("builtin").os.tag == .windows or c.reader.interface.bufferedLen() != 0) return true;
        return pollIn(c.stream.socket.handle, 0);
    }
};

/// Whether `fd` has data or the peer's hang-up to read within `ms`.
fn pollIn(fd: std.posix.fd_t, ms: i32) !bool {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    return try std.posix.poll(&fds, ms) != 0;
}

const Rig = struct {
    ts: TestUi,
    counting: std.testing.FailingAllocator,
    agent: Agent,
    client: *TestClient,
    seen: std.ArrayList(Seen) = .empty,
    ticks: u32 = 0,
    marks: u32 = 0,
    answer: u32 = 42,

    const dir = "artifacts/agent-control-test";

    fn create() !*Rig {
        if (!enabled) return error.SkipZigTest;
        const r = try std.testing.allocator.create(Rig);
        errdefer std.testing.allocator.destroy(r);
        try r.ts.init(.{ 200, 400 });
        errdefer r.ts.deinit();
        r.counting = .init(std.heap.c_allocator, .{});
        r.agent = .{ .hz = 60, .gpa = r.counting.allocator(), .out_dir = dir, .frame = 1, .fixed_hz = 60 };
        r.seen = .empty;
        r.ticks = 0;
        r.marks = 0;
        r.answer = 42;
        try r.agent.addScreen(null, &r.ts.screen);
        try r.agent.register("mark", r, mark);
        try r.agent.registerQuery("answer", r, answerJson);
        try Control.start(&r.agent, 0, "Control test", false);
        errdefer r.agent.deinit();
        r.client = try TestClient.connect(r.ctl().port);
        errdefer r.client.close();
        const hello = try std.fmt.allocPrint(std.testing.allocator, "{{\"id\":1,\"token\":\"{s}\",\"cmd\":\"hello\"}}", .{r.ctl().token});
        defer std.testing.allocator.free(hello);
        try std.testing.expect(std.mem.indexOf(u8, try r.ask(hello), "\"ok\":true") != null);
        return r;
    }

    fn ctl(r: *Rig) *Control {
        if (comptime !enabled) unreachable;
        return r.agent.control.?;
    }

    fn destroy(r: *Rig) void {
        r.client.close();
        r.agent.deinit();
        r.seen.deinit(std.testing.allocator);
        r.ts.deinit();
        std.testing.allocator.destroy(r);
    }

    fn mark(userdata: ?*anyopaque, args: []const u8) anyerror!void {
        const r: *Rig = @ptrCast(@alignCast(userdata));
        if (std.mem.eql(u8, args, "boom")) return error.Boom;
        r.marks += 1;
    }

    fn answerJson(userdata: ?*anyopaque, w: *Writer) anyerror!void {
        const r: *Rig = @ptrCast(@alignCast(userdata));
        try w.print("{d}", .{r.answer});
    }

    fn actionReply(_: ?*anyopaque, args: []const u8, w: *Writer) anyerror!void {
        if (std.mem.eql(u8, args, "{\"fail\":true}")) {
            try Agent.writeFailure(w, "rejected", "cannot apply", "Choose another item");
        } else {
            try w.print("{{\"ok\":true,\"result\":{{\"args\":{s}}}}}", .{args});
        }
    }

    fn oversizedAction(_: ?*anyopaque, _: []const u8, w: *Writer) anyerror!void {
        for (0..reply_max) |_| try w.writeByte(' ');
    }

    /// What the host does each frame around the agent.
    fn frame(r: *Rig) !void {
        for (r.agent.pump()) |input| {
            try r.seen.append(std.testing.allocator, .{ r.agent.frame, input });
            // No text input is active in this rig, as in a game that never called startText.
            if (input == .text) r.agent.failInput("text input is not active", .{});
        }
        r.ticks += r.agent.tickPlan(true, 1, 5);
        r.agent.endFrame();
    }

    /// On macOS a segment sent over the loopback is not always in the peer's receive buffer by the next call, so a fixed
    /// count of frames can run before the request arrives (and the test then waits for a reply that comes later).
    fn frames(r: *Rig, n: u32) !void {
        for (0..n) |_| {
            if (@import("builtin").os.tag == .macos) sdl.SDL_Delay(2);
            try r.frame();
        }
    }

    /// Sends a request and runs frames until its reply can be read, then reads it. It waits on this client's socket,
    /// not on the server's reply count, which also counts replies to a connection that just left.
    fn ask(r: *Rig, request: []const u8) ![]u8 {
        try r.client.sendLine(request);
        return (try r.lineAfterFrames(r.client)) orelse error.ConnectionClosed;
    }

    /// Runs frames until `count` replies beyond `before` are out. A request that left in several segments waits for the
    /// peer's delayed ACK (Nagle) before the rest goes, so after a while the frames are paced in real time.
    fn waitReplies(r: *Rig, before: u32, count: u32) !void {
        const c = r.ctl();
        var n: u32 = 0;
        while (c.replied -% before < count) : (n += 1) try r.paced(n);
    }

    /// Runs frames until `done` holds. Wait on what a step needs, never on a count of frames: a segment written to the
    /// loopback reaches the server's socket only when the kernel gets to it, which under load can be many frames later.
    fn waitUntil(r: *Rig, comptime done: fn (*Rig) bool) !void {
        var n: u32 = 0;
        while (!done(r)) : (n += 1) try r.paced(n);
    }

    /// Runs frames until the running command is in `state`.
    fn waitState(r: *Rig, state: State) !void {
        var n: u32 = 0;
        while (r.ctl().state != state) : (n += 1) try r.paced(n);
    }

    /// Runs frames until `client` has a line or the end of its stream waiting, then reads it.
    fn lineAfterFrames(r: *Rig, client: *TestClient) !?[]u8 {
        var n: u32 = 0;
        while (!try client.readable()) : (n += 1) try r.paced(n);
        return client.line();
    }

    /// Wait step `n` of the helpers above: the first frames run at once, later ones are paced in real time, and the
    /// wait fails after about 5 s (longer when sleeps overrun under load).
    fn paced(r: *Rig, n: u32) !void {
        if (n > 5000) return error.NoReply;
        if (n > 20) sdl.SDL_Delay(1);
        try r.frame();
    }

    /// Closes the client and connects a new one once the server's end of the old connection has the hang-up. The old
    /// client's FIN and the new one's handshake cross the loopback separately; a connection that is accepted while the
    /// old one still looks open is refused as busy, which is right for a second client but not what a reconnect in
    /// these tests means. Linux waits for the hang-up itself; elsewhere anything readable ends the wait.
    fn reconnect(r: *Rig) !void {
        const c = r.ctl();
        const server_end = c.client;
        r.client.close();
        if (@import("builtin").os.tag != .windows and server_end != net.invalid) {
            const hang_up: i16 = if (@import("builtin").os.tag == .linux) 0x2000 else std.posix.POLL.IN; // POLLRDHUP
            var fds = [_]std.posix.pollfd{.{ .fd = @intCast(server_end), .events = hang_up, .revents = 0 }};
            if (try std.posix.poll(&fds, 5_000) == 0) return error.NoHangUp;
        }
        r.client = try TestClient.connect(c.port);
    }

    fn expectReply(r: *Rig, request: []const u8, needles: []const []const u8) !void {
        const reply = try r.ask(request);
        for (needles) |needle| {
            if (std.mem.indexOf(u8, reply, needle) == null) {
                std.debug.print("request {s}: no {s} in {s}\n", .{ request, needle, reply[0..@min(reply.len, 600)] });
                return error.UnexpectedReply;
            }
        }
    }
};

test "live control answers over a real socket, in order, with the scripted steps' results" {
    const r = try Rig.create();
    defer r.destroy();
    try r.expectReply("{\"id\":2,\"cmd\":\"hello\"}", &.{ "\"id\":2,\"ok\":true", "\"version\":1", "\"name\":\"\"", "\"fixed_hz\":60", "\"paused\":false" });
    try r.expectReply("{\"cmd\":\"query\",\"path\":\"Box\"}", &.{ "\"visible\":true", "\"rect\":{\"x\":20,\"y\":40,\"w\":60,\"h\":80}", "\"text\":null", "\"children\":0" });
    try r.expectReply("{\"cmd\":\"query\",\"path\":\"Label\"}", &.{"\"text\":\"3\""});
    try r.expectReply("{\"cmd\":\"query\",\"path\":\"Gone\"}", &.{"\"visible\":false"});
    try r.expectReply("{\"id\":3,\"cmd\":\"query\",\"path\":\"Nope\"}", &.{ "\"id\":3,\"ok\":false", "node \\\"Nope\\\" does not exist", "\"code\":\"not_found\"", "\"hint\":\"" });
    try r.expectReply("{\"cmd\":\"tree\",\"depth\":1}", &.{ "\"path\":\"\"", "\"path\":\"Box\"", "\"path\":\"Label\"", "\"path\":\"Gone\"", "\"truncated\":false" });
    try r.expectReply("{\"cmd\":\"tree\",\"path\":\"Label\"}", &.{ "\"path\":\"Label\"", "\"depth\":0" });
    try r.expectReply("{\"cmd\":\"get\",\"name\":\"answer\"}", &.{"\"value\":42"});
    try r.expectReply("{\"cmd\":\"get\",\"name\":\"nope\"}", &.{"no query \\\"nope\\\""});
    try r.expectReply("{\"cmd\":\"commands\"}", &.{ "\"commands\":[\"mark\"]", "\"queries\":[\"answer\"]" });
    if (profiler.enabled) {
        const p = &profiler.global;
        const old_sync = p.gpu_sync;
        const old_split = p.gpu_split;
        defer {
            p.gpu_sync = old_sync;
            p.gpu_split = old_split;
        }
        try r.expectReply("{\"cmd\":\"profile\"}", &.{ "\"live_bytes\":{", "\"gpu_split\":" });
        try r.expectReply("{\"cmd\":\"profile\",\"action\":\"gpu_split_on\"}", &.{ "\"gpu_sync\":true", "\"gpu_split\":true" });
        try std.testing.expect(p.gpu_sync and p.gpu_split);
        try r.expectReply("{\"cmd\":\"profile\",\"action\":\"gpu_split_off\"}", &.{ "\"gpu_sync\":true", "\"gpu_split\":false" });
        const old_passes = gpu_timing.enabled;
        const old_passes_split = gpu_timing.scene_split;
        defer {
            gpu_timing.enabled = old_passes;
            gpu_timing.scene_split = old_passes_split;
        }
        const old_uncap = p.uncap;
        defer p.uncap = old_uncap;
        try r.expectReply("{\"cmd\":\"profile\",\"action\":\"uncap_on\"}", &.{ "\"uncap\":true", "\"present_mode\":\"vsync\"" });
        try std.testing.expect(p.uncap and p.measuring());
        try r.expectReply("{\"cmd\":\"profile\",\"action\":\"uncap_off\"}", &.{ "\"uncap\":false" });
        try r.expectReply("{\"cmd\":\"profile\",\"action\":\"gpu_passes_off\"}", &.{ "\"gpu_passes\":false" });
        try std.testing.expect(!gpu_timing.enabled);
        try r.expectReply("{\"cmd\":\"profile\",\"action\":\"gpu_passes_on\"}", &.{ "\"gpu_passes\":true" });
        try std.testing.expect(gpu_timing.enabled);
        try r.expectReply("{\"cmd\":\"profile\",\"action\":\"gpu_passes_split_on\"}", &.{ "\"gpu_passes_split\":true" });
        try std.testing.expect(gpu_timing.scene_split);
        try r.expectReply("{\"cmd\":\"profile\",\"action\":\"gpu_passes_split_off\"}", &.{ "\"gpu_passes_split\":false" });
        try std.testing.expect(!gpu_timing.scene_split);
        try r.expectReply(
            "{\"cmd\":\"expect\",\"budget\":{\"metric\":\"draws\",\"op\":\"lt\",\"value\":-1}}",
            &.{ "\"ok\":false", "\"error\":", "\"code\":\"expect_failed\"", "\"hint\":" },
        );
    }
    try r.expectReply(
        "{\"cmd\":\"expect\",\"budget\":{\"metric\":\"draws\",\"op\":\"lt\",\"value\":1,\"frames\":0}}",
        &.{ "\"ok\":false", "\"error\":", "\"code\":\"invalid_arg\"", "\"hint\":" },
    );

    // A tap is the scripted tap: down now, up on the next frame, the reply once both were produced.
    r.seen.clearRetainingCapacity();
    try r.expectReply("{\"cmd\":\"tap\",\"target\":{\"path\":\"Box\"}}", &.{"\"ok\":true"});
    try std.testing.expectEqual(@as(usize, 2), r.seen.items.len);
    try std.testing.expectEqualDeep(agent_mod.Input{ .pointer_down = .{ .x = 50, .y = 80 } }, r.seen.items[0][1]);
    try std.testing.expectEqualDeep(agent_mod.Input{ .pointer_up = .{ .x = 50, .y = 80 } }, r.seen.items[1][1]);
    try std.testing.expectEqual(r.seen.items[0][0] + 1, r.seen.items[1][0]);
    // Hover and wheel are one input each, at the node's centre.
    r.seen.clearRetainingCapacity();
    try r.expectReply("{\"cmd\":\"hover\",\"target\":{\"path\":\"Box\"}}", &.{"\"ok\":true"});
    try r.expectReply("{\"cmd\":\"wheel\",\"target\":{\"path\":\"Box\"},\"dy\":-2}", &.{"\"ok\":true"});
    try std.testing.expectEqual(@as(usize, 2), r.seen.items.len);
    try std.testing.expectEqualDeep(agent_mod.Input{ .hover = .{ .x = 50, .y = 80 } }, r.seen.items[0][1]);
    try std.testing.expectEqualDeep(agent_mod.Input{ .wheel = .{ .position = .{ .x = 50, .y = 80 }, .dx = 0, .dy = -2 } }, r.seen.items[1][1]);
    try r.expectReply("{\"cmd\":\"wheel\",\"target\":{\"path\":\"Box\"}}", &.{"dx or dy must be non-zero"});
    try r.expectReply("{\"cmd\":\"hover\"}", &.{"hover needs a target"});
    // The covered, hidden and missing cases fail with the part 1 messages.
    try r.expectReply("{\"cmd\":\"tap\",\"target\":{\"path\":\"Under\"}}", &.{"\\\"Under\\\" is covered at its centre by \\\"Over\\\""});
    try r.expectReply("{\"cmd\":\"tap\",\"target\":{\"path\":\"Gone\"}}", &.{"node \\\"Gone\\\" is not visible"});
    try std.testing.expect(!r.agent.exit_failed);
    try std.testing.expect(r.agent.status == .running);
    try r.expectReply("{\"cmd\":\"tap\",\"target\":{\"x\":1}}", &.{"a target needs a path, or both x and y"});

    try r.expectReply("{\"cmd\":\"expect\",\"text_equals\":{\"path\":\"Label\",\"equals\":\"3\"}}", &.{"\"ok\":true"});
    try r.expectReply("{\"cmd\":\"expect\",\"text_equals\":{\"path\":\"Label\",\"equals\":\"4\"}}", &.{ "text of \\\"Label\\\" is \\\"3\\\", expected \\\"4\\\"", "\"code\":\"expect_failed\"", "\"hint\":\"Query" });
    try r.expectReply("{\"cmd\":\"wait_until\",\"hidden\":\"Gone\"}", &.{"\"ok\":true"});
    try r.expectReply("{\"cmd\":\"wait_until\",\"visible\":\"Gone\",\"timeout_frames\":2}", &.{"timed out after 2 frames"});
    const start = r.agent.frame;
    try r.expectReply("{\"cmd\":\"wait_frames\",\"frames\":5}", &.{"\"ok\":true"});
    try std.testing.expect(r.agent.frame - start >= 5);
    try r.expectReply("{\"cmd\":\"call\",\"name\":\"mark\",\"args\":\"x\"}", &.{"\"ok\":true"});
    try std.testing.expectEqual(@as(u32, 1), r.marks);
    try r.expectReply("{\"cmd\":\"call\",\"name\":\"mark\",\"args\":\"boom\"}", &.{"command \\\"mark\\\" failed: Boom"});
    try r.expectReply("{\"cmd\":\"call\",\"name\":\"zzz\"}", &.{ "no action \\\"zzz\\\" is registered", "\"code\":\"not_found\"" });
    try r.expectReply("{\"cmd\":\"text\",\"text\":\"hi\"}", &.{"text input is not active"});
    try r.expectReply("{\"cmd\":\"key\",\"key\":\"backspace\",\"shift\":true}", &.{"\"ok\":true"});
    try r.expectReply("{\"cmd\":\"log\",\"text\":\"from a client\"}", &.{"\"ok\":true"});
    try r.expectReply("{\"cmd\":\"logs\",\"n\":3}", &.{"from a client"});
    logFn(.info, .default, "from std.log {d}", .{7});
    try r.expectReply("{\"cmd\":\"logs\",\"n\":1}", &.{"info(default): from std.log 7"});
}

const ReportTest = struct {
    var level: [8]std.log.Level = undefined;
    var text: [8][log_line_bytes]u8 = undefined;
    var len: [8]usize = undefined;
    var count: usize = 0;

    fn sink(l: std.log.Level, _: []const u8, line: []const u8) void {
        if (count == level.len) return;
        level[count] = l;
        @memcpy(text[count][0..line.len], line);
        len[count] = line.len;
        count += 1;
    }

    fn entry(i: usize) []const u8 {
        return text[i][0..len[i]];
    }

    fn lastLog() []const u8 {
        const slot = (ring.next + max_logs - 1) % max_logs;
        return ring.lines[slot][0..ring.lens[slot]];
    }

    /// A game whose `logFn` is `host.agent.logFn` and whose `log_level` lets the line through.
    fn agentLogFn(comptime l: std.log.Level, comptime scope: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void {
        logFn(l, scope, fmt, args);
    }

    /// A `logFn` that wraps the agent's and does its own logging too.
    fn wrapped(comptime l: std.log.Level, comptime scope: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void {
        logFn(l, scope, fmt, args);
        std.log.defaultLog(l, scope, "wrapper: " ++ fmt, args);
    }

    /// A `log_level` that drops the line before any `logFn` runs.
    fn filtered(comptime _: std.log.Level, comptime _: @EnumLiteral(), comptime _: []const u8, _: anytype) void {}

    fn begin() ?LogSink {
        const previous = logSink();
        setLogSink(sink);
        count = 0;
        return previous;
    }
};

test "a long log line ends in a marker at a character boundary in the ring and the sink" {
    if (!enabled) return error.SkipZigTest;
    const previous = ReportTest.begin();
    defer setLogSink(previous);
    var long: [400]u8 = undefined;
    for (0..200) |i| @memcpy(long[i * 2 ..][0..2], "\xc3\xa9");
    logFn(.warn, .shader_reload, "x: {s}", .{@as([]const u8, &long)});
    try std.testing.expectEqual(@as(usize, 1), ReportTest.count);
    for ([_][]const u8{ ReportTest.entry(0), ReportTest.lastLog() }) |line| {
        try std.testing.expect(std.mem.endsWith(u8, line, "..."));
        try std.testing.expect(std.unicode.utf8ValidateSlice(line));
        try std.testing.expect(line.len <= log_line_bytes and line.len >= log_line_bytes - 3 - 1);
    }
    // A line that fits is untouched.
    logFn(.info, .default, "short {d}", .{3});
    try std.testing.expectEqualStrings("info(default): short 3", ReportTest.lastLog());
    try std.testing.expectEqualStrings("short 3", ReportTest.entry(1));
}

test "a host report reaches the console and the logs once, whatever the game's logFn and log level" {
    if (!enabled) return error.SkipZigTest;
    const previous = ReportTest.begin();
    defer setLogSink(previous);
    // The test root logs through `defaultLog`, so nothing feeds the sink but `report`.
    report(.err, .shader_reload, "{s}: failed", .{"a"});
    try std.testing.expectEqual(@as(usize, 1), ReportTest.count);
    try std.testing.expectEqual(std.log.Level.err, ReportTest.level[0]);
    try std.testing.expectEqualStrings("a: failed", ReportTest.entry(0));
    try std.testing.expectEqualStrings("warning(shader_reload): a: failed", ReportTest.lastLog());
    try std.testing.expectEqual(ReportState{}, report_state);
    // The agent's `logFn`, and one that wraps it, feed both themselves: still one of each, at the reported severity.
    for ([_]std.log.Level{ .info, .err }) |l| {
        inline for (.{ ReportTest.agentLogFn, ReportTest.wrapped }) |emit| {
            ReportTest.count = 0;
            const logs_before = ring.count;
            const next_before = ring.next;
            switch (l) {
                .err => reportThrough(emit, .err, .shader_reload, "{s}: failed", .{"a"}),
                else => reportThrough(emit, .info, .shader_reload, "{s}: failed", .{"a"}),
            }
            try std.testing.expectEqual(@as(usize, 1), ReportTest.count);
            try std.testing.expectEqual(l, ReportTest.level[0]);
            try std.testing.expectEqual((next_before + 1) % max_logs, ring.next);
            try std.testing.expect(ring.count == @min(logs_before + 1, max_logs));
            try std.testing.expectEqual(ReportState{}, report_state);
        }
    }
    // A `log_level` that drops the line before `logFn` still leaves the console and the logs their entry.
    ReportTest.count = 0;
    reportThrough(ReportTest.filtered, .err, .shader_reload, "{s}: failed", .{"a"});
    try std.testing.expectEqual(@as(usize, 1), ReportTest.count);
    try std.testing.expectEqual(std.log.Level.err, ReportTest.level[0]);
    try std.testing.expectEqualStrings("warning(shader_reload): a: failed", ReportTest.lastLog());
    // With no sink (agent control without the dev tools) the logs line is still written.
    setLogSink(null);
    ReportTest.count = 0;
    reportThrough(ReportTest.filtered, .info, .shader_reload, "{s}: reloaded", .{"b"});
    try std.testing.expectEqual(@as(usize, 0), ReportTest.count);
    try std.testing.expectEqualStrings("info(shader_reload): b: reloaded", ReportTest.lastLog());
}

test "devtools registers a clear live error for oversized query replies" {
    if (!host.devtools.enabled) return error.SkipZigTest;
    @setEvalBranchQuota(100_000);
    var dev: host.devtools.Dev = .{};
    try dev.init(std.testing.allocator, .{});
    defer dev.deinit();
    var settings: struct { value: u32 = 0 } = .{};
    const long_prefix: [1024]u8 = @splat('x');
    inline for (0..64) |i| {
        try dev.addTunables("long_group_" ++ long_prefix ++ std.fmt.comptimePrint("{d}", .{i}), &settings);
    }
    var a: Agent = .{ .gpa = std.testing.allocator };
    defer a.deinit();
    try @import("../devtools/agent_bridge.zig").attach(&dev, &a);
    var out: [out_cap]u8 = undefined;
    var c: Control = .{
        .gpa = std.testing.allocator,
        .listener = net.invalid,
        .client = 0,
        .port = 0,
        .token = undefined,
        .block = &.{},
        .in = &.{},
        .cmd = &.{},
        .scratch = &.{},
        .out = &out,
        .id = 12,
    };
    c.get(&a, &.{ .name = "tune" });
    const reply = c.out[0..c.out_len];
    try std.testing.expect(reply.len < 512);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, reply, .{});
    defer parsed.deinit();
    const fields = parsed.value.object;
    try std.testing.expectEqual(12, fields.get("id").?.integer);
    try std.testing.expect(!fields.get("ok").?.bool);
    try std.testing.expectEqualStrings("reply_too_large", fields.get("code").?.string);
    try std.testing.expect(fields.get("value") == null);
}

test "get caps every query at the reply limit with a structured error" {
    const Big = struct {
        fn run(_: ?*anyopaque, w: *Writer) anyerror!void {
            for (0..8 * 1024) |_| try w.writeAll("\"0123456789\",");
        }
        fn small(_: ?*anyopaque, w: *Writer) anyerror!void {
            try w.writeAll("[1]");
        }
    };
    var a: Agent = .{ .gpa = std.testing.allocator };
    defer a.deinit();
    try a.registerQuery("big", null, Big.run);
    try a.registerQuery("small", null, Big.small);
    var out: [out_cap]u8 = undefined;
    var c: Control = .{
        .gpa = std.testing.allocator,
        .listener = net.invalid,
        .client = 0,
        .port = 0,
        .token = undefined,
        .block = &.{},
        .in = &.{},
        .cmd = &.{},
        .scratch = &.{},
        .out = &out,
        .id = 3,
    };
    c.get(&a, &.{ .name = "big" });
    var reply = c.out[0..c.out_len];
    try std.testing.expect(reply.len < 512);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, reply, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("reply_too_large", parsed.value.object.get("code").?.string);
    c.out_len = 0;
    c.get(&a, &.{ .name = "small" });
    reply = c.out[0..c.out_len];
    try std.testing.expect(std.mem.indexOf(u8, reply, "\"value\":[1]}") != null);
}

test "commands with a full registry of specs always fits the reply and leaves later specs for help NAME" {
    var a: Agent = .{ .gpa = std.testing.allocator };
    defer a.deinit();
    const names = comptime blk: {
        @setEvalBranchQuota(100_000);
        var list: [Agent.max_commands][]const u8 = undefined;
        for (&list, 0..) |*n, i| n.* = std.fmt.comptimePrint("cmd_{d}", .{i});
        break :blk list;
    };
    const args = [_]Agent.Arg{.{ .name = "force", .type = "bool", .required = false, .default = "false", .doc = "Overwrite existing data, and say so at some length to make the spec a realistic size for a game's command." }};
    const spec: Agent.Spec = .{
        .description = "A command with a long description. " ++ "Words fill the space a game gives its commands. " ++ "Words fill the space a game gives its commands. " ++ "Words fill the space a game gives its commands. " ++ "Words fill the space a game gives its commands. " ++ "Words fill the space a game gives its commands. " ++ "Words fill the space a game gives its commands. " ++ "Words fill the space a game gives its commands. " ++ "Words fill the space a game gives its commands. ",
        .args = &args,
        .example = "gk-ctl call cmd --json '{\"force\":true}'",
    };
    for (names) |name| try a.registerWithSpec(name, null, Rig.mark, spec);
    try std.testing.expectError(error.TooManyCommands, a.registerWithSpec("one_more", null, Rig.mark, spec));
    var scratch: [scratch_cap]u8 = undefined;
    var out: [reply_max]u8 = undefined;
    var c: Control = .{
        .gpa = std.testing.allocator,
        .listener = net.invalid,
        .client = 0,
        .port = 0,
        .token = undefined,
        .block = &.{},
        .in = &.{},
        .cmd = &.{},
        .scratch = &scratch,
        .out = &out,
        .authed = true,
    };
    var req: protocol.Request = .{};
    c.commands(&a, &req);
    const all = c.out[0..c.out_len];
    try std.testing.expect(c.out_len <= reply_max);
    try std.testing.expect(std.mem.startsWith(u8, all, "{\"ok\":true"));
    try std.testing.expect(std.mem.indexOf(u8, all, "\"cmd_255\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "\"specs_omitted\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "gk-ctl help NAME") != null);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, all, .{});
    defer parsed.deinit();
    const specs = parsed.value.object.get("specs").?.object;
    try std.testing.expect(specs.count() > 0 and specs.count() < Agent.max_commands);
    try std.testing.expect(specs.get("cmd_0") != null);
    // One name always has its spec.
    c.out_len = 0;
    req.name = "cmd_255";
    c.commands(&a, &req);
    try std.testing.expect(std.mem.indexOf(u8, c.out[0..c.out_len], "\"specs\":{\"cmd_255\":{\"description\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, c.out[0..c.out_len], "specs_omitted") == null);
}

test "a returned shot grows the reply buffer to fit and is refused past the ceiling" {
    var a: Agent = .{ .gpa = std.testing.allocator };
    defer a.deinit();
    var out: [out_cap]u8 = undefined;
    var c: Control = .{
        .gpa = std.testing.allocator,
        .listener = net.invalid,
        .client = 0,
        .port = 0,
        .token = undefined,
        .block = &.{},
        .in = &.{},
        .cmd = &.{},
        .scratch = &.{},
        .out = &out,
        .id = 4,
        .shot_png = true,
    };
    defer if (c.big.len != 0) std.testing.allocator.free(c.big);
    const path = try std.fmt.bufPrintSentinel(&a.shot_buf, "gk-shot-test-{d}.png", .{net.pid()}, 0);
    a.shot_len = path.len;

    // The 2 MiB-class shot of the report: noise a PNG encoder would not shrink.
    const png = try std.testing.allocator.alloc(u8, 3 * 1024 * 1024 + 123);
    defer std.testing.allocator.free(png);
    var prng: std.Random.DefaultPrng = .init(7);
    prng.random().bytes(png);
    try std.testing.expect(sdl.SDL_SaveFile(path.ptr, png.ptr, png.len));
    c.finishShot(&a);
    try std.testing.expect(c.out_len == 0);
    const first = c.big[0..c.big_len];
    try std.testing.expect(c.big.len > 1024 * 1024);
    try std.testing.expect(std.mem.startsWith(u8, first, "{\"id\":4,\"ok\":true,\"frame\":0,\"format\":\"png\",\"bytes\":3145851,\"png_base64\":\""));
    try std.testing.expect(std.mem.endsWith(u8, first, "\"}\n"));
    const head = std.mem.indexOf(u8, first, "\"png_base64\":\"").? + "\"png_base64\":\"".len;
    const decoded = try std.testing.allocator.alloc(u8, png.len);
    defer std.testing.allocator.free(decoded);
    try std.base64.standard.Decoder.decode(decoded, first[head .. first.len - 3]);
    try std.testing.expectEqualSlices(u8, png, decoded);
    try std.testing.expect(sdl.SDL_GetPathInfo(path.ptr, null) == false); // removed after the read

    // A smaller shot reuses the buffer; a larger one regrows it.
    const kept = c.big.ptr;
    try std.testing.expect(sdl.SDL_SaveFile(path.ptr, png.ptr, 1000));
    c.finishShot(&a);
    try std.testing.expect(c.big.ptr == kept and std.mem.indexOf(u8, c.big[0..c.big_len], "\"bytes\":1000,") != null);
    const before = c.big.len;
    const larger = try std.testing.allocator.alloc(u8, 5 * 1024 * 1024);
    defer std.testing.allocator.free(larger);
    @memset(larger, 0xAB);
    try std.testing.expect(sdl.SDL_SaveFile(path.ptr, larger.ptr, larger.len));
    c.finishShot(&a);
    try std.testing.expect(c.big.len > before and c.big.len >= std.base64.standard.Encoder.calcSize(larger.len));

    // Past the ceiling: reply_too_large with the path hint.
    const huge = try std.testing.allocator.alloc(u8, max_shot_png + 1);
    defer std.testing.allocator.free(huge);
    @memset(huge, 0);
    try std.testing.expect(sdl.SDL_SaveFile(path.ptr, huge.ptr, huge.len));
    c.big_len = 0;
    c.finishShot(&a);
    const refusal = c.out[0..c.out_len];
    try std.testing.expect(std.mem.indexOf(u8, refusal, "\"code\":\"reply_too_large\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, refusal, "Give a path.") != null);
    try std.testing.expect(c.big_len == 0);
}

test "commands serializes specs and live call merges action envelopes" {
    var a: Agent = .{ .gpa = std.testing.allocator };
    defer a.deinit();
    const args = [_]Agent.Arg{.{ .name = "force", .type = "bool", .required = false, .default = "false", .doc = "Overwrite existing data." }};
    const spec: Agent.Spec = .{
        .description = "Save the document.",
        .args = &args,
        .example = "gk-ctl call apply --json '{\"force\":true}'",
    };
    try a.register("mark", null, Rig.mark);
    try a.registerWithSpec("reset", null, Rig.mark, spec);
    try a.registerQuery("answer", null, Rig.answerJson);
    try a.registerAction("apply", null, spec, Rig.actionReply);
    var scratch: [scratch_cap]u8 = undefined;
    var out: [reply_max]u8 = undefined;
    var c: Control = .{
        .gpa = std.testing.allocator,
        .listener = net.invalid,
        .client = 0,
        .port = 0,
        .token = undefined,
        .block = &.{},
        .in = &.{},
        .cmd = &.{},
        .scratch = &scratch,
        .out = &out,
        .authed = true,
    };
    var req: protocol.Request = .{};
    c.commands(&a, &req);
    const all = c.out[0..c.out_len];
    try std.testing.expect(std.mem.indexOf(u8, all, "\"commands\":[\"mark\",\"reset\",\"apply\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "\"queries\":[\"answer\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "\"specs\":{\"reset\":{\"description\":\"Save the document.\",\"args\":[{\"name\":\"force\",\"type\":\"bool\",\"required\":false,\"default\":\"false\",\"doc\":\"Overwrite existing data.\"}],\"example\":\"gk-ctl call apply --json '{\\\"force\\\":true}'\"}") != null);

    c.out_len = 0;
    req.name = "apply";
    c.commands(&a, &req);
    const help = c.out[0..c.out_len];
    try std.testing.expect(std.mem.indexOf(u8, help, "\"commands\":[\"apply\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, help, "\"queries\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, help, "\"specs\":{\"apply\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, help, "reset") == null);

    c.out_len = 0;
    c.frame = 12;
    c.begin(&a, "{\"id\":7,\"cmd\":\"call\",\"name\":\"apply\",\"args\":\"{\\\"value\\\":7}\"}");
    const success = c.out[0..c.out_len];
    try std.testing.expect(std.mem.indexOf(u8, success, "\"id\":7") != null);
    try std.testing.expect(std.mem.indexOf(u8, success, "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, success, "\"result\":{\"args\":{\"value\":7}}") != null);
    try std.testing.expect(std.mem.indexOf(u8, success, "\"frame\":12") != null);

    c.out_len = 0;
    c.begin(&a, "{\"id\":8,\"cmd\":\"call\",\"name\":\"apply\",\"args\":\"{\\\"fail\\\":true}\"}");
    const failure = c.out[0..c.out_len];
    try std.testing.expect(std.mem.indexOf(u8, failure, "\"id\":8") != null);
    try std.testing.expect(std.mem.indexOf(u8, failure, "\"ok\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, failure, "\"error\":\"cannot apply\",\"code\":\"rejected\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, failure, "\"frame\":12") != null);

    try a.registerAction("too_big", null, spec, Rig.oversizedAction);
    c.out_len = 0;
    c.begin(&a, "{\"id\":9,\"cmd\":\"call\",\"name\":\"too_big\",\"args\":\"{}\"}");
    const large = c.out[0..c.out_len];
    try std.testing.expect(std.mem.indexOf(u8, large, "\"code\":\"reply_too_large\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, large, "limit/offset") != null);
    try std.testing.expect(std.mem.indexOf(u8, large, "gk-scene") != null);

    c.out_len = 0;
    c.begin(&a, "{\"id\":10,\"cmd\":\"call\",\"name\":\"missing\"}");
    const missing = c.out[0..c.out_len];
    try std.testing.expect(std.mem.indexOf(u8, missing, "\"id\":10") != null);
    try std.testing.expect(std.mem.indexOf(u8, missing, "\"code\":\"not_found\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, missing, "gk-ctl help") != null);

    const OldReply = struct { ok: bool, @"error": ?[]const u8 = null };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const legacy = try std.json.parseFromSliceLeaky(OldReply, arena.allocator(), missing, .{ .ignore_unknown_fields = true });
    try std.testing.expect(!legacy.ok);
    try std.testing.expect(std.mem.indexOf(u8, legacy.@"error".?, "missing") != null);

    c.out_len = 0;
    req.name = "TYPO";
    c.commands(&a, &req);
    const unknown = try std.json.parseFromSliceLeaky(struct { ok: bool, code: []const u8 }, arena.allocator(), c.out[0..c.out_len], .{ .ignore_unknown_fields = true });
    try std.testing.expect(!unknown.ok);
    try std.testing.expectEqualStrings("not_found", unknown.code);
}

test "pause, step and speed decide how many ticks run" {
    const r = try Rig.create();
    defer r.destroy();
    r.ticks = 0;
    try r.frames(10);
    try std.testing.expectEqual(@as(u32, 10), r.ticks);
    try r.expectReply("{\"cmd\":\"step\",\"n\":3}", &.{"needs the game paused"});
    try r.expectReply("{\"cmd\":\"pause\"}", &.{"\"paused\":true"});
    r.ticks = 0;
    try r.frames(20);
    try std.testing.expectEqual(@as(u32, 0), r.ticks);
    try r.expectReply("{\"cmd\":\"step\",\"n\":10}", &.{ "\"ok\":true", "\"ticks\":10" });
    try std.testing.expectEqual(@as(u32, 10), r.ticks);
    try r.frames(10);
    try std.testing.expectEqual(@as(u32, 10), r.ticks);
    try r.expectReply("{\"cmd\":\"step\",\"n\":0}", &.{"n must be between"});
    // Commands run while paused: the game just does not tick.
    try r.expectReply("{\"cmd\":\"tap\",\"target\":{\"path\":\"Box\"}}", &.{"\"ok\":true"});
    try r.expectReply("{\"cmd\":\"resume\"}", &.{"\"paused\":false"});
    r.ticks = 0;
    try r.frames(10);
    try std.testing.expectEqual(@as(u32, 10), r.ticks);
    // Under a fixed step the speed is ticks per frame, with the fraction carried.
    try r.expectReply("{\"cmd\":\"speed\",\"speed\":2}", &.{"\"speed\":2"});
    r.ticks = 0;
    try r.frames(10);
    try std.testing.expectEqual(@as(u32, 20), r.ticks);
    try r.expectReply("{\"cmd\":\"speed\",\"speed\":0.5}", &.{"\"speed\":0.5"});
    r.ticks = 0;
    try r.frames(10);
    try std.testing.expectEqual(@as(u32, 5), r.ticks);
    for ([_][]const u8{ "{\"cmd\":\"speed\",\"speed\":0}", "{\"cmd\":\"speed\",\"speed\":9}", "{\"cmd\":\"speed\"}" }) |request|
        try r.expectReply(request, &.{"\"ok\":false"});
    // Without a fixed step the clock is scaled instead.
    const c = r.ctl();
    c.time.speed = 1;
    const t0 = c.scaledNow(1_000_000);
    try std.testing.expectEqual(t0 + 1_000_000, c.scaledNow(2_000_000));
    c.time.speed = 2;
    try std.testing.expectEqual(t0 + 1_000_000 + 2_000_000, c.scaledNow(3_000_000));
}

test "one client at a time, a token on the first message, and bad input is an error reply" {
    const r = try Rig.create();
    defer r.destroy();
    const c = r.ctl();
    {
        // A second connection is told so and closed, whatever the first is doing.
        const second = try TestClient.connect(c.port);
        defer second.close();
        const reply = (try r.lineAfterFrames(second)).?;
        try std.testing.expect(std.mem.indexOf(u8, reply, "busy: another client is connected") != null);
        try std.testing.expect(try second.line() == null);
    }
    try r.expectReply("{\"cmd\":\"hello\"}", &.{"\"ok\":true"});

    // Garbage, an unknown command, wrong types, CRLF and blank lines: error replies in order; the connection lives.
    try r.expectReply("this is not json", &.{ "\"ok\":false", "invalid request" });
    try r.expectReply("{\"id\":4,\"cmd\":\"warp\"}", &.{ "\"id\":4,\"ok\":false", "unknown command \\\"warp\\\"", "\"code\":\"unknown_command\"", "\"hint\":\"" });
    try r.expectReply("{\"id\":5,\"cmd\":\"tap\",\"target\":7}", &.{ "\"id\":5,\"ok\":false", "\"code\":\"invalid_arg\"", "\"hint\":\"" });
    try r.expectReply("{\"id\":6,\"cmd\":\"key\",\"key\":\"nope\"}", &.{"\"id\":6,\"ok\":false"});
    try r.expectReply("{\"id\":7,\"cmd\":\"hello\"}\r", &.{"\"id\":7,\"ok\":true"});
    try r.client.send("\n\n");
    // A line split over two writes and frames, and two lines in one write.
    try r.client.send("{\"id\":8,\"cmd\":\"hel");
    try r.frames(3);
    try r.expectReply("lo\"}", &.{"\"id\":8,\"ok\":true"});
    const before = c.replied;
    try r.client.send("{\"id\":9,\"cmd\":\"pause\"}\n{\"id\":10,\"cmd\":\"resume\"}\n");
    try r.waitReplies(before, 2);
    try std.testing.expect(std.mem.indexOf(u8, (try r.client.line()).?, "\"id\":9,\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, (try r.client.line()).?, "\"id\":10,\"ok\":true") != null);

    // An oversized line, written in pieces, is refused once and the rest of it is dropped.
    const big = try std.testing.allocator.alloc(u8, wire.max_line + 5000);
    defer std.testing.allocator.free(big);
    @memset(big, 'x');
    big[0] = '{';
    big[big.len - 1] = '\n';
    const cut = wire.max_line + 2000;
    try r.client.send(big[0..cut]);
    try r.waitReplies(c.replied, 1);
    try std.testing.expect(std.mem.indexOf(u8, (try r.client.line()).?, "line too long") != null);
    try r.client.send(big[cut..]);
    try r.frames(5);
    try r.expectReply("{\"id\":11,\"cmd\":\"hello\"}", &.{"\"id\":11,\"ok\":true"});
    try std.testing.expectEqual(@as(usize, 0), c.in_len);

    // A wrong token closes the connection; so does a missing one on a fresh connection.
    try r.reconnect();
    try r.client.send("{\"id\":12,\"token\":\"00000000000000000000000000000000\",\"cmd\":\"hello\"}\n");
    try std.testing.expect(std.mem.indexOf(u8, (try r.lineAfterFrames(r.client)).?, "bad token") != null);
    try std.testing.expect(try r.client.line() == null);
    try r.reconnect();
    try r.client.send("{\"id\":13,\"cmd\":\"hello\"}\n");
    try std.testing.expect(std.mem.indexOf(u8, (try r.lineAfterFrames(r.client)).?, "token required") != null);
    try std.testing.expect(try r.client.line() == null);

    // The token may be repeated on later messages, and a wrong one then still closes.
    try r.reconnect();
    const good = try std.fmt.allocPrint(std.testing.allocator, "{{\"token\":\"{s}\",\"cmd\":\"hello\"}}", .{c.token});
    defer std.testing.allocator.free(good);
    try r.expectReply(good, &.{"\"ok\":true"});
    try r.expectReply(good, &.{"\"ok\":true"});
    try r.client.send("{\"token\":\"nope\",\"cmd\":\"hello\"}\n");
    try std.testing.expect(std.mem.indexOf(u8, (try r.lineAfterFrames(r.client)).?, "bad token") != null);
}

test "a client that leaves mid-command gets no stale reply for the next one" {
    const r = try Rig.create();
    defer r.destroy();
    const c = r.ctl();
    try r.client.send("{\"id\":1,\"cmd\":\"wait_frames\",\"frames\":30}\n");
    try r.waitState(.step);
    try r.reconnect();
    const hello = try std.fmt.allocPrint(std.testing.allocator, "{{\"id\":2,\"token\":\"{s}\",\"cmd\":\"hello\"}}\n", .{c.token});
    defer std.testing.allocator.free(hello);
    try r.client.send(hello);
    const reply = (try r.lineAfterFrames(r.client)).?;
    try std.testing.expect(std.mem.indexOf(u8, reply, "\"id\":2,\"ok\":true") != null);
    // Long past the 30 frames the first client asked for: nothing more comes.
    try r.frames(60);
    try std.testing.expect(!try r.client.readable());
    try std.testing.expect(c.state == .idle);
}

test "live capture completion replies with its output path" {
    if (!profiler.enabled) return error.SkipZigTest;
    const r = try Rig.create();
    defer r.destroy();
    const c = r.ctl();
    profiler.cancelCapture();
    r.agent.out_dir = "artifacts/dtp";
    const path = try std.testing.allocator.dupeSentinel(u8, "artifacts/dtp/control-test.gkprof", 0);
    defer std.testing.allocator.free(path);
    defer _ = sdl.SDL_RemovePath(path.ptr);

    try r.expectReply(
        "{\"id\":19,\"cmd\":\"profile\",\"action\":\"capture\",\"frames\":1,\"out\":\"dir/bad.gkprof\"}",
        &.{ "\"id\":19", "\"ok\":false", "\"error\":\"profiler capture failed: InvalidCaptureName\"", "\"code\":\"invalid_arg\"", "\"hint\":" },
    );

    const before = c.replied;
    try r.client.sendLine("{\"id\":20,\"cmd\":\"profile\",\"action\":\"capture\",\"frames\":1,\"out\":\"control-test.gkprof\"}");
    try r.waitState(.capture);
    try std.testing.expect(profiler.captureStatus() == .pending);
    profiler.global.beginFrame();
    profiler.global.endFrame();
    try r.waitReplies(before, 1);
    const reply = (try r.client.line()).?;
    try std.testing.expect(std.mem.indexOf(u8, reply, "\"path\":\"artifacts/dtp/control-test.gkprof\"") != null);
    try std.testing.expect(sdl.SDL_GetPathInfo(path.ptr, null));
}

test "canceling live and scripted captures releases the profiler" {
    if (!profiler.enabled) return error.SkipZigTest;
    const r = try Rig.create();
    defer r.destroy();
    const c = r.ctl();
    profiler.cancelCapture();

    try r.client.sendLine("{\"id\":21,\"cmd\":\"profile\",\"action\":\"capture\",\"frames\":100}");
    try r.waitState(.capture);
    try std.testing.expect(profiler.captureStatus() == .pending);
    try r.reconnect();
    try r.waitState(.idle);
    try std.testing.expect(profiler.captureStatus() == .idle);

    const hello = try std.fmt.allocPrint(std.testing.allocator, "{{\"id\":22,\"token\":\"{s}\",\"cmd\":\"hello\"}}", .{c.token});
    defer std.testing.allocator.free(hello);
    try r.expectReply(hello, &.{"\"id\":22,\"ok\":true"});

    try r.client.sendLine("{\"id\":23,\"cmd\":\"run\",\"source\":\".{ .max_frames = 100, .steps = .{ .{ .capture = .{ .frames = 100 } } } }\"}");
    try r.waitUntil(struct {
        fn capturing(x: *Rig) bool {
            return x.ctl().state == .script and profiler.captureStatus() == .pending;
        }
    }.capturing);
    try std.testing.expect(profiler.captureStatus() == .pending);
    const before = c.replied;
    try r.client.sendLine("{\"id\":24,\"cmd\":\"cancel\"}");
    try r.waitReplies(before, 2);
    const original = (try r.client.line()).?;
    const cancelled = (try r.client.line()).?;
    try std.testing.expect(std.mem.indexOf(u8, original, "cancelled") != null);
    try std.testing.expect(std.mem.indexOf(u8, cancelled, "\"cancelled\":true") != null);
    try std.testing.expect(c.state == .idle);
    try std.testing.expect(profiler.captureStatus() == .idle);
}

test "a live script max_frames cancels its pending spike capture" {
    if (!profiler.enabled) return error.SkipZigTest;
    const r = try Rig.create();
    defer r.destroy();
    profiler.cancelCapture();

    try r.expectReply("{\"id\":25,\"cmd\":\"run\",\"source\":\".{ .max_frames = 1, .steps = .{ .{ .capture = .{ .spike = .{ .ms = 1000000 } } } } }\"}", &.{ "step 1 (capture)", "not finished after 1 frames" });
    try std.testing.expect(profiler.captureStatus() == .idle);
    try std.testing.expect(r.ctl().state == .idle);

    _ = try profiler.startCapture(.{ .spike = .{ .ms = 1000000 } }, "artifacts/dtp", null);
    try std.testing.expect(profiler.captureStatus() == .pending);
    profiler.cancelCapture();
    try std.testing.expect(profiler.captureStatus() == .idle);
}

test "deinit cancels a direct live capture" {
    if (!profiler.enabled) return error.SkipZigTest;
    const r = try Rig.create();
    defer r.destroy();
    profiler.cancelCapture();
    try r.client.sendLine("{\"id\":26,\"cmd\":\"profile\",\"action\":\"capture\",\"frames\":100}");
    try r.waitState(.capture);
    try std.testing.expect(profiler.captureStatus() == .pending);

    r.agent.deinit();
    try std.testing.expect(profiler.captureStatus() == .idle);
}

test "an unauthenticated connection is dropped after a while" {
    const r = try Rig.create();
    defer r.destroy();
    const c = r.ctl();
    c.dropClient();
    const idle = try TestClient.connect(c.port);
    defer idle.close();
    try r.waitUntil(struct {
        fn accepted(x: *Rig) bool {
            return x.ctl().client != net.invalid;
        }
    }.accepted);
    c.auth_timeout_ns = 0;
    try r.frames(2);
    try std.testing.expect(c.client == net.invalid);
}

const PushProbe = struct {
    begun: u32 = 0,
    aborted: u32 = 0,
    fn begin(userdata: ?*anyopaque, name: []const u8, size: u64) anyerror!void {
        _ = name;
        _ = size;
        const p: *PushProbe = @ptrCast(@alignCast(userdata.?));
        p.begun += 1;
    }
    fn chunk(userdata: ?*anyopaque, offset: u64, bytes: []const u8) anyerror!void {
        _ = userdata;
        _ = offset;
        _ = bytes;
    }
    fn end(userdata: ?*anyopaque, hash: ?u64, w: *Writer) anyerror!void {
        _ = userdata;
        _ = hash;
        try w.writeAll("{}");
    }
    fn abort(userdata: ?*anyopaque) void {
        const p: *PushProbe = @ptrCast(@alignCast(userdata.?));
        p.aborted += 1;
    }
};

test "removing the push sink aborts an upload in progress once, and a client that leaves afterwards calls nothing" {
    if (comptime !@import("host_options").asset_hot_reload) return error.SkipZigTest;
    const r = try Rig.create();
    defer r.destroy();
    var probe: PushProbe = .{};
    r.agent.setPushSink(.{ .userdata = &probe, .begin = PushProbe.begin, .chunk = PushProbe.chunk, .end = PushProbe.end, .abort = PushProbe.abort });
    try r.expectReply("{\"cmd\":\"push\",\"action\":\"begin\",\"name\":\"main.gkpack\",\"size\":100}", &.{"\"ok\":true"});
    try std.testing.expectEqual(@as(u32, 1), probe.begun);
    try std.testing.expect(r.ctl().pushing != null);
    // What `Reload.deinit` does before it frees the upload buffer.
    r.agent.setPushSink(null);
    try std.testing.expectEqual(@as(u32, 1), probe.aborted);
    try std.testing.expect(r.ctl().pushing == null);
    r.ctl().dropClient();
    try std.testing.expectEqual(@as(u32, 1), probe.aborted);
}

test "scripts, recording and quit through live control" {
    const r = try Rig.create();
    defer r.destroy();
    try r.expectReply("{\"cmd\":\"run\",\"source\":\".{ .steps = .{ .{ .tap = .{ .path = \\\"Box\\\" } }, .{ .expect = .{ .exists = \\\"Label\\\" } } } }\"}", &.{ "\"ok\":true", "\"steps\":2" });
    try std.testing.expect(!r.agent.has_script and !r.agent.exit_failed);
    try r.expectReply("{\"cmd\":\"run\",\"source\":\".{ .steps = .{ .{ .expect = .{ .exists = \\\"Nope\\\" } } } }\"}", &.{ "\"ok\":false", "step 1 (expect): node \\\"Nope\\\" does not exist" });
    try std.testing.expect(!r.agent.exit_failed);
    try std.testing.expectEqual(@as(u8, 0), r.agent.exitCode());
    try r.expectReply("{\"cmd\":\"run\",\"source\":\".{ .steps = .{ .{ .tapp = 1 } } }\"}", &.{ "\"ok\":false", "1:" });
    try r.expectReply("{\"cmd\":\"run\"}", &.{"run needs a path or source"});
    try r.expectReply("{\"cmd\":\"run\",\"path\":\"artifacts/does-not-exist.zon\"}", &.{"cannot read"});
    // A script that runs out of frames fails by its own max_frames, and the executor is free afterwards.
    try r.expectReply("{\"cmd\":\"run\",\"source\":\".{ .max_frames = 5, .steps = .{ .{ .wait_frames = 1000 } } }\"}", &.{"not finished after 5 frames"});
    try r.expectReply("{\"cmd\":\"hello\"}", &.{"\"ok\":true"});

    try r.expectReply("{\"cmd\":\"record\",\"action\":\"stop\"}", &.{"not recording"});
    try r.expectReply("{\"cmd\":\"record\",\"action\":\"start\"}", &.{"needs a path"});
    try r.expectReply("{\"cmd\":\"record\",\"action\":\"start\",\"path\":\"" ++ Rig.dir ++ "/gk-ctl/rec.zon\"}", &.{"\"fixed_step\":true"});
    try r.expectReply("{\"cmd\":\"record\",\"action\":\"start\",\"path\":\"x\"}", &.{"already recording"});
    try r.expectReply("{\"cmd\":\"record\",\"action\":\"stop\"}", &.{"\"ok\":true"});
    const long_path = try std.testing.allocator.alloc(u8, 1100);
    defer std.testing.allocator.free(long_path);
    @memset(long_path, 'a');
    const shot = try std.fmt.allocPrint(std.testing.allocator, "{{\"cmd\":\"shot\",\"path\":\"{s}\"}}", .{long_path});
    defer std.testing.allocator.free(shot);
    try r.expectReply(shot, &.{"the shot path is too long"});

    try std.testing.expect(!r.agent.finished());
    try r.expectReply("{\"cmd\":\"quit\"}", &.{"\"ok\":true"});
    try std.testing.expect(r.agent.finished());
}

test "the discovery file names the game and goes with it" {
    const r = try Rig.create();
    const c = r.ctl();
    const path = try std.testing.allocator.dupeSentinel(u8, c.discovery[0..c.discovery_len], 0);
    defer std.testing.allocator.free(path);
    try std.testing.expect(std.mem.startsWith(u8, path, Rig.dir ++ "/gk-ctl/Control_test-"));
    var size: usize = 0;
    const raw = sdl.SDL_LoadFile(path.ptr, &size) orelse return error.NoDiscoveryFile;
    defer sdl.SDL_free(raw);
    const text = try std.testing.allocator.dupeSentinel(u8, @as([*]const u8, @ptrCast(raw))[0..size], 0);
    defer std.testing.allocator.free(text);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const d = try wire.parseDiscovery(std.testing.allocator, arena.allocator(), text);
    try std.testing.expectEqual(c.port, d.port);
    try std.testing.expectEqualStrings("Control test", d.name);
    try std.testing.expectEqualStrings(&c.token, d.token);
    try std.testing.expectEqual(net.pid(), d.pid);
    r.destroy();
    try std.testing.expect(!sdl.SDL_GetPathInfo(path.ptr, null));
}

test "live control allocates nothing per frame, idle or executing commands" {
    const r = try Rig.create();
    defer r.destroy();
    // Warm up: one of each command kind that runs in the window below.
    const requests = [_][]const u8{
        "{\"cmd\":\"hello\"}",
        "{\"cmd\":\"query\",\"path\":\"Box\"}",
        "{\"cmd\":\"tree\",\"depth\":2}",
        "{\"cmd\":\"tap\",\"target\":{\"path\":\"Box\"}}",
        "{\"cmd\":\"drag\",\"from\":{\"x\":1,\"y\":1},\"to\":{\"path\":\"Box\"},\"frames\":3}",
        "{\"cmd\":\"long_press\",\"target\":{\"x\":5,\"y\":5},\"frames\":4}",
        "{\"cmd\":\"wait_frames\",\"frames\":3}",
        "{\"cmd\":\"wait_until\",\"visible\":\"Box\"}",
        "{\"cmd\":\"expect\",\"text_equals\":{\"path\":\"Label\",\"equals\":\"3\"}}",
        "{\"cmd\":\"hover\",\"target\":{\"path\":\"Box\"}}",
        "{\"cmd\":\"wheel\",\"target\":{\"x\":5,\"y\":5},\"dy\":-1}",
        "{\"cmd\":\"key\",\"key\":\"left\"}",
        "{\"cmd\":\"key_raw\",\"code\":97}",
        "{\"cmd\":\"text\",\"text\":\"x\"}",
        "{\"cmd\":\"call\",\"name\":\"mark\"}",
        "{\"cmd\":\"get\",\"name\":\"answer\"}",
        "{\"cmd\":\"commands\"}",
        "{\"cmd\":\"logs\",\"n\":10}",
        "{\"cmd\":\"pause\"}",
        "{\"cmd\":\"step\",\"n\":4}",
        "{\"cmd\":\"speed\",\"speed\":2}",
        "{\"cmd\":\"resume\"}",
        "{\"cmd\":\"speed\",\"speed\":1}",
        "{\"cmd\":\"expect\",\"exists\":\"Nope\"}",
        "garbage",
        "{\"cmd\":\"warp\"}",
    };
    for (requests) |request| _ = try r.ask(request);
    const warm = .{ r.counting.alloc_index, r.counting.resize_index, r.counting.allocated_bytes, r.counting.freed_bytes };
    try std.testing.expect(warm[0] > 0);
    // Idle while listening, then every command again.
    try r.frames(300);
    for (requests) |request| _ = try r.ask(request);
    try r.frames(50);
    try std.testing.expectEqual(warm, .{ r.counting.alloc_index, r.counting.resize_index, r.counting.allocated_bytes, r.counting.freed_bytes });
}

test "garbage lines are answered or dropped and never take the game down" {
    const r = try Rig.create();
    defer r.destroy();
    const c = r.ctl();
    var prng: std.Random.DefaultPrng = .init(0x51de);
    const random = prng.random();
    const alphabet = "{}[]\":,\\ 0123456789.-eE+truefalsnl\xc3\xa9\xff cmdtapidtokenpathxy";
    var line: [300]u8 = undefined;
    for (0..300) |_| {
        const len = random.uintLessThan(usize, line.len);
        for (line[0..len]) |*b| b.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        try r.client.sendLine(line[0..len]);
        try r.frames(2);
        // A dropped connection is fine, a crash is not.
        if (c.client == net.invalid) {
            r.client.close();
            r.client = try TestClient.connect(c.port);
            const hello = try std.fmt.allocPrint(std.testing.allocator, "{{\"token\":\"{s}\",\"cmd\":\"hello\"}}", .{c.token});
            defer std.testing.allocator.free(hello);
            try std.testing.expect(std.mem.indexOf(u8, try r.ask(hello), "\"ok\":true") != null);
        }
    }
    // Everything queued gets answered; a fresh connection proves the game still listens.
    try r.frames(50);
    try r.reconnect();
    const hello = try std.fmt.allocPrint(std.testing.allocator, "{{\"token\":\"{s}\",\"cmd\":\"hello\"}}", .{c.token});
    defer std.testing.allocator.free(hello);
    try std.testing.expect(std.mem.indexOf(u8, try r.ask(hello), "\"ok\":true") != null);
}

test "a run script that fails after its last step ran replies with the error and frees the executor" {
    const r = try Rig.create();
    defer r.destroy();
    // The failure arrives while delivering the input, after the script's loop already finished.
    try r.expectReply("{\"cmd\":\"run\",\"source\":\".{ .steps = .{ .{ .tap = .{ .path = \\\"Box\\\" } }, .{ .text = \\\"hi\\\" } } }\"}", &.{ "\"ok\":false", "step 2 (text): text input is not active" });
    try std.testing.expect(!r.agent.exit_failed and r.agent.status == .running and !r.agent.script_live);
    try std.testing.expectEqual(@as(u8, 0), r.agent.exitCode());
    try std.testing.expect(r.ctl().state == .idle);
    try r.expectReply("{\"cmd\":\"hello\"}", &.{"\"ok\":true"});
    try r.expectReply("{\"cmd\":\"quit\"}", &.{"\"ok\":true"});
    try std.testing.expect(r.agent.finished() and r.agent.exitCode() == 0);
}

test "a command whose client left is cancelled, a held press is released, and the next client is served" {
    const r = try Rig.create();
    defer r.destroy();
    const c = r.ctl();
    const hello = try std.fmt.allocPrint(std.testing.allocator, "{{\"id\":2,\"token\":\"{s}\",\"cmd\":\"hello\"}}", .{c.token});
    defer std.testing.allocator.free(hello);

    // A long wait.
    try r.client.sendLine("{\"cmd\":\"wait_frames\",\"frames\":100000}");
    try r.waitState(.step);
    try r.reconnect();
    try std.testing.expect(std.mem.indexOf(u8, try r.ask(hello), "\"id\":2,\"ok\":true") != null);
    try std.testing.expect(r.agent.current == null and !r.agent.live_step);

    // A press held down is cancelled.
    r.seen.clearRetainingCapacity();
    try r.client.sendLine("{\"cmd\":\"long_press\",\"target\":{\"path\":\"Box\"},\"frames\":100000}");
    try r.waitUntil(struct {
        fn pressed(x: *Rig) bool {
            return x.seen.items.len != 0;
        }
    }.pressed);
    try std.testing.expect(r.seen.items[0][1] == .pointer_down);
    try r.reconnect();
    try std.testing.expect(std.mem.indexOf(u8, try r.ask(hello), "\"ok\":true") != null);
    // Cancelled, not released: a release would have dropped or tapped whatever is under it.
    try std.testing.expect(r.seen.items[r.seen.items.len - 1][1] == .pointer_cancel);
    for (r.seen.items) |seen| try std.testing.expect(seen[1] != .pointer_up);

    // A long step count.
    try r.expectReply("{\"cmd\":\"pause\"}", &.{"\"paused\":true"});
    try r.client.sendLine("{\"cmd\":\"step\",\"n\":1000000}");
    try r.waitState(.step_n);
    try r.reconnect();
    try std.testing.expect(std.mem.indexOf(u8, try r.ask(hello), "\"ok\":true") != null);
    try std.testing.expectEqual(@as(u32, 0), c.time.step_left);

    // A script.
    try r.client.sendLine("{\"cmd\":\"run\",\"source\":\".{ .steps = .{ .{ .wait_frames = 100000 } } }\"}");
    try r.waitState(.script);
    try r.reconnect();
    try std.testing.expect(std.mem.indexOf(u8, try r.ask(hello), "\"ok\":true") != null);
    try std.testing.expect(!r.agent.has_script and !r.agent.exit_failed);
}

test "a client that shuts down its sending side still gets its answers" {
    const r = try Rig.create();
    defer r.destroy();
    const c = r.ctl();
    const io = std.Io.Threaded.global_single_threaded.io();
    const hello = try std.fmt.allocPrint(std.testing.allocator, "{{\"id\":9,\"token\":\"{s}\",\"cmd\":\"hello\"}}", .{c.token});
    defer std.testing.allocator.free(hello);
    // One request, then the sending side is shut down at once, as `printf ... | nc -N` does.
    var before = c.replied;
    try r.reconnect();
    try r.client.sendLine(hello);
    try r.client.stream.shutdown(io, .send);
    try r.waitReplies(before, 1);
    try std.testing.expect(std.mem.indexOf(u8, (try r.client.line()).?, "\"id\":9,\"ok\":true") != null);
    // Served, so the connection ends.
    try std.testing.expect(try r.lineAfterFrames(r.client) == null);
    try std.testing.expect(c.client == net.invalid);

    // A command that takes frames is still answered after the shutdown.
    before = c.replied;
    r.client.close();
    r.client = try TestClient.connect(c.port);
    const wait = try std.fmt.allocPrint(std.testing.allocator, "{{\"id\":10,\"token\":\"{s}\",\"cmd\":\"wait_frames\",\"frames\":8}}", .{c.token});
    defer std.testing.allocator.free(wait);
    try r.client.sendLine(wait);
    try r.client.stream.shutdown(io, .send);
    try r.waitReplies(before, 1);
    try std.testing.expect(std.mem.indexOf(u8, (try r.client.line()).?, "\"id\":10,\"ok\":true") != null);
    try std.testing.expect(try r.lineAfterFrames(r.client) == null);
    try std.testing.expect(c.client == net.invalid);
}

test "cancel answers the running command with an error and stops it" {
    const r = try Rig.create();
    defer r.destroy();
    const c = r.ctl();
    try r.expectReply("{\"id\":3,\"cmd\":\"cancel\"}", &.{ "\"id\":3,\"ok\":true", "\"cancelled\":false" });
    const before = c.replied;
    try r.client.sendLine("{\"id\":4,\"cmd\":\"wait_frames\",\"frames\":100000}");
    try r.frames(5);
    try r.client.sendLine("{\"id\":5,\"cmd\":\"cancel\"}");
    try r.waitReplies(before, 2);
    const first = (try r.client.line()).?;
    try std.testing.expect(std.mem.indexOf(u8, first, "\"id\":4,\"ok\":false") != null and std.mem.indexOf(u8, first, "\"error\":\"cancelled\"") != null);
    const second = (try r.client.line()).?;
    try std.testing.expect(std.mem.indexOf(u8, second, "\"id\":5,\"ok\":true") != null and std.mem.indexOf(u8, second, "\"cancelled\":true") != null);
    try std.testing.expect(c.state == .idle);
    try r.expectReply("{\"cmd\":\"hello\"}", &.{"\"ok\":true"});
}

/// The WAV a finished capture left under the rig's output directory: its length, with the header's data size checked.
fn expectClosedWav(path: [:0]const u8) !usize {
    var size: usize = 0;
    const raw = sdl.SDL_LoadFile(path.ptr, &size) orelse return error.NoWav;
    defer sdl.SDL_free(raw);
    const bytes = @as([*]const u8, @ptrCast(raw))[0..size];
    try std.testing.expect(size >= 44 and std.mem.eql(u8, bytes[0..4], "RIFF"));
    try std.testing.expectEqual(size - 44, std.mem.readInt(u32, bytes[40..44], .little));
    return size - 44;
}

test "a capture a live run script started ends with the script, finished or cancelled" {
    if (comptime !agent_mod.capture_on) return error.SkipZigTest;
    const r = try Rig.create();
    defer r.destroy();
    const wav = Rig.dir ++ "/cap-live/audio.wav";
    try r.expectReply("{\"cmd\":\"run\",\"source\":\".{ .steps = .{ .{ .media_start = .{ .dir = \\\"cap-live\\\", .video = false } }, .{ .wait_frames = 3 } } }\"}", &.{"\"ok\":true"});
    try std.testing.expect(!r.agent.media.active and !r.agent.media_from_script);
    try std.testing.expect(try expectClosedWav(wav) >= 3 * 800 * 4);
    // The mixer is live again: nothing is left waiting for the next media_stop.
    try std.testing.expect(!r.agent.exit_failed);

    const c = r.ctl();
    const before = c.replied;
    try r.client.sendLine("{\"id\":8,\"cmd\":\"run\",\"source\":\".{ .steps = .{ .{ .media_start = .{ .dir = \\\"cap-live\\\", .video = false } }, .{ .wait_frames = 100000 } } }\"}");
    try r.waitUntil(struct {
        fn recording(x: *Rig) bool {
            return x.agent.media.active;
        }
    }.recording);
    try r.client.sendLine("{\"id\":9,\"cmd\":\"cancel\"}");
    try r.waitReplies(before, 2);
    try std.testing.expect(!r.agent.media.active);
    _ = try expectClosedWav(wav);
    try std.testing.expect(!r.agent.exit_failed);
}

test "replies stay valid UTF-8 when text is cut or is not UTF-8" {
    const r = try Rig.create();
    defer r.destroy();
    // 600 bytes of path overflow the 512-byte error text: the cut must not split a character.
    const path = try std.testing.allocator.alloc(u8, 600);
    defer std.testing.allocator.free(path);
    for (0..300) |i| @memcpy(path[2 * i ..][0..2], "\xc3\xa9");
    const request = try std.fmt.allocPrint(std.testing.allocator, "{{\"cmd\":\"query\",\"path\":\"{s}\"}}", .{path});
    defer std.testing.allocator.free(request);
    const reply = try r.ask(request);
    try std.testing.expect(std.unicode.utf8ValidateSlice(reply));
    try std.testing.expect(std.mem.indexOf(u8, reply, "\"ok\":false") != null);
    // One byte more in front shifts where the 512-byte cut falls into the middle of a character.
    const odd_request = try std.fmt.allocPrint(std.testing.allocator, "{{\"cmd\":\"query\",\"path\":\"a{s}\"}}", .{path});
    defer std.testing.allocator.free(odd_request);
    try std.testing.expect(std.unicode.utf8ValidateSlice(try r.ask(odd_request)));

    // A log line that is not UTF-8, and one longer than the ring keeps.
    logLine("bad \xff\xfe log");
    const long = try std.testing.allocator.alloc(u8, 400);
    defer std.testing.allocator.free(long);
    for (0..200) |i| @memcpy(long[2 * i ..][0..2], "\xc3\xa9");
    logLine(long);
    const logs = try r.ask("{\"cmd\":\"logs\",\"n\":2}");
    try std.testing.expect(std.unicode.utf8ValidateSlice(logs));
    try std.testing.expect(std.mem.indexOf(u8, logs, "bad \xef\xbf\xbd\xef\xbf\xbd log") != null);
}

test "a connection that fails before authenticating gets one reply and is closed" {
    const r = try Rig.create();
    defer r.destroy();
    const c = r.ctl();
    for ([_][]const u8{ "garbage", "{\"cmd\":5}", "[1]" }) |line| {
        try r.reconnect();
        try r.client.sendLine(line);
        try std.testing.expect(std.mem.indexOf(u8, (try r.lineAfterFrames(r.client)).?, "\"ok\":false") != null);
        try std.testing.expect(try r.client.line() == null);
    }
    // An oversized first line too.
    r.client.close();
    r.client = try TestClient.connect(c.port);
    const big = try std.testing.allocator.alloc(u8, wire.max_line + 100);
    defer std.testing.allocator.free(big);
    @memset(big, 'x');
    try r.client.send(big);
    // The 64 KiB cross the loopback in several segments (on macOS the rest waits for the peer's delayed ACK), so run
    // frames until the server has taken the connection, refused the line and closed it.
    var accepted = false;
    var waited: u32 = 0;
    while (!accepted or c.client != net.invalid) : (waited += 1) {
        if (waited > 400) return error.NoReply;
        if (waited > 20) sdl.SDL_Delay(1);
        try r.frame();
        if (c.client != net.invalid) accepted = true;
    }
    // Closing with request bytes unread can reset the connection and lose the reply (on macOS nothing may arrive at
    // all); either way the connection ends.
    const reply = r.client.lineWithin(2_000) catch |failure| switch (failure) {
        error.Timeout => null,
        else => return failure,
    };
    if (reply) |text| try std.testing.expect(std.mem.indexOf(u8, text, "line too long") != null);
    try std.testing.expect(c.client == net.invalid);
}

test "without listening there is no control and no per-frame work" {
    var a: Agent = .{};
    defer a.deinit();
    try std.testing.expect(!a.listening());
    try std.testing.expect(!a.on);
    try std.testing.expectEqual(@as(usize, 0), a.pump().len);
}
