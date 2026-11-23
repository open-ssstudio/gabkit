//! The IAP order coordinator. A state machine with no I/O: the host's store glue and the network layer feed it
//! events, and it hands back commands, validation requests and game events. See docs/store.md.
//!
//! Invariant: the client never grants an entitlement. A purchase goes store result, server validation, finish
//! (consume or acknowledge), then a `granted` event carrying what the server reported.

const std = @import("std");
const types = @import("types.zig");
const wire = @import("wire.zig");

const Str = types.Str;
const OrderState = types.OrderState;

pub const Error = error{
    UnknownProduct,
    /// The product already has an open order.
    ProductBusy,
    /// No free order slot. The store keeps the transaction unfinished; it comes back at the next query.
    OrderTableFull,
    /// A store result is missing a field, has an oversized or non-printable id, or a payload the table cannot hold.
    InvalidResult,
    PayloadTooLarge,
    BufferTooSmall,
};

pub const LoadError = error{ Truncated, BadMagic, UnsupportedVersion, Corrupt, OrderTableFull };

pub const Stats = struct {
    /// Store callbacks for a transaction already past validation (ignored).
    duplicates: u32 = 0,
    /// Responses and finish results nobody was waiting for (ignored).
    stale: u32 = 0,
    /// Non-critical events dropped because the event queue was full.
    dropped_events: u32 = 0,
};

pub const save_magic = "GKSO";
pub const save_version: u16 = 1;

fn Ring(comptime T: type, comptime n: usize) type {
    return struct {
        buf: [n]T = undefined,
        head: usize = 0,
        len: usize = 0,

        fn push(self: *@This(), item: T) bool {
            if (self.len == n) return false;
            self.buf[(self.head + self.len) % n] = item;
            self.len += 1;
            return true;
        }

        fn pop(self: *@This()) ?T {
            if (self.len == 0) return null;
            const item = self.buf[self.head];
            self.head = (self.head + 1) % n;
            self.len -= 1;
            return item;
        }
    };
}

fn printableId(s: []const u8) bool {
    for (s) |c| if (c < 0x21 or c > 0x7e) return false;
    return true;
}

fn coarseOf(state: OrderState, was_deferred: bool) u8 {
    return switch (state) {
        .free, .launch_ready, .launching => 0,
        .deferred => 1,
        .recovered => if (was_deferred) 1 else 2,
        else => 2,
    };
}

