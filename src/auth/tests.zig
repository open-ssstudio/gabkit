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
    try testing.expectEqualStrings("{\"v\":1,\"platform\":\"android\",\"device_id\":\"device-1\",\"app_version\":\"1.0.0\"}", req.body.bytes());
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
    try testing.expectEqualStrings("Bearer acc1", req.headerSlice()[1].value());
    try testing.expect(std.mem.indexOf(u8, try std.fmt.bufPrint(&out, "{f}", .{s.access}), "acc1") == null);
    // The view carries no token field at all.
    for (comptime std.meta.fieldNames(types.SessionView)) |name| {
        if (std.mem.eql(u8, name, "store_account_token")) continue; // an opaque id, not a credential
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
    try testing.expectEqualStrings("Bearer acc1", (try s.authHeader(&hdr, 839_999)).ready.bytes());
    // 60 s before expiry: refresh starts, once.
    s.tick(840_000);
    try testing.expectEqual(types.SessionState.refreshing, s.view().state);
    for (0..5) |_| _ = try s.authHeader(&hdr, 840_001);
    const req = try takeRequest(&s, &buf, 840_001);
    try testing.expectEqualStrings("/v1/auth/refresh", req.route);
    try testing.expectEqualStrings("{\"v\":1,\"refresh_token\":\"ref1\"}", req.body.bytes());
    try testing.expect(try s.nextRequest(&buf, 840_001) == null); // not twice
    // The stale token still works until it expires, while the refresh is in flight.
    try testing.expectEqualStrings("Bearer acc1", (try s.authHeader(&hdr, 850_000)).ready.bytes());
    try testing.expect(try s.authHeader(&hdr, 900_000) == .wait);
    s.onResponse(req.id, 200, sessionBody(&rb, "acc2", "ref2", 900, ""), 840_100);
    try testing.expectEqual(types.SessionState.signed_in, s.view().state);
    try testing.expectEqual(@as(u64, 840_001 + 900_000), s.view().expires_at_ms);
    try testing.expectEqualStrings("Bearer acc2", (try s.authHeader(&hdr, 900_001)).ready.bytes());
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
    try testing.expectEqualStrings("{\"v\":1,\"method\":\"guest\",\"account_id\":\"acc-1\",\"guest_secret\":\"gs1\"}", req.body.bytes());
    s.onResponse(req.id, 200, sessionBody(&rb, "acc3", "ref3", 900, ""), 900_100);
    try testing.expectEqual(types.SessionState.signed_in, s.view().state);
}

test "a non-guest session with a rejected refresh is gone for good" {
    var s = S.init(cfg());
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    try s.signInWithIdentity(.{ .play_games = .{ .server_auth_code = "4/abc" } }, 0);
    var req = try takeRequest(&s, &buf, 0);
    try testing.expectEqualStrings("{\"v\":1,\"method\":\"play_games\",\"server_auth_code\":\"4/abc\"}", req.body.bytes());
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
    try testing.expectEqualStrings("{\"v\":1,\"refresh_token\":\"ref9\"}", req.body.bytes());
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
        req.body.bytes(),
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
    try testing.expectEqualStrings("Bearer acc1", req.headerSlice()[1].value());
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
        req.body.bytes(),
    );
    s.onResponse(req.id, 409, "{\"error\":\"account_already_linked\",\"msg\":\"taken\"}", 40);
    try testing.expectEqual(types.AuthError.account_already_linked, (try expectEvent(&s, .failed)).err);
    try testing.expect(!s.view().linked.contains(.game_center));

    try s.link(.{ .play_games = .{ .server_auth_code = "4/x" } }, 50);
    req = try takeRequest(&s, &buf, 50);
    try testing.expectEqualStrings("{\"v\":1,\"method\":\"play_games\",\"server_auth_code\":\"4/x\"}", req.body.bytes());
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
    try testing.expectEqualStrings("Bearer acc1", early.headerSlice()[1].value());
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
    try testing.expectEqualStrings("Bearer acc2", req.headerSlice()[1].value());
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
    try testing.expect(std.mem.allEqual(u8, &s.access.store.bytes, 0));
    try testing.expect(std.mem.allEqual(u8, &s.refresh_token.store.bytes, 0));
    try testing.expect(std.mem.allEqual(u8, &s.guest_secret.store.bytes, 0));
    _ = try expectEvent(&s, .signed_in);
    _ = try expectEvent(&s, .signed_out);

    var req = try takeRequest(&s, &buf, 5);
    try testing.expectEqual(types.OpKind.sign_out, req.op);
    try testing.expectEqualStrings("{\"v\":1,\"refresh_token\":\"ref1\"}", req.body.bytes());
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
    try testing.expectEqualStrings("{\"v\":1,\"confirm\":\"acc-1\"}", req.body.bytes());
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

