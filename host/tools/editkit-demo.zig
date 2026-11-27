//! Editkit demo: the GabKit editor skin (`tools/editkit/*.ui.zon`, 13 px text, dark and dense) on the U4e editor widgets.
//! A menu bar on top, then left panel | (canvas over bottom panel) | right panel in nested splitters, a status bar, a
//! context menu on a right click in the canvas, and a colour picker in the right panel.
//!
//!   zig build editkit-demo                          a window: menus (Alt or F10, arrows, Enter, Escape), drag the dividers,
//!                                                   pick a colour, right-click the canvas
//!   zig build editkit-demo -- --shot FILE.png       renders four states offscreen at 1x and 2x (FILE.png, FILE-menu.png,
//!                                                   FILE-context.png, FILE-dropdown.png and the same with -2x); `--bitmap`
//!                                                   draws the text with bitmap glyphs instead of SDF
//!   zig build editkit-demo -- --check               scripted input with asserts and a counted-allocation run
const std = @import("std");
const host = @import("gk_host");
const kit = @import("gk_ui_controls");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;

const Id = ui.host.Id;
const blob = @embedFile("editkit.uib");
const white_png = @embedFile("white.png");
const icons_png = @embedFile("icons.png");
const canvas: [2]f32 = .{ 1280, 720 };
const usage = "usage: zig build editkit-demo -- [--shot FILE.png] [--bitmap] [--check]\n";
const bg: ui.draw.Color = .{ .r = 22, .g = 23, .b = 27, .a = 255 };
const wheel_step: f32 = 48;
const text_size: f32 = 13;
/// The text glyphs: SDF, or bitmaps rasterized at the device size (`--bitmap`).
const Mode = enum { sdf, bitmap };

const Options = struct {
    shot: ?[]const u8 = null,
    check: bool = false,
    bitmap: bool = false,

    fn parse(args: []const [:0]const u8) !Options {
        var o: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (std.mem.startsWith(u8, args[i], "--gk-")) break;
            if (std.mem.eql(u8, args[i], "--check")) {
                o.check = true;
            } else if (std.mem.eql(u8, args[i], "--bitmap")) {
                o.bitmap = true;
            } else if (std.mem.eql(u8, args[i], "--shot")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.shot = args[i];
            } else return error.InvalidArguments;
        }
        return o;
    }
};

/// Menu command ids (`Item.id`, reported by `menu_activated`).
const Cmd = enum(u32) {
    new = 1,
    open,
    recent_a,
    recent_b,
    recent_deep,
    save,
    save_as,
    quit,
    undo,
    redo,
    cut,
    copy,
    paste,
    tool_move,
    tool_rotate,
    tool_scale,
    grid,
    rulers,
    wire,
    zoom_in,
    zoom_out,
    about,
    add_node,
    duplicate,
    delete,
    properties,
};

fn item(cmd: Cmd, label: []const u8) kit.menus.Item {
    return .{ .id = @intFromEnum(cmd), .label = label };
}

/// The caller owns the menu content; `Controls` toggles the marks of check and radio items in it.
const MenuData = struct {
    deep: [1]kit.menus.Item = undefined,
    recent: [3]kit.menus.Item = undefined,
    file: [8]kit.menus.Item = undefined,
    edit: [9]kit.menus.Item = undefined,
    view: [6]kit.menus.Item = undefined,
    help: [1]kit.menus.Item = undefined,
    context: [5]kit.menus.Item = undefined,
    menus: [4]kit.menus.Menu = undefined,
    shortcuts: [9]kit.menus.Shortcut = undefined,

    fn init(m: *MenuData) void {
        const sep: kit.menus.Item = .{ .kind = .separator };
        m.deep = .{item(.recent_deep, "level3.ui")};
        m.recent = .{ item(.recent_a, "scene_a.ui"), item(.recent_b, "scene_b.ui"), .{ .kind = .submenu, .label = "More", .sub = &m.deep } };
        m.file = .{
            item(.new, "New Scene"),
            item(.open, "Open..."),
            .{ .kind = .submenu, .label = "Open Recent", .sub = &m.recent },
            sep,
            item(.save, "Save"),
            .{ .id = @intFromEnum(Cmd.save_as), .label = "Save As...", .disabled = true },
            sep,
            item(.quit, "Quit"),
        };
        m.edit = .{
            item(.undo, "Undo"),
            item(.redo, "Redo"),
            sep,
            item(.cut, "Cut"),
            item(.copy, "Copy"),
            item(.paste, "Paste"),
            sep,
            .{ .kind = .radio, .id = @intFromEnum(Cmd.tool_move), .label = "Tool: Move", .checked = true },
            .{ .kind = .radio, .id = @intFromEnum(Cmd.tool_rotate), .label = "Tool: Rotate" },
        };
        m.view = .{
            .{ .kind = .check, .id = @intFromEnum(Cmd.grid), .label = "Grid", .checked = true },
            .{ .kind = .check, .id = @intFromEnum(Cmd.rulers), .label = "Rulers", .checked = true },
            .{ .kind = .check, .id = @intFromEnum(Cmd.wire), .label = "Wireframe" },
            sep,
            item(.zoom_in, "Zoom In"),
            item(.zoom_out, "Zoom Out"),
        };
        m.help = .{item(.about, "About GabKit")};
        m.context = .{ item(.add_node, "Add Node"), item(.duplicate, "Duplicate"), item(.delete, "Delete"), sep, item(.properties, "Properties...") };
        m.menus = .{
            .{ .label = "File", .items = &m.file },
            .{ .label = "Edit", .items = &m.edit },
            .{ .label = "View", .items = &m.view },
            .{ .label = "Help", .items = &m.help },
        };
        const ctrl: kit.Mods = .{ .ctrl = true };
        m.shortcuts = .{
            .{ .press = .{ .char = 'n' }, .mods = ctrl, .id = @intFromEnum(Cmd.new) },
            .{ .press = .{ .char = 'o' }, .mods = ctrl, .id = @intFromEnum(Cmd.open) },
            .{ .press = .{ .char = 's' }, .mods = ctrl, .id = @intFromEnum(Cmd.save) },
            .{ .press = .{ .char = 'q' }, .mods = ctrl, .id = @intFromEnum(Cmd.quit) },
            .{ .press = .{ .char = 'z' }, .mods = ctrl, .id = @intFromEnum(Cmd.undo) },
            .{ .press = .{ .char = 'z' }, .mods = .{ .ctrl = true, .shift = true }, .id = @intFromEnum(Cmd.redo) },
            .{ .press = .{ .char = 'x' }, .mods = ctrl, .id = @intFromEnum(Cmd.cut) },
            .{ .press = .{ .char = 'c' }, .mods = ctrl, .id = @intFromEnum(Cmd.copy) },
            .{ .press = .{ .char = 'v' }, .mods = ctrl, .id = @intFromEnum(Cmd.paste) },
        };
    }
};

