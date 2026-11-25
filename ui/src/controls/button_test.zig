//! U9 tests: button behaviours (hold to confirm, repeat), the feel profile and its cues, device switching, hit padding
//! through the controls, and the allocation rule. They run over the `Controls` screen of `testdata/`: Button (50, 25),
//! Plain (130, 25), Toggle (195, 25), B0 of the scroll view at (50, 225).
const std = @import("std");
const ui = @import("gk_ui");
const kit = @import("gk_ui_controls");
const base = @import("controls_test.zig");
const Rig = base.Rig;
const Event = kit.controls.Event;
const EventKind = kit.controls.EventKind;
const t = std.testing;

const hold_half: kit.controls.Behavior = .{ .hold_confirm = .{ .duration = 0.5 } };
const repeater: kit.controls.Behavior = .{ .repeat = .{ .delay = 0.4, .interval = 0.2, .accel = 0.5, .min = 0.06 } };

fn drain(rig: *Rig, out: []Event) []Event {
    var n: usize = 0;
    while (rig.c.poll()) |e| {
        if (n < out.len) out[n] = e;
        n += 1;
    }
    return out[0..@min(n, out.len)];
}

fn expectKinds(rig: *Rig, want: []const EventKind) !void {
    var buf: [128]Event = undefined;
    const got = drain(rig, &buf);
    var kinds: [128]EventKind = undefined;
    for (got, 0..) |e, i| kinds[i] = e.kind;
    try t.expectEqualSlices(EventKind, want, kinds[0..got.len]);
}

fn stepTimes(rig: *Rig, n: usize, dt: f32) !void {
    for (0..n) |_| try rig.c.step(dt);
}

fn scaleOf(rig: *Rig, path: []const u8) f32 {
    const rt = &rig.screen.runtime;
    return rt.nodes[rt.slot(rig.id(path)).?].paint.sx;
}

/// One frame of the host: the bank on (game dt, real dt), then the writes into the tree.
fn frame(rig: *Rig, bank: *ui.motion_bind.Motions, dt_game: f32, dt_real: f32) !void {
    _ = bank.step(dt_game, dt_real);
    _ = rig.screen.applyMotions();
    try rig.c.step(dt_real);
}

test "behavior: default tap, validation, kinds" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try t.expectEqual(kit.controls.Behavior.tap, c.behaviorOf(rig.id("Button")).?);
    try t.expectError(error.InvalidValue, c.setBehavior(rig.id("Button"), .{ .hold_confirm = .{ .duration = -1 } }));
    try t.expectError(error.InvalidValue, c.setBehavior(rig.id("Button"), .{ .repeat = .{ .interval = 0 } }));
    try t.expectError(error.InvalidValue, c.setBehavior(rig.id("Toggle"), hold_half));
    try t.expectError(error.UnknownNode, c.setBehavior(0xdead_beef, hold_half));
    try c.setBehavior(rig.id("Button"), hold_half);
    try t.expectEqual(hold_half, c.behaviorOf(rig.id("Button")).?);
    try rig.click(130, 25); // Plain still taps
    try expectKinds(&rig, &.{ .pressed, .clicked });
}

test "hold_confirm: progress every step, held once, no click on release" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try c.setBehavior(rig.id("Button"), hold_half);
    try c.pointerDown(1, 50, 25);
    try rig.next(.pressed, "Button");
    for (1..5) |i| {
        try c.step(0.1);
        const e = try rig.nextEvent(.hold_progress, "Button");
        try t.expectApproxEqAbs(@as(f32, @floatFromInt(i)) * 0.2, e.value, 1e-5);
    }
    try c.step(0.1);
    try t.expectEqual(@as(f32, 1), (try rig.nextEvent(.hold_progress, "Button")).value);
    try rig.next(.held, "Button");
    try rig.none();
    try rig.expectAlpha("Button", base.code(base.pushed, base.off));
    try c.step(0.3); // done: nothing more
    try c.pointerUp(1, 50, 25);
    try rig.none();
    try rig.expectAlpha("Button", base.code(base.enabled, base.off));
}

test "hold_confirm: an early release cancels with progress back to 0, a quick tap does nothing" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try c.setBehavior(rig.id("Button"), hold_half);
    try c.pointerDown(1, 50, 25);
    try c.step(0.2);
    try c.pointerUp(1, 50, 25);
    try expectKinds(&rig, &.{ .pressed, .hold_progress, .hold_progress, .hold_canceled, .canceled });
    try c.step(1); // nothing is running any more
    try rig.none();
    // a quick tap: no click, no hold
    try rig.click(50, 25);
    try expectKinds(&rig, &.{ .pressed, .hold_progress, .hold_canceled, .canceled });
}

test "hold_confirm: leaving the button, a taken-away pointer and a disabled button cancel" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try c.setBehavior(rig.id("Button"), hold_half);
    try c.pointerDown(1, 50, 25);
    try c.pointerMove(1, 300, 300);
    try expectKinds(&rig, &.{ .pressed, .hold_progress, .hold_canceled });
    try c.step(1);
    try rig.none(); // it does not resume
    try c.pointerMove(1, 50, 25);
    try c.step(1);
    try rig.none();
    try c.pointerUp(1, 50, 25);
    try expectKinds(&rig, &.{.canceled});

    try c.pointerDown(1, 50, 25);
    try c.step(0.1);
    try c.pointerCancel(1);
    try expectKinds(&rig, &.{ .pressed, .hold_progress, .hold_progress, .hold_canceled, .canceled });

    try c.pointerDown(1, 50, 25);
    try c.step(0.1);
    try c.setEnabled(rig.id("Button"), false);
    try c.step(0.1);
    try expectKinds(&rig, &.{ .pressed, .hold_progress, .hold_progress, .hold_canceled });
    try c.pointerUp(1, 50, 25);
    try expectKinds(&rig, &.{.canceled}); // the release of a press whose button went away
}

test "hold_confirm in a scroll view: a drag past the slop cancels it" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const b0 = "List/Clip/Inner/B0";
    try c.setBehavior(rig.id(b0), hold_half);
    try c.pointerDown(1, 50, 225);
    try c.step(0.1);
    try c.pointerMove(1, 50, 190);
    try c.pointerUp(1, 50, 190);
    try expectKinds(&rig, &.{ .pressed, .hold_progress, .hold_progress, .hold_canceled, .canceled });
}

