//! Compile-error case: a saved row holds an id of a table the save does not keep.
const gk_world = @import("gk_world");
const Hero = struct { hp: u8 = 0 };
const Heroes = gk_world.Table(Hero, 4);
const Unit = struct { target: ?Heroes.Id = null };
const Bad = struct {
    pub const save = .{.units};
    heroes: Heroes = .{},
    units: gk_world.Table(Unit, 4) = .{},
};
comptime {
    _ = gk_world.save.signature(Bad);
}
