//! gum-shot: renders a command list (JSON file or the built-in demo) to a PNG through the raylib backend.
//!
//!   gum-shot --demo [--project-dir DIR] [--out out.png]
//!   gum-shot --json scene.json [--project-dir DIR] [--out out.png] [--size WxH] [--bg RRGGBB] [--filter nearest|bilinear]
//!
//! Defaults: project dir `.`, out `shot.png`, size 540x300 (demo) / 1080x2160 (the resss02 reference), bg 1C1520, filter nearest.

const std = @import("std");
const gk = @import("gk_gum_raylib");

pub fn main(init: std.process.Init) !u8 {
    gk.Window.quietLogs();
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var json_path: ?[]const u8 = null;
    var demo = false;
    var project_dir: []const u8 = ".";
    var out: []const u8 = "shot.png";
    var width: u32 = 0;
    var height: u32 = 0;
    var bg = gk.renderer.parseColor("1C1520").?;
    var filter: gk.Filter = .nearest;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a: []const u8 = args[i];
        if (std.mem.eql(u8, a, "--demo")) {
            demo = true;
            continue;
        }
        i += 1;
        if (i >= args.len) return usage();
        const v: []const u8 = args[i];
        if (std.mem.eql(u8, a, "--json")) json_path = v else if (std.mem.eql(u8, a, "--project-dir")) project_dir = v else if (std.mem.eql(u8, a, "--out")) out = v else if (std.mem.eql(u8, a, "--bg")) {
            bg = gk.renderer.parseColor(v) orelse return usage();
        } else if (std.mem.eql(u8, a, "--filter")) {
            filter = std.meta.stringToEnum(gk.Filter, v) orelse return usage();
        } else if (std.mem.eql(u8, a, "--size")) {
            const x = std.mem.indexOfScalar(u8, v, 'x') orelse return usage();
            width = std.fmt.parseInt(u32, v[0..x], 10) catch return usage();
            height = std.fmt.parseInt(u32, v[x + 1 ..], 10) catch return usage();
        } else return usage();
    }
    if (!demo and json_path == null) return usage();

    const list = if (demo) blk: {
        if (width == 0) width = 540;
        if (height == 0) height = 300;
        break :blk try gk.scene.demo(arena, project_dir);
    } else blk: {
        if (width == 0) width = 1080;
        if (height == 0) height = 2160;
        const text = try gk.scene.readFile(arena, json_path.?);
        break :blk try gk.scene.parseJson(arena, text);
    };

    gk.Window.open();
    defer gk.Window.close();
    if (!gk.Window.isReady()) {
        std.debug.print("gum-shot: cannot open a GL context\n", .{});
        return 2;
    }
    var r = try gk.Renderer.init(init.gpa, project_dir, .{ .filter = filter });
    defer r.deinit();
    gk.renderer.renderToPng(init.gpa, &r, list, width, height, bg, try arena.dupeSentinel(u8, out, 0)) catch |e| {
        std.debug.print("gum-shot: {s}\n", .{@errorName(e)});
        return 1;
    };
    std.debug.print("wrote {s} ({d}x{d})\n", .{ out, width, height });
    return 0;
}

fn usage() u8 {
    std.debug.print("usage: gum-shot (--demo | --json scene.json) [--project-dir DIR] [--out png] [--size WxH] [--bg RRGGBB] [--filter nearest|bilinear]\n", .{});
    return 2;
}
