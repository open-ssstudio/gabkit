//! Tooltip placement math (TooltipClampPolicy + UiGeometryPolicy). Scalar rules the host feeds with rect numbers.
//! Float expressions keep the C# evaluation order so the pre-change goldens hold bit for bit.

const std = @import("std");

pub const Vec2 = extern struct { x: f32, y: f32 };

// ---- edge checks and sequential clamp -------------------------------------------------------------------------

/// Returns the signed distance to the left edge; positive means overflow.
pub fn leftEdgeDistance(position: f32, pivot: f32, rect_width: f32, padding: f32, multiplier: f32) f32 {
    return 0 - (position - rect_width * multiplier * pivot) + padding * multiplier;
}
pub fn rightEdgeDistance(parent_width: f32, position: f32, pivot: f32, rect_width: f32, padding: f32, multiplier: f32) f32 {
    return parent_width * multiplier - (position + rect_width * multiplier * (1 - pivot)) - padding * multiplier;
}
pub fn bottomEdgeDistance(position: f32, pivot: f32, rect_height: f32, padding: f32, multiplier: f32) f32 {
    return 0 - (position - rect_height * multiplier * pivot) + padding * multiplier;
}
pub fn topEdgeDistance(parent_height: f32, position: f32, pivot: f32, rect_height: f32, padding: f32, multiplier: f32) f32 {
    return parent_height * multiplier - (position + rect_height * multiplier * (1 - pivot)) - padding * multiplier;
}

pub fn isOverflowLeft(position: f32, pivot: f32, rect_width: f32, padding: f32, multiplier: f32) bool {
    return leftEdgeDistance(position, pivot, rect_width, padding, multiplier) > 0;
}
pub fn isOverflowRight(parent_width: f32, position: f32, pivot: f32, rect_width: f32, padding: f32, multiplier: f32) bool {
    return rightEdgeDistance(parent_width, position, pivot, rect_width, padding, multiplier) < 0;
}
pub fn isOverflowBottom(position: f32, pivot: f32, rect_height: f32, padding: f32, multiplier: f32) bool {
    return bottomEdgeDistance(position, pivot, rect_height, padding, multiplier) > 0;
}
pub fn isOverflowTop(parent_height: f32, position: f32, pivot: f32, rect_height: f32, padding: f32, multiplier: f32) bool {
    return topEdgeDistance(parent_height, position, pivot, rect_height, padding, multiplier) < 0;
}

/// Pushes the left edge in first, then the right edge (so an oversized element ends flush right).
pub fn clampWidth(parent_width: f32, element_width: f32, position_x: f32, pivot: f32, padding: f32, multiplier: f32) f32 {
    var x = position_x;
    const left = leftEdgeDistance(x, pivot, element_width, padding, multiplier);
    if (left > 0) x += left;
    const right = rightEdgeDistance(parent_width, x, pivot, element_width, padding, multiplier);
    if (right < 0) x += right;
    return x;
}

pub fn clampHeight(parent_height: f32, element_height: f32, position_y: f32, pivot: f32, padding: f32, multiplier: f32) f32 {
    var y = position_y;
    const bottom = bottomEdgeDistance(y, pivot, element_height, padding, multiplier);
    if (bottom > 0) y += bottom;
    const top = topEdgeDistance(parent_height, y, pivot, element_height, padding, multiplier);
    if (top < 0) y += top;
    return y;
}

// ---- tooltip anchor / placement --------------------------------------------------------------------------------

pub const IVec2 = extern struct { x: i32, y: i32 };

fn sign(v: f32) i32 {
    // Math.Sign throws on NaN in C#; here NaN has no direction.
    if (std.math.isNan(v)) return 0;
    return if (v > 0) 1 else if (v < 0) -1 else 0;
}

/// Direction the tooltip grows from its anchor. The y component deliberately compares against the pivot's x, as
/// TooltipSystem does.
pub fn tooltipDirection(anchor: Vec2, tooltip_pivot_x: f32) IVec2 {
    return .{ .x = sign(anchor.x - tooltip_pivot_x), .y = sign(anchor.y - tooltip_pivot_x) };
}

