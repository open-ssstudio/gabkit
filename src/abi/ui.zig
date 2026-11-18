//! UI policy exports, part 1: pure functions plus the small stateful objects (input tracker, button, tweens, path).
//!
//! The policy cores decide and never read a clock or touch a widget: the host feeds pointer events and `dt`, and
//! applies what comes back. Plain functions take aggregates through pointers (`*const` in, `*` out) so every
//! signature is blittable in every host language.
//!
//! Handle objects follow one pattern (the table is described in core.zig): `*_create(rt, ..., out_handle)` allocates
//! from the runtime and writes a `u64` handle, `*_destroy(rt, h)` frees it, and every other call takes `rt` and the
//! handle first. A destroyed, wrong-kind or foreign handle makes every call return `stale_handle`, and a second
//! destroy returns `stale_handle` too. Handles die with the runtime. One thread at a time. Every handle call
//! returns a `gk_status`; results are written to out arguments or caller-provided buffers, and GabKit never hands
//! out a pointer into a handle.

const std = @import("std");
const ui = @import("gk_ui_policy");
const core = @import("core.zig");

const gk_status = core.gk_status;
const gk_runtime = core.gk_runtime;

// ---- shared types ---------------------------------------------------------------------------------------------------

pub const gk_vec2 = ui.layout.Vec2;
pub const gk_ivec2 = ui.layout.IVec2;
pub const gk_vec3 = ui.motion.Vec3;
pub const gk_rect = ui.safe_area.Rect;
pub const gk_anchors = ui.safe_area.Anchors;
pub const gk_input_type = ui.input.InputType;
pub const gk_input_config = ui.input.Config;
pub const gk_tooltip_input = ui.layout.TooltipInput;
pub const gk_tooltip_placement = ui.layout.TooltipPlacement;
pub const gk_tooltip_flip_input = ui.layout.FlipInput;

fn inVec(v: gk_vec2) ui.input.Vec2 {
    return .{ .x = v.x, .y = v.y };
}

fn outVec(v: ui.input.Vec2) gk_vec2 {
    return .{ .x = v.x, .y = v.y };
}

// ---- input ----------------------------------------------------------------------------------------------------------

/// Classifies a finished press by travelled `distance` and `delta_time` (seconds): tap, swipe or drag.
pub export fn gk_input_classify(distance: f32, delta_time: f32, cfg: ?*const gk_input_config, out: ?*gk_input_type) gk_status {
    const cfg_p = cfg orelse return core.nullArg(null, "cfg");
    const out_p = out orelse return core.nullArg(null, "out");
    out_p.* = ui.input.classify(distance, delta_time, cfg_p.*);
    return .ok;
}

pub const gk_input_snapshot = extern struct {
    type: gk_input_type,
    time_since_pressed: f32,
    /// Displacement from the press position.
    direction: gk_vec2,
    position: gk_vec2,
};

fn snapshotOut(s: ui.input.Snapshot) gk_input_snapshot {
    return .{ .type = s.type, .time_since_pressed = s.time_since_pressed, .direction = outVec(s.direction), .position = outVec(s.position) };
}

/// Press-snapshot state machine for one pointer. A `u64` handle.
const TrackerBox = struct { t: ui.input.Tracker };

fn destroyTracker(a: std.mem.Allocator, p: *anyopaque) void {
    a.destroy(@as(*TrackerBox, @ptrCast(@alignCast(p))));
}

fn trackerOf(rt: ?*gk_runtime, h: u64) ?*ui.input.Tracker {
    const box = core.handleGet(TrackerBox, rt, .input_tracker, h) orelse return null;
    return &box.t;
}

/// Creates a tracker with `cfg`. `out_handle` is 0 on failure.
pub export fn gk_input_tracker_create(rt: ?*gk_runtime, cfg: ?*const gk_input_config, out_handle: ?*u64) gk_status {
    const cfg_p = cfg orelse return core.nullArg(rt, "cfg");
    const out_handle_p = out_handle orelse return core.nullArg(rt, "out_handle");
    out_handle_p.* = 0;
    const r = core.runtimeOf(rt) orelse return .invalid_argument;
    const box = r.allocator.create(TrackerBox) catch return core.oom(rt);
    box.* = .{ .t = ui.input.Tracker.init(cfg_p.*) };
    return core.handlePublish(r, rt, .input_tracker, box, destroyTracker, out_handle_p);
}

/// `stale_handle` for a destroyed or unknown handle (also on a second destroy).
pub export fn gk_input_tracker_destroy(rt: ?*gk_runtime, h: u64) gk_status {
    return core.handleDestroy(rt, .input_tracker, h);
}

/// A press began at `pos`; `handled` (non-zero) when UI already consumed it.
pub export fn gk_input_tracker_down(rt: ?*gk_runtime, h: u64, pos: ?*const gk_vec2, time: f32, handled: u8) gk_status {
    const pos_p = pos orelse return core.nullArg(rt, "pos");
    const t = trackerOf(rt, h) orelse return .stale_handle;
    t.down(inVec(pos_p.*), time, handled != 0);
    return .ok;
}

pub export fn gk_input_tracker_move(rt: ?*gk_runtime, h: u64, pos: ?*const gk_vec2, time: f32) gk_status {
    const pos_p = pos orelse return core.nullArg(rt, "pos");
    const t = trackerOf(rt, h) orelse return .stale_handle;
    t.move(inVec(pos_p.*), time);
    return .ok;
}

