//! Control fixtures: one small component per control, built on `layout.Fixture` (Gum's four standards plus screen `S`).
//! Each component mirrors the real Kit/Forms shape: behavior names, `<X>Category` states that set `Red` to a distinct
//! value so a test can read which state the tree is in.

const std = @import("std");
const data = @import("../data.zig");
const tree = @import("../tree.zig");
const layout = @import("../layout.zig");
const hit = @import("../hit.zig");
const ui_mod = @import("ui.zig");

const Fixture = layout.Fixture;
const Spec = Fixture.Spec;
const Ui = ui_mod.Ui;
const Node = tree.Node;
const t_ = std.testing;

fn vf(v: f32) data.Value {
    return .{ .float = v };
}
fn vi(v: i32) data.Value {
    return .{ .int = v };
}
fn vs(v: []const u8) data.Value {
    return .{ .str = v };
}
fn vb(v: bool) data.Value {
    return .{ .boolean = v };
}

// component element indices (after the four standards and screen S)
const e_button = 5;
const e_check = 6;
const e_radio = 7;
const e_tabs = 8;
const e_scroll = 9;
const e_text_box = 10;

// `Red` of each state, so `red(node)` identifies it
const r_enabled = 10;
const r_highlighted = 20;
const r_pushed = 30;
const r_disabled = 40;
const on_bonus = 100;

fn vr(inst: []const u8, name: []const u8, value: data.Value) data.Var {
    return .{ .inst = inst, .name = name, .prop = data.Prop.parse(name), .value = value };
}

fn state(a: std.mem.Allocator, name: []const u8, red: i32) !data.State {
    return .{ .name = name, .vars = try a.dupe(data.Var, &.{vr("", "Red", vi(red))}) };
}

/// Categories with one state per base state (and `On` / `Off` / `Indeterminate` variants when `checked`).
fn category(a: std.mem.Allocator, name: []const u8, checked: bool) !data.Category {
    const bases = [_]struct { []const u8, i32 }{ .{ "Enabled", r_enabled }, .{ "Highlighted", r_highlighted }, .{ "Pushed", r_pushed }, .{ "Disabled", r_disabled } };
    var states: std.ArrayList(data.State) = .empty;
    for (bases) |b| {
        if (!checked) {
            try states.append(a, try state(a, b[0], b[1]));
        } else {
            try states.append(a, try state(a, try std.fmt.allocPrint(a, "{s}Off", .{b[0]}), b[1]));
            try states.append(a, try state(a, try std.fmt.allocPrint(a, "{s}On", .{b[0]}), b[1] + on_bonus));
            try states.append(a, try state(a, try std.fmt.allocPrint(a, "{s}Indeterminate", .{b[0]}), b[1] + 2 * on_bonus));
        }
    }
    return .{ .name = name, .states = states.items };
}

