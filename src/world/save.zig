//! World saves (E6): the fields a World marks with `pub const save` as one canonical JSON value, the `world` module of
//! a `gk_save` envelope (docs/formats/world-save.md). Pure: no I/O, and `write` allocates nothing.
//!
//! ```zig
//! pub const World = struct {
//!     pub const save = .{ .battle, .units };   // or `.all`
//!     battle: Battle = .{}, units: Table(Unit, 512) = .{},
//!     flow: FlowField = .{},                  // derived: not saved, rebuilt after a load
//! };
//! pub const Unit = struct {
//!     pub const save_skip = .{.path_cache};
//!     hp: u16 = 10, path_cache: [16]Vec2 = @splat(.{}),
//! };
//! ```
//!
//! Values take the JSON form of `gk_world.path` `get`: enums and flags by name, unions as `{tag,value}`, ids as
//! `{index,generation}` (`null` for none), floats in shortest round-trip form with `"nan"`, `"inf"`, `"-inf"` as
//! strings, integers as exact decimals. A Table is `{len,free,gen,rows}`, a List the array of its rows. Capacity is
//! not saved. `apply` matches by name like a snapshot restore and follows the type, never the input.
//!
//! GKIT-D109: release builds keep the saved view's field and variant names. They are the keys of the format, so a
//! future name-hardening build option (H3) must leave them in the binary; `key` is the one place they are written.

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const registry = @import("registry.zig");
const codec = @import("codec.zig");
const memory = @import("memory.zig");
const schema = @import("schema.zig");
const table = @import("table.zig");

pub const OnFieldError = codec.OnFieldError;
pub const Report = schema.Report;

pub const ApplyOptions = struct {
    /// `.default`: a field that cannot migrate keeps the value it held before the load (the World's `start` value, a
    /// row field's default) and is listed in `report.reset`, instead of failing the load.
    on_field_error: OnFieldError = .fail,
};

/// `CorruptData`: the data is damaged (a wrong container shape, a free slot out of range or listed twice, a
/// generation of 0, a row count that disagrees with `len`). The others are migration failures, as in a snapshot
/// restore: under `on_field_error = .default` they reset the field instead.
pub const ApplyError = error{ CorruptData, TypeChanged, OutOfRange, UnknownVariant, CapacityExceeded, OutOfMemory };

// -- marks ----------------------------------------------------------------------------------------------------------

fn ownerName(comptime T: type) []const u8 {
    return registry.shortName(@typeName(T));
}

/// The names of a `save` / `save_skip` tuple, each checked to be a runtime field of `T`.
fn markList(comptime T: type, comptime decl: []const u8) []const []const u8 {
    comptime {
        const marks = @field(T, decl);
        const where = ownerName(T) ++ "." ++ decl;
        const M = @TypeOf(marks);
        if (@typeInfo(M) != .@"struct") @compileError("gk_world.save: " ++ where ++ " must be a tuple of field names, like `.{ .a, .b }`");
        const s = @typeInfo(T).@"struct";
        var out: []const []const u8 = &.{};
        for (@typeInfo(M).@"struct".field_names) |fname| {
            const m = @field(marks, fname);
            const name: []const u8 = switch (@typeInfo(@TypeOf(m))) {
                .enum_literal => @tagName(m),
                .pointer => m,
                else => @compileError("gk_world.save: " ++ where ++ " must list field names, like `.{ .a, .b }`"),
            };
            const known = for (s.field_names, s.field_attrs) |n, attr| {
                if (!attr.@"comptime" and std.mem.eql(u8, n, name)) break true;
            } else false;
            if (!known) @compileError("gk_world.save: " ++ where ++ " names `" ++ name ++ "`, which is not a field of " ++ ownerName(T));
            for (out) |prev| if (std.mem.eql(u8, prev, name)) @compileError("gk_world.save: " ++ where ++ " names `" ++ name ++ "` twice");
            out = out ++ [_][]const u8{name};
        }
        return out;
    }
}

