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
//!     const raw = switch (ev) { .sdl => |raw| raw, else => return };
//!     const pad_event = game.pads.feed(raw);
//!     if (pad_event) |p| game.onPad(p);                          // the game's own use of the pad
//!     const step = game.nav.key(raw) orelse if (pad_event) |p| game.nav.pad(p) else null;
//!     if (step) |s| _ = if (s.down) try game.controls.nav(s.nav) else try game.controls.navUp(s.nav);
//! }
//! pub fn frame(game: *Game, ctx: *host.app.Context, _: f32) !void {
//!     if (game.nav.update(ctx.frame_dt)) |s| _ = try game.controls.nav(s.nav);
//! }
//! ```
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

pub const Stick = enum { left, right };
pub const Trigger = enum { left, right };

/// What `Pads.feed` reports. `pad` is the slot, 0 to `max_pads - 1`.
pub const Event = union(enum) {
    /// A pad plugged in (or was there at start). It keeps its slot while it stays plugged in, and gets the same one back
    /// when it returns while the slot is free.
    connected: u8,
    /// A pad went away. Every button it held is up and its sticks and triggers are 0 from now on.
    disconnected: u8,
    button: struct { pad: u8, button: Button, down: bool },
    /// A stick moved. `x` and `y` are -1 to 1 after the dead zone, with the length limited to 1; `y` grows downward, like the
    /// screen. Sent only when the value changed, so a stick resting inside its dead zone sends nothing.
    stick: struct { pad: u8, stick: Stick, x: f32, y: f32 },
    /// A trigger moved: 0 (released) to 1 (fully pressed) after the dead zone.
    trigger: struct { pad: u8, trigger: Trigger, value: f32 },
};

pub const Config = struct {
    /// Radial dead zone of the sticks, as a fraction of full travel. The values past it are scaled to start at 0, so a stick
    /// leaves the dead zone smoothly. 0.25 is about SDL's and XInput's own advice (7849 to 8689 of 32767).
    stick_dead_zone: f32 = 0.25,
    trigger_dead_zone: f32 = 0.1,
    /// `feed` opens each pad it sees. Off for a game that opens its pads itself (it still gets the events through `feed`), and
    /// for tests.
    open: bool = true,
};

