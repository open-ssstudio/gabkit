//! Baker: JSON (array of row objects) or CSV rows -> blob v2, validated against a comptime schema.
//!
//! Checks: unknown and missing fields (a field with a schema default is optional; JSON `null` and empty CSV cells
//! count as absent), nullable columns, value types and ranges, duplicate keys (ASCII case-insensitive for string keys), and
//! cross-table references, which resolve to row ids through the target table's baked blob (`Dep`) or, for a
//! self-reference, through this table's own keys. Messages go to the `ErrorDetail` as `row N column 'x': ...`
//! (rows are 1-based; child rows are prefixed with the parent location).
//!
//! Error names: bad source data -> `InvalidArgument`, duplicate key -> `AlreadyExists`, broken reference ->
//! `NotFound`, missing or wrong dependency blob -> `SchemaMismatch`, output over 4 GiB -> `CapacityExceeded`.

const std = @import("std");
const builtin = @import("builtin");
const foundation = @import("gk_foundation");
const blob = @import("blob.zig");
const schema = @import("schema.zig");
const table_mod = @import("table.zig");

const json = std.json;
const Allocator = std.mem.Allocator;
const ErrorDetail = foundation.ErrorDetail;
const StrRef = schema.StrRef;

comptime {
    // Blobs are little-endian and read by pointer cast.
    if (builtin.cpu.arch.endian() != .little) @compileError("GabKit config blobs require a little-endian target");
}

pub const Format = enum { json, csv };

/// How the key index is planned. `auto` picks sequential, then ranges (few runs), then sorted.
pub const IndexMode = enum { auto, sequential, ranges, sorted };

/// A baked table another table's `RowRef` fields point into.
pub const Dep = struct {
    schema_id: u64,
    blob: []const u8,
};

pub fn dep(comptime S: type, bytes: []const u8) Dep {
    return .{ .schema_id = schema.schemaIdOf(S), .blob = bytes };
}

pub const BakeOptions = struct {
    format: Format = .json,
    deps: []const Dep = &.{},
    index: IndexMode = .auto,
};

pub const BakeError = error{
    OutOfMemory,
    InvalidArgument,
    AlreadyExists,
    NotFound,
    SchemaMismatch,
    CorruptData,
    VersionMismatch,
    CapacityExceeded,
};

const Loc = struct {
    const Parent = union(enum) { row: *const Loc, cell: *const Cell };

    table: []const u8,
    row: usize,
    parent: ?Parent,

    pub fn format(self: Loc, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.parent) |p| {
            switch (p) {
                .row => |row| try row.format(w),
                .cell => |cell| try cell.format(w),
            }
            try w.writeAll(" > ");
        }
        try w.print("{s} row {d}", .{ self.table, self.row });
    }
};

const Cell = struct {
    row: *const Loc,
    field: []const u8,
    element: ?usize = null,

    pub fn format(self: Cell, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{f} column '{s}'", .{ self.row, self.field });
        if (self.element) |i| try w.print("[{d}]", .{i});
    }
};

const Show = struct {
    v: json.Value,

    pub fn format(self: Show, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.v) {
            .null => try w.writeAll("null"),
            .bool => |b| try w.print("{}", .{b}),
            .integer => |i| try w.print("{d}", .{i}),
            .float => |f| try w.print("{d}", .{f}),
            .number_string => |s| try w.print("{s}", .{s}),
            .string => |s| try w.print("\"{s}\"", .{s[0..@min(s.len, 40)]}),
            .array => try w.writeAll("an array"),
            .object => try w.writeAll("an object"),
        }
    }
};

fn show(v: json.Value) Show {
    return .{ .v = v };
}

const TableBuf = struct {
    rows: u32 = 0,
    cols: []std.ArrayList(u8) = &.{},
    lists: []std.ArrayList(u8) = &.{},
    elem_align: []u32 = &.{},
};

const Destination = struct {
    table: usize,
    col: usize,
    offset: usize,
    list: bool = false,

    fn bytes(self: Destination, ctx: *Ctx) *std.ArrayList(u8) {
        const t = &ctx.tables[self.table];
        return if (self.list) &t.lists[self.col] else &t.cols[self.col];
    }
};

const Fixup = struct {
    dest: Destination,
    key: json.Value,
    where: []const u8,
};

const DepKeys = union(enum) {
    string: std.StringHashMapUnmanaged(u32),
    integer: std.AutoHashMapUnmanaged(i64, u32),
};

