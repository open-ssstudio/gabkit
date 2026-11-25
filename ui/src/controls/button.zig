//! U9 button behaviours and feel for `Controls` (docs/ui-stack.md section 6).
//!
//! Behaviour: what holding a `button` does. `Behavior` (`tap`, `hold_confirm`, `repeat`) and the timing core `Press` live
//! in `gk_ui_policy` (`src/ui_policy/button.zig`, the one source of the timing rules; `Press` is not part of the legacy C ABI); this file
//! drives it from pointer, key and `Controls.step`, and turns what it reports into events (`hold_progress`, `held`,
//! `hold_canceled`, `repeated`). Timing runs on the `dt` the host gives `Controls.step`: pass the real frame time, so a
//! paused game (game clock zero) still confirms holds and repeats.
//!
//! Feel: an optional, data-only `Feel` per button. Its reactions (hover, press, release) are poses (scale, paint
//! offset, rotation, tint) reached by `gk_motion` tweens bound to the node's paint channels, on the real clock; the host
//! owns the `Motions` bank (`Controls.setMotions`) and steps it. Sound and haptic ids are not played here: every
//! trigger that has ids becomes a `cue` event the host maps to its audio and haptics. Hover reactions follow the
//! controls' hover, which only a mouse produces, so a touch screen never shows them (see `Config.auto_device`).
//!
//! The poses are relative to a rest pose: the node's paint when the feel is set (`Controls.setFeel`), or what the game
//! gives `Controls.setFeelRest` (grey while unaffordable, say). Press, hover and release compose on top of it: scales
//! multiply, offsets and rotations add, tints multiply. The feel owns only the paint channels its poses animate, and those
//! a game sets with `Controls.setFeelRest`: it cancels and writes those and leaves a game's motion on any other channel
//! running. A channel whose rest was only captured is never written. A game that wants its own motion on a channel the
//! feel owns animates a parent or a child.
//!
//! The rest pose is read when the feel is set: per channel, the value a running motion on that channel ends on, else the
//! node's paint now (also for a motion that loops endlessly, which has no end value). A temporary value (an entrance
//! tween's start, a scale of zero) is therefore not captured, but a game that changes the paint on a channel the feel uses
//! after an intro, or runs an endless motion on it, calls `Controls.setFeelRest`.

const std = @import("std");
const ui = @import("gk_ui");
const policy = @import("gk_ui_policy");
const controls = @import("controls.zig");
const Controls = controls.Controls;
const Error = controls.Error;
const mb = ui.motion_bind;

pub const Behavior = policy.button.Behavior;
pub const HoldConfirm = policy.button.HoldConfirm;
pub const Repeat = policy.button.Repeat;
pub const Press = policy.button.Press;

/// A visual offset from the rest look. Defaults are the rest look; `tint` null leaves the colour alone (white).
pub const Pose = struct {
    /// Paint scale about the node's paint pivot (centre by default); both axes, so the rest's own shape is kept.
    scale: f32 = 1,
    /// The vertical scale relative to `scale` (1 is uniform): a node whose paint is already squashed keeps its shape.
    stretch: f32 = 1,
    /// Paint translation in canvas pixels.
    offset: [2]f32 = .{ 0, 0 },
    /// Paint rotation in degrees.
    rotation: f32 = 0,
    tint: ?mb.Rgba = null,

    /// A finite positive scale and stretch and finite offset and rotation.
    pub fn valid(p: Pose) bool {
        return std.math.isFinite(p.scale) and p.scale > 0 and std.math.isFinite(p.stretch) and p.stretch > 0 and
            std.math.isFinite(p.offset[0]) and
            std.math.isFinite(p.offset[1]) and std.math.isFinite(p.rotation);
    }
};

/// How a reaction moves: a `gk_motion` duration and easing. `out_back` or `out_elastic` give a spring-like settle.
pub const Timing = struct {
    duration: f32 = 0.06,
    ease: mb.motion_module.Ease = .out_quad,
};

pub const Reaction = struct {
    pose: Pose = .{},
    timing: Timing = .{},
};

