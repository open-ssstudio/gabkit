//! Store host tests: the fake store host drives `gk_store`'s coordinator through `Host.pump`, covering every outcome the
//! real Play and StoreKit hosts report. The invariant each test keeps: the client never reports a grant before the
//! server validated it and the store transaction was finished.

const std = @import("std");
const gk_store = @import("gk_store");
const store = @import("../root.zig").store;
const wire = @import("../root.zig").glue_wire;

const testing = std.testing;

const products = [_]gk_store.Product{
    .{ .id = "gems_100", .kind = .consumable },
    .{ .id = "growth_fund", .kind = .non_consumable },
    .{ .id = "comfort_club", .kind = .subscription },
};
const grants = [_]store.ProductGrant{
    .{ .product = "gems_100", .entitlement = "gems", .quantity = 100 },
    .{ .product = "growth_fund", .entitlement = "growth_fund" },
    .{ .product = "comfort_club", .entitlement = "comfort_club" },
};
const listing = [_]store.FakeProduct{
    .{ .id = "gems_100", .title = "100 Gems", .price = "$0.99", .currency = "USD", .micros = 990_000 },
    .{ .id = "growth_fund", .title = "Growth Fund", .price = "4,99 EUR", .currency = "EUR", .micros = 4_990_000 },
};

const Coord = gk_store.Coordinator(.{});

const Rig = struct {
    fake: store.Fake = .{ .products = &listing },
    server: store.FakeServer = .{ .grants = &grants },
    host: store.Host = undefined,
    coord: Coord = undefined,

    fn init(self: *Rig) void {
        self.host = store.Host.init(.{ .fake = &self.fake });
        self.coord.initInPlace(.{ .platform = .fake, .allow_empty_account_token = true, .backoff = .{ .base_ms = 1000, .max_ms = 8000, .max_attempts = 4 } }, &products);
    }

    /// Runs the host and the local server until nothing moves.
    fn run(self: *Rig, now: u64) !void {
        for (0..6) |_| {
            self.coord.tick(now);
            self.host.pump(&self.coord, now);
            try store.serveLocal(&self.coord, &self.server, now);
        }
    }

    fn event(self: *Rig, comptime tag: std.meta.Tag(gk_store.Event)) !@FieldType(gk_store.Event, @tagName(tag)) {
        const ev = self.coord.nextEvent() orelse return error.NoEvent;
        return switch (ev) {
            tag => |p| p,
            else => error.WrongEvent,
        };
    }

    fn drain(self: *Rig) usize {
        var n: usize = 0;
        while (self.coord.nextEvent()) |_| n += 1;
        return n;
    }

    fn finishedInStore(self: *Rig, txn: []const u8) bool {
        for (self.fake.store.entries) |e| if (e.used and e.txn.eql(txn)) return e.finished;
        return false;
    }
};

test "purchase success: store, server, finish, then granted" {
    var rig: Rig = .{};
    rig.init();
    rig.host.start(&products);
    try rig.coord.beginPurchase("gems_100", "acct-1", 0);
    _ = try rig.event(.started);
    rig.host.pump(&rig.coord, 0);
    // The store charged but the server has not been asked: nothing may be granted yet.
    try testing.expect(rig.coord.nextEvent() == null);
    try testing.expectEqual(@as(u32, 0), rig.server.served);
    try rig.run(1);
    const granted = try rig.event(.granted);
    try testing.expectEqualStrings("gems_100", granted.product.slice());
    try testing.expectEqual(@as(u32, 1), rig.server.served);
    try testing.expect(rig.finishedInStore(granted.transaction_id.slice()));
    try testing.expectEqualStrings("gems", granted.grants.slice()[0].entitlement.slice());
    try testing.expectEqual(@as(usize, 0), rig.coord.orderCount());
}

test "purchase cancelled and failed leave no order behind" {
    var rig: Rig = .{};
    rig.init();
    rig.fake.setBehavior(.cancel);
    try rig.coord.beginPurchase("gems_100", "a", 0);
    try rig.run(1);
    _ = try rig.event(.started);
    _ = try rig.event(.cancelled);
    try testing.expectEqual(@as(usize, 0), rig.coord.orderCount());

    rig.fake.setBehavior(.fail);
    try rig.coord.beginPurchase("gems_100", "a", 2);
    try rig.run(3);
    _ = try rig.event(.started);
    const failed = try rig.event(.failed);
    try testing.expectEqual(gk_store.types.StoreErrorKind.network, failed.error_kind);
    try testing.expectEqual(@as(i32, 12), failed.error_code);
    try testing.expectEqual(@as(u32, 0), rig.server.served);
    try testing.expectEqual(@as(usize, 0), rig.coord.orderCount());
}

