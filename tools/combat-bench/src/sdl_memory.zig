//! Counts SDL's own allocations (SDL_malloc, SDL_calloc, SDL_realloc) so a frame can be proven free of them. It does not
//! see what a Vulkan driver allocates inside itself, only what the host and SDL's GPU backend request through SDL.
const std = @import("std");
const host = @import("gk_host");
const sdl = host.sdl;

var allocations: std.atomic.Value(usize) = .init(0);
var original_malloc: sdl.SDL_malloc_func = null;
var original_calloc: sdl.SDL_calloc_func = null;
var original_realloc: sdl.SDL_realloc_func = null;
var original_free: sdl.SDL_free_func = null;

fn malloc(size: usize) callconv(.c) ?*anyopaque {
    _ = allocations.fetchAdd(1, .monotonic);
    return original_malloc.?(size);
}

fn calloc(n: usize, size: usize) callconv(.c) ?*anyopaque {
    _ = allocations.fetchAdd(1, .monotonic);
    return original_calloc.?(n, size);
}

fn realloc(ptr: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
    _ = allocations.fetchAdd(1, .monotonic);
    return original_realloc.?(ptr, size);
}

/// Install before `SDL_Init`. Frees still go to SDL's own allocator, so blocks cross the install boundary safely.
pub fn install() !void {
    sdl.SDL_GetMemoryFunctions(&original_malloc, &original_calloc, &original_realloc, &original_free);
    if (!sdl.SDL_SetMemoryFunctions(malloc, calloc, realloc, original_free)) return error.SdlMemoryHooks;
}

pub fn calls() usize {
    return allocations.load(.monotonic);
}
