//! Plain data for gk_auth: fixed-capacity strings, secrets that print redacted, the error set, request
//! descriptors, host commands and game events. Nothing here allocates.

const std = @import("std");

/// A fixed-capacity byte string stored inline.
pub fn Str(comptime cap: usize) type {
    return struct {
        const Self = @This();
        pub const capacity = cap;
        const Len = std.math.IntFittingRange(0, cap);

        buf: [cap]u8 = undefined,
        len: Len = 0,

        pub fn set(self: *Self, s: []const u8) error{TooLong}!void {
            if (s.len > cap) return error.TooLong;
            @memcpy(self.buf[0..s.len], s);
            self.len = @intCast(s.len);
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }

        pub fn eql(self: *const Self, s: []const u8) bool {
            return std.mem.eql(u8, self.slice(), s);
        }
    };
}

/// Secret bytes: a token, credential blob or verifier. `{f}` prints `<redacted>`, and `{any}` prints the bytes as
/// `.{ ... }` because they sit inside a plain untagged union, which std's formatter does not look into. So a secret
/// handed to a logger by accident, with either specifier, stays out of the log. Read it only through `reveal`.
pub fn Secret(comptime cap: usize) type {
    return struct {
        const Self = @This();
        pub const capacity = cap;
        const Len = std.math.IntFittingRange(0, cap);

        store: union { bytes: [cap]u8 } = .{ .bytes = @splat(0) },
        len: Len = 0,

        pub fn set(self: *Self, s: []const u8) error{TooLong}!void {
            if (s.len > cap) return error.TooLong;
            std.crypto.secureZero(u8, &self.store.bytes);
            @memcpy(self.store.bytes[0..s.len], s);
            self.len = @intCast(s.len);
        }

        pub fn reveal(self: *const Self) []const u8 {
            return self.store.bytes[0..self.len];
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.len == 0;
        }

        pub fn wipe(self: *Self) void {
            std.crypto.secureZero(u8, &self.store.bytes);
            self.len = 0;
        }

        pub fn format(self: Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.writeAll(if (self.len == 0) "<empty>" else "<redacted>");
        }
    };
}

/// A borrowed byte slice that prints without its contents under `{any}` (see `Secret`). `{f}` prints its length. Used
/// for request bodies and header values, which carry tokens.
pub const Hidden = struct {
    inner: union { s: []const u8 },

    pub fn of(s: []const u8) Hidden {
        return .{ .inner = .{ .s = s } };
    }

    pub fn bytes(self: Hidden) []const u8 {
        return self.inner.s;
    }

    pub fn format(self: Hidden, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("<{d} bytes>", .{self.inner.s.len});
    }
};

pub const AccountId = Str(64);
/// The opaque id the store receipt is bound to (Play `obfuscatedAccountId`, StoreKit `appAccountToken`).
pub const StoreAccountToken = Str(64);

pub const Platform = enum {
    android,
    ios,
    desktop,
};

/// A platform identity or browser sign-in provider the server can link to an account.
pub const Provider = enum {
    play_games,
    game_center,
    google,
    apple,
};

pub const LinkedSet = std.EnumSet(Provider);

/// What the platform's identity SDK produced, for sign-in and link. Strings are read during the call only.
pub const PlatformIdentity = union(enum) {
    /// Play Games Services `requestServerSideAccess`: a one-time server auth code.
    play_games: struct { server_auth_code: []const u8 },
    /// Game Center `fetchItems(forIdentityVerificationSignature:)`: the fields of the identity verification.
    game_center: struct {
        team_player_id: []const u8,
        bundle_id: []const u8,
        public_key_url: []const u8,
        /// Base64, as the SDK returns it.
        signature: []const u8,
        /// Base64.
        salt: []const u8,
        timestamp_ms: u64,
    },

    pub fn provider(self: PlatformIdentity) Provider {
        return switch (self) {
            .play_games => .play_games,
            .game_center => .game_center,
        };
    }
};

