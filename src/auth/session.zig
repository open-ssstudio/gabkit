//! The account session core: guest accounts, sign-in, rotating refresh tokens, platform identity linking,
//! browser sign-in with PKCE, sign-out and account deletion. A state machine with no I/O: it builds request
//! descriptors for the network layer and interprets the responses; credential persistence is delegated to the host
//! as opaque bytes. See docs/auth.md.

const std = @import("std");
const types = @import("types.zig");
const wire = @import("wire.zig");
const pkce = @import("pkce.zig");

const AuthError = types.AuthError;
const OpKind = types.OpKind;
const SessionState = types.SessionState;

pub const Stats = struct {
    /// Responses nobody was waiting for (ignored).
    stale: u32 = 0,
    /// Events dropped because the event queue was full. `view()` stays the source of truth.
    dropped_events: u32 = 0,
    /// Session responses whose `store_account_token` was unusable and dropped.
    bad_store_tokens: u32 = 0,
};

pub const Error = error{
    /// The operation does not fit the current session state.
    WrongState,
    /// An operation of this kind is already queued or in flight.
    Busy,
    /// An input does not fit its fixed buffer.
    TooLong,
    /// The browser provider needs `authorize_url` and `redirect_uri` in the config, and must be google or apple.
    UnsupportedProvider,
    /// A buffer the caller provided is too small.
    BufferTooSmall,
};

fn Ring(comptime T: type, comptime n: usize) type {
    return struct {
        buf: [n]T = undefined,
        head: usize = 0,
        len: usize = 0,

        fn push(self: *@This(), item: T) bool {
            if (self.len == n) return false;
            self.buf[(self.head + self.len) % n] = item;
            self.len += 1;
            return true;
        }

        fn pop(self: *@This()) ?T {
            if (self.len == 0) return null;
            const item = self.buf[self.head];
            self.head = (self.head + 1) % n;
            self.len -= 1;
            return item;
        }
    };
}

const op_kinds = std.enums.values(OpKind).len;