fn listed(comptime names: []const []const u8, comptime name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// The fields of struct `T` in the saved view, in declaration order. `root`: `T` is the World, which names them in
/// `save`; a nested struct saves every field except those in its `save_skip` (and a flags set its padding).
fn savedNames(comptime T: type, comptime root: bool) []const []const u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        const s = @typeInfo(T).@"struct";
        var pick: ?[]const []const u8 = null; // root: the kept names
        var skip: []const []const u8 = &.{};
        if (root) {
            if (!@hasDecl(T, "save")) @compileError("gk_world.save: " ++ ownerName(T) ++ " has no `pub const save`: mark the fields a save keeps, like `pub const save = .{ .battle, .units };` or `pub const save = .all;`");
            if (@hasDecl(T, "save_skip")) @compileError("gk_world.save: " ++ ownerName(T) ++ ".save_skip: the World lists what it saves in `save`; save_skip goes on nested types");
            if (@typeInfo(@TypeOf(T.save)) == .enum_literal) {
                if (T.save != .all) @compileError("gk_world.save: " ++ ownerName(T) ++ ".save must be `.all` or a tuple of field names");
            } else pick = markList(T, "save");
        } else if (@hasDecl(T, "save_skip")) skip = markList(T, "save_skip");
        const flags = registry.isFlags(T);
        var out: []const []const u8 = &.{};
        for (s.field_names, s.field_attrs) |name, attr| {
            if (attr.@"comptime") continue;
            if (flags and name[0] == '_') continue;
            if (pick) |p| if (!listed(p, name)) continue;
            if (listed(skip, name)) continue;
            out = out ++ [_][]const u8{name};
        }
        return out;
    }
}

const IdUse = struct { T: type, path: []const u8 };

const View = struct {
    seen: []const type = &.{},
    tables: []const type = &.{},
    ids: []const IdUse = &.{},
};

/// Walk the saved view of `T` once per type: check every `save_skip`, collect the tables and the id types.
fn collect(comptime T: type, comptime path: []const u8, comptime v: *View) void {
    switch (@typeInfo(T)) {
        .array => |a| collect(a.child, path ++ "[]", v),
        .optional => |o| collect(o.child, path ++ ".?", v),
        .vector => {},
        .@"struct" => {
            if (registry.isTable(T)) {
                v.tables = v.tables ++ [_]type{T};
                return collect(T.Item, path ++ "." ++ ownerName(T.Item), v);
            }
            if (registry.isContainer(T)) return collect(T.Item, path ++ "." ++ ownerName(T.Item), v);
            if (registry.isId(T)) {
                v.ids = v.ids ++ [_]IdUse{.{ .T = T, .path = path }};
                return;
            }
            if (registry.isText(T)) return;
            for (v.seen) |s| if (s == T) return;
            v.seen = v.seen ++ [_]type{T};
            for (savedNames(T, false)) |name| collect(@FieldType(T, name), path ++ "." ++ name, v);
        },
        .@"union" => |u| {
            if (@hasDecl(T, "save_skip")) @compileError("gk_world.save: " ++ path ++ ": save_skip goes on a struct, not on the union " ++ ownerName(T));
            for (v.seen) |s| if (s == T) return;
            v.seen = v.seen ++ [_]type{T};
            for (u.field_names, u.field_types) |name, FT| collect(FT, path ++ "." ++ name, v);
        },
        else => {},
    }
}

/// The compile-time checks of the save API: the World is valid, marks its saved fields, every `save_skip` names
/// fields, and every saved id belongs to a saved table.
fn check(comptime World: type) void {
    comptime {
        @setEvalBranchQuota(1_000_000);
        registry.validate(World);
        const root = ownerName(World);
        var v: View = .{};
        for (savedNames(World, true)) |name| collect(@FieldType(World, name), root ++ "." ++ name, &v);
        for (v.ids) |use| {
            const kept = for (v.tables) |Tab| {
                if (Tab.Id == use.T) break true;
            } else false;
            if (!kept) @compileError("gk_world.save: " ++ use.path ++ " holds an id of a table the save does not keep (" ++ @typeName(use.T) ++ "): save that table too, or skip the field with save_skip");
        }
    }
}

// -- signature ------------------------------------------------------------------------------------------------------

fn sig(comptime T: type, comptime root: bool) []const u8 {
    @setEvalBranchQuota(1_000_000);
    switch (@typeInfo(T)) {
        .@"struct" => {
            if (registry.isContainer(T)) return (if (registry.isTable(T)) "table" else "list") ++ sig(T.Item, false);
            if (registry.isText(T) or registry.isId(T)) return registry.signature(T);
            comptime var out: []const u8 = "{";
            inline for (comptime savedNames(T, root), 0..) |name, i| {
                out = out ++ (if (i > 0) ";" else "") ++ name ++ ":" ++ sig(@FieldType(T, name), false);
            }
            return out ++ "}";
        },
        .optional => |o| return "?" ++ sig(o.child, false),
        .array => |a| return std.fmt.comptimePrint("[{d}]", .{a.len}) ++ sig(a.child, false),
        .@"union" => |u| {
            comptime var out: []const u8 = "union(" ++ registry.signature(u.tag_type.?) ++ "){";
            inline for (u.field_names, u.field_types, 0..) |name, FT, i| {
                out = out ++ (if (i > 0) ";" else "") ++ name ++ ":" ++ sig(FT, false);
            }
            return out ++ "}";
        },
        else => return registry.signature(T),
    }
}

