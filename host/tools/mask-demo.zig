//! Soft-mask demo (U8): four masks on one 480 x 800 screen, built in code so the demo needs no baked project.
//!
//!   1. an icon-shaped sprite mask over a portrait (plain, and rotated by 25 degrees),
//!   2. a nine-slice rounded panel masking a scrolling list of rows with text,
//!   3. a two-side fade strip over a horizontally scrolling row of tiles,
//!   4. an inverted star mask cutting a hole in a banner and its text.
//!
//!   zig build mask-demo -- --shot FILE.png            one frame, 960 x 1600
//!   zig build mask-demo -- --frames DIR N             N frames of both scrollers (frame-000.png ...), for a video
//!   zig build mask-demo -- --check                    renders a frame and asserts pixels the masks must hide or show
//!   zig build mask-demo -- --materials FILE.png       materials on masked nodes (glow, a custom shader, a scrim), 720 x 1600
//!
//! The art is drawn by `tools/mask/gen-art.py`.
const std = @import("std");
const host = @import("gk_host");
const common = @import("demo-common.zig");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;
const uib = ui.uib;

const canvas: [2]f32 = .{ 480, 800 };
const scale = 2;
const usage = "usage: zig build mask-demo -- [--shot FILE.png | --frames DIR N | --check | --materials FILE.png | --material-screen FILE.png | --material-kinds DIR]\n";
const bg: ui.draw.Color = .{ .r = 18, .g = 20, .b = 28, .a = 255 };

const art = [_]struct { path: []const u8, bytes: []const u8, w: u32, h: u32 }{
    .{ .path = "white.png", .bytes = @embedFile("mask/white.png"), .w = 4, .h = 4 },
    .{ .path = "portrait.png", .bytes = @embedFile("mask/portrait.png"), .w = 128, .h = 128 },
    .{ .path = "star.png", .bytes = @embedFile("mask/star.png"), .w = 64, .h = 64 },
    .{ .path = "panel.png", .bytes = @embedFile("mask/panel.png"), .w = 32, .h = 32 },
    .{ .path = "fade.png", .bytes = @embedFile("mask/fade.png"), .w = 48, .h = 48 },
};

const rows = 14;
const row_height = 60;
const tiles = 14;
const tile_pitch = 72;
const list_view = 300;
const strip_view = 432;

fn px(w: f32, h: f32) ui.schema.Size {
    return .{ .w = .{ .px = w }, .h = .{ .px = h } };
}

const Builder = struct {
    nodes: std.ArrayList(uib.Node) = .empty,
    a: std.mem.Allocator,

    fn open(b: *Builder, local: ui.schema.Node) !usize {
        try b.nodes.append(b.a, .{ .end = 0, .component = null, .local = local });
        return b.nodes.items.len - 1;
    }

    fn close(b: *Builder, index: usize) void {
        b.nodes.items[index].end = @intCast(b.nodes.items.len);
    }

    fn leaf(b: *Builder, local: ui.schema.Node) !void {
        b.close(try b.open(local));
    }
};

fn sprite(name: []const u8, tex: []const u8, x: f32, y: f32, w: f32, h: f32, tint: []const u8) ui.schema.Node {
    return .{ .name = name, .offset = .{ x, y }, .size = px(w, h), .sprite = .{ .tex = tex, .tint = tint } };
}

fn label(name: []const u8, x: f32, y: f32, w: f32, str: []const u8, style: []const u8, tint: []const u8) ui.schema.Node {
    return .{ .name = name, .offset = .{ x, y }, .size = px(w, 24), .text = .{ .style = style, .str = .{ .literal = str }, .tint = tint, .wrap = .none } };
}

const row_names = blk: {
    var names: [rows][]const u8 = undefined;
    for (&names, 0..) |*n, i| n.* = std.fmt.comptimePrint("Row{d}", .{i});
    break :blk names;
};
const row_text = blk: {
    var text: [rows][]const u8 = undefined;
    for (&text, 0..) |*t, i| t.* = std.fmt.comptimePrint("Row {d}: under a rounded mask", .{i + 1});
    break :blk text;
};
const tile_names = blk: {
    var names: [tiles][]const u8 = undefined;
    for (&names, 0..) |*n, i| n.* = std.fmt.comptimePrint("Tile{d}", .{i});
    break :blk names;
};
const tile_tints = [_][]const u8{ "#FFFFFF", "#FFD6A8", "#B8E4FF", "#E8C4FF", "#C8FFC8", "#FFC4C4", "#FFF2A8" };

