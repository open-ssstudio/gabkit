//! Tests of the game widgets of `Controls` (slider, number field, recycled list, popups, dropdown, tooltip) over the
//! `Widgets` screen of `testdata/` (240 x 600). State alphas are the `code(base, checked)` ones of `controls_test.zig`;
//! the list rows use 100 (normal), 110 (selected) and 120 (highlighted).
const std = @import("std");
const ui = @import("gk_ui");
const kit = @import("gk_ui_controls");
const base = @import("controls_test.zig");
const Rig = base.Rig;
const code = base.code;
const t = std.testing;

const normal_row: u8 = 100;
const selected_row: u8 = 110;
const hot_row: u8 = 120;

fn widgetsRig(rig: *Rig, a: std.mem.Allocator, cfg: kit.controls.Config) !void {
    try rig.initScreen(a, cfg, .{ 240, 600 }, "Widgets");
}

fn text(rig: *Rig, id: ui.host.Id) []const u8 {
    return rig.screen.runtime.readNode(id).?.p.text.?.str.literal;
}

fn rect(rig: *Rig, path: []const u8) !ui.draw.Rect {
    return (try rig.screen.read(rig.id(path))).rect;
}

fn rowAlpha(rig: *Rig, list: ui.host.Id, index: u32) u8 {
    return rig.screen.runtime.readNode(rig.c.rowNode(list, index).?).?.p.alpha;
}

/// Fills every row that shows a new item with "row N".
fn fill(rig: *Rig, list: ui.host.Id) !void {
    var buf: [32]u8 = undefined;
    while (try rig.c.pollRow(list)) |r| {
        const label = rig.screen.runtime.findFrom(r.node, "Label").?;
        try rig.screen.node(label).set(.text, .{ .literal = try std.fmt.bufPrint(&buf, "row {d}", .{r.index}) });
    }
}

const Seen = struct { pressed: u32 = 0, clicked: u32 = 0, closed: u32 = 0, selected: ?u32 = null, changed: u32 = 0, committed: u32 = 0 };

fn drain(c: *kit.Controls) Seen {
    var s: Seen = .{};
    while (c.poll()) |e| switch (e.kind) {
        .pressed => s.pressed += 1,
        .clicked => s.clicked += 1,
        .popup_closed => s.closed += 1,
        .selected => s.selected = e.index,
        .value_changed => s.changed += 1,
        .value_committed => s.committed += 1,
        else => {},
    };
    return s;
}

test "slider: setValue moves the thumb, a press on the track jumps, a drag on the thumb follows, release commits" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const s = rig.id("Slider");
    try t.expectEqual(@as(?kit.controls.Kind, .slider), c.kindOf(s));
    try rig.expectAlpha("Slider", code(base.enabled, base.off));
    try c.setRange(s, 0, 100, 1);
    try t.expectEqual(@as(f32, 10), (try rect(&rig, "Slider/Track/Thumb")).x);
    try c.setValue(s, 50);
    try t.expectEqual(@as(f32, 50), (try rig.nextEvent(.value_changed, "Slider")).value);
    try t.expectEqual(@as(f32, 100), (try rect(&rig, "Slider/Track/Thumb")).x);
    try c.setValue(s, 500);
    try t.expectEqual(@as(f32, 100), (try rig.nextEvent(.value_changed, "Slider")).value);
    try t.expectEqual(@as(f32, 190), (try rect(&rig, "Slider/Track/Thumb")).x);
    try c.setValue(s, 100);
    try rig.none();
    try c.setValue(s, 0);
    try rig.next(.value_changed, "Slider");
    try t.expectError(error.InvalidValue, c.setValue(s, std.math.nan(f32)));
    try t.expectError(error.InvalidValue, c.setRange(s, 5, 5, 0));

    // A press on the track puts the thumb's centre under the pointer: (100 - 10 - 10) / 180 of the range.
    try c.pointerDown(1, 100, 20);
    try rig.next(.focus_changed, "Slider");
    try rig.next(.pressed, "Slider");
    try t.expectEqual(@as(f32, 44), (try rig.nextEvent(.value_changed, "Slider")).value);
    try rig.expectAlpha("Slider", code(base.pushed, base.off));
    try c.pointerMove(1, 150, 20);
    try t.expectEqual(@as(f32, 72), (try rig.nextEvent(.value_changed, "Slider")).value);
    try c.pointerMove(1, 150, 300); // the pointer may leave the control: the slider still follows it
    try rig.none();
    try c.pointerUp(1, 150, 300);
    try t.expectEqual(@as(f32, 72), (try rig.nextEvent(.value_committed, "Slider")).value);
    try rig.none();
    try rig.expectAlpha("Slider", code(base.focused, base.off));

    // A press on the thumb grabs it where it was hit: no jump.
    try c.pointerDown(1, 150, 20);
    try rig.next(.pressed, "Slider");
    try rig.none();
    try c.pointerMove(1, 170, 20);
    try t.expectEqual(@as(f32, 83), (try rig.nextEvent(.value_changed, "Slider")).value);
    try c.pointerMove(1, 500, 20);
    try t.expectEqual(@as(f32, 100), (try rig.nextEvent(.value_changed, "Slider")).value);
    try c.pointerMove(1, -100, 20);
    try t.expectEqual(@as(f32, 0), (try rig.nextEvent(.value_changed, "Slider")).value);
    try c.pointerUp(1, -100, 20);
    try t.expectEqual(@as(f32, 0), (try rig.nextEvent(.value_committed, "Slider")).value);

    // A press that changes nothing commits nothing.
    try c.pointerDown(1, 20, 20);
    try c.pointerUp(1, 20, 20);
    try rig.next(.pressed, "Slider");
    try rig.none();

    // Keys step by the step, Home and End jump, page keys take ten steps; each is changed and committed.
    try c.setRange(s, 0, 100, 5);
    try t.expect(try c.key(.right, .{}));
    try t.expectEqual(@as(f32, 5), (try rig.nextEvent(.value_changed, "Slider")).value);
    try t.expectEqual(@as(f32, 5), (try rig.nextEvent(.value_committed, "Slider")).value);
    try t.expect(try c.key(.up, .{}));
    try t.expect(try c.key(.left, .{}));
    try t.expect(try c.key(.down, .{}));
    try t.expectEqual(@as(f32, 0), c.value(s).?);
    _ = drain(c);
    try t.expect(try c.key(.end, .{}));
    try t.expectEqual(@as(f32, 100), c.value(s).?);
    try t.expect(try c.key(.right, .{})); // at the end: consumed, nothing to report
    try t.expectEqual(@as(u32, 1), drain(c).committed);
    try t.expect(try c.key(.page_down, .{}));
    try t.expectEqual(@as(f32, 50), c.value(s).?);
    try t.expect(try c.key(.home, .{}));
    _ = drain(c);

    // The wheel steps a focused slider and passes by an unfocused one.
    try c.setValue(s, 50);
    _ = drain(c);
    try c.wheel(100, 20, 0, -48);
    try t.expectEqual(@as(f32, 55), c.value(s).?);
    try c.wheel(100, 20, 0, 48);
    try t.expectEqual(@as(f32, 50), c.value(s).?);
    _ = drain(c);
    try c.blur();
    _ = drain(c);
    try c.wheel(100, 20, 0, -48);
    try rig.none();
    try t.expectEqual(@as(f32, 50), c.value(s).?);

    try c.setEnabled(s, false);
    try c.pointerDown(1, 100, 20);
    try c.pointerUp(1, 100, 20);
    try rig.none();
    try t.expectEqual(@as(f32, 50), c.value(s).?);
    try rig.expectAlpha("Slider", code(base.disabled, base.off));
}

test "slider: a tall track is vertical and grows upwards" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const v = rig.id("VSlider");
    try c.setRange(v, 0, 100, 0);
    try t.expectEqual(@as(f32, 220), (try rect(&rig, "VSlider/Track/Thumb")).y); // value 0 is at the bottom
    try c.pointerDown(1, 220, 45);
    try rig.next(.focus_changed, "VSlider");
    try rig.next(.pressed, "VSlider");
    try t.expectEqual(@as(f32, 100), (try rig.nextEvent(.value_changed, "VSlider")).value);
    try t.expectEqual(@as(f32, 40), (try rect(&rig, "VSlider/Track/Thumb")).y);
    try c.pointerMove(1, 220, 140);
    try t.expectApproxEqAbs(@as(f32, 50), c.value(v).?, 0.01);
    try c.pointerUp(1, 220, 140);
    _ = drain(c);
    try c.setOrientation(v, .horizontal); // forced: the thumb moves along x now
    try c.setValue(v, 100);
    try t.expectEqual(@as(f32, 210), (try rect(&rig, "VSlider/Track/Thumb")).x); // a 20 px track has no travel
}

