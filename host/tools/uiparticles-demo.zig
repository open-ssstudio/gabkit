//! UI particles demo (U11): effect nodes in the UI tree (`Node.particles`), one 480 x 800 screen built in code.
//!
//!   a. a reward chest bursts coins that fly to a counter; the counter punches and counts per arrival,
//!   b. a button bursts sparks along its outline when pressed,
//!   c. a list under a rounded nine-slice mask (U8) with a looping sparkle per row, scrolling: clipped and faded,
//!   d. an effect under a parent that rotates and scales through its paint pose.
//!
//!   zig build uiparticles-demo -- --shot FILE.png                    one frame, 960 x 1600
//!   zig build uiparticles-demo -- --video FILE.mp4 --seconds S       a fixed 60 fps timeline piped to ffmpeg
//!   zig build uiparticles-demo -- --check                            asserts pixels, arrivals and the counter
//!   zig build uiparticles-demo -- --bench                            2,000 UI particles over 50 effects, CPU per frame
//!
//! The per-frame wiring a game needs: `fx.step(&screen.runtime, screen.view, dt)` (it lays the tree out), drain
//! `fx.takeArrivals`, `screen.collectPaint(true)`, `host.particles.uiParticles(fx.batches())` into `UiLayer.particles`,
//! then render. The coins fly in an overlay host node (`FlyOptions.layer`), above everything and outside the list's mask.
const std = @import("std");
const host = @import("gk_host");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;
const uib = ui.uib;
const anim = @import("gk_anim");
const particles = @import("gk_particles");
const fxm = @import("gk_ui_fx");
const common = @import("demo-common.zig");

comptime {
    if (host.particles.alpha_premultiplied != @backingInt(anim.Alpha.premultiplied)) @compileError("host.particles.alpha_premultiplied drifted from anim.Alpha");
}

const canvas: [2]f32 = .{ 480, 800 };
const scale = 2;
const fps = 60;
const dt: f32 = 1.0 / @as(f32, fps);
const usage = "usage: zig build uiparticles-demo -- [--shot FILE.png] [--video FILE.mp4 --seconds S] [--check] [--bench]\n";
const bg: ui.draw.Color = .{ .r = 18, .g = 20, .b = 28, .a = 255 };

const blob_file = @embedFile("uiparticles_blob");
const blob: [blob_file.len:0]u8 align(4) = blob_file.*;
const pages = [_][]const u8{@embedFile("uiparticles_page_0")};

const art = [_]struct { path: []const u8, bytes: []const u8, w: u32, h: u32 }{
    .{ .path = "white.png", .bytes = @embedFile("mask/white.png"), .w = 4, .h = 4 },
    .{ .path = "portrait.png", .bytes = @embedFile("mask/portrait.png"), .w = 128, .h = 128 },
    .{ .path = "panel.png", .bytes = @embedFile("mask/panel.png"), .w = 32, .h = 32 },
};

const effect_sources = [_]struct { id: []const u8, source: [:0]const u8 }{
    .{ .id = "coin_burst", .source = @embedFile("fx/coin_burst.zon") },
    .{ .id = "hit_spark", .source = @embedFile("fx/hit_spark.zon") },
    .{ .id = "heal_glow", .source = @embedFile("fx/heal_glow.zon") },
    .{ .id = "sparkle", .source = @embedFile("uiparticles/sparkle.zon") },
    .{ .id = "bench", .source = @embedFile("uiparticles/bench.zon") },
};

const rows = 12;
const row_height = 52;
const list_view = 260;
/// Seconds between chest openings and button presses; the first of each.
const open_every: f32 = 3.2;
const open_first: f32 = 0.5;
const press_every: f32 = 1.2;
const press_first: f32 = 1.0;
const coins_per_open = 12;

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

fn fxNode(name: []const u8, x: f32, y: f32, w: f32, h: f32, p: ui.schema.Particles) ui.schema.Node {
    return .{ .name = name, .offset = .{ x, y }, .size = px(w, h), .particles = p };
}