test "pending purchase is approved later and granted only then" {
    var rig: Rig = .{};
    rig.init();
    rig.fake.setBehavior(.pending_then_approve);
    try rig.coord.beginPurchase("growth_fund", "a", 0);
    try rig.run(1);
    _ = try rig.event(.started);
    _ = try rig.event(.deferred);
    try testing.expect(rig.coord.nextEvent() == null);
    try testing.expectEqual(@as(u32, 0), rig.server.served);
    rig.fake.store.approve();
    try rig.run(2);
    const granted = try rig.event(.granted);
    try testing.expectEqual(gk_store.Origin.purchase, granted.origin);
    try testing.expect(rig.finishedInStore(granted.transaction_id.slice()));
}

test "pending purchase declined by the approver is cancelled" {
    var rig: Rig = .{};
    rig.init();
    rig.fake.setBehavior(.pending_then_approve);
    try rig.coord.beginPurchase("growth_fund", "a", 0);
    try rig.run(1);
    _ = rig.drain();
    rig.fake.store.decline();
    try rig.run(2);
    _ = try rig.event(.cancelled);
    try testing.expectEqual(@as(u32, 0), rig.server.served);
    try testing.expectEqual(@as(usize, 0), rig.coord.orderCount());
}

test "an unfinished purchase is recovered at startup" {
    var rig: Rig = .{};
    rig.init();
    rig.server.mode = .unreachable_net; // charged, but the server cannot be reached: the order stays unfinished
    try rig.coord.beginPurchase("gems_100", "a", 0);
    try rig.run(1);
    try testing.expect(rig.finishedInStore("fake.1") == false);

    var again: Rig = .{};
    again.fake = rig.fake; // the store keeps the transaction across launches
    again.fake.products = &listing;
    again.init();
    again.coord.startup(10);
    try again.run(10);
    const granted = try again.event(.granted);
    try testing.expectEqual(gk_store.Origin.unfinished, granted.origin);
    try testing.expect(again.finishedInStore("fake.1"));
}

test "unfinished query failure (ok = false) sweeps nothing and kick retries it" {
    var rig: Rig = .{};
    rig.init();
    rig.server.mode = .unreachable_net;
    try rig.coord.beginPurchase("gems_100", "a", 0);
    try rig.run(1);

    var again: Rig = .{};
    again.fake = rig.fake;
    again.fake.products = &listing;
    again.fake.query_failures = 1;
    again.init();
    again.coord.startup(10);
    try again.run(10);
    try testing.expectEqual(@as(u32, 1), again.coord.stats.query_failures);
    try testing.expect(again.coord.nextEvent() == null);
    again.coord.kick(11);
    try again.run(11);
    _ = try again.event(.granted);
}

test "the billing service coming back re-queries unfinished transactions without a kick" {
    var rig: Rig = .{};
    rig.init();
    rig.server.mode = .unreachable_net;
    try rig.coord.beginPurchase("gems_100", "a", 0);
    try rig.run(1);

    var again: Rig = .{};
    again.fake = rig.fake;
    again.fake.products = &listing;
    again.fake.query_failures = 1; // the startup query hits a dead service
    again.init();
    again.host.start(&products);
    again.coord.startup(10);
    try again.run(10);
    try testing.expectEqual(@as(u32, 1), again.coord.stats.query_failures);
    try testing.expect(again.coord.nextEvent() == null);

    // The connection drops and returns: the host asks again on its own.
    again.fake.dropConnection();
    again.fake.restoreConnection();
    try again.run(11);
    _ = try again.event(.granted);
    try testing.expect(again.host.connected);
}

test "a ready connection that was never lost does not re-query" {
    var rig: Rig = .{};
    rig.init();
    rig.host.start(&products);
    try rig.run(1);
    const before = rig.fake.queries;
    rig.fake.restoreConnection();
    try rig.run(2);
    try testing.expectEqual(before, rig.fake.queries);
}

test "returning to the foreground retries, re-queries and reloads a failed catalogue" {
    var rig: Rig = .{};
    rig.init();
    rig.fake.products_fail = true;
    rig.fake.query_failures = 1;
    rig.host.start(&products);
    rig.coord.startup(0);
    try rig.run(1);
    try testing.expectEqual(@as(?bool, false), rig.host.products_ok);
    try testing.expectEqual(@as(u32, 1), rig.coord.stats.query_failures);
    rig.host.onForeground(&rig.coord, 5);
    try rig.run(5);
    try testing.expectEqual(@as(?bool, true), rig.host.products_ok);
    try testing.expect(rig.host.catalog.find("gems_100") != null);
}

