//! Store host: runs `gk_store`'s `HostCommand`s on the platform store and feeds the answers back (docs/store.md
//! "Wiring", docs/host.md "Store host"). One `Host` per game, any backend:
//!
//!   * Android: Play Billing through the Java glue (store_android.zig, host/android/glue/billing).
//!   * iOS: StoreKit 2 through the Swift glue (store_ios.zig, host/ios/GkStore.swift); unverified, no iOS SDK here.
//!   * Fake: a scripted store for desktop builds and agent scripts (`Fake`), selectable at runtime.
//!
//! The glue never calls into game state: callbacks enqueue records, and `pump` (the game thread, once a frame) drains
//! them into the coordinator. The host also keeps the product catalogue the store reported (localized price strings,
//! currency, micros) for the UI. It does not talk to the game server: validation requests stay the game's network
//! layer's job (`serveLocal` is a demo stand-in).

const std = @import("std");
const builtin = @import("builtin");
const gk_store = @import("gk_store");
const wire = @import("glue_wire.zig");

const is_android = builtin.abi.isAndroid();
const is_ios = builtin.os.tag == .ios;

const log = std.log.scoped(.gk_store_host);

pub const Str = gk_store.Str;
pub const FakeServer = gk_store.fake.FakeServer;
pub const ProductGrant = gk_store.fake.ProductGrant;

pub const max_products = 16;

/// One product with the store's own localized price. Strings are copies; the catalogue never dangles.
pub const ProductInfo = struct {
    id: Str(gk_store.types.max_product_id) = .{},
    kind: gk_store.ProductKind = .consumable,
    title: Str(96) = .{},
    /// Formatted by the store for the player's locale ("1,99 EUR"), what a buy button should show.
    price: Str(48) = .{},
    /// ISO 4217.
    currency: Str(8) = .{},
    price_micros: i64 = 0,
};

/// The longest prefix of `s` that is at most `max` bytes and does not end inside a UTF-8 sequence.
pub fn utf8Prefix(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    // A continuation byte (10xxxxxx) at `end` means the cut falls inside a code point: back up to its lead byte.
    while (end > 0 and s[end] & 0xC0 == 0x80) end -= 1;
    return s[0..end];
}

test "utf8Prefix never splits a code point" {
    try std.testing.expectEqualStrings("abc", utf8Prefix("abc", 5));
    try std.testing.expectEqualStrings("ab", utf8Prefix("abcd", 2));
    // "é" is two bytes: a cut after the first byte drops the whole character.
    try std.testing.expectEqualStrings("a", utf8Prefix("a\xc3\xa9b", 2));
    try std.testing.expectEqualStrings("a\xc3\xa9", utf8Prefix("a\xc3\xa9b", 3));
    // A 3-byte character cut after two bytes.
    try std.testing.expectEqualStrings("", utf8Prefix("\xe2\x82\xac", 2));
}

pub const Catalog = struct {
    items: [max_products]ProductInfo = @splat(.{}),
    len: usize = 0,

    pub fn slice(self: *const Catalog) []const ProductInfo {
        return self.items[0..self.len];
    }

    pub fn find(self: *const Catalog, id: []const u8) ?*const ProductInfo {
        for (self.items[0..self.len]) |*p| if (p.id.eql(id)) return p;
        return null;
    }

    fn update(self: *Catalog, view: wire.ProductView, kind: gk_store.ProductKind) void {
        var info: ProductInfo = .{ .kind = kind, .price_micros = view.micros };
        info.id.set(view.id) catch return;
        info.title.set(view.title) catch info.title.set(utf8Prefix(view.title, 96)) catch {};
        info.price.set(view.price) catch return;
        info.currency.set(view.currency) catch {};
        for (self.items[0..self.len]) |*p| if (p.id.eql(view.id)) {
            p.* = info;
            return;
        };
        if (self.len == max_products) return;
        self.items[self.len] = info;
        self.len += 1;
    }
};

// ---- fake backend -------------------------------------------------------------------------------------------

/// What the fake product list says about one product (the game supplies it; a real store reports its own).
pub const FakeProduct = struct { id: []const u8, title: []const u8, price: []const u8, currency: []const u8 = "USD", micros: i64 = 0 };

