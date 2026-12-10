//! Text effects demo (X2): the five built-in effects on the public text FX hook, on one 480 x 500 screen built in code.
//!
//!   wave, shake, typewriter (with a fade), rainbow, a plain control line, one line mixing three effects, and scramble.
//!
//!   zig build text-fx-demo -- --shot FILE.png [--time T]   one frame, 960 x 1000, at clock T seconds (default 1.2)
//!   zig build text-fx-demo -- --frames DIR N               N frames at 60 fps (frame-000.png ...), for a video
//!   zig build text-fx-demo -- --check                      renders frames and asserts what each effect must show
//!
//! Every frame goes through the normal path: `Screen.step` advances the UI clock, the paint table is on, and a changed
//! text patches its own commands.
const std = @import("std");
const host = @import("gk_host");
const common = @import("demo-common.zig");
const fxm = @import("gk_ui_fx");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;
const uib = ui.uib;
const fx = ui.text_fx;

const canvas: [2]f32 = .{ 480, 500 };
const scale = 2;
const usage = "usage: zig build text-fx-demo -- [--shot FILE.png [--time T] | --frames DIR N | --check]\n";
const bg: ui.draw.Color = .{ .r = 18, .g = 20, .b = 28, .a = 255 };

const wave_id = 1;
const shake_id = 2;
const typewriter_id = 3;
const rainbow_id = 4;
const scramble_id = 5;
const catalog = [_]ui.rich.Named(u16){
    .{ .name = "wave", .value = wave_id },
    .{ .name = "shake", .value = shake_id },
    .{ .name = "typewriter", .value = typewriter_id },
    .{ .name = "rainbow", .value = rainbow_id },
    .{ .name = "scramble", .value = scramble_id },
};

/// Row names, top to bottom; each is a text node at `row_top + i * row_pitch`.
const rows = [_][]const u8{ "Wave", "Shake", "Typewriter", "Rainbow", "Plain", "Mixed", "Scramble" };
const row_top = 70;
const row_pitch = 60;
const row_height = 50;

fn px(w: f32, h: f32) ui.schema.Size {
    return .{ .w = .{ .px = w }, .h = .{ .px = h } };
}

fn build(a: std.mem.Allocator) ![]uib.Node {
    const nodes = try a.alloc(uib.Node, 2 + rows.len);
    nodes[0] = .{ .end = @intCast(nodes.len), .component = null, .local = .{ .name = "Root", .size = px(canvas[0], canvas[1]) } };
    nodes[1] = .{ .end = 2, .component = null, .local = .{
        .name = "Title",
        .offset = .{ 24, 14 },
        .size = px(432, 40),
        .text = .{ .style = "label", .str = .{ .literal = "Text effects: wave, shake, typewriter, rainbow, scramble" }, .tint = "#7E93B5", .wrap = .none },
    } };
    for (rows, 0..) |name, i| nodes[2 + i] = .{ .end = @intCast(3 + i), .component = null, .local = .{
        .name = name,
        .offset = .{ 24, @floatFromInt(row_top + i * row_pitch) },
        .size = px(432, row_height),
        .text = .{ .style = "title", .str = .{ .literal = "" }, .tint = "#E8F2FF", .wrap = .none },
    } };
    return nodes;
}

