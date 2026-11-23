//! Plain data shared by the store modules: fixed-capacity strings, enums, store inputs, host commands, game events.
//! Nothing here allocates; every string is a `Str(N)` copied into the coordinator's own storage.

const std = @import("std");

pub const max_product_id = 64;
pub const max_transaction_id = 192;
pub const max_entitlement_id = 48;
pub const max_grant_id = 64;
pub const max_grants = 8;

/// A fixed-capacity byte string stored inline. `slice()` borrows from the value, so keep the value alive and in place.
pub fn Str(comptime cap: usize) type {
    return struct {
        const Self = @This();
        pub const capacity = cap;
        const Len = std.math.IntFittingRange(0, cap);

        buf: [cap]u8 = undefined,
        len: Len = 0,

        pub fn from(s: []const u8) error{TooLong}!Self {
            var r: Self = .{};
            try r.set(s);
            return r;
        }

        pub fn set(self: *Self, s: []const u8) error{TooLong}!void {
            if (s.len > cap) return error.TooLong;
            @memcpy(self.buf[0..s.len], s);
            self.len = @intCast(s.len);
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }

        pub fn eql(self: *const Self, s: []const u8) bool {
            return std.mem.eql(u8, self.slice(), s);
        }
    };
}

/// Sensitive bytes inline (a store receipt). The bytes sit inside a plain untagged union, which `{any}` prints as
/// `.{ ... }`, and `{f}` prints `<redacted>`, so a stray log line cannot leak them. Read through `reveal`.
pub fn Secret(comptime cap: usize) type {
    return struct {
        const Self = @This();
        pub const capacity = cap;
        const Len = std.math.IntFittingRange(0, cap);

        store: union { bytes: [cap]u8 } = .{ .bytes = @splat(0) },
        len: Len = 0,

        pub fn set(self: *Self, s: []const u8) error{TooLong}!void {
            if (s.len > cap) return error.TooLong;
            std.crypto.secureZero(u8, &self.store.bytes);
            @memcpy(self.store.bytes[0..s.len], s);
            self.len = @intCast(s.len);
        }

        pub fn reveal(self: *const Self) []const u8 {
            return self.store.bytes[0..self.len];
        }

        pub fn format(self: Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.writeAll(if (self.len == 0) "<empty>" else "<redacted>");
        }
    };
}

/// A borrowed byte slice that prints without its contents under `{any}` (see `Secret`). `{f}` prints its length.
pub const Hidden = struct {
    inner: union { s: []const u8 },

    pub fn of(s: []const u8) Hidden {
        return .{ .inner = .{ .s = s } };
    }

    pub fn bytes(self: Hidden) []const u8 {
        return self.inner.s;
    }

    pub fn format(self: Hidden, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("<{d} bytes>", .{self.inner.s.len});
    }
};

pub const ProductId = Str(max_product_id);
pub const TransactionId = Str(max_transaction_id);

pub const Platform = enum(u8) {
    google_play,
    app_store,
    /// Dev and tests only. A production server must reject this platform.
    fake,

    pub fn wireName(self: Platform) []const u8 {
        return switch (self) {
            .google_play => "google_play",
            .app_store => "app_store",
            .fake => "fake",
        };
    }
};

pub const ProductKind = enum(u8) {
    consumable,
    non_consumable,
    subscription,

    pub fn wireName(self: ProductKind) []const u8 {
        return @tagName(self);
    }
};

/// One sellable product. The kind decides how a validated transaction is finished: consumables are consumed,
/// the rest are acknowledged.
pub const Product = struct { id: []const u8, kind: ProductKind };

/// Where a transaction came from. Restored transactions are already finished in the store and are not finished again.
pub const Origin = enum(u8) {
    /// The player pressed buy and the coordinator launched the flow.
    purchase,
    /// Returned by the store's query of unfinished transactions (startup, `already_owned`, resume).
    unfinished,
    /// Returned by a restore request.
    restore,
    /// Arrived on its own: Ask to Buy approval, promo code, purchase made outside the app, a renewal.
    store_update,

    pub fn wireName(self: Origin) []const u8 {
        return @tagName(self);
    }
};

