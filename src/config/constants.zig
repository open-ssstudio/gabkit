//! Constants (GConst replacement): constants JSON -> typed Zig accessors + a small blob.
//!
//! The JSON is nested objects; arrays are indexed by rank. Types are inferred from the values: integers are `i32`
//! (or `i64` when any value needs it), other numbers `f64` by default, plus bools and strings. Set `Options.float_type` to `.f32` for a source.
//! Array elements must agree
//! (ints widen to the selected float type next to a float; objects must have the same keys; lengths of nested arrays must match).
//!
//! Two products, split so that tuning stays cheap:
//!   - the blob holds values at constant offsets and changes on every value edit;
//!   - the generated `.zig` holds only the shape (names, types, offsets, array lengths) plus `shape_id`, so it
//!     changes only when the shape does. A blob baked for another shape fails `load` with `SchemaMismatch`.
//!
//! Blob layout (little-endian): 0 magic "GKCN", 4 u16 version=1, 6 u16 header_size=40, 8 u64 content hash
//! (XxHash3-64 over bytes [16..)), 16 u64 shape_id, 24 u32 total, 28 u32 data_end, 32 u32 pool_off,
//! 36 u32 pool_len; data from offset 40 (values aligned to their size, strings as `{off,len}` u32 pairs into the
//! pool), then the string pool.

const std = @import("std");
const foundation = @import("gk_foundation");
const hash = @import("gk_hash");
const blob = @import("blob.zig");

const json = std.json;
const Allocator = std.mem.Allocator;
const ErrorDetail = foundation.ErrorDetail;

pub const magic = "GKCN".*;
pub const header_size = 40;

pub const GenError = error{ OutOfMemory, InvalidArgument, SchemaMismatch, CapacityExceeded };

pub const Generated = struct {
    source: []u8,
    blob: []align(8) u8,
    shape_id: u64,

    pub fn deinit(self: Generated, allocator: Allocator) void {
        allocator.free(self.source);
        allocator.free(self.blob);
    }
};

pub const Options = struct {
    float_type: enum { f64, f32 } = .f64,
};

const Kind = enum { i32, i64, f32, f64, bool, str, object, array };

const Node = struct {
    kind: Kind,
    // object
    names: []const []const u8 = &.{},
    fields: []const *Node = &.{},
    rel: []const u32 = &.{},
    // array
    elem: ?*Node = null,
    len: u32 = 0,
    // layout
    size: u32 = 0,
    alignment: u32 = 1,
    stride: u32 = 0,
};

