//! Card hand layout math (CardHand/Layout): resting poses for the fan and the centred row, plus hover hit-testing.
//! Pure functions over caller-provided buffers. GabCore caches frames per count; here a frame is cheap enough to
//! recompute, and the hit tests only evaluate the two poses they need.

const std = @import("std");
const math = std.math;
const motion = @import("motion.zig");
const layout = @import("layout.zig");

pub const Vec3 = motion.Vec3;
pub const Vec2 = layout.Vec2;

/// Planar pose: layout-space position (z is sort depth), signed degrees about +Z, per-axis scale.
pub const CardPose = extern struct {
    position: Vec3,
    angle_degrees: f32,
    scale: Vec3,

    pub const identity: CardPose = .{ .position = .{ .x = 0, .y = 0, .z = 0 }, .angle_degrees = 0, .scale = .{ .x = 1, .y = 1, .z = 1 } };

    /// Eased step from `a` toward `b` at independent rates. z snaps to the target: it encodes sort order.
    pub fn lerp(a: CardPose, b: CardPose, pos_t: f32, rot_t: f32, scale_t: f32) CardPose {
        var pos = lerp3(a.position, b.position, pos_t);
        pos.z = b.position.z;
        return .{
            .position = pos,
            .angle_degrees = slerpDegrees(a.angle_degrees, b.angle_degrees, rot_t),
            .scale = lerp3(a.scale, b.scale, scale_t),
        };
    }
};

fn clamp01(v: f32) f32 {
    return if (v < 0) 0 else if (v > 1) 1 else v;
}

fn lerp3(a: Vec3, b: Vec3, t: f32) Vec3 {
    const c = clamp01(t);
    return .{ .x = a.x + (b.x - a.x) * c, .y = a.y + (b.y - a.y) * c, .z = a.z + (b.z - a.z) * c };
}

/// Unit-complex slerp on half-angles: shortest planar path, nlerp above dot 0.95 (Unity's native behaviour).
fn slerpDegrees(a: f32, b: f32, t_in: f32) f32 {
    const t = clamp01(t_in);
    const radians: f32 = @as(f32, @floatCast(math.pi)) / 360.0;
    const az: f32 = @floatCast(@sin(@as(f64, a * radians)));
    const aw: f32 = @floatCast(@cos(@as(f64, a * radians)));
    var bz: f32 = @floatCast(@sin(@as(f64, b * radians)));
    var bw: f32 = @floatCast(@cos(@as(f64, b * radians)));
    var dot = az * bz + aw * bw;
    if (dot < 0) {
        bz = -bz;
        bw = -bw;
        dot = -dot;
    }
    var x: f32 = undefined;
    var y: f32 = undefined;
    if (dot >= 0.95) {
        x = 1 - t;
        y = t;
    } else {
        const theta: f32 = @floatCast(math.acos(@as(f64, dot)));
        const inverse: f32 = 1.0 / @as(f32, @floatCast(@sin(@as(f64, theta))));
        x = @floatCast(@sin(@as(f64, (1 - t) * theta)));
        x *= inverse;
        y = @floatCast(@sin(@as(f64, t * theta)));
        y *= inverse;
    }
    return @as(f32, @floatCast(math.atan2(@as(f64, az * x + bz * y), @as(f64, aw * x + bw * y)))) / radians;
}

pub const Settings = extern struct {
    min_width_multiplier: f32 = 0.15,
    width_delta_per_step: f32 = 0.06,
    max_width_multiplier: f32 = 1,
    max_control_point_height: f32 = 1.2,
    control_point_height_delta_per_step: f32 = 0.18,
    angle_delta_per_step: f32 = 6,
    range_x: f32 = 0,
    range_y: f32 = 1,
    depth_per_card: f32 = -0.00001,
    hover_scale: f32 = 1.65,
    switch_hysteresis: f32 = 0.5,
    low_padding: f32 = 0.8,
    hover_low_padding: f32 = 0,
    adjacent_push_force: f32 = 0.6,
    row_spacing: f32 = 3.6,
    row_y_offset: f32 = 4,
    row_scale: f32 = 1.65,

    /// Neighbour-push falloff by distance; indices beyond the table apply no push.
    pub const push_falloff = [_]f32{ 1, 0.6, 0.25, 0.125 };
};

pub const Surface = extern struct {
    anchor_origin: Vec3,
    half_width_budget: f32,
    card_half_width: f32,
    card_half_height: f32,
};

// ---- bezier -----------------------------------------------------------------------------------------------------

