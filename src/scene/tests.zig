const std = @import("std");
const scene = @import("root.zig");
const format = scene.format;
const testing = std.testing;

const Prop = struct {
    fire: bool = false,
    block_half: [2]u8 = .{ 0, 0 },
    kind: enum(u8) { wall, keep } = .wall,
    light: ?struct { range: f32 = 1 } = null,
};
const Door = struct { target: scene.ObjectRef = .{} };
const game = .{ .prop = Prop, .door = Door };

fn row(comptime T: type, v: T, a: std.mem.Allocator) ![]u8 {
    const out = try a.alloc(u8, scene.maxEncodedSize(T));
    scene.encodeRow(T, &v, out);
    return out;
}

fn obj(parent: u32, end: u32, path: []const u8, x: f32, flags: u32) format.ObjectRecord {
    return .{ .parent = parent, .subtree_end = end, .key = scene.keyOf(path), .position = .{ x, 0, 0 }, .rotation = .{ 0, 0, 0, 1 }, .scale = .{ 1, 1, 1 }, .flags = flags, .origin = 0 };
}

/// Root, A (child B), C. Props on A and C, a light on B, a door on C pointing at B.
fn sample(a: std.mem.Allocator) ![]u8 {
    const objects = [_]format.ObjectRecord{
        obj(format.no_parent, 4, "", 10, format.flag_active),
        obj(0, 3, "A", 1, format.flag_active),
        obj(1, 3, "A/B", 2, format.flag_active | format.flag_exported),
        obj(0, 4, "C", 3, 0),
    };
    var prop_rows: std.ArrayList(u8) = .empty;
    try prop_rows.appendSlice(a, try row(Prop, .{ .fire = true, .light = .{ .range = 8.5 } }, a));
    try prop_rows.appendSlice(a, try row(Prop, .{ .block_half = .{ 3, 1 }, .kind = .keep }, a));
    const tables = [_]format.TableInput{
        .{ .name_id = scene.nameId("prop"), .schema_id = scene.schemaId(Prop), .stride = @intCast(scene.maxEncodedSize(Prop)), .owners = &.{ 1, 3 }, .rows = prop_rows.items },
        .{ .name_id = scene.nameId("light"), .schema_id = scene.schemaId(scene.Light), .stride = @intCast(scene.maxEncodedSize(scene.Light)), .owners = &.{2}, .rows = try row(scene.Light, .{ .range = 6, .color = .{ 255, 90, 24 } }, a) },
        .{ .name_id = scene.nameId("door"), .schema_id = scene.schemaId(Door), .stride = @intCast(scene.maxEncodedSize(Door)), .owners = &.{3}, .rows = try row(Door, .{ .target = .{ .index = 2 } }, a) },
    };
    return format.write(a, &objects, &.{0x1234}, &tables, 0xabcd);
}

test "the World codec writes and reads one value outside a World" {
    // The design assumed `codec.write` and `codec.readInto` work on a single value; this is that check.
    const codec = @import("gk_world").codec;
    const v: Prop = .{ .fire = true, .block_half = .{ 2, 5 }, .light = .{ .range = 3 } };
    var buf: [scene.maxEncodedSize(Prop)]u8 = undefined;
    scene.encodeRow(Prop, &v, &buf);
    var back: Prop = undefined;
    var r: codec.Reader = .{ .data = &buf };
    try codec.readInto(Prop, &r, &back);
    try testing.expectEqualDeep(v, back);
    // The absent optional leaves its padding at zero: rows are fixed-size.
    try testing.expectEqual(@as(usize, 1 + 2 + 1 + 5), buf.len);
}

test "parse, objects, keys and find" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bytes = try sample(arena.allocator());
    const s = try scene.Scene.parse(bytes);
    try s.verify();
    try testing.expectEqual(@as(u32, 4), s.len());
    try testing.expectEqual(@as(u64, 0xabcd), s.structureHash());
    const b = s.object(2);
    try testing.expectEqual(@as(?u32, 1), b.parent);
    try testing.expect(b.exported and b.active);
    try testing.expect(!s.object(3).active);
    try testing.expectEqual(@as(u64, 0x1234), b.origin);
    try testing.expectEqual(@as(?u32, null), s.object(0).parent);
    for (0..4) |i| try testing.expectEqual(@as(?u32, @intCast(i)), s.find(s.object(@intCast(i)).key));
    try testing.expectEqual(@as(?u32, 2), s.find(scene.keyOf("A/B")));
    try testing.expectEqual(@as(?u32, null), s.find(scene.keyOf("A/Missing")));
}

