//! Sealed pack entries (docs/formats/asset-pack.md "Sealed payloads", docs/assets.md "Sealing"): XChaCha20-Poly1305 from
//! `std.crypto`, one nonce per entry, headless and allocation free.
//!
//! A sealed payload is `nonce[24] ++ tag[16] ++ zero[8] ++ ciphertext`. The nonce is the first 24 bytes of keyed BLAKE3
//! over `id ++ plaintext`, so the same input always seals to the same bytes and two contents never share a nonce. The
//! associated data is the entry's id, kind and flags, so a payload moved to another entry fails its check.
//!
//! This is friction against casual extraction, not secrecy: the key ships inside the game (`docs/assets.md`).

const std = @import("std");
const root = @import("root.zig");
const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
const Blake3 = std.crypto.hash.Blake3;

pub const Key = [32]u8;
pub const AuthenticationError = std.crypto.errors.AuthenticationError;

pub const nonce_len = Aead.nonce_length;
pub const tag_len = Aead.tag_length;
/// Bytes before the ciphertext: nonce, tag and 8 zero bytes that keep the ciphertext 16-aligned.
pub const header_len = 48;
/// Storage flag bit 0 of a table entry: the payload is sealed.
pub const storage_sealed: u16 = 1;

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

fn nonceOf(key: *const Key, id: root.Id, plaintext: []const u8) [nonce_len]u8 {
    var id_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &id_bytes, id, .little);
    var h = Blake3.init(.{ .key = key.* });
    h.update(&id_bytes);
    h.update(plaintext);
    var nonce: [nonce_len]u8 = undefined;
    h.final(&nonce);
    return nonce;
}

/// Seals `plaintext` into `out`, which must be exactly `sealedLen(plaintext.len)` bytes.
pub fn seal(out: []u8, id: root.Id, kind: root.Kind, flags: u8, plaintext: []const u8, key: *const Key) void {
    std.debug.assert(out.len == sealedLen(plaintext.len));
    const nonce = nonceOf(key, id, plaintext);
    out[0..nonce_len].* = nonce;
    @memset(out[nonce_len + tag_len .. header_len], 0);
    Aead.encrypt(out[header_len..], out[nonce_len..][0..tag_len], plaintext, &associatedData(id, kind, flags), nonce, key.*);
}

/// What a stored sealed payload can be wrong in before any crypto runs.
pub const FormatError = error{BadSealedPayload};

fn checkFormat(stored: []const u8) FormatError!void {
    if (stored.len < header_len) return error.BadSealedPayload;
    for (stored[nonce_len + tag_len .. header_len]) |b| if (b != 0) return error.BadSealedPayload;
}

/// Decrypts the stored sealed payload in place: afterwards `stored[header_len..]` is the plaintext. On
/// `AuthenticationFailed` the ciphertext is destroyed: close the pack.
pub fn openInPlace(stored: []u8, id: root.Id, kind: root.Kind, flags: u8, key: *const Key) (FormatError || AuthenticationError)!void {
    try checkFormat(stored);
    const body = stored[header_len..];
    try Aead.decrypt(body, body, stored[nonce_len..][0..tag_len].*, &associatedData(id, kind, flags), stored[0..nonce_len].*, key.*);
}

/// Decrypts the stored sealed payload into `out` (at least the plaintext length) and returns the plaintext. `stored`
/// is not changed, so this works on a pack compiled into the binary.
pub fn openInto(stored: []const u8, id: root.Id, kind: root.Kind, flags: u8, key: *const Key, out: []u8) (FormatError || AuthenticationError || error{BufferTooSmall})![]u8 {
    try checkFormat(stored);
    const body = stored[header_len..];
    if (out.len < body.len) return error.BufferTooSmall;
    try Aead.decrypt(out[0..body.len], body, stored[nonce_len..][0..tag_len].*, &associatedData(id, kind, flags), stored[0..nonce_len].*, key.*);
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
    sealed[nonce_len + tag_len] = 1;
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