fn build(a: std.mem.Allocator) ![]uib.Node {
    var b: Builder = .{ .a = a };
    errdefer b.nodes.deinit(a);
    const root = try b.open(.{ .name = "Root", .size = px(canvas[0], canvas[1]) });
    try b.leaf(label("Title", 24, 14, 432, "Soft masks", "title", "#D8F2FF"));

    // 1. Icon masks. The mask node draws nothing itself; its child shows through the star.
    try b.leaf(label("IconLabel", 24, 52, 432, "sprite mask: plain, original, rotated", "label", "#7E93B5"));
    const icon = try b.open(.{ .name = "IconMask", .offset = .{ 24, 78 }, .size = px(120, 120), .mask = true, .sprite = .{ .tex = "star.png" } });
    try b.leaf(sprite("Portrait", "portrait.png", 0, 0, 120, 120, "#FFFFFF"));
    b.close(icon);
    try b.leaf(sprite("Plain", "portrait.png", 170, 78, 120, 120, "#FFFFFF"));
    const rotated = try b.open(.{ .name = "RotatedMask", .offset = .{ 340, 88 }, .size = px(100, 100), .rotation = 25, .mask = true, .sprite = .{ .tex = "star.png" } });
    try b.leaf(sprite("Portrait", "portrait.png", 0, 0, 100, 100, "#FFFFFF"));
    b.close(rotated);

    // 2. A nine-slice panel masks a scrolling list. The panel draws its own graphic too.
    try b.leaf(label("ListLabel", 24, 214, 432, "nine-slice mask over a scrolling list", "label", "#7E93B5"));
    const panel = try b.open(.{
        .name = "ListPanel",
        .offset = .{ 24, 240 },
        .size = px(432, list_view),
        .mask = true,
        .mask_show_graphic = true,
        .nine = .{ .tex = "panel.png", .border = 8, .border_scale = 2, .tint = "#26324A" },
    });
    const clip = try b.open(.{ .name = "Clip", .size = px(432, list_view), .clip = true });
    const content = try b.open(.{ .name = "Content", .size = px(432, rows * row_height) });
    for (0..rows) |i| {
        const row = try b.open(.{ .name = row_names[i], .offset = .{ 0, @floatFromInt(i * row_height) }, .size = px(432, row_height - 4) });
        try b.leaf(sprite("Bg", "white.png", 0, 0, 432, row_height - 4, if (i % 2 == 0) "#34456A" else "#41547F"));
        try b.leaf(sprite("Icon", "portrait.png", 12, 6, 44, 44, "#FFFFFF"));
        try b.leaf(label("Text", 68, 15, 340, row_text[i], "body", "#F2F6FF"));
        b.close(row);
    }
    b.close(content);
    b.close(clip);
    b.close(panel);

    // 3. A two-side fade strip masks a horizontal scroller.
    try b.leaf(label("FadeLabel", 24, 552, 432, "two-side fade over a horizontal scroll", "label", "#7E93B5"));
    const fade = try b.open(.{
        .name = "FadeMask",
        .offset = .{ 24, 578 },
        .size = px(strip_view, 84),
        .mask = true,
        .nine = .{ .tex = "fade.png", .border = 16, .border_scale = 2 },
    });
    const clip2 = try b.open(.{ .name = "Clip", .size = px(strip_view, 84), .clip = true });
    const strip = try b.open(.{ .name = "Strip", .size = px(tiles * tile_pitch, 84) });
    for (0..tiles) |i| try b.leaf(sprite(tile_names[i], "portrait.png", @floatFromInt(i * tile_pitch + 4), 6, 64, 72, tile_tints[i % tile_tints.len]));
    b.close(strip);
    b.close(clip2);
    b.close(fade);

    // 4. An inverted mask: the banner and its text show everywhere except through the star.
    try b.leaf(label("HoleLabel", 24, 680, 432, "inverted mask", "label", "#7E93B5"));
    const hole = try b.open(.{ .name = "HoleMask", .offset = .{ 190, 706 }, .size = px(100, 84), .mask = true, .mask_invert = true, .sprite = .{ .tex = "star.png" } });
    try b.leaf(sprite("Banner", "white.png", -166, 0, 432, 84, "#C0507A"));
    try b.leaf(.{
        .name = "BannerText",
        .offset = .{ -166, 18 },
        .size = px(432, 48),
        .text = .{ .style = "title", .str = .{ .literal = "GabKit soft masks" }, .tint = "#FFF2D6", .halign = .center, .wrap = .none },
    });
    b.close(hole);
    b.close(root);
    return b.nodes.toOwnedSlice(a);
}

