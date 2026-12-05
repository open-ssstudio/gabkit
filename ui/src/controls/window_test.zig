//! `window.Set` against real nodes: the `Windows` screen of the controls fixture (`testdata/WinFrame.ui.zon`).
const std = @import("std");
const ui = @import("gk_ui");
const kit = @import("gk_ui_controls");
const base = @import("controls_test.zig");
const window = kit.window;
const t = std.testing;

const configs = [_]window.Config{
    .{ .name = "open", .title = "Open", .min_w = 100, .min_h = 60, .state = .{ .rect = .{ .x = 30, .y = 40, .w = 200, .h = 150 } } },
    .{ .name = "hidden", .title = "Hidden", .min_w = 100, .min_h = 60, .state = .{ .rect = .{ .x = 240, .y = 120, .w = 220, .h = 180 }, .visible = false } },
};

fn near(expected: f32, actual: f32) !void {
    try t.expectApproxEqAbs(expected, actual, 0.01);
}

fn expectRect(expected: ui.draw.Rect, actual: ui.draw.Rect) !void {
    try near(expected.x, actual.x);
    try near(expected.y, actual.y);
    try near(expected.w, actual.w);
    try near(expected.h, actual.h);
}

const Fixture = struct {
    rig: base.Rig,
    buffer: [2]window.Window,
    set: window.Set,

    fn init(f: *Fixture) !void {
        try f.rig.initScreen(t.allocator, .{}, .{ 480, 360 }, "Windows");
        errdefer f.rig.deinit();
        f.set = try window.Set.init(&f.buffer, &configs);
        f.set.setBounds(.{ .x = 0, .y = 0, .w = 480, .h = 360 });
        f.set.above = f.rig.id("Top");
        try f.set.bind(&f.rig.screen, 0, f.rig.id("Open"));
        try f.set.bind(&f.rig.screen, 1, f.rig.id("Hidden"));
        try f.set.apply(&f.rig.screen);
    }

    fn frameRect(f: *Fixture, i: usize) !ui.draw.Rect {
        return (try f.rig.screen.read(f.set.items[i].binding.?.frame)).rect;
    }
};

/// `WinFrame`'s geometry.
fn expectSkin(s: window.Skin) !void {
    try near(30, s.bar_height);
    try near(2, s.border);
    try expectRect(.{ .x = -26, .y = 6, .w = 20, .h = 20 }, s.close);
    try expectRect(.{ .x = -48, .y = 6, .w = 20, .h = 20 }, s.collapse);
}

test "window: the skin is read from the bound nodes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.rig.deinit();
    try expectSkin(f.set.items[0].skin);
    // The hidden frame was shown for the read and hidden again.
    try t.expect(!(try f.rig.screen.read(f.rig.id("Hidden"))).visible);
    try expectRect(f.set.bodyRect(0), (try f.rig.screen.read(f.set.items[0].binding.?.body)).rect);
}

test "window: the skin reads under a hidden parent and from a folded window, and the hidden nodes hide again" {
    var f: Fixture = undefined;
    try f.init();
    defer f.rig.deinit();
    const rt = &f.rig.screen.runtime;
    var buffer: [1]window.Window = undefined;
    var nested = try window.Set.init(&buffer, configs[0..1]);
    try nested.bind(&f.rig.screen, 0, f.rig.id("Group/Nested"));
    try expectSkin(nested.items[0].skin);
    try t.expect(!rt.readNode(f.rig.id("Group")).?.p.visible);
    try t.expect(rt.readNode(f.rig.id("Group/Nested")).?.p.visible);
    // A folded window's body is hidden: binding it again reads the same skin and leaves the body hidden.
    f.set.setCollapsed(0, true);
    while (f.set.step(0.05)) {}
    try f.set.apply(&f.rig.screen);
    const body = f.set.items[0].binding.?.body;
    try t.expect(!rt.readNode(body).?.p.visible);
    try f.set.bind(&f.rig.screen, 0, f.rig.id("Open"));
    try expectSkin(f.set.items[0].skin);
    try t.expect(!rt.readNode(body).?.p.visible);
}

test "window: a window opened from hidden moves its nodes to its state rect, and its close button is where it hits" {
    var f: Fixture = undefined;
    try f.init();
    defer f.rig.deinit();
    try expectRect(f.set.shown(0), try f.frameRect(0));
    // Changed while hidden (a reset, a canvas resize): the show still writes it.
    f.set.items[1].state.rect.x = 250;
    try f.set.apply(&f.rig.screen);
    f.set.show(1);
    try f.set.apply(&f.rig.screen);
    const shown = f.set.shown(1);
    try near(250, shown.x);
    try expectRect(shown, try f.frameRect(1));
    const close = (try f.rig.screen.read(f.set.items[1].binding.?.close)).rect;
    try expectRect(window.Set.button(shown, f.set.items[1].skin.close), close);
    const hit = f.set.at(close.x + close.w / 2, close.y + close.h / 2).?;
    try t.expectEqual(@as(usize, 1), hit.window);
    try t.expectEqual(window.Part.close, hit.part);
    try t.expectEqual(window.Part.close, f.set.partOfNode(f.set.items[1].binding.?.close).?.part);
    // Hidden again, moved and shown: the same.
    f.set.hide(1);
    try f.set.apply(&f.rig.screen);
    f.set.items[1].state.rect.y = 20;
    f.set.show(1);
    try f.set.apply(&f.rig.screen);
    try expectRect(f.set.shown(1), try f.frameRect(1));
}