const Builder = struct {
    arena: Allocator,
    detail: *ErrorDetail,
    options: Options,

    fn fail(self: *Builder, comptime fmt: []const u8, args: anytype) GenError {
        self.detail.set(fmt, args);
        return error.InvalidArgument;
    }

    fn node(self: *Builder, n: Node) !*Node {
        const p = try self.arena.create(Node);
        p.* = n;
        return p;
    }

    fn infer(self: *Builder, v: json.Value, path: []const u8) GenError!*Node {
        switch (v) {
            .bool => return self.node(.{ .kind = .bool }),
            .integer => |i| return self.node(.{ .kind = if (i >= std.math.minInt(i32) and i <= std.math.maxInt(i32)) .i32 else .i64 }),
            .float => return self.node(.{ .kind = .f64 }),
            .number_string => |token| {
                if (self.options.float_type != .f32) return self.fail("{s}: number out of range", .{path});
                if (json.isNumberFormattedLikeAnInteger(token)) {
                    const number = json.Value.parseFromNumberSlice(token);
                    if (number == .integer) return self.infer(number, path);
                    return self.fail("{s}: number out of range", .{path});
                }
                const number = std.fmt.parseFloat(f32, token) catch return self.fail("{s}: invalid f32", .{path});
                if (!std.math.isFinite(number)) return self.fail("{s}: number out of f32 range", .{path});
                return self.node(.{ .kind = .f32 });
            },
            .string => return self.node(.{ .kind = .str }),
            .null => return self.fail("{s}: null has no type", .{path}),
            .object => |o| {
                if (o.count() == 0) return self.fail("{s}: empty object", .{path});
                const names = try self.arena.alloc([]const u8, o.count());
                const fields = try self.arena.alloc(*Node, o.count());
                for (o.keys(), o.values(), names, fields) |k, val, *nm, *f| {
                    if (k.len == 0) return self.fail("{s}: empty key", .{path});
                    nm.* = k;
                    f.* = try self.infer(val, try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ path, k }));
                }
                return self.node(.{ .kind = .object, .names = names, .fields = fields });
            },
            .array => |a| {
                if (a.items.len == 0) return self.fail("{s}: empty array (cannot infer its element type)", .{path});
                var elem = try self.infer(a.items[0], try std.fmt.allocPrint(self.arena, "{s}[0]", .{path}));
                for (a.items[1..], 1..) |item, i| {
                    const p = try std.fmt.allocPrint(self.arena, "{s}[{d}]", .{ path, i });
                    elem = try self.unify(elem, try self.infer(item, p), p);
                }
                return self.node(.{ .kind = .array, .elem = elem, .len = @intCast(a.items.len) });
            },
        }
    }

    fn unify(self: *Builder, a: *Node, b: *Node, path: []const u8) GenError!*Node {
        if (a.kind == b.kind) switch (a.kind) {
            .object => {
                if (a.names.len != b.names.len) return self.fail("{s}: object keys differ from earlier elements", .{path});
                const fields = try self.arena.alloc(*Node, a.names.len);
                for (a.names, a.fields, fields) |name, af, *out| {
                    const bi = for (b.names, 0..) |bn, j| {
                        if (std.mem.eql(u8, bn, name)) break j;
                    } else return self.fail("{s}: key '{s}' missing from an element", .{ path, name });
                    out.* = try self.unify(af, b.fields[bi], try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ path, name }));
                }
                return self.node(.{ .kind = .object, .names = a.names, .fields = fields });
            },
            .array => {
                if (a.len != b.len) return self.fail("{s}: nested arrays have different lengths", .{path});
                const e = try self.unify(a.elem.?, b.elem.?, path);
                return self.node(.{ .kind = .array, .elem = e, .len = a.len });
            },
            else => return a,
        };
        const sa = a.kind;
        const sb = b.kind;
        const numeric = struct {
            fn isNum(k: Kind) bool {
                return k == .i32 or k == .i64 or k == .f32 or k == .f64;
            }
        };
        if (numeric.isNum(sa) and numeric.isNum(sb)) {
            const k: Kind = if (sa == .f64 or sb == .f64) .f64 else if (sa == .f32 or sb == .f32) .f32 else .i64;
            return self.node(.{ .kind = k });
        }
        return self.fail("{s}: mixed types ({s} and {s})", .{ path, @tagName(sa), @tagName(sb) });
    }
};

/// Assigns size/alignment/offsets. Object field offsets are relative to the object start.
fn layout(arena: Allocator, n: *Node) Allocator.Error!void {
    switch (n.kind) {
        .i32, .f32 => n.* = withLayout(n.*, 4, 4),
        .i64, .f64 => n.* = withLayout(n.*, 8, 8),
        .bool => n.* = withLayout(n.*, 1, 1),
        .str => n.* = withLayout(n.*, 8, 4),
        .object => {
            const rel = try arena.alloc(u32, n.fields.len);
            var off: u32 = 0;
            var al: u32 = 1;
            for (n.fields, rel) |f, *r| {
                try layout(arena, f);
                off = @intCast(blob.alignUp(off, f.alignment));
                r.* = off;
                off += f.size;
                al = @max(al, f.alignment);
            }
            n.rel = rel;
            n.alignment = al;
            n.size = @intCast(blob.alignUp(off, al));
        },
        .array => {
            const e = n.elem.?;
            try layout(arena, e);
            n.stride = @intCast(blob.alignUp(e.size, e.alignment));
            n.alignment = e.alignment;
            n.size = n.stride * n.len;
        },
    }
}

fn withLayout(n: Node, size: u32, al: u32) Node {
    var m = n;
    m.size = size;
    m.alignment = al;
    return m;
}