const layers = [_][]const u8{ "Default", "Background", "Foreground", "UI", "Effects", "Debug" };
const tree_rows = 400;
const swatches = [_][4]u8{
    .{ 232, 163, 61, 255 }, .{ 217, 83, 79, 255 }, .{ 92, 184, 92, 255 }, .{ 63, 136, 234, 255 },
    .{ 155, 89, 182, 255 }, .{ 236, 240, 241, 255 }, .{ 127, 140, 141, 255 }, .{ 44, 62, 80, 255 },
};

// Node paths of the demo screen.
const p_main = "Main";
const p_rest = "Main/Second/Rest";
const p_mid = "Main/Second/Rest/First/Mid";
const p_left = "Main/First/Left";
const p_canvas = "Main/Second/Rest/First/Mid/First/Canvas";
const p_bottom = "Main/Second/Rest/First/Mid/Second/Bottom";
const p_right = "Main/Second/Rest/Second/Right";

const Demo = struct {
    a: std.mem.Allocator,
    io: std.Io,
    engine: *host.text.Engine,
    project: ui.Project,
    screen: ui.Screen,
    controls: kit.Controls,
    ramps: std.EnumArray(kit.color.Ramp, ui.draw.TextureId),
    name: kit.TextInput,
    hex: kit.TextInput,
    menu: MenuData,
    status: Id,
    tree: Id,
    picker: Id,
    layer: Id,
    name_id: Id,
    hex_id: Id,
    labels: [][]u8,
    events: usize = 0,
    quit: bool = false,

    fn create(a: std.mem.Allocator, io: std.Io, device: kit.controls.Device, mode: Mode) !*Demo {
        const d = try a.create(Demo);
        errdefer a.destroy(d);
        d.a = a;
        d.io = io;
        d.events = 0;
        d.quit = false;
        d.menu.init();
        d.engine = try a.create(host.text.Engine);
        errdefer a.destroy(d.engine);
        d.engine.* = try host.text.Engine.init(a, io, .{ .atlas = .{}, .assets = host.text.bundled_assets, .fallback = .none });
        errdefer d.engine.deinit();
        _ = try d.engine.addStyle(.{ .name = "ui", .fonts = host.text.bundled_fonts, .size = text_size, .mode = switch (mode) {
            .sdf => .sdf,
            .bitmap => .bitmap,
        } });
        d.project = try ui.Project.load(a, blob);
        errdefer d.project.deinit();
        d.screen = try d.project.create(a, "EditKit", .{ .pixels = canvas, .engine = d.engine.apiEngine() });
        errdefer d.screen.deinit();
        d.status = d.find("Status");
        try d.screen.node(d.status).reserveText(96, null);
        d.ramps = try kit.color.registerRamps(&d.screen);
        d.controls = try kit.Controls.init(a, &d.screen, .{ .device = device });
        errdefer d.controls.deinit();
        const c = &d.controls;
        d.tree = d.find(p_left ++ "/Tree");
        d.picker = d.find(p_right ++ "/Colour");
        d.layer = d.find(p_right ++ "/Layer");
        d.name_id = d.find(p_right ++ "/NameField");
        d.hex_id = d.find(p_right ++ "/Colour/Hex");

        // Menus.
        try c.setMenuPopups(&.{ d.find("Menu0"), d.find("Menu1"), d.find("Menu2") }, 64);
        c.setShortcuts(&d.menu.shortcuts);
        try c.setMenuBar(d.find("MenuBar"), &d.menu.menus);

        // Splitters: the side panels keep their pixels when the window changes size.
        try c.setSplitter(d.find(p_main), .{ .mode = .fixed_first, .value = 240, .min_first = 150, .min_second = 520 });
        try c.setSplitter(d.find(p_rest), .{ .mode = .fixed_second, .value = 260, .min_first = 300, .min_second = 220 });
        try c.setSplitter(d.find(p_mid), .{ .mode = .fixed_second, .value = 190, .min_first = 120, .min_second = 60 });

        // The tree stand-in: a recycled list of 400 rows.
        d.labels = try a.alloc([]u8, tree_rows);
        for (d.labels, 0..) |*l, i| l.* = try std.fmt.allocPrint(a, "{s} {d}", .{ if (i % 5 == 0) "Group" else "Node", i });
        errdefer {
            for (d.labels) |l| a.free(l);
            a.free(d.labels);
        }
        try c.setRows(d.tree, "EkListRow", .{ .label_bytes = 64 });
        try c.setCount(d.tree, tree_rows);

        // The inspector.
        const right = p_right;
        try c.setRange(d.find(right ++ "/PosX"), -1000, 1000, 0.5);
        try c.setRange(d.find(right ++ "/PosY"), -1000, 1000, 0.5);
        try c.setRange(d.find(right ++ "/PosZ"), -1000, 1000, 0.5);
        try c.setDecimals(d.find(right ++ "/PosX"), 1);
        try c.setDecimals(d.find(right ++ "/PosY"), 1);
        try c.setDecimals(d.find(right ++ "/PosZ"), 1);
        try c.setScrub(d.find(right ++ "/PosX"), 4);
        try c.setScrub(d.find(right ++ "/PosY"), 4);
        try c.setScrub(d.find(right ++ "/PosZ"), 4);
        try c.setRange(d.find(right ++ "/Scale"), 0.1, 4, 0);
        try c.setValue(d.find(right ++ "/Scale"), 1);
        try c.setRows(d.find("DropPop/List"), "EkListRowPlain", .{ .viewport = 104 });
        try c.setDropdown(d.layer, d.find("DropPop"), &layers);
        try c.setDropdownSelected(d.layer, 0);
        try c.setChecked(d.find(right ++ "/Visible"), true);
        try c.setChecked(d.find(right ++ "/ModeA"), true);
        try c.setTooltipNode(d.find("Tip"));
        c.setTooltip(d.find(right ++ "/Apply"), "Apply the inspector values");
        c.setTooltip(d.find(right ++ "/Reset"), "Back to the saved values");
        c.setTooltip(d.find(p_left ++ "/Add"), "Add a node");
        c.setTooltip(d.find(p_left ++ "/Remove"), "Remove the selected node");
        c.setTooltip(d.find(p_left ++ "/Show"), "Show or hide the node");
        c.setTooltip(d.find(p_left ++ "/Lock"), "Lock the node");
        c.setTooltip(d.find(right ++ "/Scale"), "Scale, 0.1 to 4");

        // The colour picker: its palette row, and the new and old swatches.
        try c.setPalette(d.picker, &swatches);
        try c.setOldColor(d.picker, swatches[0]);
        try c.setColor(d.picker, swatches[0]);

        d.name = try kit.TextInput.init(a, textConfig(&d.screen, d.name_id, 64));
        errdefer d.name.deinit();
        d.hex = try kit.TextInput.init(a, textConfig(&d.screen, d.hex_id, 16));
        errdefer d.hex.deinit();
        d.name.setValue("Hero");
        try d.syncHex();
        c.clearEvents();
        try d.fillRows();
        try d.say("Ready", .{});
        return d;
    }

    fn textConfig(screen: *ui.Screen, field: Id, capacity: usize) kit.text_input.Config {
        const rt = &screen.runtime;
        return .{
            .screen = screen,
            .value = rt.findFrom(field, "Clip/Value").?,
            .field = field,
            .caret = rt.findFrom(field, "Clip/Caret").?,
            .selection = rt.findFrom(field, "Clip/Selection").?,
            .placeholder = rt.findFrom(field, "Placeholder").?,
            .capacity = capacity,
        };
    }

    fn destroy(d: *Demo) void {
        const a = d.a;
        d.hex.deinit();
        d.name.deinit();
        for (d.labels) |l| a.free(l);
        a.free(d.labels);
        d.controls.deinit();
        d.screen.deinit();
        d.project.deinit();
        d.engine.deinit();
        a.destroy(d.engine);
        a.destroy(d);
    }

    fn find(d: *Demo, path: []const u8) Id {
        return d.screen.runtime.find(path) orelse std.debug.panic("editkit screen has no node {s}", .{path});
    }

    fn inputFor(d: *Demo, id: Id) ?*kit.TextInput {
        if (id == d.name_id) return &d.name;
        if (id == d.hex_id) return &d.hex;
        return null;
    }

    fn focusedInput(d: *Demo) ?*kit.TextInput {
        if (d.name.isFocused()) return &d.name;
        if (d.hex.isFocused()) return &d.hex;
        return null;
    }

    fn say(d: *Demo, comptime fmt: []const u8, args: anytype) !void {
        var buf: [96]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        try d.screen.node(d.status).set(.text, .{ .literal = line });
    }

    /// The hex field shows the picker's colour unless the user is typing in it.
    fn syncHex(d: *Demo) !void {
        if (d.hex.isFocused()) return;
        var buf: [16]u8 = undefined;
        d.hex.setValue(d.controls.colorHex(d.picker, &buf).?);
    }

    fn cmdName(id: u32) []const u8 {
        return std.enums.tagName(Cmd, @enumFromInt(id)) orelse "?";
    }

    /// Drains `Controls` and `TextInput` events into the screen. Run it after every input.
    fn handleEvents(d: *Demo) !void {
        const rt = &d.screen.runtime;
        while (true) {
            if (d.controls.poll()) |e| {
                d.events += 1;
                switch (e.kind) {
                    .focus_changed => if (d.inputFor(e.node)) |input| input.setFocus(e.focused),
                    .pressed => if (d.inputFor(e.node)) |input| {
                        _ = try input.tap(e.x, e.y);
                    },
                    .menu_activated => {
                        if (e.index == @intFromEnum(Cmd.quit)) d.quit = true;
                        try d.say("menu: {s}{s}", .{ cmdName(e.index), if (e.checked == true) " (on)" else if (e.checked == false) " (off)" else "" });
                    },
                    .split_changed => try d.say("{s}: first pane {d:.0} px", .{ rt.readNode(e.node).?.p.name, e.value }),
                    .color_changed => try d.syncHex(),
                    .color_committed => {
                        var buf: [16]u8 = undefined;
                        try d.say("colour {s}", .{d.controls.colorHex(d.picker, &buf).?});
                    },
                    .clicked => if (e.node == d.tree) {
                        try d.say("opened row {d}", .{e.index});
                    } else if (d.inputFor(e.node) == null and d.controls.kindOf(e.node) == .button and
                        !kit.Controls.isWithin(rt, e.node, d.find("MenuBar")) and !kit.Controls.isWithin(rt, e.node, d.picker))
                    {
                        try d.say("clicked {s}", .{rt.readNode(e.node).?.p.name});
                    },
                    .toggled => try d.say("{s}: {s}", .{ rt.readNode(e.node).?.p.name, if (e.checked == true) "on" else "off" }),
                    .selected => if (e.node == d.tree) {
                        try d.say("selected row {d}", .{e.index});
                    } else if (e.node == d.layer) try d.say("layer: {s}", .{layers[e.index]}),
                    .value_committed => try d.say("{s} = {d:.1}", .{ rt.readNode(e.node).?.p.name, e.value }),
                    .value_changed, .edit_request, .canceled, .drag_start, .drag, .drag_end, .popup_closed , .hold_progress, .held, .hold_canceled, .repeated, .cue => {},
                    // Tree view and property grid events (U4e) belong to tools/dataviews-demo.zig.
                    .activated, .rename_request, .drop, .prop_changed, .prop_committed, .reset, .color_request, .pick_request => {},
                }
                continue;
            }
            if (try d.pollInputs()) continue;
            break;
        }
        try d.fillRows();
    }

    fn fillRows(d: *Demo) !void {
        const rt = &d.screen.runtime;
        while (try d.controls.pollRow(d.tree)) |row| {
            const label = rt.findFrom(row.node, "Label").?;
            try d.screen.node(label).set(.text, .{ .literal = d.labels[row.index] });
            const icon = rt.findFrom(row.node, "Icon").?;
            try d.screen.node(icon).set(.region, .{ if (row.index % 5 == 0) 0 else 16, 0, 16, 16 });
        }
    }

    fn pollInputs(d: *Demo) !bool {
        for ([_]*kit.TextInput{ &d.name, &d.hex }) |input| {
            const e = input.poll() orelse continue;
            switch (e) {
                .submitted => if (input == &d.hex) {
                    if (!try d.controls.setColorHex(d.picker, input.value())) try d.say("not a colour: {s}", .{input.value()});
                } else try d.say("renamed to {s}", .{input.value()}),
                .changed, .canceled => {},
            }
            if (e != .changed) {
                try d.controls.blur();
                try d.syncHex();
            }
            return true;
        }
        return false;
    }

    // ── input ────────────────────────────────────────────────────────────────────────────────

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

    fn hover(d: *Demo, x: f32, y: f32) !void {
        try d.controls.hover(x, y);
        try d.handleEvents();
    }

    fn wheel(d: *Demo, x: f32, y: f32, dx: f32, dy: f32) !void {
        try d.controls.wheel(x, y, -dx * wheel_step, -dy * wheel_step);
        try d.handleEvents();
    }

    /// The right button went down: a context menu over the canvas.
    fn secondary(d: *Demo, x: f32, y: f32) !void {
        const under = try d.controls.hitAt(x, y);
        const inside = if (under) |h| kit.Controls.isWithin(&d.screen.runtime, h, d.find(p_canvas)) else false;
        if (!inside) return;
        try d.controls.openContextMenu(&d.menu.context, x, y);
        try d.handleEvents();
    }

    /// A key goes to the shortcut table first, then to the focused text input; Controls gets what it leaves.
    fn key(d: *Demo, k: kit.Key, mods: kit.Mods) !void {
        const used = if (d.focusedInput()) |input| input.key(k, mods) else false;
        if (!used) _ = try d.controls.key(k, mods);
        try d.handleEvents();
    }

    fn shortcut(d: *Demo, press: kit.menus.Press, mods: kit.Mods) !bool {
        const hit = try d.controls.shortcut(press, mods);
        try d.handleEvents();
        return hit;
    }

    /// Typed text: a letter is a menu mnemonic while the menus are active, else it goes to the focused field.
    fn text(d: *Demo, bytes: []const u8) !void {
        if (bytes.len == 1 and std.ascii.isAscii(bytes[0]) and try d.controls.menuChar(bytes[0])) return d.handleEvents();
        if (d.focusedInput()) |input| input.insertText(bytes);
        try d.handleEvents();
    }

    fn step(d: *Demo, dt: f32) !void {
        try d.controls.step(dt);
        try d.name.step(dt);
        try d.hex.step(dt);
        try d.fillRows();
    }

    fn centre(d: *Demo, path: []const u8) ![2]f32 {
        const r = (try d.screen.read(d.find(path))).rect;
        return ui.layout.canvasToDevice(&d.screen.runtime, .{ r.x + r.w / 2, r.y + r.h / 2 });
    }

    fn pointAt(d: *Demo, path: []const u8, fx: f32, fy: f32) ![2]f32 {
        const r = (try d.screen.read(d.find(path))).rect;
        return ui.layout.canvasToDevice(&d.screen.runtime, .{ r.x + r.w * fx, r.y + r.h * fy });
    }

    /// Row `row` (from 0) of the popup of menu level `level`.
    fn menuRow(d: *Demo, level: usize, row: usize) Id {
        var buf: [16]u8 = undefined;
        return d.find(std.fmt.bufPrint(&buf, "Menu{d}/r{d}", .{ level, row + 1 }) catch unreachable);
    }

    fn centreOf(d: *Demo, id: Id) ![2]f32 {
        const r = (try d.screen.read(id)).rect;
        return ui.layout.canvasToDevice(&d.screen.runtime, .{ r.x + r.w / 2, r.y + r.h / 2 });
    }

    fn clickNode(d: *Demo, path: []const u8) !void {
        const c = try d.centre(path);
        try d.click(c[0], c[1]);
    }

    /// Sets the screen's view for a drawable of `pixels` (the demo renders the same canvas at 1x and 2x).
    fn setPixels(d: *Demo, pixels: [2]f32) void {
        d.screen.view = ui.layout.defaultView(&d.screen.runtime, pixels);
    }

    const Stage = enum { main, menu, context, dropdown };

    /// Puts the demo in a state that shows a part of the skin; the stages run in order on one demo.
    fn showcase(d: *Demo, stage: Stage) !void {
        const c = &d.controls;
        switch (stage) {
            .main => {
                const row = c.rowNode(d.tree, 3).?;
                const at = try d.centreOf(row);
                try d.click(at[0], at[1]);
                const next = try d.centreOf(c.rowNode(d.tree, 5).?);
                try c.hover(next[0], next[1]);
                try d.clickNode(p_right ++ "/Locked");
                try d.clickNode(p_right ++ "/ModeB");
                const scale = try d.pointAt(p_right ++ "/Scale/Track", 0.7, 0.5);
                try d.click(scale[0], scale[1]);
                const px = try d.centre(p_right ++ "/PosX");
                try d.down(px[0], px[1]);
                try d.move(px[0] + 60, px[1]);
                try d.up(px[0] + 60, px[1]);
                const hue = try d.pointAt(p_right ++ "/Colour/Hue", 0.1, 0.5);
                try d.down(hue[0], hue[1]);
                try d.up(hue[0], hue[1]);
                const sv = try d.pointAt(p_right ++ "/Colour/Sv", 0.8, 0.25);
                try d.down(sv[0], sv[1]);
                try d.move(sv[0] - 12, sv[1] + 6);
                try d.up(sv[0] - 12, sv[1] + 6);
                const alpha = try d.pointAt(p_right ++ "/Colour/Alpha", 0.9, 0.5);
                try d.click(alpha[0], alpha[1]);
                try d.clickNode(p_right ++ "/NameField");
                d.name.setValue("");
                d.name.insertText("Hero_01");
                try d.handleEvents();
                try d.clickNode(p_right ++ "/Colour/Hex");
                try d.step(0.1);
                try c.blur();
                try c.setEnabled(d.find(p_right ++ "/Reset"), false);
                _ = try c.focus(d.find(p_right ++ "/Visible"));
                const apply = try d.centre(p_right ++ "/Apply");
                try d.hover(apply[0], apply[1]);
                try d.step(0.7);
            },
            .menu => {
                try c.blur();
                try d.clickNode("MenuBar/item1");
                const recent = try d.centreOf(d.menuRow(0, 2));
                try d.hover(recent[0], recent[1]);
                try d.step(0.5);
                const sub = try d.centreOf(d.menuRow(1, 1));
                try d.hover(sub[0], sub[1]);
            },
            .context => {
                try c.closeMenu();
                const at = try d.pointAt(p_canvas, 0.55, 0.4);
                try d.secondary(at[0], at[1]);
                const row = try d.centreOf(d.menuRow(0, 1));
                try d.hover(row[0], row[1]);
            },
            .dropdown => {
                try c.closeMenu();
                try d.clickNode(p_right ++ "/Layer");
                const row = try d.centreOf(c.rowNode(d.find("DropPop/List"), 2).?);
                try d.hover(row[0], row[1]);
                try d.step(0.1);
            },
        }
        try d.handleEvents();
    }
};

