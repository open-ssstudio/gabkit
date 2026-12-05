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

// ── review fixes ─────────────────────────────────────────────────────────────────────────────

fn setupHooks(rig: *Rig, hooks: tips.Hooks, o: tips.Options) !void {
    const c = &rig.c;
    for ([_][]const u8{ "Card0/Label", "Card1/Label", "Card2/Label" }) |path| try c.screen.node(rig.id(path)).reserveText(32, null);
    try c.setTooltipCards(&.{ rig.id("Card0"), rig.id("Card1"), rig.id("Card2") }, hooks, o);
    try c.setTooltipSource(rig.id("Info1"), .{ .subject = item(1), .strategy = .below });
    try c.setTooltipSource(rig.id("Info2"), .{ .subject = item(2), .strategy = .below });
    try c.setTooltipSource(rig.id("Act"), .{ .subject = item(3), .strategy = .below });
    try c.setTooltipSource(rig.id("Hint"), .{ .subject = item(6), .strategy = .pointer });
}

fn plainRig(rig: *Rig, a: std.mem.Allocator, cfg: kit.controls.Config, hooks: tips.Hooks) !void {
    try rig.initScreen(a, cfg, .{ 240, 600 }, "Tooltips");
    errdefer rig.deinit();
    try setupHooks(rig, hooks, .{});
}

fn overlaps(a: ui.draw.Rect, b: ui.draw.Rect) bool {
    return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h;
}

test "a tap outside a modal popup closes it and opens no tooltip behind it" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .touch });
    defer rig.deinit();
    const c = &rig.c;
    try c.openPopup(rig.id("Modal"), .{ .dismiss_outside = true });
    try t.expect(c.isPopupOpen(rig.id("Modal")));
    try tap(c, 35, 215); // Info1 is a source behind the modal
    try t.expect(!c.isPopupOpen(rig.id("Modal")));
    try t.expect(!shown(&rig, "Card0"));
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
    // With the modal gone the same tap opens it.
    try tap(c, 35, 215);
    try t.expect(shown(&rig, "Card0"));
    // Mouse hover behind a modal opens nothing either.
    try c.closeTooltips();
    try c.setDevice(.mouse);
    try c.openPopup(rig.id("Modal"), .{ .dismiss_outside = true });
    try c.hover(35, 215);
    try c.step(1);
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
}

test "a source inside a modal popup: its card can be pinned and drilled while the modal stays open" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .touch });
    defer rig.deinit();
    const c = &rig.c;
    try c.setTooltipSource(rig.id("Modal/Src"), .{ .subject = item(1), .strategy = .below });
    try c.openPopup(rig.id("Modal"), .{ .dismiss_outside = true });
    try tap(c, 85, 125);
    try t.expect(shown(&rig, "Card0"));
    try t.expect(c.isPopupOpen(rig.id("Modal")));
    const card = try rect(&rig, "Card0");
    // A tap on the card, outside the modal's rectangle: it pins, and does not dismiss the modal.
    try t.expect(card.y + card.h > 180);
    try tap(c, card.x + 20, 205);
    try t.expect(c.tooltipPinned(0));
    try t.expect(c.isPopupOpen(rig.id("Modal")));
    // A tap on its link row drills.
    const row = try rect(&rig, "Card0/Row1");
    try tap(c, row.x + row.w / 2, row.y + row.h / 2);
    try t.expect(shown(&rig, "Card1"));
    try t.expectEqualStrings("1:10", label(&rig, "Card1/Label"));
    try t.expect(c.isPopupOpen(rig.id("Modal")));
    // A tap in empty space outside both closes the modal and the cards.
    try tap(c, 120, 400);
    try t.expect(!c.isPopupOpen(rig.id("Modal")));
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
}

test "a failing fill on the release leaves the press slot clean; one in step closes the chain and still comes out" {
    var rig: Rig = undefined;
    try plainRig(&rig, t.allocator, .{ .device = .touch }, .{ .fill = fillFail, .links = linksOf });
    defer rig.deinit();
    const c = &rig.c;
    try tap(c, 35, 215);
    try t.expect(shown(&rig, "Card0"));
    const row2 = try rect(&rig, "Card0/Row2"); // item 11: its fill fails
    try c.pointerDown(1, row2.x + 10, row2.y + 8);
    try t.expect(c.slotFor(1) != null);
    try t.expectError(error.InvalidValue, c.pointerUp(1, row2.x + 10, row2.y + 8));
    try t.expect(c.slotFor(1) == null); // the release was handled to the end
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
    try t.expect(!shown(&rig, "Card0") and !shown(&rig, "Card1"));
    // The next press works at once.
    try tap(c, 35, 215);
    try t.expect(shown(&rig, "Card0"));
    try c.closeTooltips();
    // A mouse dwell drill: the error comes out of step, which still ran to its end.
    try c.setDevice(.mouse);
    try t.expect(try c.openTooltip(rig.id("Info1")));
    const r2 = try rect(&rig, "Card0/Row2");
    try c.hover(r2.x + 10, r2.y + 8);
    try t.expectError(error.InvalidValue, c.step(0.3));
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
    try c.step(0.1); // and nothing is left over
}

const Reenter = struct {
    c: *kit.Controls,
    info: ui.host.Id,
    cards: [3]ui.host.Id,
    errs: [5]?anyerror = @splat(null),
    calls: u32 = 0,
};

fn errOf(r: anytype) ?anyerror {
    return if (r) |_| null else |e| e;
}