pub const TooltipInput = extern struct {
    anchor: Vec2,
    element_pivot: Vec2,
    element_size: Vec2,
    offset: Vec2,
    direction: IVec2,
    local_position: Vec2,
    current_size: Vec2,
};

pub const TooltipPlacement = extern struct { offset: Vec2, anchored_position: Vec2 };

pub fn tooltipPlacement(in: TooltipInput) TooltipPlacement {
    const dx: f32 = @floatFromInt(in.direction.x);
    const dy: f32 = @floatFromInt(in.direction.y);
    const ox = in.element_size.x * (in.anchor.x - in.element_pivot.x) + in.offset.x * dx;
    const oy = in.element_size.y * (in.anchor.y - in.element_pivot.y) + in.offset.y * dy;
    const ax = (in.local_position.x + ox) + in.current_size.x / 2 * dx;
    const ay = (in.local_position.y + oy) + in.current_size.y / 2 * dy;
    return .{ .offset = .{ .x = ox, .y = oy }, .anchored_position = .{ .x = ax, .y = ay } };
}

pub const FlipInput = extern struct {
    direction: IVec2,
    world_position: Vec2,
    tooltip_pivot: Vec2,
    tooltip_size: Vec2,
    parent_size: Vec2,
    padding: f32,
};

/// Flips the anchor on the single axis the tooltip grows along when it overflows. A horizontal direction blocks the
/// vertical check. The host calls this once, then re-places with `isRetry`-style no-flip.
pub fn flipAnchorIfOverflow(anchor: Vec2, in: FlipInput) Vec2 {
    var a = anchor;
    if (in.direction.x != 0) {
        if (isOverflowLeft(in.world_position.x, in.tooltip_pivot.x, in.tooltip_size.x, in.padding, 1) or
            isOverflowRight(in.parent_size.x, in.world_position.x, in.tooltip_pivot.x, in.tooltip_size.x, in.padding, 1))
            a.x = 1 - a.x;
    } else if (in.direction.y != 0) {
        if (isOverflowBottom(in.world_position.y, in.tooltip_pivot.y, in.tooltip_size.y, in.padding, 1) or
            isOverflowTop(in.parent_size.y, in.world_position.y, in.tooltip_pivot.y, in.tooltip_size.y, in.padding, 1))
            a.y = 1 - a.y;
    }
    return a;
}

pub fn addTooltipTrailingPadding(current_height: f32, state_count: i32, padding: f32) f32 {
    return current_height + padding * @as(f32, @floatFromInt(state_count - 2));
}

// ---- container / cell geometry ---------------------------------------------------------------------------------

pub fn cellPosition(row: i32, column: i32, cell_size: f32, spacing: Vec2, y_offset: f32) Vec2 {
    const r: f32 = @floatFromInt(row);
    const c: f32 = @floatFromInt(column);
    return .{ .x = cell_size * c + spacing.x * c, .y = y_offset - cell_size * r - spacing.y * r };
}

pub fn containerTotalSize(max_element: i32, cell_size: f32, cell_spacing: f32) f32 {
    const n: f32 = @floatFromInt(max_element);
    return n * cell_size + n * cell_spacing;
}

/// `total > min ? total : min`: NaN `total` returns `min`, NaN `min` returns NaN.
pub fn containerSize(max_element: i32, cell_size: f32, cell_spacing: f32, min_rect_size: f32) f32 {
    const total = containerTotalSize(max_element, cell_size, cell_spacing);
    return if (total > min_rect_size) total else min_rect_size;
}

pub fn centeredStart(max_element: i32, cell_size: f32, cell_spacing: f32) f32 {
    const total = containerTotalSize(max_element, cell_size, cell_spacing);
    return -total / 2 + cell_size / 2;
}

pub fn advanceCentered(position: f32, cell_size: f32, cell_spacing: f32) f32 {
    return position + (cell_size + cell_spacing);
}

