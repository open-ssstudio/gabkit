//! Gamepads for a game and for the UI (docs/host.md "Gamepads").
//!
//! `Pads` reads SDL's gamepad events from `Event.sdl` and turns them into a small set of events a game can use as they are:
//! a pad connects and gets a stable slot, buttons go down and up, the sticks come with a dead zone, and the triggers read
//! 0 to 1. `Navigator` turns pad and keyboard input into the six actions of `gk_ui_controls.Controls.nav` (up, down, left,
//! right, activate, back), with repeat for a held direction.
//!
//! ```zig
//! // Config: .init_flags = sdl.SDL_INIT_GAMEPAD
//! pub fn event(game: *Game, _: *host.app.Context, ev: host.app.Event) !void {
//!     switch (ev) {
//!         .sdl => |raw| {
//!             var pad_event = game.pads.feed(raw);
//!             while (pad_event) |p| : (pad_event = game.pads.poll()) {
//!                 game.onPad(p);                                    // the game's own use of the pad
//!                 if (game.nav.pad(p)) |s| _ = try s.apply(&game.controls);
//!             }
//!             if (game.nav.key(raw)) |s| _ = try s.apply(&game.controls);
//!         },
//!         .back => if (game.nav.systemBack()) game.goBack(),
//!         else => {},
//!     }
//! }
//! pub fn frame(game: *Game, ctx: *host.app.Context, _: f32) !void {
//!     if (game.nav.update(ctx.frame_dt)) |s| _ = try s.apply(&game.controls);
//! }
//! ```
//!
//! On a rewind or a restore call `Pads.reset` and `Navigator.reset` (docs/host.md "Gamepads").
//!
//! Nothing here allocates. `Pads` opens the gamepads it sees (`SDL_OpenGamepad`, counted by SDL, so a game that opens a pad
//! itself is not disturbed) and closes them when they go away.
const std = @import("std");
const sdl = @import("sdl");
const input = @import("gk_ui_policy").input;

/// The most pads at once. A fifth pad is ignored.
pub const max_pads = 4;

/// The `which` of the pad that scripts and live control inject (`pad` steps, `gk-ctl pad`). SDL counts joystick ids up from
/// 1, so a real pad never has it. `Pads` does not open it.
pub const agent_id: sdl.SDL_JoystickID = std.math.maxInt(sdl.SDL_JoystickID);

/// A gamepad button by its position, not its label: `south` is Xbox A, PlayStation cross and Switch B. Use
/// `SDL_GetGamepadButtonLabel` for the picture on a prompt.
pub const Button = enum(u8) {
    south,
    east,
    west,
    north,
    back,
    guide,
    start,
    left_stick,
    right_stick,
    left_shoulder,
    right_shoulder,
    dpad_up,
    dpad_down,
    dpad_left,
    dpad_right,

    fn fromSdl(raw: u8) ?Button {
        return std.enums.fromInt(Button, raw);
    }
};

/// A gamepad axis, as SDL names them. Scripts and live control set axes by it.
pub const Axis = enum(u8) { left_x, left_y, right_x, right_y, left_trigger, right_trigger };

comptime {
    // The enums are SDL's numbering for the buttons and axes this module reads.
    std.debug.assert(@intFromEnum(Button.south) == sdl.SDL_GAMEPAD_BUTTON_SOUTH and @intFromEnum(Button.dpad_right) == sdl.SDL_GAMEPAD_BUTTON_DPAD_RIGHT);
    std.debug.assert(@intFromEnum(Button.start) == sdl.SDL_GAMEPAD_BUTTON_START and @intFromEnum(Button.dpad_up) == sdl.SDL_GAMEPAD_BUTTON_DPAD_UP);
    std.debug.assert(@intFromEnum(Axis.left_x) == sdl.SDL_GAMEPAD_AXIS_LEFTX and @intFromEnum(Axis.right_trigger) == sdl.SDL_GAMEPAD_AXIS_RIGHT_TRIGGER);
}

/// Which of the two sticks an `Event.stick` or `Pads.stick` is about.
pub const Stick = enum { left, right };
/// Which of the two analogue triggers an `Event.trigger` or `Pads.trigger` is about.
pub const Trigger = enum { left, right };

/// What `Pads.feed` reports. `pad` is the slot, 0 to `max_pads - 1`.
pub const Event = union(enum) {
    /// A pad plugged in (or was there at start). It keeps its slot while it stays plugged in. A pad of the same model (SDL's
    /// GUID names a model, not a device) that comes back while its old slot is free gets that slot, else the lowest free one.
    connected: u8,
    /// A pad went away. Every button it held is up and its sticks and triggers are 0 from now on.
    disconnected: u8,
    /// A button went down (`down` is true) or came back up. A button that is already in that state sends nothing.
    button: struct { pad: u8, button: Button, down: bool },
    /// A stick moved. `x` and `y` are -1 to 1 after the dead zone, with the length limited to 1; `y` grows downward, like the
    /// screen. Sent only when the value changed, so a stick resting inside its dead zone sends nothing.
    stick: struct { pad: u8, stick: Stick, x: f32, y: f32 },
    /// A trigger moved: 0 (released) to 1 (fully pressed) after the dead zone.
    trigger: struct { pad: u8, trigger: Trigger, value: f32 },
};

/// How `Pads` reads the sticks and triggers.
pub const Config = struct {
    /// Radial dead zone of the sticks, as a fraction of full travel. The values past it are scaled to start at 0, so a stick
    /// leaves the dead zone smoothly. 0.25 is about SDL's and XInput's own advice (7849 to 8689 of 32767).
    stick_dead_zone: f32 = 0.25,
    /// Dead zone of the triggers, as a fraction of full travel. Past it the value is scaled to start at 0.
    trigger_dead_zone: f32 = 0.1,
    /// `feed` opens each pad it sees. Off for a game that opens its pads itself (it still gets the events through `feed`), and
    /// for tests.
    open: bool = true,
};

