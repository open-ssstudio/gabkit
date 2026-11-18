//! gk-bindgen: walks gk_abi and writes gabkit.h and GabKit.g.cs into the directory given as argv[1].
//!
//! Input: every `pub` declaration of the ABI namespace whose value is a function with the C calling convention.
//! The namespace is the ABI root plus every type listed in its optional `pub const namespaces = .{ ... }` tuple,
//! so exports can live in several files without per-function aliases at the root.
//! Types are discovered from those signatures: `extern struct`s, enums with an explicit tag type, opaque types and
//! `*const fn (...) callconv(.c)` callbacks. A type's C name is the name of the ABI declaration that aliases it.
//! Optional `meta.params` / `meta.docs` declarations in each namespace supply parameter names and one-line docs.
//!
//! Anything the emitter cannot map is a `@compileError` naming the function or struct, so the ABI cannot grow a
//! shape that silently generates a wrong binding.

const std = @import("std");
const Writer = std.Io.Writer;
const CallingConvention = std.builtin.CallingConvention;
const FnInfo = std.builtin.Type.Fn;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) {
        std.debug.print("usage: gk-bindgen <output-dir>\n", .{});
        return error.InvalidArguments;
    }
    const abi = @import("gk_abi");

    var header: Writer.Allocating = .init(arena);
    try writeHeader(abi, &header.writer);
    var cs: Writer.Allocating = .init(arena);
    try writeCSharp(abi, &cs.writer);

    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, args[1]);
    var out = try cwd.openDir(io, args[1], .{});
    defer out.close(io);
    try out.writeFile(io, .{ .sub_path = "gabkit.h", .data = header.written() });
    try out.writeFile(io, .{ .sub_path = "GabKit.g.cs", .data = cs.written() });
}

// ---------------------------------------------------------------------------------------------------------------
// Surface discovery (all comptime)

fn isC(comptime cc: CallingConvention) bool {
    return std.meta.activeTag(cc) == std.meta.activeTag(CallingConvention.c);
}

/// The ABI root and the namespaces it lists.
fn namespaces(comptime Abi: type) []const type {
    comptime {
        var out: []const type = &[_]type{Abi};
        if (@hasDecl(Abi, "namespaces")) {
            for (Abi.namespaces) |ns| out = out ++ &[_]type{ns};
        }
        return out;
    }
}

const FnRef = struct { ns: type, name: []const u8 };

/// The pub declarations that are C-callconv functions, in namespace then declaration order.
fn functions(comptime Abi: type) []const FnRef {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var out: []const FnRef = &.{};
        for (namespaces(Abi)) |ns| {
            for (@typeInfo(ns).@"struct".decl_names) |name| {
                const v = @field(ns, name);
                if (@TypeOf(v) == type) continue;
                const ti = @typeInfo(@TypeOf(v));
                if (ti != .@"fn" or !isC(ti.@"fn".attrs.@"callconv")) continue;
                out = out ++ &[_]FnRef{.{ .ns = ns, .name = name }};
            }
        }
        return out;
    }
}

fn fnInfo(comptime ref: FnRef) FnInfo {
    comptime {
        const name = ref.name;
        const f = @typeInfo(@TypeOf(@field(ref.ns, name))).@"fn";
        if (f.is_generic or f.return_type == null) @compileError("bindgen: " ++ name ++ ": generic functions cannot be exported");
        if (f.attrs.varargs) @compileError("bindgen: " ++ name ++ ": variadic functions are not supported");
        for (f.param_types) |p| if (p == null) @compileError("bindgen: " ++ name ++ ": anytype parameters are not supported");
        return f;
    }
}

/// `*const fn (...) callconv(.c) R`, optionally nullable, as its function type info.
fn fnPtrInfo(comptime T: type) ?FnInfo {
    comptime {
        const P = switch (@typeInfo(T)) {
            .optional => |o| o.child,
            else => T,
        };
        switch (@typeInfo(P)) {
            .pointer => |p| {
                if (p.size != .one) return null;
                switch (@typeInfo(p.child)) {
                    .@"fn" => |f| return f,
                    else => return null,
                }
            },
            else => return null,
        }
    }
}

const Collected = struct {
    done: []const type = &.{},
    visiting: []const type = &.{},
};

fn listHas(comptime list: []const type, comptime T: type) bool {
    comptime {
        for (list) |t| if (t == T) return true;
        return false;
    }
}

