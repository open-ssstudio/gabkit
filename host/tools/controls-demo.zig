//! Controls demo: a gallery of GabKit UI controls (`tools/controls/*.ui.zon`) driven by `gk_ui_controls.Controls`:
//! button, toggle, check box, radio group, tabs, a scroll view of 50 rows, a text input, a long single-line field that
//! scrolls to the caret, a multi-line notes box and a draggable.
//!
//!   zig build controls-demo                          a window: hover, click, wheel, drag, Tab, Space, arrows
//!   zig build controls-demo -- --shot FILE.png       renders a showcase state offscreen (SDL offscreen driver)
//!   zig build controls-demo -- --check               scripted presses, keys and wheel with asserts; exits non-zero on failure
//!
//! It shows the wiring a game needs: pointer, hover, wheel and key input go to `Controls`; `Controls.poll` events
//! update the screen; a text input is wired to a `TextInput` through `focus_changed`, `pressed` and the key order
//! documented in `ui/src/controls/controls.zig`.
const std = @import("std");
const host = @import("gk_host");
const kit = @import("gk_ui_controls");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;

const Id = ui.host.Id;
const blob = @embedFile("controls.uib");
const white_png = @embedFile("white.png");
const canvas: [2]f32 = .{ 480, 800 };
const usage = "usage: zig build controls-demo -- [--shot FILE.png] [--check]\n";
/// Canvas pixels per wheel notch.
const wheel_step: f32 = 48;
const bg: ui.draw.Color = .{ .r = 20, .g = 22, .b = 28, .a = 255 };

const Options = struct {
    shot: ?[]const u8 = null,
    check: bool = false,

    fn parse(args: []const [:0]const u8) !Options {
        var o: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            // `--gk-*` flags (a script, headless, live control) belong to the host in window mode.
            if (std.mem.startsWith(u8, args[i], "--gk-")) break;
            if (std.mem.eql(u8, args[i], "--check")) {
                o.check = true;
            } else if (std.mem.eql(u8, args[i], "--shot")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.shot = args[i];
            } else return error.InvalidArguments;
        }
        return o;
    }
};

