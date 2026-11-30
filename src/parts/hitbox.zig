//! Hitbox: a circle or box shape, offset from its owner's position, with layer and mask bits. Positions come from
//! the owner's `Body`, so functions take them as arguments.

const Vec2 = @import("gk_numeric").Vec2;

pub const Shape = enum(u8) { circle, box };

pub const Hitbox = struct {
    shape: Shape = .circle,
    /// Circle radius.
    radius: f32 = 1,
    /// Box half extents.
    half: Vec2 = .{ .x = 1, .y = 1 },
    offset: Vec2 = .{},
    /// Bits for the groups this box belongs to.
    layer: u32 = 1,
    /// Bits for the groups this box can hit.
    mask: u32 = 0xffff_ffff,
};

/// True when `a` can hit `b`: `a.mask` includes a layer of `b`.
pub fn canHit(a: Hitbox, b: Hitbox) bool {
    return a.mask & b.layer != 0;
}

/// Shape overlap only (touching counts); layers are `canHit`'s job. `a_pos` and `b_pos` are the owners' positions.
pub fn overlaps(a: Hitbox, a_pos: Vec2, b: Hitbox, b_pos: Vec2) bool {
    const ac = a_pos.add(a.offset);
    const bc = b_pos.add(b.offset);
    return switch (a.shape) {
        .circle => switch (b.shape) {
            .circle => circleCircle(ac, a.radius, bc, b.radius),
            .box => circleBox(ac, a.radius, bc, b.half),
        },
        .box => switch (b.shape) {
            .circle => circleBox(bc, b.radius, ac, a.half),
            .box => @abs(ac.x - bc.x) <= a.half.x + b.half.x and @abs(ac.y - bc.y) <= a.half.y + b.half.y,
        },
    };
}

/// True when `point` lies inside the box placed at `pos`.
pub fn contains(h: Hitbox, pos: Vec2, point: Vec2) bool {
    const c = pos.add(h.offset);
    return switch (h.shape) {
        .circle => c.sub(point).lenSq() <= h.radius * h.radius,
        .box => @abs(point.x - c.x) <= h.half.x and @abs(point.y - c.y) <= h.half.y,
    };
}

fn circleCircle(a: Vec2, ra: f32, b: Vec2, rb: f32) bool {
    const r = ra + rb;
    return a.sub(b).lenSq() <= r * r;
}

fn circleBox(c: Vec2, r: f32, center: Vec2, half: Vec2) bool {
    const nearest: Vec2 = .{
        .x = @max(center.x - half.x, @min(c.x, center.x + half.x)),
        .y = @max(center.y - half.y, @min(c.y, center.y + half.y)),
    };
    return c.sub(nearest).lenSq() <= r * r;
}