fn signature(w: *std.Io.Writer, n: *const Node) std.Io.Writer.Error!void {
    switch (n.kind) {
        .object => {
            try w.writeAll("{");
            for (n.names, n.fields, 0..) |name, f, i| {
                if (i > 0) try w.writeAll(";");
                try w.print("{s}:", .{name});
                try signature(w, f);
            }
            try w.writeAll("}");
        },
        .array => {
            try w.print("[{d}]", .{n.len});
            try signature(w, n.elem.?);
        },
        else => try w.writeAll(@tagName(n.kind)),
    }
}

const Pool = struct {
    bytes: std.ArrayList(u8) = .empty,
    map: std.StringHashMapUnmanaged(blob_StrRef) = .empty,
};
const blob_StrRef = struct { off: u32, len: u32 };

fn writeValue(arena: Allocator, pool: *Pool, n: *const Node, v: json.Value, buf: []u8, off: usize) Allocator.Error!void {
    switch (n.kind) {
        .i32 => std.mem.writeInt(i32, buf[off..][0..4], @intCast(asInt(v)), .little),
        .i64 => std.mem.writeInt(i64, buf[off..][0..8], asInt(v), .little),
        .f32 => {
            // The f32 source keeps number tokens through inference to avoid decimal -> f64 -> f32 rounding.
            const value = std.fmt.parseFloat(f32, v.number_string) catch unreachable;
            std.mem.writeInt(u32, buf[off..][0..4], @bitCast(value), .little);
        },
        .f64 => std.mem.writeInt(u64, buf[off..][0..8], @bitCast(asFloat(v)), .little),
        .bool => buf[off] = @intFromBool(v.bool),
        .str => {
            const s = v.string;
            var ref: blob_StrRef = .{ .off = 0, .len = 0 };
            if (s.len > 0) {
                if (pool.map.get(s)) |r| {
                    ref = r;
                } else {
                    ref = .{ .off = @intCast(pool.bytes.items.len), .len = @intCast(s.len) };
                    try pool.bytes.appendSlice(arena, s);
                    try pool.map.put(arena, s, ref);
                }
            }
            blob.wr32(buf, off, ref.off);
            blob.wr32(buf, off + 4, ref.len);
        },
        .object => for (n.names, n.fields, n.rel) |name, f, r| {
            try writeValue(arena, pool, f, v.object.get(name).?, buf, off + r);
        },
        .array => for (v.array.items, 0..) |item, i| {
            try writeValue(arena, pool, n.elem.?, item, buf, off + i * n.stride);
        },
    }
}

fn asInt(v: json.Value) i64 {
    return if (v == .integer) v.integer else std.fmt.parseInt(i64, v.number_string, 10) catch unreachable;
}

fn asFloat(v: json.Value) f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => unreachable,
    };
}

const Shape = struct {
    root: *Node,
    sig: []const u8,
    id: u64,
};

fn parseShape(arena: Allocator, source: []const u8, options: Options, detail: *ErrorDetail) GenError!struct { Shape, json.Value } {
    var b: Builder = .{ .arena = arena, .detail = detail, .options = options };
    detail.clear();
    const v = json.parseFromSliceLeaky(json.Value, arena, source, .{ .parse_numbers = options.float_type == .f64 }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            detail.set("constants json: {s}", .{@errorName(e)});
            return error.InvalidArgument;
        },
    };
    if (v != .object) return b.fail("constants json: top level must be an object", .{});
    const root = try b.infer(v, "$");
    try layout(arena, root);
    var aw: std.Io.Writer.Allocating = .init(arena);
    signature(&aw.writer, root) catch return error.OutOfMemory;
    const sig = aw.written();
    return .{ .{ .root = root, .sig = sig, .id = hash.schemaId(sig) }, v };
}

