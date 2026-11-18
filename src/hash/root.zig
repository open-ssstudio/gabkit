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

test {
    std.testing.refAllDecls(@This());
}
