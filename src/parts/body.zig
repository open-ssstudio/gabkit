//! Body: position, velocity and a collision radius, in world units and seconds.

const Vec2 = @import("gk_numeric").Vec2;

pub const Body = struct {
    pos: Vec2 = .{},
    vel: Vec2 = .{},
    radius: f32 = 0,
    /// Linear rate per second: `vel *= 1 - drag * dt`; 0 is none.
    drag: f32 = 0,
};

/// Applies drag, then moves by `vel * dt`. A slowed unit passes a scaled `dt`.
pub fn step(b: *Body, dt: f32) void {
    if (b.drag > 0) b.vel = b.vel.scale(@max(0, 1 - b.drag * dt));
    b.pos = b.pos.add(b.vel.scale(dt));
}

/// `vel += accel * dt`.
pub fn accelerate(b: *Body, accel: Vec2, dt: f32) void {
    b.vel = b.vel.add(accel.scale(dt));
}

/// Distance between the two circles' edges; negative when they overlap.
pub fn gap(a: Body, b: Body) f32 {
    return a.pos.dist(b.pos) - a.radius - b.radius;
}
