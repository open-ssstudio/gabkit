//! Tests of the property grid (U4e) over the `Editors` screen of `testdata/` (520 x 400): the grid is 300 x 200 at (220, 10)
//! with rows of 24 px and a name column of 150 px, so a value column of 150 px starts at x = 370. Number fields, check
//! boxes, dropdowns and buttons use the alpha codes of `controls_test.zig`.
const std = @import("std");
const ui = @import("gk_ui");
const kit = @import("gk_ui_controls");
const base = @import("controls_test.zig");
const Rig = base.Rig;
const code = base.code;
const Prop = kit.props.Prop;
const Value = kit.props.Value;
const Id = ui.host.Id;
const t = std.testing;

const modes = [_][]const u8{ "Add", "Multiply", "Screen" };

/// Section "Transform" (0), then Visible (1), Count (2), Alpha (3), Position (4), Bounds (5), Blend (6), Tint (7),
/// Title (8), Sprite (9), Id (10, read only), then section "Extra" (11) and `extra` integer properties.
fn makeProps(a: std.mem.Allocator, extra: usize) ![]Prop {
    const list = try a.alloc(Prop, 12 + extra);
    list[0] = .{ .name = "Transform", .kind = .section };
    list[1] = .{ .name = "Visible", .kind = .bool, .value = .{ .bool = true }, .default = .{ .bool = true }, .desc = "Shows the node" };
    list[2] = .{ .name = "Count", .kind = .int, .value = .{ .int = 5 }, .default = .{ .int = 1 }, .min = 0, .max = 100, .desc = "How many" };
    list[3] = .{ .name = "Alpha", .kind = .float, .value = .{ .float = 0.5 }, .default = .{ .float = 0.5 }, .min = 0, .max = 1, .step = 0.05, .decimals = 2, .desc = "Opacity" };
    list[4] = .{ .name = "Position", .kind = .vec2, .value = .{ .vec2 = .{ 10, 20 } }, .default = .{ .vec2 = .{ 0, 0 } }, .min = -1000, .max = 1000, .step = 1, .decimals = 1 };
    list[5] = .{ .name = "Bounds", .kind = .rect, .value = .{ .rect = .{ 0, 0, 100, 50 } }, .min = 0, .max = 1000, .step = 1, .decimals = 0 };
    list[6] = .{ .name = "Blend", .kind = .choice, .value = .{ .choice = 1 }, .default = .{ .choice = 0 }, .items = &modes };
    list[7] = .{ .name = "Tint", .kind = .color, .value = .{ .color = .{ 255, 128, 0, 255 } } };
    list[8] = .{ .name = "Title", .kind = .string, .value = .{ .string = "Hello" } };
    list[9] = .{ .name = "Sprite", .kind = .asset, .value = .{ .string = "ui/a.png" } };
    list[10] = .{ .name = "Id", .kind = .string, .value = .{ .string = "node_17" }, .read_only = true };
    list[11] = .{ .name = "Extra", .kind = .section };
    for (list[12..], 0..) |*p, i| p.* = .{ .name = "Extra value", .kind = .int, .value = .{ .int = @intCast(i) }, .min = 0, .max = 1000 };
    return list;
}

fn gridRig(rig: *Rig, a: std.mem.Allocator, cfg: kit.controls.Config, list: []Prop) !Id {
    try rig.initScreen(a, cfg, .{ 520, 400 }, "Editors");
    const c = &rig.c;
    const grid = rig.id("Grid");
    try c.setRows(rig.id("Drop/List"), "LRow", .{});
    try c.setRows(grid, "PropRow", .{});
    try c.setTooltipNode(rig.id("Tip"));
    try c.setProps(grid, list, rig.id("Drop"));
    c.clearEvents();
    return grid;
}

fn part(rig: *Rig, index: u32, name: []const u8) Id {
    const row = rig.c.propRowNode(rig.id("Grid"), index).?;
    return rig.screen.runtime.findFrom(row, name).?;
}

fn shown(rig: *Rig, index: u32, name: []const u8) bool {
    return rig.screen.runtime.readNode(part(rig, index, name)).?.p.visible;
}

fn alphaOf(rig: *Rig, id: Id) u8 {
    return rig.screen.runtime.readNode(id).?.p.alpha;
}

fn textOf(rig: *Rig, id: Id) []const u8 {
    return rig.screen.runtime.readNode(id).?.p.text.?.str.literal;
}

fn centre(rig: *Rig, id: Id) ![2]f32 {
    const r = (try rig.screen.read(id)).rect;
    return .{ r.x + r.w / 2, r.y + r.h / 2 };
}

fn clickPart(rig: *Rig, index: u32, name: []const u8) !void {
    const p = try centre(rig, part(rig, index, name));
    try rig.click(p[0], p[1]);
}

/// Scrolls so that property `index` (no section collapsed) is the top row.
fn scrollTo(rig: *Rig, index: u32) !void {
    try rig.c.scrollTo(rig.id("Grid"), 0, 24 * @as(f32, @floatFromInt(index)));
}

/// The next event of `kind` for the grid, skipping the presses and clicks of the grid itself and of popups.
fn find(c: *kit.Controls, kind: kit.controls.EventKind) !kit.controls.Event {
    while (c.poll()) |e| if (e.kind == kind) return e;
    return error.NoEvent;
}

fn expectNone(c: *kit.Controls) !void {
    try t.expect(c.poll() == null);
}

