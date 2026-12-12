//! The `GKSC` byte layout (docs/formats/scene.md): fixed-size records in flat arrays, little-endian, no names and no
//! pointers. `write` is what the asset bake (and tests) use to produce a blob; `Scene.parse` reads it.

const std = @import("std");
const gk_hash = @import("gk_hash");
const Allocator = std.mem.Allocator;

/// The first four bytes of every scene blob.
pub const magic = "GKSC".*;
/// The format version this GabKit reads and writes.
pub const version: u16 = 1;
/// Sizes in bytes of the header and of each fixed-size record.
pub const header_size = 40;
pub const object_size = 64;
pub const key_size = 16;
pub const origin_size = 8;
pub const table_header_size = 24;

/// `ObjectRecord.parent` of the root.
pub const no_parent: u32 = 0xFFFF_FFFF;
/// `ObjectRecord.flags` bits: the object's own `active` flag, and `.exported = true` in the source.
pub const flag_active: u32 = 1;
pub const flag_exported: u32 = 2;
/// Every flag bit this version defines. A reader refuses a record with any other bit set.
pub const flags_known: u32 = flag_active | flag_exported;

/// `n` rounded up to a multiple of 8.
pub fn align8(n: usize) usize {
    return (n + 7) & ~@as(usize, 7);
}

/// The decoded blob header (docs/formats/scene.md).
pub const Header = struct {
    version: u16,
    content_hash: u64,
    total_size: u32,
    object_count: u32,
    origin_count: u32,
    table_count: u32,
    structure_hash: u64,

    /// Decodes the header from the first `header_size` bytes of `b`.
    pub fn read(b: []const u8) Header {
        return .{
            .version = std.mem.readInt(u16, b[4..6], .little),
            .content_hash = std.mem.readInt(u64, b[8..16], .little),
            .total_size = std.mem.readInt(u32, b[16..20], .little),
            .object_count = std.mem.readInt(u32, b[20..24], .little),
            .origin_count = std.mem.readInt(u32, b[24..28], .little),
            .table_count = std.mem.readInt(u32, b[28..32], .little),
            .structure_hash = std.mem.readInt(u64, b[32..40], .little),
        };
    }
};

/// Where each section starts. Every section size is a multiple of 8, so each starts 8-aligned.
pub const Layout = struct {
    objects: usize,
    keys: usize,
    origins: usize,
    tables: usize,
    /// The first table's owner column.
    tables_data: usize,

    /// Null when the counts overflow the address space.
    pub fn compute(objects: u32, origins: u32, tables: u32) ?Layout {
        const o: u64 = objects;
        const keys = header_size + o * object_size;
        const orig = keys + o * key_size;
        const th = orig + @as(u64, origins) * origin_size;
        const data = th + @as(u64, tables) * table_header_size;
        if (data > std.math.maxInt(u32)) return null;
        return .{ .objects = header_size, .keys = @intCast(keys), .origins = @intCast(orig), .tables = @intCast(th), .tables_data = @intCast(data) };
    }
};

/// The bytes of one table's data: its owner column padded to 8, then its rows padded to 8. Null on overflow.
pub fn tableSpan(rows: u32, stride: u32) ?usize {
    const owners = align8(@as(usize, rows) * 4);
    const data = std.math.mul(usize, rows, stride) catch return null;
    return std.math.add(usize, owners, align8(data)) catch null;
}

/// One object as it is stored: `no_parent` or the parent's index, the end of its subtree, its key, local transform,
/// flags and the index of its origin.
pub const ObjectRecord = struct {
    parent: u32,
    subtree_end: u32,
    key: u64,
    position: [3]f32,
    rotation: [4]f32,
    scale: [3]f32,
    flags: u32,
    origin: u32,

    /// Decodes one record.
    pub fn read(b: *const [object_size]u8) ObjectRecord {
        var r: ObjectRecord = .{
            .parent = std.mem.readInt(u32, b[0..4], .little),
            .subtree_end = std.mem.readInt(u32, b[4..8], .little),
            .key = std.mem.readInt(u64, b[8..16], .little),
            .position = undefined,
            .rotation = undefined,
            .scale = undefined,
            .flags = std.mem.readInt(u32, b[56..60], .little),
            .origin = std.mem.readInt(u32, b[60..64], .little),
        };
        for (&r.position, 0..) |*f, i| f.* = readF32(b[16 + i * 4 ..][0..4]);
        for (&r.rotation, 0..) |*f, i| f.* = readF32(b[28 + i * 4 ..][0..4]);
        for (&r.scale, 0..) |*f, i| f.* = readF32(b[44 + i * 4 ..][0..4]);
        return r;
    }

    /// Encodes one record.
    pub fn write(r: ObjectRecord, b: *[object_size]u8) void {
        std.mem.writeInt(u32, b[0..4], r.parent, .little);
        std.mem.writeInt(u32, b[4..8], r.subtree_end, .little);
        std.mem.writeInt(u64, b[8..16], r.key, .little);
        for (r.position, 0..) |f, i| writeF32(b[16 + i * 4 ..][0..4], f);
        for (r.rotation, 0..) |f, i| writeF32(b[28 + i * 4 ..][0..4], f);
        for (r.scale, 0..) |f, i| writeF32(b[44 + i * 4 ..][0..4], f);
        std.mem.writeInt(u32, b[56..60], r.flags, .little);
        std.mem.writeInt(u32, b[60..64], r.origin, .little);
    }
};

