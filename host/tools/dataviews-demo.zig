//! Editor widgets demo (U4e): a tree view of a fake scene of about 5,000 nodes beside a property grid for the selected node
//! (`tools/dataviews/*.ui.zon`). The tree selects (click, Ctrl, Shift, keys), folds, scrolls, renames (F2) and reorders by
//! dragging rows; the grid edits every value kind (check box, int and float number fields, vec2 and rect, a dropdown, a
//! color swatch, an asset pick button, strings, read-only text, a mixed display for a multi selection), with a reset button
//! and tooltips, and its name column is dragged by the divider. The scene is the caller's data: the widgets raise events and
//! this file applies them (a move is a splice of the node array) and calls `setNodes` and `setPropValue` back.
//!
//!   zig build editor-widgets-demo                          a window
//!   zig build editor-widgets-demo -- --shot FILE.png       renders the tree and grid offscreen: FILE.png, FILE-multi.png,
//!                                                          FILE-drag.png and FILE-dropdown.png
//!   zig build editor-widgets-demo -- --check               scripted input with asserts and a bench line; exits non-zero on failure
const std = @import("std");
const host = @import("gk_host");
const kit = @import("gk_ui_controls");
const gpu = host.gpu;
const sdl = host.sdl;
const ui = host.ui;

const Id = ui.host.Id;
const Node = kit.tree.Node;
const Prop = kit.props.Prop;
const Value = kit.props.Value;
const blob = @embedFile("dataviews.uib");
const white_png = @embedFile("white.png");
const canvas: [2]f32 = .{ 1000, 640 };
const usage = "usage: zig build editor-widgets-demo -- [--shot FILE.png] [--check]\n";
const wheel_step: f32 = 56;
const bg: ui.draw.Color = .{ .r = 20, .g = 22, .b = 28, .a = 255 };

// ── the fake scene ───────────────────────────────────────────────────────────────────────────

const SceneKind = enum { world, folder, screen, sprite, text, shape };

/// What the property grid edits: one record per node, moved with it.
const Data = struct {
    kind: SceneKind,
    /// The slot of the node's name and tag text in `Scene.names` and `Scene.tags`.
    slot: u32,
    visible: bool = true,
    layer: i64 = 0,
    pos: [2]f32 = .{ 0, 0 },
    bounds: [4]f32 = .{ 0, 0, 64, 64 },
    rotation: f64 = 0,
    opacity: f64 = 1,
    blend: u32 = 0,
    tint: [4]u8 = .{ 255, 255, 255, 255 },
    sprite: []const u8 = "",
    tag: []const u8 = "",
};

const assets = [_][]const u8{ "", "ui/button.png", "ui/panel.png", "fx/spark.png", "world/tree.png" };
const palette = [_][4]u8{ .{ 255, 255, 255, 255 }, .{ 232, 80, 64, 255 }, .{ 80, 200, 120, 255 }, .{ 80, 140, 240, 255 }, .{ 240, 200, 64, 255 } };
const blend_items = [_][]const u8{ "Normal", "Add", "Multiply", "Screen" };
const name_bytes = 24;
const tag_bytes = 16;

const Scene = struct {
    a: std.mem.Allocator,
    nodes: []Node,
    data: []Data,
    names: [][name_bytes]u8,
    tags: [][tag_bytes]u8,
    /// Scratch of `move`: `tree.planMove`'s arrays and the copies `permute` needs.
    order: []u32,
    aux: []u32,
    depth: []u16,
    tmp_nodes: []Node,
    tmp_data: []Data,

    const folders = 14;
    const screens = 8;
    const per_screen = 24;

    fn init(a: std.mem.Allocator) !Scene {
        const n = 1 + folders * (1 + screens * (1 + per_screen + per_screen / 4 * 3)) + 4;
        var s: Scene = .{
            .a = a,
            .nodes = try a.alloc(Node, n),
            .data = try a.alloc(Data, n),
            .names = try a.alloc([name_bytes]u8, n),
            .tags = try a.alloc([tag_bytes]u8, n),
            .order = try a.alloc(u32, n),
            .aux = try a.alloc(u32, n),
            .depth = try a.alloc(u16, n),
            .tmp_nodes = try a.alloc(Node, n),
            .tmp_data = try a.alloc(Data, n),
        };
        var i: usize = 0;
        s.put(&i, 0, .world, "World", .{});
        s.nodes[0].expanded = true;
        for (0..folders) |f| {
            s.put(&i, 1, .folder, "Folder {d}", .{f});
            for (0..screens) |sc| {
                s.put(&i, 2, .screen, "Screen {d}.{d}", .{ f, sc });
                for (0..per_screen) |k| {
                    const kind: SceneKind = switch (k % 3) {
                        0 => .sprite,
                        1 => .text,
                        else => .shape,
                    };
                    s.put(&i, 3, kind, "{s} {d}", .{ @tagName(kind), k });
                    if (k % 4 == 0) for (0..3) |c| s.put(&i, 4, .sprite, "part {d}", .{c});
                }
            }
        }
        s.put(&i, 0, .folder, "Prefabs", .{});
        for (0..3) |k| s.put(&i, 1, .sprite, "prefab {d}", .{k});
        std.debug.assert(i == n);
        kit.tree.fixChildren(s.nodes);
        return s;
    }

    fn put(s: *Scene, i: *usize, depth: u16, kind: SceneKind, comptime fmt: []const u8, args: anytype) void {
        const at = i.*;
        const name = std.fmt.bufPrint(&s.names[at], fmt, args) catch unreachable;
        s.tags[at] = @splat(0);
        const h = std.hash.Wyhash.hash(7, std.mem.asBytes(&at));
        s.nodes[at] = .{
            .depth = depth,
            .label = name,
            .icon = switch (kind) {
                .world, .folder => 1,
                .screen => 2,
                .sprite, .shape => 3,
                .text => 4,
            },
        };
        s.data[at] = .{
            .kind = kind,
            .slot = @intCast(at),
            .visible = h % 7 != 0,
            .layer = @intCast(h % 4),
            .pos = .{ @floatFromInt(h % 400), @floatFromInt(h / 7 % 300) },
            .bounds = .{ @floatFromInt(h % 100), @floatFromInt(h / 3 % 100), @floatFromInt(32 + h % 96), @floatFromInt(32 + h / 5 % 96) },
            .opacity = 1,
            .blend = @intCast(h % 2),
            .tint = palette[h % palette.len],
            .sprite = assets[h % assets.len],
        };
        i.* += 1;
    }

    fn deinit(s: *Scene) void {
        for ([_][]Node{ s.nodes, s.tmp_nodes }) |x| s.a.free(x);
        for ([_][]Data{ s.data, s.tmp_data }) |x| s.a.free(x);
        for ([_][]u32{ s.order, s.aux }) |x| s.a.free(x);
        s.a.free(s.depth);
        s.a.free(s.names);
        s.a.free(s.tags);
    }

    /// Opens every node that has children (flags only; the tree shows them on `setNodes`).
    fn openAll(s: *Scene) void {
        for (s.nodes) |*n| n.expanded = n.has_children;
    }

    fn rename(s: *Scene, i: usize, text: []const u8) void {
        const slot = &s.names[s.data[i].slot];
        const len = @min(text.len, name_bytes);
        @memcpy(slot[0..len], text[0..len]);
        s.nodes[i].label = slot[0..len];
    }

    fn retag(s: *Scene, i: usize, text: []const u8) void {
        const slot = &s.tags[s.data[i].slot];
        const len = @min(text.len, tag_bytes);
        @memcpy(slot[0..len], text[0..len]);
        s.data[i].tag = slot[0..len];
    }

    /// Moves the selected nodes (with their subtrees, in order) before, after or into `target`, and their data with them:
    /// `tree.planMove` plans it, the two arrays are permuted, `tree.finishMove` fixes depths and children. Returns the new
    /// index of the first moved node, or null when the target is inside a moved subtree.
    fn move(s: *Scene, target: u32, pos: kit.tree.DropPos) ?u32 {
        const scratch: kit.tree.MoveScratch = .{ .order = s.order, .aux = s.aux, .depth = s.depth };
        const plan = kit.tree.planMove(s.nodes, scratch, target, pos) orelse return null;
        const n = s.nodes.len;
        kit.tree.permute(Node, s.nodes, s.tmp_nodes, s.order[0..n]);
        kit.tree.permute(Data, s.data, s.tmp_data, s.order[0..n]);
        kit.tree.finishMove(s.nodes, scratch, plan, pos);
        return plan.first;
    }
};

// ── properties ───────────────────────────────────────────────────────────────────────────────