fn buildBlob(gpa: Allocator, arena: Allocator, shape: Shape, v: json.Value) GenError![]align(8) u8 {
    const data_end = header_size + shape.root.size;
    const data = try arena.alloc(u8, data_end);
    @memset(data, 0);
    var pool: Pool = .{};
    try writeValue(arena, &pool, shape.root, v, data, header_size);
    const pool_off = blob.alignUp(data_end, 8);
    const total = pool_off + pool.bytes.items.len;
    if (total > std.math.maxInt(u32)) return error.CapacityExceeded;
    const out = try gpa.alignedAlloc(u8, .@"8", total);
    @memset(out, 0);
    @memcpy(out[0..data_end], data);
    @memcpy(out[0..4], &magic);
    std.mem.writeInt(u16, out[4..6], 1, .little);
    std.mem.writeInt(u16, out[6..8], header_size, .little);
    blob.wr64(out, 16, shape.id);
    blob.wr32(out, 24, @intCast(total));
    blob.wr32(out, 28, @intCast(data_end));
    blob.wr32(out, 32, @intCast(pool_off));
    blob.wr32(out, 36, @intCast(pool.bytes.items.len));
    @memcpy(out[pool_off..][0..pool.bytes.items.len], pool.bytes.items);
    blob.wr64(out, 8, blob.contentHash(out));
    return out;
}

/// Value-only re-bake: infers the shape from `source_json`, requires it to equal `expected_shape_id` (the
/// `shape_id` in the generated file), and returns the new blob. A shape change fails with `SchemaMismatch`:
/// regenerate with `generate`.
pub fn bakeBlob(allocator: Allocator, source_json: []const u8, expected_shape_id: ?u64, detail: *ErrorDetail) GenError![]align(8) u8 {
    return bakeBlobWith(allocator, source_json, expected_shape_id, .{}, detail);
}

pub fn bakeBlobWith(allocator: Allocator, source_json: []const u8, expected_shape_id: ?u64, options: Options, detail: *ErrorDetail) GenError![]align(8) u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const shape, const v = try parseShape(arena, source_json, options, detail);
    if (expected_shape_id) |e| if (e != shape.id) {
        detail.set("constants shape changed (id {x}, generated code has {x}): regenerate the accessors", .{ shape.id, e });
        return error.SchemaMismatch;
    };
    return buildBlob(allocator, arena, shape, v);
}

/// Shape id of `source_json` without building anything.
pub fn shapeId(allocator: Allocator, source_json: []const u8, detail: *ErrorDetail) GenError!u64 {
    return shapeIdWith(allocator, source_json, .{}, detail);
}

pub fn shapeIdWith(allocator: Allocator, source_json: []const u8, options: Options, detail: *ErrorDetail) GenError!u64 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const shape, _ = try parseShape(arena_state.allocator(), source_json, options, detail);
    return shape.id;
}

// --- header-level helpers shared with the registry ---------------------------------------------------------

/// Header check for the registry and LiveApply: magic, version, sizes, content hash. Shape is not known here.
pub fn validate(bytes: []const u8, detail: *ErrorDetail) @import("table.zig").LoadError!void {
    if (@intFromPtr(bytes.ptr) % 8 != 0) {
        detail.set("constants blob is not 8-byte aligned", .{});
        return error.InvalidArgument;
    }
    if (bytes.len < header_size or !std.mem.eql(u8, bytes[0..4], &magic)) {
        detail.set("bad constants header", .{});
        return error.CorruptData;
    }
    if (std.mem.readInt(u16, bytes[4..6], .little) != 1) return error.VersionMismatch;
    const total = blob.rd32(bytes, 24);
    const data_end = blob.rd32(bytes, 28);
    const pool_off = blob.rd32(bytes, 32);
    const pool_len = blob.rd32(bytes, 36);
    if (total != bytes.len or data_end < header_size or data_end > pool_off or @as(u64, pool_off) + pool_len != total) {
        detail.set("constants sizes are inconsistent", .{});
        return error.CorruptData;
    }
    if (blob.contentHash(bytes) != blob.rd64(bytes, 8)) {
        detail.set("constants content hash mismatch", .{});
        return error.CorruptData;
    }
}

pub fn inspect(bytes: []const u8) error{CorruptData}!blob.Info {
    if (bytes.len < header_size or !std.mem.eql(u8, bytes[0..4], &magic)) return error.CorruptData;
    return .{ .schema_id = blob.rd64(bytes, 16), .content_hash = blob.rd64(bytes, 8) };
}

// --- code generation ---------------------------------------------------------------------------------------

const GenErr = Allocator.Error || std.Io.Writer.Error;

