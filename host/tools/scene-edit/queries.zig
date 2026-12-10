//! Structured data queries for the scene editor agent.
const std = @import("std");
const CommandError = @import("command-error.zig").CommandError;
const g3 = @import("gk_scene3d");
const gk_assets = @import("gk_assets");
const mesh = @import("gk_mesh");
const anim = @import("gk_anim3d");
const importer = @import("importer.zig");
const model = @import("model.zig");
const picking = @import("picking.zig");

const Io = std.Io;
const Json = std.json.Stringify;

pub const Page = struct {
    offset: usize = 0,
    limit: ?usize = null,

    pub fn validate(p: Page) !void {
        if (p.limit == 0) return CommandError.InvalidArg;
    }

    pub fn contains(p: Page, index: usize) bool {
        return index >= p.offset and (p.limit == null or index - p.offset < p.limit.?);
    }

    pub fn next(p: Page, total: usize) ?usize {
        const end = p.offset +| (p.limit orelse total);
        return if (end < total) end else null;
    }
};

const TransformData = struct {
    translation: [3]f32,
    rotation: [4]f32,
    scale: [3]f32,
};

const ObjectData = struct {
    id: model.Id,
    name: []const u8,
    parent: ?model.Id,
    transform: TransformData,
    rotation_hint: ?[3]f32,
    components: model.Components,
    path: []const u8,
    world_transform: TransformData,
    world_matrix: [16]f32,
    world_trs_exact: bool,
};

const AabbData = struct { min: [3]f32, max: [3]f32 };

const MeshStats = struct {
    nodes: u32,
    meshes: u32,
    primitives: u32,
    materials: u32,
    textures: u32,
    triangles: u64,
    aabb: ?AabbData,
};

fn field(json: *Json, name: []const u8, value: anytype) !void {
    try json.objectField(name);
    try json.write(value);
}

fn vec3(v: g3.Vec3) [3]f32 {
    return .{ v.x, v.y, v.z };
}

fn quat(q: g3.Quat) [4]f32 {
    return .{ q.x, q.y, q.z, q.w };
}

fn transformData(trs: g3.Trs) TransformData {
    return .{ .translation = vec3(trs.translation), .rotation = quat(trs.rotation), .scale = vec3(trs.scale) };
}

fn worldTrs(m: *const model.Model, obj: model.Object, world: g3.Mat4) g3.Trs {
    if (obj.parent == null) return obj.transform;
    const rotation = m.worldRotation(obj);
    const axes = [_]g3.Vec3{ .unit_x, .unit_y, .unit_z };
    var scale: [3]f32 = undefined;
    for (axes, &scale) |axis, *magnitude| {
        const column = world.transformDir(axis);
        magnitude.* = if (column.dot(rotation.rotate(axis)) < 0) -column.length() else column.length();
    }
    return .{
        .translation = world.transformPoint(.zero),
        .rotation = rotation,
        .scale = g3.Vec3.init(scale[0], scale[1], scale[2]),
    };
}

fn objectData(m: *const model.Model, a: std.mem.Allocator, obj: model.Object) !ObjectData {
    const path = try m.path(a, obj);
    const world = m.world(obj);
    const trs = worldTrs(m, obj, world);
    // The matrix retains shear from non-uniform parent scale, even when world TRS is approximate.
    const exact = for (world.m, trs.toMat4().m) |actual, as_trs| {
        if (@abs(actual - as_trs) > 1e-5 * @max(1, @abs(actual))) break false;
    } else true;
    return .{
        .id = obj.id,
        .name = obj.name,
        .parent = obj.parent,
        .transform = transformData(obj.transform),
        .rotation_hint = obj.rotation_hint,
        .components = obj.components,
        .path = path,
        .world_transform = transformData(trs),
        .world_matrix = world.m,
        .world_trs_exact = exact,
    };
}

fn findMeshAsset(baked: anytype, id: gk_assets.Id, kind: gk_assets.Kind) ?gk_assets.Asset {
    for (baked.packs.items) |pack| {
        if (pack.view.findKind(id, kind)) |entry| return entry;
    }
    return null;
}

