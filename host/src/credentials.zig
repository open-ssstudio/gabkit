//! Credential storage for `gk_auth` (docs/auth.md, docs/host.md "Identity and credentials"): runs the session's
//! `load_credential`, `store_credential` and `clear_credential` commands against the platform's secure storage.
//!
//!   * Android: GkCredentials (host/android/glue/credentials): AES-256-GCM with a non-extractable Android Keystore key,
//!     the ciphertext in an app-private no-backup file.
//!   * iOS: Keychain generic password, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (host/ios/GkCredentials.swift).
//!     unverified: iOS compile.
//!   * Memory: tests and desktop demos. Not persistent, not encrypted.
//!
//! Loading answers three ways. `none` (nothing stored, or a blob that is provably dead) is the only answer that lets
//! the session start a new guest. `unavailable` (the Keystore or Keychain cannot be read right now: a locked device
//! before the first unlock, a provider error, an I/O error) is never turned into `none`: `pump` keeps the session's
//! `load_credential` pending and retries with backoff, so a transient failure cannot orphan a guest account. While a
//! load is pending `pump` refuses `store_credential` (it would overwrite the blob the load could not read; gk_auth
//! refuses to sign in before its credential was answered, so it never emits one then).
//!
//! A storage that stays unavailable (a Keystore key lost to an OS update) is not retried silently forever: after
//! `Credentials.unavailable_after` failed attempts `nextEvent` reports `.unavailable` once, `loadStatus` says so, and the
//! game asks the player what to do. `abandonStoredCredential` is the escape hatch: it deletes the stored blob and
//! answers the session with "nothing stored", after which sign-in and stores work again (the player gets a new guest).
//!
//! The same backends hold a second, separate entry: the 32-byte key that signs saves (`loadSaveKey`, `storeSaveKey`; the
//! engine's saves plugin uses it, docs/engine.md "Saves"). Signing out (`clear`) leaves it alone. It answers like a
//! credential load (`none`, `unavailable`, the key), and an `unavailable` key is never replaced by a new one. Android is
//! the only automatic key backend (`automaticKeyBackend`): iOS links `gk_savekey_*` only when the game asks for it with
//! `saves.key_backend = host.credentials.nativeKeyBackend()` (it needs GkCredentials.swift), and desktop has none, so
//! saves stay v1 there. The key is never logged.
//!
//! The blob is opaque to the host and never logged. Storing is synchronous: the session wants the blob persisted before
//! it acts on it. A store that fails (a busy Keystore) is kept in memory and retried by `pump` with the load backoff, until
//! it is stored, a newer store replaces it or `clear` drops it; with rotating refresh tokens a lost store would leave the
//! old token on disk and sign the player out.

const std = @import("std");
const builtin = @import("builtin");
const hostlog = @import("log.zig");

const is_android = builtin.abi.isAndroid();
const is_ios = builtin.os.tag == .ios;

const log = hostlog.scoped(.gk_credentials);

pub const max_blob = 8 * 1024;
/// The save-signing key's size.
pub const save_key_len = 32;

pub const Memory = struct {
    data: [max_blob]u8 = undefined,
    len: ?usize = null,
    /// The next N stores fail (storage full, keystore locked).
    fail_stores: u8 = 0,
    /// The next N loads are unavailable (keystore locked before the first unlock).
    fail_loads: u8 = 0,
    /// The save-signing key entry (`Credentials.loadSaveKey`) and its failures.
    key: ?[save_key_len]u8 = null,
    fail_key_stores: u8 = 0,
    fail_key_loads: u8 = 0,

    fn store(self: *Memory, blob: []const u8) bool {
        if (self.fail_stores > 0) {
            self.fail_stores -= 1;
            return false;
        }
        if (blob.len > max_blob) return false;
        @memcpy(self.data[0..blob.len], blob);
        self.len = blob.len;
        return true;
    }

    fn load(self: *Memory, out: []u8) Loaded {
        if (self.fail_loads > 0) {
            self.fail_loads -= 1;
            return .unavailable;
        }
        const n = self.len orelse return .none;
        @memcpy(out[0..n], self.data[0..n]);
        return .{ .blob = out[0..n] };
    }
};

pub const Loaded = union(enum) {
    /// Nothing is stored, or what was stored can never be read again.
    none,
    /// Storage cannot be read now; ask again later.
    unavailable,
    blob: []u8,
};

