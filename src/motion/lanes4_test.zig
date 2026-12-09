//! The motion tests with the vector step at four tweens at a time, as on NEON and SSE, whatever the machine offers
//! (`zig build test-motion-golden-fast` runs this in ReleaseFast next to the golden hashes).

pub const gk_motion_lanes = 4;

test {
    _ = @import("motions.zig");
}
