//! Controls tests over the baked `Controls` screen (`testdata/*.ui.zon`). Every state patches `alpha` to a distinct
//! value so a test reads which state a node is in: `code(base, checked)`.
const std = @import("std");
const ui = @import("gk_ui");
const shaped = @import("gk_ui_text");
const kit = @import("gk_ui_controls");
const Controls = kit.Controls;
const EventKind = kit.controls.EventKind;
const Key = kit.Key;
const t = std.testing;

pub const enabled: u8 = 0;
pub const highlighted: u8 = 1;
pub const pushed: u8 = 2;
pub const disabled: u8 = 3;
pub const focused: u8 = 4;
pub const off: u8 = 0;
pub const on: u8 = 1;
pub const indeterminate: u8 = 2;

pub fn code(base: u8, checked: u8) u8 {
    return 20 + 10 * base + 3 * checked;
}

pub const Rig = struct {
    arena: std.heap.ArenaAllocator,
    project: ui.Project,
    engine: shaped.Engine,
    screen: ui.Screen,
    c: Controls,

    pub fn init(rig: *Rig, a: std.mem.Allocator, cfg: kit.controls.Config) !void {
        try rig.initPixels(a, cfg, .{ 240, 600 });
    }

    /// `pixels` larger than the 240 x 600 canvas scale the view: 480 x 1200 is a 2x screen.
    pub fn initPixels(rig: *Rig, a: std.mem.Allocator, cfg: kit.controls.Config, pixels: [2]f32) !void {
        try rig.initScreen(a, cfg, pixels, "Controls");
    }

    /// The same, for another screen of the test project.
    pub fn initScreen(rig: *Rig, a: std.mem.Allocator, cfg: kit.controls.Config, pixels: [2]f32, name: []const u8) !void {
        rig.arena = .init(a);
        errdefer rig.arena.deinit();
        var diag: std.zon.parse.Diagnostics = undefined;
        const catalog = try ui.fonts.Catalog.parse(.{
            .gpa = a,
            .arena = rig.arena.allocator(),
            .source = @embedFile("input.fonts.zon"),
            .diagnostics = &diag,
        });
        rig.project = try ui.Project.loadWithCatalog(a, @embedFile("input.uib"), catalog);
        errdefer rig.project.deinit();
        rig.engine = try catalog.createEngine(shaped, a, rig.project, shaped.bundled_assets, .{});
        errdefer rig.engine.deinit();
        rig.screen = try rig.project.create(a, name, .{ .pixels = pixels, .engine = rig.engine.apiEngine() });
        errdefer rig.screen.deinit();
        rig.c = try Controls.init(a, &rig.screen, cfg);
    }

    pub fn deinit(rig: *Rig) void {
        rig.c.deinit();
        rig.screen.deinit();
        rig.engine.deinit();
        rig.project.deinit();
        rig.arena.deinit();
    }

    pub fn id(rig: *Rig, path: []const u8) ui.host.Id {
        return rig.screen.runtime.find(path).?;
    }

    pub fn alpha(rig: *Rig, path: []const u8) u8 {
        return rig.screen.runtime.readNode(rig.id(path)).?.p.alpha;
    }

    pub fn expectAlpha(rig: *Rig, path: []const u8, want: u8) !void {
        try t.expectEqual(want, rig.alpha(path));
    }

    pub fn next(rig: *Rig, kind: EventKind, path: []const u8) !void {
        const e = rig.c.poll() orelse return error.NoEvent;
        try t.expectEqual(kind, e.kind);
        try t.expectEqual(rig.id(path), e.node);
    }

    pub fn nextEvent(rig: *Rig, kind: EventKind, path: []const u8) !kit.controls.Event {
        const e = rig.c.poll() orelse return error.NoEvent;
        try t.expectEqual(kind, e.kind);
        try t.expectEqual(rig.id(path), e.node);
        return e;
    }

    pub fn none(rig: *Rig) !void {
        try t.expect(rig.c.poll() == null);
    }

    pub fn click(rig: *Rig, x: f32, y: f32) !void {
        try rig.c.pointerDown(1, x, y);
        try rig.c.pointerUp(1, x, y);
    }

    /// Whether anything wrote the tree since the last call: a state, an offset, a text.
    pub fn wrote(rig: *Rig, seen: *u64) bool {
        const now = rig.screen.runtime.revision;
        defer seen.* = now;
        return now != seen.*;
    }

    pub fn top(rig: *Rig, path: []const u8) !f32 {
        return (try rig.screen.read(rig.id(path))).rect.y;
    }
};

// Centres: Button (50, 25), Plain (130, 25), Toggle (195, 25), Check (35, 65), R1 (35, 105), R2 (95, 105),
// R3 (155, 105), S1 (35, 145), S2 (95, 145), Tab1 (50, 185), Tab2 (130, 185), Tab3 (210, 185), List rows (50, 225 + 30 i),
// Handle (150, 230), GumList (205, 260), Field (110, 345), Field2 (110, 385), Gum (50, 425), Bare (130, 425),
// GumCheck (195, 425), GumTabs (50, 465) (130, 465) (210, 465).

test "binding: documents' behavior names select the kinds and the initial states apply" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try t.expectEqual(@as(?kit.controls.Kind, .button), c.kindOf(rig.id("Button")));
    try t.expectEqual(@as(?kit.controls.Kind, .toggle), c.kindOf(rig.id("Toggle")));
    try t.expectEqual(@as(?kit.controls.Kind, .check_box), c.kindOf(rig.id("Check")));
    try t.expectEqual(@as(?kit.controls.Kind, .radio_button), c.kindOf(rig.id("Others/S2")));
    try t.expectEqual(@as(?kit.controls.Kind, .tab_group), c.kindOf(rig.id("Tabs")));
    try t.expectEqual(@as(?kit.controls.Kind, .button), c.kindOf(rig.id("Tabs/tab2")));
    try t.expectEqual(@as(?kit.controls.Kind, .scroll_view), c.kindOf(rig.id("List")));
    try t.expectEqual(@as(?kit.controls.Kind, .draggable), c.kindOf(rig.id("Handle")));
    try t.expectEqual(@as(?kit.controls.Kind, .text_input), c.kindOf(rig.id("Field")));
    try t.expectEqual(@as(?kit.controls.Kind, .button), c.kindOf(rig.id("Gum")));
    try t.expectEqual(@as(?kit.controls.Kind, .tab_group), c.kindOf(rig.id("GumTabs")));
    try t.expectEqual(@as(?kit.controls.Kind, .scroll_view), c.kindOf(rig.id("GumList")));
    try t.expectEqual(@as(?kit.controls.Kind, null), c.kindOf(rig.id("Radios")));
    try t.expectEqual(@as(?ui.host.Id, rig.id("Button")), try c.controlAt(50, 25));
    try t.expectEqual(@as(?ui.host.Id, null), try c.controlAt(230, 495));
    try rig.expectAlpha("Button", code(enabled, off));
    try rig.expectAlpha("Toggle", code(enabled, off));
    try rig.expectAlpha("Gum", code(enabled, off));
    try rig.expectAlpha("GumCheck", code(enabled, off));
}

