//! `host.scene.Draw`: the built-in components of a baked scene (`gk_scene`: `mesh`, `sprite`, `light`, `particles`) as
//! rows for the existing renderers. `init` resolves every asset id the scene names to a drawer handle once, through the
//! game's `Resolver` (it loads nothing), and `append` writes `gpu.Instance3d`, `gpu.Light3d`, `gpu.Billboard3d` and
//! emitter rows into caller lists each frame, from the world transforms of `Scene.worldTransforms`. It allocates only in
//! `init` and when the scene it is given was hot reloaded. See docs/scene.md "Drawing a scene (`host.scene.Draw`)".
//!
//! ```zig
//! var draw = try host.scene.Draw.init(gpa, scene, resolver, null);
//! scene.worldTransforms(placement, transforms);
//! var out: host.scene.Draw.Out = .{ .instances = .initBuffer(&instance_buf), .lights = .initBuffer(&light_buf) };
//! try draw.append(scene, transforms, &out);
//! // Layer.scene3d: .instances = out.instances.items, .lights = out.lights.items, .billboards = out.billboards.items
//! ```

const std = @import("std");
const gk_scene = @import("gk_scene");
const g3 = @import("gk_scene3d");
const gpu = @import("gpu/drawer.zig");

const Allocator = std.mem.Allocator;
const Mat4 = g3.Mat4;
const Vec3 = g3.Vec3;

/// A texture region a sprite draws.
pub const Image = struct {
    /// The texture the region is in.
    texture: gpu.Texture,
    /// The region in texels.
    src: @FieldType(gpu.Billboard3d, "src"),
};

/// Maps the asset ids a scene names to what the game loaded. A function returns null for an id it does not know; a
/// missing function is the same as returning null for every id. `init` fails with the first id that resolves to nothing.
pub const Resolver = struct {
    /// Passed to every function below as its first argument: the game's own loader or asset table.
    ctx: ?*anyopaque = null,
    /// A mesh asset id to a drawer mesh (`Drawer.loadMesh` of the pack's payload).
    mesh: ?*const fn (ctx: ?*anyopaque, id: u64) ?gpu.MeshId = null,
    /// A texture or sprite set id, and the sprite's `frame`, to a texture region.
    image: ?*const fn (ctx: ?*anyopaque, id: u64, frame: u32) ?Image = null,
    /// A particles asset id to the game's own handle for the effect (an index into its effects).
    effect: ?*const fn (ctx: ?*anyopaque, id: u64) ?u32 = null,
};

/// The asset `init` could not resolve.
pub const Missing = struct {
    /// The asset id, as the scene file names it.
    id: u64,
    /// The component that names it: "mesh", "sprite" or "particles".
    component: []const u8,
};

/// A sprite that is not a billboard: a flat sprite for a 2D layer, at its object's world transform.
pub const Sprite = struct {
    /// The index of the scene object the sprite belongs to.
    object: u32,
    /// The texture region, from `Resolver.image`.
    image: Image,
    /// The object's world transform, from the transforms given to `append`.
    world: Mat4,
    /// World units.
    size: [2]f32,
    /// The point of the sprite at the object's position, 0 to 1 on each axis (0.5, 0 is the bottom centre).
    pivot: [2]f32,
    /// Colour multiplier, RGBA, 255 is unchanged.
    tint: [4]u8,
};

/// A particle effect anchored to an object. The game plays the effect in its own `particles.System` (once, when `play`)
/// and moves it to `position` each frame.
pub const Emitter = struct {
    /// The index of the scene object the emitter belongs to.
    object: u32,
    /// The game's handle, from `Resolver.effect`.
    effect: u32,
    /// The object's world position this frame.
    position: [3]f32,
    /// The scene's `play` flag: when true, the game starts the effect once. When false, starting it is up to the game.
    play: bool,
};

/// What `Draw.init` and `Draw.append` can fail with: an error reading the scene's components, out of memory or a missing asset.
pub const Error = gk_scene.Error || error{
    OutOfMemory,
    /// An asset id of the scene resolved to nothing; see `Missing`.
    MissingAsset,
};