test "world transforms compose in pre-order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try scene.Scene.parse(try sample(arena.allocator()));
    var out: [4]scene.Mat4 = undefined;
    s.worldTransforms(.{ .translation = .{ .x = 100 } }, &out);
    // Root 10, A 1, B 2, C 3: B sits at 100 + 10 + 1 + 2.
    try testing.expectEqual(@as(f32, 110), out[0].m[12]);
    try testing.expectEqual(@as(f32, 113), out[2].m[12]);
    try testing.expectEqual(@as(f32, 113), out[3].m[12]);
}

test "typed components, counts and schema checks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try scene.Scene.parse(try sample(arena.allocator()));
    var props = try s.components(game, .prop);
    try testing.expectEqual(@as(u32, 2), props.len());
    const first = props.next().?;
    try testing.expectEqual(@as(u32, 1), first.object);
    try testing.expect(first.value.fire);
    try testing.expectEqual(@as(f32, 8.5), first.value.light.?.range);
    const second = props.next().?;
    try testing.expectEqual(@as(u32, 3), second.object);
    try testing.expectEqual(@as([2]u8, .{ 3, 1 }), second.value.block_half);
    try testing.expect(props.next() == null);

    var lights = try s.components(scene.builtin, .light);
    try testing.expectEqual(@as(f32, 6), lights.next().?.value.range);
    try testing.expectEqual(@as(u32, 0), try s.count(scene.builtin, .mesh));
    var doors = try s.components(game, .door);
    try testing.expectEqual(@as(?u32, 2), doors.next().?.value.target.get());

    // The same name with another layout: the type changed after the bake.
    const Changed = struct { fire: bool = false, extra: u32 = 0 };
    try testing.expectError(error.SchemaMismatch, s.components(.{ .prop = Changed }, .prop));
}

/// The data offset of the table named `name` in a blob made by `sample`.
fn tableData(bytes: []const u8, name: []const u8) usize {
    const layout = format.Layout.compute(4, 1, 3).?;
    var at: usize = layout.tables_data;
    for (0..3) |t| {
        const th = format.TableHeader.read(bytes[layout.tables + t * format.table_header_size ..][0..format.table_header_size]);
        if (th.name_id == scene.nameId(name)) return at;
        at += format.tableSpan(th.row_count, th.stride).?;
    }
    unreachable;
}

fn patched(a: std.mem.Allocator, good: []const u8, at: usize, comptime T: type, value: T) ![]u8 {
    const bad = try a.dupe(u8, good);
    std.mem.writeInt(T, bad[at..][0..@sizeOf(T)], value, .little);
    return bad;
}