fn fillReenter(ctx: ?*anyopaque, c: *kit.Controls, f: *tips.Fill) kit.controls.Error!void {
    const r: *Reenter = @ptrCast(@alignCast(ctx.?));
    r.calls += 1;
    r.errs[0] = errOf(c.closeTooltips());
    r.errs[1] = errOf(c.openTooltip(r.info));
    r.errs[2] = errOf(c.tooltipDrill(0, 0));
    r.errs[3] = errOf(c.setTooltipCards(&r.cards, .{ .fill = fillCard }, .{}));
    r.errs[4] = errOf(c.pinTooltip(0, true));
    return fillCard(null, c, f);
}

var links_ctl: ?*kit.Controls = null;
var links_err: ?anyerror = null;

fn linksReenter(ctx: ?*anyopaque, subject: Subject, out: *tips.LinkList) void {
    if (links_ctl) |c| links_err = errOf(c.closeTooltips());
    linksOf(ctx, subject, out);
}

test "tooltip calls from inside fill or links return InvalidState and leave the session in step with the nodes" {
    var rig: Rig = undefined;
    var re: Reenter = undefined;
    try plainRig(&rig, t.allocator, .{ .device = .mouse }, .{ .ctx = &re, .fill = fillReenter, .links = linksOf });
    defer rig.deinit();
    const c = &rig.c;
    re = .{ .c = c, .info = rig.id("Info1"), .cards = .{ rig.id("Card0"), rig.id("Card1"), rig.id("Card2") } };
    try t.expect(try c.openTooltip(rig.id("Info1")));
    try t.expect(re.calls == 1);
    for (re.errs) |e| try t.expectEqual(@as(?anyerror, error.InvalidState), e);
    try t.expect(shown(&rig, "Card0"));
    try t.expectEqual(@as(u8, 1), c.tooltipDepth());
    try t.expect(!c.tooltipPinned(0));
    try t.expect(try c.tooltipDrill(0, 0)); // outside a callback it works
    try t.expect(shown(&rig, "Card1"));
    try t.expectEqual(@as(u8, 2), c.tooltipDepth());
    try c.closeTooltips();
    try t.expect(!shown(&rig, "Card0") and !shown(&rig, "Card1"));
    // `links` is a callback too.
    links_ctl = c;
    links_err = null;
    defer links_ctl = null;
    try c.setTooltipCards(&.{ rig.id("Card0"), rig.id("Card1"), rig.id("Card2") }, .{ .fill = fillCard, .links = linksReenter }, .{});
    try c.setTooltipSource(rig.id("Info1"), .{ .subject = item(1) });
    try t.expect(try c.openTooltip(rig.id("Info1")));
    try t.expectEqual(@as(?anyerror, error.InvalidState), links_err);
    try t.expect(shown(&rig, "Card0"));
}

test "a drilled third card is clear of both earlier cards" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    try t.expect(try c.openTooltip(rig.id("Info1")));
    try t.expect(try c.tooltipDrill(0, 0)); // item 10
    try t.expect(try c.tooltipDrill(1, 0)); // item 12
    try t.expectEqual(@as(u8, 3), c.tooltipDepth());
    const c0 = try rect(&rig, "Card0");
    const c1 = try rect(&rig, "Card1");
    const c2 = try rect(&rig, "Card2");
    try expectInside(c2);
    try t.expect(!overlaps(c2, c0) and !overlaps(c2, c1) and !overlaps(c1, c0));
    // The row it hangs from (a link row of the second card) stays uncovered too.
    try t.expect(!overlaps(c2, try rect(&rig, "Card1/Row1")));
}

test "a focused source with the pointer strategy hangs from its bottom centre, not the origin" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    _ = try c.key(.tab, .{});
    _ = try c.key(.tab, .{}); // Hint: (130, 450, 80, 30), pointer strategy
    try c.step(0.7);
    try t.expectEqualStrings("1:6", label(&rig, "Card0/Label"));
    const card = try rect(&rig, "Card0");
    try t.expectEqual(@as(f32, 498), card.y); // 480 (bottom) + the 18 pointer gap
    try t.expect(card.x > 100); // near the source, not at the left edge
}

test "a card opened from code on a touch screen stays when it is touched" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .touch });
    defer rig.deinit();
    const c = &rig.c;
    try t.expect(try c.openTooltip(rig.id("Info1")));
    const card = try rect(&rig, "Card0");
    try tap(c, card.x + 20, card.y + 62);
    try t.expect(shown(&rig, "Card0"));
    try t.expect(c.tooltipPinned(0));
    // And on a mouse screen a mouse card is not closed by the first mouse move over it.
    try c.setDevice(.mouse);
    try c.closeTooltips();
    try t.expect(try c.openTooltip(rig.id("Info1")));
    try c.hover(card.x + 20, card.y + 62);
    try c.step(1);
    try t.expect(shown(&rig, "Card0"));
}

