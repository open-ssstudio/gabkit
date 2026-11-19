const std = @import("std");
const host = @import("../../root.zig");
const api = host.ui.text_api;
const sdl = host.sdl;

pub const Size = struct { width: u32 = 1024, height: u32 = 1024, layers: u16 };
pub const Page = struct { id: u16, info: api.AtlasInfo };
pub const Region = struct { offset: u32, layer: u32, mode: api.GlyphMode, x: u32, y: u32, w: u32, h: u32 };

pub const Array = struct {
    size: Size,
    pages: []Page,
    handle: ?*sdl.SDL_GPUTexture = null,
    committed: u16 = 0,
    count: u16 = 0,

    pub fn init(a: std.mem.Allocator, size: Size) !Array {
        if (size.width == 0 or size.height == 0 or size.layers == 0) return error.InvalidAtlasSize;
        return .{ .size = size, .pages = try a.alloc(Page, size.layers) };
    }

    pub fn rollback(array: *Array) void {
        array.count = array.committed;
    }

    pub fn find(array: Array, id: u16) ?u32 {
        for (array.pages[0..array.count], 0..) |page, i| {
            if (page.id == id) return @intCast(i);
        }
        return null;
    }

    pub fn validateUpload(info: api.AtlasInfo, u: api.Upload) !void {
        const bytes = @as(u64, u.w) * u.h;
        if (u.w == 0 or u.h == 0 or u.x > info.w or u.w > info.w - u.x or
            u.y > info.h or u.h > info.h - u.y or bytes != u.pixels.len)
            return error.InvalidAtlasUpload;
    }

    pub fn validatePage(array: Array, info: api.AtlasInfo) !void {
        if (info.w == 0 or info.h == 0 or info.w > array.size.width or info.h > array.size.height)
            return error.InvalidAtlasSize;
    }

    pub fn reservePage(array: *Array, info: api.AtlasInfo, id: u16) !u32 {
        try array.validatePage(info);
        const layer = array.find(id) orelse array.count;
        if (layer == array.count) {
            if (array.count == array.pages.len) return error.AtlasCapacity;
            array.pages[array.count] = .{ .id = id, .info = info };
            array.count += 1;
        } else if (!std.meta.eql(array.pages[layer].info, info)) return error.InvalidAtlasSize;
        return layer;
    }
};

test "atlas IDs retain their layer and failed frame uploads roll back" {
    var array = try Array.init(std.testing.allocator, .{ .width = 8, .height = 8, .layers = 2 });
    defer std.testing.allocator.free(array.pages);
    const info: api.AtlasInfo = .{ .w = 4, .h = 4, .mode = .bitmap };
    const first = try array.reservePage(info, 300);
    try std.testing.expectEqual(0, first);
    array.committed = array.count;
    try std.testing.expectEqual(first, try array.reservePage(info, 300));
    try std.testing.expectEqual(1, try array.reservePage(info, 92));
    array.rollback();
    try std.testing.expectEqual(null, array.find(92));
    try std.testing.expectEqual(0, array.find(300).?);
    try std.testing.expectError(error.InvalidAtlasUpload, Array.validateUpload(info, .{
        .atlas = 300,
        .x = 2,
        .y = 0,
        .w = 3,
        .h = 1,
        .pixels = &.{ 2, 3, 4 },
    }));
}