const row_names = blk: {
    var names: [rows][]const u8 = undefined;
    for (&names, 0..) |*n, i| n.* = std.fmt.comptimePrint("Row{d}", .{i});
    break :blk names;
};
const row_text = blk: {
    var text: [rows][]const u8 = undefined;
    for (&text, 0..) |*t, i| t.* = std.fmt.comptimePrint("Quest {d}: sparkle under a mask", .{i + 1});
    break :blk text;
};

fn build(a: std.mem.Allocator) ![]uib.Node {
    var b: Builder = .{ .a = a };
    errdefer b.nodes.deinit(a);
    const root = try b.open(.{ .name = "Root", .size = px(canvas[0], canvas[1]) });
    try b.leaf(label("Title", 24, 10, 432, "UI particles", "title", "#D8F2FF"));

    // a. The chest (a sprite), the counter where the coins land, and the chest's effect node after both: it draws where
    // it sits in the tree, so the coins pass over the counter's panel.
    try b.leaf(sprite("Chest", "white.png", 40, 80, 96, 64, "#B8862B"));
    const counter = try b.open(.{ .name = "Counter", .offset = .{ 290, 76 }, .size = px(160, 72), .nine = .{ .tex = "panel.png", .border = 8, .border_scale = 2, .tint = "#26324A" } });
    try b.leaf(.{ .name = "Count", .offset = .{ 0, 22 }, .size = px(160, 28), .text = .{ .style = "title", .str = .{ .literal = "Coins 0" }, .tint = "#FFE9A6", .halign = .center, .wrap = .none } });
    b.close(counter);
    try b.leaf(fxNode("ChestFx", 40, 72, 96, 24, .{ .effect = "coin_burst", .play = false }));
    // The overlay (the last node under the root, over the list): hosts the coin flights, which therefore draw above
    // every sibling, in canvas space, whatever clip or mask the chest sits in.

    // b. The button; its effect node is a child on top, emitting along the outline.
    const button = try b.open(.{ .name = "Button", .offset = .{ 150, 176 }, .size = px(180, 52), .nine = .{ .tex = "panel.png", .border = 8, .border_scale = 2, .tint = "#3A7A4A" } });
    try b.leaf(.{ .name = "Caption", .offset = .{ 0, 14 }, .size = px(180, 24), .text = .{ .style = "body", .str = .{ .literal = "Claim" }, .tint = "#F2FFF4", .halign = .center, .wrap = .none } });
    try b.leaf(fxNode("ButtonFx", 0, 0, 180, 52, .{ .effect = "hit_spark", .emit = .outline, .play = false }));
    b.close(button);

    // c. The masked, clipped, scrolling list with a looping sparkle per row.
    const panel = try b.open(.{
        .name = "ListPanel",
        .offset = .{ 24, 262 },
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
        try b.leaf(sprite("Icon", "portrait.png", 12, 4, 40, 40, "#FFFFFF"));
        try b.leaf(label("Text", 68, 12, 340, row_text[i], "body", "#F2F6FF"));
        // On the row's left edge, so the sparkles drift out past the panel's clip and mask.
        try b.leaf(fxNode("Sparkle", -4, 6, 36, 36, .{ .effect = "sparkle", .emit = .area }));
        b.close(row);
    }
    b.close(content);
    b.close(clip);
    b.close(panel);

    // d. A parent that turns and grows through its paint pose, with an outline effect inside it.
    try b.leaf(label("SpinLabel", 24, 540, 432, "effect under a rotating, scaling parent", "label", "#7E93B5"));
    const spin = try b.open(.{ .name = "Spinner", .offset = .{ 240, 665 }, .size = px(100, 100), .pivot = .{ 0.5, 0.5 }, .rotation = 20 });
    try b.leaf(sprite("Plate", "white.png", 0, 0, 100, 100, "#2A3558"));
    try b.leaf(fxNode("SpinFx", 0, 0, 100, 100, .{ .effect = "heal_glow", .emit = .outline }));
    b.close(spin);
    try b.leaf(fxNode("Overlay", 0, 0, canvas[0], canvas[1], .{ .effect = "coin_burst", .play = false }));
    b.close(root);
    return b.nodes.toOwnedSlice(a);
}

/// The sprite set, the loaded effects and what owns them.
const Assets = struct {
    a: std.mem.Allocator,
    set: anim.SpriteSet,
    loaded: [effect_sources.len]*particles.Loaded,
    entries: [effect_sources.len]fxm.Entry,

    fn init(a: std.mem.Allocator) !Assets {
        var s: Assets = .{ .a = a, .set = try anim.SpriteSet.load(&blob), .loaded = undefined, .entries = undefined };
        var done: usize = 0;
        errdefer for (s.loaded[0..done]) |l| l.deinit(a);
        for (effect_sources, 0..) |source, i| {
            var report: std.Io.Writer.Allocating = .init(a);
            defer report.deinit();
            s.loaded[i] = particles.load(a, source.id, source.source, &report.writer, .{ .sprites = s.set }) catch |err| {
                std.debug.print("{s}", .{report.written()});
                return err;
            };
            done += 1;
            s.entries[i] = .{ .id = source.id, .effect = &s.loaded[i].effect };
        }
        return s;
    }

    fn deinit(s: *Assets) void {
        for (s.loaded) |l| l.deinit(s.a);
    }
};

fn lookup(rt: *const ui.tree.Tree, required: bool, path: []const u8) !ui.host.Id {
    return rt.find(path) orelse if (required) error.MissingNode else 0;
}

const Demo = struct {
    a: std.mem.Allocator,
    assets: *Assets,
    engine: *host.text.Engine,
    screen: ui.Screen,
    fx: fxm.Fx,
    sheet: gpu.SpriteSheet,
    textures: [art.len]?gpu.Texture = @splat(null),
    model_textures: []uib.Texture,
    model_documents: []uib.Document,
    layer: [1]gpu.Layer = undefined,
    revision: u64 = 1,
    time: f32 = 0,
    next_open: f32 = open_first,
    next_press: f32 = press_first,
    punch_at: f32 = -10,
    coins: u32 = 0,
    count_text: [24]u8 = undefined,
    opens: u32 = 0,
    presses: u32 = 0,
    content: ui.host.Id,
    chest_fx: ui.host.Id,
    overlay: ui.host.Id,
    button_fx: ui.host.Id,
    counter: ui.host.Id,
    count: ui.host.Id,
    spinner: ui.host.Id,
    /// Per-frame adapter buffers, sized at init.
    batches: []gpu.UiParticles,
    records: []gpu.ParticleInstance,
    diag: host.particles.Diag = .{},

    /// `scripted` is the demo screen (its nodes are looked up); the bench screen is only effect nodes.
    fn init(a: std.mem.Allocator, io: std.Io, nodes: []const uib.Node, assets: *Assets, drawer: *gpu.Drawer, opt: fxm.Options, scripted: bool) !Demo {
        const engine = try a.create(host.text.Engine);
        errdefer a.destroy(engine);
        engine.* = try host.text.Engine.init(a, io, .{ .atlas = .{}, .assets = host.text.bundled_assets, .fallback = .none });
        errdefer engine.deinit();
        _ = try engine.addStyle(.{ .name = "title", .fonts = host.text.bundled_fonts, .size = 30, .mode = .sdf });
        _ = try engine.addStyle(.{ .name = "body", .fonts = host.text.bundled_fonts, .size = 22, .mode = .sdf });
        _ = try engine.addStyle(.{ .name = "label", .fonts = host.text.bundled_fonts, .size = 16, .mode = .sdf });
        const textures = try a.alloc(uib.Texture, art.len);
        errdefer a.free(textures);
        for (textures, art) |*t, source| t.* = .{ .path = source.path, .width = source.w, .height = source.h };
        const documents = try a.alloc(uib.Document, 1);
        errdefer a.free(documents);
        documents[0] = .{ .name = "Particles", .kind = .screen, .canvas = canvas, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} };
        const project: ui.Project = .{
            .arena = .init(a),
            .model = .{ .documents = documents, .nodes = nodes, .textures = textures },
            .content_hash = 0,
        };
        var screen = try project.create(a, "Particles", .{ .pixels = .{ canvas[0] * scale, canvas[1] * scale }, .engine = engine.apiEngine() });
        errdefer screen.deinit();
        screen.setCanvas(.{ canvas[0] * scale, canvas[1] * scale }, canvas);
        var fx = try fxm.Fx.init(a, opt);
        errdefer fx.deinit();
        const sheet = try drawer.loadSpriteSheet(assets.set, &pages, .{});
        errdefer drawer.releaseSpriteSheet(sheet);
        const instances = 4096;
        const batches = try a.alloc(gpu.UiParticles, 256);
        errdefer a.free(batches);
        const records = try a.alloc(gpu.ParticleInstance, instances);
        errdefer a.free(records);
        const rt = &screen.runtime;
        var d: Demo = .{
            .a = a,
            .assets = assets,
            .engine = engine,
            .screen = screen,
            .fx = fx,
            .sheet = sheet,
            .model_textures = textures,
            .model_documents = documents,
            .content = try lookup(rt, scripted, "ListPanel/Clip/Content"),
            .chest_fx = try lookup(rt, scripted, "ChestFx"),
            .overlay = try lookup(rt, scripted, "Overlay"),
            .button_fx = try lookup(rt, scripted, "Button/ButtonFx"),
            .counter = try lookup(rt, scripted, "Counter"),
            .count = try lookup(rt, scripted, "Counter/Count"),
            .spinner = try lookup(rt, scripted, "Spinner"),
            .batches = batches,
            .records = records,
        };
        errdefer d.deinit(drawer);
        for (&d.textures, art) |*slot, source| slot.* = try drawer.loadImage(source.bytes, .{});
        return d;
    }

    /// Binds the effects to the screen's tree where it now lives: `Fx` keeps the tree's address, so this runs once the
    /// `Demo` is in its final place (never before it is moved out of `init`).
    fn start(d: *Demo) !void {
        try d.fx.bind(&d.screen.runtime);
    }

    fn deinit(d: *Demo, drawer: *gpu.Drawer) void {
        for (d.textures) |t| if (t) |texture| drawer.releaseTexture(texture);
        d.a.free(d.records);
        d.a.free(d.batches);
        drawer.releaseSpriteSheet(d.sheet);
        d.fx.deinit();
        d.screen.deinit();
        d.engine.deinit();
        d.a.destroy(d.engine);
        d.a.free(d.model_textures);
        d.a.free(d.model_documents);
    }

    fn setCount(d: *Demo) !void {
        const text = try std.fmt.bufPrint(&d.count_text, "Coins {d}", .{d.coins});
        try d.screen.node(d.count).set(.text, .{ .literal = text });
    }

    /// One 60 fps tick of the scripted timeline: events, scroll, spin, punch, then the effects.
    fn tick(d: *Demo) !void {
        d.time += dt;
        while (d.time >= d.next_open) : (d.next_open += open_every) {
            _ = try d.fx.burst(d.chest_fx, 10);
            try d.fx.fly(&d.screen.runtime, d.screen.view, d.chest_fx, .{
                .target = d.counter,
                .layer = d.overlay,
                .count = coins_per_open,
                .duration = 0.8,
                .stagger = 0.05,
                .spread = 70,
                .from_area = true,
                .end_scale = 0.6,
                .tag = 1,
            });
            d.opens += 1;
        }
        while (d.time >= d.next_press) : (d.next_press += press_every) {
            _ = try d.fx.burst(d.button_fx, 14);
            d.presses += 1;
        }
        // The list scrolls; the spinner turns and breathes through its paint pose.
        const list = @mod(d.time * 40, @as(f32, rows * row_height - list_view));
        try d.screen.node(d.content).setPositionOffset(.{ 0, -list });
        const breathe = 1 + 0.3 * @sin(d.time * 2.1);
        try d.screen.node(d.spinner).setPaintTransform(.{ .sx = breathe, .sy = breathe, .rotation = d.time * 50 });
        _ = try d.fx.step(&d.screen.runtime, d.screen.view, .{ .real = dt, .game = dt });
        var arrivals: [8]fxm.Arrival = undefined;
        while (true) {
            const n = d.fx.takeArrivals(&arrivals);
            if (n == 0) break;
            for (arrivals[0..n]) |arrival| d.coins += arrival.count;
            d.punch_at = d.time;
            try d.setCount();
        }
        const punch = 1 + 0.25 * @max(0, 1 - (d.time - d.punch_at) / 0.2);
        try d.screen.node(d.counter).setPaintTransform(.{ .sx = punch, .sy = punch });
    }

    fn collect(d: *Demo) !ui.Frame {
        const display = try d.screen.collectPaint(true);
        if (display.changed) d.revision +%= 1;
        return display;
    }

    fn frame(d: *Demo) !gpu.Frame {
        const display = try d.collect();
        const lists = host.particles.uiParticles(d.batches, d.records, d.fx.batches(), d.assets.set, d.sheet, &d.diag);
        d.layer[0] = .{ .ui = .{
            .commands = display.list.commands,
            .paint_table = display.list.paint_table,
            .mask_table = display.list.mask_table,
            .textures = &d.textures,
            .canvas_scale = display.canvas_scale,
            .revision = d.revision,
            .patched = display.patched,
            .particles = lists,
        } };
        return .{ .layers = &d.layer, .text = .capture(d.engine.apiEngine()), .clear = bg };
    }
};

