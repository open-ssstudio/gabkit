//! gk_scene: baked scenes and prefabs (`GKSC`, docs/formats/scene.md), read headless.
//!
//! A `*.scene.zon` file is baked by the asset bake into one flat blob: every instance and variant is expanded, so the
//! runtime sees a pre-order list of objects with local transforms and one table per component type. `Scene.parse`
//! checks the structure once (no allocation, no copy: the scene is a view of the bytes); after that every read is a
//! bounds-checked decode or a binary search. See docs/scene.md.
//!
//! ```zig
//! const scene = try gk_scene.Scene.parse(pack.findKind(ids.Scene.beacon_gate.id(), .scene).?.payload);
//! var props = try scene.components(scene_types.components, .prop);
//! while (props.next()) |c| spawnProp(c.object, c.value);
//! ```

const std = @import("std");
const gk_hash = @import("gk_hash");
const gk_assets = @import("gk_assets");
const gk_world = @import("gk_world");
const gk_scene3d = @import("gk_scene3d");
const gk_collections = @import("gk_collections");
/// The byte layout of a `GKSC` blob, shared with the baker. Games read scenes through `Scene`.
pub const format = @import("format.zig");

const codec = gk_world.codec;
/// The 3D maths types a scene uses, from `gk_scene3d`.
pub const Trs = gk_scene3d.Trs;
pub const Mat4 = gk_scene3d.Mat4;
pub const Vec3 = gk_scene3d.Vec3;
pub const Quat = gk_scene3d.Quat;

// --- types shared by the source, the bake and the runtime ----------------------------------------------------------

/// Text in a component (`gk_scene.Text(32)`): written as a string in the source, at most `N` bytes.
pub const Text = gk_collections.FixedString;

/// A reference from a component to another object of the same scene. In the source it is a path relative to the object
/// that holds the component (`"../BossSpawn"`, `"Glow"`); the bake turns it into the object's index.
pub const ObjectRef = struct {
    /// The object's index in the scene, or `none`.
    index: u32 = none,

    /// The index of an empty reference.
    pub const none: u32 = 0xFFFF_FFFF;
    /// Marks the type for `isObjectRef`.
    pub const gk_scene_object_ref = {};

    /// The object index, or null when the reference was left empty.
    pub fn get(r: ObjectRef) ?u32 {
        return if (r.index == none) null else r.index;
    }
};

/// True for `ObjectRef` (by its marker declaration, so a copy of the type from another module instance counts too).
pub fn isObjectRef(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "gk_scene_object_ref");
}

/// A reference to an asset of one of `kinds`. In the source it is a path from the asset root (`"props/keep.glb"`); the
/// bake checks that the asset exists with an allowed kind and stores its id and kind. An empty reference has id 0.
pub fn AssetRef(comptime kinds: []const gk_assets.Kind) type {
    if (kinds.len == 0) @compileError("AssetRef needs at least one asset kind");
    return struct {
        /// The asset's id, 0 when empty.
        id: u64 = 0,
        /// The `gk_assets.Kind` value of the asset, 0 when empty.
        kind: u8 = 0,

        /// The kinds the bake accepts for this reference.
        pub const gk_scene_asset_kinds = kinds;

        /// The asset's id and kind, or null when the reference was left empty.
        pub fn get(r: @This()) ?struct { id: u64, kind: gk_assets.Kind } {
            if (r.id == 0) return null;
            return .{ .id = r.id, .kind = std.enums.fromInt(gk_assets.Kind, r.kind) orelse return null };
        }
    };
}

/// A static mesh, drawn as a 3D instance at the object's world transform.
pub const Mesh = struct {
    /// The baked mesh. Required.
    asset: AssetRef(&.{.mesh}) = .{},
    /// Override of the mesh materials' metallic factor, as the scene editor stores it.
    metallic: ?f32 = null,
    /// Override of the mesh materials' roughness factor. Null keeps the mesh's own.
    roughness: ?f32 = null,
    /// The mesh draws into the shadow maps.
    cast_shadow: bool = true,
    /// The mesh goes into the 3D scene's occlusion map (`Instance3d.occluder`): what is under it stays covered, so rain stops at
    /// it. Mark roofs and awnings, not the ground.
    occluder: bool = false,

    /// The fields a scene file must set: the bake refuses the component without them.
    pub const scene_required = .{"asset"};
};

/// A sprite: a 2D sprite, or a card in a 3D scene.
pub const Sprite = struct {
    /// The texture or sprite set. Required.
    asset: AssetRef(&.{ .texture, .sprite_set }) = .{},
    /// The frame of a sprite set.
    frame: u32 = 0,
    /// Size in world units.
    size: [2]f32 = .{ 1, 1 },
    /// The point of the sprite at the object's position, from 0 to 1 (0.5, 0 is the bottom centre).
    pivot: [2]f32 = .{ 0.5, 0 },
    /// A colour multiplied into the sprite, RGBA.
    tint: [4]u8 = .{ 255, 255, 255, 255 },
    /// A card that turns to face the camera.
    billboard: bool = false,

    /// The fields a scene file must set: the bake refuses the component without them.
    pub const scene_required = .{"asset"};
};

