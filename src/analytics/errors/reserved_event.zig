//! Compile-error case (`zig build test-analytics-errors`): a reserved Firebase event name.
const gk_analytics = @import("gk_analytics");
comptime {
    _ = gk_analytics.Catalog(.{ .session_start = struct {} });
}