pub const Backend = union(enum) {
    memory: *Memory,
    android: if (is_android) struct {} else void,
    ios: if (is_ios) struct {
        /// The save-key entry's functions, set only by `nativeKeyBackend`, so that code which never asks for them does not
        /// reference the `gk_savekey_*` symbols (a game without the newer GkCredentials.swift must still link).
        key_load: ?*const fn (out: [*]u8, cap: usize) callconv(.c) i64 = null,
        key_store: ?*const fn (data: [*]const u8, len: usize) callconv(.c) bool = null,
    } else void,
};

/// The Android Keystore backend for the save-signing key, or null. This is what `engine.saves` uses without being told,
/// so it never touches the iOS symbols. On Android the game needs `.maven.glue.credentials = true`; without it the load is
/// `unavailable` and saves stay v1.
pub fn automaticKeyBackend() ?Backend {
    if (is_android) return .{ .android = .{} };
    return null;
}

/// The platform's secure storage for the save-signing key: the Android Keystore, or on iOS the Keychain through
/// `gk_savekey_load` and `gk_savekey_store` (GkCredentials.swift, which the game must ship: calling this references them).
/// Null on desktop. An iOS game that ships the file sets `saves.key_backend = host.credentials.nativeKeyBackend()`.
pub fn nativeKeyBackend() ?Backend {
    if (is_android) return automaticKeyBackend();
    if (is_ios) return .{ .ios = .{ .key_load = &ios.gk_savekey_load, .key_store = &ios.gk_savekey_store } };
    return null;
}

pub fn nativeBackend(memory: *Memory) Backend {
    if (is_android) return .{ .android = .{} };
    if (is_ios) return .{ .ios = .{} };
    return .{ .memory = memory };
}

const ios = struct {
    extern fn gk_credential_load(out: [*]u8, cap: usize) i64;
    extern fn gk_credential_store(data: [*]const u8, len: usize) bool;
    extern fn gk_credential_clear() void;
    extern fn gk_savekey_load(out: [*]u8, cap: usize) i64;
    extern fn gk_savekey_store(data: [*]const u8, len: usize) bool;
};