/// The state of every pad, fed from the game's `Event.sdl`.
pub const Pads = struct {
    /// The settings given to `init`.
    cfg: Config = .{},
    /// One entry per pad slot. Read it through `connected`, `isDown`, `stick` and `trigger`.
    slots: [max_pads]Slot = @splat(.{}),
    /// A pad came while every slot was taken, or may have: `poll` looks for it after a pad goes.
    rescan: bool = false,

    const Slot = struct {
        /// SDL's instance id while connected.
        id: sdl.SDL_JoystickID = 0,
        connected: bool = false,
        handle: ?*sdl.SDL_Gamepad = null,
        /// Kept after the pad goes, so a pad of the same model gets the slot back (a GUID names a model, not a device).
        guid: [16]u8 = @splat(0),
        name: [48]u8 = @splat(0),
        name_len: u8 = 0,
        buttons: u16 = 0,
        raw: [6]i16 = @splat(0),
        stick: [2][2]f32 = @splat(.{ 0, 0 }),
        trigger: [2]f32 = @splat(0),
    };

    /// Pads with no pad plugged in yet. The pads already plugged in at start arrive as `SDL_EVENT_GAMEPAD_ADDED` events through
    /// `feed`, like any later one.
    pub fn init(cfg: Config) Pads {
        return .{ .cfg = cfg };
    }

    /// Closes the pads `feed` opened.
    pub fn deinit(p: *Pads) void {
        for (&p.slots) |*slot| {
            if (slot.handle) |handle| sdl.SDL_CloseGamepad(handle);
            slot.* = .{};
        }
    }

    /// Reads one SDL event; returns what changed, or null for an event that is not a pad's, or that changed nothing (a stick
    /// inside its dead zone, a repeated button state, an unknown button).
    pub fn feed(p: *Pads, raw: *const sdl.SDL_Event) ?Event {
        switch (raw.type) {
            sdl.SDL_EVENT_GAMEPAD_ADDED => return p.add(raw.gdevice.which),
            sdl.SDL_EVENT_GAMEPAD_REMOVED => return p.remove(raw.gdevice.which),
            sdl.SDL_EVENT_GAMEPAD_BUTTON_DOWN, sdl.SDL_EVENT_GAMEPAD_BUTTON_UP => {
                const i = p.find(raw.gbutton.which) orelse return null;
                const button = Button.fromSdl(raw.gbutton.button) orelse return null;
                const bit = @as(u16, 1) << @intCast(@intFromEnum(button));
                const down = raw.type == sdl.SDL_EVENT_GAMEPAD_BUTTON_DOWN;
                const slot = &p.slots[i];
                if ((slot.buttons & bit != 0) == down) return null;
                slot.buttons ^= bit;
                return .{ .button = .{ .pad = i, .button = button, .down = down } };
            },
            sdl.SDL_EVENT_GAMEPAD_AXIS_MOTION => {
                const i = p.find(raw.gaxis.which) orelse return null;
                const axis = std.enums.fromInt(Axis, raw.gaxis.axis) orelse return null;
                const slot = &p.slots[i];
                slot.raw[@intFromEnum(axis)] = raw.gaxis.value;
                switch (axis) {
                    .left_x, .left_y, .right_x, .right_y => {
                        const which: u1 = if (axis == .left_x or axis == .left_y) 0 else 1;
                        const out = stickValue(slot.raw[@as(usize, which) * 2], slot.raw[@as(usize, which) * 2 + 1], p.cfg.stick_dead_zone);
                        if (std.mem.eql(f32, &out, &slot.stick[which])) return null;
                        slot.stick[which] = out;
                        return .{ .stick = .{ .pad = i, .stick = @enumFromInt(which), .x = out[0], .y = out[1] } };
                    },
                    .left_trigger, .right_trigger => {
                        const which: u1 = if (axis == .left_trigger) 0 else 1;
                        const value = triggerValue(raw.gaxis.value, p.cfg.trigger_dead_zone);
                        if (value == slot.trigger[which]) return null;
                        slot.trigger[which] = value;
                        return .{ .trigger = .{ .pad = i, .trigger = @enumFromInt(which), .value = value } };
                    },
                }
            },
            else => return null,
        }
    }

    fn find(p: *const Pads, id: sdl.SDL_JoystickID) ?u8 {
        for (p.slots, 0..) |slot, i| if (slot.connected and slot.id == id) return @intCast(i);
        return null;
    }

    fn add(p: *Pads, id: sdl.SDL_JoystickID) ?Event {
        if (p.find(id) != null) return null;
        const guid: [16]u8 = if (id == agent_id) @splat(0xAA) else sdl.SDL_GetJoystickGUIDForID(id).data;
        // The slot this pad had before, else the first free one.
        var pick: ?u8 = null;
        for (p.slots, 0..) |slot, i| if (!slot.connected and std.mem.eql(u8, &slot.guid, &guid)) {
            pick = @intCast(i);
            break;
        };
        if (pick == null) for (p.slots, 0..) |slot, i| if (!slot.connected) {
            pick = @intCast(i);
            break;
        };
        const i = pick orelse {
            p.rescan = true;
            return null;
        };
        const slot = &p.slots[i];
        slot.* = .{ .id = id, .connected = true, .guid = guid };
        const sdl_name: [*c]const u8 = if (id == agent_id) null else sdl.SDL_GetGamepadNameForID(id);
        const device_name: []const u8 = if (id == agent_id) "Agent pad" else if (sdl_name != null) std.mem.span(sdl_name) else "";
        slot.name_len = @intCast(@min(device_name.len, slot.name.len));
        @memcpy(slot.name[0..slot.name_len], device_name[0..slot.name_len]);
        if (p.cfg.open and id != agent_id) slot.handle = sdl.SDL_OpenGamepad(id);
        return .{ .connected = i };
    }

    fn remove(p: *Pads, id: sdl.SDL_JoystickID) ?Event {
        const i = p.find(id) orelse return null;
        const slot = &p.slots[i];
        if (slot.handle) |handle| sdl.SDL_CloseGamepad(handle);
        slot.handle = null;
        slot.connected = false;
        slot.buttons = 0;
        slot.raw = @splat(0);
        slot.stick = @splat(.{ 0, 0 });
        slot.trigger = @splat(0);
        return .{ .disconnected = i };
    }

    /// A pad that came while every slot was taken gets the slot a pad left. Call it after `feed` returned `.disconnected`,
    /// until it returns null; each result is a `.connected` event. Costs one flag test when nothing waits.
    pub fn poll(p: *Pads) ?Event {
        if (!p.rescan) return null;
        var n: c_int = 0;
        const ids = sdl.SDL_GetGamepads(&n) orelse {
            p.rescan = false;
            return null;
        };
        defer sdl.SDL_free(ids);
        for (ids[0..@intCast(n)]) |id| {
            if (p.find(id) != null) continue;
            if (p.add(id)) |ev| return ev;
            return null; // no free slot: `add` set `rescan` again
        }
        p.rescan = false;
        return null;
    }

    /// Forgets what the pads hold: every button up, sticks and triggers at 0, and the pads stay plugged in. A game calls it
    /// (and `Navigator.reset`) when it rewinds or restores a state, so a release that never comes cannot leave a button held.
    pub fn reset(p: *Pads) void {
        for (&p.slots) |*slot| {
            slot.buttons = 0;
            slot.raw = @splat(0);
            slot.stick = @splat(.{ 0, 0 });
            slot.trigger = @splat(0);
        }
    }

    /// The pads plugged in.
    pub fn count(p: *const Pads) u8 {
        var n: u8 = 0;
        for (p.slots) |slot| n += @intFromBool(slot.connected);
        return n;
    }

    /// Whether a pad is plugged in at this slot. False for a slot past `max_pads`.
    pub fn connected(p: *const Pads, pad: u8) bool {
        return pad < max_pads and p.slots[pad].connected;
    }

    /// SDL's name for the pad, empty when it is not plugged in.
    pub fn name(p: *const Pads, pad: u8) []const u8 {
        if (!p.connected(pad)) return "";
        return p.slots[pad].name[0..p.slots[pad].name_len];
    }

    /// Whether the button is held on the pad at this slot. False for a pad that is not plugged in.
    pub fn isDown(p: *const Pads, pad: u8, button: Button) bool {
        return pad < max_pads and p.slots[pad].buttons & (@as(u16, 1) << @intCast(@intFromEnum(button))) != 0;
    }

    /// The stick after the dead zone, as in `Event.stick`; `.{ 0, 0 }` for a pad that is not plugged in.
    pub fn stick(p: *const Pads, pad: u8, which: Stick) [2]f32 {
        return if (pad < max_pads) p.slots[pad].stick[@intFromEnum(which)] else .{ 0, 0 };
    }

    /// The trigger after the dead zone, 0 to 1 as in `Event.trigger`. 0 for a pad that is not plugged in.
    pub fn trigger(p: *const Pads, pad: u8, which: Trigger) f32 {
        return if (pad < max_pads) p.slots[pad].trigger[@intFromEnum(which)] else 0;
    }
};

