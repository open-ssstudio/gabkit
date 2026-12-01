//! Type registry: the compile-time walk over a World type. It validates the plain-data contract, tags every field,
//! builds the layout signature and the type descriptors that snapshot, migration and the agent paths read.
//!
//! The signature is `gk_hash.signature` for every container-free type (the same text the save module and the hash
//! profiles use) with these differences: integers keep their declared width (`u5`, where gk_hash writes the wire width
//! `u8`; the parser rounds it up again), a non-exhaustive enum ends in `_` (`enum(u16){_}`), and there are `text(N)`
//! for `FixedString` and `table{row}` / `list{row}` for the containers. Capacity and layout are not part of it.

const std = @import("std");
const gk_foundation = @import("gk_foundation");
const gk_hash = @import("gk_hash");
const FixedString = @import("gk_collections").FixedString;

pub const Tag = enum { void, int, float, bool, @"enum", flags, vector, array, optional, @"struct", @"union", id, text, table, list };

pub fn isContainer(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "gk_world_container");
}

pub fn isTable(comptime T: type) bool {
    return isContainer(T) and T.gk_world_container == .table;
}

pub fn isId(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "gk_world_id");
}

pub fn isText(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct" or isContainer(T)) return false;
    if (!@hasDecl(T, "capacity") or @TypeOf(T.capacity) != usize) return false;
    return T == FixedString(T.capacity);
}

pub fn isFlags(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info != .@"struct" or info.@"struct".layout != .@"packed") return false;
    var named = false;
    for (info.@"struct".field_names, info.@"struct".field_types) |name, FT| {
        if (name[0] == '_') continue; // padding
        if (FT != bool) return false;
        named = true;
    }
    return named;
}

pub fn tagOf(comptime T: type) Tag {
    return switch (@typeInfo(T)) {
        .void => .void,
        .int => .int,
        .float => .float,
        .bool => .bool,
        .@"enum" => .@"enum",
        .vector => .vector,
        .array => .array,
        .optional => .optional,
        .@"union" => .@"union",
        .@"struct" => if (isContainer(T))
            (if (isTable(T)) .table else .list)
        else if (isId(T)) .id else if (isText(T)) .text else if (isFlags(T)) .flags else .@"struct",
        else => @compileError("registry: unsupported type " ++ @typeName(T)),
    };
}

pub fn shortName(comptime full: []const u8) []const u8 {
    comptime {
        var i: usize = full.len;
        while (i > 0 and full[i - 1] != '.') i -= 1;
        return full[i..];
    }
}

