//! Tests of the editor widgets of `Controls` (U4e): menu bar and context menus, splitter panels, colour picker. They run
//! over the `Editor` screen of `testdata/` (240 x 600): a menu bar (File, Edit, View at x 0, 60, 120, height 24), a row
//! splitter `Outer` at (0, 30) 240 x 200 whose second pane is a column splitter, a colour picker `Pick` at (0, 240), a
//! button, and the popups `PickPop` and `Menu0`..`Menu2` (rows `r1`..`r8` of 20 pixels, 120 wide). Menu rows write the
//! alphas normal 100, highlighted 110, disabled 120, separator 130; the button and divider states are the usual
//! `code(base, checked)` ones (dividers: 20 enabled, 30 highlighted, 40 pushed, 60 focused).
const std = @import("std");
const ui = @import("gk_ui");
const shaped = @import("gk_ui_text");
const kit = @import("gk_ui_controls");
const base = @import("controls_test.zig");
const Rig = base.Rig;
const code = base.code;
const Controls = kit.Controls;
const Item = kit.menus.Item;
const Menu = kit.menus.Menu;
const Event = kit.controls.Event;
const EventKind = kit.controls.EventKind;
const t = std.testing;

const row_normal: u8 = 100;
const row_hot: u8 = 110;
const row_disabled: u8 = 120;
const row_separator: u8 = 130;

pub fn editorRig(rig: *Rig, a: std.mem.Allocator, cfg: kit.controls.Config) !void {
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
    rig.screen = try rig.project.create(a, "Editor", .{ .pixels = .{ 240, 600 }, .engine = rig.engine.apiEngine() });
    errdefer rig.screen.deinit();
    // The picker's gradients are runtime textures: registered before the controls bind.
    _ = try kit.color.registerRamps(&rig.screen);
    rig.c = try Controls.init(a, &rig.screen, cfg);
}

fn rectOf(rig: *Rig, path: []const u8) !ui.draw.Rect {
    return (try rig.screen.read(rig.id(path))).rect;
}

fn centre(rig: *Rig, path: []const u8) ![2]f32 {
    const r = try rectOf(rig, path);
    return .{ r.x + r.w / 2, r.y + r.h / 2 };
}

fn text(rig: *Rig, path: []const u8) []const u8 {
    return rig.screen.runtime.readNode(rig.id(path)).?.p.text.?.str.literal;
}

fn shown(rig: *Rig, path: []const u8) bool {
    return rig.screen.runtime.readNode(rig.id(path)).?.p.visible;
}

fn tint(rig: *Rig, path: []const u8) []const u8 {
    return rig.screen.runtime.readNode(rig.id(path)).?.p.sprite.?.tint;
}

fn offsetOf(rig: *Rig, path: []const u8) [2]f32 {
    return rig.screen.runtime.readNode(rig.id(path)).?.position_offset;
}

/// The first queued event of `kind` (earlier events are dropped).
fn take(c: *Controls, kind: EventKind) ?Event {
    while (c.poll()) |e| if (e.kind == kind) return e;
    return null;
}

fn count(c: *Controls, kind: EventKind) usize {
    var n: usize = 0;
    while (c.poll()) |e| {
        if (e.kind == kind) n += 1;
    }
    return n;
}

fn open(rig: *Rig, popup: []const u8) bool {
    return rig.c.isPopupOpen(rig.id(popup));
}

fn expectNear(want: f32, got: f32) !void {
    try t.expectApproxEqAbs(want, got, 0.01);
}

// ── menus ────────────────────────────────────────────────────────────────────────────────────

/// File: New, Open, ---, Save (disabled), Recent >, [x] Auto, Quit. Edit: radio A B C, Undo. View: Zoom, Grid.
const Data = struct {
    more: [1]Item = undefined,
    recent: [3]Item = undefined,
    file: [7]Item = undefined,
    edit: [4]Item = undefined,
    view: [2]Item = undefined,
    menus: [3]Menu = undefined,
    ctx: [3]Item = undefined,
    shortcuts: [3]kit.menus.Shortcut = undefined,

    fn init(d: *Data) void {
        d.more = .{.{ .id = 20, .label = "deep" }};
        d.recent = .{
            .{ .id = 10, .label = "one" },
            .{ .id = 11, .label = "two" },
            .{ .kind = .submenu, .label = "More", .sub = &d.more },
        };
        d.file = .{
            .{ .id = 1, .label = "New" },
            .{ .id = 2, .label = "Open", .shortcut = "F3" },
            .{ .kind = .separator },
            .{ .id = 3, .label = "Save", .disabled = true },
            .{ .kind = .submenu, .label = "Recent", .sub = &d.recent },
            .{ .kind = .check, .id = 4, .label = "Auto", .checked = true },
            .{ .id = 5, .label = "Quit" },
        };
        d.edit = .{
            .{ .kind = .radio, .id = 30, .label = "A", .checked = true },
            .{ .kind = .radio, .id = 31, .label = "B" },
            .{ .kind = .radio, .id = 32, .label = "C" },
            .{ .id = 33, .label = "Undo" },
        };
        d.view = .{ .{ .id = 40, .label = "Zoom" }, .{ .id = 41, .label = "Grid" } };
        d.menus = .{
            .{ .label = "File", .items = &d.file },
            .{ .label = "Edit", .items = &d.edit },
            .{ .label = "View", .items = &d.view },
        };
        d.ctx = .{ .{ .id = 50, .label = "Cut" }, .{ .id = 51, .label = "Copy" }, .{ .id = 52, .label = "Paste" } };
        d.shortcuts = .{
            .{ .press = .{ .char = 'n' }, .mods = .{ .ctrl = true }, .id = 1 },
            .{ .press = .{ .char = 's' }, .mods = .{ .ctrl = true }, .id = 3 },
            .{ .press = .{ .char = 'z' }, .mods = .{ .ctrl = true, .shift = true }, .id = 33 },
        };
    }

    fn setup(d: *Data, rig: *Rig) !void {
        const c = &rig.c;
        try c.setMenuPopups(&.{ rig.id("Menu0"), rig.id("Menu1"), rig.id("Menu2") }, 64);
        c.setShortcuts(&d.shortcuts);
        try c.setMenuBar(rig.id("Bar"), &d.menus);
    }
};

test "menu bar: kinds, labels, a click opens the menu with its rows, a second click closes it" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    var d: Data = undefined;
    d.init();
    try d.setup(&rig);
    try t.expectEqual(@as(?kit.controls.Kind, .menu_bar), c.kindOf(rig.id("Bar")));
    try t.expectEqual(@as(?kit.controls.Kind, .button), c.kindOf(rig.id("Bar/item2")));
    try t.expectEqualStrings("File", text(&rig, "Bar/item1/Label"));
    try t.expectEqualStrings("View", text(&rig, "Bar/item3/Label"));
    try t.expect(!c.isMenuOpen());

    try rig.click(30, 12);
    try t.expect(c.isMenuOpen() and open(&rig, "Menu0") and !open(&rig, "Menu1"));
    try rig.expectAlpha("Bar/item1", code(base.pushed, base.off));
    const popup = try rectOf(&rig, "Menu0");
    try expectNear(0, popup.x);
    try expectNear(24, popup.y);
    try t.expectEqualStrings("New", text(&rig, "Menu0/r1/Label"));
    try t.expectEqualStrings("F3", text(&rig, "Menu0/r2/Shortcut"));
    try t.expectEqualStrings("Quit", text(&rig, "Menu0/r7/Label"));
    try t.expect(shown(&rig, "Menu0/r7") and !shown(&rig, "Menu0/r8"));
    try rig.expectAlpha("Menu0/r1", row_normal);
    try rig.expectAlpha("Menu0/r3", row_separator);
    try rig.expectAlpha("Menu0/r4", row_disabled);
    try t.expect(shown(&rig, "Menu0/r6/Check") and !shown(&rig, "Menu0/r1/Check"));
    try t.expect(shown(&rig, "Menu0/r5/Arrow") and !shown(&rig, "Menu0/r6/Arrow"));
    // A press on the open menu's bar item closes it (the press is swallowed).
    try rig.click(30, 12);
    try t.expect(!c.isMenuOpen());
    try rig.expectAlpha("Bar/item1", code(base.enabled, base.off));
    // The same, by tapping (touch device, no hover): open, tap an item.
    c.clearEvents();
    try rig.click(30, 12);
    try rig.click(30, 34);
    const e = take(c, .menu_activated).?;
    try t.expectEqual(@as(u32, 1), e.index);
    try t.expectEqual(rig.id("Menu0"), e.node);
    try t.expect(e.checked == null and !c.isMenuOpen());
}

