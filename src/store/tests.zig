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
    return Coord.init(.{ .platform = .fake, .backoff = .{ .base_ms = 1000, .max_ms = 8000, .max_attempts = 4 } }, &products);
}

fn newDriver() Drv {
    return .{ .server = .{ .grants = &grants } };
}

fn expectEvent(c: *Coord, comptime tag: std.meta.Tag(types.Event)) !@FieldType(types.Event, @tagName(tag)) {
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
    const resp = d.server.respond(req.body, &rbuf);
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
    c.onValidationResponse(req.id, 200, "{\"v\":1,\"status\":\"valid\",\"entitlements\":[{\"id\":\"gems\",\"quantity\":100}]}", 3);
    _ = c.nextCommand();
    // Duplicate after validation, before finish completes.
    try c.onStoreResult(storePurchased("gems_100", "t1", .unfinished), 3);
    try testing.expectEqual(@as(u32, 3), c.stats.duplicates);
    // A stale or repeated response is ignored.
    c.onValidationResponse(req.id, 200, "{\"v\":1,\"status\":\"valid\"}", 4);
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
    c.onValidationResponse(req.id, 200, "{\"v\":1,\"status\":\"valid\",\"transaction_id\":\"other\",\"entitlements\":[{\"id\":\"gems\"}]}", 0);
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
    var big: [5000]u8 = @splat('a');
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
    c.onValidationResponse(req.id, 200, "{\"v\":1,\"status\":\"valid\",\"entitlements\":[{\"id\":\"growth_fund\"}]}", 0);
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
    // Header, one entry (coarse 1 deferred, origin 0 purchase), then a CRC32 of everything before it.
    try testing.expectEqualSlices(u8, "GKSO\x01\x00\x01\x00\x01\x00\x0b\x06growth_fundfake.1", blob[0 .. blob.len - 4]);
    try testing.expectEqual(std.hash.Crc32.hash(blob[0 .. blob.len - 4]), std.mem.readInt(u32, blob[blob.len - 4 ..][0..4], .little));

    var c2 = newCoord();
    try c2.load(blob);
    try testing.expectEqual(types.OrderState.recovered, c2.orderFor("growth_fund").?.state);
    try testing.expectEqualStrings("fake.1", c2.orderFor("growth_fund").?.transaction_id);

    var bad: [Coord.max_save_bytes]u8 = undefined;
    @memcpy(bad[0..blob.len], blob);
    bad[12] ^= 1;
    var c3 = newCoord();
    try testing.expectError(error.Corrupt, c3.load(bad[0..blob.len]));
    try testing.expectError(error.Truncated, c3.load(blob[0..5]));
    @memcpy(bad[0..blob.len], blob);
    bad[0] = 'X';
    try testing.expectError(error.BadMagic, c3.load(bad[0..blob.len]));
    @memcpy(bad[0..blob.len], blob);
    bad[4] = 9;
    try testing.expectError(error.UnsupportedVersion, c3.load(bad[0..blob.len]));
    // An empty table round-trips.
    var empty = newCoord();
    const eb = try empty.save(&buf);
    try testing.expectEqual(@as(usize, 12), eb.len);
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
    try testing.expect(@sizeOf(Coord) < 96 * 1024);
    std.debug.print("\nSIZE store {d}\n", .{@sizeOf(Coord)});
}
