//! Pieces the sprite demos (horde, army) share: HUD line, CPU clock, ffmpeg pipe, small file helpers.
const std = @import("std");
const builtin = @import("builtin");
const host = @import("gk_host");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;

/// What the headless demos take from `std.process.Init`, so `tools/metal-check.zig` can run them inside an app that has no process `Init`.
pub const Env = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: *std.heap.ArenaAllocator,

    pub fn from(init: std.process.Init) Env {
        return .{ .gpa = init.gpa, .io = init.io, .arena = init.arena };
    }
};

pub const Hud = struct {
    a: std.mem.Allocator,
    // apiEngine() captures this address, so the engine must not move.
    engine: *host.text.Engine,
    screen: ui.Screen,
    revision: u64 = 1,

    /// `title` and `hint` must be static strings. The first text node is the status line.
    pub fn init(a: std.mem.Allocator, io: std.Io, canvas: [2]f32, title: []const u8, hint: ?[]const u8) !Hud {
        const engine = try a.create(host.text.Engine);
        errdefer a.destroy(engine);
        engine.* = try host.text.Engine.init(a, io, .{
            .atlas = .{},
            .assets = host.text.bundled_assets,
            .fallback = .none,
        });
        errdefer engine.deinit();
        _ = try engine.addStyle(.{ .name = "hud", .fonts = host.text.bundled_fonts, .size = 34, .mode = .sdf });
        const width = canvas[0] - 72;
        const line: ui.uib.Node = .{ .end = 2, .component = null, .local = .{
            .name = "Line",
            .offset = .{ 36, 30 },
            .size = .{ .w = .{ .px = width }, .h = .{ .px = 46 } },
            .text = .{ .style = "hud", .str = .{ .literal = title }, .tint = "#D8F2FF", .wrap = .none },
        } };
        const root: ui.uib.Node = .{ .end = 3, .component = null, .local = .{ .name = "Root" } };
        const hint_node: ui.uib.Node = .{ .end = 3, .component = null, .local = .{
            .name = "Hint",
            .offset = .{ 36, 84 },
            .size = .{ .w = .{ .px = width }, .h = .{ .px = 40 } },
            .text = .{ .style = "hud", .str = .{ .literal = hint orelse "" }, .tint = "#7E93B5", .wrap = .none },
        } };
        const hinted = [_]ui.uib.Node{ root, line, hint_node };
        const plain = [_]ui.uib.Node{ .{ .end = 2, .component = null, .local = .{ .name = "Root" } }, line };
        const nodes: []const ui.uib.Node = if (hint != null) &hinted else &plain;
        const document: ui.uib.Document = .{
            .name = "Demo",
            .kind = .screen,
            .canvas = canvas,
            .base = null,
            .root = 0,
            .exposes = &.{},
            .states = &.{},
            .behaviors = &.{},
        };
        const project: ui.Project = .{
            .arena = .init(a),
            .model = .{ .documents = &.{document}, .nodes = nodes, .textures = &.{} },
            .content_hash = 0,
        };
        const screen = try project.create(a, document.name, .{ .pixels = canvas, .engine = engine.apiEngine() });
        return .{ .a = a, .engine = engine, .screen = screen };
    }

    pub fn deinit(h: *Hud) void {
        h.screen.deinit();
        h.engine.deinit();
        h.a.destroy(h.engine);
    }

    pub fn setLine(h: *Hud, line: []const u8) void {
        h.screen.node(h.screen.runtime.publicId(1)).set(.text, .{ .literal = line }) catch {};
    }

    /// The HUD as the last layer of a frame; pair it with `gpu.Text.capture(h.engine.apiEngine())`.
    pub fn layer(h: *Hud) !gpu.Layer {
        const frame = try h.screen.collect();
        if (frame.changed) h.revision +%= 1;
        return .{ .ui = .{
            .commands = frame.list.commands,
            .paint_table = frame.list.paint_table,
            .mask_table = frame.list.mask_table,
            .has_view3d = frame.list.has_view3d,
            .canvas_scale = frame.canvas_scale,
            .revision = h.revision,
            .patched = frame.patched,
        } };
    }
};

pub fn cpuTime() u64 {
    if (builtin.os.tag != .linux) return sdl.SDL_GetTicksNS();
    var time: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &time) != 0) return sdl.SDL_GetTicksNS();
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

pub fn fullPath(a: std.mem.Allocator, path: []const u8) ![]u8 {
    const ext = std.fs.path.extension(path);
    if (ext.len == 0) return std.fmt.allocPrint(a, "{s}-full.mp4", .{path});
    return std.fmt.allocPrint(a, "{s}-full{s}", .{ path[0 .. path.len - ext.len], ext });
}

pub fn finishEncoder(io: std.Io, child: *std.process.Child) !void {
    child.stdin.?.close(io);
    child.stdin = null;
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return error.EncoderFailed;
}

/// Saves a failed-check picture for inspection. Best effort: a read-only working directory (an iOS app) just skips it.
pub fn keepCheckPng(io: std.Io, a: std.mem.Allocator, target: anytype, path: [:0]const u8) void {
    ensureParent(io, path) catch return;
    target.writePng(a, path) catch {};
}

pub fn ensureParent(io: std.Io, path: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| {
        if (dir.len != 0) try std.Io.Dir.cwd().createDirPath(io, dir);
    }
}

/// ffmpeg reading raw RGBA frames on stdin and writing the full-size file plus a downscaled Discord copy.
/// `size` is "WxH", `discord_scale` is "W:H".
pub fn spawnEncoder(io: std.Io, a: std.mem.Allocator, path: []const u8, full: []const u8, size: []const u8, discord_scale: []const u8) !std.process.Child {
    return std.process.spawn(io, .{
        .argv = &.{
            "ffmpeg",                                       "-hide_banner",                                                                                     "-loglevel",     "warning",    "-nostdin",                "-y",
            "-f",                                           "rawvideo",                                                                                         "-pixel_format", "rgba",       "-video_size",             size,
            "-framerate",                                   "60",                                                                                               "-i",            "pipe:0",     "-filter_complex_threads", "2",
            "-filter_complex",                              try std.fmt.allocPrint(a, "[0:v]split=2[full][small];[small]scale={s}[discord]", .{discord_scale}), "-map",          "[full]",     "-c:v",                    "libx264",
            "-threads",                                     "4",                                                                                                "-preset",       "veryfast",   "-crf",                    "20",
            "-pix_fmt",                                     "yuv420p",                                                                                          "-movflags",     "+faststart", "-g",                      "120",
            try std.fmt.allocPrint(a, "file:{s}", .{full}), "-map",                                                                                             "[discord]",     "-c:v",       "libx264",                 "-threads",
            "2",                                            "-preset",                                                                                          "veryfast",      "-crf",       "23",                      "-maxrate",
            "1700k",                                        "-bufsize",                                                                                         "800k",          "-pix_fmt",   "yuv420p",                 "-movflags",
            "+faststart",                                   try std.fmt.allocPrint(a, "file:{s}", .{path}),
        },
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .inherit,
    });
}
