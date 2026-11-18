//! Scene interface shared by the harness (main.zig) and the scenes.

/// A phase is a stretch of a scene with constant load. The harness logs one summary line per phase and divides the
/// GPU time by `units` (e.g. full-screen layers) to give a per-unit cost.
pub const Phase = struct { id: u32, units: u32 = 1 };

pub const Scene = struct {
    name: [:0]const u8,
    /// Seconds before the harness moves on to the next scene by itself (a tap also advances).
    duration: f64 = 6.0,
    /// Seconds at the start of the scene excluded from the per-scene summary (clock ramp, first-frame costs).
    warmup: f64 = 0.0,
    /// Called once after the window and GL context exist, with the surface size in pixels.
    init: *const fn (w: f32, h: f32) void,
    /// Called each time the scene is entered (outside the timed region).
    enter: ?*const fn () void = null,
    /// `t` is seconds since the scene was entered. CPU update cost is timed around this call.
    update: *const fn (t: f64) void,
    /// Issue draw calls only (render targets included); the harness times it, waits for the GPU and presents.
    /// The back buffer must be the bound target when it returns.
    draw: *const fn (t: f64, w: f32, h: f32) void,
    phase: *const fn (t: f64) Phase,
};
