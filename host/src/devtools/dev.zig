//! Optional development services. Attach after registering the game's settings.
const std = @import("std");
const host = @import("../../root.zig");
const agent_bridge = @import("agent_bridge.zig");
pub const builtins = @import("builtins.zig");
const Panel = @import("panel.zig").Panel;
const Time = @import("../dev_time.zig").Time;
const sdl = host.sdl;
const Watch = @import("../file_watch.zig").Watch;
pub const console = @import("console.zig");
pub const world_source = @import("world_source.zig");
pub const logs = @import("log.zig");
pub const windows = @import("windows.zig");
pub const tune = @import("tune.zig");
const build_status = @import("build_status.zig");
const Banner = @import("banner.zig").Banner;
const overrides = @import("overrides.zig");
const mark_mod = @import("mark.zig");
const touch_input = @import("touch.zig");
/// The touch gesture that shows and hides the dev tools (`Options.touch_open`).
pub const TouchGesture = touch_input.Gesture;
/// The time the touch gesture counts its hold in: whole ticks and the ticks in one second.
pub const TouchClock = touch_input.Clock;
/// A finger as SDL names it, for `Dev.touchContact`.
pub const TouchId = touch_input.Id;
/// The bookmark list: named states saved and opened from the dev tools (docs/devtools.md "Bookmarks").
pub const bookmarks = @import("bookmarks.zig");
/// The window a game adds with `Dev.window`.
pub const game_window = @import("game_window.zig");
/// The rows a game window callback fills.
pub const Rows = game_window.Rows;
/// How a game window looks: its title, how many rows it holds and its first width.
pub const WindowOptions = game_window.Options;
/// The motion banks the Motions window and `gk-ctl get motions` list (`Dev.addMotions`).
pub const motion_list = @import("motion_list.zig");

pub const enabled = @import("host_options").agent_control;
const io = std.Io.Threaded.global_single_threaded.io();
// Not a container-level const: on Windows `Dir.cwd()` reads the PEB at runtime.
fn dir() std.Io.Dir {
    return std.Io.Dir.cwd();
}
fn ticks() u64 {
    return sdl.SDL_GetTicks();
}

/// The wall clock in UTC: only names files (a mark's folder, a bookmark), never game logic.
fn utcNow() !mark_mod.Utc {
    var ns: sdl.SDL_Time = 0;
    _ = sdl.SDL_GetCurrentTime(&ns);
    var date: sdl.SDL_DateTime = undefined;
    if (!sdl.SDL_TimeToDateTime(ns, &date, false)) return error.MarkTime;
    return .{ .year = date.year, .month = @intCast(date.month), .day = @intCast(date.day), .hour = @intCast(date.hour), .minute = @intCast(date.minute), .second = @intCast(date.second) };
}

/// Lines from `std.log` and SDL's log output reach the ring through here, from whatever thread logs them.
var sink_inbox: logs.Inbox = .{};

fn sinkLine(level: std.log.Level, scope: []const u8, text: []const u8) void {
    const category: logs.Category = if (std.mem.eql(u8, scope, "tune")) .tune else if (std.mem.eql(u8, scope, "agent")) .agent else if (std.mem.eql(u8, scope, "build")) .build else if (std.mem.eql(u8, scope, "default") or std.mem.eql(u8, scope, "game")) .game else .engine;
    const severity: logs.Severity = switch (level) {
        .err => .@"error",
        .warn => .warn,
        else => .info,
    };
    sink_inbox.push(ticks(), severity, category, text);
}

const OverrideStorage = struct {
    allocator: std.mem.Allocator,
    cache: overrides.Cache = .{},
    bytes: [overrides.max_file_bytes]u8 = undefined,
};

/// What the toolbar's build slot shows. The host sets it with `Dev.setBuildStatus`.
pub const BuildState = enum { none, building, ok, failed };

/// A key that shows or hides the dev tools. The function keys match with any modifier; the Ctrl keys match with Ctrl and
/// no Alt.
pub const ToggleKey = enum {
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    ctrl_p,
    ctrl_d,
    ctrl_k,
    ctrl_e,

    /// How the key reads in a menu or a hint: `F1`, `Ctrl+P`.
    pub fn label(key: ToggleKey) []const u8 {
        return switch (key) {
            inline else => |k| comptime blk: {
                const name = @tagName(k);
                break :blk if (name[0] == 'f') "F" ++ name[1..] else "Ctrl+" ++ &[_]u8{std.ascii.toUpper(name[5])};
            },
        };
    }

    fn matches(key: ToggleKey, code: u32, mod: u16) bool {
        const ctrl = mod & sdl.SDL_KMOD_CTRL != 0 and mod & sdl.SDL_KMOD_ALT == 0;
        return switch (key) {
            .f1 => code == sdl.SDLK_F1,
            .f2 => code == sdl.SDLK_F2,
            .f3 => code == sdl.SDLK_F3,
            .f4 => code == sdl.SDLK_F4,
            .f5 => code == sdl.SDLK_F5,
            .f6 => code == sdl.SDLK_F6,
            .f7 => code == sdl.SDLK_F7,
            .f8 => code == sdl.SDLK_F8,
            .f9 => code == sdl.SDLK_F9,
            .f10 => code == sdl.SDLK_F10,
            .f11 => code == sdl.SDLK_F11,
            .f12 => code == sdl.SDLK_F12,
            .ctrl_p => ctrl and code == sdl.SDLK_P,
            .ctrl_d => ctrl and code == sdl.SDLK_D,
            .ctrl_k => ctrl and code == sdl.SDLK_K,
            .ctrl_e => ctrl and code == sdl.SDLK_E,
        };
    }
};

const whitespace = " \t\r\n";
const mark_path_bytes = 768;

/// The narrowest canvas, in dev UI pixels, the automatic touch zoom leaves.
const touch_min_canvas: f32 = 340;
/// The least dev UI height left above an on-screen keyboard that takes half the screen: the Console prompt and a few log rows.
const touch_min_canvas_above_keyboard: f32 = 240;

/// How many toggle keys a game can set.
pub const max_toggle_keys = 4;

pub const Options = struct {
    /// Includes built-ins. Override files stay limited to 64 KiB and live query replies to 56 KiB.
    tune_capacity: usize = tune.Registry.default_capacity,
    /// The keys that show or hide the dev tools, one to `max_toggle_keys`. Setting them replaces F1: list `.f1` to keep it.
    /// The game no longer needs an SDL event filter to move the shortcut.
    toggle_keys: []const ToggleKey = &.{.f1},
    /// The key that saves a play-test mark (`Dev.mark`, docs/devtools.md "Play-test mark"), working whether or not the tools are
    /// shown. Null turns it off. A toggle key wins if the two are the same.
    mark_key: ?ToggleKey = .f8,
    /// The touch gesture that shows and hides the dev tools: by default three fingers held still for 0.6 seconds. Null turns
    /// it off. It needs no `app.Config.fingers`, works on desktop touch screens too, and never opens in a game with fewer
    /// fingers down (docs/devtools.md, "Dev tools by touch").
    touch_open: ?touch_input.Gesture = .{},
    /// When the dev UI is drawn for fingers (larger, with a close button and room above the on-screen keyboard).
    touch_ui: TouchUi = .auto,
    /// How many device pixels one dev UI pixel takes in the touch layout. Null picks it from the screen's DPI (about 4 on a
    /// 400 DPI phone). A fixed number of 1 or more overrides that.
    touch_scale: ?f32 = null,
};

/// When the dev UI takes its touch layout.
pub const TouchUi = enum {
    /// On Android and iOS, and on any device where the tools were opened by the touch gesture; a key opens the desktop layout.
    auto,
    /// Always, for example to look at the phone layout on a desktop.
    always,
    /// Never.
    never,
};

/// The quality dropdown's entries: Auto, Low, Medium, High.
pub const quality_levels = 4;

