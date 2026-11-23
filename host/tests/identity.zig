//! Identity and credential host tests with gk_auth's real session.

const std = @import("std");
const gk_auth = @import("gk_auth");
const host = @import("../root.zig");

const testing = std.testing;

test "the fake identity host feeds a play games code to the session" {
    var fake: host.identity.Fake = .{};
    var id = host.identity.Identity.init(.{ .fake = &fake });
    try id.requestPlayGames(.sign_in, "web-client-id", false);
    try testing.expectEqual(@as(u32, 1), fake.requests);
    const poll = id.poll().?;
    try testing.expectEqualStrings("fake-server-auth-code", poll.play_games_code);
}

test "identity errors are surfaced to the game" {
    var fake: host.identity.Fake = .{ .play_games_code = "" };
    var id = host.identity.Identity.init(.{ .fake = &fake });
    try id.requestPlayGames(.link, "x", true);
    try testing.expectEqualStrings("scripted", id.poll().?.play_games_error);
    try testing.expectError(error.Unsupported, id.requestGameCenter(.sign_in));
}

test "credentials pump loads and stores through the session's commands" {
    var mem: host.credentials.Memory = .{};
    var creds = host.credentials.Credentials.init(.{ .memory = &mem });
    const Session = gk_auth.Session(.{});
    var session = Session.init(.{ .platform = .desktop });
    session.start();
    creds.pump(&session, 0); // load_credential answered with null: the session reports "loaded, no session"
    var loaded = false;
    while (session.nextEvent()) |ev| switch (ev) {
        .loaded => |l| {
            loaded = true;
            try testing.expect(!l.has_session);
        },
        else => {},
    };
    try testing.expect(loaded);
}

test "credentials unavailable keeps the load pending and the session never sees null" {
    var mem: host.credentials.Memory = .{};
    const blob = "{\"v\":1,\"account_id\":\"acc-1\",\"refresh_token\":\"ref9\",\"guest_secret\":\"gs1\",\"guest\":true}";
    var writer = host.credentials.Credentials.init(.{ .memory = &mem });
    try testing.expect(writer.store(blob));
    var creds = host.credentials.Credentials.init(.{ .memory = &mem });
    mem.fail_loads = 2;
    const Session = gk_auth.Session(.{});
    var session = Session.init(.{ .platform = .desktop });
    session.start();

    // Unavailable twice: no `loaded` event, no refresh request, the blob stays.
    creds.pump(&session, 0);
    try testing.expect(creds.load_pending);
    try testing.expect(session.nextEvent() == null);
    creds.pump(&session, 500); // before the retry time: nothing is tried
    try testing.expectEqual(@as(u8, 1), mem.fail_loads);
    try testing.expect(session.nextEvent() == null);
    creds.pump(&session, 1000);
    try testing.expect(creds.load_pending);
    try testing.expect(session.nextEvent() == null);
    creds.pump(&session, 1500);
    try testing.expectEqual(@as(u8, 0), mem.fail_loads);

    // Third try (backoff 2 s after the second failure) succeeds: the session gets the real blob.
    creds.pump(&session, 3000);
    try testing.expect(!creds.load_pending);
    const ev = session.nextEvent().?;
    try testing.expect(ev == .loaded);
    try testing.expect(ev.loaded.has_session);
    try testing.expectEqualStrings(blob, mem.data[0..mem.len.?]);
}

test "credentials loadRetryMs doubles to 32 seconds" {
    const C = host.credentials.Credentials;
    try testing.expectEqual(@as(u64, 1000), C.loadRetryMs(0));
    try testing.expectEqual(@as(u64, 4000), C.loadRetryMs(2));
    try testing.expectEqual(@as(u64, 32000), C.loadRetryMs(5));
    try testing.expectEqual(@as(u64, 32000), C.loadRetryMs(200));
}

test "pump returns a failure copied out of the record buffer" {
    var fake: host.identity.Fake = .{ .play_games_code = "" };
    var id = host.identity.Identity.init(.{ .fake = &fake });
    const Session = gk_auth.Session(.{});
    var session = Session.init(.{ .platform = .desktop });
    try id.requestPlayGames(.sign_in, "x", false);
    const why = id.pump(&session, 0).?;
    try testing.expectEqualStrings("scripted", why);
    const base = @intFromPtr(&id.failure_buf);
    try testing.expect(@intFromPtr(why.ptr) >= base and @intFromPtr(why.ptr) < base + id.failure_buf.len);
    @memset(&id.record, 'x'); // a later poll overwriting the record cannot change what the game holds
    try testing.expectEqualStrings("scripted", why);
}