/// The screen, its controls and the text input, with the input methods the window and the check both use.
const Demo = struct {
    a: std.mem.Allocator,
    // apiEngine() captures this address, so the engine must not move.
    engine: *host.text.Engine,
    project: ui.Project,
    screen: ui.Screen,
    controls: kit.Controls,
    field: kit.TextInput,
    /// The long single-line field and the multi-line notes box (U4d): their `Clip` nodes scroll the text.
    long: kit.TextInput,
    notes: kit.TextInput,
    notes_bars: [4]Id,
    status: Id,
    handle: Id,
    field_id: Id,
    long_id: Id,
    notes_id: Id,
    /// The draggable's offset from its authored place, canvas pixels.
    handle_offset: [2]f32 = .{ 0, 0 },
    events: usize = 0,
    /// The control under the mouse, for the hover status line.
    hovered: ?Id = null,

    fn create(a: std.mem.Allocator, io: std.Io, device: kit.controls.Device) !*Demo {
        const d = try a.create(Demo);
        errdefer a.destroy(d);
        d.a = a;
        // `create` leaves the fields undefined: the defaults do not apply.
        d.handle_offset = .{ 0, 0 };
        d.events = 0;
        d.hovered = null;
        d.engine = try a.create(host.text.Engine);
        errdefer a.destroy(d.engine);
        d.engine.* = try host.text.Engine.init(a, io, .{ .atlas = .{}, .assets = host.text.bundled_assets, .fallback = .none });
        errdefer d.engine.deinit();
        _ = try d.engine.addStyle(.{ .name = "ui", .fonts = host.text.bundled_fonts, .size = 20, .mode = .sdf });
        d.project = try ui.Project.load(a, blob);
        errdefer d.project.deinit();
        d.screen = try d.project.create(a, "Gallery", .{ .pixels = canvas, .engine = d.engine.apiEngine() });
        errdefer d.screen.deinit();
        d.status = d.find("Status");
        d.handle = d.find("Track/Handle");
        d.field_id = d.find("Field");
        try d.screen.node(d.status).reserveText(64, null);
        d.controls = try kit.Controls.init(a, &d.screen, .{ .device = device });
        errdefer d.controls.deinit();
        d.field = try kit.TextInput.init(a, .{
            .screen = &d.screen,
            .value = d.find("Field/Clip/Value"),
            .field = d.field_id,
            .caret = d.find("Field/Clip/Caret"),
            .selection = d.find("Field/Clip/Selection"),
            .placeholder = d.find("Field/Placeholder"),
            .capacity = 64,
        });
        errdefer d.field.deinit();
        d.long_id = d.find("Long");
        d.long = try kit.TextInput.init(a, .{
            .screen = &d.screen,
            .value = d.find("Long/Clip/Value"),
            .field = d.long_id,
            .caret = d.find("Long/Clip/Caret"),
            .selection = d.find("Long/Clip/Selection"),
            .placeholder = d.find("Long/Placeholder"),
            .capacity = 256,
        });
        errdefer d.long.deinit();
        d.notes_id = d.find("Notes");
        // Sel0 is `selection`; Sel1..Sel4 are copied by init, so they need not outlive this call.
        d.notes_bars = .{ d.find("Notes/Clip/Sel1"), d.find("Notes/Clip/Sel2"), d.find("Notes/Clip/Sel3"), d.find("Notes/Clip/Sel4") };
        d.notes = try kit.TextInput.init(a, .{
            .screen = &d.screen,
            .value = d.find("Notes/Clip/Value"),
            .field = d.notes_id,
            .caret = d.find("Notes/Clip/Caret"),
            .selection = d.find("Notes/Clip/Sel0"),
            .selection_more = &d.notes_bars,
            .placeholder = d.find("Notes/Placeholder"),
            .capacity = 512,
            .multiline = true,
        });
        return d;
    }

    fn destroy(d: *Demo) void {
        const a = d.a;
        d.notes.deinit();
        d.long.deinit();
        d.field.deinit();
        d.controls.deinit();
        d.screen.deinit();
        d.project.deinit();
        d.engine.deinit();
        a.destroy(d.engine);
        a.destroy(d);
    }

    fn find(d: *Demo, path: []const u8) Id {
        return d.screen.runtime.find(path) orelse std.debug.panic("controls gallery has no node {s}", .{path});
    }

    /// The text input a control node belongs to, if it is one.
    fn inputFor(d: *Demo, id: Id) ?*kit.TextInput {
        if (id == d.field_id) return &d.field;
        if (id == d.long_id) return &d.long;
        if (id == d.notes_id) return &d.notes;
        return null;
    }

    fn focusedInput(d: *Demo) ?*kit.TextInput {
        for ([_]*kit.TextInput{ &d.field, &d.long, &d.notes }) |input| if (input.isFocused()) return input;
        return null;
    }

    fn say(d: *Demo, comptime fmt: []const u8, args: anytype) !void {
        var buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        try d.screen.node(d.status).set(.text, .{ .literal = line });
    }

    /// Drains `Controls` and `TextInput` events into the screen. Run it after every input.
    fn handleEvents(d: *Demo) !void {
        const rt = &d.screen.runtime;
        while (true) {
            if (d.controls.poll()) |e| {
                d.events += 1;
                const name = rt.readNode(e.node).?.p.name;
                switch (e.kind) {
                    // The text input wiring: focus first, then the press position for the caret.
                    .focus_changed => if (d.inputFor(e.node)) |input| input.setFocus(e.focused),
                    .pressed => if (d.inputFor(e.node)) |input| {
                        _ = try input.tap(e.x, e.y);
                    },
                    .clicked => if (d.inputFor(e.node) == null) try d.say("clicked {s}", .{name}),
                    .toggled => try d.say("{s}: {s}", .{ name, if (e.checked == true) "on" else if (e.checked == false) "off" else "mixed" }),
                    .selected => try d.say("{s} selected {d}", .{ name, e.index }),
                    .drag => if (e.node == d.handle) try d.moveHandle(e.dx, e.dy),
                    .canceled, .drag_start, .drag_end => {},
                }
                continue;
            }
            if (try d.pollInputs()) continue;
            break;
        }
    }

    /// One text input event, if any. Enter, Ctrl+Enter and Escape end the edit: drop the focus, which comes back as a
    /// focus_changed event.
    fn pollInputs(d: *Demo) !bool {
        const names = [_][]const u8{ "Field", "Long", "Notes" };
        for ([_]*kit.TextInput{ &d.field, &d.long, &d.notes }, names) |input, name| {
            const e = input.poll() orelse continue;
            switch (e) {
                .submitted => if (input == &d.field) try d.say("submitted {s}", .{input.value()}) else try d.say("{s} submitted {d} bytes", .{ name, input.value().len }),
                .changed, .canceled => {},
            }
            if (e != .changed) try d.controls.blur();
            return true;
        }
        return false;
    }

    fn moveHandle(d: *Demo, dx: f32, dy: f32) !void {
        const scale = d.screen.runtime.scale;
        // The handle sits at (10, 10) in a 220 x 300 track and is 60 x 60.
        d.handle_offset[0] = std.math.clamp(d.handle_offset[0] + dx / scale, -10, 150);
        d.handle_offset[1] = std.math.clamp(d.handle_offset[1] + dy / scale, -10, 230);
        try d.screen.node(d.handle).setPositionOffset(d.handle_offset);
    }

    fn down(d: *Demo, x: f32, y: f32) !void {
        try d.controls.pointerDown(1, x, y);
        try d.handleEvents();
    }

    fn move(d: *Demo, x: f32, y: f32) !void {
        try d.controls.pointerMove(1, x, y);
        try d.handleEvents();
    }

    fn up(d: *Demo, x: f32, y: f32) !void {
        try d.controls.pointerUp(1, x, y);
        try d.handleEvents();
    }

    fn cancel(d: *Demo) !void {
        try d.controls.pointerCancel(1);
        try d.handleEvents();
    }

    fn click(d: *Demo, x: f32, y: f32) !void {
        try d.down(x, y);
        try d.up(x, y);
    }

    /// `dx`, `dy` are wheel notches, positive up and right, as `host.app.Event.wheel` reports them.
    fn wheel(d: *Demo, x: f32, y: f32, dx: f32, dy: f32) !void {
        try d.controls.wheel(x, y, -dx * wheel_step, -dy * wheel_step);
    }

    /// A key goes to the focused text input first; Controls gets what it leaves.
    fn key(d: *Demo, k: kit.Key, mods: kit.Mods) !void {
        const used = if (d.focusedInput()) |input| input.key(k, mods) else false;
        if (!used) _ = try d.controls.key(k, mods);
        try d.handleEvents();
    }

    fn step(d: *Demo, dt: f32) !void {
        try d.controls.step(dt);
        try d.field.step(dt);
        try d.long.step(dt);
        try d.notes.step(dt);
    }

    /// Centre of a node in drawable pixels, for a script that clicks by name.
    fn centre(d: *Demo, path: []const u8) ![2]f32 {
        const r = (try d.screen.read(d.find(path))).rect;
        return ui.layout.canvasToDevice(&d.screen.runtime, .{ r.x + r.w / 2, r.y + r.h / 2 });
    }

    fn clickNode(d: *Demo, path: []const u8) !void {
        const c = try d.centre(path);
        try d.click(c[0], c[1]);
    }

    /// Puts the gallery in a state that shows most visuals.
    fn showcase(d: *Demo) !void {
        try d.clickNode("Toggle");
        try d.clickNode("Check");
        try d.clickNode("Radios/R2");
        try d.clickNode("Tabs/tab2");
        const list = try d.centre("List");
        try d.wheel(list[0], list[1], 0, -4);
        const handle = try d.centre("Track/Handle");
        try d.down(handle[0], handle[1]);
        try d.move(handle[0] + 40, handle[1] + 30);
        try d.up(handle[0] + 40, handle[1] + 30);
        try d.clickNode("Field");
        d.field.insertText("hello world");
        try d.handleEvents();
        try d.step(0.1);
        try d.controls.setEnabled(d.find("Off"), false);
        _ = try d.controls.focus(d.find("Check"));
        const button = try d.centre("Button");
        try d.controls.hover(button[0], button[1]);
        try d.say("showcase", .{});
        try d.handleEvents();
    }
};