pub const Dev = if (enabled) struct {
    registry: tune.Registry = .{},
    registry_allocator: ?std.mem.Allocator = null,
    declared_groups: []const []const u8 = &.{},
    builtin_settings: builtins.Settings = .{},
    audio_dirty: bool = true,
    audio_generation: u64 = 0,
    watch: ?Watch = null,
    reload_pending: bool = false,
    override_storage: ?*OverrideStorage = null,
    path: []const u8 = overrides.default_path,
    explicit_path: bool = false,
    toggle_keys: [max_toggle_keys]ToggleKey = .{ .f1, .f1, .f1, .f1 },
    toggle_count: u8 = 1,
    mark_key: ?ToggleKey = .f8,
    touch_open: ?touch_input.Gesture = .{},
    touch_ui: TouchUi = .auto,
    touch_scale: ?f32 = null,
    touch_tracker: touch_input.Tracker = .{},
    /// The tools were last opened by the gesture: the touch layout applies (`TouchUi.auto`).
    touch_opened: bool = false,
    /// The mark key was pressed: the next boundary saves the mark.
    mark_pending: bool = false,
    /// The folder of the last mark, `<capture dir>/playtest/<name>`.
    mark_dir: [mark_path_bytes]u8 = undefined,
    /// The bookmark list and what its window remembers, made on first use (`bookmarkState`).
    bookmark_state: ?*bookmarks.State = null,
    /// 1 once the Bookmarks window took its slot (`attach`), so the game still has all of `game_window.max_windows`.
    bookmark_window: u8 = 0,
    /// 1 once the Motions window took its slot (the first `addMotions`), the same way.
    motion_window: u8 = 0,
    /// A line for the console prompt, set by a window button and taken by the panel at its next update.
    prompt_fill: [96]u8 = undefined,
    prompt_fill_len: u8 = 0,
    /// The windows a game added with `window`, in order. The panel makes their frames when it is created, so they are
    /// registered before the dev tools first open.
    game_windows: [game_window.window_slots]game_window.Window = undefined,
    game_window_count: u8 = 0,
    /// The banks added with `addMotions`.
    motion_banks: motion_list.Banks = .{},
    panel: ?*Panel = null,
    panel_open: bool = false,
    panel_disabled: bool = false,
    disabled_press: bool = false,
    /// The console opened alone over the game (F1 is closed): only the Console window shows, without the strips. With the
    /// shell open the Console is an ordinary window and its own visibility decides.
    console_open: bool = false,
    /// A backtick pressed while the shell is open; the panel toggles the Console window on its next update.
    console_toggle: bool = false,
    skip_grave_text: bool = false,
    held: std.StaticBitSet(sdl.SDL_SCANCODE_COUNT) = .empty,
    owned_keys: std.StaticBitSet(sdl.SDL_SCANCODE_COUNT) = .empty,
    commands: console.State = .{},
    agent_bindings: [console.State.max_commands]agent_bridge.Binding = undefined,
    agent: ?*host.agent.Agent = null,
    touch_callback: ?console.Touch = null,
    /// The engine's rewind history (D1), set by the engine Loop when history is on: the toolbar's Back and Live, the
    /// status line, and the cut a game command or a settings change makes (it wrote the World outside the log).
    history: ?History = null,
    panel_was_open: bool = false,
    time: Time = .init(0),
    /// The saved window layout: `devtools-windows.json` beside the overrides file, read on first use and handed to the
    /// panel when it is created. The panel owns the live state and the file is rewritten when it changes.
    layout_bytes: [windows.max_read_bytes]u8 = undefined,
    layout_len: usize = 0,
    layout_loaded: bool = false,
    /// The layout file could not be read or was not a layout: it is kept, not overwritten by the next window change,
    /// until the user resets the layout (View > Reset layout) or saves (Ctrl+S), which write the current one.
    layout_hold: bool = false,
    /// The toolbar's quality choice: 0 Auto, 1 Low, 2 Medium, 3 High (at most `quality_levels - 1`). The host applies it
    /// through `onQuality`. Change it with `setQuality`, which clamps and notifies.
    quality_tier: u8 = 0,
    quality_context: ?*anyopaque = null,
    quality_run: ?*const fn (context: ?*anyopaque, tier: u8) void = null,
    build_number: u32 = 0,
    build_state: BuildState = .none,
    build_detail: [48]u8 = undefined,
    build_detail_len: u8 = 0,
    /// Bumped by every `setBuildStatus`, so the toolbar knows to rewrite its label.
    build_revision: u32 = 0,
    /// Reads the watcher's `.gk-dev/status.zon` (`GK_DEV_STATUS`) into the build slot; idle when the game runs without it.
    build_poll: build_status.Poller = .{},
    /// The last failed build's first error, held from the failure until the next good build (a rebuild in flight keeps it).
    /// The overlay banner draws it (`buildBanner`).
    fail_text: [build_status.text_bytes]u8 = undefined,
    fail_len: u8 = 0,
    fail_build: u32 = 0,
    failed: bool = false,
    banner: Banner = .{},

    /// Call before the first game registration. An attach without game rows initializes the default capacity.
    pub fn init(dev: *Dev, allocator: std.mem.Allocator, options: Options) !void {
        if (dev.registry_allocator != null) return error.DevtoolsAlreadyInitialized;
        if (options.tune_capacity == 0 or options.tune_capacity > std.math.maxInt(u32) / 2)
            return error.InvalidTuneCapacity;
        try dev.setToggleKeys(options.toggle_keys);
        dev.mark_key = options.mark_key;
        if (options.touch_open) |g| if (!g.valid()) return error.InvalidTouchGesture;
        if (options.touch_scale) |scale| if (!(scale >= 1 and scale <= 16)) return error.InvalidTouchScale;
        dev.touch_open = options.touch_open;
        dev.touch_ui = options.touch_ui;
        dev.touch_scale = options.touch_scale;
        dev.registry = .init(try allocator.alloc(tune.Row, options.tune_capacity));
        dev.registry_allocator = allocator;
    }

    /// Replaces the keys that show or hide the dev tools (see `Options.toggle_keys`). At least one key is needed, or the
    /// tools could not be shown again, so an empty list is `error.NoToggleKey`. It can be called at any time, but the
    /// menu and the hint name the first key as it was when the shell was first made.
    pub fn setToggleKeys(dev: *Dev, keys: []const ToggleKey) !void {
        if (keys.len == 0) return error.NoToggleKey;
        if (keys.len > max_toggle_keys) return error.TooManyToggleKeys;
        for (keys, 0..) |key, i| dev.toggle_keys[i] = key;
        dev.toggle_count = @intCast(keys.len);
    }

    fn isToggle(dev: *const Dev, code: u32, mod: u16) bool {
        for (dev.toggle_keys[0..dev.toggle_count]) |key| if (key.matches(code, mod)) return true;
        return false;
    }

    /// Shows the tools, or hides them when they are shown: what a toggle key does, and what the touch gesture does with
    /// `by_touch`, which picks the dev UI's layout (`TouchUi.auto`).
    fn toggleShell(dev: *Dev, by_touch: bool) void {
        // The toggle key over the console shown alone closes it; otherwise it shows or hides the whole shell.
        if (dev.console_open and !dev.panel_open) {
            dev.console_open = false;
            return;
        }
        dev.panel_open = !dev.panel_open;
        dev.console_open = false;
        if (dev.panel_open) dev.touch_opened = by_touch;
    }

    /// A touch contact, before the game sees it: `id` tells the contacts apart and `pos` is in drawable pixels. True when
    /// the contact belongs to a gesture that fired and the host must drop it.
    pub fn touchContact(dev: *Dev, ctx: *const host.app.Context, id: touch_input.Id, scripted: bool, phase: touch_input.Phase, pos: host.input.Vec2, clock: TouchClock) bool {
        const gesture = dev.touch_open orelse return false;
        if (dev.panel_disabled) return false;
        const dpi = ctx.metrics.drawableDpi();
        const slop = gesture.slop_mm / 25.4 * dpi;
        return dev.touch_tracker.feed(gesture, slop, id, scripted, phase, pos.x, pos.y, clock);
    }

    /// Whether a real finger is tracked, so the host should check that SDL still has it down (`touchPrune`).
    pub fn touchBusy(dev: *const Dev) bool {
        return dev.touch_open != null and (dev.touch_tracker.count + dev.touch_tracker.overflow) != 0;
    }

    /// SDL's touch `devices` and the fingers it has down on them (`live`): a tracked finger of those devices that is not
    /// among them lost its lift.
    pub fn touchPrune(dev: *Dev, devices: []const u64, live: []const touch_input.Id) void {
        dev.touch_tracker.prune(devices, live);
    }

    /// Once a frame. True when the gesture completed this frame: the host cancels what the game has seen of those fingers
    /// (while the tools are still in the state the game saw them in), then calls `touchToggle`.
    pub fn touchPoll(dev: *Dev, clock: TouchClock) bool {
        const gesture = dev.touch_open orelse return false;
        if (dev.panel_disabled or !dev.touch_tracker.poll(gesture, clock)) return false;
        return true;
    }

    /// The host has cancelled the fingers of a gesture that fired: shows or hides the tools. The agent forgets its own
    /// fingers with that cancel, so the tracker forgets them too.
    pub fn touchToggle(dev: *Dev) void {
        dev.toggleShell(true);
        dev.touch_tracker.forgetScripted();
    }

    /// Every contact ended without a release (focus lost, background): the gesture starts over.
    pub fn touchReset(dev: *Dev) void {
        dev.touch_tracker.reset();
    }

    /// Whether the dev UI uses its touch layout now.
    fn touchLayout(dev: *const Dev) bool {
        return switch (dev.touch_ui) {
            .always => true,
            .never => false,
            .auto => @import("builtin").abi.isAndroid() or @import("builtin").os.tag == .ios or dev.touch_opened,
        };
    }

    /// Device pixels per dev UI pixel: 1 on a desktop. In the touch layout it is the DPI over 100 (a menu row about 6 mm tall),
    /// kept low enough that the canvas stays `touch_min_canvas` wide, so the Console's filter row fits a portrait phone, and
    /// that half the screen's height (what the on-screen keyboard may take) still holds `touch_min_canvas_above_keyboard`
    /// pixels, so the Console's prompt stays above the keyboard in landscape.
    fn uiZoom(dev: *const Dev, ctx: *const host.app.Context) f32 {
        if (!dev.touchLayout()) return 1;
        if (dev.touch_scale) |scale| return scale;
        const by_dpi = ctx.metrics.drawableDpi() / 100;
        const by_width = ctx.metrics.pixels[0] / touch_min_canvas;
        const by_height = ctx.metrics.pixels[1] / 2 / touch_min_canvas_above_keyboard;
        return std.math.clamp(@min(by_dpi, by_width, by_height), 1, 4);
    }

    /// Adds a window of the game's own to the dev tools: `callback(context, rows)` fills `rows` with text, editable values
    /// and buttons (see `Rows`). It runs only while the window is open, at most ten times a second, or at once after input
    /// in the window. An edit made in the window is dropped if it is closed or folded before the frame boundary applies it.
    /// `name` keys the layout file (letters, digits and underscores). Call it before the dev tools first
    /// open, after `init`. A game has at most 8 windows. Without `-Dagent-control` this does nothing, and the callback is
    /// never compiled.
    pub fn window(dev: *Dev, name: []const u8, options: WindowOptions, context: anytype, comptime callback: fn (@TypeOf(context), *Rows) void) !void {
        const allocator = dev.registry_allocator orelse return error.DevtoolsNotInitialized;
        if (dev.panel != null) return error.TooLate;
        if (!game_window.validName(name)) return error.InvalidWindowName;
        for (windows.configs) |builtin| if (std.mem.eql(u8, builtin.name, name)) return error.DuplicateWindow;
        for (dev.game_windows[0..dev.game_window_count]) |*existing| if (std.mem.eql(u8, existing.name(), name)) return error.DuplicateWindow;
        if (dev.game_window_count -| dev.bookmark_window -| dev.motion_window == game_window.max_windows) return error.TooManyWindows;
        const rows = std.math.clamp(options.rows, 1, game_window.max_rows);
        const slots = try allocator.alloc(game_window.Slot, rows);
        const Wrap = struct {
            fn run(erased: *anyopaque, r: *Rows) void {
                callback(@ptrCast(@alignCast(erased)), r);
            }
        };
        const w = &dev.game_windows[dev.game_window_count];
        w.* = .{ .width = options.width, .rows = .{ .slots = slots }, .context = @ptrCast(@constCast(context)), .run = Wrap.run };
        @memcpy(w.name_buf[0..name.len], name);
        w.name_len = @intCast(name.len);
        const title = if (options.title.len != 0) options.title else name;
        w.title_len = @intCast(game_window.utf8Prefix(title, w.title_buf.len));
        @memcpy(w.title_buf[0..w.title_len], title[0..w.title_len]);
        dev.game_window_count += 1;
    }

    /// Lists `bank` in the dev tools under `name`, like LitMotion's Motion Tracker: the Motions window (View > Motions) and
    /// `gk-ctl get motions` show each live motion, sequence and item with its handle, debug name (`Options.debug_name`,
    /// kept in Debug builds), kind, shape, phase, time, loops, value, and the UI node and property it drives in a screen
    /// registered with the agent. The first bank adds the Motions window in a slot of its own, not one of the game's 8
    /// windows; call this after `init` and before the dev tools first open, like `window`. The bank and `name` must stay
    /// at their addresses until the game quits. At most `motion_list.max_banks` banks. Without `-Dagent-control` this does
    /// nothing.
    pub fn addMotions(dev: *Dev, name: []const u8, bank: *const host.ui.motion_bind.Motions) !void {
        const first = dev.motion_banks.len == 0;
        try dev.motion_banks.add(name, bank);
        errdefer dev.motion_banks.len -= 1;
        if (first) {
            dev.motion_window = 1;
            errdefer dev.motion_window = 0;
            try dev.window(motion_list.window_name, .{ .title = motion_list.window_title, .rows = game_window.max_rows, .width = 520 }, dev, motionRows);
            // Reading the banks changes nothing in the game.
            dev.game_windows[dev.game_window_count - 1].passive = true;
        }
        // Attached already: the query is added now (`attach` adds it when there are banks).
        if (first) if (dev.agent) |agent| try agent_bridge.addMotionsQuery(dev, agent);
    }

    fn motionRows(dev: *Dev, rows: *Rows) void {
        motion_list.fillRows(dev.motion_banks.slice(), if (dev.agent) |a| a.screens.items else &.{}, rows);
    }

    /// Borrow the list and its strings until replaced or the dev tools shut down.
    pub fn declareGroups(dev: *Dev, groups: []const []const u8) void {
        dev.declared_groups = groups;
        if (dev.override_storage) |storage| storage.cache.report_pending = true;
    }

    pub fn addTunables(dev: *Dev, comptime group: []const u8, settings: anytype) !void {
        if (dev.registry_allocator == null) return error.DevtoolsNotInitialized;
        const previous = dev.registry.count;
        try dev.registry.addTunables(group, settings);
        if (dev.override_storage) |storage|
            storage.cache.stageNewRows(dev.registry.storage[previous..dev.registry.count], .{});
    }

    pub fn attach(dev: *Dev, ctx: *host.app.Context) !void {
        std.debug.assert(ctx.dev == null and dev.agent == null);
        const initialize = dev.registry_allocator == null;
        if (initialize) try dev.init(ctx.gpa, .{});
        errdefer if (initialize) dev.freeRegistry();
        const previous = dev.registry.count;
        errdefer {
            dev.registry.count = previous;
            dev.builtin_settings = .{};
        }
        try dev.builtin_settings.register(&dev.registry);
        const storage = try ctx.gpa.create(OverrideStorage);
        errdefer ctx.gpa.destroy(storage);
        storage.* = .{ .allocator = ctx.gpa };
        try agent_bridge.attach(dev, &ctx.agent);
        dev.addMarkCommand();
        dev.addBookmarkWindow();
        dev.addBookmarkCommand();
        dev.override_storage = storage;
        dev.agent = &ctx.agent;
        ctx.dev = dev;
        dev.time = .init(ctx.origin);
        dev.path = ctx.tune_file orelse overrides.default_path;
        dev.explicit_path = ctx.tune_file != null;
        dev.commands.ring.clock = ticks;
        host.agent.control.setLogSink(sinkLine);
        if (build_status.pathFromEnv()) |path| dev.build_poll.start(dir(), path);
    }

    /// Feeds the toolbar's build slot from the watcher's status file, at most four times a second, and logs a finished
    /// build's result (a failure at error level, under `build`). A file that is missing or unreadable changes nothing.
    fn pollBuildStatus(dev: *Dev, now_ns: u64) void {
        switch (dev.build_poll.poll(io, now_ns)) {
            .idle => {},
            .malformed => |why| {
                var line: [160]u8 = undefined;
                dev.commands.logAs(.warn, .build, std.fmt.bufPrint(&line, "{s}: {s}; the build slot keeps its last value", .{ build_status.env_name, why }) catch build_status.env_name);
            },
            .update => |u| {
                const state: BuildState = switch (u.state) {
                    .building => .building,
                    .ok => .ok,
                    .failed => .failed,
                };
                const changed = dev.build_number != u.number or dev.build_state != state;
                dev.setBuildStatus(u.number, state, u.text);
                switch (state) {
                    .failed => {
                        dev.failed = true;
                        dev.fail_build = u.number;
                        dev.fail_len = @intCast(u.text.len);
                        @memcpy(dev.fail_text[0..u.text.len], u.text);
                    },
                    .ok => dev.failed = false,
                    .building, .none => {},
                }
                if (!changed or state == .building) return;
                var line: [build_status.text_bytes + 32]u8 = undefined;
                if (state == .ok) {
                    dev.commands.logAs(.info, .build, std.fmt.bufPrint(&line, "build {d} ok", .{u.number}) catch "build ok");
                } else {
                    dev.commands.logAs(.@"error", .build, std.fmt.bufPrint(&line, "build {d} failed: {s}", .{ u.number, u.text }) catch "build failed");
                }
            },
        }
    }

    fn layoutPath(dev: *const Dev, buffer: []u8) ?[]const u8 {
        const folder = std.fs.path.dirname(dev.path) orelse "";
        return std.fmt.bufPrint(buffer, "{s}{s}{s}", .{ folder, if (folder.len != 0) "/" else "", windows.file_name }) catch null;
    }

    const layout_kept = ": using the default layout; the file is kept until View > Reset layout or Save (Ctrl+S)";

    fn loadLayout(dev: *Dev) void {
        dev.layout_loaded = true;
        var path: [std.fs.max_path_bytes]u8 = undefined;
        const name = dev.layoutPath(&path) orelse return;
        const read = dir().readFile(io, name, &dev.layout_bytes) catch |err| {
            // No file is the first run; any other failure is reported and the file left alone.
            if (err == error.FileNotFound) return;
            dev.layout_hold = true;
            var line: [160]u8 = undefined;
            dev.commands.logAs(.warn, .tune, std.fmt.bufPrint(&line, windows.file_name ++ ": {s}" ++ layout_kept, .{@errorName(err)}) catch windows.file_name);
            return;
        };
        dev.layout_len = read.len;
    }

    fn saveLayout(dev: *Dev, panel: *Panel) void {
        var path: [std.fs.max_path_bytes]u8 = undefined;
        const name = dev.layoutPath(&path) orelse return;
        var bytes: [windows.max_write_bytes]u8 = undefined;
        var w: std.Io.Writer = .fixed(&bytes);
        panel.writeLayout(&w) catch return;
        // Atomic, so a crash or a concurrent reader never sees half a layout.
        var file = dir().createFileAtomic(io, name, .{ .make_path = true, .replace = true }) catch |err|
            return dev.commands.logAs(.warn, .tune, @errorName(err));
        defer file.deinit(io);
        file.file.writeStreamingAll(io, w.buffered()) catch |err|
            return dev.commands.logAs(.warn, .tune, @errorName(err));
        file.replace(io) catch |err|
            dev.commands.logAs(.warn, .tune, @errorName(err));
    }

    fn reload(dev: *Dev) void {
        const storage = dev.override_storage.?;
        storage.cache.loadFile(&dev.registry, dir(), io, dev.path, .{}) catch |err| {
            if (err != error.FileNotFound or dev.explicit_path)
                std.log.scoped(.tune).warn("{s}: {s}", .{ dev.path, @errorName(err) });
        };
    }

    pub fn pollOverrides(dev: *Dev, now: u64) void {
        dev.registry.publishObservedDefaults();
        if (dev.watch) |*watch| {
            if (dev.reload_pending) {
                dev.reload_pending = false;
                // Sample before reading so a racing edit can still trigger the watcher.
                watch.refresh(io);
                dev.reload();
                return;
            }
            if (watch.poll(io, now)) dev.reload();
        }
    }

    pub fn apply(dev: *Dev) void {
        const h = dev.history orelse {
            if (dev.registry.apply()) dev.settingsChanged();
            return;
        };
        // A tunable of the World is a change the rewind history must know about. One in the World struct is known by
        // its address; in history it stays pending until Play branches (the World is the past). One elsewhere may still
        // be game state (a tunable a game registered inside a World container's storage): the World's hash decides.
        const probe = dev.registry.pendingOutside(h.world);
        if (probe) h.before(h.userdata);
        const applied = dev.registry.applyIn(h.world, h.in_history(h.userdata));
        if (applied.inside) h.written(h.userdata, false) else if (probe) h.written(h.userdata, true);
        if (applied.touched) dev.settingsChanged();
    }

    fn settingsChanged(dev: *Dev) void {
        dev.audio_dirty = true;
        dev.builtin_settings.refreshRender();
        if (dev.touch_callback) |notify| notify.run(notify.context);
    }

    fn discoverAudio(dev: *Dev, ctx: *host.app.Context) void {
        if (dev.audio_generation == ctx.dev_mixers.generation) return;
        dev.audio_generation = ctx.dev_mixers.generation;
        const previous = dev.registry.count;
        dev.builtin_settings.registerAudio(&dev.registry, ctx.dev_mixers.first);
        dev.override_storage.?.cache.stageNewRows(dev.registry.storage[previous..dev.registry.count], .{});
        dev.audio_dirty = true;
    }

    fn publishAudio(dev: *Dev, ctx: *host.app.Context) void {
        if (!dev.audio_dirty) return;
        dev.builtin_settings.syncAudio(ctx.dev_mixers.first);
        dev.audio_dirty = false;
    }

    /// Registers `callback(context, ...arguments)`. `context` is the pointer the handler declares as its first
    /// parameter; it must stay valid until the game quits.
    pub fn command(dev: *Dev, comptime name: []const u8, comptime callback: anytype, context: console.ContextOf(callback), comptime options: console.Options) !void {
        if (comptime std.mem.eql(u8, name, "tune.set") or std.mem.eql(u8, name, "tune.reset") or std.mem.eql(u8, name, "tune.save"))
            @compileError("the tune command names are reserved");
        inline for (console.builtins) |builtin| {
            if (comptime std.mem.eql(u8, name, builtin)) @compileError("the console built-in command names are reserved: " ++ builtin);
        }
        const shape = comptime console.reflect(name, callback, options);
        const erased: ?*anyopaque = @ptrCast(@constCast(context));
        var reflected = shape;
        reflected.context = erased;
        // A game's own `mark` or `bookmark` takes the console name from the built-in one, which stays on `gk-ctl` and the key.
        const builtin_mark: ?usize = for (dev.commands.commands[0..dev.commands.command_count], 0..) |existing, i| {
            if ((existing.invoke == &cmdMark or existing.invoke == &cmdBookmark) and std.mem.eql(u8, existing.name, name)) break i;
        } else null;
        if (builtin_mark) |i| {
            dev.commands.commands[i] = reflected;
            dev.agent_bindings[i] = agent_bridge.binding(dev, shape, erased);
            if (dev.agent) |agent| try agent_bridge.addCommand(&dev.agent_bindings[i], agent);
            return;
        }
        const at = dev.commands.command_count;
        try dev.commands.add(reflected);
        errdefer dev.commands.command_count = at;
        dev.agent_bindings[at] = agent_bridge.binding(dev, shape, erased);
        if (dev.agent) |agent| try agent_bridge.addCommand(&dev.agent_bindings[at], agent);
    }

    /// `callback(context)` runs after a successful game command or a batch of edits that changed live settings.
    pub fn onTouch(dev: *Dev, context: anytype, comptime callback: fn (@TypeOf(context)) void) void {
        const Wrap = struct {
            fn run(erased: ?*anyopaque) void {
                callback(@ptrCast(@alignCast(erased.?)));
            }
        };
        dev.touch_callback = .{ .context = @ptrCast(@constCast(context)), .run = Wrap.run };
    }

    /// After a game command: the rewind history checks whether it wrote the World, then the game's touch callback.
    pub fn touch(dev: *Dev) void {
        if (dev.history) |h| h.written(h.userdata, true);
        if (dev.touch_callback) |notify| notify.run(notify.context);
    }

    /// Before a game command (see `History.before`).
    pub fn beforeCommand(dev: *Dev) void {
        if (dev.history) |h| h.before(h.userdata);
    }

    /// A game command returned an error: it may still have written the World before it failed.
    pub fn failedCommand(dev: *Dev) void {
        if (dev.history) |h| h.written(h.userdata, true);
    }

    pub const Saved = bookmarks.Saved;

    pub const History = struct {
        userdata: *anyopaque,
        /// Back one tick, or one image.
        back: *const fn (*anyopaque, image: bool) void,
        /// Replay to the head, paused.
        live: *const fn (*anyopaque) void,
        /// `hist 30 s | 3410 / 3600 | IN HISTORY`.
        status: *const fn (*anyopaque, buf: []u8) []const u8,
        /// Before a game command: the history notes the World's hash.
        before: *const fn (*anyopaque) void,
        /// After a game command (`compare`: it is a change only when the hash moved) or a change to a tunable inside
        /// `world`: live it is a cut; in history it is undone (the future is kept).
        written: *const fn (*anyopaque, compare: bool) void,
        /// Writes the history as a repro file at this path (a play-test mark saves its state with it) and returns where the game is
        /// (the cursor; the head while live). Null when the engine offers no such save.
        save: ?*const fn (*anyopaque, file: []const u8) anyerror!Saved = null,
        /// Whether the first bytes of a repro file belong to this game (bookmarks). Null when the engine cannot tell.
        inspect: ?*const fn (*anyopaque, prefix: []const u8) bookmarks.Compat = null,
        /// Opens a repro file in the running game and replays it to the log position `offset` (the head when null). Nothing changes
        /// when the file is refused. Once it loaded the result says where the game is, with a warning when the replay stopped early.
        /// Null when the engine offers no such load.
        load: ?*const fn (*anyopaque, file: []const u8, offset: ?u64) anyerror!bookmarks.Opened = null,
        /// The World's bytes: a tunable pointing in here is game state.
        world: []const u8,
        /// The run is in history: World tunables wait until Play branches.
        in_history: *const fn (*anyopaque) bool,
    };

    /// What the console runs after a game command: the history's cut, then the game's touch callback.
    pub fn commandTouch(dev: *Dev) ?console.Touch {
        if (dev.history == null) return dev.touch_callback;
        return .{ .context = dev, .run = touchedByCommand, .before = beforeByCommand, .failed = failedByCommand };
    }

    fn failedByCommand(context: ?*anyopaque) void {
        const dev: *Dev = @ptrCast(@alignCast(context.?));
        dev.failedCommand();
    }

    fn beforeByCommand(context: ?*anyopaque) void {
        const dev: *Dev = @ptrCast(@alignCast(context.?));
        dev.beforeCommand();
    }

    fn touchedByCommand(context: ?*anyopaque) void {
        const dev: *Dev = @ptrCast(@alignCast(context.?));
        dev.touch();
    }

    pub fn submit(dev: *Dev, line: []const u8) !void {
        try dev.commands.submit(line);
    }

    pub fn log(dev: *Dev, line: []const u8) void {
        dev.commands.log(line);
    }

    /// Writes to the console log with a severity and category. Host thread only.
    pub fn logAs(dev: *Dev, severity: logs.Severity, category: logs.Category, line: []const u8) void {
        dev.commands.logAs(severity, category, line);
    }

    /// Sets the toolbar's build slot: "build N ok", "build N running", or, for `.failed`, "build N failed: detail" in
    /// red. `detail` (a `file:line`, cut to 48 bytes) is shown only for a failure. `.none` shows "no dev build".
    /// Host thread only.
    pub fn setBuildStatus(dev: *Dev, number: u32, state: BuildState, detail: []const u8) void {
        dev.build_number = number;
        dev.build_state = state;
        var n = @min(detail.len, dev.build_detail.len);
        if (n < detail.len) while (n != 0 and detail[n] & 0xc0 == 0x80) {
            n -= 1;
        };
        @memcpy(dev.build_detail[0..n], detail[0..n]);
        dev.build_detail_len = @intCast(n);
        dev.build_revision +%= 1;
    }

    /// `callback(context, tier)` runs on the host thread when the toolbar's quality dropdown changes: 0 Auto, 1 Low,
    /// 2 Medium, 3 High. It does not run for the initial choice or for a repeat of the current one.
    pub fn onQuality(dev: *Dev, context: anytype, comptime callback: fn (@TypeOf(context), u8) void) void {
        comptime _ = console.ContextOf(callback);
        const Wrap = struct {
            fn run(erased: ?*anyopaque, tier: u8) void {
                callback(@ptrCast(@alignCast(erased.?)), tier);
            }
        };
        dev.quality_context = @ptrCast(@constCast(context));
        dev.quality_run = Wrap.run;
    }

    /// Sets the quality tier (clamped to the dropdown's range) and tells the `onQuality` callback when it changed.
    pub fn setQuality(dev: *Dev, tier: u8) void {
        const clamped: u8 = @min(tier, quality_levels - 1);
        if (clamped == dev.quality_tier) return;
        dev.quality_tier = clamped;
        if (dev.quality_run) |notify| notify(dev.quality_context, clamped);
    }

    /// The red bar for a failed dev build, as overlay quads for a window of `size` pixels, or null while the last build
    /// is good or unknown. It stays through the next build and goes with the next good one. Valid until the next call;
    /// nothing allocates. The engine's `devtools` plugin draws it over the game; it never takes input.
    pub fn buildBanner(dev: *Dev, size: [2]f32) ?Banner.Draw {
        if (!dev.failed) return null;
        return dev.banner.build(dev.fail_build, dev.fail_text[0..dev.fail_len], dev.build_state == .building, dev.build_revision, size);
    }

    pub fn visible(dev: *const Dev) bool {
        return !dev.panel_disabled and (dev.panel_open or dev.console_open);
    }

    /// Whether a press at `pos` would belong to the dev UI (a window, a strip or an open popup): it only counts while the
    /// panel shows. The host asks this before the game's own capture decision.
    pub fn overUi(dev: *const Dev, pos: host.input.Vec2) bool {
        if (!dev.visible()) return false;
        const panel = dev.panel orelse return false;
        return panel.overUi(dev, pos);
    }

    /// Whether the overlay draws this frame.
    pub fn rendering(dev: *const Dev) bool {
        return dev.visible();
    }

    pub fn timeFor(dev: *Dev, ctx: *host.app.Context) *Time {
        return ctx.agent.liveTime() orelse &dev.time;
    }

    pub fn gameEditKeys(dev: *const Dev, ctx: *const host.app.Context) bool {
        if (dev.panel) |panel| {
            if (panel.text_owned) return panel.text_previous and panel.text_edit_keys;
        }
        return ctx.edit_keys;
    }

    /// Keep the owner of a press through repeats and its release, even if the overlay changes focus.
    pub fn consumeKey(dev: *Dev, ctx: *host.app.Context, raw: *const sdl.SDL_Event, payload: host.app.Event) !bool {
        const index: usize = raw.key.scancode;
        if (index == 0 or index >= sdl.SDL_SCANCODE_COUNT) return dev.consume(ctx, payload);
        const was_owned = dev.owned_keys.isSet(index);
        if (raw.type == sdl.SDL_EVENT_KEY_UP) {
            dev.held.unset(index);
            dev.owned_keys.unset(index);
            if (was_owned) _ = try dev.consume(ctx, payload);
            return was_owned;
        }
        if (raw.key.repeat and dev.held.isSet(index)) {
            if (was_owned) _ = try dev.consume(ctx, payload);
            return was_owned;
        }
        const consumed = try dev.consume(ctx, payload);
        dev.held.set(index);
        dev.owned_keys.setValue(index, consumed);
        return consumed;
    }

    pub fn consume(dev: *Dev, ctx: *host.app.Context, e: host.app.Event) !bool {
        if (dev.panel_disabled) {
            if (!dev.disabled_press) return false;
            switch (e) {
                .pointer_move, .long_press => return true,
                .pointer_up, .pointer_cancel => {
                    dev.disabled_press = false;
                    return true;
                },
                else => return false,
            }
        }
        switch (e) {
            .sdl => |raw| if (raw.type == sdl.SDL_EVENT_KEY_DOWN or raw.type == sdl.SDL_EVENT_KEY_UP) {
                if (dev.isToggle(raw.key.key, raw.key.mod)) {
                    if (raw.type == sdl.SDL_EVENT_KEY_DOWN and !raw.key.repeat) {
                        dev.toggleShell(false);
                    }
                    return true;
                }
                if (dev.mark_key) |key| if (key.matches(raw.key.key, raw.key.mod)) {
                    if (raw.type == sdl.SDL_EVENT_KEY_DOWN and !raw.key.repeat) dev.mark_pending = true;
                    return true;
                };
                if (raw.key.key == sdl.SDLK_GRAVE) {
                    if (raw.type == sdl.SDL_EVENT_KEY_DOWN) {
                        dev.skip_grave_text = true;
                        if (!raw.key.repeat) {
                            if (dev.panel_open) dev.console_toggle = true else dev.console_open = !dev.console_open;
                        }
                    }
                    return true;
                }
                if (dev.visible() and raw.key.key == sdl.SDLK_S and raw.key.mod & sdl.SDL_KMOD_CTRL != 0) {
                    if (raw.type == sdl.SDL_EVENT_KEY_DOWN and !raw.key.repeat) {
                        if (dev.panel) |p| p.want_save = true;
                    }
                    return true;
                }
            },
            .text => |text| if (dev.skip_grave_text and std.mem.eql(u8, text, "`")) {
                dev.skip_grave_text = false;
                return true;
            },
            else => {},
        }
        if (dev.panel) |panel| return panel.consume(dev, ctx, e);
        return false;
    }

    pub fn boundary(dev: *Dev, ctx: *host.app.Context, dt: f32) !void {
        dev.skip_grave_text = false;
        sink_inbox.drain(&dev.commands.ring);
        dev.pollBuildStatus(sdl.SDL_GetTicksNS());
        if (!dev.layout_loaded) dev.loadLayout();
        dev.discoverAudio(ctx);
        if (dev.watch == null) {
            dev.reload_pending = false;
            // Take the signature before reading so a concurrent replacement is noticed on the next poll.
            dev.watch = .initIn(io, dir(), dev.path);
            dev.reload();
        }
        dev.commands.drainWithSave(&dev.registry, dev.commandTouch(), .{ .ctx = dev, .run = consoleSave });
        if (dev.mark_pending) {
            dev.mark_pending = false;
            dev.markAndLog("");
        }
        dev.apply();
        dev.publishAudio(ctx);
        dev.override_storage.?.cache.reportUnknown(&dev.registry, dev.declared_groups, .{});
        if (dev.panel) |panel| try panel.beforeFrame(dev, ctx);
        if (dev.visible()) {
            if (dev.panel == null) {
                const toggle = dev.toggle_keys[0].label();
                const panel = try Panel.create(ctx, dev.registry.storage.len, dev.layout_bytes[0..dev.layout_len], dev.game_windows[0..dev.game_window_count], toggle);
                dev.panel = panel;
                if (panel.layout_error) |err| {
                    dev.layout_hold = true;
                    dev.commands.logAs(.warn, .tune, switch (err) {
                        error.NotALayout => windows.file_name ++ " is not a version-2 or version-3 window layout (or is over 6 KiB)" ++ layout_kept,
                        error.OutOfMemory => windows.file_name ++ " is too deeply nested or escaped to read" ++ layout_kept,
                    });
                }
            }
            const panel = dev.panel.?;
            panel.want_touch = dev.touchLayout();
            panel.want_zoom = dev.uiZoom(ctx);
            if (!dev.panel_was_open) panel.sampleMouse(ctx);
            try panel.update(dev, ctx, dt);
        } else if (dev.panel_was_open) try dev.panel.?.close(ctx);
        dev.panel_was_open = dev.visible();
        // A drag or resize in progress holds the save back until it ends; a kept layout file waits for a reset or a save.
        if (dev.panel) |panel| if (panel.set.dirty and !panel.dragging() and !dev.layout_hold) {
            panel.set.dirty = false;
            dev.saveLayout(panel);
        };
    }

    /// Append the layer after the game's UI. The host prepared its contents before entering the game callbacks.
    pub fn frame(dev: *Dev, ctx: *const host.app.Context) ?host.gpu.Layer {
        if (!dev.rendering()) return null;
        if (dev.panel) |p| if (p.painted) return p.layer(ctx);
        return null;
    }

    pub fn disablePanel(dev: *Dev, ctx: *host.app.Context) void {
        dev.panel_disabled = true;
        dev.panel_open = false;
        dev.console_open = false;
        dev.console_toggle = false;
        dev.panel_was_open = false;
        if (dev.panel) |panel| {
            dev.disabled_press = panel.held;
            panel.close(ctx) catch |err|
                sdl.SDL_LogWarn(sdl.SDL_LOG_CATEGORY_APPLICATION, "GabKit dev tools panel cleanup: %s", @errorName(err).ptr);
            panel.destroy();
            dev.panel = null;
        }
    }

    /// Remove this instance's agent bindings and clear `dev.agent`. `ctx.dev` is cleared only while it points at this
    /// instance, so a game that already cleared it can still call this. Safe to call more than once.
    pub fn detach(dev: *Dev, ctx: *host.app.Context) void {
        agent_bridge.detach(dev, &ctx.agent);
        if (host.agent.control.logSink() == sinkLine) host.agent.control.setLogSink(null);
        if (ctx.dev == dev) ctx.dev = null;
        dev.agent = null;
    }

    /// Release an unattached instance and reset it to its initial state, so `init` and `attach` work again. The host
    /// detaches and releases attached instances at shutdown; a game that deinitializes earlier calls `detach` first.
    pub fn deinit(dev: *Dev) void {
        std.debug.assert(dev.agent == null);
        if (dev.override_storage) |storage| {
            storage.allocator.destroy(storage);
            dev.override_storage = null;
        }
        if (dev.panel) |panel| panel.destroy();
        dev.panel = null;
        if (dev.bookmark_state) |state| state.destroy();
        for (dev.game_windows[0..dev.game_window_count]) |w| dev.registry_allocator.?.free(w.rows.slots);
        dev.builtin_settings = .{};
        dev.freeRegistry();
        dev.* = .{};
    }

    fn freeRegistry(dev: *Dev) void {
        const allocator = dev.registry_allocator orelse return;
        allocator.free(dev.registry.storage);
        dev.registry = .{};
        dev.registry_allocator = null;
    }

    pub fn save(dev: *Dev) !void {
        const storage = dev.override_storage orelse return error.DevtoolsNotAttached;
        dev.apply();
        const stat = storage.cache.saveFile(&dev.registry, dir(), io, dev.path, &storage.bytes) catch |err| {
            if (err == error.OverridesChanged) dev.reload_pending = true;
            return err;
        };
        dev.reload_pending = false;
        if (dev.watch) |*watch| watch.acknowledgeWrite(stat);
    }

    fn consoleSave(ctx: *anyopaque) !void {
        const dev: *Dev = @ptrCast(@alignCast(ctx));
        try dev.save();
    }

    pub fn exportDiff(dev: *const Dev, path: []const u8) !void {
        try overrides.save(&dev.registry, dir(), io, path, .{ .format = .diff });
    }

    /// What a mark saved: its folder (valid until the next mark) and whether the World's state is in it.
    pub const Mark = struct { dir: []const u8, state: bool };

    /// Saves a play-test mark (docs/devtools.md "Play-test mark"): a new folder `<capture dir>/playtest/<time>-<note words>/`
    /// holding `mark.json` (the note, the time and what else was saved), `tunables.txt` (the tunables that differ from their
    /// defaults, as `exportDiff` writes them), `state.gkimg` (the rewind history as a repro file, when the engine keeps one)
    /// and `shot.png` (the next frame drawn, written by the host's `captureFrame`; not requested when a shot is already waiting). A failed
    /// state save is not an error: the manifest says why. A note is cut at 512 bytes.
    pub fn mark(dev: *Dev, text: []const u8) !Mark {
        const agent = dev.agent orelse return error.DevtoolsNotAttached;
        var note = std.mem.trim(u8, text, whitespace);
        if (note.len > mark_mod.note_bytes) {
            var cut: usize = mark_mod.note_bytes;
            while (cut != 0 and note[cut] & 0xc0 == 0x80) cut -= 1;
            note = note[0..cut];
        }
        const now = try utcNow();

        const base = std.fmt.bufPrint(&dev.mark_dir, "{s}/{s}", .{ agent.captureDir(), mark_mod.root }) catch return error.PathTooLong;
        try dir().createDirPath(io, base);
        var attempt: u8 = 1;
        var name_bytes: [mark_mod.name_bytes]u8 = undefined;
        const name, const folder = while (true) : (attempt += 1) {
            const name = mark_mod.folderName(&name_bytes, now, note, attempt);
            const full = std.fmt.bufPrint(dev.mark_dir[base.len..], "/{s}", .{name}) catch return error.PathTooLong;
            dir().createDir(io, dev.mark_dir[0 .. base.len + full.len], .default_dir) catch |err| switch (err) {
                error.PathAlreadyExists => if (attempt < 99) continue else return err,
                else => return err,
            };
            break .{ name, dev.mark_dir[0 .. base.len + full.len] };
        };

        var path: [mark_path_bytes + 32]u8 = undefined;
        try dev.exportDiff(std.fmt.bufPrint(&path, "{s}/{s}", .{ folder, mark_mod.tunables_file }) catch return error.PathTooLong);
        var changed: usize = 0;
        for (dev.registry.rows()) |*row| {
            if (row.changedValue(row.value())) changed += 1;
        }

        var state_error: ?[]const u8 = null;
        const saved_at: ?Saved = saved: {
            const history = dev.history orelse {
                state_error = "NoHistory";
                break :saved null;
            };
            const save_fn = history.save orelse {
                state_error = "NoHistory";
                break :saved null;
            };
            const file = std.fmt.bufPrint(&path, "{s}/{s}", .{ folder, mark_mod.state_file }) catch return error.PathTooLong;
            break :saved save_fn(history.userdata, file) catch |err| {
                state_error = @errorName(err);
                break :saved null;
            };
        };

        var shot_path: [mark_path_bytes]u8 = undefined;
        // A shot already waiting for this frame (a script's or `gk-ctl shot`) keeps its place: a second request would replace it.
        const shot = !agent.shot_pending and agent.requestCaptureShot(std.fmt.bufPrint(&shot_path, "{s}/{s}/{s}", .{ mark_mod.root, name, mark_mod.shot_file }) catch return error.PathTooLong) != null;

        var bytes: [4096]u8 = undefined;
        var w: std.Io.Writer = .fixed(&bytes);
        mark_mod.writeManifest(&w, .{
            .note = note,
            .time = now,
            .frame = agent.frame,
            .shot = shot,
            .state = saved_at != null,
            .state_error = state_error,
            .tick = if (saved_at) |at| at.tick else null,
            .offset = if (saved_at) |at| at.offset else null,
            .tunables_changed = changed,
        }) catch return error.MarkTooLarge;
        try dir().writeFile(io, .{ .sub_path = std.fmt.bufPrint(&path, "{s}/{s}", .{ folder, mark_mod.manifest_file }) catch return error.PathTooLong, .data = w.buffered() });
        if (dev.bookmark_state) |state| state.dirty = true;
        return .{ .dir = folder, .state = saved_at != null };
    }

    // ── bookmarks ───────────────────────────────────────────────────────────────────────────────

    fn bookmarkState(dev: *Dev) !*bookmarks.State {
        if (dev.bookmark_state) |state| return state;
        const allocator = dev.registry_allocator orelse return error.DevtoolsNotInitialized;
        dev.bookmark_state = try bookmarks.State.create(allocator);
        return dev.bookmark_state.?;
    }

    fn bookmarkInspector(dev: *const Dev) ?bookmarks.Inspector {
        const h = dev.history orelse return null;
        const run = h.inspect orelse return null;
        return .{ .userdata = h.userdata, .run = run };
    }

    /// Scans the capture directory's `world/` and `playtest/` folders again.
    pub fn bookmarkRefresh(dev: *Dev) void {
        const state = dev.bookmarkState() catch return;
        const agent = dev.agent orelse return;
        state.refresh(io, agent.captureDir(), dev.bookmarkInspector());
    }

    /// Saves the run's rewind history as a bookmark, `<capture dir>/world/NAME.gkimg` (what `gk-ctl history save NAME` writes) with
    /// a small file beside it that holds the tick and log position the game is at, so a jump comes back to this exact moment,
    /// live or in history. A bookmark of the same name is replaced. Returns that tick. `error.NoHistory` when the history is off.
    pub fn bookmarkSave(dev: *Dev, name: []const u8) !u64 {
        const agent = dev.agent orelse return error.DevtoolsNotAttached;
        if (!bookmarks.validName(name)) return error.InvalidName;
        const h = dev.history orelse return error.NoHistory;
        const save_fn = h.save orelse return error.NoHistory;
        var folder: [bookmarks.path_bytes]u8 = undefined;
        const base = std.fmt.bufPrint(&folder, "{s}/" ++ bookmarks.world_dir, .{agent.captureDir()}) catch return error.PathTooLong;
        try dir().createDirPath(io, base);
        var file: [bookmarks.path_bytes + 32]u8 = undefined;
        const image = std.fmt.bufPrint(&file, "{s}/{s}" ++ bookmarks.image_suffix, .{ base, name }) catch return error.PathTooLong;
        const at = try save_fn(h.userdata, image);
        var side: [bookmarks.path_bytes + 48]u8 = undefined;
        var json: [48]u8 = undefined;
        try dir().writeFile(io, .{
            .sub_path = std.fmt.bufPrint(&side, "{s}/{s}" ++ bookmarks.sidecar_suffix, .{ base, name }) catch return error.PathTooLong,
            .data = try bookmarks.writeSidecar(&json, at.tick, at.offset),
        });
        (try dev.bookmarkState()).dirty = true;
        return at.tick;
    }

    /// Writes a free bookmark name into `buf` and returns it: `bm-` and the UTC date and time, like `bm-20261210-140322`, with
    /// `-2`, `-3` and so on added when that name is taken. `error.DevtoolsNotAttached` before `attach`.
    pub fn bookmarkAutoName(dev: *Dev, buf: []u8) ![]const u8 {
        const agent = dev.agent orelse return error.DevtoolsNotAttached;
        const now = try utcNow();
        var path: [bookmarks.path_bytes + 64]u8 = undefined;
        var attempt: u8 = 1;
        while (attempt < 99) : (attempt += 1) {
            const name = if (attempt == 1)
                try std.fmt.bufPrint(buf, "bm-{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{ @as(u32, @intCast(@max(now.year, 0))), now.month, now.day, now.hour, now.minute, now.second })
            else
                try std.fmt.bufPrint(buf, "bm-{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}-{d}", .{ @as(u32, @intCast(@max(now.year, 0))), now.month, now.day, now.hour, now.minute, now.second, attempt });
            const image = std.fmt.bufPrint(&path, "{s}/" ++ bookmarks.world_dir ++ "/{s}" ++ bookmarks.image_suffix, .{ agent.captureDir(), name }) catch return error.PathTooLong;
            _ = dir().statFile(io, image, .{}) catch return name;
        }
        return error.PathTooLong;
    }

    /// Opens a bookmark or a play-test mark's state in the running game: the World, tick and seed become the file's and the
    /// history starts again from it, at the moment it was saved. Saved in history, the game is paused in history there (Play
    /// branches, like after Back); saved live, or from a file that records no position, it reaches the head and runs live,
    /// with the game's `restored` hook run, then pauses. Returns the tick, with a warning when the replay to the saved moment stopped
    /// early (the file loaded, and the game is at the World the replay reached). Nothing changes when the file is refused:
    /// `error.OtherLayout` for a file written by another build's World, `error.NoHistory` when the history is off,
    /// `error.NotFound` for an unknown name.
    pub fn bookmarkJump(dev: *Dev, name: []const u8) !bookmarks.Opened {
        return dev.bookmarkOpen(try dev.bookmarkTarget(name, null));
    }

    /// The entry called `name` after a new scan: of this kind, or any (a bookmark before a mark) when `kind` is null.
    fn bookmarkTarget(dev: *Dev, name: []const u8, kind: ?bookmarks.Kind) !*const bookmarks.Entry {
        const state = try dev.bookmarkState();
        dev.bookmarkRefresh();
        return (if (kind) |k| state.findKind(k, name) else state.find(name)) orelse error.NotFound;
    }

    fn bookmarkOpen(dev: *Dev, entry: *const bookmarks.Entry) !bookmarks.Opened {
        const h = dev.history orelse return error.NoHistory;
        const load_fn = h.load orelse return error.NoHistory;
        switch (entry.compat) {
            .other_layout => return error.OtherLayout,
            .unreadable => return error.NotAnImage,
            .unknown, .unchecked, .ok, .other_build => {},
        }
        return load_fn(h.userdata, entry.file(), entry.offset);
    }

    /// Deletes a bookmark's files. A play-test mark is a record of a play test and stays: `error.IsMark`.
    pub fn bookmarkDelete(dev: *Dev, name: []const u8) !void {
        try dev.bookmarkRemove(try dev.bookmarkTarget(name, null));
    }

    fn bookmarkRemove(dev: *Dev, entry: *const bookmarks.Entry) !void {
        if (entry.kind == .mark) return error.IsMark;
        const image = entry.file();
        try dir().deleteFile(io, image);
        var side: [bookmarks.path_bytes + 16]u8 = undefined;
        const stem = image[0 .. image.len - bookmarks.image_suffix.len];
        dir().deleteFile(io, std.fmt.bufPrint(&side, "{s}" ++ bookmarks.sidecar_suffix, .{stem}) catch return) catch {};
        (try dev.bookmarkState()).dirty = true;
    }

    /// One sentence for what went wrong, for the console and the window.
    pub fn bookmarkMessage(buf: []u8, err: anyerror, name: []const u8) []const u8 {
        const text = switch (err) {
            error.NoHistory => std.fmt.bufPrint(buf, "bookmarks need the rewind history (zig build dev, --gk-listen or --gk-history SECONDS)", .{}),
            error.InvalidName => std.fmt.bufPrint(buf, "bookmark names are letters, digits, - _ and . (at most {d} bytes)", .{bookmarks.name_bytes}),
            error.NotFound => std.fmt.bufPrint(buf, "no bookmark or mark named {s}", .{name}),
            error.OtherLayout => std.fmt.bufPrint(buf, "{s} is from another build: its World layout differs from this one, so it cannot load here; start the game with --gk-restore FILE to migrate it", .{name}),
            error.NotAnImage => std.fmt.bufPrint(buf, "{s} is not a World image this build reads", .{name}),
            error.BadHistory, error.LogTooLarge => std.fmt.bufPrint(buf, "{s} holds a history this run cannot take (damaged, or longer than the log ring)", .{name}),
            error.IsMark => std.fmt.bufPrint(buf, "{s} is a play-test mark: delete its folder by hand", .{name}),
            else => std.fmt.bufPrint(buf, "{s}: {s}", .{ name, @errorName(err) }),
        } catch return @errorName(err);
        return text;
    }

    /// Runs a bookmark action for the console and the window: logs the result, and keeps it as the window's status line.
    fn bookmarkDo(dev: *Dev, action: BookmarkAction, name: []const u8, kind: ?bookmarks.Kind) void {
        var line: [256]u8 = undefined;
        var auto: [40]u8 = undefined;
        const state = dev.bookmarkState() catch return;
        const result: anyerror!bookmarks.Opened = switch (action) {
            .save => blk: {
                const chosen = if (name.len != 0) name else dev.bookmarkAutoName(&auto) catch |err| break :blk err;
                const tick = dev.bookmarkSave(chosen) catch |err| break :blk err;
                dev.logAs(.info, .cmd, std.fmt.bufPrint(&line, "bookmark {s} saved at tick {d}", .{ chosen, tick }) catch "bookmark saved");
                state.setStatus("saved {s} at tick {d}", .{ chosen, tick });
                return;
            },
            .jump => blk: {
                const target = dev.bookmarkTarget(name, kind) catch |err| break :blk err;
                break :blk dev.bookmarkOpen(target);
            },
            .delete => blk: {
                const target = dev.bookmarkTarget(name, kind) catch |err| break :blk err;
                dev.bookmarkRemove(target) catch |err| break :blk err;
                dev.logAs(.info, .cmd, std.fmt.bufPrint(&line, "bookmark {s} deleted", .{name}) catch "bookmark deleted");
                state.setStatus("deleted {s}", .{name});
                return;
            },
        };
        if (result) |opened| {
            const tick = opened.tick;
            if (opened.warning) |why| {
                const text = std.fmt.bufPrint(&line, "bookmark {s} opened at tick {d}, but the replay to its saved moment stopped: {s}", .{ name, tick, why }) catch "bookmark opened, but the replay stopped";
                dev.logAs(.warn, .cmd, text);
                state.setStatus("{s}", .{text});
                return;
            }
            // A state saved in history comes back in history; one saved live is at the head of its run, live.
            const h = dev.history.?;
            if (h.in_history(h.userdata)) {
                dev.logAs(.info, .cmd, std.fmt.bufPrint(&line, "bookmark {s}: at tick {d}, paused in history; Play branches", .{ name, tick }) catch "bookmark opened");
                state.setStatus("opened {s} at tick {d}, paused in history", .{ name, tick });
            } else {
                dev.logAs(.info, .cmd, std.fmt.bufPrint(&line, "bookmark {s}: at tick {d}, the head of its run; the game is live and paused, Play continues", .{ name, tick }) catch "bookmark opened");
                state.setStatus("opened {s} at tick {d}, live and paused", .{ name, tick });
            }
        } else |err| {
            const text = bookmarkMessage(&line, err, name);
            dev.logAs(.@"error", .cmd, text);
            state.setStatus("{s}", .{text});
        }
    }

    const BookmarkAction = enum { save, jump, delete };

    /// The console's `bookmark save|jump|delete|list [NAME]`.
    fn addBookmarkCommand(dev: *Dev) void {
        dev.commands.add(.{
            .name = "bookmark",
            .doc = "Named states: save the run, jump to one (paused in history), delete one, or list them",
            .example = "bookmark save before-boss",
            .args = &.{
                .{ .name = "action", .type = "string", .choices = &.{ "save", "jump", "delete", "list" } },
                .{ .name = "name", .type = "string" },
            },
            .context = dev,
            .invoke = cmdBookmark,
            .passive = true,
        }) catch {};
    }

    fn cmdBookmark(context: ?*anyopaque, args: []const u8) anyerror!void {
        const dev: *Dev = @ptrCast(@alignCast(context.?));
        const text = std.mem.trim(u8, args, whitespace);
        const split = std.mem.indexOfAny(u8, text, whitespace) orelse text.len;
        const word = text[0..split];
        var name = std.mem.trim(u8, text[split..], whitespace);
        if (name.len >= 2 and name[0] == '"' and name[name.len - 1] == '"') name = name[1 .. name.len - 1];
        if (std.mem.eql(u8, word, "list")) return dev.bookmarkList();
        const action = std.meta.stringToEnum(BookmarkAction, word) orelse return error.UnknownBookmarkAction;
        if (action != .save and name.len == 0) return error.NameMissing;
        dev.bookmarkDo(action, name, null);
    }

    fn bookmarkList(dev: *Dev) void {
        const state = dev.bookmarkState() catch return;
        dev.bookmarkRefresh();
        if (state.len == 0) return dev.log("no bookmarks yet: bookmark save NAME");
        var line: [bookmarks.name_bytes + 200]u8 = undefined;
        for (state.list()) |*e| {
            var w: std.Io.Writer = .fixed(&line);
            w.print("{s}{s}", .{ if (e.kind == .mark) "mark " else "", e.name() }) catch {};
            if (e.tick) |t| w.print("  tick {d}", .{t}) catch {};
            if (e.compat != .ok) w.print("  ({s})", .{e.compat.describe()}) catch {};
            dev.log(w.buffered());
        }
        if (state.more != 0) dev.log("more files than the list holds; the newest are shown");
    }

    /// The Bookmarks window takes the slot that is not the game's (`game_window.window_slots`).
    fn addBookmarkWindow(dev: *Dev) void {
        if (dev.bookmark_window != 0) return;
        dev.bookmark_window = 1;
        dev.window("bookmarks", .{ .title = "Bookmarks", .rows = game_window.max_rows, .width = 400 }, dev, bookmarkRows) catch {
            dev.bookmark_window = 0;
            return;
        };
        // A click here opens or saves a state through the history, which is not a change the game's touch hook should hear of.
        dev.game_windows[dev.game_window_count - 1].passive = true;
    }

    /// The window's rows: the buttons, the delete switch, the last result, then the bookmarks and the marks, newest first.
    fn bookmarkRows(dev: *Dev, rows: *Rows) void {
        const state = dev.bookmarkState() catch return rows.text("Out of memory", .{});
        const live = dev.history != null and dev.history.?.load != null;
        if (!live) rows.text("History is off (--gk-history SECONDS)", .{});
        if (rows.button("Save bookmark")) dev.bookmarkDo(.save, "", null);
        if (rows.button("Save as... (console)")) {
            const line = "bookmark save ";
            @memcpy(dev.prompt_fill[0..line.len], line);
            dev.prompt_fill_len = line.len;
        }
        if (rows.button("Refresh")) state.dirty = true;
        if (rows.button(if (state.delete_on_click) "Delete mode: ON, click an entry" else "Delete mode: off")) state.delete_on_click = !state.delete_on_click;
        if (state.dirty) dev.bookmarkRefresh();
        if (state.status().len != 0) rows.text("{s}", .{state.status()});
        var clicked: ?usize = null;
        for ([_]bookmarks.Kind{ .bookmark, .mark }) |kind| {
            var first = true;
            for (state.list(), 0..) |*e, i| {
                if (e.kind != kind) continue;
                if (first) {
                    rows.text("{s}", .{if (kind == .bookmark) "Bookmarks (gk-ctl history save, Save bookmark)" else "Play-test marks (F8)"});
                    first = false;
                }
                var label: [bookmarks.name_bytes + 16]u8 = undefined;
                var w: std.Io.Writer = .fixed(&label);
                // The label is cut at `game_window.label_bytes`: leave room for the tick.
                var suffix: [16]u8 = undefined;
                const tail = if (e.tick) |t| std.fmt.bufPrint(&suffix, " @{d}", .{t}) catch "" else "";
                const room = game_window.label_bytes -| tail.len;
                w.print("{s}{s}", .{ e.name()[0..game_window.utf8Prefix(e.name(), room)], tail }) catch {};
                if (rows.button(w.buffered())) clicked = i;
                if (e.compat != .ok) rows.text("    {s}", .{e.compat.describe()});
            }
        }
        if (state.len == 0) rows.text("No bookmarks yet. Save one, or run: gk-ctl history save NAME", .{});
        if (state.more != 0) rows.text("{d} more files not listed", .{state.more});
        if (clicked) |i| {
            const e = &state.entries[i];
            var name: [bookmarks.name_bytes]u8 = undefined;
            @memcpy(name[0..e.name_len], e.name());
            dev.bookmarkDo(if (state.delete_on_click) .delete else .jump, name[0..e.name_len], e.kind);
        }
    }

    /// The console's `mark` command. A game's own command of that name registered before takes the name, and one registered
    /// after replaces this one (`command`).
    fn addMarkCommand(dev: *Dev) void {
        dev.commands.add(.{ .name = "mark", .doc = "Save a play-test mark: note, screenshot, state and changed tunables in one folder", .example = "mark too fast on wave 3", .args = &.{.{ .name = "note", .type = "string" }}, .context = dev, .invoke = cmdMark, .passive = true }) catch {};
    }

    fn markAndLog(dev: *Dev, note: []const u8) void {
        const saved = dev.mark(note) catch |err| return dev.logAs(.@"error", .cmd, @errorName(err));
        var line: [mark_path_bytes + 16]u8 = undefined;
        dev.logAs(.info, .cmd, std.fmt.bufPrint(&line, "mark saved: {s}", .{saved.dir}) catch "mark saved");
    }

    fn cmdMark(context: ?*anyopaque, args: []const u8) anyerror!void {
        const dev: *Dev = @ptrCast(@alignCast(context.?));
        var note = std.mem.trim(u8, args, whitespace);
        if (note.len >= 2 and note[0] == '"' and note[note.len - 1] == '"') note = note[1 .. note.len - 1];
        dev.markAndLog(note);
    }
} else Disabled;

/// What `Dev` is without `-Dagent-control`: every call is empty and no callback is referenced, so a game's dev code costs
/// nothing and allocates nothing. It is always declared so a test can check that.
pub const Disabled = struct {
    /// Does nothing in a build without live control. The other methods of this struct do the same, so a game compiles unchanged.
    pub inline fn init(_: *@This(), _: std.mem.Allocator, _: Options) !void {}
    pub inline fn setToggleKeys(_: *@This(), _: []const ToggleKey) !void {}
    pub inline fn window(_: *@This(), _: []const u8, _: WindowOptions, context: anytype, comptime _: fn (@TypeOf(context), *Rows) void) !void {}
    pub inline fn addMotions(_: *@This(), _: []const u8, _: *const host.ui.motion_bind.Motions) !void {}
    pub inline fn declareGroups(_: *@This(), _: []const []const u8) void {}
    pub inline fn deinit(_: *Dev) void {}
    pub fn addTunables(_: *@This(), comptime _: []const u8, _: anytype) !void {}
    pub inline fn attach(_: *@This(), _: *host.app.Context) !void {}
    pub inline fn detach(_: *@This(), _: *host.app.Context) void {}
    pub inline fn command(_: *@This(), comptime _: []const u8, comptime callback: anytype, _: console.ContextOf(callback), comptime _: console.Options) !void {}
    pub inline fn onTouch(_: *@This(), context: anytype, comptime _: fn (@TypeOf(context)) void) void {}
    pub inline fn log(_: *@This(), _: []const u8) void {}
    pub inline fn logAs(_: *@This(), _: logs.Severity, _: logs.Category, _: []const u8) void {}
    pub inline fn setBuildStatus(_: *@This(), _: u32, _: BuildState, _: []const u8) void {}
    pub inline fn onQuality(_: *@This(), context: anytype, comptime callback: fn (@TypeOf(context), u8) void) void {
        comptime _ = console.ContextOf(callback);
    }
    pub inline fn setQuality(_: *@This(), _: u8) void {}
    pub inline fn submit(_: *@This(), _: []const u8) !void {}
    pub inline fn save(_: *Dev) !void {}
    pub inline fn exportDiff(_: *const @This(), _: []const u8) !void {}
    /// What a mark saved. Without the dev tools nothing is saved: an empty folder and no state.
    pub const Mark = struct { dir: []const u8, state: bool };
    pub inline fn mark(_: *@This(), _: []const u8) !Mark {
        return .{ .dir = "", .state = false };
    }
    pub inline fn bookmarkSave(_: *@This(), _: []const u8) !u64 {
        return 0;
    }
    pub inline fn bookmarkJump(_: *@This(), _: []const u8) !bookmarks.Opened {
        return .{ .tick = 0 };
    }
    pub inline fn bookmarkDelete(_: *@This(), _: []const u8) !void {}
    pub inline fn frame(_: *@This(), _: *const host.app.Context) ?host.gpu.Layer {
        return null;
    }
};

test "devtools disabled stub: every bookmark call compiles and does nothing" {
    var d: Disabled = .{};
    try std.testing.expectEqual(@as(u64, 0), try d.bookmarkSave("a"));
    try std.testing.expectEqual(@as(u64, 0), (try d.bookmarkJump("a")).tick);
    try d.bookmarkDelete("a");
}

test "devtools app quality callback fires on a real change only and the tier stays in the dropdown's range" {
    if (!enabled) return error.SkipZigTest;
    const Probe = struct {
        calls: u32 = 0,
        last: u8 = 0,
        fn changed(p: *@This(), tier: u8) void {
            p.calls += 1;
            p.last = tier;
        }
    };
    var probe: Probe = .{};
    var dev: Dev = .{};
    dev.onQuality(&probe, Probe.changed);
    dev.setQuality(0); // The panel's creation selects Auto: not a change.
    try std.testing.expectEqual(@as(u32, 0), probe.calls);
    dev.setQuality(2);
    dev.setQuality(2);
    try std.testing.expectEqual(@as(u32, 1), probe.calls);
    try std.testing.expectEqual(@as(u8, 2), probe.last);
    dev.setQuality(200);
    try std.testing.expectEqual(@as(u8, quality_levels - 1), dev.quality_tier);
    try std.testing.expectEqual(@as(u32, 2), probe.calls);
}

test "devtools mark: the console command saves without a cut, history adds the state, a waiting shot stays, a game's mark replaces it" {
    if (!enabled) return error.SkipZigTest;
    const t = std.testing;
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    var out_dir: [128]u8 = undefined;
    var agent: host.agent.Agent = .{ .out_dir = try std.fmt.bufPrint(&out_dir, ".zig-cache/tmp/{s}", .{temp.sub_path}), .out_explicit = true };
    defer agent.deinit();
    var dev: Dev = .{};
    try dev.init(t.allocator, .{});
    defer dev.deinit();
    dev.agent = &agent;
    defer dev.agent = null;
    dev.addMarkCommand();

    const Hist = struct {
        befores: u32 = 0,
        writes: u32 = 0,
        fn before(u: *anyopaque) void {
            const h: *@This() = @ptrCast(@alignCast(u));
            h.befores += 1;
        }
        fn written(u: *anyopaque, _: bool) void {
            const h: *@This() = @ptrCast(@alignCast(u));
            h.writes += 1;
        }
        fn save(_: *anyopaque, file: []const u8) anyerror!bookmarks.Saved {
            try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = file, .data = "history" });
            return .{ .tick = 42, .offset = 420 };
        }
        fn back(_: *anyopaque, _: bool) void {}
        fn live(_: *anyopaque) void {}
        fn status(_: *anyopaque, _: []u8) []const u8 {
            return "";
        }
        fn held(_: *anyopaque) bool {
            return false;
        }
    };
    var hist: Hist = .{};
    dev.history = .{ .userdata = &hist, .back = Hist.back, .live = Hist.live, .status = Hist.status, .before = Hist.before, .written = Hist.written, .world = "", .in_history = Hist.held, .save = Hist.save };

    try dev.commands.submit("mark felt slow");
    dev.commands.drain(&dev.registry, dev.commandTouch());
    try t.expect(std.mem.startsWith(u8, dev.commands.recent(1), "mark saved: "));
    // Passive: the history's cut check never ran.
    try t.expectEqual(@as(u32, 0), hist.writes);
    const saved_dir = dev.commands.recent(1)["mark saved: ".len..];
    const rel = saved_dir[std.mem.indexOf(u8, saved_dir, "playtest/").?..];
    var path: [200]u8 = undefined;
    const manifest = try temp.dir.readFileAlloc(io, try std.fmt.bufPrint(&path, "{s}/mark.json", .{rel}), t.allocator, .limited(4096));
    defer t.allocator.free(manifest);
    try t.expect(std.mem.indexOf(u8, manifest, "\"note\":\"felt slow\"") != null);
    try t.expect(std.mem.indexOf(u8, manifest, "\"tick\":42,\"offset\":420,\"shot\":\"shot.png\",\"state\":\"state.gkimg\"") != null);
    const state = try temp.dir.readFileAlloc(io, try std.fmt.bufPrint(&path, "{s}/state.gkimg", .{rel}), t.allocator, .limited(64));
    defer t.allocator.free(state);
    try t.expectEqualStrings("history", state);

    // The shot of the first mark still waits for its frame: a second mark does not replace it.
    try t.expect(agent.shot_pending);
    const waiting = try t.allocator.dupe(u8, agent.shot_buf[0..agent.shot_len]);
    defer t.allocator.free(waiting);
    const second = try dev.mark("again");
    try t.expect(second.state);
    try t.expectEqualStrings(waiting, agent.shot_buf[0..agent.shot_len]);
    const rel2 = second.dir[std.mem.indexOf(u8, second.dir, "playtest/").?..];
    const manifest2 = try temp.dir.readFileAlloc(io, try std.fmt.bufPrint(&path, "{s}/mark.json", .{rel2}), t.allocator, .limited(4096));
    defer t.allocator.free(manifest2);
    try t.expect(std.mem.indexOf(u8, manifest2, "\"shot\":null") != null);

    // A game's own `mark` takes the console name after the built-in one was added.
    const Game = struct {
        called: u32 = 0,
        fn mark(g: *@This()) void {
            g.called += 1;
        }
    };
    var game: Game = .{};
    try dev.command("mark", Game.mark, &game, .{ .doc = "The game's mark." });
    try t.expectEqual(@as(usize, 1), dev.commands.command_count);
    try dev.commands.submit("mark");
    dev.commands.drain(&dev.registry, dev.commandTouch());
    try t.expectEqual(@as(u32, 1), game.called);
    try t.expectEqual(@as(u32, 1), hist.writes);
    try t.expectError(error.DuplicateCommand, dev.command("mark", Game.mark, &game, .{}));
    // The key and `Dev.mark` still work.
    _ = try dev.mark("");
}