test "parse rejects broken blobs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try sample(a);
    const layout = format.Layout.compute(4, 1, 3).?;
    try testing.expectError(error.BadMagic, scene.Scene.parse(good[0..10]));
    try testing.expectError(error.BadSize, scene.Scene.parse(good[0 .. good.len - 8]));

    const obj0 = format.header_size;
    const Case = struct { at: usize, value: u32, err: scene.Error, wide: bool = false };
    const cases = [_]Case{
        // Reserved header field.
        .{ .at = 6, .value = 1, .err = error.CorruptData },
        // Object 2's parent is itself.
        .{ .at = obj0 + 2 * format.object_size, .value = 2, .err = error.CorruptData },
        // Object 2 (A/B) names the root as its parent while A's subtree is still open: not pre-order.
        .{ .at = obj0 + 2 * format.object_size, .value = 0, .err = error.CorruptData },
        // Object 1's subtree reaches past its parent's.
        .{ .at = obj0 + 1 * format.object_size + 4, .value = 5, .err = error.CorruptData },
        // Object 1's subtree ends before its child.
        .{ .at = obj0 + 1 * format.object_size + 4, .value = 2, .err = error.CorruptData },
        // A NaN position.
        .{ .at = obj0 + 16, .value = 0x7fc0_0000, .err = error.CorruptData },
        // A rotation that is not a unit quaternion.
        .{ .at = obj0 + 28 + 12, .value = @bitCast(@as(f32, 2)), .err = error.CorruptData },
        // A zero scale.
        .{ .at = obj0 + 44, .value = 0, .err = error.CorruptData },
        // An unknown flag.
        .{ .at = obj0 + 56, .value = 8, .err = error.CorruptData },
        // An origin past the origin column.
        .{ .at = obj0 + 60, .value = 1, .err = error.CorruptData },
        // A key entry pointing past the objects, and a non-zero reserved word in one.
        .{ .at = layout.keys + 8, .value = 4, .err = error.CorruptData },
        .{ .at = layout.keys + 12, .value = 1, .err = error.CorruptData },
        // Table name ids out of order.
        .{ .at = layout.tables + format.table_header_size, .value = 0, .err = error.CorruptData, .wide = true },
        // A table with no rows, and one whose span runs past the end.
        .{ .at = layout.tables + 16, .value = 0, .err = error.CorruptData },
        .{ .at = layout.tables + 20, .value = 0x7fff_ffff, .err = error.BadSize },
        // Owners out of range and out of order (the prop table has owners 1 and 3).
        .{ .at = tableData(good, "prop"), .value = 99, .err = error.CorruptData },
        .{ .at = tableData(good, "prop") + 4, .value = 1, .err = error.CorruptData },
    };
    for (cases, 0..) |c, i| {
        const bad = if (c.wide) try patched(a, good, c.at, u64, c.value) else if (c.at == 6) try patched(a, good, c.at, u16, @intCast(c.value)) else try patched(a, good, c.at, u32, c.value);
        _ = scene.Scene.parse(bad) catch |e| {
            if (e != c.err) std.debug.print("case {d}: {t}\n", .{ i, e });
            try testing.expectEqual(c.err, e);
            continue;
        };
        std.debug.print("case {d} parsed\n", .{i});
        return error.TestUnexpectedResult;
    }
    try testing.expectError(error.VersionMismatch, scene.Scene.parse(try patched(a, good, 4, u16, 2)));

    // Bytes after the last table.
    const longer = try a.alignedAlloc(u8, .@"16", good.len + 8);
    @memcpy(longer[0..good.len], good);
    @memset(longer[good.len..], 0);
    std.mem.writeInt(u32, longer[16..20], @intCast(longer.len), .little);
    try testing.expectError(error.BadSize, scene.Scene.parse(longer));

    // A changed byte parses but fails the content hash.
    const flipped = try a.dupe(u8, good);
    flipped[flipped.len - 1] ^= 1;
    const s = try scene.Scene.parse(flipped);
    try testing.expectError(error.ContentHashMismatch, s.verify());

    // A stored bool that is not 0 or 1 is caught when its table is read.
    const bad_bool = try a.dupe(u8, good);
    bad_bool[tableData(good, "prop") + format.align8(2 * 4)] = 7;
    try testing.expectError(error.CorruptData, (try scene.Scene.parse(bad_bool)).components(game, .prop));

    // An object reference past the scene is caught the same way; an empty one is fine.
    const door_row = tableData(good, "door") + format.align8(4);
    const far = try patched(a, good, door_row, u32, 4);
    try testing.expectError(error.CorruptData, (try scene.Scene.parse(far)).components(game, .door));
    const none = try patched(a, good, door_row, u32, scene.ObjectRef.none);
    var doors = try (try scene.Scene.parse(none)).components(game, .door);
    try testing.expectEqual(@as(?u32, null), doors.next().?.value.target.get());
}

