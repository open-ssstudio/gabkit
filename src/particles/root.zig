//! gk_particles: GabKit's own particle effects. Effects are plain Zig data (`Effect`, written as `.zon`), the
//! runtime is a headless CPU simulation (`System`) that fills draw instances, and the host draws them through its
//! sprite layers. Reference: docs/particles.md.

const effect = @import("effect.zig");
const value = @import("value.zig");
const sys = @import("system.zig");
const check = @import("validate.zig");
const loader = @import("load.zig");

pub const Effect = effect.Effect;
pub const Burst = effect.Burst;
pub const Emission = effect.Emission;
pub const Shape = effect.Shape;
pub const ShapeKind = effect.ShapeKind;
pub const OverLifetime = effect.OverLifetime;
pub const Texture = effect.Texture;
pub const Play = effect.Play;
pub const Renderer = effect.Renderer;
pub const SubEmitter = effect.SubEmitter;
pub const SubEmitters = effect.SubEmitters;
pub const Space = effect.Space;
pub const Blend = effect.Blend;
pub const Sort = effect.Sort;
/// The art-free shapes a particle can use as its texture (`texture.builtin`).
pub const Builtin = effect.Builtin;
/// How particles stretch along their velocity (`renderer.stretch`).
pub const Stretch = effect.Stretch;
pub const max_sub_depth = effect.max_sub_depth;
pub const max_rate = effect.max_rate;
pub const max_burst_count = effect.max_burst_count;

pub const Scalar = value.Scalar;
pub const ColorValue = value.ColorValue;
pub const Color = value.Color;
pub const Key = value.Key;
pub const GradientKey = value.GradientKey;

/// Custom spawn shapes and over-lifetime modifiers (docs/particles.md "Hooks"), and the sample hooks that use them.
pub const hooks = @import("hooks.zig");
pub const examples = @import("examples.zig");
pub const max_hook_name = effect.max_hook_name;

/// The seeded stateless mode: instances from `(seed, time)` alone (docs/particles.md "Stateless mode").
pub const stateless = @import("stateless.zig");

pub const System = sys.System;
pub const Handle = sys.Handle;
pub const Instance = sys.Instance;
pub const Options = sys.Options;
pub const PlayOptions = sys.PlayOptions;
pub const StopOptions = sys.StopOptions;
pub const Stats = sys.Stats;

pub const validate = check.validate;
pub const ValidateOptions = check.Options;
pub const Diagnostic = check.Diagnostic;
pub const ValidateError = check.Error;

pub const Loaded = loader.Loaded;
pub const load = loader.load;
pub const LoadError = loader.LoadError;
pub const Watcher = loader.Watcher;
pub const max_nesting = loader.max_nesting;

test {
    _ = @import("tests.zig");
    _ = @import("tests_features.zig");
}
