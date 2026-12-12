const std = @import("std");
const builtin = @import("builtin");
const host = @import("../root.zig");
const environ_fix = @import("environ_fix.zig");
const sdl = host.sdl;
const input = host.input;
const ui = host.ui;
const Clock = @import("clock.zig").Clock;
const Lifecycle = @import("clock.zig").Lifecycle;
const agent = @import("agent/agent.zig");
const device_presets = @import("device_presets.zig");
const sdl_android = @import("../sdl_android.zig");
const sdl_ios = @import("../sdl_ios.zig");
const hostlog = @import("log.zig");
const perf_hint = @import("perf_hint.zig");
const devtools = host.devtools;
const gk_clock = @import("gk_clock");

/// Settings that only Android reads. Other platforms ignore them.
pub const AndroidConfig = struct {
    /// Window buffers at this fraction of the screen's pixels (0.5 to 1), scaled up by the display hardware. 1, the default, is
    /// off. Layout units, touch and the safe area do not change; text and thin lines get softer. docs/host.md "Surface scale".
    surface_scale: f32 = 1,
};

/// Changes `Config.android.surface_scale` while the game runs, for example from a graphics preset. Main thread. A no-op off Android.
pub fn setSurfaceScale(scale: f32) void {
    host.surface.applyScale(scale);
}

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
    /// The tick rate (Hz, like `--gk-fixed-step`) a script, recording or capture run forces, instead of `hz`: a game
    /// that scripts or benches at another rate than it plays at declares it here. `--gk-fixed-step N` overrides it;
    /// live play and a run that forces no step are unchanged. Null: `hz`. Not zero.
    fixed_step: ?u16 = null,
    max_catch_up: u8 = 5,
    /// Deliver `Event.hover`, `Event.hover_leave` and `Event.wheel`. Off by default: a game that does not ask sees
    /// no mouse motion without a button, and mouse wheel and window-leave stay raw `Event.sdl`.
    hover_and_wheel: bool = false,
    /// Opt in to the wading clip (`Scene3d.clip_height`, docs/3d.md "Wading clip"): one clip float per vertex on every 3D draw, off by default.
    wading_clip: bool = false,
    /// Deliver `Event.secondary_down` for the right mouse button (a context menu). Off by default: the right button is
    /// dropped, as before.
    secondary_button: bool = false,
    /// Also deliver right and middle button presses and releases as raw SDL events.
    raw_mouse_buttons: bool = false,
    /// Deliver `Event.alt_tap` when Alt is pressed and released with nothing in between (the menu bar's key). Off by
    /// default.
    alt_tap: bool = false,
    /// Multi-finger input (docs/host.md "Fingers"): deliver `Event.finger` for every contact and keep `ctx.fingers`. Null,
    /// the default, leaves every pointer path and event exactly as without the feature.
    fingers: ?FingerConfig = null,
    /// The calendar clock (docs/clock.md): deliver `Event.clock` with the device's clocks at the first frame, at every return
    /// to the foreground and every `period_s`. Null, the default, delivers none.
    clock: ?ClockConfig = null,
    /// Key that toggles the profiler overlay (`host.profiler.overlay`) when the profiler is compiled in. The key is
    /// consumed. 0, the default, leaves every key to the game (`gk-ctl profile show` still works): a game that draws
    /// the overlay opts in, for example with `sdl.SDLK_F3`.
    profiler_key: sdl.SDL_Keycode = 0,
    profiler: host.profiler.Config = .{},
    /// Battery and thermal sampling (`host.power.status()`, `gk-ctl get power`); docs/host.md "Device power and thermal".
    power: host.power.Config = .{},
    /// Vibration (`host.haptics.play`, `gk-ctl get haptics`); docs/host.md "Haptics". Android needs `Identity.vibrate`.
    haptics: host.haptics.Config = .{},
    /// Read how the app's main process ended since the last launch (`host.exit_info`, `gk-ctl get exit`) and log it, Android 11 and newer; docs/analytics.md "Vendor kills and ANRs". False skips the one binder call at start.
    exit_info: bool = true,
    /// Settings that only an Android build reads, such as the surface scale (docs/host.md "Surface scale").
    android: AndroidConfig = .{},
    /// Frame cap in Hz (`host.power.setFrameCap`); 0 is the display rate. Null: 60 on Android and iOS, the display rate
    /// on desktop. A mobile game that wants the old uncapped behaviour sets 0.
    frame_cap_hz: ?u16 = null,
    /// While a GPU measurement is on (`gk-ctl profile gpu-sync-on` or `uncap-on`, docs/dev-loop.md "Measuring GPU time") present with
    /// IMMEDIATE or MAILBOX instead of vsync, so the GPU does not clock down between frames and the pass times stay honest. Profiler builds on a
    /// desktop only; nothing changes while no measurement is on. False keeps the game's present mode. A game that sets its own present
    /// mode or composition with `SDL_SetGPUSwapchainParameters` tells `host.gpu.gpu_clock.noteGamePresent`, so the host restores that.
    uncap_when_measuring: bool = true,
    /// The engine App's `gpu.Drawer` options (`engine.render` passes them to `Drawer.init`), for example
    /// `.render = .{ .linear = true }`. Ignored by `host.app.Callbacks` games, which make their own Drawer.
    render: host.gpu.Options = .{},
    /// Override the game allocator. Debug defaults to a checked allocator and other builds use libc.
    gpa: ?std.mem.Allocator = null,
    /// The freeze watchdog (docs/host.md "Freeze watchdog"): on by default in every build, off for `--gk-script` and
    /// `--gk-headless` runs.
    watchdog: host.watchdog.Config = .{},
    /// The engine's rewind history (D1, docs/dev-loop.md "Rewind"): desktop dev builds only, ignored elsewhere. Null turns it
    /// off. On by default under the `zig build dev` watcher or with `--gk-listen`; `--gk-history SECONDS` overrides the depth.
    history: ?HistoryConfig = .{},
    input_policy: input.Config = .{
        .max_tap_distance = 12,
        .max_tap_time = 0.35,
        .min_swipe_distance = 24,
        .max_swipe_time = 0.5,
        .move_threshold = 64,
    },
};

/// `Config.clock`: the calendar clock input (docs/clock.md).
pub const ClockConfig = struct {
    /// Seconds between samples while the app runs. One is also raised at the first frame and at every return to the
    /// foreground.
    period_s: u32 = 60,
    /// What a driven run (`Context.driven`: a script, a recording or a given seed) and a fixed-step run (`--gk-fixed-step`,
    /// `--gk-capture`) get instead of the device's clocks, once at the start, so they repeat on any date: 2025-01-01 00:00 UTC.
    driven: gk_clock.Sample = .{ .unix_s = 1_735_689_600, .boot_s = 0, .boot_id = 1 },
};

/// `Config.fingers`.
pub const FingerConfig = struct {
    /// The left mouse button is a finger with `device = .mouse`. A pen contact is a `.touch` finger either way.
    mouse: bool = true,
    /// Which contact is the UI pointer, the one that raises the legacy `pointer_*` events.
    ui_pointer: UiPointer = .first_contact,

    pub const UiPointer = enum {
        /// The first contact while no other is the UI pointer, as without `Config.fingers`.
        first_contact,
        /// The first contact that `ctx.setFingerCapture`'s predicate claims: a finger it refuses never becomes the UI
        /// pointer (a joystick finger does not block a UI tap). Without a predicate this is `.first_contact`.
        captured,
    };
};

/// `Config.history`. The defaults are the host package's build options `-Dhistory-seconds` (30) and `-Dhistory-mb` (256),
/// which `host.addGame` takes as `HostOptions.history_seconds` and `history_mb`.
pub const HistoryConfig = struct {
    /// How far back a rewind reaches: one World image a second, at most this many.
    seconds: u16 = host_options.history_seconds,
    /// The most bytes the ring of World images may take; a big World gets fewer images (at least 2).
    max_bytes: usize = host_options.history_bytes,
    /// The input log ring, allocated once; when it is full the oldest image goes, never an allocation.
    log_bytes: usize = 16 << 20,
};
const host_options = @import("host_options");

pub const PreInitContext = struct {
    config: *const Config,
    argv: [][*c]u8,
};

/// Fake safe insets from `--gk-safe-area` or `--gk-device`, or the live `safe_area` and `device` commands of a build with
/// agent control (docs/host.md "Fake safe area and device presets"). It replaces the platform's safe area in every
/// `Metrics` fetch, including the one a real SAFE_AREA_CHANGED triggers. Desktop only, and never from a `Config` field.
pub const SafeOverride = struct {
    pub const Source = enum { safe_area, device };
    source: Source,
    /// Left, top, right, bottom in window points.
    insets: [4]f32,
    /// The device's gesture insets in window points, zero without a device (approximate, and nothing reads them yet).
    gesture: [4]f32 = .{ 0, 0, 0, 0 },
    device: ?device_presets.Selection = null,
    /// The device's DPI per window point; `screen_dpi` is this times the drawable pixels per point.
    dpi_per_point: ?f32 = null,

    /// `insets` (explicit) win over the device's.
    pub fn init(device: ?device_presets.Selection, insets: ?[4]f32) ?SafeOverride {
        const r = if (device) |d| device_presets.resolve(d) else null;
        if (r == null and insets == null) return null;
        return .{
            .source = if (insets != null) .safe_area else .device,
            .insets = insets orelse r.?.safe,
            .gesture = if (r) |x| x.gesture else .{ 0, 0, 0, 0 },
            .device = device,
            .dpi_per_point = if (r) |x| x.dpi_per_point else null,
        };
    }

    /// `fake safe area 0,44,0,34 (--gk-device iphone_x)`
    pub fn describe(o: SafeOverride, buf: []u8) [:0]const u8 {
        var w: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
        w.print("gk: fake safe area {d},{d},{d},{d} (", .{ o.insets[0], o.insets[1], o.insets[2], o.insets[3] }) catch {};
        if (o.device) |d| w.print("--gk-device {f}{s}", .{ d, if (o.source == .safe_area) ", insets from --gk-safe-area" else "" }) catch {} else w.writeAll("--gk-safe-area") catch {};
        w.writeAll(")") catch {};
        buf[w.end] = 0;
        return buf[0..w.end :0];
    }
};

/// The `SDL_HINT_ORIENTATIONS` value for a manifest `screenOrientation` (`Identity.orientation`), null for `unspecified` or a
/// name it does not know. SDL's `setOrientationBis` turns both landscape names into the user-landscape request (sensor), one
/// into a fixed landscape, `Portrait` into a fixed portrait and `Portrait PortraitUpsideDown` into the user-portrait request.
pub fn orientationHint(orientation: []const u8) ?[:0]const u8 {
    const names = [_]struct { []const u8, [:0]const u8 }{
        .{ "portrait", "Portrait" },
        .{ "landscape", "LandscapeLeft" },
        .{ "sensorPortrait", "Portrait PortraitUpsideDown" },
        .{ "sensorLandscape", "LandscapeLeft LandscapeRight" },
    };
    for (names) |entry| if (std.mem.eql(u8, entry[0], orientation)) return entry[1];
    return null;
}

/// SDL re-requests an orientation from its resizable window, overriding the manifest's. On Android the hint is set from the
/// identity before the window exists, unless the game already set it (in `pre_init`, or `SDL_ORIENTATIONS` in the environment).
fn applyOrientationHint(orientation: []const u8, android: bool) void {
    if (!android) return;
    const hint = orientationHint(orientation) orelse return;
    if (sdl.SDL_GetHint(sdl.SDL_HINT_ORIENTATIONS) != null) return;
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_ORIENTATIONS, hint.ptr);
}

/// The `SDL_INIT_*` flags of the subsystems a mobile SDL build compiles out (`sdl_android.disabled_subsystems`,
/// `sdl_ios.disabled_subsystems`: the one list the SDL build and this mask share). `SDL_Init` with one of them fails ("SDL not
/// built with joystick support"). The gamepad flag implies the joystick one.
fn unsupportedInit(comptime disabled: []const []const u8) sdl.SDL_InitFlags {
    var mask: sdl.SDL_InitFlags = 0;
    for (disabled) |name| {
        if (@hasDecl(sdl, "SDL_INIT_" ++ name)) mask |= @field(sdl, "SDL_INIT_" ++ name);
        if (std.mem.eql(u8, name, "JOYSTICK")) mask |= sdl.SDL_INIT_GAMEPAD;
    }
    return mask;
}

const android_unsupported_init = unsupportedInit(&sdl_android.disabled_subsystems);
const ios_unsupported_init = unsupportedInit(&sdl_ios.disabled_subsystems);

/// `Config.init_flags` as this platform's SDL can take them: on Android the flags of the compiled-out subsystems (camera,
/// and sensor) are dropped, on iOS the camera flag. Android builds joystick, gamepad and haptic (GKIT-78), so those flags pass.
pub fn platformInitFlags(requested: sdl.SDL_InitFlags, android: bool) struct { flags: sdl.SDL_InitFlags, dropped: sdl.SDL_InitFlags } {
    const unsupported = if (android) android_unsupported_init else if (builtin.os.tag == .ios) ios_unsupported_init else return .{ .flags = requested, .dropped = 0 };
    return .{ .flags = requested & ~unsupported, .dropped = requested & unsupported };
}