const P = struct {
    const node_section = 0;
    const name = 1;
    const kind = 2;
    const visible = 3;
    const layer = 4;
    const transform_section = 5;
    const position = 6;
    const bounds = 7;
    const rotation = 8;
    const opacity = 9;
    const look_section = 10;
    const blend = 11;
    const tint = 12;
    const sprite = 13;
    const tag = 14;
    const count = 15;
};

fn initialProps() [P.count]Prop {
    var p: [P.count]Prop = undefined;
    p[P.node_section] = .{ .name = "Node", .kind = .section };
    p[P.name] = .{ .name = "Name", .kind = .string, .desc = "The node name; also F2 in the tree" };
    p[P.kind] = .{ .name = "Kind", .kind = .string, .read_only = true, .desc = "What the node is" };
    p[P.visible] = .{ .name = "Visible", .kind = .bool, .default = .{ .bool = true }, .desc = "Hidden nodes are not drawn" };
    p[P.layer] = .{ .name = "Layer", .kind = .int, .min = 0, .max = 31, .default = .{ .int = 0 }, .desc = "Draw order: scrub or click to type" };
    p[P.transform_section] = .{ .name = "Transform", .kind = .section };
    p[P.position] = .{ .name = "Position", .kind = .vec2, .min = -2000, .max = 2000, .step = 1, .decimals = 0, .default = .{ .vec2 = .{ 0, 0 } }, .desc = "Canvas pixels" };
    p[P.bounds] = .{ .name = "Bounds", .kind = .rect, .min = 0, .max = 4000, .step = 1, .decimals = 0, .desc = "x, y, width and height" };
    p[P.rotation] = .{ .name = "Rotation", .kind = .float, .min = -180, .max = 180, .step = 1, .decimals = 1, .default = .{ .float = 0 }, .desc = "Degrees, Shift scrubs finely" };
    p[P.opacity] = .{ .name = "Opacity", .kind = .float, .min = 0, .max = 1, .step = 0.05, .decimals = 2, .default = .{ .float = 1 }, .desc = "0 is invisible" };
    p[P.look_section] = .{ .name = "Appearance", .kind = .section };
    p[P.blend] = .{ .name = "Blend", .kind = .choice, .items = &blend_items, .default = .{ .choice = 0 }, .desc = "How the node mixes with what is under it" };
    p[P.tint] = .{ .name = "Tint", .kind = .color, .default = .{ .color = .{ 255, 255, 255, 255 } }, .desc = "Click to pick a color" };
    p[P.sprite] = .{ .name = "Sprite", .kind = .asset, .desc = "An image from the project: ... picks one" };
    p[P.tag] = .{ .name = "Tag", .kind = .string, .desc = "A free label for scripts" };
    return p;
}

fn zeroValue(kind: kit.props.Kind) Value {
    return switch (kind) {
        .section => .none,
        .bool => .{ .bool = false },
        .int => .{ .int = 0 },
        .float => .{ .float = 0 },
        .choice => .{ .choice = 0 },
        .string, .asset => .{ .string = "" },
        .color => .{ .color = .{ 0, 0, 0, 0 } },
        .vec2 => .{ .vec2 = .{ 0, 0 } },
        .vec3 => .{ .vec3 = .{ 0, 0, 0 } },
        .rotation => .{ .rotation = kit.props.rotationFromDegrees(.{ 0, 0, 0 }) },
        .rect => .{ .rect = .{ 0, 0, 0, 0 } },
    };
}

fn valueOf(d: *const Data, label: []const u8, i: u32) Value {
    return switch (i) {
        P.name => .{ .string = label },
        P.kind => .{ .string = @tagName(d.kind) },
        P.visible => .{ .bool = d.visible },
        P.layer => .{ .int = d.layer },
        P.position => .{ .vec2 = d.pos },
        P.bounds => .{ .rect = d.bounds },
        P.rotation => .{ .float = d.rotation },
        P.opacity => .{ .float = d.opacity },
        P.blend => .{ .choice = d.blend },
        P.tint => .{ .color = d.tint },
        P.sprite => .{ .string = d.sprite },
        P.tag => .{ .string = d.tag },
        else => .none,
    };
}

/// Applies a property value to a node's data (the name and tag are text the scene owns).
fn store(s: *Scene, at: usize, i: u32, v: Value) void {
    const d = &s.data[at];
    switch (i) {
        P.name => s.rename(at, v.string),
        P.visible => d.visible = v.bool,
        P.layer => d.layer = v.int,
        P.position => d.pos = v.vec2,
        P.bounds => d.bounds = v.rect,
        P.rotation => d.rotation = v.float,
        P.opacity => d.opacity = v.float,
        P.blend => d.blend = v.choice,
        P.tint => d.tint = v.color,
        P.sprite => d.sprite = v.string,
        P.tag => s.retag(at, v.string),
        else => {},
    }
}

// ── options ──────────────────────────────────────────────────────────────────────────────────

const Options = struct {
    shot: ?[]const u8 = null,
    check: bool = false,

    fn parse(args: []const [:0]const u8) !Options {
        var o: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (std.mem.startsWith(u8, args[i], "--gk-")) break;
            if (std.mem.eql(u8, args[i], "--check")) {
                o.check = true;
            } else if (std.mem.eql(u8, args[i], "--shot")) {
                i += 1;
                if (i >= args.len) return error.InvalidArguments;
                o.shot = args[i];
            } else return error.InvalidArguments;
        }
        return o;
    }
};

/// What the overlay editor is editing.
const Editing = union(enum) {
    rename: u32,
    prop: struct { index: u32, field: u32 },
};

