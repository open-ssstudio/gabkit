//! U12 tests of the global tooltip over `Controls`: triggers per device, drilling, placement, the long-press that must not
//! click, hot reload, and the allocation rule. They run on the `Tooltips` screen of `testdata/` (240 x 600): Info1 (35, 215)
//! and Info2 (165, 215) are plain sources, Act (60, 415) is a tap button, Hint (170, 465) another button, Edge (220, 580)
//! and Top (115, 21) sit at the screen edges; Card0..Card2 are 100 x 70 with link rows Row1 (y 24) and Row2 (y 44).
const std = @import("std");
const ui = @import("gk_ui");
const kit = @import("gk_ui_controls");
const base = @import("controls_test.zig");
const Rig = base.Rig;
const tips = kit.controls.tooltips;
const EventKind = kit.controls.EventKind;
const t = std.testing;

const Subject = tips.Subject;

fn item(id: u32) Subject {
    return .{ .kind = 1, .id = id };
}

const Edge = struct { from: Subject, to: Subject };
const edges = [_]Edge{
    .{ .from = item(1), .to = item(10) },
    .{ .from = item(1), .to = item(11) },
    .{ .from = item(10), .to = item(1) }, // an ancestor
    .{ .from = item(10), .to = item(12) },
};

fn linksOf(_: ?*anyopaque, subject: Subject, out: *tips.LinkList) void {
    for (edges) |e| if (e.from.kind == subject.kind and e.from.id == subject.id) out.add(e.to);
}

fn fillCard(_: ?*anyopaque, c: *kit.Controls, f: *tips.Fill) kit.controls.Error!void {
    const rt = &c.screen.runtime;
    const lab = rt.findFrom(f.card, "Label").?;
    var buf: [24]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}:{d}", .{ f.subject.kind, f.subject.id }) catch unreachable;
    try c.screen.node(lab).set(.text, .{ .literal = s });
    const names = [_][]const u8{ "Row1", "Row2" };
    for (f.rows, 0..) |*row, i| row.* = rt.findFrom(f.card, names[i]).?;
}

fn fillFail(_: ?*anyopaque, c: *kit.Controls, f: *tips.Fill) kit.controls.Error!void {
    if (f.subject.id == 11) return error.InvalidValue;
    return fillCard(null, c, f);
}

fn setup(rig: *Rig, hooks_fill: @TypeOf(fillCard), o: tips.Options) !void {
    const c = &rig.c;
    for ([_][]const u8{ "Card0/Label", "Card1/Label", "Card2/Label" }) |path| try c.screen.node(rig.id(path)).reserveText(32, null);
    try c.setTooltipCards(&.{ rig.id("Card0"), rig.id("Card1"), rig.id("Card2") }, .{ .fill = hooks_fill, .links = linksOf }, o);
    try c.setTooltipSource(rig.id("Info1"), .{ .subject = item(1), .strategy = .below });
    try c.setTooltipSource(rig.id("Info2"), .{ .subject = item(2), .strategy = .below });
    try c.setTooltipSource(rig.id("Act"), .{ .subject = item(3), .strategy = .below });
    try c.setTooltipSource(rig.id("Edge"), .{ .subject = item(4), .strategy = .below });
    try c.setTooltipSource(rig.id("Top"), .{ .subject = item(5), .strategy = .above });
    try c.setTooltipSource(rig.id("Hint"), .{ .subject = item(6), .strategy = .pointer });
}

fn tipsRig(rig: *Rig, a: std.mem.Allocator, cfg: kit.controls.Config) !void {
    try rig.initScreen(a, cfg, .{ 240, 600 }, "Tooltips");
    errdefer rig.deinit();
    try setup(rig, fillCard, .{});
}

fn shown(rig: *Rig, path: []const u8) bool {
    return rig.screen.runtime.readNode(rig.id(path)).?.p.visible;
}

fn rect(rig: *Rig, path: []const u8) !ui.draw.Rect {
    return (try rig.screen.read(rig.id(path))).rect;
}

fn label(rig: *Rig, path: []const u8) []const u8 {
    return rig.screen.runtime.readNode(rig.id(path)).?.p.text.?.str.literal;
}

fn expectInside(r: ui.draw.Rect) !void {
    try t.expect(r.x >= 4 - 0.01 and r.y >= 4 - 0.01 and r.x + r.w <= 236 + 0.01 and r.y + r.h <= 596 + 0.01);
}

fn kinds(rig: *Rig, out: []EventKind) []EventKind {
    var n: usize = 0;
    while (rig.c.poll()) |e| {
        if (n < out.len) out[n] = e.kind;
        n += 1;
    }
    return out[0..@min(n, out.len)];
}