/// Classification of the press so far, without ending it.
pub export fn gk_input_tracker_peek(rt: ?*gk_runtime, h: u64, pos: ?*const gk_vec2, time: f32, out: ?*gk_input_snapshot) gk_status {
    const pos_p = pos orelse return core.nullArg(rt, "pos");
    const out_p = out orelse return core.nullArg(rt, "out");
    const t = trackerOf(rt, h) orelse return .stale_handle;
    out_p.* = snapshotOut(t.peek(inVec(pos_p.*), time));
    return .ok;
}

/// Ends the press and classifies it (`long_press` for a still press that already fired `poll_long_press`).
pub export fn gk_input_tracker_up(rt: ?*gk_runtime, h: u64, pos: ?*const gk_vec2, time: f32, out: ?*gk_input_snapshot) gk_status {
    const pos_p = pos orelse return core.nullArg(rt, "pos");
    const out_p = out orelse return core.nullArg(rt, "out");
    const t = trackerOf(rt, h) orelse return .stale_handle;
    out_p.* = snapshotOut(t.up(inVec(pos_p.*), time));
    return .ok;
}

pub export fn gk_input_tracker_cancel(rt: ?*gk_runtime, h: u64) gk_status {
    const t = trackerOf(rt, h) orelse return .stale_handle;
    t.cancel();
    return .ok;
}

/// `out_fired` is non-zero once per press, when the pointer has been held still for the configured long-press time.
pub export fn gk_input_tracker_poll_long_press(rt: ?*gk_runtime, h: u64, time: f32, out_fired: ?*u8) gk_status {
    const out_fired_p = out_fired orelse return core.nullArg(rt, "out_fired");
    const t = trackerOf(rt, h) orelse return .stale_handle;
    out_fired_p.* = @intFromBool(t.pollLongPress(time));
    return .ok;
}

/// `out_moved` is non-zero once the pointer travelled past the move threshold in the current press.
pub export fn gk_input_tracker_is_moved(rt: ?*gk_runtime, h: u64, out_moved: ?*u8) gk_status {
    const out_moved_p = out_moved orelse return core.nullArg(rt, "out_moved");
    const t = trackerOf(rt, h) orelse return .stale_handle;
    out_moved_p.* = @intFromBool(t.isMoved());
    return .ok;
}

// ---- button timing --------------------------------------------------------------------------------------------------

/// Adds `dt` to `*holding_time` and returns progress (`holding_time / required_time`).
pub export fn gk_button_hold_advance(holding_time: *f32, dt: f32, required_time: f32) f32 {
    return ui.button.advanceHold(holding_time, dt, required_time);
}

/// Non-zero once the hold crossed `threshold`; `*is_held` is the state to carry between calls (0 or 1).
pub export fn gk_button_repeat_advance(holding_time: *f32, is_held: *u8, dt: f32, threshold: f32) u8 {
    var held = is_held.* != 0;
    const r = ui.button.advanceRepeatFrame(holding_time, &held, dt, threshold);
    is_held.* = @intFromBool(held);
    return @intFromBool(r);
}

/// `current * factor`, floored at 0.05 s.
pub export fn gk_button_repeat_interval(current: f32, factor: f32) f32 {
    return ui.button.decreaseRepeatInterval(current, factor);
}

pub const gk_button_mode = ui.button.Mode;
pub const gk_button_event = ui.button.Event;

/// The three button timing rules as one state machine. A `u64` handle.
const ButtonBox = struct { b: ui.button.Button };

fn destroyButton(a: std.mem.Allocator, p: *anyopaque) void {
    a.destroy(@as(*ButtonBox, @ptrCast(@alignCast(p))));
}

fn buttonOf(rt: ?*gk_runtime, h: u64) ?*ui.button.Button {
    const box = core.handleGet(ButtonBox, rt, .button, h) orelse return null;
    return &box.b;
}

/// `mode` is a `gk_button_mode`; an unknown value is `single_press`. `out_handle` is 0 on failure.
pub export fn gk_button_create(rt: ?*gk_runtime, mode: u8, holding_interval: f32, decrease_factor: f32, required_time: f32, repeat_threshold: f32, out_handle: ?*u64) gk_status {
    const out_handle_p = out_handle orelse return core.nullArg(rt, "out_handle");
    out_handle_p.* = 0;
    const r = core.runtimeOf(rt) orelse return .invalid_argument;
    const box = r.allocator.create(ButtonBox) catch return core.oom(rt);
    box.* = .{ .b = .{
        .mode = std.enums.fromInt(ui.button.Mode, mode) orelse .single_press,
        .holding_interval = holding_interval,
        .decrease_factor = decrease_factor,
        .required_time = required_time,
        .repeat_threshold = repeat_threshold,
    } };
    return core.handlePublish(r, rt, .button, box, destroyButton, out_handle_p);
}

/// `stale_handle` for a destroyed or unknown handle (also on a second destroy).
pub export fn gk_button_destroy(rt: ?*gk_runtime, h: u64) gk_status {
    return core.handleDestroy(rt, .button, h);
}

pub export fn gk_button_pointer_down(rt: ?*gk_runtime, h: u64) gk_status {
    const b = buttonOf(rt, h) orelse return .stale_handle;
    b.pointerDown();
    return .ok;
}

pub export fn gk_button_pointer_up(rt: ?*gk_runtime, h: u64) gk_status {
    const b = buttonOf(rt, h) orelse return .stale_handle;
    b.pointerUp();
    return .ok;
}

