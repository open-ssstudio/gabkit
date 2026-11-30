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
    /// `beginPurchase` needs the server-issued account token (`Config.allow_empty_account_token` opts out).
    MissingAccountToken,
    /// The account token has the wrong shape: a UUID for the App Store, at most 64 printable characters elsewhere.
    InvalidAccountToken,
    /// The event queue is full; nothing was queued. Drain events and call again.
    QueueFull,
};

pub const LoadError = error{ CorruptData, VersionMismatch, OrderTableFull };

pub const Stats = struct {
    /// Store callbacks for a transaction already past validation (ignored).
    duplicates: u32 = 0,
    /// Responses and finish results nobody was waiting for (ignored).
    stale: u32 = 0,
    /// Non-critical events dropped because the event queue was full.
    dropped_events: u32 = 0,
    /// Unfinished queries that failed or timed out (nothing was swept).
    query_failures: u32 = 0,
};

pub const save_magic = "GKSO";
pub const save_version: u16 = 2;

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

fn isUuid(s: []const u8) bool {
    if (s.len != 36) return false;
    for (s, 0..) |c, i| {
        if (i == 8 or i == 13 or i == 18 or i == 23) {
            if (c != '-') return false;
        } else if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

/// What the saved table records for an order: 0 not saved, 1 deferred, 2 purchased. Restore orders are not saved:
/// the player can restore again, and an unacknowledged purchase comes back through the unfinished query anyway.
fn coarseOf(origin: types.Origin, state: OrderState, was_deferred: bool) u8 {
    if (origin == .restore) return 0;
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
        const Owed = enum(u8) { none, stalled, rejected };

        const Order = struct {
            state: OrderState = .free,
            origin: types.Origin = .purchase,
            kind: types.ProductKind = .consumable,
            rejected: bool = false,
            reject_reason: types.InvalidReason = .unknown,
            was_deferred: bool = false,
            /// The store already shows the transaction as acknowledged (restore results only).
            acknowledged: bool = false,
            /// Reported by the store during the current unfinished query.
            seen: bool = false,
            /// An event owed to the game once the queue has room.
            owed: Owed = .none,
            deferred_at: u64 = 0,
            stall_stage: StallStage = .validate,
            finish_mode: types.FinishMode = .acknowledge,
            attempts: u8 = 0,
            retry_at: u64 = 0,
            sent_at: u64 = 0,
            request_id: u32 = 0,
            product: types.ProductId = .{},
            txn: types.TransactionId = .{},
            account_token: Str(64) = .{},
            payload: types.Secret(opts.payload_bytes) = .{},
            grant_id: Str(types.max_grant_id) = .{},
            already_granted: bool = false,
            grants: types.GrantList = .{},
        };

        /// Longest save blob: the header, then per order four length/flag bytes and the two ids.
        pub const max_save_bytes = 8 + opts.max_orders * (4 + types.max_product_id + types.max_transaction_id) +
            2 + opts.max_rejected * (1 + types.max_transaction_id) + 4;

        config: types.Config,
        products: []const types.Product,
        orders: [opts.max_orders]Order = @splat(.{}),
        commands: Ring(types.HostCommand, opts.max_commands) = .{},
        events: Ring(types.Event, opts.max_events) = .{},
        scratch: [opts.scratch_bytes]u8 = undefined,
        next_request_id: u32 = 1,
        dirty: bool = false,
        unfinished_pending: bool = false,
        query_sent_at: u64 = 0,
        /// The last query failed; the next `startup` or `kick` sends a new one.
        query_failed: bool = false,
        restore_sent: bool = false,
        restore_sent_at: u64 = 0,
        /// Commands that could not be queued yet; `pump` emits them when there is room.
        want_query: bool = false,
        want_restore: bool = false,
        /// A completed unfinished query still has to be applied to the recovered and deferred orders.
        sweep: bool = false,
        rejected_ids: [opts.max_rejected]types.TransactionId = @splat(.{}),
        rejected_len: u16 = 0,
        rejected_head: u16 = 0,
        restore_active: bool = false,
        restore_done: ?bool = null,
        restore_refused: bool = false,
        restore_count: u16 = 0,
        stats: Stats = .{},

        /// `products` is borrowed: keep it alive as long as the coordinator.
        pub fn init(config: types.Config, products: []const types.Product) Self {
            return .{ .config = config, .products = products };
        }

        /// Initialises `self` where it lives. The coordinator is about 176 KB with the defaults (the receipt payloads
        /// dominate): heap-allocate it once or keep it in a global, and use this instead of `init`, which returns the
        /// value (a copy on the stack).
        pub fn initInPlace(self: *Self, config: types.Config, products: []const types.Product) void {
            self.* = .{ .config = config, .products = products };
        }

        // ---- inputs ---------------------------------------------------------------------------------------

        /// Call once after `load` (or on a fresh install): asks the host for the store's unfinished transactions.
        pub fn startup(self: *Self, now: u64) void {
            self.query_failed = false;
            self.want_query = true;
            self.pump(now);
        }

        /// The player pressed buy. `account_token` is the server-issued store account token (the session's
        /// `store_account_token`): a UUID for the App Store, at most 64 printable characters for Play. An empty token
        /// is refused unless `Config.allow_empty_account_token` is set. A deferred order the player abandoned (Ask to
        /// Buy never answered) is replaced.
        pub fn beginPurchase(self: *Self, product_id: []const u8, account_token: []const u8, now: u64) Error!void {
            const kind = self.kindOf(product_id) orelse return error.UnknownProduct;
            try self.checkAccountToken(account_token);
            for (&self.orders) |*o| {
                if (o.state == .free or o.origin == .restore or !o.product.eql(product_id)) continue;
                if (!isDeferredLike(o)) return error.ProductBusy;
            }
            for (&self.orders) |*o| {
                if (o.state != .free and o.origin != .restore and o.product.eql(product_id)) self.freeOrder(o);
            }
            const o = self.allocOrder() orelse return error.OrderTableFull;
            o.* = .{ .kind = kind, .origin = .purchase };
            o.product.set(product_id) catch return error.InvalidResult;
            o.account_token.set(account_token) catch return error.InvalidAccountToken;
            self.setState(o, .launch_ready);
            self.pushEvent(.{ .started = .{ .product = o.product } });
            self.pump(now);
        }

        fn checkAccountToken(self: *const Self, token: []const u8) Error!void {
            if (token.len == 0) {
                if (self.config.allow_empty_account_token) return;
                return error.MissingAccountToken;
            }
            if (token.len > 64 or !printableId(token)) return error.InvalidAccountToken;
            if (self.config.platform == .app_store and !isUuid(token)) return error.InvalidAccountToken;
        }

        fn isDeferredLike(o: *const Order) bool {
            return o.state == .deferred or (o.state == .recovered and o.was_deferred);
        }

        /// Feed every store callback here. Duplicate callbacks are harmless. An error means the result was refused:
        /// the matching order the player started is freed with a `failed` event (`invalid_result`), and the store keeps
        /// the transaction unfinished so it returns at the next query.
        pub fn onStoreResult(self: *Self, res: types.StoreResult, now: u64) Error!void {
            defer self.pump(now);
            self.handleResult(res, now) catch |e| {
                self.refuse(res, e);
                return e;
            };
        }

        fn handleResult(self: *Self, res: types.StoreResult, now: u64) Error!void {
            if (res.product_id.len == 0 or res.product_id.len > types.max_product_id or !printableId(res.product_id))
                return error.InvalidResult;
            if (res.transaction_id.len > types.max_transaction_id or !printableId(res.transaction_id)) return error.InvalidResult;
            const kind = self.kindOf(res.product_id) orelse {
                var p: types.ProductId = .{};
                p.set(res.product_id) catch unreachable;
                self.pushEvent(.{ .unknown_product = .{ .product = p } });
                return;
            };
            switch (res.kind) {
                .purchased => try self.onPurchased(res, kind),
                .pending => try self.onPending(res, kind, now),
                .cancelled, .failed => self.onCancelOrFail(res),
            }
        }

        fn refuse(self: *Self, res: types.StoreResult, err: Error) void {
            if (res.origin == .restore) self.restore_refused = true;
            // Only the player's own purchase result belongs to the order they started; a store_update, restore or
            // unfinished result for the same product is somebody else's transaction.
            if (res.origin != .purchase) return;
            const o = self.findOpenProduct(res.product_id) orelse return;
            switch (o.state) {
                .launch_ready, .launching, .deferred => {},
                else => return,
            }
            const product = o.product;
            self.freeOrder(o);
            const code: i32 = switch (err) {
                error.PayloadTooLarge => 2,
                error.OrderTableFull => 3,
                else => 1,
            };
            self.pushEvent(.{ .failed = .{ .product = product, .error_kind = .invalid_result, .error_code = code } });
        }

        fn onPurchased(self: *Self, res: types.StoreResult, kind: types.ProductKind) Error!void {
            if (res.transaction_id.len == 0 or res.payload.len == 0) return error.InvalidResult;
            if (res.payload.len > opts.payload_bytes) return error.PayloadTooLarge;
            if (res.origin == .restore and kind == .consumable) return; // consumables are never restored
            if (self.isRejected(res.transaction_id)) {
                self.stats.duplicates += 1; // rejected for good earlier; the store keeps redelivering it
                return;
            }
            if (self.findTxn(res.transaction_id)) |o| {
                o.seen = true;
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
            o.* = .{ .kind = kind, .origin = res.origin, .seen = true };
            o.product.set(res.product_id) catch unreachable;
            self.adopt(o, res, 0);
            if (res.origin == .restore) self.restore_count +|= 1;
        }

        fn adopt(self: *Self, o: *Order, res: types.StoreResult, attempts: u8) void {
            o.txn.set(res.transaction_id) catch unreachable;
            o.payload.set(res.payload) catch unreachable;
            o.attempts = attempts;
            o.rejected = false;
            o.owed = .none;
            // Only Play has an acknowledgement to read; StoreKit results never carry one.
            o.acknowledged = res.acknowledged and self.config.platform == .google_play;
            // The redelivery says what the transaction is now. Only the restore distinction matters (restored
            // transactions are not saved), so a purchase keeps its own origin.
            if ((res.origin == .restore or o.origin == .restore) and o.origin != res.origin) {
                o.origin = res.origin;
                self.dirty = true;
            }
            self.setState(o, .validate_ready);
        }

        fn toDeferred(self: *Self, o: *Order, now: u64) void {
            o.deferred_at = now;
            self.setState(o, .deferred);
        }

        fn onPending(self: *Self, res: types.StoreResult, kind: types.ProductKind, now: u64) Error!void {
            if (res.transaction_id.len != 0) if (self.findTxn(res.transaction_id)) |o| {
                o.seen = true;
                if (o.state == .recovered) self.toDeferred(o, now) else self.stats.duplicates += 1;
                return;
            };
            if (self.findOpenProduct(res.product_id)) |o| {
                o.seen = true;
                switch (o.state) {
                    .launch_ready, .launching => {
                        o.txn.set(res.transaction_id) catch unreachable;
                        self.toDeferred(o, now);
                        self.pushEvent(.{ .deferred = .{ .product = o.product } });
                    },
                    .recovered => {
                        o.txn.set(res.transaction_id) catch unreachable;
                        self.toDeferred(o, now);
                    },
                    else => {
                        if (o.txn.len == 0) o.txn.set(res.transaction_id) catch unreachable;
                        self.stats.duplicates += 1;
                    },
                }
                return;
            }
            const o = self.allocOrder() orelse return error.OrderTableFull;
            o.* = .{ .kind = kind, .origin = res.origin, .seen = true };
            o.product.set(res.product_id) catch unreachable;
            o.txn.set(res.transaction_id) catch unreachable;
            self.toDeferred(o, now);
            self.pushEvent(.{ .deferred = .{ .product = o.product } });
        }

        fn onCancelOrFail(self: *Self, res: types.StoreResult) void {
            const o = (if (res.transaction_id.len != 0) self.findTxn(res.transaction_id) else null) orelse
                self.findOpenProduct(res.product_id) orelse return;
            // Only the player's own result can end the purchase they started; a restore, unfinished or update result
            // can only end an order the store was already holding back (deferred).
            if (res.origin != .purchase and !isDeferredLike(o)) return;
            switch (o.state) {
                .launch_ready, .launching, .deferred => {},
                .recovered => if (!o.was_deferred) return,
                else => return,
            }
            const product = o.product;
            self.freeOrder(o);
            if (res.kind == .cancelled) {
                self.pushEvent(.{ .cancelled = .{ .product = product } });
            } else {
                self.pushEvent(.{ .failed = .{ .product = product, .error_kind = res.error_kind, .error_code = res.error_code } });
                if (res.error_kind == .already_owned) self.want_query = true;
            }
        }

        /// The host finished answering `query_unfinished`; `ok` is false when the store query itself failed (billing
        /// client disconnected, StoreKit error). With `ok`, recovered orders the store did not redeliver are gone,
        /// except deferred ones, which may still be approved later; with `Config.query_lists_pending`, a deferred
        /// order the query did not list is expired. With `!ok` nothing is swept, because an incomplete answer proves
        /// nothing about what the store lacks: no `lost`, no deferred expiry. The query is sent again by the next
        /// `startup` or `kick`. A call with no query open (a late answer after the timeout) is ignored.
        pub fn onUnfinishedDone(self: *Self, ok: bool, now: u64) void {
            if (!self.unfinished_pending) return;
            self.unfinished_pending = false;
            if (ok) {
                self.sweep = true;
            } else {
                self.stats.query_failures +|= 1;
                self.query_failed = true;
            }
            self.pump(now);
        }

        /// The player asked to restore purchases. The host answers with `onStoreResult(.origin = .restore)` per
        /// owned transaction, then `onRestoreDone`.
        pub fn restore(self: *Self, now: u64) void {
            if (self.restore_active) return;
            self.restore_active = true;
            self.restore_refused = false;
            self.restore_count = 0;
            self.restore_sent = false;
            self.want_restore = true;
            self.pump(now);
        }

        /// The host has returned every owned transaction. `restore_finished` follows once the server has answered for
        /// all of them; its `ok` is false when the host failed or any result was refused.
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
                    o.reject_reason = reason;
                    if (reason.isFinal()) {
                        o.rejected = true;
                        self.afterVerdict(o, .discard_rejected);
                    } else {
                        // Possibly a server or configuration fault: never finish a paid transaction for it. The
                        // order stays tracked and saved; `kick` or the next start asks the server again.
                        o.attempts = 0;
                        o.stall_stage = .validate;
                        o.owed = .rejected;
                        self.setState(o, .stalled);
                    }
                },
                .retry => |hint| self.failAttempt(o, .validate, hint, now),
            }
            self.pump(now);
        }

        fn onValid(self: *Self, o: *Order, v: wire.Valid, now: u64) void {
            // A verdict about another transaction or product is a protocol fault, never a grant.
            const echoed = o.txn.eql(v.transaction_id) and o.product.eql(v.product_id);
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
            o.finish_mode = mode;
            // A restored transaction the store shows as finished is not finished again; an unfinished one is, or Play
            // refunds it after 3 days.
            // The store's own acknowledged flag also covers unfinished and update results. A consumable still has to be
            // consumed, so only an acknowledge is skipped.
            const skip = (o.acknowledged and mode == .acknowledge) or (o.origin == .restore and mode == .discard_rejected);
            self.setState(o, if (skip) .report_ready else .finish_ready);
        }

        fn failAttempt(self: *Self, o: *Order, stage: StallStage, hint: ?u64, now: u64) void {
            o.attempts +|= 1;
            if (o.attempts >= self.config.backoff.max_attempts) {
                o.stall_stage = stage;
                o.owed = .stalled;
                self.setState(o, .stalled);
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
        /// `QueueFull` means nothing was queued: drain events and call again, or the revocation is lost.
        pub fn onServerRevocation(self: *Self, rev: types.Revocation, now: u64) Error!void {
            _ = now;
            if (self.events.len == opts.max_events) return error.QueueFull;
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
        }

        /// Retry now: call when the app returns to the foreground or the player signs in. Restarts stalled orders
        /// and skips pending backoff.
        pub fn kick(self: *Self, now: u64) void {
            if (self.query_failed) {
                self.query_failed = false;
                self.want_query = true;
            }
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
                    .deferred => if (self.deferredExpired(o, now)) {
                        _ = self.expireDeferred(o);
                    },
                    else => {},
                }
            }
            // A store call that never answers must not block later queries or the restore button.
            if (self.unfinished_pending and now -| self.query_sent_at >= self.config.store_query_timeout_ms) self.onUnfinishedDone(false, now);
            if (self.restore_active and self.restore_sent and self.restore_done == null and
                now -| self.restore_sent_at >= self.config.store_query_timeout_ms) self.onRestoreDone(false, now);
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
        /// for the payload plus about 400 bytes of JSON: with the default `payload_bytes` that is 20 KiB.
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
                    .payload = o.payload.reveal(),
                }) catch return error.BufferTooSmall;
                o.request_id = self.next_request_id;
                self.next_request_id +%= 1;
                if (self.next_request_id == 0) self.next_request_id = 1;
                o.sent_at = now;
                self.setState(o, .validating);
                return .{
                    .id = o.request_id,
                    .route = self.config.routes.validate,
                    .body = types.Hidden.of(body),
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
                const c = coarseOf(o.origin, o.state, o.was_deferred);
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
            std.mem.writeInt(u16, out[n..][0..2], self.rejected_len, .little);
            n += 2;
            // Oldest first, so a reload keeps the forgetting order.
            for (0..self.rejected_len) |i| {
                const id = &self.rejected_ids[(self.rejected_head + i) % opts.max_rejected];
                out[n] = @intCast(id.len);
                n += 1;
                @memcpy(out[n..][0..id.len], id.slice());
                n += id.len;
            }
            std.mem.writeInt(u32, out[n..][0..4], std.hash.Crc32.hash(out[0..n]), .little);
            return out[0 .. n + 4];
        }

        const Entry = struct { coarse: u8, origin: types.Origin, product: []const u8, txn: []const u8 };

        fn parseEntry(body: []const u8, pos: *usize) LoadError!Entry {
            if (pos.* + 4 > body.len) return error.CorruptData;
            const coarse = body[pos.*];
            const origin_raw = body[pos.* + 1];
            const plen = body[pos.* + 2];
            const tlen = body[pos.* + 3];
            pos.* += 4;
            if (pos.* + plen + tlen > body.len) return error.CorruptData;
            const product = body[pos.*..][0..plen];
            const txn = body[pos.* + plen ..][0..tlen];
            pos.* += plen + tlen;
            if ((coarse != 1 and coarse != 2) or origin_raw > @backingInt(types.Origin.store_update) or
                plen > types.max_product_id or tlen > types.max_transaction_id or plen == 0) return error.CorruptData;
            return .{ .coarse = coarse, .origin = @fromBackingInt(@intCast(origin_raw)), .product = product, .txn = txn };
        }

        /// Restores a saved table (version 1 or 2) as `recovered` orders. Call before `startup`. Entries whose
        /// product the catalog no longer lists, or whose transaction is already tracked, are skipped. All or nothing:
        /// on any error the coordinator is left as it was.
        pub fn load(self: *Self, bytes: []const u8) LoadError!void {
            if (bytes.len < 12) return error.CorruptData;
            if (!std.mem.eql(u8, bytes[0..4], save_magic)) return error.CorruptData;
            const version = std.mem.readInt(u16, bytes[4..6], .little);
            if (version != 1 and version != 2) return error.VersionMismatch;
            const body = bytes[0 .. bytes.len - 4];
            if (std.mem.readInt(u32, bytes[bytes.len - 4 ..][0..4], .little) != std.hash.Crc32.hash(body)) return error.CorruptData;
            const count = std.mem.readInt(u16, bytes[6..8], .little);

            // Pass 1: validate everything and count the slots needed. Nothing is changed.
            var pos: usize = 8;
            var needed: usize = 0;
            for (0..count) |_| {
                const e = try parseEntry(body, &pos);
                if (self.kindOf(e.product) == null) continue;
                if (e.txn.len != 0 and self.findTxn(e.txn) != null) continue;
                needed += 1;
            }
            const rejected_pos = pos;
            var rejected_count: u16 = 0;
            if (version == 2) {
                if (pos + 2 > body.len) return error.CorruptData;
                rejected_count = std.mem.readInt(u16, body[pos..][0..2], .little);
                pos += 2;
                for (0..rejected_count) |_| {
                    if (pos >= body.len) return error.CorruptData;
                    const len = body[pos];
                    pos += 1;
                    if (len == 0 or len > types.max_transaction_id or pos + len > body.len) return error.CorruptData;
                    pos += len;
                }
            }
            if (pos != body.len) return error.CorruptData;
            var free: usize = 0;
            for (&self.orders) |*o| {
                if (o.state == .free) free += 1;
            }
            if (needed > free) return error.OrderTableFull;

            // Pass 2: commit. Cannot fail.
            pos = 8;
            for (0..count) |_| {
                const e = parseEntry(body, &pos) catch unreachable;
                const kind = self.kindOf(e.product) orelse continue;
                if (e.txn.len != 0 and self.findTxn(e.txn) != null) continue;
                const o = self.allocOrder() orelse unreachable;
                o.* = .{ .kind = kind, .origin = e.origin, .was_deferred = e.coarse == 1 };
                o.product.set(e.product) catch unreachable;
                o.txn.set(e.txn) catch unreachable;
                o.state = .recovered;
            }
            if (version == 2) {
                pos = rejected_pos + 2;
                for (0..rejected_count) |_| {
                    const len = body[pos];
                    pos += 1;
                    self.remember(body[pos..][0..len]);
                    pos += len;
                }
            }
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
            if (coarseOf(o.origin, o.state, o.was_deferred) != 0) self.dirty = true;
            o.* = .{};
        }

        fn setState(self: *Self, o: *Order, state: OrderState) void {
            if (coarseOf(o.origin, o.state, o.was_deferred) != coarseOf(o.origin, state, o.was_deferred)) self.dirty = true;
            o.state = state;
        }

        fn isRejected(self: *const Self, txn: []const u8) bool {
            for (0..self.rejected_len) |i| {
                if (self.rejected_ids[(self.rejected_head + i) % opts.max_rejected].eql(txn)) return true;
            }
            return false;
        }

        /// Remembers a transaction id the server rejected for good, forgetting the oldest when full.
        fn remember(self: *Self, txn: []const u8) void {
            if (opts.max_rejected == 0 or self.isRejected(txn)) return;
            var slot: usize = undefined;
            if (self.rejected_len < opts.max_rejected) {
                slot = (self.rejected_head + self.rejected_len) % opts.max_rejected;
                self.rejected_len += 1;
            } else {
                slot = self.rejected_head;
                self.rejected_head = (self.rejected_head + 1) % opts.max_rejected;
            }
            self.rejected_ids[slot].set(txn) catch unreachable;
        }

        fn findTxn(self: *Self, txn: []const u8) ?*Order {
            if (txn.len == 0) return null;
            for (&self.orders) |*o| if (o.state != .free and o.txn.eql(txn)) return o;
            return null;
        }

        /// An order the player started or the store left pending, with no purchased transaction yet. Includes a
        /// recovered order that was deferred when saved.
        fn findOpenProduct(self: *Self, product: []const u8) ?*Order {
            for (&self.orders) |*o| {
                if (!o.product.eql(product)) continue;
                switch (o.state) {
                    .launch_ready, .launching, .deferred => return o,
                    .recovered => if (o.was_deferred) return o,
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

        fn hasRoom(self: *const Self) bool {
            return self.events.len < opts.max_events;
        }

        fn deferredExpired(self: *const Self, o: *const Order, now: u64) bool {
            const age = self.config.deferred_max_age_ms;
            return age != 0 and now -| o.deferred_at >= age;
        }

        /// Drops a deferred order and tells the game. False (and nothing changed) when the event queue is full.
        fn expireDeferred(self: *Self, o: *Order) bool {
            if (!self.hasRoom()) return false;
            const ev: types.Event = .{ .deferred_expired = .{ .product = o.product, .transaction_id = o.txn } };
            self.freeOrder(o);
            self.pushEvent(ev);
            return true;
        }

        /// Applies a completed unfinished query. Anything that cannot be reported yet stays for the next pump.
        fn sweepQuery(self: *Self, now: u64) void {
            var open = false;
            for (&self.orders) |*o| {
                switch (o.state) {
                    .recovered => if (!o.was_deferred) {
                        if (self.hasRoom()) {
                            const ev: types.Event = .{ .lost = .{ .product = o.product, .transaction_id = o.txn } };
                            self.freeOrder(o);
                            self.pushEvent(ev);
                        } else open = true;
                    } else if (self.config.query_lists_pending and !o.seen) {
                        if (!self.expireDeferred(o)) open = true;
                    } else self.toDeferred(o, now),
                    .deferred => if (self.config.query_lists_pending and !o.seen) {
                        if (!self.expireDeferred(o)) open = true;
                    },
                    else => {},
                }
            }
            self.sweep = open;
        }

        fn pumpRestore(self: *Self) void {
            const ok = self.restore_done orelse return;
            for (&self.orders) |*o| {
                if (o.state != .free and o.state != .stalled and o.origin == .restore) return;
            }
            if (!self.events.push(.{ .restore_finished = .{ .ok = ok and !self.restore_refused, .count = self.restore_count } })) return;
            self.restore_done = null;
            self.restore_active = false;
        }

        /// Emits what each order is ready to emit. A full queue leaves the order ready, so nothing is lost.
        fn pump(self: *Self, now: u64) void {
            defer self.pumpRestore();
            if (self.sweep) self.sweepQuery(now);
            // One query at a time, and not while the last one's sweep is unfinished: starting a new one resets `seen`,
            // which would make the sweep expire deferred orders the first query did list.
            if (self.want_query and !self.unfinished_pending and !self.sweep and self.commands.push(.query_unfinished)) {
                self.want_query = false;
                self.unfinished_pending = true;
                self.query_sent_at = now;
                for (&self.orders) |*o| o.seen = false;
            }
            if (self.want_restore and self.commands.push(.restore_purchases)) {
                self.want_restore = false;
                self.restore_sent = true;
                self.restore_sent_at = now;
            }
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
                    .stalled => switch (o.owed) {
                        .none => {},
                        .stalled => if (self.events.push(.{ .stalled = .{ .product = o.product, .transaction_id = o.txn } })) {
                            o.owed = .none;
                        },
                        .rejected => if (self.events.push(.{ .rejected = .{
                            .product = o.product,
                            .transaction_id = o.txn,
                            .reason = o.reject_reason,
                            .final = false,
                        } })) {
                            o.owed = .none;
                        },
                    },
                    .report_ready => {
                        const ev: types.Event = if (o.rejected)
                            .{ .rejected = .{ .product = o.product, .transaction_id = o.txn, .reason = o.reject_reason, .final = true } }
                        else
                            .{ .granted = .{
                                .product = o.product,
                                .transaction_id = o.txn,
                                .grant_id = o.grant_id,
                                .already_granted = o.already_granted,
                                .origin = o.origin,
                                .grants = o.grants,
                            } };
                        if (self.events.push(ev)) {
                            if (o.rejected) {
                                self.remember(o.txn.slice());
                                self.dirty = true;
                            }
                            self.freeOrder(o);
                        }
                    },
                    else => {},
                }
            }
        }
    };
}
