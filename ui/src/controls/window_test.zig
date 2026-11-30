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
