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

test "parse rejects broken blobs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try sample(a);
    try testing.expectError(error.BadMagic, scene.Scene.parse(good[0..10]));
    try testing.expectError(error.BadSize, scene.Scene.parse(good[0 .. good.len - 8]));

    const cases = [_]struct { at: usize, value: u32, err: scene.Error }{
        .{ .at = 4, .value = 2, .err = error.VersionMismatch },
        // Object 2's parent is itself.
        .{ .at = format.header_size + 2 * format.object_size, .value = 2, .err = error.CorruptData },
        // Object 1's subtree reaches past its parent's.
        .{ .at = format.header_size + 1 * format.object_size + 4, .value = 5, .err = error.CorruptData },
        // A NaN position.
        .{ .at = format.header_size + 16, .value = 0x7fc0_0000, .err = error.CorruptData },
        // A rotation that is not a unit quaternion.
        .{ .at = format.header_size + 28 + 12, .value = @bitCast(@as(f32, 2)), .err = error.CorruptData },
        // An unknown flag.
        .{ .at = format.header_size + 56, .value = 8, .err = error.CorruptData },
    };
    for (cases) |c| {
        const bad = try a.dupe(u8, good);
        if (c.at == 4) std.mem.writeInt(u16, bad[4..6], @intCast(c.value), .little) else std.mem.writeInt(u32, bad[c.at..][0..4], c.value, .little);
        try testing.expectError(c.err, scene.Scene.parse(bad));
    }

    // A changed byte parses but fails the content hash.
    const flipped = try a.dupe(u8, good);
    flipped[flipped.len - 1] ^= 1;
    const s = try scene.Scene.parse(flipped);
    try testing.expectError(error.ContentHashMismatch, s.verify());

    // A stored bool that is not 0 or 1 is caught when its table is first read.
    const layout = format.Layout.compute(4, 1, 3).?;
    // Tables sorted by name id; find the prop table's first row and break its `fire` byte.
    const ok = try scene.Scene.parse(good);
    var at: usize = layout.tables_data;
    for (0..3) |t| {
        const th = format.TableHeader.read(good[layout.tables + t * format.table_header_size ..][0..format.table_header_size]);
        if (th.name_id == scene.nameId("prop")) break;
        at += format.tableSpan(th.row_count, th.stride).?;
    }
    _ = ok;
    const bad_bool = try a.dupe(u8, good);
    bad_bool[at + format.align8(2 * 4)] = 7;
    const parsed = try scene.Scene.parse(bad_bool);
    try testing.expectError(error.CorruptData, parsed.components(game, .prop));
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