/// A history that saves a text file, judges a file by its first byte (`L` another layout, `B` another build, `X` unreadable)
/// and records what it was asked to open.
const BookmarkHistory = struct {
    loaded: u32 = 0,
    last_file: [256]u8 = undefined,
    last_len: usize = 0,
    last_offset: ?u64 = null,
    cursor: u64 = 40,
    warning: ?[]const u8 = null,

    fn save(u: *anyopaque, file: []const u8) anyerror!bookmarks.Saved {
        const h: *@This() = @ptrCast(@alignCast(u));
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = file, .data = "image" });
        return .{ .tick = h.cursor, .offset = h.cursor * 10 };
    }
    fn inspect(_: *anyopaque, prefix: []const u8) bookmarks.Compat {
        if (prefix.len == 0) return .unreadable;
        return switch (prefix[0]) {
            'L' => .other_layout,
            'B' => .other_build,
            'X' => .unreadable,
            else => .ok,
        };
    }
    fn load(u: *anyopaque, file: []const u8, offset: ?u64) anyerror!bookmarks.Opened {
        const h: *@This() = @ptrCast(@alignCast(u));
        h.loaded += 1;
        @memcpy(h.last_file[0..file.len], file);
        h.last_len = file.len;
        h.last_offset = offset;
        return .{ .tick = if (offset) |o| o / 10 else 99, .warning = h.warning };
    }
    fn back(_: *anyopaque, _: bool) void {}
    fn live(_: *anyopaque) void {}
    fn before(_: *anyopaque) void {}
    fn written(_: *anyopaque, _: bool) void {}
    fn status(_: *anyopaque, _: []u8) []const u8 {
        return "";
    }
    fn held(_: *anyopaque) bool {
        return false;
    }
    fn attach(h: *@This(), dev: *Dev) void {
        dev.history = .{ .userdata = h, .back = back, .live = live, .status = status, .before = before, .written = written, .world = "", .in_history = held, .save = save, .inspect = inspect, .load = load };
    }
};