test "property grid: rows show the parts their kind needs, the values, the reset affordance and the sections" {
    const list = try makeProps(t.allocator, 0);
    defer t.allocator.free(list);
    var rig: Rig = undefined;
    const grid = try gridRig(&rig, t.allocator, .{}, list);
    defer rig.deinit();
    const c = &rig.c;
    try t.expectEqual(@as(?kit.controls.Kind, .property_grid), c.kindOf(grid));
    try t.expectEqual(@as(f32, 12 * 24), c.contentHeight(grid).?);
    // The section header.
    try t.expectEqualStrings("Transform", textOf(&rig, part(&rig, 0, "Name")));
    try t.expect(shown(&rig, 0, "Expander") and !shown(&rig, 0, "Check") and !shown(&rig, 0, "Num1"));
    try t.expectEqual(@as(u8, 20), alphaOf(&rig, part(&rig, 0, "Expander")));
    // bool: a check box, on, no reset (it is the default).
    try t.expect(shown(&rig, 1, "Check") and !shown(&rig, 1, "Num1") and !shown(&rig, 1, "Reset") and !shown(&rig, 1, "Expander"));
    try t.expectEqual(code(base.enabled, base.on), alphaOf(&rig, part(&rig, 1, "Check")));
    try t.expectEqual(@as(f32, 150), rig.screen.runtime.readNode(part(&rig, 1, "Name")).?.p.size.w.px);
    // int: one number field, a reset because 5 is not 1.
    try t.expect(shown(&rig, 2, "Num1") and !shown(&rig, 2, "Num2") and shown(&rig, 2, "Reset"));
    try t.expectEqualStrings("5", numText(&rig, 2, "Num1"));
}

fn numText(rig: *Rig, index: u32, field: []const u8) []const u8 {
    const n = rig.screen.runtime.findFrom(part(rig, index, field), "Value").?;
    return textOf(rig, n);
}

test "property grid: values of every kind" {
    const list = try makeProps(t.allocator, 0);
    defer t.allocator.free(list);
    var rig: Rig = undefined;
    _ = try gridRig(&rig, t.allocator, .{}, list);
    defer rig.deinit();
    try t.expectEqualStrings("5", numText(&rig, 2, "Num1"));
    try t.expectEqualStrings("0.50", numText(&rig, 3, "Num1"));
    try t.expect(!shown(&rig, 3, "Reset")); // equal to its default
    try t.expect(shown(&rig, 4, "Num1") and shown(&rig, 4, "Num2") and !shown(&rig, 4, "Num3") and shown(&rig, 4, "Reset"));
    try t.expectEqualStrings("10.0", numText(&rig, 4, "Num1"));
    try t.expectEqualStrings("20.0", numText(&rig, 4, "Num2"));
    try t.expect(shown(&rig, 5, "Num4") and !shown(&rig, 5, "Reset")); // a rect without a default
    try t.expectEqualStrings("100", numText(&rig, 5, "Num3"));
    try t.expect(shown(&rig, 6, "Drop") and !shown(&rig, 6, "Check") and shown(&rig, 6, "Reset"));
    try t.expectEqualStrings("Multiply", textOf(&rig, rig.screen.runtime.findFrom(part(&rig, 6, "Drop"), "Label").?));
    try t.expect(shown(&rig, 7, "Swatch") and !shown(&rig, 7, "Text"));
    try t.expect(shown(&rig, 8, "Text") and !shown(&rig, 8, "Pick"));
    try t.expectEqualStrings("Hello", textOf(&rig, part(&rig, 8, "Text")));
    try t.expect(shown(&rig, 9, "Text") and shown(&rig, 9, "Pick"));
    // Read only: plain text, no editor, no reset.
    try t.expect(shown(&rig, 10, "Text") and !shown(&rig, 10, "Reset"));
    try t.expectEqualStrings("node_17", textOf(&rig, part(&rig, 10, "Text")));
    try t.expectError(error.InvalidValue, rig.c.setPropValue(rig.id("Grid"), 2, .{ .bool = true }));
    try t.expectError(error.InvalidValue, rig.c.setPropValue(rig.id("Grid"), 99, .{ .int = 1 }));
}