/// The drawer's texture table: the white square and the icon atlas by name, the picker's gradients from their ramps.
const Gfx = struct {
    a: std.mem.Allocator,
    textures: []?gpu.Texture,
    layer: [1]gpu.Layer = undefined,
    revision: u64 = 0,

    fn init(a: std.mem.Allocator, drawer: *gpu.Drawer, demo: *Demo) !Gfx {
        const textures = try a.alloc(?gpu.Texture, demo.screen.runtime.textureTableLen());
        @memset(textures, null);
        var g: Gfx = .{ .a = a, .textures = textures };
        errdefer g.deinit(drawer);
        for (std.enums.values(kit.color.Ramp)) |ramp| {
            const size = kit.color.rampSize(ramp);
            var pixels: [256 * 4]u8 = undefined;
            kit.color.rampPixels(ramp, &pixels);
            g.textures[demo.ramps.get(ramp)] = try drawer.loadRgba(&pixels, size[0], size[1], size[0] * 4);
        }
        return g;
    }

    fn deinit(g: *Gfx, drawer: *gpu.Drawer) void {
        for (g.textures) |maybe| if (maybe) |texture| drawer.releaseTexture(texture);
        g.a.free(g.textures);
    }

    fn frame(g: *Gfx, drawer: *gpu.Drawer, demo: *Demo) !gpu.Frame {
        const display = try demo.screen.collectPaint(true);
        if (display.changed) g.revision +%= 1;
        var patched = display.patched;
        const baked = demo.screen.runtime.model.textures;
        for (display.list.commands) |cmd| {
            const id = switch (cmd) {
                .quad => |q| q.texture,
                .nine_slice => |q| q.texture,
                else => continue,
            };
            if (id >= g.textures.len) return error.BadTextureId;
            if (g.textures[id] != null) continue;
            if (id >= baked.len) return error.MissingRamp;
            const png = if (std.mem.eql(u8, baked[id].path, "icons.png")) icons_png else white_png;
            g.textures[id] = try drawer.loadImage(png, .{});
            g.revision +%= 1;
            patched = null;
        }
        g.layer[0] = .{ .ui = .{
            .commands = display.list.commands,
            .paint_table = display.list.paint_table,
            .mask_table = display.list.mask_table,
            .textures = g.textures,
            .canvas_scale = display.canvas_scale,
            .revision = g.revision,
            .patched = patched,
        } };
        return .{ .layers = &g.layer, .text = .capture(demo.engine.apiEngine()), .clear = bg };
    }
};

