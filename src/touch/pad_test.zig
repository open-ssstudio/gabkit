const std = @import("std");
const touch = @import("root.zig");
const parts = @import("gk_parts");
const input = @import("gk_ui_policy").input;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

comptime {
    parts.plain.assertPlain(touch.Pad(0, 0));
    parts.plain.assertPlain(touch.Pad(2, 3));
}

const dt: f32 = 1.0 / 30.0;

/// 400x800 drawable, no insets, 1 px per unit. Stick zone: x 0..200, y 500..800, rest (100, 700), radius 50.
/// Button 0: tap at (340, 740). Button 1: aim, fire on release, gated, at (340, 640).
const viewport: touch.Viewport = .{ .size_px = .{ 400, 800 }, .safe_px = .{ 0, 0, 0, 0 }, .unit_px = 1 };

fn stickDef(over: touch.StickDef) touch.StickDef {
    var d = over;
    d.zone = .{ .anchor = .bottom_left, .w = 200, .h = 300 };
    d.rest = .{ .anchor = .bottom_left, .x = 100, .y = -100 };
    d.max_radius = 50;
    d.dead_zone = 0.2;
    return d;
}

const buttons = [_]touch.ButtonDef{
    .{ .at = .{ .anchor = .bottom_right, .x = -60, .y = -60 }, .radius = 30, .slop = 10 },
    .{ .at = .{ .anchor = .bottom_right, .x = -60, .y = -160 }, .radius = 30, .slop = 10, .kind = .aim, .fire = .on_release, .gate_on_empty = true, .aim_radius = 80, .aim_dead_zone = 0.15 },
};
const plain_sticks = [_]touch.StickDef{stickDef(.{})};
const layout: touch.Layout = .{ .sticks = &plain_sticks, .buttons = &buttons };
const P = touch.Pad(1, 2);

fn pad() P {
    var p: P = .{};
    p.setViewport(viewport);
    return p;
}

fn ev(p: *P, l: *const touch.Layout, id: u8, phase: input.FingerPhase, x: f32, y: f32) void {
    p.feed(l, .{ .id = id, .phase = phase, .pos = .{ .x = x, .y = y }, .device = .touch, .captured = false });
}

fn down(p: *P, id: u8, x: f32, y: f32) void {
    ev(p, &layout, id, .down, x, y);
}
fn move(p: *P, id: u8, x: f32, y: f32) void {
    ev(p, &layout, id, .move, x, y);
}
fn up(p: *P, id: u8, x: f32, y: f32) void {
    ev(p, &layout, id, .up, x, y);
}

test "touch viewport: anchors, safe area and units" {
    const v: touch.Viewport = .{ .size_px = .{ 1000, 500 }, .safe_px = .{ 20, 10, 40, 30 }, .unit_px = 2 };
    const s = v.safeRect();
    try expectEqual(@as(f32, 940), s.w);
    try expectEqual(@as(f32, 460), s.h);
    const c = v.point(.{ .anchor = .bottom_right, .x = -10, .y = -5 });
    try expectEqual(@as(f32, 960 - 20), c.x);
    try expectEqual(@as(f32, 470 - 10), c.y);
    // A rect anchored bottom_right at 0,0 sits in the corner.
    const r = v.rect(.{ .anchor = .bottom_right, .w = 50, .h = 25 });
    try expectEqual(@as(f32, 960 - 100), r.x);
    try expectEqual(@as(f32, 470 - 50), r.y);
    try expectEqual(@as(f32, 100), r.w);
    const mid = v.rect(.{ .anchor = .center, .w = 10, .h = 10 });
    try expectApproxEqAbs(@as(f32, 490 - 10), mid.x, 1e-4);
}

test "touch stick: dead zone and rescale" {
    var p = pad();
    down(&p, 0, 100, 700);
    move(&p, 0, 110, 700); // 10 of 50 = the dead zone edge
    try expectEqual(@as(f32, 0), p.sample(&layout, dt).sticks[0].value.x);
    move(&p, 0, 130, 700); // 0.6 -> (0.6 - 0.2) / 0.8
    const s = p.sample(&layout, dt).sticks[0];
    try expect(s.active);
    try expectApproxEqAbs(@as(f32, 0.5), s.value.x, 1e-5);
    try expectEqual(@as(f32, 0), s.value.y);
    move(&p, 0, 100, 725); // y down
    try expectApproxEqAbs(@as(f32, 0.375), p.sample(&layout, dt).sticks[0].value.y, 1e-5);
}