test "menus: hover highlights, moves between top-level menus, opens submenus after a delay, flips at the edge" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{ .device = .mouse, .submenu_delay = 0.3 });
    defer rig.deinit();
    const c = &rig.c;
    var d: Data = undefined;
    d.init();
    try d.setup(&rig);
    try rig.click(30, 12);
    // Rows: New 34, Open 54, separator 74, Save (disabled) 94, Recent 114, Auto 134, Quit 154.
    try c.hover(30, 54);
    try rig.expectAlpha("Menu0/r2", row_hot);
    try c.hover(30, 34);
    try rig.expectAlpha("Menu0/r1", row_hot);
    try rig.expectAlpha("Menu0/r2", row_normal);
    try c.hover(30, 74);
    try c.hover(30, 94);
    try rig.expectAlpha("Menu0/r1", row_normal);
    try rig.expectAlpha("Menu0/r4", row_disabled);
    // The hover over the bar moves to the menu under it.
    try c.hover(90, 12);
    try t.expect(open(&rig, "Menu0"));
    try expectNear(60, (try rectOf(&rig, "Menu0")).x);
    try t.expectEqualStrings("A", text(&rig, "Menu0/r1/Label"));
    try t.expect(shown(&rig, "Menu0/r1/Dot") and !shown(&rig, "Menu0/r2/Dot"));
    try rig.expectAlpha("Bar/item2", code(base.pushed, base.off));
    try rig.expectAlpha("Bar/item1", code(base.enabled, base.off));
    try c.hover(30, 12);
    try t.expectEqualStrings("New", text(&rig, "Menu0/r1/Label"));
    // A submenu opens after the delay, not before, and closes when the pointer goes to another row.
    try c.hover(30, 114);
    try c.step(0.1);
    try t.expect(!open(&rig, "Menu1"));
    try c.step(0.25);
    try t.expect(open(&rig, "Menu1"));
    const sub = try rectOf(&rig, "Menu1");
    try expectNear(118, sub.x);
    try expectNear(104, sub.y);
    try t.expectEqualStrings("two", text(&rig, "Menu1/r2/Label"));
    try c.hover(170, 134);
    try rig.expectAlpha("Menu1/r2", row_hot);
    try rig.expectAlpha("Menu0/r5", row_hot); // the parent keeps its highlight while the pointer is in the submenu
    try t.expect(open(&rig, "Menu1"));
    // The third level has no room on the right: it opens to the left of its parent.
    try c.hover(170, 154);
    try c.step(0.4);
    try t.expect(open(&rig, "Menu2"));
    try expectNear(0, (try rectOf(&rig, "Menu2")).x);
    try t.expectEqualStrings("deep", text(&rig, "Menu2/r1/Label"));
    try c.hover(170, 114);
    try t.expect(open(&rig, "Menu2")); // a submenu closes after the delay, not at once
    try c.step(0.4);
    try t.expect(!open(&rig, "Menu2") and open(&rig, "Menu1"));
    try c.hover(30, 34);
    try c.step(0.4);
    try t.expect(!open(&rig, "Menu1") and open(&rig, "Menu0"));
    // A press outside closes everything and is not a click.
    c.clearEvents();
    try c.pointerDown(1, 200, 500);
    try c.pointerUp(1, 200, 500);
    try t.expect(!c.isMenuOpen());
    try t.expectEqual(@as(usize, 0), count(c, .clicked));
}

test "menus: choosing items, check and radio marks, disabled rows and separators do nothing" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    var d: Data = undefined;
    d.init();
    try d.setup(&rig);
    try rig.click(30, 12);
    c.clearEvents();
    try rig.click(30, 74); // separator
    try rig.click(30, 94); // disabled
    try t.expect(c.isMenuOpen() and take(c, .menu_activated) == null);
    // A check item toggles its mark and closes the menu.
    try rig.click(30, 134);
    var e = take(c, .menu_activated).?;
    try t.expectEqual(@as(u32, 4), e.index);
    try t.expectEqual(@as(?bool, false), e.checked);
    try t.expect(!d.file[5].checked and !c.isMenuOpen());
    try rig.click(30, 12);
    try t.expect(!shown(&rig, "Menu0/r6/Check"));
    // The press can move before the release: the row under the release is chosen.
    try c.pointerMove(1, 30, 54);
    try rig.expectAlpha("Menu0/r2", row_hot);
    c.clearEvents();
    try c.pointerDown(1, 30, 34);
    try c.pointerMove(1, 30, 54);
    try c.pointerUp(1, 30, 54);
    try t.expectEqual(@as(u32, 2), take(c, .menu_activated).?.index);
    // Radio items are exclusive.
    try rig.click(90, 12);
    try t.expect(c.isMenuOpen());
    try rig.click(100, 54);
    e = take(c, .menu_activated).?;
    try t.expectEqual(@as(u32, 31), e.index);
    try t.expectEqual(@as(?bool, true), e.checked);
    try t.expect(!d.edit[0].checked and d.edit[1].checked and !d.edit[2].checked);
    // A submenu row opens on a click instead of choosing.
    try rig.click(30, 12);
    try rig.click(30, 114);
    try t.expect(open(&rig, "Menu1") and take(c, .menu_activated) == null);
    try rig.click(170, 114);
    try t.expectEqual(@as(u32, 10), take(c, .menu_activated).?.index);
    try t.expect(!c.isMenuOpen());
    // Too many items for the popup's rows.
    var many: [9]Item = @splat(.{ .label = "x" });
    try t.expectError(error.InvalidValue, c.openContextMenu(&many, 50, 300));
}

test "menus: keyboard navigation through the bar, levels, wrap, mnemonics and Escape" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    var d: Data = undefined;
    d.init();
    try d.setup(&rig);
    try t.expect(!try c.key(.right, .{})); // nothing is focused on the bar
    try t.expect(try c.key(.alt, .{}));
    try rig.expectAlpha("Bar/item1", code(base.highlighted, base.off));
    try t.expect(try c.key(.right, .{}));
    try rig.expectAlpha("Bar/item2", code(base.highlighted, base.off));
    try t.expect(try c.key(.left, .{}));
    try t.expect(try c.key(.down, .{}));
    try t.expect(open(&rig, "Menu0"));
    try rig.expectAlpha("Menu0/r1", row_hot); // the first enabled item
    try t.expect(try c.key(.down, .{}));
    try rig.expectAlpha("Menu0/r2", row_hot);
    try t.expect(try c.key(.down, .{})); // skips the separator and the disabled item
    try rig.expectAlpha("Menu0/r5", row_hot);
    try t.expect(try c.key(.down, .{}));
    try t.expect(try c.key(.down, .{}));
    try rig.expectAlpha("Menu0/r7", row_hot);
    try t.expect(try c.key(.down, .{})); // wraps
    try rig.expectAlpha("Menu0/r1", row_hot);
    try t.expect(try c.key(.up, .{}));
    try rig.expectAlpha("Menu0/r7", row_hot);
    try t.expect(try c.key(.home, .{}));
    try rig.expectAlpha("Menu0/r1", row_hot);
    try t.expect(try c.key(.end, .{}));
    try rig.expectAlpha("Menu0/r7", row_hot);
    // Right on a submenu row opens it with its first item highlighted, Left closes it.
    try t.expect(try c.key(.up, .{}));
    try t.expect(try c.key(.up, .{}));
    try rig.expectAlpha("Menu0/r5", row_hot);
    try t.expect(try c.key(.right, .{}));
    try t.expect(open(&rig, "Menu1"));
    try rig.expectAlpha("Menu1/r1", row_hot);
    try t.expect(try c.key(.down, .{}));
    try t.expect(try c.key(.down, .{}));
    try t.expect(try c.key(.right, .{}));
    try t.expect(open(&rig, "Menu2"));
    try t.expect(try c.key(.left, .{}));
    try t.expect(!open(&rig, "Menu2") and open(&rig, "Menu1"));
    // Escape closes one level.
    try t.expect(try c.key(.right, .{}));
    try t.expect(try c.key(.escape, .{}));
    try t.expect(!open(&rig, "Menu2") and open(&rig, "Menu1"));
    try t.expect(try c.key(.escape, .{}));
    try t.expect(!open(&rig, "Menu1") and open(&rig, "Menu0"));
    // Right on an ordinary row moves to the next menu of the bar, Left to the previous.
    try t.expect(try c.key(.home, .{}));
    try t.expect(try c.key(.right, .{}));
    try t.expectEqualStrings("A", text(&rig, "Menu0/r1/Label"));
    try t.expect(try c.key(.left, .{}));
    try t.expect(try c.key(.left, .{}));
    try t.expectEqualStrings("Zoom", text(&rig, "Menu0/r1/Label"));
    // Escape closes the menu and leaves the bar focused; another Escape leaves the bar.
    try t.expect(try c.key(.escape, .{}));
    try t.expect(!c.isMenuOpen());
    try rig.expectAlpha("Bar/item3", code(base.highlighted, base.off));
    try t.expect(try c.key(.escape, .{}));
    try rig.expectAlpha("Bar/item3", code(base.enabled, base.off));
    // F10 focuses the bar too; Enter opens the menu, Enter chooses.
    try t.expect(try c.key(.f10, .{}));
    try t.expect(try c.key(.enter, .{}));
    c.clearEvents();
    try t.expect(try c.key(.enter, .{}));
    try t.expectEqual(@as(u32, 1), take(c, .menu_activated).?.index);
    try t.expect(!c.isMenuOpen());
    // Mnemonics: a letter on the focused bar opens a menu, in a menu it picks the item (the only one with it).
    try t.expect(try c.key(.alt, .{}));
    try t.expect(try c.menuChar('f'));
    try t.expect(open(&rig, "Menu0"));
    try t.expect(try c.menuChar('r')); // Recent, the only R: it opens, not chooses
    try t.expect(open(&rig, "Menu1"));
    try t.expect(try c.key(.escape, .{}));
    c.clearEvents();
    try t.expect(try c.menuChar('q'));
    try t.expectEqual(@as(u32, 5), take(c, .menu_activated).?.index);
    try t.expect(!c.isMenuOpen());
    try t.expect(!try c.menuChar('f'));
    // Tab and other keys are swallowed while a menu is open.
    try t.expect(try c.key(.alt, .{}));
    try t.expect(try c.key(.down, .{}));
    try t.expect(try c.key(.tab, .{}));
    try t.expect(c.isMenuOpen());
    try t.expect(try c.key(.alt, .{}));
    try t.expect(!c.isMenuOpen());
}