/// Advances by `dt`; `out_event` is what the host must do: none, holding (read `gk_button_progress`), held, or
/// repeat_click.
pub export fn gk_button_update(rt: ?*gk_runtime, h: u64, dt: f32, out_event: ?*gk_button_event) gk_status {
    const out_event_p = out_event orelse return core.nullArg(rt, "out_event");
    const b = buttonOf(rt, h) orelse return .stale_handle;
    out_event_p.* = b.update(dt);
    return .ok;
}

/// Hold progress, 0..1.
pub export fn gk_button_progress(rt: ?*gk_runtime, h: u64, out: ?*f32) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const b = buttonOf(rt, h) orelse return .stale_handle;
    out_p.* = b.progress;
    return .ok;
}

// ---- layout, tooltip, safe area -------------------------------------------------------------------------------------

/// Direction a tooltip grows from its anchor (-1, 0 or 1 per axis).
pub export fn gk_tooltip_direction(anchor: ?*const gk_vec2, tooltip_pivot_x: f32, out: ?*gk_ivec2) gk_status {
    const anchor_p = anchor orelse return core.nullArg(null, "anchor");
    const out_p = out orelse return core.nullArg(null, "out");
    out_p.* = ui.layout.tooltipDirection(anchor_p.*, tooltip_pivot_x);
    return .ok;
}

/// Where a tooltip goes: the offset from its anchor element and the final anchored position.
pub export fn gk_tooltip_place(in: ?*const gk_tooltip_input, out: ?*gk_tooltip_placement) gk_status {
    const in_p = in orelse return core.nullArg(null, "in");
    const out_p = out orelse return core.nullArg(null, "out");
    out_p.* = ui.layout.tooltipPlacement(in_p.*);
    return .ok;
}

/// Flips the anchor along the axis the tooltip grows on when it would overflow the parent.
pub export fn gk_tooltip_flip_anchor(anchor: ?*const gk_vec2, in: ?*const gk_tooltip_flip_input, out: ?*gk_vec2) gk_status {
    const anchor_p = anchor orelse return core.nullArg(null, "anchor");
    const in_p = in orelse return core.nullArg(null, "in");
    const out_p = out orelse return core.nullArg(null, "out");
    out_p.* = ui.layout.flipAnchorIfOverflow(anchor_p.*, in_p.*);
    return .ok;
}

/// Keeps an element inside its parent horizontally (left edge first, then right) and returns the corrected x.
pub export fn gk_layout_clamp_width(parent_width: f32, element_width: f32, position_x: f32, pivot: f32, padding: f32, multiplier: f32) f32 {
    return ui.layout.clampWidth(parent_width, element_width, position_x, pivot, padding, multiplier);
}

pub export fn gk_layout_clamp_height(parent_height: f32, element_height: f32, position_y: f32, pivot: f32, padding: f32, multiplier: f32) f32 {
    return ui.layout.clampHeight(parent_height, element_height, position_y, pivot, padding, multiplier);
}

/// Result of `gk_safe_area_normalize`.
pub const gk_safe_area_result = extern struct {
    /// The rect after the axis overrides.
    rect: gk_rect,
    anchors: gk_anchors,
    /// Zero when the host must leave the panel untouched (empty screen, negative or NaN anchor).
    apply: u8,
    reserved: [3]u8,
};

/// Simulated safe rect for an editor device (`device`: 0 none, 1 iPhone X, 2 iPhone XS Max, 3/4 Pixel 3 XL
/// landscape left/right). Normalised 0..1, except `none` and unknown devices, which give the pixel screen rect.
pub export fn gk_safe_area_simulation_rect(device: u8, portrait: u8, screen_width: i32, screen_height: i32, out: ?*gk_rect) gk_status {
    const out_p = out orelse return core.nullArg(null, "out");
    out_p.* = ui.safe_area.simulationRect(@enumFromInt(device), portrait != 0, screen_width, screen_height);
    return .ok;
}

/// Pixel safe rect -> anchors. A non-zero `conform_x` / `conform_y` keeps that axis of `rect`; otherwise the axis
/// spans the whole screen.
pub export fn gk_safe_area_normalize(rect: ?*const gk_rect, screen_width: i32, screen_height: i32, conform_x: u8, conform_y: u8, out: ?*gk_safe_area_result) gk_status {
    const rect_p = rect orelse return core.nullArg(null, "rect");
    const out_p = out orelse return core.nullArg(null, "out");
    const n = ui.safe_area.normalizeAnchors(rect_p.*, screen_width, screen_height, conform_x != 0, conform_y != 0);
    out_p.* = .{ .rect = n.rect, .anchors = n.anchors, .apply = @intFromBool(n.apply), .reserved = .{ 0, 0, 0 } };
    return .ok;
}

// ---- audio, easing --------------------------------------------------------------------------------------------------

/// `volume` (clamped to the range) -> dB: `20 * log10(progress)`, -80 at or below zero.
pub export fn gk_volume_to_db(volume: f32, range_min: f32, range_max: f32) f32 {
    return ui.audio.volumeToDb(volume, range_min, range_max);
}

/// `gk_volume_to_db` over 0..1.
pub export fn gk_volume_to_db01(volume: f32) f32 {
    return ui.audio.volumeToDb01(volume);
}

/// Inverse of `gk_volume_to_db01`: 0 at or below -80 dB.
pub export fn gk_db_to_volume01(db: f32) f32 {
    return ui.audio.dbToVolume01(db);
}

/// Easing curve at `t` (0..1; back and elastic overshoot by design). `ease` uses DOTween's numbering (1 linear,
/// 5 in_quad, 27 out_back, ...); unknown values evaluate as linear.
pub export fn gk_ease_evaluate(ease: u8, t: f32) f32 {
    return ui.motion.evaluate(@enumFromInt(ease), t);
}

