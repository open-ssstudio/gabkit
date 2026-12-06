//! The effect gallery example: a few particle effects, a beam and bolts, each a scene of the engine's `gallery` plugin.
//!
//!   zig build gallery-demo                                  a window: Left and Right change the scene, Space pauses,
//!                                                           , and . step a frame, Up and Down scrub, Home restarts, H hides the text
//!   zig build gallery-demo -- --gallery-scene bolt          start on a scene (also --gallery-time T and --gallery-paused)
//!   gk-ctl gallery list | scene NAME | time T | pause | resume | shots   the same from a terminal (docs/dev-loop.md "Effect gallery")
//!   zig build check-shots-gallery                           renders every scene's still and compares it with the approved one
//!
//! Every scene is a pure function of the gallery's clock: the particles come from `particles.stateless.emit` and the beam and bolts from
//! `gpu.Beam` and `gpu.Bolt` with `.time` set to it, so scrubbing to a time shows exactly the picture a run reaches there. A game adds its
//! own scenes the same way (`ctx.get(engine.gallery).?.add(.{ ... })` in `start`). The particle effects are the 0.2.1 examples in
//! `tools/fx/`: the built-in shapes and stretch, with no art.
const std = @import("std");
const host = @import("gk_host");
const engine = host.engine;
const gpu = host.gpu;
const particles = @import("gk_particles");

pub const panic = host.crash.panic;

pub const config: engine.Config = .{ .title = "GabKit effect gallery", .app_name = "gallery-demo", .width = 800, .height = 600, .hz = 60 };

pub const World = struct { ticks: u32 = 0 };

pub fn plugins(app: *engine.App) !void {
    try app.add(engine.defaults);
    try app.add(engine.gallery);
}

pub fn main(init: std.process.Init) !void {
    return engine.main(@This(), init);
}

const bg: host.ui.draw.Color = .{ .r = 12, .g = 16, .b = 28, .a = 255 };
const white: host.ui.draw.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };

/// A particle effect played at a point. The effects are comptime values, so the demo parses nothing.
const Fx = struct {
    effect: *const particles.Effect,
    at: [2]f32,
    seed: u64 = 1,
};

const sparks_fx: particles.Effect = @import("fx/sparks_stretched.zon");
const comets_fx: particles.Effect = @import("fx/comet_shots.zon");
const embers_fx: particles.Effect = @import("fx/glow_embers.zon");
const rings_fx: particles.Effect = @import("fx/shockwave_rings.zon");
const blobs_fx: particles.Effect = @import("fx/blobs_squash.zon");

const sparks: Fx = .{ .effect = &sparks_fx, .at = .{ 400, 420 } };
const comets: Fx = .{ .effect = &comets_fx, .at = .{ 250, 480 } };
const embers: Fx = .{ .effect = &embers_fx, .at = .{ 400, 460 } };
const rings: Fx = .{ .effect = &rings_fx, .at = .{ 400, 380 } };
const blobs: Fx = .{ .effect = &blobs_fx, .at = .{ 400, 480 } };

pub fn start(_: *World, ctx: *engine.Ctx) !void {
    const g = ctx.get(engine.gallery).?;
    // A burst has a length (one play and a pause); a looping effect has none, so it never shows a seam.
    try g.add(.{ .name = "sparks", .length = 1.6, .still = 0.35, .userdata = @constCast(&sparks), .draw = drawFx });
    try g.add(.{ .name = "comets", .still = 2, .userdata = @constCast(&comets), .draw = drawFx });
    try g.add(.{ .name = "embers", .still = 2, .userdata = @constCast(&embers), .draw = drawFx });
    try g.add(.{ .name = "rings", .length = 1.6, .still = 0.7, .userdata = @constCast(&rings), .draw = drawFx });
    try g.add(.{ .name = "blobs", .still = 2, .userdata = @constCast(&blobs), .draw = drawFx });
    try g.add(.{ .name = "beam", .length = 2, .still = 0.6, .draw = drawBeam });
    try g.add(.{ .name = "bolt", .length = 2, .still = 0.5, .draw = drawBolt });
    // The built-in shapes are 2D shapes.
    if (ctx.get(engine.render).?.drawer) |*drawer| try drawer.enableShapes();
}

pub fn tick(w: *World, _: *engine.Ctx) !void {
    w.ticks +%= 1;
}

// The buffers are fixed, so a frame allocates nothing.
var instances: [512]particles.Instance = undefined;
var shapes: [1024]gpu.Shape = undefined;

fn drawFx(userdata: ?*anyopaque, f: *engine.Frame, t: f64) !void {
    const fx: *const Fx = @ptrCast(@alignCast(userdata));
    f.clear = bg;
    const n = particles.stateless.emit(fx.effect, .{ .seed = fx.seed, .at = fx.at }, t, &instances);
    const k = host.particles.shapes(&shapes, instances[0..n], .{});
    for (shapes[0..k]) |shape| try f.world(.{ .shape = shape });
}

fn drawBeam(_: ?*anyopaque, f: *engine.Frame, t: f64) !void {
    f.clear = bg;
    const time: f32 = @floatCast(t);
    var out: [gpu.Beam.max_shapes]gpu.Shape = undefined;
    const beams = [_]gpu.Beam{
        .{
            .from = .{ 120, 200 },
            .to = .{ 680, 200 },
            .width = 8,
            .core = white,
            .glow = .{ .r = 80, .g = 200, .b = 255, .a = 200 },
            .scroll = .{ .color = .{ .r = 200, .g = 245, .b = 255, .a = 255 }, .on = 28, .off = 60, .speed = 220 },
            .time = time,
        },
        .{
            .from = .{ 160, 420 },
            .to = .{ 640, 330 },
            .width = 5,
            .core = .{ .r = 255, .g = 240, .b = 200, .a = 255 },
            .glow = .{ .r = 255, .g = 150, .b = 60, .a = 200 },
            .glow_scale = 4,
            .scroll = .{ .color = .{ .r = 255, .g = 255, .b = 255, .a = 255 }, .on = 14, .off = 30, .speed = -140 },
            .time = time,
        },
    };
    for (beams) |beam| for (beam.emit(&out)) |shape| try f.world(.{ .shape = shape });
}

fn drawBolt(_: ?*anyopaque, f: *engine.Frame, t: f64) !void {
    f.clear = bg;
    const time: f32 = @floatCast(t);
    var out: [gpu.Bolt.max_shapes]gpu.Shape = undefined;
    const bolts = [_]gpu.Bolt{
        .{ .from = .{ 120, 140 }, .to = .{ 680, 170 }, .width = 5, .core = white, .glow = .{ .r = 120, .g = 140, .b = 255, .a = 220 }, .seed = 1, .time = time },
        .{ .from = .{ 400, 230 }, .to = .{ 400, 520 }, .width = 7, .core = white, .glow = .{ .r = 190, .g = 120, .b = 255, .a = 220 }, .seed = 2, .time = time, .taper = 0.2, .detail = 5, .jitter = 0.08 },
        .{ .from = .{ 150, 540 }, .to = .{ 330, 300 }, .width = 3, .core = .{ .r = 255, .g = 245, .b = 200, .a = 255 }, .glow = .{ .r = 255, .g = 180, .b = 70, .a = 220 }, .seed = 3, .time = time, .rate = 8, .detail = 4, .jitter = 0.2 },
    };
    for (bolts) |bolt| for (bolt.emit(&out)) |shape| try f.world(.{ .shape = shape });
}