test "window: opacity fades every sprite and glyph of the window, not just its root" {
    var f: Fixture = undefined;
    try f.init();
    defer f.rig.deinit();
    f.set.setOpacity(0, 0.5);
    try f.set.apply(&f.rig.screen);
    const frame = try f.rig.screen.frame();
    const fill = (try f.rig.screen.read(f.rig.id("Open/Body/Fill"))).rect;
    var faded: usize = 0;
    for (frame.list.commands) |command| switch (command) {
        .quad => |q| if (q.dst.x >= fill.x - 0.5 and q.dst.y >= fill.y - 0.5 and q.dst.x + q.dst.w <= fill.x + fill.w + 0.5 and
            q.dst.y + q.dst.h <= fill.y + fill.h + 0.5 and q.dst.w > 50)
        {
            try t.expectEqual(@as(u8, 128), q.tint.a);
            faded += 1;
        },
        else => {},
    };
    try t.expect(faded >= 1);
    f.set.setOpacity(0, 1);
    try f.set.apply(&f.rig.screen);
    try t.expectEqual(@as(u8, 255), f.rig.screen.runtime.readNode(f.rig.id("Open")).?.paint.tint.a);
}

test "window: folding switches the template's fold state" {
    var f: Fixture = undefined;
    try f.init();
    defer f.rig.deinit();
    try t.expect(f.set.items[0].fold_states);
    const icon = f.rig.id("Open/Bar/CollapseSlot/Collapse/Icon");
    try t.expectEqual(@as(u32, 0), f.rig.screen.runtime.readNode(icon).?.p.sprite.?.region.?[0]);
    f.set.setCollapsed(0, true);
    try f.set.apply(&f.rig.screen);
    try t.expectEqual(@as(u32, 1), f.rig.screen.runtime.readNode(icon).?.p.sprite.?.region.?[0]);
    f.set.setCollapsed(0, false);
    try f.set.apply(&f.rig.screen);
    try t.expectEqual(@as(u32, 0), f.rig.screen.runtime.readNode(icon).?.p.sprite.?.region.?[0]);
}

// ── docking and tabs (no nodes: geometry and state only) ─────────────────────────────────────────

const Rect = ui.draw.Rect;

const dock_configs = [_]window.Config{
    .{ .name = "a", .title = "A", .min_w = 100, .min_h = 60, .state = .{ .rect = .{ .x = 300, .y = 100, .w = 200, .h = 150 } } },
    .{ .name = "b", .title = "B", .min_w = 100, .min_h = 60, .state = .{ .rect = .{ .x = 340, .y = 130, .w = 200, .h = 150 } } },
    .{ .name = "c", .title = "C", .min_w = 120, .min_h = 80, .state = .{ .rect = .{ .x = 380, .y = 160, .w = 220, .h = 150 } } },
    .{ .name = "d", .title = "D", .min_w = 100, .min_h = 60, .state = .{ .rect = .{ .x = 420, .y = 190, .w = 200, .h = 150 } } },
    .{ .name = "e", .title = "E", .min_w = 100, .min_h = 60, .state = .{ .rect = .{ .x = 460, .y = 220, .w = 200, .h = 150 } } },
};

/// The standard window sizes of the dev tools, with a 30 px strip kept at the top for the menu bar.
const sizes = [_][2]f32{ .{ 960, 640 }, .{ 1920, 1080 }, .{ 540, 1080 }, .{ 2560, 1440 } };

fn bounds(size: [2]f32) Rect {
    return .{ .x = 0, .y = 30, .w = size[0], .h = size[1] - 30 };
}

fn dockSet(buffer: *[5]window.Window, size: [2]f32) !window.Set {
    var set = try window.Set.init(buffer, &dock_configs);
    set.setBounds(bounds(size));
    return set;
}

/// Press on the title bar of window `i` and drag to the point, then let go.
fn dragTitle(set: *window.Set, i: usize, x: f32, y: f32) void {
    // Raised first, so no other window covers the title the press lands on.
    set.raise(i);
    const r = set.items[i].state.rect;
    _ = set.press(r.x + 20, r.y + 10);
    _ = set.move(x, y);
    _ = set.release();
}

fn expectInside(b: Rect, r: Rect) !void {
    try t.expect(r.x >= b.x - 0.01 and r.y >= b.y - 0.01);
    try t.expect(r.x + r.w <= b.x + b.w + 0.01 and r.y + r.h <= b.y + b.h + 0.01);
}

fn expectAllInside(set: *const window.Set) !void {
    for (set.items) |w| if (w.state.visible) try expectInside(set.bounds, w.state.rect);
}