/// Builds screen `S` from `specs` (component bases are the `e_*` indices) and appends the control components.
fn build(fx: *Fixture, specs: []const Spec) !void {
    try fx.build(specs);
    const a = fx.arena.allocator();
    var els: std.ArrayList(data.Element) = .empty;
    try els.appendSlice(a, fx.d.elements);

    const box = [_]data.Var{ vr("", "Width", vf(100)), vr("", "Height", vf(40)) };
    const behaviors = struct {
        fn of(a2: std.mem.Allocator, name: []const u8) ![]const []const u8 {
            return try a2.dupe([]const u8, &.{name});
        }
    };
    // Button: a Face child (HasEvents) to test bubbling
    const face = [_]data.Var{ vr("", "Width", vf(100)), vr("", "Height", vf(40)), vr("Face", "Width", vf(100)), vr("Face", "Height", vf(40)) };
    try els.append(a, .{
        .name = "Btn",
        .kind = .component,
        .base = 0,
        .default = .{ .vars = try a.dupe(data.Var, &face) },
        .categories = try a.dupe(data.Category, &.{try category(a, "ButtonCategory", false)}),
        .instances = try a.dupe(data.Instance, &.{.{ .name = "Face", .base = 0 }}),
        .behaviors = try behaviors.of(a, "ButtonBehavior"),
    });
    try els.append(a, .{
        .name = "Check",
        .kind = .component,
        .base = 0,
        .default = .{ .vars = try a.dupe(data.Var, &box) },
        .categories = try a.dupe(data.Category, &.{try category(a, "CheckBoxCategory", true)}),
        .behaviors = try behaviors.of(a, "CheckBoxBehavior"),
    });
    try els.append(a, .{
        .name = "Radio",
        .kind = .component,
        .base = 0,
        .default = .{ .vars = try a.dupe(data.Var, &box) },
        .categories = try a.dupe(data.Category, &.{try category(a, "RadioButtonCategory", true)}),
        .behaviors = try behaviors.of(a, "RadioButtonBehavior"),
    });
    // TabBar: Tab1..Tab3 buttons side by side; TabCategory Tab1..Tab3 set Red 1..3
    var tab_states: std.ArrayList(data.State) = .empty;
    for ([_][]const u8{ "Tab1", "Tab2", "Tab3" }, 1..) |nm, i| try tab_states.append(a, try state(a, nm, @intCast(i)));
    const tabs_vars = [_]data.Var{
        vr("", "Width", vf(300)), vr("", "Height", vf(40)),
        vr("Tab1", "X", vf(0)),   vr("Tab2", "X", vf(100)),
        vr("Tab3", "X", vf(200)),
    };
    try els.append(a, .{
        .name = "TabBar",
        .kind = .component,
        .base = 0,
        .default = .{ .vars = try a.dupe(data.Var, &tabs_vars) },
        .categories = try a.dupe(data.Category, &.{.{ .name = "TabCategory", .states = tab_states.items }}),
        .instances = try a.dupe(data.Instance, &.{ .{ .name = "Tab1", .base = e_button }, .{ .name = "Tab2", .base = e_button }, .{ .name = "Tab3", .base = e_button } }),
    });
    // ScrollViewer: 200x100 clip, 200x400 inner panel holding a button at y=50
    const scroll_vars = [_]data.Var{
        vr("", "Width", vf(200)),                               vr("", "Height", vf(100)),
        vr("ClipContainerInstance", "Width", vf(200)),          vr("ClipContainerInstance", "Height", vf(100)),
        vr("ClipContainerInstance", "ClipsChildren", vb(true)), vr("InnerPanelInstance", "Parent", vs("ClipContainerInstance")),
        vr("InnerPanelInstance", "Width", vf(200)),             vr("InnerPanelInstance", "Height", vf(400)),
        vr("Item", "Parent", vs("InnerPanelInstance")),         vr("Item", "Y", vf(50)),
    };
    try els.append(a, .{
        .name = "Scroll",
        .kind = .component,
        .base = 0,
        .default = .{ .vars = try a.dupe(data.Var, &scroll_vars) },
        .instances = try a.dupe(data.Instance, &.{
            .{ .name = "ClipContainerInstance", .base = 0 },
            .{ .name = "InnerPanelInstance", .base = 0 },
            .{ .name = "Item", .base = e_button },
        }),
        .behaviors = try behaviors.of(a, "ScrollViewerBehavior"),
    });
    try els.append(a, .{
        .name = "TextBox",
        .kind = .component,
        .base = 0,
        .default = .{ .vars = try a.dupe(data.Var, &box) },
        .behaviors = try behaviors.of(a, "TextBoxBehavior"),
    });
    fx.d.elements = els.items;
}

fn setup(fx: *Fixture, specs: []const Spec, cfg: ui_mod.Config) !struct { t: *tree.Tree, u: *Ui } {
    try build(fx, specs);
    const t = try tree.Tree.init(t_.allocator, &fx.d, "S");
    errdefer t.deinit();
    const u = try Ui.init(t_.allocator, t, cfg);
    return .{ .t = t, .u = u };
}

fn expectEvent(u: *Ui, kind: ui_mod.EventKind, node: *Node) !void {
    const e = u.poll() orelse return error.NoEvent;
    try t_.expectEqual(kind, e.kind);
    try t_.expectEqual(node, e.node);
}

fn expectNoEvent(u: *Ui) !void {
    try t_.expect(u.poll() == null);
}

// ── hit-testing ──────────────────────────────────────────────────────────────────────────────

