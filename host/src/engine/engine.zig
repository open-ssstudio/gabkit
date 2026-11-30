//! `host.engine`: the App and plugin contract. See docs/engine.md.
const std = @import("std");
const host = @import("../../root.zig");
const app_mod = @import("app.zig");
const defaults_mod = @import("defaults.zig");
const loop_mod = @import("loop.zig");

pub const App = app_mod.App;
pub const Ctx = app_mod.Ctx;
pub const Hook = app_mod.Hook;
pub const Failure = app_mod.Failure;
pub const StateOf = app_mod.StateOf;
pub const max_plugins = app_mod.max_plugins;
pub const Frame = @import("frame.zig").Frame;
pub const Loop = loop_mod.Loop;
pub const default_seed = loop_mod.default_seed;

/// `host.app.Config` field for field.
pub const Config = host.app.Config;
pub const Event = host.app.Event;
pub const Rng = @import("gk_rng").Rng;
/// Fixed, encoding-exact hashing (`hashValue` over any plain value), for World hashes in tests and goldens.
pub const hash = @import("gk_hash");

pub const defaults = defaults_mod.defaults;
pub const render = defaults_mod.render;
pub const ui = defaults_mod.ui;
pub const audio = defaults_mod.audio;
pub const assets = defaults_mod.assets;
pub const devtools = defaults_mod.devtools;
pub const agent = defaults_mod.agent;
pub const profiler = defaults_mod.profiler;

/// The program entry for a game: `pub fn main(init: std.process.Init) !void { return engine.main(Game, init); }`.
/// Quits with the host's exit code, so a failed script still reaches the shell as code 2.
pub fn main(comptime Game: type, init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const argv = try arena.allocSentinel([*c]u8, args.len, null);
    for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    const result = host.app.Callbacks(Loop(Game)).run(@intCast(argv.len), argv.ptr);
    if (result != 0) std.process.exit(@intCast(result));
}

test {
    _ = app_mod;
    _ = @import("headless_test.zig");
}
