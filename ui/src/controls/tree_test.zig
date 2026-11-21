//! Tests of the tree view (U4e) over the `Editors` screen of `testdata/` (520 x 400): the tree is 200 x 200 at (10, 10) with
//! rows of 20 px, so row k of an unscrolled tree is centred at y = 20 + 20 k. Row looks use the alphas of `widgets_test.zig`
//! (100 normal, 110 selected, 120 hot); the expander uses 10 collapsed, 20 expanded and 30 leaf.
const std = @import("std");
const ui = @import("gk_ui");
const kit = @import("gk_ui_controls");
const base = @import("controls_test.zig");
const Rig = base.Rig;
const Node = kit.tree.Node;
const Id = ui.host.Id;
const t = std.testing;

const normal_row: u8 = 100;
const selected_row: u8 = 110;
const collapsed: u8 = 10;
const expanded: u8 = 20;
const leaf: u8 = 30;

/// A fake scene in pre-order: "Scene" (depth 0) with `groups` groups (depth 1), each with `per` items (depth 2), then
/// "Tail A" (a leaf) and "Tail B" with one child, all at the root level.
pub const Scene = struct {
    a: std.mem.Allocator,
    nodes: []Node,
    text: []u8,

    pub fn init(a: std.mem.Allocator, groups: u32, per: u32, open_groups: bool) !Scene {
        const n = 1 + @as(usize, groups) * (1 + per) + 3;
        var s: Scene = .{ .a = a, .nodes = try a.alloc(Node, n), .text = try a.alloc(u8, n * 16) };
        var i: usize = 0;
        s.put(&i, 0, true, "Scene", .{});
        for (0..groups) |g| {
            s.put(&i, 1, true, "Group {d}", .{g});
            s.nodes[i - 1].expanded = open_groups;
            for (0..per) |k| s.put(&i, 2, false, "Item {d}.{d}", .{ g, k });
        }
        s.put(&i, 0, false, "Tail A", .{});
        s.put(&i, 0, true, "Tail B", .{});
        s.put(&i, 1, false, "Tail B1", .{});
        return s;
    }

    fn put(s: *Scene, i: *usize, depth: u16, has_children: bool, comptime fmt: []const u8, args: anytype) void {
        const slot = s.text[i.* * 16 ..][0..16];
        s.nodes[i.*] = .{ .depth = depth, .has_children = has_children, .label = std.fmt.bufPrint(slot, fmt, args) catch unreachable };
        i.* += 1;
    }

    pub fn deinit(s: *Scene) void {
        s.a.free(s.nodes);
        s.a.free(s.text);
    }
};

fn treeRig(rig: *Rig, a: std.mem.Allocator, cfg: kit.controls.Config) !void {
    try rig.initScreen(a, cfg, .{ 520, 400 }, "Editors");
    try rig.c.setRows(rig.id("Tree"), "TreeRow", .{});
}

fn rowY(k: u32) f32 {
    return 20 + 20 * @as(f32, @floatFromInt(k));
}

const label_x: f32 = 120;

fn alphaOf(rig: *Rig, id: Id) u8 {
    return rig.screen.runtime.readNode(id).?.p.alpha;
}

fn child(rig: *Rig, row: Id, name: []const u8) Id {
    return rig.screen.runtime.findFrom(row, name).?;
}

fn rowOf(rig: *Rig, node: u32) Id {
    return rig.c.treeRowNode(rig.id("Tree"), node).?;
}

fn labelOf(rig: *Rig, node: u32) []const u8 {
    return rig.screen.runtime.readNode(child(rig, rowOf(rig, node), "Label")).?.p.text.?.str.literal;
}

fn look(rig: *Rig, node: u32) u8 {
    return alphaOf(rig, rowOf(rig, node));
}

fn expanderAlpha(rig: *Rig, node: u32) u8 {
    return alphaOf(rig, child(rig, rowOf(rig, node), "Expander"));
}

fn indentOf(rig: *Rig, node: u32) f32 {
    return rig.screen.runtime.readNode(child(rig, rowOf(rig, node), "Indent")).?.p.size.w.px;
}

const Seen = struct {
    toggled: u32 = 0,
    selected: u32 = 0,
    last_selected: ?u32 = null,
    activated: ?u32 = null,
    rename: ?u32 = null,
    drops: u32 = 0,
    drop_node: u32 = 0,
    drop_pos: u32 = 0,
    last_toggled: ?u32 = null,
    last_expanded: ?bool = null,
};

fn drain(c: *kit.Controls) Seen {
    var s: Seen = .{};
    while (c.poll()) |e| switch (e.kind) {
        .toggled => {
            s.toggled += 1;
            s.last_toggled = e.index;
            s.last_expanded = e.checked;
        },
        .selected => {
            s.selected += 1;
            s.last_selected = e.index;
        },
        .activated => s.activated = e.index,
        .rename_request => s.rename = e.index,
        .drop => {
            s.drops += 1;
            s.drop_node = e.index;
            s.drop_pos = e.aux;
        },
        else => {},
    };
    return s;
}

fn setup(rig: *Rig, scene: *Scene) !Id {
    try treeRig(rig, t.allocator, .{ .device = .mouse });
    const tree = rig.id("Tree");
    try rig.c.setNodes(tree, scene.nodes);
    _ = try rig.c.focus(tree);
    _ = drain(&rig.c);
    return tree;
}