test "window: a version 2 layout reads as all floating and a version 3 one keeps its docks, tabs and sizes" {
    var buffer: [5]window.Window = undefined;
    var set = try dockSet(&buffer, sizes[0]);
    // The dock fields of a version 2 file are not part of it and are ignored.
    try set.parse("{\"version\":2,\"windows\":[{\"name\":\"a\",\"x\":50,\"y\":60,\"dock\":\"left\",\"group\":1},{\"name\":\"b\",\"group\":1}]}");
    for (set.items) |w| {
        try t.expectEqual(window.Dock.float, w.state.dock);
        try t.expectEqual(@as(u8, 0), w.state.group);
    }
    try near(50, set.items[0].state.rect.x);

    // Build a layout: A on the left, B and C as tabs, D on the bottom, then keep E floating.
    dragTitle(&set, 0, 10, 300);
    dragTitle(&set, 1, set.items[2].state.rect.x + 20, set.items[2].state.rect.y + 10);
    dragTitle(&set, 3, 480, 630);
    try t.expectEqual(window.Dock.left, set.items[0].state.dock);
    try t.expectEqual(@as(usize, 2), set.tabCount(1));
    try t.expectEqual(window.Dock.bottom, set.items[3].state.dock);
    set.dock_size[0] = 250;
    set.layoutDocks();
    var bytes: [window.Set.writeBound(5)]u8 = undefined;
    var w: std.Io.Writer = .fixed(&bytes);
    try set.write(&w);
    try t.expect(w.buffered().len <= window.Set.max_file_bytes);

    var other_buffer: [5]window.Window = undefined;
    var other = try dockSet(&other_buffer, sizes[0]);
    try other.parse(w.buffered());
    for (set.items, other.items) |a, b| {
        try t.expectEqual(a.state.dock, b.state.dock);
        try t.expectEqual(a.state.group, b.state.group);
        try t.expectEqual(a.state.active, b.state.active);
        try t.expectEqual(a.state.slot, b.state.slot);
        try expectRect(a.state.rect, b.state.rect);
    }
    try near(250, other.dock_size[0]);
    try t.expectEqual(@as(usize, 2), other.tabCount(1));
}

test "window: dropping a window on another's title bar makes them tabs, and a press on a tab shows it" {
    var buffer: [5]window.Window = undefined;
    var set = try dockSet(&buffer, sizes[0]);
    const b = set.items[1].state.rect;
    dragTitle(&set, 0, b.x + 20, b.y + 10);
    try t.expectEqual(@as(usize, 2), set.tabCount(0));
    try t.expectEqual(@as(usize, 2), set.tabCount(1));
    try t.expect(set.items[0].state.active and !set.items[1].state.active);
    try expectRect(set.items[0].state.rect, set.items[1].state.rect);
    // Only the shown tab is open, so a press in the middle finds it and the other is not hit.
    try t.expect(set.open(0) and !set.open(1));
    try t.expectEqual(@as(usize, 0), set.at(b.x + b.w / 2, b.y + b.h / 2).?.window);
    // Tabs follow the list order: A at 0, B at 1.
    try t.expectEqual(@as(usize, 0), set.tabMember(0, 0));
    try t.expectEqual(@as(usize, 1), set.tabMember(0, 1));
    // A press on the second tab shows B; letting go without moving keeps the group.
    const tab = set.tabRect(0, 1);
    const hit = set.press(tab.x + 5, tab.y + 5).?;
    try t.expectEqual(window.Part.tab, hit.part);
    _ = set.release();
    try t.expect(set.items[1].state.active and !set.items[0].state.active);
    try t.expectEqual(@as(usize, 2), set.tabCount(1));
    // The shown tab is the one in front of the others.
    try t.expect(set.items[1].state.z > set.items[2].state.z or set.items[1].state.z != set.items[0].state.z);
}

test "window: dragging a tab out of its group leaves it floating and dissolves a group of one" {
    var buffer: [5]window.Window = undefined;
    var set = try dockSet(&buffer, sizes[0]);
    dragTitle(&set, 0, set.items[1].state.rect.x + 20, set.items[1].state.rect.y + 10);
    try t.expectEqual(@as(usize, 2), set.tabCount(0));
    const tab = set.tabRect(0, 0);
    _ = set.press(tab.x + 5, tab.y + 5);
    _ = set.move(tab.x + 5 + 120, tab.y + 5 + 200);
    try t.expect(set.dragging());
    _ = set.release();
    try t.expectEqual(@as(usize, 1), set.tabCount(0));
    try t.expectEqual(@as(usize, 1), set.tabCount(1));
    try t.expectEqual(@as(u8, 0), set.items[0].state.group);
    try t.expectEqual(@as(u8, 0), set.items[1].state.group);
    try t.expect(set.items[1].state.active and set.open(1));
    try t.expect(set.items[0].state.rect.y > set.items[1].state.rect.y);
}