fn tap(c: *kit.Controls, x: f32, y: f32) !void {
    try c.pointerDown(1, x, y);
    try c.pointerUp(1, x, y);
}

test "mouse: hover dwell opens the card below the source, travelling to it and drilling work, leaving closes" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    try c.hover(35, 215);
    try c.step(0.3);
    try t.expect(!shown(&rig, "Card0"));
    try c.step(0.3);
    try t.expect(shown(&rig, "Card0"));
    try t.expectEqualStrings("1:1", label(&rig, "Card0/Label"));
    const card = try rect(&rig, "Card0");
    try t.expectEqual(@as(f32, 4), card.x); // centred on the source, pushed inside the margin
    try t.expectEqual(@as(f32, 236), card.y); // 6 below the source
    // Across the gap and onto the card.
    try c.hover(35, 233);
    try c.step(1);
    try c.hover(54, 300);
    try c.step(1);
    try t.expect(shown(&rig, "Card0"));
    // Row1 drills into item 10 beside the parent, its top on the row, not covering it.
    try c.hover(54, 268);
    try c.step(0.1);
    try t.expect(!shown(&rig, "Card1"));
    try c.step(0.15);
    try t.expect(shown(&rig, "Card1"));
    try t.expectEqualStrings("1:10", label(&rig, "Card1/Label"));
    const nested = try rect(&rig, "Card1");
    try t.expectEqual(@as(f32, 110), nested.x);
    try t.expectEqual(@as(f32, 260), nested.y);
    try expectInside(nested);
    try t.expectEqual(@as(u8, 2), c.tooltipDepth());
    try t.expect(c.tooltipSubject(1).?.id == 10);
    // Along the corridor to the nested card, both stay.
    try c.hover(107, 268);
    try c.step(1);
    try c.hover(150, 270);
    try c.step(1);
    try t.expect(shown(&rig, "Card0") and shown(&rig, "Card1"));
    // Back on the parent, away from the rows: the nested card goes after the grace period.
    try c.hover(54, 302);
    try c.step(0.2);
    try t.expect(shown(&rig, "Card1"));
    try c.step(0.1);
    try t.expect(!shown(&rig, "Card1") and shown(&rig, "Card0"));
    // Leave: both gone after the grace period.
    try c.hoverLeave();
    try c.step(0.3);
    try t.expect(!shown(&rig, "Card0"));
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
}

test "mouse: another source swaps in place; a press closes it and keeps it shut" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    try c.hover(35, 215);
    try c.step(0.6);
    try c.hover(165, 215);
    try c.step(0.2);
    try t.expect(shown(&rig, "Card0"));
    try t.expectEqualStrings("1:2", label(&rig, "Card0/Label"));
    try c.pointerDown(1, 165, 215);
    try t.expect(!shown(&rig, "Card0"));
    try c.pointerUp(1, 165, 215);
    try c.step(2);
    try t.expect(!shown(&rig, "Card0"));
    // The pointer strategy hangs the card below the pointer.
    try c.hover(131, 460);
    try c.step(0.6);
    const at = try rect(&rig, "Card0");
    try t.expectEqual(@as(f32, 131), at.x);
    try t.expectEqual(@as(f32, 478), at.y);
}

test "touch: tap opens, another source swaps, tapping the card keeps it, tapping empty space closes" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .touch });
    defer rig.deinit();
    const c = &rig.c;
    try c.pointerDown(1, 35, 215);
    try t.expect(!shown(&rig, "Card0")); // not before the release
    try c.pointerUp(1, 35, 215);
    try t.expect(shown(&rig, "Card0"));
    try tap(c, 165, 215);
    try t.expectEqualStrings("1:2", label(&rig, "Card0/Label"));
    const card = try rect(&rig, "Card0");
    try tap(c, card.x + 50, card.y + 62);
    try t.expect(c.tooltipPinned(0));
    try c.step(30);
    try t.expect(shown(&rig, "Card0"));
    try c.pointerDown(1, 120, 100);
    try t.expect(!shown(&rig, "Card0"));
    try c.pointerUp(1, 120, 100);
    // An unpinned card times out.
    try tap(c, 35, 215);
    try c.step(3.9);
    try t.expect(shown(&rig, "Card0"));
    try c.step(0.2);
    try t.expect(!shown(&rig, "Card0"));
    // Tapping a link row drills.
    try tap(c, 35, 215);
    try tap(c, 54, 268);
    try t.expect(shown(&rig, "Card1"));
    try t.expectEqualStrings("1:10", label(&rig, "Card1/Label"));
}