/// A light that shines in every direction, or a spot that shines in a cone.
pub const LightKind = enum(u8) { point, spot };

/// A light at the object's world position, shining along its forward axis (-Z) when it is a spot. `color` is sRGB, as a
/// colour picker gives it; the host decodes it to linear.
pub const Light = struct {
    kind: LightKind = .point,
    /// sRGB colour.
    color: [3]u8 = .{ 255, 255, 255 },
    /// Brightness, as `Light3d.intensity` on the host.
    intensity: f32 = 1,
    /// How far the light reaches, in world units.
    range: f32 = 10,
    /// Spot cone half angles in degrees: from the axis to the edge of the full beam and of the falloff.
    inner_angle: f32 = 30,
    outer_angle: f32 = 45,
    /// The light casts shadows.
    shadow: bool = false,
};

/// A particle effect emitter.
pub const Particles = struct {
    /// The particle effect. Required.
    effect: AssetRef(&.{.particles}) = .{},
    /// The emitter starts playing when it is spawned.
    play: bool = true,

    /// The fields a scene file must set: the bake refuses the component without them.
    pub const scene_required = .{"effect"};
};

/// The built-in components, by the name a scene file uses for them. Pass it to `Scene.components` like a game's own set.
pub const builtin = .{ .mesh = Mesh, .sprite = Sprite, .light = Light, .particles = Particles };

/// Compile error when `T` cannot be a scene component: a plain struct whose fields all have defaults, with no containers
/// (the World row rules, docs/world.md).
pub fn validateComponent(comptime T: type) void {
    gk_world.registry.validateRow(T);
}

/// The schema id of a component type: `gk_hash.schemaId` over its World layout signature (field names and types, not
/// the type's name). A baked table whose schema id differs from the type asked for is `error.SchemaMismatch`.
pub fn schemaId(comptime T: type) u64 {
    return comptime gk_hash.schemaId(gk_world.registry.signature(T));
}

/// The id of a component name in a baked table (`"mesh"`, `"prop"`).
pub fn nameId(name: []const u8) u64 {
    return gk_hash.XxHash3.hash(0, name);
}

/// The key of an object: XxHash3-64 of its name path below the scene root (`"Keep/Glow"`; the root is `""`). Saves and
/// hot reload name an object by its scene and key.
pub fn keyOf(path: []const u8) u64 {
    return gk_hash.XxHash3.hash(0, path);
}

/// The largest number of bytes the World codec writes for one `T` (docs/formats/world-image.md): the fixed row stride
/// of a component table.
pub fn maxEncodedSize(comptime T: type) usize {
    return comptime switch (@typeInfo(T)) {
        .void => 0,
        .bool => 1,
        .int => |i| if (T == usize or T == isize) 8 else (i.bits + 7) / 8,
        .float => @sizeOf(T),
        .@"enum" => |e| maxEncodedSize(e.tag_type),
        .vector => |v| v.len * maxEncodedSize(v.child),
        .array => |a| a.len * maxEncodedSize(a.child),
        .optional => |o| 1 + maxEncodedSize(o.child),
        .@"struct" => |s| blk: {
            if (gk_world.registry.isText(T)) break :blk 4 + T.capacity;
            var n: usize = 0;
            for (s.field_types, s.field_attrs) |FT, attr| {
                if (!attr.@"comptime") n += maxEncodedSize(FT);
            }
            break :blk n;
        },
        .@"union" => |u| blk: {
            var n: usize = 0;
            for (u.field_types) |FT| n = @max(n, maxEncodedSize(FT));
            break :blk maxEncodedSize(@typeInfo(u.tag_type.?).@"enum".tag_type) + n;
        },
        else => @compileError("gk_scene: unsupported component field type " ++ @typeName(T)),
    };
}

/// Writes `v` in the World codec's encoding into `out` (exactly `maxEncodedSize(T)` bytes), zero-padded.
pub fn encodeRow(comptime T: type, v: *const T, out: []u8) void {
    std.debug.assert(out.len == maxEncodedSize(T));
    @memset(out, 0);
    var sink = codec.Sink.toBuffer(out);
    codec.write(&sink, T, v);
    std.debug.assert(!sink.overflowed());
}