// ---- review fixes ------------------------------------------------------------------------------------------

fn sessionFor(buf: []u8, account: []const u8, access: []const u8, refresh: []const u8, guest: bool, extra: []const u8) []const u8 {
    return std.fmt.bufPrint(
        buf,
        "{{\"v\":1,\"account_id\":\"{s}\",\"access_token\":\"{s}\",\"refresh_token\":\"{s}\",\"expires_in_s\":900,\"guest\":{},\"linked\":[]{s}}}",
        .{ account, access, refresh, guest, extra },
    ) catch unreachable;
}

test "a 401 on the game's own request marks the token unusable and starts one refresh" {
    var s = S.init(cfg());
    try guestIn(&s, 0);
    _ = s.nextCommand();
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    var hdr: [256]u8 = undefined;
    const ready = (try s.authHeader(&hdr, 1000)).ready;
    try testing.expectEqualStrings("Bearer acc1", ready.bytes());
    s.onUnauthorized(ready.generation, 1000);
    s.onUnauthorized(ready.generation, 1000); // a second 401 does not start a second refresh
    try testing.expect(try s.authHeader(&hdr, 1001) == .wait);
    const req = try takeRequest(&s, &buf, 1001);
    try testing.expectEqual(types.OpKind.refresh, req.op);
    try testing.expect(try s.nextRequest(&buf, 1001) == null);
    s.onResponse(req.id, 200, sessionBody(&rb, "acc2", "ref2", 900, ""), 1100);
    const fresh = (try s.authHeader(&hdr, 1200)).ready;
    try testing.expectEqualStrings("Bearer acc2", fresh.bytes());
    try testing.expect(fresh.generation != ready.generation);
    // A late 401 for a request that carried the replaced token does not throw away the new one.
    s.onUnauthorized(ready.generation, 1300);
    try testing.expectEqualStrings("Bearer acc2", (try s.authHeader(&hdr, 1300)).ready.bytes());
    try testing.expect(try s.nextRequest(&buf, 1300) == null);
    s.onUnauthorized(fresh.generation, 1400); // a 401 for the current token does
    try testing.expect(try s.authHeader(&hdr, 1400) == .wait);

    var out = S.init(cfg());
    out.onUnauthorized(0, 0); // not signed in: nothing happens
    try testing.expect(try out.nextRequest(&buf, 0) == null);
}

test "a refresh answered with a 404 or a captive-portal page keeps the session and retries" {
    var s = S.init(cfg());
    try guestIn(&s, 0);
    _ = s.nextCommand();
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    s.tick(850_000);
    var req = try takeRequest(&s, &buf, 850_000);
    s.onResponse(req.id, 404, "<html>sign in to the wifi</html>", 850_100);
    try testing.expectEqual(types.SessionState.refreshing, s.view().state);
    s.tick(851_100);
    req = try takeRequest(&s, &buf, 851_100);
    s.onResponse(req.id, 400, "{\"error\":\"something_new\"}", 851_200);
    try testing.expectEqual(types.SessionState.refreshing, s.view().state);
    s.tick(853_200);
    req = try takeRequest(&s, &buf, 853_200);
    s.onResponse(req.id, 200, sessionBody(&rb, "acc2", "ref2", 900, ""), 853_300);
    try testing.expectEqual(types.SessionState.signed_in, s.view().state);
    _ = try expectEvent(&s, .signed_in);
    try testing.expectEqual(types.AuthError.bad_request, (try expectEvent(&s, .failed)).err);
    try testing.expectEqual(types.AuthError.bad_request, (try expectEvent(&s, .failed)).err);
    _ = try expectEvent(&s, .refreshed);
}