/// Repeat events of one press held for `total` seconds in steps of `dt`: the indices of `repeated`, and whether the
/// press clicked first.
fn repeatRun(dt: f32, total: f32, indices: *[16]u32) !struct { n: usize, clicked: bool } {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try c.setBehavior(rig.id("Button"), repeater);
    try c.pointerDown(1, 50, 25);
    var clicked = false;
    var n: usize = 0;
    var elapsed: f32 = 0;
    while (elapsed + dt <= total) : (elapsed += dt) {
        try c.step(dt);
        while (c.poll()) |e| switch (e.kind) {
            .clicked => clicked = true,
            .repeated => {
                indices[n] = e.index;
                n += 1;
            },
            else => {},
        };
    }
    while (c.poll()) |e| if (e.kind == .clicked) {
        clicked = true;
    };
    return .{ .n = n, .clicked = clicked };
}

test "repeat: clicks on the press, repeats after the delay and speeds up, same for any step size" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try c.setBehavior(rig.id("Button"), repeater);
    try c.pointerDown(1, 50, 25);
    try expectKinds(&rig, &.{ .pressed, .clicked }); // at once
    try c.step(0.39);
    try rig.none();
    try c.step(0.02); // 0.41: first repeat at 0.4
    try t.expectEqual(@as(u32, 1), (try rig.nextEvent(.repeated, "Button")).index);
    try c.step(0.2); // 0.61: second at 0.6
    try t.expectEqual(@as(u32, 2), (try rig.nextEvent(.repeated, "Button")).index);
    try c.pointerUp(1, 50, 25);
    try rig.none(); // no click on release, no cancel
    try c.step(2);
    try rig.none();

    // 0.4, 0.6, 0.7, 0.76: four repeats by 0.78 whatever the steps (and one in a single stall of that length)
    var a: [16]u32 = undefined;
    var b: [16]u32 = undefined;
    var d: [16]u32 = undefined;
    const r1 = try repeatRun(1.0 / 60.0, 0.78, &a);
    const r2 = try repeatRun(1.0 / 240.0, 0.78, &b);
    const r3 = try repeatRun(0.78, 0.78, &d);
    try t.expectEqual(@as(usize, 4), r1.n);
    try t.expectEqual(@as(usize, 4), r2.n);
    try t.expectEqual(@as(usize, 4), r3.n);
    try t.expect(r1.clicked and r2.clicked and r3.clicked);
    try t.expectEqualSlices(u32, &.{ 1, 2, 3, 4 }, a[0..4]);
    try t.expectEqualSlices(u32, a[0..4], b[0..4]);
    try t.expectEqualSlices(u32, a[0..4], d[0..4]);
}

test "repeat in a scroll view: the first click waits, so a scroll drag does not click" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const b0 = "List/Clip/Inner/B0";
    try c.setBehavior(rig.id(b0), repeater);
    // a tap: one click on the release
    try rig.click(50, 225);
    try expectKinds(&rig, &.{ .pressed, .clicked });
    // a long press: the click comes with the delay, then the repeats
    try c.pointerDown(1, 50, 225);
    try c.step(0.3);
    try rig.next(.pressed, b0);
    try rig.none();
    try c.step(0.15);
    try expectKinds(&rig, &.{ .clicked, .repeated });
    try c.pointerUp(1, 50, 225);
    try rig.none();
    // a drag: pressed, then cancelled, never clicked
    try c.pointerDown(1, 50, 225);
    try c.pointerMove(1, 50, 190);
    try c.pointerUp(1, 50, 190);
    try expectKinds(&rig, &.{ .pressed, .canceled });
}

test "repeat: leaving the button stops it" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try c.setBehavior(rig.id("Button"), repeater);
    try c.pointerDown(1, 50, 25);
    try c.pointerMove(1, 300, 300);
    try c.step(2);
    try c.pointerUp(1, 300, 300);
    try expectKinds(&rig, &.{ .pressed, .clicked });
}

test "keyboard: Enter holds and repeats like a pointer, keyUp ends them" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try t.expect(try c.focus(rig.id("Button")));
    rig.c.clearEvents();
    try c.setBehavior(rig.id("Button"), hold_half);
    try t.expect(try c.key(.enter, .{}));
    try t.expect(try c.key(.enter, .{})); // the OS repeating the key does not begin again
    try rig.expectAlpha("Button", base.code(base.pushed, base.off));
    try c.step(0.25);
    try t.expect(try c.keyUp(.enter));
    try expectKinds(&rig, &.{ .pressed, .hold_progress, .hold_progress, .hold_canceled, .canceled });
    try t.expect(!try c.keyUp(.enter));

    try t.expect(try c.key(.space, .{}));
    try c.step(0.3);
    try c.step(0.3);
    _ = try c.keyUp(.space);
    try expectKinds(&rig, &.{ .pressed, .hold_progress, .hold_progress, .held });

    try c.setBehavior(rig.id("Button"), repeater);
    try t.expect(try c.key(.enter, .{}));
    try c.step(0.41);
    try c.step(0.2);
    _ = try c.keyUp(.enter);
    try c.step(2);
    try expectKinds(&rig, &.{ .pressed, .clicked, .repeated, .repeated });
    try rig.expectAlpha("Button", base.code(base.focused, base.off)); // keyboard focus shows

    // focus moving away ends a hold
    try c.setBehavior(rig.id("Button"), hold_half);
    try t.expect(try c.key(.enter, .{}));
    try c.step(0.1);
    try t.expect(try c.key(.tab, .{}));
    try c.step(1);
    var buf: [32]Event = undefined;
    var saw_cancel = false;
    for (drain(&rig, &buf)) |e| if (e.kind == .hold_canceled) {
        saw_cancel = true;
    };
    try t.expect(saw_cancel);
}

test "disabled: no press, no timing" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try c.setBehavior(rig.id("Button"), repeater);
    try c.setEnabled(rig.id("Button"), false);
    try c.pointerDown(1, 50, 25);
    try c.step(1);
    try c.pointerUp(1, 50, 25);
    try rig.none();
}

const press_ids: kit.controls.Feel = .{
    .hover = .{ .pose = .{ .scale = 1.1 }, .timing = .{ .duration = 0.1, .ease = .linear } },
    .press = .{ .pose = .{ .scale = 0.92 }, .timing = .{ .duration = 0.06, .ease = .out_quad } },
    .release = .{ .duration = 0.25, .ease = .out_back },
    .cues = .{
        .hover = .{ .sound = 1 },
        .press = .{ .sound = 2, .haptic = 20 },
        .click = .{ .sound = 3 },
        .held = .{ .haptic = 4 },
        .repeat = .{ .sound = 5 },
        .canceled = .{ .sound = 6 },
        .rejected = .{ .sound = 7, .haptic = 70 },
    },
};