/// Euler angles in degrees to a unit quaternion (x, y, z, w), applying X, then Y, then Z: the order of the scene editor's
/// inspector (`gk_ui_controls.props.rotationFromDegrees`). The bake uses it on the source's `rotation`.
pub fn rotationFromDegrees(degrees: [3]f64) [4]f32 {
    const k = std.math.pi / 180.0 * 0.5;
    const x = degrees[0] * k;
    const y = degrees[1] * k;
    const z = degrees[2] * k;
    const sx = @sin(x);
    const cx = @cos(x);
    const sy = @sin(y);
    const cy = @cos(y);
    const sz = @sin(z);
    const cz = @cos(z);
    const q = [4]f64{
        sx * cy * cz - cx * sy * sz,
        cx * sy * cz + sx * cy * sz,
        cx * cy * sz - sx * sy * cz,
        cx * cy * cz + sx * sy * sz,
    };
    const inv = 1 / @sqrt(q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3]);
    return .{ @floatCast(q[0] * inv), @floatCast(q[1] * inv), @floatCast(q[2] * inv), @floatCast(q[3] * inv) };
}

// --- runtime ---------------------------------------------------------------------------------------------------------

/// Why a scene blob was refused.
pub const Error = error{
    /// Not a scene blob: wrong magic or a header that does not fit.
    BadMagic,
    /// The blob is of another format version: rebake it with this GabKit.
    VersionMismatch,
    /// The bytes are not the length the header says, or a section does not fit.
    BadSize,
    /// The object tree, a key, a table or a value breaks the rules of docs/formats/scene.md.
    CorruptData,
    /// `verify` found bytes that differ from what was baked.
    ContentHashMismatch,
    /// The component table of that name was baked from a type with another layout: rebake the scene.
    SchemaMismatch,
};

/// One object of a scene.
pub const Object = struct {
    /// The parent's index; null for the root (index 0).
    parent: ?u32,
    /// One past the last object of this object's subtree (pre-order).
    subtree_end: u32,
    /// The object's key (`keyOf` its name path).
    key: u64,
    /// The transform relative to the parent.
    local: Trs,
    /// The object's own `active` flag (a parent switched off does not change it).
    active: bool,
    /// Marked `.exported = true` in the source; the generated module names it.
    exported: bool,
    /// The asset id of the scene file that defined the object (the scene itself, a prefab it instances or a variant's base).
    origin: u64,
};