/// Triggers that can carry a sound and a haptic id.
pub const Cue = enum { hover, press, click, held, repeat, canceled, rejected };

/// Host-defined ids; zero means none. Controls only passes them on.
pub const Ids = struct { sound: u32 = 0, haptic: u32 = 0 };

pub const Cues = struct {
    /// The mouse entered the button.
    hover: Ids = .{},
    /// A press on an enabled button.
    press: Ids = .{},
    /// A `clicked` (a tap, or the first click of a repeat).
    click: Ids = .{},
    /// A hold-to-confirm completed.
    held: Ids = .{},
    /// Each `repeated`.
    repeat: Ids = .{},
    /// A press ended without its outcome.
    canceled: Ids = .{},
    /// A press on a disabled button.
    rejected: Ids = .{},

    pub fn of(cues: *const Cues, which: Cue) Ids {
        return switch (which) {
            inline else => |tag| @field(cues, @tagName(tag)),
        };
    }
};

/// Data only; borrowed by `Controls.setFeel` (keep it alive while set; a `const` works).
pub const Feel = struct {
    /// The pose while a mouse hovers.
    hover: ?Reaction = null,
    /// The pose while pressed.
    press: ?Reaction = null,
    /// Timing of the return from the pressed pose (to hover or rest); `out_back` overshoots like a spring. Null uses
    /// the hover timing, or the default one.
    release: ?Timing = null,
    cues: Cues = .{},

    /// Every pose valid (`Pose.valid`) and every duration finite and not negative.
    pub fn valid(f: Feel) bool {
        for ([_]?Reaction{ f.hover, f.press }) |maybe| {
            const r = maybe orelse continue;
            if (!r.pose.valid() or !timingValid(r.timing)) return false;
        }
        return if (f.release) |t| timingValid(t) else true;
    }

    /// Press to 0.92 in 0.06 s (`out_quad`), back to rest in 0.25 s with a slight overshoot (`out_back`).
    pub const standard: Feel = .{
        .press = .{ .pose = .{ .scale = 0.92 }, .timing = .{ .duration = 0.06, .ease = .out_quad } },
        .release = .{ .duration = 0.25, .ease = .out_back },
    };
};

fn timingValid(t: Timing) bool {
    return std.math.isFinite(t.duration) and t.duration >= 0;
}

/// `Options.user` of the motions the feel runs, so a host that drains the bank's events can skip them.
pub const feel_user: u64 = 0x4742_5549_4645_454c;

pub const State = enum(u8) { rest, hover, press };

/// The live timing of one press (a pointer's or the keyboard's).
pub const Live = struct {
    /// The behaviour's timing is running (a hold before it confirmed, a repeat before it stopped).
    active: bool = false,
    /// Repeat inside a scroll view: the first click waits for the release, or for the delay, so a scroll drag that
    /// starts on the button does not click.
    wait: bool = false,
    press: Press = .{},
    x: f32 = 0,
    y: f32 = 0,
};

const white: mb.Rgba = .{ .r = 255, .g = 255, .b = 255, .a = 255 };

// ── cues and events ──────────────────────────────────────────────────────────────────────────

pub fn cue(c: *Controls, ci: u32, which: Cue) void {
    const ctl = &c.list.items[ci];
    const f = ctl.feel orelse return;
    const ids = f.cues.of(which);
    if (ids.sound == 0 and ids.haptic == 0) return;
    c.push(.{ .kind = .cue, .node = ctl.id, .cue = which, .sound = ids.sound, .haptic = ids.haptic });
}

fn canceledEvent(c: *Controls, ci: u32, pointer: u32, x: f32, y: f32) void {
    c.emit(.{ .kind = .canceled, .node = c.list.items[ci].id, .pointer = pointer, .x = x, .y = y });
    cue(c, ci, .canceled);
}

fn holdAbort(c: *Controls, ci: u32, pointer: u32) void {
    const node = c.list.items[ci].id;
    c.push(.{ .kind = .hold_progress, .node = node, .pointer = pointer, .value = 0 });
    c.push(.{ .kind = .hold_canceled, .node = node, .pointer = pointer });
}

