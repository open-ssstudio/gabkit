const std = @import("std");
const types = @import("types.zig");
const wire = @import("wire.zig");
const fake = @import("fake.zig");
const coordinator = @import("coordinator.zig");

const testing = std.testing;

const products = [_]types.Product{
    .{ .id = "gems_100", .kind = .consumable },
    .{ .id = "comfort_club", .kind = .subscription },
    .{ .id = "growth_fund", .kind = .non_consumable },
};
const grants = [_]fake.ProductGrant{
    .{ .product = "gems_100", .entitlement = "gems", .quantity = 100 },
    .{ .product = "comfort_club", .entitlement = "comfort_club" },
    .{ .product = "growth_fund", .entitlement = "growth_fund" },
};

const Coord = coordinator.Coordinator(.{});
const Drv = fake.Driver(Coord);

fn newCoord() Coord {
    return Coord.init(.{
        .platform = .fake,
        .allow_empty_account_token = true,
        .backoff = .{ .base_ms = 1000, .max_ms = 8000, .max_attempts = 4 },
    }, &products);
}

fn newPlayCoord() Coord {
    return Coord.init(.{ .platform = .google_play, .package_name = "com.example.game", .allow_empty_account_token = true }, &products);
}

fn newDriver() Drv {
    return .{ .server = .{ .grants = &grants } };
}

fn expectEvent(c: anytype, comptime tag: std.meta.Tag(types.Event)) !@FieldType(types.Event, @tagName(tag)) {
    const ev = c.nextEvent() orelse return error.NoEvent;
    return switch (ev) {
        tag => |p| p,
        else => error.WrongEvent,
    };
}

fn drainEvents(c: *Coord) usize {
    var n: usize = 0;
    while (c.nextEvent()) |_| n += 1;
    return n;
}

fn storePurchased(product: []const u8, txn: []const u8, origin: types.Origin) types.StoreResult {
    return .{ .kind = .purchased, .origin = origin, .product_id = product, .transaction_id = txn, .payload = "tok" };
}

test "purchase goes store, server, finish, then report; the client never grants first" {
    var c = newCoord();
    var d = newDriver();
    try c.beginPurchase("gems_100", "acct-9", 0);
    const started = try expectEvent(&c, .started);
    try testing.expectEqualStrings("gems_100", started.product.slice());

    // Step by hand to observe each stage.
    const launch = c.nextCommand().?.launch_purchase;
    try testing.expectEqualStrings("acct-9", launch.account_token.slice());
    try testing.expectEqual(types.OrderState.launching, c.orderFor("gems_100").?.state);
    try c.onStoreResult(storePurchased("gems_100", "t1", .purchase), 10);
    try testing.expectEqual(types.OrderState.validate_ready, c.orderFor("gems_100").?.state);
    try testing.expect(c.nextEvent() == null); // nothing reported yet

    var buf: [8192]u8 = undefined;
    const req = (try c.nextRequest(&buf, 10)).?;
    try testing.expectEqualStrings("/v1/store/validate", req.route);
    try testing.expectEqualStrings("t1", req.idempotency_key);
    try testing.expect(try c.nextRequest(&buf, 10) == null); // in flight: not sent twice
    var rbuf: [1024]u8 = undefined;
    const resp = d.server.respond(req.body.bytes(), &rbuf);
    // Fake server sees platform fake; the body is valid wire JSON.
    c.onValidationResponse(req.id, resp.status, resp.body, 20);
    try testing.expect(c.nextEvent() == null); // server said valid, but the store is not finished yet
    const fin = c.nextCommand().?.finish;
    try testing.expectEqual(types.FinishMode.consume, fin.mode);
    try testing.expectEqualStrings("t1", fin.transaction_id.slice());
    c.onFinishResult("t1", true, 30);
    const g = try expectEvent(&c, .granted);
    try testing.expectEqualStrings("gems", g.grants.slice()[0].entitlement.slice());
    try testing.expectEqual(@as(u32, 100), g.grants.slice()[0].quantity);
    try testing.expect(!g.already_granted);
    try testing.expectEqual(@as(usize, 0), c.orderCount());
    try testing.expect(c.takeDirty());
}

test "non-consumables and subscriptions are acknowledged" {
    var c = newCoord();
    var d = newDriver();
    try c.beginPurchase("comfort_club", "", 0);
    try d.step(&c, 0);
    const g = try expectEvent(&c, .started);
    _ = g;
    const granted = try expectEvent(&c, .granted);
    try testing.expectEqualStrings("comfort_club", granted.grants.slice()[0].entitlement.slice());
    // the fake store recorded the finish
    try testing.expect(d.store.entries[0].finished);
}

test "cancel and failure free the order; a double tap is busy" {
    var c = newCoord();
    var d = newDriver();
    try c.beginPurchase("gems_100", "", 0);
    try testing.expectError(error.ProductBusy, c.beginPurchase("gems_100", "", 0));
    try testing.expectError(error.UnknownProduct, c.beginPurchase("nope", "", 0));
    d.store.behavior = .cancel;
    try d.step(&c, 0);
    _ = try expectEvent(&c, .started);
    _ = try expectEvent(&c, .cancelled);
    try testing.expectEqual(@as(usize, 0), c.orderCount());

    d.store.behavior = .fail;
    try c.beginPurchase("gems_100", "", 1);
    try d.step(&c, 1);
    _ = try expectEvent(&c, .started);
    const f = try expectEvent(&c, .failed);
    try testing.expectEqual(types.StoreErrorKind.network, f.error_kind);
    try testing.expectEqual(@as(i32, 12), f.error_code);
}

test "already owned asks the host for unfinished transactions and recovers the purchase" {
    var c = newCoord();
    var d = newDriver();
    // A previous session bought and never finished.
    try c.beginPurchase("gems_100", "", 0);
    d.server.mode = .unreachable_net;
    try d.step(&c, 0);
    try testing.expectEqual(types.OrderState.validate_wait, c.orderFor("gems_100").?.state);
    // Fresh process, the table lost; the store still holds the unfinished transaction.
    var c2 = newCoord();
    d.server.mode = .ok;
    d.store.behavior = .already_owned;
    try c2.beginPurchase("gems_100", "", 100);
    try d.step(&c2, 100);
    _ = try expectEvent(&c2, .started);
    const f = try expectEvent(&c2, .failed);
    try testing.expectEqual(types.StoreErrorKind.already_owned, f.error_kind);
    const g = try expectEvent(&c2, .granted);
    try testing.expectEqual(types.Origin.unfinished, g.origin);
}

test "pending then approve: tracked until resolved, validated after approval" {
    var c = newCoord();
    var d = newDriver();
    d.store.behavior = .pending_then_approve;
    try c.beginPurchase("growth_fund", "", 0);
    try d.step(&c, 0);
    _ = try expectEvent(&c, .started);
    _ = try expectEvent(&c, .deferred);
    try testing.expectEqual(types.OrderState.deferred, c.orderFor("growth_fund").?.state);
    try testing.expectEqual(@as(u32, 0), d.server.served);
    d.store.approve();
    try d.step(&c, 5);
    const g = try expectEvent(&c, .granted);
    try testing.expectEqual(types.Origin.purchase, g.origin);
    try testing.expectEqual(@as(u32, 1), d.server.served);
}

test "pending declined frees the order" {
    var c = newCoord();
    var d = newDriver();
    d.store.behavior = .pending_then_approve;
    try c.beginPurchase("growth_fund", "", 0);
    try d.step(&c, 0);
    _ = drainEvents(&c);
    d.store.decline();
    try d.step(&c, 1);
    _ = try expectEvent(&c, .cancelled);
    try testing.expectEqual(@as(usize, 0), c.orderCount());
}

test "duplicate store callbacks are idempotent" {
    var c = newCoord();
    var buf: [8192]u8 = undefined;
    try c.beginPurchase("gems_100", "", 0);
    _ = c.nextCommand();
    try c.onStoreResult(storePurchased("gems_100", "t1", .purchase), 1);
    try c.onStoreResult(storePurchased("gems_100", "t1", .unfinished), 1);
    try testing.expectEqual(@as(usize, 1), c.orderCount());
    const req = (try c.nextRequest(&buf, 1)).?;
    try c.onStoreResult(storePurchased("gems_100", "t1", .unfinished), 2); // while validating
    try testing.expect(try c.nextRequest(&buf, 2) == null);
    try testing.expectEqual(@as(u32, 2), c.stats.duplicates);
    c.onValidationResponse(req.id, 200, "{\"v\":1,\"status\":\"valid\",\"transaction_id\":\"t1\",\"product_id\":\"gems_100\",\"grant_id\":\"g1\",\"entitlements\":[{\"id\":\"gems\",\"quantity\":100}]}", 3);
    _ = c.nextCommand();
    // Duplicate after validation, before finish completes.
    try c.onStoreResult(storePurchased("gems_100", "t1", .unfinished), 3);
    try testing.expectEqual(@as(u32, 3), c.stats.duplicates);
    // A stale or repeated response is ignored.
    c.onValidationResponse(req.id, 200, "{\"v\":1,\"status\":\"valid\",\"transaction_id\":\"t1\",\"product_id\":\"gems_100\",\"grant_id\":\"g1\"}", 4);
    try testing.expectEqual(@as(u32, 1), c.stats.stale);
    c.onFinishResult("t1", true, 5);
    c.onFinishResult("t1", true, 5);
    try testing.expectEqual(@as(u32, 2), c.stats.stale);
    _ = try expectEvent(&c, .started);
    _ = try expectEvent(&c, .granted);
    try testing.expect(c.nextEvent() == null); // exactly one grant
}