/// Turns a scene's built-in components into drawer rows. Make it with `init`, fill an `Out` with `append` each frame and free it
/// with `deinit`.
pub const Draw = struct {
    /// The allocator of the row tables, used again when a hot-reloaded scene is resolved.
    gpa: Allocator,
    /// Kept to resolve the ids again after a hot reload.
    resolver: Resolver,
    /// The content hash of the scene the rows were resolved from; `append` re-resolves when it changes.
    content_hash: u64,
    /// The content hash of a reloaded scene that failed to resolve, and the error: `append` returns it again, without
    /// retrying, until the scene changes. Out of memory is never kept: the next `append` tries again.
    failed_hash: ?u64 = null,
    /// The error of that failure, returned by `append` while `failed_hash` matches the scene.
    failed_error: Error = error.MissingAsset,
    /// The id that made the last re-resolve fail with `MissingAsset`; null after any other failure.
    missing: ?Missing = null,
    /// Per object: switched off, or below a switched-off object. Hidden objects draw nothing.
    hidden: []bool,
    meshes: []MeshRow,
    sprites: []SpriteRow,
    lights: []LightRow,
    emitters: []EmitterRow,

    const MeshRow = struct { object: u32, mesh: gpu.MeshId, value: gk_scene.Mesh };
    const SpriteRow = struct { object: u32, image: Image, value: gk_scene.Sprite };
    const LightRow = struct { object: u32, value: gk_scene.Light };
    const EmitterRow = struct { object: u32, effect: u32, play: bool };

    /// Caller lists that `append` fills, each made with `.initBuffer(&buf)`: they never grow. A list left empty
    /// (`.empty`) has no room, which is fine while the scene has no rows of that kind.
    pub const Out = struct {
        instances: std.ArrayList(gpu.Instance3d) = .empty,
        lights: std.ArrayList(gpu.Light3d) = .empty,
        /// Sprites with `billboard = true`, as 3D sprite cards.
        billboards: std.ArrayList(gpu.Billboard3d) = .empty,
        /// The other sprites, for a 2D layer.
        sprites: std.ArrayList(Sprite) = .empty,
        emitters: std.ArrayList(Emitter) = .empty,

        /// Empties every list and keeps its buffer: call it before each frame's `append` calls.
        pub fn clear(o: *Out) void {
            o.instances.clearRetainingCapacity();
            o.lights.clearRetainingCapacity();
            o.billboards.clearRetainingCapacity();
            o.sprites.clearRetainingCapacity();
            o.emitters.clearRetainingCapacity();
        }
    };

    /// Resolves the scene's mesh, sprite and particle ids through `resolver`. On `MissingAsset`, `missing` (when given)
    /// names the id and its component.
    pub fn init(gpa: Allocator, scene: gk_scene.Scene, resolver: Resolver, missing: ?*Missing) Error!Draw {
        const n = scene.len();
        const hidden = try gpa.alloc(bool, n);
        errdefer gpa.free(hidden);
        for (0..n) |i| {
            const o = scene.object(@intCast(i));
            hidden[i] = !o.active or (if (o.parent) |p| hidden[p] else false);
        }

        var meshes_it = try scene.components(gk_scene.builtin, .mesh);
        const meshes = try gpa.alloc(MeshRow, meshes_it.len());
        errdefer gpa.free(meshes);
        for (meshes) |*row| {
            const c = meshes_it.next().?;
            const id = c.value.asset.id;
            const mesh = (if (resolver.mesh) |f| f(resolver.ctx, id) else null) orelse return fail(missing, id, "mesh");
            row.* = .{ .object = c.object, .mesh = mesh, .value = c.value };
        }

        var sprites_it = try scene.components(gk_scene.builtin, .sprite);
        const sprites = try gpa.alloc(SpriteRow, sprites_it.len());
        errdefer gpa.free(sprites);
        for (sprites) |*row| {
            const c = sprites_it.next().?;
            const id = c.value.asset.id;
            const image = (if (resolver.image) |f| f(resolver.ctx, id, c.value.frame) else null) orelse return fail(missing, id, "sprite");
            row.* = .{ .object = c.object, .image = image, .value = c.value };
        }

        var lights_it = try scene.components(gk_scene.builtin, .light);
        const lights = try gpa.alloc(LightRow, lights_it.len());
        errdefer gpa.free(lights);
        for (lights) |*row| {
            const c = lights_it.next().?;
            row.* = .{ .object = c.object, .value = c.value };
        }

        var emitters_it = try scene.components(gk_scene.builtin, .particles);
        const emitters = try gpa.alloc(EmitterRow, emitters_it.len());
        errdefer gpa.free(emitters);
        for (emitters) |*row| {
            const c = emitters_it.next().?;
            const id = c.value.effect.id;
            const effect = (if (resolver.effect) |f| f(resolver.ctx, id) else null) orelse return fail(missing, id, "particles");
            row.* = .{ .object = c.object, .effect = effect, .play = c.value.play };
        }

        return .{
            .gpa = gpa,
            .resolver = resolver,
            .content_hash = scene.contentHash(),
            .hidden = hidden,
            .meshes = meshes,
            .sprites = sprites,
            .lights = lights,
            .emitters = emitters,
        };
    }

    fn fail(missing: ?*Missing, id: u64, component: []const u8) error{MissingAsset} {
        if (missing) |m| m.* = .{ .id = id, .component = component };
        return error.MissingAsset;
    }

    /// Frees the row tables.
    pub fn deinit(d: *Draw) void {
        d.gpa.free(d.hidden);
        d.gpa.free(d.meshes);
        d.gpa.free(d.sprites);
        d.gpa.free(d.lights);
        d.gpa.free(d.emitters);
        d.* = undefined;
    }

    /// Writes the rows of every visible object into `out`, placed by `transforms` (`scene.worldTransforms` of this same
    /// scene, at least `scene.len()` long: after a hot reload, run `worldTransforms` again first). `scene` is the scene as
    /// it is now: after a hot reload (another content hash) the ids are resolved again first, which allocates. A failure
    /// draws nothing and is returned again, without retrying, until the scene changes (see `failed_hash`).
    /// `error.NoSpaceLeft` when a list of `out` is full. Allocates nothing otherwise.
    pub fn append(d: *Draw, scene: gk_scene.Scene, transforms: []const Mat4, out: *Out) (Error || error{NoSpaceLeft})!void {
        // The old rows name objects of the old scene, so they cannot be placed by the new one's transforms.
        if (scene.contentHash() == d.failed_hash) return d.failed_error;
        if (scene.contentHash() != d.content_hash) {
            var missing: Missing = undefined;
            if (init(d.gpa, scene, d.resolver, &missing)) |fresh| {
                d.deinit();
                d.* = fresh;
            } else |err| {
                d.missing = if (err == error.MissingAsset) missing else null;
                if (err != error.OutOfMemory) {
                    d.failed_hash = scene.contentHash();
                    d.failed_error = err;
                }
                return err;
            }
        }
        std.debug.assert(transforms.len >= d.hidden.len);
        for (d.meshes) |row| {
            if (d.hidden[row.object]) continue;
            const m = row.value;
            out.instances.appendBounded(.{
                .mesh = row.mesh,
                .world = transforms[row.object],
                .metallic = m.metallic,
                .roughness = m.roughness,
                .occluder = m.occluder,
                .cast = if (m.cast_shadow) .all else .none,
            }) catch return error.NoSpaceLeft;
        }
        for (d.lights) |row| {
            if (d.hidden[row.object]) continue;
            out.lights.appendBounded(light(row.value, transforms[row.object])) catch return error.NoSpaceLeft;
        }
        for (d.sprites) |row| {
            if (d.hidden[row.object]) continue;
            const s = row.value;
            const world = transforms[row.object];
            if (s.billboard) {
                const p = world.transformPoint(.zero);
                const size = [2]f32{ s.size[0] * axisLength(world, 0), s.size[1] * axisLength(world, 1) };
                out.billboards.appendBounded(.{
                    .texture = row.image.texture,
                    .src = row.image.src,
                    .position = .{ p.x, p.y, p.z },
                    .size = size,
                    .pivot = s.pivot,
                    .mode = .card,
                    .tint = .{ .r = s.tint[0], .g = s.tint[1], .b = s.tint[2], .a = s.tint[3] },
                }) catch return error.NoSpaceLeft;
            } else {
                out.sprites.appendBounded(.{ .object = row.object, .image = row.image, .world = world, .size = s.size, .pivot = s.pivot, .tint = s.tint }) catch return error.NoSpaceLeft;
            }
        }
        for (d.emitters) |row| {
            if (d.hidden[row.object]) continue;
            const p = transforms[row.object].transformPoint(.zero);
            out.emitters.appendBounded(.{ .object = row.object, .effect = row.effect, .position = .{ p.x, p.y, p.z }, .play = row.play }) catch return error.NoSpaceLeft;
        }
    }
};