test "devtools bookmarks save, list, jump and delete, and say plainly when a file is from another build" {
    if (!enabled) return error.SkipZigTest;
    const t = std.testing;
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    var out_dir: [128]u8 = undefined;
    var agent: host.agent.Agent = .{ .out_dir = try std.fmt.bufPrint(&out_dir, ".zig-cache/tmp/{s}", .{temp.sub_path}), .out_explicit = true };
    defer agent.deinit();
    var dev: Dev = .{};
    try dev.init(t.allocator, .{});
    defer dev.deinit();
    dev.agent = &agent;
    defer dev.agent = null;
    dev.addBookmarkCommand();
    var hist: BookmarkHistory = .{};
    hist.attach(&dev);

    try t.expectEqual(@as(u64, 40), try dev.bookmarkSave("before-boss"));
    try t.expectError(error.InvalidName, dev.bookmarkSave("a b"));
    // The same file `gk-ctl history save` writes, and the tick beside it.
    const sidecar = try temp.dir.readFileAlloc(io, "world/before-boss.bookmark.json", t.allocator, .limited(64));
    defer t.allocator.free(sidecar);
    try t.expectEqualStrings("{\"tick\":40,\"offset\":400}\n", sidecar);
    _ = try temp.dir.statFile(io, "world/before-boss.gkimg", .{});

    // A file another build wrote, a file of another build with the same layout, and a damaged one; a play-test mark with a state.
    try temp.dir.writeFile(io, .{ .sub_path = "world/old.gkimg", .data = "Layout" });
    try temp.dir.writeFile(io, .{ .sub_path = "world/rebuilt.gkimg", .data = "Build" });
    try temp.dir.writeFile(io, .{ .sub_path = "world/junk.gkimg", .data = "Xx" });
    try temp.dir.writeFile(io, .{ .sub_path = "world/notes.txt", .data = "not listed" });
    hist.cursor = 55;
    const marked = try dev.mark("felt slow");
    try t.expect(marked.state);

    dev.bookmarkRefresh();
    const state = dev.bookmark_state.?;
    try t.expectEqual(@as(usize, 5), state.len);
    try t.expectEqual(bookmarks.Compat.ok, state.find("before-boss").?.compat);
    try t.expectEqual(@as(?u64, 40), state.find("before-boss").?.tick);
    try t.expectEqual(bookmarks.Compat.other_layout, state.find("old").?.compat);
    try t.expectEqual(bookmarks.Compat.other_build, state.find("rebuilt").?.compat);
    try t.expectEqual(bookmarks.Compat.unreadable, state.find("junk").?.compat);
    const mark_name = std.fs.path.basename(marked.dir);
    try t.expectEqual(bookmarks.Kind.mark, state.find(mark_name).?.kind);
    try t.expectEqual(@as(?u64, 55), state.find(mark_name).?.tick);
    try t.expectEqual(@as(?u64, 550), state.find(mark_name).?.offset);

    // A jump opens the file at the saved log position, through the engine.
    try t.expectEqual(@as(u64, 40), (try dev.bookmarkJump("before-boss")).tick);
    try t.expectEqual(@as(u32, 1), hist.loaded);
    try t.expectEqual(@as(?u64, 400), hist.last_offset);
    try t.expect(std.mem.endsWith(u8, hist.last_file[0..hist.last_len], "world/before-boss.gkimg"));
    // Same layout, another build: it opens.
    _ = try dev.bookmarkJump("rebuilt");
    try t.expectEqual(@as(u32, 2), hist.loaded);
    // Another layout or a damaged file: refused before the engine is asked.
    try t.expectError(error.OtherLayout, dev.bookmarkJump("old"));
    try t.expectError(error.NotAnImage, dev.bookmarkJump("junk"));
    try t.expectError(error.NotFound, dev.bookmarkJump("nothing"));
    try t.expectEqual(@as(u32, 2), hist.loaded);
    // A mark opens at its own position.
    _ = try dev.bookmarkJump(mark_name);
    try t.expectEqual(@as(?u64, 550), hist.last_offset);
    // A file that loaded but whose replay stopped early is an opened state with the reason, not an error.
    hist.warning = "a tick hook failed; the failure is held";
    try t.expectEqualStrings(hist.warning.?, (try dev.bookmarkJump("before-boss")).warning.?);
    dev.bookmarkDo(.jump, "before-boss", null);
    try t.expect(std.mem.indexOf(u8, dev.bookmark_state.?.status(), "stopped: a tick hook failed") != null);
    try t.expectEqual(logs.Severity.warn, dev.commands.ring.newest(0).?.severity);
    hist.warning = null;

    // The console says it in a sentence, with the way out.
    try dev.commands.submit("bookmark jump old");
    dev.commands.drain(&dev.registry, dev.commandTouch());
    const line = dev.commands.recent(1);
    try t.expect(std.mem.indexOf(u8, line, "old is from another build") != null);
    try t.expect(std.mem.indexOf(u8, line, "--gk-restore") != null);
    try dev.commands.submit("bookmark save from-console");
    dev.commands.drain(&dev.registry, dev.commandTouch());
    try t.expectEqualStrings("bookmark from-console saved at tick 55", dev.commands.recent(1));

    // Delete removes the image and its tick file; a mark stays.
    try dev.bookmarkDelete("before-boss");
    try t.expectError(error.FileNotFound, temp.dir.statFile(io, "world/before-boss.gkimg", .{}));
    try t.expectError(error.FileNotFound, temp.dir.statFile(io, "world/before-boss.bookmark.json", .{}));
    try t.expectError(error.IsMark, dev.bookmarkDelete(mark_name));
}

