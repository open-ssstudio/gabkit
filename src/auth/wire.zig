//! The wire contract with the game server's account routes (docs/auth.md "Wire contract"): body builders, response
//! parsers and the error mapping. JSON, version 1. Bodies go into caller buffers; responses parse into scratch.

const std = @import("std");
const types = @import("types.zig");

pub const version: u32 = 1;

fn emit(out: []u8, value: anytype) error{TooLong}![]const u8 {
    var w = std.Io.Writer.fixed(out);
    std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &w) catch return error.TooLong;
    return w.buffered();
}

pub fn guestBody(out: []u8, platform: types.Platform, device_id: []const u8, app_version: []const u8) error{TooLong}![]const u8 {
    return emit(out, .{ .v = version, .platform = @tagName(platform), .device_id = device_id, .app_version = app_version });
}

pub fn guestSignInBody(out: []u8, account_id: []const u8, guest_secret: []const u8) error{TooLong}![]const u8 {
    return emit(out, .{ .v = version, .method = "guest", .account_id = account_id, .guest_secret = guest_secret });
}

/// Sign-in and link share the identity fields; link adds the optional challenge `nonce`.
pub fn identityBody(out: []u8, identity: types.PlatformIdentity, nonce: ?[]const u8) error{TooLong}![]const u8 {
    return switch (identity) {
        .play_games => |p| emit(out, .{ .v = version, .method = "play_games", .server_auth_code = p.server_auth_code, .nonce = nonce }),
        .game_center => |g| emit(out, .{
            .v = version,
            .method = "game_center",
            .team_player_id = g.team_player_id,
            .bundle_id = g.bundle_id,
            .public_key_url = g.public_key_url,
            .signature = g.signature,
            .salt = g.salt,
            .timestamp_ms = g.timestamp_ms,
            .nonce = nonce,
        }),
    };
}

pub fn refreshBody(out: []u8, refresh_token: []const u8) error{TooLong}![]const u8 {
    return emit(out, .{ .v = version, .refresh_token = refresh_token });
}

pub fn oauthTokenBody(out: []u8, provider: types.Provider, code: []const u8, verifier: []const u8, redirect_uri: []const u8) error{TooLong}![]const u8 {
    return emit(out, .{
        .v = version,
        .provider = @tagName(provider),
        .code = code,
        .code_verifier = verifier,
        .redirect_uri = redirect_uri,
    });
}

/// Browser link: the signed-in player's authorization code, with the challenge nonce the authorize URL carried.
pub fn oauthLinkBody(out: []u8, provider: types.Provider, code: []const u8, verifier: []const u8, redirect_uri: []const u8, nonce: []const u8) error{TooLong}![]const u8 {
    return emit(out, .{
        .v = version,
        .method = "oauth",
        .provider = @tagName(provider),
        .code = code,
        .code_verifier = verifier,
        .redirect_uri = redirect_uri,
        .nonce = nonce,
    });
}

pub fn linkChallengeBody(out: []u8, provider: types.Provider) error{TooLong}![]const u8 {
    return emit(out, .{ .v = version, .provider = @tagName(provider) });
}

pub fn signOutBody(out: []u8, refresh_token: []const u8) error{TooLong}![]const u8 {
    return emit(out, .{ .v = version, .refresh_token = refresh_token });
}

pub fn deleteBody(out: []u8, account_id: []const u8) error{TooLong}![]const u8 {
    return emit(out, .{ .v = version, .confirm = account_id });
}

pub fn credentialBlob(out: []u8, account_id: []const u8, refresh_token: []const u8, guest_secret: []const u8, guest: bool, store_account_token: []const u8) error{TooLong}![]const u8 {
    const token: ?[]const u8 = if (store_account_token.len == 0) null else store_account_token;
    return emit(out, .{
        .v = version,
        .account_id = account_id,
        .refresh_token = refresh_token,
        .guest_secret = guest_secret,
        .guest = guest,
        .store_account_token = token,
    });
}

pub const WireSession = struct {
    v: ?u32 = null,
    account_id: []const u8 = "",
    access_token: []const u8 = "",
    refresh_token: []const u8 = "",
    expires_in_s: u64 = 0,
    guest: bool = false,
    /// Only the guest-create response carries one.
    guest_secret: []const u8 = "",
    linked: []const []const u8 = &.{},
    /// The id the store receipt is bound to (docs/store.md). Optional: a server without a store omits it.
    store_account_token: []const u8 = "",
};