test "touch stick: clamps at the radius" {
    var p = pad();
    down(&p, 0, 100, 700);
    move(&p, 0, 400, 700);
    const v = p.sample(&layout, dt).sticks[0].value;
    try expectApproxEqAbs(@as(f32, 1), v.x, 1e-6);
    move(&p, 0, 400, 1000);
    try expectApproxEqAbs(@as(f32, 1), p.sample(&layout, dt).sticks[0].value.len(), 1e-5);
}

test "touch stick: follow drags the base, fixed measures from the rest point" {
    const follow = [_]touch.StickDef{stickDef(.{ .follow = true })};
    const l: touch.Layout = .{ .sticks = &follow, .buttons = &buttons };
    var p = pad();
    ev(&p, &l, 0, .down, 100, 700);
    ev(&p, &l, 0, .move, 250, 700);
    try expectApproxEqAbs(@as(f32, 200), p.visual(&l).sticks[0].base.x, 1e-4);
    try expectApproxEqAbs(@as(f32, 1), p.sample(&l, dt).sticks[0].value.x, 1e-5);
    ev(&p, &l, 0, .move, 200, 700);
    try expectEqual(@as(f32, 0), p.sample(&l, dt).sticks[0].value.x);

    const fixed = [_]touch.StickDef{stickDef(.{ .floating = false })};
    const lf: touch.Layout = .{ .sticks = &fixed, .buttons = &buttons };
    var q = pad();
    ev(&q, &lf, 0, .down, 130, 700); // 30 from the rest point (100, 700)
    try expectApproxEqAbs(@as(f32, 0.5), q.sample(&lf, dt).sticks[0].value.x, 1e-5);
}

test "touch stick: a fast release flicks, a slow one does not, once" {
    const flicky = [_]touch.StickDef{stickDef(.{ .flick_speed = 500 })};
    const l: touch.Layout = .{ .sticks = &flicky, .buttons = &buttons };
    var fast = pad();
    ev(&fast, &l, 0, .down, 60, 700);
    _ = fast.sample(&l, dt);
    ev(&fast, &l, 0, .move, 100, 700);
    _ = fast.sample(&l, dt);
    ev(&fast, &l, 0, .move, 140, 700);
    _ = fast.sample(&l, dt);
    ev(&fast, &l, 0, .up, 180, 700); // samples at 60, 100, 140, then the up: 120 units over 3 ticks = 1200 per second
    const s = fast.sample(&l, dt).sticks[0];
    try expect(!s.active);
    try expectEqual(@as(f32, 0), s.value.x);
    try expectApproxEqAbs(@as(f32, 1), s.flick.?.x, 1e-6);
    try expect(fast.sample(&l, dt).sticks[0].flick == null);

    var slow = pad();
    ev(&slow, &l, 0, .down, 100, 700);
    _ = slow.sample(&l, dt);
    ev(&slow, &l, 0, .move, 103, 700);
    _ = slow.sample(&l, dt);
    ev(&slow, &l, 0, .up, 106, 700);
    try expect(slow.sample(&l, dt).sticks[0].flick == null);

    var cancelled = pad();
    ev(&cancelled, &l, 0, .down, 60, 700);
    _ = cancelled.sample(&l, dt);
    ev(&cancelled, &l, 0, .move, 200, 700);
    ev(&cancelled, &l, 0, .cancel, 200, 700);
    const c = cancelled.sample(&l, dt).sticks[0];
    try expect(c.flick == null and !c.active and c.value.len() == 0);

    // Off by default.
    var off = pad();
    down(&off, 0, 60, 700);
    up(&off, 0, 190, 700);
    try expect(off.sample(&layout, dt).sticks[0].flick == null);
}

test "touch button: a tap between two samples is not lost" {
    var p = pad();
    down(&p, 0, 340, 740);
    up(&p, 0, 340, 740);
    const b = p.sample(&layout, dt).buttons[0];
    try expectEqual(@as(u16, 1), b.presses);
    try expectEqual(@as(u16, 1), b.releases);
    try expect(!b.held);
}