/// A view of a baked scene. Holds no memory of its own: the bytes must outlive it.
pub const Scene = struct {
    /// The blob the scene reads.
    bytes: []const u8,
    /// The decoded header.
    header: format.Header,
    /// Where each section of the blob starts.
    layout: format.Layout,

    /// Checks the structure of `bytes` (O(objects + tables + rows)): header, sizes, the pre-order tree, finite transforms,
    /// unit rotations, sorted unique keys, component tables. Allocates nothing. The content hash is `verify`'s job.
    pub fn parse(bytes: []const u8) Error!Scene {
        if (bytes.len < format.header_size or !std.mem.eql(u8, bytes[0..4], &format.magic)) return error.BadMagic;
        const h = format.Header.read(bytes);
        if (h.version != format.version) return error.VersionMismatch;
        if (std.mem.readInt(u16, bytes[6..8], .little) != 0) return error.CorruptData;
        const layout = format.Layout.compute(h.object_count, h.origin_count, h.table_count) orelse return error.BadSize;
        if (h.total_size != bytes.len or layout.tables_data > bytes.len) return error.BadSize;
        const s: Scene = .{ .bytes = bytes, .header = h, .layout = layout };
        try s.checkObjects();
        try s.checkTables();
        return s;
    }

    fn checkObjects(s: Scene) Error!void {
        const n = s.header.object_count;
        if (n == 0) return error.CorruptData;
        for (0..n) |i| {
            const o = s.record(i);
            if (i == 0) {
                if (o.parent != format.no_parent or o.subtree_end != n) return error.CorruptData;
            } else {
                if (o.parent >= i) return error.CorruptData;
                if (o.subtree_end <= i or o.subtree_end > s.record(o.parent).subtree_end) return error.CorruptData;
                // Pre-order: the parent is the nearest earlier object whose subtree is still open at `i`. The walk
                // passes each object once over the whole scene (an object is passed only when its subtree closes at
                // `i`), so the check is O(objects).
                var open: u32 = @intCast(i - 1);
                while (s.record(open).subtree_end <= i) open = s.record(open).parent;
                if (o.parent != open) return error.CorruptData;
            }
            if (o.origin >= s.header.origin_count) return error.CorruptData;
            if (o.flags & ~format.flags_known != 0) return error.CorruptData;
            for (o.position ++ o.rotation ++ o.scale) |f| if (!std.math.isFinite(f)) return error.CorruptData;
            for (o.scale) |f| if (f == 0) return error.CorruptData;
            const q = o.rotation;
            if (@abs(q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3] - 1) > 1e-3) return error.CorruptData;
        }
        // Keys: strictly ascending, each pointing at the object with that key, so the column is a bijection.
        var prev: u64 = 0;
        for (0..n) |k| {
            const e = s.keyEntry(k);
            if (k > 0 and e.key <= prev) return error.CorruptData;
            prev = e.key;
            if (e.index >= n or s.record(e.index).key != e.key) return error.CorruptData;
            if (std.mem.readInt(u32, s.bytes[s.layout.keys + k * format.key_size + 12 ..][0..4], .little) != 0) return error.CorruptData;
        }
    }

    fn checkTables(s: Scene) Error!void {
        var at: usize = s.layout.tables_data;
        var prev: u64 = 0;
        for (0..s.header.table_count) |t| {
            const th = s.tableHeader(t);
            if (t > 0 and th.name_id <= prev) return error.CorruptData;
            prev = th.name_id;
            if (th.row_count == 0 or th.row_count > s.header.object_count) return error.CorruptData;
            const span = format.tableSpan(th.row_count, th.stride) orelse return error.BadSize;
            if (span > s.bytes.len - at) return error.BadSize;
            var last: u32 = 0;
            for (0..th.row_count) |r| {
                const owner = std.mem.readInt(u32, s.bytes[at + r * 4 ..][0..4], .little);
                if (owner >= s.header.object_count or (r > 0 and owner <= last)) return error.CorruptData;
                last = owner;
            }
            at += span;
        }
        if (at != s.bytes.len) return error.BadSize;
    }

    /// `parse` under the name the asset hot reload calls (`host.asset_reload.Reload.watchBlob(gk_scene.Scene, id, .scene)`).
    pub fn load(bytes: []const u8) Error!Scene {
        return parse(bytes);
    }

    /// Checks the content hash over the whole blob (O(bytes)): a load-time or debug check, as `gk_assets.Pack.verify`.
    pub fn verify(s: Scene) Error!void {
        if (format.contentHash(s.bytes) != s.header.content_hash) return error.ContentHashMismatch;
    }

    /// The number of objects.
    pub fn len(s: Scene) u32 {
        return s.header.object_count;
    }

    /// XxHash3-64 of the blob after the hash field: pin it beside config hashes in a replay.
    pub fn contentHash(s: Scene) u64 {
        return s.header.content_hash;
    }

    /// A hash of what generated code depends on (object keys and indices, exported names, component schema ids). The
    /// generated module of the scene holds the same value as `structure_hash`.
    pub fn structureHash(s: Scene) u64 {
        return s.header.structure_hash;
    }

    fn record(s: Scene, i: usize) format.ObjectRecord {
        return format.ObjectRecord.read(s.bytes[s.layout.objects + i * format.object_size ..][0..format.object_size]);
    }

    fn keyEntry(s: Scene, k: usize) format.KeyEntry {
        return format.KeyEntry.read(s.bytes[s.layout.keys + k * format.key_size ..][0..format.key_size]);
    }

    fn tableHeader(s: Scene, t: usize) format.TableHeader {
        return format.TableHeader.read(s.bytes[s.layout.tables + t * format.table_header_size ..][0..format.table_header_size]);
    }

    /// Object `i` (pre-order; 0 is the root). `i` must be below `len()`.
    pub fn object(s: Scene, i: u32) Object {
        std.debug.assert(i < s.header.object_count);
        const r = s.record(i);
        return .{
            .parent = if (r.parent == format.no_parent) null else r.parent,
            .subtree_end = r.subtree_end,
            .key = r.key,
            .local = .{
                .translation = .{ .x = r.position[0], .y = r.position[1], .z = r.position[2] },
                .rotation = .{ .x = r.rotation[0], .y = r.rotation[1], .z = r.rotation[2], .w = r.rotation[3] },
                .scale = .{ .x = r.scale[0], .y = r.scale[1], .z = r.scale[2] },
            },
            .active = r.flags & format.flag_active != 0,
            .exported = r.flags & format.flag_exported != 0,
            .origin = std.mem.readInt(u64, s.bytes[s.layout.origins + r.origin * 8 ..][0..8], .little),
        };
    }

    /// The index of the object with `key`, or null when the scene has none (a renamed or deleted object after an update).
    /// A binary search over the sorted key column.
    pub fn find(s: Scene, key: u64) ?u32 {
        var lo: usize = 0;
        var hi: usize = s.header.object_count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const e = s.keyEntry(mid);
            if (e.key == key) return e.index;
            if (e.key < key) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    /// The world matrix of every object for one placement of the scene at `root`, in one pre-order pass: `out[i]` is
    /// `root * local(path to i)`. `out.len` must be at least `len()`. Allocates nothing.
    pub fn worldTransforms(s: Scene, root: Trs, out: []Mat4) void {
        std.debug.assert(out.len >= s.header.object_count);
        const base = root.toMat4();
        for (0..s.header.object_count) |i| {
            const o = s.object(@intCast(i));
            const local = o.local.toMat4();
            out[i] = if (o.parent) |p| out[p].mul(local) else base.mul(local);
        }
    }

    /// The rows of component `name` of `set` (a struct of component types such as `builtin` or a game's `components`),
    /// in object order. An absent table is an empty iterator. `SchemaMismatch` when the table was baked from another
    /// layout of the type; `CorruptData` when a stored value is not a legal value of the type or an `ObjectRef` points
    /// past the scene. Every call decodes and checks every row of the table (O(rows)): call it at load and keep the
    /// iterator (`at(r)` reads any row, and a copy restarts it), not once per frame.
    pub fn components(s: Scene, comptime set: anytype, comptime name: std.meta.FieldEnum(@TypeOf(set))) Error!Components(@field(set, @tagName(name))) {
        return s.componentsOf(@field(set, @tagName(name)), @tagName(name));
    }

    /// `components` with the type and the name given apart, for tools that walk a set.
    pub fn componentsOf(s: Scene, comptime T: type, name: []const u8) Error!Components(T) {
        comptime validateComponent(T);
        const table = (try s.findTable(nameId(name), schemaId(T), maxEncodedSize(T))) orelse return .{ .owners = &.{}, .rows = &.{} };
        const it: Components(T) = .{ .owners = table.owners, .rows = table.rows };
        for (0..table.count) |r| {
            var v: T = undefined;
            var reader: codec.Reader = .{ .data = it.rowBytes(r) };
            codec.readInto(T, &reader, &v) catch return error.CorruptData;
            if (!refsInRange(T, &v, s.header.object_count)) return error.CorruptData;
        }
        return it;
    }

    /// The number of rows of component `name` of `set`: how many World rows spawning it needs.
    pub fn count(s: Scene, comptime set: anytype, comptime name: std.meta.FieldEnum(@TypeOf(set))) Error!u32 {
        const T = @field(set, @tagName(name));
        const table = (try s.findTable(nameId(@tagName(name)), schemaId(T), maxEncodedSize(T))) orelse return 0;
        return table.count;
    }

    const Table = struct { count: u32, owners: []const u8, rows: []const u8 };

    fn findTable(s: Scene, name_id: u64, schema_id: u64, stride: usize) Error!?Table {
        var at: usize = s.layout.tables_data;
        for (0..s.header.table_count) |t| {
            const th = s.tableHeader(t);
            const span = format.tableSpan(th.row_count, th.stride).?;
            if (th.name_id == name_id) {
                if (th.schema_id != schema_id or th.stride != stride) return error.SchemaMismatch;
                return s.tableView(at, th);
            }
            at += span;
        }
        return null;
    }

    fn tableView(s: Scene, at: usize, th: format.TableHeader) Table {
        const rows_at = at + format.align8(th.row_count * 4);
        return .{
            .count = th.row_count,
            .owners = s.bytes[at..][0 .. th.row_count * 4],
            .rows = s.bytes[rows_at..][0 .. th.row_count * th.stride],
        };
    }

    /// The encoded row of `object` in a table, or null when the object has none (binary search of the owners).
    fn rowOf(table: Table, stride: usize, owner_index: u32) ?[]const u8 {
        var lo: usize = 0;
        var hi: usize = table.count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const owner = std.mem.readInt(u32, table.owners[mid * 4 ..][0..4], .little);
            if (owner == owner_index) return table.rows[mid * stride ..][0..stride];
            if (owner < owner_index) lo = mid + 1 else hi = mid;
        }
        return null;
    }
};