fn unit(raw: i16) f32 {
    return std.math.clamp(@as(f32, @floatFromInt(raw)) / 32767, -1, 1);
}

/// A stick pair with a radial dead zone: inside it 0, outside it the length runs from 0 at the edge of the zone to 1 at full
/// travel, with the direction kept.
fn stickValue(x_raw: i16, y_raw: i16, dead: f32) [2]f32 {
    const x = unit(x_raw);
    const y = unit(y_raw);
    const length = @sqrt(x * x + y * y);
    if (length <= dead) return .{ 0, 0 };
    const k = @min(1, (length - dead) / (1 - dead)) / length;
    return .{ x * k, y * k };
}

fn triggerValue(raw: i16, dead: f32) f32 {
    const v = std.math.clamp(unit(raw), 0, 1);
    return if (v <= dead) 0 else (v - dead) / (1 - dead);
}

/// What the UI is asked to do; `gk_ui_controls.Controls.nav` takes it.
pub const Nav = input.Nav;

/// One press or release of a `Nav` action. Directions repeat while held; `activate` has a release (`Controls.navUp`), the
/// others have none.
pub const Step = struct {
    /// The action: a direction, `activate` or `back`.
    nav: Nav,
    /// True for a press (or a repeat of a held direction), false for the release of `activate`.
    down: bool = true,
    /// The step came from the keyboard (arrow keys, Enter, Space, Escape): a focused text input keeps those.
    from_key: bool = false,

    /// Gives the step to a `gk_ui_controls.Controls`: `nav`, `navKey` for a key, or `navUp` for a release. Returns whether
    /// the UI used it.
    pub fn apply(s: Step, controls: anytype) !bool {
        if (!s.down) return controls.navUp(s.nav);
        return if (s.from_key) controls.navKey(s.nav) else controls.nav(s.nav);
    }
};

/// How `Navigator` reads the left stick, how a held direction repeats and which button confirms.
pub const NavConfig = struct {
    /// How far the left stick must be pushed (after the dead zone) to count as a direction, and how far back it must come to
    /// stop: the gap keeps a stick on the edge from flickering.
    stick_press: f32 = 0.6,
    /// How far back the stick must come before its direction is released. Smaller than `stick_press`.
    stick_release: f32 = 0.35,
    /// A held stick direction stays while its axis is at least this fraction of the other axis, so a diagonal does not
    /// flip between two directions. Changing direction takes `stick_press` again.
    stick_keep: f32 = 0.7,
    /// Seconds a held direction waits before it repeats, and between repeats.
    repeat_delay: f32 = 0.4,
    /// Seconds between two repeats once a held direction has started repeating.
    repeat_interval: f32 = 0.1,
    /// East confirms and south goes back, the Nintendo layout. Off, south confirms (Xbox, PlayStation outside Japan, Steam Deck).
    swap_confirm: bool = false,
};