/// A scripted store: wraps `gk_store.fake.FakeStore` (success, cancel, pending then approve or decline, failure, already
/// owned, redelivery, refund bookkeeping) and adds the failures a host can see: a failing `query_unfinished` or restore
/// (`ok = false`), and a catalogue that fails to load. Pair it with `FakeServer` through `serveLocal`.
pub const Fake = struct {
    store: gk_store.fake.FakeStore = .{},
    products: []const FakeProduct = &.{},
    /// The next N unfinished queries answer `ok = false` with no results (billing client disconnected).
    query_failures: u8 = 0,
    /// The next N restores answer `ok = false`.
    restore_failures: u8 = 0,
    /// The next catalogue query fails.
    products_fail: bool = false,
    /// `query_unfinished` commands seen.
    queries: u32 = 0,
    owe_products: bool = false,
    product_cursor: usize = 0,
    owe_unfinished_fail: bool = false,
    owe_restore_fail: bool = false,
    /// Connection records the next polls report, in order (`dropConnection`, `restoreConnection`).
    owe_lost: bool = false,
    owe_ready: bool = false,

    /// The billing service went away (the glue reports `lost`).
    pub fn dropConnection(self: *Fake) void {
        self.owe_lost = true;
    }

    /// The billing service came back (the glue reports `ready`).
    pub fn restoreConnection(self: *Fake) void {
        self.owe_ready = true;
    }

    pub fn setBehavior(self: *Fake, behavior: gk_store.fake.FakeStore.Behavior) void {
        self.store.behavior = behavior;
    }

    fn bump(self: *Fake) bool {
        self.queries += 1;
        return true;
    }

    fn submit(self: *Fake, cmd: gk_store.HostCommand) void {
        switch (cmd) {
            .query_unfinished => if (self.bump() and self.query_failures > 0) {
                self.query_failures -= 1;
                self.owe_unfinished_fail = true;
            } else self.store.handle(cmd),
            .restore_purchases => if (self.restore_failures > 0) {
                self.restore_failures -= 1;
                self.owe_restore_fail = true;
            } else self.store.handle(cmd),
            else => self.store.handle(cmd),
        }
    }

    fn poll(self: *Fake, slot: *Slot) ?wire.StoreEvent {
        if (self.store.nextOut()) |out| {
            slot.fake_out = out;
            return switch (slot.fake_out) {
                .result => |*r| .{ .result = r.view() },
                .finish_done => |*f| .{ .finish_done = .{ .transaction_id = f.txn.slice(), .ok = f.ok } },
                .unfinished_done => .{ .unfinished_done = true },
                .restore_done => .{ .restore_done = true },
            };
        }
        if (self.owe_lost) {
            self.owe_lost = false;
            return .{ .connection = .{ .ready = false, .code = -1 } };
        }
        if (self.owe_ready) {
            self.owe_ready = false;
            return .{ .connection = .{ .ready = true, .code = 0 } };
        }
        if (self.owe_unfinished_fail) {
            self.owe_unfinished_fail = false;
            return .{ .unfinished_done = false };
        }
        if (self.owe_restore_fail) {
            self.owe_restore_fail = false;
            return .{ .restore_done = false };
        }
        if (self.owe_products) {
            if (self.products_fail) {
                self.owe_products = false;
                self.products_fail = false;
                return .{ .products_done = .{ .ok = false, .code = 2 } };
            }
            if (self.product_cursor < self.products.len) {
                const p = self.products[self.product_cursor];
                self.product_cursor += 1;
                return .{ .product = .{ .id = p.id, .kind = .inapp, .title = p.title, .price = p.price, .currency = p.currency, .micros = p.micros } };
            }
            self.owe_products = false;
            self.product_cursor = 0;
            return .{ .products_done = .{ .ok = true, .code = 0 } };
        }
        return null;
    }
};

/// Where `poll` keeps what it returns: events borrow from here until the next `poll`.
pub const Slot = struct {
    /// A record from the platform glue (UTF-8, see glue_wire.zig). 24 KiB holds the largest receipt (a 16 KiB payload).
    record: [24 * 1024]u8 = undefined,
    fake_out: gk_store.fake.FakeStore.Out = .unfinished_done,
};

pub const Backend = union(enum) {
    none,
    fake: *Fake,
    android: if (is_android) @import("store_android.zig").Backend else void,
    ios: if (is_ios) @import("store_ios.zig").Backend else void,
};

/// Whatever store this build ships with: Play Billing on Android, StoreKit on iOS, otherwise the given fake.
pub fn nativeBackend(fake: *Fake) Backend {
    if (is_android) return .{ .android = .{} };
    if (is_ios) return .{ .ios = .{} };
    // The fake is for desktop builds only; any other target gets no backend, never a scripted one.
    return switch (builtin.os.tag) {
        .linux, .macos, .windows => .{ .fake = fake },
        else => .none,
    };
}

