const std = @import("std");
const sdl = @import("sdl");

const StbAllocator = extern struct {
    context: ?*anyopaque,
    alloc: *const fn (?*anyopaque, usize) callconv(.c) ?[*]u8,
    realloc: *const fn (?*anyopaque, ?[*]u8, usize) callconv(.c) ?[*]u8,
    free: *const fn (?*anyopaque, ?[*]u8) callconv(.c) void,
};

extern "c" fn gk_host_decode_image(bytes: [*]const u8, len: c_int, width: *c_int, height: *c_int, allocator: *const StbAllocator) ?[*]u8;

pub const Format = enum { png, jpeg };
pub const Error = error{ ImageDecode, UnsupportedImage };

/// Checked from the frame header before decoding: a tiny file can claim a frame whose decode
/// buffers take gigabytes. The side limit matches the guaranteed 2D texture size on our targets.
const max_side = 16384;
const max_pixels = 32 * 1024 * 1024;
pub const max_jpeg_side = max_side;
pub const max_jpeg_pixels = max_pixels;

pub fn format(bytes: []const u8) Error!Format {
    if (std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n")) return .png;
    if (std.mem.startsWith(u8, bytes, "\xff\xd8")) return .jpeg;
    return error.UnsupportedImage;
}

pub const Decoded = struct {
    width: u32,
    height: u32,
    rgba: []u8,

    pub fn deinit(decoded: Decoded, allocator: std.mem.Allocator) void {
        allocator.free(allocation(decoded.rgba.ptr));
    }
};

/// Decodes PNG or JPEG into tightly packed, straight-alpha RGBA8 using only the caller's
/// allocator. Concurrent calls may share bytes and may share an allocator that supports it.
/// Release the result with Decoded.deinit and the same allocator.
pub fn decodeCpu(allocator: std.mem.Allocator, bytes: []const u8) (Error || std.mem.Allocator.Error)!Decoded {
    const len = std.math.cast(c_int, bytes.len) orelse return error.ImageDecode;
    switch (try format(bytes)) {
        .png => try checkPng(bytes),
        .jpeg => try checkJpegFrame(bytes),
    }
    var state: CpuAllocator = .{ .allocator = allocator };
    const callbacks: StbAllocator = .{
        .context = &state,
        .alloc = CpuAllocator.alloc,
        .realloc = CpuAllocator.realloc,
        .free = CpuAllocator.free,
    };
    var width: c_int = 0;
    var height: c_int = 0;
    const pixels = gk_host_decode_image(bytes.ptr, len, &width, &height, &callbacks) orelse
        return if (state.out_of_memory) error.OutOfMemory else error.ImageDecode;
    return .{
        .width = @intCast(width),
        .height = @intCast(height),
        .rgba = pixels[0..rgbaLen(width, height)],
    };
}

// stb's C allocation hooks need the actual allocation size for realloc and free.
// Keep the payload aligned for SIMD and leave the result in its original allocation.
const allocation_alignment = 16;
const header_size = allocation_alignment;

fn allocation(payload: [*]u8) []align(allocation_alignment) u8 {
    const base: [*]align(allocation_alignment) u8 = @alignCast(payload - header_size);
    const size: *const usize = @ptrCast(base);
    return base[0..size.*];
}

fn setAllocationSize(block: []align(allocation_alignment) u8) [*]u8 {
    const size: *usize = @ptrCast(block.ptr);
    size.* = block.len;
    return block.ptr + header_size;
}

const CpuAllocator = struct {
    allocator: std.mem.Allocator,
    out_of_memory: bool = false,

    fn alloc(context: ?*anyopaque, size: usize) callconv(.c) ?[*]u8 {
        const state: *CpuAllocator = @ptrCast(@alignCast(context.?));
        const block = state.allocator.alignedAlloc(u8, .fromByteUnits(allocation_alignment), header_size + size) catch {
            state.out_of_memory = true;
            return null;
        };
        return setAllocationSize(block);
    }

    fn realloc(context: ?*anyopaque, ptr: ?[*]u8, size: usize) callconv(.c) ?[*]u8 {
        const payload = ptr orelse return alloc(context, size);
        const state: *CpuAllocator = @ptrCast(@alignCast(context.?));
        const block = state.allocator.realloc(allocation(payload), header_size + size) catch {
            state.out_of_memory = true;
            return null;
        };
        return setAllocationSize(block);
    }

    fn free(context: ?*anyopaque, ptr: ?[*]u8) callconv(.c) void {
        const payload = ptr orelse return;
        const state: *CpuAllocator = @ptrCast(@alignCast(context.?));
        state.allocator.free(allocation(payload));
    }
};

fn rgbaLen(width: c_int, height: c_int) usize {
    return @as(usize, @intCast(width)) * @as(usize, @intCast(height)) * 4;
}

fn checkPng(bytes: []const u8) Error!void {
    if (bytes.len < 33 or !std.mem.eql(u8, bytes[8..16], "\x00\x00\x00\x0dIHDR")) return error.ImageDecode;
    const width = std.mem.readInt(u32, bytes[16..20], .big);
    const height = std.mem.readInt(u32, bytes[20..24], .big);
    try checkSize(width, height);

    var rest = bytes[8..];
    while (rest.len >= 12) {
        const len = std.mem.readInt(u32, rest[0..4], .big);
        if (len > rest.len - 12) break;
        const chunk = rest[4..][0 .. 4 + @as(usize, len)];
        const crc = std.mem.readInt(u32, rest[8 + @as(usize, len) ..][0..4], .big);
        if (std.hash.Crc32.hash(chunk) != crc) break;
        const kind = chunk[0..4];
        if (std.mem.eql(u8, kind, "CgBI")) return error.UnsupportedImage;
        if (std.mem.eql(u8, kind, "IEND")) return if (len == 0) {} else error.ImageDecode;
        rest = rest[12 + @as(usize, len) ..];
    }
    return error.ImageDecode;
}

fn checkSize(width: u32, height: u32) Error!void {
    if (width == 0 or height == 0 or width > max_side or height > max_side or width * height > max_pixels)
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
    const pixels = gk_host_decode_image(bytes.ptr, len, &width, &height, &sdl_allocator) orelse return error.ImageDecode;
    return .{
        .pixels = pixels[0..rgbaLen(width, height)],
        .width = @intCast(width),
        .height = @intCast(height),
    };
}

const sdl_allocator: StbAllocator = .{
    .context = null,
    .alloc = sdlAlloc,
    .realloc = sdlRealloc,
    .free = sdlFree,
};

fn sdlAlloc(_: ?*anyopaque, size: usize) callconv(.c) ?[*]u8 {
    return @ptrCast(sdl.SDL_malloc(size));
}

fn sdlRealloc(_: ?*anyopaque, ptr: ?[*]u8, size: usize) callconv(.c) ?[*]u8 {
    return @ptrCast(sdl.SDL_realloc(ptr, size));
}

fn sdlFree(_: ?*anyopaque, ptr: ?[*]u8) callconv(.c) void {
    sdl.SDL_free(ptr);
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
            return checkSize(width, height);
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

test "CPU PNG normalizes 16-bit, gray-alpha, and Adam7 palette images to straight RGBA8" {
    const allocator = std.testing.allocator;
    const rgba16 = try decodeCpu(allocator, @embedFile("testdata/rgba16.png"));
    defer rgba16.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 2), rgba16.width);
    try std.testing.expectEqual(@as(u32, 1), rgba16.height);
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x56, 0x9a, 0x80, 0xff, 0x00, 0x34, 0xff }, rgba16.rgba);

    const gray = try decodeCpu(allocator, @embedFile("testdata/gray-alpha.png"));
    defer gray.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &.{ 51, 51, 51, 128, 204, 204, 204, 255 }, gray.rgba);

    const palette = try decodeCpu(allocator, @embedFile("testdata/palette.png"));
    defer palette.deinit(allocator);
    const interlaced = try decodeCpu(allocator, @embedFile("testdata/interlaced.png"));
    defer interlaced.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 9), interlaced.width);
    try std.testing.expectEqual(@as(u32, 9), interlaced.height);
    try std.testing.expectEqualSlices(u8, palette.rgba, interlaced.rgba);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 255, 0, 128, 0, 0, 255, 255 }, palette.rgba[0..12]);
    try std.testing.expectEqual(@as(u8, 0), palette.rgba[15]);
}

