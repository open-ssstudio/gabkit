//! Sealed pack entries (docs/formats/asset-pack.md "Sealed payloads", docs/assets.md "Sealing"): XChaCha20-Poly1305 from
//! `std.crypto`, one nonce per entry, headless and allocation free.
//!
//! A sealed payload is `nonce[24] ++ tag[16] ++ pad[8] ++ ciphertext`. Two subkeys come from the game key with BLAKE3's key
//! derivation, one for the nonce and one for the cipher. The nonce is the first 24 bytes of BLAKE3 keyed with the nonce
//! subkey over the 12-byte associated data followed by the plaintext, so the same input always seals to the same bytes and
//! two entries never share a nonce. The associated data is the entry's id, kind, flags and storage flags, so a payload moved
//! to another entry fails its check. `pad` is zero in a file and `unsealed_marker` once `openInPlace` decrypted the entry.
//!
//! This is friction against casual extraction, not secrecy: the key ships inside the game (`docs/assets.md`).

const std = @import("std");
const root = @import("root.zig");
const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
const Blake3 = std.crypto.hash.Blake3;

/// The 32-byte key of a game. Every sealed entry of every pack of the game uses it.
pub const Key = [32]u8;
/// Returned when the key is wrong or a sealed byte changed.
pub const AuthenticationError = std.crypto.errors.AuthenticationError;

/// Bytes of the nonce at the start of a sealed payload.
pub const nonce_len = Aead.nonce_length;
/// Bytes of the authentication tag that follows the nonce.
pub const tag_len = Aead.tag_length;
/// Bytes before the ciphertext: nonce, tag and 8 pad bytes that keep the ciphertext 16-aligned.
pub const header_len = 48;
/// Storage flag bit 0 of a table entry: the payload is sealed.
pub const storage_sealed: u16 = 1;
/// What `openInPlace` writes into the 8 pad bytes after it decrypted an entry. A file never holds it, so a second
/// unseal of the same memory is `BadSealedPayload` before any decryption.
pub const unsealed_marker: [8]u8 = "UNSEALED".*;
const pad_start = nonce_len + tag_len;

/// Size of the sealed payload of `plain_len` plaintext bytes.
pub fn sealedLen(plain_len: usize) usize {
    return header_len + plain_len;
}

/// The associated data of an entry: id, kind, flags and storage flags, little endian.
fn associatedData(id: root.Id, kind: root.Kind, flags: u8) [12]u8 {
    var ad: [12]u8 = undefined;
    std.mem.writeInt(u64, ad[0..8], id, .little);
    ad[8] = @intFromEnum(kind);
    ad[9] = flags;
    std.mem.writeInt(u16, ad[10..12], storage_sealed, .little);
    return ad;
}

const Subkeys = struct {
    nonce: Key,
    cipher: Key,

    fn of(key: *const Key) Subkeys {
        var out: Subkeys = undefined;
        inline for (.{ .{ "gabkit pack seal v2 nonce key", &out.nonce }, .{ "gabkit pack seal v2 cipher key", &out.cipher } }) |part| {
            var h = Blake3.initKdf(part[0], .{});
            h.update(key);
            h.final(part[1]);
        }
        return out;
    }

    fn wipe(k: *Subkeys) void {
        std.crypto.secureZero(u8, &k.nonce);
        std.crypto.secureZero(u8, &k.cipher);
    }
};

/// Seals `plaintext` into `out`, which must be exactly `sealedLen(plaintext.len)` bytes.
pub fn seal(out: []u8, id: root.Id, kind: root.Kind, flags: u8, plaintext: []const u8, key: *const Key) void {
    std.debug.assert(out.len == sealedLen(plaintext.len));
    var keys = Subkeys.of(key);
    defer keys.wipe();
    const ad = associatedData(id, kind, flags);
    var h = Blake3.init(.{ .key = keys.nonce });
    h.update(&ad);
    h.update(plaintext);
    var nonce: [nonce_len]u8 = undefined;
    h.final(&nonce);
    out[0..nonce_len].* = nonce;
    @memset(out[pad_start..header_len], 0);
    Aead.encrypt(out[header_len..], out[nonce_len..][0..tag_len], plaintext, &ad, nonce, keys.cipher);
}