test "touch button: several samples a frame, only the first carries edges" {
    var p = pad();
    down(&p, 0, 340, 740);
    const a = p.sample(&layout, dt).buttons[0];
    const b = p.sample(&layout, dt).buttons[0];
    try expect(a.held and a.presses == 1);
    try expect(b.held and b.presses == 0);
    up(&p, 0, 340, 740);
    const c = p.sample(&layout, dt).buttons[0];
    try expect(!c.held and c.releases == 1);
    try expectEqual(@as(u16, 0), p.sample(&layout, dt).buttons[0].releases);
}

test "touch button: hit radius includes the slop" {
    var p = pad();
    down(&p, 0, 340 + 39, 740);
    try expect(p.sample(&layout, dt).buttons[0].held);
    var q = pad();
    down(&q, 0, 340 + 41, 740);
    try expect(!q.sample(&layout, dt).buttons[0].held);
}

test "touch ownership: two fingers, stick and buttons" {
    var p = pad();
    down(&p, 0, 100, 700);
    down(&p, 1, 150, 700); // the zone is taken: free
    try expectEqual(touch.OwnerKind.stick, p.owners[0].kind);
    try expectEqual(touch.OwnerKind.free, p.owners[1].kind);
    down(&p, 2, 340, 740);
    try expectEqual(touch.OwnerKind.button, p.owners[2].kind);
    down(&p, 3, 340, 740); // held by finger 2
    try expectEqual(touch.OwnerKind.ignored, p.owners[3].kind);
    move(&p, 1, 120, 720); // a free finger never becomes the stick
    try expectApproxEqAbs(@as(f32, 0), p.sample(&layout, dt).sticks[0].value.x, 1e-6);
    up(&p, 0, 100, 700);
    try expectEqual(touch.OwnerKind.none, p.owners[0].kind);
    try expectEqual(touch.OwnerKind.free, p.owners[1].kind);
    // A free finger on a button goes down on a free button: owned.
    var q = pad();
    down(&q, 0, 10, 10);
    try expectEqual(touch.OwnerKind.free, q.owners[0].kind);
    down(&q, 1, 100, 700);
    try expectEqual(touch.OwnerKind.stick, q.owners[1].kind);
}

test "touch ownership: captured, excluded and disabled controls" {
    var p = pad();
    ev(&p, &layout, 0, .down, 100, 700);
    p.feed(&layout, .{ .id = 1, .phase = .down, .pos = .{ .x = 100, .y = 700 }, .device = .touch, .captured = true });
    try expectEqual(touch.OwnerKind.ignored, p.owners[1].kind);

    const excl = [_]touch.Placed{.{ .anchor = .bottom_left, .w = 60, .h = 60 }};
    const l: touch.Layout = .{ .sticks = &plain_sticks, .buttons = &buttons, .exclusions = &excl };
    var q = pad();
    ev(&q, &l, 0, .down, 30, 770);
    try expectEqual(touch.OwnerKind.ignored, q.owners[0].kind);
    ev(&q, &l, 1, .down, 80, 770);
    try expectEqual(touch.OwnerKind.stick, q.owners[1].kind);

    var r = pad();
    try r.setRuntimeExclusions(&.{.{ .x = 0, .y = 500, .w = 50, .h = 50 }});
    ev(&r, &layout, 0, .down, 10, 510);
    try expectEqual(touch.OwnerKind.ignored, r.owners[0].kind);
    var too_many: [touch.max_runtime_exclusions + 1]touch.Rect = @splat(.{});
    try std.testing.expectError(error.TooManyRects, r.setRuntimeExclusions(&too_many));

    var d = pad();
    d.setStickEnabled(0, false);
    down(&d, 0, 100, 700);
    try expectEqual(touch.OwnerKind.free, d.owners[0].kind);
    d.setButtonEnabled(0, false);
    down(&d, 1, 340, 740);
    try expectEqual(touch.OwnerKind.free, d.owners[1].kind);
}

test "touch button: a captured finger never presses" {
    var p = pad();
    p.feed(&layout, .{ .id = 0, .phase = .down, .pos = .{ .x = 340, .y = 740 }, .device = .touch, .captured = true });
    p.feed(&layout, .{ .id = 0, .phase = .up, .pos = .{ .x = 340, .y = 740 }, .device = .touch, .captured = true });
    const b = p.sample(&layout, dt).buttons[0];
    try expectEqual(@as(u16, 0), b.presses + b.releases);
}

