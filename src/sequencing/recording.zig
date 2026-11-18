//! Recording v1: a self-describing binary chunk holding one columnar table (plus an optional second table that
//! `Window` fields index into). Layout in docs/formats/recording.md. Everything is little-endian and written field by
//! field, so no struct padding or host endianness ever reaches the bytes. A recording is chunks concatenated;
//! `orderChunks` puts them in canonical `sequence_no` order.

const std = @import("std");
const Allocator = std.mem.Allocator;
const gk_hash = @import("gk_hash");
const columnar = @import("columnar.zig");

pub const magic: [4]u8 = "GKRC".*;
pub const format_version: u16 = 1;

pub const Error = error{ CorruptData, VersionMismatch, SchemaMismatch, Unsupported, CapacityExceeded, OutOfMemory };

/// Parsed chunk header. `build` and `payload` borrow the input bytes.
pub const Header = struct {
    format_version: u16,
    schema_id: u64,
    schema_version: u32,
    sequence_no: u64,
    timestamp: i64,
    build: []const u8,
    payload: []const u8,
    /// Bytes this chunk occupies in the input, so chunks can be walked back to back.
    total_len: usize,
};

pub const Meta = struct {
    /// Canonical match-order key; chunks from different producers sort by it.
    sequence_no: u64 = 0,
    /// Host-provided unix ms.
    timestamp: i64 = 0,
    build: []const u8 = "",
};

const fixed_header_len = 4 + 2 + 2 + 8 + 4 + 8 + 8 + 2; // up to and including build_len

fn getInt(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

/// Validates framing and the payload checksum of the chunk at the start of `bytes`.
pub fn parseHeader(bytes: []const u8) Error!Header {
    if (bytes.len < fixed_header_len) return error.CorruptData;
    if (!std.mem.eql(u8, bytes[0..4], &magic)) return error.CorruptData;
    const fv = getInt(u16, bytes, 4);
    if (fv == 0) return error.CorruptData;
    if (fv > format_version) return error.VersionMismatch;
    if (getInt(u16, bytes, 6) != 0) return error.Unsupported;
    const build_len: usize = getInt(u16, bytes, 36);
    const payload_at = fixed_header_len + build_len + 8;
    if (bytes.len < payload_at) return error.CorruptData;
    const payload_len: usize = getInt(u32, bytes, fixed_header_len + build_len);
    if (bytes.len - payload_at < payload_len) return error.CorruptData;
    const payload = bytes[payload_at..][0..payload_len];
    if (getInt(u32, bytes, fixed_header_len + build_len + 4) != gk_hash.fnv32(payload)) return error.CorruptData;
    return .{
        .format_version = fv,
        .schema_id = getInt(u64, bytes, 8),
        .schema_version = getInt(u32, bytes, 16),
        .sequence_no = getInt(u64, bytes, 20),
        .timestamp = getInt(i64, bytes, 28),
        .build = bytes[fixed_header_len..][0..build_len],
        .payload = payload,
        .total_len = payload_at + payload_len,
    };
}

/// Walks concatenated chunks.
pub const ChunkIterator = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn next(it: *ChunkIterator) Error!?Header {
        if (it.pos >= it.bytes.len) return null;
        const h = try parseHeader(it.bytes[it.pos..]);
        it.pos += h.total_len;
        return h;
    }
};

/// Headers of every chunk in `buffers` (each may hold several chunks), stably sorted by `sequence_no`; equal keys
/// keep input order. Free with `gpa.free`.
pub fn orderChunks(gpa: Allocator, buffers: []const []const u8) Error![]Header {
    var list: std.ArrayList(Header) = .empty;
    errdefer list.deinit(gpa);
    for (buffers) |b| {
        var it: ChunkIterator = .{ .bytes = b };
        while (try it.next()) |h| try list.append(gpa, h);
    }
    std.mem.sort(Header, list.items, {}, struct {
        fn lt(_: void, a: Header, b: Header) bool {
            return a.sequence_no < b.sequence_no;
        }
    }.lt);
    return list.toOwnedSlice(gpa);
}

pub const Migration = struct {
    /// Upgrades a payload written at `from` to `from + 1`.
    from: u32,
    run: *const fn (gpa: Allocator, payload: []const u8) anyerror![]u8,
};