test "devtools bookmarks gk-ctl's action lists, saves, jumps and refuses a file from another build with a sentence" {
    if (!enabled) return error.SkipZigTest;
    const t = std.testing;
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    var out_dir: [128]u8 = undefined;
    var agent: host.agent.Agent = .{ .out_dir = try std.fmt.bufPrint(&out_dir, ".zig-cache/tmp/{s}", .{temp.sub_path}), .out_explicit = true };
    defer agent.deinit();
    var dev: Dev = .{};
    try dev.init(t.allocator, .{});
    defer dev.deinit();
    try agent_bridge.attach(&dev, &agent);
    dev.agent = &agent;
    defer dev.agent = null;
    var hist: BookmarkHistory = .{};
    hist.attach(&dev);
    try temp.dir.createDirPath(io, "world");
    try temp.dir.writeFile(io, .{ .sub_path = "world/old.gkimg", .data = "Layout" });

    const action = agent.findAction("playtest.bookmark").?;
    var buf: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try action.run(action.userdata, "{\"op\":\"save\",\"name\":\"first\"}", &out);
    try t.expectEqualStrings("{\"ok\":true,\"name\":\"first\",\"tick\":40}", out.buffered());
    out.end = 0;
    try action.run(action.userdata, "{\"op\":\"jump\",\"name\":\"first\"}", &out);
    try t.expectEqualStrings("{\"ok\":true,\"tick\":40,\"in_history\":false}", out.buffered());
    out.end = 0;
    try action.run(action.userdata, "{\"op\":\"jump\",\"name\":\"old\"}", &out);
    try t.expect(std.mem.indexOf(u8, out.buffered(), "\"ok\":false") != null);
    try t.expect(std.mem.indexOf(u8, out.buffered(), "old is from another build") != null);
    out.end = 0;
    try action.run(action.userdata, "", &out);
    try t.expect(std.mem.indexOf(u8, out.buffered(), "\"name\":\"old\",\"kind\":\"bookmark\",\"tick\":null,\"offset\":null,\"compat\":\"other_layout\",\"loadable\":false") != null);
    try t.expect(std.mem.indexOf(u8, out.buffered(), "\"name\":\"first\",\"kind\":\"bookmark\",\"tick\":40,\"offset\":400,\"compat\":\"ok\",\"loadable\":true") != null);
    hist.warning = "a tick hook failed; the failure is held";
    out.end = 0;
    try action.run(action.userdata, "{\"op\":\"jump\",\"name\":\"first\"}", &out);
    try t.expectEqualStrings("{\"ok\":true,\"tick\":40,\"in_history\":false,\"warning\":\"a tick hook failed; the failure is held\"}", out.buffered());
    try t.expectEqual(@as(u32, 2), hist.loaded);
    agent_bridge.detach(&dev, &agent);
}