const Ctx = struct {
    arena: Allocator,
    detail: *ErrorDetail,
    csv: bool,
    deps: []const Dep,
    pool: std.ArrayList(u8) = .empty,
    pool_map: std.StringHashMapUnmanaged(StrRef) = .empty,
    tables: []TableBuf = &.{},
    fixups: std.ArrayList(Fixup) = .empty,
    dep_keys: std.AutoHashMapUnmanaged(u64, DepKeys) = .empty,

    fn fail(self: *Ctx, e: BakeError, comptime fmt: []const u8, args: anytype) BakeError {
        self.detail.set(fmt, args);
        return e;
    }

    fn intern(self: *Ctx, s: []const u8) BakeError!StrRef {
        if (s.len == 0) return .{};
        if (self.pool_map.get(s)) |r| return r;
        if (self.pool.items.len + s.len > std.math.maxInt(u32)) return self.fail(error.CapacityExceeded, "string pool exceeds 4 GiB", .{});
        const ref: StrRef = .{ .off = @intCast(self.pool.items.len), .len = @intCast(s.len) };
        try self.pool.appendSlice(self.arena, s);
        try self.pool_map.put(self.arena, s, ref);
        return ref;
    }

    fn findDep(self: *Ctx, id: u64) ?Dep {
        for (self.deps) |d| if (d.schema_id == id) return d;
        return null;
    }
};

// ---------------------------------------------------------------------------------------------------------
// Value conversion

fn toInt(comptime T: type, v: json.Value, allow_str: bool) ?T {
    const number = if (v == .number_string) json.Value.parseFromNumberSlice(v.number_string) else v;
    switch (number) {
        .integer => |i| return std.math.cast(T, i),
        .float => |f| {
            if (!std.math.isFinite(f) or f != @floor(f) or @abs(f) >= 9.0e18) return null;
            return std.math.cast(T, @as(i64, @intFromFloat(f)));
        },
        .number_string => |s| return std.fmt.parseInt(T, s, 10) catch null,
        .string => |s| {
            if (!allow_str) return null;
            return std.fmt.parseInt(T, std.mem.trim(u8, s, " \t"), 10) catch null;
        },
        else => return null,
    }
}

fn toFloat(comptime T: type, v: json.Value, allow_str: bool) ?T {
    const number = if (T == f64 and v == .number_string) json.Value.parseFromNumberSlice(v.number_string) else v;
    const f: T = switch (number) {
        .integer => |i| @floatFromInt(i),
        .float => |x| @floatCast(x),
        .number_string => |s| std.fmt.parseFloat(T, s) catch return null,
        .string => |s| blk: {
            if (!allow_str) return null;
            break :blk std.fmt.parseFloat(T, std.mem.trim(u8, s, " \t")) catch return null;
        },
        else => return null,
    };
    return if (std.math.isFinite(f)) f else null;
}

fn toBool(v: json.Value, allow_str: bool) ?bool {
    switch (v) {
        .bool => |b| return b,
        .string => |s| {
            if (!allow_str) return null;
            if (std.ascii.eqlIgnoreCase(s, "true") or std.mem.eql(u8, s, "1")) return true;
            if (std.ascii.eqlIgnoreCase(s, "false") or std.mem.eql(u8, s, "0")) return false;
            return null;
        },
        else => return null,
    }
}

fn toEnum(comptime T: type, v: json.Value, allow_str: bool) ?T {
    const Tag = @typeInfo(T).@"enum".tag_type;
    switch (v) {
        .string => |s| {
            if (std.meta.stringToEnum(T, s)) |e| return e;
            if (!allow_str) return null;
        },
        else => {},
    }
    const n = toInt(Tag, v, allow_str) orelse return null;
    return std.enums.fromInt(T, n);
}