pub fn absoluteRectSize(rect: Vec2, lossy_scale: Vec2, canvas_scale_factor: f32) Vec2 {
    return .{ .x = rect.x * lossy_scale.x / canvas_scale_factor, .y = rect.y * lossy_scale.y / canvas_scale_factor };
}

// ---- tests (goldens: presentation-pure-golden.json, ui-geometry-golden.json) ------------------------------------

fn bits(f: f32) i32 {
    return if (std.math.isNan(f)) 0x7FC00000 else @bitCast(f);
}
fn expectBits(expected: i32, actual: f32) !void {
    try std.testing.expectEqual(expected, bits(actual));
}

test "clamp golden" {
    const Case = struct { x: f32, y: f32, w: f32, h: f32, pivot: f32, pad: f32, mul: f32, ex: i32, ey: i32 };
    const cases = [_]Case{
        .{ .x = 40, .y = 30, .w = 20, .h = 15, .pivot = 0.5, .pad = 0, .mul = 1, .ex = 1109393408, .ey = 1106247680 },
        .{ .x = -8, .y = -6, .w = 30, .h = 30, .pivot = 0.5, .pad = 4, .mul = 1, .ex = 1100480512, .ey = 1100480512 },
        .{ .x = 109, .y = 84, .w = 24, .h = 24, .pivot = 0.25, .pad = 4, .mul = 1, .ex = 1117519872, .ey = 1114112000 },
        .{ .x = 50, .y = 40, .w = 160, .h = 160, .pivot = 0.5, .pad = 4, .mul = 1, .ex = 1098907648, .ey = -1065353216 },
        .{ .x = 3, .y = 2, .w = 20, .h = 20, .pivot = 0.5, .pad = 2, .mul = 1.5, .ex = 1099956224, .ey = 1099956224 },
    };
    for (cases) |c| {
        try expectBits(c.ex, clampWidth(100, c.w, c.x, c.pivot, c.pad, c.mul));
        try expectBits(c.ey, clampHeight(80, c.h, c.y, c.pivot, c.pad, c.mul));
    }
}

test "tooltip clamp (ui-geometry) golden" {
    try expectBits(1109131264, clampWidth(100, 30, -8, 0.5, 24, 1));
    try expectBits(1109131264, clampHeight(80, 30, -6, 0.5, 24, 1));
    try expectBits(1114112000, clampWidth(100, 24, 109, 0.25, 24, 1));
    try expectBits(1108869120, clampHeight(80, 24, 84, 0.25, 24, 1));
    try expectBits(-1065353216, clampWidth(100, 160, 50, 0.5, 24, 1));
    try expectBits(-1044381696, clampHeight(80, 160, 40, 0.5, 24, 1));
}

test "cell setup golden" {
    // partial-final-row: rows 3, per-row 2, 5 elements, size 40, scale .75, spacing (3,-2), yOffset 7.
    const exp = [_][2]i32{ .{ 0, 1088421888 }, .{ 1110179840, 1088421888 }, .{ 0, -1040711680 }, .{ 1110179840, -1040711680 }, .{ 0, -1031143424 } };
    var idx: usize = 0;
    var row: i32 = 0;
    while (row < 3) : (row += 1) {
        var col: i32 = 0;
        while (col < 2) : (col += 1) {
            if (row * 2 + col >= 5) break;
            const p = cellPosition(row, col, 40, .{ .x = 3, .y = -2 }, 7);
            try expectBits(exp[idx][0], p.x);
            try expectBits(exp[idx][1], p.y);
            idx += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 5), idx);
    try expectBits(1067450368, 1.0 * @as(f32, 1.25));
}

