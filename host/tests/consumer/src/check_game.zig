//! The GabKit 0.1.1 device check app (`zig build apk-check`, `check-distribute`; desktop `check-smoke`). A dev-profile game on
//! the engine App and `gk_touch` whose only job is to let `gk-ctl --adb` check every 0.1.1 host feature on a real phone: a
//! floating stick and two buttons (dash, haptic), the gesture exclusion of their regions, haptics, the 8 MB game thread
//! stack, World saves, a looping tone for the audio lifecycle, and a `check` query that reports all of it. The device
//! procedure is `CHECK.md`. It is test infrastructure, not a game: nothing here belongs in a consumer's rules.
const std = @import("std");
const host = @import("gk_host");
const engine = host.engine;
const touch = @import("gk_touch");
const parts = @import("gk_parts");

pub const panic = host.crash.panic;

comptime {
    engine.exportMobile(@This());
}

pub fn main(init: std.process.Init) !void {
    return engine.main(@This(), init);
}

const Vec2 = parts.Vec2;
const Color = @FieldType(engine.Frame, "clear");
const Agent = host.agent.Agent;

pub const config: engine.Config = .{
    .title = "GabKit check",
    .app_name = "gabkit-check",
    .app_version = "0.3.0-rc.1-check",
    .width = 360,
    .height = 640,
    .hz = 60,
    .fingers = .{ .ui_pointer = .captured },
};

/// Layout units are pixels of a 360-wide design; `viewportOf` scales them to the drawable.
const design_width = 360;
const design_height = 640;
const hero_radius = 12;

pub const sticks = [_]touch.StickDef{.{
    .zone = .{ .anchor = .bottom_left, .w = 170, .h = 320 },
    .rest = .{ .anchor = .bottom_left, .x = 90, .y = -90 },
    .max_radius = 50,
}};
pub const buttons = [_]touch.ButtonDef{
    .{ .at = .{ .anchor = .bottom_right, .x = -50, .y = -70 }, .radius = 34, .gate_on_empty = true },
    .{ .at = .{ .anchor = .bottom_right, .x = -140, .y = -70 }, .radius = 30 },
};
pub const layout: touch.Layout = .{ .sticks = &sticks, .buttons = &buttons };

const steer: parts.Steering = .{ .max_speed = 200, .max_force = 2000 };
const dash_distance = 60;
const dash_charges_max = 2;
const dash_recharge_seconds = 1.5;

pub const World = struct {
    /// What a save keeps (docs/world.md "Saves"): the dash counter and the hero.
    pub const save = .{ .hero, .dashes };
    pad: touch.Pad(sticks.len, buttons.len) = .{},
    hero: parts.Body = .{ .pos = .{ .x = 180, .y = 320 }, .radius = hero_radius },
    facing: Vec2 = .{ .x = 1 },
    dash_charges: u8 = dash_charges_max,
    dash_wait: f32 = 0,
    dashes: u32 = 0,
    denied: u32 = 0,
    haptic_presses: u32 = 0,
};

pub const Save = engine.save.WorldModule(World, .{ .version = 1 });

/// Device state the check reads and reports. It is not part of the simulation, so it lives here and not in the World.
const Runtime = struct {
    hc: ?*host.app.Context = null,
    saves: ?*engine.saves.State = null,
    mixer: ?*host.audio.Mixer = null,
    audio_error: ?[]const u8 = null,
    loaded_from_save: bool = false,
    load_error: ?[]const u8 = null,
    back_events: u32 = 0,
    ticks: u64 = 0,
    stack_kb: u32 = 0,
    stack_depth: u32 = 0,
    stack_runs: u32 = 0,
    /// The viewport the gesture exclusion was last set for, and how often it was set.
    exclusion_for: touch.Viewport = .{},
    exclusion_sets: u32 = 0,
    exclusion_error: ?[]const u8 = null,
};
var rt: Runtime = .{};

/// A quiet 441 Hz tone, one second at 22.05 kHz mono: a whole number of cycles, so the loop has no seam.
const tone_rate = 22_050;
var tone: [tone_rate]f32 = undefined;

fn viewportOf(pixels: [2]f32, safe: [4]f32) touch.Viewport {
    return .{ .size_px = pixels, .safe_px = safe, .unit_px = pixels[0] / design_width };
}

