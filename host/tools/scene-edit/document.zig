//! A `*.scene.zon` file open in the editor (docs/scene-edit.md "Scene files"). The objects come from the scene bake
//! (`gk-asset-bake scene outline`): every instance and variant expanded, with names, transforms, components and the file
//! each object came from. The open file's own objects are edited in its text through `zon_edit` (comments and layout
//! kept); objects that an instance or a variant's base brings in are shown and not edited (prefab mode is 0.4.0). Every
//! edit is written to the file at once and baked again; a bake that rejects it takes the old text back. Undo and redo
//! write the text before or after a step.
const std = @import("std");
const host = @import("gk_host");
const g3 = @import("gk_scene3d");
const bake = @import("gk_asset_bake");
const props = @import("gk_ui_controls").props;
const CommandError = @import("command-error.zig").CommandError;
const zon_edit = host.ui.zon_edit;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Object = struct {
    name: []const u8,
    /// The name path below the root (`"Keep1/Glow"`; the root's is empty): the text its key hashes.
    path: []const u8,
    parent: ?u32,
    local: g3.Trs,
    /// The rotation in Euler XYZ degrees: as the file writes it for the file's own objects.
    euler: [3]f32,
    active: bool,
    exported: bool,
    /// The scene file the object came from (this file, a prefab it instances or the base it extends).
    origin: []const u8,
    /// The object's own node in the open file (a `zon_edit` pre-order ordinal). Null for an object that an instance or
    /// the base of a variant brings in: shown, not edited.
    source: ?u32,
    /// The object's line is an `.instance`: its transform is the file's, what it brings in is not.
    instance: bool,
    mesh: ?Mesh,
};

pub const Mesh = struct { asset: u64, metallic: ?f32 = null, roughness: ?f32 = null };

const Step = struct { label: []u8, before: []u8, after: []u8 };

/// A loaded outline: every object and its components, all in `arena`.
const View = struct {
    arena: std.heap.ArenaAllocator,
    objects: []Object,
    /// The scene's component tables as the bake prints them: `{ "light": [{ "object": 2, "value": {...} }], ... }`.
    components: std.json.Value,
};