/// Adds the struct, enum and opaque types reachable from `T` to `st.done`, dependencies first.
fn collect(comptime T: type, comptime st: Collected, comptime ctx: []const u8) Collected {
    comptime {
        if (T == anyopaque) return st;
        switch (@typeInfo(T)) {
            .void, .int, .float => return st,
            .bool => @compileError("bindgen: " ++ ctx ++ ": bool does not cross the ABI; use u8"),
            .pointer => |p| {
                if (p.size == .slice) @compileError("bindgen: " ++ ctx ++ ": slices do not cross the ABI; use pointer plus length");
                return collect(p.child, st, ctx);
            },
            .optional => |o| {
                if (@typeInfo(o.child) != .pointer) @compileError("bindgen: " ++ ctx ++ ": only optional pointers cross the ABI");
                return collect(o.child, st, ctx);
            },
            .array => |a| return collect(a.child, st, ctx),
            .@"fn" => |f| {
                if (!isC(f.attrs.@"callconv")) @compileError("bindgen: " ++ ctx ++ ": callbacks must use callconv(.c)");
                var cur = st;
                for (f.param_types) |p| cur = collect(p.?, cur, ctx);
                return collect(f.return_type.?, cur, ctx);
            },
            .@"enum" => |e| {
                if (listHas(st.done, T)) return st;
                if (@typeInfo(e.tag_type) != .int) @compileError("bindgen: " ++ ctx ++ ": enum needs an explicit integer tag type");
                return .{ .done = st.done ++ &[_]type{T}, .visiting = st.visiting };
            },
            .@"opaque" => {
                if (listHas(st.done, T)) return st;
                return .{ .done = st.done ++ &[_]type{T}, .visiting = st.visiting };
            },
            .@"struct" => |s| {
                if (s.layout != .@"extern") @compileError("bindgen: " ++ ctx ++ ": only extern structs cross the ABI (" ++ @typeName(T) ++ ")");
                if (listHas(st.done, T) or listHas(st.visiting, T)) return st;
                var cur: Collected = .{ .done = st.done, .visiting = st.visiting ++ &[_]type{T} };
                for (s.field_types) |ft| cur = collect(ft, cur, ctx);
                return .{ .done = cur.done ++ &[_]type{T}, .visiting = st.visiting };
            },
            else => @compileError("bindgen: " ++ ctx ++ ": unsupported type " ++ @typeName(T)),
        }
    }
}

fn surfaceTypes(comptime Abi: type) []const type {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var st: Collected = .{};
        for (functions(Abi)) |ref| {
            _ = fnInfo(ref);
            st = collect(@TypeOf(@field(ref.ns, ref.name)), st, ref.name);
        }
        return st.done;
    }
}

/// The C/C# name of a type: the ABI declaration that aliases it, else the last segment of its Zig name.
fn nameOf(comptime Abi: type, comptime T: type) []const u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        for (namespaces(Abi)) |ns| {
            for (@typeInfo(ns).@"struct".decl_names) |d| {
                const v = @field(ns, d);
                if (@TypeOf(v) == type and v == T) return d;
            }
        }
        const full = @typeName(T);
        if (std.mem.findAny(u8, full, "({ ") != null)
            @compileError("bindgen: anonymous type " ++ full ++ " needs a named declaration in the ABI namespace");
        const dot = std.mem.findScalarLast(u8, full, '.');
        return if (dot) |i| full[i + 1 ..] else full;
    }
}

fn docOf(comptime ns: type, comptime fname: []const u8) ?[]const u8 {
    comptime {
        if (!@hasDecl(ns, "meta") or !@hasDecl(ns.meta, "docs")) return null;
        if (!@hasField(@TypeOf(ns.meta.docs), fname)) return null;
        return @field(ns.meta.docs, fname);
    }
}

/// The doc text of an export: its `meta.docs` entry plus, when a parameter is a non-optional pointer, a note listing
/// the pointers the host must not pass as null (every pointer a status-returning export takes is optional and checked,
/// so the note only appears on the few hot-path value functions).
fn fullDoc(comptime ref: anytype, comptime f: anytype) ?[]const u8 {
    comptime {
        var names: []const u8 = "";
        for (f.param_types, 0..) |p, i| {
            if (@typeInfo(p.?) == .pointer) {
                names = names ++ (if (names.len == 0) "`" else ", `") ++ paramName(ref.ns, ref.name, i, f.param_types.len) ++ "`";
            }
        }
        const note = if (names.len == 0) "" else "Must be non-null: " ++ names ++ ".";
        const doc = docOf(ref.ns, ref.name) orelse return if (note.len == 0) null else note;
        return if (note.len == 0) doc else doc ++ " " ++ note;
    }
}

