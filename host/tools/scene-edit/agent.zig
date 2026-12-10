//! Agent commands use the same edit and viewport paths as window input.
const std = @import("std");
const command_errors = @import("command-error.zig");
const CommandError = command_errors.CommandError;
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
        return std.json.parseFromSliceLeaky(T, arena, if (args.len == 0) "{}" else args, .{ .allocate = .alloc_always }) catch return CommandError.InvalidArg;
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
    recording_info,
    begin_rename,
    palette,
    open_scene,
    set_field,
    clear_field,
    document,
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
const ScreenPos = struct { ref: []const u8 };
const document = @import("document.zig");
const OpenScene = struct { path: []const u8, root: ?[]const u8 = null };
const SetField = struct { ref: ?[]const u8 = null, field: []const u8, value: []const u8 };
const ClearField = struct { ref: ?[]const u8 = null, field: []const u8 };
const journal = @import("journal.zig");
const RecordingInfo = journal.RecordingInfo;
const Empty = struct {};

fn arguments(comptime name: Name) type {
    return switch (name) {
        .select_path, .duplicate, .delete, .frame, .isolate, .show, .hide, .object => Ref,
        .preview_asset => Preview,
        .place_asset => Place,
        .set_transform => Transform,
        .rename => Rename,
        .reparent => Reparent,
        .play_clip => Play,
        .set_mode => Mode,
        .set_tool => Tool,
        .set_space => Space,
        .set_snap => Snap,
        .open_root, .bake => Root,
        .set_camera => seeing.Camera,
        .orbit => Orbit,
        .pan => Pan,
        .zoom => Zoom,
        .scene => queries.Page,
        .asset => AssetPath,
        .assets => Assets,
        .screen_pos => ScreenPos,
        .history => History,
        .shot => seeing.Shot,
        .turntable => seeing.Turntable,
        .reserve_ids => Reserve,
        .recording_info => RecordingInfo,
        .open_scene => OpenScene,
        .set_field => SetField,
        .clear_field => ClearField,
        .document => Empty,
        .undo, .redo, .pause_clip, .toggle_clip, .return_to_scene, .reload, .camera, .diagnostics, .selection, .handles, .begin_rename, .palette => Empty,
    };
}

fn arg(name: []const u8, ty: []const u8, doc: []const u8) Agent.Arg {
    return .{ .name = name, .type = ty, .required = undefined, .default = undefined, .doc = doc };
}

fn defaultJson(comptime value: anytype) []const u8 {
    return comptime blk: {
        var storage: [1024]u8 = undefined;
        var writer: Writer = .fixed(&storage);
        std.json.Stringify.value(value, .{}, &writer) catch @compileError("scene command default exceeds 1024 bytes");
        const bytes = storage[0..writer.end].*;
        break :blk &bytes;
    };
}

fn checkedSchema(comptime name: Name) Agent.Spec {
    const declared = makeSchema(name);
    const fields = @typeInfo(arguments(name)).@"struct";
    var args: [declared.args.len]Agent.Arg = undefined;
    var seen: [fields.field_names.len]bool = @splat(false);
    for (declared.args, &args) |entry, *checked| {
        const index = for (fields.field_names, 0..) |field, i| {
            if (std.mem.eql(u8, field, entry.name)) break i;
        } else @compileError(@tagName(name) ++ ": help argument '" ++ entry.name ++ "' has no parse field");
        if (seen[index]) @compileError(@tagName(name) ++ ": duplicate help argument '" ++ entry.name ++ "'");
        seen[index] = true;
        checked.* = entry;
        const default = fields.field_attrs[index].defaultValue(fields.field_types[index]);
        checked.required = default == null;
        checked.default = if (default) |value| defaultJson(value) else null;
    }
    for (fields.field_names, seen) |field, documented| {
        if (!documented) @compileError(@tagName(name) ++ ": missing help argument '" ++ field ++ "'");
    }
    const checked = args;
    return .{ .description = declared.description, .args = &checked, .example = declared.example };
}
const ref = arg("ref", "object-ref", "Hierarchy path, #id, or unique name. Null uses the selection unless specified.");
const asset_path = arg("path", "string", "Indexed asset path or a filesystem path to a glTF asset.");
const asset_root = arg("root", "u32", "Optional catalog root ID for a path shared by multiple roots.");
const asset_root_path = arg("root_path", "string", "Asset's canonical root path, as used in recordings. Supply either root or root_path.");
const root_path = arg("root", "string", "Filesystem path to an asset directory.");
const paging = [_]Agent.Arg{
    arg("offset", "u32", "Zero-based index of the first result"),
    arg("limit", "u32", "Maximum entries in this reply"),
};
const camera_doc = "Preset front, side, top, iso or perspective, orbit yaw/pitch in degrees with distance, or eye and target vectors.";
const camera_args = [_]Agent.Arg{
    arg("preset", "string", "front, side, top, iso, or perspective"),
    arg("yaw", "number", "Orbit yaw, degrees"),
    arg("pitch", "number", "Orbit pitch, degrees"),
    arg("distance", "number", "Orbit distance, world units"),
    arg("eye", "vec3", "Camera position"),
    arg("target", "vec3", "Camera target"),
};