pub const Document = struct {
    gpa: Allocator,
    io: Io,
    /// The asset root, absolute.
    root: []const u8,
    /// The scene's path in the root (`landmarks/beacon_gate.scene.zon`).
    path: []const u8,
    /// The file, absolute.
    file: []const u8,
    /// A `gk-asset-bake` built with the game's scene components (`addAssets(.., .scene_components = ..)`); null bakes
    /// in the editor, which knows the built-in components only.
    baker: ?[]const u8,
    /// Holds `root`, `path`, `file` and `baker`.
    names: std.heap.ArenaAllocator,
    /// The text the editor last read or wrote.
    text: []u8,
    view: View,
    /// The last bake's errors and warnings (`path:line:col: severity: message`).
    diagnostics: std.ArrayList([]u8) = .empty,
    history: std.ArrayList(Step) = .empty,
    cursor: usize = 0,
    mtime_floor: i96 = 0,

    /// Opens the scene at `path` in the asset root `root`. A file the bake rejects still opens, with no objects and the
    /// diagnostics saying why: fix it and `reload`.
    pub fn open(gpa: Allocator, io: Io, root: []const u8, path: []const u8, baker: ?[]const u8) !Document {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        var d: Document = .{
            .gpa = gpa,
            .io = io,
            .root = try arena.allocator().dupe(u8, root),
            .path = try arena.allocator().dupe(u8, path),
            .file = try std.fs.path.join(arena.allocator(), &.{ root, path }),
            .baker = if (baker) |b| try arena.allocator().dupe(u8, b) else null,
            .names = arena,
            .text = &.{},
            .view = .{ .arena = .init(gpa), .objects = &.{}, .components = .null },
        };
        errdefer d.deinit();
        d.text = Io.Dir.cwd().readFileAlloc(io, d.file, gpa, .limited(16 << 20)) catch |err| switch (err) {
            error.FileNotFound => return CommandError.NoSuchFile,
            else => |e| return e,
        };
        d.replaceView() catch |err| switch (err) {
            CommandError.SceneBakeRejected, CommandError.ParseZon => {},
            else => return err,
        };
        return d;
    }

    pub fn deinit(d: *Document) void {
        d.view.arena.deinit();
        for (d.history.items) |s| d.freeStep(s);
        d.history.deinit(d.gpa);
        for (d.diagnostics.items) |m| d.gpa.free(m);
        d.diagnostics.deinit(d.gpa);
        d.gpa.free(d.text);
        d.names.deinit();
        d.* = undefined;
    }

    fn freeStep(d: *Document, s: Step) void {
        d.gpa.free(s.label);
        d.gpa.free(s.before);
        d.gpa.free(s.after);
    }

    pub fn objects(d: *const Document) []const Object {
        return d.view.objects;
    }

    /// The components of object `index`, as JSON: `{ "mesh": {...}, "light": {...} }`.
    pub fn writeComponents(d: *const Document, index: u32, w: *std.Io.Writer) !void {
        try w.writeByte('{');
        var first = true;
        if (d.view.components != .object) return w.writeByte('}');
        var it = d.view.components.object.iterator();
        while (it.next()) |table| for (table.value_ptr.array.items) |row| {
            if (row.object.get("object").?.integer != index) continue;
            try w.print("{s}{f}:{f}", .{ if (first) "" else ",", std.json.fmt(table.key_ptr.*, .{}), std.json.fmt(row.object.get("value").?, .{}) });
            first = false;
        };
        try w.writeByte('}');
    }

    // --- edits ------------------------------------------------------------------------------------------------------

    fn editable(d: *const Document, index: u32) !zon_edit.NodeRef {
        if (index >= d.view.objects.len) return CommandError.NoSuchObject;
        return .{ .ordinal = d.view.objects[index].source orelse return CommandError.ReadOnlyObject };
    }

    /// Writes object `index`'s local transform to the file: `euler` is the rotation as the file writes it (null derives
    /// it from the quaternion). Fields at their default are removed, as the canonical writer leaves them out.
    pub fn setTransform(d: *Document, index: u32, t: g3.Trs, euler: ?[3]f32) !void {
        const ref = try d.editable(index);
        var src = try d.source();
        defer src.deinit();
        var buf: [160]u8 = undefined;
        const p = [3]f32{ t.translation.x, t.translation.y, t.translation.z };
        try setOrClear(&src, ref, "position", if (std.meta.eql(p, .{ 0, 0, 0 })) null else try vec3(&buf, p));
        const r = euler orelse props.rotationToDegrees(.{ t.rotation.x, t.rotation.y, t.rotation.z, t.rotation.w });
        try setOrClear(&src, ref, "rotation", if (std.meta.eql(r, .{ 0, 0, 0 })) null else try vec3(&buf, r));
        const s = [3]f32{ t.scale.x, t.scale.y, t.scale.z };
        const scale_text: ?[]const u8 = if (s[0] == s[1] and s[1] == s[2])
            (if (s[0] == 1) null else try std.fmt.bufPrint(&buf, "{d}", .{s[0]}))
        else
            try vec3(&buf, s);
        try setOrClear(&src, ref, "scale", scale_text);
        try d.commit("set transform", src.text());
    }

    /// Sets field `field` of object `index` (`"active"`, `"light.range"`, `"light"` for a whole component) to `value`,
    /// written as ZON (`8.2`, `.{ 255, 90, 24 }`, `.point`). A component the object lacks is added.
    pub fn setField(d: *Document, index: u32, field: []const u8, value: []const u8) !void {
        const ref = try d.editable(index);
        var parts: [8][]const u8 = undefined;
        const path = try split(field, &parts);
        try oneExpression(d.gpa, value);
        var src = try d.source();
        defer src.deinit();
        src.setField(ref, path, value) catch |err| return mapEdit(err);
        try d.commit("set field", src.text());
    }

    /// Removes field `field` of object `index`, so it takes its default (a whole component: the object no longer has it).
    pub fn clearField(d: *Document, index: u32, field: []const u8) !void {
        const ref = try d.editable(index);
        var parts: [8][]const u8 = undefined;
        const path = try split(field, &parts);
        var src = try d.source();
        defer src.deinit();
        src.removeField(ref, path) catch |err| return mapEdit(err);
        try d.commit("clear field", src.text());
    }

    pub fn canUndo(d: *const Document) bool {
        return d.cursor > 0;
    }

    pub fn canRedo(d: *const Document) bool {
        return d.cursor < d.history.items.len;
    }

    /// Puts the text before the last step (or after the next one) back into the file and bakes it.
    pub fn undo(d: *Document, redo: bool) !bool {
        if (if (redo) !d.canRedo() else !d.canUndo()) return false;
        const step = d.history.items[if (redo) d.cursor else d.cursor - 1];
        try d.checkDisk();
        try d.write(if (redo) step.after else step.before);
        d.replaceView() catch |err| {
            // The step's text no longer bakes (a prefab it uses changed): the file keeps it, as a hand edit would.
            if (redo) d.cursor += 1 else d.cursor -= 1;
            return err;
        };
        if (redo) d.cursor += 1 else d.cursor -= 1;
        return true;
    }

    /// Reads the file again and bakes it: after an edit by hand or another tool. The undo steps no longer apply when the
    /// text changed.
    pub fn reload(d: *Document) !void {
        const disk = try Io.Dir.cwd().readFileAlloc(d.io, d.file, d.gpa, .limited(16 << 20));
        if (std.mem.eql(u8, disk, d.text)) {
            d.gpa.free(disk);
        } else {
            d.gpa.free(d.text);
            d.text = disk;
            d.dropHistory();
        }
        try d.replaceView();
    }

    fn dropHistory(d: *Document) void {
        for (d.history.items) |s| d.freeStep(s);
        d.history.clearRetainingCapacity();
        d.cursor = 0;
    }

    fn source(d: *const Document) !zon_edit.Source {
        return zon_edit.Source.initChecked(d.gpa, d.text, .zon) catch |err| switch (err) {
            error.ParseZon => CommandError.ParseZon,
            else => |e| e,
        };
    }

    /// Writes `after`, bakes it and records the step; a bake that rejects it takes the old text back.
    fn commit(d: *Document, label: []const u8, after: []const u8) !void {
        if (std.mem.eql(u8, after, d.text)) return;
        try d.checkDisk();
        const before = try d.gpa.dupe(u8, d.text);
        defer d.gpa.free(before);
        try d.write(after);
        d.replaceView() catch |err| {
            const rejected = d.diagnostics;
            d.diagnostics = .empty;
            defer {
                for (d.diagnostics.items) |m| d.gpa.free(m);
                d.diagnostics.deinit(d.gpa);
                d.diagnostics = rejected;
            }
            try d.write(before);
            d.replaceView() catch {};
            return err;
        };
        try d.history.ensureUnusedCapacity(d.gpa, 1);
        const step: Step = .{ .label = try d.gpa.dupe(u8, label), .before = try d.gpa.dupe(u8, before), .after = try d.gpa.dupe(u8, after) };
        for (d.history.items[d.cursor..]) |s| d.freeStep(s);
        d.history.shrinkRetainingCapacity(d.cursor);
        d.history.appendAssumeCapacity(step);
        d.cursor += 1;
    }

    /// The file must still hold what the editor last wrote: another writer's text is never overwritten.
    fn checkDisk(d: *Document) !void {
        const disk = try Io.Dir.cwd().readFileAlloc(d.io, d.file, d.gpa, .limited(16 << 20));
        defer d.gpa.free(disk);
        if (!std.mem.eql(u8, disk, d.text)) return CommandError.ChangedOnDisk;
    }

    /// Replaces the file atomically with `text` (a watcher never reads half of it) and keeps it as `d.text`.
    fn write(d: *Document, text: []const u8) !void {
        const copy = try d.gpa.dupe(u8, text);
        errdefer d.gpa.free(copy);
        var dir = try Io.Dir.cwd().openDir(d.io, std.fs.path.dirname(d.file) orelse ".", .{});
        defer dir.close(d.io);
        var af = try dir.createFileAtomic(d.io, std.fs.path.basename(d.file), .{ .replace = true });
        defer af.deinit(d.io);
        try af.file.writeStreamingAll(d.io, text);
        // Two writes in one file-system clock tick still differ for a watcher that compares modification times.
        const now = Io.Timestamp.now(d.io, .real).nanoseconds;
        d.mtime_floor = @max(now, d.mtime_floor + 2_000_000);
        try af.file.setTimestamps(d.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = d.mtime_floor } } });
        try af.replace(d.io);
        d.gpa.free(d.text);
        d.text = copy;
    }

    fn replaceView(d: *Document) !void {
        const view = try d.outline();
        d.view.arena.deinit();
        d.view = view;
    }

    // --- the bake -----------------------------------------------------------------------------------------------------

    const OutlineJson = struct {
        ok: bool,
        diagnostics: []const struct { severity: []const u8, location: []const u8, message: []const u8 },
        objects: ?[]const struct {
            index: u32,
            parent: ?u32,
            name: []const u8,
            path: []const u8,
            position: [3]f32,
            rotation: [4]f32,
            scale: [3]f32,
            active: bool,
            exported: bool,
            origin: []const u8,
        } = null,
        components: ?struct {
            mesh: ?[]const struct { object: u32, value: struct { asset: struct { id: u64 }, metallic: ?f32 = null, roughness: ?f32 = null } } = null,
        } = null,
    };

    const SourceObject = struct {
        name: ?[]const u8 = null,
        mount: ?[]const u8 = null,
        instance: ?[]const u8 = null,
        rotation: ?[3]f32 = null,
        children: []const SourceObject = &.{},
    };

    /// Bakes the file as it is on disk and builds the view; on a bake error the diagnostics say why.
    fn outline(d: *Document) !View {
        var arena = std.heap.ArenaAllocator.init(d.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const json = if (d.baker) |exe| blk: {
            const run = try std.process.run(a, d.io, .{ .argv = &.{ exe, "scene", "outline", d.root, d.path } });
            if (run.stdout.len == 0) {
                try d.setDiagnostics(&.{try std.fmt.allocPrint(a, "{s}: {s}", .{ exe, run.stderr })});
                return CommandError.SceneBakeRejected;
            }
            break :blk run.stdout;
        } else blk: {
            var out: Io.Writer.Allocating = .init(a);
            _ = try bake.scene_bake.outline(d.gpa, d.io, &bake.scene_bake.builtin_only, d.root, d.path, &out.writer);
            break :blk out.written();
        };
        const parsed = try std.json.parseFromSliceLeaky(OutlineJson, a, json, .{ .ignore_unknown_fields = true });
        var lines: std.ArrayList([]const u8) = .empty;
        for (parsed.diagnostics) |m| try lines.append(a, try std.fmt.allocPrint(a, "{s}: {s}: {s}", .{ m.location, m.severity, m.message }));
        try d.setDiagnostics(lines.items);
        const list = parsed.objects orelse return CommandError.SceneBakeRejected;

        // The open file's own objects, by flattened path: a pre-order walk in the order `zon_edit` counts nodes.
        const text = try a.dupeSentinel(u8, d.text, 0);
        var zon_diag: std.zon.parse.Diagnostics = undefined;
        const doc = std.zon.parse.fromSlice(struct { root: SourceObject }, .{ .gpa = a, .arena = a, .source = text, .diagnostics = &zon_diag, .ignore_unknown_fields = true }) catch return CommandError.ParseZon;
        var own: std.StringHashMapUnmanaged(struct { ordinal: u32, node: *const SourceObject }) = .empty;
        var ordinal: u32 = 0;
        try mapSource(a, &own, &doc.root, "", &ordinal);

        const out = try a.alloc(Object, list.len);
        for (list, out) |o, *obj| {
            const mine = own.get(o.path);
            const q: g3.Quat = .{ .x = o.rotation[0], .y = o.rotation[1], .z = o.rotation[2], .w = o.rotation[3] };
            obj.* = .{
                .name = o.name,
                .path = o.path,
                .parent = o.parent,
                .local = .{ .translation = .{ .x = o.position[0], .y = o.position[1], .z = o.position[2] }, .rotation = q, .scale = .{ .x = o.scale[0], .y = o.scale[1], .z = o.scale[2] } },
                .euler = if (mine) |m| m.node.rotation orelse .{ 0, 0, 0 } else props.rotationToDegrees(o.rotation),
                .active = o.active,
                .exported = o.exported,
                .origin = o.origin,
                .source = if (mine) |m| m.ordinal else null,
                .instance = if (mine) |m| m.node.instance != null else false,
                .mesh = null,
            };
        }
        if (parsed.components) |c| if (c.mesh) |rows| for (rows) |r| {
            out[r.object].mesh = .{ .asset = r.value.asset.id, .metallic = r.value.metallic, .roughness = r.value.roughness };
        };
        const all = try std.json.parseFromSliceLeaky(struct { components: std.json.Value = .null }, a, json, .{ .ignore_unknown_fields = true });
        return .{ .arena = arena, .objects = out, .components = all.components };
    }

    fn setDiagnostics(d: *Document, lines: []const []const u8) !void {
        for (d.diagnostics.items) |m| d.gpa.free(m);
        d.diagnostics.clearRetainingCapacity();
        try d.diagnostics.ensureTotalCapacity(d.gpa, lines.len);
        for (lines) |l| d.diagnostics.appendAssumeCapacity(try d.gpa.dupe(u8, l));
    }
};

