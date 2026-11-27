//! Particle hooks: a custom spawn shape and a custom over-lifetime modifier, both registered on a `System` by name and
//! referenced from effect data (`shape = .{ .kind = .custom, .custom = "swirl" }`, `over_lifetime = .{ .custom = "drift" }`).
//! Reference: docs/particles.md "Hooks".
//!
//! Same hook style as the host's (`host/src/gpu/hook.zig`): an `owner` pointer plus a table of functions, called with the owner
//! first. Randomness comes only from the `Rng` the context hands over, so a hook keeps the system deterministic: the same seed,
//! play sequence and `dt` sequence give the same particles. Hooks never allocate: the registry is a fixed array.
//!
//! Granularity. A shape hook runs once per particle spawned from a custom shape (spawning already draws random numbers per
//! particle); a modifier hook runs once per emitter per step over that emitter's live particles as one batch (`Batch`), never per
//! particle.

const std = @import("std");
const Rng = @import("gk_rng").Rng;
const fx = @import("effect.zig");
const value = @import("value.zig");

/// Registry capacity of each kind (shapes and modifiers) on one `System`.
pub const max_shapes = 16;
pub const max_modifiers = 16;

pub const RegisterError = error{
    /// The kind's registry holds `max_shapes` / `max_modifiers` entries already.
    RegistryFull,
    /// A hook of that kind is registered under the name already.
    DuplicateName,
    /// The name is empty or longer than `effect.max_hook_name`.
    InvalidName,
};

/// What a shape hook is given for one spawn.
pub const ShapeContext = struct {
    /// The emitter's stream: draw every random number from it, never from anywhere else.
    rng: *Rng,
    /// The play scale. The returned offset is in the effect's own units (the shape's fields as written): the system multiplies it by
    /// this, like the built-in shapes, so a hook scales only what it adds beyond the shape's fields.
    scale: f32,
    shape: *const fx.Shape,
    /// The emitter's normalized cycle time of this spawn, 0..1 (what start values are read at).
    time: f32,
    /// The two uniform draws in [0, 1) and the cone deviation in degrees (`(u - 0.5) * spread`) the system takes for every shape
    /// before looking at its kind, so the random stream does not depend on the kind. A hook may use them instead of drawing again.
    u: [2]f32,
    jitter: f32,
};

/// Where the particle starts and which way it flies.
pub const ShapeSample = struct {
    /// Offset from the emitter, in the effect's units before the play scale. Non-finite values count as 0.
    x: f32 = 0,
    y: f32 = 0,
    /// Direction of travel in degrees (0 = +x, 90 = down). Null: `shape.angle + jitter`, like a point. `random_direction` of the
    /// shape still overrides it.
    dir: ?f32 = null,
};

/// A shape hook must not call into the `System` (`play`, `stop`, `clear`, `step`, `emit`): the system is mid-update. A debug build
/// panics when it does; a release build ignores the call (`play` returns `Handle.none`, `emit` returns 0).
pub const ShapeVTable = struct {
    sample: *const fn (owner: *anyopaque, c: *const ShapeContext) ShapeSample,
};

pub const ShapeHook = struct {
    owner: *anyopaque,
    vtable: *const ShapeVTable,
};

/// The live particles of one emitter, as views of the system's columns. `index[k]` is the position of the emitter's k-th particle in
/// every column (the emitter's particles are not contiguous). Particles keep the order of the system's particle array.
///
/// The writable columns hold the particle's *base* values: what spawning set, plus what earlier steps and modifiers did. The built-in
/// `over_lifetime.size`, `color` and `alpha` multipliers are applied on top when drawing, so a modifier edits the base and the curves
/// still shape the result. Keep written values finite.
pub const Batch = struct {
    index: []const u32,
    /// Position in the effect's space (see `Instance`; local-space particles are relative to the emitter).
    x: []f32,
    y: []f32,
    /// Velocity in pixels per second, as integrated by the following steps (built-in gravity, drag and over-lifetime velocity are
    /// added on top at integration).
    vx: []f32,
    vy: []f32,
    /// Base size in pixels (the sprite's longer edge).
    size: []f32,
    /// Base rotation in degrees, positive clockwise.
    rot: []f32,
    /// Base RGBA, straight alpha.
    color: []value.Color,
    /// Seconds since spawn, after this step's `dt`, and the particle's lifetime in seconds.
    age: []const f32,
    lifetime: []const f32,
    /// A stable per-particle random word (`value.hash01(seed, salt)` makes a draw from it that needs no stored state).
    seed: []const u32,
    /// The step's time in seconds.
    dt: f32,
    /// The play scale of the emitter.
    scale: f32,
    /// True for a local-space effect: positions are relative to the emitter. False: they are absolute (world space).
    local: bool,
    /// The emitter's position and seconds since `play`.
    origin: [2]f32,
    time: f32,
    /// `OverLifetime.custom_params` of the effect.
    params: [4]f32,
    /// The emitter's stream, for modifiers that need noise: deterministic, but every draw moves the emitter's later spawns.
    rng: *Rng,

    pub fn len(b: *const Batch) usize {
        return b.index.len;
    }

    /// The particle's life, 0 at spawn to 1 at death.
    pub fn life(b: *const Batch, k: usize) f32 {
        const i = b.index[k];
        return @min(b.age[i] / b.lifetime[i], 1);
    }
};

/// A modifier hook must not call into the `System` either (same rule and consequences as `ShapeVTable`). It may read and write the
/// `Batch`'s columns of its own particles and draw from `Batch.rng`; the system cleans what it wrote afterwards (non-finite
/// position, velocity, rotation and colour become 0, the size is at least 0, and a particle whose position was not finite also gets size 0, so it is hidden instead of drawn at the origin).
pub const ModifierVTable = struct {
    /// Called once per step for each emitter that has live particles, after the built-in motion of the step (docs/particles.md
    /// "Step order"), before dead particles are removed.
    apply: *const fn (owner: *anyopaque, b: *Batch) void,
};

pub const ModifierHook = struct {
    owner: *anyopaque,
    vtable: *const ModifierVTable,
};

/// A fixed table of names to hooks of one kind.
pub fn Registry(comptime Hook: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();
        names: [capacity][fx.max_hook_name]u8 = undefined,
        lens: [capacity]u8 = @splat(0),
        hooks: [capacity]Hook = undefined,
        count: u8 = 0,

        pub fn add(r: *Self, name: []const u8, hook: Hook) RegisterError!void {
            if (name.len == 0 or name.len > fx.max_hook_name) return error.InvalidName;
            if (r.find(name) != 0) return error.DuplicateName;
            if (r.count == capacity) return error.RegistryFull;
            @memcpy(r.names[r.count][0..name.len], name);
            r.lens[r.count] = @intCast(name.len);
            r.hooks[r.count] = hook;
            r.count += 1;
        }

        /// The 1-based slot of `name`, 0 when it is not registered (or null).
        pub fn find(r: *const Self, name: ?[]const u8) u8 {
            const n = name orelse return 0;
            for (0..r.count) |i| {
                if (std.mem.eql(u8, r.names[i][0..r.lens[i]], n)) return @intCast(i + 1);
            }
            return 0;
        }
    };
}