test "slider: a Gum slider's thumb button hands its press to the slider" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const g = rig.id("GumSlider");
    try t.expectEqual(@as(?kit.controls.Kind, .slider), c.kindOf(g));
    try t.expectEqual(@as(?kit.controls.Kind, .button), c.kindOf(rig.id("GumSlider/TrackInstance/ThumbInstance")));
    try c.setRange(g, 0, 100, 0);
    try c.pointerDown(1, 20, 60);
    try rig.next(.focus_changed, "GumSlider");
    try rig.next(.pressed, "GumSlider");
    try c.pointerMove(1, 110, 60);
    try t.expectApproxEqAbs(@as(f32, 50), (try rig.nextEvent(.value_changed, "GumSlider")).value, 0.01);
    try c.pointerUp(1, 110, 60);
    try rig.next(.value_committed, "GumSlider");
    try rig.none(); // the thumb button never saw a press: no clicked
    try rig.expectAlpha("GumSlider", 60);
}

test "number field: scrub by dragging, Shift scrubs finely, a click asks for editing, keys and wheel step" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const n = rig.id("Num");
    const value = rig.id("Num/Value");
    try t.expectEqual(@as(?kit.controls.Kind, .number_field), c.kindOf(n));
    try t.expectEqualStrings("0", text(&rig, value));
    try c.setRange(n, 0, 10, 1);
    try c.setDecimals(n, 1);
    try t.expectEqualStrings("0.0", text(&rig, value));
    try c.setValue(n, 2.4);
    try t.expectEqualStrings("2.0", text(&rig, value));
    try c.setValue(n, 0);
    _ = drain(c);

    // 8 canvas pixels per step: 40 px is five steps, and the scrub clamps at the range.
    try c.pointerDown(1, 50, 105);
    try rig.next(.focus_changed, "Num");
    try rig.next(.pressed, "Num");
    try c.pointerMove(1, 90, 105);
    try rig.next(.canceled, "Num");
    try t.expectEqual(@as(f32, 5), (try rig.nextEvent(.value_changed, "Num")).value);
    try t.expectEqualStrings("5.0", text(&rig, value));
    try c.pointerMove(1, 130, 105);
    try t.expectEqual(@as(f32, 10), (try rig.nextEvent(.value_changed, "Num")).value);
    try c.pointerUp(1, 130, 105);
    try t.expectEqual(@as(f32, 10), (try rig.nextEvent(.value_committed, "Num")).value);
    try rig.none(); // a scrub is neither a click nor an edit request
    try t.expectEqualStrings("10.0", text(&rig, value));

    // Shift: ten times the travel per step.
    try c.setValue(n, 0);
    _ = drain(c);
    c.setPointerMods(.{ .shift = true });
    try c.pointerDown(1, 50, 105);
    try c.pointerMove(1, 130, 105);
    try c.pointerUp(1, 130, 105);
    c.setPointerMods(.{});
    try t.expectEqual(@as(f32, 1), c.value(n).?);
    _ = drain(c);

    // A click without a drag asks the game to edit.
    try c.pointerDown(1, 50, 105);
    try c.pointerUp(1, 50, 105);
    try rig.next(.pressed, "Num");
    const edit = try rig.nextEvent(.edit_request, "Num");
    try t.expectEqual(@as(f32, 50), edit.x);
    try rig.none();

    // Up and Down step, Left and Right are not the field's; the wheel steps one notch (up raises).
    try t.expect(try c.key(.up, .{}));
    try t.expectEqual(@as(f32, 2), c.value(n).?);
    try t.expect(try c.key(.down, .{}));
    try t.expect(!try c.key(.left, .{}));
    try t.expectEqual(@as(f32, 1), c.value(n).?);
    try c.wheel(50, 105, 0, -48);
    try t.expectEqual(@as(f32, 2), c.value(n).?);
    try t.expect(try c.key(.end, .{}));
    _ = drain(c);
    try t.expect(try c.key(.up, .{}));
    try rig.none(); // at the maximum: consumed, nothing reported
    try t.expectEqualStrings("10.0", text(&rig, value));
}

test "list view: 10,000 rows keep a small pool, scrolling recycles it and the selection survives" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    const list = rig.id("Items");
    const rt = &rig.screen.runtime;
    try t.expectEqual(@as(?kit.controls.Kind, .list_view), c.kindOf(list));
    try c.setRows(list, "LRow", .{});
    try c.setCount(list, 10_000);
    try fill(&rig, list);
    var rows: usize = 0;
    var child = rt.nodes[rt.slot(rig.id("Items/Clip/Inner")).?].first;
    while (child) |i| : (child = rt.nodes[i].next) rows += 1;
    try t.expectEqual(@as(usize, 8), rows); // three visible, one more for a partial row, two of margin on each side
    try t.expectEqual(@as(f32, 300_000), (try rect(&rig, "Items/Clip/Inner")).h);
    try t.expectEqual(kit.lists.Range{ .first = 0, .count = 3 }, c.visibleRange(list).?);
    try t.expectEqualStrings("row 1", text(&rig, rt.findFrom(c.rowNode(list, 1).?, "Label").?));
    try t.expectEqual(@as(f32, 330), (try rig.screen.read(c.rowNode(list, 1).?)).rect.y);
    try t.expectEqual(normal_row, rowAlpha(&rig, list, 1));
    try t.expect(c.rowNode(list, 8) == null);

    try c.hover(60, 315);
    try t.expectEqual(hot_row, rowAlpha(&rig, list, 0));
    try c.hoverLeave();
    try t.expectEqual(normal_row, rowAlpha(&rig, list, 0));

    // A click selects the row under it and activates it.
    try rig.click(60, 345);
    try rig.next(.focus_changed, "Items");
    try rig.next(.pressed, "Items");
    try t.expectEqual(@as(u32, 1), (try rig.nextEvent(.selected, "Items")).index);
    try t.expectEqual(@as(u32, 1), (try rig.nextEvent(.clicked, "Items")).index);
    try rig.none();
    try t.expectEqual(selected_row, rowAlpha(&rig, list, 1));
    try t.expectEqual(@as(?u32, 1), c.selectedIndex(list));

    // A drag scrolls, selects nothing.
    try c.pointerDown(1, 60, 375);
    try c.pointerMove(1, 60, 330);
    try c.pointerUp(1, 60, 330);
    try t.expectEqual(@as(?u32, 1), c.selectedIndex(list));
    try t.expectApproxEqAbs(@as(f32, 45), c.scrollOffset(list).?[1], 0.01);
    _ = drain(c);
    try c.hoverLeave();
    try c.scrollToIndex(list, 0);
    try c.wheel(60, 345, 0, 90);
    try t.expectEqual(kit.lists.Range{ .first = 3, .count = 3 }, c.visibleRange(list).?);

    // Far away: the pool followed, no row shows the selection; coming back shows it again.
    try c.scrollToIndex(list, 5000);
    try fill(&rig, list);
    try t.expectEqual(kit.lists.Range{ .first = 4998, .count = 3 }, c.visibleRange(list).?);
    try t.expect(c.rowNode(list, 0) == null and c.rowNode(list, 4996) != null and c.rowNode(list, 5003) != null and c.rowNode(list, 5004) == null);
    try t.expectEqualStrings("row 5000", text(&rig, rt.findFrom(c.rowNode(list, 5000).?, "Label").?));
    for (4996..5004) |k| try t.expectEqual(normal_row, rowAlpha(&rig, list, @intCast(k)));
    try c.select(list, 5000);
    try t.expectEqual(selected_row, rowAlpha(&rig, list, 5000));
    try c.scrollToIndex(list, 0);
    try t.expectEqual(@as(?u32, 5000), c.selectedIndex(list));
    for (0..8) |k| try t.expectEqual(normal_row, rowAlpha(&rig, list, @intCast(k)));
    try c.scrollToIndex(list, 5000);
    try t.expectEqual(selected_row, rowAlpha(&rig, list, 5000));
    _ = drain(c);

    // Keys: Home, Down, End, PageUp, Up move the selection and keep it in view.
    try t.expect(try c.focus(list));
    _ = drain(c);
    try t.expect(try c.key(.home, .{}));
    try t.expectEqual(@as(u32, 0), (try rig.nextEvent(.selected, "Items")).index);
    try t.expectEqual(@as(f32, 0), c.scrollOffset(list).?[1]);
    try t.expect(try c.key(.down, .{}));
    try t.expectEqual(@as(?u32, 1), c.selectedIndex(list));
    try t.expect(try c.key(.end, .{}));
    try t.expectEqual(@as(?u32, 9999), c.selectedIndex(list));
    const view = c.visibleRange(list).?;
    try t.expectEqual(@as(u32, 10_000), view.first + view.count);
    try t.expect(try c.key(.page_up, .{}));
    try t.expectEqual(@as(?u32, 9996), c.selectedIndex(list));
    try t.expect(try c.key(.up, .{}));
    try t.expectEqual(@as(?u32, 9995), c.selectedIndex(list));
    try t.expect(c.visibleRange(list).?.first <= 9995);
    _ = drain(c);
    try t.expect(try c.key(.enter, .{}));
    try t.expectEqual(@as(u32, 9995), (try rig.nextEvent(.clicked, "Items")).index);
    try t.expect(!try c.key(.left, .{}));
}

