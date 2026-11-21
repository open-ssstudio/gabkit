//! ASTC LDR encoding of atlas pages with ARM astc-encoder (built from source by build.zig).
const std = @import("std");
const c = @import("astcenc");
const png = @import("png.zig");
const Allocator = std.mem.Allocator;

pub const Block = enum(u8) {
    @"4x4" = 4,
    @"5x5" = 5,
    @"6x6" = 6,
    @"8x8" = 8,

    pub const diagnostic = "ASTC block size must be one of 4x4, 5x5, 6x6, 8x8";

    pub fn size(block: Block) u16 {
        return @backingInt(block);
    }
};

const header_len = 16;
const magic = [4]u8{ 0x13, 0xAB, 0xA1, 0x5C };
const rgba: c.struct_astcenc_swizzle = .{ .r = c.ASTCENC_SWZ_R, .g = c.ASTCENC_SWZ_G, .b = c.ASTCENC_SWZ_B, .a = c.ASTCENC_SWZ_A };

fn blocks(extent: u16, block: Block) usize {
    return std.math.divCeil(usize, extent, block.size()) catch unreachable;
}

/// One astcenc context serves every page of a bake: the same threads handle each page in turn.
pub const Encoder = struct {
    context: *c.struct_astcenc_context,
    block: Block,
    threads: u32,

    /// `threads` 0 means one per CPU.
    pub fn init(block: Block, threads: u32) !Encoder {
        const count: u32 = if (threads != 0) threads else @intCast(@max(1, std.Thread.getCpuCount() catch 1));
        var config: c.struct_astcenc_config = undefined;
        // Pages carry premultiplied or straight RGBA exactly like the PNGs, so no alpha weighting or perceptual flags.
        try check(c.astcenc_config_init(c.ASTCENC_PRF_LDR, block.size(), block.size(), 1, c.ASTCENC_PRE_MEDIUM, 0, &config));
        var context: ?*c.struct_astcenc_context = null;
        try check(c.astcenc_context_alloc(&config, count, &context, null));
        return .{ .context = context.?, .block = block, .threads = count };
    }

    pub fn deinit(encoder: Encoder) void {
        c.astcenc_context_free(encoder.context);
    }

    /// Returns a complete `.astc` file for the page.
    pub fn encode(encoder: Encoder, a: Allocator, image: png.Image) ![]u8 {
        const block = encoder.block;
        const out = try a.alloc(u8, header_len + blocks(image.width, block) * blocks(image.height, block) * 16);
        errdefer a.free(out);
        writeHeader(out[0..header_len], block, image.width, image.height);

        var slice: ?*anyopaque = @ptrCast(@constCast(image.pixels.ptr));
        var astc_image: c.struct_astcenc_image = .{
            .dim_x = image.width,
            .dim_y = image.height,
            .dim_z = 1,
            .data_type = c.ASTCENC_TYPE_U8,
            .data = @ptrCast(&slice),
        };
        const statuses = try a.alloc(c.enum_astcenc_error, encoder.threads);
        defer a.free(statuses);
        @memset(statuses, c.ASTCENC_SUCCESS);
        // Blocks are handed out dynamically, so a thread that fails to spawn only costs speed.
        const handles = try a.alloc(?std.Thread, encoder.threads);
        defer a.free(handles);
        for (handles[1..], 1..) |*handle, index| {
            handle.* = std.Thread.spawn(.{}, work, .{ encoder, &astc_image, out[header_len..], &statuses[index], @as(u32, @intCast(index)) }) catch null;
        }
        work(encoder, &astc_image, out[header_len..], &statuses[0], 0);
        for (handles[1..]) |handle| if (handle) |thread| thread.join();
        // Reset before surfacing a failed status so the context is reusable.
        const reset = c.astcenc_compress_reset(encoder.context);
        for (statuses) |status| try check(status);
        try check(reset);
        return out;
    }

    /// Decodes a complete `.astc` file back to RGBA, for tests and tools.
    pub fn decode(encoder: Encoder, a: Allocator, file: []const u8, width: u16, height: u16) ![]png.Pixel {
        if (file.len != header_len + blocks(width, encoder.block) * blocks(height, encoder.block) * 16) return error.InvalidAstc;
        const pixels = try a.alloc(png.Pixel, @as(usize, width) * height);
        errdefer a.free(pixels);
        var slice: ?*anyopaque = @ptrCast(pixels.ptr);
        var astc_image: c.struct_astcenc_image = .{ .dim_x = width, .dim_y = height, .dim_z = 1, .data_type = c.ASTCENC_TYPE_U8, .data = @ptrCast(&slice) };
        try check(c.astcenc_decompress_image(encoder.context, file[header_len..].ptr, file.len - header_len, &astc_image, &rgba, 0));
        try check(c.astcenc_decompress_reset(encoder.context));
        return pixels;
    }
};

fn work(encoder: Encoder, image: *c.struct_astcenc_image, out: []u8, status: *c.enum_astcenc_error, index: u32) void {
    status.* = c.astcenc_compress_image(encoder.context, image, &rgba, out.ptr, out.len, index);
}

fn check(status: c.enum_astcenc_error) !void {
    switch (status) {
        c.ASTCENC_SUCCESS => {},
        c.ASTCENC_ERR_OUT_OF_MEM => return error.OutOfMemory,
        else => {
            std.log.err("astcenc: {s}", .{c.astcenc_get_error_string(status)});
            return error.AstcEncode;
        },
    }
}

fn writeHeader(out: *[header_len]u8, block: Block, width: u16, height: u16) void {
    out[0..4].* = magic;
    out[4..7].* = .{ @intCast(block.size()), @intCast(block.size()), 1 };
    out[7..10].* = u24le(width);
    out[10..13].* = u24le(height);
    out[13..16].* = u24le(1);
}

fn u24le(value: u32) [3]u8 {
    return .{ @truncate(value), @truncate(value >> 8), @truncate(value >> 16) };
}