test "window: a group of three keeps its shown tab when one tab leaves, and hiding a tab leaves the group" {
    var buffer: [5]window.Window = undefined;
    var set = try dockSet(&buffer, sizes[1]);
    const target = set.items[2].state.rect;
    dragTitle(&set, 0, target.x + 20, target.y + 10);
    dragTitle(&set, 1, target.x + 20, target.y + 10);
    try t.expectEqual(@as(usize, 3), set.tabCount(2));
    try t.expect(set.items[1].state.active);
    set.hide(1);
    try t.expectEqual(@as(usize, 2), set.tabCount(2));
    try t.expectEqual(@as(u8, 0), set.items[1].state.group);
    // Exactly one of the remaining two is shown.
    try t.expect(set.items[0].state.active != set.items[2].state.active);
    set.hide(0);
    try t.expectEqual(@as(u8, 0), set.items[2].state.group);
    try t.expect(set.items[2].state.active and set.open(2));
    // A hidden window shown again is a floating one.
    set.show(1);
    try t.expect(set.open(1) and set.tabCount(1) == 1);
}

test "window: dropping on the left, right or bottom edge snaps into a column that follows the canvas" {
    var buffer: [5]window.Window = undefined;
    var set = try dockSet(&buffer, sizes[0]);
    const b = set.bounds;
    dragTitle(&set, 0, 10, 300);
    try t.expectEqual(window.Dock.left, set.items[0].state.dock);
    try expectRect(.{ .x = b.x, .y = b.y, .w = 200, .h = b.h }, set.items[0].state.rect);
    // A second window on the same edge shares the height.
    dragTitle(&set, 1, 10, 300);
    try near(b.h / 2, set.items[0].state.rect.h);
    try near(b.h / 2, set.items[1].state.rect.h);
    try near(set.items[0].state.rect.y + set.items[0].state.rect.h, set.items[1].state.rect.y);
    // The right column and the bottom strip.
    dragTitle(&set, 2, b.w - 5, 300);
    try t.expectEqual(window.Dock.right, set.items[2].state.dock);
    try near(b.x + b.w, set.items[2].state.rect.x + set.items[2].state.rect.w);
    dragTitle(&set, 3, 480, b.y + b.h - 5);
    try t.expectEqual(window.Dock.bottom, set.items[3].state.dock);
    const strip = set.items[3].state.rect;
    try near(b.y + b.h, strip.y + strip.h);
    try near(set.items[0].state.rect.w, strip.x);
    try near(set.items[2].state.rect.x, strip.x + strip.w);
    // A canvas resize re-lays the columns out for the new height, no persisted pixel position involved.
    set.setBounds(bounds(sizes[1]));
    const nb = set.bounds;
    try near(nb.y + nb.h, set.items[2].state.rect.y + set.items[2].state.rect.h);
    try near(nb.x + nb.w, set.items[2].state.rect.x + set.items[2].state.rect.w);
    try near(nb.y + nb.h, set.items[3].state.rect.y + set.items[3].state.rect.h);
    try near(nb.h / 2, set.items[1].state.rect.h);
    try t.expect(set.customized and set.dirty);
}

test "window: the middle stays the game: a press between the docks hits nothing, one on a dock hits it" {
    var buffer: [5]window.Window = undefined;
    var set = try dockSet(&buffer, sizes[0]);
    dragTitle(&set, 0, 10, 300);
    dragTitle(&set, 1, set.bounds.w - 5, 300);
    dragTitle(&set, 2, 480, set.bounds.y + set.bounds.h - 5);
    // Move the floaters away so nothing but the docks is left.
    set.hide(3);
    set.hide(4);
    const mid_x = set.bounds.x + set.bounds.w / 2;
    const mid_y = set.bounds.y + 100;
    try t.expect(set.at(mid_x, mid_y) == null);
    try t.expect(set.press(mid_x, mid_y) == null);
    const left = set.items[0].state.rect;
    try t.expectEqual(@as(usize, 0), set.at(left.x + 40, left.y + 100).?.window);
    const right = set.items[1].state.rect;
    try t.expectEqual(@as(usize, 1), set.at(right.x + 40, right.y + 100).?.window);
    const bottom = set.items[2].state.rect;
    try t.expectEqual(@as(usize, 2), set.at(bottom.x + 40, bottom.y + 40).?.window);
    // A docked window resizes from its inner edge only.
    const hit = set.at(left.x + left.w - 2, left.y + 100).?;
    try t.expectEqual(window.Part.edge, hit.part);
    try t.expect(hit.edge.right and !hit.edge.left);
    try t.expect(set.at(left.x + 1, left.y + 100).?.part == .body);
}