pub fn main(init: std.process.Init) !void {
    defer sdl.SDL_Quit();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    run(init, args[1..]) catch |failure| {
        std.debug.print("uiparticles-demo: {s}: {s}\n", .{ @errorName(failure), sdl.SDL_GetError() });
        return failure;
    };
}

const Options = struct {
    shot: ?[:0]const u8 = null,
    video: ?[:0]const u8 = null,
    seconds: f32 = 6,
    check: bool = false,
    bench: bool = false,

    fn parse(args: []const [:0]const u8) !Options {
        var o: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--check")) {
                o.check = true;
            } else if (std.mem.eql(u8, args[i], "--bench")) {
                o.bench = true;
            } else if (std.mem.eql(u8, args[i], "--shot") or std.mem.eql(u8, args[i], "--video")) {
                const is_shot = args[i][2] == 's';
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                if (is_shot) o.shot = args[i] else o.video = args[i];
            } else if (std.mem.eql(u8, args[i], "--seconds")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.seconds = std.fmt.parseFloat(f32, args[i]) catch return error.InvalidArguments;
                if (!(o.seconds > 0 and o.seconds <= 600)) return error.InvalidArguments;
            } else return error.InvalidArguments;
        }
        return o;
    }
};

fn run(init: std.process.Init, args: []const [:0]const u8) !void {
    const opts = Options.parse(args) catch {
        std.debug.print("{s}", .{usage});
        return if (args.len == 0) {} else error.InvalidArguments;
    };
    if (args.len == 0) {
        std.debug.print("{s}", .{usage});
        return;
    }
    const a = init.gpa;
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(a, device, .{ .linear = true });
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, canvas[0] * scale, canvas[1] * scale);
    defer target.deinit();
    var assets = try Assets.init(a);
    defer assets.deinit();
    if (opts.bench) return bench(init, &drawer, &target, &assets);
    const nodes = try build(a);
    defer a.free(nodes);
    var demo = try Demo.init(a, init.io, nodes, &assets, &drawer, .{ .effects = &assets.entries, .sprites = assets.set, .seed = 7 }, true);
    defer demo.deinit(&drawer);
    try demo.start();
    try drawer.prepareMasks();
    if (opts.check) return check(init.io, a, &drawer, &target, &demo);
    if (opts.shot) |path| {
        try common.ensureParent(init.io, path);
        // The chest opened 0.75 s ago, the button was pressed 0.25 s ago. `fly` and `step` lay the tree out themselves.
        while (demo.time < 1.25) try demo.tick();
        _ = try drawer.render(target, try demo.frame());
        try drawer.wait();
        try target.writePng(a, path);
        std.debug.print("uiparticles-demo: wrote {s}\n", .{path});
    }
    if (opts.video) |path| try video(init, &drawer, &target, &demo, path, opts.seconds);
}

