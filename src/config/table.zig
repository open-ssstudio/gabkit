//! `Table(Schema, opts)`: typed zero-copy reader over a blob. Columns are slices straight into the bytes, so the
//! bytes must outlive every view and must not move; a registry reload invalidates views (same rule as `str`).
//!
//! `load` validates everything a reader could trip over (alignment, offsets, bool and enum values, string and
//! child ranges, index plan) so accessors never touch bytes outside the blob and never read an invalid enum or
//! bool. It cannot check cross-table references (the target blob is not at hand): `RowRef.index()` ids are
//! resolved at bake time and a caller indexing another table checks them against that table's `len`.

const std = @import("std");
const foundation = @import("gk_foundation");
const blob = @import("blob.zig");
const schema = @import("schema.zig");

const ErrorDetail = foundation.ErrorDetail;
pub const StrRef = schema.StrRef;

pub const LoadError = error{ CorruptData, SchemaMismatch, VersionMismatch, InvalidArgument };

pub const TableOptions = struct {
    /// Recompute the XxHash3 content hash on load and reject a mismatch.
    verify_hash: bool = true,
};

fn fail(d: ?*ErrorDetail, err: LoadError, comptime fmt: []const u8, args: anytype) LoadError {
    if (d) |x| x.set(fmt, args);
    return err;
}

fn columnOffset(bytes: []const u8, desc: blob.TableDesc, ci: usize) u32 {
    return blob.rd32(bytes, desc.cols_off + 4 * ci);
}

/// The key column of an integer-keyed table (bounds already validated by the column loop).
fn keyColumn(comptime S: type, bytes: []const u8, desc: blob.TableDesc, key_idx: usize) [*]const @FieldType(S, schema.keyField(S).?) {
    return @ptrCast(@alignCast(bytes.ptr + columnOffset(bytes, desc, key_idx)));
}

fn sliceAt(comptime T: type, bytes: []const u8, off: usize, count: usize) []const T {
    const ptr: [*]const T = @ptrCast(@alignCast(bytes.ptr + off));
    return ptr[0..count];
}

fn validateScalars(comptime T: type, bytes: []const u8, off: usize, count: usize, pool_len: u32) bool {
    switch (comptime schema.kindOf(T)) {
        .bool => for (bytes[off..][0..count]) |b| {
            if (b > 1) return false;
        },
        .@"enum" => {
            const e = @typeInfo(T).@"enum";
            if (e.mode == .exhaustive) {
                for (sliceAt(e.tag_type, bytes, off, count)) |v| {
                    if (std.enums.fromInt(T, v) == null) return false;
                }
            }
        },
        .str => for (sliceAt(StrRef, bytes, off, count)) |ref| {
            if (@as(u64, ref.off) + ref.len > pool_len) return false;
        },
        else => {},
    }
    return true;
}

const ListBounds = struct {
    cursor: u64,
    end: u64,
};