test "button: touch push, drag off and back, click on release, no highlight" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try c.pointerMove(1, 50, 25); // touch: hover does nothing
    try c.hover(50, 25);
    try rig.expectAlpha("Button", code(enabled, off));
    try c.pointerDown(1, 50, 25);
    const down = try rig.nextEvent(.pressed, "Button");
    try t.expectEqual(@as(f32, 50), down.x);
    try rig.expectAlpha("Button", code(pushed, off));
    try c.pointerMove(1, 300, 300); // the pointer leaves: enabled again, the press is remembered
    try rig.expectAlpha("Button", code(enabled, off));
    try c.pointerMove(1, 60, 30);
    try rig.expectAlpha("Button", code(pushed, off));
    try c.pointerUp(1, 60, 30);
    try rig.next(.clicked, "Button");
    try rig.none();
    try rig.expectAlpha("Button", code(enabled, off));

    try c.pointerDown(1, 50, 25); // released outside: no click, a cancel
    try rig.next(.pressed, "Button");
    try c.pointerUp(1, 230, 300);
    try rig.next(.canceled, "Button");
    try rig.none();

    try c.pointerDown(3, 50, 25); // taken away
    try c.pointerCancel(3);
    try rig.next(.pressed, "Button");
    try rig.next(.canceled, "Button");
    try c.pointerUp(3, 50, 25);
    try rig.none();
}

test "hover: a mouse highlights unless something else is pushed, leaving clears it" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    try c.hover(50, 25);
    try rig.expectAlpha("Button", code(highlighted, off));
    try c.hover(195, 25);
    try rig.expectAlpha("Button", code(enabled, off));
    try rig.expectAlpha("Toggle", code(highlighted, off));
    try c.pointerDown(1, 195, 25);
    try rig.expectAlpha("Toggle", code(pushed, off));
    try c.pointerMove(1, 50, 25); // pushed elsewhere: Button must not highlight
    try rig.expectAlpha("Button", code(enabled, off));
    try c.pointerUp(1, 50, 25);
    try rig.expectAlpha("Button", code(highlighted, off));
    try c.hoverLeave();
    try rig.expectAlpha("Button", code(enabled, off));
    // a state the document does not have is ignored
    try c.hover(130, 25);
    try rig.expectAlpha("Plain", code(enabled, off));
    try c.pointerDown(1, 130, 25);
    try rig.expectAlpha("Plain", code(pushed, off));
    try c.pointerCancel(1);
    try c.setDevice(.touch);
    try c.hover(50, 25);
    try rig.expectAlpha("Button", code(enabled, off));
}

test "enabled: disabled ignores input, the state follows, and a disabled parent disables its controls" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try c.setEnabled(rig.id("Button"), false);
    try rig.expectAlpha("Button", code(disabled, off));
    try t.expect(!c.isEnabled(rig.id("Button")));
    try rig.c.pointerDown(1, 50, 25);
    try rig.c.pointerUp(1, 50, 25);
    try rig.none();
    try c.setEnabled(rig.id("Button"), true);
    try rig.expectAlpha("Button", code(enabled, off));
    try rig.click(50, 25);
    try rig.next(.pressed, "Button");
    try rig.next(.clicked, "Button");

    try c.setEnabled(rig.id("Radios"), false);
    try rig.expectAlpha("Radios/R1", code(disabled, off));
    try rig.click(35, 105);
    try rig.none();
    try t.expectEqual(@as(?bool, false), c.checked(rig.id("Radios/R1")));
    try c.setEnabled(rig.id("Radios"), true);
    try rig.expectAlpha("Radios/R1", code(enabled, off));
}

test "check box and toggle: click flips the state, three-state cycles" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try rig.click(35, 65);
    try rig.next(.pressed, "Check");
    try rig.next(.clicked, "Check");
    const e = try rig.nextEvent(.toggled, "Check");
    try t.expectEqual(@as(?bool, true), e.checked);
    try rig.expectAlpha("Check", code(enabled, on));
    try t.expectEqual(@as(?bool, true), c.checked(rig.id("Check")));
    try rig.c.pointerDown(1, 35, 65);
    try rig.expectAlpha("Check", code(pushed, on));
    try rig.c.pointerUp(1, 35, 65);
    c.clearEvents();
    try rig.expectAlpha("Check", code(enabled, off));

    c.setThreeState(rig.id("Check"), true);
    try rig.click(35, 65);
    try rig.click(35, 65); // false -> true -> null
    try t.expectEqual(@as(?bool, null), c.checked(rig.id("Check")));
    try rig.expectAlpha("Check", code(enabled, indeterminate));
    c.clearEvents();
    try c.setChecked(rig.id("Check"), false);
    try t.expectEqual(@as(?bool, false), (try rig.nextEvent(.toggled, "Check")).checked);
    try c.setEnabled(rig.id("Check"), false);
    try rig.expectAlpha("Check", code(disabled, off));

    try rig.click(195, 25);
    try rig.expectAlpha("Toggle", code(enabled, on));
    try rig.click(195, 25);
    try rig.expectAlpha("Toggle", code(enabled, off));
}