fn meshFor(w: anytype, index: usize) !mesh.Mesh {
    const baked = try w.catalog.ensureFile(index);
    if (baked.asset) |loaded| return loaded.mesh;
    const file = w.catalog.files.items[index];
    const mesh_asset = findMeshAsset(baked, gk_assets.idOfPath(file.relative), .mesh) orelse return CommandError.NoMesh;
    return mesh.Mesh.parse(mesh_asset.payload);
}

fn meshStats(a: std.mem.Allocator, data: mesh.Mesh) !MeshStats {
    var triangles: u64 = 0;
    for (0..data.primitive_count) |i| {
        const primitive = data.primitive(@intCast(i));
        const elements = if (primitive.index_count != 0) primitive.index_count else primitive.vertex_count;
        triangles += elements / 3;
    }
    const parts = try picking.parts(a, data);
    defer a.free(parts);
    const bounds = picking.bounds(parts, data, .identity, &.{});
    return .{
        .nodes = data.node_count,
        .meshes = data.mesh_count,
        .primitives = data.primitive_count,
        .materials = data.material_count,
        .textures = data.image_count,
        .triangles = triangles,
        .aabb = if (bounds) |box| .{ .min = vec3(box.min), .max = vec3(box.max) } else null,
    };
}

fn worldBounds(a: std.mem.Allocator, data: mesh.Mesh, world: g3.Mat4) !?AabbData {
    const parts = try picking.parts(a, data);
    defer a.free(parts);
    const bounds = picking.bounds(parts, data, world, &.{});
    return if (bounds) |box| .{ .min = vec3(box.min), .max = vec3(box.max) } else null;
}

fn objectAssetIndex(catalog: *const importer.Catalog, path: model.AssetPath) !usize {
    for (catalog.files.items, 0..) |file, index| {
        if (file.root == path.root and std.mem.eql(u8, file.relative, path.relative)) return index;
    }
    return CommandError.NoSuchFile;
}

fn writeSceneObject(json: *Json, m: *const model.Model, a: std.mem.Allocator, obj: model.Object) !void {
    try json.write(try objectData(m, a, obj));
}

fn writeMaterials(json: *Json, data: mesh.Mesh) !void {
    try json.objectField("materials");
    try json.beginArray();
    for (0..data.material_count) |i| {
        const material = data.material(@intCast(i));
        try json.beginObject();
        try field(json, "index", i);
        try field(json, "name", material.name);
        try field(json, "metallic", material.metallic);
        try field(json, "roughness", material.roughness);
        try field(json, "alpha_mode", @tagName(material.alpha_mode));
        try field(json, "double_sided", material.double_sided);
        try json.endObject();
    }
    try json.endArray();
}

fn writeTextures(json: *Json, data: mesh.Mesh) !void {
    try json.objectField("textures");
    try json.beginArray();
    for (0..data.image_count) |i| {
        try json.beginObject();
        try field(json, "index", i);
        try field(json, "path", data.image(@intCast(i)).uri);
        try json.endObject();
    }
    try json.endArray();
}

fn writeJoints(json: *Json, data: mesh.Mesh) !void {
    try json.objectField("joints");
    try json.beginArray();
    for (0..data.skin_count) |skin_index| {
        const skin = data.skin(@intCast(skin_index));
        for (0..skin.joint_count) |joint_index| {
            const joint = data.skinJoint(@intCast(skin_index), @intCast(joint_index));
            try json.beginObject();
            try field(json, "skin", skin_index);
            try field(json, "index", joint_index);
            try field(json, "name", joint.name);
            try field(json, "node", joint.node);
            try json.endObject();
        }
    }
    try json.endArray();
}

