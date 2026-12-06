//! World 2D demo (GKIT-115.6 to 115.9): one scene file per feature in `tools/world2d/`, drawn through the real drawer into
//! offscreen targets of several window sizes.
//!
//!   zig build world2d-demo                  writes artifacts/world2d/NAME.png
//!   zig build world2d-demo -- --out DIR     the pictures into DIR
//!   zig build world2d-demo -- --check       renders and asserts the pixels each scene must have
//!
//! To add a scene: write `world2d/NAME.zig` with `pub const name` and `pub fn run(rig: *const Rig) !void`, then list it in `scenes`.
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const sdl = host.sdl;
const Rig = @import("world2d/rig.zig").Rig;

const scenes = .{ @import("world2d/beams.zig"), @import("world2d/camera.zig"), @import("world2d/shapes.zig"), @import("world2d/text.zig") };
const usage = "usage: zig build world2d-demo -- [--out DIR] [--check]\n";

pub fn main(init: std.process.Init) !void {
    defer sdl.SDL_Quit();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    run(init.gpa, init.io, args[1..]) catch |failure| {
        std.debug.print("world2d-demo: {s}: {s}\n", .{ @errorName(failure), sdl.SDL_GetError() });
        return failure;
    };
}

/// The whole demo with `main`'s arguments; the iOS metal check (`tools/metal-check.zig`) calls it too.
pub fn run(gpa: std.mem.Allocator, io: std.Io, args: []const [:0]const u8) !void {
    var out_dir: []const u8 = "artifacts/world2d";
    var check_only = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--out") and i + 1 < args.len) {
            i += 1;
            out_dir = args[i];
        } else if (std.mem.eql(u8, args[i], "--check")) {
            check_only = true;
        } else {
            std.debug.print("{s}", .{usage});
            return error.InvalidArguments;
        }
    }
    const a = gpa;
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(a, device, .{ .max_quads = 4096 });
    defer drawer.deinit();
    const rig: Rig = .{ .a = a, .device = device, .drawer = &drawer, .out_dir = out_dir, .io = io, .check_only = check_only };
    inline for (scenes) |scene| try scene.run(&rig);
    if (check_only) std.debug.print("world2d-demo: all checks passed\n", .{});
}