test "window: dragging the inner edge of a docked window resizes the whole column, within the limits" {
    var buffer: [5]window.Window = undefined;
    var set = try dockSet(&buffer, sizes[0]);
    dragTitle(&set, 0, 10, 300);
    dragTitle(&set, 1, 10, 300);
    const r = set.items[0].state.rect;
    _ = set.press(r.x + r.w - 2, r.y + 100);
    _ = set.move(r.x + r.w + 98, r.y + 100);
    _ = set.release();
    try near(set.items[0].state.rect.w + 0, set.items[1].state.rect.w);
    try near(300, set.items[0].state.rect.w);
    // Far past the bounds: the column stops at half the width; far inwards: at the largest minimum.
    _ = set.press(set.items[0].state.rect.w - 2, 200);
    _ = set.move(5000, 200);
    _ = set.release();
    try near(set.bounds.w / 2, set.items[0].state.rect.w);
    _ = set.press(set.items[0].state.rect.w - 2, 200);
    _ = set.move(-5000, 200);
    _ = set.release();
    try near(100, set.items[0].state.rect.w);
    try expectAllInside(&set);
}

test "window: dragging a docked window out restores the size it had before it was snapped" {
    var buffer: [5]window.Window = undefined;
    var set = try dockSet(&buffer, sizes[0]);
    const before = set.items[0].state.rect;
    dragTitle(&set, 0, 10, 300);
    try t.expectEqual(window.Dock.left, set.items[0].state.dock);
    set.dock_size[0] = 400;
    set.layoutDocks();
    dragTitle(&set, 0, 500, 200);
    try t.expectEqual(window.Dock.float, set.items[0].state.dock);
    try near(before.w, set.items[0].state.rect.w);
    try near(before.h, set.items[0].state.rect.h);
    try expectInside(set.bounds, set.items[0].state.rect);
    // Dragging a docked window and letting go in the middle undocks it too.
    dragTitle(&set, 1, 10, 300);
    dragTitle(&set, 1, 600, 300);
    try t.expectEqual(window.Dock.float, set.items[1].state.dock);
}

test "window: every window stays inside the bounds at the four standard sizes, docked, tabbed and floating" {
    for (sizes) |size| {
        var buffer: [5]window.Window = undefined;
        var set = try dockSet(&buffer, size);
        const b = set.bounds;
        // A big column on each side, a bottom strip, and two tabs.
        set.dock_size = .{ 5000, 5000, 5000 };
        dragTitle(&set, 0, 5, 300);
        dragTitle(&set, 1, b.w - 5, 300);
        dragTitle(&set, 2, b.w / 2, b.y + b.h - 5);
        dragTitle(&set, 3, set.items[4].state.rect.x + 20, set.items[4].state.rect.y + 10);
        try expectAllInside(&set);
        const left = set.items[0].state.rect;
        const right = set.items[1].state.rect;
        const bottom = set.items[2].state.rect;
        // The game keeps a gap between the columns, the left column takes at most half the width.
        try t.expect(left.w <= b.w / 2 + 0.01);
        try t.expect(right.x - (left.x + left.w) >= @min(160, b.w * 0.25) - 0.01);
        try t.expect(bottom.h <= b.h * 0.6 + 0.01);
        try t.expect(bottom.x >= left.x + left.w - 0.01 and bottom.x + bottom.w <= right.x + 0.01);
        // Shrinking and growing the canvas keeps everything inside.
        for (sizes) |other| {
            set.setBounds(bounds(other));
            try expectAllInside(&set);
            for (set.items) |w| {
                try t.expect(w.state.rect.w >= w.min_w - 0.01 or w.state.rect.w >= set.bounds.w - 0.01);
                try t.expect(w.state.rect.h >= w.min_h - 0.01 or w.state.rect.h >= set.bounds.h - 0.01);
            }
        }
    }
}

test "window: a tab group is at least wide enough for its tabs, and its windows share one rectangle" {
    var buffer: [5]window.Window = undefined;
    var set = try dockSet(&buffer, sizes[0]);
    const target = set.items[0].state.rect;
    for ([_]usize{ 1, 2, 3, 4 }) |i| dragTitle(&set, i, target.x + 20, target.y + 10);
    try t.expectEqual(@as(usize, 5), set.tabCount(0));
    for (set.items) |w| {
        try t.expect(w.state.rect.w >= 56 + 40 * 5 - 0.01);
        try t.expect(w.state.rect.h >= 80 - 0.01);
        try expectRect(set.items[0].state.rect, w.state.rect);
    }
    // Resizing the shown tab's window resizes the others.
    const r = set.items[4].state.rect;
    _ = set.press(r.x + r.w - 1, r.y + r.h - 1);
    _ = set.move(r.x + r.w + 50, r.y + r.h + 40);
    _ = set.release();
    for (set.items) |w| try expectRect(set.items[4].state.rect, w.state.rect);
    // Every tab fits in the title bar left of the buttons.
    const last = set.tabRect(4, 4);
    try t.expect(last.x + last.w <= r.x + set.items[4].state.rect.w + set.items[4].skin.collapse.x);
    // A folded group folds as one.
    set.setCollapsed(2, true);
    for (set.items) |w| try t.expect(w.state.collapsed);
}

