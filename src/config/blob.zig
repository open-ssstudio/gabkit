//! GabKit config blob v2: byte-level constants and header/descriptor parsing. Layout is documented in
//! `docs/formats/config-blob.md`; this file and that document change together.

const std = @import("std");
const hash = @import("gk_hash");

pub const magic = "GKCB".*;
pub const format_version: u16 = 2;
pub const header_size = 48;
pub const table_desc_size = 32;
/// Required base alignment of the blob bytes so column slices can point straight into them.
pub const base_align = 8;

/// Offset of the first byte covered by the content hash (everything after magic, version and the hash itself).
pub const hash_start = 16;

pub const PlanKind = enum(u32) {
    none = 0,
    /// key == base + row
    sequential = 1,
    /// `u32` row ids sorted by key
    sorted = 2,
    /// `Block`s of consecutive keys, sorted by first key
    ranges = 3,
    _,
};

pub const Block = extern struct {
    first_key: i64,
    first_row: u32,
    count: u32,
};

pub const Header = struct {
    content_hash: u64,
    schema_id: u64,
    total_size: u32,
    table_count: u32,
    tables_off: u32,
    pool_off: u32,
    pool_len: u32,
    lists_off: u32,
};

pub const TableDesc = struct {
    row_count: u32,
    col_count: u32,
    cols_off: u32,
    plan_kind: PlanKind,
    plan_off: u32,
    plan_len: u32,
    plan_base: i64,
};

pub const HeaderError = error{ CorruptData, VersionMismatch };

pub fn alignUp(x: usize, a: usize) usize {
    return (x + a - 1) / a * a;
}

pub fn rd32(bytes: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, bytes[off..][0..4], .little);
}

pub fn rd64(bytes: []const u8, off: usize) u64 {
    return std.mem.readInt(u64, bytes[off..][0..8], .little);
}

pub fn wr32(bytes: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, bytes[off..][0..4], v, .little);
}

pub fn wr64(bytes: []u8, off: usize, v: u64) void {
    std.mem.writeInt(u64, bytes[off..][0..8], v, .little);
}

/// Content version: XxHash3-64 (seed 0) over `bytes[16..]`.
pub fn contentHash(bytes: []const u8) u64 {
    return hash.XxHash3.hash(0, bytes[hash_start..]);
}

/// Parses and range-checks the fixed header. Does not check the schema id or the content hash.
pub fn parseHeader(bytes: []const u8) HeaderError!Header {
    if (bytes.len < header_size) return error.CorruptData;
    if (!std.mem.eql(u8, bytes[0..4], &magic)) return error.CorruptData;
    if (std.mem.readInt(u16, bytes[4..6], .little) != format_version) return error.VersionMismatch;
    if (std.mem.readInt(u16, bytes[6..8], .little) != header_size) return error.CorruptData;
    const h: Header = .{
        .content_hash = rd64(bytes, 8),
        .schema_id = rd64(bytes, 16),
        .total_size = rd32(bytes, 24),
        .table_count = rd32(bytes, 28),
        .tables_off = rd32(bytes, 32),
        .pool_off = rd32(bytes, 36),
        .pool_len = rd32(bytes, 40),
        .lists_off = rd32(bytes, 44),
    };
    if (h.total_size != bytes.len) return error.CorruptData;
    if (h.tables_off % 8 != 0) return error.CorruptData;
    const tables_end = @as(u64, h.tables_off) + @as(u64, h.table_count) * table_desc_size;
    if (h.tables_off < header_size or tables_end > bytes.len) return error.CorruptData;
    if (@as(u64, h.pool_off) + h.pool_len > bytes.len) return error.CorruptData;
    if (h.lists_off != 0 and (h.lists_off < tables_end or h.lists_off > h.pool_off)) return error.CorruptData;
    return h;
}

pub fn readDesc(bytes: []const u8, tables_off: u32, index: usize) TableDesc {
    const o = tables_off + index * table_desc_size;
    return .{
        .row_count = rd32(bytes, o),
        .col_count = rd32(bytes, o + 4),
        .cols_off = rd32(bytes, o + 8),
        .plan_kind = @fromBackingInt(@intCast(rd32(bytes, o + 12))),
        .plan_off = rd32(bytes, o + 16),
        .plan_len = rd32(bytes, o + 20),
        .plan_base = @bitCast(rd64(bytes, o + 24)),
    };
}

pub fn writeDesc(bytes: []u8, tables_off: u32, index: usize, d: TableDesc) void {
    const o = tables_off + index * table_desc_size;
    wr32(bytes, o, d.row_count);
    wr32(bytes, o + 4, d.col_count);
    wr32(bytes, o + 8, d.cols_off);
    wr32(bytes, o + 12, @backingInt(d.plan_kind));
    wr32(bytes, o + 16, d.plan_off);
    wr32(bytes, o + 20, d.plan_len);
    wr64(bytes, o + 24, @bitCast(d.plan_base));
}

/// Cheap identity of a blob without knowing its schema: used by the registry and LiveApply.
pub const Info = struct { schema_id: u64, content_hash: u64 };

pub fn peek(bytes: []const u8) HeaderError!Info {
    const h = try parseHeader(bytes);
    return .{ .schema_id = h.schema_id, .content_hash = h.content_hash };
}