test "menus: shortcuts share the table with the shortcut text, run the item and respect disabled" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    var d: Data = undefined;
    d.init();
    try d.setup(&rig);
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("Ctrl+N", kit.menus.formatShortcut(&d.shortcuts, 1, &buf).?);
    try t.expectEqualStrings("Ctrl+Shift+Z", kit.menus.formatShortcut(&d.shortcuts, 33, &buf).?);
    try t.expect(kit.menus.formatShortcut(&d.shortcuts, 99, &buf) == null);
    try rig.click(30, 12);
    try t.expectEqualStrings("Ctrl+N", text(&rig, "Menu0/r1/Shortcut"));
    try t.expectEqualStrings("F3", text(&rig, "Menu0/r2/Shortcut")); // an item's own text wins
    try t.expectEqualStrings("", text(&rig, "Menu0/r5/Shortcut"));
    try c.closeMenu();
    c.clearEvents();
    try t.expect(try c.shortcut(.{ .char = 'n' }, .{ .ctrl = true }));
    try t.expectEqual(@as(u32, 1), take(c, .menu_activated).?.index);
    try t.expect(!try c.shortcut(.{ .char = 'n' }, .{}));
    try t.expect(!try c.shortcut(.{ .char = 'n' }, .{ .ctrl = true, .shift = true }));
    try t.expect(!try c.shortcut(.{ .key = .enter }, .{ .ctrl = true }));
    // Bound to a disabled item: consumed, no event.
    try t.expect(try c.shortcut(.{ .char = 's' }, .{ .ctrl = true }));
    try t.expect(take(c, .menu_activated) == null);
    try t.expect(try c.shortcut(.{ .char = 'z' }, .{ .ctrl = true, .shift = true }));
    try t.expectEqual(@as(u32, 33), take(c, .menu_activated).?.index);
}

test "context menu: a pad's directions and back belong to the open menu" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    var d: Data = undefined;
    d.init();
    try d.setup(&rig);
    try c.openContextMenu(&d.ctx, 100, 300);
    const focus = c.focused();
    try t.expect(try c.nav(.down));
    try t.expect(try c.nav(.up));
    try t.expectEqual(focus, c.focused());
    try t.expect(c.isMenuOpen());
    try t.expect(try c.nav(.back));
    try t.expect(!c.isMenuOpen());
    try t.expect(!try c.nav(.back));
}

test "context menu: opens at a point, flips above at the bottom, closes on a pick, Escape or an outside press" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    var d: Data = undefined;
    d.init();
    try d.setup(&rig);
    try c.openContextMenu(&d.ctx, 100, 300);
    try t.expect(c.isMenuOpen());
    var r = try rectOf(&rig, "Menu0");
    try expectNear(100, r.x);
    try expectNear(300, r.y);
    try t.expect(shown(&rig, "Menu0/r3") and !shown(&rig, "Menu0/r4"));
    try t.expectEqualStrings("Paste", text(&rig, "Menu0/r3/Label"));
    try c.hover(110, 330);
    try rig.expectAlpha("Menu0/r2", row_hot);
    c.clearEvents();
    try rig.click(110, 350);
    var e = take(c, .menu_activated).?;
    try t.expectEqual(@as(u32, 52), e.index);
    try t.expect(!c.isMenuOpen());
    // No room below: above the point. No room on the right: pushed in.
    try c.openContextMenu(&d.ctx, 230, 590);
    r = try rectOf(&rig, "Menu0");
    try t.expect(r.y + r.h <= 590.5 and r.x + r.w <= 240.5);
    try t.expect(try c.key(.escape, .{}));
    try t.expect(!c.isMenuOpen());
    try c.openContextMenu(&d.ctx, 100, 300);
    try c.pointerDown(1, 10, 500);
    try t.expect(!c.isMenuOpen());
    try c.pointerUp(1, 10, 500);
    // Keyboard: Down, Enter.
    try c.openContextMenu(&d.ctx, 100, 300);
    c.clearEvents();
    try t.expect(try c.key(.down, .{}));
    try t.expect(try c.key(.down, .{}));
    try t.expect(try c.key(.enter, .{}));
    e = take(c, .menu_activated).?;
    try t.expectEqual(@as(u32, 51), e.index);
    // A context menu is no bar session: hovering the bar does nothing.
    try c.openContextMenu(&d.ctx, 100, 300);
    try c.hover(30, 12);
    try t.expectEqualStrings("Cut", text(&rig, "Menu0/r1/Label"));
    try c.closeMenu();
}

test "menus: no popups configured, rebind and forget drop the setup" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    var d: Data = undefined;
    d.init();
    try t.expectError(error.MissingParts, c.openContextMenu(&d.ctx, 10, 10));
    try t.expectError(error.InvalidValue, c.setMenuPopups(&.{}, 64));
    try t.expectError(error.MissingParts, c.setMenuPopups(&.{rig.id("Pick/Sv/SvBase")}, 64)); // a node with no rows is no popup
    try d.setup(&rig);
    try rig.click(30, 12);
    try t.expect(c.isMenuOpen());
    try c.rebind();
    try t.expect(!c.isMenuOpen());
    try rig.click(30, 12); // the bar is not set up again: a plain button
    try t.expect(!c.isMenuOpen());
    try d.setup(&rig);
    try rig.click(30, 12);
    try t.expect(c.isMenuOpen());
}

// ── splitters ────────────────────────────────────────────────────────────────────────────────

fn divider(rig: *Rig, path: []const u8) ![2]f32 {
    return centre(rig, path);
}