test "list view: multi selection with Ctrl, Shift and Shift+arrows" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const list = rig.id("Items");
    try c.setRows(list, "LRow", .{});
    try c.setMultiSelect(list, true);
    try c.setCount(list, 100);
    try fill(&rig, list);
    try rig.click(60, 315);
    try t.expectEqual(@as(u32, 1), c.selectedCount(list));
    c.setPointerMods(.{ .ctrl = true });
    try rig.click(60, 375);
    c.setPointerMods(.{});
    try t.expectEqual(@as(u32, 2), c.selectedCount(list));
    try t.expect(c.isSelected(list, 0) and c.isSelected(list, 2) and !c.isSelected(list, 1));
    try t.expectEqual(selected_row, rowAlpha(&rig, list, 2));
    try t.expectEqual(normal_row, rowAlpha(&rig, list, 1));
    try rig.click(60, 315); // plain click: only this one
    try t.expectEqual(@as(u32, 1), c.selectedCount(list));
    try t.expect(try c.key(.down, .{ .shift = true }));
    try t.expect(try c.key(.down, .{ .shift = true }));
    try t.expectEqual(@as(u32, 3), c.selectedCount(list));
    c.setPointerMods(.{ .ctrl = true });
    try rig.click(60, 345); // Ctrl toggles it off again
    c.setPointerMods(.{});
    try t.expect(c.isSelected(list, 0) and !c.isSelected(list, 1) and c.isSelected(list, 2));
    try t.expectEqual(@as(u32, 2), c.selectedCount(list));
    try c.select(list, null);
    try t.expectEqual(@as(u32, 0), c.selectedCount(list));
}

test "dropdown: opens next to its button, picks by click or keys, closes on Escape and outside presses, flips above" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    const rt = &rig.screen.runtime;
    const dd = rig.id("DD");
    const drop = rig.id("Drop");
    const list = rig.id("Drop/List");
    const items = [_][]const u8{ "Alpha", "Beta", "Gamma", "Delta", "Epsilon", "Zeta", "Eta", "Theta", "Iota", "Kappa" };
    try c.setRows(list, "LRow", .{});
    try c.setDropdown(dd, drop, &items);
    try t.expectEqual(@as(?u32, null), c.dropdownSelected(dd));
    try t.expect(!rt.readNode(drop).?.p.visible);

    try rig.click(60, 145);
    const opened = drain(c);
    try t.expectEqual(@as(u32, 1), opened.clicked);
    try t.expect(c.isPopupOpen(drop) and rt.readNode(drop).?.p.visible);
    const place = try rect(&rig, "Drop");
    try t.expectEqual(@as(f32, 10), place.x);
    try t.expectEqual(@as(f32, 160), place.y);
    try t.expectEqual(list, c.focused().?);
    try t.expectEqualStrings("Alpha", text(&rig, rt.findFrom(c.rowNode(list, 0).?, "Label").?));

    // Clicking the third row picks it; the focus returns to the button.
    try rig.click(60, 235);
    const picked = drain(c);
    try t.expectEqual(@as(?u32, 2), picked.selected);
    try t.expectEqual(@as(u32, 1), picked.closed);
    try t.expect(!c.isPopupOpen(drop) and !rt.readNode(drop).?.p.visible);
    try t.expectEqual(@as(?u32, 2), c.dropdownSelected(dd));
    try t.expectEqualStrings("Gamma", text(&rig, rig.id("DD/Label")));
    try t.expectEqual(dd, c.focused().?);

    // Keys: Down opens on the current item, Down moves, Enter picks.
    try t.expect(try c.key(.down, .{}));
    try t.expect(c.isPopupOpen(drop));
    try t.expect(try c.key(.tab, .{})); // the popup traps the chain
    try t.expectEqual(list, c.focused().?);
    _ = drain(c);
    try t.expect(try c.key(.down, .{}));
    try t.expect(try c.key(.enter, .{}));
    const keyed = drain(c);
    try t.expectEqual(@as(?u32, 3), keyed.selected);
    try t.expectEqualStrings("Delta", text(&rig, rig.id("DD/Label")));
    try t.expect(!c.isPopupOpen(drop));

    // Escape closes without picking.
    try t.expect(try c.key(.enter, .{}));
    try t.expect(c.isPopupOpen(drop));
    _ = drain(c);
    try t.expect(try c.key(.escape, .{}));
    const esc = drain(c);
    try t.expectEqual(@as(u32, 1), esc.closed);
    try t.expectEqual(@as(?u32, null), esc.selected);
    try t.expectEqual(dd, c.focused().?);

    // A press outside closes it and does not also click the button underneath.
    try rig.click(60, 145);
    _ = drain(c);
    try rig.click(160, 105);
    const outside = drain(c);
    try t.expectEqual(@as(u32, 1), outside.closed);
    try t.expectEqual(@as(u32, 0), outside.pressed + outside.clicked);
    try t.expect(!c.isPopupOpen(drop));
    try rig.expectAlpha("Hint", code(base.highlighted, base.off)); // the mouse is over it, nothing pressed it
    try rig.click(160, 105); // and the next press works as usual
    try t.expectEqual(@as(u32, 1), drain(c).clicked);

    // No room below the second dropdown: the popup opens above it, and stays on screen.
    const dd2 = rig.id("DD2");
    try c.setRows(rig.id("Drop2/List"), "LRow", .{});
    try c.setDropdown(dd2, rig.id("Drop2"), &items);
    try rig.click(60, 575);
    const flipped = try rect(&rig, "Drop2");
    try t.expectEqual(@as(f32, 470), flipped.y);
    try t.expectEqual(@as(f32, 10), flipped.x);
    try c.setDropdownSelected(dd2, 9);
    try t.expectEqual(@as(?u32, 9), drain(c).selected);
    try t.expectEqualStrings("Kappa", text(&rig, rig.id("DD2/Label")));
    try c.closePopup(rig.id("Drop2"));
    try t.expectEqual(@as(u32, 1), drain(c).closed);
}

test "tooltip: shows after the hover delay near the pointer, hides on press and leave, flips above at the edge" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{ .device = .mouse, .tooltip_delay = 0.5 });
    defer rig.deinit();
    const c = &rig.c;
    const rt = &rig.screen.runtime;
    const tip = rig.id("Tip");
    try c.setTooltipNode(tip);
    c.setTooltip(rig.id("Hint"), "Hint text");
    c.setTooltip(rig.id("DD2"), "Below");
    try c.hover(160, 105);
    try c.step(0.3);
    try t.expect(!rt.readNode(tip).?.p.visible);
    try c.step(0.3);
    try t.expect(rt.readNode(tip).?.p.visible);
    try t.expectEqualStrings("Hint text", text(&rig, rig.id("Tip/Label")));
    const at = try rect(&rig, "Tip");
    try t.expectEqual(@as(f32, 160), at.x);
    try t.expectEqual(@as(f32, 125), at.y);

    try c.pointerDown(1, 160, 105); // a press hides it for good while the mouse stays on the control
    try t.expect(!rt.readNode(tip).?.p.visible);
    try c.pointerUp(1, 160, 105);
    try c.step(2);
    try c.hover(162, 106);
    try c.step(2);
    try t.expect(!rt.readNode(tip).?.p.visible);
    try c.hover(160, 400); // elsewhere, and back
    try c.hover(160, 105);
    try c.step(0.6);
    try t.expect(rt.readNode(tip).?.p.visible);
    try c.hoverLeave();
    try t.expect(!rt.readNode(tip).?.p.visible);

    try c.hover(60, 575);
    try c.step(0.6);
    const edge = try rect(&rig, "Tip");
    try t.expectEqual(@as(f32, 555), edge.y); // no room below the pointer
    try t.expectEqualStrings("Below", text(&rig, rig.id("Tip/Label")));
    try c.hover(130, 185); // a control without tooltip text
    try t.expect(!rt.readNode(tip).?.p.visible);

    try c.setDevice(.touch);
    try c.hover(160, 105);
    try c.step(2);
    try t.expect(!rt.readNode(tip).?.p.visible);
}

