//! Tests of directional focus (`Controls.nav`, `navigate`, `Config.arrow_focus`) over the `PadGrid` screen of `testdata/`:
//! a 3 x 3 grid of 80 x 30 buttons (R0C0 at the top left, columns 0, 80 and 160, rows 10, 50 and 90), a hidden button
//! under it, `Lone` and a slider with `Below` under that. A focused button has the alpha of `base.focused`.
const std = @import("std");
const kit = @import("gk_ui_controls");
const base = @import("controls_test.zig");
const Rig = base.Rig;
const t = std.testing;

fn gridRig(rig: *Rig, cfg: kit.controls.Config) !void {
    try rig.initScreen(t.allocator, cfg, .{ 240, 600 }, "PadGrid");
}

fn expectFocus(rig: *Rig, path: ?[]const u8) !void {
    try t.expectEqual(if (path) |p| @as(?kit.controls.Id, rig.id(p)) else null, rig.c.focused());
}

test "nav: nothing is focused until a direction asks, then the first control takes it" {
    var rig: Rig = undefined;
    try gridRig(&rig, .{});
    defer rig.deinit();
    try expectFocus(&rig, null);
    // A press and a tap never focus a button, so the focus is the pad's.
    try rig.click(40, 25);
    try rig.next(.pressed, "R0C0");
    try rig.next(.clicked, "R0C0");
    try rig.none();
    try expectFocus(&rig, null);
    try t.expect(try rig.c.nav(.down));
    try expectFocus(&rig, "R0C0");
    try rig.next(.focus_changed, "R0C0");
    try rig.expectAlpha("R0C0", base.code(base.focused, base.off));
}

test "nav: a grid moves to the cell straight ahead, stops at the edge and does not wrap" {
    var rig: Rig = undefined;
    try gridRig(&rig, .{});
    defer rig.deinit();
    const c = &rig.c;
    _ = try c.focus(rig.id("R0C0"));
    try t.expect(try c.nav(.right));
    try expectFocus(&rig, "R0C1");
    try t.expect(try c.nav(.down));
    try expectFocus(&rig, "R1C1");
    try t.expect(try c.nav(.left));
    try expectFocus(&rig, "R1C0");
    try t.expect(!try c.nav(.left));
    try expectFocus(&rig, "R1C0");
    try t.expect(try c.nav(.up));
    try expectFocus(&rig, "R0C0");
    try t.expect(!try c.nav(.up));
    try expectFocus(&rig, "R0C0");
    try rig.expectAlpha("R0C0", base.code(base.focused, base.off));
    try rig.expectAlpha("R1C0", base.code(base.enabled, base.off));
}

test "nav: disabled and hidden controls are skipped" {
    var rig: Rig = undefined;
    try gridRig(&rig, .{});
    defer rig.deinit();
    const c = &rig.c;
    try c.setEnabled(rig.id("R1C1"), false);
    _ = try c.focus(rig.id("R1C0"));
    try t.expect(try c.nav(.right));
    try expectFocus(&rig, "R1C2");
    _ = try c.focus(rig.id("R2C1"));
    try t.expect(try c.nav(.down)); // the hidden button between them is not a target
    try expectFocus(&rig, "Lone");
    try t.expect(try c.nav(.up));
    try expectFocus(&rig, "R2C1");
}

test "nav: activate clicks the focused control and back leaves the focus alone" {
    var rig: Rig = undefined;
    try gridRig(&rig, .{});
    defer rig.deinit();
    const c = &rig.c;
    _ = try c.focus(rig.id("R1C1"));
    try rig.next(.focus_changed, "R1C1");
    try t.expect(try c.nav(.activate));
    try rig.next(.clicked, "R1C1");
    try t.expect(try c.navUp(.activate) == false);
    try rig.none();
    try t.expect(!try c.nav(.back));
    try expectFocus(&rig, "R1C1");
}

test "nav: the arrow keys move the focus only with Config.arrow_focus" {
    var plain: Rig = undefined;
    try gridRig(&plain, .{});
    defer plain.deinit();
    try t.expect(!try plain.c.key(.right, .{}));
    try expectFocus(&plain, null);

    var rig: Rig = undefined;
    try gridRig(&rig, .{ .arrow_focus = true });
    defer rig.deinit();
    try t.expect(try rig.c.key(.right, .{}));
    try expectFocus(&rig, "R0C0");
    try t.expect(try rig.c.key(.down, .{}));
    try expectFocus(&rig, "R1C0");
    try t.expect(!try rig.c.key(.down, .{ .shift = true }));
    try expectFocus(&rig, "R1C0");
}

test "nav: a slider keeps the keys along its axis and its other keys leave it" {
    var rig: Rig = undefined;
    try gridRig(&rig, .{});
    defer rig.deinit();
    const c = &rig.c;
    const s = rig.id("Slider");
    try c.setRange(s, 0, 100, 5);
    try c.setValue(s, 50);
    _ = try c.focus(s);
    _ = c.poll();
    try t.expect(try c.nav(.right));
    try t.expectEqual(@as(f32, 55), c.value(s).?);
    try t.expect(try c.nav(.left));
    try t.expect(try c.nav(.left));
    try t.expectEqual(@as(f32, 45), c.value(s).?);
    try expectFocus(&rig, "Slider");
    try t.expect(try c.nav(.down));
    try expectFocus(&rig, "Below");
    try t.expect(try c.nav(.up));
    try expectFocus(&rig, "Slider");
    try t.expect(try c.nav(.up));
    try expectFocus(&rig, "Lone");
}
