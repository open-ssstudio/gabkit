//! Sample hooks, shipped on the same public hook API a game uses (hooks.zig): a spiral spawn shape and two over-lifetime modifiers.
//! They are small on purpose: copy one as the starting point of your own. Register with
//! `System.registerShape("spiral", spiral.hook())` and `System.registerModifier("swirl", swirl.hook())`; the effect data then says
//! `shape = .{ .kind = .custom, .custom = "spiral", .radius = 40, .size = .{ 6, 0 } }` and
//! `over_lifetime = .{ .custom = "swirl", .custom_params = .{ 120, 0, 0, 0 } }`. Docs: docs/particles.md "Hooks".

const std = @import("std");
const hooks = @import("hooks.zig");

const deg_to_rad: f32 = std.math.pi / 180.0;

/// Spawns along an Archimedean spiral arm and sends the particle outward along it.
/// Reads the shape's `radius` (the arm's outer radius), `arc` (the angle the arm sweeps, degrees), `angle` (where it starts) and
/// `size[0]` (width of the random scatter across the arm). The scatter comes from the emitter's `Rng`.
pub const Spiral = struct {
    /// How many particles took the hook (a test and a debugging aid; owners may keep state).
    calls: u64 = 0,

    const vtable: hooks.ShapeVTable = .{ .sample = sample };

    pub fn hook(self: *Spiral) hooks.ShapeHook {
        return .{ .owner = self, .vtable = &vtable };
    }

    fn sample(owner: *anyopaque, c: *const hooks.ShapeContext) hooks.ShapeSample {
        const self: *Spiral = @ptrCast(@alignCast(owner));
        self.calls += 1;
        const t = c.u[0];
        const a = c.shape.angle + c.shape.arc * t;
        const r = c.shape.radius * t + (c.rng.float01() - 0.5) * c.shape.size[0];
        return .{ .x = r * @cos(a * deg_to_rad), .y = r * @sin(a * deg_to_rad), .dir = a + c.jitter };
    }
};

/// Accelerates particles around the emitter, counter-clockwise on screen when `params[0]` is negative and clockwise when positive
/// (y is down): `params[0]` is the tangential acceleration in pixels per second squared, `params[1]` an inward pull in the same unit.
/// Deterministic and free of random draws. Edits the velocity, so it acts from the next step on.
pub const Swirl = struct {
    const vtable: hooks.ModifierVTable = .{ .apply = apply };

    pub fn hook(self: *Swirl) hooks.ModifierHook {
        return .{ .owner = self, .vtable = &vtable };
    }

    fn apply(_: *anyopaque, b: *hooks.Batch) void {
        const spin = b.params[0] * b.scale * b.dt;
        const pull = b.params[1] * b.scale * b.dt;
        for (b.index) |i| {
            // Local-space positions are already relative to the emitter.
            const rx = b.x[i] - if (b.local) 0 else b.origin[0];
            const ry = b.y[i] - if (b.local) 0 else b.origin[1];
            const len = @sqrt(rx * rx + ry * ry);
            if (len < 1e-4) continue;
            b.vx[i] += (-ry / len * spin) - rx / len * pull;
            b.vy[i] += (rx / len * spin) - ry / len * pull;
        }
    }
};

/// Random velocity kicks: each step every particle's velocity moves by up to `params[0]` pixels per second squared times `dt` in
/// each axis, drawn from the emitter's `Rng` (so it stays deterministic) in particle order.
pub const Turbulence = struct {
    const vtable: hooks.ModifierVTable = .{ .apply = apply };

    pub fn hook(self: *Turbulence) hooks.ModifierHook {
        return .{ .owner = self, .vtable = &vtable };
    }

    fn apply(_: *anyopaque, b: *hooks.Batch) void {
        const kick = b.params[0] * b.scale * b.dt;
        for (b.index) |i| {
            b.vx[i] += (b.rng.float01() * 2 - 1) * kick;
            b.vy[i] += (b.rng.float01() * 2 - 1) * kick;
        }
    }
};
