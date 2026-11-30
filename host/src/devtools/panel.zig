//! The dev tools shell: a menu bar, a toolbar, a dock of tabs (Tunables, Profiler, World), a status bar and the console
//! drawer. GabKit UI draws all of it into one window-sized transparent offscreen that the host composites over the game.
//! Its text atlas and target are independent of the game's drawer. `ui/DevShell.ui.zon` holds the nodes; this file places
//! them from the saved layout and the window size, and routes input.
const std = @import("std");
const host = @import("../../root.zig");
const kit = @import("gk_ui_controls");
const tune = @import("tune.zig");
const ProfileTab = @import("profile_panel.zig").Tab;
const console = @import("console.zig");
const overrides = @import("overrides.zig");
const logs = @import("log.zig");
const dock_layout = @import("dock_layout.zig");
const ConsoleDrawer = @import("console_drawer.zig");
const dev_module = @import("dev.zig");
const Dev = dev_module.Dev;
const ui = host.ui;
const gpu = host.gpu;
const sdl = host.sdl;
const Id = ui.host.Id;
const Rect = ui.draw.Rect;
const Context = host.app.Context;
const Prop = kit.props.Prop;
const Value = kit.props.Value;
const Tab = dock_layout.Tab;

const max_text = console.line_bytes;
const menu_height = 24;
const toolbar_height = 28;
const status_height = 22;
const top_height = menu_height + toolbar_height;
const tab_height = 24;
const tab_width = 92;
const pad = 6;
const grip_size = 6;
const slide_seconds = 0.14;
const status_interval = 0.25;
const drag_slop = 5;
/// More rows than the window ever shows keep the property grid's pool large enough to resize into.
const grid_viewport = 1100;
const transparent: ui.draw.Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
const speeds = [_]f32{ 0.25, 0.5, 1, 2, 4, 8 };
const quality_items = [_][]const u8{ "Auto", "Low", "Medium", "High" };
comptime {
    std.debug.assert(quality_items.len == dev_module.quality_levels);
}

const Edit = struct { row: usize, component: ?u32 };
const Entry = struct {
    row: usize,
    section: bool,
    label: [128]u8 = undefined,
};

const RowDisplay = struct {
    tip: [128]u8 = undefined,
    number_labels: [4][64]u8 = undefined,
    collapsed: bool = false,
    shown: tune.Value = undefined,
    changed: bool = false,
    prop: ?u32 = null,
    group: usize = undefined,
    reset_group: usize = undefined,
    parent_group: ?usize = null,
    section: ?u32 = null,
    changed_leaves: usize = 0,
};

const Cmd = enum(u32) {
    save = 1,
    reset_all,
    close_tools,
    show_tunables,
    show_profiler,
    show_world,
    dock_visible,
    dock_left,
    console,
    pause,
    step,
    speed,
    capture,
    clear_log,
    hotkeys,
};

fn item(cmd: Cmd, label: []const u8, shortcut: []const u8) kit.menus.Item {
    return .{ .id = @intFromEnum(cmd), .label = label, .shortcut = shortcut };
}

fn check(cmd: Cmd, label: []const u8, shortcut: []const u8) kit.menus.Item {
    return .{ .kind = .check, .id = @intFromEnum(cmd), .label = label, .shortcut = shortcut };
}

fn radio(cmd: Cmd, label: []const u8) kit.menus.Item {
    return .{ .kind = .radio, .id = @intFromEnum(cmd), .label = label };
}

/// The menus' content. Controls reads it when a popup opens and toggles the marks of check and radio items in it.
const MenuData = struct {
    file: [4]kit.menus.Item = undefined,
    view: [7]kit.menus.Item = undefined,
    tools: [6]kit.menus.Item = undefined,
    help: [1]kit.menus.Item = undefined,
    menus: [4]kit.menus.Menu = undefined,

    fn init(m: *MenuData) void {
        const sep: kit.menus.Item = .{ .kind = .separator };
        m.file = .{ item(.save, "Save overrides", "Ctrl+S"), item(.reset_all, "Reset all tunables", ""), sep, item(.close_tools, "Close dev tools", "F1") };
        m.view = .{
            radio(.show_tunables, "Tunables"),
            radio(.show_profiler, "Profiler"),
            radio(.show_world, "World"),
            sep,
            check(.dock_visible, "Show dock", ""),
            check(.dock_left, "Dock on the left", ""),
            check(.console, "Console", "`"),
        };
        m.tools = .{
            item(.pause, "Pause or resume", ""),
            item(.step, "Step one frame", ""),
            item(.speed, "Next speed", ""),
            sep,
            item(.capture, "Capture profile", ""),
            item(.clear_log, "Clear console log", ""),
        };
        m.help = .{item(.hotkeys, "Hotkeys", "")};
        m.menus = .{
            .{ .label = "File", .items = &m.file },
            .{ .label = "View", .items = &m.view },
            .{ .label = "Tools", .items = &m.tools },
            .{ .label = "Help", .items = &m.help },
        };
    }
};

/// Where everything sits, from the window, the saved layout and the drawer's slide. Compared as a whole so the nodes are
/// only moved when something changed.
const Geometry = struct {
    w: f32 = 0,
    h: f32 = 0,
    shell: bool = false,
    dock: ?Rect = null,
    /// The whole drawer, which is partly below the window or the status bar while it slides.
    drawer: ?Rect = null,
    /// The part of the drawer that shows.
    drawer_visible: ?Rect = null,
    settled: bool = false,
    side: dock_layout.Side = .right,
    active: Tab = .tunables,
    order: [3]Tab = .{ .tunables, .profiler, .world },
};

const Grip = enum { dock, drawer };
const TabPress = struct { tab: Tab, x: f32 };

const Ids = struct {
    dock: Id,
    dock_edge: Id,
    dock_lit: Id,
    tabs: [3]Id,
    tab_side: Id,
    tab_close: Id,
    tunables: Id,
    profile: Id,
    world: Id,
    search_row: Id,
    save: Id,
    reset_all: Id,
    toolbar: Id,
    status: Id,
    menu_bar: Id,
    play: Id,
    play_icon: Id,
    step: Id,
    speed: Id,
    speed_label: Id,
    quality: Id,
    capture: Id,
    save_all: Id,
    console_button: Id,
    dock_button: Id,
    dock_button_icon: Id,
    build: Id,
    build_label: Id,
    fps: Id,
    frame: Id,
    cpu: Id,
    gpu: Id,
    alloc: Id,
    message: Id,
    drawer: Id,
    drawer_lit: Id,
    drawer_search: Id,
    drawer_clear: Id,
    drawer_close: Id,
    drawer_bar: Id,
    prompt: Id,
    drop_grid: Id,
    drop_category: Id,
    drop_quality: Id,
    edit: Id,
};