fn writeRig(json: *Json, bytes: []const u8) !void {
    const rig = try anim.Gkan.parse(bytes);
    try json.objectField("skeletons");
    try json.beginArray();
    for (0..rig.skeleton_count) |i| {
        const skeleton = rig.skeleton(@intCast(i));
        try json.beginObject();
        try field(json, "index", i);
        try field(json, "name", skeleton.name);
        try field(json, "skin", skeleton.skin);
        try field(json, "joints", skeleton.joint_count);
        try field(json, "skin_joints", skeleton.skin_joint_count);
        try field(json, "clip_count", skeleton.animation_count);
        try json.endObject();
    }
    try json.endArray();

    try json.objectField("clips");
    try json.beginArray();
    for (0..rig.animation_count) |i| {
        const clip = rig.animation(@intCast(i));
        try json.beginObject();
        try field(json, "index", i);
        try field(json, "name", clip.name);
        try field(json, "skeleton", clip.skeleton);
        try field(json, "duration", clip.duration);
        try field(json, "additive", clip.additive);
        try json.endObject();
    }
    try json.endArray();
}

fn writeAssetDiagnostics(json: *Json, catalog: *const importer.Catalog, relative: []const u8) !void {
    try json.objectField("diagnostics");
    try json.beginArray();
    for (catalog.diagnostics.items) |entry| {
        if (std.mem.startsWith(u8, entry, relative) and entry.len > relative.len and entry[relative.len] == ':') {
            try json.write(entry);
        }
    }
    try json.endArray();
}

fn asciiContains(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |start| {
        var equal = true;
        for (needle, haystack[start..][0..needle.len]) |want, got| {
            if (std.ascii.toLower(want) != std.ascii.toLower(got)) {
                equal = false;
                break;
            }
        }
        if (equal) return true;
    }
    return false;
}

/// Emit the bare scene query object; the agent protocol wraps it.
pub fn scene(w: anytype, page: Page, out: *Io.Writer) !void {
    try page.validate();
    var arena: std.heap.ArenaAllocator = .init(w.model.a);
    defer arena.deinit();
    var json: Json = .{ .writer = out };
    try json.beginObject();
    try field(&json, "mode", @tagName(w.model.mode));
    try field(&json, "selection", w.model.selection);
    try json.objectField("objects");
    try json.beginArray();
    var count: usize = 0;
    for (w.model.objects.items) |slot| {
        const obj = slot orelse continue;
        if (page.contains(count)) try writeSceneObject(&json, &w.model, arena.allocator(), obj);
        count += 1;
    }
    try json.endArray();
    try field(&json, "total", count);
    try field(&json, "next_offset", page.next(count));
    try json.endObject();
}

/// Emit one object with its component references, transforms, mesh counts, and world bounds.
pub fn object(w: anytype, ref: []const u8, out: *Io.Writer) !void {
    var arena: std.heap.ArenaAllocator = .init(w.model.a);
    defer arena.deinit();
    const id = try w.resolveObject(ref);
    const obj = w.model.get(id) orelse return CommandError.NoSuchObject;
    var json: Json = .{ .writer = out };
    try json.beginObject();
    try json.objectField("object");
    try writeSceneObject(&json, &w.model, arena.allocator(), obj);
    try field(&json, "visible", w.stage.visible(&w.model, id));
    if (obj.components.mesh) |component| {
        const visual = w.stage.visuals.get(id);
        const data = if (visual) |placed|
            placed.loaded.asset.mesh
        else
            try meshFor(w, try objectAssetIndex(&w.catalog, component.asset_path));
        try json.objectField("mesh");
        try json.write(try meshStats(arena.allocator(), data));
        var bounds: ?AabbData = null;
        if (visual) |placed| {
            if (placed.bounds(w.model.world(obj))) |box| bounds = .{ .min = vec3(box.min), .max = vec3(box.max) };
        } else {
            bounds = try worldBounds(arena.allocator(), data, w.model.world(obj));
        }
        try field(&json, "world_aabb", bounds);
    } else {
        try field(&json, "mesh", null);
        try field(&json, "world_aabb", null);
    }
    try json.endObject();
}