/// The layout signature of the saved view: `registry.signature`'s text over the fields `save` keeps, without the
/// `save_skip` ones. The `world` module's shape lock holds it.
pub fn signature(comptime World: type) []const u8 {
    const text = comptime blk: {
        check(World);
        const t = sig(World, true);
        const a: [t.len]u8 = t[0..t.len].*;
        break :blk a;
    };
    return &text;
}

/// The saved field names of `World` in declaration order.
pub fn fields(comptime World: type) []const []const u8 {
    const names = comptime blk: {
        check(World);
        const n = savedNames(World, true);
        var a: [n.len][]const u8 = undefined;
        for (n, 0..) |x, i| a[i] = x;
        break :blk a;
    };
    return &names;
}

/// How many JSON levels (objects and arrays) the saved view of `World` nests, the World's own object included. The
/// save envelope bounds it (`gk_save.WorldModule` checks it at compile time).
pub fn depth(comptime World: type) usize {
    const n = comptime blk: {
        check(World);
        break :blk nest(World, true);
    };
    return n;
}

fn nest(comptime T: type, comptime root: bool) usize {
    @setEvalBranchQuota(1_000_000);
    switch (@typeInfo(T)) {
        .@"struct" => {
            if (registry.isTable(T)) return 2 + nest(T.Item, false); // {len, free, gen, rows: [row]}
            if (registry.isContainer(T)) return 1 + nest(T.Item, false);
            if (registry.isText(T)) return 0;
            if (registry.isId(T)) return 1;
            var most: usize = 0;
            for (savedNames(T, root)) |name| most = @max(most, nest(@FieldType(T, name), false));
            return 1 + most;
        },
        .optional => |o| return nest(o.child, false),
        .array => |a| return 1 + nest(a.child, false),
        .vector => |v| return 1 + nest(v.child, false),
        .@"union" => |u| {
            var most: usize = 0;
            for (u.field_types) |FT| most = @max(most, nest(FT, false));
            return 1 + most;
        },
        else => return 0,
    }
}

// -- write ----------------------------------------------------------------------------------------------------------

/// A JSON object key: the field or variant name itself. GKIT-D109: kept in release builds.
inline fn key(comptime name: []const u8) []const u8 {
    comptime plainName(name);
    return "\"" ++ name ++ "\":";
}

/// Names are written into JSON as they are: one that would need escaping (`@"a\"b"`) is a compile error.
fn plainName(comptime name: []const u8) void {
    for (name) |c| if (c == '"' or c == '\\' or c < 0x20)
        @compileError("gk_world.save: the name `" ++ name ++ "` needs JSON escaping; rename it");
}

/// The saved view of `world` (a pointer to a World) as one minified JSON object, fields in declaration order: the
/// same World gives the same bytes. Allocates nothing; the only failure is the writer's.
pub fn write(world: anytype, w: *Writer) Writer.Error!void {
    const World = @typeInfo(@TypeOf(world)).pointer.child;
    comptime check(World);
    try writeStruct(World, true, world, w);
}

fn writeStruct(comptime T: type, comptime root: bool, v: *const T, w: *Writer) Writer.Error!void {
    const is_packed = comptime @typeInfo(T).@"struct".layout == .@"packed";
    try w.writeByte('{');
    inline for (comptime savedNames(T, root), 0..) |name, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll(comptime key(name));
        const FT = @FieldType(T, name);
        if (comptime is_packed) {
            const local: FT = @field(v.*, name);
            try writeValue(FT, &local, w);
        } else try writeValue(FT, &@field(v.*, name), w);
    }
    try w.writeByte('}');
}

