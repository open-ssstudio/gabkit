pub const sdl = @import("sdl");
pub const ui = @import("gk_ui");
pub const input = @import("gk_ui_policy").input;
pub const safe_area = @import("gk_ui_policy").safe_area;
pub const app = @import("src/app.zig");
pub const gpu = @import("src/gpu/drawer.zig");

pub const shaders = struct {
    pub const vertex = .{ @embedFile("shaders/quad.vert.spv"), @embedFile("shaders/quad.vert.msl") };
    pub const sprite = .{ @embedFile("shaders/sprite.frag.spv"), @embedFile("shaders/sprite.frag.msl") };
    pub const glyph = .{ @embedFile("shaders/glyph.frag.spv"), @embedFile("shaders/glyph.frag.msl") };
};

test {
    _ = app;
    _ = gpu;
    _ = @import("src/gpu/batch.zig");
}

test "committed shaders match the recorded SHA-256 digests" {
    const std = @import("std");
    const manifest = @embedFile("shaders/SHA256SUMS");
    inline for (.{ "quad.vert", "sprite.frag", "glyph.frag" }) |name| {
        inline for (.{ "", ".msl", ".spv" }) |suffix| {
            const file = name ++ suffix;
            const bytes = @embedFile("shaders/" ++ file);
            var lines = std.mem.tokenizeScalar(u8, manifest, '\n');
            while (lines.next()) |line| {
                if (!std.mem.eql(u8, line[66..], file)) continue;
                var actual: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(bytes, &actual, .{});
                const hex = std.fmt.bytesToHex(actual, .lower);
                try std.testing.expectEqualStrings(line[0..64], &hex);
                break;
            } else return error.MissingShaderDigest;
        }
    }
}