const long_text = "A long single line of text that does not fit in the field, so it scrolls to follow the caret";
const notes_text = "Notes have several lines.";
const notes_more = "They wrap at the width of the box, and the view scrolls with the caret as it moves.";

/// The text inputs of U4d, typed and selected for the screenshot: the long field is scrolled to its end, the notes box
/// has a selection across two lines.
fn textShowcase(d: *Demo) !void {
    try d.clickNode("Long");
    d.long.insertText(long_text);
    try d.handleEvents();
    try d.clickNode("Notes");
    d.notes.insertText(notes_text);
    try d.key(.enter, .{});
    d.notes.insertText(notes_more);
    try d.key(.enter, .{});
    d.notes.insertText("Third line.");
    try d.handleEvents();
    try d.step(0.1);
    // Up one line, then select to the end of the next one.
    try d.key(.up, .{});
    try d.key(.home, .{});
    try d.key(.down, .{ .shift = true });
    try d.key(.end, .{ .shift = true });
    try d.step(0.1);
    try d.say("text showcase", .{});
}

/// The drawer's texture table for the gallery: every texture is the white square, tinted by the document.
const Gfx = struct {
    a: std.mem.Allocator,
    textures: []?gpu.Texture,
    layer: [1]gpu.Layer = undefined,
    revision: u64 = 0,

    fn init(a: std.mem.Allocator, demo: *Demo) !Gfx {
        const textures = try a.alloc(?gpu.Texture, demo.screen.runtime.textureTableLen());
        @memset(textures, null);
        return .{ .a = a, .textures = textures };
    }

    fn deinit(g: *Gfx, drawer: *gpu.Drawer) void {
        for (g.textures) |maybe| if (maybe) |texture| drawer.releaseTexture(texture);
        g.a.free(g.textures);
    }

    fn frame(g: *Gfx, drawer: *gpu.Drawer, demo: *Demo) !gpu.Frame {
        const display = try demo.screen.collectPaint(true);
        if (display.changed) g.revision +%= 1;
        var patched = display.patched;
        for (display.list.commands) |cmd| {
            const id = switch (cmd) {
                .quad => |q| q.texture,
                .nine_slice => |q| q.texture,
                else => continue,
            };
            if (id >= g.textures.len) return error.BadTextureId;
            if (g.textures[id] != null) continue;
            g.textures[id] = try drawer.loadImage(white_png, .{});
            g.revision +%= 1;
            patched = null;
        }
        g.layer[0] = .{ .ui = .{
            .commands = display.list.commands,
            .paint_table = display.list.paint_table,
            .textures = g.textures,
            .canvas_scale = display.canvas_scale,
            .revision = g.revision,
            .patched = patched,
        } };
        return .{ .layers = &g.layer, .text = .capture(demo.engine.apiEngine()), .clear = bg };
    }
};