const Demo = struct {
    a: std.mem.Allocator,
    engine: *host.text.Engine,
    screen: ui.Screen,
    textures: [art.len]?gpu.Texture = @splat(null),
    model_textures: []uib.Texture,
    model_documents: []uib.Document,
    layer: [1]gpu.Layer = undefined,
    revision: u64 = 1,
    content: ui.host.Id,
    strip: ui.host.Id,

    fn init(a: std.mem.Allocator, io: std.Io, nodes: []const uib.Node, drawer: *gpu.Drawer) !Demo {
        const engine = try a.create(host.text.Engine);
        errdefer a.destroy(engine);
        engine.* = try host.text.Engine.init(a, io, .{ .atlas = .{}, .assets = host.text.bundled_assets, .fallback = .none });
        errdefer engine.deinit();
        _ = try engine.addStyle(.{ .name = "title", .fonts = host.text.bundled_fonts, .size = 34, .mode = .sdf });
        _ = try engine.addStyle(.{ .name = "body", .fonts = host.text.bundled_fonts, .size = 22, .mode = .sdf });
        _ = try engine.addStyle(.{ .name = "label", .fonts = host.text.bundled_fonts, .size = 16, .mode = .sdf });
        // The screen keeps pointers into the model, so its tables live on the heap until deinit.
        const textures = try a.alloc(uib.Texture, art.len);
        errdefer a.free(textures);
        for (textures, art) |*t, source| t.* = .{ .path = source.path, .width = source.w, .height = source.h };
        const documents = try a.alloc(uib.Document, 1);
        errdefer a.free(documents);
        documents[0] = .{ .name = "Masks", .kind = .screen, .canvas = canvas, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} };
        const project: ui.Project = .{
            .arena = .init(a),
            .model = .{ .documents = documents, .nodes = nodes, .textures = textures },
            .content_hash = 0,
        };
        var screen = try project.create(a, "Masks", .{ .pixels = .{ canvas[0] * scale, canvas[1] * scale }, .engine = engine.apiEngine() });
        errdefer screen.deinit();
        screen.setCanvas(.{ canvas[0] * scale, canvas[1] * scale }, canvas);
        var d: Demo = .{
            .a = a,
            .engine = engine,
            .screen = screen,
            .model_textures = textures,
            .model_documents = documents,
            .content = screen.runtime.find("ListPanel/Clip/Content") orelse return error.MissingNode,
            .strip = screen.runtime.find("FadeMask/Clip/Strip") orelse return error.MissingNode,
        };
        errdefer d.deinit(drawer);
        for (&d.textures, art) |*slot, source| slot.* = try drawer.loadImage(source.bytes, .{});
        return d;
    }

    fn deinit(d: *Demo, drawer: *gpu.Drawer) void {
        for (d.textures) |t| if (t) |texture| drawer.releaseTexture(texture);
        d.screen.deinit();
        d.engine.deinit();
        d.a.destroy(d.engine);
        d.a.free(d.model_textures);
        d.a.free(d.model_documents);
    }

    /// The list scrolled `list` canvas pixels up and the strip `strip` pixels left.
    fn frame(d: *Demo, list: f32, strip: f32) !gpu.Frame {
        try d.screen.node(d.content).setPositionOffset(.{ 0, -list });
        try d.screen.node(d.strip).setPositionOffset(.{ -strip, 0 });
        const display = try d.screen.collectPaint(true);
        if (display.changed) d.revision +%= 1;
        d.layer[0] = .{ .ui = .{
            .commands = display.list.commands,
            .paint_table = display.list.paint_table,
            .mask_table = display.list.mask_table,
            .textures = &d.textures,
            .canvas_scale = display.canvas_scale,
            .revision = d.revision,
            .patched = display.patched,
        } };
        return .{ .layers = &d.layer, .text = .capture(d.engine.apiEngine()), .clear = bg };
    }
};

pub fn main(init: std.process.Init) !void {
    defer sdl.SDL_Quit();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    run(init.gpa, init.io, args[1..]) catch |failure| {
        std.debug.print("mask-demo: {s}: {s}\n", .{ @errorName(failure), sdl.SDL_GetError() });
        return failure;
    };
}

const Mode = union(enum) { shot: [:0]const u8, frames: struct { dir: []const u8, count: u32 }, check, materials: [:0]const u8, material_screen: [:0]const u8, material_kinds: []const u8 };

/// The whole demo with `main`'s arguments; the iOS metal check (`tools/metal-check.zig`) calls it too.
pub fn run(gpa: std.mem.Allocator, io: std.Io, args: []const [:0]const u8) !void {
    const mode: Mode = if (args.len == 2 and std.mem.eql(u8, args[0], "--shot"))
        .{ .shot = args[1] }
    else if (args.len == 3 and std.mem.eql(u8, args[0], "--frames"))
        .{ .frames = .{ .dir = args[1], .count = try std.fmt.parseInt(u32, args[2], 10) } }
    else if (args.len == 1 and std.mem.eql(u8, args[0], "--check"))
        .check
    else if (args.len == 2 and std.mem.eql(u8, args[0], "--materials"))
        .{ .materials = args[1] }
    else if (args.len == 2 and std.mem.eql(u8, args[0], "--material-screen"))
        .{ .material_screen = args[1] }
    else if (args.len == 2 and std.mem.eql(u8, args[0], "--material-kinds"))
        .{ .material_kinds = args[1] }
    else {
        std.debug.print("{s}", .{usage});
        return if (args.len == 0) {} else error.InvalidArguments;
    };
    const a = gpa;
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(a, device, .{ .linear = true });
    defer drawer.deinit();
    if (mode == .materials) return materialsShot(io, a, &drawer, device, mode.materials);
    if (mode == .material_screen) return materialScreenShot(io, a, &drawer, device, mode.material_screen);
    if (mode == .material_kinds) return materialKindsShots(io, a, &drawer, device, mode.material_kinds);
    var target = try gpu.Offscreen.init(device, canvas[0] * scale, canvas[1] * scale);
    defer target.deinit();
    const nodes = try build(a);
    defer a.free(nodes);
    var demo = try Demo.init(a, io, nodes, &drawer);
    defer demo.deinit(&drawer);

    switch (mode) {
        .shot => |path| {
            _ = try drawer.render(target, try demo.frame(70, 150));
            try target.writePng(a, path);
        },
        .frames => |spec| {
            try std.Io.Dir.cwd().createDirPath(io, spec.dir);
            for (0..spec.count) |i| {
                const t: f32 = @floatFromInt(i);
                // The list wraps once per clip; the strip scrolls steadily.
                const list = @mod(t * 9, @as(f32, rows * row_height - list_view));
                const strip = @mod(t * 12, @as(f32, tiles * tile_pitch - strip_view));
                _ = try drawer.render(target, try demo.frame(list, strip));
                const path = try std.fmt.allocPrintSentinel(a, "{s}/frame-{d:0>3}.png", .{ spec.dir, i }, 0);
                defer a.free(path);
                try target.writePng(a, path);
            }
        },
        .check => try check(io, a, &drawer, &target, &demo),
        .materials, .material_screen, .material_kinds => unreachable,
    }
}