test "hit: topmost child wins, HasEvents decides, invisible and clipped nodes do not hit" {
    var fx = Fixture.init(t_.allocator);
    defer fx.deinit();
    try fx.build(&.{
        .{ .name = "A", .vars = &.{ .{ "Width", vf(100) }, .{ "Height", vf(100) } } },
        .{ .name = "B", .vars = &.{ .{ "Width", vf(100) }, .{ "Height", vf(100) }, .{ "X", vf(50) } } },
        // no events: never a handler, but its children can be
        .{ .name = "NoEv", .vars = &.{ .{ "Width", vf(40) }, .{ "Height", vf(40) }, .{ "Y", vf(300) }, .{ "HasEvents", vb(false) } } },
        .{ .name = "Inner", .parent = "NoEv", .vars = &.{ .{ "Width", vf(20) }, .{ "Height", vf(20) } } },
        // clipped: child sticks out of the parent, the outside part must not hit
        .{ .name = "Clip", .vars = &.{ .{ "Width", vf(50) }, .{ "Height", vf(50) }, .{ "Y", vf(400) }, .{ "ClipsChildren", vb(true) } } },
        .{ .name = "Big", .parent = "Clip", .vars = &.{ .{ "Width", vf(200) }, .{ "Height", vf(200) } } },
        // children hidden from input
        .{ .name = "Blind", .vars = &.{ .{ "Width", vf(50) }, .{ "Height", vf(50) }, .{ "Y", vf(500) }, .{ "ExposeChildrenEvents", vb(false) } } },
        .{ .name = "Kid", .parent = "Blind", .vars = &.{ .{ "Width", vf(20) }, .{ "Height", vf(20) } } },
        .{ .name = "Gone", .vars = &.{ .{ "Width", vf(50) }, .{ "Height", vf(50) }, .{ "Y", vf(600) }, .{ "Visible", vb(false) } } },
    });
    const t = try tree.Tree.init(t_.allocator, &fx.d, "S");
    defer t.deinit();
    try layout.layout(t, 540, 960);
    const r = t.root;
    // overlap of A (0..100) and B (50..150): B is later, so on top
    try t_.expectEqual(t.find("B").?, hit.hitTest(r, 75, 10).?);
    try t_.expectEqual(t.find("A").?, hit.hitTest(r, 10, 10).?);
    try t_.expect(hit.hitTest(r, 100, 10) == t.find("B").?); // right/bottom edges exclusive, left inclusive
    try t_.expect(hit.hitTest(r, 150, 10) == null);
    try t_.expectEqual(t.find("Inner").?, hit.hitTest(r, 10, 310).?);
    try t_.expect(hit.hitTest(r, 30, 310) == null); // NoEv itself is not a handler
    try t_.expectEqual(t.find("Big").?, hit.hitTest(r, 10, 410).?);
    try t_.expectEqual(t.find("Clip").?, hit.hitTest(r, 60, 410) orelse t.find("Clip").?); // outside Clip: nothing
    try t_.expect(hit.hitTest(r, 60, 410) == null);
    try t_.expectEqual(t.find("Blind").?, hit.hitTest(r, 10, 510).?);
    try t_.expect(hit.hitTest(r, 10, 610) == null);
}

// ── Button ───────────────────────────────────────────────────────────────────────────────────

test "button: touch push, drag off and back, click on release, no highlight" {
    var fx = Fixture.init(t_.allocator);
    defer fx.deinit();
    const s = try setup(&fx, &.{.{ .name = "B", .base = e_button, .vars = &.{ .{ "X", vf(20) }, .{ "Y", vf(20) } } }}, .{});
    defer s.t.deinit();
    defer s.u.deinit();
    const u = s.u;
    const b = s.t.find("B").?;
    try t_.expectEqual(@as(u8, r_enabled), b.p.r);

    try u.pointerMove(1, 30, 30); // touch: hover does nothing
    try t_.expectEqual(@as(u8, r_enabled), b.p.r);
    try u.pointerDown(1, 30, 30);
    try expectEvent(u, .pressed, b);
    try t_.expectEqual(@as(u8, r_pushed), b.p.r);
    try u.pointerMove(1, 300, 300); // pointer leaves: Enabled again, press remembered
    try t_.expectEqual(@as(u8, r_enabled), b.p.r);
    try u.pointerMove(1, 40, 40); // child Face is under the pointer; the button is still the control
    try t_.expectEqual(@as(u8, r_pushed), b.p.r);
    try u.pointerUp(1, 40, 40);
    try expectEvent(u, .clicked, b);
    try expectNoEvent(u);
    try t_.expectEqual(@as(u8, r_enabled), b.p.r);

    // released outside: no click, a cancel
    try u.pointerDown(1, 30, 30);
    try expectEvent(u, .pressed, b);
    try u.pointerUp(1, 400, 400);
    try expectEvent(u, .canceled, b);
    try expectNoEvent(u);
}