fn video(init: std.process.Init, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo, path: []const u8, seconds: f32) !void {
    const arena = init.arena.allocator();
    try common.ensureParent(init.io, path);
    const full = try common.fullPath(arena, path);
    var encoder = try common.spawnEncoder(init.io, arena, path, full, "960x1600", "480:800");
    defer encoder.kill(init.io);
    const rgba = try init.gpa.alloc(u8, @as(usize, target.width) * target.height * 4);
    defer init.gpa.free(rgba);
    const frames: usize = @intFromFloat(seconds * fps);
    for (0..frames) |_| {
        _ = try drawer.render(target.*, try demo.frame());
        try drawer.wait();
        try target.readRgba(rgba);
        try encoder.stdin.?.writeStreamingAll(init.io, rgba);
        try demo.tick();
    }
    try common.finishEncoder(init.io, &encoder);
    std.debug.print("uiparticles-demo: wrote {s} and {s}, {d} frames\n", .{ path, full, frames });
}

// ── --check ──────────────────────────────────────────────────────────────────────────────────

const Check = struct {
    passed: usize = 0,
    failed: usize = 0,

    fn expect(c: *Check, ok: bool, comptime fmt: []const u8, args: anytype) void {
        if (ok) {
            c.passed += 1;
        } else {
            c.failed += 1;
            std.debug.print("uiparticles-demo check FAILED: " ++ fmt ++ "\n", args);
        }
    }
};