fn writeValue(comptime T: type, v: *const T, w: *Writer) Writer.Error!void {
    codec.assertValid(T, v);
    switch (@typeInfo(T)) {
        .void => try w.writeAll("null"),
        .bool => try w.writeAll(if (v.*) "true" else "false"),
        .int => try w.print("{d}", .{v.*}),
        // NaN keeps its sign (x86's `0.0 / 0.0` is negative) but not its payload: it loads as the quiet NaN.
        .float => if (std.math.isFinite(v.*)) try w.print("{d}", .{v.*}) else if (std.math.isNan(v.*))
            try w.writeAll(if (std.math.signbit(v.*)) "\"-nan\"" else "\"nan\"")
        else
            try w.writeAll(if (v.* > 0) "\"inf\"" else "\"-inf\""),
        .@"enum" => {
            comptime for (@typeInfo(T).@"enum".field_names) |n| plainName(n);
            if (std.enums.tagName(T, v.*)) |name| {
                try w.writeByte('"');
                try w.writeAll(name);
                try w.writeByte('"');
            } else try w.print("{d}", .{@intFromEnum(v.*)});
        },
        .vector => |vec| {
            try w.writeByte('[');
            inline for (0..vec.len) |i| {
                if (i != 0) try w.writeByte(',');
                const e: vec.child = v.*[i];
                try writeValue(vec.child, &e, w);
            }
            try w.writeByte(']');
        },
        .array => |a| {
            try w.writeByte('[');
            for (v, 0..) |*e, i| {
                if (i != 0) try w.writeByte(',');
                try writeValue(a.child, e, w);
            }
            try w.writeByte(']');
        },
        .optional => |o| if (v.*) |*p| {
            // `null` is an absent optional: a present none id is written in full so it loads back present.
            if (comptime registry.isId(o.child)) {
                if (p.isNone()) return w.print("{{\"index\":{d},\"generation\":{d}}}", .{ p.index, p.generation });
            }
            try writeValue(o.child, p, w);
        } else try w.writeAll("null"),
        .@"struct" => {
            if (comptime registry.isTable(T)) return writeTable(T, v, w);
            if (comptime registry.isContainer(T)) return writeList(T, v, w);
            if (comptime registry.isText(T)) return writeText(v.slice(), w);
            if (comptime registry.isId(T)) {
                if (v.isNone()) return w.writeAll("null");
                return w.print("{{\"index\":{d},\"generation\":{d}}}", .{ v.index, v.generation });
            }
            try writeStruct(T, false, v, w);
        },
        .@"union" => switch (v.*) {
            inline else => |*payload, tag| {
                comptime plainName(@tagName(tag));
                try w.writeAll("{\"tag\":\"" ++ @tagName(tag) ++ "\"");
                if (comptime @TypeOf(payload.*) != void) {
                    try w.writeAll(",\"value\":");
                    try writeValue(@TypeOf(payload.*), payload, w);
                }
                try w.writeByte('}');
            },
        },
        else => @compileError("gk_world.save: unsupported type " ++ @typeName(T)),
    }
}

/// Text is saved as a JSON string; a byte that is not part of valid UTF-8 is written as U+FFFD.
fn writeText(s: []const u8, w: *Writer) Writer.Error!void {
    try w.writeByte('"');
    var i: usize = 0;
    var run: usize = 0;
    while (i < s.len) {
        const n: usize = blk: {
            const n = std.unicode.utf8ByteSequenceLength(s[i]) catch break :blk 0;
            if (n > s.len - i) break :blk 0;
            _ = std.unicode.utf8Decode(s[i..][0..n]) catch break :blk 0;
            break :blk n;
        };
        if (n != 0) {
            i += n;
            continue;
        }
        try json.Stringify.encodeJsonStringChars(s[run..i], .{}, w);
        try w.writeAll("\\ufffd");
        i += 1;
        run = i;
    }
    try json.Stringify.encodeJsonStringChars(s[run..], .{}, w);
    try w.writeByte('"');
}

fn writeTable(comptime Tab: type, t: *const Tab, w: *Writer) Writer.Error!void {
    try w.print("{{\"len\":{d},\"free\":[", .{t.len});
    var f = t.free_head;
    var first = true;
    while (f != table.none_index) : (f = t.nextFree(f)) {
        if (!first) try w.writeByte(',');
        first = false;
        try w.print("{d}", .{f});
    }
    try w.writeAll("],\"gen\":[");
    for (t.generations(), 0..) |g, i| {
        if (i != 0) try w.writeByte(',');
        try w.print("{d}", .{g});
    }
    try w.writeAll("],\"rows\":[");
    first = true;
    var i: u32 = 0;
    while (i < t.len) : (i += 1) {
        if (t.idAt(i) == null) continue;
        if (!first) try w.writeByte(',');
        first = false;
        const row = t.store.read(i);
        try writeStruct(Tab.Item, false, &row, w);
    }
    try w.writeAll("]}");
}

fn writeList(comptime L: type, l: *const L, w: *Writer) Writer.Error!void {
    try w.writeByte('[');
    var i: u32 = 0;
    while (i < l.n) : (i += 1) {
        if (i != 0) try w.writeByte(',');
        const row = l.store.read(i);
        try writeValue(L.Item, &row, w);
    }
    try w.writeByte(']');
}

// -- apply ----------------------------------------------------------------------------------------------------------