// ---- tweens ---------------------------------------------------------------------------------------------------------

pub const gk_tween_id = extern struct {
    index: u32,
    generation: u32,
};

pub const gk_tween_params = extern struct {
    from: f32,
    to: f32,
    /// Seconds. <= 0 completes on the first tick after the delay.
    duration: f32,
    delay: f32,
    /// DOTween ease number (see `gk_ease_evaluate`).
    ease: u32,
    reserved: u32,
    /// Opaque host token returned in the completion event.
    user: u64,
};

pub const gk_tween_event = extern struct {
    id: gk_tween_id,
    user: u64,
    /// Final value.
    value: f32,
    reserved: u32,
};

/// Fixed number of simultaneous tweens per set.
pub const tween_capacity = 256;

/// Scalar tweens advanced by `dt`; the host applies the sampled value. A `u64` handle.
const TweenSet = ui.tween.Tweens(tween_capacity);
const TweensBox = struct { set: TweenSet };

fn destroyTweens(a: std.mem.Allocator, p: *anyopaque) void {
    a.destroy(@as(*TweensBox, @ptrCast(@alignCast(p))));
}

fn tweensOf(rt: ?*gk_runtime, h: u64) ?*TweenSet {
    const box = core.handleGet(TweensBox, rt, .tweens, h) orelse return null;
    return &box.set;
}

fn tweenIdIn(id: *const gk_tween_id) ui.tween.Id {
    return .{ .index = id.index, .generation = id.generation };
}

/// `out_handle` is 0 on failure.
pub export fn gk_tweens_create(rt: ?*gk_runtime, out_handle: ?*u64) gk_status {
    const out_handle_p = out_handle orelse return core.nullArg(rt, "out_handle");
    out_handle_p.* = 0;
    const r = core.runtimeOf(rt) orelse return .invalid_argument;
    const box = r.allocator.create(TweensBox) catch return core.oom(rt);
    box.* = .{ .set = TweenSet.init() };
    return core.handlePublish(r, rt, .tweens, box, destroyTweens, out_handle_p);
}

/// `stale_handle` for a destroyed or unknown handle (also on a second destroy).
pub export fn gk_tweens_destroy(rt: ?*gk_runtime, h: u64) gk_status {
    return core.handleDestroy(rt, .tweens, h);
}

/// Starts a tween. `capacity_exceeded` when 256 are active.
pub export fn gk_tweens_add(rt: ?*gk_runtime, h: u64, p: ?*const gk_tween_params, out_id: ?*gk_tween_id) gk_status {
    const p_p = p orelse return core.nullArg(rt, "p");
    const out_id_p = out_id orelse return core.nullArg(rt, "out_id");
    const set = tweensOf(rt, h) orelse return .stale_handle;
    const id = set.add(.{
        .from = p_p.from,
        .to = p_p.to,
        .duration = p_p.duration,
        .delay = p_p.delay,
        // Numbers above 255 are no ease at all: linear, as for any unknown number (never a wrapped one).
        .ease = if (p_p.ease > std.math.maxInt(u8)) .linear else @enumFromInt(@as(u8, @intCast(p_p.ease))),
        .user = p_p.user,
    }) catch return core.fail(rt, .capacity_exceeded, "tween set is full ({d})", .{tween_capacity});
    out_id_p.* = .{ .index = id.index, .generation = id.generation };
    return .ok;
}

/// Current sampled value. `stale_handle` for a finished, cancelled or unknown tween id (or tween set handle).
pub export fn gk_tweens_value(rt: ?*gk_runtime, h: u64, id: ?*const gk_tween_id, out: ?*f32) gk_status {
    const id_p = id orelse return core.nullArg(rt, "id");
    const out_p = out orelse return core.nullArg(rt, "out");
    const set = tweensOf(rt, h) orelse return .stale_handle;
    out_p.* = set.value(tweenIdIn(id_p)) orelse return .stale_handle;
    return .ok;
}

/// Stops without a completion event. `stale_handle` for a finished or unknown tween id.
pub export fn gk_tweens_cancel(rt: ?*gk_runtime, h: u64, id: ?*const gk_tween_id) gk_status {
    const id_p = id orelse return core.nullArg(rt, "id");
    const set = tweensOf(rt, h) orelse return .stale_handle;
    return if (set.cancel(tweenIdIn(id_p))) .ok else .stale_handle;
}

/// Snaps to the end value; the completion is reported on the next tick.
pub export fn gk_tweens_complete(rt: ?*gk_runtime, h: u64, id: ?*const gk_tween_id) gk_status {
    const id_p = id orelse return core.nullArg(rt, "id");
    const set = tweensOf(rt, h) orelse return .stale_handle;
    return if (set.complete(tweenIdIn(id_p))) .ok else .stale_handle;
}

/// Advances every active tween and writes up to `max_events` completions into `events` (a null `events` counts as
/// `max_events` 0); `out_count` is how many were written. A completion that does not fit is reported by the next
/// call.
pub export fn gk_tweens_tick(rt: ?*gk_runtime, h: u64, dt: f32, events: ?[*]gk_tween_event, max_events: usize, out_count: ?*usize) gk_status {
    const out_count_p = out_count orelse return core.nullArg(rt, "out_count");
    const set = tweensOf(rt, h) orelse return .stale_handle;
    var scratch: [tween_capacity]ui.tween.Event = undefined;
    const ev = events orelse {
        out_count_p.* = set.tick(dt, scratch[0..0]);
        return .ok;
    };
    const n = set.tick(dt, scratch[0..@min(max_events, scratch.len)]);
    for (scratch[0..n], 0..) |e, i| {
        ev[i] = .{ .id = .{ .index = e.id.index, .generation = e.id.generation }, .user = e.user, .value = e.value, .reserved = 0 };
    }
    out_count_p.* = n;
    return .ok;
}

