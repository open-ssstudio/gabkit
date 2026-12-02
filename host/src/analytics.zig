//! Typed analytics events (docs/analytics.md). The game declares a `gk_analytics.Catalog`, keeps one `Analytics(C)` in
//! a heap or global value, logs on the game thread and calls `pump` once a frame (`engine.analytics` does it for
//! engine games). `log` encodes into a fixed queue and never allocates; `pump` hands the whole batch to the sinks.
//!
//! Sinks: the platform default first, then the game's (`Options.sinks`). The default is Firebase on Android with the
//! firebase glue (`host.firebase`), the `log` sink in desktop debug and agent-control builds (one log line per event,
//! the last 64 kept for `gk-ctl query analytics`), and none everywhere else.
const std = @import("std");
const builtin = @import("builtin");
const host_options = @import("host_options");
const gk = @import("gk_analytics");
const gk_store = @import("gk_store");
const firebase = @import("firebase.zig");

pub const Catalog = gk.Catalog;
pub const Stats = gk.Stats;
pub const Param = gk.Param;
pub const Value = gk.Value;

/// Gets each non-empty batch on the game thread; it must copy what it keeps.
pub const Sink = struct {
    ctx: ?*anyopaque = null,
    send: *const fn (ctx: ?*anyopaque, batch: []const u8) void,
};

pub const max_sinks = 4;

pub const Platform = enum { firebase, log, none };

/// The platform default sink of this build.
pub const platform: Platform = if (firebase.enabled)
    .firebase
else if (!builtin.abi.isAndroid() and builtin.os.tag != .ios and (builtin.mode == .debug or host_options.agent_control))
    .log
else
    .none;

pub const Options = struct {
    /// Added after the platform default.
    sinks: []const Sink = &.{},
    /// Off: only `sinks` get batches (tests use it with a `Recorder`).
    platform_sink: bool = true,
};

/// `Analytics(C)` with an 8 KiB queue, sized never to fill at a few events a minute.
pub fn Analytics(comptime C: type) type {
    return AnalyticsSized(C, gk.default_bytes);
}