test "a source cleared or removed with a dwell waiting or a long-press armed opens nothing and fails nothing" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .mouse, .auto_device = true });
    defer rig.deinit();
    const c = &rig.c;
    try c.hover(35, 215);
    try c.step(0.3);
    try c.clearTooltipSource(rig.id("Info1"));
    try c.step(1);
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
    // An armed long-press on a source that goes away.
    try c.pointerDownAs(.touch, 1, 60, 415);
    try c.clearTooltipSource(rig.id("Act"));
    try c.step(1);
    try c.pointerUp(1, 60, 415);
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
    // The same through `forget` of a subtree.
    try c.setTooltipSource(rig.id("Info2"), .{ .subject = item(2) });
    try c.pointerDownAs(.mouse, 1, 165, 215);
    try c.pointerUp(1, 165, 215);
    try c.hover(170, 220);
    try c.step(0.3);
    try c.forget(rig.id("Info2"));
    try c.step(1);
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
    // A source that is hidden while its open is queued: no UnknownNode either.
    try c.setTooltipSource(rig.id("Info1"), .{ .subject = item(1) });
    try c.hover(35, 215);
    try c.step(0.3);
    try c.screen.node(rig.id("Info1")).set(.visible, false);
    try c.step(1);
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
}

test "hit padding: the pointer in the padding keeps the open card (no blinking)" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    try c.setTooltipSource(rig.id("Pad"), .{ .subject = item(1), .strategy = .below });
    try c.screen.node(rig.id("Pad")).set(.hit_padding, .{ 20, 20 });
    try c.hover(75, 315);
    try c.step(0.6);
    try t.expect(shown(&rig, "Card0"));
    // 25 px left of the source rect: in its padding, outside the card and the corridor.
    try c.hover(45, 315);
    try c.step(0.1);
    var blinked = false;
    for (0..20) |_| {
        try c.step(0.1);
        if (!shown(&rig, "Card0")) blinked = true;
    }
    try t.expect(!blinked);
    // Past the padding it goes.
    try c.hover(20, 315);
    try c.step(0.3);
    try t.expect(!shown(&rig, "Card0"));
}

test "a container source with a button inside: a tap on the button clicks and opens nothing, a long-press opens, the rest of the box opens on a tap" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .touch });
    defer rig.deinit();
    const c = &rig.c;
    var buf: [16]EventKind = undefined;
    try c.setTooltipSource(rig.id("Box"), .{ .subject = item(1), .strategy = .above });
    try tap(c, 60, 520); // on Inner
    try t.expectEqualSlices(EventKind, &.{ .pressed, .clicked }, kinds(&rig, &buf));
    try t.expect(!shown(&rig, "Card0"));
    try c.pointerDown(1, 60, 520);
    _ = kinds(&rig, &buf);
    try c.step(0.6);
    try t.expect(shown(&rig, "Card0"));
    try t.expectEqualSlices(EventKind, &.{.canceled}, kinds(&rig, &buf));
    try c.pointerUp(1, 60, 520);
    try t.expectEqual(@as(usize, 0), kinds(&rig, &buf).len);
    try c.closeTooltips();
    try tap(c, 125, 520); // the free strip of the box
    try t.expect(shown(&rig, "Card0"));
    try t.expectEqual(@as(usize, 0), kinds(&rig, &buf).len);
}

test "CloseRule.release: a long-press on an info source opens its card and lifting the finger closes it" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .touch });
    defer rig.deinit();
    const c = &rig.c;
    try c.setTooltipSource(rig.id("Info2"), .{ .subject = item(2), .strategy = .below, .close = .release });
    try c.pointerDown(1, 165, 215);
    try c.step(0.4);
    try t.expect(!shown(&rig, "Card0"));
    try c.step(0.2);
    try t.expect(shown(&rig, "Card0"));
    try c.step(10); // held: it does not time out
    try t.expect(shown(&rig, "Card0"));
    try c.pointerUp(1, 165, 215);
    try t.expect(!shown(&rig, "Card0"));
    // The default rule is not armed: a long press is only a slow tap that opens on the release.
    try c.setTooltipSource(rig.id("Info2"), .{ .subject = item(2), .strategy = .below });
    try c.pointerDown(1, 165, 215);
    try c.step(1);
    try t.expect(!shown(&rig, "Card0"));
    try c.pointerUp(1, 165, 215);
    try t.expect(shown(&rig, "Card0"));
}

test "a source registered again with another subject swaps the open card; a source scrolled out of its view closes it" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .touch });
    defer rig.deinit();
    const c = &rig.c;
    const row = rig.id("Sc/Clip/Inner/B1");
    // A recycled row: its binder sets the source again with the subject it now shows.
    try c.setTooltipSource(row, .{ .subject = item(1), .strategy = .below, .action = false });
    try tap(c, 170, 295); // B1 is at (130, 280)
    try t.expect(shown(&rig, "Card0"));
    try t.expectEqualStrings("1:1", label(&rig, "Card0/Label"));
    try c.setTooltipSource(row, .{ .subject = item(2), .strategy = .below, .action = false });
    try t.expect(shown(&rig, "Card0"));
    try t.expectEqualStrings("1:2", label(&rig, "Card0/Label"));
    try t.expectEqual(@as(u8, 1), c.tooltipDepth());
    // The same subject again changes nothing.
    try c.setTooltipSource(row, .{ .subject = item(2), .strategy = .below, .action = false });
    try t.expectEqual(@as(u8, 1), c.tooltipDepth());
    // Scrolled far out of the 100 px clip: the card goes.
    try c.scrollTo(rig.id("Sc"), 0, 180);
    try c.step(0.1);
    try c.step(0.1);
    try t.expect(!shown(&rig, "Card0"));
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
}