test "a guest secret never outlives its account" {
    var s = S.init(cfg());
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    try guestIn(&s, 0); // account acc-1, guest secret gs1
    _ = s.nextCommand();
    s.tick(850_000);
    var req = try takeRequest(&s, &buf, 850_000);
    s.onResponse(req.id, 401, "{\"error\":\"refresh_rejected\"}", 850_100);
    try testing.expect(s.view().can_resume_guest);
    _ = s.nextCommand();
    // The player signs in with Play Games instead, which is a different account.
    try s.signInWithIdentity(.{ .play_games = .{ .server_auth_code = "c" } }, 900_000);
    req = try takeRequest(&s, &buf, 900_000);
    s.onResponse(req.id, 200, sessionFor(&rb, "acc-P", "aP", "rP", false, ""), 900_100);
    try testing.expectEqualStrings("acc-P", s.view().account_id);
    try testing.expect(!s.view().can_resume_guest);
    const cred = s.nextCommand().?.store_credential.reveal();
    try testing.expect(std.mem.indexOf(u8, cred, "gs1") == null);
    try testing.expect(std.mem.allEqual(u8, &s.guest_secret.store.bytes, 0));

    // A non-guest response without a secret clears a stale one even when the account id is the same.
    var s2 = S.init(cfg());
    try guestIn(&s2, 0);
    s2.tick(850_000);
    req = try takeRequest(&s2, &buf, 850_000);
    s2.onResponse(req.id, 401, "{\"error\":\"refresh_rejected\"}", 850_100);
    try testing.expect(s2.view().can_resume_guest);
    try s2.signInWithIdentity(.{ .play_games = .{ .server_auth_code = "c" } }, 900_000);
    req = try takeRequest(&s2, &buf, 900_000);
    s2.onResponse(req.id, 200, sessionFor(&rb, "acc-1", "a", "r", false, ""), 900_100);
    try testing.expect(!s2.view().can_resume_guest);
}

test "a second sign-out does not overwrite the first revoke" {
    var s = S.init(cfg());
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    try guestIn(&s, 0); // refresh token ref1
    s.signOut(5);
    const first = try takeRequest(&s, &buf, 5); // on the wire, not answered yet
    try testing.expectEqualStrings("{\"v\":1,\"refresh_token\":\"ref1\"}", first.body.bytes());
    // The player signs in again and out again while the first revoke is still retrying.
    try s.signInGuest("d2", 6);
    var buf2: [4096]u8 = undefined;
    const g = try takeRequest(&s, &buf2, 6);
    s.onResponse(g.id, 200, sessionFor(&rb, "acc-2", "a2", "ref2", true, ",\"guest_secret\":\"gs2\""), 7);
    s.signOut(8);
    try testing.expect(try s.nextRequest(&buf2, 8) == null); // queued behind the first
    s.onResponse(first.id, 200, "", 9);
    const second = try takeRequest(&s, &buf, 9);
    try testing.expectEqual(types.OpKind.sign_out, second.op);
    try testing.expectEqualStrings("{\"v\":1,\"refresh_token\":\"ref2\"}", second.body.bytes());
    s.onResponse(second.id, 200, "", 10);
    try testing.expect(try s.nextRequest(&buf, 11) == null);
    try testing.expectEqual(@as(u8, 0), s.revoke_len);
}

test "the revoke queue is bounded and drops the oldest waiting revoke" {
    const One = session.Session(.{ .max_pending_revokes = 1 });
    var s = One.init(cfg());
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    const seq = [3][]const u8{ "r-a", "r-b", "r-c" };
    var first_id: u32 = 0;
    for (seq, 0..) |tok, i| {
        try s.signInGuest("d", 0);
        var b: [4096]u8 = undefined;
        const g = (try s.nextRequest(&b, 0)).?;
        s.onResponse(g.id, 200, sessionFor(&rb, "acc", "a", tok, true, ",\"guest_secret\":\"g\""), 0);
        s.signOut(0);
        if (i == 0) {
            const r = (try s.nextRequest(&buf, 0)).?;
            first_id = r.id;
        }
    }
    s.onResponse(first_id, 200, "", 1);
    const next = (try s.nextRequest(&buf, 1)).?;
    try testing.expectEqualStrings("{\"v\":1,\"refresh_token\":\"r-c\"}", next.body.bytes()); // r-b was the oldest waiting
}

