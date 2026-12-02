//! Compile-error case (`zig build test-analytics-errors`): an event name under a reserved prefix.
const gk_analytics = @import("gk_analytics");
comptime {
    _ = gk_analytics.Catalog(.{ .firebase_level = struct {} });
}
