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

    pub fn reservePage(array: *Array, info: api.AtlasInfo, id: u16) !u32 {
        if (info.w == 0 or info.h == 0 or info.w > array.size.width or info.h > array.size.height)
            return error.InvalidAtlasSize;
        const layer = array.find(id) orelse array.count;
        if (layer == array.count) {
            if (array.count == array.pages.len) return error.AtlasCapacity;
            array.pages[array.count] = .{ .id = id, .info = info };
            array.count += 1;
        } else if (!std.meta.eql(array.pages[layer].info, info)) return error.InvalidAtlasSize;
        return layer;
    }

    pub fn stage(array: *Array, info: api.AtlasInfo, u: api.Upload, memory: []u8, cursor: *usize) !Region {
        try validateUpload(info, u);
        const offset = std.mem.alignForward(usize, cursor.*, 4);
        if (offset > memory.len or u.pixels.len > memory.len - offset) return error.UploadCapacity;
        const layer = try array.reservePage(info, u.atlas);
        @memcpy(memory[offset..][0..u.pixels.len], u.pixels);
        cursor.* = offset + u.pixels.len;
        return .{ .offset = @intCast(offset), .layer = layer, .mode = info.mode, .x = u.x, .y = u.y, .w = u.w, .h = u.h };
    }
};

test "atlas IDs retain their layer and failed frame uploads roll back" {
    var counts = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const a = counts.allocator();
    var array = try Array.init(a, .{ .width = 8, .height = 8, .layers = 2 });
    defer a.free(array.pages);
    const before = counts.allocated_bytes;
    const info: api.AtlasInfo = .{ .w = 4, .h = 4, .mode = .bitmap };
    var u: api.Upload = .{ .atlas = 300, .x = 0, .y = 0, .w = 3, .h = 1, .pixels = &.{ 2, 3, 4 } };
    var memory: [16]u8 = @splat(0);
    var cursor: usize = 0;
    const first = try array.stage(info, u, &memory, &cursor);
    try std.testing.expectEqual(0, first.layer);
    array.committed = array.count;
    u.x = 1;
    const second = try array.stage(info, u, &memory, &cursor);
    try std.testing.expectEqual(4, second.offset);
    try std.testing.expectEqual(first.layer, second.layer);
    u.atlas = 92;
    try std.testing.expectEqual(1, (try array.stage(info, u, &memory, &cursor)).layer);
    array.rollback();
    try std.testing.expectEqual(null, array.find(92));
    try std.testing.expectEqual(0, array.find(300).?);
    u.x = 2;
    try std.testing.expectError(error.InvalidAtlasUpload, array.stage(info, u, &memory, &cursor));
    try std.testing.expectEqualSlices(u8, &.{ 2, 3, 4, 0, 2, 3, 4 }, memory[0..7]);
    try std.testing.expectEqual(before, counts.allocated_bytes);
}