test "an expired session takes its bearer requests and link challenge with it" {
    var s = S.init(cfg());
    var buf: [4096]u8 = undefined;
    try guestIn(&s, 0);
    _ = s.nextCommand();
    try s.requestLinkChallenge(.game_center, 10);
    var req = try takeRequest(&s, &buf, 10);
    s.onResponse(req.id, 200, "{\"v\":1,\"nonce\":\"n-1\",\"expires_in_s\":300}", 11);
    try testing.expectEqualStrings("n-1", s.linkNonce().?);
    try s.requestDeletion(12); // queued, bearer
    s.tick(850_000);
    req = try takeRequest(&s, &buf, 850_000);
    try testing.expectEqual(types.OpKind.refresh, req.op);
    s.onResponse(req.id, 401, "{\"error\":\"refresh_rejected\"}", 850_100);
    try testing.expectEqual(types.SessionState.expired, s.view().state);
    try testing.expect(s.linkNonce() == null);
    try testing.expect(try s.nextRequest(&buf, 850_200) == null);
    var saw_delete_failed = false;
    while (s.nextEvent()) |ev| switch (ev) {
        .failed => |f| if (f.op == .delete_account and f.err == .unauthorized) {
            saw_delete_failed = true;
        },
        else => {},
    };
    try testing.expect(saw_delete_failed);
    // A new account's link cannot be sent under the old bearer, nor with the old nonce.
    try testing.expectError(error.WrongState, s.link(.{ .play_games = .{ .server_auth_code = "x" } }, 850_300));
}

test "{any} prints no secret bytes: requests, headers, credentials and Secret" {
    var s = S.init(cfg());
    try guestIn(&s, 0);
    var buf: [4096]u8 = undefined;
    var out: [8192]u8 = undefined;
    const cmd = s.nextCommand().?;
    const any_cmd = try std.fmt.bufPrint(&out, "{any}", .{cmd});
    try testing.expect(std.mem.indexOf(u8, any_cmd, "ref1") == null);
    try testing.expect(std.mem.indexOf(u8, any_cmd, "gs1") == null);
    try testing.expect(std.mem.indexOf(u8, any_cmd, "114, 101, 102") == null); // "ref" as decimal bytes
    try s.requestDeletion(10);
    const req = try takeRequest(&s, &buf, 10);
    const any_req = try std.fmt.bufPrint(&out, "{any}", .{req});
    try testing.expect(std.mem.indexOf(u8, any_req, "acc1") == null);
    try testing.expect(std.mem.indexOf(u8, any_req, "97, 99, 99, 49") == null); // "acc1"
    try testing.expect(std.mem.indexOf(u8, any_req, "66, 101, 97, 114, 101, 114") == null); // "Bearer"
    try testing.expect(std.mem.indexOf(u8, any_req, "34, 118, 34") == null); // `"v"` of the body
    const any_secret = try std.fmt.bufPrint(&out, "{any}", .{s.refresh_token});
    try testing.expect(std.mem.indexOf(u8, any_secret, "114, 101, 102") == null);
    try testing.expectEqualStrings("Bearer acc1", req.headerSlice()[1].value());
}

test "browser link: the challenge nonce rides the authorization URL and the token exchange" {
    var s = S.init(cfg());
    var buf: [4096]u8 = undefined;
    var entropy: [48]u8 = undefined;
    for (&entropy, 0..) |*b, i| b.* = @intCast(i * 3 + 1);
    const state = pkce.stateFromEntropy(entropy[32..48]);
    try guestIn(&s, 0);
    _ = s.nextCommand();
    // The sign-in flow is for signed-out players; linking needs a challenge first.
    try testing.expectError(error.WrongState, s.beginBrowserFlow(.apple, &entropy, 1));
    for (&entropy, 0..) |*b, i| b.* = @intCast(i * 3 + 1);
    try testing.expectError(error.WrongState, s.beginBrowserLink(.apple, &entropy, 1));
    try testing.expectEqual(@as(u8, 0), entropy[0]);

    try s.requestLinkChallenge(.apple, 2);
    var req = try takeRequest(&s, &buf, 2);
    s.onResponse(req.id, 200, "{\"v\":1,\"nonce\":\"n 1\",\"expires_in_s\":300}", 3);
    for (&entropy, 0..) |*b, i| b.* = @intCast(i * 3 + 1);
    try s.beginBrowserLink(.apple, &entropy, 4);
    try testing.expect(s.linkNonce() == null); // used up
    const url = s.nextCommand().?.open_browser.slice();
    try testing.expect(std.mem.indexOf(u8, url, "provider=apple") != null);
    try testing.expect(std.mem.endsWith(u8, url, "&nonce=n%201"));

    var redirect: [256]u8 = undefined;
    s.onRedirect(try std.fmt.bufPrint(&redirect, "com.example.game:/oauth?code=c1&state={s}", .{state}), 5);
    req = try takeRequest(&s, &buf, 5);
    try testing.expectEqual(types.OpKind.link, req.op);
    try testing.expectEqualStrings("/v1/auth/link", req.route);
    try testing.expectEqualStrings("Bearer acc1", req.headerSlice()[1].value());
    try testing.expect(std.mem.indexOf(u8, req.body.bytes(), "\"method\":\"oauth\",\"provider\":\"apple\",\"code\":\"c1\"") != null);
    try testing.expect(std.mem.indexOf(u8, req.body.bytes(), "\"nonce\":\"n 1\"") != null);
    s.onResponse(req.id, 200, "{\"v\":1,\"status\":\"linked\",\"provider\":\"apple\",\"linked\":[\"apple\"]}", 6);
    try testing.expect(s.view().linked.contains(.apple));
    try testing.expectEqual(types.SessionState.signed_in, s.view().state);
}