test "sizes golden" {
    try expectBits(1123024896, containerTotalSize(5, 20, 4));
    try expectBits(1123024896, containerSize(5, 20, 4, 0));
    try expectBits(0, containerTotalSize(0, 20, 4));
    try expectBits(1092616192, containerSize(0, 20, 4, 10));
    try expectBits(-1044381696, containerTotalSize(-1, 20, 4));
    try expectBits(0, containerSize(-1, 20, 4, 0));
    try expectBits(-1047527424, containerTotalSize(3, -2, -4));
    try expectBits(0, containerSize(3, -2, -4, 0));
    try expectBits(1108344832, containerTotalSize(3, 11.25, 0.75));
    try expectBits(1108344832, containerSize(3, 11.25, 0.75, 20));
    // Unity.Mathematics.math.max ordering.
    try expectBits(bits(17), containerSize(1, std.math.nan(f32), 0, 17));
    try std.testing.expect(std.math.isNan(containerSize(1, 17, 0, std.math.nan(f32))));
}

test "centered layout golden" {
    try expectBits(-1043333120, centeredStart(3, 20, 4));
    var p = centeredStart(3, 20, 4);
    try expectBits(-1043333120, p);
    p = advanceCentered(p, 20, 4);
    try expectBits(-1073741824, p);
    p = advanceCentered(p, 20, 4);
    try expectBits(1102053376, p);
    try expectBits(1092616192, centeredStart(0, 20, 4));
}

test "absolute rect size golden" {
    var s = absoluteRectSize(.{ .x = 160, .y = 90 }, .{ .x = 1.5, .y = 0.75 }, 2);
    try expectBits(1123024896, s.x);
    try expectBits(1107755008, s.y);
    s = absoluteRectSize(.{ .x = 1920, .y = 1080 }, .{ .x = 1, .y = 1 }, 1);
    try expectBits(1156579328, s.x);
    try expectBits(1149698048, s.y);
    s = absoluteRectSize(.{ .x = 5, .y = 7 }, .{ .x = 2, .y = 3 }, 0);
    try expectBits(2139095040, s.x);
    try expectBits(2139095040, s.y);
    s = absoluteRectSize(.{ .x = 5, .y = 7 }, .{ .x = -2, .y = 0.5 }, 2);
    try expectBits(-1063256064, s.x);
    try expectBits(1071644672, s.y);
}

test "tooltip placement golden" {
    // TooltipCase(name, anchorX, anchorY, tooltipPivotX, tooltipPivotY, elemPivotX, elemPivotY, elemSizeX, elemSizeY,
    //   curW, curH, offX, offY, localX=11, localY=-9). The record order differs from `Case`, so map it explicitly.
    const raw = [_][14]f32{
        .{ 1, 0.9, 0.2, 0.3, 0.25, 0.7, 12, -4, 16, 8, 10, -6, 11, -9 },
        .{ 0.5, 0.7, 0.5, 0.8, 0.1, 0.6, 5, 7, 100, 40, 13, -9, 11, -9 },
        .{ 0.5, 0.5, 0.5, 0.5, 0.5, 0.5, 0, 0, 20, 10, 4, 3, 11, -9 },
    };
    const eoff = [_][2]i32{ .{ 1100480512, -1059481190 }, .{ 1073741824, -1056650035 }, .{ 0, 0 } };
    const epos = [_][2]i32{ .{ 1108869120, -1052980019 }, .{ 1095761920, 1076677840 }, .{ 1093664768, -1055916032 } };
    const edir = [_][2]i32{ .{ 1, 1 }, .{ 0, 1 }, .{ 0, 0 } };
    for (raw, 0..) |r, i| {
        const dir = tooltipDirection(.{ .x = r[0], .y = r[1] }, r[2]);
        try std.testing.expectEqual(edir[i][0], dir.x);
        try std.testing.expectEqual(edir[i][1], dir.y);
        const pl = tooltipPlacement(.{
            .anchor = .{ .x = r[0], .y = r[1] },
            .element_pivot = .{ .x = r[4], .y = r[5] },
            .element_size = .{ .x = r[6], .y = r[7] },
            .offset = .{ .x = r[10], .y = r[11] },
            .direction = dir,
            .local_position = .{ .x = r[12], .y = r[13] },
            .current_size = .{ .x = r[8], .y = r[9] },
        });
        try expectBits(eoff[i][0], pl.offset.x);
        try expectBits(eoff[i][1], pl.offset.y);
        try expectBits(epos[i][0], pl.anchored_position.x);
        try expectBits(epos[i][1], pl.anchored_position.y);
    }
}

