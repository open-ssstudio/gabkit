const std = @import("std");

extern "c" fn stbi_info_from_memory(bytes: [*]const u8, len: c_int, w: *c_int, h: *c_int, channels: *c_int) c_int;
extern "c" fn stbi_load_from_memory(bytes: [*]const u8, len: c_int, w: *c_int, h: *c_int, channels: *c_int, requested: c_int) ?[*]u8;
extern "c" fn stbi_image_free(ptr: ?*anyopaque) void;
extern "c" fn stbi_write_png_to_mem(bytes: [*]const u8, stride: c_int, w: c_int, h: c_int, channels: c_int, len: *c_int) ?[*]u8;

pub const Pixel = [4]u8;
pub const Image = struct {
    width: u16,
    height: u16,
    pixels: []const Pixel,
};

pub fn decode(a: std.mem.Allocator, bytes: []const u8) !Image {
    var w: c_int = undefined;
    var h: c_int = undefined;
    var channels: c_int = undefined;
    if (!std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n") or bytes.len > std.math.maxInt(c_int))
        return error.InvalidPng;
    // stb leaves CgBI in premultiplied BGRA by default. The packer expects straight RGBA.
    var chunks = bytes[8..];
    while (chunks.len >= 12) {
        const len = std.mem.readInt(u32, chunks[0..4], .big);
        if (len > chunks.len - 12) return error.InvalidPng;
        const kind = chunks[4..8];
        if (std.mem.eql(u8, kind, "CgBI")) return error.UnsupportedPng;
        if (std.mem.eql(u8, kind, "IEND")) break;
        chunks = chunks[12 + @as(usize, len) ..];
    }
    const len: c_int = @intCast(bytes.len);
    if (stbi_info_from_memory(bytes.ptr, len, &w, &h, &channels) == 0) return error.InvalidPng;
    if (w <= 0 or h <= 0 or @as(i64, w) * h > 32 * 1024 * 1024) return error.ImageTooLarge;
    const raw = stbi_load_from_memory(bytes.ptr, len, &w, &h, &channels, 4) orelse return error.InvalidPng;
    defer stbi_image_free(raw);
    const pixels: [*]const Pixel = @ptrCast(raw);
    return .{ .width = @intCast(w), .height = @intCast(h), .pixels = try a.dupe(Pixel, pixels[0 .. @as(usize, @intCast(w)) * @as(usize, @intCast(h))]) };
}

pub fn encode(a: std.mem.Allocator, image: Image) ![]const u8 {
    var len: c_int = undefined;
    const raw = stbi_write_png_to_mem(@ptrCast(image.pixels.ptr), @as(c_int, image.width) * 4, image.width, image.height, 4, &len) orelse
        return error.OutOfMemory;
    defer std.c.free(raw);
    return a.dupe(u8, raw[0..@intCast(len)]);
}