/// `SDL_INIT_CAMERA, SDL_INIT_SENSOR` for the flags in `dropped`, for the log line.
fn initFlagNames(dropped: sdl.SDL_InitFlags, buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var first = true;
    const names = comptime sdl_android.disabled_subsystems;
    inline for (names) |name| {
        if (@hasDecl(sdl, "SDL_INIT_" ++ name) and dropped & @field(sdl, "SDL_INIT_" ++ name) != 0) {
            w.print("{s}SDL_INIT_{s}", .{ if (first) "" else ", ", name }) catch {};
            first = false;
        }
    }
    return w.buffered();
}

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
        view.screen_dpi = metrics.drawableDpi();
        return view;
    }

    /// Drawable pixels per inch: the platform's calibrated value, else an estimate from the display scale, else 96.
    pub fn drawableDpi(metrics: Metrics) f32 {
        return metrics.screen_dpi orelse estimateScreenDpi(metrics.display_scale) orelse 96;
    }

    fn estimateScreenDpi(display_scale: f32) ?f32 {
        // SDL combines display content scale and the window's drawable pixel density.
        const baseline: f32 = if (builtin.abi.isAndroid()) 160 else if (builtin.os.tag == .ios) 163 else 96;
        const dpi = baseline * display_scale;
        return if (std.math.isFinite(dpi) and dpi > 0) dpi else null;
    }

    /// `raw` with the override's insets (window points scaled to drawable pixels, clamped to the window) in place of the
    /// platform's safe area, and its DPI when it has one.
    pub fn withSafeOverride(raw: Metrics, override: ?SafeOverride) Metrics {
        const o = override orelse return raw;
        var m = raw;
        const sx = raw.pixels[0] / raw.window[0];
        const sy = raw.pixels[1] / raw.window[1];
        const left = std.math.clamp(o.insets[0] * sx, 0, raw.pixels[0]);
        const top = std.math.clamp(o.insets[1] * sy, 0, raw.pixels[1]);
        m.safe = .{
            left,
            top,
            std.math.clamp(o.insets[2] * sx, 0, raw.pixels[0] - left),
            std.math.clamp(o.insets[3] * sy, 0, raw.pixels[1] - top),
        };
        if (o.dpi_per_point) |d| m.screen_dpi = d * sx;
        return m;
    }

    fn fetchWith(window: *sdl.SDL_Window, override: ?SafeOverride) !Metrics {
        return (try fetch(window)).withSafeOverride(override);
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

fn windowIs(m: Metrics, size: [2]u16) bool {
    return m.window[0] == @as(f32, @floatFromInt(size[0])) and m.window[1] == @as(f32, @floatFromInt(size[1]));
}

fn warnWindowSize(m: Metrics, want: [2]u16) void {
    hostlog.line(.info, "gk: the window is %gx%g points, not the %dx%d that was asked for (maximized or tiled window, or larger than the screen); the layout will not match the device", .{ m.window[0], m.window[1], @as(c_int, want[0]), @as(c_int, want[1]) });
}

fn logHint(command: [:0]const u8, text: []const u8) void {
    hostlog.line(.info, "gk: %s: %.*s", .{ command.ptr, @as(c_int, @intCast(text.len)), text.ptr });
}

const is_mobile = builtin.abi.isAndroid() or builtin.os.tag == .ios;

fn metricsQuery(userdata: ?*anyopaque, w: *std.Io.Writer) !void {
    const ctx: *const Context = @ptrCast(@alignCast(userdata.?));
    const m = ctx.metrics;
    try w.print("{{\"window\":[{d},{d}],\"pixels\":[{d},{d}],\"pixel_density\":{d},\"display_scale\":{d},\"safe\":[{d},{d},{d},{d}],\"screen_dpi\":", .{
        m.window[0], m.window[1], m.pixels[0], m.pixels[1], m.pixel_density, m.display_scale, m.safe[0], m.safe[1], m.safe[2], m.safe[3],
    });
    if (m.screen_dpi) |d| try w.print("{d}", .{d}) else try w.writeAll("null");
    const o = ctx.safe_override orelse return w.writeAll(",\"safe_source\":\"platform\",\"device\":null,\"gesture\":null,\"device_window\":null}");
    try w.print(",\"safe_source\":\"{s}\",\"device\":", .{@tagName(o.source)});
    if (o.device) |d| try w.print("\"{f}\"", .{d}) else try w.writeAll("null");
    try w.print(",\"gesture\":[{d},{d},{d},{d}],\"device_window\":", .{ o.gesture[0], o.gesture[1], o.gesture[2], o.gesture[3] });
    if (o.device) |d| {
        const size = device_presets.resolve(d).window;
        try w.print("[{d},{d}]}}", .{ size[0], size[1] });
    } else try w.writeAll("null}");
}

fn asFloat(n: c_int) f32 {
    return @floatFromInt(n);
}

/// Editing keys delivered as `Event.key` while text input is active.
pub const Key = enum { left, right, home, end, backspace, delete, enter, escape, select_all, copy, paste, cut };

/// `ctrl` is true for Ctrl or Cmd (GUI), the line jump modifier; `alt` is Alt or Option, the word jump
/// modifier on macOS. `repeat` marks auto-repeat presses.
pub const KeyEvent = struct { key: Key, shift: bool, ctrl: bool, alt: bool, repeat: bool };

/// Maps an SDL key press to an editing key. Ctrl or Cmd plus A, C, V or X give the clipboard keys; Alt
/// disqualifies them so AltGr typing is not taken for a shortcut.
pub fn mapKey(keycode: sdl.SDL_Keycode, mod: sdl.SDL_Keymod, repeat: bool) ?KeyEvent {
    const ctrl = mod & (sdl.SDL_KMOD_CTRL | sdl.SDL_KMOD_GUI) != 0;
    const alt = mod & sdl.SDL_KMOD_ALT != 0;
    const key: Key = switch (keycode) {
        sdl.SDLK_LEFT => .left,
        sdl.SDLK_RIGHT => .right,
        sdl.SDLK_HOME => .home,
        sdl.SDLK_END => .end,
        sdl.SDLK_BACKSPACE => .backspace,
        sdl.SDLK_DELETE => .delete,
        sdl.SDLK_RETURN, sdl.SDLK_KP_ENTER => .enter,
        sdl.SDLK_ESCAPE => .escape,
        sdl.SDLK_A, sdl.SDLK_C, sdl.SDLK_V, sdl.SDLK_X => if (!ctrl or alt) return null else switch (keycode) {
            sdl.SDLK_A => .select_all,
            sdl.SDLK_C => .copy,
            sdl.SDLK_V => .paste,
            else => .cut,
        },
        else => return null,
    };
    return .{ .key = key, .shift = mod & sdl.SDL_KMOD_SHIFT != 0, .ctrl = ctrl, .alt = alt, .repeat = repeat };
}

/// The SDL keycode and modifiers `mapKey` turns back into `key`: how scripted editing keys enter as SDL key presses.
pub fn keyToSdl(key: Key, shift: bool, ctrl: bool, alt: bool) struct { code: sdl.SDL_Keycode, mod: sdl.SDL_Keymod } {
    const code: sdl.SDL_Keycode, const shortcut = switch (key) {
        .left => .{ sdl.SDLK_LEFT, false },
        .right => .{ sdl.SDLK_RIGHT, false },
        .home => .{ sdl.SDLK_HOME, false },
        .end => .{ sdl.SDLK_END, false },
        .backspace => .{ sdl.SDLK_BACKSPACE, false },
        .delete => .{ sdl.SDLK_DELETE, false },
        .enter => .{ sdl.SDLK_RETURN, false },
        .escape => .{ sdl.SDLK_ESCAPE, false },
        .select_all => .{ sdl.SDLK_A, true },
        .copy => .{ sdl.SDLK_C, true },
        .paste => .{ sdl.SDLK_V, true },
        .cut => .{ sdl.SDLK_X, true },
    };
    var mod: sdl.SDL_Keymod = 0;
    if (shift) mod |= sdl.SDL_KMOD_LSHIFT;
    if (ctrl or shortcut) mod |= sdl.SDL_KMOD_LCTRL;
    if (alt) mod |= sdl.SDL_KMOD_LALT;
    return .{ .code = code, .mod = mod };
}

pub const TextType = enum { text, name, email, username, password_hidden, password_visible, number, number_password_hidden, number_password_visible };
pub const Capitalization = enum { none, sentences, words, letters };

/// Soft keyboard flavour for `Context.startTextWith`.
pub const TextOptions = struct {
    type: TextType = .text,
    /// Null keeps SDL's default for the type.
    capitalization: ?Capitalization = null,
    autocorrect: bool = true,
    /// Chooses the IME's Enter key (newline versus done). Enter always arrives as `.key.enter`, never as
    /// a newline in `.text`; whether it hides the keyboard follows `SDL_HINT_RETURN_KEY_HIDES_IME`.
    multiline: bool = false,
    /// IME area in SDL window coordinates; the keyboard and candidate list avoid it.
    area: ?sdl.SDL_Rect = null,
    cursor: c_int = 0,
};

/// Caller destroys the result with `SDL_DestroyProperties`.
fn textProperties(options: TextOptions) !sdl.SDL_PropertiesID {
    const props = sdl.SDL_CreateProperties();
    if (props == 0) return error.TextInput;
    errdefer sdl.SDL_DestroyProperties(props);
    const kind: sdl.SDL_TextInputType = switch (options.type) {
        .text => sdl.SDL_TEXTINPUT_TYPE_TEXT,
        .name => sdl.SDL_TEXTINPUT_TYPE_TEXT_NAME,
        .email => sdl.SDL_TEXTINPUT_TYPE_TEXT_EMAIL,
        .username => sdl.SDL_TEXTINPUT_TYPE_TEXT_USERNAME,
        .password_hidden => sdl.SDL_TEXTINPUT_TYPE_TEXT_PASSWORD_HIDDEN,
        .password_visible => sdl.SDL_TEXTINPUT_TYPE_TEXT_PASSWORD_VISIBLE,
        .number => sdl.SDL_TEXTINPUT_TYPE_NUMBER,
        .number_password_hidden => sdl.SDL_TEXTINPUT_TYPE_NUMBER_PASSWORD_HIDDEN,
        .number_password_visible => sdl.SDL_TEXTINPUT_TYPE_NUMBER_PASSWORD_VISIBLE,
    };
    if (!sdl.SDL_SetNumberProperty(props, sdl.SDL_PROP_TEXTINPUT_TYPE_NUMBER, kind) or
        !sdl.SDL_SetBooleanProperty(props, sdl.SDL_PROP_TEXTINPUT_AUTOCORRECT_BOOLEAN, options.autocorrect) or
        !sdl.SDL_SetBooleanProperty(props, sdl.SDL_PROP_TEXTINPUT_MULTILINE_BOOLEAN, options.multiline)) return error.TextInput;
    if (options.capitalization) |capitalization| {
        const mode: sdl.SDL_Capitalization = switch (capitalization) {
            .none => sdl.SDL_CAPITALIZE_NONE,
            .sentences => sdl.SDL_CAPITALIZE_SENTENCES,
            .words => sdl.SDL_CAPITALIZE_WORDS,
            .letters => sdl.SDL_CAPITALIZE_LETTERS,
        };
        if (!sdl.SDL_SetNumberProperty(props, sdl.SDL_PROP_TEXTINPUT_CAPITALIZATION_NUMBER, mode)) return error.TextInput;
    }
    return props;
}

/// A mouse wheel or trackpad scroll under the pointer. `dx` and `dy` are SDL's values in notches, unchanged: positive `dy`
/// is away from the user and positive `dx` is right, except that SDL has already negated both when the user chose
/// natural scrolling (`flipped`), so scrolling content by them follows the user's setting. Read `flipped` only when the
/// physical direction matters (zoom, a dial): the physical `dy` is `-dy` when it is set.
pub const Wheel = struct { position: input.Vec2, dx: f32, dy: f32, flipped: bool = false };

pub const Cursor = enum { arrow, hand, text, resize_ew, resize_ns, move };

pub const Event = union(enum) {
    resized: Metrics,
    background,
    foreground,
    low_memory,
    terminating,
    back,
    /// The on-screen keyboard appeared or went away.
    keyboard_shown,
    keyboard_hidden,
    /// Height of the on-screen keyboard in drawable pixels, measured from the window bottom; 0 when hidden.
    /// Also in `Context.keyboard_inset`.
    keyboard_inset: f32,
    /// Editing keys, only while text input is active.
    key: KeyEvent,
    text: []const u8,
    editing: struct { text: []const u8, start: i32, length: i32 },
    pointer_down: input.Vec2,
    pointer_move: input.Snapshot,
    pointer_up: input.Snapshot,
    pointer_cancel,
    long_press: input.Snapshot,
    /// The mouse moved with no button down, in drawable pixels. Only with `Config.hover_and_wheel`.
    hover: input.Vec2,
    /// The mouse left the window. Only with `Config.hover_and_wheel`.
    hover_leave,
    /// Only with `Config.hover_and_wheel`.
    wheel: Wheel,
    /// The right mouse button went down at this point, in drawable pixels (touch and the other buttons never raise it).
    /// Only with `Config.secondary_button`.
    secondary_down: input.Vec2,
    /// Alt went down and came up with no other key, pointer press or focus change in between. Only with
    /// `Config.alt_tap`; the raw key events still arrive as `.sdl`.
    alt_tap,
    sdl: *const sdl.SDL_Event,
    /// One contact changed. Only with `Config.fingers`; appended last so the history tags above keep their numbers.
    finger: input.Finger,
    /// The device's clocks, for a `gk_clock.Calendar`. Only with `Config.clock`; appended last so the history tags above keep
    /// their numbers.
    clock: gk_clock.Sample,
};

const Pointer = union(enum) {
    mouse: sdl.SDL_MouseID,
    touch: struct { device: sdl.SDL_TouchID, finger: sdl.SDL_FingerID },
};

/// What produced a pointer event.
pub const PointerDevice = enum { mouse, touch };

/// The contacts held now (`Context.fingers`), a fixed table of `input.max_fingers` slots. For presentation: a game
/// derives its state from `Event.finger`, which is what the rewind history logs.
pub const FingerTable = struct {
    const Slot = struct { key: Pointer, finger: input.Finger };
    slots: [input.max_fingers]?Slot = @splat(null),
    /// The "no free slot" warning was logged since a slot last became free.
    full_warned: bool = false,

    pub const Active = struct {
        items: [input.max_fingers]input.Finger = undefined,
        len: u8 = 0,

        pub fn slice(a: *const Active) []const input.Finger {
            return a.items[0..a.len];
        }
    };

    /// The held contacts, lowest slot first; `phase` is the contact's latest. `slice()` points into the `Active`, so keep it
    /// in a variable: `const held = ctx.fingers.active(); for (held.slice()) |f| ...`.
    pub fn active(t: *const FingerTable) Active {
        var out: Active = .{};
        for (t.slots) |slot| if (slot) |held| {
            out.items[out.len] = held.finger;
            out.len += 1;
        };
        return out;
    }

    fn find(t: *const FingerTable, key: Pointer) ?u8 {
        for (t.slots, 0..) |slot, i| if (slot) |held| {
            if (std.meta.eql(held.key, key)) return @intCast(i);
        };
        return null;
    }

    fn lowestFree(t: *const FingerTable) ?u8 {
        for (t.slots, 0..) |slot, i| if (slot == null) return @intCast(i);
        return null;
    }
};

/// `Context.setFingerCapture`.
const FingerCapture = struct {
    userdata: ?*anyopaque,
    claims: *const fn (userdata: ?*anyopaque, pos: input.Vec2) bool,
};

/// The longest `Context.frame_dt` a frame reports, in seconds: a stall or a pause must not jump presentation animation.
pub const max_frame_dt: f32 = 0.25;

pub const Context = struct {
    window: *sdl.SDL_Window,
    device: host.gpu.Device,
    metrics: Metrics,
    /// Fake safe insets and gesture insets in force (`--gk-safe-area`, `--gk-device`); null on a real device and by default.
    /// Read-only for games: the host applies it in every `Metrics` fetch.
    safe_override: ?SafeOverride = null,
    pointer: input.Tracker,
    origin: u64,
    /// Game allocator. The development profiler counts its allocations, with "game" as the default tag.
    gpa: std.mem.Allocator = host.profiler.gameAllocator(),
    active_pointer: ?Pointer = null,
    /// The device of the latest `pointer_down`, `pointer_move`, `pointer_up` or `hover` (read it inside that event): a
    /// finger or a scripted touch is `.touch`; the touch pseudo mouse SDL adds is dropped, so a mouse event is a mouse.
    pointer_device: PointerDevice = .mouse,
    stop: bool = false,
    /// Real seconds since the previous frame (`engine.Frame.dt`), set before the frame callback: 0 on the first frame and
    /// after a suspend, at most `max_frame_dt`, the fixed step under a fixed-step agent run. Not the tick `dt`.
    frame_dt: f32 = 0,
    last_frame_ns: ?u64 = null,
    /// On-screen keyboard height in drawable pixels from the window bottom; 0 when hidden and on desktop.
    keyboard_inset: f32 = 0,
    /// Set by `startTextWith`: editing keys arrive as `.key`. Plain `startText` leaves them raw.
    edit_keys: bool = false,
    /// Agent control (docs/host.md "Agent control"): `--gk-*` flags, scripted input and the UI screens it may address.
    agent: agent.Agent = .{},
    dev: if (devtools.enabled) ?*devtools.Dev else void = if (devtools.enabled) null else {},
    dev_mixers: host.audio.DevMixers = .{},
    tune_file: if (devtools.enabled) ?[]const u8 else void = if (devtools.enabled) null else {},
    /// `--gk-seed`, or the script's `.seed`: games that opt in seed their RNG with it.
    agent_seed: ?u64 = null,
    /// `--gk-restore`: the World image's bytes, valid during the game's `init` only (the engine's live restart).
    restore_image: ?[]const u8 = null,
    /// `--gk-history SECONDS` (0: off), for the engine's rewind history.
    history_flag: ?u16 = null,
    /// The process exit code after a clean stop (`stop`); the engine's live restart tells the watcher what it did.
    exit_code: u8 = 0,
    /// Per-frame agent work is on: a script, a recording or a fixed step. Time is then simulated frame time, and with a
    /// script some input is synthetic.
    agent_active: bool = false,
    /// `Config.hover_and_wheel`.
    hover_and_wheel: bool = false,
    /// `Config.secondary_button`.
    secondary_button: bool = false,
    raw_mouse_buttons: bool = false,
    /// `Config.profiler_key`.
    profiler_key: sdl.SDL_Keycode = 0,
    /// `Config.alt_tap`, and whether Alt is down with nothing since.
    alt_tap: bool = false,
    alt_alone: bool = false,
    /// `Config.fingers`, and the contacts held under it.
    fingers_cfg: ?FingerConfig = null,
    fingers: FingerTable = .{},
    finger_capture: ?FingerCapture = null,
    /// `Config.clock`, and when the next sample is due: at once (the first frame, the foreground) or at `clock_next_ns`.
    clock_cfg: ?ClockConfig = null,
    /// A clock sample is due on the next frame.
    clock_due: bool = true,
    /// When the next periodic sample is due, on the host's nanosecond clock.
    clock_next_ns: u64 = 0,
    /// System cursors made by `setCursor`, freed at shutdown.
    cursors: [std.enums.values(Cursor).len]?*sdl.SDL_Cursor = @splat(null),

    /// Whether this run's start is not the player's: a script, a recording or a given seed (`--gk-fixed-step` or `--gk-capture`
    /// alone is not). Such a run must repeat on any machine and any date, so it reads no device clock (`Config.clock`), no device
    /// settings and no save, and takes no OS seed (docs/clock.md, docs/engine.md "Saves").
    pub fn driven(ctx: *const Context) bool {
        return ctx.agent.has_script or ctx.agent.recording() or ctx.agent_seed != null;
    }

    /// `driven`, or a fixed step (`--gk-fixed-step`, `--gk-capture`): such a run gets `ClockConfig.driven` instead of the device's
    /// clocks, so a capture does not depend on the date. Saves, device settings and the seed keep `driven` alone.
    fn clockDriven(ctx: *const Context) bool {
        return ctx.driven() or ctx.agent.fixed_hz != null;
    }

    /// Asks `claims(userdata, pos)` once at each contact's down whether UI claims it (`Finger.captured`). A dev tools press
    /// always counts as claimed. Without a predicate the UI pointer's contact is claimed when the game set
    /// `ctx.pointer.handled` in its `pointer_down`, and no other contact is. Only with `Config.fingers`.
    pub fn setFingerCapture(ctx: *Context, userdata: ?*anyopaque, claims: *const fn (?*anyopaque, input.Vec2) bool) void {
        ctx.finger_capture = .{ .userdata = userdata, .claims = claims };
    }

    pub fn clearFingerCapture(ctx: *Context) void {
        ctx.finger_capture = null;
    }

    /// Shows an SDL system cursor over the window. Cosmetic: a platform without that cursor keeps the current one.
    pub fn setCursor(ctx: *Context, cursor: Cursor) void {
        const slot = &ctx.cursors[@backingInt(cursor)];
        if (slot.* == null) slot.* = sdl.SDL_CreateSystemCursor(switch (cursor) {
            .arrow => sdl.SDL_SYSTEM_CURSOR_DEFAULT,
            .hand => sdl.SDL_SYSTEM_CURSOR_POINTER,
            .text => sdl.SDL_SYSTEM_CURSOR_TEXT,
            .resize_ew => sdl.SDL_SYSTEM_CURSOR_EW_RESIZE,
            .resize_ns => sdl.SDL_SYSTEM_CURSOR_NS_RESIZE,
            .move => sdl.SDL_SYSTEM_CURSOR_MOVE,
        });
        if (slot.*) |made| _ = sdl.SDL_SetCursor(made);
    }

    fn destroyCursors(ctx: *Context) void {
        for (&ctx.cursors) |*slot| {
            if (slot.*) |made| sdl.SDL_DestroyCursor(made);
            slot.* = null;
        }
    }

    /// Tells `host.gestures` the metrics just fetched (it clears the exclusion rects of a resized surface and reads the
    /// gesture insets). Every fetch that is followed by `.resized` calls it first.
    fn syncGestures(ctx: *const Context) void {
        host.gestures.onMetrics(.{
            .pixels = ctx.metrics.pixels,
            .window = ctx.metrics.window,
            .display_scale = ctx.metrics.display_scale,
        }, if (ctx.safe_override) |o| o.gesture else null);
    }

    /// Starts text input with SDL's defaults for the platform keyboard. Keys stay raw `.sdl` events.
    pub fn startText(ctx: *Context, area: ?sdl.SDL_Rect, cursor: c_int) !void {
        ctx.edit_keys = false;
        if (area) |rect| if (!sdl.SDL_SetTextInputArea(ctx.window, &rect, cursor)) return error.TextInputArea;
        if (!sdl.SDL_StartTextInput(ctx.window)) return error.TextInput;
    }

    /// Starts text input with an explicit keyboard type and turns on `.key` events. Restarts input that
    /// is already active so a changed type takes effect. The area is set first: Android positions its
    /// input view from it when the keyboard opens.
    pub fn startTextWith(ctx: *Context, options: TextOptions) !void {
        if (sdl.SDL_TextInputActive(ctx.window) and !sdl.SDL_StopTextInput(ctx.window)) return error.TextInput;
        ctx.edit_keys = true;
        if (options.area) |rect| try ctx.setTextArea(rect, options.cursor);
        const props = try textProperties(options);
        defer sdl.SDL_DestroyProperties(props);
        if (!sdl.SDL_StartTextInputWithProperties(ctx.window, props)) return error.TextInput;
    }

    /// Moves the IME area without restarting input. Android applies the rect at the next keyboard show;
    /// only desktop IMEs follow it live.
    pub fn setTextArea(ctx: *Context, area: sdl.SDL_Rect, cursor: c_int) !void {
        if (!sdl.SDL_SetTextInputArea(ctx.window, &area, cursor)) return error.TextInputArea;
    }

    pub fn stopText(ctx: *Context) !void {
        ctx.edit_keys = false;
        if (!sdl.SDL_StopTextInput(ctx.window)) return error.TextInput;
    }

    /// Copies the clipboard text into `out`, cut at a UTF-8 boundary. Empty when the clipboard holds no text.
    pub fn clipboardText(_: *Context, out: []u8) []const u8 {
        const raw = sdl.SDL_GetClipboardText() orelse return out[0..0];
        defer sdl.SDL_free(raw);
        const text = std.mem.span(raw);
        var n = @min(text.len, out.len);
        if (n < text.len) {
            while (n > 0 and text[n] & 0xC0 == 0x80) n -= 1;
        }
        @memcpy(out[0..n], text[0..n]);
        return out[0..n];
    }

    pub fn setClipboardText(_: *Context, text: [:0]const u8) !void {
        if (!sdl.SDL_SetClipboardText(text.ptr)) return error.Clipboard;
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

/// What a hardened build needs of the game's root file (docs/host.md "Hardened builds"): its own panic handler, a `main` that
/// returns `void`, `u8` or `noreturn` and takes no `std.process.Init`, and no std segfault handler. Each of the std ones links names or the stack
/// printer, and none of this is visible from a normal build.
fn requireHardenedRoot() void {
    const root = @import("root");
    if (!@hasDecl(root, "panic")) @compileError("a hardened build needs `pub const panic = @import(\"gk_host\").crash.panic;` in the root file: std's panic handler links error names and the stack printer");
    if (!@hasDecl(root, "std_options") or root.std_options.enable_segfault_handler)
        @compileError("a hardened build needs `pub const std_options: std.Options = .{ .enable_segfault_handler = false };` in the root file: std's segfault handler links the stack printer");
    if (@hasDecl(root, "main")) {
        const info = @typeInfo(@TypeOf(root.main)).@"fn";
        const returns = info.return_type.?;
        if ((returns != void and returns != u8 and returns != noreturn) or (info.param_types.len != 0 and info.param_types[0].? == std.process.Init))
            @compileError("a hardened build needs `pub fn main(init: std.process.Init.Minimal) void`: with `std.process.Init` or an error return, std's start code prints the error by name and links every error name");
    }
}

/// Game supplies config and the init, event, tick, frame and quit methods.
/// Event payloads are borrowed for the duration of the callback.
pub fn Callbacks(comptime Game: type) type {
    comptime if (hostlog.harden) requireHardenedRoot();
    return struct {
        const State = struct {
            game: Game = undefined,
            debug_gpa: if (builtin.mode == .debug) std.heap.DebugAllocator(.{}) else void =
                if (builtin.mode == .debug) .init else {},
            counting_gpa: if (host.profiler.enabled) host.profiler.CountingAllocator else void =
                if (host.profiler.enabled) .{ .backing = std.heap.c_allocator } else {},
            ctx: Context,
            clock: Clock,
            life: Lifecycle = .{},
            deferred: DeferredEvents,
            minimized: bool = false,
            occluded: bool = false,
            /// A live `safe_area` or `device` command changed the metrics: `advance` delivers `.resized` after the agent pump,
            /// where a failing game handler takes the normal failure path rather than becoming the command's reply.
            resize_pending: bool = false,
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
            environ_fix.repair();
            const config: Config = Game.config;
            var bad: []const u8 = "";
            const parsed = agent.flags.parse(argv[0..@intCast(argc)], &bad) catch {
                std.debug.print("gk: bad agent flag {s} (see docs/host.md \"Agent control\")\n", .{bad});
                if (agent.flags.hint(bad).len != 0) std.debug.print("gk: {s}\n", .{agent.flags.hint(bad)});
                std.process.exit(agent.exit_script_failed);
            };
            const args = parsed.rest;
            if (parsed.flags.listen != null and !agent.control.enabled) {
                std.debug.print("gk: this build has no live control; rebuild with -Dagent-control (see docs/host.md \"Agent control: live\")\n", .{});
                std.process.exit(agent.exit_script_failed);
            }
            // The Agent is built in a heap box and moved once into the State (heap to heap): it holds the command and query
            // registries, so a by-value return would leave a stack temporary of that size on a small main thread.
            const control = std.heap.c_allocator.create(agent.Agent) catch std.process.exit(agent.exit_script_failed);
            defer std.heap.c_allocator.destroy(control);
            control.init(parsed.flags, config.hz, config.fixed_step) catch std.process.exit(agent.exit_script_failed);
            const pre_init_result: anyerror!void = if (config.pre_init) |pre_init| pre_init(&.{ .config = &config, .argv = args }) else {};
            host.crash.init(config.org, config.app_name orelse config.title, config.app_version) catch |failure| {
                hostlog.line(.warn, "GabKit crash setup: %s", .{hostlog.errorText(failure).ptr});
            };
            if (host.firebase.enabled) host.firebase.start(config.app_version);
            try pre_init_result;
            if (parsed.flags.headless) agent.applyHeadless();
            if (config.hz == 0 or (config.fixed_step orelse 1) == 0 or config.max_catch_up == 0 or config.width <= 0 or config.height <= 0 or
                (config.power.enabled and config.power.interval_ms == 0))
                return error.InvalidAppConfig;
            if (builtin.abi.isAndroid()) {
                _ = sdl.SDL_SetHint(sdl.SDL_HINT_ANDROID_TRAP_BACK_BUTTON, "1");
                _ = sdl.SDL_SetHint(sdl.SDL_HINT_ANDROID_BLOCK_ON_PAUSE, "0");
            }
            applyOrientationHint(host_options.android_orientation, builtin.abi.isAndroid());
            _ = sdl.SDL_SetHint(sdl.SDL_HINT_MOUSE_TOUCH_EVENTS, "0");
            _ = sdl.SDL_SetHint(sdl.SDL_HINT_TOUCH_MOUSE_EVENTS, "0");
            const sdl_init = platformInitFlags(config.init_flags, builtin.abi.isAndroid());
            if (sdl_init.dropped != 0) {
                var names: [128]u8 = undefined;
                const dropped = initFlagNames(sdl_init.dropped, names[0 .. names.len - 1]);
                names[dropped.len] = 0;
                hostlog.line(.warn, "gk: this platform's SDL is built without those subsystems, so Config.init_flags lost: %s", .{@as([*:0]const u8, @ptrCast(&names))});
            }
            if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO | sdl_init.flags)) return error.SdlInit;
            try host.profiler.init(config.profiler);
            errdefer host.profiler.deinit();
            host.power.start(config.power) catch |failure| hostlog.line(.warn, "GabKit power sampler off: %s", .{hostlog.errorText(failure).ptr});
            errdefer host.power.stop();
            if (config.exit_info) host.exit_info.start();
            host.accessibility.refresh();
            host.haptics.start(config.haptics) catch |failure| hostlog.line(.warn, "GabKit haptics off: %s", .{hostlog.errorText(failure).ptr});
            errdefer host.haptics.stop();
            try host.assets.init(config.asset_root);
            // A headless run on macOS uses a real (Cocoa) window: hide it, and keep one pixel per point so scripted
            // coordinates and layouts match the offscreen driver on other platforms (a Retina window would double them).
            var flags: sdl.SDL_WindowFlags = if (builtin.os.tag == .macos and parsed.flags.headless)
                sdl.SDL_WINDOW_RESIZABLE | sdl.SDL_WINDOW_HIDDEN
            else
                sdl.SDL_WINDOW_RESIZABLE | sdl.SDL_WINDOW_HIGH_PIXEL_DENSITY;
            // A live restart puts the window back where it was before it is shown.
            const live = host.engine.live;
            const restore_image: ?[]u8 = if (comptime live.enabled) if (parsed.flags.restore) |path| live.readImage(std.heap.c_allocator, path) else null else null;
            defer if (restore_image) |image| std.heap.c_allocator.free(image);
            const restore_rect: ?live.Rect = if (comptime live.enabled) if (restore_image) |image| switch (live.plan(image, config.app_name orelse config.title)) {
                .restore => |r| r.window,
                .fresh => null,
            } else null else null;
            const show_later = restore_rect != null and flags & sdl.SDL_WINDOW_HIDDEN == 0;
            if (show_later) flags |= sdl.SDL_WINDOW_HIDDEN;
            var width = config.width;
            var height = config.height;
            const safe_override: ?SafeOverride = if (is_mobile) null else SafeOverride.init(parsed.flags.device, parsed.flags.safe_area);
            if (is_mobile) {
                if (parsed.flags.window != null) hostlog.line(.info, "gk: --gk-window is ignored on this platform (the window is the screen)", .{});
                if (parsed.flags.safe_area != null or parsed.flags.device != null)
                    hostlog.line(.info, "gk: --gk-safe-area and --gk-device are ignored on this platform (the system reports the safe area)", .{});
            } else {
                if (parsed.flags.device) |d| {
                    const size = device_presets.resolve(d).window;
                    width = size[0];
                    height = size[1];
                }
                if (parsed.flags.window) |size| {
                    width = size[0];
                    height = size[1];
                }
            }
            const window = sdl.SDL_CreateWindow(config.title, width, height, flags) orelse return error.WindowInit;
            errdefer sdl.SDL_DestroyWindow(window);
            if (restore_rect) |r| {
                _ = sdl.SDL_SetWindowSize(window, r.w, r.h);
                // Wayland does not let a client place its window; the size still applies.
                _ = sdl.SDL_SetWindowPosition(window, r.x, r.y);
                _ = sdl.SDL_SyncWindow(window);
            }
            if (show_later) _ = sdl.SDL_ShowWindow(window);
            if (!is_mobile and (parsed.flags.device != null or parsed.flags.window != null)) {
                _ = sdl.SDL_SyncWindow(window);
                if (Metrics.fetch(window)) |m| {
                    const want: [2]u16 = .{ @intCast(width), @intCast(height) };
                    if (!windowIs(m, want)) warnWindowSize(m, want);
                } else |_| {}
            }
            // Android: the code cache dir (not backed up, cleared on update). Elsewhere the app's data dir, as crash reports and saves.
            var cache_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
            const pref = if (host.code_cache_android.supported) null else sdl.SDL_GetPrefPath(config.org.ptr, (config.app_name orelse config.title).ptr);
            defer if (pref) |dir| sdl.SDL_free(dir);
            const cache_dir: ?[]const u8 = if (host.gpu.Device.videoIsHeadless()) null else if (pref) |dir| std.mem.span(dir) else host.code_cache_android.path(&cache_dir_buf);
            if (cache_dir == null and !host.gpu.Device.videoIsHeadless()) hostlog.line(.info, "gk pipeline cache: disabled, the cache directory is unavailable", .{});
            // The file is bound to this executable (its GNU build id, set by `crash.init` above) and the app version, so a rebuild that keeps
            // the default version still drops it.
            var build_buf: [256]u8 = undefined;
            const exe_id = host.crash.buildId();
            const cache_build = if (exe_id.len == 0) config.app_version else std.fmt.bufPrint(&build_buf, "{s}/{s}", .{ exe_id, config.app_version }) catch config.app_version;
            var device = host.gpu.Device.initWith(.{
                .wading_clip = config.wading_clip,
                .pipeline_cache_dir = cache_dir,
                .pipeline_cache_build = cache_build,
                // Timestamp queries cost a few dozen writes a frame and exist for the profiler's per-pass list (docs/host.md "GPU pass timing").
                .gpu_timing = host.profiler.enabled and !host.gpu.Device.videoIsHeadless(),
            }) catch |failure| {
                hostlog.line(.warn, "GabKit GPU startup: %s", .{sdl.SDL_GetError()});
                _ = sdl.SDL_ShowSimpleMessageBox(sdl.SDL_MESSAGEBOX_ERROR, "Graphics unavailable", sdl.SDL_GetError(), window);
                return failure;
            };
            errdefer device.deinit();
            host.crash.refreshModules();
            // Before the swapchain, so the first one is already the right size. A resume or a rotation makes SDL recreate it at the scale.
            host.surface.setWindow(window);
            host.surface.applyScale(config.android.surface_scale);
            if (!sdl.SDL_ClaimWindowForGPUDevice(device.handle, window)) return error.SwapchainInit;
            errdefer sdl.SDL_ReleaseWindowFromGPUDevice(device.handle, window);
            device.window_format = sdl.SDL_GetGPUSwapchainTextureFormat(device.handle, window);
            host.power.setWindow(window);
            host.gpu.gpu_clock.enabled = config.uncap_when_measuring;
            const frame_cap = host.power.resolveFrameCap(config.frame_cap_hz);
            if (frame_cap != 0) host.power.setFrameCap(frame_cap);
            host.power.configureHint(config.power);

            const a = std.heap.c_allocator;
            const mutex = sdl.SDL_CreateMutex() orelse return error.EventQueueInit;
            errdefer sdl.SDL_DestroyMutex(mutex);
            const state = try a.create(State);
            errdefer a.destroy(state);
            state.* = .{
                .ctx = .{
                    .window = window,
                    .device = device,
                    .metrics = try Metrics.fetchWith(window, safe_override),
                    .safe_override = safe_override,
                    .pointer = .init(config.input_policy),
                    .origin = sdl.SDL_GetTicksNS(),
                    .tune_file = parsed.flags.tune_file,
                    .agent_seed = control.seed,
                    .restore_image = restore_image,
                    .history_flag = parsed.flags.history,
                    .agent_active = control.on,
                    .hover_and_wheel = config.hover_and_wheel,
                    .secondary_button = config.secondary_button,
                    .raw_mouse_buttons = config.raw_mouse_buttons,
                    .alt_tap = config.alt_tap,
                    .fingers_cfg = config.fingers,
                    .clock_cfg = config.clock,
                    .profiler_key = config.profiler_key,
                },
                .clock = .{ .hz = config.hz, .max_catch_up = config.max_catch_up },
                .deferred = .{ .mutex = mutex },
            };
            state.ctx.agent = control.*;
            try state.ctx.agent.registerQuery("power", null, host.power.query);
            try state.ctx.agent.registerQuery("exit", null, host.exit_info.query);
            try state.ctx.agent.registerQuery("gpu", null, host.gpu.Device.query);
            try state.ctx.agent.registerQuery("haptics", null, host.haptics.query);
            try state.ctx.agent.registerQuery("locale", null, host.locale.query);
            try state.ctx.agent.registerQuery("gestures", null, host.gestures.query);
            state.ctx.syncGestures();
            try registerFakeInsets(state);
            if (agent.control.enabled) try state.ctx.agent.registerWithSpec("reduced_motion", null, reducedMotionCommand, .{
                .description = "Set the reduced-motion override: on, off, or system to read the device setting again. Runs under agent control start off.",
                .args = &.{.{ .name = "value", .type = "string", .required = true, .doc = "on, off or system." }},
                .example = "gk-ctl call reduced_motion value=on",
            });
            if (safe_override) |o| {
                var line: [160]u8 = undefined;
                hostlog.line(.info, "%s", .{o.describe(&line).ptr});
            }
            const backing = config.gpa orelse if (builtin.mode == .debug) state.debug_gpa.allocator() else a;
            errdefer if (builtin.mode == .debug and config.gpa == null) {
                _ = state.debug_gpa.deinit();
            };
            if (host.profiler.enabled) {
                state.counting_gpa = .{ .backing = backing };
                state.ctx.gpa = state.counting_gpa.allocator();
            } else state.ctx.gpa = backing;
            errdefer state.ctx.agent.deinit();
            if (agent.control.enabled) try state.ctx.agent.registerWithSpec("gk.freeze", null, freezeCommand, .{
                .description = "Freeze the game thread (a busy spin, no frames) to check the freeze watchdog.",
                .args = &.{.{ .name = "seconds", .type = "number", .required = true, .doc = "How long, 1 to 25 (gk-ctl waits 30 s for the reply)." }},
                .example = "gk-ctl call gk.freeze seconds=8",
            });
            if (parsed.flags.listen) |port| {
                try state.ctx.agent.listen(port, config.app_name orelse config.title);
                state.ctx.agent_active = true;
            }
            // A run under agent control must look the same on a phone with Remove animations on: reduced motion is off
            // until the script or `gk-ctl` turns it on.
            if (state.ctx.driven() or state.ctx.agent_active) host.accessibility.setReducedMotion(false);
            errdefer if (devtools.enabled) {
                if (state.ctx.dev) |dev| {
                    dev.detach(&state.ctx);
                    dev.deinit();
                }
                state.ctx.dev_mixers.detachAll();
            };
            const dev_scope = devtools.builtins.enter(&state.ctx);
            defer dev_scope.leave();
            try state.game.init(&state.ctx, args);
            state.ctx.restore_image = null;
            if (parsed.flags.script == null and !parsed.flags.headless) host.watchdog.start(config.watchdog) catch |failure| {
                hostlog.line(.warn, "GabKit watchdog: %s", .{hostlog.errorText(failure).ptr});
            };
            return state;
        }

        fn reducedMotionCommand(_: ?*anyopaque, args: []const u8) anyerror!void {
            host.accessibility.setReducedMotion(try host.accessibility.parseChoice(args));
        }

        fn freezeCommand(_: ?*anyopaque, args: []const u8) anyerror!void {
            host.watchdog.freezeFor(try host.watchdog.parseFreezeSeconds(args) * std.time.ms_per_s);
        }

        fn init(out: [*c]?*anyopaque, argc: c_int, argv: [*c][*c]u8) callconv(.c) sdl.SDL_AppResult {
            out[0] = null;
            out[0] = initialize(argc, argv) catch |failure| return report(failure);
            return sdl.SDL_APP_CONTINUE;
        }

        fn iterate(raw: ?*anyopaque) callconv(.c) sdl.SDL_AppResult {
            host.watchdog.beat();
            const state: *State = @ptrCast(@alignCast(raw orelse return sdl.SDL_APP_FAILURE));
            advance(state) catch |failure| return report(failure);
            return if (state.ctx.stop) sdl.SDL_APP_SUCCESS else sdl.SDL_APP_CONTINUE;
        }

        fn synchronizeLifecycle(state: *State) !bool {
            const life = state.life.poll();
            const ctx = &state.ctx;
            if (life.suspended) {
                host.watchdog.background();
                host.haptics.suspended();
                perf_hint.suspended();
                state.clock.reset();
                ctx.last_frame_ns = null;
                try lostContacts(state);
                try deliverGame(state, .background);
                // After the game's own save; the watchdog is suspended (`watchdog.background`), so the write needs no grace. It may be
                // the last chance to persist the cache (Android kills the process without a quit).
                ctx.device.savePipelineCache();
            }
            if (life.low_memory) try deliverGame(state, .low_memory);
            if (life.resumed) {
                host.power.reapplyFrameCap();
                host.watchdog.foreground();
                host.haptics.resumed();
                host.accessibility.refresh();
                ctx.metrics = try Metrics.fetchWith(ctx.window, ctx.safe_override);
                ctx.syncGestures();
                try deliverGame(state, .{ .resized = ctx.metrics });
                // A driven run got its one sample at the start.
                ctx.clock_due = !ctx.clockDriven();
                try deliverGame(state, .foreground);
            }
            if (life.terminating) {
                ctx.stop = true;
                try deliverGame(state, .terminating);
            }
            return life.active;
        }

        fn advance(state: *State) !void {
            const ctx = &state.ctx;
            perf_hint.markStart();
            const dev_scope = devtools.builtins.enter(ctx);
            defer dev_scope.leave();
            try drainDeferred(state);
            if (ctx.stop) return;
            // Before the minimized early return: a hidden game still restarts into a new build.
            if (@hasDecl(Game, "boundary")) {
                state.game.boundary(ctx);
                if (ctx.stop) return;
            }
            if (!try synchronizeLifecycle(state) or state.minimized or state.occluded) {
                if (host.profiler.enabled) {
                    ctx.agent.pollCaptureDeadline();
                    if (ctx.agent.finished()) ctx.stop = true;
                }
                // Desktop callbacks may keep running when the platform has no blocking pump.
                sdl.SDL_Delay(16);
                ctx.last_frame_ns = null;
                return;
            }
            if (ctx.stop) return;
            // Poll only while a keyboard can be up: neither the Java side nor UIKit has an event channel into SDL.
            if (ctx.keyboard_inset != 0 or sdl.SDL_TextInputActive(ctx.window))
                try setKeyboardInset(state, @floatFromInt(host.keyboard.bottom()));
            if (ctx.stop) return;
            perf_hint.ensureSession();
            const now = sdl.SDL_GetTicksNS();
            if (comptime host.gpu.gpu_clock.available) host.gpu.gpu_clock.sync(ctx.device.handle, ctx.window, host.profiler.global.measuring());
            const initial_dev = if (devtools.enabled) ctx.dev else null;
            const early_profile = host.profiler.enabled and initial_dev != null;
            if (early_profile) host.profiler.global.beginFrame();
            defer if (early_profile) host.profiler.global.discardFrame();
            if (initial_dev) |d| {
                const watch_zone = host.profiler.zone("frame.devtools.watch");
                defer watch_zone.end();
                d.pollOverrides(now);
            }
            // A fixed step runs one tick per frame and tells time by frame count, so a run is the same on any machine.
            const fixed = ctx.agent.fixed_hz;
            const time_controls = if (initial_dev) |d| d.timeFor(ctx) else null;
            const clock_now = if (fixed != null) 0 else if (time_controls) |t| t.scaledNow(now) else ctx.agent.clockNs(now);
            const dt = 1 / @as(f32, @floatFromInt(fixed orelse state.clock.hz));
            const time = if (fixed != null) seconds(ctx.agent.timeNs()) else seconds(now -| ctx.origin);
            if (ctx.agent.on) {
                // A scripted release may arrive in the frame the hold ends: notice the hold first.
                try pollLongPress(state, time, now);
                if (ctx.stop) return;
                for (ctx.agent.pump()) |scripted| try deliverAgent(state, scripted);
                try deliverPendingResize(state);
                if (ctx.agent.finished()) ctx.stop = true;
                if (ctx.stop) return;
                // A scripted capture waits for publication without consuming simulation frames.
                if (host.profiler.enabled and ctx.agent.capture_waiting) {
                    sdl.SDL_Delay(1);
                    return;
                }
            }
            try pollLongPress(state, time, now);
            if (ctx.stop) return;
            try pollClock(state, now);
            if (ctx.stop) return;
            const dev = if (devtools.enabled) ctx.dev else null;
            var ticks: u8 = 1;
            var alpha: f32 = 0;
            if (fixed == null) {
                // Live control may run the clock fast or slow; it is the real time otherwise.
                const step = state.clock.advance(clock_now);
                ticks = step.ticks;
                alpha = step.alpha;
            }
            {
                if (host.profiler.enabled and !early_profile) host.profiler.global.beginFrame();
                defer if (host.profiler.enabled) host.profiler.global.endFrame();
                const frame_zone = host.profiler.zone("frame");
                defer frame_zone.end();
                // Live shader reload applies at this boundary even while the game is paused.
                if (comptime host.shader_reload.enabled) host.shader_reload.boundary();
                if (dev) |d| {
                    const dev_zone = host.profiler.zone("frame.devtools");
                    defer dev_zone.end();
                    d.boundary(ctx, dt) catch |err| {
                        hostlog.line(.warn, "GabKit dev tools panel disabled: %s", .{hostlog.errorText(err).ptr});
                        d.disablePanel(ctx);
                    };
                }
                // Paused, or running at another speed, under live control.
                if (dev) |d| {
                    ticks = d.timeFor(ctx).tickPlan(fixed != null, ticks, state.clock.max_catch_up);
                } else if (ctx.agent.on) ticks = ctx.agent.tickPlan(fixed != null, ticks, state.clock.max_catch_up);
                if (host.profiler.enabled) {
                    host.profiler.global.setTicks(ticks);
                    host.power.plotFrame();
                }
                for (0..ticks) |_| {
                    const tick_zone = host.profiler.zone("frame.tick");
                    defer tick_zone.end();
                    try state.game.tick(ctx, dt);
                    if (ctx.stop) return;
                }
                const draw_zone = host.profiler.zone("frame.draw");
                defer draw_zone.end();
                // GPU creation and submits are only legal at the drawer's frame boundary: `Drawer.present` closes this window.
                host.gpu.Guard.compose_open = true;
                defer host.gpu.Guard.compose_open = false;
                ctx.frame_dt = frameDt(if (fixed != null) dt else null, ctx.last_frame_ns, now);
                ctx.last_frame_ns = now;
                try state.game.frame(ctx, alpha);
            }
            ctx.device.tickPipelineCache();
            perf_hint.endFrame();
            if (ctx.agent.on) {
                ctx.agent.endFrame();
                if (ctx.agent.finished()) ctx.stop = true;
                ctx.agent.pace();
            }
        }

        /// `gk-ctl get metrics` everywhere; the live `safe_area` and `device` commands in desktop builds with agent control.
        fn registerFakeInsets(state: *State) !void {
            try state.ctx.agent.registerQueryWithSpec("metrics", &state.ctx, metricsQuery, .{
                .description = "Window and drawable size, display scale, safe insets in drawable pixels and where they come from.",
                .example = "gk-ctl get metrics",
            });
            if (comptime !agent.control.enabled or is_mobile) return;
            try state.ctx.agent.registerWithSpec("safe_area", state, safeAreaCommand, .{
                .description = "Fake the safe insets (window points) and tell the game: L,T,R,B. Keeps a device's gesture insets and DPI. `off` or `none` returns to the platform's safe area.",
                .example = "gk-ctl call safe_area 0,47,0,34",
            });
            try state.ctx.agent.registerWithSpec("device", state, deviceCommand, .{
                .description = "Switch to a phone preset: resizes the window, fakes its safe insets and DPI. NAME or NAME:landscape; `off` or `none` returns to the platform's safe area (the window keeps its size). Fails with WindowNotResized when the window keeps another size.",
                .example = "gk-ctl call device iphone_x:landscape",
            });
        }

        fn deliverPendingResize(state: *State) !void {
            if (!state.resize_pending) return;
            state.resize_pending = false;
            try deliver(state, .{ .resized = state.ctx.metrics });
        }

        /// Sets (or with null clears) the override, resizes the window when `window` is given, refetches the metrics and
        /// queues `.resized`. `error.WindowNotResized` when the window did not take the size; the override still applies.
        fn setSafeOverride(state: *State, override: ?SafeOverride, window: ?[2]u16) !void {
            const ctx = &state.ctx;
            ctx.safe_override = override;
            if (window) |size| {
                if (!sdl.SDL_SetWindowSize(ctx.window, size[0], size[1])) hostlog.line(.warn, "gk: the window did not resize: %s", .{sdl.SDL_GetError()});
                _ = sdl.SDL_SyncWindow(ctx.window);
            }
            ctx.metrics = try Metrics.fetchWith(ctx.window, ctx.safe_override);
            ctx.syncGestures();
            state.resize_pending = true;
            if (window) |size| if (!windowIs(ctx.metrics, size)) {
                warnWindowSize(ctx.metrics, size);
                return error.WindowNotResized;
            };
        }

        fn isOff(args: []const u8) bool {
            return std.mem.eql(u8, args, "off") or std.mem.eql(u8, args, "none");
        }

        fn safeAreaCommand(userdata: ?*anyopaque, args: []const u8) anyerror!void {
            const state: *State = @ptrCast(@alignCast(userdata.?));
            const text = std.mem.trim(u8, args, " \t\r\n");
            if (isOff(text)) return setSafeOverride(state, null, null);
            const insets = agent.flags.parseInsets(text) orelse {
                logHint("safe_area", agent.flags.hint("--gk-safe-area"));
                return error.InvalidInsets;
            };
            const device = if (state.ctx.safe_override) |o| o.device else null;
            try setSafeOverride(state, SafeOverride.init(device, insets), null);
        }

        fn deviceCommand(userdata: ?*anyopaque, args: []const u8) anyerror!void {
            const state: *State = @ptrCast(@alignCast(userdata.?));
            const text = std.mem.trim(u8, args, " \t\r\n");
            if (isOff(text)) return setSafeOverride(state, null, null);
            const selection = device_presets.parse(text) orelse {
                logHint("device", agent.flags.hint("--gk-device"));
                return error.UnknownDevice;
            };
            try setSafeOverride(state, SafeOverride.init(selection, null), device_presets.resolve(selection).window);
        }

        inline fn deliverGame(state: *State, payload: Event) !void {
            const ctx = &state.ctx;
            const dev_scope = devtools.builtins.enter(ctx);
            defer dev_scope.leave();
            try state.game.event(ctx, payload);
        }

        inline fn deliver(state: *State, payload: Event) !void {
            _ = try deliverReport(state, payload);
        }

        /// `deliver`, saying whether the dev tools consumed the event (the game then never saw it).
        inline fn deliverReport(state: *State, payload: Event) !bool {
            const ctx = &state.ctx;
            if (devtools.enabled) if (ctx.dev) |dev| {
                if (try dev.consume(ctx, payload)) return true;
            };
            try deliverGame(state, payload);
            return false;
        }

        inline fn keyPayload(ctx: *const Context, raw: *const sdl.SDL_Event, edit_keys: bool) Event {
            if (raw.type == sdl.SDL_EVENT_KEY_DOWN) {
                if (raw.key.key == sdl.SDLK_AC_BACK and !raw.key.repeat) return .back;
                if (edit_keys and sdl.SDL_TextInputActive(ctx.window)) {
                    if (mapKey(raw.key.key, raw.key.mod, raw.key.repeat)) |key| return .{ .key = key };
                }
            }
            return .{ .sdl = raw };
        }

        inline fn deliverKey(state: *State, raw: *const sdl.SDL_Event) !void {
            const ctx = &state.ctx;
            const payload = keyPayload(ctx, raw, ctx.edit_keys);
            if (devtools.enabled) if (ctx.dev) |dev| {
                if (try dev.consumeKey(ctx, raw, payload)) return;
                const game_edit_keys = dev.gameEditKeys(ctx);
                if (game_edit_keys != ctx.edit_keys)
                    return deliverGame(state, keyPayload(ctx, raw, game_edit_keys));
            };
            try deliverGame(state, payload);
        }

        inline fn devPointer(ctx: *const Context) bool {
            if (devtools.enabled) if (ctx.dev) |dev| return dev.visible();
            return false;
        }

        inline fn deliverHoverWheel(state: *State, payload: Event, fallback: ?*const sdl.SDL_Event) !void {
            const ctx = &state.ctx;
            if (!devtools.enabled or ctx.hover_and_wheel) return deliver(state, payload);
            if (devtools.enabled) if (ctx.dev) |dev| {
                if (try dev.consume(ctx, payload)) return;
            };
            if (fallback) |raw| try deliver(state, .{ .sdl = raw });
        }

        /// A hold is noticed once per press. Under a fixed step it is counted in whole frames, which f32 seconds
        /// cannot do exactly once the run is long.
        fn pollLongPress(state: *State, time: f32, now: u64) !void {
            const ctx = &state.ctx;
            if (devtools.enabled) if (ctx.dev) |dev| if (dev.touchPoll(touchClock(ctx, now))) {
                // The fingers that made the gesture went to the game too until it fired: they end now, before the tools
                // change what a `pointer_cancel` would reach.
                try cancelPointer(state);
                try cancelFingers(state);
                dev.touchToggle();
                return;
            };
            const fired = if (ctx.agent.fixed_hz) |hz| held: {
                const p = &ctx.pointer;
                if (!p.pressed or p.long_press_fired or p.moved or !(p.cfg.long_press_time > 0)) break :held false;
                // The 1e-3 frame forgives long_press_time * hz landing just above a whole number.
                const needed: u32 = @intFromFloat(@min(@ceil(p.cfg.long_press_time * @as(f32, @floatFromInt(hz)) - 1e-3), 1e9));
                if (ctx.agent.frame -% ctx.agent.press_frame < needed) break :held false;
                p.long_press_fired = true;
                break :held true;
            } else ctx.pointer.pollLongPress(time);
            if (!fired) return;
            var snapshot = ctx.pointer.peek(ctx.pointer.last, time);
            snapshot.type = .long_press;
            try deliver(state, .{ .long_press = snapshot });
        }

        /// `Event.clock`: the device's clocks when one is due. A driven run gets `ClockConfig.driven` once, at the start.
        fn pollClock(state: *State, now: u64) !void {
            const ctx = &state.ctx;
            const cfg = ctx.clock_cfg orelse return;
            const driven = ctx.clockDriven();
            if (!ctx.clock_due and (driven or now < ctx.clock_next_ns)) return;
            ctx.clock_due = false;
            ctx.clock_next_ns = now +| @as(u64, cfg.period_s) * std.time.ns_per_s;
            const sample = if (driven) cfg.driven else host.device_clock.read() orelse return;
            try deliver(state, .{ .clock = sample });
        }

        /// Scripted input enters the same paths as SDL's: pointer positions are drawable pixels, keys and text become
        /// SDL events, and the pointer clock is the simulated frame time under a fixed step and the real clock under
        /// live control without one. The pointer has a reserved id, so a real mouse or finger cannot interleave with a
        /// scripted gesture.
        fn deliverAgent(state: *State, scripted: agent.Input) !void {
            const ctx = &state.ctx;
            const pointer: Pointer = .{ .touch = .{ .device = std.math.maxInt(sdl.SDL_TouchID), .finger = std.math.maxInt(sdl.SDL_FingerID) } };
            // Under a fixed step pointerEvent stamps the simulated time itself and ignores `time`; without one, only live
            // control injects input, and the stamp is the real clock like a real pointer's.
            std.debug.assert(ctx.agent.fixed_hz != null or ctx.agent.listening());
            const time = if (ctx.agent.fixed_hz != null) ctx.origin else sdl.SDL_GetTicksNS();
            var e: sdl.SDL_Event = undefined;
            switch (scripted) {
                .pointer_down => |p| return contactEvent(state, pointer, .down, p, time, 1),
                .pointer_move => |p| return contactEvent(state, pointer, .move, p, time, 1),
                .pointer_up => |p| return contactEvent(state, pointer, .up, p, time, 1),
                .pointer_cancel => return contactEvent(state, pointer, .cancel, .{ .x = 0, .y = 0 }, time, 1),
                .finger => |f| {
                    if (ctx.fingers_cfg == null) {
                        ctx.agent.failInput("finger steps need Config.fingers; this game did not opt in", .{});
                        ctx.agent.held_fingers = 0;
                        return;
                    }
                    const id: Pointer = .{ .touch = .{ .device = std.math.maxInt(sdl.SDL_TouchID), .finger = std.math.maxInt(sdl.SDL_FingerID) - 1 - @as(sdl.SDL_FingerID, f.index) } };
                    return contactEvent(state, id, switch (f.phase) {
                        .down => .down,
                        .move => .move,
                        .up => .up,
                        .cancel => .cancel,
                    }, f.pos, time, 1);
                },
                .hover => |p| {
                    if (!ctx.hover_and_wheel and !devPointer(ctx)) return ctx.agent.failInput("hover needs Config.hover_and_wheel = true; this game did not opt in", .{});
                    return deliverHoverWheel(state, .{ .hover = p }, null);
                },
                .wheel => |w| {
                    if (!ctx.hover_and_wheel and !devPointer(ctx)) return ctx.agent.failInput("wheel needs Config.hover_and_wheel = true; this game did not opt in", .{});
                    return deliverHoverWheel(state, .{ .wheel = w }, null);
                },
                .key => |k| {
                    const sdl_key = keyToSdl(k.key, k.shift, k.ctrl, k.alt);
                    e = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .scancode = sdl.SDL_GetScancodeFromKey(sdl_key.code, null), .key = sdl_key.code, .mod = sdl_key.mod, .down = true } };
                },
                .key_raw => |k| e = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .scancode = sdl.SDL_GetScancodeFromKey(k.code, null), .key = k.code, .mod = k.mod, .down = true } },
                .pad => |q| e = switch (q) {
                    .connect => .{ .gdevice = .{ .type = sdl.SDL_EVENT_GAMEPAD_ADDED, .which = host.pad.agent_id } },
                    .disconnect => .{ .gdevice = .{ .type = sdl.SDL_EVENT_GAMEPAD_REMOVED, .which = host.pad.agent_id } },
                    .button => |b| .{ .gbutton = .{
                        .type = if (b.down) sdl.SDL_EVENT_GAMEPAD_BUTTON_DOWN else sdl.SDL_EVENT_GAMEPAD_BUTTON_UP,
                        .which = host.pad.agent_id,
                        .button = @intFromEnum(b.button),
                        .down = b.down,
                    } },
                    .axis => |m| .{ .gaxis = .{
                        .type = sdl.SDL_EVENT_GAMEPAD_AXIS_MOTION,
                        .which = host.pad.agent_id,
                        .axis = @intFromEnum(m.axis),
                        .value = @intFromFloat(std.math.clamp(m.value, -1, 1) * 32767),
                    } },
                },
                .key_up => |k| e = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_UP, .scancode = sdl.SDL_GetScancodeFromKey(k.code, null), .key = k.code, .mod = k.mod, .down = false } },
                .text => |bytes| {
                    // SDL only sends text while text input is active; a script that types into nothing is wrong.
                    if (!sdl.SDL_TextInputActive(ctx.window)) {
                        ctx.agent.failInput("text input is not active; the game must call startText or startTextWith before the text step", .{});
                        return;
                    }
                    var buf: [agent.format.max_text + 1:0]u8 = undefined;
                    @memcpy(buf[0..bytes.len], bytes);
                    buf[bytes.len] = 0;
                    e = .{ .text = .{ .type = sdl.SDL_EVENT_TEXT_INPUT, .text = &buf } };
                },
            }
            try dispatch(state, &e);
        }

        fn event(raw: ?*anyopaque, e: [*c]sdl.SDL_Event) callconv(.c) sdl.SDL_AppResult {
            const state: *State = @ptrCast(@alignCast(raw orelse return sdl.SDL_APP_CONTINUE));
            // Before SDL restarts the game's audio stream: `host.music.activeBeforeForeground` is what the player's music was doing.
            if (e[0].type == sdl.SDL_EVENT_WILL_ENTER_FOREGROUND) host.music.noteWillEnterForeground();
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
                        // SDL hides its input category by default, which is why this one is not `hostlog.line`.
                        if (comptime hostlog.harden) hostlog.line(.warn, "GabKit deferred SDL event queue or payload exceeded its capacity", .{}) else sdl.SDL_LogWarn(sdl.SDL_LOG_CATEGORY_INPUT, "GabKit deferred SDL event queue or payload exceeded its capacity");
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
            // The pacing hint depends on the panel's refresh rate (docs/host.md "Device power and thermal").
            if (e.type == sdl.SDL_EVENT_DISPLAY_CURRENT_MODE_CHANGED) host.power.reapplyFrameCap();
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
                    try lostContacts(state);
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
            host.haptics.noteInput(e);
            ctx.agent.recordPad(e);
            switch (e.type) {
                sdl.SDL_EVENT_WINDOW_RESIZED, sdl.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED, sdl.SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED, sdl.SDL_EVENT_WINDOW_SAFE_AREA_CHANGED => {
                    ctx.metrics = try Metrics.fetchWith(ctx.window, ctx.safe_override);
                    ctx.syncGestures();
                    try deliver(state, .{ .resized = ctx.metrics });
                },
                sdl.SDL_EVENT_WINDOW_FOCUS_LOST => {
                    // The Alt release would go to another window.
                    ctx.alt_alone = false;
                    try lostContacts(state);
                },
                sdl.SDL_EVENT_KEY_DOWN => {
                    if (host.profiler.enabled and ctx.profiler_key != 0 and e.key.key == ctx.profiler_key) {
                        if (!e.key.repeat) host.profiler.global.overlay = !host.profiler.global.overlay;
                        return;
                    }
                    ctx.alt_alone = ctx.alt_tap and (e.key.key == sdl.SDLK_LALT or e.key.key == sdl.SDLK_RALT);
                    ctx.agent.recordKey(e.key.key, e.key.mod, e.key.repeat);
                    try deliverKey(state, e);
                },
                sdl.SDL_EVENT_KEY_UP => {
                    const is_alt = e.key.key == sdl.SDLK_LALT or e.key.key == sdl.SDLK_RALT;
                    const tap = ctx.alt_alone and is_alt;
                    if (is_alt) ctx.alt_alone = false;
                    if (tap) try deliver(state, .alt_tap);
                    try deliverKey(state, e);
                },
                sdl.SDL_EVENT_SCREEN_KEYBOARD_SHOWN => try deliver(state, .keyboard_shown),
                sdl.SDL_EVENT_SCREEN_KEYBOARD_HIDDEN => try deliver(state, .keyboard_hidden),
                sdl.SDL_EVENT_TEXT_INPUT => {
                    ctx.agent.recordText(std.mem.span(e.text.text));
                    try deliver(state, .{ .text = std.mem.span(e.text.text) });
                },
                sdl.SDL_EVENT_TEXT_EDITING => try deliver(state, .{ .editing = .{
                    .text = std.mem.span(e.edit.text),
                    .start = e.edit.start,
                    .length = e.edit.length,
                } }),
                sdl.SDL_EVENT_MOUSE_BUTTON_DOWN, sdl.SDL_EVENT_MOUSE_BUTTON_UP => {
                    if (e.button.which == sdl.SDL_TOUCH_MOUSEID) return;
                    if (ctx.raw_mouse_buttons and (e.button.button == sdl.SDL_BUTTON_RIGHT or e.button.button == sdl.SDL_BUTTON_MIDDLE))
                        try deliver(state, .{ .sdl = e });
                    if (e.button.button == sdl.SDL_BUTTON_RIGHT) {
                        if (e.type == sdl.SDL_EVENT_MOUSE_BUTTON_DOWN) ctx.alt_alone = false;
                        if (ctx.secondary_button and e.type == sdl.SDL_EVENT_MOUSE_BUTTON_DOWN)
                            try deliver(state, .{ .secondary_down = mousePosition(ctx.metrics, e.button.x, e.button.y) });
                        return;
                    }
                    if (e.button.button != sdl.SDL_BUTTON_LEFT) return;
                    try contactEvent(state, .{ .mouse = e.button.which }, if (e.type == sdl.SDL_EVENT_MOUSE_BUTTON_DOWN) .down else .up, mousePosition(ctx.metrics, e.button.x, e.button.y), e.button.timestamp, 1);
                },
                sdl.SDL_EVENT_MOUSE_MOTION => {
                    if (e.motion.which == sdl.SDL_TOUCH_MOUSEID) return;
                    const position = mousePosition(ctx.metrics, e.motion.x, e.motion.y);
                    // A hovering pen is not a mouse: it gets no hover (a touch screen shows none); only its contact is a pointer.
                    if ((ctx.hover_and_wheel or devPointer(ctx)) and ctx.active_pointer == null and e.motion.which != sdl.SDL_PEN_MOUSEID) {
                        ctx.pointer_device = .mouse;
                        try deliverHoverWheel(state, .{ .hover = position }, null);
                    }
                    try contactEvent(state, .{ .mouse = e.motion.which }, .move, position, e.motion.timestamp, 1);
                },
                sdl.SDL_EVENT_WINDOW_MOUSE_LEAVE => if ((ctx.hover_and_wheel or devPointer(ctx)) and e.window.windowID == sdl.SDL_GetWindowID(ctx.window))
                    try deliverHoverWheel(state, .hover_leave, e)
                else
                    try deliver(state, .{ .sdl = e }),
                sdl.SDL_EVENT_MOUSE_WHEEL => if (ctx.hover_and_wheel or devPointer(ctx)) {
                    if (e.wheel.which == sdl.SDL_TOUCH_MOUSEID) return;
                    try deliverHoverWheel(state, .{ .wheel = .{
                        .position = mousePosition(ctx.metrics, e.wheel.mouse_x, e.wheel.mouse_y),
                        .dx = e.wheel.x,
                        .dy = e.wheel.y,
                        .flipped = e.wheel.direction == sdl.SDL_MOUSEWHEEL_FLIPPED,
                    } }, e);
                } else try deliver(state, .{ .sdl = e }),
                sdl.SDL_EVENT_FINGER_DOWN, sdl.SDL_EVENT_FINGER_UP, sdl.SDL_EVENT_FINGER_MOTION, sdl.SDL_EVENT_FINGER_CANCELED => {
                    if (e.tfinger.touchID == sdl.SDL_MOUSE_TOUCHID) return;
                    try contactEvent(state, .{ .touch = .{ .device = e.tfinger.touchID, .finger = e.tfinger.fingerID } }, switch (e.type) {
                        sdl.SDL_EVENT_FINGER_DOWN => .down,
                        sdl.SDL_EVENT_FINGER_UP => .up,
                        sdl.SDL_EVENT_FINGER_CANCELED => .cancel,
                        else => .move,
                    }, .{ .x = e.tfinger.x * ctx.metrics.pixels[0], .y = e.tfinger.y * ctx.metrics.pixels[1] }, e.tfinger.timestamp, e.tfinger.pressure);
                },
                else => try deliver(state, .{ .sdl = e }),
            }
        }

        fn setKeyboardInset(state: *State, px: f32) !void {
            if (px == state.ctx.keyboard_inset) return;
            state.ctx.keyboard_inset = px;
            try deliver(state, .{ .keyboard_inset = px });
        }

        const Action = enum { down, move, up, cancel };

        fn pointerEvent(state: *State, id: Pointer, action: Action, pos: input.Vec2, time: u64) !void {
            _ = try pointerEventReport(state, id, action, pos, time);
        }

        /// True when the dev tools consumed the `pointer_down` (the game never saw it).
        fn pointerEventReport(state: *State, id: Pointer, action: Action, pos: input.Vec2, time: u64) !bool {
            const ctx = &state.ctx;
            // Under a fixed step every pointer event, real ones too, is stamped with simulated time, so the tracker never
            // compares SDL's wall clock with frame time.
            const t = if (ctx.agent.fixed_hz != null) seconds(ctx.agent.timeNs()) else seconds(time -| ctx.origin);
            // The device is the one of the pointer that is delivered: a second finger, or a mouse while one is down, is
            // dropped and must not change what the event in progress reads.
            if (action == .down) {
                ctx.alt_alone = false;
                if (ctx.active_pointer != null) return false;
                ctx.pointer_device = deviceOf(id);
                ctx.agent.recordDown(pos);
                ctx.agent.press_frame = ctx.agent.frame;
                ctx.active_pointer = id;
                ctx.pointer.down(pos, t, false);
                return try deliverReport(state, .{ .pointer_down = pos });
            }
            if (!std.meta.eql(ctx.active_pointer orelse return false, id)) return false;
            ctx.pointer_device = deviceOf(id);
            switch (action) {
                .down => unreachable,
                .move => try deliver(state, .{ .pointer_move = ctx.pointer.peek(pos, t) }),
                .up => {
                    ctx.active_pointer = null;
                    const released = ctx.pointer.up(pos, t);
                    ctx.agent.recordUp(pos, released.type);
                    try deliver(state, .{ .pointer_up = released });
                },
                .cancel => try cancelPointer(state),
            }
            return false;
        }

        /// A contact. Without `Config.fingers`, or for one the table does not track (a pen's mouse events, the mouse
        /// when `FingerConfig.mouse` is off), exactly `pointerEvent`. Otherwise the legacy `pointer_*` event of the
        /// contact that is the UI pointer comes first, then `Event.finger`.
        fn contactEvent(state: *State, id: Pointer, action: Action, pos: input.Vec2, time: u64, pressure: f32) !void {
            const ctx = &state.ctx;
            if (devtools.enabled) if (ctx.dev) |dev| if (devGesture(state, dev, id, action, pos, time)) return;
            const cfg = ctx.fingers_cfg orelse return pointerEvent(state, id, action, pos, time);
            const tracked = switch (id) {
                .mouse => |which| cfg.mouse and which != sdl.SDL_PEN_MOUSEID,
                .touch => true,
            };
            if (!tracked) {
                // SDL sends the pen's mouse press before its touch. In `.captured` mode the pen takes the UI pointer only
                // when UI claims it, so the predicate is asked here too; a refused press is left to the touch contact.
                if (action == .down and id == .mouse and id.mouse == sdl.SDL_PEN_MOUSEID and cfg.ui_pointer == .captured and ctx.active_pointer == null) {
                    if (ctx.finger_capture) |c| if (!c.claims(c.userdata, pos) and !overDev(ctx, pos)) return;
                }
                return pointerEvent(state, id, action, pos, time);
            }
            if (action == .down) return contactDown(state, cfg, id, pos, time, pressure);
            _ = try pointerEventReport(state, id, action, pos, time);
            const slot = ctx.fingers.find(id) orelse return;
            var finger = ctx.fingers.slots[slot].?.finger;
            finger.phase = switch (action) {
                .down => unreachable,
                .move => .move,
                .up => .up,
                .cancel => .cancel,
            };
            // A cancel carries no position worth trusting (a script's has none).
            if (action != .cancel) finger.pos = pos;
            finger.pressure = pressure;
            if (action == .move) ctx.fingers.slots[slot].?.finger = finger else {
                ctx.fingers.slots[slot] = null;
                ctx.fingers.full_warned = false;
            }
            try deliverGame(state, .{ .finger = finger });
        }

        fn contactDown(state: *State, cfg: FingerConfig, id: Pointer, pos: input.Vec2, time: u64, pressure: f32) !void {
            const ctx = &state.ctx;
            ctx.alt_alone = false;
            if (ctx.fingers.find(id) != null) return;
            const slot = ctx.fingers.lowestFree() orelse {
                if (agentFingerIndex(id)) |n| {
                    ctx.agent.forgetFingers(@as(u16, 1) << @intCast(n));
                    ctx.agent.failInput("finger {d}: all {d} finger slots are in use", .{ n, input.max_fingers });
                    return;
                }
                if (!ctx.fingers.full_warned) {
                    ctx.fingers.full_warned = true;
                    hostlog.line(.warn, "GabKit: more than %d contacts at once; the extra one is not delivered as a finger", .{@as(c_int, input.max_fingers)});
                }
                return pointerEvent(state, id, .down, pos, time);
            };
            const claimed: ?bool = if (ctx.finger_capture) |c| c.claims(c.userdata, pos) else null;
            // A press over the dev tools takes the UI pointer whatever the game's predicate says, or the panel would be dead
            // wherever the game's UI is.
            const takes_ui = ctx.active_pointer == null and (cfg.ui_pointer == .first_contact or claimed orelse true or overDev(ctx, pos));
            const dev_consumed = takes_ui and try pointerEventReport(state, id, .down, pos, time);
            const is_ui = takes_ui or penLinked(ctx.active_pointer, id);
            const captured = dev_consumed or overDev(ctx, pos) or (claimed orelse (is_ui and ctx.pointer.handled));
            const finger: input.Finger = .{ .id = slot, .phase = .down, .pos = pos, .pressure = pressure, .device = if (deviceOf(id) == .mouse) .mouse else .touch, .captured = captured };
            ctx.fingers.slots[slot] = .{ .key = id, .finger = finger };
            try deliverGame(state, .{ .finger = finger });
        }

        /// The dev tools' touch gesture (docs/devtools.md "Dev tools by touch") sees every finger before the game. True when
        /// the contact belongs to a gesture that fired: the game never sees it. The mouse and a pen are not fingers here.
        fn devGesture(state: *State, dev: *devtools.Dev, id: Pointer, action: Action, pos: input.Vec2, time: u64) bool {
            const ctx = &state.ctx;
            const touch = switch (id) {
                .touch => |t| t,
                .mouse => return false,
            };
            if (touch.device == sdl.SDL_PEN_TOUCHID) return false;
            const clock = touchClock(ctx, time);
            if (action == .down and dev.touchBusy()) {
                var set: LiveContacts = .{};
                if (set.fetch()) dev.touchPrune(set.devices[0..set.n_devices], set.fingers[0..set.n_fingers]);
            }
            return dev.touchContact(ctx, .{ .device = touch.device, .finger = touch.finger }, touch.device == std.math.maxInt(sdl.SDL_TouchID), switch (action) {
                .down => .down,
                .move => .move,
                .up => .up,
                .cancel => .cancel,
            }, pos, clock);
        }

        /// The gesture's clock: whole frames under a fixed step, nanoseconds since the start otherwise. `now` is an SDL timestamp.
        fn touchClock(ctx: *const Context, now: u64) devtools.TouchClock {
            if (ctx.agent.fixed_hz) |hz| return .{ .now = ctx.agent.frame, .per_second = hz };
            return .{ .now = now -| ctx.origin, .per_second = std.time.ns_per_s };
        }

        /// The touch devices SDL knows and the fingers it has down on them. A lift that never arrived leaves a finger the
        /// tracker holds and SDL does not. A finger whose lift is still queued behind the contact being handled is missing too:
        /// the tracker drops it early, and that lift then arrives as a stray one.
        const LiveContacts = struct {
            const max = 32;
            devices: [max]u64 = undefined,
            fingers: [max]devtools.TouchId = undefined,
            n_devices: usize = 0,
            n_fingers: usize = 0,

            /// False when SDL cannot say, or there are too many to list.
            fn fetch(set: *LiveContacts) bool {
                var n_devices: c_int = 0;
                const devices = sdl.SDL_GetTouchDevices(&n_devices) orelse return false;
                defer sdl.SDL_free(devices);
                for (devices[0..@intCast(n_devices)]) |device| {
                    if (device == sdl.SDL_PEN_TOUCHID) continue;
                    if (set.n_devices == max) return false;
                    set.devices[set.n_devices] = device;
                    set.n_devices += 1;
                    var n_fingers: c_int = 0;
                    const fingers = sdl.SDL_GetTouchFingers(device, &n_fingers) orelse continue;
                    defer sdl.SDL_free(@ptrCast(fingers));
                    for (fingers[0..@intCast(n_fingers)]) |finger| {
                        if (set.n_fingers == max) return false;
                        set.fingers[set.n_fingers] = .{ .device = device, .finger = finger.*.id };
                        set.n_fingers += 1;
                    }
                }
                return true;
            }
        };

        /// SDL reports a pen as a mouse and as a touch device; the two contacts are one pen.
        fn penLinked(active: ?Pointer, id: Pointer) bool {
            const a = active orelse return false;
            return switch (a) {
                .mouse => |which| which == sdl.SDL_PEN_MOUSEID and id == .touch and id.touch.device == sdl.SDL_PEN_TOUCHID,
                .touch => |t| t.device == sdl.SDL_PEN_TOUCHID and id == .mouse and id.mouse == sdl.SDL_PEN_MOUSEID,
            };
        }

        /// The system took every contact (suspend, focus loss, minimize): the game sees them cancelled and the dev tools'
        /// touch gesture starts over.
        fn lostContacts(state: *State) !void {
            if (devtools.enabled) if (state.ctx.dev) |dev| dev.touchReset();
            try cancelPointer(state);
            try cancelFingers(state);
        }

        /// Every held contact ends with a cancel (suspend, focus loss, minimize), after the legacy `pointer_cancel`.
        fn cancelFingers(state: *State) !void {
            const ctx = &state.ctx;
            if (ctx.fingers_cfg == null) return;
            // The agent's held fingers are gone with the host's: its next `finger down` must work.
            var agent_mask: u16 = 0;
            for (ctx.fingers.slots) |slot| if (slot) |held| if (agentFingerIndex(held.key)) |n| {
                agent_mask |= @as(u16, 1) << @intCast(n);
            };
            ctx.agent.forgetFingers(agent_mask);
            for (&ctx.fingers.slots) |*slot| {
                var finger = (slot.* orelse continue).finger;
                slot.* = null;
                finger.phase = .cancel;
                try deliverGame(state, .{ .finger = finger });
            }
            ctx.fingers.full_warned = false;
        }

        /// The agent finger (0 to 9) behind a reserved contact id, which `deliverAgent` builds from the top of the id range.
        fn agentFingerIndex(id: Pointer) ?u8 {
            if (id != .touch or id.touch.device != std.math.maxInt(sdl.SDL_TouchID)) return null;
            const top: sdl.SDL_FingerID = std.math.maxInt(sdl.SDL_FingerID) - 1;
            const n = top -% id.touch.finger;
            return if (n < input.max_fingers) @intCast(n) else null;
        }

        /// Whether the dev tools, not the game, would take a press at `pos`.
        inline fn overDev(ctx: *const Context, pos: input.Vec2) bool {
            if (devtools.enabled) if (ctx.dev) |dev| return dev.overUi(pos);
            return false;
        }

        /// A pen (`SDL_PEN_MOUSEID`) counts as touch: it has no hover reaction a feel should show, and it taps like a finger.
        fn deviceOf(id: Pointer) PointerDevice {
            return switch (id) {
                .mouse => |which| if (which == sdl.SDL_PEN_MOUSEID) .touch else .mouse,
                .touch => .touch,
            };
        }

        fn cancelPointer(state: *State) !void {
            if (state.ctx.active_pointer == null) return;
            state.ctx.active_pointer = null;
            state.ctx.pointer.cancel();
            try deliver(state, .pointer_cancel);
        }

        fn quit(raw: ?*anyopaque, result: sdl.SDL_AppResult) callconv(.c) void {
            // Shutdown runs no frames.
            host.watchdog.stop();
            if (result == sdl.SDL_APP_FAILURE) host.crash.callbackFailure(error.SdlCallbackFailure);
            var script_exit: u8 = 0;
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
                if (devtools.enabled) {
                    if (ctx.dev) |dev| {
                        dev.detach(ctx);
                        dev.deinit();
                    } else if (ctx.tune_file != null) {
                        hostlog.line(.warn, "GabKit ignored --tune-file because the game never attached dev tools", .{});
                    }
                }
                {
                    const dev_scope = devtools.builtins.enter(ctx);
                    defer dev_scope.leave();
                    state.game.quit(ctx);
                }
                host.haptics.stop();
                if (comptime host.gpu.gpu_clock.available) host.gpu.gpu_clock.stop();
                host.power.stop();
                if (devtools.enabled) ctx.dev_mixers.detachAll();
                ctx.agent.finishRecording();
                // A capture that fails to finish (a full disk) fails the run, so it ends before the exit code is read.
                ctx.agent.endMedia();
                script_exit = ctx.agent.exitCode();
                if (script_exit == 0) script_exit = ctx.exit_code;
                const scripted = ctx.agent.has_script and !ctx.agent.script_live;
                const writer_stalled = host.profiler.enabled and ctx.agent.captureWriterStalled();
                ctx.agent.deinit();
                ctx.destroyCursors();
                host.watchdog.allowStall(5_000);
                ctx.device.savePipelineCache();
                sdl.SDL_ReleaseWindowFromGPUDevice(ctx.device.handle, ctx.window);
                ctx.device.deinit();
                sdl.SDL_DestroyWindow(ctx.window);
                sdl.SDL_DestroyMutex(state.deferred.mutex);
                // SDL is shutting down. Joining a timed-out writer would defeat the publication deadline.
                if (!writer_stalled) host.profiler.deinit();
                if (builtin.mode == .debug and Game.config.gpa == null) {
                    if (state.debug_gpa.deinit() == .leak and scripted) {
                        std.debug.print("script failed: game allocator leaked at shutdown\n", .{});
                        script_exit = agent.exit_script_failed;
                    }
                }
                std.heap.c_allocator.destroy(state);
            }
            host.assets.deinit();
            host.crash.deinit();
            // A failed script must reach the shell as exit code 2, which SDL's callback result cannot carry.
            if (script_exit != 0) {
                sdl.SDL_Quit();
                std.process.exit(script_exit);
            }
            // SDL calls SDL_Quit after the callback returns.
        }
    };
}