pub fn AnalyticsSized(comptime C: type, comptime queue_bytes: usize) type {
    return struct {
        const Self = @This();
        pub const Name = C.Name;

        queue: gk.Queue(queue_bytes) = .{},
        sinks: [max_sinks]Sink = undefined,
        sink_count: u8 = 0,
        owner: std.Thread.Id = undefined,
        warned_full: bool = false,

        /// No allocation. Init in place: `active()` points at this value until `deinit`, so it must not move.
        pub fn init(self: *Self, options: Options) void {
            self.* = .{};
            self.owner = std.Thread.getCurrentId();
            if (options.platform_sink) switch (platform) {
                .firebase => self.addSink(.{ .send = firebaseSend }),
                .log => self.addSink(.{ .send = logSend }),
                .none => {},
            };
            for (options.sinks) |s| self.addSink(s);
            active = .{ .ctx = self, .pump = pumpErased, .stats = statsErased };
        }

        pub fn deinit(self: *Self) void {
            if (active) |a| if (a.ctx == @as(*anyopaque, self)) {
                self.pump(0);
                active = null;
            };
        }

        fn addSink(self: *Self, s: Sink) void {
            std.debug.assert(self.sink_count < max_sinks);
            if (self.sink_count == max_sinks) return;
            self.sinks[self.sink_count] = s;
            self.sink_count += 1;
        }

        fn checkThread(self: *const Self) void {
            if (builtin.mode == .debug) std.debug.assert(std.Thread.getCurrentId() == self.owner);
        }

        fn noteFull(self: *Self, dropped_before: u64) void {
            if (builtin.mode == .debug and !self.warned_full and self.queue.stats.dropped != dropped_before) {
                self.warned_full = true;
                std.log.scoped(.gk_analytics).warn("queue full: events dropped until the next pump", .{});
            }
        }

        /// Logs a catalog event. Every name and limit was checked at compile time.
        pub fn log(self: *Self, comptime event: C.Name, params: C.Params(event)) void {
            self.checkThread();
            const before = self.queue.stats.dropped;
            C.encode(&self.queue, event, params);
            self.noteFull(before);
        }

        /// Logs an event named at run time (data-driven names). Checks the same limits as the catalog.
        pub fn logDynamic(self: *Self, name: []const u8, params: []const Param) error{ InvalidName, TooManyParams }!void {
            self.checkThread();
            const before = self.queue.stats.dropped;
            try self.queue.eventDynamic(name, params);
            self.noteFull(before);
        }

        /// The opaque account id (never an email or a name); null clears. Over 256 characters it is refused and logged.
        pub fn setUserId(self: *Self, id: ?[]const u8) void {
            self.checkThread();
            self.queue.userId(id) catch std.log.scoped(.gk_analytics).warn("user id refused: over 256 characters", .{});
        }

        /// A user property (null clears); the value is cut to 36 characters.
        pub fn setUserProperty(self: *Self, comptime name: []const u8, value: ?[]const u8) void {
            comptime if (gk.limits.problem(name, .user_property)) |why| @compileError("gk_analytics: user property `" ++ name ++ "` is " ++ why);
            self.checkThread();
            self.queue.userProperty(name, value) catch unreachable;
        }

        /// Sends the queued records to every sink in one batch and empties the queue. Game thread, once a frame; an
        /// empty queue costs one branch.
        pub fn pump(self: *Self, now_ms: u64) void {
            _ = now_ms;
            if (self.queue.len == 0) return;
            self.checkThread();
            const batch = self.queue.bytes();
            for (self.sinks[0..self.sink_count]) |s| s.send(s.ctx, batch);
            self.queue.clear();
            self.warned_full = false;
        }

        pub fn stats(self: *const Self) Stats {
            return self.queue.stats;
        }

        fn pumpErased(ctx: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.pump(0);
        }

        fn statsErased(ctx: *anyopaque) Stats {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.stats();
        }
    };
}

/// The live `Analytics` value, for `engine.analytics`, the agent query and `host.firebase` (which flushes it before a
/// consent change so the order of records holds). One per process.
pub const Active = struct {
    ctx: *anyopaque,
    pump: *const fn (*anyopaque) void,
    stats: *const fn (*anyopaque) Stats,
};
pub var active: ?Active = null;

/// Pumps the live `Analytics`, if any.
pub fn pumpActive() void {
    if (active) |a| a.pump(a.ctx);
}

fn firebaseSend(_: ?*anyopaque, batch: []const u8) void {
    firebase.send(batch);
}

/// The `log` sink's memory: the last 64 events as text, for `gk-ctl query analytics`.
pub const log_keep = 64;
const log_line_bytes = 200;
var log_lines: [log_keep][log_line_bytes]u8 = undefined;
var log_lens: [log_keep]u8 = @splat(0);
var log_next: usize = 0;
var log_total: u64 = 0;

fn logSend(_: ?*anyopaque, batch: []const u8) void {
    var reader = gk.Reader.init(batch);
    while (reader.next()) |rec| {
        const slot = &log_lines[log_next];
        var w: std.Io.Writer = .fixed(slot);
        gk.formatRecord(rec, &w) catch {};
        const line = w.buffered();
        log_lens[log_next] = @intCast(line.len);
        log_next = (log_next + 1) % log_keep;
        log_total += 1;
        std.log.scoped(.gk_analytics).info("{s}", .{line});
    }
}

/// The recent log-sink lines, oldest first. `out` holds `log_keep` slices.
pub fn recent(out: *[log_keep][]const u8) [][]const u8 {
    var n: usize = 0;
    const count: usize = @intCast(@min(log_total, log_keep));
    const start = (log_next + log_keep - count) % log_keep;
    for (0..count) |i| {
        const at = (start + i) % log_keep;
        out[n] = log_lines[at][0..log_lens[at]];
        n += 1;
    }
    return out[0..n];
}