const Demo = struct {
    a: std.mem.Allocator,
    io: std.Io,
    engine: *host.text.Engine,
    project: ui.Project,
    screen: ui.Screen,
    controls: kit.Controls,
    scene: Scene,
    props: [P.count]Prop,
    edit: kit.TextInput,
    editing: ?Editing = null,
    tree: Id,
    grid: Id,
    status: Id,
    edit_id: Id,
    popup: Id,
    popup_list: Id,
    /// Counters for the check: events handled, edits committed, drops applied, drops refused.
    events: usize = 0,
    committed: usize = 0,
    drops: usize = 0,
    refused: usize = 0,
    hovered: ?Id = null,

    fn create(a: std.mem.Allocator, io: std.Io, device: kit.controls.Device) !*Demo {
        const d = try a.create(Demo);
        errdefer a.destroy(d);
        d.a = a;
        d.io = io;
        d.editing = null;
        d.events = 0;
        d.committed = 0;
        d.drops = 0;
        d.refused = 0;
        d.hovered = null;
        d.props = initialProps();
        d.engine = try a.create(host.text.Engine);
        errdefer a.destroy(d.engine);
        d.engine.* = try host.text.Engine.init(a, io, .{ .atlas = .{}, .assets = host.text.bundled_assets, .fallback = .none });
        errdefer d.engine.deinit();
        _ = try d.engine.addStyle(.{ .name = "ui", .fonts = host.text.bundled_fonts, .size = 20, .mode = .sdf });
        d.project = try ui.Project.load(a, blob);
        errdefer d.project.deinit();
        d.screen = try d.project.create(a, "Editor", .{ .pixels = canvas, .engine = d.engine.apiEngine() });
        errdefer d.screen.deinit();
        d.status = d.find("Status");
        try d.screen.node(d.status).reserveText(128, null);
        d.scene = try Scene.init(a);
        errdefer d.scene.deinit();
        d.controls = try kit.Controls.init(a, &d.screen, .{ .device = device });
        errdefer d.controls.deinit();
        d.edit_id = d.find("Edit");
        d.edit = try kit.TextInput.init(a, .{
            .screen = &d.screen,
            .value = d.find("Edit/Clip/Value"),
            .field = d.edit_id,
            .caret = d.find("Edit/Clip/Caret"),
            .selection = d.find("Edit/Clip/Selection"),
            .capacity = 64,
        });
        errdefer d.edit.deinit();
        const c = &d.controls;
        d.tree = d.find("Tree");
        d.grid = d.find("Props");
        d.popup = d.find("DropPanel");
        d.popup_list = d.find("DropPanel/List");
        try c.setRows(d.popup_list, "ListRow", .{ .viewport = 150 });
        try c.setRows(d.tree, "TreeRow", .{ .viewport = 520 });
        try c.setRows(d.grid, "PropRow", .{ .viewport = 520 });
        try c.setTooltipNode(d.find("Tip"));
        try c.setNodes(d.tree, d.scene.nodes);
        try d.showSelection();
        c.clearEvents();
        return d;
    }

    fn destroy(d: *Demo) void {
        const a = d.a;
        d.edit.deinit();
        d.controls.deinit();
        d.scene.deinit();
        d.screen.deinit();
        d.project.deinit();
        d.engine.deinit();
        a.destroy(d.engine);
        a.destroy(d);
    }

    fn find(d: *Demo, path: []const u8) Id {
        return d.screen.runtime.find(path) orelse std.debug.panic("editor demo has no node {s}", .{path});
    }

    fn say(d: *Demo, comptime fmt: []const u8, args: anytype) !void {
        var buf: [128]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        try d.screen.node(d.status).set(.text, .{ .literal = line });
    }

    // ── selection and the grid ──

    /// Fills the grid from the selected nodes: a property they differ in is mixed.
    fn showSelection(d: *Demo) !void {
        const c = &d.controls;
        const first = c.nextSelectedNode(d.tree, null);
        for (&d.props, 0..) |*p, i| {
            if (p.kind == .section) continue;
            p.mixed = false;
            p.read_only = first == null or i == P.kind;
            const at = first orelse {
                p.value = zeroValue(p.kind);
                continue;
            };
            p.value = valueOf(&d.scene.data[at], d.scene.nodes[at].label, @intCast(i));
            var other = c.nextSelectedNode(d.tree, at);
            while (other) |o| : (other = c.nextSelectedNode(d.tree, o)) {
                if (!kit.props.eql(p.value, valueOf(&d.scene.data[o], d.scene.nodes[o].label, @intCast(i)))) p.mixed = true;
            }
        }
        try c.setProps(d.grid, &d.props, d.popup);
    }

    /// Applies a property value to every selected node and shows it. `field` is the component of a vec2 or rect that was
    /// edited: only that one is written (the others in `v` belong to the first node and are stale when the property is
    /// mixed); null writes the whole value (a reset).
    fn applyProp(d: *Demo, index: u32, v: Value, field: ?u32) !void {
        const c = &d.controls;
        var at = c.nextSelectedNode(d.tree, null);
        while (at) |i| : (at = c.nextSelectedNode(d.tree, i)) {
            const part: Value = if (field) |f| switch (v) {
                .vec2 => |x| blk: {
                    var cur = d.scene.data[i].pos;
                    cur[f] = x[f];
                    break :blk .{ .vec2 = cur };
                },
                .rect => |x| blk: {
                    var cur = d.scene.data[i].bounds;
                    cur[f] = x[f];
                    break :blk .{ .rect = cur };
                },
                else => v,
            } else v;
            store(&d.scene, i, index, part);
        }
        if (index == P.name) try c.refreshNodes(d.tree);
        try d.updateProp(index);
    }

    /// Shows property `index` from the selected nodes: their value, or a dash when they differ. The text of an edit is
    /// gone once its editor closes, so the data is what is shown.
    fn updateProp(d: *Demo, index: u32) !void {
        const c = &d.controls;
        const first = c.nextSelectedNode(d.tree, null) orelse return;
        const v = valueOf(&d.scene.data[first], d.scene.nodes[first].label, index);
        var mixed = false;
        var other = c.nextSelectedNode(d.tree, first);
        while (other) |o| : (other = c.nextSelectedNode(d.tree, o)) {
            if (!kit.props.eql(v, valueOf(&d.scene.data[o], d.scene.nodes[o].label, index))) mixed = true;
        }
        if (mixed) try c.setPropMixed(d.grid, index) else try c.setPropValue(d.grid, index, v);
    }

    fn beginEdit(d: *Demo, what: Editing) !void {
        const c = &d.controls;
        var initial_buf: [64]u8 = undefined;
        var initial: []const u8 = "";
        var target: Id = undefined;
        switch (what) {
            .rename => |node| {
                target = d.screen.runtime.findFrom(c.treeRowNode(d.tree, node) orelse return, "Label") orelse return;
                initial = d.scene.nodes[node].label;
            },
            .prop => |p| {
                const row = c.propRowNode(d.grid, p.index) orelse return;
                const prop = &d.props[p.index];
                var name_buf: [8]u8 = undefined;
                const part = switch (prop.kind) {
                    .string, .asset => "Text",
                    else => std.fmt.bufPrint(&name_buf, "Num{d}", .{p.field + 1}) catch return,
                };
                target = d.screen.runtime.findFrom(row, part) orelse return;
                initial = switch (prop.value) {
                    .string => |s| s,
                    .int => |v| std.fmt.bufPrint(&initial_buf, "{d}", .{v}) catch "",
                    .float => |v| std.fmt.bufPrint(&initial_buf, "{d}", .{v}) catch "",
                    .vec2 => |v| std.fmt.bufPrint(&initial_buf, "{d}", .{v[p.field]}) catch "",
                    .rect => |v| std.fmt.bufPrint(&initial_buf, "{d}", .{v[p.field]}) catch "",
                    else => return,
                };
            },
        }
        const r = (try d.screen.read(target)).rect;
        const box = d.screen.node(d.edit_id);
        try box.set(.x, r.x);
        try box.set(.y, r.y);
        try box.set(.w, .{ .px = @max(r.w, 80) });
        try box.set(.visible, true);
        d.edit.setValue(initial);
        d.editing = what;
        _ = try c.focus(d.edit_id);
        d.edit.setFocus(true);
        _ = d.edit.key(.select_all, .{});
        try d.say("editing", .{});
    }

    fn endEdit(d: *Demo, commit: bool) !void {
        const what = d.editing orelse return;
        d.editing = null;
        try d.screen.node(d.edit_id).set(.visible, false);
        try d.controls.blur();
        if (!commit) return;
        const text = d.edit.value();
        switch (what) {
            .rename => |node| {
                d.scene.rename(node, text);
                try d.controls.refreshNodes(d.tree);
                try d.showSelection();
                try d.say("renamed to {s}", .{text});
            },
            .prop => |p| {
                const prop = &d.props[p.index];
                switch (prop.kind) {
                    .string => try d.applyProp(p.index, .{ .string = text }, null),
                    // An asset is one of the project assets: it is picked, not typed.
                    .asset => return d.say("pick an asset with the ... button", .{}),
                    else => {
                        const n = std.fmt.parseFloat(f32, text) catch return d.say("not a number: {s}", .{text});
                        const v: Value = switch (prop.value) {
                            .int => .{ .int = @intFromFloat(std.math.clamp(@round(n), prop.min, prop.max)) },
                            .float => .{ .float = std.math.clamp(n, prop.min, prop.max) },
                            .vec2 => |old| blk: {
                                var x = old;
                                x[p.field] = std.math.clamp(n, prop.min, prop.max);
                                break :blk .{ .vec2 = x };
                            },
                            .rect => |old| blk: {
                                var x = old;
                                x[p.field] = std.math.clamp(n, prop.min, prop.max);
                                break :blk .{ .rect = x };
                            },
                            else => return,
                        };
                        try d.applyProp(p.index, v, p.field);
                    },
                }
                d.committed += 1;
                try d.say("{s} set to {s}", .{ prop.name, text });
            },
        }
        try d.showSelection();
    }

    fn applyDrop(d: *Demo, target: u32, pos: kit.tree.DropPos) !void {
        const first = d.scene.move(target, pos) orelse {
            d.refused += 1;
            return;
        };
        d.drops += 1;
        try d.controls.setNodes(d.tree, d.scene.nodes);
        try d.controls.revealNode(d.tree, first);
        try d.say("moved {s} {s} {s}", .{ d.scene.nodes[first].label, @tagName(pos), "target" });
    }

    /// Drains `Controls` and the overlay input. Run it after every input.
    fn handleEvents(d: *Demo) !void {
        const c = &d.controls;
        while (true) {
            if (c.poll()) |e| {
                d.events += 1;
                switch (e.kind) {
                    .focus_changed => if (e.node == d.edit_id) d.edit.setFocus(e.focused),
                    .pressed => if (e.node == d.edit_id) {
                        _ = try d.edit.tap(e.x, e.y);
                    },
                    .selected => if (e.node == d.tree) {
                        try d.showSelection();
                        try d.say("selected {s} ({d} nodes)", .{ d.scene.nodes[e.index].label, c.selectedNodeCount(d.tree) });
                    },
                    .toggled => if (e.node == d.tree) {
                        try d.say("{s} {s}", .{ if (e.checked == true) "opened" else "closed", d.scene.nodes[e.index].label });
                    } else if (e.node == d.grid) try d.say("section {s}", .{d.props[e.index].name}),
                    .activated => try d.say("activated {s}", .{d.scene.nodes[e.index].label}),
                    .rename_request => try d.beginEdit(.{ .rename = e.index }),
                    .drop => try d.applyDrop(e.index, @fromBackingInt(@intCast(e.aux))),
                    .prop_changed => try d.applyProp(e.index, e.prop, e.aux),
                    .prop_committed => {
                        try d.applyProp(e.index, e.prop, e.aux);
                        d.committed += 1;
                        try d.say("{s} committed", .{d.props[e.index].name});
                    },
                    .reset => {
                        try d.applyProp(e.index, d.props[e.index].default.?, null);
                        try d.say("{s} reset", .{d.props[e.index].name});
                    },
                    .edit_request => if (e.node == d.grid) {
                        if (d.props[e.index].kind == .asset) {
                            try d.say("pick an asset with the ... button", .{});
                        } else try d.beginEdit(.{ .prop = .{ .index = e.index, .field = e.aux } });
                    },
                    .color_request => {
                        const cur = d.props[e.index].value.color;
                        var next: usize = 0;
                        for (palette, 0..) |p, i| if (std.mem.eql(u8, &p, &cur)) {
                            next = (i + 1) % palette.len;
                        };
                        try d.applyProp(e.index, .{ .color = palette[next] }, null);
                        try d.say("color request: stand-in picker chose {d}", .{next});
                    },
                    .pick_request => {
                        const cur = d.props[e.index].value.string;
                        var next: usize = 1;
                        for (assets, 0..) |p, i| if (std.mem.eql(u8, p, cur)) {
                            next = (i + 1) % assets.len;
                        };
                        try d.applyProp(e.index, .{ .string = assets[next] }, null);
                        try d.say("asset: {s}", .{assets[next]});
                    },
                    else => {},
                }
                continue;
            }
            if (try d.pollEdit()) continue;
            break;
        }
    }

    fn pollEdit(d: *Demo) !bool {
        const e = d.edit.poll() orelse return false;
        switch (e) {
            .submitted => try d.endEdit(true),
            .canceled => try d.endEdit(false),
            .changed => return true,
        }
        return true;
    }

    // ── input ──

    fn down(d: *Demo, x: f32, y: f32) !void {
        try d.controls.pointerDown(1, x, y);
        try d.handleEvents();
    }

    fn move(d: *Demo, x: f32, y: f32) !void {
        try d.controls.pointerMove(1, x, y);
        try d.handleEvents();
    }

    fn up(d: *Demo, x: f32, y: f32) !void {
        try d.controls.pointerUp(1, x, y);
        try d.handleEvents();
    }

    fn cancel(d: *Demo) !void {
        try d.controls.pointerCancel(1);
        try d.handleEvents();
    }

    fn click(d: *Demo, x: f32, y: f32) !void {
        try d.down(x, y);
        try d.up(x, y);
    }

    fn wheel(d: *Demo, x: f32, y: f32, dx: f32, dy: f32) !void {
        try d.controls.wheel(x, y, -dx * wheel_step, -dy * wheel_step);
        try d.handleEvents();
    }

    fn key(d: *Demo, k: kit.Key, mods: kit.Mods) !void {
        const used = d.edit.key(k, mods);
        if (!used) _ = try d.controls.key(k, mods);
        try d.handleEvents();
    }

    fn step(d: *Demo, dt: f32) !void {
        try d.controls.step(dt);
        try d.edit.step(dt);
        try d.handleEvents();
    }

    fn centreOf(d: *Demo, id: Id) ![2]f32 {
        const r = (try d.screen.read(id)).rect;
        return ui.layout.canvasToDevice(&d.screen.runtime, .{ r.x + r.w / 2, r.y + r.h / 2 });
    }

    /// The centre of a part of the tree row of `node` (it must be visible and in the pool).
    fn treePoint(d: *Demo, node: u32, part: []const u8) ![2]f32 {
        const row = d.controls.treeRowNode(d.tree, node) orelse return error.NodeNotShown;
        return d.centreOf(d.screen.runtime.findFrom(row, part) orelse return error.NoPart);
    }

    fn propPoint(d: *Demo, index: u32, part: []const u8) ![2]f32 {
        const row = d.controls.propRowNode(d.grid, index) orelse return error.PropNotShown;
        return d.centreOf(d.screen.runtime.findFrom(row, part) orelse return error.NoPart);
    }

    fn clickTree(d: *Demo, node: u32, part: []const u8) !void {
        const p = try d.treePoint(node, part);
        try d.click(p[0], p[1]);
    }

    fn clickProp(d: *Demo, index: u32, part: []const u8) !void {
        const p = try d.propPoint(index, part);
        try d.click(p[0], p[1]);
    }

    fn folderIndex(d: *Demo, name: []const u8) u32 {
        for (d.scene.nodes, 0..) |n, i| if (n.depth == 1 and std.mem.eql(u8, n.label, name)) return @intCast(i);
        std.debug.panic("the scene has no {s}", .{name});
    }

    fn setMods(d: *Demo, mods: kit.Mods) void {
        d.controls.setPointerMods(mods);
    }

    /// Opens World, Folder 0 and Screen 0.0 and selects a node, for the first shot.
    fn showcase(d: *Demo, stage: Stage) !void {
        const c = &d.controls;
        switch (stage) {
            .tree => {
                try c.expandNode(d.tree, 1, true);
                try c.expandNode(d.tree, 2, true);
                try c.expandNode(d.tree, 3, true);
                try c.selectNode(d.tree, 3);
                try d.handleEvents();
                const hot = try d.treePoint(5, "Label");
                try c.hover(hot[0], hot[1]);
                try d.step(0.1);
            },
            .multi => {
                try d.clickTree(3, "Label");
                d.setMods(.{ .ctrl = true });
                try d.clickTree(7, "Label");
                d.setMods(.{ .shift = true });
                try d.clickTree(9, "Label");
                d.setMods(.{});
                const p = try d.propPoint(P.position, "Num1");
                try c.hover(p[0], p[1]);
                try d.step(0.7);
            },
            .drag => {
                try d.clickTree(7, "Label");
                const from = try d.treePoint(7, "Label");
                try d.down(from[0], from[1]);
                const to = try d.treePoint(9, "Label");
                try d.move(to[0], to[1] - 9);
            },
            .dropdown => {
                try d.up(0, 0);
                try d.cancel();
                try d.clickTree(7, "Label");
                try d.clickProp(P.blend, "Drop");
                const row = try d.centreOf(c.rowNode(d.popup_list, 2).?);
                try c.hover(row[0], row[1]);
                try d.step(0.1);
            },
        }
        try d.handleEvents();
    }

    const Stage = enum { tree, multi, drag, dropdown };
};