test "tree view: nodes show as rows with indent, expander state and label; expanding and collapsing by click and keys" {
    var scene = try Scene.init(t.allocator, 20, 4, false);
    defer scene.deinit();
    var rig: Rig = undefined;
    const tree = try setup(&rig, &scene);
    defer rig.deinit();
    const c = &rig.c;
    try t.expectEqual(@as(?kit.controls.Kind, .tree_view), c.kindOf(tree));
    // Only the roots show: Scene, Tail A and Tail B.
    try t.expectEqual(@as(f32, 60), c.contentHeight(tree).?);
    try t.expectEqualStrings("Scene", labelOf(&rig, 0));
    try t.expectEqualStrings("Tail A", labelOf(&rig, 101));
    try t.expectEqual(collapsed, expanderAlpha(&rig, 0));
    try t.expectEqual(leaf, expanderAlpha(&rig, 101));
    try t.expectEqual(@as(f32, 0), indentOf(&rig, 0));
    try t.expectEqual(normal_row, look(&rig, 0));

    // A click on the expander expands without selecting: Scene, its 20 groups, the tail.
    try c.pointerDown(1, 18, rowY(0));
    try c.pointerUp(1, 18, rowY(0));
    const first = drain(c);
    try t.expectEqual(@as(u32, 1), first.toggled);
    try t.expectEqual(@as(?bool, true), first.last_expanded);
    try t.expectEqual(@as(u32, 0), first.selected);
    try t.expectEqual(@as(f32, 23 * 20), c.contentHeight(tree).?);
    try t.expectEqual(expanded, expanderAlpha(&rig, 0));
    try t.expectEqualStrings("Group 0", labelOf(&rig, 1));
    try t.expectEqual(@as(f32, 16), indentOf(&rig, 1));

    // A click on the label selects; Right expands a group, Right again goes to its first child, Left to the parent.
    try rig.click(label_x, rowY(1));
    try t.expectEqual(@as(?u32, 1), drain(c).last_selected);
    try t.expectEqual(selected_row, look(&rig, 1));
    try t.expect(try c.key(.right, .{}));
    try t.expectEqual(@as(f32, 27 * 20), c.contentHeight(tree).?);
    try t.expect(c.isNodeExpanded(tree, 1));
    try t.expectEqualStrings("Item 0.0", labelOf(&rig, 2));
    try t.expectEqual(@as(f32, 32), indentOf(&rig, 2));
    try t.expect(try c.key(.right, .{}));
    try t.expectEqual(@as(?u32, 2), c.activeNode(tree));
    try t.expect(try c.key(.left, .{}));
    try t.expectEqual(@as(?u32, 1), c.activeNode(tree));
    try t.expect(try c.key(.left, .{})); // collapses
    try t.expectEqual(@as(f32, 23 * 20), c.contentHeight(tree).?);
    try t.expect(try c.key(.left, .{})); // collapsed: to the parent
    try t.expectEqual(@as(?u32, 0), c.activeNode(tree));
    _ = drain(c);

    // A selection inside a subtree moves to the node that collapses over it.
    try c.expandNode(tree, 1, true);
    try c.selectNode(tree, 3);
    _ = drain(c);
    try c.pointerDown(1, 10 + 16 + 8, rowY(1));
    try c.pointerUp(1, 10 + 16 + 8, rowY(1));
    const swallowed = drain(c);
    try t.expectEqual(@as(u32, 1), swallowed.toggled);
    try t.expectEqual(@as(?u32, 1), c.activeNode(tree));
    try t.expectEqual(@as(u32, 1), c.selectedNodeCount(tree));
    try t.expect(scene.nodes[1].selected and !scene.nodes[3].selected);
    try t.expectError(error.InvalidValue, c.expandNode(tree, 9999, true));
}

test "tree view: arrow keys, Home, End, page keys and Shift ranges; Enter activates, F2 renames" {
    var scene = try Scene.init(t.allocator, 20, 4, false);
    defer scene.deinit();
    var rig: Rig = undefined;
    const tree = try setup(&rig, &scene);
    defer rig.deinit();
    const c = &rig.c;
    try c.expandNode(tree, 0, true);
    _ = drain(c);
    try t.expect(try c.key(.down, .{}));
    try t.expectEqual(@as(?u32, 0), c.activeNode(tree));
    try t.expect(try c.key(.down, .{}));
    try t.expectEqual(@as(?u32, 1), c.activeNode(tree));
    try t.expectEqual(@as(?u32, 1), drain(c).last_selected);
    try t.expect(try c.key(.end, .{}));
    try t.expectEqual(@as(?u32, 102), c.activeNode(tree)); // Tail B, the last visible
    try t.expect(try c.key(.home, .{}));
    try t.expectEqual(@as(?u32, 0), c.activeNode(tree));
    // PageDown moves by the viewport: ten rows of the 23 are visible.
    try t.expect(try c.key(.page_down, .{}));
    try t.expectEqual(@as(?u32, 46), c.activeNode(tree)); // row 10 is Group 9
    try t.expect(c.scrollOffset(tree).?[1] > 0);
    try t.expect(try c.key(.page_up, .{}));
    try t.expectEqual(@as(?u32, 0), c.activeNode(tree));
    // Shift extends from the anchor.
    try t.expect(try c.key(.down, .{ .shift = true }));
    try t.expect(try c.key(.down, .{ .shift = true }));
    try t.expectEqual(@as(u32, 3), c.selectedNodeCount(tree));
    try t.expectEqual(@as(?u32, 0), c.nextSelectedNode(tree, null));
    try t.expectEqual(@as(?u32, 6), c.nextSelectedNode(tree, 1));
    try t.expectEqual(@as(?u32, null), c.nextSelectedNode(tree, 6));
    try t.expectEqual(selected_row, look(&rig, 6));
    // A plain arrow narrows it again.
    try t.expect(try c.key(.up, .{}));
    try t.expectEqual(@as(u32, 1), c.selectedNodeCount(tree));
    _ = drain(c);
    try t.expect(try c.key(.enter, .{}));
    try t.expectEqual(@as(?u32, 1), drain(c).activated);
    try t.expect(try c.key(.f2, .{}));
    try t.expectEqual(@as(?u32, 1), drain(c).rename);
    // Without the focus the tree takes no keys.
    try c.blur();
    try t.expect(!try c.key(.down, .{}));
}