/// A scene light at its object's world position, shining along the object's forward axis (-Z). The colour is sRGB bytes
/// in the source and linear here; the angles are half angles in degrees.
fn light(l: gk_scene.Light, world: Mat4) gpu.Light3d {
    const p = world.transformPoint(.zero);
    const dir = world.transformDir(.{ .x = 0, .y = 0, .z = -1 }).normalize(.{ .x = 0, .y = 0, .z = -1 });
    const deg = std.math.pi / 180.0;
    return .{
        .kind = switch (l.kind) {
            .point => .point,
            .spot => .spot,
        },
        .position = .{ p.x, p.y, p.z },
        .direction = .{ dir.x, dir.y, dir.z },
        .range = l.range,
        .color = .{ srgbToLinear(l.color[0]), srgbToLinear(l.color[1]), srgbToLinear(l.color[2]) },
        .intensity = l.intensity,
        .inner_angle = l.inner_angle * deg,
        .outer_angle = l.outer_angle * deg,
        .shadow = l.shadow,
    };
}

/// One sRGB byte as a linear value, 0 to 1.
fn srgbToLinear(v: u8) f32 {
    const c = @as(f32, @floatFromInt(v)) / 255;
    return if (c <= 0.04045) c / 12.92 else std.math.pow(f32, (c + 0.055) / 1.055, 2.4);
}