/// The play field in layout units: the design width and as tall as the drawable is at that unit.
fn arenaOf(vp: touch.Viewport) [2]f32 {
    if (!(vp.unit_px > 0)) return .{ design_width, design_height };
    return .{ vp.size_px[0] / vp.unit_px, vp.size_px[1] / vp.unit_px };
}

pub fn start(world: *World, ctx: *engine.Ctx) !void {
    rt = .{ .saves = ctx.get(engine.saves).?, .hc = engine.host(ctx) };
    world.pad.setCharges(0, world.dash_charges, 0);
    world.pad.setViewport(if (rt.hc) |hc|
        viewportOf(hc.metrics.pixels, hc.metrics.safe)
    else
        viewportOf(.{ design_width, design_height }, .{ 0, 0, 0, 0 }));
    const arena = arenaOf(world.pad.viewport);
    world.hero.pos = .{ .x = arena[0] / 2, .y = arena[1] / 2 };

    const saves = rt.saves.?;
    rt.loaded_from_save = saves.load(ctx) catch |err| blk: {
        std.log.warn("check: save not loaded: {s}", .{@errorName(err)});
        rt.load_error = @errorName(err);
        saves.clearLoadFailure(); // the check game accepts that the next save replaces it
        break :blk false;
    };

    const hc = rt.hc orelse return;
    try hc.agent.registerQuery("check", world, checkQuery);
    try hc.agent.registerAction("check.haptic", world, haptic_spec, hapticAction);
    try hc.agent.registerAction("check.oneshot", world, oneshot_spec, oneshotAction);
    try hc.agent.registerAction("check.stack", world, stack_spec, stackAction);
    try hc.agent.registerAction("check.assert", world, assert_spec, assertAction);
    startAudio(ctx);
}

fn startAudio(ctx: *engine.Ctx) void {
    const state = ctx.get(engine.audio).?;
    const mixer = state.open(.{ .clips = 1, .voices = 1 }) catch |err| {
        rt.audio_error = @errorName(err);
        return;
    };
    rt.mixer = mixer;
    for (&tone, 0..) |*s, i| s.* = 0.2 * @sin(2 * std.math.pi * 441 * @as(f32, @floatFromInt(i)) / tone_rate);
    const spec: host.sdl.SDL_AudioSpec = .{ .format = host.sdl.SDL_AUDIO_F32LE, .channels = 1, .freq = tone_rate };
    const clip = mixer.loadPcm(spec, std.mem.sliceAsBytes(&tone), .{}) catch |err| {
        rt.audio_error = @errorName(err);
        return;
    };
    _ = mixer.play(clip, .{ .volume = 0.1, .loop = true }) catch |err| {
        rt.audio_error = @errorName(err);
        return;
    };
    mixer.@"resume"() catch |err| {
        rt.audio_error = @errorName(err);
    };
}

pub fn event(world: *World, _: *engine.Ctx, ev: engine.Event) !void {
    switch (ev) {
        // Counted, not obeyed: whether the back swipe reached the game is part of the gesture exclusion check.
        .back => rt.back_events += 1,
        .resized => |m| world.pad.setViewport(viewportOf(m.pixels, m.safe)),
        .finger => |f| world.pad.feed(&layout, f),
        else => {},
    }
}

pub fn tick(world: *World, ctx: *engine.Ctx) !void {
    rt.ticks = ctx.ticks;
    const input = world.pad.sample(&layout, ctx.dt);
    const stick = input.sticks[0].value;
    if (stick.lenSq() > 0) world.facing = stick.normalized();

    if (world.dash_charges < dash_charges_max) {
        world.dash_wait -= ctx.dt;
        if (world.dash_wait <= 0) {
            world.dash_charges += 1;
            world.dash_wait = if (world.dash_charges < dash_charges_max) dash_recharge_seconds else 0;
        }
    }
    const dash = input.buttons[0];
    world.denied += dash.denied;
    for (0..dash.presses) |_| {
        if (world.dash_charges == 0) {
            world.denied += 1;
            continue;
        }
        if (world.dash_charges == dash_charges_max) world.dash_wait = dash_recharge_seconds;
        world.dash_charges -= 1;
        world.dashes += 1;
        world.hero.pos = world.hero.pos.add(world.facing.scale(dash_distance));
    }
    world.pad.setCharges(0, world.dash_charges, world.dash_wait / dash_recharge_seconds);

    // The haptic button cycles the four standard effects; haptics are device output, muted by the host in a replay.
    for (0..input.buttons[1].presses) |_| {
        world.haptic_presses += 1;
        host.haptics.play(1 + (world.haptic_presses - 1) % 4);
    }

    const desired = stick.scale(steer.max_speed);
    parts.steering.apply(steer, &world.hero, desired.sub(world.hero.vel).scale(10), ctx.dt);
    parts.body.step(&world.hero, ctx.dt);
    const arena = arenaOf(world.pad.viewport);
    world.hero.pos.x = std.math.clamp(world.hero.pos.x, hero_radius, arena[0] - hero_radius);
    world.hero.pos.y = std.math.clamp(world.hero.pos.y, hero_radius, arena[1] - hero_radius);

    excludeGestures(world);
}