test "feel: the press pose follows the motion, the release springs back, all on the real clock" {
    var bank = try ui.motion_bind.Motions.init(t.allocator, .{});
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer bank.deinit(t.allocator);
    defer rig.deinit();
    const c = &rig.c;
    c.setMotions(&bank);
    const feel: kit.controls.Feel = .standard;
    try c.setFeel(rig.id("Button"), &feel);
    try t.expectEqual(@as(f32, 1), scaleOf(&rig, "Button"));
    try c.pointerDown(1, 50, 25);
    // game time stopped (a pause): the feel still runs on the real clock
    try frame(&rig, &bank, 0, 0.03);
    try t.expect(scaleOf(&rig, "Button") < 0.99 and scaleOf(&rig, "Button") > 0.92);
    try frame(&rig, &bank, 0, 0.05);
    try t.expectApproxEqAbs(@as(f32, 0.92), scaleOf(&rig, "Button"), 1e-4);
    try c.pointerUp(1, 50, 25);
    var peak: f32 = 0;
    for (0..30) |_| {
        try frame(&rig, &bank, 0, 0.01);
        peak = @max(peak, scaleOf(&rig, "Button"));
    }
    try t.expect(peak > 1.0); // out_back overshoots
    try t.expectApproxEqAbs(@as(f32, 1), scaleOf(&rig, "Button"), 1e-4);
    try t.expectEqual(@as(usize, 0), c.feel_dropped);
    // removing it
    try c.pointerDown(1, 50, 25);
    try frame(&rig, &bank, 0, 0.1);
    try c.setFeel(rig.id("Button"), null);
    try frame(&rig, &bank, 0, 0.01);
    try t.expectEqual(@as(f32, 1), scaleOf(&rig, "Button"));
}

test "hold and repeat timing run on the dt given to step, not on the game clock" {
    var bank = try ui.motion_bind.Motions.init(t.allocator, .{});
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer bank.deinit(t.allocator);
    defer rig.deinit();
    const c = &rig.c;
    c.setMotions(&bank);
    try c.setBehavior(rig.id("Button"), hold_half);
    try c.pointerDown(1, 50, 25);
    for (0..6) |_| try frame(&rig, &bank, 0, 0.1); // paused game
    var buf: [16]Event = undefined;
    const got = drain(&rig, &buf);
    try t.expectEqual(EventKind.held, got[got.len - 1].kind);
}

test "device: hover reactions only for a mouse, chosen from the last input" {
    var bank = try ui.motion_bind.Motions.init(t.allocator, .{});
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{ .device = .touch, .auto_device = true });
    defer bank.deinit(t.allocator);
    defer rig.deinit();
    const c = &rig.c;
    c.setMotions(&bank);
    try c.setFeel(rig.id("Button"), &press_ids);
    // a finger: pressing shows the press pose, there is no hover pose before or after
    try c.pointerDownAs(.touch, 1, 50, 25);
    try frame(&rig, &bank, 1, 0.1);
    try t.expectApproxEqAbs(@as(f32, 0.92), scaleOf(&rig, "Button"), 1e-4);
    try c.pointerUp(1, 50, 25);
    for (0..40) |_| try frame(&rig, &bank, 1, 0.01);
    try t.expectApproxEqAbs(@as(f32, 1), scaleOf(&rig, "Button"), 1e-4);
    // a mouse moves over it: the hover call switches the device and the hover pose shows
    try c.hover(50, 25);
    try frame(&rig, &bank, 1, 0.2);
    try t.expectApproxEqAbs(@as(f32, 1.1), scaleOf(&rig, "Button"), 1e-4);
    try c.hoverLeave();
    try frame(&rig, &bank, 1, 0.2);
    try t.expectApproxEqAbs(@as(f32, 1), scaleOf(&rig, "Button"), 1e-4);
    // and touch again: no hover pose however the pointer moves
    try c.pointerDownAs(.touch, 1, 50, 25);
    try c.pointerUp(1, 50, 25);
    try c.pointerMove(1, 50, 25);
    for (0..40) |_| try frame(&rig, &bank, 1, 0.01);
    try t.expectApproxEqAbs(@as(f32, 1), scaleOf(&rig, "Button"), 1e-4);

    // without auto_device a touch config ignores hover completely
    var rig2: Rig = undefined;
    try rig2.init(t.allocator, .{ .device = .touch });
    defer rig2.deinit();
    rig2.c.setMotions(&bank);
    try rig2.c.setFeel(rig2.id("Button"), &press_ids);
    try rig2.c.hover(50, 25);
    try frame(&rig2, &bank, 1, 0.2);
    try t.expectEqual(@as(f32, 1), scaleOf(&rig2, "Button"));
}

test "cues: ids come out as events in the order of the triggers, nothing without ids" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    try c.setFeel(rig.id("Button"), &press_ids); // no bank: the cues still come
    try c.hover(50, 25);
    var buf: [16]Event = undefined;
    var got = drain(&rig, &buf);
    try t.expectEqual(@as(usize, 1), got.len);
    try t.expectEqual(EventKind.cue, got[0].kind);
    try t.expectEqual(kit.controls.Cue.hover, got[0].cue);
    try t.expectEqual(@as(u32, 1), got[0].sound);
    try t.expectEqual(rig.id("Button"), got[0].node);

    try rig.click(50, 25);
    got = drain(&rig, &buf);
    try t.expectEqual(@as(usize, 4), got.len);
    try t.expectEqual(EventKind.pressed, got[0].kind);
    try t.expectEqual(kit.controls.Cue.press, got[1].cue);
    try t.expectEqual(@as(u32, 20), got[1].haptic);
    try t.expectEqual(EventKind.clicked, got[2].kind);
    try t.expectEqual(kit.controls.Cue.click, got[3].cue);

    try c.pointerDown(1, 50, 25); // released elsewhere
    try c.pointerUp(1, 230, 300);
    got = drain(&rig, &buf);
    try t.expectEqual(kit.controls.Cue.canceled, got[got.len - 1].cue);

    try c.setBehavior(rig.id("Button"), hold_half);
    try c.pointerDown(1, 50, 25);
    try stepTimes(&rig, 5, 0.1);
    try c.pointerUp(1, 50, 25);
    got = drain(&rig, &buf);
    var held_cue = false;
    for (got) |e| if (e.kind == .cue and e.cue == .held) {
        held_cue = true;
        try t.expectEqual(@as(u32, 4), e.haptic);
    };
    try t.expect(held_cue);

    try c.setBehavior(rig.id("Button"), repeater);
    try c.pointerDown(1, 50, 25);
    try c.step(0.45);
    try c.pointerUp(1, 50, 25);
    got = drain(&rig, &buf);
    var repeat_cue = false;
    for (got) |e| if (e.kind == .cue and e.cue == .repeat) {
        repeat_cue = true;
    };
    try t.expect(repeat_cue);

    try c.setEnabled(rig.id("Button"), false);
    rig.c.clearEvents();
    try c.pointerDown(1, 50, 25);
    got = drain(&rig, &buf);
    try t.expectEqual(@as(usize, 1), got.len);
    try t.expectEqual(kit.controls.Cue.rejected, got[0].cue);
    try t.expectEqual(@as(u32, 70), got[0].haptic);

    // a feel with no ids raises none
    const quiet: kit.controls.Feel = .standard;
    try c.setEnabled(rig.id("Button"), true);
    try c.setFeel(rig.id("Button"), &quiet);
    rig.c.clearEvents();
    try rig.click(50, 25);
    try expectKinds(&rig, &.{ .pressed, .clicked });
}