test "radio buttons are exclusive per parent and group name and raise selected with the group index" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try c.setRadioGroup(rig.id("Radios/R3"), "second");
    try c.setChecked(rig.id("Radios/R3"), true);
    try c.setChecked(rig.id("Others/S1"), true);
    c.clearEvents();

    try rig.click(35, 105);
    try rig.next(.pressed, "Radios/R1");
    try rig.next(.clicked, "Radios/R1");
    try rig.next(.toggled, "Radios/R1");
    const e = try rig.nextEvent(.selected, "Radios/R1");
    try t.expectEqual(@as(u32, 0), e.index);
    try rig.expectAlpha("Radios/R1", code(enabled, on));

    try rig.click(95, 105);
    c.clearEvents();
    try t.expectEqual(@as(?bool, false), c.checked(rig.id("Radios/R1")));
    try t.expectEqual(@as(?bool, true), c.checked(rig.id("Radios/R2")));
    try rig.expectAlpha("Radios/R1", code(enabled, off));
    try rig.expectAlpha("Radios/R2", code(enabled, on));
    try t.expectEqual(@as(?bool, true), c.checked(rig.id("Radios/R3"))); // another group
    try t.expectEqual(@as(?bool, true), c.checked(rig.id("Others/S1"))); // another parent

    try c.setChecked(rig.id("Radios/R1"), true); // the unchecked one reports before the newly checked one
    try rig.next(.toggled, "Radios/R2");
    try rig.next(.toggled, "Radios/R1");
    try t.expectEqual(@as(u32, 0), (try rig.nextEvent(.selected, "Radios/R1")).index);
    try rig.click(35, 105); // clicking the checked radio again changes nothing
    try rig.next(.pressed, "Radios/R1");
    try rig.next(.clicked, "Radios/R1");
    try rig.none();
}

test "tab groups, native and Gum names: clicking a tab applies its state on the group and raises selected once" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try t.expectEqual(@as(?u32, null), c.selectedTab(rig.id("Tabs")));
    try rig.click(130, 185);
    try rig.next(.pressed, "Tabs/tab2");
    try rig.next(.clicked, "Tabs/tab2");
    const e = try rig.nextEvent(.selected, "Tabs");
    try t.expectEqual(@as(u32, 1), e.index);
    try rig.expectAlpha("Tabs", 41);
    try t.expectEqual(@as(?u32, 1), c.selectedTab(rig.id("Tabs")));
    try rig.click(130, 185);
    c.clearEvents();
    try c.selectTab(rig.id("Tabs"), 2);
    try t.expectEqual(@as(u32, 2), (try rig.nextEvent(.selected, "Tabs")).index);
    try rig.expectAlpha("Tabs", 42);

    try rig.click(210, 465);
    c.clearEvents();
    try rig.expectAlpha("GumTabs", 42);
    try t.expectEqual(@as(?u32, 2), c.selectedTab(rig.id("GumTabs")));
}

test "Gum names work as aliases" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    try c.hover(50, 425);
    try rig.expectAlpha("Gum", code(highlighted, off));
    try c.pointerDown(1, 50, 425);
    try rig.expectAlpha("Gum", code(pushed, off));
    try c.pointerUp(1, 50, 425);
    try rig.next(.pressed, "Gum");
    try rig.next(.clicked, "Gum");
    try rig.click(195, 425);
    try rig.expectAlpha("GumCheck", code(highlighted, on)); // the mouse is still over it
    try c.wheel(205, 260, 0, 60);
    try t.expectEqual(@as(f32, 60), c.scrollOffset(rig.id("GumList")).?[1]);
    try c.setEnabled(rig.id("Gum"), false);
    try rig.expectAlpha("Gum", code(disabled, off));
}

test "scroll: a drag past the slop scrolls the inner panel and cancels the press on the row" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const list = rig.id("List");
    const row = "List/Clip/Inner/B0";
    try t.expectEqual(@as(f32, 210), try rig.top(row));
    try c.pointerDown(1, 50, 225);
    try rig.next(.pressed, row);
    try c.pointerMove(1, 50, 220); // inside the slop
    try t.expectEqual(@as(f32, 0), c.scrollOffset(list).?[1]);
    try c.pointerMove(1, 50, 205); // 20 px up: the drag begins and the content follows the press point
    try rig.next(.canceled, row);
    try t.expectApproxEqAbs(@as(f32, 20), c.scrollOffset(list).?[1], 0.001);
    try t.expectApproxEqAbs(@as(f32, 190), try rig.top(row), 0.001);
    try c.pointerUp(1, 50, 205);
    try rig.none(); // a drag is not a click
    try rig.expectAlpha(row, code(enabled, off));
}

test "scroll: a stationary tap on a row still clicks" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    try rig.c.pointerDown(1, 50, 225);
    try rig.c.pointerMove(1, 53, 228); // wobble below the slop
    try rig.c.pointerUp(1, 53, 228);
    try rig.next(.pressed, "List/Clip/Inner/B0");
    try rig.next(.clicked, "List/Clip/Inner/B0");
}

fn fling(a: std.mem.Allocator) !f32 {
    var rig: Rig = undefined;
    try rig.init(a, .{});
    defer rig.deinit();
    const dt: f32 = 1.0 / 60.0;
    try rig.c.pointerDown(1, 50, 300);
    var y: f32 = 300;
    for (0..4) |_| {
        try rig.c.step(dt);
        y -= 12;
        try rig.c.pointerMove(1, 50, y);
    }
    try rig.c.pointerUp(1, 50, y);
    for (0..90) |_| try rig.c.step(dt);
    return rig.c.scrollOffset(rig.id("List")).?[1];
}