/// Ensure and describe a model bake without loading mesh data into the GPU.
pub fn asset(w: anytype, path: []const u8, out: *Io.Writer) !void {
    defer w.showDiagnostics();
    const index = try w.openAsset(path);
    if (index >= w.catalog.files.items.len) return CommandError.NoSuchFile;
    const file = w.catalog.files.items[index];
    var json: Json = .{ .writer = out };
    try json.beginObject();
    try field(&json, "path", file.path);
    try field(&json, "relative", file.relative);
    try field(&json, "root", file.root);
    const baked = w.catalog.ensureFile(index) catch |err| switch (err) {
        CommandError.AssetBakeFailed => return CommandError.AssetBakeFailed,
        else => return err,
    };
    try field(&json, "bake_status", "ready");
    const id = gk_assets.idOfPath(file.relative);
    const mesh_asset = findMeshAsset(baked, id, .mesh) orelse return CommandError.NoMesh;
    const data = if (baked.asset) |loaded| loaded.mesh else try mesh.Mesh.parse(mesh_asset.payload);
    try json.objectField("mesh");
    try json.write(try meshStats(w.catalog.a, data));
    try json.objectField("aabb");
    const bounds = try worldBounds(w.catalog.a, data, .identity);
    try json.write(bounds);
    try writeMaterials(&json, data);
    try writeTextures(&json, data);
    try writeJoints(&json, data);
    if (findMeshAsset(baked, gk_assets.anim3dId(id), .anim3d)) |animation| {
        try writeRig(&json, animation.payload);
    } else {
        try json.objectField("skeletons");
        try json.beginArray();
        try json.endArray();
        try json.objectField("clips");
        try json.beginArray();
        try json.endArray();
    }
    try writeAssetDiagnostics(&json, &w.catalog, file.relative);
    try json.endObject();
}