// Materials named by a screen file (docs/ui-stack.md "Materials"), through the bake: a preset, the same preset with values of
// the node's own, and one clip with two material tracks per column, played from 0, 0.5 and 1 of its length.
const screen_canvas: [2]f32 = .{ 416, 128 };
const material_screen =
    \\.{ .name = "M5", .kind = .screen, .canvas = .{ 416, 128 },
    \\  .root = .{ .name = "Root", .children = .{
    \\    .{ .name = "Preset", .offset = .{ 24, 32 }, .size = .{ .w = 64, .h = 64 }, .sprite = .{ .tex = "star.png", .tint = "#FFD26A" }, .material = "halo" },
    \\    .{ .name = "Override", .offset = .{ 104, 32 }, .size = .{ .w = 64, .h = 64 }, .sprite = .{ .tex = "star.png", .tint = "#FFD26A" }, .material = .{ "halo", .{ .color = "#7AD7FF", .soft = 13 } } },
    \\    .{ .name = "At0", .offset = .{ 184, 32 }, .size = .{ .w = 64, .h = 64 }, .sprite = .{ .tex = "star.png", .tint = "#FFD26A" }, .material = "rim" },
    \\    .{ .name = "At1", .offset = .{ 264, 32 }, .size = .{ .w = 64, .h = 64 }, .sprite = .{ .tex = "star.png", .tint = "#FFD26A" }, .material = "rim" },
    \\    .{ .name = "At2", .offset = .{ 344, 32 }, .size = .{ .w = 64, .h = 64 }, .sprite = .{ .tex = "star.png", .tint = "#FFD26A" }, .material = "rim" },
    \\  } },
    \\  .materials = .{
    \\    .halo = .{ .shader = "glow", .params = .{ .amount = 1, .core = 3, .soft = 6, .color = "#FFFFFF" } },
    \\    .rim = .{ .shader = "outline", .params = .{ .width = 1, .color = "#FF4060" } },
    \\  },
    \\  .clips = .{
    \\    .p0 = .{ .length = 1, .tracks = .{ .{ "At0", .@"material.width", .{.{ .dur = 1, .from = 0.5, .to = 4, .ease = .linear }} }, .{ "At0", .@"material.color", .{.{ .dur = 1, .from = "#FF4060", .to = "#40FF80", .ease = .linear }} } } },
    \\    .p1 = .{ .length = 1, .tracks = .{ .{ "At1", .@"material.width", .{.{ .dur = 1, .from = 0.5, .to = 4, .ease = .linear }} }, .{ "At1", .@"material.color", .{.{ .dur = 1, .from = "#FF4060", .to = "#40FF80", .ease = .linear }} } } },
    \\    .p2 = .{ .length = 1, .tracks = .{ .{ "At2", .@"material.width", .{.{ .dur = 1, .from = 0.5, .to = 4, .ease = .linear }} }, .{ "At2", .@"material.color", .{.{ .dur = 1, .from = "#FF4060", .to = "#40FF80", .ease = .linear }} } } },
    \\  },
    \\}
;

