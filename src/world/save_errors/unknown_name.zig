//! Compile-error case (`zig build test-world-save-errors`): `save` names a field the World does not have.
const gk_world = @import("gk_world");
const Bad = struct {
    pub const save = .{ .hp, .mana };
    hp: u8 = 0,
};
comptime {
    _ = gk_world.save.signature(Bad);
}