const Gen = struct {
    w: *std.Io.Writer,
    arena: Allocator,
    names: std.StringHashMapUnmanaged(void) = .empty,

    fn typeName(self: *Gen, path: []const u8) GenErr![]const u8 {
        const buf = try self.arena.alloc(u8, path.len);
        for (path, buf) |c, *o| o.* = if (std.ascii.isAlphanumeric(c)) c else '_';
        var name: []const u8 = buf;
        var n: usize = 1;
        while (self.names.contains(name)) : (n += 1) name = try std.fmt.allocPrint(self.arena, "{s}_{d}", .{ buf, n });
        try self.names.put(self.arena, name, {});
        return name;
    }

    /// Zig return type of an accessor for `n`; composite types are emitted first.
    fn retType(self: *Gen, n: *const Node, path: []const u8) GenErr![]const u8 {
        return switch (n.kind) {
            .i32 => "i32",
            .i64 => "i64",
            .f32 => "f32",
            .f64 => "f64",
            .bool => "bool",
            .str => "[]const u8",
            .object => try self.emitObject(n, path),
            .array => try self.emitArray(n, path),
        };
    }

    fn access(self: *Gen, n: *const Node, ty: []const u8, off_expr: []const u8) GenErr!void {
        switch (n.kind) {
            .i32, .i64, .f32, .f64, .bool => try self.w.print("self._c.read({s}, {s})", .{ ty, off_expr }),
            .str => try self.w.print("self._c.readStr({s})", .{off_expr}),
            .object, .array => try self.w.print("{s}{{ ._c = self._c, ._off = {s} }}", .{ ty, off_expr }),
        }
    }

    fn emitObject(self: *Gen, n: *const Node, path: []const u8) GenErr![]const u8 {
        const name = try self.typeName(path);
        var types = try self.arena.alloc([]const u8, n.fields.len);
        for (n.names, n.fields, types[0..], 0..) |fname, f, *t, i| {
            _ = i;
            t.* = try self.retType(f, try std.fmt.allocPrint(self.arena, "{s}_{s}", .{ path, fname }));
        }
        try self.w.print("pub const {s} = struct {{\n    _c: Constants,\n    _off: u32,\n", .{name});
        for (n.names, n.fields, n.rel, types) |fname, f, r, t| {
            try self.w.print("\n    pub fn {f}(self: {s}) {s} {{\n        return ", .{ std.zig.fmtId(fname), name, t });
            try self.access(f, t, try std.fmt.allocPrint(self.arena, "self._off + {d}", .{r}));
            try self.w.writeAll(";\n    }\n");
        }
        try self.w.writeAll("};\n\n");
        return name;
    }

    fn emitArray(self: *Gen, n: *const Node, path: []const u8) GenErr![]const u8 {
        const name = try self.typeName(path);
        const e = n.elem.?;
        const t = try self.retType(e, try std.fmt.allocPrint(self.arena, "{s}_elem", .{path}));
        try self.w.print(
            "pub const {s} = struct {{\n    _c: Constants,\n    _off: u32,\n\n    pub const len = {d};\n\n    pub fn at(self: {s}, rank: usize) {s} {{\n        std.debug.assert(rank < len);\n        return ",
            .{ name, n.len, name, t },
        );
        try self.access(e, t, try std.fmt.allocPrint(self.arena, "self._off + @as(u32, @intCast(rank)) * {d}", .{n.stride}));
        try self.w.writeAll(";\n    }\n};\n\n");
        return name;
    }
};