test "focusing a control inside a scroll view scrolls it into view" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const list = rig.id("List");
    try t.expect(try c.focus(rig.id("List/Clip/Inner/B4")));
    try t.expectEqual(@as(f32, 50), c.scrollOffset(list).?[1]);
    try t.expect(try c.focus(rig.id("List/Clip/Inner/B9")));
    try t.expectEqual(@as(f32, 200), c.scrollOffset(list).?[1]);
    try t.expect(try c.focus(rig.id("List/Clip/Inner/B0")));
    try t.expectEqual(@as(f32, 0), c.scrollOffset(list).?[1]);
    try t.expect(try c.focus(rig.id("List/Clip/Inner/B3")));
    try t.expectEqual(@as(f32, 20), c.scrollOffset(list).?[1]);
    _ = try c.key(.tab, .{});
    try t.expect(c.scrollOffset(list).?[1] >= 20); // Tab moves on and follows the focus
}

/// One round of every widget path that runs on input, for the allocation count.
fn churn(rig: *Rig) !void {
    const c = &rig.c;
    const list = rig.id("Items");
    try c.pointerDown(1, 100, 20);
    try c.pointerMove(1, 150, 20);
    try c.pointerUp(1, 150, 20);
    _ = try c.key(.right, .{});
    _ = try c.key(.home, .{});
    try c.wheel(100, 20, 0, -48);
    try c.pointerDown(1, 50, 105);
    try c.pointerMove(1, 90, 105);
    try c.pointerUp(1, 90, 105);
    try c.pointerDown(1, 50, 105);
    try c.pointerUp(1, 50, 105);
    _ = try c.key(.up, .{});
    try c.wheel(50, 105, 0, 48);
    try c.pointerDown(1, 220, 45);
    try c.pointerMove(1, 220, 140);
    try c.pointerCancel(1);
    try rig.click(60, 145);
    _ = try c.key(.down, .{});
    _ = try c.key(.enter, .{});
    try rig.click(60, 145);
    try rig.click(160, 105);
    try rig.click(60, 145);
    _ = try c.key(.escape, .{});
    try c.hover(160, 105);
    try c.step(0.6);
    try c.pointerDown(1, 160, 105);
    try c.pointerUp(1, 160, 105);
    try c.hoverLeave();
    try c.hover(60, 575);
    try c.step(0.6);
    try c.hoverLeave();
    try rig.click(60, 345);
    try c.wheel(60, 345, 0, 90);
    try c.pointerDown(1, 60, 375);
    try c.pointerMove(1, 60, 330);
    for (0..20) |_| try c.step(1.0 / 60.0);
    try c.pointerUp(1, 60, 330);
    for (0..20) |_| try c.step(1.0 / 60.0);
    _ = try c.key(.end, .{});
    _ = try c.key(.home, .{});
    _ = try c.key(.page_down, .{});
    try c.scrollToIndex(list, 7000);
    try fill(rig, list);
    while (c.poll()) |_| {}
}

test "no allocation in slider, number field, list, popup and tooltip paths once warm" {
    var counter = std.testing.FailingAllocator.init(t.allocator, .{});
    var rig: Rig = undefined;
    try widgetsRig(&rig, counter.allocator(), .{ .device = .mouse, .tooltip_delay = 0.5 });
    defer rig.deinit();
    const c = &rig.c;
    const list = rig.id("Items");
    const items = [_][]const u8{ "Alpha", "Beta", "Gamma", "Delta", "Epsilon", "Zeta", "Eta", "Theta", "Iota", "Kappa" };
    try c.setRange(rig.id("Slider"), 0, 100, 1);
    try c.setRange(rig.id("Num"), 0, 10, 1);
    try c.setRange(rig.id("VSlider"), 0, 100, 0);
    try c.setRows(list, "LRow", .{});
    try c.setCount(list, 10_000);
    try c.setRows(rig.id("Drop/List"), "LRow", .{});
    try c.setDropdown(rig.id("DD"), rig.id("Drop"), &items);
    try c.setTooltipNode(rig.id("Tip"));
    c.setTooltip(rig.id("Hint"), "Hint text");
    c.setTooltip(rig.id("DD2"), "Below");
    try c.setEnabled(rig.id("Under"), false);
    try c.setEnabled(rig.id("Under"), true);
    try churn(&rig);
    try churn(&rig);
    const before = counter.alloc_index;
    const bytes = counter.allocated_bytes;
    try churn(&rig);
    try t.expectEqual(before, counter.alloc_index);
    try t.expectEqual(bytes, counter.allocated_bytes);
}

test "list view: scrolling the whole list of 10,000 rows allocates nothing once warm" {
    var counter = std.testing.FailingAllocator.init(t.allocator, .{});
    var rig: Rig = undefined;
    try widgetsRig(&rig, counter.allocator(), .{});
    defer rig.deinit();
    const c = &rig.c;
    const list = rig.id("Items");
    try c.setRows(list, "LRow", .{});
    try c.setCount(list, 10_000);
    var pass: usize = 0;
    var before: usize = 0;
    var bytes: usize = 0;
    while (pass < 2) : (pass += 1) {
        if (pass == 1) {
            before = counter.alloc_index;
            bytes = counter.allocated_bytes;
        }
        try c.scrollToIndex(list, 0);
        try fill(&rig, list);
        var i: usize = 0;
        while (i < 3400) : (i += 1) {
            try c.wheel(60, 345, 0, 90);
            try c.step(1.0 / 60.0);
            try fill(&rig, list);
        }
        try t.expectEqual(@as(u32, 10_000), c.visibleRange(list).?.first + c.visibleRange(list).?.count);
        try c.select(list, 9999);
        try c.scrollToIndex(list, 5);
        try fill(&rig, list);
    }
    try t.expectEqual(before, counter.alloc_index);
    try t.expectEqual(bytes, counter.allocated_bytes);
}

test "rebind carries values and tooltips, and closes popups" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const items = [_][]const u8{ "Alpha", "Beta" };
    try c.setRows(rig.id("Drop/List"), "LRow", .{});
    try c.setDropdown(rig.id("DD"), rig.id("Drop"), &items);
    try c.setRange(rig.id("Slider"), 0, 10, 0.5);
    try c.setValue(rig.id("Slider"), 4);
    try c.setRange(rig.id("Num"), 0, 10, 1);
    try c.setValue(rig.id("Num"), 7);
    c.setTooltip(rig.id("Hint"), "kept");
    try c.openPopup(rig.id("Drop"), .{ .anchor = rig.id("DD") });
    try c.rebind();
    try t.expect(!c.isPopupOpen(rig.id("Drop")));
    try t.expectEqual(@as(?f32, 4), c.value(rig.id("Slider")));
    try t.expectEqual(@as(?f32, 7), c.value(rig.id("Num")));
    try t.expectEqualStrings("7", text(&rig, rig.id("Num/Value")));
    try t.expectEqual(@as(f32, 10 + 0.4 * 180), (try rect(&rig, "Slider/Track/Thumb")).x);
}

const Skip = struct {
    skip: ui.host.Id = std.math.maxInt(ui.host.Id),
    fn accepts(ptr: *anyopaque, id: ui.host.Id) bool {
        const self: *Skip = @ptrCast(@alignCast(ptr));
        return id != self.skip;
    }
    fn expose(_: *anyopaque, _: ui.host.Id) bool {
        return true;
    }
};

const items10 = [_][]const u8{ "Alpha", "Beta", "Gamma", "Delta", "Epsilon", "Zeta", "Eta", "Theta", "Iota", "Kappa" };

test "multi selection: shrinking the count does not leave a stale anchor" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const list = rig.id("Items");
    try c.setRows(list, "LRow", .{});
    try c.setMultiSelect(list, true);
    try c.setCount(list, 1000);
    try c.select(list, 900);
    try c.setCount(list, 10);
    try t.expect(try c.focus(list));
    try t.expect(try c.key(.down, .{ .shift = true })); // a range from the clamped anchor, inside the list
    try t.expect(c.selectedCount(list) <= 10);
    try c.setCount(list, 0);
    try c.setCount(list, 3);
    try c.select(list, 2);
    try t.expect(try c.key(.up, .{ .shift = true }));
    try t.expectEqual(@as(u32, 2), c.selectedCount(list));
}

test "popups work under a host hit policy and a press outside still closes" {
    var pass: Skip = .{};
    var rig: Rig = undefined;
    try rig.initScreen(t.allocator, .{ .hit_policy = .{ .ptr = &pass, .accepts = Skip.accepts, .expose_children = Skip.expose } }, .{ 240, 600 }, "Widgets");
    defer rig.deinit();
    const c = &rig.c;
    const dd = rig.id("DD");
    const drop = rig.id("Drop");
    try c.setRows(rig.id("Drop/List"), "LRow", .{});
    try c.setDropdown(dd, drop, &items10);
    try rig.click(60, 145);
    try t.expect(c.isPopupOpen(drop));
    _ = drain(c);
    try rig.click(60, 235);
    try t.expectEqual(@as(?u32, 2), drain(c).selected);
    try t.expect(!c.isPopupOpen(drop));
    try t.expectEqual(@as(?u32, 2), c.dropdownSelected(dd));
    try rig.click(60, 145);
    _ = drain(c);
    try rig.click(160, 105);
    try t.expectEqual(@as(u32, 1), drain(c).closed);
}