test "the server-issued store account token reaches the view and the credential" {
    var s = S.init(cfg());
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    try s.signInGuest("d", 0);
    var req = try takeRequest(&s, &buf, 0);
    s.onResponse(req.id, 200, sessionFor(&rb, "acc-1", "a", "r", true, ",\"guest_secret\":\"g\",\"store_account_token\":\"acct-store-9\""), 1);
    try testing.expectEqualStrings("acct-store-9", s.view().store_account_token);
    const cred = s.nextCommand().?.store_credential.reveal();
    try testing.expect(std.mem.indexOf(u8, cred, "\"store_account_token\":\"acct-store-9\"") != null);

    // Loaded from the credential before any refresh has answered.
    var s2 = S.init(cfg());
    s2.onCredential(cred, 0);
    try testing.expectEqualStrings("acct-store-9", s2.view().store_account_token);

    // A refresh without one keeps it; sign-out clears it.
    s.tick(850_000);
    req = try takeRequest(&s, &buf, 850_000);
    s.onResponse(req.id, 200, sessionFor(&rb, "acc-1", "a2", "r2", true, ""), 850_100);
    try testing.expectEqualStrings("acct-store-9", s.view().store_account_token);
    s.signOut(850_200);
    try testing.expectEqualStrings("", s.view().store_account_token);

    // Bad shapes (a space, 65 bytes, and on iOS anything but a UUID) never fail the session: the rest is applied, the
    // token is dropped and an event says so.
    var bad = S.init(cfg());
    try bad.signInGuest("d", 0);
    req = try takeRequest(&bad, &buf, 0);
    bad.onResponse(req.id, 200, sessionFor(&rb, "acc-1", "a", "r", true, ",\"store_account_token\":\"has space\""), 1);
    try testing.expectEqual(types.SessionState.signed_in, bad.view().state);
    try testing.expectEqualStrings("", bad.view().store_account_token);
    _ = try expectEvent(&bad, .signed_in);
    _ = try expectEvent(&bad, .store_account_token_rejected);
    try testing.expectEqual(@as(u32, 1), bad.stats.bad_store_tokens);

    var ios = S.init(.{ .platform = .ios });
    try ios.signInGuest("d", 0);
    req = try takeRequest(&ios, &buf, 0);
    ios.onResponse(req.id, 200, sessionFor(&rb, "acc-1", "a", "r", true, ",\"store_account_token\":\"not-a-uuid\""), 1);
    try testing.expectEqual(types.SessionState.signed_in, ios.view().state);
    try testing.expectEqualStrings("", ios.view().store_account_token);
    ios.signOut(1);
    try ios.signInGuest("d", 2);
    req = try takeRequest(&ios, &buf, 2);
    ios.onResponse(req.id, 200, sessionFor(&rb, "acc-1", "a", "r", true, ",\"store_account_token\":\"6b0d8d3e-5b6a-4a2e-9b57-0f1c2d3e4f50\""), 3);
    try testing.expectEqualStrings("6b0d8d3e-5b6a-4a2e-9b57-0f1c2d3e4f50", ios.view().store_account_token);
}