test "property grid: vec3 and rotation show three number fields and commit typed values" {
    const list = try t.allocator.alloc(Prop, 3);
    defer t.allocator.free(list);
    const euler: [3]f32 = .{ 10.12345, 20.12345, 30.23456 };
    list[0] = .{ .name = "Position", .kind = .vec3, .value = .{ .vec3 = .{ 1, 2, 3 } }, .default = .{ .vec3 = .{ 0, 0, 0 } }, .step = 1, .decimals = 1 };
    list[1] = .{ .name = "Rotation", .kind = .rotation, .value = .{ .rotation = kit.props.rotationFromDegrees(euler) }, .rotation_hint = euler, .default = .{ .rotation = kit.props.rotationFromDegrees(.{ 0, 0, 0 }) }, .step = 1, .decimals = 1 };
    list[2] = .{ .name = "World position", .kind = .vec3, .value = .{ .vec3 = .{ 4, 5, 6 } }, .read_only = true };
    var rig: Rig = undefined;
    const grid = try gridRig(&rig, t.allocator, .{}, list);
    defer rig.deinit();
    const c = &rig.c;

    try t.expect(shown(&rig, 0, "Num1") and shown(&rig, 0, "Num2") and shown(&rig, 0, "Num3") and !shown(&rig, 0, "Num4"));
    try t.expectEqualStrings("3.0", numText(&rig, 0, "Num3"));
    try t.expect(shown(&rig, 1, "Num1") and shown(&rig, 1, "Num2") and shown(&rig, 1, "Num3") and !shown(&rig, 1, "Num4"));
    try t.expectEqualStrings("10.1", numText(&rig, 1, "Num1"));
    try t.expectEqualStrings("20.1", numText(&rig, 1, "Num2"));
    try t.expectEqualStrings("30.2", numText(&rig, 1, "Num3"));
    try t.expect(shown(&rig, 2, "Text") and !shown(&rig, 2, "Num1") and !shown(&rig, 2, "Reset"));

    // A vec3 field edit is live and its component is identified for mixed selections.
    var p = try centre(&rig, part(&rig, 0, "Num3"));
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0] + 16, p[1]);
    var e = try find(c, .prop_changed);
    try t.expectEqual(@as(u32, 0), e.index);
    try t.expectEqual(@as(u32, 2), e.aux);
    try t.expectEqual(@as(f32, 5), e.prop.vec3[2]);
    try c.pointerUp(1, p[0] + 16, p[1]);
    e = try find(c, .prop_committed);
    try t.expectEqual(@as(u32, 2), e.aux);
    try c.setPropValue(grid, 0, e.prop);
    try t.expectEqualStrings("5.0", numText(&rig, 0, "Num3"));

    // A rotation field edit converts Euler degrees to quaternion storage and ends in one commit.
    p = try centre(&rig, part(&rig, 1, "Num2"));
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0] + 16, p[1]);
    e = try find(c, .prop_changed);
    try t.expectEqual(@as(u32, 1), e.index);
    try t.expectEqual(@as(u32, 1), e.aux);
    const changed_euler = list[1].rotation_hint.?;
    try t.expectApproxEqAbs(@as(f32, 10.12345), changed_euler[0], 1e-5);
    try t.expectApproxEqAbs(@as(f32, 22), changed_euler[1], 1e-5);
    try t.expectApproxEqAbs(@as(f32, 30.23456), changed_euler[2], 1e-5);
    const full_precision = kit.props.rotationFromDegrees(.{ 10.12345, 22, 30.23456 });
    for (e.prop.rotation, full_precision) |actual, expected| try t.expectApproxEqAbs(expected, actual, 1e-6);
    try c.pointerUp(1, p[0] + 16, p[1]);
    e = try find(c, .prop_committed);
    for (e.prop.rotation, full_precision) |actual, expected| try t.expectApproxEqAbs(expected, actual, 1e-6);
    try c.setPropValue(grid, 1, e.prop);
    try t.expectEqualStrings("22.0", numText(&rig, 1, "Num2"));

    // Editing Y beyond 90 degrees preserves the branch when X changes afterward.
    list[1].rotation_hint = .{ 10, 0, 0 };
    try c.setPropValue(grid, 1, .{ .rotation = kit.props.rotationFromDegrees(.{ 10, 0, 0 }) });
    try c.setValue(part(&rig, 1, "Num2"), 120);
    e = try find(c, .prop_changed);
    try t.expectEqualSlices(f32, &.{ 10, 120, 0 }, &list[1].rotation_hint.?);
    try c.setPropValue(grid, 1, e.prop);
    try c.setValue(part(&rig, 1, "Num1"), 0);
    e = try find(c, .prop_changed);
    try t.expectEqualSlices(f32, &.{ 0, 120, 0 }, &list[1].rotation_hint.?);
    const expected_branch = kit.props.rotationFromDegrees(.{ 0, 120, 0 });
    for (e.prop.rotation, expected_branch) |actual, expected| try t.expectApproxEqAbs(expected, actual, 1e-6);

    // Clicking a vec3 field keeps the editor path and the field index used by the caller.
    p = try centre(&rig, part(&rig, 0, "Num2"));
    try rig.click(p[0], p[1]);
    e = try find(c, .edit_request);
    try t.expectEqual(@as(u32, 0), e.index);
    try t.expectEqual(@as(u32, 1), e.aux);

    // Reset stores the original quaternion value and hides once it is applied.
    try clickPart(&rig, 1, "Reset");
    e = try find(c, .reset);
    try t.expectEqual(@as(u32, 1), e.index);
    try c.setPropValue(grid, 1, list[1].default.?);
    try t.expect(!shown(&rig, 1, "Reset"));

    try c.setPropMixed(grid, 0);
    try t.expectEqualStrings("\u{2014}", numText(&rig, 0, "Num1"));
    p = try centre(&rig, part(&rig, 0, "Num1"));
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0] + 16, p[1]);
    e = try find(c, .prop_changed);
    try t.expectEqual(@as(u32, 0), e.aux);
}

test "rotation props without an Euler hint follow an externally replaced quaternion" {
    const list = try t.allocator.alloc(Prop, 1);
    defer t.allocator.free(list);
    list[0] = .{ .name = "Rotation", .kind = .rotation, .value = .{ .rotation = kit.props.rotationFromDegrees(.{ 0, 0, 0 }) }, .decimals = 1 };
    var rig: Rig = undefined;
    const grid = try gridRig(&rig, t.allocator, .{}, list);
    defer rig.deinit();

    try rig.c.setValue(part(&rig, 0, "Num2"), 120);
    const edited = try find(&rig.c, .prop_changed);
    try t.expect(list[0].rotation_hint == null);

    try rig.c.setPropValue(grid, 0, .{ .rotation = kit.props.rotationFromDegrees(.{ 20, 30, 10 }) });
    try t.expectEqualStrings("20.0", numText(&rig, 0, "Num1"));
    try t.expectEqualStrings("30.0", numText(&rig, 0, "Num2"));
    try t.expectEqualStrings("10.0", numText(&rig, 0, "Num3"));
    try t.expect(edited.prop == .rotation);
}