pub const Credentials = struct {
    backend: Backend,
    /// `open_browser` commands (a Custom Tab or ASWebAuthenticationSession is the game's UI): called with the URL.
    open_browser: ?*const fn (url: []const u8) void = null,
    scratch: [max_blob]u8 = undefined,
    /// A `load_credential` command is waiting for storage to become readable.
    load_pending: bool = false,
    load_attempt: u8 = 0,
    load_retry_at: u64 = 0,
    /// Failed attempts after which `.unavailable` is reported (once per pending load).
    unavailable_after: u8 = 5,
    unavailable_reported: bool = false,
    event_owed: bool = false,
    /// A session blob whose store failed, kept until stored, replaced by a newer one or dropped by `clear`; 0 length: none.
    /// Zeroed when it goes.
    unsaved: [max_blob]u8 = undefined,
    unsaved_len: usize = 0,
    unsaved_attempt: u8 = 0,
    unsaved_retry_at: u64 = 0,

    pub fn init(backend: Backend) Credentials {
        return .{ .backend = backend };
    }

    pub fn load(self: *Credentials) Loaded {
        switch (self.backend) {
            .memory => |m| return m.load(&self.scratch),
            .android => if (comptime is_android) {
                const jni = @import("jni.zig");
                // Java: byte[0] is "none", null is "unavailable".
                const got = jni.callBytes(@import("glue_methods.zig").credentials.load, .{}, &self.scratch) catch |e| {
                    log.warn("credential load unavailable: {s}", .{hostlog.errorText(e)});
                    return .unavailable;
                };
                const blob = got orelse return .unavailable;
                return if (blob.len == 0) .none else .{ .blob = blob };
            },
            .ios => if (comptime is_ios) {
                // -1: errSecItemNotFound. -2: any other status, or a blob that does not fit.
                const n = ios.gk_credential_load(&self.scratch, self.scratch.len);
                if (n == -1) return .none;
                if (n < 0) return .unavailable;
                return .{ .blob = self.scratch[0..@intCast(n)] };
            },
        }
        return .none;
    }

    pub fn store(self: *Credentials, blob: []const u8) bool {
        const ok = switch (self.backend) {
            .memory => |m| m.store(blob),
            .android => if (comptime is_android) @import("jni.zig").callBool(@import("glue_methods.zig").credentials.store, .{@import("jni.zig").Bytes{ .data = blob }}) catch false else false,
            .ios => if (comptime is_ios) ios.gk_credential_store(blob.ptr, blob.len) else false,
        };
        if (!ok) log.warn("credential not stored ({d} bytes)", .{blob.len});
        return ok;
    }

    pub fn clear(self: *Credentials) void {
        self.dropUnsaved();
        switch (self.backend) {
            .memory => |m| m.len = null,
            .android => if (comptime is_android) @import("jni.zig").callVoid(@import("glue_methods.zig").credentials.clear, .{}) catch |e| log.warn("credential clear failed: {s}", .{hostlog.errorText(e)}),
            .ios => if (comptime is_ios) ios.gk_credential_clear(),
        }
    }

    /// What the save-signing key entry holds.
    pub const SaveKey = union(enum) {
        /// No key, or one that can never be read again (a lost key): the caller may make a new one.
        none,
        /// The storage cannot be read now. Never make a new key over this.
        unavailable,
        key: [save_key_len]u8,
    };

    /// Reads the save-signing key. Zero the result when done.
    pub fn loadSaveKey(self: *Credentials) SaveKey {
        defer std.crypto.secureZero(u8, &self.scratch);
        switch (self.backend) {
            .memory => |m| {
                if (m.fail_key_loads > 0) {
                    m.fail_key_loads -= 1;
                    return .unavailable;
                }
                return if (m.key) |k| .{ .key = k } else .none;
            },
            .android => if (comptime is_android) {
                const jni = @import("jni.zig");
                // Java: byte[0] is "none", null is "unavailable".
                const got = jni.callBytes(@import("glue_methods.zig").credentials.load_save_key, .{}, &self.scratch) catch |e| {
                    log.warn("save key unavailable: {s}", .{hostlog.errorText(e)});
                    return .unavailable;
                };
                const bytes = got orelse return .unavailable;
                if (bytes.len == 0) return .none;
                if (bytes.len != save_key_len) return .unavailable;
                return .{ .key = bytes[0..save_key_len].* };
            },
            .ios => |b| if (comptime is_ios) {
                // 32: the key. -1: none. -2: the Keychain cannot be read now.
                const load_fn = b.key_load orelse return .unavailable;
                const n = load_fn(&self.scratch, self.scratch.len);
                if (n == -1) return .none;
                if (n != save_key_len) return .unavailable;
                return .{ .key = self.scratch[0..save_key_len].* };
            },
        }
        return .none;
    }

    /// Stores the save-signing key. Call it only after the saves were signed with it.
    pub fn storeSaveKey(self: *Credentials, key: *const [save_key_len]u8) bool {
        const ok = switch (self.backend) {
            .memory => |m| blk: {
                if (m.fail_key_stores > 0) {
                    m.fail_key_stores -= 1;
                    break :blk false;
                }
                m.key = key.*;
                break :blk true;
            },
            .android => if (comptime is_android) @import("jni.zig").callBool(@import("glue_methods.zig").credentials.store_save_key, .{@import("jni.zig").Bytes{ .data = key }}) catch false else false,
            .ios => |b| if (comptime is_ios) (if (b.key_store) |store_fn| store_fn(key, save_key_len) else false) else false,
        };
        if (!ok) log.warn("save key not stored", .{});
        return ok;
    }

    fn dropUnsaved(self: *Credentials) void {
        if (self.unsaved_len == 0) return;
        std.crypto.secureZero(u8, self.unsaved[0..self.unsaved_len]);
        self.unsaved_len = 0;
        self.unsaved_attempt = 0;
    }

    /// Stores a session blob from `store_credential`. On failure the blob is kept for `retryUnsaved`. Any older unsaved
    /// blob goes first: it must never overwrite this one later.
    fn storeSession(self: *Credentials, blob: []const u8, now: u64) void {
        self.dropUnsaved();
        if (self.store(blob)) return;
        if (blob.len == 0 or blob.len > max_blob) return;
        @memcpy(self.unsaved[0..blob.len], blob);
        self.unsaved_len = blob.len;
        self.unsaved_retry_at = now + loadRetryMs(0);
    }

    fn retryUnsaved(self: *Credentials, now: u64) void {
        if (self.unsaved_len == 0 or self.load_pending or now < self.unsaved_retry_at) return;
        if (self.store(self.unsaved[0..self.unsaved_len])) return self.dropUnsaved();
        self.unsaved_attempt +|= 1;
        self.unsaved_retry_at = now + loadRetryMs(self.unsaved_attempt);
    }

    pub const Event = union(enum) {
        /// The stored credential could not be read `attempts` times in a row; retries continue in the background.
        unavailable: struct { attempts: u8 },
    };

    pub const LoadStatus = struct {
        pub const State = enum {
            /// No load outstanding: nothing asked yet, or the session was answered.
            none,
            /// A load is outstanding and still within `unavailable_after` attempts.
            pending,
            /// A load is outstanding and has failed `unavailable_after` times or more.
            unavailable,
        };
        state: State,
        attempts: u8,
    };

    pub fn loadStatus(self: *const Credentials) LoadStatus {
        if (!self.load_pending) return .{ .state = .none, .attempts = 0 };
        return .{ .state = if (self.load_attempt >= self.unavailable_after) .unavailable else .pending, .attempts = self.load_attempt };
    }

    pub fn nextEvent(self: *Credentials) ?Event {
        if (!self.event_owed) return null;
        self.event_owed = false;
        return .{ .unavailable = .{ .attempts = self.load_attempt } };
    }

    /// The escape hatch for a credential that stays unreadable. Call it only after the player agreed to lose the stored
    /// account (afterwards offer Play Games or Game Center sign-in, which can restore a linked account from the server; sign-in is refused while the load is pending, so it cannot come first). Deletes the
    /// stored blob and its key, answers the session with "nothing stored" and allows stores again. Returns false when no
    /// load is pending.
    pub fn abandonStoredCredential(self: *Credentials, session: anytype, now: u64) bool {
        if (!self.load_pending) return false;
        self.clear();
        self.finishLoad();
        session.onCredential(null, now);
        return true;
    }

    fn finishLoad(self: *Credentials) void {
        self.load_pending = false;
        self.load_attempt = 0;
        self.unavailable_reported = false;
        self.event_owed = false;
    }

    /// Retry delay after `attempt` unavailable loads: 1 s doubling to 32 s.
    pub fn loadRetryMs(attempt: u8) u64 {
        return @as(u64, 1000) << @intCast(@min(attempt, 5));
    }

    /// Runs the session's pending host commands. Call each frame after the session's own steps. `session` is a
    /// `gk_auth.Session(...)` pointer. `now` is the session's monotonic millisecond clock.
    pub fn pump(self: *Credentials, session: anytype, now: u64) void {
        while (session.nextCommand()) |cmd| {
            switch (cmd) {
                .load_credential => {
                    self.load_pending = true;
                    self.load_attempt = 0;
                    self.load_retry_at = 0;
                    self.unavailable_reported = false;
                },
                .store_credential => |s| {
                    if (self.load_pending) log.warn("credential not stored: the stored one is still unreadable", .{}) else self.storeSession(s.reveal(), now);
                },
                .clear_credential => {
                    self.clear();
                    // A session that is still waiting for its credential must not wait forever: this clear is an answer.
                    if (self.load_pending) {
                        self.finishLoad();
                        session.onCredential(null, now);
                    }
                },
                .open_browser => |url| if (self.open_browser) |open| open(url.slice()) else log.warn("open_browser: no handler set", .{}),
            }
        }
        self.retryUnsaved(now);
        // Defensive: a session that is no longer waiting (it signed in on its own) must not get a late answer.
        if (self.load_pending and !session.credentialPending()) self.finishLoad();
        if (self.load_pending and now >= self.load_retry_at) {
            switch (self.load()) {
                .unavailable => {
                    self.load_retry_at = now + loadRetryMs(self.load_attempt);
                    self.load_attempt +|= 1;
                    if (self.load_attempt >= self.unavailable_after and !self.unavailable_reported) {
                        self.unavailable_reported = true;
                        self.event_owed = true;
                    }
                },
                .none => {
                    self.finishLoad();
                    session.onCredential(null, now);
                },
                .blob => |blob| {
                    self.finishLoad();
                    session.onCredential(blob, now);
                    std.crypto.secureZero(u8, &self.scratch);
                },
            }
        }
    }
};