/// The small error set the game sees. The mapping from server codes and HTTP statuses is in docs/auth.md; it follows
/// GabCore's `AuthenticationErrorType` for the cases that remain (no password flows).
pub const AuthError = enum(u8) {
    /// Transport failure or timeout.
    network,
    /// HTTP 5xx.
    server_unavailable,
    /// HTTP 429.
    rate_limited,
    /// The server does not accept the credentials or the session (401, `unauthorized`).
    unauthorized,
    /// The refresh token is unknown, revoked, expired or reused. The session is dead.
    refresh_rejected,
    /// The platform identity or OAuth proof did not verify (`verification_failed`).
    verification_failed,
    account_already_linked,
    provider_already_linked,
    unsupported_provider,
    /// The redirect's `state` did not match the one this client issued.
    state_mismatch,
    /// The browser flow timed out or was already used.
    flow_expired,
    /// The server refused the request as malformed (HTTP 4xx without a more specific code).
    bad_request,
    /// The response did not parse or broke the protocol (unexpected shape, missing fields, bad expiry).
    bad_response,
    /// Client side: the operation does not fit the current session state.
    wrong_state,
    /// Client side: an operation of this kind is already queued or in flight.
    busy,

    pub fn transient(self: AuthError) bool {
        return switch (self) {
            .network, .server_unavailable, .rate_limited => true,
            else => false,
        };
    }

    pub fn fromWire(code: []const u8) ?AuthError {
        return std.meta.stringToEnum(AuthError, code);
    }
};

pub const SessionState = enum(u8) {
    signed_out,
    signing_in,
    signed_in,
    refreshing,
    /// The session is dead (refresh rejected). Sign in again; `can_resume_guest` says whether a guest secret is held.
    expired,
};

pub const OpKind = enum(u8) {
    guest,
    sign_in,
    oauth_token,
    refresh,
    link_challenge,
    link,
    sign_out,
    delete_account,
    /// Not a request: the browser flow itself (redirect check, expiry).
    browser_flow,

    pub fn startsSession(self: OpKind) bool {
        return self == .guest or self == .sign_in or self == .oauth_token;
    }

    pub fn needsBearer(self: OpKind) bool {
        return self == .link_challenge or self == .link or self == .delete_account;
    }
};

pub const Method = enum { get, post };

pub const Header = struct {
    name: []const u8,
    /// Read it with `value()`; the bytes are hidden from `{any}`.
    val: Hidden,
    secret: bool = false,

    pub fn value(self: Header) []const u8 {
        return self.val.bytes();
    }
};

/// An HTTP request for the network layer. `body` and header values borrow from the buffer given to `nextRequest`. They
/// carry tokens, so they are `Hidden`: `{any}` and `{f}` of the request print no secret bytes (`{f}` prints a summary
/// with `<redacted>` for secret headers). Read them with `body.bytes()` and `headerSlice()[i].value()`. Report the
/// outcome with `Session.onResponse(id, status, body, now)`; `status` 0 means a transport failure.
pub const Request = struct {
    id: u32,
    op: OpKind,
    method: Method = .post,
    route: []const u8,
    body: Hidden,
    headers: [2]Header = undefined,
    header_count: u8 = 0,

    pub fn headerSlice(self: *const Request) []const Header {
        return self.headers[0..self.header_count];
    }

    pub fn format(self: Request, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("Request#{d} {s} {s} body={d}B headers=", .{ self.id, @tagName(self.method), self.route, self.body.bytes().len });
        for (self.headerSlice(), 0..) |h, i| {
            if (i != 0) try w.writeAll(",");
            try w.print("{s}={s}", .{ h.name, if (h.secret) "<redacted>" else h.value() });
        }
    }
};

/// Commands for the host. Drain with `Session.nextCommand`.
pub const Command = union(enum) {
    /// Read the credential blob from Keystore or Keychain, then call `onCredential` (null if there is none).
    load_credential,
    /// Write these opaque bytes to Keystore or Keychain, replacing any earlier blob. Persist it BEFORE acting on the
    /// session it belongs to: refresh tokens rotate, and a rotated token that was never stored is a lost login.
    store_credential: Secret(credential_bytes),
    /// Delete the stored credential.
    clear_credential,
    /// Open this URL in the system browser (ASWebAuthenticationSession or a Custom Tab). The app's redirect comes
    /// back through `onRedirect`.
    open_browser: Str(browser_url_bytes),
};