test "retry later backs off, is bounded, and stalls until kicked" {
    var c = newCoord();
    var d = newDriver();
    d.server.mode = .retry_later;
    try c.beginPurchase("gems_100", "", 0);
    try d.step(&c, 0);
    var v = c.orderFor("gems_100").?;
    try testing.expectEqual(types.OrderState.validate_wait, v.state);
    try testing.expectEqual(@as(u64, 1000), v.retry_at_ms); // attempt 1: base delay (server hint 1000 ms)
    c.tick(999);
    try d.step(&c, 999);
    try testing.expectEqual(@as(u32, 1), d.server.served); // not before retry_at
    c.tick(1000);
    try d.step(&c, 1000);
    try testing.expectEqual(@as(u32, 2), d.server.served);
    v = c.orderFor("gems_100").?;
    try testing.expectEqual(@as(u64, 1000 + 2000), v.retry_at_ms); // doubled
    c.tick(3000);
    try d.step(&c, 3000);
    c.tick(7000);
    try d.step(&c, 7000);
    try testing.expectEqual(types.OrderState.stalled, c.orderFor("gems_100").?.state);
    _ = try expectEvent(&c, .started);
    _ = try expectEvent(&c, .stalled);
    // Stalled orders stay tracked and persisted, and do not retry on their own.
    c.tick(1_000_000);
    try testing.expectEqual(@as(u32, 4), d.server.served);
    d.server.mode = .ok;
    c.kick(2_000_000);
    try d.step(&c, 2_000_000);
    _ = try expectEvent(&c, .granted);
}

test "backoff delay is capped" {
    const b: types.Backoff = .{ .base_ms = 1000, .max_ms = 8000 };
    try testing.expectEqual(@as(u64, 1000), b.delay(1));
    try testing.expectEqual(@as(u64, 4000), b.delay(3));
    try testing.expectEqual(@as(u64, 8000), b.delay(9));
    try testing.expectEqual(@as(u64, 8000), b.delay(255));
}

test "transient failures retry then succeed" {
    var c = newCoord();
    var d = newDriver();
    d.server.fail_next = 2;
    try c.beginPurchase("gems_100", "", 0);
    try d.step(&c, 0);
    c.tick(1000);
    try d.step(&c, 1000);
    c.tick(3000);
    try d.step(&c, 3000);
    _ = try expectEvent(&c, .started);
    _ = try expectEvent(&c, .granted);
}

test "only an explicit server rejection rejects; a 404 or garbage retries" {
    var c = newCoord();
    var buf: [8192]u8 = undefined;
    try c.beginPurchase("gems_100", "", 0);
    _ = c.nextCommand();
    try c.onStoreResult(storePurchased("gems_100", "t1", .purchase), 0);
    var req = (try c.nextRequest(&buf, 0)).?;
    c.onValidationResponse(req.id, 404, "<html>not found</html>", 0);
    try testing.expectEqual(types.OrderState.validate_wait, c.orderFor("gems_100").?.state);
    c.kick(1);
    req = (try c.nextRequest(&buf, 1)).?;
    c.onValidationResponse(req.id, 200, "{\"v\":1,\"status\":\"invalid\",\"reason\":\"token_replayed\"}", 1);
    const fin = c.nextCommand().?.finish;
    try testing.expectEqual(types.FinishMode.discard_rejected, fin.mode);
    c.onFinishResult("t1", true, 2);
    _ = try expectEvent(&c, .started);
    const r = try expectEvent(&c, .rejected);
    try testing.expectEqual(types.InvalidReason.token_replayed, r.reason);
    try testing.expectEqual(@as(usize, 0), c.orderCount());
}

test "an invalid verdict behind a 5xx or 401 is still a retry" {
    var scratch: [1024]u8 = undefined;
    for ([_]u16{ 0, 401, 429, 500, 503 }) |status| {
        const v = wire.parseValidation(&scratch, status, "{\"v\":1,\"status\":\"invalid\",\"reason\":\"x\"}");
        try testing.expect(v == .retry);
    }
    try testing.expect(wire.parseValidation(&scratch, 200, "{\"v\":2,\"status\":\"valid\"}") == .retry);
    try testing.expect(wire.parseValidation(&scratch, 500, "{\"v\":1,\"status\":\"valid\"}") == .retry);
    const retry = wire.parseValidation(&scratch, 429, "{\"v\":1,\"status\":\"retry\",\"retry_after_ms\":5000}");
    try testing.expectEqual(@as(?u64, 5000), retry.retry);
    try testing.expect(wire.parseValidation(&scratch, 200, "") == .retry);
    // A response too large for the scratch buffer retries instead of crashing.
    var tiny: [8]u8 = undefined;
    try testing.expect(wire.parseValidation(&tiny, 200, "{\"v\":1,\"status\":\"valid\",\"entitlements\":[{\"id\":\"a\"}]}") == .retry);
}

test "a verdict about another transaction is never a grant" {
    var c = newCoord();
    var buf: [8192]u8 = undefined;
    try c.beginPurchase("gems_100", "", 0);
    _ = c.nextCommand();
    try c.onStoreResult(storePurchased("gems_100", "t1", .purchase), 0);
    const req = (try c.nextRequest(&buf, 0)).?;
    c.onValidationResponse(req.id, 200, "{\"v\":1,\"status\":\"valid\",\"transaction_id\":\"other\",\"product_id\":\"gems_100\",\"grant_id\":\"g\",\"entitlements\":[{\"id\":\"gems\"}]}", 0);
    try testing.expectEqual(types.OrderState.validate_wait, c.orderFor("gems_100").?.state);
    try testing.expect(c.nextCommand() == null);
}

test "a lost response times out into a retry" {
    var c = newCoord();
    var buf: [8192]u8 = undefined;
    try c.beginPurchase("gems_100", "", 0);
    _ = c.nextCommand();
    try c.onStoreResult(storePurchased("gems_100", "t1", .purchase), 0);
    _ = (try c.nextRequest(&buf, 0)).?;
    c.tick(59_999);
    try testing.expectEqual(types.OrderState.validating, c.orderFor("gems_100").?.state);
    c.tick(60_000);
    try testing.expectEqual(types.OrderState.validate_wait, c.orderFor("gems_100").?.state);
}

test "finish failures retry, and exhaust to stalled in the finish stage" {
    var c = newCoord();
    var d = newDriver();
    d.store.fail_finishes = 2;
    try c.beginPurchase("gems_100", "", 0);
    try d.step(&c, 0);
    try testing.expectEqual(types.OrderState.finish_wait, c.orderFor("gems_100").?.state);
    c.tick(1000);
    try d.step(&c, 1000);
    c.tick(3000);
    try d.step(&c, 3000);
    _ = try expectEvent(&c, .started);
    _ = try expectEvent(&c, .granted);

    // Persistent finish failure.
    var c2 = newCoord();
    d.store.fail_finishes = 100;
    try c2.beginPurchase("gems_100", "", 0);
    var now: u64 = 0;
    for (0..6) |_| {
        try d.step(&c2, now);
        now += 10_000;
        c2.tick(now);
    }
    try testing.expectEqual(types.OrderState.stalled, c2.orderFor("gems_100").?.state);
    d.store.fail_finishes = 0;
    c2.kick(now);
    try d.step(&c2, now);
    _ = try expectEvent(&c2, .started);
    _ = try expectEvent(&c2, .stalled);
    const g = try expectEvent(&c2, .granted);
    try testing.expectEqualStrings("gems", g.grants.slice()[0].entitlement.slice());
}

