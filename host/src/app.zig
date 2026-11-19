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

pub const Metrics = struct {
    pixels: [2]f32,
    window: [2]f32,
    pixel_density: f32,
    display_scale: f32,
    safe: [4]f32,

    pub fn apply(metrics: Metrics, tree: *const ui.tree.Tree) ui.tree.Tree.View {
        var view = ui.layout.defaultView(tree, metrics.pixels);
        view.safe = metrics.safe;
        return view;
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
    back,
    text: []const u8,
    editing: struct { text: []const u8, start: i32, length: i32 },
    pointer_down: input.Vec2,
    pointer_move: input.Snapshot,
    pointer_up: input.Snapshot,
    pointer_cancel,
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

/// Game supplies config and the init, event, tick, frame and quit methods.
/// Event payloads are borrowed for the duration of the callback.
pub fn Callbacks(comptime Game: type) type {
    return struct {
        const State = struct {
            game: Game = undefined,
            ctx: Context,
            clock: Clock,
            life: Lifecycle = .{},
        };

        pub fn run(argc: c_int, argv: [*][*:0]u8) c_int {
            return sdl.SDL_EnterAppMainCallbacks(argc, @ptrCast(argv), init, iterate, event, quit);
        }

        pub fn exportMobile() void {
            @export(&init, .{ .name = "SDL_AppInit" });
            @export(&iterate, .{ .name = "SDL_AppIterate" });
            @export(&event, .{ .name = "SDL_AppEvent" });
            @export(&quit, .{ .name = "SDL_AppQuit" });
        }

        fn initialize(argc: c_int, argv: [*c][*c]u8) !*State {
            const config: Config = Game.config;
            if (config.hz == 0 or config.max_catch_up == 0 or config.width <= 0 or config.height <= 0)
                return error.InvalidAppConfig;
            if (builtin.abi.isAndroid()) {
                _ = sdl.SDL_SetHint(sdl.SDL_HINT_ANDROID_TRAP_BACK_BUTTON, "1");
                _ = sdl.SDL_SetHint(sdl.SDL_HINT_ANDROID_BLOCK_ON_PAUSE, "0");
            }
            _ = sdl.SDL_SetHint(sdl.SDL_HINT_MOUSE_TOUCH_EVENTS, "0");
            _ = sdl.SDL_SetHint(sdl.SDL_HINT_TOUCH_MOUSE_EVENTS, "0");
            if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
            const window = sdl.SDL_CreateWindow(config.title, config.width, config.height, sdl.SDL_WINDOW_RESIZABLE | sdl.SDL_WINDOW_HIGH_PIXEL_DENSITY) orelse return error.WindowInit;
            errdefer sdl.SDL_DestroyWindow(window);
            var device = host.gpu.Device.init() catch |failure| {
                sdl.SDL_Log("GabKit GPU startup: %s", sdl.SDL_GetError());
                _ = sdl.SDL_ShowSimpleMessageBox(sdl.SDL_MESSAGEBOX_ERROR, "Graphics unavailable", sdl.SDL_GetError(), window);
                return failure;
            };
            errdefer device.deinit();
            if (!sdl.SDL_ClaimWindowForGPUDevice(device.handle, window)) return error.SwapchainInit;
            errdefer sdl.SDL_ReleaseWindowFromGPUDevice(device.handle, window);

            const a = std.heap.c_allocator;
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
            };
            try state.game.init(&state.ctx, argv[0..@intCast(argc)]);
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
            return life.active;
        }

        fn advance(state: *State) !void {
            const ctx = &state.ctx;
            if (ctx.stop) return;
            if (!try synchronizeLifecycle(state)) {
                // Desktop callbacks may keep running when the platform has no blocking pump.
                sdl.SDL_Delay(16);
                return;
            }
            if (ctx.stop) return;
            const now = sdl.SDL_GetTicksNS();
            const step = state.clock.advance(now);
            const dt = 1 / @as(f32, @floatFromInt(state.clock.hz));
            _ = ctx.pointer.pollLongPress(seconds(now -| ctx.origin));
            for (0..step.ticks) |_| {
                try state.game.tick(ctx, dt);
                if (ctx.stop) return;
            }
            try state.game.frame(ctx, step.alpha);
        }

        fn event(raw: ?*anyopaque, e: [*c]sdl.SDL_Event) callconv(.c) sdl.SDL_AppResult {
            if (e[0].type == sdl.SDL_EVENT_QUIT or e[0].type == sdl.SDL_EVENT_TERMINATING)
                return sdl.SDL_APP_SUCCESS;
            const state: *State = @ptrCast(@alignCast(raw orelse return sdl.SDL_APP_CONTINUE));
            switch (e[0].type) {
                sdl.SDL_EVENT_WILL_ENTER_BACKGROUND, sdl.SDL_EVENT_DID_ENTER_BACKGROUND => state.life.pauseApp(),
                sdl.SDL_EVENT_DID_ENTER_FOREGROUND => state.life.resumeApp(),
                sdl.SDL_EVENT_LOW_MEMORY => state.life.lowMemory(),
                else => if (sdl.SDL_IsMainThread()) {
                    const active = synchronizeLifecycle(state) catch |failure| return report(failure);
                    if (active and !state.ctx.stop)
                        dispatch(state, @ptrCast(e)) catch |failure| return report(failure);
                },
            }
            return sdl.SDL_APP_CONTINUE;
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
            _ = result;
            if (raw) |ptr| {
                const state: *State = @ptrCast(@alignCast(ptr));
                const ctx = &state.ctx;
                state.game.quit(ctx);
                sdl.SDL_ReleaseWindowFromGPUDevice(ctx.device.handle, ctx.window);
                ctx.device.deinit();
                sdl.SDL_DestroyWindow(ctx.window);
                std.heap.c_allocator.destroy(state);
            }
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
    return sdl.SDL_APP_FAILURE;
}

test {
    _ = @import("clock.zig");
}