test "property grid: Euler quaternion conversion is normalized and handles gimbal lock" {
    const ordinary = kit.props.rotationFromDegrees(.{ 37, -28, 119 });
    const round_trip = kit.props.rotationFromDegrees(kit.props.rotationToDegrees(ordinary));
    var dot: f32 = 0;
    for (ordinary, round_trip) |a, b| dot += a * b;
    try t.expect(@abs(@abs(dot) - 1) < 1e-5);

    for ([_]f32{ -90, 90 }) |pitch| {
        const at_lock = kit.props.rotationFromDegrees(.{ 25, pitch, 47 });
        const from_lock = kit.props.rotationFromDegrees(kit.props.rotationToDegrees(at_lock));
        dot = 0;
        for (at_lock, from_lock) |a, b| dot += a * b;
        try t.expect(@abs(@abs(dot) - 1) < 1e-5);

        const identity_axis = kit.props.rotationFromDegrees(.{ 0, pitch, 0 });
        const negated: [4]f32 = .{ -identity_axis[0], -identity_axis[1], -identity_axis[2], -identity_axis[3] };
        const positive_euler = kit.props.rotationToDegrees(identity_axis);
        const negative_euler = kit.props.rotationToDegrees(negated);
        try t.expectEqual(@as(f32, 0), positive_euler[2]);
        try t.expectEqual(@as(f32, 0), negative_euler[2]);
        try t.expectEqual(pitch, positive_euler[1]);
        try t.expectEqual(pitch, negative_euler[1]);
        const from_negated = kit.props.rotationFromDegrees(negative_euler);
        dot = 0;
        for (identity_axis, from_negated) |a, b| dot += a * b;
        try t.expect(@abs(@abs(dot) - 1) < 1e-5);
    }

    const invalid = kit.props.rotationToDegrees(.{ std.math.nan(f32), 0, 0, 0 });
    try t.expectEqual([3]f32{ 0, 0, 0 }, invalid);
}

test "property grid: a bool, a reset and setPropValue; edits are events, the caller applies them" {
    const list = try makeProps(t.allocator, 0);
    defer t.allocator.free(list);
    var rig: Rig = undefined;
    const grid = try gridRig(&rig, t.allocator, .{}, list);
    defer rig.deinit();
    const c = &rig.c;
    try clickPart(&rig, 1, "Check");
    var e = try rig.nextEvent(.prop_changed, "Grid");
    try t.expectEqual(@as(u32, 1), e.index);
    try t.expectEqual(false, e.prop.bool);
    e = try rig.nextEvent(.prop_committed, "Grid");
    try t.expectEqual(false, e.prop.bool);
    try expectNone(c); // the check box's own clicked, toggled and the press are not the caller's
    // Nothing changed in the data until the caller says so.
    try t.expectEqual(true, list[1].value.bool);
    try c.setPropValue(grid, 1, .{ .bool = false });
    try expectNone(c);
    try t.expectEqual(false, list[1].value.bool);
    try t.expect(shown(&rig, 1, "Reset"));
    try t.expectEqual(code(base.enabled, base.off), alphaOf(&rig, part(&rig, 1, "Check")));
    try clickPart(&rig, 1, "Reset");
    e = try rig.nextEvent(.reset, "Grid");
    try t.expectEqual(@as(u32, 1), e.index);
    try expectNone(c);
    try c.setPropValue(grid, 1, list[1].default.?);
    try t.expect(!shown(&rig, 1, "Reset"));
    try t.expectEqual(code(base.enabled, base.on), alphaOf(&rig, part(&rig, 1, "Check")));
}

test "property grid: scrubbing a number field changes it live and commits on release; a click asks for editing" {
    const list = try makeProps(t.allocator, 0);
    defer t.allocator.free(list);
    var rig: Rig = undefined;
    const grid = try gridRig(&rig, t.allocator, .{}, list);
    defer rig.deinit();
    const c = &rig.c;
    // int: 8 px per step, step 1: 40 px is five steps.
    var p = try centre(&rig, part(&rig, 2, "Num1"));
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0] + 40, p[1]);
    var e = try rig.nextEvent(.prop_changed, "Grid");
    try t.expectEqual(@as(u32, 2), e.index);
    try t.expectEqual(@as(i64, 10), e.prop.int);
    try c.pointerUp(1, p[0] + 40, p[1]);
    e = try rig.nextEvent(.prop_committed, "Grid");
    try t.expectEqual(@as(i64, 10), e.prop.int);
    try expectNone(c);
    try c.setPropValue(grid, 2, e.prop);
    try t.expectEqualStrings("10", numText(&rig, 2, "Num1"));
    // float with a step of 0.05.
    p = try centre(&rig, part(&rig, 3, "Num1"));
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0] + 16, p[1]);
    e = try rig.nextEvent(.prop_changed, "Grid");
    try t.expectApproxEqAbs(@as(f64, 0.6), e.prop.float, 1e-6);
    try c.pointerUp(1, p[0] + 16, p[1]);
    _ = try rig.nextEvent(.prop_committed, "Grid");
    try c.setPropValue(grid, 3, e.prop);
    try t.expectEqualStrings("0.60", numText(&rig, 3, "Num1"));
    try t.expect(shown(&rig, 3, "Reset"));
    // vec2: the event holds both components.
    p = try centre(&rig, part(&rig, 4, "Num2"));
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0] + 16, p[1]);
    e = try rig.nextEvent(.prop_changed, "Grid");
    try t.expectEqual(@as(f32, 10), e.prop.vec2[0]);
    try t.expectEqual(@as(f32, 22), e.prop.vec2[1]);
    try c.pointerUp(1, p[0] + 16, p[1]);
    _ = try rig.nextEvent(.prop_committed, "Grid");
    try expectNone(c);
    // A click without a drag: the caller swaps in a TextInput; `aux` names the field of a rect.
    p = try centre(&rig, part(&rig, 2, "Num1"));
    try rig.click(p[0], p[1]);
    e = try rig.nextEvent(.edit_request, "Grid");
    try t.expectEqual(@as(u32, 2), e.index);
    try t.expectEqual(@as(u32, 0), e.aux);
    p = try centre(&rig, part(&rig, 5, "Num3"));
    try rig.click(p[0], p[1]);
    e = try rig.nextEvent(.edit_request, "Grid");
    try t.expectEqual(@as(u32, 5), e.index);
    try t.expectEqual(@as(u32, 2), e.aux);
    try expectNone(c);
    // The range holds: a scrub past it clamps.
    p = try centre(&rig, part(&rig, 3, "Num1"));
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0] + 300, p[1]);
    e = try rig.nextEvent(.prop_changed, "Grid");
    try t.expectApproxEqAbs(@as(f64, 1.0), e.prop.float, 1e-6);
    try c.pointerUp(1, p[0] + 300, p[1]);
}