fn initOffscreen() !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
}

fn stagePath(arena: std.mem.Allocator, path: []const u8, suffix: []const u8) ![]const u8 {
    if (suffix.len == 0) return path;
    const stem = if (std.mem.endsWith(u8, path, ".png")) path[0 .. path.len - 4] else path;
    return std.fmt.allocPrint(arena, "{s}-{s}.png", .{ stem, suffix });
}

fn runShot(init: std.process.Init, path: []const u8, mode: Mode) !void {
    try initOffscreen();
    defer sdl.SDL_Quit();
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(init.gpa, device, .{});
    defer drawer.deinit();
    for ([_]struct { f32, []const u8 }{ .{ 1, "" }, .{ 2, "2x" } }) |scale| {
        const pixels: [2]f32 = .{ canvas[0] * scale[0], canvas[1] * scale[0] };
        var target = try gpu.Offscreen.init(device, @intFromFloat(pixels[0]), @intFromFloat(pixels[1]));
        defer target.deinit();
        const demo = try Demo.create(init.gpa, init.io, .mouse, mode);
        defer demo.destroy();
        demo.setPixels(pixels);
        var gfx = try Gfx.init(init.gpa, &drawer, demo);
        defer gfx.deinit(&drawer);
        const stages = [_]struct { Demo.Stage, []const u8 }{ .{ .main, "" }, .{ .menu, "menu" }, .{ .context, "context" }, .{ .dropdown, "dropdown" } };
        for (stages) |stage| {
            try demo.showcase(stage[0]);
            const suffix = if (scale[1].len == 0) stage[1] else if (stage[1].len == 0) scale[1] else try std.fmt.allocPrint(init.arena.allocator(), "{s}-{s}", .{ stage[1], scale[1] });
            const display = try gfx.frame(&drawer, demo);
            const stats = try drawer.render(target, display);
            try drawer.wait();
            const out = try stagePath(init.arena.allocator(), path, suffix);
            if (std.fs.path.dirname(out)) |dir| if (dir.len != 0) try std.Io.Dir.cwd().createDirPath(init.io, dir);
            const path_z = try init.arena.allocator().allocSentinel(u8, out.len, 0);
            @memcpy(path_z, out);
            try target.writePng(init.gpa, path_z);
            std.debug.print("editkit-demo: {d} commands, {d} draws on {s}, wrote {s}\n", .{ display.layers[0].ui.commands.len, stats.draws, device.name(), out });
        }
    }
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
            std.debug.print("editkit-demo check FAILED: " ++ fmt ++ "\n", args);
        }
    }

    fn status(c: *Check) []const u8 {
        return c.demo.screen.runtime.readNode(c.demo.status).?.p.text.?.str.literal;
    }

    fn expectStatus(c: *Check, want: []const u8) void {
        c.expect(std.mem.eql(u8, c.status(), want), "status \"{s}\", wanted \"{s}\"", .{ c.status(), want });
    }

    fn rect(c: *Check, path: []const u8) !ui.draw.Rect {
        return (try c.demo.screen.read(c.demo.find(path))).rect;
    }

    fn near(c: *Check, want: f32, got: f32, what: []const u8) void {
        c.expect(@abs(want - got) < 0.51, "{s} is {d}, wanted {d}", .{ what, got, want });
    }

    fn open(c: *Check, popup: []const u8) bool {
        return c.demo.controls.isPopupOpen(c.demo.find(popup));
    }

    fn label(c: *Check, path: []const u8) []const u8 {
        return c.demo.screen.runtime.readNode(c.demo.find(path)).?.p.text.?.str.literal;
    }

    fn menus(c: *Check) !void {
        const d = c.demo;
        const ctl = &d.controls;
        c.expect(ctl.kindOf(d.find("MenuBar")) == .menu_bar and ctl.kindOf(d.find(p_main)) == .splitter and ctl.kindOf(d.picker) == .color_picker, "kinds bound from the skin's behaviors", .{});
        c.expect(std.mem.eql(u8, c.label("MenuBar/item2/Label"), "Edit"), "the bar shows the menus' labels", .{});

        // Click File; the rows show the items, the shortcut texts come from the table; hover Edit switches the menu.
        try d.clickNode("MenuBar/item1");
        c.expect(ctl.isMenuOpen() and c.open("Menu0"), "a click on File opens its menu", .{});
        c.expect(std.mem.eql(u8, c.label("Menu0/r1/Label"), "New Scene") and std.mem.eql(u8, c.label("Menu0/r1/Shortcut"), "Ctrl+N"), "New Scene and its shortcut text", .{});
        c.expect(std.mem.eql(u8, c.label("Menu0/r8/Shortcut"), "Ctrl+Q"), "Quit shows Ctrl+Q", .{});
        const edit = try d.centre("MenuBar/item2");
        try d.hover(edit[0], edit[1]);
        c.expect(std.mem.eql(u8, c.label("Menu0/r1/Label"), "Undo"), "hovering Edit switches to the Edit menu", .{});
        const file = try d.centre("MenuBar/item1");
        try d.hover(file[0], file[1]);
        // The submenu opens after the delay and the third level to the left when the right has no room.
        const recent = try d.centreOf(d.menuRow(0, 2));
        try d.hover(recent[0], recent[1]);
        try d.step(0.1);
        c.expect(!c.open("Menu1"), "a submenu waits for its delay", .{});
        try d.step(0.4);
        c.expect(c.open("Menu1") and std.mem.eql(u8, c.label("Menu1/r1/Label"), "scene_a.ui"), "Open Recent opens its submenu", .{});
        // Escape closes one level, the bar then keeps the keyboard.
        try d.key(.escape, .{});
        c.expect(!c.open("Menu1") and c.open("Menu0"), "Escape closes the submenu only", .{});
        try d.key(.escape, .{});
        c.expect(!ctl.isMenuOpen(), "a second Escape closes the menu", .{});
        try d.key(.escape, .{});

        // Keyboard: F10, Down opens the focused menu, Down skips separators and disabled items, Right enters a submenu, Enter chooses.
        try d.key(.f10, .{});
        try d.key(.down, .{});
        try d.key(.down, .{});
        try d.key(.down, .{});
        try d.key(.right, .{});
        c.expect(c.open("Menu1"), "Right opens a submenu from the keyboard", .{});
        try d.key(.down, .{});
        try d.key(.enter, .{});
        c.expect(!ctl.isMenuOpen(), "Enter chooses and closes", .{});
        c.expectStatus("menu: recent_b");

        // A shortcut runs the item like the menu does; a check item toggles.
        c.expect(try d.shortcut(.{ .char = 's' }, .{ .ctrl = true }), "Ctrl+S is bound", .{});
        c.expectStatus("menu: save");
        c.expect(!try d.shortcut(.{ .char = 'j' }, .{ .ctrl = true }), "an unbound key is not taken", .{});
        try d.clickNode("MenuBar/item3");
        const grid = try d.centreOf(d.menuRow(0, 0));
        try d.click(grid[0], grid[1]);
        c.expectStatus("menu: grid (off)");
        c.expect(!d.menu.view[0].checked, "the check mark of Grid is off", .{});
        try d.key(.alt, .{});
        c.expect(try ctl.menuChar('e'), "a mnemonic opens the Edit menu from the bar", .{});
        c.expect(std.mem.eql(u8, c.label("Menu0/r1/Label"), "Undo"), "E opened Edit", .{});
        try d.key(.escape, .{});
        try d.key(.escape, .{});

        // The context menu: a right click in the canvas, nothing elsewhere.
        const at = try d.pointAt(p_canvas, 0.5, 0.5);
        try d.secondary(at[0], at[1]);
        c.expect(ctl.isMenuOpen() and std.mem.eql(u8, c.label("Menu0/r1/Label"), "Add Node"), "a right click in the canvas opens the context menu", .{});
        const pos = try c.rect("Menu0");
        const want = ui.layout.deviceToCanvas(&d.screen.runtime, at);
        c.near(want[0], pos.x, "context menu x");
        c.near(want[1], pos.y, "context menu y");
        try d.clickNode("Menu0/r3");
        c.expectStatus("menu: delete");
        const outside = try d.centre(p_right ++ "/Apply");
        try d.secondary(outside[0], outside[1]);
        c.expect(!ctl.isMenuOpen(), "a right click outside the canvas opens nothing", .{});
    }

    fn splitters(c: *Check) !void {
        const d = c.demo;
        const ctl = &d.controls;
        c.near(240, (try c.rect(p_left)).w, "left panel width");
        c.near(260, (try c.rect(p_right)).w, "right panel width");
        c.near(190, (try c.rect(p_bottom)).h, "bottom panel height");

        // Drag the left divider: it follows the pointer, stops at the minimum sizes, the centre follows.
        const left_bar = try d.centre(p_main ++ "/Divider");
        try ctl.hover(left_bar[0], left_bar[1]);
        c.expect(ctl.cursorHint() == .resize_ew, "the vertical divider asks for resize_ew", .{});
        try d.down(left_bar[0], left_bar[1]);
        try d.move(left_bar[0] + 100, left_bar[1]);
        c.near(340, (try c.rect(p_left)).w, "left panel after a drag of 100");
        c.near(260, (try c.rect(p_right)).w, "the right panel kept its width");
        try d.move(left_bar[0] - 500, left_bar[1]);
        c.near(150, (try c.rect(p_left)).w, "the left panel stops at its minimum");
        try d.move(left_bar[0] + 2000, left_bar[1]);
        c.near(1280 - 5 - 520, (try c.rect(p_left)).w, "the rest stops at its minimum");
        try d.up(left_bar[0] + 2000, left_bar[1]);
        // Back to 240, then the nested dividers.
        const again = try d.centre(p_main ++ "/Divider");
        try d.down(again[0], again[1]);
        try d.move(242.5, again[1]);
        try d.up(242.5, again[1]);
        c.near(240, (try c.rect(p_left)).w, "the left panel back at 240");
        const right_bar = try d.centre(p_rest ++ "/Divider");
        try d.down(right_bar[0], right_bar[1]);
        try d.move(right_bar[0] - 60, right_bar[1]);
        try d.up(right_bar[0] - 60, right_bar[1]);
        c.near(320, (try c.rect(p_right)).w, "the right panel grew by 60");
        const low_bar = try d.centre(p_mid ++ "/Divider");
        try ctl.hover(low_bar[0], low_bar[1]);
        c.expect(ctl.cursorHint() == .resize_ns, "the horizontal divider asks for resize_ns", .{});
        try d.down(low_bar[0], low_bar[1]);
        try d.move(low_bar[0], low_bar[1] - 70);
        try d.up(low_bar[0], low_bar[1] - 70);
        c.near(260, (try c.rect(p_bottom)).h, "the bottom panel grew by 70");
        c.expect(@abs((try c.rect(p_canvas)).w - (try c.rect(p_mid)).w) < 0.5, "the canvas fills the middle's width", .{});
        // A focused divider takes arrows, a double click collapses its first pane.
        try d.key(.up, .{});
        c.near(276, (try c.rect(p_bottom)).h, "an arrow key moved the divider by 16");
        try d.step(1);
        const bar = try d.centre(p_main ++ "/Divider");
        try d.click(bar[0], bar[1]);
        try d.step(0.1);
        try d.click(bar[0], bar[1]);
        c.expect(ctl.splitterCollapsed(d.find(p_main)) == .first, "a double click collapses the left panel", .{});
        c.expect((try c.rect(p_canvas)).x < 10, "the canvas takes the room", .{});
        try d.step(1);
        const collapsed = try d.centre(p_main ++ "/Divider");
        try d.click(collapsed[0], collapsed[1]);
        try d.step(0.1);
        try d.click(collapsed[0], collapsed[1]);
        c.expect(ctl.splitterCollapsed(d.find(p_main)) == .none, "and brings it back", .{});
        c.near(240, (try c.rect(p_left)).w, "the left panel is back at 240");
    }

    fn picker(c: *Check) !void {
        const d = c.demo;
        const ctl = &d.controls;
        const pk = d.picker;
        try ctl.setColor(pk, .{ 255, 0, 0, 255 });
        try d.handleEvents();
        const sv = try d.pointAt(p_right ++ "/Colour/Sv", 0.5, 0.5);
        try d.down(sv[0], sv[1]);
        c.expect(std.mem.eql(u8, &ctl.colorOf(pk).?, &[4]u8{ 128, 64, 64, 255 }), "a press in the square sets saturation and value", .{});
        const far = try d.pointAt(p_right ++ "/Colour/Sv", 1.4, -0.3);
        try d.move(far[0], far[1]);
        c.expect(std.mem.eql(u8, &ctl.colorOf(pk).?, &[4]u8{ 255, 0, 0, 255 }), "a drag outside clamps to the corner", .{});
        try d.up(far[0], far[1]);
        const hue = try d.pointAt(p_right ++ "/Colour/Hue", 0.5, 0.5);
        try d.down(hue[0], hue[1]);
        try d.up(hue[0], hue[1]);
        c.expect(std.mem.eql(u8, &ctl.colorOf(pk).?, &[4]u8{ 0, 255, 255, 255 }), "the hue strip's middle is cyan", .{});
        c.expectStatus("colour #00FFFF");
        const alpha = try d.pointAt(p_right ++ "/Colour/Alpha", 0.25, 0.5);
        try d.click(alpha[0], alpha[1]);
        c.expect(ctl.colorOf(pk).?[3] == 64, "the alpha strip sets alpha", .{});
        // The hex field: type a colour, Enter.
        try d.clickNode(p_right ++ "/Colour/Hex");
        c.expect(d.hex.isFocused(), "a click focuses the hex field", .{});
        d.hex.setValue("");
        try d.text("#336699");
        try d.key(.enter, .{});
        c.expect(std.mem.eql(u8, &ctl.colorOf(pk).?, &[4]u8{ 0x33, 0x66, 0x99, 255 }), "an entered hex colour is taken", .{});
        c.expect(!d.hex.isFocused() and std.mem.eql(u8, d.hex.value(), "#336699"), "the hex field shows the colour again", .{});
        try d.clickNode(p_right ++ "/Colour/Hex");
        d.hex.setValue("zz");
        try d.key(.enter, .{});
        c.expect(std.mem.startsWith(u8, c.status(), "not a colour"), "a bad hex entry is refused", .{});
        // A number field, a palette swatch.
        try ctl.setValue(d.find(p_right ++ "/Colour/R"), 10);
        c.expect(ctl.colorOf(pk).?[0] == 10, "the R field sets the red channel", .{});
        try d.clickNode(p_right ++ "/Colour/Palette/p2");
        c.expect(std.mem.eql(u8, &ctl.colorOf(pk).?, &swatches[1]), "a palette click takes its colour", .{});
        try d.step(0.1);
        c.expect(std.mem.eql(u8, d.hex.value(), "#D9534F"), "and the hex field follows", .{});
    }

    fn script(c: *Check) !void {
        try c.menus();
        try c.splitters();
        try c.picker();
    }

    /// Input that exercises every path the demo has, for the allocation count.
    fn churn(c: *Check) !void {
        const d = c.demo;
        const ctl = &d.controls;
        try d.clickNode("MenuBar/item1");
        const recent = try d.centreOf(d.menuRow(0, 2));
        try d.hover(recent[0], recent[1]);
        try d.step(0.5);
        const edit = try d.centre("MenuBar/item2");
        try d.hover(edit[0], edit[1]);
        try d.key(.down, .{});
        try d.key(.right, .{});
        try d.key(.escape, .{});
        try d.key(.escape, .{});
        try d.key(.escape, .{});
        _ = try d.shortcut(.{ .char = 'n' }, .{ .ctrl = true });
        const at = try d.pointAt(p_canvas, 0.5, 0.5);
        try d.secondary(at[0], at[1]);
        try d.clickNode("Menu0/r2");
        const bar = try d.centre(p_main ++ "/Divider");
        try d.down(bar[0], bar[1]);
        try d.move(bar[0] + 30, bar[1]);
        try d.move(bar[0], bar[1]);
        try d.up(bar[0], bar[1]);
        try d.key(.right, .{});
        try d.key(.left, .{});
        const low = try d.centre(p_mid ++ "/Divider");
        try d.down(low[0], low[1]);
        try d.move(low[0], low[1] - 20);
        try d.move(low[0], low[1]);
        try d.up(low[0], low[1]);
        const sv = try d.pointAt(p_right ++ "/Colour/Sv", 0.3, 0.6);
        try d.down(sv[0], sv[1]);
        try d.move(sv[0] + 20, sv[1] - 10);
        try d.up(sv[0] + 20, sv[1] - 10);
        const hue = try d.pointAt(p_right ++ "/Colour/Hue", 0.7, 0.5);
        try d.click(hue[0], hue[1]);
        try ctl.setValue(d.find(p_right ++ "/Colour/G"), 77);
        try d.clickNode(p_right ++ "/Colour/Hex");
        d.hex.setValue("#102030");
        try d.key(.enter, .{});
        try d.clickNode(p_right ++ "/Colour/Palette/p3");
        const list = try d.centre(p_left ++ "/Tree");
        try d.wheel(list[0], list[1], 0, -3);
        try d.wheel(list[0], list[1], 0, 3);
        const row = try d.centreOf(ctl.rowNode(d.tree, 2) orelse return);
        try d.click(row[0], row[1]);
        const log = try d.centre(p_bottom ++ "/Log");
        try d.wheel(log[0], log[1], 0, -2);
        try d.clickNode(p_right ++ "/Layer");
        try d.key(.down, .{});
        try d.key(.enter, .{});
        try d.step(0.1);
    }
};

