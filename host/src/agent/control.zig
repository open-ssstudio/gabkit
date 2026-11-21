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
const protocol = @import("protocol.zig");
const net = @import("net.zig");
const Json = protocol.Json;
const Writer = std.Io.Writer;

/// False in builds without the `agent-control` option: `--gk-listen` is then an error and none of this is linked.
pub const enabled = @import("host_options").agent_control;

/// A reply that is not a shot fits in this many bytes; a command only starts when the output buffer has this much room.
const reply_max = 56 * 1024;
const out_cap = 2 * reply_max;
/// JSON parse scratch: a full line, its escaped strings and the parser's stack.
const scratch_cap = 96 * 1024;
/// The largest PNG `shot` returns in a reply; bigger ones need a path.
pub const max_shot_png = 1024 * 1024;
const big_cap = std.base64.standard.Encoder.calcSize(max_shot_png) + 256;
/// A connection that has not sent a valid token in this long is dropped.
const default_auth_timeout_ns = 5 * std.time.ns_per_s;
const max_tree_depth = 32;
const tree_limit = reply_max - 2048;
const speed_min = 0.1;
const speed_max = 8.0;
const max_logs = 256;

const busy_reply = "{\"ok\":false,\"error\":\"busy: another client is connected\"}\n";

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

    in_len: usize = 0,
    discarding: bool = false,
    authed: bool = false,
    connected_ns: u64 = 0,
    auth_timeout_ns: u64 = default_auth_timeout_ns,
    conn_gen: u32 = 0,
    cmd_gen: u32 = 0,
    out_len: usize = 0,
    out_sent: usize = 0,
    big_len: usize = 0,
    big_sent: usize = 0,
    /// Replies committed so far; tests wait on it.
    replied: u32 = 0,

    fba: std.heap.FixedBufferAllocator = undefined,
    state: State = .idle,
    kind: protocol.Cmd = .hello,
    id: ?i64 = null,
    req: protocol.Request = .{},
    frame: u32 = 0,
    shot_png: bool = false,
    tmp_path: [96]u8 = undefined,

    paused: bool = false,
    step_left: u32 = 0,
    step_total: u32 = 0,
    speed: f32 = 1,
    budget: f32 = 0,
    last_real: u64 = 0,
    virt: u64 = 0,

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
            .last_real = now,
            .virt = now,
        };
        try wire.newToken(std.Io.Threaded.global_single_threaded.io(), &c.token);
        try c.publish(a.out_dir, name);
        if (hook_log) {
            sdl.SDL_GetLogOutputFunction(&previous_log, &previous_log_data);
            sdl.SDL_SetLogOutputFunction(captureLog, null);
            c.hooked_log = true;
        }
        a.control = c;
        a.on = true;
        std.debug.print("gk: live control on 127.0.0.1:{d}, discovery {s}\n", .{ bound, c.discovery[0..c.discovery_len] });
    }

    fn publish(c: *Control, out_dir: []const u8, name: []const u8) !void {
        const dir = if (std.mem.eql(u8, out_dir, ".")) "artifacts" else out_dir;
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
        c.dropClient();
        net.close(c.listener);
        _ = sdl.SDL_RemovePath(&c.discovery);
        if (c.hooked_log) sdl.SDL_SetLogOutputFunction(previous_log, previous_log_data);
        const gpa = c.gpa;
        if (c.big.len != 0) gpa.free(c.big);
        gpa.free(c.block);
        gpa.destroy(c);
        a.control = null;
    }

    // Sockets

    /// Once per frame: accepts a client, sends what is queued, reads what has arrived.
    pub fn poll(c: *Control) void {
        // The client first, so one that just left makes room for the next.
        if (c.client != net.invalid) {
            c.flush();
            if (c.client != net.invalid and c.in_len < c.in.len) {
                c.in_len += net.recv(c.client, c.in[c.in_len..]) catch {
                    c.dropClient();
                    return c.acceptNew();
                };
            }
            if (c.client != net.invalid and !c.authed and sdl.SDL_GetTicksNS() -| c.connected_ns > c.auth_timeout_ns) c.dropClient();
        }
        c.acceptNew();
    }

    fn acceptNew(c: *Control) void {
        var accepted: u8 = 0;
        while (accepted < 4) : (accepted += 1) {
            const h = net.accept(c.listener) orelse break;
            if (c.client == net.invalid) c.adopt(h) else {
                _ = net.send(h, busy_reply) catch 0;
                net.close(h);
            }
        }
    }

    fn adopt(c: *Control, h: net.Handle) void {
        c.client = h;
        c.authed = false;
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
        net.close(c.client);
        c.client = net.invalid;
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
                const fallback = "{\"ok\":false,\"error\":\"reply too large\"}\n";
                const room = c.out[c.out_len..];
                if (room.len >= fallback.len) {
                    @memcpy(room[0..fallback.len], fallback);
                    c.out_len += fallback.len;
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

    fn fail(c: *Control, comptime fmt: []const u8, args: anytype) void {
        var buf: [512]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        var r = c.reply(false);
        r.print(",\"error\":{f}", .{Json{ .s = text }});
        r.end();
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
                        c.fail("{s}", .{a.reasonText()});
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
                .settle, .step_n, .script => break,
            }
            if (!c.ready()) break;
            switch (c.takeLine() orelse break) {
                .text => |line| c.begin(a, line),
                .oversize => c.fail("line too long (the limit is {d} bytes)", .{wire.max_line}),
            }
        }
        c.flush();
    }

    /// Call after the frame: replies that wait for the frame's tick or shot go out here.
    pub fn endFrame(c: *Control, a: *Agent) void {
        c.frame = a.frame;
        switch (c.state) {
            .settle => c.settle(a),
            .step_n => if (c.step_left == 0) {
                var r = c.reply(true);
                r.print(",\"ticks\":{d}", .{c.step_total});
                r.end();
                c.state = .idle;
            },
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
        } else c.fail("step {d} ({s}): {s}", .{ a.current_index + 1, a.kind, a.reasonText() });
        a.endScript();
        c.state = .idle;
    }

    fn begin(c: *Control, a: *Agent, line: []const u8) void {
        c.id = null;
        c.cmd_gen = c.conn_gen;
        c.fba = .init(c.scratch);
        const scratch = c.fba.allocator();
        const env = protocol.parseEnvelope(scratch, line) catch |failure| return c.fail("invalid request: {s}", .{@errorName(failure)});
        c.id = env.id;
        if (!c.authed or env.token != null) {
            const good = if (env.token) |t| wire.tokenEql(t, &c.token) else false;
            if (!good) {
                c.fail("{s}", .{if (env.token == null) "token required" else "bad token"});
                c.flush();
                return c.dropClient();
            }
            c.authed = true;
        }
        const cmd = std.meta.stringToEnum(protocol.Cmd, env.cmd) orelse return c.fail("unknown command \"{s}\"", .{env.cmd});
        c.req = protocol.parseRequest(scratch, line) catch |failure| return c.fail("invalid arguments for {s}: {s}", .{ env.cmd, @errorName(failure) });
        c.kind = cmd;
        const r = &c.req;
        switch (cmd) {
            .tap, .long_press, .drag, .key, .key_raw, .text, .wait_frames, .wait_seconds, .wait_until, .expect, .call, .log => switch (protocol.toStep(cmd, r)) {
                .bad => |message| c.fail("{s}", .{message}),
                .step => |step| {
                    a.beginLive(step);
                    c.state = .step;
                },
            },
            .shot => c.startShot(a, r),
            .hello => c.hello(a),
            .query => c.query(a, r),
            .tree => c.tree(a, r),
            .pause => {
                c.paused = true;
                c.pauseState();
            },
            .@"resume" => {
                c.paused = false;
                c.step_left = 0;
                c.pauseState();
            },
            .step => {
                const n = r.n orelse return c.fail("step needs n", .{});
                if (!c.paused) return c.fail("step needs the game paused; send pause first", .{});
                if (n == 0 or n > 1_000_000) return c.fail("n must be between 1 and 1000000", .{});
                c.step_left = n;
                c.step_total = n;
                c.state = .step_n;
            },
            .speed => {
                const s = r.speed orelse return c.fail("speed needs speed", .{});
                if (!(s >= speed_min and s <= speed_max)) return c.fail("speed must be between {d} and {d}", .{ speed_min, speed_max });
                c.speed = s;
                c.budget = 0;
                var rep = c.reply(true);
                rep.print(",\"speed\":{d}", .{s});
                rep.end();
            },
            .logs => c.logs(r),
            .commands => c.commands(a),
            .get => c.get(a, r),
            .record => c.record(a, r),
            .run => c.runScript(a, r),
            .quit => {
                a.stop_requested = true;
                c.ok();
            },
        }
    }

    fn pauseState(c: *Control) void {
        var r = c.reply(true);
        r.print(",\"paused\":{}", .{c.paused});
        r.end();
    }

    fn hello(c: *Control, a: *Agent) void {
        var r = c.reply(true);
        r.print(",\"version\":{d},\"name\":{f},\"pid\":{d},\"paused\":{},\"speed\":{d},\"hz\":{d},\"headless\":{}", .{ wire.version, Json{ .s = a.name }, net.pid(), c.paused, c.speed, a.hz, a.headless });
        if (a.fixed_hz) |hz| r.print(",\"fixed_hz\":{d}", .{hz}) else r.raw(",\"fixed_hz\":null");
        r.end();
    }

    fn commands(c: *Control, a: *Agent) void {
        var r = c.reply(true);
        r.raw(",\"commands\":[");
        for (a.commands[0..a.command_count], 0..) |cmd, i| r.print("{s}{f}", .{ if (i == 0) "" else ",", Json{ .s = cmd.name } });
        r.raw("],\"queries\":[");
        for (a.queries[0..a.query_count], 0..) |q, i| r.print("{s}{f}", .{ if (i == 0) "" else ",", Json{ .s = q.name } });
        r.raw("]");
        r.end();
    }

    fn get(c: *Control, a: *Agent, req: *const protocol.Request) void {
        const name = req.name orelse return c.fail("get needs a name", .{});
        const q = for (a.queries[0..a.query_count]) |q| {
            if (std.mem.eql(u8, q.name, name)) break q;
        } else return c.fail("no query \"{s}\" is registered", .{name});
        var r = c.reply(true);
        r.raw(",\"value\":");
        const before = r.w.end;
        q.run(q.userdata, &r.w) catch |failure| return c.fail("query \"{s}\" failed: {s}", .{ name, @errorName(failure) });
        if (r.w.end == before) return c.fail("query \"{s}\" wrote no value", .{name});
        r.end();
    }

    fn logs(c: *Control, req: *const protocol.Request) void {
        var r = c.reply(true);
        r.raw(",\"lines\":[");
        if (enabled) ring.write(&r, @min(req.n orelse 50, max_logs));
        r.raw("]");
        r.end();
    }

    fn record(c: *Control, a: *Agent, req: *const protocol.Request) void {
        const action = req.action orelse return c.fail("record needs action start or stop", .{});
        if (std.mem.eql(u8, action, "start")) {
            const path = req.path orelse return c.fail("record start needs a path", .{});
            if (a.recorder != null) return c.fail("already recording to {s}", .{a.record_path});
            if (!a.startRecording(path)) return c.fail("the record path is too long", .{});
            var r = c.reply(true);
            r.print(",\"path\":{f},\"fixed_step\":{}", .{ Json{ .s = path }, a.fixed_hz != null });
            r.end();
        } else if (std.mem.eql(u8, action, "stop")) {
            if (a.recorder == null) return c.fail("not recording", .{});
            const steps = a.stopRecording() catch return c.fail("{s}", .{a.reasonText()});
            var r = c.reply(true);
            r.print(",\"steps\":{d},\"path\":{f}", .{ steps, Json{ .s = a.record_path } });
            r.end();
        } else c.fail("record action must be start or stop", .{});
    }

    fn runScript(c: *Control, a: *Agent, req: *const protocol.Request) void {
        var loaded: ?[]const u8 = null;
        var size: usize = 0;
        var raw: ?*anyopaque = null;
        defer if (raw) |ptr| sdl.SDL_free(ptr);
        const name = req.path orelse req.name orelse "live";
        if (req.source) |source| loaded = source else if (req.path) |path| {
            var buf: [1024:0]u8 = undefined;
            const pathz = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return c.fail("the script path is too long", .{});
            raw = sdl.SDL_LoadFile(pathz.ptr, &size);
            if (raw == null) return c.fail("script {s}: cannot read: {s}", .{ path, std.mem.span(sdl.SDL_GetError()) });
            loaded = @as([*]const u8, @ptrCast(raw.?))[0..size];
        } else return c.fail("run needs a path or source", .{});
        if (a.has_script and a.status == .running) return c.fail("a script is already running", .{});
        a.startScript(name, loaded.?) catch return c.fail("{s}", .{a.reasonText()});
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
        const path = req.path orelse return c.fail("query needs a path", .{});
        const found = a.find(path) orelse return c.fail("node \"{s}\" does not exist", .{path});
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
            const found = a.find(path) orelse return c.fail("node \"{s}\" does not exist", .{path});
            truncated = writeTree(&r.w, found, path, depth, &first) catch blk: {
                r.failed = true;
                break :blk true;
            };
        } else for (a.screens[0..a.screen_count]) |entry| {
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
        const path = req.path orelse std.fmt.bufPrint(&c.tmp_path, "gk-ctl/shot-{d}.png", .{net.pid()}) catch unreachable;
        switch (protocol.toStep(.shot, &.{ .path = path })) {
            .bad => |message| c.fail("{s}", .{message}),
            .step => |step| {
                a.beginLive(step);
                c.state = .step;
            },
        }
    }

    fn settle(c: *Control, a: *Agent) void {
        c.state = .idle;
        defer a.endLive();
        if (a.step_failed) return c.fail("{s}", .{a.reasonText()});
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
        const raw = sdl.SDL_LoadFile(path.ptr, &size) orelse return c.fail("cannot read the shot: {s}", .{std.mem.span(sdl.SDL_GetError())});
        defer sdl.SDL_free(raw);
        defer _ = sdl.SDL_RemovePath(path.ptr);
        if (size > max_shot_png) return c.fail("the shot is {d} bytes and a reply takes at most {d}; give a path", .{ size, max_shot_png });
        // Allocated on the first shot returned in a reply and kept: the one allocation live control makes after start.
        if (c.big.len == 0) c.big = c.gpa.alloc(u8, big_cap) catch return c.fail("out of memory", .{});
        if (c.client == net.invalid or c.cmd_gen != c.conn_gen) return;
        var w: Writer = .fixed(c.big);
        if (c.id) |id| w.print("{{\"id\":{d},\"ok\":true,\"frame\":{d}", .{ id, c.frame }) catch unreachable else w.print("{{\"ok\":true,\"frame\":{d}", .{c.frame}) catch unreachable;
        w.print(",\"format\":\"png\",\"bytes\":{d},\"png_base64\":\"", .{size}) catch unreachable;
        const encoded = std.base64.standard.Encoder.encode(c.big[w.end..], @as([*]const u8, @ptrCast(raw))[0..size]);
        const total = w.end + encoded.len;
        @memcpy(c.big[total..][0..3], "\"}\n");
        c.big_len = total + 3;
        c.big_sent = 0;
    }

    // Time

    /// The clock `Clock.advance` sees: real time scaled by `speed`, continuous when the speed changes.
    pub fn scaledNow(c: *Control, now: u64) u64 {
        const elapsed = now -| c.last_real;
        c.last_real = now;
        c.virt +%= @intFromFloat(@as(f64, @floatFromInt(elapsed)) * c.speed);
        return c.virt;
    }

    /// Ticks to run this frame given the clock's `planned`: none while paused except the ones of `step N`; under a
    /// fixed step `speed` is ticks per frame.
    pub fn tickPlan(c: *Control, fixed: bool, planned: u8, max: u8) u8 {
        if (c.paused) {
            if (c.step_left == 0) return 0;
            c.step_left -= 1;
            return 1;
        }
        if (!fixed or c.speed == 1) {
            c.budget = 0;
            return planned;
        }
        c.budget += c.speed;
        const whole = @floor(c.budget);
        c.budget -= whole;
        return @intFromFloat(@min(whole, @as(f32, @floatFromInt(max))));
    }
};