// ── rendering ────────────────────────────────────────────────────────────────────────────────

const Gfx = struct {
    a: std.mem.Allocator,
    textures: []?gpu.Texture,
    layer: [1]gpu.Layer = undefined,
    revision: u64 = 0,

    fn init(a: std.mem.Allocator, demo: *Demo) !Gfx {
        const textures = try a.alloc(?gpu.Texture, demo.screen.runtime.textureTableLen());
        @memset(textures, null);
        return .{ .a = a, .textures = textures };
    }

    fn deinit(g: *Gfx, drawer: *gpu.Drawer) void {
        for (g.textures) |maybe| if (maybe) |texture| drawer.releaseTexture(texture);
        g.a.free(g.textures);
    }

    fn frame(g: *Gfx, drawer: *gpu.Drawer, demo: *Demo) !gpu.Frame {
        const display = try demo.screen.collectPaint(true);
        if (display.changed) g.revision +%= 1;
        var patched = display.patched;
        for (display.list.commands) |cmd| {
            const id = switch (cmd) {
                .quad => |q| q.texture,
                .nine_slice => |q| q.texture,
                else => continue,
            };
            if (id >= g.textures.len) return error.BadTextureId;
            if (g.textures[id] != null) continue;
            g.textures[id] = try drawer.loadImage(white_png, .{});
            g.revision +%= 1;
            patched = null;
        }
        g.layer[0] = .{ .ui = .{
            .commands = display.list.commands,
            .paint_table = display.list.paint_table,
            .mask_table = display.list.mask_table,
            .textures = g.textures,
            .canvas_scale = display.canvas_scale,
            .revision = g.revision,
            .patched = patched,
        } };
        return .{ .layers = &g.layer, .text = .capture(demo.engine.apiEngine()), .clear = bg };
    }
};

fn initOffscreen() !void {
    _ = sdl.SDL_SetHint(sdl.SDL_HINT_VIDEO_DRIVER, sdl.GK_HEADLESS_VIDEO_DRIVER);
    if (!sdl.SDL_Init(sdl.SDL_INIT_VIDEO)) return error.SdlInit;
}

fn stagePath(arena: std.mem.Allocator, path: []const u8, suffix: []const u8) ![]const u8 {
    if (suffix.len == 0) return path;
    const stem = if (std.mem.endsWith(u8, path, ".png")) path[0 .. path.len - 4] else path;
    return std.fmt.allocPrint(arena, "{s}-{s}.png", .{ stem, suffix });
}

