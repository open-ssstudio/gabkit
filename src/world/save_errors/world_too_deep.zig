//! Compile-error case: a World whose saved view nests 62 levels, one more than module data may (`gk_save.max_depth`
//! 64 minus the envelope's three).
const gk_save = @import("gk_save");

fn Nest(comptime n: usize) type {
    if (n == 0) return struct { v: u8 = 0 };
    return struct { inner: Nest(n - 1) = .{} };
}

// The World's own object is level 1, each nested struct one more: 1 + (60 + 1) = 62.
const TooDeep = struct {
    pub const save = .all;
    deep: Nest(60) = .{},
};
comptime {
    _ = gk_save.WorldModule(TooDeep, .{});
}