// ── behaviour ────────────────────────────────────────────────────────────────────────────────

/// A press on button `ci` began (after `pressed`). `wait` defers the first click of a repeat (scroll view).
pub fn begin(c: *Controls, live: *Live, ci: u32, pointer: u32, x: f32, y: f32, wait: bool) Error!void {
    const ctl = &c.list.items[ci];
    cue(c, ci, .press);
    live.* = .{ .x = x, .y = y };
    switch (ctl.behavior) {
        .tap => {},
        .hold_confirm => {
            live.press.begin(ctl.behavior);
            live.active = true;
        },
        .repeat => {
            live.press.begin(ctl.behavior);
            live.active = true;
            if (wait) live.wait = true else try c.activate(ci, pointer, x, y);
        },
    }
}

/// Advances one live press by `dt` real seconds.
pub fn advance(c: *Controls, live: *Live, ci: u32, pointer: u32, dt: f32) Error!void {
    if (!live.active) return;
    const ctl = &c.list.items[ci];
    if (!c.isEnabled(ctl.id)) return interrupt(c, live, ci, pointer);
    const b = ctl.behavior;
    const tick = live.press.step(b, dt);
    switch (b) {
        .tap => {},
        .hold_confirm => {
            c.push(.{ .kind = .hold_progress, .node = ctl.id, .pointer = pointer, .value = tick.progress });
            if (tick.held) {
                live.active = false;
                c.push(.{ .kind = .held, .node = ctl.id, .pointer = pointer });
                cue(c, ci, .held);
            }
        },
        .repeat => |r| {
            if (live.wait and live.press.elapsed >= r.delay) {
                live.wait = false;
                try c.activate(ci, pointer, live.x, live.y);
            }
            var k: u32 = 0;
            while (k < tick.repeats) : (k += 1) {
                c.push(.{ .kind = .repeated, .node = ctl.id, .pointer = pointer, .index = live.press.fired - tick.repeats + 1 + k });
                cue(c, ci, .repeat);
            }
        },
    }
}

/// The pointer left the pressed button, or the button was disabled: the hold is cancelled and the repeat stops. The
/// press itself goes on (its release says `canceled`).
pub fn interrupt(c: *Controls, live: *Live, ci: u32, pointer: u32) void {
    const was = live.*;
    live.active = false;
    live.wait = false;
    switch (c.list.items[ci].behavior) {
        .tap => {},
        .hold_confirm => if (was.active) holdAbort(c, ci, pointer),
        .repeat => if (was.wait) canceledEvent(c, ci, pointer, was.x, was.y),
    }
}

/// A press that did not end in a click: scroll drag, pointer taken away, released elsewhere. Says `canceled` unless the
/// behaviour already produced its outcome (a confirmed hold, a repeat that clicked).
pub fn cancel(c: *Controls, live: *Live, ci: u32, pointer: u32, x: f32, y: f32) void {
    const was = live.*;
    live.* = .{};
    switch (c.list.items[ci].behavior) {
        .tap => canceledEvent(c, ci, pointer, x, y),
        .hold_confirm => {
            if (was.press.held) return;
            if (was.active) holdAbort(c, ci, pointer);
            canceledEvent(c, ci, pointer, x, y);
        },
        .repeat => if (was.wait) canceledEvent(c, ci, pointer, x, y),
    }
}

/// The release of a non-tap button's press: no click of its own (a hold never clicks; a repeat clicked on the press).
/// `inside` is whether it ended over the button.
pub fn release(c: *Controls, live: *Live, ci: u32, pointer: u32, x: f32, y: f32, inside: bool) Error!void {
    const was = live.*;
    live.* = .{};
    switch (c.list.items[ci].behavior) {
        .tap => {},
        .hold_confirm => {
            if (was.press.held) return;
            if (was.active) holdAbort(c, ci, pointer);
            canceledEvent(c, ci, pointer, x, y);
        },
        .repeat => if (was.wait) {
            if (inside) try c.activate(ci, pointer, x, y) else canceledEvent(c, ci, pointer, x, y);
        },
    }
}