fn materialScreenShot(io: std.Io, a: std.mem.Allocator, drawer: *gpu.Drawer, device: gpu.Device, path: [:0]const u8) !void {
    try drawer.enableMaterials();
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    var diag: ui.zon.Diagnostics = .{ .arena = arena.allocator() };
    // The bake reads the sprite from a project directory, as `ui-bake` does.
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, "artifacts/m5-project");
    var dir = try cwd.openDir(io, "artifacts/m5-project", .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "star.png", .data = art[2].bytes });
    const document = try ui.zon.parse(a, "M5.ui.zon", material_screen, &diag);
    const model = ui.bake.buildWithMaterials(a, &diag, io, dir, &.{.{ .path = "M5.ui.zon", .document = document }}, .{}, .{}, null, &.{}) catch |err| {
        for (diag.messages.items) |m| std.debug.print("{s}\n", .{m});
        return err;
    };
    const project: ui.Project = .{ .arena = .init(a), .model = model, .content_hash = 0 };
    const scale_px: f32 = scale;
    var screen = try project.create(a, "M5", .{ .pixels = .{ screen_canvas[0] * scale_px, screen_canvas[1] * scale_px } });
    defer screen.deinit();
    screen.setCanvas(.{ screen_canvas[0] * scale_px, screen_canvas[1] * scale_px }, screen_canvas);
    // The clip player writes each column's pose at its start time; the last one holds its end.
    for ([_][]const u8{ "p0", "p1", "p2" }, [_]f32{ 0, 0.5, 1 }) |name, time| {
        _ = try screen.playNamed(name, .{ .start_at = time, .speed = 0 });
    }
    var materials = try gpu.UiMaterials.init(a, &drawer.materials, model.materials);
    defer materials.deinit(a);
    var textures: [art.len]?gpu.Texture = @splat(null);
    defer for (textures) |texture| if (texture) |tex| drawer.releaseTexture(tex);
    for (model.textures, 0..) |texture, i| for (art) |source| {
        if (std.mem.eql(u8, source.path, texture.path)) textures[i] = try drawer.loadImage(source.bytes, .{});
    };
    var target = try gpu.Offscreen.init(device, screen_canvas[0] * scale_px, screen_canvas[1] * scale_px);
    defer target.deinit();
    const painted = try screen.collectPaint(true);
    const layer = [_]gpu.Layer{.{ .ui = .{
        .commands = painted.list.commands,
        .paint_table = painted.list.paint_table,
        .materials = try materials.fill(a, painted.list, textures[0..model.textures.len], 0),
        .textures = textures[0..model.textures.len],
        .canvas_scale = painted.canvas_scale,
    } }};
    const stats = try drawer.render(target, .{ .layers = &layer, .clear = bg });
    std.debug.print("material-screen: {d} draws, {d} material switches\n", .{ stats.draws, stats.material_switches });
    try target.writePng(a, path);
}

// One material on every kind of node that takes one (docs/host.md "Materials on UI nodes"): the sheen example shader on a
// nine-slice button, a tiled strip, a radial fill, a bar fill and a line of text. It reads the node's rectangle from
// `region`, so its band crosses each node once; three shots move it from left to right.
const kinds_canvas: [2]f32 = .{ 360, 300 };
const material_kinds =
    \\.{ .name = "M6", .kind = .screen, .canvas = .{ 360, 300 },
    \\  .root = .{ .name = "Root", .children = .{
    \\    .{ .name = "Button", .offset = .{ 20, 20 }, .size = .{ .w = 200, .h = 56 }, .nine = .{ .tex = "panel.png", .border = 8, .border_scale = 2, .tint = "#2F6FB8" }, .material = "sheen", .children = .{
    \\      .{ .name = "Caption", .size = .{ .w = 200, .h = 56 }, .text = .{ .style = "title", .str = "PLAY", .tint = "#FFFFFF", .halign = .center, .valign = .center } },
    \\    } },
    \\    .{ .name = "Strip", .offset = .{ 20, 96 }, .size = .{ .w = 320, .h = 32 }, .sprite = .{ .tex = "star.png", .tint = "#B58CFF" }, .tile = .{ .scale = 0.5 }, .material = "sheen" },
    \\    .{ .name = "Radial", .offset = .{ 20, 148 }, .size = .{ .w = 72, .h = 72 }, .sprite = .{ .tex = "white.png", .tint = "#3C8C5A" }, .fill = .{ .amount = 0.7 }, .material = "sheen" },
    \\    .{ .name = "Bar", .offset = .{ 112, 168 }, .size = .{ .w = 228, .h = 32 }, .nine = .{ .tex = "panel.png", .border = 8, .border_scale = 2, .tint = "#C0507A" }, .fill = .{ .amount = 0.8, .kind = .from_start }, .material = "sheen" },
    \\    .{ .name = "Line", .offset = .{ 20, 236 }, .size = .{ .w = 320, .h = 40 }, .text = .{ .style = "title", .str = "Sheen across a line", .tint = "#FFD26A" }, .material = "sheen" },
    \\  } },
    \\  .materials = .{
    \\    .sheen = .{ .shader = "sheen", .params = .{ .tint = .{ 1, 1, 1, 0.9 }, .phase = 0.5, .width = 0.12, .slant = 0.3 } },
    \\  },
    \\}
;
/// The sheen's parameter block, as `shaders.sh --material` writes it.
const sheen_layout: ui.material_layout.Layout = .{ .name = "sheen", .size = 28, .members = &.{
    .{ .name = "tint", .kind = .vec4, .offset = 0 },
    .{ .name = "phase", .kind = .float, .offset = 16 },
    .{ .name = "width", .kind = .float, .offset = 20 },
    .{ .name = "slant", .kind = .float, .offset = 24 },
} };