test "popups and the tooltip must be direct children of the root" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try t.expectError(error.InvalidValue, c.openPopup(rig.id("Drop/List"), .{ .at = .{ 0, 0 } }));
    try t.expectError(error.InvalidValue, c.setTooltipNode(rig.id("Drop/List")));
    try t.expectError(error.InvalidValue, c.setDropdown(rig.id("DD"), rig.id("Drop/List"), &items10));
}

test "forget of a dropdown closes its open popup and frees its list for plain clicks" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const dd = rig.id("DD");
    const drop = rig.id("Drop");
    try c.setRows(rig.id("Drop/List"), "LRow", .{});
    try c.setDropdown(dd, drop, &items10);
    try rig.click(60, 145);
    _ = drain(c);
    try t.expect(c.isPopupOpen(drop));
    try c.forget(dd);
    const seen = drain(c);
    try t.expectEqual(@as(u32, 1), seen.closed);
    try t.expect(!c.isPopupOpen(drop) and !rig.screen.runtime.readNode(drop).?.p.visible);
    // The popup list still works as a plain list: a click is a `clicked`, not a pick of a dead dropdown.
    try c.openPopup(drop, .{ .at = .{ 10, 160 } });
    _ = drain(c);
    try rig.click(60, 235);
    const click = drain(c);
    try t.expectEqual(@as(u32, 1), click.clicked);
    try t.expect(c.isPopupOpen(drop));
}

test "closing a popup keeps a focus that moved elsewhere; a modal popup with nothing to focus takes the keys" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const tip = rig.id("Tip");
    try c.openPopup(tip, .{ .at = .{ 0, 400 }, .dismiss_outside = false });
    try t.expect(try c.focus(rig.id("Slider")));
    try c.closePopup(tip);
    try t.expectEqual(rig.id("Slider"), c.focused().?);

    try t.expect(try c.focus(rig.id("Hint")));
    _ = drain(c);
    try c.openPopup(tip, .{ .at = .{ 0, 400 } });
    try t.expect(c.focused() == null);
    try t.expect(!try c.key(.enter, .{}));
    try t.expectEqual(@as(u32, 0), drain(c).clicked);
    try c.closePopup(tip);
    try t.expectEqual(rig.id("Hint"), c.focused().?);
}

test "a pointer press focuses without scrolling; keyboard and programmatic focus scroll" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const ns = rig.id("NS");
    try c.scrollTo(ns, 0, 15);
    try rig.click(170, 305); // the visible strip of the first field
    try t.expectEqual(@as(f32, 15), c.scrollOffset(ns).?[1]);
    try t.expectEqual(rig.id("NS/Clip/Inner/N1"), c.focused().?);
    try t.expect(try c.focus(rig.id("NS/Clip/Inner/N1")));
    try t.expectEqual(@as(f32, 0), c.scrollOffset(ns).?[1]);
}

test "a number field inside a scroll view: a vertical drag scrolls, a horizontal one scrubs" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const ns = rig.id("NS");
    const n1 = rig.id("NS/Clip/Inner/N1");
    try c.setRange(n1, 0, 100, 1);
    try c.pointerDown(1, 170, 315);
    try c.pointerMove(1, 172, 295);
    try c.pointerUp(1, 172, 295);
    try t.expectApproxEqAbs(@as(f32, 20), c.scrollOffset(ns).?[1], 0.01);
    try t.expectEqual(@as(f32, 0), c.value(n1).?);
    try c.scrollTo(ns, 0, 0);
    try c.pointerDown(1, 150, 315);
    try c.pointerMove(1, 190, 318);
    try c.pointerUp(1, 190, 318);
    try t.expectEqual(@as(f32, 5), c.value(n1).?);
    try t.expectEqual(@as(f32, 0), c.scrollOffset(ns).?[1]);
}

test "setRows needs a viewport: a hidden percent-sized list fails unless one is given" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const hidden = rig.id("Hidden");
    try t.expectError(error.NotLaidOut, c.setRows(hidden, "LRow", .{}));
    try c.setRows(hidden, "LRow", .{ .viewport = 90 });
    try c.setCount(hidden, 100);
    try c.setRows(rig.id("Items"), "LRow", .{ .margin = 0 }); // a shown list reads its own viewport
    const inner = rig.screen.runtime.slot(rig.id("Items/Clip/Inner")).?;
    var rows: usize = 0;
    var child = rig.screen.runtime.nodes[inner].first;
    while (child) |i| : (child = rig.screen.runtime.nodes[i].next) rows += 1;
    try t.expectEqual(@as(usize, 4), rows);
}

test "popups stay inside the visible canvas: zoom and safe areas" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const drop = rig.id("Drop");
    rig.screen.setSafeArea(.{ 0, 40, 0, 60 });
    try c.openPopup(drop, .{ .at = .{ 10, 470 } });
    var r = (try rig.screen.read(drop)).rect;
    try t.expectEqual(@as(f32, 380), r.y); // 470 + 90 would end below the safe area at 540: above the point instead
    try c.closePopup(drop);
    rig.screen.setSafeArea(.{ 0, 0, 0, 0 });
    rig.screen.setZoom(2); // the player sees 120 x 300 canvas pixels
    try c.openPopup(drop, .{ .at = .{ 100, 280 } });
    r = (try rig.screen.read(drop)).rect;
    try t.expectEqual(@as(f32, 20), r.x);
    try t.expectEqual(@as(f32, 190), r.y);
}

test "decimals are bounded and long items and tooltips keep their reservations" {
    var counter = std.testing.FailingAllocator.init(t.allocator, .{});
    var rig: Rig = undefined;
    try widgetsRig(&rig, counter.allocator(), .{ .device = .mouse, .tooltip_bytes = 16 });
    defer rig.deinit();
    const c = &rig.c;
    const n = rig.id("Num");
    try t.expectError(error.InvalidValue, c.setDecimals(n, 10));
    try c.setRange(n, -3.4e38, 3.4e38, 0);
    try c.setDecimals(n, 9);
    try c.setValue(n, -3.4e38);
    try t.expect(text(&rig, rig.id("Num/Value")).len > 40);

    var long: [100]u8 = undefined;
    @memset(&long, 'x');
    const items = [_][]const u8{ "short", &long, "short", &long, "short", &long, "short", &long, "short", &long, "short", &long };
    const list = rig.id("Items");
    try c.setRows(list, "LRow", .{});
    try c.setItems(list, &items);
    c.setTooltip(rig.id("Hint"), "a tooltip that is longer than sixteen bytes");
    try c.setTooltipNode(rig.id("Tip"));
    var pass: usize = 0;
    var before: usize = 0;
    while (pass < 2) : (pass += 1) {
        if (pass == 1) before = counter.alloc_index;
        try c.scrollToIndex(list, 11);
        try c.scrollToIndex(list, 0);
        try c.hover(160, 105);
        try c.step(0.6);
        try c.hoverLeave();
    }
    try t.expectEqual(before, counter.alloc_index);
    try c.hover(160, 105);
    try c.step(0.6);
    try t.expect(text(&rig, rig.id("Tip/Label")).len <= 16);
    try t.expectEqualStrings(&long, text(&rig, rig.screen.runtime.findFrom(c.rowNode(list, 1).?, "Label").?));
}

test "rebind carries the dropdown selection" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const dd = rig.id("DD");
    try c.setRows(rig.id("Drop/List"), "LRow", .{});
    try c.setDropdown(dd, rig.id("Drop"), &items10);
    try c.setDropdownSelected(dd, 4);
    try c.rebind();
    try t.expectEqual(@as(?u32, 4), c.dropdownSelected(dd));
    try c.setDropdown(dd, rig.id("Drop"), &items10); // the game re-links it: the selection stays
    try t.expectEqual(@as(?u32, 4), c.dropdownSelected(dd));
    try t.expectEqualStrings("Epsilon", text(&rig, rig.id("DD/Label")));
}

test "rtl: the slider thumb follows the mirrored track" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const s = rig.id("Slider");
    try c.setRange(s, 0, 100, 1);
    rig.screen.setLocale("ar", true, null);
    try c.setValue(s, 0);
    const at0 = (try rect(&rig, "Slider/Track/Thumb")).x;
    try c.setValue(s, 100);
    const at100 = (try rect(&rig, "Slider/Track/Thumb")).x;
    // The slider is mirrored to 30..230: the minimum is at the track's start edge, on the right.
    try t.expectEqual(@as(f32, 210), at0);
    try t.expectEqual(@as(f32, 30), at100);
    try c.pointerDown(1, 225, 20);
    try c.pointerUp(1, 225, 20);
    try t.expectEqual(@as(f32, 0), c.value(s).?);
    try c.pointerDown(1, 35, 20);
    try c.pointerUp(1, 35, 20);
    try t.expectEqual(@as(f32, 100), c.value(s).?);
}

