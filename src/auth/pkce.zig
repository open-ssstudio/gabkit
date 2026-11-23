//! PKCE (RFC 7636, S256), percent encoding, redirect parsing and the constant-time compare. Pure functions.
//! Entropy always comes from the caller: the host's CSPRNG, never GabKit's `Rng` (that one is for deterministic
//! gameplay and is predictable by design).

const std = @import("std");

const b64 = std.base64.url_safe_no_pad;

/// Bytes of host entropy one browser flow consumes: 32 for the code verifier, 16 for the state.
pub const entropy_len = 48;
/// 32 random bytes, base64url without padding.
pub const verifier_len = 43;
/// 16 random bytes, base64url without padding.
pub const state_len = 22;
/// SHA-256, base64url without padding.
pub const challenge_len = 43;

/// Equal-length byte strings compare without an early exit. Different lengths differ at once: lengths are public.
pub fn ctEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var acc: u8 = 0;
    for (a, b) |x, y| acc |= x ^ y;
    return acc == 0;
}

pub fn verifierFromEntropy(entropy: *const [32]u8) [verifier_len]u8 {
    var out: [verifier_len]u8 = undefined;
    _ = b64.Encoder.encode(&out, entropy);
    return out;
}

pub fn stateFromEntropy(entropy: *const [16]u8) [state_len]u8 {
    var out: [state_len]u8 = undefined;
    _ = b64.Encoder.encode(&out, entropy);
    return out;
}

/// `BASE64URL(SHA256(ASCII(verifier)))`.
pub fn challengeOf(verifier: []const u8) [challenge_len]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
    var out: [challenge_len]u8 = undefined;
    _ = b64.Encoder.encode(&out, &digest);
    return out;
}

fn unreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
}

/// RFC 3986 percent encoding of everything outside the unreserved set.
pub fn percentEncode(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    for (s) |c| {
        if (unreserved(c)) {
            try w.writeByte(c);
        } else {
            try w.print("%{X:0>2}", .{c});
        }
    }
}

/// Decodes `%XX` (and `+` as a space, as form encoders write it) into `out`. Null on bad escapes or overflow.
pub fn percentDecode(out: []u8, s: []const u8) ?[]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (n == out.len) return null;
        const c = s[i];
        if (c == '%') {
            if (i + 2 >= s.len) return null;
            const hi = std.fmt.charToDigit(s[i + 1], 16) catch return null;
            const lo = std.fmt.charToDigit(s[i + 2], 16) catch return null;
            out[n] = hi * 16 + lo;
            i += 2;
        } else if (c == '+') {
            out[n] = ' ';
        } else {
            out[n] = c;
        }
        n += 1;
    }
    return out[0..n];
}

pub const Redirect = struct {
    /// Everything before `?`, empty when the caller passed only a query string.
    base: []const u8,
    query: []const u8,
};

/// Splits a redirect URL (or a bare query string) into base and query, dropping any fragment.
pub fn splitRedirect(url: []const u8) Redirect {
    const no_frag = if (std.mem.indexOfScalar(u8, url, '#')) |i| url[0..i] else url;
    if (std.mem.indexOfScalar(u8, no_frag, '?')) |q| return .{ .base = no_frag[0..q], .query = no_frag[q + 1 ..] };
    return .{ .base = "", .query = no_frag };
}

/// The decoded value of the first `key=` parameter, or null if it is absent or does not fit `out`.
pub fn queryParam(query: []const u8, key: []const u8, out: []u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
        if (!std.mem.eql(u8, pair[0..eq], key)) continue;
        const raw = if (eq < pair.len) pair[eq + 1 ..] else "";
        return percentDecode(out, raw);
    }
    return null;
}