const Ctx = struct {
    gpa: Allocator,
    report: *Report,
    on_field_error: OnFieldError,
    /// Under `.default`, the entry values of members over 256 bytes, as a stack (see `guarded`).
    saved: std.ArrayList(u8) = .empty,

    fn fail(c: *Ctx, comptime path: []const u8, err: ApplyError) ApplyError {
        if (c.report.failed_len == 0) {
            const n = @min(path.len, c.report.failed.len);
            @memcpy(c.report.failed[0..n], path[0..n]);
            c.report.failed_len = n;
        }
        return err;
    }
};

/// Add `path` to `list` once.
fn note(list: *schema.PathList, path: []const u8) void {
    if (!list.contains(path)) list.add(path);
}

fn isMigration(err: ApplyError) bool {
    return switch (err) {
        error.TypeChanged, error.OutOfRange, error.UnknownVariant, error.CapacityExceeded => true,
        error.CorruptData, error.OutOfMemory => false,
    };
}

fn oldName(comptime T: type, comptime field: []const u8) ?[]const u8 {
    if (@hasDecl(T, "renamed") and @hasField(@TypeOf(T.renamed), field)) return @field(T.renamed, field);
    return null;
}

/// Apply the saved view in `data` (the `world` module's data) to `world`, matched by name. All or nothing: the load
/// works on a scratch copy of `world` (`memory.copy`, so it starts from the live World's values and capacities) and
/// swaps it in only on success; on any error `world` is unchanged. Whatever `data` lacks keeps the live value (the
/// World's `start` value, GKIT-D82); keys it has that the World does not are reported as dropped. `report` lists
/// what migration did and names the field that failed. `gpa` must be the World's allocator: the old runtime storage
/// is freed with it on success. Allocation is bounded by the live World (one scratch copy), never by `data`.
pub fn apply(gpa: Allocator, data: json.Value, world: anytype, report: *Report, opts: ApplyOptions) ApplyError!void {
    const World = @typeInfo(@TypeOf(world)).pointer.child;
    comptime check(World);
    report.* = .{};
    var ctx: Ctx = .{ .gpa = gpa, .report = report, .on_field_error = opts.on_field_error };
    defer ctx.saved.deinit(gpa);
    const root = comptime ownerName(World);
    if (data != .object) return ctx.fail(root, error.CorruptData);

    const scratch = try gpa.create(World);
    defer gpa.destroy(scratch);
    scratch.* = .{};
    var ok = false;
    defer if (!ok) memory.releaseRuntime(gpa, scratch);
    try memory.copy(gpa, scratch, world);

    try applyStruct(World, true, data, scratch, &ctx, root);

    memory.releaseRuntime(gpa, world);
    // A byte copy, not `world.* = scratch.*`: a Debug build copies an aggregate through a World-sized stack temporary.
    @memcpy(std.mem.asBytes(world), std.mem.asBytes(scratch));
    ok = true;
}

/// Apply `v` to `out`; under `.default` a migration error gives `out` back the value it held on entry and lists `path`
/// in `report.reset`. A value holding containers is never copied: it checks its own shape before it changes anything,
/// and its parts (struct members, array elements, rows) are guarded one by one, so a migration error reaching it has
/// left it unchanged.
fn guarded(comptime T: type, v: json.Value, out: *T, ctx: *Ctx, comptime path: []const u8) ApplyError!void {
    if (ctx.on_field_error == .fail) return applyValue(T, v, out, ctx, path);
    if (comptime registry.hasContainer(T)) {
        applyValue(T, v, out, ctx, path) catch |err| {
            if (!isMigration(err)) return err;
            note(&ctx.report.reset, path);
            ctx.report.failed_len = 0;
        };
        return;
    }
    const big = comptime @sizeOf(T) > 256;
    var small: if (big) void else T = undefined;
    _ = &small;
    // A big entry lives in `ctx.saved` at `at`; nested members may grow (move) that buffer, so it is addressed by offset.
    const at = ctx.saved.items.len;
    if (comptime big) try ctx.saved.appendSlice(ctx.gpa, std.mem.asBytes(out)) else @memcpy(std.mem.asBytes(&small), std.mem.asBytes(out));
    defer if (comptime big) ctx.saved.shrinkRetainingCapacity(at);
    applyValue(T, v, out, ctx, path) catch |err| {
        if (!isMigration(err)) return err;
        const entry: []const u8 = if (comptime big) ctx.saved.items[at..][0..@sizeOf(T)] else std.mem.asBytes(&small);
        @memcpy(std.mem.asBytes(out), entry);
        note(&ctx.report.reset, path);
        ctx.report.failed_len = 0;
    };
}