fn validateTable(
    comptime S: type,
    comptime base: usize,
    bytes: []const u8,
    hdr: blob.Header,
    lists: *ListBounds,
    d: ?*ErrorDetail,
) LoadError!void {
    const info = @typeInfo(S).@"struct";
    const name = comptime schema.tableName(S);
    const desc = blob.readDesc(bytes, hdr.tables_off, base);
    if (desc.col_count != info.field_names.len)
        return fail(d, error.SchemaMismatch, "{s}: {d} columns in blob, schema has {d}", .{ name, desc.col_count, info.field_names.len });
    const column_limit = if (hdr.lists_off == 0) bytes.len else hdr.lists_off;
    if (desc.cols_off % 4 != 0 or @as(u64, desc.cols_off) + 4 * @as(u64, desc.col_count) > column_limit)
        return fail(d, error.CorruptData, "{s}: column offset table out of range", .{name});
    const rows: u64 = desc.row_count;

    inline for (info.field_names, info.field_types, 0..) |fname, T, ci| {
        const off = columnOffset(bytes, desc, ci);
        const P = schema.Payload(T);
        const size = schema.cellSize(T);
        if (off % schema.cellAlign(T) != 0)
            return fail(d, error.CorruptData, "{s}.{s}: misaligned column", .{ name, fname });
        if (@as(u64, off) + rows * size > column_limit)
            return fail(d, error.CorruptData, "{s}.{s}: column out of range", .{ name, fname });
        const child_base = base + comptime schema.childOffset(S, ci);
        const child_rows = if (comptime schema.childSchema(T) != null)
            blob.readDesc(bytes, hdr.tables_off, child_base).row_count
        else
            0;
        switch (comptime schema.kindOf(T)) {
            .child => for (sliceAt(T, bytes, off, desc.row_count), 0..) |c, r| {
                if (@as(u64, c.start) + c.len > child_rows)
                    return fail(d, error.CorruptData, "{s}.{s} row {d}: child range outside table", .{ name, fname, r });
            },
            .optional => {
                for (0..desc.row_count) |r| {
                    const at = off + r * size;
                    switch (bytes[at + @sizeOf(P)]) {
                        0 => {},
                        1 => {
                            const valid = if (comptime schema.childSchema(T) != null)
                                blob.rd32(bytes, at) < child_rows
                            else
                                validateScalars(P, bytes, at, 1, hdr.pool_len);
                            if (!valid)
                                return fail(d, error.CorruptData, "{s}.{s} row {d}: invalid optional payload", .{ name, fname, r });
                        },
                        else => return fail(d, error.CorruptData, "{s}.{s} row {d}: invalid presence byte", .{ name, fname, r }),
                    }
                }
            },
            .list => {
                const E = @typeInfo(T).pointer.child;
                var next = std.mem.alignForward(u64, lists.cursor, blob.base_align);
                for (sliceAt(P, bytes, off, desc.row_count), 0..) |list, r| {
                    if (list.len == 0) {
                        if (list.off != 0)
                            return fail(d, error.CorruptData, "{s}.{s} row {d}: invalid empty list", .{ name, fname, r });
                        continue;
                    }
                    const end = @as(u64, list.off) + @as(u64, list.len) * @sizeOf(E);
                    if (hdr.lists_off == 0 or list.off != next or end > lists.end)
                        return fail(d, error.CorruptData, "{s}.{s} row {d}: invalid list range", .{ name, fname, r });
                    next = end;
                    lists.cursor = end;
                    if (!validateScalars(E, bytes, list.off, list.len, hdr.pool_len))
                        return fail(d, error.CorruptData, "{s}.{s} row {d}: invalid list element", .{ name, fname, r });
                }
            },
            else => if (!validateScalars(T, bytes, off, desc.row_count, hdr.pool_len))
                return fail(d, error.CorruptData, "{s}.{s}: invalid scalar column value", .{ name, fname }),
        }
    }
    // Payloads are stored in descriptor order, so finish the parent before visiting its children.
    inline for (info.field_types, 0..) |T, ci| {
        if (comptime schema.childSchema(T)) |Child|
            try validateTable(Child, base + comptime schema.childOffset(S, ci), bytes, hdr, lists, d);
    }

    // Index plan.
    const key_idx = comptime schema.keyIndex(S);
    if (key_idx == null) {
        if (desc.plan_kind != .none) return fail(d, error.CorruptData, "{s}: index plan without key", .{name});
        return;
    }
    const plan_bytes: u64 = switch (desc.plan_kind) {
        .none, .sequential => 0,
        .sorted => @as(u64, desc.plan_len) * 4,
        .ranges => @as(u64, desc.plan_len) * @sizeOf(blob.Block),
        _ => return fail(d, error.CorruptData, "{s}: unknown index plan {d}", .{ name, @backingInt(desc.plan_kind) }),
    };
    const plan_limit = if (hdr.lists_off == 0) bytes.len else hdr.pool_off;
    if (@as(u64, desc.plan_off) + plan_bytes > plan_limit or desc.plan_off % 8 != 0)
        return fail(d, error.CorruptData, "{s}: index plan out of range", .{name});
    const key_is_str = comptime schema.kindOf(@FieldType(S, schema.keyField(S).?)) == .str;
    switch (desc.plan_kind) {
        .none => if (desc.row_count != 0) return fail(d, error.CorruptData, "{s}: missing index plan", .{name}),
        .sequential => {
            if (key_is_str) return fail(d, error.CorruptData, "{s}: sequential plan on string key", .{name});
            // Every key must equal plan_base + row; this also bounds plan_base to the key type's range.
            const kc = keyColumn(S, bytes, desc, key_idx.?);
            for (kc[0..desc.row_count], 0..) |k, r| {
                if (@as(i128, k) != @as(i128, desc.plan_base) + @as(i128, r))
                    return fail(d, error.CorruptData, "{s} row {d}: key breaks the sequential plan", .{ name, r });
            }
        },
        .sorted => {
            if (desc.plan_len != desc.row_count) return fail(d, error.CorruptData, "{s}: sorted plan size", .{name});
            const perm: [*]const u32 = @ptrCast(@alignCast(bytes.ptr + desc.plan_off));
            for (perm[0..desc.plan_len]) |r| {
                if (r >= desc.row_count) return fail(d, error.CorruptData, "{s}: sorted plan row out of range", .{name});
            }
            // Strictly ascending keys (so also a permutation): what the binary search in `find` relies on.
            const kc = bytes.ptr + columnOffset(bytes, desc, key_idx.?);
            var i: usize = 1;
            while (i < desc.plan_len) : (i += 1) {
                const ord = if (key_is_str) blk: {
                    const col: [*]const StrRef = @ptrCast(@alignCast(kc));
                    const pool = bytes[hdr.pool_off..][0..hdr.pool_len];
                    const x = col[perm[i - 1]];
                    const y = col[perm[i]];
                    break :blk std.ascii.orderIgnoreCase(pool[x.off..][0..x.len], pool[y.off..][0..y.len]);
                } else blk: {
                    const col: [*]const @FieldType(S, schema.keyField(S).?) = @ptrCast(@alignCast(kc));
                    break :blk std.math.order(col[perm[i - 1]], col[perm[i]]);
                };
                if (ord != .lt) return fail(d, error.CorruptData, "{s}: sorted plan is not strictly ascending", .{name});
            }
        },
        .ranges => {
            if (key_is_str) return fail(d, error.CorruptData, "{s}: ranges plan on string key", .{name});
            const kc = keyColumn(S, bytes, desc, key_idx.?);
            const blocks: [*]const blob.Block = @ptrCast(@alignCast(bytes.ptr + desc.plan_off));
            // Blocks ascend by first_key without overlap, cover every row once, and each row's key is
            // first_key + offset. i128 keeps a crafted first_key from overflowing.
            var covered: u64 = 0;
            var next_free: i128 = std.math.minInt(i128);
            for (blocks[0..desc.plan_len]) |b| {
                if (b.count == 0 or @as(u64, b.first_row) + b.count > desc.row_count)
                    return fail(d, error.CorruptData, "{s}: range block out of range", .{name});
                const first: i128 = b.first_key;
                if (first < next_free) return fail(d, error.CorruptData, "{s}: range blocks unordered or overlapping", .{name});
                next_free = first + b.count;
                for (kc[b.first_row..][0..b.count], 0..) |k, j| {
                    if (@as(i128, k) != first + @as(i128, @intCast(j)))
                        return fail(d, error.CorruptData, "{s}: key breaks its range block", .{name});
                }
                covered += b.count;
            }
            if (covered != desc.row_count) return fail(d, error.CorruptData, "{s}: range blocks do not cover every row", .{name});
        },
        _ => unreachable,
    }
}