// ── dynamic row heights ──────────────────────────────────────────────────────────────────────

const text_variants = [_][]const u8{
    "one",
    "one\ntwo",
    "one\ntwo\nthree",
    "one\ntwo\nthree\nfour",
    "one\ntwo\nthree\nfour\nfive",
    "one\ntwo\nthree\nfour\nfive\nsix",
};
const dyn_count = 10_000;

fn variantOf(i: usize) usize {
    return (i * 7 + i / 3) % 6;
}

fn fillTexts(items: *[dyn_count][]const u8) void {
    for (items, 0..) |*item, i| item.* = text_variants[variantOf(i)];
}

/// Scrolls from the top to the bottom so that every item is bound, and so measured, once.
fn measureAll(c: *kit.Controls, list: ui.host.Id) !void {
    try c.scrollToIndex(list, 0);
    var guard: usize = 0;
    while (guard < 20_000) : (guard += 1) {
        try c.wheel(180, 450, 0, 100);
        if (c.scrollOffset(list).?[1] >= c.contentHeight(list).? - 120.5) break;
    }
    try c.scrollToIndex(list, 0);
}

fn dynRig(rig: *Rig, a: std.mem.Allocator, items: *[dyn_count][]const u8) !ui.host.Id {
    try widgetsRig(rig, a, .{});
    const c = &rig.c;
    const list = rig.id("Dyn");
    try c.setRows(list, "DRow", .{ .estimate = 40, .min_row_height = 20 });
    try c.setItems(list, items);
    return list;
}

/// Where the top of item `k` is on screen, from the height store and the scroll offset.
fn screenY(c: *kit.Controls, list: ui.host.Id, k: u32) f32 {
    return c.itemOffset(list, k).? - c.scrollOffset(list).?[1];
}

test "dynamic list: rows are measured on bind, the store stays consistent" {
    var items: [dyn_count][]const u8 = undefined;
    fillTexts(&items);
    var rig: Rig = undefined;
    const list = try dynRig(&rig, t.allocator, &items);
    defer rig.deinit();
    const c = &rig.c;
    // The bound rows were measured, the rest keep the estimate.
    const h0 = c.itemHeight(list, 0).?;
    try t.expect(h0 != 40 and h0 > 0);
    try t.expectEqual(@as(f32, 40), c.itemHeight(list, 5000).?);
    var sum: f64 = 0;
    for (0..dyn_count) |i| sum += c.itemHeight(list, @intCast(i)).?;
    try t.expectApproxEqAbs(@as(f32, @floatCast(sum)), c.contentHeight(list).?, 1);
    try t.expectEqual(@as(f32, 0), c.itemOffset(list, 0).?);
    for ([_]u32{ 1, 7, 100, 4999, 9999 }) |i| {
        try t.expectApproxEqAbs(c.itemHeight(list, i).?, c.itemOffset(list, i + 1).? - c.itemOffset(list, i).?, 0.05);
    }
    // The pool follows the minimum row height: 120 / 20 + 1 + 2 * 2 rows, however many items.
    const inner = rig.screen.runtime.slot(rig.id("Dyn/Clip/Inner")).?;
    var rows: usize = 0;
    var child = rig.screen.runtime.nodes[inner].first;
    while (child) |i| : (child = rig.screen.runtime.nodes[i].next) rows += 1;
    try t.expectEqual(@as(usize, 11), rows);
    try t.expectEqual(@as(u32, 0), c.poolShort(list));
}

test "dynamic list: scrolling top to bottom measures everything, allocates nothing, offsets add up" {
    var items: [dyn_count][]const u8 = undefined;
    fillTexts(&items);
    var counter = std.testing.FailingAllocator.init(t.allocator, .{});
    var rig: Rig = undefined;
    const list = try dynRig(&rig, counter.allocator(), &items);
    defer rig.deinit();
    const c = &rig.c;
    var before: usize = 0;
    var pass: usize = 0;
    while (pass < 2) : (pass += 1) {
        if (pass == 1) before = counter.alloc_index;
        try c.scrollToIndex(list, 0);
        var guard: usize = 0;
        while (guard < 20_000) : (guard += 1) {
            try c.wheel(180, 450, 0, 100);
            try c.step(1.0 / 60.0);
            const max = c.contentHeight(list).? - 120;
            if (c.scrollOffset(list).?[1] >= max - 0.5) break;
        }
        try t.expect(guard < 20_000);
    }
    try t.expectEqual(before, counter.alloc_index);
    // Every item was bound once: every height is measured, and rows of equal text have equal heights.
    var by_variant: [6]f32 = @splat(0);
    var sum: f64 = 0;
    for (0..dyn_count) |i| {
        const h = c.itemHeight(list, @intCast(i)).?;
        sum += h;
        const v = variantOf(i);
        if (by_variant[v] == 0) by_variant[v] = h;
        try t.expectEqual(by_variant[v], h);
    }
    for (by_variant[1..], 1..) |h, v| try t.expect(h > by_variant[v - 1]);
    try t.expectApproxEqAbs(@as(f32, @floatCast(sum)), c.contentHeight(list).?, 1);
    try t.expectApproxEqAbs(c.contentHeight(list).? - 120, c.scrollOffset(list).?[1], 1);
    try t.expectEqual(@as(u32, dyn_count), c.visibleRange(list).?.first + c.visibleRange(list).?.count);
}

test "dynamic list: correcting estimates while scrolling up or down never moves the content under the eye" {
    var items: [dyn_count][]const u8 = undefined;
    fillTexts(&items);
    var rig: Rig = undefined;
    const list = try dynRig(&rig, t.allocator, &items);
    defer rig.deinit();
    const c = &rig.c;
    try c.scrollToIndex(list, 5000);
    const k = c.visibleRange(list).?.first;
    const start = screenY(c, list, k);
    // Up: the rows that enter above are measured and shift every offset above the anchor; the anchor's place changes
    // only by what the wheel moved.
    for (1..120) |n| {
        try c.wheel(180, 450, 0, -17);
        try t.expectApproxEqAbs(start + 17 * @as(f32, @floatFromInt(n)), screenY(c, list, k), 0.05);
        try t.expect(c.scrollOffset(list).?[1] > 0);
    }
    // Down again over rows that are measured now and rows that are not.
    try c.scrollToIndex(list, 7000);
    const k2 = c.visibleRange(list).?.first;
    const start2 = screenY(c, list, k2);
    for (1..120) |n| {
        try c.wheel(180, 450, 0, 17);
        try t.expectApproxEqAbs(start2 - 17 * @as(f32, @floatFromInt(n)), screenY(c, list, k2), 0.05);
    }
    // A caller that knows heights gives them; the item on screen stays put.
    const k3 = c.visibleRange(list).?.first;
    const start3 = screenY(c, list, k3);
    for (k3 - 50..k3) |i| try c.setRowHeight(list, @intCast(i), 90);
    try t.expectApproxEqAbs(start3, screenY(c, list, k3), 0.05);
    try c.setEstimatedRowHeight(list, 55);
    try t.expectApproxEqAbs(start3, screenY(c, list, k3), 0.05);
    try t.expectEqual(@as(f32, 90), c.itemHeight(list, k3 - 1).?);
}

test "dynamic list: scrollToIndex lands on the target and stays after the neighbours are measured" {
    var items: [dyn_count][]const u8 = undefined;
    fillTexts(&items);
    var rig: Rig = undefined;
    const list = try dynRig(&rig, t.allocator, &items);
    defer rig.deinit();
    const c = &rig.c;
    // Forward, so the target is aligned to the bottom edge.
    try c.scrollToIndex(list, 5000);
    const bottom = c.itemOffset(list, 5000).? + c.itemHeight(list, 5000).? - c.scrollOffset(list).?[1];
    try t.expectApproxEqAbs(@as(f32, 120), bottom, 0.05);
    try t.expect(c.rowNode(list, 5000) != null);
    for (0..5) |_| try c.step(1.0 / 60.0);
    try t.expectApproxEqAbs(@as(f32, 120), c.itemOffset(list, 5000).? + c.itemHeight(list, 5000).? - c.scrollOffset(list).?[1], 0.05);
    // Backwards: aligned to the top edge.
    try c.scrollToIndex(list, 2500);
    try t.expectApproxEqAbs(@as(f32, 0), screenY(c, list, 2500), 0.05);
    try c.scrollToIndex(list, 9999);
    try t.expectApproxEqAbs(c.contentHeight(list).? - 120, c.scrollOffset(list).?[1], 0.05);
    try c.scrollToIndex(list, 0);
    try t.expectEqual(@as(f32, 0), c.scrollOffset(list).?[1]);
}

