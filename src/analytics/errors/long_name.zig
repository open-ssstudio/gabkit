//! Compile-error case (`zig build test-analytics-errors`): an event name over 40 characters.
const gk_analytics = @import("gk_analytics");
comptime {
    _ = gk_analytics.Catalog(.{ .a12345678901234567890123456789012345678901 = struct {} });
}
