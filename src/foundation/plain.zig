//! The plain-data walk shared by gk_parts (`parts.plain`) and gk_world (`registry`): one comptime recursion over scalars,
//! enums, void, arrays, optionals, structs and unions that fails to compile with the path of the first offending field.
//! A caller's policy comes in as `Rules`, a type whose optional decls are:
//!
//! - `own(comptime T, comptime path) bool`: called first on every type; returns true when it validated `T` completely
//!   (the walk does not look inside), false to let the walk continue. It may `@compileError`.
//! - `optional_path: []const u8`: appended to the path under an optional (default "").
//! - `skip_comptime: bool`: struct fields declared `comptime` are not walked (default false).
//! - `member(comptime path, comptime name, comptime variant: bool) void`: called for every struct field and union
//!   variant before it is checked.
//!
//! Every hook must be `pub`: the walk finds them with `@hasDecl`, so a private hook is invisible and is silently
//! ignored. A `pub` declaration of `Rules` that is not one of the hooks above (a misspelled hook, a helper) is a
//! compile error naming it; keep helpers outside `Rules` or non-`pub`.
//!
//! Every struct field needs a default; a union variant of type `void` is not walked. Everything else is not plain data.

const std = @import("std");

const hooks = [_][]const u8{ "own", "optional_path", "skip_comptime", "member" };

/// Compile error when `Rules` has a `pub` declaration that is not a hook. Memoized: one evaluation per `Rules` type.
fn checkRules(comptime Rules: type) void {
    comptime {
        names: for (@typeInfo(Rules).@"struct".decl_names) |name| {
            for (hooks) |h| if (std.mem.eql(u8, name, h)) continue :names;
            @compileError("plain.walk: unknown pub declaration `" ++ name ++ "` in Rules " ++ @typeName(Rules) ++
                "; valid hooks are own, optional_path, skip_comptime, member (a hook must be pub and spelled exactly)");
        }
    }
}

/// Compile error naming the offending path when `T` breaks the rules of `Rules`.
pub fn walk(comptime T: type, comptime path: []const u8, comptime Rules: type) void {
    comptime {
        @setEvalBranchQuota(1_000_000);
        checkRules(Rules);
        if (@hasDecl(Rules, "own") and Rules.own(T, path)) return;
        switch (@typeInfo(T)) {
            .bool, .int, .float, .@"enum", .void => {},
            .array => |a| walk(a.child, path ++ "[]", Rules),
            .optional => |o| walk(o.child, path ++ (if (@hasDecl(Rules, "optional_path")) Rules.optional_path else ""), Rules),
            .@"struct" => |s| for (s.field_names, s.field_types, s.field_attrs) |name, FT, attr| {
                if (attr.@"comptime" and @hasDecl(Rules, "skip_comptime") and Rules.skip_comptime) continue;
                if (@hasDecl(Rules, "member")) Rules.member(path, name, false);
                if (attr.default_value_ptr == null) @compileError(path ++ "." ++ name ++ ": missing default value (" ++ @typeName(FT) ++ ")");
                walk(FT, path ++ "." ++ name, Rules);
            },
            .@"union" => |u| for (u.field_names, u.field_types) |name, FT| {
                if (@hasDecl(Rules, "member")) Rules.member(path, name, true);
                if (FT != void) walk(FT, path ++ "." ++ name, Rules); // a void variant carries no payload
            },
            else => @compileError(path ++ ": " ++ @typeName(T) ++ " is not plain data"),
        }
    }
}