test "dynamic list: a row that grows after invalidateRows keeps the anchor" {
    var items: [dyn_count][]const u8 = undefined;
    fillTexts(&items);
    var rig: Rig = undefined;
    const list = try dynRig(&rig, t.allocator, &items);
    defer rig.deinit();
    const c = &rig.c;
    try c.scrollToIndex(list, 3000);
    try c.wheel(180, 450, 0, 30); // user scroll: the pin is gone, the first visible row is the anchor
    const first = c.visibleRange(list).?.first;
    const at = screenY(c, list, first);
    const old = c.itemHeight(list, first + 1).?;
    items[first + 1] = text_variants[5];
    items[first] = text_variants[5];
    items[first -| 1] = text_variants[5];
    c.invalidateRows(list);
    try c.step(1.0 / 60.0);
    try t.expectApproxEqAbs(at, screenY(c, list, first), 0.05);
    try t.expect(c.itemHeight(list, first + 1).? > old or old == c.itemHeight(list, first + 1).?);
    const six = c.itemHeight(list, first).?;
    try t.expectEqual(six, c.itemHeight(list, first + 1).?);
    try t.expect(six >= old);
    // Changing the count keeps what was measured and the place.
    try c.setCount(list, dyn_count - 1000);
    try t.expectApproxEqAbs(at, screenY(c, list, first), 0.05);
    try c.setCount(list, dyn_count);
    try t.expectApproxEqAbs(at, screenY(c, list, first), 0.05);
    try t.expectEqual(six, c.itemHeight(list, first).?);
}

test "dynamic list: keyboard paging moves by the viewport's height" {
    var items: [dyn_count][]const u8 = undefined;
    fillTexts(&items);
    var rig: Rig = undefined;
    const list = try dynRig(&rig, t.allocator, &items);
    defer rig.deinit();
    const c = &rig.c;
    try measureAll(c, list); // with exact heights the page arithmetic is exact
    try c.select(list, 100);
    try t.expect(try c.focus(list));
    try c.scrollToIndex(list, 100);
    for (0..3) |_| {
        const cur = c.selectedIndex(list).?;
        try t.expect(try c.key(.page_down, .{}));
        const next = c.selectedIndex(list).?;
        try t.expect(next > cur);
        try t.expect(c.itemOffset(list, next).? <= c.itemOffset(list, cur).? + 120 or next == cur + 1);
        try t.expect(c.itemOffset(list, next + 1).? > c.itemOffset(list, cur).? + 120 or next == cur + 1);
        try t.expect(c.visibleRange(list).?.first <= next and next < c.visibleRange(list).?.first + c.visibleRange(list).?.count);
    }
    const cur = c.selectedIndex(list).?;
    try t.expect(try c.key(.page_up, .{}));
    try t.expect(c.selectedIndex(list).? < cur);
    try t.expect(try c.key(.end, .{}));
    try t.expectEqual(@as(?u32, dyn_count - 1), c.selectedIndex(list));
    try t.expectApproxEqAbs(c.contentHeight(list).? - 120, c.scrollOffset(list).?[1], 0.05);
}

test "dynamic list: polled rows are measured when the caller has filled them" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const list = rig.id("Dyn");
    try c.setRows(list, "DRow", .{ .estimate = 40, .min_row_height = 20 });
    try c.setCount(list, 500);
    var filled: usize = 0;
    while (try c.pollRow(list)) |r| {
        const label = rig.screen.runtime.findFrom(r.node, "Label").?;
        try rig.screen.node(label).set(.text, .{ .literal = text_variants[variantOf(r.index)] });
        filled += 1;
    }
    try t.expect(filled > 0);
    // The null already read the heights: the first row is its real height, not the estimate.
    const one_line = c.itemHeight(list, 0).?;
    try t.expect(one_line != 40);
    try t.expectEqual(c.itemHeight(list, 0).?, (try rig.screen.read(c.rowNode(list, 0).?)).rect.h);
    try t.expectApproxEqAbs(c.itemOffset(list, 1).?, (try rig.screen.read(c.rowNode(list, 1).?)).rect.y - (try rig.screen.read(rig.id("Dyn"))).rect.y, 0.05);
}

test "dynamic list: very short rows beyond the pool are counted, not allocated" {
    var items: [dyn_count][]const u8 = undefined;
    for (&items) |*item| item.* = "x";
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const list = rig.id("Dyn");
    try c.setRows(list, "DRow", .{ .estimate = 40, .min_row_height = 120, .margin = 0 }); // a pool of two rows
    try c.setItems(list, &items);
    try t.expect(c.poolShort(list) > 0);
}

// ── second review ────────────────────────────────────────────────────────────────────────────

test "dynamic list: cutting the list short after scrollToIndex drops the pin" {
    var items: [dyn_count][]const u8 = undefined;
    fillTexts(&items);
    var rig: Rig = undefined;
    const list = try dynRig(&rig, t.allocator, &items);
    defer rig.deinit();
    const c = &rig.c;
    try c.scrollToIndex(list, 5000);
    try c.setItems(list, items[0..100]);
    try t.expect(c.visibleRange(list).?.first < 100);
    try t.expect(c.scrollOffset(list).?[1] <= c.contentHeight(list).?);
    try c.scrollToIndex(list, 99);
    try c.setCount(list, 0);
    try c.setCount(list, 50);
    try t.expectEqual(@as(f32, 0), c.itemOffset(list, 0).?);
}

test "dynamic list: a width change measures every height again" {
    var items: [dyn_count][]const u8 = undefined;
    for (&items) |*item| item.* = "aa bb cc dd ee ff gg hh";
    var rig: Rig = undefined;
    const list = try dynRig(&rig, t.allocator, &items);
    defer rig.deinit();
    const c = &rig.c;
    const narrow = c.itemHeight(list, 0).?;
    try c.scrollToIndex(list, 40);
    try c.wheel(180, 450, 0, 1); // the user scrolls: the first visible row is the anchor now
    const first = c.visibleRange(list).?.first;
    const at = screenY(c, list, first);
    try rig.screen.node(rig.id("Dyn/Clip/Inner")).set(.w, .{ .px = 400 });
    try c.step(1.0 / 60.0);
    const wide = c.itemHeight(list, first).?;
    try t.expect(wide < narrow);
    try t.expectApproxEqAbs(at, screenY(c, list, first), 0.05);
    // Every bound row is as tall as the store says: no gaps, no overlaps.
    for (first..first + 3) |i| {
        const row = c.rowNode(list, @intCast(i)).?;
        try t.expectApproxEqAbs(c.itemHeight(list, @intCast(i)).?, (try rig.screen.read(row)).rect.h, 0.05);
    }
    try rig.screen.node(rig.id("Dyn/Clip/Inner")).set(.w, .{ .px = 100 });
    try c.step(1.0 / 60.0);
    try t.expectApproxEqAbs(narrow, c.itemHeight(list, first).?, 0.05);
    // `setRows` right after a resize (nothing ran in between) must not keep the old heights of items outside the pool.
    try c.scrollToIndex(list, 0);
    const far = c.itemHeight(list, 40).?;
    try rig.screen.node(rig.id("Dyn/Clip/Inner")).set(.w, .{ .px = 400 });
    try c.setRows(list, "DRow", .{ .estimate = 40, .min_row_height = 20 });
    try t.expect(c.itemHeight(list, 40).? < far);
}

test "dynamic list: inserting a long string reserves the labels, a polled list refuses strings" {
    var counter = std.testing.FailingAllocator.init(t.allocator, .{});
    var items: [dyn_count + 3][]const u8 = undefined;
    fillTexts(items[3..]);
    var long: [200]u8 = undefined;
    @memset(&long, 'x');
    items[0] = &long;
    items[1] = "short";
    items[2] = &long;
    var rig: Rig = undefined;
    try widgetsRig(&rig, counter.allocator(), .{});
    defer rig.deinit();
    const c = &rig.c;
    const list = rig.id("Dyn");
    try c.setRows(list, "DRow", .{ .estimate = 40, .min_row_height = 20 });
    try c.setItems(list, items[3..]);
    try c.insertItems(list, 0, 3, &items);
    // Warm the text engine with the strings, then count binding them to rows again.
    try c.scrollToIndex(list, 40);
    try c.scrollToIndex(list, 0);
    try c.scrollToIndex(list, 40);
    const before = counter.alloc_index;
    try c.scrollToIndex(list, 0);
    try c.scrollToIndex(list, 40);
    try t.expectEqual(before, counter.alloc_index);
    try c.scrollToIndex(list, 0);
    try t.expectEqualStrings(&long, text(&rig, rig.screen.runtime.findFrom(c.rowNode(list, 0).?, "Label").?));

    const polled = rig.id("Items");
    try c.setRows(polled, "LRow", .{});
    try c.setCount(polled, 10);
    try t.expectError(error.InvalidValue, c.insertItems(polled, 0, 1, &items));
}