fn mousePosition(m: Metrics, x: f32, y: f32) input.Vec2 {
    return .{ .x = x * m.pixels[0] / m.window[0], .y = y * m.pixels[1] / m.window[1] };
}

/// `Context.frame_dt`: the fixed step when there is one, else the real time since `last` (null: no earlier frame, 0), capped.
fn frameDt(fixed_step: ?f32, last: ?u64, now: u64) f32 {
    if (fixed_step) |step| return step;
    const earlier = last orelse return 0;
    return @min(seconds(now -| earlier), max_frame_dt);
}

test "frame dt: 0 on the first frame, real time after, capped after a stall, the fixed step when fixed" {
    const ms = std.time.ns_per_ms;
    try std.testing.expectEqual(@as(f32, 0), frameDt(null, null, 5000 * ms));
    try std.testing.expectApproxEqAbs(@as(f32, 0.016), frameDt(null, 1000 * ms, 1016 * ms), 1e-6);
    try std.testing.expectEqual(max_frame_dt, frameDt(null, 1000 * ms, 9000 * ms));
    try std.testing.expectEqual(@as(f32, 0), frameDt(null, 2000 * ms, 1000 * ms));
    try std.testing.expectEqual(@as(f32, 0.5), frameDt(0.5, 1000 * ms, 9000 * ms));
}