test "an app kill between store purchased and server granted recovers" {
    var d = newDriver();
    var save_buf: [Coord.max_save_bytes]u8 = undefined;
    var saved: []const u8 = undefined;
    {
        var c = newCoord();
        try c.beginPurchase("gems_100", "", 0);
        d.server.mode = .unreachable_net; // the server never answers before the kill
        try d.step(&c, 0);
        try testing.expect(c.takeDirty());
        saved = try c.save(&save_buf);
    }
    // New process: load, startup, the store redelivers its unfinished transaction.
    var c = newCoord();
    try c.load(saved);
    try testing.expectEqual(types.OrderState.recovered, c.orderFor("gems_100").?.state);
    d.server.mode = .ok;
    c.startup(1000);
    try d.step(&c, 1000);
    const g = try expectEvent(&c, .granted);
    try testing.expectEqualStrings("gems_100", g.product.slice());
    try testing.expectEqual(@as(usize, 0), c.orderCount());
}

test "a kill after the server granted but before finish revalidates idempotently" {
    var d = newDriver();
    var save_buf: [Coord.max_save_bytes]u8 = undefined;
    var saved: []const u8 = undefined;
    {
        var c = newCoord();
        try c.beginPurchase("gems_100", "", 0);
        d.store.fail_finishes = 100; // the finish never lands
        try d.step(&c, 0);
        saved = try c.save(&save_buf);
        try testing.expectEqual(@as(u32, 1), d.server.served);
    }
    var c = newCoord();
    try c.load(saved);
    d.store.fail_finishes = 0;
    c.startup(10);
    try d.step(&c, 10);
    const g = try expectEvent(&c, .granted);
    try testing.expect(g.already_granted);
    try testing.expectEqual(@as(u32, 2), d.server.served);
}

test "recovered orders the store no longer has are reported lost; deferred ones stay" {
    var d = newDriver();
    var save_buf: [Coord.max_save_bytes]u8 = undefined;
    var saved: []const u8 = undefined;
    {
        var c = newCoord();
        d.store.behavior = .pending_then_approve;
        try c.beginPurchase("growth_fund", "", 0);
        try d.step(&c, 0);
        d.server.mode = .unreachable_net;
        d.store.behavior = .success;
        try c.beginPurchase("gems_100", "", 0);
        try d.step(&c, 0);
        saved = try c.save(&save_buf);
        try testing.expectEqual(@as(usize, 2), c.orderCount());
    }
    var c = newCoord();
    try c.load(saved);
    var d2 = newDriver(); // a store that remembers nothing
    c.startup(0);
    try d2.step(&c, 0);
    const lost = try expectEvent(&c, .lost);
    try testing.expectEqualStrings("gems_100", lost.product.slice());
    try testing.expectEqual(types.OrderState.deferred, c.orderFor("growth_fund").?.state);
    try testing.expectEqual(@as(usize, 1), c.orderCount());
}

test "restore validates owned entitlements without finishing, and never restores consumables" {
    var c = newCoord();
    var d = newDriver();
    try c.beginPurchase("growth_fund", "", 0);
    try d.step(&c, 0);
    _ = drainEvents(&c);
    // Reinstall: new coordinator, the store still reports the owned item.
    var c2 = newCoord();
    c2.restore(10);
    try d.step(&c2, 10);
    const g = try expectEvent(&c2, .granted);
    try testing.expectEqual(types.Origin.restore, g.origin);
    try testing.expect(g.already_granted);
    const done = try expectEvent(&c2, .restore_finished);
    try testing.expect(done.ok);
    try testing.expectEqual(@as(u16, 1), done.count);
    // A consumable result from a restore is dropped.
    try c2.onStoreResult(storePurchased("gems_100", "x", .restore), 11);
    try testing.expectEqual(@as(usize, 0), c2.orderCount());
}

test "refunds arrive from the server only, as events, without touching orders" {
    var c = newCoord();
    var d = newDriver();
    try c.beginPurchase("gems_100", "", 0);
    try d.step(&c, 0);
    _ = drainEvents(&c);
    var rbuf: [512]u8 = undefined;
    const body = d.server.refund("fake.1", &rbuf).?;
    var scratch: [1024]u8 = undefined;
    const rev = try wire.parseRevocation(&scratch, body);
    try c.onServerRevocation(rev, 5);
    const r = try expectEvent(&c, .revoked);
    try testing.expectEqual(types.RevokeReason.refunded, r.reason);
    try testing.expectEqualStrings("fake.1", r.transaction_id.slice());
    // The refunded transaction cannot be granted again.
    d.server.account = 1;
    var c2 = newCoord();
    try c2.onStoreResult(storePurchased("gems_100", "fake.1", .store_update), 6);
    try d.step(&c2, 6);
    const rej = try expectEvent(&c2, .rejected);
    try testing.expectEqual(types.InvalidReason.refunded, rej.reason);
    try testing.expectError(error.Malformed, wire.parseRevocation(&scratch, "{\"v\":1}"));
}

test "a transaction replayed by another account is rejected" {
    var c = newCoord();
    var d = newDriver();
    try c.beginPurchase("gems_100", "", 0);
    try d.step(&c, 0);
    _ = drainEvents(&c);
    d.server.account = 2;
    var c2 = newCoord();
    try c2.onStoreResult(storePurchased("gems_100", "fake.1", .unfinished), 1);
    try d.step(&c2, 1);
    const r = try expectEvent(&c2, .rejected);
    try testing.expectEqual(types.InvalidReason.token_replayed, r.reason);
}

test "unknown products and malformed store results are refused" {
    var c = newCoord();
    try c.onStoreResult(storePurchased("mystery", "t", .unfinished), 0);
    const u = try expectEvent(&c, .unknown_product);
    try testing.expectEqualStrings("mystery", u.product.slice());
    try testing.expectEqual(@as(usize, 0), c.orderCount());
    try testing.expectError(error.InvalidResult, c.onStoreResult(.{ .kind = .purchased, .product_id = "gems_100", .transaction_id = "", .payload = "p" }, 0));
    try testing.expectError(error.InvalidResult, c.onStoreResult(.{ .kind = .purchased, .product_id = "gems_100", .transaction_id = "has space", .payload = "p" }, 0));
    try testing.expectError(error.InvalidResult, c.onStoreResult(.{ .kind = .purchased, .product_id = "gems_100", .transaction_id = "t", .payload = "" }, 0));
    var big: [17 * 1024]u8 = @splat('a');
    try testing.expectError(error.PayloadTooLarge, c.onStoreResult(.{ .kind = .purchased, .product_id = "gems_100", .transaction_id = "t", .payload = &big }, 0));
}

test "a full order table errors without losing the store's transaction" {
    var c = Coordinator2.init(.{ .platform = .fake }, &products);
    try c.onStoreResult(storePurchased("gems_100", "a", .unfinished), 0);
    try c.onStoreResult(storePurchased("gems_100", "b", .unfinished), 0);
    try testing.expectError(error.OrderTableFull, c.onStoreResult(storePurchased("gems_100", "c", .unfinished), 0));
}
const Coordinator2 = coordinator.Coordinator(.{ .max_orders = 2 });

test "a full event queue holds the grant instead of dropping it" {
    const Tiny = coordinator.Coordinator(.{ .max_events = 1, .max_commands = 4 });
    var c = Tiny.init(.{ .platform = .fake }, &products);
    var buf: [8192]u8 = undefined;
    try c.onStoreResult(storePurchased("growth_fund", "t1", .unfinished), 0);
    // The `started`-less path: occupy the only event slot first.
    try c.onStoreResult(.{ .kind = .pending, .product_id = "comfort_club" }, 0);
    const req = (try c.nextRequest(&buf, 0)).?;
    c.onValidationResponse(req.id, 200, "{\"v\":1,\"status\":\"valid\",\"transaction_id\":\"t1\",\"product_id\":\"growth_fund\",\"grant_id\":\"g\",\"entitlements\":[{\"id\":\"growth_fund\"}]}", 0);
    _ = c.nextCommand();
    c.onFinishResult("t1", true, 0);
    try testing.expectEqual(types.OrderState.report_ready, c.orderFor("growth_fund").?.state);
    _ = c.nextEvent(); // the deferred event frees the slot
    c.tick(1);
    const ev = c.nextEvent().?;
    try testing.expect(ev == .granted);
}

