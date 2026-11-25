//! State-change tweens: value lanes and the slot a running tween occupies. The tree owns the slots.
const std = @import("std");
const schema = @import("schema.zig");
const draw = @import("draw.zig");
const motion = @import("gk_motion");

/// Default slots for a tree that declares a transition: four per node, at least 16 and at most 512.
/// `Tree.reserveTransitions` raises it. A tween that finds the table full is applied instantly.
pub fn capacity(nodes: usize) usize {
    return std.math.clamp(nodes *| 4, 16, 512);
}

pub fn declared(model: anytype) bool {
    for (model.documents) |doc| for (doc.states) |category| {
        if (category.transition != null) return true;
        for (category.states) |state| if (state.transition != null) return true;
    };
    return false;
}

const SizeTag = std.meta.Tag(schema.AxisSize);

/// How a property's value maps onto up to four floats.
pub const Shape = enum {
    number,
    byte,
    limit,
    pair,
    size,
    color,
    /// Visibility turning off: applied once the transition ends.
    hold,
};

pub const Lane = struct { shape: Shape, size: SizeTag = .px, v: [4]f32 = @splat(0) };

/// Null when the value does not interpolate.
pub fn lane(prop: schema.Property, value: schema.Value) ?Lane {
    return switch (value) {
        .number => |n| .{ .shape = .number, .v = .{ n, 0, 0, 0 } },
        .byte => |n| .{ .shape = .byte, .v = .{ @floatFromInt(n), 0, 0, 0 } },
        .limit => |l| if (l) |n| .{ .shape = .limit, .v = .{ n, 0, 0, 0 } } else null,
        .pair => |p| .{ .shape = .pair, .v = .{ p[0], p[1], 0, 0 } },
        .size => |s| switch (s) {
            .fill => null,
            inline else => |n, tag| .{ .shape = .size, .size = tag, .v = .{ n, 0, 0, 0 } },
        },
        .string => |s| if (prop != .tint) null else if (draw.Color.parse(s, 255)) |c|
            .{ .shape = .color, .v = .{ @floatFromInt(c.r), @floatFromInt(c.g), @floatFromInt(c.b), 0 } }
        else
            null,
        else => null,
    };
}

pub fn channel(v: f32) u8 {
    return @intFromFloat(std.math.clamp(@round(v), 0, 255));
}

/// `buf` backs a color's string.
pub fn build(shape: Shape, size: SizeTag, v: [4]f32, buf: *[7]u8) schema.Value {
    return switch (shape) {
        .number => .{ .number = v[0] },
        .byte => .{ .byte = channel(v[0]) },
        .limit => .{ .limit = v[0] },
        .pair => .{ .pair = .{ v[0], v[1] } },
        .size => .{ .size = switch (size) {
            .fill => .fill,
            inline else => |tag| @unionInit(schema.AxisSize, @tagName(tag), v[0]),
        } },
        .color => blk: {
            _ = std.fmt.bufPrint(buf, "#{X:0>2}{X:0>2}{X:0>2}", .{ channel(v[0]), channel(v[1]), channel(v[2]) }) catch unreachable;
            break :blk .{ .string = buf };
        },
        .hold => .{ .boolean = false },
    };
}

pub const Slot = struct {
    /// Public node ID, so a removed or recycled node is recognized.
    node: u64,
    prop: schema.Property,
    shape: Shape,
    size: SizeTag = .px,
    from: [4]f32,
    to: [4]f32,
    /// Seconds.
    elapsed: f32 = 0,
    delay: f32,
    duration: f32,
    ease: motion.Ease,

    pub fn start(node: u64, prop: schema.Property, from: Lane, to: Lane, t: schema.Transition) Slot {
        return .{
            .node = node,
            .prop = prop,
            .shape = to.shape,
            .size = to.size,
            .from = from.v,
            .to = to.v,
            .delay = t.delay_ms / 1000,
            .duration = t.duration_ms / 1000,
            .ease = t.ease,
        };
    }

    pub fn done(s: Slot) bool {
        return s.elapsed >= s.delay + s.duration;
    }

    /// Whether the tween has left its delay and has something to write.
    pub fn active(s: Slot) bool {
        return s.shape != .hold and s.elapsed > s.delay;
    }

    /// The exact target once done, otherwise the eased blend of the lanes.
    pub fn value(s: Slot, buf: *[7]u8) schema.Value {
        if (s.done()) return build(s.shape, s.size, s.to, buf);
        const e = motion.evaluate(s.ease, (s.elapsed - s.delay) / s.duration);
        var v: [4]f32 = undefined;
        for (&v, s.from, s.to) |*out, a, b| out.* = a + (b - a) * e;
        return build(s.shape, s.size, v, buf);
    }
};

test "lanes round trip every interpolable shape" {
    var buf: [7]u8 = undefined;
    const cases = [_]struct { schema.Property, schema.Value }{
        .{ .x, .{ .number = 3.5 } },
        .{ .alpha, .{ .byte = 200 } },
        .{ .min_w, .{ .limit = 12 } },
        .{ .padding, .{ .pair = .{ 4, 8 } } },
        .{ .w, .{ .size = .{ .percent = 40 } } },
        .{ .h, .{ .size = .{ .fit = -2 } } },
        .{ .tint, .{ .string = "#1A2B3C" } },
    };
    for (cases) |case| {
        const l = lane(case[0], case[1]).?;
        try std.testing.expect(schema.equal(case[1], build(l.shape, l.size, l.v, &buf)));
    }
    try std.testing.expect(lane(.w, .{ .size = .fill }) == null);
    try std.testing.expect(lane(.min_w, .{ .limit = null }) == null);
    try std.testing.expect(lane(.tex, .{ .string = "#FFFFFF" }) == null);
    try std.testing.expect(lane(.clip, .{ .boolean = true }) == null);
}

test "a slot blends with its easing and ends exactly on the target" {
    var buf: [7]u8 = undefined;
    const t: schema.Transition = .{ .duration_ms = 200, .ease = .in_quad, .delay_ms = 100 };
    var slot: Slot = .start(1, .x, lane(.x, .{ .number = 10 }).?, lane(.x, .{ .number = 20 }).?, t);
    slot.elapsed = 0.2;
    try std.testing.expect(slot.active() and !slot.done());
    try std.testing.expectApproxEqAbs(@as(f32, 12.5), slot.value(&buf).number, 1e-4);
    slot.elapsed = 0.3;
    try std.testing.expect(slot.done());
    try std.testing.expectEqual(@as(f32, 20), slot.value(&buf).number);
}