fn applyValue(comptime T: type, v: json.Value, out: *T, ctx: *Ctx, comptime path: []const u8) ApplyError!void {
    switch (@typeInfo(T)) {
        .void => {},
        .bool => out.* = switch (v) {
            .bool => |b| b,
            else => return ctx.fail(path, error.TypeChanged),
        },
        .int => out.* = try intOf(T, v, ctx, path),
        .float => out.* = try floatOf(T, v, ctx, path),
        .@"enum" => out.* = try enumOf(T, v, ctx, path),
        .vector => |vi| {
            const items = switch (v) {
                .array => |a| a.items,
                else => return ctx.fail(path, error.TypeChanged),
            };
            if (items.len != vi.len) return ctx.fail(path, error.TypeChanged);
            var arr: [vi.len]vi.child = out.*;
            for (&arr, items) |*e, item| try applyValue(vi.child, item, e, ctx, path ++ "[]");
            out.* = arr;
        },
        .array => |a| {
            const items = switch (v) {
                .array => |arr| arr.items,
                else => return ctx.fail(path, error.TypeChanged),
            };
            if (items.len > a.len) return ctx.fail(path, error.TypeChanged);
            // A shorter array keeps the live values past its end.
            for (out[0..items.len], items) |*e, item| try guarded(a.child, item, e, ctx, path ++ "[]");
        },
        .optional => |o| {
            if (v == .null) {
                if (comptime registry.hasContainer(o.child)) memory.releaseRuntime(ctx.gpa, out);
                out.* = null;
                return;
            }
            if (comptime registry.hasContainer(o.child)) {
                // In place, so its started containers keep their storage.
                if (out.*) |*cur| return applyValue(o.child, v, cur, ctx, path ++ ".?");
                var p: o.child = codec.defaultOf(o.child);
                errdefer memory.releaseRuntime(ctx.gpa, &p);
                try applyValue(o.child, v, &p, ctx, path ++ ".?");
                out.* = p;
                return;
            }
            var p: o.child = out.* orelse codec.defaultOf(o.child);
            try applyValue(o.child, v, &p, ctx, path ++ ".?");
            out.* = p;
        },
        .@"struct" => {
            if (comptime registry.isTable(T)) return applyTable(T, v, out, ctx, path);
            if (comptime registry.isContainer(T)) return applyList(T, v, out, ctx, path);
            if (comptime registry.isText(T)) {
                const s = switch (v) {
                    .string => |s| s,
                    else => return ctx.fail(path, error.TypeChanged),
                };
                out.set(s) catch return ctx.fail(path, error.OutOfRange);
                return;
            }
            if (comptime registry.isId(T)) return applyId(T, v, out, ctx, path);
            try applyStruct(T, false, v, out, ctx, path);
        },
        .@"union" => try applyUnion(T, v, out, ctx, path),
        else => @compileError("gk_world.save: unsupported type " ++ @typeName(T)),
    }
}

fn joinPath(buf: []u8, a: []const u8, b: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}.{s}", .{ a, b }) catch a;
}

fn applyStruct(comptime T: type, comptime root: bool, v: json.Value, out: *T, ctx: *Ctx, comptime path: []const u8) ApplyError!void {
    const obj = switch (v) {
        .object => |o| o,
        else => return ctx.fail(path, error.TypeChanged),
    };
    const names = comptime savedNames(T, root);
    const is_packed = comptime @typeInfo(T).@"struct".layout == .@"packed";
    var used: usize = 0;
    inline for (names) |name| {
        const FT = @FieldType(T, name);
        const fpath = path ++ "." ++ name;
        var item: ?json.Value = obj.get(name);
        if (item != null) {
            used += 1;
        } else if (comptime oldName(T, name)) |old| {
            if (obj.get(old)) |x| {
                item = x;
                used += 1;
                var tmp: [256]u8 = undefined;
                const pair = std.fmt.bufPrint(&tmp, "{s}.{s} -> {s}", .{ path, old, name }) catch fpath;
                note(&ctx.report.renamed, pair);
            }
        }
        if (item) |x| {
            if (comptime is_packed) {
                var tmp: FT = @field(out.*, name);
                try guarded(FT, x, &tmp, ctx, fpath);
                @field(out.*, name) = tmp;
            } else try guarded(FT, x, &@field(out.*, name), ctx, fpath);
        } else note(&ctx.report.added, fpath);
    }
    if (used != obj.count()) {
        // Keys that are neither a saved field nor the old name of one.
        var tmp: [192]u8 = undefined;
        for (obj.keys()) |k| {
            const known = inline for (names) |name| {
                if (std.mem.eql(u8, k, name)) break true;
                if (comptime oldName(T, name)) |old| if (std.mem.eql(u8, k, old)) break true;
            } else false;
            if (!known) note(&ctx.report.dropped, joinPath(&tmp, path, k));
        }
    }
}

