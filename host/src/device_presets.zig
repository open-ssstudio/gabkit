//! Phone presets for `--gk-device NAME[:landscape]` (docs/host.md "Fake safe area and device presets"): a window size, the
//! safe insets and gesture insets in window points, and the screen DPI of the real device, so a desktop window lays out
//! like the phone. The safe rects come from `ui_policy.safe_area.SimDevice`, the table the C# `SafeArea` used in the editor.
const std = @import("std");
const safe_area = @import("gk_ui_policy").safe_area;

pub const Preset = struct {
    name: []const u8,
    device: safe_area.SimDevice,
    /// The real portrait screen in pixels; the `SimDevice` rects are fractions of it.
    pixels: [2]u16,
    /// Real pixels per window point (the iOS scale or the Android density).
    scale: f32,
    /// Pixels per inch of one window point at this scale, in the platform's baseline (163 on iOS, 160 on Android).
    dpi_per_point: f32,
    /// Gesture insets in window points (left, top, right, bottom) in each orientation: the strips where the system
    /// claims a swipe (the iOS home indicator, Android's gesture navigation). Approximate (the iOS home indicator
    /// heights, a typical 24 dp back swipe and 32 dp bar on Android), not captured: replace them from `gk-ctl get metrics`
    /// on the phone.
    gesture_portrait: [4]f32,
    gesture_landscape: [4]f32,
};

pub const presets = [_]Preset{
    .{ .name = "iphone_x", .device = .iphone_x, .pixels = .{ 1125, 2436 }, .scale = 3, .dpi_per_point = 163, .gesture_portrait = .{ 0, 0, 0, 34 }, .gesture_landscape = .{ 0, 0, 0, 21 } },
    .{ .name = "iphone_xs_max", .device = .iphone_xs_max, .pixels = .{ 1242, 2688 }, .scale = 3, .dpi_per_point = 163, .gesture_portrait = .{ 0, 0, 0, 34 }, .gesture_landscape = .{ 0, 0, 0, 21 } },
    .{ .name = "pixel3xl_landscape_left", .device = .pixel3xl_landscape_left, .pixels = .{ 1440, 2960 }, .scale = 3.5, .dpi_per_point = 160, .gesture_portrait = .{ 24, 0, 24, 32 }, .gesture_landscape = .{ 24, 0, 24, 32 } },
    .{ .name = "pixel3xl_landscape_right", .device = .pixel3xl_landscape_right, .pixels = .{ 1440, 2960 }, .scale = 3.5, .dpi_per_point = 160, .gesture_portrait = .{ 24, 0, 24, 32 }, .gesture_landscape = .{ 24, 0, 24, 32 } },
};

/// A preset and an orientation: what `--gk-device` names.
pub const Selection = struct {
    preset: *const Preset,
    landscape: bool = false,

    /// Writes `iphone_x` or `iphone_x:landscape`.
    pub fn format(s: Selection, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(s.preset.name);
        if (s.landscape) try w.writeAll(":landscape");
    }
};

pub const Resolved = struct {
    /// Window size in points.
    window: [2]u16,
    /// Left, top, right, bottom in window points.
    safe: [4]f32,
    gesture: [4]f32,
    dpi_per_point: f32,
};

pub fn find(name: []const u8) ?*const Preset {
    for (&presets) |*p| if (std.mem.eql(u8, p.name, name)) return p;
    return null;
}

/// `NAME` or `NAME:landscape`; null for an unknown name or any other suffix.
pub fn parse(text: []const u8) ?Selection {
    const colon = std.mem.indexOfScalar(u8, text, ':');
    const name = if (colon) |c| text[0..c] else text;
    if (colon) |c| if (!std.mem.eql(u8, text[c + 1 ..], "landscape")) return null;
    return .{ .preset = find(name) orelse return null, .landscape = colon != null };
}

/// Every valid name, comma separated, for error messages.
pub const name_list = blk: {
    var s: []const u8 = "";
    for (presets, 0..) |p, i| s = s ++ (if (i == 0) "" else ", ") ++ p.name;
    break :blk s;
};

pub fn resolve(sel: Selection) Resolved {
    const p = sel.preset;
    const pw: i32 = if (sel.landscape) p.pixels[1] else p.pixels[0];
    const ph: i32 = if (sel.landscape) p.pixels[0] else p.pixels[1];
    // The sim rect is Unity's: origin bottom-left, so the bottom inset is y and the top is what is left above the rect.
    const r = safe_area.simulatedPixelRect(p.device, pw, ph);
    const w: f32 = @floatFromInt(pw);
    const h: f32 = @floatFromInt(ph);
    return .{
        .window = .{ @intFromFloat(@round(w / p.scale)), @intFromFloat(@round(h / p.scale)) },
        .safe = .{
            @max(0, r.x / p.scale),
            @max(0, (h - r.y - r.height) / p.scale),
            @max(0, (w - r.x - r.width) / p.scale),
            @max(0, r.y / p.scale),
        },
        .gesture = if (sel.landscape) p.gesture_landscape else p.gesture_portrait,
        .dpi_per_point = p.dpi_per_point,
    };
}

test "iphone_x portrait is 375x812 points with a 44 pt top and 34 pt bottom inset" {
    const r = resolve(parse("iphone_x").?);
    try std.testing.expectEqual([2]u16{ 375, 812 }, r.window);
    const want = [4]f32{ 0, 44, 0, 34 };
    for (r.safe, want) |got, expected| try std.testing.expectApproxEqAbs(expected, got, 0.01);
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 34 }, r.gesture);
}

test "iphone_x landscape swaps the window and puts the notch on the left and right" {
    const r = resolve(parse("iphone_x:landscape").?);
    try std.testing.expectEqual([2]u16{ 812, 375 }, r.window);
    const want = [4]f32{ 44, 0, 44, 21 };
    for (r.safe, want) |got, expected| try std.testing.expectApproxEqAbs(expected, got, 0.01);
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 21 }, r.gesture);
}

test "pixel3xl presets put the cutout on one side in landscape" {
    const left = resolve(parse("pixel3xl_landscape_left:landscape").?);
    const right = resolve(parse("pixel3xl_landscape_right:landscape").?);
    try std.testing.expectEqual([2]u16{ 846, 411 }, left.window);
    try std.testing.expectApproxEqAbs(@as(f32, 0), left.safe[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 48.86), left.safe[2], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 48.86), right.safe[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0), right.safe[2], 0.01);
}

test "parse accepts a name and the landscape suffix only" {
    try std.testing.expect(parse("iphone_x").?.preset == find("iphone_x").?);
    try std.testing.expect(!parse("iphone_x").?.landscape);
    try std.testing.expect(parse("iphone_xs_max:landscape").?.landscape);
    for ([_][]const u8{ "", "iphone", "iphone_x:", "iphone_x:portrait", "iphone_x:landscape:landscape", ":landscape", "IPHONE_X" }) |bad|
        try std.testing.expect(parse(bad) == null);
}

test "every preset resolves to a nonempty safe rect inside its window" {
    for (&presets) |*p| for ([_]bool{ false, true }) |landscape| {
        const r = resolve(.{ .preset = p, .landscape = landscape });
        try std.testing.expect(r.safe[0] + r.safe[2] < @as(f32, @floatFromInt(r.window[0])));
        try std.testing.expect(r.safe[1] + r.safe[3] < @as(f32, @floatFromInt(r.window[1])));
    };
}