pub export fn gk_tweens_active(rt: ?*gk_runtime, h: u64, out: ?*u32) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const set = tweensOf(rt, h) orelse return .stale_handle;
    out_p.* = set.active_count;
    return .ok;
}

// ---- Catmull-Rom path -----------------------------------------------------------------------------------------------

/// DOTween's open Catmull-Rom path with constant-speed sampling. A `u64` handle.
const PathBox = struct { path: ui.motion.CatmullRomPath };

fn destroyPath(a: std.mem.Allocator, p: *anyopaque) void {
    const box: *PathBox = @ptrCast(@alignCast(p));
    box.path.deinit(a);
    a.destroy(box);
}

fn pathOf(rt: ?*gk_runtime, h: u64) ?*ui.motion.CatmullRomPath {
    const box = core.handleGet(PathBox, rt, .path, h) orelse return null;
    return &box.path;
}

/// Builds a path from `start` through `waypoints`. `start` becomes the first point unless `waypoints[0]` is already
/// there; two points in total are needed (`invalid_argument` otherwise, also for a null `waypoints` with `count` > 0).
/// The waypoints are copied. `out_handle` is 0 on failure.
pub export fn gk_path_create(rt: ?*gk_runtime, start: ?*const gk_vec3, waypoints: ?[*]const gk_vec3, count: usize, out_handle: ?*u64) gk_status {
    const start_p = start orelse return core.nullArg(rt, "start");
    const out_handle_p = out_handle orelse return core.nullArg(rt, "out_handle");
    out_handle_p.* = 0;
    const r = core.runtimeOf(rt) orelse return .invalid_argument;
    const wp: []const gk_vec3 = if (waypoints) |p| p[0..count] else if (count == 0) &.{} else return core.fail(rt, .invalid_argument, "null waypoints with count {d}", .{count});
    const box = r.allocator.create(PathBox) catch return core.oom(rt);
    box.path = ui.motion.CatmullRomPath.init(r.allocator, start_p.*, wp) catch |e| {
        r.allocator.destroy(box);
        return switch (e) {
            error.OutOfMemory => core.oom(rt),
            error.InvalidArgument => core.fail(rt, .invalid_argument, "a path needs at least two points", .{}),
        };
    };
    return core.handlePublish(r, rt, .path, box, destroyPath, out_handle_p);
}

/// `stale_handle` for a destroyed or unknown handle (also on a second destroy).
pub export fn gk_path_destroy(rt: ?*gk_runtime, h: u64) gk_status {
    return core.handleDestroy(rt, .path, h);
}

/// Point at eased progress `t` (0 = start, 1 = last waypoint, clamped), at constant speed along the curve.
pub export fn gk_path_evaluate(rt: ?*gk_runtime, h: u64, t: f32, out: ?*gk_vec3) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const p = pathOf(rt, h) orelse return .stale_handle;
    out_p.* = p.evaluate(t);
    return .ok;
}

/// Number of points on the path (the start counts when it was prepended).
pub export fn gk_path_point_count(rt: ?*gk_runtime, h: u64, out: ?*usize) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const p = pathOf(rt, h) orelse return .stale_handle;
    out_p.* = p.points.len;
    return .ok;
}

/// Total arc length of the sampled curve.
pub export fn gk_path_length(rt: ?*gk_runtime, h: u64, out: ?*f32) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const p = pathOf(rt, h) orelse return .stale_handle;
    out_p.* = p.length;
    return .ok;
}

/// Progress at which the path passes through point `index`; 1 for an index past the end.
pub export fn gk_path_progress_at(rt: ?*gk_runtime, h: u64, index: usize, out: ?*f32) gk_status {
    const out_p = out orelse return core.nullArg(rt, "out");
    const p = pathOf(rt, h) orelse return .stale_handle;
    out_p.* = if (index >= p.points.len) 1 else p.normalizedDistanceAt(index);
    return .ok;
}

// ---- tests ----------------------------------------------------------------------------------------------------------

test "plain functions" {
    const cfg: gk_input_config = .{ .max_tap_distance = 10, .max_tap_time = 0.3, .min_swipe_distance = 50, .max_swipe_time = 0.5, .move_threshold = 4 };
    var kind: gk_input_type = undefined;
    try std.testing.expectEqual(gk_status.ok, gk_input_classify(3, 0.1, &cfg, &kind));
    try std.testing.expectEqual(gk_input_type.tap, kind);
    try std.testing.expectEqual(gk_status.ok, gk_input_classify(80, 0.2, &cfg, &kind));
    try std.testing.expectEqual(gk_input_type.swipe, kind);
    try std.testing.expectEqual(gk_status.ok, gk_input_classify(20, 0.2, &cfg, &kind));
    try std.testing.expectEqual(gk_input_type.drag, kind);
    try std.testing.expectEqual(gk_status.invalid_argument, gk_input_classify(20, 0.2, null, &kind));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_input_classify(20, 0.2, &cfg, null));
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), gk_ease_evaluate(5, 0.5), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), gk_ease_evaluate(200, 0.5), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), gk_volume_to_db01(1), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -80), gk_volume_to_db01(0), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), gk_db_to_volume01(0), 1e-6);
    var held: u8 = 0;
    var time: f32 = 0;
    try std.testing.expectEqual(@as(u8, 0), gk_button_repeat_advance(&time, &held, 0.2, 0.5));
    try std.testing.expectEqual(@as(f32, 0.05), gk_button_repeat_interval(0.06, 0.1));

    var rect: gk_rect = undefined;
    try expectOk(gk_safe_area_simulation_rect(1, 1, 1000, 2000, &rect));
    var res: gk_safe_area_result = undefined;
    try expectOk(gk_safe_area_normalize(&.{ .x = 0, .y = 100, .width = 1000, .height = 1800 }, 1000, 2000, 1, 1, &res));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_safe_area_normalize(null, 1000, 2000, 1, 1, &res));
    try std.testing.expectEqual(@as(u8, 1), res.apply);
    try std.testing.expectApproxEqAbs(@as(f32, 0.05), res.anchors.min_y, 1e-6);
    var dir: gk_ivec2 = undefined;
    try expectOk(gk_tooltip_direction(&.{ .x = 1, .y = 1 }, 0.5, &dir));
    try std.testing.expectEqual(@as(i32, 1), dir.x);
    try std.testing.expectEqual(gk_status.invalid_argument, gk_tooltip_direction(&.{ .x = 1, .y = 1 }, 0.5, null));
}