fn applyUnion(comptime T: type, v: json.Value, out: *T, ctx: *Ctx, comptime path: []const u8) ApplyError!void {
    const u = @typeInfo(T).@"union";
    const Tag = u.tag_type.?;
    const obj = switch (v) {
        .object => |o| o,
        else => return ctx.fail(path, error.TypeChanged),
    };
    const tag = switch (obj.get("tag") orelse return ctx.fail(path, error.TypeChanged)) {
        .string => |s| s,
        else => return ctx.fail(path, error.TypeChanged),
    };
    const owns = comptime registry.hasContainer(T);
    inline for (u.field_names, u.field_types) |name, FT| {
        if (std.mem.eql(u8, tag, name)) {
            const vpath = path ++ "." ++ name;
            const same = std.meta.activeTag(out.*) == @field(Tag, name);
            if (comptime FT == void) {
                if (owns and !same) memory.releaseRuntime(ctx.gpa, out);
                out.* = @unionInit(T, name, {});
                return;
            }
            const pv = obj.get("value");
            if (comptime registry.hasContainer(FT)) {
                // The same variant is loaded in place, so its started containers keep their storage.
                if (same) {
                    if (pv) |x| try applyValue(FT, x, &@field(out.*, name), ctx, vpath);
                    return;
                }
                var p: FT = codec.defaultOf(FT);
                errdefer memory.releaseRuntime(ctx.gpa, &p);
                if (pv) |x| try applyValue(FT, x, &p, ctx, vpath);
                memory.releaseRuntime(ctx.gpa, out);
                out.* = @unionInit(T, name, p);
                return;
            }
            var p: FT = if (same) @field(out.*, name) else codec.defaultOf(FT);
            if (pv) |x| try applyValue(FT, x, &p, ctx, vpath);
            if (owns and !same) memory.releaseRuntime(ctx.gpa, out);
            out.* = @unionInit(T, name, p);
            return;
        }
    }
    return ctx.fail(path ++ ".?", error.UnknownVariant);
}

fn applyId(comptime T: type, v: json.Value, out: *T, ctx: *Ctx, comptime path: []const u8) ApplyError!void {
    switch (v) {
        .null => out.* = .{},
        .object => |o| {
            const index = o.get("index") orelse return ctx.fail(path, error.TypeChanged);
            const generation = o.get("generation") orelse return ctx.fail(path, error.TypeChanged);
            out.* = .{ .index = try intOf(u32, index, ctx, path ++ ".index"), .generation = try intOf(u32, generation, ctx, path ++ ".generation") };
        },
        else => return ctx.fail(path, error.TypeChanged),
    }
}

/// A whole float as an integer, listed as converted; `OutOfRange` when it has a fraction or is huge.
fn wholeOf(f: f64, ctx: *Ctx, comptime path: []const u8) ApplyError!i128 {
    if (!std.math.isFinite(f) or f != @trunc(f) or @abs(f) > 1e30) return ctx.fail(path, error.OutOfRange);
    note(&ctx.report.converted, path);
    return @intFromFloat(f);
}

fn intOf(comptime T: type, v: json.Value, ctx: *Ctx, comptime path: []const u8) ApplyError!T {
    const wide: i128 = switch (v) {
        .integer => |i| i,
        .number_string => |s| std.fmt.parseInt(i128, s, 10) catch blk: {
            const f = std.fmt.parseFloat(f64, s) catch return ctx.fail(path, error.TypeChanged);
            break :blk try wholeOf(f, ctx, path);
        },
        .float => |f| try wholeOf(f, ctx, path),
        else => return ctx.fail(path, error.TypeChanged),
    };
    return std.math.cast(T, wide) orelse ctx.fail(path, error.OutOfRange);
}