/// Turns pad events and key events into `Step`s for `Controls.nav`: the d-pad and the left stick (one direction at a time,
/// the dominant axis) and the arrow keys move, south or Enter or Space activates, east or Escape goes back. A held
/// direction repeats through `update`. Each pad's held directions are its own, so two pads do not release each other.
pub const Navigator = struct {
    cfg: NavConfig = .{},
    /// Held directions per pad slot and source, one bit per `Nav` direction (up, down, left, right).
    pad_dirs: [max_pads]u4 = @splat(0),
    /// Held directions of each pad's left stick, as in `pad_dirs`.
    stick_dirs: [max_pads]u4 = @splat(0),
    /// Held arrow keys, as in `pad_dirs`.
    key_dirs: u4 = 0,
    /// Who holds `activate`: bit `slot` for a pad's confirm button, bit `max_pads` for the keyboard. The release goes out
    /// when the last one lets go.
    activate_held: u8 = 0,
    /// The direction that repeats: the latest pressed that is still held, and whether a key holds it.
    active: ?Nav = null,
    /// The repeating direction is held by a key, so its steps are marked `from_key`.
    active_key: bool = false,
    /// Seconds until the next repeat of `active`.
    wait: f32 = 0,
    /// Navigator time in nanoseconds: the sum of the `dt` given to `update`, so it follows the game's own frame or tick time
    /// (fixed under a replay) and never the wall clock. Tests set it directly.
    now_ns: u64 = 0,
    /// When the last back came (`now_ns`) and from which source: a back from the other source within `back_window_ns` is
    /// the same press, and it is used up once it has dropped one.
    back_at: ?u64 = null,
    /// The last back came from a pad's cancel button, not from `systemBack`.
    back_from_pad: bool = false,

    const back_window_ns: u64 = 150_000_000;
    // `activate_held` bits after the pads' own: Enter and Space are separate holders.
    const enter_bit: u8 = 1 << max_pads;
    const space_bit: u8 = 1 << (max_pads + 1);

    /// A back of the other source is near: it is the same press, so this one is dropped and the window is used up.
    fn duplicate(n: *Navigator, from_pad: bool) bool {
        const at = n.back_at orelse return false;
        if (n.back_from_pad != from_pad or n.now_ns -% at >= back_window_ns) return false;
        n.back_at = null;
        return true;
    }

    /// A navigator with nothing held.
    pub fn init(cfg: NavConfig) Navigator {
        return .{ .cfg = cfg };
    }

    /// Drops everything held, for a focus loss, a restore or a rewind. Returns the release of `activate` when one was
    /// held, which the game gives to the UI (`Step.apply`) so a hold button does not stay down.
    pub fn reset(n: *Navigator) ?Step {
        const held = n.activate_held != 0;
        n.* = .{ .cfg = n.cfg, .now_ns = n.now_ns };
        return if (held) .{ .nav = .activate, .down = false } else null;
    }

    /// An event of `Pads.feed`.
    pub fn pad(n: *Navigator, ev: Event) ?Step {
        switch (ev) {
            .button => |b| {
                const confirm_button: Button = if (n.cfg.swap_confirm) .east else .south;
                const cancel_button: Button = if (n.cfg.swap_confirm) .south else .east;
                if (b.button == confirm_button) return n.confirm(@as(u8, 1) << @intCast(b.pad), b.down, false);
                if (b.button == cancel_button) {
                    if (!b.down or n.duplicate(false)) return null;
                    n.back_at = n.now_ns;
                    n.back_from_pad = true;
                    return .{ .nav = .back };
                }
                const dir: Nav = switch (b.button) {
                    .dpad_up => .up,
                    .dpad_down => .down,
                    .dpad_left => .left,
                    .dpad_right => .right,
                    else => return null,
                };
                return n.hold(&n.pad_dirs[b.pad], dir, b.down, false);
            },
            .stick => |s| {
                if (s.stick != .left) return null;
                const mask = &n.stick_dirs[s.pad];
                const held: ?Nav = for ([_]Nav{ .up, .down, .left, .right }) |d| {
                    if (mask.* & bit(d) != 0) break d;
                } else null;
                const want = n.stickWant(held, s.x, s.y);
                if (want == held) return null;
                var out: ?Step = null;
                if (held) |d| out = n.hold(mask, d, false, false);
                if (want) |d| out = n.hold(mask, d, true, false) orelse out;
                return out;
            },
            .disconnected => |slot| {
                n.pad_dirs[slot] = 0;
                n.stick_dirs[slot] = 0;
                n.reselect();
                return n.confirm(@as(u8, 1) << @intCast(slot), false, false);
            },
            .connected, .trigger => return null,
        }
    }

    /// The direction a stick means: the one it holds while it stays past the release level and its axis keeps within
    /// `stick_keep` of the other, else the dominant axis once past the press level.
    fn stickWant(n: *const Navigator, held: ?Nav, x: f32, y: f32) ?Nav {
        const length = @sqrt(x * x + y * y);
        if (held) |h| {
            const horizontal = h == .left or h == .right;
            const own = if (horizontal) x else y;
            const other = if (horizontal) y else x;
            const negative = h == .left or h == .up;
            if (length >= n.cfg.stick_release and (own < 0) == negative and @abs(own) >= n.cfg.stick_keep * @abs(other)) return h;
        }
        if (length < n.cfg.stick_press) return null;
        return if (@abs(x) > @abs(y)) (if (x < 0) Nav.left else Nav.right) else (if (y < 0) Nav.up else Nav.down);
    }

    /// A raw SDL key event: the arrow keys, Enter and Space, Escape. The OS repeat is ignored, `update` repeats. Alt+Enter
    /// (the window manager's full screen) is not a confirm.
    pub fn key(n: *Navigator, raw: *const sdl.SDL_Event) ?Step {
        const down = switch (raw.type) {
            sdl.SDL_EVENT_KEY_DOWN => true,
            sdl.SDL_EVENT_KEY_UP => false,
            else => return null,
        };
        if (raw.key.repeat) return null;
        return switch (raw.key.key) {
            sdl.SDLK_UP => n.hold(&n.key_dirs, .up, down, true),
            sdl.SDLK_DOWN => n.hold(&n.key_dirs, .down, down, true),
            sdl.SDLK_LEFT => n.hold(&n.key_dirs, .left, down, true),
            sdl.SDLK_RIGHT => n.hold(&n.key_dirs, .right, down, true),
            sdl.SDLK_RETURN, sdl.SDLK_KP_ENTER => if (down and raw.key.mod & sdl.SDL_KMOD_ALT != 0) null else n.confirm(enter_bit, down, true),
            sdl.SDLK_SPACE => n.confirm(space_bit, down, true),
            sdl.SDLK_ESCAPE => if (down) .{ .nav = .back, .from_key = true } else null,
            else => null,
        };
    }

    /// The game's `Event.back` (the Android Back key or gesture). Some pads send that key for their cancel button as well as
    /// the button event, so one press would go back twice. Call this for `Event.back` and go back only when it returns
    /// true: it is false when the pad's cancel (`pad`'s `.back` step) just did it. The other order is covered too: a pad
    /// cancel that follows a system back within 0.15 s gives no step. The window is measured in the `dt` given to `update`,
    /// so a replay at another speed decides the same way; without `update` it never ends, and a duplicate drops one back at
    /// most (any direction or confirm press also ends it).
    pub fn systemBack(n: *Navigator) bool {
        if (n.duplicate(true)) return false;
        n.back_at = n.now_ns;
        n.back_from_pad = false;
        return true;
    }

    /// Call once per frame with the frame's seconds: returns a repeat of the held direction when one is due.
    pub fn update(n: *Navigator, dt: f32) ?Step {
        n.now_ns +%= @intFromFloat(@max(dt, 0) * 1e9);
        const dir = n.active orelse return null;
        n.wait -= dt;
        if (n.wait > 0) return null;
        n.wait = n.cfg.repeat_interval;
        return .{ .nav = dir, .from_key = n.active_key };
    }

    fn bit(d: Nav) u4 {
        return @as(u4, 1) << @intCast(@intFromEnum(d));
    }

    /// `activate` goes down or up for one source. The press goes out when nobody held it, the release when the last holder
    /// lets go (and never for a source that was not holding it).
    fn confirm(n: *Navigator, source: u8, down: bool, from_key: bool) ?Step {
        const was = n.activate_held;
        if (down) n.activate_held |= source else n.activate_held &= ~source;
        if (down) n.back_at = null;
        if (down and was == 0) return .{ .nav = .activate, .from_key = from_key };
        if (!down and was != 0 and n.activate_held == 0) return .{ .nav = .activate, .down = false, .from_key = from_key };
        return null;
    }

    /// A direction of one source goes down or up; a press starts the repeat.
    fn hold(n: *Navigator, mask: *u4, d: Nav, down: bool, from_key: bool) ?Step {
        const was = n.allDirs();
        if (down) mask.* |= bit(d) else mask.* &= ~bit(d);
        if (!down) {
            n.reselect();
            return null;
        }
        n.back_at = null;
        if (was & bit(d) != 0) return null;
        n.active = d;
        n.active_key = from_key;
        n.wait = n.cfg.repeat_delay;
        return .{ .nav = d, .from_key = from_key };
    }

    fn allDirs(n: *const Navigator) u4 {
        var all = n.key_dirs;
        for (n.pad_dirs, n.stick_dirs) |a, b| all |= a | b;
        return all;
    }

    /// After a release or a disconnect: the repeat stays with the active direction while something still holds it. Else it
    /// passes to another held direction, which waits the whole delay again, or stops.
    fn reselect(n: *Navigator) void {
        const all = n.allDirs();
        if (n.active) |d| if (all & bit(d) != 0) return;
        n.active = for ([_]Nav{ .up, .down, .left, .right }) |d| {
            if (all & bit(d) != 0) break d;
        } else null;
        if (n.active) |d| n.active_key = n.key_dirs & bit(d) != 0;
        n.wait = n.cfg.repeat_delay;
    }
};

