//! The effect definition: one struct whose fields mirror Unity's Shuriken modules. Every field has a default, so a
//! minimal effect is a few lines of ZON. The same type is imported at compile time (`@as(Effect, @import("x.zon"))`)
//! and parsed at run time (`load.zig`). Reference: docs/particles.md.
//!
//! Coordinates are screen pixels with y down. Angles are degrees, 0 = +x, 90 = down, -90 = up, positive clockwise.

const value = @import("value.zig");

pub const Scalar = value.Scalar;
pub const ColorValue = value.ColorValue;

pub const Space = enum { world, local };
/// `alpha` and `additive` follow the sprite page's alpha mode in the host adapter. `premultiplied` forces
/// premultiplied-over regardless of the page: use it only with premultiplied art (the default sprite bake).
pub const Blend = enum { alpha, premultiplied, additive };
/// Draw order of one effect's particles: `oldest_first` draws the oldest first (youngest on top).
pub const Sort = enum { none, oldest_first, youngest_first };

/// Upper bounds `validate` enforces, so one step does bounded work: particles per second of `emission.rate`, and a
/// burst's `count` and `count_max`.
pub const max_rate = 100_000;
pub const max_burst_count = 65_536;

pub const Burst = struct {
    /// Seconds after the effect's start delay. Must be below `duration`.
    time: f32 = 0,
    count: u32 = 1,
    /// When above `count`, the burst emits a random number in `count..count_max`.
    count_max: u32 = 0,
    /// How many times it fires, `interval` seconds apart. 0 repeats until the effect stops.
    cycles: u32 = 1,
    interval: f32 = 0.1,
};

pub const Emission = struct {
    /// Particles per second while the effect emits.
    rate: f32 = 0,
    bursts: []const Burst = &.{},
};

/// `custom` names a spawn shape registered on the system (`Shape.custom`, `System.registerShape`).
pub const ShapeKind = enum { point, circle, rectangle, line, custom };

/// Longest name of a custom shape or modifier in bytes (`Shape.custom`, `OverLifetime.custom`).
pub const max_hook_name = 32;

/// Where particles spawn and which way they initially fly. Fields a kind does not use are ignored.
pub const Shape = struct {
    kind: ShapeKind = .point,
    /// circle: radius in pixels.
    radius: f32 = 0,
    /// circle: the sector in degrees, centred on `angle`.
    arc: f32 = 360,
    /// circle: spawn on the rim only. rectangle: spawn on the outline only.
    edge: bool = false,
    /// rectangle: width and height in pixels.
    size: [2]f32 = .{ 0, 0 },
    /// line: length in pixels along x.
    length: f32 = 0,
    /// Direction of travel (point, rectangle, line) or centre of the arc (circle; particles fly outward).
    angle: f32 = -90,
    /// Cone width in degrees around the direction: each particle deviates by up to half of it either way.
    spread: f32 = 0,
    /// Ignore `angle` and `spread`: any direction.
    random_direction: bool = false,
    /// custom: the name the hook was registered under (`System.registerShape`), at most `max_hook_name` bytes. The hook
    /// reads this shape's numeric fields (radius, arc, size, length, angle, spread). For `.custom`, `validate` only requires
    /// `radius`, `arc` and `size` to be finite (an arc of 540 or a negative size is the hook's business); `spread` keeps its range.
    custom: ?[]const u8 = null,
};

/// Added on top of the particle's own motion. Scalars are read at the particle's life, 0..1.
pub const OverLifetime = struct {
    /// Pixels per second.
    velocity_x: ?Scalar = null,
    velocity_y: ?Scalar = null,
    /// Pixels per second away from the spawn centre.
    radial: ?Scalar = null,
    /// Multiplies the start size, both axes.
    size: ?Scalar = null,
    /// Multiplies the width on top of `size`. Together with `size_y` it gives a particle that grows or shrinks on one axis.
    size_x: ?Scalar = null,
    /// Multiplies the height on top of `size`.
    size_y: ?Scalar = null,
    /// Multiplies the start colour.
    color: ?ColorValue = null,
    /// Multiplies the colour's alpha.
    alpha: ?Scalar = null,
    /// Degrees per second.
    angular_velocity: ?Scalar = null,
    /// The name of a modifier registered on the system (`System.registerModifier`), at most `max_hook_name` bytes: it runs
    /// once per step over this effect's live particles, after the terms above.
    custom: ?[]const u8 = null,
    /// Numbers the modifier reads (strength, frequency, ...); the meaning is the modifier's.
    custom_params: [4]f32 = .{ 0, 0, 0, 0 },
};