test "wire request vectors: Google Play and App Store" {
    var out: [1024]u8 = undefined;
    const play = try wire.writeRequest(&out, .{
        .platform = .google_play,
        .package_name = "com.example.game",
        .product_id = "gems_100",
        .transaction_id = "GPA.3333-1111-2222-12345",
        .kind = .consumable,
        .origin = .purchase,
        .payload = "opaque-purchase-token.AO39",
    });
    try testing.expectEqualStrings(
        "{\"v\":1,\"platform\":\"google_play\",\"product_id\":\"gems_100\",\"transaction_id\":\"GPA.3333-1111-2222-12345\"," ++
            "\"kind\":\"consumable\",\"origin\":\"purchase\",\"package\":\"com.example.game\",\"purchase_token\":\"opaque-purchase-token.AO39\"}",
        play,
    );
    const apple = try wire.writeRequest(&out, .{
        .platform = .app_store,
        .package_name = "",
        .product_id = "comfort_club",
        .transaction_id = "2000000123456789",
        .kind = .subscription,
        .origin = .restore,
        .payload = "eyJhbGciOiJFUzI1NiJ9.eyJ0IjoxfQ.c2ln",
    });
    try testing.expectEqualStrings(
        "{\"v\":1,\"platform\":\"app_store\",\"product_id\":\"comfort_club\",\"transaction_id\":\"2000000123456789\"," ++
            "\"kind\":\"subscription\",\"origin\":\"restore\",\"signed_transaction\":\"eyJhbGciOiJFUzI1NiJ9.eyJ0IjoxfQ.c2ln\"}",
        apple,
    );
    var small: [10]u8 = undefined;
    try testing.expectError(error.BufferTooSmall, wire.writeRequest(&small, .{ .platform = .fake, .package_name = "", .product_id = "a", .transaction_id = "b", .kind = .consumable, .origin = .purchase, .payload = "p" }));
}

test "wire response vectors" {
    var scratch: [2048]u8 = undefined;
    const v = wire.parseValidation(&scratch, 200,
        \\{"v":1,"status":"valid","transaction_id":"t1","product_id":"gems_100","grant_id":"g1","already_granted":true,
        \\ "entitlements":[{"id":"gems","quantity":100},{"id":"vip","expires_at_ms":1893456000000}],"extra":1}
    );
    try testing.expectEqualStrings("g1", v.valid.grant_id);
    try testing.expect(v.valid.already_granted);
    try testing.expectEqual(@as(usize, 2), v.valid.entitlements.len);
    try testing.expectEqual(@as(?i64, 1893456000000), v.valid.entitlements[1].expires_at_ms);
    const inv = wire.parseValidation(&scratch, 403, "{\"v\":1,\"status\":\"invalid\",\"reason\":\"account_mismatch\"}");
    try testing.expectEqual(types.InvalidReason.account_mismatch, inv.invalid);
    const unk = wire.parseValidation(&scratch, 400, "{\"v\":1,\"status\":\"invalid\",\"reason\":\"never-heard-of-it\"}");
    try testing.expectEqual(types.InvalidReason.unknown, unk.invalid);
}

test "persistence format: golden bytes, round trip, and damage is detected" {
    var c = newCoord();
    var d = newDriver();
    d.store.behavior = .pending_then_approve;
    try c.beginPurchase("growth_fund", "", 0);
    try d.step(&c, 0);
    var buf: [Coord.max_save_bytes]u8 = undefined;
    const blob = try c.save(&buf);
    // Header (version 2), one entry (coarse 1 deferred, origin 0 purchase), an empty rejected list, then a CRC32 of
    // everything before it.
    try testing.expectEqualSlices(u8, "GKSO\x02\x00\x01\x00\x01\x00\x0b\x06growth_fundfake.1\x00\x00", blob[0 .. blob.len - 4]);
    try testing.expectEqual(std.hash.Crc32.hash(blob[0 .. blob.len - 4]), std.mem.readInt(u32, blob[blob.len - 4 ..][0..4], .little));

    var c2 = newCoord();
    try c2.load(blob);
    try testing.expectEqual(types.OrderState.recovered, c2.orderFor("growth_fund").?.state);
    try testing.expectEqualStrings("fake.1", c2.orderFor("growth_fund").?.transaction_id);

    var bad: [Coord.max_save_bytes]u8 = undefined;
    @memcpy(bad[0..blob.len], blob);
    bad[12] ^= 1;
    var c3 = newCoord();
    try testing.expectError(error.CorruptData, c3.load(bad[0..blob.len]));
    try testing.expectError(error.CorruptData, c3.load(blob[0..5]));
    @memcpy(bad[0..blob.len], blob);
    bad[0] = 'X';
    try testing.expectError(error.CorruptData, c3.load(bad[0..blob.len]));
    @memcpy(bad[0..blob.len], blob);
    bad[4] = 9;
    try testing.expectError(error.VersionMismatch, c3.load(bad[0..blob.len]));
    // An empty table round-trips.
    var empty = newCoord();
    const eb = try empty.save(&buf);
    try testing.expectEqual(@as(usize, 14), eb.len);
    try c3.load(eb);
}

test "the table never holds a payload, grant or secret" {
    var c = newCoord();
    var buf: [8192]u8 = undefined;
    try c.beginPurchase("gems_100", "acct-secret", 0);
    _ = c.nextCommand();
    try c.onStoreResult(.{ .kind = .purchased, .product_id = "gems_100", .transaction_id = "t1", .payload = "SECRET-RECEIPT" }, 0);
    _ = try c.nextRequest(&buf, 0);
    var sbuf: [Coord.max_save_bytes]u8 = undefined;
    const blob = try c.save(&sbuf);
    try testing.expect(std.mem.indexOf(u8, blob, "SECRET") == null);
    try testing.expect(std.mem.indexOf(u8, blob, "acct-secret") == null);
}

test "fake store: redelivered callbacks do not double grant" {
    var c = newCoord();
    var d = newDriver();
    try c.beginPurchase("gems_100", "", 0);
    try d.step(&c, 0);
    d.store.redeliver("fake.1");
    try d.step(&c, 1);
    _ = try expectEvent(&c, .started);
    _ = try expectEvent(&c, .granted);
    // After the grant the order is gone, so a late redelivery of the same (finished) transaction re-validates
    // idempotently on the server and reports already_granted rather than granting twice.
    const again = try expectEvent(&c, .granted);
    try testing.expect(again.already_granted);
}

test "default footprint" {
    try testing.expect(@sizeOf(Coord) < 192 * 1024);
    std.debug.print("\nSIZE store {d}\n", .{@sizeOf(Coord)});
}

// ---- review fixes ------------------------------------------------------------------------------------------

const uuid = "6b0d8d3e-5b6a-4a2e-9b57-0f1c2d3e4f50";

fn validBody(txn: []const u8, product: []const u8, extra: []const u8) [256]u8 {
    var out: [256]u8 = @splat(0);
    _ = std.fmt.bufPrint(&out, "{{\"v\":1,\"status\":\"valid\",\"transaction_id\":\"{s}\",\"product_id\":\"{s}\",\"grant_id\":\"g-{s}\"{s}}}", .{ txn, product, txn, extra }) catch unreachable;
    return out;
}

fn cstr(buf: []const u8) []const u8 {
    return buf[0..std.mem.indexOfScalar(u8, buf, 0).?];
}

/// A StoreKit 2 signed transaction the way Apple builds it: a base64url header carrying the three-certificate x5c
/// chain, a claims object and an ES256 signature. About 7 KB.
fn buildJws(out: []u8) []const u8 {
    const enc = std.base64.url_safe_no_pad.Encoder;
    var header: [6000]u8 = undefined;
    var w = std.Io.Writer.fixed(&header);
    w.writeAll("{\"alg\":\"ES256\",\"x5c\":[") catch unreachable;
    for (0..3) |i| {
        if (i != 0) w.writeAll(",") catch unreachable;
        w.writeAll("\"") catch unreachable;
        for (0..1400) |_| w.writeAll("M") catch unreachable; // standard base64 DER of one certificate
        w.writeAll("\"") catch unreachable;
    }
    w.writeAll("]}") catch unreachable;
    var claims: [700]u8 = @splat('c');
    var sig: [64]u8 = @splat(0x5a);
    var n: usize = 0;
    n += enc.encode(out[n..], w.buffered()).len;
    out[n] = '.';
    n += 1;
    n += enc.encode(out[n..], &claims).len;
    out[n] = '.';
    n += 1;
    n += enc.encode(out[n..], &sig).len;
    return out[0..n];
}

test "a realistic StoreKit 2 JWS (x5c chain in the header) goes through the default order table" {
    var jws_buf: [16 * 1024]u8 = undefined;
    const jws = buildJws(&jws_buf);
    try testing.expect(jws.len > 6000 and jws.len < 10000);
    var c = Coord.init(.{ .platform = .app_store }, &products);
    try c.beginPurchase("gems_100", uuid, 0);
    _ = c.nextCommand();
    try c.onStoreResult(.{ .kind = .purchased, .product_id = "gems_100", .transaction_id = "2000000123456789", .payload = jws }, 1);
    var buf: [20 * 1024]u8 = undefined;
    const req = (try c.nextRequest(&buf, 1)).?;
    try testing.expect(req.body.bytes().len > jws.len);
    try testing.expect(std.mem.indexOf(u8, req.body.bytes(), jws) != null);
    const body = validBody("2000000123456789", "gems_100", ",\"entitlements\":[{\"id\":\"gems\",\"quantity\":100}]");
    c.onValidationResponse(req.id, 200, cstr(&body), 2);
    _ = c.nextCommand().?.finish;
    c.onFinishResult("2000000123456789", true, 3);
    _ = try expectEvent(&c, .started);
    _ = try expectEvent(&c, .granted);
}