pub fn Coordinator(comptime opts: types.Options) type {
    return struct {
        const Self = @This();

        const StallStage = enum(u8) { validate, finish };

        const Order = struct {
            state: OrderState = .free,
            origin: types.Origin = .purchase,
            kind: types.ProductKind = .consumable,
            rejected: bool = false,
            reject_reason: types.InvalidReason = .unknown,
            was_deferred: bool = false,
            stall_stage: StallStage = .validate,
            finish_mode: types.FinishMode = .acknowledge,
            attempts: u8 = 0,
            retry_at: u64 = 0,
            sent_at: u64 = 0,
            request_id: u32 = 0,
            product: types.ProductId = .{},
            txn: types.TransactionId = .{},
            account_token: Str(64) = .{},
            payload: Str(opts.payload_bytes) = .{},
            grant_id: Str(types.max_grant_id) = .{},
            already_granted: bool = false,
            grants: types.GrantList = .{},
        };

        /// Longest save blob: the header, then per order four length/flag bytes and the two ids.
        pub const max_save_bytes = 8 + opts.max_orders * (4 + types.max_product_id + types.max_transaction_id) + 4;

        config: types.Config,
        products: []const types.Product,
        orders: [opts.max_orders]Order = @splat(.{}),
        commands: Ring(types.HostCommand, opts.max_commands) = .{},
        events: Ring(types.Event, opts.max_events) = .{},
        scratch: [opts.scratch_bytes]u8 = undefined,
        next_request_id: u32 = 1,
        dirty: bool = false,
        unfinished_pending: bool = false,
        restore_active: bool = false,
        restore_done: ?bool = null,
        restore_count: u16 = 0,
        stats: Stats = .{},

        /// `products` is borrowed: keep it alive as long as the coordinator.
        pub fn init(config: types.Config, products: []const types.Product) Self {
            return .{ .config = config, .products = products };
        }

        // ---- inputs ---------------------------------------------------------------------------------------

        /// Call once after `load` (or on a fresh install): asks the host for the store's unfinished transactions.
        pub fn startup(self: *Self, now: u64) void {
            self.unfinished_pending = true;
            _ = self.commands.push(.query_unfinished);
            self.pump(now);
        }

        /// The player pressed buy. `account_token` is the server-issued opaque account id for the store receipt, or
        /// empty.
        pub fn beginPurchase(self: *Self, product_id: []const u8, account_token: []const u8, now: u64) Error!void {
            const kind = self.kindOf(product_id) orelse return error.UnknownProduct;
            for (&self.orders) |*o| {
                if (o.state != .free and o.origin != .restore and o.product.eql(product_id)) return error.ProductBusy;
            }
            const o = self.allocOrder() orelse return error.OrderTableFull;
            o.* = .{ .kind = kind, .origin = .purchase };
            o.product.set(product_id) catch return error.InvalidResult;
            o.account_token.set(account_token) catch return error.InvalidResult;
            self.setState(o, .launch_ready);
            self.pushEvent(.{ .started = .{ .product = o.product } });
            self.pump(now);
        }

        /// Feed every store callback here. Duplicate callbacks are harmless.
        pub fn onStoreResult(self: *Self, res: types.StoreResult, now: u64) Error!void {
            if (res.product_id.len == 0 or res.product_id.len > types.max_product_id or !printableId(res.product_id))
                return error.InvalidResult;
            if (res.transaction_id.len > types.max_transaction_id or !printableId(res.transaction_id)) return error.InvalidResult;
            const kind = self.kindOf(res.product_id) orelse {
                var p: types.ProductId = .{};
                p.set(res.product_id) catch unreachable;
                self.pushEvent(.{ .unknown_product = .{ .product = p } });
                return;
            };
            defer self.pump(now);
            switch (res.kind) {
                .purchased => try self.onPurchased(res, kind),
                .pending => try self.onPending(res, kind),
                .cancelled, .failed => self.onCancelOrFail(res),
            }
        }

        fn onPurchased(self: *Self, res: types.StoreResult, kind: types.ProductKind) Error!void {
            if (res.transaction_id.len == 0 or res.payload.len == 0) return error.InvalidResult;
            if (res.payload.len > opts.payload_bytes) return error.PayloadTooLarge;
            if (res.origin == .restore and kind == .consumable) return; // consumables are never restored
            if (self.findTxn(res.transaction_id)) |o| {
                switch (o.state) {
                    .deferred, .recovered => self.adopt(o, res, 0),
                    .stalled => if (o.stall_stage == .validate) self.adopt(o, res, 0) else {
                        self.stats.duplicates += 1;
                    },
                    else => self.stats.duplicates += 1,
                }
                return;
            }
            const bindable = res.origin == .purchase or res.origin == .store_update;
            if (bindable) if (self.findOpenProduct(res.product_id)) |o| {
                self.adopt(o, res, 0);
                return;
            };
            const o = self.allocOrder() orelse return error.OrderTableFull;
            o.* = .{ .kind = kind, .origin = res.origin };
            o.product.set(res.product_id) catch unreachable;
            self.adopt(o, res, 0);
            if (res.origin == .restore) self.restore_count +|= 1;
        }

        fn adopt(self: *Self, o: *Order, res: types.StoreResult, attempts: u8) void {
            o.txn.set(res.transaction_id) catch unreachable;
            o.payload.set(res.payload) catch unreachable;
            o.attempts = attempts;
            o.rejected = false;
            self.setState(o, .validate_ready);
        }

        fn onPending(self: *Self, res: types.StoreResult, kind: types.ProductKind) Error!void {
            if (res.transaction_id.len != 0) if (self.findTxn(res.transaction_id)) |o| {
                if (o.state == .recovered) self.setState(o, .deferred) else self.stats.duplicates += 1;
                return;
            };
            if (self.findOpenProduct(res.product_id)) |o| {
                switch (o.state) {
                    .launch_ready, .launching => {
                        o.txn.set(res.transaction_id) catch unreachable;
                        self.setState(o, .deferred);
                        self.pushEvent(.{ .deferred = .{ .product = o.product } });
                    },
                    else => {
                        if (o.txn.len == 0) o.txn.set(res.transaction_id) catch unreachable;
                        self.stats.duplicates += 1;
                    },
                }
                return;
            }
            const o = self.allocOrder() orelse return error.OrderTableFull;
            o.* = .{ .kind = kind, .origin = res.origin };
            o.product.set(res.product_id) catch unreachable;
            o.txn.set(res.transaction_id) catch unreachable;
            self.setState(o, .deferred);
            self.pushEvent(.{ .deferred = .{ .product = o.product } });
        }

        fn onCancelOrFail(self: *Self, res: types.StoreResult) void {
            const o = (if (res.transaction_id.len != 0) self.findTxn(res.transaction_id) else null) orelse
                self.findOpenProduct(res.product_id) orelse return;
            switch (o.state) {
                .launch_ready, .launching, .deferred => {},
                else => return,
            }
            const product = o.product;
            self.freeOrder(o);
            if (res.kind == .cancelled) {
                self.pushEvent(.{ .cancelled = .{ .product = product } });
            } else {
                self.pushEvent(.{ .failed = .{ .product = product, .error_kind = res.error_kind, .error_code = res.error_code } });
                if (res.error_kind == .already_owned) _ = self.commands.push(.query_unfinished);
            }
        }

        /// The host finished answering `query_unfinished`. Recovered orders the store did not redeliver are gone,
        /// except deferred ones, which may still be approved later.
        pub fn onUnfinishedDone(self: *Self, now: u64) void {
            self.unfinished_pending = false;
            for (&self.orders) |*o| {
                if (o.state != .recovered) continue;
                if (o.was_deferred) {
                    self.setState(o, .deferred);
                } else {
                    const ev: types.Event = .{ .lost = .{ .product = o.product, .transaction_id = o.txn } };
                    self.freeOrder(o);
                    self.pushEvent(ev);
                }
            }
            self.pump(now);
        }

        /// The player asked to restore purchases. The host answers with `onStoreResult(.origin = .restore)` per
        /// owned transaction, then `onRestoreDone`.
        pub fn restore(self: *Self, now: u64) void {
            if (self.restore_active) return;
            self.restore_active = true;
            self.restore_count = 0;
            _ = self.commands.push(.restore_purchases);
            self.pump(now);
        }

        /// The host has returned every owned transaction. `restore_finished` follows once the server has answered for
        /// all of them.
        pub fn onRestoreDone(self: *Self, ok: bool, now: u64) void {
            if (!self.restore_active or self.restore_done != null) return;
            self.restore_done = ok;
            self.pump(now);
        }

        /// The network layer's answer to a request from `nextRequest`. `http_status` is 0 for a transport failure
        /// (no connection, timeout, TLS error). `body` may be empty.
        pub fn onValidationResponse(self: *Self, request_id: u32, http_status: u16, body: []const u8, now: u64) void {
            const o = self.findRequest(request_id) orelse {
                self.stats.stale += 1;
                return;
            };
            const verdict = wire.parseValidation(&self.scratch, http_status, body);
            switch (verdict) {
                .valid => |v| self.onValid(o, v, now),
                .invalid => |reason| {
                    o.rejected = true;
                    o.reject_reason = reason;
                    self.afterVerdict(o, .discard_rejected);
                },
                .retry => |hint| self.failAttempt(o, .validate, hint, now),
            }
            self.pump(now);
        }

        fn onValid(self: *Self, o: *Order, v: wire.Valid, now: u64) void {
            // A verdict about another transaction or product is a protocol fault, never a grant.
            const echoed = (v.transaction_id.len == 0 or o.txn.eql(v.transaction_id)) and
                (v.product_id.len == 0 or o.product.eql(v.product_id));
            if (!echoed or v.entitlements.len > types.max_grants) return self.failAttempt(o, .validate, null, now);
            o.grant_id.set(v.grant_id) catch return self.failAttempt(o, .validate, null, now);
            o.already_granted = v.already_granted;
            o.grants = .{};
            for (v.entitlements) |g| {
                var grant: types.Grant = .{ .quantity = g.quantity, .expires_at_ms = g.expires_at_ms };
                grant.entitlement.set(g.id) catch return self.failAttempt(o, .validate, null, now);
                o.grants.items[o.grants.len] = grant;
                o.grants.len += 1;
            }
            o.rejected = false;
            self.afterVerdict(o, switch (o.kind) {
                .consumable => .consume,
                else => .acknowledge,
            });
        }

        fn afterVerdict(self: *Self, o: *Order, mode: types.FinishMode) void {
            o.attempts = 0;
            if (o.origin == .restore) {
                self.setState(o, .report_ready); // restored transactions are already finished in the store
            } else {
                o.finish_mode = mode;
                self.setState(o, .finish_ready);
            }
        }

        fn failAttempt(self: *Self, o: *Order, stage: StallStage, hint: ?u64, now: u64) void {
            o.attempts +|= 1;
            if (o.attempts >= self.config.backoff.max_attempts) {
                o.stall_stage = stage;
                self.setState(o, .stalled);
                self.pushEvent(.{ .stalled = .{ .product = o.product, .transaction_id = o.txn } });
                return;
            }
            const computed = self.config.backoff.delay(o.attempts);
            const wait = @max(computed, @min(hint orelse 0, self.config.backoff.max_ms));
            o.retry_at = now +| wait;
            self.setState(o, if (stage == .validate) .validate_wait else .finish_wait);
        }

        /// The host's answer to a `finish` command. Report success when the transaction is finished or was already
        /// finished or gone.
        pub fn onFinishResult(self: *Self, transaction_id: []const u8, ok: bool, now: u64) void {
            const o = self.findTxn(transaction_id) orelse {
                self.stats.stale += 1;
                return;
            };
            if (o.state != .finishing) {
                self.stats.stale += 1;
                return;
            }
            if (ok) {
                o.attempts = 0;
                self.setState(o, .report_ready);
            } else {
                self.failAttempt(o, .finish, null, now);
            }
            self.pump(now);
        }

        /// The server reported a refund or revocation. The coordinator only forwards it as an event: it never takes
        /// an entitlement back on its own, and an order still in flight reaches its own verdict from the server.
        pub fn onServerRevocation(self: *Self, rev: types.Revocation, now: u64) Error!void {
            if (rev.transaction_id.len > types.max_transaction_id or rev.product_id.len > types.max_product_id)
                return error.InvalidResult;
            if (rev.entitlements.len > types.max_grants) return error.InvalidResult;
            var ev: types.Event = .{ .revoked = .{
                .product = .{},
                .transaction_id = .{},
                .reason = rev.reason,
                .entitlements = .{},
            } };
            const r = &ev.revoked;
            r.transaction_id.set(rev.transaction_id) catch unreachable;
            r.product.set(rev.product_id) catch unreachable;
            if (r.product.len == 0) if (self.findTxn(rev.transaction_id)) |o| {
                r.product = o.product;
            };
            for (rev.entitlements) |id| {
                var g: types.Grant = .{};
                g.entitlement.set(id) catch return error.InvalidResult;
                r.entitlements.items[r.entitlements.len] = g;
                r.entitlements.len += 1;
            }
            self.pushEvent(ev);
            _ = now;
        }

        /// Retry now: call when the app returns to the foreground or the player signs in. Restarts stalled orders
        /// and skips pending backoff.
        pub fn kick(self: *Self, now: u64) void {
            for (&self.orders) |*o| {
                switch (o.state) {
                    .stalled => {
                        o.attempts = 0;
                        self.setState(o, if (o.stall_stage == .validate) .validate_ready else .finish_ready);
                    },
                    .validate_wait => self.setState(o, .validate_ready),
                    .finish_wait => self.setState(o, .finish_ready),
                    else => {},
                }
            }
            self.pump(now);
        }

        /// Call every frame (or at least every second) with the caller's monotonic clock in milliseconds.
        pub fn tick(self: *Self, now: u64) void {
            for (&self.orders) |*o| {
                switch (o.state) {
                    .validate_wait => if (now >= o.retry_at) self.setState(o, .validate_ready),
                    .finish_wait => if (now >= o.retry_at) self.setState(o, .finish_ready),
                    .validating => if (now -| o.sent_at >= self.config.request_timeout_ms) self.failAttempt(o, .validate, null, now),
                    else => {},
                }
            }
            self.pump(now);
        }

        // ---- outputs --------------------------------------------------------------------------------------

        pub fn nextCommand(self: *Self) ?types.HostCommand {
            return self.commands.pop();
        }

        pub fn nextEvent(self: *Self) ?types.Event {
            return self.events.pop();
        }

        /// The next validation request, written into `out` (the body slice borrows from it), or null. Size `out`
        /// for the payload plus about 400 bytes of JSON.
        pub fn nextRequest(self: *Self, out: []u8, now: u64) Error!?types.NetRequest {
            for (&self.orders) |*o| {
                if (o.state != .validate_ready) continue;
                const body = wire.writeRequest(out, .{
                    .platform = self.config.platform,
                    .package_name = self.config.package_name,
                    .product_id = o.product.slice(),
                    .transaction_id = o.txn.slice(),
                    .kind = o.kind,
                    .origin = o.origin,
                    .payload = o.payload.slice(),
                }) catch return error.BufferTooSmall;
                o.request_id = self.next_request_id;
                self.next_request_id +%= 1;
                if (self.next_request_id == 0) self.next_request_id = 1;
                o.sent_at = now;
                self.setState(o, .validating);
                return .{
                    .id = o.request_id,
                    .route = self.config.routes.validate,
                    .body = body,
                    .idempotency_key = o.txn.slice(),
                };
            }
            return null;
        }

        pub fn orderCount(self: *const Self) usize {
            var n: usize = 0;
            for (self.orders) |o| {
                if (o.state != .free) n += 1;
            }
            return n;
        }

        /// The order for a product, if one is open. Includes restore orders in flight.
        pub fn orderFor(self: *const Self, product_id: []const u8) ?types.OrderView {
            for (&self.orders) |*o| {
                if (o.state != .free and o.product.eql(product_id)) return viewOf(o);
            }
            return null;
        }

        /// The `index`-th open order in slot order (stable while no order opens or closes).
        pub fn orderAt(self: *const Self, index: usize) ?types.OrderView {
            var n: usize = 0;
            for (&self.orders) |*o| {
                if (o.state == .free) continue;
                if (n == index) return viewOf(o);
                n += 1;
            }
            return null;
        }

        fn viewOf(o: *const Order) types.OrderView {
            const waiting = o.state == .validate_wait or o.state == .finish_wait;
            return .{
                .product_id = o.product.slice(),
                .transaction_id = o.txn.slice(),
                .state = o.state,
                .attempts = o.attempts,
                .retry_at_ms = if (waiting) o.retry_at else 0,
                .origin = o.origin,
            };
        }

        // ---- persistence ----------------------------------------------------------------------------------

        /// True once since the last call when the saved table changed. Save the blob then.
        pub fn takeDirty(self: *Self) bool {
            const d = self.dirty;
            self.dirty = false;
            return d;
        }

        /// Serialises the pending-order table (docs/formats/store-orders.md). Holds ids only: no payload, no grant
        /// and no secret. After a restart the store redelivers the transaction and the server validates it again.
        pub fn save(self: *const Self, out: []u8) error{BufferTooSmall}![]const u8 {
            if (out.len < max_save_bytes) return error.BufferTooSmall;
            var n: usize = 0;
            @memcpy(out[0..4], save_magic);
            std.mem.writeInt(u16, out[4..6], save_version, .little);
            n = 8;
            var count: u16 = 0;
            for (&self.orders) |*o| {
                const c = coarseOf(o.state, o.was_deferred);
                if (c == 0) continue;
                out[n] = c;
                out[n + 1] = @backingInt(o.origin);
                out[n + 2] = @intCast(o.product.len);
                out[n + 3] = @intCast(o.txn.len);
                n += 4;
                @memcpy(out[n..][0..o.product.len], o.product.slice());
                n += o.product.len;
                @memcpy(out[n..][0..o.txn.len], o.txn.slice());
                n += o.txn.len;
                count += 1;
            }
            std.mem.writeInt(u16, out[6..8], count, .little);
            std.mem.writeInt(u32, out[n..][0..4], std.hash.Crc32.hash(out[0..n]), .little);
            return out[0 .. n + 4];
        }

        /// Restores a saved table as `recovered` orders. Call before `startup`. Entries whose product the catalog no
        /// longer lists, or whose transaction is already tracked, are skipped.
        pub fn load(self: *Self, bytes: []const u8) LoadError!void {
            if (bytes.len < 12) return error.Truncated;
            if (!std.mem.eql(u8, bytes[0..4], save_magic)) return error.BadMagic;
            if (std.mem.readInt(u16, bytes[4..6], .little) != save_version) return error.UnsupportedVersion;
            const body = bytes[0 .. bytes.len - 4];
            if (std.mem.readInt(u32, bytes[bytes.len - 4 ..][0..4], .little) != std.hash.Crc32.hash(body)) return error.Corrupt;
            const count = std.mem.readInt(u16, bytes[6..8], .little);
            var pos: usize = 8;
            for (0..count) |_| {
                if (pos + 4 > body.len) return error.Corrupt;
                const coarse = body[pos];
                const origin_raw = body[pos + 1];
                const plen = body[pos + 2];
                const tlen = body[pos + 3];
                pos += 4;
                if (pos + plen + tlen > body.len) return error.Corrupt;
                const product = body[pos..][0..plen];
                const txn = body[pos + plen ..][0..tlen];
                pos += plen + tlen;
                if ((coarse != 1 and coarse != 2) or origin_raw > @backingInt(types.Origin.store_update) or
                    plen > types.max_product_id or tlen > types.max_transaction_id or plen == 0) return error.Corrupt;
                const kind = self.kindOf(product) orelse continue;
                if (tlen != 0 and self.findTxn(txn) != null) continue;
                const o = self.allocOrder() orelse return error.OrderTableFull;
                o.* = .{ .kind = kind, .origin = @fromBackingInt(@intCast(origin_raw)), .was_deferred = coarse == 1 };
                o.product.set(product) catch unreachable;
                o.txn.set(txn) catch unreachable;
                o.state = .recovered;
            }
            if (pos != body.len) return error.Corrupt;
        }

        // ---- internals ------------------------------------------------------------------------------------

        fn kindOf(self: *const Self, product_id: []const u8) ?types.ProductKind {
            for (self.products) |p| if (std.mem.eql(u8, p.id, product_id)) return p.kind;
            return null;
        }

        fn allocOrder(self: *Self) ?*Order {
            for (&self.orders) |*o| if (o.state == .free) return o;
            return null;
        }

        fn freeOrder(self: *Self, o: *Order) void {
            if (coarseOf(o.state, o.was_deferred) != 0) self.dirty = true;
            o.* = .{};
        }

        fn setState(self: *Self, o: *Order, state: OrderState) void {
            if (coarseOf(o.state, o.was_deferred) != coarseOf(state, o.was_deferred)) self.dirty = true;
            o.state = state;
        }

        fn findTxn(self: *Self, txn: []const u8) ?*Order {
            if (txn.len == 0) return null;
            for (&self.orders) |*o| if (o.state != .free and o.txn.eql(txn)) return o;
            return null;
        }

        /// An order the player started or the store left pending, with no purchased transaction yet.
        fn findOpenProduct(self: *Self, product: []const u8) ?*Order {
            for (&self.orders) |*o| {
                switch (o.state) {
                    .launch_ready, .launching, .deferred => if (o.product.eql(product)) return o,
                    else => {},
                }
            }
            return null;
        }

        fn findRequest(self: *Self, id: u32) ?*Order {
            for (&self.orders) |*o| if (o.state == .validating and o.request_id == id) return o;
            return null;
        }

        fn pushEvent(self: *Self, ev: types.Event) void {
            if (!self.events.push(ev)) self.stats.dropped_events += 1;
        }

        fn pumpRestore(self: *Self) void {
            const ok = self.restore_done orelse return;
            for (&self.orders) |*o| {
                if (o.state != .free and o.state != .stalled and o.origin == .restore) return;
            }
            if (!self.events.push(.{ .restore_finished = .{ .ok = ok, .count = self.restore_count } })) return;
            self.restore_done = null;
            self.restore_active = false;
        }

        /// Emits what each order is ready to emit. A full queue leaves the order ready, so nothing is lost.
        fn pump(self: *Self, now: u64) void {
            _ = now;
            defer self.pumpRestore();
            for (&self.orders) |*o| {
                switch (o.state) {
                    .launch_ready => {
                        const cmd: types.HostCommand = .{ .launch_purchase = .{ .product_id = o.product, .account_token = o.account_token } };
                        if (self.commands.push(cmd)) self.setState(o, .launching);
                    },
                    .finish_ready => {
                        const cmd: types.HostCommand = .{ .finish = .{ .transaction_id = o.txn, .product_id = o.product, .mode = o.finish_mode } };
                        if (self.commands.push(cmd)) self.setState(o, .finishing);
                    },
                    .report_ready => {
                        const ev: types.Event = if (o.rejected)
                            .{ .rejected = .{ .product = o.product, .transaction_id = o.txn, .reason = o.reject_reason } }
                        else
                            .{ .granted = .{
                                .product = o.product,
                                .transaction_id = o.txn,
                                .grant_id = o.grant_id,
                                .already_granted = o.already_granted,
                                .origin = o.origin,
                                .grants = o.grants,
                            } };
                        if (self.events.push(ev)) self.freeOrder(o);
                    },
                    else => {},
                }
            }
        }
    };
}