test "scroll: inertia decays over steps and clamps at the edges, deterministically" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const list = rig.id("List");
    const dt: f32 = 1.0 / 60.0;
    var y: f32 = 300;
    try c.pointerDown(1, 50, y);
    for (0..5) |_| {
        try c.step(dt);
        y -= 12;
        try c.pointerMove(1, 50, y);
    }
    try c.pointerUp(1, 50, y);
    const at_release = c.scrollOffset(list).?[1];
    try t.expect(at_release > 30 and at_release < 200);
    var prev = at_release;
    for (0..600) |_| {
        try c.step(dt);
        const now = c.scrollOffset(list).?[1];
        try t.expect(now >= prev and now <= 200); // monotonic, never past the end
        prev = now;
    }
    const settled = c.scrollOffset(list).?[1];
    try c.step(dt);
    try t.expectEqual(settled, c.scrollOffset(list).?[1]);
    try t.expect(settled > at_release);

    try c.scrollTo(list, 0, 0); // dragging past the top is clamped
    try c.pointerDown(1, 50, 305);
    try c.pointerMove(1, 50, 280);
    try c.pointerMove(1, 50, 500);
    try t.expectEqual(@as(f32, 0), c.scrollOffset(list).?[1]);
    try c.pointerCancel(1);

    try t.expectEqual(try fling(t.allocator), try fling(t.allocator));
}

test "scroll: the wheel scrolls the view under the point, clipped rows are not hit" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const list = rig.id("List");
    try c.wheel(50, 260, 0, 60);
    try t.expectEqual(@as(f32, 60), c.scrollOffset(list).?[1]);
    try c.wheel(50, 260, 0, 1000);
    try t.expectEqual(@as(f32, 200), c.scrollOffset(list).?[1]);
    try c.wheel(230, 460, 0, -50); // outside the view: nothing
    try t.expectEqual(@as(f32, 200), c.scrollOffset(list).?[1]);
    try c.scrollTo(list, 0, 200);
    // the first rows are scrolled out of the clip: pressing where B0 was hits another row
    const hit = (try rig.screen.hitTest(50, 215, null)).?;
    try t.expect(hit != rig.id("List/Clip/Inner/B0"));
    try t.expect((try rig.screen.hitTest(50, 205, null)) != rig.id("List/Clip/Inner/B0"));
    try c.setEnabled(list, false);
    try c.wheel(50, 260, 0, -100);
    try t.expectEqual(@as(f32, 200), c.scrollOffset(list).?[1]);
}

test "multi-pointer: a second pointer on a pressed button is ignored, one press is one click" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try c.pointerDown(1, 50, 25);
    try c.pointerDown(2, 70, 25); // same button: ignored
    try rig.next(.pressed, "Button");
    try rig.none();
    try c.pointerUp(2, 70, 25); // the ignored pointer's release neither clicks nor releases the press
    try rig.none();
    try rig.expectAlpha("Button", code(pushed, off));
    try c.pointerUp(1, 50, 25);
    try rig.next(.clicked, "Button");
    try rig.none();

    try c.pointerDown(1, 50, 25);
    try c.pointerDown(2, 70, 25);
    try c.pointerCancel(2);
    try c.pointerUp(1, 50, 25);
    try rig.next(.pressed, "Button");
    try rig.next(.clicked, "Button");
    try rig.none();

    try c.pointerDown(2, 70, 25); // free again
    try c.pointerUp(2, 70, 25);
    try rig.next(.pressed, "Button");
    try rig.next(.clicked, "Button");

    c.clearEvents();
    try c.pointerDown(1, 50, 25); // two buttons press independently
    try c.pointerDown(2, 35, 65);
    try c.pointerUp(2, 35, 65);
    try c.pointerUp(1, 50, 25);
    var clicks: usize = 0;
    while (c.poll()) |e| if (e.kind == .clicked) {
        clicks += 1;
    };
    try t.expectEqual(@as(usize, 2), clicks);
}

test "multi-pointer: a second pointer cannot drive, stop or fling a scroll held by the first" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const list = rig.id("List");
    try c.pointerDown(1, 50, 300);
    try c.pointerMove(1, 50, 270);
    try t.expectApproxEqAbs(@as(f32, 30), c.scrollOffset(list).?[1], 0.001);
    try c.pointerDown(2, 50, 240);
    try c.pointerMove(2, 50, 200);
    try t.expectApproxEqAbs(@as(f32, 30), c.scrollOffset(list).?[1], 0.001);
    try c.pointerUp(2, 50, 200); // must not release pointer 1's drag
    try c.pointerMove(1, 50, 260);
    try t.expectApproxEqAbs(@as(f32, 40), c.scrollOffset(list).?[1], 0.001);
    try c.step(1.0 / 60.0);
    try c.pointerUp(1, 50, 260);
    try c.step(1.0 / 60.0);
    const moving = c.scrollOffset(list).?[1];
    try t.expect(moving > 40);
    try c.pointerDown(3, 50, 240); // a fresh pointer takes the scroll again and stops its inertia
    try c.step(0.5);
    try t.expectEqual(moving, c.scrollOffset(list).?[1]);
}

test "draggable: a press past the slop becomes a drag, owns its pointer and does not click" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try c.pointerDown(1, 150, 230);
    try rig.next(.pressed, "Handle");
    try c.pointerMove(1, 154, 230); // inside the slop
    try rig.none();
    try c.pointerMove(1, 170, 230);
    try rig.next(.canceled, "Handle");
    const start = try rig.nextEvent(.drag_start, "Handle");
    try t.expectEqual(@as(f32, 150), start.x);
    try t.expectEqual(@as(f32, 230), start.y);
    const first = try rig.nextEvent(.drag, "Handle");
    try t.expectEqual(@as(f32, 20), first.dx);
    try t.expectEqual(@as(f32, 170), first.x);
    try c.pointerMove(1, 475, 240); // far outside the node: the pointer is still captured
    const second = try rig.nextEvent(.drag, "Handle");
    try t.expectEqual(@as(f32, 305), second.dx);
    try t.expectEqual(@as(f32, 10), second.dy);
    try c.pointerUp(1, 475, 240);
    const end = try rig.nextEvent(.drag_end, "Handle");
    try t.expect(!end.canceled);
    try rig.none();

    try c.pointerDown(1, 150, 230); // a tap clicks
    try c.pointerUp(1, 150, 230);
    try rig.next(.pressed, "Handle");
    try rig.next(.clicked, "Handle");
    try rig.none();

    try c.pointerDown(1, 150, 230); // a canceled drag ends with drag_end.canceled
    try c.pointerMove(1, 190, 230);
    c.clearEvents();
    try c.pointerCancel(1);
    try t.expect((try rig.nextEvent(.drag_end, "Handle")).canceled);
}