test "a refused result frees the launching order with a failed event, and the product can be bought again" {
    var c = newCoord();
    try c.beginPurchase("gems_100", "", 0);
    _ = c.nextCommand();
    var big: [17 * 1024]u8 = @splat('a');
    try testing.expectError(error.PayloadTooLarge, c.onStoreResult(.{ .kind = .purchased, .product_id = "gems_100", .transaction_id = "t", .payload = &big }, 1));
    _ = try expectEvent(&c, .started);
    const f = try expectEvent(&c, .failed);
    try testing.expectEqual(types.StoreErrorKind.invalid_result, f.error_kind);
    try testing.expectEqual(@as(i32, 2), f.error_code);
    try testing.expectEqual(@as(usize, 0), c.orderCount());
    try c.beginPurchase("gems_100", "", 2);

    // A malformed purchased result for the open order is refused the same way.
    _ = c.nextCommand();
    try testing.expectError(error.InvalidResult, c.onStoreResult(.{ .kind = .purchased, .product_id = "gems_100", .transaction_id = "bad id", .payload = "p" }, 3));
    _ = try expectEvent(&c, .started);
    try testing.expectEqual(@as(i32, 1), (try expectEvent(&c, .failed)).error_code);
}

test "a refused restore result makes restore_finished report not ok" {
    var c = newCoord();
    c.restore(0);
    try testing.expect(c.nextCommand().? == .restore_purchases);
    var big: [17 * 1024]u8 = @splat('a');
    try testing.expectError(error.PayloadTooLarge, c.onStoreResult(.{ .kind = .purchased, .origin = .restore, .product_id = "growth_fund", .transaction_id = "t", .payload = &big }, 1));
    c.onRestoreDone(true, 2);
    const done = try expectEvent(&c, .restore_finished);
    try testing.expect(!done.ok);
    // The flag resets with the next restore.
    c.restore(3);
    c.onRestoreDone(true, 4);
    try testing.expect((try expectEvent(&c, .restore_finished)).ok);
}

test "only final rejections finish the transaction; the others stall for a server fix" {
    var c = newCoord();
    var buf: [8192]u8 = undefined;
    try c.beginPurchase("growth_fund", "", 0);
    _ = c.nextCommand();
    try c.onStoreResult(storePurchased("growth_fund", "t1", .purchase), 0);
    var req = (try c.nextRequest(&buf, 0)).?;
    c.onValidationResponse(req.id, 200, "{\"v\":1,\"status\":\"invalid\",\"reason\":\"account_mismatch\"}", 0);
    try testing.expect(c.nextCommand() == null); // never finished: the player paid
    try testing.expectEqual(types.OrderState.stalled, c.orderFor("growth_fund").?.state);
    _ = try expectEvent(&c, .started);
    const r = try expectEvent(&c, .rejected);
    try testing.expectEqual(types.InvalidReason.account_mismatch, r.reason);
    try testing.expect(!r.final);
    try testing.expect(c.takeDirty());
    // The server is fixed: kick asks again and the purchase is granted.
    c.kick(1);
    req = (try c.nextRequest(&buf, 1)).?;
    const body = validBody("t1", "growth_fund", ",\"entitlements\":[{\"id\":\"growth_fund\"}]");
    c.onValidationResponse(req.id, 200, cstr(&body), 1);
    try testing.expectEqual(types.FinishMode.acknowledge, c.nextCommand().?.finish.mode);
    c.onFinishResult("t1", true, 2);
    _ = try expectEvent(&c, .granted);

    // Final reasons discard.
    for ([_][]const u8{ "not_purchased", "refunded", "token_replayed" }, 0..) |reason, i| {
        var name: [8]u8 = undefined;
        const txn = try std.fmt.bufPrint(&name, "f{d}", .{i});
        try c.onStoreResult(storePurchased("growth_fund", txn, .store_update), 5);
        req = (try c.nextRequest(&buf, 5)).?;
        var rb: [128]u8 = undefined;
        c.onValidationResponse(req.id, 200, try std.fmt.bufPrint(&rb, "{{\"v\":1,\"status\":\"invalid\",\"reason\":\"{s}\"}}", .{reason}), 5);
        try testing.expectEqual(types.FinishMode.discard_rejected, c.nextCommand().?.finish.mode);
        c.onFinishResult(txn, true, 5);
        try testing.expect((try expectEvent(&c, .rejected)).final);
    }
    for ([_]types.InvalidReason{ .bad_signature, .account_mismatch, .product_mismatch, .unsupported_platform, .malformed, .unknown }) |reason| {
        try testing.expect(!reason.isFinal());
    }
}

test "beginPurchase needs the server-issued account token, shaped for the platform" {
    var apple = Coord.init(.{ .platform = .app_store }, &products);
    try testing.expectError(error.MissingAccountToken, apple.beginPurchase("gems_100", "", 0));
    try testing.expectError(error.InvalidAccountToken, apple.beginPurchase("gems_100", "acct-9", 0));
    try testing.expectError(error.InvalidAccountToken, apple.beginPurchase("gems_100", "6b0d8d3e5b6a4a2e9b570f1c2d3e4f5000000", 0));
    try apple.beginPurchase("gems_100", uuid, 0);
    try testing.expectEqual(@as(usize, 1), apple.orderCount());

    var play = Coord.init(.{ .platform = .google_play, .package_name = "p" }, &products);
    try testing.expectError(error.MissingAccountToken, play.beginPurchase("gems_100", "", 0));
    try testing.expectError(error.InvalidAccountToken, play.beginPurchase("gems_100", "has space", 0));
    const long: [65]u8 = @splat('a');
    try testing.expectError(error.InvalidAccountToken, play.beginPurchase("gems_100", &long, 0));
    try play.beginPurchase("gems_100", "acct-9", 0);
}

test "a deferred order the player abandoned is replaced by a new purchase" {
    var c = newCoord();
    var d = newDriver();
    d.store.behavior = .pending_then_approve;
    try c.beginPurchase("growth_fund", "", 0);
    try d.step(&c, 0);
    try testing.expectEqual(types.OrderState.deferred, c.orderFor("growth_fund").?.state);
    d.store.behavior = .success;
    try c.beginPurchase("growth_fund", "", 5);
    try testing.expectEqual(@as(usize, 1), c.orderCount());
    try testing.expectEqual(types.OrderState.launching, c.orderFor("growth_fund").?.state);
    // A purchase that is really under way still blocks a double tap.
    try testing.expectError(error.ProductBusy, c.beginPurchase("growth_fund", "", 6));
}

test "deferred orders the store no longer lists expire (Play query), live and after a restart" {
    const cfg: types.Config = .{ .platform = .fake, .allow_empty_account_token = true, .query_lists_pending = true };
    var d = newDriver();
    d.store.query_lists_pending = true;
    d.store.behavior = .pending_then_approve;
    var c = Coord.init(cfg, &products);
    try c.beginPurchase("growth_fund", "", 0);
    try d.step(&c, 0);
    _ = drainEvents(&c);
    // Still pending at the store: the query lists it and the order stays.
    c.startup(10);
    try d.step(&c, 10);
    try testing.expectEqual(types.OrderState.deferred, c.orderFor("growth_fund").?.state);
    // The request disappeared (declined or expired without a callback): the next completed query expires it.
    d.store.vanish();
    c.startup(20);
    try d.step(&c, 20);
    const ex = try expectEvent(&c, .deferred_expired);
    try testing.expectEqualStrings("growth_fund", ex.product.slice());
    try testing.expectEqual(@as(usize, 0), c.orderCount());
    d.store.behavior = .success;
    try c.beginPurchase("growth_fund", "", 30);

    // After a restart the recovered deferred order expires the same way.
    var d2 = newDriver();
    d2.store.behavior = .pending_then_approve;
    var c2 = Coord.init(cfg, &products);
    try c2.beginPurchase("growth_fund", "", 0);
    try d2.step(&c2, 0);
    var save_buf: [Coord.max_save_bytes]u8 = undefined;
    const blob = try c2.save(&save_buf);
    var c3 = Coord.init(cfg, &products);
    try c3.load(blob);
    var d3 = newDriver(); // the store remembers nothing
    d3.store.query_lists_pending = true;
    c3.startup(0);
    try d3.step(&c3, 0);
    _ = try expectEvent(&c3, .deferred_expired);
    try testing.expectEqual(@as(usize, 0), c3.orderCount());
}