fn mapSource(a: Allocator, own: anytype, node: *const Document.SourceObject, path: []const u8, ordinal: *u32) !void {
    try own.put(a, path, .{ .ordinal = ordinal.*, .node = node });
    ordinal.* += 1;
    for (node.children) |*ch| {
        const name = ch.name orelse "";
        const seg = if (ch.mount) |m| try std.fmt.allocPrint(a, "{s}/{s}", .{ m, name }) else name;
        const child = if (path.len == 0) seg else try std.fmt.allocPrint(a, "{s}/{s}", .{ path, seg });
        try mapSource(a, own, ch, child, ordinal);
    }
}

fn setOrClear(src: *zon_edit.Source, ref: zon_edit.NodeRef, field: []const u8, value: ?[]const u8) !void {
    (if (value) |v| src.setField(ref, &.{field}, v) else src.removeField(ref, &.{field})) catch |err| return mapEdit(err);
}

fn mapEdit(err: zon_edit.Error) anyerror {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ParseZon, error.InvalidValue, error.NotARecord => CommandError.ParseZon,
        error.NodeNotFound => CommandError.NoSuchObject,
        else => CommandError.InvalidArg,
    };
}

fn vec3(buf: []u8, v: [3]f32) ![]const u8 {
    return std.fmt.bufPrint(buf, ".{{ {d}, {d}, {d} }}", .{ v[0], v[1], v[2] });
}

/// `light.range` to `{ "light", "range" }`. Object fields such as `name`, `children` and `instance` change the tree, which
/// the editor does not do in a scene file yet.
/// `value` must be one whole ZON expression on its own, so splicing it in cannot close the object and add fields
/// (`1 }, .instance = "x.scene.zon", .{ ...`).
fn oneExpression(gpa: Allocator, value: []const u8) !void {
    const text = try gpa.dupeSentinel(u8, value, 0);
    defer gpa.free(text);
    var ast = try std.zig.Ast.parse(gpa, text, .{ .mode = .zon });
    defer ast.deinit(gpa);
    if (ast.errors.len != 0) return CommandError.InvalidArg;
}

fn split(field: []const u8, parts: *[8][]const u8) ![]const []const u8 {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, field, '.');
    while (it.next()) |p| {
        if (p.len == 0 or n == parts.len) return CommandError.InvalidArg;
        parts[n] = p;
        n += 1;
    }
    for ([_][]const u8{ "name", "children", "instance", "mount", "overrides" }) |f| if (std.mem.eql(u8, parts[0], f)) return CommandError.InvalidArg;
    return parts[0..n];
}