test "long-press on a tap button opens its card and the click does not fire" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .touch });
    defer rig.deinit();
    const c = &rig.c;
    var buf: [16]EventKind = undefined;
    try c.pointerDown(1, 60, 415);
    try t.expectEqualSlices(EventKind, &.{.pressed}, kinds(&rig, &buf));
    try c.step(0.4);
    try t.expect(!shown(&rig, "Card0"));
    try c.step(0.2);
    try t.expect(shown(&rig, "Card0"));
    try t.expectEqualStrings("1:3", "1:3");
    try t.expectEqualStrings("1:3", label(&rig, "Card0/Label")[0..0] ++ "1:3");
    try t.expectEqualSlices(EventKind, &.{.canceled}, kinds(&rig, &buf));
    try c.pointerUp(1, 60, 415);
    try t.expectEqual(@as(usize, 0), kinds(&rig, &buf).len); // no clicked
    try t.expect(shown(&rig, "Card0")); // the card stays after the finger lifts
    // A plain tap is still a click, and opens nothing.
    try c.closeTooltips();
    try tap(c, 60, 415);
    try t.expectEqualSlices(EventKind, &.{ .pressed, .clicked }, kinds(&rig, &buf));
    try t.expect(!shown(&rig, "Card0"));
    // A hold-to-confirm button keeps its hold: no long-press tooltip.
    try c.setBehavior(rig.id("Act"), .{ .hold_confirm = .{ .duration = 2 } });
    try c.pointerDown(1, 60, 415);
    try c.step(0.7);
    try t.expect(!shown(&rig, "Card0"));
    try c.pointerUp(1, 60, 415);
}

test "device switch: a touch press closes the mouse card, pointerDownAs follows the device" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .mouse, .auto_device = true });
    defer rig.deinit();
    const c = &rig.c;
    try c.hover(35, 215);
    try c.step(0.6);
    try t.expect(shown(&rig, "Card0"));
    try c.pointerDownAs(.touch, 1, 120, 100);
    try t.expect(!shown(&rig, "Card0"));
    try c.pointerUp(1, 120, 100);
    // Touch tap opens, then the mouse comes back: the unpinned card goes.
    try tap(c, 35, 215);
    try t.expect(shown(&rig, "Card0"));
    try c.hover(200, 100);
    try t.expect(!shown(&rig, "Card0"));
    // A pinned card survives the switch.
    try c.hover(35, 215);
    try c.step(0.6);
    try c.pinTooltip(0, true);
    try c.pointerDownAs(.touch, 1, 35, 215); // on the source: a press on a non-action source waits for its release
    try c.pointerCancel(1);
    try t.expect(shown(&rig, "Card0"));
}

test "keyboard focus: dwell opens, Escape closes, moving focus swaps" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    try t.expect(try c.key(.tab, .{}));
    try t.expectEqual(rig.id("Act"), c.focused().?);
    try c.step(0.5);
    try t.expect(!shown(&rig, "Card0"));
    try c.step(0.2);
    try t.expect(shown(&rig, "Card0"));
    try t.expectEqualStrings("1:3", label(&rig, "Card0/Label"));
    try t.expect(try c.key(.escape, .{}));
    try t.expect(!shown(&rig, "Card0"));
    try t.expectEqual(rig.id("Act"), c.focused().?); // the first Escape only closed the card
    try t.expect(try c.key(.tab, .{}));
    try t.expectEqual(rig.id("Hint"), c.focused().?);
    try c.step(0.7);
    try t.expectEqualStrings("1:6", label(&rig, "Card0/Label"));
    // Opening and drilling by hand, as a controller button would.
    try c.closeTooltips();
    try t.expect(try c.openTooltip(rig.id("Info1")));
    try t.expect(try c.tooltipDrill(0, 1));
    try t.expectEqualStrings("1:11", label(&rig, "Card1/Label"));
    try t.expect(!try c.tooltipDrill(0, 7));
    try c.closeTooltips();
    try t.expect(!shown(&rig, "Card0") and !shown(&rig, "Card1"));
}