pub const StoreErrorKind = enum(u8) {
    unknown,
    network,
    billing_unavailable,
    item_unavailable,
    /// Play `ITEM_ALREADY_OWNED`: the coordinator asks the host for unfinished transactions to recover it.
    already_owned,
    developer_error,
    payment_declined,
    /// The coordinator refused the store's result (too large, malformed, no room) and freed the order. The store
    /// keeps the transaction unfinished, so it returns at the next query. `error_code` is 1 invalid result, 2 payload
    /// too large, 3 order table full.
    invalid_result,
};

/// What the host's store glue reports. Strings are read during the call only.
pub const StoreResult = struct {
    pub const Kind = enum {
        /// The store charged the player. Needs `transaction_id` and `payload`.
        purchased,
        /// Pending or deferred (Ask to Buy, slow payment method). `transaction_id` may be empty (StoreKit 2).
        pending,
        cancelled,
        failed,
    };
    kind: Kind,
    origin: Origin = .purchase,
    product_id: []const u8,
    /// Stable id of one store transaction. Play: `orderId`, or the purchase token when there is none. App Store:
    /// `transactionId`. Printable ASCII, no spaces.
    transaction_id: []const u8 = "",
    /// What the server verifies. Play: the purchase token. App Store: the signed transaction (JWS).
    payload: []const u8 = "",
    error_kind: StoreErrorKind = .unknown,
    /// The store's own code, for logs and bug reports.
    error_code: i32 = 0,
    /// Restore, unfinished and update results: the store already shows the transaction as acknowledged (Play
    /// `isAcknowledged`), so the coordinator does not acknowledge it again. A consumable is still consumed. Left false, a
    /// restored or unfinished non-consumable is acknowledged: Play refunds an unacknowledged purchase after 3 days, and a
    /// repeated finish is harmless.
    acknowledged: bool = false,
};

pub const FinishMode = enum(u8) {
    /// Consumable granted by the server: Play `consumeAsync`, StoreKit `finish()`.
    consume,
    /// Non-consumable or subscription granted by the server: Play `acknowledgePurchase`, StoreKit `finish()`.
    acknowledge,
    /// The server gave a final verdict that the transaction can never be granted (`not_purchased`, `refunded`,
    /// `token_replayed`): StoreKit `finish()` so it is not redelivered forever. On Play do nothing (never acknowledge
    /// or consume), so the store refunds the purchase automatically. Report the finish as done. Other rejections
    /// (`account_mismatch`, `bad_signature`, ...) are never finished: the order stalls so a server fix can still
    /// grant a paid purchase.
    discard_rejected,
};

/// Commands for the host's store glue. Drain with `Coordinator.nextCommand`.
pub const HostCommand = union(enum) {
    /// Start the store's purchase flow. `account_token` is the opaque per-account id the server issued (Play
    /// `obfuscatedAccountId`, StoreKit `appAccountToken`); empty when the game set none.
    launch_purchase: struct { product_id: ProductId, account_token: Str(64) },
    /// Finish (consume or acknowledge) one transaction, then call `onFinishResult`.
    finish: struct { transaction_id: TransactionId, product_id: ProductId, mode: FinishMode },
    /// Return every unfinished transaction as `StoreResult{ .origin = .unfinished }`, then call
    /// `onUnfinishedDone(true)`; if the store query itself failed, call `onUnfinishedDone(false)`.
    query_unfinished,
    /// Return the player's owned entitlements as `StoreResult{ .origin = .restore }`, then call `onRestoreDone(ok)`.
    restore_purchases,
};

pub const Grant = struct {
    entitlement: Str(max_entitlement_id) = .{},
    quantity: u32 = 1,
    /// Server wall-clock milliseconds, exactly as the server reported them. Null for permanent grants.
    expires_at_ms: ?i64 = null,
};