test "devtools bookmarks the window allocates nothing while the list is open and unchanged" {
    if (!enabled) return error.SkipZigTest;
    const t = std.testing;
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    var out_dir: [128]u8 = undefined;
    var agent: host.agent.Agent = .{ .out_dir = try std.fmt.bufPrint(&out_dir, ".zig-cache/tmp/{s}", .{temp.sub_path}), .out_explicit = true };
    defer agent.deinit();
    var counting = t.FailingAllocator.init(t.allocator, .{});
    var dev: Dev = .{};
    try dev.init(counting.allocator(), .{});
    defer dev.deinit();
    dev.agent = &agent;
    defer dev.agent = null;
    var hist: BookmarkHistory = .{};
    hist.attach(&dev);
    _ = try dev.bookmarkSave("one");
    _ = try dev.bookmarkSave("two");
    try temp.dir.writeFile(io, .{ .sub_path = "world/other.gkimg", .data = "Layout" });

    const slots = try t.allocator.alloc(game_window.Slot, game_window.max_rows);
    defer t.allocator.free(slots);
    var rows: Rows = .{ .slots = slots };
    rows.begin();
    dev.bookmarkRows(&rows);
    rows.end();
    // Three bookmarks, one of them from another build with its explanation, under their heading.
    var buttons: usize = 0;
    var text_other = false;
    for (rows.slots[0..rows.len]) |slot| {
        if (slot.shape == .button) buttons += 1;
        if (std.mem.indexOf(u8, slot.line(), "from another build") != null) text_other = true;
    }
    try t.expectEqual(@as(usize, 4 + 3), buttons); // Save, Save as, Refresh, Delete mode and the three bookmarks
    try t.expect(text_other);

    const before = counting.alloc_index;
    for (0..200) |_| {
        rows.begin();
        dev.bookmarkRows(&rows);
        rows.end();
    }
    try t.expectEqual(before, counting.alloc_index);
}