fn materialKindsShots(io: std.Io, a: std.mem.Allocator, drawer: *gpu.Drawer, device: gpu.Device, out_dir: []const u8) !void {
    try drawer.enableMaterials();
    _ = try drawer.registerMaterial(.{
        .name = "sheen",
        .fragment = host.shaders.sheen,
        .fragment_array = host.shaders.sheen_array,
        .fragment_straight = host.shaders.sheen_straight,
        .fragment_straight_array = host.shaders.sheen_straight_array,
        .fragment_masked_straight = host.shaders.sheen_masked_straight,
        .fragment_masked_straight_array = host.shaders.sheen_masked_straight_array,
        .fragment_glyph = host.shaders.sheen_glyph,
        .fragment_glyph_masked = host.shaders.sheen_glyph_masked,
        .abi = gpu.material_abi,
        .samplers = 1,
        .layout_hash = ui.material_layout.hash(sheen_layout),
    });
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    var diag: ui.zon.Diagnostics = .{ .arena = arena.allocator() };
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, "artifacts/m6-project");
    var dir = try cwd.openDir(io, "artifacts/m6-project", .{});
    defer dir.close(io);
    for (art) |source| try dir.writeFile(io, .{ .sub_path = source.path, .data = source.bytes });
    const document = try ui.zon.parse(a, "M6.ui.zon", material_kinds, &diag);
    const model = ui.bake.buildWithMaterials(a, &diag, io, dir, &.{.{ .path = "M6.ui.zon", .document = document }}, .{}, .{}, null, &.{sheen_layout}) catch |err| {
        for (diag.messages.items) |m| std.debug.print("{s}\n", .{m});
        return err;
    };
    const project: ui.Project = .{ .arena = .init(a), .model = model, .content_hash = 0 };
    const engine = try a.create(host.text.Engine);
    defer a.destroy(engine);
    engine.* = try host.text.Engine.init(a, io, .{ .atlas = .{}, .assets = host.text.bundled_assets, .fallback = .none });
    defer engine.deinit();
    _ = try engine.addStyle(.{ .name = "title", .fonts = host.text.bundled_fonts, .size = 30, .mode = .sdf });
    const scale_px: f32 = scale;
    var screen = try project.create(a, "M6", .{ .pixels = .{ kinds_canvas[0] * scale_px, kinds_canvas[1] * scale_px }, .engine = engine.apiEngine() });
    defer screen.deinit();
    screen.setCanvas(.{ kinds_canvas[0] * scale_px, kinds_canvas[1] * scale_px }, kinds_canvas);
    var materials = try gpu.UiMaterials.init(a, &drawer.materials, model.materials);
    defer materials.deinit(a);
    var textures: [art.len]?gpu.Texture = @splat(null);
    defer for (textures) |texture| if (texture) |tex| drawer.releaseTexture(tex);
    for (model.textures, 0..) |texture, i| for (art) |source| {
        if (std.mem.eql(u8, source.path, texture.path)) textures[i] = try drawer.loadImage(source.bytes, .{});
    };
    var target = try gpu.Offscreen.init(device, kinds_canvas[0] * scale_px, kinds_canvas[1] * scale_px);
    defer target.deinit();
    try cwd.createDirPath(io, out_dir);
    for ([_]f32{ 0.25, 0.5, 0.75 }) |phase| {
        for ([_][]const u8{ "Button", "Strip", "Radial", "Bar", "Line" }) |name| {
            try screen.runtime.setMaterialParam(screen.runtime.find(name).?, 16, phase);
        }
        const painted = try screen.collectPaint(true);
        const layer = [_]gpu.Layer{.{ .ui = .{
            .commands = painted.list.commands,
            .paint_table = painted.list.paint_table,
            .mask_table = painted.list.mask_table,
            .materials = try materials.fill(a, painted.list, textures[0..model.textures.len], 0),
            .textures = textures[0..model.textures.len],
            .canvas_scale = painted.canvas_scale,
        } }};
        const stats = try drawer.render(target, .{ .layers = &layer, .text = .capture(engine.apiEngine()), .clear = bg });
        const path = try std.fmt.allocPrintSentinel(a, "{s}/sheen-{d:0>2}.png", .{ out_dir, @as(u32, @intFromFloat(phase * 100)) }, 0);
        defer a.free(path);
        try target.writePng(a, path);
        std.debug.print("material-kinds: {s}: {d} draws, {d} material switches\n", .{ path, stats.draws, stats.material_switches });
    }
}

// Materials on masked nodes (docs/host.md "Materials on UI nodes"): presets as a screen's `.materials` bakes them, one per
// node that names it.

const mat_canvas: [2]f32 = .{ 360, 800 };
const CheckerParams = extern struct { a: [4]f32, b: [4]f32, cell: [4]f32 };
/// The checker's parameter block, as `shaders.sh --material` would write it.
const checker_layout: ui.material_layout.Layout = .{ .name = "checker", .size = 48, .members = &.{
    .{ .name = "a", .kind = .vec4, .offset = 0 },
    .{ .name = "b", .kind = .vec4, .offset = 16 },
    .{ .name = "cell", .kind = .vec4, .offset = 32 },
} };

/// A baked preset of `shader` whose block holds `m`'s parameters.
fn preset(name: []const u8, shader: []const u8, layout: ui.material_layout.Layout, m: gpu.Material) uib.Material {
    return .{ .name = name, .shader = shader, .layout_hash = ui.material_layout.hash(layout), .size = layout.size, .pad = m.pad, .texture = uib.no_index, .node_size = uib.no_index, .time = uib.no_index, .block = @bitCast(m.params) };
}

