const std = @import("std");
const fixture = @import("fixture_gltf");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 2) return error.ExpectedOutputDirectory;
    var output = try std.Io.Dir.cwd().createDirPathOpen(init.io, args[1], .{});
    defer output.close(init.io);
    try output.createDirPath(init.io, "characters");
    try output.createDirPath(init.io, "props");
    try output.writeFile(init.io, .{ .sub_path = "characters/tube.gltf", .data = try fixture.tubeGltf(a, .{}) });
    try output.writeFile(init.io, .{ .sub_path = "props/triangle.glb", .data = @embedFile("bare.glb") });
    try output.writeFile(init.io, .{ .sub_path = "props/triangle.glb.import.zon", .data = ".{ .optimize = false }\n" });
}