pub const Host = struct {
    backend: Backend,
    catalog: Catalog = .{},
    /// The billing service answered (Play) or StoreKit is up. Informational: commands queue in the glue either way.
    connected: bool = false,
    /// null until the first catalogue query finished, then whether it succeeded.
    products_ok: ?bool = null,
    /// Records the glue sent that did not parse (dropped).
    dropped_records: u32 = 0,
    /// The connection was lost since it was last ready: its return re-queries unfinished transactions.
    lost_seen: bool = false,
    /// A re-query of unfinished transactions is wanted; it waits while a purchase sheet is open.
    requery_owed: bool = false,
    products: []const gk_store.Product = &.{},
    slot: Slot = .{},

    pub fn init(backend: Backend) Host {
        return .{ .backend = backend };
    }

    fn kindOf(self: *const Host, id: []const u8) gk_store.ProductKind {
        for (self.products) |p| if (std.mem.eql(u8, p.id, id)) return p.kind;
        return .consumable;
    }

    /// Starts the store with the game's catalogue (the same slice given to the coordinator) and asks for prices.
    pub fn start(self: *Host, products: []const gk_store.Product) void {
        self.products = products;
        switch (self.backend) {
            .none => {},
            .fake => |f| {
                f.owe_products = true;
                f.product_cursor = 0;
                self.connected = true;
            },
            .android => |*a| if (comptime is_android) a.start(products) catch |e| log.warn("billing start failed: {s}", .{@errorName(e)}),
            .ios => |*a| if (comptime is_ios) a.start(products) catch |e| log.warn("storekit start failed: {s}", .{@errorName(e)}),
        }
    }

    /// Asks the store for prices again (after a failed or empty answer).
    pub fn refreshProducts(self: *Host) void {
        self.products_ok = null;
        switch (self.backend) {
            .none => {},
            .fake => |f| {
                f.owe_products = true;
                f.product_cursor = 0;
            },
            .android => |*a| if (comptime is_android) a.queryProducts() catch {},
            .ios => |*a| if (comptime is_ios) a.queryProducts() catch {},
        }
    }

    fn submit(self: *Host, coord: anytype, cmd: gk_store.HostCommand, now: u64) void {
        const failed: anyerror!void = switch (self.backend) {
            .none => error.NoBackend,
            .fake => |f| blk: {
                f.submit(cmd);
                break :blk {};
            },
            .android => |*a| if (comptime is_android) a.submit(cmd) else error.NoBackend,
            .ios => |*a| if (comptime is_ios) a.submit(cmd) else error.NoBackend,
        };
        failed catch |e| {
            // The glue could not be reached: answer the coordinator so its orders move on instead of waiting for the
            // query timeout.
            log.warn("store command failed: {s}", .{@errorName(e)});
            switch (cmd) {
                .launch_purchase => |p| coord.onStoreResult(.{
                    .kind = .failed,
                    .product_id = p.product_id.slice(),
                    .error_kind = .billing_unavailable,
                }, now) catch {},
                .finish => |f| coord.onFinishResult(f.transaction_id.slice(), false, now),
                .query_unfinished => coord.onUnfinishedDone(false, now),
                .restore_purchases => coord.onRestoreDone(false, now),
            }
        };
    }

    fn poll(self: *Host) ?wire.StoreEvent {
        switch (self.backend) {
            .none => return null,
            .fake => |f| return f.poll(&self.slot),
            .android => |*a| if (comptime is_android) {
                const record = a.poll(&self.slot.record) catch |e| {
                    log.warn("store record dropped: {s}", .{@errorName(e)});
                    self.dropped_records += 1;
                    return null;
                } orelse return null;
                return self.parse(record);
            },
            .ios => |*a| if (comptime is_ios) {
                const record = a.poll(&self.slot.record) catch |e| {
                    log.warn("store record dropped: {s}", .{@errorName(e)});
                    self.dropped_records += 1;
                    return null;
                } orelse return null;
                return self.parse(record);
            },
        }
        return null;
    }

    fn parse(self: *Host, record: []const u8) ?wire.StoreEvent {
        return wire.parseStore(record) orelse {
            self.dropped_records += 1;
            log.warn("store record dropped: unreadable ({d} bytes)", .{record.len});
            return null;
        };
    }

    /// One game-thread step: runs the coordinator's host commands and feeds back every answer the platform has, until
    /// nothing moves. Call after `coord.tick(now)` each frame. `coord` is a `gk_store.Coordinator(...)` pointer.
    pub fn pump(self: *Host, coord: anytype, now: u64) void {
        var guard: u32 = 0;
        var moved = true;
        while (moved) {
            guard += 1;
            std.debug.assert(guard < 10_000);
            moved = false;
            while (coord.nextCommand()) |cmd| {
                moved = true;
                self.submit(coord, cmd, now);
            }
            if (self.flushRequery(coord, now)) moved = true;
            while (self.poll()) |event| {
                moved = true;
                switch (event) {
                    // A refused result was already handled by the coordinator (it freed the order and emitted `failed`).
                    .result => |r| coord.onStoreResult(r, now) catch |e| log.warn("store result refused: {s}", .{@errorName(e)}),
                    .finish_done => |f| coord.onFinishResult(f.transaction_id, f.ok, now),
                    .unfinished_done => |ok| coord.onUnfinishedDone(ok, now),
                    .restore_done => |ok| coord.onRestoreDone(ok, now),
                    .product => |p| self.catalog.update(p, switch (p.kind) {
                        .subs => .subscription,
                        .inapp => self.kindOf(p.id),
                    }),
                    .products_done => |d| {
                        self.products_ok = d.ok;
                        if (!d.ok) log.warn("product query failed (code {d})", .{d.code});
                    },
                    .connection => |c| {
                        self.connected = c.ready;
                        if (!c.ready) self.lost_seen = true //
                        else if (self.lost_seen) {
                            // The billing service came back: purchases made or approved while it was away (a pending
                            // purchase approved, a purchase finished in another app) are found by a fresh query, and a
                            // catalogue that failed to load is asked for again.
                            self.lost_seen = false;
                            self.requery_owed = true;
                            if (self.products_ok != true) self.refreshProducts();
                        }
                    },
                }
            }
        }
    }

    /// True while an order is between "launch the sheet" and the platform's answer. A re-query then can beat the
    /// purchase listener to the same purchase and leave the order launching, so it waits.
    fn sheetOpen(coord: anytype) bool {
        var i: usize = 0;
        while (i < coord.orderCount()) : (i += 1) {
            const o = coord.orderAt(i) orelse continue;
            if (o.state == .launch_ready or o.state == .launching) return true;
        }
        return false;
    }

    /// Runs a wanted re-query unless a purchase sheet is open (then `pump` retries once it closed).
    fn flushRequery(self: *Host, coord: anytype, now: u64) bool {
        if (!self.requery_owed or sheetOpen(coord)) return false;
        self.requery_owed = false;
        coord.startup(now);
        return true;
    }

    /// Call when the app returns to the foreground (`app.Event.foreground`): retries stalled orders now, asks the store
    /// for unfinished transactions again (a pending purchase may have been approved, or a purchase made outside the
    /// app) and reloads a catalogue that never loaded.
    pub fn onForeground(self: *Host, coord: anytype, now: u64) void {
        coord.kick(now);
        self.requery_owed = true;
        _ = self.flushRequery(coord, now);
        if (self.products_ok != true) self.refreshProducts();
        switch (self.backend) {
            // Play: a sheet that closed without an answer is ended after a grace period.
            .android => |*a| if (comptime is_android) a.onForeground() catch {},
            else => {},
        }
    }
};

