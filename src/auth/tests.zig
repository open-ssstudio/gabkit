const std = @import("std");
const types = @import("types.zig");
const wire = @import("wire.zig");
const pkce = @import("pkce.zig");
const session = @import("session.zig");

const testing = std.testing;

const S = session.Session(.{});

fn cfg() types.Config {
    return .{
        .platform = .android,
        .app_version = "1.0.0",
        .authorize_url = "https://api.example.com/v1/auth/oauth/authorize",
        .client_id = "game-android",
        .redirect_uri = "com.example.game:/oauth",
        .backoff = .{ .base_ms = 1000, .max_ms = 8000, .revoke_attempts = 3 },
    };
}

fn sessionBody(buf: []u8, access: []const u8, refresh: []const u8, expires_in: u32, extra: []const u8) []const u8 {
    return std.fmt.bufPrint(
        buf,
        "{{\"v\":1,\"account_id\":\"acc-1\",\"access_token\":\"{s}\",\"refresh_token\":\"{s}\",\"expires_in_s\":{d},\"guest\":true{s}}}",
        .{ access, refresh, expires_in, extra },
    ) catch unreachable;
}

fn expectEvent(s: *S, comptime tag: std.meta.Tag(types.Event)) !@FieldType(types.Event, @tagName(tag)) {
    const ev = s.nextEvent() orelse return error.NoEvent;
    return switch (ev) {
        tag => |p| p,
        else => error.WrongEvent,
    };
}

fn takeRequest(s: *S, buf: []u8, now: u64) !types.Request {
    return (try s.nextRequest(buf, now)) orelse error.NoRequest;
}

/// Guest sign-up with 900 s access token lifetime, completed at `now`.
fn guestIn(s: *S, now: u64) !void {
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    try s.signInGuest("device-1", now);
    const req = try takeRequest(s, &buf, now);
    s.onResponse(req.id, 200, sessionBody(&rb, "acc1", "ref1", 900, ",\"guest_secret\":\"gs1\""), now + 50);
}

test "guest sign-up: request descriptor, session, credential command" {
    var s = S.init(cfg());
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    try s.signInGuest("device-1", 0);
    try testing.expectEqual(types.SessionState.signing_in, s.view().state);
    try testing.expectError(error.WrongState, s.signInGuest("device-1", 0));
    const req = try takeRequest(&s, &buf, 100);
    try testing.expectEqualStrings("/v1/auth/guest", req.route);
    try testing.expectEqualStrings("{\"v\":1,\"platform\":\"android\",\"device_id\":\"device-1\",\"app_version\":\"1.0.0\"}", req.body);
    try testing.expectEqual(@as(usize, 1), req.headerSlice().len);
    try testing.expect(try s.nextRequest(&buf, 100) == null);
    s.onResponse(req.id, 200, sessionBody(&rb, "acc1", "ref1", 900, ",\"guest_secret\":\"gs1\",\"linked\":[\"play_games\"]"), 150);

    const v = s.view();
    try testing.expectEqual(types.SessionState.signed_in, v.state);
    try testing.expectEqualStrings("acc-1", v.account_id);
    try testing.expect(v.guest);
    try testing.expect(v.linked.contains(.play_games));
    try testing.expectEqual(@as(u64, 100 + 900_000), v.expires_at_ms); // counted from the send time
    const ev = try expectEvent(&s, .signed_in);
    try testing.expectEqualStrings("acc-1", ev.account_id.slice());

    const cmd = s.nextCommand().?;
    try testing.expectEqualStrings(
        "{\"v\":1,\"account_id\":\"acc-1\",\"refresh_token\":\"ref1\",\"guest_secret\":\"gs1\",\"guest\":true}",
        cmd.store_credential.reveal(),
    );
    try testing.expect(s.nextCommand() == null);
}