test "property grid: an enum opens the shared popup with its items and a pick is one change; color, asset and text raise requests" {
    const list = try makeProps(t.allocator, 0);
    defer t.allocator.free(list);
    var rig: Rig = undefined;
    const grid = try gridRig(&rig, t.allocator, .{}, list);
    defer rig.deinit();
    const c = &rig.c;
    const drop = rig.id("Drop");
    try clickPart(&rig, 6, "Drop");
    try t.expect(c.isPopupOpen(drop));
    while (c.poll()) |e| try t.expect(e.kind != .prop_changed);
    const popup_list = rig.id("Drop/List");
    try t.expectEqual(@as(?u32, 1), c.selectedIndex(popup_list));
    const row = try centre(&rig, c.rowNode(popup_list, 2).?);
    try rig.click(row[0], row[1]);
    var e = try find(c, .prop_changed);
    try t.expectEqual(@as(u32, 6), e.index);
    try t.expectEqual(@as(u32, 2), e.prop.choice);
    e = try rig.nextEvent(.prop_committed, "Grid");
    try t.expectEqual(@as(u32, 2), e.prop.choice);
    try t.expect(!c.isPopupOpen(drop));
    try c.setPropValue(grid, 6, e.prop);
    try t.expectEqualStrings("Screen", textOf(&rig, rig.screen.runtime.findFrom(part(&rig, 6, "Drop"), "Label").?));
    c.clearEvents();

    // A swatch, a pick button, the text of a string and of an asset; a read-only text asks for nothing.
    try clickPart(&rig, 7, "Swatch");
    try t.expectEqual(@as(u32, 7), (try find(c, .color_request)).index);
    try scrollTo(&rig, 6);
    try clickPart(&rig, 9, "Pick");
    try t.expectEqual(@as(u32, 9), (try find(c, .pick_request)).index);
    try clickPart(&rig, 8, "Text");
    try t.expectEqual(@as(u32, 8), (try find(c, .edit_request)).index);
    try clickPart(&rig, 9, "Text");
    try t.expectEqual(@as(u32, 9), (try find(c, .edit_request)).index);
    try clickPart(&rig, 10, "Text");
    while (c.poll()) |extra| try t.expect(extra.kind != .edit_request);
    try c.setPropValue(grid, 8, .{ .string = "World" });
    try t.expectEqualStrings("World", textOf(&rig, part(&rig, 8, "Text")));
}

test "property grid: a colour row can show a label and a pick button; the flags are per row" {
    const list = try makeProps(t.allocator, 0);
    defer t.allocator.free(list);
    var rig: Rig = undefined;
    const grid = try gridRig(&rig, t.allocator, .{}, list);
    defer rig.deinit();
    const c = &rig.c;
    // A plain colour row: a swatch, no text, no pick button.
    try t.expect(shown(&rig, 7, "Swatch") and !shown(&rig, 7, "Text") and !shown(&rig, 7, "Pick"));
    list[7].label = "iron_dark";
    list[7].pick = true;
    try c.setProps(grid, list, rig.id("Drop"));
    try t.expect(shown(&rig, 7, "Swatch") and shown(&rig, 7, "Text") and shown(&rig, 7, "Pick"));
    try t.expectEqualStrings("iron_dark", textOf(&rig, part(&rig, 7, "Text")));
    // The swatch still raises `color_request`; the pick button raises `pick_request` for the row.
    c.clearEvents();
    try clickPart(&rig, 7, "Pick");
    try t.expectEqual(@as(u32, 7), (try find(c, .pick_request)).index);
    // A string row with the flag also gets the button.
    list[8].pick = true;
    try c.setProps(grid, list, rig.id("Drop"));
    try t.expect(shown(&rig, 8, "Pick"));
}

test "property grid: a mixed property shows a dash until the caller sets a value; sections collapse" {
    const list = try makeProps(t.allocator, 0);
    defer t.allocator.free(list);
    var rig: Rig = undefined;
    const grid = try gridRig(&rig, t.allocator, .{}, list);
    defer rig.deinit();
    const c = &rig.c;
    try c.setPropMixed(grid, 2);
    try t.expectEqualStrings("\u{2014}", numText(&rig, 2, "Num1"));
    try t.expect(!shown(&rig, 2, "Reset"));
    try c.setPropMixed(grid, 1);
    try t.expectEqual(code(base.enabled, base.indeterminate), alphaOf(&rig, part(&rig, 1, "Check")));
    try c.setPropMixed(grid, 6);
    try t.expectEqualStrings("\u{2014}", textOf(&rig, rig.screen.runtime.findFrom(part(&rig, 6, "Drop"), "Label").?));
    try c.setPropMixed(grid, 7);
    try t.expect(!shown(&rig, 7, "Swatch") and shown(&rig, 7, "Text"));
    try t.expectEqualStrings("\u{2014}", textOf(&rig, part(&rig, 7, "Text")));
    try c.setPropValue(grid, 2, .{ .int = 7 });
    try t.expectEqualStrings("7", numText(&rig, 2, "Num1"));
    try t.expect(!list[2].mixed);
    // Clicking the check box of a mixed bool turns it on.
    try clickPart(&rig, 1, "Check");
    try t.expect((try rig.nextEvent(.prop_changed, "Grid")).prop.bool);
    c.clearEvents();

    // A click on a section header collapses it: the properties below, up to the next section, leave.
    const head = try centre(&rig, part(&rig, 0, "Name"));
    try rig.click(head[0], head[1]);
    const e = try find(c, .toggled);
    try t.expectEqual(@as(?bool, false), e.checked);
    try t.expect(list[0].collapsed);
    try t.expectEqual(@as(f32, 2 * 24), c.contentHeight(grid).?);
    try t.expect(c.propRowNode(grid, 1) == null);
    try t.expectEqual(@as(u8, 10), alphaOf(&rig, part(&rig, 0, "Expander")));
    try t.expectEqualStrings("Extra", textOf(&rig, part(&rig, 11, "Name")));
    try c.setSectionCollapsed(grid, 0, false);
    try t.expectEqual(@as(f32, 12 * 24), c.contentHeight(grid).?);
    try t.expect(c.propRowNode(grid, 1) != null);
    try t.expectError(error.InvalidValue, c.setSectionCollapsed(grid, 1, true));
}