fn initOffscreen() !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, "offscreen");
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
}

fn runShot(init: std.process.Init, path: []const u8) !void {
    try initOffscreen();
    defer sdl.SDL_Quit();
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(init.gpa, device, .{});
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, @intFromFloat(canvas[0]), @intFromFloat(canvas[1]));
    defer target.deinit();
    const demo = try Demo.create(init.gpa, init.io, .mouse);
    defer demo.destroy();
    var gfx = try Gfx.init(init.gpa, demo);
    defer gfx.deinit(&drawer);
    try demo.showcase();
    try textShowcase(demo);
    const display = try gfx.frame(&drawer, demo);
    const stats = try drawer.render(target, display);
    try drawer.wait();
    if (std.fs.path.dirname(path)) |dir| if (dir.len != 0) try std.Io.Dir.cwd().createDirPath(init.io, dir);
    const path_z = try init.arena.allocator().allocSentinel(u8, path.len, 0);
    @memcpy(path_z, path);
    try target.writePng(init.gpa, path_z);
    std.debug.print("controls-demo: {d} commands, {d} draws on {s}, wrote {s}\n", .{ display.layers[0].ui.commands.len, stats.draws, device.name(), path });
}

// ── --check ──────────────────────────────────────────────────────────────────────────────────

const Check = struct {
    demo: *Demo,
    passed: usize = 0,
    failed: usize = 0,

    fn expect(c: *Check, ok: bool, comptime fmt: []const u8, args: anytype) void {
        if (ok) {
            c.passed += 1;
        } else {
            c.failed += 1;
            std.debug.print("controls-demo check FAILED: " ++ fmt ++ "\n", args);
        }
    }

    fn tint(c: *Check, path: []const u8) []const u8 {
        return c.demo.screen.runtime.readNode(c.demo.find(path)).?.p.sprite.?.tint;
    }

    fn shown(c: *Check, path: []const u8) bool {
        return c.demo.screen.runtime.readNode(c.demo.find(path)).?.p.visible;
    }

    fn status(c: *Check) []const u8 {
        return c.demo.screen.runtime.readNode(c.demo.status).?.p.text.?.str.literal;
    }

    fn expectTint(c: *Check, path: []const u8, want: []const u8) void {
        c.expect(std.mem.eql(u8, c.tint(path), want), "{s} tint {s}, wanted {s}", .{ path, c.tint(path), want });
    }

    fn expectStatus(c: *Check, want: []const u8) void {
        c.expect(std.mem.eql(u8, c.status(), want), "status \"{s}\", wanted \"{s}\"", .{ c.status(), want });
    }

    /// Scripted typing that scrolls the long field and moves across the lines of the notes box.
    fn textScript(c: *Check) !void {
        const d = c.demo;
        const long_clip = (try d.screen.read(d.find("Long/Clip"))).rect;
        c.expect(d.controls.kindOf(d.long_id) == .text_input and d.controls.kindOf(d.notes_id) == .text_input, "long and notes are text inputs", .{});

        // Long field: text wider than the field scrolls so the caret stays inside it.
        try d.clickNode("Long");
        c.expect(d.long.isFocused() and !d.field.isFocused(), "click focuses the long field", .{});
        d.long.insertText(long_text);
        try d.handleEvents();
        try d.step(1.0 / 60.0);
        var at = try d.long.caretRect();
        c.expect(d.long.scroll[0] > 0, "the long text scrolled by {d}", .{d.long.scroll[0]});
        c.expect(at.x >= long_clip.x and at.x + at.w <= long_clip.x + long_clip.w, "caret at {d} inside the field after typing", .{at.x});
        c.expect(d.screen.runtime.readNode(d.find("Long/Clip/Value")).?.position_offset[0] == -d.long.scroll[0], "the value node is offset by the scroll", .{});
        const end_scroll = d.long.scroll[0];
        try d.key(.home, .{});
        try d.step(1.0 / 60.0);
        at = try d.long.caretRect();
        c.expect(d.long.scroll[0] <= 0 and at.x >= long_clip.x and at.x < long_clip.x + 20, "Home scrolls back to the start", .{});
        try d.key(.end, .{});
        try d.step(1.0 / 60.0);
        c.expect(d.long.scroll[0] == end_scroll, "End scrolls back to the end", .{});
        for (0..long_text.len - 30) |_| try d.key(.backspace, .{});
        try d.step(1.0 / 60.0);
        c.expect(d.long.scroll[0] == 0, "deleting until the text fits leaves no gap", .{});
        try d.key(.tab, .{});

        // Notes: several lines, wrapped, with the view following the caret.
        try d.clickNode("Notes");
        c.expect(d.notes.isFocused() and !d.long.isFocused(), "click focuses the notes box", .{});
        const clip = (try d.screen.read(d.find("Notes/Clip"))).rect;
        d.notes.insertText(notes_text);
        try d.key(.enter, .{});
        d.notes.insertText(notes_more);
        try d.key(.enter, .{});
        d.notes.insertText("Third line.");
        try d.handleEvents();
        try d.step(1.0 / 60.0);
        c.expect(std.mem.count(u8, d.notes.value(), "\n") == 2, "Enter inserted line breaks", .{});
        c.expect(d.notes.scroll[1] > 0, "the notes scrolled down to the caret ({d})", .{d.notes.scroll[1]});
        at = try d.notes.caretRect();
        c.expect(at.y >= clip.y and at.y + at.h <= clip.y + clip.h + 0.5, "caret on the last line is inside the box", .{});
        try d.key(.home, .{ .ctrl = true });
        try d.step(1.0 / 60.0);
        c.expect(d.notes.editor.caret == 0 and d.notes.scroll[1] == 0, "Ctrl+Home goes to the start", .{});
        const top = (try d.notes.caretRect()).y;
        try d.key(.down, .{});
        try d.step(1.0 / 60.0);
        const second = (try d.notes.caretRect()).y;
        c.expect(second > top + 20, "Down moves a visual line", .{});
        try d.key(.down, .{});
        try d.key(.down, .{});
        try d.step(1.0 / 60.0);
        const lower = (try d.notes.caretRect()).y;
        c.expect(lower > second + 20 and lower + 20 <= clip.y + clip.h + 0.5, "more Downs keep the caret in view (y {d})", .{lower});
        try d.key(.page_up, .{});
        try d.step(1.0 / 60.0);
        c.expect((try d.notes.caretRect()).y < lower, "PageUp moves up", .{});
        try d.key(.up, .{});
        try d.key(.end, .{ .shift = true });
        try d.step(1.0 / 60.0);
        c.expect(d.notes.editor.hasSelection(), "Shift+End selects", .{});
        try d.key(.down, .{ .shift = true });
        try d.step(1.0 / 60.0);
        c.expect(c.shown("Notes/Clip/Sel0") and c.shown("Notes/Clip/Sel1"), "a selection across lines has a bar per line", .{});
        // A tap on the second visual line lands there.
        try d.key(.home, .{ .ctrl = true });
        try d.step(1.0 / 60.0);
        const line_h = second - top;
        const target = ui.layout.canvasToDevice(&d.screen.runtime, .{ clip.x + 30, top + line_h * 1.5 });
        try d.click(target[0], target[1]);
        try d.step(1.0 / 60.0);
        c.expect(d.notes.editor.caret >= notes_text.len + 1 - 20 and d.notes.editor.caret > 0 and (try d.notes.caretRect()).y > top + line_h / 2, "a click on line 2 puts the caret there (byte {d})", .{d.notes.editor.caret});
        try d.key(.enter, .{ .ctrl = true });
        var buf: [64]u8 = undefined;
        c.expectStatus(std.fmt.bufPrint(&buf, "Notes submitted {d} bytes", .{d.notes.value().len}) catch unreachable);
        c.expect(!d.notes.isFocused(), "Ctrl+Enter submitted and ended the edit", .{});
    }

    fn script(c: *Check) !void {
        const d = c.demo;
        const enabled = "#3B5BA5";
        // initial states from the document's states, applied by Controls.init
        c.expectTint("Button/Bg", enabled);
        c.expectTint("Toggle/Bg", enabled);
        c.expect(!c.shown("Check/Mark") and !c.shown("Button/Ring"), "marks and rings start hidden", .{});
        c.expect(d.controls.kindOf(d.find("Tabs")) == .tab_group and d.controls.kindOf(d.find("List")) == .scroll_view and
            d.controls.kindOf(d.find("Track/Handle")) == .draggable and d.controls.kindOf(d.find("Field")) == .text_input, "kinds bound from behavior names", .{});

        // hover (mouse): highlighted, then back
        const button = try d.centre("Button");
        try d.controls.hover(button[0], button[1]);
        c.expectTint("Button/Bg", "#5A7BD0");
        try d.controls.hoverLeave();
        c.expectTint("Button/Bg", enabled);

        // press, leave, return, click
        try d.down(button[0], button[1]);
        c.expectTint("Button/Bg", "#27407C");
        try d.move(button[0], button[1] + 200);
        c.expectTint("Button/Bg", enabled);
        try d.move(button[0], button[1]);
        try d.up(button[0], button[1]);
        c.expectStatus("clicked Button");

        // toggle, check box, radio group
        try d.clickNode("Toggle");
        c.expectStatus("Toggle: on");
        c.expectTint("Toggle/Bg", "#3FB06F"); // on, and the mouse is still over it
        try d.controls.hoverLeave();
        c.expectTint("Toggle/Bg", "#2E8B57");
        try d.clickNode("Check");
        c.expectStatus("Check: on");
        c.expect(c.shown("Check/Mark"), "check mark shows when checked", .{});
        try d.clickNode("Radios/R1");
        try d.clickNode("Radios/R2");
        c.expectStatus("R2 selected 1");
        c.expect(c.shown("Radios/R2/Mark") and !c.shown("Radios/R1/Mark"), "one radio is on", .{});

        // tabs
        try d.clickNode("Tabs/tab3");
        c.expectStatus("Tabs selected 2");
        c.expect(c.shown("Tabs/Marker") and d.screen.runtime.readNode(d.find("Tabs/Marker")).?.p.offset[0] == 300, "tab marker moved under tab 3", .{});

        // scroll view: wheel, drag, and a tap on a row
        const list = try d.centre("List");
        const list_id = d.find("List");
        try d.wheel(list[0], list[1], 0, -3);
        c.expect(d.controls.scrollOffset(list_id).?[1] == 3 * wheel_step, "wheel scrolled to {d}", .{d.controls.scrollOffset(list_id).?[1]});
        try d.wheel(list[0], list[1], 0, 100);
        c.expect(d.controls.scrollOffset(list_id).?[1] == 0, "wheel clamps at the top", .{});
        try d.say("scroll", .{});
        try d.down(list[0], list[1]);
        try d.move(list[0], list[1] - 60);
        try d.up(list[0], list[1] - 60);
        c.expect(d.controls.scrollOffset(list_id).?[1] == 60, "drag scrolled the list by 60, not {d}", .{d.controls.scrollOffset(list_id).?[1]});
        c.expectStatus("scroll"); // a drag is not a click
        try d.clickNode("List/Clip/Inner/R05");
        c.expectStatus("clicked R05");

        // draggable: moves by the drag, never clicks
        const handle = try d.centre("Track/Handle");
        try d.say("drag", .{});
        try d.down(handle[0], handle[1]);
        try d.move(handle[0] + 50, handle[1] + 20);
        try d.up(handle[0] + 50, handle[1] + 20);
        c.expect(d.handle_offset[0] == 50 and d.handle_offset[1] == 20, "handle at {d},{d}", .{ d.handle_offset[0], d.handle_offset[1] });
        c.expectStatus("drag");

        // keyboard
        try d.key(.tab, .{});
        c.expect(d.controls.focused() == d.find("Button") and c.shown("Button/Ring"), "Tab focuses the first control and shows its ring", .{});
        try d.key(.enter, .{});
        c.expectStatus("clicked Button");
        try d.key(.tab, .{});
        try d.key(.tab, .{});
        c.expect(d.controls.focused() == d.find("Check"), "Tab walks the chain in tree order", .{});
        try d.key(.space, .{});
        c.expectStatus("Check: off");
        _ = try d.controls.focus(d.find("Radios/R2"));
        try d.key(.right, .{});
        c.expectStatus("R3 selected 2");
        try d.key(.escape, .{});
        c.expect(d.controls.focused() == null, "Escape clears the focus", .{});

        // text input: a click focuses and types, Tab leaves
        try d.clickNode("Field");
        c.expect(d.field.isFocused() and d.controls.focused() == d.field_id, "click focuses the text input", .{});
        d.field.insertText("héllo");
        try d.handleEvents();
        c.expect(std.mem.eql(u8, d.field.value(), "héllo"), "typed \"{s}\"", .{d.field.value()});
        try d.step(1.0 / 60.0);
        c.expect(!c.shown("Field/Placeholder"), "placeholder hides once there is text", .{});
        try d.key(.tab, .{});
        c.expect(!d.field.isFocused() and d.controls.focused() != d.field_id, "Tab leaves the text input", .{});
        try d.controls.blur();
        try d.handleEvents();

        // disabled
        try d.controls.setEnabled(d.find("Off"), false);
        c.expectTint("Off/Bg", "#4A4F5A");
        try d.say("idle", .{});
        try d.clickNode("Off");
        c.expectStatus("idle");
    }

    /// The same inputs without asserts: what a frame loop does, for the allocation count.
    fn churn(c: *Check) !void {
        const d = c.demo;
        const names = [_][]const u8{ "Button", "Toggle", "Check", "Radios/R1", "Radios/R3", "Tabs/tab1", "Tabs/tab2", "Field", "List/Clip/Inner/R01" };
        for (names) |name| {
            const p = try d.centre(name);
            try d.controls.hover(p[0], p[1]);
            try d.click(p[0], p[1]);
        }
        const list = try d.centre("List");
        try d.wheel(list[0], list[1], 0, -2);
        try d.down(list[0], list[1]);
        try d.move(list[0], list[1] - 80);
        for (0..20) |_| try d.step(1.0 / 60.0);
        try d.up(list[0], list[1] - 80);
        for (0..20) |_| try d.step(1.0 / 60.0);
        const handle = try d.centre("Track/Handle");
        try d.down(handle[0], handle[1]);
        try d.move(handle[0] - 30, handle[1] + 10);
        try d.cancel();
        for ([_]kit.Key{ .tab, .tab, .space, .right, .enter, .left, .escape }) |k| try d.key(k, .{});
        try d.controls.setEnabled(d.find("Off"), false);
        try d.controls.setEnabled(d.find("Off"), true);
        d.field.insertText("x");
        try d.handleEvents();
        try c.textChurn();
    }

    /// Typing, motion and selection in the long field and the notes box, from the same text every round.
    fn textChurn(c: *Check) !void {
        const d = c.demo;
        d.long.setValue(long_text);
        d.notes.setValue(notes_text ++ "\n" ++ notes_more ++ "\nThird line.");
        try d.clickNode("Long");
        d.long.insertText("xx");
        try d.key(.home, .{ .shift = true });
        try d.key(.end, .{});
        try d.step(1.0 / 60.0);
        try d.clickNode("Notes");
        for ([_]kit.Key{ .home, .down, .down, .page_down, .up, .end, .enter, .backspace, .page_up, .left }) |k| {
            try d.key(k, .{ .shift = k == .down });
            try d.step(1.0 / 60.0);
        }
        d.notes.insertText("yy");
        try d.key(.home, .{ .ctrl = true });
        try d.key(.end, .{ .ctrl = true, .shift = true });
        try d.step(1.0 / 60.0);
        _ = try d.notes.caretRect();
        try d.controls.blur();
        try d.handleEvents();
    }
};