test "keyboard: tab walks the enabled visible controls in tree order and focused states show" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try t.expect(!try c.key(.enter, .{})); // nothing focused
    try t.expect(try c.key(.tab, .{}));
    const e = try rig.nextEvent(.focus_changed, "Button");
    try t.expect(e.focused);
    try t.expectEqual(@as(?ui.host.Id, rig.id("Button")), c.focused());
    try rig.expectAlpha("Button", code(focused, off));
    try t.expect(try c.key(.tab, .{}));
    try rig.next(.focus_changed, "Button");
    try t.expect((try rig.nextEvent(.focus_changed, "Plain")).focused);
    try rig.expectAlpha("Button", code(enabled, off));
    try rig.expectAlpha("Plain", code(enabled, off)); // no focused state: falls back to enabled
    try t.expect(try c.key(.tab, .{}));
    try t.expect(try c.key(.tab, .{}));
    c.clearEvents();
    try t.expectEqual(@as(?ui.host.Id, rig.id("Check")), c.focused());
    try t.expect(try c.key(.tab, .{})); // Hidden is skipped
    try t.expectEqual(@as(?ui.host.Id, rig.id("Radios/R1")), c.focused());
    try t.expect(try c.key(.tab, .{ .shift = true }));
    try t.expectEqual(@as(?ui.host.Id, rig.id("Check")), c.focused());
    try c.setEnabled(rig.id("Check"), false); // a disabled control loses focus
    try t.expectEqual(@as(?ui.host.Id, null), c.focused());
    try t.expect(try c.key(.tab, .{ .shift = true })); // backwards from nothing: the last one
    try t.expectEqual(@as(?ui.host.Id, rig.id("FormScroll/Clip/Inner/F3")), c.focused());
    try t.expect(try c.key(.escape, .{}));
    try t.expectEqual(@as(?ui.host.Id, null), c.focused());
    try t.expect(!try c.key(.escape, .{}));
}

test "keyboard: enter and space activate, arrows move within a radio group and a tab group" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try t.expect(try c.focus(rig.id("Button")));
    c.clearEvents();
    try t.expect(try c.key(.enter, .{}));
    try rig.next(.clicked, "Button");
    try t.expect(!try c.key(.left, .{})); // arrows mean nothing on a plain button
    try t.expect(try c.focus(rig.id("Check")));
    c.clearEvents();
    try t.expect(try c.key(.space, .{}));
    try rig.next(.clicked, "Check");
    try t.expectEqual(@as(?bool, true), (try rig.nextEvent(.toggled, "Check")).checked);
    try rig.expectAlpha("Check", code(focused, on));

    try t.expect(try c.focus(rig.id("Radios/R1")));
    c.clearEvents();
    try t.expect(try c.key(.right, .{}));
    try rig.next(.focus_changed, "Radios/R1");
    try rig.next(.focus_changed, "Radios/R2");
    try rig.next(.toggled, "Radios/R2");
    try t.expectEqual(@as(u32, 1), (try rig.nextEvent(.selected, "Radios/R2")).index);
    try t.expectEqual(@as(?bool, true), c.checked(rig.id("Radios/R2")));
    try rig.expectAlpha("Radios/R2", code(focused, on));
    try t.expect(try c.key(.right, .{}));
    try t.expect(try c.key(.right, .{})); // wraps to the first
    try t.expectEqual(@as(?ui.host.Id, rig.id("Radios/R1")), c.focused());
    try t.expect(try c.key(.up, .{})); // and back to the last
    try t.expectEqual(@as(?ui.host.Id, rig.id("Radios/R3")), c.focused());
    try t.expectEqual(@as(?bool, true), c.checked(rig.id("Radios/R3")));

    try t.expect(try c.focus(rig.id("Tabs/tab1")));
    c.clearEvents();
    try t.expect(try c.key(.right, .{}));
    try t.expectEqual(@as(?ui.host.Id, rig.id("Tabs/tab2")), c.focused());
    try t.expectEqual(@as(?u32, 1), c.selectedTab(rig.id("Tabs")));
    try rig.expectAlpha("Tabs", 41);
    try t.expect(try c.key(.left, .{}));
    try t.expect(try c.key(.left, .{}));
    try t.expectEqual(@as(?u32, 2), c.selectedTab(rig.id("Tabs")));
}

test "text input: focus follows presses and the chain, and the caller wires a TextInput to the events" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    var field = try kit.TextInput.init(t.allocator, .{
        .screen = &rig.screen,
        .value = rig.id("Field/Value"),
        .field = rig.id("Field"),
        .caret = rig.id("Field/Caret"),
        .capacity = 24,
    });
    defer field.deinit();

    try c.pointerDown(1, 110, 345);
    const gained = try rig.nextEvent(.focus_changed, "Field");
    try t.expect(gained.focused);
    const press = try rig.nextEvent(.pressed, "Field");
    field.setFocus(gained.focused); // the caller's wiring
    try t.expect(try field.tap(press.x, press.y));
    try c.pointerUp(1, 110, 345);
    try rig.next(.clicked, "Field");
    try t.expect(field.isFocused());
    try t.expectEqual(@as(?ui.host.Id, rig.id("Field")), c.focused());
    try t.expect(!field.key(.tab, .{})); // the input refuses Tab, so Controls gets it
    try t.expect(try c.key(.tab, .{}));
    try t.expect(!(try rig.nextEvent(.focus_changed, "Field")).focused);
    try t.expect((try rig.nextEvent(.focus_changed, "Field2")).focused);
    try c.pointerDown(1, 50, 25); // a press elsewhere drops the focus of a text input...
    try t.expect(!(try rig.nextEvent(.focus_changed, "Field2")).focused);
    try rig.next(.pressed, "Button");
    try c.pointerUp(1, 50, 25);
    c.clearEvents();
    try t.expect(try c.focus(rig.id("Button"))); // ...but not of a keyboard-focused button
    c.clearEvents();
    try c.pointerDown(1, 50, 225);
    try c.pointerUp(1, 50, 225);
    try t.expectEqual(@as(?ui.host.Id, rig.id("Button")), c.focused());
    field.setFocus(false);
    try t.expect(!field.key(.space, .{}));
}