// ---- tests -------------------------------------------------------------------------------------------------

const testing = std.testing;

fn padEvent(kind: u32, which: sdl.SDL_JoystickID) sdl.SDL_Event {
    return .{ .gdevice = .{ .type = kind, .which = which } };
}

fn buttonEvent(which: sdl.SDL_JoystickID, button: Button, down: bool) sdl.SDL_Event {
    return .{ .gbutton = .{
        .type = if (down) sdl.SDL_EVENT_GAMEPAD_BUTTON_DOWN else sdl.SDL_EVENT_GAMEPAD_BUTTON_UP,
        .which = which,
        .button = @intFromEnum(button),
        .down = down,
    } };
}

fn axisEvent(which: sdl.SDL_JoystickID, axis: Axis, value: i16) sdl.SDL_Event {
    return .{ .gaxis = .{ .type = sdl.SDL_EVENT_GAMEPAD_AXIS_MOTION, .which = which, .axis = @intFromEnum(axis), .value = value } };
}

fn keyEvent(code: sdl.SDL_Keycode, down: bool, repeat: bool) sdl.SDL_Event {
    return .{ .key = .{ .type = if (down) sdl.SDL_EVENT_KEY_DOWN else sdl.SDL_EVENT_KEY_UP, .key = code, .down = down, .repeat = repeat } };
}

fn feed(p: *Pads, e: sdl.SDL_Event) ?Event {
    return p.feed(&e);
}

test "pads: a pad gets a slot, keeps it while plugged in and gets it back when it returns" {
    var p: Pads = .init(.{ .open = false });
    try testing.expectEqual(@as(u8, 0), feed(&p, padEvent(sdl.SDL_EVENT_GAMEPAD_ADDED, agent_id)).?.connected);
    try testing.expectEqual(@as(?Event, null), feed(&p, padEvent(sdl.SDL_EVENT_GAMEPAD_ADDED, agent_id)));
    try testing.expectEqualStrings("Agent pad", p.name(0));
    try testing.expectEqual(@as(u8, 1), p.count());
    try testing.expectEqual(@as(u8, 0), feed(&p, padEvent(sdl.SDL_EVENT_GAMEPAD_REMOVED, agent_id)).?.disconnected);
    try testing.expectEqual(@as(u8, 0), p.count());
    try testing.expectEqualStrings("", p.name(0));
    try testing.expectEqual(@as(?Event, null), feed(&p, buttonEvent(agent_id, .south, true)));
}

test "pads: buttons report changes only and clear when the pad goes" {
    var p: Pads = .init(.{ .open = false });
    _ = feed(&p, padEvent(sdl.SDL_EVENT_GAMEPAD_ADDED, agent_id));
    const down = feed(&p, buttonEvent(agent_id, .east, true)).?.button;
    try testing.expectEqual(Button.east, down.button);
    try testing.expect(down.down);
    try testing.expect(p.isDown(0, .east));
    try testing.expectEqual(@as(?Event, null), feed(&p, buttonEvent(agent_id, .east, true)));
    _ = feed(&p, padEvent(sdl.SDL_EVENT_GAMEPAD_REMOVED, agent_id));
    try testing.expect(!p.isDown(0, .east));
}

test "pads: a stick has a radial dead zone that scales from 0 and a trigger reads 0 to 1" {
    var p: Pads = .init(.{ .open = false });
    _ = feed(&p, padEvent(sdl.SDL_EVENT_GAMEPAD_ADDED, agent_id));
    // Both axes inside the zone: nothing to report, even for a push that would pass it on one axis alone.
    try testing.expectEqual(@as(?Event, null), feed(&p, axisEvent(agent_id, .left_x, 5000)));
    try testing.expectEqual(@as(?Event, null), feed(&p, axisEvent(agent_id, .left_y, 5000)));
    const full = feed(&p, axisEvent(agent_id, .left_x, 32767)).?.stick;
    try testing.expectEqual(Stick.left, full.stick);
    try testing.expect(@abs(@sqrt(full.x * full.x + full.y * full.y) - 1) < 1e-4);
    try testing.expect(full.x > 0.9 and full.y > 0 and full.y < full.x);
    const half = feed(&p, axisEvent(agent_id, .left_y, 0)).?.stick;
    try testing.expect(half.y == 0 and half.x == 1);
    try testing.expectEqual(@as(?Event, null), feed(&p, axisEvent(agent_id, .left_y, 0)));
    // The same stick value from a different raw pair still reports once, and the right stick is its own.
    try testing.expectEqual(Stick.right, feed(&p, axisEvent(agent_id, .right_y, -32768)).?.stick.stick);
    try testing.expectEqual(@as(f32, -1), p.stick(0, .right)[1]);
    try testing.expectEqual(@as(?Event, null), feed(&p, axisEvent(agent_id, .left_trigger, 1000)));
    const t = feed(&p, axisEvent(agent_id, .right_trigger, 32767)).?.trigger;
    try testing.expectEqual(Trigger.right, t.trigger);
    try testing.expectEqual(@as(f32, 1), t.value);
    const part = feed(&p, axisEvent(agent_id, .right_trigger, 16384)).?.trigger.value;
    try testing.expect(part > 0.4 and part < 0.5);
}