/// Pixels in the canvas rectangle that differ from the clear colour (additive sparks over it count as well).
fn lit(pixels: []const u8, x0: f32, y0: f32, x1: f32, y1: f32) usize {
    const w: usize = @intFromFloat(canvas[0] * scale);
    var n: usize = 0;
    var y: usize = @intFromFloat(y0 * scale);
    while (y < @as(usize, @intFromFloat(y1 * scale))) : (y += 1) {
        var x: usize = @intFromFloat(x0 * scale);
        while (x < @as(usize, @intFromFloat(x1 * scale))) : (x += 1) {
            const i = (y * w + x) * 4;
            if (pixels[i] != bg.r or pixels[i + 1] != bg.g or pixels[i + 2] != bg.b) n += 1;
        }
    }
    return n;
}

fn check(io: std.Io, a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, demo: *Demo) !void {
    var c: Check = .{};
    const pixels = try a.alloc(u8, @as(usize, target.width) * target.height * 4);
    defer a.free(pixels);
    try std.Io.Dir.cwd().createDirPath(io, "artifacts");
    // The air between the chest and the counter, and the strip left of the list panel: nothing paints there but particles.
    const air = [4]f32{ 150, 84, 280, 140 };
    const strip = [4]f32{ 2, 266, 22, 518 };

    _ = try drawer.render(target.*, try demo.frame());
    try target.readRgba(pixels);
    c.expect(lit(pixels, air[0], air[1], air[2], air[3]) == 0, "the air is empty before the chest opens", .{});

    // 0.55 s after the chest opens: coins in the air, flying right; the open itself counts nothing yet.
    while (demo.time < open_first + 0.55) try demo.tick();
    _ = try drawer.render(target.*, try demo.frame());
    try target.readRgba(pixels);
    try target.writePng(a, "artifacts/uiparticles-demo-check.png");
    const mid_air = lit(pixels, air[0], air[1], air[2], air[3]);
    c.expect(mid_air > 200, "coins cross the air between the chest and the counter ({d} px)", .{mid_air});
    c.expect(demo.fx.liveCount(demo.chest_fx) > 0, "the chest burst has live particles", .{});
    // Sparkles drift out of the list rows but the clip keeps them inside the panel. The coins and the button's sparks are
    // gone by 2.0 s and the next opening is at 3.7 s, so only list sparkles could light the strip.
    while (demo.time < 2.0) try demo.tick();
    var worst: usize = 0;
    while (demo.time < 3.6) {
        try demo.tick();
        if (@mod(@as(u32, @intFromFloat(demo.time * fps)), 6) != 0) continue;
        _ = try drawer.render(target.*, try demo.frame());
        try target.readRgba(pixels);
        const n = lit(pixels, strip[0], strip[1], strip[2], strip[3]);
        if (n > worst) try target.writePng(a, "artifacts/uiparticles-demo-strip.png");
        worst = @max(worst, n);
    }
    c.expect(worst == 0, "the list clip keeps sparkles out of the strip beside the panel ({d} px lit)", .{worst});

    // Run to the end of the second opening: every coin lands and counts exactly once.
    while (demo.time < open_first + open_every + 1.6) try demo.tick();
    c.expect(demo.opens == 2, "two chest openings ({d})", .{demo.opens});
    c.expect(demo.coins == 2 * coins_per_open, "{d} coins counted, 24 expected", .{demo.coins});
    c.expect(demo.fx.stats.flights_landed == demo.fx.stats.flights_started, "every flight landed ({d} of {d})", .{ demo.fx.stats.flights_landed, demo.fx.stats.flights_started });
    c.expect(demo.diag.unknown_regions == 0, "no effect names an unknown sprite region", .{});
    c.expect(demo.fx.stats.unknown_effects == 0, "every particle node found its effect", .{});
    c.expect(demo.presses >= 3, "the button burst on press ({d} presses)", .{demo.presses});

    // The punch: the counter is larger right after an arrival than at rest.
    c.expect(demo.time - demo.punch_at > 0.2, "the last punch is over", .{});
    if (c.failed != 0) {
        std.debug.print("uiparticles-demo: {d} checks passed, {d} FAILED\n", .{ c.passed, c.failed });
        return error.CheckFailed;
    }
    std.debug.print("uiparticles-demo check: {d} checks passed, 0 failed\n", .{c.passed});
}