test "deferred orders expire by age on the caller's clock" {
    var c = Coord.init(.{ .platform = .fake, .allow_empty_account_token = true, .deferred_max_age_ms = 5000 }, &products);
    var d = newDriver();
    d.store.behavior = .pending_then_approve;
    try c.beginPurchase("growth_fund", "", 1000);
    try d.step(&c, 1000);
    _ = drainEvents(&c);
    c.tick(5999);
    try testing.expectEqual(types.OrderState.deferred, c.orderFor("growth_fund").?.state);
    c.tick(6000);
    _ = try expectEvent(&c, .deferred_expired);
    try testing.expectEqual(@as(usize, 0), c.orderCount());
}

test "an approval binds to a recovered deferred order that had no transaction id" {
    var c = newCoord();
    var buf: [Coord.max_save_bytes]u8 = undefined;
    try c.onStoreResult(.{ .kind = .pending, .product_id = "growth_fund" }, 0); // StoreKit 2 gives no id while pending
    const blob = try c.save(&buf);
    var c2 = newCoord();
    try c2.load(blob);
    try testing.expectEqual(types.OrderState.recovered, c2.orderFor("growth_fund").?.state);
    try c2.onStoreResult(storePurchased("growth_fund", "t9", .store_update), 1);
    try testing.expectEqual(@as(usize, 1), c2.orderCount());
    try testing.expectEqual(types.OrderState.validate_ready, c2.orderFor("growth_fund").?.state);
    // A decline frees it too.
    var c3 = newCoord();
    try c3.load(blob);
    try c3.onStoreResult(.{ .kind = .cancelled, .product_id = "growth_fund" }, 2);
    try testing.expectEqual(@as(usize, 0), c3.orderCount());
}

fn withCrc(out: []u8, body: []const u8) []const u8 {
    @memcpy(out[0..body.len], body);
    std.mem.writeInt(u32, out[body.len..][0..4], std.hash.Crc32.hash(body), .little);
    return out[0 .. body.len + 4];
}

test "load is all or nothing" {
    var c = newCoord();
    var buf: [Coord.max_save_bytes]u8 = undefined;
    try c.onStoreResult(storePurchased("gems_100", "a", .unfinished), 0);
    try c.onStoreResult(storePurchased("growth_fund", "b", .unfinished), 0);
    const good = try c.save(&buf);

    // Valid CRC, valid entries, one stray byte before the CRC: refused, and nothing was loaded.
    var raw: [Coord.max_save_bytes + 8]u8 = undefined;
    var padded: [Coord.max_save_bytes + 8]u8 = undefined;
    @memcpy(raw[0 .. good.len - 4], good[0 .. good.len - 4]);
    raw[good.len - 4] = 0;
    const bad = withCrc(&padded, raw[0 .. good.len - 3]);
    var c2 = newCoord();
    try testing.expectError(error.CorruptData, c2.load(bad));
    try testing.expectEqual(@as(usize, 0), c2.orderCount());

    // A table that does not fit loads nothing, not a prefix.
    var small = Coordinator2.init(.{ .platform = .fake }, &products);
    try c.onStoreResult(storePurchased("gems_100", "c", .unfinished), 0);
    const three = try c.save(&buf);
    try testing.expectError(error.OrderTableFull, small.load(three));
    try testing.expectEqual(@as(usize, 0), small.orderCount());

    // A corrupt rejected list refuses the whole blob.
    var tail: [64]u8 = undefined;
    const head = good[0 .. good.len - 6]; // up to the rejected count
    @memcpy(tail[0..head.len], head);
    tail[head.len] = 1; // one rejected id ...
    tail[head.len + 1] = 0;
    tail[head.len + 2] = 200; // ... claiming 200 bytes that are not there
    var out: [Coord.max_save_bytes + 8]u8 = undefined;
    var c4 = newCoord();
    try testing.expectError(error.CorruptData, c4.load(withCrc(&out, tail[0 .. head.len + 3])));
    try testing.expectEqual(@as(usize, 0), c4.orderCount());
}

test "a valid verdict needs the version, both ids and a grant id" {
    var scratch: [2048]u8 = undefined;
    const ok = "\"transaction_id\":\"t\",\"product_id\":\"p\",\"grant_id\":\"g\"";
    try testing.expect(wire.parseValidation(&scratch, 200, "{\"v\":1,\"status\":\"valid\"," ++ ok ++ "}") == .valid);
    try testing.expect(wire.parseValidation(&scratch, 200, "{\"status\":\"valid\"," ++ ok ++ "}") == .retry); // no v
    try testing.expect(wire.parseValidation(&scratch, 200, "{\"v\":1,\"status\":\"valid\",\"product_id\":\"p\",\"grant_id\":\"g\"}") == .retry);
    try testing.expect(wire.parseValidation(&scratch, 200, "{\"v\":1,\"status\":\"valid\",\"transaction_id\":\"t\",\"grant_id\":\"g\"}") == .retry);
    try testing.expect(wire.parseValidation(&scratch, 200, "{\"v\":1,\"status\":\"valid\",\"transaction_id\":\"t\",\"product_id\":\"p\"}") == .retry);
    try testing.expect(wire.parseValidation(&scratch, 400, "{\"status\":\"invalid\",\"reason\":\"refunded\"}") == .retry); // no v

    // The coordinator needs the echo to be exact.
    var c = newCoord();
    var buf: [8192]u8 = undefined;
    try c.beginPurchase("gems_100", "", 0);
    _ = c.nextCommand();
    try c.onStoreResult(storePurchased("gems_100", "t1", .purchase), 0);
    const req = (try c.nextRequest(&buf, 0)).?;
    const wrong = validBody("t1", "growth_fund", ",\"entitlements\":[{\"id\":\"gems\"}]");
    c.onValidationResponse(req.id, 200, cstr(&wrong), 0);
    try testing.expectEqual(types.OrderState.validate_wait, c.orderFor("gems_100").?.state);
    try testing.expect(c.nextCommand() == null);
}

test "restored purchases are finished unless the store shows them acknowledged" {
    var c = newPlayCoord();
    var buf: [8192]u8 = undefined;
    c.restore(0);
    _ = c.nextCommand();
    try c.onStoreResult(.{ .kind = .purchased, .origin = .restore, .product_id = "growth_fund", .transaction_id = "t1", .payload = "p" }, 0);
    var req = (try c.nextRequest(&buf, 0)).?;
    var body = validBody("t1", "growth_fund", ",\"entitlements\":[{\"id\":\"growth_fund\"}]");
    c.onValidationResponse(req.id, 200, cstr(&body), 0);
    try testing.expectEqual(types.FinishMode.acknowledge, c.nextCommand().?.finish.mode); // else Play refunds it in 3 days
    c.onFinishResult("t1", true, 0);
    _ = try expectEvent(&c, .granted);

    try c.onStoreResult(.{ .kind = .purchased, .origin = .restore, .product_id = "comfort_club", .transaction_id = "t2", .payload = "p", .acknowledged = true }, 1);
    req = (try c.nextRequest(&buf, 1)).?;
    body = validBody("t2", "comfort_club", ",\"entitlements\":[{\"id\":\"comfort_club\"}]");
    c.onValidationResponse(req.id, 200, cstr(&body), 1);
    try testing.expect(c.nextCommand() == null);
    _ = try expectEvent(&c, .granted);
    c.onRestoreDone(true, 2);
    try testing.expect((try expectEvent(&c, .restore_finished)).ok);
}

test "a restore order redelivered as unfinished becomes a normal order" {
    var c = newCoord();
    c.restore(0);
    _ = c.nextCommand();
    try c.onStoreResult(.{ .kind = .purchased, .origin = .restore, .product_id = "growth_fund", .transaction_id = "t1", .payload = "p" }, 0);
    try c.onStoreResult(.{ .kind = .purchased, .origin = .unfinished, .product_id = "growth_fund", .transaction_id = "t1", .payload = "p" }, 0);
    // The first one was already validate_ready, so the second is a duplicate: origin untouched.
    try testing.expectEqual(types.Origin.restore, c.orderFor("growth_fund").?.origin);
    // Restore orders are not saved.
    var buf: [Coord.max_save_bytes]u8 = undefined;
    const blob = try c.save(&buf);
    var c2 = newCoord();
    try c2.load(blob);
    try testing.expectEqual(@as(usize, 0), c2.orderCount());
}