test "tree view: click, Ctrl and Shift select, a click in a multi selection narrows it, double click activates, slow second click renames" {
    var scene = try Scene.init(t.allocator, 20, 4, false);
    defer scene.deinit();
    var rig: Rig = undefined;
    const tree = try setup(&rig, &scene);
    defer rig.deinit();
    const c = &rig.c;
    try c.expandNode(tree, 0, true);
    _ = drain(c);
    try rig.click(label_x, rowY(2));
    try t.expectEqual(@as(?u32, 6), drain(c).last_selected);
    c.setPointerMods(.{ .ctrl = true });
    try rig.click(label_x, rowY(4));
    c.setPointerMods(.{});
    try t.expectEqual(@as(u32, 2), c.selectedNodeCount(tree));
    c.setPointerMods(.{ .shift = true });
    try rig.click(label_x, rowY(7));
    c.setPointerMods(.{});
    // Shift ranges from the anchor (the Ctrl-clicked row 4) to row 7.
    try t.expectEqual(@as(u32, 4), c.selectedNodeCount(tree));
    try t.expectEqual(selected_row, look(&rig, 21));
    try t.expectEqual(normal_row, look(&rig, 6));
    _ = drain(c);
    // A plain click on a selected row of a multi selection selects only it, on release.
    try rig.click(label_x, rowY(5));
    try t.expectEqual(@as(u32, 1), c.selectedNodeCount(tree));
    try t.expectEqual(@as(?u32, 21), c.activeNode(tree));
    _ = drain(c);

    try rig.click(label_x, rowY(1));
    _ = drain(c);
    try c.step(0.1);
    try rig.click(label_x, rowY(1));
    try t.expectEqual(@as(?u32, 1), drain(c).activated);
    // A third click starts over: it is not another double click.
    try c.step(0.1);
    try rig.click(label_x, rowY(1));
    try t.expectEqual(@as(?u32, null), drain(c).activated);

    // A slow second click on the only selected row asks to rename it.
    try rig.click(label_x, rowY(3));
    _ = drain(c);
    try c.step(0.8);
    try rig.click(label_x, rowY(3));
    const slow = drain(c);
    try t.expectEqual(@as(?u32, 11), slow.rename);
    try t.expectEqual(@as(?u32, null), slow.activated);
    // Too slow is just a click.
    try rig.click(label_x, rowY(3));
    try c.step(3);
    try rig.click(label_x, rowY(3));
    try t.expectEqual(@as(?u32, null), drain(c).rename);
}

test "tree view: revealNode expands the ancestors and scrolls to the node, scrollToNode follows" {
    var scene = try Scene.init(t.allocator, 20, 4, false);
    defer scene.deinit();
    var rig: Rig = undefined;
    const tree = try setup(&rig, &scene);
    defer rig.deinit();
    const c = &rig.c;
    try c.revealNode(tree, 50); // Item 9.3: Scene and Group 9 open
    const seen = drain(c);
    try t.expectEqual(@as(u32, 2), seen.toggled);
    try t.expect(c.isNodeExpanded(tree, 0) and c.isNodeExpanded(tree, 46) and !c.isNodeExpanded(tree, 1));
    // Visible rows: Scene, 20 groups, 4 items, Tail A, Tail B: Item 9.3 is row 14.
    try t.expectEqual(@as(f32, 27 * 20), c.contentHeight(tree).?);
    try t.expectEqual(@as(f32, 14 * 20 + 20 - 200), c.scrollOffset(tree).?[1]);
    try t.expectEqualStrings("Item 9.3", labelOf(&rig, 50));
    try c.scrollToNode(tree, 0);
    try t.expectEqual(@as(f32, 0), c.scrollOffset(tree).?[1]);
    // A hidden node has no row and cannot be selected.
    try t.expect(c.treeRowNode(tree, 2) == null);
    try t.expectError(error.InvalidValue, c.selectNode(tree, 2));
    try c.selectNode(tree, 50);
    try t.expectEqual(selected_row, look(&rig, 50));
    try c.selectNode(tree, null);
    try t.expectEqual(@as(u32, 0), c.selectedNodeCount(tree));
}

fn markShown(rig: *Rig, node: u32) bool {
    return rig.screen.runtime.readNode(child(rig, rowOf(rig, node), "Mark")).?.p.visible;
}

fn lineRect(rig: *Rig) !ui.draw.Rect {
    return (try rig.screen.read(rig.id("Tree/Clip/Inner/DropLine"))).rect;
}

fn lineShown(rig: *Rig) bool {
    return rig.screen.runtime.readNode(rig.id("Tree/Clip/Inner/DropLine")).?.p.visible;
}