pub const Panel = struct {
    a: std.mem.Allocator,
    engine: host.text.Engine,
    project: ui.Project,
    screen: ui.Screen,
    controls: kit.Controls,
    target: gpu.Offscreen,
    drawer: gpu.Drawer,
    textures: []?gpu.Texture,
    sprite: [1]gpu.World = undefined,
    menu: MenuData = .{},
    ids: Ids,

    grid: Id,
    drop: Id,
    search_id: Id,
    edit_id: Id,
    prompt_id: Id,
    log_search_id: Id,
    prompt: kit.TextInput,
    log_view: ConsoleDrawer.Drawer,
    profile: ProfileTab = .{},
    graph_held: bool = false,
    search: kit.TextInput,
    edit: kit.TextInput,
    log_search: kit.TextInput,
    editing: ?Edit = null,
    text_owned: bool = false,
    text_previous: bool = false,
    text_edit_keys: bool = false,
    held: bool = false,
    mouse_position: ?host.input.Vec2 = null,
    props: []Prop,
    entries: []Entry,
    row_display: []RowDisplay,
    count: usize = 0,
    registered_count: usize = 0,
    dirty: bool = true,
    painted: bool = false,
    want_save: bool = false,

    geo: Geometry = .{},
    geo_valid: bool = false,
    drawer_t: f32 = 0,
    drawer_goal: bool = false,
    grip: ?Grip = null,
    grip_hover: ?Grip = null,
    tab_press: ?TabPress = null,
    tab_dragging: bool = false,
    status_clock: f32 = 0,
    status_frames: u32 = 0,
    status_pending: bool = true,
    build_shown: ?u32 = null,

    pub fn create(ctx: *Context, capacity: usize) !*Panel {
        const a = ctx.gpa;
        const p = try a.create(Panel);
        errdefer a.destroy(p);
        const props = try a.alloc(Prop, 2 * capacity);
        errdefer a.free(props);
        const entries = try a.alloc(Entry, props.len);
        errdefer a.free(entries);
        const row_display = try a.alloc(RowDisplay, capacity);
        errdefer a.free(row_display);
        @memset(row_display, .{});
        var project = try ui.Project.load(a, @embedFile("devtools.uib"));
        errdefer project.deinit();
        const width, const height = pixelSize(ctx);
        p.* = .{
            .a = a,
            .project = project,
            .props = props,
            .entries = entries,
            .row_display = row_display,
            .engine = try host.text.Engine.init(a, std.Io.Threaded.global_single_threaded.io(), .{}),
            .screen = undefined,
            .controls = undefined,
            .target = undefined,
            .drawer = undefined,
            .textures = &.{},
            .ids = undefined,
            .grid = undefined,
            .drop = undefined,
            .search_id = undefined,
            .edit_id = undefined,
            .search = undefined,
            .edit = undefined,
            .prompt_id = undefined,
            .log_search_id = undefined,
            .prompt = undefined,
            .log_search = undefined,
            .log_view = undefined,
        };
        errdefer p.engine.deinit();
        const canvas: [2]f32 = .{ @floatFromInt(width), @floatFromInt(height) };
        // Two small bitmap styles: 12 px for labels and 11 px for dense text, like an editor.
        const ui_style = try p.engine.addStyle(.{ .name = "ui", .fonts = host.text.bundled_fonts, .size = 12, .mode = .bitmap, .features = &.{"-kern"} });
        const small_style = try p.engine.addStyle(.{ .name = "small", .fonts = host.text.bundled_fonts, .size = 11, .mode = .bitmap, .features = &.{"-kern"} });
        try p.engine.reserveText(.{
            .max_text_bytes = max_text + 32,
            .max_glyphs = max_text + 32,
            .max_lines = 2,
            .max_objects = 0,
            .layouts = 2048,
            .atlas_entries = 1536,
        });
        // The UI and diagnostics primarily use ASCII, with a few punctuation glyphs in the skin.
        const warm_text = [_][]const u8{ " !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~", "— · …" };
        try p.engine.prewarm(ui_style, &warm_text);
        try p.engine.prewarm(small_style, &warm_text);
        p.screen = try project.create(a, "DevShell", .{ .pixels = canvas, .engine = p.engine.apiEngine() });
        errdefer p.screen.deinit();
        p.screen.setCanvas(canvas, canvas);
        try p.screen.reserveCommands(8192, max_text + 32);
        try p.bindIds();
        try p.screen.node(p.ids.message).reserveText(max_text, null);
        try p.screen.node(p.ids.build_label).reserveText(96, null);
        inline for (.{ "speed_label", "fps", "frame", "cpu", "gpu", "alloc" }) |name|
            try p.screen.node(@field(p.ids, name)).reserveText(48, null);

        if (host.profiler.enabled) {
            try p.profile.bind(&p.screen);
        } else {
            try p.screen.node(p.ids.tabs[@intFromEnum(Tab.profiler)]).set(.visible, false);
            try p.screen.node(p.ids.capture).set(.visible, false);
        }
        p.controls = try kit.Controls.init(a, &p.screen, .{ .device = .mouse, .auto_device = true });
        errdefer p.controls.deinit();
        try p.controls.setRows(p.grid, "DtPropRow", .{ .viewport = grid_viewport });
        try p.controls.setRows(p.screen.runtime.findFrom(p.ids.drop_grid, "List").?, "EkListRowPlain", .{ .viewport = 132, .label_bytes = 128 });
        try p.controls.setRows(p.screen.runtime.findFrom(p.ids.drop_category, "List").?, "EkListRowPlain", .{ .viewport = 156 });
        try p.controls.setRows(p.screen.runtime.findFrom(p.ids.drop_quality, "List").?, "EkListRowPlain", .{ .viewport = 90 });
        try p.controls.setTooltipNode(p.find("Tip"));
        // Reserve the visibility map once, including room for every registered leaf to start a group.
        @memset(p.props, .{ .name = "", .kind = .section, .collapsed = true });
        try p.controls.setProps(p.grid, p.props, p.drop);
        try p.controls.setProps(p.grid, p.props[0..0], p.drop);
        try p.controls.setNameWidth(p.grid, 132);
        p.search = try p.makeInput(p.search_id, 64);
        errdefer p.search.deinit();
        p.edit = try p.makeInput(p.edit_id, 128);
        errdefer p.edit.deinit();
        p.prompt = try p.makeInput(p.prompt_id, max_text);
        errdefer p.prompt.deinit();
        p.log_search = try p.makeInput(p.log_search_id, ConsoleDrawer.search_bytes);
        errdefer p.log_search.deinit();
        try p.log_view.bind(&p.screen, &p.controls);
        try p.setupChrome();
        // Selecting the dropdown's first entry queued an event; it is a default, not a choice.
        p.controls.clearEvents();
        // Hidden labels such as a row's reset button may shape for the first time well after opening.
        for (p.screen.runtime.nodes, 0..) |*node, i| {
            if (node.p.text != null and node.reserved_text == null)
                try p.screen.node(p.screen.runtime.publicId(@intCast(i))).reserveText(32, null);
        }

        p.target = try gpu.Offscreen.init(ctx.device, width, height);
        errdefer p.target.deinit();
        p.drawer = try gpu.Drawer.init(a, ctx.device, .{ .max_quads = 16384 });
        errdefer p.drawer.deinit();
        const baked = p.screen.runtime.model.textures;
        p.textures = try a.alloc(?gpu.Texture, baked.len);
        errdefer a.free(p.textures);
        @memset(p.textures, null);
        for (baked, p.textures) |entry, *slot| {
            const png = if (std.mem.eql(u8, entry.path, "icons.png")) @embedFile("devtools-icons.png") else @embedFile("devtools-white.png");
            slot.* = try p.drawer.loadImage(png, .{});
        }
        try p.drawer.warm(.{ .target = p.target, .textures = @intCast(@max(8, baked.len)) });
        return p;
    }

    pub fn destroy(p: *Panel) void {
        const a = p.a;
        p.drawer.deinit();
        p.target.deinit();
        p.log_search.deinit();
        p.prompt.deinit();
        p.edit.deinit();
        p.search.deinit();
        p.controls.deinit();
        p.screen.deinit();
        p.project.deinit();
        p.engine.deinit();
        a.free(p.textures);
        a.free(p.row_display);
        a.free(p.entries);
        a.free(p.props);
        a.destroy(p);
    }

    fn pixelSize(ctx: *const Context) struct { u32, u32 } {
        return .{ @intFromFloat(@max(64, ctx.metrics.pixels[0])), @intFromFloat(@max(64, ctx.metrics.pixels[1])) };
    }

    fn bindIds(p: *Panel) !void {
        p.ids = .{
            .dock = p.find("Dock"),
            .dock_edge = p.find("Dock/Edge"),
            .dock_lit = p.find("Dock/Lit"),
            .tabs = .{ p.find("Dock/Tabs/Tab0"), p.find("Dock/Tabs/Tab1"), p.find("Dock/Tabs/Tab2") },
            .tab_side = p.find("Dock/Tabs/Side"),
            .tab_close = p.find("Dock/Tabs/Close"),
            .tunables = p.find("Dock/Tunables"),
            .profile = p.find("Dock/Profile"),
            .world = p.find("Dock/World"),
            .search_row = p.find("Dock/Tunables/Search"),
            .save = p.find("Dock/Tunables/Save"),
            .reset_all = p.find("Dock/Tunables/ResetAll"),
            .toolbar = p.find("Toolbar"),
            .status = p.find("Status"),
            .menu_bar = p.find("MenuBar"),
            .play = p.find("Toolbar/Play"),
            .play_icon = p.find("Toolbar/Play/Icon"),
            .step = p.find("Toolbar/Step"),
            .speed = p.find("Toolbar/Speed"),
            .speed_label = p.find("Toolbar/Speed/Label"),
            .quality = p.find("Toolbar/Quality"),
            .capture = p.find("Toolbar/Capture"),
            .save_all = p.find("Toolbar/SaveAll"),
            .console_button = p.find("Toolbar/ConsoleBtn"),
            .dock_button = p.find("Toolbar/DockBtn"),
            .dock_button_icon = p.find("Toolbar/DockBtn/Icon"),
            .build = p.find("Toolbar/Build"),
            .build_label = p.find("Toolbar/Build/Label"),
            .fps = p.find("Status/Fps"),
            .frame = p.find("Status/Frame"),
            .cpu = p.find("Status/Cpu"),
            .gpu = p.find("Status/Gpu"),
            .alloc = p.find("Status/Alloc"),
            .message = p.find("Status/Message"),
            .drawer = p.find("Drawer"),
            .drawer_lit = p.find("Drawer/Lit"),
            .drawer_search = p.find("Drawer/Header/Search"),
            .drawer_clear = p.find("Drawer/Header/Clear"),
            .drawer_close = p.find("Drawer/Header/Close"),
            .drawer_bar = p.find("Drawer/Bar"),
            .prompt = p.find("Drawer/Bar/Prompt"),
            .drop_grid = p.find("DropGrid"),
            .drop_category = p.find("DropCat"),
            .drop_quality = p.find("DropQuality"),
            .edit = p.find("Edit"),
        };
        p.grid = p.find("Dock/Tunables/Grid");
        p.drop = p.ids.drop_grid;
        p.search_id = p.ids.search_row;
        p.edit_id = p.ids.edit;
        p.prompt_id = p.ids.prompt;
        p.log_search_id = p.ids.drawer_search;
    }

    /// Menus, dropdown items and tooltips.
    fn setupChrome(p: *Panel) !void {
        const c = &p.controls;
        p.menu.init();
        try c.setMenuPopups(&.{ p.find("Menu0"), p.find("Menu1"), p.find("Menu2") }, 64);
        try c.setMenuBar(p.ids.menu_bar, &p.menu.menus);
        try c.setDropdown(p.ids.quality, p.ids.drop_quality, &quality_items);
        try c.setDropdownSelected(p.ids.quality, 0);
        try c.setDropdown(p.log_view.category_id, p.ids.drop_category, &ConsoleDrawer.category_items);
        try c.setDropdownSelected(p.log_view.category_id, 0);
        const tips = [_]struct { Id, []const u8 }{
            .{ p.ids.play, "Pause or resume the game" },
            .{ p.ids.step, "Step one frame" },
            .{ p.ids.speed, "Game speed" },
            .{ p.ids.capture, "Capture 120 frames to the profile folder" },
            .{ p.ids.save_all, "Save overrides (Ctrl+S)" },
            .{ p.ids.console_button, "Console (`)" },
            .{ p.ids.dock_button, "Show or hide the dock" },
            .{ p.ids.tab_side, "Move the dock to the other side" },
            .{ p.ids.tab_close, "Hide the dock" },
            .{ p.ids.save, "Save overrides (Ctrl+S)" },
            .{ p.ids.reset_all, "Reset every tunable" },
            .{ p.ids.drawer_clear, "Clear the log" },
            .{ p.ids.drawer_close, "Close the console (`)" },
        };
        for (tips) |tip| c.setTooltip(tip[0], tip[1]);
        try p.screen.node(p.ids.dock_edge).set(.visible, true);
    }

    fn makeInput(p: *Panel, id: Id, capacity: usize) !kit.TextInput {
        const screen = &p.screen;
        return kit.TextInput.init(p.a, .{
            .screen = screen,
            .value = screen.runtime.findFrom(id, "Clip/Value").?,
            .caret = screen.runtime.findFrom(id, "Clip/Caret"),
            .selection = screen.runtime.findFrom(id, "Clip/Selection"),
            .placeholder = screen.runtime.findFrom(id, "Placeholder"),
            .capacity = capacity,
            .preedit_capacity = 32,
        });
    }

    fn find(p: *const Panel, path: []const u8) Id {
        return p.screen.runtime.find(path).?;
    }

    pub fn say(p: *Panel, line: []const u8) !void {
        var buffer: [max_text]u8 = undefined;
        try p.screen.node(p.ids.message).set(.text, .{ .literal = singleLine(&buffer, line) });
    }

    fn prefix(text: []const u8, limit: usize) []const u8 {
        if (text.len <= limit) return text;
        var n = limit;
        while (n > 0 and text[n] & 0xc0 == 0x80) n -= 1;
        return text[0..n];
    }

    fn singleLine(buffer: []u8, text: []const u8) []const u8 {
        const line = prefix(text, buffer.len);
        for (buffer[0..line.len], line) |*out, byte|
            out.* = if (byte == '\n' or byte == '\r') ' ' else byte;
        return buffer[0..line.len];
    }

    fn rebuild(p: *Panel, registry: *const tune.Registry) !void {
        const rows = registry.rows();
        const filter = std.mem.trim(u8, p.search.value(), " \t");
        const displays = p.row_display[0..rows.len];
        p.count = 0;
        for (rows, displays, 0..) |*row, *display, i| {
            const group = row.meta.group;
            display.group = for (rows[0..i], 0..) |*earlier, j| {
                if (std.mem.eql(u8, earlier.meta.group, group)) break j;
            } else i;
            display.reset_group = display.group;
            display.prop = null;
            display.section = null;
            display.changed_leaves = 0;
            display.shown = row.value();
            display.changed = row.changedValue(display.shown);
        }
        for (rows, displays, 0..) |*row, *display, i| {
            if (display.group != i) continue;
            const group = row.meta.group;
            display.parent_group = null;
            var parent_len: usize = 0;
            const section_index = p.count;
            p.count += 1;
            for (rows, displays, 0..) |*child, *child_display, j| {
                const other = child.meta.group;
                if (child_display.group == j and other.len > parent_len and tune.inGroup(group, other)) {
                    display.parent_group = j;
                    parent_len = other.len;
                }
                if (group.len > rows[child_display.reset_group].meta.group.len and tune.inGroup(child.meta.path, group))
                    child_display.reset_group = i;
                if (child_display.group != i) continue;
                if (filter.len != 0 and std.ascii.findIgnoreCase(child.meta.path, filter) == null and
                    std.ascii.findIgnoreCase(child.meta.doc, filter) == null) continue;
                p.addProp(child, j);
            }
            if (p.count == section_index + 1) {
                p.count = section_index;
                continue;
            }
            display.section = @intCast(section_index);
            p.entries[section_index] = .{ .row = i, .section = true };
            p.props[section_index] = .{
                .name = prefix(group, 128),
                .kind = .section,
                .collapsed = filter.len == 0 and display.collapsed,
            };
        }
        for (displays) |*display| {
            if (display.changed) _ = p.updateGroup(display.reset_group, true, false);
        }
        try p.controls.setProps(p.grid, p.props[0..p.count], p.drop);
        p.registered_count = rows.len;
        p.dirty = false;
    }

    fn updateValues(p: *Panel, registry: *const tune.Registry) void {
        var redraw = false;
        for (registry.rows(), p.row_display[0..registry.count]) |*row, *display| {
            const current = row.value();
            const changed = row.changedValue(current);
            const flag_changed = changed != display.changed;
            if (!flag_changed and tune.equal(display.shown, current)) continue;
            display.shown = current;
            display.changed = changed;
            if (flag_changed and p.updateGroup(display.reset_group, changed, true)) redraw = true;
            if (display.prop) |prop| {
                p.writePropValue(row, display, prop);
                if (p.controls.propRowNode(p.grid, prop) != null) redraw = true;
            }
        }
        if (redraw) p.controls.invalidateRows(p.grid);
    }

    fn updateGroup(p: *Panel, group: usize, changed: bool, check_visible: bool) bool {
        var redraw = false;
        var next: ?usize = group;
        while (next) |at| {
            const display = &p.row_display[at];
            next = display.parent_group;
            if (changed) display.changed_leaves += 1 else display.changed_leaves -= 1;
            const overridden = display.changed_leaves != 0;
            if (display.section) |index| {
                const prop = &p.props[index];
                if (prop.overridden != overridden) {
                    prop.overridden = overridden;
                    if (check_visible and p.controls.propRowNode(p.grid, index) != null) redraw = true;
                }
            }
        }
        return redraw;
    }

    fn addProp(p: *Panel, row: *const tune.Row, i: usize) void {
        const at = p.count;
        p.count += 1;
        p.entries[at] = .{ .row = i, .section = false };
        const display = &p.row_display[i];
        display.prop = @intCast(at);
        const meta = row.meta;
        p.props[at] = .{
            .name = undefined,
            .kind = switch (meta.kind) {
                .bool => .bool,
                .int => .int,
                .float => .float,
                .choice => .choice,
                .vec2 => .vec2,
                .vec3 => .vec3,
                .vec4 => .rect,
                .color => .color,
            },
            .items = meta.display_choices,
            .desc = singleLine(&display.tip, meta.doc),
            .min = bounded32(row.min),
            .max = bounded32(row.max),
            .step = bounded32(row.step),
            .decimals = if (row.step >= 1) 0 else @intFromFloat(std.math.clamp(@ceil(-@log10(row.step)), 1, 6)),
        };
        p.writePropValue(row, display, at);
    }

    fn writePropValue(p: *Panel, row: *const tune.Row, display: *RowDisplay, at: usize) void {
        const meta = row.meta;
        const prop = &p.props[at];
        prop.name = std.fmt.bufPrint(&p.entries[at].label, "{s}{s}{s}{s}", .{
            if (display.changed) "* " else "",
            prefix(meta.name, 94),
            if (meta.unit.len != 0) "  " else "",
            prefix(meta.unit, 24),
        }) catch unreachable;
        prop.overridden = display.changed;
        prop.value = showValue(row, display.shown);
        prop.number_text = numberText(row, display.shown, &display.number_labels);
    }

    fn numberText(row: *const tune.Row, value: tune.Value, labels: *[4][64]u8) [4]?[]const u8 {
        var result: [4]?[]const u8 = @splat(null);
        if (value == .int) {
            const n: f64 = @floatFromInt(value.int);
            if (n < row.min or n > row.max or @abs(n) > 0x1p24)
                result[0] = std.fmt.bufPrint(&labels[0], "{d}", .{value.int}) catch unreachable;
        } else if (value == .float or (value == .vec and row.meta.kind != .color)) {
            const values = if (value == .float) &.{value.float} else value.vec[0..row.meta.channels];
            for (values, 0..) |n, i| {
                if (n >= row.min and n <= row.max and @abs(n) <= std.math.floatMax(f32)) continue;
                if (!std.math.isFinite(n)) {
                    result[i] = if (std.math.isNan(n)) "nan" else if (n < 0) "-inf" else "inf";
                    continue;
                }
                var writer: std.Io.Writer = .fixed(&labels[i]);
                overrides.writeFloat(row, n, &writer) catch unreachable;
                result[i] = writer.buffered();
            }
        }
        return result;
    }

    fn bounded32(v: f64) f32 {
        return @floatCast(std.math.clamp(v, -std.math.floatMax(f32), std.math.floatMax(f32)));
    }

    fn showValue(row: *const tune.Row, value: tune.Value) Value {
        return switch (value) {
            .bool => |v| .{ .bool = v },
            .int => |v| .{ .int = std.math.lossyCast(i64, v) },
            .float => |v| .{ .float = v },
            .choice => |v| .{ .choice = v },
            .vec => |v| blk: {
                var f: [4]f32 = undefined;
                for (&f, v) |*part, n| part.* = bounded32(n);
                break :blk switch (row.meta.kind) {
                    .vec2 => .{ .vec2 = f[0..2].* },
                    .vec3 => .{ .vec3 = f[0..3].* },
                    .vec4 => .{ .rect = f },
                    .color => color: {
                        var rgba: [4]u8 = @splat(255);
                        for (rgba[0..row.meta.channels], v[0..row.meta.channels]) |*out, component|
                            out.* = @intFromFloat(@round(std.math.clamp(component, 0, 1) * 255));
                        break :color .{ .color = rgba };
                    },
                    else => unreachable,
                };
            },
        };
    }

    fn stageProp(p: *Panel, row: *tune.Row, value: Value, component: u32) !void {
        var edit = row.pending orelse row.value();
        switch (value) {
            .bool => |v| edit = .{ .bool = v },
            .int => |v| edit = .{ .int = v },
            .float => |v| edit = .{ .float = v },
            .choice => |v| edit = .{ .choice = v },
            .vec2 => |v| edit.vec[component] = v[component],
            .vec3 => |v| edit.vec[component] = v[component],
            .rect => |v| edit.vec[component] = v[component],
            else => return,
        }
        if (row.stage(edit) catch return p.say("Invalid value")) try p.say("Value clamped");
    }

    fn beginEdit(p: *Panel, registry: *tune.Registry, row_id: usize, component: ?u32) !void {
        const row = &registry.storage[row_id];
        const v = row.pending orelse row.value();
        var bytes: [128]u8 = undefined;
        var out: std.Io.Writer = .fixed(&bytes);
        if (component) |i| {
            const n = if (v == .vec) v.vec[i] else v.float;
            try overrides.writeFloat(row, n, &out);
        } else try overrides.writeValue(row, v, &out);
        p.editing = .{ .row = row_id, .component = component };
        try p.screen.node(p.edit_id).set(.visible, true);
        p.edit.setValue(out.buffered());
        _ = try p.controls.focus(p.edit_id);
        p.edit.setFocus(true);
        _ = p.edit.key(.select_all, .{});
        try p.say(row.meta.path);
    }

    fn endEdit(p: *Panel, registry: *tune.Registry, commit: bool) !void {
        const what = p.editing orelse return;
        p.editing = null;
        try p.screen.node(p.edit_id).set(.visible, false);
        try p.controls.blur();
        p.edit.setFocus(false);
        if (!commit) return;
        const row = &registry.storage[what.row];
        const clamped = if (what.component) |part| blk: {
            var edit = row.pending orelse row.value();
            edit.vec[part] = std.fmt.parseFloat(f64, p.edit.value()) catch return p.say("Invalid number");
            break :blk row.stage(edit) catch return p.say("Invalid number");
        } else overrides.stageText(row, p.edit.value()) catch return p.say("Invalid value");
        if (clamped) try p.say("Value clamped");
    }


    pub fn beforeFrame(p: *Panel, dev: *Dev, ctx: *Context) !void {
        if (host.profiler.enabled) {
            p.profile.observe(dev.timeFor(ctx));
            if (p.profile.startCapture(&ctx.agent)) |message| try p.say(message);
        }
    }

    pub fn settling(p: *const Panel) bool {
        return p.drawer_t > 0 or p.drawer_goal;
    }

    pub fn dragging(p: *const Panel) bool {
        return p.grip != null or p.tab_dragging;
    }

    fn selectTab(p: *Panel, dev: *Dev, tab: Tab) !void {
        if (dev.layout.active == tab) return;
        dev.layout.active = tab;
        dev.layout_dirty = true;
        if (p.controls.isPopupOpen(p.drop)) try p.controls.closePopup(p.drop);
        try p.endEdit(&dev.registry, false);
        try p.controls.blur();
    }

    fn command(p: *Panel, dev: *Dev, ctx: *Context, cmd: Cmd) !void {
        const time = dev.timeFor(ctx);
        switch (cmd) {
            .save => p.want_save = true,
            .reset_all => _ = dev.registry.reset(""),
            .close_tools => dev.panel_open = false,
            .show_tunables => try p.selectTab(dev, .tunables),
            .show_profiler => try p.selectTab(dev, .profiler),
            .show_world => try p.selectTab(dev, .world),
            .dock_visible => {
                dev.layout.dock_open = !dev.layout.dock_open;
                dev.layout_dirty = true;
            },
            .dock_left => {
                dev.layout.side = if (dev.layout.side == .left) .right else .left;
                dev.layout_dirty = true;
            },
            .console => dev.console_open = !dev.console_open,
            .pause => if (time.step_left != 0) time.interruptStep() else time.setPaused(!time.paused),
            .step => {
                time.setPaused(true);
                if (time.step_left == 0) time.step_left = 1;
            },
            .speed => {
                for (speeds, 0..) |speed, i| {
                    if (speed > time.speed or i == speeds.len - 1) {
                        time.setSpeed(if (speed > time.speed) speed else speeds[0]);
                        break;
                    }
                }
            },
            .capture => if (host.profiler.enabled) {
                p.profile.pending = .{ .frames = 120 };
            },
            .clear_log => {
                dev.commands.ring.clear();
                p.log_view.follow();
            },
            .hotkeys => try p.say("F1 dev tools   ` console   Ctrl+S save overrides   Ctrl+F search tunables   Esc leaves a field"),
        }
    }

    fn drain(p: *Panel, dev: *Dev, ctx: *Context) !void {
        while (p.controls.poll()) |e| {
            if (e.node == p.search_id or e.node == p.edit_id or e.node == p.prompt_id or e.node == p.log_search_id) {
                const input = p.inputFor(e.node);
                if (e.kind == .focus_changed) input.setFocus(e.focused);
                if (e.kind == .pressed) _ = try input.tap(e.x, e.y);
            }
            if (e.node == p.grid and e.index < p.count) {
                const entry = &p.entries[e.index];
                const row = &dev.registry.storage[entry.row];
                switch (e.kind) {
                    .toggled => if (entry.section) {
                        p.row_display[entry.row].collapsed = p.props[e.index].collapsed;
                    },
                    .prop_changed, .prop_committed => try p.stageProp(row, e.prop, e.aux),
                    .edit_request => try p.beginEdit(&dev.registry, entry.row, if (row.meta.channels > 0) e.aux else null),
                    .color_request => try p.beginEdit(&dev.registry, entry.row, null),
                    .reset => _ = dev.registry.reset(if (entry.section) row.meta.group else row.meta.path),
                    else => {},
                }
            }
            if (p.log_view.handle(e)) continue;
            switch (e.kind) {
                // `setQuality` ignores the echo of the tier the toolbar was just synced to.
                .selected => if (e.node == p.ids.quality) dev.setQuality(@intCast(e.index)),
                .menu_activated => if (std.enums.fromInt(Cmd, e.index)) |cmd| try p.command(dev, ctx, cmd),
                .clicked => try p.clicked(dev, ctx, e.node),
                else => {},
            }
        }
        while (p.search.poll()) |e| switch (e) {
            .changed => p.dirty = true,
            .canceled, .submitted => try p.controls.blur(),
        };
        while (p.edit.poll()) |e| switch (e) {
            .changed => {},
            .canceled => try p.endEdit(&dev.registry, false),
            .submitted => try p.endEdit(&dev.registry, true),
        };
        while (p.log_search.poll()) |e| switch (e) {
            .changed => p.log_view.setSearch(p.log_search.value()),
            .canceled, .submitted => try p.controls.blur(),
        };
        while (p.prompt.poll()) |e| switch (e) {
            .changed => {},
            .submitted => {
                dev.submit(p.prompt.value()) catch |err| dev.log(@errorName(err));
                p.prompt.setValue("");
                p.log_view.follow();
            },
            .canceled => dev.console_open = false,
        };
        try p.syncText(ctx, dev.visible());
    }

    fn clicked(p: *Panel, dev: *Dev, ctx: *Context, node: Id) !void {
        const ids = &p.ids;
        for (ids.tabs, 0..) |tab, i| {
            if (node == tab) return p.selectTab(dev, @enumFromInt(i));
        }
        if (node == ids.tab_close) return p.command(dev, ctx, .dock_visible);
        if (node == ids.dock_button) return p.command(dev, ctx, .dock_visible);
        if (node == ids.tab_side) return p.command(dev, ctx, .dock_left);
        if (node == ids.console_button) return p.command(dev, ctx, .console);
        if (node == ids.play) return p.command(dev, ctx, .pause);
        if (node == ids.step) return p.command(dev, ctx, .step);
        if (node == ids.speed) return p.command(dev, ctx, .speed);
        if (node == ids.capture) return p.command(dev, ctx, .capture);
        if (node == ids.save or node == ids.save_all) return p.command(dev, ctx, .save);
        if (node == ids.reset_all) return p.command(dev, ctx, .reset_all);
        if (node == ids.drawer_clear) return p.command(dev, ctx, .clear_log);
        if (node == ids.drawer_close) dev.console_open = false;
        if (host.profiler.enabled and dev.layout.active == .profiler) _ = p.profile.control(&p.screen, node);
    }

    fn inputFor(p: *Panel, id: Id) *kit.TextInput {
        return if (id == p.search_id) &p.search else if (id == p.edit_id) &p.edit else if (id == p.log_search_id) &p.log_search else &p.prompt;
    }

    fn syncText(p: *Panel, ctx: *Context, open: bool) !void {
        const needed = open and (p.search.wantsText() or p.edit.wantsText() or p.prompt.wantsText() or p.log_search.wantsText());
        if (needed == p.text_owned) return;
        if (needed) {
            p.text_previous = sdl.SDL_TextInputActive(ctx.window);
            p.text_edit_keys = ctx.edit_keys;
            // Starting SDL text input can fail after changing ctx.edit_keys.
            p.text_owned = true;
            if (p.text_previous) ctx.edit_keys = true else try ctx.startTextWith(.{});
        } else {
            p.text_owned = false;
            if (p.text_previous) ctx.edit_keys = p.text_edit_keys else try ctx.stopText();
        }
    }

    fn focusedInput(p: *Panel) ?*kit.TextInput {
        if (p.prompt.isFocused()) return &p.prompt;
        if (p.edit.isFocused()) return &p.edit;
        if (p.log_search.isFocused()) return &p.log_search;
        if (p.search.isFocused()) return &p.search;
        return null;
    }

    fn key(p: *Panel, dev: *Dev, k: kit.Key, mods: kit.Mods) !void {
        if (p.prompt.isFocused()) switch (k) {
            .up, .down => {
                p.prompt.setValue(dev.commands.recall(k == .up));
                return;
            },
            .tab => {
                var bytes: [max_text]u8 = undefined;
                if (dev.commands.complete(&dev.registry, p.prompt.value(), &bytes)) |matched| p.prompt.setValue(matched);
                return;
            },
            .page_up => return p.log_view.scroll(@intCast(@max(1, p.log_view.visible_rows -| 1))),
            .page_down => return p.log_view.scroll(-@as(isize, @intCast(@max(1, p.log_view.visible_rows -| 1)))),
            else => {},
        };
        if (p.focusedInput()) |input| if (input.key(k, mods)) return;
        _ = try p.controls.key(k, mods);
    }

    pub fn sampleMouse(p: *Panel, ctx: *const Context) void {
        if (sdl.SDL_GetMouseFocus() != ctx.window) return;
        var x: f32 = 0;
        var y: f32 = 0;
        _ = sdl.SDL_GetMouseState(&x, &y);
        p.mouse_position = .{
            .x = x * ctx.metrics.pixels[0] / ctx.metrics.window[0],
            .y = y * ctx.metrics.pixels[1] / ctx.metrics.window[1],
        };
    }

    /// A menu or dropdown list is open: it can reach outside the shell's rectangles, so it takes every pointer event.
    fn capturing(p: *const Panel) bool {
        return p.controls.isMenuOpen() or p.controls.isPopupOpen(p.ids.drop_grid) or
            p.controls.isPopupOpen(p.ids.drop_category) or p.controls.isPopupOpen(p.ids.drop_quality);
    }

    fn overShell(p: *const Panel, v: host.input.Vec2) bool {
        if (!p.geo_valid) return false;
        const g = &p.geo;
        if (g.shell and (v.y < top_height or v.y >= g.h - status_height)) return true;
        if (g.dock) |d| if (inside(d, v)) return true;
        if (g.drawer_visible) |d| if (inside(d, v)) return true;
        return p.capturing();
    }

    fn gripAt(p: *const Panel, v: host.input.Vec2) ?Grip {
        if (!p.geo_valid) return null;
        const g = &p.geo;
        if (g.dock) |d| {
            const x = if (g.side == .right) d.x - grip_size / 2 else d.x + d.w - grip_size / 2;
            if (inside(.{ .x = x, .y = d.y, .w = grip_size, .h = d.h }, v)) return .dock;
        }
        if (g.settled) if (g.drawer) |d| {
            if (inside(.{ .x = d.x, .y = d.y - grip_size / 2, .w = d.w, .h = grip_size }, v)) return .drawer;
        };
        return null;
    }

    fn tabAt(p: *const Panel, v: host.input.Vec2) ?Tab {
        if (!p.geo_valid) return null;
        const d = p.geo.dock orelse return null;
        if (v.y < d.y or v.y >= d.y + tab_height) return null;
        for (p.geo.order, 0..) |tab, i| {
            const x = d.x + tab_width * @as(f32, @floatFromInt(i));
            if (v.x >= x and v.x < x + tab_width) return tab;
        }
        return null;
    }

    fn dragGrip(p: *Panel, dev: *Dev, v: host.input.Vec2) void {
        const g = &p.geo;
        switch (p.grip.?) {
            .dock => {
                const width = if (g.side == .right) g.w - v.x else v.x;
                dev.layout.dock_width = @intFromFloat(std.math.clamp(width, dock_layout.min_dock, @max(dock_layout.min_dock, @min(dock_layout.max_dock, g.w * 0.6))));
            },
            .drawer => if (g.drawer) |d| {
                const bottom = d.y + d.h;
                dev.layout.drawer_height = @intFromFloat(std.math.clamp(bottom - v.y, dock_layout.min_drawer, dock_layout.max_drawer));
            },
        }
        dev.layout_dirty = true;
    }

    fn dragTab(p: *Panel, dev: *Dev, v: host.input.Vec2) !void {
        const press = p.tab_press orelse return;
        if (!p.tab_dragging) {
            if (@abs(v.x - press.x) < drag_slop) return;
            p.tab_dragging = true;
            try p.controls.pointerCancel(1);
            try p.selectTab(dev, press.tab);
        }
        const d = p.geo.dock orelse return;
        const slot: usize = @intFromFloat(std.math.clamp((v.x - d.x) / tab_width, 0, 2));
        dev.layout.move(press.tab, slot);
        dev.layout_dirty = true;
    }

    pub fn consume(p: *Panel, dev: *Dev, ctx: *Context, e: host.app.Event) !bool {
        switch (e) {
            .pointer_up, .pointer_cancel => if (p.held and !dev.visible()) {
                p.held = false;
                p.graph_held = false;
                p.grip = null;
                p.tab_press = null;
                p.tab_dragging = false;
                try p.controls.pointerCancel(1);
                return true;
            },
            else => {},
        }
        if (!dev.visible()) return false;
        switch (e) {
            .pointer_down => |v| {
                if (ctx.pointer_device == .mouse) p.mouse_position = v;
                if (p.gripAt(v)) |grip| {
                    p.grip = grip;
                    p.held = true;
                    return true;
                }
                if (!p.overShell(v)) {
                    // A press on the game gives the keyboard back to it.
                    try p.blurShell(&dev.registry);
                    return false;
                }
                p.held = true;
                if (host.profiler.enabled and dev.layout.active == .profiler and p.geo.dock != null and p.profile.clickGraph(v.x, v.y)) {
                    p.graph_held = true;
                    return true;
                }
                if (p.tabAt(v)) |tab| p.tab_press = .{ .tab = tab, .x = v.x };
                const device: kit.controls.Device = if (ctx.pointer_device == .mouse) .mouse else .touch;
                try p.controls.pointerDownAs(device, 1, v.x, v.y);
            },
            .pointer_move => |s| {
                if (ctx.pointer_device == .mouse) p.mouse_position = s.position;
                if (!p.held) return false;
                if (p.graph_held) return true;
                if (p.grip != null) {
                    p.dragGrip(dev, s.position);
                    return true;
                }
                try p.dragTab(dev, s.position);
                if (p.tab_dragging) return true;
                try p.controls.pointerMove(1, s.position.x, s.position.y);
            },
            .pointer_up => |s| {
                if (ctx.pointer_device == .mouse) p.mouse_position = s.position;
                if (!p.held) return false;
                p.held = false;
                p.tab_press = null;
                if (p.graph_held) {
                    p.graph_held = false;
                    return true;
                }
                if (p.grip != null) {
                    p.grip = null;
                    return true;
                }
                if (p.tab_dragging) {
                    p.tab_dragging = false;
                    return true;
                }
                try p.controls.pointerUp(1, s.position.x, s.position.y);
            },
            .pointer_cancel => {
                if (!p.held) return false;
                p.held = false;
                p.graph_held = false;
                p.grip = null;
                p.tab_press = null;
                p.tab_dragging = false;
                try p.controls.pointerCancel(1);
            },
            .long_press => return p.held,
            .hover => |v| {
                p.mouse_position = v;
                p.grip_hover = if (p.grip != null) p.grip else p.gripAt(v);
                if (host.profiler.enabled and dev.layout.active == .profiler)
                    p.profile.hovered = if (p.overShell(v)) .{ v.x, v.y } else null;
                if (!p.overShell(v)) {
                    try p.controls.hoverLeave();
                    return false;
                }
                try p.controls.hover(v.x, v.y);
            },
            .hover_leave => {
                p.mouse_position = null;
                p.grip_hover = null;
                if (host.profiler.enabled) p.profile.hovered = null;
                try p.controls.hoverLeave();
                try p.drain(dev, ctx);
                return false;
            },
            .wheel => |w| {
                p.mouse_position = w.position;
                if (!p.overShell(w.position)) return false;
                const sign: f32 = if (w.flipped) 1 else -1;
                if (host.profiler.enabled and dev.layout.active == .profiler and p.profile.wheel(w.position.x, w.position.y, sign * w.dy))
                    return true;
                if (p.geo.drawer_visible) |d| if (inside(d, w.position)) {
                    p.log_view.scroll(if (w.dy * sign < 0) 3 else -3);
                    return true;
                };
                try p.controls.wheel(w.position.x, w.position.y, sign * 40 * w.dx, sign * 40 * w.dy);
            },
            .text => |bytes| {
                if (p.focusedInput()) |input| input.insertText(bytes) else return false;
            },
            .editing => |ed| {
                if (p.focusedInput()) |input| input.editing(ed.text, ed.start) else return false;
            },
            .key => |k| {
                if (!p.ownsKeyboard()) return false;
                switch (k.key) {
                    .copy, .cut, .paste => {
                        const input = p.focusedInput() orelse return false;
                        clipboard(ctx, input, k.key) catch |err| try p.say(@errorName(err));
                    },
                    inline else => |name| try p.key(dev, @field(kit.Key, @tagName(name)), .{ .shift = k.shift, .ctrl = k.ctrl, .alt = k.alt }),
                }
            },
            .sdl => |raw| {
                if (raw.type != sdl.SDL_EVENT_KEY_DOWN and raw.type != sdl.SDL_EVENT_KEY_UP) return false;
                if (!p.ownsKeyboard()) return false;
                const mods: kit.Mods = .{
                    .ctrl = raw.key.mod & sdl.SDL_KMOD_CTRL != 0,
                    .shift = raw.key.mod & sdl.SDL_KMOD_SHIFT != 0,
                    .alt = raw.key.mod & sdl.SDL_KMOD_ALT != 0,
                };
                if (raw.type == sdl.SDL_EVENT_KEY_DOWN and mods.ctrl and raw.key.key == sdl.SDLK_F and dev.layout.active == .tunables and p.geo.dock != null) {
                    _ = try p.controls.focus(p.search_id);
                } else if (rawKey(raw.key.key)) |k| {
                    if (raw.type == sdl.SDL_EVENT_KEY_UP) _ = try p.controls.keyUp(k) else try p.key(dev, k, mods);
                } else return p.text_owned;
            },
            else => return false,
        }
        try p.drain(dev, ctx);
        return true;
    }

    /// Drops keyboard focus from the dock's fields (search and the value editor).
    fn blurDock(p: *Panel) !void {
        if (p.controls.focused()) |id| if (id == p.search_id or id == p.edit_id) try p.controls.blur();
        p.search.setFocus(false);
        p.edit.setFocus(false);
    }

    /// Drops keyboard focus from every shell field, so keys and text reach the game again.
    fn blurShell(p: *Panel, registry: *tune.Registry) !void {
        try p.endEdit(registry, false);
        try p.blurDock();
        if (p.controls.focused() != null or p.prompt.isFocused() or p.log_search.isFocused()) try p.controls.blur();
        p.prompt.setFocus(false);
        p.log_search.setFocus(false);
    }

    fn ownsKeyboard(p: *const Panel) bool {
        if (p.controls.focused() != null) return true;
        const point = p.mouse_position orelse return false;
        return p.overShell(point);
    }

    fn clipboard(ctx: *Context, input: *kit.TextInput, key_code: host.app.Key) !void {
        var buffer: [max_text:0]u8 = undefined;
        if (key_code == .paste) {
            input.insertText(ctx.clipboardText(&buffer));
            return;
        }
        const selected = input.editor.selection();
        const bytes = input.value()[selected.start..selected.end];
        if (bytes.len == 0) return;
        @memcpy(buffer[0..bytes.len], bytes);
        buffer[bytes.len] = 0;
        try ctx.setClipboardText(buffer[0..bytes.len :0]);
        if (key_code == .cut) _ = input.key(.delete, .{});
    }

    fn rawKey(code: sdl.SDL_Keycode) ?kit.Key {
        return switch (code) {
            sdl.SDLK_TAB => .tab,
            sdl.SDLK_SPACE => .space,
            sdl.SDLK_UP => .up,
            sdl.SDLK_DOWN => .down,
            sdl.SDLK_LEFT => .left,
            sdl.SDLK_RIGHT => .right,
            sdl.SDLK_HOME => .home,
            sdl.SDLK_END => .end,
            sdl.SDLK_PAGEUP => .page_up,
            sdl.SDLK_PAGEDOWN => .page_down,
            sdl.SDLK_RETURN => .enter,
            sdl.SDLK_ESCAPE => .escape,
            else => null,
        };
    }

    pub fn close(p: *Panel, ctx: *Context) !void {
        try p.syncText(ctx, false);
        p.mouse_position = null;
        p.grip = null;
        p.grip_hover = null;
        p.tab_press = null;
        p.tab_dragging = false;
        if (p.controls.isPopupOpen(p.drop)) try p.controls.closePopup(p.drop);
        try p.controls.closeMenu();
        p.search.setFocus(false);
        p.edit.setFocus(false);
        p.prompt.setFocus(false);
        p.log_search.setFocus(false);
        p.editing = null;
        try p.screen.node(p.edit_id).set(.visible, false);
        try p.controls.blur();
        try p.controls.hoverLeave();
    }

    fn compute(p: *const Panel, dev: *const Dev) Geometry {
        const w: f32 = @floatFromInt(p.target.width);
        const h: f32 = @floatFromInt(p.target.height);
        const layout = &dev.layout;
        const shell = dev.panel_open and !dev.panel_disabled;
        var g: Geometry = .{ .w = w, .h = h, .shell = shell, .side = layout.side, .active = layout.active, .order = layout.order };
        var left: f32 = 0;
        var right: f32 = w;
        if (shell and layout.dock_open) {
            const width = std.math.clamp(@as(f32, @floatFromInt(layout.dock_width)), dock_layout.min_dock, @max(dock_layout.min_dock, w * 0.6));
            const x = if (layout.side == .right) w - width else 0;
            g.dock = .{ .x = x, .y = top_height, .w = width, .h = @max(0, h - top_height - status_height) };
            if (layout.side == .right) right = x else left = width;
        }
        if (p.drawer_t > 0) {
            const bottom = if (shell) h - status_height else h;
            const top: f32 = if (shell) top_height else 0;
            const room = @max(dock_layout.min_drawer, (bottom - top) * 0.8);
            const height = std.math.clamp(@as(f32, @floatFromInt(layout.drawer_height)), dock_layout.min_drawer, room);
            const y = bottom - height * ease(p.drawer_t);
            g.drawer = .{ .x = left, .y = y, .w = right - left, .h = height };
            g.drawer_visible = .{ .x = left, .y = y, .w = right - left, .h = bottom - y };
            g.settled = p.drawer_t >= 1;
        }
        return g;
    }

    fn ease(t: f32) f32 {
        return t * t * (3 - 2 * t);
    }

    fn setRect(p: *Panel, id: Id, x: f32, y: f32, w: ?f32, h: ?f32) !void {
        const node = p.screen.node(id);
        try node.set(.x, x);
        try node.set(.y, y);
        if (w) |value| try node.set(.w, .{ .px = value });
        if (h) |value| try node.set(.h, .{ .px = value });
    }

    /// Moves and sizes the shell's nodes to a new geometry.
    fn apply(p: *Panel, g: Geometry) !void {
        const ids = &p.ids;
        const s = &p.screen;
        try s.node(ids.menu_bar).set(.visible, g.shell);
        try s.node(ids.toolbar).set(.visible, g.shell);
        try s.node(ids.status).set(.visible, g.shell);
        if (g.shell) {
            try p.setRect(ids.toolbar, 0, menu_height, g.w, toolbar_height);
            try p.setRect(ids.status, 0, g.h - status_height, g.w, status_height);
        }
        try s.node(ids.dock).set(.visible, g.dock != null);
        if (g.dock) |d| try p.applyDock(d, g);
        try s.node(ids.drawer).set(.visible, g.drawer != null);
        if (g.drawer) |d| try p.applyDrawer(d);
    }

    fn applyDock(p: *Panel, d: Rect, g: Geometry) !void {
        const ids = &p.ids;
        const s = &p.screen;
        try p.setRect(ids.dock, d.x, d.y, d.w, d.h);
        for (g.order, 0..) |tab, i| {
            try s.node(ids.tabs[@intFromEnum(tab)]).set(.x, tab_width * @as(f32, @floatFromInt(i)));
        }
        for (ids.tabs, 0..) |id, i| {
            try s.node(id).setState("sel", if (@intFromEnum(g.active) == i) "on" else "off");
        }
        try p.setRect(ids.tab_side, d.w - 50, 1, null, null);
        try p.setRect(ids.tab_close, d.w - 25, 1, null, null);
        try s.node(p.screen.runtime.findFrom(ids.tab_side, "Icon").?).set(.region, if (g.side == .right) .{ 48, 48, 16, 16 } else .{ 64, 48, 16, 16 });
        const inner = d.w - 2 * pad;
        const body = d.h - tab_height;
        try p.setRect(ids.tunables, 0, tab_height, d.w, body);
        try s.node(ids.tunables).set(.visible, g.active == .tunables);
        try p.setRect(ids.save, d.w - pad - 22 - 4 - 22, pad, null, null);
        try p.setRect(ids.reset_all, d.w - pad - 22, pad, null, null);
        try p.setRect(ids.search_row, pad, pad, d.w - 3 * pad - 52 - 4, 22);
        try p.setRect(p.grid, pad, 34, inner, @max(40, body - 34 - pad));
        try p.setRect(ids.profile, pad, tab_height + pad, inner, null);
        try s.node(ids.profile).set(.visible, g.active == .profiler);
        try p.setRect(ids.world, 0, tab_height, d.w, body);
        try s.node(ids.world).set(.visible, g.active == .world);
        const edge_x: f32 = if (g.side == .right) 0 else d.w - 1;
        try p.setRect(ids.dock_edge, edge_x, 0, 1, d.h);
        try p.setRect(ids.dock_lit, if (g.side == .right) 0 else d.w - 2, 0, 2, d.h);
        try p.setRect(ids.edit, d.x + pad, d.y + d.h - 28, inner, 22);
        p.profile.origin = .{ d.x + pad, d.y + tab_height + pad };
        p.profile.width = inner;
    }

    fn applyDrawer(p: *Panel, d: Rect) !void {
        const ids = &p.ids;
        try p.setRect(ids.drawer, d.x, d.y, d.w, d.h);
        const log_height = d.h - ConsoleDrawer.log_top - ConsoleDrawer.bar_height;
        try p.log_view.resize(&p.screen, d.w, log_height);
        try p.setRect(ids.drawer_search, 0, 0, @max(80, d.w - 420), null);
        try p.setRect(ids.drawer_bar, 0, d.h - ConsoleDrawer.bar_height, d.w, ConsoleDrawer.bar_height);
        try p.setRect(ids.prompt, 26, 3, d.w - 34, 22);
        try p.setRect(ids.drawer_lit, 0, 0, d.w, 2);
    }

    fn syncMenus(p: *Panel, dev: *const Dev) void {
        const l = &dev.layout;
        p.menu.view[0].checked = l.active == .tunables;
        p.menu.view[1].checked = l.active == .profiler;
        p.menu.view[2].checked = l.active == .world;
        p.menu.view[4].checked = l.dock_open;
        p.menu.view[5].checked = l.side == .left;
        p.menu.view[6].checked = dev.console_open;
    }

    /// The toolbar and status bar: only the values that changed are written.
    fn syncChrome(p: *Panel, dev: *Dev, ctx: *Context, dt: f32) !void {
        const ids = &p.ids;
        const s = &p.screen;
        const time = dev.timeFor(ctx);
        const running = !(time.paused and time.step_left == 0);
        try s.node(ids.play_icon).set(.region, if (running) .{ 16, 32, 16, 16 } else .{ 0, 32, 16, 16 });
        var speed: [32]u8 = undefined;
        try s.node(ids.speed_label).set(.text, .{ .literal = std.fmt.bufPrint(&speed, "{d}x", .{time.speed}) catch "" });
        try s.node(ids.dock_button_icon).set(.region, if (dev.layout.dock_open) .{ 64, 48, 16, 16 } else .{ 48, 48, 16, 16 });
        // A tier outside the dropdown would make the selection fail and switch the overlay off.
        const tier: u32 = @min(dev.quality_tier, quality_items.len - 1);
        if (tier != p.controls.dropdownSelected(ids.quality)) try p.controls.setDropdownSelected(ids.quality, tier);
        if (p.build_shown != dev.build_revision) {
            p.build_shown = dev.build_revision;
            var text: [96]u8 = undefined;
            const detail = dev.build_detail[0..dev.build_detail_len];
            const shown = switch (dev.build_state) {
                .none => std.fmt.bufPrint(&text, "no dev build", .{}),
                .building => std.fmt.bufPrint(&text, "build {d} running", .{dev.build_number}),
                .ok => std.fmt.bufPrint(&text, "build {d} ok", .{dev.build_number}),
                .failed => if (detail.len != 0)
                    std.fmt.bufPrint(&text, "build {d} failed: {s}", .{ dev.build_number, detail })
                else
                    std.fmt.bufPrint(&text, "build {d} failed", .{dev.build_number}),
            } catch "build";
            try s.node(ids.build_label).set(.text, .{ .literal = shown });
            try s.node(ids.build).setState("build", @tagName(dev.build_state));
        }
        p.status_clock += dt;
        p.status_frames += 1;
        if (p.status_clock < status_interval and !p.status_pending) return;
        p.status_pending = false;
        const frames: f32 = @floatFromInt(p.status_frames);
        const average = p.status_clock / @max(1, frames);
        p.status_clock = 0;
        p.status_frames = 0;
        var text: [48]u8 = undefined;
        try s.node(ids.fps).set(.text, .{ .literal = std.fmt.bufPrint(&text, "{d:.0} fps", .{if (average > 0) 1 / average else 0}) catch "" });
        try s.node(ids.frame).set(.text, .{ .literal = std.fmt.bufPrint(&text, "{d:.2} ms", .{average * 1000}) catch "" });
        if (host.profiler.enabled) {
            if (host.profiler.global.recent(0)) |frame| {
                try s.node(ids.cpu).set(.text, .{ .literal = std.fmt.bufPrint(&text, "CPU {d:.2} ms", .{host.profiler.ms(frame.cpu_ns)}) catch "" });
                try s.node(ids.gpu).set(.text, .{ .literal = std.fmt.bufPrint(&text, "GPU {d:.2} ms", .{host.profiler.ms(frame.gpu_ns)}) catch "" });
                try s.node(ids.alloc).set(.text, .{ .literal = std.fmt.bufPrint(&text, "Allocs {d}", .{frame.allocs}) catch "" });
                return;
            }
        }
        try s.node(ids.cpu).set(.text, .{ .literal = "CPU -" });
        try s.node(ids.gpu).set(.text, .{ .literal = "GPU -" });
        try s.node(ids.alloc).set(.text, .{ .literal = "Allocs -" });
    }

    fn resizeTarget(p: *Panel, ctx: *Context) !void {
        const width, const height = pixelSize(ctx);
        if (width == p.target.width and height == p.target.height) return;
        const target = try gpu.Offscreen.init(ctx.device, width, height);
        p.target.deinit();
        p.target = target;
        try p.drawer.warm(.{ .target = p.target, .textures = @intCast(@max(8, p.textures.len)) });
        const canvas: [2]f32 = .{ @floatFromInt(width), @floatFromInt(height) };
        p.screen.setCanvas(canvas, canvas);
        p.geo_valid = false;
        p.painted = false;
    }

    pub fn update(p: *Panel, dev: *Dev, ctx: *Context, dt: f32) !void {
        try p.resizeTarget(ctx);
        const goal = dev.console_open and !dev.panel_disabled;
        const goal_changed = goal != p.drawer_goal;
        p.drawer_goal = goal;
        const step = dt / slide_seconds;
        p.drawer_t = if (goal) @min(1, p.drawer_t + step) else @max(0, p.drawer_t - step);
        const g = p.compute(dev);
        if (!p.geo_valid or !std.meta.eql(g, p.geo)) {
            if (p.geo_valid and (g.active != p.geo.active or g.dock == null)) {
                if (p.controls.isPopupOpen(p.drop)) try p.controls.closePopup(p.drop);
                try p.endEdit(&dev.registry, false);
                // The dock's search field goes with the dock; the keyboard returns to the game.
                if (g.dock == null) try p.blurDock();
            }
            try p.apply(g);
            p.geo = g;
            p.geo_valid = true;
        }
        if (goal_changed) {
            // The prompt can take focus only once the drawer's nodes are visible, which the geometry pass just did.
            if (goal) {
                _ = try p.controls.focus(p.prompt_id);
                p.prompt.setFocus(true);
                p.log_view.follow();
            } else {
                p.prompt.setFocus(false);
                p.log_search.setFocus(false);
                try p.controls.blur();
            }
        }
        p.syncMenus(dev);
        try p.syncChrome(dev, ctx, dt);
        const dock_tab: ?Tab = if (g.dock != null) g.active else null;
        if (dock_tab == .tunables) {
            if (p.dirty or p.registered_count != dev.registry.count)
                try p.rebuild(&dev.registry)
            else
                p.updateValues(&dev.registry);
        }
        if (g.drawer != null) try p.log_view.refresh(&p.screen, &dev.commands.ring);
        if (p.want_save) {
            p.want_save = false;
            if (dev.save()) |_| {
                try p.say("Overrides saved");
                dev.logAs(.info, .tune, "overrides saved");
            } else |err| {
                try p.say(@errorName(err));
                dev.logAs(.@"error", .tune, @errorName(err));
            }
        }
        const lit_dock = p.grip == .dock or (p.grip == null and p.grip_hover == .dock);
        const lit_drawer = p.grip == .drawer or (p.grip == null and p.grip_hover == .drawer);
        try p.screen.node(p.ids.dock_lit).set(.visible, lit_dock and g.dock != null);
        try p.screen.node(p.ids.drawer_lit).set(.visible, lit_drawer and g.drawer != null);
        try p.controls.step(dt);
        try p.search.step(dt);
        try p.edit.step(dt);
        try p.prompt.step(dt);
        try p.log_search.step(dt);
        try p.drain(dev, ctx);

        const plot = dock_tab == .profiler and host.profiler.enabled and !p.capturing();
        const graph = if (plot) blk: {
            var status: [max_text]u8 = undefined;
            if (p.profile.captureMessage(&status)) |message| try p.say(message);
            break :blk try p.profile.draw(&p.screen);
        } else &.{};
        const display = try p.screen.collectPaint(false);
        if (!p.painted or display.changed or graph.len != 0) {
            const layers = [_]gpu.Layer{ .{ .ui = .{ .commands = display.list.commands, .paint_table = display.list.paint_table, .textures = p.textures } }, .{ .world = graph } };
            _ = try p.drawer.render(p.target, .{
                .clear = transparent,
                .layers = layers[0..if (graph.len == 0) 1 else 2],
                .text = .capture(p.engine.apiEngine()),
            });
            p.painted = true;
        }
    }

    pub fn layer(p: *Panel, ctx: *const Context) gpu.Layer {
        _ = ctx;
        const w: f32 = @floatFromInt(p.target.width);
        const h: f32 = @floatFromInt(p.target.height);
        p.sprite[0] = .{ .sprite = .{
            .texture = p.target.asTexture(),
            .src = .{ .x = 0, .y = 0, .w = w, .h = h },
            .dst = .{ .x = 0, .y = 0, .w = w, .h = h },
            .tint = .white,
            .filter = .point,
        } };
        return .{ .world = &p.sprite };
    }

    fn inside(box: Rect, point: host.input.Vec2) bool {
        return point.x >= box.x and point.x < box.x + box.w and point.y >= box.y and point.y < box.y + box.h;
    }
};

test "devtools panel prefix stops at the start of the buffer" {
    try std.testing.expectEqualStrings("a", Panel.prefix("aé", 2));
    try std.testing.expectEqualStrings("", Panel.prefix("\x80\x80", 1));
}