fn buildMaterials(a: std.mem.Allocator) ![]uib.Node {
    var b: Builder = .{ .a = a };
    errdefer b.nodes.deinit(a);
    const root = try b.open(.{ .name = "Root", .size = px(mat_canvas[0], mat_canvas[1]) });
    try b.leaf(label("Title", 20, 12, 320, "Materials under masks", "title", "#D8F2FF"));

    // 1. Glow on stars inside a rounded panel: one at the panel's right edge (its glow is cut), one rotated, one plain.
    try b.leaf(label("GlowLabel", 20, 54, 320, "glow in a nine-slice mask: cut, rotated, plain", "label", "#7E93B5"));
    const panel = try b.open(.{ .name = "GlowPanel", .offset = .{ 20, 80 }, .size = px(320, 200), .mask = true, .mask_show_graphic = true, .nine = .{ .tex = "panel.png", .border = 8, .border_scale = 2, .tint = "#26324A" } });
    try b.leaf(sprite("EdgeStar", "star.png", 262, 40, 64, 64, "#FFD26A"));
    try b.leaf(.{ .name = "TurnedStar", .offset = .{ 120, 36 }, .size = px(72, 72), .rotation = 25, .sprite = .{ .tex = "star.png", .tint = "#7AD7FF" } });
    try b.leaf(sprite("PlainStar", "star.png", 24, 120, 64, 64, "#FFD26A"));
    try b.leaf(sprite("LowStar", "star.png", 120, 120, 64, 64, "#B58CFF"));
    b.close(panel);

    // 2. A custom shader (the checker stands in for a liquid) inside a two-side fade.
    try b.leaf(label("FadeLabel", 20, 296, 320, "custom shader in a two-side fade", "label", "#7E93B5"));
    const fade = try b.open(.{ .name = "FadeMask", .offset = .{ 20, 322 }, .size = px(320, 84), .mask = true, .nine = .{ .tex = "fade.png", .border = 16, .border_scale = 2 } });
    try b.leaf(sprite("Liquid", "white.png", 0, 0, 320, 84, "#FFFFFF"));
    b.close(fade);

    // 3. A scrim over a portrait, inside a star mask, plain and rotated with the mask.
    try b.leaf(label("ScrimLabel", 20, 426, 320, "scrim inside a star mask, plain and rotated", "label", "#7E93B5"));
    const plain = try b.open(.{ .name = "StarMask", .offset = .{ 20, 452 }, .size = px(140, 140), .mask = true, .sprite = .{ .tex = "star.png" } });
    try b.leaf(sprite("Portrait", "portrait.png", 0, 0, 140, 140, "#FFFFFF"));
    try b.leaf(sprite("Scrim", "white.png", 0, 70, 140, 70, "#FFFFFF"));
    b.close(plain);
    const turned = try b.open(.{ .name = "TurnedMask", .offset = .{ 210, 462 }, .size = px(120, 120), .rotation = 25, .mask = true, .sprite = .{ .tex = "star.png" } });
    try b.leaf(sprite("Portrait", "portrait.png", 0, 0, 120, 120, "#FFFFFF"));
    try b.leaf(sprite("Scrim", "white.png", 0, 60, 120, 60, "#FFFFFF"));
    b.close(turned);

    // 4. The same glow with no mask, for comparison.
    try b.leaf(label("FreeLabel", 20, 620, 320, "the same glow, no mask", "label", "#7E93B5"));
    try b.leaf(sprite("FreeStar", "star.png", 60, 660, 64, 64, "#FFD26A"));
    try b.leaf(.{ .name = "FreeTurned", .offset = .{ 220, 656 }, .size = px(72, 72), .rotation = 25, .sprite = .{ .tex = "star.png", .tint = "#7AD7FF" } });
    b.close(root);
    return b.nodes.toOwnedSlice(a);
}