fn spec(description: []const u8, args: []const Agent.Arg, example: []const u8) Agent.Spec {
    return .{ .description = description, .args = args, .example = example };
}

const schemas = blk: {
    @setEvalBranchQuota(50_000);
    const names = std.enums.values(Name);
    var table: [names.len]Agent.Spec = undefined;
    for (names) |name| table[@backingInt(name)] = checkedSchema(name);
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
        .place_asset => spec("Place a mesh in the scene.", &.{ asset_path, asset_root, asset_root_path, arg("position", "vec3", "Local translation") },
            \\{"path":"props/triangle.glb","position":[1,0,0]}
        ),
        .set_transform => spec("Change any of an object's local transform fields.", &.{
            ref,                                                                                                arg("position", "vec3", "Local translation"),
            arg("rotation", "vec3", "Euler XYZ in degrees"),                                                    arg("scale", "vec3", "Local scale"),
            arg("quaternion", "vec4", "Optional exact XYZW rotation, with rotation as its Euler display hint"),
        },
            \\{"ref":"#1","rotation":[0,30,0]}
        ),
        .rename => spec("Rename an object.", &.{ ref, arg("name", "string", "New name") },
            \\{"ref":"#1","name":"Tower"}
        ),
        .duplicate => spec("Copy an object and its descendants.", &.{ref},
            \\{"ref":"#1"}
        ),
        .delete => spec("Delete an object and its descendants.", &.{ref},
            \\{"ref":"#1"}
        ),
        .reparent => spec("Move an object under another object, keeping its local transform.", &.{
            ref, arg("parent", "object-ref", "New parent or null for scene root"),
        },
            \\{"ref":"#2","parent":"#1"}
        ),
        .undo => spec("Undo the last scene edit.", &.{}, "{}"),
        .redo => spec("Redo the next undone scene edit.", &.{}, "{}"),
        .frame => spec("Frame a reference, preview, selection, or visible scene.", &.{ref}, "{}"),
        .play_clip => spec("Select, play, or sample an animation clip.", &.{
            arg("clip", "string", "Clip name or current clip"),
            arg("time", "number", "Explicit sample time in seconds"),
            arg("playing", "boolean", "Advance the animation as the editor ticks"),
        },
            \\{"clip":"wave","time":0.25,"playing":false}
        ),
        .pause_clip => spec("Pause the current clip.", &.{}, "{}"),
        .toggle_clip => spec("Toggle playback of the current clip.", &.{}, "{}"),
        .set_mode => spec("Set the scene projection and editing mode.", &.{arg("mode", "2d|3d", "Editor mode")},
            \\{"mode":"2d"}
        ),
        .set_tool => spec("Choose the transform gizmo.", &.{arg("tool", "move|rotate|scale", "Gizmo tool")},
            \\{"tool":"rotate"}
        ),
        .set_space => spec("Set the gizmo coordinate basis.", &.{arg("local", "boolean", "Use the local basis")},
            \\{"local":true}
        ),
        .set_snap => spec("Set transform gizmo snapping and step sizes.", &.{
            arg("enabled", "boolean", "Enable snapping"),
            arg("move", "number", "Move step in metres"),
            arg("rotate", "number", "Rotation step in degrees"),
            arg("scale", "number", "Scale step as a fraction"),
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
            arg("dx", "number", "Horizontal pixels"), arg("dy", "number", "Vertical pixels"),
        },
            \\{"dx":20,"dy":10}
        ),
        .pan => spec("Pan the camera between two drawable coordinates.", &.{
            arg("from", "vec2", "Start pixels"), arg("to", "vec2", "End pixels"),
        },
            \\{"from":[600,300],"to":[630,300]}
        ),
        .zoom => spec("Zoom toward a point in drawable pixels.", &.{
            arg("point", "vec2", "Anchor pixels"), arg("steps", "number", "Wheel delta"),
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
            arg("root", "string", "Directory to open and list"),
            arg("filter", "string", "Substring of the relative asset path"),
        } ++ paging),
            \\{"root":"./models","filter":"characters/"}
        ),
        .camera => spec("Read the camera and viewport.", &.{}, "{}"),
        .screen_pos => spec("Project an object origin or gizmo handle to drawable pixels.", &.{
            arg("ref", "object-ref|handle", "Object reference, handle, or handles/x"),
        },
            \\{"ref":"handles/x"}
        ),
        .diagnostics => spec("Read asset bake diagnostics.", &.{}, "{}"),
        .history => spec("Read the scene's undo stack or generate a replay script.", &([_]Agent.Arg{
            arg("script", "boolean", "Generate a host ZON script"),
            arg("path", "string", "Optional output file for the script, including large live histories"),
        } ++ paging),
            \\{"script":true}
        ),
        .shot => spec("Render a PNG of the current scene or preview.", &.{
            arg("path", "string", "Output PNG path"),
            arg("camera", "object", camera_doc),
            arg("size", "vec2<u32>", "Image width and height in pixels"),
        },
            \\{"path":"scene.png","camera":{"preset":"iso"},"size":[960,540]}
        ),
        .turntable => spec("Render a labelled PNG contact sheet of an asset or object.", &.{
            arg("ref", "object-ref|asset", "Asset path or object reference"),
            arg("path", "string", "Output PNG path"),
            arg("views", "u32", "Number of camera azimuths"),
            arg("clip", "string", "Animation clip to sample"),
            arg("times", "number[]", "Animation sample times in seconds"),
        },
            \\{"ref":"characters/tube.gltf","path":"tube.png","views":8,"clip":"wave","times":[0,0.25]}
        ),
        .selection => spec("Read the current selection.", &.{}, "{}"),
        .handles => spec("Read projected gizmo handles.", &.{}, "{}"),
        .reserve_ids => spec("Preserve IDs skipped by discarded undo branches when replaying history.", &.{arg("next_id", "u32", "Next object ID")},
            \\{"next_id":5}
        ),
        .recording_info => spec("Check the command version and fixed-step rate of a scene recording.", &.{
            arg("version", "u32", "Scene editor command set version"),
            arg("fixed_hz", "u16", "Recorded animation ticks per second, when present"),
        },
            \\{"version":1,"fixed_hz":60}
        ),
        .begin_rename => spec("Open the rename field for the selected object in the GUI.", &.{}, "{}"),
        .palette => spec("Open the GUI command palette.", &.{}, "{}"),
        .open_scene => spec("Open a *.scene.zon: its objects replace the scene, its own objects' transforms and component fields become editable, and every edit is written to the file and baked.", &.{
            arg("path", "string", "The scene file"),
            arg("root", "string", "Its asset root; default the --root directory that holds it"),
        },
            \\{"path":"assets/landmarks/beacon_gate.scene.zon"}
        ),
        .set_field => spec("Set a field of an object of the open scene file, as ZON text; a component it lacks is added.", &.{
            ref,
            arg("field", "string", "active, exported, or component.field such as light.range; a bare component name sets the whole component"),
            arg("value", "string", "The value as ZON: 8.2, .{ 255, 90, 24 }, .point, true"),
        },
            \\{"ref":"Brazier1/Glow","field":"light.range","value":"8.2"}
        ),
        .clear_field => spec("Remove a field of an object of the open scene file so it takes its default; a bare component name removes the component.", &.{
            ref,
            arg("field", "string", "active, exported, or component.field such as light.range"),
        },
            \\{"ref":"Glow","field":"light.range"}
        ),
        .document => spec("Read the open scene file: its objects, which are editable, their components, the undo depth and the bake's diagnostics.", &.{}, "{}"),
    };
}