test "splitter: binding, ratio sizes, dragging with minimum sizes, nesting" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    const outer = rig.id("Outer");
    const inner = rig.id("Outer/Second");
    try t.expectEqual(@as(?kit.controls.Kind, .splitter), c.kindOf(outer));
    try t.expectEqual(@as(?kit.controls.Kind, .divider), c.kindOf(rig.id("Outer/Divider")));
    try t.expectEqual(@as(?kit.controls.Kind, .splitter), c.kindOf(inner));
    try t.expectEqual(@as(?kit.controls.Kind, .divider), c.kindOf(rig.id("Outer/Second/Divider")));
    try rig.expectAlpha("Outer/Divider", 20);
    try c.setSplitter(outer, .{ .value = 0.25, .min_first = 40, .min_second = 60 });
    try c.setSplitter(inner, .{ .value = 0.5, .min_first = 30, .min_second = 30 });
    // 240 wide less the 6 pixel divider: 234 to share; the inner column splitter shares 200 - 6.
    try expectNear(58.5, (try rectOf(&rig, "Outer/First")).w);
    try expectNear(175.5, (try rectOf(&rig, "Outer/Second")).w);
    try expectNear(97, (try rectOf(&rig, "Outer/Second/First")).h);
    try expectNear(97, (try rectOf(&rig, "Outer/Second/Second")).h);
    try expectNear(0.25, (try c.splitterRatio(outer)).?);
    try t.expectError(error.InvalidValue, c.setSplitter(outer, .{ .value = 1.5 }));
    try t.expectError(error.UnknownNode, c.setSplitter(rig.id("Bar"), .{}));

    // A drag follows the pointer from where the divider was grabbed.
    var p = try divider(&rig, "Outer/Divider");
    try expectNear(61.5, p[0]);
    c.clearEvents();
    try c.pointerDown(1, p[0] + 1, p[1]);
    try rig.expectAlpha("Outer/Divider", code(base.pushed, base.off));
    try c.pointerMove(1, p[0] + 51, p[1]);
    try expectNear(108.5, (try rectOf(&rig, "Outer/First")).w);
    try expectNear(125.5, (try rectOf(&rig, "Outer/Second")).w);
    try expectNear(108.5, take(c, .split_changed).?.value);
    // The nested splitter reflowed with its pane and kept its own ratio.
    try expectNear(125.5, (try rectOf(&rig, "Outer/Second/First")).w);
    try expectNear(97, (try rectOf(&rig, "Outer/Second/First")).h);
    try c.pointerMove(1, p[0] + 51, 500); // the pointer may leave the divider
    try expectNear(108.5, (try rectOf(&rig, "Outer/First")).w);
    // Minimum sizes: the first pane stops at 40, the second at 60.
    try c.pointerMove(1, 0, p[1]);
    try expectNear(40, (try rectOf(&rig, "Outer/First")).w);
    try c.pointerMove(1, 239, p[1]);
    try expectNear(174, (try rectOf(&rig, "Outer/First")).w);
    try expectNear(60, (try rectOf(&rig, "Outer/Second")).w);
    try c.pointerUp(1, 239, p[1]);
    try expectNear(174.0 / 234.0, (try c.splitterRatio(outer)).?);
    try expectNear(174, (try c.splitterSize(outer)).?);

    // The inner divider is vertical: it drags up and down, and stops at 30.
    p = try divider(&rig, "Outer/Second/Divider");
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0], p[1] + 40);
    try expectNear(137, (try rectOf(&rig, "Outer/Second/First")).h);
    try expectNear(57, (try rectOf(&rig, "Outer/Second/Second")).h);
    try c.pointerMove(1, p[0], 40);
    try expectNear(30, (try rectOf(&rig, "Outer/Second/First")).h);
    try c.pointerUp(1, p[0], 40);
    try expectNear(174, (try rectOf(&rig, "Outer/First")).w); // the outer one did not move
    // A press that never moves changes nothing and raises no split_changed.
    c.clearEvents();
    p = try divider(&rig, "Outer/Divider");
    try rig.click(p[0], p[1]);
    try t.expect(take(c, .split_changed) == null);
}

test "splitter: fixed sides keep their pixels when the others resize, keys, collapse, cursors" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    const outer = rig.id("Outer");
    try c.setSplitter(outer, .{ .mode = .fixed_first, .value = 50, .min_first = 20, .min_second = 60 });
    try expectNear(50, (try rectOf(&rig, "Outer/First")).w);
    try expectNear(184, (try rectOf(&rig, "Outer/Second")).w);
    // A resize of the splitter keeps the fixed side.
    try rig.screen.node(outer).set(.w, .{ .px = 300 });
    try expectNear(50, (try rectOf(&rig, "Outer/First")).w);
    try expectNear(244, (try rectOf(&rig, "Outer/Second")).w);
    try rig.screen.node(outer).set(.w, .{ .px = 240 });
    try c.setSplitter(outer, .{ .mode = .fixed_second, .value = 80, .min_first = 20, .min_second = 60 });
    try expectNear(154, (try rectOf(&rig, "Outer/First")).w);
    try expectNear(80, (try rectOf(&rig, "Outer/Second")).w);

    // Cursor: resize_ew over the vertical bar, resize_ns over the inner one, also while dragging.
    const p = try divider(&rig, "Outer/Divider");
    try t.expect(c.cursorHint() == null);
    try c.hover(p[0], p[1]);
    try t.expectEqual(@as(?kit.controls.Cursor, .resize_ew), c.cursorHint());
    try rig.expectAlpha("Outer/Divider", code(base.highlighted, base.off));
    try c.hover(10, 100);
    try t.expect(c.cursorHint() == null);
    const q = try divider(&rig, "Outer/Second/Divider");
    try c.hover(q[0], q[1]);
    try t.expectEqual(@as(?kit.controls.Cursor, .resize_ns), c.cursorHint());
    try c.hover(p[0], p[1]);
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, 20, 400);
    try t.expectEqual(@as(?kit.controls.Cursor, .resize_ew), c.cursorHint());
    try c.pointerCancel(1);
    try c.pointerUp(1, 20, 400);

    // The divider took the focus with the press: arrows move it, Shift four times as far, Home and End to the limits.
    try rig.expectAlpha("Outer/Divider", code(base.focused, base.off));
    try c.setSplitter(outer, .{ .mode = .fixed_second, .value = 100, .min_first = 20, .min_second = 60 });
    const before = (try rectOf(&rig, "Outer/First")).w;
    try expectNear(134, before);
    try t.expect(try c.key(.right, .{}));
    try expectNear(before + 16, (try rectOf(&rig, "Outer/First")).w);
    try t.expect(try c.key(.left, .{ .shift = true }));
    try expectNear(before + 16 - 64, (try rectOf(&rig, "Outer/First")).w);
    try t.expect(!try c.key(.up, .{})); // a horizontal split ignores Up and Down
    try t.expect(try c.key(.home, .{}));
    try expectNear(20, (try rectOf(&rig, "Outer/First")).w);
    try t.expect(try c.key(.end, .{}));
    try expectNear(60, (try rectOf(&rig, "Outer/Second")).w);
    try t.expect(take(c, .split_changed) != null);
    // Enter collapses the second pane when it is the fixed one (the first otherwise); Enter again restores it.
    try t.expect(try c.key(.enter, .{}));
    try t.expectEqual(@as(?kit.panels.Collapsed, .second), c.splitterCollapsed(outer));
    try t.expect(!shown(&rig, "Outer/Second"));
    try expectNear(234, (try rectOf(&rig, "Outer/First")).w);
    try t.expect(try c.key(.enter, .{}));
    try t.expectEqual(@as(?kit.panels.Collapsed, .none), c.splitterCollapsed(outer));
    try expectNear(60, (try rectOf(&rig, "Outer/Second")).w);
}

test "splitter: a double click on the divider collapses the first pane and brings it back" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    const outer = rig.id("Outer");
    try c.setSplitter(outer, .{ .value = 0.3, .min_first = 40 });
    const p = try divider(&rig, "Outer/Divider");
    const w = (try rectOf(&rig, "Outer/First")).w;
    c.clearEvents();
    try rig.click(p[0], p[1]);
    try c.step(0.1);
    try rig.click(p[0], p[1]);
    try t.expectEqual(@as(?kit.panels.Collapsed, .first), c.splitterCollapsed(outer));
    try t.expect(!shown(&rig, "Outer/First"));
    try expectNear(0, take(c, .split_changed).?.value);
    try expectNear(234, (try rectOf(&rig, "Outer/Second")).w);
    // The divider moved to the left edge: the next double click restores the size from before.
    const q = try divider(&rig, "Outer/Divider");
    try expectNear(3, q[0]);
    try c.step(1);
    try rig.click(q[0], q[1]);
    try c.step(0.1);
    try rig.click(q[0], q[1]);
    try t.expectEqual(@as(?kit.panels.Collapsed, .none), c.splitterCollapsed(outer));
    try expectNear(w, (try rectOf(&rig, "Outer/First")).w);
    // Two clicks too far apart in time are not a double click.
    try c.step(1);
    try rig.click(p[0], p[1]);
    try c.step(1);
    try rig.click(p[0], p[1]);
    try t.expectEqual(@as(?kit.panels.Collapsed, .none), c.splitterCollapsed(outer));
    // Dragging a collapsed divider brings the pane back.
    try c.step(0.1);
    try rig.click(p[0], p[1]);
    try c.step(0.1);
    try rig.click(p[0], p[1]);
    try t.expectEqual(@as(?kit.panels.Collapsed, .first), c.splitterCollapsed(outer));
    const r = try divider(&rig, "Outer/Divider");
    try c.pointerDown(1, r[0], r[1]);
    try c.pointerMove(1, 80, r[1]);
    try c.pointerUp(1, 80, r[1]);
    try t.expectEqual(@as(?kit.panels.Collapsed, .none), c.splitterCollapsed(outer));
    try expectNear(77, (try rectOf(&rig, "Outer/First")).w);
}