test "CPU PNG matches the SDL upload pixels" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{
        @embedFile("testdata/image.png"),
        @embedFile("testdata/rgba16.png"),
        @embedFile("testdata/gray-alpha.png"),
        @embedFile("testdata/palette.png"),
        @embedFile("testdata/interlaced.png"),
    }) |bytes| {
        const decoded = try decodeCpu(allocator, bytes);
        defer decoded.deinit(allocator);
        const surface = try decodePng(bytes);
        defer sdl.SDL_DestroySurface(surface);
        try std.testing.expectEqual(decoded.width, @as(u32, @intCast(surface.w)));
        try std.testing.expectEqual(decoded.height, @as(u32, @intCast(surface.h)));
        const pixels: [*]const u8 = @ptrCast(surface.pixels);
        const stride = decoded.width * 4;
        const pitch: usize = @intCast(surface.pitch);
        for (0..decoded.height) |y| {
            try std.testing.expectEqualSlices(u8, pixels[y * pitch ..][0..stride], decoded.rgba[y * stride ..][0..stride]);
        }
    }
}

test "CPU decode rejects malformed and oversized images before returning pixels" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.UnsupportedImage, decodeCpu(allocator, "GIF89a"));
    try std.testing.expectError(error.UnsupportedImage, decodeCpu(allocator, @embedFile("testdata/cmyk.jpg")));
    for ([_][]const u8{
        @embedFile("testdata/image.png"),
        @embedFile("testdata/baseline.jpg"),
        @embedFile("testdata/progressive.jpg"),
    }) |encoded| {
        const signature_len: usize = if (encoded[0] == 0xff) 2 else 8;
        for (signature_len..encoded.len) |len| {
            try std.testing.expectError(error.ImageDecode, decodeCpu(allocator, encoded[0..len]));
        }
    }

    const png = @embedFile("testdata/image.png");
    for ([_][2]u32{ .{ 16384, 2049 }, .{ 16385, 1 }, .{ 1, 16385 }, .{ 0, 64 } }) |size| {
        var bomb = png[0..png.len].*;
        std.mem.writeInt(u32, bomb[16..20], size[0], .big);
        std.mem.writeInt(u32, bomb[20..24], size[1], .big);
        std.mem.writeInt(u32, bomb[29..33], std.hash.Crc32.hash(bomb[12..29]), .big);
        try std.testing.expectError(error.UnsupportedImage, decodeCpu(allocator, &bomb));
    }
    var bad_crc = png[0..png.len].*;
    bad_crc[32] ^= 1;
    try std.testing.expectError(error.ImageDecode, decodeCpu(allocator, &bad_crc));

    var counting = std.testing.FailingAllocator.init(allocator, .{});
    const overrun = @embedFile("testdata/inflate-overrun.png");
    try std.testing.expectError(error.ImageDecode, decodeCpu(counting.allocator(), overrun));
    try std.testing.expect(counting.allocated_bytes < 8192);
    try std.testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);
}