fn runCheck(init: std.process.Init, mode: Mode) !void {
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const demo = try Demo.create(counter.allocator(), init.io, .mouse, mode);
    defer demo.destroy();
    var check: Check = .{ .demo = demo };
    try check.script();
    // Warm-up rounds, then one counted: input, drags, menus and keys allocate nothing. The text engine keeps growing its
    // retained shaping slots until it has seen every string and pane width the churn produces (three rounds here).
    for (0..4) |_| try check.churn();
    demo.controls.clearEvents();
    const bytes = counter.allocated_bytes;
    const calls = counter.alloc_index;
    try check.churn();
    const allocated = counter.allocated_bytes - bytes;
    const alloc_calls = counter.alloc_index - calls;
    check.expect(allocated == 0 and alloc_calls == 0, "input allocated {d} bytes in {d} calls", .{ allocated, alloc_calls });
    check.expect(demo.controls.dropped == 0, "{d} events dropped", .{demo.controls.dropped});
    std.debug.print("editkit-demo check: {d} checks passed, {d} failed, {d} events, input allocation {d} bytes in {d} calls\n", .{ check.passed, check.failed, demo.events, allocated, alloc_calls });
    if (check.failed != 0) return error.CheckFailed;
}

// ── window ───────────────────────────────────────────────────────────────────────────────────