fn paramName(comptime ns: type, comptime fname: []const u8, comptime i: usize, comptime n: usize) []const u8 {
    comptime {
        if (@hasDecl(ns, "meta") and @hasDecl(ns.meta, "params") and @hasField(@TypeOf(ns.meta.params), fname)) {
            const names = @field(ns.meta.params, fname);
            if (names.len != n) @compileError(std.fmt.comptimePrint("bindgen: meta.params.{s} has {d} names but the function takes {d} parameters", .{ fname, names.len, n }));
            return names[i];
        }
        return std.fmt.comptimePrint("arg{d}", .{i});
    }
}

/// True when the type's size, alignment and offsets cannot depend on the target's pointer width.
fn isPortable(comptime T: type) bool {
    comptime {
        if (T == usize or T == isize) return false;
        return switch (@typeInfo(T)) {
            .int, .float, .@"enum" => true,
            .array => |a| isPortable(a.child),
            .@"struct" => |s| blk: {
                for (s.field_types) |ft| if (!isPortable(ft)) break :blk false;
                break :blk true;
            },
            else => false,
        };
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Type mapping

const Lang = enum { c, cs };

fn primName(comptime T: type, comptime lang: Lang, comptime ctx: []const u8) []const u8 {
    comptime {
        if (T == usize) return if (lang == .c) "size_t" else "nuint";
        if (T == isize) return if (lang == .c) "ptrdiff_t" else "nint";
        switch (@typeInfo(T)) {
            .void => return "void",
            .float => |f| switch (f.bits) {
                32 => return "float",
                64 => return "double",
                else => {},
            },
            .int => |i| {
                const s = i.signedness == .signed;
                switch (i.bits) {
                    8 => return if (lang == .c) (if (s) "int8_t" else "uint8_t") else (if (s) "sbyte" else "byte"),
                    16 => return if (lang == .c) (if (s) "int16_t" else "uint16_t") else (if (s) "short" else "ushort"),
                    32 => return if (lang == .c) (if (s) "int32_t" else "uint32_t") else (if (s) "int" else "uint"),
                    64 => return if (lang == .c) (if (s) "int64_t" else "uint64_t") else (if (s) "long" else "ulong"),
                    else => {},
                }
            },
            else => {},
        }
        @compileError("bindgen: " ++ ctx ++ ": unsupported primitive " ++ @typeName(T));
    }
}

fn isPointerLike(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer, .optional => true,
        else => false,
    };
}

/// A C type expression, with no declarator (arrays and function pointers go through `writeCDecl`).
fn writeCType(comptime Abi: type, w: *Writer, comptime T: type, comptime ctx: []const u8) Writer.Error!void {
    if (T == anyopaque) return w.writeAll("void");
    if (comptime fnPtrInfo(T) != null)
        @compileError("bindgen: " ++ ctx ++ ": function pointers are only supported as parameters and struct fields");
    switch (comptime @typeInfo(T)) {
        .void, .int, .float => try w.writeAll(comptime primName(T, .c, ctx)),
        .pointer => |p| {
            if (p.attrs.@"const") {
                if (comptime isPointerLike(p.child)) {
                    try writeCType(Abi, w, p.child, ctx);
                    try w.writeAll(" const");
                } else {
                    try w.writeAll("const ");
                    try writeCType(Abi, w, p.child, ctx);
                }
            } else {
                try writeCType(Abi, w, p.child, ctx);
            }
            try w.writeByte('*');
        },
        .optional => |o| {
            if (@typeInfo(o.child) != .pointer) @compileError("bindgen: " ++ ctx ++ ": only optional pointers cross the ABI");
            try writeCType(Abi, w, o.child, ctx);
        },
        .@"enum", .@"struct", .@"opaque" => try w.writeAll(comptime nameOf(Abi, T)),
        .array => @compileError("bindgen: " ++ ctx ++ ": arrays are only supported as struct fields (pass a pointer)"),
        .bool => @compileError("bindgen: " ++ ctx ++ ": bool does not cross the ABI; use u8"),
        else => @compileError("bindgen: " ++ ctx ++ ": unsupported type " ++ @typeName(T)),
    }
}

/// A C declaration of `name` with type `T`: handles array dimensions and function-pointer declarators.
fn writeCDecl(comptime Abi: type, w: *Writer, comptime T: type, name: []const u8, comptime ctx: []const u8) Writer.Error!void {
    if (comptime fnPtrInfo(T)) |f| {
        try writeCType(Abi, w, f.return_type.?, ctx);
        try w.print(" (*{s})(", .{name});
        if (f.param_types.len == 0) try w.writeAll("void");
        inline for (f.param_types, 0..) |p, i| {
            if (i != 0) try w.writeAll(", ");
            try writeCType(Abi, w, p.?, ctx);
        }
        try w.writeByte(')');
        return;
    }
    switch (comptime @typeInfo(T)) {
        .array => |a| {
            if (comptime (@typeInfo(a.child) == .array or fnPtrInfo(a.child) != null))
                @compileError("bindgen: " ++ ctx ++ ": nested arrays and arrays of function pointers are not supported");
            try writeCType(Abi, w, a.child, ctx);
            try w.print(" {s}[{d}]", .{ name, a.len });
        },
        else => {
            try writeCType(Abi, w, T, ctx);
            try w.print(" {s}", .{name});
        },
    }
}

fn csKeyword(name: []const u8) bool {
    const words = [_][]const u8{
        "abstract", "as",      "base",    "bool",       "break",    "byte",     "case",      "catch",     "char",
        "checked",  "class",   "const",   "continue",   "decimal",  "default",  "delegate",  "do",        "double",
        "else",     "enum",    "event",   "explicit",   "extern",   "false",    "finally",   "fixed",     "float",
        "for",      "foreach", "goto",    "if",         "implicit", "in",       "int",       "interface", "internal",
        "is",       "lock",    "long",    "namespace",  "new",      "null",     "object",    "operator",  "out",
        "override", "params",  "private", "protected",  "public",   "readonly", "ref",       "return",    "sbyte",
        "sealed",   "short",   "sizeof",  "stackalloc", "static",   "string",   "struct",    "switch",    "this",
        "throw",    "true",    "try",     "typeof",     "uint",     "ulong",    "unchecked", "unsafe",    "ushort",
        "using",    "virtual", "void",    "volatile",   "while",
    };
    for (words) |k| if (std.mem.eql(u8, k, name)) return true;
    return false;
}

fn writeCsIdent(w: *Writer, name: []const u8) Writer.Error!void {
    if (csKeyword(name)) try w.writeByte('@');
    try w.writeAll(name);
}

fn writeCsType(comptime Abi: type, w: *Writer, comptime T: type, comptime ctx: []const u8) Writer.Error!void {
    if (T == anyopaque) return w.writeAll("void");
    if (comptime fnPtrInfo(T)) |f| {
        try w.writeAll("delegate* unmanaged[Cdecl]<");
        inline for (f.param_types) |p| {
            try writeCsType(Abi, w, p.?, ctx);
            try w.writeAll(", ");
        }
        try writeCsType(Abi, w, f.return_type.?, ctx);
        try w.writeByte('>');
        return;
    }
    switch (comptime @typeInfo(T)) {
        .void, .int, .float => try w.writeAll(comptime primName(T, .cs, ctx)),
        .pointer => |p| {
            try writeCsType(Abi, w, p.child, ctx);
            try w.writeByte('*');
        },
        .optional => |o| {
            if (@typeInfo(o.child) != .pointer) @compileError("bindgen: " ++ ctx ++ ": only optional pointers cross the ABI");
            try writeCsType(Abi, w, o.child, ctx);
        },
        .@"enum", .@"struct", .@"opaque" => try w.writeAll(comptime nameOf(Abi, T)),
        .array => @compileError("bindgen: " ++ ctx ++ ": arrays are only supported as struct fields (pass a pointer)"),
        .bool => @compileError("bindgen: " ++ ctx ++ ": bool does not cross the ABI; use u8"),
        else => @compileError("bindgen: " ++ ctx ++ ": unsupported type " ++ @typeName(T)),
    }
}

fn writeUpper(w: *Writer, s: []const u8) Writer.Error!void {
    for (s) |c| try w.writeByte(std.ascii.toUpper(c));
}

fn writeXmlEscaped(w: *Writer, s: []const u8) Writer.Error!void {
    for (s) |c| switch (c) {
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '&' => try w.writeAll("&amp;"),
        else => try w.writeByte(c),
    };
}

// ---------------------------------------------------------------------------------------------------------------
// gabkit.h

pub fn writeHeader(comptime Abi: type, w: *Writer) Writer.Error!void {
    const types = comptime surfaceTypes(Abi);
    try w.writeAll(
        \\/* gabkit.h: C ABI of GabKit. Generated by gk-bindgen from src/abi; do not edit. */
        \\#ifndef GABKIT_H
        \\#define GABKIT_H
        \\
        \\#include <stddef.h>
        \\#include <stdint.h>
        \\
        \\#ifdef __cplusplus
        \\#define GK_STATIC_ASSERT(cond, msg) static_assert(cond, msg)
        \\#define GK_ALIGNOF(t) alignof(t)
        \\extern "C" {
        \\#else
        \\#define GK_STATIC_ASSERT(cond, msg) _Static_assert(cond, msg)
        \\#define GK_ALIGNOF(t) _Alignof(t)
        \\#endif
        \\
        \\#ifndef GK_API
        \\#define GK_API
        \\#endif
        \\
        \\
    );

    // Typedefs first so any declaration order works.
    inline for (types) |T| {
        const name = comptime nameOf(Abi, T);
        switch (@typeInfo(T)) {
            .@"enum" => |e| try w.print("typedef {s} {s};\n", .{ comptime primName(e.tag_type, .c, name), name }),
            else => try w.print("typedef struct {0s} {0s};\n", .{name}),
        }
    }
    if (types.len != 0) try w.writeByte('\n');

    inline for (types) |T| {
        const name = comptime nameOf(Abi, T);
        switch (@typeInfo(T)) {
            .@"enum" => |e| {
                const ti = @typeInfo(e.tag_type).int;
                const suffix = comptime if (ti.bits == 64) (if (ti.signedness == .signed) "LL" else "ULL") else if (ti.signedness == .unsigned and ti.bits == 32) "u" else "";
                inline for (e.field_names, e.field_values) |fname, value| {
                    try w.writeAll("#define ");
                    try writeUpper(w, name);
                    try w.writeByte('_');
                    try writeUpper(w, fname);
                    try w.print(" (({s}){d}{s})\n", .{ name, value, suffix });
                }
                if (e.mode == .nonexhaustive) try w.print("/* {s} is open: hosts must tolerate unknown values */\n", .{name});
                try w.writeByte('\n');
            },
            else => {},
        }
    }

    inline for (types) |T| {
        const name = comptime nameOf(Abi, T);
        switch (@typeInfo(T)) {
            .@"struct" => |s| {
                if (s.field_names.len == 0) @compileError("bindgen: struct " ++ name ++ " has no fields; empty structs are not valid C");
                try w.print("struct {s} {{\n", .{name});
                inline for (s.field_names, s.field_types) |fname, FT| {
                    try w.writeAll("    ");
                    try writeCDecl(Abi, w, FT, fname, name ++ "." ++ fname);
                    try w.writeAll(";\n");
                }
                try w.writeAll("};\n");
                if (comptime isPortable(T)) {
                    try w.print("GK_STATIC_ASSERT(sizeof({0s}) == {1d}, \"{0s} size\");\n", .{ name, @sizeOf(T) });
                    try w.print("GK_STATIC_ASSERT(GK_ALIGNOF({0s}) == {1d}, \"{0s} alignment\");\n", .{ name, @alignOf(T) });
                    inline for (s.field_names) |fname| {
                        try w.print("GK_STATIC_ASSERT(offsetof({0s}, {1s}) == {2d}, \"{0s}.{1s} offset\");\n", .{ name, fname, @offsetOf(T, fname) });
                    }
                } else {
                    try w.print("/* {s}: layout depends on pointer width, so it is not asserted */\n", .{name});
                }
                try w.writeByte('\n');
            },
            else => {},
        }
    }

    inline for (comptime functions(Abi)) |ref| {
        const fname = ref.name;
        const f = comptime fnInfo(ref);
        if (comptime fullDoc(ref, f)) |doc| try w.print("/* {s} */\n", .{doc});
        try w.writeAll("GK_API ");
        try writeCType(Abi, w, f.return_type.?, fname);
        try w.print(" {s}(", .{fname});
        if (f.param_types.len == 0) try w.writeAll("void");
        inline for (f.param_types, 0..) |p, i| {
            if (i != 0) try w.writeAll(", ");
            try writeCDecl(Abi, w, p.?, comptime paramName(ref.ns, fname, i, f.param_types.len), fname);
        }
        try w.writeAll(");\n");
    }

    try w.writeAll(
        \\
        \\#ifdef __cplusplus
        \\}
        \\#endif
        \\
        \\#endif /* GABKIT_H */
        \\
    );
}

// ---------------------------------------------------------------------------------------------------------------
// GabKit.g.cs

pub fn writeCSharp(comptime Abi: type, w: *Writer) Writer.Error!void {
    const types = comptime surfaceTypes(Abi);
    try w.writeAll(
        \\// <auto-generated>
        \\// C# bindings of the GabKit C ABI. Generated by gk-bindgen from src/abi; do not edit.
        \\// </auto-generated>
        \\#nullable enable
        \\#pragma warning disable
        \\using System;
        \\using System.Runtime.CompilerServices;
        \\using System.Runtime.InteropServices;
        \\
        \\namespace GabKit;
        \\
        \\
    );

    inline for (types) |T| {
        const name = comptime nameOf(Abi, T);
        switch (@typeInfo(T)) {
            .@"enum" => |e| {
                if (e.mode == .nonexhaustive) try w.writeAll("// open enum: hosts must tolerate unknown values\n");
                try w.print("public enum {s} : {s}\n{{\n", .{ name, comptime primName(e.tag_type, .cs, name) });
                inline for (e.field_names, e.field_values) |fname, value| {
                    try w.writeAll("    ");
                    try writeCsIdent(w, fname);
                    try w.print(" = {d},\n", .{value});
                }
                try w.writeAll("}\n\n");
            },
            .@"opaque" => try w.print("/// <summary>Opaque; only ever used through a pointer.</summary>\npublic struct {s} {{ }}\n\n", .{name}),
            .@"struct" => |s| {
                if (s.field_names.len == 0) @compileError("bindgen: struct " ++ name ++ " has no fields; empty structs are not valid C");
                try w.print("[StructLayout(LayoutKind.Sequential)]\npublic unsafe struct {s}\n{{\n", .{name});
                inline for (s.field_names, s.field_types) |fname, FT| {
                    try w.writeAll("    public ");
                    switch (@typeInfo(FT)) {
                        .array => |a| {
                            const fixed_ok = comptime (a.child != usize and a.child != isize and (@typeInfo(a.child) == .int or @typeInfo(a.child) == .float));
                            if (!fixed_ok) @compileError("bindgen: " ++ name ++ "." ++ fname ++ ": C# fixed buffers need a fixed-size integer or float element type");
                            try w.print("fixed {s} ", .{comptime primName(a.child, .cs, name)});
                            try writeCsIdent(w, fname);
                            try w.print("[{d}];\n", .{a.len});
                        },
                        else => {
                            try writeCsType(Abi, w, FT, name ++ "." ++ fname);
                            try w.writeByte(' ');
                            try writeCsIdent(w, fname);
                            try w.writeAll(";\n");
                        },
                    }
                }
                if (comptime isPortable(T)) {
                    try w.print("\n    /// <summary>Layout as computed by Zig, for tests.</summary>\n    public const int ZigSize = {d};\n    public const int ZigAlign = {d};\n", .{ @sizeOf(T), @alignOf(T) });
                    inline for (s.field_names) |fname| try w.print("    public const int ZigOffset_{s} = {d};\n", .{ fname, @offsetOf(T, fname) });
                }
                try w.writeAll("}\n\n");
            },
            else => unreachable,
        }
    }

    try w.writeAll(
        \\public static unsafe partial class GabKitNative
        \\{
        \\#if GABKIT_STATIC
        \\    public const string Lib = "__Internal";
        \\#else
        \\    public const string Lib = "gabkit";
        \\#endif
        \\
    );
    inline for (comptime functions(Abi)) |ref| {
        const fname = ref.name;
        const f = comptime fnInfo(ref);
        try w.writeByte('\n');
        if (comptime fullDoc(ref, f)) |doc| {
            try w.writeAll("    /// <summary>");
            try writeXmlEscaped(w, doc);
            try w.writeAll("</summary>\n");
        }
        try w.writeAll("    [LibraryImport(Lib)]\n    [UnmanagedCallConv(CallConvs = new[] { typeof(CallConvCdecl) })]\n    public static partial ");
        try writeCsType(Abi, w, f.return_type.?, fname);
        try w.print(" {s}(", .{fname});
        inline for (f.param_types, 0..) |p, i| {
            if (i != 0) try w.writeAll(", ");
            try writeCsType(Abi, w, p.?, fname);
            try w.writeByte(' ');
            try writeCsIdent(w, comptime paramName(ref.ns, fname, i, f.param_types.len));
        }
        try w.writeAll(");\n");
    }
    try w.writeAll("}\n");
}

// ---------------------------------------------------------------------------------------------------------------
// Tests

const Fixture = struct {
    pub const gk_color = enum(u8) { red = 1, green = 2, _ };
    pub const gk_ctx = opaque {};
    pub const gk_vec = extern struct { x: f32, y: f32 };
    pub const gk_blob = extern struct {
        id: u64,
        tint: gk_color,
        vec: gk_vec, // by-value dependency: gk_vec must come first
        counts: [3]u32,
    };
    pub const gk_host = extern struct {
        log: ?*const fn (u32, [*]const u8, usize, ?*anyopaque) callconv(.c) void,
        ctx: ?*gk_ctx,
        size: usize,
        words: [4]u16,
    };

    pub fn gk_make(seed: u64, out: *gk_blob) callconv(.c) gk_color {
        _ = .{ seed, out };
        return .red;
    }
    pub fn gk_open(host: *const gk_host, name: [*]const u8, name_len: usize) callconv(.c) ?*gk_ctx {
        _ = .{ host, name, name_len };
        return null;
    }
    pub fn gk_count(ctx: ?*const gk_ctx, in: ?*i32) callconv(.c) usize {
        _ = .{ ctx, in };
        return 0;
    }
    pub fn gk_poll(cb: ?*const fn (u32) callconv(.c) i64) callconv(.c) void {
        _ = cb;
    }
    pub fn gk_noargs() callconv(.c) f64 {
        return 0;
    }
    pub fn skipped_zig_cc(a: u32) u32 {
        return a;
    }
    pub const meta = struct {
        pub const params = .{
            .gk_make = .{ "seed", "out" },
            .gk_count = .{ "ctx", "in" },
        };
        pub const docs = .{ .gk_make = "Makes a <blob> & more." };
    };
};

fn expectContains(hay: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, hay, needle) == null) {
        std.debug.print("missing: {s}\n--- in ---\n{s}\n", .{ needle, hay });
        return error.TestExpectedContains;
    }
}

