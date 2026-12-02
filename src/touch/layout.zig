//! The touch layout: where controls sit, in units, and the viewport that turns units into drawable pixels. Game code or
//! tunables own a `Layout`; the `Pad` holds only runtime state (docs/touch.md).

const Vec2 = @import("gk_numeric").Vec2;

/// The longest flick window a stick keeps.
pub const max_flick_ticks = 8;

/// Nine reference points of the safe area. Offsets are in screen axes (x right, y down), so a control anchored at the
/// bottom moves inward with a negative `y`.
pub const Anchor = enum(u8) {
    top_left,
    top_center,
    top_right,
    middle_left,
    center,
    middle_right,
    bottom_left,
    bottom_center,
    bottom_right,

    fn fraction(a: Anchor) [2]f32 {
        return switch (a) {
            .top_left => .{ 0, 0 },
            .top_center => .{ 0.5, 0 },
            .top_right => .{ 1, 0 },
            .middle_left => .{ 0, 0.5 },
            .center => .{ 0.5, 0.5 },
            .middle_right => .{ 1, 0.5 },
            .bottom_left => .{ 0, 1 },
            .bottom_center => .{ 0.5, 1 },
            .bottom_right => .{ 1, 1 },
        };
    }
};

/// A point in units: `x`, `y` from the anchor point of the safe area.
pub const Pos = struct {
    anchor: Anchor = .bottom_left,
    x: f32 = 0,
    y: f32 = 0,
};

/// A rectangle in units whose own `anchor` point sits at that point of the safe area, moved by `x`, `y`: a
/// `bottom_right` rect at 0, 0 fills the corner.
pub const Placed = struct {
    anchor: Anchor = .bottom_left,
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
};

/// A rectangle in drawable pixels; `host.gestures.Rect` has the same fields.
pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn contains(r: Rect, p: Vec2) bool {
        return p.x >= r.x and p.x < r.x + r.w and p.y >= r.y and p.y < r.y + r.h;
    }
};

/// The window as the pad sees it, from the host's metrics (`ctx.metrics`): `size_px` = `pixels`, `safe_px` = `safe`
/// (insets left, top, right, bottom), `unit_px` the drawable pixels of one layout unit (the game's choice: a dp, or the
/// width over a design width).
pub const Viewport = struct {
    size_px: [2]f32 = .{ 0, 0 },
    safe_px: [4]f32 = .{ 0, 0, 0, 0 },
    unit_px: f32 = 1,

    pub fn safeRect(v: Viewport) Rect {
        const w = @max(0, v.size_px[0] - v.safe_px[0] - v.safe_px[2]);
        const h = @max(0, v.size_px[1] - v.safe_px[1] - v.safe_px[3]);
        return .{ .x = v.safe_px[0], .y = v.safe_px[1], .w = w, .h = h };
    }

    pub fn anchorPoint(v: Viewport, a: Anchor) Vec2 {
        const s = v.safeRect();
        const f = a.fraction();
        return .{ .x = s.x + f[0] * s.w, .y = s.y + f[1] * s.h };
    }

    pub fn point(v: Viewport, p: Pos) Vec2 {
        const at = v.anchorPoint(p.anchor);
        return .{ .x = at.x + p.x * v.unit_px, .y = at.y + p.y * v.unit_px };
    }

    pub fn rect(v: Viewport, p: Placed) Rect {
        const at = v.anchorPoint(p.anchor);
        const f = p.anchor.fraction();
        const w = p.w * v.unit_px;
        const h = p.h * v.unit_px;
        return .{ .x = at.x + p.x * v.unit_px - f[0] * w, .y = at.y + p.y * v.unit_px - f[1] * h, .w = w, .h = h };
    }
};

pub const StickDef = struct {
    /// A touch that goes down inside starts the stick.
    zone: Placed = .{ .anchor = .bottom_left, .w = 300, .h = 300 },
    /// The base of a fixed stick, and where a floating one is drawn while idle.
    rest: Pos = .{ .anchor = .bottom_left, .x = 110, .y = -110 },
    /// The base appears under the finger at its down point; false measures from `rest`.
    floating: bool = true,
    /// A finger past `max_radius` drags the base along instead of clamping.
    follow: bool = false,
    /// Fraction of the radius that reads as zero; the rest rescales to 0..1.
    dead_zone: f32 = 0.15,
    /// Units.
    max_radius: f32 = 60,
    /// Units per second over the last `flick_ticks` samples that count as a flick on release; 0 turns flicks off.
    flick_speed: f32 = 0,
    /// 1 to `max_flick_ticks`.
    flick_ticks: u8 = 4,
};

pub const ButtonKind = enum(u8) {
    /// `presses` follow `fire`.
    tap,
    /// `presses` count each touch down, `held` is the state; `fire` is ignored.
    hold,
    /// Like `tap`, and the finger's offset from the centre is the aim (`aim`, `aim_released`).
    aim,
};

pub const Fire = enum(u8) { on_down, on_release };

pub const ButtonDef = struct {
    /// Centre.
    at: Pos = .{ .anchor = .bottom_right, .x = -90, .y = -90 },
    /// Units.
    radius: f32 = 40,
    /// Units added to `radius` for the down hit test.
    slop: f32 = 12,
    kind: ButtonKind = .tap,
    fire: Fire = .on_down,
    /// A down while the mirrored charges (`Pad.setCharges`) are zero counts a `denied`, not a press.
    gate_on_empty: bool = false,
    /// Units of finger offset for a full `aim`.
    aim_radius: f32 = 80,
    aim_dead_zone: f32 = 0.15,
};

pub const Layout = struct {
    sticks: []const StickDef = &.{},
    buttons: []const ButtonDef = &.{},
    /// Where a touch is never ours (UI that sits over the pad, a pause button): the finger is `ignored` at down.
    exclusions: []const Placed = &.{},
};
