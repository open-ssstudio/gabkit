const std = @import("std");
const sdl = @import("sdl");

extern "c" fn gk_host_decode_jpeg(bytes: [*]const u8, len: c_int, width: *c_int, height: *c_int) ?[*]u8;

pub const Format = enum { png, jpeg };
pub const Error = error{ ImageDecode, UnsupportedImage };

/// Checked from the frame header before decoding: a tiny file can claim a frame whose decode
/// buffers take gigabytes. The side limit matches the guaranteed 2D texture size on our targets.
pub const max_jpeg_side = 16384;
pub const max_jpeg_pixels = 32 * 1024 * 1024;

pub fn format(bytes: []const u8) Error!Format {
    if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return .png;
    if (std.mem.startsWith(u8, bytes, "\xff\xd8")) return .jpeg;
    return error.UnsupportedImage;
}

pub fn decodePng(bytes: []const u8) !*sdl.SDL_Surface {
    const stream = sdl.SDL_IOFromConstMem(bytes.ptr, bytes.len) orelse return error.PngStream;
    const surface = sdl.SDL_LoadPNG_IO(stream, true) orelse return error.PngDecode;
    defer sdl.SDL_DestroySurface(surface);
    return sdl.SDL_ConvertSurface(surface, sdl.SDL_PIXELFORMAT_RGBA32) orelse error.PngConvert;
}

pub const Jpeg = struct {
    pixels: []const u8,
    width: u32,
    height: u32,

    pub fn deinit(image: Jpeg) void {
        sdl.SDL_free(@constCast(image.pixels.ptr));
    }
};

pub fn decodeJpeg(bytes: []const u8) Error!Jpeg {
    const len = std.math.cast(c_int, bytes.len) orelse return error.ImageDecode;
    try checkJpegFrame(bytes);
    var width: c_int = 0;
    var height: c_int = 0;
    const pixels = gk_host_decode_jpeg(bytes.ptr, len, &width, &height) orelse return error.ImageDecode;
    // stb checks the dimensions and the size of the RGBA allocation against INT_MAX.
    return .{
        .pixels = pixels[0 .. @as(usize, @intCast(width)) * @as(usize, @intCast(height)) * 4],
        .width = @intCast(width),
        .height = @intCast(height),
    };
}

fn checkJpegFrame(bytes: []const u8) Error!void {
    if (try format(bytes) != .jpeg) return error.UnsupportedImage;
    // Read the first SOF before stb normalizes the reported component count to RGB.
    var rest = bytes[2..];
    while (rest.len != 0 and rest[0] == 0xff) {
        while (rest.len != 0 and rest[0] == 0xff) rest = rest[1..];
        if (rest.len == 0) break;
        const marker = rest[0];
        rest = rest[1..];
        if (marker == 0x01) continue; // TEM has no segment length.
        if (marker == 0 or marker == 0xda or marker == 0xd9 or marker == 0xd8 or
            (marker >= 0xd0 and marker <= 0xd7) or rest.len < 2) break;
        const size = std.mem.readInt(u16, rest[0..2], .big);
        if (size < 2 or size > rest.len) break;
        if (marker >= 0xc0 and marker <= 0xcf and marker != 0xc4 and marker != 0xc8 and marker != 0xcc) {
            if (size < 8) break;
            if (rest[2] != 8 or (rest[7] != 1 and rest[7] != 3)) return error.UnsupportedImage;
            const height = std.mem.readInt(u16, rest[3..5], .big);
            const width = std.mem.readInt(u16, rest[5..7], .big);
            // Height 0 defers it to a DNL marker, which stb does not support either.
            if (width == 0 or height == 0) return error.UnsupportedImage;
            if (width > max_jpeg_side or height > max_jpeg_side or
                @as(u32, width) * height > max_jpeg_pixels) return error.UnsupportedImage;
            return;
        }
        rest = rest[size..];
    }
    return error.ImageDecode;
}

test "baseline and progressive JPEG decode to the PNG fixture within RGB tolerance" {
    const png_bytes = @embedFile("testdata/image.png");
    try std.testing.expectEqual(.png, try format(png_bytes));
    const png = try decodePng(png_bytes);
    defer sdl.SDL_DestroySurface(png);
    const expected: [*]const u8 = @ptrCast(png.pixels);
    for ([_][]const u8{ @embedFile("testdata/baseline.jpg"), @embedFile("testdata/progressive.jpg") }) |bytes| {
        try std.testing.expectEqual(.jpeg, try format(bytes));
        const jpeg = try decodeJpeg(bytes);
        defer jpeg.deinit();
        try std.testing.expectEqual(@as(u32, @intCast(png.w)), jpeg.width);
        try std.testing.expectEqual(@as(u32, @intCast(png.h)), jpeg.height);
        for (0..jpeg.height) |y| {
            const png_row = y * @as(usize, @intCast(png.pitch));
            const jpeg_row = y * jpeg.width * 4;
            for (0..jpeg.width * 4) |x| {
                const delta = @as(i16, expected[png_row + x]) - @as(i16, jpeg.pixels[jpeg_row + x]);
                try std.testing.expect(@abs(delta) <= if (x % 4 == 3) @as(u16, 0) else 4);
            }
        }
    }
}

test "JPEG rejects CMYK and 12-bit frames and diagnoses broken data" {
    const baseline = @embedFile("testdata/baseline.jpg");
    var extended = baseline[0..baseline.len].*;
    const sof = std.mem.indexOf(u8, &extended, "\xff\xc0").?;
    extended[sof + 1] = 0xc1;
    extended[sof + 4] = 12;
    try std.testing.expectError(error.UnsupportedImage, decodeJpeg(&extended));
    try std.testing.expectError(error.UnsupportedImage, decodeJpeg(@embedFile("testdata/cmyk.jpg")));
    try std.testing.expectError(error.UnsupportedImage, format("GIF89a"));
    try std.testing.expectError(error.ImageDecode, decodeJpeg("\xff\xd8\xff"));
    try std.testing.expectError(error.ImageDecode, decodeJpeg(baseline[0 .. sof + 19]));
}

test "JPEG frames above the size limits are rejected before decoding" {
    const progressive = @embedFile("testdata/progressive.jpg");
    const sof = std.mem.indexOf(u8, progressive, "\xff\xc2").?;
    for ([_][2]u16{ .{ 16000, 16000 }, .{ 16385, 8 }, .{ 8, 16385 }, .{ 0, 64 } }) |size| {
        var bomb = progressive[0..progressive.len].*;
        std.mem.writeInt(u16, bomb[sof + 5 ..][0..2], size[1], .big);
        std.mem.writeInt(u16, bomb[sof + 7 ..][0..2], size[0], .big);
        try std.testing.expectError(error.UnsupportedImage, decodeJpeg(&bomb));
    }
}
