//! Compile-error case: a nested `save_skip` names a field its type does not have.
const gk_world = @import("gk_world");
const Unit = struct {
    pub const save_skip = .{.cache};
    hp: u8 = 0,
};
const Bad = struct {
    pub const save = .all;
    units: gk_world.Table(Unit, 4) = .{},
};
comptime {
    _ = gk_world.save.signature(Bad);
}