fn add(a: Vec3, b: Vec3) Vec3 {
    return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z };
}
fn sub(a: Vec3, b: Vec3) Vec3 {
    return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z };
}
fn mul(a: Vec3, s: f32) Vec3 {
    return .{ .x = a.x * s, .y = a.y * s, .z = a.z * s };
}

pub fn quadratic(start: Vec3, end: Vec3, control: Vec3, t: f32) Vec3 {
    const u = 1 - t;
    // (u*u)*start + ((2*u)*t)*control + (t*t)*end, left to right as in C#.
    return add(add(mul(start, u * u), mul(control, 2 * u * t)), mul(end, t * t));
}

/// Linear below 4 cards, quadratic Bezier otherwise.
pub fn positionAt(start: Vec3, end: Vec3, control: Vec3, count: usize, t: f32) Vec3 {
    if (count < 4) return add(start, mul(sub(end, start), t));
    return quadratic(start, end, control, t);
}

pub const AngleStepResult = struct { start_angle: f32, step: f32 };

pub fn angleStep(count: usize, angle_step: f32, folding: f32) AngleStepResult {
    if (count < 4) return .{ .start_angle = 0, .step = 0 };
    const total = @as(f32, @floatFromInt(count - 1)) * angle_step * folding;
    return .{ .start_angle = -total / 2, .step = angle_step };
}

// ---- fan ----------------------------------------------------------------------------------------------------------

const Fan = struct {
    start: Vec3,
    end: Vec3,
    control: Vec3,
    angles: AngleStepResult,
};

fn fanSetup(count: usize, m: Surface, s: Settings) Fan {
    const position = m.anchor_origin;
    const n: f32 = @floatFromInt(count);
    const nm1: f32 = @floatFromInt(count - 1);
    const min_width_mul = @min(0.45, s.min_width_multiplier * nm1);
    const full_width_budget = m.half_width_budget * 2;
    const width_needed = (m.card_half_width * 2) * nm1;
    const width_available = full_width_budget * @min(min_width_mul + s.width_delta_per_step * n, 1) * s.max_width_multiplier;
    const max_width = @min(width_needed, width_available);

    const padding_x = @min(0.5, s.range_x);
    const padding_y = @min(0.5, 1 - s.range_y);
    const start_p = add(position, mul(.{ .x = -1, .y = 0, .z = 0 }, max_width * (0.5 - padding_x)));
    const end_p = add(position, mul(.{ .x = 1, .y = 0, .z = 0 }, max_width * (0.5 - padding_y)));

    var control_h = @min(s.max_control_point_height, n * s.control_point_height_delta_per_step);
    var d_angle = s.angle_delta_per_step;
    if (width_needed < width_available) {
        control_h = 0;
        d_angle = 0;
    }

    const fold = s.range_y - s.range_x;
    const mid: Vec3 = .{ .x = (start_p.x + end_p.x) / 2, .y = (start_p.y + end_p.y) / 2, .z = (start_p.z + end_p.z) / 2 };
    const control = add(mid, mul(.{ .x = 0, .y = 1, .z = 0 }, control_h * fold));
    return .{ .start = start_p, .end = end_p, .control = control, .angles = angleStep(count, d_angle, fold) };
}

fn fanPosition(f: Fan, count: usize, i: usize) Vec3 {
    const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(count - 1));
    return positionAt(f.start, f.end, f.control, count, t);
}

/// Writes the resting fan poses for `count` cards into `out[0..count]` (`out.len >= count`).
pub fn buildFan(out: []CardPose, count: usize, m: Surface, s: Settings) void {
    std.debug.assert(out.len >= count);
    if (count == 0) return;
    const one: Vec3 = .{ .x = 1, .y = 1, .z = 1 };
    if (count == 1) {
        out[0] = .{ .position = m.anchor_origin, .angle_degrees = 0, .scale = one };
        return;
    }
    const f = fanSetup(count, m, s);
    var angle = f.angles.start_angle;
    for (0..count) |i| {
        var p = fanPosition(f, count, i);
        p.z = @as(f32, @floatFromInt(i)) * s.depth_per_card;
        out[i] = .{ .position = p, .angle_degrees = -angle, .scale = one };
        angle += f.angles.step;
    }
}

fn approximately(a: f32, b: f32) bool {
    return @abs(b - a) < @max(0.000001 * @max(@abs(a), @abs(b)), math.floatTrueMin(f32) * 8);
}

fn floorToInt(v: f32) i32 {
    if (math.isNan(v)) return 0;
    const f = @floor(v);
    if (f >= 2147483648.0) return math.maxInt(i32);
    if (f <= -2147483648.0) return math.minInt(i32);
    return @intFromFloat(f);
}

