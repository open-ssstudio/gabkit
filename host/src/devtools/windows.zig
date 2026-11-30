//! The dev shell's four floating windows: their names, minimum sizes and the first-run layout. The window control
//! (`gk_ui_controls.window`) owns the behaviour and the layout file's format; this file only says what the dev tools put
//! in it. The file sits next to the overrides file and is written by `dev.zig` with an atomic replace.
const std = @import("std");
const kit = @import("gk_ui_controls");

pub const file_name = "devtools-windows.json";
pub const State = kit.window.State;
pub const Rect = kit.window.Rect;

pub const Win = enum(u8) { tunables, profiler, world, console };
pub const count = std.enums.values(Win).len;
pub const max_file_bytes = kit.window.Set.writeBound(count);

/// The menu bar and the toolbar above the windows, the status bar below them: canvas pixels.
pub const strip_top: f32 = 52;
pub const strip_bottom: f32 = 22;

pub const configs = [count]kit.window.Config{
    .{ .name = "tunables", .title = "Tunables", .min_w = 260, .min_h = 160 },
    .{ .name = "profiler", .title = "Profiler", .min_w = 360, .min_h = 200 },
    .{ .name = "world", .title = "World", .min_w = 240, .min_h = 120 },
    .{ .name = "console", .title = "Console", .min_w = 320, .min_h = 130 },
};

/// The area the windows live in for a canvas of this size.
pub fn bounds(w: f32, h: f32) Rect {
    return .{ .x = 0, .y = strip_top, .w = w, .h = @max(0, h - strip_top - strip_bottom) };
}

/// The first-run layout: Tunables at the right (340 wide, the full height between the strips), the Console along the
/// bottom (35% of the height, beside Tunables when the canvas is wide enough, else under it), Profiler and World
/// closed. On a narrow canvas the windows overlap; the Console is in front.
pub fn defaults(w: f32, h: f32) [count]State {
    const b = bounds(w, h);
    const tunables_w = @min(340, b.w * 0.66);
    const wide = b.w >= 900;
    const console_h = @round(b.h * 0.35);
    var list: [count]State = undefined;
    list[@intFromEnum(Win.tunables)] = .{ .rect = .{ .x = b.x + b.w - tunables_w, .y = b.y, .w = tunables_w, .h = b.h } };
    list[@intFromEnum(Win.console)] = .{ .rect = .{ .x = b.x, .y = b.y + b.h - console_h, .w = if (wide) b.w - tunables_w else b.w, .h = console_h } };
    list[@intFromEnum(Win.profiler)] = .{ .rect = .{ .x = b.x + 40, .y = b.y + 40, .w = @min(400, b.w - 80), .h = @min(520, b.h - 80) }, .visible = false };
    list[@intFromEnum(Win.world)] = .{ .rect = .{ .x = b.x + 60, .y = b.y + 60, .w = @min(320, b.w - 120), .h = @min(220, b.h - 120) }, .visible = false };
    return list;
}

test "devtools windows defaults fit a landscape and a portrait canvas without leaving it" {
    for ([_][2]f32{ .{ 960, 640 }, .{ 1920, 1080 }, .{ 540, 1080 }, .{ 400, 300 } }) |size| {
        const b = bounds(size[0], size[1]);
        for (defaults(size[0], size[1]), configs) |s, c| {
            try std.testing.expect(s.rect.x >= b.x and s.rect.y >= b.y);
            try std.testing.expect(s.rect.x + s.rect.w <= b.x + b.w + 0.01 or s.rect.w <= c.min_w);
            try std.testing.expect(s.rect.y + s.rect.h <= b.y + b.h + 0.01 or s.rect.h <= c.min_h);
        }
    }
    const wide = defaults(1920, 1080);
    const t = wide[@intFromEnum(Win.tunables)].rect;
    try std.testing.expectEqual(@as(f32, 340), t.w);
    try std.testing.expectEqual(@as(f32, 1920), t.x + t.w);
    const c = wide[@intFromEnum(Win.console)].rect;
    try std.testing.expectEqual(t.x, c.x + c.w);
    try std.testing.expect(!wide[@intFromEnum(Win.profiler)].visible and !wide[@intFromEnum(Win.world)].visible);
}