test "Euler degrees match the inspector's XYZ order" {
    const q = scene.rotationFromDegrees(.{ 0, 90, 0 });
    try testing.expectApproxEqAbs(@as(f32, std.math.sqrt1_2), q[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, std.math.sqrt1_2), q[3], 1e-6);
    // X first, then Y, then Z: the product qz * qy * qx.
    const deg = [3]f32{ 30, 50, 70 };
    const k = std.math.pi / 180.0;
    const qx = scene.Quat.fromAxisAngle(scene.Vec3.unit_x, deg[0] * k);
    const qy = scene.Quat.fromAxisAngle(scene.Vec3.unit_y, deg[1] * k);
    const qz = scene.Quat.fromAxisAngle(scene.Vec3.unit_z, deg[2] * k);
    const want = qz.mul(qy).mul(qx);
    const got = scene.rotationFromDegrees(.{ deg[0], deg[1], deg[2] });
    try testing.expectApproxEqAbs(want.x, got[0], 1e-5);
    try testing.expectApproxEqAbs(want.y, got[1], 1e-5);
    try testing.expectApproxEqAbs(want.z, got[2], 1e-5);
    try testing.expectApproxEqAbs(want.w, got[3], 1e-5);
}

test "row strides" {
    try testing.expectEqual(@as(usize, 8 + 1), scene.maxEncodedSize(scene.AssetRef(&.{.mesh})));
    try testing.expectEqual(@as(usize, 4), scene.maxEncodedSize(scene.ObjectRef));
    try testing.expectEqual(@as(usize, 9 + 5 + 5 + 1 + 1), scene.maxEncodedSize(scene.Mesh));
}

const Spawned = struct {
    props: [4]struct { at: scene.Placed, value: Prop } = undefined,
    prop_count: usize = 0,
    lights: usize = 0,
    order: [8]u8 = undefined,
    calls: usize = 0,
    cap: usize = 4,

    const Spawner = struct {
        pub fn prop(w: *Spawned, at: scene.Placed, p: Prop) !void {
            if (w.prop_count == w.cap) return error.NoRoom;
            w.props[w.prop_count] = .{ .at = at, .value = p };
            w.prop_count += 1;
            w.order[w.calls] = 'p';
            w.calls += 1;
        }
        pub fn light(w: *Spawned, at: scene.Placed, l: scene.Light) !void {
            _ = at;
            _ = l;
            w.lights += 1;
            w.order[w.calls] = 'l';
            w.calls += 1;
        }
    };
};

test "instantiate spawns rows in pre-order with world transforms and origins, and stops at the first error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try scene.Scene.parse(try sample(arena.allocator()));
    var w: Spawned = .{};
    var transforms: [4]scene.Mat4 = undefined;
    try scene.instantiate(s, game, Spawned.Spawner, &w, .{ .scene_id = 77, .root = .{ .translation = .{ .x = 100 } }, .transforms = &transforms });
    try testing.expectEqual(@as(usize, 2), w.prop_count);
    try testing.expectEqual(@as(usize, 1), w.lights);
    // A (prop), A/B (light), C (prop).
    try testing.expectEqualStrings("plp", w.order[0..w.calls]);
    const c = w.props[1];
    try testing.expectEqual(@as(u32, 3), c.at.index);
    try testing.expectEqual(@as(?u32, 0), c.at.parent);
    try testing.expectEqual(scene.Origin{ .scene = 77, .key = scene.keyOf("C") }, c.at.origin);
    try testing.expectEqual(@as(f32, 113), c.at.world.m[12]);
    try testing.expect(!c.at.active);
    try testing.expectEqual(@as([2]u8, .{ 3, 1 }), c.value.block_half);

    var full: Spawned = .{ .cap = 1 };
    try testing.expectError(error.NoRoom, scene.instantiate(s, game, Spawned.Spawner, &full, .{ .scene_id = 77, .transforms = &transforms }));
    try testing.expectEqual(@as(usize, 1), full.prop_count);
    try testing.expectEqual(@as(usize, 1), full.lights);

}