test "hit padding: a small button takes presses in its padding through the controls" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    // Button is 80 x 30 at (10, 10): a press 8 px to its left misses...
    try rig.click(5, 25);
    try rig.none();
    try rig.screen.node(rig.id("Button")).set(.hit_padding, .{ 10, 10 });
    try rig.click(5, 25);
    try expectKinds(&rig, &.{ .pressed, .clicked });
    try t.expectEqual(@as(?ui.host.Id, rig.id("Button")), try c.controlAt(5, 5));
    // the layout did not move
    try t.expectEqual(@as(f32, 10), (try rig.screen.read(rig.id("Button"))).rect.x);
}

test "no allocation in behaviours, feel and cues once set up" {
    var bank = try ui.motion_bind.Motions.init(t.allocator, .{});
    var counter = std.testing.FailingAllocator.init(t.allocator, .{});
    var rig: Rig = undefined;
    try rig.init(counter.allocator(), .{ .device = .mouse, .auto_device = true });
    defer bank.deinit(t.allocator);
    defer rig.deinit();
    const c = &rig.c;
    c.setMotions(&bank);
    try c.setFeel(rig.id("Button"), &press_ids);
    try c.setFeel(rig.id("Plain"), &press_ids);
    try c.setBehavior(rig.id("Plain"), repeater);
    try c.setBehavior(rig.id("Button"), hold_half);
    try t.expect(try c.focus(rig.id("Button")));
    const before = counter.alloc_index;
    const bytes = counter.allocated_bytes;
    for (0..3) |_| {
        try c.hover(50, 25);
        try c.pointerDownAs(.mouse, 1, 50, 25);
        for (0..8) |_| try frame(&rig, &bank, 0.016, 0.016);
        try c.pointerUp(1, 50, 25);
        try c.pointerDownAs(.mouse, 1, 130, 25);
        for (0..60) |_| try frame(&rig, &bank, 0.016, 0.016);
        try c.pointerMove(1, 300, 300);
        try c.pointerUp(1, 300, 300);
        _ = try c.key(.enter, .{});
        for (0..4) |_| try frame(&rig, &bank, 0.016, 0.016);
        _ = try c.keyUp(.enter);
        _ = bank.pollEvent();
        while (c.poll()) |_| {}
        try c.hoverLeave();
    }
    try t.expectEqual(before, counter.alloc_index);
    try t.expectEqual(bytes, counter.allocated_bytes);
}

fn tintOf(rig: *Rig, path: []const u8) ui.draw.Color {
    const rt = &rig.screen.runtime;
    return rt.nodes[rt.slot(rig.id(path)).?].paint.tint;
}

fn focusedHold(rig: *Rig, path: []const u8) !void {
    try rig.c.setBehavior(rig.id(path), hold_half);
    try t.expect(try rig.c.focus(rig.id(path)));
    rig.c.clearEvents();
    try t.expect(try rig.c.key(.enter, .{}));
}

test "forget: a keyboard hold follows its button to its new index" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try focusedHold(&rig, "Plain");
    try rig.next(.pressed, "Plain");
    // Button comes before Plain: the list compacts, the press must not move to another control.
    try c.forget(rig.id("Button"));
    try rig.none();
    try c.step(0.3);
    try rig.next(.hold_progress, "Plain");
    try c.step(0.3);
    try rig.next(.hold_progress, "Plain");
    try rig.next(.held, "Plain");
    try t.expect(try c.keyUp(.enter));
    try rig.none();
}

test "forget: a keyboard hold on the forgotten button ends with the cancel events" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try focusedHold(&rig, "Button");
    try rig.next(.pressed, "Button");
    try c.forget(rig.id("Button"));
    try expectKinds(&rig, &.{ .focus_changed, .hold_progress, .hold_canceled, .canceled });
    try t.expectEqual(@as(?u32, null), c.kb_ci);
    try c.step(1);
    try rig.none();
    try t.expect(!try c.keyUp(.enter));
    // the last control forgotten: no index is left dangling
    try c.forget(rig.id("Toggle"));
    try c.forget(rig.id("Plain"));
}

test "forget: a pointer hold ends with the hold's cancel events, and nothing follows a confirmed hold" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try c.setBehavior(rig.id("Button"), hold_half);
    try c.pointerDown(1, 50, 25);
    try c.step(0.2);
    c.clearEvents();
    try c.forget(rig.id("Button"));
    try expectKinds(&rig, &.{ .hold_progress, .hold_canceled, .canceled });
    try c.pointerUp(1, 50, 25);
    try rig.none();

    try c.setBehavior(rig.id("Plain"), hold_half);
    try c.pointerDown(1, 130, 25);
    try c.step(0.6);
    c.clearEvents();
    try c.forget(rig.id("Plain"));
    try rig.none();
}

test "rebind: a keyboard hold does not survive into the new list" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try focusedHold(&rig, "Button");
    try c.rebind();
    try t.expectEqual(@as(?u32, null), c.kb_ci);
    try rig.next(.focus_changed, "Button"); // the focus is kept, the press is not
    try c.step(1);
    try rig.none();
    try t.expect(!try c.keyUp(.enter));
}

test "keyboard: a button a pointer holds is not pressed a second time" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try c.setBehavior(rig.id("Button"), hold_half);
    try t.expect(try c.focus(rig.id("Button")));
    c.clearEvents();
    try c.pointerDown(1, 50, 25);
    _ = try c.key(.space, .{});
    try c.step(0.6);
    var buf: [64]Event = undefined;
    var pressed: usize = 0;
    var held: usize = 0;
    for (drain(&rig, &buf)) |e| {
        if (e.kind == .pressed) pressed += 1;
        if (e.kind == .held) held += 1;
    }
    try t.expectEqual(@as(usize, 1), pressed);
    try t.expectEqual(@as(usize, 1), held);
    try t.expect(!try c.keyUp(.space));
    try c.pointerUp(1, 50, 25);
    try rig.none();
}