test "touch cancel: stick to zero, no on_release press" {
    const rel = [_]touch.ButtonDef{.{ .at = .{ .anchor = .bottom_right, .x = -60, .y = -60 }, .radius = 30, .fire = .on_release }};
    const l: touch.Layout = .{ .sticks = &plain_sticks, .buttons = &rel };
    const P1 = touch.Pad(1, 1);
    var p: P1 = .{};
    p.setViewport(viewport);
    p.feed(&l, .{ .id = 0, .phase = .down, .pos = .{ .x = 100, .y = 700 }, .device = .touch, .captured = false });
    p.feed(&l, .{ .id = 0, .phase = .move, .pos = .{ .x = 150, .y = 700 }, .device = .touch, .captured = false });
    p.feed(&l, .{ .id = 1, .phase = .down, .pos = .{ .x = 340, .y = 740 }, .device = .touch, .captured = false });
    p.feed(&l, .{ .id = 0, .phase = .cancel, .pos = .{ .x = 150, .y = 700 }, .device = .touch, .captured = false });
    p.feed(&l, .{ .id = 1, .phase = .cancel, .pos = .{ .x = 340, .y = 740 }, .device = .touch, .captured = false });
    const s = p.sample(&l, dt);
    try expect(!s.sticks[0].active and s.sticks[0].value.len() == 0);
    try expectEqual(@as(u16, 0), s.buttons[0].presses);
    try expectEqual(@as(u16, 1), s.buttons[0].releases);
    try expect(!s.buttons[0].held);
    // An up on the same button does press.
    p.feed(&l, .{ .id = 1, .phase = .down, .pos = .{ .x = 340, .y = 740 }, .device = .touch, .captured = false });
    p.feed(&l, .{ .id = 1, .phase = .up, .pos = .{ .x = 340, .y = 740 }, .device = .touch, .captured = false });
    try expectEqual(@as(u16, 1), p.sample(&l, dt).buttons[0].presses);
}

test "touch cancel: releaseAll" {
    var p = pad();
    down(&p, 0, 100, 700);
    down(&p, 1, 340, 740);
    p.releaseAll();
    const s = p.sample(&layout, dt);
    try expect(!s.sticks[0].active and !s.buttons[0].held);
    try expectEqual(@as(u16, 1), s.buttons[0].releases);
    up(&p, 0, 100, 700); // stray
    try expectEqual(touch.OwnerKind.none, p.owners[0].kind);
}

test "touch viewport: any change cancels held controls, the same viewport keeps them" {
    var p = pad();
    down(&p, 0, 100, 700);
    move(&p, 0, 130, 700);
    p.setViewport(viewport);
    try expect(p.sample(&layout, dt).sticks[0].active);
    var v = viewport;
    v.safe_px = .{ 0, 20, 0, 0 };
    p.setViewport(v);
    try expect(!p.sample(&layout, dt).sticks[0].active);
    move(&p, 0, 200, 300); // stray after the cancel
    up(&p, 0, 200, 300);
    try expect(!p.sample(&layout, dt).sticks[0].active);
    down(&p, 0, 340, 740);
    v.size_px = .{ 800, 400 };
    p.setViewport(v);
    try expect(!p.sample(&layout, dt).buttons[0].held);
}

test "touch viewport: a new size clears the runtime exclusions, a safe change keeps them" {
    var p = pad();
    try p.setRuntimeExclusions(&.{.{ .x = 0, .y = 0, .w = 10, .h = 10 }});
    var v = viewport;
    v.safe_px = .{ 0, 20, 0, 0 };
    p.setViewport(v);
    try expectEqual(@as(u8, 1), p.runtime_exclusion_count);
    v.size_px = .{ 800, 400 };
    p.setViewport(v);
    try expectEqual(@as(u8, 0), p.runtime_exclusion_count);
}