test "a session response that does not fit changes nothing" {
    const Tiny = session.Session(.{ .token_bytes = 8 });
    var s = Tiny.init(cfg());
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    try s.signInGuest("d", 0);
    var req = (try s.nextRequest(&buf, 0)).?;
    s.onResponse(req.id, 200, sessionFor(&rb, "acc-1", "acc1", "ref1", true, ",\"guest_secret\":\"gs1\""), 1);
    try testing.expectEqual(types.SessionState.signed_in, s.view().state);
    s.tick(850_000);
    req = (try s.nextRequest(&buf, 850_000)).?;
    // A short access token but a refresh token that does not fit: neither may be applied.
    s.onResponse(req.id, 200, sessionFor(&rb, "acc-1", "new1", "much-too-long-refresh", true, ""), 850_100);
    try testing.expectEqualStrings("acc1", s.access.reveal());
    try testing.expectEqualStrings("ref1", s.refresh_token.reveal());
    s.tick(852_100);
    req = (try s.nextRequest(&buf, 852_100)).?;
    try testing.expectEqualStrings("{\"v\":1,\"refresh_token\":\"ref1\"}", req.body.bytes());

    // A sign-in whose guest secret does not fit leaves the session signed out and empty.
    var t = Tiny.init(cfg());
    try t.signInGuest("d", 0);
    req = (try t.nextRequest(&buf, 0)).?;
    var secret: [300]u8 = @splat('s');
    var extra: [400]u8 = undefined;
    const extra_s = try std.fmt.bufPrint(&extra, ",\"guest_secret\":\"{s}\"", .{&secret});
    t.onResponse(req.id, 200, sessionFor(&rb, "acc-1", "acc1", "ref1", true, extra_s), 1);
    try testing.expectEqual(types.SessionState.signed_out, t.view().state);
    try testing.expectEqualStrings("", t.view().account_id);
    try testing.expect(t.access.isEmpty());
}

test "a redirect needs the full registered URL; a bare query string is ignored" {
    var s = S.init(cfg());
    const f = try startFlow(&s, 0);
    _ = s.nextCommand();
    var redirect: [256]u8 = undefined;
    s.onRedirect(try std.fmt.bufPrint(&redirect, "code=c&state={s}", .{f.state}), 1);
    try testing.expect(s.nextEvent() == null);
    try testing.expect(s.view().browser_flow_active);
    // A longer path with the registered one as a prefix is not the registered redirect either.
    s.onRedirect(try std.fmt.bufPrint(&redirect, "com.example.game:/oauth/evil?code=c&state={s}", .{f.state}), 2);
    try testing.expect(s.view().browser_flow_active);
    try testing.expectEqual(@as(u8, 3), (types.Backoff{}).revoke_attempts);
}

test "a refresh with an unusable store token still rotates the pair and keeps the old token" {
    var s = S.init(cfg());
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    try s.signInGuest("d", 0);
    var req = try takeRequest(&s, &buf, 0);
    s.onResponse(req.id, 200, sessionFor(&rb, "acc-1", "a1", "r1", true, ",\"guest_secret\":\"g\",\"store_account_token\":\"tok-ok\""), 1);
    s.tick(850_000);
    req = try takeRequest(&s, &buf, 850_000);
    s.onResponse(req.id, 200, sessionFor(&rb, "acc-1", "a2", "r2", true, ",\"store_account_token\":\"has space\""), 850_100);
    // The rotated pair is in use: retrying the retired r1 would trip reuse detection and log the player out.
    try testing.expectEqual(types.SessionState.signed_in, s.view().state);
    try testing.expectEqualStrings("a2", s.access.reveal());
    try testing.expectEqualStrings("r2", s.refresh_token.reveal());
    try testing.expectEqualStrings("tok-ok", s.view().store_account_token);
    _ = try expectEvent(&s, .signed_in);
    _ = try expectEvent(&s, .refreshed);
    _ = try expectEvent(&s, .store_account_token_rejected);
    try testing.expect(s.nextCommand().? == .store_credential);
}