/// Longest access token lifetime accepted.
pub const max_expires_in_s: u64 = 30 * 24 * 3600;

pub fn parseSession(scratch: []u8, body: []const u8) ?WireSession {
    var fba = std.heap.FixedBufferAllocator.init(scratch);
    const s = std.json.parseFromSliceLeaky(WireSession, fba.allocator(), body, .{ .ignore_unknown_fields = true }) catch return null;
    if (s.v) |v| if (v != version) return null;
    if (s.account_id.len == 0 or s.access_token.len == 0 or s.refresh_token.len == 0) return null;
    if (s.expires_in_s == 0) return null;
    return s;
}

pub const credential_blob_fields = struct {
    v: ?u32 = null,
    account_id: []const u8 = "",
    refresh_token: []const u8 = "",
    guest_secret: []const u8 = "",
    guest: bool = false,
    store_account_token: []const u8 = "",
};

pub fn parseCredential(scratch: []u8, blob: []const u8) ?credential_blob_fields {
    var fba = std.heap.FixedBufferAllocator.init(scratch);
    const c = std.json.parseFromSliceLeaky(credential_blob_fields, fba.allocator(), blob, .{ .ignore_unknown_fields = true }) catch return null;
    if (c.v != version) return null;
    if (c.account_id.len == 0) return null;
    if (c.refresh_token.len == 0 and c.guest_secret.len == 0) return null;
    return c;
}

pub const WireChallenge = struct { v: ?u32 = null, nonce: []const u8 = "", expires_in_s: u32 = 0 };

pub fn parseChallenge(scratch: []u8, body: []const u8) ?WireChallenge {
    var fba = std.heap.FixedBufferAllocator.init(scratch);
    const c = std.json.parseFromSliceLeaky(WireChallenge, fba.allocator(), body, .{ .ignore_unknown_fields = true }) catch return null;
    if (c.v) |v| if (v != version) return null;
    if (c.nonce.len == 0) return null;
    return c;
}

pub const WireLinked = struct { v: ?u32 = null, status: []const u8 = "", provider: []const u8 = "", linked: []const []const u8 = &.{} };

pub fn parseLinked(scratch: []u8, body: []const u8) ?WireLinked {
    var fba = std.heap.FixedBufferAllocator.init(scratch);
    const l = std.json.parseFromSliceLeaky(WireLinked, fba.allocator(), body, .{ .ignore_unknown_fields = true }) catch return null;
    if (l.v) |v| if (v != version) return null;
    if (!std.mem.eql(u8, l.status, "linked")) return null;
    return l;
}

pub const WireDeleted = struct { v: ?u32 = null, status: []const u8 = "", delete_after_s: u32 = 0 };

pub fn parseDeleted(scratch: []u8, body: []const u8) ?WireDeleted {
    var fba = std.heap.FixedBufferAllocator.init(scratch);
    const d = std.json.parseFromSliceLeaky(WireDeleted, fba.allocator(), body, .{ .ignore_unknown_fields = true }) catch return null;
    if (d.v) |v| if (v != version) return null;
    if (!std.mem.eql(u8, d.status, "scheduled")) return null;
    return d;
}

const WireError = struct {
    @"error": []const u8 = "",
};

pub fn providerFromWire(name: []const u8) ?types.Provider {
    return std.meta.stringToEnum(types.Provider, name);
}

/// Maps a failed response to the game's error set. Transport failures, 429 and 5xx win over the body (a proxy can put
/// anything in an error page); then the server's `error` code; then the HTTP status class. Client-only codes
/// (`wrong_state`, `busy`) are never taken from the wire.
pub fn mapError(scratch: []u8, http_status: u16, body: []const u8) types.AuthError {
    if (http_status == 0 or http_status == 408) return .network;
    if (http_status == 429) return .rate_limited;
    if (http_status >= 500) return .server_unavailable;
    if (body.len != 0) {
        var fba = std.heap.FixedBufferAllocator.init(scratch);
        if (std.json.parseFromSliceLeaky(WireError, fba.allocator(), body, .{ .ignore_unknown_fields = true })) |e| {
            if (types.AuthError.fromWire(e.@"error")) |code| switch (code) {
                .wrong_state, .busy => {},
                else => return code,
            };
        } else |_| {}
    }
    if (http_status == 401) return .unauthorized;
    if (http_status >= 400) return .bad_request;
    return .bad_response;
}