fn expectOk(st: gk_status) !void {
    try std.testing.expectEqual(gk_status.ok, st);
}

test "input tracker and button" {
    const rt = core.gk_runtime_create(null).?;
    defer core.gk_runtime_destroy(rt);
    const cfg: gk_input_config = .{ .max_tap_distance = 10, .max_tap_time = 0.3, .min_swipe_distance = 50, .max_swipe_time = 0.5, .move_threshold = 4, .long_press_time = 0.6 };
    var t: u64 = 0;
    try expectOk(gk_input_tracker_create(rt, &cfg, &t));
    var snap: gk_input_snapshot = undefined;
    try expectOk(gk_input_tracker_down(rt, t, &.{ .x = 0, .y = 0 }, 0, 0));
    try expectOk(gk_input_tracker_up(rt, t, &.{ .x = 1, .y = 0 }, 0.1, &snap));
    try std.testing.expectEqual(gk_input_type.tap, snap.type);
    try expectOk(gk_input_tracker_down(rt, t, &.{ .x = 0, .y = 0 }, 1, 0));
    var fired: u8 = 9;
    try expectOk(gk_input_tracker_poll_long_press(rt, t, 1.3, &fired));
    try std.testing.expectEqual(@as(u8, 0), fired);
    try expectOk(gk_input_tracker_poll_long_press(rt, t, 1.7, &fired));
    try std.testing.expectEqual(@as(u8, 1), fired);
    try expectOk(gk_input_tracker_up(rt, t, &.{ .x = 0, .y = 0 }, 1.8, &snap));
    try std.testing.expectEqual(gk_input_type.long_press, snap.type);

    var b: u64 = 0;
    try expectOk(gk_button_create(rt, 1, 0.1, 0.5, 0.3, 0.5, &b));
    try expectOk(gk_button_pointer_down(rt, b));
    var ev: gk_button_event = undefined;
    var prog: f32 = 0;
    try expectOk(gk_button_update(rt, b, 0.1, &ev));
    try std.testing.expectEqual(gk_button_event.holding, ev);
    try expectOk(gk_button_progress(rt, b, &prog));
    try std.testing.expectApproxEqAbs(@as(f32, 1) / 3, prog, 1e-5);
    try expectOk(gk_button_update(rt, b, 0.1, &ev));
    try std.testing.expectEqual(gk_button_event.holding, ev);
    try expectOk(gk_button_update(rt, b, 0.1, &ev));
    try std.testing.expectEqual(gk_button_event.held, ev);

    // Wrong kind, destroyed and double-destroyed handles are stale; a recycled slot has a new generation.
    try std.testing.expectEqual(gk_status.stale_handle, gk_button_progress(rt, t, &prog));
    try std.testing.expectEqual(gk_status.stale_handle, gk_input_tracker_destroy(rt, b));
    try expectOk(gk_input_tracker_destroy(rt, t));
    try std.testing.expectEqual(gk_status.stale_handle, gk_input_tracker_destroy(rt, t));
    try std.testing.expectEqual(gk_status.stale_handle, gk_input_tracker_down(rt, t, &.{ .x = 0, .y = 0 }, 0, 0));
    var t2: u64 = 0;
    try expectOk(gk_input_tracker_create(rt, &cfg, &t2));
    try std.testing.expect(t2 != t);
    try std.testing.expectEqual(gk_status.stale_handle, gk_input_tracker_destroy(rt, t));
    try std.testing.expectEqual(gk_status.stale_handle, gk_input_tracker_destroy(null, t2));
    // `b` and `t2` are freed by gk_runtime_destroy.
}

