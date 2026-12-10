//! The dev tools shell: a menu bar, a toolbar and a status bar as strips, and four floating windows (Tunables, Profiler,
//! World, Console) on GabKit UI's window control (`kit.window`). GabKit UI draws all of it into one window-sized
//! transparent offscreen that the host composites over the game. Its text atlas and target are independent of the game's
//! drawer. `ui/DevShell.ui.zon` holds the nodes; the window set places the frames from the saved layout, this file places
//! the bodies' contents and routes input: a press goes to the topmost window under the pointer, else to a strip, else to
//! the game.
const std = @import("std");
const host = @import("../../root.zig");
const kit = @import("gk_ui_controls");
const tune = @import("tune.zig");
const ProfileTab = @import("profile_panel.zig").Tab;
const console = @import("console.zig");
const overrides = @import("overrides.zig");
const logs = @import("log.zig");
const windows = @import("windows.zig");
const ConsoleDrawer = @import("console_drawer.zig");
const ConsoleHints = @import("console_hints.zig");
const WorldView = @import("world_panel.zig");
const game_window = @import("game_window.zig");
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
const Win = windows.Win;

/// The View menu's ids for game windows start here, clear of `Cmd`.
const game_cmd_base: u32 = 100;
/// The name column of a game window's grid, canvas pixels.
const game_name_w: f32 = 110;
/// The most tabs a title bar has nodes for: one per window of the set.
const max_tabs = windows.max_windows;

const max_text = console.line_bytes;
const menu_height = 24;
const toolbar_height = 28;
const status_height = 22;
comptime {
    std.debug.assert(windows.strip_top == menu_height + toolbar_height and windows.strip_bottom == status_height);
}
const pad = 6;
const status_interval = 0.25;
/// What "Fade idle windows" multiplies a window's opacity by while the pointer is elsewhere.
const idle_fade: f32 = 0.55;
/// The property grid's row pool covers the tallest canvas; `setRows` grows it when a taller one arrives.
const grid_row_height = 22;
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
    toggle_tunables,
    toggle_profiler,
    toggle_world,
    console,
    fade_idle,
    cycle_opacity,
    reset_layout,
    pause,
    step,
    speed,
    back,
    back_image,
    live,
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

/// The menus' content. Controls reads it when a popup opens and toggles the marks of check and radio items in it.
const MenuData = struct {
    file: [4]kit.menus.Item = undefined,
    /// The four built-in windows, one check per game window, then the layout items.
    view: [9 + game_window.window_slots]kit.menus.Item = undefined,
    view_len: usize = 0,
    /// Where "Fade idle windows" sits in `view`.
    fade_at: usize = 0,
    tools: [6]kit.menus.Item = undefined,
    help: [1]kit.menus.Item = undefined,
    menus: [4]kit.menus.Menu = undefined,

    fn init(m: *MenuData, games: []const game_window.Window, toggle: []const u8) void {
        const sep: kit.menus.Item = .{ .kind = .separator };
        m.file = .{ item(.save, "Save overrides", "Ctrl+S"), item(.reset_all, "Reset all tunables", ""), sep, item(.close_tools, "Close dev tools", toggle) };
        m.view[0..4].* = .{
            check(.toggle_tunables, "Tunables", "Ctrl+F"),
            check(.toggle_profiler, "Profiler", ""),
            check(.toggle_world, "World", ""),
            check(.console, "Console", "Backtick"),
        };
        var n: usize = 4;
        for (games, 0..) |*g, k| {
            m.view[n] = .{ .kind = .check, .id = game_cmd_base + @as(u32, @intCast(k)), .label = g.title() };
            n += 1;
        }
        m.fade_at = n + 1;
        m.view[n..][0..5].* = .{
            sep,
            check(.fade_idle, "Fade idle windows", ""),
            item(.cycle_opacity, "Window opacity", ""),
            sep,
            item(.reset_layout, "Reset layout", ""),
        };
        m.view_len = n + 5;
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
            .{ .label = "View", .items = m.view[0..m.view_len] },
            .{ .label = "Tools", .items = &m.tools },
            .{ .label = "Help", .items = &m.help },
        };
    }
};

/// A row of a game window as it was when an edit began: the label and the value's address say it is still the same row
/// when the edit is applied, however the callback has changed its rows since.
const GameRow = struct {
    window: usize,
    row: usize,
    label: u64,
    target: *anyopaque,

    fn of(window: usize, row: usize, slot: *const game_window.Slot) ?GameRow {
        return .{ .window = window, .row = row, .label = game_window.hash(slot.line()), .target = slot.target orelse return null };
    }

    fn same(r: GameRow, slot: *const game_window.Slot) bool {
        return slot.shape == .value and slot.target == r.target and game_window.hash(slot.line()) == r.label;
    }
};

/// What a game window's grid shows: its props, and a hash of each row as last shown, so a run of the callback writes only
/// the rows that changed.
const GameView = struct {
    grid: Id,
    props: []Prop,
    shape: []u64,
    value: []u64,
    shown: usize = 0,
    /// The name column's divider, drawn over every row: shown only while the window has a value row, or it cuts a button's label.
    divider: ?Id = null,
    divider_shown: bool = true,
};

const Ids = struct {
    /// The window frames: the built-in ones in `Win` order, then the game's.
    win: [windows.max_windows]Id,
    game_edit: Id,
    drop_preview: Id,
    tunables_body: Id,
    profile_body: Id,
    console_body: Id,
    world_view: Id,
    profile: Id,
    search_row: Id,
    save: Id,
    reset_all: Id,
    toolbar: Id,
    close_tools: Id,
    status: Id,
    menu_bar: Id,
    play: Id,
    play_icon: Id,
    step: Id,
    speed: Id,
    speed_label: Id,
    back: Id,
    live: Id,
    bookmarks: Id,
    hist: Id,
    quality: Id,
    capture: Id,
    save_all: Id,
    console_button: Id,
    build: Id,
    build_label: Id,
    fps: Id,
    frame: Id,
    work: Id,
    wait: Id,
    gpu: Id,
    alloc: Id,
    message: Id,
    console_search: Id,
    console_clear: Id,
    console_bar: Id,
    prompt: Id,
    drop_grid: Id,
    drop_category: Id,
    drop_quality: Id,
    edit: Id,
};

const tunables_at = @intFromEnum(Win.tunables);
const profiler_at = @intFromEnum(Win.profiler);
const console_at = @intFromEnum(Win.console);
const world_at = @intFromEnum(Win.world);

/// A finger pressed on the Console log, the World list or the Profiler's call tree: those scroll by rows, which the
/// controls' scroll views do not do for them, so a drag past `touch_slop` scrolls them here. A press that never moves is a tap.
const TouchDrag = struct {
    window: usize,
    /// Canvas position of the press, and where the last scrolled row boundary was.
    start: host.input.Vec2,
    y: f32,
    moved: bool = false,
};
/// Canvas pixels a finger must travel before a press on a row list becomes a scroll.
const touch_slop: f32 = 6;
/// The resize band of a window in the touch layout, canvas pixels each side of the edge: about 5 mm at the zoom of a phone.
const touch_grip: f32 = 10;