fn isUuid(s: []const u8) bool {
    if (s.len != 36) return false;
    for (s, 0..) |c, i| {
        if (i == 8 or i == 13 or i == 18 or i == 23) {
            if (c != '-') return false;
        } else if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

pub fn Session(comptime opts: types.Options) type {
    if (opts.token_bytes + 512 > types.credential_bytes) @compileError("gk_auth: token_bytes + 512 must fit credential_bytes");
    return struct {
        const Self = @This();
        const Token = types.Secret(opts.token_bytes);

        const OpState = enum { free, queued, inflight, wait };

        const Op = struct {
            state: OpState = .free,
            id: u32 = 0,
            sent_at: u64 = 0,
            retry_at: u64 = 0,
            attempts: u8 = 0,
            /// Request body, fixed at enqueue. Holds secrets, so it is wiped when the op ends.
            body: types.Secret(opts.op_body_bytes) = .{},
        };

        const Flow = struct {
            active: bool = false,
            provider: types.Provider = .google,
            /// A browser link for the signed-in player (carries `nonce`) rather than a sign-in.
            linking: bool = false,
            verifier: types.Secret(pkce.verifier_len) = .{},
            state: types.Secret(pkce.state_len) = .{},
            nonce: types.Secret(128) = .{},
            expires_at: u64 = 0,

            fn clear(self: *@This()) void {
                self.verifier.wipe();
                self.state.wipe();
                self.nonce.wipe();
                self.active = false;
                self.linking = false;
            }
        };

        const CredAction = enum { none, store, clear };

        config: types.Config,
        state: SessionState = .signed_out,
        /// The state to return to if a sign-in attempt fails.
        before_sign_in: SessionState = .signed_out,
        account: types.AccountId = .{},
        guest: bool = false,
        linked: types.LinkedSet = .{},
        access: Token = .{},
        refresh_token: Token = .{},
        guest_secret: types.Secret(256) = .{},
        store_token: types.StoreAccountToken = .{},
        expires_at: u64 = 0,
        /// Bumped whenever the access token is replaced; `onUnauthorized` ignores a 401 for an older one.
        generation: u32 = 0,
        link_nonce: types.Secret(128) = .{},
        ops: [op_kinds]Op = @splat(.{}),
        /// Sign-out revokes waiting behind the one on the wire, oldest first.
        revokes: [opts.max_pending_revokes]types.Secret(opts.op_body_bytes) = @splat(.{}),
        revoke_len: u8 = 0,
        flow: Flow = .{},
        events: Ring(types.Event, opts.max_events) = .{},
        want_load: bool = false,
        /// `start` was called and the host has not answered `load_credential` yet: no sign-in may begin, because the
        /// stored credential might be a session or a guest account that a new sign-in would overwrite.
        awaiting_credential: bool = false,
        cred_action: CredAction = .none,
        browser_url: ?types.Str(types.browser_url_bytes) = null,
        scratch: [opts.scratch_bytes]u8 = undefined,
        next_id: u32 = 1,
        stats: Stats = .{},

        pub fn init(config: types.Config) Self {
            return .{ .config = config };
        }

        /// Initialises `self` where it lives. The session is about 39 KiB with the defaults: heap-allocate it once or keep
        /// it in a global, and use this instead of `init`, which returns the value (a copy on the stack).
        pub fn initInPlace(self: *Self, config: types.Config) void {
            self.* = .{ .config = config };
        }

        // ---- start-up -------------------------------------------------------------------------------------

        /// Call once at launch: asks the host for the stored credential.
        pub fn start(self: *Self) void {
            self.want_load = true;
            self.awaiting_credential = true;
        }

        /// True from `start` until the host answers `load_credential` with `onCredential`. While true, `signInGuest`,
        /// `resumeGuest`, `signInWithIdentity` and `beginBrowserFlow` fail with `WrongState`; wait for the `loaded` event.
        pub fn credentialPending(self: *const Self) bool {
            return self.awaiting_credential;
        }

        /// The host's answer to `load_credential`: the opaque blob this core wrote earlier, or null.
        pub fn onCredential(self: *Self, blob: ?[]const u8, now: u64) void {
            defer self.wipeScratch();
            self.awaiting_credential = false;
            // A late answer never replaces a session that is already running (a sign-in that began without waiting).
            if (self.state != .signed_out and self.state != .expired) {
                return self.pushEvent(.{ .loaded = .{ .has_session = self.state == .signed_in or self.state == .refreshing } });
            }
            const bytes = blob orelse return self.pushEvent(.{ .loaded = .{ .has_session = false } });
            const c = wire.parseCredential(&self.scratch, bytes) orelse {
                self.cred_action = .clear; // unreadable or unsupported: forget it
                return self.pushEvent(.{ .loaded = .{ .has_session = false } });
            };
            self.account.set(c.account_id) catch return self.pushEvent(.{ .loaded = .{ .has_session = false } });
            self.guest = c.guest;
            if (self.validStoreToken(c.store_account_token)) self.store_token.set(c.store_account_token) catch unreachable;
            self.guest_secret.set(c.guest_secret) catch {
                self.account = .{};
                self.store_token = .{};
                return self.pushEvent(.{ .loaded = .{ .has_session = false } });
            };
            if (c.refresh_token.len != 0) {
                self.refresh_token.set(c.refresh_token) catch {
                    self.wipeAll();
                    return self.pushEvent(.{ .loaded = .{ .has_session = false } });
                };
                self.state = .refreshing;
                self.expires_at = 0;
                self.queueRefresh(now);
                return self.pushEvent(.{ .loaded = .{ .has_session = true } });
            }
            self.state = .expired;
            self.pushEvent(.{ .loaded = .{ .has_session = false } });
        }

        // ---- sign-in --------------------------------------------------------------------------------------

        fn requireSignedOut(self: *const Self) Error!void {
            if (self.awaiting_credential) return error.WrongState;
            if (self.state != .signed_out and self.state != .expired) return error.WrongState;
        }

        fn beginSignIn(self: *Self, kind: OpKind, body: []const u8, now: u64) Error!void {
            try self.enqueue(kind, body, now);
            self.before_sign_in = self.state;
            self.state = .signing_in;
        }

        /// Creates a new guest account. `device_id` is an install-scoped random id the host persists.
        pub fn signInGuest(self: *Self, device_id: []const u8, now: u64) Error!void {
            try self.requireSignedOut();
            var buf: [opts.op_body_bytes]u8 = undefined;
            defer std.crypto.secureZero(u8, &buf);
            const body = wire.guestBody(&buf, self.config.platform, device_id, self.config.app_version) catch return error.TooLong;
            try self.beginSignIn(.guest, body, now);
        }

        /// Signs back in to the guest account whose secret is held (state `expired` with `can_resume_guest`).
        pub fn resumeGuest(self: *Self, now: u64) Error!void {
            try self.requireSignedOut();
            if (self.guest_secret.isEmpty() or self.account.len == 0) return error.WrongState;
            var buf: [opts.op_body_bytes]u8 = undefined;
            defer std.crypto.secureZero(u8, &buf);
            const body = wire.guestSignInBody(&buf, self.account.slice(), self.guest_secret.reveal()) catch return error.TooLong;
            try self.beginSignIn(.sign_in, body, now);
        }

        /// Signs in with a platform identity (Play Games server auth code or Game Center verification).
        pub fn signInWithIdentity(self: *Self, identity: types.PlatformIdentity, now: u64) Error!void {
            try self.requireSignedOut();
            var buf: [opts.op_body_bytes]u8 = undefined;
            defer std.crypto.secureZero(u8, &buf);
            const body = wire.identityBody(&buf, identity, null) catch return error.TooLong;
            try self.beginSignIn(.sign_in, body, now);
        }

        /// Starts a browser sign-in. `entropy` is 48 bytes from the host's CSPRNG (never GabKit `Rng`); it is
        /// zeroed before this returns. The host gets an `open_browser` command with the authorization URL, then calls
        /// `onRedirect` with the app's redirect.
        pub fn beginBrowserFlow(self: *Self, provider: types.Provider, entropy: *[pkce.entropy_len]u8, now: u64) Error!void {
            defer std.crypto.secureZero(u8, entropy);
            try self.checkBrowser(provider);
            try self.requireSignedOut();
            try self.startFlow(provider, entropy, now, null);
        }

        /// Starts a browser link for the signed-in player. Needs a pending challenge (`requestLinkChallenge`, then
        /// `link_challenge_ready`): its nonce travels in the authorization URL and the token exchange, so the server
        /// binds the provider login to this account and this attempt. The challenge is used up. Entropy as for
        /// `beginBrowserFlow`. The result is a `linked` event (or a failed `link`).
        pub fn beginBrowserLink(self: *Self, provider: types.Provider, entropy: *[pkce.entropy_len]u8, now: u64) Error!void {
            defer std.crypto.secureZero(u8, entropy);
            try self.checkBrowser(provider);
            try self.requireSession();
            if (self.link_nonce.isEmpty()) return error.WrongState;
            try self.startFlow(provider, entropy, now, self.link_nonce.reveal());
            self.link_nonce.wipe();
        }

        fn checkBrowser(self: *const Self, provider: types.Provider) Error!void {
            if (provider != .google and provider != .apple) return error.UnsupportedProvider;
            if (self.config.authorize_url.len == 0 or self.config.redirect_uri.len == 0) return error.UnsupportedProvider;
        }

        fn startFlow(self: *Self, provider: types.Provider, entropy: *[pkce.entropy_len]u8, now: u64, nonce: ?[]const u8) Error!void {
            var verifier = pkce.verifierFromEntropy(entropy[0..32]);
            var state = pkce.stateFromEntropy(entropy[32..48]);
            var challenge = pkce.challengeOf(&verifier);
            var url: types.Str(types.browser_url_bytes) = .{};
            defer {
                std.crypto.secureZero(u8, &verifier);
                std.crypto.secureZero(u8, &state);
                std.crypto.secureZero(u8, &challenge);
                std.crypto.secureZero(u8, &url.buf);
            }
            var w = std.Io.Writer.fixed(&url.buf);
            writeAuthorizeUrl(&w, self.config, provider, &state, &challenge, nonce) catch return error.TooLong;
            url.len = @intCast(w.buffered().len);
            if (nonce) |n| self.flow.nonce.set(n) catch return error.TooLong;
            self.flow.verifier.set(&verifier) catch unreachable;
            self.flow.state.set(&state) catch unreachable;
            self.flow.provider = provider;
            self.flow.linking = nonce != null;
            self.flow.active = true;
            self.flow.expires_at = now +| self.config.browser_flow_ttl_ms;
            self.browser_url = url;
        }

        fn writeAuthorizeUrl(w: *std.Io.Writer, cfg: types.Config, provider: types.Provider, state: []const u8, challenge: []const u8, nonce: ?[]const u8) !void {
            try w.writeAll(cfg.authorize_url);
            try w.writeAll("?response_type=code&client_id=");
            try pkce.percentEncode(w, cfg.client_id);
            try w.writeAll("&redirect_uri=");
            try pkce.percentEncode(w, cfg.redirect_uri);
            try w.print("&provider={s}&state={s}&code_challenge={s}&code_challenge_method=S256", .{ @tagName(provider), state, challenge });
            if (nonce) |n| {
                try w.writeAll("&nonce=");
                try pkce.percentEncode(w, n);
            }
        }

        /// The browser flow came back. `url` is the full redirect URL (the part before its query and fragment must equal
        /// `Config.redirect_uri` exactly; a bare query string is ignored). One redirect per flow: the flow is spent by
        /// the first one that reaches the state check, whatever its outcome.
        pub fn onRedirect(self: *Self, url: []const u8, now: u64) void {
            defer self.wipeScratch();
            if (!self.flow.active) return self.fail(.browser_flow, .flow_expired);
            const r = pkce.splitRedirect(url);
            // A redirect for another URI is not ours: ignore it and keep waiting.
            if (!std.mem.eql(u8, r.base, self.config.redirect_uri)) return;
            const provider = self.flow.provider;
            const linking = self.flow.linking;
            var state_buf: [128]u8 = undefined;
            var code_buf: [512]u8 = undefined;
            var err_buf: [64]u8 = undefined;
            var expected_state = self.flow.state;
            var verifier = self.flow.verifier;
            var nonce = self.flow.nonce;
            const expired = now >= self.flow.expires_at;
            self.flow.clear();
            defer {
                std.crypto.secureZero(u8, &state_buf);
                std.crypto.secureZero(u8, &code_buf);
                expected_state.wipe();
                verifier.wipe();
                nonce.wipe();
            }
            if (expired) return self.fail(.browser_flow, .flow_expired);
            if (pkce.queryParam(r.query, "error", &err_buf) != null) return self.fail(.browser_flow, .verification_failed);
            const got_state = pkce.queryParam(r.query, "state", &state_buf) orelse return self.fail(.browser_flow, .state_mismatch);
            if (!pkce.ctEql(got_state, expected_state.reveal())) return self.fail(.browser_flow, .state_mismatch);
            const code = pkce.queryParam(r.query, "code", &code_buf) orelse return self.fail(.browser_flow, .bad_request);
            var buf: [opts.op_body_bytes]u8 = undefined;
            defer std.crypto.secureZero(u8, &buf);
            if (linking) {
                if (self.state != .signed_in and self.state != .refreshing) return self.fail(.browser_flow, .wrong_state);
                const body = wire.oauthLinkBody(&buf, provider, code, verifier.reveal(), self.config.redirect_uri, nonce.reveal()) catch
                    return self.fail(.browser_flow, .bad_request);
                self.enqueue(.link, body, now) catch |e| self.fail(.browser_flow, switch (e) {
                    error.Busy => .busy,
                    else => .bad_request,
                });
                return;
            }
            if (self.state != .signed_out and self.state != .expired) return self.fail(.browser_flow, .wrong_state);
            const body = wire.oauthTokenBody(&buf, provider, code, verifier.reveal(), self.config.redirect_uri) catch
                return self.fail(.browser_flow, .bad_request);
            self.beginSignIn(.oauth_token, body, now) catch |e| self.fail(.browser_flow, switch (e) {
                error.Busy => .busy,
                else => .wrong_state,
            });
        }

        // ---- linking, sign-out, deletion --------------------------------------------------------------------

        fn requireSession(self: *const Self) Error!void {
            if (self.state != .signed_in and self.state != .refreshing) return error.WrongState;
        }

        /// Asks the server for a one-time nonce to bind the next `link` (pass it to the platform where it supports one,
        /// as Sign in with Apple does). `link_challenge_ready` follows; the nonce is used and cleared by `link`.
        pub fn requestLinkChallenge(self: *Self, provider: types.Provider, now: u64) Error!void {
            try self.requireSession();
            var buf: [256]u8 = undefined;
            const body = wire.linkChallengeBody(&buf, provider) catch return error.TooLong;
            try self.enqueue(.link_challenge, body, now);
        }

        /// The nonce from the last challenge, if any, for the platform SDK. Not secret, but single use.
        pub fn linkNonce(self: *const Self) ?[]const u8 {
            return if (self.link_nonce.isEmpty()) null else self.link_nonce.reveal();
        }

        /// Links a platform identity to the signed-in account. Includes the pending challenge nonce, once.
        pub fn link(self: *Self, identity: types.PlatformIdentity, now: u64) Error!void {
            try self.requireSession();
            var buf: [opts.op_body_bytes]u8 = undefined;
            defer std.crypto.secureZero(u8, &buf);
            const body = wire.identityBody(&buf, identity, self.linkNonce()) catch return error.TooLong;
            try self.enqueue(.link, body, now);
            self.link_nonce.wipe();
        }

        /// Signs out locally at once and revokes the refresh token on the server in the background. Everything in
        /// flight is dropped, tokens are wiped and the stored credential is cleared. A revoke still waiting or
        /// retrying from an earlier sign-out is kept: later ones queue behind it (`Options.max_pending_revokes`). A
        /// guest account with no linked identity is abandoned: ask the player first.
        pub fn signOut(self: *Self, now: u64) void {
            _ = now;
            if (self.state == .signed_out and self.refresh_token.isEmpty() and self.guest_secret.isEmpty()) return;
            var revoke: types.Secret(opts.op_body_bytes) = .{};
            defer revoke.wipe();
            if (!self.refresh_token.isEmpty()) {
                var buf: [opts.op_body_bytes]u8 = undefined;
                defer std.crypto.secureZero(u8, &buf);
                const body = wire.signOutBody(&buf, self.refresh_token.reveal()) catch "";
                revoke.set(body) catch {};
            }
            self.dropAllOps();
            self.wipeAll();
            self.state = .signed_out;
            self.cred_action = .clear;
            if (!revoke.isEmpty()) self.queueRevoke(revoke.reveal());
            self.pushEvent(.signed_out);
        }

        fn queueRevoke(self: *Self, body: []const u8) void {
            const op = &self.ops[@backingInt(OpKind.sign_out)];
            if (op.state == .free) {
                op.* = .{ .state = .queued };
                op.body.set(body) catch unreachable;
                return;
            }
            if (self.revokes.len == 0) return;
            if (self.revoke_len == self.revokes.len) self.popRevoke(); // full: the oldest waiting revoke is dropped
            self.revokes[self.revoke_len].set(body) catch unreachable;
            self.revoke_len += 1;
        }

        /// Removes the oldest waiting revoke and returns nothing; callers copy it out first.
        fn popRevoke(self: *Self) void {
            var i: usize = 1;
            while (i < self.revoke_len) : (i += 1) self.revokes[i - 1] = self.revokes[i];
            self.revokes[self.revoke_len - 1].wipe();
            self.revoke_len -= 1;
        }

        /// The revoke on the wire ended: start the next waiting one.
        fn nextRevoke(self: *Self) void {
            if (self.revoke_len == 0) return;
            const op = &self.ops[@backingInt(OpKind.sign_out)];
            op.* = .{ .state = .queued };
            op.body.set(self.revokes[0].reveal()) catch unreachable;
            self.popRevoke();
        }

        /// Asks the server to delete the account (store policies require it in the app). On success the session is
        /// wiped as for sign-out and `deletion_requested` reports the server's grace period.
        pub fn requestDeletion(self: *Self, now: u64) Error!void {
            try self.requireSession();
            var buf: [256]u8 = undefined;
            const body = wire.deleteBody(&buf, self.account.slice()) catch return error.TooLong;
            try self.enqueue(.delete_account, body, now);
        }

        // ---- authorisation for the game's own requests ---------------------------------------------------------

        fn freshness(self: *const Self, now: u64) enum { fresh, stale, unusable } {
            if (now >= self.expires_at) return .unusable;
            if (now +| self.config.refresh_skew_ms >= self.expires_at) return .stale;
            return .fresh;
        }

        /// Writes the `Authorization` header value for one of the game's own requests into `out`. Single-flight
        /// refresh: any number of callers share one refresh request. A token that is stale but still valid is
        /// returned while the refresh runs.
        pub fn authHeader(self: *Self, out: []u8, now: u64) Error!types.AuthHeader {
            switch (self.state) {
                .signed_out, .signing_in, .expired => return .unauthenticated,
                .signed_in, .refreshing => {},
            }
            const f = self.freshness(now);
            if (f != .fresh) self.queueRefresh(now);
            if (self.state == .expired) return .unauthenticated;
            if (f == .unusable) return .wait;
            const prefix = "Bearer ";
            const tok = self.access.reveal();
            if (out.len < prefix.len + tok.len) return error.BufferTooSmall;
            @memcpy(out[0..prefix.len], prefix);
            @memcpy(out[prefix.len..][0..tok.len], tok);
            return .{ .ready = .{ .header = types.Hidden.of(out[0 .. prefix.len + tok.len]), .generation = self.generation } };
        }

        /// The server answered one of the game's own requests with 401 although `authHeader` said `ready`: the access
        /// token is not usable (revoked, or the server's clock disagrees). `generation` is `Ready.generation` from the
        /// header that request carried: a 401 for a token that has been replaced since (a refresh finished while the
        /// request was in flight) is ignored. Otherwise marks the token unusable and queues the single-flight refresh;
        /// hold requests (`authHeader` answers `wait`) until `refreshed` or `session_expired`. Ignored when not signed
        /// in. Extra calls for the same generation are harmless.
        pub fn onUnauthorized(self: *Self, generation: u32, now: u64) void {
            if (self.state != .signed_in and self.state != .refreshing) return;
            if (generation != self.generation) return;
            self.expires_at = 0;
            self.queueRefresh(now);
        }

        // ---- the request/response loop ----------------------------------------------------------------------

        /// Call every frame (or at least every second) with the caller's monotonic clock in milliseconds.
        pub fn tick(self: *Self, now: u64) void {
            if (self.flow.active and now >= self.flow.expires_at) {
                self.flow.clear();
                self.fail(.browser_flow, .flow_expired);
            }
            if (self.state == .signed_in and self.freshness(now) != .fresh) self.queueRefresh(now);
            for (&self.ops, 0..) |*op, i| {
                switch (op.state) {
                    .wait => if (now >= op.retry_at) {
                        op.state = .queued;
                    },
                    .inflight => if (now -| op.sent_at >= self.config.request_timeout_ms) self.complete(@fromBackingInt(@intCast(i)), 0, "", now),
                    else => {},
                }
            }
        }

        /// The next request for the network layer, or null. The body and header values borrow from `out`; size it for
        /// the body plus the bearer token (4 KiB covers the defaults). The network layer sends it, then reports the
        /// outcome with `onResponse`.
        pub fn nextRequest(self: *Self, out: []u8, now: u64) Error!?types.Request {
            if (self.state == .signed_in and self.freshness(now) != .fresh) self.queueRefresh(now);
            for (&self.ops, 0..) |*op, i| {
                if (op.state != .queued) continue;
                const kind: OpKind = @fromBackingInt(@intCast(i));
                if (kind.needsBearer()) {
                    if (self.state != .signed_in and self.state != .refreshing) {
                        self.opEnd(kind);
                        self.fail(kind, .unauthorized);
                        continue;
                    }
                    const f = self.freshness(now);
                    if (f != .fresh) self.queueRefresh(now);
                    if (f == .unusable) continue;
                }
                const body = op.body.reveal();
                const prefix = "Bearer ";
                const need = body.len + if (kind.needsBearer()) prefix.len + self.access.len else 0;
                if (out.len < need) return error.BufferTooSmall;
                @memcpy(out[0..body.len], body);
                var req: types.Request = .{
                    .id = self.next_id,
                    .op = kind,
                    .route = self.routeOf(kind),
                    .body = types.Hidden.of(out[0..body.len]),
                };
                req.headers[0] = .{ .name = "Content-Type", .val = types.Hidden.of("application/json") };
                req.header_count = 1;
                if (kind.needsBearer()) {
                    @memcpy(out[body.len..][0..prefix.len], prefix);
                    @memcpy(out[body.len + prefix.len ..][0..self.access.len], self.access.reveal());
                    req.headers[1] = .{ .name = "Authorization", .val = types.Hidden.of(out[body.len..need]), .secret = true };
                    req.header_count = 2;
                }
                self.next_id +%= 1;
                if (self.next_id == 0) self.next_id = 1;
                op.id = req.id;
                op.state = .inflight;
                op.sent_at = now;
                return req;
            }
            return null;
        }

        fn routeOf(self: *const Self, kind: OpKind) []const u8 {
            const r = self.config.routes;
            return switch (kind) {
                .guest => r.guest,
                .sign_in => r.sign_in,
                .oauth_token => r.oauth_token,
                .refresh => r.refresh,
                .link_challenge => r.link_challenge,
                .link => r.link,
                .sign_out => r.sign_out,
                .delete_account => r.delete_account,
                .browser_flow => unreachable,
            };
        }

        /// The network layer's answer to a request from `nextRequest`. `http_status` is 0 for a transport failure.
        /// Bodies carry tokens: never log them.
        pub fn onResponse(self: *Self, request_id: u32, http_status: u16, body: []const u8, now: u64) void {
            for (&self.ops, 0..) |*op, i| {
                if (op.state == .inflight and op.id == request_id) return self.complete(@fromBackingInt(@intCast(i)), http_status, body, now);
            }
            self.stats.stale += 1;
        }

        fn complete(self: *Self, kind: OpKind, status: u16, body: []const u8, now: u64) void {
            defer self.wipeScratch();
            const op = &self.ops[@backingInt(kind)];
            const ok = status >= 200 and status < 300;
            const sent_at = op.sent_at;
            switch (kind) {
                .guest, .sign_in, .oauth_token => {
                    self.opEnd(kind);
                    if (ok) {
                        if (wire.parseSession(&self.scratch, body)) |s| {
                            self.applySession(s, sent_at, false) catch return self.signInFailed(kind, .bad_response);
                            return;
                        }
                        return self.signInFailed(kind, .bad_response);
                    }
                    self.signInFailed(kind, wire.mapError(&self.scratch, status, body));
                },
                .refresh => {
                    if (ok) {
                        const s = wire.parseSession(&self.scratch, body) orelse return self.refreshFailed(.bad_response, now);
                        if (!self.account.eql(s.account_id)) return self.refreshFailed(.bad_response, now);
                        self.applySession(s, sent_at, true) catch return self.refreshFailed(.bad_response, now);
                        self.opEnd(kind);
                        return;
                    }
                    // Only the server saying the token is dead ends the session. A 404, a captive-portal page or any
                    // other unexpected reply is a network or deployment fault: keep the token and retry.
                    const err = wire.mapError(&self.scratch, status, body);
                    if (err == .refresh_rejected or err == .unauthorized) {
                        self.opEnd(kind);
                        self.expire();
                        self.fail(.refresh, .refresh_rejected);
                    } else {
                        op.attempts +|= 1;
                        op.state = .wait;
                        op.retry_at = now +| self.config.backoff.delay(op.attempts);
                        self.fail(.refresh, err);
                    }
                },
                .link_challenge => {
                    self.opEnd(kind);
                    if (!ok) return self.fail(kind, wire.mapError(&self.scratch, status, body));
                    const c = wire.parseChallenge(&self.scratch, body) orelse return self.fail(kind, .bad_response);
                    self.link_nonce.set(c.nonce) catch return self.fail(kind, .bad_response);
                    self.pushEvent(.{ .link_challenge_ready = .{ .expires_in_s = c.expires_in_s } });
                },
                .link => {
                    self.opEnd(kind);
                    if (!ok) return self.fail(kind, wire.mapError(&self.scratch, status, body));
                    const l = wire.parseLinked(&self.scratch, body) orelse return self.fail(kind, .bad_response);
                    const provider = wire.providerFromWire(l.provider) orelse return self.fail(kind, .bad_response);
                    self.linked.insert(provider);
                    self.setLinked(l.linked);
                    self.pushEvent(.{ .linked = .{ .provider = provider } });
                },
                .sign_out => {
                    const err: ?AuthError = if (ok) null else wire.mapError(&self.scratch, status, body);
                    if (err) |e| if (e.transient()) {
                        op.attempts +|= 1;
                        if (op.attempts < self.config.backoff.revoke_attempts) {
                            op.state = .wait;
                            op.retry_at = now +| self.config.backoff.delay(op.attempts);
                            return;
                        }
                    };
                    self.opEnd(kind); // revoked, or the server refuses: nothing more to do from here
                    self.nextRevoke();
                },
                .delete_account => {
                    self.opEnd(kind);
                    if (!ok) return self.fail(kind, wire.mapError(&self.scratch, status, body));
                    const d = wire.parseDeleted(&self.scratch, body) orelse return self.fail(kind, .bad_response);
                    self.dropAllOps();
                    self.wipeAll();
                    self.state = .signed_out;
                    self.cred_action = .clear;
                    self.pushEvent(.{ .deletion_requested = .{ .delete_after_s = d.delete_after_s } });
                    self.pushEvent(.signed_out);
                },
                .browser_flow => unreachable,
            }
        }

        fn signInFailed(self: *Self, kind: OpKind, err: AuthError) void {
            if (self.state == .signing_in) self.state = self.before_sign_in;
            self.fail(kind, err);
        }

        fn refreshFailed(self: *Self, err: AuthError, now: u64) void {
            const op = &self.ops[@backingInt(OpKind.refresh)];
            op.state = .wait;
            op.attempts +|= 1;
            op.retry_at = now +| self.config.backoff.delay(op.attempts);
            self.fail(.refresh, err);
        }

        fn applySession(self: *Self, s: wire.WireSession, sent_at: u64, is_refresh: bool) error{TooLong}!void {
            const lifetime_s = @min(s.expires_in_s, wire.max_expires_in_s);
            // Check every field before changing anything: a refused session leaves the old one intact.
            if (s.access_token.len > Token.capacity or s.refresh_token.len > Token.capacity) return error.TooLong;
            // An unusable store token never fails the session: on a refresh that would discard the rotated pair and
            // retry the retired one, which reuse detection reads as theft. Drop it and say so.
            const store_token_ok = self.validStoreToken(s.store_account_token);
            if (!is_refresh) {
                if (s.account_id.len > types.AccountId.capacity) return error.TooLong;
                if (s.guest_secret.len > @TypeOf(self.guest_secret).capacity) return error.TooLong;
            }
            // Commit. Nothing below can fail.
            self.access.set(s.access_token) catch unreachable;
            self.refresh_token.set(s.refresh_token) catch unreachable;
            self.generation +%= 1;
            if (!is_refresh) {
                const changed = !self.account.eql(s.account_id);
                if (changed) {
                    self.dropBearerOps(); // they were meant for the previous account
                    self.store_token = .{};
                }
                self.account.set(s.account_id) catch unreachable;
                self.guest = s.guest;
                // A guest secret belongs to one account: keep it only for the account it was issued for.
                if (s.guest_secret.len != 0) {
                    self.guest_secret.set(s.guest_secret) catch unreachable;
                } else if (changed or !s.guest) {
                    self.guest_secret.wipe();
                }
            }
            if (s.store_account_token.len != 0) {
                if (store_token_ok) {
                    self.store_token.set(s.store_account_token) catch unreachable;
                } else {
                    self.stats.bad_store_tokens +|= 1;
                }
            }
            self.setLinked(s.linked);
            // Counted from when the request left, never from the response: round trips make a token look younger.
            self.expires_at = sent_at +| lifetime_s * 1000;
            self.state = .signed_in;
            self.cred_action = .store;
            if (is_refresh) {
                self.pushEvent(.refreshed);
            } else {
                self.pushEvent(.{ .signed_in = .{ .account_id = self.account, .guest = self.guest, .linked = self.linked } });
            }
            if (s.store_account_token.len != 0 and !store_token_ok) self.pushEvent(.store_account_token_rejected);
        }

        /// The store account token must be printable, at most 64 bytes, and a UUID on iOS (`appAccountToken`).
        fn validStoreToken(self: *const Self, t: []const u8) bool {
            if (t.len == 0) return true;
            if (t.len > types.StoreAccountToken.capacity) return false;
            for (t) |c| if (c < 0x21 or c > 0x7e) return false;
            return self.config.platform != .ios or isUuid(t);
        }

        /// Drops requests that carry the session's bearer (link, challenge, deletion) and the link challenge: they
        /// were meant for the session that just ended or changed account, and must not go out under another.
        fn dropBearerOps(self: *Self) void {
            self.link_nonce.wipe();
            if (self.flow.linking) {
                // A browser link carries the old session's nonce and would be sent under the next bearer.
                const was_active = self.flow.active;
                self.flow.clear();
                self.browser_url = null;
                if (was_active) self.fail(.browser_flow, .unauthorized);
            }
            for (&self.ops, 0..) |*op, i| {
                const kind: OpKind = @fromBackingInt(@intCast(i));
                if (!kind.needsBearer() or op.state == .free) continue;
                self.opEnd(kind);
                self.fail(kind, .unauthorized);
            }
        }

        fn setLinked(self: *Self, names: []const []const u8) void {
            if (names.len == 0) return;
            var set = types.LinkedSet{};
            for (names) |n| if (wire.providerFromWire(n)) |p| set.insert(p);
            self.linked = set;
        }

        // ---- refresh ------------------------------------------------------------------------------------------

        /// Single flight: does nothing if a refresh is already queued, waiting or in flight.
        fn queueRefresh(self: *Self, now: u64) void {
            if (self.refresh_token.isEmpty()) {
                if (self.state == .signed_in or self.state == .refreshing) self.expire();
                return;
            }
            const op = &self.ops[@backingInt(OpKind.refresh)];
            if (op.state != .free) return;
            var buf: [opts.op_body_bytes]u8 = undefined;
            defer std.crypto.secureZero(u8, &buf);
            const body = wire.refreshBody(&buf, self.refresh_token.reveal()) catch return;
            op.* = .{ .state = .queued };
            op.body.set(body) catch unreachable;
            self.state = .refreshing;
            _ = now;
        }

        /// The session is dead: keep only what a guest needs to sign back in.
        fn expire(self: *Self) void {
            self.access.wipe();
            self.refresh_token.wipe();
            self.expires_at = 0;
            self.state = .expired;
            self.dropBearerOps();
            const can_resume = !self.guest_secret.isEmpty();
            if (!can_resume) {
                self.account = .{};
                self.store_token = .{};
                self.guest = false;
                self.linked = .{};
            }
            self.cred_action = if (can_resume) .store else .clear;
            self.pushEvent(.{ .session_expired = .{ .can_resume_guest = can_resume } });
        }

        // ---- outputs ------------------------------------------------------------------------------------------

        pub fn nextCommand(self: *Self) ?types.Command {
            if (self.want_load) {
                self.want_load = false;
                return .load_credential;
            }
            switch (self.cred_action) {
                .none => {},
                .clear => {
                    self.cred_action = .none;
                    return .clear_credential;
                },
                .store => {
                    self.cred_action = .none;
                    var cred: types.Secret(types.credential_bytes) = .{};
                    const blob = wire.credentialBlob(&cred.store.bytes, self.account.slice(), self.refresh_token.reveal(), self.guest_secret.reveal(), self.guest, self.store_token.slice()) catch return .clear_credential;
                    cred.len = @intCast(blob.len);
                    return .{ .store_credential = cred };
                },
            }
            if (self.browser_url) |url| {
                self.browser_url = null;
                return .{ .open_browser = url };
            }
            return null;
        }

        pub fn nextEvent(self: *Self) ?types.Event {
            return self.events.pop();
        }

        pub fn view(self: *const Self) types.SessionView {
            return .{
                .state = self.state,
                .account_id = self.account.slice(),
                .guest = self.guest,
                .linked = self.linked,
                .expires_at_ms = self.expires_at,
                .can_resume_guest = !self.guest_secret.isEmpty() and self.account.len != 0,
                .browser_flow_active = self.flow.active,
                .store_account_token = self.store_token.slice(),
            };
        }

        // ---- internals ----------------------------------------------------------------------------------------

        fn enqueue(self: *Self, kind: OpKind, body: []const u8, now: u64) Error!void {
            _ = now;
            const op = &self.ops[@backingInt(kind)];
            if (op.state != .free) return error.Busy;
            op.* = .{ .state = .queued };
            op.body.set(body) catch return error.TooLong;
        }

        fn opEnd(self: *Self, kind: OpKind) void {
            const op = &self.ops[@backingInt(kind)];
            op.body.wipe();
            op.* = .{};
        }

        fn dropAllOps(self: *Self) void {
            for (&self.ops, 0..) |*op, i| {
                if (@as(OpKind, @fromBackingInt(@intCast(i))) == .sign_out) continue;
                op.body.wipe();
                op.* = .{};
            }
            self.flow.clear();
            self.browser_url = null;
        }

        fn wipeAll(self: *Self) void {
            self.access.wipe();
            self.refresh_token.wipe();
            self.guest_secret.wipe();
            self.link_nonce.wipe();
            self.account = .{};
            self.store_token = .{};
            self.guest = false;
            self.linked = .{};
            self.expires_at = 0;
        }

        fn wipeScratch(self: *Self) void {
            std.crypto.secureZero(u8, &self.scratch);
        }

        fn fail(self: *Self, op: OpKind, err: AuthError) void {
            self.pushEvent(.{ .failed = .{ .op = op, .err = err } });
        }

        fn pushEvent(self: *Self, ev: types.Event) void {
            if (!self.events.push(ev)) self.stats.dropped_events += 1;
        }
    };
}
