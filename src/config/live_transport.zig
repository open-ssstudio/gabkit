//! LiveApply transport (development builds only): a loopback listener feeding `live_apply`.
//!
//! The listener runs two background tasks on the caller's `std.Io` (it needs `io.concurrent`): `serve` accepts a
//! tool connection and reads `\n`-terminated frames (at most `live_apply.max_frame` bytes) into a queue; `pump`
//! sends replies from an outbox. One connection at a time; a second tool waits in the kernel backlog.
//!
//! The listener never touches the registry. The owner (the game thread, which owns the single-threaded
//! `ConfigRegistry`) calls `poll` once per frame: it takes the queued frames, asks `Source` for each candidate
//! blob, runs `live_apply.apply`, and puts `ack\n` / `reject\t<reason>\n` in the outbox. `poll` only takes the
//! mutex for memory copies and never touches a socket, so a slow or stuck tool cannot stall the game thread;
//! when the outbox is full a reply is dropped (the tool sees a timeout). Transport-level rejects the registry
//! never sees: `malformed` (frame does not parse), `too_long` (no newline within 1024 bytes; the connection is
//! dropped after the reply is sent) and `busy` (queue full).
//!
//! If the accept loop dies of a non-transient error, `isRunning` turns false and `lastError` names the error.
//!
//! Binds 127.0.0.1 only. Never ship it in a release build: a loopback peer can replace config.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const foundation = @import("gk_foundation");
const registry = @import("registry.zig");
const live_apply = @import("live_apply.zig");

pub const queue_capacity = 16;
pub const outbox_capacity = 32;

/// Supplies candidate blob bytes by frame id. Returns null when the id has no candidate (replied as
/// `unknown_id`). The bytes only need to stay valid for the duration of the call.
pub const Source = struct {
    ctx: ?*anyopaque = null,
    fetch: *const fn (ctx: ?*anyopaque, id: []const u8) ?[]const u8,
};

const Pending = struct {
    conn: u32,
    len: u16,
    line: [live_apply.max_frame]u8,
};

const Outgoing = struct {
    conn: u32,
    len: u8,
    text: [40]u8,
};

/// How long closing a connection waits for its queued replies to reach the tool.
const drain_attempts = 5;
const drain_slice: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } };

pub const LiveListener = struct {
    gpa: std.mem.Allocator,
    io: Io,
    server: net.Server,
    port: u16,
    serve_future: ?Io.Future(void) = null,
    pump_future: ?Io.Future(void) = null,

    mutex: Io.Mutex = .init,
    out_ready: Io.Condition = .init, // outbox gained an entry
    out_done: Io.Condition = .init, // outbox emptied or a write finished
    // Guarded by `mutex`.
    conn: ?net.Stream = null,
    conn_id: u32 = 0,
    writing: bool = false, // `pump` is writing to `conn` outside the mutex
    running: bool = false,
    last_error: ?anyerror = null,
    head: u8 = 0,
    count: u8 = 0,
    queue: [queue_capacity]Pending = undefined,
    out_head: u8 = 0,
    out_count: u8 = 0,
    outbox: [outbox_capacity]Outgoing = undefined,

    pub const StartError = net.IpAddress.ListenError || Io.ConcurrentError || error{OutOfMemory};

    /// Binds 127.0.0.1:`port` (0 picks a free port; see `boundPort`) and starts the tasks. `io` must support
    /// concurrency (`std.Io.Threaded` does). Destroy with `deinit`.
    pub fn start(gpa: std.mem.Allocator, io: Io, port: u16) StartError!*LiveListener {
        const self = try gpa.create(LiveListener);
        errdefer gpa.destroy(self);
        const addr: net.IpAddress = .{ .ip4 = .loopback(port) };
        const server = try addr.listen(io, .{ .reuse_address = true });
        self.* = .{ .gpa = gpa, .io = io, .server = server, .port = server.socket.address.getPort(), .running = true };
        errdefer self.server.deinit(io);
        self.pump_future = try io.concurrent(pump, .{self});
        errdefer if (self.pump_future) |*f| {
            _ = f.cancel(io);
        };
        self.serve_future = try io.concurrent(serve, .{self});
        return self;
    }

    /// Cancels both tasks (`error.Canceled` inside), closes the sockets and frees the listener.
    pub fn deinit(self: *LiveListener) void {
        if (self.serve_future) |*f| _ = f.cancel(self.io);
        self.serve_future = null;
        if (self.pump_future) |*f| _ = f.cancel(self.io);
        self.pump_future = null;
        self.closeConn(false);
        self.server.deinit(self.io);
        self.gpa.destroy(self);
    }

    pub fn boundPort(self: *const LiveListener) u16 {
        return self.port;
    }

    /// False once the accept loop has exited on a non-transient error (see `lastError`).
    pub fn isRunning(self: *LiveListener) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.running;
    }

    /// The error that stopped the accept loop, or null while it is healthy or after a clean cancel.
    pub fn lastError(self: *LiveListener) ?anyerror {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.last_error;
    }

    /// Owner thread, once per frame. Handles every queued frame and returns how many it answered.
    pub fn poll(self: *LiveListener, reg: *registry.ConfigRegistry, source: Source, detail: *foundation.ErrorDetail) usize {
        var handled: usize = 0;
        while (self.take()) |item| {
            handled += 1;
            var buf: [64]u8 = undefined;
            const frame = live_apply.parseFrame(item.line[0..item.len]) catch {
                self.reply(item.conn, "reject\tmalformed\n");
                continue;
            };
            const decision: live_apply.Decision = if (source.fetch(source.ctx, frame.id)) |bytes|
                live_apply.apply(reg, frame, bytes, detail)
            else
                .{ .reject = .unknown_id };
            const text = live_apply.encodeReply(&buf, decision) catch unreachable; // 64 bytes always fit
            self.reply(item.conn, text);
        }
        return handled;
    }

    fn take(self: *LiveListener) ?Pending {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.count == 0) return null;
        const item = self.queue[self.head];
        self.head = (self.head + 1) % queue_capacity;
        self.count -= 1;
        return item;
    }

    /// Queues a reply for connection `conn_id`; `pump` sends it unless the tool has left by then.
    fn reply(self: *LiveListener, conn_id: u32, text: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.pushLocked(conn_id, text);
    }

    fn pushLocked(self: *LiveListener, conn_id: u32, text: []const u8) void {
        if (self.out_count == outbox_capacity) return; // dropped: the tool is not reading
        const slot = &self.outbox[(self.out_head + self.out_count) % outbox_capacity];
        std.debug.assert(text.len <= slot.text.len);
        slot.conn = conn_id;
        slot.len = @intCast(text.len);
        @memcpy(slot.text[0..text.len], text);
        self.out_count += 1;
        self.out_ready.signal(self.io);
    }

    /// Sends the outbox to the current connection, one reply at a time, with the mutex released around the
    /// socket write. Returns on cancellation.
    fn pump(self: *LiveListener) void {
        const io = self.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (true) {
            while (self.out_count == 0) self.out_ready.wait(io, &self.mutex) catch return;
            const item = self.outbox[self.out_head];
            self.out_head = (self.out_head + 1) % outbox_capacity;
            self.out_count -= 1;
            const stream = self.conn orelse {
                self.out_done.broadcast(io);
                continue;
            };
            if (self.conn_id != item.conn) {
                self.out_done.broadcast(io);
                continue;
            }
            self.writing = true;
            self.mutex.unlock(io);
            var buf: [64]u8 = undefined;
            var w = stream.writer(io, &buf);
            if (w.interface.writeAll(item.text[0..item.len])) |_| {
                w.interface.flush() catch {};
            } else |_| {}
            const canceled = if (w.err) |e| e == error.Canceled else false;
            self.mutex.lockUncancelable(io);
            self.writing = false;
            self.out_done.broadcast(io);
            if (canceled) return;
        }
    }

    /// Closes the current connection. `drain` first gives queued replies a bounded time to reach the tool.
    /// The socket is shut down before closing so a blocked `pump` write fails and `pump` is never mid-write
    /// on a closed handle.
    fn closeConn(self: *LiveListener, drain: bool) void {
        const io = self.io;
        // `shutdown` and the drain wait are cancelation points. Swallowing a delivered `error.Canceled` here
        // would leave `Future.cancel` waiting forever, so block cancelation: the request stays pending and
        // the caller's next cancelation point (accept, read) still observes it.
        const prev = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev);
        self.mutex.lockUncancelable(io);
        if (drain) {
            var attempts: usize = 0;
            while (self.conn != null and (self.out_count > 0 or self.writing) and attempts < drain_attempts) : (attempts += 1) {
                self.out_done.waitTimeout(io, &self.mutex, drain_slice) catch {};
            }
        }
        const stream = self.conn;
        self.conn = null;
        if (stream) |s| s.shutdown(io, .both) catch {};
        while (self.writing) self.out_done.waitUncancelable(io, &self.mutex);
        self.mutex.unlock(io);
        if (stream) |s| s.close(io);
    }

    fn enqueue(self: *LiveListener, conn_id: u32, line: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.count == queue_capacity) {
            self.pushLocked(conn_id, "reject\tbusy\n");
            return;
        }
        const slot = &self.queue[(self.head + self.count) % queue_capacity];
        slot.conn = conn_id;
        slot.len = @intCast(line.len);
        @memcpy(slot.line[0..line.len], line);
        self.count += 1;
    }

    /// The accept task. Returns on cancellation or when the listening socket fails for good, recording why.
    fn serve(self: *LiveListener) void {
        const io = self.io;
        while (true) {
            const stream = self.server.accept(io) catch |e| switch (e) {
                error.ConnectionAborted, error.WouldBlock => continue,
                error.Canceled => return self.stopped(null),
                else => return self.stopped(e), // SocketNotListening, resource exhaustion, ...
            };
            self.mutex.lockUncancelable(io);
            self.conn_id +%= 1;
            const id = self.conn_id;
            self.conn = stream;
            self.mutex.unlock(io);

            const end = self.readFrames(stream, id);
            self.closeConn(end == .too_long);
            if (end == .canceled) return self.stopped(null);
        }
    }

    fn stopped(self: *LiveListener, err: ?anyerror) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.running = false;
        self.last_error = err;
    }

    const ReadEnd = enum { left, too_long, canceled };

    /// Reads frames until the peer leaves or a frame is too long.
    fn readFrames(self: *LiveListener, stream: net.Stream, id: u32) ReadEnd {
        var buf: [live_apply.max_frame]u8 = undefined;
        var r = stream.reader(self.io, &buf);
        while (true) {
            const line = r.interface.takeDelimiterInclusive('\n') catch |e| switch (e) {
                error.EndOfStream => return .left,
                error.StreamTooLong => {
                    self.reply(id, "reject\ttoo_long\n");
                    return .too_long;
                },
                error.ReadFailed => return if (r.err) |re| (if (re == error.Canceled) .canceled else .left) else .left,
            };
            self.enqueue(id, line);
        }
    }
};