const Demo = struct {
    a: std.mem.Allocator,
    engine: *host.text.Engine,
    screen: ui.Screen,
    set: *fxm.text.Set,
    entries: *[5]fx.Entry,
    registry: *fx.Registry,
    model_documents: []uib.Document,
    layer: [1]gpu.Layer = undefined,
    revision: u64 = 1,
    buffers: ui.rich.Buffers,
    arena: std.heap.ArenaAllocator,

    fn init(a: std.mem.Allocator, io: std.Io, nodes: []const uib.Node, reduced: bool) !*Demo {
        const d = try a.create(Demo);
        errdefer a.destroy(d);
        d.a = a;
        d.engine = try a.create(host.text.Engine);
        errdefer a.destroy(d.engine);
        d.engine.* = try host.text.Engine.init(a, io, .{ .atlas = .{}, .assets = host.text.bundled_assets, .fallback = .none });
        errdefer d.engine.deinit();
        _ = try d.engine.addStyle(.{ .name = "title", .fonts = host.text.bundled_fonts, .size = 34, .mode = .sdf });
        _ = try d.engine.addStyle(.{ .name = "label", .fonts = host.text.bundled_fonts, .size = 16, .mode = .sdf });
        // The registry, its entries and the parameter set outlive the screen; the demo retunes two parameters.
        d.set = try a.create(fxm.text.Set);
        errdefer a.destroy(d.set);
        d.set.* = .{ .wave = .{ .amplitude = 6, .speed = 0.7, .period = 9 }, .typewriter = .{ .chars_per_second = 14, .fade = 3 }, .scramble = .{ .chars_per_second = 12 } };
        d.entries = try a.create([5]fx.Entry);
        errdefer a.destroy(d.entries);
        d.registry = try a.create(fx.Registry);
        errdefer a.destroy(d.registry);
        d.registry.* = .{ .entries = try d.set.bind(&catalog, d.entries) };
        d.model_documents = try a.alloc(uib.Document, 1);
        errdefer a.free(d.model_documents);
        d.model_documents[0] = .{ .name = "TextFx", .kind = .screen, .canvas = canvas, .base = null, .root = 0, .exposes = &.{}, .states = &.{}, .behaviors = &.{} };
        const project: ui.Project = .{
            .arena = .init(a),
            .model = .{ .documents = d.model_documents, .nodes = nodes, .textures = &.{} },
            .content_hash = 0,
        };
        d.screen = try project.create(a, "TextFx", .{
            .pixels = .{ canvas[0] * scale, canvas[1] * scale },
            .engine = d.engine.apiEngine(),
            .text_fx = d.registry,
            .reduced_motion = reduced,
        });
        errdefer d.screen.deinit();
        d.screen.setCanvas(.{ canvas[0] * scale, canvas[1] * scale }, canvas);
        d.arena = .init(a);
        errdefer d.arena.deinit();
        const cap: ui.rich.Capacity = .{ .text = 128, .runs = 8, .styles = 8, .objects = 0, .links = 0, .slots = 0, .depth = 4 };
        d.buffers = try cap.alloc(d.arena.allocator());
        d.revision = 1;
        try d.fill();
        return d;
    }

    fn deinit(d: *Demo) void {
        d.arena.deinit();
        d.screen.deinit();
        d.engine.deinit();
        d.a.destroy(d.engine);
        d.a.destroy(d.set);
        d.a.destroy(d.entries);
        d.a.destroy(d.registry);
        d.a.free(d.model_documents);
        d.a.destroy(d);
    }

    fn row(d: *Demo, name: []const u8) ui.NodeHandle {
        return d.screen.node(d.screen.runtime.find(name).?);
    }

    /// One effect over the whole text, or plain for id zero.
    fn single(d: *Demo, name: []const u8, text: []const u8, id: u16) !void {
        var b = ui.rich.Builder.init(d.buffers);
        try b.push(.{ .fx = id });
        try b.text(text);
        try b.pop();
        try d.row(name).setRich(b.result());
    }

    fn fill(d: *Demo) !void {
        try d.single("Wave", "Wavy water", wave_id);
        try d.single("Shake", "Shaky hands", shake_id);
        try d.single("Typewriter", "Typed one by one", typewriter_id);
        try d.single("Rainbow", "Rainbow colours", rainbow_id);
        try d.single("Plain", "Plain control", 0);
        try d.single("Scramble", "Scrambled letters decode", scramble_id);
        var b = ui.rich.Builder.init(d.buffers);
        try b.text("Mix ");
        for ([_]struct { []const u8, u16 }{ .{ "wave ", wave_id }, .{ "shake ", shake_id }, .{ "hue", rainbow_id } }) |part| {
            try b.push(.{ .fx = part[1] });
            try b.text(part[0]);
            try b.pop();
        }
        try d.row("Mixed").setRich(b.result());
    }

    /// Run one UI frame: advance the clock by `dt` and collect the display list.
    fn frame(d: *Demo, dt: f32) !gpu.Frame {
        if (dt > 0) _ = d.screen.step(dt);
        const display = try d.screen.collectPaint(true);
        if (display.changed) d.revision +%= 1;
        d.layer[0] = .{ .ui = .{
            .commands = display.list.commands,
            .paint_table = display.list.paint_table,
            .mask_table = display.list.mask_table,
            .textures = &.{},
            .canvas_scale = display.canvas_scale,
            .revision = d.revision,
            .patched = display.patched,
        } };
        return .{ .layers = &d.layer, .text = .capture(d.engine.apiEngine()), .clear = bg };
    }

    /// Frames up to clock `t` in 1/60 s steps; the first is at clock zero, where every text starts.
    fn advance(d: *Demo, drawer: *gpu.Drawer, target: gpu.Offscreen, t: f32) !void {
        _ = try drawer.render(target, try d.frame(0));
        const steps: u32 = @intFromFloat(@round(t * 60));
        for (0..steps) |_| _ = try drawer.render(target, try d.frame(1.0 / 60.0));
    }
};