test "secrets never print" {
    var s = S.init(cfg());
    try guestIn(&s, 0);
    var buf: [4096]u8 = undefined;
    var out: [512]u8 = undefined;
    const cmd = s.nextCommand().?;
    try testing.expect(std.mem.indexOf(u8, try std.fmt.bufPrint(&out, "{f}", .{cmd.store_credential}), "ref1") == null);
    try testing.expectEqualStrings("<redacted>", try std.fmt.bufPrint(&out, "{f}", .{cmd.store_credential}));

    try s.requestDeletion(10);
    const req = try takeRequest(&s, &buf, 10);
    const printed = try std.fmt.bufPrint(&out, "{f}", .{req});
    try testing.expect(std.mem.indexOf(u8, printed, "acc1") == null);
    try testing.expect(std.mem.indexOf(u8, printed, "Authorization=<redacted>") != null);
    try testing.expect(req.headerSlice()[1].secret);
    try testing.expectEqualStrings("Bearer acc1", req.headerSlice()[1].value);
    try testing.expect(std.mem.indexOf(u8, try std.fmt.bufPrint(&out, "{f}", .{s.access}), "acc1") == null);
    // The view carries no token field at all.
    for (comptime std.meta.fieldNames(types.SessionView)) |name| {
        try testing.expect(!std.mem.containsAtLeast(u8, name, 1, "token"));
    }
}

test "expiry comes from the server lifetime and the caller's clock; refresh is single flight" {
    var s = S.init(cfg());
    try guestIn(&s, 0); // sent at 0: expires at 900_000
    _ = s.nextCommand();
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    var hdr: [256]u8 = undefined;
    s.tick(839_999);
    try testing.expect(try s.nextRequest(&buf, 839_999) == null);
    try testing.expectEqualStrings("Bearer acc1", (try s.authHeader(&hdr, 839_999)).ready);
    // 60 s before expiry: refresh starts, once.
    s.tick(840_000);
    try testing.expectEqual(types.SessionState.refreshing, s.view().state);
    for (0..5) |_| _ = try s.authHeader(&hdr, 840_001);
    const req = try takeRequest(&s, &buf, 840_001);
    try testing.expectEqualStrings("/v1/auth/refresh", req.route);
    try testing.expectEqualStrings("{\"v\":1,\"refresh_token\":\"ref1\"}", req.body);
    try testing.expect(try s.nextRequest(&buf, 840_001) == null); // not twice
    // The stale token still works until it expires, while the refresh is in flight.
    try testing.expectEqualStrings("Bearer acc1", (try s.authHeader(&hdr, 850_000)).ready);
    try testing.expect(try s.authHeader(&hdr, 900_000) == .wait);
    s.onResponse(req.id, 200, sessionBody(&rb, "acc2", "ref2", 900, ""), 840_100);
    try testing.expectEqual(types.SessionState.signed_in, s.view().state);
    try testing.expectEqual(@as(u64, 840_001 + 900_000), s.view().expires_at_ms);
    try testing.expectEqualStrings("Bearer acc2", (try s.authHeader(&hdr, 900_001)).ready);
    _ = try expectEvent(&s, .signed_in);
    _ = try expectEvent(&s, .refreshed);
    // The rotated refresh token is persisted.
    const cmd = s.nextCommand().?;
    try testing.expect(std.mem.indexOf(u8, cmd.store_credential.reveal(), "ref2") != null);
    try testing.expectEqual(@as(usize, 0), s.stats.stale);
}

test "transient refresh failure backs off and recovers" {
    var s = S.init(cfg());
    try guestIn(&s, 0);
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    s.tick(850_000);
    var req = try takeRequest(&s, &buf, 850_000);
    s.onResponse(req.id, 503, "", 850_100);
    try testing.expectEqual(types.SessionState.refreshing, s.view().state);
    try testing.expect(try s.nextRequest(&buf, 850_100) == null);
    s.tick(850_100 + 999);
    try testing.expect(try s.nextRequest(&buf, 850_100 + 999) == null);
    s.tick(851_100);
    req = try takeRequest(&s, &buf, 851_100);
    s.onResponse(req.id, 0, "", 851_200); // transport failure: delay doubles
    s.tick(851_200 + 1999);
    try testing.expect(try s.nextRequest(&buf, 851_200 + 1999) == null);
    s.tick(853_200);
    req = try takeRequest(&s, &buf, 853_200);
    s.onResponse(req.id, 200, sessionBody(&rb, "acc2", "ref2", 900, ""), 853_300);
    try testing.expectEqual(types.SessionState.signed_in, s.view().state);
    _ = try expectEvent(&s, .signed_in);
    try testing.expectEqual(types.AuthError.server_unavailable, (try expectEvent(&s, .failed)).err);
    try testing.expectEqual(types.AuthError.network, (try expectEvent(&s, .failed)).err);
    _ = try expectEvent(&s, .refreshed);
}

