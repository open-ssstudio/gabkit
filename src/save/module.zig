//! A save module: an id, a current version, the typed struct, and its migration chain, checked at comptime.

const std = @import("std");
const migrate = @import("migrate.zig");
const shape = @import("shape.zig");

pub const Config = struct {
    id: []const u8,
    /// Current version, >= 1. Bump it (and add a step from the old version) whenever the struct's shape changes.
    version: u32,
    /// Oldest version still readable. Steps must cover `min_version .. version-1`, one per version.
    min_version: u32 = 1,
    steps: []const migrate.Step = &.{},
};

/// The comptime checks of a module's config. `complete`: every version from `min_version` to `version - 1` must have a
/// step (`WorldModule` fills the missing ones with empty steps instead).
pub fn checkConfig(comptime id: []const u8, comptime version: u32, comptime min_version: u32, comptime steps: []const migrate.Step, comptime complete: bool) void {
    comptime {
        if (id.len == 0) @compileError("save module id is empty");
        if (version == 0) @compileError("save module '" ++ id ++ "': version must be >= 1");
        if (min_version == 0 or min_version > version)
            @compileError("save module '" ++ id ++ "': min_version must be in 1..version");
        for (steps, 0..) |s, i| {
            if (s.from < min_version or s.from >= version)
                @compileError("save module '" ++ id ++ "': step outside min_version..version-1");
            for (steps[0..i]) |p| {
                if (p.from == s.from) @compileError("save module '" ++ id ++ "': duplicate step");
            }
        }
        if (!complete) return;
        var v = min_version;
        while (v < version) : (v += 1) {
            const covered = for (steps) |s| {
                if (s.from == v) break true;
            } else false;
            if (!covered) @compileError("save module '" ++ id ++ "': no migration step from a version below the current one");
        }
    }
}

pub fn Module(comptime T: type, comptime cfg: Config) type {
    checkConfig(cfg.id, cfg.version, cfg.min_version, cfg.steps, true);
    return struct {
        pub const Data = T;
        pub const id = cfg.id;
        pub const version = cfg.version;
        pub const min_version = cfg.min_version;
        pub const steps = cfg.steps;
        pub const signature = shape.signature(T);

        pub fn lockEntry() shape.LockEntry {
            return .{ .id = id, .version = version, .shape = shape.hashOf(signature), .signature = signature };
        }
    };
}

/// Lock entries for a tuple of module types, e.g. `lockEntries(.{ Profile, Settings })`.
pub fn lockEntries(comptime modules: anytype) [modules.len]shape.LockEntry {
    var out: [modules.len]shape.LockEntry = undefined;
    inline for (modules, 0..) |M, i| out[i] = M.lockEntry();
    return out;
}