test "property grid: the divider drags the shared name column, within limits" {
    const list = try makeProps(t.allocator, 0);
    defer t.allocator.free(list);
    var rig: Rig = undefined;
    const grid = try gridRig(&rig, t.allocator, .{}, list);
    defer rig.deinit();
    const c = &rig.c;
    try t.expectEqual(@as(?f32, 150), c.nameWidth(grid));
    const div = rig.id("Grid/Divider");
    var p = try centre(&rig, div);
    try t.expectEqual(@as(f32, 370), p[0]);
    try c.pointerDown(1, p[0], 100);
    try c.pointerMove(1, p[0] + 30, 100);
    try c.pointerUp(1, p[0] + 30, 100);
    try expectNone(c);
    try t.expectEqual(@as(?f32, 180), c.nameWidth(grid));
    try t.expectEqual(@as(f32, 180), rig.screen.runtime.readNode(part(&rig, 2, "Name")).?.p.size.w.px);
    p = try centre(&rig, div);
    try t.expectEqual(@as(f32, 400), p[0]);
    // The value column moved with it.
    try t.expectEqual(@as(f32, 220 + 180), (try rig.screen.read(part(&rig, 2, "Num1"))).rect.x);
    try c.pointerDown(1, p[0], 100);
    try c.pointerMove(1, p[0] + 500, 100);
    try c.pointerUp(1, p[0] + 500, 100);
    try t.expectEqual(@as(?f32, 260), c.nameWidth(grid));
    try c.setNameWidth(grid, 5);
    try t.expectEqual(@as(?f32, 40), c.nameWidth(grid));
}

test "property grid: tooltips show the description of the control or the row under the mouse" {
    const list = try makeProps(t.allocator, 0);
    defer t.allocator.free(list);
    var rig: Rig = undefined;
    _ = try gridRig(&rig, t.allocator, .{ .device = .mouse, .tooltip_delay = 0.5 }, list);
    defer rig.deinit();
    const c = &rig.c;
    const tip = rig.id("Tip");
    const label = rig.id("Tip/Label");
    var p = try centre(&rig, part(&rig, 2, "Num1"));
    try c.hover(p[0], p[1]);
    try c.step(0.6);
    try t.expect(rig.screen.runtime.readNode(tip).?.p.visible);
    try t.expectEqualStrings("How many", textOf(&rig, label));
    // The name of another row: its own description after the delay.
    p = try centre(&rig, part(&rig, 3, "Name"));
    try c.hover(p[0], p[1]);
    try t.expect(!rig.screen.runtime.readNode(tip).?.p.visible);
    try c.step(0.6);
    try t.expectEqualStrings("Opacity", textOf(&rig, label));
    // Another name while it shows: the tooltip starts over for that row.
    p = try centre(&rig, part(&rig, 1, "Name"));
    try c.hover(p[0], p[1]);
    try t.expect(!rig.screen.runtime.readNode(tip).?.p.visible);
    try c.step(0.6);
    try t.expectEqualStrings("Shows the node", textOf(&rig, label));
    try c.hoverLeave();
    try t.expect(!rig.screen.runtime.readNode(tip).?.p.visible);
}

fn churn(rig: *Rig, grid: Id) !void {
    const c = &rig.c;
    try c.scrollTo(grid, 0, 0);
    for (0..40) |i| {
        try c.hover(450, 20 + @as(f32, @floatFromInt(i % 8)) * 24);
        try c.wheel(450, 100, 0, 48);
        try c.step(1.0 / 60.0);
    }
    for (0..40) |_| {
        try c.wheel(450, 100, 0, -48);
        try c.step(1.0 / 60.0);
    }
    try c.scrollTo(grid, 0, 0);
    try c.step(0.6);
    // Check box, reset, scrub, edit request, dropdown, swatch.
    try clickPart(rig, 1, "Check");
    try c.setPropValue(grid, 1, .{ .bool = false });
    try clickPart(rig, 1, "Reset");
    try c.setPropValue(grid, 1, .{ .bool = true });
    var p = try centre(rig, part(rig, 2, "Num1"));
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0] + 24, p[1]);
    try c.pointerMove(1, p[0] + 40, p[1]);
    try c.pointerUp(1, p[0] + 40, p[1]);
    try c.setPropValue(grid, 2, .{ .int = 10 });
    try rig.click(p[0], p[1]);
    try clickPart(rig, 6, "Drop");
    const popup_list = rig.id("Drop/List");
    p = try centre(rig, c.rowNode(popup_list, 2).?);
    try rig.click(p[0], p[1]);
    try c.setPropValue(grid, 6, .{ .choice = 2 });
    try c.setPropMixed(grid, 3);
    try c.setPropValue(grid, 3, .{ .float = 0.25 });
    try c.setPropValue(grid, 4, .{ .vec2 = .{ 3, 4 } });
    try clickPart(rig, 7, "Swatch");
    try c.setPropValue(grid, 7, .{ .color = .{ 1, 2, 3, 4 } });
    // Sections collapse and expand, the divider drags.
    const head = try centre(rig, part(rig, 0, "Name"));
    try rig.click(head[0], head[1]);
    try rig.click(head[0], head[1]);
    const div = try centre(rig, rig.id("Grid/Divider"));
    try c.pointerDown(1, div[0], 100);
    try c.pointerMove(1, div[0] + 20, 100);
    try c.pointerMove(1, div[0], 100);
    try c.pointerUp(1, div[0], 100);
    try c.hover(450, 60);
    try c.step(0.6);
    try c.setPropValue(grid, 8, .{ .string = "Hello" });
    while (c.poll()) |_| {}
    try c.setPropValue(grid, 4, .{ .vec2 = .{ 10, 20 } });
    try c.setPropValue(grid, 2, .{ .int = 5 });
    try c.setPropValue(grid, 3, .{ .float = 0.5 });
    try c.setPropValue(grid, 7, .{ .color = .{ 255, 128, 0, 255 } });
    try c.setPropValue(grid, 6, .{ .choice = 1 });
}

