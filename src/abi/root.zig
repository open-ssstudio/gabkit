//! gk_abi: the C ABI. The only place `export fn` appears. Plain data only (architecture.md §3).
//!
//! Every `pub` declaration here is part of the surface that `tools/bindgen` walks: functions with the C calling
//! convention become prototypes, and the types reachable from their signatures become structs and enums. A type's
//! C name is the name of the declaration below that aliases it. Add new modules' exports by re-exporting them
//! here; nothing else needs to change. The host services live in their own files, listed in `namespaces`: bindgen
//! walks them like the root (functions, types, and each file's own `meta`), so they need no aliases here.

const std = @import("std");
const core = @import("core.zig");
const rng = @import("rng.zig");
const hash = @import("hash.zig");
const io = @import("io.zig");
const save = @import("save.zig");
const config = @import("config.zig");
const format = @import("format.zig");
const ui = @import("ui.zig");
const ui_nav = @import("ui_nav.zig");
const gum = @import("gum.zig");

/// Files whose `pub export fn`s and types belong to the ABI in addition to this one's declarations.
pub const namespaces = .{ io, save, config, format, ui, ui_nav, gum };

/// A library must not print a stack trace through std's default handler: it keeps a threadlocal, and a TLS segment
/// in a shared object does not load on Android below API 29. Print the message and trap instead.
pub const panic = std.debug.simple_panic;

/// std gives every thread it spawns a 256 KiB alternate signal stack held in a threadlocal. That is 256 KiB of TLS
/// image in a shared object for a crash handler the host owns anyway (Android and iOS install their own).
pub const std_options: std.Options = .{ .signal_stack_size = null };

// types
pub const gk_status = core.gk_status;
pub const gk_runtime = core.gk_runtime;
pub const gk_runtime_options = core.gk_runtime_options;
pub const gk_rng = rng.gk_rng;

// core
pub const gk_version = core.gk_version;
pub const gk_runtime_create = core.gk_runtime_create;
pub const gk_runtime_destroy = core.gk_runtime_destroy;
pub const gk_last_error = core.gk_last_error;

// rng
pub const gk_rng_init = rng.gk_rng_init;
pub const gk_rng_next = rng.gk_rng_next;
pub const gk_rng_below = rng.gk_rng_below;
pub const gk_rng_range = rng.gk_rng_range;
pub const gk_rng_float01 = rng.gk_rng_float01;
pub const gk_rng_save = rng.gk_rng_save;
pub const gk_rng_load = rng.gk_rng_load;

// hash
pub const gk_fnv32 = hash.gk_fnv32;
pub const gk_fnv64 = hash.gk_fnv64;
pub const gk_xxh3_64 = hash.gk_xxh3_64;
pub const gk_schema_id = hash.gk_schema_id;

/// Optional input for bindgen: parameter names (Zig's type info has none) and one-line docs, keyed by function name.
/// A function without an entry gets `arg0, arg1, ...`.
pub const meta = struct {
    pub const params = .{
        .gk_runtime_create = .{"opts"},
        .gk_runtime_destroy = .{"rt"},
        .gk_last_error = .{ "rt", "buf", "len" },
        .gk_rng_init = .{ "seed", "out" },
        .gk_rng_next = .{"r"},
        .gk_rng_below = .{ "r", "n" },
        .gk_rng_range = .{ "r", "lo", "hi" },
        .gk_rng_float01 = .{"r"},
        .gk_rng_save = .{ "rt", "r", "out", "len" },
        .gk_rng_load = .{ "rt", "bytes", "len", "out" },
        .gk_fnv32 = .{ "ptr", "len" },
        .gk_fnv64 = .{ "ptr", "len" },
        .gk_xxh3_64 = .{ "ptr", "len", "seed" },
        .gk_schema_id = .{ "ptr", "len" },
    };
    pub const docs = .{
        .gk_version = "Packed library version: major << 16 | minor << 8 | patch.",
        .gk_runtime_create = "Creates a runtime; opts may be null (no I/O). Every live runtime owns one of 4096 handle tags, so handles never resolve in another runtime; returns null when all 4096 are live. With opts.root_dir set the runtime owns an I/O runtime rooted there. Returns null on malformed options (including a null root_dir with a non-zero root_dir_len), an unusable root directory or out of memory.",
        .gk_runtime_destroy = "Destroys a runtime; null is accepted. Cancels running I/O, frees every ticket result and destroys every handle still live. The runtime pointer is invalid afterwards: using it again is undefined behavior (the only call family without a stale check; every other object is a tagged, generational u64 handle). Ignored when called from inside a host callback (a time_type callback must not call back into GabKit for its own handle, nor destroy the runtime).",
        .gk_last_error = "Copies the last failure message (UTF-8, not NUL-terminated) and returns its full length.",
        .gk_rng_init = "Seeds a generator: the same seed always yields the same stream. invalid_argument when out is null.",
        .gk_rng_below = "Uniform in [0, n); returns 0 without drawing when n is 0.",
        .gk_rng_save = "Writes the 32-byte little-endian state; rt (nullable) receives error detail.",
        .gk_rng_load = "Reads a state written by gk_rng_save; rt (nullable) receives error detail.",
        .gk_xxh3_64 = "64-bit XXH3 of the buffer with the given seed.",
        .gk_fnv32 = "32-bit FNV-1a of the buffer. A null ptr counts as an empty buffer.",
        .gk_fnv64 = "64-bit FNV-1a of the buffer. A null ptr counts as an empty buffer.",
    };
};