pub fn main(init: std.process.Init) !void {
    defer sdl.SDL_Quit();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    run(init.gpa, init.io, args[1..]) catch |failure| {
        std.debug.print("text-fx-demo: {s}: {s}\n", .{ @errorName(failure), sdl.SDL_GetError() });
        return failure;
    };
}

const Mode = union(enum) { shot: struct { path: [:0]const u8, time: f32 }, frames: struct { dir: []const u8, count: u32 }, check };

fn parse(args: []const [:0]const u8) !?Mode {
    if (args.len >= 2 and std.mem.eql(u8, args[0], "--shot")) {
        var time: f32 = 1.2;
        if (args.len == 4 and std.mem.eql(u8, args[2], "--time")) time = try std.fmt.parseFloat(f32, args[3]) else if (args.len != 2) return error.InvalidArguments;
        return .{ .shot = .{ .path = args[1], .time = time } };
    }
    if (args.len == 3 and std.mem.eql(u8, args[0], "--frames")) return .{ .frames = .{ .dir = args[1], .count = try std.fmt.parseInt(u32, args[2], 10) } };
    if (args.len == 1 and std.mem.eql(u8, args[0], "--check")) return .check;
    return null;
}

/// The demo with `main`'s arguments; the iOS metal check calls it too.
pub fn run(gpa: std.mem.Allocator, io: std.Io, args: []const [:0]const u8) !void {
    const mode = (try parse(args)) orelse {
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
    var target = try gpu.Offscreen.init(device, canvas[0] * scale, canvas[1] * scale);
    defer target.deinit();
    const nodes = try build(a);
    defer a.free(nodes);

    switch (mode) {
        .shot => |spec| {
            var demo = try Demo.init(a, io, nodes, false);
            defer demo.deinit();
            try demo.advance(&drawer, target, spec.time);
            try target.writePng(a, spec.path);
        },
        .frames => |spec| {
            var demo = try Demo.init(a, io, nodes, false);
            defer demo.deinit();
            try std.Io.Dir.cwd().createDirPath(io, spec.dir);
            _ = try drawer.render(target, try demo.frame(0));
            for (0..spec.count) |i| {
                _ = try drawer.render(target, try demo.frame(1.0 / 60.0));
                const path = try std.fmt.allocPrintSentinel(a, "{s}/frame-{d:0>3}.png", .{ spec.dir, i }, 0);
                defer a.free(path);
                try target.writePng(a, path);
            }
        },
        .check => try check(io, a, &drawer, &target, nodes),
    }
}

const width: usize = @intFromFloat(canvas[0] * scale);
const height: usize = @intFromFloat(canvas[1] * scale);

/// Device-pixel rows of a text row.
fn band(i: usize) struct { y0: usize, y1: usize } {
    return .{ .y0 = (row_top + i * row_pitch) * scale, .y1 = (row_top + i * row_pitch + row_height) * scale };
}

fn read(a: std.mem.Allocator, target: *gpu.Offscreen) ![]u8 {
    const pixels = try a.alloc(u8, width * height * 4);
    errdefer a.free(pixels);
    try target.readRgba(pixels);
    return pixels;
}

fn bandEqual(x: []const u8, y: []const u8, i: usize) bool {
    const b = band(i);
    return std.mem.eql(u8, x[b.y0 * width * 4 .. b.y1 * width * 4], y[b.y0 * width * 4 .. b.y1 * width * 4]);
}

/// Pixels in the band that differ from the background.
fn ink(p: []const u8, i: usize) usize {
    const b = band(i);
    var n: usize = 0;
    var at = b.y0 * width * 4;
    while (at < b.y1 * width * 4) : (at += 4) n += @intFromBool(p[at] != bg.r or p[at + 1] != bg.g or p[at + 2] != bg.b);
    return n;
}

/// Whether the band holds a strongly red, green and blue pixel: a hue spread, not one colour.
fn spectrum(p: []const u8, i: usize) bool {
    const b = band(i);
    var red = false;
    var green = false;
    var blue = false;
    var at = b.y0 * width * 4;
    while (at < b.y1 * width * 4) : (at += 4) {
        const r: i32 = p[at];
        const g: i32 = p[at + 1];
        const bl: i32 = p[at + 2];
        red = red or (r > 200 and g < 80 and bl < 80);
        green = green or (g > 200 and r < 80 and bl < 80);
        blue = blue or (bl > 200 and r < 80 and g < 80);
    }
    return red and green and blue;
}

fn check(io: std.Io, a: std.mem.Allocator, drawer: *gpu.Drawer, target: *gpu.Offscreen, nodes: []const uib.Node) !void {
    var live = try Demo.init(a, io, nodes, false);
    defer live.deinit();
    // The first frame is at clock zero: the typewriter has shown nothing.
    _ = try drawer.render(target.*, try live.frame(0));
    const start = try read(a, target);
    defer a.free(start);
    try expect(ink(start, 2) == 0, "the typewriter shows nothing at clock zero");
    try expect(ink(start, 0) > 200 and ink(start, 4) > 200, "wave and plain text draw at clock zero");
    try expect(ink(start, 6) > 200, "the scramble draws letters at clock zero");
    for (0..9) |_| _ = try drawer.render(target.*, try live.frame(1.0 / 60.0));
    const early = try read(a, target);
    defer a.free(early);
    const some = ink(early, 2);
    try expect(some > 0, "the typewriter has started after 0.15 s");
    try expect(!bandEqual(start, early, 0), "the wave moved");
    try expect(!bandEqual(start, early, 1), "the shake moved");
    try expect(bandEqual(start, early, 4), "the plain control did not change");
    try expect(!bandEqual(start, early, 6), "the scramble changed");
    // Let the typewriter finish; its band grows and then stops changing.
    for (0..150) |_| _ = try drawer.render(target.*, try live.frame(1.0 / 60.0));
    const late = try read(a, target);
    defer a.free(late);
    try expect(ink(late, 2) > some * 2, "the typewriter revealed the rest of the text");
    try expect(spectrum(late, 3), "the rainbow row shows red, green and blue");
    try expect(spectrum(late, 5) or ink(late, 5) > 200, "the mixed row draws");
    try expect(bandEqual(start, late, 4), "the plain control never changed");
    try expect(!bandEqual(start, late, 6) and !bandEqual(early, late, 6), "the scramble settled on its text");
    common.keepCheckPng(io, a, target, "artifacts/text-fx-demo-check.png");
    const before = live.screen.textFxStats();
    try expect(before.unknown_runs == 0 and before.applied_runs > 0, "every run found its effect");

    // Determinism: a second demo at the same clock draws the same pixels.
    var twin = try Demo.init(a, io, nodes, false);
    defer twin.deinit();
    // The live demo's texts started at clock zero (its first frame). The twin never drew at zero: an explicit start
    // gives it the same ages, so the frame depends on the clock alone.
    twin.screen.setTextFxStart(0);
    live.screen.setFxClock(1.0);
    twin.screen.setFxClock(1.0);
    _ = try drawer.render(target.*, try live.frame(0));
    const first = try read(a, target);
    defer a.free(first);
    _ = try drawer.render(target.*, try twin.frame(0));
    const second = try read(a, target);
    defer a.free(second);
    try expect(std.mem.eql(u8, first, second), "the same clock draws the same frame");
    try expect(ink(first, 6) > 200 and !bandEqual(first, late, 6), "the scramble was still scrambling at that clock");

    // Reduced motion: the wave and shake rows equal what plain text would draw, the typewriter shows everything at once.
    var calm = try Demo.init(a, io, nodes, true);
    defer calm.deinit();
    _ = try drawer.render(target.*, try calm.frame(0));
    const calm_start = try read(a, target);
    defer a.free(calm_start);
    for (0..30) |_| _ = try drawer.render(target.*, try calm.frame(1.0 / 60.0));
    const calm_later = try read(a, target);
    defer a.free(calm_later);
    try expect(bandEqual(calm_start, calm_later, 0) and bandEqual(calm_start, calm_later, 1), "reduced motion keeps wave and shake still");
    try expect(ink(calm_start, 2) > 200 and bandEqual(calm_start, calm_later, 2), "reduced motion shows the typewriter text at once");
    try expect(!bandEqual(start, calm_start, 2), "the live typewriter differed at clock zero");
    try expect(bandEqual(late, calm_later, 6), "a settled scramble equals the reduced-motion text");
    try expect(bandEqual(calm_start, calm_later, 6) and !bandEqual(start, calm_start, 6), "reduced motion shows the scramble text at once");
    std.debug.print("text-fx-demo: all checks passed\n", .{});
}

fn expect(ok: bool, what: []const u8) !void {
    if (!ok) {
        std.debug.print("text-fx-demo: check failed: {s}\n", .{what});
        return error.CheckFailed;
    }
}
