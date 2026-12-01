//! Compile-error case: the World has no `save` mark.
const gk_world = @import("gk_world");
const Bad = struct {
    hp: u8 = 0,
};
pub fn run(w: *const Bad, out: *@import("std").Io.Writer) !void {
    try gk_world.save.write(w, out);
}
comptime {
    _ = &run;
}
