//! The dev shell's windows: the four built-in ones (names, minimum sizes, the first-run layout) and the ones a game adds
//! with `dev.window`. The window control (`gk_ui_controls.window`) owns the behaviour and the layout file's format; this
//! file only says what the dev tools put in it. The file sits next to the overrides file and is written by `dev.zig` with
//! an atomic replace.
const std = @import("std");
const kit = @import("gk_ui_controls");
const game_window = @import("game_window.zig");

pub const file_name = "devtools-windows.json";
pub const State = kit.window.State;
pub const Rect = kit.window.Rect;

pub const Win = enum(u8) { tunables, profiler, world, console };
/// The built-in windows. A game's windows follow them in the set, in the order the game registered them.
pub const count = std.enums.values(Win).len;
/// The most windows the shell can hold: the built-in ones and the game's.
pub const max_windows = count + game_window.max_windows;
comptime {
    std.debug.assert(max_windows <= kit.window.max_windows);
}
/// The most bytes a layout file takes when written.
pub const max_write_bytes = kit.window.Set.writeBound(max_windows);
/// What the dev tools read of a layout file: a larger or truncated file fails to parse and the defaults apply.
pub const max_read_bytes = kit.window.Set.max_file_bytes;

/// Deprecated: use `max_windows`; removed in 0.3.0.
pub const max_total = max_windows;
/// Deprecated: use `max_write_bytes`; removed in 0.3.0.
pub const max_file_bytes = max_write_bytes;

/// The menu bar and the toolbar above the windows, the status bar below them: canvas pixels.
pub const strip_top: f32 = 52;
pub const strip_bottom: f32 = 22;

pub const configs = [count]kit.window.Config{
    .{ .name = "tunables", .title = "Tunables", .min_w = 260, .min_h = 160 },
    .{ .name = "profiler", .title = "Profiler", .min_w = 360, .min_h = 200 },
    .{ .name = "world", .title = "World", .min_w = 240, .min_h = 140 },
    .{ .name = "console", .title = "Console", .min_w = 320, .min_h = 130 },
};

/// A game window's smallest size: a title bar and two rows.
const game_min_w: f32 = 200;
const game_min_h: f32 = 24 + 2 * 22 + 12;
/// The grid inside a game window's body: the padding around it and the height of one row.
pub const game_pad: f32 = 6;
/// The height of one row of a game window.
pub const game_row: f32 = 22;

/// The window configuration of a game window: its name and title, and a smallest size of a title bar and two rows.
pub fn gameConfig(w: *const game_window.Window) kit.window.Config {
    return .{ .name = w.name(), .title = w.title(), .min_w = game_min_w, .min_h = game_min_h };
}

/// The area the windows live in for a canvas of this size.
pub fn bounds(w: f32, h: f32) Rect {
    return .{ .x = 0, .y = strip_top, .w = w, .h = @max(0, h - strip_top - strip_bottom) };
}

/// How far from a window's top its title bar and the row of controls under it reach, canvas pixels: the part a default
/// layout keeps uncovered (Tunables' search row, the Profiler's two button rows, the Console's filter row).
pub const header = [count]f32{ 58, 78, 50, 50 };
/// The Profiler's default height: the title bar, the ProfileView (500 px: eight call tree rows) with its padding above
/// and below, and the frame line.
pub const profiler_height: f32 = 24 + 6 + 500 + 6 + 1;
const world_height: f32 = 320;
const gap: f32 = 8;

/// The first-run stacking order, from the back: the windows opened later sit in front, as `show` puts them.
const stacking = [count]Win{ .tunables, .console, .profiler, .world };