/// The length of the world matrix's axis `c` (0 is X): the object's world scale along it.
fn axisLength(m: Mat4, c: usize) f32 {
    return @sqrt(m.m[c * 4] * m.m[c * 4] + m.m[c * 4 + 1] * m.m[c * 4 + 1] + m.m[c * 4 + 2] * m.m[c * 4 + 2]);
}

// --- tests (no GPU: handles are plain values here) ---------------------------------------------------------------------

const testing = std.testing;
const format = gk_scene.format;

fn record(parent: u32, end: u32, path: []const u8, pos: [3]f32, flags: u32) format.ObjectRecord {
    return .{ .parent = parent, .subtree_end = end, .key = gk_scene.keyOf(path), .position = pos, .rotation = .{ 0, 0, 0, 1 }, .scale = .{ 1, 1, 1 }, .flags = flags, .origin = 0 };
}

fn rowOf(comptime T: type, a: Allocator, v: T) ![]u8 {
    const out = try a.alloc(u8, gk_scene.maxEncodedSize(T));
    gk_scene.encodeRow(T, &v, out);
    return out;
}

fn table(comptime T: type, name: []const u8, owners: []const u32, rows: []const u8) format.TableInput {
    return .{ .name_id = gk_scene.nameId(name), .schema_id = gk_scene.schemaId(T), .stride = @intCast(gk_scene.maxEncodedSize(T)), .owners = owners, .rows = rows };
}

/// Root (mesh 7) at y 1; Lamp (spot light, range `range`) 2 above it; Card (billboard sprite 8, scale 2); Off (switched
/// off) with a child mesh 7 and a fire (particles 9) that are hidden with it; Fire (particles 9) at x 3.
fn sampleScene(a: Allocator, range: f32) ![]u8 {
    var objects = [_]format.ObjectRecord{
        record(format.no_parent, 6, "", .{ 0, 1, 0 }, format.flag_active),
        record(0, 2, "Lamp", .{ 0, 2, 0 }, format.flag_active),
        record(0, 3, "Card", .{ 1, 0, 0 }, format.flag_active),
        record(0, 5, "Off", .{ 0, 0, 0 }, 0),
        record(3, 5, "Off/Child", .{ 0, 0, 0 }, format.flag_active),
        record(0, 6, "Fire", .{ 3, 0, 0 }, format.flag_active),
    };
    objects[2].scale = .{ 2, 2, 2 };
    const mesh_rows = try std.mem.concat(a, u8, &.{
        try rowOf(gk_scene.Mesh, a, .{ .asset = .{ .id = 7, .kind = @intFromEnum(@import("gk_assets").Kind.mesh) }, .cast_shadow = false }),
        try rowOf(gk_scene.Mesh, a, .{ .asset = .{ .id = 7, .kind = @intFromEnum(@import("gk_assets").Kind.mesh) } }),
    });
    const fire_rows = try std.mem.concat(a, u8, &.{
        try rowOf(gk_scene.Particles, a, .{ .effect = .{ .id = 9, .kind = 1 } }),
        try rowOf(gk_scene.Particles, a, .{ .effect = .{ .id = 9, .kind = 1 }, .play = false }),
    });
    const tables = [_]format.TableInput{
        table(gk_scene.Mesh, "mesh", &.{ 0, 4 }, mesh_rows),
        table(gk_scene.Light, "light", &.{1}, try rowOf(gk_scene.Light, a, .{ .kind = .spot, .color = .{ 255, 0, 51 }, .range = range, .inner_angle = 30, .outer_angle = 45 })),
        table(gk_scene.Sprite, "sprite", &.{2}, try rowOf(gk_scene.Sprite, a, .{ .asset = .{ .id = 8, .kind = 1 }, .size = .{ 1, 3 }, .billboard = true })),
        table(gk_scene.Particles, "particles", &.{ 4, 5 }, fire_rows),
    };
    return format.write(a, &objects, &.{1}, &tables, 0);
}

