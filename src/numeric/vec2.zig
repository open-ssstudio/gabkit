//! A plain 2D f32 vector for simulation code (gk_parts shares it). Plain data; length uses `dmath.sqrt` so results do not depend on the platform libm.

const dmath = @import("dmath.zig");

pub const Vec2 = extern struct {
    x: f32 = 0,
    y: f32 = 0,

    pub const zero: Vec2 = .{};

    pub fn init(x: f32, y: f32) Vec2 {
        return .{ .x = x, .y = y };
    }

    pub fn add(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }

    pub fn sub(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }

    pub fn scale(a: Vec2, k: f32) Vec2 {
        return .{ .x = a.x * k, .y = a.y * k };
    }

    pub fn dot(a: Vec2, b: Vec2) f32 {
        return a.x * b.x + a.y * b.y;
    }

    pub fn lenSq(a: Vec2) f32 {
        return a.x * a.x + a.y * a.y;
    }

    pub fn len(a: Vec2) f32 {
        return dmath.sqrt(a.lenSq());
    }

    pub fn dist(a: Vec2, b: Vec2) f32 {
        return a.sub(b).len();
    }

    /// Unit vector, or zero for a zero-length input.
    pub fn normalized(a: Vec2) Vec2 {
        const l = a.len();
        return if (l > 0) a.scale(1 / l) else .{};
    }

    /// Same direction, length at most `max`.
    pub fn clampLen(a: Vec2, max: f32) Vec2 {
        const sq = a.lenSq();
        if (sq <= max * max) return a;
        return a.scale(max / dmath.sqrt(sq));
    }
};