test "touch edges: a re-touch before the sample keeps the previous finger's flick and aim release" {
    const flicky = [_]touch.StickDef{stickDef(.{ .flick_speed = 500 })};
    const l: touch.Layout = .{ .sticks = &flicky, .buttons = &buttons };
    var p = pad();
    ev(&p, &l, 0, .down, 60, 700);
    _ = p.sample(&l, dt);
    ev(&p, &l, 0, .move, 120, 700);
    ev(&p, &l, 0, .up, 180, 700);
    ev(&p, &l, 0, .down, 100, 700); // again, in the same tick
    const s = p.sample(&l, dt).sticks[0];
    try expect(s.active);
    try expectApproxEqAbs(@as(f32, 1), s.flick.?.x, 1e-6);

    var q = pad();
    q.setCharges(1, 2, 0);
    down(&q, 0, 340, 640);
    move(&q, 0, 340, 560);
    up(&q, 0, 340, 560);
    down(&q, 0, 340, 640);
    const b = q.sample(&layout, dt).buttons[1];
    try expect(b.held);
    try expectApproxEqAbs(@as(f32, -1), b.aim_released.?.y, 1e-5);
    try expectEqual(@as(u16, 1), b.presses);

    // A down and up inside one tick, before the first sample, still flicks from the down point.
    var r = pad();
    ev(&r, &l, 0, .down, 60, 700);
    ev(&r, &l, 0, .up, 160, 700); // 100 units in one tick
    try expectApproxEqAbs(@as(f32, 1), r.sample(&l, dt).sticks[0].flick.?.x, 1e-6);
}

test "touch feed: stray move, up and cancel change nothing" {
    var p = pad();
    const before = p;
    move(&p, 3, 100, 100);
    up(&p, 3, 100, 100);
    ev(&p, &layout, 3, .cancel, 100, 100);
    try std.testing.expectEqualDeep(before, p);
    // A down on a held slot resets it, with no press.
    down(&p, 0, 100, 700);
    down(&p, 0, 340, 740);
    const s = p.sample(&layout, dt);
    try expect(!s.sticks[0].active);
    try expect(s.buttons[0].held);
}

test "touch button: gate on empty, charges mirror, aim" {
    var p = pad();
    down(&p, 0, 340, 640);
    var s = p.sample(&layout, dt).buttons[1];
    try expectEqual(@as(u16, 1), s.denied);
    try expect(!s.held);
    up(&p, 0, 340, 640);
    s = p.sample(&layout, dt).buttons[1];
    try expectEqual(@as(u16, 0), s.presses + s.releases);
    try expect(s.aim_released == null);

    p.setCharges(1, 2, 2);
    try expectEqual(@as(f32, 1), p.visual(&layout).buttons[1].cooldown);
    down(&p, 0, 340, 640);
    move(&p, 0, 380, 640); // 40 of 80 = 0.5 -> (0.5 - 0.15) / 0.85
    s = p.sample(&layout, dt).buttons[1];
    try expect(s.held and s.presses == 0);
    try expectApproxEqAbs(@as(f32, 0.35 / 0.85), s.aim.x, 1e-5);
    up(&p, 0, 340, 560); // 80 up: full aim
    s = p.sample(&layout, dt).buttons[1];
    try expectEqual(@as(u16, 1), s.presses);
    try expectApproxEqAbs(@as(f32, -1), s.aim_released.?.y, 1e-5);
    try expect(p.sample(&layout, dt).buttons[1].aim_released == null);
}

test "touch button: hold counts each touch, ignores fire" {
    const hold = [_]touch.ButtonDef{.{ .at = .{ .anchor = .bottom_right, .x = -60, .y = -60 }, .radius = 30, .kind = .hold, .fire = .on_release }};
    const l: touch.Layout = .{ .sticks = &.{}, .buttons = &hold };
    const P0 = touch.Pad(0, 1);
    var p: P0 = .{};
    p.setViewport(viewport);
    p.feed(&l, .{ .id = 0, .phase = .down, .pos = .{ .x = 340, .y = 740 }, .device = .touch, .captured = false });
    var s = p.sample(&l, dt).buttons[0];
    try expect(s.held and s.presses == 1);
    p.feed(&l, .{ .id = 0, .phase = .up, .pos = .{ .x = 340, .y = 740 }, .device = .touch, .captured = false });
    s = p.sample(&l, dt).buttons[0];
    try expect(!s.held and s.presses == 0 and s.releases == 1);
}