test "tweens and path" {
    const rt = core.gk_runtime_create(null).?;
    defer core.gk_runtime_destroy(rt);
    var set: u64 = 0;
    try expectOk(gk_tweens_create(rt, &set));
    var id: gk_tween_id = undefined;
    try expectOk(gk_tweens_add(rt, set, &.{ .from = 10, .to = 20, .duration = 1, .delay = 0, .ease = 1, .reserved = 0, .user = 7 }, &id));
    var v: f32 = 0;
    var ev: [4]gk_tween_event = undefined;
    var n: usize = 99;
    try expectOk(gk_tweens_tick(rt, set, 0.25, &ev, ev.len, &n));
    try std.testing.expectEqual(@as(usize, 0), n);
    try expectOk(gk_tweens_value(rt, set, &id, &v));
    try std.testing.expectApproxEqAbs(@as(f32, 12.5), v, 1e-5);
    try expectOk(gk_tweens_tick(rt, set, 1, &ev, ev.len, &n));
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(u64, 7), ev[0].user);
    try std.testing.expectEqual(gk_status.stale_handle, gk_tweens_value(rt, set, &id, &v));
    var active: u32 = 9;
    try expectOk(gk_tweens_active(rt, set, &active));
    try std.testing.expectEqual(@as(u32, 0), active);
    // An ease number above 255 is linear (it used to wrap: 261 -> 5, in_quad), and so is 1.
    var wrapped: gk_tween_id = undefined;
    try expectOk(gk_tweens_add(rt, set, &.{ .from = 10, .to = 20, .duration = 1, .delay = 0, .ease = 261, .reserved = 0, .user = 8 }, &wrapped));
    try expectOk(gk_tweens_tick(rt, set, 0.5, &ev, ev.len, &n));
    try expectOk(gk_tweens_value(rt, set, &wrapped, &v));
    try std.testing.expectApproxEqAbs(@as(f32, 15), v, 1e-5);
    try expectOk(gk_tweens_destroy(rt, set));
    try std.testing.expectEqual(gk_status.stale_handle, gk_tweens_tick(rt, set, 1, &ev, ev.len, &n));

    var path: u64 = 0;
    const pts = [_]gk_vec3{ .{ .x = 10, .y = 0, .z = 0 }, .{ .x = 20, .y = 10, .z = 0 } };
    try std.testing.expectEqual(gk_status.invalid_argument, gk_path_create(rt, &.{ .x = 0, .y = 0, .z = 0 }, &pts, 0, &path));
    try std.testing.expectEqual(gk_status.invalid_argument, gk_path_create(rt, &.{ .x = 0, .y = 0, .z = 0 }, null, 2, &path));
    try expectOk(gk_path_create(rt, &.{ .x = 0, .y = 0, .z = 0 }, &pts, pts.len, &path));
    var count: usize = 0;
    try expectOk(gk_path_point_count(rt, path, &count));
    try std.testing.expectEqual(@as(usize, 3), count);
    var p: gk_vec3 = undefined;
    try expectOk(gk_path_evaluate(rt, path, 0, &p));
    try std.testing.expectApproxEqAbs(@as(f32, 0), p.x, 1e-4);
    try expectOk(gk_path_evaluate(rt, path, 1, &p));
    try std.testing.expectApproxEqAbs(@as(f32, 20), p.x, 1e-3);
    var len: f32 = 0;
    try expectOk(gk_path_length(rt, path, &len));
    try std.testing.expect(len > 20);
    try expectOk(gk_path_destroy(rt, path));
    try std.testing.expectEqual(gk_status.stale_handle, gk_path_destroy(rt, path));
}