test "window: a damaged version 3 layout is repaired: lone groups dissolve, one tab shows, hidden windows leave their group" {
    var buffer: [5]window.Window = undefined;
    var set = try dockSet(&buffer, sizes[0]);
    const text =
        \\{"version":3,"dock_sizes":[-5,1e9,50],"windows":[
        \\ {"name":"a","group":1,"active":true},
        \\ {"name":"b","group":2,"active":true},
        \\ {"name":"c","group":2,"active":true,"x":10,"y":50},
        \\ {"name":"d","group":3,"visible":false},
        \\ {"name":"e","group":3,"active":false,"dock":"sideways","slot":999}
        \\]}
    ;
    try set.parse(text);
    // Group 1 had one window; group 2 has exactly one shown tab; group 3 had a hidden member, so e is alone.
    try near(0, set.dock_size[0]);
    try t.expect(set.dock_size[1] <= set.bounds.w / 2 + 0.01);
    try t.expectEqual(@as(u8, 0), set.items[0].state.group);
    try t.expectEqual(@as(u8, 2), set.items[1].state.group);
    try t.expect(set.items[1].state.active != set.items[2].state.active);
    try expectRect(set.items[1].state.rect, set.items[2].state.rect);
    try t.expectEqual(@as(u8, 0), set.items[3].state.group);
    try t.expectEqual(@as(u8, 0), set.items[4].state.group);
    try t.expect(set.items[4].state.active);
    try t.expectEqual(window.Dock.float, set.items[4].state.dock);
    try expectAllInside(&set);
    // A group with no shown tab shows its first window.
    var other_buffer: [5]window.Window = undefined;
    var other = try dockSet(&other_buffer, sizes[0]);
    try other.parse("{\"version\":3,\"windows\":[{\"name\":\"a\",\"group\":4,\"active\":false},{\"name\":\"b\",\"group\":4,\"active\":false}]}");
    try t.expect(other.items[0].state.active and !other.items[1].state.active);
    try t.expectEqual(@as(usize, 2), other.tabCount(0));
}

test "window: more docked windows than fit on an edge stay inside the bounds" {
    var buffer: [5]window.Window = undefined;
    var set = try dockSet(&buffer, sizes[0]);
    const text =
        \\{"version":3,"windows":[
        \\ {"name":"a","dock":"left","slot":0},{"name":"b","dock":"left","slot":1},{"name":"c","dock":"left","slot":2},
        \\ {"name":"d","dock":"left","slot":3},{"name":"e","dock":"left","slot":4}
        \\]}
    ;
    try set.parse(text);
    try expectAllInside(&set);
    // The windows keep their minimum height (they overlap their neighbours rather than shrink below it).
    for (set.items) |w| try t.expect(w.state.rect.h >= w.min_h - 0.01);
    // A tiny canvas does not break it either.
    set.setBounds(.{ .x = 0, .y = 30, .w = 120, .h = 90 });
    for (set.items) |w| try t.expect(std.math.isFinite(w.state.rect.x) and std.math.isFinite(w.state.rect.w));
}

test "window: the drop preview shows the target while dragging and goes away on release or cancel" {
    var buffer: [5]window.Window = undefined;
    var set = try dockSet(&buffer, sizes[0]);
    try t.expect(set.dropPreview() == null);
    const r = set.items[0].state.rect;
    _ = set.press(r.x + 20, r.y + 10);
    _ = set.move(300, 400);
    try t.expect(set.dropPreview() == null);
    _ = set.move(8, 300);
    const edge = set.dropPreview().?;
    try near(0, edge.x);
    try near(set.bounds.h, edge.h);
    const b = set.items[1].state.rect;
    _ = set.move(b.x + 20, b.y + 10);
    const tab = set.dropPreview().?;
    try near(b.w, tab.w);
    try near(set.items[1].skin.bar_height, tab.h);
    set.cancel();
    try t.expect(set.dropPreview() == null);
    // Cancelled: nothing was docked or grouped.
    try t.expectEqual(window.Dock.float, set.items[0].state.dock);
    try t.expectEqual(@as(usize, 1), set.tabCount(0));
}

test "window: nodes show one tab frame, and the tab strip of a group sits in its title bar" {
    var f: Fixture = undefined;
    try f.init();
    defer f.rig.deinit();
    // The Open and Hidden frames of the fixture become tabs of one window.
    f.set.show(1);
    const target = f.set.items[0].state.rect;
    _ = f.set.press(f.set.items[1].state.rect.x + 20, f.set.items[1].state.rect.y + 10);
    _ = f.set.move(target.x + 20, target.y + 10);
    _ = f.set.release();
    try f.set.apply(&f.rig.screen);
    try t.expectEqual(@as(usize, 2), f.set.tabCount(0));
    const shown = f.set.items[1].state.active;
    try t.expect(shown and !f.set.items[0].state.active);
    try t.expect((try f.rig.screen.read(f.set.items[1].binding.?.frame)).visible);
    try t.expect(!(try f.rig.screen.read(f.set.items[0].binding.?.frame)).visible);
    try expectRect(f.set.items[1].state.rect, try f.frameRect(1));
    const tab = f.set.tabRect(1, 1);
    try t.expect(tab.y >= f.set.items[1].state.rect.y and tab.y + tab.h <= f.set.items[1].state.rect.y + f.set.items[1].skin.bar_height);
}