pub const GrantList = struct {
    items: [max_grants]Grant = undefined,
    len: u8 = 0,

    pub fn slice(self: *const GrantList) []const Grant {
        return self.items[0..self.len];
    }
};

pub const InvalidReason = enum(u8) {
    unknown,
    bad_signature,
    /// The transaction was already claimed by another account.
    token_replayed,
    account_mismatch,
    product_mismatch,
    refunded,
    not_purchased,
    malformed,
    unsupported_platform,

    pub fn fromWire(name: []const u8) InvalidReason {
        return std.meta.stringToEnum(InvalidReason, name) orelse .unknown;
    }

    /// A final store fact: the transaction can never be granted to anyone here, so it may be finished (iOS) or left
    /// to the store's own refund (Play). Every other reason may be a server or configuration fault.
    pub fn isFinal(self: InvalidReason) bool {
        return switch (self) {
            .not_purchased, .refunded, .token_replayed => true,
            else => false,
        };
    }
};

pub const RevokeReason = enum(u8) {
    unknown,
    refunded,
    chargeback,
    subscription_expired,
    fraud,

    pub fn fromWire(name: []const u8) RevokeReason {
        return std.meta.stringToEnum(RevokeReason, name) orelse .unknown;
    }
};

/// The server's message that a transaction was refunded or revoked. The coordinator never decides this itself.
pub const Revocation = struct {
    transaction_id: []const u8,
    product_id: []const u8,
    reason: RevokeReason = .unknown,
    /// Entitlement ids the server took back.
    entitlements: []const []const u8 = &.{},
};

/// Events for the game. Drain with `Coordinator.nextEvent`. A `granted` event is emitted once, after the store
/// finish. If the app dies after the finish but before the game applied and saved the grant, the order comes back as
/// `lost` (the store no longer holds the transaction): refresh the player's state from the server on `lost`. Apply
/// grants idempotently by `grant_id` anyway: a flaky store can redeliver a finished transaction, and the server then
/// answers `already_granted`.
pub const Event = union(enum) {
    started: struct { product: ProductId },
    /// Pending or deferred at the store; tracked until it resolves.
    deferred: struct { product: ProductId },
    cancelled: struct { product: ProductId },
    failed: struct { product: ProductId, error_kind: StoreErrorKind, error_code: i32 },
    /// The server validated and the store transaction is finished. `grants` is what the SERVER reported.
    granted: struct {
        product: ProductId,
        transaction_id: TransactionId,
        grant_id: Str(max_grant_id),
        already_granted: bool,
        origin: Origin,
        grants: GrantList,
    },
    /// The server explicitly rejected the transaction. Nothing was granted. `final` means the transaction was
    /// discarded (see `FinishMode.discard_rejected`); otherwise it stays tracked as `stalled` and `kick` asks the
    /// server again.
    rejected: struct { product: ProductId, transaction_id: TransactionId, reason: InvalidReason, final: bool },
    /// Retries ran out. The order stays tracked; `kick` tries again.
    stalled: struct { product: ProductId, transaction_id: TransactionId },
    revoked: struct { product: ProductId, transaction_id: TransactionId, reason: RevokeReason, entitlements: GrantList },
    /// A recovered order was not redelivered by the store, so it is gone. Ask the server for the player's state.
    lost: struct { product: ProductId, transaction_id: TransactionId },
    /// A deferred order (Ask to Buy, slow payment) was dropped: the store no longer lists it, or it outlived
    /// `Config.deferred_max_age_ms`. The product can be bought again.
    deferred_expired: struct { product: ProductId, transaction_id: TransactionId },
    /// The store reported a product the catalog does not list. It is left unfinished.
    unknown_product: struct { product: ProductId },
    restore_finished: struct { ok: bool, count: u16 },
};