/// True when `T` holds a container anywhere inside.
pub fn hasContainer(comptime T: type) bool {
    // A game World holds hundreds of fields; the walkers call this from runtime functions whose comptime scope has the default quota.
    @setEvalBranchQuota(1_000_000);
    return comptime switch (@typeInfo(T)) {
        .array => |a| hasContainer(a.child),
        .optional => |o| hasContainer(o.child),
        .@"struct" => |s| blk: {
            if (isContainer(T)) break :blk true;
            for (s.field_types, s.field_attrs) |FT, attr| if (!attr.@"comptime" and hasContainer(FT)) break :blk true;
            break :blk false;
        },
        .@"union" => |u| blk: {
            for (u.field_types) |FT| if (hasContainer(FT)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

fn validName(comptime name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
        if (!ok) return false;
    }
    return true;
}

/// The World's policy for `gk_foundation.plain.walk`: the plain-data rule plus integer and float widths, names, tagged
/// exhaustive unions, vectors, containers (never inside a table row) and text types.
fn Rules(comptime in_row: bool) type {
    return struct {
        pub const optional_path = ".?";
        pub const skip_comptime = true;

        /// True when `T` is fully validated here (the walk must not look inside): vectors, containers and text.
        pub fn own(comptime T: type, comptime path: []const u8) bool {
            switch (@typeInfo(T)) {
                .void => @compileError(path ++ ": " ++ @typeName(T) ++ " is not plain data"), // only a union variant may be void
                .int => |i| if (i.bits == 0 or i.bits > 64) @compileError(path ++ ": integers must be 1 to 64 bits, found " ++ @typeName(T)),
                .float => if (T != f16 and T != f32 and T != f64) @compileError(path ++ ": unsupported float " ++ @typeName(T)),
                .@"enum" => |e| {
                    if (@typeInfo(e.tag_type).int.bits > 64) @compileError(path ++ ": enum tag wider than 64 bits");
                    for (e.field_names) |name| if (!validName(name)) @compileError(path ++ "." ++ name ++ ": variant names must be letters, digits and underscores");
                },
                .vector => |v| {
                    switch (@typeInfo(v.child)) {
                        .int, .float, .bool => gk_foundation.plain.walk(v.child, path ++ "[]", @This()),
                        else => @compileError(path ++ ": unsupported vector element " ++ @typeName(v.child)),
                    }
                    return true;
                },
                .@"struct" => {
                    if (isContainer(T)) {
                        if (in_row) @compileError(path ++ ": a table row cannot hold a container");
                        gk_foundation.plain.walk(T.Item, path ++ "." ++ shortName(@typeName(T.Item)), Rules(true));
                        return true;
                    }
                    return isText(T);
                },
                .@"union" => |u| {
                    if (u.tag_type == null) @compileError(path ++ ": untagged union " ++ @typeName(T));
                    // An unnamed tag value would select no variant: the tag must name exactly the variants.
                    if (@typeInfo(u.tag_type.?).@"enum".mode != .exhaustive) @compileError(path ++ ": union tag must be exhaustive, found non-exhaustive " ++ @typeName(u.tag_type.?));
                },
                else => {},
            }
            return false;
        }

        pub fn member(comptime path: []const u8, comptime name: []const u8, comptime variant: bool) void {
            if (!validName(name)) @compileError(path ++ "." ++ name ++ (if (variant) ": variant names" else ": field names") ++ " must be letters, digits and underscores");
        }
    };
}

/// Compile error naming the path of the first field that breaks the plain-data contract or lacks a default.
pub fn validate(comptime World: type) void {
    comptime {
        if (@typeInfo(World) != .@"struct") @compileError("World must be a struct, found " ++ @typeName(World));
        gk_foundation.plain.walk(World, shortName(@typeName(World)), Rules(false));
    }
}

/// Same check for a table row: no containers inside.
pub fn validateRow(comptime T: type) void {
    comptime {
        if (@typeInfo(T) != .@"struct" or @typeInfo(T).@"struct".layout == .@"packed") @compileError("a table row must be a plain struct, found " ++ @typeName(T));
        gk_foundation.plain.walk(T, shortName(@typeName(T)), Rules(true));
    }
}

/// Same check for a list row: a struct (plain or packed) or a tagged union, no containers inside.
pub fn validateListRow(comptime T: type) void {
    comptime {
        if (@typeInfo(T) != .@"struct" and @typeInfo(T) != .@"union") @compileError("a list row must be a struct or a tagged union, found " ++ @typeName(T));
        gk_foundation.plain.walk(T, shortName(@typeName(T)), Rules(true));
    }
}

fn sig(comptime T: type) []const u8 {
    @setEvalBranchQuota(1_000_000);
    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            if (isContainer(T)) return (if (isTable(T)) "table" else "list") ++ sig(T.Item);
            if (isText(T)) return std.fmt.comptimePrint("text({d})", .{T.capacity});
            comptime var out: []const u8 = "{";
            comptime var first = true;
            inline for (s.field_names, s.field_types, s.field_attrs) |name, FT, attr| {
                if (attr.@"comptime") continue;
                out = out ++ (if (first) "" else ";") ++ name ++ ":" ++ sig(FT);
                first = false;
            }
            return out ++ "}";
        },
        .int => return switch (T) {
            usize => "u64",
            isize => "i64",
            else => @typeName(T), // the declared width; the parser rounds it to the wire width
        },
        .@"enum" => |e| {
            comptime var out: []const u8 = "enum(" ++ sig(e.tag_type) ++ "){";
            inline for (e.field_names, e.field_values, 0..) |name, value, i| {
                out = out ++ (if (i > 0) "," else "") ++ name ++ std.fmt.comptimePrint("={d}", .{value});
            }
            // A non-exhaustive enum ends in `_`: every value of its width is valid, named or not.
            if (e.mode != .exhaustive) out = out ++ (if (e.field_names.len > 0) "," else "") ++ "_";
            return out ++ "}";
        },
        .vector => |v| return std.fmt.comptimePrint("@Vector({d},", .{v.len}) ++ sig(v.child) ++ ")",
        .optional => |o| return "?" ++ sig(o.child),
        .array => |a| return std.fmt.comptimePrint("[{d}]", .{a.len}) ++ sig(a.child),
        .@"union" => |u| {
            comptime var out: []const u8 = "union(" ++ sig(u.tag_type.?) ++ "){";
            inline for (u.field_names, u.field_types, 0..) |name, FT, i| {
                out = out ++ (if (i > 0) ";" else "") ++ name ++ ":" ++ sig(FT);
            }
            return out ++ "}";
        },
        else => return gk_hash.signature(T),
    }
}

/// The layout signature of `T`, the text stored in a world image's type table.
pub fn signature(comptime T: type) []const u8 {
    return comptime sig(T);
}

/// `gk_hash.schemaId` over the type name and signature.
pub fn layoutHash(comptime T: type) u64 {
    return comptime gk_hash.schemaId(shortName(@typeName(T)) ++ ":" ++ sig(T));
}

pub const FieldDesc = struct {
    name: []const u8,
    tag: Tag,
    type_name: []const u8,
    /// Bit offset divided by eight; packed struct fields report the byte holding their first bit.
    offset: usize,
    size: usize,
    /// The field default in the image's value encoding (docs/formats/world-image.md); empty for containers.
    default: []const u8,
};

pub const TypeDesc = struct {
    name: []const u8,
    /// The old name from `pub const was = "OldName"`.
    was: ?[]const u8,
    tag: Tag,
    size: usize,
    alignment: usize,
    fields: []const FieldDesc,
    layout_hash: u64,
};

/// Descriptor of one struct or tagged union type. Union variants appear as fields with offset 0.
pub fn describe(comptime T: type) TypeDesc {
    return comptime blk: {
        @setEvalBranchQuota(1_000_000);
        var fields: []const FieldDesc = &.{};
        switch (@typeInfo(T)) {
            .@"struct" => |s| for (s.field_names, s.field_types, s.field_attrs) |name, FT, attr| {
                if (attr.@"comptime") continue;
                const packed_struct = s.layout == .@"packed";
                fields = fields ++ [_]FieldDesc{.{
                    .name = name,
                    .tag = tagOf(FT),
                    .type_name = @typeName(FT),
                    .offset = if (packed_struct) @bitOffsetOf(T, name) / 8 else @offsetOf(T, name),
                    .size = @sizeOf(FT),
                    .default = if (hasContainer(FT)) "" else defaultBytes(FT, attr.defaultValue(FT).?),
                }};
            },
            .@"union" => |u| for (u.field_names, u.field_types) |name, FT| {
                fields = fields ++ [_]FieldDesc{.{
                    .name = name,
                    .tag = tagOf(FT),
                    .type_name = @typeName(FT),
                    .offset = 0,
                    .size = @sizeOf(FT),
                    .default = "",
                }};
            },
            else => @compileError("describe needs a struct or union, found " ++ @typeName(T)),
        }
        break :blk .{
            .name = shortName(@typeName(T)),
            .was = if (@hasDecl(T, "was")) T.was else null,
            .tag = tagOf(T),
            .size = @sizeOf(T),
            .alignment = @alignOf(T),
            .fields = fields,
            .layout_hash = layoutHash(T),
        };
    };
}

fn defaultBytes(comptime T: type, comptime v: T) []const u8 {
    const codec = @import("codec.zig");
    comptime {
        var sink = codec.Sink.counting();
        codec.write(&sink, T, &v);
        var buf: [sink.pos]u8 = undefined;
        var s2 = codec.Sink.toBuffer(&buf);
        codec.write(&s2, T, &v);
        const final = buf;
        return &final;
    }
}

/// Every struct and tagged-union type reachable from `Root`, `Root` first, each once.
pub fn types(comptime Root: type) []const type {
    return comptime blk: {
        @setEvalBranchQuota(1_000_000);
        var list: []const type = &.{};
        collect(Root, &list);
        break :blk list;
    };
}

fn collect(comptime T: type, comptime list: *[]const type) void {
    switch (@typeInfo(T)) {
        .array => |a| collect(a.child, list),
        .optional => |o| collect(o.child, list),
        .@"struct" => |s| {
            if (isContainer(T)) return collect(T.Item, list);
            if (isText(T) or isId(T)) return;
            for (list.*) |seen| if (seen == T) return;
            list.* = list.* ++ [_]type{T};
            for (s.field_types, s.field_attrs) |FT, attr| if (!attr.@"comptime") collect(FT, list);
        },
        .@"union" => |u| {
            for (list.*) |seen| if (seen == T) return;
            list.* = list.* ++ [_]type{T};
            for (u.field_types) |FT| collect(FT, list);
        },
        else => {},
    }
}

/// The descriptors of `types(Root)`.
pub fn registry(comptime Root: type) []const TypeDesc {
    return comptime blk: {
        validate(Root);
        var out: []const TypeDesc = &.{};
        for (types(Root)) |T| out = out ++ [_]TypeDesc{describe(T)};
        break :blk out;
    };
}