fn floatOf(comptime T: type, v: json.Value, ctx: *Ctx, comptime path: []const u8) ApplyError!T {
    switch (v) {
        .number_string => |s| {
            // Parsed at the target width, so the shortest form written for it reads back to the same bits.
            const f = std.fmt.parseFloat(T, s) catch return ctx.fail(path, error.TypeChanged);
            if (std.math.isInf(f)) return ctx.fail(path, error.OutOfRange);
            return f;
        },
        .integer, .float => {
            const f: f64 = if (v == .integer) @floatFromInt(v.integer) else v.float;
            if (std.math.isFinite(f) and @abs(f) > std.math.floatMax(T)) return ctx.fail(path, error.OutOfRange);
            return @floatCast(f);
        },
        .string => |s| {
            if (std.mem.eql(u8, s, "nan")) return std.math.nan(T);
            if (std.mem.eql(u8, s, "-nan")) return -std.math.nan(T);
            if (std.mem.eql(u8, s, "inf")) return std.math.inf(T);
            if (std.mem.eql(u8, s, "-inf")) return -std.math.inf(T);
            return ctx.fail(path, error.TypeChanged);
        },
        else => return ctx.fail(path, error.TypeChanged),
    }
}

fn enumOf(comptime T: type, v: json.Value, ctx: *Ctx, comptime path: []const u8) ApplyError!T {
    const e = @typeInfo(T).@"enum";
    switch (v) {
        .string => |s| return std.meta.stringToEnum(T, s) orelse ctx.fail(path ++ ".?", error.UnknownVariant),
        .integer, .number_string, .float => {
            // An unnamed value of a non-exhaustive enum, or a value the save wrote while the enum was one.
            const raw = try intOf(e.tag_type, v, ctx, path);
            if (e.mode == .exhaustive) return std.enums.fromInt(T, raw) orelse ctx.fail(path ++ ".?", error.UnknownVariant);
            return @enumFromInt(raw);
        },
        else => return ctx.fail(path, error.TypeChanged),
    }
}

/// A non-negative u32 count or slot in the data, null when it is not one.
fn countOf(v: json.Value) ?u32 {
    return switch (v) {
        .integer => |i| std.math.cast(u32, i),
        .number_string => |s| std.fmt.parseInt(u32, s, 10) catch null,
        else => null,
    };
}

fn arrayOf(v: ?json.Value) ?[]const json.Value {
    const x = v orelse return null;
    return switch (x) {
        .array => |a| a.items,
        else => null,
    };
}

fn applyTable(comptime Tab: type, v: json.Value, t: *Tab, ctx: *Ctx, comptime path: []const u8) ApplyError!void {
    const obj = switch (v) {
        .object => |o| o,
        else => return ctx.fail(path, error.TypeChanged),
    };
    const len = countOf(obj.get("len") orelse return ctx.fail(path, error.CorruptData)) orelse return ctx.fail(path, error.CorruptData);
    const free = arrayOf(obj.get("free")) orelse return ctx.fail(path, error.CorruptData);
    const gen = arrayOf(obj.get("gen")) orelse return ctx.fail(path, error.CorruptData);
    const rows = arrayOf(obj.get("rows")) orelse return ctx.fail(path, error.CorruptData);
    // Every count is checked before anything changes or any row is read.
    if (gen.len != len or free.len > len or rows.len != len - free.len) return ctx.fail(path, error.CorruptData);
    if (len > t.capacity()) return ctx.fail(path, error.CapacityExceeded);

    t.loadBegin(len);
    var slot_index: u32 = 0;
    for (gen) |g| {
        const n = countOf(g) orelse return ctx.fail(path, error.CorruptData);
        if (n == 0) return ctx.fail(path, error.CorruptData); // generations start at 1
        t.loadGeneration(slot_index, n);
        slot_index += 1;
    }
    var prev: u32 = table.none_index;
    for (free) |f| {
        const slot = countOf(f) orelse return ctx.fail(path, error.CorruptData);
        if (slot >= len or !t.loadFree(prev, slot)) return ctx.fail(path, error.CorruptData);
        prev = slot;
    }
    const row_path = path ++ "." ++ comptime ownerName(Tab.Item);
    var k: usize = 0;
    var i: u32 = 0;
    while (i < len) : (i += 1) {
        if (t.idAt(i) == null) continue;
        var row: Tab.Item = .{};
        try guarded(Tab.Item, rows[k], &row, ctx, row_path);
        t.loadRow(i, row);
        k += 1;
    }
}

fn applyList(comptime L: type, v: json.Value, l: *L, ctx: *Ctx, comptime path: []const u8) ApplyError!void {
    const rows = switch (v) {
        .array => |a| a.items,
        else => return ctx.fail(path, error.TypeChanged),
    };
    if (rows.len > l.capacity()) return ctx.fail(path, error.CapacityExceeded);
    l.clear();
    const row_path = path ++ "." ++ comptime ownerName(L.Item);
    for (rows) |item| {
        var row: L.Item = codec.defaultOf(L.Item);
        try guarded(L.Item, item, &row, ctx, row_path);
        _ = l.push(row) catch return ctx.fail(path, error.CapacityExceeded);
    }
}
