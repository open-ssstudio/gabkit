//! Safe-area normalisation and the simulated device table (SafeAreaPolicy). The host reads the platform safe rect
//! (or asks for a simulated one) and applies the returned anchors.

const std = @import("std");

pub const Rect = extern struct { x: f32, y: f32, width: f32, height: f32 };

pub const SimDevice = enum(u8) {
    none = 0,
    iphone_x = 1,
    iphone_xs_max = 2,
    pixel3xl_landscape_left = 3,
    pixel3xl_landscape_right = 4,
    _,
};

/// Normalised (0..1) simulated safe rect. `.none` and unknown devices return the full-screen pixel rect
/// (`0, 0, screen_width, screen_height`), which the caller's later scaling then treats as in the C# fallback.
pub fn simulationRect(device: SimDevice, portrait: bool, screen_width: i32, screen_height: i32) Rect {
    var r: Rect = .{ .x = 0, .y = 0, .width = @floatFromInt(screen_width), .height = @floatFromInt(screen_height) };
    switch (device) {
        .iphone_x => if (portrait) {
            r = .{ .x = 0, .y = 102.0 / 2436.0, .width = 1, .height = 2202.0 / 2436.0 };
        } else {
            r = .{ .x = 132.0 / 2436.0, .y = 63.0 / 1125.0, .width = 2172.0 / 2436.0, .height = 1062.0 / 1125.0 };
        },
        .iphone_xs_max => if (portrait) {
            r = .{ .x = 0, .y = 102.0 / 2688.0, .width = 1, .height = 2454.0 / 2688.0 };
        } else {
            r = .{ .x = 132.0 / 2688.0, .y = 63.0 / 1242.0, .width = 2424.0 / 2688.0, .height = 1179.0 / 1242.0 };
        },
        .pixel3xl_landscape_left => if (portrait) {
            r = .{ .x = 0, .y = 0, .width = 1, .height = 2789.0 / 2960.0 };
        } else {
            r = .{ .x = 0, .y = 0, .width = 2789.0 / 2960.0, .height = 1 };
        },
        .pixel3xl_landscape_right => if (portrait) {
            r = .{ .x = 0, .y = 0, .width = 1, .height = 2789.0 / 2960.0 };
        } else {
            r = .{ .x = 171.0 / 2960.0, .y = 0, .width = 2789.0 / 2960.0, .height = 1 };
        },
        else => {},
    }
    return r;
}

pub const Anchors = extern struct { min_x: f32, min_y: f32, max_x: f32, max_y: f32 };

pub const Normalized = struct {
    /// The rect after the axis overrides (what the C# logging prints).
    rect: Rect,
    anchors: Anchors,
    /// False when the screen is empty or an anchor is negative/NaN: the host must leave the panel untouched.
    apply: bool,
};

/// Axis overrides first (a non-conforming axis spans the whole screen), then pixel rect -> anchors.
pub fn normalizeAnchors(rect: Rect, screen_width: i32, screen_height: i32, conform_x: bool, conform_y: bool) Normalized {
    var r = rect;
    const sw: f32 = @floatFromInt(screen_width);
    const sh: f32 = @floatFromInt(screen_height);
    if (!conform_x) {
        r.x = 0;
        r.width = sw;
    }
    if (!conform_y) {
        r.y = 0;
        r.height = sh;
    }
    var a: Anchors = .{ .min_x = 0, .min_y = 0, .max_x = 0, .max_y = 0 };
    if (screen_width > 0 and screen_height > 0) {
        a.min_x = r.x / sw;
        a.min_y = r.y / sh;
        a.max_x = (r.x + r.width) / sw;
        a.max_y = (r.y + r.height) / sh;
        const ok = a.min_x >= 0 and a.min_y >= 0 and a.max_x >= 0 and a.max_y >= 0;
        return .{ .rect = r, .anchors = a, .apply = ok };
    }
    return .{ .rect = r, .anchors = a, .apply = false };
}

/// Pixel-space simulated safe rect for a screen (what `SafeArea.GetSafeArea` builds in the editor).
pub fn simulatedPixelRect(device: SimDevice, screen_width: i32, screen_height: i32) Rect {
    const sw: f32 = @floatFromInt(screen_width);
    const sh: f32 = @floatFromInt(screen_height);
    const n = simulationRect(device, screen_height > screen_width, screen_width, screen_height);
    return .{ .x = sw * n.x, .y = sh * n.y, .width = sw * n.width, .height = sh * n.height };
}

fn bits(f: f32) i32 {
    return if (std.math.isNan(f)) 0x7FC00000 else @bitCast(f);
}

const Golden = struct {
    w: i32,
    h: i32,
    rect: Rect,
    cx: bool,
    cy: bool,
    applied: bool,
    anchors: [4]i32,
    out: [4]i32,
};

fn check(g: Golden) !void {
    const n = normalizeAnchors(g.rect, g.w, g.h, g.cx, g.cy);
    try std.testing.expectEqual(g.applied, n.apply);
    const a: [4]i32 = if (n.apply)
        .{ bits(n.anchors.min_x), bits(n.anchors.min_y), bits(n.anchors.max_x), bits(n.anchors.max_y) }
    else
        .{ 0, 0, 0, 0 };
    try std.testing.expectEqual(g.anchors, a);
    try std.testing.expectEqual(g.out, [4]i32{ bits(n.rect.x), bits(n.rect.y), bits(n.rect.width), bits(n.rect.height) });
}