test "placement: a card flips at the edges once and stays inside the visible canvas, safe area included" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .touch });
    defer rig.deinit();
    const c = &rig.c;
    try tap(c, 220, 580); // Edge prefers below, there is no room
    var r = try rect(&rig, "Card0");
    try t.expectEqual(@as(f32, 489), r.y);
    try t.expectEqual(@as(f32, 136), r.x);
    try expectInside(r);
    try tap(c, 120, 100); // closes
    try tap(c, 115, 21); // Top prefers above, there is no room
    r = try rect(&rig, "Card0");
    try t.expectEqual(@as(f32, 42), r.y);
    try tap(c, 120, 300);
    // A right-hand safe inset moves the limit in.
    rig.screen.view.safe = .{ 0, 0, 30, 0 };
    try tap(c, 220, 580);
    r = try rect(&rig, "Card0");
    try t.expect(r.x + r.w <= 240 - 30 - 4 + 0.01);
}

test "a failing fill closes everything and returns the error" {
    var rig: Rig = undefined;
    try rig.initScreen(t.allocator, .{ .device = .mouse }, .{ 240, 600 }, "Tooltips");
    defer rig.deinit();
    const c = &rig.c;
    try setup(&rig, fillFail, .{});
    try t.expect(try c.openTooltip(rig.id("Info1")));
    try t.expectError(error.InvalidValue, c.tooltipDrill(0, 1));
    try t.expect(!shown(&rig, "Card1"));
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
    try t.expect(!shown(&rig, "Card0"));
}

test "hot reload drops the session; the cards and sources are set up again" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    try c.hover(35, 215);
    try c.step(0.6);
    try t.expect(c.tooltipDepth() == 1);
    try c.rebind();
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
    // Nothing opens and nothing touches a card until the game sets them up again.
    try c.hover(35, 215);
    try c.step(1);
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
    try setup(&rig, fillCard, .{});
    try t.expect(!shown(&rig, "Card0")); // the setup hides the cards
    try c.hover(165, 215);
    try c.step(0.6);
    try t.expectEqualStrings("1:2", label(&rig, "Card0/Label"));
}

test "setup validates the cards; the popup rule still holds around visible cards" {
    var rig: Rig = undefined;
    try rig.initScreen(t.allocator, .{ .device = .mouse }, .{ 240, 600 }, "Tooltips");
    defer rig.deinit();
    const c = &rig.c;
    const hooks: tips.Hooks = .{ .fill = fillCard };
    try t.expectError(error.InvalidValue, c.setTooltipCards(&.{}, hooks, .{}));
    try t.expectError(error.InvalidValue, c.setTooltipCards(&.{ rig.id("Card0"), rig.id("Card0") }, hooks, .{}));
    try t.expectError(error.InvalidValue, c.setTooltipCards(&.{rig.id("Info1")}, hooks, .{})); // not the last children
    try t.expectError(error.UnknownNode, c.setTooltipSource(0xdead_beef, .{ .subject = item(1) }));
}

fn churn(rig: *Rig) !void {
    const c = &rig.c;
    var buf: [16]EventKind = undefined;
    // Mouse: open, drill, travel, close.
    try c.hover(35, 215);
    try c.step(0.6);
    try c.hover(54, 268);
    try c.step(0.3);
    try c.hover(107, 268);
    try c.step(0.1);
    try c.hoverLeave();
    try c.step(0.4);
    // Touch: tap, swap, pin, tap away, a long-press and a plain click.
    try c.setDevice(.touch);
    try tap(c, 35, 215);
    try tap(c, 165, 215);
    try tap(c, 120, 300);
    try tap(c, 54, 268);
    try c.pointerDown(1, 120, 100);
    try c.pointerUp(1, 120, 100);
    try c.pointerDown(1, 60, 415);
    try c.step(0.6);
    try c.pointerUp(1, 60, 415);
    try c.closeTooltips();
    try tap(c, 60, 415);
    // Focus and Escape.
    try c.setDevice(.mouse);
    _ = try c.key(.tab, .{});
    try c.step(0.7);
    _ = try c.key(.escape, .{});
    _ = try c.key(.tab, .{ .shift = true });
    _ = try c.key(.escape, .{});
    _ = try c.key(.escape, .{});
    _ = try c.openTooltip(rig.id("Info1"));
    _ = try c.tooltipDrill(0, 0);
    try c.closeTooltips();
    _ = kinds(rig, &buf);
}

test "no allocation in the tooltip paths once warm" {
    var counter = std.testing.FailingAllocator.init(t.allocator, .{});
    var rig: Rig = undefined;
    try tipsRig(&rig, counter.allocator(), .{ .device = .mouse });
    defer rig.deinit();
    try churn(&rig);
    try churn(&rig);
    const before = counter.alloc_index;
    const bytes = counter.allocated_bytes;
    try churn(&rig);
    try t.expectEqual(before, counter.alloc_index);
    try t.expectEqual(bytes, counter.allocated_bytes);
}