/// Hover hit-test: layout-space point to card index, or -1 for none. Can return negative indices left of the
/// fan (no clamping), like the original.
pub fn fanPositionToIndex(point: Vec2, count: usize, m: Surface, s: Settings) i32 {
    if (count == 0) return -1;
    const card_half_width = m.card_half_width;
    const offset_y = point.y - m.anchor_origin.y;
    if (@abs(offset_y) > m.card_half_height) return -1;

    const pos_x = point.x;
    if (count == 1) return if (@abs(pos_x - m.anchor_origin.x) > card_half_width * 1.3) -1 else 0;

    const f = fanSetup(count, m, s);
    var start_px = fanPosition(f, count, 0).x;
    const space = fanPosition(f, count, 1).x - start_px;
    if (approximately(space, 0)) return 0;
    start_px -= card_half_width;

    const end_p = start_px + @as(f32, @floatFromInt(count)) * space;
    if (pos_x >= end_p) {
        const padding = pos_x - end_p;
        return if (padding <= card_half_width) @intCast(count - 1) else -1;
    }
    return floorToInt((pos_x - start_px) / space);
}

pub const Switch = union(enum) {
    /// Keep the current selection (inside the hysteresis band or still on the same card).
    keep,
    /// Switch to this index (-1 means no card).
    index: i32,
};

/// Hysteretic hit-test used while a card is already selected.
pub fn fanTrySwitchIndex(point: Vec2, count: usize, m: Surface, s: Settings, last_switch_x: f32) Switch {
    if (count == 0) return .{ .index = -1 };
    const hover_scale = s.hover_scale;
    const card_half_width = m.card_half_width;
    const card_height = m.card_half_height * hover_scale * 1.5;

    const offset_y = point.y - m.anchor_origin.y;
    if (@abs(offset_y) > card_height + 0.5) return .{ .index = -1 };

    const pos_x = point.x;
    if (count == 1) {
        const single: i32 = if (@abs(pos_x - m.anchor_origin.x) > card_half_width * hover_scale) -1 else 0;
        return if (single > -1) .keep else .{ .index = -1 };
    }

    if (@abs(point.x - last_switch_x) < s.switch_hysteresis) return .keep;

    const f = fanSetup(count, m, s);
    var start_px = fanPosition(f, count, 0).x;
    const space = fanPosition(f, count, 1).x - start_px;
    if (approximately(space, 0)) return .{ .index = 0 };
    start_px -= card_half_width;

    const end_p = start_px + @as(f32, @floatFromInt(count)) * space;
    if (pos_x >= end_p) {
        const padding = pos_x - end_p;
        const hw = card_half_width * hover_scale;
        return .{ .index = if (padding <= hw / 2 / 0.85) @intCast(count - 1) else -1 };
    }
    if (pos_x - start_px < 0) start_px -= (card_half_width * hover_scale * 0.85) / 2;
    return .{ .index = floorToInt((pos_x - start_px) / space) };
}

// ---- row ----------------------------------------------------------------------------------------------------------

/// Writes the flat centred row poses into `out[0..count]` (`out.len >= count`).
pub fn buildRow(out: []CardPose, count: usize, m: Surface, s: Settings) void {
    std.debug.assert(out.len >= count);
    const center_x = m.anchor_origin.x;
    const y = m.anchor_origin.y + s.row_y_offset;
    const half: f32 = @as(f32, @floatFromInt(@as(isize, @intCast(count)) - 1)) / 2;
    for (0..count) |i| {
        const fi: f32 = @floatFromInt(i);
        out[i] = .{
            .position = .{ .x = center_x + (fi - half) * s.row_spacing, .y = y, .z = fi * s.depth_per_card },
            .angle_degrees = 0,
            .scale = .{ .x = s.row_scale, .y = s.row_scale, .z = s.row_scale },
        };
    }
}

pub fn rowPositionToIndex(point: Vec2, count: usize, m: Surface, s: Settings) i32 {
    if (count == 0) return -1;
    const y = m.anchor_origin.y + s.row_y_offset;
    const half_height = m.card_half_height * s.row_scale;
    if (@abs(point.y - y) > half_height) return -1;

    const spacing = s.row_spacing;
    if (approximately(spacing, 0)) return -1;
    const n1: f32 = @floatFromInt(count - 1);
    const start_x = m.anchor_origin.x - n1 / 2 * spacing - spacing / 2;
    const index = floorToInt((point.x - start_x) / spacing);
    return if (index < 0 or index >= count) -1 else index;
}