/// List catalog roots and indexed model files, optionally narrowed by root and case-insensitive substring.
pub fn assets(w: anytype, root: ?[]const u8, filter: ?[]const u8, page: Page, out: *Io.Writer) !void {
    try page.validate();
    var root_index: ?usize = null;
    if (root) |selector| {
        root_index = std.fmt.parseInt(usize, selector, 10) catch blk: {
            for (w.catalog.roots, 0..) |candidate, i| {
                if (std.mem.eql(u8, candidate, selector)) break :blk i;
            }
            return CommandError.NoSuchRoot;
        };
        if (root_index.? >= w.catalog.roots.len) return CommandError.NoSuchRoot;
    }

    var json: Json = .{ .writer = out };
    try json.beginObject();
    try json.objectField("roots");
    try json.beginArray();
    for (w.catalog.roots, 0..) |path, i| {
        try json.beginObject();
        try field(&json, "index", i);
        try field(&json, "path", path);
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("files");
    try json.beginArray();
    var count: usize = 0;
    for (w.catalog.files.items, 0..) |file, i| {
        if (root_index) |selected| if (file.root != selected) continue;
        if (filter) |needle| {
            if (!asciiContains(file.relative, needle)) continue;
        }
        defer count += 1;
        if (!page.contains(count)) continue;
        try json.beginObject();
        try field(&json, "index", i);
        try field(&json, "root", file.root);
        try field(&json, "relative", file.relative);
        try field(&json, "path", file.path);
        const state = w.catalog.states[i];
        try field(&json, "bake_status", if (state.failed != null) "failed" else if (state.baked != null) "baked" else "unbaked");
        try json.endObject();
    }
    try json.endArray();
    try field(&json, "total", count);
    try field(&json, "next_offset", page.next(count));
    try json.endObject();
}

/// Emit the current view camera and its navigation controls.
pub fn camera(w: anytype, out: *Io.Writer) !void {
    const camera_value = w.stage.camera();
    const world = camera_value.view.inverse() orelse return CommandError.InvalidCamera;
    const eye = world.transformPoint(.zero);
    const direction = w.stage.navigation.focus.sub(eye).normalize(.{ .z = -1 });
    const up = world.transformDir(.unit_y).normalize(.unit_y);
    var json: Json = .{ .writer = out };
    try json.beginObject();
    try field(&json, "mode", @tagName(w.model.mode));
    try field(&json, "pose", @tagName(w.stage.navigation.pose));
    try field(&json, "clip_space", @tagName(w.stage.clip));
    try field(&json, "eye", vec3(eye));
    try field(&json, "focus", vec3(w.stage.navigation.focus));
    try field(&json, "direction", vec3(direction));
    try field(&json, "up", vec3(up));
    try field(&json, "viewport", w.stage.viewport);
    try json.objectField("projection");
    switch (camera_value.projection) {
        .perspective => |p| {
            try json.beginObject();
            try field(&json, "type", "perspective");
            try field(&json, "fov_y", p.fov_y);
            try field(&json, "aspect", p.aspect);
            try field(&json, "near", p.near);
            try field(&json, "far", p.far);
            try json.endObject();
        },
        .ortho => |p| {
            try json.beginObject();
            try field(&json, "type", "orthographic");
            try field(&json, "height", p.height);
            try field(&json, "aspect", p.aspect);
            try field(&json, "near", p.near);
            try field(&json, "far", p.far);
            try json.endObject();
        },
    }
    try json.objectField("navigation");
    try json.beginObject();
    try field(&json, "distance", w.stage.navigation.distance);
    try field(&json, "height", w.stage.navigation.height);
    try field(&json, "yaw", w.stage.navigation.yaw);
    try field(&json, "pitch", w.stage.navigation.pitch);
    try json.endObject();
    try json.endObject();
}

/// Flush pending UI diagnostics and return the catalog's accumulated diagnostic entries.
pub fn diagnostics(w: anytype, out: *Io.Writer) !void {
    w.showDiagnostics();
    var json: Json = .{ .writer = out };
    try json.beginObject();
    try json.objectField("entries");
    try json.beginArray();
    for (w.catalog.diagnostics.items) |entry| try json.write(entry);
    try json.endArray();
    try field(&json, "count", w.catalog.diagnostics.items.len);
    try json.endObject();
}

/// The open scene file: path, undo depth, the bake's diagnostics and every object with its components. Object `id` is the
/// editor's `#id` (index + 1); `editable` is false for what an instance or a variant's base brings in.
pub fn document(d: *const @import("document.zig").Document, out: *std.Io.Writer) !void {
    var json: Json = .{ .writer = out };
    try json.beginObject();
    try json.objectField("path");
    try json.write(d.path);
    try json.objectField("root");
    try json.write(d.root);
    try json.objectField("undo");
    try json.write(d.cursor);
    try json.objectField("redo");
    try json.write(d.history.items.len - d.cursor);
    try json.objectField("diagnostics");
    try json.write(d.diagnostics.items);
    try json.objectField("objects");
    try json.beginArray();
    for (d.objects(), 0..) |o, i| {
        try json.beginObject();
        try json.objectField("id");
        try json.write(i + 1);
        try json.objectField("name");
        try json.write(o.name);
        try json.objectField("path");
        try json.write(o.path);
        try json.objectField("parent");
        try json.write(if (o.parent) |p| p + 1 else null);
        try json.objectField("origin");
        try json.write(o.origin);
        try json.objectField("editable");
        try json.write(o.source != null);
        try json.objectField("instance");
        try json.write(o.instance);
        try json.objectField("active");
        try json.write(o.active);
        try json.objectField("exported");
        try json.write(o.exported);
        try json.objectField("position");
        try json.write([3]f32{ o.local.translation.x, o.local.translation.y, o.local.translation.z });
        try json.objectField("rotation");
        try json.write(o.euler);
        try json.objectField("scale");
        try json.write([3]f32{ o.local.scale.x, o.local.scale.y, o.local.scale.z });
        try json.objectField("components");
        try json.beginWriteRaw();
        try d.writeComponents(@intCast(i), out);
        json.endWriteRaw();
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}