test "dynamic list: inserting and removing items keeps the content, the selection and the anchor" {
    var items: [dyn_count][]const u8 = undefined;
    fillTexts(&items);
    var rig: Rig = undefined;
    const list = try dynRig(&rig, t.allocator, &items);
    defer rig.deinit();
    const c = &rig.c;
    try c.scrollToIndex(list, 5000);
    try c.wheel(180, 450, 0, 30);
    const k = c.visibleRange(list).?.first;
    const start = screenY(c, list, k);
    const height = c.itemHeight(list, k).?;
    try c.select(list, 5000);
    // Older entries arrive at the front.
    var more: [dyn_count + 100][]const u8 = undefined;
    for (more[0..100], 0..) |*m, i| m.* = text_variants[(i * 5) % 6];
    @memcpy(more[100..], &items);
    try c.insertItems(list, 0, 100, &more);
    try t.expectEqual(@as(?u32, 5100), c.selectedIndex(list));
    try t.expectEqual(height, c.itemHeight(list, k + 100).?);
    try t.expectApproxEqAbs(start, screenY(c, list, k + 100), 0.05);
    for (0..3) |_| try c.step(1.0 / 60.0);
    try t.expectApproxEqAbs(start, screenY(c, list, k + 100), 0.05);
    try t.expect(c.rowNode(list, k + 100) != null);
    // And back.
    try c.removeItems(list, 0, 100, &items);
    try t.expectEqual(@as(?u32, 5000), c.selectedIndex(list));
    try t.expectApproxEqAbs(start, screenY(c, list, k), 0.05);
    // Removing the anchor row itself: the item that takes its place keeps the position.
    var less: [dyn_count - 3][]const u8 = undefined;
    @memcpy(less[0..k], items[0..k]);
    @memcpy(less[k..], items[k + 3 ..]);
    try c.removeItems(list, k, 3, &less);
    try t.expectApproxEqAbs(start, screenY(c, list, k), 0.05);
    try t.expectEqual(@as(?u32, if (5000 < k + 3) null else 4997), c.selectedIndex(list));
    try t.expectError(error.InvalidValue, c.insertItems(list, 0, 5, null)); // a list that owns its strings needs the new ones
    try t.expectError(error.InvalidValue, c.removeItems(list, dyn_count, 1, &less));
    try t.expectError(error.InvalidValue, c.removeItems(list, 0, dyn_count, &less));
    try c.resetHeights(list);
    try t.expectApproxEqAbs(start, screenY(c, list, k), 0.05);
}

test "fixed list: inserting items moves the selection and the view with them" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const list = rig.id("Items");
    try c.setRows(list, "LRow", .{});
    try c.setCount(list, 100);
    try c.scrollToIndex(list, 50);
    const k = c.visibleRange(list).?.first;
    try c.select(list, 50);
    const at = c.itemOffset(list, k).? - c.scrollOffset(list).?[1];
    try c.insertItems(list, 10, 25, null);
    try t.expectEqual(@as(?u32, 75), c.selectedIndex(list));
    try t.expectApproxEqAbs(at, c.itemOffset(list, k + 25).? - c.scrollOffset(list).?[1], 0.05);
    try c.removeItems(list, 10, 25, null);
    try t.expectEqual(@as(?u32, 50), c.selectedIndex(list));
}

test "list view: a failed allocation changes nothing and frees nothing twice" {
    var counter = std.testing.FailingAllocator.init(t.allocator, .{});
    var rig: Rig = undefined;
    try widgetsRig(&rig, counter.allocator(), .{});
    defer rig.deinit();
    const c = &rig.c;
    const list = rig.id("Dyn");
    try c.setRows(list, "DRow", .{ .estimate = 40, .min_row_height = 20 });
    try c.setMultiSelect(list, true);
    try c.setCount(list, 100);
    try c.select(list, 7);
    const content = c.contentHeight(list).?;
    for (0..5) |after| {
        counter.fail_index = counter.alloc_index + after;
        const grown = c.setCount(list, 200);
        counter.fail_index = std.math.maxInt(usize);
        if (grown) |_| {
            try c.setCount(list, 100);
        } else |err| {
            try t.expectEqual(error.OutOfMemory, err);
            try t.expectEqual(content, c.contentHeight(list).?);
            try t.expect(c.isSelected(list, 7));
        }
        counter.fail_index = std.math.maxInt(usize);
    }
    for (0..5) |after| {
        counter.fail_index = counter.alloc_index + after;
        const added = c.insertItems(list, 0, 10, null);
        counter.fail_index = std.math.maxInt(usize);
        if (added) |_| {
            try c.removeItems(list, 0, 10, null);
        } else |err| {
            try t.expectEqual(error.OutOfMemory, err);
            try t.expectEqual(content, c.contentHeight(list).?);
        }
        counter.fail_index = std.math.maxInt(usize);
    }
    for (0..40) |after| {
        counter.fail_index = counter.alloc_index + after;
        if (c.setRows(list, "DRow", .{ .estimate = 40, .min_row_height = 20 })) |_| {} else |_| {
            try t.expect(c.rowNode(list, 0) == null); // no rows, but a list that is still sound
            counter.fail_index = std.math.maxInt(usize);
            try c.setCount(list, 100);
        }
        counter.fail_index = std.math.maxInt(usize);
    }
    try c.setRows(list, "DRow", .{ .estimate = 40, .min_row_height = 20 });
    try c.setCount(list, 100);
}

test "popups cannot take part in the root's layout or sit below visible siblings" {
    var flow: Rig = undefined;
    try flow.initScreen(t.allocator, .{}, .{ 240, 600 }, "Flow");
    defer flow.deinit();
    try t.expectError(error.InvalidValue, flow.c.openPopup(flow.id("InFlow"), .{ .at = .{ 0, 0 } }));
    try flow.c.openPopup(flow.id("Out"), .{ .at = .{ 0, 0 } }); // ignore_layout: out of the column's flow
    try t.expect(flow.c.isPopupOpen(flow.id("Out")));

    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try rig.screen.node(rig.id("Drop2")).set(.visible, true); // a visible later sibling that is no popup
    try t.expectError(error.InvalidValue, c.openPopup(rig.id("Drop"), .{ .at = .{ 0, 0 } }));
    try rig.screen.node(rig.id("Drop2")).set(.visible, false);
    try c.openPopup(rig.id("Drop"), .{ .at = .{ 0, 0 } });
}

test "dynamic list: the pool follows the empty row, hidden rows need an estimate, a tall row shows its top" {
    var items: [dyn_count][]const u8 = undefined;
    fillTexts(&items);
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const hidden = rig.id("HDyn");
    try t.expectError(error.NotLaidOut, c.setRows(hidden, "DRow", .{}));
    try c.setRows(hidden, "DRow", .{ .estimate = 40, .viewport = 120 });
    const list = rig.id("Dyn");
    try c.setRows(list, "DRow", .{ .estimate = 40 }); // no minimum given: the empty row's height
    try c.setItems(list, &items);
    const inner = rig.screen.runtime.slot(rig.id("Dyn/Clip/Inner")).?;
    var rows: usize = 0;
    var child = rig.screen.runtime.nodes[inner].first;
    while (child) |i| : (child = rig.screen.runtime.nodes[i].next) rows += 1;
    try t.expect(rows >= 8);
    // A six-line row is taller than the viewport: scrolling to it shows its top, and stays there.
    var tall: u32 = 0;
    while (variantOf(tall) != 5) tall += 1;
    try c.scrollToIndex(list, tall);
    try t.expect(c.itemHeight(list, tall).? > 120);
    try t.expectApproxEqAbs(@as(f32, 0), screenY(c, list, tall), 0.05);
}

test "forget of a dropdown does not give the focus back to it; rebind carries a multi selection" {
    var rig: Rig = undefined;
    try widgetsRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const dd = rig.id("DD");
    try c.setRows(rig.id("Drop/List"), "LRow", .{});
    try c.setDropdown(dd, rig.id("Drop"), &items10);
    try rig.click(60, 145);
    _ = drain(c);
    try c.forget(dd);
    try t.expect(c.focused() == null);

    const list = rig.id("Items");
    try c.setRows(list, "LRow", .{});
    try c.setMultiSelect(list, true);
    try c.setCount(list, 100);
    try c.select(list, 5);
    try c.rebind();
    try c.setCount(list, 100);
    try t.expect(c.isSelected(list, 5));
    try t.expectEqual(@as(u32, 1), c.selectedCount(list));
}