test "memory credentials round-trip and clear" {
    var m: Memory = .{};
    var c = Credentials.init(.{ .memory = &m });
    try std.testing.expect(c.load() == .none);
    try std.testing.expect(c.store("blob-1"));
    try std.testing.expectEqualStrings("blob-1", c.load().blob);
    try std.testing.expect(c.store("blob-2-longer"));
    try std.testing.expectEqualStrings("blob-2-longer", c.load().blob);
    m.fail_stores = 1;
    try std.testing.expect(!c.store("lost"));
    try std.testing.expectEqualStrings("blob-2-longer", c.load().blob);
    m.fail_loads = 1;
    try std.testing.expect(c.load() == .unavailable);
    c.clear();
    try std.testing.expect(c.load() == .none);
}

test "the save key is its own entry: clear leaves it, unavailable is not none" {
    var m: Memory = .{};
    var c = Credentials.init(.{ .memory = &m });
    try std.testing.expect(c.loadSaveKey() == .none);
    const key: [save_key_len]u8 = @splat(7);
    try std.testing.expect(c.storeSaveKey(&key));
    try std.testing.expect(c.store("session"));
    c.clear();
    try std.testing.expect(c.load() == .none);
    try std.testing.expectEqualSlices(u8, &key, &c.loadSaveKey().key);
    m.fail_key_loads = 1;
    try std.testing.expect(c.loadSaveKey() == .unavailable);
    m.fail_key_stores = 1;
    try std.testing.expect(!c.storeSaveKey(&key));
    try std.testing.expectEqual(@as(u8, 0), c.scratch[0]);
}

