//! Agent commands use the same edit and viewport paths as window input.
const std = @import("std");
const host = @import("gk_host");
const g3 = @import("gk_scene3d");
const model = @import("model.zig");
const giz = @import("gizmo.zig");
const picking = @import("picking.zig");
const queries = @import("queries.zig");
const seeing = @import("seeing.zig");
const props = @import("gk_ui_controls").props;
const a = std.heap.c_allocator;

fn parse(comptime T: type, arena: std.mem.Allocator, input_args: []const u8) !T {
    const args = std.mem.trim(u8, input_args, " \t\r\n");
    if (args.len == 0 or std.mem.startsWith(u8, args, "{")) {
        return std.json.parseFromSliceLeaky(T, arena, if (args.len == 0) "{}" else args, .{ .allocate = .alloc_always }) catch return error.InvalidArg;
    }
    const input = try arena.dupeSentinel(u8, args, 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(T, .{ .gpa = a, .arena = arena, .source = input, .diagnostics = &diagnostics }) catch |err| {
        if (err == error.ParseZon) std.debug.print("{f}\n", .{diagnostics.fmt("scene-edit command")});
        return err;
    };
}

const Agent = host.agent.Agent;
const Writer = std.Io.Writer;

pub const Name = enum {
    select_path,
    preview_asset,
    place_asset,
    set_transform,
    rename,
    duplicate,
    delete,
    reparent,
    undo,
    redo,
    frame,
    play_clip,
    pause_clip,
    toggle_clip,
    set_mode,
    set_tool,
    set_space,
    set_snap,
    return_to_scene,
    reload,
    open_root,
    bake,
    set_camera,
    orbit,
    pan,
    zoom,
    isolate,
    show,
    hide,
    scene,
    object,
    asset,
    assets,
    camera,
    screen_pos,
    diagnostics,
    history,
    shot,
    turntable,
    selection,
    handles,
    reserve_ids,
    begin_rename,
    palette,
};

pub const Ref = struct { ref: ?[]const u8 = null };
const AssetPath = struct { path: []const u8 };
const Preview = struct { path: []const u8, root: ?usize = null, root_path: ?[]const u8 = null };
pub const Place = struct { path: []const u8, root: ?usize = null, root_path: ?[]const u8 = null, position: [3]f32 = .{ 0, 0, 0 } };
pub const Transform = struct {
    ref: ?[]const u8 = null,
    position: ?[3]f32 = null,
    rotation: ?[3]f32 = null,
    scale: ?[3]f32 = null,
    quaternion: ?[4]f32 = null,

    fn apply(t: Transform, initial: g3.Trs) g3.Trs {
        return .{
            .translation = if (t.position) |p| picking.vec(p) else initial.translation,
            .rotation = if (t.quaternion) |q| picking.quat(q) else if (t.rotation) |r| picking.quat(props.rotationFromDegrees(r)) else initial.rotation,
            .scale = if (t.scale) |s| picking.vec(s) else initial.scale,
        };
    }
};
const Rename = struct { ref: ?[]const u8 = null, name: []const u8 };
const Reparent = struct { ref: ?[]const u8 = null, parent: ?[]const u8 = null };
const Play = struct { clip: ?[]const u8 = null, time: ?f32 = null, playing: bool = true };
const Mode = struct { mode: model.Mode };
const Tool = struct { tool: giz.Tool };
const Space = struct { local: bool };
pub const Snap = struct { enabled: ?bool = null, move: ?f32 = null, rotate: ?f32 = null, scale: ?f32 = null };
const Root = struct { root: []const u8 };
const Orbit = struct { dx: f32, dy: f32 };
const Pan = struct { from: [2]f32, to: [2]f32 };
const Zoom = struct { point: [2]f32, steps: f32 };
const Assets = struct { root: ?[]const u8 = null, filter: ?[]const u8 = null, offset: usize = 0, limit: ?usize = null };
const History = struct { script: bool = false, path: ?[]const u8 = null, offset: usize = 0, limit: ?usize = null };
const Reserve = struct { next_id: model.Id };
const Empty = struct {};

fn arg(name: []const u8, ty: []const u8, default: ?[]const u8, doc: []const u8) Agent.Arg {
    return .{ .name = name, .type = ty, .required = default == null, .default = default, .doc = doc };
}
const ref = arg("ref", "object-ref", "null", "Hierarchy path, #id, or unique name. Null uses the selection unless specified.");
const asset_path = arg("path", "string", null, "Indexed asset path or a filesystem path to a glTF asset.");
const asset_root = arg("root", "u32", "null", "Optional catalog root ID for a path shared by multiple roots.");
const asset_root_path = arg("root_path", "string", "null", "Asset's canonical root path, as used in recordings. Supply either root or root_path.");
const root_path = arg("root", "string", null, "Filesystem path to an asset directory.");
const paging = [_]Agent.Arg{
    arg("offset", "u32", "0", "Zero-based index of the first result"),
    arg("limit", "u32", "null", "Maximum entries in this reply"),
};
const camera_doc = "Preset front, side, top, iso or perspective, orbit yaw/pitch in degrees with distance, or eye and target vectors.";
const camera_args = [_]Agent.Arg{
    arg("preset", "string", "null", "front, side, top, iso, or perspective"),
    arg("yaw", "number", "null", "Orbit yaw, degrees"),
    arg("pitch", "number", "null", "Orbit pitch, degrees"),
    arg("distance", "number", "null", "Orbit distance, world units"),
    arg("eye", "vec3", "null", "Camera position"),
    arg("target", "vec3", "null", "Camera target"),
};

fn spec(description: []const u8, args: []const Agent.Arg, example: []const u8) Agent.Spec {
    return .{ .description = description, .args = args, .example = example };
}

const schemas = blk: {
    const names = std.enums.values(Name);
    var table: [names.len]Agent.Spec = undefined;
    for (names) |name| table[@backingInt(name)] = makeSchema(name);
    break :blk table;
};

pub fn schema(name: Name) Agent.Spec {
    return schemas[@backingInt(name)];
}

fn makeSchema(comptime name: Name) Agent.Spec {
    return switch (name) {
        .select_path => spec("Select an object or clear selection with null.", &.{ref},
            \\{"ref":"#1"}
        ),
        .preview_asset => spec("Open an asset in the preview viewport.", &.{ asset_path, asset_root, asset_root_path },
            \\{"path":"characters/tube.gltf"}
        ),
        .place_asset => spec("Place a mesh in the scene.", &.{ asset_path, asset_root, asset_root_path, arg("position", "vec3", "[0,0,0]", "Local translation") },
            \\{"path":"props/triangle.glb","position":[1,0,0]}
        ),
        .set_transform => spec("Change any of an object's local transform fields.", &.{
            ref,                                                                                                        arg("position", "vec3", "null", "Local translation"),
            arg("rotation", "vec3", "null", "Euler XYZ in degrees"),                                                    arg("scale", "vec3", "null", "Local scale"),
            arg("quaternion", "vec4", "null", "Optional exact XYZW rotation, with rotation as its Euler display hint"),
        },
            \\{"ref":"#1","rotation":[0,30,0]}
        ),
        .rename => spec("Rename an object.", &.{ ref, arg("name", "string", null, "New name") },
            \\{"ref":"#1","name":"Tower"}
        ),
        .duplicate => spec("Copy an object and its descendants.", &.{ref},
            \\{"ref":"#1"}
        ),
        .delete => spec("Delete an object and its descendants.", &.{ref},
            \\{"ref":"#1"}
        ),
        .reparent => spec("Move an object under another object, keeping its local transform.", &.{
            ref, arg("parent", "object-ref", "null", "New parent or null for scene root"),
        },
            \\{"ref":"#2","parent":"#1"}
        ),
        .undo => spec("Undo the last scene edit.", &.{}, "{}"),
        .redo => spec("Redo the next undone scene edit.", &.{}, "{}"),
        .frame => spec("Frame a reference, preview, selection, or visible scene.", &.{ref}, "{}"),
        .play_clip => spec("Select, play, or sample an animation clip.", &.{
            arg("clip", "string", "null", "Clip name or current clip"),
            arg("time", "number", "null", "Explicit sample time in seconds"),
            arg("playing", "boolean", "true", "Advance the animation as the editor ticks"),
        },
            \\{"clip":"wave","time":0.25,"playing":false}
        ),
        .pause_clip => spec("Pause the current clip.", &.{}, "{}"),
        .toggle_clip => spec("Toggle playback of the current clip.", &.{}, "{}"),
        .set_mode => spec("Set the scene projection and editing mode.", &.{arg("mode", "2d|3d", null, "Editor mode")},
            \\{"mode":"2d"}
        ),
        .set_tool => spec("Choose the transform gizmo.", &.{arg("tool", "move|rotate|scale", null, "Gizmo tool")},
            \\{"tool":"rotate"}
        ),
        .set_space => spec("Set the gizmo coordinate basis.", &.{arg("local", "boolean", null, "Use the local basis")},
            \\{"local":true}
        ),
        .set_snap => spec("Set transform gizmo snapping and step sizes.", &.{
            arg("enabled", "boolean", "null", "Enable snapping"),
            arg("move", "number", "null", "Move step in metres"),
            arg("rotate", "number", "null", "Rotation step in degrees"),
            arg("scale", "number", "null", "Scale step as a fraction"),
        },
            \\{"enabled":true,"move":0.5}
        ),
        .return_to_scene => spec("Close asset preview and return to the scene.", &.{}, "{}"),
        .reload => spec("Retry failed bakes and refresh the chosen preview.", &.{}, "{}"),
        .open_root => spec("Add a directory to the asset browser.", &.{root_path},
            \\{"root":"./models"}
        ),
        .bake => spec("Warm the bake cache for every model in a root.", &.{root_path},
            \\{"root":"./models"}
        ),
        .set_camera => spec("Set a camera preset, orbit, or explicit view.", &camera_args,
            \\{"preset":"iso"}
        ),
        .orbit => spec("Orbit the 3D camera by a pointer delta.", &.{
            arg("dx", "number", null, "Horizontal pixels"), arg("dy", "number", null, "Vertical pixels"),
        },
            \\{"dx":20,"dy":10}
        ),
        .pan => spec("Pan the camera between two drawable coordinates.", &.{
            arg("from", "vec2", null, "Start pixels"), arg("to", "vec2", null, "End pixels"),
        },
            \\{"from":[600,300],"to":[630,300]}
        ),
        .zoom => spec("Zoom toward a point in drawable pixels.", &.{
            arg("point", "vec2", null, "Anchor pixels"), arg("steps", "number", null, "Wheel delta"),
        },
            \\{"point":[600,300],"steps":2}
        ),
        .isolate => spec("Show only this object, or clear isolation with null.", &.{ref},
            \\{"ref":"#1"}
        ),
        .show => spec("Show one hidden object, or show all with null.", &.{ref}, "{}"),
        .hide => spec("Hide an object in the viewport.", &.{ref},
            \\{"ref":"#1"}
        ),
        .scene => spec("Read the scene tree, paths, and local and world transforms.", &paging, "{}"),
        .object => spec("Read one object's components, world bounds, and mesh stats.", &.{ref},
            \\{"ref":"#1"}
        ),
        .asset => spec("Read baked mesh, texture, and animation metadata.", &.{asset_path},
            \\{"path":"characters/tube.gltf"}
        ),
        .assets => spec("List indexed assets, optionally by root and path substring.", &([_]Agent.Arg{
            arg("root", "string", "null", "Directory to open and list"),
            arg("filter", "string", "null", "Substring of the relative asset path"),
        } ++ paging),
            \\{"root":"./models","filter":"characters/"}
        ),
        .camera => spec("Read the camera and viewport.", &.{}, "{}"),
        .screen_pos => spec("Project an object origin or gizmo handle to drawable pixels.", &.{
            arg("ref", "object-ref|handle", null, "Object reference, handle, or handles/x"),
        },
            \\{"ref":"handles/x"}
        ),
        .diagnostics => spec("Read asset bake diagnostics.", &.{}, "{}"),
        .history => spec("Read the scene's undo stack or generate a replay script.", &([_]Agent.Arg{
            arg("script", "boolean", "false", "Generate a host ZON script"),
            arg("path", "string", "null", "Optional output file for the script, including large live histories"),
        } ++ paging),
            \\{"script":true}
        ),
        .shot => spec("Render a PNG of the current scene or preview.", &.{
            arg("path", "string", null, "Output PNG path"),
            arg("camera", "object", "null", camera_doc),
            arg("size", "vec2<u32>", "[800,600]", "Image width and height in pixels"),
        },
            \\{"path":"scene.png","camera":{"preset":"iso"},"size":[960,540]}
        ),
        .turntable => spec("Render a labelled PNG contact sheet of an asset or object.", &.{
            arg("ref", "object-ref|asset", null, "Asset path or object reference"),
            arg("path", "string", null, "Output PNG path"),
            arg("views", "u32", "8", "Number of camera azimuths"),
            arg("clip", "string", "null", "Animation clip to sample"),
            arg("times", "number[]", "[]", "Animation sample times in seconds"),
        },
            \\{"ref":"characters/tube.gltf","path":"tube.png","views":8,"clip":"wave","times":[0,0.25]}
        ),
        .selection => spec("Read the current selection.", &.{}, "{}"),
        .handles => spec("Read projected gizmo handles.", &.{}, "{}"),
        .reserve_ids => spec("Preserve IDs skipped by discarded undo branches when replaying history.", &.{arg("next_id", "u32", null, "Next object ID")},
            \\{"next_id":5}
        ),
        .begin_rename => spec("Open the rename field for the selected object in the GUI.", &.{}, "{}"),
        .palette => spec("Open the GUI command palette.", &.{}, "{}"),
    };
}

pub const Failure = struct { code: []const u8, message: []const u8, hint: []const u8 };

pub fn failure(err: anyerror) Failure {
    const fields: struct { []const u8, []const u8 } = switch (err) {
        error.NoSuchObject, error.AssetNotFound, error.NoSuchClip, error.NoSuchRoot, error.NoSuchFile, error.FileNotFound, error.UnknownCommand => .{ "not_found", "List assets, scene, or commands and use an existing reference." },
        error.AmbiguousObject, error.AmbiguousAssetPath => .{ "ambiguous", "Use an object #id or a canonical asset path." },
        error.NoSelection => .{ "nothing_selected", "Pass a ref or select an object first." },
        error.ParentCycle => .{ "cycle", "Choose a parent outside the object's subtree." },
        error.AssetBakeFailed => .{ "bake_failed", "Query diagnostics and check the source and its import settings." },
        error.UnsupportedMode => .{ "unsupported_mode", "Change the editor mode with set_mode or use this action in the window." },
        error.NothingToUndo, error.NothingToRedo => .{ "empty_history", "Run history to inspect the undo and redo stack." },
        error.NoAnimation => .{ "no_animation", "Select or preview an asset with animation clips." },
        error.Offscreen, error.NoSuchHandle => .{ "not_visible", "Frame the object and ensure the requested handle is visible." },
        error.ExpectationFailed, error.SelectionMismatch, error.TransformMismatch, error.ObjectCountMismatch, error.RotationDisplayMismatch, error.ClipNotPlaying => .{ "expect_failed", "Inspect the state at the failed script step." },
        error.InvalidArg, error.ParseZon, error.InvalidMode, error.InvalidName, error.InvalidObject, error.InvalidTransform, error.InvalidCamera, error.InvalidNumber, error.ExpectedAssetPath, error.InvalidRoot => .{ "invalid_arg", "Use help for the command's argument types and example." },
        else => .{ "io_failure", "Check paths, permissions, GPU availability, and stderr." },
    };
    return .{ .code = fields[0], .message = @errorName(err), .hint = fields[1] };
}

pub fn writeError(out: *Writer, err: anyerror) !u8 {
    const info = failure(err);
    try std.json.Stringify.value(.{ .ok = false, .@"error" = info }, .{}, out);
    return if (std.mem.eql(u8, info.code, "bake_failed") or std.mem.eql(u8, info.code, "io_failure")) 3 else 2;
}

fn selected(w: anytype, r: ?[]const u8) !model.Id {
    return if (r) |path| w.resolveObject(path) else w.model.selection orelse error.NoSelection;
}

fn isObjectArgs(args: []const u8) bool {
    return std.mem.startsWith(u8, args, "{") or std.mem.startsWith(u8, args, ".{");
}

fn textArgs(comptime T: type, comptime field: []const u8, arena: std.mem.Allocator, args: []const u8) !T {
    if (args.len == 0 or isObjectArgs(args)) return parse(T, arena, args);
    var result: T = undefined;
    if (@typeInfo(T).@"struct".field_names.len == 1) {
        @field(result, field) = args;
        return result;
    }
    result = .{};
    @field(result, field) = args;
    return result;
}

pub fn readCall(text: []const u8) host.agent.format.Call {
    const trimmed = std.mem.trim(u8, text, " \r\n\t");
    const gap = std.mem.indexOfAny(u8, trimmed, " \t") orelse return .{ .name = trimmed };
    return .{ .name = trimmed[0..gap], .args = std.mem.trimStart(u8, trimmed[gap..], " \t") };
}

pub fn invoke(w: anytype, name: Name, value: anytype) !void {
    var discard: Writer.Discarding = .init(&.{});
    if (@TypeOf(value) == @TypeOf(.{})) return execute(w, name, "", &discard.writer);
    var out: Writer.Allocating = .init(a);
    defer out.deinit();
    try std.json.Stringify.value(value, .{}, &out.writer);
    try execute(w, name, out.written(), &discard.writer);
}

pub fn reply(w: anytype, name: []const u8, args: []const u8, out: *Writer) !u8 {
    var result: Writer.Allocating = .init(a);
    defer result.deinit();
    if (std.mem.eql(u8, name, "help") or std.mem.eql(u8, name, "commands")) {
        const lookup = if (args.len == 0) null else args;
        if (lookup != null and std.meta.stringToEnum(Name, lookup.?) == null) return writeError(out, error.UnknownCommand);
        try help(lookup, &result.writer);
    } else {
        const action = std.meta.stringToEnum(Name, name) orelse return writeError(out, error.UnknownCommand);
        execute(w, action, args, &result.writer) catch |err| return writeError(out, err);
    }
    try out.writeAll("{\"ok\":true,\"result\":");
    try out.writeAll(result.written());
    try out.writeByte('}');
    return 0;
}

pub fn help(name: ?[]const u8, out: *Writer) !void {
    var json: std.json.Stringify = .{ .writer = out };
    try json.beginObject();
    for (std.enums.values(Name)) |action| {
        const tag = @tagName(action);
        if (name) |want| if (!std.mem.eql(u8, want, tag)) continue;
        try json.objectField(tag);
        try json.write(schema(action));
    }
    try json.endObject();
}

fn recorded(name: Name) bool {
    return switch (name) {
        .scene, .object, .asset, .assets, .camera, .screen_pos, .diagnostics, .history, .shot, .turntable, .selection, .handles, .begin_rename, .palette, .bake, .open_root => false,
        else => true,
    };
}

fn execute(w: anytype, name: Name, input: []const u8, out: *Writer) anyerror!void {
    const args = std.mem.trim(u8, input, " \t\r\n");
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    // Finish an in-flight inspector edit before taking the undo cursor for the next action.
    switch (name) {
        .select_path, .preview_asset, .place_asset, .set_transform, .rename, .duplicate, .delete, .reparent, .undo, .redo, .return_to_scene => try w.finishInteraction(),
        else => {},
    }
    const before = w.model.cursor;
    const next_id = w.model.objects.items.len + 1;
    const selection = w.model.selection;
    var payload = args;
    if (schema(name).args.len == 0) _ = try parse(Empty, scratch, args);
    switch (name) {
        .select_path => {
            const v = try textArgs(Ref, "ref", scratch, args);
            try w.select(if (v.ref) |r| try w.resolveObject(r) else null);
        },
        .preview_asset => {
            const v = if (isObjectArgs(args) or args.len == 0) try parse(Preview, scratch, args) else Preview{ .path = args };
            const index = try w.resolveAsset(v.path, v.root, v.root_path);
            const file = w.catalog.files.items[index];
            payload = try std.json.Stringify.valueAlloc(scratch, Preview{ .path = file.relative, .root_path = w.catalog.roots[file.root] }, .{});
            try w.preview(index);
        },
        .place_asset => {
            var v = try parse(Place, scratch, args);
            const index = try w.resolveAsset(v.path, v.root, v.root_path);
            const file = w.catalog.files.items[index];
            v.path = file.relative;
            v.root = null;
            v.root_path = w.catalog.roots[file.root];
            payload = try std.json.Stringify.valueAlloc(scratch, v, .{});
            try w.place(index, picking.vec(v.position));
        },
        .set_transform => {
            const t = try parse(Transform, scratch, args);
            const obj = w.model.get(try selected(w, t.ref)).?;
            const updated = t.apply(obj.transform);
            if (!model.Model.validTransform(updated)) return error.InvalidTransform;
            const hint = if (t.rotation) |degrees| degrees else if (t.quaternion != null) null else obj.rotation_hint;
            try w.model.setTransform(obj.id, updated, hint);
            try w.inspector();
        },
        .rename => {
            const v = try parse(Rename, scratch, args);
            try w.model.rename(try selected(w, v.ref), v.name);
            try w.refresh();
        },
        .duplicate => try w.duplicate(try selected(w, (try textArgs(Ref, "ref", scratch, args)).ref)),
        .delete => try w.remove(try selected(w, (try textArgs(Ref, "ref", scratch, args)).ref)),
        .reparent => {
            const v = try parse(Reparent, scratch, args);
            try w.model.reparent(try selected(w, v.ref), if (v.parent) |r| try w.resolveObject(r) else null);
            try w.refresh();
        },
        .undo => if (!try w.undo(false)) return error.NothingToUndo,
        .redo => if (!try w.undo(true)) return error.NothingToRedo,
        .frame => {
            const v = try textArgs(Ref, "ref", scratch, args);
            if (v.ref) |r| {
                const id = try w.resolveObject(r);
                const obj = w.model.get(id).?;
                const visual = w.stage.visuals.getPtr(id) orelse return error.AssetNotLoaded;
                if (visual.bounds(w.model.world(obj))) |bounds| w.stage.frame(bounds);
            } else w.stage.frameSelected(&w.model);
        },
        .play_clip => {
            const v = try textArgs(Play, "clip", scratch, args);
            if (v.time) |t| if (!std.math.isFinite(t) or t < 0) return error.InvalidArg;
            try w.play(v.clip, v.playing, v.time);
        },
        .pause_clip => try w.play(null, false, null),
        .toggle_clip => {
            const pose = w.stage.pose(w.model.selection) orelse return error.NoAnimation;
            try w.play(null, !pose.playing, null);
        },
        .set_mode => {
            const v = try parse(Mode, scratch, args);
            w.model.mode = v.mode;
            w.stage.mode = v.mode;
            w.stage.frameSelected(&w.model);
            try w.toolbar();
        },
        .set_tool => {
            w.tool((try parse(Tool, scratch, args)).tool);
            try w.toolbar();
        },
        .set_space => {
            w.stage.local = (try parse(Space, scratch, args)).local;
            try w.toolbar();
        },
        .set_snap => try w.setSnap((try parse(Snap, scratch, args))),
        .return_to_scene => try w.select(w.model.selection),
        .reload => {
            w.catalog.reload();
            if (w.asset_choice) |i| try w.preview(i);
        },
        .open_root => {
            if (!isObjectArgs(args) and args.len != 0) {
                if (std.fmt.parseInt(usize, args, 10)) |index| {
                    try bake(w, index, false, out);
                    return;
                } else |_| {}
            }
            const v = try textArgs(Root, "root", scratch, args);
            const index = try w.openRoot(v.root);
            return std.json.Stringify.value(.{ .root = w.catalog.roots[index], .index = index }, .{}, out);
        },
        .bake => {
            const v = try textArgs(Root, "root", scratch, args);
            const root = w.openRoot(v.root) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => return error.BakeRootIoFailure,
                else => return err,
            };
            return bake(w, root, true, out);
        },
        .set_camera => try seeing.pose(w, try parse(seeing.Camera, scratch, args)),
        .orbit => {
            if (w.model.mode == .@"2d") return error.UnsupportedMode;
            const v = try parse(Orbit, scratch, args);
            if (!finite([2]f32{ v.dx, v.dy })) return error.InvalidArg;
            w.stage.navigation.orbit(v.dx, v.dy);
        },
        .pan => {
            const v = try parse(Pan, scratch, args);
            if (!finite(v.from ++ v.to)) return error.InvalidArg;
            w.stage.navigation.pan(w.model.mode, w.stage.viewport, w.stage.clip, v.from, v.to);
        },
        .zoom => {
            const v = try parse(Zoom, scratch, args);
            if (!finite(v.point ++ .{v.steps})) return error.InvalidArg;
            w.stage.navigation.zoom(w.model.mode, w.stage.viewport, w.stage.clip, v.point[0], v.point[1], v.steps);
        },
        .isolate => {
            const v = try textArgs(Ref, "ref", scratch, args);
            w.stage.isolated = if (v.ref) |r| try w.resolveObject(r) else null;
            if (w.stage.isolated) |id| _ = w.stage.hidden.remove(id);
            try w.closePreview();
        },
        .show => {
            const v = try textArgs(Ref, "ref", scratch, args);
            if (v.ref) |r| {
                _ = w.stage.hidden.remove(try w.resolveObject(r));
            } else {
                w.stage.hidden.clearRetainingCapacity();
                w.stage.isolated = null;
            }
        },
        .hide => try w.stage.hidden.put(a, try selected(w, (try textArgs(Ref, "ref", scratch, args)).ref), {}),
        .scene => return queries.scene(w, try parse(queries.Page, scratch, args), out),
        .object => {
            const v = try textArgs(Ref, "ref", scratch, args);
            const id = try selected(w, v.ref);
            return queries.object(w, try idRef(scratch, id), out);
        },
        .asset => return queries.asset(w, (try textArgs(AssetPath, "path", scratch, args)).path, out),
        .assets => {
            const v = try textArgs(Assets, "root", scratch, args);
            const root_path_resolved = if (v.root) |r| w.catalog.roots[try w.openRoot(r)] else null;
            return queries.assets(w, root_path_resolved, v.filter, .{ .offset = v.offset, .limit = v.limit }, out);
        },
        .camera => return queries.camera(w, out),
        .screen_pos => {
            const v = try textArgs(Ref, "ref", scratch, args);
            const r = v.ref orelse return error.InvalidArg;
            if (std.mem.eql(u8, r, "handle") or std.mem.eql(u8, r, "handles")) return Callbacks(@TypeOf(w.*)).handles(w, out);
            const p = if (std.mem.cutPrefix(u8, r, "handles/") orelse std.mem.cutPrefix(u8, r, "handle/")) |handle| blk: {
                const kind = std.meta.stringToEnum(giz.Handle, handle) orelse return error.NoSuchHandle;
                const g = (try w.stage.gizmo(scratch, &w.model)) orelse return error.NoSelection;
                break :blk Callbacks(@TypeOf(w.*)).handlePoint(w, g, kind);
            } else blk: {
                const obj = w.model.get(try w.resolveObject(r)).?;
                if (!w.stage.visible(&w.model, obj.id)) return error.Offscreen;
                break :blk w.stage.camera().project(w.model.world(obj).transformPoint(.zero), w.stage.viewport);
            };
            return std.json.Stringify.value(p orelse return error.Offscreen, .{}, out);
        },
        .diagnostics => return queries.diagnostics(w, out),
        .history => {
            const v = try parse(History, scratch, args);
            const path = if (v.path) |p| try w.outputPath(scratch, p) else null;
            return w.journal.history(w, v.script, path, .{ .offset = v.offset, .limit = v.limit }, out);
        },
        .shot => {
            const v = if (isObjectArgs(args) or args.len == 0) try parse(seeing.Shot, scratch, args) else seeing.Shot{ .path = args };
            var shot = v;
            shot.path = try w.outputPath(scratch, v.path);
            try seeing.shot(w, shot);
            return std.json.Stringify.value(.{ .path = shot.path, .size = v.size }, .{}, out);
        },
        .turntable => {
            var v = try parse(seeing.Turntable, scratch, args);
            v.path = try w.outputPath(scratch, v.path);
            try seeing.turntable(w, v);
            return std.json.Stringify.value(.{ .path = v.path, .views = v.views, .times = v.times }, .{}, out);
        },
        .selection => return std.json.Stringify.value(w.selected(), .{}, out),
        .handles => return Callbacks(@TypeOf(w.*)).handles(w, out),
        .reserve_ids => {
            const v = try parse(Reserve, scratch, args);
            if (v.next_id == 0 or v.next_id > 1_000_000 or v.next_id < next_id) return error.InvalidArg;
            try w.model.objects.resize(a, v.next_id - 1);
            @memset(w.model.objects.items[next_id - 1 ..], null);
        },
        .begin_rename => try w.panels.rename(w.selected() orelse return error.NoSelection),
        .palette => try w.openPalette(),
    }
    if (recorded(name)) {
        const call: host.agent.format.Call = .{ .name = @tagName(name), .args = payload };
        const edit = w.model.cursor > before and name != .redo;
        try w.journal.add(call, if (edit) before else null, next_id, selection);
    }
    try std.json.Stringify.value(.{ .selection = w.model.selection }, .{}, out);
}