test "tree view: dragging a row shows the drop line or the drop-into state and drops with the position; a node cannot go into its own subtree" {
    var scene = try Scene.init(t.allocator, 20, 4, false);
    defer scene.deinit();
    var rig: Rig = undefined;
    const tree = try setup(&rig, &scene);
    defer rig.deinit();
    const c = &rig.c;
    try c.expandNode(tree, 0, true);
    try c.expandNode(tree, 1, true);
    // Rows: 0 Scene, 1 Group 0, 2..5 its items, 6 Group 1 (node 6), 7 Group 2 (node 11), 8 Group 3 (node 16).
    _ = drain(c);

    try c.pointerDown(1, label_x, rowY(2)); // Item 0.0 (node 2)
    try c.pointerMove(1, label_x, rowY(2) + 4); // inside the slop: not a drag yet
    try t.expect(!lineShown(&rig));
    try c.pointerMove(1, label_x, rowY(7)); // the middle of Group 2: into
    try t.expect(markShown(&rig, 11));
    try t.expect(!lineShown(&rig));
    try c.pointerMove(1, label_x, rowY(7) - 8); // the top quarter of Group 2: before it, at its indent
    try t.expect(!markShown(&rig, 11));
    try t.expect(lineShown(&rig));
    const line = try lineRect(&rig);
    try t.expectEqual(@as(f32, 10 + 16), line.x);
    try t.expectEqual(@as(f32, 10 + 7 * 20), line.y + line.h / 2);
    try c.pointerMove(1, label_x, rowY(7) + 8); // the bottom quarter: after
    try t.expectEqual(@as(f32, 10 + 8 * 20), (try lineRect(&rig)).y + 1);
    try c.pointerUp(1, label_x, rowY(7) + 8);
    var seen = drain(c);
    try t.expectEqual(@as(u32, 1), seen.drops);
    try t.expectEqual(@as(u32, 11), seen.drop_node);
    try t.expectEqual(@as(u32, @intFromEnum(kit.tree.DropPos.after)), seen.drop_pos);
    try t.expect(!lineShown(&rig));
    try t.expect(!markShown(&rig, 11));
    try t.expectEqual(@as(?u32, 2), c.nextSelectedNode(tree, null)); // the dragged node is the selection

    // Into: the middle of the row; the release raises one drop.
    try c.pointerDown(1, label_x, rowY(3));
    try c.pointerMove(1, label_x, rowY(8));
    try c.pointerUp(1, label_x, rowY(8));
    seen = drain(c);
    try t.expectEqual(@as(u32, 16), seen.drop_node);
    try t.expectEqual(@as(u32, @intFromEnum(kit.tree.DropPos.into)), seen.drop_pos);

    // Group 0 is selected and open: its own subtree is no target, the others are.
    try rig.click(label_x, rowY(1));
    _ = drain(c);
    try c.pointerDown(1, label_x, rowY(1));
    try c.pointerMove(1, label_x, rowY(3));
    try t.expect(!markShown(&rig, 3) and !lineShown(&rig));
    try c.pointerMove(1, label_x, rowY(3) - 9);
    try t.expect(!lineShown(&rig));
    try c.pointerMove(1, label_x, rowY(1)); // itself
    try t.expect(!markShown(&rig, 1));
    try c.pointerUp(1, label_x, rowY(1));
    try t.expectEqual(@as(u32, 0), drain(c).drops);
    // Outside any row nothing shows either, and a canceled drag drops nothing.
    try c.pointerDown(1, label_x, rowY(1));
    try c.pointerMove(1, label_x, rowY(8));
    try t.expect(markShown(&rig, 16));
    try c.pointerCancel(1);
    try t.expect(!markShown(&rig, 16));
    try t.expectEqual(@as(u32, 0), drain(c).drops);

    // A node that refuses children is dropped before or after, not into.
    scene.nodes[16].no_drop_into = true;
    try rig.click(label_x, rowY(1));
    _ = drain(c);
    try c.pointerDown(1, label_x, rowY(1));
    try c.pointerMove(1, label_x, rowY(8) + 2);
    try t.expect(!markShown(&rig, 16) and lineShown(&rig));
    try c.pointerUp(1, label_x, rowY(8) + 2);
    try t.expectEqual(@as(u32, @intFromEnum(kit.tree.DropPos.after)), drain(c).drop_pos);
}

test "tree view: dragging several selected rows drops them together; a drag near the bottom edge scrolls" {
    var scene = try Scene.init(t.allocator, 20, 4, false);
    defer scene.deinit();
    var rig: Rig = undefined;
    const tree = try setup(&rig, &scene);
    defer rig.deinit();
    const c = &rig.c;
    try c.expandNode(tree, 0, true);
    _ = drain(c);
    try rig.click(label_x, rowY(2));
    c.setPointerMods(.{ .ctrl = true });
    try rig.click(label_x, rowY(3));
    c.setPointerMods(.{});
    _ = drain(c);
    try t.expectEqual(@as(u32, 2), c.selectedNodeCount(tree));
    // The press on a selected row keeps the selection; the drag carries both.
    try c.pointerDown(1, label_x, rowY(3));
    try t.expectEqual(@as(u32, 2), c.selectedNodeCount(tree));
    try c.pointerMove(1, label_x, rowY(1));
    try c.pointerUp(1, label_x, rowY(1));
    const seen = drain(c);
    try t.expectEqual(@as(u32, 1), seen.drops);
    try t.expectEqual(@as(u32, 1), seen.drop_node);
    try t.expectEqual(@as(u32, 2), c.selectedNodeCount(tree));
    try t.expectEqual(@as(?u32, 11), c.nextSelectedNode(tree, c.nextSelectedNode(tree, null)));

    // Near the bottom edge (the clip ends at y = 210) the list scrolls on its own while the pointer rests.
    try c.pointerDown(1, label_x, rowY(1));
    try c.pointerMove(1, label_x, 205);
    try t.expectEqual(@as(f32, 0), c.scrollOffset(tree).?[1]);
    for (0..10) |_| try c.step(0.05);
    try t.expect(c.scrollOffset(tree).?[1] > 100);
    const row = c.visibleRange(tree).?;
    try t.expect(row.first > 0);
    try c.pointerUp(1, label_x, 205);
    _ = drain(c);
    // And back up near the top edge.
    try c.pointerDown(1, label_x, 100);
    try c.pointerMove(1, label_x, 15);
    const before = c.scrollOffset(tree).?[1];
    for (0..10) |_| try c.step(0.05);
    try t.expect(c.scrollOffset(tree).?[1] < before);
    try c.pointerCancel(1);

    // With reorder off a drag is a scroll, as in a plain list.
    try c.setTreeOptions(tree, .{ .reorder = false });
    try c.scrollTo(tree, 0, 0);
    try c.pointerDown(1, label_x, 150);
    try c.pointerMove(1, label_x, 100);
    try c.pointerUp(1, label_x, 100);
    try t.expect(c.scrollOffset(tree).?[1] > 0);
    try t.expectEqual(@as(u32, 0), drain(c).drops);
}