test "navigator: the d-pad, south and east, and the left stick give the UI actions" {
    var n: Navigator = .{};
    var p: Pads = .init(.{ .open = false });
    _ = feed(&p, padEvent(sdl.SDL_EVENT_GAMEPAD_ADDED, agent_id));
    const press = n.pad(feed(&p, buttonEvent(agent_id, .dpad_down, true)).?).?;
    try testing.expectEqual(Nav.down, press.nav);
    try testing.expect(press.down);
    try testing.expectEqual(@as(?Step, null), n.pad(feed(&p, buttonEvent(agent_id, .dpad_down, false)).?));
    try testing.expectEqual(@as(?Nav, null), n.active);
    const a = n.pad(feed(&p, buttonEvent(agent_id, .south, true)).?).?;
    try testing.expect(a.nav == .activate and a.down);
    const a_up = n.pad(feed(&p, buttonEvent(agent_id, .south, false)).?).?;
    try testing.expect(a_up.nav == .activate and !a_up.down);
    try testing.expectEqual(Nav.back, n.pad(feed(&p, buttonEvent(agent_id, .east, true)).?).?.nav);
    try testing.expectEqual(@as(?Step, null), n.pad(feed(&p, buttonEvent(agent_id, .east, false)).?));
    // The stick: a push past the press level is a direction (the larger axis), it holds down to the release level, then ends.
    try testing.expectEqual(@as(?Step, null), n.pad(feed(&p, axisEvent(agent_id, .left_x, 16000)).?));
    try testing.expectEqual(Nav.right, n.pad(feed(&p, axisEvent(agent_id, .left_x, 32767)).?).?.nav);
    try testing.expectEqual(@as(?Step, null), n.pad(feed(&p, axisEvent(agent_id, .left_x, 20000)).?));
    try testing.expectEqual(@as(?Nav, .right), n.active);
    try testing.expectEqual(@as(?Step, null), n.pad(feed(&p, axisEvent(agent_id, .left_x, 0)).?));
    try testing.expectEqual(@as(?Nav, null), n.active);
    // Swapped confirm.
    var swapped: Navigator = .init(.{ .swap_confirm = true });
    try testing.expectEqual(Nav.activate, swapped.pad(.{ .button = .{ .pad = 0, .button = .east, .down = true } }).?.nav);
    try testing.expectEqual(Nav.back, swapped.pad(.{ .button = .{ .pad = 0, .button = .south, .down = true } }).?.nav);
}

test "navigator: a held direction repeats after the delay, and the arrow keys and Enter work" {
    var n: Navigator = .{};
    try testing.expectEqual(Nav.left, n.key(&keyEvent(sdl.SDLK_LEFT, true, false)).?.nav);
    try testing.expectEqual(@as(?Step, null), n.key(&keyEvent(sdl.SDLK_LEFT, true, true)));
    try testing.expectEqual(@as(?Step, null), n.update(0.3));
    try testing.expectEqual(Nav.left, n.update(0.15).?.nav);
    try testing.expectEqual(@as(?Step, null), n.update(0.05));
    try testing.expectEqual(Nav.left, n.update(0.06).?.nav);
    // A second direction takes over the repeat and the first one returns when it is let go.
    try testing.expectEqual(Nav.up, n.key(&keyEvent(sdl.SDLK_UP, true, false)).?.nav);
    try testing.expectEqual(@as(?Step, null), n.key(&keyEvent(sdl.SDLK_UP, false, false)));
    try testing.expectEqual(@as(?Nav, .left), n.active);
    try testing.expectEqual(@as(?Step, null), n.key(&keyEvent(sdl.SDLK_LEFT, false, false)));
    try testing.expectEqual(@as(?Step, null), n.update(1));
    const enter = n.key(&keyEvent(sdl.SDLK_RETURN, true, false)).?;
    try testing.expect(enter.nav == .activate and enter.down);
    try testing.expectEqual(Nav.back, n.key(&keyEvent(sdl.SDLK_ESCAPE, true, false)).?.nav);
}

test "navigator: two pads keep their own directions, and a disconnect clears only its pad" {
    var n: Navigator = .{};
    const down0: Event = .{ .button = .{ .pad = 0, .button = .dpad_down, .down = true } };
    const down1: Event = .{ .button = .{ .pad = 1, .button = .dpad_down, .down = true } };
    try testing.expectEqual(Nav.down, n.pad(down0).?.nav);
    // Pad 1 holds the same direction: no second press, and letting pad 0 go does not stop the repeat.
    try testing.expectEqual(@as(?Step, null), n.pad(down1));
    try testing.expectEqual(@as(?Step, null), n.pad(.{ .button = .{ .pad = 0, .button = .dpad_down, .down = false } }));
    try testing.expectEqual(@as(?Nav, .down), n.active);
    // Pad 0 pressing again changes nothing while pad 1 holds it; pad 1 leaving ends it once pad 0 is up too.
    try testing.expectEqual(@as(?Step, null), n.pad(.{ .disconnected = 0 }));
    try testing.expectEqual(@as(?Nav, .down), n.active);
    try testing.expectEqual(@as(?Step, null), n.pad(.{ .disconnected = 1 }));
    try testing.expectEqual(@as(?Nav, null), n.active);
    // A stick of pad 2 and a button of pad 3 are separate sources too.
    try testing.expectEqual(Nav.right, n.pad(.{ .stick = .{ .pad = 2, .stick = .left, .x = 1, .y = 0 } }).?.nav);
    try testing.expectEqual(Nav.up, n.pad(.{ .button = .{ .pad = 3, .button = .dpad_up, .down = true } }).?.nav);
    try testing.expectEqual(@as(?Step, null), n.pad(.{ .disconnected = 3 }));
    try testing.expectEqual(@as(?Nav, .right), n.active);
}

