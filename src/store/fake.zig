//! Fake store and fake game server for development builds and tests. `FakeStore` plays the platform store (success,
//! cancel, pending then approve, failure, already owned, refund bookkeeping); `FakeServer` plays the game server's
//! validation route over the real wire format, with a ledger that makes validation idempotent and detects a token
//! replayed by another account. `Driver` wires both to a `Coordinator`. Never ship `.fake` to production: a real
//! server must reject platform `fake`.

const std = @import("std");
const types = @import("types.zig");

const Str = types.Str;

pub const FakeStore = struct {
    pub const Behavior = enum { success, cancel, pending_then_approve, fail, already_owned };

    pub const Result = struct {
        kind: types.StoreResult.Kind,
        origin: types.Origin = .purchase,
        product: types.ProductId = .{},
        txn: types.TransactionId = .{},
        payload: Str(96) = .{},
        error_kind: types.StoreErrorKind = .unknown,
        error_code: i32 = 0,

        pub fn view(self: *const Result) types.StoreResult {
            return .{
                .kind = self.kind,
                .origin = self.origin,
                .product_id = self.product.slice(),
                .transaction_id = self.txn.slice(),
                .payload = self.payload.slice(),
                .error_kind = self.error_kind,
                .error_code = self.error_code,
            };
        }
    };

    pub const Out = union(enum) {
        result: Result,
        finish_done: struct { txn: types.TransactionId, ok: bool },
        unfinished_done,
        restore_done,
    };

    const Entry = struct { used: bool = false, finished: bool = false, product: types.ProductId = .{}, txn: types.TransactionId = .{}, consumable: bool = false };
    const cap = 16;

    /// What the next purchase does.
    behavior: Behavior = .success,
    /// Like Play: `query_unfinished` also reports the held pending purchase (as a `.pending` result).
    query_lists_pending: bool = false,
    /// The next N finish commands fail (host error), to exercise finish retry.
    fail_finishes: u8 = 0,
    next_txn: u32 = 1,
    entries: [cap]Entry = @splat(.{}),
    /// A pending purchase waiting for `approve`.
    held: ?usize = null,
    out: [32]Out = undefined,
    out_head: usize = 0,
    out_len: usize = 0,

    fn emit(self: *FakeStore, o: Out) void {
        std.debug.assert(self.out_len < self.out.len);
        self.out[(self.out_head + self.out_len) % self.out.len] = o;
        self.out_len += 1;
    }

    pub fn nextOut(self: *FakeStore) ?Out {
        if (self.out_len == 0) return null;
        const o = self.out[self.out_head];
        self.out_head = (self.out_head + 1) % self.out.len;
        self.out_len -= 1;
        return o;
    }

    fn newEntry(self: *FakeStore, product: []const u8) usize {
        for (&self.entries, 0..) |*e, i| {
            if (e.used) continue;
            e.* = .{ .used = true };
            e.product.set(product) catch unreachable;
            var buf: [32]u8 = undefined;
            e.txn.set(std.fmt.bufPrint(&buf, "fake.{d}", .{self.next_txn}) catch unreachable) catch unreachable;
            self.next_txn += 1;
            return i;
        }
        @panic("fake store: too many transactions");
    }

    fn purchased(self: *FakeStore, i: usize, origin: types.Origin) Result {
        const e = &self.entries[i];
        var r: Result = .{ .kind = .purchased, .origin = origin, .product = e.product, .txn = e.txn };
        var buf: [96]u8 = undefined;
        r.payload.set(std.fmt.bufPrint(&buf, "fake-token:{s}", .{e.txn.slice()}) catch unreachable) catch unreachable;
        return r;
    }

    pub fn handle(self: *FakeStore, cmd: types.HostCommand) void {
        switch (cmd) {
            .launch_purchase => |c| {
                const product = c.product_id.slice();
                switch (self.behavior) {
                    .success => {
                        const i = self.newEntry(product);
                        self.emit(.{ .result = self.purchased(i, .purchase) });
                    },
                    .cancel => self.emit(.{ .result = .{ .kind = .cancelled, .product = c.product_id } }),
                    .fail => self.emit(.{ .result = .{ .kind = .failed, .product = c.product_id, .error_kind = .network, .error_code = 12 } }),
                    .already_owned => self.emit(.{ .result = .{ .kind = .failed, .product = c.product_id, .error_kind = .already_owned, .error_code = 7 } }),
                    .pending_then_approve => {
                        const i = self.newEntry(product);
                        self.held = i;
                        self.emit(.{ .result = .{ .kind = .pending, .product = c.product_id, .txn = self.entries[i].txn } });
                    },
                }
            },
            .finish => |c| {
                if (self.fail_finishes > 0) {
                    self.fail_finishes -= 1;
                    self.emit(.{ .finish_done = .{ .txn = c.transaction_id, .ok = false } });
                    return;
                }
                for (&self.entries) |*e| {
                    if (e.used and e.txn.eql(c.transaction_id.slice())) e.finished = true;
                }
                self.emit(.{ .finish_done = .{ .txn = c.transaction_id, .ok = true } });
            },
            .query_unfinished => {
                for (&self.entries, 0..) |*e, i| {
                    if (!e.used or e.finished) continue;
                    if (self.held == i) {
                        if (self.query_lists_pending) {
                            var r: Result = .{ .kind = .pending, .origin = .unfinished, .product = e.product, .txn = e.txn };
                            r.payload = .{};
                            self.emit(.{ .result = r });
                        }
                    } else self.emit(.{ .result = self.purchased(i, .unfinished) });
                }
                self.emit(.unfinished_done);
            },
            .restore_purchases => {
                for (&self.entries, 0..) |*e, i| {
                    if (e.used and e.finished and !e.consumable) self.emit(.{ .result = self.purchased(i, .restore) });
                }
                self.emit(.restore_done);
            },
        }
    }

    /// Approves the held pending purchase (the parent approved Ask to Buy).
    pub fn approve(self: *FakeStore) void {
        const i = self.held orelse return;
        self.held = null;
        self.emit(.{ .result = self.purchased(i, .store_update) });
    }

    /// The parent declined the held pending purchase.
    pub fn decline(self: *FakeStore) void {
        const i = self.held orelse return;
        self.held = null;
        self.emit(.{ .result = .{ .kind = .cancelled, .product = self.entries[i].product, .txn = self.entries[i].txn } });
        self.entries[i] = .{};
    }

    /// The held pending purchase disappears without a callback (an Ask to Buy request that expired).
    pub fn vanish(self: *FakeStore) void {
        const i = self.held orelse return;
        self.held = null;
        self.entries[i] = .{};
    }

    /// Replays a purchased transaction callback, as a flaky store does.
    pub fn redeliver(self: *FakeStore, txn: []const u8) void {
        for (&self.entries, 0..) |*e, i| {
            if (e.used and e.txn.eql(txn)) self.emit(.{ .result = self.purchased(i, .unfinished) });
        }
    }

    /// Marks a transaction refunded in the store. The game learns of it only from the server.
    pub fn markRefunded(self: *FakeStore, txn: []const u8) void {
        for (&self.entries) |*e| {
            if (e.used and e.txn.eql(txn)) e.used = false;
        }
    }
};