fn expectOrder(hay: []const u8, first: []const u8, second: []const u8) !void {
    const a = std.mem.find(u8, hay, first) orelse return error.TestExpectedContains;
    const b = std.mem.find(u8, hay, second) orelse return error.TestExpectedContains;
    try std.testing.expect(a < b);
}

test "surface discovery" {
    const fns = comptime functions(Fixture);
    try std.testing.expectEqual(5, fns.len);
    try std.testing.expectEqualStrings("gk_make", fns[0].name);
    // gk_color, gk_vec, gk_blob, gk_ctx, gk_host: dependencies before dependents.
    const types = comptime surfaceTypes(Fixture);
    try std.testing.expectEqual(5, types.len);
    try std.testing.expect(types[0] == Fixture.gk_color);
    try std.testing.expect(types[1] == Fixture.gk_vec);
    try std.testing.expect(types[2] == Fixture.gk_blob);
}

const SplitNs = struct {
    const Extra = struct {
        pub const gk_extra_mode = enum(u8) { a = 0, b = 1 };
        pub const gk_extra_info = extern struct { mode: gk_extra_mode, size: u64 };
        pub export fn gk_extra_get(out: *gk_extra_info) gk_extra_mode {
            out.* = .{ .mode = .b, .size = 1 };
            return .a;
        }
        pub fn not_exported() void {}
        pub const meta = struct {
            pub const params = .{ .gk_extra_get = .{"out"} };
            pub const docs = .{ .gk_extra_get = "Fills out." };
        };
    };
    pub export fn gk_root_fn() u32 {
        return 1;
    }
    pub const namespaces = .{Extra};
};

