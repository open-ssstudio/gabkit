//! Android surface scale (docs/host.md "Surface scale"): the window's buffers are made smaller than the screen, and the display
//! hardware scales them up for free. The window's pixel size stays the layout unit (touch, safe area and `gk_touch` do not
//! change); only the swapchain texture is smaller, and the drawer draws the same layout into it.
//!
//! The scale is set with `Config.android.surface_scale` or `host.app.setSurfaceScale`. 1 is off, and is the default. Desktop and
//! iOS ignore it. `ANativeWindow_setBuffersGeometry` is loaded with `dlsym` like `power.zig` does for the frame rate.
const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("../root.zig").sdl;
const hostlog = @import("log.zig");

/// The smallest scale: below it the picture is too soft to be useful.
pub const min_scale: f32 = 0.5;

/// Out of range values are cut to `min_scale` and 1. A NaN is 1.
pub fn clampScale(factor: f32) f32 {
    if (!(factor == factor)) return 1;
    return std.math.clamp(factor, min_scale, 1);
}

/// The buffer size asked for a window of `w` x `h` pixels: never below one pixel.
pub fn bufferSize(w: u32, h: u32, factor: f32) [2]u32 {
    const s = clampScale(factor);
    return .{
        @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(w)) * s)))),
        @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(h)) * s)))),
    };
}

var scale_bits: std.atomic.Value(u32) = .init(@bitCast(@as(f32, 1)));
/// Whether a size was ever asked of the window, so turning the scale off gives the window its own size back.
var applied = false;
var set_geometry: ?*const fn (?*anyopaque, i32, i32, i32) callconv(.c) i32 = null;
var resolved = false;

pub fn scale() f32 {
    return @bitCast(scale_bits.load(.monotonic));
}

/// True on Android while the scale is below 1. The drawer then keeps the window's pixel size as the layout size and takes the
/// texture size from the swapchain.
pub fn active() bool {
    return builtin.abi.isAndroid() and scale() != 1;
}

var window_ptr: ?*sdl.SDL_Window = null;

/// The host gives its window once, so `setScale` can apply a change at run time.
pub fn setWindow(window: *sdl.SDL_Window) void {
    window_ptr = window;
}

/// Stores the scale (cut to its range) and, once the window is known, sends it. Main thread. Desktop and iOS keep it and ignore it.
pub fn setScale(value: f32) void {
    set(value);
    if (window_ptr) |window| apply(window);
}

fn set(value: f32) void {
    scale_bits.store(@bitCast(clampScale(value)), .monotonic);
}

/// Asks `window` for buffers of `scale()` times its pixel size, or its own size again when the scale is 1 and one was asked
/// before. Main thread. The host calls it before the swapchain is made, after a resume (the surface is new), when the window's
/// pixel size changes and when the scale changes.
/// Logs the request; the size the swapchain really got is logged by the drawer, because some drivers ignore the request.
pub fn apply(window: *sdl.SDL_Window) void {
    if (!builtin.abi.isAndroid()) return;
    const s = scale();
    if (s == 1 and !applied) return;
    if (!resolved) {
        resolved = true;
        if (std.c.dlopen("libandroid.so", .{ .LAZY = true })) |lib| {
            if (std.c.dlsym(lib, "ANativeWindow_setBuffersGeometry")) |symbol| set_geometry = @ptrCast(@alignCast(symbol));
        }
        if (set_geometry == null) hostlog.line(.warn, "GabKit surface scale: ANativeWindow_setBuffersGeometry is missing, so the scale does nothing", .{});
    }
    const request = set_geometry orelse return;
    const native = sdl.SDL_GetPointerProperty(sdl.SDL_GetWindowProperties(window), sdl.SDL_PROP_WINDOW_ANDROID_WINDOW_POINTER, null) orelse return;
    var w: c_int = 0;
    var h: c_int = 0;
    if (!sdl.SDL_GetWindowSizeInPixels(window, &w, &h) or w <= 0 or h <= 0) return;
    // 0 x 0 gives the window its own size back; format 0 keeps the format.
    const size: [2]u32 = if (s == 1) .{ 0, 0 } else bufferSize(@intCast(w), @intCast(h), s);
    const result = request(native, @intCast(size[0]), @intCast(size[1]), 0);
    applied = s != 1;
    hostlog.line(.info, "GabKit surface scale %.2f: asked for %ux%u buffers for a %dx%d window (result %d)", .{ @as(f64, s), size[0], size[1], w, h, result });
}

test "surface scale is cut to its range and a NaN is off" {
    try std.testing.expectEqual(@as(f32, 0.8), clampScale(0.8));
    try std.testing.expectEqual(min_scale, clampScale(0.1));
    try std.testing.expectEqual(@as(f32, 1), clampScale(2));
    try std.testing.expectEqual(@as(f32, 1), clampScale(std.math.nan(f32)));
}

test "surface buffer size rounds and never reaches zero" {
    try std.testing.expectEqual([2]u32{ 576, 1280 }, bufferSize(720, 1600, 0.8));
    try std.testing.expectEqual([2]u32{ 720, 1600 }, bufferSize(720, 1600, 1));
    try std.testing.expectEqual([2]u32{ 360, 800 }, bufferSize(720, 1600, 0.1));
    try std.testing.expectEqual([2]u32{ 1, 1 }, bufferSize(1, 1, 0.5));
}

test "surface scale is inactive off Android" {
    set(0.8);
    defer set(1);
    try std.testing.expectEqual(@as(f32, 0.8), scale());
    try std.testing.expectEqual(builtin.abi.isAndroid(), active());
}