fn seconds(ns: u64) f32 {
    return @floatCast(@as(f64, @floatFromInt(ns)) / std.time.ns_per_s);
}

fn report(failure: anyerror) sdl.SDL_AppResult {
    hostlog.line(.warn, "GabKit host: %s: %s", .{ hostlog.errorText(failure).ptr, sdl.SDL_GetError() });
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
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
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

test "time away holds: a suspend clears the clock and the frame time, and the resume frame runs no tick" {
    const Fake = struct {
        var ticks: usize = 0;
        var frames: usize = 0;
        var frame_dt: f32 = -1;

        pub fn event(_: *@This(), _: *Context, _: Event) !void {}
        pub fn tick(_: *@This(), _: *Context, _: f32) !void {
            ticks += 1;
        }
        pub fn frame(_: *@This(), ctx: *Context, _: f32) !void {
            frames += 1;
            frame_dt = ctx.frame_dt;
        }
    };
    const C = Callbacks(Fake);
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    const window = sdl.SDL_CreateWindow("Held time test", 128, 64, sdl.SDL_WINDOW_HIDDEN) orelse return error.WindowInit;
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
            .pointer = .init(.{ .max_tap_distance = 12, .max_tap_time = 0.35, .min_swipe_distance = 24, .max_swipe_time = 0.5, .move_threshold = 64, .long_press_time = 0.01 }),
            .origin = 0,
        },
        .clock = .{ .hz = 60, .max_catch_up = 4 },
    };
    _ = C.iterate(&state);
    sdl.SDL_Delay(40);
    _ = C.iterate(&state);
    try std.testing.expect(Fake.ticks >= 2);
    try std.testing.expect(state.ctx.last_frame_ns != null and state.clock.previous != null);

    var e: sdl.SDL_Event = .{ .type = sdl.SDL_EVENT_WILL_ENTER_BACKGROUND };
    _ = C.event(&state, &e);
    try std.testing.expect(state.ctx.last_frame_ns == null and state.clock.previous == null and state.clock.remainder == 0);
    const ticks = Fake.ticks;
    const frames = Fake.frames;
    // Away for longer than several ticks: nothing runs, and nothing is owed afterwards.
    for (0..4) |_| {
        sdl.SDL_Delay(20);
        _ = C.iterate(&state);
    }
    try std.testing.expectEqual(ticks, Fake.ticks);
    try std.testing.expectEqual(frames, Fake.frames);
    e.type = sdl.SDL_EVENT_DID_ENTER_FOREGROUND;
    _ = C.event(&state, &e);
    _ = C.iterate(&state);
    try std.testing.expectEqual(ticks, Fake.ticks);
    try std.testing.expectEqual(frames + 1, Fake.frames);
    try std.testing.expectEqual(@as(f32, 0), Fake.frame_dt);
    // Time runs again from the resume.
    sdl.SDL_Delay(40);
    _ = C.iterate(&state);
    try std.testing.expect(Fake.ticks > ticks);
    try std.testing.expect(Fake.frame_dt > 0 and Fake.frame_dt <= max_frame_dt);
}

test "editing keys map from SDL keycodes and modifiers" {
    const none: KeyEvent = .{ .key = undefined, .shift = false, .ctrl = false, .alt = false, .repeat = false };
    var want = none;
    want.key = .left;
    want.shift = true;
    try std.testing.expectEqual(want, mapKey(sdl.SDLK_LEFT, sdl.SDL_KMOD_LSHIFT, false));
    want = none;
    want.key = .home;
    want.ctrl = true;
    try std.testing.expectEqual(want, mapKey(sdl.SDLK_HOME, sdl.SDL_KMOD_RCTRL, false));
    want = none;
    want.key = .right;
    want.alt = true;
    want.repeat = true;
    try std.testing.expectEqual(want, mapKey(sdl.SDLK_RIGHT, sdl.SDL_KMOD_LALT, true));
    want = none;
    want.key = .enter;
    try std.testing.expectEqual(want, mapKey(sdl.SDLK_KP_ENTER, 0, false));
    want.key = .backspace;
    try std.testing.expectEqual(want, mapKey(sdl.SDLK_BACKSPACE, 0, false));
    want = none;
    want.key = .paste;
    want.shift = true;
    want.ctrl = true;
    try std.testing.expectEqual(want, mapKey(sdl.SDLK_V, sdl.SDL_KMOD_LGUI | sdl.SDL_KMOD_LSHIFT, false));
    try std.testing.expectEqual(Key.select_all, mapKey(sdl.SDLK_A, sdl.SDL_KMOD_LCTRL, false).?.key);
    try std.testing.expectEqual(Key.copy, mapKey(sdl.SDLK_C, sdl.SDL_KMOD_LGUI, false).?.key);
    try std.testing.expectEqual(Key.cut, mapKey(sdl.SDLK_X, sdl.SDL_KMOD_LCTRL, false).?.key);
    try std.testing.expectEqual(Key.escape, mapKey(sdl.SDLK_ESCAPE, 0, false).?.key);
    // A bare letter is typing, not a shortcut; AltGr reports Ctrl+Alt and must not paste. Other keys stay raw.
    try std.testing.expectEqual(@as(?KeyEvent, null), mapKey(sdl.SDLK_A, 0, false));
    try std.testing.expectEqual(@as(?KeyEvent, null), mapKey(sdl.SDLK_V, sdl.SDL_KMOD_LCTRL | sdl.SDL_KMOD_RALT, false));
    try std.testing.expectEqual(@as(?KeyEvent, null), mapKey(sdl.SDLK_Z, sdl.SDL_KMOD_LCTRL, false));
    try std.testing.expectEqual(@as(?KeyEvent, null), mapKey(sdl.SDLK_F1, 0, false));
}

test "scripted editing keys map back to the same key and modifiers" {
    for (std.enums.values(Key)) |key| {
        const sdl_key = keyToSdl(key, true, false, false);
        const mapped = mapKey(sdl_key.code, sdl_key.mod, false).?;
        try std.testing.expectEqual(key, mapped.key);
        try std.testing.expect(mapped.shift);
    }
    const word = keyToSdl(.left, false, false, true);
    try std.testing.expect(mapKey(word.code, word.mod, false).?.alt);
    const paste = keyToSdl(.paste, false, false, false);
    try std.testing.expect(mapKey(paste.code, paste.mod, false).?.ctrl);
}

test "text options become SDL text input properties" {
    const props = try textProperties(.{ .type = .email, .capitalization = .words, .autocorrect = false, .multiline = true });
    defer sdl.SDL_DestroyProperties(props);
    try std.testing.expectEqual(@as(i64, sdl.SDL_TEXTINPUT_TYPE_TEXT_EMAIL), sdl.SDL_GetNumberProperty(props, sdl.SDL_PROP_TEXTINPUT_TYPE_NUMBER, -1));
    try std.testing.expectEqual(@as(i64, sdl.SDL_CAPITALIZE_WORDS), sdl.SDL_GetNumberProperty(props, sdl.SDL_PROP_TEXTINPUT_CAPITALIZATION_NUMBER, -1));
    try std.testing.expect(!sdl.SDL_GetBooleanProperty(props, sdl.SDL_PROP_TEXTINPUT_AUTOCORRECT_BOOLEAN, true));
    try std.testing.expect(sdl.SDL_GetBooleanProperty(props, sdl.SDL_PROP_TEXTINPUT_MULTILINE_BOOLEAN, false));

    const plain = try textProperties(.{ .type = .number_password_hidden });
    defer sdl.SDL_DestroyProperties(plain);
    try std.testing.expectEqual(@as(i64, sdl.SDL_TEXTINPUT_TYPE_NUMBER_PASSWORD_HIDDEN), sdl.SDL_GetNumberProperty(plain, sdl.SDL_PROP_TEXTINPUT_TYPE_NUMBER, -1));
    // Unset capitalization leaves SDL's per-type default in force.
    try std.testing.expectEqual(@as(i64, -1), sdl.SDL_GetNumberProperty(plain, sdl.SDL_PROP_TEXTINPUT_CAPITALIZATION_NUMBER, -1));
    try std.testing.expect(sdl.SDL_GetBooleanProperty(plain, sdl.SDL_PROP_TEXTINPUT_AUTOCORRECT_BOOLEAN, false));
    try std.testing.expect(!sdl.SDL_GetBooleanProperty(plain, sdl.SDL_PROP_TEXTINPUT_MULTILINE_BOOLEAN, true));
}

test "keyboard events, editing keys, the keyboard inset and the clipboard reach the game" {
    const Fake = struct {
        const Tag = std.meta.Tag(Event);
        var last: ?Tag = null;
        var count: usize = 0;
        var key: KeyEvent = undefined;
        var inset: f32 = -1;

        pub fn event(_: *@This(), _: *Context, payload: Event) !void {
            last = payload;
            count += 1;
            if (payload == .key) key = payload.key;
            if (payload == .keyboard_inset) inset = payload.keyboard_inset;
        }
        pub fn tick(_: *@This(), _: *Context, _: f32) !void {}
        pub fn frame(_: *@This(), _: *Context, _: f32) !void {}
    };
    const C = Callbacks(Fake);
    sdl.SDL_SetMainReady();
    try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
    try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
    defer sdl.SDL_Quit();
    const window = sdl.SDL_CreateWindow("Keyboard test", 128, 64, sdl.SDL_WINDOW_HIDDEN) orelse return error.WindowInit;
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
            .pointer = .init(.{ .max_tap_distance = 12, .max_tap_time = 0.35, .min_swipe_distance = 24, .max_swipe_time = 0.5, .move_threshold = 64 }),
            .origin = 0,
        },
        .clock = .{ .hz = 60, .max_catch_up = 4 },
    };
    const ok: sdl.SDL_AppResult = sdl.SDL_APP_CONTINUE;
    var e: sdl.SDL_Event = .{ .type = sdl.SDL_EVENT_SCREEN_KEYBOARD_SHOWN };
    try std.testing.expectEqual(ok, C.event(&state, &e));
    try std.testing.expectEqual(Fake.Tag.keyboard_shown, Fake.last.?);
    e.type = sdl.SDL_EVENT_SCREEN_KEYBOARD_HIDDEN;
    try std.testing.expectEqual(ok, C.event(&state, &e));
    try std.testing.expectEqual(Fake.Tag.keyboard_hidden, Fake.last.?);

    // Only startTextWith turns on .key; plain startText and stopText keep keys raw.
    e = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .key = sdl.SDLK_LEFT, .mod = sdl.SDL_KMOD_LSHIFT, .repeat = true } };
    try std.testing.expectEqual(ok, C.event(&state, &e));
    try std.testing.expectEqual(Fake.Tag.sdl, Fake.last.?);
    try state.ctx.startText(null, 0);
    try std.testing.expectEqual(ok, C.event(&state, &e));
    try std.testing.expectEqual(Fake.Tag.sdl, Fake.last.?);
    try state.ctx.startTextWith(.{ .type = .name });
    try std.testing.expectEqual(ok, C.event(&state, &e));
    try std.testing.expectEqual(Fake.Tag.key, Fake.last.?);
    try std.testing.expectEqual(KeyEvent{ .key = .left, .shift = true, .ctrl = false, .alt = false, .repeat = true }, Fake.key);
    // A second start restarts the active input and keeps .key on.
    try state.ctx.startTextWith(.{ .type = .number });
    try std.testing.expect(sdl.SDL_TextInputActive(window));
    try std.testing.expectEqual(ok, C.event(&state, &e));
    try std.testing.expectEqual(Fake.Tag.key, Fake.last.?);
    e.key.key = sdl.SDLK_Z;
    try std.testing.expectEqual(ok, C.event(&state, &e));
    try std.testing.expectEqual(Fake.Tag.sdl, Fake.last.?);
    e.key.key = sdl.SDLK_AC_BACK;
    e.key.repeat = false;
    try std.testing.expectEqual(ok, C.event(&state, &e));
    try std.testing.expectEqual(Fake.Tag.back, Fake.last.?);
    try state.ctx.stopText();
    e.key.key = sdl.SDLK_LEFT;
    try std.testing.expectEqual(ok, C.event(&state, &e));
    try std.testing.expectEqual(Fake.Tag.sdl, Fake.last.?);

    try C.setKeyboardInset(&state, 320);
    try std.testing.expectEqual(@as(f32, 320), Fake.inset);
    try std.testing.expectEqual(@as(f32, 320), state.ctx.keyboard_inset);
    const seen = Fake.count;
    try C.setKeyboardInset(&state, 320);
    try std.testing.expectEqual(seen, Fake.count);
    try C.setKeyboardInset(&state, 0);
    try std.testing.expectEqual(@as(f32, 0), Fake.inset);

    try state.ctx.startTextWith(.{ .type = .name, .area = .{ .x = 1, .y = 2, .w = 30, .h = 10 }, .cursor = 4 });
    var rect: sdl.SDL_Rect = undefined;
    var cursor: c_int = 0;
    try std.testing.expect(sdl.SDL_GetTextInputArea(window, &rect, &cursor));
    try std.testing.expectEqual(@as(c_int, 30), rect.w);
    try std.testing.expectEqual(@as(c_int, 4), cursor);
    try state.ctx.setTextArea(.{ .x = 0, .y = 0, .w = 50, .h = 10 }, 1);
    try std.testing.expect(sdl.SDL_GetTextInputArea(window, &rect, &cursor));
    try std.testing.expectEqual(@as(c_int, 50), rect.w);
    try state.ctx.stopText();

    try state.ctx.setClipboardText("h\xc3\xa9llo");
    var small: [2]u8 = undefined;
    try std.testing.expectEqualStrings("h", state.ctx.clipboardText(&small));
    var big: [16]u8 = undefined;
    try std.testing.expectEqualStrings("h\xc3\xa9llo", state.ctx.clipboardText(&big));
}

