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

export fn gk_ui_hb_malloc(size: usize) ?*anyopaque {
    record(size);
    return std.c.malloc(size);
}

export fn gk_ui_hb_calloc(count: usize, size: usize) ?*anyopaque {
    record(std.math.mul(usize, count, size) catch return null);
    return std.c.calloc(count, size);
}

export fn gk_ui_hb_realloc(ptr: ?*anyopaque, size: usize) ?*anyopaque {
    record(size);
    return std.c.realloc(ptr, size);
}

export fn gk_ui_hb_free(ptr: ?*anyopaque) void {
    std.c.free(ptr);
}