test "setBehavior mid-press: the old behaviour's cancel events, then nothing; the same value is a no-op" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    // tap -> repeat: no clicks from a half-made press
    try c.pointerDown(1, 50, 25);
    try c.setBehavior(rig.id("Button"), repeater);
    try c.step(1);
    try c.pointerUp(1, 50, 25);
    try expectKinds(&rig, &.{ .pressed, .canceled });
    // hold -> tap
    try c.setBehavior(rig.id("Button"), hold_half);
    try c.pointerDown(1, 50, 25);
    try c.step(0.2);
    c.clearEvents();
    try c.setBehavior(rig.id("Button"), hold_half); // unchanged: the hold goes on
    try rig.none();
    try c.setBehavior(rig.id("Button"), .tap);
    try expectKinds(&rig, &.{ .hold_progress, .hold_canceled, .canceled });
    try c.step(1);
    try c.pointerUp(1, 50, 25);
    try rig.none();
    // a keyboard hold ends the same way
    try focusedHold(&rig, "Button");
    try c.setBehavior(rig.id("Button"), repeater);
    try t.expectEqual(@as(?u32, null), c.kb_ci);
}

test "feel: a forgotten button's node returns to rest" {
    var bank = try ui.motion_bind.Motions.init(t.allocator, .{});
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer bank.deinit(t.allocator);
    defer rig.deinit();
    const c = &rig.c;
    c.setMotions(&bank);
    const feel: kit.controls.Feel = .standard;
    try c.setFeel(rig.id("Button"), &feel);
    try c.pointerDown(1, 50, 25);
    try frame(&rig, &bank, 0, 0.1);
    try t.expectApproxEqAbs(@as(f32, 0.92), scaleOf(&rig, "Button"), 1e-4);
    try c.forget(rig.id("Button"));
    try t.expectEqual(@as(f32, 1), scaleOf(&rig, "Button"));
    try c.pointerUp(1, 50, 25);
    for (0..30) |_| try frame(&rig, &bank, 0, 0.016);
    try t.expectEqual(@as(f32, 1), scaleOf(&rig, "Button"));
}

test "feel: a full bank does not leave the node mid-pose" {
    var bank = try ui.motion_bind.Motions.init(t.allocator, .{ .capacity = 1, .event_capacity = 8 });
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer bank.deinit(t.allocator);
    defer rig.deinit();
    const c = &rig.c;
    c.setMotions(&bank);
    const feel: kit.controls.Feel = .standard;
    try c.setFeel(rig.id("Button"), &feel);
    try c.pointerDown(1, 50, 25);
    try frame(&rig, &bank, 0, 0.03);
    // a second motion takes the only slot while the press tween runs: the release cannot retarget
    try c.pointerUp(1, 50, 25);
    for (0..60) |_| try frame(&rig, &bank, 0, 0.016);
    try t.expectEqual(@as(f32, 1), scaleOf(&rig, "Button"));
    try t.expect(c.feel_dropped > 0);
}

test "feel: a hot reload during a press puts the node at rest" {
    var bank = try ui.motion_bind.Motions.init(t.allocator, .{});
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer bank.deinit(t.allocator);
    defer rig.deinit();
    const c = &rig.c;
    c.setMotions(&bank);
    const feel: kit.controls.Feel = .standard;
    try c.setFeel(rig.id("Button"), &feel);
    try c.pointerDown(1, 50, 25);
    try frame(&rig, &bank, 0, 0.03);
    try t.expect(scaleOf(&rig, "Button") < 0.99);
    try c.rebind();
    try t.expectEqual(@as(f32, 1), scaleOf(&rig, "Button"));
    for (0..30) |_| try frame(&rig, &bank, 0, 0.016);
    try t.expectEqual(@as(f32, 1), scaleOf(&rig, "Button"));
    // the feel still works after the reload
    try c.pointerDown(1, 50, 25);
    try frame(&rig, &bank, 0, 0.1);
    try t.expectApproxEqAbs(@as(f32, 0.92), scaleOf(&rig, "Button"), 1e-4);
}

test "feel: poses compose on the rest pose the game set, and setFeelRest moves it" {
    var bank = try ui.motion_bind.Motions.init(t.allocator, .{});
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer bank.deinit(t.allocator);
    defer rig.deinit();
    const c = &rig.c;
    c.setMotions(&bank);
    const grey: ui.draw.Color = .{ .r = 128, .g = 128, .b = 128, .a = 255 };
    try rig.screen.node(rig.id("Button")).setPaintTransform(.{ .sx = 1.2, .sy = 1.2, .dx = 3, .tint = grey });
    const feel: kit.controls.Feel = .standard;
    try c.setFeel(rig.id("Button"), &feel);
    // the rest pose is the game's paint, not the identity
    try c.pointerDown(1, 50, 25);
    for (0..10) |_| try frame(&rig, &bank, 0, 0.016);
    try t.expectApproxEqAbs(@as(f32, 1.2 * 0.92), scaleOf(&rig, "Button"), 1e-4);
    try c.pointerUp(1, 50, 25);
    for (0..40) |_| try frame(&rig, &bank, 0, 0.016);
    try t.expectApproxEqAbs(@as(f32, 1.2), scaleOf(&rig, "Button"), 1e-4);
    try t.expectEqual(grey, tintOf(&rig, "Button"));
    try t.expectEqual(@as(f32, 3), rig.screen.runtime.nodes[rig.screen.runtime.slot(rig.id("Button")).?].paint.dx);
    // the game changes the rest pose (unaffordable: dim and small)
    try c.setFeelRest(rig.id("Button"), .{ .scale = 0.5, .offset = .{ 3, 0 }, .tint = .{ .r = 64, .g = 64, .b = 64, .a = 255 } });
    for (0..20) |_| try frame(&rig, &bank, 0, 0.016);
    try t.expectApproxEqAbs(@as(f32, 0.5), scaleOf(&rig, "Button"), 1e-4);
    try t.expectEqual(@as(u8, 64), tintOf(&rig, "Button").r);
    try c.pointerDown(1, 50, 25);
    for (0..10) |_| try frame(&rig, &bank, 0, 0.016);
    try t.expectApproxEqAbs(@as(f32, 0.46), scaleOf(&rig, "Button"), 1e-4);
    try c.pointerUp(1, 50, 25);
    // removing the feel returns the node to its rest pose
    try c.setFeel(rig.id("Button"), null);
    try t.expectEqual(@as(f32, 0.5), scaleOf(&rig, "Button"));
    try t.expectError(error.InvalidValue, c.setFeelRest(rig.id("Button"), .{}));
}