/// `sample` with A moved, B's light changed, C switched on, and a new object D in place of nothing.
fn edited(a: std.mem.Allocator) ![]u8 {
    const objects = [_]format.ObjectRecord{
        obj(format.no_parent, 5, "", 10, format.flag_active),
        obj(0, 3, "A", 1.5, format.flag_active),
        obj(1, 3, "A/B", 2, format.flag_active | format.flag_exported),
        obj(0, 4, "C", 3, format.flag_active),
        obj(0, 5, "D", 4, format.flag_active),
    };
    var prop_rows: std.ArrayList(u8) = .empty;
    try prop_rows.appendSlice(a, try row(Prop, .{ .fire = true, .light = .{ .range = 8.5 } }, a));
    try prop_rows.appendSlice(a, try row(Prop, .{ .block_half = .{ 3, 1 }, .kind = .keep }, a));
    const tables = [_]format.TableInput{
        .{ .name_id = scene.nameId("prop"), .schema_id = scene.schemaId(Prop), .stride = @intCast(scene.maxEncodedSize(Prop)), .owners = &.{ 1, 3 }, .rows = prop_rows.items },
        .{ .name_id = scene.nameId("light"), .schema_id = scene.schemaId(scene.Light), .stride = @intCast(scene.maxEncodedSize(scene.Light)), .owners = &.{2}, .rows = try row(scene.Light, .{ .range = 7, .color = .{ 255, 90, 24 } }, a) },
        .{ .name_id = scene.nameId("door"), .schema_id = scene.schemaId(Door), .stride = @intCast(scene.maxEncodedSize(Door)), .owners = &.{3}, .rows = try row(Door, .{ .target = .{ .index = 2 } }, a) },
    };
    return format.write(a, &objects, &.{0x1234}, &tables, 0xabcd);
}

test "diff lists added, removed, moved, changed and switched objects by key" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = try scene.Scene.parse(try sample(a));
    const new = try scene.Scene.parse(try edited(a));
    var buf: [9]scene.Change = undefined;
    try testing.expectEqual(@as(usize, 0), (try scene.diff(old, old, .{}, &buf)).len);
    const changes = try scene.diff(old, new, .{}, &buf);
    try testing.expectEqual(@as(usize, 4), changes.len);
    for (changes, 1..) |c, k| if (k < changes.len) try testing.expect(c.key < changes[k].key);
    const find = struct {
        fn f(list: []const scene.Change, path: []const u8) scene.Change {
            for (list) |c| if (c.key == scene.keyOf(path)) return c;
            unreachable;
        }
    }.f;
    try testing.expectEqual(scene.Change{ .key = scene.keyOf("A"), .old = 1, .new = 1, .moved = true }, find(changes, "A"));
    // B's light changed, and B moved with its parent.
    try testing.expectEqual(scene.Change{ .key = scene.keyOf("A/B"), .old = 2, .new = 2, .moved = true, .changed = true }, find(changes, "A/B"));
    try testing.expectEqual(scene.Change{ .key = scene.keyOf("C"), .old = 3, .new = 3, .switched = true }, find(changes, "C"));
    try testing.expectEqual(scene.Change{ .key = scene.keyOf("D"), .old = null, .new = 4 }, find(changes, "D"));
    // The other way round, D is removed.
    try testing.expectEqual(scene.Change{ .key = scene.keyOf("D"), .old = 4, .new = null }, find(try scene.diff(new, old, .{}, &buf), "D"));
    try testing.expectError(error.NoSpaceLeft, scene.diff(old, new, .{}, buf[0..3]));
}

