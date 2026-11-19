const std = @import("std");
const builtin = @import("builtin");
const host = @import("../root.zig");
const sdl = host.sdl;
const input = host.input;
const ui = host.ui;
const Clock = @import("clock.zig").Clock;
const Lifecycle = @import("clock.zig").Lifecycle;

pub const Config = struct {
    title: [:0]const u8,
    org: [:0]const u8 = "GabKit",
    app_name: ?[:0]const u8 = null,
    app_version: []const u8 = "unknown",
    pre_init: ?*const fn (*const PreInitContext) anyerror!void = null,
    init_flags: sdl.SDL_InitFlags = 0,
    asset_root: []const u8 = "",
    width: c_int = 540,
    height: c_int = 1080,
    hz: u16 = 60,
    max_catch_up: u8 = 5,
    input_policy: input.Config = .{
        .max_tap_distance = 12,
        .max_tap_time = 0.35,
        .min_swipe_distance = 24,
        .max_swipe_time = 0.5,
        .move_threshold = 64,
    },
};

pub const PreInitContext = struct {
    config: *const Config,
    argv: [][*c]u8,
};

pub const Metrics = struct {
    pixels: [2]f32,
    window: [2]f32,
    pixel_density: f32,
    display_scale: f32,
    safe: [4]f32,
    /// Calibrated drawable DPI, if supplied by the platform integration.
    screen_dpi: ?f32 = null,

    pub fn apply(metrics: Metrics, tree: *const ui.tree.Tree) ui.tree.Tree.View {
        return metrics.applyWithScaler(tree, null);
    }

    pub fn applyWithScaler(metrics: Metrics, tree: *const ui.tree.Tree, scaler: ?ui.schema.CanvasScaler) ui.tree.Tree.View {
        var view = ui.layout.defaultView(tree, metrics.pixels);
        view.safe = metrics.safe;
        view.scaler = scaler;
        view.screen_dpi = metrics.screen_dpi orelse estimateScreenDpi(metrics.display_scale);
        return view;
    }

    fn estimateScreenDpi(display_scale: f32) ?f32 {
        // SDL combines display content scale and the window's drawable pixel density.
        const baseline: f32 = if (builtin.abi.isAndroid()) 160 else if (builtin.os.tag == .ios) 163 else 96;
        const dpi = baseline * display_scale;
        return if (std.math.isFinite(dpi) and dpi > 0) dpi else null;
    }

    fn fetch(window: *sdl.SDL_Window) !Metrics {
        var w: c_int = 0;
        var h: c_int = 0;
        var pw: c_int = 0;
        var ph: c_int = 0;
        var safe: sdl.SDL_Rect = undefined;
        if (!sdl.SDL_GetWindowSize(window, &w, &h) or
            !sdl.SDL_GetWindowSizeInPixels(window, &pw, &ph) or
            !sdl.SDL_GetWindowSafeArea(window, &safe)) return error.WindowMetrics;
        if (w <= 0 or h <= 0 or pw <= 0 or ph <= 0) return error.WindowMetrics;
        const sx = asFloat(pw) / asFloat(w);
        const sy = asFloat(ph) / asFloat(h);
        return .{
            .window = .{ asFloat(w), asFloat(h) },
            .pixels = .{ asFloat(pw), asFloat(ph) },
            .pixel_density = sdl.SDL_GetWindowPixelDensity(window),
            .display_scale = sdl.SDL_GetWindowDisplayScale(window),
            .safe = .{
                @max(0, asFloat(safe.x) * sx),
                @max(0, asFloat(safe.y) * sy),
                @max(0, asFloat(w - safe.x - safe.w) * sx),
                @max(0, asFloat(h - safe.y - safe.h) * sy),
            },
        };
    }
};

fn asFloat(n: c_int) f32 {
    return @floatFromInt(n);
}

pub const Event = union(enum) {
    resized: Metrics,
    background,
    foreground,
    low_memory,
    terminating,
    back,
    text: []const u8,
    editing: struct { text: []const u8, start: i32, length: i32 },
    pointer_down: input.Vec2,
    pointer_move: input.Snapshot,
    pointer_up: input.Snapshot,
    pointer_cancel,
    long_press: input.Snapshot,
    sdl: *const sdl.SDL_Event,
};