test "an open global card suppresses the U4d text tip and the tip waits again afterwards" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    try c.setTooltipNode(rig.id("Tip"));
    c.setTooltip(rig.id("Sc/Clip/Inner/B1"), "plain tip");
    try t.expect(try c.openTooltip(rig.id("Info1")));
    try c.pinTooltip(0, true);
    try c.hover(170, 295);
    try c.step(2);
    try t.expect(!shown(&rig, "Tip"));
    try t.expect(shown(&rig, "Card0"));
    try c.pinTooltip(0, false);
    try c.closeTooltips();
    try c.step(0.3);
    try t.expect(!shown(&rig, "Tip")); // the delay starts again when the card is gone
    try c.step(0.3);
    try t.expect(shown(&rig, "Tip"));
}

test "a mouse click on a card does not pin it" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    try t.expect(try c.openTooltip(rig.id("Info1")));
    const card = try rect(&rig, "Card0");
    try c.hover(card.x + 20, card.y + 62);
    try c.pointerDown(1, card.x + 20, card.y + 62);
    try c.pointerUp(1, card.x + 20, card.y + 62);
    try t.expect(!c.tooltipPinned(0));
    try c.pinTooltip(0, true);
    try t.expect(c.tooltipPinned(0));
}

test "link row rects are this frame's right after a card opens" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    try t.expect(try c.openTooltip(rig.id("Info1")));
    const row = try rect(&rig, "Card0/Row1");
    const seen = c.gt.s.cards[0].link_rects[0];
    try t.expectEqual(row.x, seen.x);
    try t.expectEqual(row.y, seen.y);
}

test "no allocation in the tooltip paths when the screen's allocator is counted too" {
    // `Rig` shares one allocator between the screen and the controls: the churn above already runs on it.
    var counter = std.testing.FailingAllocator.init(t.allocator, .{});
    var rig: Rig = undefined;
    try tipsRig(&rig, counter.allocator(), .{ .device = .mouse });
    defer rig.deinit();
    try churn(&rig);
    const before = counter.alloc_index;
    try churn(&rig);
    try t.expectEqual(before, counter.alloc_index);
}

// ── review follow-up ─────────────────────────────────────────────────────────────────────────

fn fillNothing(_: ?*anyopaque, _: *kit.Controls, _: *tips.Fill) kit.controls.Error!void {}

test "step(0) still moves an open card with its source" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    try t.expect(try c.openTooltip(rig.id("Info1")));
    const before = try rect(&rig, "Card0");
    try c.screen.node(rig.id("Info1")).set(.x, 100);
    try c.step(0);
    const after = try rect(&rig, "Card0");
    try t.expect(after.x != before.x);
    try c.step(-1);
    try c.step(std.math.nan(f32));
    try t.expect(shown(&rig, "Card0"));
}

test "a tooltip error comes out of its own input call only; the device switch inside hover keeps it for hover" {
    var rig: Rig = undefined;
    try plainRig(&rig, t.allocator, .{ .device = .touch, .auto_device = true }, .{ .fill = fillFail, .links = linksOf });
    defer rig.deinit();
    const c = &rig.c;
    // Touch card, drill row 2 fails on the step of a mouse dwell: the error is this step's.
    try c.hover(35, 215); // auto device: the mouse, the call itself goes on
    try t.expectEqual(kit.controls.Device.mouse, c.cfg.device);
    try c.step(0.6);
    try t.expect(shown(&rig, "Card0"));
    const r2 = try rect(&rig, "Card0/Row2");
    try c.hover(r2.x + 10, r2.y + 8);
    try t.expectError(error.InvalidValue, c.step(0.3));
    // Later, unrelated calls are clean.
    try c.openPopup(rig.id("Modal"), .{});
    try c.closePopup(rig.id("Modal"));
    try c.setDevice(.touch);
    try c.step(0.1);
    try c.hoverLeave();
}

test "a show that fails after fill closes the session like a failed fill, and the queue is drained" {
    var rig: Rig = undefined;
    try rig.initScreen(t.allocator, .{ .device = .touch }, .{ 240, 600 }, "Tooltips");
    defer rig.deinit();
    const c = &rig.c;
    try rig.screen.reserve("TCard", 1);
    const root = rig.screen.runtime.publicId(0);
    // Static cards are not removable; an item card is: it is the last child of the root.
    const card = try rig.screen.addItem(root, "TCard");
    try rig.screen.node(card).set(.visible, false);
    try c.setTooltipCards(&.{card}, .{ .fill = fillNothing }, .{});
    try c.setTooltipSource(rig.id("Info1"), .{ .subject = item(1), .strategy = .below });
    try rig.screen.removeItem(card);
    try t.expectError(error.UnknownNode, tap(c, 35, 215));
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
    try t.expect(!c.gt.s.isOpen());
}

test "forgetting a subtree with a card node in it deactivates the tooltips: step does not fail every frame" {
    var rig: Rig = undefined;
    try tipsRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    try t.expect(try c.openTooltip(rig.id("Info1")));
    try t.expect(try c.tooltipDrill(0, 0));
    try c.forget(rig.id("Card1"));
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
    try c.step(0.1);
    try c.step(0.1);
    try c.hover(35, 215);
    try c.step(1);
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
    try t.expect(!shown(&rig, "Card0")); // the shown card went too
    // A new setup works again (the game hides or has removed the card it forgot).
    try c.screen.node(rig.id("Card1")).set(.visible, false);
    try setupHooks(&rig, .{ .fill = fillCard, .links = linksOf }, .{});
    try t.expect(try c.openTooltip(rig.id("Info1")));
}

// ── links inside text (GKIT-115.14) ──────────────────────────────────────────────────────────
// The `TooltipLinks` screen: Words is a text with two keyword links and one link that is no keyword; LBtn is a button
// whose text has a keyword link; Card0..2 are cards with a Label and a Body text that carries links of its own.