test "navigator: a disconnect, a reset or the last release ends a held activate once" {
    var n: Navigator = .{};
    const south = struct {
        fn at(pad: u8, down: bool) Event {
            return .{ .button = .{ .pad = pad, .button = .south, .down = down } };
        }
    }.at;
    try testing.expect(n.pad(south(0, true)).?.down);
    try testing.expectEqual(@as(?Step, null), n.pad(south(1, true))); // a second holder is not a second press
    try testing.expectEqual(@as(?Step, null), n.pad(south(0, false)));
    const up = n.pad(.{ .disconnected = 1 }).?; // the last holder goes away without a release
    try testing.expect(up.nav == .activate and !up.down);
    try testing.expectEqual(@as(?Step, null), n.pad(.{ .disconnected = 1 }));
    // A release of a button that was never down says nothing.
    try testing.expectEqual(@as(?Step, null), n.pad(south(2, false)));
    // Reset releases what is held, and the keyboard counts as a holder too.
    try testing.expect(n.pad(south(0, true)).?.down);
    try testing.expect(n.reset().?.nav == .activate);
    try testing.expectEqual(@as(?Step, null), n.reset());
    const enter = n.key(&keyEvent(sdl.SDLK_SPACE, true, false)).?;
    try testing.expect(enter.down and enter.from_key);
    try testing.expectEqual(@as(?Step, null), n.pad(south(0, true))); // the key already holds it
    try testing.expectEqual(@as(?Step, null), n.key(&keyEvent(sdl.SDLK_SPACE, false, false)));
    try testing.expect(!n.pad(south(0, false)).?.down);
}

test "navigator: a diagonal stick keeps its direction, and a new one needs the press level again" {
    var n: Navigator = .{};
    const stick = struct {
        fn at(x: f32, y: f32) Event {
            return .{ .stick = .{ .pad = 0, .stick = .left, .x = x, .y = y } };
        }
    }.at;
    try testing.expectEqual(Nav.right, n.pad(stick(0.9, 0.3)).?.nav);
    // Rolling toward the diagonal: the held direction stays while its axis is 0.7 of the other.
    try testing.expectEqual(@as(?Step, null), n.pad(stick(0.7, 0.6)));
    try testing.expectEqual(@as(?Step, null), n.pad(stick(0.65, 0.7)));
    try testing.expectEqual(@as(?Nav, .right), n.active);
    // Past it, below the press level: the direction ends and nothing starts.
    try testing.expectEqual(@as(?Step, null), n.pad(stick(0.3, 0.5)));
    try testing.expectEqual(@as(?Nav, null), n.active);
    // From rest a diagonal picks the larger axis at the press level.
    try testing.expectEqual(Nav.down, n.pad(stick(0.45, 0.5)).?.nav);
    try testing.expectEqual(@as(?Step, null), n.pad(stick(0.7, 0.5)));
    try testing.expectEqual(@as(?Nav, .down), n.active);
    // A stick pushed through the centre to the other side is a new direction.
    try testing.expectEqual(Nav.up, n.pad(stick(0, -0.9)).?.nav);
}

const east_press: Event = .{ .button = .{ .pad = 0, .button = .east, .down = true } };

/// One pad cancel, `frames` frames of `dt`, then a system back, with `delay_ms` of real time spent between them.
fn backAfter(frames: usize, dt: f32, delay_ms: u32) bool {
    var n: Navigator = .{};
    std.debug.assert(n.pad(east_press).?.nav == .back);
    for (0..frames) |_| _ = n.update(dt);
    if (delay_ms != 0) sdl.SDL_Delay(delay_ms);
    return n.systemBack();
}

test "navigator: a pad's cancel and the system Back key of the same press go back once, in either order" {
    var n: Navigator = .{};
    try testing.expectEqual(Nav.back, n.pad(east_press).?.nav);
    _ = n.update(0.02);
    try testing.expect(!n.systemBack());
    _ = n.update(0.2);
    try testing.expect(n.systemBack()); // a later, separate press
    _ = n.update(0.02);
    try testing.expectEqual(@as(?Step, null), n.pad(east_press));
    _ = n.update(0.2);
    try testing.expectEqual(Nav.back, n.pad(east_press).?.nav);
    // Two pad presses are two presses.
    _ = n.update(0.01);
    try testing.expectEqual(Nav.back, n.pad(east_press).?.nav);
}

test "navigator: back de-duplication follows the game's frame time, not the wall clock" {
    // The same events and frames decide the same way however much real time passes between them.
    try testing.expect(!backAfter(2, 1.0 / 60.0, 0));
    try testing.expect(!backAfter(2, 1.0 / 60.0, 200));
    try testing.expect(backAfter(12, 1.0 / 60.0, 0));
    try testing.expect(backAfter(12, 1.0 / 60.0, 20));
}

test "navigator: without update a pad's back drops at most one system back, and a press ends the window" {
    var n: Navigator = .{};
    try testing.expectEqual(Nav.back, n.pad(east_press).?.nav);
    try testing.expect(!n.systemBack());
    try testing.expect(n.systemBack()); // the window was used up
    try testing.expect(n.systemBack());
    try testing.expectEqual(@as(?Step, null), n.pad(east_press)); // the frozen window drops this one, and is used up
    try testing.expectEqual(Nav.back, n.pad(east_press).?.nav);
    _ = n.pad(.{ .button = .{ .pad = 0, .button = .dpad_down, .down = true } });
    try testing.expect(n.systemBack()); // a direction press since: a separate back
}

test "navigator: Enter and Space hold activate separately" {
    var n: Navigator = .{};
    try testing.expect(n.key(&keyEvent(sdl.SDLK_RETURN, true, false)).?.down);
    try testing.expectEqual(@as(?Step, null), n.key(&keyEvent(sdl.SDLK_SPACE, true, false)));
    try testing.expectEqual(@as(?Step, null), n.key(&keyEvent(sdl.SDLK_RETURN, false, false)));
    try testing.expect(!n.key(&keyEvent(sdl.SDLK_SPACE, false, false)).?.down);
}