test "functions and types from listed namespaces" {
    const fns = comptime functions(SplitNs);
    try std.testing.expectEqual(2, fns.len);
    try std.testing.expectEqualStrings("gk_root_fn", fns[0].name);
    try std.testing.expectEqualStrings("gk_extra_get", fns[1].name);

    var a: Writer.Allocating = .init(std.testing.allocator);
    defer a.deinit();
    try writeHeader(SplitNs, &a.writer);
    const h = a.written();
    try expectContains(h, "typedef uint8_t gk_extra_mode;\n");
    try expectContains(h, "struct gk_extra_info {\n    gk_extra_mode mode;\n    uint64_t size;\n};");
    try expectContains(h, "/* Fills out. Must be non-null: `out`. */\nGK_API gk_extra_mode gk_extra_get(gk_extra_info* out);\n");
    try expectContains(h, "GK_API uint32_t gk_root_fn(void);\n");
    try std.testing.expect(std.mem.find(u8, h, "not_exported") == null);

    var c: Writer.Allocating = .init(std.testing.allocator);
    defer c.deinit();
    try writeCSharp(SplitNs, &c.writer);
    try expectContains(c.written(), "public static partial gk_extra_mode gk_extra_get(gk_extra_info* @out);");
}

test "C header" {
    var a: Writer.Allocating = .init(std.testing.allocator);
    defer a.deinit();
    try writeHeader(Fixture, &a.writer);
    const h = a.written();
    try expectContains(h, "typedef uint8_t gk_color;\n");
    try expectContains(h, "typedef struct gk_blob gk_blob;\n");
    try expectContains(h, "typedef struct gk_ctx gk_ctx;\n");
    try expectContains(h, "#define GK_COLOR_RED ((gk_color)1)\n");
    try expectContains(h, "/* gk_color is open: hosts must tolerate unknown values */");
    try expectContains(h, "    gk_vec vec;\n    uint32_t counts[3];\n");
    try expectContains(h, "    void (*log)(uint32_t, const uint8_t*, size_t, void*);\n");
    try expectContains(h, "    gk_ctx* ctx;\n");
    try expectContains(h, "    uint16_t words[4];\n");
    try expectOrder(h, "struct gk_vec {", "struct gk_blob {");
    // gk_vec is two f32: portable, asserted. gk_host has pointers: not asserted.
    try expectContains(h, "GK_STATIC_ASSERT(sizeof(gk_vec) == 8,");
    try expectContains(h, "GK_STATIC_ASSERT(offsetof(gk_blob, counts) == 20,");
    try expectContains(h, "GK_STATIC_ASSERT(GK_ALIGNOF(gk_blob) == 8,");
    try expectContains(h, "/* gk_host: layout depends on pointer width, so it is not asserted */");
    try std.testing.expect(std.mem.find(u8, h, "sizeof(gk_host)") == null);
    try expectContains(h, "/* Makes a <blob> & more. Must be non-null: `out`. */\nGK_API gk_color gk_make(uint64_t seed, gk_blob* out);\n");
    // Undocumented, but a non-optional pointer still gets the note; optional pointers do not.
    try expectContains(h, "/* Must be non-null: `arg0`, `arg1`. */\nGK_API gk_ctx* gk_open(");
    try std.testing.expect(std.mem.find(u8, h, "*/\nGK_API size_t gk_count(") == null);
    try expectContains(h, "GK_API gk_ctx* gk_open(const gk_host* arg0, const uint8_t* arg1, size_t arg2);\n");
    try expectContains(h, "GK_API size_t gk_count(const gk_ctx* ctx, int32_t* in);\n");
    try expectContains(h, "GK_API void gk_poll(int64_t (*arg0)(uint32_t));\n");
    try expectContains(h, "GK_API double gk_noargs(void);\n");
    try std.testing.expect(std.mem.find(u8, h, "skipped_zig_cc") == null);
}