// ── --bench ──────────────────────────────────────────────────────────────────────────────────

const bench_nodes = 50;
const bench_frames = 300;
const bench_warm = 90;

/// CPU time per frame, in columns both paths share: `sim` is the particle step, `adapt` turns the simulation's output
/// into the drawer's records (`uiParticles`, or `System.emit` + `particleLayers`), `tree` is the UI tree's own per-frame
/// work (`collectPaint`, layout and command emission; the layer path has none, so 0) and `render` is `Drawer.render`.
const Timings = struct {
    sim: u64 = 0,
    adapt: u64 = 0,
    tree: u64 = 0,
    render: u64 = 0,

    fn print(t: Timings, name: []const u8, live: usize) void {
        const f: f64 = bench_frames;
        const sim = @as(f64, @floatFromInt(t.sim)) / f / 1000;
        const adapt = @as(f64, @floatFromInt(t.adapt)) / f / 1000;
        const tree = @as(f64, @floatFromInt(t.tree)) / f / 1000;
        const render = @as(f64, @floatFromInt(t.render)) / f / 1000;
        std.debug.print("uiparticles-demo bench: {s:<6} live {d:>5}  sim {d:>7.1}  adapt {d:>7.1}  tree {d:>7.1}  render {d:>7.1}  total {d:>7.1} (us CPU per frame)\n", .{
            name, live, sim, adapt, tree, render, sim + adapt + tree + render,
        });
    }
};