pub const Options = struct {
    /// Optional second table; `Window` fields of the main rows index into it.
    aux: type = void,
    /// Current schema version of the row type(s). Bump it, and add a migration, when the shape changes.
    version: u32 = 1,
    migrations: []const Migration = &.{},
};

// ---- element encoding ------------------------------------------------------------------------------------------

fn encSize(comptime T: type) usize {
    return switch (@typeInfo(T)) {
        .bool => 1,
        .int => |i| blk: {
            if (T == usize or T == isize) @compileError("recording: usize/isize are platform dependent");
            if (i.bits % 8 != 0) @compileError("recording: integer widths must be whole bytes, got " ++ @typeName(T));
            break :blk i.bits / 8;
        },
        .float => @sizeOf(T),
        .@"enum" => |e| encSize(e.tag_type),
        .array => |a| a.len * encSize(a.child),
        .@"struct" => |s| blk: {
            var n: usize = 0;
            for (s.field_types) |F| n += encSize(F);
            break :blk n;
        },
        else => @compileError("recording: unsupported element type " ++ @typeName(T)),
    };
}

fn writeVal(comptime T: type, dst: []u8, v: T) void {
    switch (@typeInfo(T)) {
        .bool => dst[0] = @intFromBool(v),
        .int => std.mem.writeInt(@Int(.unsigned, @typeInfo(T).int.bits), dst[0..comptime encSize(T)], @bitCast(v), .little),
        .float => std.mem.writeInt(@Int(.unsigned, @typeInfo(T).float.bits), dst[0..comptime encSize(T)], @bitCast(v), .little),
        .@"enum" => |e| writeVal(e.tag_type, dst, @backingInt(v)),
        .array => |a| {
            const n = comptime encSize(a.child);
            for (v, 0..) |x, i| writeVal(a.child, dst[i * n ..][0..n], x);
        },
        .@"struct" => |s| {
            comptime var off: usize = 0;
            inline for (s.field_names, s.field_types) |name, F| {
                const n = comptime encSize(F);
                writeVal(F, dst[off..][0..n], @field(v, name));
                off += n;
            }
        },
        else => unreachable,
    }
}

fn readVal(comptime T: type, src: []const u8) Error!T {
    switch (@typeInfo(T)) {
        .bool => return switch (src[0]) {
            0 => false,
            1 => true,
            else => error.CorruptData,
        },
        .int => return @bitCast(std.mem.readInt(@Int(.unsigned, @typeInfo(T).int.bits), src[0..comptime encSize(T)], .little)),
        .float => return @bitCast(std.mem.readInt(@Int(.unsigned, @typeInfo(T).float.bits), src[0..comptime encSize(T)], .little)),
        .@"enum" => |e| {
            const raw = try readVal(e.tag_type, src);
            return std.enums.fromInt(T, raw) orelse error.CorruptData;
        },
        .array => |a| {
            var out: T = undefined;
            const n = comptime encSize(a.child);
            for (&out, 0..) |*x, i| x.* = try readVal(a.child, src[i * n ..][0..n]);
            return out;
        },
        .@"struct" => |s| {
            var out: T = undefined;
            comptime var off: usize = 0;
            inline for (s.field_names, s.field_types) |name, F| {
                const n = comptime encSize(F);
                @field(out, name) = try readVal(F, src[off..][0..n]);
                off += n;
            }
            return out;
        },
        else => unreachable,
    }
}

fn appendInt(gpa: Allocator, out: *std.ArrayList(u8), comptime T: type, v: T) Allocator.Error!void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, v, .little);
    try out.appendSlice(gpa, &buf);
}

/// Table section: `u32 row_count, u16 column_count, (u32 byte_len, bytes)*` with one column per field.
fn encodeTable(comptime T: type, gpa: Allocator, out: *std.ArrayList(u8), t: *const columnar.Columns(T)) Error!void {
    const names = @typeInfo(T).@"struct".field_names;
    try appendInt(gpa, out, u32, t.len());
    try appendInt(gpa, out, u16, names.len);
    inline for (names) |name| {
        const F = @FieldType(T, name);
        const sz = comptime encSize(F);
        const total = @as(u64, t.len()) * sz;
        if (total > std.math.maxInt(u32)) return error.CapacityExceeded;
        try appendInt(gpa, out, u32, @intCast(total));
        const dst = try out.addManyAsSlice(gpa, @intCast(total));
        for (t.list.items(@field(columnar.Columns(T).Field, name)), 0..) |v, i| writeVal(F, dst[i * sz ..][0..sz], v);
    }
}