pub const Play = enum {
    /// The frame list spreads evenly over the particle's life.
    over_lifetime,
    /// `fps` frames per second from the particle's birth.
    fps,
    /// One frame for the particle's whole life (with `random_start`, a random variant).
    still,
};

/// Shapes the host draws from its shape distance field, so an effect needs no art for glows, balls, rings and streaks.
/// Each is one frame of `width` by `height` pixels (`Effect.size` and `size_y`) whose x axis is the direction the particle
/// points: its rotation, or the direction of motion with `Renderer.stretch`.
pub const Builtin = enum {
    /// Draw sprites (`frames` or `clip`), or a solid square when there are none.
    none,
    /// A soft round light that fades out toward its edge.
    glow,
    /// A filled circle (an ellipse when the width and height differ).
    disc,
    /// A circle outline; `Texture.stroke` sets the thickness.
    ring,
    /// A rounded bar with half-round ends.
    pill,
    /// A bright round head on the +x side and a tail that narrows and fades toward -x.
    comet,
};

pub const Texture = struct {
    /// Region ids of the sprite set. Empty with no `clip`: the host draws a solid square.
    frames: []const u16 = &.{},
    /// A clip of the sprite set by name; its frames replace `frames`.
    clip: ?[]const u8 = null,
    play: Play = .over_lifetime,
    fps: f32 = 12,
    /// fps: wrap around at the end; otherwise hold the last frame.
    loop: bool = true,
    /// Start on a random frame.
    random_start: bool = false,
    /// A built-in shape instead of a sprite. Not with `frames` or `clip`.
    builtin: Builtin = .none,
    /// ring: the band's thickness as a fraction of the radius, in 0..1.
    stroke: f32 = 0.2,
};

/// Stretches a particle along its direction of motion, like Unity's Stretched Billboard. The particle's x axis turns to
/// its velocity, and its rotation is added on top. Its length is `size_x * length + speed_seconds * speed`: a fast
/// particle leaves a streak, and a particle at rest is only as long as `length` says. The direction is the velocity the
/// built-in motion gave the particle (the start velocity, gravity, drag and the `over_lifetime` terms). A custom modifier
/// that moves x and y directly does not turn it.
pub const Stretch = struct {
    /// Length as a multiple of the particle's width (its size after `over_lifetime`). 1 keeps it as long as it is wide.
    length: f32 = 1,
    /// Extra length in seconds of travel: the particle's speed in pixels per second times this is added in pixels.
    speed: f32 = 0,
};

pub const Renderer = struct {
    blend: Blend = .alpha,
    sort: Sort = .none,
    /// Draw-order hint for the caller; instances come out sorted by it, lowest first.
    layer: i8 = 0,
    /// Align particles to their velocity and stretch them along it. Off by default.
    stretch: ?Stretch = null,
};

/// Plays another effect where a particle is born or dies. It runs on its own emitter slot and its own particle
/// budget share (the system's pools), starting at the next step.
pub const SubEmitter = struct {
    effect: Effect,
    /// The child's tint is the particle's colour at that moment instead of the parent's tint.
    inherit_color: bool = false,
};

pub const SubEmitters = struct {
    on_birth: []const SubEmitter = &.{},
    on_death: []const SubEmitter = &.{},
};

/// How deep sub-emitter effects may nest.
pub const max_sub_depth = 3;

pub const Effect = struct {
    // Main module.
    /// Length of one emission cycle in seconds.
    duration: f32 = 1,
    /// Repeat the cycle until stopped.
    looping: bool = false,
    start_delay: f32 = 0,
    /// Seconds. As a curve, the key time is the cycle's normalized time. Applies to every start value below.
    lifetime: Scalar = .{ .constant = 1 },
    /// Initial speed in pixels per second.
    speed: Scalar = .{ .constant = 0 },
    /// Start size in pixels: the longer edge of the sprite.
    size: Scalar = .{ .constant = 16 },
    /// Start height in pixels, for a particle that is not square. Without it the height follows `size`.
    size_y: ?Scalar = null,
    /// Start rotation in degrees.
    rotation: Scalar = .{ .constant = 0 },
    color: ColorValue = .{ .constant = .{ 1, 1, 1, 1 } },
    /// Pixels per second squared.
    gravity: [2]f32 = .{ 0, 0 },
    /// Exponential velocity decay per second: `v *= exp(-drag * dt)`.
    drag: f32 = 0,
    /// `local` moves particles with the emitter.
    space: Space = .world,
    /// Cap on this effect instance's live particles.
    max_particles: u32 = 256,

    emission: Emission = .{},
    shape: Shape = .{},
    over_lifetime: OverLifetime = .{},
    texture: Texture = .{},
    renderer: Renderer = .{},
    sub_emitters: SubEmitters = .{},
};