/// The first-run layout: Tunables at the right (340 wide, the full height between the strips), the Console along the
/// bottom (35% of the height, beside Tunables when the canvas is wide enough, else under it), Profiler and World closed.
/// The Profiler opens at the left, below Tunables' search row where it reaches under Tunables, tall enough for all of its
/// content: on a short canvas it reaches over the Console. World sits past the Profiler's right edge when there is room
/// (over Tunables' body if need be, below its search row), else below the Profiler, or below the Console's filter row
/// when the room above the Console is too short. So the title bars and control rows of Profiler and World stay clear of
/// each other whichever is in front, and no window covers another's; the one exception is the Profiler over the Console's
/// title bar on a canvas too short for both. A canvas too small for that clamps the windows into the bounds.
pub fn defaults(w: f32, h: f32) [count]State {
    const b = bounds(w, h);
    const bottom = b.y + b.h;
    const tunables_w = @min(340, b.w * 0.66);
    const wide = b.w >= 900;
    const console_h = @round(b.h * 0.35);
    var list: [count]State = undefined;
    const tunables: Rect = .{ .x = b.x + b.w - tunables_w, .y = b.y, .w = tunables_w, .h = b.h };
    const console: Rect = .{ .x = b.x, .y = bottom - console_h, .w = if (wide) b.w - tunables_w else b.w, .h = console_h };
    list[@intFromEnum(Win.tunables)] = .{ .rect = tunables };
    list[@intFromEnum(Win.console)] = .{ .rect = console };

    const free_bottom = console.y - gap;
    const below_tunables = tunables.y + header[@intFromEnum(Win.tunables)] + gap;
    const profiler_w = @min(400, b.w - 2 * gap);
    const world_w = @min(360, b.w - 2 * gap);
    const px = b.x + gap;
    // A window spanning x..x+width starts under Tunables' search row if it reaches under Tunables.
    const p_top = if (px + profiler_w > tunables.x) below_tunables else b.y + gap;
    const profiler: Rect = .{ .x = px, .y = p_top, .w = profiler_w, .h = @min(profiler_height, bottom - p_top) };
    const wx = px + profiler_w + gap;
    const world: Rect = if (wx + world_w <= b.x + b.w - gap) blk: {
        const y = if (wx + world_w > tunables.x) below_tunables else b.y + gap;
        break :blk .{ .x = wx, .y = y, .w = world_w, .h = @min(world_height, free_bottom - y) };
    } else blk: {
        var y = profiler.y + profiler.h + gap;
        if (free_bottom - y < configs[@intFromEnum(Win.world)].min_h) y = console.y + header[@intFromEnum(Win.console)] + gap;
        break :blk .{ .x = px, .y = y, .w = world_w, .h = @min(world_height, bottom - y) };
    };
    list[@intFromEnum(Win.profiler)] = .{ .rect = profiler, .visible = false };
    list[@intFromEnum(Win.world)] = .{ .rect = world, .visible = false };
    for (stacking, 1..) |win, z| list[@intFromEnum(win)].z = @intCast(z);
    return list;
}

/// A game window's first-run state: closed, floating near the top left, each one a little lower and further right than
/// the one before, tall enough for all of its rows where the canvas allows.
pub fn gameDefault(w: *const game_window.Window, k: usize, canvas_w: f32, canvas_h: f32) State {
    const b = bounds(canvas_w, canvas_h);
    const step: f32 = 26 * @as(f32, @floatFromInt(k));
    const width = @min(w.width, b.w - 2 * gap);
    const want = 24 + 2 * game_pad + game_row * @as(f32, @floatFromInt(w.rows.slots.len)) + 2;
    const x = @min(b.x + gap + step, b.x + b.w - width);
    const y = @min(b.y + gap + step, b.y + @max(0, b.h - game_min_h));
    return .{ .rect = .{ .x = x, .y = y, .w = width, .h = @min(want, b.h - (y - b.y)) }, .visible = false };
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

/// Every window open through the window control (so its clamping and minimum sizes apply) at the default layout, then
/// raised in `order`; fails when a window's title bar or control row is under a window in front of it. The Profiler may
/// cover the Console's only where its full height does not fit above the Console.
fn expectHeadersClear(size: [2]f32, order: []const Win) !void {
    var set = try kit.window.Set.init(&buffer, &configs);
    set.setBounds(bounds(size[0], size[1]));
    set.resetLayout(&defaults(size[0], size[1]));
    for (set.items) |*item| item.state.visible = true;
    for (order) |win| set.show(@intFromEnum(win));
    const console = set.items[@intFromEnum(Win.console)].state.rect;
    const profiler = set.items[@intFromEnum(Win.profiler)].state.rect;
    const profiler_fits = profiler.y + profiler_height <= console.y - gap;
    for (set.items, 0..) |low, i| {
        const r = low.state.rect;
        const head: Rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = header[i] };
        for (set.items, 0..) |high, j| {
            if (j == i or high.state.z < low.state.z) continue;
            if (!profiler_fits and i == @intFromEnum(Win.console) and j == @intFromEnum(Win.profiler)) continue;
            if (overlaps(head, high.state.rect)) {
                std.debug.print("{d}x{d}: {s} covers the header of {s}\n", .{ size[0], size[1], high.name, low.name });
                return error.TestHeaderCovered;
            }
        }
    }
}

test "devtools windows defaults keep every title bar and control row clear in both raise orders of Profiler and World" {
    for ([_][2]f32{ .{ 960, 640 }, .{ 1920, 1080 }, .{ 540, 1080 }, .{ 2560, 1440 } }) |size| {
        // The first-run stacking, then World and the Profiler opened in either order.
        try expectHeadersClear(size, &.{});
        try expectHeadersClear(size, &.{ .profiler, .world });
        try expectHeadersClear(size, &.{ .world, .profiler });
    }
}

test "devtools windows default Profiler is tall enough for its content where the canvas allows" {
    for ([_][2]f32{ .{ 960, 640 }, .{ 1920, 1080 }, .{ 540, 1080 }, .{ 2560, 1440 } }) |size| {
        const p = defaults(size[0], size[1])[@intFromEnum(Win.profiler)].rect;
        try std.testing.expectEqual(profiler_height, p.h);
    }
}
