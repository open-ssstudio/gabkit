//! Generate the in-process editor baker's cache identity from the stock baker binary.
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 3) return error.InvalidArguments;

    const cwd = std.Io.Dir.cwd();
    const baker = try cwd.readFileAlloc(io, args[1], a, .limited(1 << 31));
    var bytes: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(baker, &bytes, .{});
    const source = try std.fmt.allocPrint(a, "pub const identity: [2]u64 = .{{ 0x{x}, 0x{x} }};\n", .{
        std.mem.readInt(u64, bytes[0..8], .little), std.mem.readInt(u64, bytes[8..16], .little),
    });
    try cwd.writeFile(io, .{ .sub_path = args[2], .data = source });
}