test "a rejected refresh expires the session; a guest can resume" {
    var s = S.init(cfg());
    try guestIn(&s, 0);
    _ = s.nextCommand();
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    var hdr: [256]u8 = undefined;
    s.tick(850_000);
    var req = try takeRequest(&s, &buf, 850_000);
    s.onResponse(req.id, 401, "{\"error\":\"refresh_rejected\"}", 850_100);
    try testing.expectEqual(types.SessionState.expired, s.view().state);
    try testing.expect(s.view().can_resume_guest);
    try testing.expect(try s.authHeader(&hdr, 850_200) == .unauthenticated);
    _ = try expectEvent(&s, .signed_in);
    try testing.expect((try expectEvent(&s, .session_expired)).can_resume_guest);
    try testing.expectEqual(types.AuthError.refresh_rejected, (try expectEvent(&s, .failed)).err);
    // The credential keeps only the guest secret.
    const cred = s.nextCommand().?.store_credential.reveal();
    try testing.expect(std.mem.indexOf(u8, cred, "\"refresh_token\":\"\"") != null);
    try testing.expect(std.mem.indexOf(u8, cred, "gs1") != null);

    try s.resumeGuest(900_000);
    req = try takeRequest(&s, &buf, 900_000);
    try testing.expectEqualStrings("/v1/auth/signin", req.route);
    try testing.expectEqualStrings("{\"v\":1,\"method\":\"guest\",\"account_id\":\"acc-1\",\"guest_secret\":\"gs1\"}", req.body);
    s.onResponse(req.id, 200, sessionBody(&rb, "acc3", "ref3", 900, ""), 900_100);
    try testing.expectEqual(types.SessionState.signed_in, s.view().state);
}

test "a non-guest session with a rejected refresh is gone for good" {
    var s = S.init(cfg());
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    try s.signInWithIdentity(.{ .play_games = .{ .server_auth_code = "4/abc" } }, 0);
    var req = try takeRequest(&s, &buf, 0);
    try testing.expectEqualStrings("{\"v\":1,\"method\":\"play_games\",\"server_auth_code\":\"4/abc\"}", req.body);
    s.onResponse(req.id, 200, sessionBody(&rb, "a", "r", 60, ""), 0);
    _ = s.nextCommand();
    s.tick(10_000); // 60 s lifetime is inside the skew: refresh at once
    req = try takeRequest(&s, &buf, 10_000);
    s.onResponse(req.id, 400, "{\"error\":\"unauthorized\"}", 10_100);
    try testing.expectEqual(types.SessionState.expired, s.view().state);
    try testing.expect(!s.view().can_resume_guest);
    try testing.expectEqualStrings("", s.view().account_id);
    try testing.expect(s.nextCommand().? == .clear_credential);
    try testing.expectError(error.WrongState, s.resumeGuest(10_200));
}

test "start-up: load, refresh from the stored credential" {
    var s = S.init(cfg());
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    s.start();
    try testing.expect(s.nextCommand().? == .load_credential);
    s.onCredential("{\"v\":1,\"account_id\":\"acc-1\",\"refresh_token\":\"ref9\",\"guest_secret\":\"gs1\",\"guest\":true}", 5);
    try testing.expect((try expectEvent(&s, .loaded)).has_session);
    try testing.expectEqual(types.SessionState.refreshing, s.view().state);
    var hdr: [64]u8 = undefined;
    try testing.expect(try s.authHeader(&hdr, 6) == .wait); // no access token yet
    const req = try takeRequest(&s, &buf, 6);
    try testing.expectEqualStrings("{\"v\":1,\"refresh_token\":\"ref9\"}", req.body);
    s.onResponse(req.id, 200, sessionBody(&rb, "acc9", "ref10", 900, ""), 7);
    try testing.expectEqual(types.SessionState.signed_in, s.view().state);
    try testing.expect(s.view().guest);
}

