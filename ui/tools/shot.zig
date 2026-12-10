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
        try err.writeAll("usage: ui-shot <file.uib> <element> <W> <H> <out.png> <font asset root> [--mode sdf|bitmap] [--assets DIR] [--reference WIDTH,HEIGHT] [--zoom Z] " ++ shot_view.usage ++ " [--bg RRGGBB] [--filter point|linear] [--runtime-texture NODE=FILE] [--rects OUT.json] [--clip NAME [--at SECONDS]: the screen's clip NAME posed at SECONDS, 0 by default; NAME@SECONDS also works] [--clip NAME --frames N: one contact sheet of N evenly spaced frames, each labelled with its time] [--font-sets SETS.zon --use-font-set NAME: also writes OUT-NAME.png after the switch, and --rects then describes the screen after it]\n");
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
    var font_sets_path: ?[:0]const u8 = null;
    var use_font_set: ?[:0]const u8 = null;
    var clip_options: shot_view.ClipOptions = .{};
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
        } else if (ui.schema.eql(key, "--font-sets")) {
            font_sets_path = value;
        } else if (ui.schema.eql(key, "--use-font-set")) {
            use_font_set = value;
        } else if (ui.schema.eql(key, "--clip")) {
            try clip_options.setClip(value);
        } else if (ui.schema.eql(key, "--at")) {
            try clip_options.setAt(value);
        } else if (ui.schema.eql(key, "--frames")) {
            try clip_options.setFrames(value);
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
    // `--font-sets` is a ZON list of font sets; the shot is drawn, the set made current, and drawn again beside it.
    var sets: []const fonts.FontSet = &.{};
    var set_files: std.ArrayList([]const u8) = .empty;
    if (font_sets_path) |path| {
        const arena = init.arena.allocator();
        const source = try arena.dupeSentinel(u8, try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20)), 0);
        var diag: std.zon.parse.Diagnostics = undefined;
        sets = std.zon.parse.fromSlice([]const fonts.FontSet, .{ .gpa = a, .arena = arena, .source = source, .diagnostics = &diag }) catch |e| {
            if (e == error.ParseZon) try err.print("{f}\n", .{diag.fmt(path)});
            return e;
        };
        for (sets) |set| {
            for (set.variants) |variant| for (variant.fonts) |file| try set_files.append(arena, file.path);
            for (set.fallbacks) |file| try set_files.append(arena, file.path);
        }
    }
    var engine = try fonts.loadWithFiles(init, a, project, catalog, args[5], set_files.items, err);
    defer engine.deinit();
    for (sets) |set| try engine.addFontSet(set);
    var screen = try project.create(a, args[1], .{ .pixels = pixels, .engine = engine.apiEngine() });
    defer screen.deinit();
    screen.setCanvas(pixels, reference);
    screen.setZoom(zoom);
    screen.setScaler(scaler);
    screen.setSafeArea(safe);
    clip_options.validate(use_font_set != null) catch |e| {
        try err.print("{s}\n", .{shot_view.ClipOptions.problem(e)});
        return e;
    };
    var pose: ?ui.clip.Handle = null;
    var clip_length: f32 = 0;
    if (clip_options.name) |name| {
        const h = screen.playNamed(name, .{}) catch |e| {
            try err.print("--clip: no clip '{s}' that plays on its own in {s}\n", .{ name, args[1] });
            return e;
        };
        try screen.pause(h);
        clip_length = clipLength(&screen, name).?;
        try screen.seek(h, clip_options.at orelse 0, .{});
        pose = h;
    }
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
    if (clip_options.frames) |count| {
        const sheet = shot_view.ContactSheet.init(count, width, height) catch {
            try err.print("--frames {d} of {d}x{d} makes a sheet over {d} pixels on a side; use fewer frames or a smaller size\n", .{ count, width, height, shot_view.ContactSheet.max_side });
            return 2;
        };
        const grid = try sheet.alloc(a);
        defer a.free(grid);
        for (0..count) |index| {
            const seconds = shot_view.sheetTime(clip_length, index, count);
            try screen.seek(pose.?, seconds, .{});
            const shot = try drawFrame(a, &screen, &renderer, assets, width, height, background);
            defer a.free(shot.rgba);
            sheet.put(grid, index, shot.rgba, seconds);
        }
        try render.writePng(grid, sheet.width, sheet.height, args[4]);
        try out.print("{s} {s}: {d} frames of {d}x{d} over {d:.2}s → {s}\n", .{ args[1], clip_options.name.?, count, width, height, clip_length, args[4] });
    } else {
        var pass: usize = 0;
        var out_path: [:0]const u8 = args[4];
        while (true) : (pass += 1) {
            const shot = try drawFrame(a, &screen, &renderer, assets, width, height, background);
            defer a.free(shot.rgba);
            try render.writePng(shot.rgba, width, height, out_path);
            try out.print("{s} {d}x{d}: {d} nodes, {d} commands → {s}\n", .{ args[1], width, height, screen.runtime.nodes.len, shot.commands, out_path });
            const set = use_font_set orelse break;
            if (pass == 1) break;
            try screen.useFontSet(&engine, set);
            const stem = if (std.mem.endsWith(u8, args[4], ".png")) args[4][0 .. args[4].len - 4] else args[4];
            const safe_name = try init.arena.allocator().dupe(u8, set);
            for (safe_name) |*ch| {
                if (!std.ascii.isAlphanumeric(ch.*) and ch.* != '-' and ch.* != '_') ch.* = '_';
            }
            out_path = try std.fmt.allocPrintSentinel(init.arena.allocator(), "{s}-{s}.png", .{ stem, safe_name }, 0);
        }
    }
    if (rects_path) |path| {
        var json: Io.Writer.Allocating = .init(a);
        defer json.deinit();
        try shot_view.writeRects(&json.writer, a, &screen.runtime, pixels);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = json.written() });
    }
    return 0;
}

/// The length of the screen's clip `name` in seconds, or null when the document has no such clip.
fn clipLength(screen: *const ui.Screen, name: []const u8) ?f32 {
    const model = screen.runtime.model;
    const d = model.documents[screen.runtime.document_index];
    for (d.clip_names, 0..) |n, i| if (ui.schema.eql(n, name)) return model.clips[d.first_clip + i].length;
    return null;
}

/// Draws the screen's current frame and reads it back as opaque RGBA, owned by the caller.
fn drawFrame(a: std.mem.Allocator, screen: *ui.Screen, renderer: *render.Renderer, assets: []const u8, width: u31, height: u31, background: ui.draw.Color) !struct { rgba: []u8, commands: usize } {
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
    var alpha: usize = 3;
    while (alpha < rgba.len) : (alpha += 4) rgba[alpha] = 255;
    return .{ .rgba = rgba, .commands = frame.list.commands.len };
}
