//! The engine example's entry point: `zig build engine-example -- [--gk-script FILE --gk-headless]`.
const std = @import("std");
const engine = @import("gk_host").engine;

pub const panic = @import("gk_host").crash.panic;

pub fn main(init: std.process.Init) !void {
    return engine.main(@import("game.zig"), init);
}
