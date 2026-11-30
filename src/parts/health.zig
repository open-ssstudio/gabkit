//! Health: hit points and a shield that absorbs damage first.

pub const Health = struct {
    hp: f32 = 1,
    max: f32 = 1,
    shield: f32 = 0,
};

/// Applies `amount` (ignored when not positive or NaN): the shield absorbs first, the rest lowers hp, never below 0.
/// Returns the hp actually lost (never negative, even when hp already was). Infinite values do not make NaN.
pub fn damage(h: *Health, amount: f32) f32 {
    if (!(amount > 0)) return 0;
    const shield = @max(h.shield, 0);
    const absorbed = @min(shield, amount);
    h.shield = if (absorbed >= shield) 0 else shield - absorbed;
    const rest = if (absorbed >= amount) 0 else amount - absorbed;
    const lost = @min(@max(h.hp, 0), rest);
    if (lost > 0) h.hp = if (lost >= h.hp) 0 else h.hp - lost;
    return lost;
}

/// Raises hp up to `max`. Returns the hp actually gained.
pub fn heal(h: *Health, amount: f32) f32 {
    if (!(amount > 0)) return 0;
    const gained = @max(0, @min(amount, h.max - h.hp));
    h.hp += gained;
    return gained;
}

pub fn isDead(h: Health) bool {
    return h.hp <= 0;
}

/// hp over max, in 0..1.
pub fn fraction(h: Health) f32 {
    return if (h.max > 0) @min(1, @max(0, h.hp / h.max)) else 0;
}