fn runShot(init: std.process.Init, path: []const u8) !void {
    try initOffscreen();
    defer sdl.SDL_Quit();
    var device = try gpu.Device.init();
    defer device.deinit();
    var drawer = try gpu.Drawer.init(init.gpa, device, .{});
    defer drawer.deinit();
    var target = try gpu.Offscreen.init(device, @intFromFloat(canvas[0]), @intFromFloat(canvas[1]));
    defer target.deinit();
    const demo = try Demo.create(init.gpa, init.io, .mouse);
    defer demo.destroy();
    var gfx = try Gfx.init(init.gpa, demo);
    defer gfx.deinit(&drawer);
    const stages = [_]struct { Demo.Stage, []const u8 }{ .{ .tree, "" }, .{ .multi, "multi" }, .{ .drag, "drag" }, .{ .dropdown, "dropdown" } };
    for (stages) |stage| {
        try demo.showcase(stage[0]);
        const display = try gfx.frame(&drawer, demo);
        const stats = try drawer.render(target, display);
        try drawer.wait();
        const out = try stagePath(init.arena.allocator(), path, stage[1]);
        if (std.fs.path.dirname(out)) |dir| if (dir.len != 0) try std.Io.Dir.cwd().createDirPath(init.io, dir);
        const path_z = try init.arena.allocator().allocSentinel(u8, out.len, 0);
        @memcpy(path_z, out);
        try target.writePng(init.gpa, path_z);
        std.debug.print("editor-widgets-demo: {d} commands, {d} draws on {s}, wrote {s}\n", .{ display.layers[0].ui.commands.len, stats.draws, device.name(), out });
    }
}

// ── --check ──────────────────────────────────────────────────────────────────────────────────