const agent_test_policy: input.Config = .{ .max_tap_distance = 12, .max_tap_time = 0.35, .min_swipe_distance = 24, .max_swipe_time = 0.5, .move_threshold = 64 };

/// A callback shell around a stub game on an offscreen window, driven one `iterate` at a time.
fn AgentRig(comptime Game: type) type {
    return struct {
        const C = Callbacks(Game);
        mutex: *sdl.SDL_Mutex,
        window: *sdl.SDL_Window,
        state: C.State,

        fn init(rig: *@This(), policy: input.Config) !void {
            sdl.SDL_SetMainReady();
            try std.testing.expect(sdl.SDL_SetHintWithPriority(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER, sdl.SDL_HINT_OVERRIDE));
            try std.testing.expect(sdl.SDL_Init(sdl.SDL_INIT_VIDEO));
            errdefer sdl.SDL_Quit();
            rig.window = sdl.SDL_CreateWindow("Agent rig", 128, 64, sdl.SDL_WINDOW_HIDDEN) orelse return error.WindowInit;
            errdefer sdl.SDL_DestroyWindow(rig.window);
            rig.mutex = sdl.SDL_CreateMutex() orelse return error.EventQueueInit;
            rig.state = .{
                .deferred = .{ .mutex = rig.mutex },
                .game = .{},
                .ctx = .{ .window = rig.window, .device = undefined, .metrics = try Metrics.fetch(rig.window), .pointer = .init(policy), .origin = 0 },
                .clock = .{ .hz = 60, .max_catch_up = 4 },
            };
        }

        fn deinit(rig: *@This()) void {
            rig.state.ctx.agent.deinit();
            sdl.SDL_DestroyMutex(rig.mutex);
            sdl.SDL_DestroyWindow(rig.window);
            sdl.SDL_Quit();
        }

        /// Frame time instead of the wall clock, as a script or a recording runs.
        fn fixedStep(rig: *@This(), hz: u16) void {
            rig.state.ctx.agent.on = true;
            rig.state.ctx.agent.fixed_hz = hz;
            rig.state.ctx.agent.hz = hz;
        }

        fn frames(rig: *@This(), n: usize) void {
            for (0..n) |_| _ = C.iterate(&rig.state);
        }

        /// Clicks the centre of a dev tools node, so the test does not depend on the shell's layout.
        fn clickNode(rig: *@This(), panel: anytype, path: []const u8) !void {
            const rect = (try panel.screen.read(panel.screen.runtime.find(path).?)).rect;
            try rig.click(rect.x + rect.w / 2, rect.y + rect.h / 2);
        }

        fn click(rig: *@This(), x: f32, y: f32) !void {
            var raw: sdl.SDL_Event = .{ .button = .{ .type = sdl.SDL_EVENT_MOUSE_BUTTON_DOWN, .which = 1, .button = sdl.SDL_BUTTON_LEFT, .x = x, .y = y } };
            try C.handleEvent(&rig.state, &raw, true);
            raw.button.type = sdl.SDL_EVENT_MOUSE_BUTTON_UP;
            try C.handleEvent(&rig.state, &raw, true);
        }

        /// A real touch event; `timestamp` is SDL's wall clock, which a fixed step must ignore.
        fn finger(rig: *@This(), kind: u32, x: f32, y: f32, timestamp: u64) void {
            var e: sdl.SDL_Event = .{ .tfinger = .{ .type = kind, .touchID = 3, .fingerID = 5, .x = x, .y = y, .timestamp = timestamp } };
            _ = C.event(&rig.state, &e);
        }
    };
}

test "hover, leave and wheel are delivered only when asked for, and the wheel passes SDL's values through" {
    const Fake = struct {
        const Tag = std.meta.Tag(Event);
        var log: [16]Tag = undefined;
        var len: usize = 0;
        var wheel: Wheel = undefined;
        var hover: input.Vec2 = undefined;
        pub fn event(_: *@This(), _: *Context, payload: Event) !void {
            log[len] = payload;
            len += 1;
            if (payload == .wheel) wheel = payload.wheel;
            if (payload == .hover) hover = payload.hover;
        }
        pub fn tick(_: *@This(), _: *Context, _: f32) !void {}
        pub fn frame(_: *@This(), _: *Context, _: f32) !void {}
    };
    var rig: AgentRig(Fake) = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    const C = AgentRig(Fake).C;
    const window_id = sdl.SDL_GetWindowID(rig.window);
    var motion: sdl.SDL_Event = .{ .motion = .{ .type = sdl.SDL_EVENT_MOUSE_MOTION, .which = 1, .x = 10, .y = 20 } };
    var wheel: sdl.SDL_Event = .{ .wheel = .{ .type = sdl.SDL_EVENT_MOUSE_WHEEL, .which = 1, .x = 0.5, .y = 2, .mouse_x = 12, .mouse_y = 8 } };
    var leave: sdl.SDL_Event = .{ .window = .{ .type = sdl.SDL_EVENT_WINDOW_MOUSE_LEAVE, .windowID = window_id } };
    // off (the default): motion with no button is dropped, wheel and leave stay raw
    _ = C.event(&rig.state, &motion);
    _ = C.event(&rig.state, &wheel);
    _ = C.event(&rig.state, &leave);
    try std.testing.expectEqualSlices(Fake.Tag, &.{ .sdl, .sdl }, Fake.log[0..Fake.len]);

    Fake.len = 0;
    rig.state.ctx.hover_and_wheel = true;
    _ = C.event(&rig.state, &motion);
    try std.testing.expectEqualSlices(Fake.Tag, &.{.hover}, Fake.log[0..Fake.len]);
    try std.testing.expectEqual(mousePosition(rig.state.ctx.metrics, 10, 20), Fake.hover);
    _ = C.event(&rig.state, &wheel);
    try std.testing.expectEqual(@as(f32, 2), Fake.wheel.dy);
    try std.testing.expectEqual(@as(f32, 0.5), Fake.wheel.dx);
    try std.testing.expectEqual(mousePosition(rig.state.ctx.metrics, 12, 8), Fake.wheel.position);
    try std.testing.expect(!Fake.wheel.flipped);
    // Under FLIPPED SDL has already negated the values to follow the user's setting: they pass through unchanged.
    wheel.wheel.direction = sdl.SDL_MOUSEWHEEL_FLIPPED;
    wheel.wheel.y = -2;
    wheel.wheel.x = -0.5;
    _ = C.event(&rig.state, &wheel);
    try std.testing.expectEqual(@as(f32, -2), Fake.wheel.dy);
    try std.testing.expectEqual(@as(f32, -0.5), Fake.wheel.dx);
    try std.testing.expect(Fake.wheel.flipped);
    _ = C.event(&rig.state, &leave);
    var other_leave = leave;
    other_leave.window.windowID = window_id + 100; // another window: raw
    _ = C.event(&rig.state, &other_leave);
    try std.testing.expectEqualSlices(Fake.Tag, &.{ .hover, .wheel, .wheel, .hover_leave, .sdl }, Fake.log[0..Fake.len]);

    // with the left button down the motion is a drag: pointer_move, not hover
    Fake.len = 0;
    var down: sdl.SDL_Event = .{ .button = .{ .type = sdl.SDL_EVENT_MOUSE_BUTTON_DOWN, .which = 1, .button = sdl.SDL_BUTTON_LEFT, .x = 10, .y = 20 } };
    _ = C.event(&rig.state, &down);
    _ = C.event(&rig.state, &motion);
    var up = down;
    up.button.type = sdl.SDL_EVENT_MOUSE_BUTTON_UP;
    _ = C.event(&rig.state, &up);
    _ = C.event(&rig.state, &motion);
    try std.testing.expectEqualSlices(Fake.Tag, &.{ .pointer_down, .pointer_move, .pointer_up, .hover }, Fake.log[0..Fake.len]);
}

test "a pen is touch: its contact is a touch pointer, and hovering over the screen delivers no hover" {
    const Fake = struct {
        const Tag = std.meta.Tag(Event);
        var log: [8]Tag = undefined;
        var len: usize = 0;
        var device: PointerDevice = .mouse;
        pub fn event(_: *@This(), ctx: *Context, payload: Event) !void {
            log[len] = payload;
            len += 1;
            device = ctx.pointer_device;
        }
        pub fn tick(_: *@This(), _: *Context, _: f32) !void {}
        pub fn frame(_: *@This(), _: *Context, _: f32) !void {}
    };
    var rig: AgentRig(Fake) = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    const C = AgentRig(Fake).C;
    rig.state.ctx.hover_and_wheel = true;
    Fake.len = 0;
    var hover: sdl.SDL_Event = .{ .motion = .{ .type = sdl.SDL_EVENT_MOUSE_MOTION, .which = sdl.SDL_PEN_MOUSEID, .x = 10, .y = 20 } };
    _ = C.event(&rig.state, &hover);
    try std.testing.expectEqual(0, Fake.len);
    var down: sdl.SDL_Event = .{ .button = .{ .type = sdl.SDL_EVENT_MOUSE_BUTTON_DOWN, .which = sdl.SDL_PEN_MOUSEID, .button = sdl.SDL_BUTTON_LEFT, .x = 10, .y = 20 } };
    _ = C.event(&rig.state, &down);
    try std.testing.expectEqualSlices(Fake.Tag, &.{.pointer_down}, Fake.log[0..Fake.len]);
    try std.testing.expectEqual(PointerDevice.touch, Fake.device);
    // a real mouse's hover still arrives, as a mouse
    var up = down;
    up.button.type = sdl.SDL_EVENT_MOUSE_BUTTON_UP;
    _ = C.event(&rig.state, &up);
    Fake.len = 0;
    var mouse: sdl.SDL_Event = .{ .motion = .{ .type = sdl.SDL_EVENT_MOUSE_MOTION, .which = 1, .x = 10, .y = 20 } };
    _ = C.event(&rig.state, &mouse);
    try std.testing.expectEqualSlices(Fake.Tag, &.{.hover}, Fake.log[0..Fake.len]);
    try std.testing.expectEqual(PointerDevice.mouse, Fake.device);
}

test "the right button is delivered only when asked for, and never as a pointer" {
    const Fake = struct {
        const Tag = std.meta.Tag(Event);
        var log: [8]Tag = undefined;
        var len: usize = 0;
        var at: input.Vec2 = undefined;
        pub fn event(_: *@This(), _: *Context, payload: Event) !void {
            log[len] = payload;
            len += 1;
            if (payload == .secondary_down) at = payload.secondary_down;
        }
        pub fn tick(_: *@This(), _: *Context, _: f32) !void {}
        pub fn frame(_: *@This(), _: *Context, _: f32) !void {}
    };
    var rig: AgentRig(Fake) = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    const C = AgentRig(Fake).C;
    var down: sdl.SDL_Event = .{ .button = .{ .type = sdl.SDL_EVENT_MOUSE_BUTTON_DOWN, .which = 1, .button = sdl.SDL_BUTTON_RIGHT, .x = 10, .y = 20 } };
    var up = down;
    up.button.type = sdl.SDL_EVENT_MOUSE_BUTTON_UP;
    Fake.len = 0;
    _ = C.event(&rig.state, &down);
    _ = C.event(&rig.state, &up);
    try std.testing.expectEqual(0, Fake.len);
    rig.state.ctx.secondary_button = true;
    _ = C.event(&rig.state, &down);
    _ = C.event(&rig.state, &up);
    try std.testing.expectEqualSlices(Fake.Tag, &.{.secondary_down}, Fake.log[0..Fake.len]);
    try std.testing.expectEqual(mousePosition(rig.state.ctx.metrics, 10, 20), Fake.at);
    // the touch pseudo mouse and the middle button stay dropped
    Fake.len = 0;
    var touch = down;
    touch.button.which = sdl.SDL_TOUCH_MOUSEID;
    var middle = down;
    middle.button.button = sdl.SDL_BUTTON_MIDDLE;
    _ = C.event(&rig.state, &touch);
    _ = C.event(&rig.state, &middle);
    try std.testing.expectEqual(0, Fake.len);

    rig.state.ctx.secondary_button = false;
    rig.state.ctx.raw_mouse_buttons = true;
    var middle_up = middle;
    middle_up.button.type = sdl.SDL_EVENT_MOUSE_BUTTON_UP;
    _ = C.event(&rig.state, &down);
    _ = C.event(&rig.state, &up);
    _ = C.event(&rig.state, &middle);
    _ = C.event(&rig.state, &middle_up);
    _ = C.event(&rig.state, &touch);
    try std.testing.expectEqualSlices(Fake.Tag, &.{ .sdl, .sdl, .sdl, .sdl }, Fake.log[0..Fake.len]);
}

/// Records the legacy pointer events and the finger events a game sees, in order.
fn FingerLog(comptime capacity: usize) type {
    return struct {
        const Entry = union(enum) { pointer_down, pointer_move, pointer_up, pointer_cancel, background, finger: input.Finger };
        var log: [capacity]Entry = undefined;
        var len: usize = 0;
        var claim_y_below: f32 = 0;
        var handle_down = false;

        pub fn event(_: *@This(), ctx: *Context, payload: Event) !void {
            const entry: Entry = switch (payload) {
                .pointer_down => blk: {
                    if (handle_down) ctx.pointer.handled = true;
                    break :blk .pointer_down;
                },
                .pointer_move => .pointer_move,
                .pointer_up => .pointer_up,
                .pointer_cancel => .pointer_cancel,
                .background => .background,
                .finger => |f| .{ .finger = f },
                else => return,
            };
            log[len] = entry;
            len += 1;
        }
        pub fn tick(_: *@This(), _: *Context, _: f32) !void {}
        pub fn frame(_: *@This(), _: *Context, _: f32) !void {}

        fn claims(_: ?*anyopaque, pos: input.Vec2) bool {
            return pos.y < claim_y_below;
        }

        fn reset() void {
            len = 0;
            claim_y_below = 0;
            handle_down = false;
        }

        fn tags() [capacity]std.meta.Tag(Entry) {
            var out: [capacity]std.meta.Tag(Entry) = undefined;
            for (log[0..len], 0..) |e, i| out[i] = e;
            return out;
        }

        fn expectTags(want: []const std.meta.Tag(Entry)) !void {
            const got = tags();
            try std.testing.expectEqualSlices(std.meta.Tag(Entry), want, got[0..len]);
        }

        fn finger(i: usize) input.Finger {
            return log[i].finger;
        }
    };
}

fn touchEvent(rig: anytype, kind: u32, finger_id: u64, x: f32, y: f32) void {
    var e: sdl.SDL_Event = .{ .tfinger = .{ .type = kind, .touchID = 3, .fingerID = finger_id, .x = x, .y = y, .pressure = 0.5 } };
    _ = @TypeOf(rig.*).C.event(&rig.state, &e);
}

test "without Config.fingers a second finger is dropped and no finger event exists: the legacy event log" {
    const Fake = FingerLog(16);
    Fake.reset();
    var rig: AgentRig(Fake) = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_DOWN, 5, 0.5, 0.25);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_DOWN, 6, 0.1, 0.1);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_MOTION, 6, 0.2, 0.2);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_MOTION, 5, 0.6, 0.3);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_UP, 6, 0.2, 0.2);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_UP, 5, 0.6, 0.3);
    try Fake.expectTags(&.{ .pointer_down, .pointer_move, .pointer_up });
    try std.testing.expectEqual(@as(u8, 0), rig.state.ctx.fingers.active().len);
}

test "two fingers: the first is the UI pointer, each gets a slot, and the legacy event comes before the finger" {
    const Fake = FingerLog(24);
    Fake.reset();
    var rig: AgentRig(Fake) = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    rig.state.ctx.fingers_cfg = .{};
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_DOWN, 5, 0.5, 0.25);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_DOWN, 6, 0.25, 0.5);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_MOTION, 6, 0.3, 0.5);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_MOTION, 5, 0.6, 0.25);
    try Fake.expectTags(&.{ .pointer_down, .finger, .finger, .finger, .pointer_move, .finger });
    try std.testing.expectEqual(@as(u8, 0), Fake.finger(1).id);
    try std.testing.expectEqual(input.FingerPhase.down, Fake.finger(1).phase);
    try std.testing.expectEqual(input.Vec2{ .x = 64, .y = 16 }, Fake.finger(1).pos);
    try std.testing.expectEqual(@as(f32, 0.5), Fake.finger(1).pressure);
    try std.testing.expectEqual(input.Device.touch, Fake.finger(1).device);
    try std.testing.expect(!Fake.finger(1).captured);
    try std.testing.expectEqual(@as(u8, 1), Fake.finger(2).id);
    try std.testing.expectEqual(@as(u8, 1), Fake.finger(3).id);
    try std.testing.expectEqual(input.FingerPhase.move, Fake.finger(3).phase);
    try std.testing.expectEqual(@as(u8, 2), rig.state.ctx.fingers.active().len);
    // lifting the first frees slot 0, and the next contact takes it
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_UP, 5, 0.6, 0.25);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_DOWN, 7, 0.9, 0.9);
    try std.testing.expectEqual(input.FingerPhase.up, Fake.finger(Fake.len - 3).phase);
    try std.testing.expectEqual(@as(u8, 0), Fake.finger(Fake.len - 1).id);
    // the finger that took the pointer is gone, so the next press is the UI pointer again
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_UP, 7, 0.9, 0.9);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_UP, 6, 0.3, 0.5);
    try std.testing.expectEqual(@as(u8, 0), rig.state.ctx.fingers.active().len);
    try std.testing.expect(rig.state.ctx.active_pointer == null);
}

test "capture: a predicate decides per contact, pointer.handled decides the UI pointer without one" {
    const Fake = FingerLog(24);
    Fake.reset();
    var rig: AgentRig(Fake) = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    const ctx = &rig.state.ctx;
    ctx.fingers_cfg = .{};
    // no predicate: the UI pointer is captured only when the game handled its press
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_DOWN, 1, 0.5, 0.5);
    try std.testing.expect(!Fake.finger(1).captured);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_UP, 1, 0.5, 0.5);
    Fake.handle_down = true;
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_DOWN, 2, 0.5, 0.5);
    try std.testing.expect(Fake.finger(Fake.len - 1).captured);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_DOWN, 3, 0.5, 0.5);
    try std.testing.expect(!Fake.finger(Fake.len - 1).captured);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_MOTION, 2, 0.6, 0.5);
    try std.testing.expect(Fake.finger(Fake.len - 1).captured);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_UP, 2, 0.6, 0.5);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_UP, 3, 0.5, 0.5);
    Fake.len = 0;

    // a predicate (UI above y = 32) with first_contact: the first contact takes the pointer whether or not it is claimed
    Fake.claim_y_below = 32;
    ctx.setFingerCapture(null, Fake.claims);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_DOWN, 4, 0.5, 0.75);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_DOWN, 5, 0.5, 0.25);
    try Fake.expectTags(&.{ .pointer_down, .finger, .finger });
    try std.testing.expect(!Fake.finger(1).captured);
    try std.testing.expect(Fake.finger(2).captured);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_UP, 4, 0.5, 0.75);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_UP, 5, 0.5, 0.25);
    Fake.len = 0;

    // captured mode: a refused finger never takes the pointer, so the claimed one after it does
    ctx.fingers_cfg = .{ .ui_pointer = .captured };
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_DOWN, 6, 0.5, 0.75);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_DOWN, 7, 0.5, 0.25);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_MOTION, 6, 0.6, 0.75);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_MOTION, 7, 0.6, 0.25);
    try Fake.expectTags(&.{ .finger, .pointer_down, .finger, .finger, .pointer_move, .finger });
    try std.testing.expect(!Fake.finger(0).captured);
    try std.testing.expect(Fake.finger(2).captured);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_UP, 6, 0.6, 0.75);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_UP, 7, 0.6, 0.25);
    ctx.clearFingerCapture();
    try std.testing.expect(ctx.finger_capture == null);
}

test "the mouse is a finger unless FingerConfig.mouse is off, and a pen is one touch finger" {
    const Fake = FingerLog(24);
    Fake.reset();
    var rig: AgentRig(Fake) = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    const ctx = &rig.state.ctx;
    ctx.fingers_cfg = .{};
    var down: sdl.SDL_Event = .{ .button = .{ .type = sdl.SDL_EVENT_MOUSE_BUTTON_DOWN, .which = 1, .button = sdl.SDL_BUTTON_LEFT, .x = 10, .y = 20 } };
    var up = down;
    up.button.type = sdl.SDL_EVENT_MOUSE_BUTTON_UP;
    _ = AgentRig(Fake).C.event(&rig.state, &down);
    _ = AgentRig(Fake).C.event(&rig.state, &up);
    try Fake.expectTags(&.{ .pointer_down, .finger, .pointer_up, .finger });
    try std.testing.expectEqual(input.Device.mouse, Fake.finger(1).device);
    try std.testing.expectEqual(@as(f32, 1), Fake.finger(1).pressure);
    Fake.len = 0;

    ctx.fingers_cfg = .{ .mouse = false };
    _ = AgentRig(Fake).C.event(&rig.state, &down);
    _ = AgentRig(Fake).C.event(&rig.state, &up);
    try Fake.expectTags(&.{ .pointer_down, .pointer_up });
    Fake.len = 0;

    // the pen's mouse events are the UI pointer only; its touch events are the finger
    ctx.fingers_cfg = .{};
    var pen = down;
    pen.button.which = sdl.SDL_PEN_MOUSEID;
    var pen_up = pen;
    pen_up.button.type = sdl.SDL_EVENT_MOUSE_BUTTON_UP;
    _ = AgentRig(Fake).C.event(&rig.state, &pen);
    var pen_touch: sdl.SDL_Event = .{ .tfinger = .{ .type = sdl.SDL_EVENT_FINGER_DOWN, .touchID = sdl.SDL_PEN_TOUCHID, .fingerID = 0, .x = 0.1, .y = 0.2 } };
    _ = AgentRig(Fake).C.event(&rig.state, &pen_touch);
    try Fake.expectTags(&.{ .pointer_down, .finger });
    try std.testing.expectEqual(input.Device.touch, Fake.finger(1).device);
    pen_touch.tfinger.type = sdl.SDL_EVENT_FINGER_UP;
    _ = AgentRig(Fake).C.event(&rig.state, &pen_touch);
    _ = AgentRig(Fake).C.event(&rig.state, &pen_up);
    try std.testing.expectEqual(@as(u8, 0), ctx.fingers.active().len);
}

test "an eleventh contact is not a finger, and a focus loss or background cancels every held one" {
    const Fake = FingerLog(48);
    Fake.reset();
    var rig: AgentRig(Fake) = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    const ctx = &rig.state.ctx;
    ctx.fingers_cfg = .{};
    for (0..input.max_fingers) |i| touchEvent(&rig, sdl.SDL_EVENT_FINGER_DOWN, i, 0.5, 0.5);
    const before = Fake.len;
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_DOWN, 10, 0.5, 0.5);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_MOTION, 10, 0.6, 0.5);
    try std.testing.expectEqual(before, Fake.len);
    try std.testing.expectEqual(@as(u8, input.max_fingers), ctx.fingers.active().len);
    try std.testing.expectEqual(@as(u8, 9), Fake.finger(before - 1).id);

    var lost: sdl.SDL_Event = .{ .window = .{ .type = sdl.SDL_EVENT_WINDOW_FOCUS_LOST, .windowID = sdl.SDL_GetWindowID(rig.window) } };
    _ = AgentRig(Fake).C.event(&rig.state, &lost);
    // the UI pointer's pointer_cancel first, then a cancel per finger, lowest slot first
    try std.testing.expectEqual(before + 1 + input.max_fingers, Fake.len);
    try std.testing.expect(Fake.log[before] == .pointer_cancel);
    for (0..input.max_fingers) |i| {
        const f = Fake.finger(before + 1 + i);
        try std.testing.expectEqual(input.FingerPhase.cancel, f.phase);
        try std.testing.expectEqual(@as(u8, @intCast(i)), f.id);
    }
    try std.testing.expectEqual(@as(u8, 0), ctx.fingers.active().len);

    Fake.len = 0;
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_DOWN, 1, 0.5, 0.5);
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_DOWN, 2, 0.5, 0.5);
    var bg: sdl.SDL_Event = .{ .common = .{ .type = sdl.SDL_EVENT_WILL_ENTER_BACKGROUND } };
    _ = AgentRig(Fake).C.event(&rig.state, &bg);
    try Fake.expectTags(&.{ .pointer_down, .finger, .finger, .pointer_cancel, .finger, .finger, .background });
}