/// The state of every pad, fed from the game's `Event.sdl`.
pub const Pads = struct {
    cfg: Config = .{},
    slots: [max_pads]Slot = @splat(.{}),

    const Slot = struct {
        /// SDL's instance id while connected.
        id: sdl.SDL_JoystickID = 0,
        connected: bool = false,
        handle: ?*sdl.SDL_Gamepad = null,
        /// Kept after the pad goes, so the same pad gets the slot back.
        guid: [16]u8 = @splat(0),
        name: [48]u8 = @splat(0),
        name_len: u8 = 0,
        buttons: u16 = 0,
        raw: [6]i16 = @splat(0),
        stick: [2][2]f32 = @splat(.{ 0, 0 }),
        trigger: [2]f32 = @splat(0),
    };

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
        const i = pick orelse return null;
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

    /// The pads plugged in.
    pub fn count(p: *const Pads) u8 {
        var n: u8 = 0;
        for (p.slots) |slot| n += @intFromBool(slot.connected);
        return n;
    }

    pub fn connected(p: *const Pads, pad: u8) bool {
        return pad < max_pads and p.slots[pad].connected;
    }

    /// SDL's name for the pad, empty when it is not plugged in.
    pub fn name(p: *const Pads, pad: u8) []const u8 {
        if (!p.connected(pad)) return "";
        return p.slots[pad].name[0..p.slots[pad].name_len];
    }

    pub fn isDown(p: *const Pads, pad: u8, button: Button) bool {
        return pad < max_pads and p.slots[pad].buttons & (@as(u16, 1) << @intCast(@intFromEnum(button))) != 0;
    }

    /// The stick after the dead zone, as in `Event.stick`; `.{ 0, 0 }` for a pad that is not plugged in.
    pub fn stick(p: *const Pads, pad: u8, which: Stick) [2]f32 {
        return if (pad < max_pads) p.slots[pad].stick[@intFromEnum(which)] else .{ 0, 0 };
    }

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
pub const Step = struct { nav: Nav, down: bool = true };

pub const NavConfig = struct {
    /// How far the left stick must be pushed (after the dead zone) to count as a direction, and how far back it must come to
    /// stop: the gap keeps a stick on the edge from flickering.
    stick_press: f32 = 0.6,
    stick_release: f32 = 0.35,
    /// Seconds a held direction waits before it repeats, and between repeats.
    repeat_delay: f32 = 0.4,
    repeat_interval: f32 = 0.1,
    /// East confirms and south goes back, the Nintendo layout. Off, south confirms (Xbox, PlayStation outside Japan, Steam Deck).
    swap_confirm: bool = false,
};

/// Turns pad events and key events into `Step`s for `Controls.nav`: the d-pad and the left stick (one direction at a time,
/// the dominant axis) and the arrow keys move, south or Enter or Space activates, east or Escape goes back. A held
/// direction repeats through `update`.
pub const Navigator = struct {
    cfg: NavConfig = .{},
    /// Held directions per source, one bit per `Nav` direction (up, down, left, right).
    pad_dirs: u4 = 0,
    stick_dirs: u4 = 0,
    key_dirs: u4 = 0,
    /// The direction that repeats: the latest pressed that is still held.
    active: ?Nav = null,
    wait: f32 = 0,

    pub fn init(cfg: NavConfig) Navigator {
        return .{ .cfg = cfg };
    }

    /// Drops everything held, for a focus loss or a pad that went away. Nothing is released to the UI: a game ends an `activate`
    /// hold itself with `Controls.navUp`.
    pub fn reset(n: *Navigator) void {
        n.pad_dirs = 0;
        n.stick_dirs = 0;
        n.key_dirs = 0;
        n.active = null;
    }

    /// An event of `Pads.feed`.
    pub fn pad(n: *Navigator, ev: Event) ?Step {
        switch (ev) {
            .button => |b| {
                const confirm: Button = if (n.cfg.swap_confirm) .east else .south;
                const cancel: Button = if (n.cfg.swap_confirm) .south else .east;
                if (b.button == confirm) return .{ .nav = .activate, .down = b.down };
                if (b.button == cancel) return if (b.down) .{ .nav = .back } else null;
                const dir: Nav = switch (b.button) {
                    .dpad_up => .up,
                    .dpad_down => .down,
                    .dpad_left => .left,
                    .dpad_right => .right,
                    else => return null,
                };
                return n.hold(&n.pad_dirs, dir, b.down);
            },
            .stick => |s| {
                if (s.stick != .left) return null;
                const length = @sqrt(s.x * s.x + s.y * s.y);
                const held: ?Nav = for ([_]Nav{ .up, .down, .left, .right }) |d| {
                    if (n.stick_dirs & bit(d) != 0) break d;
                } else null;
                const want: ?Nav = if (length >= n.cfg.stick_press or (held != null and length >= n.cfg.stick_release))
                    (if (@abs(s.x) > @abs(s.y)) (if (s.x < 0) Nav.left else Nav.right) else (if (s.y < 0) Nav.up else Nav.down))
                else
                    null;
                if (want == held) return null;
                var out: ?Step = null;
                if (held) |d| out = n.hold(&n.stick_dirs, d, false);
                if (want) |d| out = n.hold(&n.stick_dirs, d, true) orelse out;
                return out;
            },
            .disconnected => {
                n.pad_dirs = 0;
                n.stick_dirs = 0;
                n.reselect();
                return null;
            },
            .connected, .trigger => return null,
        }
    }

    /// A raw SDL key event: the arrow keys, Enter and Space, Escape. The OS repeat is ignored, `update` repeats.
    pub fn key(n: *Navigator, raw: *const sdl.SDL_Event) ?Step {
        const down = switch (raw.type) {
            sdl.SDL_EVENT_KEY_DOWN => true,
            sdl.SDL_EVENT_KEY_UP => false,
            else => return null,
        };
        if (raw.key.repeat) return null;
        return switch (raw.key.key) {
            sdl.SDLK_UP => n.hold(&n.key_dirs, .up, down),
            sdl.SDLK_DOWN => n.hold(&n.key_dirs, .down, down),
            sdl.SDLK_LEFT => n.hold(&n.key_dirs, .left, down),
            sdl.SDLK_RIGHT => n.hold(&n.key_dirs, .right, down),
            sdl.SDLK_RETURN, sdl.SDLK_KP_ENTER, sdl.SDLK_SPACE => .{ .nav = .activate, .down = down },
            sdl.SDLK_ESCAPE => if (down) .{ .nav = .back } else null,
            else => null,
        };
    }

    /// Call once per frame with the frame's seconds: returns a repeat of the held direction when one is due.
    pub fn update(n: *Navigator, dt: f32) ?Step {
        const dir = n.active orelse return null;
        n.wait -= dt;
        if (n.wait > 0) return null;
        n.wait = n.cfg.repeat_interval;
        return .{ .nav = dir };
    }

    fn bit(d: Nav) u4 {
        return @as(u4, 1) << @intCast(@intFromEnum(d));
    }

    /// A direction of one source goes down or up; a press starts the repeat.
    fn hold(n: *Navigator, mask: *u4, d: Nav, down: bool) ?Step {
        const was = n.pad_dirs | n.stick_dirs | n.key_dirs;
        if (down) mask.* |= bit(d) else mask.* &= ~bit(d);
        if (!down) {
            n.reselect();
            return null;
        }
        if (was & bit(d) != 0) return null;
        n.active = d;
        n.wait = n.cfg.repeat_delay;
        return .{ .nav = d };
    }

    /// After a release: the repeat follows the active direction if it is still held, else another held one, else stops.
    fn reselect(n: *Navigator) void {
        const all = n.pad_dirs | n.stick_dirs | n.key_dirs;
        if (n.active) |d| if (all & bit(d) != 0) return;
        n.active = for ([_]Nav{ .up, .down, .left, .right }) |d| {
            if (all & bit(d) != 0) break d;
        } else null;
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