const Cursor = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn take(c: *Cursor, n: usize) Error![]const u8 {
        if (c.bytes.len - c.pos < n) return error.CorruptData;
        defer c.pos += n;
        return c.bytes[c.pos..][0..n];
    }
    fn int(c: *Cursor, comptime T: type) Error!T {
        return std.mem.readInt(T, (try c.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }
};

fn decodeTable(comptime T: type, gpa: Allocator, c: *Cursor) Error!columnar.Columns(T) {
    const names = @typeInfo(T).@"struct".field_names;
    const rows = try c.int(u32);
    if (try c.int(u16) != names.len) return error.CorruptData;
    var t: columnar.Columns(T) = .{};
    errdefer t.deinit(gpa);
    // Column lengths are validated against the remaining bytes before anything is allocated.
    var cols: [names.len][]const u8 = undefined;
    inline for (names, 0..) |name, i| {
        const sz = comptime encSize(@FieldType(T, name));
        const len = try c.int(u32);
        if (@as(u64, rows) * sz != len) return error.CorruptData;
        cols[i] = try c.take(len);
    }
    try t.list.ensureTotalCapacity(gpa, rows);
    t.list.len = rows;
    inline for (names, 0..) |name, i| {
        const F = @FieldType(T, name);
        const sz = comptime encSize(F);
        const dst = t.list.items(@field(columnar.Columns(T).Field, name));
        for (dst, 0..) |*v, r| v.* = try readVal(F, cols[i][r * sz ..][0..sz]);
    }
    return t;
}

pub fn Recording(comptime Row: type, comptime opts: Options) type {
    const has_aux = opts.aux != void;
    return struct {
        pub const Rows = columnar.Columns(Row);
        pub const AuxRows = if (has_aux) columnar.Columns(opts.aux) else void;
        pub const version = opts.version;
        /// Column signatures of the row type (and aux type) in declaration order.
        pub const schema_signature = gk_hash.signature(Row) ++ (if (has_aux) "|" ++ gk_hash.signature(opts.aux) else "");
        pub const schema_id = gk_hash.schemaId(schema_signature);

        pub const AuxArg = if (has_aux) *const columnar.Columns(opts.aux) else void;

        comptime {
            for (opts.migrations, 0..) |m, i| {
                if (m.from == 0 or m.from >= opts.version) @compileError("recording migration outside 1..version-1");
                for (opts.migrations[0..i]) |p| if (p.from == m.from) @compileError("duplicate recording migration");
            }
            _ = encSize(Row);
            if (has_aux) _ = encSize(opts.aux);
        }

        /// One chunk at the current schema version. `aux` is `{}` when the recording has no aux table.
        pub fn encode(gpa: Allocator, meta: Meta, rows: *const Rows, aux: AuxArg) Error![]u8 {
            if (meta.build.len > std.math.maxInt(u16)) return error.CapacityExceeded;
            var payload: std.ArrayList(u8) = .empty;
            defer payload.deinit(gpa);
            try encodeTable(Row, gpa, &payload, rows);
            if (has_aux) try encodeTable(opts.aux, gpa, &payload, aux);
            if (payload.items.len > std.math.maxInt(u32)) return error.CapacityExceeded;

            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(gpa);
            try out.appendSlice(gpa, &magic);
            try appendInt(gpa, &out, u16, format_version);
            try appendInt(gpa, &out, u16, 0);
            try appendInt(gpa, &out, u64, schema_id);
            try appendInt(gpa, &out, u32, opts.version);
            try appendInt(gpa, &out, u64, meta.sequence_no);
            try appendInt(gpa, &out, i64, meta.timestamp);
            try appendInt(gpa, &out, u16, @intCast(meta.build.len));
            try out.appendSlice(gpa, meta.build);
            try appendInt(gpa, &out, u32, @intCast(payload.items.len));
            try appendInt(gpa, &out, u32, gk_hash.fnv32(payload.items));
            try out.appendSlice(gpa, payload.items);
            return out.toOwnedSlice(gpa);
        }

        pub const Decoded = struct {
            /// Borrows the input bytes (`build`, `payload`).
            header: Header,
            rows: Rows,
            aux: AuxRows,

            pub fn deinit(d: *Decoded, gpa: Allocator) void {
                d.rows.deinit(gpa);
                if (has_aux) d.aux.deinit(gpa);
                d.* = undefined;
            }
        };

        /// Decodes the single chunk at the start of `bytes`.
        pub fn decode(gpa: Allocator, bytes: []const u8) Error!Decoded {
            return decodeHeader(gpa, try parseHeader(bytes));
        }

        /// Decodes a chunk whose header was already parsed (e.g. from `orderChunks`). A chunk older than the
        /// current schema runs through the migration chain first; a newer one is `VersionMismatch`; one at the
        /// current version whose schema id differs is `SchemaMismatch`.
        pub fn decodeHeader(gpa: Allocator, h: Header) Error!Decoded {
            if (h.schema_version == 0 or h.schema_version > opts.version) return error.VersionMismatch;
            var owned: ?[]u8 = null;
            defer if (owned) |o| gpa.free(o);
            var payload = h.payload;
            if (h.schema_version == opts.version) {
                if (h.schema_id != schema_id) return error.SchemaMismatch;
            } else {
                var v = h.schema_version;
                while (v < opts.version) : (v += 1) {
                    const m = for (opts.migrations) |m| {
                        if (m.from == v) break m;
                    } else return error.VersionMismatch;
                    const next = m.run(gpa, payload) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.CorruptData;
                    if (owned) |o| gpa.free(o);
                    owned = next;
                    payload = next;
                }
            }

            var c: Cursor = .{ .bytes = payload };
            var rows = try decodeTable(Row, gpa, &c);
            errdefer rows.deinit(gpa);
            var aux: AuxRows = if (has_aux) try decodeTable(opts.aux, gpa, &c) else {};
            errdefer if (has_aux) aux.deinit(gpa);
            if (c.pos != payload.len) return error.CorruptData;
            return .{ .header = h, .rows = rows, .aux = aux };
        }
    };
}

// ---- tests -------------------------------------------------------------------------------------------------------

const testing = std.testing;
const Kind = enum(u8) { hit, heal, die };
const Ev = struct {
    tick: u32,
    actor: u16,
    kind: Kind,
    amount: i32,
    crit: bool,
    pos: [2]f32,
    targets: columnar.Window = .{},
};
const Target = struct { id: u32, share: f32 };
const Rec = Recording(Ev, .{ .aux = Target });

fn sampleTables(gpa: Allocator) !struct { rows: Rec.Rows, aux: Rec.AuxRows } {
    var rows: Rec.Rows = .{};
    errdefer rows.deinit(gpa);
    var aux: Rec.AuxRows = .{};
    errdefer aux.deinit(gpa);
    const w1 = try aux.appendSlice(gpa, &.{ .{ .id = 7, .share = 0.5 }, .{ .id = 9, .share = 0.25 } });
    const w2 = try aux.appendSlice(gpa, &.{.{ .id = 3, .share = 1 }});
    _ = try rows.append(gpa, .{ .tick = 10, .actor = 1, .kind = .hit, .amount = -40, .crit = true, .pos = .{ 1.5, -2 }, .targets = w1 });
    _ = try rows.append(gpa, .{ .tick = 12, .actor = 2, .kind = .die, .amount = 0, .crit = false, .pos = .{ 0, 0 }, .targets = w2 });
    return .{ .rows = rows, .aux = aux };
}

test "round trip with windows into the aux table" {
    const gpa = testing.allocator;
    var t = try sampleTables(gpa);
    defer t.rows.deinit(gpa);
    defer t.aux.deinit(gpa);

    const bytes = try Rec.encode(gpa, .{ .sequence_no = 5, .timestamp = 1234, .build = "b9" }, &t.rows, &t.aux);
    defer gpa.free(bytes);
    try testing.expectEqualSlices(u8, "GKRC", bytes[0..4]);

    var d = try Rec.decode(gpa, bytes);
    defer d.deinit(gpa);
    try testing.expectEqual(@as(u64, 5), d.header.sequence_no);
    try testing.expectEqualStrings("b9", d.header.build);
    try testing.expectEqual(@as(u32, 2), d.rows.len());
    try testing.expectEqual(Kind.die, d.rows.get(1).kind);
    try testing.expectEqual(@as(i32, -40), d.rows.get(0).amount);
    try testing.expectEqual(@as(f32, -2), d.rows.get(0).pos[1]);
    const w = d.rows.get(0).targets;
    try testing.expectEqualSlices(u32, &.{ 7, 9 }, d.aux.windowOf(.id, w));
    try testing.expectEqualSlices(f32, &.{ 0.5, 0.25 }, d.aux.windowOf(.share, w));
}

test "byte layout is fixed" {
    const gpa = testing.allocator;
    const Tiny = Recording(struct { a: u16, b: bool }, .{});
    var rows: Tiny.Rows = .{};
    defer rows.deinit(gpa);
    _ = try rows.append(gpa, .{ .a = 0x0102, .b = true });
    const bytes = try Tiny.encode(gpa, .{ .sequence_no = 1, .timestamp = -1, .build = "x" }, &rows, {});
    defer gpa.free(bytes);
    const payload = [_]u8{ 1, 0, 0, 0, 2, 0, 2, 0, 0, 0, 2, 1, 1, 0, 0, 0, 1 };
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(gpa);
    try want.appendSlice(gpa, "GKRC");
    try want.appendSlice(gpa, &.{ 1, 0, 0, 0 });
    var id: [8]u8 = undefined;
    std.mem.writeInt(u64, &id, Tiny.schema_id, .little);
    try want.appendSlice(gpa, &id);
    try want.appendSlice(gpa, &.{ 1, 0, 0, 0 }); // schema_version
    try want.appendSlice(gpa, &.{ 1, 0, 0, 0, 0, 0, 0, 0 }); // sequence_no
    try want.appendSlice(gpa, &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }); // timestamp
    try want.appendSlice(gpa, &.{ 1, 0, 'x' });
    var tail: [8]u8 = undefined;
    std.mem.writeInt(u32, tail[0..4], payload.len, .little);
    std.mem.writeInt(u32, tail[4..8], gk_hash.fnv32(&payload), .little);
    try want.appendSlice(gpa, &tail);
    try want.appendSlice(gpa, &payload);
    try testing.expectEqualSlices(u8, want.items, bytes);
}