const Fake = struct {
    fn mesh(_: ?*anyopaque, id: u64) ?gpu.MeshId {
        return if (id == 7) @enumFromInt(3) else null;
    }
    fn image(_: ?*anyopaque, id: u64, frame: u32) ?Image {
        if (id != 8) return null;
        return .{ .texture = undefined, .src = .{ .x = @floatFromInt(frame), .y = 0, .w = 16, .h = 32 } };
    }
    fn effect(_: ?*anyopaque, id: u64) ?u32 {
        return if (id == 9) 42 else null;
    }
    const resolver: Resolver = .{ .mesh = mesh, .image = image, .effect = effect };
};

test "Draw resolves once and writes rows for visible objects, allocating nothing per frame" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const scene = try gk_scene.Scene.parse(try sampleScene(arena.allocator(), 6));
    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    var d = try Draw.init(counting.allocator(), scene, Fake.resolver, null);
    defer d.deinit();
    const after_init = counting.allocations;

    var transforms: [6]Mat4 = undefined;
    scene.worldTransforms(.{}, &transforms);
    var ib: [4]gpu.Instance3d = undefined;
    var lb: [4]gpu.Light3d = undefined;
    var bb: [4]gpu.Billboard3d = undefined;
    var eb: [4]Emitter = undefined;
    var out: Draw.Out = .{ .instances = .initBuffer(&ib), .lights = .initBuffer(&lb), .billboards = .initBuffer(&bb), .emitters = .initBuffer(&eb) };
    for (0..3) |_| {
        out.clear();
        try d.append(scene, &transforms, &out);
    }
    try testing.expectEqual(after_init, counting.allocations);

    // The mesh under the switched-off object is hidden; the root's casts no shadow.
    try testing.expectEqual(@as(usize, 1), out.instances.items.len);
    try testing.expectEqual(@as(gpu.MeshId, @enumFromInt(3)), out.instances.items[0].mesh);
    try testing.expectEqual(@as(f32, 1), out.instances.items[0].world.m[13]);
    try testing.expect(out.instances.items[0].cast.cascade0 == false);

    const l = out.lights.items[0];
    try testing.expectEqual(.spot, l.kind);
    try testing.expectEqual([3]f32{ 0, 3, 0 }, l.position);
    try testing.expectEqual([3]f32{ 0, 0, -1 }, l.direction);
    // sRGB 255, 0, 51 is linear 1, 0, 0.0331.
    try testing.expectEqual(@as(f32, 1), l.color[0]);
    try testing.expectEqual(@as(f32, 0), l.color[1]);
    try testing.expectApproxEqAbs(@as(f32, 0.0331), l.color[2], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, std.math.pi / 6.0), l.inner_angle, 1e-6);

    const b = out.billboards.items[0];
    try testing.expectEqual([3]f32{ 1, 1, 0 }, b.position);
    try testing.expectEqual([2]f32{ 2, 6 }, b.size);
    try testing.expectEqual(.card, b.mode);

    try testing.expectEqual(@as(usize, 1), out.emitters.items.len);
    try testing.expectEqual(Emitter{ .object = 5, .effect = 42, .position = .{ 3, 1, 0 }, .play = false }, out.emitters.items[0]);

    // A full list is an error, not a silent drop.
    var none: Draw.Out = .{ .lights = .initBuffer(&lb), .billboards = .initBuffer(&bb), .emitters = .initBuffer(&eb) };
    try testing.expectError(error.NoSpaceLeft, d.append(scene, &transforms, &none));
}

