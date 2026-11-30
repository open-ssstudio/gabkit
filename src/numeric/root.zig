//! gk_numeric: stat store, resource store, big-number display, small formatters, struct merge.

pub const dmath = @import("gk_dmath");
pub const stats = @import("stats.zig");
pub const StatStore = stats.StatStore;
pub const resources = @import("resources.zig");
pub const ResourceStore = resources.ResourceStore;
pub const bignum = @import("bignum.zig");
pub const format = @import("format.zig");
pub const GameVersion = format.GameVersion;
pub const formatDuration = format.formatDuration;
pub const merge_mod = @import("merge.zig");
pub const merge = merge_mod.merge;
pub const clear = merge_mod.clear;
pub const MergeStrategy = merge_mod.Strategy;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("dmath_test.zig");
    _ = stats;
    _ = resources;
    _ = bignum;
    _ = format;
    _ = merge_mod;
    _ = @import("stats_golden.zig");
}