test "start-up: nothing stored, junk stored, guest secret only" {
    var s = S.init(cfg());
    s.onCredential(null, 0);
    try testing.expect(!(try expectEvent(&s, .loaded)).has_session);
    try testing.expectEqual(types.SessionState.signed_out, s.view().state);

    s.onCredential("not json", 0);
    try testing.expect(!(try expectEvent(&s, .loaded)).has_session);
    try testing.expect(s.nextCommand().? == .clear_credential);

    s.onCredential("{\"v\":7,\"account_id\":\"a\",\"refresh_token\":\"r\"}", 0);
    try testing.expect(s.nextCommand().? == .clear_credential);
    _ = s.nextEvent();

    s.onCredential("{\"v\":1,\"account_id\":\"a\",\"guest_secret\":\"g\",\"guest\":true}", 0);
    try testing.expectEqual(types.SessionState.expired, s.view().state);
    try testing.expect(s.view().can_resume_guest);
}

test "sign-in failures return to the previous state and map errors" {
    var s = S.init(cfg());
    var buf: [4096]u8 = undefined;
    try s.signInGuest("d", 0);
    var req = try takeRequest(&s, &buf, 0);
    s.onResponse(req.id, 503, "<html>", 1);
    try testing.expectEqual(types.SessionState.signed_out, s.view().state);
    try testing.expectEqual(types.AuthError.server_unavailable, (try expectEvent(&s, .failed)).err);
    try s.signInGuest("d", 2);
    req = try takeRequest(&s, &buf, 2);
    s.onResponse(req.id, 200, "{\"v\":1,\"account_id\":\"a\"}", 3); // missing tokens
    try testing.expectEqual(types.AuthError.bad_response, (try expectEvent(&s, .failed)).err);
    try s.signInGuest("d", 4);
    req = try takeRequest(&s, &buf, 4);
    s.onResponse(req.id, 200, sessionBody(&buf, "a", "r", 0, ""), 5); // zero lifetime
    try testing.expectEqual(types.AuthError.bad_response, (try expectEvent(&s, .failed)).err);
    try testing.expectEqual(types.SessionState.signed_out, s.view().state);
}

test "error mapping" {
    var scratch: [512]u8 = undefined;
    const M = wire.mapError;
    try testing.expectEqual(types.AuthError.network, M(&scratch, 0, ""));
    try testing.expectEqual(types.AuthError.network, M(&scratch, 408, ""));
    try testing.expectEqual(types.AuthError.rate_limited, M(&scratch, 429, "{\"error\":\"unauthorized\"}"));
    try testing.expectEqual(types.AuthError.server_unavailable, M(&scratch, 502, "{\"error\":\"unauthorized\"}"));
    try testing.expectEqual(types.AuthError.unauthorized, M(&scratch, 401, ""));
    try testing.expectEqual(types.AuthError.bad_request, M(&scratch, 400, "garbage"));
    try testing.expectEqual(types.AuthError.account_already_linked, M(&scratch, 409, "{\"error\":\"account_already_linked\",\"msg\":\"x\",\"context\":{}}"));
    try testing.expectEqual(types.AuthError.provider_already_linked, M(&scratch, 409, "{\"error\":\"provider_already_linked\"}"));
    try testing.expectEqual(types.AuthError.verification_failed, M(&scratch, 400, "{\"error\":\"verification_failed\"}"));
    try testing.expectEqual(types.AuthError.unsupported_provider, M(&scratch, 400, "{\"error\":\"unsupported_provider\"}"));
    try testing.expectEqual(types.AuthError.flow_expired, M(&scratch, 404, "{\"error\":\"flow_expired\"}"));
    // The server cannot make the client believe it is in the wrong state.
    try testing.expectEqual(types.AuthError.bad_request, M(&scratch, 400, "{\"error\":\"wrong_state\"}"));
    try testing.expectEqual(types.AuthError.bad_request, M(&scratch, 400, "{\"error\":\"made_up\"}"));
    try testing.expectEqual(types.AuthError.bad_response, M(&scratch, 302, ""));
    try testing.expect(types.AuthError.network.transient());
    try testing.expect(!types.AuthError.unauthorized.transient());
}

test "PKCE: RFC 7636 vector and entropy mapping" {
    const verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
    try testing.expectEqualStrings("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", &pkce.challengeOf(verifier));
    var e: [32]u8 = undefined;
    for (&e, 0..) |*b, i| b.* = @intCast(i);
    try testing.expectEqualStrings("AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8", &pkce.verifierFromEntropy(&e));
    try testing.expectEqual(@as(usize, 43), pkce.verifierFromEntropy(&e).len);
    var st: [16]u8 = @splat(0xff);
    try testing.expectEqualStrings("_____________________w", &pkce.stateFromEntropy(&st));
}