test "explicit bind, missing parts and the event queue" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{ .event_capacity = 3 });
    defer rig.deinit();
    const c = &rig.c;
    try c.bind(rig.id("Others"), .button); // no states at all: ignored like Gum
    try t.expectError(error.MissingParts, c.bind(rig.id("Radios"), .scroll_view));
    try t.expectError(error.MissingParts, c.bind(rig.id("Radios"), .tab_group));
    try rig.click(150, 140); // beside S2, on the bound container
    try rig.next(.pressed, "Others");
    try rig.next(.clicked, "Others");
    try rig.none();
    for (0..3) |_| try rig.click(50, 25); // each click: pressed + clicked
    try t.expect(c.dropped > 0);
    try t.expectEqual(@as(usize, 3), c.len);
}

test "no allocation in pointer, hover, wheel, key, step and poll paths" {
    var counter = std.testing.FailingAllocator.init(t.allocator, .{});
    var rig: Rig = undefined;
    try rig.init(counter.allocator(), .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    var field = try kit.TextInput.init(counter.allocator(), .{
        .screen = &rig.screen,
        .value = rig.id("Field/Value"),
        .field = rig.id("Field"),
        .caret = rig.id("Field/Caret"),
        .capacity = 24,
    });
    defer field.deinit();
    // The first setEnabled(false) of a node keeps its path for rebind, which allocates.
    try c.setEnabled(rig.id("Button"), false);
    try c.setEnabled(rig.id("Button"), true);
    const before = counter.alloc_index;
    const bytes = counter.allocated_bytes;
    for (0..2) |_| {
        try c.hover(50, 25);
        try rig.click(50, 25);
        try rig.click(35, 65);
        try rig.click(195, 25);
        try rig.click(35, 105);
        try rig.click(95, 105);
        try rig.click(130, 185);
        try rig.click(210, 465);
        try rig.click(195, 425);
        try rig.click(50, 425);
        try c.pointerDown(1, 150, 230);
        try c.pointerMove(1, 190, 240);
        try c.pointerUp(1, 190, 240);
        try c.pointerDown(1, 50, 300);
        try c.pointerMove(1, 50, 250);
        try c.step(1.0 / 60.0);
        try c.pointerUp(1, 50, 250);
        for (0..30) |_| try c.step(1.0 / 60.0);
        try c.wheel(50, 260, 0, -300);
        try c.wheel(205, 260, 0, 40);
        try c.pointerDown(1, 110, 345);
        try c.pointerCancel(1);
        try c.hoverLeave();
        _ = try c.key(.tab, .{});
        _ = try c.key(.tab, .{});
        _ = try c.key(.space, .{});
        _ = try c.key(.right, .{ .shift = true });
        _ = try c.key(.tab, .{ .shift = true });
        _ = try c.key(.enter, .{});
        _ = try c.key(.escape, .{});
        try c.setEnabled(rig.id("Button"), false);
        try c.setEnabled(rig.id("Button"), true);
        try c.setChecked(rig.id("Check"), true);
        try c.selectTab(rig.id("Tabs"), 1);
        try c.scrollTo(rig.id("List"), 0, 20);
        while (c.poll()) |_| {}
    }
    try t.expectEqual(before, counter.alloc_index);
    try t.expectEqual(bytes, counter.allocated_bytes);
}

test "a removed item's disabled flag does not carry over to the item that reuses its slot" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try rig.screen.reserve("Btn", 1);
    const root = rig.screen.runtime.publicId(0);
    const first = try rig.screen.addItem(root, "Btn");
    try c.bindTree(first);
    try t.expectEqual(@as(?kit.controls.Kind, .button), c.kindOf(first));
    try c.setEnabled(first, false);
    try t.expect(!c.isEnabled(first));
    try rig.screen.removeItem(first);
    const second = try rig.screen.addItem(root, "Btn");
    try t.expectEqual(@as(u32, @truncate(first)), @as(u32, @truncate(second)));
    try t.expect(c.isEnabled(second));

    try c.bindTree(second);
    try c.setEnabled(second, false);
    try c.forget(second);
    try rig.screen.removeItem(second);
    const third = try rig.screen.addItem(root, "Btn");
    try t.expect(c.isEnabled(third));
    try c.forget(second); // after the removal: sweeps the dead item's flags, including the first one's
    try t.expectEqual(@as(usize, 0), c.flags.count());
    try t.expectEqual(@as(usize, 0), c.off_count);
}

test "forget drops an item's controls, focus, pointers and flags and keeps the others working" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    const base = c.list.items.len;
    try rig.screen.reserve("Btn", 2);
    const root = rig.screen.runtime.publicId(0);
    const item = try rig.screen.addItem(root, "Btn"); // at (0, 0), over the Button's corner
    try c.bindTree(item);
    try t.expectEqual(base + 1, c.list.items.len);
    try t.expect(try c.focus(item));
    c.clearEvents();
    try c.pointerDown(1, 5, 5);
    try t.expectEqual(EventKind.pressed, c.poll().?.kind);
    try c.forget(item);
    const lost = c.poll().?;
    try t.expectEqual(EventKind.focus_changed, lost.kind);
    try t.expectEqual(EventKind.canceled, c.poll().?.kind); // the press that died with its control
    try t.expect(!lost.focused);
    try t.expectEqual(item, lost.node);
    try t.expectEqual(@as(?ui.host.Id, null), c.focused());
    try t.expectEqual(base, c.list.items.len);
    try rig.screen.removeItem(item);
    try c.pointerUp(1, 5, 5); // the dropped press neither clicks nor cancels
    try rig.none();
    try rig.click(50, 25); // by_id still maps the others
    try rig.next(.pressed, "Button");
    try rig.next(.clicked, "Button");

    // A removed control no longer counts as focused; without `forget` the next Tab starts from the first control.
    const again = try rig.screen.addItem(root, "Btn");
    try c.bindTree(again);
    try t.expect(try c.focus(rig.id("Check")));
    try t.expect(try c.focus(again));
    try rig.screen.removeItem(again);
    try t.expectEqual(@as(?ui.host.Id, null), c.focused());
    try t.expect(try c.key(.tab, .{}));
    try t.expectEqual(@as(?ui.host.Id, rig.id("Button")), c.focused());
    try c.forget(again);
    try t.expectEqual(base, c.list.items.len);
    try t.expectEqual(@as(?kit.controls.Kind, null), c.kindOf(again));
}