// ---- tests (goldens: CardHand.Tests/golden.json scenarios 0-4 and 6) ---------------------------------------------

const testing = std.testing;
const test_surface: Surface = .{ .anchor_origin = .{ .x = 1, .y = 2, .z = 0 }, .half_width_budget = 2, .card_half_width = 0.5, .card_half_height = 0.75 };
const Row7 = [7]f32; // x, y, z, angle, sx, sy, sz

fn expectPose(e: Row7, p: CardPose) !void {
    const tol = 1e-4;
    try testing.expectApproxEqAbs(e[0], p.position.x, tol);
    try testing.expectApproxEqAbs(e[1], p.position.y, tol);
    try testing.expectApproxEqAbs(e[2], p.position.z, tol);
    // +-180 are the same rotation; the golden's sign at the exact antipode depends on rounding noise.
    const da = @abs(e[3] - p.angle_degrees);
    try testing.expect(da <= tol or @abs(da - 360) <= tol);
    try testing.expectApproxEqAbs(e[4], p.scale.x, tol);
    try testing.expectApproxEqAbs(e[5], p.scale.y, tol);
    try testing.expectApproxEqAbs(e[6], p.scale.z, tol);
}

const Scenario = struct {
    count: usize,
    fan: []const Row7,
    row: []const Row7,
    hit: [4]i32,
    /// null = keep.
    switching: ?i32,
};

const scenarios = [_]Scenario{
    .{ .count = 0, .fan = &.{}, .row = &.{}, .hit = .{ -1, -1, -1, -1 }, .switching = -1 },
    .{
        .count = 1,
        .fan = &.{.{ 1, 2, 0, 0, 1, 1, 1 }},
        .row = &.{.{ 1, 6, 0, 0, 1.65, 1.65, 1.65 }},
        .hit = .{ -1, 0, -1, -1 },
        .switching = null,
    },
    .{
        .count = 3,
        .fan = &.{ .{ 0.03999996, 2, 0, 0, 1, 1, 1 }, .{ 1, 2, -1e-05, 0, 1, 1, 1 }, .{ 1.96, 2, -2e-05, 0, 1, 1, 1 } },
        .row = &.{ .{ -2.6, 6, 0, 0, 1.65, 1.65, 1.65 }, .{ 1, 6, -1e-05, 0, 1.65, 1.65, 1.65 }, .{ 4.6, 6, -2e-05, 0, 1.65, 1.65, 1.65 } },
        .hit = .{ -2, 1, -1, -1 },
        .switching = null,
    },
    .{
        .count = 5,
        .fan = &.{
            .{ -0.5, 2, 0, 12, 1, 1, 1 },
            .{ 0.25, 2.3375, -1e-05, 6, 1, 1, 1 },
            .{ 1, 2.45, -2e-05, 0, 1, 1, 1 },
            .{ 1.75, 2.3375, -3e-05, -6, 1, 1, 1 },
            .{ 2.5, 2, -4e-05, -12, 1, 1, 1 },
        },
        .row = &.{
            .{ -6.2, 6, 0, 0, 1.65, 1.65, 1.65 },
            .{ -2.6, 6, -1e-05, 0, 1.65, 1.65, 1.65 },
            .{ 1, 6, -2e-05, 0, 1.65, 1.65, 1.65 },
            .{ 4.6, 6, -3e-05, 0, 1.65, 1.65, 1.65 },
            .{ 8.2, 6, -4e-05, 0, 1.65, 1.65, 1.65 },
        },
        .hit = .{ -2, 2, -1, -1 },
        .switching = null,
    },
    .{
        .count = 12,
        .fan = &.{
            .{ -1, 2, 0, 33, 1, 1, 1 },
            .{ -0.6363636, 2.1983469, -1e-05, 27, 1, 1, 1 },
            .{ -0.27272725, 2.3570247, -2e-05, 21, 1, 1, 1 },
            .{ 0.09090909, 2.4760332, -3e-05, 15, 1, 1, 1 },
            .{ 0.4545455, 2.5553718, -4e-05, 9, 1, 1, 1 },
            .{ 0.8181819, 2.5950413, -5e-05, 3, 1, 1, 1 },
            .{ 1.1818182, 2.5950413, -6e-05, -3, 1, 1, 1 },
            .{ 1.5454545, 2.5553718, -6.9999995e-05, -9, 1, 1, 1 },
            .{ 1.909091, 2.4760332, -8e-05, -15, 1, 1, 1 },
            .{ 2.2727275, 2.3570247, -9e-05, -21, 1, 1, 1 },
            .{ 2.636364, 2.198347, -0.0001, -27, 1, 1, 1 },
            .{ 3, 2, -0.00010999999, -33, 1, 1, 1 },
        },
        .row = &.{
            .{ -18.8, 6, 0, 0, 1.65, 1.65, 1.65 },
            .{ -15.199999, 6, -1e-05, 0, 1.65, 1.65, 1.65 },
            .{ -11.599999, 6, -2e-05, 0, 1.65, 1.65, 1.65 },
            .{ -8, 6, -3e-05, 0, 1.65, 1.65, 1.65 },
            .{ -4.3999996, 6, -4e-05, 0, 1.65, 1.65, 1.65 },
            .{ -0.79999995, 6, -5e-05, 0, 1.65, 1.65, 1.65 },
            .{ 2.8, 6, -6e-05, 0, 1.65, 1.65, 1.65 },
            .{ 6.3999996, 6, -6.9999995e-05, 0, 1.65, 1.65, 1.65 },
            .{ 10, 6, -8e-05, 0, 1.65, 1.65, 1.65 },
            .{ 13.599999, 6, -9e-05, 0, 1.65, 1.65, 1.65 },
            .{ 17.199999, 6, -0.0001, 0, 1.65, 1.65, 1.65 },
            .{ 20.8, 6, -0.00010999999, 0, 1.65, 1.65, 1.65 },
        },
        .hit = .{ -2, 6, -1, -1 },
        .switching = null,
    },
};