test "touch control regions and visual" {
    var p = pad();
    var out: [4]touch.Rect = undefined;
    const regions = try p.controlRegions(&layout, &out);
    try expectEqual(@as(usize, 3), regions.len);
    try expectEqual(@as(f32, 500), regions[0].y);
    try expectEqual(@as(f32, 340 - 40), regions[1].x);
    var small: [2]touch.Rect = undefined;
    try std.testing.expectError(error.TooManyRects, p.controlRegions(&layout, &small));

    var v = p.visual(&layout);
    try expect(!v.touch_seen);
    try expectEqual(@as(f32, 100), v.sticks[0].base.x);
    try expectEqual(@as(f32, 700), v.sticks[0].knob.y);
    down(&p, 0, 80, 650);
    move(&p, 0, 80 + 90, 650);
    v = p.visual(&layout);
    try expect(v.touch_seen and v.sticks[0].pressed);
    try expectEqual(@as(f32, 80), v.sticks[0].base.x);
    try expectApproxEqAbs(@as(f32, 130), v.sticks[0].knob.x, 1e-4); // clamped to the radius
    try expectEqual(@as(f32, 50), v.sticks[0].radius);
}

test "touch pad: the same events give the same state twice" {
    const run = struct {
        fn go() P {
            var p = pad();
            down(&p, 0, 100, 700);
            down(&p, 1, 340, 740);
            move(&p, 0, 137, 681);
            _ = p.sample(&layout, dt);
            move(&p, 0, 160, 650);
            up(&p, 1, 340, 740);
            _ = p.sample(&layout, dt);
            up(&p, 0, 170, 640);
            _ = p.sample(&layout, dt);
            return p;
        }
    }.go;
    const a = run();
    const b = run();
    try std.testing.expectEqualDeep(a, b);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&a.sticks), std.mem.asBytes(&b.sticks));
}

test "touch pad: a restored World image gives back the old fingers and viewport until restored() runs" {
    var p = pad();
    down(&p, 0, 100, 700); // stick
    move(&p, 0, 130, 700);
    down(&p, 1, 340, 740); // button 0
    down(&p, 2, 340, 640); // an aim button, denied (no charges): armed false, still owned
    _ = p.sample(&layout, dt);
    const image = p;

    // Live: the fingers left, and the window changed.
    up(&p, 0, 130, 700);
    up(&p, 1, 340, 740);
    up(&p, 2, 340, 640);
    _ = p.sample(&layout, dt);
    p = image; // the restore: the World's bytes come back whole
    try expect(p.sample(&layout, dt).sticks[0].active);
    try expect(p.sample(&layout, dt).buttons[0].held);

    var now_vp = viewport;
    now_vp.size_px = .{ 800, 400 };
    now_vp.unit_px = 2;
    try p.setRuntimeExclusions(&.{.{ .x = 0, .y = 0, .w = 10, .h = 10 }});
    p.restored(now_vp);

    const s = p.sample(&layout, dt);
    try expect(!s.sticks[0].active);
    try expectEqual(@as(f32, 0), s.sticks[0].value.x);
    try expect(s.sticks[0].flick == null);
    try expect(!s.buttons[0].held);
    // The held button paired its press with one release; nothing else fires.
    try expectEqual(@as(u16, 1), s.buttons[0].releases);
    try expect(s.buttons[1].aim_released == null);
    try expectEqual(@as(u16, 0), s.buttons[1].presses);
    for (p.owners) |o| try expectEqual(touch.OwnerKind.none, o.kind);
    try expect(std.meta.eql(p.viewport, now_vp));
    try expectEqual(@as(u8, 0), p.runtime_exclusion_count);

    // The stale fingers' later events are strays, and a new touch works against the new viewport.
    move(&p, 0, 200, 300);
    up(&p, 0, 200, 300);
    try expect(!p.sample(&layout, dt).sticks[0].active);
    down(&p, 0, 100, 300); // in the new viewport's stick zone (units are 2 px now); (100, 700) is off screen
    try expect(p.sample(&layout, dt).sticks[0].active);
}

test "touch pad: restored with the same viewport still releases, and keeps the runtime exclusions" {
    var p = pad();
    try p.setRuntimeExclusions(&.{.{ .x = 0, .y = 0, .w = 10, .h = 10 }});
    down(&p, 0, 100, 700);
    p.restored(viewport);
    try expect(!p.sample(&layout, dt).sticks[0].active);
    try expectEqual(@as(u8, 1), p.runtime_exclusion_count);
}
