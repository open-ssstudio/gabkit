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

fn validateTable(comptime S: type, comptime base: usize, bytes: []const u8, hdr: blob.Header, d: ?*ErrorDetail) LoadError!void {
    const info = @typeInfo(S).@"struct";
    const name = comptime schema.tableName(S);
    const desc = blob.readDesc(bytes, hdr.tables_off, base);
    if (desc.col_count != info.field_names.len)
        return fail(d, error.SchemaMismatch, "{s}: {d} columns in blob, schema has {d}", .{ name, desc.col_count, info.field_names.len });
    if (desc.cols_off % 4 != 0 or @as(u64, desc.cols_off) + 4 * @as(u64, desc.col_count) > bytes.len)
        return fail(d, error.CorruptData, "{s}: column offset table out of range", .{name});
    const rows: u64 = desc.row_count;

    inline for (info.field_names, info.field_types, 0..) |fname, T, ci| {
        const off = columnOffset(bytes, desc, ci);
        if (off % @alignOf(T) != 0)
            return fail(d, error.CorruptData, "{s}.{s}: misaligned column", .{ name, fname });
        if (@as(u64, off) + rows * @sizeOf(T) > bytes.len)
            return fail(d, error.CorruptData, "{s}.{s}: column out of range", .{ name, fname });
        switch (comptime schema.kindOf(T)) {
            .int, .float, .ref => {},
            .bool => {
                for (bytes[off..][0..desc.row_count], 0..) |b, r| {
                    if (b > 1) return fail(d, error.CorruptData, "{s}.{s} row {d}: invalid bool {d}", .{ name, fname, r, b });
                }
            },
            .@"enum" => {
                const e = @typeInfo(T).@"enum";
                if (e.mode == .exhaustive) {
                    const raw: [*]const e.tag_type = @ptrCast(@alignCast(bytes.ptr + off));
                    for (raw[0..desc.row_count], 0..) |v, r| {
                        if (std.enums.fromInt(T, v) == null)
                            return fail(d, error.CorruptData, "{s}.{s} row {d}: invalid enum value {d}", .{ name, fname, r, v });
                    }
                }
            },
            .str => {
                const col: [*]const StrRef = @ptrCast(@alignCast(bytes.ptr + off));
                for (col[0..desc.row_count], 0..) |s, r| {
                    if (@as(u64, s.off) + s.len > hdr.pool_len)
                        return fail(d, error.CorruptData, "{s}.{s} row {d}: string outside pool", .{ name, fname, r });
                }
            },
            .child => {
                const Child = T.gk_child;
                const child_base = base + comptime schema.childOffset(S, ci);
                const child_rows = blob.readDesc(bytes, hdr.tables_off, child_base).row_count;
                const col: [*]const T = @ptrCast(@alignCast(bytes.ptr + off));
                for (col[0..desc.row_count], 0..) |c, r| {
                    if (@as(u64, c.start) + c.len > child_rows)
                        return fail(d, error.CorruptData, "{s}.{s} row {d}: child range outside table", .{ name, fname, r });
                }
                try validateTable(Child, child_base, bytes, hdr, d);
            },
        }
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
        _ => return fail(d, error.CorruptData, "{s}: unknown index plan {d}", .{ name, @intFromEnum(desc.plan_kind) }),
    };
    if (@as(u64, desc.plan_off) + plan_bytes > bytes.len or desc.plan_off % 8 != 0)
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
            try validateTable(Schema, 0, bytes, hdr, d);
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

        /// The whole column as a slice into the blob (restricted to this view's rows).
        pub fn col(self: Self, comptime f: Field) []const ColType(f) {
            const T = ColType(f);
            const ci = comptime std.meta.fieldIndex(Schema, @tagName(f)).?;
            const off = columnOffset(self.bytes, self.desc(), ci);
            const ptr: [*]const T = @ptrCast(@alignCast(self.bytes.ptr + off));
            return ptr[self.start..][0..self.count];
        }

        /// Row `i` by value (every column read once). Prefer `col` in hot loops.
        pub fn row(self: Self, i: usize) Row {
            std.debug.assert(i < self.count);
            var r: Row = undefined;
            inline for (@typeInfo(Schema).@"struct".field_names) |n| {
                @field(r, n) = self.col(@field(Field, n))[i];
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
            const idx: u32 = self.table + @as(u32, comptime schema.childOffset(Schema, ci));
            const cd = blob.readDesc(self.bytes, self.tables_off, idx);
            std.debug.assert(@as(u64, list.start) + list.len <= cd.row_count);
            return .{
                .bytes = self.bytes,
                .pool = self.pool,
                .tables_off = self.tables_off,
                .table = idx,
                .start = list.start,
                .count = list.len,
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