/// `sample` with A's transform, A's flags and the door's target chosen, and optionally an object X inserted before A, which
/// moves A, A/B and C one index up.
fn variant(a: std.mem.Allocator, a_x: f32, a_flags: u32, with_x: bool, door_target: u32) ![]u8 {
    const shift: u32 = @intFromBool(with_x);
    var objects: std.ArrayList(format.ObjectRecord) = .empty;
    try objects.append(a, obj(format.no_parent, 4 + shift, "", 10, format.flag_active));
    if (with_x) try objects.append(a, obj(0, 2, "X", 7, format.flag_active));
    try objects.append(a, obj(0, 3 + shift, "A", a_x, a_flags));
    try objects.append(a, obj(1 + shift, 3 + shift, "A/B", 2, format.flag_active | format.flag_exported));
    try objects.append(a, obj(0, 4 + shift, "C", 3, 0));
    var prop_rows: std.ArrayList(u8) = .empty;
    try prop_rows.appendSlice(a, try row(Prop, .{ .fire = true, .light = .{ .range = 8.5 } }, a));
    try prop_rows.appendSlice(a, try row(Prop, .{ .block_half = .{ 3, 1 }, .kind = .keep }, a));
    const tables = [_]format.TableInput{
        .{ .name_id = scene.nameId("prop"), .schema_id = scene.schemaId(Prop), .stride = @intCast(scene.maxEncodedSize(Prop)), .owners = &.{ 1 + shift, 3 + shift }, .rows = prop_rows.items },
        .{ .name_id = scene.nameId("light"), .schema_id = scene.schemaId(scene.Light), .stride = @intCast(scene.maxEncodedSize(scene.Light)), .owners = &.{2 + shift}, .rows = try row(scene.Light, .{ .range = 6, .color = .{ 255, 90, 24 } }, a) },
        .{ .name_id = scene.nameId("door"), .schema_id = scene.schemaId(Door), .stride = @intCast(scene.maxEncodedSize(Door)), .owners = &.{3 + shift}, .rows = try row(Door, .{ .target = .{ .index = door_target } }, a) },
    };
    return format.write(a, objects.items, &.{0x1234}, &tables, 0xabcd);
}

test "diff compares object references by their target's key: an index shift is no change, a retarget is" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = try scene.Scene.parse(try sample(a));
    var buf: [10]scene.Change = undefined;

    // X pushes A/B from index 2 to 3; the door still points at A/B.
    const shifted = try scene.Scene.parse(try variant(a, 1, format.flag_active, true, 3));
    const same = try scene.diff(old, shifted, game, &buf);
    try testing.expectEqual(@as(usize, 1), same.len);
    try testing.expectEqual(scene.Change{ .key = scene.keyOf("X"), .old = null, .new = 1 }, same[0]);

    // The door now points at A, which sits at A/B's old index 2: the bytes are the same, the target is not.
    const retargeted = try scene.Scene.parse(try variant(a, 1, format.flag_active, true, 2));
    const changes = try scene.diff(old, retargeted, game, &buf);
    try testing.expectEqual(@as(usize, 2), changes.len);
    for (changes) |c| {
        if (c.key == scene.keyOf("X")) continue;
        try testing.expectEqual(scene.Change{ .key = scene.keyOf("C"), .old = 3, .new = 4, .changed = true }, c);
    }
}

test "diff lists the descendants of a moved or switched object with the same flag" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = try scene.Scene.parse(try sample(a));
    var buf: [8]scene.Change = undefined;

    // Only A moved; A/B is the same object under a moved parent.
    const moved = try scene.diff(old, try scene.Scene.parse(try variant(a, 1.5, format.flag_active, false, 2)), game, &buf);
    try testing.expectEqual(@as(usize, 2), moved.len);
    for (moved) |c| {
        try testing.expect(c.key == scene.keyOf("A") or c.key == scene.keyOf("A/B"));
        try testing.expect(c.moved and !c.changed and !c.switched);
    }

    // A switched off: A/B is no longer active in the scene.
    const switched = try scene.diff(old, try scene.Scene.parse(try variant(a, 1, 0, false, 2)), game, &buf);
    try testing.expectEqual(@as(usize, 2), switched.len);
    for (switched) |c| try testing.expect(c.switched and !c.moved and !c.changed);
}

test "instantiate hands an object under a switched-off parent active = false" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try scene.Scene.parse(try variant(arena.allocator(), 1, 0, false, 2));
    const Lights = struct {
        active: ?bool = null,
        pub fn light(l: *@This(), at: scene.Placed, _: scene.Light) !void {
            l.active = at.active;
        }
    };
    var seen: Lights = .{};
    var transforms: [4]scene.Mat4 = undefined;
    try scene.instantiate(s, game, Lights, &seen, .{ .scene_id = 1, .transforms = &transforms });
    try testing.expectEqual(@as(?bool, false), seen.active);
}