pub const ProductGrant = struct { product: []const u8, entitlement: []const u8, quantity: u32 = 1 };

pub const FakeServer = struct {
    pub const Mode = enum {
        /// Validate and grant.
        ok,
        /// Answer `invalid` with `reject_reason`.
        reject,
        /// Answer `retry`.
        retry_later,
        /// Transport failure (status 0).
        unreachable_net,
    };
    pub const Response = struct { status: u16, body: []const u8 };

    const Ledger = struct { used: bool = false, txn: types.TransactionId = .{}, account: u32 = 0, refunded: bool = false };

    mode: Mode = .ok,
    reject_reason: []const u8 = "bad_signature",
    /// The next N requests answer 503 before `mode` applies.
    fail_next: u32 = 0,
    grants: []const ProductGrant,
    /// The authenticated account of the next requests.
    account: u32 = 1,
    /// Demo only: grant receipts from any platform without verifying them, so a real store (Play license tester, App
    /// Store sandbox) can be tried with no game server. A real server verifies every receipt.
    accept_any_platform: bool = false,
    ledger: [32]Ledger = @splat(.{}),
    /// Requests answered, for assertions.
    served: u32 = 0,

    const Req = struct { v: u32 = 0, platform: []const u8 = "", product_id: []const u8 = "", transaction_id: []const u8 = "", kind: []const u8 = "" };

    pub fn respond(self: *FakeServer, request_body: []const u8, out: []u8) Response {
        self.served += 1;
        if (self.fail_next > 0) {
            self.fail_next -= 1;
            return .{ .status = 503, .body = "" };
        }
        switch (self.mode) {
            .unreachable_net => return .{ .status = 0, .body = "" },
            .retry_later => return .{ .status = 429, .body = print(out, "{{\"v\":1,\"status\":\"retry\",\"retry_after_ms\":1000}}", .{}) },
            .reject => return .{ .status = 200, .body = print(out, "{{\"v\":1,\"status\":\"invalid\",\"reason\":\"{s}\"}}", .{self.reject_reason}) },
            .ok => {},
        }
        var sbuf: [1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&sbuf);
        const req = std.json.parseFromSliceLeaky(Req, fba.allocator(), request_body, .{ .ignore_unknown_fields = true }) catch
            return .{ .status = 400, .body = print(out, "{{\"v\":1,\"status\":\"invalid\",\"reason\":\"malformed\"}}", .{}) };
        if (!self.accept_any_platform and !std.mem.eql(u8, req.platform, "fake")) return .{ .status = 400, .body = print(out, "{{\"v\":1,\"status\":\"invalid\",\"reason\":\"unsupported_platform\"}}", .{}) };
        var already = false;
        var slot: ?*Ledger = null;
        for (&self.ledger) |*l| {
            if (l.used and l.txn.eql(req.transaction_id)) slot = l;
        }
        if (slot) |l| {
            if (l.refunded) return .{ .status = 200, .body = print(out, "{{\"v\":1,\"status\":\"invalid\",\"reason\":\"refunded\"}}", .{}) };
            if (l.account != self.account) return .{ .status = 200, .body = print(out, "{{\"v\":1,\"status\":\"invalid\",\"reason\":\"token_replayed\"}}", .{}) };
            already = true;
        } else {
            for (&self.ledger) |*l| {
                if (l.used) continue;
                l.* = .{ .used = true, .account = self.account };
                l.txn.set(req.transaction_id) catch unreachable;
                break;
            }
        }
        var w = std.Io.Writer.fixed(out);
        w.print("{{\"v\":1,\"status\":\"valid\",\"transaction_id\":\"{s}\",\"product_id\":\"{s}\",\"grant_id\":\"g-{s}\",\"already_granted\":{},\"entitlements\":[", .{ req.transaction_id, req.product_id, req.transaction_id, already }) catch unreachable;
        var first = true;
        for (self.grants) |g| {
            if (!std.mem.eql(u8, g.product, req.product_id)) continue;
            w.print("{s}{{\"id\":\"{s}\",\"quantity\":{d}}}", .{ if (first) "" else ",", g.entitlement, g.quantity }) catch unreachable;
            first = false;
        }
        w.writeAll("]}") catch unreachable;
        return .{ .status = 200, .body = w.buffered() };
    }

    /// Records a refund and returns the revocation message the server would push to the game.
    pub fn refund(self: *FakeServer, txn: []const u8, out: []u8) ?[]const u8 {
        for (&self.ledger) |*l| {
            if (!(l.used and l.txn.eql(txn))) continue;
            l.refunded = true;
            return print(out, "{{\"v\":1,\"transaction_id\":\"{s}\",\"product_id\":\"\",\"reason\":\"refunded\",\"entitlement_ids\":[]}}", .{txn});
        }
        return null;
    }

    fn print(out: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
        return std.fmt.bufPrint(out, fmt, args) catch unreachable;
    }
};

