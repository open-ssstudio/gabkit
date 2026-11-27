//! Bindings for the authored editor panels, independent of viewport gestures.
const std = @import("std");
const host = @import("gk_host");
const g3 = @import("gk_scene3d");
const kit = @import("gk_ui_controls");
const model = @import("model.zig");
const importer = @import("importer.zig");
const giz = @import("gizmo.zig");
const Pose = @import("stage.zig").Pose;
const gpu = host.gpu;
const ui = host.ui;
const Id = ui.host.Id;
const A = std.mem.Allocator;
const Prop = kit.props.Prop;
const Value = kit.props.Value;
const Node = kit.tree.Node;

const Tree = struct {
    rows: std.ArrayList(Node) = .empty,
    keys: std.ArrayList(?u32) = .empty,

    fn append(t: *Tree, a: A, row: Node, key: ?u32) !void {
        try t.rows.ensureUnusedCapacity(a, 1);
        try t.keys.append(a, key);
        t.rows.appendAssumeCapacity(row);
    }

    fn get(t: Tree, index: u32) ?u32 {
        return if (index < t.keys.items.len) t.keys.items[index] else null;
    }

    fn deinit(t: *Tree, a: A) void {
        t.rows.deinit(a);
        t.keys.deinit(a);
    }
};

pub const Panels = struct {
    a: A,
    engine: host.text.Engine,
    project: ui.Project,
    screen: ui.Screen,
    controls: kit.Controls,
    textures: []?gpu.Texture,
    layer: [1]gpu.Layer = undefined,
    revision: u64 = 1,
    hierarchy: Id,
    asset_tree: Id,
    console: Id,
    grid: Id,
    popup: Id,
    edit_node: Id,
    view_node: Id,
    snap_nodes: [3]Id,
    objects: Tree = .{},
    files: Tree = .{},
    props: [8]Prop = undefined,
    text: kit.TextInput,
    editing: ?Edit = null,
    log: std.ArrayList([]const u8) = .empty,
    rotation_hints: std.AutoHashMapUnmanaged(model.Id, RotationHint) = .empty,

    const RotationHint = struct { quaternion: [4]f32, degrees: [3]f32 };
    const max_console_lines = 512;

    const Edit = union(enum) {
        name: model.Id,
        prop: struct { index: u32, field: u32 },
        snap: usize,
    };
    pub const position = 2;
    pub const rotation = 3;
    pub const scale = 4;
    pub const clip_index = 7;

    pub fn init(p: *Panels, a: A, io: std.Io, drawer: *gpu.Drawer, pixels: [2]f32) !void {
        p.* = .{
            .a = a,
            .engine = try host.text.Engine.init(a, io, .{ .atlas = .{}, .assets = host.text.bundled_assets, .fallback = .none }),
            .project = undefined,
            .screen = undefined,
            .controls = undefined,
            .textures = undefined,
            .hierarchy = undefined,
            .asset_tree = undefined,
            .console = undefined,
            .grid = undefined,
            .popup = undefined,
            .edit_node = undefined,
            .view_node = undefined,
            .snap_nodes = undefined,
            .text = undefined,
        };
        errdefer p.engine.deinit();
        _ = try p.engine.addStyle(.{ .name = "ui", .fonts = host.text.bundled_fonts, .size = 15, .mode = .sdf });
        p.project = try ui.Project.load(a, @embedFile("scene-edit.uib"));
        errdefer p.project.deinit();
        p.screen = try p.project.create(a, "SceneEdit", .{ .pixels = pixels, .engine = p.engine.apiEngine() });
        errdefer p.screen.deinit();
        p.controls = try kit.Controls.init(a, &p.screen, .{ .device = .mouse });
        errdefer p.controls.deinit();
        p.hierarchy = p.find("Workspace/Left/Hierarchy/Tree");
        p.asset_tree = p.find("Workspace/Left/Assets/Tree");
        p.console = p.find("Workspace/Center/Console/Lines");
        p.grid = p.find("Workspace/Inspector/Grid");
        p.view_node = p.find("Workspace/Center/Viewport");
        p.popup = p.find("DropPop");
        p.edit_node = p.find("Editor");
        p.snap_nodes = .{ p.find("Toolbar/MoveStep"), p.find("Toolbar/RotateStep"), p.find("Toolbar/ScaleStep") };
        p.text = try kit.TextInput.init(a, .{
            .screen = &p.screen,
            .field = p.edit_node,
            .value = p.find("Editor/Clip/Value"),
            .caret = p.find("Editor/Clip/Caret"),
            .selection = p.find("Editor/Clip/Selection"),
            .capacity = 512,
        });
        errdefer p.text.deinit();
        try p.log.ensureTotalCapacity(a, max_console_lines);
        errdefer p.log.deinit(a);
        const c = &p.controls;
        try c.setRows(p.hierarchy, "EdTreeRow", .{ .viewport = 330 });
        try c.setRows(p.asset_tree, "EdTreeRow", .{ .viewport = 460 });
        try c.setRows(p.console, "SceneConsoleRow", .{ .estimate = 20, .min_row_height = 14 });
        try c.setTreeOptions(p.hierarchy, .{ .indent = 13, .reorder = true });
        try c.setTreeOptions(p.asset_tree, .{ .indent = 13, .reorder = true });
        try c.setRows(p.grid, "ScenePropRow", .{ .viewport = 186 });
        try c.setRows(p.find("DropPop/List"), "EkListRow", .{ .viewport = 168 });
        for (p.snap_nodes, [3]f32{ 0.25, 15, 0.1 }, 0..) |id, starting, i| {
            try c.setDecimals(id, if (i == 1) 1 else 2);
            try c.setRange(id, 0.01, if (i == 1) 360 else 100, if (i == 1) 0.1 else 0.01);
            try c.setValue(id, starting);
        }
        c.clearEvents();
        p.textures = try a.alloc(?gpu.Texture, p.screen.runtime.textureTableLen());
        errdefer a.free(p.textures);
        @memset(p.textures, null);
        errdefer for (p.textures) |maybe| if (maybe) |texture| drawer.releaseTexture(texture);
        // Some textless states and the virtual tree rows are only visible after the first interaction.
        for (0..p.textures.len) |i| {
            if (p.textures[i] != null) continue;
            try p.loadTexture(drawer, @intCast(i));
        }
    }

    fn loadTexture(p: *Panels, drawer: *gpu.Drawer, id: ui.draw.TextureId) !void {
        if (id >= p.screen.runtime.model.textures.len) return;
        const name = p.screen.runtime.model.textures[id].path;
        const png = if (std.mem.eql(u8, name, "white.png")) @embedFile("white.png") else if (std.mem.eql(u8, name, "icons.png")) @embedFile("icons.png") else return error.UnknownSkinTexture;
        p.textures[id] = try drawer.loadImage(png, .{});
    }

    pub fn deinit(p: *Panels, drawer: *gpu.Drawer) void {
        for (p.textures) |maybe| if (maybe) |t| drawer.releaseTexture(t);
        p.a.free(p.textures);
        p.objects.deinit(p.a);
        p.files.deinit(p.a);
        for (p.log.items) |line| p.a.free(line);
        p.log.deinit(p.a);
        p.rotation_hints.deinit(p.a);
        p.text.deinit();
        p.controls.deinit();
        p.screen.deinit();
        p.project.deinit();
        p.engine.deinit();
    }

    pub fn find(p: *const Panels, path: []const u8) Id {
        return p.screen.runtime.find(path) orelse std.debug.panic("scene editor UI has no node '{s}'", .{path});
    }

    fn label(p: *Panels, path: []const u8, value: []const u8) !void {
        try p.screen.node(p.find(path)).set(.text, .{ .literal = value });
    }

    pub fn say(p: *Panels, comptime format: []const u8, args: anytype) !void {
        const formatted = try std.fmt.allocPrint(p.a, format, args);
        defer p.a.free(formatted);
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, formatted, "\r\n"), '\n');
        while (lines.next()) |part| {
            const line = try p.a.dupe(u8, std.mem.trimEnd(u8, part, "\r"));
            if (p.log.items.len == max_console_lines) p.a.free(p.log.orderedRemove(0));
            p.log.appendAssumeCapacity(line);
        }
        try p.controls.setItems(p.console, p.log.items);
        try p.controls.scrollToIndex(p.console, @intCast(p.log.items.len - 1));
    }

    pub fn scrollConsole(p: *Panels, point: [2]f32, delta: f32) !bool {
        if (!(try p.contains(p.console, point))) return false;
        try p.controls.wheel(point[0], point[1], 0, delta);
        return true;
    }

    fn deviceRect(p: *Panels, id: Id) !g3.Viewport {
        const r = (try p.screen.read(id)).rect;
        const tl = ui.layout.canvasToDevice(&p.screen.runtime, .{ r.x, r.y });
        const br = ui.layout.canvasToDevice(&p.screen.runtime, .{ r.x + r.w, r.y + r.h });
        return .{ .x = tl[0], .y = tl[1], .width = br[0] - tl[0], .height = br[1] - tl[1] };
    }

    pub fn viewport(p: *Panels) !g3.Viewport {
        return p.deviceRect(p.view_node);
    }

    pub fn contains(p: *Panels, id: Id, point: [2]f32) !bool {
        const r = try p.deviceRect(id);
        return point[0] >= r.x and point[1] >= r.y and point[0] < r.x + r.width and point[1] < r.y + r.height;
    }

    pub fn assetAtPoint(p: *Panels, point: [2]f32) !?usize {
        if (p.controls.isPopupOpen(p.popup) or !(try p.contains(p.asset_tree, point))) return null;
        for (p.files.keys.items, 0..) |key, i| {
            const index = key orelse continue;
            const row = p.controls.treeRowNode(p.asset_tree, @intCast(i)) orelse continue;
            if (try p.contains(row, point)) return index;
        }
        return null;
    }

    pub fn assets(p: *Panels, catalog: *const importer.Catalog, roots: []const []const u8) !void {
        for (roots, 0..) |root, root_index| {
            const basename = std.fs.path.basename(root);
            try p.files.append(p.a, .{ .label = if (basename.len == 0) root else basename, .icon = 1, .expanded = true }, null);
            var previous: std.ArrayList([]const u8) = .empty;
            defer previous.deinit(p.a);
            for (catalog.files.items, 0..) |file, i| {
                if (file.root != root_index) continue;
                var parts = std.mem.splitScalar(u8, file.relative, '/');
                var depth: usize = 0;
                while (parts.next()) |part| : (depth += 1) {
                    if (parts.peek() == null) {
                        try p.files.append(p.a, .{ .label = part, .depth = @intCast(depth + 1), .icon = 2 }, @intCast(i));
                        break;
                    }
                    if (depth >= previous.items.len or !std.mem.eql(u8, part, previous.items[depth])) {
                        previous.shrinkRetainingCapacity(depth);
                        try previous.append(p.a, part);
                        try p.files.append(p.a, .{ .label = part, .depth = @intCast(depth + 1), .icon = 1, .expanded = depth == 0 }, null);
                    }
                }
                previous.shrinkRetainingCapacity(depth);
            }
        }
        kit.tree.fixChildren(p.files.rows.items);
        try p.controls.setNodes(p.asset_tree, p.files.rows.items);
    }

    fn appendChildren(p: *Panels, m: *const model.Model, parent: ?model.Id, depth: u16, collapsed: *const std.AutoHashMapUnmanaged(model.Id, void)) !void {
        for (m.objects.items) |slot| {
            const obj = slot orelse continue;
            if (obj.parent != parent) continue;
            try p.objects.append(p.a, .{
                .depth = depth,
                .label = obj.name,
                .icon = 3,
                .expanded = !collapsed.contains(obj.id),
                .selected = m.selection == obj.id,
            }, obj.id);
            try p.appendChildren(m, obj.id, depth + 1, collapsed);
        }
    }

    pub fn structure(p: *Panels, m: *const model.Model) !void {
        var collapsed: std.AutoHashMapUnmanaged(model.Id, void) = .empty;
        defer collapsed.deinit(p.a);
        for (p.objects.rows.items, p.objects.keys.items) |row, key|
            if (key != null and row.has_children and !row.expanded) try collapsed.put(p.a, key.?, {});
        p.objects.rows.clearRetainingCapacity();
        p.objects.keys.clearRetainingCapacity();
        try p.objects.append(p.a, .{ .label = "Scene", .icon = 1, .expanded = true }, null);
        try p.appendChildren(m, null, 1, &collapsed);
        kit.tree.fixChildren(p.objects.rows.items);
        try p.controls.setNodes(p.hierarchy, p.objects.rows.items);
        try p.selectObject(m.selection);
    }

    pub fn selectObject(p: *Panels, selected: ?model.Id) !void {
        if (selected) |id| for (p.objects.keys.items, 0..) |key, row| {
            if (key == id) {
                try p.controls.revealNode(p.hierarchy, @intCast(row));
                try p.controls.selectNode(p.hierarchy, @intCast(row));
                return;
            }
        };
        try p.controls.selectNode(p.hierarchy, null);
    }

    pub fn objectAt(p: *const Panels, index: u32) ?model.Id {
        return p.objects.get(index);
    }

    pub fn assetAt(p: *const Panels, index: u32) ?usize {
        return @as(usize, p.files.get(index) orelse return null);
    }

    fn xyz(v: g3.Vec3) [3]f32 {
        return .{ v.x, v.y, v.z };
    }

    fn xyzw(q: g3.Quat) [4]f32 {
        return .{ q.x, q.y, q.z, q.w };
    }

    pub fn inspector(p: *Panels, obj: ?model.Object, relative_path: ?[]const u8, preview: ?[]const u8, pose: ?*const Pose) !void {
        const path = relative_path orelse preview orelse "";
        const obj_trs = if (obj) |o| o.transform else g3.Trs.identity;
        const name = if (obj) |o| o.name else if (preview) |r| std.fs.path.basename(r) else "";
        try p.label("Workspace/Inspector/Hint", if (obj != null) "Scene object" else if (preview != null) "Asset preview" else "Select an object or asset");
        p.props = .{
            .{ .kind = .string, .name = "Name", .value = .{ .string = name }, .read_only = obj == null },
            .{ .kind = .section, .name = "Transform" },
            .{ .kind = .vec3, .name = "Position", .value = .{ .vec3 = xyz(obj_trs.translation) }, .min = -10000, .max = 10000, .step = 0.05, .decimals = 2 },
            .{ .kind = .rotation, .name = "Rotation °", .value = .{ .rotation = xyzw(obj_trs.rotation) }, .rotation_hint = if (obj) |o| try p.rotationHint(o.id, obj_trs.rotation) else null, .min = -180, .max = 180, .step = 1, .decimals = 1 },
            .{ .kind = .vec3, .name = "Scale", .value = .{ .vec3 = xyz(obj_trs.scale) }, .min = -10000, .max = 10000, .step = 0.05, .decimals = 2 },
            .{ .kind = .section, .name = "Mesh" },
            .{ .kind = .asset, .name = "Asset path", .value = .{ .string = path }, .read_only = true },
            .{ .kind = .choice, .name = "Clip", .value = .{ .choice = if (pose) |x| @intCast(x.clip) else 0 }, .items = if (pose) |x| x.items else &.{} },
        };
        const show_anim = pose != null and pose.?.items.len > 0;
        try p.screen.node(p.find("Workspace/Inspector/Playback")).set(.visible, show_anim);
        const show_grid = obj != null or preview != null;
        try p.screen.node(p.grid).set(.visible, show_grid);
        if (obj == null and preview != null) {
            // Keep clip's logical index stable and collapse the transform section for asset preview.
            p.props[1].collapsed = true;
            for (p.props[position .. scale + 1]) |*item| item.read_only = true;
        }
        try p.controls.setProps(p.grid, p.props[0..if (show_anim) 8 else 7], p.popup);
    }

    fn sameRotation(a: [4]f32, b: [4]f32) bool {
        var same: bool = true;
        var opposite: bool = true;
        for (a, b) |x, y| {
            same = same and @abs(x - y) <= 1e-6;
            opposite = opposite and @abs(x + y) <= 1e-6;
        }
        return same or opposite;
    }

    fn rotationHint(p: *Panels, id: model.Id, rotation_value: g3.Quat) ![3]f32 {
        const quaternion = xyzw(rotation_value);
        if (p.rotation_hints.getPtr(id)) |hint| {
            if (sameRotation(hint.quaternion, quaternion)) return hint.degrees;
            hint.* = .{ .quaternion = quaternion, .degrees = kit.props.rotationToDegrees(quaternion) };
            return hint.degrees;
        }
        const degrees = kit.props.rotationToDegrees(quaternion);
        try p.rotation_hints.put(p.a, id, .{ .quaternion = quaternion, .degrees = degrees });
        return degrees;
    }

    /// Records the degrees captured by the property controls before converting them to quaternion storage.
    pub fn rotationEdited(p: *Panels, id: model.Id, rotation_value: g3.Quat) !void {
        const degrees = p.props[rotation].rotation_hint orelse kit.props.rotationToDegrees(xyzw(rotation_value));
        try p.rotation_hints.put(p.a, id, .{ .quaternion = xyzw(rotation_value), .degrees = degrees });
        p.props[rotation].rotation_hint = degrees;
    }

    pub fn transformValues(p: *Panels, id: model.Id, trs: g3.Trs) !void {
        const degrees = try p.rotationHint(id, trs.rotation);
        p.props[rotation].rotation_hint = degrees;
        try p.controls.setPropValue(p.grid, position, .{ .vec3 = xyz(trs.translation) });
        try p.controls.setPropValue(p.grid, rotation, .{ .rotation = xyzw(trs.rotation) });
        try p.controls.setPropValue(p.grid, scale, .{ .vec3 = xyz(trs.scale) });
    }

    pub fn playback(p: *Panels, pose: ?*const Pose) !void {
        const v = pose orelse return;
        if (v.items.len == 0) return;
        try p.label("Workspace/Inspector/Playback/Play/Label", if (v.playing) "Pause" else "Play");
        var buf: [36]u8 = undefined;
        try p.label("Workspace/Inspector/Playback/Time", try std.fmt.bufPrint(&buf, "{d:.2} s", .{v.time}));
    }

    pub fn toolbar(p: *Panels, tool: giz.Tool, local: bool, snap: giz.Snap, mode: model.Mode) !void {
        try p.screen.node(p.find("Toolbar/Move/Active")).set(.visible, tool == .move);
        try p.screen.node(p.find("Toolbar/Rotate/Active")).set(.visible, tool == .rotate);
        try p.screen.node(p.find("Toolbar/Scale/Active")).set(.visible, tool == .scale);
        try p.label("Toolbar/Space/Label", if (local) "Local" else "World");
        try p.label("Toolbar/Snap/Label", if (snap.enabled) "Snap on" else "Snap off");
        try p.label("Toolbar/Mode/Label", if (mode == .@"3d") "3D" else "2D");
        for ([_][]const u8{ "Toolbar/Perspective", "Toolbar/Front", "Toolbar/Side", "Toolbar/Top" }) |path|
            try p.controls.setEnabled(p.find(path), mode == .@"3d");
    }

    pub fn snapIndex(p: *const Panels, id: Id) ?usize {
        for (p.snap_nodes, 0..) |n, i| if (n == id) return i;
        return null;
    }

    fn beginText(p: *Panels, edit: Edit, node: Id, initial: []const u8) !void {
        const rect = (try p.screen.read(node)).rect;
        const field = p.screen.node(p.edit_node);
        try field.set(.x, rect.x);
        try field.set(.y, rect.y);
        try field.set(.w, .{ .px = @max(rect.w, 80) });
        try field.set(.visible, true);
        p.editing = edit;
        p.text.setValue(initial);
        _ = try p.controls.focus(p.edit_node);
        p.text.setFocus(true);
        _ = p.text.key(.select_all, .{});
    }

    pub fn finishText(p: *Panels) !void {
        p.editing = null;
        p.text.setFocus(false);
        try p.controls.blur();
        try p.screen.node(p.edit_node).set(.visible, false);
    }

    pub fn rename(p: *Panels, obj: model.Object) !void {
        for (p.objects.keys.items, 0..) |key, i| {
            if (key != obj.id) continue;
            try p.controls.revealNode(p.hierarchy, @intCast(i));
            const row = p.controls.treeRowNode(p.hierarchy, @intCast(i)) orelse return;
            const target = p.screen.runtime.findFrom(row, "Label") orelse return;
            return p.beginText(.{ .name = obj.id }, target, obj.name);
        }
    }

    pub fn editProp(p: *Panels, selected: ?model.Id, index: u32, field: u32) !void {
        const row = p.controls.propRowNode(p.grid, index) orelse return;
        const prop = p.props[index];
        if (prop.read_only) return;
        if (index == 0) {
            const target = p.screen.runtime.findFrom(row, "Text") orelse return;
            return p.beginText(.{ .name = selected orelse return }, target, prop.value.string);
        }
        const value = switch (prop.value) {
            .vec3 => |v| v[field],
            .rotation => |q| (prop.rotation_hint orelse kit.props.rotationToDegrees(q))[field],
            else => return,
        };
        var name: [12]u8 = undefined;
        const target = p.screen.runtime.findFrom(row, try std.fmt.bufPrint(&name, "Num{d}", .{field + 1})) orelse return;
        var buf: [40]u8 = undefined;
        try p.beginText(.{ .prop = .{ .index = index, .field = field } }, target, try std.fmt.bufPrint(&buf, "{d}", .{value}));
    }

    pub fn editSnap(p: *Panels, i: usize) !void {
        const value = p.controls.value(p.snap_nodes[i]) orelse return;
        var buf: [40]u8 = undefined;
        try p.beginText(.{ .snap = i }, p.snap_nodes[i], try std.fmt.bufPrint(&buf, "{d:.2}", .{value}));
    }

    pub fn numeric(p: *Panels, id: model.Id, index: u32, field: u32, n: f32) !Value {
        const prop = p.props[index];
        const value = std.math.clamp(n, prop.min, prop.max);
        if (prop.kind == .rotation) {
            const quaternion = prop.value.rotation;
            const degrees = try p.rotationHint(id, .{ .x = quaternion[0], .y = quaternion[1], .z = quaternion[2], .w = quaternion[3] });
            const edited = kit.props.editRotationDegrees(degrees, field, value);
            const result = kit.props.rotationFromDegrees(edited);
            try p.rotation_hints.put(p.a, id, .{ .quaternion = result, .degrees = edited });
            p.props[index].rotation_hint = edited;
            return .{ .rotation = result };
        }
        var xyz_ = prop.value.vec3;
        xyz_[field] = value;
        return .{ .vec3 = xyz_ };
    }

    pub fn frame(p: *Panels) !gpu.Frame {
        const display = try p.screen.collectPaint(true);
        if (display.changed) p.revision +%= 1;
        p.layer[0] = .{ .ui = .{
            .commands = display.list.commands,
            .paint_table = display.list.paint_table,
            .mask_table = display.list.mask_table,
            .textures = p.textures,
            .canvas_scale = display.canvas_scale,
            .revision = p.revision,
            .patched = display.patched,
            .has_view3d = display.list.has_view3d,
        } };
        return .{ .layers = &p.layer, .text = .capture(p.engine.apiEngine()), .clear = .{ .r = 17, .g = 18, .b = 22, .a = 255 } };
    }
};
