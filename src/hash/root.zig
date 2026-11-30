//! gk_hash: fixed hash algorithms for fingerprints and schema ids.

const std = @import("std");

pub const fnv = @import("fnv.zig");
pub const Fnv32 = fnv.Fnv32;
pub const Fnv64 = fnv.Fnv64;
pub const fnv32 = fnv.fnv32;
pub const fnv64 = fnv.fnv64;

pub const profile = @import("profile.zig");
pub const hashValue = profile.hashValue;
pub const hashProfile = profile.hashProfile;
pub const signature = profile.signature;
pub const signatureProfile = profile.signatureProfile;
pub const schemaIdOf = profile.schemaIdOf;
pub const schemaIdProfile = profile.schemaIdProfile;

/// 64-bit xxHash3 (std). Use for large content fingerprints.
pub const XxHash3 = std.hash.XxHash3;

/// Schema id: the first 8 bytes (little-endian) of SHA-256 over a signature string. Computed at comptime for
/// comptime signatures. Changing a signature changes the id, which is how persisted formats detect drift.
pub fn schemaId(sig: []const u8) u64 {
    @setEvalBranchQuota(100_000);
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(sig, &out, .{});
    return std.mem.readInt(u64, out[0..8], .little);
}

test schemaId {
    const a = comptime schemaId("hp:f32;atk:f32");
    try std.testing.expect(a != schemaId("hp:f32;atk:f64"));
    // SHA-256("abc") = ba7816bf 8f01cfea ...
    try std.testing.expectEqual(@as(u64, 0xeacf018fbf1678ba), schemaId("abc"));
}

// Pinned from the xxHash reference implementation's published XXH3_64bits vectors (Cyan4973/xxHash v0.8.3,
// tests/sanity_test_vectors.h, `XSUM_XXH3_testdata`; the input is generated as in cli/xsum_sanity_check.c
// `XSUM_fillTestBuffer`). The lengths cover each XXH3 size class (0, 1-3, 4-8, 9-16, 17-128, 129-240, over 240 bytes,
// the 1024 byte block boundary), seed 0 and the reference's second seed.
test "XxHash3 matches the xxHash reference vectors" {
    const prime32: u64 = 2654435761;
    const prime64: u64 = 11400714785074694797;
    var data: [2367]u8 = undefined;
    var byte_gen: u64 = prime32;
    for (&data) |*b| {
        b.* = @truncate(byte_gen >> 56);
        byte_gen *%= prime64;
    }
    const vectors = [_]struct { usize, u64, u64 }{
        .{ 0, 0x0000000000000000, 0x2D06800538D394C2 },
        .{ 0, 0x9E3779B185EBCA8D, 0xA8A6B918B2F0364A },
        .{ 1, 0x0000000000000000, 0xC44BDFF4074EECDB },
        .{ 1, 0x9E3779B185EBCA8D, 0x032BE332DD766EF8 },
        .{ 3, 0x0000000000000000, 0x54247382A8D6B94D },
        .{ 3, 0x9E3779B185EBCA8D, 0x634B8990B4976373 },
        .{ 4, 0x0000000000000000, 0xE5DC74BC51848A51 },
        .{ 4, 0x9E3779B185EBCA8D, 0xAA2E7ECCB0C8F747 },
        .{ 8, 0x0000000000000000, 0x24CCC9ACAA9F65E4 },
        .{ 8, 0x9E3779B185EBCA8D, 0x8F973410999B8F6B },
        .{ 9, 0x0000000000000000, 0x14D5001C15DD3F2B },
        .{ 9, 0x9E3779B185EBCA8D, 0xB3AE7333D9013F60 },
        .{ 16, 0x0000000000000000, 0x981B17D36C7498C9 },
        .{ 16, 0x9E3779B185EBCA8D, 0x663F29333B4DB6B1 },
        .{ 17, 0x0000000000000000, 0x796F5ACD3A60F862 },
        .{ 17, 0x9E3779B185EBCA8D, 0xF3EC5067F4306DB3 },
        .{ 128, 0x0000000000000000, 0xFCFF24126754D861 },
        .{ 128, 0x9E3779B185EBCA8D, 0x73FDE75280646649 },
        .{ 129, 0x0000000000000000, 0x98F1B0A679A2CA29 },
        .{ 129, 0x9E3779B185EBCA8D, 0x21FFFDBCA099C844 },
        .{ 240, 0x0000000000000000, 0x81C3C2B67F568CCF },
        .{ 240, 0x9E3779B185EBCA8D, 0xCC0F58C27EF3D8EE },
        .{ 241, 0x0000000000000000, 0xC5A639ECD2030E5E },
        .{ 241, 0x9E3779B185EBCA8D, 0xDDA9B0A161D4829A },
        .{ 512, 0x0000000000000000, 0x617E49599013CB6B },
        .{ 512, 0x9E3779B185EBCA8D, 0x3CE457DE14C27708 },
        .{ 1023, 0x0000000000000000, 0x87A8F7B2F2E22496 },
        .{ 1023, 0x9E3779B185EBCA8D, 0x0F0F02DE8590E1B5 },
        .{ 1024, 0x0000000000000000, 0xDD85C9B5C1109C5C },
        .{ 1024, 0x9E3779B185EBCA8D, 0xEF368A8A2EBABAEF },
        .{ 1025, 0x0000000000000000, 0xD870C0FA13211C6A },
        .{ 1025, 0x9E3779B185EBCA8D, 0x96792BCF9AF88519 },
        .{ 2048, 0x0000000000000000, 0xDD59E2C3A5F038E0 },
        .{ 2048, 0x9E3779B185EBCA8D, 0x66F81670669ABABC },
        .{ 2367, 0x0000000000000000, 0xCB37AEB9E5D361ED },
        .{ 2367, 0x9E3779B185EBCA8D, 0xD2DB3415B942B42A },
    };
    for (vectors) |v| try std.testing.expectEqual(v[2], XxHash3.hash(v[1], data[0..v[0]]));
}

test {
    std.testing.refAllDecls(@This());
}