test "in captured mode a pen's mouse press is held to the predicate, and an agent finger survives neither focus loss nor a full table" {
    const Fake = FingerLog(48);
    Fake.reset();
    var rig: AgentRig(Fake) = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    const ctx = &rig.state.ctx;
    ctx.fingers_cfg = .{ .ui_pointer = .captured };
    Fake.claim_y_below = 32;
    ctx.setFingerCapture(null, Fake.claims);
    const C = AgentRig(Fake).C;
    // refused (y = 48): the pen's mouse press does not take the pointer, and its touch is a finger only
    var pen: sdl.SDL_Event = .{ .button = .{ .type = sdl.SDL_EVENT_MOUSE_BUTTON_DOWN, .which = sdl.SDL_PEN_MOUSEID, .button = sdl.SDL_BUTTON_LEFT, .x = 10, .y = 48 } };
    var pen_up = pen;
    pen_up.button.type = sdl.SDL_EVENT_MOUSE_BUTTON_UP;
    var touch: sdl.SDL_Event = .{ .tfinger = .{ .type = sdl.SDL_EVENT_FINGER_DOWN, .touchID = sdl.SDL_PEN_TOUCHID, .fingerID = 0, .x = 0.1, .y = 0.75 } };
    _ = C.event(&rig.state, &pen);
    _ = C.event(&rig.state, &touch);
    try Fake.expectTags(&.{.finger});
    try std.testing.expect(!Fake.finger(0).captured);
    try std.testing.expect(ctx.active_pointer == null);
    touch.tfinger.type = sdl.SDL_EVENT_FINGER_UP;
    _ = C.event(&rig.state, &touch);
    _ = C.event(&rig.state, &pen_up);
    Fake.len = 0;
    // claimed (y = 16): the pen is the UI pointer
    pen.button.y = 16;
    pen_up.button.y = 16;
    touch.tfinger = .{ .type = sdl.SDL_EVENT_FINGER_DOWN, .touchID = sdl.SDL_PEN_TOUCHID, .fingerID = 0, .x = 0.1, .y = 0.25 };
    _ = C.event(&rig.state, &pen);
    _ = C.event(&rig.state, &touch);
    try Fake.expectTags(&.{ .pointer_down, .finger });
    try std.testing.expect(Fake.finger(1).captured);
    touch.tfinger.type = sdl.SDL_EVENT_FINGER_UP;
    _ = C.event(&rig.state, &touch);
    _ = C.event(&rig.state, &pen_up);
    ctx.clearFingerCapture();

    // agent fingers: a focus loss cancels them in the host, so the agent forgets them too
    rig.fixedStep(60);
    ctx.fingers_cfg = .{};
    Fake.len = 0;
    try C.deliverAgent(&rig.state, .{ .finger = .{ .index = 4, .phase = .down, .pos = .{ .x = 5, .y = 6 } } });
    ctx.agent.held_fingers = 1 << 4;
    var lost: sdl.SDL_Event = .{ .window = .{ .type = sdl.SDL_EVENT_WINDOW_FOCUS_LOST, .windowID = sdl.SDL_GetWindowID(rig.window) } };
    _ = C.event(&rig.state, &lost);
    try std.testing.expectEqual(@as(u16, 0), ctx.agent.held_fingers);
    try std.testing.expectEqual(@as(u8, 0), ctx.fingers.active().len);
    try std.testing.expectEqual(input.FingerPhase.cancel, Fake.finger(Fake.len - 1).phase);

    // a full table fails an agent finger's step instead of passing silently
    for (0..input.max_fingers) |i| touchEvent(&rig, sdl.SDL_EVENT_FINGER_DOWN, i, 0.5, 0.5);
    ctx.agent.held_fingers = 1 << 7;
    ctx.agent.status = .running;
    try C.deliverAgent(&rig.state, .{ .finger = .{ .index = 7, .phase = .down, .pos = .{ .x = 5, .y = 6 } } });
    try std.testing.expectEqual(agent.Agent.Status.failed, ctx.agent.status);
    try std.testing.expectEqual(@as(u16, 0), ctx.agent.held_fingers);
    try std.testing.expectEqual(@as(u8, input.max_fingers), ctx.fingers.active().len);
}

test "scripted fingers reach the game under reserved ids, and fail the step in a game that did not opt in" {
    const Fake = FingerLog(24);
    Fake.reset();
    var rig: AgentRig(Fake) = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    rig.fixedStep(60);
    const C = AgentRig(Fake).C;
    rig.state.ctx.agent.held_fingers = 1;
    try C.deliverAgent(&rig.state, .{ .finger = .{ .index = 0, .phase = .down, .pos = .{ .x = 5, .y = 6 } } });
    try std.testing.expectEqual(agent.Agent.Status.failed, rig.state.ctx.agent.status);
    try std.testing.expectEqual(@as(u16, 0), rig.state.ctx.agent.held_fingers);
    try std.testing.expectEqual(@as(usize, 0), Fake.len);

    rig.state.ctx.agent.status = .running;
    rig.state.ctx.fingers_cfg = .{};
    try C.deliverAgent(&rig.state, .{ .finger = .{ .index = 0, .phase = .down, .pos = .{ .x = 5, .y = 6 } } });
    try C.deliverAgent(&rig.state, .{ .finger = .{ .index = 1, .phase = .down, .pos = .{ .x = 7, .y = 8 } } });
    try C.deliverAgent(&rig.state, .{ .finger = .{ .index = 1, .phase = .move, .pos = .{ .x = 9, .y = 8 } } });
    try C.deliverAgent(&rig.state, .{ .finger = .{ .index = 0, .phase = .cancel, .pos = .{ .x = 0, .y = 0 } } });
    try C.deliverAgent(&rig.state, .{ .finger = .{ .index = 1, .phase = .up, .pos = .{ .x = 9, .y = 8 } } });
    try Fake.expectTags(&.{ .pointer_down, .finger, .finger, .finger, .pointer_cancel, .finger, .finger });
    try std.testing.expectEqual(input.Vec2{ .x = 5, .y = 6 }, Fake.finger(5).pos);
    try std.testing.expectEqual(@as(u8, 0), rig.state.ctx.fingers.active().len);
}

test "a lone Alt tap is delivered only when asked for, and any other input cancels it" {
    const Fake = struct {
        const Tag = std.meta.Tag(Event);
        var log: [12]Tag = undefined;
        var len: usize = 0;
        pub fn event(_: *@This(), _: *Context, payload: Event) !void {
            log[len] = payload;
            len += 1;
        }
        pub fn tick(_: *@This(), _: *Context, _: f32) !void {}
        pub fn frame(_: *@This(), _: *Context, _: f32) !void {}
    };
    var rig: AgentRig(Fake) = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    const C = AgentRig(Fake).C;
    var alt_down: sdl.SDL_Event = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .key = sdl.SDLK_LALT } };
    var alt_up = alt_down;
    alt_up.key.type = sdl.SDL_EVENT_KEY_UP;
    var other = alt_down;
    other.key.key = sdl.SDLK_A;
    var mouse: sdl.SDL_Event = .{ .button = .{ .type = sdl.SDL_EVENT_MOUSE_BUTTON_DOWN, .which = 1, .button = sdl.SDL_BUTTON_LEFT, .x = 1, .y = 2 } };
    var lost: sdl.SDL_Event = .{ .window = .{ .type = sdl.SDL_EVENT_WINDOW_FOCUS_LOST, .windowID = sdl.SDL_GetWindowID(rig.window) } };
    // off: the keys stay raw
    Fake.len = 0;
    _ = C.event(&rig.state, &alt_down);
    _ = C.event(&rig.state, &alt_up);
    try std.testing.expectEqualSlices(Fake.Tag, &.{ .sdl, .sdl }, Fake.log[0..Fake.len]);
    rig.state.ctx.alt_tap = true;
    Fake.len = 0;
    _ = C.event(&rig.state, &alt_down);
    _ = C.event(&rig.state, &alt_up);
    try std.testing.expectEqualSlices(Fake.Tag, &.{ .sdl, .alt_tap, .sdl }, Fake.log[0..Fake.len]);
    // another key, a pointer press or a focus loss in between: no tap
    for ([_]*sdl.SDL_Event{ &other, &mouse, &lost }) |between| {
        Fake.len = 0;
        _ = C.event(&rig.state, &alt_down);
        _ = C.event(&rig.state, between);
        _ = C.event(&rig.state, &alt_up);
        for (Fake.log[0..Fake.len]) |tag| try std.testing.expect(tag != .alt_tap);
    }
    // a second Alt release does not tap again
    Fake.len = 0;
    _ = C.event(&rig.state, &alt_up);
    for (Fake.log[0..Fake.len]) |tag| try std.testing.expect(tag != .alt_tap);
}

test "system cursors are made lazily, reused and freed" {
    const Idle = struct {
        pub fn event(_: *@This(), _: *Context, _: Event) !void {}
        pub fn tick(_: *@This(), _: *Context, _: f32) !void {}
        pub fn frame(_: *@This(), _: *Context, _: f32) !void {}
    };
    var rig: AgentRig(Idle) = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    const ctx = &rig.state.ctx;
    for (ctx.cursors) |slot| try std.testing.expect(slot == null);
    ctx.setCursor(.hand);
    const made = ctx.cursors[@backingInt(Cursor.hand)];
    ctx.setCursor(.hand);
    try std.testing.expectEqual(made, ctx.cursors[@backingInt(Cursor.hand)]);
    for (std.enums.values(Cursor)) |cursor| ctx.setCursor(cursor);
    ctx.setCursor(.arrow);
    ctx.destroyCursors();
    for (ctx.cursors) |slot| try std.testing.expect(slot == null);
}

test "the frame callback's Context.frame_dt: the fixed step under a fixed step, 0 after a minimized stretch" {
    const Fake = struct {
        var seen: f32 = -1;
        pub fn event(_: *@This(), _: *Context, _: Event) !void {}
        pub fn tick(_: *@This(), _: *Context, _: f32) !void {}
        pub fn frame(_: *@This(), c: *Context, _: f32) !void {
            seen = c.frame_dt;
        }
    };
    var rig: AgentRig(Fake) = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    rig.fixedStep(60);
    rig.frames(2);
    try std.testing.expectEqual(@as(f32, 1.0 / 60.0), Fake.seen);

    // Without a fixed step the first frame has no earlier one, and a minimized stretch forgets the earlier one.
    rig.state.ctx.agent.on = false;
    rig.state.ctx.agent.fixed_hz = null;
    rig.state.ctx.last_frame_ns = null;
    rig.frames(1);
    try std.testing.expectEqual(@as(f32, 0), Fake.seen);
    rig.frames(1);
    try std.testing.expect(Fake.seen > 0 and Fake.seen <= max_frame_dt);
    rig.state.minimized = true;
    rig.frames(1);
    try std.testing.expectEqual(@as(?u64, null), rig.state.ctx.last_frame_ns);
    rig.state.minimized = false;
    rig.frames(1);
    try std.testing.expectEqual(@as(f32, 0), Fake.seen);
}

test "a scripted long press fires the hold before it releases" {
    const Fake = struct {
        const Tag = std.meta.Tag(Event);
        var log: [16]Tag = undefined;
        var len: usize = 0;
        var up_type: input.InputType = .none;
        pub fn event(_: *@This(), _: *Context, payload: Event) !void {
            log[len] = payload;
            len += 1;
            if (payload == .pointer_up) up_type = payload.pointer_up.type;
        }
        pub fn tick(_: *@This(), _: *Context, _: f32) !void {}
        pub fn frame(_: *@This(), _: *Context, _: f32) !void {}
    };
    var policy = agent_test_policy;
    policy.long_press_time = 0.5;
    var rig: AgentRig(Fake) = undefined;
    try rig.init(policy);
    defer rig.deinit();
    try rig.state.ctx.agent.setScript("t.zon", ".{ .steps = .{ .{ .long_press = .{ .target = .{ .x = 10, .y = 10 }, .frames = 30 } }, .quit } }");
    rig.fixedStep(60);
    rig.frames(60);
    try std.testing.expectEqual(agent.Agent.Status.passed, rig.state.ctx.agent.status);
    try std.testing.expectEqualSlices(Fake.Tag, &.{ .pointer_down, .long_press, .pointer_up }, Fake.log[0..Fake.len]);
    try std.testing.expectEqual(input.InputType.long_press, Fake.up_type);
}

test "a scripted gesture that is cancelled completes nothing" {
    const Fake = struct {
        const Tag = std.meta.Tag(Event);
        var log: [16]Tag = undefined;
        var len: usize = 0;
        pub fn event(_: *@This(), _: *Context, payload: Event) !void {
            log[len] = payload;
            len += 1;
        }
        pub fn tick(_: *@This(), _: *Context, _: f32) !void {}
        pub fn frame(_: *@This(), _: *Context, _: f32) !void {}
    };
    var policy = agent_test_policy;
    policy.long_press_time = 0.5;
    var rig: AgentRig(Fake) = undefined;
    try rig.init(policy);
    defer rig.deinit();
    rig.fixedStep(60);
    try AgentRig(Fake).C.deliverAgent(&rig.state, .{ .pointer_down = .{ .x = 10, .y = 10 } });
    rig.frames(5);
    try AgentRig(Fake).C.deliverAgent(&rig.state, .pointer_cancel);
    // Well past the hold time: no long press, no release, and the pointer is free for the next gesture.
    rig.frames(60);
    try std.testing.expectEqualSlices(Fake.Tag, &.{ .pointer_down, .pointer_cancel }, Fake.log[0..Fake.len]);
    try std.testing.expect(rig.state.ctx.active_pointer == null);
}

test "real pointer events carry simulated time under a fixed step" {
    const Fake = struct {
        var held: f32 = -1;
        var kind: input.InputType = .none;
        pub fn event(_: *@This(), _: *Context, payload: Event) !void {
            if (payload == .pointer_up) {
                held = payload.pointer_up.time_since_pressed;
                kind = payload.pointer_up.type;
            }
        }
        pub fn tick(_: *@This(), _: *Context, _: f32) !void {}
        pub fn frame(_: *@This(), _: *Context, _: f32) !void {}
    };
    var rig: AgentRig(Fake) = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    rig.fixedStep(60);
    // SDL's wall-clock stamps are hours apart from the frame clock; the tracker must see only frames.
    rig.finger(sdl.SDL_EVENT_FINGER_DOWN, 0.5, 0.5, 9_000_000_000_000);
    rig.frames(5);
    rig.finger(sdl.SDL_EVENT_FINGER_UP, 0.5, 0.5, 9_000_000_999_999);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0 / 60.0), Fake.held, 1e-4);
    try std.testing.expectEqual(input.InputType.tap, Fake.kind);
}

test "scripted text needs active text input and fails the step otherwise" {
    const Fake = struct {
        var texts: usize = 0;
        pub fn event(_: *@This(), _: *Context, payload: Event) !void {
            if (payload == .text) texts += 1;
        }
        pub fn tick(_: *@This(), _: *Context, _: f32) !void {}
        pub fn frame(_: *@This(), _: *Context, _: f32) !void {}
    };
    var rig: AgentRig(Fake) = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    const source = ".{ .steps = .{ .{ .text = \"hi\" }, .quit } }";
    try rig.state.ctx.agent.setScript("t.zon", source);
    rig.fixedStep(60);
    rig.frames(5);
    try std.testing.expectEqual(agent.Agent.Status.failed, rig.state.ctx.agent.status);
    try std.testing.expect(std.mem.indexOf(u8, rig.state.ctx.agent.message(), "text input is not active") != null);
    try std.testing.expectEqualStrings("text", rig.state.ctx.agent.kind);
    try std.testing.expectEqual(@as(usize, 0), Fake.texts);

    rig.state.ctx.agent.deinit();
    rig.state.ctx.stop = false;
    try rig.state.ctx.agent.setScript("t.zon", source);
    rig.fixedStep(60);
    try rig.state.ctx.startText(null, 0);
    rig.frames(5);
    try std.testing.expectEqual(agent.Agent.Status.passed, rig.state.ctx.agent.status);
    try std.testing.expectEqual(@as(usize, 1), Fake.texts);
}

test "scripted hover and wheel reach a game that opted in and fail the step for one that did not" {
    const Fake = struct {
        const Tag = std.meta.Tag(Event);
        var log: [8]Tag = undefined;
        var len: usize = 0;
        var wheel: Wheel = undefined;
        pub fn event(_: *@This(), _: *Context, payload: Event) !void {
            log[len] = payload;
            len += 1;
            if (payload == .wheel) wheel = payload.wheel;
        }
        pub fn tick(_: *@This(), _: *Context, _: f32) !void {}
        pub fn frame(_: *@This(), _: *Context, _: f32) !void {}
    };
    var rig: AgentRig(Fake) = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    const source = ".{ .steps = .{ .{ .hover = .{ .x = 5, .y = 6 } }, .{ .wheel = .{ .target = .{ .x = 7, .y = 8 }, .dy = -2 } }, .quit } }";
    try rig.state.ctx.agent.setScript("t.zon", source);
    rig.fixedStep(60);
    rig.frames(5);
    try std.testing.expectEqual(agent.Agent.Status.failed, rig.state.ctx.agent.status);
    try std.testing.expect(std.mem.indexOf(u8, rig.state.ctx.agent.message(), "did not opt in") != null);
    try std.testing.expectEqualStrings("hover", rig.state.ctx.agent.kind);
    try std.testing.expectEqual(@as(usize, 0), Fake.len);

    rig.state.ctx.agent.deinit();
    rig.state.ctx.stop = false;
    rig.state.ctx.hover_and_wheel = true;
    try rig.state.ctx.agent.setScript("t.zon", source);
    rig.fixedStep(60);
    rig.frames(6);
    try std.testing.expectEqual(agent.Agent.Status.passed, rig.state.ctx.agent.status);
    try std.testing.expectEqualSlices(Fake.Tag, &.{ .hover, .wheel }, Fake.log[0..Fake.len]);
    try std.testing.expectEqual(@as(f32, -2), Fake.wheel.dy);
    try std.testing.expectEqual(@as(f32, 7), Fake.wheel.position.x);
}

test "a scripted key goes down with its scancode and up on the next frame" {
    const Fake = struct {
        var types: [4]u32 = undefined;
        var scancodes: [4]sdl.SDL_Scancode = undefined;
        var n: usize = 0;
        pub fn event(_: *@This(), _: *Context, payload: Event) !void {
            if (payload == .sdl) {
                types[n] = payload.sdl.type;
                scancodes[n] = payload.sdl.key.scancode;
                n += 1;
            }
        }
        pub fn tick(_: *@This(), _: *Context, _: f32) !void {}
        pub fn frame(_: *@This(), _: *Context, _: f32) !void {}
    };
    var rig: AgentRig(Fake) = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    try rig.state.ctx.agent.setScript("t.zon", ".{ .steps = .{ .{ .key = .{ .key = .left } }, .{ .key_raw = .{ .code = 97 } } } }");
    rig.fixedStep(60);
    rig.frames(8);
    try std.testing.expectEqual(agent.Agent.Status.passed, rig.state.ctx.agent.status);
    try std.testing.expectEqualSlices(u32, &.{ sdl.SDL_EVENT_KEY_DOWN, sdl.SDL_EVENT_KEY_UP, sdl.SDL_EVENT_KEY_DOWN, sdl.SDL_EVENT_KEY_UP }, Fake.types[0..Fake.n]);
    try std.testing.expectEqual(@as(sdl.SDL_Scancode, sdl.SDL_SCANCODE_LEFT), Fake.scancodes[0]);
    try std.testing.expectEqual(@as(sdl.SDL_Scancode, sdl.SDL_SCANCODE_A), Fake.scancodes[3]);
}

test "a recording stores the tracker's classification of real presses" {
    if (comptime !agent.capture_on) return error.SkipZigTest;
    const Fake = struct {
        pub fn event(_: *@This(), _: *Context, _: Event) !void {}
        pub fn tick(_: *@This(), _: *Context, _: f32) !void {}
        pub fn frame(_: *@This(), _: *Context, _: f32) !void {}
    };
    var rig: AgentRig(Fake) = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    rig.state.ctx.agent.recorder = agent.record.Recorder.init(std.heap.c_allocator);
    rig.fixedStep(60);
    // An 80 ms press that stays put is a tap, though it spans five frames.
    rig.finger(sdl.SDL_EVENT_FINGER_DOWN, 0.1, 0.5, 0);
    rig.frames(5);
    rig.finger(sdl.SDL_EVENT_FINGER_UP, 0.1, 0.5, 0);
    rig.frames(2);
    // A fast press across the window is the swipe the game saw.
    rig.finger(sdl.SDL_EVENT_FINGER_DOWN, 0.1, 0.5, 0);
    rig.frames(3);
    rig.finger(sdl.SDL_EVENT_FINGER_MOTION, 0.9, 0.5, 0);
    rig.finger(sdl.SDL_EVENT_FINGER_UP, 0.9, 0.5, 0);
    const steps = rig.state.ctx.agent.recorder.?.steps.items;
    try std.testing.expect(steps[0] == .tap);
    try std.testing.expect(steps[steps.len - 1] == .drag);
    try std.testing.expectEqual(@as(u32, 3), steps[steps.len - 1].drag.frames);
}

test "allocations in an event handler are charged to the next frame" {
    if (!host.profiler.enabled) return error.SkipZigTest;
    const Game = struct {
        pub const config: Config = .{ .title = "Event allocations" };
        pub fn event(_: *@This(), ctx: *Context, e: Event) !void {
            if (e != .back) return;
            const bytes = try ctx.gpa.alloc(u8, 73);
            ctx.gpa.free(bytes);
        }
        pub fn tick(_: *@This(), _: *Context, _: f32) !void {}
        pub fn frame(_: *@This(), _: *Context, _: f32) !void {}
    };
    var rig: AgentRig(Game) = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    host.profiler.deinit();
    defer host.profiler.deinit();
    rig.fixedStep(60);
    rig.frames(1);
    var e: sdl.SDL_Event = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .key = sdl.SDLK_AC_BACK } };
    try std.testing.expectEqual(@as(sdl.SDL_AppResult, sdl.SDL_APP_CONTINUE), Callbacks(Game).event(&rig.state, &e));
    rig.frames(1);
    const f = host.profiler.global.recent(0).?;
    try std.testing.expectEqual(@as(u64, 1), f.allocs);
    try std.testing.expectEqual(@as(u64, 73), f.alloc_bytes);
    try std.testing.expectEqual(@as(u64, 1), f.frees);
    try std.testing.expectEqual(@as(u64, 73), f.free_bytes);
    try std.testing.expect(f.alloc_violation);
    rig.frames(1);
    try std.testing.expect(!host.profiler.global.recent(0).?.alloc_violation);
}

test "allocations: no frame allocates with the freeze watchdog running" {
    if (!host.profiler.enabled) return error.SkipZigTest;
    const Game = struct {
        pub const config: Config = .{ .title = "Watchdog allocations" };
        pub fn event(_: *@This(), _: *Context, _: Event) !void {}
        pub fn tick(_: *@This(), _: *Context, _: f32) !void {}
        pub fn frame(_: *@This(), _: *Context, _: f32) !void {}
    };
    var rig: AgentRig(Game) = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    host.profiler.deinit();
    defer host.profiler.deinit();
    rig.fixedStep(60);
    try host.watchdog.start(.{});
    defer host.watchdog.stop();
    for (0..500) |_| {
        rig.frames(1);
        const f = host.profiler.global.recent(0).?;
        try std.testing.expectEqual(@as(u64, 0), f.allocs);
        try std.testing.expect(!f.alloc_violation);
    }
}

const DevTestGame = struct {
    pub const config: Config = .{ .title = "Dev tools app test" };

    frames: usize = 0,
    ticks: usize = 0,
    raw_keys: usize = 0,
    mapped_keys: usize = 0,
    hover_events: usize = 0,
    raw_wheel: usize = 0,
    raw_leave: usize = 0,
    hover_leave: usize = 0,
    clipboard_keys: usize = 0,

    pub fn event(game: *@This(), _: *Context, e: Event) !void {
        switch (e) {
            .key => |key| {
                game.mapped_keys += 1;
                switch (key.key) {
                    .copy, .cut, .paste => game.clipboard_keys += 1,
                    else => {},
                }
            },
            .hover, .wheel => game.hover_events += 1,
            .hover_leave => game.hover_leave += 1,
            .sdl => |raw| switch (raw.type) {
                sdl.SDL_EVENT_KEY_DOWN, sdl.SDL_EVENT_KEY_UP => game.raw_keys += 1,
                sdl.SDL_EVENT_MOUSE_WHEEL => game.raw_wheel += 1,
                sdl.SDL_EVENT_WINDOW_MOUSE_LEAVE => game.raw_leave += 1,
                else => {},
            },
            else => {},
        }
    }

    pub fn tick(game: *@This(), _: *Context, _: f32) !void {
        game.ticks += 1;
    }

    pub fn frame(game: *@This(), _: *Context, _: f32) !void {
        game.frames += 1;
    }
};

const DevFingerGame = struct {
    pub const config: Config = .{ .title = "Dev tools finger test" };
    downs: usize = 0,
    fingers: usize = 0,
    last_captured: bool = false,
    pointer_cancels: usize = 0,
    finger_cancels: usize = 0,
    other_pointer: usize = 0,

    pub fn event(game: *@This(), _: *Context, e: Event) !void {
        switch (e) {
            .pointer_down => game.downs += 1,
            .pointer_cancel => game.pointer_cancels += 1,
            .pointer_move, .pointer_up => game.other_pointer += 1,
            .finger => |f| {
                game.fingers += 1;
                game.last_captured = f.captured;
                if (f.phase == .cancel) game.finger_cancels += 1;
            },
            else => {},
        }
    }
    pub fn tick(_: *@This(), _: *Context, _: f32) !void {}
    pub fn frame(_: *@This(), _: *Context, _: f32) !void {}
    fn refuses(_: ?*anyopaque, _: input.Vec2) bool {
        return false;
    }
};

test "a press over the dev panel takes the UI pointer in captured mode even when the game's predicate refuses it" {
    if (!devtools.enabled) return error.SkipZigTest;
    const Rig = AgentRig(DevFingerGame);
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var tune_buf: [128]u8 = undefined;
    var rig: Rig = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    rig.fixedStep(60);
    try std.testing.expect(sdl.SDL_SetWindowSize(rig.window, 960, 640));
    const ctx = &rig.state.ctx;
    ctx.metrics = try Metrics.fetch(rig.window);
    ctx.device = try host.gpu.Device.init();
    defer ctx.device.deinit();
    ctx.gpa = std.testing.allocator;
    ctx.tune_file = try std.fmt.bufPrint(&tune_buf, ".zig-cache/tmp/{s}/tune.json", .{temp.sub_path});
    var dev: devtools.Dev = .{};
    try dev.attach(ctx);
    defer dev.deinit();
    defer dev.detach(ctx);
    var f1: sdl.SDL_Event = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .key = sdl.SDLK_F1, .scancode = sdl.SDL_SCANCODE_F1 } };
    try Rig.C.handleEvent(&rig.state, &f1, true);
    f1.key.type = sdl.SDL_EVENT_KEY_UP;
    try Rig.C.handleEvent(&rig.state, &f1, true);
    try Rig.C.advance(&rig.state);

    ctx.fingers_cfg = .{ .ui_pointer = .captured };
    ctx.setFingerCapture(null, DevFingerGame.refuses);
    const game = &rig.state.game;
    // the menu bar strip: dev UI
    try std.testing.expect(dev.overUi(.{ .x = 5, .y = 5 }));
    var down: sdl.SDL_Event = .{ .button = .{ .type = sdl.SDL_EVENT_MOUSE_BUTTON_DOWN, .which = 1, .button = sdl.SDL_BUTTON_LEFT, .x = 5, .y = 5 } };
    try Rig.C.handleEvent(&rig.state, &down, true);
    try std.testing.expect(ctx.active_pointer != null);
    try std.testing.expectEqual(@as(usize, 0), game.downs);
    try std.testing.expectEqual(@as(usize, 1), game.fingers);
    try std.testing.expect(game.last_captured);
    down.button.type = sdl.SDL_EVENT_MOUSE_BUTTON_UP;
    try Rig.C.handleEvent(&rig.state, &down, true);
    try std.testing.expect(ctx.active_pointer == null);

    // away from the panel the predicate's refusal stands: no UI pointer, and the finger is not captured
    var free: ?input.Vec2 = null;
    var y: f32 = 40;
    while (y < 600 and free == null) : (y += 20) {
        var x: f32 = 20;
        while (x < 940 and free == null) : (x += 20) if (!dev.overUi(.{ .x = x, .y = y })) {
            free = .{ .x = x, .y = y };
        };
    }
    const at = free orelse return;
    var game_down: sdl.SDL_Event = .{ .button = .{ .type = sdl.SDL_EVENT_MOUSE_BUTTON_DOWN, .which = 1, .button = sdl.SDL_BUTTON_LEFT, .x = at.x, .y = at.y } };
    try Rig.C.handleEvent(&rig.state, &game_down, true);
    try std.testing.expect(ctx.active_pointer == null);
    try std.testing.expectEqual(@as(usize, 2), game.fingers);
    try std.testing.expect(!game.last_captured);
    game_down.button.type = sdl.SDL_EVENT_MOUSE_BUTTON_UP;
    try Rig.C.handleEvent(&rig.state, &game_down, true);
}