test "navigator: keys carry their origin, repeat keeps it, and Alt+Enter is not a confirm" {
    var n: Navigator = .{};
    try testing.expect(n.key(&keyEvent(sdl.SDLK_DOWN, true, false)).?.from_key);
    try testing.expect(n.update(0.5).?.from_key);
    _ = n.key(&keyEvent(sdl.SDLK_DOWN, false, false));
    try testing.expect(!n.pad(.{ .button = .{ .pad = 0, .button = .dpad_left, .down = true } }).?.from_key);
    var alt_enter = keyEvent(sdl.SDLK_RETURN, true, false);
    alt_enter.key.mod = sdl.SDL_KMOD_LALT;
    try testing.expectEqual(@as(?Step, null), n.key(&alt_enter));
    try testing.expectEqual(@as(?Step, null), n.key(&keyEvent(sdl.SDLK_RETURN, false, false)));
}

test "pads: reset puts every button, stick and trigger back and keeps the pad plugged in" {
    var p: Pads = .init(.{ .open = false });
    _ = feed(&p, padEvent(sdl.SDL_EVENT_GAMEPAD_ADDED, agent_id));
    _ = feed(&p, buttonEvent(agent_id, .south, true));
    _ = feed(&p, axisEvent(agent_id, .left_x, 32767));
    _ = feed(&p, axisEvent(agent_id, .right_trigger, 32767));
    p.reset();
    try testing.expect(p.connected(0) and !p.isDown(0, .south));
    try testing.expectEqual([2]f32{ 0, 0 }, p.stick(0, .left));
    try testing.expectEqual(@as(f32, 0), p.trigger(0, .right));
    // The release the game never saw is ignored, and the next press counts again.
    try testing.expectEqual(@as(?Event, null), feed(&p, buttonEvent(agent_id, .south, false)));
    try testing.expect(feed(&p, buttonEvent(agent_id, .south, true)).?.button.down);
}

fn attachVirtual(name: [*:0]const u8) sdl.SDL_JoystickID {
    var desc = std.mem.zeroes(sdl.SDL_VirtualJoystickDesc);
    desc.version = @sizeOf(sdl.SDL_VirtualJoystickDesc);
    desc.type = sdl.SDL_JOYSTICK_TYPE_GAMEPAD;
    desc.naxes = sdl.SDL_GAMEPAD_AXIS_COUNT;
    desc.nbuttons = sdl.SDL_GAMEPAD_BUTTON_COUNT;
    desc.button_mask = (1 << sdl.SDL_GAMEPAD_BUTTON_COUNT) - 1;
    desc.axis_mask = (1 << sdl.SDL_GAMEPAD_AXIS_COUNT) - 1;
    desc.name = name;
    return sdl.SDL_AttachVirtualJoystick(&desc);
}

test "pads: a fifth pad takes the slot a pad leaves" {
    sdl.SDL_SetMainReady();
    if (!sdl.SDL_Init(sdl.SDL_INIT_GAMEPAD)) return error.SkipZigTest;
    defer sdl.SDL_Quit();
    var ids: [max_pads + 1]sdl.SDL_JoystickID = undefined;
    var attached: usize = 0;
    defer for (ids[0..attached]) |id| {
        _ = sdl.SDL_DetachVirtualJoystick(id);
    };
    for (&ids) |*id| {
        id.* = attachVirtual("GabKit fifth pad test");
        if (id.* == 0) return error.SkipZigTest;
        attached += 1;
    }
    var p: Pads = .init(.{ .open = false });
    var raw: sdl.SDL_Event = undefined;
    sdl.SDL_UpdateGamepads();
    while (sdl.SDL_PollEvent(&raw)) _ = p.feed(&raw);
    try testing.expectEqual(@as(u8, max_pads), p.count());
    try testing.expectEqual(@as(?Event, null), p.poll()); // nobody left, and no free slot to give
    _ = sdl.SDL_DetachVirtualJoystick(ids[1]);
    var gone: ?u8 = null;
    sdl.SDL_UpdateGamepads();
    while (sdl.SDL_PollEvent(&raw)) if (p.feed(&raw)) |ev| switch (ev) {
        .disconnected => |i| gone = i,
        else => {},
    };
    const late = p.poll().?;
    try testing.expectEqual(gone.?, late.connected);
    try testing.expectEqual(@as(u8, max_pads), p.count());
    try testing.expectEqual(@as(?Event, null), p.poll());
}

test "pads: a real SDL virtual gamepad connects, opens and reports" {
    sdl.SDL_SetMainReady();
    if (!sdl.SDL_Init(sdl.SDL_INIT_GAMEPAD)) return error.SkipZigTest;
    defer sdl.SDL_Quit();
    var desc = std.mem.zeroes(sdl.SDL_VirtualJoystickDesc);
    desc.version = @sizeOf(sdl.SDL_VirtualJoystickDesc);
    desc.type = sdl.SDL_JOYSTICK_TYPE_GAMEPAD;
    desc.naxes = sdl.SDL_GAMEPAD_AXIS_COUNT;
    desc.nbuttons = sdl.SDL_GAMEPAD_BUTTON_COUNT;
    desc.button_mask = (1 << sdl.SDL_GAMEPAD_BUTTON_COUNT) - 1;
    desc.axis_mask = (1 << sdl.SDL_GAMEPAD_AXIS_COUNT) - 1;
    desc.name = "GabKit test pad";
    const id = sdl.SDL_AttachVirtualJoystick(&desc);
    if (id == 0) return error.SkipZigTest;
    defer _ = sdl.SDL_DetachVirtualJoystick(id);
    const joystick = sdl.SDL_OpenJoystick(id) orelse return error.SkipZigTest;
    defer sdl.SDL_CloseJoystick(joystick);

    var p: Pads = .init(.{});
    defer p.deinit();
    var slot: ?u8 = null;
    var button: ?Event = null;
    var raw: sdl.SDL_Event = undefined;
    // The pad is opened by its connect event; only an open pad reports buttons.
    for (0..2) |round| {
        if (round == 1) _ = sdl.SDL_SetJoystickVirtualButton(joystick, sdl.SDL_GAMEPAD_BUTTON_DPAD_LEFT, true);
        sdl.SDL_UpdateGamepads();
        while (sdl.SDL_PollEvent(&raw)) if (p.feed(&raw)) |ev| switch (ev) {
            .connected => |i| if (std.mem.eql(u8, p.name(i), "GabKit test pad")) {
                slot = i;
            },
            .button => if (slot != null and ev.button.pad == slot.?) {
                button = ev;
            },
            else => {},
        };
    }
    try testing.expect(p.slots[slot.?].handle != null);
    try testing.expectEqual(Button.dpad_left, button.?.button.button);
    try testing.expect(p.isDown(slot.?, .dpad_left));
}
