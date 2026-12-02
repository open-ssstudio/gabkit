//! Compile-error case (`zig build test-analytics-errors`): a param name on the PII deny list.
const gk_analytics = @import("gk_analytics");
comptime {
    _ = gk_analytics.Catalog(.{ .signup = struct { email: []const u8 } });
}