// --- spawning ----------------------------------------------------------------------------------------------------------

/// Where a spawned World row came from: the scene's asset id and the object's key. Keep it on the row to find the object
/// again after a hot reload or in a save (`scene.find(origin.key)`). The World snapshot never reads scene bytes.
pub const Origin = struct {
    /// The scene's asset id.
    scene: u64 = 0,
    /// The object's key in that scene.
    key: u64 = 0,
};

/// One object as `instantiate` hands it to a `Spawner` function.
pub const Placed = struct {
    /// The object's index in the scene (pre-order; 0 is the root).
    index: u32,
    /// The parent's index; null for the root.
    parent: ?u32,
    /// The object's key.
    key: u64,
    /// The scene's asset id and the object's key.
    origin: Origin,
    /// The object's world matrix for this placement.
    world: Mat4,
    /// Whether the object is active in the scene: its own flag is on and so is every ancestor's.
    active: bool,
};

/// One placement of a scene for `instantiate`.
pub const Placement = struct {
    /// The scene's asset id (`ids.Scene.beacon_gate.id()`), copied into every `Placed.origin`.
    scene_id: u64,
    /// Where the scene's root goes.
    root: Trs = .{},
    /// Scratch for the world transforms, at least `scene.len()` long. After the call it holds every object's world
    /// matrix for this placement.
    transforms: []Mat4,
};

