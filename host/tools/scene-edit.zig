//! GabKit's in-memory scene editor.
const std = @import("std");
const CommandError = @import("scene-edit/command-error.zig").CommandError;
const host = @import("gk_host");
const g3 = @import("gk_scene3d");
const kit = @import("gk_ui_controls");
const model = @import("scene-edit/model.zig");
const importer = @import("scene-edit/importer.zig");
const giz = @import("scene-edit/gizmo.zig");
const nav = @import("scene-edit/navigation.zig");
const bindings = @import("scene-edit/bindings.zig");
const agent = @import("scene-edit/agent.zig");
const cli = @import("scene-edit/cli.zig");
const Journal = @import("scene-edit/journal.zig").Journal;
const stage = @import("scene-edit/stage.zig");
const picking = @import("scene-edit/picking.zig");
const Panels = @import("scene-edit/panels.zig").Panels;
const document = @import("scene-edit/document.zig");
const gk_assets = @import("gk_assets");
const ui = host.ui;
const sdl = host.sdl;
const gpu = host.gpu;
const V = g3.Vec3;
const A = std.mem.Allocator;
const Dir = std.Io.Dir;
const a = std.heap.c_allocator;

const default_hz = 60;

const usage =
    "scene-edit -- [--root DIR]... [--cache DIR] [--check SCRIPT] [--shot FILE] [--mode 2d|3d] [--record FILE] [--scene FILE.scene.zon] [--scene-baker EXE]\n";
