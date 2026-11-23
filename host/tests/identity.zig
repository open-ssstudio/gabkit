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