test "constant-time compare" {
    try testing.expect(pkce.ctEql("abc", "abc"));
    try testing.expect(!pkce.ctEql("abc", "abd"));
    try testing.expect(!pkce.ctEql("abc", "abcd"));
    try testing.expect(pkce.ctEql("", ""));
}

test "percent coding and redirect parsing" {
    var out: [64]u8 = undefined;
    try testing.expectEqualStrings("a b/c", pkce.percentDecode(&out, "a%20b%2Fc").?);
    try testing.expectEqualStrings("a b", pkce.percentDecode(&out, "a+b").?);
    try testing.expect(pkce.percentDecode(&out, "bad%2") == null);
    try testing.expect(pkce.percentDecode(&out, "bad%zz") == null);
    var tiny: [2]u8 = undefined;
    try testing.expect(pkce.percentDecode(&tiny, "abc") == null);
    var enc: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&enc);
    try pkce.percentEncode(&w, "com.example.game:/oauth?x=1 é");
    try testing.expectEqualStrings("com.example.game%3A%2Foauth%3Fx%3D1%20%C3%A9", w.buffered());
    const r = pkce.splitRedirect("com.example.game:/oauth?code=abc&state=xyz#frag");
    try testing.expectEqualStrings("com.example.game:/oauth", r.base);
    try testing.expectEqualStrings("code=abc&state=xyz", r.query);
    try testing.expectEqualStrings("xyz", pkce.queryParam(r.query, "state", &out).?);
    try testing.expect(pkce.queryParam(r.query, "nope", &out) == null);
    const bare = pkce.splitRedirect("code=1&state=2");
    try testing.expectEqualStrings("", bare.base);
}

fn startFlow(s: *S, now: u64) !struct { state: [22]u8, verifier: [43]u8 } {
    var entropy: [48]u8 = undefined;
    for (&entropy, 0..) |*b, i| b.* = @intCast(i * 5 + 1);
    const expect_verifier = pkce.verifierFromEntropy(entropy[0..32]);
    const expect_state = pkce.stateFromEntropy(entropy[32..48]);
    try s.beginBrowserFlow(.google, &entropy, now);
    try testing.expectEqual(@as(u8, 0), std.mem.max(u8, &entropy)); // wiped
    return .{ .state = expect_state, .verifier = expect_verifier };
}

test "browser flow: URL, state check, token exchange with the verifier" {
    var s = S.init(cfg());
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    const f = try startFlow(&s, 0);
    try testing.expect(s.view().browser_flow_active);
    const url = s.nextCommand().?.open_browser.slice();
    const challenge = pkce.challengeOf(&f.verifier);
    var expect: [512]u8 = undefined;
    try testing.expectEqualStrings(
        try std.fmt.bufPrint(&expect, "https://api.example.com/v1/auth/oauth/authorize?response_type=code&client_id=game-android&redirect_uri=com.example.game%3A%2Foauth&provider=google&state={s}&code_challenge={s}&code_challenge_method=S256", .{ f.state, challenge }),
        url,
    );
    try testing.expect(std.mem.indexOf(u8, url, &f.verifier) == null); // the verifier never leaves the device

    var redirect: [256]u8 = undefined;
    s.onRedirect(try std.fmt.bufPrint(&redirect, "com.example.game:/oauth?code=one%2Dtime&state={s}", .{f.state}), 1000);
    try testing.expect(!s.view().browser_flow_active);
    try testing.expectEqual(types.SessionState.signing_in, s.view().state);
    const req = try takeRequest(&s, &buf, 1000);
    try testing.expectEqualStrings("/v1/auth/oauth/token", req.route);
    try testing.expectEqualStrings(
        try std.fmt.bufPrint(&expect, "{{\"v\":1,\"provider\":\"google\",\"code\":\"one-time\",\"code_verifier\":\"{s}\",\"redirect_uri\":\"com.example.game:/oauth\"}}", .{f.verifier}),
        req.body,
    );
    s.onResponse(req.id, 200, sessionBody(&rb, "a", "r", 900, ""), 1100);
    try testing.expectEqual(types.SessionState.signed_in, s.view().state);
}