test "a transaction rejected for good is remembered, saved, and not asked about again" {
    const Small = coordinator.Coordinator(.{ .max_rejected = 2 });
    var c = Small.init(.{ .platform = .fake, .allow_empty_account_token = true }, &products);
    var buf: [8192]u8 = undefined;
    for ([_][]const u8{ "r1", "r2", "r3" }) |txn| {
        try c.onStoreResult(storePurchased("gems_100", txn, .unfinished), 0);
        const req = (try c.nextRequest(&buf, 0)).?;
        c.onValidationResponse(req.id, 200, "{\"v\":1,\"status\":\"invalid\",\"reason\":\"not_purchased\"}", 0);
        _ = c.nextCommand().?.finish;
        c.onFinishResult(txn, true, 0);
        _ = try expectEvent(&c, .rejected);
    }
    try testing.expect(c.takeDirty());
    // Play keeps redelivering the unacknowledged purchase: the newest two are skipped without a request.
    try c.onStoreResult(storePurchased("gems_100", "r3", .unfinished), 1);
    try c.onStoreResult(storePurchased("gems_100", "r2", .unfinished), 1);
    try testing.expectEqual(@as(usize, 0), c.orderCount());
    try testing.expect(try c.nextRequest(&buf, 1) == null);
    try testing.expectEqual(@as(u32, 2), c.stats.duplicates);
    // The oldest was forgotten (bounded table), so it is asked about again.
    try c.onStoreResult(storePurchased("gems_100", "r1", .unfinished), 2);
    try testing.expect(try c.nextRequest(&buf, 2) != null);

    // The memory survives a restart.
    var sbuf: [Small.max_save_bytes]u8 = undefined;
    var c2 = Small.init(.{ .platform = .fake, .allow_empty_account_token = true }, &products);
    try c2.onStoreResult(storePurchased("gems_100", "r3", .unfinished), 0);
    const blob = try c.save(&sbuf);
    var c3 = Small.init(.{ .platform = .fake, .allow_empty_account_token = true }, &products);
    try c3.load(blob);
    try c3.onStoreResult(storePurchased("gems_100", "r2", .unfinished), 3);
    try testing.expect(try c3.nextRequest(&buf, 3) == null);
}

test "a version 1 table still loads" {
    var raw: [64]u8 = undefined;
    const v1 = withCrc(&raw, "GKSO\x01\x00\x01\x00\x01\x00\x0b\x06growth_fundfake.1");
    var c = newCoord();
    try c.load(v1);
    try testing.expectEqual(types.OrderState.recovered, c.orderFor("growth_fund").?.state);
    try testing.expectEqualStrings("fake.1", c.orderFor("growth_fund").?.transaction_id);
}

test "a full event queue never swallows a revocation, a lost order, a stall or a command" {
    const Tiny = coordinator.Coordinator(.{ .max_events = 1, .max_commands = 1 });
    var buf: [8192]u8 = undefined;

    // Revocations report QueueFull instead of vanishing.
    var c = Tiny.init(.{ .platform = .fake, .allow_empty_account_token = true, .backoff = .{ .max_attempts = 1 } }, &products);
    try c.onStoreResult(.{ .kind = .purchased, .product_id = "mystery", .transaction_id = "x", .payload = "p" }, 0); // unknown_product fills the queue
    try testing.expectError(error.QueueFull, c.onServerRevocation(.{ .transaction_id = "t", .product_id = "gems_100" }, 0));
    _ = c.nextEvent();
    try c.onServerRevocation(.{ .transaction_id = "t", .product_id = "gems_100" }, 0);
    _ = try expectEvent(&c, .revoked);

    // A stall that cannot be reported yet is owed until there is room.
    try c.onStoreResult(storePurchased("gems_100", "s1", .unfinished), 0);
    const req = (try c.nextRequest(&buf, 0)).?;
    try c.onStoreResult(.{ .kind = .purchased, .product_id = "mystery", .transaction_id = "x", .payload = "p" }, 0); // queue full again
    c.onValidationResponse(req.id, 503, "", 0);
    try testing.expectEqual(types.OrderState.stalled, c.orderFor("gems_100").?.state);
    try testing.expectEqual(@as(u32, 0), c.stats.dropped_events);
    _ = c.nextEvent();
    c.tick(1);
    _ = try expectEvent(&c, .stalled);

    // Commands: restore and the unfinished query wait for room in the command queue.
    var c2 = Tiny.init(.{ .platform = .fake }, &products);
    c2.startup(0);
    c2.restore(0);
    try testing.expect(c2.restore_active);
    try testing.expect(c2.nextCommand().? == .query_unfinished);
    try testing.expect(c2.nextCommand() == null);
    c2.tick(1);
    try testing.expect(c2.nextCommand().? == .restore_purchases);
    c2.onRestoreDone(true, 2);
    try testing.expect((try expectEvent(&c2, .restore_finished)).ok);

    // A lost order stays until its event can be queued.
    var c3 = newCoord();
    var sbuf: [Coord.max_save_bytes]u8 = undefined;
    try c3.onStoreResult(storePurchased("gems_100", "l1", .unfinished), 0);
    const blob = try c3.save(&sbuf);
    var c4 = Tiny.init(.{ .platform = .fake }, &products);
    try c4.load(blob);
    try c4.onStoreResult(.{ .kind = .purchased, .product_id = "mystery", .transaction_id = "x", .payload = "p" }, 0);
    c4.startup(0);
    _ = c4.nextCommand();
    c4.onUnfinishedDone(true, 0);
    try testing.expectEqual(types.OrderState.recovered, c4.orderFor("gems_100").?.state);
    _ = c4.nextEvent();
    c4.tick(1);
    _ = try expectEvent(&c4, .lost);
    try testing.expectEqual(@as(usize, 0), c4.orderCount());
}

test "{any} never prints a receipt: requests, secrets and the order table stay opaque" {
    var c = newCoord();
    var buf: [8192]u8 = undefined;
    var out: [4096]u8 = undefined;
    try c.beginPurchase("gems_100", "", 0);
    _ = c.nextCommand();
    try c.onStoreResult(.{ .kind = .purchased, .product_id = "gems_100", .transaction_id = "t1", .payload = "SECRET-RECEIPT" }, 0);
    const req = (try c.nextRequest(&buf, 0)).?;
    const any = try std.fmt.bufPrint(&out, "{any}", .{req});
    try testing.expect(std.mem.indexOf(u8, any, "SECRET") == null);
    try testing.expect(std.mem.indexOf(u8, any, "118, 34") == null); // no body bytes as numbers either
    try testing.expect(std.mem.indexOf(u8, any, ".id = ") != null);
    const f = try std.fmt.bufPrint(&out, "{f}", .{req.body});
    var want: [32]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "<{d} bytes>", .{req.body.bytes().len}), f);
    var sec: types.Secret(32) = .{};
    try sec.set("SECRET-RECEIPT");
    const any2 = try std.fmt.bufPrint(&out, "{any}", .{sec});
    try testing.expect(std.mem.indexOf(u8, any2, "SECRET") == null);
    try testing.expect(std.mem.indexOf(u8, any2, "83, 69, 67") == null);
    try testing.expectEqualStrings("<redacted>", try std.fmt.bufPrint(&out, "{f}", .{sec}));
    try testing.expectEqualStrings("SECRET-RECEIPT", sec.reveal());
}

test "a failed store_update for the same product does not free the player's launching order" {
    var c = newCoord();
    try c.beginPurchase("gems_100", "", 0);
    _ = c.nextCommand();
    // Somebody else's transaction (an update, then a restore) is malformed: refused, but not the player's order.
    try testing.expectError(error.InvalidResult, c.onStoreResult(.{ .kind = .purchased, .origin = .store_update, .product_id = "gems_100", .transaction_id = "bad id", .payload = "p" }, 1));
    try testing.expectError(error.InvalidResult, c.onStoreResult(.{ .kind = .purchased, .origin = .unfinished, .product_id = "gems_100", .transaction_id = "bad id", .payload = "p" }, 1));
    try testing.expectEqual(types.OrderState.launching, c.orderFor("gems_100").?.state);
    _ = try expectEvent(&c, .started);
    try testing.expect(c.nextEvent() == null);
    // The player's own result is still adopted.
    try c.onStoreResult(storePurchased("gems_100", "t1", .purchase), 2);
    try testing.expectEqual(types.OrderState.validate_ready, c.orderFor("gems_100").?.state);
}

test "a second unfinished query waits for the first and its sweep, so listed deferred orders are not expired" {
    var c = Coord.init(.{ .platform = .fake, .allow_empty_account_token = true, .query_lists_pending = true }, &products);
    try c.beginPurchase("growth_fund", "", 0);
    _ = c.nextCommand(); // launch
    try c.onStoreResult(.{ .kind = .pending, .product_id = "growth_fund" }, 1);
    c.startup(2);
    try testing.expect(c.nextCommand().? == .query_unfinished);
    // The store lists the pending purchase in its answer.
    try c.onStoreResult(.{ .kind = .pending, .origin = .unfinished, .product_id = "growth_fund" }, 3);
    c.startup(4); // a second query while the first is open: latched, not sent
    try testing.expect(c.nextCommand() == null);
    c.onUnfinishedDone(true, 5);
    try testing.expectEqual(types.OrderState.deferred, c.orderFor("growth_fund").?.state);
    _ = try expectEvent(&c, .started);
    _ = try expectEvent(&c, .deferred);
    try testing.expect(c.nextEvent() == null); // no deferred_expired
    try testing.expect(c.nextCommand().? == .query_unfinished); // the second one goes out now
}