/// The control regions go to the system as the back-gesture exclusion whenever the viewport (and with it the layout in
/// pixels) changes; the host clears them on a new drawable size, and the changed viewport sets them again here.
fn excludeGestures(world: *const World) void {
    const vp = world.pad.viewport;
    if (std.meta.eql(vp, rt.exclusion_for)) return;
    rt.exclusion_for = vp;
    var buf: [host.gestures.max_rects]touch.Rect = undefined;
    const regions = world.pad.controlRegions(&layout, &buf) catch |err| {
        rt.exclusion_error = @errorName(err);
        return;
    };
    host.gestures.setExclusion(regions) catch |err| {
        rt.exclusion_error = @errorName(err);
        return;
    };
    rt.exclusion_sets += 1;
}

pub fn draw(world: *const World, f: *engine.Frame) !void {
    f.clear = .{ .r = 22, .g = 26, .b = 38, .a = 255 };
    const vp = world.pad.viewport;
    const hc = engine.host(f.ctx);
    const safe: [4]f32 = if (hc) |c| c.metrics.safe else vp.safe_px;
    const strips = host.gestures.insets();
    const w = f.size[0];
    const h = f.size[1];
    const unit = if (vp.unit_px > 0) vp.unit_px else 1;

    // The back-gesture strips, tinted; the safe area, outlined.
    const strip: Color = .{ .r = 255, .g = 140, .b = 40, .a = 80 };
    try f.solid(0, 0, strips[0], h, strip);
    try f.solid(w - strips[2], 0, strips[2], h, strip);
    try f.solid(0, h - strips[3], w, strips[3], .{ .r = 255, .g = 140, .b = 40, .a = 40 });
    const edge: Color = .{ .r = 80, .g = 255, .b = 140, .a = 255 };
    const t = @max(2, unit * 0.75);
    const sx = safe[0];
    const sy = safe[1];
    const sw = w - safe[0] - safe[2];
    const sh = h - safe[1] - safe[3];
    try f.solid(sx, sy, sw, t, edge);
    try f.solid(sx, sy + sh - t, sw, t, edge);
    try f.solid(sx, sy, t, sh, edge);
    try f.solid(sx + sw - t, sy, t, sh, edge);

    const hero = world.hero.pos;
    try square(f, .{ .x = hero.x * unit, .y = hero.y * unit }, hero_radius * unit, .{ .r = 90, .g = 200, .b = 255, .a = 255 });

    const visual = world.pad.visual(&layout);
    const stick = visual.sticks[0];
    const idle: u8 = if (stick.pressed) 120 else 50;
    try square(f, stick.base, stick.radius, .{ .r = 255, .g = 255, .b = 255, .a = idle });
    try square(f, stick.knob, stick.radius * 0.4, .{ .r = 255, .g = 255, .b = 255, .a = idle + 60 });
    const dash = visual.buttons[0];
    try square(f, dash.center, dash.radius, .{ .r = 255, .g = if (dash.charges == 0) 80 else 200, .b = 80, .a = if (dash.pressed) 160 else 70 });
    const buzz = visual.buttons[1];
    try square(f, buzz.center, buzz.radius, .{ .r = 200, .g = 100, .b = 255, .a = if (buzz.pressed) 160 else 70 });

    // Held contacts, so a scripted finger or pinch shows in a shot.
    if (hc) |c| {
        const held = c.fingers.active();
        for (held.slice()) |finger| try square(f, .{ .x = finger.pos.x, .y = finger.pos.y }, 6 * unit, .{ .r = 255, .g = 255, .b = 255, .a = 200 });
    }

    // Status squares inside the safe area: audio (green running, orange paused, grey none), save written (green, red on an
    // error), loaded from a save (blue), and the low bits of the tick counter, which blink while the game runs.
    const cell = 10 * unit;
    var x = sx + 2 * t;
    const y = sy + 2 * t;
    const audio: Color = if (rt.mixer) |m|
        (if (m.isRunning()) .{ .r = 60, .g = 220, .b = 90, .a = 255 } else .{ .r = 255, .g = 160, .b = 40, .a = 255 })
    else
        .{ .r = 110, .g = 110, .b = 110, .a = 255 };
    try f.solid(x, y, cell, cell, audio);
    x += 1.5 * cell;
    const saves: Color = if (rt.saves) |s|
        (if (s.last_error != null) .{ .r = 230, .g = 60, .b = 60, .a = 255 } else if (s.written > 0) .{ .r = 60, .g = 220, .b = 90, .a = 255 } else .{ .r = 110, .g = 110, .b = 110, .a = 255 })
    else
        .{ .r = 110, .g = 110, .b = 110, .a = 255 };
    try f.solid(x, y, cell, cell, saves);
    x += 1.5 * cell;
    try f.solid(x, y, cell, cell, if (rt.loaded_from_save) .{ .r = 70, .g = 140, .b = 255, .a = 255 } else .{ .r = 110, .g = 110, .b = 110, .a = 255 });
    x += 2.5 * cell;
    const ticks = f.ctx.ticks;
    for (0..8) |bit| {
        const on = (ticks >> @intCast(bit)) & 1 == 1;
        try f.solid(x + @as(f32, @floatFromInt(bit)) * cell * 0.6, y, cell * 0.5, cell, if (on) .{ .r = 255, .g = 255, .b = 255, .a = 255 } else .{ .r = 60, .g = 66, .b = 80, .a = 255 });
    }
}