fn decodeAndFree(allocator: std.mem.Allocator, encoded: []const u8) !void {
    const decoded = try decodeCpu(allocator, encoded);
    decoded.deinit(allocator);
}

test "CPU decode releases all caller allocations even after allocation failure" {
    for ([_][]const u8{
        @embedFile("testdata/rgba16.png"),
        @embedFile("testdata/interlaced.png"),
        @embedFile("testdata/progressive.jpg"),
    }) |encoded| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, decodeAndFree, .{encoded});
    }
}

const concurrent_images = [_][]const u8{
    @embedFile("testdata/interlaced.png"),
    @embedFile("testdata/rgba16.png"),
    @embedFile("testdata/baseline.jpg"),
    @embedFile("testdata/progressive.jpg"),
};

const DecodeWorker = struct {
    start: *std.Io.Event,
    checksums: *const [concurrent_images.len]u32,
    result: anyerror!void = {},

    fn run(worker: *DecodeWorker) void {
        worker.start.waitUncancelable(std.testing.io);
        worker.result = worker.decode();
    }

    fn decode(worker: *DecodeWorker) !void {
        var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const allocator = counting.allocator();
        for (0..200) |iteration| {
            const i = iteration % concurrent_images.len;
            const decoded = try decodeCpu(allocator, concurrent_images[i]);
            defer decoded.deinit(allocator);
            try std.testing.expectEqual(worker.checksums[i], std.hash.Crc32.hash(decoded.rgba));
            // Exercise stb's failure path on the same threads as successful calls.
            try std.testing.expectError(error.ImageDecode, decodeCpu(allocator, @embedFile("testdata/inflate-overrun.png")));
        }
        try std.testing.expect(counting.allocated_bytes > 0);
        try std.testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);
    }
};