// ---------------------------------------------------------------------------------------------------------

const testing = std.testing;
const bake = @import("bake.zig");

const Item = struct {
    pub const key = .code;
    pub const table_name = "items";
    code: u32,
    cost: u32,
};

const Fixture = struct {
    candidate: []const u8,

    fn fetch(ctx: ?*anyopaque, id: []const u8) ?[]const u8 {
        const self: *Fixture = @ptrCast(@alignCast(ctx.?));
        return if (std.mem.eql(u8, id, "items")) self.candidate else null;
    }

    fn source(self: *Fixture) Source {
        return .{ .ctx = self, .fetch = fetch };
    }
};

/// Polls until `want` frames were answered (the frame crosses a real socket, so it arrives asynchronously).
fn pollUntil(l: *LiveListener, reg: *registry.ConfigRegistry, src: Source, want: usize) !void {
    var d: foundation.ErrorDetail = .{};
    var total: usize = 0;
    var tries: usize = 0;
    while (total < want) : (tries += 1) {
        if (tries > 2000) return error.Timeout;
        total += l.poll(reg, src, &d);
        if (total < want) try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
}

fn sendFrame(client: net.Stream, line: []const u8) !void {
    var wbuf: [64]u8 = undefined;
    var w = client.writer(testing.io, &wbuf);
    try w.interface.writeAll(line);
    try w.interface.flush();
}

fn readReply(client: net.Stream, buf: []u8) ![]const u8 {
    var r = client.reader(testing.io, buf);
    return r.interface.takeDelimiterInclusive('\n');
}

test "live transport: frame over loopback reloads the registry and the client reads ack" {
    const a = testing.allocator;
    var d: foundation.ErrorDetail = .{};
    const v1 = try bake.bake(Item, a, "[{\"code\":1,\"cost\":5}]", &d);
    defer a.free(v1);
    const v2 = try bake.bake(Item, a, "[{\"code\":1,\"cost\":9}]", &d);
    defer a.free(v2);

    var reg = registry.ConfigRegistry.init(a);
    defer reg.deinit();
    try reg.register(Item, v1, &d);

    var fx: Fixture = .{ .candidate = v2 };
    const l = try LiveListener.start(a, testing.io, 0);
    defer l.deinit();
    try testing.expect(l.boundPort() != 0);

    const addr: net.IpAddress = .{ .ip4 = .loopback(l.boundPort()) };
    const client = try addr.connect(testing.io, .{ .mode = .stream });
    defer client.close(testing.io);

    var fbuf: [128]u8 = undefined;
    try sendFrame(client, try live_apply.encodeFrame(&fbuf, "items", live_apply.hashBytes(v2)));
    try pollUntil(l, &reg, fx.source(), 1);
    var rbuf: [64]u8 = undefined;
    try testing.expectEqualStrings("ack\n", try readReply(client, &rbuf));
    try testing.expectEqual(@as(u32, 9), reg.get(Item).?.row(0).cost);
    try testing.expectEqual(@as(?u32, 1), reg.generation("items"));
}

test "live transport: rejects reach the client and leave the registry alone" {
    const a = testing.allocator;
    var d: foundation.ErrorDetail = .{};
    const v1 = try bake.bake(Item, a, "[{\"code\":1,\"cost\":5}]", &d);
    defer a.free(v1);
    const v2 = try bake.bake(Item, a, "[{\"code\":1,\"cost\":9}]", &d);
    defer a.free(v2);

    var reg = registry.ConfigRegistry.init(a);
    defer reg.deinit();
    try reg.register(Item, v1, &d);

    var fx: Fixture = .{ .candidate = v2 };
    const l = try LiveListener.start(a, testing.io, 0);
    defer l.deinit();
    const addr: net.IpAddress = .{ .ip4 = .loopback(l.boundPort()) };
    const client = try addr.connect(testing.io, .{ .mode = .stream });
    defer client.close(testing.io);

    var fbuf: [128]u8 = undefined;
    var rbuf: [64]u8 = undefined;
    var r = client.reader(testing.io, &rbuf);

    // hash of the wrong bytes
    try sendFrame(client, try live_apply.encodeFrame(&fbuf, "items", live_apply.hashBytes(v1)));
    try pollUntil(l, &reg, fx.source(), 1);
    try testing.expectEqualStrings("reject\thash_mismatch\n", try r.interface.takeDelimiterInclusive('\n'));

    // unknown id
    try sendFrame(client, try live_apply.encodeFrame(&fbuf, "nope", live_apply.hashBytes(v2)));
    try pollUntil(l, &reg, fx.source(), 1);
    try testing.expectEqualStrings("reject\tunknown_id\n", try r.interface.takeDelimiterInclusive('\n'));

    // garbage line
    try sendFrame(client, "not a frame\n");
    try pollUntil(l, &reg, fx.source(), 1);
    try testing.expectEqualStrings("reject\tmalformed\n", try r.interface.takeDelimiterInclusive('\n'));

    // suspended registry
    reg.suspendReloads();
    try sendFrame(client, try live_apply.encodeFrame(&fbuf, "items", live_apply.hashBytes(v2)));
    try pollUntil(l, &reg, fx.source(), 1);
    try testing.expectEqualStrings("reject\tsuspended\n", try r.interface.takeDelimiterInclusive('\n'));
    reg.resumeReloads();

    try testing.expectEqual(@as(u32, 5), reg.get(Item).?.row(0).cost);
}

test "live transport: oversized frame is refused, next tool can connect, shutdown is clean" {
    const a = testing.allocator;
    var reg = registry.ConfigRegistry.init(a);
    defer reg.deinit();
    var fx: Fixture = .{ .candidate = &.{} };

    const l = try LiveListener.start(a, testing.io, 0);
    try testing.expect(l.isRunning());
    try testing.expectEqual(@as(?anyerror, null), l.lastError());
    const addr: net.IpAddress = .{ .ip4 = .loopback(l.boundPort()) };
    {
        const client = try addr.connect(testing.io, .{ .mode = .stream });
        defer client.close(testing.io);
        const big: [live_apply.max_frame + 8]u8 = @splat('a');
        try sendFrame(client, &big);
        var rbuf: [64]u8 = undefined;
        try testing.expectEqualStrings("reject\ttoo_long\n", try readReply(client, &rbuf));
    }
    // the dropped connection frees the listener for another tool
    {
        const client = try addr.connect(testing.io, .{ .mode = .stream });
        defer client.close(testing.io);
        try sendFrame(client, "x\n");
        try pollUntil(l, &reg, fx.source(), 1);
        var rbuf: [64]u8 = undefined;
        try testing.expectEqualStrings("reject\tmalformed\n", try readReply(client, &rbuf));
    }
    // deinit while the task is blocked in accept: Future.cancel must return
    l.deinit();
}

test "live transport: a tool that vanishes with replies pending does not stall poll or the listener" {
    const a = testing.allocator;
    var d: foundation.ErrorDetail = .{};
    var reg = registry.ConfigRegistry.init(a);
    defer reg.deinit();
    var fx: Fixture = .{ .candidate = &.{} };
    const l = try LiveListener.start(a, testing.io, 0);
    defer l.deinit();
    const addr: net.IpAddress = .{ .ip4 = .loopback(l.boundPort()) };
    {
        const client = try addr.connect(testing.io, .{ .mode = .stream });
        defer client.close(testing.io);
        for (0..8) |_| try sendFrame(client, "x\n");
        // Wait until all eight frames are queued, then leave without reading any reply.
        var seen: usize = 0;
        var tries: usize = 0;
        while (seen < 8) : (tries += 1) {
            if (tries > 2000) return error.Timeout;
            seen += l.poll(&reg, fx.source(), &d);
            if (seen < 8) try testing.io.sleep(.fromMilliseconds(5), .awake);
        }
    }
    // The next tool connects and is served normally.
    const client = try addr.connect(testing.io, .{ .mode = .stream });
    defer client.close(testing.io);
    try sendFrame(client, "y\n");
    try pollUntil(l, &reg, fx.source(), 1);
    var rbuf: [64]u8 = undefined;
    try testing.expectEqualStrings("reject\tmalformed\n", try readReply(client, &rbuf));
    try testing.expect(l.isRunning());
}
