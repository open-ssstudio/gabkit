const std = @import("std");
const png = @import("png.zig");
const red: png.Pixel = .{ 240, 0, 0, 128 };
const green: png.Pixel = .{ 0, 255, 0, 255 };
const blue: png.Pixel = .{ 0, 0, 255, 255 };
const yellow: png.Pixel = .{ 255, 255, 0, 255 };
const cyan: png.Pixel = .{ 0, 255, 255, 255 };
const pink: png.Pixel = .{ 255, 0, 255, 255 };
const clear: png.Pixel = @splat(0);

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const io = init.io;
    var out = try std.Io.Dir.cwd().createDirPathOpen(io, args[1], .{});
    defer out.close(io);
    for ([_][]const u8{ "png", "caelus", "aseprite" }) |name| try out.createDirPath(io, name);
    try out.writeFile(io, .{ .sub_path = "png/sprites.anim.zon", .data = @embedFile("fixtures/png.anim.zon") });
    try out.writeFile(io, .{ .sub_path = "caelus/sprites.anim.zon", .data = @embedFile("fixtures/caelus.anim.zon") });
    try out.writeFile(io, .{ .sub_path = "aseprite/sprites.anim.zon", .data = @embedFile("fixtures/aseprite.anim.zon") });
    try out.writeFile(io, .{ .sub_path = "caelus/sheet.json", .data = @embedFile("fixtures/caelus.json") });
    try out.writeFile(io, .{ .sub_path = "aseprite/sheet.json", .data = @embedFile("fixtures/aseprite.json") });

    var hold: [25]png.Pixel = @splat(clear);
    hold[6] = red;
    try writePng(a, io, out, "png/walk_2.png", 5, 5, &hold);
    hold[6] = clear;
    hold[19] = red;
    try writePng(a, io, out, "png/walk_10.png", 5, 5, &hold);
    try writePng(a, io, out, "png/attack_1.png", 3, 2, &.{ green, red, blue, yellow, cyan, pink });

    const sheet: [12]png.Pixel = .{
        yellow, green, blue,  pink,
        cyan,   red,   clear, clear,
        pink,   blue,  clear, clear,
    };
    try writePng(a, io, out, "caelus/sheet.png", 4, 3, &sheet);
    try writePng(a, io, out, "aseprite/art.png", 4, 3, &sheet);
}

fn writePng(a: std.mem.Allocator, io: std.Io, out: std.Io.Dir, path: []const u8, w: u16, h: u16, pixels: []const png.Pixel) !void {
    const bytes = try png.encode(a, .{ .width = w, .height = h, .pixels = pixels });
    try out.writeFile(io, .{ .sub_path = path, .data = bytes });
}