test "a browser link does not survive its session: expiry, then another account, then the redirect" {
    var s = S.init(cfg());
    var buf: [4096]u8 = undefined;
    var rb: [1024]u8 = undefined;
    var entropy: [48]u8 = undefined;
    for (&entropy, 0..) |*b, i| b.* = @intCast(i * 3 + 1);
    const state = pkce.stateFromEntropy(entropy[32..48]);
    try guestIn(&s, 0); // account A
    _ = s.nextCommand();
    try s.requestLinkChallenge(.apple, 1);
    var req = try takeRequest(&s, &buf, 1);
    s.onResponse(req.id, 200, "{\"v\":1,\"nonce\":\"nonce-A\",\"expires_in_s\":300}", 2);
    try s.beginBrowserLink(.apple, &entropy, 3);
    try testing.expect(s.view().browser_flow_active);
    // A 401 forces a refresh well inside the flow's ten minutes, and A's refresh is rejected.
    var hdr: [64]u8 = undefined;
    s.onUnauthorized((try s.authHeader(&hdr, 4)).ready.generation, 4);
    req = try takeRequest(&s, &buf, 5);
    s.onResponse(req.id, 401, "{\"error\":\"refresh_rejected\"}", 6);
    try testing.expectEqual(types.SessionState.expired, s.view().state);
    try testing.expect(!s.view().browser_flow_active);
    // Another account signs in, then the redirect that was meant for A arrives.
    try s.signInWithIdentity(.{ .play_games = .{ .server_auth_code = "c" } }, 7);
    req = try takeRequest(&s, &buf, 7);
    s.onResponse(req.id, 200, sessionFor(&rb, "acc-B", "aB", "rB", false, ""), 8);
    var redirect: [256]u8 = undefined;
    s.onRedirect(try std.fmt.bufPrint(&redirect, "com.example.game:/oauth?code=c1&state={s}", .{state}), 9);
    try testing.expect(try s.nextRequest(&buf, 10) == null); // no POST /v1/auth/link with A's nonce under B's bearer
    try testing.expectEqualStrings("acc-B", s.view().account_id);
}

test "initInPlace sets the session up where it lives" {
    const p = try testing.allocator.create(S);
    defer testing.allocator.destroy(p);
    p.initInPlace(cfg());
    try guestIn(p, 0);
    try testing.expectEqual(types.SessionState.signed_in, p.view().state);
}

test "the header value never prints under {any}" {
    var s = S.init(cfg());
    try guestIn(&s, 0);
    var hdr: [64]u8 = undefined;
    const h = try s.authHeader(&hdr, 1000);
    var out: [512]u8 = undefined;
    const text = try std.fmt.bufPrint(&out, "{any}", .{h});
    try testing.expect(std.mem.indexOf(u8, text, "66, 101, 97, 114, 101, 114") == null); // "Bearer"
    try testing.expect(std.mem.indexOf(u8, text, "Bearer") == null);
}

test "no sign-in before the stored credential was answered" {
    var s = S.init(cfg());
    var entropy: [48]u8 = @splat(7);
    s.start();
    try testing.expect(s.credentialPending());
    try testing.expectError(error.WrongState, s.signInGuest("device-1", 0));
    try testing.expectError(error.WrongState, s.resumeGuest(0));
    try testing.expectError(error.WrongState, s.signInWithIdentity(.{ .play_games = .{ .server_auth_code = "c" } }, 0));
    try testing.expectError(error.WrongState, s.beginBrowserFlow(.apple, &entropy, 0));
    try testing.expectEqual(types.SessionState.signed_out, s.view().state);
    try testing.expect(s.nextCommand().? == .load_credential);

    // Answered with nothing: sign-in works.
    s.onCredential(null, 1);
    try testing.expect(!s.credentialPending());
    try testing.expect(!(try expectEvent(&s, .loaded)).has_session);
    try s.signInGuest("device-1", 2);
    try testing.expectEqual(types.SessionState.signing_in, s.view().state);
}

test "loaded with a stored session, then sign-in is refused as before" {
    var s = S.init(cfg());
    s.start();
    _ = s.nextCommand();
    s.onCredential("{\"v\":1,\"account_id\":\"acc-1\",\"refresh_token\":\"ref9\",\"guest_secret\":\"gs1\",\"guest\":true}", 5);
    try testing.expect((try expectEvent(&s, .loaded)).has_session);
    try testing.expectError(error.WrongState, s.signInGuest("device-1", 6));
}

test "a late credential answer does not replace a running session" {
    var s = S.init(cfg()); // never called start: a host that signs in on its own
    try guestIn(&s, 0);
    try testing.expectEqual(types.SessionState.signed_in, s.view().state);
    while (s.nextEvent()) |_| {}
    s.onCredential("{\"v\":1,\"account_id\":\"other\",\"refresh_token\":\"x\",\"guest_secret\":\"y\",\"guest\":true}", 100);
    try testing.expect((try expectEvent(&s, .loaded)).has_session);
    try testing.expectEqualStrings("acc-1", s.view().account_id);
    try testing.expectEqual(types.SessionState.signed_in, s.view().state);
}
