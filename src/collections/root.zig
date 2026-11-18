//! gk_collections: generational handle pools, lease pool, FixedString. std covers lists, maps and bit sets.

pub const Handle = @import("handle.zig").Handle;
pub const HandlePool = @import("pool.zig").HandlePool;
pub const LeasePool = @import("lease.zig").LeasePool;
pub const FixedString = @import("fixed_string.zig").FixedString;

test {
    _ = @import("handle.zig");
    _ = @import("pool.zig");
    _ = @import("lease.zig");
    _ = @import("fixed_string.zig");
}