fn square(f: *engine.Frame, center: Vec2, radius: f32, color: Color) !void {
    try f.solid(center.x - radius, center.y - radius, 2 * radius, 2 * radius, color);
}

// -- Live commands and the `check` query ---------------------------------------------------------------------------

fn worldOf(userdata: ?*anyopaque) *const World {
    return @ptrCast(@alignCast(userdata.?));
}

fn writeOptionalName(w: *std.Io.Writer, name: ?[]const u8) !void {
    if (name) |n| try w.print("\"{s}\"", .{n}) else try w.writeAll("null");
}

/// `gk-ctl get check`: everything the device check reads, in one reply.
fn checkQuery(userdata: ?*anyopaque, w: *std.Io.Writer) anyerror!void {
    const world = worldOf(userdata);
    const vp = world.pad.viewport;
    try w.print("{{\"ticks\":{d},\"dashes\":{d},\"denied\":{d},\"haptic_presses\":{d},\"hero\":[{d:.1},{d:.1}],\"loaded_from_save\":{}", .{
        rt.ticks, world.dashes, world.denied, world.haptic_presses, world.hero.pos.x, world.hero.pos.y, rt.loaded_from_save,
    });
    try w.writeAll(",\"load_error\":");
    try writeOptionalName(w, rt.load_error);
    try w.writeAll(",\"saves\":{");
    if (rt.saves) |s| {
        try w.print("\"enabled\":{},\"written\":{d},\"last_ms\":{d:.1},\"last_error\":", .{ s.enabled, s.written, s.last_ms });
        try writeOptionalName(w, if (s.last_error) |err| @errorName(err) else null);
        try w.writeAll(",\"load_failed\":");
        try writeOptionalName(w, if (s.load_failed) |err| @errorName(err) else null);
    }
    try w.writeAll("},\"haptics\":");
    try host.haptics.query(null, w);
    const metrics_safe: [4]f32 = if (rt.hc) |hc| hc.metrics.safe else .{ 0, 0, 0, 0 };
    const strips = host.gestures.insets();
    try w.print(",\"safe\":[{d},{d},{d},{d}],\"gesture_insets\":[{d},{d},{d},{d}],\"gestures\":", .{
        metrics_safe[0], metrics_safe[1], metrics_safe[2], metrics_safe[3], strips[0], strips[1], strips[2], strips[3],
    });
    try host.gestures.query(null, w);
    try w.print(",\"exclusion\":{{\"sets\":{d},\"error\":", .{rt.exclusion_sets});
    try writeOptionalName(w, rt.exclusion_error);
    try w.print("}},\"back_events\":{d},\"frame_cap\":{d}", .{ rt.back_events, host.power.frameCap() });
    try w.print(",\"viewport\":{{\"size\":[{d},{d}],\"safe\":[{d},{d},{d},{d}],\"unit\":{d}}}", .{
        vp.size_px[0], vp.size_px[1], vp.safe_px[0], vp.safe_px[1], vp.safe_px[2], vp.safe_px[3], vp.unit_px,
    });
    try w.writeAll(",\"audio\":{\"open\":");
    try w.print("{},\"state\":\"{s}\",\"error\":", .{ rt.mixer != null, if (rt.mixer) |m| (if (m.isRunning()) "running" else "paused") else "none" });
    try writeOptionalName(w, rt.audio_error);
    try w.print("}},\"stack\":{{\"runs\":{d},\"last_kb\":{d},\"last_depth\":{d}}}", .{ rt.stack_runs, rt.stack_kb, rt.stack_depth });
    try w.print(",\"fingers_down\":{d}}}", .{if (rt.hc) |hc| hc.fingers.active().len else 0});
}