var window_io: std.Io = undefined;
var window_mode: Mode = .sdf;

const Window = struct {
    pub const config: host.app.Config = .{ .title = "GabKit editkit", .width = 1280, .height = 720, .hover_and_wheel = true, .secondary_button = true, .alt_tap = true };
    const a = std.heap.c_allocator;

    drawer: gpu.Drawer,
    demo: *Demo,
    gfx: Gfx,
    text_target: ?*kit.TextInput = null,
    text_area: ?[4]f32 = null,

    pub fn init(w: *Window, ctx: *host.app.Context, _: [][*c]u8) !void {
        w.drawer = try gpu.Drawer.init(a, ctx.device, .{});
        errdefer w.drawer.deinit();
        w.demo = try Demo.create(a, window_io, .mouse, window_mode);
        errdefer w.demo.destroy();
        w.demo.screen.view = ctx.metrics.apply(&w.demo.screen.runtime);
        w.gfx = try Gfx.init(a, &w.drawer, w.demo);
        try ctx.agent.addScreen(null, &w.demo.screen);
    }

    fn view(w: *Window, ctx: *host.app.Context) void {
        w.demo.screen.view = ctx.metrics.apply(&w.demo.screen.runtime);
    }

    fn cursorAt(w: *Window, ctx: *host.app.Context, p: host.input.Vec2) !void {
        _ = p;
        if (w.demo.controls.cursorHint()) |hint| return ctx.setCursor(switch (hint) {
            .resize_ew => .resize_ew,
            .resize_ns => .resize_ns,
        });
        ctx.setCursor(.arrow);
    }

    pub fn event(w: *Window, ctx: *host.app.Context, e: host.app.Event) !void {
        const d = w.demo;
        w.view(ctx);
        const held = sdl.SDL_GetModState();
        d.controls.setPointerMods(.{ .shift = held & sdl.SDL_KMOD_SHIFT != 0, .ctrl = held & sdl.SDL_KMOD_CTRL != 0 });
        switch (e) {
            .back => ctx.stop = true,
            .pointer_down => |p| try d.down(p.x, p.y),
            .pointer_move => |s| {
                try d.move(s.position.x, s.position.y);
                try w.cursorAt(ctx, s.position);
            },
            .pointer_up => |s| {
                try d.up(s.position.x, s.position.y);
                try w.cursorAt(ctx, s.position);
            },
            .pointer_cancel => try d.cancel(),
            .secondary_down => |p| try d.secondary(p.x, p.y),
            // Alt pressed and released alone: the host tracks it (`Config.alt_tap`).
            .alt_tap => try d.key(.alt, .{}),
            .hover => |p| {
                try d.hover(p.x, p.y);
                try w.cursorAt(ctx, p);
            },
            .hover_leave => {
                try d.controls.hoverLeave();
                ctx.setCursor(.arrow);
            },
            .wheel => |m| try d.wheel(m.position.x, m.position.y, m.dx, m.dy),
            .text => |bytes| try d.text(bytes),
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
                    // The text input has no clipboard: the keys run the Edit menu's items.
                    .copy, .paste, .cut => {
                        const letter: u8 = switch (k.key) {
                            .copy => 'c',
                            .paste => 'v',
                            else => 'x',
                        };
                        _ = try d.shortcut(.{ .char = letter }, .{ .ctrl = true });
                        return;
                    },
                };
                try d.key(mapped, .{ .shift = k.shift, .ctrl = k.ctrl });
            },
            .sdl => |raw| try w.rawKey(raw),
            else => {},
        }
        if (d.quit) ctx.stop = true;
        try w.syncText(ctx);
    }

    /// Keys the host leaves raw: navigation, F10 for the menus, and Ctrl combinations for the shortcut table (a lone Alt
    /// arrives as `.alt_tap`).
    fn rawKey(w: *Window, raw: *const sdl.SDL_Event) !void {
        const d = w.demo;
        const is_alt = raw.key.key == sdl.SDLK_LALT or raw.key.key == sdl.SDLK_RALT;
        if (raw.type != sdl.SDL_EVENT_KEY_DOWN) return;
        const mods: kit.Mods = .{
            .shift = raw.key.mod & sdl.SDL_KMOD_SHIFT != 0,
            .ctrl = raw.key.mod & sdl.SDL_KMOD_CTRL != 0,
            .alt = raw.key.mod & sdl.SDL_KMOD_ALT != 0 and !is_alt,
        };
        const sym = raw.key.key;
        if ((mods.ctrl or mods.alt) and sym < 128 and std.ascii.isAlphanumeric(@intCast(sym))) {
            if (try d.shortcut(.{ .char = std.ascii.toLower(@intCast(sym)) }, mods)) return;
        }
        const mapped: ?kit.Key = switch (sym) {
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
            sdl.SDLK_F10 => .f10,
            else => null,
        };
        if (mapped) |k| try d.key(k, mods);
    }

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
    const mode: Mode = if (opts.bitmap) .bitmap else .sdf;
    if (opts.check) return runCheck(init, mode) catch |err| {
        std.debug.print("editkit-demo check: {s}\n", .{@errorName(err)});
        return err;
    };
    if (opts.shot) |path| return runShot(init, path, mode);
    window_io = init.io;
    window_mode = mode;
    const argv = try arena.allocSentinel([*c]u8, args.len, null);
    for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    const rc = host.app.Callbacks(Window).run(@intCast(argv.len), argv.ptr);
    if (rc != 0) return error.WindowFailed;
}