/// `Controls.step`: every live press.
pub fn step(c: *Controls, dt: f32) Error!void {
    for (&c.slots) |*s| {
        const p = s.press orelse continue;
        if (s.active and s.live.active) try advance(c, &s.live, p, s.id, dt);
    }
    if (c.kb_ci) |ci| try advance(c, &c.kb, ci, 0, dt);
}

/// Enter or Space went down on a non-tap button.
pub fn keyBegin(c: *Controls, ci: u32, k: controls.Key) Error!void {
    c.kb_ci = ci;
    c.kb_key = k;
    c.emit(.{ .kind = .pressed, .node = c.list.items[ci].id });
    try begin(c, &c.kb, ci, 0, 0, 0, false);
}

/// The key that began a keyboard press went up, or the focus left (the press ends as a release).
pub fn keyEnd(c: *Controls) Error!void {
    const ci = c.kb_ci orelse return;
    c.kb_ci = null;
    try release(c, &c.kb, ci, 0, 0, 0, true);
}

/// Every press of button `ci` (pointer and keyboard) ends with the cancel events of its behaviour; a pointer that is
/// still down then does nothing more.
pub fn endPresses(c: *Controls, ci: u32) void {
    for (&c.slots) |*s| if (s.active and s.press == ci) {
        if (!s.deferred) cancel(c, &s.live, ci, s.id, s.last_x, s.last_y);
        s.press = null;
        s.over = false;
        s.deferred = false;
    };
    if (c.kb_ci == ci) {
        c.kb_ci = null;
        cancel(c, &c.kb, ci, 0, 0, 0);
    }
}

// ── feel ─────────────────────────────────────────────────────────────────────────────────────

/// The paint channels a feel owns on its node.
pub const Used = struct { scale: bool = false, offset: bool = false, rotation: bool = false, tint: bool = false };

fn merge(a: Used, b: Used) Used {
    return .{ .scale = a.scale or b.scale, .offset = a.offset or b.offset, .rotation = a.rotation or b.rotation, .tint = a.tint or b.tint };
}

/// The channels where the feel's poses, and the rest pose when the game gave one (`setFeelRest`), differ from the
/// identity. A rest that was only captured from the node's paint is not a claim on its channels.
fn usedOf(f: *const Feel, rest: ?Pose) Used {
    var u: Used = .{};
    for ([_]?Pose{ if (f.hover) |h| h.pose else null, if (f.press) |p| p.pose else null, rest }) |maybe| {
        const p = maybe orelse continue;
        u.scale = u.scale or p.scale != 1 or p.stretch != 1;
        u.offset = u.offset or p.offset[0] != 0 or p.offset[1] != 0;
        u.rotation = u.rotation or p.rotation != 0;
        u.tint = u.tint or p.tint != null;
    }
    return u;
}

/// A rest pose and a reaction's pose composed: the values the node's paint channels take.
const Resolved = struct { scale: [2]f32, offset: [2]f32, rotation: f32, tint: mb.Rgba };

fn compose(rest: Pose, pose: Pose) Resolved {
    const base: ui.draw.Color = if (rest.tint) |t| .{ .r = t.r, .g = t.g, .b = t.b, .a = t.a } else .white;
    const over: ui.draw.Color = if (pose.tint) |t| .{ .r = t.r, .g = t.g, .b = t.b, .a = t.a } else .white;
    const m = base.multiply(over);
    return .{
        .scale = .{ rest.scale * pose.scale, rest.scale * rest.stretch * pose.scale * pose.stretch },
        .offset = .{ rest.offset[0] + pose.offset[0], rest.offset[1] + pose.offset[1] },
        .rotation = rest.rotation + pose.rotation,
        .tint = .{ .r = m.r, .g = m.g, .b = m.b, .a = m.a },
    };
}