fn finite(values: anytype) bool {
    for (values) |value| if (!std.math.isFinite(value)) return false;
    return true;
}

pub fn idRef(arena: std.mem.Allocator, id: model.Id) ![]const u8 {
    return std.fmt.allocPrint(arena, "#{d}", .{id});
}

fn bake(w: anytype, root: usize, strict: bool, out: *Writer) !void {
    if (root >= w.catalog.roots.len) return error.NoSuchRoot;
    const started = std.Io.Clock.awake.now(w.catalog.io);
    var count: usize = 0;
    var failed: usize = 0;
    defer w.showDiagnostics();
    for (w.catalog.files.items, 0..) |file, index| {
        if (file.root != root) continue;
        _ = w.catalog.ensureFile(index) catch |err| switch (err) {
            error.AssetBakeFailed => {
                failed += 1;
                continue;
            },
            else => return err,
        };
        count += 1;
    }
    const elapsed = started.durationTo(std.Io.Clock.awake.now(w.catalog.io));
    std.debug.print("scene-edit: checked {d} models in {d} ms ({d} failed)\n", .{ count, elapsed.toMilliseconds(), failed });
    if (strict and failed != 0) return error.AssetBakeFailed;
    try std.json.Stringify.value(.{ .root = w.catalog.roots[root], .baked = count, .failed = failed }, .{}, out);
}