/// What a stored sealed payload can be wrong in before any crypto runs.
pub const FormatError = error{BadSealedPayload};

/// Whether a stored sealed payload still holds ciphertext.
pub const PadState = enum { locked, unsealed, bad };

/// Reads the pad of a stored sealed payload: `locked` while it is still encrypted, `unsealed` once this process decrypted it, `bad` when it is neither.
pub fn padState(stored: []const u8) PadState {
    if (stored.len < header_len) return .bad;
    const pad = stored[pad_start..header_len];
    if (std.mem.allEqual(u8, pad, 0)) return .locked;
    if (std.mem.eql(u8, pad, &unsealed_marker)) return .unsealed;
    return .bad;
}

/// A payload that is too short, has a pad that is neither zero nor the marker, or is already unsealed is not decryptable.
fn checkFormat(stored: []const u8) FormatError!void {
    if (padState(stored) != .locked) return error.BadSealedPayload;
}

/// Decrypts the stored sealed payload in place and marks it: afterwards `stored[header_len..]` is the plaintext. An
/// already unsealed payload is `BadSealedPayload`. On `AuthenticationFailed` the ciphertext is destroyed and the payload
/// stays marked locked: discard the memory.
pub fn openInPlace(stored: []u8, id: root.Id, kind: root.Kind, flags: u8, key: *const Key) (FormatError || AuthenticationError)!void {
    try checkFormat(stored);
    var keys = Subkeys.of(key);
    defer keys.wipe();
    const body = stored[header_len..];
    try Aead.decrypt(body, body, stored[nonce_len..][0..tag_len].*, &associatedData(id, kind, flags), stored[0..nonce_len].*, keys.cipher);
    stored[pad_start..header_len].* = unsealed_marker;
}

/// Decrypts the stored sealed payload into `out` (at least the plaintext length) and returns the plaintext. `stored`
/// is not changed, so this works on a pack compiled into the binary.
pub fn openInto(stored: []const u8, id: root.Id, kind: root.Kind, flags: u8, key: *const Key, out: []u8) (FormatError || AuthenticationError || error{BufferTooSmall})![]u8 {
    try checkFormat(stored);
    const body = stored[header_len..];
    if (out.len < body.len) return error.BufferTooSmall;
    var keys = Subkeys.of(key);
    defer keys.wipe();
    try Aead.decrypt(out[0..body.len], body, stored[nonce_len..][0..tag_len].*, &associatedData(id, kind, flags), stored[0..nonce_len].*, keys.cipher);
    return out[0..body.len];
}

// --- data compiled into the binary -----------------------------------------------------------------------------------
//
// `addSealedFile` (build.zig) seals a file into a blob at build time; `@embedFile` puts the blob in the binary and
// `openBlob` decrypts it into a buffer the caller owns. A blob is a sealed payload of a `raw` entry whose id is the hash
// of its name, so a blob cannot be opened under another name.

/// The plaintext length of `blob`, to size the buffer for `openBlob`.
pub fn blobLen(blob: []const u8) FormatError!usize {
    try checkFormat(blob);
    return blob.len - header_len;
}

/// Seals `plaintext` as the blob `name`. `out` must be exactly `sealedLen(plaintext.len)` bytes.
pub fn sealBlob(out: []u8, name: []const u8, plaintext: []const u8, key: *const Key) void {
    seal(out, root.idOfPath(name), .raw, 0, plaintext, key);
}

/// Decrypts blob `name` into `out` and returns the plaintext. Size `out` with `blobLen`. Wipe it when done with it.
pub fn openBlob(blob: []const u8, name: []const u8, key: *const Key, out: []u8) (FormatError || AuthenticationError || error{BufferTooSmall})![]u8 {
    return openInto(blob, root.idOfPath(name), .raw, 0, key, out);
}

// --- tests -----------------------------------------------------------------------------------------------------------