test "an acknowledged unfinished or update result is not acknowledged again, but a consumable is still consumed" {
    var c = newPlayCoord();
    var buf: [8192]u8 = undefined;
    try c.onStoreResult(.{ .kind = .purchased, .origin = .unfinished, .product_id = "growth_fund", .transaction_id = "t1", .payload = "p", .acknowledged = true }, 0);
    var req = (try c.nextRequest(&buf, 0)).?;
    var body = validBody("t1", "growth_fund", ",\"entitlements\":[{\"id\":\"growth_fund\"}]");
    c.onValidationResponse(req.id, 200, cstr(&body), 0);
    try testing.expect(c.nextCommand() == null);
    _ = try expectEvent(&c, .granted);

    // Play lists an acknowledged but unconsumed consumable too: it still has to be consumed.
    try c.onStoreResult(.{ .kind = .purchased, .origin = .unfinished, .product_id = "gems_100", .transaction_id = "t2", .payload = "p", .acknowledged = true }, 1);
    req = (try c.nextRequest(&buf, 1)).?;
    body = validBody("t2", "gems_100", ",\"entitlements\":[{\"id\":\"gems\",\"quantity\":100}]");
    c.onValidationResponse(req.id, 200, cstr(&body), 1);
    try testing.expectEqual(types.FinishMode.consume, c.nextCommand().?.finish.mode);

    // Without the flag an unfinished non-consumable is acknowledged.
    try c.onStoreResult(.{ .kind = .purchased, .origin = .unfinished, .product_id = "comfort_club", .transaction_id = "t3", .payload = "p" }, 2);
    req = (try c.nextRequest(&buf, 2)).?;
    body = validBody("t3", "comfort_club", ",\"entitlements\":[{\"id\":\"comfort_club\"}]");
    c.onValidationResponse(req.id, 200, cstr(&body), 2);
    try testing.expectEqual(types.FinishMode.acknowledge, c.nextCommand().?.finish.mode);
}

test "a family-shared restore the server rejects as replayed is never finished by the client" {
    var c = newCoord();
    var buf: [8192]u8 = undefined;
    c.restore(0);
    _ = c.nextCommand();
    try c.onStoreResult(.{ .kind = .purchased, .origin = .restore, .product_id = "growth_fund", .transaction_id = "fam1", .payload = "p" }, 0);
    const req = (try c.nextRequest(&buf, 0)).?;
    c.onValidationResponse(req.id, 200, "{\"v\":1,\"status\":\"invalid\",\"reason\":\"token_replayed\"}", 0);
    try testing.expect(c.nextCommand() == null); // StoreKit finish() on a shared transaction would be wrong
    try testing.expect((try expectEvent(&c, .rejected)).final);
    c.onRestoreDone(true, 1);
    _ = try expectEvent(&c, .restore_finished);
}

test "initInPlace sets the coordinator up where it lives" {
    const p = try testing.allocator.create(Coord);
    defer testing.allocator.destroy(p);
    p.initInPlace(.{ .platform = .fake, .allow_empty_account_token = true }, &products);
    try p.beginPurchase("gems_100", "", 0);
    try testing.expect(p.nextCommand().? == .launch_purchase);
}

test "an acknowledged flag means nothing off Play" {
    var c = newCoord(); // fake platform
    var buf: [8192]u8 = undefined;
    try c.onStoreResult(.{ .kind = .purchased, .origin = .unfinished, .product_id = "growth_fund", .transaction_id = "t1", .payload = "p", .acknowledged = true }, 0);
    const req = (try c.nextRequest(&buf, 0)).?;
    const body = validBody("t1", "growth_fund", ",\"entitlements\":[{\"id\":\"growth_fund\"}]");
    c.onValidationResponse(req.id, 200, cstr(&body), 0);
    try testing.expectEqual(types.FinishMode.acknowledge, c.nextCommand().?.finish.mode);
}

test "a failed unfinished query sweeps nothing, and the next startup or kick asks again" {
    const cfg: types.Config = .{ .platform = .fake, .allow_empty_account_token = true, .query_lists_pending = true };
    var c = Coord.init(cfg, &products);
    // A recovered order and a recovered deferred order from the saved table.
    var d = newDriver();
    d.store.behavior = .pending_then_approve;
    var c0 = Coord.init(cfg, &products);
    try c0.beginPurchase("growth_fund", "", 0);
    try d.step(&c0, 0);
    try c0.onStoreResult(storePurchased("gems_100", "t9", .purchase), 0);
    var save_buf: [Coord.max_save_bytes]u8 = undefined;
    const blob = try c0.save(&save_buf);
    try c.load(blob);
    try testing.expectEqual(@as(usize, 2), c.orderCount());

    c.startup(1);
    try testing.expect(c.nextCommand().? == .query_unfinished);
    c.onUnfinishedDone(false, 2); // the billing client was disconnected
    try testing.expectEqual(@as(usize, 2), c.orderCount()); // no lost, no deferred_expired
    try testing.expect(c.nextEvent() == null);
    try testing.expect(c.nextCommand() == null);
    c.onUnfinishedDone(true, 3); // a late or duplicate answer with no query open is ignored
    try testing.expectEqual(@as(usize, 2), c.orderCount());
    c.kick(4);
    try testing.expect(c.nextCommand().? == .query_unfinished); // asks again
    c.onUnfinishedDone(true, 5);
    // The complete answer sweeps as before: one lost, one deferred_expired.
    var lost: u8 = 0;
    var expired: u8 = 0;
    while (c.nextEvent()) |ev| switch (ev) {
        .lost => lost += 1,
        .deferred_expired => expired += 1,
        else => {},
    };
    try testing.expectEqual(@as(u8, 1), lost);
    try testing.expectEqual(@as(u8, 1), expired);
}

test "a query or restore the store never answers times out like a failure" {
    const cfg: types.Config = .{ .platform = .fake, .allow_empty_account_token = true, .store_query_timeout_ms = 1000 };
    var c = Coord.init(cfg, &products);
    c.startup(0);
    try testing.expect(c.nextCommand().? == .query_unfinished);
    c.tick(999);
    c.startup(999); // still open: latched, not sent
    try testing.expect(c.nextCommand() == null);
    c.tick(1000); // timed out: closed as failed, nothing swept, and the latched query goes out
    try testing.expectEqual(@as(u32, 1), c.stats.query_failures);
    try testing.expect(c.nextCommand().? == .query_unfinished);
    c.onUnfinishedDone(true, 1100);

    c.restore(2000);
    try testing.expect(c.nextCommand().? == .restore_purchases);
    c.tick(2999);
    try testing.expect(c.nextEvent() == null);
    c.tick(3000);
    const rf = try expectEvent(&c, .restore_finished);
    try testing.expect(!rf.ok);
    c.restore(3100); // the button works again
    try testing.expect(c.nextCommand().? == .restore_purchases);
}

test "a cancelled or failed result from another origin only ends a deferred order" {
    var c = newCoord();
    try c.beginPurchase("gems_100", "", 0);
    _ = c.nextCommand();
    _ = try expectEvent(&c, .started);
    try c.onStoreResult(.{ .kind = .failed, .origin = .unfinished, .product_id = "gems_100", .transaction_id = "other" }, 1);
    try c.onStoreResult(.{ .kind = .cancelled, .origin = .store_update, .product_id = "gems_100", .transaction_id = "other2" }, 1);
    try testing.expectEqual(types.OrderState.launching, c.orderFor("gems_100").?.state);
    try testing.expect(c.nextEvent() == null);
    // The player's own cancel still frees it.
    try c.onStoreResult(.{ .kind = .cancelled, .product_id = "gems_100" }, 2);
    _ = try expectEvent(&c, .cancelled);
    // A deferred order is ended by an update's decline.
    try c.beginPurchase("growth_fund", "", 3);
    _ = c.nextCommand();
    try c.onStoreResult(.{ .kind = .pending, .product_id = "growth_fund", .transaction_id = "d1" }, 4);
    try c.onStoreResult(.{ .kind = .cancelled, .origin = .store_update, .product_id = "growth_fund", .transaction_id = "d1" }, 5);
    try testing.expectEqual(@as(usize, 0), c.orderCount());
}