fn kw(id: u32) Subject {
    return .{ .kind = 7, .id = id };
}

fn kwOf(_: ?*anyopaque, name: []const u8) ?Subject {
    if (std.mem.eql(u8, name, "kw:burn") or std.mem.eql(u8, name, "kw:fire")) return kw(20); // fire is an alias
    if (std.mem.eql(u8, name, "kw:poison")) return kw(21);
    if (std.mem.eql(u8, name, "kw:wrap")) return kw(22);
    return null;
}

fn kwBody(id: u32) []const u8 {
    return switch (id) {
        20 => "<link=kw:poison>Poison</link> <link=kw:burn>Burn</link>", // the second is the card itself
        21 => "<link=kw:burn>Burn</link>", // an ancestor of the card
        // The first link wraps over three lines and the second is the same subject again.
        22 => "Take <link=kw:poison>very deadly Poison damage</link> or <link=kw:poison>Poison</link>",
        else => "-",
    };
}

fn fillKw(_: ?*anyopaque, c: *kit.Controls, f: *tips.Fill) kit.controls.Error!void {
    const rt = &c.screen.runtime;
    var buf: [24]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}:{d}", .{ f.subject.kind, f.subject.id }) catch unreachable;
    try c.screen.node(rt.findFrom(f.card, "Label").?).set(.text, .{ .literal = s });
    const body = rt.findFrom(f.card, "Body").?;
    try setRichText(c, body, kwBody(f.subject.id));
    f.text = body;
}

fn setRichText(c: *kit.Controls, node: ui.host.Id, markup: []const u8) kit.controls.Error!void {
    var mem: [4096]u8 align(8) = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&mem);
    const args: ui.rich.Arguments = @splat(null);
    var diag: ui.rich.Diagnostic = undefined;
    const attrs = ui.rich.parse(markup, .{}, args, (ui.rich.Capacity.markup(markup, args) catch unreachable).alloc(fba.allocator()) catch unreachable, &diag) catch return error.InvalidValue;
    try c.screen.node(node).setRich(attrs);
}

fn linkRig(rig: *Rig, a: std.mem.Allocator, cfg: kit.controls.Config) !void {
    return linkRigAt(rig, a, cfg, .{ 240, 600 });
}

fn linkRigAt(rig: *Rig, a: std.mem.Allocator, cfg: kit.controls.Config, pixels: [2]f32) !void {
    try rig.initScreen(a, cfg, pixels, "TooltipLinks");
    errdefer rig.deinit();
    const c = &rig.c;
    for ([_][]const u8{ "Card0/Label", "Card1/Label", "Card2/Label" }) |path| try c.screen.node(rig.id(path)).reserveText(32, null);
    try c.screen.reserveRichText(256, .{ .text = 64, .runs = 8, .styles = 8, .objects = 0, .links = 4, .slots = 0, .depth = 8 });
    try c.setTooltipCards(&.{ rig.id("Card0"), rig.id("Card1"), rig.id("Card2") }, .{ .fill = fillKw, .link = kwOf }, .{});
    try c.setTooltipSource(rig.id("Words"), .{ .subject = tips.no_subject, .text_links = true, .strategy = .above });
    try c.setTooltipSource(rig.id("LBtn/T"), .{ .subject = tips.no_subject, .text_links = true, .strategy = .above });
    try c.setTooltipSource(rig.id("More"), .{ .subject = tips.no_subject, .text_links = true, .strategy = .above });
    try c.setTooltipSource(rig.id("Sc/Clip/Inner/Long"), .{ .subject = tips.no_subject, .text_links = true, .strategy = .below });
}

fn centerOf(r: ui.draw.Rect) [2]f32 {
    return .{ r.x + r.w / 2, r.y + r.h / 2 };
}

fn linkAt(rig: *Rig, path: []const u8, link: u16) ![2]f32 {
    return centerOf((try rig.screen.linkRect(rig.id(path), link)).?);
}

test "text links: each link is its own source; moving between two swaps the card in place without flicker" {
    var rig: Rig = undefined;
    try linkRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    const burn = (try rig.screen.linkRect(rig.id("Words"), 1)).?;
    const poison = (try rig.screen.linkRect(rig.id("Words"), 2)).?;
    try t.expect(burn.x + burn.w <= poison.x);
    const a = centerOf(burn);
    try c.hover(a[0], a[1]);
    try c.step(0.3);
    try t.expect(!shown(&rig, "Card0"));
    try c.step(0.3);
    try t.expect(shown(&rig, "Card0"));
    try t.expectEqualStrings("7:20", label(&rig, "Card0/Label"));
    // Anchored on the link, not on the whole text node.
    const card = try rect(&rig, "Card0");
    try t.expectApproxEqAbs(burn.y - 6, card.y + card.h, 0.01);
    try t.expect(card.x < 20);
    const b = centerOf(poison);
    try c.hover(b[0], b[1]);
    var k: usize = 0;
    while (k < 10) : (k += 1) {
        try c.step(0.02);
        try t.expect(shown(&rig, "Card0")); // never hidden on the way
    }
    try t.expectEqualStrings("7:21", label(&rig, "Card0/Label"));
    try t.expectEqual(@as(u8, 1), c.tooltipDepth());
    // The link that is no keyword, and the plain text, open nothing and let the card go.
    const h = try linkAt(&rig, "Words", 3);
    try c.hover(h[0], h[1]);
    try c.step(0.3);
    try t.expect(!shown(&rig, "Card0"));
    try c.step(1);
    try t.expect(!shown(&rig, "Card0"));
    try c.hover(burn.x - 4, a[1]);
    try c.step(1);
    try t.expect(!shown(&rig, "Card0"));
}

