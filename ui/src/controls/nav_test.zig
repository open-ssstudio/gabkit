//! Tests of directional focus (`Controls.nav`, `navigate`, `Config.arrow_focus`) over the `PadGrid` screen of `testdata/`:
//! a 3 x 3 grid of 80 x 30 buttons (R0C0 at the top left, columns 0, 80 and 160, rows 10, 50 and 90), a hidden button
//! under it, `Lone` and a slider with `Below` under that. A focused button has the alpha of `base.focused`.
const std = @import("std");
const kit = @import("gk_ui_controls");
const base = @import("controls_test.zig");
const Rig = base.Rig;
const Scene = @import("tree_test.zig").Scene;
const t = std.testing;

fn gridRig(rig: *Rig, cfg: kit.controls.Config) !void {
    try rig.initScreen(t.allocator, cfg, .{ 240, 900 }, "PadGrid");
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

test "nav: a node hidden through its ancestor is not a target" {
    var rig: Rig = undefined;
    try gridRig(&rig, .{});
    defer rig.deinit();
    const c = &rig.c;
    _ = try c.focus(rig.id("R2C2"));
    // Group/InGroup is a button itself, but its parent is hidden: Lone is next.
    try t.expect(try c.nav(.down));
    try expectFocus(&rig, "Lone");
    try c.screen.node(rig.id("Group")).set(.visible, true);
    _ = try c.focus(rig.id("R2C2"));
    try t.expect(try c.nav(.down));
    try expectFocus(&rig, "Group/InGroup");
}

test "nav: a modal popup scopes the move, and a focus outside it starts over inside" {
    var rig: Rig = undefined;
    try gridRig(&rig, .{});
    defer rig.deinit();
    const c = &rig.c;
    _ = try c.focus(rig.id("R1C1"));
    try c.openPopup(rig.id("Modal"), .{ .at = .{ 20, 800 }, .dismiss_outside = true });
    try expectFocus(&rig, "Modal/M1");
    try t.expect(try c.nav(.right));
    try expectFocus(&rig, "Modal/M2");
    try t.expect(!try c.nav(.right));
    try t.expect(!try c.nav(.up)); // the grid above is out of reach
    try expectFocus(&rig, "Modal/M2");
    try t.expect(try c.nav(.left));
    try expectFocus(&rig, "Modal/M1");
    // A focus put outside the open modal counts as none: the first control inside takes the move, whatever its direction.
    _ = try c.focus(rig.id("R1C1"));
    try t.expect(try c.nav(.left));
    try expectFocus(&rig, "Modal/M1");
    _ = try c.focus(rig.id("R2C2"));
    try t.expect(try c.navigate(.down));
    try expectFocus(&rig, "Modal/M1");
}

test "nav: moving to a control in a scroll view scrolls it into view" {
    var rig: Rig = undefined;
    try gridRig(&rig, .{});
    defer rig.deinit();
    const c = &rig.c;
    const form = rig.id("Form");
    _ = try c.focus(rig.id("Form/Clip/Inner/F1"));
    try t.expectEqual(@as(f32, 0), c.scrollOffset(form).?[1]);
    try t.expect(try c.nav(.down));
    try t.expect(try c.nav(.down));
    try expectFocus(&rig, "Form/Clip/Inner/F3");
    try t.expect(c.scrollOffset(form).?[1] > 0);
}

test "nav: a list keeps up and down while it moves, and lets the focus go at its ends and when empty" {
    var rig: Rig = undefined;
    try gridRig(&rig, .{});
    defer rig.deinit();
    const c = &rig.c;
    const list = rig.id("List");
    try c.setRows(list, "LRow", .{});
    try c.setItems(list, &.{ "a", "b", "c" });
    _ = try c.focus(list);
    try t.expect(try c.nav(.down));
    try t.expect(try c.nav(.down));
    try t.expect(try c.nav(.down));
    try expectFocus(&rig, "List");
    try t.expect(try c.nav(.down)); // the last row: the focus goes on to the tree
    try expectFocus(&rig, "Tree");
    _ = try c.focus(list);
    try t.expect(try c.nav(.up)); // moves the cursor to row 1
    try expectFocus(&rig, "List");
    try t.expect(try c.nav(.up));
    try t.expect(try c.nav(.up)); // first row: the focus goes up to the button above
    try expectFocus(&rig, "Below");
    try c.setItems(list, &.{});
    _ = try c.focus(list);
    try t.expect(try c.nav(.down)); // an empty list leaves at once
    try expectFocus(&rig, "Tree");
}

test "nav: a tree expands, collapses and moves with left and right, and a leaf lets the focus go" {
    var rig: Rig = undefined;
    try gridRig(&rig, .{});
    defer rig.deinit();
    const c = &rig.c;
    var scene = try Scene.init(t.allocator, 2, 2, false);
    defer scene.deinit();
    const tree = rig.id("Tree");
    try c.setRows(tree, "TreeRow", .{});
    try c.setNodes(tree, scene.nodes);
    _ = try c.focus(tree);
    try t.expect(try c.nav(.down)); // the first row, "Scene"
    try t.expect(try c.nav(.right)); // expands it
    try expectFocus(&rig, "Tree");
    try t.expect(try c.nav(.right)); // goes to its first child
    try expectFocus(&rig, "Tree");
    try t.expect(try c.nav(.left)); // back to the parent
    try t.expect(try c.nav(.left)); // collapses it
    try expectFocus(&rig, "Tree");
    try t.expect(try c.nav(.down)); // Tail A, a leaf
    try t.expect(try c.nav(.down));
    try expectFocus(&rig, "Tree");
    try t.expect(try c.nav(.up));
    try t.expect(try c.nav(.right)); // a leaf has nothing to expand: the focus moves to the right
    try t.expect(c.focused().? != tree);
}

test "nav: a text input owns the keyboard's directions and Enter, and a pad can leave it" {
    var rig: Rig = undefined;
    try gridRig(&rig, .{});
    defer rig.deinit();
    const c = &rig.c;
    _ = try c.focus(rig.id("Form/Clip/Inner/F1"));
    try t.expect(!try c.navKey(.down));
    try t.expect(!try c.navKey(.activate));
    try expectFocus(&rig, "Form/Clip/Inner/F1");
    try t.expect(try c.nav(.down));
    try expectFocus(&rig, "Form/Clip/Inner/F2");
    try t.expect(try c.navKey(.back)); // back ends the field's focus
    try expectFocus(&rig, null);
}

test "nav: a non-modal popup above a modal keeps its focus, and a lazily filled tree node stays focused while it expands" {
    var rig: Rig = undefined;
    try gridRig(&rig, .{});
    defer rig.deinit();
    const c = &rig.c;
    try c.openPopup(rig.id("Modal"), .{ .at = .{ 20, 800 }, .dismiss_outside = true });
    try c.openPopup(rig.id("Pop"), .{ .at = .{ 90, 850 }, .dismiss_outside = false });
    try expectFocus(&rig, "Pop/P1");
    // The focus inside the popup above the modal is not "outside": the move starts from it, up to the modal button over it.
    try t.expect(try c.nav(.up));
    try expectFocus(&rig, "Modal/M2");

    var nodes = [_]kit.tree.Node{
        .{ .depth = 0, .has_children = true, .label = "Lazy" },
        .{ .depth = 0, .has_children = false, .label = "Other" },
    };
    const tree = rig.id("Tree");
    try c.setRows(tree, "TreeRow", .{});
    try c.setNodes(tree, &nodes);
    try c.closePopup(rig.id("Pop"));
    try c.closePopup(rig.id("Modal"));
    _ = try c.focus(tree);
    try t.expect(try c.nav(.down)); // the first row, "Lazy"
    try t.expect(try c.nav(.right)); // expands it; its children are not there yet, so the row count does not change
    try t.expect(nodes[0].expanded);
    try expectFocus(&rig, "Tree");
}