fn isField(comptime S: type, name: []const u8) bool {
    inline for (@typeInfo(S).@"struct".field_names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

fn lowerKey(ctx: *Ctx, s: []const u8) BakeError![]u8 {
    return std.ascii.allocLowerString(ctx.arena, s);
}

fn initTables(comptime S: type, comptime base: usize, ctx: *Ctx) BakeError!void {
    const info = @typeInfo(S).@"struct";
    const n = info.field_names.len;
    const t = &ctx.tables[base];
    t.cols = try ctx.arena.alloc(std.ArrayList(u8), n);
    t.lists = try ctx.arena.alloc(std.ArrayList(u8), n);
    @memset(t.lists, .empty);
    t.elem_align = try ctx.arena.alloc(u32, n);
    inline for (info.field_types, 0..) |T, ci| {
        t.cols[ci] = .empty;
        t.elem_align[ci] = @intCast(schema.cellAlign(T));
        if (comptime schema.childSchema(T)) |Child| {
            try initTables(Child, base + comptime schema.childOffset(S, ci), ctx);
        }
    }
}

/// Checks that every external reference target has a loadable dep blob (once per target).
fn checkDeps(comptime Root: type, comptime S: type, ctx: *Ctx) BakeError!void {
    inline for (@typeInfo(S).@"struct".field_types) |T| {
        if (comptime schema.childSchema(T)) |Child| {
            try checkDeps(Root, Child, ctx);
        } else {
            const P = switch (comptime schema.kindOf(T)) {
                .list => @typeInfo(T).pointer.child,
                .optional => @typeInfo(T).optional.child,
                else => T,
            };
            try checkDep(Root, P, schema.tableName(S), ctx);
        }
    }
}

fn checkDep(comptime Root: type, comptime T: type, comptime table_name: []const u8, ctx: *Ctx) BakeError!void {
    if (comptime schema.kindOf(T) != .ref or T.gk_row_ref == Root) return;
    const Target = T.gk_row_ref;
    const id = comptime schema.schemaIdOf(Target);
    if (ctx.dep_keys.contains(id)) return;
    const dp = ctx.findDep(id) orelse return ctx.fail(
        error.SchemaMismatch,
        "{s} references table {s}, but no baked blob of it was given",
        .{ table_name, schema.tableName(Target) },
    );
    const TT = table_mod.Table(Target, .{});
    if (comptime TT.Key == void) @compileError("RowRef target " ++ schema.tableName(Target) ++ " has no key");
    const table = TT.loadDetail(dp.blob, ctx.detail) catch |e| return mapLoad(e);
    // Index a dependency once so list elements do not each search its sorted index.
    if (comptime TT.Key == []const u8) {
        var keys: std.StringHashMapUnmanaged(u32) = .empty;
        for (0..table.len()) |i| try keys.put(ctx.arena, try lowerKey(ctx, table.keyOf(i)), @intCast(i));
        try ctx.dep_keys.put(ctx.arena, id, .{ .string = keys });
    } else {
        var keys: std.AutoHashMapUnmanaged(i64, u32) = .empty;
        for (0..table.len()) |i| try keys.put(ctx.arena, table.keyOf(i), @intCast(i));
        try ctx.dep_keys.put(ctx.arena, id, .{ .integer = keys });
    }
}

fn mapLoad(e: table_mod.LoadError) BakeError {
    return switch (e) {
        error.CorruptData => error.CorruptData,
        error.SchemaMismatch => error.SchemaMismatch,
        error.VersionMismatch => error.VersionMismatch,
        error.InvalidArgument => error.InvalidArgument,
    };
}

fn convertScalar(
    comptime Root: type,
    comptime T: type,
    ctx: *Ctx,
    v: json.Value,
    cell: Cell,
    dest: Destination,
) BakeError!T {
    const csv = ctx.csv;
    switch (comptime schema.kindOf(T)) {
        .int => return toInt(T, v, csv) orelse
            ctx.fail(error.InvalidArgument, "{f}: expected {s}, got {f}", .{ cell, @typeName(T), show(v) }),
        .float => return toFloat(T, v, csv) orelse
            ctx.fail(error.InvalidArgument, "{f}: expected {s}, got {f}", .{ cell, @typeName(T), show(v) }),
        .bool => return toBool(v, csv) orelse
            ctx.fail(error.InvalidArgument, "{f}: expected bool, got {f}", .{ cell, show(v) }),
        .@"enum" => return toEnum(T, v, csv) orelse
            ctx.fail(error.InvalidArgument, "{f}: {f} is not a value of {s}", .{ cell, show(v), @typeName(T) }),
        .str => switch (v) {
            .string => |s| return try ctx.intern(s),
            else => return ctx.fail(error.InvalidArgument, "{f}: expected string, got {f}", .{ cell, show(v) }),
        },
        .ref => {
            const Target = T.gk_row_ref;
            if (comptime Target == Root) {
                if (comptime schema.keyField(Root) == null) @compileError(schema.tableName(Root) ++ " has self references but no key");
                const where = try std.fmt.allocPrint(ctx.arena, "{f}", .{cell});
                try ctx.fixups.append(ctx.arena, .{ .dest = dest, .key = v, .where = where });
                return .none;
            }
            const KT = table_mod.Table(Target, .{}).Key;
            const keys = ctx.dep_keys.get(comptime schema.schemaIdOf(Target)).?;
            const found: ?u32 = if (comptime KT == []const u8) switch (v) {
                .string => |s| keys.string.get(try lowerKey(ctx, s)),
                else => return ctx.fail(error.InvalidArgument, "{f}: expected key string, got {f}", .{ cell, show(v) }),
            } else blk: {
                const k = toInt(KT, v, true) orelse
                    return ctx.fail(error.InvalidArgument, "{f}: expected {s} key, got {f}", .{ cell, @typeName(KT), show(v) });
                break :blk keys.integer.get(k);
            };
            const id = found orelse return ctx.fail(
                error.NotFound,
                "{f}: no row with key {f} in table {s}",
                .{ cell, show(v), schema.tableName(Target) },
            );
            return T.fromIndex(id);
        },
        else => unreachable,
    }
}

fn fillCell(
    comptime Root: type,
    comptime S: type,
    comptime T: type,
    comptime base: usize,
    comptime ci: usize,
    comptime default: ?T,
    ctx: *Ctx,
    value: ?json.Value,
    cell: Cell,
) BakeError!void {
    const col = &ctx.tables[base].cols[ci];
    const dest: Destination = .{ .table = base, .col = ci, .offset = col.items.len };
    switch (comptime schema.kindOf(T)) {
        .list => {
            const E = @typeInfo(T).pointer.child;
            const payload = &ctx.tables[base].lists[ci];
            const start = payload.items.len;
            if (value) |v| {
                if (ctx.csv) return ctx.fail(error.InvalidArgument, "{f}: scalar lists need JSON input", .{cell});
                if (v != .array) return ctx.fail(error.InvalidArgument, "{f}: expected an array, got {f}", .{ cell, show(v) });
                for (v.array.items, 0..) |item, i| {
                    var element = cell;
                    element.element = i;
                    const elem_dest: Destination = .{ .table = base, .col = ci, .offset = payload.items.len, .list = true };
                    const elem = try convertScalar(Root, E, ctx, item, element, elem_dest);
                    try payload.appendSlice(ctx.arena, std.mem.asBytes(&elem));
                }
            } else if (default) |values| {
                if (comptime schema.kindOf(E) == .str or schema.kindOf(E) == .ref) {
                    for (values, 0..) |ref, i| {
                        const valid = if (comptime E == StrRef) ref.off == 0 and ref.len == 0 else ref == .none;
                        if (!valid) {
                            var element = cell;
                            element.element = i;
                            const message = if (comptime E == StrRef) "expected an empty string in the list default" else "expected .none in the reference list default";
                            return ctx.fail(error.InvalidArgument, "{f}: {s}", .{ element, message });
                        }
                    }
                }
                try payload.appendSlice(ctx.arena, std.mem.sliceAsBytes(values));
            } else {
                return ctx.fail(error.InvalidArgument, "{f}: missing field '{s}'", .{ cell.row, cell.field });
            }
            if (payload.items.len > std.math.maxInt(u32))
                return ctx.fail(error.CapacityExceeded, "{f}: scalar list data exceeds 4 GiB", .{cell});
            const len = (payload.items.len - start) / @sizeOf(E);
            const range: schema.ListRange = .{
                .off = if (len == 0) 0 else @intCast(start),
                .len = @intCast(len),
            };
            try col.appendSlice(ctx.arena, std.mem.asBytes(&range));
        },
        .optional => {
            const P = schema.Payload(T);
            const size = schema.cellSize(T);
            if (value) |v| {
                const item: P = if (comptime schema.childSchema(T)) |Child| blk: {
                    if (ctx.csv) return ctx.fail(error.InvalidArgument, "{f}: optional child objects need JSON input", .{cell});
                    if (v != .object) return ctx.fail(error.InvalidArgument, "{f}: expected an object, got {f}", .{ cell, show(v) });
                    const cb = base + comptime schema.childOffset(S, ci);
                    const row = ctx.tables[cb].rows;
                    try fillRows(Root, Child, cb, ctx, &.{v}, .{ .cell = &cell });
                    break :blk row;
                } else try convertScalar(Root, P, ctx, v, cell, dest);
                try col.appendSlice(ctx.arena, std.mem.asBytes(&item));
                try col.append(ctx.arena, 1);
                try col.appendNTimes(ctx.arena, 0, size - @sizeOf(P) - 1);
            } else {
                try col.appendNTimes(ctx.arena, 0, size);
            }
        },
        .child => {
            const item: T = if (value) |v| blk: {
                if (v != .array) return ctx.fail(error.InvalidArgument, "{f}: expected an array of rows, got {f}", .{ cell, show(v) });
                if (ctx.csv) return ctx.fail(error.InvalidArgument, "{f}: child lists need JSON input", .{cell});
                const cb = base + comptime schema.childOffset(S, ci);
                const start = ctx.tables[cb].rows;
                try fillRows(Root, T.gk_child, cb, ctx, v.array.items, .{ .row = cell.row });
                break :blk .{ .start = start, .len = @intCast(v.array.items.len) };
            } else default orelse return ctx.fail(error.InvalidArgument, "{f}: missing field '{s}'", .{ cell.row, cell.field });
            try col.appendSlice(ctx.arena, std.mem.asBytes(&item));
        },
        else => {
            const item = if (value) |v|
                try convertScalar(Root, T, ctx, v, cell, dest)
            else
                default orelse return ctx.fail(error.InvalidArgument, "{f}: missing field '{s}'", .{ cell.row, cell.field });
            try col.appendSlice(ctx.arena, std.mem.asBytes(&item));
        },
    }
}

fn fillRows(
    comptime Root: type,
    comptime S: type,
    comptime base: usize,
    ctx: *Ctx,
    rows: []const json.Value,
    parent: ?Loc.Parent,
) BakeError!void {
    const info = @typeInfo(S).@"struct";
    const tname = comptime schema.tableName(S);
    if (@as(u64, ctx.tables[base].rows) + rows.len > std.math.maxInt(u32))
        return ctx.fail(error.CapacityExceeded, "{s}: too many rows", .{tname});
    for (rows, 1..) |rv, rn| {
        const loc: Loc = .{ .table = tname, .row = rn, .parent = parent };
        const obj = switch (rv) {
            .object => |o| o,
            else => return ctx.fail(error.InvalidArgument, "{f}: expected an object, got {f}", .{ loc, show(rv) }),
        };
        var it = obj.iterator();
        while (it.next()) |e| {
            if (!isField(S, e.key_ptr.*)) return ctx.fail(error.InvalidArgument, "{f}: unknown field '{s}'", .{ loc, e.key_ptr.* });
        }
        inline for (info.field_names, info.field_types, info.field_attrs, 0..) |fname, T, attr, ci| {
            const present: ?json.Value = if (obj.get(fname)) |pv| (if (pv == .null) null else pv) else null;
            try fillCell(Root, S, T, base, ci, comptime attr.defaultValue(T), ctx, present, .{ .row = &loc, .field = fname });
        }
        ctx.tables[base].rows += 1;
    }
}

// ---------------------------------------------------------------------------------------------------------
// CSV

/// Parses RFC 4180 style CSV (quotes, doubled quotes, newlines in quotes) into row objects of string cells.
/// An empty cell is left out of the object, so the schema default applies.
fn parseCsv(ctx: *Ctx, src_in: []const u8) BakeError![]const json.Value {
    const arena = ctx.arena;
    const src = if (std.mem.startsWith(u8, src_in, "\xEF\xBB\xBF")) src_in[3..] else src_in;
    var records: std.ArrayList([]const []const u8) = .empty;
    var cells: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var line: usize = 1;
    var any = false; // current record has content
    while (i <= src.len) {
        const at_end = i == src.len;
        const c: u8 = if (at_end) '\n' else src[i];
        if (!at_end and c == '"' and cur.items.len == 0) {
            // quoted field
            i += 1;
            while (true) {
                if (i >= src.len) return ctx.fail(error.InvalidArgument, "csv line {d}: unterminated quote", .{line});
                if (src[i] == '"') {
                    if (i + 1 < src.len and src[i + 1] == '"') {
                        try cur.append(arena, '"');
                        i += 2;
                        continue;
                    }
                    i += 1;
                    break;
                }
                if (src[i] == '\n') line += 1;
                try cur.append(arena, src[i]);
                i += 1;
            }
            any = true;
            continue;
        }
        if (c == ',') {
            try cells.append(arena, try cur.toOwnedSlice(arena));
            any = true;
            i += 1;
            continue;
        }
        if (c == '\n' or c == '\r') {
            if (c == '\r' and i + 1 < src.len and src[i + 1] == '\n') i += 1;
            if (any or cur.items.len > 0) {
                try cells.append(arena, try cur.toOwnedSlice(arena));
                try records.append(arena, try cells.toOwnedSlice(arena));
            }
            any = false;
            line += 1;
            i += 1;
            continue;
        }
        try cur.append(arena, c);
        any = true;
        i += 1;
    }
    if (records.items.len == 0) return ctx.fail(error.InvalidArgument, "csv: missing header row", .{});
    const header = records.items[0];
    for (header, 0..) |h, a| {
        for (header[0..a]) |p| {
            if (std.mem.eql(u8, p, h)) return ctx.fail(error.InvalidArgument, "csv: duplicate column '{s}'", .{h});
        }
    }
    const out = try arena.alloc(json.Value, records.items.len - 1);
    for (records.items[1..], out, 1..) |rec, *slot, rn| {
        if (rec.len != header.len)
            return ctx.fail(error.InvalidArgument, "csv row {d}: {d} cells, header has {d}", .{ rn, rec.len, header.len });
        var obj: json.ObjectMap = .empty;
        for (header, rec) |h, cell| {
            if (cell.len == 0) continue;
            try obj.put(arena, h, .{ .string = cell });
        }
        slot.* = .{ .object = obj };
    }
    return out;
}

// ---------------------------------------------------------------------------------------------------------
// Keys and index plan

const Plan = struct {
    kind: blob.PlanKind = .none,
    base: i64 = 0,
    aux: []const u8 = &.{},
    len: u32 = 0,
};

const IntSortCtx = struct {
    keys: []const i64,
    fn less(self: IntSortCtx, a: u32, b: u32) bool {
        return self.keys[a] < self.keys[b];
    }
};

const StrSortCtx = struct {
    keys: []const []const u8,
    fn less(self: StrSortCtx, a: u32, b: u32) bool {
        return std.ascii.lessThanIgnoreCase(self.keys[a], self.keys[b]);
    }
};

const BlockSortCtx = struct {
    fn less(_: void, a: blob.Block, b: blob.Block) bool {
        return a.first_key < b.first_key;
    }
};

fn planInt(ctx: *Ctx, keys: []const i64, mode: IndexMode) BakeError!Plan {
    const n = keys.len;
    if (n == 0) return .{};
    var sequential = true;
    var blocks: usize = 1;
    for (keys[1..], 1..) |k, i| {
        if (k != keys[i - 1] + 1) {
            sequential = false;
            blocks += 1;
        }
    }
    const chosen: IndexMode = switch (mode) {
        .auto => if (sequential) .sequential else if (blocks * 4 <= n) .ranges else .sorted,
        else => mode,
    };
    switch (chosen) {
        .auto => unreachable,
        .sequential => {
            if (!sequential) return ctx.fail(error.InvalidArgument, "sequential index requested, but keys are not consecutive in row order", .{});
            return .{ .kind = .sequential, .base = keys[0] };
        },
        .ranges => {
            const list = try ctx.arena.alloc(blob.Block, blocks);
            var b: usize = 0;
            list[0] = .{ .first_key = keys[0], .first_row = 0, .count = 1 };
            for (keys[1..], 1..) |k, i| {
                if (k != keys[i - 1] + 1) {
                    b += 1;
                    list[b] = .{ .first_key = k, .first_row = @intCast(i), .count = 1 };
                } else list[b].count += 1;
            }
            std.mem.sort(blob.Block, list, {}, BlockSortCtx.less);
            return .{ .kind = .ranges, .aux = std.mem.sliceAsBytes(list), .len = @intCast(list.len) };
        },
        .sorted => {
            const perm = try ctx.arena.alloc(u32, n);
            for (perm, 0..) |*p, i| p.* = @intCast(i);
            std.mem.sort(u32, perm, IntSortCtx{ .keys = keys }, IntSortCtx.less);
            return .{ .kind = .sorted, .aux = std.mem.sliceAsBytes(perm), .len = @intCast(n) };
        },
    }
}

fn planStr(ctx: *Ctx, keys: []const []const u8, mode: IndexMode) BakeError!Plan {
    if (keys.len == 0) return .{};
    if (mode == .sequential or mode == .ranges) return ctx.fail(error.InvalidArgument, "string keys only support the sorted index", .{});
    const perm = try ctx.arena.alloc(u32, keys.len);
    for (perm, 0..) |*p, i| p.* = @intCast(i);
    std.mem.sort(u32, perm, StrSortCtx{ .keys = keys }, StrSortCtx.less);
    return .{ .kind = .sorted, .aux = std.mem.sliceAsBytes(perm), .len = @intCast(keys.len) };
}

/// Reads the key column, rejects empty and duplicate keys, resolves self references, and plans the index.
fn finishRoot(comptime S: type, ctx: *Ctx, mode: IndexMode) BakeError!Plan {
    if (comptime schema.keyField(S) == null) return .{};
    const kname = comptime schema.keyField(S).?;
    const KT = @FieldType(S, kname);
    const kci = comptime schema.keyIndex(S).?;
    const t = &ctx.tables[0];
    const n = t.rows;
    const bytes = t.cols[kci].items;
    const tname = comptime schema.tableName(S);

    if (comptime schema.kindOf(KT) == .str) {
        const keys = try ctx.arena.alloc([]const u8, n);
        var map: std.StringHashMapUnmanaged(u32) = .empty;
        for (keys, 0..) |*k, r| {
            const off = blob.rd32(bytes, r * 8);
            const len = blob.rd32(bytes, r * 8 + 4);
            k.* = ctx.pool.items[off..][0..len];
            if (len == 0) return ctx.fail(error.InvalidArgument, "{s} row {d} column '{s}': empty key", .{ tname, r + 1, kname });
            const lower = try lowerKey(ctx, k.*);
            const gop = try map.getOrPut(ctx.arena, lower);
            if (gop.found_existing) return ctx.fail(
                error.AlreadyExists,
                "{s} row {d} column '{s}': duplicate key \"{s}\" (first at row {d}, keys compare case-insensitively)",
                .{ tname, r + 1, kname, k.*, gop.value_ptr.* + 1 },
            );
            gop.value_ptr.* = @intCast(r);
        }
        for (ctx.fixups.items) |fx| {
            const s = switch (fx.key) {
                .string => |s| s,
                else => return ctx.fail(error.InvalidArgument, "{s}: expected key string, got {f}", .{ fx.where, show(fx.key) }),
            };
            const lower = try lowerKey(ctx, s);
            const id = map.get(lower) orelse return ctx.fail(error.NotFound, "{s}: no row with key \"{s}\" in table {s}", .{ fx.where, s, tname });
            blob.wr32(fx.dest.bytes(ctx).items, fx.dest.offset, id);
        }
        return planStr(ctx, keys, mode);
    } else {
        const keys = try ctx.arena.alloc(i64, n);
        var map: std.AutoHashMapUnmanaged(i64, u32) = .empty;
        for (keys, 0..) |*k, r| {
            const sz = @sizeOf(KT);
            k.* = std.mem.bytesToValue(KT, bytes[r * sz ..][0..sz]);
            const gop = try map.getOrPut(ctx.arena, k.*);
            if (gop.found_existing) return ctx.fail(
                error.AlreadyExists,
                "{s} row {d} column '{s}': duplicate key {d} (first at row {d})",
                .{ tname, r + 1, kname, k.*, gop.value_ptr.* + 1 },
            );
            gop.value_ptr.* = @intCast(r);
        }
        for (ctx.fixups.items) |fx| {
            const k = toInt(KT, fx.key, true) orelse
                return ctx.fail(error.InvalidArgument, "{s}: expected integer key, got {f}", .{ fx.where, show(fx.key) });
            const id = map.get(k) orelse return ctx.fail(error.NotFound, "{s}: no row with key {d} in table {s}", .{ fx.where, k, tname });
            blob.wr32(fx.dest.bytes(ctx).items, fx.dest.offset, id);
        }
        return planInt(ctx, keys, mode);
    }
}

// ---------------------------------------------------------------------------------------------------------
// Assembly

fn assemble(gpa: Allocator, ctx: *Ctx, schema_id: u64, plan: Plan) BakeError![]align(8) u8 {
    const tcount = ctx.tables.len;
    const tables_off: usize = blob.header_size;
    var cur: usize = tables_off + tcount * blob.table_desc_size;

    const cols_offs = try ctx.arena.alloc(usize, tcount);
    for (ctx.tables, cols_offs) |t, *co| {
        cur = blob.alignUp(cur, 4);
        co.* = cur;
        cur += 4 * t.cols.len;
    }
    const col_offs = try ctx.arena.alloc([]usize, tcount);
    for (ctx.tables, col_offs) |t, *cs| {
        cs.* = try ctx.arena.alloc(usize, t.cols.len);
        for (cs.*, 0..) |*o, ci| {
            cur = blob.alignUp(cur, t.elem_align[ci]);
            o.* = cur;
            cur += t.cols[ci].items.len;
        }
    }
    const lists_start = cur;
    for (ctx.tables) |t| {
        for (t.lists) |data| {
            if (data.items.len == 0) continue;
            cur = blob.alignUp(cur, blob.base_align);
            cur += data.items.len;
        }
    }
    const has_lists = cur != lists_start;
    const plan_off = blob.alignUp(cur, 8);
    cur = plan_off + plan.aux.len;
    const pool_off = cur;
    cur += ctx.pool.items.len;
    if (cur > std.math.maxInt(u32)) return ctx.fail(error.CapacityExceeded, "baked blob exceeds 4 GiB", .{});

    const out = try gpa.alignedAlloc(u8, .@"8", cur);
    errdefer gpa.free(out);
    @memset(out, 0);
    @memcpy(out[0..4], &blob.magic);
    std.mem.writeInt(u16, out[4..6], blob.format_version, .little);
    std.mem.writeInt(u16, out[6..8], blob.header_size, .little);
    blob.wr64(out, 16, schema_id);
    blob.wr32(out, 24, @intCast(cur));
    blob.wr32(out, 28, @intCast(tcount));
    blob.wr32(out, 32, @intCast(tables_off));
    blob.wr32(out, 36, @intCast(pool_off));
    blob.wr32(out, 40, @intCast(ctx.pool.items.len));
    if (has_lists) blob.wr32(out, 44, @intCast(lists_start));

    var list_off = lists_start;
    for (ctx.tables, 0..) |t, ti| {
        blob.writeDesc(out, @intCast(tables_off), ti, .{
            .row_count = t.rows,
            .col_count = @intCast(t.cols.len),
            .cols_off = @intCast(cols_offs[ti]),
            .plan_kind = if (ti == 0) plan.kind else .none,
            .plan_off = if (ti == 0 and plan.kind != .none and plan.kind != .sequential) @intCast(plan_off) else 0,
            .plan_len = if (ti == 0) plan.len else 0,
            .plan_base = if (ti == 0) plan.base else 0,
        });
        for (t.cols, 0..) |c, ci| {
            blob.wr32(out, cols_offs[ti] + 4 * ci, @intCast(col_offs[ti][ci]));
            const col = out[col_offs[ti][ci]..][0..c.items.len];
            @memcpy(col, c.items);
            const list = t.lists[ci].items;
            if (list.len == 0) continue;
            list_off = blob.alignUp(list_off, blob.base_align);
            @memcpy(out[list_off..][0..list.len], list);
            var at: usize = 0;
            while (at < col.len) : (at += @sizeOf(schema.ListRange)) {
                if (blob.rd32(col, at + 4) != 0)
                    blob.wr32(col, at, @intCast(list_off + blob.rd32(col, at)));
            }
            list_off += list.len;
        }
    }
    @memcpy(out[plan_off..][0..plan.aux.len], plan.aux);
    @memcpy(out[pool_off..][0..ctx.pool.items.len], ctx.pool.items);
    blob.wr64(out, 8, blob.contentHash(out));
    return out;
}

// ---------------------------------------------------------------------------------------------------------
// Public API

/// Bakes a JSON array of row objects. Caller frees the result with `allocator.free`.
pub fn bake(comptime S: type, allocator: Allocator, source_json: []const u8, detail: *ErrorDetail) BakeError![]align(8) u8 {
    return bakeWith(S, allocator, source_json, .{}, detail);
}

pub fn bakeWith(
    comptime S: type,
    allocator: Allocator,
    source: []const u8,
    opts: BakeOptions,
    detail: *ErrorDetail,
) BakeError![]align(8) u8 {
    _ = schema.signature(S);
    detail.clear();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ctx: Ctx = .{ .arena = arena, .detail = detail, .csv = opts.format == .csv, .deps = opts.deps };

    const rows: []const json.Value = switch (opts.format) {
        .csv => try parseCsv(&ctx, source),
        .json => blk: {
            const root = json.parseFromSliceLeaky(json.Value, arena, source, .{ .parse_numbers = false }) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return ctx.fail(error.InvalidArgument, "json: {s}", .{@errorName(e)}),
            };
            break :blk switch (root) {
                .array => |a| a.items,
                else => return ctx.fail(error.InvalidArgument, "json: expected an array of row objects at the top level", .{}),
            };
        },
    };

    ctx.tables = try arena.alloc(TableBuf, comptime schema.treeSize(S));
    @memset(ctx.tables, .{});
    try initTables(S, 0, &ctx);
    try checkDeps(S, S, &ctx);
    try fillRows(S, S, 0, &ctx, rows, null);
    const plan = try finishRoot(S, &ctx, opts.index);
    return assemble(allocator, &ctx, comptime schema.schemaIdOf(S), plan);
}

/// Writes `pub const <name> = enum(u32) { key = row, ... };` for a baked string-keyed table, so code names rows
/// directly and `@intFromEnum` is the row id. Keys that are not Zig identifiers are quoted with `@""`.
pub fn emitKeyEnum(comptime S: type, bytes: []const u8, name: []const u8, w: *std.Io.Writer) !void {
    const T = table_mod.Table(S, .{});
    if (comptime T.Key != []const u8) @compileError("emitKeyEnum needs a string key on " ++ schema.tableName(S));
    const t = T.load(bytes) catch |e| return mapLoad(e);
    try w.print("// Generated by gk-bake from table {s}; do not edit.\n", .{schema.tableName(S)});
    try w.print("pub const {f} = enum(u32) {{\n", .{std.zig.fmtId(name)});
    var i: usize = 0;
    while (i < t.len()) : (i += 1) {
        try w.print("    {f} = {d},\n", .{ std.zig.fmtId(t.keyOf(i)), i });
    }
    try w.print("\n    pub const count = {d};\n    pub const schema_id: u64 = 0x{x};\n}};\n", .{ t.len(), T.schema_id });
}