test "splitter: rebind keeps the ratio and the minimum sizes" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    const outer = rig.id("Outer");
    try c.setSplitter(outer, .{ .value = 0.25, .min_first = 40 });
    const p = try divider(&rig, "Outer/Divider");
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0] + 70, p[1]);
    try c.pointerUp(1, p[0] + 70, p[1]);
    const ratio = (try c.splitterRatio(outer)).?;
    // A reload leaves the document's sizes: put them back, then rebind.
    try rig.screen.node(rig.id("Outer/First")).set(.w, .fill);
    try rig.screen.node(rig.id("Outer/Second")).set(.w, .fill);
    try c.rebind();
    try expectNear(ratio, (try c.splitterRatio(outer)).?);
    try c.pointerDown(1, 0, 100);
    try c.pointerUp(1, 0, 100);
    const q = try divider(&rig, "Outer/Divider");
    try c.pointerDown(1, q[0], q[1]);
    try c.pointerMove(1, 0, q[1]);
    try expectNear(40, (try rectOf(&rig, "Outer/First")).w);
    try c.pointerUp(1, 0, q[1]);
}

// ── colour picker ────────────────────────────────────────────────────────────────────────────

fn colorEvent(c: *Controls, kind: EventKind) ?[4]u8 {
    const e = take(c, kind) orelse return null;
    return kit.color.unpack(e.index);
}

test "colour maths: rgb and hsv round trip, hex parsing, ramps" {
    for ([_][3]u8{ .{ 255, 0, 0 }, .{ 12, 200, 99 }, .{ 0, 0, 0 }, .{ 255, 255, 255 }, .{ 128, 64, 64 }, .{ 3, 4, 250 } }) |rgb| {
        const hsv = kit.color.fromRgb(rgb, 0);
        try t.expectEqual(rgb, kit.color.toRgb(hsv.h, hsv.s, hsv.v));
    }
    try t.expectEqual(@as(f32, 77), kit.color.fromRgb(.{ 0, 0, 0 }, 77).h); // a grey keeps the hue it had
    try t.expectEqual([4]u8{ 0x33, 0x66, 0xCC, 0xFF }, kit.color.parseHex("#3366cc").?);
    try t.expectEqual([4]u8{ 0xAA, 0xBB, 0xCC, 0xFF }, kit.color.parseHex("abc").?);
    try t.expectEqual([4]u8{ 1, 2, 3, 4 }, kit.color.parseHex(" #01020304 ").?);
    try t.expect(kit.color.parseHex("#12345") == null and kit.color.parseHex("#gg0000") == null and kit.color.parseHex("") == null);
    var buf: [9]u8 = undefined;
    try t.expectEqualStrings("#0A0B0C", kit.color.hexText(.{ 10, 11, 12, 255 }, false, &buf));
    try t.expectEqualStrings("#0A0B0C80", kit.color.hexText(.{ 10, 11, 12, 128 }, true, &buf));
    var px: [256 * 4]u8 = undefined;
    kit.color.rampPixels(.hue, &px);
    try t.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, px[0..4]);
    try t.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, px[255 * 4 ..][0..4]); // 360 degrees is red again
    try t.expect(px[128 * 4] == 0 and px[128 * 4 + 1] >= 250 and px[128 * 4 + 2] == 255); // half way: cyan
    kit.color.rampPixels(.fade, &px);
    try t.expectEqualSlices(u8, &.{ 255, 255, 255, 0 }, px[0..4]);
    try t.expectEqual(@as(u8, 255), px[255 * 4 + 3]);
    kit.color.rampPixels(.fade_inv, &px);
    try t.expectEqual(@as(u8, 255), px[3]);
    try t.expectEqual(@as(u8, 0), px[255 * 4 + 3]);
}

test "colour picker: binding, ramps, setColor writes the swatches, the strips, the fields and the markers" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const pick = rig.id("Pick");
    try t.expectEqual(@as(?kit.controls.Kind, .color_picker), c.kindOf(pick));
    try t.expectEqual(@as(?kit.controls.Kind, .color_area), c.kindOf(rig.id("Pick/Sv")));
    try t.expectEqual(@as(?kit.controls.Kind, .color_area), c.kindOf(rig.id("Pick/Alpha")));
    try t.expectEqual(@as(?kit.controls.Kind, .number_field), c.kindOf(rig.id("Pick/G")));
    try t.expectEqual(@as(?kit.controls.Kind, .button), c.kindOf(rig.id("Pick/Palette/p2")));
    const sprite = rig.screen.runtime.readNode(rig.id("Pick/Sv/SvWhite")).?.p.sprite.?;
    try t.expectEqualStrings("gk_ramp_fade_inv", sprite.tex);
    try t.expectEqualStrings("gk_ramp_fade_v", rig.screen.runtime.readNode(rig.id("Pick/Sv/SvBlack")).?.p.sprite.?.tex);
    try t.expectEqualStrings("gk_ramp_hue", rig.screen.runtime.readNode(rig.id("Pick/Hue/HueBar")).?.p.sprite.?.tex);
    try t.expectEqualStrings("gk_ramp_fade", rig.screen.runtime.readNode(rig.id("Pick/Alpha/AlphaBar")).?.p.sprite.?.tex);
    try t.expectEqual([4]u8{ 0, 0, 0, 255 }, c.colorOf(pick).?);
    try t.expectError(error.UnknownNode, c.setColor(rig.id("Bar"), .{ 1, 2, 3, 4 }));
    c.clearEvents();

    try c.setColor(pick, .{ 255, 0, 0, 255 });
    try t.expectEqual([4]u8{ 255, 0, 0, 255 }, colorEvent(c, .color_changed).?);
    try t.expectEqual(@as(?f32, 255), c.value(rig.id("Pick/R")));
    try t.expectEqual(@as(?f32, 0), c.value(rig.id("Pick/G")));
    try t.expectEqual(@as(?f32, 255), c.value(rig.id("Pick/A")));
    try t.expectEqualStrings("#FF0000", tint(&rig, "Pick/Sv/SvBase"));
    try t.expectEqualStrings("#FF0000", tint(&rig, "Pick/New"));
    try t.expectEqualStrings("#FF0000", tint(&rig, "Pick/Alpha/AlphaBar"));
    try t.expectEqualStrings("255", text(&rig, "Pick/R/Value"));
    // Full saturation and value: the marker is at the square's top right corner (centred on it).
    const m = offsetOf(&rig, "Pick/Sv/SvMarker");
    try expectNear(156, m[0]);
    try expectNear(-4, m[1]);
    try expectNear(-2, offsetOf(&rig, "Pick/Hue/HueMarker")[0]);
    try expectNear(158, offsetOf(&rig, "Pick/Alpha/AlphaMarker")[0]);
    try c.setColor(pick, .{ 255, 0, 0, 255 });
    try t.expect(take(c, .color_changed) == null); // unchanged: no event
    try c.setOldColor(pick, .{ 10, 20, 30, 128 });
    try t.expectEqualStrings("#0A141E", tint(&rig, "Pick/Old"));
    try t.expectEqual(@as(u8, 128), rig.alpha("Pick/Old"));
    try t.expectEqual(@as(u8, 255), rig.alpha("Pick/New"));
    // None of this raised value events for the fields.
    try t.expectEqual(@as(usize, 0), count(c, .value_changed));
}