/// The node's paint as a pose: what `setFeel` takes as the rest pose. Per channel, the value a running motion on it
/// settles on, else the paint now; a value a pose cannot hold (not finite, a scale of zero or less) becomes the identity
/// for that channel and is counted in `feel_rest_rejected`.
pub fn restOf(c: *Controls, ci: u32) Pose {
    const rt = &c.screen.runtime;
    const id = c.list.items[ci].id;
    const index = rt.slot(id) orelse return .{};
    const p = rt.nodes[index].paint;
    var rest: Pose = .{};
    var scale: [2]f32 = .{ p.sx, p.sy };
    if (rt.motionEnd(id, .scale)) |e| scale = .{ e[0], e[1] };
    if (finitePositive(scale[0]) and finitePositive(scale[1])) {
        rest.scale = scale[0];
        rest.stretch = scale[1] / scale[0];
    } else c.feel_rest_rejected += 1;
    var offset: [2]f32 = .{ p.dx, p.dy };
    if (rt.motionEnd(id, .paint_offset)) |e| offset = .{ e[0], e[1] };
    if (std.math.isFinite(offset[0]) and std.math.isFinite(offset[1])) rest.offset = offset else c.feel_rest_rejected += 1;
    var rotation = p.rotation;
    if (rt.motionEnd(id, .paint_rotation)) |e| rotation = e[0];
    if (std.math.isFinite(rotation)) rest.rotation = rotation else c.feel_rest_rejected += 1;
    var tint: [4]f32 = .{ @floatFromInt(p.tint.r), @floatFromInt(p.tint.g), @floatFromInt(p.tint.b), @floatFromInt(p.tint.a) };
    if (rt.motionEnd(id, .paint_tint)) |e| tint = e;
    if (channelBytes(tint)) |t| {
        if (!(t.r == 255 and t.g == 255 and t.b == 255 and t.a == 255)) rest.tint = t;
    } else c.feel_rest_rejected += 1;
    return rest;
}

fn finitePositive(v: f32) bool {
    return std.math.isFinite(v) and v > 0;
}

fn channelBytes(v: [4]f32) ?mb.Rgba {
    var out: [4]u8 = undefined;
    for (v, 0..) |x, i| {
        if (!std.math.isFinite(x)) return null;
        out[i] = @intFromFloat(@round(std.math.clamp(x, 0, 255)));
    }
    return .{ .r = out[0], .g = out[1], .b = out[2], .a = out[3] };
}

/// Writes the pose to the node's paint at once, on the channels the feel owns and only those (the motions on them are
/// cancelled: a channel has one writer; a game's motion on another channel keeps running). Allocation-free; a node that
/// is gone is left alone.
fn snap(c: *Controls, ci: u32, r: Resolved, u: Used) void {
    const ctl = &c.list.items[ci];
    const rt = &c.screen.runtime;
    rt.setPaintChannels(ctl.id, .{ .scale = u.scale, .offset = u.offset, .rotation = u.rotation, .tint = u.tint }, .{
        .sx = r.scale[0],
        .sy = r.scale[1],
        .dx = r.offset[0],
        .dy = r.offset[1],
        .rotation = r.rotation,
        .tint = .{ .r = r.tint.r, .g = r.tint.g, .b = r.tint.b, .a = r.tint.a },
    }) catch |e| switch (e) {
        error.UnknownNode => {},
        else => c.feel_dropped += 1,
    };
}

fn run(node: ui.host.NodeHandle, bank: *mb.Motions, target: mb.Target, to: anytype, opt: mb.Options) bool {
    if (node.tweenTo(bank, target, to, opt)) |_| return true else |_| return false;
}

fn stateOf(base: controls.Base) State {
    return switch (base) {
        .pushed => .press,
        .highlighted => .hover,
        else => .rest,
    };
}

/// The control's visual base changed (`Controls.refreshAll`): move to the matching pose. `announce` raises the hover cue
/// when the mouse arrives (not when the feel is just set on a button the mouse is already over).
pub fn follow(c: *Controls, ci: u32, base: controls.Base, announce: bool) void {
    const ctl = &c.list.items[ci];
    if (ctl.feel == null) return;
    const to = stateOf(base);
    if (to == ctl.feel_state) return;
    const from = ctl.feel_state;
    ctl.feel_state = to;
    // Coming back to hover from a press is not the mouse arriving.
    if (announce and to == .hover and from == .rest) cue(c, ci, .hover);
    moveTo(c, ci, from, to);
}