/// The `analytics` agent query: `{"platform":"log","stats":{...},"recent":["level_end level=12 ...", ...]}`.
pub fn query(_: ?*anyopaque, w: *std.Io.Writer) !void {
    const Json = @import("agent/protocol.zig").Json;
    try w.print("{{\"platform\":\"{s}\"", .{@tagName(platform)});
    if (active) |a| {
        const s = a.stats(a.ctx);
        try w.print(",\"stats\":{{\"logged\":{d},\"sent\":{d},\"dropped\":{d},\"truncated\":{d},\"refused\":{d}}}", .{ s.logged, s.sent, s.dropped, s.truncated, s.refused });
    }
    try w.writeAll(",\"recent\":[");
    var buf: [log_keep][]const u8 = undefined;
    for (recent(&buf), 0..) |line, i| {
        if (i != 0) try w.writeAll(",");
        try w.print("{f}", .{Json{ .s = line }});
    }
    try w.writeAll("]}");
}

/// Collects every batch, for tests and tools. Keep it in a heap or global value.
pub fn Recorder(comptime cap: usize) type {
    return struct {
        const Self = @This();
        buf: [cap]u8 = undefined,
        len: usize = 0,
        batches: u32 = 0,
        overflow: bool = false,

        pub fn sink(self: *Self) Sink {
            return .{ .ctx = self, .send = send };
        }

        pub fn bytes(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }

        pub fn reset(self: *Self) void {
            self.len = 0;
            self.batches = 0;
            self.overflow = false;
        }

        fn send(ctx: ?*anyopaque, batch: []const u8) void {
            const self: *Self = @ptrCast(@alignCast(ctx.?));
            self.batches += 1;
            const sep: usize = if (self.len == 0) 0 else 1;
            if (self.len + sep + batch.len > cap) {
                self.overflow = true;
                return;
            }
            if (sep == 1) {
                self.buf[self.len] = gk.record_sep;
                self.len += 1;
            }
            @memcpy(self.buf[self.len..][0..batch.len], batch);
            self.len += batch.len;
        }
    };
}

/// Store funnel events (no revenue: Firebase collects Play purchases itself, and a `purchase` event would count the
/// revenue twice). Call `store.funnel(&an, event)` from the game's store event loop if the game wants the funnel.
pub const store = struct {
    pub const events = .{
        .gk_purchase_start = struct { product: []const u8 },
        .gk_purchase_cancel = struct { product: []const u8 },
        .gk_purchase_fail = struct { product: []const u8, error_kind: []const u8 },
        .gk_purchase_grant = struct { product: []const u8, restored: bool },
    };

    /// Logs the funnel event for a `gk_store` event, if it has one. `an` is any `Analytics(C)`.
    pub fn funnel(an: anytype, event: gk_store.Event) void {
        switch (event) {
            .started => |e| logFunnel(an, "gk_purchase_start", &.{.{ .name = "product", .value = .{ .text = e.product.slice() } }}),
            .cancelled => |e| logFunnel(an, "gk_purchase_cancel", &.{.{ .name = "product", .value = .{ .text = e.product.slice() } }}),
            .failed => |e| logFunnel(an, "gk_purchase_fail", &.{
                .{ .name = "product", .value = .{ .text = e.product.slice() } },
                .{ .name = "error_kind", .value = .{ .text = @tagName(e.error_kind) } },
            }),
            .granted => |e| if (!e.already_granted) logFunnel(an, "gk_purchase_grant", &.{
                .{ .name = "product", .value = .{ .text = e.product.slice() } },
                .{ .name = "restored", .value = .{ .int = @intFromBool(e.origin != .purchase) } },
            }),
            else => {},
        }
    }

    fn logFunnel(an: anytype, name: []const u8, params: []const Param) void {
        // The names and params are GabKit's own and valid: the call cannot fail.
        an.logDynamic(name, params) catch unreachable;
    }
};