const Options = struct {
    roots: []const []const u8,
    cache: []const u8,
    mode: model.Mode = .@"3d",
    script: ?[]const u8 = null,
    record: ?[]const u8 = null,
    /// A `*.scene.zon` to open at startup.
    scene: ?[]const u8 = null,
    /// The game's `gk-asset-bake` (built with its scene components); null bakes scenes in the editor (built-in components).
    scene_baker: ?[]const u8 = null,
    cli_job: ?cli.Job = null,
    out_path: [:0]const u8 = undefined,
    out_dir: Dir = undefined,
};
var options: Options = undefined;
var io: std.Io = undefined;
var exit_code: u8 = 0;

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
    journal: Journal,
    registry: *host.agent.Agent,
    command_exit: u8 = 0,
    command_error: std.Io.Writer.Allocating = .init(a),
    palette_index: usize = 0,
    /// The open scene file; null edits an in-memory scene.
    doc: ?document.Document = null,
    /// The catalog root that holds the open scene file.
    doc_root: usize = 0,

    const Capture = struct { button: u8, pan: bool, point: [2]f32 };

    pub fn init(w: *Window, ctx: *host.app.Context, _: [][*c]u8) !void {
        w.* = .{
            .drawer = undefined,
            .catalog = undefined,
            .model = .init(a, options.mode),
            .panels = undefined,
            .stage = undefined,
            .journal = .{ .path = options.record, .fixed_hz = ctx.agent.fixed_hz },
            .registry = &ctx.agent,
        };
        errdefer w.model.deinit();
        errdefer w.journal.deinit();
        w.drawer = try gpu.Drawer.init(a, ctx.device, .{});
        errdefer w.drawer.deinit();
        w.catalog = try importer.Catalog.init(a, io, options.roots, options.cache);
        errdefer w.catalog.deinit(&w.drawer);
        try w.panels.init(a, io, &w.drawer, ctx.metrics.pixels);
        errdefer w.panels.deinit(&w.drawer);
        w.stage = try stage.Stage.init(a, &w.drawer, options.mode, if (@import("builtin").os.tag == .macos) .metal else .vulkan);
        errdefer w.stage.deinit(&w.drawer);
        try w.drawer.setView3d(1, .{ .ctx = &w.stage, .scene = stage.Stage.view });
        try w.panels.assets(&w.catalog);
        try w.updateView(ctx);
        try w.refresh();
        try w.panels.say("{d} model files across {d} roots", .{ w.catalog.files.items.len, w.catalog.roots.len });
        if (options.roots.len == 0) try w.panels.say("Pass --root DIR to browse models.", .{});
        try ctx.agent.addScreen(null, &w.panels.screen);
        errdefer ctx.agent.removeScreen(&w.panels.screen);
        try w.registerAgent(ctx);
        try w.journal.recordInitial(w.model.mode, w.catalog.roots);
        if (options.scene) |path| try w.openScene(path, null);
        if (options.script) |script| try ctx.agent.setScript("scene-edit", script);
        if (options.cli_job) |job| {
            if (job == .commands) {
                exit_code = try cli.execute(w, io, job.commands, agent.reply);
                ctx.stop = true;
            }
        }
    }

    pub fn quit(w: *Window, ctx: *host.app.Context) void {
        if (options.cli_job != null and options.cli_job.? == .script) {
            exit_code = cli.finishScript(w, io, ctx.agent.status) catch 3;
            ctx.agent.exit_failed = false;
        }
        w.journal.save(io) catch |err| {
            std.debug.print("scene-edit: write recording: {s}\n", .{@errorName(err)});
            exit_code = 3;
        };
        w.command_error.deinit();
        if (w.doc) |*d| d.deinit();
        w.journal.deinit();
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

    pub fn toolbar(w: *Window) !void {
        try w.panels.toolbar(w.stage.tool, w.stage.local, w.stage.snap, w.model.mode, w.doc != null);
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

    fn rootsChanged(w: *Window, before: usize) !void {
        try w.journal.openRoots(w.catalog.roots[before..]);
        if (w.catalog.roots.len != before) try w.panels.assets(&w.catalog);
    }

    pub fn openRoot(w: *Window, path: []const u8) !usize {
        const before = w.catalog.roots.len;
        const index = try w.catalog.addRoot(path);
        try w.rootsChanged(before);
        return index;
    }

    pub fn openAsset(w: *Window, path: []const u8) !usize {
        const before = w.catalog.roots.len;
        const result = w.catalog.openAsset(path);
        try w.rootsChanged(before);
        return result;
    }

    pub fn resolveAsset(w: *Window, path: []const u8, root: ?usize, root_path: ?[]const u8) !usize {
        if (root != null and root_path != null) return CommandError.InvalidArg;
        const index = if (root_path) |dir| try w.openRoot(dir) else root orelse return w.openAsset(path);
        if (index >= w.catalog.roots.len) return CommandError.NoSuchRoot;
        for (w.catalog.files.items, 0..) |file, i| {
            if (file.root == index and (std.mem.eql(u8, path, file.relative) or std.mem.eql(u8, path, file.path))) return i;
        }
        return CommandError.AssetNotFound;
    }

    pub fn resolveObject(w: *const Window, ref: []const u8) !model.Id {
        return w.model.resolve(ref);
    }

    fn outputParts(path: []const u8) !std.mem.TokenIterator(u8, .any) {
        if (path.len == 0 or std.fs.path.isSep(path[path.len - 1]) or
            std.mem.eql(u8, std.fs.path.basename(path), ".") or std.fs.path.isAbsolute(path) or
            std.mem.indexOfScalar(u8, path, 0) != null or
            (@import("builtin").os.tag == .windows and std.mem.indexOfScalar(u8, path, ':') != null))
        {
            return CommandError.InvalidArg;
        }

        var parts = std.mem.tokenizeAny(u8, path, if (@import("builtin").os.tag == .windows) "/\\" else "/");
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, "..")) return CommandError.InvalidArg;
        }

        parts.reset();
        return parts;
    }

    fn outputEntryExists(dir: Dir, path: []const u8) !bool {
        const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        if (stat.kind == .sym_link) return CommandError.InvalidArg;
        return true;
    }

    pub fn outputPath(_: *const Window, scratch: A, path: []const u8) ![]const u8 {
        var parts = try outputParts(path);
        var prefix: []const u8 = options.out_path;
        while (parts.next()) |part| {
            prefix = try std.fs.path.join(scratch, &.{ prefix, part });
            if (!try outputEntryExists(.cwd(), prefix)) break;
        }
        return std.fs.path.join(scratch, &.{ options.out_path, path });
    }

    pub fn writeHistory(_: *const Window, scratch: A, path: []const u8, contents: []const u8) ![]const u8 {
        var parts = try outputParts(path);
        const dest = try std.fs.path.join(scratch, &.{ options.out_path, path });
        var dir = options.out_dir;
        defer if (dir.handle != options.out_dir.handle) dir.close(io);
        var part = parts.next().?;
        while (parts.next()) |next| : (part = next) {
            if (std.mem.eql(u8, part, ".")) continue;
            const child = dir.createDirPathOpen(io, part, .{ .open_options = .{ .follow_symlinks = false } }) catch |err| switch (err) {
                error.NotDir, error.SymLinkLoop => return CommandError.InvalidArg,
                else => return err,
            };
            errdefer child.close(io);
            // Windows can return a handle to the reparse point itself.
            if ((try child.stat(io)).kind != .directory) return CommandError.InvalidArg;
            if (dir.handle != options.out_dir.handle) dir.close(io);
            dir = child;
        }
        _ = try outputEntryExists(dir, part);
        try Journal.writeScript(io, dir, part, contents);
        return dest;
    }

    pub fn action(w: *Window, name: agent.Name, args: anytype) anyerror!void {
        try agent.invoke(w, name, args);
    }

    fn actionRef(w: *Window, name: agent.Name, id: ?model.Id) !void {
        var buf: [24]u8 = undefined;
        const ref = if (id) |obj| try std.fmt.bufPrint(&buf, "#{d}", .{obj}) else null;
        try w.action(name, .{ .ref = ref });
    }

    pub fn placeFromGui(w: *Window, index: usize, position: V) !void {
        // A scene file takes no new objects yet: the Place button is greyed out and a drop does nothing.
        if (w.doc != null) return;
        const file = w.catalog.files.items[index];
        try w.action(.place_asset, .{ .path = file.relative, .root = file.root, .position = .{ position.x, position.y, position.z } });
    }

    fn previewFromGui(w: *Window, index: usize) !void {
        const file = w.catalog.files.items[index];
        try w.action(.preview_asset, .{ .path = file.relative, .root = file.root });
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

    pub fn duplicate(w: *Window, id: model.Id) !void {
        const original = w.model.get(id) orelse return CommandError.NoSuchObject;
        var pending: std.ArrayList(stage.Visual) = .empty;
        defer pending.deinit(a);
        errdefer for (pending.items) |*v| v.deinit(a);
        for (w.model.objects.items) |slot| {
            const obj = slot orelse continue;
            if (!w.model.belongsTo(obj.id, original.id)) continue;
            const source = w.stage.visuals.getPtr(obj.id) orelse return CommandError.AssetNotLoaded;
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
        for (pending.items, old_len + 1..) |*v, copy_id| {
            w.stage.visuals.putAssumeCapacity(@intCast(copy_id), v.*);
            v.pose = null;
        }
        try w.closePreview();
        try w.refresh();
    }

    pub fn remove(w: *Window, id: model.Id) !void {
        try w.closePreview();
        try w.model.remove(id);
        try w.refresh();
    }

    fn reparent(w: *Window, target: u32, pos: kit.tree.DropPos) !void {
        try w.finishInteraction();
        if (w.doc != null) return;
        const id = w.model.selection orelse return;
        const parent = w.panels.objectAt(target);
        if (parent == id) return;
        const target_id = if (pos == .into) parent else if (parent) |p| w.model.get(p).?.parent else null;
        var ref_buf: [24]u8 = undefined;
        var parent_buf: [24]u8 = undefined;
        try w.action(.reparent, .{
            .ref = try std.fmt.bufPrint(&ref_buf, "#{d}", .{id}),
            .parent = if (target_id) |p| try std.fmt.bufPrint(&parent_buf, "#{d}", .{p}) else null,
        });
    }

    pub fn undo(w: *Window, redo: bool) !bool {
        try w.finishInteraction();
        if (w.doc) |*d| {
            const stepped = d.undo(redo) catch |err| {
                // The file now holds the step's text even when it no longer bakes: show what the bake said.
                w.loadDocument() catch {};
                return err;
            };
            if (stepped) {
                try w.loadDocument();
                try w.panels.say("{s} {s}", .{ if (redo) "Redid edit of" else "Undid edit of", d.path });
            }
            return stepped;
        }
        const changed = if (redo) w.model.redo() else w.model.undo();
        if (changed) {
            try w.closePreview();
            try w.refresh();
            try w.panels.say("{s}", .{if (redo) "Redid edit" else "Undid edit"});
        }
        return changed;
    }

    /// Opens a `*.scene.zon` (docs/scene-edit.md "Scene files"). `root` is its asset root; null takes the catalog root
    /// that holds the file.
    pub fn openScene(w: *Window, path: []const u8, root: ?[]const u8) !void {
        try w.finishInteraction();
        try w.closePreview();
        const file = Dir.cwd().realPathFileAlloc(io, path, a) catch return CommandError.NoSuchFile;
        defer a.free(file);
        if (!std.mem.endsWith(u8, file, ".scene.zon")) return CommandError.InvalidArg;
        const root_index = if (root) |r| try w.openRoot(r) else blk: {
            var best: ?usize = null;
            for (w.catalog.roots, 0..) |r, i| if (under(file, r) and (best == null or r.len > w.catalog.roots[best.?].len)) {
                best = i;
            };
            break :blk best orelse return CommandError.NoSuchRoot;
        };
        const root_path = w.catalog.roots[root_index];
        if (!under(file, root_path)) return CommandError.InvalidRoot;
        const rel = try a.dupe(u8, file[root_path.len + 1 ..]);
        defer a.free(rel);
        std.mem.replaceScalar(u8, rel, std.fs.path.sep, '/');
        const doc = try document.Document.open(a, io, root_path, rel, options.scene_baker);
        w.model.selection = null;
        if (w.doc) |*old| old.deinit();
        w.doc = doc;
        w.doc_root = root_index;
        try w.loadDocument();
        w.stage.frameSelected(&w.model);
        try w.panels.say("Opened {s}: {d} objects", .{ rel, w.doc.?.objects().len });
    }

    fn under(file: []const u8, dir: []const u8) bool {
        return file.len > dir.len + 1 and std.mem.startsWith(u8, file, dir) and file[dir.len] == std.fs.path.sep;
    }

    /// Rebuilds the scene from the open file's last bake: objects, meshes and the panels.
    pub fn loadDocument(w: *Window) !void {
        const d = &w.doc.?;
        defer w.showDiagnostics();
        for (d.diagnostics.items) |line| try w.panels.say("{s}", .{line});
        const list = d.objects();
        const objects = try a.alloc(model.Object, list.len);
        defer a.free(objects);
        const files = try a.alloc(?usize, list.len);
        defer a.free(files);
        for (list, objects, files, 1..) |o, *obj, *file, id| {
            file.* = if (o.mesh) |m| w.meshFile(m.asset) else null;
            if (o.mesh != null and file.* == null) try w.panels.say("{s}: its mesh is not a glTF file of {s}", .{ o.path, w.catalog.roots[w.doc_root] });
            obj.* = .{
                .id = @intCast(id),
                .name = o.name,
                .parent = if (o.parent) |p| p + 1 else null,
                .transform = o.local,
                .rotation_hint = o.euler,
                .components = .{ .mesh = if (file.*) |f| .{
                    .asset_path = .{ .root = @intCast(w.doc_root), .relative = w.catalog.files.items[f].relative },
                    .metallic = o.mesh.?.metallic,
                    .roughness = o.mesh.?.roughness,
                } else null },
            };
        }
        var visuals = w.stage.visuals.valueIterator();
        while (visuals.next()) |v| v.deinit(a);
        w.stage.visuals.clearRetainingCapacity();
        try w.model.replace(objects);
        defer w.stage.discardUnusedVersions(&w.catalog, &w.drawer);
        for (files, 1..) |file, id| {
            const index = file orelse continue;
            const loaded = w.stage.load(&w.catalog, &w.drawer, index) catch |err| {
                try w.panels.say("{s}: {s}", .{ w.catalog.files.items[index].relative, @errorName(err) });
                continue;
            };
            loaded.asset.placed = true;
            var visual = try w.stage.makeVisual(loaded, index);
            errdefer visual.deinit(a);
            try w.stage.visuals.put(a, @intCast(id), visual);
        }
        try w.refresh();
    }

    /// The catalog file of the open scene's root whose asset id is `id`.
    fn meshFile(w: *const Window, id: u64) ?usize {
        for (w.catalog.files.items, 0..) |file, i| {
            if (file.root == w.doc_root and gk_assets.idOfPath(file.relative) == id) return i;
        }
        return null;
    }

    pub fn play(w: *Window, clip: ?[]const u8, playing: bool, time: ?f32) !void {
        const p = w.stage.pose(w.model.selection) orelse return CommandError.NoAnimation;
        if (p.items.len == 0) return CommandError.NoAnimation;
        if (clip) |name| {
            for (p.items, 0..) |item, i| {
                if (std.mem.eql(u8, name, item)) {
                    p.clip = i;
                    p.time = 0;
                    break;
                }
            } else return CommandError.NoSuchClip;
        }
        if (time) |t| p.time = t;
        p.playing = playing;
        try p.evaluate(0);
        try w.inspector();
    }

    fn updateProp(w: *Window, index: u32, value: kit.props.Value, committed: bool) !void {
        if (index == Panels.clip_index) {
            if (!committed) return;
            const pose = w.stage.pose(w.model.selection) orelse return;
            if (value.choice < pose.items.len) try w.action(.play_clip, .{ .clip = pose.items[value.choice], .playing = pose.playing });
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
        if (!model.Model.validTransform(trs)) return CommandError.InvalidTransform;
        if (w.prop_edit == null) w.prop_edit = obj;
        const hint = if (index == Panels.rotation) w.panels.rotationHint() else obj.rotation_hint;
        w.model.previewTransform(obj.id, trs, hint);
        try w.panels.controls.setPropValue(w.panels.grid, index, value);
        if (committed) try w.finishProp();
    }

    pub fn finishProp(w: *Window) anyerror!void {
        if (w.prop_edit) |edit| {
            w.prop_edit = null;
            try w.commitEdit(edit);
        }
    }

    fn commitEdit(w: *Window, start: model.Object) anyerror!void {
        const end = w.model.get(start.id) orelse return CommandError.NoSuchObject;
        w.model.previewTransform(start.id, start.transform, start.rotation_hint);
        var ref: [24]u8 = undefined;
        const t = end.transform;
        try w.action(.set_transform, .{
            .ref = try std.fmt.bufPrint(&ref, "#{d}", .{start.id}),
            .position = .{ t.translation.x, t.translation.y, t.translation.z },
            .quaternion = Panels.xyzw(t.rotation),
            .rotation = end.rotation_hint,
            .scale = .{ t.scale.x, t.scale.y, t.scale.z },
        });
    }

    pub fn finishInteraction(w: *Window) anyerror!void {
        try w.cancelDrag();
        if (w.inspector_press) {
            w.inspector_press = false;
            try w.panels.controls.pointerCancel(1);
            try w.drain();
        }
        try w.finishProp();
    }

    pub fn closePreview(w: *Window) !void {
        if (w.stage.preview != null) {
            w.stage.closePreview();
            try w.panels.controls.selectNode(w.panels.asset_tree, null);
        }
    }

    fn button(w: *Window, id: ui.host.Id) !void {
        for (bindings.buttons) |binding| {
            if (id == w.panels.find(binding.path)) return bindings.run(w, binding.action);
        }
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
                try w.actionRef(.select_path, p.objectAt(ev.index));
            } else if (ev.node == p.asset_tree and c.activeNode(p.asset_tree) == ev.index and w.asset_press == null) {
                if (p.assetAt(ev.index)) |i| try w.previewFromGui(i);
            },
            .activated => if (ev.node == p.hierarchy) {
                try w.actionRef(.select_path, p.objectAt(ev.index));
                try w.action(.frame, .{});
            },
            .rename_request => if (ev.node == p.hierarchy) {
                if (p.objectAt(ev.index)) |id| {
                    try w.actionRef(.select_path, id);
                    try w.action(.begin_rename, .{});
                }
            },
            .drop => if (ev.node == p.hierarchy) try w.reparent(ev.index, @fromBackingInt(@intCast(ev.aux))),
            .prop_changed, .prop_committed => if (ev.node == p.grid) try w.updateProp(ev.index, ev.prop, ev.kind == .prop_committed),
            .edit_request => if (ev.node == p.grid) {
                try p.editProp(w.model.selection, ev.index, ev.aux);
            } else if (p.snapIndex(ev.node)) |i| try p.editSnap(i),
            .value_changed => if (p.snapIndex(ev.node)) |i| try w.snapFromGui(i, ev.value),
            else => {},
        };
    }

    pub fn setSnap(w: *Window, spec: agent.Snap) !void {
        const fields = .{ &w.stage.snap.move, &w.stage.snap.rotate, &w.stage.snap.scale };
        const values = [3]?f32{ spec.move, spec.rotate, spec.scale };
        for (values, [3]f32{ 100, 360, 100 }) |value, max| {
            if (value) |v| if (!std.math.isFinite(v) or v < 0.01 or v > max) return CommandError.InvalidArg;
        }
        inline for (fields, values, w.panels.snap_nodes) |field, value, node| {
            if (value) |v| {
                if (w.panels.controls.value(node) != v) try w.panels.controls.setValue(node, v);
                field.* = w.panels.controls.value(node).?;
            }
        }
        if (spec.enabled) |enabled| w.stage.snap.enabled = enabled;
        try w.toolbar();
    }

    fn snapFromGui(w: *Window, i: usize, v: f32) !void {
        switch (i) {
            0 => if (v != w.stage.snap.move) try w.action(.set_snap, .{ .move = v }),
            1 => if (v != w.stage.snap.rotate) try w.action(.set_snap, .{ .rotate = v }),
            2 => if (v != w.stage.snap.scale) try w.action(.set_snap, .{ .scale = v }),
            else => unreachable,
        }
    }

    fn commitText(w: *Window, commit: bool) !void {
        const edit = w.panels.editing orelse return;
        if (edit == .palette and commit) {
            const text = std.mem.trim(u8, w.panels.text.value(), " \t\r\n");
            const call = agent.readCall(text);
            var matches: [std.enums.values(agent.Name).len]Match = undefined;
            const results = paletteResults(text, &matches);
            if (results.len != 0 and call.args.len == 0) {
                const name = results[w.palette_index].name;
                for (agent.schema(name).args) |argument| {
                    if (!argument.required) continue;
                    var buf: [512]u8 = undefined;
                    w.panels.text.setValue(try std.fmt.bufPrint(&buf, "{s} {s}", .{ @tagName(name), agent.schema(name).example }));
                    w.palette_index = 0;
                    return w.updatePalette();
                }
            }
            return w.runPalette(text);
        }
        defer w.panels.finishText() catch {};
        if (!commit) return;
        const text = std.mem.trim(u8, w.panels.text.value(), " \t\r\n");
        switch (edit) {
            .palette => unreachable,
            .name => |id| {
                var ref: [24]u8 = undefined;
                try w.action(.rename, .{ .ref = try std.fmt.bufPrint(&ref, "#{d}", .{id}), .name = text });
            },
            .prop => |item| {
                const n = try std.fmt.parseFloat(f32, text);
                if (!std.math.isFinite(n)) return CommandError.InvalidNumber;
                try w.updateProp(item.index, w.panels.numeric(item.index, item.field, n), true);
            },
            .snap => |i| {
                const n = try std.fmt.parseFloat(f32, text);
                if (!std.math.isFinite(n)) return CommandError.InvalidNumber;
                try w.snapFromGui(i, std.math.clamp(n, 0.01, if (i == 1) @as(f32, 360) else 100));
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
        if (w.panels.editing != null and !(try w.panels.contains(w.panels.edit_node, p))) {
            if (w.panels.paletteOpen()) return w.commitText(false);
            try w.commitText(true);
        }
        if (w.viewportHit(p)) {
            try w.finishProp();
            try w.panels.controls.blur();
            if (alt) {
                w.capture = .{ .button = sdl.SDL_BUTTON_LEFT, .pan = w.model.mode == .@"2d", .point = p };
            } else if (!try w.beginDrag(p) and !w.stage.previewVisible()) {
                try w.actionRef(.select_path, if (w.stage.ray(p)) |ray| w.stage.pick(&w.model, ray) else null);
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
                try w.action(.pan, .{ .from = capture.point, .to = p });
            } else {
                try w.action(.orbit, .{ .dx = p[0] - capture.point[0], .dy = p[1] - capture.point[1] });
            }
            capture.point = p;
        } else if (w.viewport_drag) |d| {
            const ray = w.stage.ray(p) orelse return;
            const trs = d.data.sample(ray, w.stage.snap) orelse return;
            const rotation_changed = d.data.tool == .rotate and !std.meta.eql(trs.rotation, d.start.transform.rotation);
            // The inspector derives Euler angles from the quaternion, including near gimbal lock.
            const hint = if (rotation_changed) null else d.start.rotation_hint;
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
            try w.commitEdit(d.start);
            try w.inspector();
            return;
        }
        const asset = w.asset_press;
        defer w.asset_press = null;
        if (asset != null and w.viewportHit(p)) {
            try w.panels.controls.pointerCancel(1);
            try w.drain();
            w.stage.suspendPreview();
            w.placeFromGui(asset.?, w.placePoint(p)) catch |err| {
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
            if (try w.panels.assetAtPoint(p) == i) try w.previewFromGui(i) else try w.inspector();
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
        if (w.panels.paletteOpen() and (k == .up or k == .down)) {
            w.palette_index = if (k == .up) w.palette_index -| 1 else w.palette_index + 1;
            try w.updatePalette();
        } else if (w.panels.editing != null) {
            switch (k) {
                .enter => try w.commitText(true),
                .escape => try w.commitText(false),
                else => {
                    _ = w.panels.text.key(k, mods);
                    if (w.panels.paletteOpen()) {
                        w.palette_index = 0;
                        try w.updatePalette();
                    }
                },
            }
        } else if (k == .escape and w.viewport_drag != null) {
            try w.cancel();
        } else if (k == .delete) {
            try w.action(.delete, .{});
        } else {
            if (!try w.panels.controls.key(k, mods) and k == .f2) {
                if (w.selected() != null) try w.action(.begin_rename, .{});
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
                    for (bindings.shortcuts) |binding| {
                        if (binding.key == e.key.key and binding.ctrl == mods.ctrl and binding.shift == mods.shift and !mods.alt) {
                            try bindings.run(w, binding.action);
                            return;
                        }
                    }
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
            if (err == CommandError.AssetBakeFailed) return; // The importer already reported the file diagnostic.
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
                    try w.action(.zoom, .{ .point = p, .steps = if (m.flipped) -m.dy else m.dy });
                } else {
                    try w.panels.controls.wheel(p[0], p[1], -m.dx * 44, -m.dy * 44);
                    try w.drain();
                }
            },
            .sdl => |raw_event| try w.raw(ctx, raw_event),
            .text => |bytes| if (w.panels.editing != null) {
                w.panels.text.insertText(bytes);
                if (w.panels.paletteOpen()) {
                    w.palette_index = 0;
                    try w.updatePalette();
                }
            },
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

    pub fn openPalette(w: *Window) !void {
        w.palette_index = 0;
        try w.panels.palette();
        try w.updatePalette();
    }

    const Match = struct { name: agent.Name, score: usize };

    fn paletteResults(text: []const u8, matches: []Match) []Match {
        const needle = agent.readCall(text).name;
        var len: usize = 0;
        for (std.enums.values(agent.Name)) |name| {
            const tag = @tagName(name);
            var at: usize = 0;
            var score: usize = 0;
            for (needle) |letter| {
                const next = std.mem.indexOfScalarPos(u8, tag, at, std.ascii.toLower(letter)) orelse break;
                score += next - at;
                at = next + 1;
            } else {
                matches[len] = .{ .name = name, .score = 8 * score + tag.len - needle.len };
                len += 1;
            }
        }
        std.mem.sort(Match, matches[0..len], {}, struct {
            fn less(_: void, x: Match, y: Match) bool {
                if (x.score != y.score) return x.score < y.score;
                return std.mem.lessThan(u8, @tagName(x.name), @tagName(y.name));
            }
        }.less);
        return matches[0..len];
    }

    fn updatePalette(w: *Window) !void {
        var matches: [std.enums.values(agent.Name).len]Match = undefined;
        const results = paletteResults(w.panels.text.value(), &matches);
        w.palette_index = @min(w.palette_index, results.len -| 1);
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        if (results.len == 0) try out.writer.writeAll("No matching commands");
        const start = w.palette_index -| 5;
        for (results[start..@min(start + 6, results.len)], start..) |match, i| {
            try out.writer.print("{s} {s}  {s}\n", .{ if (i == w.palette_index) ">" else " ", @tagName(match.name), agent.schema(match.name).description });
        }
        try w.panels.paletteMatches(out.written());
    }

    fn runPalette(w: *Window, text: []const u8) !void {
        const call = agent.readCall(text);
        var matches: [std.enums.values(agent.Name).len]Match = undefined;
        const results = paletteResults(text, &matches);
        if (results.len == 0) return CommandError.UnknownCommand;
        const name = results[w.palette_index].name;
        try w.panels.finishText();
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        const code = try agent.reply(w, @tagName(name), call.args, &out.writer);
        try w.panels.say("{s}{s}", .{ if (code == 0) "" else "Command failed ", out.written() });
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
        const animated = try w.stage.step(&w.model, dt);
        if (animated and w.journal.path != null) w.journal.waiting +|= 1;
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

    fn registerAgent(w: *Window, ctx: *host.app.Context) !void {
        try agent.register(Window, w, ctx, options.script != null);
    }
};

const AssetSession = struct {
    catalog: importer.Catalog,
    journal: Journal,

    pub fn openRoot(session: *AssetSession, path: []const u8) !usize {
        const before = session.catalog.roots.len;
        const index = try session.catalog.addRoot(path);
        try session.journal.openRoots(session.catalog.roots[before..]);
        return index;
    }

    pub fn openAsset(session: *AssetSession, path: []const u8) !usize {
        const before = session.catalog.roots.len;
        const result = session.catalog.openAsset(path);
        try session.journal.openRoots(session.catalog.roots[before..]);
        return result;
    }

    pub fn showDiagnostics(_: *AssetSession) void {}
};

pub fn main(init: std.process.Init) !void {
    io = init.io;
    const code = run(init) catch |err| switch (err) {
        error.Usage => blk: {
            std.debug.print("{s}{s}", .{ usage, cli.usage });
            break :blk 1;
        },
        else => cli.report(io, err) catch 3,
    };
    if (code != 0) std.process.exit(code);
}

fn run(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var roots: std.ArrayList([]const u8) = .empty;
    var passthrough: std.ArrayList([*:0]const u8) = .empty;
    try passthrough.append(arena, args[0]);
    var cache: ?[]const u8 = null;
    var check: ?[]const u8 = null;
    var shot: ?[]const u8 = null;
    var record: ?[]const u8 = null;
    var scene: ?[]const u8 = null;
    var scene_baker: ?[]const u8 = null;
    var mode: model.Mode = .@"3d";
    const exe = std.fs.path.stem(std.fs.path.basename(args[0]));
    const is_cli = std.mem.eql(u8, exe, "gk-scene");
    var headless = false;
    var fixed = false;
    var out_arg: ?usize = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const key = args[i];
        if (!std.mem.startsWith(u8, key, "--")) break;
        if (std.mem.eql(u8, key, "--help")) {
            std.debug.print("{s}", .{if (is_cli) cli.usage else usage});
            return 0;
        }
        if (std.mem.startsWith(u8, key, "--gk-")) {
            try passthrough.append(arena, key);
            if (std.mem.eql(u8, key, "--gk-headless")) headless = true;
            if (std.mem.eql(u8, key, "--gk-fixed-step")) fixed = true;
            if (std.mem.eql(u8, key, "--gk-script") or std.mem.eql(u8, key, "--gk-out") or std.mem.eql(u8, key, "--gk-record") or std.mem.eql(u8, key, "--gk-seed") or std.mem.eql(u8, key, "--gk-fixed-step")) {
                i += 1;
                if (i == args.len) return error.Usage;
                if (std.mem.eql(u8, key, "--gk-out")) out_arg = passthrough.items.len;
                try passthrough.append(arena, args[i]);
            }
            continue;
        }
        i += 1;
        if (i == args.len) return error.Usage;
        const value = args[i];
        if (std.mem.eql(u8, key, "--root")) {
            try roots.append(arena, value);
        } else if (std.mem.eql(u8, key, "--cache")) {
            cache = value;
        } else if (std.mem.eql(u8, key, "--check")) {
            check = value;
        } else if (std.mem.eql(u8, key, "--shot")) {
            shot = value;
        } else if (std.mem.eql(u8, key, "--record")) {
            record = value;
        } else if (std.mem.eql(u8, key, "--scene")) {
            scene = value;
        } else if (std.mem.eql(u8, key, "--scene-baker")) {
            scene_baker = value;
        } else if (std.mem.eql(u8, key, "--mode")) {
            mode = std.meta.stringToEnum(model.Mode, value) orelse return error.Usage;
        } else return error.Usage;
    }
    if (i < args.len and std.mem.eql(u8, args[i], "help")) return cli.help(io, args[i + 1 ..]);
    const job: ?cli.Job = if (i < args.len) try cli.parse(arena, args[i..]) else if (is_cli) return error.Usage else null;
    if (job) |j| {
        if (check != null or shot != null) return error.Usage;
        if (j == .script) check = j.script;
    }
    const data = init.environ_map.get("XDG_CACHE_HOME") orelse
        try std.fs.path.join(arena, &.{ init.environ_map.get("HOME") orelse ".", ".cache" });
    options = .{
        .roots = roots.items,
        .cache = cache orelse try std.fs.path.join(arena, &.{ data, "gabkit", "scene-edit" }),
        .mode = mode,
        .record = record,
        .scene = scene,
        .scene_baker = scene_baker,
        .cli_job = job,
    };
    if (check != null or shot != null) {
        var script: host.agent.Script = .{ .steps = &.{} };
        if (check) |path| {
            const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch return error.ScriptIoFailure;
            var diagnostics: std.zon.parse.Diagnostics = undefined;
            script = host.agent.format.parse(a, arena, try arena.dupeSentinel(u8, bytes, 0), &diagnostics) catch |err| {
                if (err == error.ParseZon) std.debug.print("{f}\n", .{diagnostics.fmt(path)});
                return err;
            };
            if (host.agent.format.validate(script)) |problem| {
                std.debug.print("{s} step {d}: {s}\n", .{ path, problem.step, problem.message });
                return CommandError.InvalidArg;
            }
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
        try host.agent.format.serialize(script, &out.writer);
        options.script = out.written();
    }
    const offscreen = job != null or check != null or shot != null;
    if (offscreen and !headless) try passthrough.append(arena, "--gk-headless");
    if ((offscreen or record != null) and !fixed) try passthrough.appendSlice(arena, &.{ "--gk-fixed-step", std.fmt.comptimePrint("{d}", .{default_hz}) });
    const argv = try arena.allocSentinel([*c]u8, passthrough.items.len, null);
    for (passthrough.items, argv) |arg, *ptr| ptr.* = @constCast(arg);
    if (job) |j| {
        if (j == .commands and cli.assetOnly(j.commands)) {
            var bad: []const u8 = "";
            const parsed = host.agent.flags.parse(argv, &bad) catch {
                std.debug.print("scene-edit: invalid host flag {s}\n", .{bad});
                return CommandError.InvalidArg;
            };
            var session: AssetSession = .{
                .catalog = try importer.Catalog.init(a, io, options.roots, options.cache),
                .journal = .{ .path = options.record, .fixed_hz = parsed.flags.fixed_hz },
            };
            defer session.catalog.deinit(null);
            defer session.journal.deinit();
            try session.journal.recordInitial(mode, session.catalog.roots);
            const code = try cli.execute(&session, io, j.commands, agent.replyAsset);
            try session.journal.save(io);
            return code;
        }
    }
    const out_path = if (out_arg) |index| std.mem.span(passthrough.items[index]) else ".";
    options.out_dir = try Dir.cwd().createDirPathOpen(io, out_path, .{});
    defer options.out_dir.close(io);
    var out_buffer: [Dir.max_path_bytes]u8 = undefined;
    const out_len = try options.out_dir.realPath(io, &out_buffer);
    options.out_path = try arena.dupeSentinel(u8, out_buffer[0..out_len], 0);
    if (out_arg) |index| {
        if (!std.mem.eql(u8, out_path, ".")) argv[index] = @constCast(options.out_path.ptr);
    }
    const rc = host.app.Callbacks(Window).run(@intCast(argv.len), argv.ptr);
    if (exit_code != 0) return exit_code;
    if (rc != 0 and job != null) return cli.report(io, error.HostIoFailure);
    return @intCast(rc);
}