pub fn writeError(out: *Writer, err: anyerror) !u8 {
    const info = command_errors.failure(err);
    try std.json.Stringify.value(.{ .ok = false, .@"error" = info.message, .code = info.code, .hint = info.hint }, .{}, out);
    return if (std.mem.eql(u8, info.code, "bake_failed") or std.mem.eql(u8, info.code, "io_failure")) 3 else 2;
}

fn selected(w: anytype, r: ?[]const u8) !model.Id {
    return if (r) |path| w.resolveObject(path) else w.model.selection orelse CommandError.NoSelection;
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

fn pathArgs(comptime T: type, arena: std.mem.Allocator, args: []const u8) !T {
    return if (isObjectArgs(args) or args.len == 0) try parse(T, arena, args) else T{ .path = args };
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
    return replyWith(w, name, args, out, execute);
}

pub fn replyAsset(w: anytype, name: []const u8, args: []const u8, out: *Writer) !u8 {
    return replyWith(w, name, args, out, executeAsset);
}

fn replyWith(w: anytype, name: []const u8, args: []const u8, out: *Writer, comptime run: anytype) !u8 {
    var result: Writer.Allocating = .init(a);
    defer result.deinit();
    if (std.mem.eql(u8, name, "help") or std.mem.eql(u8, name, "commands")) {
        const lookup = if (args.len == 0) null else args;
        if (lookup != null and std.meta.stringToEnum(Name, lookup.?) == null) return writeError(out, CommandError.UnknownCommand);
        try help(lookup, &result.writer);
    } else {
        const action = std.meta.stringToEnum(Name, name) orelse return writeError(out, CommandError.UnknownCommand);
        run(w, action, args, &result.writer) catch |err| return writeError(out, err);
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
        .recording_info, .scene, .object, .asset, .assets, .camera, .screen_pos, .diagnostics, .history, .shot, .turntable, .selection, .handles, .begin_rename, .palette, .bake, .open_root, .document => false,
        else => true,
    };
}

/// The open scene file, for an editor that can open one.
fn sceneFile(w: anytype) ?*document.Document {
    if (!@hasField(@TypeOf(w.*), "doc")) return null;
    return if (w.doc) |*d| d else null;
}

fn execute(w: anytype, name: Name, input: []const u8, out: *Writer) anyerror!void {
    switch (name) {
        inline else => |action| return executeCommand(w, action, input, out),
    }
}

fn executeCommand(w: anytype, comptime name: Name, input: []const u8, out: *Writer) !void {
    if (comptime assetOnly(name)) return executeAsset(w, name, input, out);
    const T = arguments(name);
    const args = std.mem.trim(u8, input, " \t\r\n");
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    // Finishing an interaction can run a command of its own.
    if (recorded(name)) try w.finishInteraction();
    const before = w.model.cursor;
    const next_id = w.model.objects.items.len + 1;
    const selection = w.model.selection;
    const edits = switch (name) {
        .place_asset, .set_transform, .rename, .duplicate, .delete, .reparent => true,
        else => false,
    };
    var pending: ?host.agent.format.Call = null;
    if (recorded(name) and name != .place_asset and name != .preview_asset) {
        pending = try w.journal.prepare(.{ .name = @tagName(name), .args = args }, edits);
    }
    var succeeded = false;
    // Commit a model change even if updating the window fails after the model records it.
    defer if (pending) |call| {
        if (succeeded or w.model.cursor != before) {
            w.journal.commit(call, if (edits and w.model.cursor > before) before else null, next_id, selection);
        } else w.journal.discard(call);
    };
    if (T == Empty) _ = try parse(T, scratch, args);
    if (sceneFile(w) != null) switch (name) {
        .place_asset, .rename, .duplicate, .delete, .reparent, .begin_rename => return CommandError.NotInSceneFile,
        else => {},
    };
    switch (name) {
        .select_path => {
            const v = try textArgs(T, "ref", scratch, args);
            try w.select(if (v.ref) |r| try w.resolveObject(r) else null);
        },
        .preview_asset => {
            const v = try pathArgs(T, scratch, args);
            const index = try w.resolveAsset(v.path, v.root, v.root_path);
            const file = w.catalog.files.items[index];
            if (w.journal.path != null) {
                const payload = try std.json.Stringify.valueAlloc(scratch, T{ .path = file.relative, .root_path = w.catalog.roots[file.root] }, .{});
                pending = try w.journal.prepare(.{ .name = @tagName(name), .args = payload }, false);
            }
            try w.preview(index);
        },
        .place_asset => {
            var v = try parse(T, scratch, args);
            const index = try w.resolveAsset(v.path, v.root, v.root_path);
            const file = w.catalog.files.items[index];
            v.path = file.relative;
            v.root = null;
            v.root_path = w.catalog.roots[file.root];
            const payload = try std.json.Stringify.valueAlloc(scratch, v, .{});
            pending = try w.journal.prepare(.{ .name = @tagName(name), .args = payload }, true);
            try w.place(index, picking.vec(v.position));
        },
        .set_transform => {
            const t = try parse(T, scratch, args);
            const obj = w.model.get(try selected(w, t.ref)).?;
            if (t.rotation) |degrees| if (t.quaternion) |q| {
                const expected = props.rotationFromDegrees(degrees);
                const sign: f32 = if (picking.quat(expected).dot(picking.quat(q)) < 0) -1 else 1;
                for (expected, q) |component, actual| {
                    if (!(@abs(component - sign * actual) <= 1e-5)) return CommandError.InvalidTransform;
                }
            };
            const updated = t.apply(obj.transform);
            if (!model.Model.validTransform(updated)) return CommandError.InvalidTransform;
            const hint = if (t.rotation) |degrees| degrees else if (t.quaternion != null) null else obj.rotation_hint;
            if (sceneFile(w)) |d| {
                try d.setTransform(obj.id - 1, updated, hint);
                try w.loadDocument();
            } else {
                try w.model.setTransform(obj.id, updated, hint);
                try w.inspector();
            }
        },
        .rename => {
            const v = try parse(T, scratch, args);
            try w.model.rename(try selected(w, v.ref), v.name);
            try w.refresh();
        },
        .duplicate => try w.duplicate(try selected(w, (try textArgs(T, "ref", scratch, args)).ref)),
        .delete => try w.remove(try selected(w, (try textArgs(T, "ref", scratch, args)).ref)),
        .reparent => {
            const v = try parse(T, scratch, args);
            try w.model.reparent(try selected(w, v.ref), if (v.parent) |r| try w.resolveObject(r) else null);
            try w.refresh();
        },
        .undo => if (!try w.undo(false)) return CommandError.NothingToUndo,
        .redo => if (!try w.undo(true)) return CommandError.NothingToRedo,
        .frame => {
            const v = try textArgs(T, "ref", scratch, args);
            if (v.ref) |r| {
                const id = try w.resolveObject(r);
                const obj = w.model.get(id).?;
                const visual = w.stage.visuals.getPtr(id) orelse return CommandError.AssetNotLoaded;
                if (visual.bounds(w.model.world(obj))) |bounds| w.stage.frame(bounds);
            } else w.stage.frameSelected(&w.model);
        },
        .play_clip => {
            const v = try textArgs(T, "clip", scratch, args);
            if (v.time) |t| if (!std.math.isFinite(t) or t < 0) return CommandError.InvalidArg;
            try w.play(v.clip, v.playing, v.time);
        },
        .pause_clip => try w.play(null, false, null),
        .toggle_clip => {
            const pose = w.stage.pose(w.model.selection) orelse return CommandError.NoAnimation;
            try w.play(null, !pose.playing, null);
        },
        .set_mode => {
            const v = try parse(T, scratch, args);
            w.model.mode = v.mode;
            w.stage.mode = v.mode;
            w.stage.frameSelected(&w.model);
            try w.toolbar();
        },
        .set_tool => {
            w.tool((try parse(T, scratch, args)).tool);
            try w.toolbar();
        },
        .set_space => {
            w.stage.local = (try parse(T, scratch, args)).local;
            try w.toolbar();
        },
        .set_snap => try w.setSnap((try parse(T, scratch, args))),
        .return_to_scene => try w.select(w.model.selection),
        .reload => {
            w.catalog.reload();
            if (sceneFile(w)) |d| {
                try d.reload();
                try w.loadDocument();
            }
            if (w.asset_choice) |i| try w.preview(i);
        },
        .open_root => {
            const v = try textArgs(T, "root", scratch, args);
            const index = try w.openRoot(v.root);
            return std.json.Stringify.value(.{ .root = w.catalog.roots[index], .index = index }, .{}, out);
        },
        .set_camera => try seeing.pose(w, try parse(T, scratch, args)),
        .orbit => {
            if (w.model.mode == .@"2d") return CommandError.UnsupportedMode;
            const v = try parse(T, scratch, args);
            if (!finite([2]f32{ v.dx, v.dy })) return CommandError.InvalidArg;
            w.stage.navigation.orbit(v.dx, v.dy);
        },
        .pan => {
            const v = try parse(T, scratch, args);
            if (!finite(v.from ++ v.to)) return CommandError.InvalidArg;
            w.stage.navigation.pan(w.model.mode, w.stage.viewport, w.stage.clip, v.from, v.to);
        },
        .zoom => {
            const v = try parse(T, scratch, args);
            if (!finite(v.point ++ .{v.steps})) return CommandError.InvalidArg;
            w.stage.navigation.zoom(w.model.mode, w.stage.viewport, w.stage.clip, v.point[0], v.point[1], v.steps);
        },
        .isolate => {
            const v = try textArgs(T, "ref", scratch, args);
            w.stage.isolated = if (v.ref) |r| try w.resolveObject(r) else null;
            if (w.stage.isolated) |id| _ = w.stage.hidden.remove(id);
            try w.closePreview();
        },
        .show => {
            const v = try textArgs(T, "ref", scratch, args);
            if (v.ref) |r| {
                _ = w.stage.hidden.remove(try w.resolveObject(r));
            } else {
                w.stage.hidden.clearRetainingCapacity();
                w.stage.isolated = null;
            }
        },
        .hide => try w.stage.hidden.put(a, try selected(w, (try textArgs(T, "ref", scratch, args)).ref), {}),
        .scene => return queries.scene(w, try parse(T, scratch, args), out),
        .object => {
            const v = try textArgs(T, "ref", scratch, args);
            const id = try selected(w, v.ref);
            return queries.object(w, try idRef(scratch, id), out);
        },
        .asset, .assets, .bake => unreachable,
        .camera => return queries.camera(w, out),
        .screen_pos => {
            const v = try textArgs(T, "ref", scratch, args);
            const r = v.ref;
            if (std.mem.eql(u8, r, "handle") or std.mem.eql(u8, r, "handles")) return Callbacks(@TypeOf(w.*)).handles(w, out);
            const p = if (std.mem.cutPrefix(u8, r, "handles/") orelse std.mem.cutPrefix(u8, r, "handle/")) |handle| blk: {
                const kind = std.meta.stringToEnum(giz.Handle, handle) orelse return CommandError.NoSuchHandle;
                const g = (try w.stage.gizmo(scratch, &w.model)) orelse return CommandError.NoSelection;
                break :blk Callbacks(@TypeOf(w.*)).handlePoint(w, g, kind);
            } else blk: {
                const obj = w.model.get(try w.resolveObject(r)).?;
                if (!w.stage.visible(&w.model, obj.id)) return CommandError.Offscreen;
                break :blk w.stage.camera().project(w.model.world(obj).transformPoint(.zero), w.stage.viewport);
            };
            return std.json.Stringify.value(p orelse return CommandError.Offscreen, .{}, out);
        },
        .diagnostics => return queries.diagnostics(w, out),
        .history => {
            const v = try parse(T, scratch, args);
            return w.journal.history(w, v.script, v.path, .{ .offset = v.offset, .limit = v.limit }, out);
        },
        .shot => {
            const v = try pathArgs(T, scratch, args);
            var shot = v;
            shot.path = try w.outputPath(scratch, v.path);
            try seeing.shot(w, shot);
            return std.json.Stringify.value(.{ .path = shot.path, .size = v.size }, .{}, out);
        },
        .turntable => {
            var v = try parse(T, scratch, args);
            v.path = try w.outputPath(scratch, v.path);
            try seeing.turntable(w, v);
            return std.json.Stringify.value(.{ .path = v.path, .views = v.views, .times = v.times }, .{}, out);
        },
        .selection => return std.json.Stringify.value(w.selected(), .{}, out),
        .handles => return Callbacks(@TypeOf(w.*)).handles(w, out),
        .reserve_ids => {
            const v = try parse(T, scratch, args);
            if (v.next_id < next_id or v.next_id - next_id > journal.Journal.max_id_gap) return CommandError.InvalidArg;
            try w.model.objects.resize(a, v.next_id - 1);
            @memset(w.model.objects.items[next_id - 1 ..], null);
        },
        .recording_info => {
            const info = try parse(T, scratch, args);
            if (info.version != RecordingInfo.command_version) {
                std.debug.print("scene-edit: recording command version {d}, editor supports {d}\n", .{ info.version, RecordingInfo.command_version });
                return CommandError.RecordingVersionMismatch;
            }
            if (info.fixed_hz) |hz| {
                if (hz == 0 or hz != w.journal.fixed_hz) {
                    std.debug.print("scene-edit: recording requires --gk-fixed-step {d} (current rate: {?d})\n", .{ hz, w.journal.fixed_hz });
                    return CommandError.RecordingRateMismatch;
                }
            }
        },
        .begin_rename => try w.panels.rename(w.selected() orelse return CommandError.NoSelection),
        .palette => try w.openPalette(),
        .open_scene => {
            const v = try pathArgs(T, scratch, args);
            try w.openScene(v.path, v.root);
        },
        .set_field, .clear_field => {
            const v = try parse(T, scratch, args);
            const d = sceneFile(w) orelse return CommandError.NoSceneFile;
            const id = try selected(w, v.ref);
            if (name == .set_field) try d.setField(id - 1, v.field, v.value) else try d.clearField(id - 1, v.field);
            try w.loadDocument();
        },
        .document => return queries.document(sceneFile(w) orelse return CommandError.NoSceneFile, out),
    }
    succeeded = true;
    try std.json.Stringify.value(.{ .selection = w.model.selection }, .{}, out);
}

fn finite(values: anytype) bool {
    for (values) |value| if (!std.math.isFinite(value)) return false;
    return true;
}

pub fn idRef(arena: std.mem.Allocator, id: model.Id) ![]const u8 {
    return std.fmt.allocPrint(arena, "#{d}", .{id});
}

pub fn assetOnly(name: Name) bool {
    return switch (name) {
        .assets, .asset, .bake => true,
        else => false,
    };
}

fn executeAsset(w: anytype, name: Name, input: []const u8, out: *Writer) !void {
    const args = std.mem.trim(u8, input, " \t\r\n");
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    switch (name) {
        .asset => return queries.asset(w, (try textArgs(arguments(.asset), "path", scratch, args)).path, out),
        .assets => {
            const v = try textArgs(arguments(.assets), "root", scratch, args);
            const root_path_resolved = if (v.root) |r| w.catalog.roots[try w.openRoot(r)] else null;
            return queries.assets(w, root_path_resolved, v.filter, .{ .offset = v.offset, .limit = v.limit }, out);
        },
        .bake => {
            const v = try textArgs(arguments(.bake), "root", scratch, args);
            const root = try w.openRoot(v.root);
            return bake(w, root, out);
        },
        else => unreachable,
    }
}

fn bake(w: anytype, root: usize, out: *Writer) !void {
    const started = std.Io.Clock.awake.now(w.catalog.io);
    var count: usize = 0;
    var failed: usize = 0;
    defer w.showDiagnostics();
    for (w.catalog.files.items, 0..) |file, index| {
        if (file.root != root) continue;
        _ = w.catalog.ensureFile(index) catch |err| switch (err) {
            CommandError.AssetBakeFailed => {
                failed += 1;
                continue;
            },
            else => return err,
        };
        count += 1;
    }
    const elapsed = started.durationTo(std.Io.Clock.awake.now(w.catalog.io));
    std.debug.print("scene-edit: checked {d} models in {d} ms ({d} failed)\n", .{ count, elapsed.toMilliseconds(), failed });
    if (failed != 0) return CommandError.AssetBakeFailed;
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
                    out.writeAll(w.command_error.written()) catch |err| {
                        w.command_error.clearRetainingCapacity();
                        w.command_exit = try writeError(&w.command_error.writer, CommandError.ReplyTooLarge);
                        return err;
                    };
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
            const expected = editor.model.find(args) orelse return CommandError.NoSuchObject;
            if (expected != editor.model.selection) return CommandError.SelectionMismatch;
        }

        fn expectTransform(ud: ?*anyopaque, args: []const u8) !void {
            const editor = window(ud);
            const obj = editor.selected() orelse return CommandError.NoSelection;
            var arena: std.heap.ArenaAllocator = .init(a);
            defer arena.deinit();
            const transform = try parse(Transform, arena.allocator(), args);
            const expected = transform.apply(obj.transform);
            if (obj.transform.translation.sub(expected.translation).length() > 0.001 or
                obj.transform.scale.sub(expected.scale).length() > 0.001 or
                @abs(obj.transform.rotation.dot(expected.rotation)) < 1 - 1e-5)
            {
                std.debug.print("scene-edit {s} has transform {any}; expected {any}\n", .{ obj.name, obj.transform, expected });
                return CommandError.TransformMismatch;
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
                    return CommandError.RotationDisplayMismatch;
                }
            }
        }
        fn expectCount(ud: ?*anyopaque, args: []const u8) !void {
            var count: usize = 0;
            for (window(ud).model.objects.items) |slot| {
                if (slot != null) count += 1;
            }
            if (count != try std.fmt.parseInt(usize, args, 10)) return CommandError.ObjectCountMismatch;
        }
        fn expectPlaying(ud: ?*anyopaque, args: []const u8) !void {
            const editor = window(ud);
            const p = editor.stage.pose(editor.model.selection) orelse return CommandError.NoAnimation;
            if (!p.playing or p.time <= 0 or !std.mem.eql(u8, p.items[p.clip], args)) return CommandError.ClipNotPlaying;
        }
        fn scrubReload(ud: ?*anyopaque, _: []const u8) !void {
            const editor = window(ud);
            // Expose the object's inspector while the asset preview keeps ticking.
            editor.stage.suspendPreview();
            try editor.inspector();
            try editor.down(.{ 1136, 168 }, false);
            try editor.move(.{ 1176, 168 });
            if (editor.prop_edit == null or editor.journal.waiting == 0) return CommandError.ExpectationFailed;
            // Leave exactly one command reservation, including its pending wait.
            const timeline = &editor.journal.timeline;
            var packed_timeline = try std.ArrayList(host.agent.Step).initCapacity(a, timeline.items.len + 2);
            packed_timeline.appendSliceAssumeCapacity(timeline.items);
            timeline.deinit(a);
            timeline.* = packed_timeline;
            try editor.action(.reload, .{});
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

pub fn register(comptime Window: type, w: *Window, ctx: *host.app.Context, scripted: bool) !void {
    const C = Callbacks(Window);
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
    if (scripted and w.journal.path != null) try ctx.agent.register("scrub_reload", w, C.scrubReload);
    ctx.agent.pointer_targets = .{ .userdata = w, .resolve = C.pointerTarget };
}

test "a model edit is journaled when the subsequent refresh fails" {
    const Editor = struct {
        model: model.Model,
        journal: journal.Journal = .{},
        fail_refresh: bool = true,

        pub fn finishInteraction(_: *@This()) !void {}
        pub fn resolveObject(editor: *const @This(), path: []const u8) !model.Id {
            return editor.model.resolve(path);
        }
        pub fn refresh(editor: *@This()) !void {
            if (editor.fail_refresh) return error.InjectedRefreshFailure;
        }
    };
    var editor: Editor = .{ .model = .init(std.testing.allocator, .@"3d") };
    defer editor.model.deinit();
    defer editor.journal.deinit();

    const id = try editor.model.add("Initial", null, .{ .root = 0, .relative = "mesh.glb" }, .{});
    const seed = try editor.journal.prepare(.{ .name = "place_asset", .args = "{}" }, true);
    editor.journal.commit(seed.?, 0, 1, null);

    var discard: Writer.Discarding = .init(&.{});
    const args = "{\"name\":\"After failure\"}";
    try std.testing.expectError(error.InjectedRefreshFailure, executeCommand(&editor, .rename, args, &discard.writer));
    try std.testing.expectEqualStrings("After failure", editor.model.get(id).?.name);
    try std.testing.expectEqual(2, editor.model.cursor);
    try std.testing.expectEqual(editor.model.cursor, editor.journal.edits.items.len);
    try std.testing.expectEqualStrings(args, editor.journal.edits.items[1].call.args);

    editor.fail_refresh = false;
    try executeCommand(&editor, .rename, "{\"name\":\"Next\"}", &discard.writer);
    try std.testing.expectEqual(3, editor.journal.edits.items.len);
}