test "feel: validation, and swapping feels raises no hover cue" {
    var bank = try ui.motion_bind.Motions.init(t.allocator, .{});
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{ .device = .mouse, .auto_device = true });
    defer bank.deinit(t.allocator);
    defer rig.deinit();
    const c = &rig.c;
    c.setMotions(&bank);
    const nan = std.math.nan(f32);
    const id = rig.id("Button");
    try t.expectError(error.InvalidValue, c.setFeel(id, &.{ .press = .{ .pose = .{ .scale = 0 } } }));
    try t.expectError(error.InvalidValue, c.setFeel(id, &.{ .press = .{ .pose = .{ .scale = nan } } }));
    try t.expectError(error.InvalidValue, c.setFeel(id, &.{ .hover = .{ .pose = .{ .rotation = nan } } }));
    try t.expectError(error.InvalidValue, c.setFeel(id, &.{ .press = .{ .timing = .{ .duration = -1 } } }));
    try t.expectError(error.InvalidValue, c.setFeel(id, &.{ .release = .{ .duration = nan } }));
    try t.expectError(error.InvalidValue, c.setFeelRest(id, .{ .scale = 0 }));

    const hovering: kit.controls.Feel = .{ .hover = .{ .pose = .{ .scale = 1.1 } }, .cues = .{ .hover = .{ .sound = 9 } } };
    try c.hover(50, 25);
    c.clearEvents();
    try c.setFeel(id, &hovering); // the mouse is already over the button: not an arrival
    try rig.none();
    for (0..20) |_| try frame(&rig, &bank, 0, 0.016);
    try t.expectApproxEqAbs(@as(f32, 1.1), scaleOf(&rig, "Button"), 1e-4);
    const other: kit.controls.Feel = .standard;
    try c.setFeel(id, &other);
    try rig.none();
    try t.expectEqual(@as(f32, 1), scaleOf(&rig, "Button")); // the old feel's pose is gone
}

fn paintOf(rig: *Rig, path: []const u8) ui.tree.PaintTransform {
    const rt = &rig.screen.runtime;
    return rt.nodes[rt.slot(rig.id(path)).?].paint;
}

const black: ui.motion_bind.Rgba = .{ .r = 0, .g = 0, .b = 0, .a = 255 };

test "feel: a scale-only feel leaves a game's tint tween running, with and without a bank in the controls" {
    for ([_]bool{ false, true }) |with_bank| {
        var bank = try ui.motion_bind.Motions.init(t.allocator, .{});
        var rig: Rig = undefined;
        try rig.init(t.allocator, .{});
        defer bank.deinit(t.allocator);
        defer rig.deinit();
        const c = &rig.c;
        const id = rig.id("Button");
        if (with_bank) c.setMotions(&bank);
        const feel: kit.controls.Feel = .standard; // scale only
        try c.setFeel(id, &feel);
        _ = try rig.screen.node(id).tweenTo(&bank, .paint_tint, black, .{ .duration = 1, .clock = .real });
        for (0..10) |_| try frame(&rig, &bank, 0.016, 0.016);
        try c.pointerDown(1, 50, 25);
        for (0..10) |_| try frame(&rig, &bank, 0.016, 0.016);
        try c.pointerUp(1, 50, 25);
        for (0..100) |_| try frame(&rig, &bank, 0.016, 0.016);
        try t.expectEqual(@as(u8, 0), tintOf(&rig, "Button").r);
        try t.expectEqual(@as(f32, 1), scaleOf(&rig, "Button"));
    }
}

test "feel: removing a feel mid-tween puts the scale back and leaves a game's tint tween running" {
    var bank = try ui.motion_bind.Motions.init(t.allocator, .{});
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer bank.deinit(t.allocator);
    defer rig.deinit();
    const c = &rig.c;
    c.setMotions(&bank);
    const id = rig.id("Button");
    const feel: kit.controls.Feel = .standard;
    try c.setFeel(id, &feel);
    _ = try rig.screen.node(id).tweenTo(&bank, .paint_tint, black, .{ .duration = 1, .clock = .real });
    try c.pointerDown(1, 50, 25);
    for (0..10) |_| try frame(&rig, &bank, 0.016, 0.016);
    try t.expect(scaleOf(&rig, "Button") < 0.99);
    try c.setFeel(id, null);
    try t.expectEqual(@as(f32, 1), scaleOf(&rig, "Button"));
    for (0..100) |_| try frame(&rig, &bank, 0.016, 0.016);
    try t.expectEqual(@as(u8, 0), tintOf(&rig, "Button").r);
}

/// Sets `feel` on Button with the controls' bank, lets everything settle, then presses and releases; returns the scale
/// at rest, pressed and rested again.
fn restPressRest(rig: *Rig, bank: *ui.motion_bind.Motions, feel: *const kit.controls.Feel) ![3]f32 {
    const c = &rig.c;
    try c.setFeel(rig.id("Button"), feel);
    for (0..120) |_| try frame(rig, bank, 0.016, 0.016);
    const rest = scaleOf(rig, "Button");
    try c.pointerDown(1, 50, 25);
    for (0..20) |_| try frame(rig, bank, 0.016, 0.016);
    const pressed = scaleOf(rig, "Button");
    try c.pointerUp(1, 50, 25);
    for (0..60) |_| try frame(rig, bank, 0.016, 0.016);
    return .{ rest, pressed, scaleOf(rig, "Button") };
}

test "feel: the rest pose is where a running entrance tween ends, not where it is" {
    var bank = try ui.motion_bind.Motions.init(t.allocator, .{});
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer bank.deinit(t.allocator);
    defer rig.deinit();
    rig.c.setMotions(&bank);
    const id = rig.id("Button");
    try rig.screen.reserveMotionBinds(8);
    try rig.screen.node(id).setPaintTransform(.{ .sx = 0.3, .sy = 0.3 });
    _ = try rig.screen.node(id).tweenTo(&bank, .scale_uniform, @as(f32, 1), .{ .duration = 1, .clock = .real });
    const feel: kit.controls.Feel = .standard;
    const got = try restPressRest(&rig, &bank, &feel);
    try t.expectApproxEqAbs(@as(f32, 1), got[0], 1e-4);
    try t.expectApproxEqAbs(@as(f32, 0.92), got[1], 1e-4);
    try t.expectApproxEqAbs(@as(f32, 1), got[2], 1e-4);
    try t.expectEqual(@as(usize, 0), rig.c.feel_rest_rejected);
}

test "feel: an entrance from scale zero does not make zero the rest pose" {
    var bank = try ui.motion_bind.Motions.init(t.allocator, .{});
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer bank.deinit(t.allocator);
    defer rig.deinit();
    rig.c.setMotions(&bank);
    const id = rig.id("Button");
    try rig.screen.reserveMotionBinds(8);
    const h = try bank.start(ui.motion_bind.motion_module.motions.Spec.tween(f32, 0, 1, .{ .duration = 1, .clock = .real }));
    try rig.screen.node(id).bindMotion(&bank, h, .scale_uniform);
    const feel: kit.controls.Feel = .standard;
    const got = try restPressRest(&rig, &bank, &feel);
    try t.expectApproxEqAbs(@as(f32, 1), got[0], 1e-4);
    try t.expectApproxEqAbs(@as(f32, 0.92), got[1], 1e-4);
    try t.expectApproxEqAbs(@as(f32, 1), got[2], 1e-4);
}

