const std = @import("std");
const ui = @import("gk_ui");
const bmfont = @import("gk_ui_bmfont");
const render = @import("gk_ui_raylib");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    try @import("cli.zig").main(init, "ui-shot", run);
}

fn run(init: std.process.Init, args: []const [:0]const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    if (args.len < 6 or (args.len - 6) % 2 != 0) {
        try err.writeAll("usage: ui-shot <file.uib> <element> <W> <H> <out.png> <font project dir> [--assets DIR] [--reference WIDTH,HEIGHT] [--zoom Z] [--bg RRGGBB] [--filter point|linear]\n");
        return 2;
    }
    const a = init.gpa;
    const io = init.io;
    const width = try std.fmt.parseInt(u31, args[2], 10);
    const height = try std.fmt.parseInt(u31, args[3], 10);
    if (width == 0 or height == 0) return error.InvalidSize;
    const pixels: [2]f32 = .{ @floatFromInt(width), @floatFromInt(height) };
    var assets = std.fs.path.dirname(args[0]) orelse ".";
    var reference: ?[2]f32 = null;
    var zoom: f32 = 1;
    var linear = false;
    var background: ui.draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
    var i: usize = 6;
    while (i < args.len) : (i += 2) {
        const key = args[i];
        const value = args[i + 1];
        if (ui.schema.eql(key, "--assets")) {
            assets = value;
        } else if (ui.schema.eql(key, "--reference")) {
            const comma = std.mem.indexOfScalar(u8, value, ',') orelse return error.InvalidSize;
            reference = .{ try std.fmt.parseFloat(f32, value[0..comma]), try std.fmt.parseFloat(f32, value[comma + 1 ..]) };
        } else if (ui.schema.eql(key, "--zoom")) {
            zoom = try std.fmt.parseFloat(f32, value);
        } else if (ui.schema.eql(key, "--filter")) {
            if (!ui.schema.eql(value, "point") and !ui.schema.eql(value, "linear")) return error.InvalidFilter;
            linear = ui.schema.eql(value, "linear");
        } else if (ui.schema.eql(key, "--bg")) {
            if (value.len != 6) return error.InvalidColor;
            var hex: [7]u8 = undefined;
            hex[0] = '#';
            @memcpy(hex[1..], value);
            background = ui.draw.Color.parse(&hex, 255) orelse return error.InvalidColor;
        } else return error.UnknownOption;
    }

    var loaded = try ui.uib.load(a, io, Io.Dir.cwd(), args[0]);
    defer loaded.deinit();
    var font_dir = try Io.Dir.cwd().openDir(io, args[5], .{});
    defer font_dir.close(io);
    var adapter = bmfont.BMFont.init(a, io, font_dir);
    defer adapter.deinit();
    const engine = adapter.engine();
    var t = try ui.tree.Tree.init(a, loaded.model, args[1], engine);
    defer t.deinit();
    var view = ui.layout.defaultView(&t, pixels);
    if (reference) |v| view.reference = v;
    view.zoom = zoom;
    var cache = ui.emit.Cache.init(a);
    defer cache.deinit();

    const frame = blk: {
        errdefer if (adapter.failedFile()) |path| err.print("FontCache: {s}\n", .{path}) catch {};
        _ = try ui.layout.ensure(&t, view);
        break :blk try cache.get(&t);
    };
    render.Window.open();
    if (!render.Window.isReady()) return error.DisplayUnavailable;
    defer render.Window.close();
    var renderer = render.Renderer.init(a);
    defer renderer.deinit();
    renderer.linear = linear;
    try renderer.prepare(frame.list, assets);
    try renderer.upload(engine, engine.takeUploads());
    var off = try render.Offscreen.init(width, height);
    defer off.deinit();
    off.begin(background);
    const rendered = renderer.execute(frame.list, width, height, .offscreen);
    off.end();
    try rendered;
    const rgba = try off.readRgba(a);
    defer a.free(rgba);
    var alpha: usize = 3;
    while (alpha < rgba.len) : (alpha += 4) rgba[alpha] = 255;
    try render.writePng(rgba, width, height, args[4]);
    try out.print("{s} {d}x{d}: {d} nodes, {d} commands → {s}\n", .{ args[1], width, height, t.nodes.len, frame.list.commands.len, args[4] });
    return 0;
}