fn Callbacks(comptime Window: type) type {
    return struct {
        fn window(ud: ?*anyopaque) *Window {
            return @ptrCast(@alignCast(ud.?));
        }
        fn callback(comptime name: Name) Agent.ActionFn {
            return &struct {
                fn run(ud: ?*anyopaque, args: []const u8, out: *Writer) !void {
                    const w = window(ud);
                    w.command_error.clearRetainingCapacity();
                    w.command_exit = try reply(w, @tagName(name), args, &w.command_error.writer);
                    try out.writeAll(w.command_error.written());
                    if (w.command_exit == 0) w.command_error.clearRetainingCapacity();
                }
            }.run;
        }

        fn scene(ud: ?*anyopaque, out: *Writer) !void {
            try execute(window(ud), .scene, "", out);
        }

        fn selection(ud: ?*anyopaque, out: *Writer) !void {
            try execute(window(ud), .selection, "", out);
        }

        fn handlesReply(ud: ?*anyopaque, out: *Writer) !void {
            try execute(window(ud), .handles, "", out);
        }

        /// Both the live handles query and scripted pointer targets use these projected positions.
        fn handlePoint(editor: *Window, g: giz.Gizmo, handle: giz.Handle) ?g3.camera.Projected {
            const p = g.target(editor.stage.camera(), editor.stage.viewport, handle) orelse return null;
            return if (editor.viewportHit(.{ p.x, p.y })) p else null;
        }

        fn pointerTarget(ud: ?*anyopaque, path: []const u8, press: bool) ?host.input.Vec2 {
            const rest = std.mem.cutPrefix(u8, path, "handles/") orelse return null;
            var parts = std.mem.splitScalar(u8, rest, '/');
            const handle = std.meta.stringToEnum(giz.Handle, parts.next().?) orelse return null;
            const editor = window(ud);
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            const g = (editor.stage.gizmo(arena.allocator(), &editor.model) catch return null) orelse return null;
            const p = handlePoint(editor, g, handle) orelse return null;
            const delta = parts.next() orelse return .{ .x = p.x, .y = p.y };
            if (press or parts.next() != null) return null;
            const amount = std.fmt.parseFloat(f32, delta) catch return null;
            if (!std.math.isFinite(amount)) return null;
            const camera = editor.stage.camera();
            const ray = editor.stage.ray(.{ p.x, p.y }) orelse return null;
            const d = giz.Drag.begin(g, editor.stage.tool, handle, camera, ray, .{}, .identity, .identity, .identity) orelse return null;
            const radians = amount * std.math.pi / 180;
            const end = switch (d.tool) {
                .rotate => if (d.screen_tangent)
                    d.anchor.add(d.tangent.scale(d.size * radians))
                else
                    d.center.add(g3.Quat.fromAxisAngle(d.axis, radians).rotate(d.anchor.sub(d.center))),
                .move => d.anchor.add(d.axis.scale(amount)),
                .scale => d.anchor.add(d.axis.scale(amount * d.size)),
            };
            const projected = camera.project(end, editor.stage.viewport) orelse return null;
            return .{ .x = projected.x, .y = projected.y };
        }

        fn expectBindings(ud: ?*anyopaque, _: []const u8) !void {
            const editor = window(ud);
            try @import("bindings.zig").verify(editor, editor.registry);
        }

        fn expectSelection(ud: ?*anyopaque, args: []const u8) !void {
            const editor = window(ud);
            const expected = editor.model.find(args) orelse return error.NoSuchObject;
            if (expected != editor.model.selection) return error.SelectionMismatch;
        }

        fn expectTransform(ud: ?*anyopaque, args: []const u8) !void {
            const editor = window(ud);
            const obj = editor.selected() orelse return error.NoSelection;
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            const transform = try parse(Transform, arena.allocator(), args);
            const expected = transform.apply(obj.transform);
            if (obj.transform.translation.sub(expected.translation).length() > 0.001 or
                obj.transform.scale.sub(expected.scale).length() > 0.001 or
                @abs(obj.transform.rotation.dot(expected.rotation)) < 1 - 1e-5)
            {
                std.debug.print("scene-edit {s} has transform {any}; expected {any}\n", .{ obj.name, obj.transform, expected });
                return error.TransformMismatch;
            }
        }
        fn expectRotationFields(ud: ?*anyopaque, args: []const u8) !void {
            const editor = window(ud);
            const panels = &editor.panels;
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            const degrees = try parse([3]f32, arena.allocator(), args);
            const row = panels.controls.propRowNode(panels.grid, @TypeOf(panels.*).rotation) orelse return error.NoRotationRow;
            const paths = [_][]const u8{ "Num1/Value", "Num2/Value", "Num3/Value" };
            for (degrees, paths) |expected, path| {
                const node = panels.screen.runtime.findFrom(row, path) orelse return error.NoRotationField;
                const text = host.agent.Agent.textOfId(.{ .screen = &panels.screen, .id = node }) orelse return error.NoRotationText;
                var buf: [24]u8 = undefined;
                const want = try std.fmt.bufPrint(&buf, "{d:.1}", .{expected});
                if (!std.mem.eql(u8, text, want)) {
                    std.debug.print("scene-edit {s} displays {s}, expected {s}\n", .{ path, text, want });
                    return error.RotationDisplayMismatch;
                }
            }
        }
        fn expectCount(ud: ?*anyopaque, args: []const u8) !void {
            var count: usize = 0;
            for (window(ud).model.objects.items) |slot| {
                if (slot != null) count += 1;
            }
            if (count != try std.fmt.parseInt(usize, args, 10)) return error.ObjectCountMismatch;
        }
        fn expectPlaying(ud: ?*anyopaque, args: []const u8) !void {
            const editor = window(ud);
            const p = editor.stage.pose(editor.model.selection) orelse return error.NoAnimation;
            if (!p.playing or p.time <= 0 or !std.mem.eql(u8, p.items[p.clip], args)) return error.ClipNotPlaying;
        }
        fn handles(ud: ?*anyopaque, writer: *std.Io.Writer) !void {
            const editor = window(ud);
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            var json: std.json.Stringify = .{ .writer = writer };
            try json.beginObject();
            if (try editor.stage.gizmo(arena.allocator(), &editor.model)) |g| {
                for (std.enums.values(giz.Handle)) |h| {
                    if (handlePoint(editor, g, h)) |p| {
                        try json.objectField(@tagName(h));
                        try json.write(p);
                    }
                }
            }
            try json.endObject();
        }
    };
}

pub fn register(comptime Window: type, w: *Window, ctx: *host.app.Context) !void {
    const C = Callbacks(Window);
    ctx.agent.structured_calls = true;
    inline for (std.enums.values(Name)) |name| try ctx.agent.registerAction(@tagName(name), w, schema(name), C.callback(name));
    try ctx.agent.registerQuery("scene", w, C.scene);
    try ctx.agent.registerQuery("selection", w, C.selection);
    try ctx.agent.registerQuery("handles", w, C.handlesReply);
    const checks = .{
        .{ "expect_selection", C.expectSelection },            .{ "expect_transform", C.expectTransform },
        .{ "expect_rotation_fields", C.expectRotationFields }, .{ "expect_count", C.expectCount },
        .{ "expect_playing", C.expectPlaying },                .{ "expect_bindings", C.expectBindings },
    };
    inline for (checks) |check| try ctx.agent.register(check[0], w, check[1]);
    ctx.agent.pointer_targets = .{ .userdata = w, .resolve = C.pointerTarget };
}