test "tree view: setNodes after the caller moved nodes keeps the flags that travel with them" {
    var scene = try Scene.init(t.allocator, 3, 2, false);
    defer scene.deinit();
    var rig: Rig = undefined;
    const tree = try setup(&rig, &scene);
    defer rig.deinit();
    const c = &rig.c;
    // Scene(0) Group0(1) Item(2) Item(3) Group1(4) Item(5) Item(6) Group2(7) Item(8) Item(9) TailA(10) TailB(11) TailB1(12)
    try c.expandNode(tree, 0, true);
    try c.expandNode(tree, 4, true);
    try c.selectNode(tree, 4);
    try t.expectEqualStrings("Item 1.0", labelOf(&rig, 5));
    // The caller moves Group 1 and its two items in front of Group 0: a rotation of its array.
    std.mem.rotate(Node, scene.nodes[1..7], 3);
    try c.setNodes(tree, scene.nodes);
    try t.expectEqualStrings("Group 1", labelOf(&rig, 1));
    try t.expect(c.isNodeExpanded(tree, 1));
    try t.expectEqual(@as(?u32, 1), c.activeNode(tree));
    try t.expectEqual(@as(?u32, 1), c.nextSelectedNode(tree, null));
    try t.expectEqualStrings("Item 1.0", labelOf(&rig, 2));
    try t.expectEqual(selected_row, look(&rig, 1));
    // Fewer nodes: the capacity stays.
    try c.setNodes(tree, scene.nodes[0..3]);
    try t.expectEqual(@as(f32, 3 * 20), c.contentHeight(tree).?);
}

test "tree view: 10,000 descendants expand and collapse in one pass; navigating and dragging allocate nothing once warm" {
    var scene = try Scene.init(t.allocator, 100, 99, true);
    defer scene.deinit();
    var counter = std.testing.FailingAllocator.init(t.allocator, .{});
    var rig: Rig = undefined;
    try treeRig(&rig, counter.allocator(), .{ .device = .mouse });
    defer rig.deinit();
    const c = &rig.c;
    const tree = rig.id("Tree");
    try c.setNodes(tree, scene.nodes);
    try t.expectEqual(@as(f32, 3 * 20), c.contentHeight(tree).?);
    try c.expandNode(tree, 0, true);
    // Scene, its 10,000 descendants (100 groups with 99 open items each), two tail nodes.
    try t.expectEqual(@as(f32, 10003 * 20), c.contentHeight(tree).?);
    try c.expandNode(tree, 0, false);
    try t.expectEqual(@as(f32, 3 * 20), c.contentHeight(tree).?);
    try c.expandNode(tree, 0, true);
    try c.revealNode(tree, 5000);
    try c.expandNode(tree, 1, false);
    try t.expectEqual(@as(f32, (10003 - 99) * 20), c.contentHeight(tree).?);
    try c.expandNode(tree, 1, true);
    _ = drain(c);

    try churn(&rig, tree);
    try churn(&rig, tree);
    const before = counter.alloc_index;
    const bytes = counter.allocated_bytes;
    try churn(&rig, tree);
    try t.expectEqual(before, counter.alloc_index);
    try t.expectEqual(bytes, counter.allocated_bytes);
    try t.expectEqual(@as(usize, 0), c.dropped);
}

fn churn(rig: *Rig, tree: Id) !void {
    const c = &rig.c;
    try c.expandNode(tree, 0, false);
    try c.expandNode(tree, 0, true);
    try c.scrollTo(tree, 0, 0);
    for (0..40) |i| {
        try c.hover(label_x, rowY(@intCast(i % 9)));
        try c.wheel(label_x, rowY(3), 0, 90);
        try c.step(1.0 / 60.0);
    }
    try c.pointerDown(1, label_x, rowY(2));
    try c.pointerUp(1, label_x, rowY(2));
    c.setPointerMods(.{ .shift = true });
    try c.pointerDown(1, label_x, rowY(5));
    try c.pointerUp(1, label_x, rowY(5));
    c.setPointerMods(.{});
    for ([_]kit.Key{ .down, .down, .right, .right, .left, .page_down, .page_down, .page_up, .end, .home, .f2, .enter, .left, .left, .right }) |k| _ = try c.key(k, .{});
    while (c.poll()) |_| {}
    try c.pointerDown(1, label_x, rowY(1));
    try c.pointerMove(1, label_x, rowY(4));
    try c.pointerMove(1, label_x, rowY(6) - 8);
    try c.pointerMove(1, label_x, 208);
    for (0..10) |_| try c.step(1.0 / 60.0);
    try c.pointerUp(1, label_x, 208);
    try c.pointerDown(1, 10 + 8, rowY(0));
    try c.pointerUp(1, 10 + 8, rowY(0));
    try c.pointerDown(1, 10 + 8, rowY(0));
    try c.pointerUp(1, 10 + 8, rowY(0));
    try c.revealNode(tree, 9000);
    try c.scrollToNode(tree, 1);
    try c.selectNode(tree, 1);
    while (c.poll()) |_| {}
}

// ── review fixes ─────────────────────────────────────────────────────────────────────────────