const Pointer = union(enum) {
    mouse: sdl.SDL_MouseID,
    touch: struct { device: sdl.SDL_TouchID, finger: sdl.SDL_FingerID },
};

pub const Context = struct {
    window: *sdl.SDL_Window,
    device: host.gpu.Device,
    metrics: Metrics,
    pointer: input.Tracker,
    origin: u64,
    active_pointer: ?Pointer = null,
    stop: bool = false,

    pub fn startText(ctx: *Context, area: ?sdl.SDL_Rect, cursor: c_int) !void {
        if (area) |rect| if (!sdl.SDL_SetTextInputArea(ctx.window, &rect, cursor)) return error.TextInputArea;
        if (!sdl.SDL_StartTextInput(ctx.window)) return error.TextInput;
    }

    pub fn stopText(ctx: *Context) !void {
        if (!sdl.SDL_StopTextInput(ctx.window)) return error.TextInput;
    }
};

const DeferredEvent = struct {
    event: sdl.SDL_Event,
    bytes: [1024]u8 = undefined,
    offsets: [32]?u16 = undefined,
    used: u16 = 0,

    fn capture(e: *const sdl.SDL_Event) !DeferredEvent {
        var pending: DeferredEvent = .{ .event = e.* };
        switch (e.type) {
            sdl.SDL_EVENT_TEXT_INPUT => try pending.save(0, e.text.text),
            sdl.SDL_EVENT_TEXT_EDITING => try pending.save(0, e.edit.text),
            sdl.SDL_EVENT_TEXT_EDITING_CANDIDATES => try pending.saveList(e.edit_candidates.candidates, e.edit_candidates.num_candidates),
            sdl.SDL_EVENT_CLIPBOARD_UPDATE => try pending.saveList(e.clipboard.mime_types, e.clipboard.num_mime_types),
            sdl.SDL_EVENT_DROP_BEGIN, sdl.SDL_EVENT_DROP_FILE, sdl.SDL_EVENT_DROP_TEXT, sdl.SDL_EVENT_DROP_COMPLETE, sdl.SDL_EVENT_DROP_POSITION => {
                try pending.save(0, e.drop.source);
                try pending.save(1, e.drop.data);
            },
            else => {},
        }
        return pending;
    }

    fn save(pending: *DeferredEvent, index: usize, ptr: [*c]const u8) !void {
        if (ptr == null) {
            pending.offsets[index] = null;
            return;
        }
        const available = pending.bytes[pending.used..];
        var len: usize = 0;
        while (len < available.len and ptr[len] != 0) : (len += 1) {}
        if (len == available.len) return error.DeferredEventTooLarge;
        @memcpy(available[0 .. len + 1], ptr[0 .. len + 1]);
        pending.offsets[index] = pending.used;
        pending.used += @intCast(len + 1);
    }

    fn saveList(pending: *DeferredEvent, list: [*c]const [*c]const u8, count: i32) !void {
        if (list == null) return;
        if (count < 0 or count > pending.offsets.len) return error.DeferredEventTooLarge;
        for (0..@as(usize, @intCast(count))) |i| try pending.save(i, list[i]);
    }

    fn string(pending: *const DeferredEvent, index: usize) [*c]const u8 {
        return if (pending.offsets[index]) |offset| &pending.bytes[offset] else null;
    }

    fn restore(pending: *DeferredEvent, strings: *[33][*c]const u8) *const sdl.SDL_Event {
        const e = &pending.event;
        switch (e.type) {
            sdl.SDL_EVENT_TEXT_INPUT => e.text.text = pending.string(0),
            sdl.SDL_EVENT_TEXT_EDITING => e.edit.text = pending.string(0),
            sdl.SDL_EVENT_TEXT_EDITING_CANDIDATES => if (e.edit_candidates.candidates != null) {
                const len: usize = @intCast(e.edit_candidates.num_candidates);
                for (strings[0..len], 0..) |*ptr, i| ptr.* = pending.string(i);
                strings[len] = null;
                e.edit_candidates.candidates = strings;
            },
            sdl.SDL_EVENT_CLIPBOARD_UPDATE => if (e.clipboard.mime_types != null) {
                const len: usize = @intCast(e.clipboard.num_mime_types);
                for (strings[0..len], 0..) |*ptr, i| ptr.* = pending.string(i);
                strings[len] = null;
                e.clipboard.mime_types = strings;
            },
            sdl.SDL_EVENT_DROP_BEGIN, sdl.SDL_EVENT_DROP_FILE, sdl.SDL_EVENT_DROP_TEXT, sdl.SDL_EVENT_DROP_COMPLETE, sdl.SDL_EVENT_DROP_POSITION => {
                e.drop.source = pending.string(0);
                e.drop.data = pending.string(1);
            },
            else => {},
        }
        return e;
    }
};

