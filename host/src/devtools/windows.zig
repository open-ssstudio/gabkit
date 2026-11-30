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
/// What the dev tools read of a layout file: a larger or truncated file fails to parse and the defaults apply.
pub const max_read_bytes = kit.window.Set.max_file_bytes;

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

/// How far from a window's top its title bar and the row of controls under it reach, canvas pixels: the part a default
/// layout keeps uncovered (Tunables' search row, the Profiler's two button rows, the Console's filter row).
pub const header = [count]f32{ 58, 78, 24, 50 };
const gap: f32 = 8;

/// The first-run layout: Tunables at the right (340 wide, the full height between the strips), the Console along the
/// bottom (35% of the height, beside Tunables when the canvas is wide enough, else under it), Profiler and World closed.
/// Profiler and World open in the space above the Console, below Tunables' search row where they reach under it; World
/// sits beside the Profiler when both fit, else below the Profiler's button rows, offset so its own title bar is clear.
/// In the default stacking order (Tunables, Profiler, World, Console from the back) no window covers another's title
/// bar or control row; a canvas too small for that clamps the windows into the bounds.
pub fn defaults(w: f32, h: f32) [count]State {
    const b = bounds(w, h);
    const tunables_w = @min(340, b.w * 0.66);
    const wide = b.w >= 900;
    const console_h = @round(b.h * 0.35);
    var list: [count]State = undefined;
    const tunables: Rect = .{ .x = b.x + b.w - tunables_w, .y = b.y, .w = tunables_w, .h = b.h };
    const console: Rect = .{ .x = b.x, .y = b.y + b.h - console_h, .w = if (wide) b.w - tunables_w else b.w, .h = console_h };
    list[@intFromEnum(Win.tunables)] = .{ .rect = tunables };
    list[@intFromEnum(Win.console)] = .{ .rect = console };

    // Where a window spanning x..x+width starts: under Tunables' search row if it reaches under Tunables.
    const free_bottom = console.y - gap;
    const below_tunables = tunables.y + header[@intFromEnum(Win.tunables)] + gap;
    const profiler_w = @min(400, b.w - 2 * gap);
    const world_w = @min(320, b.w - 2 * gap);
    const px = b.x + gap;
    const beside = px + profiler_w + gap + world_w <= (if (wide) tunables.x else b.x + b.w) - gap;
    const span = if (beside) profiler_w + gap + world_w else profiler_w;
    const top = if (px + span > tunables.x) below_tunables else b.y + gap;
    const profiler: Rect = .{ .x = px, .y = top, .w = profiler_w, .h = @min(520, free_bottom - top) };
    const world: Rect = if (beside)
        .{ .x = px + profiler_w + gap, .y = top, .w = world_w, .h = @min(220, free_bottom - top) }
    else blk: {
        const y = top + header[@intFromEnum(Win.profiler)] + gap;
        break :blk .{ .x = px + 40, .y = y, .w = world_w, .h = @min(220, free_bottom - y) };
    };
    list[@intFromEnum(Win.profiler)] = .{ .rect = profiler, .visible = false };
    list[@intFromEnum(Win.world)] = .{ .rect = world, .visible = false };
    return list;
}

fn overlaps(a: Rect, b: Rect) bool {
    return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h;
}

test "devtools windows defaults fit a landscape and a portrait canvas without leaving it" {
    for ([_][2]f32{ .{ 960, 640 }, .{ 1920, 1080 }, .{ 540, 1080 }, .{ 2560, 1440 }, .{ 400, 300 } }) |size| {
        var set = try kit.window.Set.init(&buffer, &configs);
        set.setBounds(bounds(size[0], size[1]));
        set.resetLayout(&defaults(size[0], size[1]));
        const b = set.bounds;
        for (set.items, configs) |item, c| {
            const r = item.state.rect;
            try std.testing.expect(r.x >= b.x and r.y >= b.y);
            try std.testing.expect(r.x + r.w <= b.x + b.w + 0.01 or r.w <= c.min_w);
            try std.testing.expect(r.y + r.h <= b.y + b.h + 0.01 or r.h <= c.min_h);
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

var buffer: [count]kit.window.Window = undefined;

test "devtools windows defaults leave every title bar and control row uncovered by the windows above it" {
    for ([_][2]f32{ .{ 960, 640 }, .{ 1920, 1080 }, .{ 540, 1080 }, .{ 2560, 1440 } }) |size| {
        // Through the window control, so its clamping and minimum sizes apply, every window open, default z order.
        var set = try kit.window.Set.init(&buffer, &configs);
        set.setBounds(bounds(size[0], size[1]));
        set.resetLayout(&defaults(size[0], size[1]));
        for (set.items) |*item| item.state.visible = true;
        for (set.items, 0..) |low, i| {
            const r = low.state.rect;
            const head: Rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = header[i] };
            for (set.items, 0..) |high, j| {
                if (j == i or high.state.z < low.state.z) continue;
                if (overlaps(head, high.state.rect)) {
                    std.debug.print("{d}x{d}: {s} covers the header of {s}\n", .{ size[0], size[1], high.name, low.name });
                    return error.TestHeaderCovered;
                }
            }
        }
    }
}