/// The numbers `check.assert` compares (booleans are 0 or 1). One snapshot of the same sources as the query.
const Probes = struct {
    ticks: f64,
    dashes: f64,
    denied: f64,
    haptic_presses: f64,
    hero_x: f64,
    hero_y: f64,
    loaded_from_save: f64,
    saves_written: f64,
    saves_failed: f64,
    haptics_requested: f64,
    haptics_performed: f64,
    haptics_dropped_rate: f64,
    haptics_dropped_muted: f64,
    haptics_dropped_unsupported: f64,
    haptics_failed: f64,
    safe_left: f64,
    safe_top: f64,
    safe_right: f64,
    safe_bottom: f64,
    gesture_left: f64,
    gesture_top: f64,
    gesture_right: f64,
    gesture_bottom: f64,
    gesture_spans_left: f64,
    gesture_spans_right: f64,
    exclusion_sets: f64,
    exclusion_failed: f64,
    frame_cap: f64,
    viewport_w: f64,
    viewport_h: f64,
    audio_open: f64,
    audio_running: f64,
    audio_failed: f64,
    stack_kb: f64,
    stack_depth: f64,
    back_events: f64,
    fingers_down: f64,
};

fn probes(world: *const World) Probes {
    const hc = rt.hc;
    const safe: [4]f32 = if (hc) |c| c.metrics.safe else .{ 0, 0, 0, 0 };
    const strips = host.gestures.insets();
    const applied = host.gestures.applied();
    const stats = host.haptics.stats();
    const saves_written: u32 = if (rt.saves) |s| s.written else 0;
    const saves_failed = if (rt.saves) |s| s.last_error != null else false;
    return .{
        .ticks = @floatFromInt(rt.ticks),
        .dashes = @floatFromInt(world.dashes),
        .denied = @floatFromInt(world.denied),
        .haptic_presses = @floatFromInt(world.haptic_presses),
        .hero_x = world.hero.pos.x,
        .hero_y = world.hero.pos.y,
        .loaded_from_save = flag(rt.loaded_from_save),
        .saves_written = @floatFromInt(saves_written),
        .saves_failed = flag(saves_failed),
        .haptics_requested = @floatFromInt(stats.requested),
        .haptics_performed = @floatFromInt(stats.performed),
        .haptics_dropped_rate = @floatFromInt(stats.dropped_rate),
        .haptics_dropped_muted = @floatFromInt(stats.dropped_muted),
        .haptics_dropped_unsupported = @floatFromInt(stats.dropped_unsupported),
        .haptics_failed = @floatFromInt(stats.failed),
        .safe_left = safe[0],
        .safe_top = safe[1],
        .safe_right = safe[2],
        .safe_bottom = safe[3],
        .gesture_left = strips[0],
        .gesture_top = strips[1],
        .gesture_right = strips[2],
        .gesture_bottom = strips[3],
        .gesture_spans_left = @floatFromInt(applied.left.slice().len),
        .gesture_spans_right = @floatFromInt(applied.right.slice().len),
        .exclusion_sets = @floatFromInt(rt.exclusion_sets),
        .exclusion_failed = flag(rt.exclusion_error != null),
        .frame_cap = @floatFromInt(host.power.frameCap()),
        .viewport_w = world.pad.viewport.size_px[0],
        .viewport_h = world.pad.viewport.size_px[1],
        .audio_open = flag(rt.mixer != null),
        .audio_running = flag(if (rt.mixer) |m| m.isRunning() else false),
        .audio_failed = flag(rt.audio_error != null),
        .stack_kb = @floatFromInt(rt.stack_kb),
        .stack_depth = @floatFromInt(rt.stack_depth),
        .back_events = @floatFromInt(rt.back_events),
        .fingers_down = @floatFromInt(if (hc) |c| c.fingers.active().len else 0),
    };
}