test "browser flow: wrong state, replay, error, expiry, foreign redirect" {
    var s = S.init(cfg());
    var buf: [4096]u8 = undefined;
    var f = try startFlow(&s, 0);
    _ = s.nextCommand();
    var redirect: [256]u8 = undefined;

    // Wrong state: rejected, and the flow is spent: the right state afterwards does not work either.
    s.onRedirect("com.example.game:/oauth?code=c&state=wrong", 10);
    try testing.expectEqual(types.AuthError.state_mismatch, (try expectEvent(&s, .failed)).err);
    s.onRedirect(try std.fmt.bufPrint(&redirect, "com.example.game:/oauth?code=c&state={s}", .{f.state}), 11);
    try testing.expectEqual(types.AuthError.flow_expired, (try expectEvent(&s, .failed)).err);
    try testing.expect(try s.nextRequest(&buf, 12) == null);
    try testing.expectEqual(types.SessionState.signed_out, s.view().state);

    // A missing state is a mismatch, not a pass.
    f = try startFlow(&s, 100);
    s.onRedirect("com.example.game:/oauth?code=c", 101);
    try testing.expectEqual(types.AuthError.state_mismatch, (try expectEvent(&s, .failed)).err);

    // A redirect for another URI is ignored and the flow stays open.
    f = try startFlow(&s, 200);
    s.onRedirect(try std.fmt.bufPrint(&redirect, "evil.app:/oauth?code=c&state={s}", .{f.state}), 201);
    try testing.expect(s.nextEvent() == null);
    try testing.expect(s.view().browser_flow_active);

    // The provider reported an error.
    s.onRedirect("com.example.game:/oauth?error=access_denied&state=x", 202);
    try testing.expectEqual(types.AuthError.verification_failed, (try expectEvent(&s, .failed)).err);

    // The flow expires by the caller's clock, on tick and on a late redirect.
    f = try startFlow(&s, 1000);
    s.tick(1000 + 10 * 60_000);
    try testing.expectEqual(types.AuthError.flow_expired, (try expectEvent(&s, .failed)).err);
    try testing.expect(!s.view().browser_flow_active);
    f = try startFlow(&s, 2_000_000);
    s.onRedirect(try std.fmt.bufPrint(&redirect, "com.example.game:/oauth?code=c&state={s}", .{f.state}), 2_000_000 + 10 * 60_000);
    try testing.expectEqual(types.AuthError.flow_expired, (try expectEvent(&s, .failed)).err);
}

test "browser flow needs config and a browser provider" {
    var s = S.init(cfg());
    var entropy: [48]u8 = @splat(7);
    try testing.expectError(error.UnsupportedProvider, s.beginBrowserFlow(.play_games, &entropy, 0));
    try testing.expectEqual(@as(u8, 0), entropy[0]); // wiped even on refusal
    var bare = S.init(.{ .platform = .ios });
    entropy = @splat(7);
    try testing.expectError(error.UnsupportedProvider, bare.beginBrowserFlow(.apple, &entropy, 0));
}

test "link: challenge nonce, Game Center body, errors" {
    var s = S.init(cfg());
    try guestIn(&s, 0);
    var buf: [4096]u8 = undefined;
    var req: types.Request = undefined;
    try s.requestLinkChallenge(.game_center, 10);
    req = try takeRequest(&s, &buf, 10);
    try testing.expectEqualStrings("/v1/auth/link/challenge", req.route);
    try testing.expectEqualStrings("Bearer acc1", req.headerSlice()[1].value);
    s.onResponse(req.id, 200, "{\"v\":1,\"nonce\":\"n-123\",\"expires_in_s\":300}", 20);
    _ = try expectEvent(&s, .signed_in);
    try testing.expectEqual(@as(u32, 300), (try expectEvent(&s, .link_challenge_ready)).expires_in_s);
    try testing.expectEqualStrings("n-123", s.linkNonce().?);

    try s.link(.{ .game_center = .{
        .team_player_id = "T:abc",
        .bundle_id = "com.example.game",
        .public_key_url = "https://static.gc.apple.com/public-key/gc-prod-4.cer",
        .signature = "c2ln",
        .salt = "c2FsdA==",
        .timestamp_ms = 1700000000123,
    } }, 30);
    try testing.expect(s.linkNonce() == null); // single use
    req = try takeRequest(&s, &buf, 30);
    try testing.expectEqualStrings(
        "{\"v\":1,\"method\":\"game_center\",\"team_player_id\":\"T:abc\",\"bundle_id\":\"com.example.game\"," ++
            "\"public_key_url\":\"https://static.gc.apple.com/public-key/gc-prod-4.cer\",\"signature\":\"c2ln\",\"salt\":\"c2FsdA==\"," ++
            "\"timestamp_ms\":1700000000123,\"nonce\":\"n-123\"}",
        req.body,
    );
    s.onResponse(req.id, 409, "{\"error\":\"account_already_linked\",\"msg\":\"taken\"}", 40);
    try testing.expectEqual(types.AuthError.account_already_linked, (try expectEvent(&s, .failed)).err);
    try testing.expect(!s.view().linked.contains(.game_center));

    try s.link(.{ .play_games = .{ .server_auth_code = "4/x" } }, 50);
    req = try takeRequest(&s, &buf, 50);
    try testing.expectEqualStrings("{\"v\":1,\"method\":\"play_games\",\"server_auth_code\":\"4/x\"}", req.body);
    s.onResponse(req.id, 200, "{\"v\":1,\"status\":\"linked\",\"provider\":\"play_games\",\"linked\":[\"play_games\"]}", 60);
    try testing.expectEqual(types.Provider.play_games, (try expectEvent(&s, .linked)).provider);
    try testing.expect(s.view().linked.contains(.play_games));
}

