//! Compiled by the build with the pack that `addAssets` sealed from `tests/fixtures/seal-project` and its generated
//! `pack_key` module: the whole chain from the bake command line to a running unseal.

const std = @import("std");
const gk_assets = @import("gk_assets");
const ids = @import("assets");
const pack_key = @import("pack_key");

const file = @embedFile("main.gkpack");
const bytes: [file.len]u8 align(gk_assets.alignment) = file.*;

test "the generated key unseals the baked pack in place and the marker is not in the file" {
    try std.testing.expect(std.mem.find(u8, file, "PRICES-MARKER") == null);
    try std.testing.expect(std.mem.find(u8, file, "OPEN-MARKER") != null);
    var copy: [file.len]u8 align(gk_assets.alignment) = bytes;
    var pack = try gk_assets.Pack.parse(&copy);
    try pack.verify();
    try std.testing.expectEqual(@as(usize, 0), pack.find(ids.Raw.prices.id()).?.payload.len);
    var key = pack_key.key();
    defer std.crypto.secureZero(u8, &key);
    try pack.unseal(&copy, &key);
    try std.testing.expectEqualStrings("PRICES-MARKER sword=100 shield=80", pack.find(ids.Raw.prices.id()).?.payload);
    try std.testing.expectEqualStrings("OPEN-MARKER readable", pack.find(ids.Raw.open.id()).?.payload);
}

test "the generated key is the published test key" {
    try std.testing.expectEqualStrings("GKIT-test-key-not-a-secret!!!!!!", &pack_key.key());
}