fn flag(on: bool) f64 {
    return if (on) 1 else 0;
}

const Op = enum { eq, ne, lt, le, gt, ge };

fn parseOp(text: []const u8) ?Op {
    const table = [_]struct { []const u8, Op }{
        .{ "==", .eq }, .{ "!=", .ne }, .{ "<=", .le }, .{ ">=", .ge }, .{ "<", .lt }, .{ ">", .gt },
    };
    for (table) |entry| if (std.mem.eql(u8, text, entry[0])) return entry[1];
    return null;
}

fn holds(op: Op, value: f64, expected: f64) bool {
    return switch (op) {
        .eq => value == expected,
        .ne => value != expected,
        .lt => value < expected,
        .le => value <= expected,
        .gt => value > expected,
        .ge => value >= expected,
    };
}

/// `check.assert NAME OP NUMBER`, for example `haptics_requested == 1`: the desktop smoke script's way to check a probe, since
/// a script `call` can only fail on an error reply. It logs the probe's value and fails when the comparison does not hold.
fn assertAction(userdata: ?*anyopaque, args: []const u8, w: *std.Io.Writer) anyerror!void {
    var words = std.mem.tokenizeAny(u8, std.mem.trim(u8, args, " \t\r\n\"{}"), " \t");
    const name = words.next() orelse return refuse(w, "check.assert needs NAME OP NUMBER");
    const op = parseOp(words.next() orelse return refuse(w, "check.assert needs NAME OP NUMBER")) orelse
        return refuse(w, "the operator is one of == != < <= > >=");
    const expected = std.fmt.parseFloat(f64, words.next() orelse return refuse(w, "check.assert needs NAME OP NUMBER")) catch
        return refuse(w, "the last word must be a number");
    const snapshot = probes(worldOf(userdata));
    inline for (@typeInfo(Probes).@"struct".field_names) |field_name| {
        if (std.mem.eql(u8, field_name, name)) {
            const value: f64 = @field(snapshot, field_name);
            std.log.info("check probe {s} = {d} (expected {s} {d})", .{ name, value, @tagName(op), expected });
            if (!holds(op, value, expected)) {
                var text: [160]u8 = undefined;
                const message = std.fmt.bufPrint(&text, "probe {s} is {d}, expected {s} {d}", .{ name, value, @tagName(op), expected }) catch "probe check failed";
                return Agent.writeFailure(w, "assertion_failed", message, "Read the value with gk-ctl get check.");
            }
            return w.print("{{\"ok\":true,\"probe\":\"{s}\",\"value\":{d}}}", .{ name, value });
        }
    }
    return refuse(w, "unknown probe name (the fields of Probes in check_game.zig)");
}

fn refuse(w: *std.Io.Writer, hint: []const u8) std.Io.Writer.Error!void {
    return Agent.writeFailure(w, "invalid_arg", "bad argument", hint);
}

/// The number in `args`, whether sent as `3`, `id=3` or `{"id":3}`.
fn parseArg(args: []const u8, key: []const u8) ?u32 {
    var text = std.mem.trim(u8, args, " \t\r\n{}");
    text = std.mem.trimStart(u8, text, "\"");
    if (std.mem.startsWith(u8, text, key)) text = std.mem.trimStart(u8, text[key.len..], "\" \t=:");
    return std.fmt.parseInt(u32, std.mem.trimEnd(u8, text, " \t"), 10) catch null;
}