const Check = struct {
    demo: *Demo,
    passed: usize = 0,
    failed: usize = 0,

    fn expect(c: *Check, ok: bool, comptime fmt: []const u8, args: anytype) void {
        if (ok) {
            c.passed += 1;
        } else {
            c.failed += 1;
            std.debug.print("editor-widgets-demo check FAILED: " ++ fmt ++ "\n", args);
        }
    }

    fn textOf(c: *Check, id: Id) []const u8 {
        return c.demo.screen.runtime.readNode(id).?.p.text.?.str.literal;
    }

    fn partOf(c: *Check, index: u32, name: []const u8) Id {
        return c.demo.screen.runtime.findFrom(c.demo.controls.propRowNode(c.demo.grid, index).?, name).?;
    }

    fn numText(c: *Check, index: u32, field: []const u8) []const u8 {
        return c.textOf(c.demo.screen.runtime.findFrom(c.partOf(index, field), "Value").?);
    }

    fn shown(c: *Check, id: Id) bool {
        return c.demo.screen.runtime.readNode(id).?.p.visible;
    }

    fn status(c: *Check) []const u8 {
        return c.textOf(c.demo.status);
    }

    fn rows(c: *Check) f32 {
        return c.demo.controls.contentHeight(c.demo.tree).? / 28;
    }

    fn data(c: *Check, node: u32) *Data {
        return &c.demo.scene.data[node];
    }

    /// Types `text` into the overlay editor and presses Enter.
    fn type_(c: *Check, text: []const u8) !void {
        const d = c.demo;
        c.expect(d.editing != null and c.shown(d.edit_id), "the overlay editor should be open for {s}", .{text});
        d.edit.insertText(text);
        try d.handleEvents();
        try d.key(.enter, .{});
        c.expect(d.editing == null and !c.shown(d.edit_id), "the overlay editor should close after Enter", .{});
    }

    fn scrub(c: *Check, index: u32, part: []const u8, dx: f32) !void {
        const d = c.demo;
        const p = try d.propPoint(index, part);
        try d.down(p[0], p[1]);
        try d.move(p[0] + dx, p[1]);
        try d.up(p[0] + dx, p[1]);
    }

    /// The tree: folding, keys, selection, scrolling, reveal.
    fn treeScript(c: *Check) !void {
        const d = c.demo;
        const ctl = &d.controls;
        // World is open: its 14 folders and Prefabs show.
        c.expect(c.rows() == 16, "initial rows {d}, wanted 16", .{c.rows()});
        try d.clickTree(1, "Expander");
        c.expect(ctl.isNodeExpanded(d.tree, 1) and c.rows() == 24, "Folder 0 open: {d} rows", .{c.rows()});
        c.expect(ctl.selectedNodeCount(d.tree) == 0, "an expander click selects nothing", .{});
        try d.clickTree(1, "Label");
        c.expect(ctl.activeNode(d.tree) == 1 and std.mem.startsWith(u8, c.status(), "selected Folder 0"), "label click: {s}", .{c.status()});
        try d.key(.down, .{});
        try d.key(.right, .{});
        c.expect(ctl.activeNode(d.tree) == 2 and ctl.isNodeExpanded(d.tree, 2), "Down then Right opens Screen 0.0: active {?d}", .{ctl.activeNode(d.tree)});
        try d.key(.right, .{});
        c.expect(ctl.activeNode(d.tree) == 3, "Right again enters it: {?d}", .{ctl.activeNode(d.tree)});
        try d.key(.left, .{});
        try d.key(.left, .{});
        try d.key(.left, .{});
        c.expect(ctl.activeNode(d.tree) == 1, "Left folds, then walks up: {?d}", .{ctl.activeNode(d.tree)});
        try ctl.expandNode(d.tree, 2, true);
        try d.key(.end, .{});
        c.expect(d.scene.nodes[ctl.activeNode(d.tree).?].depth == 0 and ctl.activeNode(d.tree).? > 4000, "End: the last row", .{});
        try d.key(.home, .{});
        try d.key(.page_down, .{});
        c.expect(ctl.activeNode(d.tree).? > 1 and ctl.scrollOffset(d.tree).?[1] >= 0, "PageDown", .{});
        try d.key(.home, .{});
        // Shift and Ctrl clicks, a double click.
        try d.clickTree(1, "Label");
        d.setMods(.{ .ctrl = true });
        try d.clickTree(3, "Label");
        d.setMods(.{ .shift = true });
        try d.clickTree(8, "Label");
        d.setMods(.{});
        const picked = ctl.selectedNodeCount(d.tree);
        c.expect(picked > 2, "Ctrl then Shift select a range: {d}", .{picked});
        try d.clickTree(3, "Label");
        c.expect(ctl.selectedNodeCount(d.tree) == 1, "a plain click narrows the selection", .{});
        try d.step(0.1);
        try d.clickTree(3, "Label");
        c.expect(std.mem.startsWith(u8, c.status(), "activated"), "double click: {s}", .{c.status()});
        // F2 renames.
        try d.step(1);
        try d.key(.f2, .{});
        try c.type_("Intro");
        c.expect(std.mem.eql(u8, d.scene.nodes[3].label, "Intro"), "renamed: {s}", .{d.scene.nodes[3].label});
        try d.say("tree script", .{});
        // Scroll: the wheel, scrollToNode and revealNode.
        const mid = try d.centreOf(d.tree);
        const before = ctl.scrollOffset(d.tree).?[1];
        try d.wheel(mid[0], mid[1], 0, -3);
        c.expect(ctl.scrollOffset(d.tree).?[1] > before, "the wheel scrolls the tree", .{});
        try ctl.revealNode(d.tree, 2000);
        try d.handleEvents();
        c.expect(ctl.treeRowNode(d.tree, 2000) != null, "revealNode shows node 2000", .{});
        try ctl.scrollToNode(d.tree, 1);
        c.expect(ctl.treeRowNode(d.tree, 1) != null, "scrollToNode", .{});
        try ctl.expandNode(d.tree, 0, false);
        try ctl.expandNode(d.tree, 0, true);
        try ctl.selectNode(d.tree, 0);
        try d.handleEvents();
    }

    /// Edits every value kind of the selected node and resets them.
    fn propsScript(c: *Check) !void {
        const d = c.demo;
        const ctl = &d.controls;
        try ctl.scrollToNode(d.tree, 0);
        try ctl.selectNode(d.tree, 1);
        try d.handleEvents();
        try ctl.expandNode(d.tree, 1, true);
        try d.clickTree(2, "Label");
        const node: u32 = 2;
        c.expect(std.mem.eql(u8, c.textOf(c.partOf(P.name, "Text")), "Screen 0.0"), "Name shows the node", .{});
        c.expect(std.mem.eql(u8, c.textOf(c.partOf(P.kind, "Text")), "screen"), "Kind is read only text", .{});
        c.expect(!c.shown(c.partOf(P.kind, "Reset")) and !c.shown(c.partOf(P.kind, "Num1")), "a read only row has no editor", .{});
        // bool
        const was = c.data(node).visible;
        const committed = d.committed;
        try d.clickProp(P.visible, "Check");
        c.expect(c.data(node).visible != was, "the check box toggles Visible", .{});
        if (c.data(node).visible) try d.clickProp(P.visible, "Check");
        c.expect(!c.data(node).visible and c.shown(c.partOf(P.visible, "Reset")), "Visible off shows its reset", .{});
        try d.clickProp(P.visible, "Reset");
        c.expect(c.data(node).visible and !c.shown(c.partOf(P.visible, "Reset")), "reset restores Visible", .{});
        c.expect(d.committed > committed, "the edits were committed", .{});
        // int and float scrubs, 8 canvas pixels per step.
        c.data(node).layer = 0;
        try d.showSelection();
        try c.scrub(P.layer, "Num1", 24);
        c.expect(c.data(node).layer == 3, "Layer scrubbed to {d}", .{c.data(node).layer});
        c.expect(c.shown(c.partOf(P.layer, "Reset")), "Layer shows its reset", .{});
        try d.clickProp(P.layer, "Reset");
        c.expect(c.data(node).layer == 0, "Layer reset", .{});
        const opacity = c.data(node).opacity;
        try c.scrub(P.opacity, "Num1", -16);
        c.expect(@abs(c.data(node).opacity - (opacity - 0.1)) < 1e-4, "Opacity scrubbed to {d}", .{c.data(node).opacity});
        // vec2 scrub and a rect typed into the overlay editor.
        const x = c.data(node).pos[0];
        try c.scrub(P.position, "Num1", 16);
        c.expect(c.data(node).pos[0] == x + 2, "Position x scrubbed to {d}", .{c.data(node).pos[0]});
        try d.clickProp(P.bounds, "Num3");
        try c.type_("320");
        c.expect(c.data(node).bounds[2] == 320 and std.mem.eql(u8, c.numText(P.bounds, "Num3"), "320"), "Bounds width typed: {d}", .{c.data(node).bounds[2]});
        // enum through the shared popup.
        try d.clickProp(P.blend, "Drop");
        c.expect(ctl.isPopupOpen(d.popup), "the Blend dropdown opens", .{});
        const item = try d.centreOf(ctl.rowNode(d.popup_list, 3).?);
        try d.click(item[0], item[1]);
        c.expect(c.data(node).blend == 3 and !ctl.isPopupOpen(d.popup), "Blend picked Screen: {d}", .{c.data(node).blend});
        c.expect(std.mem.eql(u8, c.textOf(d.screen.runtime.findFrom(c.partOf(P.blend, "Drop"), "Label").?), "Screen"), "the dropdown shows Screen", .{});
        // color and asset requests, strings.
        const tint = c.data(node).tint;
        try d.clickProp(P.tint, "Swatch");
        c.expect(!std.mem.eql(u8, &tint, &c.data(node).tint), "the swatch asked for a color", .{});
        const asset = c.data(node).sprite;
        try d.clickProp(P.sprite, "Pick");
        c.expect(!std.mem.eql(u8, asset, c.data(node).sprite), "the pick button asked for an asset", .{});
        try d.clickProp(P.tag, "Text");
        try c.type_("hero");
        c.expect(std.mem.eql(u8, c.data(node).tag, "hero"), "Tag typed: {s}", .{c.data(node).tag});
        try d.clickProp(P.name, "Text");
        try c.type_("Title");
        c.expect(std.mem.eql(u8, d.scene.nodes[node].label, "Title") and std.mem.eql(u8, c.textOf(d.screen.runtime.findFrom(ctl.treeRowNode(d.tree, node).?, "Label").?), "Title"), "Name typed shows in the tree", .{});
        try d.clickProp(P.kind, "Text");
        c.expect(d.editing == null, "a read only row has no editor", .{});
        // A section header collapses the rows below it.
        const head = try d.propPoint(P.transform_section, "Name");
        try d.click(head[0], head[1]);
        c.expect(ctl.propRowNode(d.grid, P.position) == null and ctl.contentHeight(d.grid).? == 11 * 28, "section collapsed: {d}", .{ctl.contentHeight(d.grid).?});
        try d.click(head[0], head[1]);
        c.expect(ctl.propRowNode(d.grid, P.position) != null, "section opened", .{});
        // The divider moves the name column.
        const div = try d.centreOf(d.find("Props/Divider"));
        try d.down(div[0], div[1]);
        try d.move(div[0] + 40, div[1]);
        try d.up(div[0] + 40, div[1]);
        c.expect(ctl.nameWidth(d.grid).? == 190, "name column {d}", .{ctl.nameWidth(d.grid).?});
        // A multi selection shows a dash where the nodes differ.
        d.setMods(.{ .ctrl = true });
        try d.clickTree(7, "Label");
        d.setMods(.{});
        c.expect(ctl.selectedNodeCount(d.tree) == 2, "two nodes selected", .{});
        c.expect(std.mem.eql(u8, c.textOf(c.partOf(P.name, "Text")), "\u{2014}"), "Name is mixed", .{});
        c.expect(std.mem.eql(u8, c.textOf(c.partOf(P.kind, "Text")), "\u{2014}"), "Kind is mixed: screen and text", .{});
        // An edit applies to both.
        try c.scrub(P.layer, "Num1", 16);
        c.expect(d.scene.data[2].layer == d.scene.data[7].layer, "an edit reaches every selected node", .{});
        // Editing y of a mixed Position writes y only: x stays what each node had.
        const x2 = d.scene.data[2].pos[0];
        const x7 = d.scene.data[7].pos[0];
        try c.scrub(P.position, "Num2", 16);
        c.expect(d.scene.data[2].pos[0] == x2 and d.scene.data[7].pos[0] == x7, "a mixed Position keeps each x", .{});
        c.expect(d.scene.data[2].pos[1] == d.scene.data[7].pos[1], "a mixed Position shares the edited y", .{});
        c.expect(c.shown(c.partOf(P.position, "Num1")) and std.mem.eql(u8, c.numText(P.position, "Num1"), "\u{2014}"), "Position stays mixed after the edit", .{});
        try d.clickTree(2, "Label");
    }

    /// Reparenting by dragging, and a drop that is refused.
    fn dragScript(c: *Check) !void {
        const d = c.demo;
        const ctl = &d.controls;
        try ctl.selectNode(d.tree, null);
        try ctl.expandNode(d.tree, 1, true);
        try ctl.expandNode(d.tree, 2, false);
        try ctl.scrollToNode(d.tree, 0);
        try d.handleEvents();
        const count = d.scene.nodes.len;
        // Folder 0 (node 1) is open with Screen 0.0 (node 2) first. Drag Screen 0.0 onto Folder 1, which follows Folder 0's
        // screens: into.
        const folder1 = d.folderIndex("Folder 1");
        try d.clickTree(2, "Label");
        const from = try d.treePoint(2, "Label");
        const to = try d.treePoint(folder1, "Label");
        try d.down(from[0], from[1]);
        try d.move(from[0], from[1] + 30);
        try d.move(to[0], to[1]);
        const marked = ctl.treeRowNode(d.tree, folder1).?;
        c.expect(c.shown(d.screen.runtime.findFrom(marked, "Mark").?), "the drop target row shows drop_into", .{});
        try d.up(to[0], to[1]);
        c.expect(d.drops == 1, "one move applied: {d}", .{d.drops});
        c.expect(ctl.selectedNodeCount(d.tree) == 1, "only the dragged node stays selected, not its subtree: {d}", .{ctl.selectedNodeCount(d.tree)});
        c.expect(d.scene.nodes.len == count, "the move keeps the node count", .{});
        var screen_at: ?usize = null;
        for (d.scene.nodes, 0..) |n, i| if (std.mem.eql(u8, n.label, "Title")) {
            screen_at = i;
        };
        const at = screen_at orelse return c.expect(false, "the moved node is gone", .{});
        // The moved screen is now Folder 1's first child.
        var parent: usize = at;
        while (parent > 0) {
            parent -= 1;
            if (d.scene.nodes[parent].depth < d.scene.nodes[at].depth) break;
        }
        c.expect(d.scene.nodes[at].depth == 2 and std.mem.eql(u8, d.scene.nodes[parent].label, "Folder 1"), "the screen is under {s}", .{d.scene.nodes[parent].label});
        c.expect(d.scene.nodes[at].selected and ctl.treeRowNode(d.tree, @intCast(at)) != null, "the moved node stays selected and visible", .{});
        // Dropping a folder into its own subtree is refused: no indicator, no event, nothing moves.
        var hash_before: u64 = 0;
        for (d.scene.nodes) |n| hash_before = std.hash.Wyhash.hash(hash_before, n.label);
        try ctl.selectNode(d.tree, 1);
        try d.handleEvents();
        const folder = try d.treePoint(1, "Label");
        const inside = try d.treePoint(2, "Label");
        try d.down(folder[0], folder[1]);
        try d.move(folder[0], folder[1] + 20);
        try d.move(inside[0], inside[1]);
        c.expect(!c.shown(d.screen.runtime.findFrom(ctl.treeRowNode(d.tree, 2).?, "Mark").?) and !c.shown(d.find("Tree/DropLine")), "no indicator inside the dragged subtree", .{});
        try d.up(inside[0], inside[1]);
        var hash_after: u64 = 0;
        for (d.scene.nodes) |n| hash_after = std.hash.Wyhash.hash(hash_after, n.label);
        c.expect(d.drops == 1 and hash_before == hash_after, "a drop into its own subtree changes nothing", .{});
        // Between rows: the drop line shows and the move lands after the target.
        // The move shifted the nodes behind it: find the folders again.
        const folder2 = d.folderIndex("Folder 2");
        try ctl.expandNode(d.tree, d.folderIndex("Folder 1"), false);
        try d.clickTree(1, "Label");
        const a = try d.treePoint(1, "Label");
        const b = try d.treePoint(d.folderIndex("Folder 2"), "Label");
        _ = folder2;
        try d.down(a[0], a[1]);
        try d.move(a[0], a[1] + 30);
        try d.move(b[0], b[1] + 11);
        c.expect(c.shown(d.find("Tree/DropLine")), "the drop line shows between rows", .{});
        try d.up(b[0], b[1] + 11);
        c.expect(d.drops == 2, "second move applied", .{});
        try ctl.selectNode(d.tree, null);
        try d.handleEvents();
    }

    /// Per-frame cost of scrolling the open tree, and of folding a 5,000 node subtree.
    fn bench(c: *Check, counter: *std.testing.FailingAllocator) !void {
        const d = c.demo;
        const ctl = &d.controls;
        d.scene.openAll();
        try ctl.setNodes(d.tree, d.scene.nodes);
        try d.handleEvents();
        const nodes = d.scene.nodes.len;
        const clock = std.Io.Clock.awake;
        const mid = try d.centreOf(d.tree);
        try ctl.scrollToNode(d.tree, 0);
        try d.screen.reserveCommands(16384, 2048);
        // Two passes down the whole tree and back warm the text engine, which caches the layouts of the labels it meets.
        for (0..2) |_| {
            try ctl.scrollToNode(d.tree, 0);
            for (0..2600) |_| {
                try d.wheel(mid[0], mid[1], 0, -1);
                try d.step(1.0 / 60.0);
                _ = try d.screen.collectPaint(true);
            }
            for (0..2600) |_| {
                try d.wheel(mid[0], mid[1], 0, 1);
                try d.step(1.0 / 60.0);
                _ = try d.screen.collectPaint(true);
            }
        }
        try ctl.scrollToNode(d.tree, 0);
        var frames: [600]u64 = undefined;
        const before = counter.allocated_bytes;
        for (&frames) |*ns| {
            const t0 = clock.now(d.io);
            try d.wheel(mid[0], mid[1], 0, -1);
            try d.step(1.0 / 60.0);
            _ = try d.screen.collectPaint(true);
            ns.* = @intCast(t0.durationTo(clock.now(d.io)).toNanoseconds());
        }
        const scroll_bytes = counter.allocated_bytes - before;
        var total: u64 = 0;
        for (frames) |ns| total += ns;
        std.mem.sort(u64, &frames, {}, std.sort.asc(u64));
        const scroll_stats = [3]u64{ frames[300] / 1000, total / frames.len / 1000, frames[570] / 1000 };
        c.expect(scroll_bytes == 0, "scrolling the open tree allocated {d} bytes", .{scroll_bytes});
        // Expand and collapse the whole scene: World holds every other node.
        var fold: [400]u64 = undefined;
        const fold_before = counter.allocated_bytes;
        var rows_open: f32 = 0;
        for (&fold, 0..) |*ns, i| {
            const open = i % 2 == 1;
            const t0 = clock.now(d.io);
            try ctl.expandNode(d.tree, 0, open);
            try d.step(1.0 / 60.0);
            _ = try d.screen.collectPaint(true);
            ns.* = @intCast(t0.durationTo(clock.now(d.io)).toNanoseconds());
            if (open) rows_open = c.rows();
        }
        const fold_bytes = counter.allocated_bytes - fold_before;
        var fold_total: u64 = 0;
        for (fold) |ns| fold_total += ns;
        std.mem.sort(u64, &fold, {}, std.sort.asc(u64));
        c.expect(fold_bytes == 0, "folding the scene allocated {d} bytes", .{fold_bytes});
        c.expect(rows_open > 4000, "the open scene shows {d} rows", .{rows_open});
        std.debug.print("editor-widgets-demo bench: tree of {d} nodes, 600 frames scrolling (wheel, bind, collect paint): median {d} us, mean {d} us, p95 {d} us, {d} bytes allocated; expanding or collapsing the {d} node subtree of World ({d:.0} rows, one pass, collect paint): median {d} us, mean {d} us, p95 {d} us, {d} bytes\n", .{ nodes, scroll_stats[0], scroll_stats[1], scroll_stats[2], scroll_bytes, nodes - 4, rows_open, fold[200] / 1000, fold_total / fold.len / 1000, fold[380] / 1000, fold_bytes });
        // The first half of the loop collapsed; leave World open.
        try ctl.expandNode(d.tree, 0, true);
        try d.handleEvents();
    }

    /// The same inputs without asserts, for the allocation count: pointer, hover, wheel, keys, steps, folding, scrubbing,
    /// popups, tooltips, drags that are refused.
    fn churn(c: *Check) !void {
        const d = c.demo;
        const ctl = &d.controls;
        try ctl.expandNode(d.tree, 0, false);
        try ctl.expandNode(d.tree, 0, true);
        try ctl.scrollToNode(d.tree, 0);
        const mid = try d.centreOf(d.tree);
        for (0..30) |i| {
            try ctl.hover(mid[0], 60 + @as(f32, @floatFromInt(i % 8)) * 28);
            try d.wheel(mid[0], mid[1], 0, -1);
            try d.step(1.0 / 60.0);
        }
        for (0..30) |_| {
            try d.wheel(mid[0], mid[1], 0, 1);
            try d.step(1.0 / 60.0);
        }
        try ctl.scrollToNode(d.tree, 0);
        try ctl.expandNode(d.tree, 1, true);
        try ctl.expandNode(d.tree, 2, true);
        try d.clickTree(1, "Label");
        d.setMods(.{ .shift = true });
        try d.clickTree(3, "Label");
        d.setMods(.{});
        for ([_]kit.Key{ .down, .right, .left, .page_down, .end, .home, .up }) |k| try d.key(k, .{});
        try ctl.expandNode(d.tree, 1, true);
        try ctl.expandNode(d.tree, 2, true);
        try d.clickTree(1, "Expander");
        try d.clickTree(1, "Expander");
        // A drag that lands on its own subtree is refused.
        try d.clickTree(1, "Label");
        const a = try d.treePoint(1, "Label");
        const b = try d.treePoint(2, "Label");
        try d.down(a[0], a[1]);
        try d.move(a[0], a[1] + 14);
        try d.move(b[0], b[1]);
        try d.step(1.0 / 60.0);
        try d.up(b[0], b[1]);
        // Grid: check box, reset, scrub, dropdown, swatch, section, divider, tooltip.
        try d.clickTree(2, "Label");
        try d.clickProp(P.visible, "Check");
        try d.clickProp(P.visible, "Check");
        try c.scrub(P.layer, "Num1", 24);
        try d.clickProp(P.layer, "Reset");
        try c.scrub(P.position, "Num2", 16);
        try c.scrub(P.opacity, "Num1", -16);
        try d.clickProp(P.blend, "Drop");
        const item = try d.centreOf(ctl.rowNode(d.popup_list, 1).?);
        try d.click(item[0], item[1]);
        try d.clickProp(P.tint, "Swatch");
        try d.clickProp(P.sprite, "Pick");
        const head = try d.propPoint(P.look_section, "Name");
        try d.click(head[0], head[1]);
        try d.click(head[0], head[1]);
        const div = try d.centreOf(d.find("Props/Divider"));
        try d.down(div[0], div[1]);
        try d.move(div[0] + 20, div[1]);
        try d.move(div[0], div[1]);
        try d.up(div[0], div[1]);
        const name = try d.propPoint(P.layer, "Name");
        try ctl.hover(name[0], name[1]);
        try d.step(0.6);
        try ctl.hoverLeave();
        try d.clickTree(1, "Label");
        try ctl.selectNode(d.tree, null);
        try d.handleEvents();
    }
};