test "devtools app build slot follows the watcher's status file and logs a failure once" {
    if (!enabled) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tio = std.testing.io;
    var dev: Dev = .{};
    dev.build_poll.start(tmp.dir, "status.zon");
    var now: u64 = 0;
    const step = build_status.poll_interval_ns;
    dev.pollBuildStatus(now); // no file yet
    try std.testing.expectEqual(BuildState.none, dev.build_state);
    try std.testing.expectEqual(@as(usize, 0), dev.commands.ring.len());

    now += step;
    try tmp.dir.writeFile(tio, .{ .sub_path = "status.zon", .data = ".{ .build = 4, .ok = false, .errors = .{ .{ .file = \"src/a.zig\", .line = 7, .column = 1, .message = \"boom\" } }, .building = false }\n" });
    dev.pollBuildStatus(now);
    try std.testing.expectEqual(@as(u32, 4), dev.build_number);
    try std.testing.expectEqual(BuildState.failed, dev.build_state);
    try std.testing.expectEqualStrings("src/a.zig:7: boom", dev.build_detail[0..dev.build_detail_len]);
    try std.testing.expectEqual(@as(usize, 1), dev.commands.ring.len());
    try std.testing.expect(dev.failed);
    try std.testing.expectEqualStrings("src/a.zig:7: boom", dev.fail_text[0..dev.fail_len]);
    const entry = dev.commands.ring.newest(0).?;
    try std.testing.expectEqual(logs.Severity.@"error", entry.severity);
    try std.testing.expectEqual(logs.Category.build, entry.category);
    try std.testing.expectEqualStrings("build 4 failed: src/a.zig:7: boom", entry.text());

    // A rebuild in flight shows the next number and logs nothing.
    now += step;
    try tmp.dir.writeFile(tio, .{ .sub_path = "status.zon", .data = ".{ .build = 4, .ok = false, .errors = .{ .{ .file = \"src/a.zig\", .line = 7, .column = 1, .message = \"boom\" } }, .building = true }\n" });
    dev.pollBuildStatus(now);
    try std.testing.expectEqual(@as(u32, 5), dev.build_number);
    try std.testing.expectEqual(BuildState.building, dev.build_state);
    try std.testing.expectEqual(@as(usize, 1), dev.commands.ring.len());
    try std.testing.expect(dev.failed); // the banner stays until a good build

    // A malformed file leaves the slot as it was and warns once.
    now += step;
    try tmp.dir.writeFile(tio, .{ .sub_path = "status.zon", .data = ".{ .build = " });
    dev.pollBuildStatus(now);
    now += step;
    try tmp.dir.writeFile(tio, .{ .sub_path = "status.zon", .data = ".{ .build = 99999" });
    dev.pollBuildStatus(now);
    try std.testing.expectEqual(@as(u32, 5), dev.build_number);
    try std.testing.expectEqual(BuildState.building, dev.build_state);
    try std.testing.expectEqual(@as(usize, 2), dev.commands.ring.len());
    try std.testing.expectEqual(logs.Severity.warn, dev.commands.ring.newest(0).?.severity);

    // The next good file is read again; a removed one changes nothing.
    now += step;
    try tmp.dir.writeFile(tio, .{ .sub_path = "status.zon", .data = ".{ .build = 5, .ok = true, .errors = .{}, .building = false }\n" });
    dev.pollBuildStatus(now);
    try std.testing.expectEqual(BuildState.ok, dev.build_state);
    try std.testing.expect(!dev.failed);
    try std.testing.expect(dev.buildBanner(.{ 800, 600 }) == null);
    try std.testing.expectEqualStrings("build 5 ok", dev.commands.ring.newest(0).?.text());
    now += step;
    try tmp.dir.deleteFile(tio, "status.zon");
    dev.pollBuildStatus(now);
    try std.testing.expectEqual(BuildState.ok, dev.build_state);
}

test "devtools windows a disabled game window never references its callback and allocates nothing" {
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var dev: Disabled = .{};
    var game: u32 = 0;
    try dev.init(counter.allocator(), .{ .toggle_keys = &.{ .f1, .ctrl_p } });
    // Analysing this function would stop the build: the stub takes it as a comptime value and drops it.
    try dev.window("director", .{ .title = "Director", .rows = 24 }, &game, struct {
        fn draw(_: *u32, _: *Rows) void {
            @compileError("a disabled dev window must not reference its callback");
        }
    }.draw);
    try std.testing.expectEqual(@as(usize, 0), counter.alloc_index);
    try std.testing.expectEqual(@as(usize, 0), @sizeOf(Disabled));
}
