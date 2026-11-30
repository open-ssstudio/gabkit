//! Lifetime: seconds alive against a lifespan.

pub const Lifetime = struct {
    age: f32 = 0,
    life: f32 = 1,
};

/// Advances age. Returns true once `age >= life`; the game despawns.
pub fn step(l: *Lifetime, dt: f32) bool {
    l.age += dt;
    return l.age >= l.life;
}

pub fn remaining(l: Lifetime) f32 {
    return @max(0, l.life - l.age);
}

/// Age over life, in 0..1 (1 when life is not positive).
pub fn progress(l: Lifetime) f32 {
    return if (l.life > 0) @min(1, @max(0, l.age / l.life)) else 1;
}