// Exports are only emitted for declarations the compiler analyzes, and an alias is not a use: force every one.
// In the namespace files only the exported functions are forced (their helpers may be test-only).
comptime {
    @setEvalBranchQuota(200_000);
    for (@typeInfo(@This()).@"struct".decl_names) |name| _ = &@field(@This(), name);
    for (namespaces) |ns| {
        for (@typeInfo(ns).@"struct".decl_names) |name| {
            const v = @field(ns, name);
            if (@TypeOf(v) == type) continue;
            const info = @typeInfo(@TypeOf(v));
            if (info == .@"fn" and std.meta.activeTag(info.@"fn".attrs.@"callconv") == std.meta.activeTag(std.builtin.CallingConvention.c)) _ = &@field(ns, name);
        }
    }
}

/// Exhaustive enums that GabKit only ever writes (fields of structs the host passes by mutable pointer to receive
/// results). The host never supplies them, so `@enumFromInt` on an unknown value cannot happen. Every other enum
/// reachable from a parameter, through const or mutable pointers alike, must be non-exhaustive.
const out_only_enums = .{
    save.gk_save_source,
    config.gk_config_kind,
    config.gk_config_reload_result,
    config.gk_live_decision,
    ui.gk_input_type,
    ui.gk_button_event,
    ui_nav.gk_nav_op_kind,
    ui_nav.gk_nav_layer,
    gum.gk_gum_cmd_kind,
};

fn isOutOnly(comptime T: type) bool {
    inline for (out_only_enums) |t| if (T == t) return true;
    return false;
}

/// Host-supplied values must never be an exhaustive enum: `@enumFromInt` of an unknown value is undefined behavior.
/// Walks every exported function: parameters, pointers (const or not: a host may pre-fill a struct it passes for
/// output, and in-out structs are read), and callback return values. Returns one line per offending enum.
fn badEnums(comptime T: type, comptime ctx: []const u8) []const u8 {
    comptime {
        switch (@typeInfo(T)) {
            .@"enum" => |e| return if (e.mode == .exhaustive and !isOutOnly(T)) "\n  " ++ ctx ++ ": " ++ @typeName(T) else "",
            .pointer => |p| return badEnums(p.child, ctx),
            .optional => |o| return badEnums(o.child, ctx),
            .array => |a| return badEnums(a.child, ctx),
            .@"fn" => |f| return badEnums(f.return_type.?, ctx),
            .@"struct" => |st| {
                var r: []const u8 = "";
                for (st.field_types) |ft| r = r ++ badEnums(ft, ctx);
                return r;
            },
            else => return "",
        }
    }
}

/// Every pointer parameter of an export is optional, so a null is checked (status-returning exports answer
/// `invalid_argument`) instead of dereferenced. The two exceptions are the hot-path value functions that mutate or
/// read the host's own state in place (`gk_rng_next/below/range/float01`, `gk_button_hold_advance/repeat_advance`):
/// bindgen documents their pointers as "Must be non-null" in the header and the C# docs.
const non_null_value_fns = .{ "gk_rng_next", "gk_rng_below", "gk_rng_range", "gk_rng_float01", "gk_button_hold_advance", "gk_button_repeat_advance" };

fn checkNullable(comptime name: []const u8, comptime info: std.builtin.Type.Fn) void {
    comptime {
        for (non_null_value_fns) |n| if (std.mem.eql(u8, n, name)) return;
        for (info.param_types) |p| {
            if (@typeInfo(p.?) == .pointer) @compileError(name ++ ": non-optional pointer parameter of type " ++ @typeName(p.?) ++ "; take ?T and return invalid_argument on null");
        }
    }
}

fn auditFns(comptime ns: type) []const u8 {
    comptime {
        @setEvalBranchQuota(200_000);
        var bad: []const u8 = "";
        for (@typeInfo(ns).@"struct".decl_names) |name| {
            const v = @field(ns, name);
            if (@TypeOf(v) == type) continue;
            const info = @typeInfo(@TypeOf(v));
            if (info != .@"fn" or std.meta.activeTag(info.@"fn".attrs.@"callconv") != std.meta.activeTag(std.builtin.CallingConvention.c)) continue;
            for (info.@"fn".param_types) |p| bad = bad ++ badEnums(p.?, name);
            checkNullable(name, info.@"fn");
        }
        return bad;
    }
}

test "no exhaustive enum is accepted from the host, and no pointer parameter is required" {
    comptime {
        var bad = auditFns(@This());
        for (namespaces) |ns| bad = bad ++ auditFns(ns);
        if (bad.len != 0) @compileError("exhaustive enum in an input position; take an integer and map unknown values to invalid_argument, or list the enum in out_only_enums when GabKit only writes it:" ++ bad);
    }
}

test {
    std.testing.refAllDecls(@This());
    _ = core;
    _ = rng;
    _ = hash;
    inline for (namespaces) |ns| _ = ns;
}