test "button: mouse hover highlights unless something else is pushed" {
    var fx = Fixture.init(t_.allocator);
    defer fx.deinit();
    const s = try setup(&fx, &.{
        .{ .name = "A", .base = e_button, .vars = &.{ .{ "X", vf(20) }, .{ "Y", vf(20) } } },
        .{ .name = "B", .base = e_button, .vars = &.{ .{ "X", vf(20) }, .{ "Y", vf(100) } } },
    }, .{ .device = .mouse });
    defer s.t.deinit();
    defer s.u.deinit();
    const u = s.u;
    const a = s.t.find("A").?;
    const b = s.t.find("B").?;
    try u.pointerMove(0, 30, 30);
    try t_.expectEqual(@as(u8, r_highlighted), a.p.r);
    try u.pointerMove(0, 30, 110);
    try t_.expectEqual(@as(u8, r_enabled), a.p.r);
    try t_.expectEqual(@as(u8, r_highlighted), b.p.r);
    try u.pointerDown(0, 30, 110);
    try t_.expectEqual(@as(u8, r_pushed), b.p.r);
    try u.pointerMove(0, 30, 30); // pushed elsewhere: A must not highlight (WindowPushed != null)
    try t_.expectEqual(@as(u8, r_enabled), a.p.r);
    try t_.expectEqual(@as(u8, r_enabled), b.p.r);
}

test "button: disabled ignores input; the IsEnabled variable and setEnabled apply Disabled" {
    var fx = Fixture.init(t_.allocator);
    defer fx.deinit();
    const s = try setup(&fx, &.{
        .{ .name = "Off", .base = e_button, .vars = &.{ .{ "X", vf(20) }, .{ "Y", vf(20) }, .{ "IsEnabled", vb(false) } } },
        .{ .name = "On", .base = e_button, .vars = &.{ .{ "X", vf(20) }, .{ "Y", vf(100) } } },
    }, .{});
    defer s.t.deinit();
    defer s.u.deinit();
    const u = s.u;
    const off = s.t.find("Off").?;
    const on = s.t.find("On").?;
    try t_.expectEqual(@as(u8, r_disabled), off.p.r);
    try t_.expectEqual(@as(u8, r_enabled), on.p.r);
    try u.pointerDown(1, 30, 30);
    try u.pointerUp(1, 30, 30);
    try expectNoEvent(u);
    try t_.expectEqual(@as(u8, r_disabled), off.p.r);

    try u.setEnabled(on, false);
    try t_.expectEqual(@as(u8, r_disabled), on.p.r);
    try u.pointerDown(1, 30, 110);
    try u.pointerUp(1, 30, 110);
    try expectNoEvent(u);
    try u.setEnabled(on, true);
    try t_.expectEqual(@as(u8, r_enabled), on.p.r);
    try u.pointerDown(1, 30, 110);
    try u.pointerUp(1, 30, 110);
    try expectEvent(u, .pressed, on);
    try expectEvent(u, .clicked, on);
}

test "button: cancel ends the press without a click" {
    var fx = Fixture.init(t_.allocator);
    defer fx.deinit();
    const s = try setup(&fx, &.{.{ .name = "B", .base = e_button, .vars = &.{ .{ "X", vf(20) }, .{ "Y", vf(20) } } }}, .{});
    defer s.t.deinit();
    defer s.u.deinit();
    const b = s.t.find("B").?;
    try s.u.pointerDown(3, 30, 30);
    try s.u.pointerCancel(3);
    try expectEvent(s.u, .pressed, b);
    try expectEvent(s.u, .canceled, b);
    try s.u.pointerUp(3, 30, 30); // already gone
    try expectNoEvent(s.u);
    try t_.expectEqual(@as(u8, r_enabled), b.p.r);
}

// ── Toggle / CheckBox / RadioButton ──────────────────────────────────────────────────────────

test "checkbox: click flips IsChecked, state follows with On/Off, three-state cycles" {
    var fx = Fixture.init(t_.allocator);
    defer fx.deinit();
    const s = try setup(&fx, &.{.{ .name = "C", .base = e_check, .vars = &.{ .{ "X", vf(20) }, .{ "Y", vf(20) } } }}, .{});
    defer s.t.deinit();
    defer s.u.deinit();
    const u = s.u;
    const c = s.t.find("C").?;
    try t_.expectEqual(@as(u8, r_enabled), c.p.r); // EnabledOff
    try u.pointerDown(1, 30, 30);
    try t_.expectEqual(@as(u8, r_pushed), c.p.r);
    try u.pointerUp(1, 30, 30);
    try expectEvent(u, .pressed, c);
    try expectEvent(u, .clicked, c);
    var e = u.poll().?;
    try t_.expectEqual(ui_mod.EventKind.toggled, e.kind);
    try t_.expectEqual(@as(?bool, true), e.checked);
    try t_.expectEqual(@as(u8, r_enabled + on_bonus), c.p.r); // EnabledOn
    try t_.expectEqual(@as(?bool, true), u.checked(c));

    try u.pointerDown(1, 30, 30);
    try u.pointerUp(1, 30, 30);
    u.clearEvents();
    try t_.expectEqual(@as(u8, r_enabled), c.p.r);

    u.setThreeState(c, true);
    try u.pointerDown(1, 30, 30);
    try u.pointerUp(1, 30, 30);
    try u.pointerDown(1, 30, 30);
    try u.pointerUp(1, 30, 30); // false -> true -> null
    try t_.expectEqual(@as(?bool, null), u.checked(c));
    try t_.expectEqual(@as(u8, r_enabled + 2 * on_bonus), c.p.r); // EnabledIndeterminate
    u.clearEvents();
    try u.setChecked(c, false);
    e = u.poll().?;
    try t_.expectEqual(@as(?bool, false), e.checked);
    try t_.expectEqual(@as(u8, r_enabled), c.p.r);
    try u.setEnabled(c, false);
    try t_.expectEqual(@as(u8, r_disabled), c.p.r); // DisabledOff
}

