//! Platform identity for `gk_auth` (docs/auth.md, docs/host.md "Identity and credentials"): asks Play Games (Android)
//! or Game Center (iOS) for proof of the player's platform account and hands it to the session.
//!
//!   * Android: Play Games Services v2 `requestServerSideAccess` through GkIdentity (host/android/glue/identity); the
//!     server auth code goes to `Session.signInWithIdentity(.play_games)` or `link`. Needs the web OAuth client id of
//!     the game server's Play Games project and the Play Games app id in the manifest (docs/host.md owner steps).
//!   * iOS: Game Center `fetchItems(forIdentityVerificationSignature:)` through GkIdentity.swift; the fields go to
//!     `.game_center`. unverified: iOS compile.
//!   * Fake: scripted, for tests and desktop demos.

const std = @import("std");
const builtin = @import("builtin");
const gk_auth = @import("gk_auth");
const wire = @import("glue_wire.zig");
const hostlog = @import("log.zig");

const is_android = builtin.abi.isAndroid();
const is_ios = builtin.os.tag == .ios;

const log = hostlog.scoped(.gk_identity);

pub const Purpose = enum { sign_in, link };

pub const Fake = struct {
    /// The Play Games server auth code the next request yields; empty answers an error.
    play_games_code: []const u8 = "fake-server-auth-code",
    requests: u32 = 0,
    owed: ?wire.IdentityEvent = null,
};

pub const Backend = union(enum) {
    none,
    fake: *Fake,
    android: if (is_android) struct {} else void,
    ios: if (is_ios) struct {} else void,
};

pub fn nativeBackend(fake: *Fake) Backend {
    if (is_android) return .{ .android = .{} };
    if (is_ios) return .{ .ios = .{} };
    // The fake is for desktop builds only; any other target gets no backend, never a scripted one.
    return switch (builtin.os.tag) {
        .linux, .macos, .windows => .{ .fake = fake },
        else => .none,
    };
}

const ios = struct {
    extern fn gk_identity_request_game_center() void;
    extern fn gk_identity_poll(out: [*]u8, cap: usize) i64;
};

pub const Identity = struct {
    backend: Backend,
    purpose: Purpose = .sign_in,
    record: [4096]u8 = undefined,
    /// The failure `pump` returns: a copy, because `record` is overwritten by the next poll.
    failure_buf: [128]u8 = undefined,
    dropped_records: u32 = 0,

    pub fn init(backend: Backend) Identity {
        return .{ .backend = backend };
    }

    /// Android: asks Play Games for a server auth code. `server_client_id` is the OAuth 2.0 web client id of the game
    /// server's Play Games project; `force_refresh` requests a fresh code even when one was issued.
    pub fn requestPlayGames(self: *Identity, purpose: Purpose, server_client_id: []const u8, force_refresh: bool) !void {
        self.purpose = purpose;
        switch (self.backend) {
            .none => return error.Unsupported,
            .fake => |f| {
                f.requests += 1;
                f.owed = if (f.play_games_code.len == 0) .{ .play_games_error = "scripted" } else .{ .play_games_code = f.play_games_code };
            },
            .android => if (comptime is_android) {
                const jni = @import("jni.zig");
                try jni.callVoid(@import("glue_methods.zig").identity.request_server_auth_code, .{ server_client_id, force_refresh });
            },
            .ios => return error.Unsupported,
        }
    }

    /// iOS: asks Game Center for the identity verification signature.
    pub fn requestGameCenter(self: *Identity, purpose: Purpose) !void {
        self.purpose = purpose;
        switch (self.backend) {
            .ios => if (comptime is_ios) ios.gk_identity_request_game_center(),
            else => return error.Unsupported,
        }
    }

    pub fn poll(self: *Identity) ?wire.IdentityEvent {
        switch (self.backend) {
            .none => return null,
            .fake => |f| {
                const e = f.owed orelse return null;
                f.owed = null;
                return e;
            },
            .android => if (comptime is_android) {
                const jni = @import("jni.zig");
                const rec = jni.callBytes(@import("glue_methods.zig").identity.poll, .{}, &self.record) catch |e| {
                    log.warn("identity record dropped: {s}", .{hostlog.errorText(e)});
                    self.dropped_records += 1;
                    return null;
                } orelse return null;
                return wire.parseIdentity(rec) orelse self.drop();
            },
            .ios => if (comptime is_ios) {
                const n = ios.gk_identity_poll(&self.record, self.record.len);
                if (n == 0) return null;
                if (n < 0) return self.drop();
                return wire.parseIdentity(self.record[0..@intCast(n)]) orelse self.drop();
            },
        }
        return null;
    }

    fn drop(self: *Identity) ?wire.IdentityEvent {
        self.dropped_records += 1;
        log.warn("identity record dropped: unreadable", .{});
        return null;
    }

    /// Feeds platform answers to the session: sign in or link by the request's purpose. A failure from the platform is
    /// logged and returned so the game can tell the player (the session keeps its guest account). `session` is a
    /// `gk_auth.Session(...)` pointer.
    pub fn pump(self: *Identity, session: anytype, now: u64) ?[]const u8 {
        var failure: ?[]const u8 = null;
        // The session refuses a sign-in before its stored credential was answered, and an auth code is single use:
        // leave the platform's answer queued until then.
        if (session.credentialPending()) return null;
        while (self.poll()) |ev| {
            // Anything borrowed from `record` is copied before the next poll replaces it.
            const result = switch (ev) {
                .play_games_code => |code| self.submit(session, .{ .play_games = .{ .server_auth_code = code } }, now),
                .game_center => |g| self.submit(session, .{ .game_center = .{
                    .team_player_id = g.team_player_id,
                    .bundle_id = g.bundle_id,
                    .public_key_url = g.public_key_url,
                    .signature = g.signature,
                    .salt = g.salt,
                    .timestamp_ms = g.timestamp,
                } }, now),
                .play_games_error, .game_center_error => |why| blk: {
                    failure = self.keep(why);
                    break :blk {};
                },
            };
            result catch |e| {
                log.warn("session refused the identity: {s}", .{hostlog.errorText(e)});
                failure = self.keep(hostlog.errorText(e));
            };
        }
        return failure;
    }

    fn keep(self: *Identity, text: []const u8) []const u8 {
        const n = @min(text.len, self.failure_buf.len);
        @memcpy(self.failure_buf[0..n], text[0..n]);
        return self.failure_buf[0..n];
    }

    fn submit(self: *Identity, session: anytype, identity: gk_auth.PlatformIdentity, now: u64) !void {
        switch (self.purpose) {
            .sign_in => try session.signInWithIdentity(identity, now),
            .link => try session.link(identity, now),
        }
    }
};
