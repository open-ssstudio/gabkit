//! Hash exports. Inputs are pointer plus length. These functions return plain values and have no status channel, so a
//! null pointer counts as an empty input whatever `len` says.

const std = @import("std");
const hash = @import("gk_hash");

fn bytesOf(ptr: ?[*]const u8, len: usize) []const u8 {
    const p = ptr orelse return &.{};
    return p[0..len];
}

pub export fn gk_fnv32(ptr: ?[*]const u8, len: usize) u32 {
    return hash.fnv32(bytesOf(ptr, len));
}

pub export fn gk_fnv64(ptr: ?[*]const u8, len: usize) u64 {
    return hash.fnv64(bytesOf(ptr, len));
}

pub export fn gk_xxh3_64(ptr: ?[*]const u8, len: usize, seed: u64) u64 {
    return hash.XxHash3.hash(seed, bytesOf(ptr, len));
}

/// First 8 bytes (little-endian) of SHA-256 over the signature string.
pub export fn gk_schema_id(ptr: ?[*]const u8, len: usize) u64 {
    return hash.schemaId(bytesOf(ptr, len));
}

test "vectors" {
    try std.testing.expectEqual(@as(u32, 0xe40c292c), gk_fnv32("a", 1));
    try std.testing.expectEqual(@as(u64, 0xaf63dc4c8601ec8c), gk_fnv64("a", 1));
    try std.testing.expectEqual(@as(u32, 0x811c9dc5), gk_fnv32(null, 0));
    // A null pointer counts as an empty input whatever the length says.
    try std.testing.expectEqual(@as(u32, 0x811c9dc5), gk_fnv32(null, 64));
    try std.testing.expectEqual(hash.XxHash3.hash(5, "abc"), gk_xxh3_64("abc", 3, 5));
    try std.testing.expectEqual(@as(u64, 0xeacf018fbf1678ba), gk_schema_id("abc", 3));
}