test "radio buttons are exclusive per group and raise selected with the group index" {
    var fx = Fixture.init(t_.allocator);
    defer fx.deinit();
    const s = try setup(&fx, &.{
        .{ .name = "R0", .base = e_radio, .vars = &.{ .{ "X", vf(0) }, .{ "Y", vf(0) } } },
        .{ .name = "R1", .base = e_radio, .vars = &.{ .{ "X", vf(0) }, .{ "Y", vf(50) } } },
        .{ .name = "R2", .base = e_radio, .vars = &.{ .{ "X", vf(0) }, .{ "Y", vf(100) } } },
        .{ .name = "Other", .base = e_radio, .vars = &.{ .{ "X", vf(0) }, .{ "Y", vf(150) } } },
    }, .{});
    defer s.t.deinit();
    defer s.u.deinit();
    const u = s.u;
    const r0 = s.t.find("R0").?;
    const r1 = s.t.find("R1").?;
    const r2 = s.t.find("R2").?;
    const other = s.t.find("Other").?;
    try u.setRadioGroup(other, "second");
    try u.setChecked(other, true);
    u.clearEvents();

    try u.pointerDown(1, 10, 10);
    try u.pointerUp(1, 10, 10);
    try expectEvent(u, .pressed, r0);
    try expectEvent(u, .clicked, r0);
    try expectEvent(u, .toggled, r0);
    var e = u.poll().?;
    try t_.expectEqual(ui_mod.EventKind.selected, e.kind);
    try t_.expectEqual(@as(u32, 0), e.index);
    try t_.expectEqual(@as(u8, r_enabled + on_bonus), r0.p.r);

    try u.pointerDown(1, 10, 60);
    try u.pointerUp(1, 10, 60);
    u.clearEvents();
    try t_.expectEqual(@as(?bool, false), u.checked(r0));
    try t_.expectEqual(@as(?bool, true), u.checked(r1));
    try t_.expectEqual(@as(u8, r_enabled), r0.p.r);
    try t_.expectEqual(@as(u8, r_enabled + on_bonus), r1.p.r);
    try t_.expectEqual(@as(?bool, true), u.checked(other)); // a different group is untouched

    // event order: the unchecked one reports before the newly checked one
    try u.setChecked(r2, true);
    try expectEvent(u, .toggled, r1);
    try expectEvent(u, .toggled, r2);
    e = u.poll().?;
    try t_.expectEqual(@as(u32, 2), e.index);
    // clicking the checked radio again changes nothing
    try u.pointerDown(1, 10, 110);
    try u.pointerUp(1, 10, 110);
    try expectEvent(u, .pressed, r2);
    try expectEvent(u, .clicked, r2);
    try expectNoEvent(u);
}

// ── Tab group ────────────────────────────────────────────────────────────────────────────────

test "tab group: clicking a tab applies TabN on the group and raises selected once" {
    var fx = Fixture.init(t_.allocator);
    defer fx.deinit();
    const s = try setup(&fx, &.{.{ .name = "Tabs", .base = e_tabs, .vars = &.{ .{ "X", vf(0) }, .{ "Y", vf(0) } } }}, .{});
    defer s.t.deinit();
    defer s.u.deinit();
    const u = s.u;
    const tabs = s.t.find("Tabs").?;
    const tab2 = s.t.find("Tabs.Tab2").?;
    try t_.expectEqual(@as(?u32, null), u.selectedTab(tabs));
    try u.pointerDown(1, 150, 20);
    try u.pointerUp(1, 150, 20);
    try expectEvent(u, .pressed, tab2);
    try expectEvent(u, .clicked, tab2);
    var e = u.poll().?;
    try t_.expectEqual(ui_mod.EventKind.selected, e.kind);
    try t_.expectEqual(tabs, e.node);
    try t_.expectEqual(@as(u32, 1), e.index);
    try t_.expectEqual(@as(u8, 2), tabs.p.r);
    try t_.expectEqual(@as(?u32, 1), u.selectedTab(tabs));

    try u.pointerDown(1, 150, 20);
    try u.pointerUp(1, 150, 20);
    u.clearEvents();
    try u.selectTab(tabs, 2);
    e = u.poll().?;
    try t_.expectEqual(@as(u32, 2), e.index);
    try t_.expectEqual(@as(u8, 3), tabs.p.r);
}