test "tree view: a drag that starts on an expander or on blank space moves nothing" {
    var scene = try Scene.init(t.allocator, 20, 4, false);
    defer scene.deinit();
    var rig: Rig = undefined;
    const tree = try setup(&rig, &scene);
    defer rig.deinit();
    const c = &rig.c;
    try c.expandNode(tree, 0, true);
    try rig.click(label_x, rowY(2)); // node 6 selected
    _ = drain(c);
    // Pressed on the expander of Group 0 and dragged over other rows: no drop, the selection stays.
    try c.pointerDown(1, 34, rowY(1));
    try c.pointerMove(1, label_x, rowY(5));
    try c.pointerUp(1, label_x, rowY(5));
    var seen = drain(c);
    try t.expectEqual(@as(u32, 0), seen.drops);
    try t.expectEqual(@as(u32, 1), c.selectedNodeCount(tree));
    try t.expectEqual(@as(?u32, 6), c.activeNode(tree));
    try t.expect(!lineShown(&rig));
    // Blank space below the last row, with nothing selected.
    try c.expandNode(tree, 0, false);
    try c.selectNode(tree, null);
    _ = drain(c);
    try c.pointerDown(1, label_x, 160);
    try c.pointerMove(1, label_x, rowY(1));
    try c.pointerUp(1, label_x, rowY(1));
    seen = drain(c);
    try t.expectEqual(@as(u32, 0), seen.drops);
    try t.expectEqual(@as(u32, 0), c.selectedNodeCount(tree));
}

test "tree view: collapsing deselects only the hidden descendants" {
    var scene = try Scene.init(t.allocator, 20, 4, false);
    defer scene.deinit();
    var rig: Rig = undefined;
    const tree = try setup(&rig, &scene);
    defer rig.deinit();
    const c = &rig.c;
    try c.expandNode(tree, 0, true);
    try c.expandNode(tree, 1, true);
    try rig.click(label_x, rowY(2)); // Item 0.0 (node 2)
    c.setPointerMods(.{ .ctrl = true });
    try rig.click(label_x, rowY(7)); // Group 2 (node 11), outside Group 0
    c.setPointerMods(.{});
    try t.expectEqual(@as(u32, 2), c.selectedNodeCount(tree));
    _ = drain(c);
    try c.expandNode(tree, 1, false);
    try t.expect(scene.nodes[1].selected and !scene.nodes[2].selected and scene.nodes[11].selected);
    try t.expectEqual(@as(u32, 2), c.selectedNodeCount(tree));
    // Collapsing the root hides both: the root takes the selection.
    try c.expandNode(tree, 0, false);
    try t.expect(scene.nodes[0].selected and !scene.nodes[1].selected and !scene.nodes[11].selected);
    _ = drain(c);
    // A collapse that hides nothing selected leaves the selection alone.
    try c.expandNode(tree, 0, true);
    try c.expandNode(tree, 1, true);
    try c.expandNode(tree, 1, false);
    try t.expectEqual(@as(?u32, 0), c.nextSelectedNode(tree, null));
    try t.expectEqual(@as(u32, 1), c.selectedNodeCount(tree));
}

test "tree view: a drop below the last row of a subtree takes its level from the pointer; below the last row is after the last root" {
    var scene = try Scene.init(t.allocator, 20, 4, false);
    defer scene.deinit();
    var rig: Rig = undefined;
    const tree = try setup(&rig, &scene);
    defer rig.deinit();
    const c = &rig.c;
    try c.revealNode(tree, 100); // Scene and Group 19 open; Item 19.3 (node 100) is the last row before Tail A
    try c.expandNode(tree, 96, true);
    _ = drain(c);
    try rig.click(label_x, rowY(1)); // select whatever row is there: a collapsed group
    _ = drain(c);
    const row = (try rig.screen.read(rowOf(&rig, 100))).rect;
    const bottom = row.y + row.h - 3; // the bottom quarter of the row
    for ([_]struct { f32, u32 }{ .{ 15, 0 }, .{ 10 + 16 + 3, 96 }, .{ 10 + 32 + 3, 100 } }) |case| {
        try c.pointerDown(1, label_x, rowY(1));
        try c.pointerMove(1, label_x, 100);
        try c.pointerMove(1, case[0], bottom);
        try t.expect(lineShown(&rig));
        try c.pointerUp(1, case[0], bottom);
        const seen = drain(c);
        try t.expectEqual(@as(u32, 1), seen.drops);
        try t.expectEqual(case[1], seen.drop_node);
        try t.expectEqual(@as(u32, @intFromEnum(kit.tree.DropPos.after)), seen.drop_pos);
        // The line sits at the end of the last row, indented as the chosen level.
        try c.pointerDown(1, label_x, rowY(1));
        try c.pointerMove(1, label_x, 100);
        try c.pointerMove(1, case[0], bottom);
        const line = try lineRect(&rig);
        try t.expectEqual(row.y + row.h, line.y + line.h / 2);
        try t.expectEqual(10 + 16 * @as(f32, if (case[1] == 0) 0 else if (case[1] == 96) 1 else 2), line.x);
        try c.pointerCancel(1);
    }
    // Space below the last row of a short tree is after the last root.
    try c.expandNode(tree, 0, false);
    _ = drain(c);
    try c.pointerDown(1, label_x, rowY(0));
    try c.pointerMove(1, label_x, 160);
    try c.pointerUp(1, label_x, 160);
    const seen = drain(c);
    try t.expectEqual(@as(u32, 102), seen.drop_node);
    try t.expectEqual(@as(u32, @intFromEnum(kit.tree.DropPos.after)), seen.drop_pos);
}