comptime {
    // GabKit's own events obey the catalog rules too.
    _ = Catalog(store.events);
}

const testing = std.testing;

const TestEvents = Catalog(.{
    .level_start = struct { level: u32 },
    .level_end = struct { level: u32, result: enum { win, lose }, seconds: f32 },
});

test "analytics pump sends one batch, empties the queue and skips an empty queue" {
    const rec = try testing.allocator.create(Recorder(4096));
    defer testing.allocator.destroy(rec);
    rec.* = .{};
    const an = try testing.allocator.create(Analytics(TestEvents));
    defer testing.allocator.destroy(an);
    an.init(.{ .platform_sink = false, .sinks = &.{rec.sink()} });
    defer an.deinit();
    an.pump(0);
    try testing.expectEqual(0, rec.batches);
    an.log(.level_start, .{ .level = 3 });
    an.log(.level_end, .{ .level = 3, .result = .win, .seconds = 12.5 });
    an.setUserProperty("gk_test", "yes");
    an.pump(16);
    try testing.expectEqual(1, rec.batches);
    try testing.expectEqualStrings("e\x1flevel_start\x1fi\x1flevel\x1f3\x1ee\x1flevel_end\x1fi\x1flevel\x1f3\x1fs\x1fresult\x1fwin\x1fd\x1fseconds\x1f12.5\x1ep\x1fgk_test\x1fyes", rec.bytes());
    try testing.expectEqual(0, an.queue.len);
    try testing.expectEqual(3, an.stats().sent);
    an.pump(32);
    try testing.expectEqual(1, rec.batches);
    // pumpActive reaches the live instance.
    an.log(.level_start, .{ .level = 4 });
    pumpActive();
    try testing.expectEqual(2, rec.batches);
}

test "analytics logs and pumps every frame without overflow" {
    const rec = try testing.allocator.create(Recorder(1 << 16));
    defer testing.allocator.destroy(rec);
    rec.* = .{};
    const an = try testing.allocator.create(Analytics(TestEvents));
    defer testing.allocator.destroy(an);
    an.init(.{ .platform_sink = false, .sinks = &.{rec.sink()} });
    defer an.deinit();
    // `log` and `pump` take no allocator: the queue is inline. The counted-frame proof is the engine test.
    for (0..100) |i| {
        an.log(.level_end, .{ .level = @intCast(i), .result = .lose, .seconds = 1 });
        an.pump(@intCast(i));
    }
    try testing.expectEqual(100, rec.batches);
    try testing.expect(!rec.overflow);
}

test "store funnel maps gk_store events without revenue" {
    const rec = try testing.allocator.create(Recorder(4096));
    defer testing.allocator.destroy(rec);
    rec.* = .{};
    const an = try testing.allocator.create(Analytics(TestEvents));
    defer testing.allocator.destroy(an);
    an.init(.{ .platform_sink = false, .sinks = &.{rec.sink()} });
    defer an.deinit();
    var product: gk_store.types.ProductId = .{};
    product.set("gems_100") catch unreachable;
    store.funnel(an, .{ .started = .{ .product = product } });
    store.funnel(an, .{ .cancelled = .{ .product = product } });
    an.pump(0);
    try testing.expectEqualStrings("e\x1fgk_purchase_start\x1fs\x1fproduct\x1fgems_100\x1ee\x1fgk_purchase_cancel\x1fs\x1fproduct\x1fgems_100", rec.bytes());
}

test "log sink keeps the recent lines for the agent query" {
    logSend(null, "e\x1flevel_start\x1fi\x1flevel\x1f7\x1eu\x1facc");
    var buf: [log_keep][]const u8 = undefined;
    const lines = recent(&buf);
    try testing.expect(lines.len >= 2);
    try testing.expectEqualStrings("level_start level=7", lines[lines.len - 2]);
    try testing.expectEqualStrings("user_id=acc", lines[lines.len - 1]);
}