test "tooltip flip golden" {
    const pad: f32 = 24;
    const Case = struct { ax: f32, ay: f32, px: f32, py: f32, w: f32, h: f32, retry: bool, dir: [2]i32, overflow: [4]bool, flipped: [2]bool };
    // Fields per FlipCase: anchor, tooltipPivot (x .5, y .5), position, size, parent 100x80.
    const cases = [_]Case{
        .{ .ax = 0, .ay = 0.5, .px = 0, .py = 40, .w = 30, .h = 20, .retry = false, .dir = .{ -1, 0 }, .overflow = .{ true, false, false, false }, .flipped = .{ true, false } },
        .{ .ax = 1, .ay = 0.5, .px = 100, .py = 40, .w = 30, .h = 20, .retry = false, .dir = .{ 1, 0 }, .overflow = .{ false, true, false, false }, .flipped = .{ true, false } },
        .{ .ax = 0.5, .ay = 1, .px = 50, .py = 80, .w = 20, .h = 20, .retry = false, .dir = .{ 0, 1 }, .overflow = .{ false, false, false, true }, .flipped = .{ false, true } },
        .{ .ax = 0, .ay = 1, .px = 50, .py = 80, .w = 20, .h = 20, .retry = false, .dir = .{ -1, 1 }, .overflow = .{ false, false, false, true }, .flipped = .{ false, false } },
        .{ .ax = 0, .ay = 1, .px = 0, .py = 80, .w = 30, .h = 20, .retry = true, .dir = .{ -1, 1 }, .overflow = .{ true, false, false, true }, .flipped = .{ false, false } },
    };
    for (cases) |c| {
        const anchor: Vec2 = .{ .x = c.ax, .y = c.ay };
        const dir = tooltipDirection(anchor, 0.5);
        try std.testing.expectEqual(c.dir[0], dir.x);
        try std.testing.expectEqual(c.dir[1], dir.y);
        try std.testing.expectEqual(c.overflow[0], isOverflowLeft(c.px, 0.5, c.w, pad, 1));
        try std.testing.expectEqual(c.overflow[1], isOverflowRight(100, c.px, 0.5, c.w, pad, 1));
        try std.testing.expectEqual(c.overflow[2], isOverflowBottom(c.py, 0.5, c.h, pad, 1));
        try std.testing.expectEqual(c.overflow[3], isOverflowTop(80, c.py, 0.5, c.h, pad, 1));
        var a = anchor;
        if (!c.retry) a = flipAnchorIfOverflow(anchor, .{
            .direction = dir,
            .world_position = .{ .x = c.px, .y = c.py },
            .tooltip_pivot = .{ .x = 0.5, .y = 0.5 },
            .tooltip_size = .{ .x = c.w, .y = c.h },
            .parent_size = .{ .x = 100, .y = 80 },
            .padding = pad,
        });
        try std.testing.expectEqual(c.flipped[0], a.x != anchor.x);
        try std.testing.expectEqual(c.flipped[1], a.y != anchor.y);
    }
}

test "tooltip height golden" {
    const pad: f32 = 8;
    const Case = struct { heights: []const f32, expected: i32 };
    const cases = [_]Case{
        .{ .heights = &.{}, .expected = -1056964608 },
        .{ .heights = &.{20}, .expected = 1101004800 },
        .{ .heights = &.{ 20, 30 }, .expected = 1114112000 },
        .{ .heights = &.{ 20, 30, 40 }, .expected = 1121189888 },
        .{ .heights = &.{ 16777216, 1, -16777216 }, .expected = 1098907648 },
    };
    for (cases) |c| {
        var h: f32 = pad;
        for (c.heights) |e| h += e;
        h = addTooltipTrailingPadding(h, @intCast(c.heights.len), pad);
        try expectBits(c.expected, h);
    }
}