/// Public order state, one per tracked order. See docs/store.md for the diagram.
pub const OrderState = enum(u8) {
    free,
    /// Waiting to emit `launch_purchase`.
    launch_ready,
    /// The store flow is running.
    launching,
    /// Pending at the store (Ask to Buy), tracked until it resolves.
    deferred,
    /// Loaded from the save; waiting for the store to redeliver the transaction.
    recovered,
    /// Needs a validation request (`nextRequest`).
    validate_ready,
    /// Request sent, waiting for the server.
    validating,
    /// Retry backoff after a failed or retry-later validation.
    validate_wait,
    finish_ready,
    finishing,
    finish_wait,
    /// Finished; waiting for room in the event queue.
    report_ready,
    /// Retries ran out; `kick` restarts it.
    stalled,
};

pub const OrderView = struct {
    product_id: []const u8,
    transaction_id: []const u8,
    state: OrderState,
    attempts: u8,
    /// Caller-clock time of the next retry while in a wait state, else 0.
    retry_at_ms: u64,
    origin: Origin,
};

/// A validation request for the network layer: POST `body` to `route` with `content_type`, add the session's bearer
/// header, and send `idempotency_key` as the `Idempotency-Key` header. Slices stay valid until the next
/// coordinator call (`body` lives in the caller's buffer).
pub const NetRequest = struct {
    id: u32,
    route: []const u8,
    /// The request body, which holds the store receipt: read it with `body.bytes()`.
    body: Hidden,
    content_type: []const u8 = "application/json",
    idempotency_key: []const u8,
};

pub const Backoff = struct {
    base_ms: u32 = 2_000,
    max_ms: u32 = 300_000,
    /// Failed attempts before an order goes `stalled`.
    max_attempts: u8 = 12,

    pub fn delay(self: Backoff, attempts: u8) u64 {
        const shift: u6 = @intCast(@min(@as(u8, 30), attempts -| 1));
        const d = @as(u64, self.base_ms) << shift;
        return @min(d, self.max_ms);
    }
};

pub const Routes = struct {
    validate: []const u8 = "/v1/store/validate",
};

pub const Config = struct {
    platform: Platform,
    /// Android application id. Sent to the server for Play validation.
    package_name: []const u8 = "",
    routes: Routes = .{},
    backoff: Backoff = .{},
    /// A validation request with no answer after this long counts as a transport failure.
    request_timeout_ms: u64 = 60_000,
    /// `query_unfinished` and `restore_purchases` with no `onUnfinishedDone` / `onRestoreDone` after this long count as
    /// failed (`ok = false`), so a store call that never answers cannot block later queries or the restore button.
    store_query_timeout_ms: u64 = 60_000,
    /// `beginPurchase` refuses an empty account token unless this is set. Without the token the server cannot bind the
    /// receipt to the account, so only dev builds and games with their own binding should set it.
    allow_empty_account_token: bool = false,
    /// The host's `query_unfinished` also reports pending purchases (Play `queryPurchasesAsync` does) as
    /// `.pending` results. A deferred order the completed query did not list is then expired. Leave false on iOS,
    /// where Ask to Buy results arrive through `Transaction.updates` only.
    query_lists_pending: bool = false,
    /// A deferred order older than this (caller clock, counted from this process) is expired. 0 disables. Recovered
    /// deferred orders count from the start-up query.
    deferred_max_age_ms: u64 = 3 * 24 * 3600 * 1000,
};

/// Compile-time capacities. Nothing allocates after `init`.
pub const Options = struct {
    max_orders: u16 = 8,
    max_commands: u16 = 16,
    max_events: u16 = 16,
    /// Longest store payload (Play token or StoreKit JWS) one order holds. A StoreKit 2 JWS carries the certificate
    /// chain in its header and runs about 6 to 8 KB.
    payload_bytes: u32 = 16 * 1024,
    /// Transaction ids of rejected transactions remembered (and saved) so a store that keeps redelivering them is
    /// not asked about again. Oldest forgotten first.
    max_rejected: u16 = 8,
    /// Scratch for parsing one server response.
    scratch_bytes: u32 = 16 * 1024,
};