/// A dev tools rig for the touch tests: a hidden 960x640 window, a fixed 60 Hz step and a game that counts what it sees.
fn touchRig(rig: *AgentRig(DevFingerGame), dev: *devtools.Dev, temp: *std.testing.TmpDir, tune_buf: []u8) !void {
    try rig.init(agent_test_policy);
    rig.fixedStep(60);
    try std.testing.expect(sdl.SDL_SetWindowSize(rig.window, 960, 640));
    const ctx = &rig.state.ctx;
    ctx.metrics = try Metrics.fetch(rig.window);
    ctx.device = try host.gpu.Device.init();
    ctx.gpa = std.testing.allocator;
    ctx.tune_file = try std.fmt.bufPrint(tune_buf, ".zig-cache/tmp/{s}/tune.json", .{temp.sub_path});
    try dev.attach(ctx);
    ctx.fingers_cfg = .{};
}

fn touchDown(rig: *AgentRig(DevFingerGame), id: u64, x: f32, y: f32) void {
    const m = rig.state.ctx.metrics.pixels;
    touchEvent(rig, sdl.SDL_EVENT_FINGER_DOWN, id, x / m[0], y / m[1]);
}

fn touchUp(rig: *AgentRig(DevFingerGame), id: u64, x: f32, y: f32) void {
    const m = rig.state.ctx.metrics.pixels;
    touchEvent(rig, sdl.SDL_EVENT_FINGER_UP, id, x / m[0], y / m[1]);
}

fn touchMove(rig: *AgentRig(DevFingerGame), id: u64, x: f32, y: f32) void {
    const m = rig.state.ctx.metrics.pixels;
    touchEvent(rig, sdl.SDL_EVENT_FINGER_MOTION, id, x / m[0], y / m[1]);
}

/// A device pixel of the 960x640 window that no window or strip of the dev tools covers.
fn freeSpot(dev: *devtools.Dev) input.Vec2 {
    var y: f32 = 120;
    while (y < 600) : (y += 30) {
        var x: f32 = 30;
        while (x < 930) : (x += 30) if (!dev.overUi(.{ .x = x, .y = y })) return .{ .x = x, .y = y };
    }
    unreachable;
}

fn touchFrames(rig: *AgentRig(DevFingerGame), n: usize) !void {
    for (0..n) |_| try AgentRig(DevFingerGame).C.advance(&rig.state);
}

test "devtools touch: three held fingers open and close the tools, one finger never does, the game sees the gesture cancelled" {
    if (!devtools.enabled) return error.SkipZigTest;
    const Rig = AgentRig(DevFingerGame);
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var tune_buf: [128]u8 = undefined;
    var dev: devtools.Dev = .{};
    var rig: Rig = undefined;
    try touchRig(&rig, &dev, &temp, &tune_buf);
    defer rig.deinit();
    defer rig.state.ctx.device.deinit();
    defer dev.deinit();
    defer dev.detach(&rig.state.ctx);
    const ctx = &rig.state.ctx;
    const game = &rig.state.game;
    dev.touch_scale = 2;

    // One finger held far longer than the gesture's hold, and two fingers: a long press and a pinch, not the gesture.
    touchDown(&rig, 1, 480, 320);
    try touchFrames(&rig, 60);
    touchDown(&rig, 2, 560, 320);
    try touchFrames(&rig, 60);
    try std.testing.expect(!dev.visible());
    touchUp(&rig, 2, 560, 320);
    touchUp(&rig, 1, 480, 320);
    try std.testing.expectEqual(@as(usize, 1), game.downs);
    try std.testing.expectEqual(@as(usize, 0), game.pointer_cancels);

    // Three fingers that drift are a game's drag.
    touchDown(&rig, 1, 300, 300);
    touchDown(&rig, 2, 400, 300);
    touchDown(&rig, 3, 500, 300);
    try touchFrames(&rig, 20);
    touchMove(&rig, 3, 500, 420);
    try touchFrames(&rig, 40);
    try std.testing.expect(!dev.visible());
    touchUp(&rig, 3, 500, 420);
    touchUp(&rig, 2, 400, 300);
    touchUp(&rig, 1, 300, 300);

    // Three still fingers for the hold open the tools; the game saw the first press and now sees it cancelled.
    const downs = game.downs;
    const fingers = game.fingers;
    const others = game.other_pointer;
    touchDown(&rig, 1, 300, 300);
    touchDown(&rig, 2, 400, 300);
    touchDown(&rig, 3, 500, 300);
    try touchFrames(&rig, 20);
    try std.testing.expect(!dev.visible());
    try touchFrames(&rig, 25);
    try std.testing.expect(dev.panel_open and dev.touch_opened);
    try std.testing.expectEqual(downs + 1, game.downs);
    try std.testing.expectEqual(@as(usize, 1), game.pointer_cancels);
    try std.testing.expectEqual(@as(usize, 3), game.finger_cancels);
    try std.testing.expect(ctx.active_pointer == null);
    // The rest of the gesture never reaches the game: lifting, and a finger that lands while the others are still down.
    const seen = game.fingers;
    try std.testing.expectEqual(fingers + 3 + 3, seen);
    touchUp(&rig, 2, 400, 300);
    touchDown(&rig, 4, 100, 500);
    touchUp(&rig, 4, 100, 500);
    touchUp(&rig, 1, 300, 300);
    touchUp(&rig, 3, 500, 300);
    try std.testing.expectEqual(seen, game.fingers);
    try std.testing.expectEqual(others, game.other_pointer);
    try std.testing.expectEqual(downs + 1, game.downs);
    try touchFrames(&rig, 2);
    const panel = dev.panel.?;
    try std.testing.expect(panel.touch);
    try std.testing.expectEqual(@as(f32, 2), panel.zoom);
    try std.testing.expectEqual(@as(f32, 480), panel.canvas[0]);

    // The next ordinary finger on the game is the game's again.
    const at = freeSpot(&dev);
    touchDown(&rig, 5, at.x, at.y);
    touchUp(&rig, 5, at.x, at.y);
    try std.testing.expectEqual(seen + 2, game.fingers);

    // The same gesture closes them.
    touchDown(&rig, 1, 300, 300);
    touchDown(&rig, 2, 400, 300);
    touchDown(&rig, 3, 500, 300);
    try touchFrames(&rig, 45);
    try std.testing.expect(!dev.panel_open and !dev.visible());
    touchUp(&rig, 1, 300, 300);
    touchUp(&rig, 2, 400, 300);
    touchUp(&rig, 3, 500, 300);

    // Turned off, it does nothing.
    dev.touch_open = null;
    touchDown(&rig, 1, 300, 300);
    touchDown(&rig, 2, 400, 300);
    touchDown(&rig, 3, 500, 300);
    try touchFrames(&rig, 60);
    try std.testing.expect(!dev.visible());
}

test "devtools touch: a finger over the panel never reaches the game, and the close button closes the tools" {
    if (!devtools.enabled) return error.SkipZigTest;
    const Rig = AgentRig(DevFingerGame);
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var tune_buf: [128]u8 = undefined;
    var dev: devtools.Dev = .{};
    var rig: Rig = undefined;
    try touchRig(&rig, &dev, &temp, &tune_buf);
    defer rig.deinit();
    defer rig.state.ctx.device.deinit();
    defer dev.deinit();
    defer dev.detach(&rig.state.ctx);
    const game = &rig.state.game;
    dev.touch_scale = 2;
    dev.touch_opened = true;
    dev.panel_open = true;
    try touchFrames(&rig, 3);
    const panel = dev.panel.?;
    try std.testing.expectEqual(@as(f32, 2), panel.zoom);

    // The status bar is 22 canvas pixels, 44 device pixels, tall now: a finger on it is on the panel.
    try std.testing.expect(dev.overUi(.{ .x = 500, .y = 620 }));
    touchDown(&rig, 1, 500, 620);
    try std.testing.expectEqual(@as(usize, 0), game.downs);
    try std.testing.expect(game.last_captured);
    // A second finger on the panel while another is the pointer: the game gets a captured finger, not a press.
    touchDown(&rig, 2, 200, 620);
    try std.testing.expect(game.last_captured);
    try std.testing.expectEqual(@as(usize, 0), game.downs);
    touchUp(&rig, 2, 200, 620);
    touchUp(&rig, 1, 500, 620);
    try std.testing.expectEqual(@as(usize, 0), game.other_pointer);

    // A finger on the game, away from every window and strip, is the game's.
    const at = freeSpot(&dev);
    touchDown(&rig, 3, at.x, at.y);
    touchUp(&rig, 3, at.x, at.y);
    try std.testing.expectEqual(@as(usize, 1), game.downs);
    try std.testing.expect(!game.last_captured);

    // The close button is in the toolbar, reachable by a tap.
    const rect = (try panel.screen.read(panel.ids.close_tools)).rect;
    try std.testing.expect(rect.w * 2 >= 40 and rect.h * 2 >= 40);
    const cx = (rect.x + rect.w / 2) * 2;
    const cy = (rect.y + rect.h / 2) * 2;
    try std.testing.expect(dev.overUi(.{ .x = cx, .y = cy }));
    touchDown(&rig, 4, cx, cy);
    touchUp(&rig, 4, cx, cy);
    try touchFrames(&rig, 3);
    try std.testing.expect(!dev.panel_open);
}

/// Three fingers held until the tools open, at the places `freeSpot` leaves alone, then the rig settled.
fn touchFire(rig: *AgentRig(DevFingerGame)) !void {
    touchDown(rig, 1, 300, 300);
    touchDown(rig, 2, 400, 300);
    touchDown(rig, 3, 500, 300);
    try touchFrames(rig, 45);
}

test "devtools touch: focus lost during a fired gesture starts the gesture over, and one cancelled finger is swallowed" {
    if (!devtools.enabled) return error.SkipZigTest;
    const Rig = AgentRig(DevFingerGame);
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var tune_buf: [128]u8 = undefined;
    var dev: devtools.Dev = .{};
    var rig: Rig = undefined;
    try touchRig(&rig, &dev, &temp, &tune_buf);
    defer rig.deinit();
    defer rig.state.ctx.device.deinit();
    defer dev.deinit();
    defer dev.detach(&rig.state.ctx);
    const game = &rig.state.game;
    dev.touch_scale = 2;

    // One finger of the fired gesture is cancelled by the system: the game never hears of it, and the other two are
    // still swallowed until they lift.
    try touchFire(&rig);
    try std.testing.expect(dev.panel_open);
    const seen = game.fingers;
    touchEvent(&rig, sdl.SDL_EVENT_FINGER_CANCELED, 2, 400.0 / 960.0, 300.0 / 640.0);
    touchMove(&rig, 1, 301, 300);
    try std.testing.expectEqual(seen, game.fingers);
    touchUp(&rig, 1, 301, 300);
    touchUp(&rig, 3, 500, 300);
    const at = freeSpot(&dev);
    touchDown(&rig, 5, at.x, at.y);
    touchUp(&rig, 5, at.x, at.y);
    try std.testing.expectEqual(seen + 2, game.fingers);

    // The window loses focus with all three fingers of the next gesture still down and no lift to come: the tracker starts
    // over, so the game's next touch is its own and the gesture works again.
    try touchFire(&rig);
    try std.testing.expect(!dev.panel_open);
    const downs = game.downs;
    var lost: sdl.SDL_Event = .{ .window = .{ .type = sdl.SDL_EVENT_WINDOW_FOCUS_LOST, .windowID = sdl.SDL_GetWindowID(rig.window) } };
    _ = Rig.C.event(&rig.state, &lost);
    touchDown(&rig, 6, at.x, at.y);
    touchUp(&rig, 6, at.x, at.y);
    try std.testing.expectEqual(downs + 1, game.downs);
    try touchFire(&rig);
    try std.testing.expect(dev.panel_open);
}

test "devtools app loads the flagged file after late attach and applies it to late tunables and a late mixer" {
    if (!devtools.enabled) return error.SkipZigTest;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(io, .{ .sub_path = "tune.json", .data =
        \\{"initial.count":1000,"late.mode":"second","late.offset":[10,20],"audio.master.gain_db":-12,"audio.bus1.gain_db":-6}
    });
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try temp.dir.realPathFile(io, "tune.json", &path);
    const Rig = AgentRig(DevTestGame);
    var rig: Rig = undefined;
    host.agent.applyHeadless();
    try rig.init(agent_test_policy);
    defer rig.deinit();
    rig.fixedStep(60);

    var dev: devtools.Dev = .{};
    var initial: struct { count: u32 = 100, untouched: u32 = 0 } = .{ .untouched = 7 };
    try Rig.C.advance(&rig.state);
    try std.testing.expectEqual(@as(usize, 1), rig.state.game.frames);
    rig.state.ctx.tune_file = path[0..path_len];
    try dev.init(rig.state.ctx.gpa, .{});
    defer dev.deinit();
    dev.declareGroups(&.{"late"});
    try dev.addTunables("initial", &initial);
    try dev.attach(&rig.state.ctx);
    defer dev.detach(&rig.state.ctx);

    try std.testing.expectEqual(@as(u32, 100), initial.count);
    try Rig.C.advance(&rig.state);
    try std.testing.expectEqual(@as(u32, 1000), initial.count);
    try std.testing.expectEqual(@as(u32, 7), initial.untouched);
    try std.testing.expect(dev.registry.find("audio.master.gain_db") == null);
    try dev.save();
    var bytes: [512]u8 = undefined;
    const saved = try temp.dir.readFile(io, "tune.json", &bytes);
    try std.testing.expect(std.mem.indexOf(u8, saved, "\"late.mode\":\"second\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, saved, "\"audio.bus1.gain_db\":-6") != null);

    // A malformed replacement leaves the cached strings and arrays available for registrations.
    try temp.dir.writeFile(io, .{ .sub_path = "tune.json", .data = "{" });
    dev.watch.?.next_ns = 0;
    try Rig.C.advance(&rig.state);
    const Late = struct { mode: enum { first, second } = .first, offset: [2]f32 = @splat(0) };
    var late: Late = .{};
    try dev.addTunables("late", &late);
    try std.testing.expectEqual(Late{}, late);
    const scope = devtools.builtins.enter(&rig.state.ctx);
    const mixer = host.audio.Mixer.init(std.testing.allocator, .{ .clips = 1, .voices = 1, .buses = 2 }) catch |err| {
        scope.leave();
        return err;
    };
    scope.leave();
    defer mixer.deinit();
    _ = mixer.setMasterDb(-3);
    try Rig.C.advance(&rig.state);
    try std.testing.expectEqual(Late{ .mode = .second, .offset = .{ 10, 20 } }, late);
    const master = dev.registry.find("audio.master.gain_db").?;
    try std.testing.expect(master.from_file and master.overridden);
    try std.testing.expectApproxEqAbs(@as(f64, -3), master.default.float, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25118864), @as(f32, @bitCast(mixer.core.master.dev_gain.load(.monotonic))), 0.00001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5011872), @as(f32, @bitCast(mixer.core.buses[1].dev_gain.load(.monotonic))), 0.00001);
}

test "devtools app reports save conflicts in the console and agent" {
    if (!devtools.enabled) return error.SkipZigTest;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(io, .{ .sub_path = "tune.json", .data = "{\"g.count\":3}" });
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try temp.dir.realPathFile(io, "tune.json", &path);
    const Rig = AgentRig(DevTestGame);
    var rig: Rig = undefined;
    host.agent.applyHeadless();
    try rig.init(agent_test_policy);
    defer rig.deinit();
    rig.fixedStep(60);
    rig.state.ctx.tune_file = path[0..path_len];

    var dev: devtools.Dev = .{};
    var game: struct { count: u32 = 0 } = .{};
    try dev.init(rig.state.ctx.gpa, .{});
    defer dev.deinit();
    try dev.addTunables("g", &game);
    try dev.attach(&rig.state.ctx);
    defer dev.detach(&rig.state.ctx);
    try Rig.C.advance(&rig.state);
    try std.testing.expectEqual(3, game.count);
    dev.watch.?.next_ns = std.math.maxInt(u64);
    const editor = "{\"g.count\":9,\"g.v\":2}";
    try temp.dir.writeFile(io, .{ .sub_path = "tune.json", .data = editor });

    try dev.submit("save");
    try Rig.C.advance(&rig.state);
    try std.testing.expect(std.mem.indexOf(u8, dev.commands.recent(0), "OverridesChanged") != null);
    const save = rig.state.ctx.agent.findCommand("tune.save").?;
    try std.testing.expectError(error.OverridesChanged, save.run(save.userdata, ""));
    var bytes: [128]u8 = undefined;
    try std.testing.expectEqualStrings(editor, try temp.dir.readFile(io, "tune.json", &bytes));

    try Rig.C.advance(&rig.state);
    try std.testing.expectEqual(9, game.count);
}

test "devtools detaches after the game cleared ctx.dev and initializes again after deinit" {
    if (!devtools.enabled) return error.SkipZigTest;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(io, .{ .sub_path = "tune.json", .data = "{\"g.count\":3}" });
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try temp.dir.realPathFile(io, "tune.json", &path);
    const Rig = AgentRig(DevTestGame);
    var rig: Rig = undefined;
    host.agent.applyHeadless();
    try rig.init(agent_test_policy);
    defer rig.deinit();
    rig.fixedStep(60);
    rig.state.ctx.tune_file = path[0..path_len];
    const ctx = &rig.state.ctx;

    const Game = struct {
        fn give(_: *@This(), _: u32) void {}
    };
    var give_context: Game = .{};
    var dev: devtools.Dev = .{};
    var game: struct { count: u32 = 0 } = .{};
    for (0..2) |_| {
        game.count = 0;
        try dev.init(ctx.gpa, .{});
        try dev.command("give", Game.give, &give_context, .{});
        try dev.addTunables("g", &game);
        try dev.attach(ctx);
        try Rig.C.advance(&rig.state);
        try std.testing.expectEqual(3, game.count);
        ctx.dev = null; // A game that clears the pointer by hand can still detach.
        dev.detach(ctx);
        try std.testing.expect(dev.agent == null);
        try std.testing.expect(ctx.agent.findCommand("tune.save") == null);
        try std.testing.expect(ctx.agent.findCommand("give") == null);
        dev.deinit();
    }
}

test "devtools app tune.set from a script works with no tune file, on in-memory overrides" {
    if (!devtools.enabled) return error.SkipZigTest;
    const Rig = AgentRig(DevTestGame);
    var rig: Rig = undefined;
    host.agent.applyHeadless();
    try rig.init(agent_test_policy);
    defer rig.deinit();
    rig.fixedStep(60);
    const ctx = &rig.state.ctx;
    try std.testing.expect(ctx.tune_file == null);

    var dev: devtools.Dev = .{};
    var game: struct { count: u32 = 0, speed: f32 = 1 } = .{};
    try dev.init(ctx.gpa, .{});
    defer dev.deinit();
    try dev.addTunables("g", &game);
    try dev.attach(ctx);
    defer dev.detach(ctx);
    try ctx.agent.startScript("tune", ".{ .steps = .{ .{ .call = .{ .name = \"tune.set\", .args = \"g.count 42\" } }, .{ .call = .{ .name = \"tune.set\", .args = \"{\\\"path\\\":\\\"g.speed\\\",\\\"value\\\":2.5}\" } }, .{ .wait_frames = 1 }, .quit } }");
    for (0..8) |_| {
        if (ctx.agent.status != .running) break;
        try Rig.C.advance(&rig.state);
    }
    try std.testing.expectEqual(.passed, ctx.agent.status);
    try std.testing.expectEqual(@as(u32, 42), game.count);
    try std.testing.expectEqual(@as(f32, 2.5), game.speed);
    ctx.agent.endScript();
}

test "devtools app watcher sees an editor replacement that raced a save" {
    const Watch = @import("file_watch.zig").Watch;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var watch: Watch = .initIn(io, temp.dir, "tune.json");
    try temp.dir.writeFile(io, .{ .sub_path = "tune.json", .data = "{\"fog.density\":0.6}" });
    const saved = try temp.dir.statFile(io, "tune.json", .{});
    var editor = try temp.dir.createFileAtomic(io, "tune.json", .{ .replace = true });
    defer editor.deinit(io);
    try editor.file.writeStreamingAll(io, "{\"fog.density\":0.7}");
    try editor.file.setTimestamps(io, .{ .modify_timestamp = .{ .new = saved.mtime } });
    try editor.replace(io);
    const replacement = try temp.dir.statFile(io, "tune.json", .{});
    try std.testing.expectEqual(saved.mtime, replacement.mtime);
    try std.testing.expectEqual(saved.size, replacement.size);
    try std.testing.expect(saved.inode != replacement.inode);
    watch.acknowledgeWrite(saved);
    try std.testing.expect(watch.poll(io, 0));
    try std.testing.expect(!watch.poll(io, std.time.ns_per_s));
}

test "devtools app disables a failing panel once and profiles boundary allocations" {
    if (!devtools.enabled) return error.SkipZigTest;
    const Rig = AgentRig(DevTestGame);
    const Probe = struct {
        var allocator: std.mem.Allocator = undefined;
        var counted: usize = 0;
        var disable_logs: usize = 0;

        fn touch(_: *@This()) void {
            const bytes = allocator.alloc(u8, 73) catch return;
            defer allocator.free(bytes);
            counted += 1;
        }

        fn log(_: ?*anyopaque, _: c_int, _: sdl.SDL_LogPriority, message: [*c]const u8) callconv(.c) void {
            if (std.mem.startsWith(u8, std.mem.span(message), "GabKit dev tools panel disabled:")) disable_logs += 1;
        }
    };
    var rig: Rig = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    rig.fixedStep(60);
    var output: sdl.SDL_LogOutputFunction = null;
    var userdata: ?*anyopaque = null;
    sdl.SDL_GetLogOutputFunction(&output, &userdata);
    sdl.SDL_SetLogOutputFunction(Probe.log, null);
    defer sdl.SDL_SetLogOutputFunction(output, userdata);
    Probe.disable_logs = 0;
    Probe.counted = 0;

    var probe: Probe = .{};
    var dev: devtools.Dev = .{};
    var settings: struct { count: u32 = 0 } = .{};
    try dev.init(rig.state.ctx.gpa, .{});
    defer dev.deinit();
    try dev.addTunables("game", &settings);
    try dev.attach(&rig.state.ctx);
    defer dev.detach(&rig.state.ctx);
    if (host.profiler.enabled) {
        host.profiler.deinit();
        try host.profiler.init(.{});
        rig.state.counting_gpa = .{ .backing = std.testing.allocator };
        Probe.allocator = rig.state.counting_gpa.allocator();
        dev.onTouch(&probe, Probe.touch);
    }
    defer if (host.profiler.enabled) host.profiler.deinit();
    try Rig.C.advance(&rig.state);
    if (host.profiler.enabled) {
        try dev.submit("set game.count 3");
        try Rig.C.advance(&rig.state);
        try std.testing.expectEqual(@as(u32, 3), settings.count);
        try std.testing.expectEqual(@as(usize, 1), Probe.counted);
        const frame = host.profiler.global.recent(0).?;
        try std.testing.expectEqual(@as(u64, 73), frame.alloc_bytes);
        try std.testing.expect(frame.alloc_violation);
        try std.testing.expect(try host.profiler.global.measure("zone:frame.devtools.watch", .last, 1) > 0);
    }

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    rig.state.ctx.gpa = failing.allocator();
    dev.panel_open = true;
    const frames_before = rig.state.game.frames;
    const ticks_before = rig.state.game.ticks;
    try Rig.C.advance(&rig.state);
    try std.testing.expect(failing.has_induced_failure and dev.panel_disabled and !dev.visible());
    var f1: sdl.SDL_Event = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .scancode = sdl.SDL_SCANCODE_F1, .key = sdl.SDLK_F1 } };
    try Rig.C.handleEvent(&rig.state, &f1, true);
    try Rig.C.advance(&rig.state);
    try std.testing.expectEqual(frames_before + 2, rig.state.game.frames);
    try std.testing.expectEqual(ticks_before + 2, rig.state.game.ticks);
    try std.testing.expectEqual(@as(usize, 1), Probe.disable_logs);
    try std.testing.expectEqual(@as(usize, 1), rig.state.game.raw_keys);
}