const FakeSession = struct {
    const Blob = struct {
        bytes: []const u8,
        fn reveal(b: Blob) []const u8 {
            return b.bytes;
        }
        fn slice(b: Blob) []const u8 {
            return b.bytes;
        }
    };
    const Cmd = union(enum) { load_credential, store_credential: Blob, clear_credential, open_browser: Blob };
    queue: []const Cmd = &.{},
    next: usize = 0,
    one: Cmd = .load_credential,

    fn nextCommand(self: *FakeSession) ?Cmd {
        if (self.next >= self.queue.len) return null;
        defer self.next += 1;
        return self.queue[self.next];
    }
    fn credentialPending(_: *FakeSession) bool {
        return false;
    }
    fn onCredential(_: *FakeSession, _: ?[]const u8, _: u64) void {}
    fn feed(self: *FakeSession, cmd: Cmd) void {
        // The queue points into the session: `&.{cmd}` would point into this call's stack frame.
        self.one = cmd;
        self.queue = (&self.one)[0..1];
        self.next = 0;
    }
};

test "a failed session store is kept and retried with backoff until it is stored" {
    var m: Memory = .{};
    var c = Credentials.init(.{ .memory = &m });
    var session: FakeSession = .{};
    m.fail_stores = 2;
    session.feed(.{ .store_credential = .{ .bytes = "token-1" } });
    c.pump(&session, 0); // fails
    try std.testing.expect(m.len == null);
    c.pump(&session, 500); // too early
    try std.testing.expectEqual(@as(u8, 1), m.fail_stores);
    c.pump(&session, 1000); // fails again, next try 2 s later
    try std.testing.expect(m.len == null);
    c.pump(&session, 2999);
    try std.testing.expect(m.len == null);
    c.pump(&session, 3000); // stored
    try std.testing.expectEqualStrings("token-1", c.load().blob);
    try std.testing.expectEqual(@as(usize, 0), c.unsaved_len);
    try std.testing.expect(std.mem.allEqual(u8, c.unsaved[0.."token-1".len], 0));
}

test "a newer session store replaces the pending one, and a newer success drops it" {
    var m: Memory = .{};
    var c = Credentials.init(.{ .memory = &m });
    var session: FakeSession = .{};
    m.fail_stores = 1;
    session.feed(.{ .store_credential = .{ .bytes = "old" } });
    c.pump(&session, 0);
    m.fail_stores = 1;
    session.feed(.{ .store_credential = .{ .bytes = "newer" } });
    c.pump(&session, 10);
    c.pump(&session, 1500);
    try std.testing.expectEqualStrings("newer", c.load().blob);

    m.fail_stores = 1;
    session.feed(.{ .store_credential = .{ .bytes = "pending" } });
    c.pump(&session, 2000);
    session.feed(.{ .store_credential = .{ .bytes = "latest" } }); // stores at once
    c.pump(&session, 2010);
    c.pump(&session, 9000);
    try std.testing.expectEqualStrings("latest", c.load().blob);
    try std.testing.expectEqual(@as(usize, 0), c.unsaved_len);
}

test "sign-out cancels a pending session store" {
    var m: Memory = .{};
    var c = Credentials.init(.{ .memory = &m });
    var session: FakeSession = .{};
    m.fail_stores = 1;
    session.feed(.{ .store_credential = .{ .bytes = "token" } });
    c.pump(&session, 0);
    session.feed(.clear_credential);
    c.pump(&session, 5);
    c.pump(&session, 5000);
    try std.testing.expect(c.load() == .none);
    try std.testing.expectEqual(@as(usize, 0), c.unsaved_len);
}
