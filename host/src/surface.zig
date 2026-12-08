//! Android surface scale (docs/host.md "Surface scale"): the swapchain is made smaller than the screen, and the display hardware
//! scales it up for free. The window's pixel size stays the layout unit (touch, safe area and `gk_touch` do not change); only the
//! swapchain texture is smaller, and the drawer draws the same layout into it.
//!
//! The scale is set with `Config.android.surface_scale` or `host.app.setSurfaceScale`. 1 is off, and is the default. Desktop and
//! iOS ignore it. SDL sizes its Vulkan swapchain from the window and `vkCreateSwapchainKHR` overrides `ANativeWindow_setBuffersGeometry`,
//! so the scale reaches SDL through the Vulkan patch (`GK_SetVulkanSurfaceScale`, `third_party/sdl-vulkan`).
const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("../root.zig").sdl;
const hostlog = @import("log.zig");

/// The Vulkan patch's export. Android only: iOS has no Vulkan backend, so the call is never made elsewhere.
extern fn GK_SetVulkanSurfaceScale(window: ?*sdl.SDL_Window, scale: f32) void;

/// The smallest scale: below it the picture is too soft to be useful.
pub const min_scale: f32 = 0.5;

/// Out of range values are cut to `min_scale` and 1. A NaN is 1.
pub fn clampScale(factor: f32) f32 {
    if (!(factor == factor)) return 1;
    return std.math.clamp(factor, min_scale, 1);
}

/// The swapchain size the patch makes for a window of `w` x `h` pixels: never below one pixel. The rounding is the patch's
/// (`floor(x * scale + 0.5)` in single precision), so the drawer can plan for the size before the acquire. The driver may still
/// clamp it to its own limits, so the drawer trusts the acquired size over this one.
pub fn bufferSize(w: u32, h: u32, factor: f32) [2]u32 {
    const s = clampScale(factor);
    return .{
        @max(1, @as(u32, @intFromFloat(@floor(@as(f32, @floatFromInt(w)) * s + 0.5)))),
        @max(1, @as(u32, @intFromFloat(@floor(@as(f32, @floatFromInt(h)) * s + 0.5)))),
    };
}

var scale_bits: std.atomic.Value(u32) = .init(@bitCast(@as(f32, 1)));
var window_ptr: ?*sdl.SDL_Window = null;

/// The surface scale now in force, from `min_scale` to 1. 1 means off.
pub fn scale() f32 {
    return @bitCast(scale_bits.load(.monotonic));
}

/// True on Android while the scale is below 1. The drawer then keeps the window's pixel size as the layout size and takes the
/// texture size from the swapchain.
pub fn active() bool {
    return builtin.abi.isAndroid() and scale() != 1;
}

/// The host gives its window once, so `applyScale` can recreate its swapchain.
pub fn setWindow(window: *sdl.SDL_Window) void {
    window_ptr = window;
}

/// Stores the scale (cut to its range) and gives it to the Vulkan patch: a window that has a swapchain gets a new one at the next
/// frame. Main thread. Call it before the window is claimed for the GPU, so the first swapchain is already the right size. Desktop
/// and iOS keep the value and ignore it. A game calls `host.app.setSurfaceScale`, which is this.
pub fn applyScale(value: f32) void {
    const factor = clampScale(value);
    const previous = scale();
    scale_bits.store(@bitCast(factor), .monotonic);
    if (!builtin.abi.isAndroid() or (factor == 1 and previous == 1)) return;
    GK_SetVulkanSurfaceScale(window_ptr, factor);
    hostlog.line(.info, "GabKit surface scale %.2f: the next swapchain is made at %.0f%% of the window's pixels", .{ @as(f64, factor), @as(f64, factor) * 100 });
}

/// Deprecated: use `host.app.setSurfaceScale`; removed in 0.3.0.
pub const setScale = @import("app.zig").setSurfaceScale;

test "surface scale is cut to its range and a NaN is off" {
    try std.testing.expectEqual(@as(f32, 0.8), clampScale(0.8));
    try std.testing.expectEqual(min_scale, clampScale(0.1));
    try std.testing.expectEqual(@as(f32, 1), clampScale(2));
    try std.testing.expectEqual(@as(f32, 1), clampScale(std.math.nan(f32)));
}

test "surface buffer size rounds and never reaches zero" {
    try std.testing.expectEqual([2]u32{ 576, 1280 }, bufferSize(720, 1600, 0.8));
    try std.testing.expectEqual([2]u32{ 3, 4 }, bufferSize(5, 7, 0.5));
    try std.testing.expectEqual([2]u32{ 720, 1600 }, bufferSize(720, 1600, 1));
    try std.testing.expectEqual([2]u32{ 360, 800 }, bufferSize(720, 1600, 0.1));
    try std.testing.expectEqual([2]u32{ 1, 1 }, bufferSize(1, 1, 0.5));
}

test "surface scale is inactive off Android" {
    applyScale(0.8);
    defer applyScale(1);
    try std.testing.expectEqual(@as(f32, 0.8), scale());
    try std.testing.expectEqual(builtin.abi.isAndroid(), active());
}

test "the deprecated setScale still sets the scale" {
    setScale(0.6);
    defer applyScale(1);
    try std.testing.expectEqual(@as(f32, 0.6), scale());
}