test "Draw names the id it cannot resolve" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const scene = try gk_scene.Scene.parse(try sampleScene(arena.allocator(), 6));
    var missing: Missing = undefined;
    try testing.expectError(error.MissingAsset, Draw.init(testing.allocator, scene, .{ .mesh = Fake.mesh, .image = Fake.image }, &missing));
    try testing.expectEqual(Missing{ .id = 9, .component = "particles" }, missing);
}

test "a hot reloaded scene: the game diffs in on_reload, reruns worldTransforms, and Draw re-resolves by itself" {
    const asset_reload = @import("asset_reload.zig");
    if (!asset_reload.enabled) return error.SkipZigTest;
    const gk_assets = @import("gk_assets");
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const id = gk_assets.idOfPath("levels/room.scene.zon");

    // The game's side: the scene it spawned from, and what the last reload changed in it.
    const Game = struct {
        slot: *gk_scene.Scene = undefined,
        spawned: gk_scene.Scene = undefined,
        buf: [12]gk_scene.Change = undefined,
        changes: []const gk_scene.Change = &.{},

        // The old view stays readable until the next reload, so the diff happens here, when the id is listed.
        fn onReload(userdata: ?*anyopaque, report: *const asset_reload.Report) void {
            const g: *@This() = @ptrCast(@alignCast(userdata.?));
            for (report.changes) |c| if (c.id == gk_assets.idOfPath("levels/room.scene.zon")) {
                g.changes = gk_scene.diff(g.spawned, g.slot.*, .{}, &g.buf) catch unreachable;
                g.spawned = g.slot.*;
            };
        }
    };
    var game: Game = .{};
    var e0 = [_]gk_assets.NewEntry{.{ .id = id, .kind = .scene, .payload = try sampleScene(arena.allocator(), 6) }};
    const p0 = try gk_assets.build(a, &e0);
    defer a.free(p0);
    var r = try asset_reload.Reload.init(a, .{ .io = testing.io, .initial = p0, .on_reload = Game.onReload, .userdata = &game });
    defer r.deinit();
    game.slot = try r.watchBlob(gk_scene.Scene, id, .scene);
    game.spawned = game.slot.*;
    var d = try Draw.init(a, game.slot.*, Fake.resolver, null);
    defer d.deinit();

    var e1 = [_]gk_assets.NewEntry{.{ .id = id, .kind = .scene, .payload = try sampleScene(arena.allocator(), 9) }};
    const p1 = try gk_assets.build(a, &e1);
    defer a.free(p1);
    try testing.expect(r.reloadPack(p1));
    try testing.expect(r.tick(0).reloaded);
    try testing.expectEqual(@as(usize, 1), game.changes.len);
    try testing.expectEqual(gk_scene.Change{ .key = gk_scene.keyOf("Lamp"), .old = 1, .new = 1, .changed = true }, game.changes[0]);

    var transforms: [6]Mat4 = undefined;
    game.slot.worldTransforms(.{}, &transforms);
    var ib: [4]gpu.Instance3d = undefined;
    var lb: [4]gpu.Light3d = undefined;
    var bb: [4]gpu.Billboard3d = undefined;
    var eb: [4]Emitter = undefined;
    var out: Draw.Out = .{ .instances = .initBuffer(&ib), .lights = .initBuffer(&lb), .billboards = .initBuffer(&bb), .emitters = .initBuffer(&eb) };
    try d.append(game.slot.*, &transforms, &out);
    try testing.expectEqual(@as(f32, 9), out.lights.items[0].range);
    try testing.expectEqual(game.slot.contentHash(), d.content_hash);
}

test "a reloaded scene that fails to resolve returns its error until it changes, and names the id" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const good = try gk_scene.Scene.parse(try sampleScene(arena.allocator(), 6));
    const other = try gk_scene.Scene.parse(try sampleScene(arena.allocator(), 7));
    var d = try Draw.init(testing.allocator, good, Fake.resolver, null);
    defer d.deinit();
    d.resolver.effect = null;
    var transforms: [6]Mat4 = undefined;
    other.worldTransforms(.{}, &transforms);
    var out: Draw.Out = .{};
    try testing.expectError(error.MissingAsset, d.append(other, &transforms, &out));
    try testing.expectEqual(Missing{ .id = 9, .component = "particles" }, d.missing.?);
    try testing.expectError(error.MissingAsset, d.append(other, &transforms, &out));
    try testing.expectEqual(other.contentHash(), d.failed_hash.?);
}