// Golden: presentation-pure-golden.json `safeArea` (raw cases).
test "raw anchors golden" {
    const r: Rect = .{ .x = 50, .y = 100, .width = 900, .height = 1800 };
    try check(.{ .w = 1000, .h = 2000, .rect = r, .cx = true, .cy = true, .applied = true, .anchors = .{ 1028443341, 1028443341, 1064514355, 1064514355 }, .out = .{ 1112014848, 1120403456, 1147207680, 1155596288 } });
    try check(.{ .w = 1000, .h = 2000, .rect = r, .cx = false, .cy = true, .applied = true, .anchors = .{ 0, 1028443341, 1065353216, 1064514355 }, .out = .{ 0, 1120403456, 1148846080, 1155596288 } });
    try check(.{ .w = 1000, .h = 2000, .rect = r, .cx = true, .cy = false, .applied = true, .anchors = .{ 1028443341, 0, 1064514355, 1065353216 }, .out = .{ 1112014848, 0, 1147207680, 1157234688 } });
    try check(.{ .w = 1000, .h = 2000, .rect = r, .cx = false, .cy = false, .applied = true, .anchors = .{ 0, 0, 1065353216, 1065353216 }, .out = .{ 0, 0, 1148846080, 1157234688 } });
    try check(.{ .w = 0, .h = 0, .rect = .{ .x = 0, .y = 0, .width = 1, .height = 1 }, .cx = true, .cy = true, .applied = false, .anchors = .{ 0, 0, 0, 0 }, .out = .{ 0, 0, 1065353216, 1065353216 } });
    try check(.{ .w = 100, .h = 100, .rect = .{ .x = -1, .y = 0, .width = 80, .height = 90 }, .cx = true, .cy = true, .applied = false, .anchors = .{ 0, 0, 0, 0 }, .out = .{ -1082130432, 0, 1117782016, 1119092736 } });
    try check(.{ .w = 100, .h = 100, .rect = .{ .x = std.math.nan(f32), .y = 0, .width = 80, .height = 90 }, .cx = true, .cy = true, .applied = false, .anchors = .{ 0, 0, 0, 0 }, .out = .{ 2143289344, 0, 1117782016, 1119092736 } });
}

test "simulated devices golden" {
    const Dev = struct { name: []const u8, w: i32, h: i32, dev: SimDevice, anchors: [4]i32, out: [4]i32 };
    const devs = [_]Dev{
        .{ .name = "iPhoneX-portrait", .w = 1125, .h = 2436, .dev = .iphone_x, .anchors = .{ 0, 1026261476, 1065353216, 1064444106 }, .out = .{ 0, 1120665600, 1150066688, 1158258688 } },
        .{ .name = "iPhoneX-landscape", .w = 2436, .h = 1125, .dev = .iphone_x, .anchors = .{ 1029567332, 1030053954, 1064444106, 1065353216 }, .out = .{ 1124335616, 1115422721, 1158135808, 1149550592 } },
        .{ .name = "iPhoneXsMax-portrait", .w = 1242, .h = 2688, .dev = .iphone_xs_max, .anchors = .{ 0, 1025207735, 1065353216, 1064529335 }, .out = .{ 0, 1120665600, 1151025152, 1159290880 } },
        .{ .name = "iPhoneXsMax-landscape", .w = 2688, .h = 1242, .dev = .iphone_xs_max, .anchors = .{ 1028203666, 1028637859, 1064529335, 1065353216 }, .out = .{ 1124335616, 1115422720, 1159168000, 1150509056 } },
        .{ .name = "Pixel3XL-LSL-portrait", .w = 1440, .h = 2960, .dev = .pixel3xl_landscape_left, .anchors = .{ 0, 0, 1065353216, 1064383992 }, .out = .{ 0, 0, 1152647168, 1160663040 } },
        .{ .name = "Pixel3XL-LSL-landscape", .w = 2960, .h = 1440, .dev = .pixel3xl_landscape_left, .anchors = .{ 0, 0, 1064383992, 1065353216 }, .out = .{ 0, 0, 1160663040, 1152647168 } },
        .{ .name = "Pixel3XL-LSR-portrait", .w = 1440, .h = 2960, .dev = .pixel3xl_landscape_right, .anchors = .{ 0, 0, 1065353216, 1064383992 }, .out = .{ 0, 0, 1152647168, 1160663040 } },
        .{ .name = "Pixel3XL-LSR-landscape", .w = 2960, .h = 1440, .dev = .pixel3xl_landscape_right, .anchors = .{ 1030529157, 0, 1065353216, 1065353216 }, .out = .{ 1126891520, 0, 1160663040, 1152647168 } },
    };
    for (devs) |d| {
        const px = simulatedPixelRect(d.dev, d.w, d.h);
        try check(.{ .w = d.w, .h = d.h, .rect = px, .cx = true, .cy = true, .applied = true, .anchors = d.anchors, .out = d.out });
    }
}

test "unknown device falls back to the pixel rect" {
    const r = simulationRect(.none, true, 1080, 1920);
    try std.testing.expectEqual(@as(f32, 1080), r.width);
    try std.testing.expectEqual(@as(f32, 1920), r.height);
}

test "conform switches span the whole axis" {
    const n = normalizeAnchors(.{ .x = 69.1, .y = 16.2, .width = 500, .height = 40 }, 691, 81, false, true);
    try std.testing.expectEqual(@as(f32, 0), n.rect.x);
    try std.testing.expectEqual(@as(f32, 691), n.rect.width);
    try std.testing.expectEqual(@as(f32, 0), n.anchors.min_x);
    try std.testing.expectEqual(@as(f32, 1), n.anchors.max_x);
    try std.testing.expect(n.apply);
}