// Logs

var previous_log: sdl.SDL_LogOutputFunction = null;
var previous_log_data: ?*anyopaque = null;

fn captureLog(_: ?*anyopaque, category: c_int, priority: sdl.SDL_LogPriority, message: [*c]const u8) callconv(.c) void {
    if (message != null) logLine(std.mem.span(message));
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
        var n = @min(line.len, line_len);
        if (n < line.len) while (n > 0 and line[n] & 0xC0 == 0x80) {
            n -= 1;
        };
        @memcpy(lines[next][0..n], line[0..n]);
        lens[next] = @intCast(n);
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

/// A `std.Options.logFn` that also keeps the line for `logs`: `pub const std_options: std.Options = .{ .logFn = host.agent.logFn };`
pub fn logFn(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    var buf: [ring.line_len]u8 = undefined;
    var w: Writer = .fixed(&buf);
    w.print("{s}({t}): " ++ format, .{ level.asText(), scope } ++ args) catch {};
    logLine(w.buffered());
    std.log.defaultLog(level, scope, format, args);
}

// Tests

const TestUi = agent_mod.TestUi;
const Seen = struct { u32, agent_mod.Input };

const TestClient = struct {
    stream: std.Io.net.Stream,
    reader: std.Io.net.Stream.Reader,
    writer: std.Io.net.Stream.Writer,
    rbuf: []u8,
    wbuf: [1024]u8 = undefined,

    fn connect(port: u16) !*TestClient {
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

    fn close(c: *TestClient) void {
        c.stream.close(std.Io.Threaded.global_single_threaded.io());
        std.testing.allocator.free(c.rbuf);
        std.testing.allocator.destroy(c);
    }

    fn send(c: *TestClient, bytes: []const u8) !void {
        try c.writer.interface.writeAll(bytes);
        try c.writer.interface.flush();
    }

    /// One segment, so Nagle does not hold the newline back until the peer's delayed ACK.
    fn sendLine(c: *TestClient, bytes: []const u8) !void {
        try c.writer.interface.writeAll(bytes);
        try c.writer.interface.writeByte('\n');
        try c.writer.interface.flush();
    }

    fn line(c: *TestClient) !?[]u8 {
        return c.reader.interface.takeDelimiter('\n') catch |failure| switch (failure) {
            error.ReadFailed => null,
            else => failure,
        };
    }
};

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
        r.client = try TestClient.connect(r.agent.control.?.port);
        errdefer r.client.close();
        const hello = try std.fmt.allocPrint(std.testing.allocator, "{{\"id\":1,\"token\":\"{s}\",\"cmd\":\"hello\"}}", .{r.agent.control.?.token});
        defer std.testing.allocator.free(hello);
        try std.testing.expect(std.mem.indexOf(u8, try r.ask(hello), "\"ok\":true") != null);
        return r;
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

    /// What the host does each frame around the agent.
    fn frame(r: *Rig) !void {
        for (r.agent.pump()) |input| try r.seen.append(std.testing.allocator, .{ r.agent.frame, input });
        if (r.agent.control) |c| r.ticks += c.tickPlan(true, 1, 5);
        r.agent.endFrame();
    }

    fn frames(r: *Rig, n: u32) !void {
        for (0..n) |_| try r.frame();
    }

    /// Sends a request and runs frames until the reply is out, then reads it.
    fn ask(r: *Rig, request: []const u8) ![]u8 {
        const before = r.agent.control.?.replied;
        try r.client.sendLine(request);
        try r.waitReplies(before, 1);
        return (try r.client.line()) orelse error.ConnectionClosed;
    }

    /// Runs frames until `count` replies beyond `before` are out. A request that left in several segments waits for the
    /// peer's delayed ACK (Nagle) before the rest goes, so after a while the frames are paced in real time.
    fn waitReplies(r: *Rig, before: u32, count: u32) !void {
        const c = r.agent.control.?;
        var n: u32 = 0;
        while (c.replied -% before < count) : (n += 1) {
            if (n > 400) return error.NoReply;
            if (n > 20) sdl.SDL_Delay(1);
            try r.frame();
        }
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
    try r.expectReply("{\"id\":3,\"cmd\":\"query\",\"path\":\"Nope\"}", &.{ "\"id\":3,\"ok\":false", "node \\\"Nope\\\" does not exist" });
    try r.expectReply("{\"cmd\":\"tree\",\"depth\":1}", &.{ "\"path\":\"\"", "\"path\":\"Box\"", "\"path\":\"Label\"", "\"path\":\"Gone\"", "\"truncated\":false" });
    try r.expectReply("{\"cmd\":\"tree\",\"path\":\"Label\"}", &.{ "\"path\":\"Label\"", "\"depth\":0" });
    try r.expectReply("{\"cmd\":\"get\",\"name\":\"answer\"}", &.{"\"value\":42"});
    try r.expectReply("{\"cmd\":\"get\",\"name\":\"nope\"}", &.{"no query \\\"nope\\\""});
    try r.expectReply("{\"cmd\":\"commands\"}", &.{ "\"commands\":[\"mark\"]", "\"queries\":[\"answer\"]" });

    // A tap is the scripted tap: down now, up on the next frame, the reply once both were produced.
    r.seen.clearRetainingCapacity();
    try r.expectReply("{\"cmd\":\"tap\",\"target\":{\"path\":\"Box\"}}", &.{"\"ok\":true"});
    try std.testing.expectEqual(@as(usize, 2), r.seen.items.len);
    try std.testing.expectEqualDeep(agent_mod.Input{ .pointer_down = .{ .x = 50, .y = 80 } }, r.seen.items[0][1]);
    try std.testing.expectEqualDeep(agent_mod.Input{ .pointer_up = .{ .x = 50, .y = 80 } }, r.seen.items[1][1]);
    try std.testing.expectEqual(r.seen.items[0][0] + 1, r.seen.items[1][0]);
    // The covered, hidden and missing cases fail with the part 1 messages.
    try r.expectReply("{\"cmd\":\"tap\",\"target\":{\"path\":\"Under\"}}", &.{"\\\"Under\\\" is covered at its centre by \\\"Over\\\""});
    try r.expectReply("{\"cmd\":\"tap\",\"target\":{\"path\":\"Gone\"}}", &.{"node \\\"Gone\\\" is not visible"});
    try std.testing.expect(!r.agent.exit_failed);
    try std.testing.expect(r.agent.status == .running);
    try r.expectReply("{\"cmd\":\"tap\",\"target\":{\"x\":1}}", &.{"a target needs a path, or both x and y"});

    try r.expectReply("{\"cmd\":\"expect\",\"text_equals\":{\"path\":\"Label\",\"equals\":\"3\"}}", &.{"\"ok\":true"});
    try r.expectReply("{\"cmd\":\"expect\",\"text_equals\":{\"path\":\"Label\",\"equals\":\"4\"}}", &.{"text of \\\"Label\\\" is \\\"3\\\", expected \\\"4\\\""});
    try r.expectReply("{\"cmd\":\"wait_until\",\"hidden\":\"Gone\"}", &.{"\"ok\":true"});
    try r.expectReply("{\"cmd\":\"wait_until\",\"visible\":\"Gone\",\"timeout_frames\":2}", &.{"timed out after 2 frames"});
    const start = r.agent.frame;
    try r.expectReply("{\"cmd\":\"wait_frames\",\"frames\":5}", &.{"\"ok\":true"});
    try std.testing.expect(r.agent.frame - start >= 5);
    try r.expectReply("{\"cmd\":\"call\",\"name\":\"mark\",\"args\":\"x\"}", &.{"\"ok\":true"});
    try std.testing.expectEqual(@as(u32, 1), r.marks);
    try r.expectReply("{\"cmd\":\"call\",\"name\":\"mark\",\"args\":\"boom\"}", &.{"command \\\"mark\\\" failed: Boom"});
    try r.expectReply("{\"cmd\":\"call\",\"name\":\"zzz\"}", &.{"no command \\\"zzz\\\" is registered"});
    try r.expectReply("{\"cmd\":\"text\",\"text\":\"hi\"}", &.{"\"ok\":true"});
    try r.expectReply("{\"cmd\":\"key\",\"key\":\"backspace\",\"shift\":true}", &.{"\"ok\":true"});
    try r.expectReply("{\"cmd\":\"log\",\"text\":\"from a client\"}", &.{"\"ok\":true"});
    try r.expectReply("{\"cmd\":\"logs\",\"n\":3}", &.{"from a client"});
    logFn(.info, .default, "from std.log {d}", .{7});
    try r.expectReply("{\"cmd\":\"logs\",\"n\":1}", &.{"info(default): from std.log 7"});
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
    const c = r.agent.control.?;
    c.speed = 1;
    const t0 = c.scaledNow(1_000_000);
    try std.testing.expectEqual(t0 + 1_000_000, c.scaledNow(2_000_000));
    c.speed = 2;
    try std.testing.expectEqual(t0 + 1_000_000 + 2_000_000, c.scaledNow(3_000_000));
}

test "one client at a time, a token on the first message, and bad input is an error reply" {
    const r = try Rig.create();
    defer r.destroy();
    const c = r.agent.control.?;
    {
        // A second connection is told so and closed, whatever the first is doing.
        const second = try TestClient.connect(c.port);
        defer second.close();
        try r.frames(3);
        const reply = (try second.line()).?;
        try std.testing.expect(std.mem.indexOf(u8, reply, "busy: another client is connected") != null);
        try std.testing.expect(try second.line() == null);
    }
    try r.expectReply("{\"cmd\":\"hello\"}", &.{"\"ok\":true"});

    // Garbage, an unknown command, wrong types, CRLF and blank lines: error replies in order; the connection lives.
    try r.expectReply("this is not json", &.{ "\"ok\":false", "invalid request" });
    try r.expectReply("{\"id\":4,\"cmd\":\"warp\"}", &.{ "\"id\":4,\"ok\":false", "unknown command \\\"warp\\\"" });
    try r.expectReply("{\"id\":5,\"cmd\":\"tap\",\"target\":7}", &.{"\"id\":5,\"ok\":false"});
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
    r.client.close();
    r.client = try TestClient.connect(c.port);
    try r.client.send("{\"id\":12,\"token\":\"00000000000000000000000000000000\",\"cmd\":\"hello\"}\n");
    try r.frames(3);
    try std.testing.expect(std.mem.indexOf(u8, (try r.client.line()).?, "bad token") != null);
    try std.testing.expect(try r.client.line() == null);
    r.client.close();
    r.client = try TestClient.connect(c.port);
    try r.client.send("{\"id\":13,\"cmd\":\"hello\"}\n");
    try r.frames(3);
    try std.testing.expect(std.mem.indexOf(u8, (try r.client.line()).?, "token required") != null);
    try std.testing.expect(try r.client.line() == null);

    // The token may be repeated on later messages, and a wrong one then still closes.
    r.client.close();
    r.client = try TestClient.connect(c.port);
    const good = try std.fmt.allocPrint(std.testing.allocator, "{{\"token\":\"{s}\",\"cmd\":\"hello\"}}", .{c.token});
    defer std.testing.allocator.free(good);
    try r.expectReply(good, &.{"\"ok\":true"});
    try r.expectReply(good, &.{"\"ok\":true"});
    try r.client.send("{\"token\":\"nope\",\"cmd\":\"hello\"}\n");
    try r.frames(3);
    try std.testing.expect(std.mem.indexOf(u8, (try r.client.line()).?, "bad token") != null);
}

test "a client that leaves mid-command gets no stale reply for the next one" {
    const r = try Rig.create();
    defer r.destroy();
    const c = r.agent.control.?;
    try r.client.send("{\"id\":1,\"cmd\":\"wait_frames\",\"frames\":30}\n");
    try r.frames(5);
    try std.testing.expect(c.state == .step);
    r.client.close();
    r.client = try TestClient.connect(c.port);
    const hello = try std.fmt.allocPrint(std.testing.allocator, "{{\"id\":2,\"token\":\"{s}\",\"cmd\":\"hello\"}}\n", .{c.token});
    defer std.testing.allocator.free(hello);
    try r.client.send(hello);
    try r.frames(60);
    const reply = (try r.client.line()).?;
    try std.testing.expect(std.mem.indexOf(u8, reply, "\"id\":2,\"ok\":true") != null);
    try std.testing.expect(c.state == .idle);
}

test "an unauthenticated connection is dropped after a while" {
    const r = try Rig.create();
    defer r.destroy();
    const c = r.agent.control.?;
    c.dropClient();
    const idle = try TestClient.connect(c.port);
    defer idle.close();
    try r.frames(2);
    try std.testing.expect(c.client != net.invalid);
    c.auth_timeout_ns = 0;
    try r.frames(2);
    try std.testing.expect(c.client == net.invalid);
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
    const c = r.agent.control.?;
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
    const c = r.agent.control.?;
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
    r.client.close();
    r.client = try TestClient.connect(c.port);
    const hello = try std.fmt.allocPrint(std.testing.allocator, "{{\"token\":\"{s}\",\"cmd\":\"hello\"}}", .{c.token});
    defer std.testing.allocator.free(hello);
    try std.testing.expect(std.mem.indexOf(u8, try r.ask(hello), "\"ok\":true") != null);
}

test "without listening there is no control and no per-frame work" {
    var a: Agent = .{};
    defer a.deinit();
    try std.testing.expect(a.control == null);
    try std.testing.expect(!a.on);
    try std.testing.expectEqual(@as(usize, 0), a.pump().len);
}
