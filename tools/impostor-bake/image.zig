//! PNG and JPEG decoding for the model's textures, and PNG encoding for the atlases (stb; `stbi.c`).
const std = @import("std");

extern "c" fn impostor_decode(bytes: [*]const u8, len: c_int, w: *c_int, h: *c_int) ?[*]u8;
extern "c" fn impostor_free(ptr: ?*anyopaque) void;
extern "c" fn impostor_encode_png(rgba: [*]const u8, w: c_int, h: c_int, len: *c_int) ?[*]u8;

pub const Decoded = struct { width: u32, height: u32, rgba: []u8 };

/// Straight RGBA8 pixels of a PNG or JPEG file, owned by `a`.
pub fn decode(a: std.mem.Allocator, bytes: []const u8) !Decoded {
    var w: c_int = undefined;
    var h: c_int = undefined;
    if (bytes.len > std.math.maxInt(c_int)) return error.ImageTooLarge;
    const raw = impostor_decode(bytes.ptr, @intCast(bytes.len), &w, &h) orelse return error.InvalidImage;
    defer impostor_free(raw);
    const n = @as(usize, @intCast(w)) * @as(usize, @intCast(h)) * 4;
    return .{ .width = @intCast(w), .height = @intCast(h), .rgba = try a.dupe(u8, raw[0..n]) };
}

/// The PNG file of RGBA8 pixels, owned by `a`.
pub fn encode(a: std.mem.Allocator, rgba: []const u8, width: u32, height: u32) ![]u8 {
    var len: c_int = undefined;
    const raw = impostor_encode_png(rgba.ptr, @intCast(width), @intCast(height), &len) orelse return error.EncodeFailed;
    defer impostor_free(raw);
    return a.dupe(u8, raw[0..@intCast(len)]);
}