const prelude =
    \\const std = @import("std");
    \\
    \\/// Hash of the shape below. A blob baked for another shape fails `Constants.load` with `SchemaMismatch`.
    \\pub const shape_id: u64 = 0x{x};
    \\
    \\const data_end: u32 = {d};
    \\
    \\pub const Constants = struct {{
    \\    bytes: []const u8,
    \\
    \\    pub const LoadError = error{{ CorruptData, SchemaMismatch, VersionMismatch }};
    \\
    \\    /// Checks header, shape and content hash. `bytes` must stay alive and unmoved while the handle is used.
    \\    pub fn load(bytes: []const u8) LoadError!Constants {{
    \\        if (bytes.len < 40 or !std.mem.eql(u8, bytes[0..4], "GKCN")) return error.CorruptData;
    \\        if (std.mem.readInt(u16, bytes[4..6], .little) != 1) return error.VersionMismatch;
    \\        if (std.mem.readInt(u32, bytes[24..28], .little) != bytes.len) return error.CorruptData;
    \\        if (std.mem.readInt(u64, bytes[16..24], .little) != shape_id) return error.SchemaMismatch;
    \\        if (std.mem.readInt(u32, bytes[28..32], .little) != data_end) return error.CorruptData;
    \\        const pool_off = std.mem.readInt(u32, bytes[32..36], .little);
    \\        const pool_len = std.mem.readInt(u32, bytes[36..40], .little);
    \\        if (pool_off < data_end or @as(u64, pool_off) + pool_len != bytes.len) return error.CorruptData;
    \\        if (std.hash.XxHash3.hash(0, bytes[16..]) != std.mem.readInt(u64, bytes[8..16], .little)) return error.CorruptData;
    \\        return .{{ .bytes = bytes }};
    \\    }}
    \\
    \\    pub fn contentVersion(self: Constants) u64 {{
    \\        return std.mem.readInt(u64, self.bytes[8..16], .little);
    \\    }}
    \\
    \\    pub fn root(self: Constants) {s} {{
    \\        return .{{ ._c = self, ._off = 40 }};
    \\    }}
    \\
    \\    fn read(self: Constants, comptime T: type, off: usize) T {{
    \\        const n = @sizeOf(T);
    \\        return switch (@typeInfo(T)) {{
    \\            .int => std.mem.readInt(T, self.bytes[off..][0..n], .little),
    \\            .float => |f| @as(T, @bitCast(std.mem.readInt(@Int(.unsigned, f.bits), self.bytes[off..][0..n], .little))),
    \\            .bool => self.bytes[off] != 0,
    \\            else => @compileError("unsupported constant type"),
    \\        }};
    \\    }}
    \\
    \\    fn readStr(self: Constants, off: usize) []const u8 {{
    \\        const s = std.mem.readInt(u32, self.bytes[off..][0..4], .little);
    \\        const l = std.mem.readInt(u32, self.bytes[off + 4 ..][0..4], .little);
    \\        const pool_off = std.mem.readInt(u32, self.bytes[32..36], .little);
    \\        const pool_len = std.mem.readInt(u32, self.bytes[36..40], .little);
    \\        if (@as(u64, s) + l > pool_len) return "";
    \\        return self.bytes[pool_off + s ..][0..l];
    \\    }}
    \\}};
    \\
    \\
;

/// Generates the accessors (`source`) and the value blob from one constants JSON. `source_name` appears in the
/// header comment only.
pub fn generate(allocator: Allocator, source_json: []const u8, source_name: []const u8, detail: *ErrorDetail) GenError!Generated {
    return generateWith(allocator, source_json, source_name, .{}, detail);
}

pub fn generateWith(allocator: Allocator, source_json: []const u8, source_name: []const u8, options: Options, detail: *ErrorDetail) GenError!Generated {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const shape, const v = try parseShape(arena, source_json, options, detail);

    // Types first (into a side buffer), because the prelude names the root type.
    var types: std.Io.Writer.Allocating = .init(arena);
    var g: Gen = .{ .w = &types.writer, .arena = arena };
    const root_name = g.emitObject(shape.root, "Root") catch return error.OutOfMemory;

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    w.print("// Generated by gk-bake from {s}; do not edit.\n// Shape: {s}\n", .{ source_name, shape.sig }) catch return error.OutOfMemory;
    w.print(prelude, .{ shape.id, header_size + shape.root.size, root_name }) catch return error.OutOfMemory;
    w.writeAll(types.written()) catch return error.OutOfMemory;
    const src = try out.toOwnedSlice();
    errdefer allocator.free(src);
    const b = try buildBlob(allocator, arena, shape, v);
    return .{ .source = src, .blob = b, .shape_id = shape.id };
}

