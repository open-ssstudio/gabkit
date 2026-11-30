//! Steering: parameters and pure force functions. Each returns a force (acceleration) for one body; the game sums
//! them, including `separate` over the neighbours it chooses, and passes the total to `apply`.

const Vec2 = @import("gk_numeric").Vec2;
const Body = @import("body.zig").Body;

pub const Steering = struct {
    max_speed: f32 = 100,
    max_force: f32 = 400,
    /// `arrive` slows down inside this distance of the target.
    arrive_radius: f32 = 50,
    /// `separate` pushes away from bodies closer than this (centre to centre).
    separation_radius: f32 = 20,
    separation_weight: f32 = 1,
};

fn toward(s: Steering, b: Body, desired_dir: Vec2, speed: f32) Vec2 {
    return desired_dir.scale(speed).sub(b.vel).clampLen(s.max_force);
}

/// Force toward `target` at full speed.
pub fn seek(s: Steering, b: Body, target: Vec2) Vec2 {
    return toward(s, b, target.sub(b.pos).normalized(), s.max_speed);
}

/// Like `seek`, but slows linearly inside `arrive_radius` and stops at the target.
pub fn arrive(s: Steering, b: Body, target: Vec2) Vec2 {
    const to = target.sub(b.pos);
    const d = to.len();
    const speed = if (s.arrive_radius > 0 and d < s.arrive_radius) s.max_speed * d / s.arrive_radius else s.max_speed;
    return toward(s, b, to.normalized(), speed);
}

/// Force away from `threat` at full speed.
pub fn flee(s: Steering, b: Body, threat: Vec2) Vec2 {
    return toward(s, b, b.pos.sub(threat).normalized(), s.max_speed);
}

/// One neighbour's push away from `other`, zero outside `separation_radius`, growing to `max_force * weight` at
/// contact. At zero centre distance there is no direction, so the push is `tie * +x`: pass +1 for one body and -1
/// for the other (from slot or id order) so coincident bodies split instead of moving together.
pub fn separate(s: Steering, b: Body, other: Body, tie: f32) Vec2 {
    const r = s.separation_radius;
    const away = b.pos.sub(other.pos);
    const d = away.len();
    if (!(d < r)) return .{};
    const dir: Vec2 = if (d > 0) away.scale(1 / d) else .{ .x = tie };
    return dir.scale((1 - d / r) * s.max_force * s.separation_weight);
}

/// `vel += force * dt` with the force limited to `max_force` and the speed to `max_speed`.
pub fn apply(s: Steering, b: *Body, force: Vec2, dt: f32) void {
    b.vel = b.vel.add(force.clampLen(s.max_force).scale(dt)).clampLen(s.max_speed);
}