/// Spawns one placement of `scene` into the game's own World rows. `Spawner` is a struct with one function per component
/// the game cares about, named after the component:
///
/// ```zig
/// const Spawner = struct {
///     pub fn prop(w: *World, at: gk_scene.Placed, p: scene_types.Prop) !void { ... }
///     pub fn light(w: *World, at: gk_scene.Placed, l: gk_scene.Light) !void { ... }
/// };
/// try gk_scene.instantiate(scene, scene_types.components, Spawner, &world, .{ .scene_id = id, .transforms = &buf });
/// ```
///
/// Each function name is a component of `set` or a built-in one (`builtin`), and its value parameter is that component's
/// type: both are compile errors otherwise. Components without a function are skipped. The calls run object by object in
/// pre-order and, for one object, in the order `Spawner` declares its functions. The first error stops the walk and is
/// returned, with the rows already spawned left in place: check room first with `scene.count`. Allocates nothing.
pub fn instantiate(scene: Scene, comptime set: anytype, comptime Spawner: type, ctx: anytype, at: Placement) !void {
    const names = comptime spawnerNames(set, Spawner);
    std.debug.assert(at.transforms.len >= scene.len());
    scene.worldTransforms(at.root, at.transforms);
    var its: SpawnIterators(set, names) = undefined;
    inline for (names, 0..) |name, k| its[k] = try scene.componentsOf(ComponentType(set, name), name);
    // Objects below this index are under a switched-off object (pre-order: a subtree is one run of indices).
    var inactive_until: u32 = 0;
    for (0..scene.len()) |i| {
        const index: u32 = @intCast(i);
        const own = scene.object(index);
        if (!own.active and index >= inactive_until) inactive_until = own.subtree_end;
        const active = index >= inactive_until;
        var placed: ?Placed = null;
        inline for (names, 0..) |name, k| {
            const it = &its[k];
            if (it.pos < it.len() and it.ownerAt(it.pos) == index) {
                if (placed == null) {
                    placed = .{ .index = index, .parent = own.parent, .key = own.key, .origin = .{ .scene = at.scene_id, .key = own.key }, .world = at.transforms[i], .active = active };
                }
                try @field(Spawner, name)(ctx, placed.?, it.next().?.value);
            }
        }
    }
}

/// The component type named `name`: from `set`, else a built-in one.
fn ComponentType(comptime set: anytype, comptime name: []const u8) type {
    if (@hasField(@TypeOf(set), name)) return @field(set, name);
    if (@hasField(@TypeOf(builtin), name)) return @field(builtin, name);
    @compileError("gk_scene.instantiate: Spawner function '" ++ name ++ "' names no component of the set and no built-in one");
}

fn spawnerNames(comptime set: anytype, comptime Spawner: type) []const []const u8 {
    comptime {
        var out: []const []const u8 = &.{};
        for (@typeInfo(Spawner).@"struct".decl_names) |name| {
            const F = @TypeOf(@field(Spawner, name));
            if (@typeInfo(F) != .@"fn") continue;
            const params = @typeInfo(F).@"fn".param_types;
            const T = ComponentType(set, name);
            if (params.len != 3 or params[1] != Placed or params[2] != T)
                @compileError("gk_scene.instantiate: Spawner." ++ name ++ " must be `fn (ctx, gk_scene.Placed, " ++ @typeName(T) ++ ") !void`");
            out = out ++ .{name};
        }
        return out;
    }
}

fn SpawnIterators(comptime set: anytype, comptime names: []const []const u8) type {
    var types: [names.len]type = undefined;
    for (names, &types) |name, *T| T.* = Components(ComponentType(set, name));
    return @Tuple(&types);
}

// --- hot reload ----------------------------------------------------------------------------------------------------------

/// How one object differs between two bakes of a scene, matched by key. Objects that did not change are not listed, even
/// when their index moved: look objects up by key (`Scene.find`), never by an old index.
pub const Change = struct {
    /// The object's key, the same in both bakes.
    key: u64,
    /// The object's index in the old scene; null when it was added.
    old: ?u32,
    /// The object's index in the new scene; null when it was removed.
    new: ?u32,
    /// The object's local transform changed, or an ancestor's did: its world transform may differ.
    moved: bool = false,
    /// A component was added or removed or holds another value (or another layout). An `ObjectRef` of a component of the
    /// set given to `diff` counts as the same value when its target has the same key; in other components it is compared
    /// by object index.
    changed: bool = false,
    /// The `active` flag changed on the object or on an ancestor: whether it is active in the scene may differ.
    switched: bool = false,
};