test "link waits for a refresh and fails when signed out" {
    var s = S.init(cfg());
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    try testing.expectError(error.WrongState, s.link(.{ .play_games = .{ .server_auth_code = "x" } }, 0));
    try guestIn(&s, 0);
    // A stale but still valid token goes out at once while the refresh also starts.
    try s.link(.{ .play_games = .{ .server_auth_code = "y" } }, 850_000);
    const refresh_req = try takeRequest(&s, &buf, 850_000);
    try testing.expectEqual(types.OpKind.refresh, refresh_req.op);
    var early_buf: [4096]u8 = undefined;
    const early = try takeRequest(&s, &early_buf, 850_000);
    try testing.expectEqual(types.OpKind.link, early.op);
    try testing.expectEqualStrings("Bearer acc1", early.headerSlice()[1].value);
    s.onResponse(early.id, 200, "{\"v\":1,\"status\":\"linked\",\"provider\":\"play_games\"}", 850_050);
    s.onResponse(refresh_req.id, 200, sessionBody(&rb, "acc1", "ref1b", 900, ""), 850_060);
    // Past expiry: the link request is held back while the refresh runs, then goes out with the new token.
    const late = 850_000 + 900_001;
    try s.link(.{ .play_games = .{ .server_auth_code = "x" } }, late);
    var req = try takeRequest(&s, &buf, late);
    try testing.expectEqual(types.OpKind.refresh, req.op);
    try testing.expect(try s.nextRequest(&buf, late) == null);
    s.onResponse(req.id, 200, sessionBody(&rb, "acc2", "ref2", 900, ""), late + 100);
    req = try takeRequest(&s, &buf, late + 100);
    try testing.expectEqual(types.OpKind.link, req.op);
    try testing.expectEqualStrings("Bearer acc2", req.headerSlice()[1].value);
}

test "sign-out wipes at once and revokes in the background with bounded retries" {
    var s = S.init(cfg());
    try guestIn(&s, 0);
    _ = s.nextCommand();
    var buf: [4096]u8 = undefined;
    s.signOut(5);
    try testing.expectEqual(types.SessionState.signed_out, s.view().state);
    try testing.expectEqualStrings("", s.view().account_id);
    try testing.expect(s.nextCommand().? == .clear_credential);
    try testing.expect(std.mem.allEqual(u8, &s.access.buf, 0));
    try testing.expect(std.mem.allEqual(u8, &s.refresh_token.buf, 0));
    try testing.expect(std.mem.allEqual(u8, &s.guest_secret.buf, 0));
    _ = try expectEvent(&s, .signed_in);
    _ = try expectEvent(&s, .signed_out);

    var req = try takeRequest(&s, &buf, 5);
    try testing.expectEqual(types.OpKind.sign_out, req.op);
    try testing.expectEqualStrings("{\"v\":1,\"refresh_token\":\"ref1\"}", req.body);
    try testing.expectEqual(@as(usize, 1), req.headerSlice().len); // no bearer: it was wiped
    s.onResponse(req.id, 503, "", 10);
    s.tick(1010);
    req = try takeRequest(&s, &buf, 1010);
    s.onResponse(req.id, 0, "", 1020);
    s.tick(3020);
    req = try takeRequest(&s, &buf, 3020);
    s.onResponse(req.id, 503, "", 3030); // third attempt: dropped
    s.tick(100_000);
    try testing.expect(try s.nextRequest(&buf, 100_000) == null);
    // Signing out again with nothing held does nothing.
    s.signOut(200_000);
    try testing.expect(s.nextEvent() == null);
}