/// Tweens the feel's channels to the pose of `to` (reached from `from`); at once when there is no bank, or when a
/// tween cannot start (the bank or the bind table is full), so the node never stays in a stale pose.
fn moveTo(c: *Controls, ci: u32, from: State, to: State) void {
    const ctl = &c.list.items[ci];
    const f = ctl.feel orelse return;
    const hover_timing: Timing = if (f.hover) |h| h.timing else .{};
    const timing: Timing = switch (to) {
        .press => if (f.press) |p| p.timing else .{},
        .hover, .rest => if (from == .press) (f.release orelse hover_timing) else hover_timing,
    };
    const pose: Pose = switch (to) {
        .rest => .{},
        .hover => if (f.hover) |h| h.pose else .{},
        .press => if (f.press) |p| p.pose else .{},
    };
    const r = compose(ctl.feel_rest, pose);
    const u = ctl.feel_used;
    const bank = c.motions orelse return snap(c, ci, r, u);
    const opt: mb.Options = .{ .duration = timing.duration, .ease = timing.ease, .clock = .real, .user = feel_user };
    const node = c.screen.node(ctl.id);
    var ok = true;
    if (u.scale) ok = run(node, bank, .scale, r.scale, opt) and ok;
    if (u.offset) ok = run(node, bank, .paint_offset, r.offset, opt) and ok;
    if (u.rotation) ok = run(node, bank, .paint_rotation, r.rotation, opt) and ok;
    if (u.tint) ok = run(node, bank, .paint_tint, r.tint, opt) and ok;
    if (!ok) {
        c.feel_dropped += 1;
        snap(c, ci, r, u);
    }
}

/// Binds table room for the feels set (four channels each, on top of what is bound now).
pub fn reserve(c: *Controls) Error!void {
    var n: usize = 0;
    for (c.list.items) |ctl| {
        if (ctl.feel != null) n += 4;
    }
    try c.screen.reserveMotionBinds(c.screen.runtime.bind_len + n);
}

/// Sets the feel (checked by the caller) and its rest pose from the node's paint; the node moves to the pose of
/// `base` without a hover cue.
pub fn install(c: *Controls, ci: u32, feel: *const Feel, base: controls.Base) void {
    const ctl = &c.list.items[ci];
    ctl.feel = feel;
    const rejected = c.feel_rest_rejected;
    ctl.feel_rest = restOf(c, ci);
    ctl.feel_used = usedOf(feel, null);
    ctl.feel_state = .rest;
    // A motion the game left running on a channel whose end value was refused must not keep driving the node to it:
    // the node takes the identity at once. (A motion that ends at the captured rest is left to finish: no jump.)
    if (c.feel_rest_rejected != rejected) snap(c, ci, compose(ctl.feel_rest, .{}), ctl.feel_used);
    follow(c, ci, base, false);
}

/// `rebind`: the carried button keeps its rest pose; the new node goes to it at rest (the old motions died with the
/// old nodes, and a press that was running is gone).
pub fn adopt(c: *Controls, ci: u32, rest: Pose, used: Used) void {
    const ctl = &c.list.items[ci];
    ctl.feel_rest = rest;
    ctl.feel_used = used;
    ctl.feel_state = .rest;
    snap(c, ci, compose(rest, .{}), used);
}

/// A new rest pose (checked by the caller): the node moves to it, composed with the current reaction.
pub fn setRest(c: *Controls, ci: u32, rest: Pose) void {
    const ctl = &c.list.items[ci];
    const f = ctl.feel orelse return;
    ctl.feel_rest = rest;
    ctl.feel_used = merge(ctl.feel_used, usedOf(f, rest));
    moveTo(c, ci, ctl.feel_state, ctl.feel_state);
}

/// Back to the rest pose at once (the feel was removed or replaced, or the control is going away), then the feel's
/// state is rest.
pub fn clear(c: *Controls, ci: u32) void {
    const ctl = &c.list.items[ci];
    if (ctl.feel == null) return;
    ctl.feel_state = .rest;
    snap(c, ci, compose(ctl.feel_rest, .{}), ctl.feel_used);
}