const DeferredEvents = struct {
    mutex: *sdl.SDL_Mutex,
    events: [64]DeferredEvent = undefined,
    head: usize = 0,
    count: usize = 0,
    overflow: Overflow = .{},

    const Overflow = struct {
        missed: bool = false,
        full: bool = false,
        background: bool = false,
        active: ?bool = null,
        low_memory: bool = false,
        terminating: bool = false,
        quit: bool = false,
    };

    const Item = union(enum) { event: DeferredEvent, overflow: Overflow };

    fn push(queue: *DeferredEvents, event: *const sdl.SDL_Event) void {
        sdl.SDL_LockMutex(queue.mutex);
        defer sdl.SDL_UnlockMutex(queue.mutex);
        if (!queue.overflow.full and queue.count < queue.events.len) {
            if (DeferredEvent.capture(event)) |pending| {
                queue.events[(queue.head + queue.count) % queue.events.len] = pending;
                queue.count += 1;
            } else |_| {
                queue.overflow.missed = true;
            }
            return;
        }
        // Preserve the older input before applying overflow lifecycle signals.
        queue.overflow.full = true;
        switch (event.type) {
            sdl.SDL_EVENT_WILL_ENTER_BACKGROUND, sdl.SDL_EVENT_DID_ENTER_BACKGROUND => {
                queue.overflow.background = true;
                queue.overflow.active = false;
            },
            sdl.SDL_EVENT_DID_ENTER_FOREGROUND => queue.overflow.active = true,
            sdl.SDL_EVENT_LOW_MEMORY => queue.overflow.low_memory = true,
            sdl.SDL_EVENT_TERMINATING => queue.overflow.terminating = true,
            sdl.SDL_EVENT_QUIT => queue.overflow.quit = true,
            else => queue.overflow.missed = true,
        }
    }

    fn pop(queue: *DeferredEvents) ?Item {
        sdl.SDL_LockMutex(queue.mutex);
        defer sdl.SDL_UnlockMutex(queue.mutex);
        if (queue.count == 0) {
            const overflow = queue.overflow;
            queue.overflow = .{};
            return if (overflow.full or overflow.missed) .{ .overflow = overflow } else null;
        }
        const event = queue.events[queue.head];
        queue.head = (queue.head + 1) % queue.events.len;
        queue.count -= 1;
        return .{ .event = event };
    }
};