pub fn Table(comptime Schema: type, comptime opts: anytype) type {
    const o: TableOptions = if (@hasField(@TypeOf(opts), "verify_hash")) .{ .verify_hash = opts.verify_hash } else .{};
    _ = schema.signature(Schema); // reject unsupported schemas at the point of use
    return struct {
        const Self = @This();

        pub const Row = Schema;
        pub const Field = std.meta.FieldEnum(Schema);
        pub const schema_id: u64 = schema.schemaIdOf(Schema);
        pub const key_field: ?[]const u8 = schema.keyField(Schema);
        /// Type accepted by `find`: the key's int type, or `[]const u8` for string keys.
        pub const Key = if (key_field) |k|
            (if (schema.kindOf(@FieldType(Schema, k)) == .str) []const u8 else @FieldType(Schema, k))
        else
            void;

        bytes: []const u8,
        pool: []const u8,
        tables_off: u32,
        table: u32,
        start: u32,
        count: u32,

        pub fn ColType(comptime f: Field) type {
            return @FieldType(Schema, @tagName(f));
        }

        /// Validates and wraps `bytes`. The blob must be 8-byte aligned (`error.InvalidArgument` otherwise;
        /// `ConfigBytes.copyFrom` makes an aligned copy of host-provided bytes).
        pub fn load(bytes: []const u8) LoadError!Self {
            return loadImpl(bytes, null);
        }

        /// Like `load`, writing a human-readable reason into `detail` on failure.
        pub fn loadDetail(bytes: []const u8, detail: *ErrorDetail) LoadError!Self {
            return loadImpl(bytes, detail);
        }

        fn loadImpl(bytes: []const u8, d: ?*ErrorDetail) LoadError!Self {
            if (@intFromPtr(bytes.ptr) % blob.base_align != 0)
                return fail(d, error.InvalidArgument, "blob bytes are not {d}-byte aligned", .{blob.base_align});
            const hdr = blob.parseHeader(bytes) catch |e| switch (e) {
                error.VersionMismatch => return fail(d, error.VersionMismatch, "unsupported blob format version", .{}),
                error.CorruptData => return fail(d, error.CorruptData, "bad blob header (magic, size or offsets)", .{}),
            };
            if (hdr.schema_id != schema_id)
                return fail(d, error.SchemaMismatch, "{s}: schema id {x} in blob, {x} expected", .{ schema.tableName(Schema), hdr.schema_id, schema_id });
            if (o.verify_hash and blob.contentHash(bytes) != hdr.content_hash)
                return fail(d, error.CorruptData, "{s}: content hash mismatch", .{schema.tableName(Schema)});
            if (hdr.table_count != comptime schema.treeSize(Schema))
                return fail(d, error.SchemaMismatch, "{s}: table count mismatch", .{schema.tableName(Schema)});
            const root = blob.readDesc(bytes, hdr.tables_off, 0);
            var lists: ListBounds = .{
                .cursor = hdr.lists_off,
                .end = switch (root.plan_kind) {
                    .sorted, .ranges => @min(root.plan_off, hdr.pool_off),
                    else => hdr.pool_off,
                },
            };
            try validateTable(Schema, 0, bytes, hdr, &lists, d);
            if (hdr.lists_off != 0 and
                (lists.cursor == hdr.lists_off or std.mem.alignForward(u64, lists.cursor, blob.base_align) != lists.end))
                return fail(d, error.CorruptData, "invalid scalar list payload extent", .{});
            return view(bytes, hdr);
        }

        fn view(bytes: []const u8, hdr: blob.Header) Self {
            const d0 = blob.readDesc(bytes, hdr.tables_off, 0);
            return .{
                .bytes = bytes,
                .pool = bytes[hdr.pool_off..][0..hdr.pool_len],
                .tables_off = hdr.tables_off,
                .table = 0,
                .start = 0,
                .count = d0.row_count,
            };
        }

        /// Wraps bytes that already passed `load` (same schema), without validating again.
        pub fn viewValidated(bytes: []const u8) Self {
            const hdr = blob.parseHeader(bytes) catch unreachable;
            return view(bytes, hdr);
        }

        pub fn len(self: Self) usize {
            return self.count;
        }

        pub fn contentVersion(self: Self) u64 {
            return blob.rd64(self.bytes, 8);
        }

        fn desc(self: Self) blob.TableDesc {
            return blob.readDesc(self.bytes, self.tables_off, self.table);
        }

        /// The whole fixed-width, non-optional column as a slice into the blob.
        pub fn col(self: Self, comptime f: Field) []const ColType(f) {
            const T = ColType(f);
            switch (comptime schema.kindOf(T)) {
                .list, .optional => @compileError("use get or row for scalar list and optional columns"),
                else => {},
            }
            const ci = comptime std.meta.fieldIndex(Schema, @tagName(f)).?;
            const off = columnOffset(self.bytes, self.desc(), ci);
            return sliceAt(T, self.bytes, off, @as(usize, self.start) + self.count)[self.start..];
        }

        fn cellOffset(self: Self, comptime f: Field, i: usize) usize {
            std.debug.assert(i < self.count);
            const ci = comptime std.meta.fieldIndex(Schema, @tagName(f)).?;
            const off = columnOffset(self.bytes, self.desc(), ci);
            return off + (self.start + i) * comptime schema.cellSize(ColType(f));
        }

        /// One cell. Scalar lists borrow the blob. Optional child rows are returned by value.
        pub fn get(self: Self, comptime f: Field, i: usize) ColType(f) {
            const T = ColType(f);
            const P = schema.Payload(T);
            if (comptime schema.kindOf(T) == .optional and schema.childSchema(T) != null) {
                const child_row = self.optionalChild(f, i) orelse return null;
                return child_row.row(0);
            }
            const at = self.cellOffset(f, i);
            switch (comptime schema.kindOf(T)) {
                .list => {
                    const range = sliceAt(P, self.bytes, at, 1)[0];
                    if (range.len == 0) return &.{};
                    return sliceAt(@typeInfo(T).pointer.child, self.bytes, range.off, range.len);
                },
                .optional => {
                    if (self.bytes[at + @sizeOf(P)] == 0) return null;
                    return sliceAt(P, self.bytes, at, 1)[0];
                },
                else => return sliceAt(T, self.bytes, at, 1)[0],
            }
        }

        /// Row `i` by value (every column read once). Prefer `col` or `get` in hot loops.
        pub fn row(self: Self, i: usize) Row {
            std.debug.assert(i < self.count);
            var r: Row = undefined;
            inline for (@typeInfo(Schema).@"struct".field_names) |n| {
                @field(r, n) = self.get(@field(Field, n), i);
            }
            return r;
        }

        /// Bytes of a pooled string; valid while the blob stays loaded.
        pub fn str(self: Self, ref: StrRef) []const u8 {
            return self.pool[ref.off..][0..ref.len];
        }

        /// Rows of a child list as a view of the child table.
        pub fn child(self: Self, comptime f: Field, list: ColType(f)) Table(ColType(f).gk_child, opts) {
            const ci = comptime std.meta.fieldIndex(Schema, @tagName(f)).?;
            return self.childView(ColType(f).gk_child, ci, list.start, list.len);
        }

        fn OptionalChild(comptime f: Field) type {
            const T = ColType(f);
            if (schema.kindOf(T) != .optional) @compileError("expected an optional child column");
            return schema.childSchema(T) orelse @compileError("expected an optional child column");
        }

        /// A one-row child table view when the optional object is present.
        pub fn optionalChild(self: Self, comptime f: Field, i: usize) ?Table(OptionalChild(f), opts) {
            const ci = comptime std.meta.fieldIndex(Schema, @tagName(f)).?;
            const at = self.cellOffset(f, i);
            if (self.bytes[at + @sizeOf(u32)] == 0) return null;
            return self.childView(OptionalChild(f), ci, blob.rd32(self.bytes, at), 1);
        }

        fn childView(self: Self, comptime Child: type, comptime ci: usize, start: u32, count: u32) Table(Child, opts) {
            const idx: u32 = self.table + @as(u32, comptime schema.childOffset(Schema, ci));
            const cd = blob.readDesc(self.bytes, self.tables_off, idx);
            std.debug.assert(@as(u64, start) + count <= cd.row_count);
            return .{
                .bytes = self.bytes,
                .pool = self.pool,
                .tables_off = self.tables_off,
                .table = idx,
                .start = start,
                .count = count,
            };
        }

        /// The key of row `i`: an int, or the pooled string for string keys.
        pub fn keyOf(self: Self, i: usize) Key {
            const k = comptime key_field orelse @compileError(schema.tableName(Schema) ++ " has no key");
            const v = self.col(@field(Field, k))[i];
            return if (comptime schema.kindOf(@FieldType(Schema, k)) == .str) self.str(v) else v;
        }

        /// Row id for a key, or null. String keys compare ASCII case-insensitively. Works on whole-table views.
        pub fn find(self: Self, key: Key) ?u32 {
            const k = comptime key_field orelse @compileError(schema.tableName(Schema) ++ " has no key");
            std.debug.assert(self.start == 0);
            const d = self.desc();
            const n = d.row_count;
            const kcol = self.col(@field(Field, k));
            switch (d.plan_kind) {
                .none => return null,
                .sequential => {
                    if (comptime schema.kindOf(@FieldType(Schema, k)) == .str) return null;
                    const r = @as(i128, key) - d.plan_base;
                    return if (r >= 0 and r < n) @intCast(r) else null;
                },
                .sorted => {
                    const perm: [*]const u32 = @ptrCast(@alignCast(self.bytes.ptr + d.plan_off));
                    var lo: usize = 0;
                    var hi: usize = n;
                    while (lo < hi) {
                        const mid = lo + (hi - lo) / 2;
                        const r = perm[mid];
                        const ord = if (comptime schema.kindOf(@FieldType(Schema, k)) == .str)
                            std.ascii.orderIgnoreCase(self.str(kcol[r]), key)
                        else
                            std.math.order(kcol[r], key);
                        switch (ord) {
                            .eq => return r,
                            .lt => lo = mid + 1,
                            .gt => hi = mid,
                        }
                    }
                    return null;
                },
                .ranges => {
                    if (comptime schema.kindOf(@FieldType(Schema, k)) == .str) return null;
                    const blocks: [*]const blob.Block = @ptrCast(@alignCast(self.bytes.ptr + d.plan_off));
                    const kk: i64 = key;
                    // Last block whose first_key <= key.
                    var lo: usize = 0;
                    var hi: usize = d.plan_len;
                    while (lo < hi) {
                        const mid = lo + (hi - lo) / 2;
                        if (blocks[mid].first_key <= kk) lo = mid + 1 else hi = mid;
                    }
                    if (lo == 0) return null;
                    const b = blocks[lo - 1];
                    const delta = @as(i128, kk) - b.first_key;
                    return if (delta < b.count) b.first_row + @as(u32, @intCast(delta)) else null;
                },
                _ => return null,
            }
        }
    };
}

/// An 8-byte-aligned owned copy of host-provided bytes (hosts hand over arbitrary slices).
pub const ConfigBytes = struct {
    bytes: []align(blob.base_align) u8,

    pub fn copyFrom(allocator: std.mem.Allocator, src: []const u8) std.mem.Allocator.Error!ConfigBytes {
        const buf = try allocator.alignedAlloc(u8, .@"8", src.len);
        @memcpy(buf, src);
        return .{ .bytes = buf };
    }

    pub fn deinit(self: ConfigBytes, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
    }
};
