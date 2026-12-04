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
//! credential load (`none`, `unavailable`, the key), and an `unavailable` key is never replaced by a new one. Desktop has
//! no native backend for it (`nativeKeyBackend` is null): saves stay v1 there. The key is never logged.
//!
//! The blob is opaque to the host and never logged. Storing is synchronous: the session wants the blob persisted before
//! it acts on it, so a failed store is logged and the game continues with the session in memory (the player signs in
//! again next launch).

const std = @import("std");
const builtin = @import("builtin");

const is_android = builtin.abi.isAndroid();
const is_ios = builtin.os.tag == .ios;

const log = std.log.scoped(.gk_credentials);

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
    ios: if (is_ios) struct {} else void,
};

/// The platform's secure storage for the save-signing key, or null where there is none (desktop, or an iOS game without
/// GkCredentials.swift). On Android the game needs `.maven.glue.credentials = true`; without it the load is `unavailable`.
pub fn nativeKeyBackend() ?Backend {
    if (is_android) return .{ .android = .{} };
    if (is_ios) return if (ios.savekey_load != null and ios.savekey_store != null) .{ .ios = .{} } else null;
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
    /// Weak, so a game that does not ship GkCredentials.swift (or ships an older one) still links; the key then has no storage.
    const savekey_load = if (is_ios) @extern(?*const fn (out: [*]u8, cap: usize) callconv(.c) i64, .{ .name = "gk_savekey_load", .linkage = .weak }) else null;
    const savekey_store = if (is_ios) @extern(?*const fn (data: [*]const u8, len: usize) callconv(.c) bool, .{ .name = "gk_savekey_store", .linkage = .weak }) else null;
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
                    log.warn("credential load unavailable: {s}", .{@errorName(e)});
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
        switch (self.backend) {
            .memory => |m| m.len = null,
            .android => if (comptime is_android) @import("jni.zig").callVoid(@import("glue_methods.zig").credentials.clear, .{}) catch |e| log.warn("credential clear failed: {s}", .{@errorName(e)}),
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
                    log.warn("save key unavailable: {s}", .{@errorName(e)});
                    return .unavailable;
                };
                const bytes = got orelse return .unavailable;
                if (bytes.len == 0) return .none;
                if (bytes.len != save_key_len) return .unavailable;
                return .{ .key = bytes[0..save_key_len].* };
            },
            .ios => if (comptime is_ios) {
                // 32: the key. -1: none. -2: the Keychain cannot be read now.
                const load_fn = ios.savekey_load orelse return .unavailable;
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
            .ios => if (comptime is_ios) (if (ios.savekey_store) |store_fn| store_fn(key, save_key_len) else false) else false,
        };
        if (!ok) log.warn("save key not stored", .{});
        return ok;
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
                    if (self.load_pending) log.warn("credential not stored: the stored one is still unreadable", .{}) else _ = self.store(s.reveal());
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