/// Game supplies config and the init, event, tick, frame and quit methods.
/// Event payloads are borrowed for the duration of the callback.
pub fn Callbacks(comptime Game: type) type {
    return struct {
        const State = struct {
            game: Game = undefined,
            ctx: Context,
            clock: Clock,
            life: Lifecycle = .{},
            deferred: DeferredEvents,
            minimized: bool = false,
            occluded: bool = false,
        };

        pub fn run(argc: c_int, argv: [*c][*c]u8) c_int {
            return sdl.SDL_EnterAppMainCallbacks(argc, argv, init, iterate, event, quit);
        }

        pub fn exportMobile() void {
            @export(&init, .{ .name = "SDL_AppInit" });
            @export(&iterate, .{ .name = "SDL_AppIterate" });
            @export(&event, .{ .name = "SDL_AppEvent" });
            @export(&quit, .{ .name = "SDL_AppQuit" });
        }

        fn initialize(argc: c_int, argv: [*c][*c]u8) !*State {
            const config: Config = Game.config;
            const args = argv[0..@intCast(argc)];
            const pre_init_result: anyerror!void = if (config.pre_init) |pre_init| pre_init(&.{ .config = &config, .argv = args }) else {};
            host.crash.init(config.org, config.app_name orelse config.title, config.app_version) catch |failure| {
                sdl.SDL_Log("GabKit crash setup: %s", @errorName(failure).ptr);
            };
            try pre_init_result;
            if (config.hz == 0 or config.max_catch_up == 0 or config.width <= 0 or config.height <= 0)
                return error.InvalidAppConfig;
            if (builtin.abi.isAndroid()) {
                _ = sdl.SDL_SetHint(sdl.SDL_HINT_ANDROID_TRAP_BACK_BUTTON, "1");
                _ = sdl.SDL_SetHint(sdl.SDL_HINT_ANDROID_BLOCK_ON_PAUSE, "0");
            }
            _ = sdl.SDL_SetHint(sdl.SDL_HINT_MOUSE_TOUCH_EVENTS, "0");
            _ = sdl.SDL_SetHint(sdl.SDL_HINT_TOUCH_MOUSE_EVENTS, "0");
            if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO | config.init_flags)) return error.SdlInit;
            try host.assets.init(config.asset_root);
            const window = sdl.SDL_CreateWindow(config.title, config.width, config.height, sdl.SDL_WINDOW_RESIZABLE | sdl.SDL_WINDOW_HIGH_PIXEL_DENSITY) orelse return error.WindowInit;
            errdefer sdl.SDL_DestroyWindow(window);
            var device = host.gpu.Device.init() catch |failure| {
                sdl.SDL_Log("GabKit GPU startup: %s", sdl.SDL_GetError());
                _ = sdl.SDL_ShowSimpleMessageBox(sdl.SDL_MESSAGEBOX_ERROR, "Graphics unavailable", sdl.SDL_GetError(), window);
                return failure;
            };
            errdefer device.deinit();
            host.crash.refreshModules();
            if (!sdl.SDL_ClaimWindowForGPUDevice(device.handle, window)) return error.SwapchainInit;
            errdefer sdl.SDL_ReleaseWindowFromGPUDevice(device.handle, window);

            const a = std.heap.c_allocator;
            const mutex = sdl.SDL_CreateMutex() orelse return error.EventQueueInit;
            errdefer sdl.SDL_DestroyMutex(mutex);
            const state = try a.create(State);
            errdefer a.destroy(state);
            state.* = .{
                .ctx = .{
                    .window = window,
                    .device = device,
                    .metrics = try Metrics.fetch(window),
                    .pointer = .init(config.input_policy),
                    .origin = sdl.SDL_GetTicksNS(),
                },
                .clock = .{ .hz = config.hz, .max_catch_up = config.max_catch_up },
                .deferred = .{ .mutex = mutex },
            };
            try state.game.init(&state.ctx, args);
            return state;
        }

        fn init(out: [*c]?*anyopaque, argc: c_int, argv: [*c][*c]u8) callconv(.c) sdl.SDL_AppResult {
            out[0] = null;
            out[0] = initialize(argc, argv) catch |failure| return report(failure);
            return sdl.SDL_APP_CONTINUE;
        }

        fn iterate(raw: ?*anyopaque) callconv(.c) sdl.SDL_AppResult {
            const state: *State = @ptrCast(@alignCast(raw orelse return sdl.SDL_APP_FAILURE));
            advance(state) catch |failure| return report(failure);
            return if (state.ctx.stop) sdl.SDL_APP_SUCCESS else sdl.SDL_APP_CONTINUE;
        }

        fn synchronizeLifecycle(state: *State) !bool {
            const life = state.life.poll();
            const ctx = &state.ctx;
            if (life.suspended) {
                state.clock.reset();
                try cancelPointer(state);
                try state.game.event(ctx, .background);
            }
            if (life.low_memory) try state.game.event(ctx, .low_memory);
            if (life.resumed) {
                ctx.metrics = try Metrics.fetch(ctx.window);
                try state.game.event(ctx, .{ .resized = ctx.metrics });
                try state.game.event(ctx, .foreground);
            }
            if (life.terminating) {
                ctx.stop = true;
                try state.game.event(ctx, .terminating);
            }
            return life.active;
        }

        fn advance(state: *State) !void {
            try drainDeferred(state);
            const ctx = &state.ctx;
            if (ctx.stop) return;
            if (!try synchronizeLifecycle(state) or state.minimized or state.occluded) {
                // Desktop callbacks may keep running when the platform has no blocking pump.
                sdl.SDL_Delay(16);
                return;
            }
            if (ctx.stop) return;
            const now = sdl.SDL_GetTicksNS();
            const step = state.clock.advance(now);
            const dt = 1 / @as(f32, @floatFromInt(state.clock.hz));
            const time = seconds(now -| ctx.origin);
            if (ctx.pointer.pollLongPress(time)) {
                var snapshot = ctx.pointer.peek(ctx.pointer.last, time);
                snapshot.type = .long_press;
                try state.game.event(ctx, .{ .long_press = snapshot });
                if (ctx.stop) return;
            }
            for (0..step.ticks) |_| {
                try state.game.tick(ctx, dt);
                if (ctx.stop) return;
            }
            try state.game.frame(ctx, step.alpha);
        }

        fn event(raw: ?*anyopaque, e: [*c]sdl.SDL_Event) callconv(.c) sdl.SDL_AppResult {
            const state: *State = @ptrCast(@alignCast(raw orelse return sdl.SDL_APP_CONTINUE));
            const main_thread = sdl.SDL_IsMainThread();
            handleEvent(state, @ptrCast(e), main_thread) catch |failure| return report(failure);
            // Android queues QUIT just before TERMINATING. Stay in the callback loop for the latter.
            if (builtin.abi.isAndroid() and e[0].type == sdl.SDL_EVENT_QUIT) return sdl.SDL_APP_CONTINUE;
            return if (main_thread and state.ctx.stop) sdl.SDL_APP_SUCCESS else sdl.SDL_APP_CONTINUE;
        }

        fn handleEvent(state: *State, e: *const sdl.SDL_Event, main_thread: bool) !void {
            if (!main_thread) {
                // SDL's lifecycle watcher drains queued input on the producer thread first.
                state.deferred.push(e);
                return;
            }
            try drainDeferred(state);
            try handleMainEvent(state, e);
        }

        fn drainDeferred(state: *State) !void {
            while (state.deferred.pop()) |item| switch (item) {
                .event => |saved| {
                    var pending = saved;
                    var strings: [33][*c]const u8 = undefined;
                    try handleMainEvent(state, pending.restore(&strings));
                },
                .overflow => |overflow| {
                    if (overflow.missed)
                        sdl.SDL_LogWarn(sdl.SDL_LOG_CATEGORY_INPUT, "GabKit deferred SDL event queue or payload exceeded its capacity");
                    if (overflow.background) state.life.pauseApp();
                    if (overflow.low_memory) state.life.lowMemory();
                    if (overflow.active == true) state.life.resumeApp();
                    if (overflow.terminating) state.life.terminate();
                    if (overflow.quit) state.ctx.stop = true;
                    _ = try synchronizeLifecycle(state);
                },
            };
        }

        fn recordLifecycle(state: *State, kind: u32) bool {
            switch (kind) {
                sdl.SDL_EVENT_WILL_ENTER_BACKGROUND, sdl.SDL_EVENT_DID_ENTER_BACKGROUND => state.life.pauseApp(),
                sdl.SDL_EVENT_DID_ENTER_FOREGROUND => state.life.resumeApp(),
                sdl.SDL_EVENT_LOW_MEMORY => state.life.lowMemory(),
                sdl.SDL_EVENT_TERMINATING => state.life.terminate(),
                else => return false,
            }
            return true;
        }

        fn handleMainEvent(state: *State, e: *const sdl.SDL_Event) !void {
            if (recordLifecycle(state, e.type)) {
                _ = try synchronizeLifecycle(state);
                return;
            }
            switch (e.type) {
                sdl.SDL_EVENT_QUIT => state.ctx.stop = true,
                sdl.SDL_EVENT_WINDOW_MINIMIZED,
                sdl.SDL_EVENT_WINDOW_OCCLUDED,
                sdl.SDL_EVENT_WINDOW_RESTORED,
                sdl.SDL_EVENT_WINDOW_MAXIMIZED,
                sdl.SDL_EVENT_WINDOW_EXPOSED,
                => {
                    if (e.window.windowID == sdl.SDL_GetWindowID(state.ctx.window))
                        try updateVisibility(state, e.type);
                },
                else => if (try synchronizeLifecycle(state) and !state.ctx.stop) try dispatch(state, e),
            }
        }

        fn updateVisibility(state: *State, kind: u32) !void {
            switch (kind) {
                sdl.SDL_EVENT_WINDOW_MINIMIZED, sdl.SDL_EVENT_WINDOW_OCCLUDED => {
                    if (kind == sdl.SDL_EVENT_WINDOW_MINIMIZED) state.minimized = true else state.occluded = true;
                    state.clock.reset();
                    try cancelPointer(state);
                },
                sdl.SDL_EVENT_WINDOW_RESTORED, sdl.SDL_EVENT_WINDOW_MAXIMIZED => {
                    state.minimized = false;
                    state.occluded = false;
                },
                sdl.SDL_EVENT_WINDOW_EXPOSED => state.occluded = false,
                else => unreachable,
            }
        }

        fn dispatch(state: *State, e: *const sdl.SDL_Event) !void {
            const ctx = &state.ctx;
            switch (e.type) {
                sdl.SDL_EVENT_WINDOW_RESIZED, sdl.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED, sdl.SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED, sdl.SDL_EVENT_WINDOW_SAFE_AREA_CHANGED => {
                    ctx.metrics = try Metrics.fetch(ctx.window);
                    try state.game.event(ctx, .{ .resized = ctx.metrics });
                },
                sdl.SDL_EVENT_WINDOW_FOCUS_LOST => try cancelPointer(state),
                sdl.SDL_EVENT_KEY_DOWN => {
                    if (e.key.key == sdl.SDLK_AC_BACK and !e.key.repeat)
                        try state.game.event(ctx, .back)
                    else
                        try state.game.event(ctx, .{ .sdl = e });
                },
                sdl.SDL_EVENT_TEXT_INPUT => try state.game.event(ctx, .{ .text = std.mem.span(e.text.text) }),
                sdl.SDL_EVENT_TEXT_EDITING => try state.game.event(ctx, .{ .editing = .{
                    .text = std.mem.span(e.edit.text),
                    .start = e.edit.start,
                    .length = e.edit.length,
                } }),
                sdl.SDL_EVENT_MOUSE_BUTTON_DOWN, sdl.SDL_EVENT_MOUSE_BUTTON_UP => {
                    if (e.button.button != sdl.SDL_BUTTON_LEFT or e.button.which == sdl.SDL_TOUCH_MOUSEID) return;
                    try pointerEvent(state, .{ .mouse = e.button.which }, if (e.type == sdl.SDL_EVENT_MOUSE_BUTTON_DOWN) .down else .up, mousePosition(ctx.metrics, e.button.x, e.button.y), e.button.timestamp);
                },
                sdl.SDL_EVENT_MOUSE_MOTION => {
                    if (e.motion.which == sdl.SDL_TOUCH_MOUSEID) return;
                    try pointerEvent(state, .{ .mouse = e.motion.which }, .move, mousePosition(ctx.metrics, e.motion.x, e.motion.y), e.motion.timestamp);
                },
                sdl.SDL_EVENT_FINGER_DOWN, sdl.SDL_EVENT_FINGER_UP, sdl.SDL_EVENT_FINGER_MOTION, sdl.SDL_EVENT_FINGER_CANCELED => {
                    if (e.tfinger.touchID == sdl.SDL_MOUSE_TOUCHID) return;
                    try pointerEvent(state, .{ .touch = .{ .device = e.tfinger.touchID, .finger = e.tfinger.fingerID } }, switch (e.type) {
                        sdl.SDL_EVENT_FINGER_DOWN => .down,
                        sdl.SDL_EVENT_FINGER_UP => .up,
                        sdl.SDL_EVENT_FINGER_CANCELED => .cancel,
                        else => .move,
                    }, .{ .x = e.tfinger.x * ctx.metrics.pixels[0], .y = e.tfinger.y * ctx.metrics.pixels[1] }, e.tfinger.timestamp);
                },
                else => try state.game.event(ctx, .{ .sdl = e }),
            }
        }

        fn pointerEvent(state: *State, id: Pointer, action: enum { down, move, up, cancel }, pos: input.Vec2, time: u64) !void {
            const ctx = &state.ctx;
            const t = seconds(time -| ctx.origin);
            if (action == .down) {
                if (ctx.active_pointer != null) return;
                ctx.active_pointer = id;
                ctx.pointer.down(pos, t, false);
                try state.game.event(ctx, .{ .pointer_down = pos });
                return;
            }
            if (!std.meta.eql(ctx.active_pointer orelse return, id)) return;
            switch (action) {
                .down => unreachable,
                .move => try state.game.event(ctx, .{ .pointer_move = ctx.pointer.peek(pos, t) }),
                .up => {
                    ctx.active_pointer = null;
                    try state.game.event(ctx, .{ .pointer_up = ctx.pointer.up(pos, t) });
                },
                .cancel => try cancelPointer(state),
            }
        }

        fn cancelPointer(state: *State) !void {
            if (state.ctx.active_pointer == null) return;
            state.ctx.active_pointer = null;
            state.ctx.pointer.cancel();
            try state.game.event(&state.ctx, .pointer_cancel);
        }

        fn quit(raw: ?*anyopaque, result: sdl.SDL_AppResult) callconv(.c) void {
            if (result == sdl.SDL_APP_FAILURE) host.crash.callbackFailure(error.SdlCallbackFailure);
            if (raw) |ptr| {
                const state: *State = @ptrCast(@alignCast(ptr));
                const ctx = &state.ctx;
                drainDeferred(state) catch |failure| {
                    _ = report(failure);
                };
                _ = synchronizeLifecycle(state) catch |failure| logged: {
                    _ = report(failure);
                    break :logged false;
                };
                state.game.quit(ctx);
                sdl.SDL_ReleaseWindowFromGPUDevice(ctx.device.handle, ctx.window);
                ctx.device.deinit();
                sdl.SDL_DestroyWindow(ctx.window);
                sdl.SDL_DestroyMutex(state.deferred.mutex);
                std.heap.c_allocator.destroy(state);
            }
            host.assets.deinit();
            host.crash.deinit();
            // SDL calls SDL_Quit after the callback returns.
        }
    };
}