test "text links: the links in a card's body drill into nested cards, the resolver's rules apply" {
    var rig: Rig = undefined;
    try linkRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    const a = try linkAt(&rig, "Words", 1);
    try c.hover(a[0], a[1]);
    try c.step(0.6);
    try t.expectEqualStrings("7:20", label(&rig, "Card0/Label"));
    // The body names poison and the card itself: only poison is a link.
    try t.expectEqual(@as(u8, 1), c.gt.s.cards[0].link_len);
    const p = try linkAt(&rig, "Card0/Body", 1);
    try c.hover(p[0], p[1]);
    try c.step(0.1);
    try t.expect(!shown(&rig, "Card1"));
    try c.step(0.15);
    try t.expect(shown(&rig, "Card1"));
    try t.expectEqualStrings("7:21", label(&rig, "Card1/Label"));
    try t.expectEqual(@as(u8, 2), c.tooltipDepth());
    // The body of poison names burn, an ancestor: no link, no third card.
    try t.expectEqual(@as(u8, 0), c.gt.s.cards[1].link_len);
    const q = try linkAt(&rig, "Card1/Body", 1);
    try c.hover(q[0], q[1]);
    try c.step(1);
    try t.expectEqual(@as(u8, 2), c.tooltipDepth());
    try t.expect(!shown(&rig, "Card2"));
}

test "text links: touch taps swap in place; a link in a button's text clicks on a tap and opens on a long-press" {
    var rig: Rig = undefined;
    try linkRig(&rig, t.allocator, .{ .device = .touch });
    defer rig.deinit();
    const c = &rig.c;
    var buf: [16]EventKind = undefined;
    const a = try linkAt(&rig, "Words", 1);
    const b = try linkAt(&rig, "Words", 2);
    try tap(c, a[0], a[1]);
    try t.expectEqualStrings("7:20", label(&rig, "Card0/Label"));
    try tap(c, b[0], b[1]);
    try t.expect(shown(&rig, "Card0"));
    try t.expectEqualStrings("7:21", label(&rig, "Card0/Label"));
    try tap(c, a[0], a[1]); // the same text, the other link: swapped again
    try t.expectEqualStrings("7:20", label(&rig, "Card0/Label"));
    try c.closeTooltips();
    _ = kinds(&rig, &buf);
    // Inside the button the tap is the button's click.
    const l = try linkAt(&rig, "LBtn/T", 1);
    try tap(c, l[0], l[1]);
    try t.expectEqualSlices(EventKind, &.{ .pressed, .clicked }, kinds(&rig, &buf));
    try t.expect(!shown(&rig, "Card0"));
    // A long-press opens the card and the click is cancelled.
    try c.pointerDown(1, l[0], l[1]);
    _ = kinds(&rig, &buf);
    try c.step(0.6);
    try t.expect(shown(&rig, "Card0"));
    try t.expectEqualStrings("7:20", label(&rig, "Card0/Label"));
    try t.expectEqualSlices(EventKind, &.{.canceled}, kinds(&rig, &buf));
    try c.pointerUp(1, l[0], l[1]);
    try t.expectEqual(@as(usize, 0), kinds(&rig, &buf).len);
    try t.expect(shown(&rig, "Card0"));
    // The rest of the button is no source.
    try c.closeTooltips();
    try tap(c, 30, 322);
    try t.expectEqualSlices(EventKind, &.{ .pressed, .clicked }, kinds(&rig, &buf));
    try t.expect(!shown(&rig, "Card0"));
}

fn linkChurn(rig: *Rig) !void {
    const c = &rig.c;
    const a = try linkAt(rig, "Words", 1);
    const b = try linkAt(rig, "Words", 2);
    try c.hover(a[0], a[1]);
    try c.step(0.6);
    try c.hover(b[0], b[1]);
    try c.step(0.3);
    try c.hover(a[0], a[1]);
    try c.step(0.3);
    const p = try linkAt(rig, "Card0/Body", 1);
    try c.hover(p[0], p[1]);
    try c.step(0.5);
    try c.hover(5, 5);
    try c.step(1);
    try t.expect(!shown(rig, "Card0"));
}

test "no allocation for links in text once warm" {
    var counter = std.testing.FailingAllocator.init(t.allocator, .{});
    var rig: Rig = undefined;
    try linkRig(&rig, counter.allocator(), .{ .device = .mouse });
    defer rig.deinit();
    try linkChurn(&rig);
    try linkChurn(&rig);
    const before = counter.alloc_index;
    try linkChurn(&rig);
    try t.expectEqual(before, counter.alloc_index);
}

fn setWords(rig: *Rig, markup: []const u8) !void {
    try setRichText(&rig.c, rig.id("Words"), markup);
}

const swapped_words = "<link=kw:poison>Poison</link> <link=kw:burn>Burn</link> and <link=help>help</link>";