test "corruption is rejected, never reinterpreted" {
    const gpa = testing.allocator;
    var t = try sampleTables(gpa);
    defer t.rows.deinit(gpa);
    defer t.aux.deinit(gpa);
    const bytes = try Rec.encode(gpa, .{}, &t.rows, &t.aux);
    defer gpa.free(bytes);

    // truncated at every length
    for (0..bytes.len) |n| try testing.expect(std.meta.isError(Rec.decode(gpa, bytes[0..n])));
    // any flipped payload byte trips the checksum
    const copy = try gpa.dupe(u8, bytes);
    defer gpa.free(copy);
    copy[copy.len - 3] ^= 0xff;
    try testing.expectError(error.CorruptData, Rec.decode(gpa, copy));
    // bad magic, unknown format version, unsupported flags
    copy[copy.len - 3] ^= 0xff;
    copy[0] = 'X';
    try testing.expectError(error.CorruptData, Rec.decode(gpa, copy));
    copy[0] = 'G';
    copy[4] = 2;
    try testing.expectError(error.VersionMismatch, Rec.decode(gpa, copy));
    copy[4] = 1;
    copy[6] = 1;
    try testing.expectError(error.Unsupported, Rec.decode(gpa, copy));
}

test "schema mismatch at the same version, newer version" {
    const gpa = testing.allocator;
    const Other = Recording(struct { tick: u32, actor: u32 }, .{});
    var rows: Other.Rows = .{};
    defer rows.deinit(gpa);
    _ = try rows.append(gpa, .{ .tick = 1, .actor = 2 });
    const bytes = try Other.encode(gpa, .{}, &rows, {});
    defer gpa.free(bytes);
    const Same = Recording(struct { tick: u32, actor: u16 }, .{});
    try testing.expectError(error.SchemaMismatch, Same.decode(gpa, bytes));
    // A chunk from a newer build
    const Older = Recording(struct { tick: u32, actor: u32 }, .{ .version = 3 });
    var r2: Older.Rows = .{};
    defer r2.deinit(gpa);
    const newer = try Older.encode(gpa, .{}, &r2, {});
    defer gpa.free(newer);
    try testing.expectError(error.VersionMismatch, Other.decode(gpa, newer));
}