test "colour picker: pointer drags on the square and the strips are live, release commits" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const pick = rig.id("Pick");
    try c.setColor(pick, .{ 255, 0, 0, 255 });
    c.clearEvents();
    // The square spans (0, 240) to (160, 340): the middle is half saturated and half bright.
    try c.pointerDown(1, 80, 290);
    try t.expectEqual([4]u8{ 128, 64, 64, 255 }, colorEvent(c, .color_changed).?);
    try t.expectEqual(@as(?f32, 128), c.value(rig.id("Pick/R")));
    try expectNear(76, offsetOf(&rig, "Pick/Sv/SvMarker")[0]);
    try expectNear(46, offsetOf(&rig, "Pick/Sv/SvMarker")[1]);
    try c.pointerMove(1, 400, 100); // outside: clamped to the square's corner
    try t.expectEqual([4]u8{ 255, 0, 0, 255 }, colorEvent(c, .color_changed).?);
    try c.pointerMove(1, 160, 340);
    try t.expectEqual([4]u8{ 0, 0, 0, 255 }, colorEvent(c, .color_changed).?);
    try t.expect(take(c, .color_committed) == null);
    try c.pointerMove(1, 160, 290);
    try c.pointerUp(1, 160, 290);
    try t.expectEqual([4]u8{ 128, 0, 0, 255 }, colorEvent(c, .color_committed).?);
    try t.expect(take(c, .color_committed) == null);

    // Hue (y 350..366): the middle is cyan. The square's tint follows; a grey keeps the hue after a press.
    c.clearEvents();
    try c.pointerDown(1, 80, 358);
    try t.expectEqual([4]u8{ 0, 128, 128, 255 }, colorEvent(c, .color_changed).?);
    try t.expectEqualStrings("#00FFFF", tint(&rig, "Pick/Sv/SvBase"));
    try c.pointerUp(1, 80, 358);
    try t.expect(take(c, .color_committed) != null);
    // Alpha (y 370..386): a quarter.
    try c.pointerDown(1, 40, 378);
    try t.expectEqual([4]u8{ 0, 128, 128, 64 }, colorEvent(c, .color_changed).?);
    try t.expectEqual(@as(u8, 64), rig.alpha("Pick/New"));
    try t.expectEqual(@as(?f32, 64), c.value(rig.id("Pick/A")));
    try c.pointerUp(1, 40, 378);
    // A press that changes nothing commits nothing.
    c.clearEvents();
    try c.pointerDown(1, 40, 378);
    try c.pointerUp(1, 40, 378);
    try t.expect(take(c, .color_committed) == null);
    // The hue survives a grey: saturation 0 then back.
    try c.pointerDown(1, 0, 340);
    try c.pointerUp(1, 0, 340);
    try t.expectEqualStrings("#00FFFF", tint(&rig, "Pick/Sv/SvBase"));
}

test "colour picker: number fields, hex entry and the palette drive the colour" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const pick = rig.id("Pick");
    try c.setColor(pick, .{ 10, 20, 30, 255 });
    c.clearEvents();
    // A field change is a colour change; a key step commits.
    try c.setValue(rig.id("Pick/R"), 200);
    try t.expectEqual([4]u8{ 200, 20, 30, 255 }, colorEvent(c, .color_changed).?);
    try t.expectEqual([4]u8{ 200, 20, 30, 255 }, c.colorOf(pick).?);
    try t.expect(try c.focus(rig.id("Pick/G")));
    c.clearEvents();
    try t.expect(try c.key(.up, .{}));
    try t.expectEqual([4]u8{ 200, 21, 30, 255 }, colorEvent(c, .color_changed).?);
    try t.expectEqual([4]u8{ 200, 21, 30, 255 }, colorEvent(c, .color_committed).?);
    try t.expectEqual(@as(usize, 0), count(c, .value_changed) + count(c, .value_committed));
    // A scrub of a field commits on release.
    const g = try centre(&rig, "Pick/B");
    try c.pointerDown(1, g[0], g[1]);
    try c.pointerMove(1, g[0] + 80, g[1]);
    try t.expect(colorEvent(c, .color_changed) != null);
    try t.expect(take(c, .color_committed) == null);
    try c.pointerUp(1, g[0] + 80, g[1]);
    try t.expect(colorEvent(c, .color_committed) != null);

    // Hex: the text for the hex field, and an entry (the text field itself is the caller's).
    try c.setColor(pick, .{ 0xC8, 0x15, 0x40, 255 });
    var buf: [16]u8 = undefined;
    try t.expectEqualStrings("#C81540", c.colorHex(pick, &buf).?);
    try t.expect(c.colorHex(pick, buf[0..8]) == null);
    c.clearEvents();
    try t.expect(try c.setColorHex(pick, "#3366CC"));
    try t.expectEqual([4]u8{ 0x33, 0x66, 0xCC, 255 }, colorEvent(c, .color_changed).?);
    try t.expectEqual([4]u8{ 0x33, 0x66, 0xCC, 255 }, colorEvent(c, .color_committed).?);
    try t.expectEqual(@as(?f32, 0x66), c.value(rig.id("Pick/G")));
    try t.expect(try c.setColorHex(pick, "33669980"));
    try t.expectEqualStrings("#33669980", c.colorHex(pick, &buf).?);
    c.clearEvents();
    try t.expect(!try c.setColorHex(pick, "#12"));
    try t.expect(take(c, .color_changed) == null);
    try t.expect(try c.setColorHex(pick, "#336699")); // the colour shown, but opaque: a change
    try t.expectEqual(@as(u8, 255), c.colorOf(pick).?[3]);

    // The palette row.
    const palette = [_][4]u8{ .{ 255, 0, 0, 255 }, .{ 0, 255, 0, 255 } };
    try c.setPalette(pick, &palette);
    try t.expectEqualStrings("#00FF00", tint(&rig, "Pick/Palette/p2"));
    try t.expect(shown(&rig, "Pick/Palette/p2") and !shown(&rig, "Pick/Palette/p3"));
    c.clearEvents();
    const p2 = try centre(&rig, "Pick/Palette/p2");
    try rig.click(p2[0], p2[1]);
    try t.expectEqual([4]u8{ 0, 255, 0, 255 }, colorEvent(c, .color_changed).?);
    try t.expectEqual([4]u8{ 0, 255, 0, 255 }, colorEvent(c, .color_committed).?);
    // A hidden swatch does nothing.
    const p3 = try centre(&rig, "Pick/Palette/p3");
    c.clearEvents();
    try rig.click(p3[0], p3[1]);
    try t.expect(take(c, .color_changed) == null);
}

test "colour picker in a popup: the markers follow when it opens, input works inside, an outside press closes it" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const pop = rig.id("PickPop");
    try c.setColor(pop, .{ 255, 0, 0, 255 }); // while it is hidden
    c.clearEvents();
    try c.openPopup(pop, .{ .at = .{ 20, 100 } });
    try t.expect(c.isPopupOpen(pop));
    try expectNear(156, offsetOf(&rig, "PickPop/Sv/SvMarker")[0]);
    try expectNear(-4, offsetOf(&rig, "PickPop/Sv/SvMarker")[1]);
    // The square spans (20, 100) to (180, 200).
    try c.pointerDown(1, 100, 150);
    const e = take(c, .color_changed).?;
    try t.expectEqual(pop, e.node);
    try t.expectEqual([4]u8{ 128, 64, 64, 255 }, kit.color.unpack(e.index));
    try c.pointerUp(1, 100, 150);
    try t.expectEqual([4]u8{ 128, 64, 64, 255 }, c.colorOf(pop).?);
    try t.expectEqual([4]u8{ 0, 0, 0, 255 }, c.colorOf(rig.id("Pick")).?); // the other picker is its own
    try c.pointerDown(1, 220, 560);
    try t.expect(!c.isPopupOpen(pop));
    try c.pointerUp(1, 220, 560);
    try t.expectEqual([4]u8{ 128, 64, 64, 255 }, c.colorOf(pop).?);
    // Reopened somewhere else, the markers are where the colour says.
    try c.openPopup(pop, .{ .at = .{ 40, 300 } });
    try expectNear(76, offsetOf(&rig, "PickPop/Sv/SvMarker")[0]);
}