fn runCheck(init: std.process.Init) !void {
    var counter = std.testing.FailingAllocator.init(init.gpa, .{});
    const demo = try Demo.create(counter.allocator(), init.io, .mouse);
    defer demo.destroy();
    var check: Check = .{ .demo = demo };
    try check.treeScript();
    try check.propsScript();
    try check.dragScript();
    // Warm-up rounds (the text engine grows its caches with the texts it meets), then one counted.
    for (0..4) |_| try check.churn();
    const bytes = counter.allocated_bytes;
    const calls = counter.alloc_index;
    try check.churn();
    const allocated = counter.allocated_bytes - bytes;
    const alloc_calls = counter.alloc_index - calls;
    check.expect(allocated == 0 and alloc_calls == 0, "input allocated {d} bytes in {d} calls", .{ allocated, alloc_calls });
    check.expect(demo.controls.dropped == 0, "{d} events dropped", .{demo.controls.dropped});
    try check.bench(&counter);
    std.debug.print("editor-widgets-demo check: {d} checks passed, {d} failed, {d} events, {d} edits committed, {d} drops, input allocation {d} bytes in {d} calls\n", .{ check.passed, check.failed, demo.events, demo.committed, demo.drops, allocated, alloc_calls });
    if (check.failed != 0) return error.CheckFailed;
}

