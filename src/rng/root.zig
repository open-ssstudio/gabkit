//! gk_rng: deterministic RNG and selection helpers.

pub const Rng = @import("Rng.zig");
pub const select = @import("select.zig");
pub const spatial = @import("spatial.zig");

pub const pick = select.pick;
pub const pickExcept = select.pickExcept;
pub const UnstableWeightPool = select.UnstableWeightPool;
pub const Rate = select.Rate;
pub const cyclicAmount = select.cyclicAmount;
pub const takeOne = select.takeOne;
pub const takeOneIndex = select.takeOneIndex;
pub const takeRandom = select.takeRandom;

test {
    @import("std").testing.refAllDecls(@This());
}