/// Connects a `FakeStore` and `FakeServer` to a coordinator. `step` runs until nothing moves.
pub fn Driver(comptime Coord: type) type {
    return struct {
        const Self = @This();

        store: FakeStore = .{},
        server: FakeServer,

        pub fn step(self: *Self, c: *Coord, now: u64) !void {
            var req_buf: [20 * 1024]u8 = undefined;
            var resp_buf: [2048]u8 = undefined;
            var progressed = true;
            var guard: u32 = 0;
            while (progressed) {
                guard += 1;
                std.debug.assert(guard < 1000);
                progressed = false;
                while (c.nextCommand()) |cmd| {
                    self.store.handle(cmd);
                    progressed = true;
                }
                while (self.store.nextOut()) |o| {
                    progressed = true;
                    switch (o) {
                        .result => |*r| try c.onStoreResult(r.view(), now),
                        .finish_done => |f| c.onFinishResult(f.txn.slice(), f.ok, now),
                        .unfinished_done => c.onUnfinishedDone(true, now),
                        .restore_done => c.onRestoreDone(true, now),
                    }
                }
                while (try c.nextRequest(&req_buf, now)) |req| {
                    progressed = true;
                    const resp = self.server.respond(req.body.bytes(), &resp_buf);
                    c.onValidationResponse(req.id, resp.status, resp.body, now);
                }
            }
        }
    };
}