test "C# bindings" {
    var a: Writer.Allocating = .init(std.testing.allocator);
    defer a.deinit();
    try writeCSharp(Fixture, &a.writer);
    const s = a.written();
    try expectContains(s, "// open enum: hosts must tolerate unknown values\npublic enum gk_color : byte\n{\n    red = 1,\n    green = 2,\n}\n");
    try expectContains(s, "public struct gk_ctx { }");
    try expectContains(s, "[StructLayout(LayoutKind.Sequential)]\npublic unsafe struct gk_vec\n{\n    public float x;\n    public float y;\n");
    try expectContains(s, "    public const int ZigSize = 8;\n");
    try expectContains(s, "    public const int ZigOffset_counts = 20;\n");
    try expectContains(s, "    public gk_color tint;\n    public gk_vec vec;\n    public fixed uint counts[3];\n");
    try expectContains(s, "    public delegate* unmanaged[Cdecl]<uint, byte*, nuint, void*, void> log;\n");
    try expectContains(s, "    public gk_ctx* ctx;\n");
    try expectContains(s, "    public fixed ushort words[4];\n");
    try expectOrder(s, "struct gk_vec", "struct gk_blob");
    try expectContains(s, "/// <summary>Makes a &lt;blob&gt; &amp; more. Must be non-null: `out`.</summary>\n");
    // `out` and `in` are C# keywords and get escaped.
    try expectContains(s, "[LibraryImport(Lib)]\n    [UnmanagedCallConv(CallConvs = new[] { typeof(CallConvCdecl) })]\n    public static partial gk_color gk_make(ulong seed, gk_blob* @out);\n");
    try expectContains(s, "public static partial nuint gk_count(gk_ctx* ctx, int* @in);\n");
    try expectContains(s, "public static partial void gk_poll(delegate* unmanaged[Cdecl]<uint, long> arg0);\n");
    try expectContains(s, "public static partial double gk_noargs();\n");
    try std.testing.expect(std.mem.find(u8, s, "skipped_zig_cc") == null);
}

test "real ABI emits" {
    const abi = @import("gk_abi");
    var h: Writer.Allocating = .init(std.testing.allocator);
    defer h.deinit();
    try writeHeader(abi, &h.writer);
    try expectContains(h.written(), "GK_API uint64_t gk_fnv64(const uint8_t* ptr, size_t len);");
    try expectContains(h.written(), "#define GK_STATUS_INVALID_ARGUMENT ((gk_status)1)");
    try expectContains(h.written(), "Must be non-null: `r`. */\nGK_API uint64_t gk_rng_next(");
    var c: Writer.Allocating = .init(std.testing.allocator);
    defer c.deinit();
    try writeCSharp(abi, &c.writer);
    try expectContains(c.written(), "public fixed ulong s[4];");
}