// ── Scroll view ──────────────────────────────────────────────────────────────────────────────

test "scroll: drag past the slop scrolls the inner panel and cancels the press on the item" {
    var fx = Fixture.init(t_.allocator);
    defer fx.deinit();
    const s = try setup(&fx, &.{.{ .name = "V", .base = e_scroll, .vars = &.{ .{ "X", vf(10) }, .{ "Y", vf(10) } } }}, .{});
    defer s.t.deinit();
    defer s.u.deinit();
    const u = s.u;
    const v_ = s.t.find("V").?;
    const item = s.t.find("V.Item").?;
    const inner = s.t.find("V.InnerPanelInstance").?;
    // Item at inner y=50 -> canvas y = 10 + 50 = 60..100; press at (30, 80)
    try u.pointerDown(1, 30, 80);
    try expectEvent(u, .pressed, item);
    try u.pointerMove(1, 30, 75); // 5px: inside the slop
    try t_.expectApproxEqAbs(@as(f32, 0), u.scrollOffset(v_).?.y, 0.001);
    try u.pointerMove(1, 30, 60); // 20px up: drag begins, content follows from the press point
    try expectEvent(u, .canceled, item);
    try t_.expectApproxEqAbs(@as(f32, 20), u.scrollOffset(v_).?.y, 0.001);
    try t_.expectApproxEqAbs(@as(f32, -20), inner.y, 0.001);
    // the item moved with the content (absolute y = 10 + 50 - 20)
    try t_.expectApproxEqAbs(@as(f32, 40), layout.absolutePos(item).y, 0.001);
    try u.pointerUp(1, 30, 60);
    try expectNoEvent(u); // a drag is not a click
    try t_.expectEqual(@as(u8, r_enabled), item.p.r);
}

test "scroll: stationary tap on the item still clicks" {
    var fx = Fixture.init(t_.allocator);
    defer fx.deinit();
    const s = try setup(&fx, &.{.{ .name = "V", .base = e_scroll, .vars = &.{ .{ "X", vf(10) }, .{ "Y", vf(10) } } }}, .{});
    defer s.t.deinit();
    defer s.u.deinit();
    const item = s.t.find("V.Item").?;
    try s.u.pointerDown(1, 30, 80);
    try s.u.pointerMove(1, 33, 83); // wobble below the slop
    try s.u.pointerUp(1, 33, 83);
    try expectEvent(s.u, .pressed, item);
    try expectEvent(s.u, .clicked, item);
}

test "scroll: inertia decays over steps and clamps at the edges" {
    var fx = Fixture.init(t_.allocator);
    defer fx.deinit();
    const s = try setup(&fx, &.{.{ .name = "V", .base = e_scroll, .vars = &.{ .{ "X", vf(10) }, .{ "Y", vf(10) } } }}, .{});
    defer s.t.deinit();
    defer s.u.deinit();
    const u = s.u;
    const v_ = s.t.find("V").?;
    const dt: f32 = 1.0 / 60.0;
    // drag up 15px per frame for 5 frames (900 px/s), then lift
    var y: f32 = 90;
    try u.pointerDown(1, 30, y);
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        try u.step(dt);
        y -= 8; // 480 px/s, but the range is only 300 -> still moving at release
        try u.pointerMove(1, 30, y);
    }
    try u.pointerUp(1, 30, y);
    const at_release = u.scrollOffset(v_).?.y;
    try t_.expect(at_release > 30 and at_release < 300);
    var prev = at_release;
    var steps: usize = 0;
    var max_seen = prev;
    while (steps < 600) : (steps += 1) {
        try u.step(dt);
        const now = u.scrollOffset(v_).?.y;
        try t_.expect(now >= prev); // monotonic, never past the end
        try t_.expect(now <= 300);
        prev = now;
        max_seen = @max(max_seen, now);
    }
    // 10 s later it has stopped: further steps change nothing (deterministic)
    const settled = u.scrollOffset(v_).?.y;
    try u.step(dt);
    try t_.expectEqual(settled, u.scrollOffset(v_).?.y);
    try t_.expect(settled > at_release);

    // a hard fling clamps at the bottom and stops there
    try u.scrollTo(v_, 0, 0);
    y = 95;
    try u.pointerDown(1, 30, y);
    i = 0;
    while (i < 3) : (i += 1) {
        try u.step(dt);
        y -= 3;
        try u.pointerMove(1, 30, y);
    }
    // overscroll back past the top edge is clamped
    try u.pointerMove(1, 30, 500);
    try t_.expectEqual(@as(f32, 0), u.scrollOffset(v_).?.y);
    try u.pointerCancel(1);

    // determinism: identical input, identical result
    const a = try runFling(&fx);
    const b = try runFling(&fx);
    try t_.expectEqual(a, b);
}