test "fan, row, hit and switch goldens" {
    const s: Settings = .{};
    const hit_points = [_]Vec2{ .{ .x = -2, .y = 2 }, .{ .x = 1, .y = 2 }, .{ .x = 4, .y = 2 }, .{ .x = 1, .y = 20 } };
    var buf: [12]CardPose = undefined;
    for (scenarios) |sc| {
        buildFan(&buf, sc.count, test_surface, s);
        for (sc.fan, 0..) |e, i| try expectPose(e, buf[i]);
        buildRow(&buf, sc.count, test_surface, s);
        for (sc.row, 0..) |e, i| try expectPose(e, buf[i]);
        for (hit_points, sc.hit) |p, e| try testing.expectEqual(e, fanPositionToIndex(p, sc.count, test_surface, s));
        const sw = fanTrySwitchIndex(.{ .x = 1, .y = 2 }, sc.count, test_surface, s, 1);
        if (sc.switching) |v| {
            try testing.expectEqual(Switch{ .index = v }, sw);
        } else {
            try testing.expectEqual(Switch.keep, sw);
        }
    }
}

test "row hit-test and switch outside hysteresis" {
    const s: Settings = .{};
    // 3-card row: cells are 3.6 wide centred on x=1 at y=6.
    try testing.expectEqual(@as(i32, 1), rowPositionToIndex(.{ .x = 1, .y = 6 }, 3, test_surface, s));
    try testing.expectEqual(@as(i32, 0), rowPositionToIndex(.{ .x = -2, .y = 6 }, 3, test_surface, s));
    try testing.expectEqual(@as(i32, -1), rowPositionToIndex(.{ .x = 9, .y = 6 }, 3, test_surface, s));
    try testing.expectEqual(@as(i32, -1), rowPositionToIndex(.{ .x = 1, .y = 2 }, 3, test_surface, s));
    // Far from lastSwitchX the fan switch reports an index.
    try testing.expectEqual(Switch{ .index = 4 }, fanTrySwitchIndex(.{ .x = 2.6, .y = 2 }, 5, test_surface, s, -5));
}

test "pose lerp golden" {
    const a: CardPose = .{ .position = .{ .x = 1, .y = 2, .z = 3 }, .angle_degrees = 170, .scale = .{ .x = 1, .y = 1, .z = 1 } };
    const b: CardPose = .{ .position = .{ .x = 5, .y = 6, .z = 7 }, .angle_degrees = -170, .scale = .{ .x = 2, .y = 3, .z = 4 } };
    try expectPose(.{ 2, 3, 7, -180, 1.75, 2.5, 3.25 }, CardPose.lerp(a, b, 0.25, 0.5, 0.75));
    try expectPose(.{ 5, 6, 7, -170, 2, 3, 4 }, CardPose.lerp(a, b, 2, 2, 2));
    try expectPose(.{ 1, 2, 7, 170, 1, 1, 1 }, CardPose.lerp(a, b, -1, -1, -1));
}