const test_key: Key = @splat(0x42);

test "seal then open returns the exact bytes, in place and into a buffer" {
    const plain = "prices: sword 100, shield 80";
    var sealed: [sealedLen(plain.len)]u8 = undefined;
    seal(&sealed, 7, .raw, 0, plain, &test_key);
    try std.testing.expect(std.mem.find(u8, &sealed, "prices") == null);

    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings(plain, try openInto(&sealed, 7, .raw, 0, &test_key, &out));
    try std.testing.expectError(error.BufferTooSmall, openInto(&sealed, 7, .raw, 0, &test_key, out[0..4]));

    try openInPlace(&sealed, 7, .raw, 0, &test_key);
    try std.testing.expectEqualStrings(plain, sealed[header_len..]);
    try std.testing.expectEqual(PadState.unsealed, padState(&sealed));
    // A second unseal fails its format check before any decryption: the bytes are untouched.
    const after = sealed;
    try std.testing.expectError(error.BadSealedPayload, openInPlace(&sealed, 7, .raw, 0, &test_key));
    try std.testing.expectError(error.BadSealedPayload, openInto(&sealed, 7, .raw, 0, &test_key, &out));
    try std.testing.expectEqualSlices(u8, &after, &sealed);
}

test "the same input seals to the same bytes, another key to other bytes" {
    var a: [sealedLen(5)]u8 = undefined;
    var b: [sealedLen(5)]u8 = undefined;
    seal(&a, 1, .raw, 0, "hello", &test_key);
    seal(&b, 1, .raw, 0, "hello", &test_key);
    try std.testing.expectEqualSlices(u8, &a, &b);
    seal(&b, 1, .raw, 0, "hello", &@as(Key, @splat(0x43)));
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
}

test "a wrong key, another id, kind or flags, and any flipped byte fail the check" {
    var sealed: [sealedLen(20)]u8 = undefined;
    seal(&sealed, 9, .config_table, 3, "twenty bytes of data", &test_key);
    var out: [20]u8 = undefined;
    try std.testing.expectError(error.AuthenticationFailed, openInto(&sealed, 9, .config_table, 3, &@as(Key, @splat(0)), &out));
    try std.testing.expectError(error.AuthenticationFailed, openInto(&sealed, 10, .config_table, 3, &test_key, &out));
    try std.testing.expectError(error.AuthenticationFailed, openInto(&sealed, 9, .raw, 3, &test_key, &out));
    try std.testing.expectError(error.AuthenticationFailed, openInto(&sealed, 9, .config_table, 2, &test_key, &out));
    for (0..sealed.len) |i| {
        if (i >= nonce_len + tag_len and i < header_len) continue; // the zero bytes fail the format check instead
        sealed[i] ^= 1;
        try std.testing.expectError(error.AuthenticationFailed, openInto(&sealed, 9, .config_table, 3, &test_key, &out));
        sealed[i] ^= 1;
    }
    sealed[pad_start] = 1;
    try std.testing.expectError(error.BadSealedPayload, openInto(&sealed, 9, .config_table, 3, &test_key, &out));
    try std.testing.expectError(error.BadSealedPayload, openInto(sealed[0 .. header_len - 1], 9, .config_table, 3, &test_key, &out));
}

test "an empty plaintext seals and opens" {
    var sealed: [header_len]u8 = undefined;
    seal(&sealed, 1, .raw, 0, "", &test_key);
    var out: [0]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), (try openInto(&sealed, 1, .raw, 0, &test_key, &out)).len);
}

test "a blob opens only under its own name" {
    const plain = "{\"gold\": 5}";
    var blob: [sealedLen(plain.len)]u8 = undefined;
    sealBlob(&blob, "economy", plain, &test_key);
    var out: [plain.len]u8 = undefined;
    try std.testing.expectEqual(plain.len, try blobLen(&blob));
    try std.testing.expectEqualStrings(plain, try openBlob(&blob, "economy", &test_key, &out));
    try std.testing.expectError(error.AuthenticationFailed, openBlob(&blob, "other", &test_key, &out));
}