/// 2,000 particles (40 live on each of 50 nodes) through UI effect nodes, then the same through the single-`System`
/// layer path the host had before U11, both rendered offscreen.
fn bench(init: std.process.Init, drawer: *gpu.Drawer, target: *gpu.Offscreen, assets: *Assets) !void {
    const a = init.gpa;
    const bench_effect: *const particles.Effect = for (assets.entries) |e| {
        if (std.mem.eql(u8, e.id, "bench")) break e.effect;
    } else return error.MissingEffect;

    // After: UI effect nodes.
    {
        var b: Builder = .{ .a = a };
        defer b.nodes.deinit(a);
        _ = try b.open(.{ .name = "Root", .size = px(canvas[0], canvas[1]) });
        const names = try a.alloc([]u8, bench_nodes);
        defer a.free(names);
        var named: usize = 0;
        defer for (names[0..named]) |n| a.free(n);
        for (0..bench_nodes) |i| {
            names[i] = try std.fmt.allocPrint(a, "Fx{d}", .{i});
            named += 1;
            const x: f32 = @floatFromInt(i % 5 * 90 + 20);
            const y: f32 = @floatFromInt(i / 5 * 74 + 20);
            try b.leaf(fxNode(names[i], x, y, 70, 54, .{ .effect = "bench", .emit = .area }));
        }
        b.close(0);
        var demo = try Demo.init(a, init.io, b.nodes.items, assets, drawer, .{ .effects = &assets.entries, .sprites = assets.set, .seed = 7 }, false);
        defer demo.deinit(drawer);
        try demo.start();
        var t: Timings = .{};
        var live: usize = 0;
        for (0..bench_warm + bench_frames) |frame_index| {
            const measured = frame_index >= bench_warm;
            const t0 = common.cpuTime();
            _ = try demo.fx.step(&demo.screen.runtime, demo.screen.view, .{ .real = dt, .game = dt });
            const t1 = common.cpuTime();
            const display = try demo.collect();
            const t2 = common.cpuTime();
            const lists = host.particles.uiParticles(demo.batches, demo.records, demo.fx.batches(), assets.set, demo.sheet, &demo.diag);
            const t3 = common.cpuTime();
            demo.layer[0] = .{ .ui = .{
                .commands = display.list.commands,
                .paint_table = display.list.paint_table,
                .mask_table = display.list.mask_table,
                .textures = &demo.textures,
                .canvas_scale = display.canvas_scale,
                .revision = demo.revision,
                .particles = lists,
            } };
            _ = try drawer.render(target.*, .{ .layers = &demo.layer, .text = .capture(demo.engine.apiEngine()), .clear = bg });
            const t4 = common.cpuTime();
            try drawer.wait();
            if (measured) {
                t.sim += t1 - t0;
                t.tree += t2 - t1;
                t.adapt += t3 - t2;
                t.render += t4 - t3;
                live = 0;
                for (demo.fx.batches()) |batch| live += batch.instances.len;
            }
        }
        t.print("ui", live);
    }

    // Before: one System, the same 50 effects as emitters, drawn as particle layers.
    {
        var sys = try particles.System.init(a, .{ .max_particles = 4096, .max_emitters = 64, .sprites = assets.set });
        defer sys.deinit();
        for (0..bench_nodes) |i| {
            const x: f32 = @floatFromInt(i % 5 * 90 + 55);
            const y: f32 = @floatFromInt(i / 5 * 74 + 47);
            _ = sys.play(bench_effect, .{ x, y }, .{ .seed = i + 1 });
        }
        const sheet = try drawer.loadSpriteSheet(assets.set, &pages, .{});
        defer drawer.releaseSpriteSheet(sheet);
        const instances = try a.alloc(particles.Instance, 4096);
        defer a.free(instances);
        const records = try a.alloc(gpu.ParticleInstance, 4096);
        defer a.free(records);
        var layers: [host.particles.layer_blends.len]gpu.Layer = undefined;
        var t: Timings = .{};
        var live: usize = 0;
        for (0..bench_warm + bench_frames) |frame_index| {
            const measured = frame_index >= bench_warm;
            const t0 = common.cpuTime();
            sys.step(dt);
            const t1 = common.cpuTime();
            const n = sys.emit(instances);
            const used = host.particles.particleLayers(&layers, records, instances[0..n], assets.set, sheet, .{ .scale = scale });
            const t2 = common.cpuTime();
            _ = try drawer.render(target.*, .{ .layers = used, .clear = bg });
            const t3 = common.cpuTime();
            try drawer.wait();
            if (measured) {
                t.sim += t1 - t0;
                t.adapt += t2 - t1;
                t.render += t3 - t2;
                live = n;
            }
        }
        t.print("layer", live);
    }
}