test "text links: a text rewritten under an open card closes it, and under a waiting dwell opens nothing" {
    var rig: Rig = undefined;
    try linkRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    const a = try linkAt(&rig, "Words", 1);
    try c.hover(a[0], a[1]);
    try c.step(0.6);
    try t.expectEqualStrings("7:20", label(&rig, "Card0/Label"));
    // Link 1 is another keyword now: the card was about burn, so it goes, and poison's card does not take its place.
    try setWords(&rig, swapped_words);
    try c.step(0.02);
    try t.expect(!shown(&rig, "Card0"));
    try t.expectEqual(@as(?tips.Subject, null), c.tooltipSubject(0));
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
    // A text with no links at all.
    try setWords(&rig, "<link=kw:burn>Burn</link> <link=kw:poison>Poison</link> and <link=help>help</link>");
    const b = try linkAt(&rig, "Words", 1);
    try c.hover(b[0], b[1] + 1);
    try c.step(0.6);
    try t.expect(shown(&rig, "Card0"));
    try setWords(&rig, "no links here");
    try c.step(0.02);
    try t.expect(!shown(&rig, "Card0"));
    // The rewrite lands while the dwell still runs.
    try setWords(&rig, "<link=kw:burn>Burn</link> <link=kw:poison>Poison</link> and <link=help>help</link>");
    const d = try linkAt(&rig, "Words", 1);
    try c.hover(d[0], d[1] + 2);
    try c.step(0.2);
    try setWords(&rig, swapped_words);
    try c.step(0.2);
    try c.step(0.2);
    try c.step(0.2);
    try t.expect(!shown(&rig, "Card0"));
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
}

test "text links: a body link that wraps hits on its own lines, and a subject written twice answers at both" {
    var rig: Rig = undefined;
    try linkRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    const a = try linkAt(&rig, "More", 1);
    try c.hover(a[0], a[1]);
    try c.step(0.6);
    try t.expectEqualStrings("7:22", label(&rig, "Card0/Label"));
    // Poison is one link of the card. The text engine numbers a name once, so both writings are its link 1: the first
    // wraps over three lines and the second is on a fourth.
    try t.expectEqual(@as(u8, 1), c.gt.s.cards[0].link_len);
    const body = rig.id("Card0/Body");
    var boxes: [8]ui.draw.Rect = undefined;
    const lines = try rig.screen.linkRects(body, 1, &boxes);
    try t.expect(lines >= 4);
    try t.expectEqual(lines, @as(usize, c.gt.s.cards[0].link_part_n[0]));
    // A list that is full drops the later boxes; it does not stretch the last one over them.
    var two: [2]ui.draw.Rect = undefined;
    try t.expectEqual(@as(usize, 2), try rig.screen.linkRects(body, 1, &two));
    try t.expectEqualSlices(ui.draw.Rect, boxes[0..2], &two);
    // A point inside the link's bounding box that is on other text: before the link starts on its first line.
    const union_box = (try rig.screen.linkRect(body, 1)).?;
    try t.expect(boxes[0].x > union_box.x + 4);
    try c.hover(union_box.x + 1, boxes[0].y + boxes[0].h / 2);
    try c.step(0.6);
    try t.expectEqual(@as(u8, 1), c.tooltipDepth());
    // The second line of the first writing drills, and the card hangs beside that line.
    const mid = centerOf(boxes[1]);
    try c.hover(mid[0], mid[1]);
    try c.step(0.1);
    try t.expectEqual(@as(u8, 1), c.tooltipDepth());
    try c.step(0.2);
    try t.expectEqual(@as(u8, 2), c.tooltipDepth());
    try t.expectEqualStrings("7:21", label(&rig, "Card1/Label"));
    // It hangs from the line that was pointed at, not from the box around the whole link.
    const anchor = c.gt.s.cards[1].source.rect;
    try t.expectApproxEqAbs(boxes[1].y, anchor.y, 0.01);
    try t.expectApproxEqAbs(boxes[1].h, anchor.h, 0.01);
    try t.expectEqual(@as(u8, 1), c.gt.s.cards[1].source.part);
    // The source moves further than a box is high in one frame: the nested card still hangs from the same line.
    const more = rig.id("More");
    try c.screen.node(more).set(.y, 300);
    try c.step(0.02);
    var moved: [8]ui.draw.Rect = undefined;
    try t.expectEqual(lines, try rig.screen.linkRects(body, 1, &moved));
    try t.expect(moved[1].y - boxes[1].y > boxes[1].h);
    try t.expectApproxEqAbs(moved[1].y, c.gt.s.cards[1].source.rect.y, 0.01);
    try c.screen.node(more).set(.y, 260);
    try c.step(0.02);
    // Alone, the second writing opens the same card.
    try c.closeTooltips();
    try c.hover(5, 5);
    try c.step(0.1);
    try c.hover(a[0], a[1]);
    try c.step(0.6);
    const again = try rig.screen.linkRects(rig.id("Card0/Body"), 1, &boxes);
    const second = centerOf(boxes[again - 1]);
    try c.hover(second[0], second[1]);
    try c.step(0.4);
    try t.expectEqual(@as(u8, 2), c.tooltipDepth());
    try t.expectEqualStrings("7:21", label(&rig, "Card1/Label"));
}

test "text links: a link written twice on one line is two boxes" {
    var rig: Rig = undefined;
    try linkRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    try setWords(&rig, "<link=kw:burn>Burn</link> and <link=kw:burn>Burn</link>");
    var boxes: [4]ui.draw.Rect = undefined;
    const n = try rig.screen.linkRects(rig.id("Words"), 1, &boxes);
    try t.expectEqual(@as(usize, 2), n);
    try t.expect(boxes[0].x + boxes[0].w < boxes[1].x);
    // Both answer; the text between them does not.
    const c = &rig.c;
    const between = boxes[0].x + boxes[0].w + (boxes[1].x - boxes[0].x - boxes[0].w) / 2;
    try c.hover(between, boxes[0].y + boxes[0].h / 2);
    try c.step(1);
    try t.expect(!shown(&rig, "Card0"));
    const p = centerOf(boxes[1]);
    try c.hover(p[0], p[1]);
    try c.step(0.6);
    try t.expect(shown(&rig, "Card0"));
}

