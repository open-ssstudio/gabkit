//! Compile-error case (`zig build test-analytics-errors`): an unsupported param type.
const gk_analytics = @import("gk_analytics");
comptime {
    _ = gk_analytics.Catalog(.{ .level_end = struct { pos: [2]f32 } });
}
