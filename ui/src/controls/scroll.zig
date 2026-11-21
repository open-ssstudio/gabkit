//! Scroll physics for a scroll view: drag, inertia, hard clamping. Pure arithmetic, no tree; `controls.zig` binds it
//! to the scroll view's inner panel (ported from `gum/src/controls/scroll.zig`).
//!
//! Gum Forms' ScrollViewer has no drag or inertia of its own (mouse wheel and scroll bars only), and its scroll bars
//! clamp the value to `[0, max(0, innerPanel size - clipContainer size)]` (`ScrollViewer.UpdateVerticalScrollBarValues`,
//! `RangeBase`): there is no elastic overscroll, so none is added. Drag and inertia are this runtime's addition.
//!
//! Offsets are in content units (the inner panel sits at `-offset`). Dragging samples the applied offset change per
//! `step`; after release the velocity decays exponentially (`v' = v * e^(-friction * dt)`), integrated exactly so the
//! result does not depend on how `dt` is sliced.

const std = @import("std");

pub const Config = struct {
    /// Exponential decay rate of the fling velocity, 1/s.
    friction: f32 = 3.0,
    /// Below this speed (content units/s) inertia stops.
    min_velocity: f32 = 20.0,
    /// Weight of the newest per-frame velocity sample while dragging, 0..1.
    smoothing: f32 = 0.5,
};

pub const Model = struct {
    x: f32 = 0,
    y: f32 = 0,
    vx: f32 = 0,
    vy: f32 = 0,
    max_x: f32 = 0,
    max_y: f32 = 0,
    dragging: bool = false,
    // offset change applied since the last step (drag velocity sample)
    acc_x: f32 = 0,
    acc_y: f32 = 0,
    last_dt: f32 = 1.0 / 60.0,

    /// Sets the scrollable extents (content minus viewport, floored at 0) and clamps the offset into them.
    pub fn setMax(m: *Model, max_x: f32, max_y: f32) void {
        m.max_x = @max(0, max_x);
        m.max_y = @max(0, max_y);
        m.clampStop();
    }

    fn clampStop(m: *Model) void {
        if (m.x < 0 or m.x > m.max_x) m.vx = 0;
        if (m.y < 0 or m.y > m.max_y) m.vy = 0;
        m.x = std.math.clamp(m.x, 0, m.max_x);
        m.y = std.math.clamp(m.y, 0, m.max_y);
    }

    pub fn scrollTo(m: *Model, x: f32, y: f32) void {
        m.x = x;
        m.y = y;
        m.vx = 0;
        m.vy = 0;
        m.clampStop();
    }

    pub fn stop(m: *Model) void {
        m.vx = 0;
        m.vy = 0;
    }

    pub fn beginDrag(m: *Model) void {
        m.dragging = true;
        m.stop();
        m.acc_x = 0;
        m.acc_y = 0;
    }

    /// The pointer moved by (`px`, `py`): the content follows it, so the offset changes by the opposite amount.
    pub fn drag(m: *Model, px: f32, py: f32) void {
        const nx = std.math.clamp(m.x - px, 0, m.max_x);
        const ny = std.math.clamp(m.y - py, 0, m.max_y);
        m.acc_x += nx - m.x;
        m.acc_y += ny - m.y;
        m.x = nx;
        m.y = ny;
    }

    /// Ends a drag and starts inertia from the smoothed velocity, folding in movement since the last step.
    pub fn release(m: *Model, cfg: Config) void {
        if (!m.dragging) return;
        m.dragging = false;
        m.sample(m.last_dt, cfg);
    }

    fn sample(m: *Model, dt: f32, cfg: Config) void {
        const a = cfg.smoothing;
        m.vx = m.vx * (1 - a) + (m.acc_x / dt) * a;
        m.vy = m.vy * (1 - a) + (m.acc_y / dt) * a;
        m.acc_x = 0;
        m.acc_y = 0;
    }

    /// Advances `dt` seconds. Returns true when the offset changed.
    pub fn step(m: *Model, dt: f32, cfg: Config) bool {
        if (dt <= 0) return false;
        m.last_dt = dt;
        if (m.dragging) {
            m.sample(dt, cfg);
            return false;
        }
        if (m.vx == 0 and m.vy == 0) return false;
        const speed = @sqrt(m.vx * m.vx + m.vy * m.vy);
        if (speed < cfg.min_velocity) {
            m.stop();
            return false;
        }
        const decay = @exp(-cfg.friction * dt);
        const gain = (1 - decay) / cfg.friction;
        const ox = m.x;
        const oy = m.y;
        m.x += m.vx * gain;
        m.y += m.vy * gain;
        m.vx *= decay;
        m.vy *= decay;
        m.clampStop();
        return m.x != ox or m.y != oy;
    }

    pub fn moving(m: Model) bool {
        return m.vx != 0 or m.vy != 0;
    }
};

test "drag follows the pointer and clamps at both edges" {
    var m: Model = .{};
    m.setMax(0, 100);
    m.beginDrag();
    m.drag(0, -30); // finger up 30 -> content offset +30
    try std.testing.expectEqual(@as(f32, 30), m.y);
    m.drag(0, -500);
    try std.testing.expectEqual(@as(f32, 100), m.y);
    m.drag(0, 500);
    try std.testing.expectEqual(@as(f32, 0), m.y);
    m.drag(50, 0); // no horizontal extent
    try std.testing.expectEqual(@as(f32, 0), m.x);
}

test "inertia decays, stops at the edge and is independent of step slicing" {
    const cfg: Config = .{};
    var a: Model = .{ .vy = 600 };
    a.setMax(0, 10000);
    var b = a;
    var i: usize = 0;
    while (i < 60) : (i += 1) _ = a.step(1.0 / 60.0, cfg);
    i = 0;
    while (i < 30) : (i += 1) _ = b.step(1.0 / 30.0, cfg);
    try std.testing.expectApproxEqAbs(a.y, b.y, 0.01);
    // closed form: v0/k * (1 - e^-k*1s)
    try std.testing.expectApproxEqAbs(@as(f32, 600.0 / 3.0 * (1 - @exp(@as(f32, -3)))), a.y, 0.05);

    var c: Model = .{ .vy = 5000 };
    c.setMax(0, 40);
    _ = c.step(0.5, cfg);
    try std.testing.expectEqual(@as(f32, 40), c.y);
    try std.testing.expectEqual(@as(f32, 0), c.vy);
}

test "slow velocity stops" {
    var m: Model = .{ .vy = 5 };
    m.setMax(0, 100);
    try std.testing.expect(!m.step(0.016, .{}));
    try std.testing.expect(!m.moving());
}