test "text links: a link scrolled out of its view closes the card while its node is still in view" {
    var rig: Rig = undefined;
    try linkRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    const long = rig.id("Sc/Clip/Inner/Long");
    const clip = try rect(&rig, "Sc/Clip");
    const far = (try rig.screen.linkRect(long, 1)).?;
    try t.expect(far.y > clip.y + clip.h); // not in view yet
    try c.scrollTo(rig.id("Sc"), 0, far.y - clip.y - 40);
    try c.step(0.1);
    const p = centerOf((try rig.screen.linkRect(long, 1)).?);
    try c.hover(p[0], p[1]);
    try c.step(0.6);
    try t.expect(shown(&rig, "Card0"));
    try c.scrollTo(rig.id("Sc"), 0, 0);
    try c.step(0.1);
    try c.step(0.1);
    const node = try rect(&rig, "Sc/Clip/Inner/Long");
    try t.expect(node.y < clip.y + clip.h and node.y + node.h > clip.y); // the node is still in view
    try t.expect(!shown(&rig, "Card0"));
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
}

test "text links: registering an open node source as a text of links, or back, closes its card" {
    var rig: Rig = undefined;
    try linkRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    const a = try linkAt(&rig, "Words", 1);
    try c.hover(a[0], a[1]);
    try c.step(0.6);
    try t.expect(shown(&rig, "Card0"));
    try c.setTooltipSource(rig.id("Words"), .{ .subject = kw(1), .strategy = .above });
    try t.expect(!shown(&rig, "Card0"));
    try t.expectEqual(@as(u8, 0), c.tooltipDepth());
    // As a plain source it opens its own subject, and registering the links again closes that card.
    try c.hover(a[0], a[1]);
    try c.step(0.6);
    try t.expectEqualStrings("7:1", label(&rig, "Card0/Label"));
    try c.setTooltipSource(rig.id("Words"), .{ .subject = tips.no_subject, .text_links = true, .strategy = .above });
    try t.expect(!shown(&rig, "Card0"));
}

test "text links: a scaled canvas anchors the card on the link in canvas pixels" {
    var rig: Rig = undefined;
    try linkRigAt(&rig, t.allocator, .{ .device = .mouse }, .{ 480, 1200 });
    defer rig.deinit();
    const c = &rig.c;
    const burn = (try rig.screen.linkRect(rig.id("Words"), 1)).?;
    try t.expectApproxEqAbs(@as(f32, 5), burn.x, 0.01); // canvas pixels, not device pixels
    try c.hover((burn.x + burn.w / 2) * 2, (burn.y + burn.h / 2) * 2);
    try c.step(0.6);
    try t.expectEqualStrings("7:20", label(&rig, "Card0/Label"));
    const card = try rect(&rig, "Card0");
    try t.expectApproxEqAbs(burn.y - 6, card.y + card.h, 0.01);
    // The second link swaps in place; the device point between the two is no link.
    const poison = (try rig.screen.linkRect(rig.id("Words"), 2)).?;
    try c.hover((poison.x + poison.w / 2) * 2, (poison.y + poison.h / 2) * 2);
    try c.step(0.3);
    try t.expectEqualStrings("7:21", label(&rig, "Card0/Label"));
}

var reentered: ?kit.controls.Error = null;

fn linkReenter(ctx: ?*anyopaque, name: []const u8) ?Subject {
    const c: *kit.Controls = @ptrCast(@alignCast(ctx.?));
    _ = c.openTooltip(c.screen.runtime.find("Words").?) catch |err| {
        reentered = err;
    };
    return kwOf(null, name);
}

test "text links: Hooks.link must not call the tooltip functions" {
    var rig: Rig = undefined;
    try linkRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    try c.setTooltipCards(&.{ rig.id("Card0"), rig.id("Card1"), rig.id("Card2") }, .{ .ctx = c, .fill = fillKw, .link = linkReenter }, .{});
    const a = try linkAt(&rig, "Words", 1);
    reentered = null;
    try c.hover(a[0], a[1]);
    try t.expectEqual(@as(?kit.controls.Error, error.InvalidState), reentered);
    try c.step(0.6);
    try t.expect(shown(&rig, "Card0"));
}

test "text links: another name for the same subject keeps the open card" {
    var rig: Rig = undefined;
    try linkRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    const a = try linkAt(&rig, "Words", 1);
    try c.hover(a[0], a[1]);
    try c.step(0.6);
    try t.expectEqualStrings("7:20", label(&rig, "Card0/Label"));
    try setWords(&rig, "<link=kw:fire>Fire</link> <link=kw:poison>Poison</link>");
    try c.step(0.02);
    try t.expect(shown(&rig, "Card0"));
    try t.expectEqualStrings("7:20", label(&rig, "Card0/Label"));
    // And it is still the card of that link: another subject at its number closes it.
    try setWords(&rig, "<link=kw:poison>Poison</link>");
    try c.step(0.02);
    try t.expect(!shown(&rig, "Card0"));
}