test "feel: a rest value a pose cannot hold falls back to the identity and is counted" {
    var bank = try ui.motion_bind.Motions.init(t.allocator, .{});
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer bank.deinit(t.allocator);
    defer rig.deinit();
    rig.c.setMotions(&bank);
    const id = rig.id("Button");
    try rig.screen.reserveMotionBinds(8);
    // a motion that would end at zero scale (the bank refuses a non-finite end, so that is the one a bind can hold)
    _ = try rig.screen.node(id).tweenTo(&bank, .scale_uniform, @as(f32, 0), .{ .duration = 1, .clock = .real });
    const feel: kit.controls.Feel = .standard;
    const got = try restPressRest(&rig, &bank, &feel);
    try t.expectEqual(@as(usize, 1), rig.c.feel_rest_rejected);
    try t.expectApproxEqAbs(@as(f32, 1), got[0], 1e-4);
    try t.expectApproxEqAbs(@as(f32, 0.92), got[1], 1e-4);
    try t.expectApproxEqAbs(@as(f32, 1), got[2], 1e-4);
}

test "feel: a non-uniform paint scale is kept by the rest pose, the press and the release" {
    for ([_]bool{ false, true }) |with_bank| {
        var bank = try ui.motion_bind.Motions.init(t.allocator, .{});
        var rig: Rig = undefined;
        try rig.init(t.allocator, .{});
        defer bank.deinit(t.allocator);
        defer rig.deinit();
        const c = &rig.c;
        if (with_bank) c.setMotions(&bank);
        const id = rig.id("Button");
        try rig.screen.node(id).setPaintTransform(.{ .sx = 2, .sy = 1 });
        const feel: kit.controls.Feel = .standard;
        try c.setFeel(id, &feel);
        for (0..30) |_| try frame(&rig, &bank, 0.016, 0.016);
        try t.expectApproxEqAbs(@as(f32, 2), paintOf(&rig, "Button").sx, 1e-4);
        try t.expectApproxEqAbs(@as(f32, 1), paintOf(&rig, "Button").sy, 1e-4);
        try c.pointerDown(1, 50, 25);
        for (0..20) |_| try frame(&rig, &bank, 0.016, 0.016);
        try t.expectApproxEqAbs(@as(f32, 1.84), paintOf(&rig, "Button").sx, 1e-4);
        try t.expectApproxEqAbs(@as(f32, 0.92), paintOf(&rig, "Button").sy, 1e-4);
        try c.pointerUp(1, 50, 25);
        for (0..60) |_| try frame(&rig, &bank, 0.016, 0.016);
        try t.expectApproxEqAbs(@as(f32, 2), paintOf(&rig, "Button").sx, 1e-4);
        try t.expectApproxEqAbs(@as(f32, 1), paintOf(&rig, "Button").sy, 1e-4);
        try c.setFeel(id, null);
        try t.expectApproxEqAbs(@as(f32, 2), paintOf(&rig, "Button").sx, 1e-4);
        try t.expectApproxEqAbs(@as(f32, 1), paintOf(&rig, "Button").sy, 1e-4);
    }
}

test "hit padding: a list row's padded button beats the row's background, and a dialog in front beats the button" {
    var rig: Rig = undefined;
    try rig.initScreen(t.allocator, .{}, .{ 240, 600 }, "PadList");
    defer rig.deinit();
    const c = &rig.c;
    const buy = rig.id("List/Clip/Inner/Row0/Buy");
    try rig.screen.node(buy).set(.hit_padding, .{ 10, 10 });
    // Row0 is at (10, 10); Buy at (20, 15) 80 x 30: a tap 5 px left of it is on the row's background, in the padding
    try t.expectEqual(@as(?ui.host.Id, buy), try c.controlAt(15, 30));
    try t.expectEqual(@as(?ui.host.Id, buy), try c.controlAt(50, 30));
    try rig.click(15, 30);
    try expectKinds(&rig, &.{ .pressed, .clicked });
    // beyond the padding it is the background
    try t.expectEqual(@as(?ui.host.Id, null), try c.controlAt(5, 30));

    // Icon at (100, 300) 80 x 30, Dialog (not a control) at (90, 280) 100 x 100 drawn after it
    const icon = rig.id("Icon");
    try rig.screen.node(icon).set(.hit_padding, .{ 20, 20 });
    try t.expectEqual(@as(?ui.host.Id, null), try c.controlAt(110, 310)); // on the button's real rect
    try t.expectEqual(@as(?ui.host.Id, null), try c.controlAt(95, 295)); // in its padding
    try rig.click(110, 310);
    try rig.none();
    // with no dialog over it the padding works as before: the second icon (30, 430) has the backdrop behind it
    const icon2 = rig.id("Icon2");
    try rig.screen.node(icon2).set(.hit_padding, .{ 20, 20 });
    try t.expectEqual(@as(?ui.host.Id, icon2), try c.controlAt(15, 440));
    try t.expectEqual(@as(?ui.host.Id, icon2), try c.controlAt(40, 435));
}

const Spec = ui.motion_bind.motion_module.motions.Spec;

/// A scale motion on Button that is running when the feel is set; returns the scale at rest, pressed and released again.
fn entranceRest(from: f32, to: f32, opt: ui.motion_bind.Options) ![3]f32 {
    var bank = try ui.motion_bind.Motions.init(t.allocator, .{});
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer bank.deinit(t.allocator);
    defer rig.deinit();
    rig.c.setMotions(&bank);
    const id = rig.id("Button");
    try rig.screen.reserveMotionBinds(8);
    _ = try rig.screen.node(id).tween(&bank, .scale_uniform, from, to, opt);
    for (0..3) |_| try frame(&rig, &bank, 0.016, 0.016);
    const feel: kit.controls.Feel = .standard;
    return restPressRest(&rig, &bank, &feel);
}

test "feel: the rest pose is the real end of a yoyo or incremental entrance" {
    const yoyo = try entranceRest(1, 1.2, .{ .duration = 0.3, .clock = .real, .loops = .{ .count = 2 }, .loop_type = .yoyo });
    try t.expectApproxEqAbs(@as(f32, 1), yoyo[0], 1e-4);
    try t.expectApproxEqAbs(@as(f32, 0.92), yoyo[1], 1e-4);
    try t.expectApproxEqAbs(@as(f32, 1), yoyo[2], 1e-4);
    const inc = try entranceRest(0.5, 1, .{ .duration = 0.3, .clock = .real, .loops = .{ .count = 2 }, .loop_type = .incremental });
    try t.expectApproxEqAbs(@as(f32, 1.5), inc[0], 1e-4);
    try t.expectApproxEqAbs(@as(f32, 1.38), inc[1], 1e-4);
    try t.expectApproxEqAbs(@as(f32, 1.5), inc[2], 1e-4);
    // a curve that ends on 0.5 of the way
    const keys = [_]ui.motion_bind.motion_module.Key{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 0.5 } };
    const curved = try entranceRest(1, 3, .{ .duration = 0.3, .clock = .real, .curve = .{ .keys = &keys } });
    try t.expectApproxEqAbs(@as(f32, 2), curved[0], 1e-4);
    try t.expectApproxEqAbs(@as(f32, 1.84), curved[1], 1e-4);
    try t.expectApproxEqAbs(@as(f32, 2), curved[2], 1e-4);
}