test "colour picker: rebind keeps the colour and the palette" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const pick = rig.id("Pick");
    const palette = [_][4]u8{.{ 1, 2, 3, 255 }};
    try c.setPalette(pick, &palette);
    try c.setColor(pick, .{ 50, 100, 150, 200 });
    try c.rebind();
    try t.expectEqual([4]u8{ 50, 100, 150, 200 }, c.colorOf(pick).?);
    try t.expectEqual(@as(?f32, 100), c.value(rig.id("Pick/G")));
    try t.expectEqualStrings("#326496", tint(&rig, "Pick/New"));
    c.clearEvents();
    const p1 = try centre(&rig, "Pick/Palette/p1");
    try rig.click(p1[0], p1[1]);
    try t.expectEqual([4]u8{ 1, 2, 3, 255 }, colorEvent(c, .color_changed).?);
}

// ── allocation ───────────────────────────────────────────────────────────────────────────────

fn churn(rig: *Rig, d: *Data) !void {
    const c = &rig.c;
    // Menus: open, hover, submenus after the delay, keys, a pick, an outside press, a context menu, shortcuts.
    try rig.click(30, 12);
    try c.hover(30, 54);
    try c.hover(30, 114);
    try c.step(0.4);
    try c.hover(170, 134);
    try c.hover(170, 154);
    try c.step(0.4);
    try c.hover(90, 12);
    try c.hover(30, 34);
    try c.pointerDown(1, 200, 500);
    try c.pointerUp(1, 200, 500);
    try rig.click(30, 12);
    try rig.click(30, 134);
    try c.openContextMenu(&d.ctx, 100, 300);
    try c.hover(110, 330);
    try rig.click(110, 350);
    for ([_]kit.Key{ .alt, .down, .down, .down, .right, .down, .right, .left, .escape, .escape, .right, .escape, .escape }) |k| _ = try c.key(k, .{});
    _ = try c.menuChar('f');
    _ = try c.shortcut(.{ .char = 'n' }, .{ .ctrl = true });
    c.clearEvents();
    // Splitters: drags with the limits, keys, a double click.
    var p = try centre(rig, "Outer/Divider");
    try c.hover(p[0], p[1]);
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0] + 40, p[1]);
    try c.pointerMove(1, 0, p[1]);
    try c.pointerUp(1, 0, p[1]);
    for ([_]kit.Key{ .right, .left, .home, .end, .home }) |k| _ = try c.key(k, .{ .shift = k == .left });
    p = try centre(rig, "Outer/Second/Divider");
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0], p[1] + 30);
    try c.pointerUp(1, p[0], p[1] + 30);
    p = try centre(rig, "Outer/Divider");
    try c.step(1);
    try rig.click(p[0], p[1]);
    try c.step(0.1);
    try rig.click(p[0], p[1]);
    p = try centre(rig, "Outer/Divider");
    try c.step(1);
    try rig.click(p[0], p[1]);
    try c.step(0.1);
    try rig.click(p[0], p[1]);
    c.clearEvents();
    // Colour picker: drags on the three areas, fields, hex, palette.
    const pick = rig.id("Pick");
    try c.pointerDown(1, 80, 290);
    try c.pointerMove(1, 100, 260);
    try c.pointerUp(1, 100, 260);
    try c.pointerDown(1, 20, 358);
    try c.pointerMove(1, 120, 358);
    try c.pointerUp(1, 120, 358);
    try c.pointerDown(1, 20, 378);
    try c.pointerUp(1, 120, 378);
    try c.setValue(rig.id("Pick/R"), 33);
    _ = try c.focus(rig.id("Pick/G"));
    _ = try c.key(.up, .{});
    try c.blur();
    _ = try c.setColorHex(pick, "#3366CC");
    _ = try c.setColorHex(pick, "#33669980");
    const p2 = try centre(rig, "Pick/Palette/p2");
    try rig.click(p2[0], p2[1]);
    try c.setColor(pick, .{ 9, 99, 199, 255 });
    c.clearEvents();
}

test "no allocation in menu, splitter and colour picker paths once warm" {
    var counter = std.testing.FailingAllocator.init(t.allocator, .{});
    var rig: Rig = undefined;
    try editorRig(&rig, counter.allocator(), .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    var d: Data = undefined;
    d.init();
    try d.setup(&rig);
    try c.setSplitter(rig.id("Outer"), .{ .value = 0.25, .min_first = 40, .min_second = 60 });
    try c.setSplitter(rig.id("Outer/Second"), .{ .value = 0.5, .min_first = 30, .min_second = 30 });
    const palette = [_][4]u8{ .{ 255, 0, 0, 255 }, .{ 0, 255, 0, 255 } };
    try c.setPalette(rig.id("Pick"), &palette);
    try churn(&rig, &d);
    try churn(&rig, &d);
    const before = counter.alloc_index;
    const bytes = counter.allocated_bytes;
    try churn(&rig, &d);
    try t.expectEqual(before, counter.alloc_index);
    try t.expectEqual(bytes, counter.allocated_bytes);
    try t.expectEqual(@as(usize, 0), c.dropped);
}

test "scroll indicator: sized to the visible share, moved with the scroll offset" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const scroll = rig.id("IScroll");
    try t.expect(shown(&rig, "IScroll/VThumb"));
    // 50 pixels of a 300 pixel content: the indicator is at its smallest size, 16, on a 46 pixel track.
    var thumb = try rectOf(&rig, "IScroll/VThumb");
    try expectNear(16, thumb.h);
    const top = (try rectOf(&rig, "IScroll")).y + 2;
    try expectNear(top, thumb.y);
    try c.scrollTo(scroll, 0, 125);
    thumb = try rectOf(&rig, "IScroll/VThumb");
    try expectNear(top + 15, thumb.y);
    try c.scrollTo(scroll, 0, 250);
    try expectNear(top + 30, (try rectOf(&rig, "IScroll/VThumb")).y);
}

// ── review fixes ──

test "menus: one press outside closes every level, a diagonal move keeps the submenu, a tap on another row closes it" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{ .device = .mouse, .submenu_delay = 0.3 });
    defer rig.deinit();
    const c = &rig.c;
    var d: Data = undefined;
    d.init();
    try d.setup(&rig);
    try rig.click(30, 12);
    try c.hover(30, 114);
    try c.step(0.4);
    try c.hover(170, 154);
    try c.step(0.4);
    try t.expect(open(&rig, "Menu0") and open(&rig, "Menu1") and open(&rig, "Menu2"));
    try c.pointerDown(1, 200, 500);
    try t.expect(!c.isMenuOpen() and !open(&rig, "Menu1") and !open(&rig, "Menu2"));
    try c.pointerUp(1, 200, 500);
    // A diagonal: from Recent to the row below on the way to the submenu; the pointer reaches the submenu in time.
    try rig.click(30, 12);
    try c.hover(30, 114);
    try c.step(0.4);
    try c.hover(30, 134);
    try c.step(0.1);
    try t.expect(open(&rig, "Menu1"));
    try c.hover(170, 114);
    try c.step(1);
    try t.expect(open(&rig, "Menu1"));
    try c.hover(30, 134);
    try c.step(0.4);
    try t.expect(!open(&rig, "Menu1"));
    // A tap on another row of the parent closes the open submenu, whatever the delay.
    try c.hover(30, 114);
    try c.step(0.4);
    try t.expect(open(&rig, "Menu1"));
    c.clearEvents();
    try rig.click(30, 34);
    try t.expectEqual(@as(u32, 1), take(c, .menu_activated).?.index);
    try t.expect(!c.isMenuOpen() and !open(&rig, "Menu1"));
}

test "menu bar: a press, a focus or another popup ends the keyboard session" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    var d: Data = undefined;
    d.init();
    try d.setup(&rig);
    try t.expect(try c.key(.alt, .{}));
    try rig.click(200, 500);
    try t.expect(!try c.menuChar('e'));
    try t.expect(!try c.key(.right, .{}));
    // F10, Down, Escape leave the bar focused; a press on a focus-taking control ends it.
    try t.expect(try c.key(.f10, .{}));
    try t.expect(try c.key(.down, .{}));
    try t.expect(try c.key(.escape, .{}));
    const p = try centre(&rig, "Outer/Divider");
    try rig.click(p[0], p[1]);
    try rig.expectAlpha("Bar/item1", code(base.enabled, base.off));
    _ = try c.key(.right, .{}); // the divider has the keys, not the bar
    try rig.expectAlpha("Bar/item1", code(base.enabled, base.off));
    try rig.expectAlpha("Bar/item2", code(base.enabled, base.off));
    // Programmatic focus takes it too.
    try t.expect(try c.key(.alt, .{}));
    try t.expect(try c.focus(rig.id("Pick/G")));
    try t.expect(!try c.menuChar('e'));
    try rig.expectAlpha("Bar/item1", code(base.enabled, base.off));
    // Alt and F10 do nothing for the bar while another modal popup is open.
    const pop = rig.id("PickPop");
    try c.openPopup(pop, .{ .at = .{ 20, 100 } });
    try t.expect(!try c.key(.alt, .{}));
    try t.expect(!try c.key(.f10, .{}));
    try c.closePopup(pop);
    try rig.expectAlpha("Bar/item1", code(base.enabled, base.off));
    try t.expect(!try c.menuChar('f'));
}