test "property grid: scrolling 200 rows, editing, sections, popups and tooltips allocate nothing once warm" {
    const list = try makeProps(t.allocator, 200);
    defer t.allocator.free(list);
    var counter = std.testing.FailingAllocator.init(t.allocator, .{});
    var rig: Rig = undefined;
    const grid = try gridRig(&rig, counter.allocator(), .{ .device = .mouse }, list);
    defer rig.deinit();
    const c = &rig.c;
    // The text engine grows the cached layouts of the rows it meets until each has met its longest text.
    for (0..6) |_| try churn(&rig, grid);
    const before = counter.alloc_index;
    const bytes = counter.allocated_bytes;
    try churn(&rig, grid);
    try t.expectEqual(before, counter.alloc_index);
    try t.expectEqual(bytes, counter.allocated_bytes);
    try t.expectEqual(@as(usize, 0), c.dropped);
    // The recycled pool covers all 212 properties.
    try c.scrollTo(grid, 0, 24 * 150);
    try t.expectEqualStrings("Extra value", textOf(&rig, part(&rig, 160, "Name")));
}

// ── review fixes ─────────────────────────────────────────────────────────────────────────────

test "property grid: a field of a mixed vec2 is reported alone (aux), floats are rounded to what the field shows" {
    const list = try makeProps(t.allocator, 0);
    defer t.allocator.free(list);
    var rig: Rig = undefined;
    const grid = try gridRig(&rig, t.allocator, .{}, list);
    defer rig.deinit();
    const c = &rig.c;
    try c.setPropMixed(grid, 4);
    var p = try centre(&rig, part(&rig, 4, "Num2"));
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0] + 16, p[1]);
    var e = try find(c, .prop_changed);
    try t.expectEqual(@as(u32, 4), e.index);
    try t.expectEqual(@as(u32, 1), e.aux);
    try c.pointerUp(1, p[0] + 16, p[1]);
    e = try find(c, .prop_committed);
    try t.expectEqual(@as(u32, 1), e.aux);
    // A float comes out as the number the field shows, not as its f32 neighbour.
    p = try centre(&rig, part(&rig, 3, "Num1"));
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0] + 16, p[1]);
    e = try find(c, .prop_changed);
    try t.expectEqual(@as(f64, 0.6), e.prop.float);
    try c.pointerUp(1, p[0] + 16, p[1]);
    c.clearEvents();
    // The reset affordance compares with the same tolerance.
    try c.setPropValue(grid, 3, .{ .float = 0.5000001 });
    try t.expect(!shown(&rig, 3, "Reset"));
    try c.setPropValue(grid, 3, .{ .float = 0.55 });
    try t.expect(shown(&rig, 3, "Reset"));
}

test "property grid: setRows again keeps the controls of other widgets and the grid working" {
    const list = try makeProps(t.allocator, 0);
    defer t.allocator.free(list);
    var rig: Rig = undefined;
    const grid = try gridRig(&rig, t.allocator, .{}, list);
    defer rig.deinit();
    const c = &rig.c;
    try c.setRows(grid, "PropRow", .{});
    try c.setRows(grid, "PropRow", .{});
    try c.setProps(grid, list, rig.id("Drop"));
    try t.expectEqual(@as(?kit.controls.Kind, .button), c.kindOf(rig.id("Other")));
    try t.expectEqual(@as(?kit.controls.Kind, .property_grid), c.kindOf(grid));
    try clickPart(&rig, 1, "Check");
    try t.expectEqual(@as(u32, 1), (try find(c, .prop_changed)).index);
    try c.setPropValue(grid, 1, .{ .bool = false });
    try rig.click(30, 315); // the button below the grid still works
    try t.expectEqual(kit.controls.EventKind.pressed, (try find(c, .pressed)).kind);
}

test "property grid: a scrub keeps its property when the rows move under it; one that returns to its start still commits" {
    const list = try makeProps(t.allocator, 200);
    defer t.allocator.free(list);
    var rig: Rig = undefined;
    const grid = try gridRig(&rig, t.allocator, .{}, list);
    defer rig.deinit();
    const c = &rig.c;
    var p = try centre(&rig, part(&rig, 2, "Num1"));
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0] + 16, p[1]);
    var e = try find(c, .prop_changed);
    try t.expectEqual(@as(u32, 2), e.index);
    // The wheel does not scroll the grid under a scrub; a programmatic scroll rebinds the row, and the edit lands nowhere.
    try c.wheel(450, 100, 0, 480);
    try t.expectEqual(@as(f32, 0), c.scrollOffset(grid).?[1]);
    try c.scrollTo(grid, 0, 24 * 100);
    try c.pointerMove(1, p[0] + 32, p[1]);
    try c.pointerUp(1, p[0] + 32, p[1]);
    // The end of the scrub commits what was last raised for its property, though its row shows another one now.
    var done = false;
    while (c.poll()) |extra| {
        try t.expect(extra.kind != .prop_changed);
        if (extra.kind == .prop_committed) {
            try t.expectEqual(@as(u32, 2), extra.index);
            try t.expectEqual(e.prop.int, extra.prop.int);
            done = true;
        }
    }
    try t.expect(done);
    try c.scrollTo(grid, 0, 0);
    // A scrub back to its start: changed on the way, so committed.
    p = try centre(&rig, part(&rig, 2, "Num1"));
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0] + 16, p[1]);
    try c.pointerMove(1, p[0], p[1]);
    try c.pointerUp(1, p[0], p[1]);
    var changed: u32 = 0;
    var committed: u32 = 0;
    while (c.poll()) |ev| switch (ev.kind) {
        .prop_changed => changed += 1,
        .prop_committed => {
            committed += 1;
            e = ev;
        },
        else => {},
    };
    try t.expectEqual(@as(u32, 2), changed);
    try t.expectEqual(@as(u32, 1), committed);
    try t.expectEqual(@as(i64, 5), e.prop.int);
    // A press that changes nothing commits nothing.
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerUp(1, p[0], p[1]);
    while (c.poll()) |ev| try t.expect(ev.kind != .prop_committed);
}