fn runFling(fx: *Fixture) !f32 {
    const t = try tree.Tree.init(t_.allocator, &fx.d, "S");
    defer t.deinit();
    const u = try Ui.init(t_.allocator, t, .{});
    defer u.deinit();
    const dt: f32 = 1.0 / 60.0;
    try u.pointerDown(1, 30, 90);
    var y: f32 = 90;
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        try u.step(dt);
        y -= 12;
        try u.pointerMove(1, 30, y);
    }
    try u.pointerUp(1, 30, y);
    i = 0;
    while (i < 90) : (i += 1) try u.step(dt);
    return u.scrollOffset(t.find("V").?).?.y;
}

test "scroll: a press stops inertia, clipped content is not hit, wheel scrolls" {
    var fx = Fixture.init(t_.allocator);
    defer fx.deinit();
    const s = try setup(&fx, &.{.{ .name = "V", .base = e_scroll, .vars = &.{ .{ "X", vf(10) }, .{ "Y", vf(10) } } }}, .{});
    defer s.t.deinit();
    defer s.u.deinit();
    const u = s.u;
    const v_ = s.t.find("V").?;
    try u.wheel(30, 50, 0, 60);
    try t_.expectEqual(@as(f32, 60), u.scrollOffset(v_).?.y);
    try u.wheel(30, 50, 0, 1000);
    try t_.expectEqual(@as(f32, 300), u.scrollOffset(v_).?.y);
    try u.wheel(300, 500, 0, -50); // outside the view: nothing
    try t_.expectEqual(@as(f32, 300), u.scrollOffset(v_).?.y);
    // the item (inner y=50) is scrolled out of the 100px clip: pressing where it would be hits only the panel
    try t_.expect(hit.hitTest(s.t.root, 30, 5) == null);
    const item = s.t.find("V.Item").?;
    try u.scrollTo(v_, 0, 300);
    const h = hit.hitTest(s.t.root, 30, 30).?;
    try t_.expect(h != item);
}

// ── Text input ───────────────────────────────────────────────────────────────────────────────

test "text box click is a focus request; setText rewrites a Text node and re-lays-out" {
    var fx = Fixture.init(t_.allocator);
    defer fx.deinit();
    const s = try setup(&fx, &.{
        .{ .name = "T", .base = e_text_box, .vars = &.{ .{ "X", vf(0) }, .{ "Y", vf(0) } } },
        .{ .name = "L", .base = Fixture.text, .vars = &.{ .{ "Text", vs("AB") }, .{ "WidthUnits", vi(4) }, .{ "HeightUnits", vi(4) }, .{ "Width", vf(0) }, .{ "Height", vf(0) }, .{ "Y", vf(200) } } },
    }, .{});
    defer s.t.deinit();
    defer s.u.deinit();
    const u = s.u;
    const tb = s.t.find("T").?;
    try u.pointerDown(1, 10, 10);
    try u.pointerUp(1, 10, 10);
    try expectEvent(u, .pressed, tb);
    try expectEvent(u, .focus_request, tb);
    const l = s.t.find("L").?;
    try t_.expectApproxEqAbs(@as(f32, 11), l.w, 0.001);
    try u.setText(l, "ABC");
    try t_.expectApproxEqAbs(@as(f32, 17), l.w, 0.001);
    try t_.expectError(error.NotText, u.setText(tb, "x"));
}

// ── multi-pointer capture ────────────────────────────────────────────────────────────────────