/// Lists the objects added, removed, moved, changed or switched between `old` and `new`, in ascending key order, into
/// `out`. `set` is the game's component set (`scene_types.components`, or `.{}`): their object references are compared
/// by target key. The descendants of a moved or switched object are listed with the same flag, so re-placing what is
/// listed is enough. `out.len >= old.len() + new.len()` always suffices; a shorter buffer that runs out is
/// `error.NoSpaceLeft`. Allocates nothing. Both scenes must have passed `parse`, and `old` must still be readable (after a
/// hot reload: until the next one).
pub fn diff(old: Scene, new: Scene, comptime set: anytype, out: []Change) error{NoSpaceLeft}![]Change {
    var n: usize = 0;
    var i: usize = 0;
    var j: usize = 0;
    while (i < old.len() or j < new.len()) {
        const ka: ?format.KeyEntry = if (i < old.len()) old.keyEntry(i) else null;
        const kb: ?format.KeyEntry = if (j < new.len()) new.keyEntry(j) else null;
        var c: Change = undefined;
        if (kb == null or (ka != null and ka.?.key < kb.?.key)) {
            c = .{ .key = ka.?.key, .old = ka.?.index, .new = null };
            i += 1;
        } else if (ka == null or kb.?.key < ka.?.key) {
            c = .{ .key = kb.?.key, .old = null, .new = kb.?.index };
            j += 1;
        } else {
            i += 1;
            j += 1;
            const own = ownChange(old, ka.?.index, new, kb.?.index);
            c = .{
                .key = ka.?.key,
                .old = ka.?.index,
                .new = kb.?.index,
                .moved = own.moved,
                .switched = own.switched,
                .changed = !sameComponents(set, old, ka.?.index, new, kb.?.index),
            };
            // An object matched by key has every ancestor matched too: a key is the hash of its name path.
            var up = new.object(kb.?.index).parent;
            while (up) |p| : (up = new.object(p).parent) {
                if (c.moved and c.switched) break;
                const parent = ownChange(old, old.find(new.object(p).key).?, new, p);
                c.moved = c.moved or parent.moved;
                c.switched = c.switched or parent.switched;
            }
            if (!c.moved and !c.switched and !c.changed) continue;
        }
        if (n == out.len) return error.NoSpaceLeft;
        out[n] = c;
        n += 1;
    }
    return out[0..n];
}

/// Whether object `oi` of `old` and `ni` of `new` differ in their own transform or `active` flag.
fn ownChange(old: Scene, oi: u32, new: Scene, ni: u32) struct { moved: bool, switched: bool } {
    const ro = old.record(oi);
    const rn = new.record(ni);
    return .{
        .moved = !std.mem.eql(f32, &(ro.position ++ ro.rotation ++ ro.scale), &(rn.position ++ rn.rotation ++ rn.scale)),
        .switched = (ro.flags ^ rn.flags) & format.flag_active != 0,
    };
}

/// Whether object `oi` of `old` and `ni` of `new` have rows in the same component tables with the same values. Rows of a
/// component of `set` or of the built-in set that holds object references are compared by value, references by their
/// target's key; every other row by its bytes.
fn sameComponents(comptime set: anytype, old: Scene, oi: u32, new: Scene, ni: u32) bool {
    var to: usize = 0;
    var tn: usize = 0;
    var at_o: usize = old.layout.tables_data;
    var at_n: usize = new.layout.tables_data;
    while (to < old.header.table_count or tn < new.header.table_count) {
        const ho: ?format.TableHeader = if (to < old.header.table_count) old.tableHeader(to) else null;
        const hn: ?format.TableHeader = if (tn < new.header.table_count) new.tableHeader(tn) else null;
        const take_old = hn == null or (ho != null and ho.?.name_id <= hn.?.name_id);
        const take_new = ho == null or (hn != null and hn.?.name_id <= ho.?.name_id);
        const ro = if (take_old) Scene.rowOf(old.tableView(at_o, ho.?), ho.?.stride, oi) else null;
        const rn = if (take_new) Scene.rowOf(new.tableView(at_n, hn.?), hn.?.stride, ni) else null;
        if ((ro == null) != (rn == null)) return false;
        if (ro != null) {
            if (ho.?.schema_id != hn.?.schema_id) return false;
            if (!sameRow(set, ho.?, ro.?, rn.?, old, new)) return false;
        }
        if (take_old) {
            at_o += format.tableSpan(ho.?.row_count, ho.?.stride).?;
            to += 1;
        }
        if (take_new) {
            at_n += format.tableSpan(hn.?.row_count, hn.?.stride).?;
            tn += 1;
        }
    }
    return true;
}

/// Two encoded rows of one table: by value when the table is a component with object references, else by bytes.
fn sameRow(comptime set: anytype, th: format.TableHeader, a: []const u8, b: []const u8, old: Scene, new: Scene) bool {
    inline for (.{ set, builtin }) |group| {
        inline for (@typeInfo(@TypeOf(group)).@"struct".field_names) |name| {
            const T = @field(group, name);
            if (comptime hasRefs(T)) {
                if (th.name_id == nameId(name) and th.schema_id == schemaId(T) and th.stride == maxEncodedSize(T)) {
                    var va: T = undefined;
                    var vb: T = undefined;
                    var ra: codec.Reader = .{ .data = a };
                    var rb: codec.Reader = .{ .data = b };
                    codec.readInto(T, &ra, &va) catch return false;
                    codec.readInto(T, &rb, &vb) catch return false;
                    return sameValue(T, &va, &vb, old, new);
                }
            }
        }
    }
    return std.mem.eql(u8, a, b);
}