test "a document without a focused state shows hover while focused" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    try t.expect(try c.focus(rig.id("NoFocus")));
    try rig.expectAlpha("NoFocus", code(enabled, off));
    try c.hover(50, 515);
    try rig.expectAlpha("NoFocus", code(highlighted, off));
    try c.hoverLeave();
    try rig.expectAlpha("NoFocus", code(enabled, off));
    try c.hover(50, 515);
    try rig.expectAlpha("NoFocus", code(highlighted, off));
}

test "a text input inside a scroll view takes focus on release, and a drag that starts on it scrolls instead" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const form = rig.id("FormScroll");
    const field = "FormScroll/Clip/Inner/F1";
    try c.pointerDown(1, 110, 555);
    try rig.none(); // no focus, no pressed (so no tap) yet
    try c.pointerMove(1, 110, 535);
    try t.expectApproxEqAbs(@as(f32, 20), c.scrollOffset(form).?[1], 0.001);
    try c.pointerUp(1, 110, 535);
    try rig.none(); // a drag neither focused nor canceled the field
    try t.expectEqual(@as(?ui.host.Id, null), c.focused());

    try c.scrollTo(form, 0, 0);
    try c.pointerDown(1, 110, 555);
    try rig.none();
    try c.pointerUp(1, 110, 555);
    try t.expect((try rig.nextEvent(.focus_changed, field)).focused);
    try rig.next(.pressed, field);
    try rig.next(.clicked, field);
    try rig.none();

    try c.pointerDown(1, 110, 555); // a cancel before the release leaves it alone, too
    try c.pointerCancel(1);
    try rig.none();
}

const PassThrough = struct {
    skip: ui.host.Id = std.math.maxInt(ui.host.Id),

    fn accepts(ptr: *anyopaque, id: ui.host.Id) bool {
        const self: *PassThrough = @ptrCast(@alignCast(ptr));
        return id != self.skip;
    }

    fn expose(_: *anyopaque, _: ui.host.Id) bool {
        return true;
    }
};

test "a hit policy lets a transparent overlay pass input through to the control under it" {
    var pass: PassThrough = .{};
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{ .hit_policy = .{ .ptr = &pass, .accepts = PassThrough.accepts, .expose_children = PassThrough.expose } });
    defer rig.deinit();
    const c = &rig.c;
    try rig.screen.node(rig.id("Overlay")).set(.visible, true);
    try rig.click(50, 25); // the overlay is the frontmost node and not a control
    try rig.none();
    try t.expectEqual(@as(?ui.host.Id, null), try c.controlAt(50, 25));
    pass.skip = rig.id("Overlay");
    try rig.click(50, 25);
    try rig.next(.pressed, "Button");
    try rig.next(.clicked, "Button");
    try t.expectEqual(@as(?ui.host.Id, rig.id("Button")), try c.controlAt(50, 25));
}

test "slop is in canvas pixels: a 2x view needs twice the pointer travel" {
    var rig: Rig = undefined;
    try rig.initPixels(t.allocator, .{}, .{ 480, 1200 });
    defer rig.deinit();
    const c = &rig.c;
    const list = rig.id("List");
    try c.pointerDown(1, 100, 450); // a row, canvas (50, 225)
    try rig.next(.pressed, "List/Clip/Inner/B0");
    try c.pointerMove(1, 100, 435); // 15 pointer pixels: 7.5 canvas, inside the 10 canvas pixel slop
    try t.expectEqual(@as(f32, 0), c.scrollOffset(list).?[1]);
    try rig.none();
    try c.pointerMove(1, 100, 425); // 25 pointer pixels: 12.5 canvas
    try rig.next(.canceled, "List/Clip/Inner/B0");
    try t.expectApproxEqAbs(@as(f32, 12.5), c.scrollOffset(list).?[1], 0.001);
    try t.expectApproxEqAbs(@as(f32, 197.5), try rig.top("List/Clip/Inner/B0"), 0.001);
    try c.pointerUp(1, 100, 425);
}

test "arrow keys in a tab group skip disabled tabs" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try c.setEnabled(rig.id("Tabs/tab2"), false);
    try t.expect(try c.focus(rig.id("Tabs/tab1")));
    try t.expect(try c.key(.right, .{}));
    try t.expectEqual(@as(?ui.host.Id, rig.id("Tabs/tab3")), c.focused());
    try t.expectEqual(@as(?u32, 2), c.selectedTab(rig.id("Tabs")));
    try t.expect(try c.key(.left, .{}));
    try t.expectEqual(@as(?ui.host.Id, rig.id("Tabs/tab1")), c.focused());
    try t.expectEqual(@as(?u32, 0), c.selectedTab(rig.id("Tabs")));
}

test "idle steps, still pointers and repeated writes do not touch the tree again" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    var seen: u64 = 0;
    _ = rig.wrote(&seen);
    try c.step(1.0 / 60.0);
    try t.expect(!rig.wrote(&seen));
    try c.pointerMove(1, 5, 590); // over nothing
    try t.expect(!rig.wrote(&seen));
    try c.hover(50, 25);
    try t.expect(rig.wrote(&seen));
    try c.hover(55, 26); // still the same control
    try c.pointerMove(1, 56, 27);
    try c.step(1.0 / 60.0);
    try t.expect(!rig.wrote(&seen));
    try c.scrollTo(rig.id("List"), 0, 120);
    try t.expect(rig.wrote(&seen));
    try c.scrollTo(rig.id("List"), 0, 120);
    try c.step(1.0 / 60.0);
    try t.expect(!rig.wrote(&seen));
}