fn materialsShot(io: std.Io, a: std.mem.Allocator, drawer: *gpu.Drawer, device: gpu.Device, path: [:0]const u8) !void {
    try drawer.enableMaterials();
    const checker = try drawer.registerMaterial(.{
        .name = "checker",
        .fragment = host.shaders.checker,
        .fragment_array = host.shaders.checker_array,
        .fragment_straight = host.shaders.checker_straight,
        .fragment_straight_array = host.shaders.checker_straight_array,
        .fragment_masked_straight = host.shaders.checker_masked_straight,
        .fragment_masked_straight_array = host.shaders.checker_masked_straight_array,
        .abi = gpu.material_abi,
        .samplers = 1,
        .layout_hash = ui.material_layout.hash(checker_layout),
    });
    const builtins = ui.material_layout;
    const presets = [_]uib.Material{
        preset("glow", "glow", builtins.builtin("glow").?.layout, .glow(.{ .r = 255, .g = 255, .b = 255, .a = 255 }, 3, 9, 1)),
        preset("liquid", "checker", checker_layout, .custom(checker, CheckerParams{ .a = .{ 0.2, 0.75, 0.95, 1 }, .b = .{ 0.05, 0.25, 0.5, 1 }, .cell = .{ 1, 0, 0, 0 } }, 0, null)),
        preset("scrim", "tint", builtins.builtin("tint").?.layout, .tint(.{ .r = 0, .g = 0, .b = 0, .a = 150 }, .multiply)),
    };
    const scale_px: f32 = scale;
    var target = try gpu.Offscreen.init(device, mat_canvas[0] * scale_px, mat_canvas[1] * scale_px);
    defer target.deinit();
    const nodes = try buildMaterials(a);
    defer a.free(nodes);
    for (nodes) |*n| {
        const name = n.local.name;
        const glows = [_][]const u8{ "EdgeStar", "TurnedStar", "LowStar", "FreeStar", "FreeTurned" };
        n.material = for (glows) |g| {
            if (std.mem.eql(u8, name, g)) break 0;
        } else if (std.mem.eql(u8, name, "Liquid")) 1 else if (std.mem.eql(u8, name, "Scrim")) 2 else uib.no_index;
    }
    const engine = try a.create(host.text.Engine);
    defer a.destroy(engine);
    engine.* = try host.text.Engine.init(a, io, .{ .atlas = .{}, .assets = host.text.bundled_assets, .fallback = .none });
    defer engine.deinit();
    _ = try engine.addStyle(.{ .name = "title", .fonts = host.text.bundled_fonts, .size = 28, .mode = .sdf });
    _ = try engine.addStyle(.{ .name = "label", .fonts = host.text.bundled_fonts, .size = 15, .mode = .sdf });
    const textures = try a.alloc(uib.Texture, art.len);
    defer a.free(textures);
    for (textures, art) |*t, source| t.* = .{ .path = source.path, .width = source.w, .height = source.h };
    var documents = [_]uib.Document{.{ .name = "Materials", .kind = .screen, .canvas = mat_canvas, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} }};
    const project: ui.Project = .{ .arena = .init(a), .model = .{ .documents = &documents, .nodes = nodes, .textures = textures, .materials = &presets }, .content_hash = 0 };
    var screen = try project.create(a, "Materials", .{ .pixels = .{ mat_canvas[0] * scale_px, mat_canvas[1] * scale_px }, .engine = engine.apiEngine() });
    defer screen.deinit();
    screen.setCanvas(.{ mat_canvas[0] * scale_px, mat_canvas[1] * scale_px }, mat_canvas);
    var gpu_textures: [art.len]?gpu.Texture = @splat(null);
    defer for (gpu_textures) |t| if (t) |texture| drawer.releaseTexture(texture);
    for (&gpu_textures, art) |*slot, source| slot.* = try drawer.loadImage(source.bytes, .{});
    var materials = try gpu.UiMaterials.init(a, &drawer.materials, &presets);
    defer materials.deinit(a);
    const display = try screen.collectPaint(true);
    const layer = [_]gpu.Layer{.{ .ui = .{
        .commands = display.list.commands,
        .paint_table = display.list.paint_table,
        .mask_table = display.list.mask_table,
        .materials = try materials.fill(a, display.list, &gpu_textures, 0),
        .textures = &gpu_textures,
        .canvas_scale = display.canvas_scale,
    } }};
    _ = try drawer.render(target, .{ .layers = &layer, .text = .capture(engine.apiEngine()), .clear = bg });
    try target.writePng(a, path);
}

fn check(io: std.Io, a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo) !void {
    const w: usize = @intFromFloat(canvas[0] * scale);
    const h: usize = @intFromFloat(canvas[1] * scale);
    const pixels = try a.alloc(u8, w * h * 4);
    defer a.free(pixels);
    _ = try drawer.render(target.*, try demo.frame(0, 0));
    try target.readRgba(pixels);
    // Kept for inspection when a check fails.
    common.keepCheckPng(io, a, target, "artifacts/mask-demo-check.png");
    const at = struct {
        fn get(p: []const u8, width: usize, x: f32, y: f32) [3]u8 {
            const i = (@as(usize, @intFromFloat(y * scale)) * width + @as(usize, @intFromFloat(x * scale))) * 4;
            return .{ p[i], p[i + 1], p[i + 2] };
        }
    }.get;
    const background = [3]u8{ bg.r, bg.g, bg.b };
    // The star's corner is transparent, so the portrait's top-left does not show there; its centre does.
    try expect(std.mem.eql(u8, &at(pixels, w, 25, 79), &background), "the icon mask hides the portrait's corner");
    try expect(!std.mem.eql(u8, &at(pixels, w, 84, 138), &background), "the icon mask shows the portrait's centre");
    try expect(!std.mem.eql(u8, &at(pixels, w, 171, 79), &background), "the unmasked portrait keeps its corner");
    // The fade strip: opaque in the middle, nearly gone at its left edge.
    try expect(!std.mem.eql(u8, &at(pixels, w, 250, 620), &background), "the fade strip shows its middle");
    // The inverted mask: its centre (the star) is cut out of the banner, the banner shows outside it.
    try expect(std.mem.eql(u8, &at(pixels, w, 240, 720), &background) or !std.mem.eql(u8, &at(pixels, w, 240, 720), &[3]u8{ 0xC0, 0x50, 0x7A }), "the inverted mask cuts the banner");
    try expect(std.mem.eql(u8, &at(pixels, w, 30, 710), &[3]u8{ 0xC0, 0x50, 0x7A }), "the banner shows outside the hole");
    std.debug.print("mask-demo: all checks passed\n", .{});
}

fn expect(ok: bool, what: []const u8) !void {
    if (!ok) {
        std.debug.print("mask-demo: check failed: {s}\n", .{what});
        return error.CheckFailed;
    }
}
