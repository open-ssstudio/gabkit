const std = @import("std");
const shot_view = @import("gk_ui_shot_view");
const ui = @import("gk_ui");
const fonts = @import("gk_ui_font_assets");
const render = @import("gk_ui_raylib");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    try @import("cli.zig").main(init, "ui-shot", run);
}

fn run(init: std.process.Init, args: []const [:0]const u8, out: *Io.Writer, err: *Io.Writer) !u8 {
    if (args.len < 6 or (args.len - 6) % 2 != 0) {
        try err.writeAll("usage: ui-shot <file.uib> <element> <W> <H> <out.png> <font asset root> [--mode sdf|bitmap] [--assets DIR] [--reference WIDTH,HEIGHT] [--zoom Z] " ++ shot_view.usage ++ " [--bg RRGGBB] [--filter point|linear] [--runtime-texture NODE=FILE] [--rects OUT.json]\n");
        return 2;
    }
    const a = init.gpa;
    const io = init.io;
    const width = try std.fmt.parseInt(u31, args[2], 10);
    const height = try std.fmt.parseInt(u31, args[3], 10);
    if (width == 0 or height == 0) return error.InvalidSize;
    const pixels: [2]f32 = .{ @floatFromInt(width), @floatFromInt(height) };
    var mode: ?ui.text_api.GlyphMode = null;
    var assets = std.fs.path.dirname(args[0]) orelse ".";
    var reference: ?[2]f32 = null;
    var zoom: f32 = 1;
    var scaler: ?ui.schema.CanvasScaler = null;
    var safe: [4]f32 = .{ 0, 0, 0, 0 };
    var linear = false;
    var runtime_texture: ?shot_view.RuntimeTexture = null;
    var rects_path: ?[:0]const u8 = null;
    var background: ui.draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
    var i: usize = 6;
    while (i < args.len) : (i += 2) {
        const key = args[i];
        const value = args[i + 1];
        if (ui.schema.eql(key, "--assets")) {
            assets = value;
        } else if (ui.schema.eql(key, "--mode")) {
            mode = std.meta.stringToEnum(ui.text_api.GlyphMode, value) orelse return error.InvalidGlyphMode;
        } else if (ui.schema.eql(key, "--reference")) {
            const comma = std.mem.indexOfScalar(u8, value, ',') orelse return error.InvalidSize;
            reference = .{ try std.fmt.parseFloat(f32, value[0..comma]), try std.fmt.parseFloat(f32, value[comma + 1 ..]) };
        } else if (ui.schema.eql(key, "--zoom")) {
            zoom = try std.fmt.parseFloat(f32, value);
        } else if (ui.schema.eql(key, "--scaler")) {
            scaler = try shot_view.parseScaler(value);
        } else if (ui.schema.eql(key, "--safe")) {
            safe = try shot_view.parseSafe(value);
        } else if (ui.schema.eql(key, "--runtime-texture")) {
            runtime_texture = try shot_view.RuntimeTexture.parse(value);
        } else if (ui.schema.eql(key, "--rects")) {
            rects_path = value;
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

    const bytes = try Io.Dir.cwd().readFileAlloc(io, args[0], a, .limited(1 << 30));
    defer a.free(bytes);
    const catalog = try fonts.readCatalog(init, args[0], mode, err);
    var project = try ui.Project.loadWithCatalog(a, bytes, catalog);
    defer project.deinit();
    var engine = try fonts.load(init, a, project, catalog, args[5], err);
    defer engine.deinit();
    var screen = try project.create(a, args[1], .{ .pixels = pixels, .engine = engine.apiEngine() });
    defer screen.deinit();
    screen.setCanvas(pixels, reference);
    screen.setZoom(zoom);
    screen.setScaler(scaler);
    screen.setSafeArea(safe);
    const context = try render.OffscreenContext.open();
    defer context.close();
    var renderer = render.Renderer.init(a);
    defer renderer.deinit();
    renderer.linear = linear;
    var runtime_handle: ?render.rl.Texture2D = null;
    defer if (runtime_handle) |texture| render.rl.UnloadTexture(texture);
    if (runtime_texture) |replacement| {
        const node = screen.runtime.find(replacement.node) orelse return error.UnknownNode;
        const texture = render.rl.LoadTexture(replacement.path.ptr);
        if (texture.id == 0) return error.TextureLoadFailed;
        runtime_handle = texture;
        render.rl.SetTextureFilter(texture, if (linear) render.rl.TEXTURE_FILTER_BILINEAR else render.rl.TEXTURE_FILTER_POINT);
        render.rl.SetTextureWrap(texture, render.rl.TEXTURE_WRAP_CLAMP);
        const id = try screen.registerTexture("runtime/shot-image", @intCast(texture.width), @intCast(texture.height), null);
        try screen.runtime.setTexture(node, id);
        try renderer.bind(.{ .textures = project.model.textures, .commands = &.{} });
        try renderer.setTexture(id, texture);
    }
    const frame = try screen.frame();
    try renderer.prepare(frame.list, assets);
    try renderer.upload(frame.atlases, frame.uploads);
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
    if (rects_path) |path| {
        var json: Io.Writer.Allocating = .init(a);
        defer json.deinit();
        try shot_view.writeRects(&json.writer, a, &screen.runtime, pixels);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = json.written() });
    }
    try out.print("{s} {d}x{d}: {d} nodes, {d} commands → {s}\n", .{ args[1], width, height, screen.runtime.nodes.len, frame.list.commands.len, args[4] });
    return 0;
}
