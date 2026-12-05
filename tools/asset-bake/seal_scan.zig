//! seal-key-scan BINARY KEYFILE PROBE_OUTPUT: the release-build check of the `pack_key` module. The probe must have printed
//! the key (so the shares combine correctly in an optimised build), and the probe's binary must hold neither the 32 key
//! bytes, either half of them, nor their hex text: an optimiser that folded the shares back into one literal would fail
//! this.

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.Usage;
    const cwd = std.Io.Dir.cwd();
    const binary = try cwd.readFileAlloc(io, args[1], a, .limited(1 << 28));
    const key_text = std.mem.trim(u8, try cwd.readFileAlloc(io, args[2], a, .limited(4096)), " \r\n");
    const printed = std.mem.trim(u8, try cwd.readFileAlloc(io, args[3], a, .limited(4096)), " \r\n");

    if (!std.mem.eql(u8, key_text, printed)) fail("the probe printed '{s}', not the key", .{printed});
    var key: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&key, key_text);
    inline for (.{ key[0..], key[0..16], key[16..] }) |needle| {
        if (std.mem.find(u8, binary, needle) != null) fail("the {d} raw key bytes are in the release binary in one piece", .{needle.len});
    }
    if (std.mem.find(u8, binary, key_text) != null) fail("the key's hex text is in the release binary", .{});
    std.debug.print("seal-key-scan: {d} byte binary holds no part of the key\n", .{binary.len});
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("seal-key-scan: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}