test "generate, shape stability and errors" {
    const a = std.testing.allocator;
    var d: ErrorDetail = .{};
    const src =
        \\{"Engine":{"TickHz":30,"Name":"core"},"Rates":[0.5,1,2],"Skills":[{"Power":3,"Tag":"a"},{"Power":5,"Tag":"b"}],"On":true}
    ;
    const g = try generate(a, src, "test.json", &d);
    defer g.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, g.source, "pub fn TickHz(self: Root_Engine) i32") != null);
    try std.testing.expect(std.mem.indexOf(u8, g.source, "pub const len = 3;") != null);
    try validate(g.blob, &d);

    // value edit: same shape id, blob differs, no code change
    const edited = try bakeBlob(a,
        \\{"Engine":{"TickHz":60,"Name":"core"},"Rates":[0.5,1,2],"Skills":[{"Power":3,"Tag":"a"},{"Power":5,"Tag":"b"}],"On":true}
    , g.shape_id, &d);
    defer a.free(edited);
    try std.testing.expect(!std.mem.eql(u8, edited, g.blob));
    const g2 = try generate(a,
        \\{"Engine":{"TickHz":60,"Name":"core"},"Rates":[0.5,1,2],"Skills":[{"Power":3,"Tag":"a"},{"Power":5,"Tag":"b"}],"On":true}
    , "test.json", &d);
    defer g2.deinit(a);
    try std.testing.expectEqualStrings(g.source, g2.source);
    try std.testing.expectEqualSlices(u8, edited, g2.blob);

    // shape change is refused by the re-bake path
    try std.testing.expectError(error.SchemaMismatch, bakeBlob(a, "{\"Engine\":{\"TickHz\":30.5}}", g.shape_id, &d));
    try std.testing.expect(std.mem.indexOf(u8, d.message(), "regenerate") != null);

    try std.testing.expectError(error.InvalidArgument, generate(a, "{\"A\":[]}", "x", &d));
    try std.testing.expectError(error.InvalidArgument, generate(a, "{\"A\":[1,\"x\"]}", "x", &d));
    try std.testing.expectError(error.InvalidArgument, generate(a, "{\"A\":[{\"x\":1},{\"y\":1}]}", "x", &d));
    try std.testing.expectError(error.InvalidArgument, generate(a, "[1]", "x", &d));
}

test "f32 constants use source precision and keep a separate shape" {
    const a = std.testing.allocator;
    var d: ErrorDetail = .{};
    // Just above an f32 midpoint. An intermediate f64 would round back to the midpoint.
    const source =
        \\{"Rate":1.00000005960464477540000000000001,"Rates":[0.5,2],"Count":3}
    ;
    const opts: Options = .{ .float_type = .f32 };
    const g = try generateWith(a, source, "rates.json", opts, &d);
    defer g.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, g.source, "pub fn Rate(self: Root) f32") != null);
    try std.testing.expect(std.mem.indexOf(u8, g.source, "pub fn at(self: Root_Rates, rank: usize) f32") != null);
    try std.testing.expect(std.mem.indexOf(u8, g.source, "pub fn Count(self: Root) i32") != null);
    try std.testing.expectEqual(@as(u32, 0x3f800001), blob.rd32(g.blob, header_size));
    try std.testing.expectEqual(@as(f32, 0.5), @as(f32, @bitCast(blob.rd32(g.blob, header_size + 4))));
    try std.testing.expectEqual(@as(f32, 2), @as(f32, @bitCast(blob.rd32(g.blob, header_size + 8))));
    try std.testing.expectEqual(g.shape_id, try shapeIdWith(a, source, opts, &d));
    try std.testing.expect(g.shape_id != try shapeId(a, source, &d));
    try std.testing.expectError(error.SchemaMismatch, bakeBlob(a, source, g.shape_id, &d));
    const rebaked = try bakeBlobWith(a, source, g.shape_id, opts, &d);
    defer a.free(rebaked);
    try std.testing.expectEqualSlices(u8, g.blob, rebaked);
    try std.testing.expectError(error.InvalidArgument, generateWith(a, "{\"Rate\":1e39}", "rates.json", opts, &d));
    try std.testing.expectEqualStrings("$.Rate: number out of f32 range", d.message());
}
