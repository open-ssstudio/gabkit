//! gk_parts: shared behaviour parts for any entity model (docs/parts.md). Each part is a plain struct with defaults
//! on every field, and its functions work on one value; the game writes the loop. Headless, allocation-free,
//! deterministic.

pub const Vec2 = @import("gk_numeric").Vec2;
pub const plain = @import("plain.zig");

pub const body = @import("body.zig");
pub const Body = body.Body;
pub const sprite = @import("sprite.zig");
pub const Sprite = sprite.Sprite;
pub const health = @import("health.zig");
pub const Health = health.Health;
pub const status = @import("status.zig");
pub const Status = status.Status;
pub const lifetime = @import("lifetime.zig");
pub const Lifetime = lifetime.Lifetime;
pub const steering = @import("steering.zig");
pub const Steering = steering.Steering;
pub const hitbox = @import("hitbox.zig");
pub const Hitbox = hitbox.Hitbox;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("plain.zig");
    _ = @import("parts_test.zig");
}
