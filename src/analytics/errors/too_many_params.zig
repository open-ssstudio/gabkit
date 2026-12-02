//! Compile-error case (`zig build test-analytics-errors`): an event with 26 params.
const gk_analytics = @import("gk_analytics");
const Wide = struct {
    p01: u8 = 0, p02: u8 = 0, p03: u8 = 0, p04: u8 = 0, p05: u8 = 0, p06: u8 = 0, p07: u8 = 0, p08: u8 = 0, p09: u8 = 0,
    p10: u8 = 0, p11: u8 = 0, p12: u8 = 0, p13: u8 = 0, p14: u8 = 0, p15: u8 = 0, p16: u8 = 0, p17: u8 = 0, p18: u8 = 0,
    p19: u8 = 0, p20: u8 = 0, p21: u8 = 0, p22: u8 = 0, p23: u8 = 0, p24: u8 = 0, p25: u8 = 0, p26: u8 = 0,
};
comptime {
    _ = gk_analytics.Catalog(.{ .wide = Wide });
}