test "sign-out drops in-flight work; a late response is stale" {
    var s = S.init(cfg());
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    try s.signInGuest("d", 0);
    const req = try takeRequest(&s, &buf, 0);
    s.signOut(1);
    s.onResponse(req.id, 200, sessionBody(&rb, "a", "r", 900, ""), 2);
    try testing.expectEqual(types.SessionState.signed_out, s.view().state);
    try testing.expectEqual(@as(usize, 1), s.stats.stale);
}

test "account deletion: success wipes, failure keeps the session" {
    var s = S.init(cfg());
    try guestIn(&s, 0);
    _ = s.nextCommand();
    var buf: [4096]u8 = undefined;
    try s.requestDeletion(10);
    try testing.expectError(error.Busy, s.requestDeletion(10));
    var req = try takeRequest(&s, &buf, 10);
    try testing.expectEqualStrings("/v1/auth/delete", req.route);
    try testing.expectEqualStrings("{\"v\":1,\"confirm\":\"acc-1\"}", req.body);
    s.onResponse(req.id, 500, "", 20);
    try testing.expectEqual(types.SessionState.signed_in, s.view().state);
    try s.requestDeletion(30);
    req = try takeRequest(&s, &buf, 30);
    s.onResponse(req.id, 200, "{\"v\":1,\"status\":\"scheduled\",\"delete_after_s\":2592000}", 40);
    try testing.expectEqual(types.SessionState.signed_out, s.view().state);
    try testing.expect(s.nextCommand().? == .clear_credential);
    _ = try expectEvent(&s, .signed_in);
    try testing.expectEqual(types.AuthError.server_unavailable, (try expectEvent(&s, .failed)).err);
    try testing.expectEqual(@as(u32, 2592000), (try expectEvent(&s, .deletion_requested)).delete_after_s);
    _ = try expectEvent(&s, .signed_out);
    // Nothing left to revoke: deletion ends the tokens server-side.
    try testing.expect(try s.nextRequest(&buf, 41) == null);
}

test "operations check the session state" {
    var s = S.init(cfg());
    var buf: [64]u8 = undefined;
    try testing.expectError(error.WrongState, s.requestDeletion(0));
    try testing.expectError(error.WrongState, s.requestLinkChallenge(.apple, 0));
    try testing.expect(try s.authHeader(&buf, 0) == .unauthenticated);
    try guestIn(&s, 0);
    try testing.expectError(error.WrongState, s.signInGuest("d", 1));
    try testing.expectError(error.WrongState, s.resumeGuest(1));
    var tiny: [4]u8 = undefined;
    try testing.expectError(error.BufferTooSmall, s.authHeader(&tiny, 1));
}

test "a lost response times out as a transport failure" {
    var s = S.init(cfg());
    var buf: [4096]u8 = undefined;
    try s.signInGuest("d", 0);
    _ = try takeRequest(&s, &buf, 0);
    s.tick(29_999);
    try testing.expectEqual(types.SessionState.signing_in, s.view().state);
    s.tick(30_000);
    try testing.expectEqual(types.SessionState.signed_out, s.view().state);
    try testing.expectEqual(types.AuthError.network, (try expectEvent(&s, .failed)).err);
}

test "tokens that do not fit are refused, not truncated" {
    const Tiny = session.Session(.{ .token_bytes = 8 });
    var s = Tiny.init(cfg());
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    try s.signInGuest("d", 0);
    const req = (try s.nextRequest(&buf, 0)).?;
    s.onResponse(req.id, 200, sessionBody(&rb, "much-too-long-for-eight", "r", 900, ""), 1);
    try testing.expectEqual(types.SessionState.signed_out, s.view().state);
    try testing.expectEqual(types.AuthError.bad_response, (s.nextEvent().?).failed.err);
}

test "default footprint" {
    try testing.expect(@sizeOf(S) < 96 * 1024);
    std.debug.print("\nSIZE auth {d}\n", .{@sizeOf(S)});
}