/// Largest validation request the local server is handed: the payload (16 KiB) plus the request's own fields.
pub const serve_request_bytes = 20 * 1024;

/// Demo and test stand-in for the game server's validation route: answers every coordinator request with `server`.
/// Never ship it: set `server.accept_any_platform` only in demos that run a real store against no server.
pub fn serveLocal(coord: anytype, server: *FakeServer, now: u64) !void {
    var req_buf: [serve_request_bytes]u8 = undefined;
    var resp_buf: [2048]u8 = undefined;
    while (try coord.nextRequest(&req_buf, now)) |req| {
        const resp = server.respond(req.body.bytes(), &resp_buf);
        coord.onValidationResponse(req.id, resp.status, resp.body, now);
    }
}

/// Builds the `id=consumable|inapp|subs` list the Android and iOS glue take (`inapp` is a non-consumable). The glue needs
/// the kind: an acknowledged consumable is still unfinished (it must be consumed before it can be bought again).
pub fn productSpec(buf: []u8, products: []const gk_store.Product) error{NoSpaceLeft}![]const u8 {
    var w = std.Io.Writer.fixed(buf);
    for (products, 0..) |p, i| {
        w.print("{s}{s}={s}", .{ if (i == 0) "" else ",", p.id, switch (p.kind) {
            .consumable => "consumable",
            .non_consumable => "inapp",
            .subscription => "subs",
        } }) catch return error.NoSpaceLeft;
    }
    return w.buffered();
}