/// A field to focus once the window it sits in is on screen (the frame's nodes only show after `apply`).
const FocusRequest = enum { none, prompt, search };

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
    hint_view: ConsoleHints.View,
    /// The completion list under construction for the prompt's text: what it was made for, its ranked candidates and the one
    /// Tab takes. `hint_nav` is set while the user typed the line, so Up and Down move through the list instead of the history.
    hints: console.Hints = .{},
    hint_line: [max_text]u8 = undefined,
    hint_len: usize = 0,
    hint_selected: usize = 0,
    hint_nav: bool = false,
    hint_dirty: bool = true,
    world_view: WorldView.View,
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
    /// The touch layout and zoom (device pixels per canvas pixel) the dev asked for (`Dev.boundary` sets them before each
    /// update), the ones the dev UI was laid out with, and the part of the surface the soft keyboard covers. The canvas is the
    /// surface above the keyboard divided by the zoom: every window, strip and hit test below works in canvas pixels, and
    /// only `controls` takes device pixels.
    want_touch: bool = false,
    want_zoom: f32 = 1,
    touch: bool = false,
    zoom: f32 = 1,
    inset: f32 = 0,
    canvas: [2]f32 = .{ 0, 0 },
    /// A finger down on a body that scrolls by rows (docs/devtools.md "Dev tools by touch").
    drag: ?TouchDrag = null,
    /// The touch layout pulls the windows into a smaller canvas (zoom, keyboard), and that must not rewrite the user's
    /// layout: the rectangles before and after the pull. A window still where the pull left it goes back when the canvas
    /// changes again, and the saved layout holds the rectangle from before.
    home: ?Home = null,

    /// The floating windows. `set.items` points into `set_items`, which is stable because the panel lives on the heap.
    set: kit.window.Set,
    set_items: [windows.max_windows]kit.window.Window = undefined,
    /// The game's windows (`Dev.game_windows`, which outlives the panel) and what their grids show.
    games: []game_window.Window,
    game_views: [game_window.window_slots]GameView = undefined,
    game_edit_id: Id,
    game_edit: kit.TextInput,
    /// The row being edited in a game window's grid, in the field that opens over it.
    editing_game: ?GameRow = null,
    /// An edit of a game value waiting for the next boundary: a scrub changes it many times a frame.
    pending_edit: ?struct { row: GameRow, edit: game_window.Edit } = null,
    toggle_label: []const u8,
    /// The `Dev` that owns this panel, set at each entry (events and the boundary), for edits staged outside them.
    dev_ref: ?*Dev = null,
    /// The tab nodes of each window's title bar, and what they were last written for.
    tabs_root: [windows.max_windows]Id = undefined,
    tab_nodes: [windows.max_windows][max_tabs]Id = undefined,
    tab_label: [windows.max_windows][max_tabs]Id = undefined,
    tab_sig: [windows.max_windows]u64 = @splat(0),
    tab_valid: [windows.max_windows]bool = @splat(false),
    /// The drop highlight last written.
    drop_shown: ?Rect = null,
    /// The body rectangles last placed, and whether each window was open and unfolded last frame.
    body_rects: [windows.max_windows]Rect = undefined,
    body_valid: [windows.max_windows]bool = @splat(false),
    shown_prev: [windows.max_windows]bool = @splat(false),
    quick_prev: bool = false,
    focus_request: FocusRequest = .none,
    strips_shown: bool = false,
    strips_valid: bool = false,
    /// Height the property grid's row pool was made for: the display's, or a taller canvas.
    grid_pool: f32 = 0,
    /// Why the saved layout was not taken (not a layout this version reads, or too much to parse); the defaults are in use.
    layout_error: ?kit.window.Set.ParseError = null,
    status_clock: f32 = 0,
    status_frames: u32 = 0,
    status_pending: bool = true,
    /// The profiler frames since the last status refresh: the newest one counted and the sum of their frame times.
    status_frame: ?u64 = null,
    status_ns: u64 = 0,
    status_samples: u32 = 0,
    build_shown: ?u32 = null,

    /// `saved` is the layout file's content (empty when there is none). `games` are the windows the game registered; they
    /// stay valid until the panel is destroyed. `toggle` names the key that shows the tools, for the menu and the hint.
    pub fn create(ctx: *Context, capacity: usize, saved: []const u8, games: []game_window.Window, toggle: []const u8) !*Panel {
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
            .set = undefined,
            .games = games,
            .toggle_label = toggle,
            .game_edit_id = undefined,
            .game_edit = undefined,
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
            .hint_view = undefined,
            .world_view = undefined,
        };
        errdefer p.engine.deinit();
        const canvas: [2]f32 = .{ @floatFromInt(width), @floatFromInt(height) };
        p.canvas = canvas;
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
        try p.screen.node(p.ids.hist).reserveText(64, null);
        inline for (.{ "speed_label", "fps", "frame", "work", "wait", "gpu", "alloc" }) |name|
            try p.screen.node(@field(p.ids, name)).reserveText(48, null);

        if (host.profiler.enabled) {
            try p.profile.bind(&p.screen);
        } else {
            try p.screen.node(p.ids.capture).set(.visible, false);
        }
        p.controls = try kit.Controls.init(a, &p.screen, .{ .device = .mouse, .auto_device = true });
        errdefer p.controls.deinit();
        p.grid_pool = poolHeight(ctx, canvas[1]);
        try p.controls.setRows(p.grid, "DtPropRow", .{ .viewport = p.grid_pool });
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
        p.game_edit = try p.makeInput(p.game_edit_id, 128);
        errdefer p.game_edit.deinit();
        var made: usize = 0;
        errdefer for (p.game_views[0..made]) |view| p.freeGameView(view);
        for (games, 0..) |*g, k| {
            p.game_views[k] = try p.makeGameView(k, g);
            made += 1;
        }
        try p.log_view.bind(&p.screen, &p.controls, p.ids.console_body);
        try p.hint_view.bind(&p.screen, p.ids.console_body);
        try p.world_view.bind(&p.screen, p.ids.world_view);
        // The rows are runtime items: without this they are not buttons and a click on one does nothing.
        for (p.world_view.rows) |row| try p.controls.bindTree(row.root);
        try p.setupChrome();
        try p.setupWindows(canvas, saved);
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
        for (p.game_views[0..p.games.len]) |view| p.freeGameView(view);
        p.game_edit.deinit();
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

    /// The grid of game window `k`: its row pool and the props it shows, which are made once for the window's row count.
    fn makeGameView(p: *Panel, k: usize, g: *const game_window.Window) !GameView {
        var path: [32]u8 = undefined;
        const grid = p.find(std.fmt.bufPrint(&path, "WinGame{d}/Body/Rows", .{k}) catch unreachable);
        const rows = g.rows.slots.len;
        try p.controls.setRows(grid, "DtPropRow", .{ .viewport = @as(f32, @floatFromInt(rows)) * windows.game_row });
        const props = try p.a.alloc(Prop, rows);
        errdefer p.a.free(props);
        const shape = try p.a.alloc(u64, rows);
        errdefer p.a.free(shape);
        const value = try p.a.alloc(u64, rows);
        errdefer p.a.free(value);
        // Reserve the visibility map for every row once, as the property grid of the Tunables window does.
        @memset(props, .{ .name = "", .kind = .section, .collapsed = true });
        try p.controls.setProps(grid, props, p.drop);
        try p.controls.setProps(grid, props[0..0], p.drop);
        try p.controls.setNameWidth(grid, game_name_w);
        return .{ .grid = grid, .props = props, .shape = shape, .value = value, .divider = p.screen.runtime.findFrom(grid, "Divider") };
    }

    fn freeGameView(p: *Panel, view: GameView) void {
        p.a.free(view.value);
        p.a.free(view.shape);
        p.a.free(view.props);
    }

    /// The property grid's row pool height: the display's height in pixels (so a window resized up to it never regrows
    /// the pool), or the canvas when that is taller or the display is unknown.
    fn poolHeight(ctx: *const Context, canvas_h: f32) f32 {
        var h = @max(canvas_h, 480);
        const display = sdl.SDL_GetDisplayForWindow(ctx.window);
        if (display != 0) if (sdl.SDL_GetCurrentDisplayMode(display)) |mode| {
            h = @max(h, @as(f32, @floatFromInt(mode.*.h)) * @max(1, mode.*.pixel_density));
        };
        return @ceil(h);
    }

    fn pixelSize(ctx: *const Context) struct { u32, u32 } {
        return .{ @intFromFloat(@max(64, ctx.metrics.pixels[0])), @intFromFloat(@max(64, ctx.metrics.pixels[1])) };
    }

    fn bindIds(p: *Panel) !void {
        const win_names = [windows.count][]const u8{ "WinTunables", "WinProfiler", "WinWorld", "WinConsole" };
        var frames: [windows.max_windows]Id = undefined;
        for (frames[0..windows.count], win_names) |*id, name| id.* = p.find(name);
        for (0..p.games.len) |k| {
            var name: [16]u8 = undefined;
            frames[windows.count + k] = p.find(std.fmt.bufPrint(&name, "WinGame{d}", .{k}) catch unreachable);
        }
        p.ids = .{
            .win = frames,
            .game_edit = p.find("GameEdit"),
            .drop_preview = p.find("DropPreview"),
            .tunables_body = p.find("WinTunables/Body"),
            .profile_body = p.find("WinProfiler/Body"),
            .console_body = p.find("WinConsole/Body"),
            .world_view = p.find("WinWorld/Body/World"),
            .profile = p.find("WinProfiler/Body/Profile"),
            .search_row = p.find("WinTunables/Body/Search"),
            .save = p.find("WinTunables/Body/Save"),
            .reset_all = p.find("WinTunables/Body/ResetAll"),
            .toolbar = p.find("Toolbar"),
            .status = p.find("Status"),
            .menu_bar = p.find("MenuBar"),
            .play = p.find("Toolbar/Play"),
            .play_icon = p.find("Toolbar/Play/Icon"),
            .close_tools = p.find("Toolbar/CloseTools"),
            .step = p.find("Toolbar/Step"),
            .speed = p.find("Toolbar/Speed"),
            .speed_label = p.find("Toolbar/Speed/Label"),
            .back = p.find("Toolbar/Back"),
            .live = p.find("Toolbar/Live"),
            .bookmarks = p.find("Toolbar/Bookmarks"),
            .hist = p.find("Status/Hist"),
            .quality = p.find("Toolbar/Quality"),
            .capture = p.find("Toolbar/Capture"),
            .save_all = p.find("Toolbar/SaveAll"),
            .console_button = p.find("Toolbar/ConsoleBtn"),
            .build = p.find("Toolbar/Build"),
            .build_label = p.find("Toolbar/Build/Label"),
            .fps = p.find("Status/Fps"),
            .frame = p.find("Status/Frame"),
            .work = p.find("Status/Work"),
            .wait = p.find("Status/Wait"),
            .gpu = p.find("Status/Gpu"),
            .alloc = p.find("Status/Alloc"),
            .message = p.find("Status/Message"),
            .console_search = p.find("WinConsole/Body/Header/Search"),
            .console_clear = p.find("WinConsole/Body/Header/Clear"),
            .console_bar = p.find("WinConsole/Body/Bar"),
            .prompt = p.find("WinConsole/Body/Bar/Prompt"),
            .drop_grid = p.find("DropGrid"),
            .drop_category = p.find("DropCat"),
            .drop_quality = p.find("DropQuality"),
            .edit = p.find("WinTunables/Body/Edit"),
        };
        p.grid = p.find("WinTunables/Body/Grid");
        p.drop = p.ids.drop_grid;
        p.search_id = p.ids.search_row;
        p.edit_id = p.ids.edit;
        p.prompt_id = p.ids.prompt;
        p.log_search_id = p.ids.console_search;
        p.game_edit_id = p.ids.game_edit;
    }

    /// The first-run state of every window for a canvas: the built-in ones, then the game's.
    fn layoutDefaults(p: *const Panel, w: f32, h: f32) [windows.max_windows]kit.window.State {
        var list: [windows.max_windows]kit.window.State = undefined;
        list[0..windows.count].* = windows.defaults(w, h);
        for (p.games, 0..) |*g, k| list[windows.count + k] = windows.gameDefault(g, k, w, h);
        return list;
    }

    /// Binds the window frames, gives them the first-run layout for this canvas and then the saved one.
    fn setupWindows(p: *Panel, canvas: [2]f32, saved: []const u8) !void {
        var configs: [windows.max_windows]kit.window.Config = undefined;
        configs[0..windows.count].* = windows.configs;
        for (p.games, 0..) |*g, k| configs[windows.count + k] = windows.gameConfig(g);
        p.set = try .init(&p.set_items, configs[0 .. windows.count + p.games.len]);
        p.set.above = p.ids.menu_bar;
        p.set.setBounds(windows.bounds(canvas[0], canvas[1]));
        const defaults = p.layoutDefaults(canvas[0], canvas[1]);
        for (p.set.items, defaults[0..p.set.items.len]) |*w, state| {
            w.defaults = state;
            w.state = state;
        }
        for (0..p.set.items.len) |i| {
            try p.set.bind(&p.screen, i, p.ids.win[i]);
            try p.bindTabs(i);
        }
        if (saved.len != 0) p.set.parse(saved) catch |err| {
            p.layout_error = err;
        };
        // The Profiler window has nothing to show without `-Dprofiler`: a layout saved by a profiling build opens it closed.
        if (!host.profiler.enabled) p.set.items[profiler_at].state.visible = false;
        p.set.dirty = false;
    }

    /// Finds the tab nodes in a window's title bar and warms their states and labels, so showing tabs later allocates nothing.
    fn bindTabs(p: *Panel, i: usize) !void {
        const rt = &p.screen.runtime;
        const frame = p.ids.win[i];
        p.tabs_root[i] = rt.findFrom(frame, "Bar/Tabs").?;
        for (0..max_tabs) |k| {
            var path: [24]u8 = undefined;
            const tab = rt.findFrom(p.tabs_root[i], std.fmt.bufPrint(&path, "t{d}", .{k + 1}) catch unreachable).?;
            p.tab_nodes[i][k] = tab;
            p.tab_label[i][k] = rt.findFrom(tab, "Label").?;
            try p.screen.node(p.tab_label[i][k]).reserveText(game_window.max_name_bytes + 8, null);
            for ([_][]const u8{ "active", "idle" }) |state| try p.screen.node(tab).setState("dock_tab", state);
        }
    }

    /// Menus, dropdown items and tooltips.
    fn setupChrome(p: *Panel) !void {
        const c = &p.controls;
        p.menu.init(p.games, p.toggle_label);
        try c.setMenuPopups(&.{ p.find("Menu0"), p.find("Menu1"), p.find("Menu2") }, 64);
        try c.setMenuBar(p.ids.menu_bar, &p.menu.menus);
        try c.setDropdown(p.ids.quality, p.ids.drop_quality, &quality_items);
        try c.setDropdownSelected(p.ids.quality, 0);
        try c.setDropdown(p.log_view.category_id, p.ids.drop_category, &ConsoleDrawer.category_items);
        try c.setDropdownSelected(p.log_view.category_id, 0);
        const tips = [_]struct { Id, []const u8 }{
            .{ p.ids.close_tools, "Close the dev tools" },
            .{ p.ids.play, "Pause or resume the game" },
            .{ p.ids.step, "Step one frame" },
            .{ p.ids.speed, "Game speed" },
            .{ p.ids.back, "Rewind one tick (Shift: one image)" },
            .{ p.ids.live, "Replay to the head of the history, paused" },
            .{ p.ids.bookmarks, "Bookmarks: save a named state and jump back to it" },
            .{ p.ids.capture, "Capture 120 frames to the profile folder" },
            .{ p.ids.save_all, "Save overrides (Ctrl+S)" },
            .{ p.ids.console_button, "Console window (`)" },
            .{ p.ids.save, "Save overrides (Ctrl+S)" },
            .{ p.ids.reset_all, "Reset every tunable" },
            .{ p.ids.console_clear, "Clear the log" },
        };
        for (tips) |tip| c.setTooltip(tip[0], tip[1]);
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
            const n: f64 = tune.intToFloat(value.int);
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

    /// A window is being dragged or resized: the layout file waits until it ends.
    pub fn dragging(p: *const Panel) bool {
        return p.set.dragging();
    }

    /// Opens the window in front, or closes it. The Profiler has nothing to show without `-Dprofiler`. A folded Console
    /// unfolds instead of closing, so the prompt it focuses is on screen.
    fn toggleWindow(p: *Panel, win: Win) !void {
        const i = @intFromEnum(win);
        const folded = p.set.items[i].state.collapsed;
        if (p.set.open(i) and !(win == .console and folded)) return p.set.hide(i);
        if (win == .profiler and !host.profiler.enabled) return p.say("Build with -Dprofiler for the profiler");
        if (win == .console) {
            p.set.setCollapsed(i, false);
            p.focus_request = .prompt;
        }
        p.set.show(i);
    }

    /// A game window's View entry: closes the window, or shows it (a tab behind another one comes to the front).
    fn toggleGame(p: *Panel, k: usize) void {
        const i = windows.count + k;
        if (p.set.open(i)) p.set.hide(i) else p.set.show(i);
    }

    fn nextOpacity(current: f32) f32 {
        const steps = [_]f32{ 1, 0.85, 0.7, 0.55 };
        for (steps) |step| if (step < current - 0.01) return step;
        return steps[0];
    }

    fn command(p: *Panel, dev: *Dev, ctx: *Context, cmd: Cmd) !void {
        const time = dev.timeFor(ctx);
        switch (cmd) {
            .save => p.want_save = true,
            .reset_all => _ = dev.registry.reset(""),
            .close_tools => {
                dev.panel_open = false;
                dev.console_open = false;
            },
            .toggle_tunables => try p.toggleWindow(.tunables),
            .toggle_profiler => try p.toggleWindow(.profiler),
            .toggle_world => try p.toggleWindow(.world),
            .console => try p.toggleWindow(.console),
            .fade_idle => p.set.setIdleFade(if (p.set.idle_fade < 1) 1 else idle_fade),
            .cycle_opacity => if (p.set.focused) |i|
                p.set.setOpacity(i, nextOpacity(p.set.items[i].state.opacity))
            else for (0..p.set.items.len) |i|
                p.set.setOpacity(i, nextOpacity(p.set.items[i].state.opacity)),
            .reset_layout => {
                // The layout file kept after a failed read is overwritten from now on.
                dev.layout_hold = false;
                const defaults = p.layoutDefaults(p.canvas[0], p.canvas[1]);
                p.set.resetLayout(defaults[0..p.set.items.len]);
                if (!host.profiler.enabled) p.set.items[profiler_at].state.visible = false;
            },
            .pause => if (time.step_left != 0) time.interruptStep() else time.setPaused(!time.paused),
            .step => {
                time.setPaused(true);
                if (time.step_left == 0) time.step_left = 1;
            },
            .back, .back_image => if (dev.history) |h| h.back(h.userdata, cmd == .back_image),
            .live => if (dev.history) |h| h.live(h.userdata),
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
            .hotkeys => {
                var line: [128]u8 = undefined;
                try p.say(std.fmt.bufPrint(&line, "{s} dev tools   ` console window   Ctrl+S save overrides   Ctrl+F search tunables   Esc leaves a field", .{p.toggle_label}) catch "dev tools hotkeys");
            },
        }
    }

    fn drain(p: *Panel, dev: *Dev, ctx: *Context) !void {
        while (p.controls.poll()) |e| {
            if (e.node == p.search_id or e.node == p.edit_id or e.node == p.prompt_id or e.node == p.log_search_id or e.node == p.game_edit_id) {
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
            for (p.game_views[0..p.games.len], 0..) |view, k| if (e.node == view.grid) try p.gameEvent(k, e);
            if (p.log_view.handle(e)) continue;
            switch (e.kind) {
                // `setQuality` ignores the echo of the tier the toolbar was just synced to.
                .selected => if (e.node == p.ids.quality) dev.setQuality(@intCast(e.index)),
                .menu_activated => if (std.enums.fromInt(Cmd, e.index)) |cmd| {
                    try p.command(dev, ctx, cmd);
                } else if (e.index >= game_cmd_base and e.index - game_cmd_base < p.games.len) p.toggleGame(e.index - game_cmd_base),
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
        while (p.game_edit.poll()) |e| switch (e) {
            .changed => {},
            .canceled => try p.endGameEdit(false),
            .submitted => try p.endGameEdit(true),
        };
        while (p.prompt.poll()) |e| switch (e) {
            .changed => {
                p.hint_nav = true;
                p.hint_selected = 0;
                p.hint_dirty = true;
            },
            .submitted => {
                dev.submit(p.prompt.value()) catch |err| dev.log(@errorName(err));
                p.prompt.setValue("");
                p.hint_nav = false;
                p.log_view.follow();
            },
            .canceled => {
                // Esc leaves the prompt; a console opened alone over the game goes with it.
                if (!dev.panel_open) dev.console_open = false;
                p.prompt.setFocus(false);
                try p.controls.blur();
            },
        };
        try p.syncText(ctx, dev.visible());
    }

    fn clicked(p: *Panel, dev: *Dev, ctx: *Context, node: Id) !void {
        const ids = &p.ids;
        if (p.set.partOfNode(node)) |hit| {
            switch (hit.part) {
                .collapse => p.set.toggleCollapse(hit.window),
                // The Console shown alone over the game is not open in the layout: closing it ends the quick console.
                .close => if (hit.window == console_at and !dev.panel_open) {
                    dev.console_open = false;
                } else p.set.hide(hit.window),
                else => {},
            }
            return;
        }
        if (node == ids.close_tools) return p.command(dev, ctx, .close_tools);
        if (node == ids.console_button) return p.command(dev, ctx, .console);
        if (node == ids.play) return p.command(dev, ctx, .pause);
        if (node == ids.step) return p.command(dev, ctx, .step);
        if (node == ids.speed) return p.command(dev, ctx, .speed);
        if (node == ids.back) return p.command(dev, ctx, if (sdl.SDL_GetModState() & sdl.SDL_KMOD_SHIFT != 0) .back_image else .back);
        if (node == ids.live) return p.command(dev, ctx, .live);
        if (node == ids.bookmarks) {
            for (p.games, 0..) |*g, k| if (std.mem.eql(u8, g.name(), "bookmarks")) p.toggleGame(k);
            return;
        }
        if (node == ids.capture) return p.command(dev, ctx, .capture);
        if (node == ids.save or node == ids.save_all) return p.command(dev, ctx, .save);
        if (node == ids.reset_all) return p.command(dev, ctx, .reset_all);
        if (node == ids.console_clear) return p.command(dev, ctx, .clear_log);
        switch (p.world_view.hit(node)) {
            .none => {},
            else => |action| if (p.set.open(world_at)) return p.worldAction(dev, action),
        }
        if (host.profiler.enabled and p.set.open(profiler_at)) _ = p.profile.control(&p.screen, node);
    }

    /// A click in the World window: a branch opens, a bool flips, any other editable leaf goes to the console prompt as
    /// `set PATH VALUE`, so the write is the console's `set` (`world.set`), like every other write.
    pub fn worldAction(p: *Panel, dev: *Dev, action: WorldView.Action) !void {
        const view = &p.world_view;
        switch (action) {
            .none => {},
            .up => view.up(),
            .prev => view.page(-1),
            .next => view.page(1),
            .row => |i| {
                const row = view.shown(i);
                const path = row.pathText();
                if (path.len == 0) return;
                if (row.entry.kind != .leaf) return view.goTo(path);
                if (!row.entry.editable) return;
                const value = row.entry.valueText();
                const bool_now: ?bool = if (std.mem.eql(u8, value, "true")) true else if (std.mem.eql(u8, value, "false")) false else null;
                var line: [max_text]u8 = undefined;
                if (bool_now) |now| {
                    const text = std.fmt.bufPrint(&line, "set {s} {s}", .{ path, if (now) "false" else "true" }) catch return;
                    dev.submit(text) catch |err| dev.log(@errorName(err));
                    return;
                }
                const text = std.fmt.bufPrint(&line, "set {s} {s}", .{ path, value }) catch return p.say("That path is too long to edit here");
                p.set.show(console_at);
                p.prompt.setValue(text);
                p.focus_request = .prompt;
            },
        }
    }

    /// Keeps the completion list in step with the prompt: rewritten only when the text, the selection or the window's size changed.
    fn syncHints(p: *Panel, dev: *Dev) !void {
        const line = if (p.prompt.isFocused() and p.set.open(console_at) and p.set.bodyVisible(console_at)) p.prompt.value() else "";
        if (!p.hint_dirty and std.mem.eql(u8, line, p.hint_line[0..p.hint_len])) return;
        p.hint_dirty = false;
        @memcpy(p.hint_line[0..line.len], line);
        p.hint_len = line.len;
        if (line.len == 0) return p.hint_view.hide(&p.screen);
        dev.commands.hints(&dev.registry, line, &p.hints);
        p.hint_selected = @min(p.hint_selected, p.hints.count -| 1);
        try p.hint_view.show(&p.screen, &p.hints, p.hint_selected);
    }

    fn inputFor(p: *Panel, id: Id) *kit.TextInput {
        return if (id == p.search_id) &p.search else if (id == p.edit_id) &p.edit else if (id == p.log_search_id) &p.log_search else if (id == p.game_edit_id) &p.game_edit else &p.prompt;
    }

    fn syncText(p: *Panel, ctx: *Context, open: bool) !void {
        const needed = open and (p.search.wantsText() or p.edit.wantsText() or p.prompt.wantsText() or p.log_search.wantsText() or p.game_edit.wantsText());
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
        if (p.game_edit.isFocused()) return &p.game_edit;
        if (p.log_search.isFocused()) return &p.log_search;
        if (p.search.isFocused()) return &p.search;
        return null;
    }

    fn key(p: *Panel, dev: *Dev, k: kit.Key, mods: kit.Mods) !void {
        if (p.prompt.isFocused()) switch (k) {
            .up, .down => {
                // While the user is typing, the list takes the arrow keys, best match nearest the prompt; the history needs
                // an empty line or a recalled one.
                if (p.hint_nav and p.hints.count != 0 and p.hint_len != 0) {
                    p.hint_selected = if (k == .up) @min(p.hint_selected + 1, p.hints.count - 1) else p.hint_selected -| 1;
                    p.hint_dirty = true;
                    return;
                }
                p.hint_nav = false;
                p.prompt.setValue(dev.commands.recall(k == .up));
                return;
            },
            .tab => {
                var bytes: [max_text]u8 = undefined;
                var found: console.Hints = .{};
                dev.commands.hints(&dev.registry, p.prompt.value(), &found);
                if (found.accept(p.prompt.value(), if (p.hint_selected < found.count) p.hint_selected else 0, &bytes)) |next| {
                    p.prompt.setValue(next);
                    p.hint_nav = true;
                    p.hint_selected = 0;
                }
                return;
            },
            .page_up => return p.log_view.scroll(@intCast(@max(1, p.log_view.visible_rows -| 1))),
            .page_down => return p.log_view.scroll(-@as(isize, @intCast(@max(1, p.log_view.visible_rows -| 1)))),
            else => {},
        };
        if (p.focusedInput()) |input| if (input.key(k, mods)) return;
        _ = try p.controls.key(k, mods);
    }

    /// A finger on a row list moved: past `touch_slop` the press becomes a scroll (it no longer clicks what is under it), and
    /// each row of travel moves the list one row. Dragging down shows what is above, as a finger on paper does.
    fn dragScroll(p: *Panel, drag: *TouchDrag, v: host.input.Vec2) !void {
        if (!drag.moved) {
            if (@abs(v.y - drag.start.y) < touch_slop and @abs(v.x - drag.start.x) < touch_slop) return;
            drag.moved = true;
            drag.y = drag.start.y;
            try p.controls.pointerCancel(1);
        }
        // The Profiler's call tree moves three rows to a wheel step: the travel left over waits for the next move.
        const row: f32, const per_step: i32 = switch (drag.window) {
            console_at => .{ ConsoleDrawer.row_height, 1 },
            world_at => .{ WorldView.row_height, 1 },
            else => .{ 16, 3 },
        };
        const steps: i32 = @divTrunc(@as(i32, @intFromFloat(@trunc((v.y - drag.y) / row))), per_step);
        if (steps == 0) return;
        drag.y += @as(f32, @floatFromInt(steps * per_step)) * row;
        switch (drag.window) {
            console_at => p.log_view.scroll(steps),
            world_at => p.world_view.scroll(-steps),
            else => if (host.profiler.enabled) {
                var n = @abs(steps);
                while (n > 0) : (n -= 1) _ = p.profile.wheel(drag.start.x, drag.start.y, if (steps > 0) -1 else 1);
            },
        }
    }

    pub fn sampleMouse(p: *Panel, ctx: *const Context) void {
        if (sdl.SDL_GetMouseFocus() != ctx.window) return;
        var x: f32 = 0;
        var y: f32 = 0;
        _ = sdl.SDL_GetMouseState(&x, &y);
        p.mouse_position = p.canvasPoint(.{
            .x = x * ctx.metrics.pixels[0] / ctx.metrics.window[0],
            .y = y * ctx.metrics.pixels[1] / ctx.metrics.window[1],
        });
    }

    /// A menu or dropdown list is open: it can reach outside the windows' rectangles, so it takes every pointer event.
    fn capturing(p: *const Panel) bool {
        return p.controls.isMenuOpen() or p.controls.isPopupOpen(p.ids.drop_grid) or
            p.controls.isPopupOpen(p.ids.drop_category) or p.controls.isPopupOpen(p.ids.drop_quality);
    }

    /// The menu bar, toolbar or status bar, which exist only while the whole shell is open.
    fn overStrip(p: *const Panel, dev: *const Dev, v: host.input.Vec2) bool {
        if (!dev.panel_open) return false;
        return v.y < windows.strip_top or v.y >= p.canvas[1] - windows.strip_bottom;
    }

    /// A point in device pixels, as the host reports pointers, in canvas pixels.
    fn canvasPoint(p: *const Panel, v: host.input.Vec2) host.input.Vec2 {
        return .{ .x = v.x / p.zoom, .y = v.y / p.zoom };
    }

    /// Whether the dev UI, not the game, takes a pointer at this device pixel: a popup, a window or a strip.
    pub fn overUi(p: *const Panel, dev: *const Dev, device: host.input.Vec2) bool {
        return p.overCanvas(dev, p.canvasPoint(device));
    }

    fn overCanvas(p: *const Panel, dev: *const Dev, v: host.input.Vec2) bool {
        return p.capturing() or p.set.at(v.x, v.y) != null or p.overStrip(dev, v);
    }

    /// Blurs the fields of the windows that do not hold the focus, so the keyboard goes to the focused window only.
    fn syncFieldFocus(p: *Panel, registry: *tune.Registry) !void {
        if (p.set.focused != tunables_at) {
            try p.endEdit(registry, false);
            try p.blurTunables();
        }
        if (p.set.focused != console_at) try p.blurConsole();
        if (p.editing_game) |editing| if (p.set.focused != windows.count + editing.window) try p.endGameEdit(false);
    }

    pub fn consume(p: *Panel, dev: *Dev, ctx: *Context, e: host.app.Event) !bool {
        p.dev_ref = dev;
        const was_capturing = p.capturing();
        const consumed = try p.consumeEvent(dev, ctx, e);
        // A dropdown gets the focus back when its list closes (a pick, Esc, a click outside): blur it, so a key after a
        // pick reaches the game instead of the closed dropdown.
        if (was_capturing and !p.capturing()) if (p.controls.focused()) |id| if (p.controls.kindOf(id) == .dropdown) {
            try p.controls.blur();
        };
        return consumed;
    }

    fn consumeEvent(p: *Panel, dev: *Dev, ctx: *Context, e: host.app.Event) !bool {
        switch (e) {
            .pointer_up, .pointer_cancel => if (p.held and !dev.visible()) {
                p.held = false;
                p.graph_held = false;
                p.set.cancel();
                try p.controls.pointerCancel(1);
                return true;
            },
            else => {},
        }
        if (!dev.visible()) return false;
        switch (e) {
            .pointer_down => |device| {
                const v = p.canvasPoint(device);
                if (ctx.pointer_device == .mouse) p.mouse_position = v;
                const finger = ctx.pointer_device != .mouse;
                p.drag = null;
                if (!p.capturing()) {
                    if (p.set.at(v.x, v.y) != null) {
                        // The topmost window under the pointer takes the press (raised, focused); the game never sees it.
                        const hit = p.set.press(v.x, v.y).?;
                        try p.syncFieldFocus(&dev.registry);
                        p.held = true;
                        if (hit.window >= windows.count) p.games[hit.window - windows.count].wake = true;
                        switch (hit.part) {
                            .title, .edge, .tab => return true,
                            .body => {
                                const scrolls = hit.window == console_at or hit.window == world_at or (host.profiler.enabled and hit.window == profiler_at);
                                if (finger and scrolls) p.drag = .{ .window = hit.window, .start = v, .y = v.y };
                                // A finger's tap on the call tree waits for its release: the same press may be a scroll.
                                if (host.profiler.enabled and hit.window == profiler_at and !finger and p.profile.click(v.x, v.y)) {
                                    p.graph_held = true;
                                    return true;
                                }
                            },
                            .collapse, .close => {},
                        }
                    } else if (p.overStrip(dev, v)) {
                        p.held = true;
                    } else {
                        // A press on the game blurs the windows and gives the keyboard back to it.
                        p.set.blur();
                        try p.blurShell(&dev.registry);
                        return false;
                    }
                } else p.held = true;
                const kind: kit.controls.Device = if (finger) .touch else .mouse;
                try p.controls.pointerDownAs(kind, 1, device.x, device.y);
            },
            .pointer_move => |s| {
                const v = p.canvasPoint(s.position);
                if (ctx.pointer_device == .mouse) p.mouse_position = v;
                if (!p.held) return false;
                if (p.graph_held) return true;
                if (p.set.move(v.x, v.y)) return true;
                if (p.drag) |*drag| {
                    try p.dragScroll(drag, v);
                    return true;
                }
                try p.controls.pointerMove(1, s.position.x, s.position.y);
            },
            .pointer_up => |s| {
                const v = p.canvasPoint(s.position);
                if (ctx.pointer_device == .mouse) p.mouse_position = v;
                if (!p.held) return false;
                p.held = false;
                if (p.graph_held) {
                    p.graph_held = false;
                    return true;
                }
                if (p.set.release()) return true;
                if (p.drag) |drag| {
                    p.drag = null;
                    if (drag.moved) return true;
                    if (host.profiler.enabled and drag.window == profiler_at and p.profile.click(v.x, v.y)) {
                        try p.controls.pointerCancel(1);
                        return true;
                    }
                }
                try p.controls.pointerUp(1, s.position.x, s.position.y);
            },
            .pointer_cancel => {
                if (!p.held) return false;
                p.held = false;
                p.graph_held = false;
                p.drag = null;
                p.set.cancel();
                try p.controls.pointerCancel(1);
            },
            .long_press => return p.held,
            .hover => |device| {
                const v = p.canvasPoint(device);
                p.mouse_position = v;
                p.set.hover(v.x, v.y);
                if (host.profiler.enabled) {
                    const over = p.set.at(v.x, v.y);
                    p.profile.hovered = if (over != null and over.?.window == profiler_at and !p.capturing()) .{ v.x, v.y } else null;
                }
                if (!p.overCanvas(dev, v)) {
                    try p.controls.hoverLeave();
                    return false;
                }
                try p.controls.hover(device.x, device.y);
            },
            .hover_leave => {
                p.mouse_position = null;
                p.set.hoverLeave();
                if (host.profiler.enabled) p.profile.hovered = null;
                try p.controls.hoverLeave();
                try p.drain(dev, ctx);
                return false;
            },
            .wheel => |w| {
                const v = p.canvasPoint(w.position);
                p.mouse_position = v;
                if (!p.overCanvas(dev, v)) return false;
                const sign: f32 = if (w.flipped) 1 else -1;
                if (!p.capturing()) if (p.set.at(v.x, v.y)) |hit| {
                    if (hit.part == .body and hit.window == profiler_at and host.profiler.enabled and
                        p.profile.wheel(v.x, v.y, sign * w.dy)) return true;
                    if (hit.part == .body and hit.window == console_at) {
                        p.log_view.scroll(if (w.dy * sign < 0) 3 else -3);
                        return true;
                    }
                    if (hit.part == .body and hit.window == world_at) {
                        p.world_view.scroll(if (w.dy * sign < 0) -3 else 3);
                        return true;
                    }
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
                const mods: kit.Mods = .{
                    .ctrl = raw.key.mod & sdl.SDL_KMOD_CTRL != 0,
                    .shift = raw.key.mod & sdl.SDL_KMOD_SHIFT != 0,
                    .alt = raw.key.mod & sdl.SDL_KMOD_ALT != 0,
                };
                // Ctrl+F opens and raises the Tunables window and focuses its search field, whoever has the keyboard.
                if (dev.panel_open and mods.ctrl and raw.key.key == sdl.SDLK_F) {
                    if (raw.type == sdl.SDL_EVENT_KEY_DOWN and !raw.key.repeat) {
                        const ready = p.set.open(tunables_at) and p.set.items[tunables_at].fold == 0;
                        p.set.setCollapsed(tunables_at, false);
                        p.set.show(tunables_at);
                        try p.syncFieldFocus(&dev.registry);
                        // A window that was closed or folded has no visible field yet: the update focuses it.
                        if (ready) _ = try p.controls.focus(p.search_id) else p.focus_request = .search;
                    }
                    try p.drain(dev, ctx);
                    return true;
                }
                if (!p.ownsKeyboard()) return false;
                if (rawKey(raw.key.key)) |k| {
                    if (raw.type == sdl.SDL_EVENT_KEY_UP) _ = try p.controls.keyUp(k) else try p.key(dev, k, mods);
                } else return p.text_owned;
            },
            else => return false,
        }
        try p.drain(dev, ctx);
        return true;
    }

    /// Drops keyboard focus from the Tunables window's fields (search and the value editor).
    fn blurTunables(p: *Panel) !void {
        if (p.controls.focused()) |id| if (id == p.search_id or id == p.edit_id) try p.controls.blur();
        p.search.setFocus(false);
        p.edit.setFocus(false);
    }

    /// Drops keyboard focus from the Console window's fields (the prompt and the log filter).
    fn blurConsole(p: *Panel) !void {
        if (p.controls.focused()) |id| if (id == p.prompt_id or id == p.log_search_id) try p.controls.blur();
        p.prompt.setFocus(false);
        p.log_search.setFocus(false);
    }

    /// Drops keyboard focus from every shell field, so keys and text reach the game again.
    fn blurShell(p: *Panel, registry: *tune.Registry) !void {
        try p.endEdit(registry, false);
        try p.blurTunables();
        try p.blurConsole();
        try p.endGameEdit(false);
        if (p.controls.focused() != null) try p.controls.blur();
    }

    /// Keys go to the dev UI only while a control (a text field, a list, a slider) holds the focus or a menu is open,
    /// like ImGui: a focused window with nothing focused in it leaves the arrows, Space, Enter and Esc to the game. A
    /// dropdown whose list closed is blurred (`consume`), so it does not keep them.
    fn ownsKeyboard(p: *Panel) bool {
        return p.controls.focused() != null or p.focusedInput() != null or p.controls.isMenuOpen();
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
        p.held = false;
        p.graph_held = false;
        p.drag = null;
        p.set.cancel();
        p.set.blur();
        p.set.hoverLeave();
        p.focus_request = .none;
        if (p.controls.isPopupOpen(p.drop)) try p.controls.closePopup(p.drop);
        try p.controls.closeMenu();
        p.search.setFocus(false);
        p.edit.setFocus(false);
        p.prompt.setFocus(false);
        p.log_search.setFocus(false);
        p.game_edit.setFocus(false);
        p.editing = null;
        p.editing_game = null;
        try p.screen.node(p.game_edit_id).set(.visible, false);
        try p.screen.node(p.edit_id).set(.visible, false);
        try p.controls.blur();
        try p.controls.hoverLeave();
    }

    fn setRect(p: *Panel, id: Id, x: f32, y: f32, w: ?f32, h: ?f32) !void {
        const node = p.screen.node(id);
        try node.set(.x, x);
        try node.set(.y, y);
        if (w) |value| try node.set(.w, .{ .px = value });
        if (h) |value| try node.set(.h, .{ .px = value });
    }

    /// The strips: shown with the whole shell, sized to the canvas.
    fn placeStrips(p: *Panel, shell: bool) !void {
        if (p.strips_valid and shell == p.strips_shown) return;
        p.strips_valid = true;
        p.strips_shown = shell;
        const ids = &p.ids;
        const s = &p.screen;
        try s.node(ids.menu_bar).set(.visible, shell);
        try s.node(ids.toolbar).set(.visible, shell);
        try s.node(ids.status).set(.visible, shell);
        if (!shell) return;
        const w = p.canvas[0];
        const h = p.canvas[1];
        try p.setRect(ids.toolbar, 0, menu_height, w, toolbar_height);
        try p.setRect(ids.status, 0, h - status_height, w, status_height);
    }

    /// Places the contents of each window's body. Everything but the Profiler's plotted rectangles is relative to the
    /// body, so only a new size moves nodes; the Profiler also follows the window's position.
    fn placeBodies(p: *Panel) !void {
        for (0..p.set.items.len) |i| {
            const r = p.set.bodyRect(i);
            const have = p.body_valid[i];
            const old = p.body_rects[i];
            if (have and std.meta.eql(r, old)) continue;
            p.body_rects[i] = r;
            p.body_valid[i] = true;
            const resized = !have or r.w != old.w or r.h != old.h;
            const ids = &p.ids;
            if (i >= windows.count) {
                if (resized) {
                    const pad_game = windows.game_pad;
                    try p.setRect(p.game_views[i - windows.count].grid, pad_game, pad_game, @max(40, r.w - 2 * pad_game), @max(windows.game_row, r.h - 2 * pad_game));
                }
                continue;
            }
            switch (@as(Win, @enumFromInt(i))) {
                .tunables => if (resized) {
                    const inner = @max(40, r.w - 2 * pad);
                    try p.setRect(ids.search_row, pad, pad, @max(40, r.w - 3 * pad - 52 - 4), 22);
                    try p.setRect(ids.save, r.w - pad - 22 - 4 - 22, pad, null, null);
                    try p.setRect(ids.reset_all, r.w - pad - 22, pad, null, null);
                    try p.setRect(p.grid, pad, 34, inner, @max(40, r.h - 34 - pad));
                    try p.setRect(ids.edit, pad, r.h - 28, inner, 22);
                },
                // The profile tab is an empty struct in a build without the profiler.
                .profiler => if (host.profiler.enabled) {
                    const inner = @max(80, r.w - 2 * pad);
                    const tall = @max(0, r.h - 2 * pad);
                    if (resized) try p.setRect(ids.profile, pad, pad, inner, tall);
                    p.profile.origin = .{ r.x + pad, r.y + pad };
                    p.profile.width = inner;
                    p.profile.height = tall;
                },
                .world => if (resized) try p.world_view.place(&p.screen, @max(120, r.w - 2 * pad), @max(WorldView.list_top + WorldView.footer_height + WorldView.row_height, r.h - 2 * pad)),
                .console => if (resized) {
                    const bar = ConsoleDrawer.bar_height;
                    try p.log_view.resize(&p.screen, r.w, r.h - ConsoleDrawer.log_top - bar);
                    p.hint_view.place(r.w, r.h - bar);
                    p.hint_dirty = true;
                    try p.screen.node(ids.console_search).set(.w, .{ .px = @max(80, r.w - 420) });
                    try p.setRect(ids.console_bar, 0, r.h - bar, r.w, bar);
                    try p.setRect(ids.prompt, 26, 3, @max(40, r.w - 34), 22);
                },
            }
        }
    }

    /// A window's mark is whether it is open in the layout: a tab behind another one is still checked.
    fn syncMenus(p: *Panel) void {
        for (p.set.items, p.menu.view[0 .. 4 + p.games.len]) |w, *entry| entry.checked = w.state.visible;
        p.menu.view[p.menu.fade_at].checked = p.set.idle_fade < 1;
    }

    /// The toolbar and status bar: only the values that changed are written. The status bar refreshes every
    /// `status_interval` of host `dt`.
    fn syncChrome(p: *Panel, dev: *Dev, ctx: *Context, dt: f32) !void {
        const ids = &p.ids;
        const s = &p.screen;
        const time = dev.timeFor(ctx);
        const running = !(time.paused and time.step_left == 0);
        try s.node(ids.play_icon).set(.region, if (running) .{ 16, 32, 16, 16 } else .{ 0, 32, 16, 16 });
        var speed: [32]u8 = undefined;
        try s.node(ids.speed_label).set(.text, .{ .literal = std.fmt.bufPrint(&speed, "{d}x", .{time.speed}) catch "" });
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
        if (host.profiler.enabled) if (host.profiler.global.recent(0)) |frame| if (p.status_frame != frame.index) {
            p.status_frame = frame.index;
            p.status_ns +|= frame.frame_ns;
            p.status_samples += 1;
        };
        if (p.status_clock < status_interval and !p.status_pending) return;
        p.status_pending = false;
        // Frames per second and frame time: the profiler's measured frame times when it is built in; else the host's
        // `dt`, which under a fixed step is the tick, not the frame.
        const frames: f32 = @floatFromInt(p.status_frames);
        const average: f32 = if (p.status_samples != 0)
            @floatCast(host.profiler.ms(p.status_ns) / 1000 / @as(f64, @floatFromInt(p.status_samples)))
        else
            p.status_clock / @max(1, frames);
        p.status_clock = 0;
        p.status_frames = 0;
        p.status_ns = 0;
        p.status_samples = 0;
        var text: [48]u8 = undefined;
        {
            var hist_buf: [64]u8 = undefined;
            const hist = if (dev.history) |h| h.status(h.userdata, &hist_buf) else "";
            try s.node(ids.hist).set(.text, .{ .literal = hist });
        }
        try s.node(ids.fps).set(.text, .{ .literal = std.fmt.bufPrint(&text, "{d:.0} fps", .{if (average > 0) 1 / average else 0}) catch "" });
        try s.node(ids.frame).set(.text, .{ .literal = std.fmt.bufPrint(&text, "{d:.2} ms", .{average * 1000}) catch "" });
        if (host.profiler.enabled) {
            if (host.profiler.global.recent(0)) |frame| {
                try s.node(ids.work).set(.text, .{ .literal = std.fmt.bufPrint(&text, "Work {d:.2} ms", .{host.profiler.ms(frame.cpu_ns)}) catch "" });
                try s.node(ids.wait).set(.text, .{ .literal = std.fmt.bufPrint(&text, "Wait {d:.2} ms", .{host.profiler.ms(frame.present_wait_ns)}) catch "" });
                try s.node(ids.gpu).set(.text, .{ .literal = std.fmt.bufPrint(&text, "GPU {d:.2} ms", .{host.profiler.ms(frame.gpu_ns)}) catch "" });
                try s.node(ids.alloc).set(.text, .{ .literal = std.fmt.bufPrint(&text, "Allocs {d}", .{frame.allocs}) catch "" });
                return;
            }
        }
        try s.node(ids.work).set(.text, .{ .literal = "Work -" });
        try s.node(ids.wait).set(.text, .{ .literal = "Wait -" });
        try s.node(ids.gpu).set(.text, .{ .literal = "GPU -" });
        try s.node(ids.alloc).set(.text, .{ .literal = "Allocs -" });
    }

    const Home = struct { before: [windows.max_windows]kit.window.Rect, after: [windows.max_windows]kit.window.Rect };

    /// Puts back the rectangles the last pull into the canvas moved, except the ones the user has moved since.
    fn restoreHome(p: *Panel) void {
        const home = p.home orelse return;
        p.home = null;
        for (p.set.items, 0..) |*w, i| if (std.meta.eql(w.state.rect, home.after[i])) {
            w.state.rect = home.before[i];
        };
    }

    /// The layout file's bytes: the user's rectangles, not the ones squeezed into a touch canvas.
    pub fn writeLayout(p: *Panel, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const home = p.home orelse return p.set.write(w);
        var shown: [windows.max_windows]kit.window.Rect = undefined;
        for (p.set.items, 0..) |*win, i| {
            shown[i] = win.state.rect;
            if (std.meta.eql(win.state.rect, home.after[i])) win.state.rect = home.before[i];
        }
        defer for (p.set.items, 0..) |*win, i| {
            win.state.rect = shown[i];
        };
        try p.set.write(w);
    }

    /// Follows the surface, the touch layout and the soft keyboard: a new size makes a new target, and any of them changes the
    /// canvas the windows live in.
    fn syncView(p: *Panel, ctx: *Context) !void {
        const width, const height = pixelSize(ctx);
        const resized = width != p.target.width or height != p.target.height;
        // The keyboard covers the bottom of the surface: the dev UI lives above it, so the Console prompt stays in sight.
        const inset: f32 = if (p.want_touch) std.math.clamp(ctx.keyboard_inset, 0, @as(f32, @floatFromInt(height)) * 0.6) else 0;
        if (!resized and p.want_touch == p.touch and p.want_zoom == p.zoom and inset == p.inset) return;
        if (resized) {
            const target = try gpu.Offscreen.init(ctx.device, width, height);
            p.target.deinit();
            p.target = target;
            try p.drawer.warm(.{ .target = p.target, .textures = @intCast(@max(8, p.textures.len)) });
        }
        if (p.want_touch != p.touch) try p.screen.node(p.ids.close_tools).set(.visible, p.want_touch);
        p.touch = p.want_touch;
        p.zoom = p.want_zoom;
        p.inset = inset;
        p.restoreHome();
        var before: [windows.max_windows]kit.window.Rect = undefined;
        for (p.set.items, 0..) |w, i| before[i] = w.state.rect;
        p.set.grip_band_out = if (p.touch) touch_grip else kit.window.grip_out;
        p.set.grip_band_in = if (p.touch) touch_grip else kit.window.grip_in;
        const pixels: [2]f32 = .{ @floatFromInt(width), @as(f32, @floatFromInt(height)) - inset };
        const canvas: [2]f32 = .{ pixels[0] / p.zoom, pixels[1] / p.zoom };
        p.canvas = canvas;
        p.screen.setCanvas(pixels, canvas);
        // The windows follow the canvas: until the user arranged them they take the first-run layout for the new size.
        p.set.setBounds(windows.bounds(canvas[0], canvas[1]));
        const defaults = p.layoutDefaults(canvas[0], canvas[1]);
        for (p.set.items, defaults[0..p.set.items.len]) |*w, state| {
            w.defaults = state;
            if (!p.set.customized) w.state.rect = state.rect;
        }
        p.set.fit();
        if (p.touch and p.set.customized) {
            var home: Home = .{ .before = before, .after = undefined };
            for (p.set.items, 0..) |w, i| home.after[i] = w.state.rect;
            p.home = home;
        }
        // A canvas taller than the display (or than the display seen at creation) needs more pooled rows.
        if (canvas[1] > p.grid_pool) {
            p.grid_pool = poolHeight(ctx, canvas[1]);
            try p.controls.setRows(p.grid, "DtPropRow", .{ .viewport = p.grid_pool });
            p.dirty = true;
        }
        p.body_valid = @splat(false);
        p.strips_valid = false;
        p.painted = false;
    }

    /// Window state that follows the surface: which windows exist (the shell open, or the console alone), the console
    /// requests, and the cleanup when a window goes away or folds.
    fn syncWindows(p: *Panel, dev: *Dev, shell: bool, quick: bool) !void {
        const set = &p.set;
        // The console opened alone over the game starts unfolded and focused; it shows without opening in the saved layout.
        // Transient first, so unfolding it is not a layout change and the file is not rewritten.
        if (quick != p.quick_prev) {
            set.setTransient(console_at, quick);
            if (quick) {
                set.setCollapsed(console_at, false);
                p.focus_request = .prompt;
            }
        }
        p.quick_prev = quick;
        if (dev.console_toggle) {
            dev.console_toggle = false;
            if (shell) try p.toggleWindow(.console);
        }
        for (0..set.items.len) |i| set.setSuppressed(i, !(shell or (quick and i == console_at)));
        for (0..set.items.len) |i| {
            const now = set.open(i) and !set.items[i].state.collapsed;
            if (p.shown_prev[i] and !now) try p.windowGone(dev, i);
            // A game window that comes on screen fills at once.
            if (i >= windows.count and now and !p.shown_prev[i]) p.games[i - windows.count].wake = true;
            // The Profiler's plots kept what they showed when it went away: draw them afresh when it comes back.
            if (host.profiler.enabled and i == profiler_at and now and !p.shown_prev[i]) p.profile.invalidate();
            p.shown_prev[i] = now;
        }
    }

    /// A window closed or folded: its popups, edit and fields go, and the keyboard returns to the game.
    fn windowGone(p: *Panel, dev: *Dev, i: usize) !void {
        switch (i) {
            tunables_at => {
                if (p.controls.isPopupOpen(p.drop)) try p.controls.closePopup(p.drop);
                try p.endEdit(&dev.registry, false);
                try p.blurTunables();
            },
            console_at => try p.blurConsole(),
            else => if (p.editing_game) |editing| if (windows.count + editing.window == i) try p.endGameEdit(false),
        }
    }

    pub fn update(p: *Panel, dev: *Dev, ctx: *Context, dt: f32) !void {
        p.dev_ref = dev;
        const update_zone = host.profiler.zone("devtools.update");
        var update_open = true;
        errdefer if (update_open) update_zone.end();
        try p.syncView(ctx);
        const shell = dev.panel_open and !dev.panel_disabled;
        const quick = dev.console_open and !shell and !dev.panel_disabled;
        try p.syncWindows(dev, shell, quick);
        _ = p.set.step(dt);
        try p.set.apply(&p.screen);
        try p.placeBodies();
        try p.syncTabs();
        try p.syncDropPreview();
        try p.placeStrips(shell);
        // A window button asked for text in the prompt (Bookmarks: "Save as...").
        if (dev.prompt_fill_len != 0) {
            p.set.show(console_at);
            p.prompt.setValue(dev.prompt_fill[0..dev.prompt_fill_len]);
            p.focus_request = .prompt;
            dev.prompt_fill_len = 0;
        }
        switch (p.focus_request) {
            .none => {},
            .prompt => if (p.set.open(console_at)) {
                p.focus_request = .none;
                _ = try p.controls.focus(p.prompt_id);
                p.prompt.setFocus(true);
                p.log_view.follow();
            },
            .search => if (p.set.open(tunables_at)) {
                p.focus_request = .none;
                _ = try p.controls.focus(p.search_id);
            },
        }
        p.syncMenus();
        try p.syncChrome(dev, ctx, dt);
        const tunables_shown = p.set.open(tunables_at) and p.set.bodyVisible(tunables_at);
        if (tunables_shown) {
            if (p.dirty or p.registered_count != dev.registry.count)
                try p.rebuild(&dev.registry)
            else
                p.updateValues(&dev.registry);
        }
        try p.updateGames(dev, dt);
        if (p.set.open(console_at) and p.set.bodyVisible(console_at)) try p.log_view.refresh(&p.screen, &dev.commands.ring);
        try p.syncHints(dev);
        if (p.set.open(world_at) and p.set.bodyVisible(world_at)) try p.world_view.refresh(&p.screen, dev.commands.world);
        if (p.want_save) {
            p.want_save = false;
            // Save also writes the layout over a file kept after a failed read.
            if (dev.layout_hold) {
                dev.layout_hold = false;
                p.set.dirty = true;
            }
            if (dev.save()) |_| {
                try p.say("Overrides saved");
                dev.logAs(.info, .tune, "overrides saved");
            } else |err| {
                try p.say(@errorName(err));
                dev.logAs(.@"error", .tune, @errorName(err));
            }
        }
        try p.controls.step(dt);
        try p.search.step(dt);
        try p.edit.step(dt);
        try p.prompt.step(dt);
        try p.log_search.step(dt);
        try p.game_edit.step(dt);
        try p.drain(dev, ctx);

        // A Profiler draw rewrites its labels and plots, and the dev UI renders again: the tab draws only when what it
        // shows changed, and a newer frame at most every `follow_interval_ns` of real time.
        if (host.profiler.enabled and p.set.open(profiler_at) and p.set.bodyVisible(profiler_at)) {
            var status: [max_text]u8 = undefined;
            if (p.profile.captureMessage(&status)) |message| try p.say(message);
            if (p.profile.due(host.profiler.nowNs())) {
                const draw_zone = host.profiler.zone("devtools.draw");
                defer draw_zone.end();
                try p.profile.draw(&p.screen);
            }
        }
        update_zone.end();
        update_open = false;
        const display = layout: {
            const layout_zone = host.profiler.zone("devtools.layout");
            defer layout_zone.end();
            break :layout try p.screen.collectPaint(false);
        };
        if (!p.painted or display.changed) {
            const render_zone = host.profiler.zone("devtools.render");
            defer render_zone.end();
            const layers = [_]gpu.Layer{.{ .ui = .{ .commands = display.list.commands, .paint_table = display.list.paint_table, .textures = p.textures } }};
            _ = try p.drawer.render(p.target, .{
                .clear = transparent,
                .layers = &layers,
                .text = .capture(p.engine.apiEngine()),
            });
            p.painted = true;
        }
    }

    // ── tabs and the drop highlight ─────────────────────────────────────────────────────────────

    /// Writes each shown window's title bar: the tabs of its group in place of the title, or just the title. Only a change
    /// of the group, the active tab or the width writes nodes.
    fn syncTabs(p: *Panel) !void {
        const set = &p.set;
        for (0..set.items.len) |i| {
            if (!set.open(i)) {
                p.tab_valid[i] = false;
                continue;
            }
            const n = @min(set.tabCount(i), max_tabs);
            var sig: u64 = n;
            if (n > 1) {
                sig = sig *% 31 +% set.tabIndex(i);
                sig = sig *% 31 +% @as(u32, @bitCast(set.tabRect(i, 0).w));
                for (0..n) |k| sig = sig *% 31 +% set.tabMember(i, k);
            }
            if (p.tab_valid[i] and p.tab_sig[i] == sig) continue;
            p.tab_valid[i] = true;
            p.tab_sig[i] = sig;
            const screen = &p.screen;
            const binding = set.items[i].binding.?;
            try screen.node(binding.title).set(.visible, n <= 1);
            try screen.node(p.tabs_root[i]).set(.visible, n > 1);
            for (0..max_tabs) |k| {
                const tab = screen.node(p.tab_nodes[i][k]);
                try tab.set(.visible, k < n and n > 1);
                if (k >= n or n <= 1) continue;
                const member = set.tabMember(i, k);
                const rect = set.tabRect(i, k);
                try tab.set(.x, rect.x - set.items[i].state.rect.x - set.items[i].skin.border);
                try tab.set(.w, .{ .px = rect.w });
                try tab.set(.h, .{ .px = rect.h });
                try screen.node(p.tab_label[i][k]).set(.text, .{ .literal = set.items[member].title });
                try tab.setState("dock_tab", if (member == i) "active" else "idle");
            }
        }
    }

    /// The highlight over the title bar, edge column or strip a dragged window would drop into.
    fn syncDropPreview(p: *Panel) !void {
        const want = p.set.dropPreview();
        if (std.meta.eql(want, p.drop_shown)) return;
        p.drop_shown = want;
        const node = p.screen.node(p.ids.drop_preview);
        if (want) |r| {
            try node.set(.x, r.x);
            try node.set(.y, r.y);
            try node.set(.w, .{ .px = r.w });
            try node.set(.h, .{ .px = r.h });
        }
        try node.set(.visible, want != null);
    }

    // ── game windows ────────────────────────────────────────────────────────────────────────────

    /// Runs the callback of every game window that is open and unfolded and due, and shows what it wrote. A click queued on
    /// a button reaches the callback now, at the boundary, between the dev tools' event and the next tick.
    fn updateGames(p: *Panel, dev: *Dev, dt: f32) !void {
        p.flushEdit();
        for (p.games, 0..) |*g, k| {
            const i = windows.count + k;
            if (!(p.set.open(i) and p.set.bodyVisible(i))) continue;
            const queued = g.rows.click != null and !g.passive;
            if (queued) dev.beforeCommand();
            if (!g.tick(dt)) continue;
            if (queued) dev.touch();
            try p.publishGame(k);
        }
    }

    fn propOf(s: *const game_window.Slot) Prop {
        switch (s.shape) {
            .text => return .{ .name = "", .kind = .string, .value = .{ .string = s.line() }, .read_only = true, .wide = true },
            .button => return .{ .name = s.line(), .kind = .string, .value = .{ .string = "" }, .button = true },
            .value => {
                // The grid works in 32-bit floats: a missing bound is the widest finite one. The game's value is written
                // exactly by `Rows.edit`, which applies the real range.
                const wide = std.math.floatMax(f32);
                const lo: f32 = if (s.range.min) |m| @floatCast(std.math.clamp(m, -wide, wide)) else -wide;
                const hi: f32 = if (s.range.max) |m| @floatCast(std.math.clamp(m, -wide, wide)) else wide;
                var prop: Prop = .{ .name = s.line(), .kind = .float, .min = lo, .max = hi, .step = s.range.step };
                switch (s.current) {
                    .bool => |v| prop = .{ .name = s.line(), .kind = .bool, .value = .{ .bool = v } },
                    .int => |v| {
                        prop.kind = .int;
                        prop.value = .{ .int = v };
                    },
                    .float => |v| prop.value = .{ .float = v },
                    .choice => |v| prop = .{ .name = s.line(), .kind = .choice, .value = .{ .choice = v }, .items = s.items },
                }
                return prop;
            },
        }
    }

    fn valueBits(s: *const game_window.Slot) u64 {
        return switch (s.shape) {
            .text => game_window.hash(s.line()),
            .button => 0,
            .value => switch (s.current) {
                .bool => |v| @intFromBool(v),
                .int => |v| @bitCast(v),
                .float => |v| @bitCast(v),
                .choice => |v| v,
            },
        };
    }

    /// Shows the rows of game window `k`. A new row count or a changed row shape or label rebuilds the grid; otherwise only the
    /// rows whose text or value changed are written.
    fn publishGame(p: *Panel, k: usize) !void {
        const rows = &p.games[k].rows;
        const view = &p.game_views[k];
        var reshape = rows.len != view.shown;
        var any_value = false;
        for (rows.slots[0..rows.len], view.props[0..rows.len], view.shape[0..rows.len], 0..) |*slot, *prop, *shown_shape, i| {
            prop.* = propOf(slot);
            any_value = any_value or slot.shape == .value;
            const shape = shapeOf(slot);
            if (i >= view.shown or shown_shape.* != shape) reshape = true;
            shown_shape.* = shape;
        }
        if (view.divider) |divider| if (any_value != view.divider_shown) {
            try p.screen.node(divider).set(.visible, any_value);
            view.divider_shown = any_value;
        };
        if (reshape) {
            try p.controls.setProps(view.grid, view.props[0..rows.len], p.drop);
            for (rows.slots[0..rows.len], view.value[0..rows.len]) |*slot, *value| value.* = valueBits(slot);
            view.shown = rows.len;
            return;
        }
        for (rows.slots[0..rows.len], view.value[0..rows.len], 0..) |*slot, *shown, i| {
            const now = valueBits(slot);
            if (now == shown.*) continue;
            shown.* = now;
            try p.controls.setPropValue(view.grid, @intCast(i), view.props[i].value);
        }
    }

    fn shapeOf(slot: *const game_window.Slot) u64 {
        const base: u64 = @as(u64, @intFromEnum(slot.shape)) << 8 | @intFromEnum(slot.number);
        const label = if (slot.shape == .text) 0 else game_window.hash(slot.line());
        return base ^ label ^ (@as(u64, slot.items.len) << 16);
    }

    fn gameEvent(p: *Panel, k: usize, e: kit.controls.Event) !void {
        const g = &p.games[k];
        g.wake = true;
        if (e.index >= g.rows.len) return;
        const slot = &g.rows.slots[e.index];
        switch (e.kind) {
            .prop_changed, .prop_committed => if (slot.shape == .value) {
                const edit: game_window.Edit = switch (e.prop) {
                    .bool => |v| .{ .bool = v },
                    .int => |v| .{ .int = v },
                    .float => |v| .{ .float = v },
                    .choice => |v| .{ .choice = v },
                    else => return,
                };
                try p.stageEdit(GameRow.of(k, e.index, slot) orelse return, edit);
            },
            .pick_request => if (slot.shape == .button) g.rows.queueClick(e.index),
            .edit_request => if (slot.shape == .value and (slot.number == .int or slot.number == .float)) try p.beginGameEdit(k, e.index),
            else => {},
        }
    }

    /// Holds an edit until the next boundary, so a scrub that moves many times a frame writes the game once. An edit of
    /// another row first writes the held one (without running the callback: this is inside an event).
    fn stageEdit(p: *Panel, row: GameRow, edit: game_window.Edit) !void {
        if (p.pending_edit) |held| if (held.row.window != row.window or held.row.row != row.row) p.applyEdit(p.dev_ref.?, held.row, held.edit, false);
        p.pending_edit = .{ .row = row, .edit = edit };
    }

    /// Writes the held edit into the game's value at the boundary.
    fn flushEdit(p: *Panel) void {
        const held = p.pending_edit orelse return;
        p.pending_edit = null;
        p.applyEdit(p.dev_ref.?, held.row, held.edit, true);
    }

    /// Writes an edit into the game's value if its row is still the one it was made on. With `refresh` the callback runs
    /// once more first, so the row holds the game's pointer as it is now; a window that is closed or folded has no
    /// callback running and drops the edit. A click queued on a button is kept for the run after the edit, which then
    /// sees the new value. The rewind history and the game's touch callback hear of it like of a command (the run is no
    /// longer a pure replay).
    fn applyEdit(p: *Panel, dev: *Dev, row: GameRow, edit: game_window.Edit, refresh: bool) void {
        const i = windows.count + row.window;
        if (!(p.set.open(i) and p.set.bodyVisible(i))) return;
        const g = &p.games[row.window];
        dev.beforeCommand();
        if (refresh) {
            const click = g.rows.click;
            g.rows.click = null;
            g.refresh();
            g.rows.click = click;
        }
        if (row.row < g.rows.len and row.same(&g.rows.slots[row.row])) g.rows.edit(row.row, edit);
        dev.touch();
        g.wake = true;
    }

    /// Opens the field over the value of a number row, to type an exact value.
    fn beginGameEdit(p: *Panel, k: usize, row: usize) !void {
        const slot = &p.games[k].rows.slots[row];
        const origin = GameRow.of(k, row, slot) orelse return;
        const node = p.controls.propRowNode(p.game_views[k].grid, @intCast(row)) orelse return;
        const rect = (try p.screen.read(node)).rect;
        var bytes: [64]u8 = undefined;
        const text = switch (slot.current) {
            .int => |v| std.fmt.bufPrint(&bytes, "{d}", .{v}),
            .float => |v| std.fmt.bufPrint(&bytes, "{d}", .{v}),
            else => return,
        } catch return;
        const x = rect.x + game_name_w + 3;
        try p.setRect(p.game_edit_id, x, rect.y, @max(48, rect.w - game_name_w - 7), rect.h);
        try p.screen.node(p.game_edit_id).set(.visible, true);
        p.game_edit.setValue(text);
        p.editing_game = origin;
        _ = try p.controls.focus(p.game_edit_id);
        p.game_edit.setFocus(true);
        _ = p.game_edit.key(.select_all, .{});
        try p.say(slot.line());
    }

    /// Ends the typed edit. An integer row takes the digits as an integer, exactly up to 64 bits; the range is applied
    /// when the game is written, so the same limits hold for typing and scrubbing.
    fn endGameEdit(p: *Panel, commit: bool) !void {
        const editing = p.editing_game orelse return;
        p.editing_game = null;
        try p.screen.node(p.game_edit_id).set(.visible, false);
        try p.controls.blur();
        p.game_edit.setFocus(false);
        if (!commit) return;
        const g = &p.games[editing.window];
        if (editing.row >= g.rows.len or !editing.same(&g.rows.slots[editing.row])) return;
        const slot = &g.rows.slots[editing.row];
        const text = std.mem.trim(u8, p.game_edit.value(), " \t");
        const edit: game_window.Edit = switch (slot.number) {
            .int => .{ .int = std.fmt.parseInt(i64, text, 10) catch blk: {
                const f = std.fmt.parseFloat(f64, text) catch return p.say("Invalid number");
                if (!std.math.isFinite(f) or @abs(f) > 9e15) return p.say("Invalid number");
                break :blk @intFromFloat(@round(f));
            } },
            .float => .{ .float = blk: {
                const f = std.fmt.parseFloat(f64, text) catch return p.say("Invalid number");
                if (!std.math.isFinite(f)) return p.say("Invalid number");
                break :blk f;
            } },
            else => return,
        };
        try p.stageEdit(editing, edit);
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
};

test "devtools panel prefix stops at the start of the buffer" {
    try std.testing.expectEqualStrings("a", Panel.prefix("aé", 2));
    try std.testing.expectEqualStrings("", Panel.prefix("\x80\x80", 1));
}