fn hasRefs(comptime T: type) bool {
    if (isObjectRef(T)) return true;
    if (gk_world.registry.isText(T)) return false;
    return switch (@typeInfo(T)) {
        .@"struct" => |info| inline for (info.field_types, info.field_attrs) |FT, attr| {
            if (!attr.@"comptime" and hasRefs(FT)) break true;
        } else false,
        .array => |info| hasRefs(info.child),
        .optional => |o| hasRefs(o.child),
        .@"union" => |info| inline for (info.field_types) |FT| {
            if (hasRefs(FT)) break true;
        } else false,
        else => false,
    };
}

/// Field by field; an `ObjectRef` by the key of its target in its own scene, a float by its bits.
fn sameValue(comptime T: type, a: *const T, b: *const T, old: Scene, new: Scene) bool {
    if (comptime isObjectRef(T)) {
        const ia = a.get() orelse return b.get() == null;
        const ib = b.get() orelse return false;
        return old.object(ia).key == new.object(ib).key;
    }
    if (comptime gk_world.registry.isText(T)) return std.mem.eql(u8, a.slice(), b.slice());
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            if (info.layout == .@"packed") return std.meta.eql(a.*, b.*);
            inline for (info.field_names, info.field_types, info.field_attrs) |name, FT, attr| {
                if (!attr.@"comptime" and !sameValue(FT, &@field(a.*, name), &@field(b.*, name), old, new)) return false;
            }
            return true;
        },
        .array => |info| {
            for (a, b) |*x, *y| if (!sameValue(info.child, x, y, old, new)) return false;
            return true;
        },
        .optional => |o| {
            const x = if (a.*) |*v| v else return b.* == null;
            const y = if (b.*) |*v| v else return false;
            return sameValue(o.child, x, y, old, new);
        },
        .@"union" => {
            if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
            switch (a.*) {
                inline else => |*pa, tag| return sameValue(@TypeOf(pa.*), pa, &@field(b.*, @tagName(tag)), old, new),
            }
        },
        .float => |f| {
            const Bits = std.meta.Int(.unsigned, f.bits);
            return @as(Bits, @bitCast(a.*)) == @as(Bits, @bitCast(b.*));
        },
        else => return std.meta.eql(a.*, b.*),
    }
}

/// Every `ObjectRef` inside `v` is empty or below `objects`.
fn refsInRange(comptime T: type, v: *const T, objects: u32) bool {
    if (comptime isObjectRef(T)) return v.index == ObjectRef.none or v.index < objects;
    if (comptime gk_world.registry.isText(T)) return true;
    switch (@typeInfo(T)) {
        .@"struct" => |info| inline for (info.field_names, info.field_types, info.field_attrs) |name, FT, attr| {
            if (!attr.@"comptime" and !refsInRange(FT, &@field(v.*, name), objects)) return false;
        },
        .array => |info| for (v) |*e| if (!refsInRange(info.child, e, objects)) return false,
        .optional => |o| if (v.*) |*inner| return refsInRange(o.child, inner, objects),
        .@"union" => switch (v.*) {
            inline else => |*payload| return refsInRange(@TypeOf(payload.*), payload, objects),
        },
        else => {},
    }
    return true;
}

/// One row of a component table: the object that holds it and its value.
pub fn Component(comptime T: type) type {
    return struct { object: u32, value: T };
}

/// An iterator over one component table, in object order. Decodes each row by value; allocates nothing.
pub fn Components(comptime T: type) type {
    return struct {
        owners: []const u8,
        rows: []const u8,
        pos: u32 = 0,

        const Self = @This();
        const stride = maxEncodedSize(T);

        /// The number of rows.
        pub fn len(it: Self) u32 {
            return @intCast(it.owners.len / 4);
        }

        fn rowBytes(it: Self, r: usize) []const u8 {
            return it.rows[r * stride ..][0..stride];
        }

        fn ownerAt(it: Self, r: usize) u32 {
            return std.mem.readInt(u32, it.owners[r * 4 ..][0..4], .little);
        }

        /// Row `r` (below `len()`).
        pub fn at(it: Self, r: u32) Component(T) {
            var v: T = undefined;
            var reader: codec.Reader = .{ .data = it.rowBytes(r) };
            // `Scene.componentsOf` decoded and checked every row already.
            codec.readInto(T, &reader, &v) catch unreachable;
            return .{ .object = it.ownerAt(r), .value = v };
        }

        /// The next row, or null after the last.
        pub fn next(it: *Self) ?Component(T) {
            if (it.pos >= it.len()) return null;
            defer it.pos += 1;
            return it.at(it.pos);
        }
    };
}

test {
    _ = @import("tests.zig");
}
