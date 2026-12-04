//! Signed saves: envelope v2 and the trust a load reports. Format: docs/formats/save.md.
//!
//! A signed envelope is `{"schemaVersion":2,"mac":"<64 lowercase hex>","build":...}`. The MAC is HMAC-SHA256 over
//! `"gk-save-2\n" ++ slot ++ "\n" ++` every byte after the 64 digits, exactly as written to disk. Nothing is parsed or
//! re-serialised to check it, and the head up to the digits must match byte for byte, so a `mac` in another place,
//! upper case digits, a repeated key or trailing bytes never verify.
//!
//! The signer detects edits. It never rejects a save: a lost key, a new phone and a forged file look the same.

const std = @import("std");
const Allocator = std.mem.Allocator;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

/// How far a loaded save can be trusted. A parseable save always loads, whatever this says.
pub const Trust = enum {
    /// This install's key signed it.
    verified,
    /// The key was created this launch (first run after an update, a new phone, a lost key).
    first_seen,
    /// The key already existed, but the file is unsigned or its MAC is wrong.
    suspect,
    /// There is no signer, or the key could not be read now.
    unchecked,
};

pub const key_len = 32;

/// The key a `Store` signs with. Where it lives on a device is the host's job.
pub const Signer = struct {
    key: [key_len]u8,
    /// Set when this launch created the key, so files it did not sign are `first_seen`, not `suspect`.
    fresh: bool = false,
};

const v1_head = "{\"schemaVersion\":1,";
const v2_head = "{\"schemaVersion\":2,\"mac\":\"";
const digits = 2 * HmacSha256.mac_length;
const domain = "gk-save-2\n";
/// Where the MAC digits start and where the signed part begins (the closing quote of `mac`).
const digits_at = v2_head.len;
const tail_at = digits_at + digits;

fn macOf(key: *const [key_len]u8, slot: []const u8, tail: []const u8) [HmacSha256.mac_length]u8 {
    var h = HmacSha256.init(key);
    h.update(domain);
    h.update(slot);
    h.update("\n");
    h.update(tail);
    var out: [HmacSha256.mac_length]u8 = undefined;
    h.final(&out);
    std.crypto.secureZero(u8, std.mem.asBytes(&h));
    return out;
}

fn hexNibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        else => null,
    };
}

/// Whether `bytes` has the exact head of a signed envelope: the v2 prefix, 64 lowercase hex digits, then `",`.
pub fn isSigned(bytes: []const u8) bool {
    if (bytes.len < tail_at + 2 or !std.mem.startsWith(u8, bytes, v2_head)) return false;
    for (bytes[digits_at..tail_at]) |c| if (hexNibble(c) == null) return false;
    return bytes[tail_at] == '"' and bytes[tail_at + 1] == ',';
}

/// Whether `bytes` is a signed envelope of `slot` whose MAC `key` produced. The comparison takes constant time.
pub fn verify(key: *const [key_len]u8, slot: []const u8, bytes: []const u8) bool {
    if (!isSigned(bytes)) return false;
    var claimed: [HmacSha256.mac_length]u8 = undefined;
    for (&claimed, 0..) |*b, i| {
        b.* = hexNibble(bytes[digits_at + 2 * i]).? << 4 | hexNibble(bytes[digits_at + 2 * i + 1]).?;
    }
    const actual = macOf(key, slot, bytes[tail_at..]);
    return std.crypto.timing_safe.eql([HmacSha256.mac_length]u8, claimed, actual);
}

/// The trust of `bytes` loaded from `slot`: `unchecked` with no signer.
pub fn trustOf(signer: ?*const Signer, slot: []const u8, bytes: []const u8) Trust {
    const s = signer orelse return .unchecked;
    if (verify(&s.key, slot, bytes)) return .verified;
    return if (s.fresh) .first_seen else .suspect;
}

pub const SignError = error{
    /// The bytes are neither the canonical v1 head `Doc.write` emits nor a signed envelope.
    NotCanonical,
    OutOfMemory,
};

/// The signed form of `bytes` for `slot`, owned by `gpa`. `bytes` is canonical v1 (what `Doc.write` produces), which
/// gains the `mac` member, or an already signed envelope, which gets a new MAC for this key and slot.
pub fn sign(gpa: Allocator, key: *const [key_len]u8, slot: []const u8, bytes: []const u8) SignError![]u8 {
    const body: []const u8 = if (isSigned(bytes))
        bytes[tail_at + 2 ..]
    else if (std.mem.startsWith(u8, bytes, v1_head))
        bytes[v1_head.len..]
    else
        return error.NotCanonical;
    const out = try gpa.alloc(u8, tail_at + 2 + body.len);
    @memcpy(out[0..digits_at], v2_head);
    @memcpy(out[tail_at..][0..2], "\",");
    @memcpy(out[tail_at + 2 ..], body);
    const hex = std.fmt.bytesToHex(macOf(key, slot, out[tail_at..]), .lower);
    @memcpy(out[digits_at..tail_at], &hex);
    return out;
}

