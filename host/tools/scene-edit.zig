//! GabKit's in-memory scene editor.
const std = @import("std");
const host = @import("gk_host");
const g3 = @import("gk_scene3d");
const kit = @import("gk_ui_controls");
const model = @import("scene-edit/model.zig");
const importer = @import("scene-edit/importer.zig");
const giz = @import("scene-edit/gizmo.zig");
const nav = @import("scene-edit/navigation.zig");
const stage = @import("scene-edit/stage.zig");
const picking = @import("scene-edit/picking.zig");
const Panels = @import("scene-edit/panels.zig").Panels;
const ui = host.ui;
const sdl = host.sdl;
const gpu = host.gpu;
const V = g3.Vec3;
const A = std.mem.Allocator;
const a = std.heap.c_allocator;

const usage =
    "scene-edit -- [--root DIR]... [--cache DIR] [--check SCRIPT] [--shot FILE] [--mode 2d|3d]\n";
const Options = struct {
    roots: []const []const u8,
    cache: []const u8,
    mode: model.Mode = .@"3d",
    script: ?[]const u8 = null,
};
var options: Options = undefined;
var io: std.Io = undefined;

const Window = struct {
    pub const config: host.app.Config = .{
        .title = "GabKit Scene Edit",
        .width = 1280,
        .height = 760,
        .hover_and_wheel = true,
        .raw_mouse_buttons = true,
    };
    drawer: gpu.Drawer,
    catalog: importer.Catalog,
    model: model.Model,
    panels: Panels,
    stage: stage.Stage,
    capture: ?Capture = null,
    asset_press: ?usize = null,
    asset_choice: ?usize = null,
    viewport_drag: ?struct { start: model.Object, data: giz.Drag } = null,
    prop_edit: ?model.Object = null,
    inspector_press: bool = false,
    text_active: bool = false,
    diagnostics_shown: usize = 0,

    const Capture = struct { button: u8, pan: bool, point: [2]f32 };

    pub fn init(w: *Window, ctx: *host.app.Context, _: [][*c]u8) !void {
        w.* = .{
            .drawer = undefined,
            .catalog = undefined,
            .model = .init(a, options.mode),
            .panels = undefined,
            .stage = undefined,
        };
        errdefer w.model.deinit();
        w.drawer = try gpu.Drawer.init(a, ctx.device, .{});
        errdefer w.drawer.deinit();
        w.catalog = try importer.Catalog.init(a, io, options.roots, options.cache);
        errdefer w.catalog.deinit(&w.drawer);
        try w.panels.init(a, io, &w.drawer, ctx.metrics.pixels);
        errdefer w.panels.deinit(&w.drawer);
        w.stage = try stage.Stage.init(a, &w.drawer, options.mode, if (@import("builtin").os.tag == .macos) .metal else .vulkan);
        errdefer w.stage.deinit(&w.drawer);
        try w.drawer.setView3d(1, .{ .ctx = &w.stage, .scene = stage.Stage.view });
        try w.panels.assets(&w.catalog, options.roots);
        try w.updateView(ctx);
        try w.refresh();
        try w.panels.say("{d} model files across {d} roots", .{ w.catalog.files.items.len, options.roots.len });
        if (options.roots.len == 0) try w.panels.say("Pass --root DIR to browse models.", .{});
        try ctx.agent.addScreen(null, &w.panels.screen);
        errdefer ctx.agent.removeScreen(&w.panels.screen);
        try w.registerAgent(ctx);
        if (options.script) |script| try ctx.agent.setScript("scene-edit", script);
    }

    pub fn quit(w: *Window, ctx: *host.app.Context) void {
        ctx.agent.removeScreen(&w.panels.screen);
        w.stage.deinit(&w.drawer);
        w.panels.deinit(&w.drawer);
        w.catalog.deinit(&w.drawer);
        w.model.deinit();
        w.drawer.deinit();
    }

    fn updateView(w: *Window, ctx: *host.app.Context) !void {
        w.panels.screen.setCanvas(ctx.metrics.pixels, null);
        w.stage.viewport = try w.panels.viewport();
    }

    pub fn refresh(w: *Window) !void {
        try w.panels.structure(&w.model);
        try w.inspector();
        try w.toolbar();
    }

    pub fn inspector(w: *Window) !void {
        const obj = if (w.stage.previewVisible()) null else w.selected();
        const preview_path = if (w.stage.previewVisible()) w.catalog.files.items[w.stage.preview_index.?].relative else null;
        const relative_path = if (obj) |o| if (o.components.mesh) |mesh| mesh.asset_path.relative else null else null;
        try w.panels.inspector(obj, relative_path, preview_path, w.stage.pose(w.model.selection));
        try w.panels.playback(w.stage.pose(w.model.selection));
    }

    fn toolbar(w: *Window) !void {
        try w.panels.toolbar(w.stage.tool, w.stage.local, w.stage.snap, w.model.mode);
    }

    pub fn selected(w: *const Window) ?model.Object {
        return w.model.get(w.model.selection orelse return null);
    }

    pub fn select(w: *Window, id: ?model.Id) !void {
        try w.finishInteraction();
        try w.closePreview();
        w.stage.hovered = null;
        w.model.selection = id;
        try w.panels.selectObject(id);
        try w.inspector();
    }

    pub fn assetIndex(w: *const Window, path: []const u8) !usize {
        if (path.len == 0) return error.ExpectedAssetPath;
        var match: ?usize = null;
        for (w.catalog.files.items, 0..) |file, i| {
            if (std.mem.eql(u8, path, file.path)) return i;
            if (std.mem.eql(u8, path, file.relative)) {
                if (match != null) return error.AmbiguousAssetPath;
                match = i;
            }
        }
        return match orelse error.AssetNotFound;
    }

    pub fn preview(w: *Window, index: usize) !void {
        try w.finishInteraction();
        w.asset_choice = index;
        defer w.showDiagnostics();
        defer w.stage.discardUnusedVersions(&w.catalog, &w.drawer);
        const loaded = try w.stage.load(&w.catalog, &w.drawer, index);
        try w.stage.openPreview(loaded, index);
        try w.inspector();
        try w.panels.say("Previewing {s}", .{w.catalog.files.items[index].relative});
    }

    pub fn showDiagnostics(w: *Window) void {
        const entries = w.catalog.diagnostics.items;
        for (entries[w.diagnostics_shown..]) |line| w.panels.say("{s}", .{line}) catch {};
        w.diagnostics_shown = entries.len;
    }

    pub fn place(w: *Window, index: usize, position: V) !void {
        try w.finishInteraction();
        defer w.showDiagnostics();
        defer w.stage.discardUnusedVersions(&w.catalog, &w.drawer);
        const loaded = try w.stage.load(&w.catalog, &w.drawer, index);
        var visual = try w.stage.makeVisual(loaded, index);
        errdefer visual.deinit(a);
        try w.stage.visuals.ensureUnusedCapacity(a, 1);
        const file = w.catalog.files.items[index];
        const base = std.fs.path.stem(file.relative);
        var name = base;
        var buf: [512]u8 = undefined;
        var suffix: u32 = 2;
        while (w.model.find(name) != null) : (suffix += 1) name = try std.fmt.bufPrint(&buf, "{s} {d}", .{ base, suffix });
        const id = try w.model.add(name, null, .{ .root = @intCast(file.root), .relative = file.relative }, .{ .translation = position });
        loaded.asset.placed = true;
        w.stage.visuals.putAssumeCapacity(id, visual);
        // Ownership of this visual has moved into the stage, even if a UI refresh fails.
        visual.pose = null;
        try w.closePreview();
        if (w.model.history.items.len == 1) w.stage.frameSelected(&w.model);
        try w.refresh();
        try w.panels.say("Placed {s}", .{name});
    }

    fn placePoint(w: *Window, p: [2]f32) V {
        const normal: V = if (w.model.mode == .@"2d") .unit_z else .unit_y;
        const ray = w.stage.ray(p) orelse return .zero;
        const ground = g3.Plane.fromNormalPoint(normal, .zero);
        if (@abs(ray.dir.dot(normal)) > 1e-3) {
            if (ray.intersectPlane(ground)) |t| return ray.at(t);
        }
        const fallback = g3.Plane.fromNormalPoint(ray.dir, w.stage.navigation.focus);
        return ray.at(ray.intersectPlane(fallback) orelse return w.stage.navigation.focus);
    }

    fn duplicate(w: *Window) !void {
        try w.finishInteraction();
        const original = w.selected() orelse return;
        var pending: std.ArrayList(stage.Visual) = .empty;
        defer pending.deinit(a);
        errdefer for (pending.items) |*v| v.deinit(a);
        for (w.model.objects.items) |slot| {
            const obj = slot orelse continue;
            if (!w.model.belongsTo(obj.id, original.id)) continue;
            const source = w.stage.visuals.getPtr(obj.id) orelse return error.AssetNotLoaded;
            try pending.ensureUnusedCapacity(a, 1);
            var v = try stage.Visual.init(a, source.loaded);
            errdefer v.deinit(a);
            if (source.pose) |pose| if (v.pose) |*copy| {
                copy.clip = pose.clip;
                copy.playing = pose.playing;
                copy.time = pose.time;
                try copy.evaluate(0);
            };
            pending.appendAssumeCapacity(v);
        }
        try w.stage.visuals.ensureUnusedCapacity(a, @intCast(pending.items.len));
        const old_len = w.model.objects.items.len;
        _ = try w.model.duplicate(original.id);
        for (pending.items, old_len + 1..) |*v, id| {
            w.stage.visuals.putAssumeCapacity(@intCast(id), v.*);
            v.pose = null;
        }
        try w.closePreview();
        try w.refresh();
    }

    fn remove(w: *Window) !void {
        try w.finishInteraction();
        if (w.stage.preview != null) return;
        const obj = w.selected() orelse return;
        try w.model.remove(obj.id);
        try w.refresh();
    }

    fn reparent(w: *Window, target: u32, pos: kit.tree.DropPos) !void {
        try w.finishInteraction();
        const id = w.model.selection orelse return;
        const parent = w.panels.objectAt(target);
        if (parent == id) return;
        try w.model.reparent(id, if (pos == .into) parent else if (parent) |p| w.model.get(p).?.parent else null);
        try w.refresh();
    }

    pub fn undo(w: *Window, redo: bool) !bool {
        try w.finishInteraction();
        const changed = if (redo) w.model.redo() else w.model.undo();
        if (changed) {
            try w.closePreview();
            try w.refresh();
            try w.panels.say("{s}", .{if (redo) "Redid edit" else "Undid edit"});
        }
        return changed;
    }

    pub fn play(w: *Window, clip: ?[]const u8, playing: bool) !void {
        const p = w.stage.pose(w.model.selection) orelse return error.NoAnimation;
        if (p.items.len == 0) return error.NoAnimation;
        if (clip) |name| {
            for (p.items, 0..) |item, i| {
                if (std.mem.eql(u8, name, item)) {
                    p.clip = i;
                    p.time = 0;
                    break;
                }
            } else return error.NoSuchClip;
        }
        p.playing = playing;
        try p.evaluate(0);
        try w.inspector();
    }

    fn updateProp(w: *Window, index: u32, value: kit.props.Value, committed: bool) !void {
        if (index == Panels.clip_index) {
            if (!committed) return;
            const pose = w.stage.pose(w.model.selection) orelse return;
            if (value.choice < pose.items.len) try w.play(pose.items[value.choice], pose.playing);
            return;
        }
        const obj = w.selected() orelse return;
        var trs = obj.transform;
        switch (index) {
            Panels.position => trs.translation = picking.vec(value.vec3),
            Panels.rotation => trs.rotation = picking.quat(value.rotation),
            Panels.scale => trs.scale = picking.vec(value.vec3),
            else => return,
        }
        if (!model.Model.validTransform(trs)) return error.InvalidTransform;
        if (w.prop_edit == null) w.prop_edit = obj;
        const hint = if (index == Panels.rotation) w.panels.rotationHint() else obj.rotation_hint;
        w.model.previewTransform(obj.id, trs, hint);
        try w.panels.controls.setPropValue(w.panels.grid, index, value);
        if (committed) try w.finishProp();
    }

    pub fn finishProp(w: *Window) !void {
        if (w.prop_edit) |edit| {
            w.prop_edit = null;
            try w.model.commitTransform(edit);
        }
    }

    pub fn finishInteraction(w: *Window) !void {
        try w.cancelDrag();
        if (w.inspector_press) {
            w.inspector_press = false;
            try w.panels.controls.pointerCancel(1);
            try w.drain();
        }
        try w.finishProp();
    }

    fn closePreview(w: *Window) !void {
        if (w.stage.preview != null) {
            w.stage.closePreview();
            try w.panels.controls.selectNode(w.panels.asset_tree, null);
        }
    }

    fn button(w: *Window, id: ui.host.Id) !void {
        const p = &w.panels;
        if (id == p.find("Workspace/Left/Assets/Actions/Place")) {
            if (w.asset_choice) |i| try w.place(i, .zero);
        } else if (id == p.find("Workspace/Left/Assets/Actions/Reload")) {
            w.catalog.reload();
            if (w.asset_choice) |i| try w.preview(i);
        } else if (id == p.find("Workspace/Left/Assets/Actions/Scene")) {
            try w.select(w.model.selection);
        } else if (id == p.find("Workspace/Left/Hierarchy/Actions/Rename")) {
            try p.rename(w.selected() orelse return);
        } else if (id == p.find("Workspace/Left/Hierarchy/Actions/Duplicate")) {
            try w.duplicate();
        } else if (id == p.find("Workspace/Left/Hierarchy/Actions/Delete")) {
            try w.remove();
        } else if (id == p.find("Workspace/Inspector/Playback/Play")) {
            if (w.stage.pose(w.model.selection)) |pose| try w.play(null, !pose.playing);
        } else if (id == p.find("Toolbar/Move")) {
            w.tool(.move);
        } else if (id == p.find("Toolbar/Rotate")) {
            w.tool(.rotate);
        } else if (id == p.find("Toolbar/Scale")) {
            w.tool(.scale);
        } else if (id == p.find("Toolbar/Space")) {
            w.stage.local = !w.stage.local;
        } else if (id == p.find("Toolbar/Snap")) {
            w.stage.snap.enabled = !w.stage.snap.enabled;
        } else if (id == p.find("Toolbar/Mode")) {
            w.model.mode = if (w.model.mode == .@"3d") .@"2d" else .@"3d";
            w.stage.mode = w.model.mode;
            w.stage.frameSelected(&w.model);
        } else if (id == p.find("Toolbar/Perspective")) {
            w.stage.navigation.snap(w.model.mode, .perspective);
        } else if (id == p.find("Toolbar/Front")) {
            w.stage.navigation.snap(w.model.mode, .front);
        } else if (id == p.find("Toolbar/Side")) {
            w.stage.navigation.snap(w.model.mode, .side);
        } else if (id == p.find("Toolbar/Top")) {
            w.stage.navigation.snap(w.model.mode, .top);
        } else if (id == p.find("Toolbar/Frame")) {
            w.stage.frameSelected(&w.model);
        } else if (id == p.find("Toolbar/Undo")) {
            _ = try w.undo(false);
        } else if (id == p.find("Toolbar/Redo")) {
            _ = try w.undo(true);
        }
        try w.toolbar();
    }

    pub fn tool(w: *Window, value: giz.Tool) void {
        w.stage.tool = value;
        w.stage.hovered = null;
    }

    fn drain(w: *Window) anyerror!void {
        const p = &w.panels;
        const c = &p.controls;
        while (c.poll()) |ev| switch (ev.kind) {
            .clicked => try w.button(ev.node),
            .pressed => if (ev.node == p.edit_node) {
                _ = try p.text.tap(ev.x, ev.y);
            },
            .selected => if (ev.node == p.hierarchy and c.activeNode(p.hierarchy) == ev.index and p.objectAt(ev.index) != w.model.selection) {
                try w.select(p.objectAt(ev.index));
            } else if (ev.node == p.asset_tree and c.activeNode(p.asset_tree) == ev.index and w.asset_press == null) {
                if (p.assetAt(ev.index)) |i| try w.preview(i);
            },
            .activated => if (ev.node == p.hierarchy) {
                try w.select(p.objectAt(ev.index));
                w.stage.frameSelected(&w.model);
            },
            .rename_request => if (ev.node == p.hierarchy) {
                if (w.model.get(p.objectAt(ev.index) orelse continue)) |obj| try p.rename(obj);
            },
            .drop => if (ev.node == p.hierarchy) try w.reparent(ev.index, @fromBackingInt(@intCast(ev.aux))),
            .prop_changed, .prop_committed => if (ev.node == p.grid) try w.updateProp(ev.index, ev.prop, ev.kind == .prop_committed),
            .edit_request => if (ev.node == p.grid) {
                try p.editProp(w.model.selection, ev.index, ev.aux);
            } else if (p.snapIndex(ev.node)) |i| try p.editSnap(i),
            .value_changed => if (p.snapIndex(ev.node)) |i| w.setSnap(i, ev.value),
            else => {},
        };
    }

    fn setSnap(w: *Window, i: usize, value: f32) void {
        const field = switch (i) {
            0 => &w.stage.snap.move,
            1 => &w.stage.snap.rotate,
            else => &w.stage.snap.scale,
        };
        field.* = value;
    }

    fn commitText(w: *Window, commit: bool) !void {
        const edit = w.panels.editing orelse return;
        defer w.panels.finishText() catch {};
        if (!commit) return;
        const text = std.mem.trim(u8, w.panels.text.value(), " \t\r\n");
        switch (edit) {
            .name => |id| {
                try w.model.rename(id, text);
                try w.refresh();
            },
            .prop => |item| {
                const n = try std.fmt.parseFloat(f32, text);
                if (!std.math.isFinite(n)) return error.InvalidNumber;
                try w.updateProp(item.index, w.panels.numeric(item.index, item.field, n), true);
            },
            .snap => |i| {
                const n = try std.fmt.parseFloat(f32, text);
                if (!std.math.isFinite(n)) return error.InvalidNumber;
                try w.panels.controls.setValue(w.panels.snap_nodes[i], n);
            },
        }
    }

    pub fn viewportHit(w: *Window, point: [2]f32) bool {
        const v = w.stage.viewport;
        if (w.panels.controls.isPopupOpen(w.panels.popup)) return false;
        return point[0] >= v.x and point[0] < v.x + v.width and point[1] >= v.y and point[1] < v.y + v.height;
    }

    pub fn beginDrag(w: *Window, point: [2]f32) !bool {
        const obj = w.selected() orelse return false;
        var g = (try w.stage.gizmo(a, &w.model)) orelse return false;
        defer g.segments.deinit(a);
        const parent = if (obj.parent) |id| w.model.get(id) else null;
        const inv = if (parent) |p| w.model.world(p).inverse() else g3.Mat4.identity;
        const rotation = if (parent) |p| w.model.worldRotation(p) else g3.Quat.identity;
        switch (giz.press(g, w.stage.tool, w.stage.camera(), w.stage.viewport, point, obj.transform, w.model.worldRotation(obj), inv, rotation)) {
            .miss => return false,
            .blocked => return true,
            .drag => |drag| {
                w.viewport_drag = .{ .start = obj, .data = drag };
                w.stage.hovered = drag.handle;
                return true;
            },
        }
    }

    pub fn down(w: *Window, p: [2]f32, alt: bool) !void {
        if (w.panels.editing != null and !(try w.panels.contains(w.panels.edit_node, p))) try w.commitText(true);
        if (w.viewportHit(p)) {
            try w.finishProp();
            try w.panels.controls.blur();
            if (alt) {
                w.capture = .{ .button = sdl.SDL_BUTTON_LEFT, .pan = w.model.mode == .@"2d", .point = p };
            } else if (!try w.beginDrag(p) and !w.stage.previewVisible()) {
                try w.select(if (w.stage.ray(p)) |ray| w.stage.pick(&w.model, ray) else null);
            }
            return;
        }
        w.asset_press = try w.panels.assetAtPoint(p);
        w.inspector_press = try w.panels.contains(w.panels.grid, p);
        try w.panels.controls.pointerDown(1, p[0], p[1]);
        try w.drain();
    }

    pub fn move(w: *Window, p: [2]f32) !void {
        if (w.capture) |*capture| {
            if (capture.pan) {
                w.stage.navigation.pan(w.model.mode, w.stage.viewport, w.stage.clip, capture.point, p);
            } else {
                w.stage.navigation.orbit(p[0] - capture.point[0], p[1] - capture.point[1]);
            }
            capture.point = p;
        } else if (w.viewport_drag) |d| {
            const ray = w.stage.ray(p) orelse return;
            const trs = d.data.sample(ray, w.stage.snap) orelse return;
            const rotation_changed = d.data.tool == .rotate and !std.meta.eql(trs.rotation, d.start.transform.rotation);
            const hint = if (rotation_changed) kit.props.rotationToDegrees(Panels.xyzw(trs.rotation)) else d.start.rotation_hint;
            w.model.previewTransform(d.start.id, trs, hint);
            try w.panels.transformValues(trs, hint);
        } else {
            if (w.asset_press != null and w.stage.previewVisible() and w.viewportHit(p)) {
                w.stage.suspendPreview();
                try w.inspector();
            }
            try w.panels.controls.pointerMove(1, p[0], p[1]);
            try w.drain();
        }
    }

    pub fn up(w: *Window, p: [2]f32) !void {
        w.inspector_press = false;
        if (w.capture) |capture| if (capture.button == sdl.SDL_BUTTON_LEFT) {
            w.capture = null;
            return;
        };
        if (w.viewport_drag) |d| {
            try w.move(p);
            w.viewport_drag = null;
            try w.model.commitTransform(d.start);
            try w.inspector();
            return;
        }
        const asset = w.asset_press;
        defer w.asset_press = null;
        if (asset != null and w.viewportHit(p)) {
            try w.panels.controls.pointerCancel(1);
            try w.drain();
            w.stage.suspendPreview();
            w.place(asset.?, w.placePoint(p)) catch |err| {
                w.stage.resumePreview();
                w.inspector() catch {};
                return err;
            };
            return;
        }
        try w.panels.controls.pointerUp(1, p[0], p[1]);
        try w.drain();
        if (asset) |i| {
            w.stage.resumePreview();
            if (try w.panels.assetAtPoint(p) == i) try w.preview(i) else try w.inspector();
        }
    }

    pub fn cancelDrag(w: *Window) !void {
        if (w.viewport_drag) |d| {
            w.model.previewTransform(d.start.id, d.start.transform, d.start.rotation_hint);
            w.viewport_drag = null;
            w.stage.hovered = null;
            try w.panels.transformValues(d.start.transform, d.start.rotation_hint);
        }
    }

    pub fn cancel(w: *Window) !void {
        w.capture = null;
        w.asset_press = null;
        w.inspector_press = false;
        w.stage.resumePreview();
        try w.cancelDrag();
        try w.panels.controls.pointerCancel(1);
        try w.drain();
        try w.inspector();
    }

    fn hover(w: *Window, p: [2]f32) !void {
        if (w.capture != null) return w.move(p);
        w.stage.hovered = null;
        if (w.viewportHit(p)) {
            if (try w.stage.gizmo(a, &w.model)) |g_| {
                var g = g_;
                defer g.segments.deinit(a);
                w.stage.hovered = g.hit(w.stage.camera(), w.stage.viewport, p);
            }
        }
        try w.panels.controls.hover(p[0], p[1]);
        try w.drain();
    }

    fn key(w: *Window, k: kit.Key, mods: kit.Mods) !void {
        if (w.panels.editing != null) {
            switch (k) {
                .enter => try w.commitText(true),
                .escape => try w.commitText(false),
                else => _ = w.panels.text.key(k, mods),
            }
        } else if (k == .escape and w.viewport_drag != null) {
            try w.cancel();
        } else if (k == .delete) {
            try w.remove();
        } else {
            if (!try w.panels.controls.key(k, mods) and k == .f2) {
                if (w.selected()) |obj| try w.panels.rename(obj);
            }
        }
        try w.drain();
    }

    fn raw(w: *Window, ctx: *host.app.Context, e: *const sdl.SDL_Event) !void {
        switch (e.type) {
            sdl.SDL_EVENT_MOUSE_BUTTON_DOWN => {
                if (w.capture != null or w.viewport_drag != null) return;
                const p = [2]f32{ e.button.x * ctx.metrics.pixels[0] / ctx.metrics.window[0], e.button.y * ctx.metrics.pixels[1] / ctx.metrics.window[1] };
                if (!w.viewportHit(p)) return;
                const pan = e.button.button == sdl.SDL_BUTTON_MIDDLE or w.model.mode == .@"2d" or sdl.SDL_GetModState() & sdl.SDL_KMOD_SHIFT != 0;
                w.capture = .{ .button = e.button.button, .pan = pan, .point = p };
            },
            sdl.SDL_EVENT_MOUSE_BUTTON_UP => if (w.capture) |c| {
                if (c.button == e.button.button) w.capture = null;
            },
            sdl.SDL_EVENT_KEY_DOWN => {
                const mods: kit.Mods = .{ .shift = e.key.mod & sdl.SDL_KMOD_SHIFT != 0, .ctrl = e.key.mod & sdl.SDL_KMOD_CTRL != 0, .alt = e.key.mod & sdl.SDL_KMOD_ALT != 0 };
                if (w.panels.editing == null) {
                    switch (e.key.key) {
                        sdl.SDLK_Z => if (mods.ctrl) {
                            _ = try w.undo(mods.shift);
                        },
                        sdl.SDLK_D => if (mods.ctrl) try w.duplicate(),
                        sdl.SDLK_W => w.tool(.move),
                        sdl.SDLK_E => w.tool(.rotate),
                        sdl.SDLK_R => w.tool(.scale),
                        sdl.SDLK_F => w.stage.frameSelected(&w.model),
                        sdl.SDLK_KP_1 => w.stage.navigation.snap(w.model.mode, .front),
                        sdl.SDLK_KP_3 => w.stage.navigation.snap(w.model.mode, .side),
                        sdl.SDLK_KP_7 => w.stage.navigation.snap(w.model.mode, .top),
                        else => {},
                    }
                    try w.toolbar();
                }
                const k: kit.Key = switch (e.key.key) {
                    sdl.SDLK_F2 => .f2,
                    sdl.SDLK_DELETE => .delete,
                    sdl.SDLK_ESCAPE => .escape,
                    sdl.SDLK_RETURN => .enter,
                    sdl.SDLK_TAB => .tab,
                    sdl.SDLK_UP => .up,
                    sdl.SDLK_DOWN => .down,
                    sdl.SDLK_LEFT => .left,
                    sdl.SDLK_RIGHT => .right,
                    sdl.SDLK_PAGEUP => .page_up,
                    sdl.SDLK_PAGEDOWN => .page_down,
                    sdl.SDLK_SPACE => .space,
                    else => return,
                };
                try w.key(k, mods);
            },
            else => {},
        }
    }

    pub fn event(w: *Window, ctx: *host.app.Context, e: host.app.Event) !void {
        w.input(ctx, e) catch |err| {
            if (err == error.AssetBakeFailed) return; // The importer already reported the file diagnostic.
            std.debug.print("scene-edit input: {s}\n", .{@errorName(err)});
            try w.panels.say("{s}", .{@errorName(err)});
        };
    }

    fn input(w: *Window, ctx: *host.app.Context, e: host.app.Event) !void {
        try w.updateView(ctx);
        const mods = sdl.SDL_GetModState();
        w.panels.controls.setPointerMods(.{ .shift = mods & sdl.SDL_KMOD_SHIFT != 0, .ctrl = mods & sdl.SDL_KMOD_CTRL != 0 });
        switch (e) {
            .pointer_down => |p| try w.down(.{ p.x, p.y }, mods & sdl.SDL_KMOD_ALT != 0),
            .pointer_move => |m| try w.move(.{ m.position.x, m.position.y }),
            .pointer_up => |m| try w.up(.{ m.position.x, m.position.y }),
            .pointer_cancel, .background => try w.cancel(),
            .hover => |p| try w.hover(.{ p.x, p.y }),
            .hover_leave => {
                // Right/middle releases outside the window are not guaranteed to arrive.
                w.capture = null;
                w.stage.hovered = null;
                try w.panels.controls.hoverLeave();
            },
            .wheel => |m| {
                const p = [2]f32{ m.position.x, m.position.y };
                if (w.viewportHit(p)) {
                    w.stage.navigation.zoom(w.model.mode, w.stage.viewport, w.stage.clip, p[0], p[1], if (m.flipped) -m.dy else m.dy);
                } else {
                    try w.panels.controls.wheel(p[0], p[1], -m.dx * 44, -m.dy * 44);
                    try w.drain();
                }
            },
            .sdl => |raw_event| try w.raw(ctx, raw_event),
            .text => |bytes| if (w.panels.editing != null) w.panels.text.insertText(bytes),
            .editing => |ime| if (w.panels.editing != null) w.panels.text.editing(ime.text, ime.start),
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
                try w.key(mapped, .{ .shift = k.shift, .ctrl = k.ctrl, .alt = k.alt });
            },
            .back => ctx.stop = true,
            else => {},
        }
        try w.syncText(ctx);
    }

    fn syncText(w: *Window, ctx: *host.app.Context) !void {
        const active = w.panels.editing != null;
        if (!active and w.text_active) try ctx.stopText();
        if (active) {
            const r = try w.panels.text.caretRect();
            const sx = ctx.metrics.window[0] / ctx.metrics.pixels[0];
            const sy = ctx.metrics.window[1] / ctx.metrics.pixels[1];
            const area: sdl.SDL_Rect = .{ .x = @intFromFloat(r.x * sx), .y = @intFromFloat(r.y * sy), .w = 1, .h = @intFromFloat(@max(1, r.h * sy)) };
            if (!w.text_active) try ctx.startTextWith(.{ .area = area }) else try ctx.setTextArea(area, 0);
        }
        w.text_active = active;
    }

    pub fn tick(w: *Window, ctx: *host.app.Context, dt: f32) !void {
        try w.updateView(ctx);
        try w.panels.controls.step(dt);
        if (w.panels.editing != null) try w.panels.text.step(dt);
        try w.drain();
        try w.stage.step(&w.model, dt);
        try w.panels.playback(w.stage.pose(w.model.selection));
        try w.syncText(ctx);
    }

    pub fn frame(w: *Window, ctx: *host.app.Context, _: f32) !void {
        try w.updateView(ctx);
        try w.stage.prepare(&w.model);
        const display = try w.panels.frame();
        _ = w.drawer.present(ctx.window, display) catch |err| switch (err) {
            error.SwapchainUnavailable => return,
            else => return err,
        };
        host.agent.captureFrame(ctx, &w.drawer, display);
    }

    const agent = @import("scene-edit/agent.zig");
    fn registerAgent(w: *Window, ctx: *host.app.Context) !void {
        try agent.register(Window, w, ctx);
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    var roots: std.ArrayList([]const u8) = .empty;
    var passthrough: std.ArrayList([*:0]const u8) = .empty;
    try passthrough.append(arena, args[0]);
    var cache: ?[]const u8 = null;
    var check: ?[]const u8 = null;
    var shot: ?[]const u8 = null;
    var mode: model.Mode = .@"3d";
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const key = args[i];
        if (std.mem.eql(u8, key, "--help")) {
            std.debug.print("{s}", .{usage});
            return;
        }
        if (std.mem.startsWith(u8, key, "--gk-")) {
            try passthrough.append(arena, key);
            if (std.mem.eql(u8, key, "--gk-script") or std.mem.eql(u8, key, "--gk-out") or std.mem.eql(u8, key, "--gk-record") or std.mem.eql(u8, key, "--gk-seed") or std.mem.eql(u8, key, "--gk-fixed-step")) {
                i += 1;
                if (i == args.len) return error.ExpectedOptionValue;
                try passthrough.append(arena, args[i]);
            }
            continue;
        }
        i += 1;
        if (i == args.len) return error.ExpectedOptionValue;
        const value = args[i];
        if (std.mem.eql(u8, key, "--root")) {
            try roots.append(arena, value);
        } else if (std.mem.eql(u8, key, "--cache")) {
            cache = value;
        } else if (std.mem.eql(u8, key, "--check")) {
            check = value;
        } else if (std.mem.eql(u8, key, "--shot")) {
            shot = value;
        } else if (std.mem.eql(u8, key, "--mode")) {
            mode = std.meta.stringToEnum(model.Mode, value) orelse return error.InvalidMode;
        } else {
            std.debug.print("{s}", .{usage});
            return error.UnknownOption;
        }
    }
    const data = init.environ_map.get("XDG_CACHE_HOME") orelse
        try std.fs.path.join(arena, &.{ init.environ_map.get("HOME") orelse ".", ".cache" });
    options = .{
        .roots = roots.items,
        .cache = cache orelse try std.fs.path.join(arena, &.{ data, "gabkit", "scene-edit" }),
        .mode = mode,
    };
    if (check != null or shot != null) {
        var script: host.agent.Script = .{ .steps = &.{} };
        if (check) |path| {
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
            var diagnostics: std.zon.parse.Diagnostics = undefined;
            script = host.agent.format.parse(a, arena, try arena.dupeSentinel(u8, bytes, 0), &diagnostics) catch |err| {
                if (err == error.ParseZon) std.debug.print("{f}\n", .{diagnostics.fmt(path)});
                return err;
            };
        }
        if (shot) |path| {
            var steps: std.ArrayList(host.agent.Step) = .empty;
            const original = if (script.steps.len > 0 and script.steps[script.steps.len - 1] == .quit) script.steps[0 .. script.steps.len - 1] else script.steps;
            try steps.appendSlice(arena, original);
            try steps.append(arena, .{ .shot = path });
            try steps.append(arena, .quit);
            script.steps = steps.items;
        }
        var out: std.Io.Writer.Allocating = .init(arena);
        try std.zon.stringify.serialize(script, .{}, &out.writer);
        options.script = out.written();
        try passthrough.appendSlice(arena, &.{ "--gk-headless", "--gk-fixed-step", "60" });
    }
    const argv = try arena.allocSentinel([*c]u8, passthrough.items.len, null);
    for (passthrough.items, argv) |arg, *ptr| ptr.* = @constCast(arg);
    const rc = host.app.Callbacks(Window).run(@intCast(argv.len), argv.ptr);
    if (rc != 0) std.process.exit(@intCast(rc));
}