// v1 rows had `actor: u32`; v2 narrows it to u16 and adds `team`. The migration rewrites the v1 payload.
const MigRow = struct { tick: u32, actor: u16, team: u8 };
fn migrateV1(gpa: Allocator, payload: []const u8) anyerror![]u8 {
    var c: Cursor = .{ .bytes = payload };
    const rows = try c.int(u32);
    if (try c.int(u16) != 2) return error.CorruptData;
    _ = try c.int(u32);
    const ticks = try c.take(rows * 4);
    _ = try c.int(u32);
    const actors = try c.take(rows * 4);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try appendInt(gpa, &out, u32, rows);
    try appendInt(gpa, &out, u16, 3);
    try appendInt(gpa, &out, u32, rows * 4);
    try out.appendSlice(gpa, ticks);
    try appendInt(gpa, &out, u32, rows * 2);
    for (0..rows) |i| try appendInt(gpa, &out, u16, @intCast(std.mem.readInt(u32, actors[i * 4 ..][0..4], .little)));
    try appendInt(gpa, &out, u32, rows);
    for (0..rows) |_| try out.append(gpa, 7); // default team
    return out.toOwnedSlice(gpa);
}

test "older schema versions migrate on read" {
    const gpa = testing.allocator;
    const V1 = Recording(struct { tick: u32, actor: u32 }, .{ .version = 1 });
    const V2 = Recording(MigRow, .{ .version = 2, .migrations = &.{.{ .from = 1, .run = migrateV1 }} });
    var rows: V1.Rows = .{};
    defer rows.deinit(gpa);
    _ = try rows.append(gpa, .{ .tick = 4, .actor = 300 });
    _ = try rows.append(gpa, .{ .tick = 8, .actor = 5 });
    const old = try V1.encode(gpa, .{ .sequence_no = 2 }, &rows, {});
    defer gpa.free(old);

    var d = try V2.decode(gpa, old);
    defer d.deinit(gpa);
    try testing.expectEqual(MigRow{ .tick = 8, .actor = 5, .team = 7 }, d.rows.get(1));
    try testing.expectEqual(@as(u16, 300), d.rows.get(0).actor);

    // no migration chain registered
    const NoChain = Recording(MigRow, .{ .version = 2 });
    try testing.expectError(error.VersionMismatch, NoChain.decode(gpa, old));
}