test "window: two wide columns on a narrow canvas shrink below their minimum rather than squeeze the game" {
    const wide = [_]window.Config{
        .{ .name = "l", .title = "L", .min_w = 255, .min_h = 100, .state = .{ .rect = .{ .x = 20, .y = 60, .w = 300, .h = 300 } } },
        .{ .name = "r", .title = "R", .min_w = 255, .min_h = 100, .state = .{ .rect = .{ .x = 100, .y = 80, .w = 300, .h = 300 } } },
    };
    var buffer: [2]window.Window = undefined;
    var set = try window.Set.init(&buffer, &wide);
    set.setBounds(bounds(sizes[2]));
    const b = set.bounds;
    dragTitle(&set, 0, 5, 300);
    dragTitle(&set, 1, b.w - 5, 300);
    try t.expectEqual(window.Dock.left, set.items[0].state.dock);
    try t.expectEqual(window.Dock.right, set.items[1].state.dock);
    const left = set.items[0].state.rect;
    const right = set.items[1].state.rect;
    try t.expect(right.x - (left.x + left.w) >= 135 - 0.01);
    try expectAllInside(&set);
    // On a wider canvas they take their minimum again.
    set.setBounds(bounds(sizes[1]));
    try t.expect(set.items[0].state.rect.w >= 255 - 0.01 and set.items[1].state.rect.w >= 255 - 0.01);
    // A fold of a docked window keeps it on its edge.
    set.setCollapsed(0, true);
    try near(set.items[0].state.rect.x, 0);
    try t.expectEqual(window.Dock.left, set.items[0].state.dock);
}

test "window: a tab dragged out is the window on top, so a press in the overlap hits it" {
    var buffer: [5]window.Window = undefined;
    var set = try dockSet(&buffer, sizes[0]);
    const target = set.items[1].state.rect;
    dragTitle(&set, 0, target.x + 20, target.y + 10);
    try t.expectEqual(@as(usize, 2), set.tabCount(0));
    // Drag the shown tab (A) out by a few pixels more than the slop: it still overlaps B, now alone and shown.
    const tab = set.tabRect(0, 0);
    _ = set.press(tab.x + 5, tab.y + 5);
    _ = set.move(tab.x + 5 + 20, tab.y + 5 + 30);
    _ = set.release();
    try t.expectEqual(@as(usize, 1), set.tabCount(0));
    try t.expect(set.items[0].state.z != set.items[1].state.z);
    try t.expect(set.items[0].state.z > set.items[1].state.z);
    const r = set.items[0].state.rect;
    try t.expectEqual(@as(usize, 0), set.at(r.x + r.w / 2, r.y + r.h / 2).?.window);
    // A point of B outside A's new rectangle is B's.
    try t.expectEqual(@as(usize, 1), set.at(target.x + 2, target.y + 2).?.window);
}

test "window: a cancelled drag puts a tab, a docked window and the dock size back" {
    var buffer: [5]window.Window = undefined;
    var set = try dockSet(&buffer, sizes[0]);
    dragTitle(&set, 0, 10, 300);
    dragTitle(&set, 1, set.items[2].state.rect.x + 20, set.items[2].state.rect.y + 10);
    const docked = set.items[0].state;
    const tabbed = set.items[1].state;
    const size = set.dock_size;
    // A docked window dragged off its edge and cancelled (a touch cancel) is back on it.
    set.raise(0);
    _ = set.press(docked.rect.x + 20, docked.rect.y + 10);
    _ = set.move(500, 400);
    try t.expectEqual(window.Dock.float, set.items[0].state.dock);
    set.cancel();
    try t.expectEqual(window.Dock.left, set.items[0].state.dock);
    try expectRect(docked.rect, set.items[0].state.rect);
    try t.expectEqual(docked.slot, set.items[0].state.slot);
    try t.expectEqual(size, set.dock_size);
    try t.expect(!set.dragging());
    // A tab dragged out and cancelled is a tab again, shown, in the same group.
    const tab = set.tabRect(1, 1);
    _ = set.press(tab.x + 5, tab.y + 5);
    _ = set.move(tab.x + 200, tab.y + 200);
    try t.expectEqual(@as(usize, 1), set.tabCount(1));
    set.cancel();
    try t.expectEqual(@as(usize, 2), set.tabCount(1));
    try t.expectEqual(tabbed.group, set.items[1].state.group);
    try expectRect(tabbed.rect, set.items[1].state.rect);
    try t.expect(set.items[1].state.active != set.items[2].state.active);
    // The shell closing mid-drag (suppressing the window, as F1 does) restores it too.
    const r = set.items[0].state.rect;
    _ = set.press(r.x + 20, r.y + 10);
    _ = set.move(500, 400);
    set.setSuppressed(0, true);
    try t.expectEqual(window.Dock.left, set.items[0].state.dock);
    try t.expect(!set.dragging());
    // Hiding a tab mid-drag leaves a sound group.
    set.setSuppressed(0, false);
    const t2 = set.tabRect(1, 0);
    _ = set.press(t2.x + 5, t2.y + 5);
    _ = set.move(t2.x + 200, t2.y + 200);
    set.hide(1);
    try t.expectEqual(@as(u8, 0), set.items[1].state.group);
    try t.expectEqual(@as(u8, 0), set.items[2].state.group);
    // The drag ended with the hide: a cancel that follows changes nothing.
    set.cancel();
    try t.expectEqual(@as(u8, 0), set.items[1].state.group);
    try t.expectEqual(@as(u8, 0), set.items[2].state.group);
    try t.expect(!set.items[1].state.visible and set.items[2].state.active);
}