fn runCheck(init: std.process.Init) !void {
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const demo = try Demo.create(counter.allocator(), init.io, .mouse);
    defer demo.destroy();
    var check: Check = .{ .demo = demo };
    try check.script();
    try check.textScript();
    // Two warm-up rounds, then one counted: input, wheel, keys and steps allocate nothing.
    try check.churn();
    try check.churn();
    const bytes = counter.allocated_bytes;
    const calls = counter.alloc_index;
    try check.churn();
    const allocated = counter.allocated_bytes - bytes;
    const alloc_calls = counter.alloc_index - calls;
    check.expect(allocated == 0 and alloc_calls == 0, "input allocated {d} bytes in {d} calls", .{ allocated, alloc_calls });
    check.expect(demo.controls.dropped == 0, "{d} events dropped", .{demo.controls.dropped});
    std.debug.print("controls-demo check: {d} checks passed, {d} failed, {d} events, input allocation {d} bytes in {d} calls\n", .{ check.passed, check.failed, demo.events, allocated, alloc_calls });
    if (check.failed != 0) return error.CheckFailed;
}

// ── window ───────────────────────────────────────────────────────────────────────────────────

var window_io: std.Io = undefined;

const Window = struct {
    pub const config: host.app.Config = .{ .title = "GabKit controls", .width = 480, .height = 800, .hover_and_wheel = true };
    const a = std.heap.c_allocator;

    drawer: gpu.Drawer,
    demo: *Demo,
    gfx: Gfx,
    /// The text input the soft keyboard and IME area currently follow.
    text_target: ?*kit.TextInput = null,
    /// The caret rectangle last given to the IME, so the area follows the caret as it moves or scrolls.
    text_area: ?[4]f32 = null,

    pub fn init(w: *Window, ctx: *host.app.Context, _: [][*c]u8) !void {
        w.drawer = try gpu.Drawer.init(a, ctx.device, .{});
        errdefer w.drawer.deinit();
        w.demo = try Demo.create(a, window_io, .mouse);
        errdefer w.demo.destroy();
        w.gfx = try Gfx.init(a, w.demo);
        // Scripts (`--gk-script tools/controls/smoke.zon`) address nodes by path and drive hover and wheel.
        try ctx.agent.addScreen(null, &w.demo.screen);
    }

    fn view(w: *Window, ctx: *host.app.Context) void {
        w.demo.screen.view = ctx.metrics.apply(&w.demo.screen.runtime);
    }

    fn cursorAt(w: *Window, ctx: *host.app.Context, p: host.input.Vec2) !void {
        const under = try w.demo.controls.controlAt(p.x, p.y);
        if (under != w.demo.hovered) {
            w.demo.hovered = under;
            if (under) |id| try w.demo.say("hover {s}", .{w.demo.screen.runtime.readNode(id).?.p.name});
        }
        const kind = if (under) |id| w.demo.controls.kindOf(id) else null;
        ctx.setCursor(if (kind) |k| switch (k) {
            .text_input => .text,
            .draggable => .move,
            else => .hand,
        } else .arrow);
    }

    pub fn event(w: *Window, ctx: *host.app.Context, e: host.app.Event) !void {
        const d = w.demo;
        w.view(ctx);
        switch (e) {
            .back => ctx.stop = true,
            .pointer_down => |p| try d.down(p.x, p.y),
            .pointer_move => |s| try d.move(s.position.x, s.position.y),
            .pointer_up => |s| try d.up(s.position.x, s.position.y),
            .pointer_cancel => try d.cancel(),
            .hover => |p| {
                try d.controls.hover(p.x, p.y);
                try w.cursorAt(ctx, p);
            },
            .hover_leave => {
                try d.controls.hoverLeave();
                ctx.setCursor(.arrow);
            },
            .wheel => |m| {
                try d.wheel(m.position.x, m.position.y, m.dx, m.dy);
                try d.say("scrolled {d}", .{@as(u32, @intFromFloat(d.controls.scrollOffset(d.find("List")).?[1]))});
            },
            .text => |bytes| if (d.focusedInput()) |input| {
                input.insertText(bytes);
                try d.handleEvents();
            },
            .editing => |ed| if (d.focusedInput()) |input| input.editing(ed.text, ed.start),
            .key => |k| {
                const mapped: kit.Key = switch (k.key) {
                    .left => .left,
                    .right => .right,
                    .home => .home,
                    .end => .end,
                    .backspace => .backspace,
                    .delete => .delete,
                    .enter => .enter,
                    .escape => .escape,
                    .select_all => .select_all,
                    .copy, .paste, .cut => return,
                };
                try d.key(mapped, .{ .shift = k.shift, .ctrl = k.ctrl });
            },
            .sdl => |raw| if (raw.type == sdl.SDL_EVENT_KEY_DOWN) {
                const shift = raw.key.mod & sdl.SDL_KMOD_SHIFT != 0;
                const ctrl = raw.key.mod & sdl.SDL_KMOD_CTRL != 0;
                const mapped: ?kit.Key = switch (raw.key.key) {
                    sdl.SDLK_TAB => .tab,
                    sdl.SDLK_SPACE => .space,
                    sdl.SDLK_UP => .up,
                    sdl.SDLK_DOWN => .down,
                    sdl.SDLK_PAGEUP => .page_up,
                    sdl.SDLK_PAGEDOWN => .page_down,
                    sdl.SDLK_LEFT => .left,
                    sdl.SDLK_RIGHT => .right,
                    sdl.SDLK_RETURN => .enter,
                    sdl.SDLK_ESCAPE => .escape,
                    else => null,
                };
                if (mapped) |k| try d.key(k, .{ .shift = shift, .ctrl = ctrl });
            },
            else => {},
        }
        try w.syncText(ctx);
    }

    /// The soft keyboard and IME follow the focused text input, and the IME area follows its caret: input starts when
    /// the focus arrives and the area moves whenever the caret rectangle does (typing, motion, scrolling, resize).
    fn syncText(w: *Window, ctx: *host.app.Context) !void {
        const input = w.demo.focusedInput();
        if (input != w.text_target) {
            w.text_target = input;
            w.text_area = null;
            if (input == null) return ctx.stopText();
        }
        const target = input orelse return;
        const caret = try target.caretRect();
        const now: [4]f32 = .{ caret.x, caret.y, caret.w, caret.h };
        const old = w.text_area;
        if (old) |last| if (std.mem.eql(f32, &last, &now)) return;
        w.text_area = now;
        const sx = ctx.metrics.window[0] / ctx.metrics.pixels[0];
        const sy = ctx.metrics.window[1] / ctx.metrics.pixels[1];
        const area: sdl.SDL_Rect = .{ .x = @intFromFloat(caret.x * sx), .y = @intFromFloat(caret.y * sy), .w = @intFromFloat(@max(1, caret.w * sx)), .h = @intFromFloat(@max(1, caret.h * sy)) };
        if (old == null) try ctx.startTextWith(.{ .area = area }) else try ctx.setTextArea(area, 0);
    }

    pub fn tick(w: *Window, ctx: *host.app.Context, dt: f32) !void {
        try w.demo.step(dt);
        w.view(ctx);
        try w.syncText(ctx);
    }

    pub fn frame(w: *Window, ctx: *host.app.Context, _: f32) !void {
        w.view(ctx);
        const display = try w.gfx.frame(&w.drawer, w.demo);
        _ = w.drawer.present(ctx.window, display) catch |failure| switch (failure) {
            error.SwapchainUnavailable => return,
            else => return failure,
        };
        host.agent.captureFrame(ctx, &w.drawer, display);
    }

    pub fn quit(w: *Window, ctx: *host.app.Context) void {
        ctx.agent.removeScreen(&w.demo.screen);
        w.gfx.deinit(&w.drawer);
        w.demo.destroy();
        w.drawer.deinit();
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        std.debug.print("{s}", .{usage});
        return;
    }
    const opts = Options.parse(args[1..]) catch |err| {
        std.debug.print("{s}", .{usage});
        return err;
    };
    if (opts.check) return runCheck(init) catch |err| {
        std.debug.print("controls-demo check: {s}\n", .{@errorName(err)});
        return err;
    };
    if (opts.shot) |path| return runShot(init, path);
    window_io = init.io;
    const argv = try arena.allocSentinel([*c]u8, args.len, null);
    for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    const rc = host.app.Callbacks(Window).run(@intCast(argv.len), argv.ptr);
    if (rc != 0) return error.WindowFailed;
}