test "chunks order by sequence_no across buffers" {
    const gpa = testing.allocator;
    const Tiny = Recording(struct { a: u8 }, .{});
    var rows: Tiny.Rows = .{};
    defer rows.deinit(gpa);
    _ = try rows.append(gpa, .{ .a = 1 });
    const c3 = try Tiny.encode(gpa, .{ .sequence_no = 3 }, &rows, {});
    defer gpa.free(c3);
    const c1 = try Tiny.encode(gpa, .{ .sequence_no = 1 }, &rows, {});
    defer gpa.free(c1);
    const c2a = try Tiny.encode(gpa, .{ .sequence_no = 2, .build = "first" }, &rows, {});
    defer gpa.free(c2a);
    const c2b = try Tiny.encode(gpa, .{ .sequence_no = 2, .build = "second" }, &rows, {});
    defer gpa.free(c2b);

    const joined = try std.mem.concat(gpa, u8, &.{ c3, c1 });
    defer gpa.free(joined);
    const ordered = try orderChunks(gpa, &.{ joined, c2a, c2b });
    defer gpa.free(ordered);
    try testing.expectEqual(@as(usize, 4), ordered.len);
    try testing.expectEqual(@as(u64, 1), ordered[0].sequence_no);
    try testing.expectEqualStrings("first", ordered[1].build);
    try testing.expectEqualStrings("second", ordered[2].build);
    try testing.expectEqual(@as(u64, 3), ordered[3].sequence_no);
    var d = try Tiny.decodeHeader(gpa, ordered[3]);
    defer d.deinit(gpa);
    try testing.expectEqual(@as(u8, 1), d.rows.get(0).a);
}
