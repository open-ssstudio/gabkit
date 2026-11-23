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

test "a storage that stays unavailable reports it, and abandoning answers the session and deletes the blob" {
    var mem: host.credentials.Memory = .{};
    var writer = host.credentials.Credentials.init(.{ .memory = &mem });
    try testing.expect(writer.store("{\"v\":1,\"account_id\":\"acc-1\",\"refresh_token\":\"r\",\"guest_secret\":\"g\",\"guest\":true}"));
    mem.fail_loads = 255;
    var creds = host.credentials.Credentials.init(.{ .memory = &mem });
    creds.unavailable_after = 3;
    const Session = gk_auth.Session(.{});
    var session = Session.init(.{ .platform = .desktop });
    session.start();

    var now: u64 = 0;
    try testing.expectEqual(host.credentials.Credentials.LoadStatus.State.none, creds.loadStatus().state);
    creds.pump(&session, now); // attempt 1
    try testing.expectEqual(host.credentials.Credentials.LoadStatus.State.pending, creds.loadStatus().state);
    try testing.expect(creds.nextEvent() == null);
    while (creds.loadStatus().state == .pending) {
        now += 40_000;
        creds.pump(&session, now);
    }
    try testing.expectEqual(@as(u8, 3), creds.loadStatus().attempts);
    try testing.expectEqual(host.credentials.Credentials.LoadStatus.State.unavailable, creds.loadStatus().state);
    try testing.expectEqual(@as(u8, 3), creds.nextEvent().?.unavailable.attempts);
    try testing.expect(creds.nextEvent() == null); // reported once
    try testing.expect(session.nextEvent() == null);
    try testing.expectError(error.WrongState, session.signInGuest("d", now)); // still gated

    // The game asked the player, who agreed to start over.
    try testing.expect(creds.abandonStoredCredential(&session, now));
    try testing.expect(mem.len == null); // the blob is gone
    try testing.expectEqual(host.credentials.Credentials.LoadStatus.State.none, creds.loadStatus().state);
    const ev = session.nextEvent().?;
    try testing.expect(ev == .loaded and !ev.loaded.has_session);
    try session.signInGuest("d", now);
    try testing.expect(!creds.abandonStoredCredential(&session, now)); // nothing pending any more
}

test "credentials never answer a session that already moved on" {
    var mem: host.credentials.Memory = .{};
    var writer = host.credentials.Credentials.init(.{ .memory = &mem });
    try testing.expect(writer.store("{\"v\":1,\"account_id\":\"old\",\"refresh_token\":\"r\",\"guest_secret\":\"g\",\"guest\":true}"));
    mem.fail_loads = 1;
    var creds = host.credentials.Credentials.init(.{ .memory = &mem });
    const Session = gk_auth.Session(.{});
    var session = Session.init(.{ .platform = .desktop });
    session.start();
    creds.pump(&session, 0); // unavailable: pending
    try testing.expect(creds.load_pending);
    session.onCredential(null, 1); // the game answered the session itself
    while (session.nextEvent()) |_| {}
    try session.signInGuest("d", 2);
    creds.pump(&session, 2000); // the storage is readable now, but its answer is no longer wanted
    try testing.expect(!creds.load_pending);
    try testing.expectEqual(gk_auth.SessionState.signing_in, session.view().state);
}

test "identity waits for the stored credential before it signs in" {
    var fake: host.identity.Fake = .{};
    var id = host.identity.Identity.init(.{ .fake = &fake });
    const Session = gk_auth.Session(.{});
    var session = Session.init(.{ .platform = .desktop });
    session.start();
    try id.requestPlayGames(.sign_in, "client", false);
    try testing.expect(id.pump(&session, 0) == null);
    try testing.expectEqual(gk_auth.SessionState.signed_out, session.view().state);
    session.onCredential(null, 1); // loaded: nothing stored
    try testing.expect(id.pump(&session, 2) == null); // the queued code is submitted now, no failure
    try testing.expectEqual(gk_auth.SessionState.signing_in, session.view().state);
}