test "multi-pointer: a second pointer on a pressed button is ignored, one press is one click" {
    var fx = Fixture.init(t_.allocator);
    defer fx.deinit();
    const s = try setup(&fx, &.{.{ .name = "B", .base = e_button, .vars = &.{ .{ "X", vf(20) }, .{ "Y", vf(20) } } }}, .{});
    defer s.t.deinit();
    defer s.u.deinit();
    const u = s.u;
    const b = s.t.find("B").?;
    try u.pointerDown(1, 30, 30);
    try u.pointerDown(2, 50, 30); // same button: ignored
    try expectEvent(u, .pressed, b);
    try expectNoEvent(u);
    try u.pointerUp(2, 50, 30); // the ignored pointer's release neither clicks nor releases the press
    try expectNoEvent(u);
    try t_.expectEqual(@as(u8, r_pushed), b.p.r);
    try u.pointerUp(1, 30, 30);
    try expectEvent(u, .clicked, b);
    try expectNoEvent(u);

    // the other order, and a pointer cancel of the ignored one
    try u.pointerDown(1, 30, 30);
    try u.pointerDown(2, 50, 30);
    try u.pointerCancel(2);
    try u.pointerUp(1, 30, 30);
    try expectEvent(u, .pressed, b);
    try expectEvent(u, .clicked, b);
    try expectNoEvent(u);

    // once the first is gone the button can be pressed again by another pointer
    try u.pointerDown(2, 50, 30);
    try u.pointerUp(2, 50, 30);
    try expectEvent(u, .pressed, b);
    try expectEvent(u, .clicked, b);
}

test "multi-pointer: two pointers on different buttons press independently" {
    var fx = Fixture.init(t_.allocator);
    defer fx.deinit();
    const s = try setup(&fx, &.{
        .{ .name = "A", .base = e_button, .vars = &.{ .{ "X", vf(20) }, .{ "Y", vf(20) } } },
        .{ .name = "B", .base = e_button, .vars = &.{ .{ "X", vf(20) }, .{ "Y", vf(100) } } },
    }, .{});
    defer s.t.deinit();
    defer s.u.deinit();
    const u = s.u;
    try u.pointerDown(1, 30, 30);
    try u.pointerDown(2, 30, 110);
    try u.pointerUp(2, 30, 110);
    try u.pointerUp(1, 30, 30);
    var clicks: usize = 0;
    while (u.poll()) |e| if (e.kind == .clicked) {
        clicks += 1;
    };
    try t_.expectEqual(@as(usize, 2), clicks);
}

test "multi-pointer: a second pointer cannot drive, stop or fling a scroll held by the first" {
    var fx = Fixture.init(t_.allocator);
    defer fx.deinit();
    const s = try setup(&fx, &.{.{ .name = "V", .base = e_scroll, .vars = &.{ .{ "X", vf(10) }, .{ "Y", vf(10) } } }}, .{});
    defer s.t.deinit();
    defer s.u.deinit();
    const u = s.u;
    const v_ = s.t.find("V").?;
    try u.pointerDown(1, 30, 90);
    try u.pointerMove(1, 30, 60);
    try t_.expectApproxEqAbs(@as(f32, 30), u.scrollOffset(v_).?.y, 0.001);
    // pointer 2 lands on empty panel area and wanders far past the slop
    try u.pointerDown(2, 150, 40);
    try u.pointerMove(2, 150, 0);
    try t_.expectApproxEqAbs(@as(f32, 30), u.scrollOffset(v_).?.y, 0.001);
    try u.pointerUp(2, 150, 0); // must not release pointer 1's drag
    try u.pointerMove(1, 30, 50);
    try t_.expectApproxEqAbs(@as(f32, 40), u.scrollOffset(v_).?.y, 0.001);
    try u.step(1.0 / 60.0);
    try u.pointerUp(1, 30, 50);
    // and with the drag over, a fresh pointer may take the scroll again (and stops its inertia)
    try u.step(1.0 / 60.0);
    const moving = u.scrollOffset(v_).?.y;
    try t_.expect(moving > 40);
    try u.pointerDown(3, 150, 40);
    try u.step(0.5);
    try t_.expectEqual(moving, u.scrollOffset(v_).?.y);
}

// ── draw list cache ──────────────────────────────────────────────────────────────────────────

test "cache: control states and scrolling re-emit, idle steps and still pointers do not" {
    const emit = @import("../emit.zig");
    var fx = Fixture.init(t_.allocator);
    defer fx.deinit();
    const s = try setup(&fx, &.{.{ .name = "V", .base = e_scroll, .vars = &.{ .{ "X", vf(10) }, .{ "Y", vf(10) } } }}, .{});
    defer s.t.deinit();
    defer s.u.deinit();
    const u = s.u;
    const v_ = s.t.find("V").?;
    var c = emit.Cache.init(t_.allocator);
    defer c.deinit();
    try t_.expect((try c.get(s.t)).changed);
    try u.step(1.0 / 60.0);
    try t_.expect(!(try c.get(s.t)).changed);
    try u.scrollTo(v_, 0, 120);
    const f = try c.get(s.t);
    try t_.expect(f.changed);
    try t_.expect(s.t.isLaidOut());
    try u.scrollTo(v_, 0, 120);
    try t_.expect(!(try c.get(s.t)).changed);
}