test "window: a cancel after a layout reset, a canvas resize or a window shown mid-drag only puts back the dragged window" {
    var buffer: [5]window.Window = undefined;
    var set = try dockSet(&buffer, sizes[0]);
    dragTitle(&set, 0, 10, 300);
    // A reset ends the drag and keeps the reset.
    set.raise(0);
    var r = set.items[0].state.rect;
    _ = set.press(r.x + 20, r.y + 10);
    _ = set.move(500, 400);
    set.resetLayout(null);
    set.cancel();
    try t.expectEqual(window.Dock.float, set.items[0].state.dock);
    try expectRect(.{ .x = 300, .y = 100, .w = 200, .h = 150 }, set.items[0].state.rect);

    // A canvas resize during the drag: the cancel puts the window back and fits it to the new canvas.
    dragTitle(&set, 0, 10, 300);
    r = set.items[0].state.rect;
    set.raise(0);
    _ = set.press(r.x + 20, r.y + 10);
    _ = set.move(500, 400);
    set.setBounds(bounds(sizes[2]));
    set.cancel();
    try t.expectEqual(window.Dock.left, set.items[0].state.dock);
    try near(set.bounds.h, set.items[0].state.rect.h);
    try expectAllInside(&set);

    // A window shown during the drag stays shown and where it is.
    set.hide(4);
    set.raise(0);
    r = set.items[0].state.rect;
    _ = set.press(r.x + 20, r.y + 10);
    _ = set.move(300, 300);
    set.show(4);
    const shown = set.items[4].state.rect;
    set.cancel();
    try t.expectEqual(window.Dock.left, set.items[0].state.dock);
    try t.expect(set.open(4));
    try expectRect(shown, set.items[4].state.rect);

    // The same for a tab: the group is whole again inside the new canvas.
    var other_buffer: [5]window.Window = undefined;
    var tabs = try dockSet(&other_buffer, sizes[1]);
    dragTitle(&tabs, 0, tabs.items[1].state.rect.x + 20, tabs.items[1].state.rect.y + 10);
    const tab = tabs.tabRect(1, 0);
    _ = tabs.press(tab.x + 5, tab.y + 5);
    _ = tabs.move(tab.x + 300, tab.y + 300);
    tabs.setBounds(bounds(sizes[0]));
    tabs.cancel();
    try t.expectEqual(@as(usize, 2), tabs.tabCount(0));
    try expectRect(tabs.items[0].state.rect, tabs.items[1].state.rect);
    try expectAllInside(&tabs);
}

test "window: a layout file larger than max_file_bytes is not a layout" {
    var buffer: [5]window.Window = undefined;
    var set = try dockSet(&buffer, sizes[0]);
    var bytes: [window.Set.max_file_bytes + 1]u8 = undefined;
    @memset(&bytes, ' ');
    const head = "{\"version\":3,\"windows\":[]}";
    @memcpy(bytes[0..head.len], head);
    try t.expectError(error.NotALayout, set.parse(&bytes));
    try set.parse(bytes[0..window.Set.max_file_bytes]);
}

test "window: the stored dock size is what the canvas can show" {
    var buffer: [5]window.Window = undefined;
    var set = try dockSet(&buffer, sizes[0]);
    set.items[0].state.rect.w = 100_000;
    dragTitle(&set, 0, 10, 300);
    try t.expect(set.dock_size[0] <= set.bounds.w / 2 + 0.01);
    const r = set.items[0].state.rect;
    _ = set.press(r.x + r.w - 2, r.y + 100);
    _ = set.move(r.x + 50_000, r.y + 100);
    _ = set.release();
    try t.expect(set.dock_size[0] <= set.bounds.w / 2 + 0.01);
    try t.expect(set.dock_size[0] >= 100);
    // The preview of an edge with a column is as wide as the column would be.
    set.raise(1);
    _ = set.press(set.items[1].state.rect.x + 20, set.items[1].state.rect.y + 10);
    _ = set.move(8, 300);
    const preview = set.dropPreview().?;
    try t.expect(preview.w <= set.bounds.w / 2 + 0.01);
    set.cancel();
    // A file with absurd sizes is clamped when read.
    try set.parse("{\"version\":3,\"dock_sizes\":[99999,99999,99999],\"windows\":[]}");
    try t.expect(set.dock_size[0] <= set.bounds.w / 2 + 0.01 and set.dock_size[2] <= set.bounds.h * 0.6 + 0.01);
}