const haptic_spec: Agent.Spec = .{
    .description = "Play a standard haptic effect through host.haptics (1 tick, 2 click, 3 heavy click, 4 double click).",
    .args = &.{.{ .name = "id", .type = "number", .required = true, .doc = "1 to 4." }},
    .example = "gk-ctl call check.haptic 3",
};

fn hapticAction(_: ?*anyopaque, args: []const u8, w: *std.Io.Writer) anyerror!void {
    const id = parseArg(args, "id") orelse return refuse(w, "Send an id from 1 to 4: check.haptic 3.");
    if (id < 1 or id > 4) return refuse(w, "The standard effects are 1 to 4.");
    host.haptics.play(id);
    const stats = host.haptics.stats();
    try w.print("{{\"ok\":true,\"id\":{d},\"requested\":{d},\"performed\":{d},\"dropped_rate\":{d},\"device\":\"{s}\"}}", .{
        id, stats.requested, stats.performed, stats.dropped_rate, @tagName(stats.device),
    });
}

const oneshot_spec: Agent.Spec = .{
    .description = "Play a one-shot vibration of MS milliseconds through host.haptics (the device default amplitude).",
    .args = &.{.{ .name = "ms", .type = "number", .required = true, .doc = "1 to 5000; the host cuts it to Config.haptics.max_ms." }},
    .example = "gk-ctl call check.oneshot 80",
};

fn oneshotAction(_: ?*anyopaque, args: []const u8, w: *std.Io.Writer) anyerror!void {
    const ms = parseArg(args, "ms") orelse return refuse(w, "Send milliseconds: check.oneshot 80.");
    if (ms < 1 or ms > 5000) return refuse(w, "Use 1 to 5000 ms.");
    host.haptics.oneShot(ms, null);
    const stats = host.haptics.stats();
    try w.print("{{\"ok\":true,\"ms\":{d},\"requested\":{d},\"performed\":{d},\"dropped_rate\":{d},\"device\":\"{s}\"}}", .{
        ms, stats.requested, stats.performed, stats.dropped_rate, @tagName(stats.device),
    });
}

/// 64 KB of locals per frame: a game thread with ART's old 1 MB stack overflows at about 15 frames, an 8 MB one has room for
/// the 96 frames of the largest request.
const stack_frame_kb = 64;
const stack_max_kb = 6144;

/// Recurses until `remaining_kb` is used up, touching every byte of each frame; returns the depth reached.
noinline fn burnStack(remaining_kb: u32, depth: u32) u32 {
    var locals: [stack_frame_kb * 1024]u8 = undefined;
    @memset(&locals, @truncate(depth));
    const reached = if (remaining_kb > stack_frame_kb) burnStack(remaining_kb - stack_frame_kb, depth + 1) else depth + 1;
    // The memory clobber makes the read below real, so the frame cannot be dropped or the recursion turned into a loop.
    std.mem.doNotOptimizeAway(&locals);
    return reached + (locals[depth % locals.len] -% @as(u8, @truncate(depth)));
}

const stack_spec: Agent.Spec = .{
    .description = "Recurse with 64 KB frames until KB kilobytes of the game thread's stack are used, and report the depth reached.",
    .args = &.{.{ .name = "kb", .type = "number", .required = true, .doc = "1 to 6144. 4096 passes on the 8 MB stack and overflows the old 1 MB one." }},
    .example = "gk-ctl call check.stack 4096",
};

fn stackAction(_: ?*anyopaque, args: []const u8, w: *std.Io.Writer) anyerror!void {
    const kb = parseArg(args, "kb") orelse return refuse(w, "Send kilobytes: check.stack 4096.");
    if (kb < 1 or kb > stack_max_kb) return refuse(w, "Use 1 to 6144 KB: the check must fit the 8 MB stack.");
    const depth = burnStack(kb, 0);
    rt.stack_kb = kb;
    rt.stack_depth = depth;
    rt.stack_runs += 1;
    try w.print("{{\"ok\":true,\"requested_kb\":{d},\"depth\":{d},\"frame_kb\":{d}}}", .{ kb, depth, stack_frame_kb });
}

const assert_spec: Agent.Spec = .{
    .description = "Compare a check probe: NAME OP NUMBER (== != < <= > >=). Fails the call when it does not hold.",
    .args = &.{.{ .name = "expression", .type = "string", .required = true, .doc = "For example: haptics_requested == 1." }},
    .example = "gk-ctl call check.assert 'dashes >= 1'",
};