test "property grid: a mixed color is clicked on its dash; a huge integer range does not trap" {
    const list = try makeProps(t.allocator, 0);
    defer t.allocator.free(list);
    list[2].min = 0;
    list[2].max = 3.0e38;
    list[2].step = 1.0e30;
    var rig: Rig = undefined;
    const grid = try gridRig(&rig, t.allocator, .{}, list);
    defer rig.deinit();
    const c = &rig.c;
    try c.setPropMixed(grid, 7);
    try clickPart(&rig, 7, "Text");
    try t.expectEqual(@as(u32, 7), (try find(c, .color_request)).index);
    c.clearEvents();
    const p = try centre(&rig, part(&rig, 2, "Num1"));
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0] + 24, p[1]);
    const e = try find(c, .prop_changed);
    try t.expect(e.prop.int >= 9000000000000000000 and e.prop.int < std.math.maxInt(i64));
    try c.pointerUp(1, p[0] + 24, p[1]);
}

test "property grid: collapsing a section above the viewport keeps what is on screen" {
    const list = try makeProps(t.allocator, 200);
    defer t.allocator.free(list);
    var rig: Rig = undefined;
    const grid = try gridRig(&rig, t.allocator, .{}, list);
    defer rig.deinit();
    const c = &rig.c;
    try scrollTo(&rig, 50);
    try c.step(0.1);
    const before = c.visibleRange(grid).?.first;
    try t.expectEqual(@as(u32, 50), before);
    // Section 0 holds ten properties: its collapse takes ten rows from above the viewport.
    try c.setSectionCollapsed(grid, 0, true);
    try t.expectEqual(@as(f32, 24 * 40), c.scrollOffset(grid).?[1]);
    try c.setSectionCollapsed(grid, 0, false);
    try t.expectEqual(@as(f32, 24 * 50), c.scrollOffset(grid).?[1]);
}

test "property grid: the tooltip stays inside the canvas" {
    const list = try makeProps(t.allocator, 0);
    defer t.allocator.free(list);
    var rig: Rig = undefined;
    _ = try gridRig(&rig, t.allocator, .{ .device = .mouse, .tooltip_delay = 0.5 }, list);
    defer rig.deinit();
    const c = &rig.c;
    const p = try centre(&rig, part(&rig, 5, "Num4")); // at the right edge of the screen
    list[5].desc = "A tip near the edge";
    try c.refreshProps(rig.id("Grid"));
    try c.hover(p[0], p[1]);
    try c.step(0.6);
    const r = (try rig.screen.read(rig.id("Tip"))).rect;
    try t.expect(rig.screen.runtime.readNode(rig.id("Tip")).?.p.visible);
    try t.expect(r.x >= 0 and r.x + r.w <= 520);
}

test "property grid: a vertical drag that becomes a scroll leaves no pin behind; a refresh mid-scrub still commits; a field rounds to what it shows" {
    const list = try makeProps(t.allocator, 200);
    defer t.allocator.free(list);
    list[3].decimals = 0;
    var rig: Rig = undefined;
    const grid = try gridRig(&rig, t.allocator, .{}, list);
    defer rig.deinit();
    const c = &rig.c;
    // Press on a number field and drag down: the grid scrolls, the field is not scrubbed.
    var p = try centre(&rig, part(&rig, 2, "Num1"));
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0], p[1] + 40);
    try c.pointerUp(1, p[0], p[1] + 40);
    // The row of that field now shows another property: a key step on it is that property's edit.
    try c.scrollTo(grid, 0, 24 * 7);
    c.clearEvents();
    try t.expect(try c.key(.up, .{}));
    const e = try find(c, .prop_changed);
    try t.expect(e.index != 2 and e.index > 2);
    c.clearEvents();
    // A refresh that rebinds the scrubbed row mid-scrub: the end still commits what was last raised.
    try c.scrollTo(grid, 0, 0);
    p = try centre(&rig, part(&rig, 2, "Num1"));
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0] + 16, p[1]);
    const last = try find(c, .prop_changed);
    try c.scrollTo(grid, 0, 24 * 100);
    try c.pointerUp(1, p[0] + 16, p[1]);
    const done = try find(c, .prop_committed);
    try t.expectEqual(@as(u32, 2), done.index);
    try t.expectEqual(last.prop.int, done.prop.int);
    try c.scrollTo(grid, 0, 0);
    c.clearEvents();
    // Step 0.05 with no decimals shown: 0.6 is shown as 1, and the event holds what the field shows.
    p = try centre(&rig, part(&rig, 3, "Num1"));
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0] + 16, p[1]);
    const f = try find(c, .prop_changed);
    try t.expectEqual(@as(f64, 1), f.prop.float);
    try c.pointerUp(1, p[0] + 16, p[1]);
}