test "foreground while the purchase sheet is open waits for the answer before it re-queries" {
    var rig: Rig = .{};
    rig.init();
    rig.host.start(&products);
    try rig.coord.beginPurchase("gems_100", "a", 0); // launch_ready: the sheet is about to open
    const before = rig.fake.queries;
    rig.host.onForeground(&rig.coord, 1);
    try testing.expectEqual(before, rig.fake.queries); // a query now could beat the purchase listener
    try testing.expect(rig.host.requery_owed);
    try rig.run(2); // the sheet answers, the order completes
    try testing.expect(!rig.host.requery_owed);
    try testing.expectEqual(before + 1, rig.fake.queries);
    _ = try rig.event(.started);
    _ = try rig.event(.granted);
}

test "restore returns owned non-consumables, and a failed restore reports not ok" {
    var rig: Rig = .{};
    rig.init();
    try rig.coord.beginPurchase("growth_fund", "a", 0);
    try rig.run(1);
    _ = try rig.event(.started);
    _ = try rig.event(.granted);

    rig.coord.restore(5);
    try rig.run(5);
    const g = try rig.event(.granted);
    try testing.expectEqual(gk_store.Origin.restore, g.origin);
    const done = try rig.event(.restore_finished);
    try testing.expect(done.ok);
    try testing.expectEqual(@as(u16, 1), done.count);

    rig.fake.restore_failures = 1;
    rig.coord.restore(6);
    try rig.run(6);
    const failed = try rig.event(.restore_finished);
    try testing.expect(!failed.ok);
}

test "a refund reaches the game as a server revocation event" {
    var rig: Rig = .{};
    rig.init();
    try rig.coord.beginPurchase("gems_100", "a", 0);
    try rig.run(1);
    const granted = blk: {
        _ = try rig.event(.started);
        break :blk try rig.event(.granted);
    };
    var body_buf: [512]u8 = undefined;
    const body = rig.server.refund(granted.transaction_id.slice(), &body_buf).?;
    rig.fake.store.markRefunded(granted.transaction_id.slice());
    var scratch: [1024]u8 = undefined;
    const rev = try gk_store.wire.parseRevocation(&scratch, body);
    try rig.coord.onServerRevocation(rev, 9);
    const revoked = try rig.event(.revoked);
    try testing.expectEqual(gk_store.types.RevokeReason.refunded, revoked.reason);
    try testing.expectEqualStrings(granted.transaction_id.slice(), revoked.transaction_id.slice());
}

test "a store that cannot be reached answers the coordinator instead of leaving orders waiting" {
    var rig: Rig = .{};
    rig.init();
    rig.host = store.Host.init(.none);
    try rig.coord.beginPurchase("gems_100", "a", 0);
    rig.coord.startup(0);
    rig.host.pump(&rig.coord, 0);
    _ = try rig.event(.started);
    const failed = try rig.event(.failed);
    try testing.expectEqual(gk_store.types.StoreErrorKind.billing_unavailable, failed.error_kind);
    try testing.expectEqual(@as(u32, 1), rig.coord.stats.query_failures);
}

test "the catalogue carries the store's localized prices; a failed query reports not ok" {
    var rig: Rig = .{};
    rig.init();
    rig.host.start(&products);
    rig.host.pump(&rig.coord, 0);
    try testing.expectEqual(@as(?bool, true), rig.host.products_ok);
    const gems = rig.host.catalog.find("gems_100").?;
    try testing.expectEqualStrings("$0.99", gems.price.slice());
    try testing.expectEqualStrings("USD", gems.currency.slice());
    try testing.expectEqual(@as(i64, 990_000), gems.price_micros);
    try testing.expectEqual(gk_store.ProductKind.consumable, gems.kind);
    try testing.expectEqual(gk_store.ProductKind.non_consumable, rig.host.catalog.find("growth_fund").?.kind);
    try testing.expect(rig.host.catalog.find("comfort_club") == null);

    rig.fake.products_fail = true;
    rig.host.refreshProducts();
    rig.host.pump(&rig.coord, 1);
    try testing.expectEqual(@as(?bool, false), rig.host.products_ok);
}

test "product spec lists id and type for the glue" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("gems_100=consumable,growth_fund=inapp,comfort_club=subs", try store.productSpec(&buf, &products));
}

test "records from the platform glue drive the coordinator exactly like the fake" {
    // The same bytes GkBilling.java and GkStore.swift produce, parsed and applied by hand.
    var rig: Rig = .{};
    rig.init();
    try rig.coord.beginPurchase("gems_100", "a", 0);
    _ = rig.coord.nextCommand().?;
    const ev = wire.parseStore("result\x1fpurchased\x1fpurchase\x1fgems_100\x1fGPA.3300\x1fplay-token\x1funknown\x1f0\x1f0").?;
    try rig.coord.onStoreResult(ev.result, 1);
    var buf: [4096]u8 = undefined;
    const req = (try rig.coord.nextRequest(&buf, 1)).?;
    try testing.expect(std.mem.indexOf(u8, req.body.bytes(), "GPA.3300") != null);
    try testing.expect(std.mem.indexOf(u8, req.body.bytes(), "play-token") != null);
}
