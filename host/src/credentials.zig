//! Credential storage for `gk_auth` (docs/auth.md, docs/host.md "Identity and credentials"): runs the session's
//! `load_credential`, `store_credential` and `clear_credential` commands against the platform's secure storage.
//!
//!   * Android: GkCredentials (host/android/glue/credentials): AES-256-GCM with a non-extractable Android Keystore key,
//!     the ciphertext in an app-private no-backup file.
//!   * iOS: Keychain generic password, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (host/ios/GkCredentials.swift).
//!     unverified: iOS compile.
//!   * Memory: tests and desktop demos. Not persistent, not encrypted.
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

pub const Memory = struct {
    data: [max_blob]u8 = undefined,
    len: ?usize = null,
    /// The next N stores fail (storage full, keystore locked).
    fail_stores: u8 = 0,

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

    fn load(self: *Memory, out: []u8) ?[]u8 {
        const n = self.len orelse return null;
        @memcpy(out[0..n], self.data[0..n]);
        return out[0..n];
    }
};

pub const Backend = union(enum) {
    memory: *Memory,
    android: if (is_android) struct {} else void,
    ios: if (is_ios) struct {} else void,
};

pub fn nativeBackend(memory: *Memory) Backend {
    if (is_android) return .{ .android = .{} };
    if (is_ios) return .{ .ios = .{} };
    return .{ .memory = memory };
}

const ios = struct {
    extern fn gk_credential_load(out: [*]u8, cap: usize) i64;
    extern fn gk_credential_store(data: [*]const u8, len: usize) bool;
    extern fn gk_credential_clear() void;
};

pub const Credentials = struct {
    backend: Backend,
    /// `open_browser` commands (a Custom Tab or ASWebAuthenticationSession is the game's UI): called with the URL.
    open_browser: ?*const fn (url: []const u8) void = null,
    scratch: [max_blob]u8 = undefined,

    pub fn init(backend: Backend) Credentials {
        return .{ .backend = backend };
    }

    pub fn load(self: *Credentials) ?[]u8 {
        switch (self.backend) {
            .memory => |m| return m.load(&self.scratch),
            .android => if (comptime is_android) {
                const jni = @import("jni.zig");
                return jni.callBytes(@import("glue_methods.zig").credentials.load, .{}, &self.scratch) catch |e| {
                    log.warn("credential load failed: {s}", .{@errorName(e)});
                    return null;
                };
            },
            .ios => if (comptime is_ios) {
                const n = ios.gk_credential_load(&self.scratch, self.scratch.len);
                if (n < 0) return null;
                return self.scratch[0..@intCast(n)];
            },
        }
        return null;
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

    /// Runs the session's pending host commands. Call each frame after the session's own steps. `session` is a
    /// `gk_auth.Session(...)` pointer.
    pub fn pump(self: *Credentials, session: anytype, now: u64) void {
        while (session.nextCommand()) |cmd| {
            switch (cmd) {
                .load_credential => {
                    const blob = self.load();
                    session.onCredential(blob, now);
                    std.crypto.secureZero(u8, &self.scratch);
                },
                .store_credential => |s| _ = self.store(s.reveal()),
                .clear_credential => self.clear(),
                .open_browser => |url| if (self.open_browser) |open| open(url.slice()) else log.warn("open_browser: no handler set", .{}),
            }
        }
    }
};

test "memory credentials round-trip and clear" {
    var m: Memory = .{};
    var c = Credentials.init(.{ .memory = &m });
    try std.testing.expect(c.load() == null);
    try std.testing.expect(c.store("blob-1"));
    try std.testing.expectEqualStrings("blob-1", c.load().?);
    try std.testing.expect(c.store("blob-2-longer"));
    try std.testing.expectEqualStrings("blob-2-longer", c.load().?);
    m.fail_stores = 1;
    try std.testing.expect(!c.store("lost"));
    try std.testing.expectEqualStrings("blob-2-longer", c.load().?);
    c.clear();
    try std.testing.expect(c.load() == null);
}
