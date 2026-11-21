//! Controls demo: a gallery of GabKit UI controls (`tools/controls/*.ui.zon`) driven by `gk_ui_controls.Controls`:
//! button, toggle, check box, radio group, tabs, a scroll view of 50 rows, a text input and a draggable.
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
const canvas: [2]f32 = .{ 480, 640 };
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
    status: Id,
    handle: Id,
    field_id: Id,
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
            .value = d.find("Field/Value"),
            .field = d.field_id,
            .caret = d.find("Field/Caret"),
            .selection = d.find("Field/Selection"),
            .placeholder = d.find("Field/Placeholder"),
            .capacity = 64,
        });
        return d;
    }

    fn destroy(d: *Demo) void {
        const a = d.a;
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
                    .focus_changed => if (e.node == d.field_id) d.field.setFocus(e.focused),
                    .pressed => if (e.node == d.field_id) {
                        _ = try d.field.tap(e.x, e.y);
                    },
                    .clicked => if (e.node != d.field_id) try d.say("clicked {s}", .{name}),
                    .toggled => try d.say("{s}: {s}", .{ name, if (e.checked == true) "on" else if (e.checked == false) "off" else "mixed" }),
                    .selected => try d.say("{s} selected {d}", .{ name, e.index }),
                    .drag => if (e.node == d.handle) try d.moveHandle(e.dx, e.dy),
                    .canceled, .drag_start, .drag_end => {},
                }
                continue;
            }
            if (d.field.poll()) |e| {
                switch (e) {
                    .submitted => try d.say("submitted {s}", .{d.field.value()}),
                    .changed => {},
                    .canceled => {},
                }
                // Enter and Escape end the edit: drop the focus, which comes back as a focus_changed event.
                if (e != .changed) try d.controls.blur();
                continue;
            }
            break;
        }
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
        if (!(d.field.isFocused() and d.field.key(k, mods))) _ = try d.controls.key(k, mods);
        try d.handleEvents();
    }

    fn step(d: *Demo, dt: f32) !void {
        try d.controls.step(dt);
        try d.field.step(dt);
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
    }
};

fn runCheck(init: std.process.Init) !void {
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const demo = try Demo.create(counter.allocator(), init.io, .mouse);
    defer demo.destroy();
    var check: Check = .{ .demo = demo };
    try check.script();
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
    pub const config: host.app.Config = .{ .title = "GabKit controls", .width = 480, .height = 640, .hover_and_wheel = true };
    const a = std.heap.c_allocator;

    drawer: gpu.Drawer,
    demo: *Demo,
    gfx: Gfx,
    text_active: bool = false,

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
            .text => |bytes| {
                d.field.insertText(bytes);
                try d.handleEvents();
            },
            .editing => |ed| d.field.editing(ed.text, ed.start),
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
                const mapped: ?kit.Key = switch (raw.key.key) {
                    sdl.SDLK_TAB => .tab,
                    sdl.SDLK_SPACE => .space,
                    sdl.SDLK_UP => .up,
                    sdl.SDLK_DOWN => .down,
                    sdl.SDLK_LEFT => .left,
                    sdl.SDLK_RIGHT => .right,
                    sdl.SDLK_RETURN => .enter,
                    sdl.SDLK_ESCAPE => .escape,
                    else => null,
                };
                if (mapped) |k| try d.key(k, .{ .shift = shift });
            },
            else => {},
        }
        try w.syncText(ctx);
    }

    /// The soft keyboard and IME follow the text input's focus.
    fn syncText(w: *Window, ctx: *host.app.Context) !void {
        const want = w.demo.field.wantsText();
        if (want == w.text_active) return;
        w.text_active = want;
        if (!want) return ctx.stopText();
        const caret = try w.demo.field.caretRect();
        const sx = ctx.metrics.window[0] / ctx.metrics.pixels[0];
        const sy = ctx.metrics.window[1] / ctx.metrics.pixels[1];
        try ctx.startTextWith(.{ .area = .{ .x = @intFromFloat(caret.x * sx), .y = @intFromFloat(caret.y * sy), .w = @intFromFloat(@max(1, caret.w * sx)), .h = @intFromFloat(@max(1, caret.h * sy)) } });
    }

    pub fn tick(w: *Window, _: *host.app.Context, dt: f32) !void {
        try w.demo.step(dt);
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