test "tree view: after a node that refuses children is after its whole subtree; before and after a selected node are allowed" {
    var scene = try Scene.init(t.allocator, 20, 4, false);
    defer scene.deinit();
    var rig: Rig = undefined;
    const tree = try setup(&rig, &scene);
    defer rig.deinit();
    const c = &rig.c;
    try c.expandNode(tree, 0, true);
    try c.expandNode(tree, 1, true);
    scene.nodes[1].no_drop_into = true;
    _ = drain(c);
    try rig.click(label_x, rowY(7)); // Group 2
    _ = drain(c);
    try c.pointerDown(1, label_x, rowY(7));
    try c.pointerMove(1, label_x, 100);
    try c.pointerMove(1, 40, rowY(1) + 8); // bottom zone of the open Group 0
    try t.expect(lineShown(&rig));
    // Group 0 and its four items are rows 1 to 5: the line is at the bottom of row 5.
    try t.expectEqual(@as(f32, 10 + 6 * 20), (try lineRect(&rig)).y + 1);
    try c.pointerUp(1, 40, rowY(1) + 8);
    var seen = drain(c);
    try t.expectEqual(@as(u32, 1), seen.drop_node);
    try t.expectEqual(@as(u32, @intFromEnum(kit.tree.DropPos.after)), seen.drop_pos);
    // Dropping the selection before a selected root: allowed (the block lands where that root was).
    try rig.click(label_x, rowY(6)); // Group 1 (node 6) and Group 2
    c.setPointerMods(.{ .ctrl = true });
    try rig.click(label_x, rowY(7));
    c.setPointerMods(.{});
    _ = drain(c);
    try c.pointerDown(1, label_x, rowY(7));
    try c.pointerMove(1, label_x, rowY(6) - 8);
    try c.pointerUp(1, label_x, rowY(6) - 8);
    seen = drain(c);
    try t.expectEqual(@as(u32, 1), seen.drops);
    try t.expectEqual(@as(u32, @intFromEnum(kit.tree.DropPos.before)), seen.drop_pos);
}

test "tree view: setNodes during a drag takes the drop line down" {
    var scene = try Scene.init(t.allocator, 20, 4, false);
    defer scene.deinit();
    var rig: Rig = undefined;
    const tree = try setup(&rig, &scene);
    defer rig.deinit();
    const c = &rig.c;
    try c.expandNode(tree, 0, true);
    try rig.click(label_x, rowY(2));
    try c.pointerDown(1, label_x, rowY(2));
    try c.pointerMove(1, label_x, rowY(5) - 8);
    try t.expect(lineShown(&rig));
    try c.setNodes(tree, scene.nodes);
    try t.expect(!lineShown(&rig));
    try c.pointerUp(1, label_x, rowY(5));
    _ = drain(c);
}

test "tree view: rows made after setNodes are prepared, fixed heights only, the drag default follows the device" {
    var scene = try Scene.init(t.allocator, 4, 2, false);
    defer scene.deinit();
    var long: [100]u8 = undefined;
    @memset(&long, 'x');
    scene.nodes[0].label = &long;
    var rig: Rig = undefined;
    try rig.initScreen(t.allocator, .{}, .{ 520, 400 }, "Editors");
    defer rig.deinit();
    const c = &rig.c;
    const tree = rig.id("Tree");
    try c.setNodes(tree, scene.nodes);
    try c.setRows(tree, "TreeRow", .{});
    const ci = kit.lists.listControl(c, tree).?;
    try t.expect(c.list.items[ci].list.label_bytes >= 100);
    try t.expectError(error.InvalidValue, c.setRows(tree, "DRow", .{ .estimate = 20 }));
    // A touch device scrolls on drag; the mouse reorders.
    try c.setRows(tree, "TreeRow", .{});
    try t.expect(!kit.tree.reorders(c, ci));
    var mouse: Rig = undefined;
    try mouse.initScreen(t.allocator, .{ .device = .mouse }, .{ 520, 400 }, "Editors");
    defer mouse.deinit();
    try mouse.c.setNodes(mouse.id("Tree"), scene.nodes);
    try t.expect(kit.tree.reorders(&mouse.c, kit.lists.listControl(&mouse.c, mouse.id("Tree")).?));
}

fn orderOf(nodes: []const Node, out: *[16][]const u8) []const []const u8 {
    for (nodes, 0..) |n, i| out[i] = n.label;
    return out[0..nodes.len];
}