test "devtools app routes keys by focus or hover and keeps non-opt-in mouse fallback" {
    if (!devtools.enabled) return error.SkipZigTest;
    const Rig = AgentRig(DevTestGame);
    const Test = struct {
        fn key(state: *Rig.C.State, code: sdl.SDL_Keycode, scancode: sdl.SDL_Scancode) !void {
            try keyWithMods(state, code, scancode, 0);
        }

        fn keyWithMods(state: *Rig.C.State, code: sdl.SDL_Keycode, scancode: sdl.SDL_Scancode, mods: sdl.SDL_Keymod) !void {
            var raw: sdl.SDL_Event = .{ .key = .{ .type = sdl.SDL_EVENT_KEY_DOWN, .key = code, .scancode = scancode, .mod = mods } };
            try Rig.C.handleEvent(state, &raw, true);
            raw.key.type = sdl.SDL_EVENT_KEY_UP;
            try Rig.C.handleEvent(state, &raw, true);
        }
    };
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    // The saved layout goes beside the overrides file: keep it out of the working tree and out of later runs.
    var tune_buf: [128]u8 = undefined;
    var rig: Rig = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    rig.fixedStep(60);
    try std.testing.expect(sdl.SDL_SetWindowSize(rig.window, 960, 640));
    const ctx = &rig.state.ctx;
    ctx.metrics = try Metrics.fetch(rig.window);
    ctx.device = try host.gpu.Device.init();
    defer ctx.device.deinit();
    ctx.gpa = std.testing.allocator;
    ctx.tune_file = try std.fmt.bufPrint(&tune_buf, ".zig-cache/tmp/{s}/tune.json", .{temp.sub_path});
    var dev: devtools.Dev = .{};
    try dev.attach(ctx);
    defer dev.deinit();
    defer dev.detach(ctx);

    try ctx.startTextWith(.{});
    try Test.key(&rig.state, sdl.SDLK_F1, sdl.SDL_SCANCODE_F1);
    try Rig.C.advance(&rig.state);
    const panel = dev.panel.?;
    try std.testing.expect(panel.controls.focused() == null);
    try Test.key(&rig.state, sdl.SDLK_LEFT, sdl.SDL_SCANCODE_LEFT);
    try Test.key(&rig.state, sdl.SDLK_UP, sdl.SDL_SCANCODE_UP);
    try Test.key(&rig.state, sdl.SDLK_SPACE, sdl.SDL_SCANCODE_SPACE);
    try std.testing.expectEqual(@as(usize, 1), rig.state.game.mapped_keys);
    try std.testing.expectEqual(@as(usize, 5), rig.state.game.raw_keys);

    var hover: sdl.SDL_Event = .{ .motion = .{ .type = sdl.SDL_EVENT_MOUSE_MOTION, .which = 1, .x = 700, .y = 300 } };
    try Rig.C.handleEvent(&rig.state, &hover, true);
    try std.testing.expectEqual(input.Vec2{ .x = 700, .y = 300 }, panel.mouse_position.?);
    // Hovering a window does not give it the keyboard: only the focused window gets keys, so the game keeps this one.
    const raw_before = rig.state.game.raw_keys;
    const mapped_before = rig.state.game.mapped_keys;
    try Test.key(&rig.state, sdl.SDLK_RIGHT, sdl.SDL_SCANCODE_RIGHT);
    const right_raw = rig.state.game.raw_keys - raw_before;
    const right_mapped = rig.state.game.mapped_keys - mapped_before;
    try std.testing.expect(right_raw != 0);
    try Test.keyWithMods(&rig.state, sdl.SDLK_C, sdl.SDL_SCANCODE_C, sdl.SDL_KMOD_CTRL);
    try Test.keyWithMods(&rig.state, sdl.SDLK_X, sdl.SDL_SCANCODE_X, sdl.SDL_KMOD_CTRL);
    try Test.keyWithMods(&rig.state, sdl.SDLK_V, sdl.SDL_SCANCODE_V, sdl.SDL_KMOD_CTRL);
    try std.testing.expectEqual(@as(usize, 3), rig.state.game.clipboard_keys);
    var wheel: sdl.SDL_Event = .{ .wheel = .{ .type = sdl.SDL_EVENT_MOUSE_WHEEL, .which = 1, .y = -1, .mouse_x = 700, .mouse_y = 300 } };
    try Rig.C.handleEvent(&rig.state, &wheel, true);
    try std.testing.expectEqual(@as(usize, 0), rig.state.game.raw_wheel);
    wheel.wheel.mouse_x = 20;
    try Rig.C.handleEvent(&rig.state, &wheel, true);
    try Rig.C.handleEvent(&rig.state, &hover, true);
    var leave: sdl.SDL_Event = .{ .window = .{ .type = sdl.SDL_EVENT_WINDOW_MOUSE_LEAVE, .windowID = sdl.SDL_GetWindowID(rig.window) } };
    try Rig.C.handleEvent(&rig.state, &leave, true);
    try std.testing.expectEqual(@as(usize, 1), rig.state.game.raw_wheel);
    try std.testing.expectEqual(@as(usize, 1), rig.state.game.raw_leave);
    try std.testing.expectEqual(@as(usize, 0), rig.state.game.hover_events);
    try std.testing.expect(panel.mouse_position == null);
    ctx.hover_and_wheel = true;
    try Rig.C.handleEvent(&rig.state, &hover, true);
    try Rig.C.handleEvent(&rig.state, &leave, true);
    try std.testing.expectEqual(@as(usize, 1), rig.state.game.hover_leave);
    try std.testing.expectEqual(@as(usize, 1), rig.state.game.raw_leave);

    try rig.clickNode(panel, "WinTunables/Body/Search");
    try std.testing.expect(panel.search.isFocused());
    hover.motion.x = 20;
    try Rig.C.handleEvent(&rig.state, &hover, true);
    var letters: [3:0]u8 = "abc".*;
    var input_event: sdl.SDL_Event = .{ .text = .{ .type = sdl.SDL_EVENT_TEXT_INPUT, .text = &letters } };
    try Rig.C.handleEvent(&rig.state, &input_event, true);
    try Test.key(&rig.state, sdl.SDLK_LEFT, sdl.SDL_SCANCODE_LEFT);
    try Test.key(&rig.state, sdl.SDLK_UP, sdl.SDL_SCANCODE_UP);
    try Test.key(&rig.state, sdl.SDLK_SPACE, sdl.SDL_SCANCODE_SPACE);
    var space: [1:0]u8 = " ".*;
    input_event.text.text = &space;
    try Rig.C.handleEvent(&rig.state, &input_event, true);
    try std.testing.expectEqualStrings("ab c", panel.search.value());
    try ctx.setClipboardText("d");
    try Test.keyWithMods(&rig.state, sdl.SDLK_V, sdl.SDL_SCANCODE_V, sdl.SDL_KMOD_CTRL);
    try std.testing.expectEqualStrings("ab dc", panel.search.value());
    try std.testing.expectEqual(@as(usize, 3), rig.state.game.clipboard_keys);
    try std.testing.expectEqual(4 + right_mapped, rig.state.game.mapped_keys);
    try std.testing.expectEqual(8 + right_raw, rig.state.game.raw_keys);
}

test "devtools app keyboard focus returns to the game and a quality tier never disables the overlay" {
    if (!devtools.enabled) return error.SkipZigTest;
    const Rig = AgentRig(DevTestGame);
    const Probe = struct {
        calls: u32 = 0,
        fn changed(p: *@This(), _: u8) void {
            p.calls += 1;
        }
    };
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var tune_buf: [128]u8 = undefined;
    var rig: Rig = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    rig.fixedStep(60);
    try std.testing.expect(sdl.SDL_SetWindowSize(rig.window, 960, 640));
    const ctx = &rig.state.ctx;
    ctx.metrics = try Metrics.fetch(rig.window);
    ctx.device = try host.gpu.Device.init();
    defer ctx.device.deinit();
    ctx.gpa = std.testing.allocator;
    ctx.tune_file = try std.fmt.bufPrint(&tune_buf, ".zig-cache/tmp/{s}/tune.json", .{temp.sub_path});
    var dev: devtools.Dev = .{};
    try dev.attach(ctx);
    defer dev.deinit();
    defer dev.detach(ctx);
    var probe: Probe = .{};
    dev.onQuality(&probe, Probe.changed);
    dev.quality_tier = 2; // Chosen before the panel exists: creating the toolbar is not a change.
    dev.panel_open = true;
    try Rig.C.advance(&rig.state);
    try Rig.C.advance(&rig.state);
    const panel = dev.panel.?;
    try std.testing.expect(!dev.panel_disabled);
    try std.testing.expectEqual(@as(u8, 2), dev.quality_tier);
    try std.testing.expectEqual(@as(u32, 0), probe.calls);
    dev.quality_tier = 200; // Out of the dropdown's range: clamped when shown instead of failing.
    try Rig.C.advance(&rig.state);
    try std.testing.expect(!dev.panel_disabled);

    try rig.clickNode(panel, "WinTunables/Body/Search");
    try std.testing.expect(panel.search.isFocused());
    try rig.click(100, 300); // The game
    try std.testing.expect(!panel.search.isFocused() and panel.controls.focused() == null);
    try rig.clickNode(panel, "WinTunables/Body/Search");
    try std.testing.expect(panel.search.isFocused());
    panel.set.hide(@intFromEnum(devtools.windows.Win.tunables));
    try Rig.C.advance(&rig.state);
    try std.testing.expect(!panel.search.isFocused() and panel.controls.focused() == null);
}

const DevAppRig = AgentRig(DevTestGame);

fn waitForDevReply(rig: *DevAppRig, client: *host.agent.control.TestClient, previous: u32) ![]const u8 {
    const control = rig.state.ctx.agent.control.?;
    for (0..400) |frame| {
        if (control.replied != previous) return (try client.line()) orelse error.ConnectionClosed;
        if (frame > 20) sdl.SDL_Delay(1);
        try DevAppRig.C.advance(&rig.state);
    }
    return error.NoReply;
}

test "devtools panel Pause interrupts a live step and reports completed ticks" {
    if (!devtools.enabled) return error.SkipZigTest;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var out_buf: [128]u8 = undefined;
    var rig: DevAppRig = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    rig.fixedStep(60);
    try std.testing.expect(sdl.SDL_SetWindowSize(rig.window, 960, 640));
    const ctx = &rig.state.ctx;
    ctx.metrics = try Metrics.fetch(rig.window);
    ctx.device = try host.gpu.Device.init();
    defer ctx.device.deinit();
    ctx.gpa = std.testing.allocator;
    ctx.agent.out_dir = try std.fmt.bufPrint(&out_buf, ".zig-cache/tmp/{s}", .{temp.sub_path});
    var tune_buf: [128]u8 = undefined;
    ctx.tune_file = try std.fmt.bufPrint(&tune_buf, ".zig-cache/tmp/{s}/tune.json", .{temp.sub_path});
    try host.agent.control.Control.start(&ctx.agent, 0, "Panel step", false);
    const control = ctx.agent.control.?;
    const client = try host.agent.control.TestClient.connect(control.port);
    defer client.close();
    var dev: devtools.Dev = .{};
    try dev.attach(ctx);
    defer dev.deinit();
    defer dev.detach(ctx);
    dev.panel_open = true;
    var request: [128]u8 = undefined;
    try client.sendLine(try std.fmt.bufPrint(&request, "{{\"token\":\"{s}\",\"cmd\":\"pause\"}}", .{control.token}));
    try std.testing.expect(std.mem.indexOf(u8, try waitForDevReply(&rig, client, 0), "\"ok\":true") != null);
    const before_ticks = rig.state.game.ticks;
    const before_reply = control.replied;
    try client.sendLine("{\"cmd\":\"step\",\"n\":10}");
    for (0..400) |frame| {
        if (control.time.step_left != 0) break;
        if (frame > 20) sdl.SDL_Delay(1);
        try DevAppRig.C.advance(&rig.state);
    }
    try std.testing.expectEqual(@as(u32, 9), control.time.step_left);
    try rig.clickNode(dev.panel.?, "Toolbar/Step"); // Step tick leaves the live request in place.
    try std.testing.expectEqual(@as(u32, 9), control.time.step_left);
    try DevAppRig.C.advance(&rig.state);
    try rig.clickNode(dev.panel.?, "Toolbar/Play"); // Pause ends it after two ticks.
    const reply = try waitForDevReply(&rig, client, before_reply);
    const decoded = try std.json.parseFromSlice(struct { ok: bool, ticks: u32 }, std.testing.allocator, reply, .{ .ignore_unknown_fields = true });
    defer decoded.deinit();
    try std.testing.expect(decoded.value.ok);
    try std.testing.expectEqual(@as(u32, 2), decoded.value.ticks);
    try std.testing.expectEqual(before_ticks + 2, rig.state.game.ticks);
    try std.testing.expect(control.time.paused and control.time.step_left == 0);
    try rig.clickNode(dev.panel.?, "Toolbar/Play"); // Resume still works after the request ends.
    try DevAppRig.C.advance(&rig.state);
    try std.testing.expectEqual(before_ticks + 3, rig.state.game.ticks);
}

test "devtools app captures from script, live control and profiler buttons" {
    if (!devtools.enabled or !host.profiler.enabled) return error.SkipZigTest;
    const profiler = host.profiler;
    const capture_data = @import("profile_capture.zig");
    profiler.deinit();
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    defer profiler.deinit();
    var out_buf: [128]u8 = undefined;
    const out = try std.fmt.bufPrint(&out_buf, ".zig-cache/tmp/{s}", .{temp.sub_path});
    var rig: DevAppRig = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    rig.fixedStep(60);
    try std.testing.expect(sdl.SDL_SetWindowSize(rig.window, 960, 640));
    const ctx = &rig.state.ctx;
    ctx.metrics = try Metrics.fetch(rig.window);
    ctx.device = try host.gpu.Device.init();
    defer ctx.device.deinit();
    ctx.gpa = std.testing.allocator;
    ctx.agent.out_dir = out;
    var tune_buf: [128]u8 = undefined;
    ctx.tune_file = try std.fmt.bufPrint(&tune_buf, ".zig-cache/tmp/{s}/tune.json", .{temp.sub_path});
    var dev: devtools.Dev = .{};
    try dev.attach(ctx);
    defer dev.deinit();
    defer dev.detach(ctx);

    const Check = struct {
        fn liveCapture(app: *DevAppRig, control: *host.agent.control.Control, previous_reply: u32) !u64 {
            for (0..400) |frame| {
                if (control.capture != null) return profiler.global.recent(0).?.index + 1;
                if (control.replied != previous_reply) return error.CaptureRejected;
                if (frame > 20) sdl.SDL_Delay(1);
                try DevAppRig.C.advance(&app.state);
            }
            return error.MissingLiveCapture;
        }

        fn file(dir: std.Io.Dir, name: []const u8, first: u64, count: usize) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const bytes = try dir.readFileAlloc(std.testing.io, name, a, .limited(16 * 1024 * 1024));
            const decoded = try capture_data.decode(a, bytes);
            try std.testing.expectEqual(count, decoded.frames.len);
            try std.testing.expectEqual(first, decoded.frames[0].index);
        }
    };
    try ctx.agent.startScript("capture", ".{ .steps = .{ .{ .capture = .{ .frames = 2 } } } }");
    try DevAppRig.C.advance(&rig.state);
    try DevAppRig.C.advance(&rig.state);
    try std.testing.expectEqual(.running, ctx.agent.status);
    const script_capture = ctx.agent.capture orelse return error.MissingScriptCapture;
    try std.testing.expectEqual(.pending, script_capture.status());
    for (0..400) |frame| {
        if (ctx.agent.status != .running) break;
        if (frame > 20) sdl.SDL_Delay(1);
        try DevAppRig.C.advance(&rig.state);
    }
    try std.testing.expectEqual(.passed, ctx.agent.status);
    try Check.file(temp.dir, std.fs.path.basename(script_capture.path), 2, 2);
    ctx.agent.endScript();
    ctx.stop = false;

    try host.agent.control.Control.start(&ctx.agent, 0, "Capture test", false);
    const control = ctx.agent.control.?;
    const client = try host.agent.control.TestClient.connect(control.port);
    defer client.close();
    var request: [200]u8 = undefined;
    try client.sendLine(try std.fmt.bufPrint(&request, "{{\"token\":\"{s}\",\"cmd\":\"profile\",\"action\":\"capture\",\"frames\":2,\"out\":\"live.gkprof\"}}", .{control.token}));
    const first_live_frame = try Check.liveCapture(&rig, control, 0);
    const reply = try waitForDevReply(&rig, client, 0);
    try std.testing.expect(std.mem.indexOf(u8, reply, "\"ok\":true") != null);
    try Check.file(temp.dir, "live.gkprof", first_live_frame, 2);
    const previous_reply = control.replied;
    try client.sendLine("{\"cmd\":\"profile\",\"action\":\"capture\",\"ms\":1,\"before\":0,\"out\":\"spike.gkprof\"}");
    const spike_frame = try Check.liveCapture(&rig, control, previous_reply);
    sdl.SDL_Delay(2);
    try std.testing.expect(std.mem.indexOf(u8, try waitForDevReply(&rig, client, previous_reply), "\"ok\":true") != null);
    try Check.file(temp.dir, "spike.gkprof", spike_frame, 1);

    dev.panel_open = true;
    try DevAppRig.C.advance(&rig.state);
    dev.panel.?.set.show(@intFromEnum(devtools.windows.Win.profiler));
    try DevAppRig.C.advance(&rig.state);

    try rig.clickNode(dev.panel.?, "WinProfiler/Body/Profile/Capture");
    try DevAppRig.C.advance(&rig.state);
    const panel_capture = dev.panel.?.profile.handle orelse return error.MissingPanelCapture;
    const first_panel_frame = profiler.global.recent(0).?.index + 1;
    for (0..500) |frame| {
        if (panel_capture.status() != .pending) break;
        if (frame > 120) sdl.SDL_Delay(1);
        try DevAppRig.C.advance(&rig.state);
    }
    try std.testing.expectEqual(.ready, panel_capture.status());
    try Check.file(temp.dir, std.fs.path.basename(panel_capture.path), first_panel_frame, 120);

    try rig.clickNode(dev.panel.?, "WinProfiler/Body/Profile/ArmSpike"); // Arm spike
    try DevAppRig.C.advance(&rig.state);
    const panel_spike = dev.panel.?.profile.handle orelse return error.MissingPanelCapture;
    try std.testing.expectEqual(.pending, panel_spike.status());
    panel_spike.cancel();

    // Reproduce publication after the live poll but before the panel handles its request.
    const uncollected_reply = control.replied;
    try client.sendLine("{\"cmd\":\"profile\",\"action\":\"capture\",\"frames\":1,\"out\":\"uncollected.gkprof\"}");
    profiler.global.beginFrame();
    for (0..400) |frame| {
        if (control.capture != null or control.replied != uncollected_reply) break;
        if (frame > 20) sdl.SDL_Delay(1);
        _ = ctx.agent.pump();
    }
    profiler.global.endFrame();
    const uncollected = control.capture orelse return error.MissingLiveCapture;
    profiler.global.beginFrame();
    profiler.global.endFrame();
    for (0..400) |_| {
        if (uncollected.status() != .pending) break;
        sdl.SDL_Delay(1);
    }
    try std.testing.expectEqual(.ready, uncollected.status());
    try rig.clickNode(dev.panel.?, "WinProfiler/Body/Profile/Capture");
    try dev.boundary(ctx, 1.0 / 60.0);
    const panel = dev.panel.?;
    try std.testing.expect(panel.profile.handle == null);
    const status = panel.screen.runtime.readNode(panel.ids.message).?.p.text.?.str.literal;
    try std.testing.expectEqualStrings("CapturePending", status);
    const kept_reply = try waitForDevReply(&rig, client, uncollected_reply);
    try std.testing.expect(std.mem.indexOf(u8, kept_reply, "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, kept_reply, "uncollected.gkprof") != null);
}

test "orientation hints follow the manifest orientation" {
    try std.testing.expectEqualStrings("Portrait", orientationHint("portrait").?);
    try std.testing.expectEqualStrings("LandscapeLeft", orientationHint("landscape").?);
    try std.testing.expectEqualStrings("LandscapeLeft LandscapeRight", orientationHint("sensorLandscape").?);
    try std.testing.expectEqualStrings("Portrait PortraitUpsideDown", orientationHint("sensorPortrait").?);
    try std.testing.expect(orientationHint("unspecified") == null);
    try std.testing.expect(orientationHint("fullSensor") == null);
}

test "the orientation hint is set on Android unless the game set one, and never elsewhere" {
    _ = sdl.SDL_ResetHint(sdl.SDL_HINT_ORIENTATIONS);
    defer _ = sdl.SDL_ResetHint(sdl.SDL_HINT_ORIENTATIONS);
    applyOrientationHint("sensorLandscape", false);
    try std.testing.expect(sdl.SDL_GetHint(sdl.SDL_HINT_ORIENTATIONS) == null);
    applyOrientationHint("unspecified", true);
    try std.testing.expect(sdl.SDL_GetHint(sdl.SDL_HINT_ORIENTATIONS) == null);
    applyOrientationHint("sensorLandscape", true);
    try std.testing.expectEqualStrings("LandscapeLeft LandscapeRight", std.mem.span(sdl.SDL_GetHint(sdl.SDL_HINT_ORIENTATIONS).?));
    // A hint the game set in `pre_init` wins, whatever the identity says.
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_ORIENTATIONS, "Portrait");
    applyOrientationHint("sensorLandscape", true);
    try std.testing.expectEqualStrings("Portrait", std.mem.span(sdl.SDL_GetHint(sdl.SDL_HINT_ORIENTATIONS).?));
}

test "Android drops the flags of every subsystem its SDL build compiles out, other platforms keep them" {
    const pads = sdl.SDL_INIT_GAMEPAD | sdl.SDL_INIT_JOYSTICK | sdl.SDL_INIT_HAPTIC;
    const wanted = sdl.SDL_INIT_AUDIO | sdl.SDL_INIT_SENSOR | sdl.SDL_INIT_CAMERA | pads;
    const android = platformInitFlags(wanted, true);
    // Joystick, gamepad and haptic are built on Android (GKIT-78): they pass through.
    try std.testing.expectEqual(@as(sdl.SDL_InitFlags, sdl.SDL_INIT_AUDIO | pads), android.flags);
    try std.testing.expectEqual(@as(sdl.SDL_InitFlags, sdl.SDL_INIT_SENSOR | sdl.SDL_INIT_CAMERA), android.dropped);
    try std.testing.expectEqual(@as(sdl.SDL_InitFlags, sdl.SDL_INIT_AUDIO | sdl.SDL_INIT_JOYSTICK), platformInitFlags(sdl.SDL_INIT_AUDIO | sdl.SDL_INIT_JOYSTICK, true).flags);
    try std.testing.expectEqual(@as(sdl.SDL_InitFlags, 0), platformInitFlags(sdl.SDL_INIT_AUDIO | sdl.SDL_INIT_EVENTS | pads, true).dropped);
    const desktop = platformInitFlags(wanted, false);
    try std.testing.expectEqual(wanted, desktop.flags);
    try std.testing.expectEqual(@as(sdl.SDL_InitFlags, 0), desktop.dropped);
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("SDL_INIT_CAMERA, SDL_INIT_SENSOR", initFlagNames(wanted, &buf));
}

test "withSafeOverride scales window points to drawable pixels, clamps, and passes the platform's through" {
    const raw: Metrics = .{ .pixels = .{ 200, 400 }, .window = .{ 100, 200 }, .pixel_density = 2, .display_scale = 2, .safe = .{ 1, 2, 3, 4 } };
    try std.testing.expectEqual(raw, raw.withSafeOverride(null));
    const m = raw.withSafeOverride(SafeOverride.init(null, .{ 0, 10, 5, 20 }));
    try std.testing.expectEqual([4]f32{ 0, 20, 10, 40 }, m.safe);
    try std.testing.expectEqual(raw.screen_dpi, m.screen_dpi);
    try std.testing.expectEqual(raw.pixels, m.pixels);
    // Insets bigger than the window leave the opposite inset what is left, never a negative or overlapping rect.
    const big = raw.withSafeOverride(SafeOverride.init(null, .{ 80, 150, 80, 150 })).safe;
    try std.testing.expectEqual([4]f32{ 160, 300, 40, 100 }, big);
    // A device brings its DPI: 163 per point at 2 pixels per point.
    const phone = raw.withSafeOverride(SafeOverride.init(device_presets.parse("iphone_x"), null));
    try std.testing.expectEqual(@as(?f32, 326), phone.screen_dpi);
    try std.testing.expectApproxEqAbs(@as(f32, 88), phone.safe[1], 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 68), phone.safe[3], 0.1);
}

test "an explicit safe area wins over the device's and the device still brings its gesture insets" {
    try std.testing.expect(SafeOverride.init(null, null) == null);
    const o = SafeOverride.init(device_presets.parse("iphone_x").?, .{ 0, 48, 0, 0 }).?;
    try std.testing.expectEqual(SafeOverride.Source.safe_area, o.source);
    try std.testing.expectEqual([4]f32{ 0, 48, 0, 0 }, o.insets);
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 34 }, o.gesture);
    var buf: [160]u8 = undefined;
    try std.testing.expectEqualStrings("gk: fake safe area 0,48,0,0 (--gk-device iphone_x, insets from --gk-safe-area)", o.describe(&buf));
    try std.testing.expectEqualStrings("gk: fake safe area 0,47,0,34 (--gk-safe-area)", SafeOverride.init(null, .{ 0, 47, 0, 34 }).?.describe(&buf));
}

test "the fake safe area survives a pushed SAFE_AREA_CHANGED and the live commands set it and resize the window" {
    const Fake = struct {
        var resized: usize = 0;
        var fail = false;
        pub fn event(_: *@This(), _: *Context, payload: Event) !void {
            if (payload == .resized) {
                resized += 1;
                if (fail) return error.GameFailed;
            }
        }
        pub fn tick(_: *@This(), _: *Context, _: f32) !void {}
        pub fn frame(_: *@This(), _: *Context, _: f32) !void {}
    };
    const Rig = AgentRig(Fake);
    var rig: Rig = undefined;
    try rig.init(agent_test_policy);
    defer rig.deinit();
    const ctx = &rig.state.ctx;
    try Rig.C.registerFakeInsets(&rig.state);

    var query: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&query);
    try metricsQuery(ctx, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "\"safe_source\":\"platform\"") != null);

    ctx.safe_override = SafeOverride.init(null, .{ 0, 10, 0, 6 });
    ctx.metrics = try Metrics.fetchWith(rig.window, ctx.safe_override);
    var event: sdl.SDL_Event = .{ .window = .{ .type = sdl.SDL_EVENT_WINDOW_SAFE_AREA_CHANGED, .windowID = sdl.SDL_GetWindowID(rig.window) } };
    Fake.resized = 0;
    try Rig.C.handleEvent(&rig.state, &event, true);
    try std.testing.expectEqual(@as(usize, 1), Fake.resized);
    try std.testing.expectEqual([4]f32{ 0, 10, 0, 6 }, ctx.metrics.safe);

    if (comptime !agent.control.enabled or is_mobile) return;
    const set_safe = ctx.agent.findCommand("safe_area").?;
    try std.testing.expectError(error.InvalidInsets, set_safe.run(set_safe.userdata, "1,2,3"));
    try std.testing.expectError(error.InvalidInsets, set_safe.run(set_safe.userdata, "0,-1,0,0"));
    Fake.resized = 0;
    try set_safe.run(set_safe.userdata, " 0,12,0,8\n");
    // The command only queues `.resized`; a failing game handler fails the frame, not the command.
    try std.testing.expectEqual(@as(usize, 0), Fake.resized);
    Fake.fail = true;
    try std.testing.expectError(error.GameFailed, Rig.C.deliverPendingResize(&rig.state));
    Fake.fail = false;
    try std.testing.expectEqual(@as(usize, 1), Fake.resized);
    try Rig.C.deliverPendingResize(&rig.state);
    try std.testing.expectEqual(@as(usize, 1), Fake.resized);
    const sy = ctx.metrics.pixels[1] / ctx.metrics.window[1];
    try std.testing.expectEqual([4]f32{ 0, 12 * sy, 0, 8 * sy }, ctx.metrics.safe);

    const set_device = ctx.agent.findCommand("device").?;
    try std.testing.expectError(error.UnknownDevice, set_device.run(set_device.userdata, "nokia"));
    try set_device.run(set_device.userdata, "iphone_x:landscape");
    try std.testing.expectEqual([2]f32{ 812, 375 }, ctx.metrics.window);
    try std.testing.expectEqual(SafeOverride.Source.device, ctx.safe_override.?.source);
    const sx = ctx.metrics.pixels[0] / ctx.metrics.window[0];
    try std.testing.expectApproxEqAbs(44 * sx, ctx.metrics.safe[0], 0.1);
    // The device's gesture insets are readable on the context, and a later safe_area keeps them.
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 21 }, ctx.safe_override.?.gesture);
    try set_safe.run(set_safe.userdata, "0,0,0,0");
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 21 }, ctx.safe_override.?.gesture);
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 0 }, ctx.metrics.safe);

    w = .fixed(&query);
    try metricsQuery(ctx, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "\"safe_source\":\"safe_area\",\"device\":\"iphone_x:landscape\",\"gesture\":[0,0,0,21],\"device_window\":[812,375]}") != null);

    // `off` and `none` return to the platform's safe area, whichever command says it.
    try set_safe.run(set_safe.userdata, "off");
    try std.testing.expect(ctx.safe_override == null);
    try set_device.run(set_device.userdata, "iphone_x");
    try set_device.run(set_device.userdata, "none");
    try std.testing.expect(ctx.safe_override == null);
    try std.testing.expectEqual(@as(?f32, null), ctx.metrics.screen_dpi);

    // A window that keeps its size: the command fails, and the override and `.resized` still apply.
    _ = sdl.SDL_SetWindowMaximumSize(rig.window, 500, 500);
    try std.testing.expectError(error.WindowNotResized, set_device.run(set_device.userdata, "iphone_x:landscape"));
    try std.testing.expect(ctx.safe_override != null);
    try std.testing.expect(rig.state.resize_pending);
}