pub const meta = struct {
    pub const params = .{
        .gk_input_classify = .{"distance", "delta_time", "cfg", "out"},
        .gk_input_tracker_create = .{"rt", "cfg", "out_handle"},
        .gk_input_tracker_destroy = .{"rt", "h"},
        .gk_input_tracker_down = .{"rt", "h", "pos", "time", "handled"},
        .gk_input_tracker_move = .{"rt", "h", "pos", "time"},
        .gk_input_tracker_peek = .{"rt", "h", "pos", "time", "out"},
        .gk_input_tracker_up = .{"rt", "h", "pos", "time", "out"},
        .gk_input_tracker_cancel = .{"rt", "h"},
        .gk_input_tracker_poll_long_press = .{"rt", "h", "time", "out_fired"},
        .gk_input_tracker_is_moved = .{"rt", "h", "out_moved"},
        .gk_button_hold_advance = .{"holding_time", "dt", "required_time"},
        .gk_button_repeat_advance = .{"holding_time", "is_held", "dt", "threshold"},
        .gk_button_repeat_interval = .{"current", "factor"},
        .gk_button_create = .{"rt", "mode", "holding_interval", "decrease_factor", "required_time", "repeat_threshold", "out_handle"},
        .gk_button_destroy = .{"rt", "h"},
        .gk_button_pointer_down = .{"rt", "h"},
        .gk_button_pointer_up = .{"rt", "h"},
        .gk_button_update = .{"rt", "h", "dt", "out_event"},
        .gk_button_progress = .{"rt", "h", "out"},
        .gk_tooltip_direction = .{"anchor", "tooltip_pivot_x", "out"},
        .gk_tooltip_place = .{"in", "out"},
        .gk_tooltip_flip_anchor = .{"anchor", "in", "out"},
        .gk_layout_clamp_width = .{"parent_width", "element_width", "position_x", "pivot", "padding", "multiplier"},
        .gk_layout_clamp_height = .{"parent_height", "element_height", "position_y", "pivot", "padding", "multiplier"},
        .gk_safe_area_simulation_rect = .{"device", "portrait", "screen_width", "screen_height", "out"},
        .gk_safe_area_normalize = .{"rect", "screen_width", "screen_height", "conform_x", "conform_y", "out"},
        .gk_volume_to_db = .{"volume", "range_min", "range_max"},
        .gk_volume_to_db01 = .{"volume"},
        .gk_db_to_volume01 = .{"db"},
        .gk_ease_evaluate = .{"ease", "t"},
        .gk_tweens_create = .{"rt", "out_handle"},
        .gk_tweens_destroy = .{"rt", "h"},
        .gk_tweens_add = .{"rt", "h", "p", "out_id"},
        .gk_tweens_value = .{"rt", "h", "id", "out"},
        .gk_tweens_cancel = .{"rt", "h", "id"},
        .gk_tweens_complete = .{"rt", "h", "id"},
        .gk_tweens_tick = .{"rt", "h", "dt", "events", "max_events", "out_count"},
        .gk_tweens_active = .{"rt", "h", "out"},
        .gk_path_create = .{"rt", "start", "waypoints", "count", "out_handle"},
        .gk_path_destroy = .{"rt", "h"},
        .gk_path_evaluate = .{"rt", "h", "t", "out"},
        .gk_path_point_count = .{"rt", "h", "out"},
        .gk_path_length = .{"rt", "h", "out"},
        .gk_path_progress_at = .{"rt", "h", "index", "out"},
    };
    pub const docs = .{
        .gk_input_classify = "Classifies a finished press by travelled `distance` and `delta_time` (seconds): tap, swipe or drag.",
        .gk_input_tracker_create = "Creates a tracker with `cfg`. `out_handle` is 0 on failure.",
        .gk_input_tracker_destroy = "`stale_handle` for a destroyed or unknown handle (also on a second destroy).",
        .gk_input_tracker_down = "A press began at `pos`; `handled` (non-zero) when UI already consumed it.",
        .gk_input_tracker_peek = "Classification of the press so far, without ending it.",
        .gk_input_tracker_up = "Ends the press and classifies it (`long_press` for a still press that already fired `poll_long_press`).",
        .gk_input_tracker_poll_long_press = "`out_fired` is non-zero once per press, when the pointer has been held still for the configured long-press time.",
        .gk_input_tracker_is_moved = "`out_moved` is non-zero once the pointer travelled past the move threshold in the current press.",
        .gk_button_hold_advance = "Adds `dt` to `*holding_time` and returns progress (`holding_time / required_time`).",
        .gk_button_repeat_advance = "Non-zero once the hold crossed `threshold`; `*is_held` is the state to carry between calls (0 or 1).",
        .gk_button_repeat_interval = "`current * factor`, floored at 0.05 s.",
        .gk_button_create = "`mode` is a `gk_button_mode`; an unknown value is `single_press`. `out_handle` is 0 on failure.",
        .gk_button_destroy = "`stale_handle` for a destroyed or unknown handle (also on a second destroy).",
        .gk_button_update = "Advances by `dt`; `out_event` is what the host must do: none, holding (read `gk_button_progress`), held, or repeat_click.",
        .gk_button_progress = "Hold progress, 0..1.",
        .gk_tooltip_direction = "Direction a tooltip grows from its anchor (-1, 0 or 1 per axis).",
        .gk_tooltip_place = "Where a tooltip goes: the offset from its anchor element and the final anchored position.",
        .gk_tooltip_flip_anchor = "Flips the anchor along the axis the tooltip grows on when it would overflow the parent.",
        .gk_layout_clamp_width = "Keeps an element inside its parent horizontally (left edge first, then right) and returns the corrected x.",
        .gk_safe_area_simulation_rect = "Simulated safe rect for an editor device (`device`: 0 none, 1 iPhone X, 2 iPhone XS Max, 3/4 Pixel 3 XL landscape left/right). Normalised 0..1, except `none` and unknown devices, which give the pixel screen rect.",
        .gk_safe_area_normalize = "Pixel safe rect -> anchors. A non-zero `conform_x` / `conform_y` keeps that axis of `rect`; otherwise the axis spans the whole screen.",
        .gk_volume_to_db = "`volume` (clamped to the range) -> dB: `20 * log10(progress)`, -80 at or below zero.",
        .gk_volume_to_db01 = "`gk_volume_to_db` over 0..1.",
        .gk_db_to_volume01 = "Inverse of `gk_volume_to_db01`: 0 at or below -80 dB.",
        .gk_ease_evaluate = "Easing curve at `t` (0..1; back and elastic overshoot by design). `ease` uses DOTween's numbering (1 linear, 5 in_quad, 27 out_back, ...); unknown values evaluate as linear.",
        .gk_tweens_create = "`out_handle` is 0 on failure.",
        .gk_tweens_destroy = "`stale_handle` for a destroyed or unknown handle (also on a second destroy).",
        .gk_tweens_add = "Starts a tween. `capacity_exceeded` when 256 are active.",
        .gk_tweens_value = "Current sampled value. `stale_handle` for a finished, cancelled or unknown tween id (or tween set handle).",
        .gk_tweens_cancel = "Stops without a completion event. `stale_handle` for a finished or unknown tween id.",
        .gk_tweens_complete = "Snaps to the end value; the completion is reported on the next tick.",
        .gk_tweens_tick = "Advances every active tween and writes up to `max_events` completions into `events` (a null `events` counts as `max_events` 0); `out_count` is how many were written. A completion that does not fit is reported by the next call.",
        .gk_path_create = "Builds a path from `start` through `waypoints`. `start` becomes the first point unless `waypoints[0]` is already there; two points in total are needed (`invalid_argument` otherwise, also for a null `waypoints` with `count` > 0). The waypoints are copied. `out_handle` is 0 on failure.",
        .gk_path_destroy = "`stale_handle` for a destroyed or unknown handle (also on a second destroy).",
        .gk_path_evaluate = "Point at eased progress `t` (0 = start, 1 = last waypoint, clamped), at constant speed along the curve.",
        .gk_path_point_count = "Number of points on the path (the start counts when it was prepended).",
        .gk_path_length = "Total arc length of the sampled curve.",
        .gk_path_progress_at = "Progress at which the path passes through point `index`; 1 for an index past the end.",
    };
};
