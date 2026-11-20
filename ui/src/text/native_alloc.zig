const std = @import("std");
const c = @import("text_native");

pub const Counts = struct {
    calls: usize = 0,
    bytes: usize = 0,
};

threadlocal var counts: ?Counts = null;

pub fn start() void {
    std.debug.assert(counts == null);
    counts = .{};
}

pub fn stop() Counts {
    const result = counts.?;
    counts = null;
    return result;
}

fn record(size: usize) void {
    if (counts) |*out| {
        out.calls += 1;
        out.bytes += size;
    }
}

pub const ft_memory: c.FT_MemoryRec_ = .{
    .user = null,
    .alloc = ftAlloc,
    .free = ftFree,
    .realloc = ftRealloc,
};

const header_size = 16;
const allocator = std.heap.c_allocator;

fn ftAlloc(_: c.FT_Memory, size: c_long) callconv(.c) ?*anyopaque {
    const len = std.math.cast(usize, size) orelse return null;
    const total = std.math.add(usize, len, header_size) catch return null;
    record(len);
    const block = allocator.alignedAlloc(u8, .@"16", total) catch return null;
    @as(*usize, @ptrCast(block.ptr)).* = total;
    return block.ptr + header_size;
}

fn ftBlock(ptr: *anyopaque) []align(16) u8 {
    const block: [*]align(16) u8 = @alignCast(@as([*]u8, @ptrCast(ptr)) - header_size);
    return block[0..@as(*usize, @ptrCast(block)).*];
}

fn ftFree(_: c.FT_Memory, ptr: ?*anyopaque) callconv(.c) void {
    if (ptr) |p| allocator.free(ftBlock(p));
}

fn ftRealloc(memory: c.FT_Memory, _: c_long, size: c_long, ptr: ?*anyopaque) callconv(.c) ?*anyopaque {
    const old = ptr orelse return ftAlloc(memory, size);
    const len = std.math.cast(usize, size) orelse return null;
    const total = std.math.add(usize, len, header_size) catch return null;
    record(len);
    const block = allocator.realloc(ftBlock(old), total) catch return null;
    @as(*usize, @ptrCast(block.ptr)).* = total;
    return block.ptr + header_size;
}

comptime {
    @export(&hbMalloc, .{ .name = "gk_ui_hb_malloc", .visibility = .hidden });
    @export(&hbCalloc, .{ .name = "gk_ui_hb_calloc", .visibility = .hidden });
    @export(&hbRealloc, .{ .name = "gk_ui_hb_realloc", .visibility = .hidden });
    @export(&hbFree, .{ .name = "gk_ui_hb_free", .visibility = .hidden });
}

fn hbMalloc(size: usize) callconv(.c) ?*anyopaque {
    record(size);
    return std.c.malloc(size);
}

fn hbCalloc(count: usize, size: usize) callconv(.c) ?*anyopaque {
    record(std.math.mul(usize, count, size) catch return null);
    return std.c.calloc(count, size);
}

fn hbRealloc(ptr: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
    record(size);
    return std.c.realloc(ptr, size);
}

fn hbFree(ptr: ?*anyopaque) callconv(.c) void {
    std.c.free(ptr);
}