test "feel: an endless scale motion has no end value, so the rest is the paint it had" {
    var bank = try ui.motion_bind.Motions.init(t.allocator, .{});
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer bank.deinit(t.allocator);
    defer rig.deinit();
    const c = &rig.c;
    c.setMotions(&bank);
    const id = rig.id("Button");
    try rig.screen.reserveMotionBinds(8);
    _ = try rig.screen.node(id).tween(&bank, .scale_uniform, @as(f32, 1), @as(f32, 1.1), .{ .duration = 0.3, .clock = .real, .loops = .infinite, .loop_type = .yoyo });
    for (0..5) |_| try frame(&rig, &bank, 0.016, 0.016);
    try t.expect(rig.screen.runtime.motionEnd(id, .scale_uniform) == null);
    const feel: kit.controls.Feel = .standard;
    try c.setFeel(id, &feel);
    // the rest is the paint at that moment; the pulse is the game's until the feel first moves the scale
    const at_set = scaleOf(&rig, "Button");
    try c.pointerDown(1, 50, 25);
    for (0..20) |_| try frame(&rig, &bank, 0.016, 0.016);
    try t.expectApproxEqAbs(at_set * 0.92, scaleOf(&rig, "Button"), 1e-3);
    try c.pointerUp(1, 50, 25);
    for (0..60) |_| try frame(&rig, &bank, 0.016, 0.016);
    try t.expectApproxEqAbs(at_set, scaleOf(&rig, "Button"), 1e-3);
    try t.expectEqual(@as(usize, 0), c.feel_rest_rejected);
}

test "motionEnd: the item that ends last on the timeline, not the last bound; none for a looping sequence" {
    var bank = try ui.motion_bind.Motions.init(t.allocator, .{});
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer bank.deinit(t.allocator);
    defer rig.deinit();
    const id = rig.id("Button");
    const node = rig.screen.node(id);
    try rig.screen.reserveMotionBinds(8);
    const rt = &rig.screen.runtime;
    // A then B on one timeline, bound in the other order
    const seq = try bank.sequence(.{});
    const a = try bank.append(seq, Spec.tween(f32, 1, 2, .{ .duration = 0.5 }));
    const b = try bank.append(seq, Spec.tween(f32, 2, 3, .{ .duration = 0.5 }));
    try node.bindMotion(&bank, b, .scale_uniform);
    try node.bindMotion(&bank, a, .scale_uniform);
    try t.expectEqual(@as(f32, 3), rt.motionEnd(id, .scale_uniform).?[0]);
    try t.expect(node.cancelMotion(.scale_uniform));
    // a sequence that loops has no single end value
    const looping = try bank.sequence(.{ .loops = .{ .count = 2 }, .loop_type = .yoyo });
    const c = try bank.append(looping, Spec.tween(f32, 1, 2, .{ .duration = 0.5 }));
    try node.bindMotion(&bank, c, .scale_uniform);
    try t.expect(rt.motionEnd(id, .scale_uniform) == null);
    try t.expect(node.cancelMotion(.scale_uniform));
    // an endless motion elsewhere on the channel makes the end unknown
    const forever = try bank.start(Spec.tween(f32, 1, 2, .{ .duration = 0.5, .loops = .infinite, .loop_type = .yoyo }));
    try node.bindMotion(&bank, forever, .scale_uniform);
    try t.expect(rt.motionEnd(id, .scale_uniform) == null);
}

test "feel: an endless tint pulse started before a scale-only feel keeps pulsing" {
    for ([_]bool{ false, true }) |with_bank| {
        var bank = try ui.motion_bind.Motions.init(t.allocator, .{});
        var rig: Rig = undefined;
        try rig.init(t.allocator, .{});
        defer bank.deinit(t.allocator);
        defer rig.deinit();
        const c = &rig.c;
        if (with_bank) c.setMotions(&bank);
        const id = rig.id("Button");
        try rig.screen.reserveMotionBinds(8);
        const white: ui.motion_bind.Rgba = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
        const dim: ui.motion_bind.Rgba = .{ .r = 100, .g = 255, .b = 255, .a = 255 };
        _ = try rig.screen.node(id).tween(&bank, .paint_tint, white, dim, .{ .duration = 0.5, .clock = .real, .loops = .infinite, .loop_type = .yoyo });
        for (0..5) |_| try frame(&rig, &bank, 0.016, 0.016);
        const feel: kit.controls.Feel = .standard; // scale only
        try c.setFeel(id, &feel);
        try c.pointerDown(1, 50, 25);
        for (0..5) |_| try frame(&rig, &bank, 0.016, 0.016);
        try c.pointerUp(1, 50, 25);
        var lo: u8 = 255;
        var hi: u8 = 0;
        for (0..120) |_| {
            try frame(&rig, &bank, 0.016, 0.016);
            const r = tintOf(&rig, "Button").r;
            lo = @min(lo, r);
            hi = @max(hi, r);
        }
        try t.expect(lo <= 110 and hi >= 245);
        // removing the feel leaves it pulsing too
        try c.setFeel(id, null);
        lo = 255;
        hi = 0;
        for (0..120) |_| {
            try frame(&rig, &bank, 0.016, 0.016);
            const r = tintOf(&rig, "Button").r;
            lo = @min(lo, r);
            hi = @max(hi, r);
        }
        try t.expect(lo <= 110 and hi >= 245);
    }
}

test "feel: a channel the game sets with setFeelRest is owned from then on" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const id = rig.id("Button");
    const feel: kit.controls.Feel = .standard;
    try c.setFeel(id, &feel);
    try t.expectEqual(@as(u8, 255), tintOf(&rig, "Button").r);
    try c.setFeelRest(id, .{ .tint = .{ .r = 64, .g = 64, .b = 64, .a = 255 } });
    try t.expectEqual(@as(u8, 64), tintOf(&rig, "Button").r);
    try c.pointerDown(1, 50, 25);
    try t.expectEqual(@as(u8, 64), tintOf(&rig, "Button").r);
    try c.pointerUp(1, 50, 25);
    try c.setFeel(id, null);
    try t.expectEqual(@as(u8, 64), tintOf(&rig, "Button").r);
}