test "menus: a menu that does not fit the popups is refused up front, input never fails" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    var items: [9]Item = undefined;
    for (&items, 0..) |*it, i| it.* = .{ .id = @intCast(i), .label = "x" };
    var ms = [_]Menu{.{ .label = "Long", .items = &items }};
    try c.setMenuPopups(&.{ rig.id("Menu0"), rig.id("Menu1"), rig.id("Menu2") }, 64);
    try t.expectError(error.InvalidValue, c.setMenuBar(rig.id("Bar"), &ms));
    // A submenu too long, or nested deeper than the popups there are.
    var long_sub: [9]Item = @splat(.{ .label = "y" });
    var top = [_]Item{.{ .kind = .submenu, .label = "S", .sub = &long_sub }};
    ms[0].items = &top;
    try t.expectError(error.InvalidValue, c.setMenuBar(rig.id("Bar"), &ms));
    var leaf = [_]Item{.{ .label = "z" }};
    var l3 = [_]Item{.{ .kind = .submenu, .label = "L3", .sub = &leaf }};
    var l2 = [_]Item{.{ .kind = .submenu, .label = "L2", .sub = &l3 }};
    var l1 = [_]Item{.{ .kind = .submenu, .label = "L1", .sub = &l2 }};
    try t.expectError(error.InvalidValue, c.openContextMenu(&l1, 50, 300));
    // A bar set first is checked against the popups given later.
    var rig2: Rig = undefined;
    try editorRig(&rig2, t.allocator, .{});
    defer rig2.deinit();
    ms[0].items = &items;
    try rig2.c.setMenuBar(rig2.id("Bar"), &ms);
    try t.expectError(error.InvalidValue, rig2.c.setMenuPopups(&.{rig2.id("Menu0")}, 64));
    try t.expect(kit.widgets.max_popups >= kit.menus.max_depth + 2);
}

test "menus: a shortcut of an item in a disabled submenu does nothing" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    var d: Data = undefined;
    d.init();
    try d.setup(&rig);
    d.file[4].disabled = true; // Recent
    d.shortcuts[1] = .{ .press = .{ .char = 'r' }, .mods = .{ .ctrl = true }, .id = 11 };
    c.clearEvents();
    try t.expect(try c.shortcut(.{ .char = 'r' }, .{ .ctrl = true }));
    try t.expect(take(c, .menu_activated) == null);
    d.file[4].disabled = false;
    try t.expect(try c.shortcut(.{ .char = 'r' }, .{ .ctrl = true }));
    try t.expectEqual(@as(u32, 11), take(c, .menu_activated).?.index);
}

test "menus: forgetting the bar while a menu is open closes it" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    var d: Data = undefined;
    d.init();
    try d.setup(&rig);
    try rig.click(30, 12);
    try t.expect(c.isMenuOpen());
    try c.forget(rig.id("Bar"));
    try t.expect(!c.isMenuOpen() and !open(&rig, "Menu0"));
}

test "colour: hex digits only, with the four digit form" {
    try t.expect(kit.color.parseHex("+F+F+F") == null);
    try t.expect(kit.color.parseHex("#+1+2+3+4") == null);
    try t.expect(kit.color.parseHex("#-1-2-3") == null);
    try t.expect(kit.color.parseHex("#12 456") == null);
    try t.expectEqual([4]u8{ 0xFF, 0, 0, 0xAA }, kit.color.parseHex("#F00A").?);
    try t.expectEqual([4]u8{ 0x11, 0x22, 0x33, 255 }, kit.color.parseHex("123").?);
    try t.expectEqual([4]u8{ 0xDE, 0xAD, 0xBE, 0xEF }, kit.color.parseHex("DEADBEEF").?);
}

test "colour: registering the ramps twice gives the same ids" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const again = try kit.color.registerRamps(&rig.screen);
    for (std.enums.values(kit.color.Ramp)) |r| try t.expectEqual(rig.screen.textureNamed(kit.color.rampName(r)).?, again.get(r));
}

test "colour: round trip of every 8-bit colour" {
    var bad: usize = 0;
    var r: u32 = 0;
    while (r < 256) : (r += 7) {
        var g: u32 = 0;
        while (g < 256) : (g += 5) {
            var b: u32 = 0;
            while (b < 256) : (b += 3) {
                const rgb: [3]u8 = .{ @intCast(r), @intCast(g), @intCast(b) };
                const h = kit.color.fromRgb(rgb, 0);
                if (!std.mem.eql(u8, &rgb, &kit.color.toRgb(h.h, h.s, h.v))) bad += 1;
            }
        }
    }
    try t.expectEqual(@as(usize, 0), bad);
}

test "splitter: a mirrored row drags and steps the right way round" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    const outer = rig.id("Outer");
    try c.setSplitter(outer, .{ .value = 0.25 });
    rig.screen.setLocale("ar", true, null);
    const f0 = try rectOf(&rig, "Outer/First");
    try t.expect(f0.x > 100); // the first pane is on the right
    const p = try centre(&rig, "Outer/Divider");
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0] - 30, p[1]);
    // The divider follows the pointer to the left: the first pane (on the right) grows.
    try expectNear(f0.w + 30, (try rectOf(&rig, "Outer/First")).w);
    try expectNear(p[0] - 30, (try centre(&rig, "Outer/Divider"))[0]);
    try c.pointerUp(1, p[0] - 30, p[1]);
    const w1 = (try rectOf(&rig, "Outer/First")).w;
    // Left moves the divider left, as it looks: the first pane grows.
    try t.expect(try c.key(.left, .{}));
    try expectNear(w1 + 16, (try rectOf(&rig, "Outer/First")).w);
    try t.expect(try c.key(.right, .{}));
    try expectNear(w1, (try rectOf(&rig, "Outer/First")).w);
}

test "splitter: minimum sizes that do not fit are scaled down, a drag between two clicks is no double click" {
    var rig: Rig = undefined;
    try editorRig(&rig, t.allocator, .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    const outer = rig.id("Outer");
    try c.setSplitter(outer, .{ .value = 0.5, .min_first = 200, .min_second = 200 });
    // 234 pixels for 400 of minimums: both panes keep their share and nothing overflows.
    var a = (try rectOf(&rig, "Outer/First")).w;
    var b = (try rectOf(&rig, "Outer/Second")).w;
    try expectNear(234, a + b);
    const p = try centre(&rig, "Outer/Divider");
    try c.pointerDown(1, p[0], p[1]);
    try c.pointerMove(1, p[0] - 60, p[1]);
    try c.pointerUp(1, p[0] - 60, p[1]);
    a = (try rectOf(&rig, "Outer/First")).w;
    b = (try rectOf(&rig, "Outer/Second")).w;
    try expectNear(234, a + b);
    try expectNear(117, a); // stops at the scaled minimum
    // The space grows: the real minimums apply again.
    try rig.screen.node(outer).set(.w, .{ .px = 600 });
    try c.step(0);
    try c.setSplitter(outer, .{ .value = 0.5, .min_first = 100, .min_second = 100 });
    try t.expectEqual(@as(?kit.panels.Collapsed, .none), c.splitterCollapsed(outer));
    // click, drag, click: the drag clears the first click.
    const q = try centre(&rig, "Outer/Divider");
    try rig.click(q[0], q[1]);
    try c.step(0.05);
    try c.pointerDown(1, q[0], q[1]);
    try c.pointerMove(1, q[0] + 20, q[1]);
    try c.pointerUp(1, q[0] + 20, q[1]);
    try c.step(0.05);
    const r2 = try centre(&rig, "Outer/Divider");
    try rig.click(r2[0], r2[1]);
    try t.expectEqual(@as(?kit.panels.Collapsed, .none), c.splitterCollapsed(outer));
}