fn mousePosition(m: Metrics, x: f32, y: f32) input.Vec2 {
    return .{ .x = x * m.pixels[0] / m.window[0], .y = y * m.pixels[1] / m.window[1] };
}

fn seconds(ns: u64) f32 {
    return @floatCast(@as(f64, @floatFromInt(ns)) / std.time.ns_per_s);
}

fn report(failure: anyerror) sdl.SDL_AppResult {
    sdl.SDL_Log("GabKit host: %s: %s", @errorName(failure).ptr, sdl.SDL_GetError());
    host.crash.callbackFailure(failure);
    return sdl.SDL_APP_FAILURE;
}

test {
    _ = @import("clock.zig");
}

test "SDL callbacks deliver lifecycle events before returning and route only the active pointer" {
    const Fake = struct {
        const Tag = std.meta.Tag(Event);
        var log: [24]Tag = undefined;
        var len: usize = 0;
        var frames: usize = 0;
        var position: input.Vec2 = undefined;
        var gesture: input.InputType = .none;
        var first_text_byte: u8 = 0;

        pub fn event(_: *@This(), _: *Context, payload: Event) !void {
            log[len] = payload;
            len += 1;
            if (payload == .pointer_down) position = payload.pointer_down;
            if (payload == .long_press) gesture = payload.long_press.type;
            if (payload == .text) first_text_byte = payload.text[0];
        }
        pub fn tick(_: *@This(), _: *Context, _: f32) !void {}
        pub fn frame(_: *@This(), _: *Context, _: f32) !void {
            frames += 1;
        }
    };
    const C = Callbacks(Fake);
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, "offscreen", sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    const window = sdl.SDL_CreateWindow("Lifecycle test", 128, 64, sdl.SDL_WINDOW_HIDDEN) orelse return error.WindowInit;
    defer sdl.SDL_DestroyWindow(window);

    const mutex = sdl.SDL_CreateMutex() orelse return error.EventQueueInit;
    defer sdl.SDL_DestroyMutex(mutex);
    var state: C.State = .{
        .deferred = .{ .mutex = mutex },
        .game = .{},
        .ctx = .{
            .window = window,
            .device = undefined,
            .metrics = try Metrics.fetch(window),
            .pointer = .init(.{
                .max_tap_distance = 12,
                .max_tap_time = 0.35,
                .min_swipe_distance = 24,
                .max_swipe_time = 0.5,
                .move_threshold = 64,
                .long_press_time = 0.01,
            }),
            .origin = 0,
        },
        .clock = .{ .hz = 60, .max_catch_up = 4 },
    };
    var e: sdl.SDL_Event = .{ .tfinger = .{
        .type = sdl.SDL_EVENT_FINGER_DOWN,
        .touchID = 3,
        .fingerID = 5,
        .x = 0.5,
        .y = 0.25,
    } };
    try std.testing.expectEqual(@as(sdl.SDL_AppResult, sdl.SDL_APP_CONTINUE), C.event(&state, &e));
    try std.testing.expectEqual(input.Vec2{ .x = 64, .y = 16 }, Fake.position);
    e.tfinger.type = sdl.SDL_EVENT_FINGER_MOTION;
    e.tfinger.fingerID = 6;
    _ = C.event(&state, &e);
    e.tfinger.fingerID = 5;
    _ = C.event(&state, &e);
    e.type = sdl.SDL_EVENT_WILL_ENTER_BACKGROUND;
    _ = C.event(&state, &e);
    try std.testing.expectEqualSlices(Fake.Tag, &.{ .pointer_down, .pointer_move, .pointer_cancel, .background }, Fake.log[0..Fake.len]);
    try std.testing.expect(!state.ctx.pointer.pressed);
    e.type = sdl.SDL_EVENT_DID_ENTER_BACKGROUND;
    _ = C.event(&state, &e);
    e = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .key = sdl.SDLK_AC_BACK } };
    _ = C.event(&state, &e);
    e.type = sdl.SDL_EVENT_LOW_MEMORY;
    _ = C.event(&state, &e);
    try std.testing.expectEqual(Fake.Tag.low_memory, Fake.log[Fake.len - 1]);
    try std.testing.expectEqual(5, Fake.len);
    e = .{ .window = .{ .type = sdl.SDL_EVENT_WINDOW_OCCLUDED, .windowID = sdl.SDL_GetWindowID(window) } };
    _ = C.event(&state, &e);
    try std.testing.expect(state.occluded);
    e.type = sdl.SDL_EVENT_WINDOW_EXPOSED;
    _ = C.event(&state, &e);
    try std.testing.expect(!state.occluded);
    e.type = sdl.SDL_EVENT_DID_ENTER_FOREGROUND;
    _ = C.event(&state, &e);
    e = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .key = sdl.SDLK_AC_BACK } };
    _ = C.event(&state, &e);
    e = .{ .window = .{ .type = sdl.SDL_EVENT_WINDOW_MINIMIZED, .windowID = sdl.SDL_GetWindowID(window) } };
    _ = C.event(&state, &e);
    _ = C.iterate(&state);
    try std.testing.expectEqual(0, Fake.frames);
    e.type = sdl.SDL_EVENT_WINDOW_RESTORED;
    _ = C.event(&state, &e);
    _ = C.iterate(&state);
    try std.testing.expectEqual(1, Fake.frames);

    e = .{ .tfinger = .{ .type = sdl.SDL_EVENT_FINGER_DOWN, .touchID = 3, .fingerID = 5 } };
    _ = C.event(&state, &e);
    sdl.SDL_Delay(12);
    _ = C.iterate(&state);
    _ = C.iterate(&state);
    try std.testing.expectEqual(.long_press, Fake.gesture);
    e.type = sdl.SDL_EVENT_FINGER_UP;
    _ = C.event(&state, &e);

    var text: [1:0]u8 = .{'x'};
    e = .{ .text = .{ .type = sdl.SDL_EVENT_TEXT_INPUT, .text = &text } };
    try C.handleEvent(&state, &e, false);
    text[0] = 'y';
    e = .{ .tfinger = .{ .type = sdl.SDL_EVENT_FINGER_MOTION } };
    for (1..state.deferred.events.len) |_| try C.handleEvent(&state, &e, false);
    e.type = sdl.SDL_EVENT_WILL_ENTER_BACKGROUND;
    try C.handleEvent(&state, &e, false);
    e.type = sdl.SDL_EVENT_LOW_MEMORY;
    try C.handleEvent(&state, &e, false);
    try std.testing.expectEqual(11, Fake.len);
    _ = C.iterate(&state);
    try std.testing.expectEqual('x', Fake.first_text_byte);
    e.type = sdl.SDL_EVENT_TERMINATING;
    try std.testing.expectEqual(@as(sdl.SDL_AppResult, sdl.SDL_APP_SUCCESS), C.event(&state, &e));
    try std.testing.expectEqualSlices(Fake.Tag, &.{ .resized, .foreground, .back, .pointer_down, .long_press, .pointer_up, .text, .background, .low_memory, .terminating }, Fake.log[5..Fake.len]);
}