fn mainSource(a: std.mem.Allocator, extra: bool, check: bool) ![]u8 {
    return std.fmt.allocPrint(a,
        \\.{{ .kind = .screen, .name = "Main", .canvas = .{{ 240, 300 }}, .root = .{{ .name = "Root", .children = .{{
        \\    {s}
        \\    {s}
        \\    .{{ .name = "Tabs", .instance = "Tabs", .overrides = .{{ .x = 10, .y = 50 }} }},
        \\    .{{ .name = "List", .instance = "Scroll", .overrides = .{{ .x = 10, .y = 100 }} }},
        \\    .{{ .name = "B", .instance = "Btn", .overrides = .{{ .x = 130, .y = 10 }} }},
        \\    .{{ .name = "Raw", .size = .{{ .w = 40, .h = 30 }}, .offset = .{{ 180, 100 }} }},
        \\}} }} }}
        \\
    , .{
        if (extra) ".{ .name = \"Extra\", .instance = \"Btn\", .overrides = .{ .x = 130, .y = 150 } }," else "",
        if (check) ".{ .name = \"Check\", .instance = \"Chk\", .overrides = .{ .x = 10, .y = 10 } }," else "",
    });
}

test "rebind carries checked, tab, scroll, enabled and focus over a hot reload by node path" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ "Btn", "Chk", "Tabs", "Scroll" }) |name|
        try tmp.dir.writeFile(t.io, .{ .sub_path = name ++ ".ui.zon", .data = @embedFile("testdata/" ++ name ++ ".ui.zon") });
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    const v1 = try mainSource(t.allocator, false, true);
    defer t.allocator.free(v1);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "Main.ui.zon", .data = v1 });
    var sink: std.Io.Writer.Allocating = .init(t.allocator);
    defer sink.deinit();
    var h = try ui.HotReload.init(t.allocator, t.io, .{ .dir = dir }, &sink.writer);
    defer h.deinit();
    const options: ui.host.Options = .{ .pixels = .{ 240, 300 } };
    var screen = try h.project().create(t.allocator, "Main", options);
    defer screen.deinit();
    try h.add(&screen, "Main", options, null, null);
    var c = try Controls.init(t.allocator, &screen, .{});
    defer c.deinit();
    const rt = &screen.runtime;

    const check_before = rt.find("Check").?;
    try c.setChecked(check_before, true);
    try c.selectTab(rt.find("Tabs").?, 1);
    try c.scrollTo(rt.find("List").?, 0, 50);
    try c.setEnabled(rt.find("B").?, false);
    try c.bind(rt.find("Raw").?, .button); // no behavior name: only rebind from the stored path brings it back
    try t.expect(try c.focus(check_before));

    // A node inserted first shifts every ordinal after it, and the new button is bound.
    const v2 = try mainSource(t.allocator, true, true);
    defer t.allocator.free(v2);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "Main.ui.zon", .data = v2 });
    try t.expectEqual(ui.reload.Outcome.reloaded, h.check());
    try c.rebind();
    const check = rt.find("Check").?;
    try t.expect(check != check_before);
    try t.expectEqual(@as(?bool, true), c.checked(check));
    try t.expectEqual(@as(?u32, 1), c.selectedTab(rt.find("Tabs").?));
    try t.expectEqual(@as(f32, 50), c.scrollOffset(rt.find("List").?).?[1]);
    try t.expect(!c.isEnabled(rt.find("B").?));
    try t.expectEqual(@as(?ui.host.Id, check), c.focused());
    try t.expectEqual(@as(?kit.controls.Kind, .button), c.kindOf(rt.find("Extra").?));
    try t.expectEqual(code(focused, on), rt.readNode(check).?.p.alpha);
    try t.expectEqual(@as(?kit.controls.Kind, .button), c.kindOf(rt.find("Raw").?));
    const refocus = c.poll().?; // the game rebuilds its inputs unfocused and hears who is focused
    try t.expectEqual(EventKind.focus_changed, refocus.kind);
    try t.expect(refocus.focused);
    try t.expectEqual(check, refocus.node);
    try t.expect(c.poll() == null);
    try c.pointerDown(1, 135, 165); // the new button works
    try t.expectEqual(EventKind.pressed, c.poll().?.kind);
    try c.pointerCancel(1);
    c.clearEvents();

    // A node that is gone drops its carried values: the focus and the flag of the removed one are not invented.
    const v3 = try mainSource(t.allocator, true, false);
    defer t.allocator.free(v3);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "Main.ui.zon", .data = v3 });
    try t.expectEqual(ui.reload.Outcome.reloaded, h.check());
    try c.rebind();
    try t.expectEqual(@as(?ui.host.Id, null), c.focused());
    try t.expect(!c.isEnabled(rt.find("B").?));
    try t.expectEqual(@as(?u32, 1), c.selectedTab(rt.find("Tabs").?));
}

test "a missing focused state is decided per checked value" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    try t.expect(try c.focus(rig.id("PartChk")));
    try rig.expectAlpha("PartChk", code(focused, off)); // this variant exists
    try c.setChecked(rig.id("PartChk"), true); // focused_on does not
    try rig.expectAlpha("PartChk", code(enabled, on));
    try c.hover(125, 515);
    try rig.expectAlpha("PartChk", code(highlighted, on));
    try c.hoverLeave();
    try c.setChecked(rig.id("PartChk"), false); // and the focused look is back
    try rig.expectAlpha("PartChk", code(focused, off));
}

test "forget ends a drag that dies with its control" {
    var rig: Rig = undefined;
    try rig.init(t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    try rig.screen.reserve("Drag", 1);
    const item = try rig.screen.addItem(rig.screen.runtime.publicId(0), "Drag"); // at (0, 0), 40 x 40
    try c.bindTree(item);
    try c.pointerDown(1, 5, 5);
    try c.pointerMove(1, 25, 5);
    c.clearEvents();
    try c.forget(item);
    const end = c.poll().?;
    try t.expectEqual(EventKind.drag_end, end.kind);
    try t.expect(end.canceled);
    try t.expectEqual(item, end.node);
    try t.expect(c.poll() == null);
    try rig.screen.removeItem(item);
    try c.pointerUp(1, 25, 5);
    try rig.none();
}

test {
    _ = @import("button_test.zig");
    _ = @import("widgets_test.zig");
    _ = @import("tree_test.zig");
    _ = @import("props_test.zig");
    _ = @import("editor_test.zig");
    _ = @import("tooltips_test.zig");
    _ = @import("window_test.zig");
}