/// The plain v1 form of a signed envelope (`isSigned(bytes)`), owned by `gpa`: what `Doc.write` produced before signing.
pub fn unsign(gpa: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    std.debug.assert(isSigned(bytes));
    const body = bytes[tail_at + 2 ..];
    const out = try gpa.alloc(u8, v1_head.len + body.len);
    @memcpy(out[0..v1_head.len], v1_head);
    @memcpy(out[v1_head.len..], body);
    return out;
}

// ---- tests -----------------------------------------------------------------------------------------------------

const testing = std.testing;

const test_key: [key_len]u8 = blk: {
    var k: [key_len]u8 = undefined;
    for (&k, 0..) |*b, i| b.* = @intCast(i);
    break :blk k;
};
const plain = "{\"schemaVersion\":1,\"build\":\"b\",\"writtenAt\":5,\"modules\":{}}";
const vector = "{\"schemaVersion\":2,\"mac\":\"bbc6e119fd534121d7b32cea0142b3b0c3825c2950e0e3aac4c81ba865e57359\"," ++
    "\"build\":\"b\",\"writtenAt\":5,\"modules\":{}}";

test "fixed MAC vector, from an independent HMAC-SHA256" {
    const out = try sign(testing.allocator, &test_key, "main", plain);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(vector, out);
    try testing.expect(verify(&test_key, "main", vector));
    try testing.expectEqual(Trust.verified, trustOf(&.{ .key = test_key }, "main", vector));
}

test "unsign gives back the v1 bytes, re-signing replaces the MAC" {
    const gpa = testing.allocator;
    const back = try unsign(gpa, vector);
    defer gpa.free(back);
    try testing.expectEqualStrings(plain, back);

    var other = test_key;
    other[0] ^= 1;
    const re = try sign(gpa, &other, "main", vector);
    defer gpa.free(re);
    try testing.expect(verify(&other, "main", re));
    try testing.expect(!verify(&test_key, "main", re));
    const again = try unsign(gpa, re);
    defer gpa.free(again);
    try testing.expectEqualStrings(plain, again);

    try testing.expectError(error.NotCanonical, sign(gpa, &test_key, "main", "{ \"schemaVersion\": 1 }"));
}

test "wrong slot, wrong key, v1 downgrade" {
    try testing.expect(!verify(&test_key, "other", vector));
    var other = test_key;
    other[31] ^= 0x80;
    try testing.expect(!verify(&other, "main", vector));
    try testing.expectEqual(Trust.suspect, trustOf(&.{ .key = test_key }, "main", plain));
    try testing.expectEqual(Trust.first_seen, trustOf(&.{ .key = test_key, .fresh = true }, "main", plain));
    try testing.expectEqual(Trust.suspect, trustOf(&.{ .key = other }, "main", vector));
    try testing.expectEqual(Trust.unchecked, trustOf(null, "main", vector));
}

test "strict shape: reordered, repeated, upper case, trailing and misplaced mac never verify" {
    const gpa = testing.allocator;
    const hex = vector[digits_at..tail_at];
    const rest = "\"build\":\"b\",\"writtenAt\":5,\"modules\":{}}";
    var upper: [digits]u8 = undefined;
    for (&upper, hex) |*u, c| u.* = std.ascii.toUpper(c);
    const cases = [_][]const u8{
        try std.fmt.allocPrint(gpa, "{{\"schemaVersion\":2,{s},\"mac\":\"{s}\"}}", .{ rest[0 .. rest.len - 1], hex }),
        try std.fmt.allocPrint(gpa, "{{\"schemaVersion\":2,\"mac\":\"{s}\",\"mac\":\"{s}\",{s}", .{ hex, hex, rest }),
        try std.fmt.allocPrint(gpa, "{{\"mac\":\"{s}\",\"schemaVersion\":2,{s}", .{ hex, rest }),
        try std.fmt.allocPrint(gpa, "{{\"schemaVersion\":2,\"mac\":\"{s}\",{s}", .{ upper, rest }),
        try std.fmt.allocPrint(gpa, "{s}\n", .{vector}),
        try std.fmt.allocPrint(gpa, "{s}{{}}", .{vector}),
        try std.fmt.allocPrint(gpa, "{{\"schemaVersion\":2, \"mac\":\"{s}\",{s}", .{ hex, rest }),
        try std.fmt.allocPrint(gpa, "{{\"schemaVersion\":2,\"mac\":\"{s}\" ,{s}", .{ hex, rest }),
    };
    defer for (cases) |c| gpa.free(c);
    for (cases) |c| try testing.expect(!verify(&test_key, "main", c));
    try testing.expect(verify(&test_key, "main", vector));
}

test "any changed byte or cut never verifies" {
    const gpa = testing.allocator;
    const buf = try gpa.dupe(u8, vector);
    defer gpa.free(buf);
    for (0..buf.len) |i| {
        for ([_]u8{ 0x01, 0x20, 0xff }) |m| {
            buf[i] ^= m;
            try testing.expect(!verify(&test_key, "main", buf));
            buf[i] ^= m;
        }
        try testing.expect(!verify(&test_key, "main", buf[0..i]));
    }
    try testing.expect(verify(&test_key, "main", buf));
}
