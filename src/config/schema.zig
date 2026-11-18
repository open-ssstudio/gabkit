//! Schema vocabulary for config tables. A schema is a Zig struct; every field becomes one column.
//!
//! Field types: ints of 8/16/32/64 bits, `f32`/`f64`, `bool`, enums with an integer tag, `StrRef`,
//! `RowRef(OtherSchema)` and `ChildList(ChildSchema)`. A field with a default value is optional in the source.
//! Optional declarations on the schema struct:
//!   `pub const key = .id;`            the key column (ints of at most 32 bits, or `StrRef`);
//!   `pub const table_name = "units";` name used in messages, the registry and LiveApply (default `@typeName`).

const std = @import("std");
const hash = @import("gk_hash");

/// Range into the blob's string pool. Bytes are not NUL-terminated.
pub const StrRef = extern struct {
    off: u32 = 0,
    len: u32 = 0,
};

/// Row id into the table described by `Target`; `.none` means "no reference". Resolved from the target's key at
/// bake time, so a broken reference fails the bake.
pub fn RowRef(comptime Target: type) type {
    return enum(u32) {
        none = 0xFFFF_FFFF,
        _,

        pub const gk_row_ref = Target;

        pub fn fromIndex(i: u32) @This() {
            std.debug.assert(i != 0xFFFF_FFFF);
            return @enumFromInt(i);
        }

        pub fn index(self: @This()) ?u32 {
            return if (self == .none) null else @intFromEnum(self);
        }
    };
}

/// Contiguous range of rows in a child table (itself part of the same blob).
pub fn ChildList(comptime Child: type) type {
    return extern struct {
        start: u32 = 0,
        len: u32 = 0,

        pub const gk_child = Child;
    };
}

pub const Kind = enum { int, float, bool, @"enum", str, ref, child };

pub fn kindOf(comptime T: type) Kind {
    switch (@typeInfo(T)) {
        .int => |i| {
            if (i.bits != 8 and i.bits != 16 and i.bits != 32 and i.bits != 64)
                @compileError("config column type " ++ @typeName(T) ++ ": ints must be 8, 16, 32 or 64 bits");
            return .int;
        },
        .float => |f| {
            if (f.bits != 32 and f.bits != 64) @compileError("config column type " ++ @typeName(T) ++ ": floats must be f32 or f64");
            return .float;
        },
        .bool => return .bool,
        .@"enum" => |e| {
            if (@hasDecl(T, "gk_row_ref")) return .ref;
            switch (@typeInfo(e.tag_type)) {
                .int => |i| if (i.bits != 8 and i.bits != 16 and i.bits != 32 and i.bits != 64)
                    @compileError("config enum " ++ @typeName(T) ++ ": tag must be 8, 16, 32 or 64 bits"),
                else => {},
            }
            return .@"enum";
        },
        .@"struct" => {
            if (T == StrRef) return .str;
            if (@hasDecl(T, "gk_child")) return .child;
            @compileError("config column type " ++ @typeName(T) ++ " is not supported");
        },
        else => @compileError("config column type " ++ @typeName(T) ++ " is not supported"),
    }
}

pub fn tableName(comptime S: type) []const u8 {
    return if (@hasDecl(S, "table_name")) S.table_name else @typeName(S);
}

/// Name of the key column, or null.
pub fn keyField(comptime S: type) ?[]const u8 {
    if (!@hasDecl(S, "key")) return null;
    const k = S.key;
    const name: []const u8 = switch (@typeInfo(@TypeOf(k))) {
        .enum_literal => @tagName(k),
        else => k,
    };
    if (!@hasField(S, name)) @compileError(@typeName(S) ++ ".key names unknown field '" ++ name ++ "'");
    const kt = @FieldType(S, name);
    switch (kindOf(kt)) {
        .str => {},
        .int => if (@typeInfo(kt).int.bits > 32) @compileError(@typeName(S) ++ ": int keys are limited to 32 bits"),
        else => @compileError(@typeName(S) ++ ": key must be an int or StrRef"),
    }
    return name;
}

