//! Build-time source of the device run's asset bake (GKIT-11): writes the generated humanoid glTF and its VAT import settings
//! into the directory in argv[1]. `gk-asset-bake` bakes that directory into `main.gkpack`, which the APK ships; nothing is baked
//! on the device. Std only.
const std = @import("std");
const fixture = @import("fixture_gltf");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 2) return error.InvalidArguments;
    var dir = try std.Io.Dir.cwd().createDirPathOpen(init.io, args[1], .{});
    defer dir.close(init.io);
    try dir.createDirPath(init.io, "models");
    try dir.writeFile(init.io, .{ .sub_path = "models/soldier.gltf", .data = try fixture.humanoidGltfWith(a, .hand) });
    // The attack plays once; the VAT samples at 30 frames per second (the crowd demo's settings).
    try dir.writeFile(init.io, .{ .sub_path = "models/soldier.gltf.import.zon", .data = ".{ .vat = true, .vat_once = .{\"attack\"}, .vat_fps = 30 }\n" });
}