// ── window ───────────────────────────────────────────────────────────────────────────────────

var window_io: std.Io = undefined;

const Window = struct {
    pub const config: host.app.Config = .{ .title = "GabKit editor widgets", .width = 1000, .height = 640, .hover_and_wheel = true };
    const a = std.heap.c_allocator;

    drawer: gpu.Drawer,
    demo: *Demo,
    gfx: Gfx,
    text_active: bool = false,
    text_area: ?[4]f32 = null,

    pub fn init(w: *Window, ctx: *host.app.Context, _: [][*c]u8) !void {
        w.drawer = try gpu.Drawer.init(a, ctx.device, .{});
        errdefer w.drawer.deinit();
        w.demo = try Demo.create(a, window_io, .mouse);
        errdefer w.demo.destroy();
        w.gfx = try Gfx.init(a, w.demo);
        w.text_active = false;
        w.text_area = null;
        // Scripts (`--gk-script tools/dataviews/smoke.zon`) address nodes by path.
        try ctx.agent.addScreen(null, &w.demo.screen);
    }

    fn view(w: *Window, ctx: *host.app.Context) void {
        w.demo.screen.view = ctx.metrics.apply(&w.demo.screen.runtime);
    }

    fn cursorAt(w: *Window, ctx: *host.app.Context, p: host.input.Vec2) !void {
        const under = try w.demo.controls.controlAt(p.x, p.y);
        const kind = if (under) |id| w.demo.controls.kindOf(id) else null;
        ctx.setCursor(if (kind) |k| switch (k) {
            .text_input => .text,
            .draggable => .move,
            else => .hand,
        } else .arrow);
    }

    pub fn event(w: *Window, ctx: *host.app.Context, e: host.app.Event) !void {
        const d = w.demo;
        w.view(ctx);
        const held = sdl.SDL_GetModState();
        d.controls.setPointerMods(.{ .shift = held & sdl.SDL_KMOD_SHIFT != 0, .ctrl = held & sdl.SDL_KMOD_CTRL != 0 });
        switch (e) {
            .back => ctx.stop = true,
            .pointer_down => |p| try d.down(p.x, p.y),
            .pointer_move => |s| try d.move(s.position.x, s.position.y),
            .pointer_up => |s| try d.up(s.position.x, s.position.y),
            .pointer_cancel => try d.cancel(),
            .hover => |p| {
                try d.controls.hover(p.x, p.y);
                try w.cursorAt(ctx, p);
            },
            .hover_leave => {
                try d.controls.hoverLeave();
                ctx.setCursor(.arrow);
            },
            .wheel => |m| try d.wheel(m.position.x, m.position.y, m.dx, m.dy),
            .text => |bytes| if (d.editing != null) {
                d.edit.insertText(bytes);
                try d.handleEvents();
            },
            .editing => |ed| if (d.editing != null) d.edit.editing(ed.text, ed.start),
            .key => |k| {
                const mapped: kit.Key = switch (k.key) {
                    .left => .left,
                    .right => .right,
                    .home => .home,
                    .end => .end,
                    .backspace => .backspace,
                    .delete => .delete,
                    .enter => .enter,
                    .escape => .escape,
                    .select_all => .select_all,
                    .copy, .paste, .cut => return,
                };
                try d.key(mapped, .{ .shift = k.shift, .ctrl = k.ctrl });
            },
            .sdl => |raw| if (raw.type == sdl.SDL_EVENT_KEY_DOWN) {
                const shift = raw.key.mod & sdl.SDL_KMOD_SHIFT != 0;
                const ctrl = raw.key.mod & sdl.SDL_KMOD_CTRL != 0;
                const mapped: ?kit.Key = switch (raw.key.key) {
                    sdl.SDLK_TAB => .tab,
                    sdl.SDLK_SPACE => .space,
                    sdl.SDLK_UP => .up,
                    sdl.SDLK_DOWN => .down,
                    sdl.SDLK_PAGEUP => .page_up,
                    sdl.SDLK_PAGEDOWN => .page_down,
                    sdl.SDLK_LEFT => .left,
                    sdl.SDLK_RIGHT => .right,
                    sdl.SDLK_RETURN => .enter,
                    sdl.SDLK_ESCAPE => .escape,
                    sdl.SDLK_F2 => .f2,
                    else => null,
                };
                if (mapped) |k| try d.key(k, .{ .shift = shift, .ctrl = ctrl });
            },
            else => {},
        }
        try w.syncText(ctx);
    }

    /// The soft keyboard and IME follow the overlay editor.
    fn syncText(w: *Window, ctx: *host.app.Context) !void {
        const d = w.demo;
        const active = d.editing != null;
        if (!active) {
            if (w.text_active) try ctx.stopText();
            w.text_active = false;
            w.text_area = null;
            return;
        }
        const caret = try d.edit.caretRect();
        const now: [4]f32 = .{ caret.x, caret.y, caret.w, caret.h };
        if (w.text_area) |last| if (std.mem.eql(f32, &last, &now)) return;
        const first = w.text_area == null;
        w.text_area = now;
        const sx = ctx.metrics.window[0] / ctx.metrics.pixels[0];
        const sy = ctx.metrics.window[1] / ctx.metrics.pixels[1];
        const area: sdl.SDL_Rect = .{ .x = @intFromFloat(caret.x * sx), .y = @intFromFloat(caret.y * sy), .w = @intFromFloat(@max(1, caret.w * sx)), .h = @intFromFloat(@max(1, caret.h * sy)) };
        if (first) try ctx.startTextWith(.{ .area = area }) else try ctx.setTextArea(area, 0);
        w.text_active = true;
    }

    pub fn tick(w: *Window, ctx: *host.app.Context, dt: f32) !void {
        try w.demo.step(dt);
        w.view(ctx);
        try w.syncText(ctx);
    }

    pub fn frame(w: *Window, ctx: *host.app.Context, _: f32) !void {
        w.view(ctx);
        const display = try w.gfx.frame(&w.drawer, w.demo);
        _ = w.drawer.present(ctx.window, display) catch |failure| switch (failure) {
            error.SwapchainUnavailable => return,
            else => return failure,
        };
        host.agent.captureFrame(ctx, &w.drawer, display);
    }

    pub fn quit(w: *Window, ctx: *host.app.Context) void {
        ctx.agent.removeScreen(&w.demo.screen);
        w.gfx.deinit(&w.drawer);
        w.demo.destroy();
        w.drawer.deinit();
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        std.debug.print("{s}", .{usage});
        return;
    }
    const opts = Options.parse(args[1..]) catch |err| {
        std.debug.print("{s}", .{usage});
        return err;
    };
    if (opts.check) return runCheck(init) catch |err| {
        std.debug.print("editor-widgets-demo check: {s}\n", .{@errorName(err)});
        return err;
    };
    if (opts.shot) |path| return runShot(init, path);
    window_io = init.io;
    const argv = try arena.allocSentinel([*c]u8, args.len, null);
    for (args, argv) |arg, *ptr| ptr.* = @constCast(arg.ptr);
    const rc = host.app.Callbacks(Window).run(@intCast(argv.len), argv.ptr);
    if (rc != 0) return error.WindowFailed;
}