pub const Event = union(enum) {
    /// The credential load finished; `has_session` says whether a refresh is under way.
    loaded: struct { has_session: bool },
    signed_in: struct { account_id: AccountId, guest: bool, linked: LinkedSet },
    /// A refresh rotated the tokens.
    refreshed,
    /// Local sign-out finished (the server-side revoke runs in the background).
    signed_out,
    session_expired: struct { can_resume_guest: bool },
    link_challenge_ready: struct { expires_in_s: u32 },
    linked: struct { provider: Provider },
    deletion_requested: struct { delete_after_s: u32 },
    failed: struct { op: OpKind, err: AuthError },
    /// The server sent a `store_account_token` that is not usable (not printable, over 64 bytes, not a UUID on iOS).
    /// The session itself was applied; purchases stay refused until a valid token arrives.
    store_account_token_rejected,
};

pub const SessionView = struct {
    state: SessionState,
    /// Empty until the first sign-in.
    account_id: []const u8,
    guest: bool,
    linked: LinkedSet,
    /// Caller-clock expiry of the access token; 0 when there is none.
    expires_at_ms: u64,
    can_resume_guest: bool,
    /// Whether a browser flow is waiting for its redirect.
    browser_flow_active: bool,
    /// The server-issued id to pass to `gk_store` `beginPurchase`, so the store receipt is bound to this account.
    /// Empty until the server sends one. Not a secret, but never derive it from personal data on the server.
    store_account_token: []const u8,
};

pub const AuthHeader = union(enum) {
    /// `Authorization` header value (`Bearer ...`), written into the caller's buffer, with the generation of the
    /// access token it carries. Keep the generation with the request: a 401 on it goes to `Session.onUnauthorized`.
    ready: Ready,
    /// A refresh is under way: hold the request until a `signed_in` or `refreshed` event, or the next tick.
    wait,
    /// Signed out or expired: the request cannot be authorised.
    unauthenticated,
};

pub const Ready = struct {
    /// The header value. A secret: `Hidden` prints no bytes under `{any}`; read it with `bytes()`.
    header: Hidden,
    /// Changes whenever the session replaces its access token.
    generation: u32,

    pub fn bytes(self: Ready) []const u8 {
        return self.header.bytes();
    }
};

pub const credential_bytes = 2048;
pub const browser_url_bytes = 1024;

pub const Routes = struct {
    guest: []const u8 = "/v1/auth/guest",
    sign_in: []const u8 = "/v1/auth/signin",
    oauth_token: []const u8 = "/v1/auth/oauth/token",
    refresh: []const u8 = "/v1/auth/refresh",
    link_challenge: []const u8 = "/v1/auth/link/challenge",
    link: []const u8 = "/v1/auth/link",
    sign_out: []const u8 = "/v1/auth/signout",
    delete_account: []const u8 = "/v1/auth/delete",
};

pub const Backoff = struct {
    base_ms: u32 = 2_000,
    max_ms: u32 = 60_000,
    /// Transient attempts for each background sign-out revoke before it is dropped.
    revoke_attempts: u8 = 3,

    pub fn delay(self: Backoff, attempts: u8) u64 {
        const shift: u6 = @intCast(@min(@as(u8, 30), attempts -| 1));
        return @min(@as(u64, self.base_ms) << shift, self.max_ms);
    }
};

pub const Config = struct {
    platform: Platform,
    app_version: []const u8 = "",
    routes: Routes = .{},
    /// The game server's browser authorization endpoint (no query string).
    authorize_url: []const u8 = "",
    /// Client id sent to the authorization endpoint.
    client_id: []const u8 = "",
    /// The app's registered redirect (custom scheme or app link). `onRedirect` takes the full redirect URL and accepts
    /// it only when everything before its query and fragment equals this exactly.
    redirect_uri: []const u8 = "",
    /// Refresh this long before the access token expires.
    refresh_skew_ms: u64 = 60_000,
    request_timeout_ms: u64 = 30_000,
    browser_flow_ttl_ms: u64 = 10 * 60_000,
    backoff: Backoff = .{},
};

/// Compile-time capacities. Nothing allocates after `init`.
pub const Options = struct {
    /// Longest access or refresh token.
    token_bytes: u32 = 1536,
    /// Sign-out revokes that may wait behind the one on the wire (a second sign-out while the first is retrying).
    /// When full, the oldest waiting revoke is dropped.
    max_pending_revokes: u8 = 3,
    /// Longest request body (the largest is a Game Center identity, under 1 KiB).
    op_body_bytes: u32 = 2048,
    max_commands: u16 = 8,
    max_events: u16 = 16,
    /// Scratch for parsing one response.
    scratch_bytes: u32 = 8 * 1024,
};