test "CPU decode is independent of SDL lifetime and supports concurrent callers" {
    sdl.SDL_Quit();
    var checksums: [concurrent_images.len]u32 = undefined;
    for (concurrent_images, &checksums) |encoded, *checksum| {
        const decoded = try decodeCpu(std.testing.allocator, encoded);
        defer decoded.deinit(std.testing.allocator);
        checksum.* = std.hash.Crc32.hash(decoded.rgba);
    }

    var start: std.Io.Event = .unset;
    var workers: [4]DecodeWorker = undefined;
    var threads: [workers.len]std.Thread = undefined;
    {
        var spawned: usize = 0;
        defer {
            start.set(std.testing.io);
            for (threads[0..spawned]) |thread| thread.join();
        }
        for (&workers, &threads) |*worker, *thread| {
            worker.* = .{ .start = &start, .checksums = &checksums };
            thread.* = try std.Thread.spawn(.{}, DecodeWorker.run, .{worker});
            spawned += 1;
        }
    }
    for (&workers) |*worker| try worker.result;
}

test "CPU PNG rejects malformed zlib footers and palette indices even with valid chunk CRCs" {
    const malformed = .{
        // 1×1 RGBA with a missing zlib Adler-32 footer.
        "89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c489" ++
            "0000000949444154789c631054744a06002975d4930000000049454e44ae426082",
        // Same image with a corrupted Adler-32 footer.
        "89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c489" ++
            "0000000d49444154789c631054744a0600019300d9ac2d12d90000000049454e44ae426082",
        // 1×1 indexed PNG with a single palette entry and a pixel that references entry 1.
        "89504e470d0a1a0a0000000d494844520000000100000001080300000028cb34bb" ++
            "00000003504c54450102030d8764d50000000a49444154789c63600400000300024bf5ddea0000000049454e44ae426082",
    };
    inline for (malformed) |hex| {
        var bytes: [hex.len / 2]u8 = undefined;
        try std.testing.expectError(error.ImageDecode, decodeCpu(std.testing.allocator, try std.fmt.hexToBytes(&bytes, hex)));
    }
}

test "CPU JPEG rejects incomplete scans and missing image components" {
    const baseline = @embedFile("testdata/baseline.jpg");
    const sos = comptime std.mem.indexOf(u8, baseline, "\xff\xda").?;
    var duplicate = baseline[0..baseline.len].*;
    duplicate[sos + 7] = duplicate[sos + 5];
    try std.testing.expectError(error.ImageDecode, decodeCpu(std.testing.allocator, &duplicate));

    // Declare a restart interval of one MCU in a scan that has no restart markers.
    const missing_restart = baseline[0..sos] ++ "\xff\xdd\x00\x04\x00\x01" ++ baseline[sos..];
    try std.testing.expectError(error.ImageDecode, decodeCpu(std.testing.allocator, missing_restart));

    // Valid grayscale scan with two extra components declared in SOF, then EOI.
    const hex = "ffd8ffe000104a46494600010100000100010000ffdb004300030202020202030202020303030304060404040404080606" ++
        "050609080a0a090809090a0c0f0c0a0b0e0b09090d110d0e0f101011100a0c12131210130f101010ffc000110800010001" ++
        "03011100021100031100ffc40014000100000000000000000000000000000003ffc4001410010000000000000000000000" ++
        "00000000ffda0008010100003f0027ffd9";
    var missing_components: [hex.len / 2]u8 = undefined;
    try std.testing.expectError(error.ImageDecode, decodeCpu(std.testing.allocator, try std.fmt.hexToBytes(&missing_components, hex)));
}