/// One entry of the key column, sorted by key: an object's key and its index.
pub const KeyEntry = struct {
    key: u64,
    index: u32,

    /// Decodes one entry.
    pub fn read(b: *const [key_size]u8) KeyEntry {
        return .{ .key = std.mem.readInt(u64, b[0..8], .little), .index = std.mem.readInt(u32, b[8..12], .little) };
    }
};

/// The header of one component table: the component's `nameId`, its `schemaId`, how many rows it has and the size of
/// one row.
pub const TableHeader = struct {
    name_id: u64,
    schema_id: u64,
    row_count: u32,
    stride: u32,

    /// Decodes one table header.
    pub fn read(b: *const [table_header_size]u8) TableHeader {
        return .{
            .name_id = std.mem.readInt(u64, b[0..8], .little),
            .schema_id = std.mem.readInt(u64, b[8..16], .little),
            .row_count = std.mem.readInt(u32, b[16..20], .little),
            .stride = std.mem.readInt(u32, b[20..24], .little),
        };
    }
};

fn readF32(b: *const [4]u8) f32 {
    return @bitCast(std.mem.readInt(u32, b, .little));
}

fn writeF32(b: *[4]u8, f: f32) void {
    std.mem.writeInt(u32, b, @bitCast(f), .little);
}

/// XxHash3-64 (seed 0) over the blob after the hash field.
pub fn contentHash(bytes: []const u8) u64 {
    return gk_hash.XxHash3.hash(0, bytes[16..]);
}

/// One component table to write: `owners` ascending object indices, `rows` `owners.len * stride` encoded values.
pub const TableInput = struct {
    name_id: u64,
    schema_id: u64,
    stride: u32,
    owners: []const u32,
    rows: []const u8,
};

/// Builds a blob. `objects` are in pre-order with `parent` and `subtree_end` set; `origins` are the asset ids that
/// `ObjectRecord.origin` indexes. The key column and the content hash are computed here; tables are sorted by name id.
/// Writes only what `Scene.parse` accepts when the inputs follow its rules (asserted).
pub fn write(a: Allocator, objects: []const ObjectRecord, origins: []const u64, tables_in: []const TableInput, structure_hash: u64) Allocator.Error![]u8 {
    const layout = Layout.compute(@intCast(objects.len), @intCast(origins.len), @intCast(tables_in.len)).?;
    var total: usize = layout.tables_data;
    for (tables_in) |t| total += tableSpan(@intCast(t.owners.len), t.stride).?;
    const out = try a.alignedAlloc(u8, .@"16", total);
    @memset(out, 0);

    @memcpy(out[0..4], &magic);
    std.mem.writeInt(u16, out[4..6], version, .little);
    std.mem.writeInt(u32, out[16..20], @intCast(total), .little);
    std.mem.writeInt(u32, out[20..24], @intCast(objects.len), .little);
    std.mem.writeInt(u32, out[24..28], @intCast(origins.len), .little);
    std.mem.writeInt(u32, out[28..32], @intCast(tables_in.len), .little);
    std.mem.writeInt(u64, out[32..40], structure_hash, .little);

    for (objects, 0..) |o, i| o.write(out[layout.objects + i * object_size ..][0..object_size]);

    const keys = try a.alloc(KeyEntry, objects.len);
    defer a.free(keys);
    for (objects, keys, 0..) |o, *k, i| k.* = .{ .key = o.key, .index = @intCast(i) };
    std.mem.sort(KeyEntry, keys, {}, struct {
        fn less(_: void, x: KeyEntry, y: KeyEntry) bool {
            return x.key < y.key;
        }
    }.less);
    for (keys, 0..) |k, i| {
        std.debug.assert(i == 0 or keys[i - 1].key != k.key);
        const b = out[layout.keys + i * key_size ..][0..key_size];
        std.mem.writeInt(u64, b[0..8], k.key, .little);
        std.mem.writeInt(u32, b[8..12], k.index, .little);
    }
    for (origins, 0..) |id, i| std.mem.writeInt(u64, out[layout.origins + i * origin_size ..][0..8], id, .little);

    const order = try a.alloc(usize, tables_in.len);
    defer a.free(order);
    for (order, 0..) |*o, i| o.* = i;
    std.mem.sort(usize, order, tables_in, struct {
        fn less(t: []const TableInput, x: usize, y: usize) bool {
            return t[x].name_id < t[y].name_id;
        }
    }.less);
    var at: usize = layout.tables_data;
    for (order, 0..) |ti, i| {
        const t = tables_in[ti];
        std.debug.assert(t.rows.len == t.owners.len * t.stride);
        const b = out[layout.tables + i * table_header_size ..][0..table_header_size];
        std.mem.writeInt(u64, b[0..8], t.name_id, .little);
        std.mem.writeInt(u64, b[8..16], t.schema_id, .little);
        std.mem.writeInt(u32, b[16..20], @intCast(t.owners.len), .little);
        std.mem.writeInt(u32, b[20..24], t.stride, .little);
        for (t.owners, 0..) |owner, r| std.mem.writeInt(u32, out[at + r * 4 ..][0..4], owner, .little);
        @memcpy(out[at + align8(t.owners.len * 4) ..][0..t.rows.len], t.rows);
        at += tableSpan(@intCast(t.owners.len), t.stride).?;
    }
    std.debug.assert(at == total);
    std.mem.writeInt(u64, out[8..16], contentHash(out), .little);
    return out;
}