pub fn keyIndex(comptime S: type) ?usize {
    const k = comptime keyField(S) orelse return null;
    const i: usize = std.meta.fieldIndex(S, k).?;
    return i;
}

pub fn fieldCount(comptime S: type) usize {
    return @typeInfo(S).@"struct".field_names.len;
}

/// Tables in the tree rooted at `S` (itself plus every child list, depth-first).
pub fn treeSize(comptime S: type) usize {
    return comptime blk: {
        var n: usize = 1;
        for (@typeInfo(S).@"struct".field_types) |FT| {
            if (kindOf(FT) == .child) n += treeSize(FT.gk_child);
        }
        break :blk n;
    };
}

/// Table index of child list field `field_index` relative to the index of `S`'s own table.
pub fn childOffset(comptime S: type, comptime field_index: usize) usize {
    return comptime blk: {
        var n: usize = 1;
        const types = @typeInfo(S).@"struct".field_types;
        for (types[0..field_index]) |FT| {
            if (kindOf(FT) == .child) n += treeSize(FT.gk_child);
        }
        break :blk n;
    };
}

fn typeSig(comptime T: type) []const u8 {
    switch (kindOf(T)) {
        .int, .float => return @typeName(T),
        .bool => return "bool",
        .str => return "str",
        .ref => return "ref(" ++ tableName(T.gk_row_ref) ++ ")",
        .child => return "child" ++ signature(T.gk_child),
        .@"enum" => {
            const e = @typeInfo(T).@"enum";
            return comptime blk: {
                var s: []const u8 = "enum(" ++ @typeName(e.tag_type) ++ (if (e.mode == .exhaustive) "" else ",open") ++ "){";
                for (e.field_names, e.field_values, 0..) |name, value, i| {
                    s = s ++ (if (i > 0) "," else "") ++ name ++ std.fmt.comptimePrint("={d}", .{value});
                }
                break :blk s ++ "}";
            };
        },
    }
}

/// Structure of the schema as text: column names and types in order, plus the key. Its hash is the schema id.
pub fn signature(comptime S: type) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(1_000_000);
        const info = @typeInfo(S);
        if (info != .@"struct" or info.@"struct".is_tuple) @compileError("config schema must be a struct: " ++ @typeName(S));
        var out: []const u8 = "gkcb1{";
        for (info.@"struct".field_names, info.@"struct".field_types, info.@"struct".field_attrs, 0..) |name, FT, attr, i| {
            if (attr.@"comptime") @compileError(@typeName(S) ++ "." ++ name ++ ": comptime fields are not columns");
            out = out ++ (if (i > 0) ";" else "") ++ name ++ ":" ++ typeSig(FT);
        }
        out = out ++ "}";
        if (keyField(S)) |k| out = out ++ "key=" ++ k;
        break :blk out;
    };
}

pub fn schemaIdOf(comptime S: type) u64 {
    return comptime hash.schemaId(signature(S));
}

test "signature and tree" {
    const Skill = struct { name: StrRef, power: u16 = 1 };
    const Unit = struct {
        pub const key = .id;
        id: u32,
        hp: f32 = 10,
        kind: enum(u8) { a, b } = .a,
        skills: ChildList(Skill) = .{},
    };
    try std.testing.expectEqual(@as(usize, 2), treeSize(Unit));
    try std.testing.expectEqual(@as(usize, 1), childOffset(Unit, 3));
    try std.testing.expectEqual(@as(?usize, 0), keyIndex(Unit));
    try std.testing.expect(std.mem.startsWith(u8, signature(Unit), "gkcb1{id:u32;hp:f32;kind:enum(u8){a=0,b=1};skills:child"));
    try std.testing.expect(schemaIdOf(Unit) != schemaIdOf(Skill));
}