test "tree view: applyMove gathers the selected subtrees before, after or into the target" {
    var scene = try Scene.init(t.allocator, 3, 2, false);
    defer scene.deinit();
    const n = scene.nodes.len;
    const order = try t.allocator.alloc(u32, n);
    defer t.allocator.free(order);
    const aux = try t.allocator.alloc(u32, n);
    defer t.allocator.free(aux);
    const depth = try t.allocator.alloc(u16, n);
    defer t.allocator.free(depth);
    const tmp = try t.allocator.alloc(Node, n);
    defer t.allocator.free(tmp);
    const s: kit.tree.MoveScratch = .{ .order = order, .aux = aux, .depth = depth };
    // Scene(0) Group0(1) Item(2) Item(3) Group1(4) Item(5) Item(6) Group2(7) Item(8) Item(9) TailA(10) TailB(11) TailB1(12)
    scene.nodes[1].selected = true;
    scene.nodes[7].selected = true;
    scene.nodes[2].selected = true; // inside a selected root: not a root itself
    var labels: [16][]const u8 = undefined;
    // Into Tail B: both groups become its first children, in order, with their items.
    try t.expectEqual(@as(?u32, 6), kit.tree.applyMove(scene.nodes, s, tmp, 11, .into));
    const want = [_][]const u8{ "Scene", "Group 1", "Item 1.0", "Item 1.1", "Tail A", "Tail B", "Group 0", "Item 0.0", "Item 0.1", "Group 2", "Item 2.0", "Item 2.1", "Tail B1" };
    const got = orderOf(scene.nodes, &labels);
    for (want, got) |w, g| try t.expectEqualStrings(w, g);
    const depths = [_]u16{ 0, 1, 2, 2, 0, 0, 1, 2, 2, 1, 2, 2, 1 };
    for (depths, scene.nodes) |d, node| try t.expectEqual(d, node.depth);
    try t.expect(scene.nodes[5].expanded and scene.nodes[5].has_children and scene.nodes[1].has_children);

    // A node into its own subtree is refused; a descendant of a moved root too.
    var sc2 = try Scene.init(t.allocator, 3, 2, false);
    defer sc2.deinit();
    sc2.nodes[1].selected = true;
    try t.expectEqual(@as(?u32, null), kit.tree.applyMove(sc2.nodes, s, tmp, 3, .after));
    try t.expectEqual(@as(?u32, null), kit.tree.applyMove(sc2.nodes, s, tmp, 1, .into));
    // Nothing selected: nothing moves. A leaf moved up a level: its depth follows the target.
    sc2.nodes[1].selected = false;
    try t.expectEqual(@as(?u32, null), kit.tree.applyMove(sc2.nodes, s, tmp, 4, .before));
    sc2.nodes[5].selected = true; // Item 1.0
    try t.expectEqual(@as(?u32, 1), kit.tree.applyMove(sc2.nodes, s, tmp, 1, .before));
    try t.expectEqualStrings("Item 1.0", sc2.nodes[1].label);
    try t.expectEqual(@as(u16, 1), sc2.nodes[1].depth);
    try t.expectEqualStrings("Group 0", sc2.nodes[2].label);
    // After a node is after its subtree, as a sibling.
    sc2.nodes[1].selected = true;
    const first = kit.tree.applyMove(sc2.nodes, s, tmp, 2, .after).?;
    try t.expectEqualStrings("Item 1.0", sc2.nodes[first].label);
    try t.expectEqual(@as(u16, 1), sc2.nodes[first].depth);
    try t.expectEqualStrings("Item 0.1", sc2.nodes[first - 1].label);
}

test "tree view: planMove finds the roots by index, so a deeper later root is not part of an earlier one" {
    // R0 A1* C1 D2 B3* E0: moving A and B after E must give both depth 0.
    var nodes = [_]Node{
        .{ .depth = 0, .label = "R" },
        .{ .depth = 1, .label = "A", .selected = true },
        .{ .depth = 1, .label = "C" },
        .{ .depth = 2, .label = "D" },
        .{ .depth = 3, .label = "B", .selected = true },
        .{ .depth = 0, .label = "E" },
    };
    var order: [6]u32 = undefined;
    var aux: [6]u32 = undefined;
    var depth: [6]u16 = undefined;
    var tmp: [6]Node = undefined;
    const s: kit.tree.MoveScratch = .{ .order = &order, .aux = &aux, .depth = &depth };
    const plan = kit.tree.planMove(&nodes, s, 5, .after).?;
    try t.expectEqual(@as(u32, 4), plan.first);
    try t.expectEqual(@as(u32, 3), plan.target);
    kit.tree.permute(Node, &nodes, &tmp, &order);
    kit.tree.finishMove(&nodes, s, plan, .after);
    const want = [_][]const u8{ "R", "C", "D", "E", "A", "B" };
    const depths = [_]u16{ 0, 1, 2, 0, 0, 0 };
    for (want, depths, nodes) |label, d, node| {
        try t.expectEqualStrings(label, node.label);
        try t.expectEqual(d, node.depth);
    }
}

test "tree view: planMove keeps every node once and a valid pre-order, whatever is selected (seeded fuzz)" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rnd = prng.random();
    var order: [12]u32 = undefined;
    var aux: [12]u32 = undefined;
    var depth: [12]u16 = undefined;
    const s: kit.tree.MoveScratch = .{ .order = &order, .aux = &aux, .depth = &depth };
    var moved_runs: u32 = 0;
    for (0..4000) |_| {
        var nodes: [12]Node = undefined;
        for (&nodes, 0..) |*n, i| {
            n.* = .{ .depth = if (i == 0) 0 else rnd.uintAtMost(u16, nodes[i - 1].depth + 1), .selected = rnd.boolean() and rnd.boolean() };
        }
        const target = rnd.uintLessThan(u32, 12);
        const pos: kit.tree.DropPos = @enumFromInt(rnd.uintLessThan(u32, 3));
        const plan = kit.tree.planMove(&nodes, s, target, pos) orelse continue;
        moved_runs += 1;
        // Every old node exactly once, the target where the plan says, depths a valid pre-order.
        var seen: [12]bool = @splat(false);
        for (order) |old| {
            try t.expect(!seen[old]);
            seen[old] = true;
        }
        try t.expectEqual(target, order[plan.target]);
        try t.expectEqual(@as(u16, 0), depth[0]);
        for (depth[1..], 0..) |d, i| try t.expect(d <= depth[i] + 1);
    }
    try t.expect(moved_runs > 500);
}

test "tree view: a reorder default left to the device survives setTreeOptions on touch" {
    var scene = try Scene.init(t.allocator, 20, 4, false);
    defer scene.deinit();
    var rig: Rig = undefined;
    try treeRig(&rig, t.allocator, .{});
    defer rig.deinit();
    const c = &rig.c;
    const tree = rig.id("Tree");
    try c.setNodes(tree, scene.nodes);
    try c.expandNode(tree, 0, true);
    try c.setTreeOptions(tree, .{ .indent = 12 });
    try t.expect(!kit.tree.reorders(c, kit.lists.listControl(c, tree).?));
    try c.pointerDown(1, label_x, 150);
    try c.pointerMove(1, label_x, 100);
    try c.pointerUp(1, label_x, 100);
    try t.expect(c.scrollOffset(tree).?[1] > 0);
    try t.expectEqual(@as(u32, 0), drain(c).drops);
}
